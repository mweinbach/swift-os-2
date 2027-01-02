import SwiftOSDriverCore

/// Everything the compiler knows about one SPIR-V id. All-zero is the
/// empty state, so optional fields are stored plus one.
struct SPIRVId {
    var op: UInt16 = 0
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var at: Int32 = 0
    /// Result type, element type, or pointee.
    var type: Int32 = 0
    /// Types: component, column or element count. Values: scalar count.
    var count: Int32 = 0
    /// Types: flattened scalars. Values: first register or constant.
    var base: Int32 = 0
    var lastUse: Int32 = 0
    var uses: Int32 = 0
    var location: Int32 = 0
    var builtin: Int32 = 0
    var set: Int32 = 0
    var binding: Int32 = 0
    var stride: Int32 = 0
    var label: Int32 = 0
    /// Pointers.
    var space: UInt8 = 0
    var root: Int32 = 0
    var index: Int32 = 0
    var indexScale: Int32 = 0
    var span: Int32 = 0
    var matrixStride: Int32 = 0
    var slot: Int32 = 0
    var sampler: Int32 = 0
}

struct SPIRVMember {
    var owner: Int32 = 0
    var member: Int32 = 0
    var offset: Int32 = -1
    var matrixStride: Int32 = 0
    var location: Int32 = -1
    var builtin: Int32 = -1
    var flags: UInt8 = 0
}

enum SPIRVKind {
    static let none: UInt8 = 0, constant: UInt8 = 1, value: UInt8 = 2, alias: UInt8 = 3, pointer: UInt8 = 4, image: UInt8 = 5
}

enum SPIRVSpace {
    static let registers: UInt8 = 0, push: UInt8 = 1, buffer: UInt8 = 2, image: UInt8 = 3, ignored: UInt8 = 4
}

enum SPIRVFlag {
    static let flat: UInt8 = 1, linear: UInt8 = 2, bufferBlock: UInt8 = 4, rowMajor: UInt8 = 8, owned: UInt8 = 16, immutable: UInt8 = 32, written: UInt8 = 64
}

/// Compiles one SPIR-V entry point to IR3 machine code.
public enum SPIRVCompiler {
    /// Scratch memory a module needs.
    public static func scratchBytes(_ module: UnsafeRawBufferPointer) -> Int {
        guard module.count >= 20 else { return 0 }
        let bound = min(Int(Bytes.r32(module, 12)), 1 << 16)
        let order = SPIRVOrder.bytes(module, bound: bound, blocks: SPIRVOrder.blocks(module) ?? 0)
        return bound * (MemoryLayout<SPIRVId>.stride + 8) + module.count * 2 + order + (192 << 10)
    }

    /// Compiles into `code`. `resources` accumulates the bindings of all
    /// stages of a pipeline. A vertex shader given `linkage` produces the
    /// varyings that fragment shader reads.
    public static func compile(
        _ module: UnsafeRawBufferPointer, stage: ShaderStage, linkage: ShaderLinkage? = nil,
        resources: inout ShaderResources, code: UnsafeMutableBufferPointer<UInt64>, scratch: UnsafeMutableRawBufferPointer,
        diagnostic: inout ShaderDiagnostic
    ) -> (info: ShaderInfo, program: AdrenoProgram)? {
        diagnostic = ShaderDiagnostic()
        guard module.count >= 20, module.count % 4 == 0, Bytes.r32(module, 0) == 0x0723_0203 else {
            diagnostic.error = .malformed
            return nil
        }
        let bound = Int(Bytes.r32(module, 12))
        guard bound > 0, bound <= 1 << 16 else { diagnostic.error = .tooLarge; return nil }
        var arena = StorageArena(scratch)
        let ordered = SPIRVOrder.layout(module, bound: bound, arena: &arena)
        var c = SPIRVContext(ordered, bound: bound, code: code, arena: &arena)
        guard !arena.exhausted else { diagnostic.error = .tooLarge; return nil }
        c.info.stage = stage
        c.resources = resources
        if let l = linkage { c.linkage = l; c.linked = true }
        c.run()
        if c.diagnostic.error == .none {
            if !c.a.finish() { c.fail(.tooLarge) }
        }
        diagnostic = c.diagnostic
        guard diagnostic.error == .none else { return nil }
        resources = c.resources
        c.info.instructions = c.a.count
        return (c.info, AdrenoProgram(address: 0, c.a, textures: c.info.usesTextures))
    }
}

