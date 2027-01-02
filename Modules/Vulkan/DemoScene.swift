import SwiftOSDriverCore

/// An animated frame that shows what the driver can draw: a shaded
/// background, translucent panels, and text scrolling inside a scissor.
public struct DemoScene {
    var canvas: Canvas2D
    let sky: VkPipeline
    let layout: VkPipelineLayout
    let cover: VkMappedBuffer
    public let extent: VkExtent2D
    /// Lines of text to scroll.
    public var text: UnsafeRawBufferPointer
    var lines = 0

    public static func make<B, D, C>(_ d: inout VulkanDevice<B, D, C>, _ cb: VkCommandBuffer, format: VkFormat, extent: VkExtent2D,
                                     text: UnsafeRawBufferPointer, glyph: (UInt8) -> UInt64) -> DemoScene? {
        guard let l = d.createPipelineLayout(pushConstantBytes: 32).value else { return nil }
        var c = VkGraphicsPipelineCreateInfo(vertex: .null, fragment: .null, layout: l, format: format)
        c.vertexBindings.append(.init(0, stride: 12))
        c.vertexAttributes.append(.init(0, .r32g32Sfloat))
        c.vertexAttributes.append(.init(1, .r8g8b8a8Unorm, offset: 8))
        guard let p = d.pipeline(.meshVertex, .skyFragment, c).value else { d.destroyPipelineLayout(l); return nil }
        guard let v = d.makeBuffer(size: 36, usage: .vertex) else { d.destroyPipeline(p); d.destroyPipelineLayout(l); return nil }
        let corners: [6 of Float] = [-1, -1, 3, -1, -1, 3]
        var i = 0
        while i < 3 {
            Bytes.w32(corners[i * 2].bitPattern, v.bytes, i * 12); Bytes.w32(corners[i * 2 + 1].bitPattern, v.bytes, i * 12 + 4)
            Bytes.w32(0xffff_ffff, v.bytes, i * 12 + 8)
            i += 1
        }
        guard let canvas = Canvas2D.make(&d, cb, format: format, capacity: 16384, glyph: glyph) else {
            d.destroy(v); d.destroyPipeline(p); d.destroyPipelineLayout(l); return nil
        }
        var s = DemoScene(canvas: canvas, sky: p, layout: l, cover: v, extent: extent, text: text)
        i = 0
        while i < text.count { if text[i] == 10 { s.lines += 1 }; i += 1 }
        return s
    }

    public func destroy<B, D, C>(_ d: inout VulkanDevice<B, D, C>) {
        canvas.destroy(&d); d.destroy(cover); d.destroyPipeline(sky); d.destroyPipelineLayout(layout)
    }

    /// A smooth wave between -1 and 1 with period 1.
    static func wave(_ t: Float) -> Float {
        let f = t - Float(Int(t))
        let x = (f < 0.5 ? f : f - 0.5) * 2
        let y = 4 * x * (1 - x)
        return f < 0.5 ? y : -y
    }

