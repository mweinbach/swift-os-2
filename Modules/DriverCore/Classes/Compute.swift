// Shared execution model for GPUs, NPUs, and DSPs: contexts with their own
// address space, buffers, and ordered queues that complete through fences.

public enum ComputeEngineKind: UInt8 { case gpu, npu, dsp }

public struct ComputeEngineInfo: Equatable {
    public var kind: ComputeEngineKind
    public var vendor: HardwareVendor
    public var model: UInt64
    public var addressBits: UInt8
    public var aperture: MMIORange
    public var maximumQueues: UInt16
    public var maximumContexts: UInt16
    public var localMemoryBytes: UInt64
    public var capabilities: AcceleratorCapabilities

    public init(kind: ComputeEngineKind, vendor: HardwareVendor, model: UInt64, addressBits: UInt8, aperture: MMIORange,
                maximumQueues: UInt16, maximumContexts: UInt16, localMemoryBytes: UInt64 = 0,
                capabilities: AcceleratorCapabilities) {
        self.kind = kind; self.vendor = vendor; self.model = model; self.addressBits = addressBits
        self.aperture = aperture; self.maximumQueues = maximumQueues; self.maximumContexts = maximumContexts
        self.localMemoryBytes = localMemoryBytes; self.capabilities = capabilities
    }
}

public struct ComputeSubmission {
    public var context: UInt32
    public var queue: UInt16
    /// Device address of the command stream inside the context.
    public var commands: UInt64
    public var length: UInt32
    public var fence: UInt64

    public init(context: UInt32, queue: UInt16, commands: UInt64, length: UInt32, fence: UInt64) {
        self.context = context; self.queue = queue; self.commands = commands; self.length = length; self.fence = fence
    }
}

public enum ComputeFault: Equatable {
    case none
    case hang(queue: UInt16, fence: UInt64)
    case pageFault(context: UInt32, address: UInt64)
    case hardware(code: UInt32)
}

/// What a vendor backend implements.
public protocol ComputeBackend {
    var info: ComputeEngineInfo { get }
    mutating func powerUp() -> DriverStatus
    mutating func powerDown() -> DriverStatus
    mutating func createContext() -> UInt32?
    mutating func destroyContext(_ context: UInt32)
    mutating func map(context: UInt32, address: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus
    mutating func unmap(context: UInt32, address: UInt64, length: UInt64) -> DriverStatus
    mutating func submit(_ s: ComputeSubmission) -> DriverStatus
    /// Highest fence the queue has finished.
    mutating func completed(queue: UInt16) -> UInt64
    mutating func takeFault() -> ComputeFault
    mutating func recover() -> DriverStatus
}

public struct ComputeContext {
    public var id: UInt32
    public var backendID: UInt32
    public var owner: UInt32
    public var budget: UInt64
    public var used: UInt64 = 0
    public var next: UInt64
    public var lost = false
}

public struct ComputeBuffer: Equatable {
    public var id: UInt32
    public var context: UInt32
    public var address: UInt64
    public var physical: UInt64
    public var length: UInt64
    public var access: IOMMUAccess
    /// Last fence that may touch the buffer, per the queue that issued it.
    public var busyQueue: UInt16 = 0
    public var busyFence: UInt64 = 0
}

public struct ComputeQueue {
    public var context: UInt32
    public var active = false
    public var timeline = FenceTimeline()
    public var lastProgress: UInt64 = 0
}

/// Policy layer over a backend. It enforces ownership and budgets, keeps
/// submissions inside mapped memory, and turns hangs into lost contexts.
public struct ComputeDevice<Backend: ComputeBackend> {
    public var backend: Backend
    public private(set) var contexts: FixedList<ComputeContext>
    public private(set) var buffers: FixedList<ComputeBuffer>
    let queues: UnsafeMutableBufferPointer<ComputeQueue>
    public private(set) var powered = false
    public private(set) var recoveries = 0
    /// Set when recovery failed. The engine takes no new work after that.
    public private(set) var failed = false
    public private(set) var lastFault = ComputeFault.none
    public var hangTimeout: UInt64
    public var maximumInFlight: UInt64 = 64
    private var serial: UInt32 = 0

