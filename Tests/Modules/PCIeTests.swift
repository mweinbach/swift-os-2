import SwiftOSDriverCore

func cells(_ v: [UInt32]) -> UnsafeRawBufferPointer { keep(v.flatMap { be(UInt64($0), 4) }) }
func slowClock() -> MockClock { let c = MockClock(); c.step = 2000; return c }
func name(_ n: HardwareName) -> String { String(decoding: (0..<Int(n.count)).map { n.byte(at: $0) }, as: UTF8.self) }

/// One PCI function with realistic BAR and bridge window behavior.
final class Fn {
    var w = [UInt32](repeating: 0, count: 1024)
    var masks = [UInt32](repeating: 0, count: 6)
    var upper = Set<Int>()
    var children: [Int: Fn] = [:]
    var writes: [(Int, UInt32)] = []
    var retries = 0
    var lastCap = 0x34, lastExt = 0
    var noPrefetch = false
    var hook: ((Int, UInt32) -> Void)?

    subscript(_ o: Int) -> UInt32 { get { w[o / 4] } set { w[o / 4] = newValue } }

    init(_ vendor: UInt32, _ device: UInt32, _ cls: UInt32, bridge: Bool = false) {
        self[0] = device << 16 | vendor
        self[4] = 0x0010_0000
        self[8] = cls << 8 | 1
        self[0xc] = bridge ? 0x0001_0000 : 0
        if bridge { self[0x1c] = 0x0101; self[0x24] = 0x0001_0001 }
    }

    var isBridge: Bool { (self[0xc] >> 16) & 0x7f == 1 }
    var command: UInt32 { self[4] & 0xffff }

    func bar(_ i: Int, _ size: UInt64, wide: Bool = false, pref: Bool = false, io: Bool = false) {
        let m = ~(size - 1)
        masks[i] = UInt32(truncatingIfNeeded: m) & (io ? ~3 : ~0xf)
        self[0x10 + i * 4] = io ? 1 : (wide ? 4 : 0) | (pref ? 8 : 0)
        if wide { upper.insert(i + 1); masks[i + 1] = UInt32(m >> 32); self[0x14 + i * 4] = 0 }
    }

    func address(_ i: Int) -> UInt64 {
        let v = self[0x10 + i * 4]
        if v & 1 != 0 { return UInt64(v & ~3) }
        return UInt64(v & ~0xf) | (v & 6 == 4 ? UInt64(self[0x14 + i * 4]) << 32 : 0)
    }

    func cap(_ id: UInt32, at o: Int, _ flags: UInt32 = 0) {
        if lastCap == 0x34 { self[0x34] = UInt32(o) } else { self[lastCap] |= UInt32(o) << 8 }
        self[o] = id | flags << 16; lastCap = o
    }

    func ext(_ id: UInt32, at o: Int) {
        if lastExt != 0 { self[lastExt] |= UInt32(o) << 20 }
        self[o] = id | 1 << 16; lastExt = o
    }

    func express(at o: Int = 0x80, port: UInt32 = 0, speed: UInt32 = 4, width: UInt32 = 4) {
        cap(0x10, at: o, port << 4 | 2)
        self[o + 4] = 2
        self[o + 0xc] = speed | width << 4 | 0xc00 | (port == 4 ? 1 << 20 : 0)
        self[o + 0x10] = (speed | width << 4 | (port == 4 ? 0x2000 : 0)) << 16
        self[o + 0x30] = speed
    }

    func read(_ o: Int) -> UInt32 {
        if o == 0 && retries > 0 { retries -= 1; return 0xffff_0001 }
        return self[o]
    }

    func write(_ o: Int, _ v: UInt32) {
        writes.append((o, v))
        let bars = isBridge ? 2 : 6
        switch o {
        case 0, 8, 0xc, 0x34: break
        case 4: self[4] = (self[4] & 0xffff_0000 & ~(v & 0xf900_0000)) | (v & 0xffff)
        case 0x10..<(0x10 + bars * 4):
            let i = (o - 0x10) / 4
            self[o] = (self[o] & ~masks[i] & (upper.contains(i) ? 0 : 0xf)) | (v & masks[i])
        case 0x1c where isBridge: self[o] = (self[o] & 0x0f0f) | (v & 0xf0f0)
        case 0x20 where isBridge: self[o] = v & 0xfff0_fff0
        case 0x24 where isBridge: self[o] = noPrefetch ? 0 : (v & 0xfff0_fff0) | 0x0001_0001
        case 0x28 where isBridge, 0x2c where isBridge: self[o] = noPrefetch ? 0 : v
        default: self[o] = v
        }
        hook?(o, v)
    }

    var memory: (UInt64, UInt64) { (UInt64(self[0x20] & 0xfff0) << 16, (UInt64(self[0x20] >> 16 & 0xfff0) << 16) | 0xfffff) }
    var prefetch: (UInt64, UInt64) {
        ((UInt64(self[0x24] & 0xfff0) << 16) | UInt64(self[0x28]) << 32,
         ((UInt64(self[0x24] >> 16 & 0xfff0) << 16) | UInt64(self[0x2c]) << 32) | 0xfffff)
    }
}

final class Fabric: PCIBusConfig {
    var root: [Int: Fn] = [:]
    var rootBus: UInt8 = 0

    func find(_ bus: UInt8, _ slot: Int, in level: [Int: Fn], _ here: UInt8) -> Fn? {
        if bus == here { return level[slot] }
        for f in level.values where f.isBridge {
            let sec = UInt8(truncatingIfNeeded: f[0x18] >> 8), sub = UInt8(truncatingIfNeeded: f[0x18] >> 16)
            if sec > here && bus >= sec && bus <= sub { return find(bus, slot, in: f.children, sec) }
        }
        return nil
    }

    func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32 {
        find(bus, Int(device) << 3 | Int(function), in: root, rootBus)?.read(Int(offset)) ?? 0xffff_ffff
    }
    func write32(_ v: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) {
        find(bus, Int(device) << 3 | Int(function), in: root, rootBus)?.write(Int(offset), v)
    }
}

struct ECAMRegs: RegisterAccess {
    let f: Fabric
    var apertureByteCount: UInt64 = 256 << 20
    func read32(_ o: UInt64) -> UInt32 {
        f.read32(bus: UInt8(o >> 20), device: UInt8((o >> 15) & 31), function: UInt8((o >> 12) & 7), offset: UInt16(o & 0xfff))
    }
    func write32(_ v: UInt32, _ o: UInt64) {
        f.write32(v, bus: UInt8(o >> 20), device: UInt8((o >> 15) & 31), function: UInt8((o >> 12) & 7), offset: UInt16(o & 0xfff))
    }
    func barrier() {}
    func relax() {}
}

func endpoint(_ dev: UInt32 = 0x10, cls: UInt32 = 0x010802) -> Fn {
    let f = Fn(0x1b36, dev, cls)
    f.cap(1, at: 0x40)
    f.cap(5, at: 0x50, 0x0186)
    f.express()
    f.cap(0x11, at: 0xc0, 7)
    f[0xc4] = 0x3000; f[0xc8] = 0x2000
    f.ext(1, at: 0x100); f.ext(0x1e, at: 0x200)
    return f
}

func bridge(_ port: UInt32 = 4) -> Fn {
    let f = Fn(0x1b36, 0xc, 0x060400, bridge: true)
    f.express(at: 0x70, port: port)
    return f
}

// QEMU virt.
let virtRanges: [UInt32] = [0x0100_0000, 0, 0, 0, 0x3eff_0000, 0, 0x10000,
                            0x0200_0000, 0, 0x1000_0000, 0, 0x1000_0000, 0, 0x2eff_0000,
                            0x0300_0000, 0x80, 0, 0x80, 0, 0x80, 0]

func host<B: PCIBusConfig>(_ b: B, _ w: PCIHostWindows = PCIHostWindows(ranges: cells(virtRanges))!,
                           _ o: PCIHostOptions = PCIHostOptions(), room: Int = 32) -> PCIHost<B> {
    PCIHost(config: b, windows: w, options: o, storage: storage(room))
}

func window(_ base: UInt64, _ len: UInt64, high: UInt64 = 0, _ highLen: UInt64 = 0) -> PCIHostWindows {
    var w = PCIHostWindows()
    if len > 0 { w.add(PCIHostWindow(.memory, bus: base, length: len)) }
    if highLen > 0 { w.add(PCIHostWindow(.memory, bus: high, length: highLen, wide: true)) }
    return w
}

/// Every assigned BAR is aligned, inside its bridge, and overlaps no other.
func verify<B>(_ h: PCIHost<B>, quiet: Bool = false) {
    var seen: [(UInt64, UInt64, PCIHostWindow.Kind)] = []
    var ok = true
    func expect(_ c: Bool, _ m: String) { if quiet { ok = ok && c } else { check(c, m) } }
    for i in 0..<h.count {
        let d = h.device(i)!
        for k in 0..<6 {
            let b = d.bar(k)
            guard b.assigned else { continue }
            expect(b.bus % b.size == 0, "aligned")
            expect(h.windows.find(b.bus, b.size, kind: b.kind)?.cpuAddress(b.bus) == b.cpu, "inside host window")
            if d.parent >= 0 {
                let p = h.device(d.parent)!
                let ws = b.kind == .io ? [p.ioWindow] : [p.memoryWindow, p.prefetchWindow]
                expect(ws.contains { $0.contains(b.bus) && $0.contains(b.bus + b.size - 1) }, "inside bridge")
            }
            for s in seen where s.2 == b.kind { expect(b.bus + b.size <= s.0 || s.0 + s.1 <= b.bus, "overlap") }
            seen.append((b.bus, b.size, b.kind))
        }
    }
    if quiet { check(ok, "layout") }
}

