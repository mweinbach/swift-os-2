import SwiftOSDriverCore
import SwiftOSVulkan

typealias Device = VulkanDevice<FakeGPU, MockDMA, MockClock>

/// A GPU that checks each command stream and carries out the internal
/// transfer programs and timestamps.
final class FakeGPU: ComputeBackend {
    var info = ComputeEngineInfo(kind: .gpu, vendor: .qualcomm, model: 0x4407_0001, addressBits: 48,
                                 aperture: MMIORange(base: 1 << 32, length: 1 << 40), maximumQueues: 2, maximumContexts: 2,
                                 localMemoryBytes: 21 << 20,
                                 capabilities: AcceleratorCapabilities(supportsInt8: true, supportsFloat16: true, supportsBFloat16: false,
                                                                       maximumBufferBytes: 1 << 30, queueCount: 2))
    let dma = MockDMA()
    var powered = false, contexts = 0, recoveries = 0
    var maps: [UInt64: (physical: UInt64, length: UInt64)] = [:]
    var issued: UInt64 = 0, done: UInt64 = 0
    var hold = false, submitStatus = DriverStatus.success
    var fault = ComputeFault.none
    var draws: [[UInt32]] = [], dispatches: [[UInt32]] = []
    var registers: [UInt32: UInt32] = [:]
    var uniforms: UInt64 = 0
    var clock: UInt64 = 1000
    var execute = true

    func powerUp() -> DriverStatus { powered = true; return .success }
    func powerDown() -> DriverStatus { powered = false; return .success }
    func createContext() -> UInt32? { contexts += 1; return 7 }
    func destroyContext(_ c: UInt32) { contexts -= 1; maps = [:] }
    func map(context: UInt32, address: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        check(maps[address] == nil && address >= info.aperture.base)
        maps[address] = (physical, length); return .success
    }
    func unmap(context: UInt32, address: UInt64, length: UInt64) -> DriverStatus {
        check(maps.removeValue(forKey: address)?.length == length); return .success
    }
    func completed(queue: UInt16) -> UInt64 { if !hold { done = issued }; return done }
    func takeFault() -> ComputeFault { defer { fault = .none }; return fault }
    func recover() -> DriverStatus { recoveries += 1; done = issued; return .success }

    func at(_ a: UInt64, _ n: Int) -> UnsafeMutableRawBufferPointer {
        for (base, m) in maps where a >= base && a + UInt64(n) <= base + m.length {
            return dma.at(m.physical + (a - base), n)
        }
        fatalError("GPU access outside mapped memory at \(String(a, radix: 16))")
    }
    func r32(_ a: UInt64) -> UInt32 { Bytes.r32(Bytes.frozen(at(a, 4)), 0) }
    func r64(_ a: UInt64) -> UInt64 { Bytes.r64(Bytes.frozen(at(a, 8)), 0) }

    func submit(_ s: ComputeSubmission) -> DriverStatus {
        guard submitStatus == .success else { return submitStatus }
        check(s.fence > issued && s.context == 7)
        issued = s.fence
        let words = Array(at(s.commands, Int(s.length)).bindMemory(to: UInt32.self))
        check(words.withUnsafeBufferPointer { PM4.validate($0) }, "well-formed stream")
        var i = 0, vectors: UInt32 = 0
        while i < words.count {
            let p = PM4.decode(words[i])!
            let body = Array(words[(i + 1)..<(i + 1 + p.count)])
            i += 1 + p.count
            func wide(_ k: Int) -> UInt64 { UInt64(body[k]) | UInt64(body[k + 1]) << 32 }
            if p.isRegister {
                for (k, v) in body.enumerated() { registers[p.target + UInt32(k)] = v }
                continue
            }
            switch p.target {
            case 0x34: uniforms = wide(3) & ((1 << 49) - 1); vectors = UInt32(wide(3) >> 49)
            case 0x32: _ = at(wide(3) & ((1 << 49) - 1), Int(wide(3) >> 49) * 16)
            case 0x38: draws.append(body)
            case 0x33:
                dispatches.append(body)
                let code = UInt64(registers[0xa9b4]!) | UInt64(registers[0xa9b5]!) << 32
                let program = at(code, Int(registers[0xa9bc]!) * 128)
                _ = at(uniforms, Int(vectors) * 16)
                if execute && vectors == 4 { transfer(program) }
            case UInt32(PM4.registerToMemory):
                clock += 192
                Bytes.w64(clock, at(wide(1), 8), 0)
            case UInt32(PM4.memoryWrite): Bytes.w32(body[2], at(wide(0), 4), 0)
            default: break
            }
        }
        return .success
    }

