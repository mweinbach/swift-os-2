import SwiftOSDriverCore

struct BindState {
    var pipeline = VkPipeline.null
    var sets = InlineArray<4, VkDescriptorSet>(repeating: .null)
    var dynamic = InlineArray<16, UInt32>(repeating: 0)
    var dirty = true
    var bindings = AdrenoBindings(uniforms: 0, vectors: 0)
}

struct CommandObject {
    enum State { case initial, recording, executable, invalid }
    var memory: DMABuffer
    var stream: AdrenoStream
    var state = State.initial
    var error = VkResult.success
    var length: UInt32 = 0
    var fence: UInt64 = 0
    /// Per-draw data fills the block from the end.
    var top: Int

    var graphics = BindState(), compute = BindState()
    var push = InlineArray<32, UInt32>(repeating: 0)
    var emitted = VkPipeline.null
    var viewport: VkViewport?, scissor: VkRect2D?
    var viewDirty = true
    var vertexAddress = InlineArray<8, UInt64>(repeating: 0)
    var vertexBytes = InlineArray<8, UInt32>(repeating: 0)
    var vertexDirty = true
    var indices: UInt64 = 0, indexCount: UInt32 = 0, wideIndices = false
    var target: ImageObject?
    var area = VkRect2D(0, 0, 0, 0)

    init(_ m: DMABuffer) {
        memory = m; top = m.cpu.count
        stream = AdrenoStream(m.cpu)
    }

    mutating func fail(_ r: VkResult = .unknown) { if error == .success { error = r } }

    /// Zeroed memory that lives as long as the recording.
    mutating func data(_ n: Int) -> DMABuffer? {
        let at = (top - n) & ~63
        guard at >= Int(stream.byteCount) + 4096, let b = memory.slice(at, n) else { fail(.outOfDeviceMemory); return nil }
        top = at
        Bytes.zero(b.cpu)
        return b
    }
}

extension AdrenoStream {
    mutating func limit(_ words: Int) { ceiling = min(words, storage.count) }
}

extension VulkanDevice {
    public mutating func allocateCommandBuffer() -> VkOutcome<VkCommandBuffer> {
        if lost { return .init(fail: .deviceLost) }
        guard commands.live < commands.slots.count, let m = allocateMapped(config.commandBytes) else { return .init(fail: .outOfDeviceMemory) }
        return .init(commands.insert(CommandObject(m))!)
    }

    public mutating func freeCommandBuffer(_ h: VkCommandBuffer) {
        guard let c = commands.remove(h) else { return }
        _ = wait(for: c.fence, nanoseconds: .max)
        release(c.memory)
    }

    @discardableResult
    public mutating func resetCommandBuffer(_ h: VkCommandBuffer) -> VkResult {
        poll()
        guard let c = commands.pointer(h), c.pointee.fence <= completed else { return .unknown }
        c.pointee = CommandObject(c.pointee.memory)
        return .success
    }

    @discardableResult
    public mutating func beginCommandBuffer(_ h: VkCommandBuffer) -> VkResult {
        let r = resetCommandBuffer(h)
        guard r == .success, let c = commands.pointer(h) else { return r }
        c.pointee.state = .recording
        c.pointee.stream.begin(tileBytes: tileBytes, border: code.device)
        return .success
    }

    /// Ends recording and reports the first error any command met.
    @discardableResult
    public mutating func endCommandBuffer(_ h: VkCommandBuffer) -> VkResult {
        guard let c = commands.pointer(h), c.pointee.state == .recording else { return .unknown }
        if c.pointee.target != nil { c.pointee.fail() }
        let n = c.pointee.stream.finish()
        if n == nil { c.pointee.fail(.outOfDeviceMemory) }
        guard c.pointee.error == .success, let n else { c.pointee.state = .invalid; return c.pointee.error }
        c.pointee.length = n
        c.pointee.state = .executable
        let m = c.pointee.memory
        if let s = m.slice(0, Int(n)) { dma.syncForDevice(s) }
        if let s = m.slice(c.pointee.top, m.cpu.count - c.pointee.top) { dma.syncForDevice(s) }
        return .success
    }

