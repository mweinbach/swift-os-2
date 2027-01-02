"""Turns a raw hardware capture into readable tables for bring-up."""
from __future__ import annotations

import csv
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import uuid
from urllib.parse import unquote

import aml
import bringup
import soc

u16, u32, u64 = aml.u16, aml.u32, aml.u64

MEMORY_TYPES = ["reserved", "loader-code", "loader-data", "boot-code", "boot-data", "runtime-code",
                "runtime-data", "conventional", "unusable", "acpi-reclaim", "acpi-nvs", "mmio",
                "mmio-port", "pal-code", "persistent", "unaccepted"]
CONFIG_TABLES = {
    "8868e871-e4f1-11d3-bc22-0080c73c8881": "ACPI 2.0", "eb9d2d30-2d88-11d3-9a16-0090273fc14d": "ACPI 1.0",
    "f2fd1544-9794-4a2c-992e-e5bbcf20e394": "SMBIOS 3", "eb9d2d31-2d88-11d3-9a16-0090273fc14d": "SMBIOS",
    "b1b621d5-f19c-41a5-830b-d9152c69aae0": "device tree", "b122a263-3661-4f68-9929-78f8b5d62180": "ESRT",
    "dcfa911d-26eb-469f-a220-38b7dc461220": "memory attributes",
    "36122546-f7e7-4c8f-bd9b-eb8525b50c0b": "conformance profiles",
    "eb66918a-7eef-402a-842e-931d21c38ae9": "RT properties",
    "49152e77-1ada-4764-b7a2-7afefed95e8b": "debug image info",
    "7739f24c-93d7-11d4-9a3a-0090273fc14d": "HOB list",
}
PCI_CAPS = {1: "pm", 5: "msi", 0x10: "pcie", 0x11: "msix", 9: "vendor"}
PCI_EXT = {1: "aer", 3: "serial", 0x0D: "acs", 0x0E: "ari", 0x10: "sriov", 0x18: "ltr", 0x1E: "l1ss",
           0x1B: "pasid", 0x0F: "ats", 0x23: "dvsec", 0x0B: "vsec"}


def unwide(text):
    text = re.sub(r"%u([0-9a-f]{4})", lambda m: chr(int(m.group(1), 16)), text)
    return unquote(text)


def records(text):
    out = {}
    for line in text.splitlines():
        parts = line.split()
        if not parts:
            continue
        fields = dict(p.split("=", 1) for p in parts[1:] if "=" in p)
        out.setdefault(parts[0], []).append(fields)
    return out


def num(v):
    return int(v, 0)


# ---------------------------------------------------------------- decoders

def device_path(hexdata):
    b, o, parts = bytes.fromhex(hexdata or ""), 0, []
    while o + 4 <= len(b):
        t, s, n = b[o], b[o + 1], u16(b, o + 2)
        if n < 4 or o + n > len(b):
            break
        d = b[o:o + n]
        if (t, s) == (1, 1) and n >= 6:
            parts.append(f"Pci({d[5]:#x},{d[4]:#x})")
        elif (t, s) == (2, 1) and n >= 12:
            # Device paths swap the bytes within each half of the EISA ID.
            parts.append(f"Acpi({aml.eisa(bytes((d[5], d[4], d[7], d[6])), 0)},{u32(d, 8):#x})")
        elif (t, s) == (3, 5) and n >= 6:
            parts.append(f"USB({d[4]},{d[5]})")
        elif (t, s) == (3, 23) and n >= 16:
            parts.append(f"NVMe({u32(d, 4)})")
        elif (t, s) == (3, 18) and n >= 10:
            parts.append(f"Sata({u16(d, 4)})")
        elif (t, s) == (3, 25) and n >= 6:
            parts.append(f"UFS({d[4]},{d[5]})")
        elif (t, s) == (3, 29) and n >= 5:
            parts.append(f"eMMC({d[4]})")
        elif (t, s) == (4, 1) and n >= 42:
            parts.append(f"HD({u32(d, 4)},start={u64(d, 8)},sectors={u64(d, 16)})")
        elif (t, s) == (3, 14) and n >= 19:
            parts.append(f"Uart({u64(d, 8)},{d[16]})")
        elif (t, s) in ((1, 4), (3, 10), (4, 3), (4, 6), (4, 7)) and n >= 20:
            kind = {(1, 4): "VenHw", (3, 10): "VenMsg", (4, 3): "VenMedia", (4, 6): "FvFile", (4, 7): "Fv"}[t, s]
            parts.append(f"{kind}({uuid.UUID(bytes_le=d[4:20])})")
        elif (t, s) == (4, 4):
            parts.append(d[4:].decode("utf-16-le", "replace").rstrip("\0"))
        else:
            parts.append(f"Path({t},{s},{d[4:].hex()})")
        o += n
    return "/".join(parts)


