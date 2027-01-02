public enum CamSSPattern: UInt8 { case incrementing = 0, alternating = 1, random = 4, constant = 5, colorBars = 8 }

/// What feeds a CSID.
public enum CamSSSource<R: RegisterAccess, Res: DeviceResources, C: DriverClock> {
    /// Built-in test pattern generator `id` (0-2).
    case pattern(regs: R, id: UInt8, CamSSPattern)
    /// A sensor behind a PHY. `linkHertz` 0 derives the rate from the mode.
    case phy(CamSSPhy<R, Res, C>, linkHertz: UInt64)
}

public enum CamSSStep: UInt8 { case off, power, clock, reset, route, source, streaming, paused, faulted }

/// Register offsets of one generation, for raw dump channel 0.
struct CamSSMap {
    var resetConfig: UInt64, resetCommand: UInt64, resetValue: UInt32
    var clear: UInt64, top: UInt64, done: UInt64, doneBit: UInt32, topMask: UInt32
    var rxEvents: UInt64, events: UInt64, errors: UInt32
    var rx: UInt64, path: UInt64, control: UInt64, config1: UInt64
    var bus: UInt64, client: UInt64, shift: UInt32

    init(_ p: CamSSPath) {
        if p.generation == .v680 {
            resetConfig = 0xc; resetCommand = 0x10; resetValue = 3
            clear = 0x14; top = 0x7c; done = 0x8c; doneBit = p.lite ? 2 : 1 << 14; topMask = ~0
            rxEvents = 0x9c; events = 0xec; errors = 0x3f0c_6004
            rx = 0x200; path = 0x500; control = 0x504; config1 = 0x510
            bus = p.lite ? 0x200 : 0xc00; client = p.lite ? 0x400 : 0x2600; shift = 0
        } else {
            resetConfig = 0x108; resetCommand = 0x10c; resetValue = 5
            clear = 0x110; top = 0x180; done = 0x1a0; doneBit = 1 << 16; topMask = 9
            rxEvents = 0x1b0; events = 0x224; errors = 0
            rx = 0x880; path = p.lite ? 0x3080 : 0x5480; control = path + 8; config1 = path + 0x14
            bus = p.lite ? 0x800 : 0x1000; client = bus + (p.lite ? 0x500 : 0x1c00); shift = 8
        }
    }
}

/// A FIFO of indices into the frame table.
struct CamSSQueue {
    var items = [8 of UInt8](repeating: 0)
    var head = 0, count = 0
    func at(_ i: Int) -> Int? { i >= 0 && i < count ? Int(items[(head + i) & 7]) : nil }
    mutating func push(_ f: Int) { if count < 8 { items[(head + count) & 7] = UInt8(truncatingIfNeeded: f); count += 1 } }
    mutating func pop() -> Int? {
        guard let f = at(0) else { return nil }
        head = (head + 1) & 7; count -= 1
        return f
    }
    mutating func removeAll() { head = 0; count = 0 }
}

/// Raw Bayer capture through one CSID and VFE pair of the Qualcomm camera
/// subsystem. Frames land in memory in CSI-2 packed form.
///
/// The write master holds two buffer addresses, so `poll` should run at
/// least once per frame. When both complete between polls the path is
/// re-armed. Status bits are unmasked so that they latch; keep the CSID
/// interrupt masked at the GIC or call `poll` from its handler.
public struct CamSSCapture<R: RegisterAccess, Res: DeviceResources, C: DriverClock, D: DeviceDMA>: CameraRawCapture {
    public static var capacity: Int { 8 }

