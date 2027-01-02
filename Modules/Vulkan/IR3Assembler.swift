import SwiftOSDriverCore

// Encoder for the Adreno 8xx shader instruction set. Registers are scalar
// indices: r1.z is 6. Every value is a full 32-bit register.

public enum IR3Type: UInt8 { case f32 = 1, u32 = 3, s32 = 5 }

public enum IR3Compare: UInt8 { case lt, le, gt, ge, eq, ne }

public enum IR3ALU: UInt8 {
    case addF = 0, minF, maxF, mulF, signF, cmpF, absnegF, cmpvF
    case floorF = 9, ceilF, roundEvenF, roundAwayF, truncF
    case addU = 16, addS, subU, subS, cmpU, cmpS, minU, minS, maxU, maxS, absnegS
    case and = 28, or, not, xor
    case cmpvU = 33, cmpvS
    case mulU24 = 48, mulS24, mulLow, bitReverse, clzS, clz, shl, shr, ashr
    case countBits = 61
}

public enum IR3ALU3: UInt8 { case madShiftMix16 = 3, madU24, madS24, madF = 7, select = 9 }

public enum IR3SFU: UInt8 { case rcp, rsq, log2, exp2, sin, cos, sqrt }

public enum IR3Texture: UInt8 { case fetchLod = 1, sample = 3, sampleBias, sampleLod, size = 10, dfdx = 14, dfdy }

public enum IR3Atomic: UInt8 { case add = 16, sub, exchange, increment, decrement, compareExchange, min, max, and, or, xor }

/// Source operand of an arithmetic instruction.
public struct IR3Source: Equatable {
    public var bits: UInt16
    public static func r(_ i: Int) -> IR3Source { IR3Source(bits: UInt16(truncatingIfNeeded: i & 0xff)) }
    /// Small signed integer, -512...511.
    public static func i(_ v: Int) -> IR3Source { IR3Source(bits: 0x2000 | UInt16(truncatingIfNeeded: v & 0x7ff)) }
    public static func fits(_ v: Int) -> Bool { v >= -512 && v <= 511 }
    /// Float constants the hardware holds: 0, 0.5, 1, 2, 4.
    public static func f(_ bits: UInt32) -> IR3Source? {
        switch bits {
        case 0: return IR3Source(bits: 0x2800)
        case 0x3f00_0000: return IR3Source(bits: 0x2801)
        case 0x3f80_0000: return IR3Source(bits: 0x2802)
        case 0x4000_0000: return IR3Source(bits: 0x2803)
        case 0x4080_0000: return IR3Source(bits: 0x280b)
        default: return nil
        }
    }
    public var negated: IR3Source { IR3Source(bits: bits ^ 0x4000) }
    public var absolute: IR3Source { IR3Source(bits: bits | 0x8000) }
    var register: Int? { bits & 0x3800 == 0 ? Int(bits & 0xff) : nil }
}

/// A position in the program that branches can target.
public struct IR3Label {
    var position: Int32 = -1
    /// Latest unresolved branch to this label, chained through the code.
    var pending: Int32 = -1
    /// Earliest instruction after which lanes may wait at this label.
    var opened: Int32 = -1
    public init() {}
}

struct IR3Mask {
    var a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0, d: UInt64 = 0
    var isEmpty: Bool { a | b | c | d == 0 }
    mutating func insert(_ r: Int, _ n: Int = 1) {
        var k = r
        while k < r + n && k < 256 {
            let bit = UInt64(1) << UInt64(k & 63)
            switch k >> 6 { case 0: a |= bit; case 1: b |= bit; case 2: c |= bit; default: d |= bit }
            k += 1
        }
    }
    func has(_ r: Int, _ n: Int = 1) -> Bool {
        if isEmpty { return false }
        var k = r
        while k < r + n && k < 256 {
            let w: UInt64
            switch k >> 6 { case 0: w = a; case 1: w = b; case 2: w = c; default: w = d }
            if w & (UInt64(1) << UInt64(k & 63)) != 0 { return true }
            k += 1
        }
        return false
    }
}

/// Builds a shader program and inserts the delays and synchronization the
/// pipeline needs. Failure is sticky in `ok`.
public struct IR3Assembler {
    public static let predicate = 0xf8
    public static let none = 0xfc
    public static let shared = 0xc0
    public static let registerLimit = 192

