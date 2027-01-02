import SwiftOSDriverCore

/// A pixel or vertex format as the Adreno encodes it.
public struct AdrenoFormat: Equatable {
    public var code: UInt32
    public var bytes: UInt32
    public var components: UInt32
    /// Red and blue trade places.
    public var swapped = false
    public var srgb = false
    public var type = IR3Type.f32

    public init(_ code: UInt32, bytes: UInt32, components: UInt32, swapped: Bool = false, srgb: Bool = false, type: IR3Type = .f32) {
        self.code = code; self.bytes = bytes; self.components = components
        self.swapped = swapped; self.srgb = srgb; self.type = type
    }

    public static var r8: AdrenoFormat { AdrenoFormat(0x03, bytes: 1, components: 1) }
    public static var rg8: AdrenoFormat { AdrenoFormat(0x0f, bytes: 2, components: 2) }
    public static var rgba8: AdrenoFormat { AdrenoFormat(0x30, bytes: 4, components: 4) }
    public static var bgra8: AdrenoFormat { AdrenoFormat(0x30, bytes: 4, components: 4, swapped: true) }
    public static var rgba8ui: AdrenoFormat { AdrenoFormat(0x33, bytes: 4, components: 4, type: .u32) }
    public static var rgba16f: AdrenoFormat { AdrenoFormat(0x62, bytes: 8, components: 4) }

    /// One to four 32-bit components.
    public static func words(_ n: UInt32, _ type: IR3Type) -> AdrenoFormat {
        let code: UInt32
        switch (n, type) {
        case (1, .f32): code = 0x4a
        case (1, .u32): code = 0x4b
        case (1, .s32): code = 0x4c
        case (2, .f32): code = 0x67
        case (2, .u32): code = 0x68
        case (2, .s32): code = 0x69
        case (3, .f32): code = 0x74
        case (3, .u32): code = 0x72
        case (3, .s32): code = 0x73
        case (_, .f32): code = 0x82
        case (_, .u32): code = 0x83
        default: code = 0x84
        }
        return AdrenoFormat(code, bytes: n * 4, components: n, type: type)
    }

    var swap: UInt32 { swapped ? 1 : 0 }
}

/// A linear 2D image in GPU memory. Base and pitch are multiples of 64.
public struct AdrenoImage {
    public var address: UInt64
    public var width: UInt32
    public var height: UInt32
    public var pitch: UInt32
    public var format: AdrenoFormat

    public init(address: UInt64, width: UInt32, height: UInt32, pitch: UInt32? = nil, format: AdrenoFormat) {
        self.address = address; self.width = width; self.height = height; self.format = format
        self.pitch = pitch ?? Self.pitch(width: width, format)
    }

    public static func pitch(width: UInt32, _ f: AdrenoFormat) -> UInt32 { (width * f.bytes + 63) & ~63 }
    public var byteCount: UInt32 { pitch * height }
    public var isValid: Bool {
        width > 0 && height > 0 && width <= 16384 && height <= 16384 && address & 63 == 0 && pitch & 63 == 0
            && pitch >= width * format.bytes && pitch < 1 << 20 && format.bytes != 12
    }
}

public enum AdrenoWrap: UInt32 { case repeating = 0, clamp, mirror, border }

public struct AdrenoSampler {
    public var magnifyLinear = false
    public var minifyLinear = false
    public var wrapU = AdrenoWrap.clamp, wrapV = AdrenoWrap.clamp
    /// 0 clear, 1 opaque black, 3 opaque white.
    public var border: UInt32 = 0
    public init(linear: Bool = false, wrap: AdrenoWrap = .clamp) {
        magnifyLinear = linear; minifyLinear = linear; wrapU = wrap; wrapV = wrap
    }
}

/// Bindless descriptors, 64 bytes each.
public enum AdrenoDescriptor {
    public static let bytes = 64