    func recording(_ h: VkCommandBuffer) -> UnsafeMutablePointer<CommandObject>? {
        guard let c = commands.pointer(h), c.pointee.state == .recording, c.pointee.error == .success else { return nil }
        c.pointee.stream.limit((c.pointee.top - 1024) / 4)
        return c
    }

    func outside(_ h: VkCommandBuffer) -> UnsafeMutablePointer<CommandObject>? {
        guard let c = recording(h) else { return nil }
        if c.pointee.target != nil { c.pointee.fail(); return nil }
        return c
    }

    // MARK: State

    public func cmdBindPipeline(_ h: VkCommandBuffer, _ point: VkPipelineBindPoint, _ p: VkPipeline) {
        guard let c = recording(h) else { return }
        guard let o = pipelines.pointer(p), o.pointee.compute == (point == .compute) else { c.pointee.fail(); return }
        if point == .compute {
            if c.pointee.compute.pipeline != p { c.pointee.compute.pipeline = p; c.pointee.compute.dirty = true }
        } else if c.pointee.graphics.pipeline != p {
            c.pointee.graphics.pipeline = p; c.pointee.graphics.dirty = true
            c.pointee.viewDirty = true; c.pointee.vertexDirty = true
        }
    }

    public func cmdBindDescriptorSet(_ h: VkCommandBuffer, _ point: VkPipelineBindPoint, index: Int = 0, _ s: VkDescriptorSet,
                                     dynamicOffset: UInt32 = 0) {
        withUnsafePointer(to: dynamicOffset) { cmdBindDescriptorSet(h, point, index: index, s, dynamicOffsets: UnsafeBufferPointer(start: $0, count: 1)) }
    }

    /// Up to four dynamic offsets per set, in binding order.
    public func cmdBindDescriptorSet(_ h: VkCommandBuffer, _ point: VkPipelineBindPoint, index: Int, _ s: VkDescriptorSet,
                                     dynamicOffsets: UnsafeBufferPointer<UInt32>) {
        guard let c = recording(h) else { return }
        guard index >= 0, index < 4, sets.index(s) != nil, dynamicOffsets.count <= 4 else { c.pointee.fail(); return }
        var b = point == .compute ? c.pointee.compute : c.pointee.graphics
        b.sets[index] = s
        var i = 0
        while i < 4 { b.dynamic[index * 4 + i] = i < dynamicOffsets.count ? dynamicOffsets[i] : 0; i += 1 }
        b.dirty = true
        if point == .compute { c.pointee.compute = b } else { c.pointee.graphics = b }
    }

    public func cmdPushConstants(_ h: VkCommandBuffer, offset: Int = 0, _ data: UnsafeRawBufferPointer) {
        guard let c = recording(h) else { return }
        guard offset % 4 == 0, data.count % 4 == 0, Bytes.fits(ShaderABI.pushBytes, at: offset, length: data.count) else { c.pointee.fail(); return }
        var i = 0
        while i < data.count { c.pointee.push[(offset + i) / 4] = Bytes.r32(data, i); i += 4 }
        c.pointee.graphics.dirty = true; c.pointee.compute.dirty = true
    }

    public func cmdPushConstants<T>(_ h: VkCommandBuffer, offset: Int = 0, value: T) {
        withUnsafeBytes(of: value) { cmdPushConstants(h, offset: offset, $0) }
    }

    public func cmdSetViewport(_ h: VkCommandBuffer, _ v: VkViewport) {
        guard let c = recording(h) else { return }
        guard v.width > 0, v.height != 0 else { c.pointee.fail(); return }
        c.pointee.viewport = v; c.pointee.viewDirty = true
    }
    public func cmdSetScissor(_ h: VkCommandBuffer, _ r: VkRect2D) {
        guard let c = recording(h) else { return }
        c.pointee.scissor = r; c.pointee.viewDirty = true
    }

    public func cmdBindVertexBuffer(_ h: VkCommandBuffer, binding: Int = 0, _ b: VkBuffer, offset: UInt64 = 0) {
        guard let c = recording(h) else { return }
        guard binding >= 0, binding < 8, let o = bound(b), o.usage.contains(.vertex), offset < o.size else { c.pointee.fail(); return }
        c.pointee.vertexAddress[binding] = o.address + offset
        c.pointee.vertexBytes[binding] = UInt32(o.size - offset)
        c.pointee.vertexDirty = true
    }

