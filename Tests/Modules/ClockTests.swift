import SwiftOSDriverCore
import SwiftOSFirmware

// MARK: - Simulated hardware

func number(_ s: Substring) -> UInt64 { s.hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16)! : UInt64(s)! }

/// A clock controller whose status bits follow its enable bits.
final class ClockSim: RegisterAccess {
    var apertureByteCount: UInt64
    var words: [UInt64: UInt32] = [:]
    var writes = 0
    var touched: Set<UInt64> = []
    var branches: [UInt64: (UInt64, UInt32)] = [:]
    var roots: Set<UInt64> = []
    var plls: [UInt64: (UInt64, UInt32)?] = [:]
    var domains: [UInt64: (UInt64, UInt32)] = [:]
    var status: [UInt64: UInt64] = [:]
    var stuck: Set<UInt64> = []
    var records: [[Substring]] = []

    init(_ text: String, size: UInt64 = 0x200000) {
        apertureByteCount = size
        records = text.split(separator: "\n").map { $0.split(separator: " ") }
        for r in records {
            switch r[0] {
            case "branch": branches[number(r[3])] = (number(r[4]), 1 << UInt32(number(r[5])))
            case "root": roots.insert(number(r[3]))
            case "phy": words[number(r[3])] = 2
            case "pll":
                let vote: (UInt64, UInt32)? = r[4] == "-" ? nil : (number(r[4]), 1 << UInt32(number(r[5])))
                plls[number(r[3])] = .some(vote)
            case "domain":
                let reg = number(r[3]), bit = UInt32(1) << UInt32(number(r[6]))
                domains[reg] = (number(r[5]), bit)
                status[number(r[4])] = reg
                words[number(r[5]), default: 0] |= bit
            default: break
            }
        }
    }
    convenience init(_ t: ClockTable) { self.init(string(t.text), size: t.aperture) }

    subscript(_ o: UInt64) -> UInt32 {
        get { words[o] ?? 0 }
        set { words[o] = newValue }
    }

    func read32(_ o: UInt64) -> UInt32 {
        precondition(o + 4 <= apertureByteCount && o % 4 == 0, "read at \(o)")
        touched.insert(o)
        var v = self[o]
        let held = stuck.contains(o)
        if let (e, b) = branches[o] {
            v &= 0x0fff_ffff
            if self[e] & b == 0 || held { v |= 1 << 31 }
        } else if roots.contains(o) {
            v &= 0x7fff_fffe
            if held { v |= self[o] & 1 }
            if v & 2 == 0 || held { v |= 1 << 31 }
        } else if let vote = plls[o] {
            v &= 0x7fff_dfff
            let run = vote.map { self[$0.0] & $0.1 != 0 } ?? (self[o + 4] & 1 != 0)
            if run && !held { v |= 1 << 31 }
            if v & (1 << 14) != 0 && !held { v |= 1 << 13 }
        } else if let d = status[o] ?? (domains[o - min(o, 4)] != nil && o >= 4 ? o - 4 : nil), let (c, b) = domains[d] {
            let on = self[c] & b == 0 && !stuck.contains(d)
            if o == d + 4 { v = (v & ~0x18000) | (on ? 1 << 16 : 1 << 15) }
            else { v = on ? v | 1 << 31 : v & 0x7fff_ffff }
        }
        return v
    }

    func write32(_ v: UInt32, _ o: UInt64) {
        precondition(o + 4 <= apertureByteCount && o % 4 == 0, "write at \(o)")
        touched.insert(o)
        writes += 1
        words[o] = v
    }
    func barrier() {}
    func relax() {}

    func preset(_ id: Int) {
        for r in records where r.count > 1 && r[1] == Substring(String(id)) && r[0] == "branch" {
            words[number(r[4]), default: 0] |= 1 << UInt32(number(r[5]))
        }
    }
    func presetDomain(_ id: Int) {
        for r in records where r[0] == "domain" && r[1] == Substring(String(id)) {
            words[number(r[5]), default: 0] &= ~(1 << UInt32(number(r[6])))
        }
    }
    func pll(_ o: UInt64, _ hz: UInt64) {
        self[o + 0x10] = UInt32(hz / 19_200_000)
        self[o + 0x14] = UInt32(((hz % 19_200_000) << 16) / 19_200_000)
        self[o + 0x18] = 1 << 25 | 1 << 10
    }
}

func gccSim() -> ClockSim {
    let s = ClockSim(GlymurClocks.gcc)
    for (o, hz) in [(0x0, 600_000_000), (0x1000, 1_066_000_000), (0x4000, 806_000_000), (0x5000, 933_000_000),
                    (0x7000, 500_000_000), (0x8000, 710_666_667), (0x9000, 808_000_000), (0xe000, 600_000_000)] as [(UInt64, UInt64)] {
        s.pll(o, hz)
    }
    return s
}

typealias Block = ClockBlock<ClockSim, MockClock>

func load(_ t: ClockTable, _ s: ClockSim, _ p: ClockPolicy = .safe) -> Block {
    var a = arena(t.storage)
    guard let b = Block(table: t, regs: s, clock: MockClock(), arena: &a, policy: p) else { fatalError("cannot load \(t.name)") }
    return b
}

func load(_ text: String, _ s: ClockSim, _ p: ClockPolicy = .safe) -> Block {
    var a = arena(), line = 0
    guard let b = Block(text: keep(text), name: "test", regs: s, clock: MockClock(), arena: &a, policy: p, line: &line)
    else { fatalError("cannot load line \(line)") }
    return b
}

/// Pin controller registers, or a clock controller behind the same type.
final class PinSim: RegisterAccess {
    var apertureByteCount: UInt64 = 0x100000
    var words: [UInt64: UInt32] = [:]
    var touched: Set<UInt64> = []
    var inner: ClockSim?
    init(_ inner: ClockSim? = nil) { self.inner = inner; if let inner { apertureByteCount = inner.apertureByteCount } }
    subscript(_ o: UInt64) -> UInt32 {
        get { words[o] ?? 0 }
        set { words[o] = newValue }
    }
    func read32(_ o: UInt64) -> UInt32 {
        if let inner { return inner.read32(o) }
        touched.insert(o)
        let v = self[o]
        if o & 0xfff == 4 && self[o - 4] & (1 << 9) != 0 { return v | (v >> 1) & 1 }
        return v
    }
    func write32(_ v: UInt32, _ o: UInt64) { if let inner { return inner.write32(v, o) }; touched.insert(o); words[o] = v }
    func barrier() {}
    func relax() {}
}

// MARK: - RPMh fixtures

func commandDB(_ tables: [(Int, [(String, Int, [UInt8])])]) -> CommandDatabase {
    var head = le32(1) + le32(0x0c03_30db), body: [UInt8] = []
    for (id, entries) in tables {
        let start = body.count, data = start + entries.count * 24
        var aux: [UInt8] = []
        for (n, address, a) in entries {
            let name = Array(n.utf8)
            body += name + [UInt8](repeating: 0, count: 16 - name.count) + le32(address) + le16(a.count) + le16(aux.count)
            aux += a
        }
        body += aux
        head += le16(id) + le16(start) + le16(data) + le16(entries.count) + le16(0x100) + [UInt8](repeating: 0, count: 6)
    }
    return CommandDatabase(keep(head + [UInt8](repeating: 0, count: 144 - head.count) + body))!
}

final class FakeRPMh: RPMhTransport {
    var state: [UInt32: UInt32] = [:]
    var sent: [RPMhCommand] = []
    var batches: [[RPMhCommand]] = []
    var readable = true
    var fail = false
    func submit(_ c: UnsafeBufferPointer<RPMhCommand>) -> DriverStatus {
        if fail { return .timedOut }
        batches.append(Array(c))
        for x in c { sent.append(x); state[x.address] = x.data }
        return .success
    }
    func read(_ a: UInt32) -> UInt32? { readable ? state[a] ?? 0 : nil }
    subscript(_ a: UInt32) -> UInt32? { state[a] }
}

func corners(_ c: Int...) -> [UInt8] { c.flatMap { le16($0) } + le32(0) }
func bcm(_ unit: Int, _ width: Int, _ group: Int) -> [UInt8] { le32(unit) + le16(width) + [UInt8(group), 0] }

let testDB = commandDB([
    (3, [("cx.lvl", 0x30000, corners(0, 16, 64, 128, 256, 384)), ("gfx.lvl", 0x30010, corners(0, 16, 64, 128, 256, 384)),
         ("mmcx.lvl", 0x30020, corners(0, 16, 64, 128, 256, 384)), ("mx.lvl", 0x30030, corners(0, 16, 64, 256, 416)),
         ("mss.lvl", 0x30040, corners(0)), ("xo.lvl", 0x30050, corners(0, 32, 128))]),
    (4, [("C4A_E0", 0x44000, []), ("C7A_E0", 0x44100, []), ("L1B_E0", 0x40100, []), ("L2B_E0", 0x40200, []),
         ("L12B_E0", 0x40300, [2, 0, 0, 0]), ("B1B_E0", 0x40400, []), ("S1F_E0", 0x40500, []), ("vrm.cx", 0x40500, []),
         ("S2F_E0", 0x40600, [])]),
    (5, [("MC0", 0x50000, bcm(14_000_000, 48, 0)), ("ACV", 0x50004, bcm(1, 0, 1)), ("SH0", 0x50008, bcm(2_000_000, 64, 2)),
         ("SH1", 0x5000c, bcm(2_000_000, 64, 2)), ("SN0", 0x50010, bcm(1_000_000, 32, 3)), ("SN4", 0x50014, bcm(1_000_000, 32, 4)),
         ("SN5", 0x50018, bcm(1_000_000, 32, 4)), ("SN6", 0x5001c, bcm(1_000_000, 32, 5)), ("MM0", 0x50020, bcm(1_000_000, 32, 6)),
         ("MM1", 0x50024, bcm(1_000_000, 32, 6)), ("CN0", 0x50028, bcm(100_000, 4, 7)), ("QUP0", 0x5002c, bcm(20, 4, 8)),
         ("CN1", 0x50030, bcm(100_000, 4, 9))]),
])

