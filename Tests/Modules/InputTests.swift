import SwiftOSDriverCore

// MARK: - Helpers and stand-ins

func fastClock() -> MockClock { let c = MockClock(); c.step = 2000; return c }
func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
func ramp(_ n: Int, _ seed: Int = 0) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ seed) } }
func writes(_ r: MockRegs, _ o: UInt64) -> [UInt32] { r.writes.filter { $0.0 == o }.map { $0.1 } }
func word(_ b: [UInt8]) -> UInt32 { UInt32(getLE(b + zeros(4), 0)) }
func chunks(_ b: [UInt8]) -> [[UInt8]] { stride(from: 0, to: b.count, by: 4).map { Array(b[$0..<min($0 + 4, b.count)]) } }

func xfer<B: I2CController>(_ bus: inout B, _ a: UInt16, _ w: [UInt8], _ n: Int = 0) -> (DriverStatus, [UInt8]) {
    var out = zeros(n)
    let s = withBytes(w) { wb in withMutableBytes(&out) { bus.transfer(address: a, write: wb, read: $0) } }
    return (s, out)
}

/// A device on an I2C bus. Nil refuses the address.
protocol Target: AnyObject { func handle(_ w: [UInt8], _ n: Int) -> [UInt8]? }

final class Bus: I2CController {
    var targets: [UInt16: Target] = [:]
    var log: [([UInt8], Int)] = []
    init(_ a: UInt16, _ t: Target) { targets[a] = t }
    func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        log.append((Array(write), read.count))
        guard let r = targets[address]?.handle(Array(write), read.count) else { return .fault }
        read.copyBytes(from: (r + zeros(read.count)).prefix(read.count))
        return .success
    }
}

/// Joins a held write and the read after it into one exchange.
final class Wire {
    var targets: [UInt16: Target] = [:]
    var held: [UInt8] = []
    var stretches = 0
    func write(_ a: UInt16, _ d: [UInt8], hold: Bool) -> Bool {
        guard let t = targets[a] else { return false }
        if hold { held = d; stretches += 1; return true }
        return t.handle(d, 0) != nil
    }
    func read(_ a: UInt16, _ n: Int) -> [UInt8]? {
        defer { held = [] }
        guard let r = targets[a]?.handle(held, n) else { return nil }
        return Array((r + zeros(n)).prefix(n))
    }
}

final class Echo: Target {
    var memory = ramp(300, 3)
    var last: [UInt8] = []
    func handle(_ w: [UInt8], _ n: Int) -> [UInt8]? {
        if !w.isEmpty { last = w }
        return Array(memory.dropFirst(Int(last.first ?? 0)).prefix(n))
    }
}

/// A GENI serial engine with FIFOs of limited depth.
final class Engine {
    let r = MockRegs(0x4000)
    let proto: UInt32
    let depth: Int
    var wire = Wire()
    var tx: [UInt32] = [], rx: [[UInt8]] = []
    var op: UInt32 = 0, param: UInt32 = 0
    var sent: [UInt8] = [], want = 0, produced = 0
    var source: [UInt8] = []
    var commands: [UInt32] = []
    var controls: [UInt32] = []
    var hang = false, ignoreCancel = false, ignoreAbort = false
    var failWith: UInt32 = 0
    var endOnFail = true
    var shortBy = 0
    var loop = false

    init(_ proto: UInt32, depth: Int = 16) {
        self.proto = proto; self.depth = depth
        r[0x68] = proto << 8 | 1
        r[0xe24] = UInt32(depth) << 16; r[0xe28] = UInt32(depth) << 16
        r.onWrite = { [unowned self] o, v in wrote(o, v) }
        r.onRead = { [unowned self] o in read(o) }
    }

    var active: Bool { r[0x40] & 1 != 0 }
    var address: UInt16 { UInt16((param >> 9) & 0x7f) }

    func finish(_ st: UInt32 = 1) { r[0x40] &= ~1; r[0x610] |= st; tx = [] }

    func wrote(_ o: UInt64, _ v: UInt32) {
        switch o {
        case 0x618: r[0x610] &= ~v
        case 0x648: r[0x640] &= ~v
        case 0x630: r[0x40] |= 0x1000
        case 0x634: r[o] = 0; r[0x40] &= ~0x1000
        case 0x604:
            controls.append(v)
            if v == 4 && !ignoreCancel { finish(0x10) }
            if v == 2 && !ignoreAbort { finish(0x20) }
        case 0x700:
            check(active && tx.count < depth, "transmit overflow")
            tx.append(v)
        case 0x600:
            check(!active, "command while busy")
            commands.append(v)
            op = v >> 27; param = v & 0x7ff_ffff
            sent = []; produced = 0; source = []; r[0x40] |= 1
            if hang { return }
            if failWith != 0 {
                r[0x610] |= failWith
                if endOnFail { finish(failWith) }
                return
            }
            switch proto {
            case 2: want = Int(r[0x270])
            case 3:
                if op == 1 { want = Int(r[0x26c]) }
                else if op == 2 {
                    want = Int(r[0x270])
                    guard let d = wire.read(address, want) else { finish(0x409); return }
                    source = Array(d.dropLast(shortBy))
                } else { finish(wire.targets[address] != nil ? 1 : 0x409) }
            default:
                want = Int(op & 1 != 0 ? r[0x26c] : r[0x270])
                if op == 2 { source = ramp(want, 100) }
            }
        default: break
        }
    }

    func read(_ o: UInt64) -> UInt32? {
        switch o {
        case 0x800: return UInt32(tx.count)
        case 0x804:
            guard let l = rx.last else { return 0 }
            let tail: UInt32 = proto == 2 && l.count < 4 ? 1 << 31 | UInt32(l.count) << 28 : 0
            return tail | UInt32(rx.count)
        case 0x780: return word(rx.removeFirst())
        default: return nil
        }
    }

    /// Moves a few words, as time passes.
    func tick() {
        guard active, !hang, failWith == 0 else { return }
        let transmits = proto == 2 || op & 1 != 0
        if transmits {
            for _ in 0..<3 where !tx.isEmpty {
                let b = Array(le(UInt64(tx.removeFirst()), 4).prefix(want - sent.count))
                sent += b
                if (proto == 1 && op & 2 != 0) || loop {
                    check(rx.count < depth, "receive overflow")
                    rx.append(loop ? b : b.map { ~$0 })
                }
            }
            guard sent.count == want else { return }
            if proto == 3 && !wire.write(address, sent, hold: param & 4 != 0) { finish(0x409) } else { finish() }
        } else {
            for _ in 0..<3 where produced < source.count && rx.count < depth {
                let e = min(produced + 4, source.count)
                rx.append(Array(source[produced..<e])); produced = e
            }
            if produced == source.count { finish() }
        }
    }

    func clock() -> MockClock {
        let c = MockClock()
        c.step = 500
        c.onTick = { [unowned self] in tick() }
        return c
    }
}

/// One GPI instance bound to an I2C engine.
final class GPISim {
    let r = MockRegs(0x60000)
    let base: UInt64
    let rings: MockDMA, payload: MockDMA
    var wire = Wire()
    var log: [String] = []
    var pos = [0, 0], ev = 0
    var seen: [[UInt32]] = []
    var config: [UInt32] = []
    var ignore: Set<UInt32> = []
    var hang = false, immediate = false, notice = false, errorCode = false
    var shortBy = 0
    var rxReady = false

    init(instance: Int = 1, rings: MockDMA, payload: MockDMA? = nil) {
        base = 0x10000 + 0x4000 * UInt64(instance)
        self.rings = rings; self.payload = payload ?? rings
        r.onWrite = { [unowned self] o, v in
            check(o >= base && o < base + 0x4000, "write outside instance")
            wrote(o - base, v)
        }
    }
    subscript(_ o: UInt64) -> UInt32 {
        get { r[base + o] }
        set { r[base + o] = newValue }
    }
    func state(_ c: UInt64) -> UInt32 { (self[c] >> 20) & 0xf }
    func set(_ c: UInt64, _ s: UInt32) { self[c] = self[c] & ~0xf0_0000 | s << 20 }
    func addr(_ c: UInt64) -> UInt64 { UInt64(self[c + 8]) | UInt64(self[c + 12]) << 32 }

