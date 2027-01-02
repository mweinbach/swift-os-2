#!/usr/bin/env python3
"""Start the relocatable kernel through the bootloader under EDK2 and check
its output, fault report, and hand-back to a stand-in for live Linux."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from bootloader_smoke import BUILDER, Bench, bootcfg  # noqa: E402
import make_volume  # noqa: E402
import pack_firmware  # noqa: E402


def stand_in(work: Path) -> bytes:
    clang = os.environ.get("CLANG", "clang")
    objcopy = os.environ.get("LLVM_OBJCOPY", "llvm-objcopy")
    subprocess.run([clang, "--target=aarch64-none-none-elf", "-c", str(Path(__file__).with_name("return_kernel.S")),
                    "-o", str(work / "r.o")], check=True)
    subprocess.run([objcopy, "-O", "binary", "-j", ".text", str(work / "r.o"), str(work / "r.bin")], check=True)
    return (work / "r.bin").read_bytes()


def file_system(b, kernel, dtb, machine, verbose):
    """Mounts a USB drive, writes inside its container, and checks that
    nothing outside the container changed."""
    work = b.work / "files"
    seed, drive = work / "seed", work / "drive"
    (seed / "notes").mkdir(parents=True)
    (seed / "notes/from the host.txt").write_text("seeded on the host\n")
    (drive / "SWIFTOS").mkdir(parents=True)
    (drive / "OTHER.BIN").write_bytes(bytes(range(256)) * 400)
    image = drive / "SWIFTOS/DATA.IMG"
    with open(os.devnull, "w") as quiet:
        subprocess.run([sys.executable, make_volume.__file__, str(image), "--size", "40M", "--from", str(seed)],
                       check=True, stdout=quiet)
    disk = work / "disk.img"
    subprocess.run([*BUILDER, str(drive), str(disk)], check=True)
    before = disk.read_bytes()
    body = b"kept by the kernel\n"
    script = (b'ls /\ncat "/data/notes/from the host.txt"\nmkdir /data/saved\n'
              + b"+%d put /data/saved/written-in-guest.txt\n" % len(body) + body
              + b"stat /data/saved/written-in-guest.txt\ncat /boot/hello.txt\nmkdir /usb/nope\n")
    initrd = pack_firmware.pack({"swiftos/fs": script, "hello.txt": b"from the archive\n"})
    bootcfg.install(b.stage(default="a"), bootcfg.Payload(
        kernel, "kernel", initrd=initrd, dtb=dtb,
        settings={"args": "hold=0 exit=off start=fs epoch=1798850000", "tree": "none"}), "a")
    cmd = b.command("stdio")
    cmd[cmd.index("-machine") + 1] = machine
    cmd += ["-device", "qemu-xhci", "-drive", f"if=none,id=u,format=raw,file={disk}", "-device", "usb-storage,drive=u"]
    r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
    text = r.stdout.decode("utf-8", "replace").replace("\r", "")
    if verbose:
        print(text)
    for e in ("SWIFTOS:FS /boot archive files=2 status=ok", "SWIFTOS:FSTEST /tmp selftest step=passed",
              "SWIFTOS:FS /usb fat32", "complete=1", "SWIFTOS:FSTEST /data selftest step=passed", "SWIFTOS:FS boot=1",
              "SWIFTOS:FSOUT d 0 data", "SWIFTOS:FSOUT seeded on the host", "modified=2027-01-0",
              "SWIFTOS:FSOUT from the archive", "SWIFTOS:FSOUT error read-only",
              "SWIFTOS:FSSCRIPT ran=7 failed=1", "SWIFTOS:DRIVERS up=2 down=0", "SWIFTOS:BRINGUP_OK"):
        assert e in text, f"missing {e!r} in:\n{text}"
    assert re.search(r"SWIFTOS:FS /usb fat32 .* rw=0", text) and re.search(r"SWIFTOS:FS /data fat32 .* rw=1", text), text

    after, inner = disk.read_bytes(), image.read_bytes()
    at = before.index(inner[:4096])
    assert before[:at] == after[:at] and before[at + len(inner):] == after[at + len(inner):], "wrote outside DATA.IMG"
    changed = after[at:at + len(inner)]
    assert changed != inner
    # The extractor expects a partition at its usual offset.
    wrapped = work / "inner.img"
    wrapped.write_bytes(bytes(2048 * 512) + changed)
    out = work / "out"
    subprocess.run([*BUILDER, "--tree", "--extract", "saved", str(wrapped), str(out)], check=True)
    assert (out / "written-in-guest.txt").read_bytes() == body


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("app", type=Path)
    ap.add_argument("kernel", type=Path)
    ap.add_argument("--firmware", required=True)
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()
    kernel = args.kernel.read_bytes()

    with tempfile.TemporaryDirectory(prefix="swiftos-bringup-") as tmp:
        b = Bench(args.app, args.firmware, Path(tmp))
        back = stand_in(Path(tmp))

        def tree(el):
            dtb = Path(tmp) / f"virt{el}.dtb"
            machine = "virt,gic-version=3" + (",virtualization=on" if el == 2 else "")
            subprocess.run([b.qemu, "-machine", f"{machine},dumpdtb={dtb}", "-cpu", "max", "-smp", "2",
                            "-m", "1024M", "-display", "none"], check=True, capture_output=True)
            return dtb.read_bytes()

        def boot(options, el=1, dtb=True, ret=True, expect=(), **settings):
            slot = b.stage(default="a")
            live = slot.parent / "LIVE"
            live.mkdir()
            (live / "D00.DTB").write_bytes(tree(el))
            (live / "BOOT.CFG").write_text("cmdline quiet\n" + ("acpi\n" if dtb else "force D00.DTB\n"))
            (live / "RETURN.IMG").write_bytes(back)
            (live / "INITRD.IMG").write_bytes(b"init")
            if ret:
                settings["return"] = "link"
            settings["args"] = options
            settings["tree"] = "none"
            bootcfg.install(slot, bootcfg.Payload(kernel, "kernel", dtb=tree(el) if dtb else None,
                                                  settings=settings), "a")
            text = b.run("SWIFTOS:BOOT swiftos", *expect, el=el).replace("\r", "")
            if args.verbose:
                print(text)
            return text

        good = ("SWIFTOS:BOOT", "SWIFTOS:ID=t1", "SWIFTOS:BSS_OK", "SWIFTOS:DATA_OK", "SWIFTOS:CPUS=2",
                "SWIFTOS:GIC d=0x8000000 r=0x80a0000", "SWIFTOS:FDT_OK", "SWIFTOS:WATCHDOG=none",
                "SWIFTOS:ENTROPY=rndr", "SWIFTOS:RAM_OK", "SWIFTOS:GIC_OK", "SWIFTOS:IRQ_OK sgi=1 spi=",
                "SWIFTOS:SMP_OK cpus=2/2 online=2", "SWIFTOS:MACHINE cpu cores=2", "SWIFTOS:GRAPH devices=",
                "SWIFTOS:DISPATCH_OK", "SWIFTOS:DMA_OK", "SWIFTOS:EL0_OK", "SWIFTOS:BRINGUP_OK",
                "SWIFTOS:QUIESCED stopped=1 gic=restored")

        # Entry at EL2, as on Snapdragon laptops, and back out at EL2.
        text = boot("id=t1 hold=0", el=2, load="0x50000000",
                    expect=(*good, "SWIFTOS:EL1 entered=EL2", "psci=smc", "SWIFTOS:IMAGE=0x50001000",
                            "SWIFTOS:TIMER_OK phys irq=30", "SWIFTOS:EXIT=link"))
        returned = text.split("RETURNED EL2\n", 1)
        assert len(returned) == 2, text
        assert "SWIFTOS:ID=t1" in returned[1] and "SWIFTOS:BRINGUP_OK" in returned[1], text
        assert re.search(r"SWIFTOS:DISPLAY=\d+x\d+ (bgrx|rgbx) 0x[0-9a-f]+\+0x[0-9a-f]+\n", returned[1]), text
        assert re.search(r"P5 \d+ \d+", returned[1]), text
        assert re.search(r"SWIFTOS:CPU1 mpidr=0x1 cluster=0 cap=1024 midr=0x[0-9a-f]+ el=2 ticks=\d+ ipi=1\n",
                         returned[1]), text

        # A fault is reported with its position in the image.
        text = boot("id=t2 hold=0 fault", expect=("SWIFTOS:EL1 entered=EL1", "psci=hvc"))
        returned = text.split("RETURNED EL1\n", 1)
        assert len(returned) == 2, text
        assert "SWIFTOS:FAULT vector=4 ec=0x3c" in returned[1], text
        assert re.search(r"SWIFTOS:FAULT pc=0x[0-9a-f]+ image\+0x[0-9a-f]{1,6} ", returned[1]), text
        assert "BRINGUP_OK" not in text

        # Without a device tree the ACPI facts from the handoff record remain.
        text = boot("hold=0", dtb=False, expect=("RETURNED EL1\n", "SWIFTOS:FDT=none", "SWIFTOS:GIC d=0x8000000",
                                                 "psci=hvc", "SWIFTOS:RAM_OK", "SWIFTOS:IRQ=skipped",
                                                 "SWIFTOS:BRINGUP_OK"))

        # Without a return kernel the run ends through PSCI.
        text = boot("id=t1 hold=1 exit=off timer=virt", ret=False,
                    expect=(*good, "SWIFTOS:TIMER_OK virt irq=27", "SWIFTOS:EXIT=off after 1s"))
        assert "RETURNED" not in text

        # PCIe, NVMe, and xHCI behind an SMMUv3.
        machine = "virt,gic-version=3,iommu=smmuv3"
        dtb = Path(tmp) / "smmu.dtb"
        subprocess.run([b.qemu, "-machine", f"{machine},dumpdtb={dtb}", "-cpu", "max", "-smp", "2",
                        "-m", "1024M", "-display", "none"], check=True, capture_output=True)
        bootcfg.install(b.stage(default="a"), bootcfg.Payload(
            kernel, "kernel", dtb=dtb.read_bytes(),
            settings={"args": "hold=0 exit=off start=smmu,pcie,usb stay=1", "tree": "none"}), "a")
        cmd = b.command("stdio")
        cmd[cmd.index("-machine") + 1] = machine
        disk = Path(tmp) / "disk.img"
        disk.write_bytes(b.image.read_bytes())
        cmd += ["-device", "qemu-xhci", "-device", "usb-kbd",
                "-drive", f"if=none,id=u,format=raw,file={disk},snapshot=on", "-device", "usb-storage,drive=u",
                "-drive", f"if=none,id=n,format=raw,file={disk},snapshot=on",
                "-device", "nvme,serial=smoke,drive=n"]
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
        text = r.stdout.decode("utf-8", "replace").replace("\r", "")
        if args.verbose:
            print(text)
        for e in ("SWIFTOS:smmuv3 step=10 status=ok", "SWIFTOS:NVME model=QEMU_NVMe_Ctrl", "SWIFTOS:usb-storage step=6",
                  "SWIFTOS:USB keyboard ready", "SWIFTOS:DRIVERS up=3 down=0", "SWIFTOS:BRINGUP_OK"):
            assert e in text, f"missing {e!r} in:\n{text}"
        assert len(re.findall(r"SWIFTOS:SMMU sid=0x[0-9a-f]+ isolated", text)) == 2, text
        assert text.count("SWIFTOS:FAT entries=2 status=ok EFI/ SWIFTOS/") == 2, text
        assert "smmu fault" not in text, text

        file_system(b, kernel, dtb.read_bytes(), machine, args.verbose)
    print("bringup smoke: relocated kernel at EL1 and EL2, memory, interrupts, second CPU, EL0 thread, "
          "screen snapshot, fault report, return, PCIe, NVMe, and USB drivers behind an SMMU, and files passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
