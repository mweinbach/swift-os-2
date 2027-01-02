import SwiftOSDriverCore

// MARK: - Helpers

func table<T>(_ a: [T]) -> UnsafeBufferPointer<T> {
    let b: UnsafeMutableBufferPointer<T> = storage(a.count)
    _ = b.initialize(from: a)
    return UnsafeBufferPointer(b)
}

func near(_ a: Int, _ b: Int, _ slack: Int = 2) -> Bool { abs(a - b) <= slack }
func has(_ s: String, _ part: String) -> Bool {
    let a = Array(s.utf8), b = Array(part.utf8)
    return a.count >= b.count && (0...(a.count - b.count)).contains { Array(a[$0..<($0 + b.count)]) == b }
}

func mode(_ w: UInt32 = 64, _ h: UInt32 = 48, bits: UInt8 = 10, lanes: UInt8 = 4) -> SensorMode {
    SensorMode(width: w, height: h, lineLength: 2000, frameLength: max(h + 100, 1000), pixelClock: 60_000_000, lanes: lanes, bits: bits)
}

/// Color index (0 red, 1 green, 2 blue) of a Bayer site.
func site(_ o: BayerOrder, _ x: Int, _ y: Int) -> Int {
    let q = (y & 1) * 2 + (x & 1)
    switch o {
    case .rggb: return q == 0 ? 0 : q == 3 ? 2 : 1
    case .grbg: return q == 1 ? 0 : q == 2 ? 2 : 1
    case .gbrg: return q == 2 ? 0 : q == 1 ? 2 : 1
    case .bggr: return q == 3 ? 0 : q == 0 ? 2 : 1
    }
}

func pack(_ s: [Int], bits: Int) -> [UInt8] {
    if bits == 8 { return s.map { UInt8($0) } }
    let group = bits == 12 ? 2 : 4, low = bits - 8, tailBytes = group * low / 8
    var out: [UInt8] = []
    out.reserveCapacity(s.count * bits / 8)
    var i = 0
    while i < s.count {
        var tail = 0
        for k in 0..<group {
            out.append(UInt8(s[i + k] >> low))
            tail |= (s[i + k] & ((1 << low) - 1)) << (k * low)
        }
        for k in 0..<tailBytes { out.append(UInt8(truncatingIfNeeded: tail >> (k * 8))) }
        i += group
    }
    return out
}

func image(_ l: ImageLayout, _ f: (Int, Int) -> Int) -> UnsafeMutableRawBufferPointer {
    let b = bytes(Int(l.bytes))
    for y in 0..<Int(l.height) {
        let row = (0..<Int(l.width)).map { f($0, y) }
        var enc: [UInt8] = []
        switch l.format {
        case .packedBayer(_, let bits): enc = pack(row, bits: Int(bits))
        default: enc = row.flatMap { le16($0) }
        }
        Bytes.part(b, y * Int(l.stride), enc.count).copyBytes(from: enc)
    }
    return b
}

func flat(_ l: ImageLayout, _ o: BayerOrder, _ c: [Int]) -> UnsafeMutableRawBufferPointer { image(l) { c[site(o, $0, $1)] } }

/// Resources still switched on according to the log.
func held(_ r: MockResources) -> [String] {
    var on: [String: Int] = [:]
    for e in r.log {
        let p = e.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 3, ["clock", "supply", "domain"].contains(p[0]) else { continue }
        if p[2] == "on" && r.failing.contains(p[1]) { continue }
        on[p[0] + " " + p[1], default: 0] += p[2] == "on" ? 1 : -1
    }
    return on.filter { $0.value > 0 }.map { $0.key }.sorted()
}

// MARK: - Simulated I2C sensor and CCI

final class SimSensor: I2CController {
    var mem = [UInt8](repeating: 0, count: 0x10000)
    var pointer = 0
    let address: UInt16
    var failAt: Int?
    var writes = 0
    init(_ id: Int = 0x560858, address: UInt16 = 0x10) { self.address = address; set(0x300a, id, 3) }
    func get(_ a: Int, _ n: Int = 1) -> Int { getBE(mem, a, n) }
    func set(_ a: Int, _ v: Int, _ n: Int = 1) { mem.replaceSubrange(a..<(a + n), with: be(UInt64(v), n)) }
    func write(_ d: [UInt8]) -> Bool {
        guard d.count >= 2 else { return false }
        pointer = getBE(d, 0, 2)
        if pointer == failAt { return false }
        for b in d.dropFirst(2) { mem[pointer & 0xffff] = b; pointer += 1; writes += 1 }
        return true
    }
    func read(_ n: Int) -> [UInt8] { (0..<n).map { _ in defer { pointer += 1 }; return mem[pointer & 0xffff] } }
    func transfer(address a: UInt16, write w: UnsafeRawBufferPointer, read r: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard a == address, w.isEmpty || write(Array(w)) else { return .fault }
        r.copyBytes(from: read(r.count))
        return .success
    }
}

final class SimCCI {
    let regs = MockRegs(0x1000)
    let m: Int
    var devices: [Int: SimSensor] = [:]
    var queues: [[UInt32]] = [[], []]
    var fifo: [UInt32] = []
    var dead = false, hang = false, badLevel = false
    var resets: [UInt32] = []
    var halts = 0
    var base: UInt64 { 0x100 + UInt64(m) * 0x100 }
    func q(_ i: Int) -> UInt64 { 0x300 + UInt64(m) * 0x200 + UInt64(i) * 0x100 }

    init(master: Int = 0) {
        m = master
        regs[0] = 0x1006_0000
        regs.onWrite = { [unowned self] o, v in self.wrote(o, v) }
        regs.onRead = { [unowned self] o in
            if o == self.base + 0x18 { return self.fifo.isEmpty ? 0 : self.fifo.removeFirst() }
            if o == self.base + 0x1c { return UInt32(self.fifo.count + (self.badLevel ? 1 : 0)) }
            for i in 0..<2 where o == self.q(i) + 4 { return UInt32(self.queues[i].count) }
            return nil
        }
    }
    func raise(_ b: UInt32) { regs[0xc0c] |= b & regs[0xc04] }
    func wrote(_ o: UInt64, _ v: UInt32) {
        switch o {
        case 0xc00: regs[0xc0c] &= ~regs[0xc08]
        case 0x4:
            resets.append(v); queues = [[], []]; fifo = []
            if !dead { raise(1 << 24) }
        case 0x34: check(v == 1 << UInt32(m)); halts += 1; raise(1 << UInt32(25 + m))
        case 0x8:
            let i = Int(v.trailingZeroBitCount) - m * 2
            check(i == 0 || i == 1)
            if !hang { run(i) }
        default:
            for i in 0..<2 where o == q(i) + 0x10 { queues[i].append(v) }
        }
    }
    func run(_ i: Int) {
        let w = queues[i]
        check(Int(regs[q(i)]) == w.count && w.count >= 2)
        queues[i] = []
        check(w[0] & 0xf == 1)
        let a = Int(w[0] >> 4) & 0x7f
        guard let d = devices[a] else { raise(1 << UInt32(27 + m * 2 + i)); return }
        let n = Int(w[1] >> 4) & 0xf
        switch w[1] & 0xf {
        case 9:
            let all = w[1...].flatMap { le(UInt64($0), 4) }
            check(w.count == (n + 4) / 4 + 2 && w.last == 0x108)
            _ = d.write(Array(all[1...n]))
            raise(0x10 << UInt32(m * 12 + i * 4))
        case 10:
            var all = [UInt8(a << 1)] + d.read(n)
            while all.count % 4 != 0 { all.append(0) }
            fifo = stride(from: 0, to: all.count, by: 4).map { UInt32(getLE(all, $0)) }
            raise(1 << UInt32(m * 12))
        default: check(false, "unknown CCI command")
        }
    }
}

// MARK: - Simulated CSID, VFE, and generator