def pci_function(config):
    info = {"vendor": f"{u16(config, 0):04x}", "device": f"{u16(config, 2):04x}",
            "class": f"{u32(config, 8) >> 8:06x}", "revision": config[8], "capabilities": []}
    if config[0x0E] & 0x7F == 0:
        info["subsystem"] = f"{u16(config, 0x2C):04x}:{u16(config, 0x2E):04x}"
    elif config[0x0E] & 0x7F == 1:
        info["secondary_bus"] = config[0x19]
    o, seen = config[0x34] & 0xFC if config[6] & 0x10 else 0, set()
    while 0x40 <= o < 0xFC and o not in seen:
        seen.add(o)
        cap = config[o]
        info["capabilities"].append(PCI_CAPS.get(cap, f"{cap:#x}"))
        if cap == 0x10 and o + 0x14 <= 256:
            link, status = u32(config, o + 0x0C), u16(config, o + 0x12)
            if link:
                info["link_max"] = f"gen{link & 0xF} x{(link >> 4) & 0x3F}"
                info["link_now"] = f"gen{status & 0xF} x{(status >> 4) & 0x3F}"
        o = config[o + 1] & 0xFC
    o = 0x100
    while 0x100 <= o <= len(config) - 4 and o not in seen:
        seen.add(o)
        head = u32(config, o)
        if head in (0, 0xFFFFFFFF):
            break
        info["capabilities"].append(PCI_EXT.get(head & 0xFFFF, f"ext{head & 0xFFFF:#x}"))
        o = (head >> 20) & 0xFFC
    return info


def edid(b):
    if len(b) < 128 or b[:8] != b"\x00\xff\xff\xff\xff\xff\xff\x00":
        return None
    m = int.from_bytes(b[8:10], "big")
    info = {"manufacturer": "".join(chr(64 + ((m >> s) & 31)) for s in (10, 5, 0)),
            "product": f"{u16(b, 10):04x}", "year": 1990 + b[17], "version": f"{b[18]}.{b[19]}",
            "size_cm": f"{b[21]}x{b[22]}", "checksum_ok": sum(b[:128]) % 256 == 0}
    for o in range(54, 126, 18):
        d = b[o:o + 18]
        clock = u16(d, 0) * 10000
        if clock and "mode" not in info:
            w, hb = d[2] | (d[4] & 0xF0) << 4, d[3] | (d[4] & 0x0F) << 8
            h, vb = d[5] | (d[7] & 0xF0) << 4, d[6] | (d[7] & 0x0F) << 8
            info["mode"] = {"width": w, "height": h, "pixel_clock": clock,
                            "refresh": round(clock / ((w + hb) * (h + vb)), 2) if w and h else 0}
        elif not clock and d[3] == 0xFC:
            info["name"] = d[5:].split(b"\n")[0].decode("ascii", "replace").strip()
    return info


SMBIOS = {
    0: ("bios", {4: "vendor", 5: "version", 8: "date"}, {}),
    1: ("system", {4: "manufacturer", 5: "product", 6: "version", 0x19: "sku", 0x1A: "family"}, {}),
    2: ("board", {4: "manufacturer", 5: "product", 6: "version"}, {}),
    3: ("chassis", {4: "manufacturer", 6: "version"}, {"type": (5, 1)}),
    4: ("processor", {4: "socket", 7: "manufacturer", 0x10: "version", 0x22: "part"},
        {"id": (8, 8), "max_mhz": (0x14, 2), "cores": (0x23, 1), "threads": (0x25, 1)}),
    7: ("cache", {4: "name"}, {"size": (9, 2)}),
    8: ("port", {4: "internal", 8: "external"}, {"type": (9, 1)}),
    9: ("slot", {4: "name"}, {"type": (5, 1), "usage": (7, 1)}),
    16: ("memory-array", {}, {"max_kb": (7, 4), "devices": (0x0D, 2)}),
    17: ("memory", {0x10: "locator", 0x11: "bank", 0x17: "manufacturer", 0x1A: "part"},
         {"size": (0x0C, 2), "type": (0x12, 1), "mts": (0x15, 2), "extended_mb": (0x1C, 4)}),
    19: ("memory-range", {}, {"start_kb": (4, 4), "end_kb": (8, 4), "start": (0x0F, 8), "end": (0x17, 8)}),
    22: ("battery", {4: "location", 5: "manufacturer", 8: "name"}, {"capacity": (0x0A, 2), "mv": (0x0C, 2)}),
    41: ("onboard", {4: "name"}, {"type": (5, 1), "bus": (0x0A, 1), "devfn": (0x0B, 1)}),
    43: ("tpm", {0x12: "description"}, {"major": (8, 1), "minor": (9, 1)}),
    44: ("processor-extra", {}, {"block_type": (7, 1)}),
    45: ("firmware", {4: "component", 5: "version", 9: "release", 0x0A: "manufacturer"}, {}),
}