    let code: UnsafeMutableBufferPointer<UInt64>
    let labels: UnsafeMutableBufferPointer<IR3Label>
    public private(set) var count = 0
    public private(set) var ok = true
    public private(set) var labelCount = 0
    /// One past the highest scalar register touched.
    public private(set) var registersUsed = 0
    public private(set) var branchStack = 0

    static let sy: UInt64 = 1 << 60, jp: UInt64 = 1 << 59, ss: UInt64 = 1 << 44

    // Recently written registers and the cycle they were written in.
    var recent: InlineArray<8, UInt32> = .init(repeating: 0xffff_ffff)
    var cycle = 16
    var shortWait = IR3Mask(), longWait = IR3Mask()
    var shortHold = IR3Mask(), longHold = IR3Mask()
    var joinNext = false
    var lastInput = -1
    var branched = false

    public init(code: UnsafeMutableBufferPointer<UInt64>, labels: UnsafeMutableBufferPointer<IR3Label>) {
        self.code = code
        self.labels = labels
    }

    public var words: UnsafeBufferPointer<UInt64> { UnsafeBufferPointer(start: code.baseAddress, count: count) }
    /// Vector registers the program occupies.
    public var footprint: Int { max(1, (registersUsed + 3) / 4) }
    /// Program length in 128-byte units.
    public var units: Int { (count + 15) / 16 }

    public mutating func fail() { ok = false }

    public mutating func reserve(_ r: Int, _ n: Int = 1) {
        if r < Self.registerLimit { registersUsed = max(registersUsed, r + n) }
    }

    // MARK: Hazards

    private mutating func emit(_ w: UInt64) {
        guard ok, count < code.count else { ok = false; return }
        code[count] = joinNext ? w | Self.jp : w
        joinNext = false
        count += 1
        cycle += 1
    }

    public mutating func nop(_ n: Int = 1) {
        var left = n
        while left > 0 {
            let k = min(left, 6)
            emit(UInt64(k - 1) << 40)
            cycle += k - 1
            left -= k
        }
    }

    private func age(_ r: Int, _ n: Int) -> Int {
        var best = 16
        var i = 0
        while i < 8 {
            let e = recent[i]
            let q = Int(e & 0xff)
            if e != 0xffff_ffff && q >= r && q < r + n { best = min(best, cycle - Int(e >> 8)) }
            i += 1
        }
        return best
    }

    private mutating func wrote(_ r: Int) {
        reserve(r)
        recent[cycle & 7] = UInt32(truncatingIfNeeded: cycle) << 8 | UInt32(r & 0xff)
    }

    private mutating func delay(_ r: Int, _ n: Int, _ need: Int) {
        reserve(r, n)
        let have = age(r, n) - 1
        if have < need { nop(need - have) }
    }

    private func waits(_ r: Int, _ n: Int) -> UInt64 {
        (shortWait.has(r, n) ? Self.ss : 0) | (longWait.has(r, n) ? Self.sy : 0)
    }

    private func holds(_ r: Int, _ n: Int, _ flags: UInt64) -> UInt64 {
        if shortHold.has(r, n) { return Self.ss }
        if flags & Self.sy == 0 && longHold.has(r, n) { return Self.ss }
        return 0
    }

    private mutating func apply(_ flags: UInt64) {
        if flags & Self.ss != 0 { shortWait = IR3Mask(); shortHold = IR3Mask(); longHold = IR3Mask() }
        if flags & Self.sy != 0 { longWait = IR3Mask(); longHold = IR3Mask() }
    }

    /// Emits an instruction that may carry both sync flags.
    private mutating func synced(_ w: UInt64, _ flags: UInt64) {
        apply(flags)
        emit(w | flags)
    }

    /// Emits a texture or memory instruction, which has no short sync bit.
    private mutating func syncedLong(_ w: UInt64, _ flags: UInt64) {
        if flags & Self.ss != 0 { synced(0, Self.ss) }
        synced(w, flags & Self.sy)
    }

