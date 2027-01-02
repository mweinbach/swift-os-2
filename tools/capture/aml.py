"""Static extraction of devices, pins, and wiring from ACPI AML.

This scans AML bytes without executing them. It finds Device, Scope, and
Method containers and the resource templates stored in buffers. Values that
firmware computes at run time are reported as candidates or left out.
"""
from __future__ import annotations

import re
import struct
import uuid

HID_I2C_DSM = uuid.UUID("3cdff6f7-4267-4555-ad05-b30a3d8938de").bytes_le
NAMESEG = re.compile(rb"[A-Z_][A-Z0-9_]{3}")
ID_STRING = re.compile(rb"\x0d([A-Z]{3,4}[0-9A-F]{4})\x00")


def u16(b, o):
    return struct.unpack_from("<H", b, o)[0]


def u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def u64(b, o):
    return struct.unpack_from("<Q", b, o)[0]


def pkg_length(b, o):
    if o >= len(b):
        return None
    lead = b[o]
    extra = lead >> 6
    if extra == 0:
        return lead & 0x3F, 1
    if lead & 0x30 or o + extra >= len(b):
        return None
    length = lead & 0x0F
    for i in range(extra):
        length |= b[o + 1 + i] << (4 + 8 * i)
    return length, extra + 1


def name_string(b, o):
    """Returns (absolute, parents, [segments], end) or None."""
    absolute, parents = False, 0
    if o < len(b) and b[o] == 0x5C:
        absolute, o = True, o + 1
    else:
        while o < len(b) and b[o] == 0x5E and parents < 16:
            parents, o = parents + 1, o + 1
    if o >= len(b):
        return None
    count = 1
    if b[o] == 0x2E:
        count, o = 2, o + 1
    elif b[o] == 0x2F:
        if o + 1 >= len(b) or b[o + 1] == 0:
            return None
        count, o = b[o + 1], o + 2
    elif b[o] == 0 and absolute:
        return True, 0, [], o + 1
    segs = []
    for _ in range(count):
        seg = b[o:o + 4]
        if not NAMESEG.fullmatch(seg):
            return None
        segs.append(seg.decode().rstrip("_") or "_")
        o += 4
    return absolute, parents, segs, o


def resolve(scope, name):
    absolute, parents, segs, _ = name
    if absolute:
        return tuple(segs)
    base = scope[:max(0, len(scope) - parents)]
    return base + tuple(segs)


def path_text(path):
    return "\\" + ".".join(path)


def integer(b, o):
    if o >= len(b):
        return None
    op = b[o]
    if op in (0, 1):
        return op, o + 1
    if op == 0xFF:
        return (1 << 64) - 1, o + 1
    width = {0x0A: 1, 0x0B: 2, 0x0C: 4, 0x0E: 8}.get(op)
    if width and o + 1 + width <= len(b):
        return int.from_bytes(b[o + 1:o + 1 + width], "little"), o + 1 + width
    return None


def string(b, o, limit=256):
    if o >= len(b) or b[o] != 0x0D:
        return None
    end = b.find(b"\x00", o + 1, o + 2 + limit)
    if end < 0:
        return None
    raw = b[o + 1:end]
    if any(c < 0x20 or c > 0x7E for c in raw):
        return None
    return raw.decode(), end + 1


def eisa(b, o):
    v = int.from_bytes(b[o:o + 4], "big")
    letters = "".join(chr(0x40 + ((v >> s) & 0x1F)) for s in (26, 21, 16))
    return f"{letters}{v & 0xFFFF:04X}"


def identifier(b, o):
    if o < len(b) and b[o] == 0x0C and o + 5 <= len(b):
        return eisa(b, o + 1), o + 5
    return string(b, o, 64)


