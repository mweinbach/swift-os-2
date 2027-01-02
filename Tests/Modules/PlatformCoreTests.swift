import SwiftOSDriverCore

func list<T>(_ a: [T]) -> UnsafeBufferPointer<T> {
    let b = storage(a.count) as UnsafeMutableBufferPointer<T>
    _ = b.initialize(from: a)
    return UnsafeBufferPointer(b)
}

func slowClock() -> MockClock { let c = MockClock(); c.step = 200_000; return c }
func expect(_ ok: Bool, line: UInt = #line) { if !ok { fatalError("mock invariant at line \(line)") } }

// MARK: - Mocks

final class Link: MessageChannelHost {
    var busy = 0, status = DriverStatus.success, sent: [[UInt8]] = [], inbox: [[UInt8]] = []
    var replies: [[UInt8]] = [], ids: [UInt16] = []
    func send(_ channel: UInt16, _ m: UnsafeRawBufferPointer) -> DriverStatus {
        ids.append(channel)
        if busy > 0 { busy -= 1; return .busy }
        guard status == .success else { return status }
        sent.append(array(m)); inbox += replies
        return .success
   }
    func receive(_ channel: UInt16, into b: UnsafeMutableRawBufferPointer) -> Int? {
        guard !inbox.isEmpty else { return nil }
        let m = inbox.removeFirst()
        b.copyBytes(from: m)
        return m.count
   }
}

final class Chip: CascadedIRQChip {
    var masked: [UInt32: Bool] = [:], triggers: [UInt32: InterruptTrigger] = [:], pending: [UInt32] = []
    var configureStatus = DriverStatus.success, maskStatus = DriverStatus.success
    func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus {
        triggers[line] = trigger; return configureStatus
   }
    func setMasked(line: UInt32, _ m: Bool) -> DriverStatus {
        if maskStatus == .success { masked[line] = m }
        return maskStatus
   }
    func nextPending() -> UInt32? { pending.isEmpty ? nil : pending.removeFirst() }
}

let handler: IRQHandler = { c, _ in c!.load(as: UInt32.self) }

final class Memory: DMABackend {
    var next: UInt64 = 0x8000_0000, ceiling: UInt64 = 0, alignment: UInt64 = 0, skew = 0
    var refuse = false, live = 0, log: [String] = []
    func allocate(bytes: UInt64, alignment a: UInt64, below limit: UInt64) -> DMABuffer? {
        ceiling = limit; alignment = a
        if refuse { return nil }
        live += 1
        defer { next += 0x10000 }
        return dma(Int(bytes) + skew, at: next)
   }
    func free(_ b: DMABuffer) { live -= 1 }
    func clean(_ b: DMABuffer) { log.append("clean") }
    func invalidate(_ b: DMABuffer) { log.append("inv") }
}

final class MMU: IOMMUDriver {
    var kind: IOMMUKind { .armSMMUv3 }
    var pageSize: UInt64 { 4096 }
    var maps: [UInt64: (UInt64, IOMMUAccess)] = [:]
    var failMap = false, failUnmap = false
    func createDomain() -> UInt32? { 1 }
    func destroyDomain(_ d: UInt32) -> DriverStatus { .success }
    func attach(stream: UInt32, to d: UInt32) -> DriverStatus { .success }
    func detach(stream: UInt32) -> DriverStatus { .success }
    func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        if failMap { return .fault }
        maps[deviceAddress] = (physicalAddress, access); return .success
   }
    func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus {
        if failUnmap { return .fault }
        maps[deviceAddress] = nil; return .success
   }
    func invalidate(domain: UInt32) -> DriverStatus { .success }
}

final class Conduit: FirmwareCallConduitDriver {
    var last: [UInt64] = [], result: Int32 = 0
    func call(_ f: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64) -> FirmwareCallResult {
        last = [f, a, b, c]
        return FirmwareCallResult(UInt64(UInt32(bitPattern: result)))
   }
}

struct Level { var perf: UInt32, khz: UInt32 = 0, index: UInt32 = 0 }
struct Domain {
    var attributes: UInt32 = 0xc000_0000, sustainedKHz: UInt32 = 2_000_000, sustainedLevel: UInt32 = 100
    var levels: [Level], current: UInt32 = 0
}

func packed(_ b: [UInt8]) -> [UInt32] {
    stride(from: 0, to: b.count, by: 4).map { i in
        (0..<4).reduce(UInt32(0)) { $0 | (i + $1 < b.count ? UInt32(b[i + $1]) << UInt32($1 * 8) : 0) }
   }
}

/// SCMI platform behind shared memory. Ringing the doorbell serves the request.
final class Firmware: MailboxController {
    let mem = MockRegs(0x200)
    var version: UInt32? = 0x30000
    var protocols: [UInt8] = [0x11, 0x12, 0x13, 0x14, 0x15, 0x16], domains: [Domain] = []
    var requests: [(proto: UInt8, msg: UInt8, args: [UInt32])] = [], override: [UInt8: (Int32, [UInt32])] = [:]
    var bell = DriverStatus.success, silent = false, tamper: ((MockRegs) -> Void)?

    init() { mem[0x04] = 1 }
    func receive(channel: UInt32) -> UInt64? { nil }
    func send(channel: UInt32, message: UInt64) -> DriverStatus {
        expect(channel == 5 && mem[0x04] == 0 && mem[0x10] == 0) // owned by firmware, polled
        if bell != .success { return bell }
        let h = mem[0x18]
        expect(h & 0x300 == 0 && h >> 28 == 0)
        let args = (0..<(Int(mem[0x14]) - 4) / 4).map { mem[UInt64(0x1c + $0 * 4)] }
        requests.append((UInt8(truncatingIfNeeded: h >> 10), UInt8(truncatingIfNeeded: h), args))
        if silent { return .success }
        let (s, words) = override[requests.last!.msg] ?? serve(requests.last!.proto, requests.last!.msg, args)
        mem[0x1c] = UInt32(bitPattern: s)
        for (i, w) in words.enumerated() { mem[UInt64(0x20 + i * 4)] = w }
        mem[0x14] = UInt32(8 + words.count * 4)
        mem[0x04] = 1
        tamper?(mem)
        return .success
   }

    func serve(_ p: UInt8, _ m: UInt8, _ a: [UInt32]) -> (Int32, [UInt32]) {
        switch (p, m) {
        case (0x10, 0): return (0, [0x20000])
        case (0x10, 3): return (0, packed(Array("QCOM".utf8) + [UInt8](repeating: 0, count: 12)))
        case (0x10, 6):
            let skip = Int(a[0])
            if skip > protocols.count { return (-2, []) }
            let page = Array(protocols[skip...].prefix(4))
            return (0, [UInt32(page.count)] + packed(page))
        case (0x13, 0): return version.map { (0, [$0]) } ?? (-1, [])
        case (0x13, 1): return (0, [0x1_0000 | UInt32(domains.count), 0, 0, 0])
        case (0x13, _):
            guard let id = a.first.map(Int.init), id < domains.count else { return (-4, []) }
            let d = domains[id]
            switch m {
            case 3: return (0, [d.attributes, 500, d.sustainedKHz, d.sustainedLevel] + packed(Array("cpu".utf8)) + [0, 0, 0])
            case 4:
                let skip = Int(a[1]), page = d.levels[skip...].prefix(2)
                let left = d.levels.count - skip - page.count
                var w = [UInt32(page.count) | UInt32(left) << 16]
                for l in page {
                    w += [l.perf, l.perf * 10, 0x7_0000 | 40]
                    if (version ?? 0) >= 0x40000 { w += [l.khz, l.index] }
               }
                return (0, w)
            case 5: return (0, [])
            case 7: domains[id].current = a[1]; return (0, [])
            case 8: return (0, [d.current])
            default: return (-1, [])
           }
        default: return (-1, [])
       }
   }
}

typealias Channel = SCMIChannel<MockRegs, Firmware, MockClock>
func channel(_ f: Firmware) -> Channel { Channel(memory: f.mem, bell: f, doorbell: 5, clock: MockClock())! }
func performance(_ f: Firmware, points: Int = 16) -> SCMIPerformance<MockRegs, Firmware, MockClock> {
    SCMIPerformance(channel: channel(f), domains: storage(4), points: storage(points))
}

func tpmFrame(_ tag: Int, _ code: Int, _ body: [UInt8] = []) -> [UInt8] {
    be16(tag) + be32(10 + body.count) + be32(code) + body
}

final class TPM: TPMTransport {
    var interface: TPMInterface { .fifo }
    var sent: [[UInt8]] = [], code = 0, body: [UInt8] = []
    var properties: [Int: Int]?, down = false
    func transact(command: UnsafeRawBufferPointer, response: UnsafeMutableRawBufferPointer) -> Int? {
        let c = array(command)
        sent.append(c)
        if down { return nil }
        var out = body
        if let properties, getBE(c, 6) == 0x17a {
            let p = getBE(c, 14)
            out = [0] + be32(6) + be32(1) + be32(p) + be32(properties[p] ?? 0)
       }
        let r = code == 0 ? tpmFrame(getBE(c, 0, 2), 0, out) : tpmFrame(0x8001, code)
        response.copyBytes(from: r)
        return r.count
   }
}

