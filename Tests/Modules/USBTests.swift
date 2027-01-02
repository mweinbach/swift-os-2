import SwiftOSDriverCore

func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
func pattern(_ n: Int, _ seed: Int = 0) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed) } }
func setupBytes(_ s: USBSetup) -> [UInt8] { [s.requestType, s.request] + le16(Int(s.value)) + le16(Int(s.index)) + le16(Int(s.length)) }
func utf16(_ d: [UInt8]) -> String {
    check(d.count >= 2 && Int(d[0]) == d.count && d[1] == 3)
    return String(decoding: stride(from: 2, to: d.count, by: 2).map { d[$0] }, as: UTF8.self)
}

// MARK: - DWC3 model

final class DWC3Model {
    struct EP {
        var maxp = 0, type = 0, fifo = 0, events: UInt32 = 0, interval = 0
        var configured = false, reserved = false, stalled = false
        var trb: UInt64?
        var resource: UInt32 = 0
    }
    let regs: MockRegs
    let mem: MockDMA
    var eps = [EP](repeating: EP(), count: 32)
    var tail = 0
    var log: [(Int, UInt32)] = []
    var stuckReset = false, stuckRun = false, failCommand: UInt32 = 0
    var nextResource: UInt32 = 1
    var resets = 0, controlStalls = 0
    var configs: [UInt32] = []

    init(_ mem: MockDMA, size: UInt64 = 0x10000) {
        self.mem = mem; regs = MockRegs(size)
        let init0: [UInt64: UInt32] = [0: 0x0120_0030, 0xc120: 0x3331_3130, 0xc1a0: 0x3230_302a, 0xc110: 0x0010_1000,
            0xc11c: 0x1808, 0xc12c: 0x0001_4802, 0xc140: 0x4020_400a, 0xc144: 0x8109_2486, 0xc14c: 0x9042_0086,
            0xc158: 0x1895_003f, 0xc15c: 0x0da0_0d86, 0xc200: 0x0010_2540, 0xc2c0: 0x0b0e_1002 | 1 << 17,
            0xc630: 0xa0, 0xc700: 0x0008_0805, 0xc704: 0x00f8_0000, 0xc70c: 1 << 22, 0xc10c: 1 << 26]
        regs.words = init0
        regs[0xc300] = 0x25
        for i in 1..<6 { regs[0xc300 + UInt64(i * 4)] = UInt32(0x25 + (i - 1) * 0x82) << 16 | 0x82 }
        regs.onWrite = { [unowned self] o, v in self.wrote(o, v) }
        regs.onRead = { [unowned self] o in o == 0xc40c ? self.count : nil }
    }
    var count: UInt32 = 0

    func wrote(_ o: UInt64, _ v: UInt32) {
        switch o {
        case 0xc704:
            if v & (1 << 30) != 0 {
                if stuckReset { return }
                resets += 1
                regs[o] = v & ~(1 << 30)
                eps = [EP](repeating: EP(), count: 32); tail = 0; count = 0; configs = []
                regs[0xc720] = 0; regs[0xc70c] |= 1 << 22
                return
            }
            if stuckRun { return }
            regs[0xc70c] = v >> 31 != 0 ? regs[0xc70c] & ~(1 << 22) : regs[0xc70c] | 1 << 22
        case 0xc400: tail = 0
        case 0xc40c:
            check(v & 0xfffc <= count, "event overack"); count -= v & 0xfffc
        case 0xc800..<0xca00 where o & 0xf == 0xc:
            command(Int((o - 0xc800) / 16), o, v)
        default: break
        }
    }

    func command(_ e: Int, _ o: UInt64, _ v: UInt32) {
        let c = v & 0xf, p0 = regs[o - 4], p1 = regs[o - 8], param = (v >> 16) & 0x7f
        log.append((e, c))
        if c == 7 {
            check(v & 0x400 == 0 && eps[e].trb != nil && param == eps[e].resource, "update")
            return
        }
        check(v & 0x400 != 0)
        var done = v & ~0x400
        defer { regs[o] = done }
        if c == failCommand { done |= 1 << 12; return }
        switch c {
        case 9:
            check(e == 0 && (param == 0 || param == 2))
            configs.append(param)
            for i in Int(param)..<32 { eps[i].reserved = false }
        case 1:
            eps[e].type = Int((p0 >> 1) & 3); eps[e].maxp = Int((p0 >> 3) & 0x7ff); eps[e].fifo = Int((p0 >> 17) & 0x1f)
            eps[e].events = p1 & 0xff00; eps[e].interval = Int((p1 >> 16) & 0xff)
            check(Int((p1 >> 25) & 0x1f) == e)
            if p0 >> 30 == 2 { check(eps[e].configured) }
            eps[e].configured = true
        case 2:
            check(p0 == 1 && !eps[e].reserved && !configs.isEmpty)
            if e > 1 { check(configs.last == 2) }
            eps[e].reserved = true
        case 4:
            if e < 2 { check(e == 0); controlStalls += 1; stalled0 = true } else { eps[e].stalled = true }
        case 5: eps[e].stalled = false
        case 6:
            check(eps[e].configured && eps[e].reserved && eps[e].trb == nil, "start \(e) \(eps[e]) \(log.suffix(12))")
            check(regs[0xc720] & (1 << UInt32(e)) != 0)
            let a = UInt64(p0) << 32 | UInt64(p1)
            check(a % 16 == 0 && mem.r32(a + 12) & 1 != 0)
            eps[e].trb = a
            eps[e].resource = e == 0 ? 0 : nextResource
            nextResource = nextResource % 100 + 1
            done = done & ~(0x7f << 16) | eps[e].resource << 16
        case 8:
            check(eps[e].trb != nil && param == eps[e].resource, "end \(e)")
            eps[e].trb = nil
        default: check(false, "command \(c)")
        }
    }
    var stalled0 = false

    func event(_ v: UInt32) {
        check(regs[0xc704] >> 31 != 0)
        let size = Int(regs[0xc408] & 0xffff)
        mem.w32((UInt64(regs[0xc404]) << 32 | UInt64(regs[0xc400])) + UInt64(tail), v)
        tail = (tail + 4) % size; count += 4
    }
    func dev(_ t: UInt32, _ info: UInt32 = 0) { if regs[0xc708] & (1 << t) != 0 { event(1 | t << 8 | info << 16) } }
    func ep(_ e: Int, _ t: UInt32, _ s: UInt32 = 0) { event(UInt32(e) << 1 | t << 6 | s << 12) }

    func plug(speed: UInt32 = 0) {
        dev(1)
        regs[0xc70c] = regs[0xc70c] & ~7 | speed
        dev(2)
    }
    var address: UInt32 { (regs[0xc700] >> 3) & 0x7f }

    func kind(_ e: Int) -> UInt32? { eps[e].trb.map { (mem.r32($0 + 12) >> 4) & 0x3f } }

    /// Moves one transfer through the descriptor chain at `e`.
    func move(_ e: Int, out data: [UInt8] = [], status: UInt32 = 0) -> [UInt8] {
        var a = eps[e].trb!
        var got: [UInt8] = [], off = 0, total = 0
        let isIn = e & 1 == 1
        while true {
            let ctl = mem.r32(a + 12), n = Int(mem.r32(a + 8) & 0xff_ffff), buf = mem.r64(a)
            check(ctl & 1 != 0, "trb owned")
            if (ctl >> 4) & 0x3f == 8 { a = buf; continue }
            var used = n
            if isIn { if n > 0 { got += mem.read(buf, n) } }
            else {
                used = min(n, data.count - off)
                mem.write(buf, Array(data[off..<(off + used)])); off += used
            }
            total += n
            mem.w32(a + 8, UInt32(n - used) | status << 28)
            mem.w32(a + 12, ctl & ~1)
            if ctl & 4 != 0 { a += 16; continue }
            check(ctl & 0x800 != 0)
            if !isIn && e > 1 { check(total % eps[e].maxp == 0 && ctl & 8 != 0, "out length") }
            if !isIn && e == 0 && (ctl >> 4) & 0x3f == 5 { check(total % eps[0].maxp == 0) }
            if ctl & 2 != 0 { eps[e].trb = nil; ep(e, 1, 0xc) } else { eps[e].trb = a + 16; ep(e, 2, 4) }
            return got
        }
    }

    func setup(_ s: USBSetup) {
        check(kind(0) == 2, "setup armed")
        stalled0 = false
        _ = move(0, out: setupBytes(s))
    }

    /// Runs a whole control transfer as the host. Nil when stalled.
    func control(_ s: USBSetup, early: Bool = false, _ poll: () -> Void) -> [UInt8]? { control(s, [], early: early, poll) }
    func control(_ s: USBSetup, _ data: [UInt8], early: Bool = false, _ poll: () -> Void) -> [UInt8]? {
        setup(s)
        let three = s.length > 0
        let statusEP = three && s.toHost ? 0 : 1
        if !three && early { ep(statusEP, 3, 2) }
        poll()
        var got: [UInt8] = []
        if stalled0 { return nil }
        if three {
            let d = s.toHost ? 1 : 0
            check(kind(d) == 5, "data armed for \(s.request)")
            if s.toHost {
                let ctl = mem.r32(eps[d].trb! + 12), n = Int(mem.r32(eps[d].trb! + 8))
                let needZero = n > 0 && n < Int(s.length) && n % eps[1].maxp == 0
                check((ctl & 4 != 0) == needZero, "zlp")
            }
            got = move(d, out: data)
            if early { ep(statusEP, 3, 2) }
            poll()
            if stalled0 { return nil }
        }
        if !early { ep(statusEP, 3, 2); poll() }
        check(kind(statusEP) == (three ? 4 : 3), "status armed")
        _ = move(statusEP)
        poll()
        check(kind(0) == 2)
        return got
    }

    func has(_ e: Int) -> Bool {
        guard var a = eps[e].trb, !eps[e].stalled else { return false }
        if (mem.r32(a + 12) >> 4) & 0x3f == 8 { a = mem.r64(a) }
        return mem.r32(a + 12) & 1 != 0
    }
}

typealias UDC = DWC3DeviceController<MockRegs, MockClock, MockDMA>

func makeUDC(_ o: DWC3Options = DWC3Options()) -> (UDC, DWC3Model) {
    let m = MockDMA(at: 0x1_8000_0000), sim = DWC3Model(m)
    return (UDC(regs: sim.regs, clock: MockClock(), dma: m, options: o), sim)
}