// MARK: NVMe model

/// Device memory whose device-side view only updates on sync.
final class CachedDMA: DeviceDMA {
    let inner = MockDMA(at: 0x2_0000_0000)
    var shadow: [UInt64: [UInt8]] = [:]
    var toDev = 0, toCPU = 0
    func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        guard let b = inner.allocate(bytes: bytes, alignment: alignment) else { return nil }
        shadow[b.device] = [UInt8](repeating: 0xa5, count: bytes)
        return b
    }
    func free(_ b: DMABuffer) { inner.free(b); shadow[b.device] = nil }
    func locate(_ a: UInt64) -> UInt64 { inner.live.first { a >= $0.key && a < $0.key + $0.value.length }!.key }
    func syncForDevice(_ b: DMABuffer) {
        toDev += 1
        let base = locate(b.device), o = Int(b.device - base)
        shadow[base]!.replaceSubrange(o..<(o + b.cpu.count), with: b.cpu)
    }
    func syncForCPU(_ b: DMABuffer) {
        toCPU += 1
        let base = locate(b.device), o = Int(b.device - base)
        b.cpu.copyBytes(from: shadow[base]![o..<(o + b.cpu.count)])
    }
    func get(_ a: UInt64, _ n: Int) -> [UInt8] { let b = locate(a), o = Int(a - b); return Array(shadow[b]![o..<(o + n)]) }
    func put(_ a: UInt64, _ d: [UInt8]) { let b = locate(a), o = Int(a - b); shadow[b]!.replaceSubrange(o..<(o + d.count), with: d) }
}

final class SSD: RegisterAccess {
    var apertureByteCount: UInt64 = 0x4000
    var r: [UInt64: UInt32] = [0: 0x0100_003f, 4: 0x20, 8: 0x20000]
    var load: (UInt64, Int) -> [UInt8]
    var store: (UInt64, [UInt8]) -> Void
    var disk = [UInt8](repeating: 0, count: 512 * 512)
    var ns = 1, flbas: UInt8 = 0, nlbaf: UInt8 = 0, attrs: UInt8 = 0, mdts: UInt8 = 0
    var log: [Int] = []
    var cqFlags = 0
    var mute = false, stuck = false, failQueues = false
    var q = [(sq: UInt64, cq: UInt64, n: Int, tail: Int, head: Int, ph: Int)](repeating: (0, 0, 0, 0, 0, 1), count: 2)

    init(_ d: CachedDMA) { load = { d.get($0, $1) }; store = { d.put($0, $1) } }
    init(_ d: MockDMA) { load = { d.read($0, $1) }; store = { d.write($0, $1) } }

    func read32(_ o: UInt64) -> UInt32 { precondition(o + 4 <= apertureByteCount); return r[o] ?? 0 }
    func wide(_ o: UInt64) -> UInt64 { UInt64(read32(o)) | UInt64(read32(o + 4)) << 32 }
    func barrier() {}
    func relax() {}
    func write32(_ v: UInt32, _ o: UInt64) {
        r[o] = v
        if o == 0x14 {
            if v & 1 == 0 { if !stuck { r[0x1c] = 0 } }
            else if v & 0xc000 == 0x4000 { r[0x1c] = 9 }
            else {
                precondition(v == 0x0046_0001 || (v == 0x0046_0061 && read32(4) & 0x800 != 0))
                q[0] = (wide(0x28), wide(0x30), Int(read32(0x24) & 0xfff) + 1, 0, 0, 1)
                r[0x1c] = 1
            }
        } else if o == 0x1000 || o == 0x1008 {
            let i = o == 0x1000 ? 0 : 1
            while q[i].tail != Int(v) {
                let c = load(q[i].sq + UInt64(q[i].tail * 64), 64)
                q[i].tail = (q[i].tail + 1) % q[i].n
                exec(i, c)
            }
        }
    }

    func exec(_ i: Int, _ c: [UInt8]) {
        let op = Int(c[0]), id = getLE(c, 4), c10 = getLE(c, 40), c11 = getLE(c, 44), c12 = getLE(c, 48)
        let p1 = UInt64(getLE(c, 24, 8)), p2 = UInt64(getLE(c, 32, 8))
        log.append(op)
        if mute { return }
        var st = 0, page = [UInt8](repeating: 0, count: 4096)
        switch (i, op) {
        case (0, 6) where c10 == 1:
            page.replaceSubrange(24..<64, with: Array("TEST".utf8) + [UInt8](repeating: 32, count: 36))
            page[77] = mdts; putLE(&page, 272, 16384); store(p1, page)
        case (0, 6) where c10 == 2: putLE(&page, 0, ns); store(p1, page)
        case (0, 6):
            if id == ns && ns != 0 {
                putLE(&page, 0, disk.count / 512, 8)
                page[25] = nlbaf; page[26] = flbas; page[99] = attrs
                let f = Int(flbas & 15) | (nlbaf >= 16 ? Int(flbas >> 5 & 3) << 4 : 0)
                page[128 + f * 4 + 2] = 9
            }
            store(p1, page)
        case (0, 9): if c10 != 7 { st = 2 }
        case (0, 5):
            if failQueues { st = 0x101; break }
            q[1].cq = p1; q[1].n = (c10 >> 16) + 1; cqFlags = c11
        case (0, 1): q[1].sq = p1
        case (0, 2): page[1] = 0x2c; page[2] = 1; store(p1, Array(page[0..<512]))
        case (1, 0): break
        case (1, 1), (1, 2):
            precondition(id == ns)
            let n = (c12 + 1) * 512, pages = (n + 4095) / 4096
            for k in 0..<pages {
                let a = k == 0 ? p1 : pages == 2 ? p2 : UInt64(getLE(load(p2 + UInt64(k - 1) * 8, 8), 0, 8))
                let o = c10 * 512 + k * 4096, len = min(4096, n - k * 4096)
                if op == 2 { store(a, Array(disk[o..<(o + len)])) } else { disk.replaceSubrange(o..<(o + len), with: load(a, len)) }
            }
        default: st = 1
        }
        store(q[i].cq + UInt64(q[i].head * 16), [UInt8](repeating: 0, count: 12) + le32(getLE(c, 2, 2) | (q[i].ph | st << 1) << 16))
        q[i].head = (q[i].head + 1) % q[i].n
        if q[i].head == 0 { q[i].ph ^= 1 }
    }
}

// MARK: Qualcomm models

final class Block: RegisterAccess {
    var apertureByteCount: UInt64
    var w: [UInt64: UInt32] = [:]
    var onRead: ((UInt64) -> UInt32?)?
    var onWrite: ((UInt64, UInt32, UInt32) -> Void)?
    init(_ n: UInt64) { apertureByteCount = n }
    subscript(_ o: UInt64) -> UInt32 { get { w[o] ?? 0 } set { w[o] = newValue } }
    func wide(_ o: UInt64) -> UInt64 { UInt64(self[o]) | UInt64(self[o + 4]) << 32 }
    func read32(_ o: UInt64) -> UInt32 { precondition(o % 4 == 0 && o + 4 <= apertureByteCount, "read \(o)"); return onRead?(o) ?? self[o] }
    func write32(_ v: UInt32, _ o: UInt64) {
        precondition(o % 4 == 0 && o + 4 <= apertureByteCount, "write \(o)")
        let old = self[o]; w[o] = v; onWrite?(o, v, old)
    }
    func barrier() {}
    func relax() {}
}

