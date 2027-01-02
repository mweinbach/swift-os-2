// NIST P-256 arithmetic. Field elements stay in Montgomery form, point
// formulas are complete (Renes, Costello, Batina 2016), and scalar
// multiplication touches every table entry, so timing does not follow
// secret values.

/// A 256-bit integer, least significant limb first.
struct CurveLimbs {
    var l0: UInt64, l1: UInt64, l2: UInt64, l3: UInt64
    init(_ a: UInt64 = 0, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) { l0 = a; l1 = b; l2 = c; l3 = d }

    /// Reads up to 32 big-endian bytes.
    init(_ b: UnsafeRawBufferPointer) {
        self.init()
        var i = 0
        while i < b.count && i < 32 {
            let v = UInt64(b[b.count - 1 - i]) << UInt64(8 * (i & 7))
            switch i >> 3 {
            case 0: l0 |= v
            case 1: l1 |= v
            case 2: l2 |= v
            default: l3 |= v
            }
            i += 1
        }
    }

    func store(_ out: UnsafeMutableRawBufferPointer, _ o: Int = 0) {
        Bytes.putBE(l3, width: 8, into: out, at: o); Bytes.putBE(l2, width: 8, into: out, at: o + 8)
        Bytes.putBE(l1, width: 8, into: out, at: o + 16); Bytes.putBE(l0, width: 8, into: out, at: o + 24)
    }

    @inline(__always) static func add(_ a: UInt64, _ b: UInt64) -> (UInt64, UInt64) {
        let s = a &+ b
        return (s, ((a & b) | ((a | b) & ~s)) &>> 63)
    }
    @inline(__always) static func adc(_ a: UInt64, _ b: UInt64, _ c: UInt64) -> (UInt64, UInt64) {
        let (s, c1) = add(a, b), (t, c2) = add(s, c)
        return (t, c1 | c2)
    }
    @inline(__always) static func sbb(_ a: UInt64, _ b: UInt64, _ c: UInt64) -> (UInt64, UInt64) {
        let d = a &- b, e = d &- c
        let b1 = ((~a & b) | (~(a ^ b) & d)) &>> 63, b2 = ((~d & c) | (~(d ^ c) & e)) &>> 63
        return (e, b1 | b2)
    }
    @inline(__always) static func mac(_ t: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64) -> (UInt64, UInt64) {
        let (h, l) = a.multipliedFullWidth(by: b)
        let (s, c1) = add(l, t), (u, c2) = add(s, c)
        return (u, h &+ c1 &+ c2)
    }

    func plus(_ b: CurveLimbs) -> (CurveLimbs, UInt64) {
        let (r0, c0) = Self.add(l0, b.l0), (r1, c1) = Self.adc(l1, b.l1, c0)
        let (r2, c2) = Self.adc(l2, b.l2, c1), (r3, c3) = Self.adc(l3, b.l3, c2)
        return (CurveLimbs(r0, r1, r2, r3), c3)
    }
    func minus(_ b: CurveLimbs) -> (CurveLimbs, UInt64) {
        let (r0, c0) = Self.sbb(l0, b.l0, 0), (r1, c1) = Self.sbb(l1, b.l1, c0)
        let (r2, c2) = Self.sbb(l2, b.l2, c1), (r3, c3) = Self.sbb(l3, b.l3, c2)
        return (CurveLimbs(r0, r1, r2, r3), c3)
    }

    /// All ones when `bit` is 1.
    @inline(__always) static func mask(_ bit: UInt64) -> UInt64 { 0 &- bit }
    /// All ones when `v` is zero.
    @inline(__always) static func zeroMask(_ v: UInt64) -> UInt64 { ((v | (0 &- v)) &>> 63) &- 1 }
    var zero: UInt64 { Self.zeroMask(l0 | l1 | l2 | l3) }
    func equals(_ b: CurveLimbs) -> UInt64 { Self.zeroMask((l0 ^ b.l0) | (l1 ^ b.l1) | (l2 ^ b.l2) | (l3 ^ b.l3)) }
    func below(_ b: CurveLimbs) -> UInt64 { Self.mask(minus(b).1) }