struct SPIRVContext {
    let words: UnsafeRawBufferPointer
    let length: Int
    let bound: Int
    let ids: UnsafeMutableBufferPointer<SPIRVId>
    var members: FixedList<SPIRVMember>
    let pool: UnsafeMutableBufferPointer<UInt32>
    var poolUsed = 0
    var live: FixedList<Int32>
    var temps: FixedList<UInt32>
    var a: IR3Assembler
    var used = InlineArray<3, UInt64>(repeating: 0)
    var info = ShaderInfo()
    var resources = ShaderResources()
    var linkage = ShaderLinkage()
    var linked = false
    var diagnostic = ShaderDiagnostic()

    var pc = 5
    var op = 0
    var len = 0
    var entry = 0
    var glsl = 0
    var bodyStart = 0
    var depth = 0
    var block = 0
    var exitLabel = 0
    var programEnd = 0
    var fused = 0
    var result = 0
    var resultCount = 0
    var functionEnd = 0
    var functionStart = 0
    var cacheBits = InlineArray<8, UInt32>(repeating: 0)
    var cacheRegs = InlineArray<8, UInt8>(repeating: 0)
    var cached = 0
    /// Registers holding each buffer's address.
    var bases = InlineArray<8, UInt8>(repeating: 0)

    init(_ module: UnsafeRawBufferPointer, bound: Int, code: UnsafeMutableBufferPointer<UInt64>, arena: inout StorageArena) {
        words = module
        length = module.count / 4
        self.bound = bound
        ids = arena.table(SPIRVId.self, bound)
        members = FixedList(arena.table(SPIRVMember.self, 512))
        pool = arena.table(UInt32.self, max(length * 2, 1024))
        live = FixedList(arena.table(Int32.self, 256))
        temps = FixedList(arena.table(UInt32.self, 128))
        a = IR3Assembler(code: code, labels: arena.table(IR3Label.self, 8192))
    }

    // MARK: Words

    var ok: Bool { diagnostic.error == .none }

    mutating func fail(_ e: ShaderError) {
        guard ok else { return }
        diagnostic.error = e
        diagnostic.opcode = UInt32(op)
        diagnostic.offset = UInt32(pc)
    }

    func word(_ i: Int) -> UInt32 { i >= 0 && i < length ? Bytes.r32(words, i * 4) : 0 }
    func w(_ i: Int) -> Int { i < len ? Int(word(pc + i)) : 0 }
    func lit(_ i: Int) -> UInt32 { i < len ? word(pc + i) : 0 }
    /// Operand `i` as an id; out-of-range ids become 0.
    func id(_ i: Int) -> Int { let v = w(i); return v < bound ? v : 0 }

    mutating func seek(_ p: Int) -> Bool {
        pc = p
        guard p < length else { return false }
        let h = word(p)
        op = Int(h & 0xffff)
        len = Int(h >> 16)
        if len == 0 || p + len > length { fail(.malformed); return false }
        return true
    }

    // MARK: Registers

    func isUsed(_ r: Int) -> Bool { used[r >> 6] & (1 << UInt64(r & 63)) != 0 }
    mutating func mark(_ r: Int, _ n: Int, _ on: Bool) {
        var i = r
        while i < r + n && i < 192 {
            if on { used[i >> 6] |= 1 << UInt64(i & 63) } else { used[i >> 6] &= ~(1 << UInt64(i & 63)) }
            i += 1
        }
    }

