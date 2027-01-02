public enum SurfaceFormat: UInt8 {
    case xrgb8888, argb8888, xbgr8888, rgb565, xrgb2101010

    public var bytes: UInt32 { self == .rgb565 ? 2 : 4 }
    public var hasAlpha: Bool { self == .argb8888 }
    public var fourCC: UInt32 {
        switch self {
        case .xrgb8888: return Bytes.tag("XR24")
        case .argb8888: return Bytes.tag("AR24")
        case .xbgr8888: return Bytes.tag("XB24")
        case .rgb565: return Bytes.tag("RG16")
        case .xrgb2101010: return Bytes.tag("XR30")
        }
    }
}

public struct SurfaceRect: Equatable {
    public var x: Int32, y: Int32, width: Int32, height: Int32
    public init(_ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32) { self.x = x; self.y = y; width = w; height = h }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public func fits(_ w: UInt32, _ h: UInt32) -> Bool {
        !isEmpty && x >= 0 && y >= 0 && Int64(x) + Int64(width) <= Int64(w) && Int64(y) + Int64(height) <= Int64(h)
    }
    public func union(_ o: SurfaceRect) -> SurfaceRect {
        if isEmpty { return o }
        if o.isEmpty { return self }
        let l = min(x, o.x), t = min(y, o.y)
        let r = max(Int64(x) + Int64(width), Int64(o.x) + Int64(o.width))
        let b = max(Int64(y) + Int64(height), Int64(o.y) + Int64(o.height))
        return SurfaceRect(l, t, Int32(clamping: r - Int64(l)), Int32(clamping: b - Int64(t)))
    }
}

public struct VideoTiming: Equatable {
    public var pixelKHz: UInt32
    public var width: UInt16, height: UInt16
    public var hFront: UInt16, hSync: UInt16, hBack: UInt16
    public var vFront: UInt16, vSync: UInt16, vBack: UInt16
    public var hPositive = true, vPositive = true

    public init(pixelKHz: UInt32, width: UInt16, height: UInt16, h: (UInt16, UInt16, UInt16), v: (UInt16, UInt16, UInt16)) {
        self.pixelKHz = pixelKHz; self.width = width; self.height = height
        (hFront, hSync, hBack) = h; (vFront, vSync, vBack) = v
    }

    public var hTotal: UInt32 { UInt32(width) + UInt32(hFront) + UInt32(hSync) + UInt32(hBack) }
    public var vTotal: UInt32 { UInt32(height) + UInt32(vFront) + UInt32(vSync) + UInt32(vBack) }
    public var isValid: Bool { pixelKHz > 0 && width > 0 && height > 0 && hSync > 0 && vSync > 0 }
    public var milliHertz: UInt32 { isValid ? UInt32(min(UInt64(pixelKHz) * 1_000_000 / (UInt64(hTotal) * UInt64(vTotal)), 10_000_000)) : 0 }
    public var mode: DisplayOutputMode { DisplayOutputMode(width: UInt32(width), height: UInt32(height), refreshMilliHertz: milliHertz) }
    public func kilobitsPerSecond(bpp: UInt32 = 24) -> UInt64 { UInt64(pixelKHz) * UInt64(bpp) }

    /// Parses an 18-byte EDID detailed timing.
    init?(edid b: UnsafeRawBufferPointer) {
        let clk = UInt32(Bytes.r16(b, 0)) * 10
        guard b.count >= 18, clk > 0, b[17] & 0x80 == 0 else { return nil }
        func u(_ i: Int) -> UInt16 { UInt16(b[i]) }
        let w = u(2) | (u(4) & 0xf0) << 4, hb = u(3) | (u(4) & 0xf) << 8
        let h = u(5) | (u(7) & 0xf0) << 4, vb = u(6) | (u(7) & 0xf) << 8
        let hf = u(8) | (u(11) & 0xc0) << 2, hs = u(9) | (u(11) & 0x30) << 4
        let vf = u(10) >> 4 | (u(11) & 0xc) << 2, vs = u(10) & 0xf | (u(11) & 3) << 4
        guard hb >= hf + hs, vb >= vf + vs else { return nil }
        self.init(pixelKHz: clk, width: w, height: h, h: (hf, hs, hb - hf - hs), v: (vf, vs, vb - vf - vs))
        if b[17] & 0x18 == 0x18 { vPositive = b[17] & 4 != 0; hPositive = b[17] & 2 != 0 }
        guard isValid else { return nil }
    }

