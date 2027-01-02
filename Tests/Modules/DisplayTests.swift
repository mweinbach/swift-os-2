import SwiftOSDriverCore

typealias Engine = DPUEngine<MockRegs, MockResources, MockDMA, MockClock>
typealias PHY = EDPPHY<MockRegs, MockResources, MockClock>
typealias Link = DisplayPortController<MockRegs, MockResources, MockClock>
typealias Screen = EDPDisplayController<MockRegs, MockResources, MockDMA, MockClock>

/// The EDID of the Yoga's ATNA40CT03 panel.
let yogaEDID: [UInt8] = hexBytes(
    "00ffffffffffff004c8308420000000000220104b51e1378020cf1ae523cb923" +
    "0c505400000001010101010101010101010101010101423c80a070b024403020" +
    "88002ebd1000001b423c80a070b02440302088002ebd1000001b000000fe0053" +
    "444320202020202020202020000000fe0041544e413430435430332d3020015b" +
    "02030f00e3058000e606050174600700") + [UInt8](repeating: 0, count: 111) + [0xb7]

let yoga: VideoTiming = {
    var t = VideoTiming(pixelKHz: 154_260, width: 1920, height: 1200, h: (48, 32, 80), v: (8, 8, 20))
    t.vPositive = false
    return t
}()

func seal(_ e: inout [UInt8], _ k: Int = 0) {
    let o = k * 128
    e[o + 127] = 0 &- e[o..<(o + 127)].reduce(0, &+)
}

func describe(_ e: [UInt8]) -> DisplayDescription? { DisplayDescription(edid: keep(e), storage: storage(8)) }

func surface(_ w: UInt32 = 1920, _ h: UInt32 = 1200, _ f: SurfaceFormat = .xrgb8888, at a: UInt64 = 0x9000_0000) -> ScanoutSurface {
    ScanoutSurface(dma(Int(w * f.bytes * h), at: a), f, w, h, stride: w * f.bytes)!
}

func each<T>(_ l: [ScanoutLayer], _ body: (UnsafeBufferPointer<ScanoutLayer>) -> T) -> T { l.withUnsafeBufferPointer(body) }

/// A DisplayPort sink with a trainable receiver.
final class Sink: DisplayPortAux {
    var dpcd = [UInt8](repeating: 0, count: 0x3000)
    var edid = yogaEDID
    var writes: [(Int, [UInt8])] = []
    var dead = false
    var needSwing: UInt8 = 1, needEmphasis: UInt8 = 1
    var maxRate = 810, maxLanes = 4
    var stuck = false
    var patterns: [UInt8] = []

    init() {
        set(0, [0x14, 0x1e, 0xc4, 0x81])
        dpcd[0x0d] = 0x0b; dpcd[0x0e] = 0x81
        set(0x2200, Array(dpcd[0..<15]))
        for (i, r) in [162, 216, 270, 540, 810].enumerated() { set(0x10 + i * 2, le16(r * 50)) }
        set(0x700, [0x05, 0x9f, 0x06, 0x00])
        dpcd[0x600] = 2
    }
    func set(_ a: Int, _ v: [UInt8]) { dpcd.replaceSubrange(a..<(a + v.count), with: v) }
    var rate: Int { dpcd[0x100] != 0 ? Int(dpcd[0x100]) * 27 : getLE(dpcd, 0x10 + Int(dpcd[0x115]) * 2, 2) / 50 }
    var lanes: Int { Int(dpcd[0x101] & 0x1f) }

    func status() {
        let p = dpcd[0x102] & 0xf, v = dpcd[0x103] & 3, e = dpcd[0x103] >> 3 & 3
        var lane: UInt8 = 0, ask: UInt8 = v | e << 2
        let ok = !stuck && rate <= maxRate
        if p == 1 {
            if ok && v >= needSwing { lane = 1 } else if !stuck { ask = min(v + 1, 3) }
        } else if p != 0 {
            if lanes > maxLanes { lane = 1 }
            else if e >= needEmphasis { lane = 7 }
            else { lane = 1; ask = v | (e + 1) << 2 }
        } else { return }
        for i in 0..<2 { dpcd[0x202 + i] = i * 2 < lanes ? (lanes == 1 ? lane : lane | lane << 4) : 0 }
        dpcd[0x204] = lane == 7 ? 1 : 0
        dpcd[0x206] = ask | ask << 4; dpcd[0x207] = dpcd[0x206]
    }

    func get(_ a: Int, _ n: Int) -> [UInt8] { status(); return Array(dpcd[a..<(a + n)]) }
    func put(_ a: Int, _ d: [UInt8]) {
        writes.append((a, d)); set(a, d)
        if a == 0x102 { patterns.append(d[0]) }
    }
    func read(_ address: UInt32, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        if dead { return .timedOut }
        out.copyBytes(from: get(Int(address), out.count)); return .success
    }
    func write(_ address: UInt32, _ data: UnsafeRawBufferPointer) -> DriverStatus {
        if dead { return .timedOut }
        put(Int(address), Array(data)); return .success
    }
    func readEDID(into out: UnsafeMutableRawBufferPointer) -> Int? { out.copyBytes(from: edid); return edid.count }
}

final class Source: DisplayPortSource {
    var patterns: [UInt8] = [], drives: [[UInt8]] = []
    var fail = false
    func setPattern(_ p: UInt8) -> DriverStatus { patterns.append(p); return fail && p != 0 ? .timedOut : .success }
    func setDrive(swing: UInt8, emphasis: UInt8) -> DriverStatus { drives.append([swing, emphasis]); return .success }
}

func caps(_ s: Sink, allowed: UInt8 = 0xf) -> DisplayPortCapabilities {
    var c = DisplayPortCapabilities(), a = s
    check(DisplayPortCapabilities.read(&a, allowed: allowed, into: &c) == .success)
    return c
}

/// DPU model: frames advance with the clock and latch pending flushes.
final class DPUSim {
    let mdp = MockRegs(0x93000), vbif = MockRegs(0x3000)
    let res = MockResources(), mem = MockDMA()
    let clock: MockClock
    var frame: UInt32 = 100, epoch: UInt64 = 0
    var frozen = false, stuckReset = false
    var latched: UInt32 = 0
    var log: [String] = []