    mutating func allocate(_ n: Int) -> Int {
        if n == 0 { return 0 }
        var r = 0, run = 0
        while r < 192 {
            run = isUsed(r) ? 0 : run + 1
            if run == n { mark(r - n + 1, n, true); return r - n + 1 }
            r += 1
        }
        fail(.outOfRegisters)
        return 0
    }

    mutating func temp(_ n: Int = 1) -> Int {
        let r = allocate(n)
        if !temps.append(UInt32(r | n << 8)) { fail(.outOfRegisters) }
        return r
    }

    mutating func releaseTemps() {
        var i = 0
        while i < temps.count { mark(Int(temps[i] & 0xff), Int(temps[i] >> 8), false); i += 1 }
        temps.removeAll()
        cached = 0
    }

    mutating func releaseDead() {
        var i = 0
        while i < live.count {
            let v = Int(live[i])
            let at = Int(ids[v].at)
            if at > functionStart && at < functionEnd && Int(ids[v].lastUse) <= pc {
                release(v)
                live.swapRemove(i)
            } else { i += 1 }
        }
    }

    mutating func release(_ v: Int) {
        mark(Int(ids[v].kind == SPIRVKind.pointer ? ids[v].span : ids[v].base), Int(ids[v].count), false)
        ids[v].kind = SPIRVKind.none
    }

    /// Allocates the result of the current instruction.
    mutating func define() -> Int { define(id(2), type: id(1)) }

    mutating func define(_ v: Int, type: Int) -> Int {
        let n = size(type)
        let r = allocate(n)
        own(v, type: type, at: r, count: n)
        return r
    }

    mutating func own(_ v: Int, type: Int, at r: Int, count n: Int) {
        ids[v].kind = SPIRVKind.value
        ids[v].type = Int32(type)
        ids[v].base = Int32(r)
        ids[v].count = Int32(n)
        if !live.append(Int32(v)) { fail(.outOfRegisters) }
    }

    mutating func alias(_ v: Int, type: Int, at r: Int) {
        ids[v].kind = SPIRVKind.alias
        ids[v].type = Int32(type)
        ids[v].base = Int32(r)
        ids[v].count = Int32(size(type))
    }

    // MARK: Types

    func size(_ t: Int) -> Int { Int(ids[t].base) }
    func elem(_ t: Int) -> Int { Int(ids[t].type) }
    func typeOf(_ v: Int) -> Int { Int(ids[v].type) }

    func scalar(_ t: Int) -> Int {
        var t = t, n = 0
        while n < 8 {
            switch ids[t].op {
            case 23, 24, 28, 29, 32: t = elem(t)
            case 30: t = memberType(t, 0)
            default: return t
            }
            n += 1
        }
        return t
    }
    func isFloat(_ t: Int) -> Bool { ids[scalar(t)].op == 22 }
    func isBool(_ t: Int) -> Bool { ids[scalar(t)].op == 20 }
    func isSigned(_ t: Int) -> Bool { let s = scalar(t); return ids[s].op == 21 && ids[s].flags & 1 != 0 }
    func machineType(_ t: Int) -> IR3Type { isFloat(t) ? .f32 : isSigned(t) ? .s32 : .u32 }

    func memberType(_ t: Int, _ i: Int) -> Int {
        guard i >= 0 && i < Int(ids[t].count) else { return 0 }
        let m = Int(word(Int(ids[t].at) + 2 + i))
        return m < bound ? m : 0
    }

    func member(_ t: Int, _ i: Int) -> SPIRVMember {
        var k = 0
        while k < members.count {
            if Int(members[k].owner) == t && Int(members[k].member) == i { return members[k] }
            k += 1
        }
        return SPIRVMember()
    }

    /// Element type and flattened offset of child `i`.
    func child(_ t: Int, _ i: Int) -> (type: Int, offset: Int) {
        switch ids[t].op {
        case 30:
            var o = 0, k = 0
            while k < i && k < Int(ids[t].count) { o += size(memberType(t, k)); k += 1 }
            return (memberType(t, i), o)
        case 23, 24, 28, 29:
            let e = elem(t)
            return (e, i * size(e))
        default: return (0, 0)
        }
    }