    public init(backend: Backend, contexts: UnsafeMutableBufferPointer<ComputeContext>,
                buffers: UnsafeMutableBufferPointer<ComputeBuffer>, queues: UnsafeMutableBufferPointer<ComputeQueue>,
                hangTimeout: UInt64) {
        self.backend = backend
        self.contexts = FixedList(contexts)
        self.buffers = FixedList(buffers)
        self.queues = UnsafeMutableBufferPointer(rebasing: queues[0..<min(queues.count, Int(backend.info.maximumQueues))])
        self.hangTimeout = hangTimeout
        var i = 0
        while i < self.queues.count { self.queues.baseAddress!.advanced(by: i).initialize(to: ComputeQueue(context: 0)); i += 1 }
    }

    private mutating func nextID() -> UInt32 { serial &+= 1; if serial == 0 { serial = 1 }; return serial }
    private func ctx(_ id: UInt32) -> Int? { contexts.firstIndex { $0.id == id } }

    public func context(_ id: UInt32) -> ComputeContext? { ctx(id).map { contexts[$0] } }

    public mutating func open(owner: UInt32, budget: UInt64) -> UInt32? {
        guard !failed, !contexts.isFull, contexts.count < Int(backend.info.maximumContexts) else { return nil }
        if !powered {
            guard backend.powerUp() == .success else { return nil }
            powered = true
        }
        guard let b = backend.createContext() else {
            if contexts.count == 0 && backend.powerDown() == .success { powered = false }
            return nil
        }
        let id = nextID()
        contexts.append(ComputeContext(id: id, backendID: b, owner: owner, budget: budget, next: backend.info.aperture.base))
        return id
    }

    public mutating func openQueue(context id: UInt32) -> UInt16? {
        guard let c = context(id), !c.lost else { return nil }
        var i = 0
        while i < queues.count {
            if !queues[i].active {
                // Timelines carry on so hardware counters stay comparable.
                let t = queues[i].timeline
                queues[i] = ComputeQueue(context: id, active: true, timeline: t)
                return UInt16(i)
            }
            i += 1
        }
        return nil
    }

    public mutating func attach(context id: UInt32, physical: UInt64, length: UInt64,
                                access: IOMMUAccess = .readWrite) -> ComputeBuffer? {
        guard let i = ctx(id), !contexts[i].lost, !buffers.isFull, length > 0, (physical | length) & 0xfff == 0,
              length <= contexts[i].budget - contexts[i].used else { return nil }
        // Addresses are not reused within a context, which keeps stale
        // pointers from reaching a later buffer.
        let ap = backend.info.aperture
        let at = contexts[i].next
        let end = ap.base + ap.length
        guard at <= end, length <= end - at,
              backend.map(context: contexts[i].backendID, address: at, physical: physical, length: length, access: access) == .success
        else { return nil }
        contexts[i].next = at + length + min(4096, end - at - length)
        contexts[i].used += length
        let b = ComputeBuffer(id: nextID(), context: id, address: at, physical: physical, length: length, access: access)
        buffers.append(b)
        return b
    }

    public func buffer(_ id: UInt32, context: UInt32) -> ComputeBuffer? {
        buffers.firstIndex { $0.id == id && $0.context == context }.map { buffers[$0] }
    }

    public func isComplete(queue: UInt16, fence: UInt64) -> Bool {
        Int(queue) < queues.count && queues[Int(queue)].timeline.isComplete(fence)
    }

    public mutating func detach(_ id: UInt32, context: UInt32) -> DriverStatus {
        guard let c = ctx(context), let i = buffers.firstIndex({ $0.id == id && $0.context == context }) else {
            return .invalidArgument
        }
        let b = buffers[i]
        guard b.busyFence == 0 || isComplete(queue: b.busyQueue, fence: b.busyFence) else { return .busy }
        let s = backend.unmap(context: contexts[c].backendID, address: b.address, length: b.length)
        guard s == .success else { contexts[c].lost = true; return s }
        contexts[c].used -= b.length
        buffers.swapRemove(i)
        return .success
    }

