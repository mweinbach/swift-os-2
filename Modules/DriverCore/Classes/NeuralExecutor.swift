/// Reference execution of a validated graph.
public enum NeuralExecutor {
    static let decayTable: [33 of UInt16] = [
        32768, 32066, 31379, 30706, 30048, 29405, 28774, 28158, 27554, 26964, 26386,
        25821, 25268, 24726, 24196, 23678, 23170, 22674, 22188, 21713, 21247, 20792,
        20347, 19911, 19484, 19066, 18658, 18258, 17867, 17484, 17109, 16743, 16384,
    ]

    /// 2^(-t / 65536) in Q15.
    static func decay(_ t: UInt64) -> UInt64 {
        let whole = t >> 16
        if whole >= 16 { return 0 }
        let i = Int(t >> 11) & 31, f = (t & 2047)
        let hi = UInt64(decayTable[i]), lo = UInt64(decayTable[i + 1])
        return (hi - (((hi - lo) * f) >> 11)) >> whole
    }

    struct View {
        let p: UnsafeMutableRawPointer
        let w: Int
        @inline(__always) func load(_ i: Int) -> Int32 {
            w == 1 ? Int32(p.load(fromByteOffset: i, as: Int8.self))
                   : Int32(littleEndian: p.loadUnaligned(fromByteOffset: i * 4, as: Int32.self))
        }
        @inline(__always) func store(_ i: Int, _ v: Int32) {
            if w == 1 { p.storeBytes(of: Int8(truncatingIfNeeded: v), toByteOffset: i, as: Int8.self) }
            else { p.storeBytes(of: v.littleEndian, toByteOffset: i * 4, as: Int32.self) }
        }
    }

    static func clamp(_ v: Int64, _ lo: Int32, _ hi: Int32) -> Int32 { v < lo ? lo : v > hi ? hi : Int32(v) }
    static func satAdd(_ x: Int64, _ y: Int64) -> Int64 {
        let (s, o) = x.addingReportingOverflow(y)
        return o ? (x < 0 ? .min : .max) : s
    }

    /// Runs `g` with its three regions laid out in `arena`.
    public static func run(_ g: NeuralGraph, arena: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard arena.count >= g.arenaBytes, let base = arena.baseAddress, let gb = g.bytes.baseAddress else { return .invalidArgument }
        func view(_ t: NeuralTensor) -> View {
            // Constants are only read.
            t.role == .constant ? View(p: UnsafeMutableRawPointer(mutating: gb + g.constantStart + t.offset), w: t.width)
                                : View(p: base + t.offset, w: t.width)
        }
        for index in 0..<g.operationCount {
            let op = g.operation(index)
            let out = g.tensor(op.out), a = g.tensor(op.a)
            let x = view(a), y = view(out)
            let last = a.last
            switch NeuralOpcode(rawValue: op.opcode) {
            case .matmul?:
                let m = view(g.tensor(op.b))
                let bias = op.c != NeuralFormat.none ? view(g.tensor(op.c)) : nil
                let k = a.d1, n = out.d1, t = op.flags & NeuralFormat.transposed != 0
                let sk = t ? 1 : n, sn = t ? k : 1
                for i in 0..<a.d0 {
                    for j in 0..<n {
                        var acc: Int64 = 0
                        for q in 0..<k {
                            let prod = Int64(x.load(i * k + q)) * Int64(m.load(q * sk + j * sn))
                            acc = a.width == 1 ? acc + prod : satAdd(acc, prod)
                        }
                        if let bias { acc = satAdd(acc, Int64(bias.load(j))) }
                        y.store(i * n + j, clamp(acc, .min, .max))
                    }
                }
            case .add?:
                let b = g.tensor(op.b), z = view(b)
                let lo = NeuralFormat.low(a.width), hi = NeuralFormat.high(a.width)
                var j = 0
                for i in 0..<a.count {
                    y.store(i, clamp(Int64(x.load(i)) + Int64(z.load(j)), lo, hi))
                    j += 1
                    if j == b.count { j = 0 }
                }
            case .relu?:
                let hi = op.p0 != 0 ? op.p0 : NeuralFormat.high(a.width)
                for i in 0..<a.count { y.store(i, clamp(Int64(x.load(i)), 0, hi)) }
            case .requantize?:
                let shift = Int64(op.p1)
                let half: Int64 = shift > 0 ? 1 << (shift - 1) : 0
                for i in 0..<a.count {
                    let v = Int64(x.load(i)) * Int64(op.p0)
                    y.store(i, clamp(((v + half) >> shift) + Int64(op.p2), op.p3, op.p4))
                }
            case .softmax?:
                let full: UInt64 = a.width == 1 ? 127 : 65536
                let scale = UInt64(op.p0)
                var row = 0
                while row < a.count {
                    var top = x.load(row)
                    for i in 1..<last { top = max(top, x.load(row + i)) }
                    func e(_ i: Int) -> UInt64 { decay(UInt64(Int64(top) - Int64(x.load(row + i))) * scale) }
                    var sum: UInt64 = 0
                    for i in 0..<last { sum += e(i) }
                    for i in 0..<last { y.store(row + i, Int32((e(i) * full + sum / 2) / sum)) }
                    row += last
                }
            case .argmax?:
                var row = 0, n = 0
                while row < a.count {
                    var best = 0, top = x.load(row)
                    for i in 1..<last { let v = x.load(row + i); if v > top { top = v; best = i } }
                    y.store(n, Int32(best))
                    row += last; n += 1
                }
            default:
                for i in 0..<a.count { y.store(i, x.load(i)) }
            }
        }
        return .success
    }
}