    // MARK: Operands

    func isConstant(_ v: Int) -> Bool { ids[v].kind == SPIRVKind.constant }
    func constant(_ v: Int, _ c: Int = 0) -> UInt32 {
        let i = Int(ids[v].base) + min(c, max(Int(ids[v].count) - 1, 0))
        return i < pool.count ? pool[i] : 0
    }
    func count(_ v: Int) -> Int { Int(ids[v].count) }

    mutating func materialize(_ bits: UInt32) -> Int {
        var i = 0
        while i < cached {
            if cacheBits[i] == bits { return Int(cacheRegs[i]) }
            i += 1
        }
        let r = temp()
        a.immediate(r, bits)
        if cached < 8 { cacheBits[cached] = bits; cacheRegs[cached] = UInt8(r); cached += 1 }
        return r
    }

    mutating func imm(_ v: Int) -> IR3Source { IR3Source.fits(v) ? .i(v) : .r(materialize(UInt32(truncatingIfNeeded: v))) }
    mutating func float(_ v: Float) -> IR3Source { IR3Source.f(v.bitPattern) ?? .r(materialize(v.bitPattern)) }
    mutating func floatReg(_ v: Float) -> Int { materialize(v.bitPattern) }

    func bits(_ v: Int, _ c: Int, float: Bool) -> IR3Source? {
        let b = constant(v, c)
        return float ? IR3Source.f(b) : IR3Source.fits(Int(Int32(bitPattern: b))) ? .i(Int(Int32(bitPattern: b))) : nil
    }

    /// Component `c` as an operand, broadcasting scalars.
    mutating func src(_ v: Int, _ c: Int = 0) -> IR3Source {
        let k = min(c, max(count(v) - 1, 0))
        switch ids[v].kind {
        case SPIRVKind.constant: return bits(v, k, float: isFloat(typeOf(v))) ?? .r(materialize(constant(v, k)))
        case SPIRVKind.value, SPIRVKind.alias: return .r(Int(ids[v].base) + k)
        default: fail(.unsupported); return .r(0)
        }
    }

    mutating func reg(_ v: Int, _ c: Int = 0) -> Int {
        let k = min(c, max(count(v) - 1, 0))
        switch ids[v].kind {
        case SPIRVKind.constant: return materialize(constant(v, k))
        case SPIRVKind.value, SPIRVKind.alias: return Int(ids[v].base) + k
        default: fail(.unsupported); return 0
        }
    }

    /// Keeps immediates in the domain the instruction decodes them in.
    mutating func fit(_ s: IR3Source, float: Bool) -> IR3Source {
        if s.register != nil { return s }
        return (s.bits & 0x3800 == 0x2800) == float ? s : .r(reg(s))
    }

    /// Emits a two-operand instruction, which takes one immediate at most.
    mutating func binary(_ o: IR3ALU, _ d: Int, _ x: IR3Source, _ y: IR3Source, saturate: Bool = false) {
        let f = o.rawValue < 16
        var x = fit(x, float: f)
        let y = fit(y, float: f)
        if x.register == nil && y.register == nil { x = .r(reg(x)) }
        a.binary(o, d, x, y, saturate: saturate)
    }

    mutating func compare(_ t: IR3Type, _ c: IR3Compare, _ d: Int, _ x: IR3Source, _ y: IR3Source) {
        var x = fit(x, float: t == .f32)
        let y = fit(y, float: t == .f32)
        if x.register == nil && y.register == nil { x = .r(reg(x)) }
        a.compare(t, c, d, x, y)
    }

    mutating func reg(_ s: IR3Source) -> Int {
        if let r = s.register { return r }
        if s.bits & 0x3800 == 0x2800 {
            switch s.bits & 0xff {
            case 0: return materialize(0)
            case 1: return floatReg(0.5)
            case 2: return floatReg(1)
            case 3: return floatReg(2)
            default: return floatReg(4)
            }
        }
        return materialize(UInt32(bitPattern: Int32(Int16(bitPattern: (s.bits & 0x7ff) << 5) >> 5)))
    }