    public let path: CamSSPath
    let map: CamSSMap
    var csid: R, vfe: R, wrapper: R?
    public var source: CamSSSource<R, Res, C>
    public var resources: Res
    var clock: C
    public var dma: D
    public var interconnect: CamSSInterconnect?
    /// Virtual channel carrying the image.
    public var channel: UInt8 = 0
    /// Value emitted by the `.constant` pattern.
    public var patternValue: UInt16 = 0xbe
    /// Programs a zero frame increment so that a write master left without
    /// addresses rewrites its last buffer instead of the memory after it.
    public var holdAddress = false
    /// Receives each `CamSSStep` entered, and 0x80 + n before the first
    /// access to the decoder, front end, routing block, and source.
    public var progress: DriverProgress?

    public private(set) var layout: ImageLayout?
    public private(set) var step = CamSSStep.off {
        didSet { if !running { progress?(step.rawValue, 0) } }
    }
    public private(set) var status = DriverStatus.success
    /// Raw status, or the index of the clock that failed.
    public private(set) var lastError: UInt32 = 0
    public private(set) var csidVersion: UInt32 = 0, vfeVersion: UInt32 = 0, sourceVersion: UInt32 = 0
    public private(set) var coreHertz: UInt64 = 0
    public private(set) var frames: UInt64 = 0, dropped: UInt64 = 0, rearms: UInt64 = 0
    public private(set) var packets: UInt32 = 0, crcErrors: UInt32 = 0, eccErrors: UInt32 = 0
    public private(set) var pathErrors: UInt32 = 0, busErrors: UInt32 = 0, lastAddress: UInt32 = 0

    var mode: SensorMode?
    var clocks = CamSSClocks()
    var power = 0
    var extraClock = false
    var running = false
    var table = [8 of CameraRawFrame?](repeating: nil)
    var pending = CamSSQueue(), active = CamSSQueue(), done = CamSSQueue()
    /// Buffers from `allocateBuffers` occupy the first `owned` entries.
    var owned = 0
    var sequence: UInt64 = 0
    var updatePending = false

    /// `wrapper` is the "csid_wrapper" block, required on the 680 generation.
    public init?(path: CamSSPath, csid: R, vfe: R, wrapper: R?, source: CamSSSource<R, Res, C>, resources: Res, clock: C, dma: D) {
        let m = CamSSMap(path)
        guard !path.reserved, path.csidID < 8, csid.apertureByteCount >= m.path + 0x100, vfe.apertureByteCount >= m.client + 0x100 else { return nil }
        if path.generation == .v680 { guard let w = wrapper, w.apertureByteCount >= 0x20 else { return nil } }
        if case .pattern(let r, let id, _) = source { guard id < 3, r.apertureByteCount >= 0x200 else { return nil } }
        self.path = path; map = m; self.csid = csid; self.vfe = vfe; self.wrapper = wrapper
        self.source = source; self.resources = resources; self.clock = clock; self.dma = dma
    }

    var isPattern: Bool { if case .pattern = source { return true }; return false }
    var patternClock: StaticString { path.generation == .v680 ? "csid_csiphy_rx" : "csiphy_rx" }

    mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus { status = s; lastError = raw; return s }

    public mutating func configure(_ m: SensorMode, order: BayerOrder) -> DriverStatus {
        guard !running else { return .busy }
        let f = ImageFormat.packedBayer(order, bits: m.bits)
        guard m.isValid, m.width >= 16, m.height >= 4, m.width < 8192, m.height < 8192, channel < 16,
              let l = ImageLayout(f, m.width, m.height, alignment: path.generation == .v680 ? 16 : 1) else { return .invalidArgument }
        switch source {
        case .pattern: guard m.bits <= 12 else { return .unsupported }
        case .phy(let p, _): guard m.lanes <= p.lanes.count else { return .unsupported }
        }
        // The raw path moves 64 bits per cycle; keep 5% in hand.
        guard let hz = path.coreRate(above: m.pixelClock * UInt64(m.bits) / 64 * 105 / 100) else { return .unsupported }
        releaseBuffers()
        pending.removeAll(); done.removeAll()
        mode = m; layout = l; coreHertz = hz
        return .success
    }

