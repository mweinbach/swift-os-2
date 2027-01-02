import SwiftOSDriverCore

public struct VulkanConfiguration {
    public var memoryBudget: UInt64 = 512 << 20
    public var memories = 64, buffers = 128, images = 64, samplers = 16
    public var shaderModules = 32, pipelines = 32, layouts = 32, descriptorSets = 64
    public var commandBuffers = 8, fences = 16, queryPools = 4
    /// GPU memory for compiled shaders and queries.
    public var codeBytes = 2 << 20
    /// Host memory for SPIR-V modules.
    public var moduleBytes = 1 << 20
    /// Memory behind each command buffer, shared by commands and the
    /// per-draw state they read.
    public var commandBytes = 1 << 20
    public var compilerBytes = 4 << 20
    /// A submission that makes no progress for this long loses the device.
    public var hangMicroseconds: UInt64 = 2_000_000
    public init() {}

    public var storageBytes: Int {
        moduleBytes + compilerBytes + (512 << 10) + commandBuffers * 4096 + descriptorSets * 2048 + pipelines * 2048 + layouts * 4096
    }
}

/// A Vulkan device over one GPU context. Calls mirror the Vulkan 1.3
/// entry points; there is one queue that does graphics, compute and
/// transfers.
public struct VulkanDevice<Backend: ComputeBackend, DMA: DeviceDMA, Clock: DriverClock> {
    public var backend: Backend
    var dma: DMA
    var clock: Clock
    let config: VulkanConfiguration
    var context: UInt32 = 0
    var nextAddress: UInt64 = 0
    var tileBytes: UInt32 = 0

    public private(set) var properties: VkPhysicalDeviceProperties
    public private(set) var memoryUsed: UInt64 = 0
    public private(set) var lost = false
    public private(set) var lastFault = ComputeFault.none
    /// Why the last pipeline failed to compile.
    public internal(set) var shaderDiagnostic = ShaderDiagnostic()
    public private(set) var submissions: UInt64 = 0

    var issued: UInt64 = 0
    var completed: UInt64 = 0
    var progressAt: UInt64 = 0
    var open = false

    var code: DMABuffer
    var codeHeap: Heap
    var modules: UnsafeMutableRawBufferPointer
    var moduleHeap: Heap
    var scratch: UnsafeMutableRawBufferPointer
    var assembly: UnsafeMutableBufferPointer<UInt64>
    var programs = InlineArray<7, AdrenoProgram>(repeating: AdrenoProgram())

    var memories: Pool<VkTag.Memory, MemoryObject>
    var buffers: Pool<VkTag.Buffer, BufferObject>
    var images: Pool<VkTag.Image, ImageObject>
    var views: Pool<VkTag.ImageView, ViewObject>
    var samplers: Pool<VkTag.Sampler, AdrenoSampler>
    var shaders: Pool<VkTag.ShaderModule, ModuleObject>
    var pipelines: Pool<VkTag.Pipeline, PipelineObject>
    var setLayouts: Pool<VkTag.DescriptorSetLayout, LayoutObject>
    var layouts: Pool<VkTag.PipelineLayout, PipelineLayoutObject>
    var sets: Pool<VkTag.DescriptorSet, SetObject>
    var commands: Pool<VkTag.CommandBuffer, CommandObject>
    var fences: Pool<VkTag.Fence, FenceObject>
    var semaphores: Pool<VkTag.Semaphore, SemaphoreObject>
    var queries: Pool<VkTag.QueryPool, QueryObject>
    var swapchains: Pool<VkTag.Swapchain, SwapchainObject>

    static var borderBytes: Int { 4096 }

