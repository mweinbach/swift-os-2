// AES-128 and the modes Wi-Fi uses. The S-box is computed arithmetically
// on eight bytes at a time, so no memory access depends on secrets.

/// A 128-bit block in standard byte order: `hi` holds bytes 0...7.
struct CryptoBlock: Equatable {
    var hi: UInt64 = 0
    var lo: UInt64 = 0

    init(hi: UInt64 = 0, lo: UInt64 = 0) { self.hi = hi; self.lo = lo }
    init(_ b: UnsafeRawBufferPointer, _ o: Int = 0) {
        hi = Bytes.be64(b, o) ?? 0; lo = Bytes.be64(b, o + 8) ?? 0
    }
    /// Up to 16 bytes, zero padded.
    init(partial b: UnsafeRawBufferPointer, _ o: Int, _ n: Int) {
        var i = 0
        while i < n && i < 16 { self[i] = b[o + i]; i += 1 }
    }
    subscript(_ i: Int) -> UInt8 {
        get { UInt8(truncatingIfNeeded: (i < 8 ? hi : lo) >> UInt64(56 - 8 * (i & 7))) }
        set {
            let s = UInt64(56 - 8 * (i & 7)), m = ~(UInt64(0xff) << s), v = UInt64(newValue) << s
            if i < 8 { hi = (hi & m) | v } else { lo = (lo & m) | v }
        }
    }
    func store(_ b: UnsafeMutableRawBufferPointer, _ o: Int = 0) {
        Bytes.putBE(hi, width: 8, into: b, at: o); Bytes.putBE(lo, width: 8, into: b, at: o + 8)
    }
    static func ^ (a: CryptoBlock, b: CryptoBlock) -> CryptoBlock { CryptoBlock(hi: a.hi ^ b.hi, lo: a.lo ^ b.lo) }

    /// Doubling in GF(2^128) as CMAC defines it.
    var doubled: CryptoBlock {
        CryptoBlock(hi: hi << 1 | lo >> 63, lo: (lo << 1) ^ (0x87 & (0 &- (hi >> 63))))
    }
}

/// Expanded AES-128 key.
struct CryptoAES {
    var keys = [11 of CryptoBlock](repeating: CryptoBlock())

    init(_ key: UnsafeRawBufferPointer) {
        var k = CryptoBlock(key)
        keys[0] = k
        var rcon: UInt32 = 1
        var r = 1
        while r <= 10 {
            var w0 = UInt32(truncatingIfNeeded: k.hi >> 32), w1 = UInt32(truncatingIfNeeded: k.hi)
            var w2 = UInt32(truncatingIfNeeded: k.lo >> 32), w3 = UInt32(truncatingIfNeeded: k.lo)
            let t = UInt32(truncatingIfNeeded: Self.sub(UInt64(w3 << 8 | w3 >> 24))) ^ rcon << 24
            w0 ^= t; w1 ^= w0; w2 ^= w1; w3 ^= w2
            k = CryptoBlock(hi: UInt64(w0) << 32 | UInt64(w1), lo: UInt64(w2) << 32 | UInt64(w3))
            keys[r] = k
            rcon = UInt32(truncatingIfNeeded: Self.xtime(UInt64(rcon)))
            r += 1
        }
    }

    mutating func wipe() { CryptoScratch.wipe(&keys) }

    // MARK: Byte-parallel arithmetic

    static var ones: UInt64 { 0x0101_0101_0101_0101 }
    static var low7: UInt64 { 0x7f7f_7f7f_7f7f_7f7f }

    @inline(__always) static func xtime(_ x: UInt64) -> UInt64 {
        ((x & low7) &<< 1) ^ (((x &>> 7) & ones) &* 0x1b)
    }

    @inline(__always) static func rotl(_ x: UInt64, _ n: UInt64) -> UInt64 {
        let m = (0xff &>> n) &* ones
        return ((x & m) &<< n) | ((x &>> (8 &- n)) & ((0xff &>> (8 &- n)) &* ones))
    }

