import SwiftOSDriverCore

private func words(_ v: Int...) -> [UInt8] { v.flatMap { le(UInt64(bitPattern: Int64($0)), 4) } }
private func halves(_ v: Int...) -> [UInt8] { v.flatMap { le16($0) } }
private func pad8(_ a: [UInt8]) -> [UInt8] { a + [UInt8](repeating: 0, count: (8 - a.count % 8) % 8) }
private func fmt(_ r: UInt32 = 48000, _ c: UInt8 = 2, _ b: UInt8 = 16) -> AudioFormat {
    AudioFormat(sampleRate: r, channels: c, bitsPerSample: b)!
}
private func pattern(_ n: Int, _ seed: Int = 0) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: ($0 + seed) * 7 + 1) } }
private func param(_ m: Int, _ id: Int, _ body: [UInt8]) -> [UInt8] { words(m, id, body.count, 0) + body }

// MARK: Simulated DSP

private struct Packet {
    var from, to, token, op: Int
    var body: [UInt8]
    init(_ a: [UInt8]) {
        check(getLE(a, 0) & 0xff == 0x60 && getLE(a, 0) >> 8 == a.count, "gpr header")
        check(a[4] == 2 && a[5] == 3, "gpr domains")
        from = getLE(a, 8); to = getLE(a, 12); token = getLE(a, 16); op = getLE(a, 20)
        body = Array(a[24...])
    }
    func reply(_ o: Int, _ b: [UInt8]) -> [UInt8] { words(0x60 | (b.count + 24) << 8, 0x203, to, from, token, o) + b }
    func result(_ s: Int = 0) -> [UInt8] { reply(0x0200_1005, words(op, s)) }
}

private final class DSP: MessageChannel {
    let mem = MockDMA(at: 0x4000_0000)
    var inbox: [[UInt8]] = []
    var log: [String] = []
    var limit = 4096
    var busy = 0
    var silent = false
    var notReady = 0
    var refuse: [Int: Int] = [:]
    var maps: [Int: (UInt64, Int)] = [:]
    var nextHandle = 0x100
    var graphs: [Int: String] = [:]
    var modules: [Int: Int] = [:]
    var links: [(Int, Int)] = []
    var config: [Int: [Int: [UInt8]]] = [:]
    var opened: [[UInt8]] = []
    var shared = 0
    var writes: [Packet] = [], reads: [Packet] = []
    var votes: [Int: Int] = [:]
    var voteLog: [[UInt8]] = []
    var refuseVote: Int?
    var played: [[UInt8]] = []

    func send(_ m: UnsafeRawBufferPointer) -> DriverStatus {
        if m.count > limit { return .exhausted }
        if busy > 0 { busy -= 1; return .busy }
        let p = Packet(Array(m))
        if !silent { handle(p) }
        return .success
    }
    func receive(into b: UnsafeMutableRawBufferPointer) -> Int? {
        guard !inbox.isEmpty else { return nil }
        let m = inbox.removeFirst()
        b.copyBytes(from: m)
        return m.count
    }

    func memory(_ h: Int, _ a: UInt64, _ n: Int) -> UInt64 {
        guard let (base, size) = maps[h] else { fatalError("unknown handle") }
        check(a >= base && a + UInt64(n) <= base + UInt64(size), "inside mapping")
        return a & 0xffff_ffff
    }

    func params(_ b: [UInt8]) -> [(m: Int, id: Int, d: [UInt8])] {
        var o = 0, out: [(Int, Int, [UInt8])] = []
        while o < b.count {
            check(o + 16 <= b.count && getLE(b, o + 12) == 0)
            let n = getLE(b, o + 8)
            check(o + 16 + n <= b.count)
            out.append((getLE(b, o), getLE(b, o + 4), Array(b[(o + 16)..<(o + 16 + n)])))
            o += 16 + n
        }
        return out
    }

    func payload(_ p: Packet) -> [UInt8] {
        let a = UInt64(getLE(p.body, 0, 8)), h = getLE(p.body, 8), n = getLE(p.body, 12)
        if h == 0 { check(a == 0 && n == p.body.count - 16); return Array(p.body[16...]) }
        check(p.body.count == 16)
        shared += 1
        return mem.read(memory(h, a, n), n)
    }

    func handle(_ p: Packet) {
        if let s = refuse[p.op] { inbox.append(p.result(s)); return }
        switch p.op {
        case 0x0100_1021:
            check(p.to == 1 && payload(p).isEmpty)
            inbox.append(p.reply(0x0200_1007, words(notReady > 0 ? 0 : 1)))
            if notReady > 0 { notReady -= 1 }
        case 0x0100_100c:
            let a = UInt64(getLE(p.body, 8, 8)), n = getLE(p.body, 16)
            check(p.body.count == 20 && Array(p.body[0..<8]) == words(0x10003, 0))
            check(a >> 32 == 1 && a % 4096 == 0 && n % 4096 == 0, "stream tag and alignment")
            nextHandle += 1; maps[nextHandle] = (a, n)
            log.append("map")
            inbox.append(p.reply(0x0200_1001, words(nextHandle)))
        case 0x0100_100d:
            check(maps.removeValue(forKey: getLE(p.body, 0)) != nil)
            log.append("unmap"); inbox.append(p.result())
        case 0x0100_1000:
            let b = payload(p), ps = params(b)
            opened.append(b)
            check(p.to == 1 && ps.map { $0.id } == [0x0800_1001, 0x0800_1000, 0x0800_1002, 0x0800_1003, 0x0800_1004])
            check(ps.allSatisfy { $0.m == 1 && $0.d.count % 8 == 0 })
            let g = getLE(ps[0].d, 4)
            guard graphs[g] == nil else { inbox.append(p.result(9)); return }
            graphs[g] = "open"
            let l = ps[2].d
            check(getLE(l, 4) == g && getLE(l, 8) == g)
            for i in 0..<getLE(l, 12) { modules[getLE(l, 20 + i * 8)] = getLE(l, 16 + i * 8) }
            let c = ps[4].d
            for i in 0..<getLE(c, 0) {
                let s = getLE(c, 4 + i * 16), d = getLE(c, 12 + i * 16)
                check(modules[s] != nil && modules[d] != nil, "linked modules exist")
                check(getLE(c, 8 + i * 16) == 1 && getLE(c, 16 + i * 16) == 2)
                links.append((s, d))
            }
            log.append("open \(String(g, radix: 16))"); inbox.append(p.result())
        case 0x0100_1006:
            for q in params(payload(p)) {
                check(modules[q.m] != nil, "configured module exists")
                if q.id == 0x0800_100c { check(p.to == q.m && p.from >= 0x1000_0000) } else { check(p.to == 1) }
                config[q.m, default: [:]][q.id] = q.d
            }
            inbox.append(p.result())
        case 0x0100_1001...0x0100_1004:
            let q = params(payload(p))
            check(q.count == 1 && q[0].id == 0x0800_1005 && q[0].d.count == 8)
            let g = getLE(q[0].d, 4)
            let (name, from, to) = [("prep", "open", "ready"), ("start", "ready", "run"),
                                    ("stop", "run", "stopped"), ("close", "", "")][p.op - 0x0100_1001]
            guard let now = graphs[g], from.isEmpty || now == from else { inbox.append(p.result(2)); return }
            graphs[g] = to.isEmpty ? nil : to
            if name == "stop" || name == "close" {
                if g == 0x4001 { writes = [] }
                if g == 0x4003 { reads = [] }
            }
            log.append("\(name) \(String(g, radix: 16))"); inbox.append(p.result())
        case 0x0400_100a:
            check(p.to == 0x6001 && graphs[0x4001] == "run" && p.body.count == 44 && getLE(p.body, 24) == 0xff00)
            writes.append(p)
        case 0x0400_100b:
            check(p.to == 0x6024 && graphs[0x4003] == "run" && p.body.count == 32)
            reads.append(p)
        case 0x0100_100f, 0x0100_1010:
            let q = params(payload(p))
            check(p.to == 2 && q.count == 1 && q[0].m == 2)
            voteLog.append(payload(p))
            let key = q[0].id == 0x0800_102c ? getLE(q[0].d, 4) : q[0].id == 0x0800_1032 ? getLE(q[0].d, 0) : 3
            let on = p.op == 0x0100_100f
            var s = 0
            if on && refuseVote == key { s = 5 } else if on {
                votes[key] = q[0].id == 0x0800_102c ? getLE(q[0].d, 8) : 1
            } else { check(votes.removeValue(forKey: key) != nil, "release of a held vote") }
            inbox.append(p.reply(on ? 0x0200_1002 : 0x0200_1003, words(q[0].id, s)))
        default:
            fatalError("unexpected opcode \(String(p.op, radix: 16))")
        }
    }