    /// Powers the GPU up and opens a context. `storage` must hold
    /// `configuration.storageBytes`.
    public init?(backend: Backend, dma: DMA, clock: Clock, storage: UnsafeMutableRawBufferPointer,
                 configuration c: VulkanConfiguration = VulkanConfiguration()) {
        self.backend = backend; self.dma = dma; self.clock = clock; config = c
        properties = VkPhysicalDeviceProperties(deviceID: UInt32(truncatingIfNeeded: backend.info.model), memoryBytes: c.memoryBudget)
        var a = StorageArena(storage)
        code = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
        codeHeap = Heap(&a, size: c.codeBytes, entries: c.pipelines + c.queryPools + 16)
        modules = a.bytes(c.moduleBytes)
        moduleHeap = Heap(&a, size: c.moduleBytes, entries: c.shaderModules * 2 + 2)
        scratch = a.bytes(c.compilerBytes)
        assembly = a.table(UInt64.self, 32768)
        memories = Pool(&a, c.memories); buffers = Pool(&a, c.buffers); images = Pool(&a, c.images)
        views = Pool(&a, c.images); samplers = Pool(&a, c.samplers); shaders = Pool(&a, c.shaderModules)
        pipelines = Pool(&a, c.pipelines); setLayouts = Pool(&a, c.layouts); layouts = Pool(&a, c.layouts)
        sets = Pool(&a, c.descriptorSets); commands = Pool(&a, c.commandBuffers); fences = Pool(&a, c.fences)
        semaphores = Pool(&a, c.fences); queries = Pool(&a, c.queryPools); swapchains = Pool(&a, 2)
        guard !a.exhausted, c.commandBytes >= 64 << 10, c.codeBytes >= 64 << 10 else { return nil }
        guard self.backend.powerUp() == .success else { return nil }
        guard let ctx = self.backend.createContext() else { _ = self.backend.powerDown(); return nil }
        context = ctx
        // The backend only accepts fences above any it has seen.
        issued = self.backend.completed(queue: 0)
        completed = issued
        open = true
        nextAddress = self.backend.info.aperture.base
        tileBytes = UInt32(truncatingIfNeeded: self.backend.info.localMemoryBytes)
        guard let m = allocateMapped(c.codeBytes) else { destroy(); return nil }
        code = m
        _ = codeHeap.allocate(Self.borderBytes, alignment: 4096)
        var i = 0
        while i < AdrenoInternal.count {
            var asm = IR3Assembler(code: assembly, labels: Bytes.part(scratch, 0, 4096).bindMemory(to: IR3Label.self))
            AdrenoInternal.build(AdrenoInternal.Program(rawValue: i)!, &asm)
            guard asm.finish(), let at = upload(asm.paddedBytes) else { destroy(); return nil }
            let p = AdrenoInternal.Program(rawValue: i)!
            programs[i] = AdrenoProgram(address: code.device + UInt64(at), asm, textures: p == .blit || p == .blitInteger)
            i += 1
        }
    }

    /// Waits for outstanding work and releases everything.
    public mutating func destroy() {
        guard open else { return }
        _ = deviceWaitIdle()
        backend.destroyContext(context)
        _ = backend.powerDown()
        var i = 0
        while i < memories.slots.count {
            if memories.slots[i].live && memories.slots[i].value.owned { give(memories.slots[i].value.buffer) }
            memories.slots[i].live = false; i += 1
        }
        i = 0
        while i < commands.slots.count {
            if commands.slots[i].live { give(commands.slots[i].value.memory) }
            commands.slots[i].live = false; i += 1
        }
        if code.length > 0 { give(code) }
        open = false
    }

    // MARK: Address space

    mutating func mapRange(_ b: DMABuffer) -> DMABuffer? {
        let ap = backend.info.aperture, n = b.length
        var at = nextAddress
        // Shaders add offsets to the low half of an address only.
        if at >> 32 != (at + n - 1) >> 32 { at = ((at >> 32) + 1) << 32 }
        guard at >= ap.base, n <= ap.length, at - ap.base <= ap.length - n,
              backend.map(context: context, address: at, physical: b.physical, length: n, access: .readWrite) == .success else { return nil }
        nextAddress = at + n + 4096
        var m = b
        m.device = at
        return m
    }

    mutating func allocateMapped(_ bytes: Int) -> DMABuffer? {
        guard let b = dma.allocate(bytes: Bytes.alignUp(bytes, 4096), alignment: 4096) else { return nil }
        guard let m = mapRange(b) else { dma.free(b); return nil }
        return m
    }

    mutating func release(_ b: DMABuffer, owned: Bool = true) {
        if backend.unmap(context: context, address: b.device, length: b.length) == .success && owned { give(b) }
    }

