#!/usr/bin/env python3
"""Exercise the boot menu, slots, native handoff, and serial link under EDK2."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import pty
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import tty

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tools"))
import swiftos_link as client  # noqa: E402
import bootcfg  # noqa: E402

BUILDER = [sys.executable, str(ROOT / "tools" / "build_efi_image.py")]
KEY = b"0123456789abcdef0123456789abcdef"

# Prints on QEMU's PL011, then powers off through PSCI: P, then H plus the
# first command line character and I for an initrd when x1 holds a handoff
# record, D when x0 holds a device tree, M when the MMU is on, and !.
CODE = struct.pack("<44I",
    0xd2a12009, 0x52800a0a, 0xb900012a, 0xb40001e1, 0xb940002b, 0x528aea6c, 0x72a9e84c, 0x6b0c017f,
    0x54000141, 0x5280090a, 0xb900012a, 0xf940402d, 0x394001aa, 0xb900012a, 0xf9403c2d, 0xb400006d,
    0x5280092a, 0xb900012a, 0xb4000100, 0xb940000b, 0x5281ba0c, 0x72bdbfcc, 0x6b0c017f, 0x54000061,
    0x5280088a, 0xb900012a, 0xd538424b, 0xf100217f, 0x54000060, 0xd538100b, 0x14000002, 0xd53c100b,
    0x3600006b, 0x528009aa, 0xb900012a, 0x5280042a, 0xb900012a, 0xd2800100, 0xf2b08000, 0xd538424b,
    0xf100217f, 0x54000040, 0xd4000002, 0xd4000003) + struct.pack("<I", 0x14000000)


def elf(address):
    head = b"\x7fELF\x02\x01\x01" + bytes(9) + struct.pack("<HHIQQQIHHHHHH", 2, 183, 1, address, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    return head + struct.pack("<IIQQQQQQ", 1, 5, 120, address, address, len(CODE), 8192, 4096) + CODE


def linux():
    head = bytearray(64)
    struct.pack_into("<I", head, 0, 0x14000010)
    struct.pack_into("<QQ", head, 8, 0, 4096)
    head[0x38:0x3c] = b"ARMd"
    return bytes(head) + CODE


def raw(**settings):
    return bootcfg.Payload(CODE, "raw test", settings={"args": "zed", **settings}, raw=True)


class Bench:
    def __init__(self, app, firmware, work):
        self.app, self.firmware, self.work = app, firmware, work
        self.qemu = os.environ.get("QEMU", "qemu-system-aarch64")
        self.image = work / "esp.img"

    def stage(self, default="probe", timeout=0, serial=False, autoexit=True):
        tree = self.work / "esp"
        shutil.rmtree(tree, ignore_errors=True)
        (tree / "EFI/BOOT").mkdir(parents=True)
        shutil.copy(self.app, tree / "EFI/BOOT/BOOTAA64.EFI")
        self.boot = tree / "SWIFTOS/BOOT"
        self.boot.mkdir(parents=True)
        (tree / "SWIFTOS/BASIC").touch()
        if autoexit:
            (tree / "SWIFTOS/AUTOEXIT").touch()
        bootcfg.write_menu(self.boot, default, timeout, serial)
        bootcfg.put(KEY + b"\n", self.boot / "LINK.KEY")
        return self.boot

    def command(self, serial, el=1):
        subprocess.run([*BUILDER, str(self.work / "esp"), str(self.image)], check=True)
        machine = "virt,gic-version=3" + (",virtualization=on" if el == 2 else "")
        return [self.qemu, "-machine", machine, "-cpu", "max", "-smp", "2", "-m", "1024M", "-bios", self.firmware,
                "-display", "none", "-monitor", "none", "-serial", serial, "-no-reboot", "-nic", "none", "-device", "ramfb",
                "-drive", f"if=none,id=esp,format=raw,file={self.image}", "-device", "virtio-blk-pci,drive=esp,bootindex=0"]

    def run(self, *expect, el=1):
        r = subprocess.run(self.command("stdio", el), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=120)
        text = r.stdout.decode("utf-8", "replace")
        for e in expect:
            assert e in text, f"missing {e!r} in:\n{text}"
        return text

    def saved(self, folder="SWIFTOS/BOOT"):
        out = self.work / "out"
        shutil.rmtree(out, ignore_errors=True)
        subprocess.run([*BUILDER, "--tree", "--extract", folder, str(self.image), str(out)], check=True)
        return out


def refused(link, command, payload=b""):
    try:
        link.call(command, payload, timeout=30)
    except client.Refused as e:
        return str(e)
    raise AssertionError(f"{command} was accepted")


def serial_session(b):
    """Talks to the loader through a pseudo terminal bridged to QEMU."""
    b.stage(timeout=300, serial=True, autoexit=False)
    master, slave = pty.openpty()
    tty.setraw(slave)
    q = subprocess.Popen(b.command("stdio"), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    seen = bytearray()

    # One thread per direction, so a full buffer on one side cannot stall
    # the other.
    def down():
        while data := os.read(q.stdout.fileno(), 65536):
            seen.extend(data)
            view = memoryview(data)
            while view:
                view = view[os.write(master, view):]

    def up():
        try:
            while q.poll() is None:
                if select.select([master], [], [], 0.2)[0]:
                    q.stdin.write(os.read(master, 65536))
                    q.stdin.flush()
        except (OSError, ValueError):
            pass

    threading.Thread(target=down, daemon=True).start()
    threading.Thread(target=up, daemon=True).start()
    try:
        end = time.monotonic() + 90
        path = os.ttyname(slave)
        # The menu is on the display only, so keep asking until it answers.
        while True:
            assert time.monotonic() < end and q.poll() is None, seen.decode(errors="replace")
            time.sleep(1)
            if b"BdsDxe: starting" not in seen:
                continue
            probe = client.Serial(path)
            probe.send(b"\nSWL1 0 ping\n")
            try:
                while not probe.line(1).endswith(b"OK 5"):
                    pass
                probe.exact(5, 5)
                break
            except client.LinkError:
                pass
            finally:
                probe.close()
        try:
            client.Link(client.Serial(path), b"wrong-key-wrong-key")
            raise AssertionError("wrong key accepted")
        except client.Refused:
            pass
        link = client.Link(client.Serial(path), KEY, timeout=60)
        assert link.stage == "uefi" and "stage: uefi" in link.text("info")
        rows = [l.split() for l in link.text("memmap").splitlines()]
        base = next(r[1] for r in rows if r[0] == "7")
        assert len(link.call(f"read {base} 256")) == 256
        refused(link, "read 0x9000000 16")
        refused(link, "put image " + "0" * 64, b"abcd")
        refused(link, "boot a")

        link.stage_payload(bootcfg.Payload(b.app.read_bytes(), "flashed"))
        assert "slot a" in link.text("flash")
        assert "a flashed" in link.text("status")
        link.call("confirm a")
        assert "confirmed" in refused(link, "flash a")
        link.call("once a")
        link.call("boot a")
        # The payload returns to the menu, which answers again.
        time.sleep(1)
        assert "active a" in link.text("status")

        link.stage_payload(raw(mmu="on"))
        link.call("run q")
        q.wait(60)
        time.sleep(0.5)
        assert b"PHqM!" in seen, seen[-2000:].decode(errors="replace")
    except BaseException:
        print(seen[-3000:].decode(errors="replace"), file=sys.stderr)
        raise
    finally:
        if q.poll() is None:
            q.kill()
            q.wait()
    assert (b.saved("SWIFTOS/RUN001") / "REPORT.TXT").exists(), "the payload did not run"
    out = b.saved()
    state = bootcfg.read_state(out)
    assert state["active"] == "a" and state["once"] == "a", state
    assert (out / "A/IMAGE.BIN").read_bytes() == b.app.read_bytes()
    assert bootcfg.slot_info(out, "a")["name"] == "flashed"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("app", type=Path)
    ap.add_argument("--firmware", required=True)
    args = ap.parse_args()
    with tempfile.TemporaryDirectory(prefix="swiftos-boot-") as tmp:
        b = Bench(args.app, args.firmware, Path(tmp))
        dtb = Path(tmp) / "virt.dtb"
        subprocess.run([b.qemu, "-machine", f"virt,gic-version=3,dumpdtb={dtb}", "-cpu", "max", "-m", "1024M",
                        "-display", "none"], check=True, capture_output=True)

        # A one-shot request is consumed before the payload starts.
        boot = b.stage()
        bootcfg.install(boot, raw(), "a")
        bootcfg.write_state(boot, {"once": "a"})
        b.run("SWIFTOS:BOOT raw", "PHz!")
        state = bootcfg.read_state(b.saved())
        assert state["once"] == "none" and state["trial"] == "a", state

        # The unconfirmed trial is not repeated.
        bootcfg.write_state(boot, state)
        b.run("was not confirmed", "RUN001")
        assert bootcfg.read_state(b.saved())["failed"] == "a"

        boot = b.stage(default="payload")
        bootcfg.install(boot, bootcfg.Payload(elf(0x50000000), "elf test", b"initrd", dtb.read_bytes(), {"args": "e"}), "b")
        bootcfg.write_state(boot, {"active": "b"})
        b.run("SWIFTOS:BOOT elf", "PHeID!", el=2)

        boot = b.stage(default="a")
        bootcfg.install(boot, bootcfg.Payload(linux(), "linux test", b"initrd", dtb.read_bytes(), {"args": "quiet"}), "a")
        b.run("SWIFTOS:BOOT linux", "PD!")

        boot = b.stage(default="a")
        bootcfg.install(boot, raw(), "a")
        (boot / "A/IMAGE.BIN").write_bytes(CODE + bytes(4))
        text = b.run("does not match its recorded SHA-256")
        assert "SWIFTOS:BOOT " not in text
        assert bootcfg.read_state(b.saved())["failed"] == "a"

        serial_session(b)
    print("bootloader smoke: one-shot and fallback, raw, ELF, and Linux handoff, digest check, and serial link passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