func dwc3BringUp() {
    var (u, sim) = makeUDC(DWC3Options(referenceHertz: 19_200_000))
    sim.regs[0x30] = 5 // Firmware left the host controller running.
    check(u.nextEvent() == .none && u.setAddress(1) == .notReady)
    check(u.connect() == .success && u.connect() == .success && sim.resets == 1)
    check(sim.regs[0x30] == 0)
    check(sim.regs[0xc110] == 0x0010_2001, String(sim.regs[0xc110], radix: 16))
    check(sim.regs[0xc11c] == 0x8100_1808)
    check(sim.regs[0xc12c] == 0x0d01_4802 && sim.regs[0xc630] == 0x8c00_c8a0, String(sim.regs[0xc630], radix: 16))
    check(sim.regs[0xc200] == 0x0010_2400 && sim.regs[0xc2c0] == 0x030c_1002)
    check(sim.regs[0xc700] == 0x00a0_0800, String(sim.regs[0xc700], radix: 16))
    check(sim.regs[0xc704] == 0x80f0_0000 && sim.regs[0xc708] == 0xe57 && sim.regs[0xc10c] == 0)
    check(sim.regs[0xc408] == 0x8000_1000 && sim.eps[0].maxp == 512 && sim.eps[1].events == 0x500)
    check(u.endpointCount == 32 && u.step == .running)
    sim.plug()
    check(u.nextEvent() == .reset && u.nextEvent() == .connected(.high) && u.nextEvent() == .none)
    check(u.speed == .high && sim.eps[0].maxp == 64 && sim.eps[1].maxp == 64)
    sim.dev(6, 5); sim.dev(6, 3); sim.dev(6, 3); sim.dev(4)
    check(u.nextEvent() == .suspend && u.suspended && u.nextEvent() == .resume && u.nextEvent() == .none)
    sim.event(0x3) // Foreign event class.
    sim.ep(20, 2); sim.ep(3, 7)
    check(u.nextEvent() == .none)
    check(rendered { u.describe(&$0) }.contains("resets=1"))
    check(u.shutdown() == .success && sim.mem.live.isEmpty && sim.regs[0xc704] >> 31 == 0)

    (u, sim) = makeUDC(DWC3Options(highSpeedOnly: false))
    check(u.connect() == .success && sim.regs[0xc700] & 7 == 5)
    sim.plug(speed: 4)
    _ = u.nextEvent()
    check(u.nextEvent() == .connected(.superSpeed) && sim.eps[0].maxp == 512)

    (u, sim) = makeUDC()
    sim.regs[0xc120] = 0x1234
    check(u.connect() == .unsupported && u.failedStep == .identify && u.lastError == 0x1234)
    (u, sim) = makeUDC()
    sim.mem.limit = 100
    check(u.connect() == .exhausted && u.failedStep == .memory)
    (u, sim) = makeUDC()
    sim.stuckReset = true
    check(u.connect() == .timedOut && u.failedStep == .softReset)
    (u, sim) = makeUDC()
    sim.failCommand = 1
    check(u.connect() == .fault && u.failedStep == .controlEndpoint && u.lastError & 0xf00f == 0x1001)
    (u, sim) = makeUDC()
    sim.stuckRun = true
    check(u.connect() == .timedOut && u.failedStep == .run)
    (u, sim) = makeUDC()
    sim.regs[0xc140] = 0x4020_4009
    check(u.connect() == .unsupported && u.failedStep == .role)

    // A legacy core.
    (u, sim) = makeUDC()
    sim.regs[0xc120] = 0x5533_310a; sim.regs[0xc10c] = 1 << 29
    check(u.connect() == .success && sim.regs[0xc11c] & (1 << 26) != 0 && sim.regs[0xc19c] == 1 << 14 && sim.regs[0xc10c] == 0)

    // Lost events restart the core a bounded number of times.
    (u, sim) = makeUDC()
    check(u.connect() == .success)
    for _ in 0..<4 { sim.dev(11); check(u.nextEvent() == .disconnected) }
    check(sim.resets == 4 && u.step == .failed && u.stats.recoveries == 4)
    (u, sim) = makeUDC()
    check(u.connect() == .success)
    sim.count = 0x8000
    check(u.nextEvent() == .disconnected && sim.resets == 2)
}

func dwc3Control() {
    var (u, sim) = makeUDC()
    check(u.connect() == .success)
    check(u.controlAcknowledge() == .notReady && u.stall(endpoint: 0) == .notReady)
    sim.plug()
    _ = u.nextEvent(); _ = u.nextEvent()
    var reply = pattern(18)
    func serve() {
        while true {
            switch u.nextEvent() {
            case .none: return
            case .setup(let s):
                switch s.request {
                case 6: check(u.controlReply(keep(reply)) == .success)
                case 5: check(u.setAddress(UInt8(s.value)) == .success && u.controlAcknowledge() == .success)
                case 0x20: check(u.controlAcknowledge() == .invalidArgument && u.controlReceive() == .success)
                default: check(u.stall(endpoint: 0x80) == .success)
                }
            case .completed(0, let n):
                reply = array(u.controlData); check(n == reply.count)
                check(u.controlAcknowledge() == .success)
            default: check(false)
            }
        }
    }
    check(sim.control(USBSetup(0x80, 6, 0x100, 0, 64), serve) == pattern(18))
    check(sim.control(USBSetup(0x80, 6, 0x100, 0, 8), early: true, serve) == pattern(8))
    check(sim.control(USBSetup(0, 5, 9), serve) == [] && sim.address == 9)
    check(sim.control(USBSetup(0, 5, 10), early: true, serve) == [] && sim.address == 10)
    reply = pattern(128)
    check(sim.control(USBSetup(0x80, 6, 0x200, 0, 255), serve) == pattern(128))
    check(sim.control(USBSetup(0x80, 6, 0x200, 0, 128), serve) == pattern(128))
    check(sim.control(USBSetup(0x21, 0x20, 0, 0, 7), pattern(7, 3), early: true, serve) == [] && reply == pattern(7, 3))
    check(sim.control(USBSetup(0x80, 6, 0x200, 0, 0), serve) == [])
    check(sim.control(USBSetup(0xc0, 0x55, 0, 0, 4), serve) == nil && sim.controlStalls == 1)

    // The host asks for the wrong direction.
    sim.setup(USBSetup(0x80, 6, 0x100, 0, 18)); serve()
    sim.ep(0, 3, 1); serve()
    check(sim.controlStalls == 2 && sim.eps[1].trb == nil && sim.kind(0) == 2)

    // A new setup cuts a data stage short.
    sim.setup(USBSetup(0x80, 6, 0x100, 0, 18)); serve()
    _ = sim.move(1, status: 2); sim.ep(0, 3, 2); serve()
    check(sim.controlStalls == 3 && sim.kind(0) == 2)

    // Reset in the middle of a data stage.
    sim.setup(USBSetup(0x80, 6, 0x100, 0, 18)); serve()
    sim.dev(1)
    check(u.nextEvent() == .reset && sim.address == 0 && sim.kind(0) == 2 && sim.eps[1].trb == nil)

    // Oversized replies are refused and the caller can still stall.
    sim.setup(USBSetup(0x80, 6, 0x100, 0, 8000))
    _ = u.nextEvent()
    check(u.controlReply(keep(zeros(5000))) == .exhausted && u.controlReceive() == .invalidArgument)
    check(u.stall(endpoint: 0) == .success)

    // The older queue-based path.
    sim.setup(USBSetup(0x80, 6, 0x100, 0, 4))
    _ = u.nextEvent()
    let b = dma(4); b.cpu.copyBytes(from: [1, 2, 3, 4])
    check(u.queue(endpoint: 0x80, b) == .success && sim.move(1) == [1, 2, 3, 4])
    sim.ep(0, 3, 2); serve(); _ = sim.move(0); serve()
    sim.setup(USBSetup(0, 5, 3)); _ = u.nextEvent()
    check(u.queue(endpoint: 0x80, DMABuffer(cpu: Bytes.emptyMutable, physical: 0)) == .success)
    sim.ep(1, 3, 2); serve(); _ = sim.move(1); serve()

    sim.dev(0)
    check(u.nextEvent() == .disconnected && u.speed == .unknown && sim.address == 0)
    check(sim.regs[0xc704] & 0x1e0 == 5 << 5)
}

func dwc3Endpoints() {
    var (u, sim) = makeUDC()
    check(u.connect() == .success)
    let out = USBEndpointDescriptor(address: 0x01, attributes: 2, maxPacket: 512)
    let inp = USBEndpointDescriptor(address: 0x81, attributes: 2, maxPacket: 512)
    let irq = USBEndpointDescriptor(address: 0x82, attributes: 3, maxPacket: 16, interval: 9)
    check(u.enable(out) == .notReady)
    sim.plug(); _ = u.nextEvent(); _ = u.nextEvent()
    sim.setup(USBSetup(0, 9, 1))
    check(u.nextEvent() == .setup(USBSetup(0, 9, 1)) && sim.configs == [0, 2])
    check(u.enable(out) == .success && u.enable(inp) == .success && u.enable(irq) == .success)
    check(u.enable(out) == .busy)
    check(u.enable(USBEndpointDescriptor(address: 0x83, attributes: 1, maxPacket: 64)) == .unsupported)
    check(u.enable(USBEndpointDescriptor(address: 0x86, attributes: 2, maxPacket: 512)) == .exhausted)
    check(u.enable(USBEndpointDescriptor(address: 0x90, attributes: 2, maxPacket: 512)) == .invalidArgument)
    check(sim.eps[3].fifo == 1 && sim.eps[5].fifo == 2 && sim.eps[5].type == 3 && sim.eps[5].interval == 8 && sim.eps[2].fifo == 0)
    check(u.controlAcknowledge() == .success)
    sim.ep(1, 3, 2); _ = u.nextEvent(); _ = sim.move(1); _ = u.nextEvent()
    check(u.step == .enumerated)

    let b = sim.mem.allocate(bytes: 2048, alignment: 64)!
    // Enough rounds to wrap the descriptor ring.
    for i in 0..<20 {
        b.cpu.copyBytes(from: pattern(700, i))
        check(u.queue(endpoint: 0x81, b.slice(0, 700)!) == .success && u.queue(endpoint: 0x81, b) == .busy)
        check(u.nextEvent() == .none)
        check(sim.move(3) == pattern(700, i))
        check(u.nextEvent() == .completed(endpoint: 0x81, bytes: 700))
        let n = i % 2 == 0 ? 1000 : 1024
        check(u.queue(endpoint: 0x01, b.slice(0, n)!) == .success)
        _ = sim.move(2, out: pattern(i * 40, i))
        check(u.nextEvent() == .completed(endpoint: 0x01, bytes: i * 40) && array(b.cpu).prefix(i * 40) == pattern(i * 40, i)[...])
    }
    check(sim.log.filter { $0 == (3, 6) }.count == 1 && sim.log.filter { $0 == (3, 7) }.count == 19)
    check(u.queue(endpoint: 0x81, DMABuffer(cpu: Bytes.emptyMutable, physical: 0)) == .success)
    check(sim.move(3) == [] && u.nextEvent() == .completed(endpoint: 0x81, bytes: 0))
    check(u.queue(endpoint: 0x01, b.slice(0, 100)!) == .success)
    _ = sim.move(2, out: pattern(300))
    check(u.nextEvent() == .completed(endpoint: 0x01, bytes: 100))

    // Halt and clear. A queued transfer survives.
    check(u.queue(endpoint: 0x01, b.slice(0, 512)!) == .success)
    check(u.stall(endpoint: 0x01) == .success && sim.eps[2].stalled)
    sim.ep(2, 2, 4) // Stale.
    check(u.nextEvent() == .none)
    sim.setup(USBSetup(2, 1, 0, 1)); _ = u.nextEvent()
    check(u.clearStall(endpoint: 0x01) == .success && !sim.eps[2].stalled && sim.has(2))
    check(u.controlAcknowledge() == .success)
    sim.ep(1, 3, 2); _ = u.nextEvent(); _ = sim.move(1); _ = u.nextEvent()
    _ = sim.move(2, out: [9, 8])
    check(u.nextEvent() == .completed(endpoint: 0x01, bytes: 2))

    // Ending a transfer waits while a data stage is under way.
    sim.setup(USBSetup(0x80, 6, 0x100, 0, 8)); _ = u.nextEvent()
    check(u.queue(endpoint: 0x81, b) == .success)
    check(u.disable(endpoint: 0x81) == .success && sim.eps[3].trb != nil)
    check(u.enable(inp) == .success && u.queue(endpoint: 0x81, b.slice(0, 5)!) == .success)
    check(u.stall(endpoint: 0) == .success)
    check(sim.move(3).count == 5 && u.nextEvent() == .completed(endpoint: 0x81, bytes: 5))

    check(u.queue(endpoint: 0x01, b) == .success && u.stall(endpoint: 0x82) == .success)
    sim.dev(1)
    check(u.nextEvent() == .reset && sim.eps[2].trb == nil && sim.eps[3].trb == nil && !sim.eps[5].stalled)
    check(sim.regs[0xc720] == 3 && u.queue(endpoint: 0x01, b) == .notReady)
    sim.dev(2); _ = u.nextEvent()
    check(u.enable(out) == .success && sim.configs == [0, 2, 2])
    sim.failCommand = 6
    check(u.queue(endpoint: 0x01, b) == .fault)
    sim.failCommand = 0
    check(u.queue(endpoint: 0x01, b) == .success)

    // Undersized FIFOs are laid out again.
    (u, sim) = makeUDC()
    for i in 1..<6 { sim.regs[0xc300 + UInt64(i * 4)] = 0x8000 }
    check(u.connect() == .success)
    sim.plug(); _ = u.nextEvent(); _ = u.nextEvent()
    check(u.enable(inp) == .success && u.enable(irq) == .success)
    check(sim.regs[0xc304] == 0x0025_8083 && sim.regs[0xc308] == 0x00a8_8083)
}