    func wrote(_ o: UInt64, _ v: UInt32) {
        switch o {
        case 0, 0x80, 0x1000: set(o, 1)
        case 0x30a0: self[0x3090] &= ~v
        case 0x30a4: self[0x3094] &= ~v
        case 0x3110: self[0x3100] &= ~v
        case 0x3128: self[0x3118] &= ~v
        case 0x100c: self[0x1010] = self[0x1008]
        case 0x3010:
            let op = v >> 24
            log.append("ev\(op)")
            if ignore.contains(op) { return }
            set(0x1000, op == 0 ? 1 : 0); ev = 0
            self[0x3094] |= 1
        case 0x3008:
            let op = v >> 24, ch = Int(v & 0xff), c = UInt64(ch) * 0x80
            log.append("\(op):\(ch)")
            if ignore.contains(op) { return }
            switch op {
            case 0: check(state(0x1000) == 1 && state(c) == 0); set(c, 1)
            case 1: check(state(c) == 1 && self[c + 4] == 1024); set(c, 2)
            case 2: check(state(c) == 2); set(c, 3)
            case 9: check(state(c) != 2); set(c, 1); pos[ch] = 0; rxReady = false
            case 10: set(c, 0)
            default: check(false)
            }
            self[0x3090] |= 1 << UInt32(ch)
        case 0x2008: rxReady = true
        case 0x2000: run(Int((v - self[8]) / 16))
        default: break
        }
    }

    func element(_ ch: Int, _ i: Int) -> [UInt32] {
        let a = addr(UInt64(ch) * 0x80) + UInt64(i * 16)
        return (0..<4).map { rings.r32(a + UInt64($0 * 4)) }
    }

    func event(_ w0: UInt32, _ w1: UInt32, _ w2: UInt32, _ w3: UInt32) {
        let a = addr(0x1000) + UInt64(ev * 16)
        check(UInt32(truncatingIfNeeded: a) != self[0x2100], "event ring full")
        for (i, w) in [w0, w1, w2, w3].enumerated() { rings.w32(a + UInt64(i * 4), w) }
        ev = (ev + 1) % 128
        self[0x1010] = self[0x1008] + UInt32(ev * 16)
    }

    func complete(_ ch: Int, _ i: Int, _ n: Int, code: UInt32 = 2, status: UInt32 = 0) {
        let a = addr(UInt64(ch) * 0x80) + UInt64(i * 16)
        event(UInt32(truncatingIfNeeded: a), UInt32(a >> 32), UInt32(n) | code << 24, status | 0x22 << 16 | UInt32(ch) << 24)
    }

    func refuse(_ ch: Int, _ i: Int) {
        if notice { event(0x408, 0, 0, 0x31 << 16) }
        else if errorCode { complete(ch, i, 0, code: 16) }
        else { complete(ch, i, 0, status: 0x40) }
    }

    func run(_ end: Int) {
        check(state(0) == 2 && state(0x80) == 2)
        if hang { return }
        var go: [UInt32] = []
        while pos[0] != end {
            let i = pos[0], e = element(0, i)
            pos[0] = (i + 1) % 64
            seen.append(e)
            let target = UInt16((e[0] >> 8) & 0x7f)
            switch (e[3] >> 16) & 0xff {
            case 0x22: config = e
            case 0x20:
                go = e
                guard e[0] & 0x1f == 2 else { continue }
                check(rxReady && e[3] & 0x800 != 0, "receive buffer not ready")
                rxReady = false
                complete(0, i, 0, code: 4)
                let j = pos[1], d = element(1, j), n = Int(e[2])
                pos[1] = (j + 1) % 64
                check(d[2] == e[2])
                guard let out = wire.read(target, n) else { refuse(1, j); continue }
                let got = Array(out.dropLast(shortBy))
                if immediate {
                    let b = got + zeros(8)
                    event(UInt32(getLE(b, 0)), UInt32(getLE(b, 4)), UInt32(got.count) | UInt32(j) << 8 | 2 << 24, 0x30 << 16 | 1 << 24)
                } else {
                    payload.write(UInt64(d[0]) | UInt64(d[1]) << 32, got)
                    complete(1, j, got.count)
                }
            case 0x10:
                let n = Int(e[2]), data = payload.read(UInt64(e[0]) | UInt64(e[1]) << 32, n)
                if wire.write(UInt16((go[0] >> 8) & 0x7f), data, hold: go[0] & (1 << 26) != 0) { complete(0, i, n) }
                else { refuse(0, i) }
            default: check(false, "unknown element")
            }
        }
    }
}

final class Controller: Target {
    var ram = zeros(256)
    var events: [UInt8] = []
    var reply: UInt8 = 0
    var fan: UInt8 = 32
    var clock: MockClock
    var at: UInt64 = 0
    var written: [Int] = []
    var dead = false

    init(_ c: MockClock) {
        clock = c
        for (i, t) in [40, 55, 0, 30, 200, 35].enumerated() { ram[0x12 + i] = UInt8(t) }
        ram[0x1c] = 0xa1; ram[0x03] = 0x80
    }

    func handle(_ w: [UInt8], _ n: Int) -> [UInt8]? {
        if dead { return nil }
        if w.first == 2 {
            check(w.count == 8 && n == 0 && w[4...] == [0, 0, 0, 0])
            at = clock.t
            let a = Int(w[2])
            switch w[1] {
            case 0xb0: reply = ram[a]
            case 0xb1: ram[a] = w[3]; written.append(a); reply = 0
            case 0x46: check(a == 0x81); reply = fan
            case 0x84: reply = events.isEmpty ? 0 : events.removeFirst()
            default: check(false, "unknown command")
            }
            return []
        }
        check(w == [1] && n == 6 && clock.t - at >= 2000)
        return [reply, 0xee, 0xee, 0xee, 0xee, 0xee]
    }
}

// MARK: - HID stand-ins

let keyboardHID = hexBytes("0501 0906 a101 8532 0507 19e0 29e7 1500 2501 7501 9508 8102 9501 7508 8103"
    + "9505 7501 0508 1901 2905 9102 9501 7503 9103 9506 7508 1500 25e7 0507 1900 29e7 8100 c0"
    + "050c 0901 a101 8533 1900 2a3c02 1500 263c02 7510 9501 8100 c0"
    + "0501 090c a101 8534 1500 2501 09c6 9501 7501 8106 7507 8103 c0")

// Confidence, tip, six bits of id, then 16-bit x and y: five bytes.
let fingerHID = hexBytes("050d 0922 a102 1500 2501 0947 0942 9502 7501 8102 9501 7506 253f 0951 8102"
    + "0501 1500 26e803 7510 550e 6511 0930 3500 46e803 8102 462c01 26ee02 0931 8102 c0 5500 6500 4500")
let mouseHID = hexBytes("0501 0902 a101 8502 0901 a100 0509 1901 2902 1500 2501 7501 9502 8102 9506 8103"
    + "0501 0930 0931 1581 257f 7508 9502 8106 c0 c0")
let padHID = mouseHID + hexBytes("050d 0905 a101 8503") + fingerHID + fingerHID
    + hexBytes("550c 660110 47ffff0000 27ffff0000 7510 9501 050d 0956 8102 0954 257f 9501 7508 8102"
        + "0509 0901 2501 7501 9501 8102 9507 8103"
        + "050d 8508 0955 0959 7504 9502 250f b102"
        + "850d 0960 7501 9501 1500 2501 b102 9507 b103"
        + "0600ff 8507 09c5 1500 26ff00 7508 960001 b102 c0"
        + "050d 090e a101 8504 0922 a102 0952 1500 250a 7508 9501 b102 c0"
        + "0922 a100 8514 0957 0958 7501 9502 2501 b102 9506 b103 c0 c0")

func finger(_ id: Int, _ x: Int, _ y: Int, down: Bool = true, sure: Bool = true) -> [UInt8] {
    [UInt8(id << 2 | (down ? 2 : 0) | (sure ? 1 : 0))] + le16(x) + le16(y)
}
func frame(_ count: Int, _ f: [[UInt8]], button: Bool = false) -> [UInt8] {
    let body = f.flatMap { $0 }
    return [3] + body + zeros(10 - body.count) + [0, 0, UInt8(count), button ? 1 : 0]
}

func layout(_ d: [UInt8], room: Int = 128) -> HIDLayout? { var a = arena(1 << 16); return HIDLayout(keep(d), arena: &a, fields: room) }
func decoder(_ d: [UInt8]) -> HIDDecoder { var a = arena(1 << 16); return HIDDecoder(layout: layout(d)!, arena: &a)! }
func drain(_ d: inout HIDDecoder) -> [InputSignal] {
    var out: [InputSignal] = []
    while let s = d.next() { out.append(s) }
    return out
}
func feed(_ d: inout HIDDecoder, _ r: [UInt8]) -> [InputSignal]? { withBytes(r, { d.feed($0) }) ? drain(&d) : nil }
func fields(_ l: HIDLayout) -> [HIDField] { (0..<l.fields.count).map { l.fields[$0] } }
func key(_ u: UInt32, _ d: Bool) -> InputSignal { .key(usage: u, down: d) }
func touch(_ id: UInt8, _ x: Int32, _ y: Int32, _ d: Bool = true) -> InputSignal { .contact(id: id, x: x, y: y, down: d) }

