"""Collects what a custom bootloader or USB-C link needs from one capture
into `bringup.json` and `BRINGUP.md`."""
from __future__ import annotations

import json
from pathlib import Path
import re
import struct

import aml

u16, u32, u64 = aml.u16, aml.u32, aml.u64

USB_WORDS = re.compile(r"usb|ucsi|ucm|urs|xhci|dwc|type.?c|usbc|glink|smmu|iommu|mux", re.I)
IORT_KINDS = {0: "its", 1: "device", 2: "pci-root", 3: "smmu-v1v2", 4: "smmu-v3", 5: "pmcgr", 6: "rmr"}
DEBUG_PORTS = {0x8000: "serial", 0x8001: "1394", 0x8002: "usb", 0x8003: "net"}
# Memory a payload can reuse once boot services have ended.
REUSABLE = {1, 2, 3, 4, 7}


def cstr(b, o):
    end = b.find(b"\0", o)
    return b[o:end if end >= 0 else len(b)].decode("ascii", "replace")


def iort(b):
    """IOMMU stream mappings from an IORT table."""
    if len(b) < 48:
        return []
    nodes, o = {}, u32(b, 40)
    for _ in range(min(u32(b, 36), 4096)):
        if o + 16 > len(b) or u16(b, o + 1) < 16 or o + u16(b, o + 1) > len(b):
            break
        n = b[o:o + u16(b, o + 1)]
        kind = n[0]
        node = {"kind": IORT_KINDS.get(kind, f"type-{kind}"), "raw": n}
        if kind == 1 and len(n) > 29:
            node["name"] = cstr(n, 29)
            node["coherent"] = bool(u32(n, 20) & 1)
        elif kind == 2 and len(n) >= 32:
            node["name"] = f"pci segment {u32(n, 28)}"
        elif kind in (3, 4) and len(n) >= 24:
            node["base"] = f"{u64(n, 16):#x}"
            node["name"] = f"{node['kind']}@{node['base']}"
        else:
            node["name"] = node["kind"]
        nodes[o] = node
        o += len(n)
    out = []
    for node in nodes.values():
        n = node.pop("raw")
        maps = []
        for i in range(min(u32(n, 8), 1024)):
            m = u32(n, 12) + 20 * i
            if m + 20 > len(n):
                break
            src, count, dst, ref, flags = struct.unpack_from("<5I", n, m)
            maps.append({"input": f"{src:#x}", "count": 1 if flags & 1 else count + 1, "output": f"{dst:#x}",
                         "to": nodes.get(ref, {}).get("name", f"node@{ref:#x}")})
        node["mappings"] = maps
        out.append(node)
    return out


def dbg2(b):
    if len(b) < 44:
        return []
    out, o = [], u32(b, 36)
    for _ in range(min(u32(b, 40), 64)):
        if o + 22 > len(b) or u16(b, o + 1) < 22:
            break
        d = b[o:o + u16(b, o + 1)]
        if len(d) < 22:
            break
        kind, sub, regs, sizes = u16(d, 12), u16(d, 14), u16(d, 18), u16(d, 20)
        item = {"kind": DEBUG_PORTS.get(kind, f"{kind:#x}"), "subtype": f"{sub:#x}",
                "device": cstr(d, u16(d, 6)) if u16(d, 4) else ""}
        if d[3] and regs + 12 <= len(d):
            item["base"] = f"{u64(d, regs + 4):#x}"
        if d[3] and sizes + 4 <= len(d):
            item["size"] = f"{u32(d, sizes):#x}"
        out.append(item)
        o += len(d)
    return out


def free_ranges(mm, stride):
    """Merged ranges that are free after ExitBootServices, largest first."""
    spans = sorted((u64(mm, o + 8), u64(mm, o + 8) + u64(mm, o + 24) * 4096)
                   for o in range(0, len(mm) - stride + 1, stride) if u32(mm, o) in REUSABLE)
    merged = []
    for s, e in spans:
        if merged and s <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], e)
        elif e > s:
            merged.append([s, e])
    return sorted(merged, key=lambda r: r[0] - r[1])