    /// Settles everything in flight, as control flow boundaries require.
    public mutating func settle() {
        var flags: UInt64 = 0
        if !shortWait.isEmpty || !shortHold.isEmpty { flags |= Self.ss }
        if !longWait.isEmpty || !longHold.isEmpty { flags |= Self.sy }
        if flags != 0 { synced(0, flags) }
        var newest = 16
        var i = 0
        while i < 8 {
            if recent[i] != 0xffff_ffff { newest = min(newest, cycle - Int(recent[i] >> 8)) }
            recent[i] = 0xffff_ffff
            i += 1
        }
        if newest - 1 < 6 { nop(7 - newest) }
    }

    // MARK: Moves

    private func moveWord(_ d: Int, _ s: UInt32, kind: UInt64, from: IR3Type, to: IR3Type) -> UInt64 {
        1 << 61 | kind << 53 | UInt64(from.rawValue) << 50 | UInt64(to.rawValue) << 46 | UInt64(d & 0xff) << 32 | UInt64(s)
    }

    public mutating func move(_ d: Int, _ s: Int, from: IR3Type = .u32, to: IR3Type = .u32) {
        if d == s && from == to { return }
        delay(s, 1, 3)
        var f = waits(s, 1) | waits(d, 1)
        f |= holds(d, 1, f)
        synced(moveWord(d, UInt32(s & 0xff), kind: 0, from: from, to: to), f)
        wrote(d)
    }

    public mutating func immediate(_ d: Int, _ v: UInt32) {
        var f = waits(d, 1)
        f |= holds(d, 1, f)
        synced(moveWord(d, v, kind: 2, from: .u32, to: .u32), f)
        wrote(d)
    }

    public mutating func immediate(_ d: Int, float v: Float) { immediate(d, v.bitPattern) }

    // MARK: Arithmetic

    private mutating func alu(_ op: UInt64, _ d: Int, _ a: IR3Source, _ b: IR3Source?, extra: UInt64 = 0) {
        var f = waits(d, 1)
        if let r = a.register { delay(r, 1, 3); f |= waits(r, 1) }
        if let r = b?.register { delay(r, 1, 3); f |= waits(r, 1) }
        f |= holds(d, 1, f)
        let w = 2 << 61 | op << 53 | 1 << 52 | UInt64(d & 0xff) << 32 | UInt64(a.bits) | UInt64(b?.bits ?? 0) << 16
        synced(w | extra, f)
        wrote(d)
    }

    public mutating func unary(_ op: IR3ALU, _ d: Int, _ a: IR3Source, saturate: Bool = false) {
        alu(UInt64(op.rawValue), d, a, nil, extra: saturate ? 1 << 42 : 0)
    }

    public mutating func binary(_ op: IR3ALU, _ d: Int, _ a: IR3Source, _ b: IR3Source, saturate: Bool = false) {
        alu(UInt64(op.rawValue), d, a, b, extra: saturate ? 1 << 42 : 0)
    }

    /// Writes 1 or 0 to `d`, or sets the predicate when `d` is `predicate`.
    public mutating func compare(_ type: IR3Type, _ c: IR3Compare, _ d: Int, _ a: IR3Source, _ b: IR3Source) {
        let op: IR3ALU = type == .f32 ? .cmpF : type == .s32 ? .cmpS : .cmpU
        alu(UInt64(op.rawValue), d, a, b, extra: UInt64(c.rawValue) << 48)
    }

    /// Reads one component of a fragment input.
    public mutating func input(_ d: Int, slot: Int, barycentric: Int, flat: Bool = false) {
        guard slot >= 0 && slot < 128 else { fail(); return }
        let b = flat ? IR3Source.i(slot) : .r(barycentric)
        if !flat { reserve(barycentric, 2) }
        alu(57, d, .i(slot), b, extra: flat ? 1 << 50 : 0)
        lastInput = count - 1
    }

    public mutating func ternary(_ op: IR3ALU3, _ d: Int, _ a: Int, _ b: Int, _ c: Int, saturate: Bool = false) {
        delay(a, 1, 3); delay(b, 1, 3); delay(c, 1, 3)
        var f = waits(a, 1) | waits(b, 1) | waits(c, 1) | waits(d, 1)
        f |= holds(d, 1, f)
        var w: UInt64 = 3 << 61 | UInt64(op.rawValue) << 55 | UInt64(b & 0xff) << 47 | UInt64(d & 0xff) << 32
        w |= UInt64(a & 0xff) | UInt64(c & 0xff) << 16
        if saturate { w |= 1 << 42 }
        synced(w, f)
        wrote(d)
    }