    static func mul(_ a: UInt64, _ b: UInt64) -> UInt64 {
        var x = a, r: UInt64 = 0, i: UInt64 = 0
        while i < 8 {
            r ^= x & (((b &>> i) & ones) &* 0xff)
            x = xtime(x)
            i &+= 1
        }
        return r
    }

    /// x^254 in each byte.
    static func inverse(_ x: UInt64) -> UInt64 {
        let x2 = mul(x, x), x3 = mul(x2, x), x6 = mul(x3, x3), x12 = mul(x6, x6), x15 = mul(x12, x3)
        let x30 = mul(x15, x15), x60 = mul(x30, x30), x120 = mul(x60, x60)
        let x126 = mul(x120, x6)
        return mul(mul(x126, x126), x2)
    }

    static func sub(_ x: UInt64) -> UInt64 {
        let v = inverse(x)
        return v ^ rotl(v, 1) ^ rotl(v, 2) ^ rotl(v, 3) ^ rotl(v, 4) ^ 0x6363_6363_6363_6363
    }

    static func unsub(_ x: UInt64) -> UInt64 {
        inverse(rotl(x, 1) ^ rotl(x, 3) ^ rotl(x, 6) ^ 0x0505_0505_0505_0505)
    }

    // MARK: Rounds

    /// Moves row r left by r columns (or right when `back`).
    static func shift(_ s: CryptoBlock, back: Bool) -> CryptoBlock {
        let one: UInt64 = 0x00ff_0000_00ff_0000, three: UInt64 = 0x0000_00ff_0000_00ff
        let keep: UInt64 = 0xff00_0000_ff00_0000, half: UInt64 = 0x0000_ff00_0000_ff00
        let l = back ? three : one, r = back ? one : three
        func left(_ x: UInt64, _ y: UInt64) -> UInt64 { ((x &<< 32) | (y &>> 32)) & l }
        func right(_ x: UInt64, _ y: UInt64) -> UInt64 { ((x &>> 32) | (y &<< 32)) & r }
        return CryptoBlock(hi: (s.hi & keep) | (s.lo & half) | left(s.hi, s.lo) | right(s.hi, s.lo),
                           lo: (s.lo & keep) | (s.hi & half) | left(s.lo, s.hi) | right(s.lo, s.hi))
    }

    @inline(__always) static func rows(_ x: UInt64, _ n: UInt64) -> UInt64 {
        // Rotates each 32-bit column left by n bits.
        ((x &<< n) & ((0xffff_ffff &<< n & 0xffff_ffff) &* 0x1_0000_0001))
            | ((x &>> (32 &- n)) & ((0xffff_ffff &>> (32 &- n)) &* 0x1_0000_0001))
    }

    static func mix(_ x: UInt64) -> UInt64 {
        let x1 = rows(x, 8), x2 = rows(x, 16), x3 = rows(x, 24)
        return xtime(x ^ x1) ^ x1 ^ x2 ^ x3
    }

    static func unmix(_ x: UInt64) -> UInt64 {
        // Pre-multiplying by {5,0,4,0} turns the inverse into the forward mix.
        let t = xtime(xtime(x ^ rows(x, 16)))
        return mix(x ^ t)
    }

    func encrypt(_ input: CryptoBlock) -> CryptoBlock {
        var s = input ^ keys[0]
        var r = 1
        while r <= 10 {
            s = Self.shift(CryptoBlock(hi: Self.sub(s.hi), lo: Self.sub(s.lo)), back: false)
            if r < 10 { s = CryptoBlock(hi: Self.mix(s.hi), lo: Self.mix(s.lo)) }
            s = s ^ keys[r]
            r += 1
        }
        return s
    }