    public static func texture(_ i: AdrenoImage, into out: UnsafeMutableRawBufferPointer, at o: Int) {
        Bytes.zero(Bytes.part(out, o, bytes))
        let f = i.format
        // Missing color channels read as zero and a missing alpha as one.
        var swizzle: UInt32 = 0
        var c: UInt32 = 0
        while c < 4 {
            let s: UInt32 = c < f.components ? 3 + c : c == 3 ? 2 : 1
            swizzle |= s << (10 + 3 * c)
            c += 1
        }
        Bytes.w32(UInt32(truncatingIfNeeded: i.address), out, o)
        Bytes.w32(UInt32(truncatingIfNeeded: i.address >> 32) & 0x1ffff | 1 << 17 | 1 << 20, out, o + 4)
        Bytes.w32(i.width | i.height << 15, out, o + 8)
        Bytes.w32(f.code | f.swap << 8 | swizzle, out, o + 12)
        Bytes.w32(f.srgb ? 1 << 5 : 0, out, o + 16)
        Bytes.w32(i.pitch * 8, out, o + 24)
        Bytes.w32((i.byteCount + 4095) >> 12, out, o + 28)
    }

    public static func sampler(_ s: AdrenoSampler, into out: UnsafeMutableRawBufferPointer, at o: Int) {
        Bytes.zero(Bytes.part(out, o, bytes))
        let w = (s.magnifyLinear ? 4 : 0) | (s.minifyLinear ? 16 : 0) | s.wrapU.rawValue << 6 | s.wrapV.rawValue << 9 | 1 << 12
        Bytes.w32(w, out, o)
        // Images hold one level. A ceiling above zero still lets the
        // hardware tell minification from magnification.
        Bytes.w32(0x40, out, o + 4)
        Bytes.w32(1 | (s.border & 3) << 1, out, o + 8)
    }
}

public enum AdrenoPrimitive: UInt32 { case lines = 2, lineStrip, triangles, triangleFan, triangleStrip, points = 9 }

public enum AdrenoBlendFactor: UInt32 {
    case zero = 0, one, sourceColor = 4, oneMinusSourceColor, sourceAlpha, oneMinusSourceAlpha
    case destinationColor, oneMinusDestinationColor, destinationAlpha, oneMinusDestinationAlpha
    case constantColor, oneMinusConstantColor, constantAlpha, oneMinusConstantAlpha, sourceAlphaSaturate
}

public enum AdrenoBlendOp: UInt32 { case add, subtract, reverseSubtract, minimum, maximum }

public struct AdrenoBlend {
    public var enabled = false
    public var mask: UInt32 = 0xf
    var color: UInt32 = 1, alpha: UInt32 = 1
    public var constant: (Float, Float, Float, Float) = (0, 0, 0, 0)
    public init() {}
    public init(_ source: AdrenoBlendFactor, _ destination: AdrenoBlendFactor, _ op: AdrenoBlendOp = .add) {
        enabled = true
        set(color: source, destination, op)
        set(alpha: source, destination, op)
    }
    public mutating func set(color s: AdrenoBlendFactor, _ d: AdrenoBlendFactor, _ op: AdrenoBlendOp) {
        color = s.rawValue | op.rawValue << 5 | d.rawValue << 8
    }
    public mutating func set(alpha s: AdrenoBlendFactor, _ d: AdrenoBlendFactor, _ op: AdrenoBlendOp) {
        alpha = s.rawValue | op.rawValue << 5 | d.rawValue << 8
    }
    public static var over: AdrenoBlend {
        var b = AdrenoBlend(.sourceAlpha, .oneMinusSourceAlpha)
        b.set(alpha: .one, .oneMinusSourceAlpha, .add)
        return b
    }
}

public struct AdrenoAttribute {
    public var binding: UInt32 = 0
    public var offset: UInt32 = 0
    public var format = AdrenoFormat.words(4, .f32)
    public var perInstance = false
    public var register: UInt32 = 0
    public var mask: UInt32 = 0xf
    public init() {}
    public init(binding: UInt32, offset: UInt32, format: AdrenoFormat, perInstance: Bool = false, register: UInt32, mask: UInt32 = 0xf) {
        self.binding = binding; self.offset = offset; self.format = format
        self.perInstance = perInstance; self.register = register; self.mask = mask
    }
}

