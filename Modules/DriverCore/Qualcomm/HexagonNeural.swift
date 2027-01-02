/// ABI of libswiftos_neural_skel.so; see tools/hexagon/swiftos_neural.h.
public enum HexagonNeuralABI {
    public static var file: StaticString { "libswiftos_neural_skel.so" }
    public static var uri: StaticString { "file:///libswiftos_neural_skel.so?swiftos_neural_skel_handle_invoke&_modver=1.0" }
    public static var magic: UInt32 { 0x414e_5753 }
    public static var version: UInt32 { 1 }
    public static var info: UInt8 { 2 }
    public static var check: UInt8 { 3 }
    public static var run: UInt8 { 4 }
    public static var power: UInt8 { 5 }
    public static var powerFeature: UInt32 { 1 }

    /// Call latency to request from the transport for each hint.
    public static func latency(_ h: ComputePowerHint) -> UInt32 {
        switch h { case .efficient: return 10000; case .balanced: return 1000; case .burst: return 100; case .sustained: return 100 }
    }
}

/// A call transport that may accept a latency target.
public protocol HexagonCallDriver: RemoteCallDriver {
    mutating func tuneLatency(_ microseconds: UInt32) -> DriverStatus
    mutating func closeModule(session: UInt32, module: UInt32) -> DriverStatus
}

public extension HexagonCallDriver {
    mutating func tuneLatency(_ microseconds: UInt32) -> DriverStatus { .unsupported }
    mutating func closeModule(session: UInt32, module: UInt32) -> DriverStatus { .unsupported }
}

extension FastRPCDriver: HexagonCallDriver {
    public mutating func tuneLatency(_ microseconds: UInt32) -> DriverStatus { setLatency(microseconds) }
}

public enum HexagonNeuralStep: UInt8 { case idle, session, module, handshake, ready, check, run, power }

/// Runs neural graphs in the SwiftOS module on the Hexagon CDSP. Graphs
/// are validated here and again on the DSP. Execution is synchronous.
public struct HexagonNeuralEngine<Calls: HexagonCallDriver, Buffers: NeuralBuffers>: NeuralEngine {
    public var calls: Calls
    public var buffers: Buffers
    var store: NeuralGraphStore
    let backing: DMABuffer
    let arena: DMABuffer
    let control: UnsafeMutableRawBufferPointer
    let args: UnsafeMutableBufferPointer<RemoteCallArgument>
    var timeline = FenceTimeline()
    var session: UInt32 = 0
    public private(set) var module: UInt32 = 0
    public private(set) var features: UInt32 = 0
    public private(set) var step = HexagonNeuralStep.idle
    public private(set) var lastCode: Int32 = 0
    public private(set) var powerHint = ComputePowerHint.balanced
    var running = false
    let borrowed: Bool

    /// `storage` holds loaded graphs and `workspace` the working memory of
    /// the largest one. The engine opens its own session unless given one.
    /// To avoid copies, open a session, take both buffers from
    /// `FastRPCDriver.allocateShared`, and pass that session here.
    public init?(calls: Calls, buffers: Buffers, storage: DMABuffer, workspace: DMABuffer,
                 tables: inout StorageArena, graphs: Int = 8, session: UInt32? = nil) {
        guard graphs > 0, graphs <= 256, session != 0 else { return nil }
        self.session = session ?? 0
        borrowed = session != nil
        self.calls = calls; self.buffers = buffers
        store = NeuralGraphStore(storage.cpu, slots: tables.table(NeuralGraphStore.Slot.self, graphs))
        backing = storage
        arena = workspace
        control = tables.bytes(64)
        args = tables.table(RemoteCallArgument.self, 4)
        guard !tables.exhausted else { return nil }
    }

    public var isRunning: Bool { running }
    public var capabilities: AcceleratorCapabilities {
        AcceleratorCapabilities(supportsInt8: true, supportsFloat16: false, supportsBFloat16: false,
                                maximumBufferBytes: UInt64(min(arena.cpu.count, NeuralFormat.maximumTensorBytes)), queueCount: 1)
    }
    public var lastStatus: DriverStatus { store.status }
    public var lastError: (error: NeuralGraphError, index: Int) { (store.error, store.errorIndex) }

    func word(_ o: Int, _ n: Int, out: Bool) -> RemoteCallArgument {
        RemoteCallArgument(DMABuffer(cpu: Bytes.part(control, o, n), physical: 0), writable: out)
    }
    func read(_ o: Int) -> UInt32 { Bytes.r32(Bytes.frozen(control), o) }

    mutating func invoke(_ method: UInt8, _ n: Int) -> Bool {
        let r = calls.invoke(session: session, module: module, method: method,
                             arguments: UnsafeBufferPointer(start: args.baseAddress, count: n))
        lastCode = r ?? 0
        store.status = FastRPCError.status(r)
        return r == 0
    }

