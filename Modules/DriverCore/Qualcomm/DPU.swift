/// Block layout of DPU 12.2. Pipes 0-3 are VIG, 4-9 are DMA.
enum DPULayout {
    static let pipeFlush: [10 of UInt8] = [0, 1, 2, 18, 11, 12, 24, 25, 13, 14]
    static let pipeXin: [10 of UInt8] = [0, 4, 8, 12, 1, 5, 9, 13, 14, 15]
    static let mixerFlush: [8 of UInt8] = [6, 7, 8, 9, 10, 20, 21, 27]
    static let vsync: [9 of UInt8] = [25, 27, 29, 31, 21, 23, 17, 19, 13]
    static let qos: [8 of UInt8] = [4, 4, 5, 5, 5, 5, 5, 6]
    static let clocks: [8 of UInt32] = [156, 205, 337, 417, 532, 600, 660, 717]

    static func ctl(_ i: Int) -> UInt64 { 0x15000 + UInt64(i) * 0x1000 }
    static func pipe(_ i: Int) -> UInt64 { i < 4 ? 0x4000 + UInt64(i) * 0x2000 : 0x24000 + UInt64(i - 4) * 0x2000 }
    static func mixer(_ i: Int) -> UInt64 { 0x44000 + UInt64(i) * 0x1000 }
    static func intf(_ i: Int) -> UInt64 { 0x34000 + UInt64(i) * 0x1000 }
    static func merge(_ m: Int) -> UInt64 { 0x4e000 + UInt64(m / 2) * 0x1000 }
    static func bit(_ i: Int) -> UInt32 { 1 << UInt32(i) }
    static func active(_ p: Int) -> UInt32 { bit(p < 4 ? 16 + p : p - 4) }
    static func flush(pipe p: Int) -> UInt32 { bit(Int(pipeFlush[p])) }
    static func flush(mixer m: Int) -> UInt32 { bit(Int(mixerFlush[m])) | 0x2_0000 }
    static func select(_ p: Int) -> UInt32 { p < 4 ? 0x40 | UInt32(p) : UInt32(p - 4) }

    static func decode(_ s: UInt32) -> (pipe: Int, rect: Int)? {
        let id = Int(s & 0xf), rect = Int(s >> 4 & 3)
        guard rect < 2 else { return nil }
        if s >> 6 & 3 == 1 && id < 4 { return (id, rect) }
        if s >> 6 & 3 == 0 && id < 6 { return (4 + id, rect) }
        return nil
    }

    static func format(_ f: SurfaceFormat) -> (code: UInt32, unpack: UInt32) {
        switch f {
        case .xrgb8888: return (0x236ff, 0x0302_0001)
        case .argb8888: return (0x237ff, 0x0302_0001)
        case .xbgr8888: return (0x236ff, 0x0301_0002)
        case .rgb565: return (0x22216, 0x0002_0001)
        case .xrgb2101010: return (0x276ff, 0x0302_0001)
        }
    }

    /// Recognizes a linear RGB layout, ignoring bits that do not change it.
    static func format(code c: UInt32, unpack u: UInt32) -> SurfaceFormat? {
        guard c & 0xc058_8800 == 0 else { return nil }
        let bytes = c >> 9 & 3, order = u & 0xff_ffff
        if bytes == 1 { return c & 0x3f == 0x16 && order == 0x02_0001 ? .rgb565 : nil }
        guard bytes == 3, c & 0x3f == 0x3f else { return nil }
        if c & 0x4000 != 0 { return order == 0x02_0001 ? .xrgb2101010 : nil }
        if order == 0x01_0002 { return .xbgr8888 }
        guard order == 0x02_0001 else { return nil }
        return c & 0x100 != 0 ? .argb8888 : .xrgb8888
    }

    static func rect(_ xy: UInt32, _ size: UInt32) -> SurfaceRect {
        SurfaceRect(Int32(xy & 0xffff), Int32(xy >> 16), Int32(size & 0xffff), Int32(size >> 16))
    }
    static func xy(_ r: SurfaceRect) -> UInt32 { UInt32(r.y) << 16 | UInt32(r.x) }
    static func size(_ r: SurfaceRect) -> UInt32 { UInt32(r.height) << 16 | UInt32(r.width) }
}