    /// Parses a 20-byte DisplayID timing.
    init?(displayID b: UnsafeRawBufferPointer, fine: Bool) {
        guard b.count >= 20 else { return nil }
        func u(_ i: Int) -> UInt16 { Bytes.r16(b, i) & 0x7fff &+ 1 }
        let raw = (Bytes.r32(b, 0) & 0xff_ffff) + 1
        let hf = u(8), hs = u(10), hb = u(6), vb = u(14), vf = u(16), vs = u(18)
        guard UInt32(hb) >= UInt32(hf) + UInt32(hs), UInt32(vb) >= UInt32(vf) + UInt32(vs) else { return nil }
        self.init(pixelKHz: fine ? raw : raw * 10, width: u(4), height: u(12),
                  h: (hf, hs, hb - hf - hs), v: (vf, vs, vb - vf - vs))
        hPositive = b[9] & 0x80 != 0; vPositive = b[17] & 0x80 != 0
    }
}

public struct DisplayDescription {
    public var vendor: UInt16
    public var product: UInt16
    public var widthMM: UInt16
    public var heightMM: UInt16
    public var bitsPerColor: UInt8 = 8
    public var name = HardwareName()
    /// The longest free-text descriptor. Many laptop panels put their part
    /// number there and carry no name.
    public var model = HardwareName()
    /// Peak and full-frame luminance from the HDR block, in nits. Zero when unknown.
    public var peakNits: UInt16 = 0
    public var sustainedNits: UInt16 = 0
    public var minHertz: UInt16 = 0
    public var maxHertz: UInt16 = 0
    public var hasAudio = false
    public var hasHDR = false
    public private(set) var timings: FixedList<VideoTiming>

    static func intact(_ b: UnsafeRawBufferPointer) -> Bool {
        var s: UInt8 = 0, i = 0
        while i < 128 { s &+= b[i]; i += 1 }
        return s == 0
    }

    /// CTA-861 luminance code: 50 * 2^(code / 32) nits.
    static func nits(_ code: UInt8) -> UInt16 {
        let steps: [32 of UInt32] = [50000, 51095, 52214, 53357, 54525, 55719, 56939, 58186, 59460, 60762, 62093, 63453,
            64842, 66262, 67713, 69195, 70711, 72259, 73841, 75458, 77111, 78799, 80525, 82288, 84090, 85931,
            87813, 89735, 91700, 93708, 95760, 97857]
        return code == 0 ? 0 : UInt16(((steps[Int(code) & 31] << UInt32(code >> 5)) + 500) / 1000)
    }

    mutating func add(_ t: VideoTiming?) {
        guard let t, timings.firstIndex({ $0 == t }) == nil else { return }
        timings.append(t)
    }

