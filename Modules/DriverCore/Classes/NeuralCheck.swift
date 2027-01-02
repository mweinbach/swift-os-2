/// A small classifier whose results are known. Each class matches one
/// block of the input, so the winner follows from the input alone.
public struct NeuralCheck {
    public static var rows: Int { 4 }
    public static var inputs: Int { 32 }
    public static var classes: Int { 8 }
    /// Bytes of graph storage and of workspace that suffice.
    public static var bytes: Int { 2048 }

    public let graph: UnsafeRawBufferPointer
    public var buffers: NeuralBufferTable
    let input: UnsafeMutableRawBufferPointer
    let scores: UnsafeMutableRawBufferPointer
    let winners: UnsafeMutableRawBufferPointer
    let ids: (UInt32, UInt32, UInt32)

    public init?(arena: inout StorageArena) {
        let r = UInt32(Self.rows), n = UInt32(Self.inputs), c = UInt32(Self.classes)
        let store = arena.bytes(Self.bytes), w = arena.bytes(Self.inputs * Self.classes)
        input = arena.bytes(Self.rows * Self.inputs)
        scores = arena.bytes(Self.rows * Self.classes * 4)
        winners = arena.bytes(Self.rows * 4)
        buffers = NeuralBufferTable(arena: &arena, capacity: 3)
        guard !arena.exhausted, var g = NeuralGraphBuilder(into: store, tensors: 6, operations: 4),
              let a = buffers.register(input), let b = buffers.register(scores), let d = buffers.register(winners) else { return nil }
        ids = (a, b, d)
        let span = Self.inputs / Self.classes
        var k = 0
        while k < Self.classes {
            var i = 0
            while i < Self.inputs {
                w[k * Self.inputs + i] = UInt8(bitPattern: i / span == k ? 20 : -4)
                i += 1
            }
            k += 1
        }
        k = 0
        while k < Self.rows {
            var i = 0
            while i < Self.inputs {
                input[k * Self.inputs + i] = UInt8(i / span == Self.expected(k) ? 60 + i % 7 : 5 + i % 11)
                i += 1
            }
            k += 1
        }
        let x = g.tensor(.input, .int8, r, n)
        let p = g.tensor(.output, .int32, r, c), best = g.tensor(.output, .int32, r)
        let sum = g.tensor(.scratch, .int32, r, c), q = g.tensor(.scratch, .int32, r, c)
        let weights = g.tensor(.constant, .int8, c, n, data: Bytes.frozen(w))
        g.matmul(sum, x, weights, transposed: true)
        g.requantize(q, sum, multiplier: 1, shift: 6, low: 0)
        g.softmax(p, q, scale: 8000)
        g.argmax(best, p)
        guard let len = g.finish() else { return nil }
        graph = Bytes.frozen(store, len)
    }

    public static func expected(_ row: Int) -> Int { (row * 3 + 1) % classes }

    /// Runs the graph on an engine built over `buffers`.
    public func run<E: NeuralEngine>(_ e: inout E) -> DriverStatus {
        guard let id = e.load(graph: graph) else { return .notReady }
        defer { e.unload(id) }
        guard let x = e.shape(id, output: false, index: 0), let p = e.shape(id, output: true, index: 0),
              let b = e.shape(id, output: true, index: 1) else { return .fault }
        Bytes.zero(scores); Bytes.zero(winners)
        var outs = (TensorBinding(shape: p, buffer: ids.1), TensorBinding(shape: b, buffer: ids.2))
        var engine = e
        let fence = withUnsafePointer(to: TensorBinding(shape: x, buffer: ids.0)) { i in
            withUnsafeBytes(of: &outs) { o in
                engine.execute(id, inputs: UnsafeBufferPointer(start: i, count: 1), outputs: o.bindMemory(to: TensorBinding.self))
            }
        }
        e = engine
        guard let fence, e.isComplete(fence) else { return .timedOut }
        let s = Bytes.frozen(scores), w = Bytes.frozen(winners)
        var k = 0
        while k < Self.rows {
            let want = Self.expected(k)
            guard Bytes.r32(w, k * 4) == UInt32(want) else { return .fault }
            var total = 0, i = 0
            while i < Self.classes {
                let v = Int(Bytes.r32(s, (k * Self.classes + i) * 4))
                guard v <= 65536, i != want || v > 32768 else { return .fault }
                total += v; i += 1
            }
            guard total > 65000 && total < 66000 else { return .fault }
            k += 1
        }
        return .success
    }
}
