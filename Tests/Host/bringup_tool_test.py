#!/usr/bin/env python3
"""Tests for the kernel packager and the kernel test loop."""
from __future__ import annotations

import argparse
import contextlib
import gzip
import io
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest import mock
import zlib

sys.dont_write_bytecode = True
TOOLS = Path(__file__).resolve().parents[2] / "tools"
sys.path[:0] = [str(TOOLS), str(TOOLS / "capture")]
import bootcfg  # noqa: E402
import elf_to_kernel  # noqa: E402
import kloop  # noqa: E402
import live  # noqa: E402

BASE = 0x40080000


def elf(relocs=((BASE + 0x1000, 257, 1),), symbol="handoff_start", low=BASE):
    """A small ELF with text, data, bss, symbols, and relocations."""
    names = b"\0.text\0.data\0.bss\0.symtab\0.strtab\0.rela.data\0.shstrtab\0"
    strings = b"\0" + symbol.encode() + b"\0"
    syms = bytes(24) + struct.pack("<IBBHQQ", 1, 0x12, 0, 1, low + 0x10, 4) \
        + struct.pack("<IBBHQQ", 0, 0x10, 0, 0xfff1, 0x9000000, 0)
    rela = b"".join(struct.pack("<QQq", o, s << 32 | k, 0) for o, k, s in relocs or ())
    # name, kind, flags, addr, body, size, link, info
    secs = [(".text", 1, 6, low, b"\x11" * 0x40, 0x40, 0, 0),
            (".data", 1, 3, low + 0x1000, struct.pack("<QQ", low + 8, 7), 16, 0, 0),
            (".bss", 8, 3, low + 0x2000, b"", 0x300000, 0, 0),
            (".symtab", 2, 0, 0, syms, len(syms), 5, 1),
            (".strtab", 3, 0, 0, strings, len(strings), 0, 0),
            (".rela.data", 4, 0, 0, rela, len(rela), 4, 2),
            (".shstrtab", 3, 0, 0, names, len(names), 0, 0)]
    if relocs is None:
        secs[5] = (".rela.data", 1, 0, 0, b"", 0, 0, 0)
    body, table = bytearray(64), bytes(64)
    for name, kind, flags, addr, data, size, link, info in secs:
        table += struct.pack("<IIQQQQIIQQ", names.index(name.encode() + b"\0"), kind, flags, addr,
                             len(body), size, link, info, 8, 0)
        body += data
    struct.pack_into("<16sHHIQQQIHHHHHH", body, 0, b"\x7fELF\x02\x01\x01", 2, 183, 1, low, 0, len(body),
                     0, 64, 56, 0, 64, len(secs) + 1, len(secs))
    return bytes(body + table)


def zboot(image):
    packed = gzip.compress(image)
    head = bytearray(64)
    head[:8] = b"MZ\0\0zimg"
    struct.pack_into("<II", head, 8, 64, len(packed))
    head[0x18:0x1c] = b"gzip"
    return bytes(head) + packed


class Lost(Exception):
    pass


class Down(Exception):
    pass