final class HIDTarget: Target {
    var desc: [UInt8]
    let report: [UInt8]
    var queue: [[UInt8]] = []
    var features: [UInt8: [UInt8]] = [:]
    var fetched: [UInt8] = []
    var outputs: [[UInt8]] = []
    var log: [String] = []
    var awake = false, confirms = true, refuseSet = false, dead = false
    var nacks = 0, reads = 0
    var resources: MockResources?
    var clock: MockClock?
    var firstAccess: UInt64?

    init(_ report: [UInt8], vendor: Int = 0x06cb, product: Int = 0xcfd8) {
        self.report = report
        desc = [30, 0x100, report.count, 0x21, 0x24, 40, 0x25, 8, 0x22, 0x23, vendor, product, 1, 0, 0].flatMap(le16)
        features = [8: [0x05], 7: ramp(256), 4: [0], 20: [0], 13: [1]]
    }

    func post(_ r: [UInt8]) { queue.append(le16(r.count + 2) + r) }

    func handle(_ w: [UInt8], _ n: Int) -> [UInt8]? {
        if dead { return nil }
        if let resources { check(resources.has("supply vdd on") && resources.pins["reset"] != true, "access before power") }
        if firstAccess == nil { firstAccess = clock?.t }
        if w.isEmpty {
            reads += 1
            return queue.isEmpty ? [0xff, 0xff] : queue.removeFirst()
        }
        switch getLE(w, 0, 2) {
        case 0x20: return desc
        case 0x21: return report
        case 0x25: outputs.append(Array(w[2...])); return []
        case 0x22: break
        default: return nil
        }
        var id = w[2] & 0xf, o = 4
        if id == 15 { id = w[4]; o = 5 }
        switch w[3] {
        case 8:
            if nacks > 0 { nacks -= 1; return nil }
            awake = w[2] == 0; log.append(awake ? "on" : "off")
        case 1:
            check(awake)
            log.append("reset"); features[4] = [0]
            if confirms { queue.append([0, 0]) }
        case 2:
            check(w[2] >> 4 == 3 && getLE(w, o, 2) == 0x23)
            fetched.append(id)
            guard let f = features[id] else { return nil }
            return le16(f.count + 3) + [id] + f
        case 3:
            check(w[2] >> 4 == 3 && getLE(w, o, 2) == 0x23 && getLE(w, o + 2, 2) == w.count - o - 2 && w[o + 4] == id)
            if refuseSet { return nil }
            features[id] = Array(w[(o + 5)...])
        default: return nil
        }
        return []
    }
}

final class Line: GPIOController {
    var lineCount: UInt32 = 100
    let target: HIDTarget
    var activeLow = true
    init(_ t: HIDTarget) { target = t }
    func configure(line: UInt32, direction: PinDirection, pull: PinPull) -> DriverStatus { .success }
    func read(line: UInt32) -> Bool? { target.queue.isEmpty == activeLow }
    func write(line: UInt32, high: Bool) -> DriverStatus { .unsupported }
    func configureInterrupt(line: UInt32, trigger: InterruptTrigger, enabled: Bool) -> DriverStatus { .unsupported }
}

typealias Device = HIDDevice<Bus, Line, MockResources, MockClock>

func device(_ t: HIDTarget, _ res: MockResources = MockResources(), delay: UInt32 = 0, wakes: Bool = false,
            trigger: InterruptTrigger = .levelLow) -> Device {
    var m = MachineInput(.unknown, device: 0)
    m.i2c = MachineI2C(bus: 0, address: 0x2c); m.descriptor = 0x20
    m.interrupt = InterruptRoute(domain: .secondary, number: 3, trigger: trigger)
    m.powerOnMilliseconds = delay; m.wakes = wakes
    let c = fastClock(), line = Line(t)
    line.activeLow = trigger != .levelHigh
    t.resources = res; t.clock = c
    var a = arena(Device.memoryBytes)
    return Device(m, bus: Bus(0x2c, t), gpio: line, resources: res, clock: c, arena: &a)!
}

func drain<S: InputSource>(_ d: inout S) -> [InputSignal] {
    var out: [InputSignal] = []
    while let s = d.next() { out.append(s) }
    return out
}

func point(_ p: inout InputPointer, _ t: UInt64, _ s: [InputSignal]) -> [InputSignal] {
    for e in s { p.feed(e, now: t) }
    p.feed(.sync, now: t)
    var out: [InputSignal] = []
    while let e = p.next() { if e != .sync { out.append(e) } }
    return out
}

// MARK: - Tests

@main struct InputTests {
    static func main() {
        clocks(); firmware(); i2c(); uart(); spi()
        gpi(); gpiI2C(); controller()
        layouts(); decoding(); devices(); keyboard(); pointer()
        print("input tests: \(checksRun) checks passed")
    }

    static func clocks() {
        var t = GENIClockTable()
        check(t.exact(1) == nil && t.atMost(1000) == nil && t.nearest(1000) == nil)
        for (i, r) in [7_372_800, 14_745_600, 19_200_000, 48_000_000, 100_000_000].enumerated() { t.set(i, hertz: UInt32(r)) }
        t.set(9, hertz: 5)
        check(t.selectable && t.rate(9) == 0 && t.rate(-1) == 0)
        check(t.exact(19_200_000) == GENIClockChoice(slot: 2, sourceHertz: 19_200_000))
        check(GENI.i2cSource(t)?.slot == 2 && GENI.i2cSource(GENIClockTable(fixed: 32_000_000))?.sourceHertz == 32_000_000)
        check(GENI.i2cSource(GENIClockTable(fixed: 5)) == nil)
        check(t.atMost(50_000_000)?.hertz == 50_000_000 && t.atMost(50_000_000)?.slot == 4)
        check(t.atMost(24_000_000) == GENIClockChoice(slot: 3, sourceHertz: 48_000_000, divider: 2))
        check(t.atMost(100) == nil && t.atMost(0) == nil)
        check(t.nearest(1_843_200) == GENIClockChoice(slot: 0, sourceHertz: 7_372_800, divider: 4))
        check(t.nearest(400_000_000) == nil)

        var gcc = MockRegs(0x1f_0000)
        let g: UInt64 = 0xb3150
        gcc[g + 0x14] = 1 | 2 << 1
        gcc[g + 0x1c] = 0x2600; gcc[g + 0x5c] = 384; gcc[g + 0x9c] = ~(15625 - 384) & 0xffff
        gcc[g + 0x20] = 0
        gcc[g + 0x24] = 0x10b
        gcc[g + 0x28] = 0x607
        gcc[g + 0x2c] = 0x300
        gcc[g + 0x30] = 0x2600
        let d = GENIClockTable.glymur(gcc: &gcc, engine: 0xa8_4000)!
        check(d.selectable && d.current == 2)
        check((0..<6).map { d.rate($0) } == [7_372_800, 19_200_000, 100_000_000, 75_000_000, 0, 0])
        gcc[0x287a0 + 4] = 0x109; gcc[0x2828c] = 3
        let f = GENIClockTable.glymur(gcc: &gcc, engine: 0xb8_8000)!
        check(!f.selectable && f.rate(0) == 30_000_000 && f.rate(1) == 0)
        check(GENIClockTable.glymur(gcc: &gcc, engine: 0x1000) == nil && GENIClockTable.glymur(gcc: &gcc, engine: 0xa8_4004) == nil)
        var small = MockRegs(0x1000)
        check(GENIClockTable.glymur(gcc: &small, engine: 0xa8_4000) == nil)
        check(GENIClockTable(generator: &small, at: 0xf80) == nil)
    }

