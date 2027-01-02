#!/usr/bin/env python3
"""Boot the UEFI probe under EDK2 and check its console and saved report."""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

BUILDER = Path(__file__).resolve().parents[2] / "tools" / "build_efi_image.py"


def builder(*args) -> None:
    subprocess.run([sys.executable, str(BUILDER), *map(str, args)], check=True)


FIRMWARE_BLOB = b"\x7fELF" + bytes(range(256)) * 6000  # Spans several copy chunks.


def internal_disk(scratch: Path) -> Path:
    tree = scratch / "internal"
    (tree / "EFI/OEM").mkdir(parents=True)
    (tree / "EFI/OEM/ADSP.MBN").write_bytes(FIRMWARE_BLOB)
    (tree / "PRIVATE.TXT").write_bytes(b"personal")
    image = scratch / "nvme.img"
    builder(tree, image)
    return image


def boot(qemu: str, firmware: Path, image: Path, scratch: Path, timeout: float,
         machine: str, extra: list[str]) -> str:
    nvme = scratch / "nvme.img"
    before = hashlib.sha256(nvme.read_bytes()).digest()
    cmd = [qemu, "-machine", machine, "-cpu", "max", "-smp", "4", "-m", "1024M",
           "-bios", str(firmware), "-display", "none", "-monitor", "none",
           "-serial", "stdio", "-no-reboot", "-nic", "none",
           "-drive", f"if=none,id=esp,format=raw,file={image}",
           "-device", "virtio-blk-pci,drive=esp,bootindex=0",
           "-drive", f"if=none,id=nv,format=raw,file={nvme}",
           "-device", "nvme,drive=nv,serial=swiftos0",
           "-device", "ramfb", "-device", "virtio-rng-pci", *extra]
    try:
        result = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=timeout)
        output = result.stdout
    except subprocess.TimeoutExpired as error:
        raise AssertionError("probe timed out:\n" + (error.stdout or b"").decode("utf-8", "replace"))
    if hashlib.sha256(nvme.read_bytes()).digest() != before:
        raise AssertionError("probe modified an unrelated disk")
    return output.decode("utf-8", "replace").replace("\r", "")


def expect(text: str, *patterns: str) -> None:
    for pattern in patterns:
        if not re.search(pattern, text, re.MULTILINE):
            raise AssertionError(f"missing /{pattern}/ in:\n{text}")


