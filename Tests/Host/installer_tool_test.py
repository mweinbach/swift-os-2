#!/usr/bin/env python3
"""Tests for the installer and the commands that look after an installation."""
from __future__ import annotations

import contextlib
import gzip
import hashlib
import io
import json
from pathlib import Path
import struct
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import uuid

sys.dont_write_bytecode = True
TOOLS = Path(__file__).resolve().parents[2] / "tools"
sys.path[:0] = [str(TOOLS), str(TOOLS / "capture")]
import bootcfg  # noqa: E402
import installer  # noqa: E402
import kloop  # noqa: E402
import make_volume  # noqa: E402

MIB = 2048
WINDOWS = uuid.UUID("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")
KERNEL = bytes(8) + b"SWKERN01" + bytes(64)
ROOT = "11111111-2222-3333-4444-555555555555"


def laptop():
    t = installer.blank_table(2000409264)
    t.parts = [installer.Part(installer.ESP, uuid.uuid4(), 2048, 921600, "EFI system partition"),
               installer.Part(WINDOWS, uuid.uuid4(), 956416, 1995356160, "Basic data partition"),
               installer.Part(uuid.UUID("de94bba4-06d1-4d40-a16a-bfd50179d6ac"), uuid.uuid4(),
                              1996312576, 4096000, "Basic data partition", 0x8000000000000001)]
    return t


def small():
    t = installer.blank_table(800 * MIB)
    t.parts = [installer.Part(installer.ESP, uuid.uuid4(), MIB, 256 * MIB, "EFI system partition"),
               installer.Part(WINDOWS, uuid.uuid4(), 257 * MIB, 400 * MIB, "Basic data partition"),
               installer.Part(WINDOWS, uuid.uuid4(), 657 * MIB, 8 * MIB, "Recovery")]
    return t


def unpack(blob):
    with tarfile.open(fileobj=io.BytesIO(blob)) as t:
        return {m.name: t.extractfile(m).read() for m in t}


class Down(Exception):
    pass


class Lost(Exception):
    pass