final class FIFO: TPMFIFORegisters {
    var access: UInt8 = 0x80, status: UInt8 = 0x80, grant = true, expectMore = false, burst = 7
    var command: [UInt8] = [], reply: [UInt8] = [], answer: [UInt8] = [], released = false
    func read8(_ o: UInt64) -> UInt8 {
        switch o {
        case 0x00: return access
        case 0x18: return status | (expectMore ? 0x08 : 0)
        case 0x19: return UInt8(burst & 0xff)
        case 0x1a: return UInt8(burst >> 8)
        case 0x24: return reply.removeFirst()
        default: fatalError("fifo read \(o)")
       }
   }
    func write8(_ v: UInt8, _ o: UInt64) {
        switch (o, v) {
        case (0x00, 0x02): if grant { access = 0xa0 }
        case (0x00, 0x20): access = 0x80; released = true
        case (0x18, 0x40): status = 0xc0; reply = []
        case (0x18, 0x20): reply = answer; status = answer.isEmpty ? 0x80 : 0x90
        case (0x24, _): command.append(v); status = 0x80
        default: fatalError("fifo write \(o)")
       }
   }
}

/// Order-sensitive stand-in for SHA-256.
func mix(_ input: [UInt8]) -> [UInt8] {
    (0..<32).map { i in input.enumerated().reduce(UInt8(i)) { ($0 &* 31) &+ $1.element &+ UInt8($1.offset & 0xff) } }
}
struct Mixer: CryptoEngine {
    var fail = false
    func supports(_ a: CryptoAlgorithm) -> Bool { a == .sha256 }
    func digest(_ a: CryptoAlgorithm, key: CryptoKey, input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer) -> DriverStatus {
        expect(a == .sha256 && input.count == 64 && output.count == 32)
        output.copyBytes(from: mix(array(input)))
        return fail ? .fault : .success
   }
    func cipher(_ a: CryptoAlgorithm, encrypt: Bool, key: CryptoKey, nonce: UnsafeRawBufferPointer, associatedData: UnsafeRawBufferPointer, input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer, tag: UnsafeMutableRawBufferPointer) -> DriverStatus { .unsupported }
}

func node(_ name: StaticString, _ c: DeviceClass, parent: Int = -1, compat: String = "") -> GraphDevice {
    GraphDevice(DeviceDescriptor(identity: .named(.deviceTree, name), deviceClass: c),
                nodeName: GraphText(keep("node@1000")), compatibles: GraphText(keep(compat)), parent: parent)
}
func graph(_ devices: Int = 8, _ resources: Int = 16, _ edges: Int = 16) -> DeviceGraph {
    var a = arena(65536)
    return DeviceGraph(arena: &a, devices: devices, resources: resources, edges: edges)
}
func order(_ g: DeviceGraph) -> [Int] { (0..<g.count).compactMap { g.startupDevice($0) } }

@main
struct PlatformCoreTests {
    static func main() {
        wire(); containers(); channels()
        deviceGraph()
        interrupts()
        dmaTests()
        cpu(); governor()
        scmi(); scmiPerformance()
        tpm(); tpmTransports(); eventLog()
        print("platform core tests: \(checksRun) checks passed")
    }

    // MARK: Wire

    static func wire() {
        let b = keep([1, 2, 3, 4, 5, 6, 7, 8])
        check(Bytes.r8(b, 1) == 2 && Bytes.r16(b, 0) == 0x0201 && Bytes.r32(b, 4) == 0x0807_0605)
        check(Bytes.r64(b, 0) == 0x0807_0605_0403_0201 && Bytes.r16be(b, 0) == 0x0102 && Bytes.r32be(b, 0) == 0x0102_0304)
        check(Bytes.r8(b, 8) == 0 && Bytes.r32(b, 6) == 0 && Bytes.r64(b, -1) == 0 && Bytes.r32be(b, Int.max) == 0)
        check(array(Bytes.part(b, 6, 2)) == [7, 8] && Bytes.part(b, 6, 3).count == 0)
        check(array(Bytes.rest(b, from: 7)) == [8] && Bytes.rest(b, from: 9).count == 0 && Bytes.rest(b, from: -1).count == 0)
        let e = Bytes.empty, em = Bytes.emptyMutable
        check(Bytes.part(e, 0, 0).count == 0 && Bytes.rest(e, from: 0).count == 0 && Bytes.part(em, 0, 0).count == 0)
        check(Bytes.text(e, 0, 0).count == 0 && Bytes.frozen(em).count == 0 && !Bytes.hasSuffix(e, "x"))

        let m = bytes(16)
        Bytes.w16(0xbeef, m, 0); Bytes.w32(0x0102_0304, m, 2); Bytes.w64(0x1122_3344_5566_7788, m, 6); Bytes.w32(1, m, 14)
        check(array(m) == hexBytes("efbe 04030201 8877665544332211 0000"))
        check(Bytes.frozen(m, 3).count == 3 && Bytes.frozen(m, 99).count == 16 && Bytes.frozen(m, -1).count == 0)
        Bytes.setShared32(0xa1b2_c3d4, m, 4); Bytes.setShared32(0x0a0b_0c0d, m, 9); Bytes.setShared32(1, m, 14)
        check(Bytes.shared32(m, 4) == 0xa1b2_c3d4 && Bytes.shared32(m, 9) == 0x0a0b_0c0d && Bytes.shared32(m, 14) == 0)
        check(getLE(array(m), 4) == 0xa1b2_c3d4 && getLE(array(m), 9) == 0x0a0b_0c0d)

        let t = keep(Array("abc\0xyz".utf8))
        check(string(Bytes.text(t, 0, 7)) == "abc" && string(Bytes.text(t, 4, 3)) == "xyz" && Bytes.text(t, 4, 9).count == 0)
        check(Bytes.hasSuffix(keep("vdd-supply"), "-supply") && !Bytes.hasSuffix(keep("vdd"), "-supply"))
        check(Bytes.alignUp(UInt64(4097), 4096) == 8192 && Bytes.alignUp(UInt64(64), 64) == 64)
        check(Bytes.alignUp(UInt64(1), 3) == nil && Bytes.alignUp(UInt64(1), 0) == nil && Bytes.alignUp(UInt64.max, 8) == nil)
        check(Bytes.alignUp(13, 8) == 16 && Bytes.tag("ABCD") == 0x4443_4241)
        check(Bytes.crc32(keep("123456789")) == 0xcbf4_3926 && Bytes.crc32(e) == 0)

        let ring = bytes(6), out = bytes(4)
        Bytes.ringWrite(keep([1, 2, 3, 4]), into: ring, at: 4)
        check(array(ring) == [3, 4, 0, 0, 1, 2])
        Bytes.ringRead(Bytes.frozen(ring), at: 4, into: out, 4)
        check(array(out) == [1, 2, 3, 4])
        Bytes.ringRead(Bytes.frozen(ring), at: 0, into: out, 5); Bytes.ringWrite(b, into: ring, at: 0)
        Bytes.ringRead(e, at: 0, into: out, 0); Bytes.ringWrite(e, into: em, at: 0)
        check(array(out) == [1, 2, 3, 4] && array(ring) == [3, 4, 0, 0, 1, 2])

        for big in [false, true] {
            var w = ByteWriter(bytes(24), bigEndian: big)
            w.u8(0x12); w.u16(0x3456); w.u32(0x789a_bcde); w.align(8); w.u64(0x0102_0304_0506_0708); w.raw(keep([9]))
            w.patch(0xffee, 2, at: 1)
            let expect = big ? "12ffee 789abcde 00 0102030405060708 09" : "12eeff debc9a78 00 0807060504030201 09"
            check(w.result == 17 && array(w.written) == hexBytes(expect))
            var r = ByteReader(w.written, bigEndian: big)
            check(r.u8() == 0x12 && r.u16() == 0xffee && r.u32() == 0x789a_bcde && r.remaining == 10)
            r.skip(1)
            check(r.u64() == 0x0102_0304_0506_0708 && r.ok)
            check(r.u16() == 0 && !r.ok && r.u8() == 0, "failure sticks")
            w.u64(1); w.u8(1)
            check(w.result == nil && w.count == 17)
        }
        var r = ByteReader(b, at: 9); check(!r.ok && r.take(0).count == 0)
        r = ByteReader(b, at: 2); check(r.value(3) == 0x050403); r.fail(); check(r.u8() == 0)
        r = ByteReader(b); r.skip(-1); check(!r.ok)
        var w = ByteWriter(bytes(2)); w.zeros(3); check(!w.ok)
        w = ByteWriter(bytes(2)); w.raw(b); check(!w.ok)

        var regs = MockRegs()
        regs[8] = 0xff
        regs.modify32(8, clear: 0x0f, set: 0x100)
        check(regs[8] == 0x1f0)
        regs.write64(0x1122_3344_5566_7788, 0x10)
        check(regs[0x10] == 0x5566_7788 && regs.read64(0x10) == 0x1122_3344_5566_7788)
        var reads: UInt32 = 0
        regs.onRead = { _ in reads += 1; return reads }
        check(regs.poll32(0, mask: 0xf, equals: 3) == 3 && regs.poll32(0, mask: 0x100, equals: 0x100, attempts: 5) == nil)
        var clock = MockClock(); clock.delay(microseconds: 1000); check(clock.t >= 1000)
        check(rendered { $0.text(DriverStatus.timedOut.label) } == "timeout")
        check(rendered {
            $0.kv("a", UInt64(7)); $0.kv("b", 8); $0.kv("c", hex: 0xab); $0.kv("d", "e"); $0.kv("f", bytes: keep("g"))
            $0.byte(32); $0.signed(-42); $0.byte(32); $0.signed(Int64.min); $0.byte(32); $0.dump(keep([0, 0xaf]))
        } == " a=7 b=8 c=0xab d=e f=g -42 -9223372036854775808 00af")
    }