    /// `a` where the mask is set, otherwise `b`.
    static func pick(_ m: UInt64, _ a: CurveLimbs, _ b: CurveLimbs) -> CurveLimbs {
        CurveLimbs((a.l0 & m) | (b.l0 & ~m), (a.l1 & m) | (b.l1 & ~m), (a.l2 & m) | (b.l2 & ~m), (a.l3 & m) | (b.l3 & ~m))
    }

    static func reduce(_ v: CurveLimbs, _ carry: UInt64, _ m: CurveLimbs) -> CurveLimbs {
        let (d, borrow) = v.minus(m)
        return pick(mask(carry | (borrow ^ 1)), d, v)
    }
    func addMod(_ b: CurveLimbs, _ m: CurveLimbs) -> CurveLimbs { let (s, c) = plus(b); return Self.reduce(s, c, m) }
    func subMod(_ b: CurveLimbs, _ m: CurveLimbs) -> CurveLimbs {
        let (d, borrow) = minus(b)
        return d.plus(Self.pick(Self.mask(borrow), m, CurveLimbs())).0
    }

    func nibble(_ i: Int) -> UInt64 {
        let w: UInt64
        switch i >> 4 {
        case 0: w = l0
        case 1: w = l1
        case 2: w = l2
        default: w = l3
        }
        return (w &>> UInt64(4 * (i & 15))) & 15
    }
}

/// A point in homogeneous projective coordinates. Infinity is (0, 1, 0).
struct CurvePoint {
    var x: CurveLimbs, y: CurveLimbs, z: CurveLimbs
}

enum CurveMath {
    static var p: CurveLimbs { CurveLimbs(0xffffffffffffffff, 0x00000000ffffffff, 0x0000000000000000, 0xffffffff00000001) }
    static var n: CurveLimbs { CurveLimbs(0xf3b9cac2fc632551, 0xbce6faada7179e84, 0xffffffffffffffff, 0xffffffff00000000) }
    static var one: CurveLimbs { CurveLimbs(0x0000000000000001, 0xffffffff00000000, 0xffffffffffffffff, 0x00000000fffffffe) }
    static var b: CurveLimbs { CurveLimbs(0xd89cdf6229c4bddf, 0xacf005cd78843090, 0xe5a220abf7212ed6, 0xdc30061d04874834) }
    static var infinity: CurvePoint { CurvePoint(x: CurveLimbs(), y: one, z: CurveLimbs()) }
    static var base: CurvePoint { CurvePoint(x: CurveLimbs(0x79e730d418a9143c, 0x75ba95fc5fedb601, 0x79fb732b77622510, 0x18905f76a53755c6), y: CurveLimbs(0xddf25357ce95560a, 0x8b4ab8e4ba19e45c, 0xd2e88688dd21f325, 0x8571ff1825885d85), z: one) }

    @inline(__always) static func add(_ a: UInt64, _ b: UInt64) -> (UInt64, UInt64) { CurveLimbs.add(a, b) }
    @inline(__always) static func mac(_ t: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64) -> (UInt64, UInt64) { CurveLimbs.mac(t, a, b, c) }
    @inline(__always) static func reduce(_ v: CurveLimbs, _ c: UInt64, _ m: CurveLimbs) -> CurveLimbs { CurveLimbs.reduce(v, c, m) }