func rpmh(_ t: FakeRPMh, _ p: ClockPolicy = .safe, readBack: Bool = true) -> GlymurRPMh<FakeRPMh> {
    var a = arena(GlymurRPMh<FakeRPMh>.storage)
    return GlymurRPMh(transport: t, database: testDB, arena: &a, policy: p, readBack: readBack)!
}

let allBlocks: [GlymurClockBlock] = (0..<8).map { GlymurClockBlock(rawValue: $0)! }
func sim(_ b: GlymurClockBlock) -> ClockSim { b == .gcc ? gccSim() : ClockSim(GlymurClocks.table(b)) }

// MARK: - Tables

func testTables() {
    var total = 0
    for b in allBlocks {
        let t = GlymurClocks.table(b), s = sim(b)
        check(GlymurClocks.block(compatible: Bytes.view(t.compatible)) == b)
        var a = arena(t.storage)
        guard var c = Block(table: t, regs: s, clock: MockClock(), arena: &a) else { fatalError("cannot load \(t.name)") }
        total += a.used
        check(s.touched.isEmpty, "construction touches no register")
        c.survey(includeOff: true) { _ in }
        check(s.writes == 0)

        for id in 0..<c.idLimit where c.kind(id) != .absent {
            let name = string(c.clockName(id))
            var n = 0
            while let hz = c.tableRate(id, n) {
                n += 1
                let got = c.setRate(clock: id, hertz: hz)
                if got == nil && c.fault.status == .denied { continue }
                check(got == hz, "\(name) asked \(hz) got \(got ?? 0)")
                check(c.rate(clock: id) == hz, "\(name) reads \(c.rate(clock: id) ?? 0) for \(hz)")
            }
            check(c.enable(clock: id) == .success, name)
            check(c.isEnabled(clock: id) == true, name)
            check(c.disable(clock: id) == .success, name)
        }
        for id in 0..<c.resetLimit where c.isAsserted(id) != nil {
            let r = c.setReset(id, asserted: true)
            check(r == .success || r == .denied)
            check(c.isAsserted(id) == (r == .success))
            check(c.setReset(id, asserted: false) == .success && c.isAsserted(id) == false)
        }
        for id in 0..<c.domainLimit where c.isPowered(domain: id) != nil {
            check(c.setPowered(domain: id, true) == .success, string(c.domainName(id)))
            check(c.setPowered(domain: id, false) == .success)
        }
        check(c.enable(clock: c.idLimit) == .invalidArgument && c.enable(clock: .max) == .invalidArgument)
        check(c.setReset(.max, asserted: true) == .invalidArgument && c.setPowered(domain: .max, true) == .invalidArgument)
        check(c.rate(clock: .max) == nil && c.setRate(clock: .max, hertz: 1) == nil)
    }
    check(total < GlymurClockSet<ClockSim, MockClock>.storage)
    check(GlymurClocks.block(compatible: keep("qcom,other")) == nil)
    check(GlymurClocks.crystalHertz == 38_400_000 && GlymurClocks.referenceHertz == 19_200_000)

    let c = load(GlymurClocks.gcc, gccSim())
    check(c.clockCount > 400 && c.domainLimit == 27 && c.resetLimit == 129)
    for w in 0..<3 {
        for e in 0..<8 {
            let ids = GlymurClocks.serialClocks(wrapper: w, engine: e)!
            check(string(c.clockName(ids.master)) == "gcc_qupv3_wrap_\(w)_m_ahb_clk")
            check(string(c.clockName(ids.slave)) == "gcc_qupv3_wrap_\(w)_s_ahb_clk")
            check(string(c.clockName(ids.engine)) == "gcc_qupv3_wrap\(w)_s\(e)_clk")
        }
    }
    check(GlymurClocks.serialClocks(wrapper: 3, engine: 0) == nil)
    check(c.find("gcc_qupv3_wrap0_s0_clk") == 201 && c.clockRegister(202) == 0x28014)
}

func testMalformed() {
    let bad = [
        "nonsense 1 a 0x0", "branch 1 a 0x2 0x0 0 - -", "branch 1 a 0x0 0x0 32 - -", "branch 1 a 0x0 0x0 0 - z",
        "branch 1 a 0x0 0x0 0 - - extra", "branch 5000 a 0x0 0x0 0 - -", "branch 1 a 0x0 0x0 0 7 -",
        "branch 1 a 0x0 0x0 0 2 -\nbranch 2 b 0x4 0x4 0 1 -", "branch 1 a 0x0 0x0 0 i3 -",
        "branch 1 a 0x0 0x0 0 - -\nbranch 1 b 0x4 0x4 0 - -", "map 0=i0\nroot 1 r 0x0 0 0 - -",
        "in 0 100\nmap 0=i0\nrates 100:1:1\nroot 1 r 0x0 0 0 0 -", "in 0 100\nmap 0=i0\nrates 100:0:1:1:300\nroot 1 r 0x0 8 0 0 -",
        "rates 200:0:1 100:0:1", "rates 200:0", "map", "div 1 d 0x0 30 4 - -", "pll 1 p 0x0 - 0 - - v",
        "pll 1 p 0x0 - 0 - 3 -", "domain 0 d 0x0 0x0 0x0 0 0x22f 0 c", "reset 1 0x0 0 -\nreset 1 0x4 0 -",
        "in 0 99999999999999999999", "vco 0 1", "branch 1 a 0x300000 0x0 0 - -",
    ]
    for text in bad {
        var a = arena(), line = 0
        let s = ClockSim("")
        check(Block(text: keep(text), name: "bad", regs: s, clock: MockClock(), arena: &a, line: &line) == nil, text)
        check(line != 0, text)
    }
    var small = arena(512)
    check(Block(table: GlymurClocks.gcc, regs: gccSim(), clock: MockClock(), arena: &small) == nil)
    var a = arena()
    check(Block(table: GlymurClocks.gcc, regs: ClockSim("", size: 0x1000), clock: MockClock(), arena: &a) == nil)
}

// MARK: - Controller

func testBranches() {
    let s = gccSim()
    var c = load(GlymurClocks.gcc, s)
    // Voted enable shared by two users.
    check(c.enable(clock: 265) == .success && s[0x62020] == 1 << 9)
    check(c.enable(clock: 265) == .success && c.users(265) == 2)
    check(c.disable(clock: 265) == .success && s[0x62020] == 1 << 9)
    check(c.disable(clock: 265) == .success && s[0x62020] == 0)
    check(c.disable(clock: 265) == .success)

    // A branch that never starts is rolled back and explained.
    s.stuck = [0x28004]
    check(c.enable(clock: 201) == .timedOut)
    check(c.fault.step == .branch && c.fault.id == 201 && c.fault.register == 0x28004 && c.fault.value >> 31 == 1)
    check(s[0x62020] == 0 && c.users(202) == 0 && c.users(201) == 0)
    check(rendered { c.describe(into: &$0) }.contains("clock-fault"))

    // Hardware gating, skip, and delay all excuse a missing status.
    s.stuck = [0xc542c, 0x88030, 0x77034]
    s[0xc542c] = 2
    check(c.enable(clock: 265) == .success)
    check(c.enable(clock: 110) == .success)
    check(c.enable(clock: 287) == .success)
    s[0xc5430] = 0
    s.stuck = [0xc5430]
    check(c.enable(clock: 266) == .timedOut)

    // Memory retention bits and the PHY mux.
    check(c.enable(clock: 113) == .success)
    check(s[0x88050] & 0x6000 == 0x6000 && s[0x881a4] & 3 == 0)
    check(c.rate(clock: 113) == nil)
    check(c.setInputRate(20, hertz: 250_000_000) && c.rate(clock: 113) == 250_000_000)
    s[0x88060] = 1
    check(c.rate(clock: 115) == 125_000_000)
    check(c.disable(clock: 113) == .success && s[0x881a4] & 3 == 2)
    check(!c.setInputRate(99, hertz: 1))

    // Mux.
    check(c.setParent(clock: 339, input: 6) == .success && s[0x2b0b8] == 3)
    check(c.setParent(clock: 339, parent: 340) == .success && s[0x2b0b8] == 0 && c.parent(of: 326) == 340)
    check(c.setParent(clock: 339, input: 40) == .invalidArgument)

    // Resets.
    check(c.setReset(51, asserted: true) == .success && s[0x28000] == 1)
    check(c.setReset(51, asserted: false) == .success && s[0x28000] == 0)
    check(c.setReset(94, asserted: true) == .success && s[0x600c0] == 2)
}

func testGenerators() {
    let s = gccSim()
    var c = load(GlymurClocks.gcc, s)
    check(c.rate(clock: 0) == 600_000_000 && c.rate(clock: 1) == 300_000_000)
    check(c.setRate(clock: 0, hertz: 700_000_000) == nil)

    // An idle generator holds its settings until enabled.
    check(c.setRate(clock: 201, hertz: 7_000_000) == 7_372_800)
    check(s.writes == 0 && c.rate(clock: 201) == 7_372_800 && c.parent(of: 202) == 1)
    check(c.enable(clock: 201) == .success)
    check(s[0x28018] == 0x2601 && s[0x2801c] == 384)
    check(s[0x28020] == UInt32(~(15625 - 384) & 0xffff) && s[0x28024] == UInt32(~15625 & 0xffff))
    check(s[0x28014] & 2 == 0 && s[0x62040] == 1 && c.rate(clock: 201) == 7_372_800)

    // Live retune moves between sources.
    check(c.setRate(clock: 201, hertz: 100_000_000) == 100_000_000 && s[0x28018] == 0x10b)
    check(c.parent(of: 202) == 0 && c.users(1) == 0 && c.users(0) == 1)
    check(c.setRate(clock: 201, hertz: 900_000_000) == 120_000_000)
    check(c.disable(clock: 201) == .success)
    check(s[0x28018] == 0 && s[0x62040] == 0 && c.rate(clock: 201) == 120_000_000)
    check(c.enable(clock: 201) == .success && s[0x28018] == 0x109)

    // Rounding down, and the divider between branch and generator.
    check(c.setRate(clock: 273, hertz: 60_000_000) == 50_000_000)
    check(c.setRate(clock: 273, hertz: 201_999_975) == 202_000_000)
    check(c.setRate(clock: 273, hertz: 1000) == nil)
    s[0x2828c] = 3
    check(c.setRate(clock: 205, hertz: 25_000_000) == 25_000_000 && c.rate(clock: 196) == 100_000_000)
    check(c.tunableRate(205, 0) == 1_843_200 && c.tunableRate(201, 0) == 7_372_800)
    check(c.tunableRate(201, 99) == nil && c.tunableRate(265, 0) == nil)
    check(c.setRate(clock: 265, hertz: 1000) == nil && c.setRate(clock: 201, hertz: 0) == nil)

    // A generator that will not start.
    check(c.setRate(clock: 308, hertz: 200_000_000) == 200_000_000)
    s.stuck = [0x3f04c]
    check(c.enable(clock: 308) == .timedOut && c.fault.step == .rootStart && s[0x3f04c] & 2 == 0)
    check(c.users(0) == 1)

    // A PLL that will not lock.
    let t = gccSim()
    var d = load(GlymurClocks.gcc, t)
    t.stuck = [0]
    check(d.setRate(clock: 308, hertz: 200_000_000) == 200_000_000)
    check(d.enable(clock: 308) == .timedOut && d.fault.step == .pllLock && t[0x62040] == 0)
}