    public func cmdBindIndexBuffer(_ h: VkCommandBuffer, _ b: VkBuffer, offset: UInt64 = 0, type: VkIndexType = .uint16) {
        guard let c = recording(h) else { return }
        let w: UInt64 = type == .uint32 ? 4 : 2
        guard let o = bound(b), o.usage.contains(.index), offset < o.size, offset % w == 0 else { c.pointee.fail(); return }
        c.pointee.indices = o.address + offset
        c.pointee.indexCount = UInt32((o.size - offset) / w)
        c.pointee.wideIndices = w == 4
    }

    func descriptor(_ b: BindState, _ set: UInt8, _ binding: UInt8) -> (Descriptor, UInt64)? {
        guard let s = sets.pointer(b.sets[Int(set)]), let i = s.pointee.layout.find(UInt32(binding)) else { return nil }
        var extra: UInt64 = 0
        if s.pointee.layout.bindings[i].type.isDynamic {
            var k = 0, j = 0
            while j < s.pointee.layout.count {
                let o = s.pointee.layout.bindings[j]
                if o.type.isDynamic && o.binding < UInt32(binding) { k += 1 }
                j += 1
            }
            guard k < 4 else { return nil }
            extra = UInt64(b.dynamic[Int(set) * 4 + k])
        }
        return (s.pointee.entries[i], extra)
    }

    /// Writes the uniform block and descriptors the next draw reads.
    func resolve(_ c: UnsafeMutablePointer<CommandObject>, _ b: inout BindState, _ r: ShaderResources,
                 groups: (UInt32, UInt32, UInt32) = (0, 0, 0)) -> Bool {
        let vectors = ShaderABI.bufferVector + r.bufferCount
        guard let u = c.pointee.data(vectors * 16) else { return false }
        var i = 0
        while i < 32 { Bytes.w32(c.pointee.push[i], u.cpu, i * 4); i += 1 }
        let g = ShaderABI.groupsVector * 16
        Bytes.w32(groups.0, u.cpu, g); Bytes.w32(groups.1, u.cpu, g + 4); Bytes.w32(groups.2, u.cpu, g + 8)
        i = 0
        while i < r.bufferCount {
            guard let (d, extra) = descriptor(b, r.buffers[i].set, r.buffers[i].binding), let o = bound(d.buffer),
                  range(d.offset + extra, d.range, o.size) != nil else { c.pointee.fail(); return false }
            let at = (ShaderABI.bufferVector + i) * 16
            Bytes.w64(o.address + d.offset + extra, u.cpu, at)
            Bytes.w32(UInt32(d.range), u.cpu, at + 8)
            i += 1
        }
        var out = AdrenoBindings(uniforms: u.device, vectors: UInt32(vectors))
        if r.textureCount > 0 {
            guard let t = c.pointee.data(r.textureCount * 128) else { return false }
            i = 0
            while i < r.textureCount {
                let k = r.textures[i]
                guard let (d, _) = descriptor(b, k.set, k.binding), let v = bound(d.view) else { c.pointee.fail(); return false }
                var s = AdrenoSampler()
                if k.hasSampler {
                    guard let (e, _) = descriptor(b, k.samplerSet, k.samplerBinding), let x = samplers.get(e.sampler) else { c.pointee.fail(); return false }
                    s = x
                }
                AdrenoDescriptor.texture(v.image, into: t.cpu, at: i * 128)
                AdrenoDescriptor.sampler(s, into: t.cpu, at: i * 128 + 64)
                i += 1
            }
            out.descriptors = t.device
        }
        c.pointee.stream.limit((c.pointee.top - 1024) / 4)
        b.bindings = out
        b.dirty = false
        return true
    }

    // MARK: Rendering

    public func cmdBeginRendering(_ h: VkCommandBuffer, _ info: VkRenderingInfo) {
        guard let c = outside(h) else { return }
        guard let t = bound(info.colorAttachment), t.usage.contains(.colorAttachment),
              inside(info.renderArea.offset, info.renderArea.extent, t.image) else { c.pointee.fail(); return }
        c.pointee.stream.beginPass(t.image)
        c.pointee.target = t
        c.pointee.area = info.renderArea
        c.pointee.emitted = .null
        c.pointee.viewDirty = true; c.pointee.vertexDirty = true; c.pointee.graphics.dirty = true
        if info.loadOp == .clear { clear(c, info.renderArea, info.clearValue) }
    }

