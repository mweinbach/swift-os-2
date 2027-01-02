import SwiftOSDriverCore

/// Outcome of one stage of `VulkanSelfTest`.
public struct VulkanCheck {
    public var stage: StaticString
    public var result = VkResult.success
    public var checks = 0
    public var failures = 0
    /// The first mismatch: which value, what came back, what was expected.
    public var at = 0
    public var got: UInt32 = 0
    public var want: UInt32 = 0
    public var diagnostic = ShaderDiagnostic()
    public var fault = ComputeFault.none
    public var microseconds: UInt64 = 0
    /// GPU ticks spent on the stage's main submission, when measured.
    public var gpuTicks: UInt64 = 0

    public var passed: Bool { result == .success && failures == 0 && checks > 0 }

    mutating func expect(_ ok: Bool, _ at: Int, _ got: UInt32, _ want: UInt32) {
        checks += 1
        guard !ok else { return }
        if failures == 0 { self.at = at; self.got = got; self.want = want }
        failures += 1
    }
    mutating func equal(_ at: Int, _ got: UInt32, _ want: UInt32) { expect(got == want, at, got, want) }
    mutating func near(_ at: Int, _ got: UInt32, _ want: UInt32, _ slack: Int = 2) {
        var ok = true, k: UInt32 = 0
        while k < 32 {
            if abs(Int(got >> k & 255) - Int(want >> k & 255)) > slack { ok = false }
            k += 8
        }
        expect(ok, at, got, want)
    }
    mutating func close(_ at: Int, _ got: UInt32, _ want: Float, _ slack: Float = 0.002) {
        let g = Float(bitPattern: got)
        expect(abs(g - want) <= slack * max(1, abs(want)), at, got, want.bitPattern)
    }

    public func describe(_ w: inout TextWriter) {
        w.kv("stage", stage)
        w.kv("result", passed ? "pass" : result == .success ? "mismatch" : result.label)
        w.kv("checks", checks)
        w.kv("us", microseconds)
        if gpuTicks > 0 { w.kv("gpu-us", gpuTicks * 10 / 192) }
        if failures > 0 {
            w.kv("failed", failures); w.kv("at", at); w.kv("got", hex: UInt64(got)); w.kv("want", hex: UInt64(want))
        }
        if diagnostic.error != .none {
            w.kv("shader", diagnostic.error.label); w.kv("op", Int(diagnostic.opcode)); w.kv("word", Int(diagnostic.offset))
        }
        Self.describe(fault, &w)
    }

    public static func describe(_ f: ComputeFault, _ w: inout TextWriter) {
        switch f {
        case .none: break
        case .hang: w.kv("fault", "hang")
        case .pageFault(_, let a): w.kv("fault", "page"); w.kv("address", hex: a)
        case .hardware(let c): w.kv("fault", "hardware"); w.kv("code", hex: UInt64(c))
        }
    }
}

/// Runs transfers, a compute shader and rendering through the public
/// interface and compares the results with known answers.
public struct VulkanSelfTest<B: ComputeBackend, D: DeviceDMA, C: DriverClock> {
    public typealias Device = VulkanDevice<B, D, C>
    let d: UnsafeMutablePointer<Device>
    var cb = VkCommandBuffer.null
    var queries = VkQueryPool.null
    var check = VulkanCheck(stage: "")
    var buffers = InlineArray<8, VkMappedBuffer?>(repeating: nil)
    var images = InlineArray<4, VkOwnedImage?>(repeating: nil)
    var pipelines = InlineArray<4, VkPipeline>(repeating: .null)
    var layout = VkPipelineLayout.null, setLayout = VkDescriptorSetLayout.null, set = VkDescriptorSet.null
    var sampler = VkSampler.null
    var misses = InlineArray<16, VulkanCheck>(repeating: VulkanCheck(stage: ""))
    var missCount = 0

    init(_ d: UnsafeMutablePointer<Device>) { self.d = d }

    public static var stages: Int { 5 }

