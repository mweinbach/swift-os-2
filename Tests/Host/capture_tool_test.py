#!/usr/bin/env python3
"""Tests for the hardware capture tool and its decoders."""
from __future__ import annotations

import base64
import contextlib
import csv
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import struct
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
from unittest import mock
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))
import swiftos_capture as tool  # noqa: E402
import aml  # noqa: E402
import decode  # noqa: E402
import live  # noqa: E402
import bootcfg  # noqa: E402
import bringup  # noqa: E402
import soc  # noqa: E402
import swiftos_link  # noqa: E402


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


def fdt(usb=False):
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
    begin("off"); prop("status", b"disabled\0"); prop("enable-gpios", c(1, 99, 0))
    if usb:
        begin("child"); prop("status", b"okay\0"); end()
    end()
    if usb:
        extra = [("/pmic@b", {"compatible": b"qcom,smb\0qcom,spmi-pmic\0", "status": b"disabled\0"},
                      [("phy@fd00", {"status": b"okay\0"}, [])]),
                     ("/usb@4000", {"usb-role-switch": b""},
                      [("port", {}, [("endpoint", {"phandle": c(8), "remote-endpoint": c(9)}, [])])]),
                     ("/pmic-glink", {}, [("connector@0", {"compatible": b"usb-c-connector\0"},
                                           [("ports", {}, [("port@0", {}, [("endpoint", {"phandle": c(9), "remote-endpoint": c(8)}, [])])])])])]

        def emit(name, props, kids):
            begin(name.lstrip("/"))
            for k, v in props.items():
                prop(k, v)
            for kid in kids:
                emit(*kid)
            end()
        for t in extra:
            emit(*t)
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
            k + "drivers/usb/gadget/libcomposite.ko": module(depends="helper"),
            k + "drivers/usb/gadget/function/usb_f_acm.ko": module(depends="libcomposite"),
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

    def test_tree_repair_and_wiring(self):
        self.assertEqual(live.repair_tree(fdt()), (fdt(), []))
        tree = fdt(usb=True)
        fixed, paths = live.repair_tree(tree)
        self.assertEqual(paths, ["/pmic@b"])
        self.assertEqual(len(fixed), len(tree))
        nodes = dict(decode.fdt_nodes(fixed))
        self.assertEqual(nodes["/pmic@b"]["status"], b"okay\0")
        self.assertEqual(nodes["/off"]["status"], b"disabled\0")
        self.assertEqual(nodes.keys(), dict(decode.fdt_nodes(tree)).keys())
        self.assertEqual(live.repair_tree(fixed), (fixed, []))
        self.assertEqual(live.connector_map(fixed), [("-", "/pmic-glink/connector@0", "/usb@4000")])

    def test_transport_loads_first(self):
        index = {"pas": ("drivers/remoteproc/pas.ko", {}), "qrtr": ("net/qrtr/qrtr.ko", {}),
                 "qrtr_smd": ("net/qrtr/qrtr-smd.ko", {"depends": ["qrtr"]})}
        self.assertEqual(live.closure(index, index), ["qrtr", "qrtr_smd", "pas"])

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
        linkd = self.dir / "linkd"
        linkd.write_bytes(b"linkd")
        (drive / "EFI/BOOT").mkdir(parents=True)
        (drive / "EFI/BOOT/BOOTAA64.EFI").write_bytes(efi(b"old"))
        with mock.patch.object(tool, "drives", lambda: []), mock.patch.object(tool, "CACHE", self.dir), \
                mock.patch.object(tool, "LINKD", linkd), mock.patch.dict(os.environ, SWIFTOS_LINK_KEY=str(self.dir / "key")):
            base = ("prepare", drive, "--force", "-y", "--no-build", "--probe", probe)
            live_args = ("--live", "--kernel-deb", self.pkg)
            code, log = call(*base, *live_args, "--replace-loader", "--link-wait", "5", "--link-cfg", "role=device")
            self.assertEqual(code, 0, log)
            initrd = uncpio(gzip.decompress((drive / "SWIFTOS/LIVE/INITRD.IMG").read_bytes()))
            self.assertEqual(initrd["bin/linkd"], b"linkd")
            self.assertEqual(initrd["etc/modules.link"].split(), [b"libcomposite", b"usb_f_acm"])
            self.assertIn("etc/link.sh", initrd)
            boot = drive / "SWIFTOS/BOOT"
            key = (boot / "LINK.KEY").read_bytes()
            self.assertEqual(key, (self.dir / "key").read_bytes())
            self.assertEqual((self.dir / "key").stat().st_mode & 0o777, 0o600)
            self.assertEqual(bootcfg.load(boot / "LINK.CFG"), {"role": "device", "wait": "5"})
            self.assertEqual((boot / "A/IMAGE.BIN").read_bytes(), efi(b"old"))
            self.assertEqual(len((boot / "STATE.CFG").read_bytes()), 128)

            payload = self.dir / "mine.efi"
            payload.write_bytes(efi(b"new"))
            code, log = call(*base, *live_args, "--payload", payload, "--payload-args=x=1", "--default", "payload")
            self.assertEqual(code, 0, log)
            self.assertEqual((boot / "LINK.KEY").read_bytes(), key)
            slot = bootcfg.slot_info(boot, "b")
            self.assertEqual((slot["name"], slot["args"]), ("mine.efi", "x=1"))
            self.assertEqual(slot["image"], "IMAGE.BIN " + hashlib.sha256(efi(b"new")).hexdigest())
            self.assertEqual(bootcfg.read_state(boot)["active"], "b")
            self.assertEqual(bootcfg.load(boot / "MENU.CFG")["default"], "payload")
            self.assertEqual(call(*base, *live_args, "--link-cfg", "role=sideways")[0], 1)
            self.assertEqual(call(*base, *live_args, "--no-link")[0], 0)
            self.assertFalse((boot / "LINK.KEY").exists())
            self.assertEqual(call(*base)[0], 0)
            self.assertFalse((drive / "SWIFTOS/LIVE").exists())