def smbios(b):
    out, o = [], 0
    while o + 4 <= len(b):
        t, n = b[o], b[o + 1]
        end = b.find(b"\0\0", o + n)
        if n < 4 or end < 0:
            break
        d, strings = b[o:o + n], b[o + n:end].decode("ascii", "replace").split("\0")
        name, text, nums = SMBIOS.get(t, (f"type-{t}", {}, {}))
        item = {"structure": name}
        for off, key in text.items():
            if off < n and 0 < d[off] <= len(strings) and strings[d[off] - 1].strip():
                item[key] = strings[d[off] - 1].strip()
        for key, (off, width) in nums.items():
            if off + width <= n:
                item[key] = int.from_bytes(d[off:off + width], "little")
        if t == 44 and n > 6:
            item["data"] = d[6:].hex()
        if t != 127:
            out.append(item)
        o = end + 2
    return out


def cpu_features(regs):
    def f(reg, shift):
        return (regs.get(reg, 0) >> shift) & 0xF
    pa = {0: 32, 1: 36, 2: 40, 3: 42, 4: 44, 5: 48, 6: 52, 7: 56}
    mm0 = "id_aa64mmfr0_el1"
    return {
        "physical_address_bits": pa.get(f(mm0, 0)),
        "asid_bits": 16 if f(mm0, 4) == 2 else 8,
        "granule_4k": f(mm0, 28) != 0xF, "granule_16k": f(mm0, 20) != 0, "granule_64k": f(mm0, 24) != 0xF,
        "el2": f("id_aa64pfr0_el1", 8) != 0, "gic_sysregs": f("id_aa64pfr0_el1", 24) != 0,
        "sve": f("id_aa64pfr0_el1", 32) != 0, "sme": f("id_aa64pfr1_el1", 24) != 0,
        "lse_atomics": f("id_aa64isar0_el1", 20) >= 2, "vhe": f("id_aa64mmfr1_el1", 8) != 0,
        "cache_line": 4 << f("ctr_el0", 16),
    }


def cache_size(ccsidr, regs):
    line = 1 << ((ccsidr & 7) + 4)
    if (regs.get("id_aa64mmfr2_el1", 0) >> 20) & 0xF:
        ways, sets = ((ccsidr >> 3) & 0x1FFFFF) + 1, ((ccsidr >> 32) & 0xFFFFFF) + 1
    else:
        ways, sets = ((ccsidr >> 3) & 0x3FF) + 1, ((ccsidr >> 13) & 0x7FFF) + 1
    return line * ways * sets


def hid_usage(b):
    o, page = 0, None
    while o < len(b):
        head = b[o]
        if head == 0xFE:
            break
        n = (0, 1, 2, 4)[head & 3]
        v = int.from_bytes(b[o + 1:o + 1 + n], "little")
        if head & 0xFC == 0x04:
            page = v
        elif head & 0xFC == 0x08:
            return {(1, 2): "mouse", (1, 6): "keyboard", (1, 0x80): "system-control", (0x0C, 1): "consumer",
                    (0x0D, 4): "touchscreen", (0x0D, 5): "touchpad", (0x0D, 2): "pen",
                    (0x20, 1): "sensor"}.get((page, v), f"usage {page or 0:#x}:{v:#x}")
        o += 1 + n
    return "unknown"


def firmware_kind(b):
    if b[:4] == b"\x7fELF":
        return "elf32" if b[4:5] == b"\x01" else "elf64"
    if b[:4] == b"\xd0\x0d\xfe\xed":
        return "devicetree"
    if b[40:44] == b"_FVH":
        return "uefi-volume"
    if b[:1] == b"{":
        return "json"
    return "binary"


# ------------------------------------------------------------- device tree

def fdt_nodes(b):
    if len(b) < 40 or b[:4] != b"\xd0\x0d\xfe\xed":
        return []
    off, soff = struct.unpack_from(">II", b, 8)
    nodes, stack, o = [], [], off
    while o + 4 <= len(b):
        tok = struct.unpack_from(">I", b, o)[0]
        o += 4
        if tok == 1:
            end = b.index(b"\0", o)
            stack.append(b[o:end].decode("ascii", "replace"))
            o = (end + 4) & ~3
            nodes.append(("/".join(stack) or "/", {}))
        elif tok == 2:
            stack.pop()
        elif tok == 3:
            n, name = struct.unpack_from(">II", b, o)
            key = b[soff + name:b.index(b"\0", soff + name)].decode("ascii", "replace")
            nodes[-1][1][key] = b[o + 8:o + 8 + n]
            o = (o + 8 + n + 3) & ~3
        elif tok != 4:
            break
    return nodes