// MARK: - Serial gadget

final class Link {
    let sim: DWC3Model
    var g: USBSerialGadget<UDC, MockDMA>
    init(tx: Int = 65536, rx: Int = 16384, speed: UInt32 = 0) {
        let (u, s) = makeUDC(DWC3Options(highSpeedOnly: speed < 4))
        sim = s
        g = USBSerialGadget(controller: u, dma: s.mem, unit: 7, transmitBytes: tx, receiveBytes: rx)!
        check(g.start() == .success)
        s.plug(speed: speed)
        g.poll()
    }
    func ctl(_ t: UInt8, _ r: UInt8, _ v: UInt16 = 0, _ i: UInt16 = 0, _ n: UInt16 = 0, _ d: [UInt8] = []) -> [UInt8]? {
        sim.control(USBSetup(t, r, v, i, n), d, early: r & 1 == 1) { g.poll() }
    }
    func enumerate() {
        check(ctl(0x80, 6, 0x100, 0, 8)?.count == 8)
        check(ctl(0, 5, 12) == [] && sim.address == 12)
        let head = ctl(0x80, 6, 0x200, 0, 9)!
        check(ctl(0x80, 6, 0x200, 0, UInt16(getLE(head, 2, 2)))?.count == getLE(head, 2, 2))
        check(ctl(0, 9, 1) == [] && g.isConfigured)
    }
    func open() {
        check(ctl(0x21, 0x20, 0, 0, 7, le32(9600) + [0, 0, 8]) == [])
        check(ctl(0x21, 0x22, 3) == [])
    }
    /// Everything the device offers on its bulk IN endpoint.
    func drain() -> (data: [UInt8], sizes: [Int]) {
        var d: [UInt8] = [], s: [Int] = []
        g.poll()
        while sim.has(3) { let c = sim.move(3); d += c; s.append(c.count); g.poll() }
        return (d, s)
    }
    func send(_ d: [UInt8]) -> Bool {
        g.poll()
        guard sim.has(2) else { return false }
        _ = sim.move(2, out: d); g.poll(); return true
    }
    func read(_ n: Int = 100000) -> [UInt8] {
        let b = bytes(n); let k = g.read(into: b); return Array(array(b).prefix(k))
    }
}

func serialGadget() {
    let l = Link()
    check(l.g.write("boot log\n") == 9 && l.g.configure(baud: 115200) == .success && l.g.configure(baud: 0) == .invalidArgument)
    let d = l.ctl(0x80, 6, 0x100, 0, 18)!
    check(d == hexBytes("12010002ef0201400912175a000301020301"))
    check(l.ctl(0x80, 6, 0x300, 0, 255) == [4, 3, 9, 4])
    check(utf16(l.ctl(0x80, 6, 0x301, 0x409, 255)!) == "SwiftOS")
    check(utf16(l.ctl(0x80, 6, 0x302, 0x409, 255)!) == "SwiftOS Link")
    check(utf16(l.ctl(0x80, 6, 0x303, 0x409, 255)!) == "SWLINK7")
    check(l.ctl(0x80, 6, 0x600, 0, 10) == hexBytes("0a060002ef0201400100"))
    let other = l.ctl(0x80, 6, 0x700, 0, 255)!
    check(other[1] == 7 && getLE(other, 65, 2) == 64)
    check(l.ctl(0x80, 6, 0xf00, 0, 5) == nil && l.ctl(0x21, 0x22, 3) == nil)
    let c = l.ctl(0x80, 6, 0x200, 0, 255)!
    check(c == hexBytes("09024b000201008032 080b000202020100 090400000102020100 0524001001 0524010001 04240206 0524060001"
        + "07058203100009 09040100020a000000 07050102000200 07058102000200"))
    l.enumerate()
    check(l.ctl(0x80, 8, 0, 0, 1) == [1])
    check(l.sim.move(5) == hexBytes("a1200000000002000300"))
    check(l.drain().data.isEmpty && !l.g.isOpen)
    l.open()
    check(l.g.isOpen && l.g.baud == 9600 && l.g.opens == 1)
    check(l.ctl(0xa1, 0x21, 0, 0, 7) == le32(9600) + [0, 0, 8])
    check(l.ctl(0x21, 0x20, 0, 0, 6, zeros(6)) == nil && l.ctl(0x21, 0x22, 3, 1) == nil && l.ctl(0x21, 0x7f) == nil)
    check(l.ctl(0x21, 0x23, 100) == [] && l.g.breaks == 1)
    check(l.drain().data == Array("boot log\n".utf8))

    check(l.g.write(keep(pattern(1024))) == 1024)
    var r = l.drain()
    check(r.data == pattern(1024) && r.sizes == [1024, 0])
    check(l.g.write(keep(pattern(10000))) == 10000)
    r = l.drain()
    check(r.data == pattern(10000) && r.sizes == [4096, 4096, 1808])
    check(l.g.write(65) && l.g.write(10) && l.sim.has(3) && l.drain().data == [65, 10])

    check(l.g.read() == nil && l.send(pattern(300)) && l.g.available == 300)
    check(l.g.read() == 0 && l.read() == Array(pattern(300).dropFirst()))

    check(l.ctl(2, 3, 0, 0x81) == [] && l.sim.eps[3].stalled && l.ctl(0x82, 0, 0, 0x81, 2) == [1, 0])
    check(l.ctl(2, 1, 0, 0x81) == [] && !l.sim.eps[3].stalled && l.ctl(0x82, 0, 0, 0x81, 2) == [0, 0])
    check(l.ctl(1, 11, 0, 1) == [] && l.ctl(0x81, 10, 0, 1, 1) == [0])
    check(l.ctl(0, 9, 1) == [] && l.g.isConfigured && !l.g.isOpen)
    check(l.send([1]) && l.g.isOpen && l.g.opens == 2)
    check(rendered { l.g.describe(&$0) }.contains("opens=2"))

    // Output in flight survives a bus reset.
    l.g.write("keep")
    check(l.sim.has(3))
    l.sim.plug(); l.g.poll()
    check(!l.g.isConfigured && l.g.pendingOutput == 4)
    l.enumerate(); l.open()
    check(l.drain().data == Array("keep".utf8))
    check(l.ctl(0x21, 0x22, 0) == [] && !l.g.isOpen)
    check(l.ctl(0, 9, 0) == [] && !l.g.isConfigured && l.sim.regs[0xc720] == 3)
    l.sim.dev(0); l.g.poll()
    check(l.g.step == .waiting)
    var clk = MockClock()
    l.g.write("x")
    check(!l.g.drain(microseconds: 1000, clock: &clk))
    check(l.g.stop() == .success && l.g.step == .stopped)

    // Flow control.
    let s = Link(tx: 2048, rx: 1024)
    check(s.g.write(keep(pattern(3000))) == 3000 && s.g.dropped == 952)
    s.enumerate(); s.open()
    check(s.g.write(keep(pattern(3000, 2))) == 2048 && !s.g.write(1))
    check(s.drain().data == Array(pattern(3000).suffix(2048)) + pattern(2048, 2))
    check(s.send(pattern(512)) && s.send(pattern(512, 1)) && !s.send([0]))
    check(s.read(512) == pattern(512) && s.send([7]))
    check(s.read() == pattern(512, 1) + [7])
    s.g.overwrite = true
    check(s.g.write(keep(pattern(1500))) == 1500 && s.g.write(keep(pattern(1000, 5))) == 1000)
    check(s.drain().data == pattern(1500) + pattern(1000, 5))

    let f = Link(speed: 1)
    f.enumerate(); f.open()
    check(f.sim.eps[3].maxp == 64 && f.sim.eps[2].maxp == 64)
    check(getLE(f.ctl(0x80, 6, 0x700, 0, 255)!, 65, 2) == 512)
    f.g.write(keep(pattern(64)))
    check(f.drain().sizes == [64, 0])

    let ss = Link(speed: 4)
    check(ss.ctl(0x80, 6, 0x100, 0, 18)![7] == 9)
    check(ss.ctl(0x80, 6, 0xf00, 0, 255)?.count == 22 && ss.ctl(0, 48, 0, 0, 6, zeros(6)) == [])
    check(ss.ctl(0x80, 6, 0x200, 0, 255)?.count == 93)
    ss.enumerate(); ss.open()
    check(ss.sim.eps[3].maxp == 1024)

    let (u, sim) = makeUDC()
    sim.mem.limit = 0
    check(USBSerialGadget(controller: u, dma: sim.mem) == nil)
    sim.mem.limit = .max; sim.regs[0xc120] = 0
    var g = USBSerialGadget(controller: u, dma: sim.mem)!
    check(g.start() == .unsupported && g.failedStep == .connect && g.write("still kept") == 10)
}

func gadgetRules() {
    let dev = keep(hexBytes("12010002ef0201400912175a000301020301"))
    let cfg = keep(hexBytes("09021900010100c032 090400000108065000 07058102000200"))
    var g = USBGadget(device: dev, configuration: cfg, product: "p")!
    let o = bytes(256)
    check(g.handle(USBSetup(0x00, 6, 0x100, 0, 18), into: o) == .stall)
    check(g.handle(USBSetup(0x80, 5, 3), into: o) == .stall)
    check(g.handle(USBSetup(0x81, 6, 0x100, 0, 18), into: o) == .stall)
    check(g.handle(USBSetup(0x80, 6, 0x201, 0, 9), into: o) == .stall)
    check(g.handle(USBSetup(0x01, 9, 1), into: o) == .stall)
    check(g.handle(USBSetup(0x80, 0, 0, 0, 2), into: o) == .data(2) && o[0] == 1)
    check(g.handle(USBSetup(0x82, 0, 0, 0x85, 2), into: o) == .stall)
    check(g.handle(USBSetup(0x02, 3, 0, 0x81), into: o) == .acknowledge && g.isHalted(0x81))
    check(g.handle(USBSetup(0x01, 11, 0, 4), into: o) == .stall)
    check(g.handle(USBSetup(0x00, 3, 1), into: o) == .stall)
    check(USBEndpointDescriptor(address: 0x83, attributes: 2, maxPacket: 512).slot == 7)
}