    func transfer(_ program: UnsafeMutableRawBufferPointer) {
        let u = uniforms
        let src = r64(u), dst = r64(u + 8)
        let so = UInt64(r32(u + 16)), dof = UInt64(r32(u + 20)), sp = UInt64(r32(u + 24)), dp = UInt64(r32(u + 28))
        let len = Int(r32(u + 32)), rows = Int(r32(u + 36))
        check(r32(u + 40) > 0 && r32(u + 44) > 0)
        // Only the fill program loads the fourth vector.
        let code = program.bindMemory(to: UInt64.self)
        let fill = code.contains { $0 & 0xffff_0000_0087_8000 == 0xc026_0000_0087_8000 && ($0 >> 24) & 0xff == 3 }
        for y in 0..<rows {
            let to = at(dst + dof + UInt64(y) * dp, len)
            if fill {
                for k in stride(from: 0, to: len, by: 4) { Bytes.w32(r32(u + 48 + UInt64(k % 16)), to, k) }
            } else {
                to.copyMemory(from: Bytes.frozen(at(src + so + UInt64(y) * sp, len)))
            }
        }
    }
}

func open(_ g: FakeGPU = FakeGPU(), _ c: VulkanConfiguration = VulkanConfiguration()) -> Device {
    Device(backend: g, dma: g.dma, clock: MockClock(), storage: bytes(c.storageBytes), configuration: c)!
}

func spirv(_ s: BuiltinShaders.Shader) -> [UInt32] {
    BuiltinShaders.with(s) { b in stride(from: 0, to: b.count, by: 4).map { Bytes.r32(b, $0) } }
}

let code: UnsafeMutableBufferPointer<UInt64> = storage(32768)
let scratch = bytes(4 << 20)

func compile(_ w: [UInt32], _ stage: ShaderStage, _ link: ShaderLinkage? = nil, _ res: inout ShaderResources)
    -> (r: (info: ShaderInfo, program: AdrenoProgram)?, d: ShaderDiagnostic) {
    var d = ShaderDiagnostic()
    let r = w.withUnsafeBytes { SPIRVCompiler.compile($0, stage: stage, linkage: link, resources: &res, code: code, scratch: scratch, diagnostic: &d) }
    return (r, d)
}
func compile(_ w: [UInt32], _ stage: ShaderStage) -> (r: (info: ShaderInfo, program: AdrenoProgram)?, d: ShaderDiagnostic) {
    var res = ShaderResources()
    return compile(w, stage, nil, &res)
}

// MARK: - Low level

func assembler() {
    func make(_ n: Int = 256) -> IR3Assembler { IR3Assembler(code: storage(n), labels: storage(16)) }
    var a = make()
    a.immediate(0, 5)
    a.binary(.addU, 9, .r(0), .i(3))
    check(a.finish() && a.footprint == 3 && a.units == 1 && a.paddedBytes == 128)
    check(a.words[a.count - 1] >> 55 & 0x3f == 6, "ends with end")

    a = make()
    let l = a.label()
    a.jump(l); a.nop(); a.bind(l)
    check(a.finish() && a.words[0] & 0xffff_ffff == 2, "forward jump is patched")

    a = make()
    a.jump(a.label())
    check(!a.finish(), "unbound label")
    a = make(8)
    for _ in 0..<20 { a.immediate(0, 1) }
    check(!a.finish(), "overflow")
    a = make()
    a.uniform(0, index: 0, component: 3, count: 2)
    check(!a.ok)
    a = make()
    a.uniform(0, indexRegister: 4, count: 1)
    check(a.words.contains { $0 >> 48 == 0xc026 && $0 & (1 << 23) == 0 }, "indirect uniform load")
    check(IR3Source.f(Float(1).bitPattern) != nil && IR3Source.f(Float(3).bitPattern) == nil)
}