    static func containers() {
        var l = FixedList<Int>(storage(4))
        for i in 1...4 { check(l.append(i)) }
        check(l.isFull && !l.append(5) && l.at(4) == nil && l.at(-1) == nil && l.firstIndex { $0 == 3 } == 2)
        l.remove(at: 1); check(Array(l.storage[0..<l.count]) == [1, 3, 4])
        l.swapRemove(0); check(Array(l.storage[0..<l.count]) == [4, 3])
        l[0] = 9; l.remove(at: 7); l.swapRemove(-1); check(l[0] == 9 && l.count == 2)
        l.removeAll(); check(l.count == 0 && l.capacity == 4)

        var q = FixedQueue<Int>(storage(3))
        check(q.pop() == nil && q.push(1) && q.push(2) && q.pop() == 1 && q.push(3) && q.push(4))
        check(q.isFull && !q.push(5) && q.peek() == 2 && q.peek(2) == 4 && q.peek(3) == nil)
        check(q.pop() == 2 && q.pop() == 3 && q.pop() == 4 && q.pop() == nil)
        _ = q.push(1); q.removeAll(); check(q.count == 0)
        var none = FixedQueue<Int>(UnsafeMutableBufferPointer(start: nil, count: 0))
        check(!none.push(1) && none.pop() == nil && none.peek() == nil)

        let block = bytes(128)
        block.initializeMemory(as: UInt8.self, repeating: 0xff)
        var a = StorageArena(block)
        check(array(a.bytes(5, alignment: 1)) == [0, 0, 0, 0, 0])
        let t = a.table(UInt64.self, 4)
        check(t.count == 4 && Int(bitPattern: t.baseAddress) % 16 == 0 && a.used == 48 && !a.exhausted)
        check(a.table(UInt64.self, 100).count == 0 && a.exhausted && a.used == 48)
        check(a.bytes(-1).count == 0 && a.bytes(80).count == 80)

        check(RingCursor(capacity: 1) == nil)
        var c = RingCursor(capacity: 4)!
        check(c.free == 3 && c.consume() == nil && c.produce(0) == nil && c.produce(4) == nil)
        check(c.produce(3) == 0 && c.produce() == nil && c.consume(2) == 0 && c.produce(2) == 3)
        check(c.head == 1 && c.tail == 2 && c.used == 3)
        check(!c.observeTail(-1) && !c.observeTail(4) && c.observeTail(0) && c.used == 1 && !c.observeTail(2) && !c.observeTail(3))
        check(!c.observeHead(0) && !c.observeHead(4) && c.observeHead(3) && c.used == 3)

        var f = FenceTimeline()
        check(f.issue() == 1 && f.issue() == 2 && f.issue() == 3 && f.pending == 3)
        check(!f.signal(4) && !f.signal(0) && f.signal(2) && !f.signal(2) && !f.signal(1))
        check(f.isComplete(1) && f.isComplete(2) && !f.isComplete(3))
        check(!f.signal(wrapping: 1) && !f.signal(wrapping: 4) && f.signal(wrapping: 3) && f.pending == 0)
        _ = f.issue(); f.abandon(); check(f.isComplete(4) && f.pending == 0)

        var s = BitSet64(); check(s.isEmpty && s.first == nil)
        s.insert(63); s.insert(5); s.insert(64); s.insert(-1)
        check(s.count == 2 && s.first == 5 && s.contains(63) && !s.contains(64))
        s.remove(5); check(s.first == 63)
        s = BitSet64(0b101)
        check(s.claim() == 1 && s.claim(below: 3) == nil && s.claim() == 3)
        s = BitSet64(.max); check(s.claim(below: 100) == nil)
    }

    static func channels() {
        let link = Link(), host = UnsafeMutablePointer<Link>.allocate(capacity: 1)
        host.initialize(to: link)
        var ch = HostedChannel(host: host, id: 9)
        var clock = MockClock(), others: [[UInt8]] = []
        let out = bytes(16)
        func run(_ req: UnsafeRawBufferPointer) -> Int? {
            ch.transact(req, into: out, clock: &clock, microseconds: 2000, other: { others.append(array($0)) }) { $0[0] == 0xaa }
        }
        link.busy = 2; link.inbox = [[1]]; link.replies = [[2], [0xaa, 3]]
        check(run(keep([7, 7])) == 2 && array(Bytes.frozen(out, 2)) == [0xaa, 3])
        check(others == [[1], [2]] && link.sent == [[7, 7]] && link.ids == [9, 9, 9])

        // The request may live in the reply buffer.
        out.copyBytes(from: [5, 6, 7])
        link.busy = 1; link.inbox = [[1, 1, 1]]; link.replies = [[0xaa]]
        check(run(Bytes.frozen(out, 3)) == 1 && link.sent.last == [5, 6, 7] && others.last == [1, 1, 1])

        link.replies = [[4]]; check(run(keep([1])) == nil && others.last == [4])
        link.status = .denied; check(run(keep([1])) == nil)
        link.status = .success; link.busy = 1000; check(run(keep([1])) == nil)
    }

    // MARK: Device graph

    static func deviceGraph() {
        let names = keep("core\0bus\0\0aux")
        check(string(StringList.item(names, 1)!) == "bus" && StringList.item(names, 2)!.count == 0)
        check(StringList.index(of: "aux", in: names) == 3 && StringList.item(names, 4) == nil)
        check(StringList.item(keep("a\0"), 1) == nil && StringList.item(Bytes.empty, 0) == nil && StringList.item(names, -1) == nil)
        check(GraphText().isEmpty && GraphText("abc").matches("abc") && GraphText("abc").name.matches("abc"))
        check(GraphText("a b").name.isEmpty)
        check(GraphResourceKind.clock.ordersStartup && !GraphResourceKind.link.ordersStartup)
        check(Set((0...19).map { i in rendered { $0.text(GraphResourceKind(rawValue: UInt8(i))!.label) } }).count == 20)

        var g = graph()
        let uart = g.add(node("qcom,geni-uart", .serial, parent: 2, compat: "qcom,geni-uart\0qcom,geni\0"))!
        let clk = g.add(node("qcom,gcc", .clockController))!
        let bus = g.add(node("qcom,wrapper", .busBridge))!
        let other = g.add(node("arm,pl011", .serial))!
        check(g[uart].isCompatible("qcom,geni") && !g[uart].isCompatible("qcom") && g[clk].isCompatible("qcom,gcc"))
        check(g.find(.serial) == uart && g.find(.serial, after: uart) == other && g.find(.serial, after: other) == nil)
        check(g.find(compatible: "arm,pl011") == other && g.find(mentioning: "GENI", after: 0) == nil)
        check(g.find(mentioning: "NODE@") == 0 && g.count(.serial) == 2)

        g.add(GraphResource(.registers, name: GraphText("se"), value: 0xa9_0000, extra: 0x4000), to: uart)
        g.add(GraphResource(.interrupt, name: GraphText("rx"), value: 633, extra: 4), to: uart)
        g.add(GraphResource(.interrupt, supplier: bus, supplierHandle: 0x21, value: 3, extra: 99), to: uart)
        g.add(GraphResource(.clock, name: GraphText("core"), supplier: clk, value: 12), to: uart)
        g.add(GraphResource(.clock, supplier: clk, value: 13), to: uart)
        g.add(GraphResource(.registers, value: 0x10_0000, extra: 0x1000), to: clk)
        g.add(GraphResource(.link, supplier: uart), to: clk)
        g.add(GraphResource(.powerDomain, supplier: bus), to: clk)
        check(!g.add(GraphResource(.reset), to: uart) && !g.add(GraphResource(.reset), to: 9), "resources are contiguous")
        check(g.registers(uart) == MMIORange(base: 0xa9_0000, length: 0x4000) && g.registers(uart, named: "se") == g.registers(uart))
        check(g.registers(uart, 1) == nil && g.registers(clk)?.base == 0x10_0000 && g.registers(bus) == nil)
        check(g.interrupt(uart, named: "rx") == InterruptRoute(domain: .system, number: 633, trigger: .levelHigh))
        check(g.interrupt(uart, 1) == InterruptRoute(domain: .secondary, number: 3, trigger: .unspecified, controller: 0x21))
        check(g.resourceCount(uart, .clock) == 2 && g.resource(uart, .clock, 1)?.value == 13)
        check(g.resource(uart, .clock, named: "core")?.value == 12 && g.resource(uart, at: 5) == nil && g.resource(-1, at: 0) == nil)

        g.update(uart) {
            $0.descriptor.registers = MMIORange(base: 0xa9_0000, length: 0x4000)
            $0.descriptor.interrupt = InterruptRoute(domain: .system, number: 633)
        }
        g.resolve(); g.resolve()
        check(order(g) == [bus, clk, uart, other] && g.startupDevice(4) == nil && g.edges.count == 3)
        check(g[bus].depth == 0 && g[clk].depth == 1 && g[uart].depth == 2 && g.brokenCycles == 0)
        let scratch: UnsafeMutableBufferPointer<UInt8> = storage(8)
        check(g.transitiveSuppliers(of: uart, scratch: scratch) == 2 && g.transitiveSuppliers(of: bus, scratch: scratch) == 0)
        check(g.transitiveSuppliers(of: uart, scratch: storage(2)) == 0)
        g.depend(other, on: uart); g.depend(other, on: other)
        check(g.transitiveSuppliers(of: other, scratch: scratch) == 3)
        g.resolve()
        check(g.edges.count == 4 && g[other].depth == 3 && order(g) == [bus, clk, uart, other], "explicit edges survive resolve")
        check(rendered { g.writeSummary(to: &$0, prefix: ">") } == ">GRAPH devices=4 resources=8 edges=4 cycles=0\n")
        let text = rendered { g.writeOrder(to: &$0, resources: true) }
        check(text.hasPrefix("DEVICE 0 class=bridge qcom,wrapper node=node@1000 depth=0\n"))
        check(text.contains("DEVICE 2 class=serial qcom,geni-uart node=node@1000 at=0xa90000 irq=633 depth=2\n  reg se 0xa90000 0x4000\n"))
        check(text.contains("  clock core 0xc 0x0 <- qcom,gcc\n"))

        var c = graph()
        _ = c.add(node("a", .serial, parent: 1)); _ = c.add(node("b", .gpioController)); _ = c.add(node("c", .clockController))
        c.add(GraphResource(.clock, supplier: 2), to: 1); c.add(GraphResource(.gpio, supplier: 1), to: 2)
        c.resolve()
        check(order(c) == [1, 0, 2] && c.brokenCycles == 1 && c.transitiveSuppliers(of: 1, scratch: scratch) == 1)
        var tail = graph()
        _ = tail.add(node("a", .serial)); _ = tail.add(node("b", .gpioController)); _ = tail.add(node("c", .clockController))
        tail.add(GraphResource(.gpio, supplier: 1), to: 0); tail.add(GraphResource(.clock, supplier: 2), to: 1)
        tail.add(GraphResource(.gpio, supplier: 1), to: 2)
        tail.resolve()
        check(order(tail) == [1, 0, 2] && tail.brokenCycles == 1, "bystanders wait for the cycle")
        var loop = graph()
        _ = loop.add(node("a", .serial, parent: 1)); _ = loop.add(node("b", .serial, parent: 0)); loop.resolve()
        check(order(loop) == [0, 1] && loop.brokenCycles == 1, "parent loop")

        var small = graph(1, 1, 0)
        _ = small.add(node("a", .serial))
        check(small.add(GraphResource(.reset), to: 0) && !small.overflowed)
        check(!small.add(GraphResource(.reset), to: 0) && small.overflowed && small.add(node("b", .serial)) == nil)
        check(rendered { small.writeSummary(to: &$0) }.hasSuffix(" overflow\n"))
        var tiny = arena(64); check(DeviceGraph(arena: &tiny).overflowed)

        var e = graph()
        _ = e.add(node("a", .serial)); _ = e.add(node("b", .clockController)); _ = e.add(node("c", .serial, parent: 9))
        e.add(GraphResource(.clock, supplier: 1), to: 0)
        e.add(GraphResource(.clock, supplier: 50), to: 2)
        e.add(GraphResource.secondaryInterrupt(supplier: 70, handle: 5, trigger: .edgeBoth, 1, 0x13, 7, controllerSource: 12), to: 2)
        e.resolve()
        e.depend(0, on: 1); e.depend(2, on: 0)
        e.update(0) { $0.resourceCount = 0 }
        e.resolve(); e.resolve()
        check(e.edges.count == 2 && order(e) == [1, 0, 2] && e[2].depth == 2, "explicit edge outlives its resource")
        let shown = rendered { e.writeOrder(to: &$0, resources: true) }
        check(shown.contains("  clock 0x0 0x0\n") && shown.contains("  irq 0x1 0x3 cells 0x13 0x7\n"), shown)
        let wide = e.resource(2, .interrupt)!
        check((0..<4).map { wide.interruptCell($0) } == [1, 0x13, 7, 0] && wide.controllerSource == 12)
        check(wide.route == InterruptRoute(domain: .secondary, number: 1, trigger: .edgeBoth, controller: 5))
        check(GraphResource(.interrupt).controllerSource == nil && e.resource(2, .clock)!.controllerSource == nil)
    }