// MARK: - Qualcomm glue

final class SPMIModel: SPMIController {
    var r: [UInt16: UInt8] = [:]
    var log: [(UInt16, UInt8)] = []
    var dead = false, broken = false
    func read(slave: UInt8, register: UInt16, into b: UnsafeMutableRawBufferPointer) -> DriverStatus {
        check(slave == 0xb && b.count == 1)
        if broken { return .fault }
        b[0] = register == 0xfd08 ? (!dead && r[0xfd46] == 0x80 ? 0x80 : 0) : r[register] ?? 0
        return .success
    }
    func write(slave: UInt8, register: UInt16, from b: UnsafeRawBufferPointer) -> DriverStatus {
        check(slave == 0xb && b.count == 1)
        if broken { return .fault }
        r[register] = b[0]; log.append((register, b[0])); return .success
    }
}

func qualcomm() {
    let clk = MockClock(), spmi = SPMIModel(), rr = MockResources(), pr = MockResources(), gr = MockResources()
    let preg = MockRegs(0x29c)
    preg[0x54] = 0x84; preg[0x16c] = 0xff
    var rep = USBRepeater(bus: spmi, slave: 0xb, resources: rr, clock: clk)
    check(rep.powerOn() == .success && rr.log == ["supply vdd18 on", "supply vdd3 on"])
    check(spmi.log.map { $0.0 } == [0xfd46, 0xfd51, 0xfd54, 0xfd55, 0xfd57] && spmi.log.map { $0.1 } == [0x80, 4, 3, 7, 0])
    check(rep.setMode(1, flipped: false) == .success && spmi.r[0xfde8] == 0x40 && spmi.r[0xfded] == 0x40)
    check(rep.setMode(0, flipped: false) == .invalidArgument)
    check(rep.powerOff() == .success && spmi.r[0xfd46] == 0 && rr.has("supply vdd3 off"))
    spmi.dead = true
    check(rep.powerOn() == .timedOut && rep.failedStep == .ready && rep.lastError == 0x800 && spmi.r[0xfd46] == 0)
    spmi.dead = false; spmi.broken = true
    check(rep.powerOn() == .fault && rep.failedStep == .enable && rep.lastError == 0x4680)
    spmi.broken = false

    let phy = USBEUSB2PHY(regs: preg, resources: pr, clock: clk, repeater: USBRepeater(bus: spmi, slave: 0xb, resources: rr, clock: clk))
    let m = MockDMA(), sim = DWC3Model(m, size: 0xfc100)
    sim.regs[0xf8808] = 4
    var dev = USBQualcommDevice(regs: sim.regs, resources: gr, clock: clk, phy: phy, dma: m)
    check(dev.connect() == .success)
    check(Array(gr.log.prefix(5)) == ["domain  on", "reset  1", "reset  0", "rate mock_utmi 19200000", "rate core 200000000"])
    check(gr.has("clock cfg_noc on") && gr.has("clock noc_aggr_south on"))
    check(pr.log == ["supply vdd on", "supply vdda12 on", "clock ref on", "reset  1", "reset  0"])
    check(preg[0x54] == 0xe3 && preg[0x17c] == 7 && preg[0x16c] == 0xf3 && preg[0x64] == 4 && preg[0x50] == 0 && preg[0x94] == 0)
    check(preg.writes.first! == (0x94, 2) && preg.writes.count == 18 && dev.glue.phy.mismatches == 0)
    let q = sim.regs.writes.filter { $0.0 >= 0xf8800 }
    check(q.map { $0.0 - 0xf8800 } == [8, 8, 8, 0x58, 0x30, 0x10])
    check(q.map { $0.1 } == [0x104, 0x10d, 0xd, 0x30, 1 << 24, 0x1010_0000])
    check(sim.regs.writes.firstIndex { $0.0 == 0xf8810 }! < sim.regs.writes.firstIndex { $0.0 == 0xc704 && $0.1 >> 31 == 1 }!)
    check(sim.regs[0xc700] & 7 == 0 && spmi.r[0xfde8] == 0)
    sim.plug()
    check(dev.nextEvent() == .reset && dev.nextEvent() == .connected(.high) && dev.speed == .high)
    check(rendered { dev.describe(&$0) }.contains("usb-glue"))
    check(dev.shutdown() == .success && sim.regs[0xf8810] == 0 && gr.has("clock core off") && pr.has("clock ref off"))

    check(dev.glue.setRole(.host) == .success && (sim.regs[0xc110] >> 12) & 3 == 1 && spmi.r[0xfde8] == 0x40)
    check(sim.regs[0xf8810] == 0)
    check(dev.glue.setRole(.device) == .success && (sim.regs[0xc110] >> 12) & 3 == 2 && sim.regs[0xf8810] != 0)

    let res = MockResources(), s2 = DWC3Model(m, size: 0xfc100)
    var glue = USBQualcommGlue(regs: s2.regs, resources: res, clock: clk, phy: USBAbsentPHY(), utmiOnly: false)
    res.failing = ["core"]
    check(glue.setRole(.device) == .fault && glue.failedStep == .clocks && res.has("domain  off"))
    res.failing = []
    check(glue.setRole(.device) == .success && s2.regs[0xf8808] == 0)
    var small = USBQualcommGlue(regs: MockRegs(), resources: res, clock: clk, phy: USBAbsentPHY())
    check(small.powerOn() == .invalidArgument)
    var inherited = USBQualcommGlue(regs: s2.regs, resources: InheritedResources(), clock: clk, phy: USBAbsentPHY())
    check(inherited.setRole(.host) == .success)

    pr.failing = ["ref"]
    var p2 = USBEUSB2PHY(regs: preg, resources: pr, clock: clk, repeater: USBAbsentPHY())
    check(p2.powerOn() == .fault && p2.failedStep == .clock && pr.log.last == "supply vdd off")
}

func superSpeedPHY() {
    let clk = MockClock(), res = MockResources(), regs = MockRegs(0x8000)
    regs[0x108] = 1; regs[0x110] = 1; regs[0x0c] = 3; regs[0x04] = 1; regs[0x1600] = 1
    var locks = true
    regs.onRead = { o in o == 0x1614 ? (locks && regs[0x1644] == 3 && regs[0x1600] == 0 ? 0 : 0x40) : nil }
    var phy = USB3QMPPHY(regs: regs, resources: res, clock: clk, flipped: true)
    check(phy.powerOn() == .success && phy.isOn && phy.step == .on)
    check(res.log == ["domain  on", "supply vdda-phy on", "supply vdda-pll on", "supply refgen on", "reset phy 1",
                      "reset common 1", "reset phy 0", "reset common 0", "clock aux on", "clock ref on",
                      "clock com_aux on", "clock usb3_pipe on"])
    check(regs[0x00] == 1 && regs[0x10] == 3 && regs[0x1c] == 0x33 && regs[0x08] == 1 && regs[0x0c] == 0 && regs[0x04] == 0)
    check(regs[0x108] == 0 && regs[0x110] == 0 && regs[0x1640] == 1 && regs[0x1644] == 3)
    let a = regs.writes.filter { $0.0 >= 0x4000 && $0.0 < 0x5000 }, b = regs.writes.filter { $0.0 >= 0x5000 }
    check(a.count > 50 && a.map { $0.0 + 0x1000 } == b.map { $0.0 } && a.map { $0.1 } == b.map { $0.1 })
    check(regs.writes.contains { $0.0 >= 0x1000 && $0.0 < 0x1400 } && regs.writes.contains { $0.0 >= 0x1900 && $0.0 < 0x2000 })
    check(phy.setMode(1, flipped: false) == .success && regs[0x10] == 2 && phy.isOn)
    check(phy.setMode(0, flipped: false) == .invalidArgument)
    check(phy.powerOff() == .success && regs[0x1600] == 1 && regs[0x1644] == 0 && regs[0x1640] == 0 && res.log.last == "domain  off")

    res.failing = ["com_aux"]
    check(phy.powerOn() == .fault && phy.failedStep == .clock && phy.lastError == 6 && res.log.last == "domain  off")
    res.failing = []
    locks = false
    check(phy.powerOn() == .timedOut && phy.failedStep == .ready && phy.lastError == 0x40 && !phy.isOn)

    let sim = DWC3Model(MockDMA(), size: 0xfc100)
    var glue = USBQualcommGlue(regs: sim.regs, resources: MockResources(), clock: clk,
                               phy: USBPHYPair(high: USBAbsentPHY(), superSpeed: phy, flipped: true), utmiOnly: false)
    check(glue.setRole(.host) == .success && glue.highSpeedOnly && sim.regs[0xf8808] & 9 == 9)
    check(glue.phy.superSpeedStatus == .timedOut && glue.powerOff() == .success)
    locks = true
    check(glue.setRole(.host) == .success && !glue.highSpeedOnly && sim.regs[0xf8808] & 9 == 0 && regs[0x10] == 3)
    check(rendered { glue.describe(&$0) }.contains("superspeed"))
    check(glue.powerOff() == .success && !glue.phy.hasSuperSpeed && regs[0x1644] == 0)
}

// MARK: - xHCI model

enum Wire { case data([UInt8]), wait, stall, error }

class Peripheral {
    var speedID: UInt32 = 3
    var device: [UInt8] = [18, 1, 0, 2, 0, 0, 0, 64, 0x27, 0x06, 1, 0, 0, 1, 1, 2, 3, 1]
    var config: [UInt8] = []
    var name = "Test Device"
    var configured = 0
    var requests: [USBSetup] = []
    var cleared: [UInt8] = []
    var mute = false

    func describe(_ body: [UInt8], interfaces: UInt8 = 1) {
        config = [9, 2] + le16(body.count + 9) + [interfaces, 1, 0, 0x80, 50] + body
    }
    func control(_ s: USBSetup, _ d: [UInt8]) -> [UInt8]? {
        requests.append(s)
        switch (s.requestType, s.request) {
        case (0x80, 6):
            switch s.value {
            case 0x100: return device
            case 0x200: return config
            case 0x302: return [UInt8(2 + name.utf8.count * 2), 3] + name.utf8.flatMap { [$0, 0] }
            default: return nil
            }
        case (0, 9): configured = Int(s.value); return []
        case (2, 1): cleared.append(UInt8(s.index)); unhalt(UInt8(s.index)); return []
        default: return other(s, d)
        }
    }
    func other(_ s: USBSetup, _ d: [UInt8]) -> [UInt8]? { nil }
    func unhalt(_ e: UInt8) {}
    func input(_ e: UInt8, _ n: Int) -> Wire { .wait }
    func output(_ e: UInt8, _ d: [UInt8]) -> Wire { .data(d) }
}