    func graphArgument(_ g: NeuralGraph) -> RemoteCallArgument {
        let o = Int(bitPattern: g.bytes.baseAddress) - Int(bitPattern: backing.cpu.baseAddress)
        return RemoteCallArgument(backing.slice(o, g.bytes.count)!, writable: false)
    }
    func region(_ o: Int, _ n: Int, out: Bool) -> RemoteCallArgument {
        RemoteCallArgument(arena.slice(o, n) ?? DMABuffer(cpu: Bytes.emptyMutable, physical: 0), writable: out)
    }

    mutating func leave() {
        if !borrowed { calls.closeSession(session) }
        else if module != 0 { _ = calls.closeModule(session: session, module: module) }
        module = 0
    }

    /// Opens a session and the module. `load` calls this when needed.
    @discardableResult
    public mutating func start() -> DriverStatus {
        if running { return .success }
        step = .session
        guard let s = borrowed ? session : calls.openSession() else { store.status = .notReady; return .notReady }
        session = s
        step = .module
        guard let m = calls.openModule(session: s, name: Bytes.view(HexagonNeuralABI.uri)) else {
            leave(); store.status = .notReady; return .notReady
        }
        module = m
        step = .handshake
        Bytes.zero(control)
        args[0] = word(0, 32, out: true)
        guard invoke(HexagonNeuralABI.info, 1) else { leave(); return store.status }
        guard read(0) == HexagonNeuralABI.magic, read(4) == HexagonNeuralABI.version,
              read(8) == UInt32(NeuralFormat.version), read(12) >= NeuralFormat.maximumTensors,
              read(16) >= NeuralFormat.maximumOperations else {
            leave(); store.status = .unsupported; return .unsupported
        }
        features = read(20)
        running = true
        step = .ready
        return .success
    }

    public mutating func stop() {
        if running { leave() }
        if !borrowed { session = 0 }
        running = false; features = 0
        step = .idle
    }

    public mutating func load(graph: UnsafeRawBufferPointer) -> UInt32? {
        guard let id = store.load(graph, arenaLimit: arena.cpu.count) else { return nil }
        guard start() == .success, let g = store.find(id)?.graph else { store.unload(id); return nil }
        step = .check
        args[0] = graphArgument(g); args[1] = word(0, 8, out: true)
        guard invoke(HexagonNeuralABI.check, 2) else { store.unload(id); return nil }
        if read(0) != 0 {
            store.error = NeuralGraphError(rawValue: UInt8(clamping: read(0))) ?? .header
            store.errorIndex = Int(read(4)); store.status = .invalidArgument
            store.unload(id)
            return nil
        }
        step = .ready
        return id
    }

    public mutating func unload(_ graph: UInt32) { store.unload(graph) }
    public func inputCount(_ graph: UInt32) -> Int { store.find(graph)?.graph.inputs ?? 0 }
    public func outputCount(_ graph: UInt32) -> Int { store.find(graph)?.graph.outputs ?? 0 }
    public func shape(_ graph: UInt32, output: Bool, index: Int) -> TensorShape? {
        store.find(graph)?.graph.io(output: output, index)?.shape
    }

    public mutating func execute(_ graph: UInt32, inputs: UnsafeBufferPointer<TensorBinding>,
                                 outputs: UnsafeBufferPointer<TensorBinding>) -> UInt64? {
        guard let g = store.find(graph)?.graph, NeuralGraphStore.gather(g, inputs, outputs, buffers, into: arena.cpu) else {
            store.status = .invalidArgument; return nil
        }
        guard start() == .success else { return nil }
        step = .run
        args[0] = graphArgument(g)
        args[1] = region(0, g.inputBytes, out: false)
        args[2] = region(g.inputEnd, g.outputBytes, out: true)
        args[3] = region(g.outputEnd, g.scratchBytes, out: true)
        guard invoke(HexagonNeuralABI.run, 4) else { return nil }
        NeuralGraphStore.scatter(g, outputs, buffers, from: Bytes.frozen(arena.cpu))
        step = .ready
        let f = timeline.issue()
        timeline.signal(f)
        return f
    }

    public func isComplete(_ fence: UInt64) -> Bool { timeline.isComplete(fence) }

    /// Votes for DSP clocks through the module and sets the transport's
    /// latency target. Succeeds when either takes effect.
    public mutating func setPowerHint(_ hint: ComputePowerHint) -> DriverStatus {
        guard start() == .success else { return store.status }
        step = .power
        var s = DriverStatus.unsupported
        lastCode = 0
        if features & HexagonNeuralABI.powerFeature != 0 {
            Bytes.w32(UInt32(hint.rawValue), control, 0)
            args[0] = word(0, 4, out: false); args[1] = word(8, 4, out: true)
            if invoke(HexagonNeuralABI.power, 2) {
                lastCode = Int32(bitPattern: read(8))
                s = lastCode == 0 ? .success : .fault
            } else { s = store.status }
        }
        let t = calls.tuneLatency(HexagonNeuralABI.latency(hint))
        if s == .unsupported { s = t }
        store.status = s
        if s == .success { powerHint = hint; step = .ready }
        return s
    }
}