    /// Runs the stages whose bits are set in `mask`, handing each outcome
    /// to `report`. Returns whether all passed. A lost device ends the run
    /// early.
    public static func run(_ d: UnsafeMutablePointer<Device>, mask: Int = 0x1f, report: (VulkanCheck) -> Void) -> Bool {
        var t = VulkanSelfTest(d)
        guard let cb = d.pointee.allocateCommandBuffer().value else {
            var c = VulkanCheck(stage: "setup"); c.result = .outOfDeviceMemory; report(c); return false
        }
        t.cb = cb
        t.queries = d.pointee.createQueryPool(count: 2).value ?? .null
        var all = true, i = 0
        while i < stages && !d.pointee.lost {
            defer { i += 1 }
            guard mask & (1 << i) != 0 else { continue }
            t.missCount = 0
            let began = d.pointee.clock.now()
            switch i {
            case 0: t.check = VulkanCheck(stage: "transfer"); t.transfer()
            case 1: t.check = VulkanCheck(stage: "image"); t.image()
            case 2: t.check = VulkanCheck(stage: "mesh"); t.mesh()
            case 3: t.check = VulkanCheck(stage: "canvas"); t.canvas()
            default: t.check = VulkanCheck(stage: "compute"); t.compute(report)
            }
            let rate = max(d.pointee.clock.ticksPerSecond / 1000, 1)
            t.check.microseconds = (d.pointee.clock.now() &- began) * 1000 / rate
            if t.check.result == .invalidShader { t.check.diagnostic = d.pointee.shaderDiagnostic }
            if d.pointee.lost { t.check.fault = d.pointee.lastFault; t.check.result = .deviceLost }
            if !t.check.passed { all = false }
            t.release()
            var k = 0
            while k < t.missCount { report(t.misses[k]); k += 1 }
            report(t.check)
        }
        d.pointee.destroyQueryPool(t.queries)
        d.pointee.freeCommandBuffer(cb)
        return all && !d.pointee.lost
    }

    // MARK: Helpers

    mutating func release() {
        var i = 0
        while i < 4 { d.pointee.destroyPipeline(pipelines[i]); pipelines[i] = .null; i += 1 }
        d.pointee.freeDescriptorSet(set); d.pointee.destroyPipelineLayout(layout); d.pointee.destroyDescriptorSetLayout(setLayout)
        d.pointee.destroySampler(sampler)
        set = .null; layout = .null; setLayout = .null; sampler = .null
        i = 0
        while i < 8 { if let b = buffers[i] { d.pointee.destroy(b) }; buffers[i] = nil; i += 1 }
        i = 0
        while i < 4 { if let m = images[i] { d.pointee.destroy(m) }; images[i] = nil; i += 1 }
    }

    mutating func note(_ r: VkResult) -> Bool { if check.result == .success { check.result = r }; return r == .success }
    mutating func take<T>(_ o: VkOutcome<T>) -> T? { _ = note(o.result); return o.value }

    mutating func buffer(_ i: Int, _ n: Int) -> VkMappedBuffer? {
        buffers[i] = d.pointee.makeBuffer(size: n)
        if buffers[i] == nil { _ = note(.outOfDeviceMemory) } else { Bytes.zero(buffers[i]!.bytes) }
        return buffers[i]
    }
    mutating func image(_ i: Int, _ f: VkFormat, _ w: UInt32, _ h: UInt32) -> VkOwnedImage? {
        images[i] = d.pointee.makeImage(f, VkExtent2D(w, h))
        if images[i] == nil { _ = note(.outOfDeviceMemory) }
        return images[i]
    }

    /// One named sample, reported on its own when it is wrong.
    mutating func sample(_ n: Int, _ got: UInt32, _ want: UInt32, _ slack: Int = 0) {
        var one = VulkanCheck(stage: "sample")
        one.near(n, got, want, slack)
        check.near(n, got, want, slack)
        if one.failures > 0 && missCount < 16 { misses[missCount] = one; missCount += 1 }
    }