    func decrypt(_ input: CryptoBlock) -> CryptoBlock {
        var s = input ^ keys[10]
        var r = 9
        while r >= 0 {
            s = Self.shift(s, back: true)
            s = CryptoBlock(hi: Self.unsub(s.hi), lo: Self.unsub(s.lo)) ^ keys[r]
            if r > 0 { s = CryptoBlock(hi: Self.unmix(s.hi), lo: Self.unmix(s.lo)) }
            r -= 1
        }
        return s
    }
}

/// Incremental AES-CMAC.
struct CryptoCMAC {
    var aes: CryptoAES
    var chain = CryptoBlock()
    var pending = [16 of UInt8](repeating: 0)
    var filled = 0

    init(_ key: UnsafeRawBufferPointer) { aes = CryptoAES(key) }

    private func take() -> CryptoBlock { withUnsafeBytes(of: pending) { CryptoBlock($0) } }

    mutating func update(_ d: UnsafeRawBufferPointer) {
        var i = 0
        while i < d.count {
            // The last block is held back for the final subkey.
            if filled == 16 { chain = aes.encrypt(chain ^ take()); filled = 0 }
            pending[filled] = d[i]; filled += 1; i += 1
        }
    }

    mutating func finish() -> CryptoBlock {
        var k = aes.encrypt(CryptoBlock()).doubled
        if filled < 16 {
            k = k.doubled
            pending[filled] = 0x80
            var i = filled + 1
            while i < 16 { pending[i] = 0; i += 1 }
        }
        let out = aes.encrypt(chain ^ take() ^ k)
        aes.wipe(); CryptoScratch.wipe(&pending)
        return out
    }
}

public extension RadioCrypto {
    /// RFC 3394 key wrap. `out` is 8 bytes longer than `plain`.
    static func aesWrap(key: UnsafeRawBufferPointer, _ plain: UnsafeRawBufferPointer,
                        into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard key.count == 16, plain.count >= 16, plain.count % 8 == 0, plain.count <= 1 << 16,
              out.count == plain.count + 8 else { return false }
        var aes = CryptoAES(key)
        defer { aes.wipe() }
        _ = Bytes.move(plain, into: out, at: 8)
        let n = plain.count / 8
        var a: UInt64 = 0xa6a6_a6a6_a6a6_a6a6
        var j = 0
        while j < 6 {
            var i = 1
            while i <= n {
                let b = aes.encrypt(CryptoBlock(hi: a, lo: Bytes.be64(Bytes.frozen(out), i * 8) ?? 0))
                a = b.hi ^ UInt64(n * j + i)
                Bytes.putBE(b.lo, width: 8, into: out, at: i * 8)
                i += 1
            }
            j += 1
        }
        Bytes.putBE(a, width: 8, into: out, at: 0)
        return true
    }

    /// RFC 3394 key unwrap. `out` is 8 bytes shorter than `wrapped` and is
    /// cleared when the integrity check fails.
    static func aesUnwrap(key: UnsafeRawBufferPointer, _ wrapped: UnsafeRawBufferPointer,
                          into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard key.count == 16, wrapped.count >= 24, wrapped.count % 8 == 0, wrapped.count <= (1 << 16) + 8,
              out.count == wrapped.count - 8 else { return false }
        var aes = CryptoAES(key)
        defer { aes.wipe() }
        var a = Bytes.be64(wrapped, 0) ?? 0
        _ = Bytes.move(Bytes.rest(wrapped, from: 8), into: out)
        let n = out.count / 8
        var j = 5
        while j >= 0 {
            var i = n
            while i >= 1 {
                let o = (i - 1) * 8
                let b = aes.decrypt(CryptoBlock(hi: a ^ UInt64(n * j + i), lo: Bytes.be64(Bytes.frozen(out), o) ?? 0))
                a = b.hi
                Bytes.putBE(b.lo, width: 8, into: out, at: o)
                i -= 1
            }
            j -= 1
        }
        guard CryptoBlock.same(a, 0xa6a6_a6a6_a6a6_a6a6) else { CryptoScratch.wipe(out); return false }
        return true
    }