    static func fmul(_ a: CurveLimbs, _ b: CurveLimbs) -> CurveLimbs {
        var t0: UInt64 = 0, t1: UInt64 = 0, t2: UInt64 = 0, t3: UInt64 = 0, t4: UInt64 = 0, t5: UInt64 = 0
        var c: UInt64 = 0, q: UInt64 = 0
        c = 0
        (t0, c) = mac(t0, a.l0, b.l0, c)
        (t1, c) = mac(t1, a.l1, b.l0, c)
        (t2, c) = mac(t2, a.l2, b.l0, c)
        (t3, c) = mac(t3, a.l3, b.l0, c)
        (t4, t5) = add(t4, c)
        q = t0
        (_, c) = mac(t0, q, 0xffffffffffffffff, 0)
        (t0, c) = mac(t1, q, 0x00000000ffffffff, c)
        (t1, c) = add(t2, c)
        (t2, c) = mac(t3, q, 0xffffffff00000001, c)
        (t3, c) = add(t4, c)
        t4 = t5 &+ c
        c = 0
        (t0, c) = mac(t0, a.l0, b.l1, c)
        (t1, c) = mac(t1, a.l1, b.l1, c)
        (t2, c) = mac(t2, a.l2, b.l1, c)
        (t3, c) = mac(t3, a.l3, b.l1, c)
        (t4, t5) = add(t4, c)
        q = t0
        (_, c) = mac(t0, q, 0xffffffffffffffff, 0)
        (t0, c) = mac(t1, q, 0x00000000ffffffff, c)
        (t1, c) = add(t2, c)
        (t2, c) = mac(t3, q, 0xffffffff00000001, c)
        (t3, c) = add(t4, c)
        t4 = t5 &+ c
        c = 0
        (t0, c) = mac(t0, a.l0, b.l2, c)
        (t1, c) = mac(t1, a.l1, b.l2, c)
        (t2, c) = mac(t2, a.l2, b.l2, c)
        (t3, c) = mac(t3, a.l3, b.l2, c)
        (t4, t5) = add(t4, c)
        q = t0
        (_, c) = mac(t0, q, 0xffffffffffffffff, 0)
        (t0, c) = mac(t1, q, 0x00000000ffffffff, c)
        (t1, c) = add(t2, c)
        (t2, c) = mac(t3, q, 0xffffffff00000001, c)
        (t3, c) = add(t4, c)
        t4 = t5 &+ c
        c = 0
        (t0, c) = mac(t0, a.l0, b.l3, c)
        (t1, c) = mac(t1, a.l1, b.l3, c)
        (t2, c) = mac(t2, a.l2, b.l3, c)
        (t3, c) = mac(t3, a.l3, b.l3, c)
        (t4, t5) = add(t4, c)
        q = t0
        (_, c) = mac(t0, q, 0xffffffffffffffff, 0)
        (t0, c) = mac(t1, q, 0x00000000ffffffff, c)
        (t1, c) = add(t2, c)
        (t2, c) = mac(t3, q, 0xffffffff00000001, c)
        (t3, c) = add(t4, c)
        t4 = t5 &+ c
        return reduce(CurveLimbs(t0, t1, t2, t3), t4, CurveLimbs(0xffffffffffffffff, 0x00000000ffffffff, 0x0000000000000000, 0xffffffff00000001))
    }

    @inline(__always) static func sq(_ a: CurveLimbs) -> CurveLimbs { fmul(a, a) }
    @inline(__always) static func fadd(_ a: CurveLimbs, _ b: CurveLimbs) -> CurveLimbs { a.addMod(b, p) }
    @inline(__always) static func fsub(_ a: CurveLimbs, _ b: CurveLimbs) -> CurveLimbs { a.subMod(b, p) }
    static func triple(_ a: CurveLimbs) -> CurveLimbs { fadd(fadd(a, a), a) }
    static func enter(_ a: CurveLimbs) -> CurveLimbs { fmul(a, CurveLimbs(0x0000000000000003, 0xfffffffbffffffff, 0xfffffffffffffffe, 0x00000004fffffffd)) }
    static func leave(_ a: CurveLimbs) -> CurveLimbs { fmul(a, CurveLimbs(1)) }
    static func neg(_ a: CurveLimbs) -> CurveLimbs { fsub(CurveLimbs(), a) }

    /// Exponentiation by a public constant.
    static func power(_ a: CurveLimbs, _ e: CurveLimbs) -> CurveLimbs {
        var t1 = a
        let t2 = sq(t1), t3 = fmul(t2, a), t4 = sq(t2), t5 = fmul(t4, a), t6 = sq(t3), t7 = fmul(t6, a)
        let t8 = sq(t4), t9 = fmul(t8, a), t10 = sq(t5), t11 = fmul(t10, a), t12 = sq(t6), t13 = fmul(t12, a)
        let t14 = sq(t7), t15 = fmul(t14, a)
        t1 = one
        var i = 63
        while i >= 0 {
            t1 = sq(sq(sq(sq(t1))))
            switch e.nibble(i) {
            case 1: t1 = fmul(t1, a)
            case 2: t1 = fmul(t1, t2)
            case 3: t1 = fmul(t1, t3)
            case 4: t1 = fmul(t1, t4)
            case 5: t1 = fmul(t1, t5)
            case 6: t1 = fmul(t1, t6)
            case 7: t1 = fmul(t1, t7)
            case 8: t1 = fmul(t1, t8)
            case 9: t1 = fmul(t1, t9)
            case 10: t1 = fmul(t1, t10)
            case 11: t1 = fmul(t1, t11)
            case 12: t1 = fmul(t1, t12)
            case 13: t1 = fmul(t1, t13)
            case 14: t1 = fmul(t1, t14)
            case 15: t1 = fmul(t1, t15)
            default: break
            }
            i -= 1
        }
        return t1
    }