/// One source rectangle feeding the screen.
public struct DPUPipe {
    public var index = 0
    public var rect = 0
    public var address: UInt32 = 0
    public var stride: UInt32 = 0
    public var source = SurfaceRect(0, 0, 0, 0)
    public var target = SurfaceRect(0, 0, 0, 0)
    var offset: UInt32 = 0
    var base: UInt64 { DPULayout.pipe(index) }
    var addressReg: UInt64 { base + (rect == 0 ? 0x14 : 0x18) }
}

/// The blocks carrying one output.
public struct DPUPath {
    public var control = 0
    public var interface = 0
    public var mixers: UInt32 = 0
    public var stage = -1
    public var format = SurfaceFormat.xrgb8888
    public var width: UInt32 = 0, height: UInt32 = 0
    public var compressed = false
    var pipes: [2 of DPUPipe] = .init(repeating: DPUPipe())
    public internal(set) var pipeCount = 0
    public func pipe(_ i: Int) -> DPUPipe? { i >= 0 && i < pipeCount ? pipes[i] : nil }
    public var address: UInt32 { pipes[0].address &- pipes[0].offset }
}

/// Qualcomm DPU 12.2 scanout for one DisplayPort interface.
public struct DPUEngine<R: RegisterAccess, P: DeviceResources, D: DeviceDMA, C: DriverClock>: ScanoutEngine {
    public enum State: UInt8 { case off, adopted, prepared, running }

    var mdp: R, vbif: R
    public var resources: P
    public var dma: D
    var clock: C
    public let interface: Int
    public private(set) var state = State.off
    public private(set) var trace = EDPTrace()
    public private(set) var revision: UInt32 = 0
    public private(set) var path = DPUPath()
    public internal(set) var timing: VideoTiming?
    public private(set) var vblanks: UInt64 = 0
    public private(set) var underruns: UInt32 = 0
    /// Bytes per second the current composition reads.
    public private(set) var bandwidth: UInt64 = 0
    public private(set) var coreHertz: UInt64 = 0
    var powered = false
    var lastFrame: UInt32 = 0
    var counting = false
    var pending: UInt32 = 0
    var fence: UInt64 = 0, done: UInt64 = 0
    var setupFlush: UInt32 = 0

    /// `interface` is the DPU port wired to the output; 5 is the eDP port.
    public init?(mdp: R, vbif: R, resources: P, dma: D, clock: C, interface: Int = 5) {
        guard mdp.apertureByteCount >= 0x71000, vbif.apertureByteCount >= 0x600,
              interface >= 0, interface < 9, interface != 1, interface != 2 else { return nil }
        self.mdp = mdp; self.vbif = vbif; self.resources = resources; self.dma = dma; self.clock = clock
        self.interface = interface
    }

    var ctl: UInt64 { DPULayout.ctl(path.control) }
    var intf: UInt64 { DPULayout.intf(path.interface) }

    mutating func identify() -> Bool {
        trace.at("dpu-revision")
        revision = mdp.read32(0)
        if revision >> 28 == 12 { return true }
        _ = trace.fail(revision == 0 || revision == 0xffff_ffff ? .notReady : .unsupported, revision)
        return false
    }

    mutating func waitFor(_ o: UInt64, _ mask: UInt32, _ want: UInt32, _ us: UInt64) -> Bool {
        var r = mdp
        let ok = clock.wait(microseconds: us) { r.read32(o) & mask == want }
        mdp = r
        return ok
    }

    // MARK: Adoption

    mutating func readPipe(_ index: Int, _ rect: Int) -> (DPUPipe, SurfaceFormat?) {
        var p = DPUPipe(); p.index = index; p.rect = rect
        let b = p.base, one = rect == 1
        p.source = DPULayout.rect(mdp.read32(b + (one ? 0x168 : 0x8)), mdp.read32(b + (one ? 0x16c : 0)))
        p.target = DPULayout.rect(mdp.read32(b + (one ? 0x164 : 0x10)), mdp.read32(b + (one ? 0x160 : 0xc)))
        p.address = mdp.read32(p.addressReg)
        let s = mdp.read32(b + 0x24)
        p.stride = one ? s >> 16 : s & 0xffff
        let code = mdp.read32(b + (one ? 0x174 : 0x30)), op = mdp.read32(b + (one ? 0x17c : 0x38))
        trace.raw = code
        guard op & 1 == 0, !p.source.isEmpty, !p.target.isEmpty else { return (p, nil) }
        return (p, DPULayout.format(code: code, unpack: mdp.read32(b + (one ? 0x178 : 0x34))))
    }

