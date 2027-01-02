// Versioned integer graph format shared by the reference executor and the
// Hexagon module in tools/hexagon. All fields are little endian.
//
// Header (32 bytes): "SWNG", u16 version, u16 header size (32), u32 total
// bytes, u16 tensors, u16 operations, u32 constant bytes, u32 arena bytes,
// u32 CRC-32 of everything after the header, u32 zero.
// Tensor records, operation records, and constants follow in that order.
//
// Tensor (32): u8 width (1 int8, 4 int32), u8 rank (1-4), u8 role, u8 zero,
// four u32 dimensions (unused ones zero), u32 offset, eight zero bytes.
// Inputs come first, then outputs, then scratch and constants in any order.
// The arena holds inputs, outputs, and scratch back to back; constants fill
// their own block. Offsets are packed in record order on 16-byte steps.
//
// Operation (32): u8 opcode, u8 flags, u16 out, a, b, c (0xffff when
// unused), u16 zero, five i32 parameters (unused ones zero). Each tensor is
// written once, before it is read, and every output is written.
//
// matmul    out[m,n] = a[m,k] * b[k,n] (+ c[n] int32 bias). Flag 1 reads b
//           as [n,k], the fully connected layout. int32 output; the int64
//           sum saturates, then clamps to int32.
// add       saturating a + b; b has a's shape or is a vector over a's last
//           dimension.
// relu      clamp to [0, p0], or [0, max] when p0 is 0.
// requant   int32 a -> clamp(((a * p0 + 2^(p1-1)) >> p1) + p2, p3, p4).
// softmax   over the last dimension. p0 is log2(e) times the input scale in
//           Q16. Output 127 (int8) or 65536 (int32) stands for 1.0.
// argmax    index of the first maximum along the last dimension, as int32.
// copy      out = a.

public enum NeuralGraphError: UInt8 {
    case none, header, version, size, checksum, tensor, layout, opcode, operand, shape, parameter, flow, work
}

public enum NeuralRole: UInt8 { case input, output, scratch, constant }

public enum NeuralOpcode: UInt8 { case matmul = 1, add, relu, requantize, softmax, argmax, copy }

public enum NeuralFormat {
    public static var magic: UInt32 { 0x474e_5753 }
    public static var version: UInt16 { 1 }
    public static var record: Int { 32 }
    public static var maximumTensors: Int { 128 }
    public static var maximumOperations: Int { 128 }
    public static var maximumIO: Int { 16 }
    public static var maximumDimension: Int { 1 << 20 }
    public static var maximumTensorBytes: Int { 64 << 20 }
    public static var maximumArenaBytes: Int { 256 << 20 }
    public static var maximumConstantBytes: Int { 64 << 20 }
    public static var maximumSoftmax: Int { 65536 }
    public static var maximumWork: UInt64 { 1 << 32 }
    public static var none: Int { 0xffff }
    public static var transposed: UInt8 { 1 }

    static func span(_ n: Int) -> Int { Bytes.alignUp(n, 16) }
    static func low(_ w: Int) -> Int32 { w == 1 ? -128 : .min }
    static func high(_ w: Int) -> Int32 { w == 1 ? 127 : .max }
}

public struct NeuralTensor: Equatable {
    public var width = 0, rank = 0
    public var role = NeuralRole.input
    var d0 = 0, d1 = 0, d2 = 0, d3 = 0
    public var offset = 0
    public var count = 1

    public var bytes: Int { count * width }
    public var last: Int { dim(rank - 1) }
    public var element: TensorElement { width == 1 ? .int8 : .int32 }

    public func dim(_ i: Int) -> Int {
        switch i { case 0: return d0; case 1: return d1; case 2: return d2; case 3: return d3; default: return 0 }
    }

    func sameDims(_ o: NeuralTensor) -> Bool {
        rank == o.rank && d0 == o.d0 && d1 == o.d1 && d2 == o.d2 && d3 == o.d3
    }
    func sameShape(_ o: NeuralTensor) -> Bool { width == o.width && sameDims(o) }

    public var shape: TensorShape? {
        var d = (UInt32(d0), UInt32(d1), UInt32(d2), UInt32(d3))
        return withUnsafeBytes(of: &d) {
            TensorShape(element, UnsafeBufferPointer(start: $0.baseAddress!.assumingMemoryBound(to: UInt32.self), count: rank))
        }
    }
}