def cells(v):
    return list(struct.unpack(f">{len(v) // 4}I", v[:len(v) // 4 * 4]))


def strs(v):
    return [s.decode("ascii", "replace") for s in v.split(b"\0") if s]


def dt_wiring(b):
    """Pin, bus, and firmware facts from a device tree."""
    nodes = fdt_nodes(b)
    by_path = dict(nodes)
    handles = {cells(p["phandle"])[0]: path for path, p in nodes if len(p.get("phandle", b"")) == 4}

    def enabled(path):
        while path not in ("", "/"):
            if strs(by_path.get(path, {}).get("status", b"okay"))[0] not in ("okay", "ok"):
                return False
            path = path.rsplit("/", 1)[0]
        return True

    def parent(path):
        return path.rsplit("/", 1)[0] or "/"

    def short(path):
        return path.rsplit("/", 1)[-1]

    def irq_parent(path):
        while True:
            p = by_path.get(path, {})
            if "interrupt-parent" in p:
                return handles.get(cells(p["interrupt-parent"])[0])
            if path == "/":
                return None
            path = parent(path)

    pins, buses, firmware = [], [], []
    trig = {1: "edge-high", 2: "edge-low", 3: "edge-both", 4: "level-high", 8: "level-low"}
    for path, p in nodes:
        if not enabled(path):
            continue
        compat = " ".join(strs(p.get("compatible", b"")))
        for fw in strs(p.get("firmware-name", b"")):
            firmware.append({"device": path, "compatible": compat, "file": fw})
        for key, v in p.items():
            if key == "gpios" or key.endswith("-gpios") or key.endswith("-gpio"):
                c, i = cells(v), 0
                while i < len(c) and c[i] in handles:
                    ctl = handles[c[i]]
                    n = (cells(by_path[ctl].get("#gpio-cells", b"\0\0\0\2")) or [2])[0]
                    args = c[i + 1:i + 1 + n]
                    if args:
                        mode = "active-low" if n > 1 and args[1] & 1 else "active-high"
                        pins.append((short(ctl), args[0], "gpio", mode, "", path, f"{key} {compat}".strip()))
                    i += 1 + n
            elif re.fullmatch(r"pinctrl-\d+", key):
                names = strs(p.get("pinctrl-names", b""))
                idx = int(key.split("-")[1])
                state = names[idx] if idx < len(names) else key
                for h in cells(v):
                    cfg = handles.get(h)
                    if not cfg:
                        continue
                    ctl = parent(cfg)
                    for sub, q in nodes:
                        if sub == cfg or sub.startswith(cfg + "/"):
                            bias = ",".join(k for k in q if k.startswith(("bias-", "output-", "input-")))
                            for pin in strs(q.get("pins", b"")) + strs(q.get("groups", b"")):
                                m = re.fullmatch(r"gpio(\d+)", pin)
                                pins.append((short(ctl), int(m.group(1)) if m else pin, "mux",
                                             " ".join(strs(q.get("function", b""))) + f" [{state}]",
                                             bias, path, compat))
        specs = []
        if "interrupts-extended" in p:
            c, i = cells(p["interrupts-extended"]), 0
            while i < len(c) and c[i] in handles:
                ctl = handles[c[i]]
                n = (cells(by_path[ctl].get("#interrupt-cells", b"")) or [0])[0]
                specs.append((ctl, c[i + 1:i + 1 + n]))
                i += 1 + n
        elif "interrupts" in p:
            ctl = irq_parent(path)
            n = (cells(by_path.get(ctl, {}).get("#interrupt-cells", b"")) or [0])[0]
            c = cells(p["interrupts"])
            if n:
                specs = [(ctl, c[i:i + n]) for i in range(0, len(c) - n + 1, n)]
        for ctl, s in specs:
            if len(s) == 2:
                kind = "gpio-irq" if "gpio-controller" in by_path[ctl] else "irq"
                pins.append((short(ctl), s[0], kind, trig.get(s[1], str(s[1])), "", path, compat))
        bus = short(parent(path))
        kind = next((k for k in ("i2c", "spi", "serial", "i3c") if bus.startswith(k)), None)
        if kind and compat:
            addr = cells(p.get("reg", b""))
            extra = ""
            if "hid-descr-addr" in p:
                extra = f"hid-descr={cells(p['hid-descr-addr'])[0]:#x}"
            speed = cells(p.get("spi-max-frequency", b"") or by_path[parent(path)].get("clock-frequency", b""))
            buses.append((kind, bus, f"{addr[0]:#x}" if addr else "", speed[0] if speed else "", extra, path, compat))
    return pins, buses, firmware


# ------------------------------------------------------------------ output

def write_csv(path, header, rows):
    with open(path, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)


def find(folder, name):
    for p in folder.iterdir():
        if p.name.upper() == name.upper():
            return p
    return None


def read(folder, name):
    p = find(folder, name)
    return p.read_bytes() if p else b""


def acpi_tables(folder):
    tables = []
    for p in sorted(folder.rglob("*")):
        if not p.is_file() or "decoded" in p.relative_to(folder).parts:
            continue
        if p.suffix.lower() in (".aml", ".dat") or p.parent.name.lower() in ("acpi", "tables"):
            b = p.read_bytes()
            if len(b) >= 36 and u32(b, 4) == len(b):
                tables.append((p, b))
    return tables


def live_summary(folder, out, data, section):
    """Highlights from a Linux capture."""
    def text(name):
        return read(folder, name).decode("utf-8", "replace")

    if text("LIVE.TXT"):
        section("Live capture handoff", [text("LIVE.TXT").strip()])
    lines = []
    gpio = folder / "pins" / "gpio-lines.csv"
    if gpio.exists():
        rows = list(csv.DictReader(gpio.open()))
        used = [r for r in rows if r["state"] == "used"]
        data["gpio"] = rows
        lines.append(f"- {len(rows)} GPIO lines on {len({r['chip'] for r in rows})} controller(s), {len(used)} in use")
        lines += [f"  - {r['label']} line {r['line']}: {r['consumer'] or r['name']} ({r['direction']}, {r['polarity']})"
                  for r in used[:80]]
    for p in sorted((folder / "pins").glob("*/pins.txt")) if (folder / "pins").is_dir() else []:
        lines.append(f"- pin controller {p.parent.name}: {p.read_text(errors='replace').splitlines()[0]}")
    unbound = []
    for p in sorted(folder.glob("bus-*.txt")):
        rows = p.read_text(errors="replace").splitlines()
        free = [r for r in rows if " driver=- " in r and "modalias= " not in r]
        unbound += [f"{p.stem[4:]} {r}" for r in free]
        lines.append(f"- {p.stem[4:]} bus: {len(rows)} devices, {len(free)} without a driver")
    if unbound:
        (out / "unbound-devices.txt").write_text("\n".join(unbound) + "\n")
        lines.append("- devices without a driver are listed in `unbound-devices.txt`")
    for name, title in (("i2c-hid.txt", "I2C HID"), ("i2c-scan.txt", "I2C scan"), ("deferred-devices.txt", "deferred"),
                        ("firmware-notes.txt", "firmware")):
        lines += [f"- {title}: {l}" for l in text(name).splitlines() if l.strip()]
    missing = sorted(set(re.findall(r"Direct firmware load for (\S+) failed", text("dmesg.txt"))))
    if missing:
        data["missing_firmware"] = missing
        lines += [f"- kernel could not find firmware {m}" for m in missing]
    section("Live state", lines)


def decode(folder: Path, inventory: Path | None = None, dtb: Path | None = None):
    out = folder / "decoded"
    if out.exists():
        shutil.rmtree(out)
    out.mkdir()
    rec = records(read(folder, "CAPTURE.TXT").decode("ascii", "replace"))
    report = read(folder, "REPORT.TXT").decode("ascii", "replace")
    facts = dict(re.findall(r"^([a-z0-9_.]+): (.*)$", report, re.M))
    summary, data = [], {"report": facts}

    def section(title, lines):
        lines = list(lines)
        if lines:
            summary.extend([f"## {title}", "", *lines, ""])

    status = read(folder, "STATUS.TXT").decode("ascii", "replace").strip()
    summary += [f"# Hardware capture {folder.name}", ""]
    if status and status != "complete":
        summary += [f"**Capture stopped during the `{status}` stage.** Earlier results are intact.", ""]
    if find(folder, "TRUNC.TXT"):
        summary += ["**CAPTURE.TXT filled its buffer and is incomplete.**", ""]

    tables = acpi_tables(folder)
    if tables and inventory and inventory.exists():
        stage = out / "acpi"
        stage.mkdir()
        for i, (_, b) in enumerate(tables):
            (stage / f"{i:03}.aml").write_bytes(b)
        r = subprocess.run([str(inventory), str(stage)], capture_output=True, text=True)
        shutil.rmtree(stage)
        if r.returncode == 0:
            (out / "inventory.txt").write_text(r.stdout)
            for k, v in re.findall(r"^([a-z0-9_.]+): (.*)$", r.stdout, re.M):
                facts.setdefault(k, v)
    section("Machine", [f"- {k}: {v}" for k, v in facts.items() if v.strip()])

    # ACPI devices and wiring.
    devices = {}
    for p, b in sorted(tables, key=lambda t: t[1][:4] != b"DSDT"):
        if b[:4] in (b"DSDT", b"SSDT"):
            aml.scan(b, devices, p.name)
    pins, buses, firmware = [], [], []
    if devices:
        (out / "acpi-devices.json").write_text(json.dumps(list(devices.values()), indent=1))
        lines = []
        for d in devices.values():
            ident = aml.device_id(d)
            hid = " ".join(f"hid-descr={c:#x}" for c in d.get("hid_i2c_descriptor_candidates", []))
            head = f"{d['path']}  {ident}".rstrip()
            if "description" in d:
                head += f"  \"{d['description']}\""
            if "sta" in d:
                head += f"  sta={d['sta']:#x}"
            elif "_STA" in d.get("methods", []):
                head += "  sta=computed"
            lines.append(head + (f"  {hid}" if hid else ""))
            if d.get("depends_on"):
                lines.append("    needs " + " ".join(map(str, d["depends_on"])))
            for k, v in d.get("properties", {}).items():
                lines.append(f"    {k} = {v}")
            for r in d["resources"]:
                origin = r.get("origin", "")
                note = "" if origin in ("", "_CRS") else f"  [{origin}]"
                lines.append("    " + aml.describe(r) + note)
                k = r["kind"]
                if "pin" in r:
                    mode = r.get("trigger") or r.get("direction") or r.get("function", r.get("value", ""))
                    pins.append((r["controller"], r["pin"], k, mode, r.get("pull", ""), d["path"], ident, "acpi"))
                elif k in ("i2c", "spi", "uart", "csi2"):
                    addr = {"i2c": f"{r.get('address', 0):#x}", "spi": f"cs{r.get('select')}",
                            "csi2": f"port{r.get('port')}"}.get(k, "")
                    buses.append((k, r["controller"], addr, r.get("speed", r.get("baud", "")),
                                  hid if k == "i2c" else "", d["path"], ident, "acpi"))
        (out / "acpi-devices.txt").write_text("\n".join(lines) + "\n")
        section("ACPI", [f"{len(tables)} tables: " + " ".join(sorted({b[:4].decode('ascii', 'replace') for _, b in tables})),
                         f"{len(devices)} devices decoded into `acpi-devices.txt`."])
        if shutil.which("iasl"):
            for p, b in tables:
                if b[:4] in (b"DSDT", b"SSDT"):
                    subprocess.run(["iasl", "-p", str(out / p.stem), "-d", str(p)], capture_output=True)

    trees = [p for p in folder.glob("*") if p.is_file() and p.suffix.lower() == ".dtb"]
    trees = [p for p in trees if any(path != "/" and path != "/chosen" for path, _ in fdt_nodes(p.read_bytes()))]
    for tree in trees or ([dtb] if dtb else []):
        tp, tb, tf = dt_wiring(tree.read_bytes())
        pins += [(*r, "dt") for r in tp]
        buses += [(*r, "dt") for r in tb]
        firmware += tf
    pins.sort(key=lambda r: (r[7], r[0], (0, r[1], "") if isinstance(r[1], int) else (1, 0, r[1])))
    if pins:
        write_csv(out / "pins.csv", ["controller", "pin", "kind", "mode", "pull", "device", "id", "source"], pins)
    if buses:
        write_csv(out / "buses.csv", ["bus", "controller", "address", "speed", "extra", "device", "id", "source"], buses)
    if pins or buses:
        section("Pins and buses", [f"{len(pins)} pin assignments in `pins.csv`, {len(buses)} bus connections in `buses.csv`.",
                                   "ACPI pin numbers are as firmware reports them and can differ from SoC pin numbers.", "",
                                   *[f"- {b[0]} {b[1]} {b[2]} {b[4]} -> {b[5]} {b[6]}".replace("  ", " ") for b in buses]])

    # CPU.
    regs = {r["name"]: num(r["value"]) for r in rec.get("reg", [])}
    if regs:
        feats = cpu_features(regs)
        caches = [f"L{c['level']} {c['type']} {cache_size(num(c['ccsidr']), regs) // 1024} KiB" for c in rec.get("cache", [])]
        data["cpu"] = {"registers": {k: hex(v) for k, v in regs.items()}, "features": feats, "caches": caches}
        section("CPU", [", ".join(f"{k}={v}" for k, v in feats.items()), "", *[f"- {c}" for c in caches]])

    # Memory map.
    mm = read(folder, "MEMMAP.BIN")
    if mm and rec.get("memmap"):
        stride, rows, totals = num(rec["memmap"][0]["stride"]), [], {}
        for o in range(0, len(mm) - stride + 1, stride):
            t, base, pages, attr = u32(mm, o), u64(mm, o + 8), u64(mm, o + 24), u64(mm, o + 32)
            name = MEMORY_TYPES[t] if t < len(MEMORY_TYPES) else f"type-{t:#x}"
            rows.append((f"{base:#x}", f"{base + pages * 4096:#x}", pages * 4096, name, f"{attr:#x}"))
            totals[name] = totals.get(name, 0) + pages * 4096
        rows.sort(key=lambda r: int(r[0], 16))
        write_csv(out / "memory-map.csv", ["start", "end", "bytes", "type", "attributes"], rows)
        section("Memory map", [f"- {k}: {v / 2**20:.1f} MiB" for k, v in sorted(totals.items(), key=lambda i: -i[1])])

    sm = smbios(read(folder, "SMBIOS.BIN"))
    if sm:
        data["smbios"] = sm
        section("SMBIOS", ["- " + " ".join([s["structure"]] + [f"{k}={v}" for k, v in s.items() if k not in ("structure", "data")])
                           for s in sm if s["structure"] in ("bios", "system", "board", "processor", "memory", "battery", "firmware", "tpm")])

    # PCI.
    bars = {}
    for b in rec.get("bar", []):
        bars.setdefault((b["seg"], b["bus"], b["dev"], b["fn"]), []).append(
            {"index": num(b["index"]), "type": "io" if b["type"] == "1" else "mem", "base": b["base"], "size": b["size"]})
    pci = []
    for r in rec.get("pci", []):
        key = (r["seg"], r["bus"], r["dev"], r["fn"])
        addr = "%04x:%02x:%02x.%x" % tuple(map(num, key))
        cfg = bytes.fromhex(r["config"])
        if len(cfg) < 256:
            continue
        (out / "pci").mkdir(exist_ok=True)
        (out / "pci" / (addr.replace(":", "_") + ".bin")).write_bytes(cfg)
        pci.append({"address": addr, **pci_function(cfg), "bars": bars.get(key, [])})
    for p in sorted((folder / "pci").glob("*.config")) if (folder / "pci").is_dir() else []:
        cfg = p.read_bytes()
        if len(cfg) >= 64:
            pci.append({"address": p.stem.replace("_", ":"), **pci_function(cfg.ljust(256, b"\0")), "bars": []})
    if pci:
        data["pci"] = pci
        section("PCI", [f"- {p['address']} {p['vendor']}:{p['device']} class {p['class']} {p.get('link_now', '')} "
                        + " ".join(f"bar{b['index']}={b['base']}+{b['size']}" for b in p["bars"]) for p in pci])

    # Display.
    displays, seen = [], []
    blobs = [(r["kind"], bytes.fromhex(r["data"])) for r in rec.get("edid", [])]
    blobs += [(p.name, p.read_bytes()) for p in sorted(folder.rglob("*.edid")) if out not in p.parents]
    for kind, b in blobs:
        if b in seen:
            continue
        seen.append(b)
        info = edid(b)
        if info:
            (out / f"display{len(displays)}.edid").write_bytes(b)
            displays.append({"source": kind, **info})
    lines = []
    for d in displays:
        m = d.get("mode")
        lines.append(f"- {d['manufacturer']} {d['product']} {d.get('name', '')} "
                     + (f"{m['width']}x{m['height']}@{m['refresh']}Hz" if m else ""))
    for g in rec.get("gop", []):
        modes = [f"{m['width']}x{m['height']}" for m in rec.get("mode", []) if m["gop"] == g["index"]]
        lines.append(f"- GOP {g['index']} framebuffer {g['base']}+{g['size']}, modes: {' '.join(dict.fromkeys(modes))}")
    if displays or lines:
        data["display"] = {"edid": displays, "gop": rec.get("gop", []), "modes": rec.get("mode", [])}
    section("Display", lines)

    # USB and HID.
    usb, hid_dir = [], out / "hid"
    for i, r in enumerate(rec.get("usb", [])):
        d, itf = bytes.fromhex(r["device"]), bytes.fromhex(r["interface"])
        item = {"id": f"{u16(d, 8):04x}:{u16(d, 10):04x}", "product": unwide(r.get("product", "")),
                "interface": itf[2], "class": f"{itf[5]:02x}/{itf[6]:02x}/{itf[7]:02x}", "path": device_path(r.get("path"))}
        if "hid" in r:
            h = bytes.fromhex(r["hid"])
            hid_dir.mkdir(exist_ok=True)
            (hid_dir / f"usb{i}.bin").write_bytes(h)
            item["hid"] = hid_usage(h)
        usb.append(item)
    lines = [f"- {u['id']} {u['product']} if{u['interface']} class {u['class']} {u.get('hid', '')}" for u in usb]
    for p in sorted(folder.rglob("*.hid")):
        if out in p.parents:
            continue
        lines.append(f"- {p.stem}: {hid_usage(p.read_bytes())}")
    if usb:
        data["usb"] = usb
    section("USB and HID", lines)

    blocks = [{"bytes": num(b["block_size"]) * (num(b["last_block"]) + 1), "removable": b["removable"] == "1",
               "partition": b["partition"] == "1", "boot": b["boot"] == "1", "path": device_path(b.get("path"))}
              for b in rec.get("block", [])]
    if blocks:
        data["storage"] = blocks
        section("Storage", [f"- {'  ' if b['partition'] else ''}{b['bytes'] / 2**20:.0f} MiB {b['path']}"
                            + (" (boot)" if b["boot"] else "") for b in blocks])

    # Firmware environment.
    env = []
    for c in rec.get("config", []):
        env.append(f"- table {CONFIG_TABLES.get(c['guid'], c['guid'])} at {c['address']}")
    for e in rec.get("esrt", []):
        env.append(f"- firmware component {e['guid']} version {e['version']} (lowest {e['lowest']})")
    for t in rec.get("tpm", []):
        env.append("- TPM " + " ".join(f"{k}={v}" for k, v in t.items()))
    variables = [{**v, "name": unwide(v.get("name", ""))} for v in rec.get("var", [])]
    for v in variables:
        if "value" in v:
            env.append(f"- {v['name']} = {v['value']}")
    if variables:
        env.append(f"- {len(variables)} UEFI variables listed in `variables.csv`")
        write_csv(out / "variables.csv", ["guid", "name", "size", "attr", "value"],
                  [(v["guid"], v["name"], v["size"], v["attr"], v.get("value", "")) for v in variables])
    for key in ("config", "esrt", "tpm", "protocol", "acpi"):
        if key in rec:
            data[key] = rec[key]
    section("Firmware environment", env)

    # Copied firmware.
    copied = []
    for f in rec.get("file", []):
        if "saved" in f and find(folder, f["saved"]):
            b = read(folder, f["saved"])
            name = re.sub(r"[^A-Za-z0-9._-]", "_", f["path"].rsplit("/", 1)[-1]).lstrip(".") or "file"
            (out / "firmware").mkdir(exist_ok=True)
            target = out / "firmware" / f"{Path(f['saved']).stem.lower()}-{name}"
            target.write_bytes(b)
            copied.append({"path": f["path"], "file": target.name, "bytes": len(b), "kind": firmware_kind(b),
                           "sha256": hashlib.sha256(b).hexdigest()})
        elif "skipped" in f:
            copied.append({"path": f["path"], "skipped": f["skipped"], "bytes": num(f["size"])})
    for p in sorted(folder.rglob("*")):
        rel = p.relative_to(folder)
        if p.is_file() and rel.parts[0].lower() == "firmware":
            b = p.read_bytes()
            copied.append({"path": rel.as_posix(), "bytes": len(b), "kind": firmware_kind(b),
                           "sha256": hashlib.sha256(b).hexdigest()})
    if "file" in rec:
        data["volume_files"] = rec["file"]
    lines = [f"- {c['path']} ({c['bytes']} bytes, {c.get('kind') or 'skipped: ' + c['skipped']})" for c in copied]
    have = {c["path"].rsplit("/", 1)[-1].lower() for c in copied if "skipped" not in c}
    for fw in firmware:
        fw["captured"] = fw["file"].rsplit("/", 1)[-1].lower() in have
        lines.append(f"- needed by {fw['device']}: {fw['file']} ({'captured' if fw['captured'] else 'not in this capture'})")
    if copied or firmware:
        data["firmware"] = {"copied": copied, "needed": firmware}
    section("Firmware files", lines)

    live_summary(folder, out, data, section)
    section("Bootloader and USB-C", bringup.build(folder, out, rec, facts, tables, devices,
                                                  trees or ([dtb] if dtb else []), sys.modules[__name__]))
    try:
        section("SoC survey", soc.build(folder, out, facts, trees or ([dtb] if dtb else []), sys.modules[__name__]))
    except (ValueError, IndexError, KeyError, TypeError, struct.error) as e:
        # The survey is a convenience; the capture itself must still decode.
        section("SoC survey", [f"- could not build the survey: {type(e).__name__}: {e}"])

    (out / "capture.json").write_text(json.dumps(data, indent=1))
    (out / "SUMMARY.md").write_text("\n".join(summary) + "\n")
    return {"devices": len(devices), "pins": len(pins), "buses": len(buses), "pci": len(pci),
            "firmware": sum("skipped" not in c for c in copied), "status": status}
