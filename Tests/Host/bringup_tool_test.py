#!/usr/bin/env python3
"""Tests for the kernel packager and the kernel test loop."""
from __future__ import annotations

import argparse
import contextlib
import gzip
import hashlib
import io
import lzma
from pathlib import Path
import struct
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import zlib

sys.dont_write_bytecode = True
TOOLS = Path(__file__).resolve().parents[2] / "tools"
sys.path[:0] = [str(TOOLS), str(TOOLS / "capture")]
import bootcfg  # noqa: E402
import build_efi_image  # noqa: E402
import elf_to_kernel  # noqa: E402
import kloop  # noqa: E402
import live  # noqa: E402
import make_volume  # noqa: E402
import pack_firmware  # noqa: E402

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
        if c == "boot":
            assert a == ["link"]
            self.boot += 1
            self.returned = None
            return b"restarting into link"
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


class ConsoleStream:
    def __init__(self, log):
        self.log, self.out, self.asked = log, b"SWIFTOS:BOOT\n", []

    def send(self, data):
        c = data.decode().strip()
        self.asked.append(c)
        body = (self.log if c == "log" else "ok\n").encode()
        self.out += b"SWK1 %d\n" % len(body) + body

    def line(self, timeout):
        line, self.out = self.out.split(b"\n", 1)
        return line

    def exact(self, n, timeout):
        body, self.out = self.out[:n], self.out[n:]
        return body

    def close(self):
        pass