    /// Finds the pipeline firmware left running. Only reads registers.
    /// `pixelKHz`, when known, replaces the measured refresh estimate.
    public mutating func adopt(pixelKHz: UInt32? = nil) -> DriverStatus {
        guard state == .off else { return .busy }
        trace = EDPTrace()
        guard identify() else { return trace.status }
        trace.at("dpu-find-control")
        var found = DPUPath(), control = -1, i = 0
        while i < 8 {
            let m = mdp.read32(DPULayout.ctl(i) + 0xf4) & 0x1ff
            if m == DPULayout.bit(interface) { control = i; found.interface = interface; break }
            if control < 0 && m.nonzeroBitCount == 1 { control = i; found.interface = m.trailingZeroBitCount }
            i += 1
        }
        guard control >= 0 else { return trace.fail(.notReady) }
        found.control = control
        let c = DPULayout.ctl(control), f = DPULayout.intf(found.interface)
        trace.at("dpu-find-interface")
        let top = mdp.read32(c + 0x14)
        guard top & 0x2_0000 == 0 else { return trace.fail(.unsupported, top) }
        guard mdp.read32(f) & 1 != 0 || mdp.read32(f + 0x26c) & 1 != 0 else { return trace.fail(.notReady, mdp.read32(f + 0x26c)) }
        found.compressed = mdp.read32(c + 0xe8) != 0

        trace.at("dpu-find-mixer")
        found.mixers = mdp.read32(c + 0x130) & 0xff
        if found.mixers == 0 {
            let mux = Int(mdp.read32(f + 0x25c) & 0xf)
            guard mux < 8 else { return trace.fail(.notReady, UInt32(mux)) }
            found.mixers = DPULayout.bit(mux)
            if mdp.read32(c + 0xe4) & DPULayout.bit(mux / 2) != 0 { found.mixers = 3 << UInt32(mux & ~1) }
        }
        guard found.mixers.nonzeroBitCount <= 2 else { return trace.fail(.unsupported, found.mixers) }
        var first = -1
        i = 0
        while i < 8 {
            if found.mixers & DPULayout.bit(i) != 0 {
                let m = DPULayout.mixer(i), s = mdp.read32(m + 4)
                found.width += s & 0xffff; found.height = s >> 16
                if first < 0 || mdp.read32(m) & 0x8000_0000 == 0 { first = i }
            }
            i += 1
        }
        guard found.width > 0, found.height > 0, found.width <= 8192, found.height <= 8192 else { return trace.fail(.fault, found.width) }

        trace.at("dpu-find-pipe")
        let m = DPULayout.mixer(first)
        var stage = -1
        while stage < 11 && found.pipeCount == 0 {
            let sel = mdp.read32(m + (stage < 0 ? 0x14 : 0x44 + UInt64(stage) * 0x30))
            var k = 0
            while k < 2 {
                if let (index, rect) = DPULayout.decode(sel >> UInt32(k * 8) & 0xff) {
                    let (p, fmt) = readPipe(index, rect)
                    guard let fmt else { return trace.fail(.unsupported, trace.raw) }
                    if found.pipeCount > 0 && fmt != found.format { return trace.fail(.unsupported, sel) }
                    found.format = fmt; found.stage = stage
                    found.pipes[found.pipeCount] = p; found.pipeCount += 1
                }
                k += 1
            }
            stage += 1
        }
        guard found.pipeCount > 0 else { return trace.fail(.notReady, mdp.read32(c + 0x12c)) }
        if found.pipeCount == 2 {
            if found.pipes[1].address < found.pipes[0].address { (found.pipes[0], found.pipes[1]) = (found.pipes[1], found.pipes[0]) }
            found.pipes[1].offset = found.pipes[1].address - found.pipes[0].address
            guard found.pipes[1].offset < 0x1_0000, found.pipes[1].stride == found.pipes[0].stride else {
                return trace.fail(.unsupported, found.pipes[1].offset)
            }
        }
        path = found
        trace.at("dpu-measure")
        counting = mdp.read32(f + 0xa8) & 1 != 0
        lastFrame = mdp.read32(f + 0xac)
        timing = measure(pixelKHz)
        trace.raw = 0
        trace.at("dpu-adopted")
        state = .adopted
        return .success
    }

