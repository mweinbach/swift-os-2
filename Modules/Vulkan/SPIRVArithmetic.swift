import SwiftOSDriverCore

extension SPIRVContext {
    mutating func instruction() {
        switch op {
        case 0, 8, 317: break
        case 1: _ = define()
        case 12: extended()
        case 57: call()
        case 59:
            let v = id(2), t = elem(id(1))
            let n = size(t), r = allocate(n)
            own(v, type: t, at: r, count: n)
            variable(v, space: SPIRVSpace.registers, at: r)
            ids[v].span = Int32(r)
            initialize(v, r)
        case 61: load()
        case 62: store()
        case 63: copyMemory()
        case 65, 66: accessChain()
        case 68: arrayLength()
        case 77...84, 400: composite()
        case 86...107: image()
        case 224: a.barrier(wait: constant(id(1)) == 2 && info.stage == .compute)
        case 225: a.barrier(wait: false)
        case 227...242: atomic()
        case 245...255, 4416: flow()
        case 5380:
            guard info.stage == .fragment else { fail(.unsupported); return }
            test(materialize(1)); a.kill()
        default: arithmetic()
        }
    }

    // MARK: Composites

    func path(_ t: Int, from: Int) -> Int {
        var t = t, o = 0, i = from
        while i < len { let c = child(t, w(i)); t = c.type; o += c.offset; i += 1 }
        return o
    }

    mutating func share(_ r: Int, _ t: Int, _ v: Int, _ o: Int) {
        switch ids[v].kind {
        case SPIRVKind.constant:
            ids[r].kind = SPIRVKind.constant; ids[r].type = Int32(t)
            ids[r].base = ids[v].base + Int32(o); ids[r].count = Int32(size(t))
        case SPIRVKind.value, SPIRVKind.alias:
            let b = Int(ids[v].base) + o
            alias(r, type: t, at: b)
            keep(b, until: ids[r].lastUse)
        default: fail(.unsupported)
        }
    }

    mutating func composite() {
        let t = id(1), r = id(2), n = size(t)
        switch op {
        case 77:
            let s = regs(id(3)), x = reg(id(4)), d = define()
            gather(d, base: s, index: x, step: 1, span: count(id(3)), n: 1)
        case 78:
            let x = reg(id(5)), v = reg(id(4)), d = define(), c = temp()
            copy(id(3), to: d)
            var i = 0
            while i < n { a.compare(.u32, .eq, c, .r(x), .i(i)); a.select(d + i, c, v, d + i); i += 1 }
        case 79:
            let x = id(3), y = id(4), m = count(x)
            let first = w(5)
            var run = first + n <= m
            var i = 1
            while i < n { if w(5 + i) != first + i { run = false }; i += 1 }
            if run { share(r, t, x, first); return }
            let d = define()
            i = 0
            while i < n {
                let k = w(5 + i)
                if k < m { copy(x, to: d + i, from: k, count: 1) }
                else if k < m + count(y) { copy(y, to: d + i, from: k - m, count: 1) }
                else { a.immediate(d + i, 0) }
                i += 1
            }
        case 80:
            var o = define(), i = 3
            let end = o + n
            while i < len {
                let c = id(i)
                guard o + count(c) <= end else { fail(.malformed); return }
                copy(c, to: o); o += count(c); i += 1
            }
        case 81:
            let o = path(typeOf(id(3)), from: 4)
            guard o + n <= count(id(3)) else { fail(.malformed); return }
            share(r, t, id(3), o)
        case 82:
            let o = path(t, from: 5)
            guard o + count(id(3)) <= n else { fail(.malformed); return }
            let d = define()
            copy(id(4), to: d); copy(id(3), to: d + o)
        case 83, 400:
            let v = id(3)
            if ids[v].kind == SPIRVKind.pointer || ids[v].kind == SPIRVKind.image {
                hold(v, until: ids[r].lastUse)
                let saved = ids[r]
                ids[r] = ids[v]
                ids[r].op = saved.op; ids[r].at = saved.at; ids[r].lastUse = saved.lastUse
                ids[r].flags &= ~SPIRVFlag.owned
            } else { share(r, t, v, 0) }
        case 84:
            let s = regs(id(3)), m = typeOf(id(3))
            let cols = Int(ids[m].count), rows = size(elem(m)), d = define()
            var c = 0
            while c < cols {
                var k = 0
                while k < rows { a.move(d + k * cols + c, s + c * rows + k); k += 1 }
                c += 1
            }
        default: fail(.unsupported)
        }
    }

    // MARK: Arithmetic

    mutating func each(_ o: IR3ALU) {
        let n = size(id(1)), d = define()
        var i = 0
        while i < n { let x = src(id(3), i), y = src(id(4), i); binary(o, d + i, x, y); i += 1 }
    }