class Tables(unittest.TestCase):
    def test_round_trip(self):
        t = laptop()
        head, tail = installer.build_table(t)
        back = installer.parse_table(head, tail, t.sectors)
        self.assertEqual((back.parts, back.guid), (t.parts, t.guid))
        self.assertEqual(installer.build_table(back), (head, tail))

    def test_damage(self):
        t = small()
        head, tail = installer.build_table(t)
        for h, b in ((head[:600] + b"x" + head[601:], tail), (head, tail[:5] + b"x" + tail[6:]),
                     (head[:1100] + b"x" + head[1101:], tail), (bytes(512) + head[512:], tail)):
            with self.assertRaises(kloop.LoopError):
                installer.parse_table(h, b, t.sectors)
        t.parts[1].start = 100 * MIB
        with self.assertRaises(kloop.LoopError):
            installer.parse_table(*installer.build_table(t), t.sectors)

    def test_layout(self):
        old = laptop()
        new = installer.plan_layout(old, 32 << 30)
        self.assertEqual(new.parts[0], old.parts[0])
        self.assertEqual(new.guid, old.guid)
        self.assertEqual([p.kind for p in new.parts], [installer.ESP, installer.CONTROL, installer.DATA, installer.RESERVE])
        self.assertEqual(new.parts[2].size, 32 << 30)
        for p in new.parts:
            self.assertEqual(p.start % MIB, 0)
        self.assertEqual(installer.parse_table(*installer.build_table(new), new.sectors).parts, new.parts)
        self.assertEqual(len(installer.plan_layout(small(), 32 << 30).parts), 3)
        self.assertEqual(installer.plan_layout(installer.blank_table(4096 * MIB), 1 << 30).parts[0].kind, installer.ESP)

    def test_refused_layouts(self):
        t = small()
        t.parts[2].kind, t.parts[2].flags = uuid.uuid4(), 1
        with self.assertRaises(kloop.LoopError):
            installer.plan_layout(t, 1 << 30)
        t = small()
        t.parts[0].count = 100 * MIB
        with self.assertRaises(kloop.LoopError):
            installer.plan_layout(t, 1 << 30)
        t = small()
        t.parts[2].kind = installer.ESP
        with self.assertRaises(kloop.LoopError):
            installer.plan_layout(t, 1 << 30)

    def test_interrupted(self):
        old = small()
        new = installer.plan_layout(old, 128 << 20)
        head, tail = installer.build_table(old)
        self.assertEqual(installer.interrupted(head, installer.build_table(new)[1], old.sectors).parts, new.parts)
        self.assertIsNone(installer.interrupted(head, tail, old.sectors))

    def test_record(self):
        r = {"seq": 3, "root": ROOT, "boot": 2, "state": "up", "epoch": 1798850000, "rtc": 77}
        raw = installer.encode_record(r)
        self.assertEqual(len(raw), 4096)
        self.assertEqual(installer.decode_record(raw), r)
        self.assertIsNone(installer.decode_record(raw.replace(b"boot 2", b"boot 9")))
        newer = installer.encode_record({**r, "seq": 4, "state": "link"})
        self.assertEqual(installer.newest(newer + raw, ROOT)["state"], "link")
        self.assertEqual(installer.newest(bytes(4096) + raw, ROOT)["seq"], 3)
        self.assertIsNone(installer.newest(newer + raw, str(uuid.uuid4())))
        self.assertEqual((len(installer.guard_file()), len(installer.state_file())), (128, 128))

    def test_bundle(self):
        t = installer.plan_layout(small(), 128 << 20)
        config, trees = installer.live_config("cmdline a swiftos.id=abc\nmatch D01.DTB|*|x|y\nmatch D01.DTB|*|x|z\n", "def")
        self.assertIn(b"swiftos.id=def", config)
        self.assertEqual(trees, ["D01.DTB"])
        payload = bootcfg.Payload(KERNEL, "k", settings={"args": "id=1 stay=forever"})
        files = installer.system_files(t, b"loader", payload, config)
        b = unpack(installer.bundle(t, files, {"a/b": b"c"}, rtc=5, trees=trees, now=1798850000))
        for line in b["SUMS"].decode().splitlines():
            digest, name = line.split("  ")
            self.assertEqual(bootcfg.sha(b[name]), digest)
        self.assertEqual(installer.newest(b["control"], str(t.parts[2].guid))["rtc"], 5)
        self.assertEqual(unpack(b["esp.tar"]), files)
        self.assertIn(b"active none", files["SWIFTOS/BOOT/STATE.CFG"])
        self.assertEqual(files[installer.LOADERS[0]], files[installer.LOADERS[1]])
        fat = gzip.decompress(b["format.gz"])
        self.assertTrue(installer.usable_fat(fat[:512], t.parts[2]))
        self.assertEqual(struct.unpack_from("<I", fat, 28)[0], t.parts[2].start)
        self.assertNotIn("esp-format.gz", b)
        self.assertIn(f"root {t.parts[2].guid} {t.parts[2].start} {t.parts[2].count}\n".encode(), b["plan"])

    def test_arguments(self):
        self.assertEqual(installer.kernel_args(f"id=old start=link root={ROOT} trial boot=4", "new"),
                         "id=new start=link stay=forever")
        self.assertEqual(installer.carried("id=new start=link stay=forever"), "start=link stay=forever")
        self.assertEqual(installer.relative("/data/a/b"), "a/b")
        self.assertEqual(installer.relative("data/b"), "data/b")
        for bad in ("../x", "a b", "a;b"):
            with self.assertRaises(kloop.LoopError):
                installer.relative(bad)

    def test_menu_keeps_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "MENU.CFG").write_bytes(installer.menu_file(ROOT, ROOT))
            bootcfg.write_menu(Path(tmp), "link")
            menu = bootcfg.load(Path(tmp) / "MENU.CFG")
            self.assertEqual((menu["default"], menu["root"], "installed" in menu), ("link", ROOT, True))