def buffer_at(b, o):
    """Parses BufferOp PkgLength BufferSize ByteList."""
    if o >= len(b) or b[o] != 0x11:
        return None
    p = pkg_length(b, o + 1)
    if not p:
        return None
    end = o + 1 + p[0]
    if end > len(b):
        return None
    size = integer(b, o + 1 + p[1])
    if not size or size[1] > end:
        return None
    data = b[size[1]:end]
    if len(data) > size[0]:
        return None
    return data, end


def package_at(b, o):
    if o >= len(b) or b[o] not in (0x12, 0x13):
        return None
    p = pkg_length(b, o + 1)
    if not p or o + 1 + p[0] > len(b) or o + 1 + p[1] >= len(b):
        return None
    start = o + 1 + p[1]
    if b[o] == 0x13:
        count = integer(b, start)
        return (min(count[0], 4096), count[1], o + 1 + p[0]) if count else None
    return b[start], start + 1, o + 1 + p[0]


def follows_constant(b, o):
    """Whether byte o is the payload of an integer constant."""
    return any(o - back >= 36 and b[o - back] == op and NAMESEG.fullmatch(b[o - back - 4:o - back])
               for op, width in ((0x0A, 1), (0x0B, 2), (0x0C, 4), (0x0E, 8))
               for back in range(1, width + 1))


# ---------------------------------------------------------------- resources

def cstr(b, o, end):
    if o <= 0 or o >= end:
        return ""
    stop = b.find(b"\x00", o, end)
    raw = b[o:stop if stop >= 0 else end]
    if any(c < 0x20 or c > 0x7E for c in raw):
        raise ValueError("bad resource source")
    return raw.decode()


PULL = {0: "default", 1: "up", 2: "down", 3: "none"}
TRIGGER = {0: "level-high", 1: "edge-high", 2: "level-low", 3: "edge-low",
           4: "level-both", 5: "edge-both"}


def pins_between(d, start, stops):
    end = min([s for s in stops if s > start] + [len(d)])
    if start < 18 or end > len(d):
        raise ValueError("bad pin table")
    return [u16(d, i) for i in range(start, end - 1, 2)]