    mutating func each(_ t: IR3Type, _ c: IR3Compare) {
        let r = id(2)
        if size(id(1)) == 1 && ids[r].uses == 1 {
            var q = pc + len
            if opAt(q) == 247 { q = next(q) }
            if opAt(q) == 250 && Int(word(q + 1)) == r {
                let x = src(id(3)), y = src(id(4))
                compare(t, c, IR3Assembler.predicate, x, y)
                fused = r
                return
            }
        }
        let n = size(id(1)), d = define()
        var i = 0
        while i < n { let x = src(id(3), i), y = src(id(4), i); compare(t, c, d + i, x, y); i += 1 }
    }

    mutating func convert(_ from: IR3Type, _ to: IR3Type) {
        let n = size(id(1)), d = define()
        var i = 0
        while i < n { let x = reg(id(3), i); a.move(d + i, x, from: from, to: to); i += 1 }
    }

    mutating func arithmetic() {
        let n = size(id(1)), x = id(3), y = id(4)
        switch op {
        case 109: convert(.f32, .u32)
        case 110: convert(.f32, .s32)
        case 111: convert(.s32, .f32)
        case 112: convert(.u32, .f32)
        case 124: share(id(2), id(1), x, 0)
        case 126, 127, 168, 200:
            let d = define()
            var i = 0
            while i < n {
                let s = reg(x, i)
                switch op {
                case 126: a.unary(.absnegS, d + i, IR3Source.r(s).negated)
                case 127: a.unary(.absnegF, d + i, IR3Source.r(s).negated)
                case 168: a.binary(.xor, d + i, .r(s), .i(1))
                default: a.unary(.not, d + i, .r(s))
                }
                i += 1
            }
        case 128: each(.addU)
        case 129: each(.addF)
        case 130: each(.subU)
        case 131:
            let d = define()
            var i = 0
            while i < n { let s = src(x, i), u = reg(y, i); binary(.addF, d + i, s, IR3Source.r(u).negated); i += 1 }
        case 132:
            let d = define()
            var i = 0
            while i < n {
                if isConstant(y) { let s = reg(x, i); scale(d + i, s, Int(constant(y, i))) }
                else if isConstant(x) { let s = reg(y, i); scale(d + i, s, Int(constant(x, i))) }
                else { let s = reg(x, i), u = reg(y, i); a.multiply(d + i, s, u, scratch: temp()) }
                i += 1
            }
        case 133, 142, 143: each(.mulF)
        case 134, 135, 137, 138, 139:
            let d = define()
            var i = 0
            while i < n { integerDivide(d + i, x, y, i); releaseTemps(); i += 1 }
        case 136:
            let d = define(), u = temp()
            var i = 0
            while i < n {
                if isConstant(y) {
                    let k = float(1 / Float(bitPattern: constant(y, i))), s = src(x, i)
                    binary(.mulF, d + i, s, k)
                } else {
                    let v = reg(y, i), s = src(x, i)
                    a.special(.rcp, u, v)
                    binary(.mulF, d + i, s, .r(u))
                }
                i += 1
            }
        case 140, 141:
            let d = define(), u = temp()
            var i = 0
            while i < n {
                let s = reg(x, i), v = reg(y, i)
                a.special(.rcp, u, v)
                a.binary(.mulF, u, .r(s), .r(u))
                a.unary(op == 140 ? .truncF : .floorF, u, .r(u))
                a.binary(.mulF, u, .r(u), .r(v))
                a.binary(.addF, d + i, .r(s), IR3Source.r(u).negated)
                i += 1
            }
        case 144:
            let m = typeOf(y), cols = Int(ids[m].count), rows = size(elem(m))
            let s = regs(x), v = regs(y), d = define()
            var c = 0
            while c < cols { dot(d + c, s, v + c * rows, rows); c += 1 }
        case 145:
            let m = typeOf(x), s = regs(x), v = regs(y), d = define()
            transform(d, s, v, Int(ids[m].count), size(elem(m)))
        case 146:
            let m = typeOf(x), cols = Int(ids[m].count), rows = size(elem(m))
            let s = regs(x), v = regs(y), d = define()
            var c = 0
            while c < Int(ids[typeOf(y)].count) { transform(d + c * rows, s, v + c * cols, cols, rows); c += 1 }
        case 147:
            let rows = count(x), cols = count(y), s = regs(x), v = regs(y), d = define()
            var c = 0
            while c < cols * rows { a.binary(.mulF, d + c, .r(s + c % rows), .r(v + c / rows)); c += 1 }
        case 148:
            let s = regs(x), v = regs(y), d = define()
            dot(d, s, v, count(x))
        case 154, 155:
            let s = regs(x), d = define()
            a.move(d, s)
            var i = 1
            while i < count(x) { a.binary(op == 154 ? .or : .and, d, .r(d), .r(s + i)); i += 1 }
        case 156, 157:
            let d = define(), m = materialize(0x7fff_ffff), k = materialize(0x7f80_0000)
            var i = 0
            while i < n {
                let s = reg(x, i)
                a.binary(.and, d + i, .r(s), .r(m))
                a.compare(.u32, op == 156 ? .gt : .eq, d + i, .r(d + i), .r(k))
                i += 1
            }
        case 164, 170: each(.u32, .eq)
        case 165, 198: each(.xor)
        case 166, 197: each(.or)
        case 167, 199: each(.and)
        case 169:
            let d = define()
            var i = 0
            while i < n { let c = reg(x, i), s = reg(y, i), v = reg(id(5), i); a.select(d + i, c, s, v); i += 1 }
        case 171: each(.u32, .ne)
        case 172: each(.u32, .gt)
        case 173: each(.s32, .gt)
        case 174: each(.u32, .ge)
        case 175: each(.s32, .ge)
        case 176: each(.u32, .lt)
        case 177: each(.s32, .lt)
        case 178: each(.u32, .le)
        case 179: each(.s32, .le)
        case 180, 181: each(.f32, .eq)
        case 182, 183: each(.f32, .ne)
        case 184, 185: each(.f32, .lt)
        case 186, 187: each(.f32, .gt)
        case 188, 189: each(.f32, .le)
        case 190, 191: each(.f32, .ge)
        case 194: each(.shr)
        case 195: each(.ashr)
        case 196: each(.shl)
        case 201, 202, 203: bitField()
        case 204:
            let d = define()
            var i = 0
            while i < n { let s = reg(x, i); a.unary(.bitReverse, d + i, .r(s)); i += 1 }
        case 205:
            let d = define(), u = temp()
            var i = 0
            while i < n { let s = reg(x, i); popCount(d + i, s, u); i += 1 }
        case 207...215:
            guard info.stage == .fragment else { fail(.unsupported); return }
            info.usesQuads = true
            let d = define(), u = temp(), k = (op - 207) % 3
            var i = 0
            while i < n {
                let s = reg(x, i)
                a.texture(k == 1 ? .dfdy : .dfdx, d + i, coordinate: s, components: 1)
                if k == 2 {
                    a.texture(.dfdy, u, coordinate: s, components: 1)
                    a.binary(.addF, d + i, IR3Source.r(d + i).absolute, IR3Source.r(u).absolute)
                }
                i += 1
            }
        default: fail(.unsupported)
        }
    }

