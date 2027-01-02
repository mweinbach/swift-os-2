// SHA-1 and SHA-256, HMAC, and the key derivation functions built on them.

/// Zeroed scratch memory on the stack that is wiped afterwards.
enum CryptoScratch {
    /// At most 256 bytes.
    @inline(__always)
    static func with<R>(_ n: Int, _ body: (UnsafeMutableRawBufferPointer) -> R) -> R {
        var m = [32 of UInt64](repeating: 0)
        return withUnsafeMutableBytes(of: &m) { all in
            let b = Bytes.part(all, 0, n)
            let r = body(b)
            CryptoScratch.wipe(b)
            return r
        }
    }

    /// At most 1024 bytes.
    @inline(__always)
    static func large<R>(_ n: Int, _ body: (UnsafeMutableRawBufferPointer) -> R) -> R {
        var m = [128 of UInt64](repeating: 0)
        return withUnsafeMutableBytes(of: &m) { all in
            let b = Bytes.part(all, 0, n)
            let r = body(b)
            CryptoScratch.wipe(b)
            return r
        }
    }

    /// Kept out of line so the stores are not optimized away.
    @inline(never)
    static func wipe(_ b: UnsafeMutableRawBufferPointer) { Bytes.zero(b) }

    @inline(never)
    static func wipe<T>(_ v: inout T) { withUnsafeMutableBytes(of: &v) { Bytes.zero($0) } }
}

/// Incremental SHA-1 or SHA-256.
struct CryptoHasher {
    let kind: RadioHash
    var state = [8 of UInt32](repeating: 0)
    var block = [64 of UInt8](repeating: 0)
    var filled = 0
    var total: UInt64 = 0

    init(_ kind: RadioHash) {
        self.kind = kind
        switch kind {
        case .sha1:
            state = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0, 0, 0, 0]
        case .sha256:
            state = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        }
    }

    mutating func update(_ data: UnsafeRawBufferPointer) {
        guard data.count > 0, let src = data.baseAddress else { return }
        total &+= UInt64(data.count)
        var at = 0
        if filled > 0 {
            at = min(64 - filled, data.count)
            let f = filled
            withUnsafeMutableBytes(of: &block) { ($0.baseAddress! + f).copyMemory(from: src, byteCount: at) }
            filled += at
            guard filled == 64 else { return }
            compressBlock()
            filled = 0
        }
        if data.count - at >= 64 {
            let k = kind
            var o = at
            withUnsafeMutableBytes(of: &state) { s in
                let sp = s.baseAddress!.assumingMemoryBound(to: UInt32.self)
                withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 16) { w in
                    while data.count - o >= 64 {
                        Self.load(src + o, w.baseAddress!)
                        Self.compress(k, sp, w.baseAddress!)
                        o += 64
                    }
                    CryptoScratch.wipe(UnsafeMutableRawBufferPointer(w))
                }
            }
            at = o
        }
        let rest = data.count - at
        if rest > 0 {
            let o = at
            withUnsafeMutableBytes(of: &block) { $0.baseAddress!.copyMemory(from: src + o, byteCount: rest) }
            filled = rest
        }
    }

    mutating func update(byte: UInt8) { withUnsafeBytes(of: byte) { update($0) } }

    private mutating func compressBlock() {
        let k = kind
        withUnsafeBytes(of: block) { b in
            withUnsafeMutableBytes(of: &state) { s in
                withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 16) { w in
                    Self.load(b.baseAddress!, w.baseAddress!)
                    Self.compress(k, s.baseAddress!.assumingMemoryBound(to: UInt32.self), w.baseAddress!)
                    CryptoScratch.wipe(UnsafeMutableRawBufferPointer(w))
                }
            }
        }
    }

    /// Writes `kind.length` bytes to `out`.
    mutating func finish(_ out: UnsafeMutableRawBufferPointer) {
        let bits = total &* 8
        block[filled] = 0x80
        filled += 1
        if filled > 56 {
            while filled < 64 { block[filled] = 0; filled += 1 }
            compressBlock()
            filled = 0
        }
        while filled < 56 { block[filled] = 0; filled += 1 }
        withUnsafeMutableBytes(of: &block) { _ = Bytes.putBE(bits, width: 8, into: $0, at: 56) }
        compressBlock()
        var i = 0
        while i < kind.length / 4 { Bytes.putBE(UInt64(state[i]), width: 4, into: out, at: i * 4); i += 1 }
        CryptoScratch.wipe(&state); CryptoScratch.wipe(&block)
    }

    @inline(__always)
    static func load(_ p: UnsafeRawPointer, _ w: UnsafeMutablePointer<UInt32>) {
        var i = 0
        while i < 16 { w[i] = p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).bigEndian; i += 1 }
    }

    static func compress(_ k: RadioHash, _ s: UnsafeMutablePointer<UInt32>, _ w: UnsafeMutablePointer<UInt32>) {
        if k == .sha1 { sha1(s, w) } else { sha256(s, w) }
    }

    @inline(__always) static func rol(_ v: UInt32, _ n: UInt32) -> UInt32 { (v &<< n) | (v &>> (32 &- n)) }
    @inline(__always) static func ror(_ v: UInt32, _ n: UInt32) -> UInt32 { (v &>> n) | (v &<< (32 &- n)) }

    /// `w` is a rolling 16-word schedule and is overwritten.
    static func sha1(_ s: UnsafeMutablePointer<UInt32>, _ w: UnsafeMutablePointer<UInt32>) {
        var a = s[0], b = s[1], c = s[2], d = s[3], e = s[4]
        var r = 0
        while r < 80 {
            var x = w[r & 15]
            if r >= 16 {
                x = rol(w[(r &+ 13) & 15] ^ w[(r &+ 8) & 15] ^ w[(r &+ 2) & 15] ^ x, 1)
                w[r & 15] = x
            }
            let f: UInt32
            switch r {
            case 0..<20: f = ((b & c) | (~b & d)) &+ 0x5a827999
            case 20..<40: f = (b ^ c ^ d) &+ 0x6ed9eba1
            case 40..<60: f = ((b & c) | (d & (b | c))) &+ 0x8f1bbcdc
            default: f = (b ^ c ^ d) &+ 0xca62c1d6
            }
            let t = rol(a, 5) &+ f &+ e &+ x
            e = d; d = c; c = rol(b, 30); b = a; a = t
            r &+= 1
        }
        s[0] &+= a; s[1] &+= b; s[2] &+= c; s[3] &+= d; s[4] &+= e
    }

    static let k256: [64 of UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
        0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
        0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
        0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
        0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
        0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
        0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func sha256(_ s: UnsafeMutablePointer<UInt32>, _ w: UnsafeMutablePointer<UInt32>) {
        var a = s[0], b = s[1], c = s[2], d = s[3], e = s[4], f = s[5], g = s[6], h = s[7]
        var r = 0
        while r < 64 {
            var x = w[r & 15]
            if r >= 16 {
                let p = w[(r &+ 1) & 15], q = w[(r &+ 14) & 15]
                x = x &+ (ror(p, 7) ^ ror(p, 18) ^ (p &>> 3)) &+ w[(r &+ 9) & 15] &+ (ror(q, 17) ^ ror(q, 19) ^ (q &>> 10))
                w[r & 15] = x
            }
            let t1 = h &+ (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) &+ ((e & f) ^ (~e & g)) &+ k256[r] &+ x
            let t2 = (ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) &+ ((a & b) | (c & (a | b)))
            h = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            r &+= 1
        }
        s[0] &+= a; s[1] &+= b; s[2] &+= c; s[3] &+= d; s[4] &+= e; s[5] &+= f; s[6] &+= g; s[7] &+= h
    }
}