func slot(_ s: ClockSim, _ root: UInt64, _ i: UInt64, _ cfg: UInt32, _ m: UInt32 = 0, _ n: UInt32 = 0) {
    s[root + 0x1c + i * 4] = cfg | (n > 0 ? 0x2000 : 0)
    if n > 0 { s[root + 0x5c + i * 4] = m; s[root + 0x9c + i * 4] = ~(n - m) & 0xffff }
}

func testSlots() {
    let s = gccSim()
    var c = load(GlymurClocks.gcc, s)
    let r: UInt64 = 0x28014
    check(!c.hasSlots(clock: 201) && c.slot(clock: 201) == nil)
    s[r + 0x14] = 1 | 1 << 1
    slot(s, r, 0, 0x601, 384, 15625)
    slot(s, r, 1, 0x601, 768, 15625)
    slot(s, r, 2, 0x1)
    slot(s, r, 3, 0x601, 8, 75)
    slot(s, r, 4, 0x10b)
    for i in 5..<8 { slot(s, r, UInt64(i), 0x401) }
    check(c.hasSlots(clock: 201) && c.rate(clock: 201) == 14_745_600 && c.tunableRate(201, 0) == nil)
    check(c.slotRate(clock: 201, slot: 2) == 19_200_000 && c.slotRate(clock: 201, slot: 8) == nil)
    check(c.slot(clock: 201) == ClockSlot(slot: 1, hertz: 14_745_600))
    check(c.chooseSlot(clock: 201, hertz: 19_200_000) == ClockSlot(slot: 2, hertz: 19_200_000))
    check(c.setRate(clock: 201, hertz: 30_000_000) == 32_000_000 && c.slot(clock: 201)?.slot == 3)
    check(c.chooseSlot(clock: 201, hertz: 2_000_000_000)?.slot == 5)
    check(c.selectSlot(clock: 201, slot: 2) == .success && c.rate(clock: 201) == 19_200_000)
    check(c.selectSlot(clock: 201, slot: 9) == .invalidArgument)
    check(c.setParent(clock: 201, parent: 0) == .denied)
    // Every PLL the slots use runs, and the generator itself is untouched.
    check(c.enable(clock: 201) == .success && s[0x62040] == 3)
    check(!s.touched.contains(r + 4) && s[r + 4] == 0)
    check(c.disable(clock: 201) == .success && s[0x62040] == 0)

    s[0x287a0 + 0x14] = 1
    s[0x2828c] = 1
    slot(s, 0x287a0, 1, 0x10b)
    check(c.slotRate(clock: 205, slot: 1) == 50_000_000)
    check(c.chooseSlot(clock: 205, hertz: 40_000_000) == ClockSlot(slot: 1, hertz: 50_000_000))

    let e = MockRegs(0x1000)
    var w = ClockSlotWindow(e, slot: 2)
    w.write32(0, 0x7c); w.write32(5, 0x48)
    check(e[0x7c] == 2 && e[0x48] == 5)
}

func testPolicy() {
    let s = gccSim()
    s.preset(265); s.preset(308); s.presetDomain(7)
    s[0x3f050] = 0x105; s[0x62040] = 1
    var c = load(GlymurClocks.gcc, s)
    var seen: [String: Bool] = [:]
    c.survey { e in seen[string(e.name)] = e.kept }
    check(seen["gcc_qupv3_wrap_0_m_ahb_clk"] == true && seen["gcc_pcie_4_gdsc"] == true && seen["gcc_gpll0"] == true)
    check(seen["gcc_qupv3_wrap_0_s_ahb_clk"] == nil && s.writes == 0)
    let text = rendered { c.describe(into: &$0) }
    check(text.contains("gcc_usb30_prim_master_clk on branch hz=200000000") && text.contains("domain 7 gcc_pcie_4_gdsc on"))
    check(c.adopt() >= 5 && s.writes == 0)

    for id: UInt32 in [265, 308] {
        check(c.enable(clock: id) == .success && c.disable(clock: id) == .success && c.isEnabled(clock: id) == true)
    }
    check(c.setRate(clock: 308, hertz: 66_666_667) == 200_000_000 && s[0x3f050] == 0x105)
    check(c.setRate(clock: 308, hertz: 240_000_000) == 240_000_000 && s[0x3f050] == 0x104)
    check(c.setPowered(domain: 7, true) == .success && c.setPowered(domain: 7, false) == .success)
    check(c.isPowered(domain: 7) == true)

    // Critical and out-of-band clocks.
    check(c.enable(clock: 43) == .success && c.disable(clock: 43) == .success && s[0x27008] & 1 == 1)
    for id: UInt32 in [180, 181, 182, 183, 185, 187, 189, 191, 192] {
        check(c.enable(clock: id) == .success && c.disable(clock: id) == .success && c.isEnabled(clock: id) == true)
    }
    check(c.setRate(clock: 187, hertz: 100_000_000) == nil && c.fault.status == .denied)
    check(c.setParent(clock: 184, parent: 0) == .denied)
    check(c.setReset(54, asserted: true) == .denied && s[0xe7000] == 0)

    var p = load(GlymurClocks.gcc, s, .permissive)
    check(p.enable(clock: 265) == .success && p.disable(clock: 265) == .success && p.isEnabled(clock: 265) == false)
    check(p.setPowered(domain: 7, true) == .success && p.setPowered(domain: 7, false) == .success)
    check(p.isPowered(domain: 7) == false)
    check(p.setReset(54, asserted: true) == .success)
}

func testDomains() {
    let s = gccSim()
    var c = load(GlymurClocks.gcc, s)
    check(c.setPowered(domain: 7, true) == .success && s[0x6214c] & (1 << 10) == 0)
    check(s[0x88004] & 0xff_f800 == 0x22f << 12 | 1 << 11)
    check(c.setPowered(domain: 7, true) == .success && c.setPowered(domain: 7, false) == .success && c.isPowered(domain: 7) == true)
    check(c.setPowered(domain: 7, false) == .success && c.isPowered(domain: 7) == false)
    // Retention domains stay powered.
    check(c.setPowered(domain: 16, true) == .success && c.setPowered(domain: 16, false) == .success && c.isPowered(domain: 16) == true)
    s.stuck = [0x77008]
    check(c.setPowered(domain: 13, true) == .timedOut && c.fault.step == .domainOn && s[0x77008] & 1 == 1)
    check(c.setHardwareControl(domain: 7, true) == .unsupported)

    let d = ClockSim(GlymurClocks.dispcc)
    var disp = load(GlymurClocks.dispcc, d)
    check(disp.setPowered(domain: 0, true) == .success && d[0x9000] & 3 == 2)
    check(disp.setPowered(domain: 0, false) == .success && d[0x9000] & 3 == 1)

    let m = ClockSim(GlymurClocks.camcc)
    var cam = load(GlymurClocks.camcc, m)
    check(cam.setHardwareControl(domain: 0, true) == .notReady)
    check(cam.setPowered(domain: 0, true) == .success && cam.isPowered(domain: 4) == true)
    check(cam.setHardwareControl(domain: 0, true) == .success && m[0x10004] & 2 == 2)
    check(cam.setHardwareControl(domain: 0, false) == .success && m[0x10004] & 2 == 0)
    check(cam.setPowered(domain: 1, true) == .success && cam.setPowered(domain: 0, false) == .success)
    check(cam.isPowered(domain: 4) == true && cam.isPowered(domain: 0) == false)
    check(cam.setPowered(domain: 1, false) == .success && cam.isPowered(domain: 4) == false)
    m.stuck = [0x11004]
    check(cam.setPowered(domain: 1, true) == .timedOut && cam.isPowered(domain: 4) == false)

    let g = ClockSim(GlymurClocks.gxclkctl)
    var gx = load(GlymurClocks.gxclkctl, g)
    check(gx.setPowered(domain: 0, true) == .success && g.writes == 0)
    g.presetDomain(0)
    check(gx.setPowered(domain: 0, false) == .success && gx.isPowered(domain: 0) == false)
    g.presetDomain(0)
    check(gx.forceOff(domain: 0) == .success && gx.isPowered(domain: 0) == false)
    check(c.forceOff(domain: 13) == .success)
}

