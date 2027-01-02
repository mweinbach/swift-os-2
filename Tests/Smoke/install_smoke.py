#!/usr/bin/env python3
"""Boot an installed SwiftOS from an NVMe disk under EDK2: layout checks,
the boot guard, trial boots, hand-over from a USB drive, and the shell."""
from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from bootloader_smoke import BUILDER, Bench, bootcfg  # noqa: E402
from bringup_smoke import stand_in  # noqa: E402
import installer  # noqa: E402
import make_volume  # noqa: E402
import pack_firmware  # noqa: E402

S = 512
KEYS = {" ": "spc", "/": "slash", ".": "dot", "-": "minus", "\n": "ret"}


class Disk:
    def __init__(self, work: Path, app: Path, dtb: bytes, back: bytes):
        self.work, self.app, self.dtb, self.back = work, app, dtb, back
        self.path = work / "nvme.img"
        self.esp = work / "system"
        old = installer.blank_table(400 * 2048)
        old.parts = [installer.Part(installer.ESP, uuid.uuid4(), 2048, 256 * 2048, "EFI system partition")]
        self.table = installer.plan_layout(old, 64 << 20)
        self.system, self.control, self.data, self.reserve = self.table.parts

    def build(self, payload, active="a", once="none", autoexit=True):
        shutil.rmtree(self.esp, ignore_errors=True)
        files = installer.system_files(self.table, self.app.read_bytes(), payload, b"cmdline quiet\nacpi\n", timeout=0)
        del files[installer.LOADERS[1]]  # The image builder takes short names only.
        files["SWIFTOS/BOOT/STATE.CFG"] = installer.state_file(active=active, once=once)
        files.update({"SWIFTOS/LIVE/VMLINUZ.EFI": self.back, "SWIFTOS/LIVE/RETURN.IMG": self.back,
                      "SWIFTOS/LIVE/INITRD.IMG": b"init"})
        if autoexit:
            files["SWIFTOS/AUTOEXIT"] = b""
        for name, blob in files.items():
            (self.esp / name).parent.mkdir(parents=True, exist_ok=True)
            (self.esp / name).write_bytes(blob)
        image = self.work / "esp-build.img"
        subprocess.run([*BUILDER, "--size", "256", str(self.esp), str(image)], check=True)
        head, tail = installer.build_table(self.table)
        record = installer.encode_record({"seq": 1, "root": self.data.guid, "boot": 0, "state": "new",
                                          "epoch": 1798850000, "rtc": 0})
        with open(self.path, "wb") as f:
            f.truncate(self.table.sectors * S)
            for at, blob in ((0, head), (self.table.sectors - 33, tail),
                             (self.system.start, image.read_bytes()[2048 * S:(2048 + self.system.count) * S]),
                             (self.control.start + 8, record),
                             (self.data.start, make_volume.empty_head(self.data.size, "SWIFTDATA", 7, self.data.start)),
                             (self.reserve.start, b"reserved" * 512)):
                f.seek(at * S)
                f.write(blob)

    def read(self, start, count):
        with open(self.path, "rb") as f:
            f.seek(start * S)
            return f.read(count * S)

    def write(self, start, blob):
        with open(self.path, "r+b") as f:
            f.seek(start * S)
            f.write(blob)

    def record(self):
        return installer.newest(self.read(self.control.start, 16), str(self.data.guid))

    def outside(self):
        """Digest of everything the kernel and loader must leave alone."""
        h = hashlib.sha256()
        h.update(self.read(0, 2048))
        h.update(self.read(self.reserve.start, self.table.sectors - self.reserve.start))
        return h.hexdigest()

    def extract(self, part, folder):
        wrapped, out = self.work / "wrapped.img", self.work / "out"
        wrapped.write_bytes(bytes(2048 * S) + self.read(part.start, part.count))
        shutil.rmtree(out, ignore_errors=True)
        subprocess.run([*BUILDER, "--size", str(part.count // 2048), "--tree", "--extract", folder,
                        str(wrapped), str(out)], check=True)
        return out

    def guard(self):
        return bootcfg.load(self.extract(self.system, "SWIFTOS/BOOT") / "GUARD.CFG")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("app", type=Path)
    ap.add_argument("kernel", type=Path)
    ap.add_argument("--firmware", required=True)
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()
    kernel = args.kernel.read_bytes()

    with tempfile.TemporaryDirectory(prefix="swi-", dir="/tmp") as tmp:
        work = Path(tmp)
        b = Bench(args.app, args.firmware, work)
        machine = "virt,gic-version=3,iommu=smmuv3"
        dtb = work / "virt.dtb"
        subprocess.run([b.qemu, "-machine", f"{machine},dumpdtb={dtb}", "-cpu", "max", "-smp", "2",
                        "-m", "1024M", "-display", "none"], check=True, capture_output=True)
        dtb = dtb.read_bytes()
        d = Disk(work, args.app, dtb, stand_in(work))
        nvme = ["-drive", f"if=none,id=n,format=raw,file={d.path}", "-device", "nvme,serial=smoke,drive=n,bootindex=1"]
        base = [b.qemu, "-machine", machine, "-cpu", "max", "-smp", "2", "-m", "1024M", "-bios", args.firmware,
                "-display", "none", "-nic", "none", "-device", "ramfb", *nvme]

        def payload(options, initrd=None, **more):
            return bootcfg.Payload(kernel, "kernel", initrd=initrd, dtb=dtb,
                                   settings={"args": options, "tree": "none", **more})

        def boot(*expect, cmd=None, absent=()):
            cmd = cmd or [*base, "-monitor", "none", "-serial", "stdio", "-no-reboot"]
            r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
            text = r.stdout.decode("utf-8", "replace").replace("\r", "")
            if args.verbose:
                print(text)
            for e in expect:
                assert e in text, f"missing {e!r} in:\n{text}"
            for e in absent:
                assert e not in text, f"unexpected {e!r} in:\n{text}"
            return text

        # A healthy start, twice. The second start finds the first's record.
        body = b"kept on the internal disk\n"
        script = b"mkdir /data/saved\n" + b"+%d put /data/saved/note.txt\n" % len(body) + body + b"mkdir /system/nope\n"
        d.build(payload("id=i1 hold=0 exit=off", pack_firmware.pack({"swiftos/fs": script})))
        before = d.outside()
        text = boot("SWIFTOS:INSTALLED layout=ok boot=0 state=new",
                    f"root={d.data.guid} control={d.control.guid} boot=1",
                    f"SWIFTOS:INSTALL root={d.data.guid}", "mib=64", "SWIFTOS:FSTEST /data selftest step=passed",
                    "SWIFTOS:FSOUT error read-only", "SWIFTOS:FSSCRIPT ran=3 failed=1",
                    "SWIFTOS:HEALTH boot=1 state=up seq=2", "SWIFTOS:DRIVERS up=2 down=0", "SWIFTOS:BRINGUP_OK")
        assert re.search(r"SWIFTOS:FS /system fat32 .* rw=0", text), text
        assert re.search(r"SWIFTOS:FS /data fat32 .* rw=1", text), text
        assert re.search(r"SWIFTOS:CLOCK 2027-01-0", text), text
        assert d.record()["state"] == "up" and d.record()["boot"] == 1, d.record()
        assert d.guard()["armed"] == "1"
        boot("SWIFTOS:GUARD boot=1 slot=a result=ok", "previous=1 was=up", "SWIFTOS:FS boot=2",
             "SWIFTOS:HEALTH boot=2 state=up")
        assert d.outside() == before, "wrote outside the installation"
        assert (d.extract(d.data, "saved") / "note.txt").read_bytes() == body

        # A start that never reported in leads to the link.
        d.build(payload("id=i2 hold=0 exit=off fault"))
        boot("SWIFTOS:FAULT vector=")
        boot("SWIFTOS:GUARD boot=1 slot=a result=failed", absent=("SWIFTOS:ID=i2",))
        g = d.guard()
        assert g["armed"] == "0" and g["last"] == "failed", g

        # A trial of an unconfirmed slot comes back by itself.
        d.build(payload("id=i3 hold=0 stay=forever"), active="none", once="a")
        boot("boot=1 trial", "SWIFTOS:SERVING trial", "SWIFTOS:TRIAL over", "SWIFTOS:HEALTH boot=1 state=link",
             "SWIFTOS:EXIT=reset")
        boot("SWIFTOS:GUARD boot=1 slot=a result=link", absent=("SWIFTOS:ID=i3",))

        # A data partition marked read-only stops the start in the loader.
        d.build(payload("id=i4 hold=0 exit=off"))
        d.data.flags = 1 << 60
        head, tail = installer.build_table(d.table)
        d.data.flags = 0
        d.write(0, head)
        d.write(d.table.sectors - 33, tail)
        boot("SWIFTOS:INSTALLED layout=locked", "Starting the USB link", absent=("SWIFTOS:ID=i4",))

        # A USB drive hands over to the installed loader.
        d.build(payload("id=i5 hold=0 exit=off"))
        slot = b.stage(default="disk")
        (slot / "NEXT.CFG").write_text(f"{d.system.guid}\n")
        cmd = b.command("stdio")
        cmd[cmd.index("-machine") + 1] = machine
        boot("SWIFTOS:BOOT_DISK", "SWIFTOS:INSTALLED layout=ok", "SWIFTOS:ID=i5", "state=up", cmd=[*cmd, *nvme])

        # The resident shell, driven from a USB keyboard.
        d.build(payload("id=i6 hold=0 stay=forever start=usb"))
        log, mon = work / "serial.log", work / "mon"
        q = subprocess.Popen([*base, "-serial", f"file:{log}", "-monitor", f"unix:{mon},server,nowait", "-no-reboot",
                              "-device", "qemu-xhci", "-device", "usb-kbd"], stdin=subprocess.DEVNULL)
        try:
            seen = lambda: log.read_text(errors="replace") if log.exists() else ""  # noqa: E731
            end = time.monotonic() + 90
            while "SWIFTOS:SERVING forever" not in seen():
                assert time.monotonic() < end and q.poll() is None, seen()
                time.sleep(0.3)
            time.sleep(1)
            s = socket.socket(socket.AF_UNIX)
            s.connect(str(mon))
            for ch in "store hello.txt typed here\nmkdir docs\npoweroff\n":
                s.sendall(f"sendkey {KEYS.get(ch, ch)}\n".encode())
                time.sleep(0.12)
            try:
                q.wait(40)
            except subprocess.TimeoutExpired:
                raise AssertionError(f"the shell did not power off:\n{seen()}") from None
            assert "SWIFTOS:EXIT=off" in seen(), seen()
        finally:
            if q.poll() is None:
                q.kill()
                q.wait()
        assert d.record()["state"] == "up"
    print("install smoke: installed boot, fenced writes, boot guard, trial, locked partition, hand-over, and shell passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
