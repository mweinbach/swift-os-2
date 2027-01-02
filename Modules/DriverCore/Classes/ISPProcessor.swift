/// 3x3 color correction in Q10 fixed point, row major.
public struct ISPColorMatrix: Equatable {
    var m = [9 of Int32](repeating: 0)

    public static func == (a: ISPColorMatrix, b: ISPColorMatrix) -> Bool {
        var i = 0
        while i < 9 { if a.m[i] != b.m[i] { return false }; i += 1 }
        return true
    }

    public static var identity: ISPColorMatrix { ISPColorMatrix(1024, 0, 0, 0, 1024, 0, 0, 0, 1024) }
    /// A moderate correction typical of small Bayer sensors.
    public static var typical: ISPColorMatrix { ISPColorMatrix(1536, -410, -102, -256, 1434, -154, -51, -461, 1536) }

    public init(_ rr: Int32, _ rg: Int32, _ rb: Int32, _ gr: Int32, _ gg: Int32, _ gb: Int32, _ br: Int32, _ bg: Int32, _ bb: Int32) {
        m[0] = rr; m[1] = rg; m[2] = rb; m[3] = gr; m[4] = gg; m[5] = gb; m[6] = br; m[7] = bg; m[8] = bb
    }

    public subscript(_ i: Int) -> Int32 { i >= 0 && i < 9 ? m[i] : 0 }
    var isValid: Bool { var i = 0; while i < 9 { if m[i] > 16384 || m[i] < -16384 { return false }; i += 1 }; return true }
}

public enum ISPGamma: UInt8 { case srgb, linear }

/// Fixed-point Bayer processing on the CPU. Works on plain memory and knows
/// nothing about capture hardware.
///
/// Stages: unpack, black level, white balance, demosaic, color matrix,
/// gamma, output encoding. Smaller outputs are an integer downscale of a
/// centered crop. Bayer outputs are a centered crop of untouched samples.
public struct ISPProcessor {
    public private(set) var input: ImageLayout?
    public private(set) var output: ImageLayout?
    public private(set) var settings = ISPSettings()
    public private(set) var matrix = ISPColorMatrix.identity
    public private(set) var gamma = ISPGamma.srgb
    /// Input pixels per output pixel along each axis.
    public private(set) var scale = 1
    var left = 0, top = 0
    var bits = 10, packed = true
    /// Index of the red sample within a 2x2 quad.
    var redAt = 0
    var gain = (Int32(4096), Int32(4096), Int32(4096))
    var black: Int32 = 0
    let rows: UnsafeMutablePointer<UInt16>
    let curve: UnsafeMutablePointer<UInt16>
    let maxWidth: Int

    static var ringRows: Int { 8 }
    /// Scratch bytes needed for inputs up to `width` pixels wide.
    public static func scratchBytes(width: Int) -> Int { (min(max(width, 0), 16384) + 8) * ringRows * 2 + 2048 + 64 }

    public init?(arena: inout StorageArena, maxWidth: Int = 4096) {
        guard maxWidth >= 4, maxWidth <= 16384,
              let r = arena.table(UInt16.self, (maxWidth + 8) * Self.ringRows).baseAddress,
              let c = arena.table(UInt16.self, 1024).baseAddress else { return nil }
        rows = r; curve = c; self.maxWidth = maxWidth
        buildCurve(); update()
    }

    static func describe(_ f: ImageFormat) -> (order: BayerOrder, bits: Int, packed: Bool)? {
        switch f {
        case .bayer(let o, let b): return (o, Int(b), false)
        case .packedBayer(let o, let b): return (o, Int(b), true)
        default: return nil
        }
    }

    public mutating func configure(input i: ImageLayout, output o: ImageLayout) -> DriverStatus {
        guard let d = Self.describe(i.format), Int(i.width) <= maxWidth, i.width >= 4, i.height >= 4 else { return .unsupported }
        guard o.width <= i.width, o.height <= i.height else { return .unsupported }
        var s = 1, group = 2
        if let e = Self.describe(o.format) {
            guard e.order == d.order, e.bits == d.bits, !e.packed || d.packed else { return .unsupported }
            if d.packed { group = 4 }
        } else {
            s = min(Int(i.width / o.width), Int(i.height / o.height), 16)
        }
        input = i; output = o; scale = s; bits = d.bits; packed = d.packed
        switch d.order { case .rggb: redAt = 0; case .grbg: redAt = 1; case .gbrg: redAt = 2; case .bggr: redAt = 3 }
        left = (Int(i.width) - Int(o.width) * s) / 2 / group * group
        top = (Int(i.height) - Int(o.height) * s) / 2 & ~1
        return .success
    }