/// Resources where only listed names exist.
final class Board: DeviceResources {
    var known: Set<String>
    var log: [String] = []
    var on: Set<String> = []
    var pins: [String: Bool] = [:]
    var failing: String?
    var onReset: ((String, Bool) -> Void)?
    init(_ k: [String]) { known = Set(k) }
    func note(_ kind: String, _ n: String, _ v: Bool) -> DriverStatus {
        let key = kind + ":" + n
        guard known.contains(key) else { return .unsupported }
        if failing == key { return .fault }
        log.append("\(key)=\(v ? 1 : 0)")
        if kind != "pin" && kind != "reset" { if v { on.insert(key) } else { on.remove(key) } }
        return .success
    }
    func setClock(named n: UnsafeRawBufferPointer, on: Bool) -> DriverStatus { note("clk", string(n), on) }
    func setClockRate(_ n: StaticString, hertz: UInt64) -> UInt64? { log.append("rate:\(string(n))=\(hertz)"); return hertz }
    func setReset(_ n: StaticString, asserted: Bool) -> DriverStatus {
        let s = note("reset", string(n), asserted)
        if s == .success { onReset?(string(n), asserted) }
        return s
    }
    func setSupply(_ n: StaticString, on: Bool) -> DriverStatus { note("sup", string(n), on) }
    func setSupplyVoltage(_ n: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus { .unsupported }
    func setPowerDomain(_ n: StaticString, on: Bool) -> DriverStatus { note("pd", string(n), on) }
    func setPin(_ n: StaticString, active: Bool) -> DriverStatus {
        let s = note("pin", string(n), active)
        if s == .success { pins[string(n)] = active }
        return s
    }
    func pin(_ n: StaticString) -> Bool? { pins[string(n)] }
    func selectPins(_ s: StaticString) -> DriverStatus { .unsupported }
    func order(_ a: String, _ b: String) -> Bool {
        guard let i = log.firstIndex(of: a), let j = log.firstIndex(of: b) else { return false }
        return i < j
    }
}

final class PHYModel {
    let regs: Block
    let board = Board(["pd:", "sup:vdda-phy", "sup:vdda-pll", "clk:aux", "clk:cfg_ahb", "clk:ref", "clk:rchng",
                       "clk:pipe", "clk:pipediv2", "reset:phy", "reset:phy_nocsr"])
    let pcs: UInt64, status: UInt64, power: UInt64, start: UInt64
    var held = false, broken = false
    init(gen5: Bool = false, configured: Bool = true) {
        regs = Block(gen5 ? 0x10000 : 0x2000)
        (pcs, status, power, start) = gen5 ? (0x9000, 0x10, 0x64, 0x5c) : (0x1400, 0x14, 0x40, 0x44)
        if configured { regs[pcs + power] = 3; regs[pcs + start] = 3 }
        board.onReset = { [unowned self] n, a in
            if n == "phy_nocsr" { self.held = a }
            else if a { self.regs.w = [:] }
        }
        regs.onRead = { [unowned self] o in
            precondition(self.board.on.contains("clk:cfg_ahb"), "PHY read while unclocked")
            guard o == self.pcs + self.status else { return nil }
            let ok = !self.held && !self.broken && self.regs[self.pcs + self.start] & 3 == 3 && self.board.on.contains("clk:pipe")
            return ok ? 0 : 0x80
        }
    }
    func driver(_ k: PCIeQMPPHY<Block, Board, MockClock>.Kind, _ seq: [PCIePHYWrite] = []) -> PCIeQMPPHY<Block, Board, MockClock> {
        let t: UnsafeMutableBufferPointer<PCIePHYWrite> = storage(max(seq.count, 1))
        _ = t.initialize(from: seq)
        return PCIeQMPPHY(k, regs: regs, resources: board, clock: slowClock(),
                          sequence: UnsafeBufferPointer(start: t.baseAddress, count: seq.count))!
    }
}

final class RCModel {
    let parf = Block(0x3000), dbi = Block(0xf20), atu = Block(0x4000), cfg = Block(0x100000)
    let board = Board(["pd:", "sup:vddpe-3v3", "clk:aux", "clk:cfg", "clk:bus_master", "clk:bus_slave", "clk:slave_q2a",
                       "clk:noc_aggr", "reset:pci", "reset:link_down"])
    let port = Board(["pin:reset", "pin:wake"])
    let fabric = Fabric()
    let root = bridge(), ep = endpoint()
    var trains = true
    var regions = 8
    var dbiBase: UInt64 = 0x7a00_0000, cfgBase: UInt64 = 0x7a10_0000
    var types: [UInt32] = []
    var eq: [UInt32: UInt32] = [:]

    init() {
        ep.bar(0, 0x4000, wide: true)
        root.children[0] = ep
        fabric.root[0] = root
        root[0x80] = 0
        root[0x7c] = 0x007a_dc45
        root[0x84] = 1
        root.ext(1, at: 0x100); root.ext(0x19, at: 0x148); root.ext(0x26, at: 0x168); root.ext(0x2a, at: 0x1a4)
        root[0x8f8] = 0x3630_302a; root[0x900] = 0xffff_ffff; root[0x8a8] = 0x0dff_ff7f
        parf[0] = 1 << 29; parf[0x40] = 1; parf[0x20] = 0x20
        parf.onWrite = { [unowned self] o, v, old in
            if o == 0x1b0 && v & 0x100 != 0 && old & 0x100 == 0 {
                let ready = self.parf[0x1000] == 4 && self.parf[0x40] & 1 == 0 && self.parf.wide(0x350) == self.dbiBase
                    && self.port.pins["reset"] != true && self.board.pins["perst"] != true && self.root[0x80c] & (1 << 17) != 0
                if ready && self.trains { self.linkUp() } else { self.parf[o] = v | 2 }
            }
            if o == 0x228 { self.parf[0x224] &= ~v }
        }
        dbi.onRead = { [unowned self] o in self.root.read(Int(o)) }
        dbi.onWrite = { [unowned self] o, v, _ in
            let o = Int(o)
            if o >= 0x828 && o < 0x888 && (o - 0x828) % 12 == 8 { self.root[o] &= ~v; return }
            if o == 0x7c || o == 0x84 || o == 8 {
                if self.root[0x8bc] & 1 != 0 { self.root[o] = v }
                return
            }
            if o == 0x8ac { self.eq[(self.root[0x890] >> 24) & 3] = v }
            self.root.write(o, v)
        }
        atu.onWrite = { [unowned self] o, _, _ in
            if Int(o / 0x200) >= self.regions { self.atu[o] = 0; return }
            if o % 0x100 == 0x10 { self.atu[o] |= 0xfff }
            if o % 0x100 == 0x20 { self.atu[o] &= 0xff }
        }
        cfg.onRead = { [unowned self] o in
            guard let l = self.route() else { return 0xffff_ffff }
            return self.fabric.read32(bus: l.bus, device: l.device, function: l.function, offset: UInt16(o))
        }
        cfg.onWrite = { [unowned self] o, v, _ in
            if let l = self.route() { self.fabric.write32(v, bus: l.bus, device: l.device, function: l.function, offset: UInt16(o)) }
        }
    }

    func linkUp() { root[0x80] = 0x3044_0000; parf[0x1b0] = 0x111 }

    func route() -> PCIeLocation? {
        precondition(root[0x80] & (0x2000 << 16) != 0, "config access with link down")
        guard atu[4] & (1 << 31) != 0, atu.wide(8) == cfgBase else { return nil }
        let l = PCIeLocation(requester: UInt16(atu[0x14] >> 16))
        let t = atu[0] & 0x1f
        types.append(t)
        return (t == 4) == (l.bus == 1) ? l : nil
    }

    func setup() -> PCIeQcomSetup {
        let w = PCIHostWindows(ranges: cells([0x1000000, 0, 0, 0, 0x7a20_0000, 0, 0x100000,
                                              0x2000000, 0, 0x7a30_0000, 0, 0x7a30_0000, 0, 0x3d0_0000,
                                              0x3000000, 7, 0xa000_0000, 7, 0xa000_0000, 0, 0x4000_0000]))!
        var s = PCIeQcomSetup(dbi: dbiBase, atu: dbiBase + 0x1000, config: MMIORange(base: cfgBase, length: 0x100000), windows: w, lanes: 4)
        s.iommuMap = PCIHostIDMap(cells([0, 0xc0, 0x50000, 0x10000]))!
        s.msiMap = PCIHostIDMap(cells([0, 0xbf, 0xd0000, 0x10000]))!
        s.presets8 = keep([0x34, 0x12] + [UInt8](repeating: 0x55, count: 6))
        s.presets16 = keep([0x55, 0x55, 0x55, 0x66]); s.presets32 = keep([0x44, 0x44, 0x44, 0x44])
        s.segment = 5
        return s
    }

    typealias Host = PCIeQcomHost<Block, Board, PCIeNoPHY, MockClock>
    func host(_ s: PCIeQcomSetup? = nil, legacy: Bool = false) -> Host {
        Host(parf: parf, dbi: dbi, atu: atu, config: cfg, resources: board, port: legacy ? nil : port,
             phy: PCIeNoPHY(), clock: slowClock(), setup: s ?? setup())!
    }

    /// The state UEFI leaves.
    func firmware(dbiAt: UInt64) {
        parf[0x1000] = 4; parf[0x40] = 0
        parf[0x350] = UInt32(truncatingIfNeeded: dbiAt); parf[0x354] = UInt32(dbiAt >> 32)
        parf[0x634] = UInt32(truncatingIfNeeded: dbiAt + 0x1000); parf[0x638] = UInt32(dbiAt >> 32)
        linkUp()
        root[4] |= 7; root[0x18] = 0x0001_0100; root[0x20] = 0x7a00_7a00; root[0x24] = 0x0001_fff1
        ep[4] |= 7; ep[0x10] = 0x7a00_0004
    }
}

struct BigDisk: StorageDriver {
    var geometry = StorageGeometry(blockBytes: 4096, blocks: 100, maxBlocks: Int.max)!
    var calls = 0
    mutating func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus { calls += 1; return .success }
    mutating func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus { calls += 1; return .success }
    mutating func flush() -> DriverStatus { .success }
}

nonisolated(unsafe) var endpointLog: [Bool] = []

@main struct PCIeTests {
    static func main() {
        configAccess(); capabilities(); interrupts(); windowsAndMaps()
        enumeration(); placement(); adoption()
        phy(); translation(); rootComplex(); adoptLink()
        nvme()
        print("pcie tests: \(checksRun) checks passed")
    }

