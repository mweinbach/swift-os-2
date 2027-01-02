import SwiftOSDriverCore

/// The GLSL.std.450 instruction set.
extension SPIRVContext {
    mutating func add(_ d: Int, _ x: Int, _ y: Int) { a.binary(.addF, d, .r(x), .r(y)) }
    mutating func sub(_ d: Int, _ x: Int, _ y: Int) { a.binary(.addF, d, .r(x), IR3Source.r(y).negated) }
    mutating func mul(_ d: Int, _ x: Int, _ y: Int) { a.binary(.mulF, d, .r(x), .r(y)) }
    // Constants take labels: overloading on Float would let whole-number
    // literals pass as registers.
    mutating func mul(_ d: Int, _ x: Int, by k: Float) { let s = float(k); a.binary(.mulF, d, .r(x), s) }
    mutating func add(_ d: Int, _ x: Int, plus k: Float) { let s = float(k); a.binary(.addF, d, .r(x), s) }
    /// d = x * y + z
    mutating func mad(_ d: Int, _ x: Int, _ y: Int, _ z: Int) { a.ternary(.madF, d, x, y, z) }
    mutating func mad(_ d: Int, _ x: Int, _ y: Int, plus z: Float) { let k = floatReg(z); a.ternary(.madF, d, x, y, k) }
    mutating func mad(_ d: Int, _ x: Int, by y: Float, plus z: Float) { let k = floatReg(y), m = floatReg(z); a.ternary(.madF, d, x, k, m) }
    mutating func fract(_ d: Int, _ x: Int, _ u: Int) { a.unary(.floorF, u, .r(x)); sub(d, x, u) }

    mutating func eachExtended(_ o: IR3ALU) {
        let n = size(id(1)), d = define()
        var i = 0
        while i < n { let x = src(id(5), i), y = src(id(6), i); binary(o, d + i, x, y); i += 1 }
    }

    mutating func eachUnary(_ o: IR3ALU, _ mode: Int = 0) {
        let n = size(id(1)), d = define()
        var i = 0
        while i < n {
            let x = IR3Source.r(reg(id(5), i))
            a.unary(o, d + i, mode == 1 ? x.absolute : x)
            i += 1
        }
    }

    mutating func eachSpecial(_ o: IR3SFU, before: Float = 1, after: Float = 1) {
        let n = size(id(1)), d = define()
        var i = 0
        while i < n {
            var x = reg(id(5), i)
            if before != 1 { mul(d + i, x, by: before); x = d + i }
            a.special(o, d + i, x)
            if after != 1 { mul(d + i, d + i, by: after) }
            i += 1
        }
    }

    /// Wraps an angle into [-pi, pi], the range the hardware accepts.
    mutating func wrap(_ d: Int, _ x: Int, _ u: Int) {
        mad(d, x, by: 0.15915494, plus: 0.5)
        fract(d, d, u)
        mad(d, d, by: 6.2831853, plus: -3.14159265)
    }

