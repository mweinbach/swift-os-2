#!/usr/bin/env python3
"""Tests for the hardware capture tool and its decoders."""
from __future__ import annotations

import base64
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
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))
import swiftos_capture as tool  # noqa: E402
import aml  # noqa: E402
import decode  # noqa: E402
import live  # noqa: E402


def pkg(body):
    n = len(body) + 2
    return bytes([0x40 | (n & 0xF), n >> 4]) + body


def seg(name):
    return name.ljust(4, "_").encode()


def device(name, *body):
    return b"\x5b\x82" + pkg(seg(name) + b"".join(body))


def method(name, body, args=0):
    return b"\x14" + pkg(seg(name) + bytes([args]) + body)


def integer(v):
    return b"\x0c" + struct.pack("<I", v)


def named(name, value):
    return b"\x08" + seg(name) + value


def text(s):
    return b"\x0d" + s.encode() + b"\0"


def buf(data):
    return b"\x11" + pkg(integer(len(data)) + data)


def large(tag, body):
    return bytes([tag]) + struct.pack("<H", len(body)) + body


def gpio(pins, irq=True, flags=0x12, src=b"\\_SB.GIO0\0"):
    table = b"".join(struct.pack("<H", p) for p in pins)
    end = 23 + len(table)
    head = struct.pack("<BBHHBHHHBHHH", 1, 0 if irq else 1, 1, flags, 1, 0, 0, 23, 0, end, end + len(src), 0)
    return large(0x8C, head + table + src)


def i2c(addr, src=b"\\_SB.I2C1\0"):
    return large(0x8E, struct.pack("<BBBBHBH", 1, 0, 1, 2, 0, 1, 6) + struct.pack("<IH", 400000, addr) + src)


def crs(*items):
    return buf(b"".join(items) + b"\x79\x00")


def table(sig, body):
    t = bytearray(sig + struct.pack("<IBB", 36 + len(body), 2, 0) + bytes(26) + body)
    t[9] = -sum(t) & 0xFF
    return bytes(t)


def dsdt():
    mmio = large(0x86, struct.pack("<BII", 1, 0xB80000, 0x4000))
    irq = large(0x89, struct.pack("<BBI", 1, 1, 4188))
    dsm = method("_DSM", b"\xa0" + pkg(b"\x93\x68" + buf(aml.HID_I2C_DSM) + b"\xa4" + buf(b"\x03") + b"\xa4\x0a\x20"), 4)
    pad = device("TPAD", named("_HID", text("ELAN06FA")), named("_CID", text("PNP0C50")),
                 method("_CRS", named("RBUF", crs(i2c(0x2C), gpio([3]))) + b"\xa4RBUF"), dsm,
                 method("_STA", b"\xa4\x0a\x0f"))
    # A constant equal to the Method opcode must not hide the next device.
    bus = device("I2C1", named("_HID", text("QCOM0F10")), named("JUNK", b"\x0a\x14"),
                 named("_CRS", crs(mmio, irq)), pad)
    other = device("MISC", named("GHID", text("QCOM0F36")), method("_HID", b"\xa4GHID"),
                   named("_DEP", b"\x12" + pkg(b"\x01\\\x2e_SB_I2C1")), named("_CRS", crs(gpio([7, 9], False, 2))))
    return table(b"DSDT", b"\x10" + pkg(b"\\_SB_" + bus + other))