public struct NeuralOperation {
    public var opcode: UInt8 = 0, flags: UInt8 = 0
    public var out = 0, a = 0, b = 0, c = 0
    var p0: Int32 = 0, p1: Int32 = 0, p2: Int32 = 0, p3: Int32 = 0, p4: Int32 = 0

    public func parameter(_ i: Int) -> Int32 {
        switch i { case 0: return p0; case 1: return p1; case 2: return p2; case 3: return p3; default: return p4 }
    }
}

/// A validated graph that borrows its bytes.
public struct NeuralGraph {
    public let bytes: UnsafeRawBufferPointer
    public let tensorCount: Int
    public let operationCount: Int
    public let arenaBytes: Int
    public let constantBytes: Int
    public private(set) var inputs = 0
    public private(set) var outputs = 0
    /// End of the input region and of the output region in the arena.
    public private(set) var inputEnd = 0
    public private(set) var outputEnd = 0

    public var inputBytes: Int { inputEnd }
    public var outputBytes: Int { outputEnd - inputEnd }
    public var scratchBytes: Int { arenaBytes - outputEnd }
    var constantStart: Int { 32 * (1 + tensorCount + operationCount) }

    public init?(_ b: UnsafeRawBufferPointer) {
        var g: NeuralGraph?
        guard Self.validate(b, into: &g).error == .none, let g else { return nil }
        self = g
    }

    init(unchecked b: UnsafeRawBufferPointer) {
        bytes = b
        tensorCount = Int(Bytes.r16(b, 12)); operationCount = Int(Bytes.r16(b, 14))
        constantBytes = Int(Bytes.r32(b, 16)); arenaBytes = Int(Bytes.r32(b, 20))
    }

    /// The same graph after its bytes moved to `b`.
    func moved(to b: UnsafeRawBufferPointer) -> NeuralGraph {
        var g = NeuralGraph(unchecked: b)
        g.inputs = inputs; g.outputs = outputs; g.inputEnd = inputEnd; g.outputEnd = outputEnd
        return g
    }

    /// The first problem found and the tensor or operation it concerns.
    public static func check(_ b: UnsafeRawBufferPointer) -> (error: NeuralGraphError, index: Int) {
        var g: NeuralGraph?
        return validate(b, into: &g)
    }

    public func tensor(_ i: Int) -> NeuralTensor {
        let o = 32 + i * 32
        var t = NeuralTensor()
        guard i >= 0, i < tensorCount else { return t }
        t.width = Int(Bytes.r8(bytes, o)); t.rank = Int(Bytes.r8(bytes, o + 1))
        t.role = NeuralRole(rawValue: Bytes.r8(bytes, o + 2)) ?? .input
        t.d0 = Int(Bytes.r32(bytes, o + 4)); t.d1 = Int(Bytes.r32(bytes, o + 8))
        t.d2 = Int(Bytes.r32(bytes, o + 12)); t.d3 = Int(Bytes.r32(bytes, o + 16))
        t.offset = Int(Bytes.r32(bytes, o + 20))
        t.count = t.d0 * max(t.d1, 1) * max(t.d2, 1) * max(t.d3, 1)
        return t
    }

    public func operation(_ i: Int) -> NeuralOperation {
        var op = NeuralOperation()
        guard i >= 0, i < operationCount else { return op }
        let o = 32 + (tensorCount + i) * 32
        func p(_ k: Int) -> Int32 { Int32(bitPattern: Bytes.r32(bytes, o + 12 + k * 4)) }
        op.opcode = Bytes.r8(bytes, o); op.flags = Bytes.r8(bytes, o + 1)
        op.out = Int(Bytes.r16(bytes, o + 2)); op.a = Int(Bytes.r16(bytes, o + 4))
        op.b = Int(Bytes.r16(bytes, o + 6)); op.c = Int(Bytes.r16(bytes, o + 8))
        op.p0 = p(0); op.p1 = p(1); op.p2 = p(2); op.p3 = p(3); op.p4 = p(4)
        return op
    }

    /// The `i`th input or output.
    public func io(output: Bool, _ i: Int) -> NeuralTensor? {
        guard i >= 0, i < (output ? outputs : inputs) else { return nil }
        return tensor(output ? inputs + i : i)
    }