    mutating func measure(_ known: UInt32?) -> VideoTiming {
        let f = intf, hs = mdp.read32(f + 8), period = hs >> 16, scale: UInt32 = mdp.read32(f + 0x60) & 1 != 0 ? 2 : 1
        var t = VideoTiming(pixelKHz: 0, width: UInt16(path.width), height: UInt16(path.height), h: (0, 1, 0), v: (0, 1, 0))
        if period > 0 {
            let lines = mdp.read32(f + 0xc) / period, vs = mdp.read32(f + 0x14) / period
            let start = mdp.read32(f + 0x1c) / period, end = (mdp.read32(f + 0x24) &+ 1) / period
            let h0 = mdp.read32(f + 0x3c) & 0xffff, h1 = mdp.read32(f + 0x3c) >> 16, sync = hs & 0xffff
            if start >= vs && vs > 0 && end >= start && lines >= end && lines < 0x8000 {
                t.vSync = UInt16(vs); t.vBack = UInt16(start - vs); t.vFront = UInt16(lines - end)
            }
            if sync > 0 && h0 >= sync && h1 >= h0 && period > h1 && period < 0x4000 {
                t.hSync = UInt16(sync * scale); t.hBack = UInt16((h0 - sync) * scale); t.hFront = UInt16((period - h1 - 1) * scale)
            }
            let pol = mdp.read32(f + 0x50)
            t.hPositive = pol & 1 == 0; t.vPositive = pol & 2 == 0
        }
        var milli: UInt64 = 60_000
        if let known, known > 0 { t.pixelKHz = known; return t }
        if counting {
            var r = mdp
            let a = r.read32(f + 0xac)
            if clock.wait(microseconds: 60_000, until: { r.read32(f + 0xac) != a }) {
                let b = r.read32(f + 0xac), t0 = clock.now()
                if clock.wait(microseconds: 60_000, until: { r.read32(f + 0xac) != b }) {
                    let dt = clock.now() &- t0
                    if dt > 0 { milli = min(max(clock.ticksPerSecond * 1000 / dt, 20_000), 500_000) }
                }
            }
            mdp = r
            lastFrame = mdp.read32(f + 0xac)
        }
        t.pixelKHz = UInt32(max(1, UInt64(t.hTotal) * UInt64(t.vTotal) * milli / 1_000_000))
        return t
    }

    // MARK: Cold modeset

    /// Holds the clocks and power domain. The parent display subsystem's
    /// domain must already be on.
    public mutating func powerUp() -> DriverStatus {
        if powered { return .success }
        trace.at("dpu-power")
        guard trace.check(resources.setPowerDomain("", on: true)),
              trace.check(resources.setClocks("iface nrt_bus core lut vsync", on: true)) else { return trace.status }
        powered = true
        return .success
    }

    public mutating func powerDown() {
        guard powered, state == .off else { return }
        _ = resources.setClocks("vsync lut core nrt_bus iface", on: false)
        _ = resources.setPowerDomain("", on: false)
        powered = false
    }

    static func coreRate(_ t: VideoTiming) -> UInt64? {
        let need = UInt64(t.pixelKHz) * 1000 * UInt64(t.width) / UInt64(max(t.hTotal, 1)) * 105 / 100
        var i = 0
        while i < 8 { let r = UInt64(DPULayout.clocks[i]) * 1_000_000; if r >= need { return r }; i += 1 }
        return nil
    }

    public static func supports(_ t: VideoTiming) -> Bool {
        t.isValid && t.width <= 5120 && t.height <= 8192 && t.width & 1 == 0 && t.hSync >= 2
            && t.hTotal < 0x8000 && t.vTotal < 0x8000 && coreRate(t) != nil
    }

    mutating func clearMixer(_ i: Int) {
        let m = DPULayout.mixer(i)
        mdp.write32(0xc0c0, m + 0x14)
        var s: UInt64 = 0
        while s < 11 { mdp.write32(0, m + 0x40 + s * 0x30); mdp.write32(0xc0c0, m + 0x44 + s * 0x30); s += 1 }
    }

    mutating func resetControl() -> Bool {
        mdp.write32(1, ctl + 0x30)
        return waitFor(ctl + 0x30, 1, 0, 2000)
    }

