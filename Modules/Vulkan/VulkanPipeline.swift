import SwiftOSDriverCore

extension VulkanDevice {
    // MARK: Descriptors

    public mutating func createDescriptorSetLayout(_ bindings: UnsafeBufferPointer<VkDescriptorSetLayoutBinding>) -> VkOutcome<VkDescriptorSetLayout> {
        guard bindings.count <= 16 else { return .init(fail: .featureNotPresent) }
        var l = LayoutObject()
        var i = 0
        while i < bindings.count {
            let b = bindings[i]
            guard b.binding < 32 else { return .init(fail: .featureNotPresent) }
            guard l.find(b.binding) == nil else { return .init(fail: .unknown) }
            l.bindings[i] = b
            l.count += 1
            i += 1
        }
        guard let h = setLayouts.insert(l) else { return .init(fail: .outOfHostMemory) }
        return .init(h)
    }
    public mutating func destroyDescriptorSetLayout(_ h: VkDescriptorSetLayout) { setLayouts.remove(h) }

    public mutating func createPipelineLayout(_ sets: UnsafeBufferPointer<VkDescriptorSetLayout> = .init(start: nil, count: 0),
                                              pushConstantBytes: Int = 0) -> VkOutcome<VkPipelineLayout> {
        guard sets.count <= 4, pushConstantBytes >= 0, pushConstantBytes <= ShaderABI.pushBytes else { return .init(fail: .featureNotPresent) }
        var l = PipelineLayoutObject()
        while l.count < sets.count {
            guard let s = setLayouts.get(sets[l.count]) else { return .init(fail: .unknown) }
            l.sets[l.count] = s
            l.count += 1
        }
        l.pushBytes = pushConstantBytes
        guard let h = layouts.insert(l) else { return .init(fail: .outOfHostMemory) }
        return .init(h)
    }
    public mutating func destroyPipelineLayout(_ h: VkPipelineLayout) { layouts.remove(h) }

    public mutating func allocateDescriptorSet(_ layout: VkDescriptorSetLayout) -> VkOutcome<VkDescriptorSet> {
        guard let l = setLayouts.get(layout) else { return .init(fail: .unknown) }
        guard let h = sets.insert(SetObject(layout: l)) else { return .init(fail: .outOfPoolMemory) }
        return .init(h)
    }
    public mutating func freeDescriptorSet(_ h: VkDescriptorSet) { sets.remove(h) }

    @discardableResult
    public mutating func updateDescriptorSet(_ w: VkWriteDescriptorSet) -> VkResult {
        guard let s = sets.pointer(w.set), let i = s.pointee.layout.find(w.binding), s.pointee.layout.bindings[i].type == w.type else { return .unknown }
        var d = Descriptor()
        if w.type.isBuffer {
            guard let b = bound(w.buffer), w.offset & 3 == 0, let r = range(w.offset, w.range, b.size) else { return .unknown }
            let storage = w.type == .storageBuffer || w.type == .storageBufferDynamic
            guard b.usage.contains(storage ? .storage : .uniform) else { return .unknown }
            d.buffer = w.buffer; d.offset = r.0; d.range = r.1
        } else {
            if w.type != .sampler {
                guard let v = bound(w.view), v.usage.contains(.sampled) else { return .unknown }
                d.view = w.view
            }
            if w.type != .sampledImage {
                guard samplers.index(w.sampler) != nil else { return .unknown }
                d.sampler = w.sampler
            }
        }
        s.pointee.entries[i] = d
        return .success
    }

    // MARK: Shaders

    public mutating func createShaderModule(_ spirv: UnsafeRawBufferPointer) -> VkOutcome<VkShaderModule> {
        guard spirv.count >= 20, spirv.count % 4 == 0, Bytes.r32(spirv, 0) == 0x0723_0203 else { return .init(fail: .invalidShader) }
        guard shaders.live < shaders.slots.count, let at = moduleHeap.allocate(spirv.count, alignment: 16) else { return .init(fail: .outOfHostMemory) }
        _ = Bytes.move(spirv, into: modules, at: at)
        return .init(shaders.insert(ModuleObject(offset: at, size: spirv.count))!)
    }
    public mutating func destroyShaderModule(_ h: VkShaderModule) {
        if let m = shaders.remove(h) { moduleHeap.free(m.offset) }
    }