    mutating func extended() {
        guard id(3) == glsl && glsl != 0 else { fail(.unsupported); return }
        let f = w(4), n = size(id(1)), x = id(5), y = id(6), z = id(7)
        switch f {
        case 1, 2: eachUnary(.roundEvenF)
        case 3: eachUnary(.truncF)
        case 4: eachUnary(.absnegF, 1)
        case 5: eachUnary(.absnegS, 1)
        case 6: eachUnary(.signF)
        case 8: eachUnary(.floorF)
        case 9: eachUnary(.ceilF)
        case 27: eachSpecial(.exp2, before: 1.4426950)
        case 28: eachSpecial(.log2, after: 0.6931472)
        case 29: eachSpecial(.exp2)
        case 30: eachSpecial(.log2)
        case 31: eachSpecial(.sqrt)
        case 32: eachSpecial(.rsq)
        case 37, 79: eachExtended(.minF)
        case 38: eachExtended(.minU)
        case 39: eachExtended(.minS)
        case 40, 80: eachExtended(.maxF)
        case 41: eachExtended(.maxU)
        case 42: eachExtended(.maxS)
        case 66, 67, 69:
            let m = count(x), d = define()
            var s = regs(x)
            let u = temp()
            if f == 67 {
                let v = regs(y), e = temp(m)
                var i = 0
                while i < m { sub(e + i, s + i, v + i); i += 1 }
                s = e
            }
            if f == 69 {
                dot(u, s, s, m)
                a.special(.rsq, u, u)
                var i = 0
                while i < m { mul(d + i, s + i, u); i += 1 }
            } else if m == 1 { a.unary(.absnegF, d, IR3Source.r(s).absolute) }
            else { dot(u, s, s, m); a.special(.sqrt, d, u) }
        case 68:
            let s = regs(x), v = regs(y), d = define(), u = temp()
            var i = 0
            while i < 3 {
                let j = (i + 1) % 3, k = (i + 2) % 3
                mul(u, s + k, v + j)
                a.unary(.absnegF, u, IR3Source.r(u).negated)
                mad(d + i, s + j, v + k, u)
                i += 1
            }
        case 70:
            let s = regs(x), v = regs(y), r = regs(z), d = define(), u = temp(), c = temp()
            dot(u, r, v, n)
            compare(.f32, .lt, c, .r(u), float(0))
            var i = 0
            while i < n { a.unary(.absnegF, u, IR3Source.r(s + i).negated); a.select(d + i, c, s + i, u); i += 1 }
        case 71:
            let s = regs(x), v = regs(y), d = define(), u = temp()
            dot(u, v, s, n)
            mul(u, u, by: -2)
            var i = 0
            while i < n { mad(d + i, v + i, u, s + i); i += 1 }
        case 72:
            let s = regs(x), v = regs(y), e = reg(z), d = define(), u = temp(), k = temp(), c = temp()
            dot(u, v, s, n)
            mul(k, u, u)
            a.binary(.addF, k, float(1), IR3Source.r(k).negated)
            mul(k, k, e); mul(k, k, e)
            a.binary(.addF, k, float(1), IR3Source.r(k).negated)
            compare(.f32, .ge, c, .r(k), float(0))
            a.special(.sqrt, k, k)
            mad(u, e, u, k)
            a.unary(.absnegF, u, IR3Source.r(u).negated)
            let zero = materialize(0)
            var i = 0
            while i < n { mul(d + i, s + i, e); mad(d + i, v + i, u, d + i); a.select(d + i, c, d + i, zero); i += 1 }
        case 55:
            let s = regs(x), d = define(), u = temp(), k = floatReg(255)
            a.immediate(d, 0)
            var i = 0
            while i < 4 {
                a.binary(.maxF, u, .r(s + i), .r(s + i), saturate: true)
                mad(u, u, k, plus: 0.5)
                a.move(u, u, from: .f32, to: .u32)
                if i > 0 { a.binary(.shl, u, .r(u), .i(i * 8)) }
                a.binary(.or, d, .r(d), .r(u))
                i += 1
            }
        case 64:
            let s = reg(x), d = define()
            var i = 0
            while i < 4 {
                a.binary(.shr, d + i, .r(s), .i(i * 8))
                a.binary(.and, d + i, .r(d + i), .i(255))
                a.move(d + i, d + i, from: .u32, to: .f32)
                mul(d + i, d + i, by: 1.0 / 255)
                i += 1
            }
        default:
            let d = define()
            var i = 0
            while i < n && ok {
                let u = temp(), v = temp()
                scalarExtended(f, d + i, i, u, v)
                releaseTemps()
                i += 1
            }
        }
    }