    /// The whole value in consecutive registers.
    mutating func regs(_ v: Int) -> Int {
        switch ids[v].kind {
        case SPIRVKind.value, SPIRVKind.alias: return Int(ids[v].base)
        case SPIRVKind.constant:
            if count(v) == 1 { return materialize(constant(v)) }
            let r = temp(count(v))
            copy(v, to: r)
            return r
        default: fail(.unsupported); return 0
        }
    }

    mutating func copy(_ v: Int, to r: Int, from: Int = 0, count n: Int = -1) {
        let n = n < 0 ? count(v) : n
        var i = 0
        while i < n {
            switch ids[v].kind {
            case SPIRVKind.constant: a.immediate(r + i, constant(v, from + i))
            case SPIRVKind.value, SPIRVKind.alias: a.move(r + i, Int(ids[v].base) + from + i)
            default: fail(.unsupported); return
            }
            i += 1
        }
    }

    mutating func copy(_ from: Int, to: Int, _ n: Int) {
        var i = 0
        while i < n { a.move(to + i, from + i); i += 1 }
    }

    // MARK: Module

    mutating func run() {
        var p = 5
        while ok && seek(p) {
            if op == 54 { break }
            declare()
            p += len
        }
        guard ok else { return }
        bodyStart = p
        guard entry != 0 else { fail(.noEntryPoint); return }
        analyze()
        guard ok else { return }
        interface()
        guard ok else { return }
        exitLabel = a.label()
        programEnd = exitLabel
        function(entry)
        guard ok else { return }
        a.bind(exitLabel)
    }

    mutating func declare() {
        switch op {
        case 11:
            if lit(2) == 0x4c53_4c47 { glsl = id(1) } else { fail(.unsupported) }
        case 14:
            if w(1) != 0 || w(2) != 1 { fail(.unsupported) }
        case 15:
            let model = w(1)
            let want = info.stage == .vertex ? 0 : info.stage == .fragment ? 4 : 5
            if model == want && entry == 0 { entry = id(2) }
        case 16:
            if id(1) == entry && w(2) == 17 {
                info.localSize = (lit(3), lit(4), lit(5))
                if lit(3) == 0 || lit(4) == 0 || lit(5) == 0 || max(lit(3), lit(4), lit(5)) > 1024 || lit(3) * lit(4) * lit(5) > 1024 { fail(.unsupported) }
            }
        case 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 32, 33:
            declareType()
        case 1, 41, 42, 43, 44, 46, 48, 49, 50, 51:
            declareConstant()
        case 52: fail(.unsupported)
        case 59:
            let v = id(2)
            ids[v].op = 59
            ids[v].at = Int32(pc)
            ids[v].type = Int32(elem(id(1)))
            ids[v].space = UInt8(truncatingIfNeeded: w(3))
        case 71: decorate()
        case 72: decorateMember()
        case 73, 74, 75: fail(.unsupported)
        default: break
        }
    }

    mutating func declareType() {
        let t = id(1)
        ids[t].op = UInt16(op)
        ids[t].at = Int32(pc)
        var n = 1, s = 1
        switch op {
        case 19: s = 0; n = 0
        case 21:
            if w(2) != 32 { fail(.unsupported) }
            if w(3) != 0 { ids[t].flags |= 1 }
        case 22: if w(2) != 32 { fail(.unsupported) }
        case 23, 24:
            ids[t].type = Int32(id(2)); n = w(3); s = n * size(id(2))
            if n < 2 || n > 4 { fail(.malformed) }
        case 25, 26, 27: s = 0; n = 0; ids[t].type = Int32(id(2))
        case 28:
            let c = Int(constant(id(3)))
            ids[t].type = Int32(id(2)); n = c
            if c > 1 << 24 { fail(.tooLarge); return }
            s = c * size(id(2))
        case 29: ids[t].type = Int32(id(2)); n = 0; s = 0
        case 30:
            n = len - 2; s = 0
            var i = 0
            while i < n { s += size(id(2 + i)); i += 1 }
        case 32: ids[t].type = Int32(id(3)); s = size(id(3)); ids[t].space = UInt8(truncatingIfNeeded: w(2))
        case 33: ids[t].type = Int32(id(2)); s = 0
        default: break
        }
        if s > 1 << 26 { fail(.tooLarge); return }
        ids[t].count = Int32(n)
        ids[t].base = Int32(s)
    }