    /// Submits commands stored in `commands` and pins `touched` until done.
    public mutating func submit(context id: UInt32, queue: UInt16, commands: UInt32, offset: UInt64, length: UInt32,
                                touched: UnsafeBufferPointer<UInt32> = UnsafeBufferPointer(start: nil, count: 0),
                                now: UInt64) -> UInt64? {
        let q = Int(queue)
        guard let c = context(id), !c.lost, q < queues.count, queues[q].active, queues[q].context == id,
              queues[q].timeline.pending < maximumInFlight,
              let ci = buffers.firstIndex({ $0.id == commands && $0.context == id }) else { return nil }
        let cmd = buffers[ci]
        guard length > 0, offset <= cmd.length, UInt64(length) <= cmd.length - offset, cmd.access.bits & 1 != 0 else { return nil }
        func usable(_ b: ComputeBuffer) -> Bool {
            b.busyFence == 0 || b.busyQueue == queue || isComplete(queue: b.busyQueue, fence: b.busyFence)
        }
        guard usable(cmd) else { return nil }
        var k = 0
        while k < touched.count {
            guard let b = buffer(touched[k], context: id), usable(b) else { return nil }
            k += 1
        }
        var t = queues[q].timeline
        let fence = t.issue()
        let s = ComputeSubmission(context: c.backendID, queue: queue, commands: cmd.address + offset, length: length, fence: fence)
        guard backend.submit(s) == .success else { return nil }
        if queues[q].timeline.pending == 0 { queues[q].lastProgress = now }
        queues[q].timeline = t
        buffers[ci].busyQueue = queue; buffers[ci].busyFence = fence
        k = 0
        while k < touched.count {
            if let i = buffers.firstIndex({ $0.id == touched[k] }) { buffers[i].busyQueue = queue; buffers[i].busyFence = fence }
            k += 1
        }
        return fence
    }

    /// Collects completions and recovers from faults and hangs.
    @discardableResult
    public mutating func poll(now: UInt64) -> ComputeFault {
        guard powered, !failed else { return .none }
        var fault = backend.takeFault()
        var q = 0
        while q < queues.count {
            if queues[q].active && queues[q].timeline.pending > 0 {
                if queues[q].timeline.signal(backend.completed(queue: UInt16(q))) { queues[q].lastProgress = now }
                if fault == .none && queues[q].timeline.pending > 0 && now &- queues[q].lastProgress > hangTimeout {
                    fault = .hang(queue: UInt16(q), fence: queues[q].timeline.completed + 1)
                }
            }
            q += 1
        }
        guard fault != .none else { return .none }
        lastFault = fault
        // Every context with work in flight loses it; idle ones survive
        // unless the whole engine failed.
        q = 0
        while q < queues.count {
            if queues[q].active, queues[q].timeline.pending > 0, let c = ctx(queues[q].context) { contexts[c].lost = true }
            q += 1
        }
        if case .pageFault(let b, _) = fault, let c = contexts.firstIndex({ $0.backendID == b }) { contexts[c].lost = true }
        let recovered = backend.recover() == .success
        recoveries += 1
        if !recovered {
            failed = true
            var i = 0
            while i < contexts.count { contexts[i].lost = true; i += 1 }
        }
        q = 0
        while q < queues.count { queues[q].timeline.abandon(); q += 1 }
        return fault
    }

    public mutating func close(_ id: UInt32) -> DriverStatus {
        guard let c = ctx(id) else { return .invalidArgument }
        var q = 0
        while q < queues.count {
            if queues[q].active && queues[q].context == id && queues[q].timeline.pending > 0 { return .busy }
            q += 1
        }
        backend.destroyContext(contexts[c].backendID)
        var i = buffers.count - 1
        while i >= 0 { if buffers[i].context == id { buffers.swapRemove(i) }; i -= 1 }
        q = 0
        while q < queues.count { if queues[q].context == id { queues[q].active = false }; q += 1 }
        contexts.swapRemove(c)
        if contexts.count == 0 {
            let s = backend.powerDown()
            if s == .success { powered = false }
            return s
        }
        return .success
    }
}

// MARK: - Tensors and neural networks

public enum TensorElement: UInt8 {
    case int8, uint8, int16, float16, bfloat16, float32, int32, int4

    public var bits: Int {
        switch self {
        case .int4: return 4
        case .int8, .uint8: return 8
        case .int16, .float16, .bfloat16: return 16
        case .float32, .int32: return 32
        }
    }
}

public struct TensorShape: Equatable {
    public var element: TensorElement
    public var rank: UInt8
    var d0: UInt32 = 1, d1: UInt32 = 1, d2: UInt32 = 1, d3: UInt32 = 1, d4: UInt32 = 1
    public let byteCount: UInt64

