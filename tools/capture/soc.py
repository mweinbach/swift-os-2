"""Turns one capture into a survey of the whole SoC for kernel planning:
`SOC.md`, `soc.json`, and tables of devices, interrupts, and dependencies."""
from __future__ import annotations

from collections import Counter, defaultdict
import json
from pathlib import Path
import re
import struct

import aml
from bringup import grouped

u16, u32, u64 = aml.u16, aml.u32, aml.u64

# Subsystems in the order a kernel usually brings them up. The first match
# on "node compatible" wins.
SUBSYSTEMS = [
    ("debug", r"coresight|ctcu|etm|stm@"),
    ("core", r"gic|timer|psci|simple-framebuffer|watchdog|wdt|pmuv3|-pmu$|,aic"),
    ("firmware", r"qcom,scm|cmd-db|qcom,smem|tcsr-mutex|hwlock|imem|mmio-sram|scmi|qfprom|efuse|ocotp|rmtfs|rpmh-stats|pil-reloc|tee|optee"),
    ("power", r"rpmh|rsc@|bcm-voter|aoss|regulator|fixed-clock|fixed-factor-clock|pmgr|power-controller|power-domain|reset-controller|clock-controller|-gcc|tcsr|cpufreq|cpucp"),
    ("interconnect", r"interconnect|bwmon|llcc|system-cache|-qos"),
    ("pins", r"pinctrl|tlmm|pdc|gpio|arbiter|spmi|pmic@|pwrkey|pon@|rtc|temp-alarm|nvram"),
    ("iommu", r"iommu|smmu|mmu-500|-tbu|dart|smi-"),
    ("mailbox", r"mailbox|ipcc|smp2p|mbox"),
    ("serial-bus", r"geniqup|geni-|dma|i2c|spi@|uart|serial@|pl011|pl022"),
    ("input", r"hid-over-i2c|keyboard|touchpad|touchscreen|gpio-keys|leds|backlight|-ec\b"),
    ("storage", r"pcie|pci@|ufs|sdhci|mmc|nvme"),
    ("coprocessor", r"remoteproc|smp2p|fastrpc|pmic-glink|usb-c-connector"),
    ("usb", r"usb|dwc3|xhci|repeater|ps883|typec"),
    ("thermal", r"thermal|tsens|adc|tmu"),
    ("display", r"display|disp|mdss|dpu|panel|dsi|edp|dp-phy|hdmi|dp-connector"),
    ("gpu", r"gpu|gmu|adreno"),
    ("wireless", r"wifi|bluetooth|wcn|-bt\b|wwan"),
    ("network", r"ethernet|dwmac|mdio|gmac"),
    ("audio", r"sound|codec|lpass|gpr|q6|speaker|dai"),
    ("media", r"video|venus|iris|camss|camera|vpu|csi"),
    ("security", r"rng|crypto|qce|tpm"),
]
ORDER = [s for s, _ in SUBSYSTEMS[1:]] + ["other", "debug"]
# Checked before the list above, for nodes whose parents mislead.
FIRST = [("debug", r"coresight|ctcu"), ("interconnect", r"interconnect|bwmon"), ("thermal", r"temp-alarm"), ("input", r"hid-over-i2c|gpio-keys|gpio-leds|backlight"),
         ("wireless", r"wifi@|bluetooth|wcn7|-bt\b"), ("audio", r"soundwire|codec@|lpass|qcom,gpr|qcom,q6|sndcard"),
         ("coprocessor", r"fastrpc|pmic-glink|usb-c-connector"), ("usb", r"eusb2|usb3|usb2|repeater"),
         ("storage", r"pcie-phy"), ("display", r"dp-phy|panel"),
         ("power", r"rpmh|cpucp-mbox|clock-controller")]

REFS = [("clocks", "#clock-cells", "clock-names"), ("resets", "#reset-cells", "reset-names"),
        ("power-domains", "#power-domain-cells", "power-domain-names"), ("interconnects", "#interconnect-cells", ""),
        ("iommus", "#iommu-cells", ""), ("phys", "#phy-cells", "phy-names"), ("dmas", "#dma-cells", "dma-names"),
        ("mboxes", "#mbox-cells", "mbox-names"), ("qcom,smem-states", "#qcom,smem-state-cells", "qcom,smem-state-names"),
        ("thermal-sensors", "#thermal-sensor-cells", ""), ("pwms", "#pwm-cells", "pwm-names"),
        ("hwlocks", "#hwlock-cells", ""), ("sound-dai", "#sound-dai-cells", ""), ("nvmem-cells", "#nvmem-cell-cells", "nvmem-cell-names")]
PLAIN_REFS = ("memory-region", "shmem", "qcom,bcm-voters", "wakeup-parent", "required-opps", "qcom,gmu",
              "msi-parent", "backlight", "operating-points-v2")
SKIP_NODES = re.compile(r"operating-points|idle-state|^simple-bus$|^pciclass,|shared-dma-pool|^cache$")
TRIGGER = {1: "rising", 2: "falling", 3: "both", 4: "high", 8: "low"}

QRTR = {1: "wds", 2: "dms", 3: "nas", 11: "uim", 14: "pbm", 15: "test", 16: "loc", 24: "pds", 43: "ssctl",
        49: "ipa", 51: "core-sight", 64: "servreg-locator", 66: "servreg-notifier", 69: "wlfw", 400: "sensors",
        4096: "tftp"}
SCMI = {0x10: "base", 0x11: "power", 0x12: "system", 0x13: "performance", 0x14: "clock", 0x15: "sensor",
        0x16: "reset", 0x17: "voltage", 0x18: "powercap", 0x19: "pinctrl"}
PERF = {0: "version", 1: "attributes", 2: "message-attributes", 3: "domain-attributes", 4: "describe-levels",
        5: "limits-set", 6: "limits-get", 7: "level-set", 8: "level-get", 9: "notify-limits", 10: "notify-level",
        11: "describe-fastchannel", 12: "domain-name-get"}
# Qualcomm secure monitor services.
SCM = {1: "boot", 2: "pil", 5: "io", 6: "info", 0x0c: "mp"}

NOTABLE = re.compile(r"^(psci:|GIC|ITS|arch_timer|arch-timer|CPU: All|CPU features: detected|SVE: max|SME: max|"
                     r"hw-breakpoint|ASID|hw perfevents|kvm .*(IPA|VHE|nVHE|mode)|arm-smmu|arm-scmi .*(Protocol|transport|Quirk)|"
                     r"qcom_scm|qcom_qseecom|efivars|spmi_pmic_arb|CPUidle|efi: EFI|cma:|Reserved memory|software IO TLB: mapped|"
                     r"nvme nvme|remoteproc .*(up|attached|Booting)|qcom-pcie .*(Link|link)|.*[Ll]ink up|iommu: Default)")
TROUBLE = re.compile(r"errat|workaround|quirk|Firmware Bug|fail|error|timed out|timeout|cannot|can't|unable|denied|"
                     r"out of range|currently enabled|falling back|not available|Bringing \d+uV|^WARNING:", re.I)
NOISE = re.compile(r"CPU features|not supported on this system|max-rx-timeout|quirks 0x|request_firmware failed|"
                   r"RAS: Correctable|EDAC|scmi_xfer_raw|dummy regulator")


def join(c):
    v = 0
    for x in c:
        v = v << 32 | x
    return v


def size(n):
    for unit, k in (("GiB", 30), ("MiB", 20), ("KiB", 10)):
        if n >= 1 << k:
            return f"{n / (1 << k):.1f} {unit}".replace(".0 ", " ")
    return f"{n} B"


def mhz(hz):
    return f"{hz / 1e6:g}"


def leaf(path):
    return path.rsplit("/", 1)[-1]


def parent(path):
    return path.rsplit("/", 1)[0] or "/"


def kv(text):
    return {k: v.strip() for k, _, v in (l.partition("=") for l in text.splitlines()) if _}


def subsystem(path, compat):
    own = f"{leaf(path)} {compat}"
    for name, pat in FIRST:
        if re.search(pat, own):
            return name
    for text in (own, path):
        for name, pat in SUBSYSTEMS:
            if re.search(pat, text):
                return name
    return "other"


# ------------------------------------------------------------- device tree