    static func configAccess() {
        let l = PCIeLocation(3, 0x1f, 5)
        check(l.requester == 0x03fd && PCIeLocation(requester: 0x03fd) == l)
        check(rendered { l.write(&$0) } == "03:1f.5")
        let r = MockRegs(4 << 20)
        check(PCIeECAM(MockRegs(0x1000)) == nil && PCIeECAM(r, firstBus: 5, lastBus: 4) == nil)
        var e = PCIeECAM(r, firstBus: 0x10)!
        check(e.lastBus == 0x13)
        e.write(0xabcd_1234, PCIeLocation(0x12, 3, 2), 0x104)
        check(r[2 << 20 | 3 << 15 | 2 << 12 | 0x104] == 0xabcd_1234)
        let at = PCIeLocation(0x12, 3, 2)
        check(e.read16(at, 0x106) == 0xabcd && e.read8(at, 0x105) == 0x12)
        check(e.read32(bus: 0xf, device: 0, function: 0, offset: 0) == .max)
        check(e.read32(bus: 0x14, device: 0, function: 0, offset: 0) == .max)
        check(e.read32(bus: 0x10, device: 32, function: 0, offset: 0) == .max)
        check(e.read32(bus: 0x10, device: 0, function: 8, offset: 0) == .max)
        check(e.read32(bus: 0x10, device: 0, function: 0, offset: 0x1000) == .max)
        var m = PCIeECAM(r, firstBus: 2, origin: 0)!
        r[2 << 20] = 7
        check(m.lastBus == 3 && m.read(PCIeLocation(2), 0) == 7)
        check(!m.isPresent(PCIeLocation(3)))
    }

    static func capabilities() {
        var f = Fabric()
        let d = endpoint(), l = PCIeLocation()
        f.root[0] = d
        check(f.capability(.msi, l) == 0x50 && f.capability(.express, l) == 0x80 && f.capability(.msix, l) == 0xc0)
        check(f.capability(.vendor, l) == nil && f.capability(id: 0x11, l, after: 0x50) == 0xc0)
        check(f.extendedCapability(.errors, l) == 0x100 && f.extendedCapability(.l1Substates, l) == 0x200)
        check(f.extendedCapability(.gen5, l) == nil && f.extendedCapability(id: 1, l, after: 0x100) == nil)
        d[4] |= 0x8000_0000
        f.setBusMaster(l, true)
        check(d[4] == 0x8010_0004, "status bits survive")
        f.setBusMaster(l, false)
        check(d.command == 0)

        let k = f.link(l)!
        check(k.port == .endpoint && k.speed == 4 && k.width == 4 && k.maxWidth == 4 && k.active && !k.training)
        check(k.kilobitsPerSecond == 63_015_384)
        check(!PCIeLink(flags: 0x42, capabilities: 1 << 20 | 0x44, control: 0, status: 0x44).active)

        var c = slowClock()
        d[0x44] = 0x8003
        check(f.powerState(l) == 3 && f.powerUp(l, clock: &c) == .success && d[0x44] == 0 && c.t >= 10_000)
        d[0x90] |= 0x102; d[0x208] = 0x460f
        f.disableLinkPower(l)
        check(d[0x90] & 0xffff == 0 && d[0x208] == 0x4600)
        check(f.retrain(l, clock: &c) == .success && d[0x90] & 0x20 != 0)
        d.hook = { o, v in if o == 0x90 { d[o] = v | 0x800 << 16 } }
        check(f.retrain(l, clock: &c) == .timedOut)

        // Loops and garbage end.
        d[0xc0] = 0x4011; d[0x200] = 0x100 << 20 | 0x1e
        check(f.capability(.vendor, l) == nil && f.extendedCapability(.gen5, l) == nil)
        d[0x100] = .max
        check(f.extendedCapability(.errors, l) == nil && f.link(PCIeLocation(0, 1)) == nil)
    }

    static func interrupts() {
        var f = Fabric()
        let d = endpoint(), l = PCIeLocation()
        f.root[0] = d
        check(PCIeMSI.capacity(&f, l) == 8 && PCIeMSI.supports64(&f, l))
        let m = MSIMessage(address: 0x1_0808_0040, data: 0x24)
        check(PCIeMSI.enable(&f, l, m, count: 3) == .invalidArgument && PCIeMSI.enable(&f, l, m, count: 16) == .invalidArgument)
        check(PCIeMSI.enable(&f, l, MSIMessage(address: 0x1000, data: 0x25), count: 4) == .invalidArgument)
        check(PCIeMSI.enable(&f, l, m, count: 4) == .success)
        check(d[0x54] == 0x0808_0040 && d[0x58] == 1 && d[0x5c] == 0x24 && d[0x60] == 0xffff_fff0)
        check(d[0x50] >> 16 == 0x01a7 && d.command & 0x400 != 0)
        check(PCIeMSI.setMasked(&f, l, 1, true) == .success && d[0x60] == 0xffff_fff2)
        PCIeMSI.disable(&f, l)
        check(d[0x50] & (1 << 16) == 0)
        d[0x50] = 0x0000_8005
        check(PCIeMSI.enable(&f, l, m) == .unsupported)
        check(PCIeMSI.enable(&f, l, MSIMessage(address: 0xfee0_0000, data: 0x41)) == .success && d[0x58] == 0x41)
        check(PCIeMSI.setMasked(&f, l, 0, true) == .unsupported)
        check(PCIeMSI.enable(&f, l, MSIMessage(address: 0x1000, data: 0x10000)) == .unsupported)

        let lay = PCIeMSIXLayout(&f, l)!
        check(lay.count == 8 && lay.tableBAR == 0 && lay.tableOffset == 0x3000 && lay.pendingOffset == 0x2000)
        check(PCIeMSIX(config: f, l, bar: MockRegs(0x3040)) == nil)
        let bar = MockRegs(0x4000)
        var x = PCIeMSIX(config: f, l, bar: bar)!
        check(d[0xc0] >> 16 == 0x8007 && d[0x50] & (1 << 16) == 0 && bar[0x307c] == 1)
        check(x.program(2, m) == .success && bar[0x3020] == 0x0808_0040 && bar[0x3024] == 1 && bar[0x3028] == 0x24 && bar[0x302c] == 0)
        check(x.program(8, m) == .invalidArgument && x.setMasked(-1, true) == .invalidArgument)
        x.setMasked(2, true)
        check(bar[0x302c] == 1)
        x.disable()
        check(d[0xc0] >> 31 == 0)
        d[0xc4] = 6
        check(PCIeMSIXLayout(&f, l) == nil)
    }

    static func windowsAndMaps() {
        let w = PCIHostWindows(ranges: cells(virtRanges))!
        check(w.count == 3 && w.io.cpu == 0x3eff_0000 && w.io.cpuAddress(0x1000) == 0x3eff_1000)
        check(w.low.bus == 0x1000_0000 && w.low.length == 0x2eff_0000 && w.high.bus == 0x80_0000_0000 && w.high.wide)
        check(w.find(0x4000_0000) == nil && w[9].kind == .none)
        check(PCIHostWindows(ranges: cells([1, 2, 3])) == nil && PCIHostWindows(ranges: cells([]), parentCells: 3) == nil)
        check(PCIHostWindows(ranges: cells([0x2000000, .max, .max, 0, 0, 0, 2])) == nil)
        let split = window(0xc000_0000, 0x8000_0000)
        check(split.low.length == 0x4000_0000 && split.high.bus == 1 << 32 && split.high.cpu == 1 << 32)
        let narrow = PCIHostWindows(ranges: cells([0x4200_0000, 0, 0x1000_0000, 0x2000_0000, 0x1000]), parentCells: 1, sizeCells: 1)!
        check(narrow[0].prefetchable && narrow[0].cpuAddress(0x1000_0010) == 0x2000_0010)
        let dma = MMIORange(base: 0x1000_0000, length: 0xe000_0000)
        check(w.dmaAperture(within: dma, need: 1 << 27) == MMIORange(base: 0x3eff_0000, length: 0xb101_0000))
        let laptop = window(0x7a30_0000, 0x3d0_0000, high: 0x7_a000_0000, 0x4000_0000)
        check(laptop.dmaAperture(within: dma, need: 1 << 27) == MMIORange(base: 0x1000_0000, length: 0x6a30_0000))
        check(laptop.dmaAperture(within: dma, need: 0x7000_0000) == MMIORange(base: 0x7e00_0000, length: 0x7200_0000))
        check(window(0, 1 << 32).dmaAperture(within: dma, need: 4096) == dma)

        let m = PCIHostIDMap(cells([0, 0xc0, 0x50000, 0x10000]))!
        check(m.translate(PCIeLocation(1))?.id == 0x50100 && m.translate(0)?.target == 0xc0 && m.translate(0x10000) == nil)
        let masked = PCIHostIDMap(cells([0x100, 5, 0x40, 1, 0x200, 6, 0x80, 1]), mask: 0xff00)!
        check(masked.translate(0x1ff)?.id == 0x40 && masked.translate(0x208)?.target == 6 && masked.translate(0x300) == nil)
        check(PCIHostIDMap(cells([0x101, 5, 0x40, 1]), mask: 0xff00) == nil)
        check(PCIHostIDMap(cells([0, 5, 0x40])) == nil && PCIHostIDMap(keep([1, 2, 3])) == nil)
        check(PCIHostIDMap(cells([0, 5, 0xffff_fff0, 0x100])) == nil)
        let legacy = PCIHostIDMap(cells([0, 5, 0x40, 1, 0x100, 5, 0x41, 1]), cells: 2)!
        check(legacy.cells == 1 && legacy.translate(0x100)?.id == 0x41)
        let two = PCIHostIDMap(cells([0x100, 5, 0x40, 0x7, 1]), cells: 2)!
        check(two.cells == 2 && two.translate(0x100)?.extra == 7)
        check(PCIHostIDMap().isEmpty && PCIHostIDMap().translate(1) == nil)
        check(PCIHostIDMap(.init(input: 0, target: 1, output: 0x40000, length: 0x10000)).translate(0x100)?.id == 0x40100)
    }