def fdt():
    strings, body = bytearray(), bytearray()

    def prop(k, v):
        off = len(strings)
        strings.extend(k.encode() + b"\0")
        body.extend(struct.pack(">III", 3, len(v), off) + v + bytes(-len(v) % 4))

    def begin(n):
        raw = n.encode() + b"\0"
        body.extend(struct.pack(">I", 1) + raw + bytes(-len(raw) % 4))

    def end():
        body.extend(struct.pack(">I", 2))

    c = lambda *v: struct.pack(f">{len(v)}I", *v)  # noqa: E731
    begin("")
    begin("pinctrl@1000"); prop("phandle", c(1)); prop("gpio-controller", b"")
    prop("#gpio-cells", c(2)); prop("#interrupt-cells", c(2))
    begin("kb-state"); prop("phandle", c(2)); prop("pins", b"gpio67\0"); prop("function", b"gpio\0"); prop("bias-pull-up", b"")
    end(); end()
    begin("i2c@2000"); prop("clock-frequency", c(400000))
    begin("keyboard@3a"); prop("compatible", b"hid-over-i2c\0"); prop("reg", c(0x3A)); prop("hid-descr-addr", c(1))
    prop("interrupts-extended", c(1, 67, 8)); prop("reset-gpios", c(1, 70, 1))
    prop("pinctrl-0", c(2)); prop("pinctrl-names", b"default\0")
    end(); end()
    begin("remoteproc@3000"); prop("firmware-name", b"qcom/x/adsp.mbn\0"); end()
    begin("off"); prop("status", b"disabled\0"); prop("enable-gpios", c(1, 99, 0)); end()
    end()
    body.extend(struct.pack(">I", 9))
    total = 40 + len(body) + len(strings)
    return struct.pack(">10I", 0xD00DFEED, total, 40, 40 + len(body), 40, 17, 16, 0, len(strings), len(body)) + body + strings


def edid_blob():
    b = bytearray(128)
    b[:8] = b"\x00\xff\xff\xff\xff\xff\xff\x00"
    b[8:10] = ((12 << 10) | (5 << 5) | 14).to_bytes(2, "big")
    b[54:72] = bytes.fromhex("023a801871382d40582c4500132b2100001e")  # 1920x1080@60
    b[72:90] = b"\0\0\0\xfc\0Panel\n       "
    b[127] = -sum(b) & 0xFF
    return bytes(b)