class Target:
    """A machine with a sparse disk, a link, and a kernel console."""
    stage = "linux"

    def __init__(self, table):
        self.table, self.calls, self.blocks = table, [], {}
        self.head, self.tail = installer.build_table(table)
        self.blocks[table.parts[0].start] = make_volume.empty_head(table.parts[0].size, "SYSTEM", 1)[:512]
        self.blocks[table.parts[1].start] = b"\0\0\0-FVE-FS-".ljust(512, b"\0")
        self.blocks[table.parts[2].start] = b"\0\0\0NTFS    ".ljust(512, b"\0")
        self.installed, self.boot, self.running = False, 1, False
        self.active, self.slots, self.guard = "none", {}, (0, "none", "none")
        self.control, self.outcome, self.battery = bytes(8192), "good", "80 unplugged"
        self.files = {}

    def sectors(self, start, count):
        n = self.table.sectors
        if (start, count) == (0, 34):
            return self.head
        if (start, count) == (n - 33, 33):
            return self.tail
        return self.blocks.get(start, b"").ljust(count * 512, b"\0")

    def open(self):
        if self.running:
            raise Down()
        return self

    def close(self):
        pass

    def text(self, command, payload=b""):
        return self.call(command, payload).decode()

    def stage_payload(self, p):
        self.staged = p.slot_config()

    def record(self, **change):
        r = {**installer.newest(self.control, self.root), **change}
        r["seq"] += 1
        self.put(r["seq"] & 1, installer.encode_record(r))

    def put(self, copy, raw):
        self.control = raw + self.control[4096:] if copy == 0 else self.control[:4096] + raw

    def start(self, slot):
        n = self.guard[0] + 1
        token = bootcfg.parse(self.slots[slot].decode())["args"].split()[0][3:]
        self.log = f"SWIFTOS:ID={token}\n"
        self.boot += 1
        if self.outcome == "hang":
            self.guard = (n, slot, "failed")
            return
        self.log += f"SWIFTOS:HEALTH boot={n} state=up seq=9\nSWIFTOS:SERVING trial\n"
        self.record(boot=n, state="up")
        self.guard, self.running = (n, slot, "link"), True

    def call(self, command, payload=b"", timeout=None):
        self.calls.append(command)
        w = command.split()
        out = ""
        if w[0] == "status":
            out = f"boot_id {self.boot}\nactive {self.active}\n" + (f"installed {self.root}\n" if self.installed else "")
        elif w[:2] == ["disk", "list"]:
            out = f"disk nvme0n1 sectors={self.table.sectors} block=512 serial=SN1 model=Some_Disk boot=0\n" \
                  f"battery {self.battery}\nrtc 100\n"
        elif w[:2] == ["disk", "read"]:
            return gzip.compress(self.sectors(int(w[3]), int(w[4])))
        elif w[:2] == ["disk", "sum"]:
            out = hashlib.sha256(self.sectors(int(w[3]), int(w[4]))).hexdigest()
        elif w[:2] == ["disk", "stage"]:
            self.bundle = payload
        elif w[:2] == ["disk", "apply"]:
            assert w[2:] == ["nvme0n1", "SN1", hashlib.sha256(self.head + self.tail).hexdigest(), bootcfg.sha(self.bundle)]
            b = unpack(self.bundle)
            self.head, self.tail, self.control = b["head"], b["tail"], b["control"]
            esp = unpack(b["esp.tar"])
            self.root = bootcfg.parse(esp["SWIFTOS/BOOT/MENU.CFG"].decode())["root"]
            self.slots["a"] = esp["SWIFTOS/BOOT/A/SLOT.CFG"]
            out = "installed\n"
        elif w[:2] == ["disk", "info"]:
            out = f"root {self.root}\nrtc 200\nguard_boot {self.guard[0]}\nguard_slot {self.guard[1]}\nguard_last {self.guard[2]}\n"
        elif w[:2] == ["disk", "control"]:
            return self.control
        elif w[:2] == ["disk", "control-write"]:
            assert installer.decode_record(payload)["seq"] & 1 == int(w[2])
            self.put(int(w[2]), payload)
        elif w[0] == "get":
            return b"cmdline quiet swiftos.id=abc\n" if w[1] == "LIVE/BOOT.CFG" else self.slots[w[1][5].lower()]
        elif w[0] == "sh":
            out = "1000\t/mnt/drive/SWIFTOS/LIVE\n"
        elif w[0] == "flash":
            self.slots[w[1]] = self.staged
        elif w[0] == "confirm":
            self.active = w[1]
        elif w[0] == "boot":
            if w[1] == "disk":
                self.installed, self.boot = True, self.boot + 1
            else:
                self.start(self.active if w[1] == "payload" else w[1])
        elif w[:2] == ["data", "get"]:
            raise Down()
        elif w[:2] == ["data", "put"]:
            self.files[w[3]] = payload
        elif w[0] not in ("clock", "disk"):
            raise AssertionError(command)
        return out.encode()

    # The kernel's console.
    def send(self, data):
        c = data.decode().strip()
        body = "ok\n"
        if c == "log":
            body = self.log
        elif c == "info":
            body = "system   installed\n"
        elif c == "done":
            self.record(state="link")
            self.running, self.boot = False, self.boot + 1
        elif c.startswith("fsx "):
            self.calls.append(c)
            body = "ok 0\n"
        self.reply = b"SWK1 %d\n" % len(body) + body.encode()

    def line(self, timeout):
        line, self.reply = self.reply.split(b"\n", 1)
        return line

    def exact(self, n, timeout):
        return self.reply[:n]