func streams() {
    var s = AdrenoStream(storage(4096))
    s.begin(tileBytes: 21 << 20, border: 1 << 32)
    var p = AdrenoProgram(); p.address = 1 << 32; p.units = 1
    let b = AdrenoBindings(uniforms: 1 << 32, vectors: 2)
    s.dispatch(p, b, local: (8, 8, 1), groups: (4, 2, 1))
    let img = AdrenoImage(address: 1 << 32, width: 100, height: 50, format: .bgra8)
    check(img.pitch == 448 && img.isValid)
    s.beginPass(img)
    var g = AdrenoPipeline(); g.vertex = p; g.fragment = p
    s.bind(g); s.bind(b, for: g)
    s.viewport(x: 0, y: 0, width: 100, height: 50)
    s.scissor(AdrenoRect(0, 0, 100, 50))
    s.draw(.triangles, count: 3)
    s.draw(.triangles, indices: 1 << 32, wide: true, limit: 6, count: 6)
    s.endPass()
    check(s.finish() == s.byteCount && PM4.validate(s.words))

    var t = AdrenoStream(storage(16))
    t.begin(tileBytes: 21 << 20, border: 0)
    check(t.finish() == nil, "overflow is reported")
    t = AdrenoStream(storage(4096))
    t.dispatch(p, b, local: (64, 64, 1), groups: (1, 1, 1))
    check(!t.ok, "oversized workgroup")
    t = AdrenoStream(storage(4096))
    t.begin(tileBytes: 0, border: 0)
    check(!t.ok)

    let d = bytes(64)
    AdrenoDescriptor.texture(img, into: d, at: 0)
    check(Bytes.r32(Bytes.frozen(d), 8) == 100 | 50 << 15 && Bytes.r32(Bytes.frozen(d), 24) == 448 * 8)
}

// MARK: - Compiler

func compiler() {
    var res = ShaderResources()
    let c = compile(spirv(.checkCompute), .compute, nil, &res)
    check(c.r != nil && c.d.error == .none)
    check(c.r!.info.localSize == (8, 4, 1) && c.r!.program.textures && c.r!.program.branchStack > 0)
    check(res.bufferCount == 2 && res.textureCount == 1 && res.pushBytes == 24)
    check((0..<2).filter { res.buffers[$0].writable }.map { res.buffers[$0].binding } == [0])
    check(res.textures[0].binding == 2 && res.textures[0].hasSampler)

    for (v, f) in [(BuiltinShaders.Shader.meshVertex, BuiltinShaders.Shader.meshFragment), (.quadVertex, .quadFragment), (.meshVertex, .skyFragment)] {
        var r = ShaderResources()
        let fs = compile(spirv(f), .fragment, nil, &r).r!
        let link = ShaderLinkage(fs.info)
        let vs = compile(spirv(v), .vertex, link, &r).r!
        check(vs.info.position != 0xfc && fs.info.outputs[0].components == 4)
        for i in 0..<8 where link.slot(i) >= 0 { check(vs.info.outputs[i].isUsed) }
        if f == .quadFragment {
            check(link.count == 4 && link.flat == 0b1100 && fs.info.usesQuads)
            check(vs.info.vertexIndex != 0xfc && vs.info.instanceIndex != 0xfc)
        }
        if f == .skyFragment { check(fs.info.coordinate != 0xfc && r.pushBytes >= 28) }
        if f == .meshFragment { check(vs.info.inputs[0].components == 2 && vs.info.inputs[1].components == 4) }
    }

    check(compile([1, 2, 3, 4, 5], .compute).d.error == .malformed)
    check(compile(spirv(.meshVertex), .compute).d.error == .noEntryPoint)
    var huge = spirv(.meshFragment); huge[3] = 1 << 20
    check(compile(huge, .fragment).r == nil)
    var zero = spirv(.meshFragment); zero[5] &= 0xffff
    check(compile(zero, .fragment).r == nil, "zero-length instruction")
    var res2 = ShaderResources(), d = ShaderDiagnostic()
    let small = spirv(.checkCompute).withUnsafeBytes {
        SPIRVCompiler.compile($0, stage: .compute, resources: &res2, code: storage(64), scratch: scratch, diagnostic: &d)
    }
    check(small == nil && d.error == .tooLarge)
}