    /// Frame-based writes on the 1080 generation are packed tightly; the
    /// margin covers a write master that pads rows after all.
    public var bufferBytes: Int { layout.map { Bytes.alignUp(Int($0.stride), 16) * Int($0.height) } ?? 0 }

    func usable(_ b: DMABuffer) -> Bool {
        let n = UInt64(bufferBytes)
        guard n > 0, b.length >= n else { return false }
        let align: UInt64 = map.shift == 0 ? 16 : 256
        return b.device & (align - 1) == 0 && b.device < 1 << (32 + UInt64(map.shift)) && n <= (1 << (32 + UInt64(map.shift))) - b.device
    }

    func holds(_ q: CamSSQueue, _ slot: Int, _ b: DMABuffer) -> Bool {
        var i = 0
        while let k = q.at(i) { if table[k]?.slot == slot || table[k]?.buffer.device == b.device { return true }; i += 1 }
        return false
    }

    func queued(_ k: Int) -> Bool {
        var i = 0
        while i < 8 { if pending.at(i) == k || active.at(i) == k || done.at(i) == k { return true }; i += 1 }
        return false
    }

    public mutating func enqueue(slot: Int, _ b: DMABuffer) -> DriverStatus {
        guard layout != nil else { return .notReady }
        poll()
        guard slot >= 0, usable(b), !holds(pending, slot, b), !holds(active, slot, b), !holds(done, slot, b) else { return .invalidArgument }
        guard pending.count + active.count + done.count < Self.capacity else { return .exhausted }
        var k = 0
        while k < owned && table[k]?.buffer.device != b.device { k += 1 }
        if k == owned { while k < 8 && queued(k) { k += 1 } }
        guard k < 8 else { return .exhausted }
        table[k] = CameraRawFrame(slot: slot, sequence: 0, timestamp: 0, buffer: b)
        pending.push(k)
        guard running else { return .success }
        if step == .paused { return arm() }
        if step == .streaming { fill(initial: false) }
        return .success
    }

    /// Allocates `count` frame buffers that are queued on every `start`.
    public mutating func allocateBuffers(_ count: Int) -> DriverStatus {
        guard !running else { return .busy }
        guard layout != nil else { return .notReady }
        guard count >= 2, count <= Self.capacity else { return .invalidArgument }
        releaseBuffers()
        while owned < count {
            guard let b = dma.allocate(bytes: bufferBytes, alignment: 4096) else { releaseBuffers(); return .exhausted }
            table[owned] = CameraRawFrame(slot: owned, sequence: 0, timestamp: 0, buffer: b)
            owned += 1
            guard usable(b) else { releaseBuffers(); return .unsupported }
        }
        return .success
    }

    public mutating func releaseBuffers() {
        guard !running else { return }
        pending.removeAll(); done.removeAll()
        while owned > 0 { owned -= 1; if let f = table[owned] { dma.free(f.buffer) }; table[owned] = nil }
    }

    // MARK: Power

    mutating func powerUp() -> DriverStatus {
        step = .power
        if let i = interconnect { let s = i.apply(true); guard s == .success else { return fail(s, 0x100) } }
        power = 1
        var s = resources.setPowerDomain("top", on: true)
        guard s == .success else { return fail(s, 0x101) }
        power = 2
        if let d = path.domain { s = resources.setPowerDomain(d, on: true); guard s == .success else { return fail(s, 0x102) } }
        power = 3
        step = .clock
        _ = resources.setClockRate("camnoc_rt_axi", hertz: 400_000_000)
        if path.generation == .v680 {
            _ = resources.setClockRate("cpas_ahb", hertz: 80_000_000)
            _ = resources.setClockRate("cpas_fast_ahb", hertz: 100_000_000)
        }
        if let hz = resources.setClockRate(path.coreClock, hertz: coreHertz), hz < coreHertz - coreHertz / 100 {
            return fail(.unsupported, UInt32(truncatingIfNeeded: hz))
        }
        // The receiver clock shares its source with the PHYs and generators.
        _ = resources.setClockRate(path.decoderClock, hertz: 400_000_000)
        _ = resources.setClockRate(path.receiverClock, hertz: 400_000_000)
        s = clocks.enable(path.clocks, &resources)
        guard s == .success else { return fail(s, UInt32(clocks.on)) }
        if isPattern && path.lite {
            _ = resources.setClockRate(patternClock, hertz: 400_000_000)
            s = resources.setClock(patternClock, on: true)
            guard s == .success else { return fail(s, 0x200) }
            extraClock = true
        }
        return .success
    }