    public mutating func select(_ d: Int, _ condition: Int, _ yes: Int, _ no: Int) {
        ternary(.select, d, yes, condition, no)
    }

    /// Full 32-bit product. `d` may alias either source.
    public mutating func multiply(_ d: Int, _ a: Int, _ b: Int, scratch t: Int) {
        binary(.mulLow, t, .r(a), .r(b))
        ternary(.madShiftMix16, t, a, b, t)
        ternary(.madShiftMix16, d, b, a, t)
    }

    public mutating func special(_ op: IR3SFU, _ d: Int, _ a: Int) {
        delay(a, 1, 6)
        var f = waits(a, 1) | waits(d, 1)
        f |= holds(d, 1, f)
        synced(4 << 61 | UInt64(op.rawValue) << 53 | 1 << 52 | UInt64(d & 0xff) << 32 | UInt64(a & 0xff), f)
        reserve(d)
        shortWait.insert(d)
        shortHold.insert(a)
    }

    // MARK: Memory

    /// Loads `n` words from uniform block `block`. `index` counts 16-byte
    /// vectors and `component` picks the first word inside that vector.
    public mutating func uniform(_ d: Int, block: Int = 0, index: Int, component: Int = 0, count n: Int) {
        guard index >= 0 && index < 256 else { fail(); return }
        uniformLoad(d, block, UInt64(index), direct: true, component, n)
    }

    public mutating func uniform(_ d: Int, block: Int = 0, indexRegister r: Int, component: Int = 0, count n: Int) {
        delay(r, 1, 6)
        uniformLoad(d, block, UInt64(r & 0xff), direct: false, component, n)
    }

    private mutating func uniformLoad(_ d: Int, _ block: Int, _ index: UInt64, direct: Bool, _ c: Int, _ n: Int) {
        guard n >= 1, c >= 0, c + n <= 4, block >= 0 && block < 256 else { fail(); return }
        var f = waits(d, n)
        if !direct { f |= waits(Int(index), 1) }
        f |= holds(d, n, f)
        var w: UInt64 = 0xc026_0000_0067_8000
        w |= UInt64(c) << 9 | UInt64(n - 1) << 12 | index << 24 | UInt64(d & 0xff) << 32 | UInt64(block) << 41
        if direct { w |= 1 << 23 }
        syncedLong(w, f)
        reserve(d, n)
        longWait.insert(d, n)
        if !direct { longHold.insert(Int(index)) }
    }

    /// Loads `n` words at the 64-bit address in `base` plus `offset` bytes.
    public mutating func load(_ d: Int, base: Int, offset: Int, count n: Int = 1) {
        guard n >= 1 && n <= 4, offset >= 0 && offset < 4096 else { fail(); return }
        delay(base, 2, 6)
        var f = waits(base, 2) | waits(d, n)
        f |= holds(d, n, f)
        let w: UInt64 = 0xc006_0000_0080_0001 | UInt64(offset) << 1 | UInt64(base & 0xff) << 14 | UInt64(n) << 24 | UInt64(d & 0xff) << 32
        syncedLong(w, f)
        reserve(d, n)
        longWait.insert(d, n)
        longHold.insert(base, 2)
    }

    /// Loads at `base` + the byte offset in `index` + `offset` (< 256).
    public mutating func load(_ d: Int, base: Int, index: Int, offset: Int = 0, count n: Int = 1) {
        guard n >= 1 && n <= 4, offset >= 0 && offset < 256 else { fail(); return }
        delay(base, 2, 6); delay(index, 1, 6)
        var f = waits(base, 2) | waits(index, 1) | waits(d, n)
        f |= holds(d, n, f)
        var w: UInt64 = 0xc006_0000_00c0_0001 | UInt64(index & 0xff) << 1 | UInt64(base & 0xff) << 14
        w |= UInt64(n) << 24 | UInt64(d & 0xff) << 32 | UInt64(offset) << 41
        syncedLong(w, f)
        reserve(d, n)
        longWait.insert(d, n)
        longHold.insert(base, 2); longHold.insert(index)
    }