/// Resolves the buffer identifiers in `TensorBinding`s.
public protocol NeuralBuffers {
    func memory(_ id: UInt32) -> UnsafeMutableRawBufferPointer?
}

/// A small table of caller-owned buffers.
public struct NeuralBufferTable: NeuralBuffers {
    public struct Entry { var id: UInt32; var memory: UnsafeMutableRawBufferPointer }
    var entries: FixedList<Entry>
    var serial: UInt32 = 0

    public init(storage: UnsafeMutableBufferPointer<Entry>) { entries = FixedList(storage) }
    public init(arena: inout StorageArena, capacity: Int = 32) { entries = FixedList(arena.table(Entry.self, capacity)) }

    public mutating func register(_ memory: UnsafeMutableRawBufferPointer) -> UInt32? {
        guard memory.count > 0, !entries.isFull else { return nil }
        serial &+= 1
        if serial == 0 { serial = 1 }
        entries.append(Entry(id: serial, memory: memory))
        return serial
    }

    public mutating func unregister(_ id: UInt32) {
        if let i = entries.firstIndex({ $0.id == id }) { entries.swapRemove(i) }
    }

    public func memory(_ id: UInt32) -> UnsafeMutableRawBufferPointer? {
        entries.firstIndex { $0.id == id }.map { entries[$0].memory }
    }
}

/// Loaded graphs packed into one block, plus the binding checks both
/// engines share.
struct NeuralGraphStore {
    struct Slot { var id: UInt32; var offset: Int; var length: Int; var graph: NeuralGraph }
    let block: UnsafeMutableRawBufferPointer
    var slots: FixedList<Slot>
    var used = 0
    var serial: UInt32 = 0
    var error = NeuralGraphError.none
    var errorIndex = 0
    var status = DriverStatus.success

    init(_ block: UnsafeMutableRawBufferPointer, slots: UnsafeMutableBufferPointer<Slot>) {
        self.block = block; self.slots = FixedList(slots)
    }

    func find(_ id: UInt32) -> Slot? { slots.firstIndex { $0.id == id }.map { slots[$0] } }

    mutating func load(_ b: UnsafeRawBufferPointer, arenaLimit: Int) -> UInt32? {
        var g: NeuralGraph?
        (error, errorIndex) = NeuralGraph.validate(b, into: &g)
        guard let g else { status = .invalidArgument; return nil }
        let span = Bytes.alignUp(b.count, 16)
        guard g.arenaBytes <= arenaLimit, !slots.isFull, span <= block.count - used else { status = .exhausted; return nil }
        // Work from a private copy so later changes to the source cannot
        // undo validation.
        _ = Bytes.move(b, into: block, at: used)
        guard let own = NeuralGraph(Bytes.part(Bytes.frozen(block), used, b.count)) else { status = .invalidArgument; return nil }
        serial &+= 1
        if serial == 0 { serial = 1 }
        slots.append(Slot(id: serial, offset: used, length: span, graph: own))
        used += span
        status = .success
        return serial
    }

    mutating func unload(_ id: UInt32) {
        guard let i = slots.firstIndex({ $0.id == id }) else { return }
        let gap = slots[i].length, at = slots[i].offset
        _ = Bytes.move(Bytes.part(Bytes.frozen(block), at + gap, used - at - gap), into: block, at: at)
        used -= gap
        slots.remove(at: i)
        for k in i..<slots.count {
            slots[k].offset -= gap
            slots[k].graph = slots[k].graph.moved(to: Bytes.part(Bytes.frozen(block), slots[k].offset, slots[k].graph.bytes.count))
        }
    }

    static func resolve<B: NeuralBuffers>(_ g: NeuralGraph, _ list: UnsafeBufferPointer<TensorBinding>, _ i: Int,
                                          output: Bool, _ buffers: B) -> UnsafeMutableRawBufferPointer? {
        let bind = list[i]
        guard let t = g.io(output: output, i), t.shape == bind.shape, let m = buffers.memory(bind.buffer),
              bind.offset <= UInt64(m.count), t.bytes <= m.count - Int(bind.offset) else { return nil }
        return Bytes.part(m, Int(bind.offset), t.bytes)
    }