    static func inverse(_ a: CurveLimbs) -> CurveLimbs { power(a, CurveLimbs(0xfffffffffffffffd, 0x00000000ffffffff, 0x0000000000000000, 0xffffffff00000001)) }

    /// x^3 - 3x + b.
    static func curve(_ x: CurveLimbs) -> CurveLimbs { fadd(fsub(fmul(sq(x), x), triple(x)), b) }

    /// A square root and a mask telling whether one exists.
    static func sqrt(_ a: CurveLimbs) -> (CurveLimbs, UInt64) {
        let r = power(a, CurveLimbs(0x0000000000000000, 0x0000000040000000, 0x4000000000000000, 0x3fffffffc0000000))
        return (r, sq(r).equals(a))
    }

    /// The root whose canonical value has the given low bit.
    static func signed(_ y: CurveLimbs, odd: UInt64) -> CurveLimbs {
        CurveLimbs.pick(CurveLimbs.mask((leave(y).l0 ^ odd) & 1), neg(y), y)
    }

    static func sum(_ a: CurvePoint, _ c: CurvePoint) -> CurvePoint {
        var t0 = fmul(a.x, c.x), t1 = fmul(a.y, c.y), t2 = fmul(a.z, c.z)
        let t3 = fsub(fmul(fadd(a.x, a.y), fadd(c.x, c.y)), fadd(t0, t1))
        let t4 = fsub(fmul(fadd(a.y, a.z), fadd(c.y, c.z)), fadd(t1, t2))
        var y3 = fsub(fmul(fadd(a.x, a.z), fadd(c.x, c.z)), fadd(t0, t2))
        var x3 = triple(fsub(y3, fmul(b, t2)))
        var z3 = fsub(t1, x3)
        x3 = fadd(t1, x3)
        t2 = triple(t2)
        y3 = triple(fsub(fsub(fmul(b, y3), t2), t0))
        t0 = fsub(triple(t0), t2)
        t1 = fmul(t4, y3)
        let ry = fadd(fmul(x3, z3), fmul(t0, y3))
        let rx = fsub(fmul(t3, x3), t1)
        z3 = fadd(fmul(t4, z3), fmul(t3, t0))
        return CurvePoint(x: rx, y: ry, z: z3)
    }

    static func double(_ a: CurvePoint) -> CurvePoint {
        var t0 = sq(a.x)
        let t1 = sq(a.y)
        var t2 = sq(a.z)
        var t3 = fmul(a.x, a.y); t3 = fadd(t3, t3)
        var z3 = fmul(a.x, a.z); z3 = fadd(z3, z3)
        var y3 = triple(fsub(fmul(b, t2), z3))
        var x3 = fsub(t1, y3)
        y3 = fmul(x3, fadd(t1, y3))
        x3 = fmul(x3, t3)
        t2 = triple(t2)
        z3 = triple(fsub(fsub(fmul(b, z3), t2), t0))
        t0 = fsub(triple(t0), t2)
        y3 = fadd(y3, fmul(t0, z3))
        t0 = fmul(a.y, a.z); t0 = fadd(t0, t0)
        x3 = fsub(x3, fmul(t0, z3))
        z3 = fmul(t0, t1); z3 = fadd(z3, z3); z3 = fadd(z3, z3)
        return CurvePoint(x: x3, y: y3, z: z3)
    }

    static func pick(_ m: UInt64, _ a: CurvePoint, _ c: CurvePoint) -> CurvePoint {
        CurvePoint(x: CurveLimbs.pick(m, a.x, c.x), y: CurveLimbs.pick(m, a.y, c.y), z: CurveLimbs.pick(m, a.z, c.z))
    }