    func begin() { d.pointee.beginCommandBuffer(cb); d.pointee.cmdWriteTimestamp(cb, queries, 0) }
    mutating func finish() -> Bool {
        d.pointee.cmdWriteTimestamp(cb, queries, 1)
        var r = d.pointee.endCommandBuffer(cb)
        if r == .success { r = d.pointee.queueSubmit(cb) }
        if r == .success { r = d.pointee.queueWaitIdle() }
        guard note(r) else { return false }
        if let a = d.pointee.queryResult(queries, 0), let b = d.pointee.queryResult(queries, 1), b >= a { check.gpuTicks += b - a }
        else { check.expect(false, 9999, 0, 1) }
        return true
    }

    func get(_ b: VkMappedBuffer, _ i: Int) -> UInt32 { Bytes.r32(Bytes.frozen(b.bytes), i * 4) }
    func put(_ b: VkMappedBuffer, _ i: Int, _ v: UInt32) { Bytes.w32(v, b.bytes, i * 4) }
    func put(_ b: VkMappedBuffer, _ i: Int, _ v: Float) { Bytes.w32(v.bitPattern, b.bytes, i * 4) }
    func pattern(_ i: Int) -> UInt32 { UInt32(truncatingIfNeeded: i &* 2_654_435_761 &+ 12345) }

    mutating func pipeline(_ i: Int, _ v: BuiltinShaders.Shader, _ f: BuiltinShaders.Shader, _ c: VkGraphicsPipelineCreateInfo) -> VkPipeline? {
        pipelines[i] = take(d.pointee.pipeline(v, f, c)) ?? .null
        return pipelines[i].isNull ? nil : pipelines[i]
    }

    // MARK: Transfers

    mutating func transfer() {
        // Long enough that each lane copies more than one word.
        let n = 80_000
        guard let a = buffer(0, n * 4), let b = buffer(1, n * 4) else { return }
        var i = 0
        while i < n { put(a, i, pattern(i)); i += 1 }
        begin()
        d.pointee.cmdFillBuffer(cb, b.buffer, data: 0xa5a5_a5a5)
        d.pointee.cmdCopyBuffer(cb, from: a.buffer, 64, to: b.buffer, 128, size: UInt64(n * 4 - 4096))
        d.pointee.cmdCopyBuffer(cb, from: a.buffer, 3, to: b.buffer, UInt64(n * 4 - 2048 + 1), size: 1001)
        withUnsafeBytes(of: (UInt32(0x1122_3344), UInt32(0x5566_7788))) { d.pointee.cmdUpdateBuffer(cb, b.buffer, offset: 8, $0) }
        guard finish() else { return }
        check.equal(0, get(b, 0), 0xa5a5_a5a5)
        check.equal(2, get(b, 2), 0x1122_3344); check.equal(3, get(b, 3), 0x5566_7788)
        check.equal(31, get(b, 31), 0xa5a5_a5a5)
        i = 0
        while i < n - 1024 { check.equal(32 + i, get(b, 32 + i), pattern(16 + i)); i += 1 }
        let tail = n * 4 - 2048
        check.equal(tail, UInt32(b.bytes[tail]), 0xa5)
        i = 0
        while i < 1001 { check.equal(tail + 1 + i, UInt32(b.bytes[tail + 1 + i]), UInt32(a.bytes[3 + i])); i += 1 }
        check.equal(tail + 1002, UInt32(b.bytes[tail + 1002]), 0xa5)
    }