func testSecondary() {
    var a = arena()
    var set = GlymurClockSet<ClockSim, MockClock>(clock: MockClock(), arena: &a)!
    let g = gccSim(), u = ClockSim(GlymurClocks.gpucc), t = ClockSim(GlymurClocks.tcsr)
    check(set.add(.gpucc, regs: u) == .notReady)
    check(set.add(.gcc, regs: g) == .success && set.add(.gpucc, regs: u) == .success && set.add(.tcsr, regs: t) == .success)
    check(g[0x71004] & 1 == 1 && u[0x93a4] & 1 == 1 && u[0x9008] & 1 == 1)
    let gpu = set.handle(.gpucc)!
    // The GPU block reaches through to the global PLL.
    check(gpu.setRate(clock: 3, hertz: 200_000_000) == 200_000_000 && gpu.enable(clock: 3) == .success)
    check(g[0x62038] & 1 == 1 && g[0x62040] & 1 == 1 && u[0x9478] == 0x505)
    check(gpu.disable(clock: 3) == .success && g[0x62038] == 0 && g[0x62040] == 0)

    // Tunable PLL behind a generator.
    check(gpu.setRate(clock: 16, hertz: 700_000_000) == 700_000_000)
    check(u[0x10] >> 16 == 0x44 && u[0x20] == 0x25c400e7 && u[0] & (1 << 14) == 0)
    check(abs(Int(gpu.rate(clock: 23)!) - 1_400_000_000) < 1000)
    check(gpu.enable(clock: 16) == .success && u[4] == 1 && u[0] & 5 == 5 && u[0x18] & 7 == 7)
    check(gpu.setRate(clock: 16, hertz: 750_000_000) == 750_000_000)
    u.stuck = [0]
    check(gpu.setRate(clock: 16, hertz: 725_000_000) == nil && set.block(.gpucc)!.pointee.fault.step == .pllLatch)
    u.stuck = []
    check(gpu.disable(clock: 16) == .success && u[4] == 0 && u[0] & 1 == 0)
    check(gpu.setPowered(domain: 0, true) == .success && gpu.isPowered(domain: 0) == true)
    check(gpu.setReset(0, asserted: true) == .success && gpu.isAsserted(0) == true)
    // Only the listed reference clock registers are ever read.
    let tcsr = set.block(.tcsr)!
    check(t.touched.isEmpty)
    check(rendered { set.describe(into: &$0) }.contains("clocks gpucc"))
    tcsr.pointee.adopt()
    tcsr.pointee.survey(includeOff: true) { _ in }
    for i: UInt32 in 0..<13 { check(tcsr.pointee.enable(clock: i) == .success && tcsr.pointee.disable(clock: i) == .success) }
    check(t.touched == [0x60, 0x48, 0x4c, 0x54, 0x58, 0x6c, 0x70, 0x74, 0x88, 0x64, 0x68, 0x44, 0x5c])

    // Display link and pixel clocks.
    let d = ClockSim(GlymurClocks.dispcc)
    check(set.add(.dispcc, regs: d) == .success)
    let disp = set.block(.dispcc)!
    check(disp.pointee.setParent(clock: 19, input: 2) == .success && d[0x81ec] == 0x100)
    check(disp.pointee.setParent(clock: 25, input: 3) == .success && d[0x8208] == 0x200)
    check(disp.pointee.setRate(clock: 24, hertz: 154_260_000) == nil)
    check(disp.pointee.setRate(clock: 18, hertz: 270_000_000) == 270_000_000)
    let px = disp.pointee.setRate(clock: 24, hertz: 154_260_000)!
    check(abs(Int(px) - 154_260_000) < 100 && disp.pointee.rate(clock: 24) == px && d[0x8208] == 0x2201)
    check(disp.pointee.setRate(clock: 8, hertz: 4_800_000) == 4_800_000 && d[0x8184] == 7)
    check(disp.pointee.setRate(clock: 10, hertz: 2_400_000) == 2_400_000 && d[0x8198] == 1)
    check(disp.pointee.setRate(clock: 70, hertz: 417_000_000) == 417_000_000 && disp.pointee.enable(clock: 70) == .success)
    check(d[0x8154] == 1 << 20 | 0x105)

    // Integer PLL in the camera block.
    let m = ClockSim(GlymurClocks.camcc)
    var cam = load(GlymurClocks.camcc, m)
    check(cam.rate(clock: 82) == 960_000_000 && cam.enable(clock: 82) == .success)
    check(m[0x2010] == 0x32 && m[0x201c] == 0x12000000 && m[0x2014] & 7 == 7 && m[0x2000] & 7 == 7)
}

// MARK: - Pins

func testPins() {
    check(GlymurPins.pin(named: keep("gpio67")) == 67 && GlymurPins.pin(named: keep("gpio250")) == nil)
    check(GlymurPins.pin(named: keep("gpio")) == nil && GlymurPins.pin(named: keep("sdc2_clk")) == nil)
    check(GlymurPins.function(pin: 0, named: "gpio") == 0 && GlymurPins.function(pin: 0, named: "qup0_se0") == 1)
    check(GlymurPins.function(pin: 0, named: "ibi_i3c") == 2 && GlymurPins.function(pin: 0, named: "qup1_se6") == nil)
    check(GlymurPins.function(pin: 192, named: "egpio") == 11 && GlymurPins.function(pin: 192, named: "-") == nil)
    check(GlymurPins.function(pin: 300, named: "gpio") == nil && GlymurPins.functionName(pin: 192, index: 1) == nil)
    check(GlymurPins.wakeLine(pin: 67) == 132 && GlymurPins.wakeLine(pin: 3) == 115 && GlymurPins.wakeLine(pin: 1) == nil)
    var functions = 0
    for pin: UInt32 in 0..<GlymurPins.count {
        check(GlymurPins.function(pin: pin, named: "gpio") == 0)
        for i: UInt32 in 1..<16 {
            if let n = GlymurPins.functionName(pin: pin, index: i) {
                check(GlymurPins.function(pin: pin, named: n)! <= i, "pin \(pin) \(string(n))")
                functions += 1
            }
        }
    }
    check(functions > 400)

    let r = PinSim()
    var t = TLMM.glymur(regs: r, reserved: keep(be32(4) + be32(4)), interruptStorage: storage(4))!
    check(t.lineCount == 250)
    check(t.applyGlymur(pin: keep("gpio1"), function: keep("qup0_se0"), bias: .up, milliamps: 6) == .success)
    check(r[0x1000] == 3 | 1 << 2 | 2 << 6)
    check(t.applyGlymur(pin: keep("gpio1"), function: keep("nope")) == .invalidArgument)
    check(t.applyGlymur(pin: keep("gpio5"), function: keep("gpio")) == .denied && !r.touched.contains(0x5000))
    check(t.apply(pin: 1, milliamps: 5) == .invalidArgument && t.apply(pin: 1, function: 16) == .invalidArgument)
    check(t.drive(line: 1, high: true) == .success && r[0x1000] == 3 | 2 << 6 | 1 << 9 && r[0x1004] == 2)
    check(t.read(line: 1) == true && t.apply(pin: 1, input: true) == .success && r[0x1000] & (1 << 9) == 0)
    check(t.control(pin: 1) == 3 | 2 << 6 && t.control(pin: 4) == nil)

    // Pins shared with the audio island.
    let o: UInt64 = 192 * 0x1000
    r[o] = 1 << 11
    check(t.selectFunction(pin: 192, function: 0) == .success && r[o] == 3 << 11)
    check(t.selectFunction(pin: 192, function: 11) == .success && r[o] == 1 << 11)
    check(t.applyGlymur(pin: keep("gpio192"), function: keep("gpio")) == .success && r[o] == 3 << 11)
    check(t.applyGlymur(pin: keep("gpio192"), function: keep("egpio")) == .success && r[o] == 1 << 11)
    check(t.selectFunction(pin: 2, function: 11) == .success && r[0x2000] == 11 << 2)

    check(t.configureInterrupt(line: 3, trigger: .edgeFalling, enabled: true) == .success)
    check(r[0x3008] == 3 << 5 | 1 << 4 | 2 << 2 | 3)
    r[0x300c] = 1
    check(t.nextPending() == 3 && t.nextPending() == nil)

    check(t.applyGlymur(pin: keep("sdc2_clk"), bias: .up, milliamps: 16) == .success && r[0xff000] == 3 << 14 | 7 << 6)
    check(t.applyGlymur(pin: keep("ufs_reset")) == .invalidArgument)
}

// MARK: - RPMh

func testRSC() {
    let r = MockRegs()
    r[0] = 3 << 16 | 8 << 8
    r[0x0c] = 16 << 27
    var answer = true
    for i: UInt64 in 0..<2 { r[0xd00 + i * 672 + 0x28] = 1 }
    r.onWrite = { [unowned r] o, v in
        for i: UInt64 in 0..<2 where o == 0xd00 + i * 672 + 0x24 && v & (1 << 24) != 0 {
            let cmd = 0xd00 + i * 672 + 0x34
            if r[cmd] & (1 << 16) == 0 { if !answer { return }; r[cmd + 16] = 0x1234 }
            r[0xd04] |= 1 << UInt32(i)
        }
        if o == 0xd08 { r[0xd04] &= ~v }
    }
    let config = keep([2, 2, 0, 3, 1, 3, 3, 0].flatMap { be32($0) })
    check(GlymurRPMhNames.activeSets(config)! == (0, 2))
    check(GlymurRPMhNames.activeSets(keep([0, 3, 2, 2].flatMap { be32($0) }))! == (3, 2))
    check(GlymurRPMhNames.activeSets(keep(be32(0) + be32(3))) == nil)
    var c = RPMhController.glymur(regs: r, clock: MockClock(), config: config)!
    check(c.spareSet == 1 && c.read(0x40104) == 0x1234 && r[0xd34] == 0x108 && r[0xd38] == 0x40104)
    answer = false
    check(c.read(0x40104) == nil && c.readsFailed && c.read(0x40104) == nil)
    var cmd = RPMhCommand(0x40104, 1)
    check(withUnsafePointer(to: &cmd) { c.submit(UnsafeBufferPointer(start: $0, count: 1)) } == .success)
    check(r[0xd00 + 672 + 0x38] == 0x40104)
}