    static func firmware() {
        let fw = Array("SEFW".utf8) + le32(1) + le32(0x4002_0000) + [3, 5, 0x12, 4, 28, 0, 44, 44].flatMap(le16)
            + [1, 2, 3, 4].flatMap(le32)
        var h = zeros(52)
        h.replaceSubrange(0..<7, with: [0x7f, 0x45, 0x4c, 0x46, 1, 1, 1])
        putLE(&h, 28, 52); putLE(&h, 42, 32, 2); putLE(&h, 44, 1, 2)
        let image = keep(h + [1, 84, 0x1000, 0x1000, fw.count, fw.count, 0, 4].flatMap(le32) + fw)
        var w = MockRegs(0x3000), r = MockRegs(0x4000)
        w[4] = 0x4000_0000
        r[0xe24] = 16 << 16; r[0xe28] = 16 << 16; r[0xe2c] = 512
        r.onWrite = { [unowned r] o, v in if o == 0x1000 { r[0x68] = v } }
        check(GENI.load(image, .uart, into: &r, wrapper: &w, gpi: true) == .invalidArgument)
        check(GENI.load(image, .i2c, into: &r, wrapper: &w, gpi: true) == .success)
        check(r[0x2008] == 1 && r[0x258] == 1 && r[0xe1c] == 0 && r[0xe18] == 0xf)
        check(r[0x614] != 0 && r[0x644] != 0 && r[0xc4c] == 0xd && r[0xd4c] == 0x1d)
        check(GENI.load(image, .i2c, into: &r, wrapper: &w) == .success && r[0x2008] == 0 && r[0x258] == 0 && r[0xe1c] == 0xf)

        var a = MockResources(), b = MockResources()
        check(GENI.powerOn(wrapper: &a, engine: &b) == .success)
        check(a.log == ["clock m-ahb on", "clock s-ahb on"] && b.log == ["clock se on", "pins default on"])
        b.failing = ["se"]
        check(GENI.powerOn(wrapper: &a, engine: &b) == .fault)
    }

    static func i2c() {
        let e = Engine(3), echo = Echo()
        e.wire.targets[0x2c] = echo
        let locked = Engine(3)
        var off = locked.r
        off[0x64] = 1
        check(GENI.fifoDisabled(&off) && GENII2C(regs: off, clock: fastClock(), version: 0x4000_0000) == nil)
        var t = GENIClockTable()
        t.set(0, hertz: 7_372_800); t.set(3, hertz: 32_000_000)
        var bus = GENII2C(regs: e.r, clock: e.clock(), version: 0x4000_0000, clocks: t)!
        check(e.r[0x7c] == 3 && e.r[0x48] == 0x41 && e.r[0x278] == 3 << 20 | 9 << 10 | 19 && e.r[0x614] & 0x3400 == 0x3400)
        check(GENII2C(regs: e.r, clock: fastClock(), version: 0x4000_0000, slot: 8) == nil)
        check(GENII2C(regs: e.r, clock: fastClock(), version: 0x4000_0000, clocks: GENIClockTable()) == nil)

        let long = ramp(201, 9)
        check(xfer(&bus, 0x2c, long).0 == .success && echo.last == long)
        let (s, got) = xfer(&bus, 0x2c, [5], 250)
        check(s == .success && got == Array(echo.memory[5..<255]) && e.wire.stretches == 1)

        check(xfer(&bus, 0x50, [1]).0 == .fault && bus.fault == .addressNACK && bus.lastStatus == 0x409 && e.controls.isEmpty)
        check(xfer(&bus, 0x2c, [1]).0 == .success && bus.fault == .none)
        e.r[0x910] = 3
        check(xfer(&bus, 0x50, [1, 2, 3, 4]).0 == .fault && bus.fault == .dataNACK && e.controls == [4])
        e.r[0x910] = 0; e.controls = []
        e.failWith = 0x1000
        check(xfer(&bus, 0x2c, [1]).0 == .fault && bus.fault == .busError)
        e.failWith = 0x2000
        check(xfer(&bus, 0x2c, [1]).0 == .busy && bus.fault == .arbitrationLost)
        e.failWith = 0
        e.shortBy = 8
        check(xfer(&bus, 0x2c, [], 16).0 == .fault && bus.fault == .short)
        e.shortBy = 0; e.controls = []

        e.hang = true
        check(xfer(&bus, 0x2c, [1]).0 == .timedOut && bus.fault == .timeout && e.controls == [4] && !e.active)
        e.controls = []; e.ignoreCancel = true
        check(xfer(&bus, 0x2c, [1]).0 == .timedOut && e.controls == [4, 2])
        e.ignoreAbort = true
        check(xfer(&bus, 0x2c, [1]).0 == .timedOut)
        e.hang = false
        check(xfer(&bus, 0x2c, [1]).0 == .busy)
        e.ignoreAbort = false
        check(xfer(&bus, 0x2c, [1]).0 == .success)
    }

    static func uart() {
        let e = Engine(2)
        e.r[0x25c] = 0x100; e.r[0x280] = 0x110
        var t = GENIClockTable()
        t.set(0, hertz: 7_372_800); t.set(1, hertz: 19_200_000); t.set(2, hertz: 48_000_000)
        var u = GENIUART(regs: e.r, version: 0x4000_0000, clocks: t, flowControl: true)!
        check(u.configure(baud: 115_200) == .success && u.slot == 0 && e.r[0x7c] == 0 && e.r[0x48] == 0x41)
        check(e.r[0x25c] == 0x100 && e.r[0x280] == 0x100)
        check(u.configure(baud: 3_000_000) == .success && u.slot == 2 && e.r[0x7c] == 2 && u.sourceHertz == 48_000_000)
        check(u.configure(baud: 4_000_000) == .unsupported && u.baud == 3_000_000)
        let fixed = Engine(2)
        var v = GENIUART(regs: fixed.r, version: 0x4000_0000, sourceHertz: 7_372_800, flowControl: false, slot: 5)!
        check(v.configure(baud: 115_200) == .success && fixed.r[0x7c] == 5)

        let tuned = Engine(2)
        var x = GENIUART(regs: tuned.r, version: 0x4000_0000, clocks: GENIClockTable(fixed: 19_200_000), flowControl: true)!
        check(!x.supports(baud: 115_200) && x.configure(baud: 115_200) == .unsupported)
        var tuner = GENIClockTuner(id: 7) { id, hz in id == 7 && hz != 64_000_000 ? hz : 0 }
        for hz: UInt32 in [7_372_800, 19_200_000, 48_000_000, 64_000_000, 100_000_000] { tuner.offer(hz) }
        x.tuner = tuner
        check(x.supports(baud: 3_000_000) && !x.supports(baud: 3_200_000))
        check(x.configure(baud: 115_200) == .success && x.sourceHertz == 7_372_800 && tuned.r[0x48] == 0x41 && tuned.r[0x7c] == 0)
        check(x.configure(baud: 3_000_000) == .success && x.sourceHertz == 48_000_000 && tuned.r[0x48] == 0x11)
        check(x.configure(baud: 4_000_000) == .fault && x.baud == 0)

        let data = ramp(100)
        check(withBytes(data) { u.write($0) } == 64 && e.r[0x270] == 64 && !u.transmitIdle)
        check(withBytes(data) { u.write($0) } == 0)
        for _ in 0..<10 { e.tick() }
        check(u.transmitIdle && e.sent == Array(data[..<64]))
        check(withBytes([1, 2, 3, 4, 5]) { u.write($0) } == 5 && e.tx == [0x0403_0201, 5])
        var c = e.clock()
        let big = ramp(500, 1)
        check(withBytes(big) { u.send($0, clock: &c) } == .success && e.sent == big && e.commands.count == 3)
        e.hang = true
        check(withBytes(big) { u.send($0, clock: &c) } == .timedOut && !e.active)
        e.hang = false

        // Bytes arriving behind a partial word must not shift it.
        e.rx = [[1, 2, 3, 4], [5, 6]]
        check(u.read() == 1)
        e.rx.append([7, 8, 9, 10])
        var out = zeros(20)
        let n = withMutableBytes(&out) { u.read(into: $0) }
        check(Array(out[..<n]) == [2, 3, 4, 5, 6, 7, 8, 9, 10])

        e.r[0x640] = 1 << 25
        check(u.read() == nil && u.overruns == 1 && e.r[0x640] == 0)
        e.r[0x640] = 0x400
        _ = u.read()
        check(u.framingErrors == 1)
        e.r[0x640] = 0x800; e.rx = [[0, 0x41]]
        check(u.read() == 0x41 && u.breaks == 1)
        e.r[0x40] = 0; e.r[0x640] = 1
        _ = u.read()
        check(e.r[0x40] & 0x1000 != 0)

        u.buffer(receive: bytes(128))
        e.loop = true
        check(withBytes(Array(data)) { u.send($0, clock: &c) } == .success)
        var back = zeros(128)
        check(withMutableBytes(&back) { u.read(into: $0) } == 100 && Array(back[..<100]) == data)
        u.holdReceive(true)
        check(e.r[0x2ac] == 0x8000_0002)
        u.setLoopback(true)
        check(e.r[0x22c] == 3)
        u.shutdown()
        check(e.r[0x40] == 0 && u.baud == 0)
    }