    mutating func image() {
        let w = 37, h = 21
        guard let src = buffer(0, w * h * 4), let out = buffer(1, 128 * 64 * 4), let small = buffer(2, 64 * 64),
              let a = image(0, .r8g8b8a8Unorm, UInt32(w), UInt32(h)), let b = image(1, .r8g8b8a8Unorm, 128, 64),
              let c = image(2, .r8Unorm, 13, 7), let e = image(3, .r32Uint, 8, 8) else { return }
        func texel(_ x: Int, _ y: Int) -> UInt32 { 0xff00_0000 | UInt32(x * 6) | UInt32(y * 12) << 8 | 0x40_0000 }
        var i = 0
        while i < w * h { put(src, i, texel(i % w, i / w)); i += 1 }
        i = 0
        while i < 91 { small.bytes[i] = UInt8(i + 1); i += 1 }
        begin()
        d.pointee.cmdCopyBufferToImage(cb, src.buffer, a.image, VkBufferImageCopy(a.extent))
        d.pointee.cmdClearColorImage(cb, b.image, VkClearColorValue(0, 0, 1, 1))
        d.pointee.cmdCopyImage(cb, from: a.image, VkOffset2D(2, 3), to: b.image, VkOffset2D(5, 7), extent: VkExtent2D(20, 10))
        // Double the size, mirroring horizontally.
        d.pointee.cmdBlitImage(cb, from: a.image, VkOffset2D(16, 0), VkOffset2D(0, 8), to: b.image, VkOffset2D(64, 32), VkOffset2D(96, 48))
        d.pointee.cmdCopyImageToBuffer(cb, b.image, out.buffer, VkBufferImageCopy(b.extent))
        d.pointee.cmdCopyBufferToImage(cb, small.buffer, c.image, VkBufferImageCopy(c.extent))
        d.pointee.cmdCopyImageToBuffer(cb, c.image, small.buffer, VkBufferImageCopy(c.extent, bufferOffset: 257))
        d.pointee.cmdClearColorImage(cb, e.image, VkClearColorValue(uint: 0xdead_beef, 0, 0, 0))
        d.pointee.cmdCopyImageToBuffer(cb, e.image, small.buffer, VkBufferImageCopy(e.extent, bufferOffset: 1024))
        guard finish() else { return }
        var y = 0
        while y < 64 {
            var x = 0
            while x < 128 {
                var want: UInt32 = 0xffff_0000
                if x >= 5 && x < 25 && y >= 7 && y < 17 { want = texel(x - 5 + 2, y - 7 + 3) }
                if x >= 64 && x < 96 && y >= 32 && y < 48 { want = texel(15 - (x - 64) / 2, (y - 32) / 2) }
                check.near(y * 128 + x, get(out, y * 128 + x), want, 1)
                x += 1
            }
            y += 1
        }
        i = 0
        while i < 91 { check.equal(10000 + i, UInt32(small.bytes[257 + i]), UInt32(i + 1)); i += 1 }
        check.equal(10200, UInt32(small.bytes[256]) | UInt32(small.bytes[348]), 0)
        check.equal(10300, get(small, 256), 0xdead_beef); check.equal(10301, get(small, 319), 0xdead_beef)
    }

    // MARK: Rendering

    func vertex(_ b: VkMappedBuffer, _ i: Int, _ x: Float, _ y: Float, _ c: UInt32) {
        put(b, i * 3, x); put(b, i * 3 + 1, y); put(b, i * 3 + 2, c)
    }

