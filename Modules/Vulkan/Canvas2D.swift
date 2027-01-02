import SwiftOSDriverCore

extension VulkanDevice {
    public mutating func createShaderModule(_ s: BuiltinShaders.Shader) -> VkOutcome<VkShaderModule> {
        BuiltinShaders.with(s) { createShaderModule($0) }
    }

    mutating func pipeline(_ v: BuiltinShaders.Shader, _ f: BuiltinShaders.Shader, _ c: VkGraphicsPipelineCreateInfo) -> VkOutcome<VkPipeline> {
        var c = c
        c.vertexShader = createShaderModule(v).value ?? .null
        c.fragmentShader = createShaderModule(f).value ?? .null
        let r = createGraphicsPipeline(c)
        destroyShaderModule(c.vertexShader); destroyShaderModule(c.fragmentShader)
        return r
    }
}

/// Batches rectangles, rounded boxes and glyphs into one instanced draw.
/// Coordinates are pixels from the top left; colors are 0xAABBGGRR.
public struct Canvas2D {
    public static let quadBytes = 48
    public static let atlasWidth = 128, atlasHeight = 64

    public let pipeline: VkPipeline
    public let atlas: VkOwnedImage
    let layout: VkPipelineLayout
    let setLayout: VkDescriptorSetLayout
    let set: VkDescriptorSet
    let sampler: VkSampler
    let quads: VkMappedBuffer
    public let capacity: Int
    public private(set) var count = 0
    var first = 0

    public static func rgba(_ r: UInt32, _ g: UInt32, _ b: UInt32, _ a: UInt32 = 255) -> UInt32 { r | g << 8 | b << 16 | a << 24 }
    /// From 0xRRGGBB.
    public static func rgb(_ c: UInt32, alpha: UInt32 = 255) -> UInt32 { rgba(c >> 16 & 255, c >> 8 & 255, c & 255, alpha) }

    /// `glyph` returns a 5x7 bitmap, five bits per row from the low end,
    /// with the leftmost pixel in the highest of the five bits.
    public static func make<B, D, C>(_ d: inout VulkanDevice<B, D, C>, _ cb: VkCommandBuffer, format: VkFormat, capacity: Int = 8192,
                                     glyph: (UInt8) -> UInt64) -> Canvas2D? {
        let bindings: InlineArray<2, VkDescriptorSetLayoutBinding> = [.init(0, .storageBuffer, stages: .vertex), .init(1, .combinedImageSampler, stages: .fragment)]
        guard let sl = d.createDescriptorSetLayout(bindings).value,
              let l = d.createPipelineLayout(sl, pushConstantBytes: 16).value else { return nil }
        var c = VkGraphicsPipelineCreateInfo(vertex: .null, fragment: .null, layout: l, format: format)
        c.topology = .triangleStrip; c.blend = .alpha
        guard let p = d.pipeline(.quadVertex, .quadFragment, c).value,
              let q = d.makeBuffer(size: capacity * quadBytes, usage: .storage),
              let a = d.makeImage(.r8Unorm, VkExtent2D(UInt32(atlasWidth), UInt32(atlasHeight)), usage: .sampled | .transferDestination),
              let s = d.createSampler(VkSamplerCreateInfo()).value, let set = d.allocateDescriptorSet(sl).value,
              let staging = d.makeBuffer(size: atlasWidth * atlasHeight, usage: .transferSource) else { return nil }
        var ch = 32
        while ch < 128 {
            let g = glyph(UInt8(ch)), x0 = (ch - 32) % 16 * 8, y0 = (ch - 32) / 16 * 8
            var r = 0
            while r < 7 {
                var k = 0
                while k < 5 { staging.bytes[(y0 + r) * atlasWidth + x0 + k] = (g >> UInt64(r * 5 + 4 - k)) & 1 != 0 ? 255 : 0; k += 1 }
                r += 1
            }
            ch += 1
        }
        let up = d.run(cb) { $0.cmdCopyBufferToImage(cb, staging.buffer, a.image, VkBufferImageCopy(a.extent)) }
        d.destroy(staging)
        guard up == .success else { return nil }
        d.updateDescriptorSet(VkWriteDescriptorSet(set, 0, .storageBuffer, buffer: q.buffer))
        d.updateDescriptorSet(VkWriteDescriptorSet(set, 1, view: a.view, sampler: s))
        return Canvas2D(pipeline: p, atlas: a, layout: l, setLayout: sl, set: set, sampler: s, quads: q, capacity: capacity)
    }