    mutating func powerDown() {
        if extraClock { _ = resources.setClock(patternClock, on: false); extraClock = false }
        clocks.disable(path.clocks, &resources)
        if power >= 3, let d = path.domain { _ = resources.setPowerDomain(d, on: false) }
        if power >= 2 { _ = resources.setPowerDomain("top", on: false) }
        if power >= 1 { _ = interconnect?.apply(false) }
        power = 0
    }

    // MARK: Streaming

    public mutating func start() -> DriverStatus {
        guard !running else { return .success }
        guard let m = mode else { return .notReady }
        var i = 0
        while i < owned { if let f = table[i] { _ = enqueue(slot: i, f.buffer) }; i += 1 }
        guard pending.count > 0 else { return .notReady }
        status = .success; lastError = 0; sequence = 0
        var s = powerUp()
        if s == .success {
            progress?(0x80, 0); csidVersion = csid.read32(0)
            progress?(0x81, UInt64(csidVersion)); vfeVersion = vfe.read32(0)
            s = arm()
        }
        if s == .success {
            step = .source
            s = startSource(m)
        }
        guard s == .success else {
            if step == .route || step == .source { halt() }
            powerDown(); flush()
            return s
        }
        step = .streaming; running = true
        return .success
    }

    public mutating func stop() -> DriverStatus {
        guard running else { flush(); return .success }
        stopSource()
        sample()
        halt()
        let s = resetDecoder()
        powerDown(); flush()
        running = false
        if s == .success && step != .faulted { step = .off }
        // Power is off, so the hardware has let go of every buffer.
        return .success
    }

    mutating func flush() { pending.removeAll(); active.removeAll(); done.removeAll() }

    mutating func acknowledge(_ reg: UInt64) -> UInt32 {
        let v = csid.read32(reg)
        csid.write32(v, reg + 8)
        return v
    }

    mutating func resetDecoder() -> DriverStatus {
        csid.write32(map.topMask, map.top + 4)
        csid.write32(~0, map.top + 8); csid.write32(~0, map.done + 8); csid.write32(~0, map.events + 8)
        csid.write32(1, map.clear)
        csid.write32(0x11, map.resetConfig)
        csid.write32(map.resetValue, map.resetCommand)
        var r = csid, seen: UInt32 = 0
        let top = map.top
        let ok = clock.wait(microseconds: 500_000) { seen = r.read32(top); return seen & 1 != 0 }
        csid = r
        guard ok else { return fail(.timedOut, seen) }
        csid.write32(~0, map.top + 8); csid.write32(~0, map.done + 8); csid.write32(~0, map.events + 8); csid.write32(~0, map.rxEvents + 8)
        csid.write32(1, map.clear)
        csid.write32(map.topMask, map.top + 4)
        csid.write32(map.doneBit, map.done + 4)
        // Update done, start of frame, and path errors.
        csid.write32(1 << 23 | 1 << 12 | map.errors, map.events + 4)
        return .success
    }

    func route(_ m: SensorMode) -> UInt32 {
        switch source {
        case .pattern(_, let id, _): return 3 | 0x3210 << 4 | 1 << 27 | UInt32(id + 1) << 28
        case .phy(let p, _):
            var l = p.lanes; l.count = m.lanes
            return UInt32(m.lanes - 1) | l.assignment << 4 | UInt32(p.id + 1) << 20
        }
    }