def large(d):
    tag, n = d[0], len(d) - 3
    if tag == 0x86:
        if n != 9:
            raise ValueError
        return [{"kind": "mmio", "base": u32(d, 4), "size": u32(d, 8)}]
    if tag == 0x85:
        if n != 17:
            raise ValueError
        return [{"kind": "mmio", "base": u32(d, 4), "size": u32(d, 16)}]
    if tag in (0x87, 0x88, 0x8A):
        width, fixed = {0x88: (2, 13), 0x87: (4, 23), 0x8A: (8, 43)}[tag]
        if n < fixed or d[3] > 2 and d[3] < 0xC0:
            raise ValueError
        f = [int.from_bytes(d[6 + i * width:6 + (i + 1) * width], "little") for i in range(5)]
        kind = {0: "window-mmio", 1: "window-io", 2: "window-bus"}.get(d[3], "window")
        return [{"kind": kind, "base": f[1], "size": f[4], "translation": f[3]}]
    if tag == 0x89:
        if n < 2 or n < 2 + 4 * d[4]:
            raise ValueError
        flags = d[3]
        mode = TRIGGER[((flags >> 1) & 1) | (((flags >> 2) & 1) << 1)]
        return [{"kind": "irq", "irq": u32(d, 5 + 4 * i), "trigger": mode,
                 "shared": bool(flags & 8), "wake": bool(flags & 16)} for i in range(d[4])]
    if tag == 0x8C:
        if n < 20 or d[3] != 1 or d[4] > 1:
            raise ValueError
        flags = u16(d, 7)
        pin_off, src_off, ven_off, ven_len = u16(d, 14), u16(d, 17), u16(d, 19), u16(d, 21)
        if pin_off < 23 or not pin_off < src_off < len(d):
            raise ValueError
        common = {"controller": cstr(d, src_off, len(d)),
                  "pull": PULL.get(d[9], f"0x{d[9]:02x}"),
                  "drive_ma": u16(d, 10) / 100, "debounce_ms": u16(d, 12) / 100}
        if ven_len and ven_off + ven_len <= len(d):
            common["vendor"] = d[ven_off:ven_off + ven_len].hex()
        if d[4] == 0:
            common.update(kind="gpio-irq", trigger=TRIGGER.get(flags & 7, f"0x{flags & 7:x}"),
                          shared=bool(flags & 8), wake=bool(flags & 16))
        else:
            common.update(kind="gpio", direction=["in-out", "in", "out", "preserve"][flags & 3],
                          shared=bool(flags & 8))
        return [dict(common, pin=p) for p in pins_between(d, pin_off, [src_off, ven_off])]
    if tag == 0x8D:  # PinFunction
        if n < 15 or d[3] != 1:
            raise ValueError
        pin_off, src_off, ven_off = u16(d, 9), u16(d, 12), u16(d, 14)
        if pin_off < 18 or not pin_off < src_off < len(d):
            raise ValueError
        return [{"kind": "pin-function", "pin": p, "function": u16(d, 7),
                 "pull": PULL.get(d[6], f"0x{d[6]:02x}"), "controller": cstr(d, src_off, len(d))}
                for p in pins_between(d, pin_off, [src_off, ven_off])]
    if tag == 0x8F:  # PinConfig
        if n < 19 or d[3] != 1:
            raise ValueError
        pin_off, src_off, ven_off = u16(d, 11), u16(d, 14), u16(d, 16)
        if pin_off < 22 or not pin_off < src_off < len(d):
            raise ValueError
        return [{"kind": "pin-config", "pin": p, "config": d[6], "value": u32(d, 7),
                 "controller": cstr(d, src_off, len(d))}
                for p in pins_between(d, pin_off, [src_off, ven_off])]
    if tag == 0x8E:
        if n < 9 or d[3] not in (1, 2) or d[5] == 0:
            raise ValueError
        bus, tflags, tlen = d[5], u16(d, 7), u16(d, 10)
        if 12 + tlen > len(d):
            raise ValueError
        src = cstr(d, 12 + tlen, len(d))
        if bus == 1 and tlen >= 6:
            return [{"kind": "i2c", "controller": src, "address": u16(d, 16), "speed": u32(d, 12),
                     "ten_bit": bool(tflags & 1)}]
        if bus == 2 and tlen >= 9:
            return [{"kind": "spi", "controller": src, "speed": u32(d, 12), "bits": d[16],
                     "phase": d[17], "polarity": d[18], "select": u16(d, 19)}]
        if bus == 3 and tlen >= 10:
            return [{"kind": "uart", "controller": src, "baud": u32(d, 12)}]
        if bus == 4 and tlen >= 2:
            return [{"kind": "csi2", "controller": src, "port": d[12] & 0x3F}]
        return [{"kind": f"serial-{bus}", "controller": src, "data": d[12:12 + tlen].hex()}]
    if tag == 0x82:
        if n != 12:
            raise ValueError
        return [{"kind": "register", "space": d[3], "base": u64(d, 7), "bits": d[4]}]
    fixed = {0x81: 41, 0x83: 0, 0x84: 0, 0x8B: 53, 0x90: 11, 0x91: 14, 0x92: 16}
    if tag in fixed and n >= fixed[tag]:
        return [{"kind": f"other-0x{tag:02x}", "data": d[3:].hex()}]
    raise ValueError


SMALL = {0x22: 2, 0x23: 3, 0x2A: 2, 0x30: 0, 0x31: 1, 0x38: 0, 0x47: 7, 0x4B: 3, 0x55: 5}