    static func spi() {
        let e = Engine(1)
        e.r[0x25c] = 0x12
        var t = GENIClockTable()
        t.set(0, hertz: 19_200_000); t.set(1, hertz: 100_000_000)
        var s = GENISPI(regs: e.r, clock: e.clock(), version: 0x4000_0000, clocks: t)!
        check(e.r[0x25c] == 0x10 && e.r[0x268] == 4 && e.r[0x260] == 0x7f8fe)
        let cfg = SPIConfiguration(chipSelect: 1, mode: 3, maximumHertz: 25_000_000)!
        let data = ramp(203)
        var out = zeros(203)
        func go(_ c: SPIConfiguration, _ w: [UInt8], _ n: Int) -> DriverStatus {
            out = zeros(n)
            return withBytes(w) { wb in withMutableBytes(&out) { s.transfer(c, write: wb, read: $0) } }
        }
        check(go(cfg, data, 203) == .success && out == data.map { ~$0 })
        check(e.commands == [3 << 27] && e.r[0x26c] == 203 && e.r[0x270] == 203)
        check(e.r[0x250] == 1 && e.r[0x224] == 1 && e.r[0x230] == 4 && e.r[0x7c] == 1 && e.r[0x48] == 0x41 && s.hertz == 25_000_000)
        check(go(cfg, data, 5) == .invalidArgument)
        check(go(SPIConfiguration(chipSelect: 4, mode: 0, maximumHertz: 1000)!, [1], 1) == .invalidArgument)
        check(go(SPIConfiguration(chipSelect: 0, mode: 0, maximumHertz: 10)!, [1], 1) == .unsupported)
        let slow = SPIConfiguration(chipSelect: 0, mode: 0, maximumHertz: 80_000_000)!
        check(withBytes(data) { s.exchange(slow, write: $0, read: Bytes.emptyMutable, hold: true) } == .success)
        check(e.sent == data && e.commands.last == 1 << 27 | 4 && s.hertz == 50_000_000 && e.r[0x230] == 0)
        out = zeros(150)
        check(withMutableBytes(&out) { s.exchange(slow, write: Bytes.empty, read: $0) } == .success && out == ramp(150, 100))
        e.failWith = 4; e.endOnFail = false
        check(go(slow, [1], 1) == .fault && s.lastStatus == 4 && !e.active)
        e.failWith = 0; e.hang = true
        check(go(slow, [1], 1) == .timedOut)
        e.hang = false
        check(go(slow, [1], 1) == .success)
        let old = Engine(1)
        var o = GENISPI(regs: old.r, clock: old.clock(), version: 0x1000_0000, sourceHertz: 20_000_000, slot: 2)!
        check(withBytes([1]) { o.exchange(SPIConfiguration(chipSelect: 0, mode: 0, maximumHertz: 5_000_000)!, write: $0, read: Bytes.emptyMutable) } == .success)
        check(old.r[0x48] == 0x21 && old.r[0x7c] == 2 && o.hertz == 5_000_000)
        let other = Engine(3)
        check(GENISPI(regs: other.r, clock: fastClock(), version: 0x4000_0000) == nil)
    }

    static func gpi() {
        typealias G = GPIEngine<MockRegs, MockDMA, MockClock>
        let d = GPIElement.data(0x1_2345_6780, 0x123)
        check(d.w0 == 0x2345_6780 && d.w1 == 1 && d.w2 == 0x123 && d.w3 == 0x10_0200)
        check(GPIElement.go(0x7002, receive: 6, flags: 0x900).w3 == 0x20_0900 && GPIElement.configure(1, 2).w3 == 0x22_0001)
        check(G.firstInstance(mask: 0x3c) == 2 && G.firstInstance(mask: 0x3c, skipping: 4) == 3 && G.firstInstance(mask: 1, skipping: 1) == nil)

        let mem = MockDMA(at: 0x8_8000_0000), sim = GPISim(rings: mem)
        check(G(regs: MockRegs(0x10000), dma: mem, clock: fastClock(), instance: 0, engine: 1, proto: .i2c) == nil)
        check(G(regs: sim.r, dma: mem, clock: fastClock(), instance: 1, engine: 8, proto: .i2c) == nil)
        var g = G(regs: sim.r, dma: mem, clock: fastClock(), instance: 1, engine: 1, proto: .i2c)!
        check(sim.r.writes.isEmpty && g.push(d) == nil && g.recover() == .notReady)
        check(g.start() == .success && g.running && g.step == .running)
        check(sim.log == ["ev0", "0:0", "0:1", "1:0", "1:1"])
        check(sim[0] & 0xff00_00ff == 0x1000_000a && sim[0x80] & 0xff00_00ff == 0x1000_0002 && sim[0x1000] & 0xff0f_000f == 0x1001_0002)
        check(sim[0x60] == 0x1_0031 && sim[0xe0] == 0x31 && sim[0x5c] == 1)
        check(sim[0x1004] == 2048 && sim[0x100c] == 8 && sim[0x2104] == 8 && sim[0x2004] == 8 && sim[0x2100] == 0x8000_0000 + 127 * 16)
        check(sim[0x3088] == 0x4f && sim[0x3098] == 3 && sim[0x3180] == 1)

        sim.hang = true
        check(g.poll() == nil && g.free(receive: false) == 63)
        check(g.push(d) == 0 && g.push(d) == 1 && sim.element(0, 1) == [d.w0, d.w1, d.w2, d.w3])
        g.kick()
        check(sim[0x2000] == sim[8] + 32)
        sim.complete(0, 1, 77, status: 5)
        sim.complete(0, 1, 77)
        sim.event(0x400, 0, 0, 0x31 << 16)
        sim.event(0, 0, 0, 0x77 << 16)
        let e = g.poll()!
        check(e.kind == .completion && e.index == 1 && e.length == 77 && e.status == 5 && !e.receive && g.free(receive: false) == 63)
        check(g.poll()?.kind == .other && g.strays == 1)
        let n = g.poll()!
        check(n.kind == .notice && n.status == 0x400 && g.poll()?.kind == .other && g.poll() == nil)
        for i in 0..<300 {
            let k = g.push(d, receive: true)!
            sim.complete(1, k, i)
            let x = g.poll()!
            check(x.receive && x.index == k && x.length == i)
        }
        for _ in 0..<63 { _ = g.push(d) }
        check(g.push(d) == nil)
        sim.event(0x1000, 0, 0, 0x22 << 16)
        check(g.poll() == nil && g.faulted)
        sim.log = []
        sim.complete(0, 3, 1)
        check(g.recover() == .success && sim.log == ["2:0", "2:1", "9:0", "9:1", "1:0", "1:1"])
        check(g.poll() == nil && !g.faulted && g.free(receive: false) == 63)
        sim[0x3100] = 1; sim[0x3200] = 0xabc
        check(g.poll() == nil && g.faulted && g.lastError == 0xabc && sim[0x3200] == 0)
        check(g.recover() == .success)
        sim.log = []
        check(g.release() == .success && sim.log == ["2:0", "2:1", "9:0", "10:0", "9:1", "10:1", "ev10"] && sim[0x3088] == 0)

        sim.set(0, 2); sim.set(0x80, 2); sim.set(0x1000, 1)
        check(g.start() == .busy && g.start(reclaim: true) == .success && g.running)
        check(g.release() == .success)
        sim.ignore = [1]
        check(g.start() == .timedOut && g.step == .start && g.lastError == 1 && sim.state(0x1000) == 0)
        sim.ignore = []
        check(g.start() == .success)
        sim.ignore = [9]
        check(g.destroy() == .timedOut && mem.live.count == 1)
        sim.ignore = []
        check(g.destroy() == .success && mem.live.isEmpty)
    }