class FileStream(ConsoleStream):
    """A stand-in for the kernel's file commands."""

    def __init__(self, log=""):
        super().__init__(log)
        self.files = {}

    def send(self, data):
        head, _, payload = data.partition(b"\n")
        c = head.decode()
        if c.startswith("+"):
            n, c = c[1:].split(" ", 1)
            assert len(payload) == int(n)
        if not c.startswith("fsx "):
            return super().send(data)
        self.asked.append(c)
        w = [x.strip('"') for x in c.split()[1:]]
        f = self.files.get(w[1]) if len(w) > 1 else None
        if w[0] == "put":
            assert int(w[3], 16) == zlib.crc32(payload) and int(w[2]) == len(payload)
            self.files[w[1]], body = payload, b"ok\n"
        elif w[0] == "write":
            assert int(w[4], 16) == zlib.crc32(payload) and int(w[2]) == len(f)
            self.files[w[1]], body = f + payload, b"ok\n"
        elif w[0] == "ls":
            body = b"- 1 b\n" if len(w) == 3 else b"- 1 a\nmore 7\n"
        elif f is None:
            body = None
        elif w[0] == "stat":
            body = b"kind=file size=%d id=3 mount=1 mode=rw\n" % len(f)
        elif w[0] == "read":
            body = f[int(w[2]):int(w[2]) + int(w[3])]
        elif w[0] == "sum":
            body = b"%s %d\n" % (hashlib.sha256(f).hexdigest().encode(), len(f))
        reply = b"error not-found\n" if body is None else b"ok %d\n" % len(body) + body
        self.out += b"\nSWK1 %d\n" % len(reply) + reply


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

    def go(self, *argv, console=None):
        p = argparse.ArgumentParser()
        kloop.add_args(p)
        a = p.parse_args(["--no-build", "-o", str(self.dir / "out"), *argv])
        kloop.run(a, self.m.open, self.m.open, (Down,), Lost, console=console)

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
        image = kloop.png(b"P6\n2 1\n255\n" + bytes(range(6)))
        self.assertEqual(struct.unpack(">IIBB", image[16:26]), (2, 1, 8, 2))
        n, = struct.unpack(">I", image[33:37])
        self.assertEqual(zlib.decompress(image[41:41 + n]), bytes([0, 0, 1, 2, 3, 4, 5]))
        self.assertIsNone(kloop.png(b"P6\n2 2\n255\nxxxx"))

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

    def test_reset_after_drivers(self):
        self.go()
        self.assertNotIn("boot link", self.m.calls)
        self.m.outcome = "SWIFTOS:BRINGUP_OK\nSWIFTOS:RESET_NEEDED drivers\n"
        before = self.m.boot
        self.go("--args", "stay=5")
        self.assertEqual(self.m.boot, before + 2)
        self.assertIn("RESET_NEEDED", (self.dir / "out/kernel.log").read_text())
        self.assertEqual((kloop.stay("start=all stay=20"), kloop.stay("xstay=3")), (20, 0))

    def test_direct_console(self):
        self.m.outcome = "reset"
        streams = []

        def console():
            token = self.m.payload.settings["args"].split()[0]
            streams.append(ConsoleStream(f"SWIFTOS:BOOT\nSWIFTOS:ID={token[3:]}\nSWIFTOS:SERVING\n"))
            return kloop.Console(streams[-1])

        self.go(console=console)
        self.assertEqual(streams[0].asked, ["hello", "log", "done"])
        self.assertIn("SERVING", (self.dir / "out/kernel.log").read_text())
        self.assertTrue((self.dir / "out/console.log").exists())
        (self.dir / "out/console.log").unlink()

        def gone(reopen, before, limit, errors, between):
            between()
            raise kloop.LoopError("the machine did not come back.")

        with mock.patch.object(kloop, "await_return", gone):
            with self.assertRaisesRegex(kloop.LoopError, "console.log"):
                self.go(console=console)
        self.assertIn("SERVING", (self.dir / "out/console.log").read_text())
        other = ConsoleStream("SWIFTOS:ID=zzz\n")
        self.assertIsNone(kloop.collect_direct(kloop.Console(other), "abc", (Down,)))
        self.assertNotIn("done", other.asked)

    def test_console_files(self):
        s = FileStream()
        c = kloop.Console(s)
        c.chunk = 1000
        data = b"error not-found\n" + bytes(range(256)) * 10
        (self.dir / "a").write_bytes(data)
        self.assertIn(b"2576 bytes", c.run(f"upload {self.dir / 'a'} /data/a"))
        self.assertEqual(s.files["/data/a"], data)
        c.run(f"download /data/a {self.dir / 'b'}")
        self.assertEqual((self.dir / "b").read_bytes(), data)
        self.assertEqual(c.run("cat /data/a"), data)
        c.run("store /data/n hello there")
        self.assertEqual(s.files["/data/n"], b"hello there\n")
        self.assertEqual(c.run("ls /data"), b"- 1 a\n- 1 b\n")
        self.assertIn(b"upload", c.run("fs help"))
        self.assertEqual(kloop.quoted("/a b"), '"/a b"')
        for bad in ("cat /none", "upload x", 'stat "x', "upload /nonexistent/file /data/x", "cat 'a\"b'"):
            with self.assertRaises(kloop.FileRefused):
                c.run(bad)
        s.files["/data/e"] = b""
        self.assertEqual(c.run("cat /data/e"), b"")

    def test_run_commands(self):
        def console():
            token = self.m.payload.settings["args"].split()[0]
            return kloop.Console(FileStream(f"SWIFTOS:ID={token[3:]}\nSWIFTOS:SERVING\n"))

        with self.assertRaisesRegex(kloop.LoopError, "start=link"):
            self.go("--cmd", "ls")
        self.go("--args", "start=link,fs", "--cmd", "store /data/x hi", "--cmd", "cat /data/x", console=console)
        self.assertRegex(self.m.payload.settings["args"], r"start=link,fs epoch=\d{10} stay=600$")
        self.assertIn("$ cat /data/x\nhi\n", (self.dir / "out/commands.log").read_text())
        with self.assertRaisesRegex(kloop.LoopError, "1 of 2"):
            self.go("--args", "start=link", "--cmd", "cat /none", "--cmd", "status", console=console)
        with self.assertRaisesRegex(kloop.LoopError, "no --cmd ran"):
            self.go("--args", "start=link", "--cmd", "status")

    def test_followed_console(self):
        class Followed(ConsoleStream):
            def __init__(self, parts):
                super().__init__("")
                self.parts = list(parts)

            def send(self, data):
                self.asked.append(data.decode().strip())

            def recv(self, timeout):
                if not self.parts:
                    raise Down("gone")
                return self.parts.pop(0)

        self.assertTrue(kloop.trace("start=link,trace,gpu stay=5") and kloop.trace("start=trace"))
        self.assertFalse(kloop.trace("start=tracer") or kloop.trace(""))
        s = Followed([b"SWIFTOS:ID=abc\nSWIFTOS:DRIVER gpu starting\n"])
        self.assertIn("gpu starting", kloop.follow_direct(kloop.Console(s), "abc", (Down,), 5))
        self.assertEqual(s.asked, ["follow"])
        s = Followed([b"SWIFTOS:ID=abc\n", b"SWIFTOS:SERVING seconds=5\n", b"SWIFTOS:FOLLOWED\n"])
        self.assertIn("SERVING", kloop.follow_direct(kloop.Console(s), "abc", (Down,), 5))
        self.assertEqual(s.asked, ["follow", "done"])
        self.assertIsNone(kloop.follow_direct(kloop.Console(Followed([b"x\n"])), "abc", (Down,), 5))
        cut = "SWIFTOS:ID=abc\nSWIFTOS:DRIVER gpu starting\n"
        self.assertIn("before every driver", kloop.verdict(cut, "abc", finished=False, traced=True))
        self.assertIsNone(kloop.verdict(cut + "SWIFTOS:SERVING seconds=5\n", "abc", finished=False, traced=True))
        self.assertIsNone(kloop.verdict(cut, "abc", finished=False))

    def test_saved_copy(self):
        self.m.outcome = "saved"
        self.go()
        self.assertIn("copy saved on the drive", self.err.getvalue())

    def test_timeout(self):
        with self.assertRaisesRegex(kloop.LoopError, "did not come back"):
            kloop.await_return(self.m.open, "1", 0, (Down,))