    mutating func give(_ b: DMABuffer) { dma.free(DMABuffer(cpu: b.cpu, physical: b.physical)) }

    mutating func upload(_ n: Int) -> Int? {
        guard let at = codeHeap.allocate(n, alignment: 128) else { return nil }
        _ = Bytes.move(UnsafeRawBufferPointer(start: assembly.baseAddress, count: n), into: code.cpu, at: at)
        if let s = code.slice(at, n) { dma.syncForDevice(s) }
        return at
    }

    func program(_ p: AdrenoInternal.Program) -> AdrenoProgram { programs[p.rawValue] }

    // MARK: Memory

    /// Type 0 is kept coherent by the driver around each submission. Type
    /// 1 leaves that to `flushMappedMemory` and `invalidateMappedMemory`.
    public static var memoryTypeCount: UInt32 { 2 }
    public func memoryType(_ i: UInt32) -> VkMemoryProperty {
        let base = VkMemoryProperty.deviceLocal | .hostVisible | .hostCached
        return i == 0 ? base | .hostCoherent : base
    }

    public mutating func allocateMemory(size: UInt64, type: UInt32 = 0) -> VkOutcome<VkDeviceMemory> {
        if lost { return .init(fail: .deviceLost) }
        guard size > 0, type < 2 else { return .init(fail: .unknown) }
        guard size <= config.memoryBudget - memoryUsed, size < 1 << 31 else { return .init(fail: .outOfDeviceMemory) }
        guard memories.live < memories.slots.count else { return .init(fail: .tooManyObjects) }
        guard let m = allocateMapped(Int(size)) else { return .init(fail: .outOfDeviceMemory) }
        memoryUsed += m.length
        return .init(memories.insert(MemoryObject(buffer: m, size: size, coherent: type == 0))!)
    }

    /// Makes memory owned elsewhere, such as a scanout buffer, available
    /// to the device. The caller keeps ownership.
    public mutating func importMemory(_ b: DMABuffer) -> VkOutcome<VkDeviceMemory> {
        if lost { return .init(fail: .deviceLost) }
        guard b.length > 0, (b.physical | b.length) & 0xfff == 0 else { return .init(fail: .unknown) }
        guard memories.live < memories.slots.count else { return .init(fail: .tooManyObjects) }
        guard let m = mapRange(b) else { return .init(fail: .outOfDeviceMemory) }
        return .init(memories.insert(MemoryObject(buffer: m, size: b.length, coherent: false, owned: false))!)
    }

    /// The backing store of an allocation; `device` is its GPU address.
    public func backing(_ h: VkDeviceMemory) -> DMABuffer? { memories.get(h)?.buffer }

    public mutating func freeMemory(_ h: VkDeviceMemory) {
        guard let m = memories.remove(h) else { return }
        _ = deviceWaitIdle()
        if m.owned { memoryUsed -= m.buffer.length }
        release(m.buffer, owned: m.owned)
    }

    public mutating func mapMemory(_ h: VkDeviceMemory, offset: UInt64 = 0, size: UInt64 = vkWholeSize) -> VkOutcome<UnsafeMutableRawBufferPointer> {
        guard let m = memories.pointer(h), let r = range(offset, size, m.pointee.size) else { return .init(fail: .memoryMapFailed) }
        if !m.pointee.mapped && m.pointee.coherent { dma.syncForCPU(m.pointee.buffer) }
        m.pointee.mapped = true
        return .init(Bytes.part(m.pointee.buffer.cpu, Int(r.0), Int(r.1)))
    }

    public mutating func unmapMemory(_ h: VkDeviceMemory) {
        guard let m = memories.pointer(h), m.pointee.mapped else { return }
        if m.pointee.coherent { dma.syncForDevice(m.pointee.buffer) }
        m.pointee.mapped = false
    }

    @discardableResult
    public mutating func flushMappedMemory(_ h: VkDeviceMemory, offset: UInt64 = 0, size: UInt64 = vkWholeSize) -> VkResult {
        guard let m = memories.get(h), let r = range(offset, size, m.size), let s = m.buffer.slice(Int(r.0), Int(r.1)) else { return .memoryMapFailed }
        dma.syncForDevice(s)
        return .success
    }