    /// `blackLevel` is in 10-bit units whatever the input depth.
    public mutating func apply(_ s: ISPSettings) -> DriverStatus {
        guard s.blackLevel < 1024, s.balance.red <= 16384, s.balance.green <= 16384, s.balance.blue <= 16384 else { return .invalidArgument }
        settings = s; update()
        return .success
    }

    public mutating func setMatrix(_ m: ISPColorMatrix) -> DriverStatus {
        guard m.isValid else { return .invalidArgument }
        matrix = m
        return .success
    }

    public mutating func setGamma(_ g: ISPGamma) { gamma = g; buildCurve() }

    mutating func update() {
        black = Int32(settings.blackLevel) * 4
        let span = 4095 - black
        func g(_ v: UInt16) -> Int32 { Int32(min(Int64(v) * 4 * 4095 / Int64(span), 1 << 18)) }
        gain = (g(settings.balance.red), g(settings.balance.green), g(settings.balance.blue))
    }

    // sRGB transfer function, 10-bit output at 1/256 steps.
    static let srgb: [257 of UInt16] = [
        0, 51, 87, 113, 135, 153, 170, 185, 198, 211, 223, 235, 245, 256, 265, 275,
        284, 292, 301, 309, 317, 324, 332, 339, 346, 353, 360, 366, 373, 379, 385, 392,
        398, 403, 409, 415, 420, 426, 431, 436, 442, 447, 452, 457, 462, 467, 472, 476,
        481, 486, 490, 495, 499, 504, 508, 512, 517, 521, 525, 529, 533, 537, 541, 545,
        549, 553, 557, 561, 565, 569, 572, 576, 580, 584, 587, 591, 594, 598, 601, 605,
        608, 612, 615, 619, 622, 625, 629, 632, 635, 639, 642, 645, 648, 652, 655, 658,
        661, 664, 667, 670, 673, 676, 679, 682, 685, 688, 691, 694, 697, 700, 703, 706,
        709, 711, 714, 717, 720, 723, 725, 728, 731, 734, 736, 739, 742, 744, 747, 750,
        752, 755, 758, 760, 763, 765, 768, 770, 773, 775, 778, 781, 783, 786, 788, 790,
        793, 795, 798, 800, 803, 805, 808, 810, 812, 815, 817, 819, 822, 824, 826, 829,
        831, 833, 836, 838, 840, 843, 845, 847, 849, 852, 854, 856, 858, 860, 863, 865,
        867, 869, 871, 874, 876, 878, 880, 882, 884, 886, 889, 891, 893, 895, 897, 899,
        901, 903, 905, 907, 909, 911, 913, 915, 918, 920, 922, 924, 926, 928, 930, 932,
        934, 936, 938, 939, 941, 943, 945, 947, 949, 951, 953, 955, 957, 959, 961, 963,
        965, 966, 968, 970, 972, 974, 976, 978, 980, 981, 983, 985, 987, 989, 991, 993,
        994, 996, 998, 1000, 1002, 1003, 1005, 1007, 1009, 1011, 1012, 1014, 1016, 1018, 1019, 1021,
        1023
    ]

    func buildCurve() {
        var i = 0
        while i < 1024 {
            if gamma == .linear { curve[i] = UInt16(i) } else {
                let a = Int(Self.srgb[i >> 2]), b = Int(Self.srgb[(i >> 2) + 1])
                curve[i] = UInt16(a + (b - a) * (i & 3) / 4)
            }
            i += 1
        }
    }

    // MARK: Samples

    @inline(__always) func color(_ x: Int, _ y: Int) -> Int {
        let q = (y & 1) << 1 | (x & 1)
        return q == redAt ? 0 : q == 3 - redAt ? 2 : 1
    }

    @inline(__always) func gainOf(_ c: Int) -> Int32 { c == 0 ? gain.0 : c == 1 ? gain.1 : gain.2 }