/// Where a loop's exit sits in the module must not change the program.
func blockOrder() {
    let w = spirv(.checkCompute)
    var head: [UInt32] = [], tail: [UInt32] = [], blocks: [[UInt32]] = []
    var i = 5
    head = Array(w[..<5])
    while i < w.count {
        let n = Int(w[i] >> 16), op = w[i] & 0xffff, ins = Array(w[i..<i + n])
        if op == 248 { blocks.append(ins) }
        else if op == 56 || !tail.isEmpty { tail += ins }
        else if blocks.isEmpty { head += ins }
        else { blocks[blocks.count - 1] += ins }
        i += n
    }
    func merge(_ b: [UInt32]) -> UInt32? {
        var j = 0
        while j < b.count { if b[j] & 0xffff == 246 { return b[j + 1] }; j += Int(b[j] >> 16) }
        return nil
    }
    let exit = blocks.compactMap(merge).last!
    let at = blocks.firstIndex { $0[1] == exit }!
    check(at < blocks.count - 1, "the sample places a loop exit before its body")
    let a = compile(w, .compute).r!
    let first = Array(code[0..<a.info.instructions])
    blocks.append(blocks.remove(at: at))
    let b = compile(head + blocks.flatMap { $0 } + tail, .compute).r!
    check(Array(code[0..<b.info.instructions]) == first, "block order does not matter")
}

/// Modules cut short between instructions are refused or compiled.
func truncation() {
    for (s, stage) in [(BuiltinShaders.Shader.quadVertex, ShaderStage.vertex), (.quadFragment, .fragment), (.skyFragment, .fragment)] {
        let w = spirv(s)
        var i = 5
        while i < w.count {
            _ = compile(Array(w[..<i]), stage)
            i += Int(w[i] >> 16)
        }
        check(compile(Array(w[..<(w.count - 1)]) + [0x0009_0000], stage).d.error == .malformed)
    }
}

// MARK: - Device

func lifecycle() {
    let g = FakeGPU()
    check(Device(backend: g, dma: g.dma, clock: MockClock(), storage: bytes(4096)) == nil && !g.powered)
    g.issued = 40; g.done = 40
    var d = open(g)
    check(g.powered && g.contexts == 1 && d.properties.deviceID == 0x4407_0001)
    let cb = d.allocateCommandBuffer().value!
    check(d.run(cb) { _ in } == .success && g.issued == 41, "fences continue from the backend's")

    let b = d.createBuffer(size: 100).value!
    check(d.bufferMemoryRequirements(b)?.size == 128)
    let m = d.allocateMemory(size: 128).value!
    check(d.memoryUsed == 4096)
    check(d.bindBufferMemory(b, m, offset: 64) == .unknown)
    check(d.bindBufferMemory(b, m) == .success && d.bindBufferMemory(b, m) == .unknown)
    check(d.bufferDeviceAddress(b) >= 1 << 32)
    check(d.mapMemory(m, offset: 64).value?.count == 64 && d.mapMemory(m, offset: 128).result == .memoryMapFailed)
    d.freeMemory(m)
    check(d.bufferDeviceAddress(b) == 0 && d.memoryUsed == 0)
    d.destroyBuffer(b)
    let again = d.createBuffer(size: 8).value!
    check(again != b && d.bufferMemoryRequirements(b) == nil, "stale handles are refused")
    check(d.allocateMemory(size: 1 << 30).result == .outOfDeviceMemory)

    check(d.createImage(.r32g32b32Sfloat, VkExtent2D(4, 4)).result == .formatNotSupported)
    check(d.createImage(.r8Unorm, VkExtent2D(0, 4)).result == .unknown)
    let img = d.makeImage(.r8g8b8a8Unorm, VkExtent2D(20, 10))!
    check(img.rowPitch == 128)
    check(d.memoryType(0).contains(.hostCoherent) && !d.memoryType(1).contains(.hostCoherent))
    d.destroy()
    check(!g.powered && g.contexts == 0 && g.dma.live.isEmpty)
}