    @discardableResult
    public mutating func invalidateMappedMemory(_ h: VkDeviceMemory, offset: UInt64 = 0, size: UInt64 = vkWholeSize) -> VkResult {
        guard let m = memories.get(h), let r = range(offset, size, m.size), let s = m.buffer.slice(Int(r.0), Int(r.1)) else { return .memoryMapFailed }
        dma.syncForCPU(s)
        return .success
    }

    func range(_ offset: UInt64, _ size: UInt64, _ total: UInt64) -> (UInt64, UInt64)? {
        guard offset < total else { return nil }
        let n = size == vkWholeSize ? total - offset : size
        guard n > 0, n <= total - offset else { return nil }
        return (offset, n)
    }

    mutating func syncCoherent(forDevice: Bool) {
        var i = 0
        while i < memories.slots.count {
            if memories.slots[i].live {
                let m = memories.slots[i].value
                if m.coherent && m.mapped { if forDevice { dma.syncForDevice(m.buffer) } else { dma.syncForCPU(m.buffer) } }
            }
            i += 1
        }
    }

    // MARK: Buffers

    public mutating func createBuffer(size: UInt64, usage: VkBufferUsage = .all) -> VkOutcome<VkBuffer> {
        guard size > 0, size < 1 << 31 else { return .init(fail: .unknown) }
        guard let h = buffers.insert(BufferObject(size: size, usage: usage)) else { return .init(fail: .outOfHostMemory) }
        return .init(h)
    }
    public mutating func destroyBuffer(_ h: VkBuffer) { buffers.remove(h) }

    public func bufferMemoryRequirements(_ h: VkBuffer) -> VkMemoryRequirements? {
        buffers.get(h).map { VkMemoryRequirements(size: ($0.size + 63) & ~63, alignment: 64, memoryTypeBits: 3) }
    }

    @discardableResult
    public mutating func bindBufferMemory(_ h: VkBuffer, _ mem: VkDeviceMemory, offset: UInt64 = 0) -> VkResult {
        guard let b = buffers.pointer(h), let m = memories.get(mem), b.pointee.memory.isNull, offset & 63 == 0,
              range(offset, b.pointee.size, m.size) != nil else { return .unknown }
        b.pointee.memory = mem
        b.pointee.address = m.buffer.device + offset
        return .success
    }

    public func bufferDeviceAddress(_ h: VkBuffer) -> UInt64 { bound(h)?.address ?? 0 }

    func bound(_ h: VkBuffer) -> BufferObject? {
        guard let b = buffers.get(h), memories.index(b.memory) != nil else { return nil }
        return b
    }

    // MARK: Images

    public mutating func createImage(_ format: VkFormat, _ extent: VkExtent2D, usage: VkImageUsage = .all, rowPitch: UInt32? = nil) -> VkOutcome<VkImage> {
        guard format.supportsImages, let f = format.adreno else { return .init(fail: .formatNotSupported) }
        guard extent.width > 0, extent.height > 0, extent.width <= 16384, extent.height <= 16384 else { return .init(fail: .unknown) }
        let i = AdrenoImage(address: 0, width: extent.width, height: extent.height, pitch: rowPitch, format: f)
        guard i.isValid, UInt64(i.pitch) * UInt64(i.height) < 1 << 31 else { return .init(fail: .unknown) }
        guard let h = images.insert(ImageObject(image: i, format: format, usage: usage)) else { return .init(fail: .outOfHostMemory) }
        return .init(h)
    }
    public mutating func destroyImage(_ h: VkImage) { images.remove(h) }

    public func imageMemoryRequirements(_ h: VkImage) -> VkMemoryRequirements? {
        images.get(h).map { VkMemoryRequirements(size: (UInt64($0.image.byteCount) + 4095) & ~4095, alignment: 4096, memoryTypeBits: 3) }
    }
    /// Every image is stored linearly.
    public func imageSubresourceLayout(_ h: VkImage) -> VkSubresourceLayout? {
        images.get(h).map { VkSubresourceLayout(offset: 0, size: UInt64($0.image.byteCount), rowPitch: UInt64($0.image.pitch)) }
    }

