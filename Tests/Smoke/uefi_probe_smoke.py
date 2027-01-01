#!/usr/bin/env python3
"""Boot the UEFI probe under EDK2 and check its console and saved report."""
from __future__ import annotations

import argparse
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


def boot(qemu: str, firmware: Path, image: Path, scratch: Path, timeout: float,
         machine: str, extra: list[str]) -> str:
    nvme = scratch / "nvme.img"
    nvme.write_bytes(bytes(1 << 20))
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
    if nvme.read_bytes() != bytes(1 << 20):
        raise AssertionError("probe modified an unrelated disk")
    return output.decode("utf-8", "replace").replace("\r", "")


def expect(text: str, *patterns: str) -> None:
    for pattern in patterns:
        if not re.search(pattern, text, re.MULTILINE):
            raise AssertionError(f"missing /{pattern}/ in:\n{text}")


def stage(app: Path, scratch: Path, dtb: Path | None) -> Path:
    tree = scratch / "esp"
    shutil.rmtree(tree, ignore_errors=True)
    (tree / "EFI/BOOT").mkdir(parents=True)
    (tree / "SWIFTOS").mkdir()
    shutil.copy(app, tree / "EFI/BOOT/BOOTAA64.EFI")
    (tree / "SWIFTOS/AUTOEXIT").write_bytes(b"")
    if dtb:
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

        image = stage(args.app, scratch, dtb)
        smbios = ["-smbios", "type=1,manufacturer=LENOVO,product=83QR,"
                  "version=Yoga Slim 7 14Q8Y11,serial=SECRET123,family=Yoga Slim 7 14Q8Y11",
                  "-smbios", "type=4,manufacturer=Qualcomm,"
                  "version=Snapdragon X2 Elite Extreme - X2E96100"]
        console = boot(qemu, args.firmware, image, scratch, args.timeout,
                       "virt,gic-version=3,iommu=smmuv3", smbios)
        expect(console, r"SWIFTOS:UEFI_PROBE$", r"^cpu.el: 1$", r"^uefi.boot_current: 0x", r"^board: lenovo-yoga-slim-7x-gen11$",
               r"^soc: snapdragon-x2-glymur$", r"^soc.devicetree: lenovo,yoga-slim7x-gen11$",
               r"^acpi.cpus: 4$", r"^acpi.psci: hvc$", r"^acpi.gic_version: 3$",
               r"^acpi.timer_irq: 30$", r"^acpi.iommu_kind: smmu-v3$",
               r"^display: \d+x\d+ .*bgrx", r"^security.entropy_sources: [12]$",
               r"^saved \d+ files to \\SWIFTOS$", r"SWIFTOS:UEFI_PROBE_DONE")
        builder("--extract", "SWIFTOS", image, scratch / "out")
        files = {f.name: f.read_bytes() for f in (scratch / "out").iterdir()}
        report = files["REPORT.TXT"].decode()
        expect(report, r"^device pci [0-9a-f]{4}:[0-9a-f]{4} class=010802 .* storage ",
               r"^device pci 1af4:10[04][45] .* entropy virtio", r"^device acpi ",
               r"^dt.source: file$", r"^dt.soc_mismatch: yes$", r"^dt.cpus: 4$", r"^device dt arm,pl011 serial arm mmio=0x9000000",
               r"^memmap 7 ")
        if "SECRET123" in report:
            raise AssertionError("report leaked the SMBIOS serial number")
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

        image = stage(args.app, scratch, None)
        console = boot(qemu, args.firmware, image, scratch, args.timeout,
                       "virt,gic-version=3,virtualization=on", [])
        expect(console, r"^cpu.el: 2$", r"^acpi.psci: smc$", r"^soc: qemu-virt$",
               r"SWIFTOS:UEFI_PROBE_DONE")

    print(f"uefi probe smoke: EL1 and EL2 boots passed, {len(tables)} ACPI tables saved")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except AssertionError as error:
        print(f"uefi probe smoke failed: {error}", file=sys.stderr)
        raise SystemExit(1)