class Machine:
    """Stands in for the drive and the link that serves it."""
    stage = "linux"

    def __init__(self):
        self.script = b"old"
        self.files = {"loader": b"loader1", "live": zboot(b"K" * 4096), "initrd": gzip.compress(b"070701init")}
        self.recorded = bootcfg.sha(b"loader1")
        self.stamp = ""
        self.boot, self.returned, self.saved = 1, None, {}
        self.outcome = "SWIFTOS:BRINGUP_OK\n"
        self.calls, self.down = [], 0
        self.screen = b"P5\n2 2\n255\n" + bytes([0, 255, 128, 7]) + bytes(16)

    def open(self):
        if self.down:
            self.down -= 1
            raise Down()
        return self

    def close(self):
        pass

    def text(self, command, payload=b""):
        return self.call(command, payload).decode()

    def stage_payload(self, p):
        self.payload = p

    def call(self, command, payload=b""):
        self.calls.append(command)
        c, *a = command.split()
        if c == "sh":
            if a[0] == "sha256sum":
                return f"{bootcfg.sha(self.script)}  /etc/link.sh\n".encode()
            self.script = self.upload
            return b""
        if c == "upload":
            self.upload = payload
            return b"stored"
        if c == "files":
            lines = [f"{k} {bootcfg.sha(self.files[k]) if k in self.files else 'none'}"
                     for k in ("loader", "live", "initrd", "return")]
            return "\n".join([*lines, f"recorded {self.recorded}", f"stamp {self.stamp}"]).encode()
        if c == "replace":
            if a[0] == "stamp":
                self.stamp = a[1]
            else:
                assert bootcfg.sha(payload) == a[1]
                self.files[a[0]] = payload
                if a[0] == "loader":
                    self.recorded = a[1]
            return b"replaced"
        if c == "get":
            name = {"LIVE/VMLINUZ.EFI": "live", "LIVE/INITRD.IMG": "initrd"}.get(a[0])
            return self.files[name] if name else self.saved[a[0]]
        if c == "ls":
            return "\n".join(k.split("/")[1] for k in self.saved if k.startswith(a[0] + "/")).encode()
        if c == "status":
            folders = sorted({k.split("/")[0] for k in self.saved})
            return (f"stage: linux\nboot_id {self.boot}\n" + ("returned yes\n" if self.returned is not None else "")
                    + "trial none\nfailed b\n" + "".join(f"capture {f}\n" for f in folders)).encode()
        if c == "run":
            token = self.payload.settings["args"].split()[0][3:]
            self.boot += 1
            self.down = 2
            log = f"SWIFTOS:BOOT\nSWIFTOS:ID={token}\n{self.outcome}"
            self.returned = None if self.outcome in ("reset", "saved") else log
            if self.outcome == "saved":
                self.saved = {"LINK001/swiftos-kernel.log": b"SWIFTOS:ID=other\n",
                              "LINK002/swiftos-kernel.log": (log + "\nSWIFTOS:BRINGUP_OK\n").encode(),
                              "LINK002/swiftos-screen.pgm.gz": gzip.compress(self.screen),
                              "LINK003/link.log": b""}
            raise Lost("connection closed")
        if c == "result":
            return self.returned.encode() if a[0] == "log" else gzip.compress(self.screen)
        raise AssertionError(command)


class Packager(unittest.TestCase):
    def test_layout(self):
        image = elf_to_kernel.convert(elf(relocs=((BASE + 0x1000, 257, 1), (BASE + 0x1008, 257, 2),
                                                  (BASE + 0x1008, 275, 1))))
        branch, = struct.unpack_from("<I", image)
        self.assertEqual(branch, 0x14000000 | (0x1010 >> 2))
        self.assertEqual(bootcfg.image_kind(image), "swiftos")
        link, span, table, count = struct.unpack_from("<QQQQ", image, 0x10)
        self.assertEqual((link, span, table, count), (BASE - 0x1000, 4 << 20, 0x2010, 1))
        self.assertEqual(image[0x1000:0x1040], b"\x11" * 0x40)
        self.assertEqual(struct.unpack_from("<Q", image, 0x2000)[0], BASE + 8)
        self.assertEqual(image[table:], struct.pack("<I", 0x2000))

    def test_refusals(self):
        for bad in (elf(symbol="other"), elf(low=BASE + 8), elf(relocs=((BASE + 0x1000, 258, 1),)),
                    elf(relocs=None), b"nope"):
            with self.assertRaises(elf_to_kernel.ConvertError):
                elf_to_kernel.convert(bad)