def tree_facts(b, dec):
    nodes = dec.fdt_nodes(b)
    by = dict(nodes)
    handles = {dec.cells(p["phandle"])[0]: path for path, p in nodes if len(p.get("phandle", b"")) == 4}

    def parent(path):
        return path.rsplit("/", 1)[0] or "/"

    def one(p, k, default=""):
        s = dec.strs(p.get(k, b""))
        return s[0] if s else default

    def enabled(path):
        while path not in ("", "/"):
            if one(by.get(path, {}), "status", "okay") not in ("okay", "ok"):
                return False
            path = parent(path)
        return True

    def width(path, k, d):
        return (dec.cells(by.get(path, {}).get(k, b"")) or [d])[0]

    def regs(path):
        a, s = width(parent(path), "#address-cells", 2), width(parent(path), "#size-cells", 1)
        c, out = dec.cells(by[path].get("reg", b"")), []
        join = lambda v: int.from_bytes(b"".join(x.to_bytes(4, "big") for x in v), "big")  # noqa: E731
        for i in range(0, len(c) - (a + s) + 1 if a + s else 0, max(a + s, 1)):
            out.append(f"{join(c[i:i + a]):#x}" + (f"+{join(c[i + a:i + a + s]):#x}" if s else ""))
        return out

    def refs(path, key, count_key):
        c, i, out = dec.cells(by[path].get(key, b"")), 0, []
        while i < len(c) and c[i] in handles:
            t = handles[c[i]]
            n = width(t, count_key, 0)
            out.append((t, c[i + 1:i + 1 + n]))
            i += 1 + n
        return out

    leaves = [t.rsplit("/", 1)[-1] for t in handles.values()]

    def short(t):
        leaf = t.rsplit("/", 1)[-1]
        return leaf if leaves.count(leaf) == 1 else "/".join(t.rsplit("/", 2)[-2:])

    def named(path, key, count_key, names):
        labels = dec.strs(by[path].get(names, b""))
        return [f"{labels[i] + '=' if i < len(labels) else ''}{short(t)}"
                + (":" + ",".join(hex(x) for x in a) if a else "")
                for i, (t, a) in enumerate(refs(path, key, count_key))]

    def owner(path):
        while path != "/" and "compatible" not in by.get(path, {}):
            path = parent(path)
        return path

    links = {}
    for path, p in nodes:
        for h in dec.cells(p.get("remote-endpoint", b""))[:1]:
            if h in handles:
                links.setdefault(owner(path), set()).add(owner(handles[h]))

    usb, reserved, memory = [], [], []
    for path, p in nodes:
        compat = dec.strs(p.get("compatible", b""))
        if parent(path) == "/reserved-memory":
            reserved.append({"name": path.rsplit("/", 1)[-1], "ranges": regs(path), "no_map": "no-map" in p})
            continue
        if one(p, "device_type") == "memory":
            memory += regs(path)
        text = " ".join(compat)
        if not re.search(r"dwc3|xhci|ehci|usb|typec|pmic-glink|ucsi|ps883|repeater", text) or not enabled(path):
            continue
        item = {"node": path, "compatible": compat, "reg": regs(path)}
        for k in ("dr_mode", "maximum-speed", "role-switch-default-mode", "power-role", "data-role", "try-power-role"):
            if k in p:
                item[k.replace("-", "_")] = one(p, k)
        if "usb-role-switch" in p:
            item["role_switch"] = True
        if "dma-coherent" in p:
            item["dma_coherent"] = True
        for k, ck, nk, name in (("iommus", "#iommu-cells", "", "iommu"), ("clocks", "#clock-cells", "clock-names", "clocks"),
                                ("resets", "#reset-cells", "reset-names", "resets"),
                                ("power-domains", "#power-domain-cells", "power-domain-names", "power_domains"),
                                ("phys", "#phy-cells", "phy-names", "phys"),
                                ("interconnects", "#interconnect-cells", "", "interconnects"),
                                ("interrupts-extended", "#interrupt-cells", "interrupt-names", "interrupts")):
            v = named(path, k, ck, nk)
            if v:
                item[name] = v
        if "interrupts" in p:
            c, labels = dec.cells(p["interrupts"]), dec.strs(p.get("interrupt-names", b""))
            n = len(c) // len(labels) if labels and len(c) % len(labels) == 0 else 3
            item["interrupts"] = [f"{labels[j] + '=' if j < len(labels) else ''}{' '.join(map(str, c[i:i + n]))}"
                                  for j, i in enumerate(range(0, len(c), n))]
        supplies = {k: handles[dec.cells(v)[0]] for k, v in p.items()
                    if k.endswith("-supply") and len(v) == 4 and dec.cells(v)[0] in handles}
        if supplies:
            item["supplies"] = supplies
        if path in links:
            item["connects_to"] = sorted(links[path])
        usb.append(item)
    psci = next(({"compatible": dec.strs(p["compatible"]), "method": one(p, "method")}
                 for _, p in nodes if any("psci" in c for c in dec.strs(p.get("compatible", b"")))), None)
    return {"model": one(by.get("/", {}), "model"), "stdout": one(by.get("/chosen", {}), "stdout-path"),
            "psci": psci, "memory": memory, "reserved": reserved, "usb": usb}