func testRPMh() {
    check(string(GlymurRPMhNames.domain(6)!) == "mmcx.lvl" && string(GlymurRPMhNames.domain(20)!) == "gmxc.lvl")
    check(GlymurRPMhNames.domain(14) == nil && string(RPMhNames.domain(17)!) == "ddr.lvl")
    check(GlymurRPMhNames.clockRate(0) == 19_200_000 && GlymurRPMhNames.clockRate(19) == 38_400_000)

    let t = FakeRPMh()
    var p = rpmh(t)
    // Shared rails are held high; accelerator rails follow their owner.
    check(p.setPerformanceLevel(domain: 0, level: 64) == .success && p.setPowered(domain: 0, true) == .success)
    check(t[0x30000] == 5 && p.level(domain: 1) == 384)
    check(p.setPowered(domain: 0, false) == .success && t[0x30000] == 5)
    check(p.setPowered(domain: 3, true) == .success && t[0x30010] == 2)
    check(p.setPerformanceLevel(domain: 3, level: 200) == .success && t[0x30010] == 4)
    check(p.setPerformanceLevel(domain: 3, level: 9999) == .success && t[0x30010] == 5)
    check(p.setPowered(domain: 3, false) == .success && t[0x30010] == 0 && p.isPowered(domain: 3) == false)
    check(p.setPowered(domain: 12, true) == .success && p.setPowered(domain: 14, true) == .invalidArgument)
    check(p.setPowered(domain: 4, true) == .invalidArgument)
    t.fail = true
    check(p.setPowered(domain: 3, true) == .timedOut && p.lastAddress == 0x30010 && p.isPowered(domain: 3) == false)
    t.fail = false

    var q = rpmh(FakeRPMh(), .permissive)
    check(q.setPerformanceLevel(domain: 6, level: 128) == .success && q.setPerformanceLevel(domain: 7, level: 256) == .success)
    check(q.setPowered(domain: 6, true) == .success && q.level(domain: 6) == 128)
    check(q.setPowered(domain: 7, true) == .success && q.level(domain: 6) == 256)
    check(q.setPowered(domain: 7, false) == .success && q.level(domain: 6) == 128)

    // Clocks.
    check(p.enable(clock: 0) == .success && t[0x30050] == 3 && p.disable(clock: 0) == .success && t[0x30050] == 3)
    check(p.enable(clock: 19) == .success && p.enable(clock: 20) == .success && t[0x44004] == 1)
    check(p.disable(clock: 19) == .success && t[0x44004] == 1 && p.disable(clock: 20) == .success && t[0x44004] == 0)
    t.state[0x44104] = 1
    check(p.enable(clock: 2) == .success && p.disable(clock: 2) == .success && t[0x44104] == 1)
    check(p.enable(clock: 6) == .invalidArgument && p.rate(clock: 19) == 38_400_000)

    // Regulators.
    let chip = keep("qcom,pmh0101-rpmh-regulators"), b = keep("B_E0")
    let f = GlymurRPMhNames.regulator(compatible: chip, node: keep("ldo1"))!
    check(f.kind == .lowLDO && string(f.supply) == "vdd-l1-l4-l10" && f.round(801_000) == 808_000 && f.round(3_000_000) == nil)
    check(f.mode(3) == 7 && f.mode(9) == nil)
    check(GlymurRPMhNames.regulator(compatible: keep("qcom,pm-rpmh-regulators"), node: keep("ldo1")) == nil)
    check(GlymurRPMhNames.regulator(compatible: keep("qcom,pm"), node: keep("ldo1")) == nil)
    let l1 = p.addRegulator(compatible: chip, pmic: b, node: keep("ldo1"), limits: RegulatorLimits(minimum: 800_000, maximum: 1_000_000), mode: 3)!
    check(p.addRegulator(compatible: chip, pmic: b, node: keep("ldo1"), limits: RegulatorLimits(minimum: 0, maximum: 0)) == l1)
    t.sent = []
    check(p.setEnabled(regulator: l1, true) == .success)
    check(t.sent == [RPMhCommand(0x40100, 800), RPMhCommand(0x40108, 7), RPMhCommand(0x40104, 1)])
    check(p.setVoltage(regulator: l1, minimumMicrovolts: 900_000, maximumMicrovolts: 950_000) == .success && t[0x40100] == 904)
    check(p.setVoltage(regulator: l1, minimumMicrovolts: 1_100_000, maximumMicrovolts: 1_200_000) == .invalidArgument)
    // No earlier vote does not prove the regulator was unused.
    check(p.setEnabled(regulator: l1, false) == .success && t[0x40104] == 1)
    let free = FakeRPMh()
    var loose = rpmh(free, .permissive)
    let l1free = loose.addRegulator(compatible: chip, pmic: b, node: keep("ldo1"), limits: RegulatorLimits(minimum: 800_000, maximum: 1_000_000))!
    check(loose.setEnabled(regulator: l1free, true) == .success && free[0x40104] == 1)
    check(loose.setEnabled(regulator: l1free, false) == .success && free[0x40104] == 0)

    t.state[0x40204] = 1; t.state[0x40200] = 3000
    let l2 = p.addRegulator(compatible: chip, pmic: b, node: keep("ldo2"), limits: RegulatorLimits(minimum: 2_800_000, maximum: 3_200_000))!
    check(p.setEnabled(regulator: l2, true) == .success && t[0x40200] == 3000)
    check(p.setVoltage(regulator: l2, minimumMicrovolts: 2_800_000, maximumMicrovolts: 3_200_000) == .success && t[0x40200] == 3000)
    check(p.setEnabled(regulator: l2, false) == .success && t[0x40204] == 1)

    let l12 = p.addRegulator(compatible: chip, pmic: b, node: keep("ldo12"), limits: RegulatorLimits(minimum: 904_000, maximum: 904_000))!
    check(p.setEnabled(regulator: l12, true) == .success && t[0x40300] == nil && t[0x40304] == 1)
    let cx = keep("qcom,pmcx0102-rpmh-regulators"), any = RegulatorLimits(minimum: 0, maximum: 0)
    check(p.addRegulator(compatible: cx, pmic: keep("F_E0"), node: keep("smps1"), limits: any) == nil)
    check(p.addRegulator(compatible: cx, pmic: keep("F_E0"), node: keep("smps2"), limits: any) != nil)
    check(p.addRegulator(compatible: chip, pmic: b, node: keep("ldo3"), limits: any) == nil && p.regulatorCount == 4)

    // Without readback nothing is switched off.
    let u = FakeRPMh()
    var blind = rpmh(u, readBack: false)
    let k = blind.addRegulator(compatible: chip, pmic: b, node: keep("bob1"), limits: RegulatorLimits(minimum: 3_000_000, maximum: 3_600_000))!
    check(blind.setEnabled(regulator: k, true) == .success && blind.setEnabled(regulator: k, false) == .success && u[0x40404] == 1)
    check(blind.hold(.qupMemory) == .success)
    check(blind.busVote("MC0")!.peak == 10_285 && blind.busVote("ACV")!.peak == 8 && blind.busVote("QUP0")!.peak == 0)

    // Buses.
    check(GlymurBusPath.find(from: keep("qcom,glymur-clk-virt"), 1, to: keep("qcom,glymur-clk-virt"), 4) == .qup1Core)
    check(GlymurBusPath.find(from: keep("qcom,glymur-hscnoc"), 5, to: keep("qcom,glymur-mc-virt"), 0) == .gpu)
    check(GlymurBusPath.find(from: keep("qcom,glymur-mmss-noc"), 5, to: keep("qcom,glymur-mc-virt"), 0) == .display)
    check(GlymurBusPath.find(from: keep("other"), 0, to: keep("qcom,glymur-mc-virt"), 0) == nil)
    check(GlymurBusPath(rawValue: UInt8(GlymurBusPath.count)) == nil && GlymurBusPath(rawValue: UInt8(GlymurBusPath.count - 1)) != nil)
    t.state[0x50000] = 1 << 29 | 100 << 14 | 200
    t.batches = []
    check(p.hold(.qup0Core) == .success && t[0x5002c] == 3 << 29 | 2500 << 14 | 2500)
    check(p.hold(.gpu) == .success)
    // 8 GB/s peak on a 48-byte wide manager in 14 MB units; the average is split over 12 channels.
    check(p.busVote("MC0")!.peak == 6857 && p.busVote("MC0")!.average == 285 && p.busVote("ACV")!.peak == 8)
    for batch in t.batches {
        check(batch.last!.data & 1 << 30 != 0 && batch.dropLast().allSatisfy { $0.data & 1 << 30 == 0 })
    }
    check(t.batches.contains { $0.count == 2 })
    check(p.release(.gpu) == .success && p.busVote("MC0")!.peak == 6857)
    check(rendered { p.describe(into: &$0) }.contains("bus MC0"))
    for i in 0..<GlymurBusPath.count {
        let path = GlymurBusPath(rawValue: UInt8(i))!
        check(q.hold(path) == .success && q.release(path) == .success)
    }
    check(q.busVote("MC0")!.peak == 0 && q.busVote("SN6")!.peak == 0)
    // A direct vote and a hold on one path do not cancel each other.
    let gpu = UInt32(GlymurBusPath.gpu.rawValue)
    check(q.hold(.gpu) == .success && q.vote(path: gpu, averageKBps: 0, peakKBps: 0) == .success && q.busVote("MC0")!.peak == 6857)
    check(q.vote(path: gpu, averageKBps: 0, peakKBps: 4_000_000) == .success && q.release(.gpu) == .success && q.busVote("MC0")!.peak == 3428)
    check(q.vote(path: gpu, averageKBps: 0, peakKBps: 0) == .success && q.busVote("MC0")!.peak == 0)
    check(p.vote(path: UInt32(GlymurBusPath.qup0Core.rawValue), averageKBps: 0, peakKBps: .max) == .success && p.busVote("QUP0")!.peak == 2500)
    check(GlymurBusPath.find(from: keep("qcom,glymur-nsp-noc"), 0, to: keep("qcom,glymur-mc-virt"), 1) == .compute)
    check(q.vote(path: 99, averageKBps: 1, peakKBps: 1) == .invalidArgument)
    check(q.vote(path: 0, averageKBps: .max, peakKBps: .max) == .success && q.busVote("QUP0")!.peak == 0x3fff)
    check(blind.holdFirmwareBuses() == .success && blind.busVote("QUP0")!.peak == 2500)
    check(p.busVote("SN2") == nil)

    // Fixes in the older helpers.
    check(testDB.regulator(pmic: b, node: keep("bob"))?.address == 0x40400)
    check(RPMhClock(RPMhResource(name: keep("x"), address: 0, auxiliary: keep([]), kind: .regulator)) == nil)
    let sup: UnsafeMutableBufferPointer<RPMhSupply> = storage(1)
    sup[0] = RPMhSupply(address: 0x40000, limits: RegulatorLimits(minimum: 9_000_000, maximum: 9_000_000))
    var old = RPMhRegulators(transport: t, supplies: sup)
    check(old.setEnabled(regulator: 0, true) == .invalidArgument)
    var bus = RPMhBus(RPMhResource(name: keep("x"), address: 0x50000, auxiliary: keep(bcm(1, 0xffff, 0))), linkWidth: 1)!
    check(bus.vote(.max) == 0x3fff)
    bus.unit = 0
    check(bus.vote(5) == 0)
}