/// Everything fixed about a graphics pipeline. Varying `k` travels in
/// slots 4k...4k+3.
public struct AdrenoPipeline {
    public static let maximumAttributes = 8
    public static let maximumVaryings = 8
    static let absent: UInt32 = 0xfc

    public var vertex = AdrenoProgram()
    public var fragment = AdrenoProgram()
    public var primitive = AdrenoPrimitive.triangles
    public var cullFront = false, cullBack = false, clockwise = false
    public var blend = AdrenoBlend()

    public var attributes = InlineArray<8, AdrenoAttribute>(repeating: AdrenoAttribute())
    public var attributeCount = 0
    public var strides = InlineArray<8, UInt32>(repeating: 0)
    public var vertexID: UInt32 = 0xfc, instanceID: UInt32 = 0xfc

    public var position: UInt32 = 0
    public var pointSize: UInt32 = 0xfc
    public var varyings = InlineArray<8, UInt32>(repeating: 0)
    public var varyingCount = 0
    /// One bit per flat varying.
    public var flat: UInt32 = 0

    public var perspective: UInt32 = 0xfc, linear: UInt32 = 0xfc
    /// Four registers. x and y arrive in sixteenths of a pixel.
    public var coordinate: UInt32 = 0xfc
    public var color: UInt32 = 0
    /// Implicit level of detail or derivatives need helper lanes.
    public var quads = false

    public init() {}
}

public struct AdrenoRect: Equatable {
    public var x: Int32, y: Int32, width: Int32, height: Int32
    public init(_ x: Int32, _ y: Int32, _ width: Int32, _ height: Int32) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    /// Inclusive corners, or an inverted pair that admits nothing.
    var corners: (UInt32, UInt32) {
        let x0 = max(0, min(Int64(x), 16383)), y0 = max(0, min(Int64(y), 16383))
        let x1 = min(Int64(x) + Int64(width), 16384) - 1, y1 = min(Int64(y) + Int64(height), 16384) - 1
        guard x1 >= x0 && y1 >= y0 else { return (0x10001, 0) }
        return (UInt32(x0) | UInt32(y0) << 16, UInt32(x1) | UInt32(y1) << 16)
    }
}

extension AdrenoStream {
    // MARK: Pass