    mutating func mesh() {
        guard let l = take(d.pointee.createPipelineLayout(pushConstantBytes: 16)) else { return }
        layout = l
        var c = VkGraphicsPipelineCreateInfo(vertex: .null, fragment: .null, layout: l, format: .r8g8b8a8Unorm)
        c.vertexBindings.append(.init(0, stride: 12))
        c.vertexAttributes.append(.init(0, .r32g32Sfloat))
        c.vertexAttributes.append(.init(1, .r8g8b8a8Unorm, offset: 8))
        guard let plain = pipeline(0, .meshVertex, .meshFragment, c) else { return }
        c.blend = .alpha
        guard let blended = pipeline(1, .meshVertex, .meshFragment, c) else { return }
        c.blend = VkPipelineColorBlendAttachmentState()
        c.cullMode = .back
        guard let culled = pipeline(2, .meshVertex, .meshFragment, c) else { return }
        guard let v = buffer(0, 12 * 16), let idx = buffer(1, 64), let out = buffer(2, 64 * 64 * 4),
              let t = image(0, .r8g8b8a8Unorm, 64, 64) else { return }
        let red: UInt32 = 0xff00_00ff, green: UInt32 = 0xff00_ff00, white: UInt32 = 0xffff_ffff
        // A unit square in the top-left quadrant, clockwise on screen.
        vertex(v, 0, -1, -1, red); vertex(v, 1, 0, -1, red); vertex(v, 2, 0, 0, red); vertex(v, 3, -1, 0, red)
        vertex(v, 4, -1, -1, green); vertex(v, 5, 0, -1, green); vertex(v, 6, 0, 0, green); vertex(v, 7, -1, 0, green)
        // Half-transparent blue triangle.
        vertex(v, 8, -1, -1, 0x80ff_0000); vertex(v, 9, 1, -1, 0x80ff_0000); vertex(v, 10, -1, 1, 0x80ff_0000)
        // Horizontal ramp from black to white.
        vertex(v, 11, -1, -1, 0xff00_0000); vertex(v, 12, 0, -1, white); vertex(v, 13, 0, 0, white); vertex(v, 14, -1, 0, 0xff00_0000)
        let order: [12 of UInt16] = [9, 9, 0, 1, 2, 0, 2, 3, 0, 2, 1, 0]
        var i = 0
        while i < 12 { Bytes.w16(order[i], idx.bytes, i * 2); i += 1 }
        put(idx, 8, UInt32(0)); put(idx, 9, UInt32(2)); put(idx, 10, UInt32(1)); put(idx, 11, UInt32(0)); put(idx, 12, UInt32(3)); put(idx, 13, UInt32(2))
        func at(_ x: Float, _ y: Float) { d.pointee.cmdPushConstants(cb, value: (Float(1), Float(1), x, y)) }
        let dev = d, cb = cb

        begin()
        dev.pointee.cmdBeginRendering(cb, VkRenderingInfo(t.view, area: VkRect2D(t.extent), load: .clear, clear: VkClearColorValue(0, 0, 0, 1)))
        dev.pointee.cmdBindPipeline(cb, .graphics, plain)
        dev.pointee.cmdBindVertexBuffer(cb, v.buffer)
        dev.pointee.cmdBindIndexBuffer(cb, idx.buffer)
        at(0, 0); dev.pointee.cmdDrawIndexed(cb, indexCount: 6, firstIndex: 2)
        // Bottom left, clipped to its left half.
        at(0, 1); dev.pointee.cmdSetScissor(cb, VkRect2D(0, 32, 16, 32))
        dev.pointee.cmdDrawIndexed(cb, indexCount: 6, firstIndex: 2, vertexOffset: 11)
        dev.pointee.cmdSetScissor(cb, VkRect2D(t.extent))
        dev.pointee.cmdClearAttachments(cb, VkClearColorValue(1, 1, 1, 1), VkRect2D(40, 40, 8, 8))
        // Clockwise geometry is culled; counter-clockwise survives.
        dev.pointee.cmdBindPipeline(cb, .graphics, culled)
        at(1, 1); dev.pointee.cmdDrawIndexed(cb, indexCount: 6, firstIndex: 2, vertexOffset: 4)
        dev.pointee.cmdBindIndexBuffer(cb, idx.buffer, offset: 32, type: .uint32)
        at(1, 0); dev.pointee.cmdDrawIndexed(cb, indexCount: 6, vertexOffset: 4)
        dev.pointee.cmdBindPipeline(cb, .graphics, blended)
        at(0, 0); dev.pointee.cmdSetScissor(cb, VkRect2D(0, 0, 8, 8))
        dev.pointee.cmdDraw(cb, vertexCount: 3, firstVertex: 8)
        dev.pointee.cmdEndRendering(cb)
        dev.pointee.cmdCopyImageToBuffer(cb, t.image, out.buffer, VkBufferImageCopy(t.extent))
        guard finish() else { return }
        func px(_ x: Int, _ y: Int) -> UInt32 { get(out, y * 64 + x) }
        sample(1, px(16, 16), red)
        sample(2, px(31, 31), red)
        sample(3, px(48, 16), green)
        sample(4, px(36, 36), 0xff00_0000)
        sample(5, px(44, 44), white)
        sample(6, px(48, 48), 0xff00_0000)
        sample(7, px(20, 48), 0xff00_0000)
        sample(8, px(8, 48), 0xff44_4444, 3)
        sample(9, px(2, 2), 0xff80_007f, 2)
        sample(10, px(8, 8), red)
    }