    static func gpiI2C() {
        typealias B = GENIGPII2C<MockRegs, MockDMA, MockClock>
        let se = MockRegs(0x4000), mem = MockDMA(), pay = MockDMA(at: 0x9000_0000)
        se[0x68] = 0x300; se[0x64] = 1; se[0xe1c] = 0xf; se[0x614] = 0x4c00_007f
        let sim = GPISim(rings: mem, payload: pay), echo = Echo()
        sim.wire.targets[0x70] = echo
        var t = GENIClockTable()
        t.set(2, hertz: 19_200_000)
        pay.limit = 0
        check(B(regs: se, gpi: sim.r, dma: mem, payload: pay, clock: fastClock(), instance: 1, engine: 1) == nil && mem.live.isEmpty)
        pay.limit = .max
        var bus = B(regs: se, gpi: sim.r, dma: mem, payload: pay, clock: fastClock(), instance: 1, engine: 1, clocks: t)!
        check(se[0xe1c] == 0 && se[0x258] == 1 && se[0xe18] == 0xf && se[0x614] == 0x7e && se[0x7c] == 2)
        check(xfer(&bus, 0x70, [1]).0 == .notReady)
        check(bus.start() == .success)
        check(xfer(&bus, 0x70, []).0 == .unsupported && xfer(&bus, 0x80, [1]).0 == .invalidArgument)
        check(xfer(&bus, 0x70, zeros(2049)).0 == .exhausted)

        let (s, got) = xfer(&bus, 0x70, [7], 20)
        check(s == .success && got == Array(echo.memory[7..<27]) && sim.wire.stretches == 1)
        check(sim.seen[0] == [0x0316_050b, 0, 2, 0x22_0001])
        check(sim.seen[1] == [0x0400_7001, 0, 0, 0x20_0001] && sim.seen[2][0] == 0x9000_0000 && sim.seen[2][3] == 0x10_0200)
        check(sim.seen[3] == [0x7002, 0, 20, 0x20_0900])
        for i in 0..<100 { check(xfer(&bus, 0x70, [UInt8(i)], 30).1 == Array(echo.memory[i..<(i + 30)])) }
        sim.immediate = true
        check(xfer(&bus, 0x70, [9], 6).1 == Array(echo.memory[9..<15]))
        sim.immediate = false

        check(xfer(&bus, 0x50, [1]).0 == .fault && bus.fault == .addressNACK && bus.lastStatus == 0x400)
        sim.notice = true
        check(xfer(&bus, 0x50, [], 4).0 == .fault && bus.fault == .addressNACK)
        sim.notice = false; sim.errorCode = true
        check(xfer(&bus, 0x50, [1]).0 == .fault && bus.fault == .command)
        sim.hang = true
        check(xfer(&bus, 0x70, [1]).0 == .timedOut && bus.fault == .timeout)
        sim.hang = false; sim.shortBy = 2
        check(xfer(&bus, 0x70, [1], 8).0 == .fault && bus.fault == .short)
        sim.shortBy = 0
        check(xfer(&bus, 0x70, [1], 8).0 == .success && bus.fault == .none)
        sim.hang = true; sim.ignore = [9]
        check(xfer(&bus, 0x70, [1]).0 == .timedOut && xfer(&bus, 0x70, [1]).0 == .notReady)
        sim.hang = false; sim.ignore = []
        check(xfer(&bus, 0x70, [1]).0 == .success)
        check(bus.stop() == .success && xfer(&bus, 0x70, [1]).0 == .notReady)
        check(bus.destroy() == .success && mem.live.isEmpty && pay.live.isEmpty)
    }

    static func controller() {
        let c = fastClock(), se = MockRegs(0x4000), mem = MockDMA()
        se[0x68] = 0x300; se[0x64] = 1
        let sim = GPISim(instance: 0, rings: mem), ec = Controller(c)
        sim.wire.targets[0x70] = ec
        var bus = GENIGPII2C(regs: se, gpi: sim.r, dma: mem, clock: c, instance: 0, engine: 1)!
        check(bus.start() == .success)
        var d = EmbeddedControllerYoga(bus: bus, clock: c)
        check(d.nextEvent() == .none && d.setKeyboardBacklight(percent: 50) == .notReady && d.fanRPM() == nil)
        ec.events = [0x18]
        check(d.start() == .success && ec.events.isEmpty && d.sensors == 0b10_1011)
        check(d.temperature(.processorSupply) == 55 && d.temperature(.rail5V) == nil && d.temperature(.sixth) == 35)
        ec.ram[0x13] = 150
        check(d.temperature(.processorSupply) == nil && d.fanRPM() == 3200)

        check(d.setKeyboardBacklight(percent: 30) == .success && ec.ram[3] == 0x81 && d.keyboardBacklight() == 50)
        check(d.setKeyboardBacklight(percent: 100) == .success && ec.ram[3] == 0x82)
        check(d.setKeyboardBacklight(percent: 101) == .invalidArgument)
        check(d.setMicrophoneLight(true) == .success && ec.ram[3] == 0xc2)
        check(d.suspend() == .success && d.suspend() == .success && ec.ram[3] == 0xc0)
        check(d.resume() == .success && ec.ram[3] == 0xc2)

        check(d.functionLock() == false)
        ec.events = [0x0f, 0x18, 0x19, 0x55]
        check(d.nextEvent() == .hotKey(0x0f) && ec.ram[0x1c] == 0x01 && d.functionLock() == true)
        check(d.nextEvent() == .hotKey(EmbeddedControllerKey.microphoneMute.rawValue))
        check(d.nextEvent() == .hotKey(EmbeddedControllerKey.airplane.rawValue))
        check(d.nextEvent() == .unknown(0x55) && d.nextEvent() == .none)
        check(InputKeyboard().translate(EmbeddedControllerKey.microphoneMute.usage!)?.key == .microphoneMute)
        check(d.setFunctionLock(false) == .success && ec.ram[0x1c] == 0xa1)
        ec.events = [UInt8](repeating: 0x40, count: 70)
        var n = 0
        while d.nextEvent() != .none { n += 1 }
        check(n == 64 && d.nextEvent() == .unknown(0x40))
        check(Set(ec.written) == [3, 0x1c])
        ec.dead = true
        check(d.fanRPM() == nil && d.status == .fault && d.lastCommand == 0x46)
        check(d.bus.destroy() == .success && mem.live.isEmpty)
        ec.dead = false; ec.ram = zeros(256)
        var other = EmbeddedControllerYoga(bus: Bus(0x70, ec), clock: c)
        check(other.start() == .fault && !other.ready)
    }

    static func layouts() {
        let l = layout(padHID, room: 40)!
        check(l.kind == .touchpad && l.numbered && !l.truncated && l.extended)
        let blob = l.fields[l.find(0xff00_00c5, .feature)!]
        check(blob.count == 256 && blob.size == 8 && l.bytes(7, .feature) == 256 && l.longest(.feature) == 256)
        check(l.bytes(3) == 14 && l.bytes(13, .feature) == 1 && l.bytes(99) == 0 && l.longest() == 14)
        check(l.surface == HIDSurface(width: 1000, height: 750, widthMicrometres: 100_000, heightMicrometres: 30_000))
        let all = fields(l), tips = all.filter { $0.usage == 0xd_0042 }
        let count = l.fields[l.find(0xd_0054)!], btn = all.first { $0.usage == 0x9_0001 && $0.report == 3 }!
        check(tips.count == 2 && tips[0].group != tips[1].group && count.group == btn.group && count.group != tips[1].group)
        check(count.application == 0xd_0005 && all[0].application == 0x1_0002)
        check(l.find(0xd_0054, after: Int.min) == l.find(0xd_0054) && l.find(0xd_0054, after: Int.max) == nil)
        let legacy = HIDLayout(keep(padHID), storage: storage(40))!
        check(!legacy.truncated && legacy.bytes(13, .feature) == 1 && legacy.find(0xd_0052, .feature) != nil)
        check(layout(padHID, room: 5)!.truncated)

        // A vendor range collapses too; repeated keys do not.
        let v = layout(hexBytes("0600ff 0901 a101 1900 29ff 1500 26ff00 7508 9540 8102 c0"))!
        check(v.fields.count == 1 && v.fields[0].count == 64 && v.fields[0].usageMax == 0xff00_003f)

        // Trailing padding counts toward the length.
        let pad = hexBytes("0501 0906 a101 0507 0904 1500 2501 7501 9501 8102 7507 9503 8103 c0")
        check(layout(pad)!.bytes(0) == 3 && HIDLayout(keep(pad), storage: storage(8))!.bytes(0) == 3)

        // A usage takes the page in force at its main item.
        let early = layout(hexBytes("0501 0906 a101 09e9 050c 1500 2501 7501 9501 8102 0b30000100 7507 8102 c0"))!
        check(early.fields[0].usage == 0xc_00e9 && early.fields[1].usage == 0x1_0030)

        // Scattered array usages.
        let arr = hexBytes("050c 0901 a101 1501 2504 7508 9501 0900 09e9 09ea 09cd 09b5 8100 c0")
        let a = layout(arr)!
        check(a.fields.count == 1 && a.usage(a.fields[0], 1) == 0xc_0000 && a.usage(a.fields[0], 2) == 0xc_00e9)
        check(a.usage(a.fields[0], 4) == 0xc_00cd && a.usage(a.fields[0], 0) == nil && a.usage(a.fields[0], 5) == nil)
        var d = decoder(arr)
        check(feed(&d, [4]) == [key(0xc_00cd, true), .sync] && feed(&d, [3]) == [key(0xc_00cd, false), key(0xc_00ea, true), .sync])
        check(layout(arr, room: 2)!.truncated)

        // Nested push.
        let item = hexBytes("0904 8102")
        let nest = hexBytes("0507 1500 2501 9501 7501 a4 7502 a4 7503") + item + [0xb4] + item + [0xb4] + item
        check(fields(layout(nest)!).map { $0.size } == [3, 2, 1])
        check(HIDLayout(keep(nest), storage: storage(8)) == nil)
        check(layout([UInt8](repeating: 0xa4, count: 9)) == nil && layout([0xb4]) == nil)

        // Many report ids.
        var many = hexBytes("050c 0901 a101 1500 2501 7501 9501")
        for i in 1...200 { many += [0x85, UInt8(i), 0x09, 0xe9, 0x81, 0x02] }
        many.append(0xc0)
        check(HIDLayout(keep(many), storage: storage(256)) == nil)
        var big = arena(1 << 16)
        var m = HIDDecoder(layout: layout(many, room: 256)!, arena: &big)!
        for i in 1...200 { check(feed(&m, [UInt8(i), 1]) == [key(0xc_00e9, true), .sync]) }
        check(feed(&m, [201, 1]) == nil && feed(&m, [5, 1]) == [.sync])

        // Malformed input never traps.
        for n in 0..<padHID.count { _ = layout(Array(padHID[..<n])) }
        var seed: UInt32 = 1
        for _ in 0..<400 {
            var bad = padHID
            for _ in 0..<6 {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                bad[Int(seed >> 8) % bad.count] = UInt8(truncatingIfNeeded: seed >> 24)
            }
            var ar = arena(1 << 16)
            guard let x = HIDLayout(keep(bad), arena: &ar), var dec = HIDDecoder(layout: x, arena: &ar) else { continue }
            for id: UInt8 in [2, 3, 4] {
                _ = feed(&dec, [id] + ramp(40, Int(seed & 0xff)))
                _ = feed(&dec, [id] + [UInt8](repeating: 0xff, count: 40))
            }
            dec.releaseAll()
            var p = InputPointer(x.surface)
            _ = point(&p, 0, drain(&dec) + [touch(0, .min, .max)])
            _ = point(&p, 5, [touch(0, .max, .min)])
        }
        var tiny = arena(100)
        check(HIDLayout(keep(padHID), arena: &tiny) == nil)
    }

