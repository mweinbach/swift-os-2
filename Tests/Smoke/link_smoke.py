#!/usr/bin/env python3
"""Boot the USB link in QEMU and drive it with tools/swiftos_link.py.

A USB network adapter stands in for the cable, and a virtio console for the
gadget's serial port. Needs network access on first use for the kernel.
"""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tools"))
import swiftos_link as client  # noqa: E402
import bootcfg  # noqa: E402
import live  # noqa: E402

BUILDER = [sys.executable, str(ROOT / "tools" / "build_efi_image.py")]


def run(*cmd, **kw):
    return subprocess.run([str(c) for c in cmd], check=True, **kw)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def initramfs(script):
    c = live.Cpio()
    c.dir("bin")
    c._entry("dev/console", 0o020600, rdev=(5, 1))
    c.file("bin/busybox", (ROOT / ".build/live/cache/busybox.static").read_bytes(), 0o755)
    c.file("init", script.encode(), 0o755)
    return c.finish()


class Fastboot:
    def __init__(self, port):
        self.s = client.TCP("127.0.0.1", port)
        self.s.send(b"FB01")
        assert self.s.exact(4, 10) == b"FB01"

    def send(self, data):
        self.s.send(struct.pack(">Q", len(data)) + data)

    def reply(self):
        info = []
        while True:
            r = self.s.exact(struct.unpack(">Q", self.s.exact(8, 60))[0], 60)
            if r[:4] != b"INFO":
                return r[:4].decode(), r[4:].decode(), info
            info.append(r[4:].decode())

    def cmd(self, text):
        self.send(text.encode())
        return self.reply()


def checksum(b):
    b = b + b"\0" * (len(b) % 2)
    total = sum(struct.unpack(f">{len(b) // 2}H", b))
    while total >> 16:
        total = (total & 0xffff) + (total >> 16)
    return struct.pack(">H", ~total & 0xffff)


class Wire:
    """The far end of a second USB network adapter, spoken in raw frames."""
    mac = bytes.fromhex("025357aa0007")
    ip6 = socket.inet_pton(socket.AF_INET6, "fe80::1234")

    def __init__(self):
        self.s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.s.bind(("127.0.0.1", 0))
        self.s.settimeout(0.5)
        self.peer = ("127.0.0.1", free_port())
        self.ip = b""

    def netdev(self):
        return (f"dgram,id=w,local.type=inet,local.host=127.0.0.1,local.port={self.peer[1]},"
                f"remote.type=inet,remote.host=127.0.0.1,remote.port={self.s.getsockname()[1]}")

    def send(self, frame):
        self.s.sendto(frame, self.peer)

    def udp4(self, src, dst, sport, dport, data):
        ip = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 28 + len(data), 1, 0, 64, 17, 0, src, dst)
        ip = ip[:10] + checksum(ip) + ip[12:]
        self.send(b"\xff" * 6 + self.mac + b"\x08\x00" + ip + struct.pack(">HHHH", sport, dport, 8 + len(data), 0) + data)

    def send6(self, mac, dst, proto, body, at):
        body = body[:at] + checksum(self.ip6 + dst + struct.pack(">IxxxB", len(body), proto) + body) + body[at + 2:]
        self.send(mac + self.mac + b"\x86\xdd" + struct.pack(">IHBB16s16s", 6 << 28, len(body), proto, 255, self.ip6, dst) + body)

    def udp6(self, sport, dport, data):
        group = socket.inet_pton(socket.AF_INET6, "ff02::1")
        self.send6(b"\x33\x33" + group[-4:], group, 17, struct.pack(">HHHH", sport, dport, 8 + len(data), 0) + data, 6)

    def ask(self, send, port, want=None):
        """Repeats `send` until a datagram for `port` arrives."""
        for _ in range(20):
            send()
            end = time.monotonic() + 1
            while time.monotonic() < end:
                try:
                    f = self.s.recv(4096)
                except socket.timeout:
                    continue
                kind = f[12:14]
                if kind == b"\x08\x06" and f[21] == 1 and f[38:42] == self.ip:
                    self.send(f[6:12] + self.mac + f[12:20] + b"\0\2" + self.mac + f[38:42] + f[22:32])
                elif kind == b"\x86\xdd" and f[20] == 58 and f[54] == 135 and f[62:78] == self.ip6:
                    self.send6(f[6:12], f[22:38], 58, b"\x88\0\0\0\x60\0\0\0" + self.ip6 + b"\x02\x01" + self.mac, 2)
                elif kind == b"\x08\x00" and f[23] == 17:
                    o, src = 14 + (f[14] & 15) * 4, f[26:30]
                    if struct.unpack(">H", f[o + 2:o + 4])[0] == port and want in (None, src):
                        return f[o + 8:]
                elif kind == b"\x86\xdd" and f[20] == 17 and struct.unpack(">H", f[56:58])[0] == port:
                    return f[62:]
        raise AssertionError(f"no datagram for port {port}")

    def dhcp(self, kind, extra=b""):
        head = struct.pack(">BBBBIHH16x16s192xI", 1, 1, 6, 0, 0x1234, 0, 0x8000, self.mac, 0x63825363)
        packet = (head + bytes([53, 1, kind]) + extra + b"\xff").ljust(300, b"\0")
        # QEMU's own DHCP server shares the bridge, so only ours counts.
        return self.ask(lambda: self.udp4(bytes(4), b"\xff" * 4, 68, 67, packet), 68, SERVER)