final class SimCamSS {
    let path: CamSSPath
    let csid: MockRegs, vfe: MockRegs, wrapper = MockRegs(0x1000), tpg = MockRegs(0x1000)
    let dma: MockDMA
    let res = MockResources()
    let clock = MockClock()
    var fifo: [UInt64] = []
    var staged: [UInt64] = []
    var dead = false
    var resets = 0, produced = 0, underruns = 0
    var width = 64, height = 48, bits = 10
    var streaming: () -> Bool = { true }
    var scene: (Int, Int) -> Int = { x, y in (x * 7 + y * 13) & 0x3ff }
    var last: [UInt8] = []
    /// Rows with equal keys are identical.
    var rowKey: ((Int) -> Int)?

    var new: Bool { path.generation == .v1080 }
    var resetCmd: UInt64 { new ? 0x10c : 0x10 }
    var clearCmd: UInt64 { new ? 0x110 : 0x14 }
    var top: UInt64 { new ? 0x180 : 0x7c }
    var done: UInt64 { new ? 0x1a0 : 0x8c }
    var rxEvents: UInt64 { new ? 0x1b0 : 0x9c }
    var events: UInt64 { new ? 0x224 : 0xec }
    var doneBit: UInt32 { new ? 1 << 16 : path.lite ? 2 : 1 << 14 }
    var rx: UInt64 { new ? 0x880 : 0x200 }
    var rdi: UInt64 { new ? (path.lite ? 0x3080 : 0x5480) : 0x500 }
    var ctrl: UInt64 { rdi + (new ? 8 : 4) }
    var wm: UInt64 { new ? (path.lite ? 0xd00 : 0x2c00) : (path.lite ? 0x400 : 0x2600) }

    init(_ p: CamSSPath = CamSSGlymur.path(0)!, at base: UInt64 = 0x8000_0000) {
        path = p; dma = MockDMA(at: base)
        csid = MockRegs(p.csid.length); vfe = MockRegs(p.vfe.length)
        csid[0] = 0x6008_0000; vfe[0] = 0x6008_0001
        tpg[0] = new ? 0x2004_0000 : 0x2001_0000
        csid.onWrite = { [unowned self] o, v in
            if o == self.clearCmd {
                for r in [self.top, self.done, self.rxEvents, self.events] { self.csid[r] &= ~self.csid[r + 8]; self.csid[r + 8] = 0 }
            } else if o == self.resetCmd {
                check(v == (self.new ? 5 : 3) && self.csid[o - 4] == 0x11)
                self.resets += 1
                if !self.dead { self.raise(self.top, 1) }
            } else if self.new && o == 0x118 {
                check(v == 0x100 && !self.staged.isEmpty)
                self.fifo.append(self.staged.removeFirst())
            }
        }
        vfe.onWrite = { [unowned self] o, v in
            if o == self.wm && v == 0 { self.fifo = []; self.staged = [] }
            if o == self.wm + 4 {
                check(self.vfe[self.wm] & 1 == 1)
                if self.new { self.staged.append(UInt64(v) << 8) } else { self.fifo.append(UInt64(v)) }
                check(self.fifo.count + self.staged.count <= 2, "address queue overflow")
            }
        }
    }

    func raise(_ r: UInt64, _ b: UInt32) { csid[r] |= b & csid[r + 4] }

    var open: Bool { csid[rdi] >> 31 == 1 && csid[ctrl] == 1 && vfe[wm] & 1 == 1 }
    var generating: Bool { tpg[0] < 0x2002_0000 ? tpg[0x64] & 1 == 1 : tpg[0x1f4] == 0x10 }

    /// Emits one frame. False when nothing reaches memory.
    @discardableResult func frame() -> Bool {
        guard open else { return false }
        let route = csid[rx]
        var w = width, h = height, b = bits, f = scene
        if route & (1 << 27) != 0 {
            guard generating else { return false }
            w = Int(tpg[0x7c] >> 16); h = Int(tpg[0x7c] & 0xffff)
            b = 8 + 2 * Int(tpg[0x80] - 0x2a)
            check((csid[rdi] >> 16) & 0x3f == tpg[0x80])
            let cfg = tpg[0x84], enc = tpg[0] < 0x2001_0000 ? (cfg >> 20) & 0xf : cfg >> 28
            check(enc == tpg[0x80] - 0x29)
            let value = Int((cfg >> 4) & 0xffff)
            switch cfg & 0xf {
            case 5: f = { _, _ in value }
            case 0: f = { x, _ in x & ((1 << b) - 1) }
            default: break
            }
        } else {
            guard route >> 20 & 0xf != 0, streaming() else { return false }
        }
        if !new { check(wrapper[UInt64(path.csidID) * 4] == 0x101) }
        guard !fifo.isEmpty else { underruns += 1; return false }
        let a = fifo.removeFirst()
        let rowBytes = w * b / 8
        let pitch = new ? rowBytes : Int(vfe[wm + 0x14])
        if !new { check(vfe[wm + 0xc] == UInt32(h << 16 | pitch >> 4) && pitch >= rowBytes) }
        let out = dma.at(a, pitch * h)
        last = []
        var cache: [Int: [UInt8]] = [:]
        for y in 0..<h {
            let key = rowKey?(y)
            let row = key.flatMap { cache[$0] } ?? pack((0..<w).map { f($0, y) }, bits: b)
            if let k = key { cache[k] = row }
            Bytes.part(out, y * pitch, row.count).copyBytes(from: row)
            if y == 0 { last = row }
        }
        vfe[wm + 0x70] = UInt32(truncatingIfNeeded: a)
        produced += 1
        raise(events, 1 << 23 | 1 << 12)
        raise(done, doneBit)
        return true
    }

    typealias Capture = CamSSCapture<MockRegs, MockResources, MockClock, MockDMA>

    func capture(_ s: CamSSSource<MockRegs, MockResources, MockClock>? = nil) -> Capture {
        Capture(path: path, csid: csid, vfe: vfe, wrapper: new ? nil : wrapper,
                source: s ?? .pattern(regs: tpg, id: 1, .colorBars), resources: res, clock: clock, dma: dma)!
    }
    func buffers(_ c: Capture, _ n: Int) -> [DMABuffer] { (0..<n).map { _ in dma.allocate(bytes: c.bufferBytes, alignment: 4096)! } }
}

struct SimFabric: InterconnectController {
    var votes: [UInt32: UInt32] = [:]
    var fail: UInt32?
    mutating func vote(path: UInt32, averageKBps: UInt32, peakKBps: UInt32) -> DriverStatus {
        if path == fail && peakKBps > 0 { return .fault }
        votes[path] = peakKBps
        return .success
    }
}

/// Capture hardware reduced to memory, for exercising the wrapper alone.
final class SimRaw: CameraRawCapture {
    var layout: ImageLayout?
    var queued: [(Int, DMABuffer)] = []
    var ready: [CameraRawFrame] = []
    var seq: UInt64 = 0, polls = 0
    var failStart = false, failStop = false
    var content: UnsafeMutableRawBufferPointer?
    func configure(_ m: SensorMode, order: BayerOrder) -> DriverStatus {
        layout = ImageLayout(.packedBayer(order, bits: m.bits), m.width, m.height, alignment: 16)
        return layout == nil ? .invalidArgument : .success
    }
    func enqueue(slot: Int, _ b: DMABuffer) -> DriverStatus { queued.append((slot, b)); return .success }
    func poll() -> Int { polls += 1; return ready.count }
    func dequeue() -> CameraRawFrame? { ready.isEmpty ? nil : ready.removeFirst() }
    func start() -> DriverStatus { failStart ? .timedOut : .success }
    func stop() -> DriverStatus { if failStop { return .fault }; queued = []; ready = []; return .success }
    func emit() {
        let (s, b) = queued.removeFirst()
        if let c = content { b.cpu.copyMemory(from: UnsafeRawBufferPointer(c)) }
        ready.append(CameraRawFrame(slot: s, sequence: seq, timestamp: seq * 10, buffer: b)); seq += 1
    }
}