    mutating func compile(_ h: VkShaderModule, _ stage: ShaderStage, _ link: ShaderLinkage?, _ res: inout ShaderResources,
                          into out: Int) -> (info: ShaderInfo, program: AdrenoProgram, bytes: Int)? {
        guard let m = shaders.get(h) else { shaderDiagnostic = ShaderDiagnostic(); shaderDiagnostic.error = .malformed; return nil }
        let room = UnsafeMutableBufferPointer(rebasing: assembly[out..<assembly.count])
        var d = ShaderDiagnostic()
        let r = SPIRVCompiler.compile(Bytes.part(Bytes.frozen(modules), m.offset, m.size), stage: stage, linkage: link,
                                      resources: &res, code: room, scratch: scratch, diagnostic: &d)
        shaderDiagnostic = d
        guard let r else { return nil }
        return (r.info, r.program, Int(r.program.units) * 128 + 128)
    }

    func check(_ r: ShaderResources, _ l: PipelineLayoutObject) -> Bool {
        func type(_ s: UInt8, _ b: UInt8) -> VkDescriptorType? {
            guard Int(s) < l.count, let i = l.sets[Int(s)].find(UInt32(b)) else { return nil }
            return l.sets[Int(s)].bindings[i].type
        }
        if r.pushBytes > l.pushBytes { return false }
        var i = 0
        while i < r.bufferCount {
            let b = r.buffers[i]
            guard let t = type(b.set, b.binding), t.isBuffer else { return false }
            if b.writable != (t == .storageBuffer || t == .storageBufferDynamic) { return false }
            i += 1
        }
        i = 0
        while i < r.textureCount {
            let b = r.textures[i]
            guard let t = type(b.set, b.binding), t == .combinedImageSampler || t == .sampledImage else { return false }
            if b.hasSampler {
                guard let s = type(b.samplerSet, b.samplerBinding), s == .sampler || s == .combinedImageSampler else { return false }
            }
            i += 1
        }
        return true
    }

    mutating func install(_ p: PipelineObject, bytes: Int) -> VkOutcome<VkPipeline> {
        guard pipelines.live < pipelines.slots.count else { return .init(fail: .outOfHostMemory) }
        guard let at = upload(bytes) else { return .init(fail: .outOfDeviceMemory) }
        var p = p
        p.code = at
        let base = code.device + UInt64(at)
        p.program.address += base
        p.graphics.vertex.address += base
        p.graphics.fragment.address += base
        return .init(pipelines.insert(p)!)
    }

    public mutating func createComputePipeline(_ shader: VkShaderModule, layout: VkPipelineLayout) -> VkOutcome<VkPipeline> {
        guard let l = layouts.get(layout) else { return .init(fail: .unknown) }
        var p = PipelineObject()
        guard let c = compile(shader, .compute, nil, &p.resources, into: 0) else { return .init(fail: .invalidShader) }
        guard check(p.resources, l) else { return .init(fail: .unknown) }
        p.compute = true
        p.program = c.program
        p.localSize = c.info.localSize
        return install(p, bytes: c.bytes)
    }