    // MARK: Interrupts

    static func interrupts() {
        let chip = Chip(), claims = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        claims.initialize(to: 1)
        var d = IRQDispatcher(chip: chip, actions: storage(4), lines: storage(2)); d.stormLimit = 3
        check(!d.dispatch(40) && d.spurious == 1 && d.state(40) == nil)
        check(d.request(line: 40, trigger: .levelHigh, owner: 1, context: claims, handler: handler) == .success)
        check(chip.masked[40] == false && chip.triggers[40] == .levelHigh)
        check(d.request(line: 40, trigger: .levelHigh, owner: 2, shared: true, context: claims, handler: handler) == .busy)
        check(d.dispatch(40) && d.actions[0].count == 1)

        chip.configureStatus = .unsupported
        check(d.request(line: 41, trigger: .edgeRising, owner: 1, context: claims, handler: handler) == .unsupported)
        chip.configureStatus = .success; chip.maskStatus = .fault
        check(d.request(line: 41, trigger: .edgeRising, owner: 1, context: claims, handler: handler) == .fault && d.actions.count == 1 && d.state(41) == nil)
        chip.maskStatus = .success
        check(d.request(line: 41, trigger: .edgeRising, owner: 1, shared: true, context: claims, handler: handler) == .success)
        check(d.request(line: 41, trigger: .edgeRising, owner: 1, shared: true, context: claims, handler: handler) == .busy)
        check(d.request(line: 41, trigger: .levelLow, owner: 2, shared: true, context: claims, handler: handler) == .busy)
        check(d.request(line: 41, trigger: .edgeRising, owner: 2, context: claims, handler: handler) == .busy)
        check(d.request(line: 41, trigger: .edgeRising, owner: 2, shared: true, context: claims, handler: handler) == .success)
        check(d.request(line: 42, trigger: .edgeRising, owner: 2, context: claims, handler: handler) == .exhausted)
        check(d.dispatch(41) && d.actions[1].count == 1 && d.actions[2].count == 1)

        claims.pointee = 0
        d.dispatch(40); d.dispatch(40)
        claims.pointee = 1; d.dispatch(40); claims.pointee = 0
        d.dispatch(40); d.dispatch(40)
        check(chip.masked[40] == false && d.state(40)?.unhandledRun == 2)
        d.dispatch(40)
        check(chip.masked[40] == true && d.state(40)!.stormy && d.state(40)!.masked && d.spurious == 6)
        claims.pointee = 1
        check(d.setMasked(line: 40, false) == .success && !d.state(40)!.stormy && d.state(40)!.unhandledRun == 0)
        chip.maskStatus = .fault
        check(d.setMasked(line: 40, true) == .fault && !d.state(40)!.masked && d.setMasked(line: 99, true) == .invalidArgument)
        chip.maskStatus = .success

        claims.pointee = 0; chip.maskStatus = .fault
        d.dispatch(40); d.dispatch(40); d.dispatch(40)
        check(d.state(40)!.stormy && !d.state(40)!.masked && chip.masked[40] == false)
        chip.maskStatus = .success
        d.dispatch(40)
        check(d.state(40)!.masked && chip.masked[40] == true, "failed storm mask is retried")
        claims.pointee = 1
        check(d.setMasked(line: 40, false) == .success)

        chip.pending = [40, 41, 40]
        check(CascadedIRQ.drain(&d, limit: 2) == 2 && CascadedIRQ.drain(&d) == 1 && CascadedIRQ.drain(&d) == 0)
        check(d.release(line: 41, owner: 1) == .success && chip.masked[41] == false)
        check(d.release(line: 41, owner: 1) == .invalidArgument)
        check(d.release(line: 41, owner: 2) == .success && chip.masked[41] == true && d.state(41) == nil)

        let maps = list([IRQRangeMap(controller: 7, first: 10, parentFirst: 500, count: 4),
                         IRQRangeMap(controller: 7, first: 20, parentFirst: .max, count: 4)])
        check(maps[0].translate(13) == 503 && maps[0].translate(14) == nil && maps[0].translate(9) == nil)
        check(maps[1].translate(20) == .max && maps[1].translate(21) == nil)
        let sys = InterruptRoute(domain: .system, number: 33)
        check(IRQHierarchy.resolve(sys, through: maps) == sys && IRQHierarchy.resolve(InterruptRoute(), through: maps) == nil)
        check(IRQHierarchy.resolve(InterruptRoute(domain: .secondary, number: 11, trigger: .levelLow, controller: 7), through: maps)
              == InterruptRoute(domain: .system, number: 501, trigger: .levelLow))
        check(IRQHierarchy.resolve(InterruptRoute(domain: .secondary, number: 11, controller: 8), through: maps) == nil)

        var msi = MSIAllocator(base: 8192, capacity: 8, doorbell: 0x0808_0040, storage: storage(4))
        let a = msi.allocate(device: 1, count: 2)!, b = msi.allocate(device: 2, count: 4)!, c = msi.allocate(device: 3, count: 2)!
        check(a.firstLine == 8192 && b.firstLine == 8194 && c.firstLine == 8198)
        check(msi.allocate(device: 4, count: 1) == nil && msi.allocate(device: 4, count: 0) == nil)
        check(msi.message(b, 3) == MSIMessage(address: 0x0808_0040, data: 3) && msi.message(b, 4) == nil)
        check(msi.free(device: 1) && !msi.free(device: 1) && msi.allocate(device: 2, count: 1) == nil)
        check(msi.allocate(device: 4, count: 3) == nil && msi.allocate(device: 4, count: 2)?.firstLine == 8192)
        check(msi.free(device: 2) && msi.allocate(device: 5, count: 4)?.firstLine == 8194)
        var top = MSIAllocator(base: .max - 3, capacity: 100, doorbell: 0, storage: storage(4))
        check(top.capacity == 4 && top.allocate(device: 1, count: 5) == nil)
        check(top.allocate(device: 1, count: 3)?.firstLine == .max - 3 && top.allocate(device: 2, count: 1)?.firstLine == .max)
        check(top.allocate(device: 3, count: 1) == nil)
        var all = MSIAllocator(base: 0, capacity: .max, doorbell: 0, storage: storage(2))
        check(all.allocate(device: 1, count: .max) != nil && all.allocate(device: 2, count: .max) == nil)
    }

    // MARK: DMA