def template(data):
    """Decodes a complete resource template, or returns None."""
    if len(data) < 4 or data[-2] != 0x79:
        return None
    out, o, end = [], 0, len(data) - 2
    try:
        while o < end:
            tag = data[o]
            if tag & 0x80:
                if o + 3 > end:
                    return None
                stop = o + 3 + u16(data, o + 1)
                if stop > end:
                    return None
                out += large(data[o:stop])
            else:
                size = SMALL.get(tag, tag & 7 if tag >> 3 == 0x0E else None)
                if size is None or o + 1 + size > end:
                    return None
                stop = o + 1 + size
                if tag in (0x22, 0x23):
                    mask = u16(data, o + 1)
                    out += [{"kind": "irq", "irq": i} for i in range(16) if mask >> i & 1]
                elif tag == 0x47:
                    out.append({"kind": "io", "base": u16(data, o + 2), "size": data[o + 7]})
                elif tag == 0x4B:
                    out.append({"kind": "io", "base": u16(data, o + 1), "size": data[o + 3]})
                elif tag == 0x55:
                    out.append({"kind": "dma", "request": u16(data, o + 1), "channel": u16(data, o + 3)})
            o = stop
    except (ValueError, struct.error, IndexError):
        return None
    return out or None


# ------------------------------------------------------------------ scanner

CONTAINERS = {0x82: "device", 0x84: "power", 0x85: "thermal", 0x83: "processor"}


def find_buffers(b):
    found, o = [], 36
    while True:
        o = b.find(b"\x11", o)
        if o < 0:
            return found
        buf = buffer_at(b, o)
        if buf and len(buf[0]) >= 4:
            res = template(buf[0])
            if res:
                found.append((o, buf[1], res))
                o = buf[1]
                continue
        o += 1


def find_containers(b, buffers):
    """Candidate containers in offset order, rejecting inconsistent nesting."""
    spans = iter(buffers)
    span = next(spans, None)
    stack, result = [], []
    for m in re.finditer(rb"[\x5b\x10\x14]", b[36:]):
        o = m.start() + 36
        while span and span[1] <= o:
            span = next(spans, None)
        if span and span[0] <= o < span[1]:
            continue
        op = b[o]
        if op == 0x5B:
            kind = CONTAINERS.get(b[o + 1]) if o + 1 < len(b) else None
            if not kind:
                continue
            start = o + 2
        else:
            kind, start = ("scope" if op == 0x10 else "method"), o + 1
        p = pkg_length(b, start)
        if not p:
            continue
        end = start + p[0]
        name = name_string(b, start + p[1])
        if not name or end > len(b) or name[3] > end:
            continue
        if kind in ("method", "scope"):
            if not name[2] or name[3] >= end or follows_constant(b, o):
                continue
            if b[name[3]] == 0x08 and p[0] < 16:
                continue
        if kind == "scope" and b[name[3]] in (0x00, 0x0A, 0x0B, 0x0C, 0x0D, 0x11, 0x12):
            continue
        if kind == "device" and (len(name[2]) == 0 or p[0] < 6):
            continue
        while stack and stack[-1]["end"] <= o:
            stack.pop()
        if stack and end > stack[-1]["end"]:
            continue
        parent = stack[-1] if stack else None
        if parent and parent["kind"] == "method":
            continue  # Containers declared inside methods are transient.
        scope = parent["path"] if parent else ()
        node = {"kind": kind, "start": o, "body": name[3], "end": end, "path": resolve(scope, name)}
        stack.append(node)
        result.append(node)
    return result


def own_ranges(node, children):
    cursor = node["body"]
    for c in children:
        if c["start"] > cursor:
            yield cursor, c["start"]
        cursor = c["end"]
    if cursor < node["end"]:
        yield cursor, node["end"]


def package_items(b, o, scope):
    pkg = package_at(b, o)
    if not pkg:
        return None
    count, cur, end = pkg
    items = []
    while cur < end and len(items) < count:
        item = string(b, cur) or integer(b, cur)
        if item:
            items.append(item[0])
            cur = item[1]
            continue
        buf = buffer_at(b, cur)
        if buf:
            items.append(buf[0])
            cur = buf[1]
            continue
        inner = package_at(b, cur)
        if inner and inner[2] <= end:
            items.append(package_items(b, cur, scope))
            cur = inner[2]
            continue
        name = name_string(b, cur)
        if name and name[3] <= end:
            items.append(path_text(resolve(scope, name)))
            cur = name[3]
            continue
        break
    return items