func synchronization() {
    let g = FakeGPU()
    var d = open(g)
    let cb = d.allocateCommandBuffer().value!
    let f = d.createFence().value!, s = d.createSemaphore().value!
    check(d.queueSubmit(cb) == .unknown, "unrecorded")
    check(d.waitForFence(f, timeout: 1000) == .timeout)
    d.beginCommandBuffer(cb); d.endCommandBuffer(cb)
    check(d.queueSubmit(cb, wait: s) == .unknown)
    g.hold = true
    check(d.queueSubmit(cb, signal: s, fence: f) == .success)
    check(d.fenceStatus(f) == .notReady && d.waitForFence(f, timeout: 1_000_000) == .timeout)
    check(d.resetCommandBuffer(cb) == .unknown && d.queueSubmit(cb) == .unknown && d.resetFence(f) == .unknown)
    g.hold = false
    check(d.waitForFence(f) == .success && d.resetFence(f) == .success && d.fenceStatus(f) == .notReady)
    check(d.queueSubmit(cb, wait: s) == .success && d.queueWaitIdle() == .success)
    check(d.queueSubmit(cb, wait: s) == .unknown, "semaphores are consumed")

    let q = d.createQueryPool(count: 2).value!
    check(d.queryResult(q, 0) == nil)
    check(d.run(cb) { $0.cmdWriteTimestamp(cb, q, 0); $0.cmdWriteTimestamp(cb, q, 1) } == .success)
    check(d.queryResult(q, 1)! - d.queryResult(q, 0)! == 192)
    check(d.run(cb) { $0.cmdResetQueryPool(cb, q) } == .success && d.queryResult(q, 0) == nil)

    g.hold = true
    d.queueSubmit(cb)
    check(d.queueWaitIdle() == .deviceLost && d.lost && g.recoveries == 1)
    if case .hang = d.lastFault { check(true) } else { check(false) }
    check(d.allocateMemory(size: 4).result == .deviceLost)
    d.destroy()

    let h = FakeGPU()
    var e = open(h)
    let c2 = e.allocateCommandBuffer().value!
    h.hold = true; h.fault = .pageFault(context: 7, address: 0x1000)
    check(e.run(c2) { _ in } == .deviceLost && e.lastFault == .pageFault(context: 7, address: 0x1000))
    e.destroy()
}

func transfers() {
    var d = open()
    let cb = d.allocateCommandBuffer().value!
    let a = d.makeBuffer(size: 4096)!, b = d.makeBuffer(size: 4096)!
    for i in 0..<4096 { a.bytes[i] = UInt8(truncatingIfNeeded: i * 7) }
    let img = d.makeImage(.r8g8b8a8Unorm, VkExtent2D(10, 10))!
    check(d.run(cb) {
        $0.cmdFillBuffer(cb, b.buffer, data: 0x0403_0201)
        $0.cmdCopyBuffer(cb, from: a.buffer, 5, to: b.buffer, 9, size: 100)
        $0.cmdCopyBufferToImage(cb, a.buffer, img.image, VkBufferImageCopy(VkExtent2D(4, 3), at: VkOffset2D(2, 1), rowLength: 8))
        $0.cmdCopyImageToBuffer(cb, img.image, b.buffer, VkBufferImageCopy(VkExtent2D(4, 3), at: VkOffset2D(2, 1), bufferOffset: 1024))
    } == .success)
    check(b.bytes[8] == 1 && b.bytes[9] == 35 && b.bytes[108] == a.bytes[104] && b.bytes[109] == 2)
    check(b.bytes[1024 + 16] == a.bytes[32] && b.bytes[1024 + 47] == a.bytes[79])

    check(d.run(cb) { $0.cmdCopyBuffer(cb, from: a.buffer, 0, to: a.buffer, 4, size: 8) } == .unknown, "overlap")
    check(d.run(cb) { $0.cmdCopyBuffer(cb, from: a.buffer, 4000, to: b.buffer, size: 200) } == .unknown)
    check(d.run(cb) { $0.cmdFillBuffer(cb, a.buffer, offset: 2, data: 0) } == .unknown)
    check(d.run(cb) { $0.cmdCopyImage(cb, from: img.image, to: img.image, VkOffset2D(1, 1), extent: VkExtent2D(4, 4)) } == .unknown)
    check(d.run(cb) { $0.cmdCopyImageToBuffer(cb, img.image, b.buffer, VkBufferImageCopy(VkExtent2D(11, 1))) } == .unknown)
    check(d.run(cb) { $0.cmdClearColorImage(cb, img.image, VkClearColorValue(1, 0, 0)) } == .success)
    check(d.backend.draws.count == 1 && d.backend.registers[0x8270] == 0 && d.backend.registers[0x8271] == 9 | 9 << 16)
    check(d.run(cb) { dev in for _ in 0..<20000 { dev.cmdFillBuffer(cb, a.buffer, data: 1) } } == .outOfDeviceMemory)
    d.destroy()
}