    func consume(_ n: Int = 1, status: Int = 0) {
        for _ in 0..<n {
            let p = writes.removeFirst()
            let a = UInt64(getLE(p.body, 0, 8)), h = getLE(p.body, 8), len = getLE(p.body, 12)
            played.append(mem.read(memory(h, a, len), len))
            inbox.append(p.reply(0x0500_1004, le64(a) + words(h, status, 0, 0, 0, 0)))
        }
    }

    func produce(_ d: [UInt8], claim: Int? = nil) {
        let p = reads.removeFirst()
        let a = UInt64(getLE(p.body, 0, 8)), h = getLE(p.body, 8), len = getLE(p.body, 12)
        mem.write(memory(h, a, len), d)
        // The timestamp after the size is usually larger than the buffer.
        inbox.append(p.reply(0x0500_1005, words(0) + le64(a) + words(h, claim ?? d.count, 0x1234_5678, 0, 0, 1, 0, 0, 0, 0, 0)))
    }
}

private typealias Engine = AudioReachEngine<DSP, MockClock, MockDMA>

private func connect(_ d: DSP, _ k: MockClock = MockClock()) -> AudioReachLink<DSP, MockClock> {
    var a = arena(AudioReachLink<DSP, MockClock>.arenaBytes)
    let l = AudioReachLink(channel: d, clock: k, arena: &a)!
    l.timeoutMicroseconds = 20_000
    return l
}

// MARK: Simulated SoundWire

private final class Peripheral {
    let id: UInt64
    var regs: [UInt32: UInt8] = [:]
    var writes: [(UInt32, UInt8)] = []
    var number: UInt8 = 0
    var alert = false
    var stuck = false
    var busyPolls = 0
    init(_ id: UInt64) { self.id = id }
    subscript(_ r: UInt32) -> UInt8 { get { regs[r] ?? 0 } set { regs[r] = newValue } }
    func address(_ r: UInt16) -> UInt32 {
        r & 0x8000 == 0 ? UInt32(r) : (UInt32(self[0x48]) << 8 | UInt32(self[0x49])) << 15 | UInt32(r & 0x7fff)
    }
    func read(_ r: UInt16) -> UInt8 {
        if r >= 0x50 && r <= 0x55 { return UInt8(truncatingIfNeeded: id >> UInt64((0x55 - r) * 8)) }
        if r < 0xf00 && r & 0xff == 4 && r >= 0x100 {
            if stuck { return 0xff }
            if busyPolls > 0 { busyPolls -= 1; return 0xff }
            return 0
        }
        return self[address(r)]
    }
    func write(_ r: UInt16, _ v: UInt8) {
        let a = address(r)
        writes.append((a, v))
        if a == 0x40 || (a < 0xf00 && a >= 0x100 && a & 0xff == 0) { self[a] &= ~v; alert = false; return }
        self[a] = v
        if r == 0x46 { number = v }
    }
    static func amp(_ unique: UInt64) -> Peripheral {
        let p = Peripheral(0x2002_1702_0400 | unique << 40)
        p[0x34b1] = 0x04
        return p
    }
}

/// A controller that leaves enumeration to software.
private final class SoftMaster: SoundWireController {
    var devices: [Peripheral] = []
    var bank: UInt8 = 0
    var frozenBank = false
    var startStatus = DriverStatus.success
    var ports: [Int: UInt8] = [:]
    var failWrite: UInt16?
    let frame = SoundWireFrame(rows: 50, columns: 16)!
    var bitRate: UInt32 = 19_200_000
    func start() -> DriverStatus { startStatus }
    func target(_ n: UInt8) -> Peripheral? { devices.first { $0.number == n } }
    func read(device: UInt8, register: UInt16) -> UInt8? { target(device)?.read(register) }
    func write(device: UInt8, register: UInt16, _ v: UInt8) -> DriverStatus {
        if register == failWrite { return .fault }
        if device == 15 {
            if !frozenBank { bank = register == 0x70 ? 1 : 0 }
            devices.forEach { $0.write(register, v) }
            return .success
        }
        guard let d = target(device) else { return .fault }
        d.write(register, v)
        return .success
    }
    func presence(_ n: UInt8) -> SoundWirePresence { target(n).map { $0.alert ? .alert : .attached } ?? .absent }
    func activeBank() -> UInt8 { bank }
    func configure(port: UInt8, bank: UInt8, _ t: SoundWireTransport, channels: UInt8) -> DriverStatus {
        ports[Int(port) * 2 + Int(bank)] = channels; return .success
    }
    func setFrame(_ f: SoundWireFrame, bank: UInt8) -> DriverStatus { .success }
}

/// Register-level model of the Qualcomm master.
private final class QcomMaster {
    let r = MockRegs()
    var devices: [Peripheral]
    var fifo: [UInt32] = []
    var linkUp = true
    var deaf = false
    var stale = 0
    var inject: UInt32 = 0
    var broadcasts = 0

    init(_ d: [Peripheral], version: UInt32 = 0x0301_0000) {
        devices = d
        r[0] = version; r[0x100] = 11 | 6 << 5 | 16 << 10; r[0x104] = 3
        r.onRead = { [unowned self] o in
            switch o {
            case 0x5064: return linkUp && r[4] == 3 ? 1 : 0
            case 0x5050: return UInt32(fifo.count) << 16
            case 0x5040: return fifo.isEmpty ? 0 : fifo.removeFirst()
            case 0x1090:
                guard r[4] == 3 else { return 0 }
                return devices.enumerated().reduce(0) { $0 | ($1.element.alert ? 2 : 1) << UInt32(($1.offset + 1) * 2) }
            default: return nil
            }
        }
        r.onWrite = { [unowned self] o, v in command(o, v) }
    }

    func command(_ o: UInt64, _ v: UInt32) {
        let n = Int((v >> 20) & 0xf), id = (v >> 16) & 0xf, reg = UInt16(truncatingIfNeeded: v)
        switch o {
        case 4 where v == 3:
            check(r[0x500] == 1 && r[0x18] == 1 && r[0x5060] == 1 && r[0x101c] == 0x0f)
            for (i, d) in devices.enumerated() {
                let b = be(d.id, 6).map { Int($0) }
                r[0x538 + UInt64(i) * 8] = UInt32(b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24)
                r[0x53c + UInt64(i) * 8] = UInt32(b[4] | b[5] << 8)
            }
        case 0x5008: r[0x5000] &= ~v
        case 0x308: fifo = []
        case 0x5020:
            if n == 15 {
                check(id == 15)
                broadcasts += 1
                r[0x104c] = reg == 0x70 ? 1 : 0
                r[0x5000] |= 0x400
            } else if inject != 0 { r[0x5000] |= inject; inject = 0 } else {
                check(id < 15 && n >= 1 && n <= devices.count)
                devices[n - 1].write(reg, UInt8(v >> 24))
            }
        case 0x5024:
            check(v >> 24 == 1 && id < 15)
            if deaf { return }
            if stale > 0 { stale -= 1; fifo.append(((id + 1) % 15) << 8 | 0xee); return }
            fifo.append(id << 8 | UInt32(devices[n - 1].read(reg)))
        default: break
        }
    }
}