func pool(_ n: Int, _ size: Int) -> UnsafeBufferPointer<DMABuffer> {
    table((0..<n).map { dma(size, at: 0x9000_0000 + UInt64($0) * 0x100_0000) })
}

func xfer<B: I2CController>(_ b: inout B, _ a: UInt16, _ w: [UInt8], _ n: Int = 0) -> (DriverStatus, [UInt8]) {
    var out = [UInt8](repeating: 0, count: n)
    let s = withBytes(w) { wp in withMutableBytes(&out) { b.transfer(address: a, write: wp, read: $0) } }
    return (s, out)
}

func customSensor(lanes: UInt8 = 2) -> CameraSensorModel {
    var m = CameraSensorModel(name: "sim", idRegister: 0x300a, idWidth: 3, id: 0x123456, order: .bggr, clockHertz: 24_000_000,
                              stream: CameraField(0x100, width: 1), exposure: CameraField(0x202, width: 2),
                              frameLength: CameraField(0x340, width: 2),
                              gain: CameraGain(CameraField(0x204, width: 2), unity: 256, maximum: 4096),
                              modes: table([CameraSensorMode(mode(lanes: lanes), CameraScript(table([SensorRegister(0x3000, 0x5a), SensorRegister(0x3002, 0xbeef, 2)])))]))
    m.setup = CameraScript(table([SensorRegister(0x103, 1)]))
    return m
}

// MARK: - Tests

@main struct CameraTests {
    static func main() {
        edgeCases(); description(); cameraPMIC(); cci(); sensors(); phy()
        for i in 0..<3 { capture(CamSSGlymur.path(i)!) }
        for i in [0, 3] { capture(CamSSPath.v1080(i, csid: MMIORange(base: 0, length: 0x8000), vfe: MMIORange(base: 0, length: 0x10000))!) }
        captureErrors(); processor(); wrapper()
        pipelinePattern(); pipelineSensor(); pipelineReal()
        print("camera tests: \(checksRun) checks passed")
    }

    static func edgeCases() {
        check(ImageFormat.rgbx8888.rowBytes(.max) == .max)
        check(ImageFormat.packedBayer(.rggb, bits: 255).rowBytes(.max) == .max)
        check(ImageFormat.packedBayer(.rggb, bits: 10).rowBytes(1928) == 2410)
        check(ImageFormat.bayer(.rggb, bits: 10).rowBytes(1 << 31) == .max)
        let huge = SensorMode(width: 2, height: 2, lineLength: (1 << 20) - 1, frameLength: 100, pixelClock: 1, lanes: 1, bits: 10)
        check(huge.microseconds(lines: .max) == .max)
        var fast = huge; fast.pixelClock = 1 << 30
        check(fast.microseconds(lines: 1 << 30) == UInt64((1 << 20) - 1) * 1_000_000)
        check(mode().microseconds(lines: 300) == 10_000)
        for b: UInt8 in [8, 10, 12, 14] {
            for w: UInt32 in [2, 4, 6, 8] {
                let ok = ImageLayout(.packedBayer(.rggb, bits: b), w, 2) != nil
                check(ok == BayerUnpack.row(keep([UInt8](repeating: 0, count: 32)), bits: b, pixels: Int(w), into: storage(16)))
            }
        }
        check(ImageLayout(.gray8, 10, 2, stride: 9) == nil && ImageLayout(.gray8, 10, 2, stride: 13)?.stride == 13)

        // Without gain headroom exposure must reach its limit.
        var ae = AutoExposure(mode: mode(), maxGain: 256)!
        ae.flickerHertz = 100
        for _ in 0..<20 { _ = ae.update(ImageStatistics(luma: 50)) }
        check(ae.current == SensorExposure(lines: 992, gain: 256))
        var wide = AutoExposure(mode: mode(), maxGain: 4096)!
        wide.flickerHertz = 100
        for _ in 0..<20 { _ = wide.update(ImageStatistics(luma: 50)) }
        check(wide.current == SensorExposure(lines: 900, gain: 4096))

        let s = SimSensor()
        var bus = SensorBus(bus: s, address: 0x10)
        check(bus.write(0x4000, 0xabcd_1234, width: 4) == .success && s.get(0x4000, 4) == 0xabcd_1234)
        check(bus.write(0x4010, 0xffff, width: 1) == .success && s.get(0x4010) == 0xff && s.get(0x40ff) == 0)
        check(bus.write(0x4000, 0, width: 5) == .invalidArgument)
        check(bus.fill(0x5000, count: 21, with: 9) == .success && s.get(0x5014) == 9 && s.get(0x5015) == 0)
        check(bus.fill(0xfff0, count: 17, with: 9) == .invalidArgument)
    }

    static func description() {
        check(CamSSGlymur.path(0)!.csid.base == 0xacb_7000 && CamSSGlymur.path(0)!.vfe.base == 0xac6_2000)
        check(CamSSGlymur.path(3)!.reserved && CamSSGlymur.path(4) == nil && CamSSGlymur.path(-1) == nil)
        for i in 0..<CamSSGlymur.pathCount {
            let p = CamSSGlymur.path(i)!
            for c in string(p.clocks).split(separator: " ") { check(CamSSGlymur.clock(named: keep(String(c))) != nil, String(c)) }
            if let d = p.domain { check(CamSSGlymur.domain(Bytes.view(d)) != nil) }
        }
        check(string(CamSSGlymur.path(2)!.names.vfe) == "vfe_lite0")
        check(CamSSGlymur.phy(port: 2)!.id == 4 && CamSSGlymur.phy(port: 2)!.range.base == 0xace_c000 && CamSSGlymur.phy(port: 3) == nil)
        check(CamSSGlymur.pattern(2)!.range.base == 0xacf_8000 && CamSSGlymur.cci(1)!.range.base == 0xac1_6000)
        check(CamSSGlymur.cciPin(controller: 1, master: 1) == 235 && CamSSGlymur.cciPin(controller: 2, master: 0) == nil)
        check(CamSSGlymur.clock(named: keep("gcc_axi_hf"))!.global && CamSSGlymur.bandwidth(4) == nil)
        check(CamSSYogaCamera.model != nil && CamSSYogaCamera.supply(keep("avdd"))!.microvolts == 2_800_000)
        check(CamSSPath.v1080(5, csid: MMIORange(), vfe: MMIORange()) == nil)
    }