    @discardableResult
    public mutating func bindImageMemory(_ h: VkImage, _ mem: VkDeviceMemory, offset: UInt64 = 0) -> VkResult {
        guard let i = images.pointer(h), let m = memories.get(mem), i.pointee.memory.isNull, offset & 63 == 0,
              range(offset, UInt64(i.pointee.image.byteCount), m.size) != nil else { return .unknown }
        i.pointee.memory = mem
        i.pointee.image.address = m.buffer.device + offset
        return .success
    }

    func bound(_ h: VkImage) -> ImageObject? {
        guard let i = images.get(h), memories.index(i.memory) != nil else { return nil }
        return i
    }

    public mutating func createImageView(_ h: VkImage) -> VkOutcome<VkImageView> {
        guard bound(h) != nil else { return .init(fail: .unknown) }
        guard let v = views.insert(ViewObject(image: h)) else { return .init(fail: .outOfHostMemory) }
        return .init(v)
    }
    public mutating func destroyImageView(_ h: VkImageView) { views.remove(h) }
    func bound(_ h: VkImageView) -> ImageObject? { views.get(h).flatMap { bound($0.image) } }

    public mutating func createSampler(_ c: VkSamplerCreateInfo) -> VkOutcome<VkSampler> {
        var s = AdrenoSampler()
        s.magnifyLinear = c.magFilter == .linear
        s.minifyLinear = c.minFilter == .linear
        s.wrapU = c.addressModeU.adreno; s.wrapV = c.addressModeV.adreno
        s.border = c.borderColor.rawValue < 2 ? 0 : c.borderColor.rawValue < 4 ? 1 : 3
        guard let h = samplers.insert(s) else { return .init(fail: .outOfHostMemory) }
        return .init(h)
    }
    public mutating func destroySampler(_ h: VkSampler) { samplers.remove(h) }

    // MARK: Submission

    mutating func poll() {
        guard !lost, completed < issued else { return }
        var fault = backend.takeFault()
        let now = clock.now()
        if fault == .none {
            let c = backend.completed(queue: 0)
            if c > completed {
                completed = min(c, issued)
                progressAt = now
                syncCoherent(forDevice: false)
            } else if now &- progressAt > ticks(config.hangMicroseconds) {
                fault = .hang(queue: 0, fence: completed + 1)
            }
        }
        if fault != .none {
            lastFault = fault
            lost = true
            _ = backend.recover()
            completed = issued
        }
    }

    func ticks(_ us: UInt64) -> UInt64 {
        let r = clock.ticksPerSecond
        return us / 1_000_000 * r + us % 1_000_000 * r / 1_000_000
    }

    mutating func wait(for fence: UInt64, nanoseconds: UInt64) -> VkResult {
        let start = clock.now()
        let limit = nanoseconds == .max ? UInt64.max : ticks(nanoseconds / 1000)
        while true {
            poll()
            if lost { return .deviceLost }
            if completed >= fence { return .success }
            if clock.now() &- start >= limit { return .timeout }
            clock.relax()
        }
    }

    @discardableResult
    public mutating func deviceWaitIdle() -> VkResult { wait(for: issued, nanoseconds: .max) }
    @discardableResult
    public mutating func queueWaitIdle() -> VkResult { deviceWaitIdle() }

    /// Submits one command buffer. The single queue runs submissions in
    /// order, so semaphores only track their signal state.
    @discardableResult
    public mutating func queueSubmit(_ cb: VkCommandBuffer, wait w: VkSemaphore = .null, signal s: VkSemaphore = .null,
                                     fence: VkFence = .null) -> VkResult {
        poll()
        if lost { return .deviceLost }
        guard let c = commands.pointer(cb), c.pointee.state == .executable, c.pointee.fence <= completed else { return .unknown }
        let f = fences.pointer(fence), ws = semaphores.pointer(w), ss = semaphores.pointer(s)
        if !fence.isNull && (f == nil || f!.pointee.signaled || f!.pointee.pending != 0) { return .unknown }
        if !w.isNull && ws?.pointee.signaled != true { return .unknown }
        if !s.isNull && ss?.pointee.signaled != false { return .unknown }
        syncCoherent(forDevice: true)
        let next = issued + 1
        let sub = ComputeSubmission(context: context, queue: 0, commands: c.pointee.memory.device, length: c.pointee.length, fence: next)
        var r = backend.submit(sub)
        while r == .busy && completed < issued {
            let k = wait(for: completed + 1, nanoseconds: .max)
            if k != .success { return k }
            r = backend.submit(sub)
        }
        guard r == .success else {
            lost = true
            lastFault = backend.takeFault()
            _ = backend.recover()
            completed = issued
            return .deviceLost
        }
        if completed == issued { progressAt = clock.now() }
        issued = next
        submissions += 1
        c.pointee.fence = next
        ws?.pointee.signaled = false
        ss?.pointee.signaled = true
        f?.pointee.pending = next
        return .success
    }