class Firmware(unittest.TestCase):
    def test_pack(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "qca").mkdir()
            (root / "qca/a.tlv").write_bytes(b"aaa")
            (root / "qca/b.bin.xz").write_bytes(lzma.compress(b"bb"))
            (root / "c.bin").write_bytes(b"c")
            files = pack_firmware.collect(root, ["qca/", "qca/b.bin"], [f"x/y={root}/c.bin"])
            self.assertEqual(files, {"qca/a.tlv": b"aaa", "qca/b.bin": b"bb", "x/y": b"c"})
            image = pack_firmware.pack(files)
            self.assertEqual(image, pack_firmware.pack(files))
            self.assertEqual(image[257:262], b"ustar")
            with tarfile.open(fileobj=io.BytesIO(image)) as t:
                self.assertEqual(t.extractfile("qca/b.bin").read(), b"bb")
            for names, extra in ((["none"], []), (["../c.bin"], []), ([], ["c"]), ([], [])):
                with self.assertRaises(pack_firmware.PackError):
                    pack_firmware.collect(root, names, extra)
            with self.assertRaises(pack_firmware.PackError):
                pack_firmware.pack({"n" * 200: b""})


class Volume(unittest.TestCase):
    def test_make(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            root = Path(tmp)
            (root / "src/dir").mkdir(parents=True)
            data = bytes(range(256)) * 9
            (root / "src/dir/a long name.bin").write_bytes(data)
            image = root / "v.img"
            self.assertEqual(make_volume.main([str(image), "--size", "34M", "--from", str(root / "src")]), 0)
            self.assertEqual(make_volume.main([str(image), "--size", "34M"]), 1)
            self.assertEqual(make_volume.main([str(root / "w.img"), "--size", "8M"]), 1)
            raw = image.read_bytes()
            self.assertEqual((len(raw), raw[82:87], raw[510:512]), (34 << 20, b"FAT32", b"\x55\xaa"))
            self.assertEqual(raw[:512], raw[3072:3584])
            (root / "d.img").write_bytes(bytes(2048 * 512) + raw)
            build_efi_image.extract(root / "d.img", "dir", root / "out", True)
            self.assertEqual((root / "out/a long name.bin").read_bytes(), data)
            self.assertEqual(make_volume.parse_size("2G"), 2 << 30)


if __name__ == "__main__":
    unittest.main()