    init(_ c: MockClock) {
        clock = c
        mdp[0] = 0xc200_0000
        mdp.onRead = { [unowned self] o in
            self.tick()
            if o >= 0x34000 && o < 0x3d000 {
                let b = o & ~0xfff
                if o & 0xfff == 0xac { return self.mdp[b] & 1 != 0 && self.mdp[b + 0xa8] & 1 != 0 ? self.frame : 0 }
                if o & 0xfff == 0x26c { return self.mdp[b] & 1 }
            }
            return nil
        }
        mdp.onWrite = { [unowned self] o, v in
            if o == 0x18 { self.mdp[0x14] &= ~v }
            if o >= 0x15000 && o < 0x1d000 {
                if o & 0xfff == 0x30 && !self.stuckReset { self.mdp[o] = 0; self.mdp[o - 0x18] = 0 }
                if o & 0xfff == 0x1c { self.mdp[o - 4] = 0; self.mdp[o] = 0 }
                if o & 0xfff == 0x18 { self.log.append("flush") }
            }
            if o >= 0x34000 && o < 0x3d000 && o & 0xfff == 0 { self.log.append(v != 0 ? "on" : "off") }
        }
    }
    func tick() {
        guard !frozen, clock.t - epoch >= 16_667 else { return }
        let n = (clock.t - epoch) / 16_667
        epoch += n * 16_667; frame &+= UInt32(n)
        for i in 0..<8 {
            let c = 0x15000 + UInt64(i) * 0x1000, m = mdp[c + 0xf4]
            if m != 0 && mdp[0x34000 + UInt64(m.trailingZeroBitCount) * 0x1000] & 1 != 0 && mdp[c + 0x18] != 0 {
                latched = mdp[c + 0x18]; mdp[c + 0x18] = 0
            }
        }
    }
    func engine() -> Engine { Engine(mdp: mdp, vbif: vbif, resources: res, dma: mem, clock: clock)! }

    /// Firmware state: VIG1 through mixer 2 on control path 1.
    func firmware() {
        let c: UInt64 = 0x16000, p: UInt64 = 0x6000, m: UInt64 = 0x46000, f: UInt64 = 0x39000
        mdp[c + 0x14] = 0xf000_0000; mdp[c + 0xf4] = 0x20; mdp[c + 0x130] = 4; mdp[c + 0x12c] = 0x2_0000
        mdp[m + 4] = 1200 << 16 | 1920; mdp[m + 0x14] = 0xc0c0
        for s in 0..<11 { mdp[m + 0x44 + UInt64(s) * 0x30] = 0xc0c0 }
        mdp[m + 0x74] = 0xc041
        mdp[p] = 1200 << 16 | 1920; mdp[p + 0xc] = mdp[p]
        mdp[p + 0x14] = 0xf9a2_0000; mdp[p + 0x24] = 7680; mdp[p + 0x30] = 0x236ff; mdp[p + 0x34] = 0x0302_0001
        mdp[f] = 1; mdp[f + 0xa8] = 3; mdp[f + 0x25c] = 2; mdp[f + 0x60] = 0x11
        mdp[f + 8] = 1040 << 16 | 16; mdp[f + 0xc] = 1236 * 1040; mdp[f + 0x14] = 8 * 1040
        mdp[f + 0x1c] = 36 * 1040 + 80; mdp[f + 0x24] = 1236 * 1040 - 1; mdp[f + 0x3c] = 1039 << 16 | 80
        mdp[f + 0x50] = 2
    }
}

/// DisplayPort controller and PHY model in front of a sink.
final class DPSim {
    let ahb = MockRegs(0x200), aux = MockRegs(0x200), link = MockRegs(0xc00), stream = MockRegs(0x400)
    let common = MockRegs(0x1d0), tx0 = MockRegs(0x128), tx1 = MockRegs(0x128), pll = MockRegs(0x358)
    let res = MockResources(), phyRes = MockResources()
    let sink = Sink()
    let clock: MockClock
    var fifo: [UInt8] = [], reply: [UInt8] = [], cursor = -1
    var irq: UInt32 = 0, irq2: UInt32 = 0
    var faults: [UInt32] = []
    var silent = false, hpd = true, noLock = false, noVideo = false, badIndex = false
    var events: UInt32 = 0
    var offset = 0, segment = 0, holding = false
    var transactions = 0
    var onVideo: (() -> Void)?

    init(_ c: MockClock) {
        clock = c
        ahb[0] = 0x1002_0000
        ahb.onRead = { [unowned self] o in o == 0x20 ? self.irq : o == 0x24 ? self.irq2 : nil }
        ahb.onWrite = { [unowned self] o, v in
            if o == 0x20 { self.irq = (self.irq & ~(v >> 1) & 0x0924_9249) | (v & 0x2492_4924) }
            if o == 0x24 { self.irq2 = (self.irq2 & ~(v >> 1) & 0x0924_9249) | (v & 0x2492_4924) }
        }
        aux.onRead = { [unowned self] o in
            if o == 4 { return (self.hpd ? 0x4000_0000 : 0) | self.events }
            guard o == 0x34 else { return nil }
            defer { self.cursor += 1 }
            if self.cursor < 0 || self.cursor >= self.reply.count { return 0 }
            return UInt32(self.reply[self.cursor]) << 8 | UInt32(self.cursor + (self.badIndex ? 1 : 0)) << 16
        }
        aux.onWrite = { [unowned self] o, v in
            switch o {
            case 8: self.events &= ~v
            case 0x34:
                if v & 1 != 0 { self.cursor = -1; return }
                if v & 0x8000_0000 != 0 { self.fifo = [] }
                self.fifo.append(UInt8(truncatingIfNeeded: v >> 8))
            case 0x38 where v & 0x200 != 0: self.run(v)
            default: break
            }
        }
        link.onWrite = { [unowned self] o, v in
            guard o == 4 else { return }
            self.link[0x40] = (v & 0xf) << 3
            if v & 0x80 != 0 {
                self.onVideo?()
                if !self.noVideo { self.link[0x40] = 1; self.irq2 |= 1 }
            }
            if v & 0x100 != 0 { self.irq2 |= 8 }
        }
        pll.onRead = { [unowned self] o in
            o == 0x314 ? 0x80 : o == 0x33c ? (self.noLock || self.pll[0x118] != 0x20 || self.common[0x10] != 9 ? 0 : 1) : nil
        }
        common.onRead = { o in o == 0x110 ? 2 : nil }
        tx0.onRead = { [unowned self] o in o == 0xe0 ? (self.tx0[0xc8] == 7 ? 3 : 0) : nil }
        tx1.onRead = { [unowned self] o in o == 0xe0 ? (self.tx1[0xd0] == 7 ? 3 : 0) : nil }
    }

    func run(_ flags: UInt32) {
        transactions += 1
        precondition(aux[0x30] & 1 != 0 && fifo.count >= 4)
        let a = Int(fifo[0] & 0xf) << 16 | Int(fifo[1]) << 8 | Int(fifo[2]), n = Int(fifo[3]) + 1, rd = fifo[0] & 0x10 != 0
        precondition(n <= 16 && fifo.count == (rd ? 4 : 4 + n))
        if silent { return }
        if sink.dead { irq |= 0x200; return }
        if !faults.isEmpty { irq |= faults.removeFirst(); return }
        let data = Array(fifo[4...])
        if flags & 0x100 == 0 {
            if rd { reply = sink.get(a, n) } else { sink.put(a, data) }
        } else if a == 0x30 && !rd {
            precondition(flags & 0x800 != 0); segment = Int(data[0])
        } else if a == 0x50 {
            if rd {
                precondition(holding)
                let o = segment * 256 + offset
                reply = (0..<n).map { o + $0 < sink.edid.count ? sink.edid[o + $0] : 0 }
                holding = false; segment = 0; offset = 0
            } else { precondition(flags & 0x800 != 0); offset = Int(data[0]); holding = true }
        } else { irq |= 0x4_0000; return }
        irq |= 8
    }