    /// Parses EDID with CTA and DisplayID extensions. The first timing is
    /// the preferred one.
    public init?(edid: UnsafeRawBufferPointer, storage: UnsafeMutableBufferPointer<VideoTiming>) {
        guard edid.count >= 128, Bytes.r64(edid, 0) == 0x00ff_ffff_ffff_ff00, edid[18] == 1, Self.intact(edid) else { return nil }
        vendor = Bytes.r16be(edid, 8); product = Bytes.r16(edid, 10)
        widthMM = UInt16(edid[21]) * 10; heightMM = UInt16(edid[22]) * 10
        timings = FixedList(storage)
        if edid[19] >= 4 && edid[20] & 0x80 != 0 {
            let d = (edid[20] >> 4) & 7
            if d >= 1 && d <= 6 { bitsPerColor = 4 + d * 2 }
        }
        var o = 54
        while o < 126 {
            let d = Bytes.part(edid, o, 18)
            o += 18
            if let t = VideoTiming(edid: d) {
                if timings.count == 0 {
                    let w = UInt16(d[12]) | UInt16(d[14] & 0xf0) << 4, h = UInt16(d[13]) | UInt16(d[14] & 0xf) << 8
                    if w > 0 && h > 0 { widthMM = w; heightMM = h }
                }
                add(t)
            } else if d[0] == 0 && d[1] == 0 && d[3] == 0xfc {
                var i = 5
                while i < 18 && d[i] != 10 { name.append(d[i] > 0x20 && d[i] < 0x7f ? d[i] : 0x5f); i += 1 }
            } else if d[0] == 0 && d[1] == 0 && d[3] == 0xfe {
                var end = 5
                while end < 18 && d[end] != 10 && d[end] != 0 { end += 1 }
                while end > 5 && d[end - 1] == 0x20 { end -= 1 }
                if end - 5 > Int(model.count) {
                    model = HardwareName()
                    var i = 5
                    while i < end { model.append(d[i] > 0x20 && d[i] < 0x7f ? d[i] : 0x5f); i += 1 }
                }
            } else if d[0] == 0 && d[1] == 0 && d[3] == 0xfd {
                minHertz = UInt16(d[5]) + (d[4] & 1 != 0 ? 255 : 0)
                maxHertz = UInt16(d[6]) + (d[4] & 2 != 0 ? 255 : 0)
            }
        }
        var k = 1
        while k <= Int(edid[126]) && (k + 1) * 128 <= edid.count {
            let e = Bytes.part(edid, k * 128, 128)
            k += 1
            guard Self.intact(e) else { continue }
            if e[0] == 2 {
                if e[3] & 0x40 != 0 { hasAudio = true }
                let end = Int(e[2])
                guard end >= 4 && end <= 127 else { continue }
                var i = 4
                while i < end {
                    let tag = e[i] >> 5, n = Int(e[i] & 0x1f)
                    guard i + 1 + n <= end else { break }
                    if tag == 7 && n >= 1 && e[i + 1] == 6 {
                        hasHDR = true
                        if n >= 4 { peakNits = Self.nits(e[i + 4]) }
                        if n >= 5 { sustainedNits = Self.nits(e[i + 5]) }
                    }
                    i += 1 + n
                }
                i = end
                while i + 18 <= 127 { add(VideoTiming(edid: Bytes.part(e, i, 18))); i += 18 }
            } else if e[0] == 0x70 {
                let end = min(5 + Int(e[2]), 127)
                var i = 5
                while i + 3 <= end {
                    let tag = e[i], n = Int(e[i + 2])
                    guard i + 3 + n <= end else { break }
                    if tag == 3 || tag == 0x22 {
                        var j = 0
                        while j + 20 <= n { add(VideoTiming(displayID: Bytes.part(e, i + 3 + j, 20), fine: tag == 0x22)); j += 20 }
                    }
                    i += 3 + n
                }
            }
        }
    }

    public var preferred: VideoTiming? { timings.at(0) }
}

public struct DisplayPortLink: Equatable {
    /// Per-lane rate in units of 10 Mbit/s.
    public var rate: UInt32
    public var lanes: UInt8

    public init(rate: UInt32, lanes: UInt8) { self.rate = rate; self.lanes = lanes }

    public init?(dpcd b: UnsafeRawBufferPointer) {
        guard b.count >= 3, b[0] >= 0x10 else { return nil }
        rate = UInt32(b[1]) * 27; lanes = b[2] & 0x1f
        guard rate > 0, lanes == 1 || lanes == 2 || lanes == 4 else { return nil }
    }

    /// Usable payload after 8b/10b coding.
    public var capacity: UInt64 { UInt64(rate) * 8000 * UInt64(lanes) }
    public func carries(_ t: VideoTiming, bpp: UInt32 = 24) -> Bool { t.kilobitsPerSecond(bpp: bpp) <= capacity }