final class KeyboardModel: Peripheral {
    var reports: [Wire] = []
    var boot = false, lights: UInt8 = 0
    override init() {
        super.init()
        speedID = 1; device[7] = 16; name = "Keys"
        describe([9, 4, 0, 0, 1, 3, 1, 1, 0, 9, 0x21, 0x11, 1, 0, 1, 0x22, 63, 0, 7, 5, 0x81, 3, 8, 0, 10])
    }
    override func other(_ s: USBSetup, _ d: [UInt8]) -> [UInt8]? {
        if s.request == 0x0b { boot = s.value == 0; return [] }
        if s.request == 9 { lights = d[0]; return [] }
        return nil // SET_IDLE may stall.
    }
    override func input(_ e: UInt8, _ n: Int) -> Wire { reports.isEmpty ? .wait : reports.removeFirst() }
    func press(_ mods: UInt8, _ keys: UInt8...) { reports.append(.data([mods, 0] + keys + zeros(6 - keys.count))) }
}

final class DiskModel: Peripheral {
    var image: [UInt8]
    var block = 512
    var blocks: UInt64
    var queue: [Wire] = []
    var pending: (cdb: [UInt8], tag: [UInt8], n: Int)?
    var sense: [UInt8] = [0, 0, 0]
    var attention = 1, notReady = 0
    var ops: [UInt8] = []
    var protected = false, absent = false, badTag = false, stallStatus = false, hang = false, stallData = true
    var kind: UInt8 = 0
    var resets = 0, writes = 0, flushes = 0

    init(_ image: [UInt8]) {
        self.image = image; blocks = UInt64(image.count / 512)
        super.init()
        name = "Stick"
        describe([9, 4, 0, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 0x02, 2, 0, 2, 0])
    }
    override func other(_ s: USBSetup, _ d: [UInt8]) -> [UInt8]? {
        if s.requestType == 0x21 && s.request == 0xff { resets += 1; queue = []; pending = nil; hang = false; return [] }
        return nil
    }
    func status(_ tag: [UInt8], _ code: UInt8, _ left: Int = 0) {
        if stallStatus { queue.append(.stall); stallStatus = false }
        queue.append(.data(Array("USBS".utf8) + (badTag ? zeros(4) : tag) + le32(left) + [code]))
    }
    func range(_ c: [UInt8]) -> (Int, Int) {
        c[0] >= 0x80 ? (getBE(c, 2, 8), getBE(c, 10)) : (getBE(c, 2), getBE(c, 7, 2))
    }
    func offset(_ lba: Int) -> Int { (blocks > 0xffff_ffff ? lba - Int(blocks) + image.count / block : lba) * block }

    override func output(_ e: UInt8, _ d: [UInt8]) -> Wire {
        check(e == 2)
        if let p = pending {
            pending = nil
            check(d.count == p.n)
            let (lba, _) = range(p.cdb)
            image.replaceSubrange(offset(lba)..<(offset(lba) + d.count), with: d)
            writes += 1; status(p.tag, 0)
            return .data(d)
        }
        check(d.count == 31 && Array(d[0..<4]) == Array("USBC".utf8) && d[13] == 0)
        let n = getLE(d, 8), tag = Array(d[4..<8]), c = Array(d[15..<(15 + Int(d[14]))])
        ops.append(c[0])
        if hang { return .data(d) }
        func ok(_ r: [UInt8]) {
            check(n == 0 || d[12] == 0x80)
            let r = Array(r.prefix(n))
            if n > 0 { queue.append(.data(r)) }
            status(tag, 0, n - r.count)
        }
        func bad(_ k: UInt8, _ a: UInt8, _ q: UInt8 = 0) {
            sense = [k, a, q]
            if n > 0 { queue.append(stallData ? .stall : .data([])) }
            status(tag, 1, n)
        }
        if attention > 0 && c[0] != 0x12 && c[0] != 3 { attention -= 1; bad(6, 0x29); return .data(d) }
        switch c[0] {
        case 0x12: ok([kind, 0x80, 5, 2, 31, 0, 0, 0] + Array("QEMU    QEMU HARDDISK   2.5+".utf8))
        case 0x00:
            if absent { bad(2, 0x3a) } else if notReady > 0 { notReady -= 1; bad(2, 4, 1) } else { ok([]) }
        case 0x03: ok([0x70, 0, sense[0]] + zeros(9) + [sense[1], sense[2]] + zeros(4))
        case 0x25: ok(be(min(blocks - 1, 0xffff_ffff), 4) + be32(block))
        case 0x9e: check(c[1] == 0x10 && c.count == 16); ok(be(blocks - 1, 8) + be32(block) + zeros(20))
        case 0x1a: ok([3, 0, protected ? 0x80 : 0, 0])
        case 0x28, 0x88:
            let (lba, k) = range(c); check(k * block == n && c.count == (c[0] == 0x28 ? 10 : 16))
            ok(Array(image[offset(lba)..<(offset(lba) + n)]))
        case 0x2a, 0x8a:
            check(d[12] == 0); pending = (c, tag, n)
        case 0x35: flushes += 1; bad(5, 0x20)
        default: bad(5, 0x20)
        }
        return .data(d)
    }
    override func input(_ e: UInt8, _ n: Int) -> Wire { queue.isEmpty ? .wait : queue.removeFirst() }
}

final class XHCIModel {
    struct EP { var deq: UInt64 = 0, cycle: UInt32 = 1, state = 0, type = 0, maxp = 0, interval = 0, waiting = false }
    struct Slot { var ctx: UInt64 = 0, port = -1, eps = [EP](repeating: EP(), count: 32) }
    let regs = MockRegs(0x4000)
    let mem: MockDMA
    let op: UInt64 = 0x40, rt: UInt64 = 0x1000, db: UInt64 = 0x2000
    let cs: UInt64
    let pads: Int
    var ports = [UInt32](repeating: 0, count: 4)
    var attached: [Int: Peripheral] = [:]
    var slots: [Int: Slot] = [:]
    var cmd: UInt64 = 0, cmdCycle: UInt32 = 1
    var evBase: UInt64 = 0, evCount = 0, evNext = 0, evCycle: UInt32 = 1
    var commands: [Int] = []
    var refuse: [Int: UInt32] = [:]
    var deaf = false, stuckHalt = false, stuckReset = false, stuckPort = false, keepLegacy = false
    var doubleShort = false
    var portResets = 0, warmResets = 0, links = 0, chained = 0

    init(_ mem: MockDMA, wide: Bool = false, pads: Int = 0, addr64: Bool = true) {
        self.mem = mem; cs = wide ? 64 : 32; self.pads = pads
        regs[0] = 0x0100_0040
        regs[4] = 4 << 24 | 16 << 8 | 64
        regs[8] = UInt32(pads & 0x1f) << 27 | UInt32(pads >> 5) << 21 | 0xf
        regs[0x10] = (0x20 / 4) << 16 | (wide ? 4 : 0) | (addr64 ? 1 : 0)
        regs[0x14] = UInt32(db); regs[0x18] = UInt32(rt)
        regs[0x20] = 0x0200_0402; regs[0x24] = 0x2042_5355; regs[0x28] = 0x201
        regs[0x30] = 0x0300_0002; regs[0x34] = 0x2042_5355; regs[0x38] = 0x203
        regs[op + 4] = 1; regs[op + 8] = 1
        for i in 0..<4 { ports[i] = 0x2a0 }
        regs.onRead = { [unowned self] o in self.read(o) }
        regs.onWrite = { [unowned self] o, v in self.wrote(o, v) }
    }
    func r64(_ o: UInt64) -> UInt64 { UInt64(regs[o]) | UInt64(regs[o + 4]) << 32 }

    func plug(_ p: Int, _ d: Peripheral) {
        attached[p] = d
        ports[p] = p >= 2 ? 0x203 | d.speedID << 10 : 0x2e1
        ports[p] |= 1 << 17
        if regs[op] & 1 != 0 { event(UInt64(p + 1) << 24, 1, 0, 34 << 10) }
    }
    func unplug(_ p: Int) {
        attached[p] = nil; ports[p] = 0x2a0 | 1 << 17
        event(UInt64(p + 1) << 24, 1, 0, 34 << 10)
    }
    func read(_ o: UInt64) -> UInt32? {
        if o >= op + 0x400 && o < op + 0x440 && o & 0xf == 0 { return ports[Int(o - op - 0x400) / 16] }
        return nil
    }
    func wrote(_ o: UInt64, _ v: UInt32) {
        switch o {
        case op:
            if v & 2 != 0 {
                check(regs[op + 4] & 1 != 0, "reset while running")
                if stuckReset { return }
                regs[op] = 0; slots = [:]; regs[op + 0x38] = 0
            } else if v & 1 != 0 { run() } else if !stuckHalt { regs[op + 4] |= 1 }
        case op + 4: regs[o] = regs[op] & 1 != 0 ? 0 : 1
        case 0x3000: if !keepLegacy && v & (1 << 24) != 0 { regs[o] = v & ~(1 << 16) }
        case (op + 0x400)..<(op + 0x440):
            let p = Int(o - op - 0x400) / 16
            check(v & 2 == 0, "write disabled the port")
            ports[p] &= ~(v & 0x00fe_0000)
            if v & 0x200 != 0 { ports[p] |= 0x200 }
            if v & (0x10 | 1 << 31) != 0 {
                if v >> 31 != 0 { warmResets += 1 } else { portResets += 1 }
                if stuckPort { ports[p] |= 0x10; return }
                if let d = attached[p] { ports[p] = 0x203 | d.speedID << 10 | 1 << 21 }
            }
        case db..<(db + 0x100):
            check(regs[op] & 1 != 0)
            if o == db { if !deaf { runCommands() } } else { runPipe(Int(o - db) / 4, Int(v & 0xff)) }
        default: break
        }
    }
    func run() {
        check(regs[op + 0x38] & 0xff > 0 && r64(op + 0x30) & 63 == 0)
        let table = r64(op + 0x30)
        if pads > 0 {
            let arr = mem.r64(table)
            for i in 0..<pads { let a = mem.r64(arr + UInt64(i * 8)); check(a & 0xfff == 0); _ = mem.at(a, 4096) }
        }
        cmd = r64(op + 0x18) & ~0x3f; cmdCycle = regs[op + 0x18] & 1
        check(regs[rt + 0x28] == 1)
        let erst = r64(rt + 0x30)
        evBase = mem.r64(erst); evCount = Int(mem.r32(erst + 8)); evNext = 0; evCycle = 1
        check(evCount >= 16 && r64(rt + 0x38) & ~0xf == evBase)
        regs[op + 4] = 0
    }
    func event(_ p: UInt64, _ code: UInt32, _ left: Int, _ ctl: UInt32) {
        let e = evBase + UInt64(evNext * 16)
        mem.w64(e, p); mem.w32(e + 8, code << 24 | UInt32(left)); mem.w32(e + 12, ctl | evCycle)
        evNext += 1
        if evNext == evCount { evNext = 0; evCycle ^= 1 }
    }
    /// The next owned TRB, following links.
    func fetch(_ a: inout UInt64, _ c: inout UInt32) -> (UInt64, UInt64, Int, UInt32)? {
        while true {
            let ctl = mem.r32(a + 12)
            guard ctl & 1 == c else { return nil }
            if (ctl >> 10) & 0x3f == 6 { a = mem.r64(a); if ctl & 2 != 0 { c ^= 1 }; links += 1; continue }
            return (a, mem.r64(a), Int(mem.r32(a + 8) & 0x1ffff), ctl)
        }
    }
    func endpoint(_ ctx: UInt64, _ dci: Int) -> EP {
        let e = ctx + UInt64(dci) * cs, w = mem.r32(e + 4)
        check((w >> 1) & 3 == 3)
        return EP(deq: mem.r64(e + 8) & ~0xf, cycle: mem.r32(e + 8) & 1, state: 1, type: Int((w >> 3) & 7),
                  maxp: Int(w >> 16), interval: Int((mem.r32(e) >> 16) & 0xff))
    }
    func runCommands() {
        while let (a, p, _, ctl) = fetch(&cmd, &cmdCycle) {
            cmd += 16
            let type = Int((ctl >> 10) & 0x3f), dci = Int((ctl >> 16) & 0x1f)
            var id = Int(ctl >> 24), code: UInt32 = 1
            commands.append(type)
            if let r = refuse[type] { event(a, r, 0, 33 << 10 | UInt32(id) << 24); continue }
            let table = r64(op + 0x30)
            switch type {
            case 23: break
            case 9:
                id = (1...Int(regs[op + 0x38] & 0xff)).first { slots[$0] == nil }!
                slots[id] = Slot()
            case 10: slots[id] = nil
            case 11:
                check(mem.r32(p) == 0 && mem.r32(p + 4) == 3)
                let ctx = mem.r64(table + UInt64(id * 8))
                check(ctx & 63 == 0)
                mem.write(ctx, mem.read(p + cs, Int(cs * 2)))
                let port = Int((mem.r32(ctx + 4) >> 16) & 0xff) - 1
                check(mem.r32(ctx) >> 27 == 1 && (mem.r32(ctx) >> 20) & 0xf == attached[port]!.speedID)
                slots[id]!.ctx = ctx; slots[id]!.port = port
                slots[id]!.eps[1] = endpoint(ctx, 1)
                check(slots[id]!.eps[1].type == 4)
            case 13:
                check(mem.r32(p + 4) == 2)
                slots[id]!.eps[1].maxp = Int(mem.r32(p + cs * 2 + 4) >> 16)
            case 12:
                let add = mem.r32(p + 4), ctx = slots[id]!.ctx
                check(add & 3 == 1)
                mem.write(ctx, mem.read(p + cs, 12))
                for k in 2..<32 where add & (1 << UInt32(k)) != 0 {
                    check(Int(mem.r32(ctx) >> 27) >= k)
                    mem.write(ctx + UInt64(k) * cs, mem.read(p + UInt64(k + 1) * cs, Int(cs)))
                    slots[id]!.eps[k] = endpoint(ctx, k)
                }
            case 14: if slots[id]!.eps[dci].state == 2 { slots[id]!.eps[dci].state = 3 } else { code = 19 }
            case 15:
                if slots[id]!.eps[dci].state == 1 {
                    let e = slots[id]!.eps[dci]
                    if e.waiting { event(e.deq, 26, 0, 32 << 10 | UInt32(dci) << 16 | UInt32(id) << 24) }
                    slots[id]!.eps[dci].state = 3; slots[id]!.eps[dci].waiting = false
                } else { code = 19 }
            case 16:
                if slots[id]!.eps[dci].state == 3 { slots[id]!.eps[dci].deq = p & ~0xf; slots[id]!.eps[dci].cycle = UInt32(p & 1) }
                else { code = 19 }
            default: check(false, "command \(type)")
            }
            event(a, code, 0, 33 << 10 | UInt32(id) << 24)
        }
    }