class Tree:
    def __init__(self, blob, dec):
        self.dec = dec
        self.nodes = dec.fdt_nodes(blob)
        self.by = dict(self.nodes)
        self.handles = {self.cells(p, "phandle")[0]: p for p, q in self.nodes if len(q.get("phandle", b"")) == 4}
        self.kids = defaultdict(list)
        for p, _ in self.nodes:
            if p != "/":
                self.kids[parent(p)].append(p)

    def cells(self, p, k):
        return self.dec.cells(self.by.get(p, {}).get(k, b""))

    def one(self, p, k, default=None):
        c = self.cells(p, k)
        return c[0] if c else default

    def strs(self, p, k):
        return self.dec.strs(self.by.get(p, {}).get(k, b""))

    def s(self, p, k, default=""):
        return (self.strs(p, k) or [default])[0]

    def has(self, p, k):
        return k in self.by.get(p, {})

    def compat(self, p):
        return self.strs(p, "compatible")

    def enabled(self, p):
        while p not in ("", "/"):
            if self.s(p, "status", "okay") not in ("okay", "ok"):
                return False
            p = parent(p)
        return True

    def find(self, pattern):
        return [p for p, _ in self.nodes if any(re.search(pattern, c) for c in self.compat(p)) and self.enabled(p)]

    def widths(self, bus):
        return self.one(bus, "#address-cells", 2), self.one(bus, "#size-cells", 1)

    def translate(self, bus, addr):
        """Address on `bus` as the CPU sees it, or None when it is not memory."""
        while bus != "/":
            if self.s(bus, "device_type") == "pci" or not self.has(bus, "ranges"):
                return None
            a, s = self.widths(bus)
            pa, _ = self.widths(parent(bus))
            c, w = self.cells(bus, "ranges"), a + pa + s
            if c and w:
                for i in range(0, len(c) - w + 1, w):
                    child, up, n = join(c[i:i + a]), join(c[i + a:i + a + pa]), join(c[i + a + pa:i + w])
                    if child <= addr < child + n:
                        addr = up + addr - child
                        break
                else:
                    return None
            bus = parent(bus)
        return addr

    def regs(self, p):
        """[(address, size, mapped)]"""
        bus = parent(p)
        a, s = self.widths(bus)
        c, w, out = self.cells(p, "reg"), a + s, []
        for i in range(0, len(c) - w + 1 if w else 0, max(w, 1)):
            addr, n = join(c[i:i + a]), join(c[i + a:i + w])
            cpu = self.translate(bus, addr) if s else None
            out.append((addr if cpu is None else cpu, n, cpu is not None))
        return out

    def refs(self, p, key, count_key):
        c, i, out = self.cells(p, key), 0, []
        while i < len(c):
            t = self.handles.get(c[i])
            if t is None:
                i += 1
                continue
            n = self.one(t, count_key, 0)
            out.append((t, c[i + 1:i + 1 + n]))
            i += 1 + n
        return out

    def plain(self, p, key):
        return [self.handles[h] for h in self.cells(p, key) if h in self.handles]

    def owner(self, p):
        """Nearest node at or above `p` that is a device."""
        while p != "/" and (not self.has(p, "compatible") or SKIP_NODES.search(" ".join(self.compat(p)))):
            p = parent(p)
        return p

    def irq_parent(self, p):
        while True:
            if self.has(p, "interrupt-parent"):
                return (self.plain(p, "interrupt-parent") or [None])[0]
            if p == "/":
                return None
            p = parent(p)
            if self.has(p, "interrupt-controller"):
                return p

    def irqs(self, p):
        if self.has(p, "interrupts-extended"):
            specs = self.refs(p, "interrupts-extended", "#interrupt-cells")
        else:
            ctl, c = self.irq_parent(p), self.cells(p, "interrupts")
            n = self.one(ctl, "#interrupt-cells", 0) if ctl else 0
            specs = [(ctl, c[i:i + n]) for i in range(0, len(c) - n + 1, n)] if n else []
        names = self.strs(p, "interrupt-names")
        return [(names[i] if i < len(names) else "", *self.irq(ctl, s)) for i, (ctl, s) in enumerate(specs)]

    def irq(self, ctl, s):
        """(controller, line, gic INTID or None, trigger)"""
        compat = " ".join(self.compat(ctl))
        trig = TRIGGER.get(s[-1] & 0xf, str(s[-1])) if s else ""
        if re.search(r"gic", compat) and len(s) >= 3:
            base = {0: 32, 1: 16, 2: 4096, 3: 1056}.get(s[0])
            kind = {0: "spi", 1: "ppi", 2: "espi", 3: "eppi"}.get(s[0], str(s[0]))
            return "gic", f"{kind}{s[1]}", None if base is None else base + s[1], trig
        if "pdc" in compat and len(s) == 2:
            r = self.cells(ctl, "qcom,pdc-ranges")
            for i in range(0, len(r) - 2, 3):
                if r[i] <= s[0] < r[i] + r[i + 2] and r[i + 1] < 988:
                    return "pdc", str(s[0]), r[i + 1] + s[0] - r[i] + 32, trig
        return leaf(ctl), ".".join(map(str, s[:-1] or s)), None, trig


def irq_text(i):
    name, ctl, line, intid, trig = i
    where = f"{intid}" if ctl == "gic" else f"{ctl}:{line}" + (f"->{intid}" if intid else "")
    return f"{name + '=' if name else ''}{where}/{trig}"


def devices(t: Tree):
    out = {}
    for p, q in t.nodes:
        compat = t.compat(p)
        if p == "/" or not compat or SKIP_NODES.search(compat[0]) or t.s(p, "device_type") in ("cpu", "memory"):
            continue
        if p.startswith("/reserved-memory/") and not any("," in c for c in compat):
            continue
        out[p] = {"node": p, "compatible": compat, "enabled": t.enabled(p), "subsystem": subsystem(p, " ".join(compat)),
                  "regs": [], "irqs": [], "needs": {}, "deps": set(), "firmware": t.strs(p, "firmware-name"),
                  "coherent": "dma-coherent" in q}
        names = t.strs(p, "reg-names")
        for i, (a, n, mapped) in enumerate(t.regs(p)):
            out[p]["regs"].append({"name": names[i] if i < len(names) else "", "base": a, "size": n, "mapped": mapped})
    for p, q in t.nodes:
        own = t.owner(p)
        if own not in out or (p != own and not t.enabled(p)):
            continue
        d = out[own]
        d["irqs"] += t.irqs(p)
        for key, count_key, names in REFS:
            labels = t.strs(p, names) if names else []
            for i, (target, args) in enumerate(t.refs(p, key, count_key)):
                label = labels[i] + "=" if i < len(labels) else ""
                d["needs"].setdefault(key, []).append(f"{label}{leaf(target)}" + (":" + ",".join(map(str, args)) if args else ""))
                dep = t.owner(target)
                # A clock controller that takes a PHY's output as one of its
                # inputs still has to start before that PHY.
                if key == "clocks" and t.has(own, "#reset-cells") and t.has(dep, "#phy-cells"):
                    continue
                d["deps"].add(dep)
        for key in q:
            if key.endswith("-supply") or key in PLAIN_REFS or key in ("gpio", "gpios") or key.endswith(("-gpios", "-gpio")) \
                    or re.fullmatch(r"pinctrl-\d+", key):
                if "gpio" in key:
                    targets = [x for x, _ in t.refs(p, key, "#gpio-cells")]
                    kind = "gpio"
                else:
                    targets = t.plain(p, key)
                    kind = "supply" if key.endswith("-supply") else "pinctrl" if key.startswith("pinctrl") else key
                for target in targets:
                    if kind != "operating-points-v2":
                        label = t.s(target, "regulator-name") or leaf(target)
                        item = f"{key[:-7]}={label}" if kind == "supply" else label
                        if item not in d["needs"].setdefault(kind, []):
                            d["needs"][kind].append(item)
                    d["deps"].add(t.owner(target))
            elif key in ("iommu-map", "msi-map"):
                c = t.cells(p, key)
                for i in range(0, len(c) - 3, 4):
                    target = t.handles.get(c[i + 1])
                    if target:
                        d["needs"].setdefault(key, []).append(f"{c[i]:#x}+{c[i + 3]:#x}->{leaf(target)}:{c[i + 2]:#x}")
                        d["deps"].add(t.owner(target))
        ctls = [c for c, _ in t.refs(p, "interrupts-extended", "#interrupt-cells")]
        if "interrupts" in q:
            ctls.append(t.irq_parent(p))
        for ctl in ctls:
            if ctl:
                d["deps"].add(t.owner(ctl))
        if p != own:
            d["firmware"] += [f for f in t.strs(p, "firmware-name") if f not in d["firmware"]]
    for p, d in out.items():
        up = t.owner(parent(p))
        if up in out:
            d["deps"].add(up)
        if "qcom,pmic-glink" in d["compatible"]:
            # The tree leaves this link implicit.
            hosts = [x for x, o in out.items() if o["enabled"] and re.search(r"(soccp|adsp)-pas", o["compatible"][0])]
            d["deps"] |= set(sorted(hosts, key=lambda x: "soccp" not in out[x]["compatible"][0])[:1])
        d["deps"] = sorted(x for x in d["deps"] if x in out and x != p)
    return out