    mutating func dot(_ d: Int, _ x: Int, _ y: Int, _ n: Int) {
        a.binary(.mulF, d, .r(x), .r(y))
        var i = 1
        while i < n { a.ternary(.madF, d, x + i, y + i, d); i += 1 }
    }

    mutating func transform(_ d: Int, _ m: Int, _ v: Int, _ cols: Int, _ rows: Int) {
        var r = 0
        while r < rows {
            a.binary(.mulF, d + r, .r(m + r), .r(v))
            var c = 1
            while c < cols { a.ternary(.madF, d + r, m + c * rows + r, v + c, d + r); c += 1 }
            r += 1
        }
    }

    mutating func popCount(_ d: Int, _ s: Int, _ u: Int) {
        let m1 = materialize(0x5555_5555), m2 = materialize(0x3333_3333), m4 = materialize(0x0f0f_0f0f)
        a.binary(.shr, u, .r(s), .i(1))
        a.binary(.and, u, .r(u), .r(m1))
        a.binary(.subU, d, .r(s), .r(u))
        a.binary(.shr, u, .r(d), .i(2))
        a.binary(.and, u, .r(u), .r(m2))
        a.binary(.and, d, .r(d), .r(m2))
        a.binary(.addU, d, .r(d), .r(u))
        a.binary(.shr, u, .r(d), .i(4))
        a.binary(.addU, d, .r(d), .r(u))
        a.binary(.and, d, .r(d), .r(m4))
        a.binary(.shr, u, .r(d), .i(8)); a.binary(.addU, d, .r(d), .r(u))
        a.binary(.shr, u, .r(d), .i(16)); a.binary(.addU, d, .r(d), .r(u))
        a.binary(.and, d, .r(d), .i(63))
    }