    func pump() { for (id, s) in slots { for k in 2..<32 where s.eps[k].waiting { runPipe(id, k) } } }

    func runPipe(_ id: Int, _ dci: Int) {
        guard var e = slots[id]?.eps[dci], e.state == 1 || e.state == 3 else { check(false, "doorbell on halted endpoint"); return }
        e.state = 1; e.waiting = false
        defer { slots[id]!.eps[dci] = e }
        let ctl = 32 << 10 | UInt32(dci) << 16 | UInt32(id) << 24
        let dev = attached[slots[id]!.port]
        let addr = UInt8(dci / 2) | (dci & 1 != 0 ? 0x80 : 0)
        while true {
            let (start, sc) = (e.deq, e.cycle)
            guard let first = fetch(&e.deq, &e.cycle) else { return }
            guard let dev else { event(first.0, 4, first.2, ctl); e.state = 2; return }
            if dci == 1 {
                check((first.3 >> 10) & 0x3f == 2 && first.3 & 0x40 != 0 && first.2 == 8)
                let s = withBytes(le64(first.1)) { USBSetup($0)! }
                check(first.3 >> 16 == (s.length == 0 ? 0 : s.toHost ? 3 : 2))
                if dev.mute { e.deq = start; e.cycle = sc; e.waiting = true; return }
                e.deq += 16
                var t = fetch(&e.deq, &e.cycle)!
                var out: [UInt8] = []
                var data: (UInt64, UInt64, Int, UInt32)?
                if s.length > 0 {
                    check((t.3 >> 10) & 0x3f == 3 && t.2 == Int(s.length) && (t.3 & 0x10000 != 0) == s.toHost)
                    data = t
                    if !s.toHost { out = mem.read(t.1, t.2) }
                    e.deq += 16; t = fetch(&e.deq, &e.cycle)!
                }
                check((t.3 >> 10) & 0x3f == 4 && t.3 & 0x20 != 0 && (t.3 & 0x10000 != 0) == !(s.length > 0 && s.toHost))
                guard let r = dev.control(s, out) else { event(first.0, 6, 0, ctl); e.state = 2; return }
                if let d = data, s.toHost {
                    let got = Array(r.prefix(d.2))
                    mem.write(d.1, got)
                    if got.count < d.2 && d.3 & 4 != 0 { event(d.0, 13, d.2 - got.count, ctl) }
                }
                event(t.0, 1, 0, ctl); e.deq += 16
                continue
            }
            var td = [first]
            while td.last!.3 & 0x10 != 0 { e.deq += 16; td.append(fetch(&e.deq, &e.cycle)!); chained += 1 }
            e.deq += 16
            check(td.last!.3 & 0x20 != 0)
            for t in td {
                check((t.3 >> 10) & 0x3f == 1)
                check(t.2 == 0 || t.1 >> 16 == (t.1 + UInt64(t.2) - 1) >> 16, "TRB crosses 64 KiB")
            }
            let total = td.reduce(0) { $0 + $1.2 }
            let isIn = dci & 1 != 0
            let r = isIn ? dev.input(addr, total) : dev.output(addr, td.flatMap { $0.2 > 0 ? mem.read($0.1, $0.2) : [] })
            switch r {
            case .wait: e.deq = start; e.cycle = sc; e.waiting = true; return
            case .stall: event(first.0, 6, first.2, ctl); e.state = 2; return
            case .error: event(first.0, 4, first.2, ctl); e.state = 2; return
            case .data(let d):
                check(d.count <= total)
                var o = 0
                for (i, t) in td.enumerated() {
                    let n = min(t.2, d.count - o)
                    if isIn && n > 0 { mem.write(t.1, Array(d[o..<(o + n)])) }
                    o += n
                    if n < t.2 {
                        event(t.0, 13, t.2 - n, ctl)
                        if doubleShort && i < td.count - 1 { event(td.last!.0, 13, td.last!.2, ctl) }
                        break
                    }
                    if i == td.count - 1 { event(t.0, 1, 0, ctl) }
                }
            }
        }
    }
}

typealias HC = XHCIController<MockRegs, MockClock, MockDMA>

func makeHC(wide: Bool = false, pads: Int = 0, at base: UInt64 = 0x8000_0000) -> (HC, XHCIModel) {
    let m = MockDMA(at: base), sim = XHCIModel(m, wide: wide, pads: pads), clk = MockClock()
    var h = HC(regs: sim.regs, clock: clk, dma: m)
    h.timeoutMicroseconds = 20_000
    return (h, sim)
}
func ctl<H: USBHostController>(_ h: inout H, _ slot: UInt8, _ s: USBSetup) -> [UInt8]? {
    let b = bytes(Int(s.length))
    return h.control(slot: slot, s, b).map { Array(array(b).prefix($0)) }
}
func buf(_ m: MockDMA, _ d: [UInt8]) -> DMABuffer { let b = m.allocate(bytes: d.count, alignment: 4096)!; b.cpu.copyBytes(from: d); return b }

func xhciBringUp() {
    var (h, sim) = makeHC(pads: 40, at: 0x4_0000_0000)
    // Firmware owns and runs the controller.
    sim.regs[0x10] = (0x3000 / 4) << 16 | 1
    sim.regs[0x3000] = 1 << 16 | 2 << 8 | 1; sim.regs[0x3004] = 0xe000_e011
    sim.regs[0x3008] = 0x0300_0002; sim.regs[0x3010] = 1 << 28 | 0x203; sim.regs[0x3018] = 10 << 16 | 3 << 4 | 7
    sim.regs[sim.op] = 5; sim.regs[sim.op + 4] = 0
    sim.ports[0] = 0
    check(h.resetPort(0) == .notReady && h.attach(port: 0) == nil)
    check(h.start() == .success && h.start() == .success && h.step == .running)
    check(h.tookOver && sim.regs[0x3000] & (1 << 24) != 0 && sim.regs[0x3000] & (1 << 16) == 0)
    check(sim.regs[0x3004] == 0xe000_0000)
    check(h.scratchpads == 40 && sim.mem.live.count == 2 && h.portCount == 4 && h.contextBytes == 32)
    check(sim.ports[0] & 0x200 != 0 && sim.regs[sim.op] == 1 && sim.commands == [23])
    let d = DiskModel(zeros(4096)); d.speedID = 7
    sim.plug(2, d)
    check(h.changedPort() == 2 && h.changedPort() == nil && h.isConnected(2) && !h.isConnected(0))
    check(h.resetPort(2) == .success && sim.portResets == 0 && h.portSpeed(2) == .superSpeedPlus)
    let s = h.attach(port: 2)!
    check(sim.slots[Int(s)]!.eps[1].maxp == 512 && h.deviceSpeed(slot: s) == .superSpeedPlus)
    check(h.attach(port: 2) == nil)
    sim.unplug(2)
    check(h.changedPort() == 2 && h.portSpeed(2) == .unknown)
    h.detach(slot: s)
    check(sim.slots.isEmpty && h.deviceSpeed(slot: s) == .unknown)
    sim.plug(3, d); sim.ports[3] = 0x200 | 6 << 5
    check(h.resetPort(3) == .success && sim.warmResets == 1)
    check(h.resetPort(0) == .notReady && h.resetPort(9) == .invalidArgument)
    sim.plug(1, DiskModel(zeros(512))); sim.stuckPort = true; h.clock.step = 10_000
    check(h.resetPort(1) == .timedOut)
    check(rendered { h.describe(&$0) }.contains("pads=40"))
    check(h.stop() == .success && sim.mem.live.isEmpty && h.step == .stopped)

    var (a, sa) = makeHC()
    sa.regs[0] = 0xffff_ffff
    check(a.start() == .unsupported && a.failedStep == .probe && a.lastError == 0xffff_ffff)
    sa.regs[0] = 0x0100_0040; sa.stuckReset = true; a.clock.step = 50_000
    check(a.start() == .timedOut && a.failedStep == .reset)
    sa.stuckReset = false; sa.mem.limit = 1000
    check(a.start() == .exhausted && a.failedStep == .memory)
    sa.mem.limit = .max; sa.refuse[23] = 5
    check(a.start() == .fault && a.failedStep == .run && a.lastError == 5 && sa.mem.live.isEmpty)
    sa.refuse = [:]
    sa.regs[0x10] = (0x3000 / 4) << 16; sa.regs[0x3000] = 1 << 16 | 1; sa.keepLegacy = true
    check(a.start() == .success && sa.regs[0x3000] & (1 << 16) == 0)
    sa.stuckHalt = true
    check(a.stop() == .timedOut && sa.mem.live.count == 1)

    let m = MockDMA(at: 0x1_0000_0000), narrow = XHCIModel(m, addr64: false)
    var n = HC(regs: narrow.regs, clock: MockClock(), dma: m)
    check(n.start() == .unsupported && m.live.isEmpty)
    var (p, sp) = makeHC(pads: 4)
    sp.mem.limit = HC.memoryBytes
    check(p.start() == .exhausted && p.failedStep == .scratchpad && sp.mem.live.isEmpty)
}