def bringup_order(devs):
    """Levels of devices whose dependencies all sit in earlier levels.
    Cycles are broken at the device of the earliest subsystem."""
    live = {p: d for p, d in devs.items() if d["enabled"]}
    rank = lambda p: (ORDER.index(live[p]["subsystem"]), p)  # noqa: E731
    left = {p: {x for x in d["deps"] if x in live} for p, d in live.items()}
    levels, broken = [], []
    while True:
        # Find every cycle before laying out levels.
        state = {}
        for start in sorted(left, key=rank):
            path, todo = [], [(start, iter(sorted(left[start], key=rank)))]
            if start in state:
                continue
            state[start] = 1
            path.append(start)
            while todo:
                p, it = todo[-1]
                x = next(it, None)
                if x is None:
                    state[p] = 2
                    todo.pop(); path.pop()
                elif state.get(x) == 1:
                    cut = min(path[path.index(x):], key=rank)
                    cycle = set(path[path.index(x):])
                    broken.append({"node": cut, "ignores": sorted(left[cut] & cycle)})
                    left[cut] -= cycle
                    break
                elif x not in state:
                    state[x] = 1
                    path.append(x)
                    todo.append((x, iter(sorted(left[x], key=rank))))
            else:
                continue
            break
        else:
            break
    while left:
        ready = sorted((p for p, deps in left.items() if not deps), key=rank)
        levels.append(ready)
        for p in ready:
            del left[p]
        for deps in left.values():
            deps.difference_update(ready)
    return levels, broken


def closure(devs, p):
    seen, todo = set(), [p]
    while todo:
        for x in devs[todo.pop()]["deps"]:
            if x not in seen and x != p and devs[x]["enabled"]:
                seen.add(x)
                todo.append(x)
    return seen


def reg_text(d):
    return " ".join((r["name"] + "=" if r["name"] else "") + f"{r['base']:#x}" + (f"+{r['size']:#x}" if r["size"] else "")
                    for r in d["regs"])


# ------------------------------------------------------------- live decoders

def nvme_controller(b):
    if len(b) < 4096:
        return {}
    text = lambda o, n: b[o:o + n].decode("ascii", "replace").strip()  # noqa: E731
    ver, oacs, oncs = u32(b, 80), u16(b, 256), u16(b, 520)
    states = []
    for i in range(min(b[263] + 1, 32)):
        o = 2048 + 32 * i
        mp = u16(b, o) * (0.1 if b[o + 3] & 1 else 10)
        states.append({"mw": mp, "idle": bool(b[o + 3] & 2), "entry_us": u32(b, o + 4), "exit_us": u32(b, o + 8)})
    return {"vendor": f"{u16(b, 0):04x}", "model": text(24, 40), "firmware": text(64, 8),
            "version": f"{ver >> 16}.{(ver >> 8) & 0xff}.{ver & 0xff}",
            "max_transfer_pages": 1 << b[77] if b[77] else 0, "namespaces": u32(b, 516),
            "sq_entry": 1 << (b[512] & 0xf), "cq_entry": 1 << (b[513] & 0xf),
            "hmb_preferred": u32(b, 272) * 4096, "hmb_minimum": u32(b, 276) * 4096,
            "capacity": int.from_bytes(b[280:296], "little"),
            "write_cache": bool(b[525] & 1), "autonomous_power": bool(b[265] & 1), "sgl": u32(b, 536) & 3,
            "admin": [n for bit, n in ((0, "security"), (1, "format"), (2, "firmware"), (3, "namespaces"), (4, "self-test"))
                      if oacs >> bit & 1],
            "commands": [n for bit, n in ((0, "compare"), (1, "write-uncorrectable"), (2, "deallocate"), (3, "write-zeroes"),
                                          (4, "save-features"), (5, "reservations"), (6, "timestamp"), (7, "verify"))
                         if oncs >> bit & 1],
            "power_states": states}


def nvme_namespace(b):
    if len(b) < 4096:
        return {}
    formats = [{"bytes": 1 << b[130 + 4 * i], "metadata": u16(b, 128 + 4 * i)} for i in range(min(b[25] + 1, 64))]
    cur = (b[26] & 0xf) | (b[26] >> 5 & 3) << 4
    block = formats[cur]["bytes"] if cur < len(formats) else 0
    return {"blocks": u64(b, 0), "block_bytes": block, "bytes": u64(b, 0) * block, "formats": formats}


def i2c_hid(raw):
    b = bytes.fromhex(raw)
    if len(b) < 30:
        return {}
    f = struct.unpack("<15H", b[:30])
    return {"report_bytes": f[2], "report_reg": f[3], "input_reg": f[4], "input_bytes": f[5], "output_reg": f[6],
            "output_bytes": f[7], "command_reg": f[8], "data_reg": f[9], "id": f"{f[10]:04x}:{f[11]:04x}"}


def cmd_db(text):
    out, kind = {}, ""
    for line in text.splitlines():
        if m := re.match(r"Slave (\w+)", line):
            kind = m.group(1)
        elif m := re.match(r"(0x[0-9a-f]+): (\S+)(?: \[([0-9a-f ]*)\])?", line):
            aux = bytes.fromhex(m.group(3) or "")
            item = {"address": int(m.group(1), 16), "kind": kind, "aux": aux.hex()}
            if kind == "ARC" and m.group(2).endswith(".lvl"):
                lv = [u16(aux, i) for i in range(0, len(aux) - 1, 2)]
                while len(lv) > 1 and lv[-1] == 0:
                    lv.pop()
                item["levels"] = lv
            elif kind == "BCM" and len(aux) >= 8:
                item.update(unit=u32(aux, 0), width=u16(aux, 4), vcd=aux[6])
            out[m.group(2)] = item
    return out


def rpmh_name(db, addr):
    best = max(((v["address"], k) for k, v in db.items() if v["address"] <= addr < v["address"] + 0x10), default=None)
    if not best:
        return f"{addr:#x}"
    off = addr - best[0]
    if db[best[1]]["kind"] == "VRM":
        return f"{best[1]}.{ {0: 'voltage', 4: 'enable', 8: 'mode'}.get(off, hex(off))}"
    return best[1] + (f"+{off:#x}" if off else "")


def clocks(text):
    """[(name, parent, enabled, rate, consumers)] from clk_summary."""
    out, stack = [], []
    for line in text.splitlines():
        m = re.match(r"^( *)(\S+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+\d+\s+-?\d+\s+\d+\s+(\S)\s*(.*)$", line)
        if m:
            depth = len(m.group(1))
            while stack and stack[-1][0] >= depth:
                stack.pop()
            row = {"name": m.group(2), "parent": stack[-1][1] if stack else "", "enabled": int(m.group(3)) > 0,
                   "rate": int(m.group(6)), "hardware": m.group(7), "consumers": []}
            stack.append((depth, row["name"]))
            out.append(row)
            rest = m.group(8).split()
        elif out and re.match(r"^ {20,}\S", line):
            row, rest = out[-1], line.split()
        else:
            continue
        if len(rest) == 2 and rest[0] != "deviceless":
            row["consumers"].append(f"{rest[0]}:{rest[1]}")
    return out


def domains(text):
    out, cur = {}, None
    for line in text.splitlines()[3:]:
        f = line.split()
        if not f:
            continue
        if not line.startswith(" "):
            cur = out[f[0]] = {"state": f[1] if len(f) > 1 else "", "children": [], "devices": []}
        elif cur is not None:
            if len(line) - len(line.lstrip()) > 20:
                cur["children"] += [x.strip(",") for x in f]
            else:
                cur["devices"].append(f[0])
    return out


def memblock(text):
    return [(int(a, 16), int(b, 16) + 1, fl) for a, b, fl in
            re.findall(r"(0x[0-9a-f]+)\.\.(0x[0-9a-f]+)\s+\S+\s+(\S+)", text)]