    /// Resets the decoder, programs the write master, and opens the path.
    mutating func arm() -> DriverStatus {
        guard let m = mode, let l = layout, let dt = l.format.csiType else { return .notReady }
        let wasRunning = running
        step = .reset
        let s = resetDecoder()
        guard s == .success else { if wasRunning { fault() }; return s }
        step = .route
        let c = map.client, size = UInt32(Bytes.alignUp(Int(l.stride), 16)) * l.height
        let advance = holdAddress ? 0 : size >> map.shift
        let select = 0xf << 12 | UInt32(dt) << 16 | UInt32(channel) << 22
        let rxMode: UInt32 = channel > 3 ? 5 : 1
        if path.generation == .v680 {
            let masks: UInt64 = path.lite ? 0x24 : 0x34
            vfe.write32(0, masks); vfe.write32(0, masks + 4); vfe.write32(0, map.bus + 0x18); vfe.write32(0, map.bus + 0x1c)
            vfe.write32(l.height << 16 | l.stride >> 4, c + 0xc)
            vfe.write32(0, c + 0x10); vfe.write32(l.stride, c + 0x14)
        } else {
            vfe.write32(0x7ff_ffff, map.bus + 8); vfe.write32(0, map.bus + 0x128)
            vfe.write32(0xffff, c + 0xc); vfe.write32(0xffff, c + 0x14)
        }
        vfe.write32(0, c + 0x18); vfe.write32(advance, c + 8)
        vfe.write32(1, c + 0x60); vfe.write32(~0, c + 0x64)
        vfe.write32(0, c + 0x30); vfe.write32(1, c + 0x34)
        if path.generation == .v680 || !path.lite { vfe.write32(0, c + 0x38); vfe.write32(1, c + 0x3c) }
        vfe.write32(path.generation == .v680 ? 1 : 0x10001, c)
        if path.generation == .v680 { csid.write32(0, 0x18) }
        updatePending = false
        fill(initial: true)

        if path.generation == .v680 {
            let slot = UInt64(path.csidID) * 4
            if !wasRunning { progress?(0x82, UInt64(vfeVersion)) }
            wrapper?.write32(0x101, slot)
            csid.write32(0, map.path + 0x44)
            csid.write32(select, map.path)
            csid.write32(0x81f5, map.config1)
            csid.write32(0, map.path + 0x4c); csid.write32(1, map.path + 0x48)
            csid.write32(0, map.control)
            csid.write32(select | 1 << 31, map.path)
            csid.write32(route(m), map.rx); csid.write32(rxMode, map.rx + 4)
        } else {
            csid.write32(route(m), map.rx); csid.write32(rxMode, map.rx + 4)
            csid.write32(select | 0x160, map.path)
            csid.write32(0x8000, map.config1)
            if !path.lite { csid.write32(9, map.path + 0x18) }
            csid.write32(0, map.control)
            csid.write32(select | 0x160 | 1 << 31, map.path)
            var i = 0
            while i < active.count { latch(0x118); i += 1 }
            latch(0x114)
        }
        csid.write32(1, map.control)
        if wasRunning { step = .streaming }
        return .success
    }

    mutating func latch(_ reg: UInt64) { csid.write32(0x100, reg); csid.write32(1, 0x11c) }

    mutating func halt() {
        csid.write32(0, map.control)
        vfe.write32(0, map.client)
        csid.modify32(map.path, clear: 1 << 31)
        csid.write32(0, map.done + 4); csid.write32(0, map.events + 4); csid.write32(0, map.top + 4)
    }

    mutating func fault() { halt(); stopSource(); step = .faulted }

