import SwiftOSDriverCore

// MARK: - Helpers

func words(_ w: Int...) -> [UInt8] { w.flatMap { le(UInt64(bitPattern: Int64($0)), 4) } }
func halves(_ h: Int...) -> [UInt8] { h.flatMap { le16($0) } }
func cat(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
func text(_ s: String, _ n: Int) -> [UInt8] { Array(s.utf8) + zeros(n - s.utf8.count) }
func name(_ s: StaticString?) -> String { s.map { string(Bytes.view($0)) } ?? "" }
func mutable(_ a: [UInt8]) -> UnsafeMutableRawBufferPointer { let b = bytes(a.count); b.copyBytes(from: a); return b }
func table<T>(_ a: [T]) -> UnsafeMutableBufferPointer<T> { let t = storage(a.count) as UnsafeMutableBufferPointer<T>; _ = t.initialize(from: a); return t }
func fixed<T>(_ a: [T]) -> UnsafeBufferPointer<T> { UnsafeBufferPointer(table(a)) }
func fastClock() -> MockClock { let c = MockClock(); c.step = 50_000; return c }
func writes(_ r: MockRegs, _ o: UInt64) -> [UInt32] { r.writes.filter { $0.0 == o }.map { $0.1 } }
func r32(_ b: UnsafeMutableRawBufferPointer, _ o: Int) -> Int { Int(Bytes.r32(Bytes.frozen(b), o)) }
func w32(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: Int) { Bytes.w32(UInt32(truncatingIfNeeded: v), b, o) }

final class Bell: MailboxController {
    var rings: [UInt32] = []
    var onRing: (() -> Void)?
    func send(channel: UInt32, message: UInt64) -> DriverStatus { rings.append(channel); onRing?(); return .success }
    func receive(channel: UInt32) -> UInt64? { nil }
}

final class Votes: RPMhTransport {
    var sent: [RPMhCommand] = []
    var result = DriverStatus.success
    func submit(_ commands: UnsafeBufferPointer<RPMhCommand>) -> DriverStatus {
        if result == .success { sent += commands }
        return result
    }
    func take() -> [[UInt32]] { defer { sent = [] }; return sent.map { [$0.address, $0.data] } }
}

/// A link that refuses the first send and offers an unrelated message meanwhile.
final class BusyChannel: MessageChannel {
    let inner = MockChannel()
    var busy = true
    func send(_ m: UnsafeRawBufferPointer) -> DriverStatus {
        if busy { busy = false; return .busy }
        return inner.send(m)
    }
    func receive(into b: UnsafeMutableRawBufferPointer) -> Int? { inner.receive(into: b) }
}

final class Monitor: SecureCallConduit {
    var calls: [SecureCallFrame] = []
    var script: [SecureCallFrame] = []
    var handler: ((SecureCallFrame) -> SecureCallFrame)?
    var pauses: [UInt32] = []
    var flushes = 0
    func call(_ f: inout SecureCallFrame) {
        calls.append(f)
        f = !script.isEmpty ? script.removeFirst() : handler?(f) ?? SecureCallFrame()
    }
    func flush(_ memory: UnsafeMutableRawBufferPointer) { flushes += 1 }
    func pause(milliseconds: UInt32) { pauses.append(milliseconds) }
}

func smc(_ status: Int64, _ x1: UInt64 = 0, _ x2: Int64 = 0) -> SecureCallFrame {
    SecureCallFrame(UInt64(bitPattern: status), x1, UInt64(bitPattern: x2))
}

final class Invoker: QTEEInvoker {
    var log: [(UInt32, UInt32)] = []
    var requests: [[UInt8]] = []
    var services: [Int: UInt32] = [2033: 0x20, 81: 0x30]
    var reply: (UInt32, [UInt8]) -> [UInt8]? = { _, _ in nil }
    func invoke(_ c: inout QTEECall) -> DriverStatus {
        log.append((c.object, c.op))
        if c.op == 0xffff { return .success }
        if c.object == 1 {
            check(c.op == 5 && c.objectIn == 0 && c.wantsObject)
            c.objectOut = 0x10
            return .success
        }
        let input = c.input0.map { array($0) } ?? []
        if c.object == 0x10 {
            guard let s = services[getLE(input, 0)] else { return .denied }
            c.objectOut = s
            return .success
        }
        var req = input
        if let more = c.input1 { check(input == [0]); req = array(more) }
        requests.append(req)
        guard let out = reply(c.object, req), let o = c.output, out.count <= o.count else { return .denied }
        o.copyBytes(from: out)
        c.outputLength = out.count
        return .success
    }
}

// MARK: - Fixtures

typealias Entry = (String, Int, [UInt8])

func commandDB(_ tables: [(Int, [Entry])]) -> [UInt8] {
    var head = words(1, 0x0c03_30db), body: [UInt8] = []
    for (id, entries) in tables {
        let start = body.count, data = start + entries.count * 24
        var aux: [UInt8] = []
        for (n, address, a) in entries {
            body += cat(text(n, 8), zeros(8), words(address), halves(a.count, aux.count))
            aux += a
        }
        body += aux
        head += cat(halves(id, start, data, entries.count, 0x100), zeros(6))
    }
    return head + zeros(144 - head.count) + body
}

let cxCorners = halves(0, 16, 64, 128, 192, 256, 0, 0)
let mc0 = cat(words(14_000_000), halves(48, 0, 0))

func resource(_ address: UInt32, _ aux: [UInt8] = [], _ kind: RPMhResourceKind? = nil) -> RPMhResource {
    RPMhResource(name: keep("test"), address: address, auxiliary: keep(aux), kind: kind)
}

func rsc(_ major: UInt32, set: UInt64, completes: Bool = true) -> MockRegs {
    let r = MockRegs(), tcs = 0xd00 + set * 672, shift: UInt64 = major >= 3 ? 0x10 : 0
    r[0] = major << 16 | 7 << 8
    r[0x0c] = 16 << 27
    r[0xd00] = 0x100
    r[tcs + 0x18 + shift] = 1
    r.onWrite = { [unowned r] o, v in
        if o == tcs + 0x14 + shift && v & (1 << 24) != 0 && completes { r[0xd04] |= 1 << UInt32(set) }
        if o == 0xd08 { r[0xd04] &= ~v }
    }
    return r
}

func smemEntry(_ id: Int, _ size: Int, pad: Int = 0, headPad: Int = 0) -> [UInt8] {
    cat(halves(0xa5a5, id), words(size), halves(pad, headPad), zeros(4 + headPad))
}

/// Three partitions: global, apps-adsp, and one between other processors.
func smemImage() -> UnsafeMutableRawBufferPointer {
    let m = bytes(0x8000), toc = 0x7000
    Bytes.copy(keep(cat(Array("$TOC".utf8), words(1, 3))), into: m, at: toc)
    let parts = [(0x1000, 0x3000, 0xfffe, 0xfffe), (0x4000, 0x1000, 0, 2), (0x5000, 0x1000, 1, 2)]
    for (i, p) in parts.enumerated() {
        Bytes.copy(keep(cat(words(p.0, p.1, 0), halves(p.2, p.3), words(64))), into: m, at: toc + 32 + i * 48)
        Bytes.copy(keep(cat(Array("$PRT".utf8), halves(p.2, p.3), words(p.1, 32, p.1))), into: m, at: p.0)
    }
    func add(_ base: Int, _ id: Int, _ data: [UInt8], headPad: Int = 0) {
        let low = r32(m, base + 12), size = (data.count + 7) & ~7
        let e = cat(smemEntry(id, size, pad: size - data.count, headPad: headPad), data, zeros(size - data.count))
        Bytes.copy(keep(e), into: m, at: base + low)
        w32(m, base + 12, low + e.count)
    }
    add(0x1000, 137, Array("global".utf8))
    add(0x1000, 469, text("BOOT.MXF", 128) + text("TZ.XF", 128))
    add(0x1000, 667, zeros(5 * 128) + text("TZ.DEVCFG", 128))
    add(0x4000, 137, Array("private!".utf8), headPad: 8)
    add(0x5000, 99, zeros(8))
    // A cached item grows down from the top of the private partition.
    let top = 0x4000 + 0x1000 - 64
    Bytes.copy(keep(smemEntry(600, 128, pad: 28)), into: m, at: top)
    m[top - 128] = 0x5a
    w32(m, 0x4000 + 16, 0x1000 - 192)
    return m
}

func glink(_ cmd: Int, _ a: Int, _ b: Int, _ body: [UInt8] = []) -> [UInt8] {
    let m = cat(halves(cmd, a), words(b), body)
    return m + zeros((8 - m.count % 8) % 8)
}

/// One GLINK instance facing a scripted peer.
final class RawLink {
    let d = bytes(32), tx = bytes(512), rx = bytes(512)
    let bell = Bell()
    var link: GLINK<Bell>
    init() {
        var a = arena()
        link = GLINK(descriptor: d, transmit: tx, receive: Bytes.frozen(rx), bell: bell, bellChannel: 7, arena: &a)!
    }
    func inject(_ m: [UInt8]) {
        let h = r32(d, 12)
        Bytes.ringWrite(keep(m), into: rx, at: h)
        w32(d, 12, (h + m.count) % 512)
        link.poll()
    }
    func drain() -> [UInt8] {
        let t = r32(d, 0), h = r32(d, 4), n = (h - t + 512) % 512, out = bytes(n)
        Bytes.ringRead(Bytes.frozen(tx), at: t, into: out, n)
        w32(d, 0, h)
        return array(out)
    }
    /// Negotiates and opens "chan" as local 1, remote 9, with 128-byte slots.
    func connect(features: Int = 1) {
        check(link.start() == .success && drain() == glink(0, 1, 1))
        inject(glink(0, 1, features))
        check(drain() == glink(1, 1, features & 1))
        inject(glink(1, 1, features & 1))
        check(link.negotiated)
        check(link.open("chan", storage: bytes(256), slots: 2) == 1)
        check(drain() == glink(2, 1, 5, text("chan", 5)))
        inject(cat(glink(4, 1, 0), glink(2, 9, 5, text("chan", 5))))
        check(drain() == cat(glink(4, 9, 0), glink(5, 1, 1, words(128, 1))))
        check(link.isOpen(1))
    }
}

func pmic(_ owner: Int, _ op: Int, _ body: [UInt8] = [], type: Int = 1) -> [UInt8] { cat(words(owner, type, op), body) }

func gpr(_ op: Int, _ token: Int, _ payload: [UInt8] = []) -> [UInt8] {
    cat(words(0x60 | (payload.count + 24) << 8, 0x203, 1, 1, token, op), payload)
}

func geniFirmware(_ proto: Int, code: [Int] = [0x11, 0x22, 0x33, 0x44]) -> [UInt8] {
    cat(Array("SEFW".utf8), words(1, 0x4002_0000), halves(proto, 5, 0x12, 3, 28, 2, 44, 48),
        code.flatMap { le32($0) }, [1, 0x40, 0, 0], words(0xaaaa, 0xbbbb))
}

func elf(_ segments: [(Int, [UInt8])]) -> [UInt8] {
    var h = zeros(52)
    h.replaceSubrange(0..<7, with: [0x7f, 0x45, 0x4c, 0x46, 1, 1, 1])
    putLE(&h, 28, 52); putLE(&h, 42, 32, 2); putLE(&h, 44, segments.count, 2)
    var table: [UInt8] = [], body: [UInt8] = []
    for (i, s) in segments.enumerated() {
        let off = 52 + segments.count * 32 + body.count, at = 0x1000 * (i + 1)
        table += words(1, off, at, at, s.1.count, s.1.count, s.0, 4)
        body += s.1
    }
    return cat(h, table, body)
}

func engine(_ proto: UInt32, depth: UInt32 = 16) -> MockRegs {
    let r = MockRegs(0x4000)
    r[0x68] = proto << 8 | 1
    r[0xe24] = depth << 16; r[0xe28] = depth << 16
    return r
}

// MARK: - Tests

@main struct QualcommTests {
    static func main() {
        commandDatabase(); rpmhController(); rpmhResources()
        sharedMemory(); doorbells(); smp2p()
        glinkPair(); glinkWire()
        tsens(); tlmm(); pdc(); clocks()
        battery(); aoss()
        geni(); i2c(); uart()
        audio()
        secureMonitor(); qtee(); tpm()
        print("Qualcomm driver tests: \(checksRun) checks passed")
    }

    static func commandDatabase() {
        let image = commandDB([
            (3, [("cx.lvl", 0x30000, cxCorners), ("cx.mol", 0, halves(4000)), ("xo.lvl", 0x300f0, halves(0, 32, 80, 128))]),
            (4, [("L15B_E0", 0x40700, []), ("S7F_E0", 0x40200, []), ("B1B_E0", 0x40000, []), ("ldob15", 0x41000, []),
                 ("smpc3", 0x41100, []), ("boba1", 0x41200, [])]),
            (5, [("MC0", 0x50000, mc0)]), (9, [("misc", 0x90000, [])]),
        ])
        let db = CommandDatabase(keep(image))!
        check(db.version == 1 && db.count() == 11 && db.count(.level) == 3 && db.count(.other) == 1)
        let cx = db.find("cx.lvl")!
        check(cx.address == 0x30000 && cx.kind == .level && cx.cornerCount == 6)
        check(cx.corner(atLeast: 0) == 0 && cx.corner(atLeast: 100) == 3 && cx.corner(atLeast: 256) == 5 && cx.corner(atLeast: 257) == nil)
        check(db.find("cx.mol")?.kind == .level && db.find("nope") == nil && db.find("mmcx.lvl") == nil)
        check(db.find(named: keep("MC0"))?.kind == .bandwidth)
        func reg(_ p: String, _ n: String) -> UInt32? { db.regulator(pmic: keep(p), node: keep(n))?.address }
        check(reg("B_E0", "ldo15") == 0x40700 && reg("F_E0", "smps7") == 0x40200 && reg("B_E0", "bob1") == 0x40000)
        check(reg("b", "ldo15") == 0x41000 && reg("c", "smps3") == 0x41100 && reg("a", "bob1") == 0x41200)
        for bad in ["ldo", "ldo1x", "ldo100", "gpio1", ""] { check(reg("b", bad) == nil, bad) }
        check(reg("", "ldo1") == nil && reg("abcde", "ldo1") == nil && reg("abcd", "smps12") == nil)
        check(resource(0x40000).kind == .regulator && resource(0x10000).kind == .other && resource(0).cornerCount == 0)
        check(CommandDatabase(keep(zeros(200))) == nil && CommandDatabase(keep(Array(image[..<143]))) == nil)
        let cut = CommandDatabase(keep(Array(image[..<(144 + 72 + 4)])))!
        check(cut.count() == 3 && cut.find("cx.lvl")?.auxiliary.count == 0)
        var wild = image
        putLE(&wild, 8 + 6, 0xffff, 2)
        check(CommandDatabase(keep(wild))!.count() == 8)
        check(name(RPMhNames.domain(0)) == "cx.lvl" && name(RPMhNames.domain(9)) == "mx.lvl" && name(RPMhNames.domain(25)) == "nmxc.lvl")
        check(RPMhNames.domain(200) == nil && RPMhNames.glymurClock(200) == nil)
        check(name(RPMhNames.glymurClock(0)) == "xo.lvl" && name(RPMhNames.glymurClock(3)) == "C7A_E0")
    }

    static func rpmhController() {
        check(RPMhCommand.voltage(0x40000, millivolts: 1800) == RPMhCommand(0x40000, 1800))
        check(RPMhCommand.enable(0x40000, true) == RPMhCommand(0x40004, 1) && RPMhCommand.mode(0x40000, 7) == RPMhCommand(0x40008, 7))
        check(RPMhCommand.bandwidth(0x50000, average: 2, peak: 3).data == 0x6000_8003)
        check(RPMhCommand.bandwidth(0x50000, average: 0, peak: 0).data == 0x4000_0000)
        check(RPMhCommand.bandwidth(0x50000, average: 0x10000, peak: 0x4000, commit: false).data == 0x2fff_ffff)
        let cmds = fixed([RPMhCommand(0x30000, 4), RPMhCommand(0x40004, 1)])
        for major: UInt32 in [2, 3] {
            let r = rsc(major, set: 1), tcs: UInt64 = 0xd00 + 672
            let (ctl, en, c0, stride): (UInt64, UInt64, UInt64, UInt64) = major == 3 ? (0x24, 0x2c, 0x34, 24) : (0x14, 0x1c, 0x30, 20)
            var c = RPMhController(regs: r, clock: fastClock(), setOffset: 0xd00, activeSet: 1)!
            check(c.major == major && c.minor == 7 && c.commandsPerSet == 16)
            check(c.submit(cmds) == .success)
            check(r[tcs + c0] == 0x10108 && r[tcs + c0 + 4] == 0x30000 && r[tcs + c0 + 8] == 4)
            check(r[tcs + c0 + stride + 4] == 0x40004 && r[tcs + c0 + stride + 8] == 1)
            check(writes(r, tcs + en) == [3, 0] && writes(r, 0xd00) == [0x102, 0x100])
            check(writes(r, tcs + ctl).suffix(4) == [0x1_0000, 0x101_0000, 0x1_0000, 0])
            check(r[0xd04] == 0 && c.submit(cmds) == .success)
            check(c.submit(fixed([])) == .invalidArgument)
            check(c.submit(fixed([RPMhCommand](repeating: cmds[0], count: 17))) == .invalidArgument)
            r[tcs + ctl + 4] = 0
            check(c.submit(cmds) == .busy)
        }
        let slow = rsc(3, set: 0, completes: false)
        var c = RPMhController(regs: slow, clock: fastClock(), setOffset: 0xd00)!
        check(c.submit(cmds) == .timedOut && slow[0xd2c] == 3 && c.submit(cmds) == .busy)
        let stuck = rsc(3, set: 0)
        stuck.onRead = { $0 == 0xd24 ? 0 : nil }
        c = RPMhController(regs: stuck, clock: fastClock(), setOffset: 0xd00)!
        check(c.submit(cmds) == .fault && stuck[0xd2c] == 0 && stuck[0xd00] == 0x100)
        check(RPMhController(regs: rsc(1, set: 0), clock: fastClock(), setOffset: 0xd00) == nil)
        check(RPMhController(regs: rsc(3, set: 0), clock: fastClock(), setOffset: 0xff00) == nil)
        slow[0x0c] = 0
        check(RPMhController(regs: slow, clock: fastClock(), setOffset: 0xd00) == nil)
    }

    static func rpmhResources() {
        var v = VoteAggregator(storage: storage(3))
        check(v.vote(1, client: 1, 50) == 50 && v.vote(1, client: 2, 80) == 80 && v.vote(2, client: 1, 5) == 5)
        check(v.vote(1, client: 2, 20) == 50 && v.combined(1, sum: true) == 70 && v.vote(3, client: 1, 1) == nil)
        check(v.vote(1, client: 1, 0) == 20 && v.vote(9, client: 1, 0) == 0 && v.votes.count == 2)
        check(v.vote(1, client: 3, UInt32.max, sum: true) == UInt32.max && v.votes[2].client == 3)
        let t = Votes(), cx = resource(0x30000, cxCorners)
        check(RPMhDomain(cx, floor: 40).floor == 5)
        var pd = RPMhPowerDomains(transport: t, domains: table([RPMhDomain(cx, floor: 0), RPMhDomain(cx, floor: 2)]))
        check(pd.isPowered(domain: 0) == false && pd.isPowered(domain: 1) == true && pd.isPowered(domain: 2) == nil)
        check(pd.setPowered(domain: 0, true) == .success && pd.setPowered(domain: 0, true) == .success)
        check(pd.setPerformanceLevel(domain: 0, level: 200) == .success && pd.setPowered(domain: 0, false) == .success)
        check(pd.setPowered(domain: 1, false) == .success && t.take() == [[0x30000, 1], [0x30000, 5], [0x30000, 0]])
        check(pd.setPerformanceLevel(domain: 0, level: 999) == .invalidArgument && pd.setPowered(domain: 5, true) == .invalidArgument)
        t.result = .busy
        check(pd.setPowered(domain: 0, true) == .busy && pd.isPowered(domain: 0) == false)
        t.result = .success
        let lim = RegulatorLimits(minimum: 1_800_000, maximum: 3_000_000)
        var reg = RPMhRegulators(transport: t, supplies: table([
            RPMhSupply(address: 0x40700, limits: lim),
            RPMhSupply(address: 0x40000, limits: RegulatorLimits(minimum: 0, maximum: 0, alwaysOn: true)),
            RPMhSupply(address: 0, limits: lim)]))
        check(reg.setVoltage(regulator: 0, minimumMicrovolts: 1_850_500, maximumMicrovolts: 2_000_000) == .success && t.sent.isEmpty)
        check(reg.setEnabled(regulator: 0, true) == .success && reg.setEnabled(regulator: 0, true) == .success)
        check(reg.setVoltage(regulator: 0, minimumMicrovolts: 1_000_000, maximumMicrovolts: 2_000_000) == .success)
        check(reg.voltage(regulator: 0) == 1_800_000 && reg.setEnabled(regulator: 0, false) == .success)
        check(reg.setEnabled(regulator: 1, true) == .success && reg.setEnabled(regulator: 1, false) == .denied)
        check(t.take() == [[0x40700, 1851], [0x40704, 1], [0x40700, 1800], [0x40704, 0], [0x40004, 1]])
        check(reg.setVoltage(regulator: 0, minimumMicrovolts: 3_100_000, maximumMicrovolts: 3_300_000) == .invalidArgument)
        check(reg.setEnabled(regulator: 2, true) == .invalidArgument && reg.voltage(regulator: 3) == nil)
        t.result = .fault
        check(reg.setEnabled(regulator: 0, true) == .fault && reg.supplies[0].enabled == false)
        t.result = .success
        check(RPMhClock(resource(0x50000, mc0)) == nil)
        var clk = RPMhClocks(transport: t, clocks: fixed([RPMhClock(resource(0x300f0), keepOn: true)!, RPMhClock(resource(0x45500), hertz: 38_400_000)!]))
        check(clk.enable(clock: 0) == .success && clk.enable(clock: 1) == .success && clk.disable(clock: 1) == .success)
        check(clk.disable(clock: 0) == .denied && clk.enable(clock: 2) == .invalidArgument)
        check(t.take() == [[0x300f0, 3], [0x45504, 1], [0x45504, 0]])
        check(clk.rate(clock: 0) == 19_200_000 && clk.setRate(clock: 1, hertz: 1) == 38_400_000 && clk.rate(clock: 2) == nil)
        let bus = RPMhBus(resource(0x50000, mc0), linkWidth: 24)!
        check(bus.vote(0) == 0 && bus.vote(1) == 1 && bus.vote(700_000) == 100 && bus.vote(UInt32.max) == 0x3fff)
        check(RPMhBus(resource(0x50000, zeros(8)), linkWidth: 8) == nil && RPMhBus(resource(0x50000, mc0), linkWidth: 0) == nil)
        check(RPMhBus(resource(0x50000, [1, 2]), linkWidth: 8) == nil && RPMhBus(cx, linkWidth: 8) == nil)
        var icc = RPMhInterconnect(transport: t, buses: fixed([bus, RPMhBus(resource(0x50004, mc0), linkWidth: 48, floor: 4)!]))
        check(icc.vote(path: 0, averageKBps: 700_000, peakKBps: 1_400_000) == .success)
        check(icc.vote(path: 1, averageKBps: 0, peakKBps: 0) == .success && icc.vote(path: 2, averageKBps: 0, peakKBps: 0) == .invalidArgument)
        check(t.take() == [[0x50000, 0x6000_0000 | 100 << 14 | 200], [0x50004, 0x6000_0000 | 4 << 14 | 4]])
    }

    static func sharedMemory() {
        let r = MockRegs(0x8000)
        var lock = TCSRMutex(regs: r, lock: 3)!
        check(lock.tryLock() && r[0x3000] == 1)
        lock.unlock()
        check(r[0x3000] == 0 && TCSRMutex(regs: r, lock: 8) == nil)
        r[0x3000] = 2
        r.onWrite = { [unowned r] o, _ in r[o] = 2 }
        r.writes = []
        lock.unlock()
        check(r.writes.isEmpty && !lock.tryLock())
        let m = smemImage(), s = SMEM(m)!
        check(s.partitionCount == 3 && s.partition(2) == nil && s.partition(3) == nil && s.partition(with: 5) == nil)
        check(s.claim(0)?.offset == 0x1000 && s.claim(1)?.size == 0x1000 && s.claim(2) == nil && s.claim(3) == nil && s.claim(-1) == nil)
        do {
            // Only the table of contents is needed to learn what to map.
            let bare = bytes(0x8000)
            Bytes.copy(UnsafeRawBufferPointer(rebasing: m[(0x8000 - SMEM.tableBytes)...]), into: bare, at: 0x8000 - SMEM.tableBytes)
            let t = SMEM(bare)!
            check(t.claim(0)?.size == 0x3000 && t.claim(1)?.offset == 0x4000 && t.claim(2) == nil && t.partition(1) == nil)
            w32(bare, 0x7000 + 32 + 48, 0x6800)
            check(t.claim(1) == nil)
        }
        let p = s.partition(with: 2)!
        check(p.host1 == 2 && p.offset == 0x4000 && p.cacheLine == 64 && s.partition(with: SMEM.globalHost)?.size == 0x3000)
        var items: [SMEMItem] = []
        check(s.forEachItem(p) { items.append($0); return true })
        check(items.map { [Int($0.id), $0.offset, $0.size] } == [[137, 0x4038, 8], [600, 0x4f40, 100]])
        check(string(s.item(137)!) == "global" && string(s.item(137, host: 2)!) == "private!")
        check(s.item(600, host: 2)?[0] == 0x5a && s.find(469, host: 2) != nil && s.find(99, host: 1) == nil)
        var versions: [String] = []
        s.forEachImageVersion { versions.append("\($0):\(string($1))") }
        check(versions == ["0:BOOT.MXF", "1:TZ.XF", "37:TZ.DEVCFG"])
        check(s.allocate(429, host: 2, size: 340) == .success && s.allocate(429, host: 2, size: 8) == .busy)
        let low = 0x4040
        check(Array(m[low..<(low + 12)]) == Array(smemEntry(429, 344, pad: 4)[..<12]) && r32(m, 0x400c) == 0x40 + 16 + 344)
        check(s.writableItem(429, host: 2)?.count == 340)
        check(s.allocate(1, host: SMEM.globalHost, size: 8) == .invalidArgument && s.allocate(1, host: 2, size: 0) == .invalidArgument)
        check(s.allocate(1, host: 2, size: 0xf00) == .exhausted)
        func broken(_ edit: (UnsafeMutableRawBufferPointer) -> Void) -> Bool {
            let b = smemImage(), s = SMEM(b)!, p = s.partition(with: 2)!
            edit(b)
            return !s.forEachItem(p) { _ in true } && s.allocate(7, host: 2, size: 8) == .fault
        }
        check(broken { $0[0x4020] = 0 })
        check(broken { w32($0, 0x4024, 0xffff_fff0) })
        check(broken { w32($0, 0x400c, 0x44) })
        check(broken { w32($0, 0x400c, 0x2000) })
        check(broken { w32($0, 0x4fc4, 0x400) })
        m[0x4000] = 0
        check(s.partition(with: 2) == nil)
        w32(m, 0x7008, 1000)
        check(SMEM(m) == nil && SMEM(bytes(0x4000)) == nil && SMEM(bytes(100)) == nil)
        var info = cat(words(0x17, 698, 0x20000), text("BUILD", 32), zeros(160 - 44))
        putLE(&info, 44, 0x2ba); putLE(&info, 52, 40); putLE(&info, 108, 0xa1); putLE(&info, 156, 3)
        info.replaceSubrange(124..<156, with: text("X2000094", 32))
        let soc = QualcommSoCInfo(keep(info))!
        check(soc.format == 0x17 && soc.id == 698 && soc.version == 0x20000 && string(soc.buildID) == "BUILD")
        check(soc.rawID == 0x2ba && soc.platform == 40 && soc.family == 0xa1 && string(soc.chip) == "X2000094" && soc.clusters == 3)
        putLE(&info, 0, 2)
        let old = QualcommSoCInfo(keep(info))!
        check(old.rawID == 0x2ba && old.platform == 0 && old.chip.count == 0)
        putLE(&info, 0, 0x17)
        check(QualcommSoCInfo(keep(Array(info[..<50])))?.clusters == 0 && QualcommSoCInfo(keep(zeros(43))) == nil)
    }

    static func doorbells() {
        let r = MockRegs()
        r[8] = 3
        var ipcc = IPCC(regs: r)
        let ch = IPCCChannel.make(client: 3, signal: 2)
        check(r[8] == 2 && ch == 0x30002 && IPCC<MockRegs>.channel(client: 3, signal: 2) == ch)
        check(ipcc.send(channel: ch, message: 0) == .success && r[0x0c] == ch)
        check(ipcc.setMasked(line: ch, false) == .success && r[0x14] == ch && ipcc.setMasked(line: ch, true) == .success && r[0x18] == ch)
        r[0x10] = ch
        check(ipcc.receive(channel: 0) == UInt64(ch) && r[0x1c] == ch)
        r[0x10] = .max
        check(ipcc.nextPending() == nil)
        let c = MockRegs(0x200)
        var cpu = CPUCPMailbox(regs: c)
        check(cpu.send(channel: 1, message: 0x104) == .success && c[0x10c] == 0x104)
        check(cpu.send(channel: 100, message: 1) == .invalidArgument && cpu.receive(channel: 0) == nil)
    }

    static func smp2p() {
        let a = bytes(SMP2P.byteCount), b = bytes(SMP2P.byteCount)
        check(SMP2P(existing: a) == nil && SMP2P(create: bytes(100), local: 0, remote: 2) == nil)
        check(SMP2P(create: a, local: 0, remote: 2, version: 3) == nil)
        let me = SMP2P(create: a, local: 0, remote: 2)!, them = SMP2P(create: b, local: 2, remote: 0, version: 1)!
        check(Array(a[0..<16]) == cat(Array("$SMP".utf8), [2, 1, 0, 0], halves(0, 2, 16, 0)))
        check(me.add("master-kernel") == 0 && me.add("master-kernel") == 0 && me.add("other") == 1)
        check(Array(a[20..<36]) == text("master-kernel", 16) && SMP2P(existing: a)?.entry("other") == 1)
        check(me.entry("none") == nil && me.add("sixteen-letters!") == nil)
        check(me.update(1, mask: 0xf, value: 0x35) && !me.update(1, mask: 0xf, value: 5) && r32(a, 56) == 5 && me.value(1) == 5)
        check(!me.update(2, mask: 1, value: 1) && me.value(-1) == 0)
        Bytes.w16(99, a, 14)
        check(me.add("full") == nil && me.entryCount == 16)
        check(!me.negotiate(with: them) && me.version == 1)
        w32(b, 4, 0x301)
        check(me.negotiate(with: them) && r32(a, 4) == 0x101)
        check(!me.acknowledgeRestart(from: them))
        w32(b, 16, 1)
        check(me.acknowledgeRestart(from: them) && r32(a, 16) == 2 && !me.acknowledgeRestart(from: them))
        w32(b, 4, 1)
        check(me.negotiate(with: them) && r32(a, 4) == 1)
        w32(b, 16, 1)
        check(!me.acknowledgeRestart(from: them))
    }

    static func glinkPair() {
        let d = bytes(32), f0 = bytes(1024), f1 = bytes(1024), out = bytes(256)
        var a = arena()
        var host = GLINK(descriptor: d, transmit: f0, bell: Bell(), bellChannel: 1, arena: &a)!
        var peer = GLINK(descriptor: d, transmit: f1, receive: Bytes.frozen(f0), bell: Bell(), bellChannel: 2, arena: &a, peerSide: true)!
        func pump() { for _ in 0..<4 { host.poll(); peer.poll() } }
        check(host.open("IPCRTR", storage: bytes(512)) == nil && !host.hasReceive && !host.attachReceive(keep(zeros(100))))
        check(GLINK<Bell>.descriptorItem == 478 && GLINK<Bell>.transmitItem == 479 && GLINK<Bell>.receiveItem == 480)
        check(host.start() == .success && peer.start() == .success && r32(d, 4) == 8 && r32(d, 12) == 8)
        check(host.attachReceive(Bytes.frozen(f1)))
        pump()
        check(host.negotiated && peer.negotiated && host.features == 1)
        let p = peer.open("IPCRTR", storage: bytes(512))!
        pump()
        check(!peer.isOpen(p) && peer.send(p, keep("x")) == .notReady && host.channel("IPCRTR") != nil)
        let h = host.open("IPCRTR", storage: bytes(512))!
        check(host.open("IPCRTR", storage: bytes(512)) == nil)
        pump()
        check(host.isOpen(h) && peer.isOpen(p))
        // Enough traffic to wrap both FIFOs several times.
        for i in 0..<40 {
            let msg = [UInt8](repeating: UInt8(i), count: 20 + i)
            check(host.send(h, keep(msg)) == .success)
            let n = peer.receive(p, into: out)
            check(n == msg.count && Array(out[0..<msg.count]) == msg)
            check(peer.send(p, keep(msg)) == .success && host.receive(h, into: out) == msg.count)
        }
        // Three offered buffers, one spare on request, then refusal.
        for i in 0..<3 { check(host.send(h, keep([UInt8(i)])) == .success) }
        check(host.send(h, keep([3])) == .busy)
        pump()
        check(host.send(h, keep([3])) == .success && host.send(h, keep([4])) == .busy)
        pump()
        check(host.send(h, keep([4])) == .exhausted)
        for i in 0..<4 { check(peer.receive(p, into: out) == 1 && out[0] == UInt8(i)) }
        check(peer.receive(p, into: out) == nil)
        host.poll()
        check(host.send(h, keep([UInt8]())) == .invalidArgument && host.send(h, keep(zeros(2000))) == .invalidArgument)
        check(host.send(h, keep("too long")) == .success && host.send(h, keep("ok")) == .success)
        check(peer.receive(p, into: bytes(4)) == 2 && peer.dropped == 1)
        check(peer.close(p) == .success)
        pump()
        check(!host.isOpen(h) && !peer.isOpen(p) && host.close(h) == .invalidArgument)
        check(host.open("IPCRTR", storage: bytes(512)) == h && peer.open("IPCRTR", storage: bytes(512)) == p)
        pump()
        check(host.send(h, keep("again")) == .success && peer.receive(p, into: out) == 5 && !host.faulted && !peer.faulted)
        check(host.open("x", storage: bytes(64), slots: 2) == nil && host.open("x", storage: bytes(512), slots: 1) == nil)
        var tiny = arena(16)
        check(GLINK(descriptor: d, transmit: f0, bell: Bell(), bellChannel: 0, arena: &tiny) == nil)
        check(GLINK(descriptor: d, transmit: bytes(128), bell: Bell(), bellChannel: 0, arena: &a) == nil)
    }

    static func glinkWire() {
        let out = bytes(256)
        var l = RawLink()
        l.connect()
        l.inject(glink(5, 9, 2, words(200, 70, 64, 71)))
        check(l.link.send(1, keep("hey")) == .success && l.drain() == glink(9, 1, 71, cat(words(3, 0), Array("hey".utf8))))
        check(l.link.send(1, keep("yo")) == .success && getLE(l.drain(), 4) == 70)
        l.inject(cat(glink(14, 9, 71), glink(6, 9, 70)))
        check(l.link.send(1, keep("a")) == .success && getLE(l.drain(), 4) == 71)
        check(l.link.send(1, keep("b")) == .busy && l.drain() == glink(7, 1, 1))
        check(l.link.send(1, keep("b")) == .busy && l.drain().isEmpty)
        // A refusal overtaken by returned credit must not fail a later send.
        l.inject(cat(glink(8, 9, 0), glink(14, 9, 71)))
        check(l.link.send(1, keep("b")) == .success && l.link.send(1, keep("c")) == .busy)
        check(l.drain() == cat(glink(9, 1, 71, cat(words(1, 0), [98])), glink(7, 1, 1)))
        l.inject(cat(glink(9, 9, 1, cat(words(3, 2), Array("abc".utf8)))))
        check(l.link.receive(1, into: out) == nil)
        l.inject(glink(12, 9, 1, cat(words(2, 0), Array("de".utf8))))
        check(l.link.receive(1, into: out) == 5 && string(Bytes.frozen(out, 5)) == "abcde" && l.drain() == glink(14, 1, 1))
        l.inject(glink(7, 9, 500))
        check(l.drain() == glink(8, 1, 0))
        l.inject(glink(7, 9, 100))
        check(l.drain() == cat(glink(5, 1, 1, words(128, 2)), glink(8, 1, 1)))
        l.inject(glink(9, 9, 2, cat(words(1, 0), [1])))
        check(l.link.receive(1, into: out) == 1 && l.drain() == glink(6, 1, 2))
        l.inject(glink(9, 9, 55, cat(words(1, 0), [1])))
        let rings = l.bell.rings.count
        l.inject(cat(glink(15, 9, 0), glink(13, 0, 0)))
        check(l.link.dropped == 1 && l.bell.rings.count == rings + 1 && !l.link.faulted)
        l.inject(glink(3, 9, 0))
        check(l.drain() == cat(glink(3, 1, 0), glink(11, 9, 0)) && !l.link.isOpen(1))
        l.inject(glink(3, 12, 0))
        check(l.drain() == glink(11, 12, 0))
        // Without reuse, each buffer is offered again under a new identifier.
        l = RawLink()
        l.connect(features: 0)
        l.inject(glink(9, 9, 1, cat(words(1, 0), [1])))
        check(l.link.receive(1, into: out) == 1 && l.drain() == cat(glink(6, 1, 1), glink(5, 1, 1, words(128, 3))))
        check(l.link.close(1) == .success && l.drain() == glink(3, 1, 0))
        // A full transmit FIFO holds the command until there is room.
        l = RawLink()
        l.connect()
        while l.link.start() == .success {}
        check(l.link.start() == .busy)
        l.inject(glink(3, 9, 0))
        check(l.link.isOpen(1) && r32(l.d, 8) != r32(l.d, 12))
        _ = l.drain()
        l.link.poll()
        check(!l.link.isOpen(1) && l.drain() == cat(glink(3, 1, 0), glink(11, 9, 0)))
        l = RawLink()
        l.inject(glink(1, 1, 0))
        check(!l.link.negotiated && l.drain() == glink(0, 1, 0))
        l.inject(Array(glink(2, 9, 12, zeros(12))[..<8]))
        check(r32(l.d, 8) == 8 && !l.link.faulted)
        for bad in [glink(99, 0, 0), glink(0, 0, 0), glink(2, 9, 0), glink(2, 9, 65), glink(5, 9, 1000),
                    glink(9, 9, 1, words(0x7fff_ffff, 0)), glink(9, 9, 1, cat(words(129, 0), zeros(129)))] {
            l = RawLink()
            l.connect()
            l.inject(bad)
            check(l.link.faulted && l.link.start() == .fault && l.link.send(1, keep("x")) == .fault)
        }
        l = RawLink()
        w32(l.d, 12, 4)
        l.link.poll()
        check(l.link.faulted)
    }

    static func tsens() {
        var r = MockRegs(0x200)
        r[0] = 0x2008_0000; r[4] = 1 | 0x7fff << 3
        let c = TSENS.control(&r)
        check(c.major == 2 && c.minor == 8 && c.enabled && c.sensors == 0x7fff)
        var t = TSENS(regs: r, sensors: 4)!
        check(t.hottest() == nil && TSENS(regs: r, sensors: 17) == nil && TSENS(regs: MockRegs(0x80), sensors: 1) == nil)
        r[0xa0] = 1 << 21 | 452
        r[0xa4] = 1 << 21 | 0xf9c // -100
        r[0xa8] = 300
        r[0xac] = .max
        check(t.temperature(zone: 0) == 45_200 && t.temperature(zone: 1) == -10_000 && t.temperature(zone: 2) == 30_000)
        check(t.temperature(zone: 3) == nil && t.temperature(zone: 4) == nil && t.hottest() == 45_200)
        var jitter: UInt32 = 0
        r.onRead = { _ in jitter += 1; return jitter }
        check(t.temperature(zone: 0) == nil)
        r.onRead = nil
        r[0x10] = .max
        check(t.setWindow(zone: 1, low: -10_000, high: 80_000) == .success)
        check(r[0x24] == 0xf9c | 800 << 12 && r[0x10] == ~0x20002 && r[4] & 7 == 7)
        check(writes(r, 0x0c) == [0x20002, 0])
        check(t.setWindow(zone: 1, low: 5, high: 5) == .invalidArgument && t.setWindow(zone: 1, low: 0, high: 300_000) == .invalidArgument)
        r[8] = 1 << 18 | 2
        check(t.acknowledge() == 6 && writes(r, 0x0c).suffix(2) == [1 << 18 | 2, 0])
    }

    static func tlmm() {
        let r = MockRegs(0x8000)
        r.onRead = { o in check(o / 0x1000 != 5 && o / 0x1000 != 6, "reserved pin"); return nil }
        var g = TLMM(regs: r, lines: 8, reserved: keep(be32(5) + be32(2)), interruptStorage: storage(2))!
        check(g.isUsable(4) && !g.isUsable(5) && !g.isUsable(6) && g.isUsable(7) && !g.isUsable(8))
        check(g.read(line: 5) == nil && g.write(line: 5, high: true) == .denied && g.selectFunction(pin: 6, function: 1) == .denied)
        check(g.configure(line: 5, direction: .input, pull: .none) == .denied && g.setMasked(line: 6, true) == .denied)
        r[0x1000] = 1 << 11 | 3 << 2
        check(g.configure(line: 1, direction: .output, pull: .up) == .success && r[0x1000] == 0x1a03)
        check(g.configure(line: 1, direction: .input, pull: .down) == .success && r[0x1000] == 0x1801)
        check(g.write(line: 1, high: true) == .success && r[0x1004] == 2 && g.read(line: 1) == false)
        r[0x1004] = 1
        check(g.read(line: 1) == true)
        check(g.selectFunction(pin: 2, function: 5) == .success && g.setDriveStrength(pin: 2, milliamps: 8) == .success)
        check(r[0x2000] == 5 << 2 | 3 << 6)
        check(g.selectFunction(pin: 2, function: 16) == .invalidArgument && g.setDriveStrength(pin: 2, milliamps: 5) == .invalidArgument)
        check(g.configureInterrupt(line: 3, trigger: .edgeFalling, enabled: true) == .success)
        check(r[0x3008] == 3 << 5 | 0x10 | 2 << 2 | 2 | 1)
        check(g.configure(line: 3, trigger: .levelLow) == .success && r[0x3008] == 3 << 5 | 0x10)
        check(g.configure(line: 3, trigger: .unspecified) == .invalidArgument)
        check(g.configureInterrupt(line: 4, trigger: .edgeBoth, enabled: true) == .success && r[0x4008] & 0xf == 0xf)
        check(g.configure(line: 2, trigger: .levelHigh) == .exhausted)
        r[0x300c] = 1; r[0x400c] = 1
        check(g.nextPending() == 4 && r[0x400c] == 0 && g.nextPending() == nil)
        check(g.setMasked(line: 3, false) == .success && g.nextPending() == 3)
        check(g.configureInterrupt(line: 3, trigger: .levelLow, enabled: false) == .success && r[0x3008] & 1 == 0)
        check(TLMM(regs: r, lines: 9) == nil && TLMM(regs: r, lines: 4, reserved: keep(zeros(4))) == nil)
    }

    static func pdc() {
        for v: UInt32 in [0x20700, 0x30200] {
            let r = MockRegs()
            r[0x1000] = v; r[0x100c] = 40 | 100 << 8
            var p = PDC(regs: r)!
            check(p.version == v && p.directLines == 40 && p.lineCount == 140)
            check(p.setMasked(line: 35, false) == .success && p.configure(line: 35, trigger: .edgeBoth) == .success)
            if v < 0x30000 { check(r[0x14] == 8 && r[0x110 + 140] == 7) } else { check(r[0x110 + 140] == 15 && r[0x14] == 0) }
            check(p.setMasked(line: 35, true) == .success && r[0x14] == 0 && r[0x110 + 140] == 7)
            check(p.configure(line: 0, trigger: .levelHigh) == .success && r[0x110] == 4)
            check(p.configure(line: 0, trigger: .unspecified) == .invalidArgument && p.setMasked(line: 140, true) == .invalidArgument)
        }
        check(PDC(regs: MockRegs()) == nil && PDC(regs: MockRegs(0x100)) == nil)
        check(PDC<MockRegs>.parentTrigger(.levelLow) == .levelHigh && PDC<MockRegs>.parentTrigger(.edgeFalling) == .edgeRising)
        func maps(_ c: [Int], room: Int = 4) -> [IRQRangeMap]? {
            var out = FixedList<IRQRangeMap>(storage(room))
            return PDC<MockRegs>.maps(keep(c.flatMap { be32($0) }), controller: 3, into: &out) ? (0..<out.count).map { out[$0] } : nil
        }
        let m = maps([0, 745, 38, 171, 4104, 36])!
        check(m == [IRQRangeMap(controller: 3, first: 0, parentFirst: 777, count: 38),
                    IRQRangeMap(controller: 3, first: 171, parentFirst: 4104, count: 36)])
        for bad in [[0, 1], [0, 100, 0], [0, 980, 9], [0, 0, 1000], [0, 2000, 4], [0, 5100, 40], [2000, 10, 4]] { check(maps(bad) == nil) }
        check(maps([0, 1, 2, 4, 8, 2], room: 1) == nil)
    }

    static func clocks() {
        let r = MockRegs()
        r[0x100] = 1 << 31; r[0x200] = 1 << 31; r[0x300] = 1 << 31
        r.onWrite = { [unowned r] o, v in
            if o == 0x100 { r[o] = v & 1 != 0 ? 1 : 1 << 31 }
            if o == 0x500 { r[0x200] = v & 4 != 0 ? 0 : 1 << 31 }
            if o == 0x700 { r[o] = v & 1 != 0 ? v & 0x7fff_ffff : v | 1 << 31 }
        }
        var c = BranchClockController(regs: r, clocks: fixed([BranchClock(offset: 0x100, hertz: 1000),
            BranchClock(offset: 0x200, vote: 0x500, bit: 4, keepOn: true), BranchClock(offset: 0x300)]))
        check(!c.isRunning(0) && c.enable(clock: 0) == .success && c.isRunning(0))
        check(c.disable(clock: 0) == .success && !c.isRunning(0))
        check(c.enable(clock: 1) == .success && c.disable(clock: 1) == .success && c.isRunning(1) && r[0x500] == 4)
        check(c.enable(clock: 2) == .timedOut && c.enable(clock: 3) == .invalidArgument && c.disable(clock: 3) == .invalidArgument)
        check(c.rate(clock: 0) == 1000 && c.rate(clock: 1) == nil && c.setRate(clock: 0, hertz: 1000) == 1000 && c.setRate(clock: 0, hertz: 5) == nil)
        var rst = BitResetController(regs: r, offsets: fixed([0x600]))
        r[0x600] = 0x10
        check(rst.setReset(0, asserted: true) == .success && r[0x600] == 0x11 && rst.isAsserted(0) == true)
        check(rst.setReset(0, asserted: false) == .success && r[0x600] == 0x10)
        check(rst.setReset(1, asserted: true) == .invalidArgument && rst.isAsserted(1) == nil)
        var g = GDSCController(regs: r, offsets: fixed([0x700, 0x800]))
        r[0x700] = 0x0028_2001
        check(g.isPowered(domain: 0) == false && g.setPowered(domain: 0, true) == .success && r[0x700] == 0x8028_2000)
        check(g.setPowered(domain: 0, false) == .success && r[0x700] == 0x0028_2001)
        check(g.setPowered(domain: 1, true) == .timedOut && g.setPowered(domain: 2, true) == .invalidArgument && g.isPowered(domain: 2) == nil)
    }

    static func battery() {
        typealias P = PMICGlink<MockChannel, MockClock>
        check(name(P.channelName(onSystemController: true)) == "PMIC_RTR_SOCCP_APPS")
        let ch = MockChannel()
        var info = cat(words(0, 70000, 60000, 1, 15400, 0, 0, 7), zeros(36))
        var status = words(2, 30000, 30000, 15000, 1, 1, 3040)
        var ucsi = cat([0x10, 0x01], zeros(50))
        var before: [[UInt8]] = []
        ch.reply = { m in
            defer { before = [] }
            let owner = getLE(m, 0), op = getLE(m, 8)
            switch op {
            case 9: return before + [pmic(owner, op, info)]
            case 1: return before + [pmic(owner, op, status)]
            case 0x11: return before + [pmic(owner, op, ucsi)]
            case 0x12: return [pmic(owner, op, words(Int(m[12])))]
            default: return [pmic(owner, op)]
            }
        }
        var b = P(channel: ch, clock: fastClock(), scratch: bytes(1024))!
        check(P(channel: ch, clock: fastClock(), scratch: bytes(512)) == nil)
        check(b.enableNotifications() && ch.sent[0] == words(32778, 2, 4, 0, 0, 0, 0))
        let i = b.info()!
        check(ch.sent[1] == words(32778, 1, 9, 0))
        check(i.designCapacity == 70000 && i.fullCapacity == 60000 && i.designMillivolts == 15400 && i.cycles == 7 && !i.inMilliampHours)
        check(b.info() == i && ch.sent.count == 2)
        let s = b.status()!
        check(s.chargePercent == 50 && s.charging && s.externalPowerPresent && s.milliamps == 2000)
        check(b.reading()?.milliC == 30400)
        putLE(&info, 28, 8)
        ch.inbox = [pmic(32778, 7, words(0x80), type: 2)]
        b.poll()
        check(b.batteryChanged && b.info()?.cycles == 7)
        status = words(7, 3000, -15000, 15000, 0, 0, -550)
        before = [pmic(32778, 7, words(0x81), type: 2), pmic(32779, 0x13, words(2), type: 2)]
        let rd = b.reading()!
        check(rd.discharging && !rd.charging && rd.critical && !rd.external && rd.rate == 15000 && rd.milliC == -5500)
        check(!b.batteryChanged && b.portsChanged && b.info()?.cycles == 8)
        check(b.setChargeLimit(percent: 80) == .success && ch.sent.last == words(32778, 1, 0x48, 1, 80, 5))
        check(b.setChargeLimit(percent: 50) == .invalidArgument && b.setChargeLimit(percent: 101) == .invalidArgument)
        let out = bytes(528)
        check(b.read(into: out) == 48 && out[0] == 0x10 && !b.portsChanged && ch.sent.last == words(32779, 1, 0x11))
        ucsi = zeros(532)
        check(b.read(into: out) == 528)
        ucsi = cat(zeros(48), words(1))
        check(b.read(into: out) == nil)
        check(b.write(keep(zeros(48))) == .success && ch.sent.last == cat(words(32779, 1, 0x12), zeros(52)))
        check(b.write(keep([1] + zeros(527))) == .fault && ch.sent.last?.count == 544)
        check(b.write(keep(zeros(10))) == .invalidArgument)
        status = zeros(8)
        check(b.reading() == nil)
        ch.reply = nil
        check(b.status() == nil && b.setChargeLimit(percent: 80) == .timedOut && b.write(keep(zeros(48))) == .timedOut)
        let busy = BusyChannel()
        busy.inner.inbox = [pmic(32779, 0x13, words(2), type: 2)]
        busy.inner.reply = { m in [pmic(getLE(m, 0), getLE(m, 8))] }
        var c = PMICGlink(channel: busy, clock: fastClock(), scratch: bytes(1024))!
        check(c.setChargeLimit(percent: 90) == .success && c.portsChanged && busy.inner.sent == [words(32778, 1, 0x48, 1, 90, 5)])
    }

    static func aoss() {
        let r = MockRegs(0x400), bell = Bell()
        check(AOSSMailbox(regs: r, bell: bell, bellChannel: 0, clock: fastClock()) == nil)
        r[0] = 0x4d41_494c; r[4] = 1; r[0x0c] = 0xffff; r[0x34] = 0x100; r[0x38] = 0x3f0
        check(AOSSMailbox(regs: r, bell: bell, bellChannel: 0, clock: fastClock()) == nil)
        r[0x38] = 0x200
        var q = AOSSMailbox(regs: r, bell: bell, bellChannel: 5, clock: fastClock())!
        check(q.open() == .timedOut && r[0x24] == 0xffff_0000)
        var got = ""
        bell.onRing = {
            r[0x28] = r[0x24]
            if r[0x2c] == 0xffff { r[0x14] = 0xffff }
            if r[0x18] == 0xffff { r[0x30] = r[0x2c] }
            if r[0x200] == 64 {
                got = String(decoding: (0..<16).flatMap { le32(Int(r[0x204 + UInt64($0) * 4])) }.prefix { $0 != 0 }, as: UTF8.self)
                r[0x200] = 0
            }
        }
        check(q.open() == .success && r[0x10] == 0xffff && bell.rings.last == 5)
        check(q.send("{class: image, res: load_state}") == .success && got == "{class: image, res: load_state}")
        check(q.send(keep("hi")) == .success && got == "hi")
        check(q.send(keep([UInt8]())) == .invalidArgument && q.send(keep(zeros(64))) == .invalidArgument)
        bell.onRing = nil
        check(q.send("lost") == .timedOut && r[0x200] == 0)
        q.close()
        check(r[0x2c] == 0xffff_0000 && r[0x24] == 0xffff_0000)
    }

    static func geni() {
        var w = engine(0), r = engine(0)
        w[4] = 0x4002_0000
        check(GENI.version(wrapper: &w) == 0x4002_0000 && GENI.loaded(&r) == 0)
        let fw = geniFirmware(3)
        let image = elf([(3 << 21, geniFirmware(3, code: [9, 9, 9, 9])), (1 << 20, geniFirmware(3, code: [8, 8, 8, 8])),
                         (0, geniFirmware(2)), (0, fw)])
        check(array(GENI.firmware(keep(image), .i2c)!) == fw && GENI.firmware(keep(image), .spi) == nil)
        check(GENI.firmware(keep(Array(image.dropLast())), .i2c) == nil && GENI.firmware(keep(zeros(64)), .i2c) == nil)
        for (at, v) in [(0, 0), (4, 2), (18, 0xffff), (22, 0x100), (26, 60)] {
            var bad = fw
            putLE(&bad, at, v, 2)
            check(GENI.firmware(keep(elf([(0, bad)])), .i2c) == nil)
        }
        let img = keep(image)
        check(GENI.load(img, .spi, into: &r, wrapper: &w) == .unsupported)
        check(GENI.load(img, .i2c, into: &r, wrapper: &w) == .exhausted)
        r[0xe2c] = 512
        r[0x2008] = 1
        r.onWrite = { [unowned r] o, v in if o == 0x1000 { r[0x68] = v } }
        check(GENI.load(img, .i2c, into: &r, wrapper: &w) == .success && GENI.loaded(&r) == GENIProtocol.i2c.rawValue)
        check(r[0x1000] == 0x305 && r[0x1004] == 0x305 && r[0] == 0x12 && r[4] == 0x12)
        check((0..<4).map { r[0x1010 + $0 * 4] } == [0x11, 0x22, 0x33, 0x44] && r[0x104] == 0xaaaa && r[0x200] == 0xbbbb)
        check(r[0x814] == 14 && r[0x2000] == 1 && r[0x2004] == 1 && r[0x2008] == 0 && r[0x28] == 0x7f && w[0x120] == 1)
        // Fixed-function engines take the configuration without the code.
        var rom = engine(0)
        rom[0xe2c] = 1 << 12 | 1 << 15
        check(GENI.load(img, .i2c, into: &rom, wrapper: &w) == .fault && rom[0x1010] == 0 && rom[0x104] == 0xaaaa)
    }

    static func i2c() {
        let r = engine(3)
        var sent: [UInt32] = [], incoming: [UInt32] = [], outcome: UInt32 = 1
        r.onWrite = { [unowned r] o, v in
            switch o {
            case 0x600:
                if v >> 27 == 2 { r[0x804] = UInt32(incoming.count) }
                r[0x610] = v >> 27 == 1 && outcome == 1 ? 0 : outcome
            case 0x700: sent.append(v); if outcome == 1 && sent.count * 4 >= Int(r[0x26c]) { r[0x610] = 1 }
            case 0x604: r[0x610] = 0x20
            case 0x618: r[0x610] = 0
            default: break
            }
        }
        r.onRead = { [unowned r] o in
            guard o == 0x780 else { return nil }
            r[0x804] -= 1
            return incoming.removeFirst()
        }
        check(GENII2C(regs: engine(2), clock: fastClock(), version: 0x4000_0000) == nil)
        check(GENII2C(regs: r, clock: fastClock(), version: 0x4000_0000, hertz: 123) == nil)
        check(GENII2C(regs: engine(3, depth: 64), clock: fastClock(), version: 0x3000_0000) == nil)
        var bus = GENII2C(regs: r, clock: fastClock(), version: 0x4000_0000)!
        check(r[0x48] == 0x21 && r[0x278] == 5 << 20 | 11 << 10 | 22 && r[0x260] == 0x7f8fe)
        incoming = [0x0403_0201, 0x0605]
        let out = bytes(6), none = Bytes.emptyMutable
        check(bus.transfer(address: 0x2c, write: keep([1, 2, 3, 4, 5]), read: out) == .success)
        check(sent == [0x0403_0201, 5] && array(out) == [1, 2, 3, 4, 5, 6] && r[0x26c] == 5 && r[0x270] == 6)
        check(writes(r, 0x600) == [1 << 27 | 0x2c << 9 | 4, 2 << 27 | 0x2c << 9])
        check(bus.transfer(address: 0x50, write: Bytes.empty, read: none) == .success && r[0x600] == 4 << 27 | 0x50 << 9)
        check(bus.transfer(address: 0x80, write: Bytes.empty, read: none) == .invalidArgument)
        check(bus.transfer(address: 0x50, write: Bytes.empty, read: out) == .fault)
        outcome = 0x400
        check(bus.transfer(address: 0x50, write: keep([1]), read: out) == .fault && r[0x604] == 2 && r[0x600] >> 27 == 1)
        outcome = 0x2000
        check(bus.transfer(address: 0x50, write: keep([1]), read: none) == .busy)
        outcome = 0
        check(bus.transfer(address: 0x50, write: keep([1]), read: none) == .timedOut)
    }

    static func uart() {
        let r = engine(2)
        var fifo: [UInt32] = []
        r.onRead = { [unowned r] o in
            guard o == 0x780 else { return nil }
            r[0x804] -= 1
            if r[0x804] & 0xff == 0 { r[0x804] = 0 }
            return fifo.removeFirst()
        }
        r.onWrite = { [unowned r] o, _ in if o == 0x634 { r[o] = 0 } }
        check(GENIUART(regs: engine(3), version: 0x4000_0000, sourceHertz: 7_372_800, flowControl: false) == nil)
        var u = GENIUART(regs: r, version: 0x4000_0000, sourceHertz: 7_372_800, flowControl: false)!
        check(r[0x260] == 0x4380e)
        r[0x40] = 0x1000; fifo = [1]; r[0x804] = 1
        check(u.configure(baud: 115_200) == .success && fifo.isEmpty && writes(r, 0x634) == [2])
        check(r[0x48] == 0x41 && r[0x4c] == 0x41 && r[0x25c] == 2 && r[0x268] == 8 && r[0x630] == 1 << 27)
        check(u.configure(baud: 100) == .invalidArgument && u.configure(baud: 3_000_000) == .unsupported)
        check(u.configure(baud: 300_000) == .unsupported)
        r[0x40] = 0
        check(u.write(65) && r[0x270] == 1 && r[0x600] == 1 << 27 && r[0x700] == 65)
        r[0x40] = 1
        check(!u.write(66))
        check(u.read() == nil)
        fifo = [0x6463_6261, 0x6665]; r[0x804] = 1 << 31 | 2 << 28 | 2
        var got: [UInt8] = []
        while let c = u.read() { got.append(c) }
        check(String(decoding: got, as: UTF8.self) == "abcdef")
        let old = engine(2)
        var v = GENIUART(regs: old, version: 0x2000_0000, sourceHertz: 7_372_800, flowControl: true)!
        check(v.configure(baud: 115_200) == .success && old[0x48] == 0x21 && old[0x25c] == 0)
    }

    static func audio() {
        let pkt = gpr(0x0100_1000, 77, [1, 2, 3, 4])
        let p = GPRPacket(keep(pkt + [9]))!
        check(p.opcode == 0x0100_1000 && p.token == 77 && p.source == 1 && p.destination == 1 && array(p.payload) == [1, 2, 3, 4])
        check(GPRPacket(keep(Array(pkt.dropLast()))) == nil && GPRPacket(keep(zeros(10))) == nil)
        for h in [0x1c61, 0x1c50, 0x1060] { check(GPRPacket(keep(cat(words(h), zeros(24)))) == nil) }
        var w = ByteWriter(bytes(24))
        GPRPacket.header(&w, domain: 2, from: 5, to: 6, token: 7, opcode: 8, bytes: 4)
        check(array(w.written) == words(0x1c60, 0x302, 5, 6, 7, 8))
        let ch = MockChannel()
        var a = arena(), tiny = arena(100)
        check(AudioReach(channel: ch, clock: fastClock(), arena: &tiny) == nil)
        var ar = AudioReach(channel: ch, clock: fastClock(), arena: &a)!
        check(name(AudioReach<MockChannel, MockClock>.channelName) == "adsp_apps")
        var status = 0, extra: [[UInt8]] = []
        ch.reply = { m in
            defer { extra = [] }
            let t = getLE(m, 16), op = getLE(m, 20)
            if op == 0x0100_1021 { return [gpr(0x0200_1007, t, words(1))] }
            if op == 0x0100_100c && status == 0 { return [gpr(0x0200_1001, t, words(0xabc))] }
            return extra + [gpr(0x0200_1005, t + 1, words(op, 9)), gpr(0x0200_1005, t, words(op, status))]
        }
        func body() -> [UInt8] { Array(ch.sent.last![24...]) }
        check(ar.isReady())
        let graph = [UInt8](repeating: 7, count: 16)
        check(ar.open(keep(graph)) == .success && body() == cat(words(0, 0, 0, 16), graph))
        check(getLE(ch.sent.last!, 0) == 56 << 8 | 0x60 && getLE(ch.sent.last!, 20) == 0x0100_1000)
        check(ar.configure(keep(graph)) == .success && getLE(ch.sent.last!, 20) == 0x0100_1006)
        check(ar.open(keep(zeros(12))) == .invalidArgument && ar.configure(keep(zeros(4008))) == .invalidArgument)
        check(ar.step(.start, fixed([0x4001, 0x4002])) == .success && getLE(ch.sent.last!, 20) == 0x0100_1002)
        check(body() == words(0, 0, 0, 32, 1, 0x0800_1005, 16, 0, 2, 0x4001, 0x4002, 0))
        check(AudioGraphStep.flush.rawValue == 0x0100_1005 && ar.step(.stop, fixed([])) == .invalidArgument)
        check(ar.map(dma(5000, at: 0x1_2000_0000)) == 0xabc)
        check(body() == cat(halves(3, 1), words(0, 0x2000_0000, 1, 8192)))
        check(ar.map(dma(4096, at: 0x100)) == nil)
        check(ar.unmap(0xabc) == .success && getLE(ch.sent.last!, 20) == 0x0100_100d && body() == words(0xabc))
        check(ar.queue(port: 0x2001, endpoint: 0x6001, handle: 0xabc, address: 0x9000_0000, bytes: 4096, capture: false, tag: 3) == .success)
        check(ch.sent.last == cat(words(68 << 8 | 0x60, 0x302, 0x2001, 0x6001, 3, 0x0400_100a, 0x9000_0000, 0, 0xabc, 4096), zeros(28)))
        check(ar.queue(port: 1, endpoint: 2, handle: 3, address: 4, bytes: 5, capture: true, tag: 4) == .success)
        check(ch.sent.last?.count == 56 && getLE(ch.sent.last!, 20) == 0x0400_100b)
        check(ar.queue(port: 1, endpoint: 2, handle: 3, address: 4, bytes: 5, capture: true, tag: 0x8000_0000) == .invalidArgument)
        extra = [gpr(0x0500_1005, 3)]
        status = 2
        check(ar.open(keep(graph)) == .fault && ar.lastStatus == 2 && ar.map(dma(4096)) == nil)
        ch.inbox = [zeros(5), gpr(0x0500_1004, 4)]
        check(ar.completed() == 3 && ar.completed() == 4 && ar.completed() == nil)
        ch.reply = nil
        check(!ar.isReady() && ar.lastStatus == .max)
    }

    static func secureMonitor() {
        typealias M = QualcommSecureMonitor<Monitor>
        let c = Monitor()
        var m = M(conduit: c)
        check(M.function(service: 2, command: 5) == 0x4200_0205 && M.function(owner: 50, service: 6, command: 2, fast: true) == 0xf200_0602)
        check(smc(-12).status == -12 && M.status(smc(0)) == .success && M.status(smc(0, 1)) == .denied)
        check(M.status(smc(-4)) == .unsupported && M.status(smc(-2)) == .invalidArgument && M.status(smc(2)) == .busy)
        c.script = [SecureCallFrame(1, 0, 0, 0, 0, 0, 0x77), smc(-12), smc(0, 5)]
        check(m.call(0x4200_0001, 2, 10, 11).x1 == 5 && c.pauses == [30])
        check(c.calls[1] == SecureCallFrame(1, 2, 10, 11, 0, 0, 0x77) && c.calls[2] == SecureCallFrame(0x4200_0001, 2, 10, 11))
        m.busyRetries = 2
        c.handler = { _ in smc(-12) }
        check(m.shutdown(1) == .busy && m.lastStatus == -12 && c.pauses.count == 3)
        c.handler = { f in f.x0 == 0x4200_0601 || f.x0 == 0x4200_0207 ? smc(0, 1) : smc(0) }
        check(m.supportsPeripheral(18))
        check(c.calls.suffix(2) == [SecureCallFrame(0x4200_0601, 1, 0x0200_0207), SecureCallFrame(0x4200_0207, 1, 18)])
        let region = MMIORange(base: 0x9000_0000, length: 0x2000)
        check(m.initializeImage(1, metadata: 0x8000_0000) == .success && c.calls.last == SecureCallFrame(0x4200_0201, 0x82, 1, 0x8000_0000))
        check(m.setupMemory(1, region) == .success && c.calls.last == SecureCallFrame(0x4200_0202, 3, 1, 0x9000_0000, 0x2000))
        check(m.authenticateAndReset(1) == .success && c.calls.last == SecureCallFrame(0x4200_0205, 1, 1))
        check(m.shutdown(1) == .success && c.calls.last == SecureCallFrame(0x4200_0206, 1, 1))
        check(m.enableSharedBridges() == .success && c.calls.last == SecureCallFrame(0x4200_0c1c))
        check(m.deleteSharedBridge(0x55) == .success && c.calls.last == SecureCallFrame(0x4200_0c1d, 1, 0x55))
        c.handler = { _ in smc(0, 0, 0x55) }
        check(m.createSharedBridge(region) == 0x55)
        check(c.calls.last == SecureCallFrame(0x4200_0c1e, 4, 0x9000_0006, 0x9000_0006, 0x2200, 3))
        check(m.createSharedBridge(MMIORange(base: 0x1000, length: 0x800)) == nil)
        check(!m.isAvailable(service: 2, command: 1) && m.enableSharedBridges() == .unsupported)
        c.handler = { f in smc(0, f.x0 == 0x4200_0601 ? 1 : 4) }
        check(m.enableSharedBridges() == .unsupported && m.createSharedBridge(region) == nil && m.shutdown(1) == .denied)
    }

    static func qtee() {
        typealias Q = QTEEClient<Monitor>
        let c = Monitor(), req = dma(8192, at: 0x8000_0000), cb = dma(4096, at: 0x8001_0000)
        var m = QualcommSecureMonitor(conduit: c)
        c.script = [smc(-1), smc(-2)]
        check(!Q.isPresent(&m) && Q.isPresent(&m) && c.calls[0] == SecureCallFrame(0x7200_0602, 0x224))
        check(Q(monitor: m, request: dma(2048), callback: cb) == nil && Q(monitor: m, request: req, callback: dma(4096, at: 8)) == nil)
        var q = Q(monitor: m, request: req, callback: cb)!
        let b = req.cpu, k = cb.cpu
        var call = QTEECall(0x40, 3)
        call.input0 = keep([1, 2, 3]); call.input1 = keep([4]); call.output = bytes(8); call.objectIn = 0x50; call.wantsObject = true
        c.handler = { f in
            check(f == SecureCallFrame(0x7200_0602, 0x224, 0x8000_0000, 4096, 0x8001_0000, 4096))
            check(Array(b[0..<52]) == words(0x40, 3, 0x1112, 56, 3, 64, 1, 72, 8, 0x50, 0, 0, 0))
            check(Array(b[56..<59]) == [1, 2, 3] && b[64] == 4)
            b[72] = 9; b[73] = 8; w32(b, 32, 2); w32(b, 44, 0x60)
            return smc(0)
        }
        check(q.invoke(&call) == .success && call.outputLength == 2 && call.objectOut == 0x60 && call.output![1] == 8)
        check(c.flushes >= 3 && b.allSatisfy { $0 == 0 })
        var big = QTEECall(0x40, 1)
        big.input0 = keep(zeros(5000))
        c.handler = { f in check(f.x3 == 8192); return smc(0) }
        check(q.invoke(&big) == .success)
        big.input0 = keep(zeros(9000))
        var plain = QTEECall(0x40, 1), wide = QTEECall(0x40, 0x10000)
        check(q.invoke(&big) == .invalidArgument && q.invoke(&wide) == .invalidArgument)
        for (code, want): (Int64, DriverStatus) in [(2, .unsupported), (-99, .busy), (-96, .notReady), (11, .denied)] {
            c.script = [smc(0, 0, code)]
            check(q.invoke(&plain) == want && Int64(q.lastResult) == code)
        }
        c.handler = { _ in w32(b, 16, 9); return smc(0) }
        var o = QTEECall(0x40, 1)
        o.output = bytes(8)
        check(q.invoke(&o) == .fault)
        c.handler = { _ in w32(b, 12, 0x8000_0001); return smc(0) }
        var oo = QTEECall(0x40, 1)
        oo.wantsObject = true
        check(q.invoke(&oo) == .fault)
        // Callbacks: yield, sleep, malformed sleep, unknown object.
        var pending = [words(0, 0x8000_0000, 1, 0), words(0, 0x8000_0000, 2, 1, 24, 4, 5000),
                       words(0, 0x8000_0000, 2, 1, 4096, 4), words(0, 0x8000_0005, 1, 0)]
        var answers: [Int32] = []
        c.handler = { f in
            if f.x0 == 0x7200_0601 {
                check(f == SecureCallFrame(0x7200_0601, 0x22, 0x8001_0000, 4096))
                answers.append(Int32(truncatingIfNeeded: r32(k, 0)))
            }
            guard !pending.isEmpty else { return smc(0) }
            k.copyBytes(from: pending.removeFirst())
            return smc(0, 3)
        }
        check(q.invoke(&plain) == .success && q.callbacks == 4 && answers == [0, 0, -96, -96] && c.pauses == [1000])
        var inv = Invoker()
        inv.reply = { obj, r in obj == 0x20 && r == words(10) ? words(0x0440_1002) : nil }
        check(inv.version() == 0x0440_1002)
        check(inv.log.map { [$0.0, $0.1] } == [[1, 5], [0x10, 0], [0x10, 0xffff], [0x20, 0], [0x20, 0xffff]])
        inv.log = []
        inv.release(1)
        check(inv.log.isEmpty && inv.open(service: 5) == nil && inv.log.last?.1 == 0xffff)
    }

    static func tpm() {
        let inv = Invoker()
        var kind = 0x6654_504d, versionStatus = 0, declared = 12
        inv.reply = { _, r in
            if r[0] == 0x80 { return cat(be16(0x8001), be32(declared), zeros(8)) }
            switch getLE(r, 0) {
            case 0x1000: return words(versionStatus, 0, 0x20000)
            case 0x80000: return words(0, 0, kind)
            default: return words(0, 0)
            }
        }
        let cmd = keep(cat(be16(0x8001), be32(12), be32(0x17b), be16(16))), out = bytes(64)
        var t = QTEETPMTransport(invoker: inv)
        check(t.interface == .trustedApplication && t.transact(command: cmd, response: out) == nil)
        check(t.open() == .success && t.kind == .firmware && t.version == 0x20000 && t.service == 0x30)
        check(inv.requests == [words(0x1000), words(0x80000)])
        check(t.transact(command: cmd, response: out) == 12 && inv.requests.count == 3)
        check(t.transact(command: keep(words(0x1000, 0, 0)), response: out) == nil && t.transact(command: keep([0x80, 1]), response: out) == nil)
        declared = 40
        check(t.transact(command: cmd, response: out) == nil)
        declared = 10
        t.close()
        check(t.kind == .unknown && t.service == 0 && inv.log.last! == (0x30, 0xffff))
        kind = 0x6454_504d
        check(t.open() == .success && t.kind == .discrete)
        inv.requests = []
        check(t.transact(command: cmd, response: out) == 10 && inv.requests == [words(2, 1), array(cmd), words(2, 0)])
        t.close()
        kind = 1
        check(t.open() == .unsupported && t.service == 0)
        versionStatus = 1
        check(t.open() == .fault && t.service == 0)
        inv.services = [:]
        check(t.open() == .unsupported)
    }
}