    /// The slowest standard configuration that fits within `limit`.
    public static func choose(_ t: VideoTiming, bpp: UInt32 = 24, limit: DisplayPortLink) -> DisplayPortLink? {
        var i = 0
        while i < 4 {
            let r: UInt32 = i == 0 ? 162 : i == 1 ? 270 : i == 2 ? 540 : 810
            var l: UInt8 = 1
            while r <= limit.rate && l <= limit.lanes {
                let c = DisplayPortLink(rate: r, lanes: l)
                if c.carries(t, bpp: bpp) { return c }
                l *= 2
            }
            i += 1
        }
        return nil
    }
}

public protocol DisplayPortAux {
    mutating func read(_ address: UInt32, into out: UnsafeMutableRawBufferPointer) -> DriverStatus
    mutating func write(_ address: UInt32, _ data: UnsafeRawBufferPointer) -> DriverStatus
    mutating func readEDID(into out: UnsafeMutableRawBufferPointer) -> Int?
}

public protocol BacklightDriver {
    var maximum: UInt32 { get }
    mutating func set(_ level: UInt32) -> DriverStatus
}

public extension BacklightDriver {
    /// Maps a perceived percentage onto a roughly quadratic curve.
    mutating func set(percent: UInt8) -> DriverStatus {
        let p = UInt64(min(percent, 100))
        return set(p == 0 ? 0 : UInt32(max(1, UInt64(maximum) * p * p / 10_000)))
    }
}

public struct ScanoutSurface {
    public var buffer: DMABuffer
    public var format: SurfaceFormat
    public var width: UInt32, height: UInt32, stride: UInt32

    public init?(_ b: DMABuffer, _ f: SurfaceFormat, _ w: UInt32, _ h: UInt32, stride: UInt32) {
        buffer = b; format = f; width = w; height = h; self.stride = stride
        guard isValid else { return nil }
    }

    /// The fields are mutable, so engines recheck them before use.
    public var isValid: Bool {
        width > 0 && height > 0 && width <= 16384 && height <= 16384 && stride >= width * format.bytes
            && UInt64(stride) * UInt64(height) <= buffer.length
    }
}

public struct ScanoutLayer {
    public var surface: ScanoutSurface
    public var source: SurfaceRect
    public var target: SurfaceRect
    public var opacity: UInt8 = 255
    public init(_ s: ScanoutSurface, source: SurfaceRect? = nil, target: SurfaceRect? = nil) {
        surface = s
        self.source = source ?? SurfaceRect(0, 0, Int32(clamping: s.width), Int32(clamping: s.height))
        self.target = target ?? self.source
    }
}

public protocol ScanoutEngine {
    var layerLimit: Int { get }
    func supports(_ f: SurfaceFormat) -> Bool
    mutating func enable(_ t: VideoTiming) -> DriverStatus
    mutating func disable() -> DriverStatus
    /// Dry run of bandwidth and scaling limits.
    mutating func check(_ layers: UnsafeBufferPointer<ScanoutLayer>) -> DriverStatus
    mutating func commit(_ layers: UnsafeBufferPointer<ScanoutLayer>, fence: UInt64) -> DriverStatus
    mutating func presented() -> UInt64
}

/// Validates compositions and keeps at most one flip in flight.
public struct ScanoutPipeline<E: ScanoutEngine> {
    public var engine: E
    public private(set) var timing: VideoTiming?
    public private(set) var fences = FenceTimeline()
    public init(engine: E) { self.engine = engine }

    public mutating func enable(_ t: VideoTiming) -> DriverStatus {
        guard t.isValid else { return .invalidArgument }
        let s = engine.enable(t)
        if s == .success { timing = t; fences.abandon() }
        return s
    }

    public mutating func disable() -> DriverStatus {
        let s = engine.disable()
        if s == .success { timing = nil; fences.abandon() }
        return s
    }