    /// Checks every binding and copies the inputs into the arena.
    static func gather<B: NeuralBuffers>(_ g: NeuralGraph, _ inputs: UnsafeBufferPointer<TensorBinding>,
                                         _ outputs: UnsafeBufferPointer<TensorBinding>, _ buffers: B,
                                         into arena: UnsafeMutableRawBufferPointer) -> Bool {
        guard inputs.count == g.inputs, outputs.count == g.outputs else { return false }
        for i in 0..<outputs.count {
            guard let o = resolve(g, outputs, i, output: true, buffers) else { return false }
            let s = UInt(bitPattern: o.baseAddress)
            for k in 0..<i {
                guard let p = resolve(g, outputs, k, output: true, buffers) else { return false }
                let q = UInt(bitPattern: p.baseAddress)
                if s < q + UInt(p.count) && q < s + UInt(o.count) { return false }
            }
        }
        for i in 0..<inputs.count {
            guard let m = resolve(g, inputs, i, output: false, buffers) else { return false }
            let t = g.tensor(i)
            _ = Bytes.move(Bytes.frozen(m), into: arena, at: t.offset)
            Bytes.zero(Bytes.part(arena, t.offset + t.bytes, NeuralFormat.span(t.bytes) - t.bytes))
        }
        return true
    }

    static func scatter<B: NeuralBuffers>(_ g: NeuralGraph, _ outputs: UnsafeBufferPointer<TensorBinding>, _ buffers: B,
                                          from arena: UnsafeRawBufferPointer) {
        for i in 0..<outputs.count {
            guard let m = resolve(g, outputs, i, output: true, buffers) else { continue }
            let t = g.tensor(g.inputs + i)
            _ = Bytes.move(Bytes.part(arena, t.offset, t.bytes), into: m)
        }
    }
}

/// Runs graphs on the CPU. Execution finishes before `execute` returns.
public struct NeuralReferenceEngine<Buffers: NeuralBuffers>: NeuralEngine {
    public var buffers: Buffers
    var store: NeuralGraphStore
    let arena: UnsafeMutableRawBufferPointer
    var timeline = FenceTimeline()
    public private(set) var powerHint = ComputePowerHint.balanced

    /// `storage` holds loaded graphs; `workspace` bounds the largest arena.
    public init?(buffers: Buffers, storage: UnsafeMutableRawBufferPointer, workspace: UnsafeMutableRawBufferPointer,
                 tables: inout StorageArena, graphs: Int = 8) {
        guard graphs > 0, graphs <= 256 else { return nil }
        store = NeuralGraphStore(storage, slots: tables.table(NeuralGraphStore.Slot.self, graphs))
        self.buffers = buffers
        arena = workspace
        guard !tables.exhausted else { return nil }
    }

    public var capabilities: AcceleratorCapabilities {
        AcceleratorCapabilities(supportsInt8: true, supportsFloat16: false, supportsBFloat16: false,
                                maximumBufferBytes: UInt64(min(arena.count, NeuralFormat.maximumTensorBytes)), queueCount: 1)
    }
    public var lastStatus: DriverStatus { store.status }
    public var lastError: (error: NeuralGraphError, index: Int) { (store.error, store.errorIndex) }

    public mutating func load(graph: UnsafeRawBufferPointer) -> UInt32? { store.load(graph, arenaLimit: arena.count) }
    public mutating func unload(_ graph: UInt32) { store.unload(graph) }
    public func inputCount(_ graph: UInt32) -> Int { store.find(graph)?.graph.inputs ?? 0 }
    public func outputCount(_ graph: UInt32) -> Int { store.find(graph)?.graph.outputs ?? 0 }
    public func shape(_ graph: UInt32, output: Bool, index: Int) -> TensorShape? {
        store.find(graph)?.graph.io(output: output, index)?.shape
    }

    public mutating func execute(_ graph: UInt32, inputs: UnsafeBufferPointer<TensorBinding>,
                                 outputs: UnsafeBufferPointer<TensorBinding>) -> UInt64? {
        guard let g = store.find(graph)?.graph, NeuralGraphStore.gather(g, inputs, outputs, buffers, into: arena) else {
            store.status = .invalidArgument; return nil
        }
        store.status = NeuralExecutor.run(g, arena: arena)
        guard store.status == .success else { return nil }
        NeuralGraphStore.scatter(g, outputs, buffers, from: Bytes.frozen(arena))
        let f = timeline.issue()
        timeline.signal(f)
        return f
    }

    public func isComplete(_ fence: UInt64) -> Bool { timeline.isComplete(fence) }
    public mutating func setPowerHint(_ hint: ComputePowerHint) -> DriverStatus { powerHint = hint; return .success }
}