    /// Programs timing and routing. Scanout begins with `start`.
    public mutating func prepare(_ t: VideoTiming) -> DriverStatus {
        guard state == .off else { return .busy }
        guard Self.supports(t), let rate = Self.coreRate(t) else { return .unsupported }
        trace = EDPTrace()
        guard powerUp() == .success else { return trace.status }
        guard identify() else { powerDown(); return trace.status }
        trace.at("dpu-clock")
        coreHertz = resources.setClockRate("core", hertz: rate) ?? 0
        path = DPUPath()
        path.interface = interface
        path.width = UInt32(t.width); path.height = UInt32(t.height)
        let split = t.width > 2560
        // Firmware may have left this interface on another control path.
        var k = 1
        while k < 8 {
            if mdp.read32(DPULayout.ctl(k) + 0xf4) & DPULayout.bit(interface) != 0 {
                path.control = k
                if mdp.read32(intf) & 1 != 0 { mdp.write32(0, intf); _ = waitFor(intf + 0x26c, 1, 0, 100_000) }
                _ = resetControl()
                mdp.write32(0, ctl + 0xf4); mdp.write32(0, ctl + 0x12c); mdp.write32(0, ctl + 0x130); mdp.write32(0, ctl + 0xfc)
                path.control = 0
            }
            k += 1
        }
        path.mixers = split ? 3 : 1
        path.stage = 0
        trace.at("dpu-reset")
        if mdp.read32(intf) & 1 != 0 { mdp.write32(0, intf); _ = waitFor(intf + 0x26c, 1, 0, 100_000) }
        guard resetControl() else { let e = trace.fail(.timedOut, mdp.read32(ctl + 0x30)); powerDown(); return e }
        vbif.write32(0x3333_3333, 0x160); vbif.write32(0x3333_3333, 0x164)

        // Two pixels per clock; the front porches join the back porches.
        let w = UInt32(t.width) / 2, hs = UInt32(t.hSync) / 2, hb = (UInt32(t.hBack) + UInt32(t.hFront)) / 2
        let vs = UInt32(t.vSync), vb = UInt32(t.vBack) + UInt32(t.vFront)
        let period = w + hs + hb, lines = UInt32(t.height) + vs + vb
        let hctl = (hs + hb + w - 1) << 16 | (hs + hb)
        let v0 = (vs + vb) * period + hs + hb, v1 = lines * period - 1
        let f = intf
        mdp.write32(period << 16 | hs, f + 0x8)
        mdp.write32(lines * period, f + 0xc); mdp.write32(vs * period, f + 0x14)
        mdp.write32(hctl, f + 0x3c); mdp.write32(v0, f + 0x1c); mdp.write32(v1, f + 0x24)
        mdp.write32(hctl, f + 0x40); mdp.write32(v0, f + 0x2c); mdp.write32(v0 + UInt32(t.height) * period - 1, f + 0x34)
        mdp.write32(0, f + 0x44); mdp.write32(0xff, f + 0x48); mdp.write32(0, f + 0x4c)
        mdp.write32((t.hPositive ? 0 : 1) | (t.vPositive ? 0 : 2), f + 0x50)
        mdp.write32(3, f + 0xa8)
        mdp.write32(0x6000_0000, f + 0x4)
        mdp.write32(0x213f, f + 0x90)
        mdp.write32(0x11, f + 0x60); mdp.write32(hctl, f + 0x64); mdp.write32(0, f + 0x68)
        mdp.modify32(f + 0x25c, clear: 0xf)

        let c = ctl, ibit = DPULayout.bit(interface)
        mdp.write32(0xf000_0000, c + 0x14)
        mdp.write32(ibit, c + 0xf4)
        var o: UInt64 = 0xe8
        while o <= 0xfc { if o != 0xf4 { mdp.write32(0, c + o) }; o += 4 }
        mdp.write32(split ? 1 : 0, c + 0xe4)
        mdp.write32(0, c + 0x12c); mdp.write32(0, c + 0x134)
        mdp.write32(path.mixers, c + 0x130)
        setupFlush = 0x8000_0000
        mdp.write32(ibit, c + 0x110)
        if split {
            mdp.write32(3, 0x4e004); mdp.write32(1, c + 0x100); setupFlush |= 0x80_0000
        } else { mdp.write32(0, 0x4e004); mdp.write32(0, 0x4e000) }
        var i = 0
        while i < (split ? 2 : 1) {
            let m = DPULayout.mixer(i)
            clearMixer(i)
            mdp.write32(UInt32(t.height) << 16 | UInt32(split ? t.width / 2 : t.width), m + 4)
            mdp.write32(i == 1 ? 0x8000_0000 : 0, m)
            mdp.write32(0, m + 0x1c); mdp.write32(0, m + 0x20)
            mdp.write32(0, 0x690e0 + UInt64(i) * 0x1000)
            let d = 0x54000 + UInt64(i) * 0x2000
            mdp.write32(0, d + 0x1700); mdp.write32(0, d + 0x17c0)
            mdp.write32(0x30, c + 0x13c + UInt64(i) * 4)
            setupFlush |= DPULayout.flush(mixer: i) | 0x2000_0000
            i += 1
        }
        i = 4
        while i < 6 {
            let b = DPULayout.pipe(i), xin = UInt32(DPULayout.pipeXin[i])
            mdp.write32(0, b + 0x170); mdp.write32(0, b + 0x40); mdp.write32(0, b + 0xb4)
            mdp.write32(0x3ffff, b + 0x60); mdp.write32(0xfe00, b + 0x64)
            mdp.write64(0x0011_2222_2233_5777, b + 0x74)
            mdp.write32(1, b + 0x6c); mdp.write32(9, b + 0x134)
            mdp.write32(0x8000_0000, b + 0x38); mdp.write32(0x8000_0000, b + 0x138)
            k = 0
            while k < 8 {
                let r = 0x550 + UInt64(k) * 8 + UInt64(xin / 8) * 4, s = (xin & 7) * 4, v = UInt32(DPULayout.qos[k]) << s
                vbif.modify32(r, clear: 7 << s, set: v); vbif.modify32(r + 0x40, clear: 7 << s, set: v)
                k += 1
            }
            i += 1
        }
        timing = t
        pending = 0; fence = 0; done = 0
        state = .prepared
        trace.at("dpu-prepared")
        return .success
    }