    static func decoding() {
        var k = decoder(keyboardHID)
        check(feed(&k, [0x32, 2, 0, 4, 0, 0, 0, 0, 0]) == [key(0x7_00e1, true), key(0x7_0004, true), .sync])
        check(feed(&k, [0x34, 1]) == [key(0x1_00c6, true), .sync] && feed(&k, [0x40, 1]) == nil)
        k.releaseAll()
        check(drain(&k) == [key(0x7_00e1, false), key(0x7_0004, false), .sync, key(0x1_00c6, false), .sync])
        check(feed(&k, [0x32, 0, 0, 4, 0, 0, 0, 0, 0]) == [key(0x7_0004, true), .sync])

        var d = decoder(padHID)
        check(feed(&d, [2, 1, 0xfe, 3]) == [key(0x9_0001, true), .motion(dx: -2, dy: 3), .sync])
        check(feed(&d, frame(2, [finger(9, 100, 200), finger(12, 300, 400)], button: true))
              == [touch(0, 100, 200), touch(1, 300, 400), key(0x9_0001, true), .sync] && d.touching)
        // The second contact moves into the first slot; the first is gone.
        check(feed(&d, frame(1, [finger(12, 310, 400), finger(9, 1, 1)]))
              == [touch(1, 310, 400), touch(0, 100, 200, false), key(0x9_0001, false), .sync])
        check(feed(&d, frame(1, [finger(12, 310, 400, down: false)])) == [touch(1, 310, 400, false), .sync] && !d.touching)
        // A frame split over two reports.
        check(feed(&d, frame(3, [finger(1, 1, 1), finger(2, 2, 2)], button: true)) == [touch(0, 1, 1), touch(1, 2, 2)])
        check(feed(&d, frame(0, [finger(3, 3, 3)])) == [touch(2, 3, 3), key(0x9_0001, true), .sync])
        check(feed(&d, frame(1, [finger(1, 1, 1, sure: false)]))
              == [touch(0, 1, 1, false), touch(1, 2, 2, false), touch(2, 3, 3, false), key(0x9_0001, false), .sync])
        check(feed(&d, frame(0, [])) == [.sync] && feed(&d, [3, 0, 0]) == nil)
        _ = feed(&d, frame(1, [finger(5, 7, 8)]))
        d.releaseAll()
        check(drain(&d).prefix(2) == [touch(0, 7, 8, false), .sync])
    }

    static func devices() {
        let t = HIDTarget(padHID), res = MockResources()
        t.nacks = 1
        var d = device(t, res, delay: 200)
        d.hasResetPin = true
        check(d.next() == nil && d.poll() == 0 && d.setIndicators(1) == .notReady)
        check(d.start() == .success && d.step == .running && d.status == .success && d.resetConfirmed)
        check(res.log == ["pins default on", "pin reset 1", "supply vdd on", "supply vddl on", "pin reset 0"])
        check(t.firstAccess! >= 200_000 && t.log == ["on", "reset", "on"])
        check(d.kind == .touchpad && d.multitouch && d.maximumContacts == 5 && d.clickpad && d.surface.maxX == 1000)
        check(t.features[4] == [3] && t.features[20] == [3] && t.features[13] == [0] && t.fetched.contains(7))
        check(d.setIndicators(1) == .unsupported)

        let before = t.reads
        check(d.next() == nil && t.reads == before)
        t.post(frame(1, [finger(1, 10, 20)]))
        check(drain(&d) == [touch(0, 10, 20), .sync] && d.reports == 1)
        d.clock.t += 600_000
        check(drain(&d) == [touch(0, 10, 20, false), .sync])
        t.post(frame(1, [finger(1, 10, 20)]))
        _ = drain(&d)
        t.features[4] = [0]; t.queue.append([0, 0])
        check(drain(&d) == [touch(0, 10, 20, false), .sync] && d.resets == 1 && t.features[4] == [3] && d.step == .running)
        t.queue.append([0xff, 0xff])
        check(d.poll() == 0 && d.errors == 0)
        for _ in 0..<16 { t.queue.append([200, 0]); d.poll() }
        check(d.errors == 16 && d.stalled)
        t.post(frame(0, []))
        check(d.poll() == 1 && !d.stalled)
        _ = drain(&d)
        for _ in 0..<5 { t.post(frame(0, [])) }
        check(d.poll(limit: 3) == 3 && t.queue.count == 2)

        check(d.suspend() == .success && d.step == .asleep && !t.awake && t.features[20] == [0] && t.features[13] == [1])
        check(res.log.suffix(3) == ["pin reset 1", "supply vddl off", "supply vdd off"] && d.poll() == 0)
        t.queue = []
        check(d.resume() == .success && t.awake && t.features[4] == [3] && t.features[20] == [3])
        d.stop()
        check(d.step == .idle && !t.awake && res.log.last == "supply vdd off")

        let kb = HIDTarget(keyboardHID, vendor: 0x048d, product: 0x83db), kr = MockResources()
        kb.confirms = false
        var k = device(kb, kr, wakes: true, trigger: .levelHigh)
        check(k.start() == .success && kr.log == ["pins default on", "supply vdd on", "supply vddl on"] && !k.resetConfirmed && k.kind == .keyboard && !k.multitouch && k.clock.t < 1_000_000)
        kb.post([0x32, 0, 0, 5, 0, 0, 0, 0, 0])
        check(drain(&k) == [key(0x7_0005, true), .sync])
        check(k.setIndicators(3) == .success && kb.outputs == [[4, 0, 0x32, 3]])
        check(k.suspend() == .success && drain(&k) == [key(0x7_0005, false), .sync] && !kr.has("supply vdd off"))
        check(k.resume() == .success && kb.log == ["on", "reset", "on", "off", "on"])

        let stubborn = HIDTarget(padHID)
        stubborn.refuseSet = true; stubborn.confirms = false; stubborn.features[8] = [0x15]
        var s = device(stubborn)
        check(s.start() == .success && !s.multitouch && s.status == .fault && !s.resetConfirmed && !s.clickpad)
        stubborn.post([2, 0, 4, 0])
        check(drain(&s) == [.motion(dx: 4, dy: 0), .sync])

        let gone = HIDTarget(padHID), gr = MockResources()
        gone.dead = true
        var g = device(gone, gr)
        check(g.start() == .fault && g.step == .descriptor && g.status == .fault && gr.log.last == "supply vdd off")
        gone.dead = false
        check(g.start() == .success)
        gone.dead = true; gone.post([2, 0, 1, 1])
        check(g.poll() == 0 && g.errors == 1 && g.status == .fault)

        var broken = device(HIDTarget([0xc0]))
        check(broken.start() == .fault && broken.step == .layout)
        let pr = MockResources()
        pr.failing = ["vddl"]
        var p = device(HIDTarget(padHID), pr)
        check(p.start() == .fault && p.step == .power && pr.log.last == "supply vdd off")
        let sleepy = HIDTarget(padHID)
        sleepy.nacks = 100
        var z = device(sleepy)
        check(z.start() == .fault && z.step == .wake)

        var a = arena(1000)
        check(Device(bus: Bus(0x2c, t), gpio: Line(t), resources: res, clock: fastClock(), arena: &a, address: 0x2c, descriptor: 0x20, line: 3) == nil)
        var b = arena()
        check(Device(MachineInput(.keyboard, device: 0), bus: Bus(0x2c, t), gpio: Line(t), resources: res, clock: fastClock(), arena: &b) == nil)
    }