    mutating func canvas() {
        guard let out = buffer(0, 64 * 64 * 4), let t = image(0, .b8g8r8a8Unorm, 64, 64) else { return }
        // Every glyph is an L: the left column and the bottom row.
        guard var c = Canvas2D.make(&d.pointee, cb, format: .b8g8r8a8Unorm, capacity: 16, glyph: { _ in
            16 | 16 << 5 | 16 << 10 | 16 << 15 | 16 << 20 | 16 << 25 | 31 << 30
        }) else { _ = note(d.pointee.shaderDiagnostic.error != .none ? .invalidShader : .outOfDeviceMemory); return }
        defer { c.destroy(&d.pointee) }
        begin()
        d.pointee.cmdBeginRendering(cb, VkRenderingInfo(t.view, area: VkRect2D(t.extent), load: .clear, clear: VkClearColorValue(0, 0, 0, 1)))
        c.fill(0, 0, 32, 8, Canvas2D.rgb(0xff0000))
        c.glyph(65, 0, 10, scale: 2, Canvas2D.rgb(0x00ff00))
        c.box(32, 0, 32, 32, radius: 10, Canvas2D.rgb(0x0000ff))
        c.box(32, 32, 32, 32, radius: 4, Canvas2D.rgb(0xffffff), outline: 4)
        c.flush(d.pointee, cb, t.extent)
        c.fill(0, 0, 8, 8, Canvas2D.rgb(0xffff00))
        c.flush(d.pointee, cb, t.extent, dx: 4, dy: 40)
        d.pointee.cmdEndRendering(cb)
        d.pointee.cmdCopyImageToBuffer(cb, t.image, out.buffer, VkBufferImageCopy(t.extent))
        guard finish() else { return }
        func px(_ x: Int, _ y: Int) -> UInt32 { get(out, y * 64 + x) }
        sample(1, px(10, 4), 0xffff_0000)
        sample(2, px(1, 12), 0xff00_ff00)
        sample(3, px(5, 12), 0xff00_0000)
        sample(4, px(9, 23), 0xff00_ff00)
        sample(5, px(48, 16), 0xff00_00ff)
        sample(6, px(32, 0), 0xff00_0000)
        sample(7, px(48, 33), 0xffff_ffff)
        sample(8, px(48, 48), 0xff00_0000)
        sample(9, px(6, 42), 0xffff_ff00)
        sample(10, px(2, 42), 0xff00_0000)
    }

    // MARK: Compute