    func phy() -> PHY { PHY(common: common, tx0: tx0, tx1: tx1, pll: pll, resources: phyRes, clock: clock)! }
    func controller(limit: DisplayPortLink = DisplayPortLink(rate: 810, lanes: 4)) -> Link {
        Link(ahb: ahb, aux: aux, link: link, stream: stream, phy: phy(), resources: res, clock: clock, limit: limit)!
    }
    func firmware() {
        aux[0x30] = 1
        sink.set(0x100, [0x0a, 0x84]); sink.set(0x202, [0x77, 0x77, 1])
        sink.set(0x720, [1, 2, 0x04, 0x00])
    }
}

final class Rig {
    let clock = MockClock()
    let dpu: DPUSim, dp: DPSim
    let panel = MockResources(), sub = MockResources()
    init() { dpu = DPUSim(clock); dp = DPSim(clock) }
    func screen(samsung: Bool = false) -> Screen {
        var a = arena(Screen.storageBytes)
        return Screen(engine: dpu.engine(), dp: dp.controller(), panel: panel, subsystem: sub, clock: clock, arena: &a, boardSamsung: samsung)!
    }
}

struct Lamp: BacklightDriver {
    var maximum: UInt32 { 100 }
    mutating func set(_ level: UInt32) -> DriverStatus { .success }
}

@main struct DisplayTests {
    static func main() {
        description()
        firmwareFramebuffer()
        training()
        transferUnits()
        auxChannel()
        phy()
        controller()
        backlight()
        panelPower()
        adoption()
        modeset()
        screen()
        print("display tests: \(checksRun) checks passed")
    }

    static func description() {
        let d = describe(yogaEDID)!
        check(d.vendor == 0x4c83 && d.product == 0x4208 && d.bitsPerColor == 10)
        check(d.model.matches("ATNA40CT03-0") && d.name.isEmpty)
        check(d.hasHDR && d.peakNits == 617 && d.sustainedNits == 400, "\(d.peakNits)")
        check(d.timings.count == 1 && d.preferred == yoga)
        check(EDPPanelTiming.choose(d, boardSamsung: false).samsung)
        var e = yogaEDID
        e[8] = 0x30; e[9] = 0xae; seal(&e)
        check(!EDPPanelTiming.choose(describe(e), boardSamsung: true).samsung)
        check(EDPPanelTiming.choose(nil, boardSamsung: true).samsung)
        e = yogaEDID; e[128 + 8] = 0x1f; seal(&e, 1)
        check(describe(e)!.peakNits == 0)
        e = yogaEDID; e[128 + 12] = 0xff; seal(&e, 1)
        check(describe(e)!.peakNits == 12526)
    }

    static func firmwareFramebuffer() {
        let fb = surface(8, 6), src = surface(8, 6, at: 0xa000_0000)
        var f = FirmwareFramebuffer(fb, light: Lamp())
        check(f.timing.isValid && f.timing.width == 8 && f.timing.height == 6)
        check(f.enable(f.timing) == .success)
        let wild = ScanoutLayer(src, source: SurfaceRect(Int32.max, Int32.max, Int32.max, Int32.max))
        check(each([wild]) { f.commit($0, fence: 1) } == .invalidArgument)
        let neg = ScanoutLayer(src, source: SurfaceRect(-4, 0, 4, 4))
        check(each([neg]) { f.commit($0, fence: 1) } == .invalidArgument)
        check(each([ScanoutLayer(surface(8, 6, .rgb565, at: 0xb000_0000))]) { f.commit($0, fence: 1) } == .unsupported)
        check(each([ScanoutLayer(surface(16, 6, at: 0xb000_0000))]) { f.commit($0, fence: 1) } == .invalidArgument)
        var bad = src; bad.stride = 1 << 30
        check(each([ScanoutLayer(bad)]) { f.commit($0, fence: 1) } == .invalidArgument)
        check(each([]) { f.commit($0, fence: 1) } == .unsupported && f.presented() == 0)
        src.buffer.cpu.initializeMemory(as: UInt8.self, repeating: 0x5a)
        check(each([ScanoutLayer(src, source: SurfaceRect(1, 1, 2, 2))]) { f.commit($0, fence: 7) } == .success)
        check(f.presented() == 7 && fb.buffer.cpu[36] == 0x5a && fb.buffer.cpu[32] == 0 && fb.buffer.cpu[44] == 0)
    }

    static func training() {
        var s = Sink(), src = Source(), clock = MockClock()
        let c = caps(s)
        check(c.revision == 0x14 && c.edpRevision == 5 && c.maxLanes == 4 && c.pattern == 4)
        check(c.enhancedFraming && c.downspread && c.alternateScrambler && c.displayControl)
        check(c.indexedRates && c.rateCount == 4 && c.rate(1) == 270 && c.rate(4) == nil)
        check(c.recoveryDelay == 100 && c.equalizationDelay == 4000)
        check(caps(s, allowed: 0b1011).rateCount == 3)

        var t = DisplayPortTrainer()
        let l = DisplayPortLink(rate: 270, lanes: 4)
        check(t.train(l, c, aux: &s, source: &src, clock: &clock) == .trained)
        check(s.dpcd[0x115] == 2 && s.dpcd[0x100] == 0 && s.dpcd[0x101] == 0x84)
        check(s.dpcd[0x107] == 0x10 && s.dpcd[0x108] == 1 && s.dpcd[0x10a] == 1)
        check(s.patterns == [0x21, 7, 0] && src.patterns == [1, 4, 0])
        check(src.drives == [[0, 0], [1, 0], [1, 1]] && t.swing == 1 && t.emphasis == 1)
        check(Array(s.dpcd[0x103..<0x107]) == [9, 9, 9, 9])

        // A sink already using rate codes keeps them.
        s = Sink(); s.dpcd[0x100] = 6; s.set(0, [0x12, 0x14, 0xc2, 0]); s.dpcd[0x0e] = 0
        let old = caps(s)
        check(!old.indexedRates && old.pattern == 3 && old.limit == DisplayPortLink(rate: 540, lanes: 2))
        s.needSwing = 3; s.needEmphasis = 0
        check(t.train(DisplayPortLink(rate: 540, lanes: 2), old, aux: &s, source: &src, clock: &clock) == .trained)
        check(s.dpcd[0x100] == 0x14 && s.patterns == [0x21, 0x23, 0] && s.dpcd[0x103] == 0x27)

        s = Sink(); s.maxRate = 162
        check(t.train(l, c, aux: &s, source: &src, clock: &clock) == .recoveryFailed && t.swing == 3)
        check(s.patterns.last == 0 && src.patterns.last == 0)
        check(DisplayPortTrainer.fallback(l, c, after: .recoveryFailed, status: t.status) == DisplayPortLink(rate: 162, lanes: 4))
        check(DisplayPortTrainer.fallback(DisplayPortLink(rate: 162, lanes: 4), c, after: .recoveryFailed, status: t.status)
              == DisplayPortLink(rate: 810, lanes: 2))
        check(DisplayPortTrainer.fallback(DisplayPortLink(rate: 162, lanes: 1), c, after: .recoveryFailed, status: t.status) == nil)
        s.stuck = true; s.writes = []
        check(t.train(l, c, aux: &s, source: &src, clock: &clock) == .recoveryFailed)
        check(s.writes.filter { $0.0 == 0x103 }.count == 5)

        s = Sink(); s.maxLanes = 2
        check(t.train(l, c, aux: &s, source: &src, clock: &clock) == .equalizationFailed)
        check(DisplayPortTrainer.fallback(l, c, after: .equalizationFailed, status: t.status) == DisplayPortLink(rate: 810, lanes: 2))
        check(DisplayPortLinkStatus(raw: 0x0f0f << 32).request(4) == (3, 0))

        check(t.train(DisplayPortLink(rate: 216, lanes: 4), c, aux: &s, source: &src, clock: &clock) == .error)
        src.fail = true
        check(t.train(l, c, aux: &s, source: &src, clock: &clock) == .error && t.error == .timedOut)
        src.fail = false; s.dead = true
        check(t.train(l, c, aux: &s, source: &src, clock: &clock) == .error)

        var x = DisplayPortCapabilities()
        check(DisplayPortCapabilities.read(&s, into: &x) == .timedOut)
        s = Sink(); s.dpcd[0] = 0
        check(DisplayPortCapabilities.read(&s, into: &x) == .fault)
        s = Sink(); s.dpcd[0x2202] = 3
        check(DisplayPortCapabilities.read(&s, into: &x) == .fault)
        s = Sink()
        check(DisplayPortCapabilities.read(&s, allowed: 0, into: &x) == .unsupported)
        check(DisplayPortCapabilities.read(&s, limit: DisplayPortLink(rate: 270, lanes: 3), into: &x) == .success)
        check(x.limit == DisplayPortLink(rate: 270, lanes: 2))
    }