    // MARK: Synchronization

    public mutating func createFence(signaled: Bool = false) -> VkOutcome<VkFence> {
        fences.insert(FenceObject(signaled: signaled)).map { .init($0) } ?? .init(fail: .outOfHostMemory)
    }
    public mutating func destroyFence(_ h: VkFence) { fences.remove(h) }

    public mutating func fenceStatus(_ h: VkFence) -> VkResult {
        poll()
        if lost { return .deviceLost }
        guard let f = fences.pointer(h) else { return .unknown }
        if f.pointee.pending != 0 && f.pointee.pending <= completed { f.pointee.pending = 0; f.pointee.signaled = true }
        return f.pointee.signaled ? .success : .notReady
    }

    @discardableResult
    public mutating func waitForFence(_ h: VkFence, timeout nanoseconds: UInt64 = .max) -> VkResult {
        let r = fenceStatus(h)
        guard r == .notReady, let f = fences.pointer(h) else { return r }
        // Nothing can signal a fence no submission carries.
        guard f.pointee.pending != 0 else { return .timeout }
        let k = wait(for: f.pointee.pending, nanoseconds: nanoseconds)
        return k == .success ? fenceStatus(h) : k
    }

    @discardableResult
    public mutating func resetFence(_ h: VkFence) -> VkResult {
        _ = fenceStatus(h)
        guard let f = fences.pointer(h), f.pointee.pending == 0 else { return .unknown }
        f.pointee.signaled = false
        return .success
    }

    public mutating func createSemaphore() -> VkOutcome<VkSemaphore> {
        semaphores.insert(SemaphoreObject()).map { .init($0) } ?? .init(fail: .outOfHostMemory)
    }
    public mutating func destroySemaphore(_ h: VkSemaphore) { semaphores.remove(h) }

    // MARK: Queries

    /// A pool of timestamp queries.
    public mutating func createQueryPool(count: Int) -> VkOutcome<VkQueryPool> {
        guard count > 0, count <= 4096 else { return .init(fail: .unknown) }
        guard queries.live < queries.slots.count, let at = codeHeap.allocate(count * 8, alignment: 128) else { return .init(fail: .outOfDeviceMemory) }
        clearQueries(at, count)
        return .init(queries.insert(QueryObject(offset: at, count: count))!)
    }
    public mutating func destroyQueryPool(_ h: VkQueryPool) {
        guard let q = queries.remove(h) else { return }
        _ = deviceWaitIdle()
        codeHeap.free(q.offset)
    }
    mutating func clearQueries(_ at: Int, _ n: Int) {
        guard let s = code.slice(at, n * 8) else { return }
        Bytes.zero(s.cpu)
        dma.syncForDevice(s)
    }
    public mutating func resetQueryPool(_ h: VkQueryPool) {
        if let q = queries.get(h) { clearQueries(q.offset, q.count) }
    }
    /// Ticks of a 19.2 MHz counter, or nil before the query lands.
    public mutating func queryResult(_ h: VkQueryPool, _ i: Int) -> UInt64? {
        guard let q = queries.get(h), i >= 0, i < q.count, let s = code.slice(q.offset + i * 8, 8) else { return nil }
        dma.syncForCPU(s)
        let v = Bytes.r64(Bytes.frozen(s.cpu), 0)
        return v == 0 ? nil : v
    }
}