    mutating func startSource(_ m: SensorMode) -> DriverStatus {
        switch source {
        case .phy(var p, let hz):
            let s = p.start(linkHertz: hz > 0 ? hz : m.laneBitsPerSecond / 2)
            source = .phy(p, linkHertz: hz)
            sourceVersion = p.version
            return s == .success ? s : fail(s, p.lastError)
        case .pattern(var r, let id, let kind):
            defer { source = .pattern(regs: r, id: id, kind) }
            progress?(0x83, 0)
            let v = r.read32(0)
            sourceVersion = v
            progress?(0x84, UInt64(v))
            guard v >> 28 == 2 else { return fail(.unsupported, v) }
            if v < 0x2002_0000 { r.write32(0, 0x64) }
            r.write32(1, 0x1f4)
            r.write32(UInt32(channel), 0x68)
            r.write32(0x1234_5678, 0x6c)
            // Blanking of 545% of a line in lane bytes, and 10% of a frame.
            r.write32((m.width * UInt32(m.bits) * 545 + 3199) / 3200, 0x70)
            r.write32(m.height / 10, 0x74)
            r.write32(0xa00, 0x78)
            r.write32(m.width << 16 | m.height, 0x7c)
            let dt = UInt32(layout?.format.csiType ?? 0x2b)
            r.write32(dt, 0x80)
            let encoding = dt - 0x29
            r.write32(UInt32(kind.rawValue) | UInt32(patternValue) << 4 | encoding << (v < 0x2001_0000 ? 20 : 28), 0x84)
            if v < 0x2002_0000 { r.write32(0x31, 0x64) } else { r.write32(0x30, 0x64); r.write32(0x10, 0x1f4) }
            return .success
        }
    }

    mutating func stopSource() {
        switch source {
        case .phy(var p, let hz): p.stop(); source = .phy(p, linkHertz: hz)
        case .pattern(var r, let id, let kind):
            if sourceVersion < 0x2002_0000 { r.write32(0, 0x64) }
            r.write32(1, 0x1f4)
            source = .pattern(regs: r, id: id, kind)
        }
    }

    // MARK: Buffers

    func address(_ f: CameraRawFrame) -> UInt32 { UInt32(truncatingIfNeeded: f.buffer.device >> UInt64(map.shift)) }

    /// Offset of the marker in the last bytes of a frame.
    var markerAt: Int {
        guard let l = layout else { return 0 }
        return (Int(l.stride) * Int(l.height - 1) + Int(l.format.rowBytes(l.width)) - 8) & ~3
    }
    static var marker: UInt32 { 0xc5a3_9e17 }

    mutating func mark(_ b: DMABuffer) {
        guard let s = b.slice(markerAt, 8) else { return }
        Bytes.setShared32(Self.marker, s.cpu, 0); Bytes.setShared32(~Self.marker, s.cpu, 4)
        dma.syncForDevice(s)
    }

    mutating func written(_ b: DMABuffer) -> Bool {
        guard let s = b.slice(markerAt, 8) else { return false }
        dma.syncForCPU(s)
        return Bytes.shared32(s.cpu, 0) != Self.marker || Bytes.shared32(s.cpu, 4) != ~Self.marker
    }

    mutating func fill(initial: Bool) {
        while active.count < 2 {
            var next = pending.pop()
            // Keep the newest finished frame; recycle older ones.
            if next == nil && done.count > 1 { next = done.pop(); dropped += 1 }
            guard let k = next, let f = table[k] else { return }
            dma.syncForDevice(f.buffer)
            mark(f.buffer)
            active.push(k)
            vfe.barrier()
            vfe.write32(address(f), map.client + 4)
            if path.generation == .v680 { csid.write32(0x10_0010, 0x18); updatePending = true }
            else if !initial { latch(0x118); latch(0x114) }
        }
    }

    mutating func sample() {
        guard path.generation == .v680 else { return }
        packets = csid.read32(0x240); eccErrors = csid.read32(0x244); crcErrors = csid.read32(0x248)
    }