    static func transferUnits() {
        let modes = [yoga,
            VideoTiming(pixelKHz: 148_500, width: 1920, height: 1080, h: (88, 44, 148), v: (4, 5, 36)),
            VideoTiming(pixelKHz: 25_175, width: 640, height: 480, h: (16, 96, 48), v: (10, 2, 33)),
            VideoTiming(pixelKHz: 594_000, width: 3840, height: 2160, h: (176, 88, 296), v: (8, 10, 72)),
            VideoTiming(pixelKHz: 400_000, width: 2880, height: 1800, h: (8, 32, 40), v: (8, 8, 80))]
        var solved = 0
        for m in modes { for r: UInt32 in [162, 270, 540, 810] { for n: UInt8 in [1, 2, 4] { for b: UInt32 in [18, 24, 30] {
            let l = DisplayPortLink(rate: r, lanes: n)
            guard let u = DisplayPortTU(m, l, bpp: b) else { continue }
            solved += 1
            let need = Double(m.pixelKHz) * Double(b) / (Double(r) * 8000 * Double(n)) * Double(u.size)
            let avg = u.upper == 0 ? Double(u.valid) : Double(u.valid) - Double(u.lower) / Double(u.upper + u.lower)
            check(u.size >= 32 && u.size <= 64 && u.valid >= 1 && u.valid <= u.size && u.delay < 1024)
            check(avg >= need - 0.001 && avg < need + 1.001, "\(m.pixelKHz) \(r)x\(n) \(u)")
            check(u.boundary & 0xffff == u.valid)
            if u.upper > 0 { check(u.moderation & 1 == 1 && u.moderation >> 1 & 0x3f == u.valid - 1) }
        } } } }
        check(solved > 80, "\(solved)")
        // Exactly half full needs no moderation.
        let half = VideoTiming(pixelKHz: 108_000, width: 1280, height: 1024, h: (48, 112, 248), v: (1, 3, 38))
        let u = DisplayPortTU(half, DisplayPortLink(rate: 162, lanes: 4), bpp: 24)!
        check(u.valid * 2 == u.size && u.moderation == 0)
        check(DisplayPortTU(yoga, DisplayPortLink(rate: 162, lanes: 2), bpp: 24) == nil)
        check(DisplayPortTU(yoga, DisplayPortLink(rate: 0, lanes: 0), bpp: 24) == nil)
        let (m, n) = DisplayPortTU.clockRatio(yoga, DisplayPortLink(rate: 162, lanes: 4))
        check(UInt64(m) * 162_000 == UInt64(n) * 154_260 && n >= 0x4000)
        var odd = yoga; odd.pixelKHz = 154_261
        let r = DisplayPortTU.clockRatio(odd, DisplayPortLink(rate: 810, lanes: 4))
        check(r.n <= 0xff_ffff && abs(Double(r.m) / Double(r.n) - 154_261.0 / 810_000) < 1e-4)
    }

    static func auxChannel() {
        let sim = DPSim(MockClock())
        var a = DisplayPortAuxEngine(ahb: sim.ahb, aux: sim.aux, clock: sim.clock)!
        check(DisplayPortAuxEngine(ahb: MockRegs(8), aux: sim.aux, clock: sim.clock) == nil)
        check(a.dpcdByte(0) == nil && !a.isConnected() && a.adopt() == .notReady)
        sim.aux[0x30] = 1
        check(a.adopt() == .success && sim.aux.writes.isEmpty && sim.ahb.writes.isEmpty)
        check(a.isConnected())
        sim.events = 0xa
        check(a.takeEvents() == 0xa && a.takeEvents() == 0)
        sim.hpd = false
        check(!a.waitForConnection(microseconds: 1000))

        let b = bytes(40)
        check(a.read(0, into: b) == .success && array(b) == Array(sim.sink.dpcd[0..<40]) && sim.transactions == 3)
        check(a.write(0x2200, keep([1, 2, 3])) == .success && sim.sink.dpcd[0x2202] == 3)
        check(sim.aux.writes.contains { $0 == (0x34, 0x8000_0000) } && sim.aux.writes.contains { $0 == (0x34, 0x2200) })
        check(a.read(0x10_0000, into: b) == .invalidArgument && a.read(0xf_fff0, into: b) == .invalidArgument)
        check(a.write(0, keep([UInt8]())) == .invalidArgument)

        sim.faults = [0x1000, 0x200]
        check(a.dpcdByte(0) == 0x14 && a.retries == 2 && a.lastError == 0x200)
        sim.faults = Array(repeating: 0x1000, count: 5)
        check(a.dpcdSet(0x300, 1) == .denied)
        sim.badIndex = true
        check(a.read(0, into: b) == .fault)
        sim.badIndex = false; sim.silent = true
        check(a.read(0, into: b) == .timedOut && sim.aux[0x30] == 1)
        sim.silent = false

        let e = bytes(512)
        sim.faults = [0x20_0000]
        check(a.readEDID(into: e) == 256 && Array(e[0..<256]) == yogaEDID)
        check(a.readEDID(into: bytes(128)) == 128 && a.readEDID(into: bytes(64)) == nil)
        check(a.readI2C(0x37, offset: 0, into: b) == .denied)
        check(a.readI2C(0x50, offset: 250, into: b) == .invalidArgument)
        // Four blocks reach the second segment.
        var four = yogaEDID + yogaEDID[128...] + yogaEDID[128...]
        four[126] = 3; seal(&four); four[400] = 9; seal(&four, 3)
        sim.sink.edid = four
        check(a.readEDID(into: e) == 512 && array(e) == four)
        sim.sink.edid[200] ^= 1
        check(a.readEDID(into: e) == 128)
        sim.sink.edid[20] ^= 1
        check(a.readEDID(into: e) == nil)
    }