    static func tensorOK(_ b: UnsafeRawBufferPointer, _ o: Int) -> Bool {
        let w = Int(Bytes.r8(b, o)), rank = Int(Bytes.r8(b, o + 1))
        guard w == 1 || w == 4, rank >= 1, rank <= 4, Bytes.r8(b, o + 2) <= 3, Bytes.r8(b, o + 3) == 0,
              Bytes.r64(b, o + 24) == 0 else { return false }
        var n = w
        for k in 0..<4 {
            let d = Int(Bytes.r32(b, o + 4 + k * 4))
            if k >= rank { if d != 0 { return false }; continue }
            guard d >= 1, d <= NeuralFormat.maximumDimension else { return false }
            n *= d
            if n > NeuralFormat.maximumTensorBytes { return false }
        }
        return true
    }

    struct Defined {
        var lo = BitSet64(), hi = BitSet64()
        func has(_ i: Int) -> Bool { i < 64 ? lo.contains(i) : hi.contains(i - 64) }
        mutating func set(_ i: Int) { if i < 64 { lo.insert(i) } else { hi.insert(i - 64) } }
    }

    func check(_ op: NeuralOperation, _ defined: inout Defined, _ work: inout UInt64) -> NeuralGraphError {
        guard let code = NeuralOpcode(rawValue: op.opcode) else { return .opcode }
        let none = NeuralFormat.none
        let binary = code == .matmul || code == .add
        let used: Int
        switch code { case .relu, .softmax: used = 1; case .requantize: used = 5; default: used = 0 }
        if op.flags & ~(code == .matmul ? NeuralFormat.transposed : 0) != 0 { return .parameter }
        for k in used..<5 where op.parameter(k) != 0 { return .parameter }
        guard op.out < tensorCount, op.a < tensorCount, binary ? op.b < tensorCount : op.b == none,
              op.c == none || (code == .matmul && op.c < tensorCount) else { return .operand }
        let out = tensor(op.out), a = tensor(op.a)
        let b = binary ? tensor(op.b) : a, c = op.c != none ? tensor(op.c) : a
        guard out.role == .output || out.role == .scratch else { return .operand }
        guard defined.has(op.a), !binary || defined.has(op.b), op.c == none || defined.has(op.c),
              !defined.has(op.out) else { return .flow }
        defined.set(op.out)
        var cost = UInt64(out.count)
        switch code {
        case .matmul:
            guard a.rank == 2, b.rank == 2, out.rank == 2, a.width == b.width, out.width == 4 else { return .shape }
            let t = op.flags & NeuralFormat.transposed != 0
            let k = t ? b.d1 : b.d0, n = t ? b.d0 : b.d1
            guard a.d1 == k, out.d0 == a.d0, out.d1 == n else { return .shape }
            if op.c != none && (c.width != 4 || c.rank != 1 || c.d0 != n) { return .shape }
            cost *= UInt64(k)
        case .add:
            guard a.sameShape(out), b.width == a.width,
                  a.sameDims(b) || (b.rank == 1 && b.d0 == a.last) else { return .shape }
        case .relu:
            guard a.sameShape(out) else { return .shape }
            guard op.p0 >= 0, op.p0 <= NeuralFormat.high(a.width) else { return .parameter }
        case .requantize:
            guard a.width == 4, a.sameDims(out) else { return .shape }
            guard op.p0 > 0, op.p1 >= 0, op.p1 <= 62, op.p3 >= NeuralFormat.low(out.width),
                  op.p4 <= NeuralFormat.high(out.width), op.p3 <= op.p4 else { return .parameter }
        case .softmax:
            guard a.sameShape(out), a.last <= NeuralFormat.maximumSoftmax else { return .shape }
            guard op.p0 > 0, op.p0 <= 1 << 24 else { return .parameter }
        case .argmax:
            guard out.width == 4 else { return .shape }
            if a.rank == 1 {
                guard out.rank == 1, out.d0 == 1 else { return .shape }
            } else {
                guard out.rank == a.rank - 1 else { return .shape }
                for k in 0..<out.rank where out.dim(k) != a.dim(k) { return .shape }
            }
            cost = UInt64(a.count)
        case .copy:
            guard a.sameShape(out) else { return .shape }
        }
        work += cost
        return work > NeuralFormat.maximumWork ? .work : .none
    }