    public mutating func store(_ s: Int, base: Int, offset: Int, count n: Int = 1) {
        guard n >= 1 && n <= 4, offset >= 0 && offset < 4096 else { fail(); return }
        delay(base, 2, 6); delay(s, n, 6)
        let f = waits(base, 2) | waits(s, n)
        var w: UInt64 = 0xc0c6_0100_0080_0000 | UInt64(s & 0xff) << 1 | UInt64(offset >> 8) << 9
        w |= UInt64(n) << 24 | UInt64(offset & 0xff) << 32 | UInt64(base & 0xff) << 41
        syncedLong(w, f)
        shortHold.insert(base, 2); shortHold.insert(s, n)
    }

    public mutating func store(_ s: Int, base: Int, index: Int, offset: Int = 0, count n: Int = 1) {
        guard n >= 1 && n <= 4, offset >= 0 && offset < 256 else { fail(); return }
        delay(base, 2, 6); delay(index, 1, 6); delay(s, n, 6)
        let f = waits(base, 2) | waits(index, 1) | waits(s, n)
        var w: UInt64 = 0xc0d6_0100_0080_0000 | UInt64(s & 0xff) << 1 | UInt64(offset) << 14
        w |= UInt64(n) << 24 | UInt64(index & 0xff) << 32 | UInt64(base & 0xff) << 41
        syncedLong(w, f)
        shortHold.insert(base, 2); shortHold.insert(index); shortHold.insert(s, n)
    }

    /// Atomic read-modify-write; `d` receives the old value. For
    /// `compareExchange`, `s` holds the new value followed by the comparand.
    public mutating func atomic(_ op: IR3Atomic, _ d: Int, base: Int, _ s: Int, signed: Bool = false) {
        let n = op == .compareExchange ? 2 : 1
        delay(base, 2, 6); delay(s, n, 6)
        var f = waits(base, 2) | waits(s, n) | waits(d, 1)
        f |= holds(d, 1, f)
        var w: UInt64 = 0xc010_0000_0000_0001 | UInt64(op.rawValue) << 54 | UInt64((signed ? IR3Type.s32 : .u32).rawValue) << 49
        w |= UInt64(base & 0xff) << 14 | UInt64(s & 0xff) << 24 | UInt64(d & 0xff) << 32
        syncedLong(w, f)
        reserve(d)
        longWait.insert(d)
        longHold.insert(base, 2); longHold.insert(s, n)
    }

    /// Orders global memory accesses and, with `wait`, holds every lane of
    /// the workgroup until all arrive.
    public mutating func barrier(wait: Bool = true) {
        settle()
        synced(0xe0fa_0000_0000_0000, Self.ss | Self.sy)
        if wait { synced(0xe042_0000_0000_0000, Self.ss | Self.sy) }
        synced(0, Self.ss | Self.sy)
    }

    // MARK: Textures

    /// Texture access through descriptors in bindless table 0. Coordinates
    /// start at `coordinate`; `extra` holds the level of detail or bias.
    public mutating func texture(_ op: IR3Texture, _ d: Int, coordinate: Int, extra: Int = 0,
                                 texture t: Int = 0, sampler s: Int = 0, components n: Int = 4, type: IR3Type = .f32) {
        guard t >= 0 && t < 16 && s >= 0 && s < 16 && n >= 1 && n <= 4 else { fail(); return }
        let derivative = op == .dfdx || op == .dfdy
        let width = derivative || op == .size ? 1 : 2
        let second = op == .fetchLod || op == .sampleBias || op == .sampleLod
        delay(coordinate, width, 6)
        var f = waits(coordinate, width) | waits(d, n)
        if second { delay(extra, 1, 6); f |= waits(extra, 1) }
        f |= holds(d, n, f)
        var w: UInt64 = 5 << 61 | UInt64(op.rawValue) << 54 | UInt64(type.rawValue) << 44
        w |= UInt64((1 << n) - 1) << 40 | UInt64(d & 0xff) << 32 | 1 | UInt64(coordinate & 0xff) << 1
        if second { w |= UInt64(extra & 0xff) << 9 }
        if !derivative { w |= 1 << 51 | 6 << 29 | UInt64(op == .size ? 0 : s) << 21 | UInt64(t) << 25 }
        syncedLong(w, f)
        reserve(d, n)
        longWait.insert(d, n)
        longHold.insert(coordinate, width)
        if second { longHold.insert(extra) }
    }

    // MARK: Control flow

    public mutating func label() -> Int {
        guard labelCount < labels.count else { fail(); return 0 }
        labels[labelCount] = IR3Label()
        labelCount += 1
        return labelCount - 1
    }