    public mutating func start() -> DriverStatus {
        guard state == .prepared else { return .notReady }
        mdp.write32(setupFlush | pending, ctl + 0x18)
        setupFlush = 0
        mdp.barrier()
        mdp.write32(DPULayout.bit(Int(DPULayout.vsync[interface])) >> 1, 0x18)
        mdp.write32(1, intf)
        counting = true
        lastFrame = mdp.read32(intf + 0xac)
        state = .running
        trace.at("dpu-running")
        return .success
    }

    public mutating func enable(_ t: VideoTiming) -> DriverStatus {
        if state == .adopted {
            return UInt32(t.width) == path.width && UInt32(t.height) == path.height ? .success : .unsupported
        }
        let s = prepare(t)
        return s == .success ? start() : s
    }

    /// Stops scanout and releases the pipeline. Also tears down an adopted one.
    public mutating func disable() -> DriverStatus {
        guard state != .off else { return .success }
        var result = DriverStatus.success
        if state != .prepared {
            mdp.write32(0, intf)
            if !waitFor(intf + 0x26c, 1, 0, 100_000) { trace.at("dpu-stop"); result = trace.fail(.timedOut, mdp.read32(intf + 0x26c)) }
        }
        _ = resetControl()
        let c = ctl, merge = mdp.read32(c + 0xe4) & 0xf, dsc = mdp.read32(c + 0xe8)
        var flush: UInt32 = 0x8002_0000, i = 0
        if dsc != 0 { mdp.write32(0, c + 0xe8); mdp.write32(dsc, c + 0x104); flush |= 0x40_0000 }
        while i < 8 {
            if path.mixers & DPULayout.bit(i) != 0 { clearMixer(i); flush |= DPULayout.flush(mixer: i) }
            i += 1
        }
        mdp.modify32(intf + 0x25c, set: 0xf)
        if merge != 0 {
            let g = DPULayout.merge(merge.trailingZeroBitCount * 2)
            mdp.write32(0, g + 4); mdp.write32(0, g)
            mdp.write32(merge, c + 0x100); flush |= 0x80_0000
        }
        mdp.write32(0, c + 0xfc); mdp.write32(0, c + 0x12c); mdp.write32(0, c + 0x130)
        mdp.write32(0, c + 0xe4); mdp.write32(0, c + 0xf4); mdp.write32(0, c + 0x134)
        mdp.write32(DPULayout.bit(path.interface), c + 0x110)
        mdp.write32(flush, c + 0x18)
        mdp.write32(1, c + 0x1c)
        state = .off; timing = nil; pending = 0; setupFlush = 0; bandwidth = 0; counting = false
        done = fence
        return result
    }

    // MARK: Composition

    public var layerLimit: Int { state == .adopted ? 1 : 2 }
    /// An adopted pipe keeps its format; only the alpha-less twin is accepted.
    public func supports(_ f: SurfaceFormat) -> Bool {
        if state != .adopted || f == path.format { return true }
        return (f == .xrgb8888 && path.format == .argb8888) || (f == .argb8888 && path.format == .xrgb8888)
    }