    static func dmaTests() {
        let buf = DMABuffer(cpu: bytes(256), physical: 0x1000, device: 0x9000)
        let s = buf.slice(64, 32)!
        check(s.physical == 0x1040 && s.device == 0x9040 && s.length == 32 && dma(8).device == 0x8000_0000)
        check(buf.slice(250, 8) == nil && buf.slice(0, 0) == nil && buf.slice(-1, 4) == nil)
        let w = DMAWindow(cpuBase: 0x4_0000_0000, deviceBase: 0xc000_0000, length: 0x1000_0000)
        check(w.deviceAddress(0x4_0000_1000, 0x1000) == 0xc000_1000 && w.deviceAddress(0x4_0fff_f000, 0x1000) == 0xcfff_f000)
        check(w.deviceAddress(0x4_0fff_f000, 0x1001) == nil && w.deviceAddress(0x1000, 4) == nil)
        check(DMAWindow(deviceBase: .max - 3).deviceAddress(0, 8) == nil && DMAWindow(deviceBase: .max).deviceAddress(1, 1) == nil)
        check(dmaAddressLimit(bits: 32) == 1 << 32 && dmaAddressLimit(bits: 64) == .max)

        let mem = Memory()
        let need = DMARequirements(translation: .identity, addressBits: 32, coherent: false)
        check(DirectDMA(backend: mem, requirements: DMARequirements(translation: .iommu)) == nil)
        check(DirectDMA(backend: mem, requirements: DMARequirements(translation: .identity, addressBits: 16)) == nil)
        check(DirectDMA(backend: mem, requirements: need, external: true) == nil)
        check(DirectDMA(backend: mem, requirements: need, policy: .permissive, external: true) != nil)
        var d = DirectDMA(backend: mem, requirements: need, budget: 0x2000)!
        check(d.accepts(0xffff_f000, 0x1000) == 0xffff_f000 && d.accepts(0xffff_f000, 0x1001) == nil && d.accepts(0, 0) == nil)
        let b = d.allocate(bytes: 100, alignment: 8)!
        check(b.length == 128 && mem.alignment == 64 && mem.ceiling == 1 << 32 && d.inUse == 128 && mem.log == ["clean", "inv"])
        mem.log = []; d.syncForDevice(b, .toDevice); d.syncForCPU(b, .toDevice); check(mem.log == ["clean"])
        d.syncForDevice(b, .fromDevice); d.syncForCPU(b, .bidirectional); check(mem.log == ["clean", "clean", "inv", "inv"])
        check(d.allocate(bytes: 0x2000) == nil && d.allocate(bytes: 0) == nil && d.allocate(bytes: 8, alignment: 24) == nil)
        mem.skew = -1; check(d.allocate(bytes: 64) == nil && mem.live == 1)
        mem.skew = 0; mem.next = 0x8000_0040; check(d.allocate(bytes: 64) == nil && mem.live == 1)
        mem.next = 0x1_0000_0000; check(d.allocate(bytes: 64) == nil && mem.live == 1 && d.inUse == 128)
        d.free(b); check(d.inUse == 0 && mem.live == 0)

        mem.log = []; mem.next = 0x4_0000_0000
        var bw = DirectDMA(backend: mem, requirements: DMARequirements(translation: .busWindow, addressBits: 32), window: w)!
        let t = bw.allocate(bytes: 4096)!
        bw.syncForDevice(t, .bidirectional)
        check(t.device == 0xc000_0000 && mem.log.isEmpty && mem.ceiling == 0x4_1000_0000)
        var wide = DirectDMA(backend: mem, requirements: DMARequirements(translation: .busWindow), window: w)!
        check(wide.allocate(bytes: 64) != nil && mem.ceiling == 0x4_1000_0000)
        var high = DirectDMA(backend: mem, requirements: need, window: DMAWindow(deviceBase: 1 << 32))!
        check(high.allocate(bytes: 64) == nil)

        let ap = MMIORange(base: 0x10000, length: 0x8000)
        check(DeviceAddressAllocator(aperture: MMIORange(base: 0x10001, length: 0x1000), storage: storage(4)) == nil)
        check(DeviceAddressAllocator(aperture: ap, granule: 3000, storage: storage(4)) == nil)
        var al = DeviceAddressAllocator(aperture: ap, storage: storage(4))!
        check(al.allocate(100) == AddressSpan(base: 0x10000, length: 0x1000))
        check(al.allocate(0x2000) == AddressSpan(base: 0x12000, length: 0x2000))
        check(al.allocate(0) == nil && al.allocate(0x9000) == nil && al.allocate(0x1000, alignment: 0x3000) == nil)
        check(al.allocate(0x1000, alignment: 0x2000)?.base == 0x16000)
        check(al.free(0x12000) && !al.free(0x12000))
        check(al.allocate(0x2000)?.base == 0x12000 && al.allocate(0x1000) == nil, "guard gaps are kept")
        var flat = DeviceAddressAllocator(aperture: ap, guardGap: 0, storage: storage(2))!
        check(flat.allocate(0x8000)?.length == 0x8000 && flat.allocate(1) == nil)

        let mmu = MMU()
        mem.next = 0x8000_0000; mem.live = 0
        var iso = IsolatedDMA(backend: mem, domain: DMAIsolationDomain(driver: mmu, stream: 3, byteBudget: 0x10000, storage: storage(4))!,
                              addresses: DeviceAddressAllocator(aperture: ap, storage: storage(4))!, coherent: false)
        let i1 = iso.allocate(bytes: 5000, access: .read)!
        check(i1.device == 0x10000 && i1.length == 0x2000 && mmu.maps[0x10000]! == (0x8000_0000, .read) && mem.log == ["clean", "inv"])
        mem.refuse = true; check(iso.allocate(bytes: 4096) == nil); mem.refuse = false
        mmu.failMap = true; check(iso.allocate(bytes: 4096) == nil); mmu.failMap = false
        mem.skew = 4096; check(iso.allocate(bytes: 4096) == nil); mem.skew = 0
        check(mem.live == 1 && iso.addresses.spans.count == 1)
        check(iso.free(i1) == .success && mem.live == 0 && mmu.maps.isEmpty && iso.addresses.spans.count == 0)
        check(iso.free(i1) == .invalidArgument && mem.live == 0)
        let i2 = iso.allocate(bytes: 4096)!
        mmu.failUnmap = true
        check(iso.free(i2) == .fault && mem.live == 1 && iso.addresses.spans.count == 1, "memory stays pinned")

        check(DMAPool(buf, slotBytes: 0) == nil && DMAPool(buf, slotBytes: 512) == nil && DMAPool(dma(4096), slotBytes: 16)!.slots == 64)
        var pool = DMAPool(buf, slotBytes: 128)!
        buf.cpu[0] = 9
        let p0 = pool.take()!, p1 = pool.take()!
        check(p0.cpu[0] == 0 && p1.device == 0x9080 && pool.take() == nil)
        check(!pool.give(buf.slice(8, 8)!) && !pool.give(dma(8)) && !pool.give(DMABuffer(cpu: bytes(8), physical: 0x8fff)))
        check(pool.give(p0) && !pool.give(p0) && pool.take()?.device == 0x9000)
    }

    // MARK: CPU

