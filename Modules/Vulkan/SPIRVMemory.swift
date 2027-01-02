import SwiftOSDriverCore

extension SPIRVContext {
    // MARK: Layout

    func byteSize(_ t: Int, _ matrix: Int, depth: Int = 0) -> Int {
        guard depth < 8 else { return 0 }
        switch ids[t].op {
        case 24: return Int(ids[t].count) * matrix
        case 28: return Int(ids[t].count) * Int(ids[t].stride)
        case 29: return 0
        case 30:
            var end = 0, i = 0
            while i < Int(ids[t].count) {
                let m = member(t, i)
                end = max(end, Int(m.offset) + byteSize(memberType(t, i), Int(m.matrixStride), depth: depth + 1))
                i += 1
            }
            return end
        default: return size(t) * 4
        }
    }

    // MARK: Pointers

    mutating func accessChain() {
        let t = id(1), r = id(2), b = id(3)
        guard ids[b].kind == SPIRVKind.pointer else { fail(.unsupported); return }
        var p = ids[b]
        let at = ids[r].at, last = ids[r].lastUse, uses = ids[r].uses
        var type = Int(p.type), offset = Int(p.base)
        let memory = p.space == SPIRVSpace.push || p.space == SPIRVSpace.buffer
        var owned = -1
        var i = 4
        while i < len && ok {
            let x = id(i)
            let k = ids[type].op
            var step = 0
            switch k {
            case 30:
                guard isConstant(x) else { fail(.malformed); return }
                let m = Int(constant(x))
                let (c, o) = child(type, m)
                if memory {
                    let d = member(type, m)
                    guard d.offset >= 0 else { fail(.malformed); return }
                    if d.flags & SPIRVFlag.rowMajor != 0 { fail(.unsupported); return }
                    offset += Int(d.offset)
                    p.matrixStride = d.matrixStride
                } else { offset += o }
                type = c
                i += 1
                continue
            case 23: step = memory ? 4 : 1
            case 24: step = memory ? Int(p.matrixStride) : size(elem(type))
            case 28, 29: step = memory ? Int(ids[type].stride) : size(elem(type))
            default: fail(.unsupported); return
            }
            if memory && step <= 0 { fail(.malformed); return }
            if isConstant(x) {
                let n = Int(constant(x))
                if k != 29 && n >= Int(ids[type].count) { fail(.malformed); return }
                offset += n * step
            } else if memory {
                let d: Int
                if owned >= 0 { d = owned } else { d = allocate(1); owned = d }
                let s = reg(x)
                if p.index >= 0 {
                    let u = temp()
                    scale(u, s, step)
                    a.binary(.addU, d, .r(Int(p.index)), .r(u))
                } else { scale(d, s, step) }
                p.index = Int32(d)
            } else {
                guard p.index < 0 else { fail(.unsupported); return }
                p.index = Int32(reg(x))
                p.indexScale = Int32(step)
                p.span = ids[type].count
                // The index must outlive every use of this pointer.
                if ids[x].lastUse < last { ids[x].lastUse = last }
            }
            type = elem(type)
            i += 1
        }
        if owned < 0 { hold(b, until: last) }
        p.op = UInt16(op); p.at = at; p.lastUse = last; p.uses = uses
        p.type = Int32(elem(t)); p.base = Int32(offset)
        ids[r] = p
        if owned >= 0 {
            ids[r].count = 1
            ids[r].span = Int32(owned)
            ids[r].flags |= SPIRVFlag.owned
            if !live.append(Int32(r)) { fail(.outOfRegisters) }
        } else { ids[r].flags &= ~SPIRVFlag.owned }
    }

    /// Keeps the index register of a derived pointer alive as long as needed.
    mutating func hold(_ b: Int, until last: Int32) {
        guard ids[b].index >= 0 else { return }
        keep(Int(ids[b].index), until: last)
    }

    // MARK: Loads and stores