    /// AES-CCM with a 13-byte nonce and an 8-byte tag, as CCMP uses it.
    /// `out` receives the ciphertext followed by the tag.
    static func ccmSeal(key: UnsafeRawBufferPointer, nonce: UnsafeRawBufferPointer, aad: UnsafeRawBufferPointer,
                        _ plain: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard key.count == 16, nonce.count == 13, aad.count < 0xff00, plain.count <= 0xffff,
              out.count == plain.count + 8 else { return false }
        var aes = CryptoAES(key)
        defer { aes.wipe() }
        let tag = ccmTag(aes, nonce, aad, plain)
        ccmStream(aes, nonce, plain, out)
        Bytes.putBE(tag, width: 8, into: out, at: plain.count)
        return true
    }

    /// Opens `sealed` (ciphertext and tag). `out` is cleared on failure.
    static func ccmOpen(key: UnsafeRawBufferPointer, nonce: UnsafeRawBufferPointer, aad: UnsafeRawBufferPointer,
                        _ sealed: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard key.count == 16, nonce.count == 13, aad.count < 0xff00, sealed.count >= 8, sealed.count <= 0xffff + 8,
              out.count == sealed.count - 8 else { return false }
        var aes = CryptoAES(key)
        defer { aes.wipe() }
        let expected = Bytes.be64(sealed, out.count) ?? 0
        ccmStream(aes, nonce, Bytes.part(sealed, 0, out.count), out)
        guard CryptoBlock.same(ccmTag(aes, nonce, aad, Bytes.frozen(out)), expected) else {
            CryptoScratch.wipe(out); return false
        }
        return true
    }
}

extension CryptoBlock {
    @inline(never) static func same(_ a: UInt64, _ b: UInt64) -> Bool {
        let d = a ^ b
        return ((d | (0 &- d)) >> 63) == 0
    }
}

extension RadioCrypto {
    static func ccmBlock(_ flags: UInt8, _ nonce: UnsafeRawBufferPointer, _ n: Int) -> CryptoBlock {
        var b = CryptoBlock(partial: nonce, 0, 13)
        b = CryptoBlock(hi: UInt64(flags) << 56 | b.hi >> 8, lo: b.hi << 56 | b.lo >> 8 | UInt64(n))
        return b
    }

    static func ccmTag(_ aes: CryptoAES, _ nonce: UnsafeRawBufferPointer, _ aad: UnsafeRawBufferPointer,
                       _ plain: UnsafeRawBufferPointer) -> UInt64 {
        var x = aes.encrypt(ccmBlock(aad.count > 0 ? 0x59 : 0x19, nonce, plain.count))
        if aad.count > 0 {
            var b = CryptoBlock(hi: UInt64(aad.count) << 48)
            var fill = 2, i = 0
            while i < aad.count {
                if fill == 16 { x = aes.encrypt(x ^ b); b = CryptoBlock(); fill = 0 }
                b[fill] = aad[i]; fill += 1; i += 1
            }
            x = aes.encrypt(x ^ b)
        }
        var o = 0
        while o < plain.count { x = aes.encrypt(x ^ CryptoBlock(partial: plain, o, plain.count - o)); o += 16 }
        return (x ^ aes.encrypt(ccmBlock(1, nonce, 0))).hi
    }

    static func ccmStream(_ aes: CryptoAES, _ nonce: UnsafeRawBufferPointer, _ input: UnsafeRawBufferPointer,
                          _ out: UnsafeMutableRawBufferPointer) {
        var o = 0
        while o < input.count {
            let s = aes.encrypt(ccmBlock(1, nonce, o / 16 + 1))
            var i = 0
            while i < 16 && o + i < input.count { out[o + i] = input[o + i] ^ s[i]; i += 1 }
            o += 16
        }
    }
}