def grouped(text):
    """`NAME KEY=VALUE` lines into {name: {key: value}}."""
    out = {}
    for line in text.splitlines():
        name, _, rest = line.partition(" ")
        k, sep, v = rest.partition("=")
        if sep:
            out.setdefault(name, {})[k] = v.strip()
    return out


def build(folder: Path, out: Path, rec, facts, tables, devices, trees, dec):
    def text(rel):
        p = folder / rel
        return p.read_text(errors="replace") if p.is_file() else ""

    def path(r):
        return {**r, "path": dec.device_path(r.get("path"))}

    info, md = {}, []

    def section(title, lines):
        lines = [l for l in lines if l]
        if lines:
            md.extend([f"## {title}", "", *[f"  - {l[2:]}" if l.startswith("  ") else f"- {l}" for l in lines], ""])

    # Firmware handoff.
    env = path(rec["bootenv"][0]) if rec.get("bootenv") else {}
    variables = {v.get("name"): bytes.fromhex(v["value"]) for v in rec.get("var", []) if "value" in v}
    handoff = {k: facts[k].strip() for k in ("uefi.vendor", "cpu.el", "cpu.hcr_el2", "cpu.midr", "cpu.counter_hz", "acpi.cpus",
                                             "acpi.psci", "acpi.gic_version", "acpi.gicd", "acpi.gicr",
                                             "acpi.timer_irq", "acpi.vtimer_irq", "acpi.serial", "display") if k in facts}
    handoff.update(env)
    if "SecureBoot" in variables:
        handoff["secure_boot"] = bool(variables["SecureBoot"][:1] == b"\1")
    if "OsIndicationsSupported" in variables:
        handoff["setup_shortcut"] = bool(int.from_bytes(variables["OsIndicationsSupported"], "little") & 1)
    if "BootOrder" in variables:
        o = variables["BootOrder"]
        handoff["boot_order"] = [f"Boot{u16(o, i):04X}" for i in range(0, len(o) - 1, 2)]
    if handoff:
        info["handoff"] = handoff
        section("Handoff from firmware", [f"{k}: {' '.join(v) if isinstance(v, list) else v}" for k, v in handoff.items()])

    entries = [{**path(e), "desc": dec.unwide(e.get("desc", ""))} for e in rec.get("bootentry", [])]
    if entries:
        info["boot_entries"] = entries
        section("Boot entries", [f"{e['name']} {e['desc']} {e['path']}" for e in entries])

    mm = dec.read(folder, "MEMMAP.BIN")
    if mm and rec.get("memmap"):
        ranges = free_ranges(mm, dec.num(rec["memmap"][0]["stride"]))
        info["free_memory"] = [{"start": f"{s:#x}", "bytes": e - s} for s, e in ranges]
        section("Largest ranges free after ExitBootServices",
                [f"{s:#x}-{e:#x} ({(e - s) / 2**20:.0f} MiB)" for s, e in ranges[:8] if e - s >= 2**20])
    attr = dec.read(folder, "MEMATTR.BIN")
    if len(attr) >= 16 and u32(attr, 8) >= 40:
        rows = []
        for i in range(u32(attr, 4)):
            o = 16 + i * u32(attr, 8)
            if o + 40 > len(attr):
                break
            a = u64(attr, o + 32)
            rows.append((f"{u64(attr, o + 8):#x}", u64(attr, o + 24) * 4096,
                         " ".join(n for bit, n in ((0x2000, "read-protected"), (0x4000, "no-exec"), (0x20000, "read-only"))
                                  if a & bit)))
        dec.write_csv(out / "runtime-memory.csv", ["start", "bytes", "protection"], rows)

    # USB as firmware presents it.
    hosts = []
    for h in rec.get("usbhost", []):
        h = path(h)
        status = [int(s, 16) for s in h.get("status", "").split(",") if s]
        h["connected"] = [i for i, s in enumerate(status) if s & 1]
        h["boot"] = bool(h["path"]) and env.get("path", "").startswith(h["path"] + "/")
        hosts.append(h)
    fw_usb = {k: [path(r) for r in rec.get(k, [])] for k in ("usbfn", "usbconfig", "serial", "net")}
    if env:
        info["firmware_usb"] = {"hosts": hosts, **fw_usb}
        lines = [f"host {h['path'] or '?'}: {h.get('ports', '?')} ports, connected {h['connected'] or 'none'}"
                 + (" (boot drive)" if h["boot"] else "") for h in hosts]
        lines += [f"USB function protocol rev {f.get('revision')} at {f['path'] or '?'}" for f in fw_usb["usbfn"]]
        if not fw_usb["usbfn"]:
            lines.append("no USB function protocol, so firmware offers no device-mode link as booted")
        lines += [f"Qualcomm USB config handle at {f['path'] or '?'}" for f in fw_usb["usbconfig"]]
        lines += [f"serial port {s.get('baud', '?')} baud at {s['path'] or '?'}" for s in fw_usb["serial"]]
        lines += [f"network interface at {n['path'] or '?'}" for n in fw_usb["net"]]
        section("USB and serial in firmware", lines)

    images = [{**i, "driver": dec.unwide(i.get("driver", ""))} for i in rec.get("image", [])]
    if images:
        dec.write_csv(out / "firmware-drivers.csv", ["base", "size", "guid", "module", "driver"],
                      [(i["base"], i["size"], i.get("guid", ""), i.get("module", ""), i["driver"]) for i in images])
        related = [i for i in images if USB_WORDS.search(i.get("module", "") + i["driver"])]
        info["firmware_drivers"] = related
        section("Firmware drivers for USB and IOMMU",
                [f"{i.get('module') or i['driver']} {i.get('guid', '')} at {i['base']}" for i in related]
                + [f"all {len(images)} loaded images are in `firmware-drivers.csv`"])

    # ACPI.
    by_sig = {}
    for _, b in tables:
        by_sig.setdefault(b[:4], b)
    nodes = iort(by_sig.get(b"IORT", b""))
    if nodes:
        info["iommu"] = nodes
        section("IOMMU streams (IORT)", [
            f"{n['name']}" + (" coherent" if n.get("coherent") else "")
            + "".join(f" {m['input']}+{m['count']} -> {m['to']} {m['output']};" for m in n["mappings"]) for n in nodes])
    ports = dbg2(by_sig.get(b"DBG2", b""))
    if ports:
        info["debug_ports"] = ports
        section("Debug ports (DBG2)", [" ".join(f"{k}={v}" for k, v in p.items() if v) for p in ports])
    acpi = [d for d in devices.values()
            if re.search(r"\.(USB|URS|UCM|UCS|XHC|MUX|SMMU|MMU|GLNK|PMGK|UBF)\w*$", d["path"])
            or "PNP0CA0" in aml.device_id(d) or "PNP0D10" in aml.device_id(d)]
    if acpi:
        info["acpi_usb"] = [{"path": d["path"], "id": aml.device_id(d),
                             "resources": [aml.describe(r) for r in d["resources"]]} for d in acpi]
        section("USB devices in ACPI", [f"{d['path']} {d['id']} {'; '.join(d['resources'][:6])}" for d in info["acpi_usb"]])

    # Device tree.
    for t in trees[:1]:
        tf = tree_facts(t.read_bytes(), dec)
        info["device_tree"] = tf
        lines = [f"stdout: {tf['stdout']}" if tf["stdout"] else "",
                 f"PSCI: {tf['psci']['method']} ({' '.join(tf['psci']['compatible'])})" if tf["psci"] else ""]
        lines += [f"memory {m}" for m in tf["memory"]]
        lines += [f"reserved {r['name']} {' '.join(r['ranges']) or 'dynamic'}" + (" no-map" if r["no_map"] else "")
                  for r in tf["reserved"]]
        section("Device tree platform", lines)
        lines = []
        for u in tf["usb"]:
            head = " ".join([u["node"], u["compatible"][0], *u["reg"],
                             *[f"{k}={u[k]}" for k in ("dr_mode", "maximum_speed", "role_switch_default_mode",
                                                       "power_role", "data_role") if k in u],
                             *(["role-switch"] if u.get("role_switch") else []),
                             *(["dma-coherent"] if u.get("dma_coherent") else [])])
            lines.append(head)
            lines += [f"  {k}: {', '.join(u[k])}" for k in ("iommu", "interrupts", "phys", "clocks", "resets",
                                                            "power_domains", "connects_to") if k in u]
            if "supplies" in u:
                lines.append("  supplies: " + ", ".join(f"{k}={v}" for k, v in u["supplies"].items()))
        section("USB wiring in the device tree", lines)

    # Live state.
    live = {n: grouped(text(f"usb-link/{n}.txt")) for n in ("roles", "udc", "typec", "controllers", "power-supply", "topology")}
    lines = []
    drive = text("boot-drive.txt").strip().replace("/sys/devices", "", 1)
    if drive:
        info["boot_drive"] = drive
        lines.append(f"boot drive at {drive}")
    for name, c in live["controllers"].items():
        lines.append(f"{name} ({c.get('compatible', '').split(' ')[0]}) driver={c.get('driver', 'none')}"
                     + (f" iommu={c['iommu_group']}" if "iommu_group" in c else "")
                     + (" (boot drive)" if c.get("path") and drive.startswith(c["path"] + "/") else ""))
    lines += [f"role switch {n}: {r.get('role', '?')}" for n, r in live["roles"].items()]
    lines += [f"device controller {n}: {r.get('state', '?')}, up to {r.get('maximum_speed', '?')}" for n, r in live["udc"].items()]
    for n, r in live["typec"].items():
        keys = ("data_role", "power_role", "power_operation_mode", "orientation", "type", "accessory_mode", "id_header")
        lines.append(f"typec {n}: " + " ".join(f"{k}={r[k]}" for k in keys if k in r))
    lines += [f"supply {n}: online={r.get('online', '?')} {r.get('usb_type', '')} {r.get('voltage_now', '')}".rstrip()
              for n, r in live["power-supply"].items()]
    lines += [f"{n} connector={r['connector']}" for n, r in live["topology"].items() if "connector" in r]
    for d in sorted((folder / "usb-link").glob("dwc3-*")):
        mode, link = text(f"usb-link/{d.name}/mode.txt").strip(), text(f"usb-link/{d.name}/link_state.txt").strip()
        regs = dict(re.findall(r"^([\w()]+) = (0x[0-9a-fA-F]+)", text(f"usb-link/{d.name}/regdump.txt"), re.M))
        keep = " ".join(f"{k}={regs[k]}" for k in ("GCTL", "GSNPSID", "GHWPARAMS0", "GHWPARAMS1", "GHWPARAMS3",
                                                   "GUSB2PHYCFG(0)", "GUSB3PIPECTL(0)", "DCFG", "DSTS") if k in regs)
        lines.append(f"{d.name}: mode={mode or '?'} link={link or '?'} {keep}".rstrip())
        live.setdefault("dwc3", {})[d.name[5:]] = {"mode": mode, "link_state": link, "registers": regs}
    lines += [f"glue {l}" for l in text("usb-link/qscratch.txt").splitlines()]
    lines += [f"link port: {l}" for l in text("link-ports.txt").splitlines()]
    log = [l for l in text("link.log").splitlines() if l.strip()]
    if len(log) > 200:
        log = log[:100] + [f"... {len(log) - 200} more lines in link.log ..."] + log[-100:]
    if any(live.values()):
        info["live_usb"] = {k: v for k, v in live.items() if v}
    section("Live USB-C state", lines)
    section("USB link log", log)

    lines = [f"cmdline: {text('boot/cmdline.txt').strip()}"] if text("boot/cmdline.txt") else []
    lines += [f"efi {l}" for l in text("boot/efi.txt").splitlines()]
    lines += [f"iommu group {l.strip()}" for l in text("boot/iommu-groups.txt").splitlines() if " type=" in l]
    rp = grouped(text("boot/remoteproc.txt"))
    lines += [f"coprocessor {r.get('name', n)}: {r.get('state', '?')} {r.get('firmware', '')}".rstrip() for n, r in rp.items()]
    lines += [f"watchdog {r.get('identity', n)}: {r.get('state', '?')}" for n, r in grouped(text("boot/watchdog.txt")).items()]
    lines += [f"tty {l}" for l in text("boot/ttys.txt").splitlines()]
    lines += text("boot/windows-boot.txt").splitlines()
    if rp:
        info["coprocessors"] = rp
    section("Live boot state", lines)

    try:
        win = json.loads(text("usb-link/windows-usb.json").lstrip("\ufeff") or "[]")
    except ValueError:
        win = []
    win = [w for w in (win if isinstance(win, list) else [win]) if isinstance(w, dict)]
    if win:
        info["windows_usb"] = win
        section("USB in Windows", [f"{w.get('Name')} [{w.get('Id')}] {w.get('Status')} {w.get('BiosDeviceName', '')} "
                                   f"{w.get('Service', '')}".rstrip() for w in win])

    if not md:
        return []
    (out / "bringup.json").write_text(json.dumps(info, indent=1))
    (out / "BRINGUP.md").write_text("\n".join([f"# Bootloader and USB-C bring-up data from {folder.name}", "", *md]) + "\n")
    brief = []
    if "cpu.el" in handoff:
        brief.append(f"- entered at EL{handoff['cpu.el']}" + (f", PSCI over {handoff['acpi.psci']}" if "acpi.psci" in handoff else ""))
    if env:
        brief.append(f"- firmware: {env.get('usbhost', 0)} USB host(s), {env.get('usbfn', 0)} USB function(s), "
                     f"{env.get('serial', 0)} serial port(s)")
    if live["roles"] or live["udc"]:
        brief.append(f"- live: {len(live['roles'])} role switch(es), {len(live['udc'])} USB device controller(s)")
    return [*brief, "- details for a custom bootloader or USB-C link are in `BRINGUP.md`"]