// MARK: - Device tree builder

/// Compiles a small subset of device tree source into a flattened blob.
/// The text is the body of the root node. `label:` gives a node a phandle
/// and `&label` refers to it. Properties of a node precede its children.
struct TreeSource {
    var structure: [UInt8] = []
    var strings: [UInt8] = []
    var names: [String: Int] = [:]
    var labels: [String: Int] = [:]
    var tokens: [String] = []
    var at = 0

    init() {}

    init(_ source: String) {
        tokenize(Array(source))
        // Descending handles, so lookup has to sort them.
        for t in tokens where t.hasSuffix(":") { labels[String(t.dropLast())] = 0x400 - labels.count * 3 }
        begin("")
        body()
        end()
    }

    mutating func tokenize(_ c: [Character]) {
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch.isWhitespace { i += 1; continue }
            if ch == "\"" {
                var e = i + 1
                while c[e] != "\"" { e += 1 }
                tokens.append(String(c[i...e])); i = e + 1
            } else if "{}=;<>[]".contains(ch) {
                tokens.append(String(ch)); i += 1
            } else {
                var e = i
                while e < c.count && !c[e].isWhitespace && !"{}=;<>[]\"".contains(c[e]) { e += 1 }
                tokens.append(String(c[i..<e])); i = e
            }
        }
    }

    mutating func take() -> String { at += 1; return tokens[at - 1] }

    mutating func body() {
        var label: String?
        while at < tokens.count {
            let t = take()
            if t == "}" { return }
            if t == ";" { continue }
            if t.hasSuffix(":") { label = String(t.dropLast()); continue }
            switch take() {
            case "{":
                begin(t)
                if let l = label { property("phandle", be32(labels[l]!)) }
                label = nil
                body()
                end()
            case ";": property(t, [])
            case "=":
                var v: [UInt8] = []
                var x = take()
                while x != ";" {
                    if x.hasPrefix("\"") { v += Array(x.dropFirst().dropLast().utf8) + [0] }
                    else if x == "<" {
                        var y = take()
                        while y != ">" { v += be32(cell(y)); y = take() }
                    } else if x == "[" {
                        var y = take()
                        while y != "]" { v.append(UInt8(y, radix: 16)!); y = take() }
                    }
                    x = take()
                }
                property(t, v)
            default: fatalError("bad tree source near \(t)")
            }
        }
    }

    func cell(_ s: String) -> Int {
        if s.hasPrefix("&") {
            guard let h = labels[String(s.dropFirst())] else { fatalError("no label \(s)") }
            return h
        }
        let v = s.hasPrefix("0x") ? Int(s.dropFirst(2), radix: 16) : Int(s)
        guard let v else { fatalError("bad cell \(s)") }
        return v & 0xffff_ffff
    }

    mutating func pad() { while structure.count % 4 != 0 { structure.append(0) } }
    mutating func token(_ v: Int...) { for x in v { structure += be32(x) } }
    mutating func begin(_ n: String) { token(1); structure += Array(n.utf8) + [0]; pad() }
    mutating func end() { token(2) }
    mutating func property(_ n: String, _ v: [UInt8]) {
        if names[n] == nil { names[n] = strings.count; strings += Array(n.utf8) + [0] }
        token(3, v.count, names[n]!)
        structure += v
        pad()
    }

    var blob: [UInt8] {
        let s = structure + be32(9), total = 56 + s.count + strings.count
        let header = [0xd00d_feed, total, 56, 56 + s.count, 40, 17, 16, 0, strings.count, s.count]
        return header.flatMap { be32($0) } + [UInt8](repeating: 0, count: 16) + s + strings
    }
}

// MARK: - Resolver

func index(_ source: String) -> DeviceTreeIndex {
    var a = arena()
    return DeviceTreeIndex(DeviceTreeInventory(keep(TreeSource(source).blob))!, arena: &a)!
}

func find(_ t: DeviceTreeIndex, _ name: String) -> Int {
    (0..<t.count).first { string(t.name($0)) == name }!
}

final class FakePlatform: DeviceTreeResourcesPlatform {
    let tree: DeviceTreeIndex
    var log: [String] = []
    var pins: [UInt32: Bool] = [:]
    var failing: Set<String> = []
    init(_ t: DeviceTreeIndex) { tree = t }

    func n(_ i: Int) -> String { string(tree.name(i)) }
    func note(_ s: String) -> DriverStatus {
        if failing.contains(s) { return .fault }
        log.append(s); return .success
    }
    func take() -> [String] { defer { log = [] }; return log }
    func r(_ x: DeviceTreeResourcesRef) -> String { "\(n(x.provider)):\(x.id)" }
    func onoff(_ b: Bool) -> String { b ? "on" : "off" }

    func setClock(_ c: DeviceTreeResourcesRef, on: Bool) -> DriverStatus { note("clk \(r(c)) \(onoff(on))") }
    func clockRate(_ c: DeviceTreeResourcesRef) -> UInt64? { UInt64(c.id) * 1000 }
    func setClockRate(_ c: DeviceTreeResourcesRef, hertz: UInt64) -> UInt64? { note("rate \(r(c)) \(hertz)") == .success ? hertz : nil }
    func setClockParent(_ c: DeviceTreeResourcesRef, parent: DeviceTreeResourcesRef, input: Int?) -> DriverStatus {
        note("parent \(r(c)) \(r(parent)) \(input ?? -1)")
    }
    func clockSupplies(_ c: DeviceTreeResourcesRef) -> UnsafeRawBufferPointer { c.id == 9 ? keep("va vb") : Bytes.empty }
    func setReset(_ x: DeviceTreeResourcesRef, asserted: Bool) -> DriverStatus { note("rst \(r(x)) \(asserted ? 1 : 0)") }
    func setPowerDomain(_ d: DeviceTreeResourcesRef, on: Bool) -> DriverStatus { d.cells == 0 ? .unsupported : note("pd \(r(d)) \(onoff(on))") }
    func setPerformanceLevel(_ d: DeviceTreeResourcesRef, level: UInt32) -> DriverStatus { note("lvl \(r(d)) \(level)") }
    func dropIdleDomain(_ d: DeviceTreeResourcesRef) -> DriverStatus { note("idle \(r(d))") }
    func setRegulator(node: Int, limits: RegulatorLimits, on: Bool) -> DriverStatus { note("reg \(n(node)) \(onoff(on))") }
    func setRegulatorVoltage(node: Int, limits: RegulatorLimits, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        note("volt \(n(node)) \(minimumMicrovolts)-\(maximumMicrovolts)")
    }
    func regulatorParent(node: Int) -> UnsafeRawBufferPointer { n(node) == "ldo1" ? keep("vdd-l1") : Bytes.empty }
    func drivePin(_ p: DeviceTreeResourcesRef, high: Bool) -> DriverStatus {
        if n(p.provider) == "far" { return .unsupported }
        pins[p.id] = high
        return note("pin \(p.id) \(high ? 1 : 0)")
    }
    func readPin(_ p: DeviceTreeResourcesRef) -> Bool? { n(p.provider) == "far" ? nil : pins[p.id] ?? false }
    func configurePin(_ c: DeviceTreeResourcesPinConfig) -> DriverStatus {
        note("cfg \(n(c.provider)) \(string(c.pin)) \(string(c.function)) \(c.bias) \(c.milliamps) \(c.drive)")
    }
    func setBus(from: DeviceTreeResourcesRef, to: DeviceTreeResourcesRef, on: Bool) -> DriverStatus {
        from.id == 99 ? .unsupported : note("bus \(r(from)) \(r(to)) \(onoff(on))")
    }
    func delay(microseconds: UInt64) { log.append("wait \(microseconds)") }
}

