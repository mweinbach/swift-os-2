import SwiftOSDriverCore

/// SHA-256 for checking that a boot payload is the one that was installed.
/// It detects corruption and partial writes. It does not authenticate who
/// produced the payload.
public enum BootDigest {
    public static var byteCount: Int { 32 }

    /// Writes the 32-byte digest of `data` to `out`.
    @discardableResult
    public static func sha256(_ data: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count >= 32 else { return false }
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 16 + 8) { w in
            w[16] = 0x6a09_e667; w[17] = 0xbb67_ae85; w[18] = 0x3c6e_f372
            w[19] = 0xa54f_f53a; w[20] = 0x510e_527f; w[21] = 0x9b05_688c; w[22] = 0x1f83_d9ab; w[23] = 0x5be0_cd19
            var offset = 0
            while data.count - offset >= 64 {
                var i = 0
                while i < 16 {
                    w[i] = data.loadUnaligned(fromByteOffset: offset + i * 4, as: UInt32.self).byteSwapped
                    i += 1
                }
                compress(w)
                offset += 64
            }
            // Padding: 0x80, zeros, then the bit length.
            let remaining = data.count - offset
            let tail = remaining < 56 ? 64 : 128
            let bits = UInt64(data.count) &* 8
            var t = 0
            while t < tail {
                var i = 0
                while i < 16 {
                    var word: UInt32 = 0
                    var k = 0
                    while k < 4 {
                        let p = t + i * 4 + k
                        var b: UInt8 = 0
                        if p < remaining { b = data[offset + p] }
                        else if p == remaining { b = 0x80 }
                        else if p >= tail - 8 { b = UInt8(truncatingIfNeeded: bits >> UInt64((tail - 1 - p) * 8)) }
                        word = word << 8 | UInt32(b)
                        k += 1
                    }
                    w[i] = word
                    i += 1
                }
                compress(w)
                t += 64
            }
            var i = 0
            while i < 8 {
                Bytes.putBE(UInt64(w[16 + i]), width: 4, into: out, at: i * 4)
                i += 1
            }
            return true
        }
    }

    /// Whether the digest of `data` equals 64 hexadecimal digits.
    public static func matches(_ data: UnsafeRawBufferPointer, hex: UnsafeRawBufferPointer) -> Bool {
        guard hex.count == 64 else { return false }
        return withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { raw in
            let digest = UnsafeMutableRawBufferPointer(rebasing: raw[0..<32])
            let expected = UnsafeMutableRawBufferPointer(rebasing: raw[32..<64])
            var i = 0
            while i < 32 {
                guard let hi = BootText.digit(hex[i * 2]), let lo = BootText.digit(hex[i * 2 + 1]) else { return false }
                expected[i] = UInt8(hi << 4 | lo)
                i += 1
            }
            sha256(data, into: digest)
            return Bytes.constantTimeEqual(UnsafeRawBufferPointer(digest), UnsafeRawBufferPointer(expected))
        }
    }

    public static func write(_ data: UnsafeRawBufferPointer, to w: inout TextWriter) {
        withUnsafeTemporaryAllocation(byteCount: 32, alignment: 8) { raw in
            sha256(data, into: raw)
            var i = 0
            while i < 32 { w.hexDigits(UInt64(raw[i]), digits: 2); i += 1 }
        }
    }

    @inline(__always) static func ror(_ v: UInt32, _ n: UInt32) -> UInt32 { v >> n | v << (32 - n) }

    static func compress(_ w: UnsafeMutableBufferPointer<UInt32>) {
        var a = w[16], b = w[17], c = w[18], d = w[19], e = w[20], f = w[21], g = w[22], h = w[23]
        var r = 0
        while r < 64 {
            var word = w[r & 15]
            if r >= 16 {
                let x = w[(r + 1) & 15], y = w[(r + 14) & 15]
                word = word &+ (ror(x, 7) ^ ror(x, 18) ^ (x >> 3)) &+ w[(r + 9) & 15] &+ (ror(y, 17) ^ ror(y, 19) ^ (y >> 10))
                w[r & 15] = word
            }
            let t1 = h &+ (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) &+ ((e & f) ^ (~e & g)) &+ constant(r) &+ word
            let t2 = (ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
            h = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            r += 1
        }
        w[16] &+= a; w[17] &+= b; w[18] &+= c; w[19] &+= d; w[20] &+= e; w[21] &+= f; w[22] &+= g; w[23] &+= h
    }

    static func constant(_ i: Int) -> UInt32 {
        switch i {
        case 0: return 0x428a_2f98
        case 1: return 0x7137_4491
        case 2: return 0xb5c0_fbcf
        case 3: return 0xe9b5_dba5
        case 4: return 0x3956_c25b
        case 5: return 0x59f1_11f1
        case 6: return 0x923f_82a4
        case 7: return 0xab1c_5ed5
        case 8: return 0xd807_aa98
        case 9: return 0x1283_5b01
        case 10: return 0x2431_85be
        case 11: return 0x550c_7dc3
        case 12: return 0x72be_5d74
        case 13: return 0x80de_b1fe
        case 14: return 0x9bdc_06a7
        case 15: return 0xc19b_f174
        case 16: return 0xe49b_69c1
        case 17: return 0xefbe_4786
        case 18: return 0x0fc1_9dc6
        case 19: return 0x240c_a1cc
        case 20: return 0x2de9_2c6f
        case 21: return 0x4a74_84aa
        case 22: return 0x5cb0_a9dc
        case 23: return 0x76f9_88da
        case 24: return 0x983e_5152
        case 25: return 0xa831_c66d
        case 26: return 0xb003_27c8
        case 27: return 0xbf59_7fc7
        case 28: return 0xc6e0_0bf3
        case 29: return 0xd5a7_9147
        case 30: return 0x06ca_6351
        case 31: return 0x1429_2967
        case 32: return 0x27b7_0a85
        case 33: return 0x2e1b_2138
        case 34: return 0x4d2c_6dfc
        case 35: return 0x5338_0d13
        case 36: return 0x650a_7354
        case 37: return 0x766a_0abb
        case 38: return 0x81c2_c92e
        case 39: return 0x9272_2c85
        case 40: return 0xa2bf_e8a1
        case 41: return 0xa81a_664b
        case 42: return 0xc24b_8b70
        case 43: return 0xc76c_51a3
        case 44: return 0xd192_e819
        case 45: return 0xd699_0624
        case 46: return 0xf40e_3585
        case 47: return 0x106a_a070
        case 48: return 0x19a4_c116
        case 49: return 0x1e37_6c08
        case 50: return 0x2748_774c
        case 51: return 0x34b0_bcb5
        case 52: return 0x391c_0cb3
        case 53: return 0x4ed8_aa4a
        case 54: return 0x5b9c_ca4f
        case 55: return 0x682e_6ff3
        case 56: return 0x748f_82ee
        case 57: return 0x78a5_636f
        case 58: return 0x84c8_7814
        case 59: return 0x8cc7_0208
        case 60: return 0x90be_fffa
        case 61: return 0xa450_6ceb
        case 62: return 0xbef9_a3f7
        default: return 0xc671_78f2
        }
    }
}