    /// Records one frame `time` seconds in.
    public mutating func record<B, D, C>(_ d: VulkanDevice<B, D, C>, _ cb: VkCommandBuffer, _ view: VkImageView, time: Float) {
        let w = Float(extent.width), h = Float(extent.height)
        let u = max(1, Float(Int(h) / 400))
        d.cmdBeginRendering(cb, VkRenderingInfo(view, area: VkRect2D(extent), load: .dontCare))
        d.cmdBindPipeline(cb, .graphics, sky)
        d.cmdBindVertexBuffer(cb, cover.buffer)
        d.cmdPushConstants(cb, value: (Float(1), Float(1), Float(0), Float(0), w, h, time, Float(0)))
        d.cmdDraw(cb, vertexCount: 3)

        canvas.reset()
        let accent = Canvas2D.rgb(0xf0883e), ink = Canvas2D.rgb(0xe8ecf0), dim = Canvas2D.rgb(0x9aa4b0)
        let m = 24 * u
        canvas.text("SwiftOS", m, m, scale: 4 * u, accent)
        canvas.text("Vulkan on Adreno X2-85", m, m + 36 * u, scale: u, ink)

        // Drifting tiles on the right.
        let colors: [6 of UInt32] = [0xf0883e, 0xe03050, 0x30c070, 0x3080f0, 0xa060f0, 0xf0c040]
        var i = 0
        while i < 12 {
            let k = Float(i), size = (28 + Float(i % 3) * 10) * u
            let x = w * 0.78 + Self.wave(time * 0.11 + k * 0.083) * w * 0.13 - size / 2
            let y = h * 0.52 + Self.wave(time * 0.17 + k * 0.21 + 0.25) * h * 0.3 - size / 2
            let c = Canvas2D.rgb(colors[i % 6], alpha: 190)
            canvas.box(x, y, size, size, radius: i & 1 == 0 ? size / 2 : 8 * u, c, outline: i % 4 == 3 ? Int(3 * u) : 0)
            i += 1
        }

        // A terminal-like panel.
        let px = m, py = m + 60 * u, pw = Float(Int(w * 0.56)), ph = h - py - m
        canvas.box(px + 3 * u, py + 4 * u, pw, ph, radius: 10 * u, Canvas2D.rgba(0, 0, 0, 90))
        canvas.box(px, py, pw, ph, radius: 10 * u, Canvas2D.rgb(0x101418, alpha: 215))
        canvas.box(px, py, pw, ph, radius: 10 * u, Canvas2D.rgba(255, 255, 255, 50), outline: Int(u))
        i = 0
        while i < 3 { canvas.box(px + (10 + Float(i) * 12) * u, py + 8 * u, 8 * u, 8 * u, radius: 4 * u, Canvas2D.rgb(colors[i + 1])); i += 1 }
        canvas.text("kernel log", px + 54 * u, py + 8.5 * u, scale: u, dim)
        canvas.fill(px + u, py + 24 * u, pw - 2 * u, max(1, u / 2), Canvas2D.rgba(255, 255, 255, 40))

        let top = py + 28 * u, inner = ph - 36 * u, row = 10 * u
        let span = max(0, Float(lines) * row - inner)
        // Scroll down and back up, resting at each end.
        let travel = span / (40 * u)
        var scroll: Float = 0
        if travel > 0 {
            let period = 2 * (travel + 1.5)
            let t = time - Float(Int(time / period)) * period
            let leg = t < period / 2 ? t : t - period / 2
            let f = min(1, max(0, (leg - 1.5) / travel))
            scroll = (t < period / 2 ? f : 1 - f) * span
            let bar = max(12 * u, inner * inner / (span + inner))
            canvas.box(px + pw - 8 * u, top + (inner - bar) * scroll / span, 3 * u, bar, radius: 1.5 * u, Canvas2D.rgba(255, 255, 255, 90))
        }
        canvas.flush(d, cb, extent)

        d.cmdSetScissor(cb, VkRect2D(Int32(px + 4 * u), Int32(top), UInt32(pw - 16 * u), UInt32(inner)))
        let columns = Int((pw - 24 * u) / (6 * u))
        var at = 0, n = 0
        let first = Int(scroll / row)
        while at < text.count {
            var end = at
            while end < text.count && text[end] != 10 { end += 1 }
            let y = Float(n) * row
            if y - scroll > inner { break }
            if n >= first {
                var line = Bytes.part(text, at, end - at)
                if Bytes.hasPrefix(line, "SWIFTOS:") { line = Bytes.rest(line, from: 8) }
                if line.count > columns { line = Bytes.part(line, 0, columns) }
                var k = 0
                while k < line.count && line[k] != 32 && line[k] != 61 { k += 1 }
                canvas.text(Bytes.part(line, 0, k), 0, y, scale: u, accent)
                canvas.text(Bytes.rest(line, from: k), Float(k) * 6 * u, y, scale: u, ink)
            }
            at = end + 1; n += 1
        }
        canvas.flush(d, cb, extent, dx: px + 10 * u, dy: top - scroll)
        d.cmdEndRendering(cb)
    }
}

public enum VulkanSnapshot {
    /// Writes a 32-bit image as a color PPM that fits in `out`.
    public static func ppm(_ pixels: UnsafeRawBufferPointer, _ e: VkExtent2D, rowPitch: Int, bgra: Bool,
                           into out: UnsafeMutableRawBufferPointer) -> Int {
        let width = Int(e.width), height = Int(e.height)
        guard width > 0, height > 0, pixels.count >= rowPitch * (height - 1) + width * 4 else { return 0 }
        var step = 1
        while (width / step) * (height / step) * 3 + 32 > out.count { step += 1 }
        let w = width / step, h = height / step
        guard w > 0, h > 0 else { return 0 }
        var head = TextWriter(storage: out)
        head.text("P6\n"); head.decimal(UInt64(w)); head.byte(32); head.decimal(UInt64(h)); head.text("\n255\n")
        var o = head.count, y = 0
        while y < h {
            var x = 0
            while x < w {
                let p = Bytes.r32(pixels, y * step * rowPitch + x * step * 4)
                let a = UInt8(p & 255), b = UInt8(p >> 8 & 255), c = UInt8(p >> 16 & 255)
                out[o] = bgra ? c : a; out[o + 1] = b; out[o + 2] = bgra ? a : c
                o += 3; x += 1
            }
            y += 1
        }
        return o
    }
}