    mutating func declareConstant() {
        let t = id(1), v = id(2), n = size(t)
        guard poolUsed + n <= pool.count else { fail(.tooLarge); return }
        ids[v].op = UInt16(op)
        ids[v].at = Int32(pc)
        ids[v].kind = SPIRVKind.constant
        ids[v].type = Int32(t)
        ids[v].base = Int32(poolUsed)
        ids[v].count = Int32(n)
        let start = poolUsed
        poolUsed += n
        var i = 0
        while i < n { pool[start + i] = 0; i += 1 }
        switch op {
        case 41, 48: if n > 0 { pool[start] = 1 }
        case 43, 50: if n > 0 { pool[start] = lit(3) }
        case 44, 51:
            var o = start
            i = 3
            while i < len {
                let c = id(i)
                var k = 0
                while k < count(c) && o < poolUsed { pool[o] = constant(c, k); o += 1; k += 1 }
                i += 1
            }
        default: break
        }
    }

    mutating func decorate() {
        let v = id(1)
        switch w(2) {
        case 3: ids[v].flags |= SPIRVFlag.bufferBlock
        case 6: ids[v].stride = Int32(truncatingIfNeeded: w(3))
        case 11: ids[v].builtin = Int32(truncatingIfNeeded: w(3) + 1)
        case 13: ids[v].flags |= SPIRVFlag.linear
        case 14: ids[v].flags |= SPIRVFlag.flat
        case 30: ids[v].location = Int32(truncatingIfNeeded: w(3) + 1)
        case 31: if w(3) != 0 { fail(.interface) }
        case 33: ids[v].binding = Int32(truncatingIfNeeded: w(3))
        case 34: ids[v].set = Int32(truncatingIfNeeded: w(3))
        default: break
        }
    }

    mutating func decorateMember() {
        let t = Int32(id(1)), m = Int32(truncatingIfNeeded: w(2))
        var k = 0
        while k < members.count && !(members[k].owner == t && members[k].member == m) { k += 1 }
        if k == members.count {
            var e = SPIRVMember()
            e.owner = t; e.member = m
            if !members.append(e) { fail(.tooLarge); return }
        }
        var e = members[k]
        let v = Int32(truncatingIfNeeded: w(4))
        switch w(3) {
        case 4: e.flags |= SPIRVFlag.rowMajor
        case 7: e.matrixStride = v
        case 11: e.builtin = v
        case 13: e.flags |= SPIRVFlag.linear
        case 14: e.flags |= SPIRVFlag.flat
        case 30: e.location = v
        case 35: e.offset = v
        default: break
        }
        members[k] = e
    }

    // MARK: Liveness

    static func hasResult(_ op: Int) -> Bool {
        switch op {
        case 0, 8, 56, 62, 63, 64, 99, 218...221, 224, 225, 228, 246...257, 317, 4416, 5380: false
        default: true
        }
    }

    /// Operand range that may hold ids.
    func operands(_ p: Int, _ op: Int, _ len: Int) -> (Int, Int) {
        switch op {
        case 8, 246, 247, 248, 317: return (0, 0)
        case 12: return (5, len)
        case 59: return (4, len)
        case 61: return (3, 4)
        case 62: return (1, 3)
        case 79, 82: return (3, 5)
        case 81: return (3, 4)
        case 87...98: return (3, len)
        case 250: return (1, 4)
        case 251: return (1, 3)
        default: return (Self.hasResult(op) ? 3 : 1, len)
        }
    }