    static func multiply(_ k: CurveLimbs, _ base: CurvePoint) -> CurvePoint {
        var t = [16 of CurvePoint](repeating: infinity)
        t[1] = base
        var i = 2
        while i < 16 { t[i] = sum(t[i - 1], base); i += 1 }
        var acc = infinity
        var w = 63
        while w >= 0 {
            acc = double(double(double(double(acc))))
            let d = k.nibble(w)
            var s = infinity
            i = 1
            while i < 16 { s = pick(CurveLimbs.zeroMask(d ^ UInt64(i)), t[i], s); i += 1 }
            acc = sum(acc, s)
            w -= 1
        }
        CryptoScratch.wipe(&t)
        return acc
    }

    static func invert(_ a: CurvePoint) -> CurvePoint { CurvePoint(x: a.x, y: neg(a.y), z: a.z) }

    /// Canonical affine coordinates, or nil for infinity.
    static func affine(_ a: CurvePoint) -> (x: CurveLimbs, y: CurveLimbs)? {
        guard a.z.zero == 0 else { return nil }
        let i = inverse(a.z)
        return (leave(fmul(a.x, i)), leave(fmul(a.y, i)))
    }

    static func decode(_ b: UnsafeRawBufferPointer) -> CurvePoint? {
        guard b.count == 64 else { return nil }
        let x = CurveLimbs(Bytes.part(b, 0, 32)), y = CurveLimbs(Bytes.part(b, 32, 32))
        guard x.below(p) & y.below(p) != 0 else { return nil }
        let mx = enter(x), my = enter(y)
        guard curve(mx).equals(sq(my)) != 0 else { return nil }
        return CurvePoint(x: mx, y: my, z: one)
    }

    static func encode(_ a: CurvePoint, _ out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 64, let (x, y) = affine(a) else { return false }
        x.store(out); y.store(out, 32)
        return true
    }

    /// A scalar in 1..<n.
    static func scalar(_ b: UnsafeRawBufferPointer) -> CurveLimbs? {
        guard b.count == 32 else { return nil }
        let k = CurveLimbs(b)
        return k.below(n) & ~k.zero != 0 ? k : nil
    }

    /// Draws a scalar in `least`..<n by rejection.
    static func draw<R: RandomSource>(_ random: inout R, least: UInt64) -> CurveLimbs? {
        CryptoScratch.with(32) { buf in
            var tries = 0
            while tries < 64 {
                guard random.fill(buf) == .success else { return nil }
                let k = CurveLimbs(Bytes.frozen(buf))
                if k.below(n) & ~k.below(CurveLimbs(least)) != 0 { return k }
                tries += 1
            }
            return nil
        }
    }

    /// Simplified SWU with Z = -10. `u` is canonical and below p.
    static func sswu(_ u: CurveLimbs) -> CurvePoint {
        let z = CurveLimbs(0xfffffffffffffff5, 0x0000000affffffff, 0x0000000000000000, 0xfffffff50000000b)
        let mu = enter(u)
        let zu2 = fmul(z, sq(mu))
        let m = fadd(sq(zu2), zu2)
        let t = inverse(m)
        let x1 = CurveLimbs.pick(m.zero, CurveLimbs(0x5c8dc32df0535ba9, 0xc17f77a98c8cf08d, 0x7696788e43f892a0, 0x9868003399c03e24), fmul(CurveLimbs(0x9d899fcb6341949f, 0x8efaac9a7d816585, 0xa1e0b58ea7b5ba47, 0xf410020901826d67), fadd(one, t)))
        let x2 = fmul(zu2, x1)
        let (y1, ok) = sqrt(curve(x1))
        let (y2, _) = sqrt(curve(x2))
        return CurvePoint(x: CurveLimbs.pick(ok, x1, x2), y: signed(CurveLimbs.pick(ok, y1, y2), odd: u.l0), z: one)
    }
}

public enum CurveP256 {
    /// Draws a valid private key and derives its public key.
    public static func generate<R: RandomSource>(_ random: inout R, privateKey: UnsafeMutableRawBufferPointer,
                                                 publicKey: UnsafeMutableRawBufferPointer) -> Bool {
        guard privateKey.count == 32, publicKey.count == 64, var k = CurveMath.draw(&random, least: 1) else { return false }
        defer { CryptoScratch.wipe(&k) }
        guard CurveMath.encode(CurveMath.multiply(k, CurveMath.base), publicKey) else { return false }
        k.store(privateKey)
        return true
    }