    mutating func compute(_ report: (VulkanCheck) -> Void) {
        let bindings: [3 of VkDescriptorSetLayoutBinding] = [.init(0, .storageBuffer), .init(1, .uniformBufferDynamic), .init(2, .combinedImageSampler)]
        guard let sl = take(d.pointee.createDescriptorSetLayout(bindings)) else { return }
        setLayout = sl
        guard let l = take(d.pointee.createPipelineLayout(sl, pushConstantBytes: 24)) else { return }
        layout = l
        guard let m = take(d.pointee.createShaderModule(.checkCompute)) else { return }
        let made = d.pointee.createComputePipeline(m, layout: l)
        d.pointee.destroyShaderModule(m)
        guard let p = take(made) else { return }
        pipelines[0] = p
        let n = 128
        guard let s = take(d.pointee.allocateDescriptorSet(sl)) else { return }
        set = s
        guard let smp = take(d.pointee.createSampler(VkSamplerCreateInfo())) else { return }
        sampler = smp
        guard let out = buffer(0, 16 + n * 128), let u = buffer(1, 128), let texels = buffer(2, 64),
              let t = image(0, .r8g8b8a8Unorm, 4, 4) else { return }
        func texel(_ x: Int, _ y: Int) -> UInt32 { 0xff20_0000 | UInt32(x * 80) | UInt32(y * 70) << 8 }
        var i = 0
        while i < 16 { put(texels, i, texel(i % 4, i / 4)); i += 1 }
        let seed: UInt32 = 0x1234_5678, div = 7
        let o = 16
        put(u, o, Float(0.5)); put(u, o + 1, Float(-1)); put(u, o + 2, Float(2)); put(u, o + 3, Float(3))
        put(u, o + 4, UInt32(bitPattern: -10)); put(u, o + 5, UInt32(30))
        put(u, o + 8, Float(2)); put(u, o + 9, Float(0.5)); put(u, o + 12, Float(-1)); put(u, o + 13, Float(3))
        guard note(d.pointee.updateDescriptorSet(VkWriteDescriptorSet(set, 0, .storageBuffer, buffer: out.buffer))),
              note(d.pointee.updateDescriptorSet(VkWriteDescriptorSet(set, 1, .uniformBufferDynamic, buffer: u.buffer, range: 64))),
              note(d.pointee.updateDescriptorSet(VkWriteDescriptorSet(set, 2, view: t.view, sampler: sampler))) else { return }
        begin()
        d.pointee.cmdCopyBufferToImage(cb, texels.buffer, t.image, VkBufferImageCopy(t.extent))
        d.pointee.cmdBindPipeline(cb, .compute, p)
        d.pointee.cmdBindDescriptorSet(cb, .compute, set, dynamicOffset: 64)
        d.pointee.cmdPushConstants(cb, value: (seed, Float(1.75), Int32(div), Float(0.5), Float(-2), Float(7)))
        d.pointee.cmdDispatch(cb, 2, 2)
        guard finish() else { return }

        // Each output is tallied apart so one run shows every wrong one.
        var total: UInt32 = 0, peak: UInt32 = 0
        i = 0
        while i < n { total += UInt32(i); peak = max(peak, (UInt32(i) &* 2_654_435_761 &+ seed) >> 8); i += 1 }
        check.equal(100, get(out, 0), total)
        check.equal(101, get(out, 1), peak)
        var k = 0
        while k < 28 {
            var one = VulkanCheck(stage: "compute-output")
            let floats: [9 of Int] = [11, 12, 13, 14, 15, 16, 17, 18, 26]
            var col = -1, j = 0
            while j < 9 { if floats[j] == k { col = j }; j += 1 }
            if k == 22 { col = 9 }
            if k == 20 { col = 10 }
            if col >= 0 {
                j = 0
                while j < VulkanReference.samples.count {
                    let g = get(out, 4 + VulkanReference.samples[j] * 32 + k), want = VulkanReference.expected[j * 11 + col]
                    if k == 22 { one.near(k, g, 0x40ff_8000 | UInt32(want), 1) }
                    else if k == 20 { one.equal(k, g, UInt32(bitPattern: Int32(want))) }
                    else { one.close(k, g, want, k == 26 || k == 13 || k == 14 ? 0.01 : 0.003) }
                    j += 1
                }
            } else {
                i = 0
                while i < n {
                    let g = get(out, 4 + i * 32 + k)
                    let x = UInt32(i), h = x &* 2_654_435_761 &+ seed, s = i - 40
                    func int(_ v: Int) -> UInt32 { UInt32(truncatingIfNeeded: v) }
                    switch k {
                    case 0: one.equal(k, g, h)
                    case 1: one.equal(k, g, h / 1000)
                    case 2: one.equal(k, g, h % UInt32(div))
                    case 3: one.equal(k, g, int(s / div))
                    case 4: one.equal(k, g, int((s % div + div) % div))
                    case 5:
                        var a = 0, b = 1, q = 0
                        while q < i % 16 { (a, b) = (b, a + b); q += 1 }
                        one.equal(k, g, int(a))
                    case 6: one.equal(k, g, int((i & 3) * 10 + 10))
                    case 7:
                        let msb = h == 0 ? -1 : 31 - h.leadingZeroBitCount
                        one.equal(k, g, int(h.nonzeroBitCount) | int(msb) << 8 | int((h | 0x8000_0000).trailingZeroBitCount) << 16)
                    case 8:
                        var r: UInt32 = 0, q = 0
                        while q < 32 { r |= (x >> UInt32(q) & 1) << UInt32(31 - q); q += 1 }
                        one.equal(k, g, (h >> 5 & 0x7ff) ^ r >> 3)
                    case 9: one.equal(k, g, int(min(max(s >> 2, -5), 7) + s + max(s, -10) - min(s, 30)))
                    case 10:
                        let gx = i % 16, gy = i / 16
                        let local = (gy % 4) * 8 + gx % 8, group = ((gx / 8) << 8) | ((gy / 4) << 16)
                        one.equal(k, g, int(local | group | ((n * 32 & 0xff) << 24)))
                    case 19: one.close(k, g, Float((i + 1) & 3) + 1 + (i & 3 == 2 ? 90 : 30))
                    case 21:
                        let f = Float(i) * 0.37 - 9
                        one.equal(k, g, (f > 0 && s < 20) || i == 3 ? 1 : 0)
                    case 23: one.near(k, g, texel(i % 4, i / 4 % 4), 1)
                    case 24: one.near(k, g, texel(i & 3, i >> 2 & 3), 1)
                    case 25:
                        var acc = 0, q = 1
                        while q <= i % 10 { acc += q; q += 2 }
                        one.close(k, g, Float(acc))
                    default: one.equal(k, g, 404)
                    }
                    i += 1
                }
            }
            check.checks += one.checks
            if one.failures > 0 {
                if check.failures == 0 { check.at = one.at; check.got = one.got; check.want = one.want }
                check.failures += one.failures
                report(one)
            }
            k += 1
        }
    }
}