    static func cci() {
        typealias M = CCIMaster<MockRegs, MockResources, MockClock>
        for master in 0..<2 {
            let sim = SimCCI(master: master), dev = SimSensor(), r = MockResources()
            sim.devices[0x10] = dev
            var c = M(regs: sim.regs, resources: r, clock: MockClock(), master: master)!
            check(xfer(&c, 0x10, [1, 2]).0 == .notReady)
            check(c.start() == .success && c.ready && c.version == 0x1006_0000)
            check(held(r) == ["clock ahb", "clock cci", "domain "] && r.rates["cci"] == 37_500_000)
            check(sim.regs[sim.base] == 38 << 16 | 56 && sim.regs[sim.base + 0x10] == 0x163)
            for n in 1...9 {
                let d = (0..<n).map { UInt8(n * 10 + $0) }
                check(xfer(&c, 0x10, [0x40, 0x00] + d).0 == .success && Array(dev.mem[0x4000..<(0x4000 + n)]) == d)
            }
            let d = Array(dev.mem[0x4000..<0x400c])
            for n in 1...12 { let (s, o) = xfer(&c, 0x10, [0x40, 0x00], n); check(s == .success && o == Array(d[..<n])) }
            var bus = SensorBus(bus: c, address: 0x10)
            check(bus.read(0x300a, width: 3) == 0x560858)
            check(xfer(&c, 0x10, [UInt8](repeating: 0, count: 12)).0 == .unsupported)
            check(xfer(&c, 0x10, [], 13).0 == .unsupported && xfer(&c, 0x80, [1]).0 == .invalidArgument && xfer(&c, 0x10, []).0 == .invalidArgument)

            check(xfer(&c, 0x11, [1, 2]).0 == .fault && c.nacked && sim.halts == 1)
            check(sim.resets.last == (master == 0 ? 0x3f1 : 0x3f001) && has(rendered { c.describe(&$0) }, "nack"))
            check(xfer(&c, 0x11, [], 1).0 == .fault && c.nacked)
            check(xfer(&c, 0x10, [0x30, 0x0a], 1) == (.success, [0x56]) && !c.nacked)
            sim.badLevel = true
            check(xfer(&c, 0x10, [0x30, 0x0a], 1).0 == .fault)
            sim.badLevel = false
            sim.queues[0] = [1, 2]
            check(xfer(&c, 0x10, [0x30, 0x0a]).0 == .success)
            sim.hang = true
            check(xfer(&c, 0x10, [0x30, 0x0a]).0 == .timedOut && c.ready)
            sim.dead = true
            check(xfer(&c, 0x10, [0x30, 0x0a]).0 == .fault && !c.ready && c.step == .recover)
            c.stop()
            check(held(r).isEmpty && r.has("pins sleep on"))
        }
        let sim = SimCCI(), r = MockResources()
        check(M(regs: sim.regs, resources: r, clock: MockClock(), master: 2) == nil)
        check(M(regs: sim.regs, resources: r, clock: MockClock(), hertz: 5) == nil)
        check(M(regs: MockRegs(0x100), resources: r, clock: MockClock()) == nil)
        var c = M(regs: sim.regs, resources: r, clock: MockClock(), hertz: 1_000_000)!
        for name in ["", "default", "ahb", "cci"] {
            r.failing = [name]; r.log = []
            check(c.start() == .fault && held(r).isEmpty, name)
        }
        r.failing = []; r.log = []; sim.dead = true
        check(c.start() == .timedOut && c.step == .reset && held(r).isEmpty)
        sim.dead = false
        check(c.start() == .success && sim.regs[0x110] == 0x133)
        c.stop()
        check(c.step == .off && held(r).isEmpty)
    }

    static func sensors() {
        typealias S = CameraSensor<SimSensor, MockResources, MockClock>
        func make(_ m: CameraSensorModel, _ d: SimSensor, _ r: MockResources = MockResources()) -> S {
            S(model: m, bus: SensorBus(bus: d, address: 0x10), resources: r, clock: MockClock())!
        }
        // Every built-in mode programs the geometry it advertises.
        for (name, lanes, id) in [("ovti,ov08x40", 4, 0x560858), ("OVTI08F4", 2, 0x560858), ("ovti,ov02c10", 2, 0x560243), ("OVTI02C1", 1, 0x560243)] {
            let d = SimSensor(id)
            var s = make(CameraSensorModel.named(keep(name), lanes: lanes)!, d)
            var i = 0
            while let m = s.mode(i) {
                check(s.configure(m) == .success && Int(m.lanes) == lanes)
                check(d.get(0x3808, 2) == Int(m.width) && d.get(0x380a, 2) == Int(m.height))
                check(d.get(0x380e, 2) == Int(m.frameLength) * (m.width > 3000 ? 2 : 1))
                check(near(Int(m.milliFPS), 30_000, 500), "\(m.milliFPS)")
                i += 1
            }
            check(i > 0)
        }
        check(CameraSensorModel.named(keep("nope"), lanes: 2) == nil && CameraSensorModel.ov08x40(lanes: 1) == nil)

        let d = SimSensor(), r = MockResources()
        var s = make(.ov08x40()!, d, r)
        check(s.setStreaming(true) == .notReady && s.setExposure(SensorExposure(lines: 10, gain: 256)) == .notReady)
        check(s.configure(mode()) == .unsupported && !s.powered)
        check(s.configure(s.mode(0)!) == .success && s.order == .grbg)
        check(held(r) == ["clock ", "supply avdd", "supply dovdd", "supply dvdd"] && r.pins["reset"] == false && r.rates[""] == 19_200_000)
        check(s.setExposure(SensorExposure(lines: 1000, gain: 512)) == .success)
        check(d.get(0x3500, 3) == 1000 && d.get(0x3508, 2) == 0x200 && d.get(0x350a, 3) == 1024 << 6)
        check(s.setExposure(SensorExposure(lines: 1, gain: 256 * 31)) == .success)
        check(d.get(0x3500, 3) == 4 && d.get(0x3508, 2) == 0xf80 && d.get(0x350a, 3) == 2048 << 6)
        check(s.setExposure(SensorExposure(lines: 99999, gain: 1 << 20)) == .success && s.exposure == SensorExposure(lines: 4442, gain: s.maxGain))
        check(s.setExposure(SensorExposure(lines: 0, gain: 256)) == .invalidArgument)
        d.set(0x50c1, 0x30)
        check(s.setTestPattern(true) == .success && d.get(0x50c1) == 1 && d.get(0x5000) & 2 == 2)
        check(s.setTestPattern(false) == .success && d.get(0x50c1) == 0)
        check(s.setStreaming(true) == .success && d.get(0x100) == 1 && r.pins["privacy"] == true)
        check(s.configure(s.mode(1)!) == .busy && has(rendered { s.describe(&$0) }, "ov08x40"))
        check(s.setStreaming(false) == .success && d.get(0x100) == 0 && r.pins["privacy"] == false)
        check(s.configure(s.mode(1)!) == .success && d.get(0x5a80) == 0x75 && d.get(0x5b9f) == 0x75 && d.get(0x5ba0) == 0)
        check(s.setExposure(SensorExposure(lines: 100, gain: 256)) == .success && d.get(0x3500, 3) == 200)
        d.failAt = 0x3500
        check(s.setExposure(SensorExposure(lines: 100, gain: 256)) == .fault && s.lastError == 0x3500 && s.step == .exposure)
        d.failAt = 0x5000
        check(s.configure(s.mode(0)!) == .fault && s.lastError == 0x5000 && s.current == nil)
        s.powerOff()
        check(held(r).isEmpty && r.pins["reset"] == true)

        let c10 = SimSensor(0x560243)
        var t = make(.ov02c10()!, c10)
        check(t.setTestPattern(true) == .success && t.configure(t.mode(0)!) == .success && c10.get(0x4503) & 0x80 != 0)
        check(t.setExposure(SensorExposure(lines: 500, gain: 512)) == .success && c10.get(0x3501, 2) == 500 && c10.get(0x3508, 2) == 0x200)

        let u = SimSensor(0x123456)
        var custom = make(customSensor(), u)
        check(custom.configure(mode(lanes: 2)) == .success && u.get(0x103) == 1 && u.get(0x3000) == 0x5a && u.get(0x3002, 2) == 0xbeef)
        check(custom.setTestPattern(true) == .unsupported && custom.maxGain == 4096)

        let r2 = MockResources()
        var wrong = make(.ov08x40()!, SimSensor(0x111111), r2)
        check(wrong.powerOn() == .unsupported && wrong.lastError == 0x111111 && wrong.step == .identify && held(r2).isEmpty)
        var absent = make(.ov08x40()!, SimSensor(address: 0x36), r2)
        check(absent.powerOn() == .fault && held(r2).isEmpty)
        for n in ["default", "", "reset", "dovdd", "avdd", "dvdd"] {
            let r3 = MockResources(); r3.failing = [n]
            var f = make(.ov08x40()!, SimSensor(), r3)
            check(f.powerOn() == .fault && held(r3).isEmpty, n)
        }
        var bad = customSensor(); bad.gain.unity = 0
        check(S(model: bad, bus: SensorBus(bus: u, address: 0x10), resources: r, clock: MockClock()) == nil)
    }

