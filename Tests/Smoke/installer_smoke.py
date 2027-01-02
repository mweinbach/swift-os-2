#!/usr/bin/env python3
"""Install SwiftOS onto a Windows-like NVMe disk in QEMU through the link,
then update it, move files, and start it without the USB drive."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from link_smoke import BUILDER, ROOT, bootcfg, client, free_port, run  # noqa: E402
import installer  # noqa: E402
import make_volume  # noqa: E402

S, MIB = 512, 2048
WINDOWS = uuid.UUID("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")


def windows_disk(path: Path):
    t = installer.blank_table(640 * MIB)
    t.parts = [installer.Part(installer.ESP, uuid.uuid4(), MIB, 256 * MIB, "EFI system partition"),
               installer.Part(WINDOWS, uuid.uuid4(), 257 * MIB, 300 * MIB, "Basic data partition"),
               installer.Part(WINDOWS, uuid.uuid4(), 557 * MIB, 16 * MIB, "Recovery")]
    head, tail = installer.build_table(t)
    esp = make_volume.empty_head(t.parts[0].size, "SYSTEM", 1, MIB)
    with open(path, "wb") as f:
        f.truncate(t.sectors * S)
        for at, blob in ((0, head), (t.sectors - 33, tail), (MIB, esp),
                         (257 * MIB, b"\xeb\x58\x90-FVE-FS-" + bytes(501)),
                         (557 * MIB, b"\xeb\x52\x90NTFS    " + bytes(range(256)) * 64)):
            f.seek(at * S)
            f.write(blob)
    return t


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 22):
            h.update(chunk)
    return h.hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--firmware", required=True)
    ap.add_argument("--kernel", type=Path, default=ROOT / ".build/swiftos-kernel.img")
    ap.add_argument("--hold", action="store_true", help="leave the machine running for manual use")
    args = ap.parse_args()
    qemu = os.environ.get("QEMU", "qemu-system-aarch64")

    with tempfile.TemporaryDirectory(prefix="swi-", dir="/tmp") as tmp:
        w = Path(tmp)
        os.environ["SWIFTOS_LINK_KEY"] = str(w / "key")
        drive = w / "drive"
        drive.mkdir()
        run(sys.executable, ROOT / "tools/swiftos_capture.py", "prepare", drive, "--force", "-y", "--no-build",
            "--live", "--board", "acpi", "--default", "link", "--menu-timeout", "1",
            "--kernel-args=console=ttyAMA0", stdout=subprocess.DEVNULL)
        for extra in ("COLLECT-WINDOWS.cmd", "SWIFTOS-README.txt", "SWIFTOS/collect-linux.sh", "SWIFTOS/collect-windows.ps1"):
            (drive / extra).unlink()
        old = w / "old"
        (old / "firmware/vendor").mkdir(parents=True)
        (old / "firmware/vendor/blob.bin").write_bytes(b"carried firmware")
        (old / "boots").write_text("9\n")
        run(sys.executable, make_volume.__file__, drive / "SWIFTOS/DATA.IMG", "--size", "40M", "--from", old,
            stdout=subprocess.DEVNULL)
        usb, disk = w / "usb.img", w / "nvme.img"
        run(*BUILDER, "--size", "320", drive, usb)
        before = windows_disk(disk)
        untouched = digest(disk)

        port, log = free_port(), w / "console.log"
        cmd = [qemu, "-machine", "virt,gic-version=3", "-cpu", "cortex-a76", "-smp", "4", "-m", "2048M",
               "-bios", args.firmware, "-display", "none", "-monitor", "none", "-serial", f"file:{log}",
               "-device", "ramfb", "-device", "qemu-xhci",
               "-netdev", f"user,id=n,net=10.83.87.0/24,host=10.83.87.2,dhcpstart=10.83.87.9"
               f",hostfwd=tcp:127.0.0.1:{port}-10.83.87.1:{client.PORT}",
               "-device", "usb-net,netdev=n",
               "-drive", f"if=none,id=d,format=raw,file={disk}", "-device", "nvme,serial=SMOKE01,drive=d,bootindex=1"]
        stick = ["-drive", f"if=none,id=u,format=raw,file={usb}", "-device", "usb-storage,drive=u,bootindex=0"]
        dtb = w / "virt.dtb"
        run(cmd[0], "-machine", f"{cmd[2]},dumpdtb={dtb}", *cmd[3:], capture_output=True)
        machine = subprocess.Popen(cmd + stick, stdin=subprocess.DEVNULL)

        def console():
            return log.read_text(errors="replace") if log.exists() else ""

        def wait_for(text, count=1, limit=300):
            end = time.monotonic() + limit
            while console().count(text) < count:
                assert time.monotonic() < end and machine.poll() is None, f"never saw {text!r}"
                time.sleep(0.5)

        def cli(*a, ok=True):
            r = subprocess.run([sys.executable, str(ROOT / "tools/swiftos_link.py"), "--host", f"127.0.0.1:{port}",
                                "--wait", "180", *map(str, a)], capture_output=True, text=True, timeout=900)
            assert (r.returncode == 0) == ok, f"{a}: {r.stdout}{r.stderr}"
            return r.stdout + r.stderr

        def connect():
            return client.connect(argparse.Namespace(key=None, host=f"127.0.0.1:{port}", serial=None, wait=120, timeout=300))

        def refused(link, command, payload=b""):
            try:
                link.call(command, payload)
            except client.Refused as e:
                return str(e)
            raise AssertionError(f"{command} was accepted")

        kernel = [args.kernel, "--no-build", "--dtb", dtb, "--args", "hold=0"]
        try:
            wait_for("joined")
            if args.hold:
                print(f"SWIFTOS_LINK=127.0.0.1:{port} SWIFTOS_LINK_KEY={w}/key {w}", flush=True)
                machine.wait()
                return 0

            # Looking, and every wrong request, leaves the disk alone.
            plan = cli("install", "--data-size", "128M")
            assert "BitLocker" in plan and "Nothing was changed" in plan and "--erase SMOKE01" in plan, plan
            assert "does not match" in cli("install", *kernel, "--erase", "OTHER", ok=False)
            link = connect()
            d = installer.listing(link)[0]["nvme0n1"]
            table = installer.inspect(link, d)[1]
            zero = "0" * 64
            assert "another serial" in refused(link, f"disk apply nvme0n1 OTHER {table} {zero}")
            assert "table changed" in refused(link, f"disk apply nvme0n1 SMOKE01 {zero} {zero}")
            assert "stage the installation" in refused(link, f"disk apply nvme0n1 SMOKE01 {table} {zero}")
            refused(link, f"disk apply sda SMOKE01 {table} {zero}")
            refused(link, "data ls")
            junk = installer.archive({"plan": b"x", "SUMS": f"{zero}  plan\n".encode()})
            link.call(f"disk stage {bootcfg.sha(junk)}", junk)
            assert "damaged" in refused(link, f"disk apply nvme0n1 SMOKE01 {table} {bootcfg.sha(junk)}")
            assert link.text("sh blockdev --getro /dev/nvme0n1").strip() == "1"
            link.close()
            assert digest(disk) == untouched, "the disk changed"

            seed = w / "seed"
            seed.mkdir()
            (seed / "seeded.txt").write_text("from the installer\n")
            out = cli("install", *kernel, "--erase", "SMOKE01", "--data-size", "128M", "--from", seed,
                      "--backup", w / "backup", "--stay-in-link", "-o", w / "first")
            assert "slot a confirmed" in out and "carried over" in out, out
            assert "SWIFTOS:BOOT_DISK" in console()
            saved = json.loads((w / "backup/manifest.json").read_text())["partitions"]
            assert saved[0]["guid"] == str(before.parts[0].guid) and saved[0]["file"]
            assert saved[1]["skipped"] == "encrypted" and saved[2]["file"]
            assert "SWIFTOS:SERVING trial" in (w / "first/kernel.log").read_text()

            link = connect()
            status = link.text("status")
            assert "installed " in status and "active a" in status, status
            locks = link.text("sh for p in 1 2 3 4; do blockdev --getro /dev/nvme0n1p$p; done").split()
            assert locks == ["0", "1", "1", "1"], locks
            assert "not available" in refused(link, "capture")
            assert "not available" in refused(link, "fastboot on")
            refused(link, f"disk apply nvme0n1 SMOKE01 {table} {zero}")
            refused(link, "data get ../x")
            have = client.kloop.fields(link.text("files"))
            assert have["loader"] == have["second"] == have["recorded"], have
            link.close()

            assert cli("data", "get", "seeded.txt", "-") == "from the installer\n"
            assert cli("data", "get", "/data/firmware/vendor/blob.bin", "-") == "carried firmware"
            assert cli("data", "get", "boots", "-") == "1\n"
            blob = os.urandom(300_000)
            (w / "blob").write_bytes(blob)
            cli("data", "put", w / "blob", "dir/blob")
            cli("data", "put", seed, "more")
            cli("data", "mv", "more/seeded.txt", "moved.txt")
            cli("data", "get", "dir/blob", w / "back")
            assert (w / "back").read_bytes() == blob
            cli("data", "rm", "dir")
            assert "moved.txt" in cli("data", "ls")
            assert "active   a" in cli("system")

            # A kernel that fails its trial is not kept.
            out = cli("update", args.kernel, "--no-build", "--args", "hold=0 fault", "-o", w / "bad", ok=False)
            assert "Slot b was not confirmed" in out, out
            assert "active a" in cli("status")

            # Both loader copies are replaced together.
            link = connect()
            other = (ROOT / ".build/uefi/probe.efi").read_bytes() + bytes(512)
            link.call(f"replace loader {bootcfg.sha(other)}", other)
            have = client.kloop.fields(link.text("files"))
            assert have["loader"] == have["second"] == have["recorded"] == bootcfg.sha(other), have
            link.close()

            # A test run, then an update that takes over.
            out = cli("test", args.kernel, "--no-build", "--hold", "0", "--dtb", dtb, "-o", w / "test")
            assert "SWIFTOS:HEALTH" in out and "updating loader" in out, out
            out = cli("update", *kernel, "-o", w / "second")
            assert "slot b confirmed" in out, out
            wait_for("SWIFTOS:SERVING forever")
            assert "SWIFTOS:FS /data fat32" in console()
            machine.kill()
            machine.wait()

            # Without the USB drive.
            shutil.copy(log, w / "first.log")
            log.unlink()
            machine = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
            wait_for("SWIFTOS:SERVING forever")
            text = console()
            assert "result=ok" in text and "Slot B" in text and "SWIFTOS:BOOT_DISK" not in text, text
            machine.kill()
            machine.wait()

            with open(disk, "rb") as f:
                head = f.read(34 * S)
                f.seek((before.sectors - 33) * S)
                after = installer.parse_table(head, f.read(33 * S), before.sectors)
            assert after.parts[0] == before.parts[0] and after.guid == before.guid
            assert [p.kind for p in after.parts] == [installer.ESP, installer.CONTROL, installer.DATA, installer.RESERVE]
        except BaseException:
            print(console()[-6000:], file=sys.stderr)
            raise
        finally:
            if machine.poll() is None:
                machine.kill()
    print("installer smoke: refusals, backup, install, trial, files, failed and good updates, loader update, "
          "test run, and start without the USB drive passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