private func vaRegs() -> MockRegs {
    let r = MockRegs(0x2000)
    r[0xc0] = 2; r[0xc4] = 0x0f; r[0xc8] = 0x50
    return r
}

private final class FakeEngine: PCMEngine {
    var pos = 0
    var commits: [UInt64] = []
    func prepare(_ f: AudioFormat, capture: Bool, ring: DMABuffer, period: Int) -> DriverStatus { .success }
    func trigger(_ run: Bool) -> DriverStatus { .success }
    func position() -> Int { pos }
    func commit(_ c: UInt64) { commits.append(c) }
}

private final class FakeCodec: AudioCodec {
    var gains: [String] = []
    var captureGain = true
    func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus { .success }
    func setMuted(_ m: Bool, capture: Bool) -> DriverStatus { .success }
    func setGain(percent: UInt8, capture: Bool) -> DriverStatus {
        gains.append("\(capture ? "in" : "out") \(percent)")
        return capture && !captureGain ? .unsupported : .success
    }
    func endpoint(_ i: Int) -> AudioEndpoint? { nil }
}

private final class Doorbell: MailboxController {
    var rings = 0
    func send(channel: UInt32, message: UInt64) -> DriverStatus { rings += 1; return .success }
    func receive(channel: UInt32) -> UInt64? { nil }
}