class Loop(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.dir = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.out, self.err = io.StringIO(), io.StringIO()
        stack.enter_context(contextlib.redirect_stdout(self.out))
        stack.enter_context(contextlib.redirect_stderr(self.err))
        self.loader = self.dir / "probe.efi"
        self.loader.write_bytes(b"loader2")
        self.image = self.dir / "k.img"
        self.image.write_bytes(elf_to_kernel.convert(elf()))
        stack.enter_context(mock.patch.object(kloop, "LOADER", self.loader))
        stack.enter_context(mock.patch.object(kloop, "IMAGE", self.image))
        stack.enter_context(mock.patch.object(kloop.prepare, "__defaults__", (self.dir / "cache",)))
        stack.enter_context(mock.patch.object(kloop.time, "sleep"))
        self.m = Machine()

    def go(self, *argv):
        p = argparse.ArgumentParser()
        kloop.add_args(p)
        a = p.parse_args(["--no-build", "-o", str(self.dir / "out"), *argv])
        kloop.run(a, self.m.open, self.m.open, (Down,), Lost)

    def test_prepare_once(self):
        kloop.prepare(self.m, self.loader)
        self.assertEqual(self.m.script, (kloop.HERE / "link.sh").read_bytes())
        self.assertEqual(self.m.files["loader"], b"loader2")
        self.assertEqual(self.m.files["return"], b"K" * 4096)
        self.assertTrue(self.m.files["initrd"].endswith(kloop.overlay()))
        self.assertRegex(self.m.stamp, r"^[0-9a-fno:]+$")
        self.m.calls.clear()
        kloop.prepare(self.m, self.loader)
        self.assertEqual(self.m.calls, ["sh sha256sum /etc/link.sh", "files"])

    def test_plain_live_kernel(self):
        self.m.files["live"] = b"MZ plain"
        kloop.prepare(self.m, None)
        self.assertNotIn("return", self.m.files)
        self.assertEqual(self.m.files["loader"], b"loader1")
        self.assertIn(":none:", self.m.stamp)

    def test_foreign_loader(self):
        self.m.recorded = "0" * 64
        with self.assertRaisesRegex(kloop.LoopError, "keep-loader"):
            kloop.prepare(self.m, self.loader)
        self.assertEqual(self.m.files["loader"], b"loader1")
        del self.m.files["initrd"]
        with self.assertRaisesRegex(kloop.LoopError, "no live system"):
            kloop.prepare(self.m, None)

    def test_overlay_replaces_older(self):
        base = gzip.compress(b"070701init")
        old = live.Cpio()
        old.ino = 0x7e000000
        old.file("init", b"old")
        fresh = kloop.with_overlay(base)
        self.assertEqual(fresh, kloop.with_overlay(fresh))
        self.assertEqual(fresh, kloop.with_overlay(base + bytes(-len(base) % 4) + old.finish()))
        other = live.Cpio()
        other.file("mine", b"keep")
        kept = other.finish()
        self.assertIn(kept, kloop.with_overlay(base + bytes(-len(base) % 4) + kept))

    def test_png(self):
        image = kloop.png(self.m.screen)
        self.assertEqual(struct.unpack(">II", image[16:24]), (2, 2))
        n, = struct.unpack(">I", image[33:37])
        self.assertEqual(zlib.decompress(image[41:41 + n]), bytes([0, 0, 255, 0, 128, 7]))
        self.assertIsNone(kloop.png(bytes(64)))
        self.assertIsNone(kloop.png(b"P5\n4 4\n255\nxx"))

    def test_run(self):
        self.go("--hold", "2", "--args", "x=1", "--load", "0x94000000")
        s = self.m.payload.settings
        self.assertRegex(s["args"], r"^id=[0-9a-f]{12} hold=2 x=1$")
        self.assertEqual((s["return"], s["tree"], s["load"]), ("link", "auto", "0x94000000"))
        self.assertIn("SWIFTOS:BRINGUP_OK", (self.dir / "out/kernel.log").read_text())
        self.assertTrue((self.dir / "out/screen.png").exists())
        self.assertIn("waiting for the machine anyway", self.err.getvalue())

    def test_failures(self):
        self.m.outcome = "SWIFTOS:FAULT vector=4\n"
        with self.assertRaisesRegex(kloop.LoopError, "faulted"):
            self.go()
        self.assertIn("FAULT", (self.dir / "out/kernel.log").read_text())
        self.go("--fault")
        self.m.outcome = "SWIFTOS:BRINGUP_OK\n"
        with self.assertRaisesRegex(kloop.LoopError, "requested fault"):
            self.go("--fault")
        self.m.outcome = "reset"
        with self.assertRaisesRegex(kloop.LoopError, "without a log"):
            self.go()
        with self.assertRaisesRegex(kloop.LoopError, "negative"):
            self.go("--hold", "-1")
        self.assertIn("another run", kloop.verdict("SWIFTOS:ID=a\n", "b"))
        self.assertIn("panicked", kloop.verdict("SWIFTOS:PANIC:HANDOFF\n", "b"))
        self.assertIn("no log", kloop.verdict("", "b"))
        self.assertIn("did not finish", kloop.verdict("SWIFTOS:ID=b\n", "b"))
        self.go("--args", "watchdog=2 hang=bite")
        self.assertEqual(kloop.hang_test("cpus=2 hang=bark"), "bark")
        self.assertIsNone(kloop.hang_test("nohang=bark"))
        self.assertIsNone(kloop.verdict("SWIFTOS:ID=b\nSWIFTOS:FAULT watchdog pc=0x1\n", "b", hang="bark"))
        self.assertIn("watchdog", kloop.verdict("SWIFTOS:ID=b\nSWIFTOS:BRINGUP_OK\n", "b", hang="bark"))
        self.assertIn("watchdog", kloop.verdict("SWIFTOS:ID=b\n", "b", hang="bite"))

    def test_saved_copy(self):
        self.m.outcome = "saved"
        self.go()
        self.assertIn("copy saved on the drive", self.err.getvalue())

    def test_timeout(self):
        with self.assertRaisesRegex(kloop.LoopError, "did not come back"):
            kloop.await_return(self.m.open, "1", 0, (Down,))


if __name__ == "__main__":
    unittest.main()
