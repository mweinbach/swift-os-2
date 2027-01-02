/// SHA-384 and SHA-512 in one pass.
enum CryptoSHA512 {
    static let k: [80 of UInt64] = [
        0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
        0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
        0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
        0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
        0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
        0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
        0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
        0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
        0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
        0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
        0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
        0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
        0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
        0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
        0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
        0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
        0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
        0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
        0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
        0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
    ]
    static let h512: [8 of UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]
    static let h384: [8 of UInt64] = [
        0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939,
        0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4,
    ]

    @inline(__always) static func ror(_ v: UInt64, _ n: UInt64) -> UInt64 { (v &>> n) | (v &<< (64 &- n)) }

    static func compress(_ s: UnsafeMutablePointer<UInt64>, _ w: UnsafeMutablePointer<UInt64>) {
        var a = s[0], b = s[1], c = s[2], d = s[3], e = s[4], f = s[5], g = s[6], h = s[7]
        var r = 0
        while r < 80 {
            var x = w[r & 15]
            if r >= 16 {
                let p = w[(r &+ 1) & 15], q = w[(r &+ 14) & 15]
                x = x &+ (ror(p, 1) ^ ror(p, 8) ^ (p &>> 7)) &+ w[(r &+ 9) & 15] &+ (ror(q, 19) ^ ror(q, 61) ^ (q &>> 6))
                w[r & 15] = x
            }
            let t1 = h &+ (ror(e, 14) ^ ror(e, 18) ^ ror(e, 41)) &+ ((e & f) ^ (~e & g)) &+ k[r] &+ x
            let t2 = (ror(a, 28) ^ ror(a, 34) ^ ror(a, 39)) &+ ((a & b) | (c & (a | b)))
            h = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            r &+= 1
        }
        s[0] &+= a; s[1] &+= b; s[2] &+= c; s[3] &+= d; s[4] &+= e; s[5] &+= f; s[6] &+= g; s[7] &+= h
    }

    static func digest(short: Bool, _ data: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) {
        withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 24) { m in
            let w = m.baseAddress!, s = w + 16
            var i = 0
            while i < 8 { s[i] = short ? h384[i] : h512[i]; i += 1 }
            var o = 0
            while data.count - o >= 128 {
                i = 0
                while i < 16 { w[i] = data.loadUnaligned(fromByteOffset: o + i * 8, as: UInt64.self).bigEndian; i += 1 }
                compress(s, w)
                o += 128
            }
            let rest = data.count - o
            CryptoScratch.with(256) { t in
                Bytes.copy(Bytes.rest(data, from: o), into: t)
                t[rest] = 0x80
                let tail = rest < 112 ? 128 : 256
                Bytes.putBE(UInt64(data.count) >> 61, width: 8, into: t, at: tail - 16)
                Bytes.putBE(UInt64(data.count) << 3, width: 8, into: t, at: tail - 8)
                var at = 0
                while at < tail {
                    i = 0
                    while i < 16 { w[i] = t.loadUnaligned(fromByteOffset: at + i * 8, as: UInt64.self).bigEndian; i += 1 }
                    compress(s, w)
                    at += 128
                }
            }
            i = 0
            while i < (short ? 6 : 8) { Bytes.putBE(s[i], width: 8, into: out, at: i * 8); i += 1 }
            CryptoScratch.wipe(UnsafeMutableRawBufferPointer(m))
        }
    }
}

/// Software digests and HMAC-SHA256 for code written against `CryptoEngine`.
public struct CryptoSoftwareEngine: CryptoEngine {
    public init() {}

    static func length(_ a: CryptoAlgorithm) -> Int {
        switch a {
        case .sha256, .hmacSHA256: return 32
        case .sha384: return 48
        case .sha512: return 64
        default: return 0
        }
    }

    public func supports(_ algorithm: CryptoAlgorithm) -> Bool { Self.length(algorithm) > 0 }

    public mutating func digest(_ algorithm: CryptoAlgorithm, key: CryptoKey, input: UnsafeRawBufferPointer,
                                output: UnsafeMutableRawBufferPointer) -> DriverStatus {
        let n = Self.length(algorithm)
        guard n > 0 else { return .unsupported }
        guard output.count >= n else { return .invalidArgument }
        let out = Bytes.part(output, 0, n)
        switch (algorithm, key) {
        case (_, .hardware): return .unsupported
        case (.hmacSHA256, .software(let k)): return RadioCrypto.hmac(.sha256, key: k, input, into: out) ? .success : .fault
        case (.sha256, .none): return RadioCrypto.hash(.sha256, input, into: out) ? .success : .fault
        case (.sha384, .none): CryptoSHA512.digest(short: true, input, out); return .success
        case (.sha512, .none): CryptoSHA512.digest(short: false, input, out); return .success
        default: return .invalidArgument
        }
    }

    public mutating func cipher(_ algorithm: CryptoAlgorithm, encrypt: Bool, key: CryptoKey,
                                nonce: UnsafeRawBufferPointer, associatedData: UnsafeRawBufferPointer,
                                input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer,
                                tag: UnsafeMutableRawBufferPointer) -> DriverStatus { .unsupported }
}