def call(*argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        code = tool.main([str(a) for a in argv])
    return code, out.getvalue()


class DecoderTests(unittest.TestCase):
    def test_aml(self):
        devs = aml.scan(dsdt())
        bus, pad, misc = devs["\\_SB.I2C1"], devs["\\_SB.I2C1.TPAD"], devs["\\_SB.MISC"]
        self.assertEqual([aml.describe(r) for r in bus["resources"]], ["mmio 0xb80000+0x4000", "irq 4188 level-high"])
        self.assertEqual(pad["cid"], ["PNP0C50"])
        self.assertEqual(pad["sta"], 0xF)
        self.assertEqual(pad["hid_i2c_descriptor_candidates"], [0x20])
        self.assertEqual(pad["resources"][0]["address"], 0x2C)
        self.assertEqual((pad["resources"][1]["pin"], pad["resources"][1]["trigger"]), (3, "level-low"))
        self.assertEqual(misc["hid_candidates"], ["QCOM0F36"])
        self.assertEqual(misc["depends_on"], ["\\_SB.I2C1"])
        self.assertEqual([r["pin"] for r in misc["resources"]], [7, 9])

    def test_aml_garbage(self):
        blob = dsdt()
        for cut in range(36, len(blob), 7):
            aml.scan(blob[:cut])
        self.assertIsNone(aml.template(b"\x8c\xff\x00\x01\x79\x00"))

    def test_fdt(self):
        pins, buses, fw = decode.dt_wiring(fdt())
        self.assertEqual(sorted((p[1], p[2]) for p in pins), [(67, "gpio-irq"), (67, "mux"), (70, "gpio")])
        self.assertEqual(buses[0][:5], ("i2c", "i2c@2000", "0x3a", 400000, "hid-descr=0x1"))
        self.assertEqual(fw[0]["file"], "qcom/x/adsp.mbn")

    def test_small_decoders(self):
        e = decode.edid(edid_blob())
        self.assertEqual((e["manufacturer"], e["name"], e["mode"]["width"], e["mode"]["refresh"]), ("LEN", "Panel", 1920, 60.0))
        self.assertEqual(decode.device_path("02010c00d041030a00000000010106000001"), "Acpi(PNP0A03,0x0)/Pci(0x1,0x0)")
        self.assertEqual(decode.hid_usage(bytes.fromhex("050d0905a101")), "touchpad")
        self.assertEqual(decode.unwide("a%20b%u00e9"), "a b\u00e9")
        sm = bytes([1, 8, 0, 0, 1, 2, 0, 0]) + b"LENOVO\x0083QR\x00\x00"
        self.assertEqual(decode.smbios(sm), [{"structure": "system", "manufacturer": "LENOVO", "product": "83QR"}])


class ToolTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name).resolve()
        self.drive = self.dir / "usb"
        self.drive.mkdir()
        self.probe = self.dir / "probe.efi"
        self.probe.write_bytes(b"MZ probe")
        self.found = [{"path": str(self.drive), "label": "USB", "fs": "vfat", "size": 8 << 30, "device": "/dev/sdz1"}]
        patcher = mock.patch.object(tool, "drives", lambda: self.found)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.tmp.cleanup)

    def prepare(self, *extra):
        return call("prepare", "--probe", self.probe, "-y", *extra)

    def test_prepare_keeps_files_and_updates_flags(self):
        (self.drive / "mine.txt").write_text("keep")
        self.assertEqual(self.prepare("--no-firmware", "--poweroff")[0], 0)
        self.assertEqual((self.drive / "EFI/BOOT/BOOTAA64.EFI").read_bytes(), b"MZ probe")
        self.assertTrue((self.drive / "SWIFTOS/NOFW").exists())
        self.assertTrue((self.drive / "COLLECT-WINDOWS.cmd").exists())
        self.assertEqual(self.prepare()[0], 0)
        self.assertFalse((self.drive / "SWIFTOS/NOFW").exists())
        self.assertEqual((self.drive / "mine.txt").read_text(), "keep")

    def test_refusals(self):
        self.found[0]["fs"] = "exfat"
        self.assertIn("FAT32", self.prepare()[1])
        self.found[0]["fs"] = "vfat"
        self.assertEqual(self.prepare(self.dir)[0], 1)
        self.assertEqual(self.prepare("/", "--force")[0], 1)
        loader = self.drive / "efi/boot/bootaa64.efi"
        loader.parent.mkdir(parents=True)
        loader.write_bytes(b"MZ other")
        self.assertEqual(self.prepare()[0], 1)
        self.assertEqual(loader.read_bytes(), b"MZ other")
        self.assertEqual(self.prepare("--replace-loader")[0], 0)
        self.assertEqual(loader.with_name("BOOTAA64.BAK").read_bytes(), b"MZ other")
        self.found.append(dict(self.found[0], path=str(self.dir)))
        self.assertIn("several drives", self.prepare()[1])

    def test_linux_drives(self):
        tree = {"blockdevices": [
            {"name": "nvme0n1", "tran": "nvme", "children": [{"name": "p1", "fstype": "vfat", "mountpoint": "/boot/efi"}]},
            {"name": "sda", "tran": "usb", "rm": False, "children": [
                {"name": "sda1", "fstype": "vfat", "mountpoint": "/media/u", "size": 100}]}]}
        self.assertEqual([d["path"] for d in tool.linux_drives(tree)], ["/media/u"])

    def test_collect(self):
        self.assertEqual(call("collect", "--no-build")[0], 1)
        dtb = self.dir / "b.dtb"
        dtb.write_bytes(fdt())
        self.prepare("--dtb", dtb)
        run = self.drive / "SWIFTOS/RUN001"
        run.mkdir()
        cfg = bytearray(256)
        cfg[0:4] = bytes.fromhex("cb170711")
        (run / "DSDT.AML").write_bytes(dsdt())
        (run / "REPORT.TXT").write_text("soc: snapdragon-x2-glymur\n")
        (run / "STATUS.TXT").write_text("usb\n")
        (run / "FW0.BIN").write_bytes(b"\x7fELF\x01")
        (run / "MEMMAP.BIN").write_bytes(struct.pack("<IIQQQQ", 7, 0, 0x80000000, 0, 256, 8))
        (run / "CAPTURE.TXT").write_text(
            "swiftos-capture version=1\nmemmap stride=40 size=40\nreg name=ctr_el0 value=0x8444c004\n"
            f"pci seg=0 bus=1 dev=0 fn=0 config={cfg.hex()}\nedid kind=active data={edid_blob().hex()}\n"
            "file volume=0 size=5 path=/efi/../../adsp.mbn firmware=1 saved=FW0.BIN\n")
        win = self.drive / "SWIFTOS/WIN001/firmware/pkg"
        win.mkdir(parents=True)
        (win / "x.mbn").write_bytes(b"blob")
        out = self.dir / "out"
        code, log = call("collect", "--no-build", "-o", out)
        self.assertEqual(code, 0, log)
        self.assertIn("stopped during usb", log)
        dec = out / "RUN001/decoded"
        data = json.loads((dec / "capture.json").read_text())
        self.assertEqual(data["pci"][0]["vendor"], "17cb")
        self.assertTrue(data["firmware"]["needed"][0]["captured"])
        self.assertTrue((dec / "firmware/fw0-adsp.mbn").exists())
        self.assertIn("hid-descr=0x20", (dec / "buses.csv").read_text())
        self.assertIn("conventional", (dec / "memory-map.csv").read_text())
        names = zipfile.ZipFile(out / "capture-share.zip").namelist()
        self.assertIn("RUN001/decoded/pins.csv", names)
        self.assertFalse([n for n in names if n.lower().endswith((".mbn", "fw0.bin"))])