    public func cmdEndRendering(_ h: VkCommandBuffer) {
        guard let c = recording(h) else { return }
        guard c.pointee.target != nil else { c.pointee.fail(); return }
        c.pointee.stream.endPass()
        c.pointee.target = nil
    }

    public func cmdClearAttachments(_ h: VkCommandBuffer, _ color: VkClearColorValue, _ rect: VkRect2D) {
        guard let c = recording(h) else { return }
        guard c.pointee.target != nil else { c.pointee.fail(); return }
        clear(c, clip(rect, c.pointee.area), color)
    }

    func clip(_ r: VkRect2D, _ to: VkRect2D) -> VkRect2D {
        let x0 = max(Int64(r.offset.x), Int64(to.offset.x)), y0 = max(Int64(r.offset.y), Int64(to.offset.y))
        let x1 = min(Int64(r.offset.x) + Int64(r.extent.width), Int64(to.offset.x) + Int64(to.extent.width))
        let y1 = min(Int64(r.offset.y) + Int64(r.extent.height), Int64(to.offset.y) + Int64(to.extent.height))
        guard x1 > x0, y1 > y0 else { return VkRect2D(0, 0, 0, 0) }
        return VkRect2D(Int32(x0), Int32(y0), UInt32(x1 - x0), UInt32(y1 - y0))
    }

    func cover(_ c: UnsafeMutablePointer<CommandObject>, _ rect: VkRect2D, _ p: AdrenoInternal.Program,
               _ v: (UInt32, UInt32, UInt32, UInt32), descriptors: UInt64 = 0) {
        guard rect.extent.width > 0, rect.extent.height > 0, let u = c.pointee.data(16) else { return }
        Bytes.w32(v.0, u.cpu, 0); Bytes.w32(v.1, u.cpu, 4); Bytes.w32(v.2, u.cpu, 8); Bytes.w32(v.3, u.cpu, 12)
        let g = AdrenoInternal.pipeline(program(.cover), program(p), blit: p != .clear)
        c.pointee.stream.limit((c.pointee.top - 1024) / 4)
        c.pointee.stream.viewport(x: Float(rect.offset.x), y: Float(rect.offset.y), width: Float(rect.extent.width), height: Float(rect.extent.height))
        c.pointee.stream.scissor(rect.adreno)
        c.pointee.stream.bind(g)
        c.pointee.stream.bind(AdrenoBindings(uniforms: u.device, vectors: 1, descriptors: descriptors), for: g)
        c.pointee.stream.draw(.triangles, count: 3)
        c.pointee.emitted = .null
        c.pointee.viewDirty = true; c.pointee.vertexDirty = true; c.pointee.graphics.dirty = true
    }

    func clear(_ c: UnsafeMutablePointer<CommandObject>, _ rect: VkRect2D, _ color: VkClearColorValue) {
        cover(c, rect, .clear, color.bits)
    }

    /// Emits whatever state changed since the last draw.
    func prepare(_ h: VkCommandBuffer) -> (UnsafeMutablePointer<CommandObject>, AdrenoPrimitive)? {
        guard let c = recording(h) else { return nil }
        let handle = c.pointee.graphics.pipeline
        guard let t = c.pointee.target, let p = pipelines.pointer(handle), p.pointee.format == t.format else { c.pointee.fail(); return nil }
        if c.pointee.emitted != handle {
            c.pointee.stream.bind(p.pointee.graphics)
            c.pointee.emitted = handle
            c.pointee.graphics.dirty = true
        }
        if c.pointee.viewDirty {
            let a = c.pointee.area
            let v = p.pointee.viewport ?? c.pointee.viewport ?? VkViewport(Float(a.offset.x), Float(a.offset.y), Float(a.extent.width), Float(a.extent.height))
            c.pointee.stream.viewport(x: v.x, y: v.y, width: v.width, height: v.height, near: v.minDepth, far: v.maxDepth)
            c.pointee.stream.scissor(clip(p.pointee.scissor ?? c.pointee.scissor ?? a, a).adreno)
            c.pointee.viewDirty = false
        }
        if c.pointee.vertexDirty {
            var i = 0
            while i < 8 {
                if p.pointee.vertexMask & (1 << UInt32(i)) != 0 {
                    guard c.pointee.vertexBytes[i] > 0 else { c.pointee.fail(); return nil }
                    c.pointee.stream.vertices(i, c.pointee.vertexAddress[i], bytes: c.pointee.vertexBytes[i], stride: p.pointee.graphics.strides[i])
                }
                i += 1
            }
            c.pointee.vertexDirty = false
        }
        if c.pointee.graphics.dirty {
            var b = c.pointee.graphics
            guard resolve(c, &b, p.pointee.resources) else { return nil }
            c.pointee.graphics = b
            c.pointee.stream.bind(b.bindings, for: p.pointee.graphics)
        }
        return (c, p.pointee.graphics.primitive)
    }