    static func cpu() {
        func feat(_ r: Int = -1, _ shift: UInt64 = 0, _ v: UInt64 = 0) -> CPUFeatures {
            var x = [UInt64](repeating: 0, count: 7)
            x[5] = 0xff00_0000 // no 4K or 64K granule
            if r >= 0 { x[r] = x[r] & ~(0xf << shift) | v << shift }
            return CPUFeatures(isar0: x[0], isar1: x[1], isar2: x[2], pfr0: x[3], pfr1: x[4], mmfr0: x[5], mmfr1: x[6])
        }
        typealias F = CPUFeatures
        let table: [(Int, UInt64, UInt64, UInt32)] = [
            (0, 20, 2, F.atomics), (0, 16, 1, F.crc32), (0, 44, 1, F.dotProduct), (1, 52, 1, F.int8Matrix),
            (1, 44, 1, F.bfloat16), (2, 0, 2, F.waitWithTimeout), (3, 32, 1, F.sve), (4, 24, 1, F.sme),
            (3, 16, 1, F.float16), (3, 24, 1, F.gicSystemRegisters), (3, 44, 1, F.activityMonitors),
            (5, 28, 0, F.granule4K), (5, 28, 1, F.granule4K), (5, 20, 1, F.granule16K), (5, 20, 2, F.granule16K),
            (5, 24, 0, F.granule64K), (6, 8, 1, F.virtualizationHost),
            (0, 20, 1, 0), (2, 0, 1, 0), (3, 16, 0xf, 0), (3, 24, 0xf, 0),
        ]
        check(feat().bits == 0 && F().bits == 0)
        for (r, s, v, bit) in table { check(feat(r, s, v).bits == bit && feat(r, s, v).has(bit), "feature \(r):\(s)") }
        check((0...7).map { feat(5, 0, $0).physicalAddressBits } == [32, 36, 40, 42, 44, 48, 52, 56])
        check(feat(5, 4, 2).asidBits == 16 && feat().asidBits == 8 && feat(0, 60, 1).security.contains(.randomNumber))

        // 64-byte lines, 4 ways, 256 sets: 64 KiB.
        let l1 = CPUCacheGeometry(ccsidr: 0x7000_0000 | 255 << 13 | 3 << 3 | 2, wide: false)
        check(l1.lineBytes == 64 && l1.ways == 4 && l1.sets == 256 && l1.bytes == 65536)
        let l3 = CPUCacheGeometry(ccsidr: 0x7fff << 32 | 0x7ff << 3 | 3, wide: true)
        check(l3.lineBytes == 128 && l3.ways == 2048 && l3.sets == 32768)

        var t = CPUTopology(storage: storage(80)); check(t.place(demand: 0) == nil && t.peakCapacity == 0)
        t.add(CPUCore(affinity: 0x000, cluster: 0, capacity: 512, performanceDomain: 0, online: true))
        t.add(CPUCore(affinity: 0x001, cluster: 0, capacity: 512, performanceDomain: 0, online: true))
        t.add(CPUCore(affinity: 0x100, cluster: 1, capacity: 1024, performanceDomain: 1, online: true))
        t.add(CPUCore(affinity: 0x101, cluster: 1, capacity: 1024, performanceDomain: 1))
        check(!t.add(CPUCore(affinity: 0x100, cluster: 9)) && t.index(of: 0x101) == 3 && t.index(of: 5) == nil)
        check(t.online.bits == 0b0111 && t.cluster(1).bits == 0b1100 && t.domain(0).bits == 0b0011)
        check(t.kind(0) == .efficiency && t.kind(2) == .performance && t.peakCapacity == 1024)
        check(t.place(demand: 100) == 2 && t.place(demand: 100, .preferEfficiency) == 0 && t.place(demand: 800, .preferEfficiency) == 2)
        check(t.place(demand: 100, .preferEfficiency, previous: 1) == 1 && t.place(demand: 100, allowed: BitSet64(0b1000)) == nil)
        t.setLoad(2, 5000); check(t[2].load == 1024 && t.place(demand: 100, .preferPerformance) == 0)
        t.setOnline(3, true); t.setOnline(9, true); check(t.place(demand: 100, .preferPerformance) == 3)
        for i in 4..<64 { t.add(CPUCore(affinity: UInt64(0x1000 + i), cluster: 2)) }
        check(t.count == 64 && !t.add(CPUCore(affinity: 0x9999, cluster: 2)))

        let states = list([
            CPUIdleState(parameter: 1, entryMicroseconds: 40, exitMicroseconds: 80, residencyMicroseconds: 500),
            CPUIdleState(parameter: 0x4100_0004, entryMicroseconds: 500, exitMicroseconds: 1000, residencyMicroseconds: 5000, stopsLocalTimer: true),
        ])
        check(CPUIdleGovernor.choose(states, expectedMicroseconds: 100, hasBroadcastTimer: true) == nil)
        check(CPUIdleGovernor.choose(states, expectedMicroseconds: 1000, hasBroadcastTimer: true) == 0)
        check(CPUIdleGovernor.choose(states, expectedMicroseconds: 9000, hasBroadcastTimer: true) == 1)
        check(CPUIdleGovernor.choose(states, expectedMicroseconds: 9000, hasBroadcastTimer: false) == 0)
        check(CPUIdleGovernor.choose(states, expectedMicroseconds: 9000, latencyLimit: 200, hasBroadcastTimer: true) == 0)
        check(CPUIdleGovernor.choose(states, expectedMicroseconds: 9000, latencyLimit: 50, hasBroadcastTimer: true) == nil)

        let c = Conduit(); c.result = 0x0001_0001
        var p = PSCICoreControl(conduit: c)
        let v = p.version(); check(v.major == 1 && v.minor == 1 && c.last[0] == 0x8400_0000)
        c.result = 0
        check(p.supports(0xc400_000e) && c.last[0...1] == [0x8400_000a, 0xc400_000e])
        check(p.start(0x100, entry: 0x8000_0000, context: 7) == .success && c.last == [0xc400_0003, 0x100, 0x8000_0000, 7])
        check(p.suspend(states[1], resume: 0x2000, context: 3) == .success && c.last == [0xc400_0001, 0x4100_0004, 0x2000, 3])
        check(p.useOSInitiatedMode() == .success && c.last[0...1] == [0x8400_000f, 1])
        check(p.systemSuspend(resume: 0x3000, context: 4) == .success && c.last[0...2] == [0xc400_000e, 0x3000, 4])
        check(p.isOn(0x100) == true && c.last[0...1] == [0xc400_0004, 0x100])
        c.result = 1; check(p.isOn(0) == false); c.result = -2; check(p.isOn(0) == nil)
        let codes: [(Int32, DriverStatus)] = [(-1, .unsupported), (-2, .invalidArgument), (-3, .denied), (-4, .busy),
                                              (-5, .busy), (-6, .fault), (-9, .invalidArgument)]
        for (r, s) in codes { c.result = r; check(p.start(0, entry: 0, context: 0) == s && !p.supports(1)) }
    }

    static func governor() {
        var t = OperatingPointTable(storage: storage(5))
        check(t.ceiling(1) == nil && t.floor(1) == nil && FrequencyGovernor(table: t) == nil)
        let ghz: UInt64 = 1_000_000_000
        for m in [3, 1, 5, 2, 4] as [UInt64] { check(t.insert(OperatingPoint(hertz: m * ghz, level: UInt32(m)))) }
        check((0..<5).map { t[$0].level } == [1, 2, 3, 4, 5] && !t.insert(OperatingPoint(hertz: 9 * ghz)))
        var u = OperatingPointTable(storage: storage(2))
        check(!u.insert(OperatingPoint(hertz: 0)) && u.insert(OperatingPoint(hertz: 5)) && !u.insert(OperatingPoint(hertz: 5)))
        check(t.ceiling(ghz + 1) == 1 && t.ceiling(2 * ghz) == 1 && t.ceiling(9 * ghz) == 4)
        check(t.floor(2 * ghz - 1) == 0 && t.floor(2 * ghz) == 1 && t.floor(0) == 0 && t.floor(9 * ghz) == 4)

        var g = FrequencyGovernor(table: t)!
        // 40% of 5 GHz plus headroom is 2.5 GHz, so 3 GHz after the hold.
        check(g.current == 4 && g.update(utilization: 410) == 4 && g.update(utilization: 410) == 4 && g.update(utilization: 410) == 4)
        check(g.update(utilization: 410) == 2 && g.update(utilization: 600) == 2)
        check(g.update(utilization: 880) == 3, "steps up at once")
        check(g.update(utilization: 5000) == 4)
        check(g.setLimits(minimum: 3, maximum: 2) == .invalidArgument && g.setLimits(minimum: 0, maximum: 5) == .invalidArgument)
        check(g.setLimits(minimum: 1, maximum: 3) == .success && g.update(utilization: 1024) == 3)
        g.holdSamples = 0; check(g.update(utilization: 0) == 1)
        g.throttle(level: 1, of: 100); check(g.thermalCap == 3)
        g.throttle(level: 2, of: 4); check(g.update(utilization: 1024) == 2)
        g.throttle(level: 9, of: 4); check(g.update(utilization: 1024) == 0, "thermal cap beats minimum")
        g.throttle(level: 0, of: 0); check(g.thermalCap == 0)
        g.throttle(level: 0, of: 4); g.policy = .performance; check(g.update(utilization: 0) == 3)
        g.policy = .powerSave; g.holdSamples = 4; check(g.update(utilization: 1024) == 1)
    }

    // MARK: SCMI

    static func scmi() {
        let f = Firmware()
        check(Channel(memory: MockRegs(0x20), bell: f, doorbell: 5, clock: MockClock()) == nil)
        var ch = channel(f); check(ch.payloadWords == (0x200 - 0x1c) / 4)
        check(ch.version(0x10) == 0x20000 && f.mem[0x18] == 0x0004_4000, "token 1, protocol 0x10")
        check(ch.vendor()?.matches("QCOM") == true && f.mem[0x18] == 0x0008_4003)
        check(ch.supports(0x13) && ch.supports(0x16) && f.requests.last!.args == [4] && !ch.supports(0x17))

        let reply: UnsafeMutableBufferPointer<UInt32> = storage(2)
        f.override[0x20] = (0, [10, 20, 30])
        let (s, n) = ch.transfer(0x80, 0x20, (1, 2, 3), count: 3, reply: reply)
        check(s == .success && n == 2 && Array(reply) == [10, 20] && f.requests.last!.args == [1, 2, 3])
        check(ch.transfer(0x80, 0x20, count: 4, reply: reply).0 == .invalidArgument)
        let codes: [(Int32, DriverStatus)] = [(-1, .unsupported), (-2, .invalidArgument), (-3, .denied), (-4, .unsupported),
                                              (-5, .invalidArgument), (-6, .busy), (-8, .fault), (-10, .fault)]
        for (code, want) in codes { f.override[0x20] = (code, []); check(ch.transfer(0x80, 0x20, reply: reply).0 == want && ch.lastStatus == code) }
        f.override[0x20] = (0, []); check(ch.query(0x80, 0x20) == nil)
        f.override[3] = (0, packed(Array("bad name".utf8))); check(ch.vendor() == nil)
        f.override[6] = (0, [9, 0x1312_1110]); check(!ch.supports(0x10))

        f.tamper = { $0[0x18] ^= 1 << 18 }; check(ch.transfer(0x10, 0, reply: reply).0 == .fault)
        f.tamper = { $0[0x14] = 4 }; check(ch.transfer(0x10, 0, reply: reply).0 == .fault)
        f.tamper = { $0[0x14] = 0x400 }; check(ch.transfer(0x10, 0, reply: reply).0 == .fault)
        f.tamper = { $0[0x04] = 3 }; check(ch.transfer(0x10, 0, reply: reply).0 == .fault)
        f.tamper = nil; check(ch.version(0x10) == 0x20000, "recovers after a channel error")
        f.bell = .notReady; check(ch.transfer(0x10, 0, reply: reply).0 == .notReady && f.mem[0x04] == 1)
        f.bell = .success; f.silent = true; check(ch.transfer(0x10, 0, reply: reply).0 == .timedOut && ch.transfer(0x10, 0, reply: reply).0 == .busy)
    }