    /// Starts rendering straight into `target`.
    public mutating func beginPass(_ target: AdrenoImage) {
        guard target.isValid else { fail(); return }
        if dirty { barrier() }
        let end = (target.width - 1) | (target.height - 1) << 16
        set(0x8235, 0, end)
        set(0x8507, 0, end)
        zero(0x8890); zero(0x88d4); zero(0xab07); zero(0xb307); zero(0xb2d1)
        set(0x8231, 0x3000_0000); set(0x8800, 0x3000_0000)
        zero(0xb304); zero(0xb2d6); zero(0xab06); zero(0x8930, 8); zero(0x8813, 2); zero(0x88d3)
        set(0x8812, 0x3ff)
        zero(0x88e4)
        command(PM4.setMarker, 1)
        command(Op.skipIndirect, 0)
        command(Op.visibilityOverride, 1)
        command(Op.mode, 0)
        zero(0x8206); zero(0x88f5)

        // No depth, stencil, or multisampling.
        zero(0x8870, 10); zero(0x8880, 10); zero(0x8086, 13)
        zero(0x8212); zero(0x810b); zero(0x810f); zero(0x8898)
        set(0xb300, 0, 4); set(0x8232, 0, 4); set(0x8802, 0, 4)
        zero(0x8237); zero(0x8804)

        let f = target.format
        registers(0x8822, 6)
        put(f.code | f.swap << 13); put(target.pitch >> 6); put(target.byteCount >> 6)
        put(address: target.address); put(0)
        let kind: UInt32 = f.type == .s32 ? 0x100 : f.type == .u32 ? 0x200 : 0
        set(0xa996, f.code | kind)
        zero(0xa997, 7)
        set(0x8103, f.code)
        zero(0x880e); zero(0xa9ac)
        set(0x880f, f.srgb ? 1 : 0); set(0xa98a, f.srgb ? 1 : 0)
        zero(0x8204)
        set(0xa98d, 1); set(0x880c, 1)

        // Fixed rasterizer state.
        zero(0x9b01); zero(0x930f); zero(0x9b12)
        set(0x9b09, 6); set(0xa008, 6); set(0x931a, 6); zero(0x90c1)
        registers(0xa002, 5)
        put(0xfcfc); put(0xfcfc_fcfc); put(0xfc); put(0xfcfc); put(0)
        zero(0x9b06)
        set(0x9307, 0xffff00); set(0x930a, 0xff_ffff)
        zero(0x8201); zero(0x820e); zero(0x9180); zero(0x9304); zero(0x9b0b)
        zero(0x9248, 2)
        set(0x8200, 0xe0)
        set(0x930e, 3); set(0x9812, 3); set(0x8211, 3); set(0x9306, 3)
        registers(0x820a, 4)
        put(0xffc0_0001); put(0x10); put(0); put(0)
        zero(0x930d); zero(0x8801); zero(0x9b08); zero(0xa9aa); zero(0x8230)
        zero(0x88f4); zero(0xa9ad); zero(0x8208)
        zero(0x880a, 2); zero(0x8810); zero(0x8102); zero(0x8109)
        zero(0xaa02, 2)
        zero(0xa83b); zero(0xa863); zero(0xa894)
        zero(0xa83f); zero(0xa867); zero(0xa898)
        zero(0xa834, 2); zero(0xa85c, 2); zero(0xa88d, 2)
        zero(0xa825); zero(0xa82d); zero(0xa9a9); zero(0xaa01)
        set(0x8866, 7)
    }

    public mutating func endPass() { dirty = true }

    // MARK: Viewport

    /// Guard band as a 3.6 float of how far past the viewport edge
    /// geometry may reach before it leaves the rasterizer's range.
    static func guardBand(_ center: Float, _ scale: Float) -> UInt32 {
        let s = abs(scale)
        guard s > 0 else { return 0x1ff }
        let reach = min((32768 + center) / s, (32767 - center) / s)
        guard reach >= 1 else { return 0 }
        let bits = reach.bitPattern
        let e = (bits >> 23) & 0xff
        guard e < 127 + 8 else { return 0x1ff }
        return (e - 127) << 6 | (bits >> 17) & 0x3f
    }

    static func whole(_ v: Float, up: Bool) -> Int32 {
        let c = max(-32768, min(v.isNaN ? 0 : v, 32768))
        let t = Int32(c)
        if up && Float(t) < c { return t + 1 }
        if !up && Float(t) > c { return t - 1 }
        return t
    }

    public mutating func viewport(x: Float, y: Float, width: Float, height: Float, near: Float = 0, far: Float = 1) {
        let sx = width / 2, sy = height / 2, cx = x + sx, cy = y + sy
        registers(0x82d0, 6)
        put(cx.bitPattern); put(sx.bitPattern); put(cy.bitPattern); put(sy.bitPattern)
        put(near.bitPattern); put((far - near).bitPattern)
        let lo = min(near, far).bitPattern, hi = max(near, far).bitPattern
        set(0x80c0, lo, hi); set(0x88b0, lo); set(0x88c0, hi)
        set(0x8205, Self.guardBand(cx, sx) | Self.guardBand(cy, sy) << 10)
        let x0 = Self.whole(min(x, x + width), up: false), x1 = Self.whole(max(x, x + width), up: true)
        let y0 = Self.whole(min(y, y + height), up: false), y1 = Self.whole(max(y, y + height), up: true)
        let c = AdrenoRect(x0, y0, x1 - x0, y1 - y0).corners
        set(0x8270, c.0, c.1)
    }