    static func phy() {
        let sim = DPSim(MockClock())
        var p = sim.phy()
        let l = DisplayPortLink(rate: 270, lanes: 2)
        check(p.start(l, spread: false) == .notReady && p.drive(swing: 0, emphasis: 0) == .notReady)
        check(p.powerUp() == .success && p.isOn)
        check(sim.phyRes.log == ["domain  on", "supply vdda-phy on", "supply vdda-pll on", "clock aux on", "clock cfg_ahb on", "clock ref on"])
        check(sim.common[0x1c] == 0x7d && sim.common[0x2c] == 0xa4)
        check(p.start(DisplayPortLink(rate: 216, lanes: 2), spread: false) == .unsupported)
        check(p.start(DisplayPortLink(rate: 270, lanes: 1), spread: false) == .unsupported)
        check(p.start(l, spread: true) == .success && p.link == l)
        check(sim.pll[0x3c] == 3 && sim.pll[0x80] == 8 && sim.pll[0x84] == 7 && sim.pll[0xc0] == 1 && sim.pll[0x60] == 0x18)
        check(sim.common[0x14] == 0xf && sim.common[0x10] == 9 && sim.common[0xc0] == 5 && sim.tx1[0x10] == 0x50)
        check(sim.tx0[0x84] == 0xd0 && sim.tx1[0x84] == 0 && sim.tx0[0xc8] == 6 && sim.tx0[0x44] == 6)
        check(p.drive(swing: 1, emphasis: 1) == .success && sim.tx0[0x14] == 0x16 && sim.tx1[0x04] == 0x11)
        check(p.drive(swing: 3, emphasis: 1) == .invalidArgument && p.drive(swing: 9, emphasis: 0) == .invalidArgument)
        p.stop()
        check(p.link == nil && sim.common[0x1c] == 2)
        check(p.start(DisplayPortLink(rate: 810, lanes: 4), spread: false) == .success)
        check(sim.pll[0x3c] == 2 && sim.pll[0xc0] == 0 && sim.common[0x14] == 0xf && sim.tx1[0x54] == 3)
        check(sim.common[0x2c] == 0xa0 && sim.tx1[0x24] == 7 && sim.common[0x74] == 1)
        check(p.drive(swing: 0, emphasis: 0) == .success && sim.tx0[0x14] == 0x0b)
        check(p.start(DisplayPortLink(rate: 540, lanes: 4), spread: false) == .success)
        check(sim.pll[0x174] == 0x56 && sim.common[0x74] == 2 && sim.tx1[0x84] == 0x91)
        p.videoStarted()
        check(sim.tx0[0x84] == 0xd0 && sim.tx1[0x84] == 0xd0)
        sim.tx0[0x48] = 0x16
        p.adopt()
        check(p.start(l, spread: false) == .success && sim.tx0[0x48] == 0x16 && sim.tx1[0x48] == 6)
        sim.noLock = true
        check(p.start(l, spread: false) == .timedOut && string(p.trace.step) == "phy-lock")
        p.powerDown()
        check(!p.isOn && sim.phyRes.log.last == "domain  off")
        sim.phyRes.failing = ["vdda-pll"]
        check(p.powerUp() == .fault)
    }

    static func controller() {
        var sim = DPSim(MockClock())
        var d = sim.controller()
        check(d.probe() == .notReady && d.train(yoga) == .notReady && d.startStream(yoga) == .notReady)
        check(d.open() == .success && d.open() == .busy && d.state == .open)
        check(sim.res.log == ["domain  on", "clock core_iface on", "clock core_aux on"])
        check(d.probe() == .success && sim.sink.dpcd[0x600] == 1)
        check(Array(sim.sink.dpcd[0x300..<0x303]) == [0x8c, 0xfd, 0xf0])
        check(d.caps.rateCount == 4 && d.supports(yoga))
        check(d.train(yoga, bpc: 10) == .success && d.bpp == 30)
        check(d.link == DisplayPortLink(rate: 162, lanes: 4) && sim.res.rates["ctrl_link"] == 162_000_000)
        check(sim.link[0] & 1 == 1 && sim.link[8] == 0x4677, String(sim.link[8], radix: 16))
        check(d.linkHealthy())
        check(d.startStream(yoga) == .success && d.state == .streaming)
        check(sim.res.rates["stream_pixel"] == 77_130_000 && sim.res.has("clock stream_pixel on"))
        check(sim.link[0x1c] == 1236 << 16 | 2080 && sim.link[0x20] == 28 << 16 | 112)
        check(sim.link[0x24] == 0x8008_0020 && sim.link[0x28] == 1200 << 16 | 1920 && sim.link[0x2c] == 0x41)
        check(sim.link[0x30] == d.tu!.boundary && sim.link[0x4c] == d.tu!.size - 1 && sim.link[4] == 0x80)
        d.idleStream()
        check(sim.link[4] == 0x100)
        d.stop()
        check(d.state == .open && sim.sink.dpcd[0x600] == 2 && sim.res.has("clock stream_pixel off") && sim.link[0] & 1 == 0)
        d.close()
        check(d.state == .off && sim.aux[0x30] == 0 && sim.res.log.last == "domain  off")

        // Two lanes at 5.4 fail recovery, so training drops to 2.7.
        sim = DPSim(MockClock()); sim.sink.maxRate = 270
        d = sim.controller(limit: DisplayPortLink(rate: 810, lanes: 2))
        check(d.open() == .success && d.probe() == .success)
        check(d.train(yoga, bpc: 10) == .success)
        check(d.link == DisplayPortLink(rate: 270, lanes: 2) && d.bpp == 24)

        sim = DPSim(MockClock()); sim.sink.maxRate = 0
        d = sim.controller()
        check(d.open() == .success && d.probe() == .success)
        check(d.train(yoga) == .fault && string(d.trace.step) == "link-recovery" && d.state == .open)
        check(sim.res.log.last == "clock ctrl_link off")

        sim = DPSim(MockClock()); sim.noVideo = true
        d = sim.controller()
        check(d.open() == .success && d.probe() == .success && d.train(yoga) == .success)
        check(d.startStream(yoga) == .timedOut && d.state == .trained && sim.res.has("clock stream_pixel off"))
        sim.noVideo = false; sim.res.failing = ["stream_pixel"]
        check(d.startStream(yoga) == .unsupported)

        sim = DPSim(MockClock()); sim.phyRes.failing = ["ref"]
        d = sim.controller()
        check(d.open() == .fault && d.state == .off && string(d.trace.step) == "phy-power")

        sim = DPSim(MockClock()); sim.firmware()
        d = sim.controller()
        check(d.adopt() == .success && d.state == .adopted && d.link == DisplayPortLink(rate: 270, lanes: 4))
        check(d.linkHealthy() && d.train(yoga) == .notReady)
        d.stop(); d.close()
        check(sim.link.writes.isEmpty && sim.common.writes.isEmpty && sim.res.log.isEmpty && sim.sink.writes.isEmpty)
        check(!sim.aux.writes.contains { $0.0 == 0x30 } && !sim.ahb.writes.contains { $0.0 < 0x20 })
        sim.sink.dead = true
        check(d.adopt() == .timedOut && d.state == .off && !d.aux.isOpen)
    }