    static func scmiPerformance() {
        let f = Firmware()
        f.domains = [Domain(levels: [Level(perf: 120), Level(perf: 50), Level(perf: 100)]),
                     Domain(attributes: 0, sustainedKHz: 800_000, sustainedLevel: 800_000, levels: [Level(perf: 800_000)])]
        var p = performance(f)
        check(p.discover() == .success && p.version == 0x30000 && p.domains.count == 2)
        check(p.levelCount(domain: 0) == 3 && p.levelCount(domain: 1) == 1 && p.levelCount(domain: 2) == 0)
        check((0..<3).map { p.frequency(domain: 0, level: $0) } == [1_000_000_000, 2_000_000_000, 2_400_000_000])
        check(p.frequency(domain: 1, level: 0) == 800_000_000 && p.frequency(domain: 0, level: 3) == nil)
        check(p.points[0] == OperatingPoint(hertz: 1_000_000_000, level: 50, power: 500, latencyMicroseconds: 40))
        check(f.requests.contains { $0.msg == 4 && $0.args == [0, 2] })
        check(p.setLevel(domain: 0, level: 2) == .success && f.requests.last!.args == [0, 120] && p.currentLevel(domain: 0) == 2)
        check(p.setLevel(domain: 0, level: 3) == .invalidArgument && p.setLevel(domain: 1, level: 0) == .denied)
        check(p.setLimits(domain: 0, minimum: 1, maximum: 2) == .success && f.requests.last!.msg == 5 && f.requests.last!.args == [0, 120, 100])
        check(p.setLimits(domain: 0, minimum: 2, maximum: 1) == .invalidArgument)
        f.domains[0].current = 77; check(p.currentLevel(domain: 0) == nil && p.currentLevel(domain: 5) == nil)
        f.version = nil; check(p.discover() == .success && p.version == 0x30000 && p.points.count == 4)

        check(p.fastChannel(domain: 0, message: 7) == nil)
        f.override[0xb] = (0, [5, 0, 0x1000, 1, 4, 0x2000, 2, 0x10, 3, 0xffef, 4])
        let fc = p.fastChannel(domain: 1, message: 7)!
        check(f.requests.last!.args == [1, 7] && fc.address == 0x1_0000_1000 && fc.size == 4 && fc.hasDoorbell)
        check(fc.doorbell == 0x2_0000_2000 && fc.doorbellSet == 0x3_0000_0010 && fc.doorbellMask == 0x4_0000_ffef)
        f.override[0xb] = (0, [0, 0, 0x1000, 0, 8]); check(p.fastChannel(domain: 0, message: 5)?.hasDoorbell == false)
        f.override[0xb] = (0, [0, 0, 0x1000, 0]); check(p.fastChannel(domain: 0, message: 5) == nil)
        f.override[0xb] = (0, [0, 0, 0x1000, 0, 3]); check(p.fastChannel(domain: 0, message: 5) == nil)

        var small = performance(f, points: 2); check(small.discover() == .exhausted)
        let bad: [(UInt8, Int32, [UInt32], DriverStatus)] = [
            (1, -1, [], .unsupported), (3, -3, [], .denied), (3, 0, [0, 0, 0], .fault), (4, -4, [], .unsupported),
            (4, 0, [], .fault), (4, 0, [0], .fault), (4, 0, [2, 50, 1, 1], .fault), (4, 0, [0xfff], .fault)]
        for (m, code, words, want) in bad { f.override = [m: (code, words)]; check(p.discover() == want, "msg \(m)") }

        let g = Firmware(); g.version = 0x40000
        g.domains = [Domain(attributes: 0xc200_0000, levels: [Level(perf: 50, khz: 900_000, index: 7),
                                                             Level(perf: 100, khz: 2_100_000, index: 3),
                                                             Level(perf: 150, khz: 0, index: 11)]),
                     Domain(levels: [Level(perf: 60, khz: 1_100_000, index: 99)])]
        var q = performance(g)
        check(q.discover() == .success && q.version == 0x40000 && q.domains[0].usesIndex && !q.domains[1].usesIndex)
        check((0..<3).map { q.frequency(domain: 0, level: $0) } == [900_000_000, 2_100_000_000, 3_000_000_000])
        check(q.points[1].power == 1000 && q.points[1].latencyMicroseconds == 40)
        check(q.setLevel(domain: 0, level: 1) == .success && g.requests.last!.args == [0, 3] && q.currentLevel(domain: 0) == 1)
        check(q.setLimits(domain: 0, minimum: 0, maximum: 2) == .success && g.requests.last!.args == [0, 11, 7])
        check(q.setLevel(domain: 1, level: 0) == .success && g.requests.last!.args == [1, 60] && q.frequency(domain: 1, level: 0) == 1_100_000_000)
        g.override[4] = (0, [1, 50, 1, 1]); check(q.discover() == .fault, "3.x entry in 4.x")
    }

    // MARK: TPM

    static func tpm() {
        let t = TPM(); var c = TPM2Client(transport: t, scratch: bytes(512))!
        let ok = TPMResult.success(byteCount: 0)
        let pw = hexBytes("00000009 40000009 0000 00 0000")
        check(c.startup() == ok && t.sent.last == hexBytes("8001 0000000c 00000144 0000"))
        t.code = 0x100; check(c.startup(resume: true) == ok && t.sent.last!.suffix(2) == [0, 1])
        t.code = 0x922; let r = c.selfTest(full: true)
        check(r == .rejected(code: 0x922) && r.isTransient && !TPMResult.rejected(code: 0x101).isTransient && !ok.isTransient)
        check(t.sent.last == hexBytes("8001 0000000b 00000143 01"))
        t.code = 0; check(c.shutdown(suspend: true) == ok && t.sent.last == hexBytes("8001 0000000c 00000145 0001"))
        t.down = true; check(c.startup() == .transportFailure && c.identity() == nil); t.down = false

        // Every strict prefix of a valid body must be refused.
        func parses<R>(_ body: [UInt8], upTo need: Int? = nil, _ call: (inout TPM2Client<TPM>) -> R?) -> R? {
            check((0..<(need ?? body.count)).allSatisfy { t.body = Array(body[..<$0]); return call(&c) == nil })
            t.body = body
            return call(&c)
        }
        func value(_ r: TPMResult) -> Int? {
            if case .success(let n) = r { return n }
            expect(r == .malformedResponse); return nil
        }
        let cap = hexBytes("01 00000006 00000001 00000105 49465800")
        check(parses(cap) { $0.property(.manufacturer) } == 0x4946_5800)
        check(t.sent.last == hexBytes("8001 00000016 0000017a 00000006 00000105 00000001"))
        check(c.property(.revision) == nil, "TPM answered with the next property")
        t.properties = [0x105: 0x4946_5800, 0x102: 138, 0x10b: 0x0007_003e, 0x10c: 0x000c_2600, 0x112: 24, 0x11e: 4096, 0x200: 0x201]
        let id = c.identity()!
        check(id.manufacturer == 0x4946_5800 && id.revision == 138 && id.firmware == 0x0007_003e_000c_2600)
        check(id.pcrCount == 24 && id.maximumCommand == 4096 && id.ownerSet && id.lockedOut)
        t.properties = nil
        let banks = hexBytes("00 00000005 00000002 0004 03 000000 000b 03 ffff7f")
        check(parses(banks) { $0.sha256Bank() } == 0x7f_ffff && t.sent.last == hexBytes("8001 00000016 0000017a 00000005 00000000 00000001"))
        t.body = hexBytes("00 00000005 ffffffff"); check(c.sha256Bank() == nil)
        let clk = parses(hexBytes("0000000100000002 0000000300000004 00000005 00000006 01")) { $0.readClock() }!
        check(clk.timeMilliseconds == 0x1_0000_0002 && clk.clockMilliseconds == 0x3_0000_0004 && clk.resetCount == 5 && clk.restartCount == 6 && clk.safe)
        check(t.sent.last == hexBytes("8001 0000000a 00000181"))

        check(parses(be32(0) + hexBytes("0000 01 0000"), upTo: 4) { value($0.resetPCR(16)) } == 0)
        check(t.sent.last == tpmFrame(0x8002, 0x13d, be32(16) + pw) && c.resetPCR(7) == .invalidArgument)

        let out = bytes(32), digest = (0..<32).map { UInt8($0) }
        check(parses(be16(32) + digest + hexBytes("8024 40000007 0000"), upTo: 34) { value($0.hashSHA256(keep("abc"), into: out)) } == 32)
        check(array(out) == digest && t.sent.last == tpmFrame(0x8001, 0x17d, hexBytes("0003 616263 000b 40000007")))
        check(c.hashSHA256(keep([UInt8](repeating: 0, count: 97)), into: out) == .invalidArgument)
        t.body = be16(20) + digest; check(c.hashSHA256(keep("abc"), into: out) == .malformedResponse)

        let idx: UInt32 = 0x01c0_0002
        let pub = parses(hexBytes("0010 01c00002 000b 20040004 0002 aabb 0020 0000"), upTo: 18) { $0.nvPublic(idx) }!
        check(pub.index == idx && pub.nameAlgorithm == 0xb && pub.attributes == 0x2004_0004 && pub.size == 32)
        check(t.sent.last == hexBytes("8001 0000000e 00000169 01c00002") && c.nvPublic(idx + 1) == nil && c.nvPublic(0x8100_0001) == nil)
        check(parses(hexBytes("00000005 0003 0a0b0c 0000 01 0000"), upTo: 9) { value($0.nvRead(idx, offset: 4, into: out)) } == 3)
        check(array(Bytes.frozen(out, 3)) == [10, 11, 12])
        check(t.sent.last == tpmFrame(0x8002, 0x14e, be32(Int(idx)) + be32(Int(idx)) + pw + hexBytes("0020 0004")))
        check(c.nvRead(idx, into: bytes(2)) == .malformedResponse && c.nvRead(idx, into: bytes(400)) == .invalidArgument)
        t.body = hexBytes("00000002 0003 0a0b0c"); check(c.nvRead(idx, into: out) == .malformedResponse, "data past parameter area")

        let policy = TPMCommandPolicy()
        func admits(_ p: TPMCommandPolicy, _ code: Int) -> Bool { p.admits(keep(tpmFrame(0x8001, code))) }
        check([0x17a, 0x17b, 0x17e, 0x181].allSatisfy { admits(policy, $0) })
        check(![0x126, 0x144, 0x13d, 0x137, 0x182, 0x14e].contains { admits(policy, $0) })
        let open = TPMCommandPolicy(allowExtend: true, allowNVRead: true)
        check(admits(open, 0x182) && admits(open, 0x14e) && !admits(open, 0x126))
        let cmd = tpmFrame(0x8001, 0x17a, [1])
        check(!policy.admits(keep(Array(cmd.dropLast()))) && !policy.admits(keep(cmd + [0])) && !policy.admits(Bytes.empty))
        check(!policy.admits(keep(tpmFrame(0x00c1, 0x17a))) && !policy.admits(keep(tpmFrame(0x8002, 0x17a))))
        t.sent = []; t.body = []
        var guarded = TPM2Client(transport: GuardedTPMTransport(t), scratch: bytes(256))!
        check(guarded.shutdown() == .transportFailure && guarded.transport.refused == 1 && t.sent.isEmpty)
        check(guarded.transport.interface == .fifo && guarded.readClock() == nil && t.sent.count == 1)
    }