    /// One raw sample at its native depth.
    @inline(__always) func sample(_ row: UnsafePointer<UInt8>, _ x: Int) -> Int32 {
        if !packed { return min(Int32(row[x * 2]) | Int32(row[x * 2 + 1]) << 8, (1 << Int32(bits)) - 1) }
        switch bits {
        case 10:
            let g = row + (x >> 2) * 5, k = x & 3
            return Int32(g[k]) << 2 | (Int32(g[4]) >> Int32(k * 2)) & 3
        case 12:
            let g = row + (x >> 1) * 3, k = x & 1
            return Int32(g[k]) << 4 | (Int32(g[2]) >> Int32(k * 4)) & 15
        case 14:
            let g = row + (x >> 2) * 7, k = x & 3
            let t = Int32(g[4]) | Int32(g[5]) << 8 | Int32(g[6]) << 16
            return Int32(g[k]) << 6 | (t >> Int32(k * 6)) & 63
        default: return Int32(row[x])
        }
    }

    @inline(__always) func wide(_ v: Int32) -> Int32 { bits >= 12 ? v >> Int32(bits - 12) : v << Int32(12 - bits) }

    @inline(__always) func level(_ v: Int32, _ g: Int32) -> Int32 {
        let d = wide(v) - black
        return d <= 0 ? 0 : min((d * g) >> 12, 4095)
    }

    /// Loads row `y` of the crop, leveled, with two padding samples on each
    /// side. Padding repeats samples of the same Bayer phase.
    func load(_ src: UnsafePointer<UInt8>, _ y: Int, _ w: Int, _ h: Int, _ stride: Int) -> UnsafeMutablePointer<UInt16> {
        let r = rows + ((y + 8) & 7) * (maxWidth + 8) + 2
        let sy = y < 0 ? y + 2 : y >= h ? y - 2 : y
        let line = src + (top + sy) * stride
        let g0 = gainOf(color(0, sy)), g1 = gainOf(color(1, sy))
        var x = 0
        while x < w {
            r[x] = UInt16(truncatingIfNeeded: level(sample(line, left + x), g0))
            r[x + 1] = UInt16(truncatingIfNeeded: level(sample(line, left + x + 1), g1))
            x += 2
        }
        r[-2] = r[0]; r[-1] = r[1]; r[w] = r[w - 2]; r[w + 1] = r[w - 1]
        return r
    }

    @inline(__always) func row(_ y: Int) -> UnsafeMutablePointer<UInt16> { rows + ((y + 8) & 7) * (maxWidth + 8) + 2 }

    // MARK: Color

    @inline(__always) func encode(_ v: Int32) -> Int32 { Int32(curve[Int(min(max(v, 0), 4095) >> 2)]) }

    /// Linear 12-bit RGB to gamma-encoded 10-bit RGB.
    @inline(__always) func shade(_ r: Int32, _ g: Int32, _ b: Int32) -> (Int32, Int32, Int32) {
        (encode((matrix.m[0] * r + matrix.m[1] * g + matrix.m[2] * b + 512) >> 10),
         encode((matrix.m[3] * r + matrix.m[4] * g + matrix.m[5] * b + 512) >> 10),
         encode((matrix.m[6] * r + matrix.m[7] * g + matrix.m[8] * b + 512) >> 10))
    }

    @inline(__always) static func luma(_ c: (Int32, Int32, Int32)) -> Int32 { (306 * c.0 + 601 * c.1 + 117 * c.2 + 512) >> 10 }
    // BT.601 limited range.
    @inline(__always) static func y8(_ c: (Int32, Int32, Int32)) -> UInt8 { UInt8(truncatingIfNeeded: 16 + ((luma(c) * 219 + 512) >> 10)) }
    @inline(__always) static func u8(_ c: (Int32, Int32, Int32)) -> UInt8 {
        UInt8(clamping: 128 + (((-173 * c.0 - 339 * c.1 + 512 * c.2) * 224 / 1024 + 512) >> 10))
    }
    @inline(__always) static func v8(_ c: (Int32, Int32, Int32)) -> UInt8 {
        UInt8(clamping: 128 + (((512 * c.0 - 429 * c.1 - 83 * c.2) * 224 / 1024 + 512) >> 10))
    }