    static func phy() {
        typealias P = CamSSPhy<MockRegs, MockResources, MockClock>
        // (85 ns + 7.5 ns) / 3.75 ns = 24, less 6.
        check(P.settleCount(linkHertz: 400_000_000, timerHertz: 266_666_667) == 18)
        check(P.settleCount(linkHertz: 0, timerHertz: 266_666_667) == nil && P.settleCount(linkHertz: 400_000_000, timerHertz: .max) == nil)
        let regs = MockRegs(0x2000), r = MockResources()
        regs[0x10e0] = 0x11; regs[0x10ec] = 0x22
        var p = P(regs: regs, resources: r, clock: MockClock(), id: 4, lanes: CamSSLanes(count: 2, map: 0x31, inverted: 0b101))!
        check(p.start(linkHertz: 400_000_000) == .success && p.version == 0x2200_0011)
        check(regs[0x1014] == 0x80 | 4 | 0x40 && regs[0xe24] == 4 && regs[0xc24] == 4 && regs[0x424] == 0)
        check(regs[0x008] == 18 && regs[0xe08] == 18 && regs[0xc10] == 0x52)
        check(held(r).count == 8)
        p.stop()
        check(regs[0x1014] == 0 && held(r).isEmpty)
        check(p.start(linkHertz: 3_000_000_000) == .unsupported)
        for n in ["vdda-0p9", "vdda-1p2", "mmcx", "mx", "top", "core", "timer", "ahb"] {
            r.failing = [n]; r.log = []
            check(p.start(linkHertz: 400_000_000) == .fault && held(r).isEmpty, n)
        }
        check(P(regs: regs, resources: r, clock: MockClock(), id: 0, lanes: CamSSLanes(count: 2, map: 0x11)) == nil)
        check(P(regs: regs, resources: r, clock: MockClock(), id: 0, lanes: CamSSLanes(count: 5)) == nil)
    }

    static func capture(_ path: CamSSPath) {
        let sim = SimCamSS(path, at: path.generation == .v1080 ? 0x12_8000_0000 : 0x8000_0000)
        var c = sim.capture()
        check(c.start() == .notReady && c.enqueue(slot: 0, dma(4096)) == .notReady)
        check(c.configure(mode(68, 48), order: .rggb) == .success)
        let l = c.layout!
        check(l.stride == (sim.new ? 85 : 96))
        check(c.start() == .notReady)
        let b = sim.buffers(c, 4)
        check(c.enqueue(slot: 0, dma(16)) == .invalidArgument && c.enqueue(slot: 0, b[0].slice(4, 16)!) == .invalidArgument)
        for i in 0..<4 { check(c.enqueue(slot: i, b[i]) == .success) }
        check(c.enqueue(slot: 0, b[1]) == .invalidArgument && c.enqueue(slot: 9, b[1]) == .invalidArgument)
        check(c.start() == .success && c.step == .streaming && sim.fifo == [b[0].device, b[1].device])
        check(sim.csid[sim.rx] == 3 | 0x3210 << 4 | 1 << 27 | 2 << 28)
        check(sim.res.has("domain top on") && (path.domain == nil || sim.res.has("domain \(string(path.domain!)) on")))
        check(sim.res.has(sim.new ? "clock csiphy_rx on" : "clock csid_csiphy_rx on"))
        check(c.configure(mode(), order: .rggb) == .busy && c.dequeue() == nil)

        for i in 0..<10 {
            check(sim.frame() && c.poll() == 1)
            let f = c.dequeue()!
            check(f.sequence == UInt64(i) && f.slot == i % 4 && f.timestamp > 0)
            check(Array(f.buffer.cpu[..<sim.last.count]) == sim.last)
            check(c.enqueue(slot: f.slot, f.buffer) == .success)
        }
        check(c.frames == 10 && c.dropped == 0 && sim.underruns == 0)
        if !sim.new { check(sim.csid[0x18] == 0x10_0010) }

        // Two completions between polls.
        check(sim.frame() && sim.frame() && c.poll() == 2 && c.rearms == 1 && sim.fifo.count == 2)
        let f1 = c.dequeue()!, f2 = c.dequeue()!
        check(f1.sequence == 10 && f2.sequence == 11)

        // Nobody collects: the newest frame survives and capture continues.
        check(c.enqueue(slot: f2.slot, f2.buffer) == .success)
        for _ in 0..<6 { check(sim.frame()); c.poll() }
        check(c.dropped > 0)
        var newest: CameraRawFrame?
        var got: [CameraRawFrame] = []
        while let f = c.dequeue() { newest = f; got.append(f) }
        check(newest!.sequence == 18)

        // Starved of buffers, the path pauses and resumes.
        while sim.frame() { if let f = c.dequeue() { got.append(f) } }
        while let f = c.dequeue() { got.append(f) }
        check(c.step == .paused && !sim.open && sim.underruns == 0)
        check(Set(got.map { $0.slot } + [f1.slot]).count == 4)
        check(c.enqueue(slot: f1.slot, f1.buffer) == .success && c.step == .streaming)
        check(c.enqueue(slot: got[0].slot, got[0].buffer) == .success && sim.fifo.count == 2)
        check(sim.frame() && c.dequeue()!.slot == f1.slot)
        check(has(rendered { c.describe(&$0) }, "frames"))
        check(c.stop() == .success && c.step == .off && !sim.open && !sim.generating && held(sim.res).isEmpty)
        check(c.dequeue() == nil)

        check(c.allocateBuffers(3) == .success)
        for _ in 0..<2 {
            check(c.start() == .success && sim.frame() && c.dequeue()!.sequence == 0 && c.stop() == .success)
        }
        c.releaseBuffers()
        check(sim.dma.live.count == 4)
    }