/// HMAC with the keyed inner and outer states kept for reuse.
struct CryptoHMAC {
    var inner: CryptoHasher
    var outer: CryptoHasher

    init(_ kind: RadioHash, key: UnsafeRawBufferPointer) {
        var i = CryptoHasher(kind), o = CryptoHasher(kind)
        CryptoScratch.with(64) { pad in
            if key.count > 64 {
                var h = CryptoHasher(kind)
                h.update(key)
                h.finish(pad)
            } else { Bytes.copy(key, into: pad) }
            var n = 0
            while n < 64 { pad[n] ^= 0x36; n += 1 }
            i.update(Bytes.frozen(pad))
            n = 0
            while n < 64 { pad[n] ^= 0x36 ^ 0x5c; n += 1 }
            o.update(Bytes.frozen(pad))
        }
        inner = i; outer = o
    }

    mutating func update(_ d: UnsafeRawBufferPointer) { inner.update(d) }

    mutating func finish(_ out: UnsafeMutableRawBufferPointer) {
        inner.finish(out)
        outer.update(Bytes.frozen(out, outer.kind.length))
        outer.finish(out)
    }

    mutating func wipe() {
        CryptoScratch.wipe(&inner.state); CryptoScratch.wipe(&outer.state)
        CryptoScratch.wipe(&inner.block); CryptoScratch.wipe(&outer.block)
    }
}