    /// Whether nothing writes the variable behind `p` before `v` dies.
    func stable(_ p: Int, _ v: Int) -> Bool {
        let root = Int(ids[p].root)
        if ids[root].flags & SPIRVFlag.immutable != 0 { return true }
        if ids[root].op == 59 && ids[root].flags & SPIRVFlag.written == 0 { return true }
        let last = Int(ids[v].lastUse)
        var q = pc + len
        while q < last {
            let o = opAt(q)
            switch o {
            case 248, 57, 63: return false
            case 62:
                let d = Int(word(q + 1))
                if d >= bound { return false }
                let other = Int(ids[d].root)
                if other == root || ids[other].op != 59 || ids[root].op != 59 { return false }
            default: break
            }
            q = next(q)
        }
        // A use at `last` that itself writes through a call is unsafe.
        return opAt(last) != 57 && opAt(last) != 245
    }

    /// Extends the life of whatever owns register `r`.
    mutating func keep(_ r: Int, until last: Int32) {
        var i = 0
        while i < live.count {
            let v = Int(live[i])
            let b = Int(ids[v].kind == SPIRVKind.pointer ? ids[v].span : ids[v].base)
            if r >= b && r < b + count(v) {
                guard Int(ids[v].at) > functionStart && Int(ids[v].at) < functionEnd else { return }
                if ids[v].lastUse < last { ids[v].lastUse = last }
                return
            }
            i += 1
        }
    }

    mutating func load() {
        let t = id(1), r = id(2), p = id(3)
        guard ids[p].kind == SPIRVKind.pointer else { fail(.unsupported); return }
        let base = Int(ids[p].base)
        switch ids[p].space {
        case SPIRVSpace.image:
            ids[r].kind = SPIRVKind.image
            ids[r].type = Int32(t)
            ids[r].root = ids[p].root
            ids[r].sampler = ids[t].op == 27 ? ids[p].root : 0
        case SPIRVSpace.registers:
            if ids[p].index < 0 {
                if stable(p, r) { alias(r, type: t, at: base); keep(base, until: ids[r].lastUse) }
                else { let d = define(); copy(base, to: d, size(t)) }
            } else {
                let d = define()
                gather(d, base: base, index: Int(ids[p].index), step: Int(ids[p].indexScale), span: Int(ids[p].span), n: size(t))
            }
        default:
            let d = define()
            access(p, t, base, d, Int(ids[p].matrixStride), store: false)
        }
    }

    mutating func gather(_ d: Int, base: Int, index: Int, step: Int, span: Int, n: Int) {
        copy(base, to: d, n)
        let c = temp()
        var k = 1
        while k < span {
            let m = imm(k)
            compare(.u32, .eq, c, .r(index), m)
            var i = 0
            while i < n { a.select(d + i, c, base + k * step + i, d + i); i += 1 }
            k += 1
        }
    }

    mutating func store() {
        let p = id(1), v = id(2)
        guard ids[p].kind == SPIRVKind.pointer else { fail(.unsupported); return }
        let base = Int(ids[p].base)
        switch ids[p].space {
        case SPIRVSpace.registers:
            if ids[p].index < 0 {
                let s0 = Int(ids[v].base), n = count(v)
                if ids[v].kind == SPIRVKind.alias && s0 != base && s0 < base + n && base < s0 + n {
                    let s = temp(count(v)); copy(v, to: s); copy(s, to: base, count(v))
                } else { copy(v, to: base) }
            } else {
                let s = regs(v), c = temp(), step = Int(ids[p].indexScale)
                var k = 0
                while k < Int(ids[p].span) {
                    let m = imm(k)
                    compare(.u32, .eq, c, .r(Int(ids[p].index)), m)
                    var i = 0
                    while i < count(v) { let d = base + k * step + i; a.select(d, c, s + i, d); i += 1 }
                    k += 1
                }
            }
        case SPIRVSpace.buffer:
            let s = regs(v)
            access(p, typeOf(p), base, s, Int(ids[p].matrixStride), store: true)
        default: fail(.unsupported)
        }
    }

    mutating func copyMemory() {
        let to = id(1), from = id(2)
        guard ids[to].kind == SPIRVKind.pointer, ids[from].kind == SPIRVKind.pointer,
              ids[to].space == SPIRVSpace.registers, ids[to].index < 0, ids[from].space != SPIRVSpace.image else { fail(.unsupported); return }
        let t = typeOf(from), d = Int(ids[to].base)
        if ids[from].space == SPIRVSpace.registers {
            guard ids[from].index < 0 else { fail(.unsupported); return }
            copy(Int(ids[from].base), to: d, size(t))
        } else { access(from, t, Int(ids[from].base), d, Int(ids[from].matrixStride), store: false) }
    }