    // MARK: Demosaic

    /// Bilinear interpolation at one site of the loaded rows.
    @inline(__always) func demosaic(_ x: Int, _ y: Int, _ filter: Int32) -> (Int32, Int32, Int32) {
        let p = row(y) + x, u = row(y - 1) + x, d = row(y + 1) + x
        var c = Int32(p[0])
        if filter != 0 {
            // Same-color neighbors lie two samples away.
            let mean = (Int32(p[-2]) + Int32(p[2]) + Int32(row(y - 2)[x]) + Int32(row(y + 2)[x])) >> 2
            let diff = c - mean
            if filter < 0 {
                if abs(diff) < 256 { c -= (diff * -filter) >> 8 }
            } else if abs(diff) > 16 { c = min(max(c + ((diff * filter) >> 8), 0), 4095) }
        }
        let k = color(x, y)
        if k == 1 {
            let h = (Int32(p[-1]) + Int32(p[1])) >> 1, v = (Int32(u[0]) + Int32(d[0])) >> 1
            return color(x + 1, y) == 0 ? (h, c, v) : (v, c, h)
        }
        let g = (Int32(p[-1]) + Int32(p[1]) + Int32(u[0]) + Int32(d[0])) >> 2
        let o = (Int32(u[-1]) + Int32(u[1]) + Int32(d[-1]) + Int32(d[1])) >> 2
        return k == 0 ? (c, g, o) : (o, g, c)
    }

    /// Mean color of the quads under one downscaled pixel.
    func binned(_ src: UnsafePointer<UInt8>, _ x: Int, _ y: Int, _ stride: Int) -> (Int32, Int32, Int32) {
        let n = min(scale / 2, 2), x0 = left + ((x * scale) & ~1), y0 = top + ((y * scale) & ~1)
        var q = (Int32(0), Int32(0), Int32(0), Int32(0))
        var j = 0
        while j < n {
            let a = src + (y0 + j * 2) * stride, b = a + stride
            var i = 0
            while i < n {
                let sx = x0 + i * 2
                q.0 += sample(a, sx); q.1 += sample(a, sx + 1); q.2 += sample(b, sx); q.3 += sample(b, sx + 1)
                i += 1
            }
            j += 1
        }
        return quad(q, Int32(n * n))
    }

    func quad(_ q: (Int32, Int32, Int32, Int32), _ n: Int32) -> (Int32, Int32, Int32) {
        func at(_ i: Int) -> Int32 { (i == 0 ? q.0 : i == 1 ? q.1 : i == 2 ? q.2 : q.3) / n }
        let g = redAt == 0 || redAt == 3 ? at(1) + at(2) : at(0) + at(3)
        return (level(at(redAt), gain.0), level(g / 2, gain.1), level(at(3 - redAt), gain.2))
    }

    // MARK: Frames

    /// Processes one frame and returns its statistics.
    public func process(_ src: UnsafeRawBufferPointer, into dst: UnsafeMutableRawBufferPointer) -> ImageStatistics? {
        process(src, into: dst) {}
    }