    static func validate(_ b: UnsafeRawBufferPointer, into result: inout NeuralGraph?) -> (error: NeuralGraphError, index: Int) {
        guard b.count >= 32, Bytes.r32(b, 0) == NeuralFormat.magic else { return (.header, 0) }
        guard Bytes.r16(b, 4) == NeuralFormat.version else { return (.version, 0) }
        guard Bytes.r16(b, 6) == 32, Bytes.r32(b, 28) == 0 else { return (.header, 0) }
        var g = NeuralGraph(unchecked: b)
        guard Int(Bytes.r32(b, 8)) == b.count, g.tensorCount >= 1, g.tensorCount <= NeuralFormat.maximumTensors,
              g.operationCount >= 1, g.operationCount <= NeuralFormat.maximumOperations,
              g.constantBytes <= NeuralFormat.maximumConstantBytes, g.arenaBytes <= NeuralFormat.maximumArenaBytes,
              g.constantStart + g.constantBytes == b.count else { return (.size, 0) }
        guard Bytes.crc32(Bytes.rest(b, from: 32)) == Bytes.r32(b, 24) else { return (.checksum, 0) }

        var defined = Defined()
        var arena = 0, constants = 0, stage = 0
        for i in 0..<g.tensorCount {
            guard tensorOK(b, 32 + i * 32) else { return (.tensor, i) }
            let t = g.tensor(i)
            let s = min(Int(t.role.rawValue), 2)
            guard s >= stage else { return (.layout, i) }
            stage = s
            let span = NeuralFormat.span(t.bytes)
            if t.role == .constant {
                guard t.offset == constants, constants + span <= g.constantBytes else { return (.layout, i) }
                constants += span
            } else {
                guard t.offset == arena, arena + span <= g.arenaBytes else { return (.layout, i) }
                arena += span
            }
            if t.role == .input { g.inputs += 1; g.inputEnd = arena; g.outputEnd = arena }
            if t.role == .output { g.outputs += 1; g.outputEnd = arena }
            guard g.inputs <= NeuralFormat.maximumIO, g.outputs <= NeuralFormat.maximumIO else { return (.layout, i) }
            if t.role == .input || t.role == .constant { defined.set(i) }
        }
        guard arena == g.arenaBytes, constants == g.constantBytes, g.outputs > 0 else { return (.layout, 0) }
        var work: UInt64 = 0
        for i in 0..<g.operationCount {
            guard Bytes.r16(b, 32 + (g.tensorCount + i) * 32 + 10) == 0 else { return (.parameter, i) }
            let e = g.check(g.operation(i), &defined, &work)
            if e != .none { return (e, i) }
        }
        for i in g.inputs..<(g.inputs + g.outputs) where !defined.has(i) { return (.flow, i) }
        result = g
        return (.none, 0)
    }
}

/// Assembles a graph in caller storage. The counts are fixed up front so
/// constants can be written in place.
public struct NeuralGraphBuilder {
    let out: UnsafeMutableRawBufferPointer
    let tensors: Int, operations: Int
    var t = 0, o = 0, arena = 0, constants = 0
    var failed = false

    public init?(into out: UnsafeMutableRawBufferPointer, tensors: Int, operations: Int) {
        guard tensors >= 1, tensors <= NeuralFormat.maximumTensors, operations >= 1,
              operations <= NeuralFormat.maximumOperations, out.count >= 32 * (1 + tensors + operations) else { return nil }
        self.out = out; self.tensors = tensors; self.operations = operations
        Bytes.zero(Bytes.part(out, 0, head))
    }

    var head: Int { 32 * (1 + tensors + operations) }

    /// Returns the tensor's index, or -1 when it cannot be added.
    @discardableResult
    public mutating func tensor(_ role: NeuralRole, _ element: TensorElement, _ dims: UnsafeBufferPointer<UInt32>,
                                data: UnsafeRawBufferPointer = Bytes.empty) -> Int {
        guard !failed, t < tensors, element == .int8 || element == .int32, dims.count >= 1, dims.count <= 4,
              role == .constant || data.count == 0 else { failed = true; return -1 }
        let r = 32 + t * 32
        out[r] = element == .int8 ? 1 : 4; out[r + 1] = UInt8(dims.count); out[r + 2] = role.rawValue
        var n = Int(out[r])
        for k in 0..<dims.count { Bytes.w32(dims[k], out, r + 4 + k * 4) }
        guard NeuralGraph.tensorOK(Bytes.frozen(out), r) else { failed = true; return -1 }
        for k in 0..<dims.count { n *= Int(dims[k]) }
        let span = NeuralFormat.span(n)
        if role == .constant {
            guard data.count == n, constants + span <= NeuralFormat.maximumConstantBytes,
                  Bytes.fits(out.count, at: head + constants, length: span) else { failed = true; return -1 }
            Bytes.w32(UInt32(constants), out, r + 20)
            _ = Bytes.move(data, into: out, at: head + constants)
            Bytes.zero(Bytes.part(out, head + constants + n, span - n))
            constants += span
        } else {
            guard arena + span <= NeuralFormat.maximumArenaBytes else { failed = true; return -1 }
            Bytes.w32(UInt32(arena), out, r + 20)
            arena += span
        }
        t += 1
        return t - 1
    }