    public init?(_ element: TensorElement, _ dims: UnsafeBufferPointer<UInt32>) {
        guard dims.count >= 1, dims.count <= 5 else { return nil }
        var n: UInt64 = 1
        var i = 0
        while i < dims.count {
            guard dims[i] > 0 else { return nil }
            let (m, o) = n.multipliedReportingOverflow(by: UInt64(dims[i]))
            guard !o, m < (1 << 48) else { return nil }
            n = m
            switch i { case 0: d0 = dims[i]; case 1: d1 = dims[i]; case 2: d2 = dims[i]; case 3: d3 = dims[i]; default: d4 = dims[i] }
            i += 1
        }
        self.element = element
        rank = UInt8(dims.count)
        byteCount = (n * UInt64(element.bits) + 7) / 8
    }

    public func dim(_ i: Int) -> UInt32 {
        switch i { case 0: return d0; case 1: return d1; case 2: return d2; case 3: return d3; default: return d4 }
    }
}

public extension AcceleratorCapabilities {
    func supports(_ e: TensorElement) -> Bool {
        switch e {
        case .int8, .uint8, .int4, .int16, .int32: return supportsInt8
        case .float16: return supportsFloat16
        case .bfloat16: return supportsBFloat16
        case .float32: return false
        }
    }
}

public struct TensorBinding {
    public var shape: TensorShape
    public var buffer: UInt32
    public var offset: UInt64
    public init(shape: TensorShape, buffer: UInt32, offset: UInt64 = 0) {
        self.shape = shape; self.buffer = buffer; self.offset = offset
    }

    public func fits(_ b: ComputeBuffer, writable: Bool) -> Bool {
        b.id == buffer && offset <= b.length && shape.byteCount <= b.length - offset
            && b.access.bits & (writable ? 2 : 1) != 0
    }
}

public enum ComputePowerHint: UInt8 { case efficient, balanced, burst, sustained }

/// Compiled-graph execution on an NPU.
public protocol NeuralEngine {
    var capabilities: AcceleratorCapabilities { get }
    mutating func load(graph: UnsafeRawBufferPointer) -> UInt32?
    mutating func unload(_ graph: UInt32)
    func inputCount(_ graph: UInt32) -> Int
    func outputCount(_ graph: UInt32) -> Int
    func shape(_ graph: UInt32, output: Bool, index: Int) -> TensorShape?
    mutating func execute(_ graph: UInt32, inputs: UnsafeBufferPointer<TensorBinding>,
                          outputs: UnsafeBufferPointer<TensorBinding>) -> UInt64?
    mutating func isComplete(_ fence: UInt64) -> Bool
    mutating func setPowerHint(_ hint: ComputePowerHint) -> DriverStatus
}

public enum NeuralValidation {
    public static func check<E: NeuralEngine>(_ e: E, graph: UInt32, inputs: UnsafeBufferPointer<TensorBinding>,
                                              outputs: UnsafeBufferPointer<TensorBinding>) -> DriverStatus {
        guard inputs.count == e.inputCount(graph), outputs.count == e.outputCount(graph) else { return .invalidArgument }
        func check(_ list: UnsafeBufferPointer<TensorBinding>, _ out: Bool) -> DriverStatus {
            var i = 0
            while i < list.count {
                guard let want = e.shape(graph, output: out, index: i), want == list[i].shape else { return .invalidArgument }
                if !e.capabilities.supports(want.element) { return .unsupported }
                if want.byteCount > e.capabilities.maximumBufferBytes { return .exhausted }
                i += 1
            }
            return .success
        }
        let s = check(inputs, false)
        return s == .success ? check(outputs, true) : s
    }
}

/// Synchronous procedure calls into code running on a DSP.
public struct RemoteCallArgument {
    public var buffer: DMABuffer
    public var writable: Bool
    public init(_ buffer: DMABuffer, writable: Bool) { self.buffer = buffer; self.writable = writable }
}

public protocol RemoteCallDriver {
    mutating func openSession() -> UInt32?
    mutating func closeSession(_ session: UInt32)
    mutating func openModule(session: UInt32, name: UnsafeRawBufferPointer) -> UInt32?
    /// Inputs come before outputs. Returns the remote status.
    mutating func invoke(session: UInt32, module: UInt32, method: UInt8,
                         arguments: UnsafeBufferPointer<RemoteCallArgument>) -> Int32?
}