func rendering() {
    var d = open()
    let cb = d.allocateCommandBuffer().value!
    let t = d.makeImage(.b8g8r8a8Unorm, VkExtent2D(256, 128))!
    let layout = d.createPipelineLayout(pushConstantBytes: 16).value!
    let vs = d.createShaderModule(.meshVertex).value!, fs = d.createShaderModule(.meshFragment).value!
    var c = VkGraphicsPipelineCreateInfo(vertex: vs, fragment: fs, layout: layout, format: .b8g8r8a8Unorm)
    check(d.createGraphicsPipeline(c).result == .unknown, "missing attributes")
    c.vertexBindings.append(.init(0, stride: 24))
    c.vertexAttributes.append(.init(0, .r32g32Sfloat))
    c.vertexAttributes.append(.init(1, .r32g32b32a32Sfloat, offset: 8))
    c.blend = .alpha; c.cullMode = .back
    let p = d.createGraphicsPipeline(c).value!
    c.layout = d.createPipelineLayout().value!
    check(d.createGraphicsPipeline(c).result == .unknown, "push constants exceed the layout")
    check(d.createComputePipeline(vs, layout: layout).result == .invalidShader && d.shaderDiagnostic.error == .noEntryPoint)

    let v = d.makeBuffer(size: 24 * 6)!
    let pass = VkRenderingInfo(t.view, area: VkRect2D(t.extent))
    check(d.run(cb) {
        $0.cmdBeginRendering(cb, pass)
        $0.cmdBindPipeline(cb, .graphics, p)
        $0.cmdBindVertexBuffer(cb, v.buffer)
        $0.cmdSetScissor(cb, VkRect2D(-10, 8, 100, 1000))
        $0.cmdDraw(cb, vertexCount: 6, instanceCount: 2, firstVertex: 1, firstInstance: 3)
        $0.cmdEndRendering(cb)
    } == .success)
    let g = d.backend
    check(g.draws == [[4 | 2 << 6, 2, 6]] && g.registers[0xa00e] == 1 && g.registers[0xa00f] == 3)
    check(g.registers[0x8240] == 8 << 16 && g.registers[0x8241] == 89 | 127 << 16, "scissor is clipped")
    check(g.registers[0x8209]! & 7 == 2 && g.registers[0xa013] == 24 && g.registers[0x8822]! >> 13 == 1)

    check(d.run(cb) { $0.cmdDraw(cb, vertexCount: 3) } == .unknown, "draw outside a pass")
    check(d.run(cb) { $0.cmdBeginRendering(cb, pass) } == .unknown, "pass left open")
    check(d.run(cb) { $0.cmdBindPipeline(cb, .compute, p) } == .unknown)
    check(d.run(cb) {
        $0.cmdBeginRendering(cb, pass); $0.cmdBindPipeline(cb, .graphics, p); $0.cmdBindVertexBuffer(cb, v.buffer)
        $0.cmdBindIndexBuffer(cb, v.buffer); $0.cmdDrawIndexed(cb, indexCount: 100); $0.cmdEndRendering(cb)
    } == .unknown, "indices past the end")

    let before = d.memoryUsed
    for _ in 0..<100 { d.destroyPipeline(d.createGraphicsPipeline({ var k = c; k.layout = layout; return k }()).value!) }
    var canvas = Canvas2D.make(&d, cb, format: .b8g8r8a8Unorm, capacity: 8) { _ in 1 }!
    g.draws = []
    canvas.text("ab cd", 0, 0, scale: 2, Canvas2D.rgb(0x112233))
    check(canvas.count == 4 && Canvas2D.rgb(0x112233) == 0xff33_2211)
    check(d.run(cb) {
        $0.cmdBeginRendering(cb, pass)
        canvas.flush($0, cb, t.extent)
        for _ in 0..<10 { canvas.fill(0, 0, 4, 4, 0) }
        canvas.flush($0, cb, t.extent)
        canvas.flush($0, cb, t.extent)
        $0.cmdEndRendering(cb)
    } == .success)
    check(g.draws.count == 2 && g.draws[1][1] == 4 && g.registers[0xa00f] == 4)
    canvas.destroy(&d)
    check(d.memoryUsed == before)
    d.destroy()
    check(g.dma.live.isEmpty)
}