    static func enumeration() {
        let f = Fabric()
        let hb = Fn(0x1b36, 8, 0x060000), n = endpoint()
        n.bar(0, 0x4000, wide: true)
        f.root[0] = hb; f.root[8] = n
        var a = arena()
        var h = PCIHost(config: PCIeECAM(ECAMRegs(f: f))!, windows: PCIHostWindows(ranges: cells(virtRanges))!, arena: &a)!
        check(a.used <= PCIHost<Fabric>.storageBytes(devices: 64))
        check(h.enumerate() == .success && h.count == 2)
        let i = h.find(classCode: 0x010802)!
        check(i == 1 && h.find(vendor: 0x1b36, device: 0x10) == 1 && h.find(PCIeLocation(0, 1)) == 1)
        check(n.address(0) == 0x1000_0000 && n.command & 7 == 0 && h.device(1)!.bar(0).size == 0x4000)
        check(h.enable(i) == .success && n.command & 7 == 6)
        check(h.disable(i) == .success && n.command & 7 == 0 && h.enable(9) == .invalidArgument)
        let desc = h.descriptor(i)!
        check(desc.registers == MMIORange(base: 0x1000_0000, length: 0x4000) && desc.location == 8)
        check(rendered { h.write(&$0) }.contains("00:01.0 1b36:0010 class=0x10802 bar0=0x10000000+0x4000"))
        var tiny = arena(64)
        check(PCIHost(config: f, arena: &tiny) == nil)

        // Switch with two downstream ports and a multifunction device.
        let g = Fabric()
        let rp = bridge(), up = bridge(5), d1 = bridge(6), d2 = bridge(6)
        let e1 = endpoint(1), e2 = endpoint(2), e3 = endpoint(3)
        g.root[8] = rp; rp.children[0] = up; up.children[0] = d1; up.children[8] = d2
        d1.children[0] = e1; d2.children[0] = e2; d2.children[3] = e3
        e2[0xc] = 0x80 << 16
        rp[0x78] = 0x40; e1[0x84] = 1
        e1.bar(0, 0x1000); e1.bar(2, 0x40_0000, wide: true, pref: true)
        e2.bar(0, 0x20000); e2.bar(4, 0x100, io: true)
        e3.bar(1, 0x8000)
        rp.children[8] = endpoint(9) // impossible alias on a link
        var s = host(g)
        check(s.enumerate() == .success && s.count == 7)
        verify(s)
        check(rp[0x18] & 0xffffff == 0x040100 && d1[0x18] & 0xffffff == 0x030302 && d2[0x18] & 0xffffff == 0x040402)
        check(e1[0x88] & 0xe0 == 0x20 && e2[0x88] & 0xe0 == 0x40, "payload inherited")
        check(e2.address(4) >= 0x1000 && e2.address(4) < 0x10000 && rp.command & 3 == 3)
        let j = s.find(PCIeLocation(4, 0, 3))!
        check(s.device(j)!.depth == 3 && s.enable(j) == .success)
        check([rp, up, d2, e3].allSatisfy { $0.command & 6 == 6 } && d1.command & 4 == 0)
        s.iommuMap = PCIHostIDMap(cells([0, 1, 0x1000, 0x10000]))!
        check(s.streamID(j)?.id == 0x1403 && s.descriptor(j)!.dma.streamID == 0x1403)

        var o = PCIHostOptions(); o.lastBus = 2
        var t = host(g, window(0x1000_0000, 0x1000_0000), o)
        check(t.enumerate() == .exhausted && t.skipped == 2 && t.count == 4)
        var small = host(g, room: 3)
        check(small.enumerate() == .exhausted && small.count == 3)

        let c = Fabric(), slow = endpoint()
        slow.retries = 3; c.root[0] = slow
        var clk = slowClock(), r = host(c)
        check(r.enumerate(clock: &clk) == .success && r.count == 1)
        slow.retries = 1000
        check(r.enumerate(clock: &clk) == .success && r.count == 0 && r.lastProblem == PCIeLocation())

        // A conventional bridge hides requester IDs.
        let old = Fabric(), pb = Fn(0x8086, 1, 0x060400, bridge: true)
        old.root[16] = pb; pb.children[24] = Fn(0x8086, 2, 0x020000)
        var oh = host(old)
        check(oh.enumerate() == .success && oh.requester(1) == PCIeLocation(0, 2))
    }