    static func captureErrors() {
        typealias C = SimCamSS.Capture
        let sim = SimCamSS()
        let src = CamSSSource<MockRegs, MockResources, MockClock>.pattern(regs: sim.tpg, id: 0, .constant)
        check(C(path: CamSSGlymur.path(3)!, csid: sim.csid, vfe: sim.vfe, wrapper: sim.wrapper, source: src, resources: sim.res, clock: sim.clock, dma: sim.dma) == nil)
        check(C(path: sim.path, csid: sim.csid, vfe: sim.vfe, wrapper: nil, source: src, resources: sim.res, clock: sim.clock, dma: sim.dma) == nil)
        check(C(path: sim.path, csid: sim.csid, vfe: MockRegs(0x1000), wrapper: sim.wrapper, source: src, resources: sim.res, clock: sim.clock, dma: sim.dma) == nil)
        var c = sim.capture(src)
        check(c.configure(mode(8, 8), order: .rggb) == .invalidArgument && c.configure(mode(66, 8), order: .rggb) == .invalidArgument)
        check(c.configure(mode(bits: 14), order: .rggb) == .unsupported && c.configure(mode(bits: 9), order: .rggb) == .invalidArgument)
        var fast = mode(); fast.pixelClock = 3_000_000_000
        check(c.configure(fast, order: .rggb) == .success && c.coreHertz == 594_000_000)
        fast.pixelClock = 8_000_000_000
        check(c.configure(fast, order: .rggb) == .unsupported)
        check(c.configure(mode(), order: .rggb) == .success)
        check(c.enqueue(slot: 0, dma(8192, at: 1 << 32)) == .invalidArgument)
        sim.dma.limit = 5000
        check(c.allocateBuffers(3) == .exhausted && sim.dma.live.isEmpty)
        sim.dma.limit = .max
        check(c.allocateBuffers(3) == .success)

        for n in ["top", "ife0", "camnoc_rt_axi", "vfe0", "csid_csiphy_rx"] {
            sim.res.failing = [n]; sim.res.log = []
            check(c.start() == .fault && held(sim.res).isEmpty, n)
        }
        check(c.step == .clock && c.lastError == 10)
        sim.res.failing = []; sim.res.log = []
        sim.dead = true
        check(c.start() == .timedOut && c.step == .reset && held(sim.res).isEmpty)
        sim.dead = false; sim.tpg[0] = 0x1000_0000
        check(c.start() == .unsupported && c.lastError == 0x1000_0000 && c.step == .source && !sim.open && held(sim.res).isEmpty)

        let fabric = UnsafeMutablePointer<SimFabric>.allocate(capacity: 1)
        fabric.initialize(to: SimFabric(fail: 3))
        c.interconnect = CamSSInterconnect(fabric, ahb: 1, hf: 2, sf: 3, icp: 4)
        check(c.start() == .fault && fabric.pointee.votes.values.allSatisfy { $0 == 0 } && held(sim.res).isEmpty)
        fabric.pointee.fail = nil
        sim.tpg[0] = 0x2000_0000
        c.patternValue = 0x155; c.holdAddress = true
        check(c.start() == .success && fabric.pointee.votes[1] == 300_000 && fabric.pointee.votes[4] == 2_097_152)
        check(sim.vfe[sim.wm + 8] == 0 && sim.tpg[0x84] == 5 | 0x155 << 4 | 2 << 20)
        sim.csid[0x240] = 77; sim.csid[0x248] = 3; sim.vfe[0xc68] = 0x40
        sim.raise(sim.events, 1 << 13)
        check(sim.frame())
        let f = c.dequeue()!
        check(f.buffer.cpu[0] == 0x55 && f.buffer.cpu[4] == 0x55)
        check(c.pathErrors == 1 && c.lastError == 1 << 13 && c.busErrors == 0x40 && UInt64(c.lastAddress) == f.buffer.device)
        // A reset that hangs while re-arming faults the stream.
        sim.dead = true
        check(sim.frame() && sim.frame())
        c.poll()
        check(c.step == .faulted && !sim.generating)
        check(c.stop() == .success && c.packets == 77 && c.crcErrors == 3 && held(sim.res).isEmpty)
        check(fabric.pointee.votes.values.allSatisfy { $0 == 0 })

        // A PHY that fails to start unwinds the whole path.
        let pr = MockResources(); pr.failing = ["mx"]
        let p = CamSSPhy(regs: MockRegs(0x2000), resources: pr, clock: sim.clock, id: 0, lanes: CamSSLanes(count: 2))!
        sim.dead = false
        var d = sim.capture(.phy(p, linkHertz: 0))
        check(d.configure(mode(), order: .rggb) == .unsupported)
        check(d.configure(mode(lanes: 2), order: .rggb) == .success && d.allocateBuffers(2) == .success)
        check(d.start() == .fault && d.lastError == 3 && held(pr).isEmpty && held(sim.res).isEmpty && !sim.open)
    }

    static func run(_ p: inout ISPProcessor, _ src: UnsafeMutableRawBufferPointer) -> (ImageStatistics, UnsafeMutableRawBufferPointer) {
        let out = bytes(Int(p.output!.bytes))
        return (p.process(Bytes.frozen(src), into: out)!, out)
    }
    static func rgb(_ b: UnsafeMutableRawBufferPointer, _ l: ImageLayout, _ x: Int, _ y: Int) -> [Int] {
        (0..<3).map { Int(b[y * Int(l.stride) + x * 4 + $0]) }
    }

    static func processor() {
        var a = arena(ISPProcessor.scratchBytes(width: 256))
        var p = ISPProcessor(arena: &a, maxWidth: 256)!
        var tiny = arena(100)
        check(ISPProcessor(arena: &tiny) == nil && p.process(keep([1]), into: bytes(4)) == nil)
        var s = ISPSettings(); s.blackLevel = 0
        check(p.apply(s) == .success)
        p.setGamma(.linear)

        // Every depth, packing, and Bayer order, including borders and downscales.
        for o in [BayerOrder.rggb, .grbg, .gbrg, .bggr] {
            for (bits, packed) in [(8, true), (10, true), (12, true), (14, true), (10, false), (16, false)] {
                let f: ImageFormat = packed ? .packedBayer(o, bits: UInt8(bits)) : .bayer(o, bits: UInt8(bits))
                let i = ImageLayout(f, 64, 48, alignment: 16)!
                let src = flat(i, o, [200, 120, 40].map { $0 << (bits - 8) })
                for k: UInt32 in [1, 2, 3, 4] {
                    let out = ImageLayout(.rgbx8888, 60 / k & ~1, 48 / k & ~1)!
                    check(p.configure(input: i, output: out) == .success && p.scale == Int(k))
                    let (st, b) = run(&p, src)
                    for (x, y) in [(0, 0), (1, 0), (0, 1), (Int(out.width) - 1, Int(out.height) - 1), (Int(out.width) / 2, 5)] {
                        let c = rgb(b, out, x, y)
                        check(near(c[0], 200, 1) && near(c[1], 120, 1) && near(c[2], 40, 1), "\(o) \(bits) \(k): \(c)")
                    }
                    check(near(Int(st.red), 800, 3) && near(Int(st.green), 480, 3) && near(Int(st.blue), 160, 3), "\(o) \(bits) \(k) \(st)")
                }
            }
        }

        let i = ImageLayout(.packedBayer(.rggb, bits: 10), 64, 48, alignment: 16)!
        let o = ImageLayout(.rgbx8888, 64, 48)!
        check(p.configure(input: i, output: o) == .success)
        check(p.process(keep([0, 1]), into: bytes(Int(o.bytes))) == nil && p.process(Bytes.frozen(bytes(Int(i.bytes))), into: bytes(8)) == nil)

        // Black level and white balance.
        s.blackLevel = 64; s.balance = WhiteBalance(red: 2048, blue: 512)
        check(p.apply(s) == .success)
        var (st, b) = run(&p, flat(i, .rggb, [64 + 120, 64 + 240, 64 + 480]))
        check(near(Int(st.red), 256) && near(Int(st.green), 256) && near(Int(st.blue), 256) && near(Int(st.luma), 256))
        check(rgb(b, o, 10, 10).allSatisfy { near($0, 64, 1) })
        (st, b) = run(&p, flat(i, .rggb, [30, 60, 64]))
        check(st.luma == 0 && st.green == 0 && rgb(b, o, 3, 3) == [0, 0, 0])
        (st, _) = run(&p, flat(i, .rggb, [1023, 1023, 1023]))
        check(st.red == 0 && st.green == 0 && st.luma > 900)

        // Gamma and color matrix.
        s.blackLevel = 0; s.balance = WhiteBalance()
        _ = p.apply(s); p.setGamma(.srgb)
        (st, b) = run(&p, flat(i, .rggb, [512, 512, 512]))
        check(near(rgb(b, o, 8, 8)[0], 188, 1) && near(Int(st.luma), 752, 3))
        p.setGamma(.linear)
        check(p.setMatrix(ISPColorMatrix(0, 0, 1024, 0, 1024, 0, 1024, 0, 0)) == .success)
        check(p.setMatrix(ISPColorMatrix(.max, 0, 0, 0, 0, 0, 0, 0, 0)) == .invalidArgument)
        (_, b) = run(&p, flat(i, .rggb, [800, 400, 200]))
        var c = rgb(b, o, 8, 8)
        check(near(c[0], 50, 1) && near(c[2], 200, 1))
        _ = p.setMatrix(.typical)
        (_, b) = run(&p, flat(i, .rggb, [512, 512, 512]))
        check(rgb(b, o, 8, 8).allSatisfy { near($0, 128, 1) })
        _ = p.setMatrix(.identity)

        // Demosaic follows an edge.
        let edge = image(i) { x, _ in x < 32 ? 0 : 800 }
        (_, b) = run(&p, edge)
        check(rgb(b, o, 20, 20) == [0, 0, 0] && near(rgb(b, o, 44, 20)[1], 200, 1))
        let ramp = image(i) { x, _ in x * 8 }
        (_, b) = run(&p, ramp)
        c = rgb(b, o, 21, 20)
        check(c.allSatisfy { near($0, 42, 2) }, "\(c)")

        // Filters.
        let spike = image(i) { x, y in x == 20 && y == 20 ? 560 : 512 }
        s.denoise = 255; _ = p.apply(s)
        (_, b) = run(&p, spike); check(near(rgb(b, o, 20, 20)[0], 128, 1))
        s.denoise = 0; s.sharpen = 255; _ = p.apply(s)
        (_, b) = run(&p, spike); check(rgb(b, o, 20, 20)[0] > 148)
        s.sharpen = 0; _ = p.apply(s)

        // Output encodings with BT.601 limited-range references.
        for (col, yuv) in [([1023, 1023, 1023], [235, 128, 128]), ([0, 0, 0], [16, 128, 128]), ([1023, 0, 0], [81, 90, 240]), ([0, 0, 1023], [41, 240, 110])] {
            let src = flat(i, .rggb, col)
            let nv = ImageLayout(.nv12, 64, 48)!
            _ = p.configure(input: i, output: nv)
            (_, b) = run(&p, src)
            let uv = Int(nv.planeBytes) + 5 * Int(nv.stride) + 10
            check(near(Int(b[700]), yuv[0]) && near(Int(b[uv]), yuv[1]) && near(Int(b[uv + 1]), yuv[2]), "\(b[700]) \(b[uv]) \(b[uv + 1])")
            _ = p.configure(input: i, output: ImageLayout(.yuyv, 64, 48)!)
            (_, b) = run(&p, src)
            check(near(Int(b[1288]), yuv[0]) && near(Int(b[1289]), yuv[1]) && near(Int(b[1290]), yuv[0]) && near(Int(b[1291]), yuv[2]))
        }
        _ = p.configure(input: i, output: ImageLayout(.gray8, 64, 48)!)
        (_, b) = run(&p, flat(i, .rggb, [512, 512, 512]))
        check(near(Int(b[100]), 128, 1))

        // Raw outputs are centered crops.
        let coded = image(i) { x, y in (x + y * 16) & 0x3ff }
        let rawOut = ImageLayout(.bayer(.rggb, bits: 10), 32, 24)!
        check(p.configure(input: i, output: rawOut) == .success)
        (_, b) = run(&p, coded)
        check(getLE(array(b), 0, 2) == 16 + 12 * 16 && getLE(array(b), Int(rawOut.stride) * 23 + 62, 2) == 47 + 35 * 16)
        let packedOut = ImageLayout(.packedBayer(.rggb, bits: 10), 32, 24)!
        check(p.configure(input: i, output: packedOut) == .success)
        (_, b) = run(&p, coded)
        check(Array(b[..<40]) == pack((16..<48).map { $0 + 12 * 16 }, bits: 10))

        // Rejections and extremes.
        check(p.configure(input: o, output: o) == .unsupported)
        check(p.configure(input: i, output: ImageLayout(.nv12, 128, 48)!) == .unsupported)
        check(p.configure(input: i, output: ImageLayout(.bayer(.bggr, bits: 10), 64, 48)!) == .unsupported)
        check(p.configure(input: ImageLayout(.packedBayer(.rggb, bits: 10), 512, 48)!, output: o) == .unsupported)
        var bad = ISPSettings(); bad.blackLevel = 1024
        check(p.apply(bad) == .invalidArgument)
        bad.blackLevel = 1023; bad.balance = WhiteBalance(red: 16384, green: 16384, blue: 16384)
        check(p.apply(bad) == .success && p.configure(input: i, output: o) == .success)
        _ = p.setMatrix(ISPColorMatrix(16384, 16384, 16384, -16384, -16384, -16384, 16384, 16384, 16384))
        (_, b) = run(&p, flat(i, .rggb, [1023, 1023, 1023]))
        check(rgb(b, o, 5, 5)[1] == 0)
        let small = ImageLayout(.bayer(.grbg, bits: 8), 4, 4)!
        _ = p.setMatrix(.identity); _ = p.apply(ISPSettings())
        check(p.configure(input: small, output: ImageLayout(.nv12, 2, 2)!) == .success)
        _ = run(&p, image(small) { _, _ in 0xffff })
        check(p.configure(input: small, output: ImageLayout(.nv12, 4, 4)!) == .success)
        _ = run(&p, image(small) { _, _ in 100 })
    }