    mutating func touch(_ v: UInt32, _ at: Int) {
        let v = Int(v)
        guard v > 0 && v < bound else { return }
        ids[v].uses += 1
        if Int32(at) > ids[v].lastUse { ids[v].lastUse = Int32(at) }
    }

    func rootOf(_ v: Int) -> Int { ids[v].op == 59 ? v : Int(ids[v].root) }

    mutating func analyze() {
        var p = bodyStart
        while ok && seek(p) {
            if Self.hasResult(op) || op == 248 {
                let r = op == 248 ? id(1) : id(2)
                ids[r].op = UInt16(op)
                ids[r].at = Int32(p)
                if op != 248 { ids[r].type = Int32(id(1)) }
            }
            if op == 65 || op == 66 {
                let base = id(3)
                ids[id(2)].root = ids[base].op == 59 ? Int32(base) : ids[base].root
            }
            if op == 62 || op == 63 || op == 57 || (op >= 228 && op <= 242) {
                // A variable written anywhere may not be read in place.
                let (lo, hi) = op == 57 ? (4, len) : (op == 62 || op == 63 || op == 228 ? (1, 2) : (3, 4))
                var i = lo
                while i < hi { ids[rootOf(id(i))].flags |= SPIRVFlag.written; i += 1 }
            }
            if op == 57 { ids[id(3)].uses += 1 }
            let (lo, hi) = operands(p, op, len)
            var i = lo
            while i < hi {
                touch(word(p + i), p)
                let r = Int(word(p + i)) < bound ? Int(ids[Int(word(p + i))].root) : 0
                if r != 0 { touch(UInt32(r), p) }
                i += 1
            }
            if op == 251 {
                i = 4
                while i < len { touch(word(p + i), p); i += 2 }
            }
            p += len
        }
        // Phi operands are read where their predecessor block ends.
        p = bodyStart
        while ok && seek(p) {
            if op == 245 {
                var i = 3
                while i + 1 < len {
                    let from = Int(ids[id(i + 1)].at)
                    var q = from, n = Int(word(from) >> 16)
                    while n > 0 && q + n < length && word(q + n) & 0xffff != 248 && word(q + n) & 0xffff != 56 {
                        q += n; n = Int(word(q) >> 16)
                    }
                    touch(lit(i), q)
                    i += 2
                }
            }
            p += len
        }
        // Blocks are in reverse postorder, so each backward branch closes a
        // loop. A value defined before the loop and used from its head on
        // must survive every trip around it.
        let start = poolUsed
        p = bodyStart
        while ok && seek(p) {
            var i = 1
            while i < len {
                let edge = op == 249 || (op == 250 && (i == 2 || i == 3)) || (op == 251 && i >= 2 && i & 1 == 0)
                if edge && ids[id(i)].op == 248 && Int(ids[id(i)].at) <= p {
                    let head = UInt32(ids[id(i)].at)
                    if poolUsed > start && pool[poolUsed - 2] == head { pool[poolUsed - 1] = UInt32(p) }
                    else {
                        guard poolUsed + 2 <= pool.count else { fail(.tooLarge); return }
                        pool[poolUsed] = head; pool[poolUsed + 1] = UInt32(p); poolUsed += 2
                    }
                }
                i += 1
            }
            p += len
        }
        var changed = poolUsed > start
        while changed {
            changed = false
            var k = start
            while k < poolUsed {
                let head = Int(pool[k]), end = Int(pool[k + 1])
                var v = 1
                while v < bound {
                    let d = Int(ids[v].at), u = Int(ids[v].lastUse)
                    if d >= bodyStart && d < head && u >= head && u < end && ids[v].op != 248 && ids[v].op != 54 {
                        ids[v].lastUse = Int32(end)
                        changed = true
                    }
                    v += 1
                }
                k += 2
            }
        }
        poolUsed = start
    }
}