    static func placement() {
        let f = Fabric()
        let a = endpoint(1), b = endpoint(2), br = bridge(), c = endpoint(3)
        f.root[0] = a; f.root[8] = b; f.root[16] = br; br.children[0] = c
        a.bar(0, 0x40_0000); b.bar(0, 0x40_0000, wide: true)
        c.bar(0, 0x1000); c.bar(2, 0x2000_0000, wide: true, pref: true)
        let w = window(0x8000_0000, 0x80_0000, high: 0x10_0000_0000, 0x1_0000_0000)
        var h = host(f, w)
        check(h.enumerate() == .success)
        verify(h)
        check(a.address(0) < 1 << 32 && b.address(0) >= 0x10_0000_0000 && c.address(2) >= 0x10_0000_0000)
        check(br.prefetch.0 == c.address(2) && br.prefetch.1 == c.address(2) + 0x1fff_ffff)
        check(br.memory.0 <= c.address(0) && br.memory.1 >= c.address(0) + 0xfff)

        var o = PCIHostOptions(); o.preferHigh = true
        var p = host(f, window(0x8000_0000, 0x4000_0000, high: 0x10_0000_0000, 0x1_0000_0000), o)
        check(p.enumerate() == .success && b.address(0) >> 32 == 0x10 && c.address(0) >> 32 == 0)
        verify(p)

        // Too little space leaves the rest unplaced.
        var q = host(f, window(0x8000_0000, 0x40_0000))
        check(q.enumerate() == .exhausted && q.unplaced == 3)
        verify(q)
        check(br.memory.0 > br.memory.1, "unused window closed")

        // No prefetch window keeps prefetchable BARs low.
        br.noPrefetch = true; br[0x24] = 0
        var n = host(f, window(0x8000_0000, 0x4000_0000, high: 0x10_0000_0000, 0x1_0000_0000), o)
        check(n.enumerate() == .success && c.address(2) >> 32 == 0)
        verify(n)

        // Translated window.
        var tw = PCIHostWindows()
        tw.add(PCIHostWindow(.memory, bus: 0xc000_0000, cpu: 0x6_0000_0000, length: 0x4000_0000))
        var t = host(f, tw)
        check(t.enumerate() == .success && t.device(0)!.bar(0).cpu == a.address(0) - 0xc000_0000 + 0x6_0000_0000)

        // Only high memory.
        let g = Fabric(), e = endpoint()
        g.root[0] = e; e.bar(0, 0x10000, wide: true)
        var hi = host(g, window(0, 0, high: 0x4_0000_0000, 0x1000_0000))
        check(hi.enumerate() == .success && e.address(0) == 0x4_0000_0000)

        // I/O ports are optional on a host without I/O space.
        e.bar(2, 0x20, io: true)
        check(hi.enumerate() == .success && hi.unplaced == 0 && !hi.device(0)!.bar(2).assigned)

        // Many random topologies pack without overlap.
        var seed: UInt64 = 0x9e37_79b9
        func rnd(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        func fill(_ f: Fn) {
            var k = 0
            while k < 6 {
                let wide = k < 5 && rnd(2) == 0
                if rnd(3) > 0 { f.bar(k, UInt64(1) << UInt64(12 + rnd(wide ? 15 : 12)), wide: wide, pref: rnd(2) == 0) }
                k += wide ? 2 : 1
            }
        }
        for round in 0..<20 {
            let z = Fabric()
            for slot in 0..<6 {
                if rnd(2) == 0 { let x = endpoint(); fill(x); z.root[slot * 8] = x; continue }
                let top = bridge(), sw = bridge(5)
                z.root[slot * 8] = top; top.children[0] = sw
                for j in 0..<3 {
                    let dn = bridge(6), x = endpoint()
                    fill(x); dn.children[0] = x; sw.children[j * 8] = dn
                }
            }
            var opt = PCIHostOptions(); opt.preferHigh = round % 3 == 0; opt.relaxedPrefetch = round % 2 == 0
            var zh = host(z, window(0x7820_5000, 0x4000_0000, high: 0x7_8000_0000, 0x40_0000_0000), opt, room: 64)
            check(zh.enumerate() == .success)
            verify(zh, quiet: true)
        }

        // Malformed: a 64-bit BAR in the last slot.
        let bad = Fabric(), x = endpoint()
        bad.root[0] = x; x.masks[5] = 0xffff_f000; x[0x24] = 4
        var bh = host(bad)
        check(bh.enumerate() == .success && bh.device(0)!.bar(5).kind == .none)
    }

    static func adoption() {
        let f = Fabric(), rp = bridge(), e = endpoint()
        f.root[0] = rp; rp.children[0] = e
        rp[0x18] = 0x0001_0100; rp[0x20] = 0x7810_7800; rp[0x24] = 0x0001_fff1; rp[0x28] = .max; rp[0x1c] = 0xf0
        rp[4] |= 7
        e.bar(0, 0x4000, wide: true); e[0x10] = 0x7800_0004
        e.bar(2, 0x1000); e[0x18] = 0x7801_0000
        e[0xc] = 0x80 << 16
        var h = host(f, window(0x7820_5000, 0x1df_b000), PCIHostOptions(.adopt))
        check(h.enumerate() == .success && h.count == 2 && h.adopted)
        check(rp.writes.isEmpty && e.writes.isEmpty, "adoption writes nothing")
        let d = h.device(1)!
        check(d.bar(0).cpu == 0x7800_0000 && d.bar(0).size == 0 && d.bar(0).bound == 0x10000 && d.bar(0).outsideWindows)
        check(d.bar(2).bound == 0x10000 && !h.device(0)!.prefetchWindow.isOpen && h.device(0)!.memoryWindow.size == 0x20_0000)
        check(h.enable(1) == .success && e.command & 6 == 6)
        check(h.measureDevice(1) == .success && h.device(1)!.bar(0).size == 0x4000)
        check(e[0x10] == 0x7800_0004 && e[0x18] == 0x7801_0000 && e.command & 6 == 6)
        var m = host(f, window(0x7800_0000, 0x1000_0000), PCIHostOptions(.adoptMeasured))
        check(m.enumerate() == .success && m.device(1)!.bar(2).size == 0x1000 && !m.device(1)!.bar(2).outsideWindows)
        var auto = host(f, window(0x7800_0000, 0x1000_0000), PCIHostOptions(.automatic))
        check(auto.enumerate() == .success && auto.adopted)

        // A bridge pointing back at its own bus is not followed.
        rp[0x18] = 0x0005_0000
        check(h.enumerate() == .success && h.count == 1)

        let g = Fabric(), n = endpoint()
        g.root[8] = n; n.bar(0, 0x4000, wide: true)
        var fresh = host(g, window(0x1000_0000, 0x1000_0000), PCIHostOptions(.automatic))
        check(fresh.enumerate() == .success && !fresh.adopted && n.address(0) == 0x1000_0000)
    }

    static func phy() {
        let m = PHYModel()
        var p = PCIeQMPPHY(compatible: keep("qcom,glymur-qmp-gen4x2-pcie-phy"), regs: m.regs, resources: m.board, clock: slowClock())!
        check(PCIeQMPPHY(compatible: keep("qcom,other"), regs: m.regs, resources: m.board, clock: slowClock()) == nil)
        check(PCIeQMPPHY(.gen5x4, regs: m.regs, resources: m.board, clock: slowClock()) == nil)
        check(p.setMode(0, flipped: false) == .success && p.setMode(1, flipped: false) == .unsupported)
        check(p.setMode(7, flipped: false) == .invalidArgument && p.setMode(0, flipped: true) == .unsupported)
        check(p.powerOn() == .success && p.isOn && p.inherited)
        check(!m.board.log.contains("reset:phy=1"), "firmware setup kept")
        check(m.board.order("pd:=1", "sup:vdda-phy=1") && m.board.order("reset:phy_nocsr=1", "clk:pipe=1"))
        check(m.board.order("clk:pipe=1", "reset:phy_nocsr=0") && m.board.log.contains("rate:rchng=100000000"))
        check(p.powerOff() == .success && m.held && m.board.on == ["pd:"])
        check(p.powerOn() == .success && !m.held)

        let g = PHYModel(gen5: true)
        var q = g.driver(.gen5x4)
        check(q.layout.laneCount == 4 && q.adopt() == .success && !g.board.log.contains { $0.hasPrefix("reset") })

        let cold = PHYModel(gen5: true, configured: false)
        var c = cold.driver(.gen5x4)
        check(c.adopt() == .notReady && cold.board.on.isEmpty)
        check(c.powerOn() == .unsupported && c.step == .inspect && cold.board.on.isEmpty)
        var c2 = cold.driver(.gen5x4, [PCIePHYWrite(0x8010, 0x5a), PCIePHYWrite(0xd004, 0x11)])
        check(c2.powerOn() == .success && !c2.inherited && cold.regs[0x8010] == 0x5a && cold.regs[0xd004] == 0x11)
        check(cold.board.order("reset:phy=1", "reset:phy=0") && cold.regs[0x9064] == 3)
        check(c2.powerOff() == .success && cold.board.on.isEmpty)
        check(c2.powerOn() == .success && !c2.inherited)

        let stuck = PHYModel(configured: false)
        stuck.broken = true
        var s = stuck.driver(.gen4x2, [PCIePHYWrite(0x1000, 1)])
        check(s.powerOn() == .timedOut && s.step == .calibrate && s.lastError == 0x80 && stuck.board.on.isEmpty)
        check(stuck.regs[0x1444] == 0)
        stuck.broken = false
        check(s.powerOn() == .success)

        let bad = PHYModel()
        bad.board.failing = "clk:pipe"
        var b = bad.driver(.gen4x2)
        check(b.powerOn() == .fault && b.step == .pipe && name(b.failedResource) == "pipe" && bad.board.on == ["pd:"])
    }

    static func translation() {
        check(PCIeStreamTable.hash(0x100) == 0x15 && PCIeStreamTable.hash(0xab) == 0x58)
        let parf = Block(0x3000)
        var pr = parf
        parf[0x2c00] = 1
        let map = PCIHostIDMap(cells([0, 9, 0x1400, 1, 0x109, 9, 0x1401, 1, 0x200, 9, 0x1402, 2]))!
        check(!PCIeStreamTable.isLinear(map) && PCIeStreamTable.isLinear(PCIHostIDMap(cells([0, 9, 0x40000, 0x10000]))!))
        check(PCIeStreamTable.load(map, &pr) == .success && parf[0x2c00] == 0)
        check(parf[0x2000 + 42 * 4] == 0x0109_012b && parf[0x2000 + 43 * 4] >> 16 == 0x200)
        check(PCIeStreamTable.lookup(0x200, &pr) == 2 && PCIeStreamTable.lookup(0x201, &pr) == 3 && PCIeStreamTable.lookup(0x300, &pr) == nil)
        let many = PCIHostIDMap(cells([0x100, 9, 0, 200]))!
        check(PCIeStreamTable.load(many, &pr) == .success)
        check((0..<200).allSatisfy { PCIeStreamTable.lookup(UInt16(0x100 + $0), &pr) == UInt8($0) })
        check(PCIeStreamTable.load(PCIHostIDMap(cells([0, 9, 0, 0x10000]))!, &pr) == .invalidArgument)
        check(PCIeStreamTable.load(PCIHostIDMap(cells([0, 9, 0, 200, 0x400, 9, 0, 100]))!, &pr) == .exhausted)

        let m = RCModel()
        var a = PCIeATU(m.atu)
        check(a.detect() == .success && a.outbound == 8 && a.inbound == 8 && a.alignment == 4096)
        check(a.program(1, .memory, base: 0xffff_0000, target: 0x1000_0000, length: 0x20000) == .success)
        check(m.atu[0x200] == 1 << 13 && m.atu[0x210] == 0xffff && m.atu[0x220] == 1 && m.atu[0x204] == 0x8800_0000)
        check(a.region(1)?.length == 0x20000 && a.region(1)?.target == 0x1000_0000)
        check(a.program(1, .memory, base: 0x100, target: 0, length: 0x1000) == .invalidArgument)
        check(a.program(8, .memory, base: 0, target: 0, length: 0x1000) == .exhausted)
        check(a.map(PCIHostWindow(.memory, bus: 0x8000_0000, cpu: 0x8_8000_0000, length: 0x1000), from: 0, inbound: true) == 1)
        check(m.atu.wide(0x108) == 0x8000_0000 && m.atu.wide(0x114) == 0x8_8000_0000 && m.atu[0x104] == 1 << 31)
        check(a.map(PCIHostWindow(.memory, bus: 0, cpu: 0xff_ffff_0000, length: 0x20000), from: 7) == nil && a.region(7) == nil)

        let dbi = Block(0x1000)
        dbi.onWrite = { o, v, old in if o >= 0x828 && (o - 0x828) % 12 == 8 { dbi[o] = old & ~v } }
        var rx = PCIeMSIReceiver(dbi: dbi, target: 0x7a10_0000, groups: 2)!
        check(dbi[0x820] == 0x7a10_0000 && dbi[0x828] == .max && dbi[0x838] == .max)
        check(rx.allocate() == 0 && rx.allocate(4) == 4 && rx.allocate(3) == nil && dbi[0x82c] == 0xffff_ff0e)
        check(rx.allocate(32) == 32 && rx.allocate(32) == nil)
        check(rx.message(5) == MSIMessage(address: 0x7a10_0000, data: 5) && rx.message(64) == nil)
        dbi[0x830] = 0x21; dbi[0x83c] = 2
        check(rx.setMasked(line: 5, true) == .success && rx.nextPending(group: 1) == 33)
        var got: [UInt32] = []
        rx.poll { got.append($0) }
        check(got == [0] && dbi[0x830] == 0x20)
        _ = rx.setMasked(line: 5, false)
        check(rx.nextPending() == 5 && rx.nextPending() == nil)
        rx.free(4, 4)
        check(rx.allocate(4) == 4 && rx.setMasked(line: 64, true) == .invalidArgument)
    }

    static func rootComplex() {
        check(PCIeQcomHost<Block, Board, PCIeNoPHY, MockClock>.supports(keep("qcom,glymur-pcie")))
        let m = RCModel()
        let pm = PHYModel(gen5: true)
        var s = m.setup()
        s.endpointPower = { _, on in endpointLog.append(on); return DriverStatus.success.rawValue }
        s.globalInterrupt = true
        var rc = PCIeQcomHost(parf: m.parf, dbi: m.dbi, atu: m.atu, config: m.cfg, resources: m.board, port: m.port,
                              phy: pm.driver(.gen5x4), clock: slowClock(), setup: s)!
        check(rc.read(PCIeLocation(1), 0) == .max)
        check(rc.start() == .success && rc.step == .up && rc.version == 0x3630_302a && pm.board.on.contains("clk:pipe"))
        check(endpointLog == [true] && m.port.log == ["pin:reset=1", "pin:reset=0"])
        check(m.board.order("pd:=1", "sup:vddpe-3v3=1") && m.board.order("clk:noc_aggr=1", "reset:pci=1"))
        check(m.board.order("reset:link_down=1", "reset:pci=0") && m.board.log.contains("rate:aux=19200000"))
        check(m.parf[0] == 0 && m.parf[0x20] == 0 && m.parf[0x174] == 0x10 && m.parf[0x1a8] == 1 << 31)
        check(m.parf.wide(0x634) == 0x7a00_1000 && m.parf.wide(0x358) == 0x8000_0000_0000_0000 && m.parf[0x22c] == 0x7f80_0002)
        check(m.root[0x710] == 0x0007_0020 && m.root[0x80c] == 0x20100 && m.root[0x8bc] & 1 == 0)
        check(m.root[0x7c] & 0x400 == 0 && m.root[0x84] == 1 << 18 && m.root[0x18] == 0xff0100)
        check(m.eq == [0: 0x155a1, 1: 0x155a1, 2: 0x155a1] && m.root[0x8a8] == 0x0c00_0060)
        check(m.root[0x154] == 0x5555_3412 && m.root[0x188] == 0x6655_5555 && m.root[0x1c4] == 0x4444_4444)
        check(m.atu[0x200] == 2 && m.atu.wide(0x208) == 0x7a20_0000 && m.atu[0x404] == 0, "only I/O needs translation")
        check(rc.link()?.width == 4 && rc.poll())
        m.port.pins["wake"] = true
        check(rc.wakeRequested() == true)

        var h = rc.makeHost(storage: storage(8))
        check(h.enumerate() == .success && h.count == 2 && m.ep.address(0) == 0x7a30_0000)
        check(h.streamID(1)?.id == 0x50100 && h.msiID(1)?.id == 0xd0100 && h.descriptor(1)!.location == 0x50100)
        check(rc.read(PCIeLocation(1, 1), 0) == .max && rc.read(PCIeLocation(0, 1), 0) == .max)
        var rx = rc.msiReceiver()!
        let v = rx.allocate()!
        check(PCIeMSI.enable(&h.config, PCIeLocation(1), rx.message(v)!) == .success && m.ep[0x54] == 0x7a10_0000)

        var dma = MockDMA()
        let ssd = SSD(dma)
        ssd.disk[1024] = 0x77
        var rep = PCIeNVMeReport()
        var disk = PCIeNVMe.attach(&h, 1, clock: slowClock(), dma: &dma, report: &rep) { r in
            check(r == MMIORange(base: 0x7a30_0000, length: 0x4000)); return ssd
        }!
        let out = bytes(512)
        check(disk.read(2, into: out) == .success && out[0] == 0x77 && m.ep.command & 6 == 6)

        m.parf[0x224] = 2; m.root[0x80] = 0
        check(rc.read(PCIeLocation(1), 0) == .max && !rc.poll() && rc.step == .lost && m.parf[0] & (1 << 26) != 0)
        check(rc.stop() == .success && m.board.on.isEmpty && endpointLog == [true, false] && m.port.pins["reset"] == true)
        check(!pm.board.on.contains("clk:pipe"))

        // Legacy pin, deeper bus, speed cap, translated window, table.
        let n = RCModel()
        n.board.known.insert("pin:perst")
        let sw = bridge(5)
        n.root.children[0] = sw; sw.children[0] = n.ep
        var t = n.setup()
        t.maxSpeed = 4
        t.windows = PCIHostWindows()
        t.windows.add(PCIHostWindow(.memory, bus: 0x4000_0000, cpu: 0x7a30_0000, length: 0x100_0000))
        t.iommuMap = PCIHostIDMap(cells([0x100, 9, 0x10, 1, 0x200, 9, 0x11, 1]))!
        var r2 = n.host(t, legacy: true)
        check(r2.start() == .success && n.board.log.contains("pin:perst=0"))
        check(n.root[0xa0] & 0xf == 4 && n.root[0xb80] == 0x2478_3210 && n.root[0xb84] == 0x1d04_3f3f && n.eq.count == 2)
        var pr = n.parf
        check(PCIeStreamTable.lookup(0x200, &pr) == 1)
        var h2 = r2.makeHost(storage: storage(8))
        check(h2.enumerate() == .success && h2.count == 3 && n.types.contains(5))
        check(n.ep.address(0) == 0x4000_0000 && h2.device(2)!.bar(0).cpu == 0x7a30_0000)

        let dead = RCModel()
        dead.trains = false
        var r3 = dead.host()
        check(r3.start() == .timedOut && r3.step == .train && r3.lastError & 0x3f == 2)
        check(dead.board.on.isEmpty && dead.port.pins["reset"] == true && dead.parf[0x1b0] & 0x100 == 0)
        check(rendered { r3.write(&$0) }.contains("status=timeout"))
        dead.trains = true
        check(r3.start() == .success, "retry after failure")

        let f = RCModel()
        f.board.failing = "clk:bus_slave"
        var r4 = f.host()
        check(r4.start() == .fault && r4.step == .clocks && name(r4.failedResource) == "bus_slave" && f.board.on.isEmpty)
        let g = RCModel()
        g.regions = 0
        var r5 = g.host()
        check(r5.start() == .unsupported && r5.step == .translation && g.root[0x8bc] & 1 == 0)
        let cold = PHYModel(configured: false)
        var r6 = PCIeQcomHost(parf: g.parf, dbi: g.dbi, atu: g.atu, config: g.cfg, resources: g.board, port: g.port,
                              phy: cold.driver(.gen4x2), clock: slowClock(), setup: g.setup())!
        check(r6.start() == .unsupported && r6.step == .phy && g.board.on.isEmpty)
        var bad = g.setup(); bad.lanes = 3
        check(RCModel.Host(parf: g.parf, dbi: g.dbi, atu: g.atu, config: g.cfg, resources: g.board, phy: PCIeNoPHY(),
                           clock: slowClock(), setup: bad) == nil)
    }

    static func adoptLink() {
        // Firmware moved everything to 0x7_a000_0000 and uses ECAM.
        let m = RCModel()
        let base: UInt64 = 0x7_a000_0000
        m.firmware(dbiAt: base)
        m.atu[0] = 4; m.atu[4] = 0x9000_0000
        m.atu[8] = 0xa010_0000; m.atu[0xc] = 7; m.atu[0x10] = 0xa01f_ffff
        let ecam = Block(2 << 20)
        ecam.onRead = { o in o < 1 << 20 ? .max : m.fabric.read32(bus: 1, device: UInt8((o >> 15) & 31), function: UInt8((o >> 12) & 7), offset: UInt16(o & 0xfff)) }
        ecam.onWrite = { o, v, _ in m.fabric.write32(v, bus: 1, device: UInt8((o >> 15) & 31), function: UInt8((o >> 12) & 7), offset: UInt16(o & 0xfff)) }
        var rc = m.host()
        check(rc.open() == .notReady && rc.step == .relocate && rc.liveDBI == base && m.board.on.isEmpty)
        check(m.port.log.isEmpty, "a live link is not reset")
        let map: (MMIORange) -> Block? = { r in
            if r.base == base + 0x1000 { return m.atu }
            guard r.base == base else { return nil }
            return r.length > 0x1000 ? ecam : m.dbi
        }
        check(rc.open(map: map) == .success && rc.adopted)
        var h = rc.makeHost(storage: storage(4))
        check(h.enumerate() == .success && h.adopted && h.count == 2 && h.device(1)!.bar(0).cpu == 0x7a00_0000)
        check(m.root.writes.isEmpty && m.ep.writes.isEmpty && m.port.log.isEmpty)
        check(!m.board.log.contains { $0.hasPrefix("reset") })
        check(rc.stop() == .success && m.board.on.isEmpty && m.parf[0x1b0] == 0x111)

        // Native ECAM decoding without a region.
        m.atu[4] = 0
        check(rc.adopt(map: map) == .unsupported)
        m.parf[0x380] = 0xa000_0000; m.parf[0x384] = 7
        check(rc.adopt(map: map) == .success && rc.read(PCIeLocation(1), 0) == 0x0010_1b36)

        // A known ECAM address needs neither PARF hints nor the ATU.
        m.parf[0x380] = 0; m.parf[0x384] = 0; m.parf[0x350] = 0x7a00_0000; m.parf[0x354] = 0
        m.parf[0x224] = 2
        var known = m.setup(); known.firmwareECAM = base
        var r4 = m.host(known)
        check(r4.adopt(map: { $0.length > 0x1000 || $0.base == base ? map($0) : nil }) == .success)
        check(r4.read(PCIeLocation(1), 0) == 0x0010_1b36 && r4.poll(), "stale event ignored")

        // Fixed window at the usual address.
        let n = RCModel()
        n.firmware(dbiAt: n.dbiBase)
        n.atu[0] = 4; n.atu[4] = 1 << 31; n.atu[8] = 0x7a10_0000; n.atu[0x10] = 0x7a10_ffff; n.atu[0x14] = 0x0100_0000
        var r2 = n.host()
        check(r2.adopt() == .success && r2.read(PCIeLocation(1), 0) == 0x0010_1b36)

        let off = RCModel()
        var r3 = off.host()
        check(r3.adopt() == .notReady && r3.step == .inspect)
        check(r3.open() == .success && !r3.adopted)
    }

    static func nvme() {
        check(NVMeCommand.createQueue(1, entries: 0, completion: true, 0).cdw10 == 1)
        check(NVMeCommand.createQueue(1, entries: -5, completion: true, 0).cdw10 == 1)
        check(NVMeCommand.createQueue(1, entries: 70000, completion: false, 0).cdw10 == 1)
        check(NVMeCommand.createQueue(1, entries: 65536, completion: false, 0).cdw10 == 0xffff_0001)
        var w = StorageWindow(BigDisk(), writable: true)!
        check(w.read(0, into: bytes(8192)) == .success && w.write(0, from: keep([UInt8](repeating: 0, count: 4096))) == .success)
        check(w.device.calls == 2)
        check(NVMeQueue(id: 9, entries: 4, sq: dma(4096), cq: dma(4096), stride: 1 << 62) == nil)
        var cmd = NVMeCommand(2)
        check(!cmd.attach(dma(8192, at: 0xffff_ffff_ffff_f000), bytes: 8192, list: dma(4096)))

        typealias Disk = PCIeNVMe<SSD, MockClock, CachedDMA>
        var d = CachedDMA()
        let ssd = SSD(d)
        ssd.ns = 3; ssd.nlbaf = 20; ssd.flbas = 0x21; ssd.mdts = 2
        for i in 0..<ssd.disk.count { ssd.disk[i] = UInt8(truncatingIfNeeded: i / 512 + i) }
        var rep = PCIeNVMeReport()
        var o = PCIeNVMeOptions(); o.interruptVector = 2
        var disk = Disk.open(regs: ssd, clock: slowClock(), dma: &d, options: o, report: &rep)!
        check(rep.step == .ready && disk.namespace == 3 && disk.geometry.readOnly && disk.geometry.maxBlocks == 32)
        check(ssd.log == [6, 6, 6, 9, 5, 1] && ssd.cqFlags == 0x2_0003 && name(disk.model) == "TEST")
        let out = bytes(100 * 512)
        check(disk.read(5, into: out) == .success && array(out) == Array(ssd.disk[2560..<(2560 + 51200)]))
        check(d.toDev > 0 && d.toCPU > 0)
        check(disk.write(0, from: keep([UInt8](repeating: 1, count: 512))) == .denied && disk.flush() == .success)
        check(!ssd.log.contains(0) && disk.health()?.milliC == 26_850)
        check(disk.read(500, into: out) == .invalidArgument)
        check(disk.close() == .success && d.inner.live.isEmpty && !disk.isAlive && disk.close() == .success)
        check(disk.read(0, into: bytes(512)) == .fault)

        var e = CachedDMA()
        let s2 = SSD(e)
        s2.r[4] = 0x800 // only the I/O command set list
        s2.r[0x14] = 1; s2.r[0x1c] = 1
        var rw = Disk.open(regs: s2, clock: slowClock(), dma: &e, options: PCIeNVMeOptions(writable: true), report: &rep)!
        let data = (0..<16384).map { UInt8(truncatingIfNeeded: $0 * 7) }
        check(rw.write(8, from: keep(data)) == .success && Array(s2.disk[4096..<20480]) == data && rw.flush() == .success)
        s2.mute = true
        check(rw.read(0, into: bytes(512)) == .timedOut && !rw.isAlive)
        check(rw.close() == .success && e.inner.live.isEmpty)

        func attempt(_ f: (SSD, CachedDMA) -> Void, _ o: PCIeNVMeOptions = PCIeNVMeOptions()) -> (PCIeNVMeReport, SSD, Int) {
            var m = CachedDMA()
            let s = SSD(m)
            f(s, m)
            var r = PCIeNVMeReport()
            if var k = Disk.open(regs: s, clock: slowClock(), dma: &m, options: o, report: &r) {
                check(k.geometry.readOnly); k.close()
            }
            return (r, s, m.inner.live.count)
        }
        var (r, s, live) = attempt { s, _ in s.failQueues = true }
        check(r.step == .queues && r.status == .fault && r.raw == 0x101 && live == 0 && s.r[0x14]! & 1 == 0)
        (r, s, live) = attempt { s, _ in s.ns = 0 }
        check(r.step == .namespace && r.status == .notReady && live == 0)
        (r, s, live) = attempt { s, _ in s.r[0] = .max; s.r[4] = .max }
        check(r.step == .capabilities && r.raw == .max && live == 0)
        (r, s, live) = attempt { s, _ in s.r[4] = 0x2c }
        check(r.step == .capabilities && live == 0, "doorbells outside the BAR")
        (r, s, live) = attempt { _, m in m.inner.limit = 30000 }
        check(r.status == .exhausted && live == 0)
        (r, s, live) = attempt { s, _ in s.r[0x14] = 1; s.r[0x1c] = 1; s.stuck = true }
        check(r.step == .disable && r.status == .timedOut && r.raw == 1)
        (r, s, live) = attempt { s, _ in s.failQueues = true; s.stuck = true }
        check(r.memoryBusy && live == 2, "memory kept while the controller runs")
        (r, s, live) = attempt({ s, _ in s.attrs = 1 }, PCIeNVMeOptions(writable: true))
        check(r.step == .ready)

        // Attach through an adopted function whose size is unknown.
        let f = Fabric(), rp = bridge(), fn = endpoint()
        f.root[0] = rp; rp.children[0] = fn
        rp[0x18] = 0x10100; rp[0x20] = 0x1000_1000
        fn.bar(0, 0x4000, wide: true); fn[0x10] = 0x1000_4004; fn[0x44] = 3
        fn.hook = { o, _ in if o == 0x44 { fn[0x10] = 4 } } // leaving D3hot resets the BAR
        fn.bar(2, 0x1000); fn[0x18] = 0x1000_5000 // crowds BAR0's assumed extent
        var h = host(f, PCIHostWindows(), PCIHostOptions(.adopt))
        check(h.enumerate() == .success && h.device(1)!.bar(0).bound == 0x1000)
        var md = MockDMA()
        let s3 = SSD(md)
        check(PCIeNVMe.attach(&h, 0, clock: slowClock(), dma: &md, report: &rep) { _ in s3 } == nil && rep.step == .attach)
        s3.failQueues = true
        check(PCIeNVMe.attach(&h, 1, clock: slowClock(), dma: &md, report: &rep) { _ in s3 } == nil && fn.command & 4 == 0)
        s3.failQueues = false
        let a = PCIeNVMe.attach(&h, 1, clock: slowClock(), dma: &md, report: &rep) { r in check(r.length == 0x4000); return s3 }
        check(a != nil && fn[0x44] & 3 == 0 && rp.command & 6 == 6 && fn[0x10] == 0x1000_4004)
    }
}