    /// Calls `between` after every band of rows.
    func process(_ src: UnsafeRawBufferPointer, into dst: UnsafeMutableRawBufferPointer, between: () -> Void) -> ImageStatistics? {
        guard let i = input, let o = output, src.count >= Int(i.bytes), dst.count >= Int(o.bytes),
              let sp = src.baseAddress?.assumingMemoryBound(to: UInt8.self),
              let dp = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let w = Int(o.width), h = Int(o.height), ss = Int(i.stride), ds = Int(o.stride)
        let stats = measure(sp, ss, Int(o.width) * scale, Int(o.height) * scale)
        if let e = Self.describe(o.format) {
            let from = left * bits / 8, n = Int(o.format.rowBytes(o.width))
            var y = 0
            while y < h {
                let a = sp + (top + y) * ss, b = dp + y * ds
                if e.packed == packed { b.update(from: a + from, count: n) } else {
                    var x = 0
                    while x < w { let v = sample(a, left + x); b[x * 2] = UInt8(truncatingIfNeeded: v); b[x * 2 + 1] = UInt8(truncatingIfNeeded: v >> 8); x += 1 }
                }
                y += 1
                if y & 127 == 0 { between() }
            }
            return stats
        }
        let filter = Int32(settings.sharpen) - Int32(settings.denoise)
        let chroma = dp + ds * h
        if scale == 1 { var k = -2; while k < 2 { _ = load(sp, k, w, h, ss); k += 1 } }
        var y = 0
        while y < h {
            if scale == 1 { _ = load(sp, y + 2, w, h, ss); _ = load(sp, y + 3, w, h, ss) }
            let out0 = dp + y * ds, out1 = out0 + ds
            var x = 0
            while x < w {
                var sum = (Int32(0), Int32(0), Int32(0))
                var pair = (Int32(0), Int32(0), Int32(0))
                var k = 0
                while k < 4 {
                    let px = x + (k & 1), py = y + (k >> 1), out = k < 2 ? out0 : out1
                    let l = scale == 1 ? demosaic(px, py, filter) : binned(sp, px, py, ss)
                    let c = shade(l.0, l.1, l.2)
                    switch o.format {
                    case .rgbx8888:
                        let q = out + px * 4
                        q[0] = UInt8(truncatingIfNeeded: c.0 >> 2); q[1] = UInt8(truncatingIfNeeded: c.1 >> 2)
                        q[2] = UInt8(truncatingIfNeeded: c.2 >> 2); q[3] = 255
                    case .gray8: out[px] = UInt8(truncatingIfNeeded: Self.luma(c) >> 2)
                    case .nv12:
                        out[px] = Self.y8(c)
                        sum.0 += c.0; sum.1 += c.1; sum.2 += c.2
                    default:
                        out[px * 2] = Self.y8(c)
                        if k & 1 == 0 { pair = c } else {
                            let m = ((pair.0 + c.0) >> 1, (pair.1 + c.1) >> 1, (pair.2 + c.2) >> 1)
                            out[px * 2 - 1] = Self.u8(m); out[px * 2 + 1] = Self.v8(m)
                        }
                    }
                    k += 1
                }
                if o.format == .nv12 {
                    let m = (sum.0 >> 2, sum.1 >> 2, sum.2 >> 2), q = chroma + (y >> 1) * ds + x
                    q[0] = Self.u8(m); q[1] = Self.v8(m)
                }
                x += 2
            }
            y += 2
            if y & 31 == 0 { between() }
        }
        return stats
    }

    /// Samples a sparse grid. Luma is gamma encoded to match the exposure
    /// target; color means are linear after white balance and skip clipped
    /// or very dark samples.
    func measure(_ src: UnsafePointer<UInt8>, _ stride: Int, _ w: Int, _ h: Int) -> ImageStatistics {
        let stepX = max(w / 64, 2) & ~1, stepY = max(h / 48, 2) & ~1
        let clip = (Int32(1) << Int32(bits)) - (Int32(1) << Int32(bits - 5))
        var lum: UInt64 = 0, weight: UInt64 = 0, r: UInt64 = 0, g: UInt64 = 0, b: UInt64 = 0, n: UInt64 = 0
        var y = 0
        while y + 1 < h {
            let a = src + (top + y) * stride
            var x = 0
            while x + 1 < w {
                let sx = left + x
                let q = (sample(a, sx), sample(a, sx + 1), sample(a + stride, sx), sample(a + stride, sx + 1))
                let c = quad(q, 1)
                // The middle of the frame counts double.
                let wt: UInt64 = x >= w / 4 && x < w * 3 / 4 && y >= h / 4 && y < h * 3 / 4 ? 2 : 1
                lum += UInt64(encode(Self.luma(c))) * wt; weight += wt
                if max(max(q.0, q.1), max(q.2, q.3)) < clip && c.1 > 64 {
                    r += UInt64(c.0); g += UInt64(c.1); b += UInt64(c.2); n += 1
                }
                x += stepX
            }
            y += stepY
        }
        let l = UInt16(weight > 0 ? lum / weight : 0)
        guard n > 0 else { return ImageStatistics(luma: l, red: 0, green: 0, blue: 0) }
        return ImageStatistics(luma: l, red: UInt16((r / n) >> 2), green: UInt16((g / n) >> 2), blue: UInt16((b / n) >> 2))
    }
}