    public mutating func bind(_ l: Int) {
        guard ok, l < labelCount, labels[l].position < 0 else { fail(); return }
        settle()
        labels[l].position = Int32(count)
        var at = Int(labels[l].pending)
        while at >= 0 {
            let next = Int(code[at] & 0xffff_ffff)
            code[at] = code[at] & ~0xffff_ffff | UInt64(count - at)
            at = next - 1
        }
        labels[l].pending = -1
    }

    private mutating func transfer(_ w: UInt64, _ l: Int) {
        guard ok, l < labelCount else { fail(); return }
        settle()
        branched = true
        if labels[l].position >= 0 {
            emit(w | UInt64(UInt32(bitPattern: Int32(labels[l].position) - Int32(count))))
        } else {
            emit(w | UInt64(labels[l].pending + 1))
            labels[l].pending = Int32(count - 1)
        }
    }

    public mutating func jump(_ l: Int) { transfer(2 << 55, l) }

    /// Branches when the predicate is set, or clear with `inverted`.
    public mutating func branch(_ l: Int, inverted: Bool = false) {
        transfer(1 << 55 | (inverted ? 1 << 52 : 0), l)
    }

    /// Discards the fragment when the predicate is set.
    public mutating func kill(inverted: Bool = false) {
        delay(Self.predicate, 1, 6)
        emit(5 << 55 | (inverted ? 1 << 52 : 0))
    }

    // MARK: Finishing

    private func target(_ i: Int) -> Int? {
        let w = code[i]
        guard w >> 61 == 0 else { return nil }
        let op = (w >> 55) & 0xf
        guard op == 1 || op == 2 else { return nil }
        return i + Int(Int32(bitPattern: UInt32(truncatingIfNeeded: w)))
    }

    private func open(_ join: Int, from: Int) {
        code[join] |= Self.jp
        var l = 0
        while l < labelCount {
            if Int(labels[l].position) == join {
                if labels[l].opened < 0 || from < Int(labels[l].opened) { labels[l].opened = Int32(from) }
                return
            }
            l += 1
        }
    }

    /// Marks where diverged lanes meet again and sizes the stack that
    /// tracks them. Every forward target counts, which covers any layout.
    private mutating func reconverge() {
        guard branched else { return }
        var i = 0
        while i < count {
            if let t = target(i) {
                guard t >= 0 && t < count else { fail(); return }
                if t > i { open(t, from: i) } else if (code[i] >> 55) & 0xf == 1 { open(i + 1, from: i) }
            }
            i += 1
        }
        // A loop carries the join point of its exit around the whole body.
        var changed = true
        while changed {
            changed = false
            i = 0
            while i < count {
                if let t = target(i), t <= i {
                    var l = 0
                    while l < labelCount {
                        let o = Int(labels[l].opened)
                        if o >= t && o <= i && Int(labels[l].position) > i + 1 && t - 1 < o {
                            labels[l].opened = Int32(max(t - 1, 0))
                            if t > 0 || o > 0 { changed = true }
                        }
                        l += 1
                    }
                }
                i += 1
            }
        }
        var depth = 0
        var l = 0
        while l < labelCount {
            let at = Int(labels[l].opened)
            if at >= 0 {
                var live = 0, k = 0
                while k < labelCount {
                    let o = Int(labels[k].opened)
                    if o >= 0 && o <= at && Int(labels[k].position) > at { live += 1 }
                    k += 1
                }
                depth = max(depth, live)
            }
            l += 1
        }
        if depth > 62 { fail(); return }
        branchStack = (depth + 3) & ~1
    }

    /// Ends the program and pads it to whole 128-byte units.
    public mutating func finish() -> Bool {
        settle()
        emit(6 << 55)
        guard ok else { return false }
        var l = 0
        while l < labelCount { if labels[l].pending >= 0 { fail(); return false }; l += 1 }
        if lastInput >= 0 { code[lastInput] |= 1 << 47 }
        reconverge()
        let padded = (count + 4 + 15) & ~15
        guard padded <= code.count else { fail(); return false }
        var i = count
        while i < padded { code[i] = 0; i += 1 }
        return ok
    }

    /// Bytes to reserve for a finished program.
    public var paddedBytes: Int { ((count + 4 + 15) & ~15) * 8 }
}