    mutating func scalarExtended(_ f: Int, _ d: Int, _ i: Int, _ u: Int, _ v: Int) {
        let x = id(5), y = id(6), z = id(7)
        let s = reg(x, i)
        switch f {
        case 7:
            a.compare(.s32, .gt, u, .r(s), .i(0))
            a.compare(.s32, .lt, v, .r(s), .i(0))
            a.binary(.subU, d, .r(u), .r(v))
        case 10: fract(d, s, u)
        case 11: mul(d, s, by: 0.017453292)
        case 12: mul(d, s, by: 57.29578)
        case 13, 14:
            wrap(u, s, v)
            a.special(f == 13 ? .sin : .cos, d, u)
        case 15:
            wrap(u, s, v)
            a.special(.cos, v, u)
            a.special(.sin, d, u)
            a.special(.rcp, v, v)
            mul(d, d, v)
        case 16, 17:
            // acos(x) ~ sqrt(1 - |x|) * polynomial(|x|)
            a.unary(.absnegF, u, IR3Source.r(s).absolute)
            mad(v, u, by: -0.0187293, plus: 0.0742610)
            mad(v, v, u, plus: -0.2121144)
            mad(v, v, u, plus: 1.5707288)
            a.binary(.addF, u, float(1), IR3Source.r(u).negated)
            a.special(.sqrt, u, u)
            mul(v, v, u)
            let pi = floatReg(.pi), c = temp()
            sub(u, pi, v)
            compare(.f32, .lt, c, .r(s), float(0))
            a.select(d, c, u, v)
            if f == 16 { a.binary(.addF, d, .r(floatReg(.pi / 2)), IR3Source.r(d).negated) }
        case 18: arctan(d, s, floatReg(1), u, v)
        case 19, 20, 21:
            if f == 21 {
                // tanh(x) = 1 - 2 / (exp(2x) + 1)
                let lo = float(-20), hi = float(20)
                a.binary(.maxF, u, .r(s), lo); a.binary(.minF, u, .r(u), hi)
                mul(u, u, by: 2.8853901)
                a.special(.exp2, u, u)
                add(u, u, plus: 1)
                a.special(.rcp, u, u)
                mad(d, u, by: -2, plus: 1)
            } else {
                mul(u, s, by: 1.4426950)
                a.special(.exp2, u, u)
                a.special(.rcp, v, u)
                if f == 19 { sub(d, u, v) } else { add(d, u, v) }
                mul(d, d, by: 0.5)
            }
        case 25: let t = reg(y, i); arctan(d, s, t, u, v)
        case 26:
            let t = reg(y, i)
            a.special(.log2, u, s)
            mul(u, u, t)
            a.special(.exp2, d, u)
        case 43, 44, 45, 81:
            let lo = src(y, i), hi = src(z, i)
            binary(f == 44 ? .maxU : f == 45 ? .maxS : .maxF, d, .r(s), lo)
            binary(f == 44 ? .minU : f == 45 ? .minS : .minF, d, .r(d), hi)
        case 46:
            let t = reg(y, i), k = reg(z, i)
            sub(u, t, s)
            mad(d, u, k, s)
        case 48:
            let t = src(y, i)
            compare(.f32, .ge, d, t, .r(s))
            a.move(d, d, from: .u32, to: .f32)
        case 49:
            let t = reg(y, i), k = reg(z, i)
            sub(u, t, s)
            a.special(.rcp, u, u)
            sub(v, k, s)
            a.binary(.mulF, u, .r(u), .r(v), saturate: true)
            mad(v, u, by: -2, plus: 3)
            mul(u, u, u)
            mul(d, u, v)
        case 50:
            let t = reg(y, i), k = reg(z, i)
            mad(d, s, t, k)
        case 73:
            a.unary(.bitReverse, u, .r(s))
            a.unary(.clz, d, .r(u))
        case 74, 75:
            // Both counts are -1 when there is no such bit.
            a.unary(f == 74 ? .clzS : .clz, u, .r(s))
            a.binary(.subU, d, .r(materialize(31)), .r(u))
            a.compare(.s32, .ge, v, .r(u), .i(0))
            a.select(d, v, d, u)
        default: fail(.unsupported)
        }
    }

    /// atan2(y, x).
    mutating func arctan(_ d: Int, _ y: Int, _ x: Int, _ u: Int, _ v: Int) {
        let c = temp(), t = temp(), t2 = temp()
        a.binary(.minF, u, IR3Source.r(x).absolute, IR3Source.r(y).absolute)
        a.binary(.maxF, v, IR3Source.r(x).absolute, IR3Source.r(y).absolute)
        a.binary(.maxF, t2, .r(v), .r(floatReg(1e-30)))
        a.special(.rcp, t2, t2)
        mul(t, u, t2)
        mul(t2, t, t)
        mad(u, t2, by: -0.0464964749, plus: 0.15931422)
        mad(u, u, t2, plus: -0.327622764)
        mul(u, u, t2)
        mad(u, u, t, t)
        a.compare(.f32, .gt, c, IR3Source.r(y).absolute, IR3Source.r(x).absolute)
        a.binary(.addF, v, .r(floatReg(.pi / 2)), IR3Source.r(u).negated)
        a.select(u, c, v, u)
        compare(.f32, .lt, c, .r(x), float(0))
        a.binary(.addF, v, .r(floatReg(.pi)), IR3Source.r(u).negated)
        a.select(u, c, v, u)
        compare(.f32, .lt, c, .r(y), float(0))
        a.unary(.absnegF, v, IR3Source.r(u).negated)
        a.select(d, c, v, u)
    }
}