    public func destroy<B, D, C>(_ d: inout VulkanDevice<B, D, C>) {
        d.destroyPipeline(pipeline); d.destroyPipelineLayout(layout)
        d.freeDescriptorSet(set); d.destroyDescriptorSetLayout(setLayout)
        d.destroySampler(sampler); d.destroy(atlas); d.destroy(quads)
    }

    public mutating func reset() { count = 0; first = 0 }

    mutating func put(_ x: Float, _ y: Float, _ w: Float, _ h: Float, _ uv: (Float, Float, Float, Float), _ c: UInt32,
                      _ mode: UInt32, _ radius: Float = 0, _ extra: Float = 0) {
        guard count < capacity, w > 0, h > 0 else { return }
        let o = count * Self.quadBytes, b = quads.bytes
        Bytes.w32(x.bitPattern, b, o); Bytes.w32(y.bitPattern, b, o + 4); Bytes.w32(w.bitPattern, b, o + 8); Bytes.w32(h.bitPattern, b, o + 12)
        Bytes.w32(uv.0.bitPattern, b, o + 16); Bytes.w32(uv.1.bitPattern, b, o + 20)
        Bytes.w32(uv.2.bitPattern, b, o + 24); Bytes.w32(uv.3.bitPattern, b, o + 28)
        Bytes.w32(c, b, o + 32); Bytes.w32(mode, b, o + 36)
        Bytes.w32(radius.bitPattern, b, o + 40); Bytes.w32(extra.bitPattern, b, o + 44)
        count += 1
    }

    public mutating func fill(_ x: Float, _ y: Float, _ w: Float, _ h: Float, _ c: UInt32) { put(x, y, w, h, (0, 0, 0, 0), c, 0) }

    /// Antialiased rounded box; `outline` above zero draws only a border
    /// that many whole pixels wide.
    public mutating func box(_ x: Float, _ y: Float, _ w: Float, _ h: Float, radius: Float, _ c: UInt32, outline: Int = 0) {
        put(x, y, w, h, (0, 0, 0, 0), c, 2, min(radius, min(w, h) / 2), Float(outline))
    }

    public mutating func glyph(_ ch: UInt8, _ x: Float, _ y: Float, scale: Float, _ c: UInt32) {
        guard ch > 32, ch < 127 else { return }
        let i = Int(ch) - 32
        let u = Float(i % 16 * 8) / Float(Self.atlasWidth), v = Float(i / 16 * 8) / Float(Self.atlasHeight)
        put(x, y, 5 * scale, 7 * scale, (u, v, u + 5 / Float(Self.atlasWidth), v + 7 / Float(Self.atlasHeight)), c, 1)
    }

    public mutating func text(_ t: UnsafeRawBufferPointer, _ x: Float, _ y: Float, scale: Float, _ c: UInt32) {
        var i = 0
        while i < t.count { glyph(t[i], x + Float(i) * 6 * scale, y, scale: scale, c); i += 1 }
    }
    public mutating func text(_ t: StaticString, _ x: Float, _ y: Float, scale: Float, _ c: UInt32) { text(Bytes.view(t), x, y, scale: scale, c) }

    /// Records the quads added since the last flush.
    public mutating func flush<B, D, C>(_ d: VulkanDevice<B, D, C>, _ cb: VkCommandBuffer, _ screen: VkExtent2D, dx: Float = 0, dy: Float = 0) {
        guard count > first else { return }
        d.cmdBindPipeline(cb, .graphics, pipeline)
        d.cmdBindDescriptorSet(cb, .graphics, set)
        d.cmdPushConstants(cb, value: (Float(screen.width), Float(screen.height), dx, dy))
        d.cmdDraw(cb, vertexCount: 4, instanceCount: UInt32(count - first), firstInstance: UInt32(first))
        first = count
    }
}