private struct LegacyResources: DeviceResources {
    let inner = MockResources()
    func setClock(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus { .success }
    func setClockRate(_ name: StaticString, hertz: UInt64) -> UInt64? { nil }
    func setReset(_ name: StaticString, asserted: Bool) -> DriverStatus { .unsupported }
    func setSupply(_ name: StaticString, on: Bool) -> DriverStatus { inner.setSupply(name, on: on) }
    func setSupplyVoltage(_ name: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus { .unsupported }
    func setPowerDomain(_ name: StaticString, on: Bool) -> DriverStatus { .unsupported }
    func setPin(_ name: StaticString, active: Bool) -> DriverStatus {
        string(name) == "powerdown" ? inner.setPin(name, active: active) : .unsupported
    }
    func pin(_ name: StaticString) -> Bool? { nil }
    func selectPins(_ state: StaticString) -> DriverStatus { .unsupported }
}

@main
struct AudioTests {
    static func main() {
        volume()
        meter()
        glink()
        softBus()
        qcomBus()
        amplifier()
        clocks()
        pins()
        macros()
        graph()
        playback()
        capture()
        engineErrors()
        card()
        print("audio tests: \(checksRun) checks passed")
    }

    static func meter() {
        func run(_ f: (Int) -> (Int, Int)) -> AudioMeter {
            let b = bytes(4800 * 4)
            for i in 0..<4800 {
                let (l, r) = f(i)
                Bytes.w16(UInt16(bitPattern: Int16(l)), b, i * 4); Bytes.w16(UInt16(bitPattern: Int16(r)), b, i * 4 + 2)
            }
            var m = AudioMeter()
            m.add(Bytes.part(Bytes.frozen(b), 0, 1000)); m.add(Bytes.rest(Bytes.frozen(b), from: 1000))
            return m
        }
        check(AudioMeter().isEmpty && AudioMeter().level(0) == 0)
        let m = run { (AudioMeter.wave($0 + 5) * 100 - 300, $0 % 2 == 0 ? 50 : -50) }
        check(m.frames == 4800 && m.peak == 1500 && m.offset(0) == -300 && m.offset(1) == 0)
        check(abs(m.tone(0) - 1200) < 60 && abs(m.level(0) - 693) < 10, "tone \(m.tone(0)) level \(m.level(0))")
        check(m.level(1) == 50 && m.tone(1) == 0)
        let loud = run { (AudioMeter.wave($0) >= 0 ? 32767 : -32768, -32768) }
        check(loud.peak == 32768 && loud.level(0) > 32000 && loud.tone(0) > 30000)
        check(loud.offset(1) == -32768 && loud.level(1) == 0 && loud.tone(1) == 0)
    }

    static func volume() {
        let e = FakeEngine(), c = FakeCodec()
        var s = PCMStream(engine: e, codec: c, buffer: dma(1 << 16))
        check(s.setVolume(percent: 40) == .success && c.gains.isEmpty, "no direction yet")
        check(s.configure(fmt(), capture: true) == .success && c.gains == ["in 40"])
        check(e.commits == [0])
        check(s.start() == .success)
        e.pos = 400
        check(s.read(into: bytes(200)) == 200 && e.commits.last == 200)
        check(s.stop() == .success && e.commits.last == 0)
        check(s.configure(fmt(), capture: false) == .success && c.gains == ["in 40", "out 40"], "reapplied")
        check(s.ring?.size == 8 * 1920)
        check(s.write(keep(pattern(100))) == 100 && e.commits.last == 100)
        c.captureGain = false
        check(s.configure(fmt(), capture: true) == .success && s.start() == .success)
        e.pos = 0
        let buf = s.ring!.buffer.cpu
        buf.copyBytes(from: halves(1000, 1000))
        e.pos = 4
        let out = bytes(4)
        check(s.read(into: out) == 4 && getLE(array(out), 0, 2) < 1000, "falls back to software gain")
        check(AudioGain.attenuation(percent: 100) == 0 && AudioGain.attenuation(percent: 0) == 48 && AudioGain.attenuation(percent: 200) == 0)
    }

    static func glink() {
        let d = bytes(32), f0 = bytes(1024), f1 = bytes(1024), out = bytes(8192)
        var a = arena()
        let bell = Doorbell()
        var host = GLINK(descriptor: d, transmit: f0, receive: Bytes.frozen(f1), bell: bell, bellChannel: 1, arena: &a)!
        var peer = GLINK(descriptor: d, transmit: f1, receive: Bytes.frozen(f0), bell: Doorbell(), bellChannel: 2, arena: &a, peerSide: true)!
        func pump() { for _ in 0..<6 { host.poll(); peer.poll() } }
        _ = host.start(); _ = peer.start(); pump()
        let h = host.open("adsp_apps", storage: bytes(16384))!, p = peer.open("adsp_apps", storage: bytes(16384))!
        pump()
        let big = pattern(3000)
        check(host.send(h, keep(big)) == .invalidArgument, "splitting is opt-in")
        check(host.enableSplitting(staging: bytes(4096), chunk: 8) == .invalidArgument)
        check(host.enableSplitting(staging: bytes(4096), chunk: 256) == .success)
        host.notifyWhenBlocked = true
        check(host.send(h, keep(big)) == .success && host.pendingBytes > 0 && host.pendingBytes < 3000)
        check(host.notifications == 1)
        check(host.send(h, keep([1, 2, 3])) == .busy && host.notifications == 1, "order kept, one request")
        // The request sits just before the head.
        let head = Int(Bytes.shared32(d, 4)), tail = bytes(8)
        Bytes.ringRead(Bytes.frozen(f0), at: (head + 1016) % 1024, into: tail, 8)
        check(array(tail) == words(13, 0))
        check(host.enableSplitting(staging: bytes(4096)) == .busy)
        var n: Int?
        for _ in 0..<20 where n == nil { host.poll(); n = peer.receive(p, into: out) }
        check(n == 3000 && Array(out[0..<3000]) == big && host.pendingBytes == 0)
        for i in 0..<10 {
            let m = pattern(257 + i * 300, i)
            check(host.send(h, keep(m)) == .success)
            n = nil
            for _ in 0..<20 where n == nil { host.poll(); n = peer.receive(p, into: out) }
            check(n == m.count && Array(out[0..<m.count]) == m)
        }
        check(host.send(h, keep(pattern(5000))) == .invalidArgument)
        check(host.send(h, keep(big)) == .success && host.close(h) == .success && host.pendingBytes == 0)
    }

    static func softBus() {
        check(SoundWireFrame(rows: 50, columns: 16)?.code == 0x0f && SoundWireFrame(rows: 48, columns: 2)?.code == 0)
        check(SoundWireFrame(rows: 51, columns: 16) == nil && SoundWireFrame(rows: 50, columns: 3) == nil)
        let id = SoundWireID(0x3102_1702_0401)
        check(id.version == 3 && id.unique == 1 && id.manufacturer == 0x217 && id.part == 0x204 && id.deviceClass == 1)

        let m = SoftMaster(), a = Peripheral(0x2002_1702_0400), b = Peripheral(0x3101_9f12_3401)
        m.devices = [a, b]
        var ar = arena(SoundWireBus<SoftMaster, MockClock>.arenaBytes)
        let bus = SoundWireBus(controller: m, clock: MockClock(), arena: &ar)!
        check(bus.enumerate() == .notReady && bus.switchBank() == .notReady)
        check(bus.start(expected: 2) == .success && bus.deviceCount == 2 && bus.step == .running)
        check(bus.find(manufacturer: 0x217, part: 0x204, unique: 0) == 1 && bus.find(manufacturer: 0x19f, part: 0x1234, unique: 1) == 2)
        check(b[0x4d] == 1 && b[0x62] == 2 && b[0x72] == 2 && a[0x4d] == 0, "class devices learn the clock")

        check(bus.write(1, 0x3000, 0x5a) == .success && a[0x3000] == 0x5a)
        check(bus.update(1, 0x3000, mask: 0x0f, 0x03) == .success && bus.read(1, 0x3000) == 0x53)
        check(bus.write(1, 0x4040_8005, 9) == .success && a[0x4040_8005] == 9 && a[0x48] == 0x80 && a[0x49] == 0x81)
        check(bus.read(1, 0x4040_8005) == 9)
        check(bus.write(1, 0x4800_0000, 0) == .invalidArgument && bus.write(5, 0x10, 0) == .notReady && bus.read(0, 0x50) == nil)
        let buf = bytes(4)
        check(bus.write(1, 0x3100, from: keep([1, 2, 3, 4])) == .success && bus.read(1, 0x3100, into: buf) == .success && array(buf) == [1, 2, 3, 4])
        m.failWrite = 0x3200
        check(bus.write(1, 0x3200, 1) == .fault && bus.lastError == 0x1_3200)
        m.failWrite = nil

        a[0x40] = 0x93; a[0x42] = 0x02; a[0x500] = 1; a[0x100] = 2; a.alert = true
        bus.poll()
        let dev = bus.device(1)!
        check(dev.parityErrors == 1 && dev.clashes == 1 && dev.portAlerts == 0x22 && a[0x500] == 0 && a[0x40] & 7 == 0)

        let t = SoundWireTransport(interval: 400, offset1: 3, offset2: 5, bitsPerSample: 16, blockPacking: 1, hStart: 2, hStop: 9)
        let s = bus.createStream()!
        check(bus.prepare(s) == .invalidArgument && bus.enable(s) == .notReady)
        check(bus.add(SoundWireLink(device: 1, port: 1, controllerPort: 1, channels: 3), to: s) == .invalidArgument, "no layout")
        check(bus.add(SoundWireLink(device: 1, port: 1, controllerPort: 1, channels: 3, kind: .simple, transport: t), to: s) == .invalidArgument)
        check(bus.add(SoundWireLink(device: 1, port: 15, controllerPort: 1, channels: 3, transport: t), to: s) == .invalidArgument)
        check(bus.add(SoundWireLink(device: 1, port: 1, controllerPort: 1, channels: 3, prepareMicroseconds: 5000, transport: t), to: s) == .success)
        check(bus.add(SoundWireLink(device: 1, port: 1, controllerPort: 2, channels: 3, transport: t), to: s) == .busy)
        a.busyPolls = 3
        check(bus.prepare(s) == .success && bus.bank == 1 && bus.streamState(s) == .prepared)
        check(a[0x103] == 15 && a[0x132] == 0x8f && a[0x133] == 1 && a[0x134] == 3 && a[0x135] == 5 && a[0x136] == 0x29 && a[0x137] == 1)
        check(a[0x105] == 3 && a[0x130] == 0 && a[0x70] == 0x0f && m.ports[3] == 0)
        check(bus.enable(s) == .success && bus.bank == 0 && a[0x120] == 3 && a[0x122] == 0x8f && m.ports[2] == 3)

        // A second stream carries the first one along.
        let s2 = bus.createStream()!
        let t2 = SoundWireTransport(interval: 8, offset1: 1)
        check(bus.add(SoundWireLink(device: 2, port: 2, controllerPort: 1, channels: 1, transport: t2), to: s2) == .busy)
        check(bus.add(SoundWireLink(device: 2, port: 2, controllerPort: 2, channels: 1, kind: .simple, fixedWordLength: true,
                                    prepareMicroseconds: 2000, transport: t2), to: s2) == .success)
        b.stuck = true
        check(bus.prepare(s2) == .timedOut && bus.step == .prepare && bus.streamState(s2) == .configured && b[0x205] == 0)
        b.stuck = false
        check(bus.prepare(s2) == .success && bus.enable(s2) == .success)
        let live = UInt32(0x20 + 0x10 * Int(bus.bank))
        check(a[0x100 + live] == 3 && b[0x200 + live] == 1 && m.ports[2 + Int(bus.bank)] == 3)
        check(!b.writes.contains { $0.0 == 0x203 || $0.0 == 0x200 + live + 5 }, "simple port")

        check(bus.disable(s) == .success && bus.streamState(s) == .prepared)
        check(a[0x100 + UInt32(0x20 + 0x10 * Int(bus.bank))] == 0)
        check(bus.release(s) == .success && bus.streamState(s) == .free && a[0x105] == 0)
        check(bus.switchBank() == .success)
        check(a[0x100 + UInt32(0x20 + 0x10 * Int(bus.bank))] == 0 && m.ports[2 + Int(bus.bank)] == 0, "no stale enables")

        // Detach and return.
        let gen = bus.device(2)!.generation
        m.devices = [a]
        bus.poll()
        check(bus.device(2) == nil && bus.release(s2) == .success)
        b.number = 0; m.devices = [a, b]
        bus.poll()
        check(b.number == 2 && bus.device(2)!.generation == gen + 1)

        m.frozenBank = true
        check(bus.switchBank() == .timedOut && bus.step == .bankSwitch)
        m.frozenBank = false
        check(bus.start(expected: 3, microseconds: 2000) == .timedOut && bus.step == .enumeration)
        m.startStatus = .fault
        check(bus.start() == .fault && bus.step == .controller)
        var tiny = arena(256)
        check(SoundWireBus(controller: m, clock: MockClock(), arena: &tiny) == nil)
    }

    static func qcomBus() {
        let l = SoundWireQcomLayout.glymurSpeakers
        let si = keep(hexBytes("0007001f003f0007001f003f00c800ff00ff00ff00ff000f000f031f031f000f000f"))
        let parsed = SoundWireQcomLayout(intervals: si, offset1: keep(hexBytes("01030502041500ffffffff060d00190606")),
                                         offset2: keep(hexBytes("ff071fff071fffffffffffffffffffffff")),
                                         packMode: keep(hexBytes("0001010001010000000000010100000101")),
                                         wordLength: keep(hexBytes("ffffffffffff08ffffffffffff1818ffff")),
                                         hStart: keep(hexBytes("ffffffffffff08ffffffffffff0f0fffff")),
                                         hStop: keep(hexBytes("ffffffffffff08ffffffffffff0f0fffff")))!
        check((1...17).allSatisfy { l.transport(port: UInt8($0)) == parsed.transport(port: UInt8($0)) })
        check(l.transport(port: 8) == nil && l.transport(port: 0) == nil && l.transport(port: 18) == nil)
        check(l.transport(port: 7)?.interval == 201 && l.transport(port: 7)?.bitsPerSample == 9)
        check(SoundWireQcomLayout(intervals: keep([1]), offset1: keep([1]), offset2: keep([1])) == nil)
        check(SoundWireQcomLayout(intervals: keep([7]), narrowIntervals: true, offset1: keep([1]), offset2: keep([0xff]))?.transport(port: 1)?.interval == 8)

        for (version, base) in [(UInt32(0x0301_0000), UInt64(0x1224)), (0x0200_0000, 0x1124)] {
            let d = Peripheral.amp(1), hw = QcomMaster([d], version: version), res = MockResources()
            var m = SoundWireQcom(registers: hw.r, clock: MockClock(), resources: res)!
            check(m.write(device: 1, register: 0x40, 0) == .notReady && m.read(device: 1, register: 0x40) == nil)
            check(m.start() == .success && m.version == version && m.ports == 17 && m.controllerID == 3)
            check(res.log == ["pins default on", "clock iface on"])
            check(hw.r.writes.filter { $0.0 == 4 }.map { $0.1 } == [1, 2, 3] && hw.r[0x314] == 0x8000_0007)
            check(m.presence(1) == .attached && m.presence(2) == .absent && m.hardwareID(1)?.raw == d.id)
            check(m.write(device: 1, register: 0x3456, 0xab) == .success && hw.r[0x5020] == 0xab11_3456)
            check(m.read(device: 1, register: 0x3456) == 0xab && hw.r[0x5024] == 0x0111_3456)
            for i in 0..<40 { check(m.write(device: 1, register: 0x3000, UInt8(i)) == .success && m.read(device: 1, register: 0x3000) == UInt8(i)) }
            hw.stale = 1
            check(m.read(device: 1, register: 0x3456) == 0xab, "stale reply retried")
            hw.inject = 0x40
            check(m.write(device: 1, register: 0x3000, 0) == .fault && m.lastError == 0x40)
            hw.deaf = true
            check(m.read(device: 1, register: 0x3000) == nil)
            hw.deaf = false
            check(m.write(device: 13, register: 0, 0) == .invalidArgument)
            check(m.configure(port: 2, bank: 1, l.transport(port: 2)!, channels: 0xf) == .success)
            check(hw.r[base + 0x140] == 0x0f07_031f && hw.r[base + 0x150] == 0xf0 && hw.r[base + 0x154] == 1)
            check(m.configure(port: 14, bank: 0, l.transport(port: 14)!, channels: 1) == .success)
            check(hw.r[base + 0xd18] == 3 && hw.r[base + 0xd08] == 0x18 && hw.r[base + 0xd10] == 0xff)
            check(m.configure(port: 18, bank: 0, l.transport(port: 1)!, channels: 1) == .invalidArgument)
            check(m.setFrame(m.frame, bank: 1) == .success && hw.r[0x105c] == 0x0f)
            check(m.write(device: 15, register: 0x70, 0x0f) == .success && m.activeBank() == 1 && hw.r[0x5000] == 0)
            hw.r[0x5000] = 0x4
            check(m.service() == 4 && m.service() == 0)
            m.stop()
            check(res.log.last == "clock iface off" && hw.r[4] == 0)
        }
        let hw = QcomMaster([], version: 0x0105_0001), res = MockResources()
        var m = SoundWireQcom(registers: hw.r, clock: MockClock(), resources: res)!
        check(m.start() == .unsupported && m.lastError == 0x0105_0001 && res.log.last == "clock iface off")
        hw.r[0] = 0x0301_0000; hw.linkUp = false
        check(m.start() == .timedOut && m.step == .link)
        res.failing = ["iface"]
        check(m.start() == .fault && m.step == .clock)
        check(SoundWireQcom(registers: MockRegs(0x1000), clock: MockClock(), resources: res) == nil)
    }

    static func amplifier() {
        let w = Peripheral.amp(0), t = Peripheral.amp(1), hw = QcomMaster([t, w]), res = MockResources(), k = MockClock()
        t[0x3880] = 0x0c
        var ar = arena()
        let bus = SoundWireBus(controller: SoundWireQcom(registers: hw.r, clock: k, resources: MockResources())!, clock: k, arena: &ar)!
        var amp = WSA884x(bus: bus, clock: k, resources: res, unique: 0)
        check(amp.attach() == .notReady && amp.setMuted(false, capture: false) == .notReady)
        res.failing = ["vdd-1p8"]
        check(amp.powerUp() == .fault && amp.step == .supplies && res.log.suffix(2) == ["pin reset 1", "supply vdd-io off"])
        res.failing = []; res.log = []
        check(amp.powerUp() == .success && res.log == ["pin reset 1", "supply vdd-io on", "supply vdd-1p8 on", "pin reset 0"])
        check(amp.attach() == .notReady && amp.step == .identify)
        check(bus.start(expected: 2) == .success && amp.attach() == .success && amp.device == 2)
        check(w.writes.first! == (0x34b1, 18 << 1), "gain lowered before anything else")
        check(w[0x3004] == 0x66 && w[0x34ef] == 0xec && w[0x3504] == 0x1d && w[0x3091] == 0x54 && w[0x34b0] == 0xf0 && w[0x41] == 3)
        check(w[0x3021] >> 5 == 1 && w[0x3020] >> 5 == 4 && w[0x34b9] == 14 && w[0x3430] == 0)

        w[0x3881] = 0x40; w[0x3883] = 0x80; w[0x3452] = 0x50
        check(amp.readTemperature() == 30_000 && w[0x343d] == 0)
        w[0x3883] = 0x40
        check(amp.readTemperature() == nil)

        check(amp.configure(fmt(), capture: true) == .unsupported && amp.configure(fmt(), capture: false) == .success)
        check(hw.broadcasts == 2 && w[0x120] == 1 && w[0x220] == 0xf && w[0x320] == 3 && w[0x420] == 1 && w[0x122] == 7 && w[0x422] == 0xc8)
        check(hw.r[0x1224] >> 24 == 1 && hw.r[0x1824] >> 24 == 1)
        check(amp.setMuted(false, capture: false) == .success && w[0x3430] == 1 && w[0x34b1] == 18 << 1 | 1 && w[0x348b] == 1)
        check(w.writes.suffix(2).map { $0.0 } == [0x34b1, 0x3430], "output stage last")
        check(amp.configure(fmt(), capture: false) == .busy && amp.setGain(percent: 50, capture: false) == .unsupported)
        amp.setLevel(centibels: 2100)
        check(amp.gain == 0 && w[0x34b1] == 14 << 1 | 1, "capped at 0 dB")
        amp.setLevel(centibels: -200)
        check(amp.gain == -300)
        amp.setGainLimit(centibels: -450)
        check(amp.gain == -450 && w[0x34b1] == 17 << 1 | 1)
        amp.setGainLimit(centibels: 99999); amp.setLevel(centibels: Int.max)
        check(amp.gain == 2100 && w[0x34b1] == 1)
        amp.setLevel(centibels: Int.min)
        check(amp.gain == -600)
        check(amp.setMuted(true, capture: false) == .success && w[0x3430] == 0 && w[0x34b1] & 1 == 0)
        check(amp.endpoint(0)?.connected == true && amp.endpoint(1) == nil)

        let legacy = LegacyResources()
        var other = WSA884x(bus: bus, clock: k, resources: legacy, unique: 1, ports: WSAPortMap(4, 5, 6, 0), gain: 900)
        check(other.gain == 0 && other.powerUp() == .success && legacy.inner.has("pin powerdown 1") && legacy.inner.has("pin powerdown 0"))
        check(other.attach() == .success && other.variant == 0xc && t[0x3504] == 0x2d)
        check(other.configure(fmt(), capture: false) == .success && hw.r[0x1524 + 0x40 * UInt64(bus.bank)] >> 24 == 1)

        amp.powerDown()
        check(res.log.suffix(3) == ["pin reset 1", "supply vdd-1p8 off", "supply vdd-io off"])
        check(hw.r[0x1224 + 0x40 * UInt64(bus.bank)] >> 24 == 0 && amp.step == .off)
    }

    static func clocks() {
        let d = DSP(), link = connect(d)
        var a = arena(LPASSClocks<DSP, MockClock>.arenaBytes)
        let c = LPASSClocks(link: link, arena: &a)!
        check(LPASSClocks<DSP, MockClock>.dspID(57) == 0x30c && LPASSClocks<DSP, MockClock>.dspID(66) == 0x314)
        check(LPASSClocks<DSP, MockClock>.dspID(68) == 0x316 && LPASSClocks<DSP, MockClock>.dspID(46) == 0x300 && LPASSClocks<DSP, MockClock>.dspID(30) == nil)
        check(c.enable(clock: 102) == .success && c.enable(clock: 102) == .success && c.users(clock: 102) == 2)
        check(d.voteLog == [param(2, 0x0800_1032, words(1))])
        check(c.disable(clock: 102) == .success && d.votes[1] == 1 && c.disable(clock: 102) == .success && d.votes.isEmpty)
        check(c.disable(clock: 102) == .invalidArgument && c.enable(clock: 500) == .invalidArgument)
        check(c.setRate(clock: 66, hertz: 9_600_000) == 9_600_000 && d.voteLog.count == 2)
        check(c.enable(clock: 66) == .success && d.voteLog.last == param(2, 0x0800_102c, words(1, 0x314, 9_600_000, 1, 0)))
        check(c.setRate(clock: 66, hertz: 19_200_000) == 19_200_000 && d.votes[0x314] == 19_200_000 && c.rate(clock: 66) == 19_200_000)
        check(c.disable(clock: 66) == .success && d.voteLog.last == param(2, 0x0800_102c, words(1, 0x314)))
        check(c.enable(clock: 103) == .success && d.votes[2] == 1 && c.enable(clock: 104) == .success && d.votes[3] == 1)
        d.refuseVote = 0x30c
        check(c.enable(clock: 57) == .denied && c.lastClock == 57 && c.lastError == 5 && c.users(clock: 57) == 0)
        d.refuse[0x0100_100f] = 3
        check(c.enable(clock: 57) == .fault && c.lastError == 3)
        d.silent = true
        check(c.enable(clock: 57) == .timedOut && c.lastError == 0xffff_ffff)
    }

    static func pins() {
        let r = MockRegs(0x20000), res = MockResources()
        var p = LPASSPins(registers: r, resources: res, reserved: 1 << 20)!
        check(p.apply(LPASSPinGroup.speakerBus) == .notReady && r.writes.isEmpty)
        res.failing = ["audio"]
        check(p.start() == .fault && res.log.last == "clock core off")
        res.failing = []
        check(p.start() == .success && res.log.suffix(2) == ["clock core on", "clock audio on"])
        check(p.apply(LPASSPinGroup.speakerBus) == .success && r[0xa000] == 0x808 && r[0xb000] == 0x80a)
        check(p.apply(LPASSPinGroup.speakerBus2) == .success && r[0xf000] == 0x808 && r[0x10000] == 0x80a)
        check(p.apply(LPASSPinGroup.microphones01) == .success && r[0x6000] == 0x2c4 && r[0x6004] == 2 && r[0x7000] == 0xc4)
        check(p.apply(LPASSPinGroup.txBus) == .success && r[0x2000] == 0x806)
        check(p.apply(LPASSPinConfig(1, function: 16)) == .invalidArgument && p.apply(LPASSPinConfig(1, function: 1, milliamps: 3)) == .invalidArgument)
        check(p.write(line: 20, high: true) == .denied && p.write(line: 23, high: true) == .invalidArgument)
        r.writes = []
        check(p.write(line: 12, high: true) == .success && r.writes[0] == (0xc004, 2) && r[0xc000] == 0x200)
        r[0xc004] = 3
        check(p.read(line: 12) == true)
        check(p.configure(line: 12, direction: .input, pull: .up) == .success && r[0xc000] == 3)
        check(p.selectFunction(pin: 12, function: 1) == .success && p.setDriveStrength(pin: 12, milliamps: 16) == .success && r[0xc000] == 0x1c7)
        p.stop()
        check(res.log.suffix(2) == ["clock audio off", "clock core off"] && p.read(line: 12) == nil)
        check(LPASSPins(registers: MockRegs(0x1000), resources: res) == nil)
    }

    static func macros() {
        var a = arena(2048)
        let r = vaRegs(), res = MockResources()
        let va = LPASSVAMacro(registers: r, clock: MockClock(), resources: res, microphones: 0x3210, arena: &a)!
        check(va.enable(clock: 0) == .notReady && va.configure(fmt(), capture: true) == .notReady)
        r[0xc4] = 0
        check(va.start() == .unsupported && va.step == .version && va.lastError == 0x20050 && res.log.last == "clock macro off")
        r[0xc4] = 0xf; res.log = []
        check(va.start() == .success && va.version == 0x205)
        check(res.log == ["pins default on", "rate mclk 19200000", "clock macro on", "clock dcodec on", "clock mclk on"])
        check(va.enable(clock: 0) == .success && r[0] == 1 && r[4] == 1 && r[0x80] == 2)
        check(va.configure(fmt(44100), capture: true) == .unsupported && va.configure(fmt(48000, 5), capture: true) == .unsupported)
        check(va.configure(fmt(), capture: false) == .unsupported && va.setMuted(false, capture: true) == .notReady)
        check(va.configure(fmt(), capture: true) == .success && va.channelMask == 3)
        check(r[0x100] == 0x10 && r[0x108] == 0x20 && r[0x110] == 0 && r[0x400] == 0x14 && r[0x404] == 0x80)
        check(va.setMuted(false, capture: true) == .success && r[0x400] == 0x24 && r[0x480] == 0x24)
        check(r[0x84] == 1 && r[0x88] == 0 && r[0x40c] == 16 && r[0x418] == 1 && r[0x404] == 0xc0 && res.has("supply vdd-micb on"))
        check(va.setGain(percent: 50, capture: true) == .success && r[0x40c] == 0xf8)
        check(va.setGain(percent: 0, capture: true) == .success && r[0x400] & 0x10 != 0)
        check(va.setGain(percent: 100, capture: true) == .success && r[0x400] & 0x10 == 0)
        check(va.setMuted(true, capture: true) == .success && r[0x400] == 0x14 && r[0x84] == 0 && r[0] == 1, "frame clock still held")
        check(va.disable(clock: 0) == .success && r[0] == 0 && va.disable(clock: 0) == .invalidArgument)
        va.stop()
        check(res.log.suffix(3) == ["clock mclk off", "clock dcodec off", "clock macro off"])

        let w = MockRegs(0x1000), wr = MockResources()
        let wsa = LPASSWSAMacro(registers: w, resources: wr, arena: &a)!
        wr.failing = ["fsgen"]
        check(wsa.start() == .fault && wsa.step == .clocks && wr.log.last == "clock macro off" && w.writes.isEmpty)
        wr.failing = []
        check(wsa.start(version: 0x300) == .unsupported && wsa.start(version: 0x205) == .success)
        check(w.writes.prefix(3).map { $0.1 } == [2, 3, 1] && w[0x504] == 0x44)
        check(wsa.configure(fmt(48000, 4), capture: false) == .unsupported && wsa.configure(fmt(), capture: false) == .success)
        check(w[0x100] == 1 && w[0x108] == 2 && w[0x400] == 0x34 && w[0x414] == 0xfd && w[0x404] == 4 && w[0x540] == 0x10)
        check(wsa.setMuted(false, capture: false) == .success && w[0x480] == 0x24 && wsa.configure(fmt(), capture: false) == .busy)
        wsa.setLevel(decibels: 20)
        check(wsa.gain == -3 && w[0x414] == 0xfd)
        check(wsa.setGain(percent: 100, capture: false) == .success && w[0x494] == 0xfd)
        check(wsa.setGain(percent: 50, capture: false) == .success && wsa.gain == -27)
        wsa.setGainLimit(decibels: -30)
        check(wsa.gain == -30 && w[0x414] == 0xe2)
        check(wsa.enable(clock: 0) == .success && wsa.disable(clock: 0) == .success && w[8] == 0)
        wsa.stop()
        check(w[0x400] & 0x20 == 0 && w[0x100] == 0 && w[0] == 0 && wr.log.last == "clock macro off")
        var b = arena()
        check(LPASSVAMacro(registers: r, clock: MockClock(), resources: res, microphoneRate: 1000, arena: &b) == nil)
    }

    static func graph() {
        let out = bytes(1024)
        func enc(_ p: AudioReachGraph.Part) -> [UInt8] { Array(out[0..<AudioReachGraph.encode(p, into: out)!]) }
        func prop(_ id: Int, _ v: Int) -> [UInt8] { words(id, 4, v) }
        let expected = param(1, 0x0800_1001, pad8(words(1, 0x4018, 3) + prop(0x0800_100e, 2) + prop(0x0800_100f, 1) + prop(0x0800_1010, 2)))
            + param(1, 0x0800_1000, pad8(words(1, 0x4018, 4, 0x0800_1011, 8, 1, 0x0b00_1001) + prop(0x0800_1012, 4) + prop(0x0800_1013, 0x2000) + prop(0x0800_1014, 2)))
            + param(1, 0x0800_1002, words(1, 0x4018, 0x4018, 2, 0x0700_1024, 0x6180, 0x0700_101a, 0x6181))
            + param(1, 0x0800_1003, pad8(words(2, 0x6180, 1, 0x0800_1015, 8, 0, 1, 0x6181, 1, 0x0800_1015, 8, 1, 1)))
            + param(1, 0x0800_1004, pad8(words(1, 0x6180, 1, 0x6181, 2)))
        check(enc(.captureDevice) == expected)
        let d = DSP()
        let play = d.params(enc(.playbackStream)), dev = d.params(enc(.playbackDevice)), cap = d.params(enc(.captureStream))
        check(getLE(play[0].d, 32) == 2 && getLE(play[2].d, 12) == 6 && getLE(play[4].d, 0) == 5)
        check(Array(dev[4].d[0..<20]) == words(3, 0x6006, 1, 0x6050, 2))
        check(Array(cap[4].d[0..<20]) == words(5, 0x6181, 1, 0x6020, 2))
        check(enc(.playbackStream).count == 64 + 80 + 80 + 168 + 104)
        check(AudioReachGraph.encode(.playbackStream, into: bytes(100)) == nil)
    }

    static func playback() {
        let d = DSP(), k = MockClock()
        var e = Engine(link: connect(d, k), dma: d.mem)
        let ring = dma(4 * 1920)
        check(e.trigger(true) == .notReady && e.position() == 0 && e.periodFrames(fmt(), capture: false) == 480)
        check(e.prepare(fmt(44100), capture: false, ring: ring, period: 1920) == .success && e.step == .ready)
        check(d.log == ["map", "open 4001", "open 4005", "prep 4005", "prep 4001"])
        let quad = [1, 8, 2, 9] as [UInt8]
        check(d.config[0x6001]?[0x0800_100c] == words(1, 0x0900_1000, 20, 44100) + halves(16, 1, 16, 15, 1, 4) + quad)
        check(d.config[0x6002]?[0x0800_1008] == pad8(words(1, 0x0900_1000, 20) + halves(16, 1, 16, 15, 1, 1, 0, 4) + quad))
        check(getLE(d.config[0x6003]![0x0800_1008]!, 22, 2) == 3)
        check(d.config[0x6005]?[0x0800_1024] == words(44100) + halves(16, 4, 1, 8, 2, 9))
        check(d.config[0x6051]?[0x0800_1024] == words(48000) + halves(16, 4, 1, 8, 2, 9))
        check(d.config[0x6006]?[0x0800_1031] == words(0x19af, 1, 0) && d.config[0x6050]?[0x0800_1026] == words(1))
        check(d.config[0x6052]?[0x0800_1017] == pad8(words(48000) + halves(16, 4) + words(1)))
        check(d.config[0x6052]?[0x0800_1063] == pad8(words(2, 1, 0xf)) && d.config[0x6052]?[0x0800_1018] == words(1, 0))

        ring.cpu.copyBytes(from: pattern(4 * 1920))
        e.commit(0)
        e.commit(1920 + 400)
        d.log = []
        check(e.trigger(true) == .success && d.log == ["start 4001", "start 4005"] && e.step == .running)
        check(d.config[0x6004]?[0x0800_1035] == words(0x2000))
        check(d.writes.count == 1, "only whole periods")
        check(e.prepare(fmt(), capture: false, ring: ring, period: 1920) == .busy)
        let src = pattern(8)
        e.commit(3 * 1920)
        check(d.writes.count == 3)
        d.consume()
        check(e.position() == 1920 && Array(d.played[0][0..<8]) == [src[0], src[1], src[0], src[1], src[2], src[3], src[2], src[3]])
        check(e.setGain(q13: 0xffff) == .success && e.gain == 0x2000 && e.setGain(q13: 0x1000) == .success && d.config[0x6004]?[0x0800_1035] == words(0x1000))
        e.commit(6 * 1920 + 8)
        check(d.writes.count == 4)
        d.consume(4)
        check(e.position() == 0 && d.writes.count == 1)
        d.consume()
        check(e.position() == 2 * 1920 && d.writes.isEmpty)
        k.t += 100_000
        e.poll()
        check(d.writes.count == 1 && e.underruns == 1)
        d.consume()
        check(d.played.last![15] != 0 && d.played.last![16...].allSatisfy { $0 == 0 }, "tail padded with silence")
        d.log = []
        check(e.trigger(false) == .success && d.log == ["stop 4005", "stop 4001", "close 4005", "close 4001"] && e.position() == 0)
        check(e.trigger(true) == .success && d.graphs.count == 2 && d.writes.isEmpty)
        check(e.release() == .success && d.graphs.isEmpty && d.maps.isEmpty && d.mem.live.isEmpty)

        // Without commit the engine cycles freely.
        var f = Engine(link: connect(d, k), dma: d.mem, speakers: .speakers(2))
        check(f.prepare(fmt(48000, 2, 24), capture: false, ring: dma(4 * 3840), period: 3840) == .success)
        check(d.config[0x6001]?[0x0800_100c] == words(1, 0x0900_1000, 18, 48000) + halves(24, 1, 32, 23, 1, 2) + [1, 2, 0, 0])
        check(d.config[0x6002]?[0x0800_1008]?.count == 32)
        check(f.trigger(true) == .success && d.writes.count == 4)
        d.consume(4)
        check(f.position() == 3 * 3840 && f.position() == 0 && d.writes.count == 4, "a full lap stays visible")
        d.busy = 2
        d.consume()
        f.poll(); f.poll(); f.poll()
        check(d.writes.count == 4, "busy channel retried")
        f.release()
    }

    static func capture() {
        let d = DSP()
        var e = Engine(link: connect(d), dma: d.mem)
        check(e.periodFrames(fmt(), capture: true) == 1536)
        check(e.prepare(fmt(), capture: true, ring: dma(7680), period: 1920) == .invalidArgument)
        check(e.prepare(fmt(96000), capture: true, ring: dma(24576), period: 6144) == .unsupported)
        let ring = dma(3 * 6144)
        check(e.prepare(fmt(), capture: true, ring: ring, period: 6144) == .success)
        check(d.log == ["map", "open 4018", "open 4003", "prep 4003", "prep 4018"])
        check(d.config[0x6180]?[0x0800_1063] == pad8(words(3, 1, 3)) && d.config[0x6024] == nil)
        check(d.config[0x6023]?[0x0800_1008] == pad8(words(1, 0x0900_1000, 20) + halves(16, 1, 16, 15, 1, 1, 0, 2) + [1, 2, 0, 0]))
        d.log = []
        check(e.trigger(true) == .success && d.log == ["start 4003", "start 4018"] && d.reads.count == 3)
        d.produce(pattern(6144))
        check(e.position() == 6144 && Array(ring.cpu[0..<6144]) == pattern(6144) && d.reads.count == 3)
        d.produce(pattern(100, 5))
        check(e.position() == 12288 && Array(ring.cpu[6144..<6244]) == pattern(100, 5) && ring.cpu[6244] == 0)
        d.produce([1, 2, 3, 4], claim: 100_000)
        check(e.position() == 0 && e.errors == 1 && ring.cpu[12288] == 0, "oversized reply dropped")
        d.log = []
        check(e.trigger(false) == .success && d.log == ["stop 4018", "stop 4003", "close 4003", "close 4018"])
        e.release()
        check(d.mem.live.isEmpty)
    }

    static func engineErrors() {
        let d = DSP(), link = connect(d)
        var e = Engine(link: link, dma: d.mem, speakers: .speakers(2))
        let ring = dma(7680)
        check(e.prepare(fmt(48000, 1), capture: false, ring: ring, period: 1920) == .unsupported)
        check(e.prepare(fmt(48000, 2, 32), capture: false, ring: ring, period: 1920) == .unsupported)
        check(e.prepare(fmt(), capture: false, ring: ring, period: 64) == .invalidArgument)
        check(e.prepare(fmt(), capture: false, ring: ring, period: 7680) == .invalidArgument)
        check(e.prepare(fmt(), capture: false, ring: ring, period: -4) == .invalidArgument)
        var wide = Engine(link: link, dma: d.mem)
        check(wide.prepare(fmt(), capture: false, ring: ring, period: .max) == .invalidArgument)
        d.mem.limit = 100
        check(e.prepare(fmt(), capture: false, ring: ring, period: 1920) == .exhausted && e.step == .memory)
        d.mem.limit = .max
        d.refuse[0x0100_100c] = 7
        check(e.prepare(fmt(), capture: false, ring: ring, period: 1920) == .fault && e.step == .mapping && e.lastError == 7 && d.mem.live.isEmpty)
        d.refuse = [0x0100_1006: 4]
        check(e.prepare(fmt(), capture: false, ring: ring, period: 1920) == .fault && e.step == .configure && e.lastError == 4 && d.graphs.isEmpty)
        d.refuse = [:]
        d.limit = 512
        check(e.prepare(fmt(), capture: false, ring: ring, period: 1920) == .success && d.shared == 1, "large graph goes through shared memory")
        var other = Engine(link: link, dma: d.mem)
        check(other.prepare(fmt(), capture: false, ring: ring, period: 1920) == .busy)
        d.refuse = [0x0100_1002: 6]
        check(e.trigger(true) == .fault && e.step == .start && e.lastError == 6 && d.graphs.isEmpty)
        d.refuse = [:]
        check(e.trigger(true) == .success)
        // Noise and stale completions are ignored.
        d.inbox.append([1, 2, 3])
        var stray = d.writes[0]; stray.token = 99
        d.inbox.append(stray.reply(0x0500_1004, words(0, 0, 0, 0)))
        d.inbox.append(stray.reply(0x0500_1004, words(0)))
        d.consume(status: 3)
        check(e.position() == 1920 && e.errors == 2 && e.lastError == 3)
        d.inbox.append(d.writes[0].result(8))
        e.poll()
        check(e.step == .faulted && e.lastError == 8)
        check(e.trigger(true) == .success && e.step == .running)
        d.refuse = [0x0100_100d: 1]
        check(e.release() == .fault && d.mem.live.count == 1, "mapped memory is kept")
        d.refuse = [:]
        check(e.release() == .success && d.mem.live.isEmpty)

        d.notReady = 3
        check(link.waitUntilReady() == .success)
        d.notReady = 100
        check(link.waitUntilReady(attempts: 3) == .timedOut)
        d.silent = true
        check(e.prepare(fmt(), capture: false, ring: ring, period: 1920) == .timedOut && e.lastError == 0xffff_ffff)
        let high = MockDMA(at: 0x1_0000_0000)
        var h = AudioReachEngine(link: link, dma: high)
        check(h.prepare(fmt(), capture: false, ring: ring, period: 1920) == .invalidArgument && high.live.isEmpty)
    }

    static func card() {
        typealias Card = LPASSCard<MockRegs, DSP, MockClock, MockResources>
        let d = DSP(), k = MockClock(), link = connect(d, k), board = MockResources()
        let lpi = MockRegs(0x20000), va = vaRegs(), lm = MockRegs(0x1000), rm = MockRegs(0x1000)
        let amps = [Peripheral.amp(0), Peripheral.amp(1), Peripheral.amp(0), Peripheral.amp(1)]
        let left = QcomMaster([amps[0], amps[1]]), right = QcomMaster([amps[2]])
        var a = arena(Card.arenaBytes)
        let c = Card(link: link, clock: k, blocks: LPASSCardBlocks(pins: lpi, microphones: va, leftMacro: lm, leftBus: left.r,
                                                                   rightMacro: rm, rightBus: right.r), board: board, arena: &a)!
        check(c.configure(fmt(), capture: false) == .notReady)
        check(c.start() == .timedOut && c.step == .bus && c.failedSide == 1)
        check(d.votes.isEmpty && board.log.last == "supply vdd-io off" && lpi[0xd004] == 0, "failure unwinds")
        right.devices = [amps[2], amps[3]]; board.log = []
        check(c.start() == .success && c.step == .ready)
        check(Set(d.votes.keys) == [1, 2, 0x30c, 0x314, 0x316])
        check(board.log == ["supply vdd-io on", "supply vdd-1p8 on"])
        check(lpi[0xc004] == 2 && lpi[0xd004] == 2 && lpi[0xa000] == 0x808 && lpi[0x8000] == 0x2c4)
        check(c.amplifier(3)?.unique == 1 && c.amplifier(4) == nil && c.endpoint(0)?.connected == true && c.endpoint(1)?.capture == true)

        var out = PCMStream(engine: Engine(link: link, dma: d.mem, speakers: c.speakerPort), codec: c, buffer: dma(32768))
        var rec = PCMStream(engine: Engine(link: link, dma: d.mem), codec: c, buffer: dma(32768))
        _ = out.setVolume(percent: 100)
        check(out.configure(fmt(), capture: false) == .success && rec.configure(fmt(), capture: true) == .success)
        check(lm[0x400] == 0x34 && rm[0x480] == 0x34 && amps.allSatisfy { $0[0x120] == 1 && $0[0x3430] == 0 })
        check(out.write(keep(pattern(3840))) == 3840 && out.start() == .success && rec.start() == .success)
        check(amps.allSatisfy { $0[0x3430] == 1 } && rm[0x400] == 0x24 && va[0x400] == 0x24)
        d.consume()
        d.produce(pattern(6144, 3))
        let got = bytes(8192)
        check(rec.read(into: got) == 6144 && Array(got[0..<6144]) == pattern(6144, 3))
        check(out.write(keep(pattern(1920))) == 1920 && out.ring?.hardware == 1920 && out.ring?.glitches == 0)
        c.poll()
        check(out.stop() == .success && rec.stop() == .success)
        check(amps.allSatisfy { $0[0x3430] == 0 } && lm[0x400] == 0x34 && va[0x84] == 0)
        out.engine.release(); rec.engine.release()
        c.stop()
        check(d.votes.isEmpty && d.mem.live.isEmpty && lpi[0xc004] == 0 && board.log.suffix(2) == ["supply vdd-1p8 off", "supply vdd-io off"])

        d.refuseVote = 0x314
        check(c.start() == .denied && c.step == .macro && c.clocks.lastClock == 66 && d.votes.isEmpty)
    }
}