    @discardableResult public mutating func poll() -> Int {
        guard running, step == .streaming else { return done.count }
        _ = acknowledge(map.top)
        let rx = acknowledge(map.rxEvents), finished = acknowledge(map.done), ev = acknowledge(map.events)
        csid.write32(1, map.clear)
        if rx != 0 { sample() }
        if ev & (1 << 23) != 0 && updatePending { csid.write32(0, 0x18); updatePending = false }
        if ev & map.errors != 0 {
            // Recorded for diagnosis; the path recovers on its own.
            pathErrors &+= 1; lastError = ev & map.errors
            if path.generation == .v680 { busErrors = vfe.read32(map.bus + 0x64) | vfe.read32(map.bus + 0x68) | vfe.read32(map.bus + 0x70) }
        }
        guard finished & map.doneBit != 0 else { return done.count }

        if path.generation == .v680 { lastAddress = vfe.read32(map.client + 0x70) }
        // Several completions merge into one status bit; an overwritten
        // marker at the end of the second buffer reveals that.
        var n = 1
        if let k = active.at(1), let b = table[k]?.buffer, written(b) { n = 2 }
        let now = clock.now()
        while n > 0, let k = active.pop(), var f = table[k] {
            f.sequence = sequence; f.timestamp = now
            table[k] = f
            sequence += 1; frames += 1; n -= 1
            dma.syncForCPU(f.buffer)
            done.push(k)
        }
        if active.count == 0 { rearm() } else { fill(initial: false) }
        return done.count
    }

    /// Restarts the path after the address queue ran dry.
    mutating func rearm() {
        sample()
        halt()
        rearms += 1; sequence += 1; dropped += 1
        if pending.count == 0 && done.count > 1, let f = done.pop() { pending.push(f); dropped += 1 }
        if pending.count == 0 { step = .paused; return }
        _ = arm()
    }

    public mutating func dequeue() -> CameraRawFrame? {
        poll()
        guard let k = done.pop() else { return nil }
        return table[k]
    }

    public func describe(_ w: inout TextWriter) {
        w.text("camss"); w.kv("csid", path.names.csid); w.kv("step", UInt64(step.rawValue)); w.kv("status", status.label)
        w.kv("error", hex: UInt64(lastError)); w.kv("csidver", hex: UInt64(csidVersion)); w.kv("vfever", hex: UInt64(vfeVersion))
        w.kv("srcver", hex: UInt64(sourceVersion)); w.kv("clock", coreHertz); w.kv("frames", frames); w.kv("dropped", dropped)
        w.kv("rearms", rearms); w.kv("packets", UInt64(packets)); w.kv("crc", UInt64(crcErrors)); w.kv("ecc", hex: UInt64(eccErrors))
        w.kv("patherr", UInt64(pathErrors)); w.kv("buserr", hex: UInt64(busErrors)); w.kv("addr", hex: UInt64(lastAddress))
    }
}

/// Stands in for a sensor so that `CameraPipeline` can drive the built-in
/// test pattern generator.
public struct CamSSPatternSensor: ImageSensor {
    public let order: BayerOrder
    let fixed: SensorMode
    public init(width: UInt32 = 1920, height: UInt32 = 1080, bits: UInt8 = 10, order: BayerOrder = .rggb) {
        self.order = order
        let line = width &+ width / 4, frame = height &+ height / 10
        fixed = SensorMode(width: width, height: height, lineLength: line, frameLength: frame,
                           pixelClock: UInt64(line) * UInt64(frame) * 30, lanes: 4, bits: bits)
    }
    public var maxGain: UInt32 { 256 }
    public func mode(_ i: Int) -> SensorMode? { i == 0 ? fixed : nil }
    public func configure(_ mode: SensorMode) -> DriverStatus { mode == fixed ? .success : .unsupported }
    public func setStreaming(_ on: Bool) -> DriverStatus { .success }
    public func setExposure(_ e: SensorExposure) -> DriverStatus { .success }
}