def module(**info):
    """A minimal ELF64 file holding only a .modinfo section."""
    body = b"".join(f"{k}={v}\0".encode() for k, vs in info.items() for v in ([vs] if isinstance(vs, str) else vs))
    names = b"\0.modinfo\0.shstrtab\0"
    head = bytearray(64)
    head[:4] = b"\x7fELF"
    shoff = 64 + len(body) + len(names)
    struct.pack_into("<Q", head, 0x28, shoff)
    struct.pack_into("<HHH", head, 0x3A, 64, 3, 2)

    def sh(name, off, size):
        return struct.pack("<IIQQQQIIQQ", name, 1, 0, 0, off, size, 0, 0, 1, 0)
    return bytes(head) + body + names + sh(0, 0, 0) + sh(1, 64, len(body)) + sh(10, 64 + len(body), len(names))


def tarball(files):
    buf_ = io.BytesIO()
    with tarfile.open(fileobj=buf_, mode="w") as t:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            t.addfile(info, io.BytesIO(data))
    return buf_.getvalue()


def deb(files):
    out = b"!<arch>\n"
    for name, data in (("debian-binary", b"2.0\n"), ("data.tar.gz", gzip.compress(tarball(files)))):
        out += f"{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(data):<10}`\n".encode() + data + b"\n" * (len(data) & 1)
    return out


def uncpio(data):
    files, o = {}, 0
    while True:
        size, nlen = int(data[o + 54:o + 62], 16), int(data[o + 94:o + 102], 16)
        name = data[o + 110:o + 110 + nlen - 1].decode()
        o = (o + 110 + nlen + 3) & ~3
        if name == "TRAILER!!!":
            return files
        files[name] = data[o:o + size]
        o = (o + size + 3) & ~3


class LiveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name).resolve()
        k = "./usr/lib/modules/7.4/kernel/"
        self.pkg = self.dir / "k.deb"
        self.pkg.write_bytes(deb({
            "./boot/vmlinuz-7.4": b"MZ kernel",
            "./usr/lib/firmware/7.4/device-tree/qcom/glymur-lenovo-yoga-slim7x.dtb": fdt(),
            k + "drivers/hid/i2c-hid/i2c-hid-of.ko.gz": gzip.compress(module(alias="of:N*T*Chid-over-i2cC*", depends="hid")),
            k + "drivers/hid/hid.ko": module(depends=""),
            k + "drivers/clk/other.ko": module(alias="of:N*T*Cother,clk"),
            k + "drivers/watchdog/wdt.ko": module(alias="of:N*T*Chid-over-i2c"),
            k + "drivers/remoteproc/pas.ko": module(alias="of:N*T*Chid-over-i2c", depends="helper"),
            k + "lib/helper.ko": module(),
            k + "drivers/soc/client.ko": module(alias="of:N*T*Chid-over-i2c", depends="pas"),
            k + "drivers/gpu/drm/msm/msm.ko": module(alias="of:N*T*Chid-over-i2c"),
        }))
        (self.dir / "busybox.static").write_bytes(b"busybox")

    def build(self, **kw):
        with contextlib.redirect_stdout(io.StringIO()):
            return live.build(self.dir, None, "tok", packages=[self.pkg], **kw)

    def test_build(self):
        files = self.build()
        cfg = files["BOOT.CFG"].decode()
        self.assertIn("swiftos.id=tok", cfg)
        self.assertIn("match D00.DTB|snapdragon-x2-glymur|lenovo|83QR", cfg)
        self.assertEqual(files["VMLINUZ.EFI"], b"MZ kernel")
        initrd = uncpio(gzip.decompress(files["INITRD.IMG"]))
        self.assertIn("init", initrd)
        self.assertEqual(initrd["etc/modules.early"].split(), [b"helper", b"hid", b"i2c_hid_of"])
        self.assertEqual(initrd["etc/modules.late"].split(), [b"pas", b"client"])

    def test_board_choice(self):
        files = self.build(board="yoga", display=True, options=["i2cscan"])
        self.assertIn(b"force D00.DTB", files["BOOT.CFG"])
        self.assertIn(b"swiftos.i2cscan=1", files["BOOT.CFG"])
        self.assertIn("lib/modules/msm.ko", uncpio(gzip.decompress(files["INITRD.IMG"])))
        self.assertIn(b"\nacpi\n", self.build(board="acpi")["BOOT.CFG"])
        with self.assertRaises(live.LiveError):
            self.build(board="nothing")

    def test_apk_verification(self):
        payload = gzip.compress(tarball({"bin/busybox.static": b"bb"}))
        control = gzip.compress(tarball({".PKGINFO": f"datahash = {hashlib.sha256(payload).hexdigest()}\n".encode()}))
        check = "Q1" + base64.b64encode(hashlib.sha1(control).digest()).decode()
        apk = gzip.compress(b"sig") + control + payload
        self.assertEqual(live.unpack_apk(apk, check, self.dir / "out"), b"bb")
        with self.assertRaises(live.LiveError):
            live.unpack_apk(apk, "Q1bad", self.dir / "out")
        with self.assertRaises(live.LiveError):
            live.unpack_apk(apk[:-1] + b"x", check, self.dir / "out")

    def test_prepare_live(self):
        drive = self.dir / "usb"
        drive.mkdir()
        probe = self.dir / "p.efi"
        probe.write_bytes(b"MZ")
        with mock.patch.object(tool, "drives", lambda: []), mock.patch.object(tool, "CACHE", self.dir):
            base = ("prepare", drive, "--force", "-y", "--no-build", "--probe", probe)
            code, log = call(*base, "--live", "--kernel-deb", self.pkg)
            self.assertEqual(code, 0, log)
            self.assertTrue((drive / "SWIFTOS/LIVE/INITRD.IMG").exists())
            self.assertEqual(call(*base)[0], 0)
            self.assertFalse((drive / "SWIFTOS/LIVE").exists())


if __name__ == "__main__":
    unittest.main()