    static func wrapper() {
        var a = arena()
        let raw = SimRaw(), mem = MockDMA()
        check(ISPCamera(capture: raw, dma: mem, arena: &a, rawBuffers: 1) == nil)
        var cam = ISPCamera(capture: raw, dma: mem, arena: &a, maxWidth: 128, rawBuffers: 3)!
        let out = ImageLayout(.nv12, 64, 128)!, m = mode(64, 128)
        let o0 = dma(Int(out.bytes)), o1 = dma(Int(out.bytes))
        check(cam.start() == .notReady && cam.enqueue(slot: 0, o0) == .notReady)
        mem.limit = 12000
        check(cam.configure(input: m, order: .rggb, output: out) == .exhausted && mem.live.isEmpty)
        mem.limit = .max
        check(cam.configure(input: m, order: .rggb, output: out) == .success && mem.live.count == 3)
        let before = Set(mem.live.keys)
        check(cam.configure(input: m, order: .rggb, output: out) == .success && Set(mem.live.keys) == before)
        raw.content = flat(raw.layout!, .rggb, [300, 300, 300])
        check(cam.enqueue(slot: 0, o0) == .success && cam.enqueue(slot: 0, o1) == .invalidArgument)
        check(cam.enqueue(slot: 16, o1) == .invalidArgument && cam.enqueue(slot: 1, dma(10)) == .invalidArgument)
        raw.failStart = true
        check(cam.start() == .timedOut && cam.status == .timedOut && raw.queued.isEmpty)
        raw.failStart = false
        check(cam.start() == .success && raw.queued.count == 3)
        check(cam.configure(input: m, order: .rggb, output: out) == .busy && cam.dequeue() == nil)
        raw.emit(); raw.emit()
        let f = cam.dequeue()!
        check(f.slot == 0 && f.sequence == 1 && f.timestamp == 10 && raw.queued.count == 3 && raw.polls >= 4)
        raw.emit()
        check(cam.dequeue() == nil && raw.ready.count == 1)
        check(cam.enqueue(slot: 5, o1) == .success && cam.dequeue()!.slot == 5 && cam.processed == 2)
        raw.failStop = true
        cam.release()
        check(cam.stop() == .fault && mem.live.count == 3)
        raw.failStop = false
        check(cam.enqueue(slot: 2, o0) == .success && cam.stop() == .success && cam.enqueue(slot: 2, o0) == .success)
        cam.release()
        check(mem.live.isEmpty)
    }

    static let bars = [[700, 100, 100], [100, 700, 100], [100, 100, 700], [500, 500, 500]]

    static func pipelinePattern() {
        let sim = SimCamSS()
        sim.scene = { x, y in bars[x / 32][site(.rggb, x, y)] }
        var a = arena()
        let isp = ISPCamera(capture: sim.capture(), dma: sim.dma, arena: &a, maxWidth: 128)!
        var cam = CameraPipeline(sensor: CamSSPatternSensor(width: 128, height: 64), isp: isp, buffers: pool(3, 128 * 64 * 4))!
        cam.autoControl = false; cam.format = .rgbx8888
        var s = ISPSettings(); s.blackLevel = 0
        check(cam.setSettings(s) == .success && cam.configure(width: 128, height: 64, framesPerSecond: 30) == .success)
        cam.isp.processor.setGamma(.linear)
        check(cam.start() == .success && cam.acquire() == nil)
        let l = cam.layout!
        for n in 0..<6 {
            check(sim.frame())
            let (f, b) = cam.acquire()!
            check(f.sequence == UInt64(n))
            for k in 0..<4 {
                let c = rgb(b.cpu, l, k * 32 + 16, 30)
                check((0..<3).allSatisfy { near(c[$0], bars[k][$0] / 4, 1) }, "\(c)")
            }
            check(cam.release(f.slot) == .success)
        }
        check(cam.dropped == 0)
        cam.setShutter(closed: true)
        check(!sim.open && cam.acquire() == nil && cam.start() == .denied)
        cam.setShutter(closed: false)
        cam.format = .nv12
        check(cam.configure(width: 64, height: 32, framesPerSecond: 30) == .success && cam.start() == .success)
        check(sim.frame())
        let out = bytes(Int(cam.layout!.bytes))
        check(cam.dequeueFrame(into: out) == out.count && out[8] > 16)
        check(cam.stop() == .success && held(sim.res).isEmpty)
        cam.isp.release()
        check(sim.dma.live.isEmpty)
    }