    public mutating func check(_ layers: UnsafeBufferPointer<ScanoutLayer>) -> DriverStatus {
        guard let t = timing else { return .notReady }
        guard layers.count <= engine.layerLimit else { return .exhausted }
        var i = 0
        while i < layers.count {
            let l = layers[i]
            guard l.source.fits(l.surface.width, l.surface.height), l.target.fits(UInt32(t.width), UInt32(t.height))
            else { return .invalidArgument }
            guard engine.supports(l.surface.format) else { return .unsupported }
            i += 1
        }
        return engine.check(layers)
    }

    public mutating func poll() -> Bool {
        fences.signal(engine.presented())
        return fences.pending == 0
    }

    public mutating func present(_ layers: UnsafeBufferPointer<ScanoutLayer>) -> DriverStatus {
        guard poll() else { return .busy }
        var s = check(layers)
        guard s == .success else { return s }
        s = engine.commit(layers, fence: fences.issued + 1)
        if s == .success { _ = fences.issue() }
        return s
    }
}

/// The framebuffer firmware left running.
public struct FirmwareFramebuffer<Light: BacklightDriver>: ScanoutEngine, DisplayController {
    public let surface: ScanoutSurface
    public var light: Light
    var done: UInt64 = 0
    public init(_ s: ScanoutSurface, light: Light) { surface = s; self.light = light }

    public var layerLimit: Int { 1 }
    public func supports(_ f: SurfaceFormat) -> Bool { f == surface.format }
    /// A nominal 60 Hz timing; firmware does not report the real one.
    public var timing: VideoTiming {
        let w = min(surface.width, 16384), h = min(surface.height, 16384)
        return VideoTiming(pixelKHz: max(1, ((w + 2) * (h + 2) * 60 + 500) / 1000),
                           width: UInt16(w), height: UInt16(h), h: (1, 1, 0), v: (1, 1, 0))
    }
    public mutating func enable(_ t: VideoTiming) -> DriverStatus {
        guard surface.isValid else { return .invalidArgument }
        return UInt32(t.width) == surface.width && UInt32(t.height) == surface.height ? .success : .unsupported
    }
    public mutating func disable() -> DriverStatus { .unsupported }
    public mutating func check(_ l: UnsafeBufferPointer<ScanoutLayer>) -> DriverStatus {
        guard l.count == 1 else { return .unsupported }
        let s = l[0].surface, r = l[0].source
        guard surface.isValid, s.isValid, r.fits(s.width, s.height) else { return .invalidArgument }
        guard supports(s.format), r == l[0].target, l[0].opacity == 255 else { return .unsupported }
        return r.fits(surface.width, surface.height) ? .success : .invalidArgument
    }
    public mutating func commit(_ l: UnsafeBufferPointer<ScanoutLayer>, fence: UInt64) -> DriverStatus {
        let status = check(l)
        guard status == .success else { return status }
        let s = l[0].surface, r = l[0].source
        if s.buffer.device != surface.buffer.device {
            let x = Int(r.x) * Int(s.format.bytes), n = Int(r.width) * Int(s.format.bytes)
            var y = Int(r.y)
            while y < Int(r.y) + Int(r.height) {
                _ = Bytes.move(Bytes.part(Bytes.frozen(s.buffer.cpu), y * Int(s.stride) + x, n), into: surface.buffer.cpu,
                           at: y * Int(surface.stride) + x)
                y += 1
            }
        }
        done = fence
        return .success
    }
    public mutating func presented() -> UInt64 { done }

    public var outputCount: Int { 1 }
    public mutating func isConnected(output: Int) -> Bool { output == 0 }
    public mutating func mode(output: Int, index: Int) -> DisplayOutputMode? {
        output == 0 && index == 0 ? DisplayOutputMode(width: surface.width, height: surface.height, refreshMilliHertz: 60_000) : nil
    }
    public mutating func setMode(output: Int, _ m: DisplayOutputMode) -> DriverStatus {
        m == mode(output: output, index: 0) ? .success : .unsupported
    }
    public mutating func setBacklight(output: Int, percent: UInt8) -> DriverStatus {
        output == 0 ? light.set(percent: percent) : .invalidArgument
    }
}