    func cost(_ l: ScanoutLayer, _ t: VideoTiming) -> UInt64 {
        let hz = UInt64(t.milliHertz)
        let bw = UInt64(l.source.width) * UInt64(t.vTotal) * hz / 1000 * UInt64(l.surface.format.bytes)
        let lead = UInt64(t.vBack) + UInt64(t.vSync), blank = max(1, lead + UInt64(t.vFront))
        let div = lead > 35 ? lead : blank < 35 ? blank : 35
        return max(bw, bw * 35 / div) * 120 / 100
    }

    func validate(_ layers: UnsafeBufferPointer<ScanoutLayer>) -> (DriverStatus, UInt64) {
        guard let t = timing, state != .off else { return (.notReady, 0) }
        guard layers.count <= layerLimit else { return (.exhausted, 0) }
        if state == .adopted && layers.count != 1 { return (.unsupported, 0) }
        var total: UInt64 = 0, i = 0
        while i < layers.count {
            let l = layers[i], s = l.surface
            guard s.isValid, l.source.fits(s.width, s.height), l.target.fits(path.width, path.height) else { return (.invalidArgument, 0) }
            guard s.stride <= 0xffff, s.buffer.device < 1 << 32, UInt64(s.stride) * UInt64(s.height) <= (1 << 32) - s.buffer.device,
                  s.buffer.device & 3 == 0 else { return (.invalidArgument, 0) }
            guard supports(s.format), l.source.width == l.target.width, l.source.height == l.target.height else { return (.unsupported, 0) }
            if state == .adopted {
                guard l.opacity == 255, l.source.x == 0, l.source.y == 0, l.target.x == 0, l.target.y == 0 else { return (.unsupported, 0) }
                var k = 0
                while k < path.pipeCount {
                    let p = path.pipes[k]
                    let shift = Int32(p.offset / s.format.bytes)
                    guard Int64(p.source.x + shift) + Int64(p.source.width) <= Int64(l.source.width),
                          Int64(p.source.y) + Int64(p.source.height) <= Int64(l.source.height) else { return (.invalidArgument, 0) }
                    k += 1
                }
            }
            total += cost(l, t)
            i += 1
        }
        return total > 18_900_000_000 ? (.exhausted, total) : (.success, total)
    }

    public mutating func check(_ layers: UnsafeBufferPointer<ScanoutLayer>) -> DriverStatus { validate(layers).0 }

    mutating func program(_ l: ScanoutLayer, _ n: Int) -> UInt32 {
        let pipe = 4 + n, b = DPULayout.pipe(pipe), s = l.surface
        let (code, unpack) = DPULayout.format(s.format)
        let size = DPULayout.size(l.source)
        mdp.write32(size, b); mdp.write32(DPULayout.xy(l.source), b + 8)
        mdp.write32(size, b + 0xc); mdp.write32(DPULayout.xy(l.target), b + 0x10)
        mdp.write32(UInt32(s.buffer.device), b + 0x14)
        mdp.write32(0, b + 0x18); mdp.write32(0, b + 0x1c); mdp.write32(0, b + 0x20)
        mdp.write32(s.stride, b + 0x24); mdp.write32(0, b + 0x28)
        mdp.write32(code, b + 0x30); mdp.write32(unpack, b + 0x34)
        var e: UInt64 = 0x100
        while e <= 0x120 { mdp.write32(0, b + e); mdp.write32(0, b + e + 4); mdp.write32(size, b + e + 8); e += 0x10 }

        let fg = UInt32(l.opacity) * 0x3ff / 0xff
        var op: UInt32 = 0x100, bg = 0x3ff - fg
        if s.format.hasAlpha && n > 0 {
            // Premultiplied alpha.
            if l.opacity == 255 { op = 0x600; bg = 0 } else { op = 0x1a00; bg = fg }
        }
        var i = 0
        while i < 2 {
            if path.mixers & DPULayout.bit(i) != 0 {
                let st = DPULayout.mixer(i) + 0x40 + UInt64(n) * 0x30
                mdp.write32(fg << 16 | bg, st + 8); mdp.write32(op | 0x4000_0000, st)
                mdp.write32(0xc000 | DPULayout.select(pipe), st + 4)
            }
            i += 1
        }
        return DPULayout.active(pipe)
    }