    /// Sensor on CCI, through the PHY and capture path, with auto exposure
    /// and white balance closing the loop.
    static func pipelineSensor() {
        let sim = SimCamSS(), bus = SimCCI(master: 1), dev = SimSensor(0x123456)
        bus.devices[0x10] = dev
        var cci = CCIMaster(regs: bus.regs, resources: MockResources(), clock: sim.clock, master: 1)!
        check(cci.start() == .success)
        let sr = MockResources(), pr = MockResources(), phyRegs = MockRegs(0x2000)
        let sensor = CameraSensor(model: customSensor(), bus: SensorBus(bus: cci, address: 0x10), resources: sr, clock: sim.clock)!
        sim.streaming = { dev.get(0x100) == 1 && phyRegs[0x1014] != 0 }
        sim.scene = { x, y in
            let light = [50, 100, 70][site(.bggr, x, y)]
            return min(64 + light * dev.get(0x202, 2) / 500 * dev.get(0x204, 2) / 256 / 3, 1023)
        }
        let phy = CamSSPhy(regs: phyRegs, resources: pr, clock: sim.clock, id: 4, lanes: CamSSLanes(count: 2))!
        var a = arena()
        let isp = ISPCamera(capture: sim.capture(.phy(phy, linkHertz: 0)), dma: sim.dma, arena: &a, maxWidth: 64)!
        var cam = CameraPipeline(sensor: sensor, isp: isp, buffers: pool(2, 8192))!
        check(cam.configure(width: 64, height: 48, framesPerSecond: 30) == .success && cam.start() == .success)
        check(sim.csid[0x200] == 1 | 0x10 << 4 | 5 << 20, String(sim.csid[0x200], radix: 16))
        var st = ImageStatistics(luma: 0)
        for _ in 0..<40 {
            check(sim.frame())
            let (f, _) = cam.acquire()!
            st = f.statistics
            _ = cam.release(f.slot)
        }
        check(near(Int(st.luma), 460, 30), "luma \(st.luma)")
        check(near(Int(st.red), Int(st.green), Int(st.green) / 10) && near(Int(st.blue), Int(st.green), Int(st.green) / 10), "\(st)")
        check(cam.settings.balance.red > 1700 && dev.get(0x204, 2) > 256)
        cam.setExposureTarget(200); cam.setFlicker(hertz: 120)
        for _ in 0..<20 { sim.frame(); let (f, _) = cam.acquire()!; st = f.statistics; _ = cam.release(f.slot) }
        check(near(Int(st.luma), 200, 20), "luma \(st.luma)")
        check(cam.stop() == .success && dev.get(0x100) == 0 && held(pr).isEmpty && held(sim.res).isEmpty)
        cam.sensor.powerOff()
        check(held(sr).isEmpty)
    }

    static func cameraPMIC() {
        let dev = SimSensor(address: 9)
        dev.set(0x4004, 0x04a0, 2)
        var p = PM8010(compatible: keep("qcom,pm8010-i2c"), bus: dev, address: 8)!
        check(PM8010(compatible: keep("qcom,other"), bus: dev, address: 8) == nil)
        check(p.probe() == .success && p.identity == 0x04a0)
        for (name, ldo, mv) in [("avdd", 7, 2800), ("dovdd", 4, 1800), ("dvdd", 2, 1104)] {
            let s = CamSSYogaCamera.supply(keep(name))!
            check(Int(s.ldo) == ldo)
            check(p.setVoltage(regulator: UInt32(ldo), minimumMicrovolts: s.microvolts, maximumMicrovolts: s.microvolts) == .success)
            check(getLE(dev.mem, 0x3f40 + ldo * 0x100, 2) == mv && p.voltage(regulator: UInt32(ldo)) == s.microvolts)
            check(p.setEnabled(regulator: UInt32(ldo), true) == .success && p.isEnabled(regulator: UInt32(ldo)) == true)
            check(dev.get(0x3f45 + ldo * 0x100) == 7 && dev.get(0x3f46 + ldo * 0x100) == 0x80)
            check(p.setEnabled(regulator: UInt32(ldo), false) == .success && p.isEnabled(regulator: UInt32(ldo)) == false)
        }
        check(p.setVoltage(regulator: 2, minimumMicrovolts: 1_600_000, maximumMicrovolts: 1_700_000) == .invalidArgument)
        check(p.setVoltage(regulator: 3, minimumMicrovolts: 2_300_000, maximumMicrovolts: 2_500_000) == .invalidArgument)
        check(PM8010<SimSensor>.round(.pm8010, 3, 2_300_000) == 2_608_000)
        check(PM8010<SimSensor>.round(.pm8010, 3, 3_250_000) == 3_312_000)
        check(PM8010<SimSensor>.round(.pm8008, 3, 3_250_000) == 3_256_000)
        check(p.setEnabled(regulator: 8, true) == .invalidArgument && p.voltage(regulator: 0) == nil)
        var absent = PM8010(bus: dev, address: 0x20)
        check(absent.probe() == .fault)
    }

    /// The Yoga's reported wiring with its real sensor geometry.
    static func pipelineReal() {
        let sim = SimCamSS(CamSSGlymur.path(2)!), bus = SimCCI(master: CamSSYogaCamera.cciMaster)
        let dev = SimSensor(address: CamSSYogaCamera.address)
        bus.devices[Int(CamSSYogaCamera.address)] = dev
        var cci = CCIMaster(regs: bus.regs, resources: MockResources(), clock: sim.clock, master: CamSSYogaCamera.cciMaster)!
        check(cci.start() == .success)
        let sensor = CameraSensor(model: CamSSYogaCamera.model!, bus: SensorBus(bus: cci, address: CamSSYogaCamera.address),
                                  resources: MockResources(), clock: sim.clock)!
        sim.width = 1928; sim.height = 1208
        sim.streaming = { dev.get(0x100) == 1 }
        sim.rowKey = { ($0 < 604 ? 0 : 2) + ($0 & 1) }
        sim.scene = { x, y in (y < 604 ? [800, 100, 100] : [100, 100, 800])[site(.grbg, x, y)] }
        let blk = CamSSGlymur.phy(port: CamSSYogaCamera.port)!
        let phy = CamSSPhy(regs: MockRegs(blk.range.length), resources: MockResources(), clock: sim.clock, id: blk.id)!
        var a = arena()
        let isp = ISPCamera(capture: sim.capture(.phy(phy, linkHertz: CamSSYogaCamera.linkHertz)), dma: sim.dma, arena: &a, rawBuffers: 3)!
        var cam = CameraPipeline(sensor: sensor, isp: isp, buffers: pool(2, 240 * 150 * 4 + 65536))!
        cam.format = .rgbx8888; cam.autoControl = false
        check(cam.configure(width: 240, height: 150, framesPerSecond: 30) == .success && cam.start() == .success)
        check(sim.frame())
        let (_, b) = cam.acquire()!
        let up = rgb(b.cpu, cam.layout!, 120, 30), down = rgb(b.cpu, cam.layout!, 120, 120)
        check(up[0] > 200 && up[2] < 100 && down[2] > 200 && down[0] < 100, "\(up) \(down)")
        check(cam.stop() == .success)
    }
}