    public static func publicKey(privateKey: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 64, var k = CurveMath.scalar(privateKey) else { return false }
        defer { CryptoScratch.wipe(&k) }
        return CurveMath.encode(CurveMath.multiply(k, CurveMath.base), out)
    }

    public static func isValid(publicKey: UnsafeRawBufferPointer) -> Bool { CurveMath.decode(publicKey) != nil }

    /// ECDH: 32-byte X coordinate. Rejects invalid peer keys.
    public static func sharedSecret(privateKey: UnsafeRawBufferPointer, peer: UnsafeRawBufferPointer,
                                    into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 32, let q = CurveMath.decode(peer), var k = CurveMath.scalar(privateKey) else { return false }
        defer { CryptoScratch.wipe(&k) }
        guard let (x, _) = CurveMath.affine(CurveMath.multiply(k, q)) else { return false }
        x.store(out)
        return true
    }

    // MARK: Point and scalar operations for password-authenticated exchange

    /// Writes the field prime p.
    public static func prime(into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 32 else { return false }
        CurveMath.p.store(out); return true
    }

    /// k * point. Fails when k is outside 1..<n.
    public static func multiply(_ k: UnsafeRawBufferPointer, _ point: UnsafeRawBufferPointer,
                                into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 64, let q = CurveMath.decode(point), var s = CurveMath.scalar(k) else { return false }
        defer { CryptoScratch.wipe(&s) }
        return CurveMath.encode(CurveMath.multiply(s, q), out)
    }

    /// a + b. Fails when the sum is infinity.
    public static func add(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer,
                           into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 64, let p = CurveMath.decode(a), let q = CurveMath.decode(b) else { return false }
        return CurveMath.encode(CurveMath.sum(p, q), out)
    }

    public static func negate(_ a: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 64, let p = CurveMath.decode(a) else { return false }
        return CurveMath.encode(CurveMath.invert(p), out)
    }

    /// The point with this x and the requested parity of y.
    public static func decompress(x: UnsafeRawBufferPointer, odd: Bool, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard x.count == 32, out.count == 64 else { return false }
        let v = CurveLimbs(x)
        guard v.below(CurveMath.p) != 0 else { return false }
        let (y, ok) = CurveMath.sqrt(CurveMath.curve(CurveMath.enter(v)))
        guard ok != 0 else { return false }
        v.store(out)
        CurveMath.leave(CurveMath.signed(y, odd: odd ? 1 : 0)).store(out, 32)
        return true
    }

    /// Maps up to 64 big-endian bytes, reduced mod p, onto the curve with
    /// simplified SWU (Z = -10).
    public static func mapToCurve(_ u: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard u.count > 0, u.count <= 64, out.count == 64 else { return false }
        let split = max(0, u.count - 32)
        let low = CurveLimbs.reduce(CurveLimbs(Bytes.rest(u, from: split)), 0, CurveMath.p)
        let high = CurveLimbs.reduce(CurveLimbs(Bytes.part(u, 0, split)), 0, CurveMath.p)
        // Montgomery-multiplying by R^2 scales by 2^256.
        let v = CurveMath.fadd(CurveMath.enter(high), low)
        return CurveMath.encode(CurveMath.sswu(v), out)
    }

    /// (a + b) mod n for scalars below n.
    public static func addScalars(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer,
                                  into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard a.count == 32, b.count == 32, out.count == 32 else { return false }
        let x = CurveLimbs(a), y = CurveLimbs(b)
        guard x.below(CurveMath.n) & y.below(CurveMath.n) != 0 else { return false }
        x.addMod(y, CurveMath.n).store(out)
        return true
    }

    /// Whether 1 < k < n, the range SAE allows for commit scalars.
    public static func isCommitScalar(_ k: UnsafeRawBufferPointer) -> Bool {
        guard k.count == 32 else { return false }
        let v = CurveLimbs(k)
        return v.below(CurveMath.n) & ~v.below(CurveLimbs(2)) != 0
    }

    /// (k mod (n - 1)) + 1.
    public static func reduceScalar(_ k: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard k.count == 32, out.count == 32 else { return false }
        let v = CurveLimbs.reduce(CurveLimbs(k), 0, CurveLimbs(0xf3b9cac2fc632550, 0xbce6faada7179e84, 0xffffffffffffffff, 0xffffffff00000000))
        v.plus(CurveLimbs(1)).0.store(out)
        return true
    }
}