    /// Moves a value of type `t` between registers at `r` and memory.
    mutating func access(_ p: Int, _ t: Int, _ offset: Int, _ r: Int, _ matrix: Int, store: Bool, depth: Int = 0) {
        guard ok, depth < 8 else { fail(.unsupported); return }
        switch ids[t].op {
        case 20, 21, 22, 23:
            words(p, offset, r, size(t), store: store)
        case 24, 28:
            let e = elem(t), step = ids[t].op == 24 ? matrix : Int(ids[t].stride)
            guard step > 0 else { fail(.malformed); return }
            var i = 0
            while i < Int(ids[t].count) && ok {
                access(p, e, offset + i * step, r + i * size(e), matrix, store: store, depth: depth + 1); i += 1
            }
        case 30:
            var i = 0, o = r
            while i < Int(ids[t].count) && ok {
                let m = member(t, i), e = memberType(t, i)
                guard m.offset >= 0 else { fail(.malformed); return }
                if m.flags & SPIRVFlag.rowMajor != 0 { fail(.unsupported); return }
                access(p, e, offset + Int(m.offset), o, Int(m.matrixStride), store: store, depth: depth + 1)
                o += size(e); i += 1
            }
        default: fail(.unsupported)
        }
    }

    mutating func words(_ p: Int, _ offset: Int, _ r: Int, _ n: Int, store: Bool) {
        let index = Int(ids[p].index)
        if ids[p].space == SPIRVSpace.push {
            guard !store, offset + n * 4 <= ShaderABI.pushBytes else { fail(.interface); return }
            if index < 0 {
                var i = 0
                while i < n {
                    let w = offset / 4 + i, k = min(n - i, 4 - w % 4)
                    a.uniform(r + i, index: w / 4, component: w % 4, count: k)
                    i += k
                }
            } else {
                // Push constants live in the uniform block, which only
                // indexes whole vectors.
                let u = temp(), w = temp()
                let k = imm(offset)
                binary(.addU, w, .r(index), k)
                a.binary(.shr, u, .r(w), .i(4))
                let wide = temp(4)
                a.uniform(wide, indexRegister: u, count: 4)
                a.binary(.and, w, .r(w), .i(12))
                a.binary(.shr, w, .r(w), .i(2))
                gather(r, base: wide, index: w, step: 1, span: 5 - n, n: n)
            }
            return
        }
        let base = Int(bases[Int(ids[p].slot)])
        if index < 0 && offset < 4096 {
            if store { a.store(r, base: base, offset: offset, count: n) } else { a.load(r, base: base, offset: offset, count: n) }
            return
        }
        var i = index, o = offset
        if index < 0 { i = materialize(UInt32(offset)); o = 0 }
        else if offset >= 256 {
            i = allocate(1)
            let k = imm(offset)
            binary(.addU, i, .r(index), k)
            o = 0
        }
        if store { a.store(r, base: base, index: i, offset: o, count: n) } else { a.load(r, base: base, index: i, offset: o, count: n) }
        if i != index && index >= 0 { mark(i, 1, false) }
    }

    mutating func arrayLength() {
        let p = id(3), t = typeOf(p), m = w(4)
        guard ids[p].space == SPIRVSpace.buffer else { fail(.unsupported); return }
        let stride = Int(ids[memberType(t, m)].stride)
        guard stride > 0 else { fail(.malformed); return }
        let d = define()
        a.uniform(d, index: ShaderABI.bufferVector + Int(ids[p].slot), component: 2, count: 1)
        let k = imm(Int(ids[p].base) + Int(member(t, m).offset))
        binary(.subU, d, .r(d), k)
        divideConstant(d, d, UInt32(stride), remainder: false)
    }