class Flow(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        (self.dir / "k.img").write_bytes(KERNEL)
        (self.dir / "l.efi").write_bytes(b"loader")
        for p in (mock.patch.object(kloop, "prepare"), mock.patch.object(kloop, "LOADER", self.dir / "l.efi"),
                  mock.patch.object(kloop, "ROOT", self.dir), mock.patch("time.sleep")):
            p.start()
            self.addCleanup(p.stop)
        self.t = Target(small())
        self.m = installer.Machine(self.t.open, self.t.open, (Down,), Lost,
                                   console=lambda: kloop.Console(self.t), appeared=lambda: self.t.running)

    def run_cmd(self, *argv):
        out = io.TextIOWrapper(io.BytesIO(), write_through=True)
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            installer.run(list(argv), self.m)
        return out.buffer.getvalue().decode()

    def install(self, *more):
        return self.run_cmd("install", str(self.dir / "k.img"), "--no-build", "--data-size", "128M",
                            "--backup", str(self.dir / "backup"), *more)

    def wrote(self):
        return [c for c in self.t.calls if c.startswith(("disk stage", "disk apply"))]

    def test_refusals(self):
        self.assertIn("--erase SN1", self.run_cmd("install"))
        with self.assertRaises(kloop.LoopError):
            self.install("--erase", "SN2")
        self.t.battery = "12 unplugged"
        with self.assertRaises(kloop.LoopError):
            self.install("--erase", "SN1")
        self.assertEqual(self.wrote(), [])

    def test_install_and_update(self):
        self.assertIn("system   installed", self.install("--erase", "SN1"))
        self.assertEqual((self.t.active, self.t.running), ("a", True))
        saved = json.loads((self.dir / "backup/manifest.json").read_text())["partitions"]
        self.assertEqual([p.get("skipped") for p in saved], [None, "encrypted", None])
        self.assertEqual(installer.newest(self.t.control, self.t.root)["rtc"], 200)

        self.run_cmd("data", "mkdir", "/data/users")
        self.assertIn("fsx mkdir /data/users", self.t.calls)

        self.t.outcome = "hang"
        with self.assertRaisesRegex(kloop.LoopError, "Slot b was not confirmed"):
            self.run_cmd("update", str(self.dir / "k.img"), "--no-build")
        self.assertEqual(self.t.active, "a")
        self.assertIn(installer.DEFAULT_ARGS.encode(), self.t.slots["b"])

        (self.dir / "f").write_bytes(b"hello")
        self.run_cmd("data", "put", str(self.dir / "f"), "x/f")
        self.assertEqual(self.t.files, {"x/f": b"hello"})

        self.t.outcome = "good"
        self.run_cmd("update", str(self.dir / "k.img"), "--no-build", "--args", "start=link", "--stay-in-link")
        self.assertEqual((self.t.active, self.t.running), ("b", False))
        self.assertIn("active   b", self.run_cmd("system"))
        self.run_cmd("system", "start")
        self.assertTrue(self.t.running)
        self.run_cmd("system", "link")
        self.assertFalse(self.t.running)

        self.t.table = installer.parse_table(self.t.head, self.t.tail, self.t.table.sectors)
        self.t.installed = False
        with self.assertRaisesRegex(kloop.LoopError, "--reinstall"):
            self.install("--erase", "SN1", "--no-backup")


if __name__ == "__main__":
    unittest.main()