    static func keyboard() {
        var k = InputKeyboard()
        func press(_ u: UInt32, _ t: UInt64 = 0) -> InputKeystroke? { k.feed(key(u < 256 ? 0x7_0000 | u : u, true), now: t) }
        func lift(_ u: UInt32) { check(k.feed(key(0x7_0000 | u, false), now: 0) == nil) }
        func typed(_ r: ClosedRange<UInt32>) -> String { String(decoding: r.compactMap { k.translate(0x7_0000 | $0)?.character }, as: UTF8.self) }
        check(typed(4...0x27) == "abcdefghijklmnopqrstuvwxyz1234567890")
        check(typed(0x2c...0x31) == " -=[]\\" && typed(0x33...0x38) == ";'`,./" && typed(0x54...0x57) == "/*-+")
        check(typed(0x59...0x63) == "1234567890.")
        check(press(0xe1) == nil && k.modifiers.shift)
        check(typed(0x1e...0x27) == "!@#$%^&*()" && typed(0x2d...0x31) == "_+{}|" && typed(0x33...0x38) == ":\"~<>?")
        check(press(4)?.character == 65)
        lift(0xe1)
        check(press(0x39) == nil && k.capsLock && k.indicators == 3 && press(5)?.character == 66 && press(0x1e)?.character == 49)
        _ = press(0xe6); _ = press(0xe5)
        check(press(5)?.character == 98 && k.modifiers.alt)
        _ = press(0xe0)
        let c = press(6)!
        check(c.character == 3 && c.modifiers.control)
        k.reset()
        check(k.modifiers.bits == 0 && k.poll(now: 10_000) == nil)
        _ = press(0x53)
        check(press(0x5c)?.key == .left && press(0x5d) == nil)
        check(press(0x28)?.key == .enter && press(0x2a)?.key == .backspace && press(0x52)?.key == .up)
        check(press(0x3a)?.character == 1 && press(0x45)?.character == 12 && press(0x73)?.character == 24)
        check(press(0xc_00e9)?.key == .volumeUp && press(0x1_00c6)?.key == .airplane && k.poll(now: 10_000) == nil)
        check(press(0x9_0001) == nil && k.translate(0x7_0104) == nil && k.feed(.sync, now: 0) == nil)

        check(press(0x1e, 1000)?.repeated == false && k.poll(now: 1499) == nil)
        let r = k.poll(now: 1500)!
        check(r.repeated && r.character == 49 && k.poll(now: 1532) == nil && k.poll(now: 1533) != nil)
        check(k.poll(now: 9000) != nil && k.poll(now: 9001) == nil)
        _ = press(0x1f, 9000); lift(0x1e)
        check(k.poll(now: 9500)?.character == 50)
        lift(0x1f)
        check(k.poll(now: 20_000) == nil)
    }

    static func pointer() {
        // Ten units per millimetre.
        let s = HIDSurface(width: 1000, height: 600, widthMicrometres: 100_000, heightMicrometres: 60_000)
        var p = InputPointer(s)
        p.accelerate = false; p.speed = 10
        check(point(&p, 0, [touch(0, 100, 100)]) == [] && p.fingerCount == 1)
        check(point(&p, 10, [touch(0, 150, 80)]) == [.motion(dx: 50, dy: -20)])
        check(point(&p, 20, [touch(0, 150, 80, false)]) == [])
        p.speed = 5
        _ = point(&p, 100, [touch(0, 100, 100)])
        check(point(&p, 110, [touch(0, 101, 100)]) == [] && point(&p, 120, [touch(0, 102, 100)]) == [.motion(dx: 1, dy: 0)])
        _ = point(&p, 1000, [touch(0, 102, 100, false)])

        _ = point(&p, 2000, [touch(0, 100, 100)])
        check(point(&p, 2100, [touch(0, 100, 100, false)]) == [key(0x9_0001, true), key(0x9_0001, false)])
        _ = point(&p, 3000, [touch(0, 100, 100)])
        check(point(&p, 3500, [touch(0, 100, 100, false)]) == [])
        _ = point(&p, 4000, [touch(0, 100, 100), touch(1, 300, 100)])
        check(point(&p, 4050, [touch(0, 100, 100, false)]) == [])
        check(point(&p, 4060, [touch(1, 300, 100, false)]) == [key(0x9_0002, true), key(0x9_0002, false)])
        p.tapToClick = false
        _ = point(&p, 5000, [touch(0, 100, 100)])
        check(point(&p, 5050, [touch(0, 100, 100, false)]) == [])

        // Click and drag with a second finger.
        check(point(&p, 6000, [touch(0, 100, 550), key(0x9_0001, true)]) == [key(0x9_0001, true)])
        _ = point(&p, 6010, [touch(1, 400, 200)])
        check(point(&p, 6020, [touch(0, 100, 550), touch(1, 420, 200)]) == [.motion(dx: 10, dy: 0)])
        check(point(&p, 6030, [key(0x9_0001, false)]) == [key(0x9_0001, false)])
        _ = point(&p, 7000, [touch(0, 0, 0, false), touch(1, 0, 0, false)])
        check(point(&p, 8000, [touch(0, 900, 580), key(0x9_0001, true)]) == [key(0x9_0002, true)])
        check(point(&p, 8100, [touch(0, 100, 100), key(0x9_0001, false)]).last == key(0x9_0002, false))
        _ = point(&p, 8200, [key(0x9_0001, true)])
        p.reset()
        check(p.next() == key(0x9_0001, false) && p.fingerCount == 0)
        _ = p.next()

        _ = point(&p, 9000, [touch(0, 100, 400), touch(1, 300, 400)])
        check(point(&p, 9010, [touch(0, 100, 380), touch(1, 300, 380)]) == [])
        check(point(&p, 9020, [touch(0, 100, 320), touch(1, 300, 320)]) == [.scroll(dx: 0, dy: 2)])
        check(point(&p, 9030, [touch(0, 140, 320), touch(1, 340, 320)]) == [.scroll(dx: 1, dy: 0)])
        p.naturalScroll = true
        check(point(&p, 9040, [touch(0, 140, 280), touch(1, 340, 280)]) == [.scroll(dx: 0, dy: -1)])
        // Lifting one finger does not jump.
        check(point(&p, 9050, [touch(1, 340, 280, false)]) == [])
        p.reset()

        var fast = InputPointer(s)
        fast.speed = 10
        _ = point(&fast, 0, [touch(0, 0, 0)])
        check(point(&fast, 10, [touch(0, 100, 0)]) == [.motion(dx: 300, dy: 0)])

        var m = InputPointer(HIDSurface(), clickpad: false)
        check(point(&m, 0, [.motion(dx: 3, dy: 4), key(0x9_0001, true)]) == [.motion(dx: 3, dy: 4), key(0x9_0001, true)])
        var odd = InputPointer(HIDSurface(width: .max, height: 1, widthMicrometres: .max, heightMicrometres: .max))
        odd.speed = .max
        _ = point(&odd, 0, [touch(0, 0, 0)])
        _ = point(&odd, .max, [touch(0, .max, 1)])
        _ = point(&odd, 0, [touch(0, .min, .min)])
    }
}