final class Loopback: Peripheral {
    var inbox: [Wire] = [], got: [[UInt8]] = []
    override init() { super.init(); describe([9, 4, 0, 0, 2, 0xff, 0, 0, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 2, 2, 0, 2, 0]) }
    override func input(_ e: UInt8, _ n: Int) -> Wire { inbox.isEmpty ? .wait : inbox.removeFirst() }
    override func output(_ e: UInt8, _ d: [UInt8]) -> Wire { got.append(d); return .data(d) }
}

func xhciTransfers(wide: Bool) {
    var (h, sim) = makeHC(wide: wide)
    check(h.start() == .success && h.contextBytes == (wide ? 64 : 32))
    let dev = Loopback()
    sim.plug(0, dev)
    check(h.attach(port: 0) == nil && h.resetPort(0) == .success && h.portSpeed(0) == .high)
    sim.refuse[11] = 4
    check(h.attach(port: 0) == nil && h.failedStep == .address && h.lastError == 4 && sim.slots.isEmpty)
    sim.refuse = [:]
    let s = h.attach(port: 0)!
    check(ctl(&h, s, USBSetup(0x80, 6, 0x100, 0, 18)) == dev.device)
    check(ctl(&h, s, USBSetup(0x80, 6, 0x200, 0, 255)) == dev.config)
    check(ctl(&h, s, USBSetup(0x80, 6, 0x600, 0, 10)) == nil && h.lastError == 6)
    check(h.request(slot: s, USBSetup(0, 9, 1)) && dev.configured == 1)
    check(h.control(slot: s, USBSetup(0x80, 6, 0x100, 0, 18), bytes(4)) == nil)
    dev.mute = true
    check(ctl(&h, s, USBSetup(0x80, 6, 0x100, 0, 18)) == nil)
    dev.mute = false
    for _ in 0..<100 { check(ctl(&h, s, USBSetup(0x80, 6, 0x100, 0, 18)) == dev.device) }
    check(sim.links > 0)

    let ein = USBEndpointDescriptor(address: 0x81, attributes: 2, maxPacket: 512)
    let eout = USBEndpointDescriptor(address: 2, attributes: 2, maxPacket: 512)
    check(h.configure(slot: s, USBEndpointDescriptor(address: 3, attributes: 1, maxPacket: 64)) == .unsupported)
    check(h.configure(slot: s, USBEndpointDescriptor(address: 0, attributes: 2, maxPacket: 64)) == .invalidArgument)
    sim.refuse[12] = 8
    check(h.configure(slot: s, eout) == .exhausted)
    sim.refuse = [:]
    check(h.configure(slot: s, eout) == .success && h.configure(slot: s, ein) == .success && h.configure(slot: s, ein) == .busy)
    check(sim.slots[Int(s)]!.eps[4].type == 2 && sim.slots[Int(s)]!.eps[3].type == 6)
    check(sim.mem.r32(sim.slots[Int(s)]!.ctx) >> 27 == 4)
    check(h.configure(slot: s, USBEndpointDescriptor(address: 0x83, attributes: 3, maxPacket: 8, interval: 4)) == .success)
    check(sim.slots[Int(s)]!.eps[7].type == 7 && sim.slots[Int(s)]!.eps[7].interval == 3)

    var clk = MockClock()
    let big = pattern(200_000, 3), b = buf(sim.mem, big)
    for _ in 0..<30 { check(h.exchange(slot: s, endpoint: 2, b, microseconds: 1000, clock: &clk) == big.count) }
    check(dev.got.last == big && sim.chained > 0)
    let r = sim.mem.allocate(bytes: 200_000, alignment: 4096)!
    for n in [0, 10, 65536, 70000, 200_000] {
        dev.inbox = [.data(pattern(n, 9))]
        check(h.exchange(slot: s, endpoint: 0x81, r, microseconds: 1000, clock: &clk) == n)
        check(Array(array(r.cpu).prefix(n)) == pattern(n, 9))
    }
    sim.doubleShort = true
    dev.inbox = [.data(pattern(5)), .data(pattern(7))]
    check(h.exchange(slot: s, endpoint: 0x81, r, microseconds: 1000, clock: &clk) == 5)
    check(h.exchange(slot: s, endpoint: 0x81, r, microseconds: 1000, clock: &clk) == 7)

    dev.inbox = [.stall, .error, .data([1])]
    check(h.exchange(slot: s, endpoint: 0x81, r, microseconds: 1000, clock: &clk) == USBTransferError.stall)
    check(h.clearHalt(slot: s, endpoint: 0x81) == .success && dev.cleared == [0x81])
    check(h.exchange(slot: s, endpoint: 0x81, r, microseconds: 1000, clock: &clk) == -104)
    check(h.exchange(slot: s, endpoint: 0x81, r, microseconds: 1000, clock: &clk) == 1)
    check(h.exchange(slot: s, endpoint: 0x81, r, microseconds: 1000, clock: &clk) == USBTransferError.timedOut)
    check(h.exchange(slot: s, endpoint: 0x89, r, microseconds: 1000, clock: &clk) == USBTransferError.gone)

    let c = h.transfer(slot: s, endpoint: 0x81, r)!
    check(h.completion(c) == nil && h.transfer(slot: s, endpoint: 0x81, r) == nil)
    check(h.cancel(c) == .success && h.cancel(c) == .invalidArgument && h.completion(c) == USBTransferError.gone)
    let c2 = h.transfer(slot: s, endpoint: 0x81, r)!
    dev.inbox = [.data([4, 5])]; sim.pump()
    check(h.completion(c2) == 2)
    let c3 = h.transfer(slot: s, endpoint: 0x81, r)!
    h.detach(slot: s)
    check(h.completion(c3) == USBTransferError.gone)

    let s2 = h.attach(port: 0)!
    sim.deaf = true
    check(h.configure(slot: s2, ein) == .timedOut && h.lastError == 0xdead_000c)
    check(ctl(&h, s2, USBSetup(0, 9, 1)) == nil)
    check(h.stop() == .success)
}

func keys<K: InputSource>(_ k: inout K) -> [InputSignal] {
    var out: [InputSignal] = []
    while let s = k.next() { out.append(s) }
    return out
}
func key(_ u: UInt32, _ d: Bool) -> InputSignal { .key(usage: 0x70000 | u, down: d) }

func hostKeyboard() {
    var (h, sim) = makeHC()
    check(h.start() == .success)
    let kb = KeyboardModel()
    sim.plug(1, kb)
    var shared = arena()
    let host = USBSharedHost(shared.place(h)!)
    var en = USBEnumerator(scratch: bytes(1024))!
    var list = FixedList(storage(4) as UnsafeMutableBufferPointer<USBHostDevice>)
    var hh = host
    check(en.scan(&hh, into: &list) == 1)
    let d = list[0]
    check(d.port == 1 && d.speed == .full && d.descriptor.vendor == 0x627 && d.product.matches("Keys") && kb.configured == 1)
    check(sim.commands.contains(13) && sim.slots[Int(d.slot)]!.eps[1].maxp == 16)
    check(d.interfaceCount == 1 && d.interface(0)!.kind == .input && d.interface(1) == nil)
    check(rendered { d.describe(&$0) }.contains("name=Keys"))
    check(USBMassStorage(host: host, clock: MockClock(), dma: sim.mem, device: d) == nil)

    var k = USBKeyboard(host: host, dma: sim.mem, device: d)!
    check(kb.boot && k.kind == .keyboard && sim.slots[Int(d.slot)]!.eps[3].interval == 6)
    check(k.next() == nil)
    kb.press(0x02, 4, 5); sim.pump()
    check(keys(&k) == [key(0xe1, true), key(4, true), key(5, true), .sync])
    kb.press(0x02, 5, 4); kb.press(0x02, 1, 1, 1, 1, 1, 1); sim.pump()
    check(keys(&k).isEmpty)
    kb.press(0x80, 5, 6, 6); sim.pump()
    check(keys(&k) == [key(4, false), key(0xe1, false), key(0xe7, true), key(6, true), .sync])
    kb.reports = [.stall, .data([0])]; kb.press(0); sim.pump()
    check(keys(&k) == [key(6, false), key(5, false), key(0xe7, false), .sync] && kb.cleared == [0x81])
    check(k.setLights(2) == .success && kb.lights == 2)
    kb.press(0, 0x28); sim.pump()
    check(keys(&k) == [key(0x28, true), .sync])
    hh.detach(slot: d.slot)
    check(keys(&k) == [key(0x28, false), .sync] && k.gone)
    k.close(); k.close()
    check(sim.mem.live.count == 1)

    // Malformed descriptors.
    let bad = Loopback()
    sim.plug(0, bad)
    let good = bad.config
    for (o, v) in [(9, 0), (9, 200), (18, 3), (5, 0), (2, 4), (1, 7)] {
        bad.config = good; bad.config[o] = UInt8(v)
        check(en.enumerate(&hh, port: 0) == nil && en.status == .fault && en.step != .done)
    }
    bad.config = good; bad.device[1] = 9
    check(en.enumerate(&hh, port: 0) == nil && en.step == .device && sim.slots.isEmpty)
    bad.device[1] = 1
    bad.describe((0..<60).flatMap { _ in [UInt8(9), 4, 0, 0, 1, 0xff, 0, 0, 0, 7, 5, 0x81, 2, 0, 2, 0] } + [2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24, 2, 0x24])
    let big = en.enumerate(&hh, port: 0)!
    check(big.interfaceCount == 6 && en.step == .done)
    check(USBEnumerator(scratch: bytes(10)) == nil)
}

func readAll<D: StorageDriver>(_ d: inout D, _ lba: UInt64, _ n: Int) -> [UInt8]? {
    let b = bytes(n)
    return d.read(lba, into: b) == .success ? array(b) : nil
}