public extension RadioCrypto {
    /// PBKDF2 with HMAC-SHA1 (RFC 8018). Fills `out`.
    static func pbkdf2SHA1(password: UnsafeRawBufferPointer, salt: UnsafeRawBufferPointer, iterations: Int,
                           into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard iterations > 0, out.count > 0, out.count <= 1 << 20 else { return false }
        var mac = CryptoHMAC(.sha1, key: password)
        defer { mac.wipe() }
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 48) { m in
            let p = m.baseAddress!
            // Layout: schedule 0, inner 16, outer 24, u 32, t 40.
            var i = 0
            while i < 5 { p[16 + i] = mac.inner.state[i]; p[24 + i] = mac.outer.state[i]; i += 1 }
            var done = 0, index: UInt32 = 1
            while done < out.count {
                var h = mac
                withUnsafeBytes(of: index.bigEndian) { h.update(salt); h.update($0) }
                CryptoScratch.with(20) { u in
                    h.finish(u)
                    var j = 0
                    while j < 5 { p[32 + j] = Bytes.r32be(Bytes.frozen(u), j * 4); p[40 + j] = p[32 + j]; j += 1 }
                }
                var n = 1
                while n < iterations {
                    pbkdf2Step(p, keyed: p + 16)
                    pbkdf2Step(p, keyed: p + 24)
                    var j = 0
                    while j < 5 { p[40 + j] ^= p[32 + j]; j += 1 }
                    n += 1
                }
                CryptoScratch.with(20) { t in
                    var j = 0
                    while j < 5 { Bytes.putBE(UInt64(p[40 + j]), width: 4, into: t, at: j * 4); j += 1 }
                    Bytes.copy(Bytes.frozen(t, min(20, out.count - done)), into: out, at: done)
                }
                done += 20; index += 1
            }
            CryptoScratch.wipe(UnsafeMutableRawBufferPointer(m))
            return true
        }
    }

    /// One padded SHA-1 block over a 20-byte digest that follows a key pad.
    private static func pbkdf2Step(_ p: UnsafeMutablePointer<UInt32>, keyed: UnsafeMutablePointer<UInt32>) {
        var j = 0
        while j < 5 { p[j] = p[32 + j]; p[32 + j] = keyed[j]; j += 1 }
        p[5] = 0x8000_0000
        j = 6
        while j < 15 { p[j] = 0; j += 1 }
        p[15] = (64 + 20) * 8
        CryptoHasher.sha1(p + 32, p)
    }

    /// IEEE 802.11 PRF: HMAC-SHA1(key, label || 0 || data || counter).
    static func prfSHA1(key: UnsafeRawBufferPointer, label: UnsafeRawBufferPointer, data: UnsafeRawBufferPointer,
                        into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count > 0, out.count <= 256 * 20 else { return false }
        var mac = CryptoHMAC(.sha1, key: key)
        mac.update(label); mac.inner.update(byte: 0); mac.update(data)
        defer { mac.wipe() }
        return CryptoScratch.with(20) { t in
            var done = 0, i: UInt8 = 0
            while done < out.count {
                var h = mac
                h.inner.update(byte: i)
                h.finish(t)
                Bytes.copy(Bytes.frozen(t, min(20, out.count - done)), into: out, at: done)
                done += 20; i &+= 1
            }
            return true
        }
    }

    /// IEEE 802.11 KDF-SHA256-Length, where Length is the size of `out`.
    static func kdfSHA256(key: UnsafeRawBufferPointer, label: UnsafeRawBufferPointer, context: UnsafeRawBufferPointer,
                          into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count > 0, out.count <= 8191 else { return false }
        var mac = CryptoHMAC(.sha256, key: key)
        defer { mac.wipe() }
        return CryptoScratch.with(36) { t in
            let d = Bytes.part(t, 0, 32)
            Bytes.w16(UInt16(out.count * 8), t, 34)
            var done = 0, i: UInt16 = 1
            while done < out.count {
                var h = mac
                Bytes.w16(i, t, 32)
                h.update(Bytes.part(Bytes.frozen(t), 32, 2)); h.update(label); h.update(context)
                h.update(Bytes.part(Bytes.frozen(t), 34, 2))
                h.finish(d)
                Bytes.copy(Bytes.frozen(d, min(32, out.count - done)), into: out, at: done)
                done += 32; i += 1
            }
            return true
        }
    }

    /// HKDF-Expand with SHA-256 (RFC 5869). HKDF-Extract is plain HMAC.
    static func hkdfExpandSHA256(key: UnsafeRawBufferPointer, info: UnsafeRawBufferPointer,
                                 into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count > 0, out.count <= 255 * 32, key.count >= 32 else { return false }
        var mac = CryptoHMAC(.sha256, key: key)
        defer { mac.wipe() }
        return CryptoScratch.with(32) { t in
            var done = 0, i: UInt8 = 1
            while done < out.count {
                var h = mac
                if done > 0 { h.update(Bytes.frozen(t)) }
                h.update(info); h.inner.update(byte: i)
                h.finish(t)
                Bytes.copy(Bytes.frozen(t, min(32, out.count - done)), into: out, at: done)
                done += 32; i &+= 1
            }
            return true
        }
    }
}