    mutating func atomic() {
        if op == 228 {
            let p = id(1)
            guard ids[p].space == SPIRVSpace.buffer else { fail(.unsupported); return }
            words(p, Int(ids[p].base), reg(id(4)), 1, store: true)
            return
        }
        let p = id(3)
        guard ids[p].kind == SPIRVKind.pointer, ids[p].space == SPIRVSpace.buffer else { fail(.unsupported); return }
        let d = define()
        if op == 227 { words(p, Int(ids[p].base), d, 1, store: false); return }
        var base = Int(bases[Int(ids[p].slot)])
        let offset = Int(ids[p].base), index = Int(ids[p].index)
        if offset != 0 || index >= 0 {
            // Buffers never cross a 4 GiB boundary.
            let b = temp(2)
            let k = imm(offset)
            if index >= 0 {
                binary(.addU, b, .r(base), .r(index))
                if offset != 0 { binary(.addU, b, .r(b), k) }
            } else { binary(.addU, b, .r(base), k) }
            a.move(b + 1, base + 1)
            base = b
        }
        var kind = IR3Atomic.add, signed = false
        switch op {
        case 229: kind = .exchange
        case 230, 231: kind = .compareExchange
        case 232: kind = .increment
        case 233: kind = .decrement
        case 234: kind = .add
        case 235: kind = .sub
        case 236: kind = .min; signed = true
        case 237: kind = .min
        case 238: kind = .max; signed = true
        case 239: kind = .max
        case 240: kind = .and
        case 241: kind = .or
        case 242: kind = .xor
        default: fail(.unsupported); return
        }
        let s: Int
        switch kind {
        case .compareExchange:
            s = temp(2); copy(id(7), to: s); copy(id(8), to: s + 1)
        case .increment, .decrement:
            kind = kind == .increment ? .add : .sub
            s = materialize(1)
        default: s = reg(id(6))
        }
        a.atomic(kind, d, base: base, s, signed: signed)
    }

    // MARK: Textures

    mutating func textureSlot(_ v: Int) -> Int {
        guard ids[v].kind == SPIRVKind.image else { fail(.unsupported); return 0 }
        let i = Int(ids[v].root), s = Int(ids[v].sampler)
        var b = ShaderBinding(set: Int(ids[i].set), binding: Int(ids[i].binding))
        if s != 0 { b.hasSampler = true; b.samplerSet = UInt8(ids[s].set); b.samplerBinding = UInt8(ids[s].binding) }
        info.usesTextures = true
        guard let k = resources.texture(b) else { fail(.tooManyBindings); return 0 }
        return k
    }

    mutating func image() {
        let t = id(1), r = id(2)
        switch op {
        case 86:
            let i = id(3), s = id(4)
            guard ids[i].kind == SPIRVKind.image, ids[s].kind == SPIRVKind.image else { fail(.unsupported); return }
            ids[r].kind = SPIRVKind.image; ids[r].type = Int32(t)
            ids[r].root = ids[i].root; ids[r].sampler = ids[s].root
        case 100:
            let i = id(3)
            guard ids[i].kind == SPIRVKind.image else { fail(.unsupported); return }
            ids[r].kind = SPIRVKind.image; ids[r].type = Int32(t)
            ids[r].root = ids[i].root; ids[r].sampler = 0
        case 87, 88, 91, 92, 95:
            let k = textureSlot(id(3))
            let mask = w(5)
            guard mask & ~3 == 0 else { fail(.unsupported); return }
            var c = regs(id(4))
            if op == 91 || op == 92 {
                let q = count(id(4)), u = temp(3)
                a.special(.rcp, u + 2, c + q - 1)
                a.binary(.mulF, u, .r(c), .r(u + 2))
                a.binary(.mulF, u + 1, .r(c + 1), .r(u + 2))
                c = u
            }
            let d = define()
            let type = machineType(t)
            var kind = IR3Texture.sample, extra = 0
            if op == 95 {
                kind = .fetchLod
                extra = mask & 2 != 0 ? reg(id(6)) : materialize(0)
            } else if mask & 2 != 0 {
                kind = .sampleLod; extra = reg(id(6))
            } else if info.stage != .fragment {
                kind = .sampleLod; extra = materialize(0)
            } else {
                info.usesQuads = true
                if mask & 1 != 0 { kind = .sampleBias; extra = reg(id(6)) }
            }
            a.texture(kind, d, coordinate: c, extra: extra, texture: 2 * k, sampler: 2 * k + 1, type: type)
        case 103, 104:
            let k = textureSlot(id(3))
            let d = define()
            let wide = temp(4)
            let l = op == 103 ? reg(id(4)) : materialize(0)
            a.texture(.size, wide, coordinate: l, texture: 2 * k, sampler: 2 * k + 1, type: .u32)
            copy(wide, to: d, min(size(t), 2))
        case 106:
            a.immediate(define(), 1)
        default: fail(.unsupported)
        }
    }
}