func hostStorage() {
    var (h, sim) = makeHC(wide: true)
    check(h.start() == .success)
    let img = pattern(512 * 600, 1)
    let disk = DiskModel(img)
    disk.notReady = 2
    sim.plug(0, disk)
    var ar = arena()
    let host = USBSharedHost(ar.place(h)!)
    var hh = host, en = USBEnumerator(scratch: bytes(1024))!
    let d = en.enumerate(&hh, port: 0)!
    let clk = MockClock(); clk.step = 20_000

    var ro = USBMassStorage(host: host, clock: clk, dma: sim.mem, device: d)!
    check(readAll(&ro, 0, 512) == nil)
    check(ro.start() == .success && ro.step == .running)
    check(ro.geometry.blocks == 600 && ro.geometry.blockBytes == 512 && ro.geometry.readOnly && ro.geometry.removable)
    check(ro.model.matches("QEMU____QEMU_HARDDISK") && !disk.ops.contains(0x1a))
    check(readAll(&ro, 3, 512 * 300) == Array(img[1536..<(1536 + 512 * 300)]))
    check(ro.read(599, into: bytes(1024)) == .invalidArgument && ro.read(0, into: bytes(100)) == .invalidArgument)
    check(ro.write(0, from: keep(zeros(512))) == .denied && ro.flush() == .success && disk.writes == 0)
    disk.attention = 1
    check(readAll(&ro, 1, 512) == Array(img[512..<1024]) && disk.cleared.contains(0x81))
    disk.attention = 1; disk.stallData = false
    check(readAll(&ro, 2, 512) == Array(img[1024..<1536]))
    disk.stallStatus = true
    check(readAll(&ro, 2, 512) != nil)
    disk.hang = true; ro.timeoutMicroseconds = 100_000
    check(readAll(&ro, 2, 512) != nil && disk.resets == 1 && ro.resets == 1)
    disk.badTag = true
    check(ro.read(0, into: bytes(512)) == .fault && disk.resets == 4)
    disk.badTag = false
    check(rendered { ro.describe(&$0) }.contains("blocks=600"))
    ro.close()

    hh.detach(slot: d.slot)
    let d2 = en.enumerate(&hh, port: 0)!
    var rw = USBMassStorage(host: host, clock: clk, dma: sim.mem, device: d2, writable: true)!
    check(rw.start() == .success && !rw.geometry.readOnly)
    let w = pattern(512 * 200, 77)
    check(rw.write(10, from: keep(w)) == .success && disk.writes == 2 && Array(disk.image[5120..<(5120 + w.count)]) == w)
    check(rw.flush() == .success && disk.flushes == 1)
    rw.close()

    func reopen() -> USBMassStorage<USBSharedHost<HC>, MockClock, MockDMA> {
        hh.detach(slot: 1)
        return USBMassStorage(host: host, clock: clk, dma: sim.mem, device: en.enumerate(&hh, port: 0)!, writable: true)!
    }
    disk.protected = true
    var x = reopen()
    check(x.start() == .success && x.writeProtected && x.write(0, from: keep(zeros(512))) == .denied)
    disk.protected = false; disk.blocks = 0x2_0000_0000
    x = reopen()
    check(x.start() == .success && x.geometry.blocks == 0x2_0000_0000)
    check(readAll(&x, 0x2_0000_0000 - 600, 512) == Array(img[0..<512]) && disk.ops.last == 0x88)
    check(x.write(0x1_ffff_ffff, from: keep(w[0..<512].map { $0 })) == .success && disk.ops.last == 0x8a)
    disk.absent = true
    x = reopen()
    check(x.start() == .notReady && x.failedStep == .ready && x.sense == 0x23a00)
    disk.absent = false; disk.kind = 5
    x = reopen()
    check(x.start() == .unsupported && x.failedStep == .inquiry)
    disk.kind = 0; disk.block = 1000
    x = reopen()
    check(x.start() == .unsupported && x.failedStep == .capacity)
    disk.block = 512
    check(x.start() == .success)
    sim.unplug(0)
    check(x.read(0, into: bytes(512)) == .fault)
}

// MARK: - FAT32

final class MemDisk: StorageDriver {
    var image: [UInt8]
    let geometry: StorageGeometry
    init(_ i: [UInt8], block: Int = 512) { image = i; geometry = StorageGeometry(blockBytes: block, blocks: UInt64(i.count / block), maxBlocks: 2)! }
    func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        let s = geometry.check(lba, bytes: out.count), bs = geometry.blockBytes
        guard s == .success else { return s }
        guard out.count <= bs * 2 else { return .invalidArgument }
        out.copyBytes(from: image[(Int(lba) * bs)..<(Int(lba) * bs + out.count)])
        return .success
    }
    func write(_ lba: UInt64, from d: UnsafeRawBufferPointer) -> DriverStatus { .denied }
    func flush() -> DriverStatus { .success }
}

func dirent(_ n: String, _ attr: UInt8, _ c: Int, _ size: Int) -> [UInt8] {
    var e = Array(n.utf8) + [attr] + zeros(20)
    putLE(&e, 20, c >> 16, 2); putLE(&e, 26, c & 0xffff, 2); putLE(&e, 28, size)
    return e
}
func longName(_ n: String, _ short: String) -> [UInt8] {
    var sum: UInt8 = 0
    for b in short.utf8 { sum = (sum >> 1 | sum << 7) &+ b }
    var ch = n.utf8.map { Int($0) }
    if ch.count % 13 != 0 { ch.append(0) }
    while ch.count % 13 != 0 { ch.append(0xffff) }
    var out: [UInt8] = []
    for i in stride(from: ch.count / 13, to: 0, by: -1) {
        var e = zeros(32)
        e[0] = UInt8(i) | (i == ch.count / 13 ? 0x40 : 0); e[11] = 0x0f; e[13] = sum
        for (k, at) in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30].enumerated() { putLE(&e, at, ch[(i - 1) * 13 + k], 2) }
        out += e
    }
    return out
}

func fatImage(_ file: [UInt8]) -> [UInt8] {
    var v = zeros(512 * 256)
    v[0] = 0xeb; putLE(&v, 11, 512, 2); v[13] = 4; putLE(&v, 14, 8, 2); v[16] = 2
    putLE(&v, 32, 256); putLE(&v, 36, 2); putLE(&v, 44, 2); putLE(&v, 510, 0xaa55, 2)
    func fat(_ c: Int, _ n: Int) { putLE(&v, 4096 + c * 4, n) }
    func put(_ c: Int, _ d: [UInt8]) { let o = (12 + (c - 2) * 4) * 512; v.replaceSubrange(o..<(o + d.count), with: d) }
    let end = 0x0fff_ffff
    fat(2, end); fat(3, end); fat(4, 9); fat(9, 6); fat(6, end)
    put(2, dirent("VOLUME     ", 8, 0, 0) + dirent("EFI        ", 0x10, 3, 0) + [0xe5] + zeros(31) + dirent("README  TXT", 0x20, 0, 0))
    put(3, dirent(".          ", 0x10, 3, 0) + dirent("..         ", 0x10, 0, 0)
        + longName("kernel image.bin", "KERNEL~1BIN") + dirent("KERNEL~1BIN", 0x20, 4, file.count))
    for (i, c) in [4, 9, 6].enumerated() { put(c, Array(file[(i * 2048)..<min(file.count, i * 2048 + 2048)])) }
    return v
}

func fatReader() {
    let file = pattern(5000, 5), img = fatImage(file)
    for bs in [512, 4096] {
        var f = USBFATReader(device: MemDisk(img, block: bs), scratch: bytes(USBFATReader<MemDisk>.scratchBytes(blockBytes: bs)))!
        check(f.clusters == 61 && f.clusterSectors == 4)
        var names: [String] = []
        check(f.list(f.rootDirectory) { e in names.append(rendered { $0.name(e.name) }) } == .success)
        check(names == ["EFI", "README.TXT"])
        let e = f.find("/efi/Kernel Image.BIN")!
        check(e.size == 5000 && f.find("EFI/kernel~1.bin")?.cluster == 4 && f.find("EFI/../README.TXT")?.size == 0)
        check(f.find("nope") == nil && f.find("README.TXT/x") == nil)
        let b = bytes(6000)
        check(f.read(e, into: b) == 5000 && Array(array(b).prefix(5000)) == file)
        check(f.read(e, at: 1500, into: Bytes.part(b, 0, 3000)) == 3000 && Array(array(b).prefix(3000)) == Array(file[1500..<4500]))
        check(f.read(e, at: 6000, into: b) == 0 && f.read(f.rootDirectory, into: b) == nil)
    }
    var broken = img
    putLE(&broken, 4096 + 9 * 4, 0x0fff_ffff)
    var f = USBFATReader(device: MemDisk(broken), scratch: bytes(1024))!
    check(f.read(f.find("EFI/KERNEL~1.BIN")!, into: bytes(5000)) == nil && f.status == .fault)
    putLE(&broken, 4096 + 3 * 4, 3)
    broken.replaceSubrange((16 * 512)..<(20 * 512), with: (0..<64).flatMap { _ in dirent("A       TXT", 0x20, 0, 0) })
    f = USBFATReader(device: MemDisk(broken), scratch: bytes(1024))!
    check(f.find("EFI/missing") == nil && f.status == .fault)
    for (o, v) in [(12, 0), (13, 3), (16, 0), (17, 1), (22, 1), (36, 0), (44, 1), (33, 9), (510, 0)] {
        var m = img; m[o] = UInt8(v)
        check(USBFATReader(device: MemDisk(m), scratch: bytes(1024)) == nil, "bpb \(o)")
    }

    var flat = img
    for i in 0..<3 { putLE(&flat, 4096 + (20 + i) * 4, i < 2 ? 21 + i : 0x0fff_ffff) }
    flat.replaceSubrange((84 * 512)..<(84 * 512 + 5000), with: file)
    f = USBFATReader(device: MemDisk(flat), scratch: bytes(1024))!
    var g2 = f.find("EFI/KERNEL~1.BIN")!; g2.cluster = 20
    let b = bytes(5000)
    check(f.read(g2, into: b) == 5000 && array(b) == file)
    check(f.read(g2, at: 512, into: Bytes.part(b, 0, 4096)) == 4096 && Array(array(b).prefix(4096)) == Array(file[512..<4608]))

    // End to end through the USB stack.
    var (h, sim) = makeHC()
    check(h.start() == .success)
    sim.plug(0, DiskModel(img))
    var en = USBEnumerator(scratch: bytes(1024))!
    let d = en.enumerate(&h, port: 0)!
    var disk = USBMassStorage(host: h, clock: MockClock(), dma: sim.mem, device: d)!
    check(disk.start() == .success)
    var g = USBFATReader(device: disk, scratch: bytes(1024))!
    check(g.read(g.find("EFI/kernel image.bin")!, into: b) == 5000 && array(b) == file)
}

func sharedAllocators() {
    var ar = arena()
    var pool = USBSharedDMA(ar.place(BumpDMA(dma(1 << 16)))!)
    let a = pool.allocate(bytes: 4096)!, b = pool.allocate(bytes: 4096)!
    check(a.device != b.device)
    let sim = DWC3Model(MockDMA())
    let u = DWC3DeviceController(regs: sim.regs, clock: MockClock(), dma: BumpDMA(dma(1 << 20)))
    let g = USBSerialGadget(controller: u)!
    check(g.controller.dma.used == g.dma.used && g.dma.used > 0)
    let q = USBQualcommDevice(regs: sim.regs, resources: MockResources(), clock: MockClock(), phy: USBAbsentPHY(), dma: BumpDMA(dma(1 << 20)))
    let g2 = USBSerialGadget(controller: q, unit: 1, prefix: "SWKERN")!
    check(string(g2.gadget.serial) == "SWKERN1")
    check(g2.controller.device.dma.used == g2.dma.used && g2.dma.used > 0)
}

@main struct USBTests {
    static func main() {
        dwc3BringUp(); dwc3Control(); dwc3Endpoints(); gadgetRules(); serialGadget(); qualcomm(); superSpeedPHY()
        xhciBringUp(); xhciTransfers(wide: false); xhciTransfers(wide: true)
        hostKeyboard(); hostStorage(); fatReader(); sharedAllocators()
        print("usb tests: \(checksRun) checks passed")
    }
}