    static func tpmTransports() {
        typealias CRB = TPMCRBTransport<MockRegs, MockClock>
        var regs = MockRegs(0x30)
        regs[0x18] = 0xf80; regs[0x1c] = 0xfed4_0080; regs[0x20] = 1; regs[0x24] = 0x800; regs[0x28] = 0xfed4_1000
        let (cr, rr) = CRB.buffers(&regs)
        check(cr == MMIORange(base: 0x1_fed4_0080, length: 0xf80) && rr == MMIORange(base: 0xfed4_1000, length: 0x800))
        let cmd = bytes(128), rsp = bytes(128), out = bytes(64)
        check(CRB(control: MockRegs(0x20), clock: MockClock(), command: cmd, reply: rsp) == nil)
        check(CRB(control: regs, clock: MockClock(), command: bytes(8), reply: rsp) == nil)
        var answer = tpmFrame(0x8001, 0, [1, 2, 3, 4]), seen: [UInt8] = [], stuck = false, failAfter = false
        regs.onWrite = { [unowned regs] o, v in
            if o == 0 { regs[0] = 0 }
            if o == 0x0c && !stuck {
                seen = array(Bytes.frozen(cmd, Int(Bytes.r32be(Bytes.frozen(cmd), 2))))
                rsp.copyBytes(from: answer); regs[0x0c] = 0
                if failAfter { regs[4] = 1 }
            }
        }
        var crb = CRB(control: regs, clock: slowClock(), command: cmd, reply: rsp)!
        let req = tpmFrame(0x8001, 0x17b, [0, 4])
        check(crb.interface == .commandResponseBuffer && crb.transact(command: keep(req), response: out) == 14)
        check(seen == req && array(Bytes.frozen(out, 14)) == answer && regs.writes.map { $0.1 } == [1, 1, 2])
        check(crb.transact(command: keep([1, 2]), response: out) == nil && crb.transact(command: keep(req + [UInt8](repeating: 0, count: 128)), response: out) == nil)
        answer = tpmFrame(0x8001, 0, [UInt8](repeating: 0, count: 60)); check(crb.transact(command: keep(req), response: out) == nil)
        answer = hexBytes("8001 00000004 00000000"); check(crb.transact(command: keep(req), response: out) == nil)
        answer = tpmFrame(0x8001, 0)
        stuck = true; regs.writes = []
        check(crb.transact(command: keep(req), response: out) == nil && regs.writes.last! == (0, 2))
        stuck = false; failAfter = true; check(crb.transact(command: keep(req), response: out) == nil)
        regs.writes = []; check(crb.transact(command: keep(req), response: out) == nil && regs.writes.count == 1)

        let f = FIFO(); var fifo = TPMFIFOTransport(regs: f, clock: slowClock())
        f.answer = tpmFrame(0x8001, 0, [UInt8](repeating: 0x5a, count: 30))
        check(fifo.interface == .fifo && fifo.transact(command: keep(req), response: out) == 40)
        check(f.command == req && array(Bytes.frozen(out, 40)) == f.answer && f.released && f.status == 0xc0)
        f.answer = tpmFrame(0x8001, 0); check(fifo.transact(command: keep(req), response: out) == 10)
        f.answer = tpmFrame(0x8001, 0, [UInt8](repeating: 0, count: 60)); check(fifo.transact(command: keep(req), response: out) == nil)
        f.answer = hexBytes("8001 00000002 00000000"); check(fifo.transact(command: keep(req), response: out) == nil)
        f.answer = []; f.released = false; check(fifo.transact(command: keep(req), response: out) == nil && f.released)
        f.answer = tpmFrame(0x8001, 0); f.expectMore = true; check(fifo.transact(command: keep(req), response: out) == nil); f.expectMore = false
        f.burst = 0; check(fifo.transact(command: keep(req), response: out) == nil); f.burst = 0x100
        check(fifo.transact(command: keep(req), response: out) == 10)
        f.grant = false; check(fifo.transact(command: keep(req), response: out) == nil)
        check(fifo.transact(command: keep([0]), response: out) == nil && fifo.transact(command: keep(req), response: bytes(4)) == nil)
    }

    static func eventLog() {
        func header(_ algs: [(Int, Int)], sig: String = "Spec ID Event03") -> [UInt8] {
            var spec = Array(sig.utf8) + [0] + le32(0) + [0, 2, 0, 2] + le32(algs.count)
            for (a, n) in algs { spec += le16(a) + le16(n) }
            spec.append(0)
            return le32(0) + le32(3) + [UInt8](repeating: 0, count: 20) + le32(spec.count) + spec
        }
        func event(_ pcr: Int, _ type: Int, _ d: [UInt8], sha1Only: Bool = false) -> [UInt8] {
            let digests = le16(4) + [UInt8](repeating: 0x11, count: 20) + (sha1Only ? [] : le16(0xb) + d)
            return le32(pcr) + le32(type) + le32(sha1Only ? 1 : 2) + digests + le32(3) + Array("evt".utf8)
        }
        let head = header([(4, 20), (0xb, 32)])
        let d1 = [UInt8](repeating: 1, count: 32), d2 = [UInt8](repeating: 2, count: 32)
        let body = event(0, 8, d1) + event(0, 3, d2) + event(7, 0x8000_0001, d2) + event(0, 0xd, d2)
        let log = TPMEventLog(keep(head + body + [UInt8](repeating: 0, count: 64)))!
        var seen: [(UInt32, UInt32)] = []
        check(log.forEach { e in if e.sha256.count == 32 && string(e.data) == "evt" { seen.append((e.pcr, e.type)) } })
        check(seen.map { $0.0 } == [0, 0, 7, 0] && seen[2].1 == 0x8000_0001)

        var m = Mixer(); let out = bytes(32), zero = [UInt8](repeating: 0, count: 32)
        check(log.replay(pcr: 0, engine: &m, into: out) && array(out) == mix(mix(zero + d1) + d2))
        check(log.replay(pcr: 5, engine: &m, into: out) && array(out) == zero)
        check(!log.replay(pcr: 0, engine: &m, into: bytes(16)))
        var broken = Mixer(fail: true); check(!log.replay(pcr: 0, engine: &broken, into: out))
        let partial = TPMEventLog(keep(head + event(0, 8, d1, sha1Only: true)))!
        check(partial.forEach { check($0.sha256.count == 0) } && !partial.replay(pcr: 0, engine: &m, into: out))

        check((0..<head.count).allSatisfy { TPMEventLog(keep(Array(head[..<$0]))) == nil })
        check(TPMEventLog(Bytes.empty) == nil && TPMEventLog(keep(header([(0xb, 32)], sig: "Spec ID Event02"))) == nil)
        check(TPMEventLog(keep(header([]))) == nil && TPMEventLog(keep(header([(Int, Int)](repeating: (0xb, 32), count: 17)))) == nil)
        var bad = head; putLE(&bad, 28, 0xffff_ffff); check(TPMEventLog(keep(bad)) == nil)
        bad = head; putLE(&bad, 56, 9); check(TPMEventLog(keep(bad)) == nil)
        bad = head; bad[4] = 1; check(TPMEventLog(keep(bad)) == nil)

        let one = event(0, 8, d1)
        func walk(_ e: [UInt8]) -> Bool {
            var n = 0
            let ok = TPMEventLog(keep(head + e))!.forEach { _ in n += 1 }
            expect(ok || n == 0); return ok
        }
        check(walk(one))
        check((12..<one.count).allSatisfy { !walk(Array(one[..<$0])) })
        bad = one; putLE(&bad, 8, 3); check(!walk(bad))
        bad = one; putLE(&bad, 8, 0); check(!walk(bad))
        bad = one; putLE(&bad, 12, 0xc, 2); check(!walk(bad))
        bad = one; putLE(&bad, one.count - 7, 0xffff_ffff); check(!walk(bad))
        check(!TPMEventLog(keep(head + one + bad))!.replay(pcr: 0, engine: &m, into: out))
    }
}