    public mutating func createGraphicsPipeline(_ c: VkGraphicsPipelineCreateInfo) -> VkOutcome<VkPipeline> {
        guard let l = layouts.get(c.layout) else { return .init(fail: .unknown) }
        guard c.colorAttachmentFormat.supportsImages, let target = c.colorAttachmentFormat.adreno else { return .init(fail: .formatNotSupported) }
        guard !c.vertexBindings.overflowed, !c.vertexAttributes.overflowed else { return .init(fail: .featureNotPresent) }
        var p = PipelineObject()
        guard let fs = compile(c.fragmentShader, .fragment, nil, &p.resources, into: 0) else { return .init(fail: .invalidShader) }
        let link = ShaderLinkage(fs.info)
        guard let vs = compile(c.vertexShader, .vertex, link, &p.resources, into: fs.bytes / 8) else { return .init(fail: .invalidShader) }
        guard check(p.resources, l) else { return .init(fail: .unknown) }
        guard (fs.info.outputs[0].type == .f32) == (target.type == .f32) else { return .init(fail: .unknown) }

        var g = AdrenoPipeline()
        g.fragment = fs.program
        g.vertex = vs.program
        g.vertex.address = UInt64(fs.bytes)
        g.primitive = c.topology.adreno
        g.cullFront = c.cullMode.contains(.front); g.cullBack = c.cullMode.contains(.back)
        g.clockwise = c.frontFace == .clockwise

        var seen: UInt32 = 0
        var i = 0
        while i < c.vertexAttributes.count {
            let a = c.vertexAttributes[i]
            i += 1
            guard a.location < 8, a.binding < 8, a.offset < 4096, let f = a.format.adreno, !f.srgb else { return .init(fail: .unknown) }
            var k = 0
            while k < c.vertexBindings.count && c.vertexBindings[k].binding != a.binding { k += 1 }
            guard k < c.vertexBindings.count else { return .init(fail: .unknown) }
            let b = c.vertexBindings[k]
            let port = vs.info.inputs[Int(a.location)]
            guard port.isUsed else { continue }
            guard (port.type == .f32) == (f.type == .f32) else { return .init(fail: .unknown) }
            seen |= 1 << a.location
            p.vertexMask |= 1 << a.binding
            g.strides[Int(a.binding)] = b.stride
            g.attributes[g.attributeCount] = AdrenoAttribute(binding: a.binding, offset: a.offset, format: f,
                                                             perInstance: b.inputRate == .instance, register: UInt32(port.register),
                                                             mask: (1 << UInt32(port.components)) - 1)
            g.attributeCount += 1
        }
        i = 0
        while i < 8 {
            if vs.info.inputs[i].isUsed && seen & (1 << UInt32(i)) == 0 { return .init(fail: .unknown) }
            let s = link.slot(i)
            if s >= 0 { g.varyings[s] = UInt32(vs.info.outputs[i].register) }
            i += 1
        }
        g.varyingCount = link.count
        g.flat = link.flat
        g.vertexID = UInt32(vs.info.vertexIndex); g.instanceID = UInt32(vs.info.instanceIndex)
        g.position = UInt32(vs.info.position)
        if c.topology == .pointList { g.pointSize = UInt32(vs.info.pointSize) }
        g.perspective = UInt32(fs.info.perspective); g.linear = UInt32(fs.info.linear)
        g.coordinate = UInt32(fs.info.coordinate)
        g.color = UInt32(fs.info.outputs[0].register)
        g.quads = fs.info.usesQuads

        let b = c.blend
        g.blend.mask = b.colorWriteMask & 0xf
        if b.blendEnable {
            guard target.type == .f32 else { return .init(fail: .unknown) }
            g.blend.enabled = true
            g.blend.set(color: b.srcColorBlendFactor.adreno, b.dstColorBlendFactor.adreno, b.colorBlendOp.adreno)
            g.blend.set(alpha: b.srcAlphaBlendFactor.adreno, b.dstAlphaBlendFactor.adreno, b.alphaBlendOp.adreno)
        }
        g.blend.constant = c.blendConstants
        p.graphics = g
        p.viewport = c.viewport; p.scissor = c.scissor
        p.format = c.colorAttachmentFormat
        return install(p, bytes: fs.bytes + vs.bytes)
    }

    public mutating func destroyPipeline(_ h: VkPipeline) {
        guard let p = pipelines.remove(h) else { return }
        _ = deviceWaitIdle()
        codeHeap.free(p.code)
    }
}