final class FakeDisplay: VkPresenter {
    let gpu: FakeGPU
    var extent = VkExtent2D(320, 200), format = VkFormat.b8g8r8a8Unorm
    var shown: [UInt64] = [], restored = 0, live = 0
    init(_ g: FakeGPU) { gpu = g }
    func allocate(bytes: Int) -> DMABuffer? { live += 1; return gpu.dma.allocate(bytes: bytes, alignment: 4096) }
    func free(_ b: DMABuffer) { live -= 1; gpu.dma.free(b) }
    func present(_ b: DMABuffer, extent: VkExtent2D, rowPitch: UInt32) -> Bool { shown.append(b.physical); return rowPitch == 1280 }
    func restore() -> Bool { restored += 1; return true }
}

func presentation() {
    var d = open()
    var screen = FakeDisplay(d.backend)
    let cb = d.allocateCommandBuffer().value!
    let sc = d.createSwapchain(&screen, images: 3).value!
    check(d.swapchainImageCount(sc) == 3)
    let ready = d.createSemaphore().value!, done = d.createSemaphore().value!
    for k in 0..<4 {
        let i = d.acquireNextImage(sc, semaphore: ready).value!
        check(i == k % 3 && d.acquireNextImage(sc).result == .unknown)
        d.beginCommandBuffer(cb)
        d.cmdBeginRendering(cb, VkRenderingInfo(d.swapchainView(sc, i), area: VkRect2D(screen.extent), load: .clear))
        d.cmdEndRendering(cb)
        d.endCommandBuffer(cb)
        check(d.queueSubmit(cb, wait: ready, signal: done) == .success)
        check(d.queuePresent(sc, i, &screen, wait: done) == .success)
    }
    check(screen.shown[0] == screen.shown[3] && Set(screen.shown).count == 3)
    d.destroySwapchain(sc, &screen)
    check(screen.restored == 1 && screen.live == 0)
    d.destroy()
}

/// The fake GPU runs transfers only, so the first stage must pass and the
/// others must fail cleanly.
func selfTest() {
    let d = UnsafeMutablePointer<Device>.allocate(capacity: 1)
    d.initialize(to: open())
    var results: [String: VulkanCheck] = [:]
    check(!VulkanSelfTest.run(d) { results[string($0.stage)] = $0 })
    check(results["transfer"]!.passed, rendered { results["transfer"]!.describe(&$0) })
    for s in ["image", "mesh", "canvas", "compute"] {
        check(results[s]!.result == .success && results[s]!.failures > 0, rendered { results[s]!.describe(&$0) })
    }
    check(d.pointee.memoryUsed == 0)
    check(VulkanSelfTest.run(d, mask: 1) { _ in })
    d.pointee.backend.hold = true
    var last = ""
    check(!VulkanSelfTest.run(d) { c in last = rendered { c.describe(&$0) } })
    check(last.contains("result=device-lost") && last.contains("fault=hang"), last)
    d.pointee.destroy()
    check(d.pointee.backend.dma.live.isEmpty)
}

func demo() {
    var d = open()
    let cb = d.allocateCommandBuffer().value!
    let t = d.makeImage(.b8g8r8a8Unorm, VkExtent2D(1920, 1200))!
    let log = keep((0..<200).map { "SWIFTOS:LINE n=\($0) some text\n" }.joined())
    var s = DemoScene.make(&d, cb, format: .b8g8r8a8Unorm, extent: t.extent, text: log) { _ in 1 }!
    for time: Float in [0, 3, 100, 1000.5] {
        d.backend.draws = []
        check(d.run(cb) { s.record($0, cb, t.view, time: time) } == .success)
        check(d.backend.draws.count == 3 && d.backend.draws[2][1] > 300)
    }
    s.destroy(&d)
    let out = bytes(1 << 20)
    let px = d.backing(t.memory)!.cpu
    Bytes.w32(0xff11_2233, px, 0)
    let n = VulkanSnapshot.ppm(Bytes.frozen(px), t.extent, rowPitch: Int(t.rowPitch), bgra: true, into: out)
    let head = "P6\n640 400\n255\n"
    check(n == head.utf8.count + 640 * 400 * 3 && string(Bytes.frozen(out, head.utf8.count)) == head)
    check(Array(out[head.utf8.count..<head.utf8.count + 3]) == [0x11, 0x22, 0x33])
    d.destroy()
}

@main
struct VulkanTests {
    static func main() {
        assembler(); streams(); compiler(); blockOrder(); truncation()
        lifecycle(); synchronization(); transfers(); rendering(); presentation(); demo(); selfTest()
        print("vulkan tests: \(checksRun) checks passed")
    }
}