SERVER = socket.inet_aton(client.ADDRESS)


def check_wire(w):
    offer = w.dhcp(1)
    assert offer[240:243] == bytes([53, 1, 2]) and offer[16:19] == SERVER[:3], offer.hex()
    w.ip = offer[16:20]
    ack = w.dhcp(3, bytes([50, 4]) + w.ip + bytes([54, 4]) + SERVER)
    assert ack[240:243] == bytes([53, 1, 5]) and ack[16:20] == w.ip, ack.hex()
    expect = f"SWL1! swiftos-link 1 linux {client.PORT}".encode()
    assert w.ask(lambda: w.udp4(w.ip, b"\xff" * 4, 40000, client.DISCOVERY, b"SWL1?"), 40000).startswith(expect)
    assert w.ask(lambda: w.udp6(40001, client.DISCOVERY, b"SWL1?"), 40001).startswith(expect)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--firmware", required=True)
    ap.add_argument("--keep", type=Path)
    ap.add_argument("--hold", action="store_true", help="leave the machine running for manual use")
    args = ap.parse_args()
    qemu = os.environ.get("QEMU", "qemu-system-aarch64")
    app = ROOT / ".build/uefi/probe.efi"

    with tempfile.TemporaryDirectory(prefix="swl-", dir="/tmp") as tmp:
        w = Path(tmp)
        os.environ["SWIFTOS_LINK_KEY"] = str(w / "key")
        drive = w / "drive"
        drive.mkdir()
        run(sys.executable, ROOT / "tools/swiftos_capture.py", "prepare", drive, "--force", "-y", "--no-build",
            "--live", "--board", "acpi", "--default", "link", "--menu-timeout", "1",
            "--kernel-args=console=ttyAMA0 swiftos.linktty=hvc0", stdout=subprocess.DEVNULL)
        for extra in ("COLLECT-WINDOWS.cmd", "SWIFTOS-README.txt", "SWIFTOS/collect-linux.sh", "SWIFTOS/collect-windows.ps1"):
            (drive / extra).unlink()
        usb = w / "usb.img"
        run(*BUILDER, "--size", "256", drive, usb)

        port, fbport = free_port(), free_port()
        log = w / "console.log"
        cmd = [qemu, "-machine", "virt,gic-version=3", "-cpu", "cortex-a76", "-smp", "4", "-m", "2048M",
             "-bios", args.firmware, "-display", "none", "-monitor", "none", "-serial", f"file:{log}",
             "-device", "ramfb", "-device", "qemu-xhci", "-drive", f"if=none,id=u,format=raw,file={usb}",
             "-device", "usb-storage,drive=u,bootindex=0",
             "-netdev", f"user,id=n,net=10.83.87.0/24,host=10.83.87.2,dhcpstart=10.83.87.9"
             f",hostfwd=tcp:127.0.0.1:{port}-10.83.87.1:{client.PORT},hostfwd=tcp:127.0.0.1:{fbport}-10.83.87.1:5554",
             "-device", "usb-net,netdev=n", "-device", "virtio-serial-pci",
             "-chardev", f"socket,id=c,path={w}/tty,server=on,wait=off", "-device", "virtconsole,chardev=c"]
        wire = Wire()
        cmd += ["-netdev", wire.netdev(), "-device", "usb-net,netdev=w,mac=52:54:00:12:34:99"]
        # EDK2 hides the device tree, so keep QEMU's for the kernel test.
        dtb = w / "virt.dtb"
        run(cmd[0], "-machine", f"{cmd[2]},dumpdtb={dtb}", *cmd[3:], capture_output=True)
        machine = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)

        def console():
            return log.read_text(errors="replace") if log.exists() else ""

        def wait_for(text, count=1, limit=240):
            end = time.monotonic() + limit
            while console().count(text) < count:
                assert time.monotonic() < end and machine.poll() is None, f"never saw {text!r}"
                time.sleep(0.5)

        def cli(*a, ok=True):
            r = subprocess.run([sys.executable, str(ROOT / "tools/swiftos_link.py"), "--host", f"127.0.0.1:{port}",
                                "--wait", "120", *map(str, a)], capture_output=True, text=True)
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

        try:
            wait_for("joined")
            if args.hold:
                print(f"SWIFTOS_LINK=127.0.0.1:{port} SWIFTOS_LINK_KEY={w}/key fastboot={fbport} {w}", flush=True)
                machine.wait()
                return 0

            check_wire(wire)

            raw = client.TCP("127.0.0.1", port)
            raw.send(b"SWL1 0 status\n")
            assert raw.line(10).startswith(b"ERR"), "status answered without a key"
            raw.close()
            try:
                client.Link(client.TCP("127.0.0.1", port), b"x" * 32)
                raise AssertionError("wrong key accepted")
            except client.Refused:
                pass

            info = cli("info")
            assert "stage: linux" in info and "carrier=1" in info, info
            link = connect()
            assert link.text("sh echo $((6*7))").strip() == "42"
            assert "capture LINK001" in info, info
            assert "link: ready" in link.text("sh sleep 3; cat /mnt/drive/SWIFTOS/LINK001/link.log")
            assert link.text("peek 0x9000fe0 1").split()[1] == "0x00000011"
            assert len(link.call("read 0x9000000 64")) == 64
            assert "off" in refused(link, "poke 0x9000000 1")
            refused(link, "read 0x40000000 64")
            refused(link, "get ../x")
            refused(link, "get BOOT/LINK.KEY")
            refused(link, "after reboot")
            refused(link, "put image " + "0" * 64, b"data")

            # The same protocol over a serial line.
            s = socket.socket(socket.AF_UNIX)
            s.connect(str(w / "tty"))
            t = client.TCP.__new__(client.TCP)
            t.buffer, t.sock, t.name = b"", s, "tty"
            serial = client.Link(t, bootcfg.read_key(w / "key"))
            assert "stage: linux" in serial.text("status")
            serial.close()

            blob = os.urandom(3 << 20)
            link.call(f"upload blob.bin {hashlib.sha256(blob).hexdigest()}", blob)
            assert link.call("get FILES/blob.bin") == blob

            out = w / "pulled"
            cli("capture", "-o", out)
            got = out / "LINUX001"
            assert (got / "STATUS.TXT").read_text().strip() == "complete"
            assert (got / "boot/cmdline.txt").exists() and (got / "usb-link/topology.txt").exists()
            assert "Live USB-C state" in (got / "decoded/BRINGUP.md").read_text()
            assert "## Processors" in (got / "decoded/SOC.md").read_text()
            assert (got / "soc/probe-order.txt").exists() and (got / "soc/irqs.txt").exists()

            # Slots through fastboot.
            fb = Fastboot(fbport)
            assert fb.cmd("getvar:product")[0] == "FAIL"
            assert cli("fastboot", "on").strip() == "fastboot on"
            assert fb.cmd("getvar:slot-count")[:2] == ("OKAY", "2")
            image = app.read_bytes()
            assert fb.cmd(f"download:{len(image):08x}")[0] == "DATA"
            for i in range(0, len(image), 65536):
                fb.send(image[i:i + 65536])
            assert fb.reply()[0] == "OKAY"
            assert fb.cmd("flash:boot")[0] == "OKAY"
            assert fb.cmd("flash:nvme0n1")[0] == "FAIL"
            assert fb.cmd("set_active:a")[0] == "OKAY"
            assert fb.cmd("flash:a")[0] == "FAIL"
            fb.s.close()
            assert "confirmed" in refused(link, "flash a")

            # A kernel test run returns its log and screen through the link.
            assert "not started by a SwiftOS kernel" in refused(link, "result")
            link.close()
            result = w / "result"
            reply = cli("test", "--no-build", "--hold", "0", "--dtb", dtb, "-o", result)
            assert "SWIFTOS:BRINGUP_OK" in reply and "SWIFTOS:EXIT=link" in reply, reply
            assert (result / "screen.png").read_bytes().startswith(b"\x89PNG")
            assert "SWIFTOS:BRINGUP_OK" in cli("result")
            assert "returned yes" in cli("status")
            menus = console().count("SWIFTOS:BOOT_MENU")

            # An EFI payload goes through a temporary slot and a restart.
            reply = cli("run", app, "--name", "trial")
            assert "restarting into slot b" in reply, reply
            wait_for("SWIFTOS:BOOT efi")
            wait_for("SWIFTOS:BOOT_MENU", menus + 1)
            machine.kill()
            machine.wait()
            back = w / "back"
            run(*BUILDER, "--size", "256", "--tree", "--extract", "SWIFTOS", usb, back)
            state = bootcfg.read_state(back / "BOOT")
            assert state == {"active": "a", "once": "none", "trial": "b", "failed": "none"}, state
            assert (back / "BOOT/A/IMAGE.BIN").read_bytes() == image
            assert (back / "RUN001/STATUS.TXT").exists(), "the payload could not reach the boot drive"
            assert "joined" in (back / "LINK001/link.log").read_text()
            assert (back / "LINK001/link-dmesg.txt").stat().st_size > 0

            # A Linux kernel started directly.
            log.unlink()
            machine = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
            wait_for("joined")
            assert "failed b" in cli("status")
            initrd = w / "initrd"
            initrd.write_bytes(initramfs("#!/bin/busybox sh\n/bin/busybox mkdir /p; /bin/busybox mount -t proc p /p\n"
                                         "echo SECOND-$(/bin/busybox cat /p/cmdline)\n/bin/busybox poweroff -f\n"))
            kernel = drive / "SWIFTOS/LIVE/VMLINUZ.EFI"
            reply = cli("run", kernel, "--initrd", initrd, "--args=console=ttyAMA0 marker=kexec")
            assert "directly" in reply, reply
            wait_for("SECOND-console=ttyAMA0 marker=kexec")
            machine.wait(60)
            if args.keep:
                shutil.copytree(out, args.keep, dirs_exist_ok=True)
        except BaseException:
            print(console()[-5000:], file=sys.stderr)
            raise
        finally:
            if machine.poll() is None:
                machine.kill()
    print("link smoke: DHCP, discovery, authentication, TCP and serial, transfers, capture, fastboot, kernel test run, slots, trial boot, and kexec passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