/// Values `check.comp` produces for a few invocations.
enum VulkanReference {
    static let samples: [10 of Int] = [1, 3, 17, 24, 25, 31, 51, 77, 101, 127]
    static let expected: [110 of Float] = [
        -29.63000, -0.49214, 35.50851, 1.97358, -4.66500, 27.06123, -34.67750, 0.50000, -1.07677, 94.00000, -25.00000,
        -24.89000, -1.67259, 31.95466, 1.85298, -3.37000, 24.90195, -31.53250, 8.50000, -0.99922, 28.00000, -23.00000,
        -8.71000, -1.34646, 10.86582, 1.40210, 0.82830, 10.45140, -9.51750, 9.50000, -0.11166, 74.00000, -8.00000,
        -0.12000, 0.86814, 2.63311, 1.54435, 3.20950, 4.72348, 1.49000, 2.00000, 0.91492, 224.00000, 0.00000,
        3.25000, 1.19505, 3.14600, 1.63645, 1.41247, 4.05903, 3.06250, 0.50000, 0.95689, 64.00000, 0.00000,
        10.47000, -0.37536, 10.55985, 2.68064, 6.60036, 0.64869, 12.49750, 6.00000, 1.11835, 120.00000, 7.00000,
        34.87000, 0.53453, 44.04889, 2.34029, 12.21000, -7.81556, 43.94750, 8.50000, 1.80335, 222.00000, 29.00000,
        68.49000, 1.57676, 107.20614, 2.27301, 19.04500, -17.69985, 84.83250, 9.50000, 2.69347, 125.00000, 58.00000,
        101.37000, 0.58808, 184.93887, 2.30043, 24.58500, -26.66902, 122.57250, 9.50000, 7.69980, 94.00000, 85.00000,
        132.99000, 0.92513, 297.94469, 2.31511, 31.42000, -36.33930, 163.45751, 6.00000, -1.77174, 252.00000, 113.00000,
    ]
}