    public mutating func scissor(_ r: AdrenoRect) {
        let c = r.corners
        set(0x8240, c.0, c.1)
    }

    // MARK: Pipeline

    public mutating func bind(_ p: AdrenoPipeline) {
        let none = AdrenoPipeline.absent
        guard p.vertex.units > 0, p.fragment.units > 0, (p.vertex.address | p.fragment.address) & 0x7f == 0,
              p.attributeCount <= 8, p.varyingCount <= 8 else { fail(); return }
        let varying = p.varyingCount > 0
        let slots = UInt32(p.varyingCount * 4)

        set(0xab00, 5)
        set(0xab1f, 0x1f)
        set(0xa827, 0x102); set(0xab03, 0x102)
        set(0xa823, p.vertex.config); set(0xab04, p.fragment.config)

        set(0xa800, 0x10_0000 | p.vertex.control)
        set(0xa824, p.vertex.units)
        registers(0xa81b, 7)
        put(0); put(address: p.vertex.address); put(0); put(0); put(0); put(0)

        set(0xa980, 0x8100_0000 | (p.fragment.wide ? 1 << 20 : 0) | p.fragment.control | (varying ? 1 << 22 : 0) | (p.quads ? 0x480_0000 : 0))
        set(0x881f, p.quads ? 3 : 0)
        set(0xab05, p.fragment.units)
        registers(0xa982, 7)
        put(0); put(address: p.fragment.address); put(0); put(0); put(0); put(0)

        // Vertex fetch.
        let n = UInt32(p.attributeCount)
        set(0xa000, n | n << 8)
        set(0x9b0c, n | ((p.vertexID != none ? 1 : 0) + (p.instanceID != none ? 1 : 0)) << 6)
        set(0xa001, p.vertexID | p.instanceID << 8 | 0xfcfc << 16)
        if n > 0 {
            registers(0xa0d0, p.attributeCount)
            var i = 0
            while i < p.attributeCount { put(p.attributes[i].mask | p.attributes[i].register << 4); i += 1 }
            registers(0xa090, p.attributeCount * 2)
            i = 0
            while i < p.attributeCount {
                let a = p.attributes[i]
                var w = (a.binding & 0x1f) | (a.offset & 0xfff) << 5 | a.format.code << 20 | a.format.swap << 28 | 1 << 30
                if a.perInstance { w |= 1 << 17 }
                if a.format.type == .f32 { w |= 1 << 31 }
                put(w); put(1)
                i += 1
            }
        }

        // Varyings, then position, then point size.
        var out = InlineArray<10, UInt32>(repeating: 0), at = InlineArray<10, UInt32>(repeating: 0)
        var k = 0
        while k < p.varyingCount { out[k] = p.varyings[k] | 0xf00; at[k] = UInt32(k * 4); k += 1 }
        out[k] = p.position | 0xf00; at[k] = slots; k += 1
        var stride = slots + 4, size: UInt32 = 0xff
        if p.pointSize != none { out[k] = p.pointSize | 0x100; at[k] = stride; size = stride; stride += 1; k += 1 }
        set(0xa802, UInt32(k))
        registers(0xa803, (k + 1) / 2)
        var i = 0
        while i < k { put(out[i] | (i + 1 < k ? out[i + 1] << 16 : 0)); i += 2 }
        registers(0xa813, (k + 3) / 4)
        i = 0
        while i < k {
            var w: UInt32 = 0, j = 0
            while j < 4 && i + j < k { w |= at[i + j] << UInt32(j * 8); j += 1 }
            put(w)
            i += 4
        }
        set(0x9300, stride | slots << 8 | size << 16)
        set(0x9b02, stride | (size != 0xff ? 0x100 : 0))

        var modes: (UInt32, UInt32) = (0, 0)
        i = 0
        while i < p.varyingCount {
            if p.flat & (1 << UInt32(i)) != 0 {
                if i < 4 { modes.0 |= 0x55 << UInt32(i * 8) } else { modes.1 |= 0x55 << UInt32(i * 8 - 32) }
            }
            i += 1
        }
        set(0x9240, modes.0, modes.1)

        // Fragment inputs.
        set(0xa99e, 0x1ff_7fc0 | (p.perspective == none ? 8 : 0))
        registers(0xa9c7, 5)
        put(7); put(0xfcfc_fcfc)
        put(p.perspective | p.linear << 8 | 0xfcfc << 16)
        let hasCoordinate = p.coordinate != none
        put(0xfcfc | p.coordinate << 16 | (hasCoordinate ? p.coordinate + 2 : none) << 24)
        put(0xfcfc)
        let interp: UInt32 = (p.perspective != none ? 1 : 0) | (p.linear != none ? 8 : 0) | (hasCoordinate ? 0xf << 6 : 0)
        let inputs: UInt32 = (p.perspective != none ? 2 : 0) + (p.linear != none ? 2 : 0) + (hasCoordinate ? 4 : 0)
        set(0xa9ae, 0x300 | inputs)
        set(0xa9c6, varying ? 2 : 0)
        set(0x8080, interp)
        set(0x8809, interp | (varying ? 0x400 : 0))
        registers(0x9252, 4)
        put(slots == 32 ? 0 : ~((1 << slots) - 1)); put(~0); put(~0); put(~0)
        set(0x9303, slots | 0xff00_ff00 | (varying ? 1 << 16 : 0))

        set(0xa98c, 0xfcfc_fc00)
        set(0xa98e, p.color)
        set(0xa98b, 0xf); set(0x880d, 0xf)

        set(0x8209, 0x2010 | (p.cullFront ? 1 : 0) | (p.cullBack ? 2 : 0) | (p.clockwise ? 4 : 0))

        let b = p.blend, on: UInt32 = b.enabled ? 1 : 0
        let control = (b.mask & 0xf) << 7 | on * 3
        set(0x8820, 0x60 | control, b.color | b.alpha << 16)
        set(0xaa04, control)
        set(0xa989, 0x100 | on)
        set(0x8865, 0xffff_0100 | on)
        registers(0x8860, 4)
        put(b.constant.0.bitPattern); put(b.constant.1.bitPattern); put(b.constant.2.bitPattern); put(b.constant.3.bitPattern)
    }