def stage(app: Path, scratch: Path, dtb: Path | None, live: str | None = None) -> Path:
    tree = scratch / "esp"
    shutil.rmtree(tree, ignore_errors=True)
    (tree / "EFI/BOOT").mkdir(parents=True)
    (tree / "SWIFTOS").mkdir()
    shutil.copy(app, tree / "EFI/BOOT/BOOTAA64.EFI")
    (tree / "SWIFTOS/AUTOEXIT").write_bytes(b"")
    if live:
        # The probe stands in for the kernel, so the handoff can be checked
        # without downloading Linux.
        (tree / "SWIFTOS/LIVE").mkdir()
        (tree / "SWIFTOS/BASIC").write_bytes(b"")
        (tree / "SWIFTOS/LIVE/BOOT.CFG").write_text(live)
        shutil.copy(app, tree / "SWIFTOS/LIVE/VMLINUZ.EFI")
        shutil.copy(dtb, tree / "SWIFTOS/LIVE/D00.DTB")
    elif dtb:
        shutil.copy(dtb, tree / "SWIFTOS/BOARD.DTB")
    image = scratch / "esp.img"
    builder(tree, image)
    return image


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("--firmware", type=Path, required=True)
    parser.add_argument("--timeout", type=float, default=90.0)
    parser.add_argument("--keep", type=Path, help="copy saved files here")
    args = parser.parse_args()
    qemu = os.environ.get("QEMU", "qemu-system-aarch64")

    with tempfile.TemporaryDirectory(prefix="swiftos-uefi-") as tmp:
        scratch = Path(tmp)
        dtb = scratch / "virt.dtb"
        subprocess.run([qemu, "-machine", f"virt,gic-version=3,dumpdtb={dtb}", "-cpu", "max",
                        "-smp", "4", "-display", "none"], check=True, capture_output=True)

        internal_disk(scratch)
        image = stage(args.app, scratch, dtb)
        smbios = ["-smbios", "type=1,manufacturer=LENOVO,product=83QR,"
                  "version=Yoga Slim 7 14Q8Y11,serial=SECRET123,family=Yoga Slim 7 14Q8Y11",
                  "-smbios", "type=4,manufacturer=Qualcomm,"
                  "version=Snapdragon X2 Elite Extreme - X2E96100",
                  "-device", "qemu-xhci", "-device", "usb-kbd"]
        console = boot(qemu, args.firmware, image, scratch, args.timeout,
                       "virt,gic-version=3,iommu=smmuv3", smbios)
        expect(console, r"SWIFTOS:UEFI_PROBE$", r"^cpu.el: 1$", r"^uefi.boot_current: 0x", r"^board: lenovo-yoga-slim-7x-gen11$",
               r"^soc: snapdragon-x2-glymur$", r"^soc.devicetree: lenovo,yoga-slim7x-gen11$",
               r"^acpi.cpus: 4$", r"^acpi.psci: hvc$", r"^acpi.gic_version: 3$",
               r"^acpi.timer_irq: 30$", r"^acpi.iommu_kind: smmu-v3$",
               r"^display: \d+x\d+ .*bgrx", r"^security.entropy_sources: [12]$",
               r"^saved \d+ files to \\SWIFTOS\\RUN001$", r"SWIFTOS:UEFI_PROBE_DONE")
        builder("--extract", "SWIFTOS/RUN001", image, scratch / "out")
        files = {f.name: f.read_bytes() for f in (scratch / "out").iterdir()}
        report = files["REPORT.TXT"].decode()
        expect(report, r"^device pci [0-9a-f]{4}:[0-9a-f]{4} class=010802 .* storage ",
               r"^device pci 1af4:10[04][45] .* entropy virtio", r"^device acpi ",
               r"^dt.source: file$", r"^dt.soc_mismatch: yes$", r"^dt.cpus: 4$", r"^device dt arm,pl011 serial arm mmio=0x9000000",
               r"^memmap 7 ")
        capture = files["CAPTURE.TXT"].decode()
        if "SECRET123" in report + capture or b"SECRET123" in files["SMBIOS.BIN"]:
            raise AssertionError("capture leaked the SMBIOS serial number")
        if b"LENOVO" not in files["SMBIOS.BIN"]:
            raise AssertionError("SMBIOS copy lost the manufacturer")
        if files["STATUS.TXT"] != b"complete\n":
            raise AssertionError(f"capture stopped at {files['STATUS.TXT']!r}")
        expect(capture, r"^reg name=id_aa64mmfr0_el1 value=0x[1-9a-f]", r"^reg name=sctlr_elx value=0x",
               r"^cache level=1 ", r"^config guid=8868e871-", r"^acpi .* sig=FACP .* checksum_ok=1$",
               r"^gop index=0 ", r"^mode gop=0 ", r"^pci .* config=361b1000", r"^bar .* size=0x",
               r"^block .* boot=1 ", r"^var .* name=BootCurrent .* value=",
               r"^protocol guid=964e5b22-6459-11d2-8e39-00a0c969723b ",
               r"^usb device=1201.* product=QEMU%20USB%20Keyboard hid=0501",
               r"^file .* path=/efi/oem/adsp.mbn firmware=1 saved=FW0.BIN$",
               r"^bootenv system_table=0x.* usbfn=0 usbhost=[1-9].* serial=[1-9].* path=",
               r"^usbhost speed=\d ports=[1-9]\d* .* status=(?:[0-9a-f]{4},)*[0-9a-f]{3}[13579bdf]", r"^serial .* baud=\d+",
               r"^bootentry name=Boot0001 .* desc=\S+ path=", r"^image .* guid=[0-9a-f-]{36}.* module=\S+")
        if re.search(r"^var .* name=Boot0000 .* value=", capture, re.M) or "private.txt" in capture:
            raise AssertionError("capture recorded data outside its allowlist")
        if files.get("FW0.BIN") != FIRMWARE_BLOB:
            raise AssertionError("copied firmware differs from the source")
        tables = [v for k, v in files.items() if k.endswith(".AML")]
        signatures = {t[:4] for t in tables}
        if not {b"DSDT", b"FACP", b"APIC", b"GTDT", b"MCFG", b"IORT"} <= signatures:
            raise AssertionError(f"missing saved ACPI tables: {signatures}")
        for t in tables:
            if len(t) != struct.unpack_from("<I", t, 4)[0] or sum(t) & 0xFF:
                raise AssertionError(f"corrupt saved table {t[:4]!r}")
        if args.keep:
            args.keep.mkdir(parents=True, exist_ok=True)
            for name, content in files.items():
                (args.keep / name).write_bytes(content)
            (args.keep / "console.log").write_text(console)

        image = stage(args.app, scratch, dtb, live=(
            "cmdline quiet\nnowait\n"
            "match D01.DTB|snapdragon-x2-glymur||virt\n"
            "match D02.DTB|qemu-virt|lenovo|virt\n"
            "match D00.DTB|qemu-virt|qemu|VIRT\n"))
        console = boot(qemu, args.firmware, image, scratch, args.timeout,
                       "virt,gic-version=3,virtualization=on", [])
        expect(console, r"^cpu.el: 2$", r"^acpi.psci: smc$", r"^soc: qemu-virt$",
               r"^Starting live Linux capture with D00.DTB\.$", r"^dt.source: firmware$",
               r"^failed: kernel returned 0x0$", r"SWIFTOS:UEFI_PROBE_DONE")

    print(f"uefi probe smoke: EL1 and EL2 boots and live handoff passed, {len(tables)} ACPI tables saved")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except AssertionError as error:
        print(f"uefi probe smoke failed: {error}", file=sys.stderr)
        raise SystemExit(1)