    static func backlight() {
        var s = Sink()
        var b = EDPBacklight(s)
        check(b.set(10) == .unsupported)
        check(b.probe(samsung: true) == .success && b.kind == .samsung && b.maximum == 2047 && s.writes.isEmpty)
        check(b.set(0x123) == .success && b.isOn)
        check(Array(s.dpcd[0x720..<0x724]) == [1, 2, 0x01, 0x23])
        check(b.set(9999) == .success && b.level == 2047)
        check(b.set(0) == .success && !b.isOn && s.dpcd[0x720] == 0)
        check(b.set(percent: 50) == .success && b.level == 511 && s.dpcd[0x720] == 1)
        var again = EDPBacklight(s)
        check(again.probe(samsung: true) == .success && again.level == 511 && again.isOn)

        s = Sink(); s.set(0x724, [0, 10, 12])
        b = EDPBacklight(s)
        check(b.probe() == .success && b.kind == .vesa && b.maximum == 1023)
        check(b.enable(100) == .success && s.dpcd[0x724] == 10)

        s = Sink(); s.set(0x700, [3, 1, 2, 0])
        b = EDPBacklight(s)
        check(b.probe() == .success && b.maximum == 255)
        check(b.set(200) == .success && s.dpcd[0x722] == 200 && s.dpcd[0x720] == 0)
        check(b.disable() == .success && s.dpcd[0x722] == 0)

        s = Sink(); s.set(0x700, [5, 1, 0, 0x10])
        b = EDPBacklight(s)
        check(b.probe(nits: 400) == .success && b.kind == .luminance && b.maximum == 400)
        check(b.set(250) == .success && s.dpcd[0x721] == 0x80 && getLE(s.dpcd, 0x734, 3) == 250_000)

        s = Sink(); s.set(0x700, [3, 0, 0, 0]); s.set(0x340, [1, 0x10, 1])
        b = EDPBacklight(s)
        check(b.probe() == .success && b.kind == .vendorNits)
        check(b.set(300) == .success && getLE(s.dpcd, 0x354, 2) == 300 && s.dpcd[0x344] == 0x10)

        s = Sink(); s.set(0x700, [0, 0, 0, 0])
        b = EDPBacklight(s)
        check(b.probe() == .unsupported && b.kind == .none)
        s.dead = true
        check(b.probe() == .timedOut)
    }

    static func panelPower() {
        let r = MockResources(), c = MockClock()
        var p = EDPPanel(resources: r, clock: c, timing: .samsungAMOLED)
        check(p.enable() == .notReady)
        check(p.powerOn() == .success && r.log == ["pins default on", "pin enable 0", "supply power on"])
        var t = c.t
        check(p.enable() == .success && c.t - t >= 399_000 && r.pins["enable"] == true)
        p.disable()
        check(p.needsCycle && p.enable() == .notReady)
        t = c.t
        check(p.powerOff() == .success && c.t - t >= 125_000 && r.has("supply power off"))
        t = c.t
        check(p.powerOn() == .success && c.t - t >= 499_000 && !p.needsCycle)
        r.failing = ["enable"]
        check(p.enable() == .fault)
        var q = EDPPanel(resources: InheritedResources(), clock: c)
        check(q.powerOn() == .success && q.enable() == .success)
        r.failing = ["power"]
        var z = EDPPanel(resources: r, clock: c)
        check(z.powerOn() == .fault && !z.powered)
    }