class SupervisorTests(unittest.TestCase):
    """Runs link-usb.sh against a stand-in for sysfs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.x = x = Path(self.tmp.name).resolve()
        src = (live.HERE / "link-usb.sh").read_text()
        src = re.sub(r"(?<![\w.])/(?=(sys|proc|etc|lib|mnt|tmp|run)/|dev/(?!null))", f"{x}/", src)
        self.put("link-usb.sh", src)
        for tool_, body in (("ip", ""), ("mountpoint", ""), ("linkd", ""), ("sync", ""),
                            ("dmesg", "echo 'SerialNumber: abc123'"),
                            ("timeout", f'shift; [ -e {x}/accept ] || case "$6" in *data_role) exit 1 ;; esac\n'
                                        f'case "$6" in *data_role) echo "[$5] other" > "$6"; exit 0 ;; esac\nexec "$@"')):
            self.put(f"bin/{tool_}", f"#!/bin/sh\n{body}\nexit 0\n")
            (x / "bin" / tool_).chmod(0o755)
        dt = "sys/firmware/devicetree/base"
        self.put(f"{dt}/compatible", "acme,board\0")
        self.put("etc/link-wiring", "acme,board /pmic-glink/connector@0 /usb@a\nacme,board /pmic-glink/connector@1 /usb@b\n")
        self.put("etc/modules.link", "")
        self.put("proc/cmdline", "")
        self.put("mnt/drive/SWIFTOS/BOOT/LINK.KEY", "k")
        self.put("sys/class/dmi/id/product_name", "box")
        for d in ("run", "tmp", "dev", "out", "sys/kernel/config/usb_gadget", "sys/bus/usb/devices", "sys/class/net",
                  "sys/class/udc", "sys/class/usb_role", "sys/class/typec", "sys/class/block"):
            (x / d).mkdir(parents=True, exist_ok=True)
        for i, n in enumerate("ab"):
            ctl = f"sys/devices/{n}.usb"
            self.put(f"{ctl}/usb_role/{n}.usb-role-switch/role", "device\n" if n == "a" else "host\n")
            self.link(f"sys/class/usb_role/{n}.usb-role-switch", f"{ctl}/usb_role/{n}.usb-role-switch")
            (x / dt / f"usb@{n}").mkdir()
            self.link(f"{ctl}/of_node", f"{dt}/usb@{n}")
            (x / dt / f"pmic-glink/connector@{i}").mkdir(parents=True)
            (x / dt / f"pmic-glink/connector@{i}/reg").write_bytes(struct.pack(">I", i))
            port = f"sys/devices/ucsi/typec/port{i}"
            self.put(f"{port}/data_role", "[host] device\n")
            self.put(f"{port}/power_role", "source [sink]\n")
            self.link(f"{port}/firmware_node", f"{dt}/pmic-glink/connector@{i}")
            self.link(f"sys/class/typec/port{i}", port)
        (x / "sys/devices/b.usb/sda").mkdir()
        self.link("sys/class/block/sda", "sys/devices/b.usb/sda")
        self.put("sys/devices/a.usb/udc/a.usb/state", "not attached\n")
        self.link("sys/class/udc/a.usb", "sys/devices/a.usb/udc/a.usb")
        self.put("sys/kernel/config/usb_gadget/a_usb/max_speed", "super-speed-plus\n")
        self.put("sys/kernel/debug/usb/a.usb/regdump", "GCTL = 0x1\nDSTS = 0x2\nOTHER = 0x3\n")
        self.put("sys/kernel/debug/usb/ucsi/u/command", "")
        status = 3 << 16 | 1 << 19 | 1 << 21 | 1 << 29
        self.put("sys/kernel/debug/usb/ucsi/u/response", f"0x{status:048x}\n")
        self.at(100)
        self.run_("setup", "sda", x / "out")

    def put(self, rel, text):
        (self.x / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.x / rel).write_text(text)

    def get(self, rel):
        return (self.x / rel).read_text().strip()

    def link(self, rel, target):
        (self.x / rel).symlink_to(self.x / target)

    def run_(self, *args):
        r = subprocess.run(["sh", str(self.x / "link-usb.sh"), *map(str, args)], capture_output=True, text=True,
                           env={**os.environ, "PATH": f"{self.x}/bin:{os.environ['PATH']}"})
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        return r.stdout

    def at(self, t):
        self.put("proc/uptime", f"{t}.00 0.00\n")

    def step(self, t):
        self.at(t)
        self.run_("step")
        return self.get("sys/class/usb_role/a.usb-role-switch/role")

    def plug(self, role, pd="yes"):
        self.put("sys/class/typec/port0/data_role", "[host] device\n" if role == "host" else "host [device]\n")
        self.put("sys/class/typec/port0-partner/supports_usb_power_delivery", pd + "\n")

    def test_alternates_without_a_partner(self):
        self.assertEqual(self.step(100), "device")
        self.assertEqual(self.get("sys/kernel/config/usb_gadget/a_usb/UDC"), "a.usb")
        self.assertEqual(self.step(111), "device")
        self.assertEqual(self.step(112), "host")
        self.assertEqual(self.step(124), "device")
        self.assertIn("b.usb role=host boot-drive port1", self.run_("ports"))

    def test_follows_the_cable(self):
        self.plug("host", pd="no")
        self.assertEqual(self.step(100), "host")
        self.assertEqual(self.step(123), "host")
        self.assertEqual(self.step(124), "device")
        self.assertEqual(self.step(136), "host")
        self.assertIn("port0 ucsi connected=1 mode=pd source=0 partner=dfp flags=usb raw=", self.get("run/link/log"))
        self.assertIn("a.usb idle:   GCTL=0x1 DSTS=0x2", self.get("run/link/log"))
        (self.x / "sys/class/typec/port0-partner/supports_usb_power_delivery").unlink()
        (self.x / "sys/class/typec/port0-partner").rmdir()
        self.step(137)
        self.assertIn("[137] link: a.usb: cable disconnected", self.get("run/link/log"))

    def test_falls_back_in_device_role(self):
        speed = "sys/kernel/config/usb_gadget/a_usb/max_speed"
        self.plug("device")
        self.put("accept", "")
        self.assertEqual(self.step(100), "device")
        self.assertEqual(self.step(124), "device")
        self.assertEqual(self.get(speed), "high-speed")
        self.step(148)
        self.assertEqual(self.get(speed), "super-speed-plus")
        self.assertIn("traded data roles, now host", self.get("run/link/log"))
        self.assertEqual(self.step(149), "host")
        # The trade is tried once; after that only the controller switches.
        self.assertEqual(self.step(173), "device")

    def test_declined_trade_and_pinned_role(self):
        self.put("run/link/cfg", "role device\n")
        self.plug("host")
        self.assertEqual(self.step(100), "device")
        self.assertEqual(self.step(200), "device")
        self.assertEqual(self.get("run/link/log").count("declined a trade to device"), 1)
        self.run_("save")
        self.assertIn("declined", self.get("out/link.log"))
        self.assertIn("a.usb role=device", self.get("out/link-ports.txt"))
        self.assertEqual(self.get("out/link-dmesg.txt"), "SerialNumber=<hidden>")

    def ucsi(self, data):
        status = 3 << 16 | 1 << 19 | data << 21 | 1 << 29
        self.put("sys/kernel/debug/usb/ucsi/u/response", f"0x{status:048x}\n")

    def test_leaves_a_charger_alone(self):
        self.ucsi(0)
        self.put("accept", "")
        self.plug("device")
        for t in (100, 112, 150, 300):
            self.assertEqual(self.step(t), "device")
        self.assertIn("a.usb role=device port0 charge-only", self.run_("ports"))
        self.assertNotIn("retrying", self.get("run/link/log"))
        # Data reported later returns the port to normal handling.
        self.ucsi(1)
        self.assertEqual(self.step(312), "device")
        self.assertNotIn("charge-only", self.run_("ports"))
        self.step(336)
        self.assertIn("retrying at high speed", self.get("run/link/log"))

    def test_charger_port_that_enumerates(self):
        self.ucsi(0)
        self.plug("device")
        self.step(100)
        self.put("sys/class/udc/a.usb/state", "configured\n")
        self.step(101)
        self.assertIn("data arrived on a charge-only port", self.get("run/link/log"))
        self.assertNotIn("charge-only", self.run_("ports"))

    def test_caps_a_link_that_keeps_resetting(self):
        speed = "sys/kernel/config/usb_gadget/a_usb/max_speed"
        trace = "sys/kernel/debug/tracing/instances/swlink/trace"
        reset = "irq/9-dwc3-5 [000] D..3. 10.5: dwc3_gadget_ep_disable: 0x000000000000000a: ep1out: mps 1024\n"
        self.put(trace, "")
        self.plug("device")
        self.put("sys/class/udc/a.usb/state", "configured\n")
        self.put("sys/class/udc/a.usb/current_speed", "super-speed-plus\n")
        self.step(100)
        for t, n in ((101, 2), (300, 2), (301, 0)):
            self.put(trace, reset * n + reset.replace("000a:", "000b:"))
            self.step(t)
        self.assertEqual(self.get(speed), "super-speed-plus")
        self.put(trace, reset)
        self.step(310)
        self.assertEqual(self.get(speed), "high-speed")
        self.assertEqual(self.get("sys/kernel/config/usb_gadget/a_usb/UDC"), "a.usb")
        self.assertIn("a.usb reset 3 times within three minutes", self.get("run/link/log"))
        self.assertIn("capped=high-speed", self.run_("ports"))


def efi(tag=b""):
    b = bytearray(0x200)
    b[:2] = b"MZ"
    struct.pack_into("<I", b, 0x3c, 0x40)
    b[0x40:0x46] = b"PE\0\0\x64\xaa"
    return bytes(b) + tag


class FakeMachine(threading.Thread):
    """Serves the link protocol to one client."""

    def __init__(self, key, replies, drop=(), clients=1):
        super().__init__(daemon=True)
        self.key, self.replies, self.seen = key, replies, []
        self.drop, self.clients = list(drop), clients
        self.server = socket.create_server(("127.0.0.1", 0))
        self.host = "127.0.0.1:%d" % self.server.getsockname()[1]
        self.start()

    def run(self):
        for _ in range(self.clients):
            self.serve(self.server.accept()[0])
        self.server.close()

    def serve(self, conn):
        f = conn.makefile("rb")
        while line := f.readline():
            _, n, command = line.decode().strip().split(" ", 2)
            payload = f.read(int(n))
            self.seen.append((command, payload))
            name = command.split()[0]
            if name in self.drop:
                self.drop.remove(name)
                break
            status, body = b"OK", b"ok\n"
            if name == "hello":
                body = b"swiftos-link 1 linux " + b"ab" * 16 + b"\n"
            elif name == "auth" and command[5:] != hashlib.sha256(self.key + b"ab" * 16).hexdigest():
                status, body = b"ERR", b"wrong key"
            elif name in self.replies:
                status, body = self.replies[name]
            conn.sendall(status + b" %d\n" % len(body) + body)
        f.close()
        conn.close()


class LinkTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name).resolve()
        self.key = b"k" * 32
        (self.dir / "key").write_bytes(self.key)
        # A real machine may be attached to this computer.
        for patcher in (mock.patch.dict(os.environ, SWIFTOS_LINK_KEY=str(self.dir / "key")),
                        mock.patch.object(swiftos_link, "console_ports", return_value=[])):
            patcher.start()
            self.addCleanup(patcher.stop)

    def cli(self, *argv):
        out = io.TextIOWrapper(io.BytesIO(), write_through=True)
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = swiftos_link.main([str(a) for a in argv])
        return code, out.buffer.getvalue().decode()

    def test_flash_and_boot(self):
        m = FakeMachine(self.key, {"flash": (b"OK", b"installed efi image in slot b\n")})
        (self.dir / "x.efi").write_bytes(efi())
        code, log = self.cli("--host", m.host, "flash", self.dir / "x.efi", "--name", "x", "--args=a=b", "--boot")
        self.assertEqual(code, 0, log)
        self.assertEqual([c for c, _ in m.seen[2:]],
                         [f"put image {hashlib.sha256(efi()).hexdigest()}", "config name x;args a=b", "flash", "boot b"])
        self.assertEqual(m.seen[2][1], efi())

    def test_errors_and_passthrough(self):
        m = FakeMachine(self.key, {"poke": (b"ERR", b"writes are off")})
        self.assertEqual(self.cli("--host", m.host, "poke", "0x10", "1"), (1, "error: writes are off\n"))
        m = FakeMachine(b"z" * 32, {})
        self.assertIn("refused", self.cli("--host", m.host, "info")[1])
        (self.dir / "blob").write_bytes(b"1234")
        self.assertIn("--raw", self.cli("--host", "127.0.0.1:1", "run", self.dir / "blob")[1])
        self.assertEqual(swiftos_link.split_host("[fe80::1%en5]:7"), ("fe80::1%en5", 7))
        self.assertEqual(swiftos_link.split_host("fe80::1"), ("fe80::1", swiftos_link.PORT))

    def test_options_after_command(self):
        m = FakeMachine(self.key, {"poke": (b"ERR", b"writes are off")})
        self.assertEqual(self.cli("poke", "0x10", "1", f"--host={m.host}", "--wait", "1"),
                         (1, "error: writes are off\n"))
        answers = [[], [("10.0.0.1", 7, "box")]]
        with mock.patch.object(swiftos_link, "discover", side_effect=answers), \
                mock.patch.object(swiftos_link, "serial_ports", return_value=[]), \
                mock.patch.object(swiftos_link.time, "sleep"):
            self.assertEqual(self.cli("find", "--wait", "30"), (0, "10.0.0.1 port 7 box\n"))
        for same in (["sh", "ls", "--timeout", "3"], ["drive", "default", "link", "--timeout", "3"],
                     ["run", "x", "--args", "--wait"]):
            self.assertEqual(swiftos_link.hoist_options(same), same)

    def test_reconnects_after_a_lost_link(self):
        m = FakeMachine(self.key, {"info": (b"OK", b"box\n")}, drop=["info"], clients=2)
        code, log = self.cli("--host", m.host, "info")
        self.assertEqual(code, 0, log)
        self.assertIn("reconnecting", log)
        self.assertTrue(log.endswith("box\n"))
        # A command that changes something is not sent twice.
        m = FakeMachine(self.key, {}, drop=["sh"], clients=2)
        link = swiftos_link.Link(swiftos_link.TCP(*swiftos_link.split_host(m.host)), self.key)
        link.reopen = lambda: swiftos_link.Link(swiftos_link.TCP(*swiftos_link.split_host(m.host)), self.key)
        with self.assertRaisesRegex(swiftos_link.LinkLost, "may have run"):
            link.call("sh reboot")
        self.assertEqual(link.text("info"), "ok\n")
        link.close()
        self.assertEqual([c for c, _ in m.seen].count("sh reboot"), 1)

    def test_notices_a_silent_machine(self):
        server = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(server.close)
        t = swiftos_link.TCP("127.0.0.1", server.getsockname()[1])
        self.addCleanup(t.close)
        t.watch, t.quiet, t.patience = True, 0.05, 0.1
        with mock.patch.object(t, "alive", return_value=False), self.assertRaisesRegex(swiftos_link.LinkLost, "stopped answering"):
            t.recv(30)
        t.patience, t.gone = 60.0, lambda: True
        with self.assertRaisesRegex(swiftos_link.LinkLost, "stopped answering"):
            t.recv(30)

    def test_pull(self):
        m = FakeMachine(self.key, {"status": (b"OK", b"capture LINUX001\n"),
                                   "tar": (b"OK", tarball({"./boot/cmdline.txt": b"quiet\n"}))})
        code, log = self.cli("--host", m.host, "pull", "-o", self.dir / "out")
        self.assertEqual(code, 0, log)
        self.assertIn("cmdline: quiet", (self.dir / "out/LINUX001/decoded/BRINGUP.md").read_text())
        with self.assertRaises(swiftos_link.LinkError):
            swiftos_link.unpack(tarball({"../evil": b"x"}), self.dir / "out2")

    def test_drive(self):
        drive = self.dir / "usb"
        (drive / "SWIFTOS").mkdir(parents=True)
        self.assertEqual(self.cli("drive", drive, "show")[0], 1)
        (drive / "SWIFTOS/CAPTURE.ID").write_text("x")
        (self.dir / "x.efi").write_bytes(efi())
        for cmd in (("install", self.dir / "x.efi"), ("confirm", "a"), ("once", "a"), ("default", "payload", "--timeout", "3"),
                    ("pair",), ("set", "poke=on")):
            code, log = self.cli("drive", drive, *cmd)
            self.assertEqual(code, 0, log)
        for want in ("default payload after 3 s", "active a", "once a", "slot a: x.efi", "link: paired poke=on"):
            self.assertIn(want, log)
        self.assertIn("slot a: empty", self.cli("drive", drive, "erase", "a")[1])

    def test_collects_link_sessions(self):
        drive = self.dir / "usb"
        run = drive / "SWIFTOS/LINK001"
        run.mkdir(parents=True)
        (run / "STATUS.TXT").write_text("complete\n")
        (run / "link.log").write_text("[30] link: ready\n[42] role a -> host\n")
        with mock.patch.object(tool, "drives", lambda: []):
            code, log = call("collect", drive, "-o", self.dir / "got", "--no-build")
        self.assertEqual(code, 0, log)
        self.assertIn("- [42] role a -> host", (self.dir / "got/LINK001/decoded/BRINGUP.md").read_text())

    def test_bringup(self):
        smmu = struct.pack("<BHBIIIQI", 3, 28, 0, 0, 0, 0, 0x15000000, 0)
        name = b"\\_SB.USB0\0\0"
        dev = struct.pack("<BHBIII", 1, 29 + len(name) + 20, 0, 0, 1, 29 + len(name)) + struct.pack("<IIIB", 0, 1, 0, 40)
        dev += name + struct.pack("<5I", 0, 0, 0x1420, 48, 1)
        nodes = bringup.iort(table(b"IORT", struct.pack("<III", 2, 48, 0) + smmu + dev))
        self.assertEqual(nodes[1]["name"], "\\_SB.USB0")
        self.assertEqual(nodes[1]["mappings"], [{"input": "0x0", "count": 1, "output": "0x1420", "to": "smmu-v1v2@0x15000000"}])
        mm = b"".join(struct.pack("<IIQQQQ", t, 0, a, 0, n, 8) for t, a, n in ((7, 0x1000, 2), (4, 0x3000, 2), (6, 0x5000, 1)))
        self.assertEqual(bringup.free_ranges(mm, 40), [[0x1000, 0x5000]])

        run = self.dir / "RUN001"
        (run / "usb-link/dwc3-a600000.usb").mkdir(parents=True)
        (run / "usb-link/controllers.txt").write_text("a600000.usb compatible=qcom,snps-dwc3 \na600000.usb path=/soc/a600000.usb\n"
                                                      "a600000.usb driver=dwc3-qcom\n")
        (run / "usb-link/dwc3-a600000.usb/regdump.txt").write_text("GSNPSID = 0x33313130\n")
        (run / "usb-link/roles.txt").write_text("a600000.usb-role-switch role=device\n")
        (run / "boot-drive.txt").write_text("/sys/devices/soc/a600000.usb/xhci/usb1\n")
        (run / "CAPTURE.TXT").write_text("bootenv usbfn=0 usbhost=1 serial=0 path=010106000002030506000000\n"
                                         "usbhost speed=3 ports=2 status=0101,0000 path=010106000002\n"
                                         "image base=0x1000 size=0x10 guid=g module=UsbfnDwc3Dxe.dll\n")
        decode.decode(run, None, None)
        text = (run / "decoded/BRINGUP.md").read_text()
        for want in ("host Pci(0x2,0x0): 2 ports, connected [0] (boot drive)", "UsbfnDwc3Dxe.dll",
                     "driver=dwc3-qcom (boot drive)", "GSNPSID=0x33313130"):
            self.assertIn(want, text)
        self.assertIn("BRINGUP.md", (run / "decoded/SUMMARY.md").read_text())


def tree(props, *kids):
    """A flattened device tree from (name, props, *kids)."""
    strings, body = bytearray(), bytearray()

    def emit(name, props, *kids):
        raw = name.encode() + b"\0"
        body.extend(struct.pack(">I", 1) + raw + bytes(-len(raw) % 4))
        for k, v in props.items():
            if isinstance(v, str):
                v = v.encode() + b"\0"
            elif isinstance(v, (list, tuple)):
                v = struct.pack(f">{len(v)}I", *v)
            body.extend(struct.pack(">III", 3, len(v), len(strings)) + v + bytes(-len(v) % 4))
            strings.extend(k.encode() + b"\0")
        for kid in kids:
            emit(*kid)
        body.extend(struct.pack(">I", 2))
    emit("", props, *kids)
    body.extend(struct.pack(">I", 9))
    return struct.pack(">10I", 0xD00DFEED, 40 + len(body) + len(strings), 40, 40 + len(body), 40, 17, 16, 0,
                       len(strings), len(body)) + body + strings


def board():
    one = {"#address-cells": [1], "#size-cells": [1]}
    return tree({**one, "interrupt-parent": [1]},
                ("cpus", {"#address-cells": [1], "#size-cells": [0]},
                 ("cpu@0", {"device_type": "cpu", "compatible": "arm,x", "reg": [0], "enable-method": "psci"}),
                 ("idle-states", {}, ("ret", {"compatible": "arm,idle-state", "arm,psci-suspend-param": [4]}))),
                ("reserved-memory", {**one, "ranges": b""}, ("fw@9000", {"reg": [0x9000, 0x100], "no-map": b""})),
                ("psci", {"compatible": "arm,psci-1.0", "method": "smc"}),
                ("soc", {**one, "compatible": "simple-bus", "ranges": [0, 0x10000, 0x10000]},
                 ("interrupt-controller@0", {"compatible": "arm,gic-v3", "reg": [0, 0x100], "phandle": [1],
                                             "#interrupt-cells": [3], "interrupt-controller": b""}),
                 ("clock-controller@100", {"compatible": "acme,gcc", "reg": [0x100, 0x100], "phandle": [2],
                                           "#clock-cells": [1], "#reset-cells": [1], "clocks": [0, 3]}),
                 ("phy@200", {"compatible": "acme,pcie-phy", "reg": [0x200, 0x10], "phandle": [3],
                              "#clock-cells": [0], "#phy-cells": [0], "clocks": [2, 5]}),
                 ("i2c@300", {"compatible": "qcom,geni-i2c", "reg": [0x300, 0x10], "interrupts": [2, 92, 4],
                              "clocks": [2, 7], "clock-names": "se", "#address-cells": [1], "#size-cells": [0]},
                  ("keyboard@3a", {"compatible": "hid-over-i2c", "reg": [0x3a], "interrupts": [0, 10, 8]})),
                 ("spi@400", {"compatible": "qcom,geni-spi", "reg": [0x400, 0x10], "status": "disabled"}),
                 ("a@500", {"compatible": "acme,one", "phandle": [5], "mboxes": [6], "#mbox-cells": [0]}),
                 ("b@600", {"compatible": "acme,two", "phandle": [6], "mboxes": [5], "#mbox-cells": [0]})))


class SocTests(unittest.TestCase):
    def test_devices_and_order(self):
        devs = soc.devices(soc.Tree(board(), decode))
        i2c, kb = devs["/soc/i2c@300"], devs["/soc/i2c@300/keyboard@3a"]
        self.assertEqual(soc.reg_text(i2c), "0x10300+0x10")
        self.assertEqual(soc.reg_text(kb), "0x3a")
        self.assertEqual(i2c["irqs"], [("", "gic", "espi92", 4188, "high")])
        self.assertEqual(i2c["needs"]["clocks"], ["se=clock-controller@100:7"])
        self.assertEqual((kb["subsystem"], i2c["subsystem"]), ("input", "serial-bus"))
        self.assertFalse(devs["/soc/spi@400"]["enabled"])
        self.assertEqual(devs["/soc/clock-controller@100"]["deps"], [])
        self.assertIn("/soc/clock-controller@100", soc.closure(devs, kb["node"]))
        levels, broken = soc.bringup_order(devs)
        at = {p: i for i, lv in enumerate(levels) for p in lv}
        self.assertLess(at["/soc/clock-controller@100"], at["/soc/phy@200"])
        self.assertLess(at["/soc/i2c@300"], at[kb["node"]])
        self.assertEqual(len(broken), 1)
        self.assertEqual(len(at), sum(d["enabled"] for d in devs.values()))

    def test_live_decoders(self):
        db = soc.cmd_db("Slave ARC (v16.0)\n---\n0x30000: cx.lvl [00 00 10 00 40 00 00 00]\n"
                        "Slave VRM (v1.0)\n0x40800: ldob1 [01 00]\nSlave BCM (v16.0)\n0x50000: MC0 [80 9f d5 00 30 00 02 00]\n")
        self.assertEqual(db["cx.lvl"]["levels"], [0, 16, 64])
        self.assertEqual((db["MC0"]["width"], db["MC0"]["vcd"]), (48, 2))
        self.assertEqual(soc.rpmh_name(db, 0x40804), "ldob1.enable")
        pre = "  init-1 [000] ..... 1.250000: "
        tr = soc.trace("\n".join(pre + l for l in (
            "rpmh_send_msg: apps_rsc: tcs(m): 0 [active] cmd(n): 0 msgid: 0x10108 addr: 0x30000 data: 0x2 complete: 1",
            "scm_smc_request: smc_id:0xc2000205 svc_id:0x02 cmd_id:0x05 args_cnt:1 args:{0x1}",
            "scmi_msg_dump: id=0 ch=10 pt=13 t=CMND msg_id=04 seq=0020 s=0 pyld=0000000000000000",
            "scmi_msg_dump: id=0 ch=10 pt=13 t=RESP msg_id=04 seq=0020 s=0 pyld=" + struct.pack("<4I", 1, 900000, 50, 30).hex(),
            "spmi_write_begin: opc=48 sid=03 addr=0xc144 len=1 buf=0x[01]")), db)
        self.assertEqual(tr["rpmh"], [{"resource": "cx.lvl", "state": "active", "values": [2]}])
        self.assertEqual(tr["scm"][0]["service"], "pil")
        self.assertEqual(tr["scmi_performance"]["domains"]["0"]["levels"][0]["level"], 900000)
        self.assertEqual(tr["other"]["spmi"], ["sid 0x3 peripheral 0xc100: 1 writes"])
        clk = soc.clocks(" xo   1 1 0 19200000 0 0 50000 Y deviceless no_connection_id\n"
                         "    gcc_a 0 0 0 9600000 0 0 50000 N 300.i2c se\n" + " " * 40 + "400.spi core\n")
        self.assertEqual((clk[1]["parent"], clk[1]["rate"], clk[1]["consumers"]), ("xo", 9600000, ["300.i2c:se", "400.spi:core"]))
        dom = soc.domains("a\nb\n---\ncx on 0\n" + " " * 40 + "gdsc\n    300.i2c active 0 SW\n")
        self.assertEqual(dom["cx"], {"state": "on", "children": ["gdsc"], "devices": ["300.i2c"]})
        self.assertEqual(soc.i2c_hid("1e0000018a0021002400180025004000220023008d04db83030000000000")["id"], "048d:83db")

    def test_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            run = Path(tmp) / "LINUX001"
            (run / "soc").mkdir(parents=True)
            ctl, ns = bytearray(4096), bytearray(4096)
            ctl[24:28] = b"DISK"
            struct.pack_into("<I", ctl, 80, 0x20000)
            struct.pack_into("<I", ctl, 272, 16384)
            struct.pack_into("<Q", ns, 0, 2048)
            ns[130] = 9
            files = {
                "REPORT.TXT": "kernel: 7.4\ndt.model: Box\n", "firmware.dtb": board(),
                "dmesg.txt": "[ 0.1] GICv3: 960 SPIs implemented\n[ 0.2] GIC: enabling workaround for erratum 1\n",
                "cpus.txt": "cpu0 midr_el1=0x00000000512f0021\ncpu0 cpu_capacity=764\n",
                "bus-platform.txt": "10300.i2c driver=geni_i2c modalias=x  of=/soc/i2c@300\n",
                "soc/memblock.txt": "   0: 0x80000000..0xbfffffff    0 NONE\n   1: 0xc0000000..0xc0000fff    0 NOMAP\n",
                "soc/memory.txt": "dram_frequencies=4000000000 500000000\n",
                "soc/scmi.txt": "scmi0 protocol=0x10 message=0x0 status=0x0 data=00020000\n"
                                "scmi0 protocol=0x10 message=0x6 args=0 status=0x0 data=00000002,00008013\n"
                                "scmi0 protocol=0x13 message=0x1 status=0x0 data=00020001\n"
                                "scmi0 protocol=0x13 message=0x4 args=0,0 status=0x0 data=00000001,000f4240,00000010,0000001e,000f4240,00000000\n"
                                "scmi0 protocol=0x13 message=0xb args=0,7 status=0x0 data=00000005,0,19980118,0,4,1998011c,0\n",
                "soc/qrtr.txt": "service=64 version=1 instance=1 node=1 port=9\n",
                "soc/nvme0-controller.bin": bytes(ctl), "soc/nvme0-ns1.bin": bytes(ns)}
            for name, data in files.items():
                (run / name).write_bytes(data if isinstance(data, bytes) else data.encode())
            decode.decode(run)
            out = run / "decoded"
            text = (out / "SOC.md").read_text()
            for want in ("MIDR 0x512f0021 capacity 764", "1 GiB mappable", "4000 4795", "960 SPIs", "erratum 1",
                         "0x13 performance, 0x80 vendor", "level-set 0x19980118+0x4 doorbell 0x1998011c",
                         "servreg-locator", "nvme0 DISK", "64 MiB preferred", "1 MiB in 512-byte blocks", "spi@400"):
                self.assertIn(want, text)
            with open(out / "soc-devices.csv") as f:
                rows = {r["node"]: r for r in csv.DictReader(f)}
            self.assertEqual(rows["/soc/i2c@300"]["linux"], "geni_i2c")
            self.assertIn("SOC.md", (out / "SUMMARY.md").read_text())
            # A UEFI capture gets no survey.
            (Path(tmp) / "RUN001").mkdir()
            decode.decode(Path(tmp) / "RUN001")
            self.assertFalse((Path(tmp) / "RUN001/decoded/SOC.md").exists())


if __name__ == "__main__":
    unittest.main()