def jsonable(v):
    if isinstance(v, bytes):
        return v.hex()
    if isinstance(v, list):
        return [jsonable(i) for i in v]
    return v


def hid_descriptor_candidates(body):
    """Integer constants returned after the HID-over-I2C _DSM UUID."""
    at = body.find(HID_I2C_DSM)
    if at < 0:
        return None
    values = []
    for m in re.finditer(rb"\xa4", body[at:]):
        item = integer(body, at + m.start() + 1)
        if item and 0 < item[0] <= 0xFFFF and item[0] not in values:
            values.append(item[0])
    return values


def scan(b, devices=None, source="DSDT"):
    devices = {} if devices is None else devices
    buffers = find_buffers(b)
    nodes = find_containers(b, buffers)

    children, stack = {id(n): [] for n in nodes}, []
    for n in nodes:
        while stack and stack[-1]["end"] <= n["start"]:
            stack.pop()
        if stack:
            children[id(stack[-1])].append(n)
        stack.append(n)

    def device(path, kind="device"):
        key = path_text(path)
        if key not in devices:
            devices[key] = {"path": key, "kind": kind, "table": source, "resources": []}
        elif kind != "scope":
            devices[key]["kind"] = kind
        return devices[key]

    named = {}
    for n in nodes:
        if n["kind"] == "method":
            continue
        for lo, hi in own_ranges(n, children[id(n)]):
            for m in re.finditer(rb"\x08([A-Z][A-Z0-9_]{3})\x0d([A-Z]{3,4}[0-9A-F]{4})\x00", b[lo:hi]):
                named[n["path"] + (m.group(1).decode().rstrip("_"),)] = m.group(2).decode()

    for n in nodes:
        if n["kind"] == "method":
            method = n["path"][-1]
            if method not in ("_HID", "_CID", "_DSM", "_STA", "_CRS"):
                continue
            dev = device(n["path"][:-1], "scope")
            body = b[n["body"] + 1:n["end"]]
            dev.setdefault("methods", [])
            if method not in dev["methods"]:
                dev["methods"].append(method)
            if method in ("_HID", "_CID"):
                found = [m.group(1).decode() for m in ID_STRING.finditer(body)]
                for m in re.finditer(rb"\xa4", body):
                    ref = name_string(body, m.start() + 1)
                    if ref and resolve(n["path"][:-1], ref) in named:
                        found.append(named[resolve(n["path"][:-1], ref)])
                key = method[1:].lower() + "_candidates"
                if found:
                    dev[key] = sorted(set(found))
            elif method == "_DSM":
                cands = hid_descriptor_candidates(body)
                if cands is not None:
                    dev["hid_i2c_descriptor_candidates"] = cands
            elif method == "_STA" and body[:1] == b"\xa4":
                item = integer(body, 1)
                if item and item[1] == len(body):
                    dev["sta"] = item[0]
            continue

        for lo, hi in own_ranges(n, children[id(n)]):
            if n["kind"] != "scope":
                device(n["path"], n["kind"])
            for m in re.finditer(rb"\x08(_HID|_CID|_UID|_ADR|_STA|_DEP|_DSD|_STR|_SUB)", b[lo:hi]):
                key, o = m.group(1)[1:].decode().lower(), lo + m.end()
                dev = device(n["path"], n["kind"])
                if key in ("hid", "sub"):
                    item = identifier(b, o)
                    if item:
                        dev[key] = item[0]
                elif key == "cid":
                    item = identifier(b, o)
                    if item:
                        dev["cid"] = [item[0]]
                    else:
                        pkg = package_at(b, o)
                        cids = []
                        if pkg:
                            cur = pkg[1]
                            while cur < pkg[2]:
                                item = identifier(b, cur)
                                if not item:
                                    break
                                cids.append(item[0])
                                cur = item[1]
                        dev["cid"] = cids
                elif key in ("uid", "adr", "sta"):
                    item = integer(b, o) or string(b, o)
                    if item:
                        dev[key] = item[0]
                elif key == "str":
                    buf = buffer_at(b, o)
                    if buf:
                        dev["description"] = buf[0].decode("utf-16-le", "replace").rstrip("\x00")
                elif key == "dep":
                    items = package_items(b, o, n["path"])
                    if items:
                        dev["depends_on"] = jsonable(items)
                elif key == "dsd":
                    items = package_items(b, o, n["path"]) or []
                    for i in range(0, len(items) - 1, 2):
                        if isinstance(items[i], bytes) and len(items[i]) == 16 and isinstance(items[i + 1], list):
                            props = dev.setdefault("properties", {})
                            for pair in items[i + 1]:
                                if isinstance(pair, list) and len(pair) == 2 and isinstance(pair[0], str):
                                    props[pair[0]] = jsonable(pair[1])

    # Attribute each template to its innermost container.
    index, stack = 0, []
    for start, _, res in buffers:
        while index < len(nodes) and nodes[index]["start"] < start:
            while stack and stack[-1]["end"] <= nodes[index]["start"]:
                stack.pop()
            stack.append(nodes[index])
            index += 1
        while stack and stack[-1]["end"] <= start:
            stack.pop()
        origin = ""
        if stack and stack[-1]["kind"] == "method":
            origin, path = stack[-1]["path"][-1], stack[-1]["path"][:-1]
        else:
            path = stack[-1]["path"] if stack else ()
            if start >= 5 and b[start - 5] == 0x08 and NAMESEG.fullmatch(b[start - 4:start]):
                origin = b[start - 4:start].decode()
            elif start >= 1 and b[start - 1] == 0x02:
                origin = "Connection"
        dev = device(path, "scope")
        for r in res:
            entry = dict(r, origin=origin) if origin else dict(r)
            if entry not in dev["resources"]:
                dev["resources"].append(entry)
    return devices