    static func adoption() {
        var sim = DPUSim(MockClock())
        var e = sim.engine()
        check(e.adopt() == .notReady && string(e.trace.step) == "dpu-find-control")
        sim.mdp[0] = 0xa000_0000
        check(e.adopt() == .unsupported && e.trace.raw == 0xa000_0000)
        sim.mdp[0] = 0xc200_0000
        sim.firmware()
        check(e.adopt() == .success && sim.mdp.writes.isEmpty && sim.vbif.writes.isEmpty && sim.res.log.isEmpty)
        let p = e.path
        check(p.control == 1 && p.interface == 5 && p.mixers == 4 && p.stage == 1)
        check(p.pipeCount == 1 && p.pipe(0)!.index == 1 && p.address == 0xf9a2_0000 && p.format == .xrgb8888)
        check(p.width == 1920 && p.height == 1200 && p.pipe(1) == nil)
        let t = e.timing!
        check(t.hTotal == 2080 && t.vTotal == 1236 && t.hPositive && !t.vPositive)
        check(abs(Int(t.milliHertz) - 60_000) < 1500, "\(t.milliHertz)")
        check(e.adopt() == .busy && e.layerLimit == 1 && e.enable(yoga) == .success)

        check(e.waitForVblank() && e.vblanks >= 1)
        let s = surface()
        check(each([ScanoutLayer(surface(1920, 1200, .rgb565))]) { e.check($0) } == .unsupported)
        check(each([ScanoutLayer(surface(640, 480))]) { e.check($0) } == .invalidArgument)
        check(each([ScanoutLayer(surface(at: 0x1_0000_0000))]) { e.check($0) } == .invalidArgument)
        check(each([ScanoutLayer(s)]) { e.commit($0, fence: 5) } == .success)
        check(sim.mdp[0x6014] == 0x9000_0000 && sim.mdp[0x16018] == 2)
        check(Set(sim.mdp.writes.map { $0.0 }) == [0x6014, 0x6024, 0x16018])
        check(e.presented() == 0 && each([ScanoutLayer(s)]) { e.commit($0, fence: 6) } == .busy)
        check(e.waitForFlip() == .success && e.presented() == 5)
        sim.frozen = true
        check(each([ScanoutLayer(s)]) { e.commit($0, fence: 6) } == .success)
        check(e.waitForFlip() == .timedOut && !e.waitForVblank())
        sim.frozen = false
        check(e.disable() == .success && sim.mdp[0x39000] == 0 && sim.mdp[0x160f4] == 0 && sim.mdp[0x3925c] == 0xf)

        // Split across two mixers, found through the interface mux, with the
        // right half offset inside the same buffer and counters off.
        sim = DPUSim(MockClock()); sim.firmware()
        let m = sim.mdp
        m[0x16130] = 0; m[0x160e4] = 2
        m[0x46004] = 1200 << 16 | 960; m[0x47004] = m[0x46004]; m[0x47000] = 0x8000_0000
        m[0x46014] = 0x1040 | 0x0100
        m[0x6000] = 1200 << 16 | 960; m[0x4000] = m[0x6000]; m[0x400c] = m[0x6000]
        m[0x4014] = 0xf9a2_0000 + 3840; m[0x4024] = 7680; m[0x4030] = 0x237ff; m[0x4034] = 0x0302_0001
        m[0x46014] = 0x0040
        m[0x24000] = m[0x6000]; m[0x2400c] = m[0x6000]; m[0x24014] = 0xf9a2_0000; m[0x24024] = 7680
        m[0x24030] = 0x237ff; m[0x24034] = 0x0302_0001
        m[0x390a8] = 0
        e = sim.engine()
        check(e.adopt(pixelKHz: 154_260) == .success && e.path.mixers == 0xc && e.path.width == 1920 && e.path.stage == -1)
        check(e.path.pipeCount == 2 && e.path.address == 0xf9a2_0000 && e.timing!.pixelKHz == 154_260)
        check(each([ScanoutLayer(s)]) { e.commit($0, fence: 1) } == .success)
        check(m[0x24014] == 0x9000_0000 && m[0x4014] == 0x9000_0000 + 3840 && m[0x16018] == 0x801 && m[0x390a8] == 3)

        // Second rectangle of a DMA pipe.
        sim = DPUSim(MockClock()); sim.firmware()
        sim.mdp[0x46074] = 0xc012
        sim.mdp[0x2816c] = 1200 << 16 | 1920; sim.mdp[0x28160] = 1200 << 16 | 1920
        sim.mdp[0x28018] = 0xf000_0000; sim.mdp[0x28024] = 7680 << 16 | 64
        sim.mdp[0x28174] = 0x236ff; sim.mdp[0x28178] = 0x0301_0002
        e = sim.engine()
        check(e.adopt() == .success && e.path.format == .xbgr8888 && e.path.pipe(0)!.rect == 1)
        check(each([ScanoutLayer(surface(1920, 1200, .xbgr8888))]) { e.commit($0, fence: 1) } == .success)
        check(sim.mdp[0x28018] == 0x9000_0000 && sim.mdp[0x28024] == 7680 << 16 | 64 && sim.mdp[0x16018] == 1 << 24)

        for (o, v, want): (UInt64, UInt32, DriverStatus) in [(0x6030, 0x8002_36ff, .unsupported), (0x6038, 1, .unsupported),
            (0x16014, 0x2_0000, .unsupported), (0x39000, 0, .notReady), (0x46074, 0xc0c0, .notReady), (0x46004, 0, .fault),
            (0x16130, 0xf, .unsupported), (0x39008, 0xffff_ffff, .success), (0x39024, 0xffff_ffff, .success)] {
            sim = DPUSim(MockClock()); sim.firmware(); sim.mdp[o] = v
            e = sim.engine()
            check(e.adopt() == want && sim.mdp.writes.isEmpty, "\(o)")
        }
    }

    static func modeset() {
        let sim = DPUSim(MockClock())
        var e = sim.engine()
        check(Engine(mdp: sim.mdp, vbif: sim.vbif, resources: sim.res, dma: sim.mem, clock: sim.clock, interface: 1) == nil)
        let s = surface()
        check(each([ScanoutLayer(s)]) { e.check($0) } == .notReady && e.start() == .notReady)
        var pipe = ScanoutPipeline(engine: e)
        check(pipe.enable(yoga) == .success)
        let m = sim.mdp
        check(sim.res.rates["core"] == 156_000_000 && sim.res.has("clock vsync on") && sim.res.has("domain  on"))
        check(sim.log == ["flush", "on"])
        check(m[0x39008] == 1040 << 16 | 16 && m[0x3900c] == 1236 * 1040 && m[0x39014] == 8 * 1040)
        check(m[0x3901c] == 36 * 1040 + 80 && m[0x39024] == 1236 * 1040 - 1 && m[0x39034] == 1236 * 1040 + 79)
        check(m[0x3903c] == 1039 << 16 | 80 && m[0x39050] == 2 && m[0x39060] == 0x11 && m[0x39090] == 0x213f)
        check(m[0x150f4] == 0x20 && m[0x15130] == 1 && m[0x44004] == 1200 << 16 | 1920)
        check(sim.vbif[0x160] == 0x3333_3333 && sim.vbif[0x550] == 0x400040 && sim.vbif[0x5c8] == 0x600060)

        check(each([ScanoutLayer(s)]) { pipe.present($0) } == .success)
        check(m[0x24014] == 0x9000_0000 && m[0x24024] == 7680 && m[0x24030] == 0x236ff && m[0x24034] == 0x0302_0001)
        check(m[0x44044] == 0xc000 && m[0x44048] == 0x3ff_0000 && m[0x150fc] == 1 && m[0x1512c] == 1)
        check(!pipe.poll() && pipe.engine.waitForVblank() && pipe.poll())

        let over = surface(200, 100, .argb8888, at: 0xa000_0000)
        var top = ScanoutLayer(over, target: SurfaceRect(50, 60, 200, 100))
        check(each([ScanoutLayer(s), top]) { pipe.present($0) } == .success)
        check(m[0x26010] == 60 << 16 | 50 && m[0x26030] == 0x237ff && m[0x44074] == 0xc001)
        check(m[0x44070] == 0x4000_0600 && m[0x1512c] == 3)
        _ = pipe.engine.waitForFlip()
        top.opacity = 128
        check(each([ScanoutLayer(s), top]) { pipe.present($0) } == .success && m[0x44070] == 0x4000_1a00)
        _ = pipe.engine.waitForFlip()
        check(each([ScanoutLayer(s), top, top]) { pipe.check($0) } == .exhausted)
        check(each([ScanoutLayer(over, target: SurfaceRect(0, 0, 400, 200))]) { pipe.check($0) } == .unsupported)

        for (f, code, unpack): (SurfaceFormat, UInt32, UInt32) in [(.rgb565, 0x22216, 0x20001), (.xbgr8888, 0x236ff, 0x0301_0002),
                                                                   (.xrgb2101010, 0x276ff, 0x0302_0001)] {
            check(each([ScanoutLayer(surface(64, 64, f))]) { pipe.present($0) } == .success)
            check(m[0x24030] == code && m[0x24034] == unpack && m[0x44074] == 0xc0c0 && m[0x1512c] == 1)
            _ = pipe.engine.waitForFlip()
            var other = sim.engine()
            check(other.adopt() == .success && other.path.format == f)
        }
        m[0x14] = 1 << 22
        pipe.engine.poll()
        check(pipe.engine.underruns == 1 && m[0x14] == 0 && pipe.engine.bandwidth > 0)
        check(rendered { pipe.engine.write(&$0) }.contains("intf=5"))
        check(pipe.disable() == .success && m[0x39000] == 0 && m[0x15130] == 0 && m[0x44044] == 0xc0c0)

        let wide = VideoTiming(pixelKHz: 400_000, width: 2880, height: 1800, h: (8, 32, 40), v: (8, 8, 80))
        check(e.enable(wide) == .success)
        check(m[0x44004] == 1800 << 16 | 1440 && m[0x45000] == 0x8000_0000 && m[0x4e004] == 3 && m[0x150e4] == 1)
        check(each([ScanoutLayer(surface(2880, 1800))]) { e.commit($0, fence: 1) } == .success && m[0x45044] == 0xc000)
        check(e.disable() == .success && m[0x4e004] == 0)
        var huge = wide; huge.pixelKHz = 1_200_000
        check(e.enable(huge) == .unsupported)

        // A pipeline firmware left on another control path is released.
        sim.firmware()
        check(e.enable(yoga) == .success && m[0x160f4] == 0 && m[0x150f4] == 0x20)
        _ = e.disable()
        sim.stuckReset = true
        check(e.enable(yoga) == .timedOut && e.state == .off)
        sim.res.failing = ["core"]
        check(e.enable(yoga) == .fault && string(e.trace.step) == "dpu-power")
    }