let board = """
#address-cells = <2>; #size-cells = <2>;
xo: xo { compatible = "fixed-clock"; #clock-cells = <0>; clock-frequency = <38400000>; };
phy: phy { #clock-cells = <1>; };
idle: idle { #power-domain-cells = <0>; };
pd: pd {
    #power-domain-cells = <1>; power-domains = <&idle>;
    opp-table { low: low { opp-level = <64>; }; high: high { opp-level = <256>; }; };
};
cc: cc {
    #clock-cells = <1>; #reset-cells = <1>; #power-domain-cells = <1>;
    clocks = <&xo>, <0>, <&phy 1>;
    power-domains = <&pd 6>; required-opps = <&low>;
    va-supply = <&ldo2>; vb-supply = <&ldo3>;
};
gpio: gpio {
    compatible = "test,gpio"; #gpio-cells = <2>;
    active: active {
        mux { pins = "gpio1", "gpio2"; function = "i2c"; drive-strength = <4>; bias-pull-up = <2200>; };
        en { pins = "gpio3"; function = "gpio"; output-high; bias-disable; };
    };
    sleep: sleep { pins = "gpio1"; function = "gpio"; bias-pull-down; input-enable; };
    hold: hold { groups = "grp"; bias-bus-hold; output-low; };
};
far: far { #gpio-cells = <2>; };
noc: noc { #interconnect-cells = <2>; };
pmic {
    vdd-l1-supply = <&buck>;
    buck: buck { regulator-min-microvolt = <1200000>; regulator-max-microvolt = <1300000>; };
    ldo1: ldo1 { regulator-min-microvolt = <800000>; regulator-max-microvolt = <1000000>; };
    ldo2: ldo2 { regulator-min-microvolt = <900000>; regulator-max-microvolt = <900000>; };
    ldo3: ldo3 { regulator-always-on; };
    ldo4: ldo4 { status = "disabled"; };
};
sw: sw {
    compatible = "regulator-fixed"; gpio = <&gpio 20 0>; enable-active-high;
    regulator-min-microvolt = <3300000>; regulator-max-microvolt = <3300000>;
    startup-delay-us = <500>; vin-supply = <&ldo2>; pinctrl-0 = <&hold>; pinctrl-names = "default";
};
inv: inv { compatible = "regulator-fixed"; gpios = <&gpio 21 0>; };
boot: boot { compatible = "regulator-fixed"; gpio = <&gpio 22 0>; enable-active-high; regulator-boot-on; };
remote: remote { compatible = "regulator-fixed"; gpio = <&far 1 0>; regulator-boot-on; };
lost: lost { compatible = "regulator-fixed"; gpio = <&far 2 0>; };
loopa: loopa { vin-supply = <&loopb>; };
loopb: loopb { vin-supply = <&loopa>; };
table: table {
    a { opp-hz = <0 100000000>; required-opps = <&low>; };
    b { opp-hz = <0 200000000>; required-opps = <&high>; };
};
dev {
    clocks = <&cc 1>, <&xo>, <0>, <&cc 9>; clock-names = "core", "ref", "gap", "aux";
    assigned-clocks = <&cc 1>, <&cc 2>; assigned-clock-parents = <&phy 1>, <0>; assigned-clock-rates = <5000 0>;
    resets = <&cc 7>; reset-names = "core";
    power-domains = <&cc 3>, <&pd 2>; power-domain-names = "core", "aux";
    operating-points-v2 = <&table>;
    vdd-supply = <&ldo1>; vcc-supply = <&sw>;
    perst-gpios = <&gpio 10 1>; enable-gpio = <&gpio 11 0>; gpios = <&gpio 12 0>, <&gpio 13 1>;
    pinctrl-names = "default", "sleep"; pinctrl-0 = <&active &hold>; pinctrl-1 = <&sleep>;
    interconnects = <&noc 1 3 &noc 2 3>, <&noc 99 3 &noc 2 3>;
};
peer {
    clocks = <&cc 1>, <&cc 2>; power-domains = <&pd 6>; required-opps = <&high>;
    vdd-supply = <&ldo1>; a-supply = <&inv>; b-supply = <&boot>; c-supply = <&remote>;
    d-supply = <&lost>; e-supply = <&loopa>; f-supply = <&ldo4>; g-supply = <&ldo3>;
    assigned-clocks = <&cc 2>; assigned-clock-rates-u64 = <1 0>;
};
bad {
    clocks = <0x7777 1>; clock-names = "x"; resets = <&cc>; power-domains = <&cc>;
    vdd-supply = <0x7777>; x-gpios = <&gpio 1>;
    pinctrl-names = "default", "odd"; pinctrl-0 = <0x7777>; pinctrl-1 = [01 02];
};
empty { };
"""

func testResolver() {
    let t = index(board), p = FakePlatform(t)
    var a = arena(DeviceTreeResourcesHub<FakePlatform>.storage(devices: 8))
    let hub = DeviceTreeResourcesHub.make(tree: t, platform: p, arena: &a, devices: 8)!
    hub.pointee.autoBus = false
    let d = DeviceTreeResources(hub: hub, node: find(t, "dev"))!
    let q = DeviceTreeResources(hub: hub, node: find(t, "peer"))!
    check(DeviceTreeResources(hub: hub, node: 9999) == nil)

    // First use wakes the controller and applies assigned clocks.
    check(d.setClock("core", on: true) == .success)
    check(p.take() == ["lvl pd:6 64", "pd pd:6 on", "parent cc:1 phy:1 2", "rate cc:1 5000", "clk cc:1 on"])
    check(d.setClock("core", on: true) == .success && p.take().isEmpty)
    check(DeviceTreeResources(hub: hub, node: d.node)!.setClock("", on: true) == .success && p.take().isEmpty)
    check(d.clockCount == 4 && d.clock("aux")?.id == 9 && d.clockRate("core") == 1000)
    check(d.setClock("ref", on: true) == .success && d.clockRate("ref") == 38_400_000 && p.take().isEmpty)
    check(d.setClockRate("ref", hertz: 38_400_000) == 38_400_000)
    check(p.take() == ["lvl pd:6 64"])
    check(d.setClock("gap", on: true) == .unsupported && d.setClock("none", on: true) == .unsupported)
    check(d.setClock("aux", on: true) == .success && p.take() == ["reg ldo2 on", "reg ldo3 on", "clk cc:9 on"])
    check(d.setClock("aux", on: false) == .success && p.take() == ["clk cc:9 off", "reg ldo2 off"])
    p.failing = ["clk cc:9 on"]
    check(d.setClock("aux", on: true) == .fault && p.take() == ["reg ldo2 on", "reg ldo2 off"])
    check(hub.pointee.fault.id == 9 && rendered { hub.pointee.describe(into: &$0) }.contains("resource-fault"))
    p.failing = []

    check(q.applyAssignedClocks() == .success && p.take() == ["rate cc:2 4294967296"])
    p.failing = ["clk cc:2 on"]
    check(q.setAllClocks(on: true) == .fault && p.take() == ["clk cc:1 on", "clk cc:1 off"])
    p.failing = []
    check(q.setAllClocks(on: true) == .success && q.setAllClocks(on: false) == .success)
    check(p.take() == ["clk cc:1 on", "clk cc:2 on", "clk cc:2 off", "clk cc:1 off"])

    check(d.setReset("core", asserted: true) == .success && p.take() == ["rst cc:7 1"])
    check(d.setReset("other", asserted: true) == .unsupported)

    // Domains, their parents, and shared levels.
    check(d.setPowerDomain("core", on: true) == .success && p.take() == ["pd pd:6 on", "pd cc:3 on"])
    check(d.setClockRate("core", hertz: 150_000_000) == 150_000_000 && p.take() == ["lvl pd:6 256", "rate cc:1 150000000"])
    check(d.setClockRate("core", hertz: 50_000_000) == 50_000_000 && p.take() == ["rate cc:1 50000000"])
    check(q.setAllPowerDomains(on: true) == .success && p.take() == ["lvl pd:6 256", "pd pd:6 on"])
    check(d.setPowerDomain("core", on: false) == .success && p.take() == ["lvl pd:6 256", "pd cc:3 off", "pd pd:6 off"])
    check(q.setAllPowerDomains(on: false) == .success && p.take() == ["lvl pd:6 64", "pd pd:6 off"])
    check(d.setPowerDomain("aux", on: false) == .success && p.take() == ["idle pd:2"])
    check(d.setPerformanceLevel("aux", level: 100) == .success && p.take() == ["lvl pd:2 100"])
    p.failing = ["pd cc:3 on"]
    check(d.setPowerDomain("core", on: true) == .fault && p.take() == ["pd pd:6 on", "pd pd:6 off"])
    p.failing = []

    // Supplies.
    check(d.setSupply("vdd", on: true) == .success && p.take() == ["reg buck on", "reg ldo1 on"])
    check(q.setSupply("vdd", on: true) == .success && d.setSupply("vdd", on: false) == .success && p.take().isEmpty)
    check(q.setSupply("vdd", on: false) == .success && p.take() == ["reg ldo1 off", "reg buck off"])
    check(d.setSupplyVoltage("vdd", minimumMicrovolts: 700_000, maximumMicrovolts: 1_200_000) == .success)
    check(p.take() == ["volt ldo1 800000-1000000"])
    check(d.setSupplyVoltage("vdd", minimumMicrovolts: 1_100_000, maximumMicrovolts: 1_200_000) == .invalidArgument)
    check(d.supplyLimits("vdd") == RegulatorLimits(minimum: 800_000, maximum: 1_000_000))
    check(d.setSupply("vcc", on: true) == .success)
    check(p.take() == ["reg ldo2 on", "cfg gpio grp  hold 0 low", "pin 20 1", "wait 500"])
    check(d.setSupply("vcc", on: false) == .success && p.take() == ["pin 20 0", "reg ldo2 off"])
    p.pins[21] = true
    check(q.setSupply("a", on: true) == .success && q.setSupply("a", on: false) == .success && p.take() == ["pin 21 0", "pin 21 1"])
    check(q.setSupply("b", on: true) == .success && q.setSupply("b", on: false) == .success && p.take() == ["pin 22 1"])
    check(q.setSupply("c", on: true) == .success && q.setSupply("d", on: true) == .unsupported)
    check(q.setSupply("e", on: true) == .invalidArgument && q.setSupply("f", on: true) == .notReady)
    check(q.setSupply("g", on: true) == .success && q.setSupply("g", on: false) == .success && p.take().isEmpty)
    check(d.setSupply("none", on: true) == .unsupported)

    // Pins.
    check(d.setPin("perst", active: true) == .success && p.pins[10] == false && d.pin("perst") == true)
    check(d.setPin("enable", active: true) == .success && p.pins[11] == true)
    check(d.setPin("", index: 1, active: false) == .success && p.pins[13] == true && d.pin("", index: 1) == false)
    check(d.setPin("", active: true) == .success && p.pins[12] == true)
    check(d.setPin("none", active: true) == .unsupported && d.pin("none") == nil)
    check(t.resourceGPIO(d.node, named: "perst")!.activeLow)
    _ = p.take()
    check(d.selectPins("default") == .success)
    check(p.take() == ["cfg gpio gpio1 i2c up 4 keep", "cfg gpio gpio2 i2c up 4 keep", "cfg gpio gpio3 gpio none 0 high",
                       "cfg gpio grp  hold 0 low"])
    check(d.selectPins("sleep") == .success && p.take() == ["cfg gpio gpio1 gpio down 0 input"])
    check(d.selectPins("other") == .unsupported)

    check(d.setBuses(on: true) == .success && d.setBuses(on: true) == .success && p.take() == ["bus noc:1 noc:2 on"])
    check(d.setSupply("vdd", on: true) == .success && d.setPowerDomain("aux", on: true) == .success)
    _ = p.take()
    d.releaseAll()
    check(p.take() == ["clk cc:1 off", "reg ldo1 off", "reg buck off", "lvl pd:2 0", "pd pd:2 off", "bus noc:1 noc:2 off"])

    // Malformed descriptions.
    let b = DeviceTreeResources(hub: hub, node: find(t, "bad"))!
    check(b.setClock("x", on: true) == .invalidArgument && b.setReset("", asserted: true) == .invalidArgument)
    check(b.setPowerDomain("", on: true) == .invalidArgument && b.setSupply("vdd", on: true) == .invalidArgument)
    check(b.setPin("x", active: true) == .invalidArgument)
    check(b.selectPins("default") == .invalidArgument && b.selectPins("odd") == .invalidArgument)
    check(p.take().isEmpty)
    let e = DeviceTreeResources(hub: hub, node: find(t, "empty"))!
    check(e.setClock("", on: true) == .unsupported && e.setSupply("", on: true) == .unsupported && e.pin("") == nil)
    check(e.setAllClocks(on: true) == .success && e.applyAssignedClocks() == .success)

    var a2 = arena()
    let bare = DeviceTreeResourcesHub.make(tree: t, platform: DeviceTreeResourcesNone(), arena: &a2)!
    let n = DeviceTreeResources(hub: bare, node: d.node)!
    check(n.setClock("core", on: true) == .unsupported && n.setSupply("vdd", on: true) == .unsupported)
    var tiny = arena(64)
    check(DeviceTreeResourcesHub.make(tree: t, platform: p, arena: &tiny) == nil)
}