    public mutating func commit(_ layers: UnsafeBufferPointer<ScanoutLayer>, fence f: UInt64) -> DriverStatus {
        let (status, bw) = validate(layers)
        guard status == .success else { return status }
        _ = presented()
        guard pending == 0 else { return .busy }
        var flush: UInt32 = 0, i = 0
        while i < layers.count { dma.syncForDevice(layers[i].surface.buffer); i += 1 }
        if state == .adopted {
            let s = layers[0].surface
            startCounting()
            i = 0
            while i < path.pipeCount {
                let p = path.pipes[i]
                mdp.write32(UInt32(s.buffer.device) + p.offset, p.addressReg)
                if p.rect == 0 { mdp.modify32(p.base + 0x24, clear: 0xffff, set: s.stride) }
                else { mdp.modify32(p.base + 0x24, clear: 0xffff_0000, set: s.stride << 16) }
                path.pipes[i].address = UInt32(s.buffer.device) + p.offset
                path.pipes[i].stride = s.stride
                flush |= DPULayout.flush(pipe: p.index)
                i += 1
            }
        } else {
            var active: UInt32 = 0
            i = 0
            while i < 2 {
                if i < layers.count { active |= program(layers[i], i) }
                else {
                    var m = 0
                    while m < 2 {
                        if path.mixers & DPULayout.bit(m) != 0 {
                            let st = DPULayout.mixer(m) + 0x40 + UInt64(i) * 0x30
                            mdp.write32(0, st); mdp.write32(0xc0c0, st + 4)
                        }
                        m += 1
                    }
                }
                flush |= DPULayout.flush(pipe: 4 + i)
                if path.mixers & DPULayout.bit(i) != 0 { flush |= DPULayout.flush(mixer: i) }
                i += 1
            }
            mdp.write32(active, ctl + 0xfc); mdp.write32(active, ctl + 0x12c)
            if layers.count > 0 {
                path.format = layers[0].surface.format
                path.pipes[0] = readPipe(4, 0).0; path.pipeCount = 1
            } else { path.pipeCount = 0 }
        }
        bandwidth = bw
        fence = f; pending = flush
        mdp.barrier()
        if state != .prepared { mdp.write32(flush, ctl + 0x18) }
        return .success
    }

    /// Advances the vblank count and retires a latched flip.
    public mutating func poll() {
        guard state == .adopted || state == .running else { return }
        if counting {
            let now = mdp.read32(intf + 0xac)
            vblanks &+= UInt64(now &- lastFrame)
            lastFrame = now
        }
        let under = DPULayout.bit(Int(DPULayout.vsync[path.interface])) >> 1
        if state == .running && mdp.read32(0x14) & under != 0 { mdp.write32(under, 0x18); underruns &+= 1 }
        // The control path clears flush bits when it latches them at vblank.
        if pending != 0 && mdp.read32(ctl + 0x18) & pending == 0 { pending = 0; done = fence }
    }

    public mutating func presented() -> UInt64 { poll(); return done }

    mutating func startCounting() {
        guard !counting, state == .adopted else { return }
        mdp.write32(3, intf + 0xa8)
        counting = true
        lastFrame = mdp.read32(intf + 0xac)
    }

    public mutating func waitForVblank(microseconds: UInt64 = 100_000) -> Bool {
        startCounting()
        poll()
        let before = vblanks
        var me = self, c = clock
        let ok = c.wait(microseconds: microseconds) { me.poll(); return me.vblanks != before }
        me.clock = c
        self = me
        return ok
    }

    public mutating func waitForFlip(microseconds: UInt64 = 100_000) -> DriverStatus {
        var me = self, c = clock
        let ok = c.wait(microseconds: microseconds) { me.poll(); return me.pending == 0 }
        me.clock = c
        self = me
        if ok { return .success }
        trace.at("dpu-flip")
        return trace.fail(.timedOut, mdp.read32(ctl + 0x18))
    }

    public func write(_ w: inout TextWriter) {
        w.text("dpu"); trace.write(&w)
        w.kv("rev", hex: UInt64(revision)); w.kv("ctl", path.control); w.kv("intf", path.interface)
        w.kv("mixers", hex: UInt64(path.mixers)); w.kv("stage", path.stage + 1)
        w.kv("pipe", path.pipes[0].index); w.kv("pipes", path.pipeCount); w.kv("addr", hex: UInt64(path.address))
        w.kv("w", UInt64(path.width)); w.kv("h", UInt64(path.height)); w.kv("vblanks", vblanks)
        if underruns > 0 { w.kv("underruns", UInt64(underruns)) }
    }
}