    mutating func bitField() {
        let n = size(id(1)), d = define()
        let insert = op == 201
        let off = reg(id(insert ? 5 : 4)), width = reg(id(insert ? 6 : 5))
        let mask = temp(), u = temp(), ones = materialize(0xffff_ffff), zero = materialize(0)
        // (1 << width) - 1, with width 32 handled apart.
        a.binary(.subU, u, .r(materialize(32)), .r(width))
        a.binary(.shr, mask, .r(ones), .r(u))
        a.select(mask, width, mask, zero)
        if insert { a.binary(.shl, mask, .r(mask), .r(off)) }
        let inv = temp()
        a.unary(.not, inv, .r(mask))
        var i = 0
        while i < n {
            let s = reg(id(3), i)
            if insert {
                let v = reg(id(4), i)
                a.binary(.shl, u, .r(v), .r(off))
                a.binary(.and, u, .r(u), .r(mask))
                a.binary(.and, d + i, .r(s), .r(inv))
                a.binary(.or, d + i, .r(d + i), .r(u))
            } else if op == 203 {
                a.binary(.shr, d + i, .r(s), .r(off))
                a.binary(.and, d + i, .r(d + i), .r(mask))
            } else {
                let k = temp(), thirtyTwo = materialize(32)
                a.binary(.subU, k, .r(thirtyTwo), .r(width))
                a.binary(.subU, u, .r(k), .r(off))
                a.binary(.shl, d + i, .r(s), .r(u))
                a.binary(.ashr, d + i, .r(d + i), .r(k))
                a.select(d + i, width, d + i, zero)
            }
            i += 1
        }
    }

    // MARK: Integer division

    mutating func integerDivide(_ d: Int, _ x: Int, _ y: Int, _ i: Int) {
        let s = reg(x, i)
        let rem = op >= 137
        if op == 134 || op == 137 {
            if isConstant(y) { divideConstant(d, s, constant(y, i), remainder: rem) }
            else { let v = reg(y, i); divide(d, s, v, remainder: rem) }
            return
        }
        if isConstant(y) {
            let k = Int32(bitPattern: constant(y, i))
            if k > 0 && k & (k - 1) == 0 && op == 139 { divideConstant(d, s, UInt32(k), remainder: true); return }
            if k == 1 { if rem { a.immediate(d, 0) } else { a.move(d, s) }; return }
        }
        let v = reg(y, i)
        let p = temp(), q = temp(), sign = temp(), u = temp()
        a.unary(.absnegS, p, IR3Source.r(s).absolute)
        a.unary(.absnegS, q, IR3Source.r(v).absolute)
        divide(d, p, q, remainder: rem)
        if rem { a.binary(.shr, sign, .r(s), .i(31)) }
        else { a.binary(.xor, sign, .r(s), .r(v)); a.binary(.shr, sign, .r(sign), .i(31)) }
        a.unary(.absnegS, u, IR3Source.r(d).negated)
        a.select(d, sign, u, d)
        if op == 139 {
            // Floor modulo takes the sign of the divisor.
            a.binary(.xor, sign, .r(s), .r(v))
            a.binary(.shr, sign, .r(sign), .i(31))
            a.select(sign, d, sign, d)
            a.binary(.addU, u, .r(d), .r(v))
            a.select(d, sign, u, d)
        }
    }

    mutating func divideConstant(_ d: Int, _ s: Int, _ k: UInt32, remainder: Bool) {
        if k == 0 { a.immediate(d, 0); return }
        if k & (k - 1) == 0 {
            if remainder { let m = imm(Int(k - 1)); binary(.and, d, .r(s), m) }
            else if k == 1 { a.move(d, s) }
            else { a.binary(.shr, d, .r(s), .i(k.trailingZeroBitCount)) }
            return
        }
        divide(d, s, materialize(k), remainder: remainder)
    }

    /// Restoring division, one bit per step. `d` may alias `s`.
    mutating func divide(_ d: Int, _ s: Int, _ v: Int, remainder: Bool) {
        let q = temp(), r = temp(), n = temp(), c = temp(), u = temp()
        // Start at the highest set bit.
        a.unary(.clz, n, .r(s))
        a.compare(.u32, .eq, c, .r(s), .i(0))
        let full = materialize(32)
        a.select(n, c, full, n)
        a.binary(.shl, q, .r(s), .r(n))
        a.binary(.subU, n, .r(full), .r(n))
        a.immediate(r, 0)
        let top = a.label(), out = a.label()
        a.bind(top)
        a.compare(.u32, .eq, IR3Assembler.predicate, .r(n), .i(0))
        a.branch(out)
        a.binary(.shr, u, .r(q), .i(31))
        a.binary(.shl, r, .r(r), .i(1))
        a.binary(.or, r, .r(r), .r(u))
        a.binary(.shl, q, .r(q), .i(1))
        a.compare(.u32, .ge, c, .r(r), .r(v))
        a.binary(.subU, u, .r(r), .r(v))
        a.select(r, c, u, r)
        a.binary(.or, q, .r(q), .r(c))
        a.binary(.subU, n, .r(n), .i(1))
        a.jump(top)
        a.bind(out)
        a.move(d, remainder ? r : q)
    }
}