let glymurBoard = """
#address-cells = <2>; #size-cells = <2>;
rsc {
    compatible = "qcom,rpmh-rsc"; reg = <0 0x18900000 0 0x10000>, <0 0x18920000 0 0x10000>; reg-names = "drv-0", "drv-2";
    qcom,drv-id = <2>; qcom,tcs-offset = <0xd00>; qcom,tcs-config = <2 2 0 3 1 3 3 0>;
    rcc: rcc { compatible = "qcom,glymur-rpmh-clk"; #clock-cells = <1>; };
    rpd: rpd {
        compatible = "qcom,glymur-rpmhpd"; #power-domain-cells = <1>;
        opp-table { svs: svs { opp-level = <128>; }; };
    };
    regs {
        compatible = "qcom,pmh0101-rpmh-regulators"; qcom,pmic-id = "B_E0"; vdd-l1-l4-l10-supply = <&bob>;
        l1: ldo1 { regulator-min-microvolt = <880000>; regulator-max-microvolt = <920000>; regulator-initial-mode = <3>; };
        bob: bob1 { regulator-min-microvolt = <3008000>; regulator-max-microvolt = <3960000>; };
    };
};
gcc: gcc { compatible = "qcom,glymur-gcc"; reg = <0 0x100000 0 0x1f9000>; #clock-cells = <1>; #reset-cells = <1>; #power-domain-cells = <1>; power-domains = <&rpd 0>; };
tcsr: tcsr { compatible = "qcom,glymur-tcsr"; reg = <0 0x1fd5000 0 0x98>; #clock-cells = <1>; vdda-refgen4-0p9-supply = <&l1>; };
gpucc: gpucc { compatible = "qcom,glymur-gpucc"; reg = <0 0x3d90000 0 0x9800>; #clock-cells = <1>; #power-domain-cells = <1>; power-domains = <&rpd 8>; required-opps = <&svs>; };
gx: gx { compatible = "qcom,glymur-gxclkctl"; reg = <0 0x3d64000 0 0x403c>; #power-domain-cells = <1>; };
other: other { #clock-cells = <2>; };
virt: virt { compatible = "qcom,glymur-clk-virt"; #interconnect-cells = <2>; };
tlmm: tlmm {
    compatible = "qcom,glymur-tlmm"; reg = <0 0xf100000 0 0x1000000>; #gpio-cells = <2>; gpio-reserved-ranges = <4 4>;
    i2c0: i2c0 { mux { pins = "gpio0", "gpio1"; function = "qup0_se0"; }; config { pins = "gpio0", "gpio1"; drive-strength = <2>; bias-pull-up; }; };
};
kbd: kbd { compatible = "regulator-fixed"; gpio = <&tlmm 58 0>; enable-active-high; };
qup {
    clocks = <&gcc 265>, <&gcc 266>; clock-names = "m-ahb", "s-ahb";
    interconnects = <&virt 0 3 &virt 3 3>;
    i2c { clocks = <&gcc 201>; clock-names = "se"; pinctrl-0 = <&i2c0>; pinctrl-names = "default"; };
};
dev {
    clocks = <&tcsr 0>, <&rcc 19>, <&gpucc 3>, <&other 1 2>; clock-names = "ref", "xo", "ff", "far";
    assigned-clocks = <&gpucc 9>; assigned-clock-rates = <200000000>;
    resets = <&gcc 51>; reset-names = "r";
    power-domains = <&gpucc 0>, <&gx 0>; power-domain-names = "cx", "gx";
    vdd-supply = <&kbd>; vdda-supply = <&l1>; perst-gpios = <&tlmm 146 1>;
};
"""

typealias GlymurPlatform = DeviceTreeResourcesGlymur<PinSim, MockClock, FakeRPMh, DeviceTreeResourcesNone>
nonisolated(unsafe) var windows: [UInt64: PinSim] = [:]

func testGlymurPlatform() {
    let t = index(glymurBoard), bus = FakeRPMh(), pins = PinSim()
    let g = gccSim(), tc = ClockSim(GlymurClocks.tcsr), u = ClockSim(GlymurClocks.gpucc), x = ClockSim(GlymurClocks.gxclkctl)
    windows = [0x100000: PinSim(g), 0x1fd5000: PinSim(tc), 0x3d90000: PinSim(u), 0x3d64000: PinSim(x)]
    let rsc = DeviceTreeResourcesRSC(t)!
    check(rsc.range.base == 0x18920000 && rsc.driver == 2 && rsc.setOffset == 0xd00 && rsc.config.count == 32)

    var a = arena()
    let set = GlymurClockSet<PinSim, MockClock>(clock: MockClock(), arena: &a)!
    let power = a.place(rpmh(bus, .permissive))!
    let tlmm = a.place(TLMM.glymur(regs: pins, reserved: GlymurPlatform.reservedPins(t))!)!
    let platform = GlymurPlatform(tree: t, clocks: set, rpmh: power, pins: tlmm, fallback: DeviceTreeResourcesNone()) { windows[$0.base] }
    let hub = DeviceTreeResourcesHub.make(tree: t, platform: platform, arena: &a)!

    var qup = DeviceTreeResources(hub: hub, node: find(t, "qup"))!
    let i2c = DeviceTreeResources(hub: hub, node: find(t, "i2c"))!
    check(qup.setClocks("m-ahb s-ahb", on: true) == .success && bus[0x30000] == 2 && bus[0x5002c] != nil)
    check(platform.busPath(qup.node) == .qup0Core && platform.busPath(i2c.node) == nil)
    check(i2c.setClockRate("se", hertz: 19_200_000) == 19_200_000 && i2c.setClock("se", on: true) == .success)
    check(g[0x62020] == 1 << 9 | 1 << 10 | 1 << 13 && g[0x28018] == 1)
    check(i2c.selectPins("default") == .success && pins[0] == 7 && pins[0x1000] == 7)

    let d = DeviceTreeResources(hub: hub, node: find(t, "dev"))!
    check(d.setPowerDomain("cx", on: true) == .success)
    check(bus[0x30030] == 3 && u[0x9080] & 1 == 0 && g[0x71004] & 1 == 1)
    check(d.setClock("ff", on: true) == .success && u[0x9478] == 0x505 && d.clockRate("ff") == 200_000_000)
    check(d.setClock("ref", on: true) == .success && tc[0x60] == 1)
    check(bus[0x40404] == 1 && bus[0x40100] == 880 && bus[0x40108] == 7 && bus[0x40104] == 1)
    check(d.setSupply("vdda", on: true) == .success && d.setSupplyVoltage("vdda", minimumMicrovolts: 912_000, maximumMicrovolts: 920_000) == .success)
    check(bus[0x40100] == 912)
    check(d.setClock("xo", on: true) == .success && bus[0x44004] == 1 && d.clockRate("xo") == 38_400_000)
    check(d.setClock("far", on: true) == .unsupported)
    check(d.setReset("r", asserted: true) == .success && g[0x28000] == 1)
    check(d.setSupply("vdd", on: true) == .success && pins[58 * 0x1000 + 4] == 2)
    check(d.setPin("perst", active: false) == .success && pins[146 * 0x1000 + 4] == 2 && d.pin("perst") == false)
    x.presetDomain(0)
    check(d.setPowerDomain("gx", on: false) == .success && x[0x4024] & 1 == 1)
    d.releaseAll()
    check(tc[0x60] == 0 && bus[0x40104] == 0 && bus[0x40404] == 0 && bus[0x44004] == 0 && u[0x9080] & 1 == 1)
    check(pins[58 * 0x1000 + 4] == 0)
    check(qup.setClocks("m-ahb s-ahb", on: false) == .success && bus[0x5002c] == 1 << 30)
}

@main struct ClockTests {
    static func main() {
        testTables()
        testMalformed()
        testBranches()
        testGenerators()
        testSlots()
        testPolicy()
        testDomains()
        testSecondary()
        testPins()
        testRSC()
        testRPMh()
        testResolver()
        testGlymurPlatform()
        print("clock tests: \(checksRun) checks passed")
    }
}