    @discardableResult
    public mutating func tensor(_ role: NeuralRole, _ element: TensorElement, _ d0: UInt32, _ d1: UInt32 = 0,
                                _ d2: UInt32 = 0, _ d3: UInt32 = 0, data: UnsafeRawBufferPointer = Bytes.empty) -> Int {
        var d = (d0, d1, d2, d3)
        let rank = d1 == 0 ? 1 : d2 == 0 ? 2 : d3 == 0 ? 3 : 4
        var me = self
        let r = withUnsafeBytes(of: &d) {
            me.tensor(role, element, UnsafeBufferPointer(start: $0.baseAddress!.assumingMemoryBound(to: UInt32.self), count: rank), data: data)
        }
        self = me
        return r
    }

    public mutating func operation(_ code: NeuralOpcode, out target: Int, _ a: Int, _ b: Int = 0xffff, _ c: Int = 0xffff,
                                   flags: UInt8 = 0, _ p0: Int32 = 0, _ p1: Int32 = 0, _ p2: Int32 = 0,
                                   _ p3: Int32 = 0, _ p4: Int32 = 0) {
        guard !failed, o < operations, (0...0xffff).contains(target), (0...0xffff).contains(a),
              (0...0xffff).contains(b), (0...0xffff).contains(c) else { failed = true; return }
        let r = 32 + (tensors + o) * 32
        var w = ByteWriter(Bytes.part(out, r, 32))
        w.u8(code.rawValue); w.u8(flags)
        w.u16(UInt16(target)); w.u16(UInt16(a)); w.u16(UInt16(b)); w.u16(UInt16(c)); w.u16(0)
        w.u32(UInt32(bitPattern: p0)); w.u32(UInt32(bitPattern: p1)); w.u32(UInt32(bitPattern: p2))
        w.u32(UInt32(bitPattern: p3)); w.u32(UInt32(bitPattern: p4))
        o += 1
    }

    public mutating func matmul(_ out: Int, _ a: Int, _ b: Int, bias: Int = 0xffff, transposed: Bool = false) {
        operation(.matmul, out: out, a, b, bias, flags: transposed ? NeuralFormat.transposed : 0)
    }
    public mutating func add(_ out: Int, _ a: Int, _ b: Int) { operation(.add, out: out, a, b) }
    public mutating func relu(_ out: Int, _ a: Int, limit: Int32 = 0) { operation(.relu, out: out, a, 0xffff, 0xffff, limit) }
    public mutating func requantize(_ out: Int, _ a: Int, multiplier: Int32, shift: Int32, zeroPoint: Int32 = 0,
                                    low: Int32 = -128, high: Int32 = 127) {
        operation(.requantize, out: out, a, 0xffff, 0xffff, multiplier, shift, zeroPoint, low, high)
    }
    public mutating func softmax(_ out: Int, _ a: Int, scale: Int32) { operation(.softmax, out: out, a, 0xffff, 0xffff, scale) }
    public mutating func argmax(_ out: Int, _ a: Int) { operation(.argmax, out: out, a) }
    public mutating func copy(_ out: Int, _ a: Int) { operation(.copy, out: out, a) }

    /// Seals the graph and returns its length, or nil if it is invalid.
    public func finish() -> Int? {
        guard !failed, t == tensors, o == operations else { return nil }
        let n = head + constants
        Bytes.w32(NeuralFormat.magic, out, 0); Bytes.w16(NeuralFormat.version, out, 4); Bytes.w16(32, out, 6)
        Bytes.w32(UInt32(n), out, 8); Bytes.w16(UInt16(tensors), out, 12); Bytes.w16(UInt16(operations), out, 14)
        Bytes.w32(UInt32(constants), out, 16); Bytes.w32(UInt32(arena), out, 20)
        Bytes.w32(Bytes.crc32(Bytes.part(Bytes.frozen(out), 32, n - 32)), out, 24)
        return NeuralGraph.check(Bytes.frozen(out, n)).error == .none ? n : nil
    }
}