    public func cmdDraw(_ h: VkCommandBuffer, vertexCount: UInt32, instanceCount: UInt32 = 1, firstVertex: UInt32 = 0, firstInstance: UInt32 = 0) {
        guard let (c, k) = prepare(h) else { return }
        c.pointee.stream.draw(k, count: vertexCount, instances: instanceCount, first: firstVertex, firstInstance: firstInstance)
    }

    public func cmdDrawIndexed(_ h: VkCommandBuffer, indexCount: UInt32, instanceCount: UInt32 = 1, firstIndex: UInt32 = 0,
                               vertexOffset: Int32 = 0, firstInstance: UInt32 = 0) {
        guard let (c, k) = prepare(h) else { return }
        guard c.pointee.indices != 0, UInt64(firstIndex) + UInt64(indexCount) <= UInt64(c.pointee.indexCount) else { c.pointee.fail(); return }
        c.pointee.stream.draw(k, indices: c.pointee.indices, wide: c.pointee.wideIndices, limit: c.pointee.indexCount, count: indexCount,
                              instances: instanceCount, first: firstIndex, offset: vertexOffset, firstInstance: firstInstance)
    }

    // MARK: Compute

    public func cmdDispatch(_ h: VkCommandBuffer, _ x: UInt32, _ y: UInt32 = 1, _ z: UInt32 = 1) {
        guard let c = outside(h) else { return }
        guard let p = pipelines.pointer(c.pointee.compute.pipeline), x <= 65535, y <= 65535, z <= 65535 else { c.pointee.fail(); return }
        guard x > 0, y > 0, z > 0 else { return }
        var b = c.pointee.compute
        guard resolve(c, &b, p.pointee.resources, groups: (x, y, z)) else { return }
        c.pointee.compute = b
        c.pointee.stream.dispatch(p.pointee.program, b.bindings, local: p.pointee.localSize, groups: (x, y, z))
    }

    // MARK: Barriers and queries

    /// The stream already orders dispatches, passes and transfers; this
    /// forces a full flush for anything else.
    public func cmdPipelineBarrier(_ h: VkCommandBuffer, from: VkPipelineStage = .allCommands, to: VkPipelineStage = .allCommands) {
        guard let c = recording(h) else { return }
        if c.pointee.stream.dirty || c.pointee.target != nil { c.pointee.stream.barrier() }
    }

    public func cmdWriteTimestamp(_ h: VkCommandBuffer, _ pool: VkQueryPool, _ i: Int) {
        guard let c = recording(h) else { return }
        guard let q = queries.get(pool), i >= 0, i < q.count else { c.pointee.fail(); return }
        let at = code.device + UInt64(q.offset + i * 8)
        c.pointee.stream.barrier()
        c.pointee.stream.append { $0.timestamp(at) }
    }

    public func cmdResetQueryPool(_ h: VkCommandBuffer, _ pool: VkQueryPool) {
        guard let c = outside(h) else { return }
        guard let q = queries.get(pool) else { c.pointee.fail(); return }
        let at = code.device + UInt64(q.offset)
        if c.pointee.stream.dirty { c.pointee.stream.barrier() }
        c.pointee.stream.append { e in
            var i = 0
            while i < q.count * 2 { e.write(at + UInt64(i * 4), 0); i += 1 }
        }
    }
}