def describe(r):
    k = r["kind"]
    if k in ("mmio", "io"):
        return f"{k} 0x{r['base']:x}+0x{r['size']:x}"
    if k.startswith("window"):
        extra = f" +0x{r['translation']:x}" if r["translation"] else ""
        return f"{k} 0x{r['base']:x}+0x{r['size']:x}{extra}"
    if k == "irq":
        return f"irq {r['irq']} {r.get('trigger', '')}".rstrip() + (" wake" if r.get("wake") else "")
    if k in ("gpio", "gpio-irq"):
        mode = r.get("trigger") or r.get("direction")
        return (f"{k} {r['controller']} pin {r['pin']} (0x{r['pin']:x}) {mode} pull={r['pull']}"
                + (" wake" if r.get("wake") else ""))
    if k == "pin-function":
        return f"pin-function {r['controller']} pin {r['pin']} function={r['function']} pull={r['pull']}"
    if k == "pin-config":
        return f"pin-config {r['controller']} pin {r['pin']} config=0x{r['config']:x} value={r['value']}"
    if k == "i2c":
        return f"i2c {r['controller']} 0x{r['address']:02x} {r['speed']} Hz"
    if k == "spi":
        return f"spi {r['controller']} cs={r['select']} {r['speed']} Hz mode={r['polarity'] << 1 | r['phase']}"
    if k == "uart":
        return f"uart {r['controller']} {r['baud']} baud"
    return k + " " + " ".join(f"{a}={v}" for a, v in r.items() if a not in ("kind", "origin"))


def device_id(dev):
    ids = [dev["hid"]] if "hid" in dev else [c + "?" for c in dev.get("hid_candidates", [])]
    ids += dev.get("cid", [])
    if not ids and "adr" in dev:
        ids = [f"adr=0x{dev['adr']:x}" if isinstance(dev["adr"], int) else str(dev["adr"])]
    return " ".join(ids)