    static func screen() {
        var rig = Rig()
        var small = arena(100)
        check(Screen(engine: rig.dpu.engine(), dp: rig.dp.controller(), panel: rig.panel, subsystem: rig.sub, clock: rig.clock, arena: &small) == nil)
        var s = rig.screen()
        var ordered = false
        rig.dp.onVideo = { [unowned rig] in
            ordered = rig.dpu.mdp[0x150f4] == 0x20 && rig.dpu.mdp[0x39000] == 0 && rig.panel.pins["enable"] == false
        }
        check(s.outputCount == 1 && s.isConnected(output: 0) && !s.isConnected(output: 1))
        check(s.mode(output: 0, index: 0) == yoga.mode && s.mode(output: 0, index: 1) == nil)
        check(s.setBacklight(output: 0, percent: 50) == .success)
        check(s.setMode(output: 0, DisplayOutputMode(width: 1, height: 1, refreshMilliHertz: 1)) == .unsupported)
        check(s.setMode(output: 0, yoga.mode) == .success, rendered { s.write(&$0) })
        check(ordered && s.state == .running && rig.panel.pins["enable"] == true && rig.sub.has("domain  on"))
        check(s.backlight.kind == .samsung && s.backlight.level == 511 && s.dp.bpp == 30)
        let fb = s.framebuffer!
        check(fb.width == 1920 && rig.dpu.mdp[0x24014] == UInt32(fb.buffer.device))
        check(s.setMode(output: 0, yoga.mode) == .success && s.setBacklight(output: 0, percent: 100) == .success)
        check(rig.dp.sink.dpcd[0x722] == 7 && rig.dp.sink.dpcd[0x723] == 0xff)
        check(s.setBacklight(output: 1, percent: 10) == .invalidArgument)
        let text = rendered { s.write(&$0) }
        check(text.contains("ATNA40CT03-0") && text.contains("rate=162"), text)
        s.poll()
        check(!s.linkLost)
        rig.dp.sink.set(0x202, [0, 0, 0]); rig.dp.events = 2
        s.poll()
        check(s.linkLost)
        check(s.shutdown() == .success && s.state == .off && rig.dpu.mem.live.isEmpty)
        check(Array(rig.panel.log.suffix(2)) == ["pin enable 0", "supply power off"] && rig.sub.log.last == "domain  off")
        check(rig.dp.sink.dpcd[0x720] == 0 && rig.dpu.mdp[0x39000] == 0)

        var pipe = ScanoutPipeline(engine: s)
        check(pipe.enable(yoga) == .success)
        check(each([ScanoutLayer(surface())]) { pipe.present($0) } == .success)
        _ = pipe.engine.engine.waitForFlip()
        check(pipe.poll() && pipe.disable() == .success)

        rig = Rig(); rig.dpu.firmware(); rig.dp.firmware()
        s = rig.screen()
        check(s.adopt() == .success && s.state == .adopted && s.timing == yoga)
        check(rig.dpu.mdp.writes.isEmpty && rig.panel.log.isEmpty && rig.sub.log.isEmpty && rig.dp.sink.writes.isEmpty)
        check(s.backlight.level == 1024 && s.brightness == 70)
        check(s.setMode(output: 0, yoga.mode) == .success && s.state == .adopted)
        check(s.setBacklight(output: 0, percent: 100) == .success && s.backlight.level == 2047)
        check(each([ScanoutLayer(surface())]) { s.commit($0, fence: 3) } == .success)
        _ = s.engine.waitForFlip()
        check(s.presented() == 3)
        // Hand over to a cold modeset.
        check(s.start(surface: surface()) == .success && s.state == .running && s.framebuffer == nil)
        check(rig.dpu.mdp[0x160f4] == 0 && rig.panel.has("supply power off"))
        check(s.dp.link == DisplayPortLink(rate: 270, lanes: 4))

        rig = Rig(); rig.dpu.firmware()
        s = rig.screen(samsung: true)
        check(s.adopt() == .success && string(s.trace.step) == "adopt-aux")
        check(s.setBacklight(output: 0, percent: 50) == .unsupported && s.mode(output: 0, index: 0)?.width == 1920)
        rig.panel.failing = ["enable"]
        check(s.shutdown() == .fault && s.state == .adopted && rig.dpu.mdp.writes.isEmpty)

        rig = Rig(); rig.dp.sink.edid = [UInt8](repeating: 0xff, count: 256)
        s = rig.screen(samsung: true)
        check(s.start() == .fault && s.state == .off && rig.panel.has("supply power off"))
        s.fallback = yoga
        check(s.start() == .success && s.backlight.kind == .samsung && s.dp.bpp == 24)

        rig = Rig(); rig.dp.hpd = false; rig.dp.sink.dead = true
        s = rig.screen()
        check(!s.isConnected(output: 0) && string(s.trace.step) == "panel-hpd" && rig.sub.log.last == "domain  off")
        rig = Rig(); rig.dp.noVideo = true
        s = rig.screen()
        check(s.start() == .timedOut && string(s.trace.step) == "stream-ready" && rig.dpu.mem.live.isEmpty)
        check(rig.dpu.mdp[0x150f4] == 0 && !rig.panel.has("pin enable 1"))
        rig = Rig(); rig.dpu.mem.limit = 1000
        s = rig.screen()
        check(s.start() == .exhausted && s.state == .off)
    }
}
