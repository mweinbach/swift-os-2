#!/usr/bin/env python3
"""Boot with several VirtIO devices and inspect the driver registry."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import selectors
import subprocess
import sys
import tempfile
import time


class Guest:
    def __init__(self, qemu: str, kernel: Path, extra: list[str], timeout: float,
                 cpu: str = "cortex-a72", machine: str = "virt,gic-version=3"):
        self.timeout = timeout
        self.output = bytearray()
        self.process = subprocess.Popen(
            [qemu, "-machine", machine, "-cpu", cpu, "-accel", "tcg",
             "-smp", "1", "-m", "512M", "-device", "ramfb",
             "-global", "virtio-mmio.force-legacy=false",
             "-display", "none", "-monitor", "none", "-serial", "stdio",
             "-no-reboot", "-nic", "none", *extra, "-kernel", str(kernel)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, bufsize=0,
        )

    def read_until(self, marker: bytes, start: int = 0) -> str:
        assert self.process.stdout is not None
        deadline = time.monotonic() + self.timeout
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout, selectors.EVENT_READ)
            while marker not in self.output[start:]:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise AssertionError(f"timed out waiting for {marker!r}:\n{self.text()}")
                chunk = os.read(self.process.stdout.fileno(), 4096)
                if not chunk:
                    raise AssertionError(f"guest exited:\n{self.text()}")
                self.output.extend(chunk)
                if b"SWIFTOS:PANIC" in self.output:
                    raise AssertionError(f"kernel panic:\n{self.text()}")
        return self.output[start:].decode("utf-8", "replace").replace("\r", "")

    def text(self) -> str:
        return self.output.decode("utf-8", "replace").replace("\r", "")

    def command(self, line: str) -> str:
        assert self.process.stdin is not None
        self.read_until(b"SWIFT@HOST:~> ")
        start = len(self.output)
        self.process.stdin.write(line.encode() + b"\r")
        return self.read_until(b"SWIFT@HOST:~> ", start)

    def close(self) -> None:
        self.process.kill()
        self.process.wait()


def expect(text: str, pattern: str) -> None:
    if not re.search(pattern, text, re.MULTILINE):
        raise AssertionError(f"missing /{pattern}/ in:\n{text}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("kernel", type=Path)
    parser.add_argument("--timeout", type=float, default=20.0)
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()
    qemu = os.environ.get("QEMU", "qemu-system-aarch64")

    with tempfile.TemporaryDirectory(prefix="swiftos-drivers-") as scratch:
        disk = Path(scratch) / "disk.img"
        with disk.open("wb") as image:
            image.truncate(1 << 20)
        devices = [
            "-drive", f"if=none,id=d0,format=raw,file={disk}",
            "-device", "virtio-blk-device,drive=d0",
            "-netdev", "user,id=n0",
            "-device", "virtio-net-device,netdev=n0",
            "-device", "virtio-keyboard-device",
            "-object", "rng-random,id=r0,filename=/dev/urandom",
            "-device", "virtio-rng-device,rng=r0",
            "-device", "virtio-balloon-device",
        ]
        guest = Guest(qemu, args.kernel, devices, args.timeout)
        try:
            boot = guest.read_until(b"SWIFTOS:READY")
            # QEMU TCG has no SMCCC TRNG; other accelerators may add one.
            expect(boot, r"^SWIFTOS:ENTROPY_READY=0x0+[12]$")
            expect(boot, r"^SWIFTOS:DHCP_BOUND$")
            order = [boot.index(m) for m in (
                "SWIFTOS:VIRTIO_BLOCK_READY", "SWIFTOS:VIRTIO_NET_READY",
                "SWIFTOS:VIRTIO_INPUT_READY", "SWIFTOS:DRIVERS_BOUND=")]
            if order != sorted(order):
                raise AssertionError(f"drivers bound out of stage order:\n{boot}")
            listing = guest.command("devices")
            for pattern in (
                r"^SOC: qemu-virt$",
                r"^serial dt/arm,pl011 0x9000000 bound pl011$",
                r"^irq dt/arm,gic-v3 0x8000000 bound gic$",
                r"^entropy virtio/4 0x[0-9a-f]+ bound virtio-rng$",
                r"^storage virtio/2 0x[0-9a-f]+ bound virtio-blk$",
                r"^ethernet virtio/1 0x[0-9a-f]+ bound virtio-net$",
                r"^input virtio/18 0x[0-9a-f]+ bound virtio-input$",
                r"^unknown virtio/5 0x[0-9a-f]+ discovered$",
                r"^display boot/framebuffer bound framebuffer$",
                r"^ENTROPY SOURCES: [12]$",
                r"^NET RX: [1-9]\d* TX: [1-9]\d* ERR: 0$",
            ):
                expect(listing, pattern)
            expect(guest.command("dns localhost"), r"DNS QUERY STARTED")
            if args.verbose:
                print(guest.text())
        finally:
            guest.close()

    # EL2 entry with the `max` CPU, which implements FEAT_RNG.
    guest = Guest(qemu, args.kernel, [], args.timeout, cpu="max",
                  machine="virt,gic-version=3,virtualization=on")
    try:
        guest.read_until(b"SWIFTOS:READY")
        listing = guest.command("devices")
        expect(listing, r"^entropy cpu/arm,feat-rng bound feat-rng$")
        expect(listing, r"^cpu.security: rng ")
        if args.verbose:
            print(guest.text())
    finally:
        guest.close()

    print("driver core smoke: registry, staged binding, entropy, and network stats passed")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except AssertionError as error:
        print(f"driver core smoke failed: {error}", file=sys.stderr)
        raise SystemExit(1)
