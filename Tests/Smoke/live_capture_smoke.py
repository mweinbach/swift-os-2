#!/usr/bin/env python3
"""Prepare a live capture drive, boot it in QEMU, and collect the results.

Needs network access on first use to download the kernel, and mtools with
mkfs.vfat to assemble the disk image.
"""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
TOOL = [sys.executable, str(ROOT / "tools" / "swiftos_capture.py")]


def run(*cmd, **kw):
    return subprocess.run([str(c) for c in cmd], check=True, **kw)


def internal_disk(path: Path, scratch: Path):
    """An MBR disk with a Linux root holding firmware and a BitLocker stub."""
    root = scratch / "root"
    fw = root / "usr/lib/firmware/qcom/test"
    fw.mkdir(parents=True)
    (fw / "adsp.mbn").write_bytes(b"\x7fELF firmware")
    (root / "secret.txt").write_text("private")
    ext = scratch / "ext.img"
    run("mkfs.ext4", "-q", "-F", "-d", root, ext, "16M", capture_output=True)
    disk = bytearray(24 << 20)
    for i, (kind, start, size) in enumerate(((0x83, 2048, 32768), (0x07, 34816, 8192))):
        struct.pack_into("<B3sB3sII", disk, 446 + 16 * i, 0, bytes(3), kind, bytes(3), start, size)
    disk[510:512] = b"\x55\xaa"
    disk[2048 * 512:2048 * 512 + (16 << 20)] = ext.read_bytes()
    disk[34816 * 512:34816 * 512 + 11] = b"\xeb\x58\x90-FVE-FS-"
    path.write_bytes(disk)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--firmware", required=True)
    ap.add_argument("--timeout", type=float, default=400)
    ap.add_argument("--keep", type=Path)
    args = ap.parse_args()
    qemu = os.environ.get("QEMU", "qemu-system-aarch64")
    for t in ("mcopy", "mkfs.vfat", "mkfs.ext4", "fdtput"):
        if not shutil.which(t):
            print(f"live capture smoke needs {t}", file=sys.stderr)
            return 2

    with tempfile.TemporaryDirectory(prefix="swiftos-live-") as tmp:
        w = Path(tmp)
        machine = ["-machine", "virt,gic-version=3,acpi=off", "-cpu", "cortex-a76", "-smp", "4", "-m", "2048M"]
        dtb = w / "virt.dtb"
        run(qemu, "-machine", f"virt,gic-version=3,acpi=off,dumpdtb={dtb}", *machine[2:], "-display", "none",
            capture_output=True)
        run("fdtput", "-c", dtb, "/dsp")
        run("fdtput", "-t", "s", dtb, "/dsp", "firmware-name", "qcom/test/adsp.mbn")

        drive = w / "drive"
        drive.mkdir()
        run(*TOOL, "prepare", drive, "--force", "-y", "--no-build", "--live", "--dtb", dtb, "--menu-timeout", "0", "--link-wait", "2",
            "--kernel-args=console=ttyAMA0")
        with open(drive / "SWIFTOS/LIVE/BOOT.CFG", "a") as f:
            f.write("nowait\n")
        (drive / "SWIFTOS/AUTOEXIT").touch()
        usb = w / "usb.img"
        with open(usb, "wb") as f:
            f.truncate(256 << 20)
        run("mkfs.vfat", "-F", "32", usb, capture_output=True)
        run("mcopy", "-s", "-i", usb, *drive.iterdir(), "::/")
        disk = w / "disk.img"
        internal_disk(disk, w)
        before = hashlib.sha256(disk.read_bytes()).digest()

        r = subprocess.run([qemu, *machine, "-bios", args.firmware, "-display", "none", "-monitor", "none",
                            "-serial", "stdio", "-no-reboot", "-nic", "none", "-device", "qemu-xhci",
                            "-drive", f"if=none,id=u,format=raw,file={usb}",
                            "-device", "usb-storage,drive=u,bootindex=0", "-device", "usb-kbd",
                            "-drive", f"if=none,id=d,format=raw,file={disk}", "-device", "nvme,drive=d,serial=s0",
                            "-device", "ramfb"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=args.timeout)
        console = r.stdout.decode("utf-8", "replace")
        assert "swiftos: done" in console, console[-4000:]
        assert hashlib.sha256(disk.read_bytes()).digest() == before, "internal disk was modified"

        back = w / "back"
        back.mkdir()
        run("mcopy", "-s", "-n", "-i", usb, "::/*", back)
        out = w / "out"
        run(*TOOL, "collect", back, "-o", out, "--no-build")
        got = out / "LINUX001"
        assert (got / "STATUS.TXT").read_text().strip() == "complete"
        assert "RUN001" in (got / "SOURCE.TXT").read_text()
        assert "used" in (got / "pins/gpio-lines.csv").read_text()
        assert (got / "firmware/linux/qcom/test/adsp.mbn").read_bytes() == b"\x7fELF firmware"
        assert "BitLocker" in (got / "firmware-notes.txt").read_text()
        assert list((got / "hid").glob("*.hid")) and (got / "power/clocks.txt").exists()
        assert not list(out.rglob("secret.txt"))
        assert (got / "boot-drive.txt").exists() and (got / "link.log").exists()
        assert (got / "link-dmesg.txt").stat().st_size > 0
        assert (out / "RUN001/decoded/BRINGUP.md").exists()
        summary = (got / "decoded/SUMMARY.md").read_text()
        assert "GPIO lines" in summary and "(captured)" in summary, summary
        if args.keep:
            shutil.copytree(out, args.keep, dirs_exist_ok=True)
            (args.keep / "console.log").write_text(console)
    print("live capture smoke: UEFI handoff, Linux boot, GPIO state, and firmware copy passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