def words(hexdata):
    b = bytes.fromhex(hexdata)
    return list(struct.unpack(f"<{len(b) // 4}I", b[:len(b) // 4 * 4]))


def cstr(ws):
    return b"".join(struct.pack("<I", w) for w in ws).split(b"\0")[0].decode("ascii", "replace")


def trace(text, db):
    """Summarizes the boot trace of firmware and power requests."""
    events, rpmh, scm, perf, other = Counter(), {}, Counter(), {}, defaultdict(list)
    pending = {}
    for line in text.splitlines():
        m = re.search(r"\s(\d+\.\d+): (\w+): (.*)$", line)
        if not m:
            continue
        ev, body = m.group(2), m.group(3).strip()
        events[ev] += 1
        if ev == "rpmh_send_msg" and (r := re.search(r"\[(\w+)\].*addr: (0x[0-9a-f]+|\d+) data: (0x[0-9a-f]+|\d+)", body)):
            key = (rpmh_name(db, int(r.group(2), 0)), r.group(1))
            vals = rpmh.setdefault(key, [])
            v = int(r.group(3), 0)
            if not vals or vals[-1] != v:
                vals.append(v)
        elif ev == "scm_smc_request" and (r := re.search(r"smc_id:(0x[0-9a-f]+) svc_id:(0x[0-9a-f]+) cmd_id:(0x[0-9a-f]+)", body)):
            scm[(r.group(1), int(r.group(2), 16), int(r.group(3), 16))] += 1
        elif ev == "scmi_msg_dump" and (r := re.search(r"pt=13 t=(\S+) msg_id=(\w+) seq=(\w+) s=(-?\d+) pyld=([0-9a-fA-F]*)", body)):
            tag, msg, seq, status, data = r.group(1).lower(), int(r.group(2), 16), r.group(3), int(r.group(4)), words(r.group(5))
            if tag in ("cmnd", "cmd"):
                pending[seq] = data
            elif tag == "resp" and status == 0:
                perf_reply(perf, msg, pending.pop(seq, []), data)
        elif ev in ("aoss_send", "qcom_glink_cmd_open", "qcom_glink_cmd_version", "qrtr_ns_server_add",
                    "geni_i2c_bus_setup", "geni_spi_clk_cfg", "geni_serial_clk_cfg", "io_page_fault",
                    "smp2p_negotiate", "smp2p_update_bits", "pcie_ltssm_state_transition", "ucsi_register_port",
                    "regulator_set_voltage", "clk_set_rate", "clk_set_parent"):
            if body not in other[ev]:
                other[ev].append(body)
        elif ev in ("clk_enable", "regulator_enable", "attach_device_to_domain"):
            if body not in other[ev]:
                other[ev].append(body)
        elif ev == "spmi_write_begin" and (r := re.search(r"sid=(\d+) addr=(0x[0-9a-f]+)", body)):
            other["spmi"].append(f"sid {int(r.group(1)):#x} peripheral {int(r.group(2), 16) & 0xff00:#06x}")
    if "spmi" in other:
        other["spmi"] = [f"{k}: {n} writes" for k, n in sorted(Counter(other["spmi"]).items())]
    return {"events": dict(events.most_common()),
            "rpmh": [{"resource": k, "state": s, "values": v} for (k, s), v in sorted(rpmh.items())],
            "scm": [{"smc": i, "service": SCM.get(s, f"{s:#x}"), "command": f"{c:#x}", "count": n}
                    for (i, s, c), n in sorted(scm.items())],
            "scmi_performance": perf, "other": dict(other)}


def perf_reply(perf, msg, req, data):
    if msg == 0 and data:
        perf["version"] = f"{data[0] >> 16}.{data[0] & 0xffff}"
    elif msg == 1 and data:
        perf["domains_count"] = data[0] & 0xffff
        perf["power_unit"] = ["abstract", "mW", "uW", "?"][data[0] >> 16 & 3]
    elif req:
        d = perf.setdefault("domains", {}).setdefault(str(req[0]), {})
        if msg == 3 and len(data) >= 8:
            d.update(name=cstr(data[4:8]), attributes=f"{data[0]:#x}", rate_limit_us=data[1] & 0xfffff,
                     sustained_khz=data[2], sustained_level=data[3],
                     can=[n for bit, n in ((31, "set-limits"), (30, "set-level"), (29, "notify-limits"), (28, "notify-level"),
                                           (27, "fastchannel"), (25, "level-indexing")) if data[0] >> bit & 1])
        elif msg == 4 and data:
            n = data[0] & 0xfff
            width = (len(data) - 1) // n if n else 3
            if width >= 3:
                lv = d.setdefault("levels", [])
                for i in range(n):
                    e = data[1 + i * width:1 + (i + 1) * width]
                    item = {"level": e[0], "power": e[1], "latency_us": e[2] & 0xffff}
                    if width >= 5:
                        item.update(khz=e[3], index=e[4])
                    if item not in lv:
                        lv.append(item)
        elif msg == 6 and len(data) >= 2:
            d["limits"] = [data[1], data[0]]
        elif msg == 8 and data:
            d["current"] = data[0]
        elif msg == 11 and len(req) >= 2 and len(data) >= 5:
            ch = f"{data[2] | data[3] << 32:#x}+{data[4]:#x}"
            if data[0] & 1 and len(data) >= 7:
                ch += f" doorbell {data[5] | data[6] << 32:#x}"
            d.setdefault("fastchannels", {})[PERF.get(req[1], str(req[1]))] = ch
        elif msg == 12 and len(data) > 1:
            d["name"] = cstr(data[1:])


def scmi_perf(text):
    perf = {}
    for msg, args, data in re.findall(r"protocol=0x13 message=(0x\w+)(?: args=(\S+))? status=0x0 data=(\S*)", text):
        perf_reply(perf, int(msg, 16), [int(a, 0) for a in args.split(",") if a], [int(x, 16) for x in data.split(",") if x])
    return perf


def scmi_base(text):
    out = {}
    for inst, msg, status, data in re.findall(r"(\S+) protocol=0x10 message=(0x\w+)(?: args=\S+)? status=(0x\w+) data=(\S*)", text):
        if int(status, 16):
            continue
        w = [int(x, 16) for x in data.split(",") if x]
        d, msg = out.setdefault(inst, {}), int(msg, 16)
        if not w:
            continue
        if msg == 0:
            d["version"] = f"{w[0] >> 16}.{w[0] & 0xffff}"
        elif msg == 3:
            d["vendor"] = cstr(w)
        elif msg == 4:
            d["sub_vendor"] = cstr(w)
        elif msg == 5:
            d["implementation"] = f"{w[0]:#x}"
        elif msg == 6:
            ids = b"".join(struct.pack("<I", x) for x in w[1:])[:w[0]]
            d["protocols"] = [f"{i:#x} {SCMI.get(i, 'vendor')}" for i in ids]
    return out


def swiftos_drivers(root: Path):
    """Device tree compatibles that the SwiftOS kernel source names."""
    found = set()
    for f in (root / "Kernel").rglob("*.swift") if (root / "Kernel").is_dir() else ():
        found |= set(re.findall(r'"((?:[a-z0-9-]+,[a-z0-9][a-z0-9,._-]*)|simple-framebuffer|simple-bus)"',
                                f.read_text(errors="replace")))
    return found


# ------------------------------------------------------------------- report

def build(folder: Path, out: Path, facts, trees, dec):
    def text(rel):
        p = folder / rel
        return p.read_text(errors="replace") if p.is_file() else ""

    def soc(name):
        return text(f"soc/{name}.txt")

    if "kernel" not in facts and not (folder / "soc").is_dir():
        return []
    info, md = {}, []

    def section(title, lines):
        lines = [l for l in lines if l]
        if lines:
            md.extend([f"## {title}", "", *[f"  - {l[2:]}" if l.startswith("  ") else f"- {l}" for l in lines], ""])

    def table(title, header, rows, intro=""):
        if rows:
            md.extend([f"## {title}", "", *([intro, ""] if intro else []), "| " + " | ".join(header) + " |",
                       "|" + "---|" * len(header), *["| " + " | ".join(str(c).replace("|", "/") for c in r) + " |" for r in rows], ""])

    log = [re.sub(r"^\[\s*[\d.]+\] ", "", l) for l in text("dmesg.txt").splitlines()]
    notable = list(dict.fromkeys(re.sub(r"\s+", " ", l) for l in log if NOTABLE.match(l)))
    grep = lambda pat: [l for l in notable if re.search(pat, l)]  # noqa: E731

    t = Tree(trees[0].read_bytes(), dec) if trees else None
    devs = devices(t) if t else {}
    live = {p: d for p, d in devs.items() if d["enabled"]}
    known = swiftos_drivers(Path(__file__).resolve().parents[2])

    # What Linux bound.
    bound = {}
    for f in sorted(folder.glob("bus-*.txt")):
        for m in re.finditer(r"^(\S+) driver=(\S+) .* of=(\S+)$", f.read_text(errors="replace"), re.M):
            if m.group(2) != "-" or m.group(3) not in bound:
                bound[m.group(3)] = (m.group(1), "" if m.group(2) == "-" else m.group(2))
    runtime = dict(re.findall(r"^(\S+) runtime=(\S+)", soc("platform"), re.M))
    for p, d in devs.items():
        d["linux_name"], d["linux_driver"] = bound.get(p, ("", ""))
        d["runtime"] = runtime.get(d["linux_name"], "")
        d["swiftos"] = next((c for c in d["compatible"] if c in known), "")

    section("Machine", [f"{k}: {facts[k].strip()}" for k in ("dt.model", "dt.compatible", "soc.family", "soc.soc_id",
                                                             "soc.revision", "dmi.bios_version", "dmi.ec_firmware_release",
                                                             "kernel") if k in facts])

    # CPUs.
    lines = []
    cpus = grouped(text("cpus.txt"))
    topo = defaultdict(dict)
    for k, v in kv(soc("cpu-topology")).items():
        c, _, rest = k.partition("/")
        topo[c][rest] = v
    if t:
        dt_cpus = [p for p, _ in t.nodes if t.s(p, "device_type") == "cpu" and t.enabled(p)]
        info["cpus"] = []
        groups = defaultdict(list)
        for i, p in enumerate(dt_cpus):
            c = cpus.get(f"cpu{i}", {})
            mpidr = join(t.cells(p, "reg"))
            midr = f"{int(c['midr_el1'], 16):#x}" if "midr_el1" in c else ""
            info["cpus"].append({"index": i, "mpidr": f"{mpidr:#x}", "compatible": t.s(p, "compatible"), "midr": midr,
                                 "capacity": c.get("cpu_capacity", ""), "cluster": c.get("cluster_id", ""),
                                 "enable": t.s(p, "enable-method")})
            groups[(c.get("cluster_id", ""), t.s(p, "compatible"), midr, c.get("cpu_capacity", ""))].append((i, mpidr))
        for (cl, comp, midr, cap), members in groups.items():
            lines.append(f"cpu{members[0][0]}-{members[-1][0]}" + (f" cluster {cl}" if cl else "") + f": {comp}"
                         + (f" MIDR {midr}" if midr else "") + (f" capacity {cap}" if cap else "")
                         + f", MPIDR {' '.join(f'{m:#x}' for _, m in members)}")
        caches = {}
        for c, a in topo.items():
            for k, v in a.items():
                if m := re.fullmatch(r"(cache/index\d+)/level", k):
                    g = lambda f: a.get(f"{m.group(1)}/{f}", "")  # noqa: E731
                    caches.setdefault((v, g("type"), g("size")), set()).add(g("shared_cpu_list"))
        for (lv, ty, sz), s in sorted(caches.items()):
            shared = "private to each CPU" if all(x.isdigit() for x in s) else \
                "shared by " + ", ".join(sorted(s, key=lambda x: int(re.match(r"\d*", x).group() or 0)))
            lines.append(" ".join(f"L{lv} {ty.lower()} cache {sz} {shared}".split()))
        info["idle_states"] = []
        for p in t.find(r"idle-state"):
            st = {"name": leaf(p), "psci": f"{t.one(p, 'arm,psci-suspend-param', 0):#x}",
                  "entry_us": t.one(p, "entry-latency-us", 0), "exit_us": t.one(p, "exit-latency-us", 0),
                  "residency_us": t.one(p, "min-residency-us", 0)}
            info["idle_states"].append(st)
            lines.append(f"idle state {st['name']}: PSCI parameter {st['psci']}, entry {st['entry_us']} us, "
                         f"exit {st['exit_us']} us, residency {st['residency_us']} us")
    for name, f in sorted(grouped(soc("cpufreq")).items()):
        info.setdefault("cpufreq", {})[name] = f
        avail = [int(x) for x in f.get("scaling_available_frequencies", "").split() if x.isdigit()]
        boost = [int(x) for x in f.get("scaling_boost_frequencies", "").split() if x.isdigit()]
        lines.append(f"{name} (cpus {f.get('related_cpus', '?')}, {f.get('scaling_driver', '?')}): "
                     f"{int(f.get('cpuinfo_min_freq', 0)) // 1000}-{int(f.get('cpuinfo_max_freq', 0)) // 1000} MHz, "
                     f"{len(avail)} steps, switch latency {int(f.get('cpuinfo_transition_latency', 0) or 0) // 1000} us")
        if avail:
            lines.append("  MHz: " + " ".join(str(x // 1000) for x in avail) + (" boost " + " ".join(str(x // 1000) for x in boost) if boost else ""))
    cpu = kv(soc("cpu"))
    feats = re.search(r"^Features\s*: (.*)$", text("cpuinfo.txt"), re.M)
    if feats:
        info["cpu_features"] = feats.group(1).split()
        lines.append(f"instruction set: {feats.group(1)}")
    detected = [l.split("detected: ", 1)[1] for l in grep("CPU features: detected")]
    if detected:
        info["cpu_detected"] = detected
        lines.append("detected by Linux: " + "; ".join(detected))
    lines += grep(r"^(CPU: All|SVE|SME|hw-breakpoint|ASID|hw perfevents|kvm)")
    lines += [f"{k.split('/')[-1]}: {v}" for k, v in cpu.items() if k.startswith("vulnerabilities/") and v != "Not affected"]
    section("Processors", lines)

    # Memory.
    lines = []
    mb = memblock(soc("memblock"))
    if not mb:
        mb = [(int(a, 16), int(b, 16) + 1, "NONE") for a, b in re.findall(r"node\s+\d+: \[mem (0x\w+)-(0x\w+)\]", "\n".join(log))]
    if mb:
        usable = [(a, b) for a, b, fl in mb if "NOMAP" not in fl]
        info["memory"] = [{"start": f"{a:#x}", "end": f"{b:#x}", "flags": fl} for a, b, fl in mb]
        lines.append(f"{len(mb)} ranges from {mb[0][0]:#x} to {mb[-1][1]:#x}, {size(sum(b - a for a, b in usable))} mappable"
                     + (f", {len(mb) - len(usable)} ranges must stay unmapped" if len(usable) < len(mb) else ""))
        lines.append(f"{size(sum(min(b, 1 << 32) - a for a, b in usable if a < 1 << 32))} of it lies below 4 GiB")
        lines += [f"largest: {a:#x}-{b:#x} ({size(b - a)})" for a, b in sorted(usable, key=lambda r: r[0] - r[1])[:5]]
    if t:
        res = []
        for p in t.kids["/reserved-memory"]:
            for a, n, _ in t.regs(p) or [(0, join(t.cells(p, "size")), True)]:
                res.append({"name": leaf(p), "base": a, "size": n, "no_map": t.has(p, "no-map")})
        res.sort(key=lambda r: r["base"])
        info["reserved"] = res
        if res:
            lines.append(f"{len(res)} reserved regions in the device tree, {sum(r['no_map'] for r in res)} marked no-map "
                         f"({size(sum(r['size'] for r in res if r['no_map']))}); see `soc-memory.csv`")
            dec.write_csv(out / "soc-memory.csv", ["start", "end", "bytes", "kind", "name"],
                          sorted([(f"{a:#014x}", f"{b:#014x}", b - a, "ram" if fl == "NONE" else fl.lower(), "") for a, b, fl in mb]
                                 + [(f"{r['base']:#014x}" if r["base"] else "any", f"{r['base'] + r['size']:#014x}" if r["base"] else "", r["size"],
                                     "no-map" if r["no_map"] else "reserved", r["name"]) for r in res]))
    mem = kv(soc("memory"))
    if mem.get("dram_frequencies"):
        hz = [int(x) for x in mem["dram_frequencies"].split() if x.isdigit()]
        # Some kernels print this table in 32 bits.
        fixed = [h + ((1 << 32) if i and h < hz[i - 1] and h + (1 << 32) < 2 * hz[i - 1] else 0) for i, h in enumerate(hz)]
        info["dram_hz"] = fixed
        lines.append("DRAM steps in MHz: " + " ".join(f"{h / 1e6:.0f}" for h in fixed)
                     + (" (values that wrapped at 32 bits were restored)" if fixed != hz else ""))
    lines += grep(r"^(cma|Reserved memory|software IO TLB)")
    section("Memory", lines)

    # Interrupts and timers.
    lines = []
    for p, d in live.items():
        if re.search(r"gic|pdc|timer|watchdog|wdt", " ".join(d["compatible"])):
            lines.append(" ".join([d["compatible"][0], reg_text(d), *(irq_text(i) for i in d["irqs"])]).replace("  ", " ").strip())
    lines += [l for l in grep(r"^(GIC|ITS|arch)") if not re.search(r"GIC\S*: CPU\d+:", l)]
    redis = re.findall(r"CPU(\d+): found redistributor \S+ region \d+:(0x\w+)", "\n".join(notable))
    if len(redis) > 1:
        lines.append(f"{len(redis)} redistributors from {int(redis[0][1], 16):#x}, {int(redis[1][1], 16) - int(redis[0][1], 16):#x} apart")
    rows = [(p, *i) for p, d in live.items() for i in d["irqs"]]
    if rows:
        dec.write_csv(out / "soc-interrupts.csv", ["device", "name", "controller", "line", "intid", "trigger"],
                      sorted(rows, key=lambda r: (r[4] is None, r[4] or 0, r[2], r[0])))
        ids = [r[4] for r in rows if r[4] is not None]
        ext = [r for r in rows if (r[4] or 0) >= 4096]
        info["interrupts"] = {"count": len(rows), "extended": len(ext), "highest_spi": max([i for i in ids if i < 1020], default=0)}
        lines.append(f"{len(rows)} wired interrupts in `soc-interrupts.csv`; highest standard INTID {info['interrupts']['highest_spi']}")
        if ext:
            lines.append(f"{len(ext)} use extended INTIDs (4096 and up): " + ", ".join(sorted({leaf(r[0]) for r in ext})))
    irqs = grouped(soc("irqs"))
    if irqs:
        chips = Counter(re.sub(r"-0000.*|-000\w:.*", "", i.get("chip_name", "?")) for i in irqs.values())
        lines.append("interrupt controllers in use: " + ", ".join(f"{k} ({n})" for k, n in chips.most_common()))
    section("Interrupts and timers", lines)

    # Firmware interfaces.
    lines = []
    for p in t.find(r"psci") if t else []:
        lines.append(f"{t.s(p, 'compatible')} over {t.s(p, 'method')}")
    psci = [l.strip() for l in soc("psci").splitlines() if l.strip()]
    lines += ["; ".join(psci)] if psci else []
    lines += [l for l in grep(r"^(psci|CPUidle|efi:|qcom_scm|qcom_qseecom|efivars)") if "probing for" not in l]
    lines += [f"{k}: {v}" for k, v in kv(soc("power-states")).items() if v]
    ev = soc("efi-variables").splitlines()
    if ev:
        lines.append(f"{len(ev)} UEFI variables reachable at run time; names in `soc/efi-variables.txt`")
    si = kv(soc("socinfo"))
    if si:
        info["socinfo"] = si
        lines += [f"{k}: {si[k]}" for k in ("chip_id", "pmic_model_array", "num_clusters", "boot_cluster", "boot_core",
                                            "feature_code", "pcode") if si.get(k)]
        lines += [f"firmware {k[:-5]}: {v.split(':', 1)[-1]} {si.get(k[:-5] + '/variant', '')}".rstrip()
                  for k, v in sorted(si.items()) if k.endswith("/name")]
    db = cmd_db(text("boot/cmd-db.txt"))
    tr = trace(soc("trace"), db)
    for inst, s in scmi_base(soc("scmi")).items():
        info.setdefault("scmi", {})[inst] = s
        lines.append(f"{inst}: v{s.get('version', '?')} {s.get('vendor', '')} {s.get('sub_vendor', '')}, protocols: "
                     + ", ".join(s.get("protocols", [])))
    sc = grouped("\n".join(l for l in soc("scmi").splitlines() if " message=" not in l))
    lines += [f"{k}: " + " ".join(f"{a}={b}" for a, b in v.items()) for k, v in sc.items()
              if not v.get("name", "").startswith("__") and ("scmi" not in info or k.startswith("scmi"))]
    if not sc:
        lines += grep(r"^arm-scmi")
    perf = scmi_perf(soc("scmi")) or tr["scmi_performance"]
    if perf:
        info["scmi_performance"] = perf
        lines.append(f"SCMI performance {'v' + perf['version'] if 'version' in perf else '(version not reported)'}, {perf.get('domains_count', '?')} domains, "
                     f"power in {perf.get('power_unit', '?')}")
        rows = []
        for k, d in sorted(perf.get("domains", {}).items()):
            lv = d.get("levels", [])
            speed = lambda x: x.get("khz", x["level"]) // 1000  # noqa: E731
            lines.append(f"  domain {k} {d.get('name', '')}: {len(lv)} levels, sustained {d.get('sustained_khz', 0) // 1000} MHz "
                         f"at level {d.get('sustained_level', '?')}" + (f", now at {d['current']}" if "current" in d else "")
                         + f"; {' '.join(d.get('can', []))}")
            if lv:
                lines.append("  MHz: " + " ".join(str(speed(x)) for x in lv))
            if d.get("fastchannels"):
                lines.append("  fast channels: " + ", ".join(f"{n} {a}" for n, a in d["fastchannels"].items()))
            rows += [(k, d.get("name", ""), x.get("index", i), x["level"], x.get("khz", ""), x["power"], x["latency_us"])
                     for i, x in enumerate(lv)]
        if rows:
            dec.write_csv(out / "soc-cpu-levels.csv", ["domain", "name", "index", "level", "khz", "power", "latency_us"], rows)
    section("Firmware interfaces", lines)

    # Power.
    lines = []
    for p, d in live.items():
        if "rpmh-rsc" in " ".join(d["compatible"]):
            c = t.cells(p, "qcom,tcs-config")
            kinds = ["sleep", "wake", "active", "control"]
            lines.append(f"RPMh {reg_text(d)} drv {t.one(p, 'qcom,drv-id', '?')} tcs offset {t.one(p, 'qcom,tcs-offset', 0):#x}, "
                         + ", ".join(f"{c[i + 1]} {kinds[c[i]] if c[i] < 4 else c[i]}" for i in range(0, len(c) - 1, 2)))
    if db:
        info["cmd_db"] = db
        dec.write_csv(out / "soc-rpmh.csv", ["address", "name", "kind", "detail"],
                      [(f"{v['address']:#x}", k, v["kind"], " ".join(map(str, v["levels"])) if "levels" in v else
                        f"unit={v['unit']} width={v['width']} vcd={v['vcd']}" if "unit" in v else v["aux"])
                       for k, v in sorted(db.items(), key=lambda i: i[1]["address"])])
        lines.append("RPMh resources in `soc-rpmh.csv`: " + ", ".join(f"{n} {k}" for k, n in Counter(v["kind"] for v in db.values()).items()))
        lines += [f"  {k} @ {v['address']:#x}: levels {' '.join(map(str, v['levels']))}" for k, v in db.items()
                  if len(v.get("levels", [])) > 1]
    clk = clocks(text("power/clocks.txt"))
    if clk:
        dec.write_csv(out / "soc-clocks.csv", ["clock", "parent", "enabled", "hz", "hardware", "consumers"],
                      [(c["name"], c["parent"], int(c["enabled"]), c["rate"], c["hardware"], " ".join(c["consumers"])) for c in clk])
        fam = Counter(c["name"].split("_")[0] for c in clk)
        lines.append(f"{len(clk)} clocks in `soc-clocks.csv`, {sum(c['enabled'] for c in clk)} enabled by drivers: "
                     + ", ".join(f"{k} {n}" for k, n in fam.most_common(12)))
    dom = domains(text("power/domains.txt"))
    if dom:
        info["power_domains"] = dom
        on = [k for k, v in dom.items() if v["state"].startswith("on")]
        lines.append(f"{len(dom)} power domains, {len(on)} on: {' '.join(sorted(on))}")
    regs = grouped(text("regulators.txt"))
    if regs:
        lines.append(f"{len(regs)} regulators, {sum(r.get('state') == 'enabled' for r in regs.values())} enabled")
    opp = defaultdict(dict)
    for dev, o, k, v in re.findall(r"^(\S+) ([^/]+)/(rate_hz|level)=(\d+)$", soc("opp"), re.M):
        opp[dev].setdefault(o, {})[k] = int(v)
    for dev, o in sorted(opp.items()):
        hz = sorted(x["rate_hz"] for x in o.values() if x.get("rate_hz"))
        if hz:
            lines.append(f"operating points {dev}: {len(hz)} from {mhz(hz[0])} to {mhz(hz[-1])} MHz")
    for block in re.split(r"\n(?=\S)", soc("pwrseq").strip()):
        if block:
            lines.append(f"power sequencer {block.splitlines()[0].rstrip(':')} targets: " + ", ".join(re.findall(r"target: \[(.*?)\]", block)))
    for n, b in grouped(soc("battery")).items():
        if b.get("type") == "Battery":
            cap = f"{int(b['energy_full_design']) / 1e6:g} Wh" if "energy_full_design" in b else \
                f"{int(b.get('charge_full_design', 0) or 0) // 1000} mAh"
            lines.append(f"battery {n}: {b.get('technology', '')} {cap}, {b.get('status', '')}")
    ts = re.findall(r"(\S+) version=(\S+) max: (\d+) num:\s*(\d+)", soc("tsens"))
    if ts:
        lines.append(f"{len(ts)} temperature sensor blocks v{ts[0][1]} with {sum(int(x[3]) for x in ts)} sensors")
    th = grouped(soc("thermal") or text("thermal.txt"))
    zones = {k: v for k, v in th.items() if k.startswith("thermal_zone")}
    if zones:
        temps = [(int(v["temp"]), v.get("type", k)) for k, v in zones.items() if re.fullmatch(r"-?\d+", v.get("temp", ""))]
        trips = Counter(f"{v.get(k[:-4] + 'type', '?')} {int(x) // 1000}C" for v in zones.values() for k, x in v.items()
                        if k.endswith("_temp") and re.fullmatch(r"-?\d+", x))
        lines.append(f"{len(zones)} thermal zones" + (f", hottest {max(temps)[1]} at {max(temps)[0] / 1000:.0f}C" if temps else "")
                     + (f", {len(th) - len(zones)} cooling devices" if len(th) > len(zones) else ""))
        if trips:
            lines.append("  trip points: " + ", ".join(f"{k} (x{n})" for k, n in trips.most_common(8)))
    section("Power, clocks, and temperature", lines)

    # IOMMU.
    lines = []
    clients = defaultdict(list)
    for p, d in live.items():
        for target, args in t.refs(p, "iommus", "#iommu-cells"):
            clients[target].append(leaf(p) + (f"={args[0]:#x}" if args else "") + (f"/{args[1]:#x}" if len(args) > 1 and args[1] else ""))
        for m in d["needs"].get("iommu-map", []):
            clients[next((q for q in live if f"->{leaf(q)}:" in m), "")].append(f"{leaf(p)} {m.split('->')[0]} -> {m.rsplit(':', 1)[1]}")
    for p, d in live.items():
        if d["subsystem"] == "iommu":
            lines.append(f"{' '.join(d['compatible'])} {reg_text(d)}, {len(d['irqs'])} interrupts")
            if d["linux_name"]:
                facts_ = [l.split(": ", 1)[1].rstrip(":") for l in grep(re.escape(d["linux_name"])) if "probing" not in l]
                lines.append("  " + "; ".join(facts_) if facts_ else "")
            lines.append("  streams: " + ", ".join(clients[p]) if clients[p] else "")
    ident = re.findall(r"type=identity devices=(.*)", text("boot/iommu-groups.txt"))
    if ident:
        lines.append("left in pass-through by Linux: " + ", ".join(i.strip() for i in ident))
    section("IOMMU", lines)

    # PCIe and storage.
    lines = []
    pci = grouped(text("pci-devices.txt"))
    for k, v in grouped(soc("pci")).items():
        pci.setdefault(k, {}).update(v)
    for p, d in live.items():
        if t.s(p, "device_type") != "pci":
            continue
        lines.append(f"{leaf(p)} {d['compatible'][0]} domain {t.one(p, 'linux,pci-domain', '?')}, "
                     f"{t.one(p, 'num-lanes', '?')} lanes: {reg_text(d)}")
        if d["linux_name"]:
            seen = [l.split(": ", 1)[1] for l in log if f" {d['linux_name']}: " in l and re.search(r"link up|iATU|host bridge to bus|failed", l)]
            lines.append("  " + "; ".join(dict.fromkeys(seen)) if seen else "")
        c, (a, s), (pa, _) = t.cells(p, "ranges"), t.widths(p), t.widths(parent(p))
        win = []
        for i in range(0, len(c) - (a + pa + s) + 1, a + pa + s):
            kind = {1: "io", 2: "mem32", 3: "mem64"}.get(c[i] >> 24 & 3, "?")
            win.append(f"{kind} {join(c[i + a:i + a + pa]):#x}+{join(c[i + a + pa:i + a + pa + s]):#x}")
        lines.append("  windows: " + ", ".join(win) if win else "")
        lines += [f"  {k}: {' '.join(d['needs'][k])}" for k in ("msi-map", "iommu-map") if k in d["needs"]]
    for k, v in sorted(pci.items()):
        if v.get("class", "").startswith("0x0604"):
            continue
        lines.append(f"{k} {v.get('vendor', '')[2:]}:{v.get('device', '')[2:]} class {v.get('class', '')} "
                     f"{v.get('current_link_speed', '')} x{v.get('current_link_width', '?')} driver={v.get('driver', 'none')}"
                     + (f" {v['msi_count']} {v.get('msi_kind', 'msi')}" if "msi_count" in v else "")
                     + (f" dma {v['dma_mask_bits']}-bit" if "dma_mask_bits" in v else ""))
    for f in sorted((folder / "soc").glob("nvme*-controller.bin")):
        n = nvme_controller(f.read_bytes())
        if not n:
            continue
        name = f.name.split("-")[0]
        info.setdefault("nvme", {})[name] = n
        lines.append(f"{name} {n['model']} fw {n['firmware']}, NVMe {n['version']}, {n['namespaces']} namespace(s), "
                     f"max transfer {n['max_transfer_pages'] or 'unlimited'} pages")
        lines.append(f"  host memory buffer {size(n['hmb_preferred'])} preferred, {size(n['hmb_minimum'])} minimum; "
                     f"write cache {'yes' if n['write_cache'] else 'no'}; commands: {' '.join(n['commands'] + n['admin'])}")
        lines.append("  power states: " + ", ".join(f"{s['mw']:g} mW" + (f" idle (exit {s['exit_us']} us)" if s["idle"] else "")
                                                     for s in n["power_states"]))
        for g in sorted((folder / "soc").glob(f"{name}-ns*.bin")):
            ns = nvme_namespace(g.read_bytes())
            if ns:
                n.setdefault("namespace", {})[g.stem] = ns
                lines.append(f"  {g.stem}: {size(ns['bytes'])} in {ns['block_bytes']}-byte blocks; formats "
                             + ", ".join(str(x["bytes"]) for x in ns["formats"]))
    if "nvme" not in info:
        lines += grep(r"^nvme nvme")
    section("PCIe and storage", lines)

    # Input.
    lines = []
    buses = dict(re.findall(r"^i2c-(\d+) .*/([^/]+)/i2c-\d+$", soc("serial-buses"), re.M))
    for bus, addr, reg, raw in re.findall(r"/dev/i2c-(\d+) address=(0x\w+) register=(0x\w+) .*raw=(\w+)", text("i2c-hid.txt")):
        h = i2c_hid(raw)
        if not h:
            continue
        ctl = buses.get(bus, f"i2c-{bus}")
        node = next((p for p, d in live.items() if live.get(parent(p), {}).get("linux_name") == ctl
                     and d["regs"] and d["regs"][0]["base"] == int(addr, 16)), "")
        info.setdefault("i2c_hid", []).append({"bus": ctl, "address": addr, "descriptor": reg, "node": node, **h})
        lines.append(f"{leaf(node) or 'device'} {h['id']} on {ctl} at {addr}, descriptor {reg}"
                     + (f", interrupt {' '.join(irq_text(i) for i in live[node]['irqs'])}" if node else ""))
        lines.append(f"  report {h['report_reg']:#x} ({h['report_bytes']} B), input {h['input_reg']:#x} ({h['input_bytes']} B), "
                     f"output {h['output_reg']:#x} ({h['output_bytes']} B), command {h['command_reg']:#x}, data {h['data_reg']:#x}")
    lines += [f"{m}" for m in re.findall(r'^N: Name="(.*)"', text("input.txt"), re.M) if "hid-over-i2c" not in m]
    section("Input", lines)

    lines = [f"{k}: " + " ".join(f"{a}={b}" for a, b in v.items()) for k, v in grouped(text("display.txt")).items()]
    for p, d in live.items():
        if d["subsystem"] in ("display", "gpu"):
            lines.append(f"{leaf(p)} {' '.join(d['compatible'])} {reg_text(d)}".strip()
                         + ("" if d["linux_driver"] else " (no Linux driver bound)"))
    section("Display and GPU", lines)

    # Coprocessors.
    lines = []
    rp = grouped(text("boot/remoteproc.txt") or text("remoteproc.txt"))
    for n, r in rp.items():
        lines.append(f"{r.get('name', n)}: {r.get('state', '?')}, firmware {r.get('firmware', '?')}")
    for p, d in live.items():
        if leaf(p).startswith("remoteproc"):
            edge = next((k for k in t.kids[p] if "glink" in k or "smd" in k), "")
            lines.append(f"{d['compatible'][0]} {reg_text(d)}" + (f", remote pid {t.one(edge, 'qcom,remote-pid', '?')}" if edge else "")
                         + (f", memory {' '.join(d['needs']['memory-region'])}" if "memory-region" in d["needs"] else ""))
        elif "qcom,smp2p" in d["compatible"]:
            lines.append(f"{leaf(p)}: smem items {' '.join(map(str, t.cells(p, 'qcom,smem')))}, remote pid {t.one(p, 'qcom,remote-pid', '?')}")
    chan = re.findall(r"^\S*?edge\.([^.]+)\.", text("bus-rpmsg.txt"), re.M)
    if chan:
        lines.append("message channels: " + ", ".join(chan))
    for s, v, i, n, port in re.findall(r"service=(\d+) version=(\d+) instance=(\d+) node=(\d+) port=(\d+)", soc("qrtr")):
        info.setdefault("qrtr", []).append({"service": int(s), "name": QRTR.get(int(s), ""), "version": int(v),
                                            "instance": int(i), "node": int(n), "port": int(port)})
        lines.append(f"QRTR service {s} {QRTR.get(int(s), '')} v{v} instance {i} on node {n}".replace("  ", " "))
    ctl = ""
    for l in soc("mailboxes").splitlines():
        if l.endswith(":") and not l.startswith(" "):
            ctl = l[:-1]
            lines.append(f"mailbox {ctl}:")
        elif ctl and l.strip():
            lines[-1] += f" {l.strip().replace(': ', '=')}"
    section("Coprocessors and messaging", lines)

    # Boot trace.
    if tr["events"]:
        info["trace"] = tr
        lines = ["events: " + ", ".join(f"{k} {n}" for k, n in tr["events"].items())]
        lines += [f"secure call {c['smc']} {c['service']} {c['command']} x{c['count']}" for c in tr["scm"]]
        active = [r for r in tr["rpmh"] if r["state"] == "active"]
        if tr["rpmh"]:
            dec.write_csv(out / "soc-rpmh-trace.csv", ["resource", "state", "values"],
                          [(r["resource"], r["state"], " ".join(f"{v:#x}" for v in r["values"])) for r in tr["rpmh"]])
            lines.append(f"{len(tr['rpmh'])} RPMh resource/state pairs written; see `soc-rpmh-trace.csv`")
            lines += [f"  {r['resource']}: {' '.join(f'{v:#x}' for v in r['values'][:8])}" for r in active if ".lvl" in r["resource"]]
        rows = [(ev, i) for ev, items in tr["other"].items() for i in items]
        if rows:
            dec.write_csv(out / "soc-trace.csv", ["event", "detail"], rows)
            lines.append("distinct requests are listed in `soc-trace.csv`")
        for ev, items in tr["other"].items():
            if ev.startswith(("clk_", "regulator_", "attach_")):
                continue
            lines += [f"{ev}: {i}" for i in items[:30]] + ([f"{ev}: {len(items) - 30} more"] if len(items) > 30 else [])
        section("Requests seen while drivers started", lines)

    # Trouble.
    trouble = list(dict.fromkeys(l.strip() for l in log if TROUBLE.search(l) and not NOISE.search(l)))
    trouble += [f"deferred: {l.strip()}" for l in text("deferred-devices.txt").splitlines() if l.strip()]
    info["trouble"] = trouble
    section("Errata, quirks, and failures", trouble[:120] + ([f"... {len(trouble) - 120} more in soc.json"] if len(trouble) > 120 else []))

    # Devices and order.
    if devs:
        levels, broken = bringup_order(devs)
        level = {p: i for i, lv in enumerate(levels) for p in lv}
        users = Counter(x for d in live.values() for x in d["deps"])
        cols = ["clocks", "resets", "power-domains", "supply", "interconnects", "iommus", "phys", "dmas", "mboxes", "gpio", "memory-region"]
        dec.write_csv(out / "soc-devices.csv",
                      ["level", "subsystem", "node", "compatible", "enabled", "registers", "interrupts", "coherent", *cols,
                       "firmware", "linux", "runtime", "swiftos"],
                      [(level.get(p, ""), d["subsystem"], p, " ".join(d["compatible"]), int(d["enabled"]), reg_text(d),
                        " ".join(irq_text(i) for i in d["irqs"]), int(d["coherent"]),
                        *[" ".join(d["needs"].get(c, [])) for c in cols], " ".join(d["firmware"]),
                        d["linux_driver"], d["runtime"], d["swiftos"])
                       for p, d in sorted(devs.items(), key=lambda i: (level.get(i[0], 999), ORDER.index(i[1]["subsystem"]), i[0]))])
        dec.write_csv(out / "soc-dependencies.csv", ["device", "needs"], [(p, x) for p, d in sorted(live.items()) for x in d["deps"]])
        info["devices"] = {p: {**d, "level": level.get(p)} for p, d in devs.items()}
        info["order"], info["cycles"] = levels, broken

        rows = []
        for s in ORDER:
            ds = [d for d in live.values() if d["subsystem"] == s]
            if ds:
                kinds = Counter(d["compatible"][0] for d in ds)
                rows.append((s, len(ds), sum(bool(d["linux_driver"]) for d in ds), sum(bool(d["swiftos"]) for d in ds),
                             ", ".join(f"{k}{' x' + str(n) if n > 1 else ''}" for k, n in kinds.most_common(6))
                             + (" ..." if len(kinds) > 6 else "")))
        table("Subsystems", ["subsystem", "devices", "Linux bound", "named in SwiftOS", "main compatibles"], rows,
              f"{len(live)} enabled devices and {len(devs) - len(live)} disabled ones. Every device with its registers, "
              "interrupts, and resources is in `soc-devices.csv`. \"named in SwiftOS\" counts compatibles that appear in "
              "the kernel source; it says nothing about whether they work on this machine.")
        section("Most depended-on devices", [f"{leaf(p)} ({devs[p]['compatible'][0]}): {n} direct users" for p, n in users.most_common(15)])

        names = Counter(leaf(p) for p in devs)
        def short(p):
            if names[leaf(p)] == 1:
                return leaf(p)
            up = t.owner(parent(p))
            return f"{leaf(parent(p) if up == '/' else up)}/{leaf(p)}"

        def listing(ps):
            kinds = Counter(leaf(p).split("@")[0] for p in ps)
            if len(ps) <= 8:
                return ", ".join(map(short, ps))
            return ", ".join(k + (f" x{n}" if n > 1 else "") for k, n in kinds.items())

        targets = [p for p, d in live.items() if d["subsystem"] in ("input", "storage", "usb", "display", "gpu", "wireless", "coprocessor")
                   and not re.search(r"phy|compute-cb|connector|repeater|fastrpc|gmu|display-controller|pmu", leaf(p))
                   and not (d["subsystem"] == "display" and "displayport" in p and not p.endswith("panel"))]
        needs = {p: closure(devs, p) for p in targets}
        common = set.intersection(*needs.values()) if len(needs) > 2 else set()
        order = lambda ps: sorted(ps, key=lambda x: (level.get(x, 0), x))  # noqa: E731
        lines = [f"every one of these needs: {listing(order(common))}"] if common else []
        for p in sorted(targets, key=lambda p: (ORDER.index(live[p]["subsystem"]), p)):
            by = defaultdict(list)
            for x in order(needs[p] - common):
                by[devs[x]["subsystem"]].append(x)
            lines.append(f"{re.sub(r'^/soc(@0)?', '', p)} needs {len(needs[p])} devices"
                         + (f" and firmware {', '.join(live[p]['firmware'])}" if live[p]["firmware"] else ""))
            lines += [f"  {s}: {listing(v)}" for s, v in sorted(by.items(), key=lambda i: ORDER.index(i[0]))]
        section("What each peripheral depends on", lines)
        section("Bring-up order from the device tree",
                [f"step {i}: " + listing([p for p in lv if live[p]["subsystem"] != "debug"]) for i, lv in enumerate(levels)
                 if any(live[p]["subsystem"] != "debug" for p in lv)]
                + [f"cycle broken at {leaf(b['node'])}, ignoring {', '.join(map(leaf, b['ignores']))}" for b in broken
                   if live[b["node"]]["subsystem"] != "debug"])
        fw = [(f, p) for p, d in live.items() for f in d["firmware"]]
        section("Firmware the device tree asks for", [f"{f} for {leaf(p)}" for f, p in fw])
        off = [p for p, d in devs.items() if not d["enabled"] and t.enabled(parent(p)) and d["subsystem"] != "debug"]
        section("Present on the SoC but disabled on this board", [", ".join(leaf(p) for p in off)])

    if not md:
        return []
    (out / "soc.json").write_text(json.dumps(info, indent=1, default=list))
    (out / "SOC.md").write_text("\n".join([f"# SoC survey from {folder.name}", "", *md]) + "\n")
    brief = []
    if live:
        brief.append(f"- {len(live)} enabled devices in {len({d['subsystem'] for d in live.values()})} subsystems, "
                     f"{len(info['order'])} dependency steps")
    return [*brief, "- the full survey for kernel planning is in `SOC.md`"]