    public mutating func bind(_ b: AdrenoBindings, for p: AdrenoPipeline) {
        if p.vertex.textures || p.fragment.textures { set(0xab0a, address: b.descriptors | 3) }
        uniformBlock(Op.loadGeometry, stage: 8, b)
        uniformBlock(Op.loadFragment, stage: 0xc, b)
    }

    public mutating func vertices(_ slot: Int, _ address: UInt64, bytes: UInt32, stride: UInt32) {
        guard slot >= 0 && slot < 32 else { fail(); return }
        registers(0xa010 + UInt32(slot) * 4, 4)
        put(address: address); put(bytes); put(stride)
    }

    // MARK: Draws

    public mutating func draw(_ kind: AdrenoPrimitive, count: UInt32, instances: UInt32 = 1, first: UInt32 = 0, firstInstance: UInt32 = 0) {
        guard count > 0 && instances > 0 else { return }
        set(0xa00e, first, firstInstance)
        packet(Op.draw, 3)
        put(kind.rawValue | 2 << 6); put(instances); put(count)
        dirty = true
    }

    /// Draws through 16- or 32-bit indices. `limit` is how many the buffer holds.
    public mutating func draw(_ kind: AdrenoPrimitive, indices: UInt64, wide: Bool, limit: UInt32, count: UInt32,
                              instances: UInt32 = 1, first: UInt32 = 0, offset: Int32 = 0, firstInstance: UInt32 = 0) {
        guard count > 0 && instances > 0 else { return }
        set(0xa00e, UInt32(bitPattern: offset), firstInstance)
        packet(Op.draw, 7)
        put(kind.rawValue | (wide ? 2 : 1) << 10); put(instances); put(count)
        put(first); put(address: indices); put(limit)
        dirty = true
    }
}
