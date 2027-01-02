import CommonCrypto
import CryptoKit
import Foundation
import SwiftOSDriverCore

typealias B = [UInt8]
typealias In = UnsafeRawBufferPointer
typealias Out = UnsafeMutableRawBufferPointer

func hx(_ s: String) -> B { hexBytes(s) }
func txt(_ s: String) -> B { Array(s.utf8) }
func rep(_ v: UInt8, _ n: Int) -> B { B(repeating: v, count: n) }
func seq(_ n: Int, _ from: Int = 0) -> B { (0..<n).map { UInt8(truncatingIfNeeded: $0 + from) } }
func cut(_ b: B, _ a: Int, _ n: Int) -> B { Array(b[a..<(a + n)]) }
func tail(_ b: B, _ a: Int) -> B { Array(b[a...]) }
func flip(_ b: B, _ i: Int) -> B { var c = b; c[i] ^= 1; return c }
func mac(_ a: UInt64) -> B { be(a, 6) }
func addr(_ b: B, _ o: Int) -> UInt64 { UInt64(getBE(b, o, 6)) }
func ie(_ id: UInt8, _ d: B) -> B { [id, UInt8(d.count)] + d }

func produce(_ n: Int, line: UInt = #line, _ f: (Out) -> Bool) -> B {
    var o = rep(0, n)
    check(o.withUnsafeMutableBytes(f), "operation failed", line: line)
    return o
}
func attempt(_ n: Int, _ f: (Out) -> Bool) -> B? {
    var o = rep(0, n)
    return o.withUnsafeMutableBytes(f) ? o : nil
}
func sized(_ n: Int = 2048, _ f: (Out) -> Int?) -> B? {
    var o = rep(0, n)
    guard let k = o.withUnsafeMutableBytes(f) else { return nil }
    return Array(o[0..<k])
}
func r<T>(_ b: B, _ f: (In) -> T) -> T { b.withUnsafeBytes(f) }

// MARK: Reference implementations built on the host's libraries.

enum Ref {
    static func sha256(_ d: B) -> B { B(SHA256.hash(data: d)) }
    static func hmac1(_ k: B, _ d: B) -> B { B(HMAC<Insecure.SHA1>.authenticationCode(for: d, using: SymmetricKey(data: k))) }
    static func hmac(_ k: B, _ d: B) -> B { B(HMAC<SHA256>.authenticationCode(for: d, using: SymmetricKey(data: k))) }
    static func expand(_ k: B, _ info: String, _ n: Int) -> B {
        HKDF<SHA256>.expand(pseudoRandomKey: SymmetricKey(data: k), info: txt(info), outputByteCount: n).withUnsafeBytes { B($0) }
    }
    static func aes(_ k: B, _ d: B) -> B {
        var o = rep(0, 32), n = 0
        check(CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), k, 16, nil, d, 16, &o, 32, &n) == 0)
        return Array(o[0..<16])
    }
    static func xor(_ a: B, _ b: B) -> B { zip(a, b).map { $0 ^ $1 } }
    static func dbl(_ a: B) -> B {
        var o = rep(0, 16)
        for i in 0..<16 { o[i] = a[i] << 1 | (i < 15 ? a[i + 1] >> 7 : 0) }
        if a[0] & 0x80 != 0 { o[15] ^= 0x87 }
        return o
    }
    static func cmac(_ k: B, _ d: B) -> B {
        let k1 = dbl(aes(k, rep(0, 16))), k2 = dbl(k1)
        let n = max(1, (d.count + 15) / 16)
        var x = rep(0, 16)
        for i in 0..<(n - 1) { x = aes(k, xor(x, cut(d, i * 16, 16))) }
        let last = tail(d, (n - 1) * 16)
        let m = last.count == 16 ? xor(last, k1) : xor(last + [0x80] + rep(0, 15 - last.count), k2)
        return aes(k, xor(x, m))
    }
    static func wrap(_ k: B, _ d: B) -> B { B(try! AES.KeyWrap.wrap(SymmetricKey(data: d), using: SymmetricKey(data: k))) }
    static func prf(_ k: B, _ label: String, _ d: B, _ n: Int) -> B {
        var o = B(), i: UInt8 = 0
        while o.count < n { o += hmac1(k, txt(label) + [0] + d + [i]); i += 1 }
        return Array(o[0..<n])
    }
    static func kdf(_ k: B, _ label: String, _ d: B, _ n: Int) -> B {
        var o = B(), i = 1
        while o.count < n { o += hmac(k, le16(i) + txt(label) + d + le16(n * 8)); i += 1 }
        return Array(o[0..<n])
    }
    static func pbkdf2(_ p: String, _ s: String) -> B {
        var o = rep(0, 32)
        let salt = txt(s)
        check(CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p, p.utf8.count, salt, salt.count,
                                   CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 4096, &o, 32) == 0)
        return o
    }
}

let prime = hx("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff")
let order = hx("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
let gx = hx("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296")
let gy = hx("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5")

/// Reference big-number helpers on byte arrays.
func bigAdd(_ a: B, _ b: B) -> (B, Bool) {
    var o = rep(0, 32), c = 0
    for i in (0..<32).reversed() { let s = Int(a[i]) + Int(b[i]) + c; o[i] = UInt8(s & 0xff); c = s >> 8 }
    return (o, c == 1)
}
func bigSub(_ a: B, _ b: B) -> B {
    var o = rep(0, 32), c = 0
    for i in (0..<32).reversed() { var s = Int(a[i]) - Int(b[i]) - c; c = s < 0 ? 1 : 0; if s < 0 { s += 256 }; o[i] = UInt8(s) }
    return o
}
func small(_ v: Int) -> B { rep(0, 24) + be(UInt64(v), 8) }
func modAdd(_ a: B, _ b: B, _ m: B = order) -> B {
    let (s, c) = bigAdd(a, b)
    return c || !s.lexicographicallyPrecedes(m) ? bigSub(s, m) : s
}

func ecMul(_ k: B, _ p: B) -> B { produce(64) { o in r(k) { k in r(p) { CurveP256.multiply(k, $0, into: o) } } } }
func ecAdd(_ a: B, _ b: B) -> B { produce(64) { o in r(a) { a in r(b) { CurveP256.add(a, $0, into: o) } } } }
func ecNeg(_ a: B) -> B { cut(a, 0, 32) + bigSub(prime, tail(a, 32)) }
func ecLift(_ x: B, odd: Bool) -> B? {
    guard x.lexicographicallyPrecedes(prime) else { return nil }
    for c: UInt8 in [2, 3] {
        guard let k = try? P256.KeyAgreement.PublicKey(compressedRepresentation: [c] + x) else { return nil }
        let p = B(k.rawRepresentation)
        if (p[63] & 1 == 1) == odd { return p }
    }
    return nil
}

// MARK: Vectors

func hashTests() {
    func h(_ a: RadioHash, _ d: B) -> B { produce(a.length) { o in r(d) { RadioCrypto.hash(a, $0, into: o) } } }
    func m(_ a: RadioHash, _ k: B, _ d: B) -> B { produce(a.length) { o in r(k) { k in r(d) { RadioCrypto.hmac(a, key: k, $0, into: o) } } } }
    let two = txt("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
    check(h(.sha1, txt("abc")) == hx("a9993e364706816aba3e25717850c26c9cd0d89d"))
    check(h(.sha1, two) == hx("84983e441c3bd26ebaae4aa1f95129e5e54670f1"))
    check(h(.sha1, rep(97, 1_000_000)) == hx("34aa973cd4c4daa4f61eeb2bdbad27316534016f"))
    check(h(.sha256, txt("abc")) == hx("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    check(h(.sha256, two) == hx("248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"))
    check(h(.sha256, []) == hx("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"))
    for n in [1, 55, 56, 57, 63, 64, 65, 119, 120, 200] {
        check(h(.sha256, seq(n, 7)) == Ref.sha256(seq(n, 7)))
        check(h(.sha1, seq(n, 7)) == B(Insecure.SHA1.hash(data: seq(n, 7))))
    }
    // RFC 2202 and RFC 4231.
    let long = txt("Test Using Larger Than Block-Size Key - Hash Key First")
    check(m(.sha1, rep(0x0b, 20), txt("Hi There")) == hx("b617318655057264e28bc0b6fb378c8ef146be00"))
    check(m(.sha1, txt("Jefe"), txt("what do ya want for nothing?")) == hx("effcdf6ae5eb2fa2d27416d5f184df9c259a7c79"))
    check(m(.sha1, rep(0xaa, 80), long) == hx("aa4ae5e15272d00e95705637ce8a3b55ed402112"))
    check(m(.sha256, rep(0x0b, 20), txt("Hi There")) == hx("b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"))
    check(m(.sha256, txt("Jefe"), txt("what do ya want for nothing?")) == hx("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"))
    check(m(.sha256, rep(0xaa, 131), long) == hx("60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"))
    check(produce(20) { RadioCrypto.hmac(.sha1, key: keep("Jefe"), keep("what do "), keep("ya want"), keep(" "), keep("for nothing?"), into: $0) }
          == hx("effcdf6ae5eb2fa2d27416d5f184df9c259a7c79"))
    check(attempt(19) { RadioCrypto.hash(.sha1, keep("a"), into: $0) } == nil)
    check(attempt(20) { RadioCrypto.hmac(.sha256, key: keep("a"), keep("a"), into: $0) } == nil)

    var e = CryptoSoftwareEngine()
    func d(_ a: CryptoAlgorithm, _ n: Int, _ x: B, _ k: CryptoKey = .none) -> B {
        produce(n) { o in r(x) { e.digest(a, key: k, input: $0, output: o) == .success } }
    }
    check(e.supports(.sha256) && e.supports(.hmacSHA256) && e.supports(.sha512) && !e.supports(.aes128GCM))
    check(d(.sha256, 32, txt("abc")) == h(.sha256, txt("abc")))
    check(d(.hmacSHA256, 32, txt("Hi There"), .software(keep(rep(0x0b, 20)))) == m(.sha256, rep(0x0b, 20), txt("Hi There")))
    check(d(.sha512, 64, txt("abc")) == hx("ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"))
    check(d(.sha384, 48, txt("abc")) == hx("cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"))
    for n in [0, 111, 112, 127, 128, 300] {
        check(d(.sha512, 64, seq(n)) == B(SHA512.hash(data: seq(n))))
        check(d(.sha384, 48, seq(n)) == B(SHA384.hash(data: seq(n))))
    }
    check(e.digest(.sha256, key: .none, input: keep("a"), output: bytes(31)) == .invalidArgument)
    check(e.digest(.hmacSHA256, key: .none, input: keep("a"), output: bytes(32)) == .invalidArgument)
    check(e.digest(.hmacSHA256, key: .hardware(handle: 1), input: keep("a"), output: bytes(32)) == .unsupported)
    check(e.digest(.aes128GCM, key: .none, input: keep("a"), output: bytes(32)) == .unsupported)
}

func derivationTests() {
    func pb(_ p: B, _ s: B, _ c: Int, _ n: Int) -> B {
        produce(n) { o in r(p) { p in r(s) { RadioCrypto.pbkdf2SHA1(password: p, salt: $0, iterations: c, into: o) } } }
    }
    // RFC 6070.
    check(pb(txt("password"), txt("salt"), 1, 20) == hx("0c60c80f961f0e71f3a9b524af6012062fe037a6"))
    check(pb(txt("password"), txt("salt"), 2, 20) == hx("ea6c014dc72d6f8ccd1ed92ace1d41f0d8de8957"))
    check(pb(txt("passwordPASSWORDpassword"), txt("saltSALTsaltSALTsaltSALTsaltSALTsalt"), 4096, 25)
          == hx("3d2eec4fe41c849b80c8d83662c0e44a8b291a964cf2f07038"))
    check(pb(txt("pass") + [0] + txt("word"), txt("sa") + [0] + txt("lt"), 4096, 16) == hx("56fa6aa75548099dcc37d7f03425e0c3"))
    check(attempt(20) { RadioCrypto.pbkdf2SHA1(password: keep("a"), salt: keep("b"), iterations: 0, into: $0) } == nil)

    // IEEE 802.11 Annex J.
    func prf(_ k: B, _ d: B) -> B {
        produce(64) { o in r(k) { k in r(d) { RadioCrypto.prfSHA1(key: k, label: keep("prefix"), data: $0, into: o) } } }
    }
    check(prf(rep(0x0b, 20), txt("Hi There")) == hx("bcd4c650b30b9684951829e0d75f9d54b862175ed9f00606e17d8da35402ffee75df78c3d31e0f889f012120c0862beb67753e7439ae242edb8373698356cf5a"))
    check(prf(txt("Jefe"), txt("what do ya want for nothing?")) == hx("51f4de5b33f249adf81aeb713a3c20f4fe631446fabdfa58244759ae58ef9009a99abf4eac2ca5fa87e692c440eb40023e7babb206d61de7b92f41529092b8fc"))
    check(prf(rep(0xaa, 20), rep(0xdd, 50)) == hx("e1ac546ec4cb636f9976487be5c86be17a0252ca5d8d8df12cfb0473525249ce9dd8d177ead710bc9b590547239107aef7b4abd43d87f0a68f1cbd9e2b6f7607"))
    func kdf(_ k: B, _ l: String, _ c: B, _ n: Int) -> B {
        produce(n) { o in r(k) { k in r(c) { RadioCrypto.kdfSHA256(key: k, label: keep(l), context: $0, into: o) } } }
    }
    check(kdf(hx("a9025368ef78f7d65e8d4d556f0d1d0d758f2f7f1e116eb1d11307a7e8a9621a"), "SAE Hunting and Pecking", prime, 32)
          == hx("b8e89a725c57f18e8f68a7f72613e15f1c904938c38800efa01f1306f5e454b5"))
    check(kdf(hx("cde7b81eb539c87af5bf1be2402d315c45ad4c3db06c9c56b7f8b7daae5e5842"), "SAE Hunting and Pecking", prime, 32)
          == hx("2e12a1d615647963fd7aa4a905fd51b6f49a902fd917ef8f0ff200102699ecdb"))
    check(kdf(seq(32), "Pairwise key expansion", seq(76), 48) == Ref.kdf(seq(32), "Pairwise key expansion", seq(76), 48))
    // RFC 5869 case 1.
    check(produce(42) { RadioCrypto.hkdfExpandSHA256(key: keep(hx("077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5")), info: keep(seq(10, 0xf0)), into: $0) }
          == hx("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"))

    func pmk(_ c: String, _ s: String) -> B? { attempt(32) { WPAKeys.pmk(credential: keep(c), ssid: keep(s), into: $0) } }
    let ieee = "f42c6fc52df0ebef9ebb4b90b38a5f902e83fe1b135a70e23aed762e9710a12e"
    check(pmk("password", "IEEE") == hx(ieee))
    check(pmk("ThisIsAPassword", "ThisIsASSID") == hx("0dc0d6eb90555ed6419756b9a15ec3e3209b63df707dd508d14581f8982721af"))
    check(pmk(ieee, "x") == hx(ieee) && pmk(ieee.uppercased(), "x") == hx(ieee))
    check(pmk("short", "x") == nil && pmk(String(repeating: "g", count: 64), "x") == nil)
}

func aesTests() {
    let k = keep(seq(16)), p = hx("00112233445566778899aabbccddeeff"), c = hx("69c4e0d86a7b0430d8cdb78070b4c55a")
    check(produce(16) { RadioCrypto.aesEncrypt(key: k, keep(p), into: $0) } == c)
    check(produce(16) { RadioCrypto.aesDecrypt(key: k, keep(c), into: $0) } == p)
    check(produce(16) { RadioCrypto.aesEncrypt(key: keep(hx("2b7e151628aed2a6abf7158809cf4f3c")), keep(hx("3243f6a8885a308d313198a2e0370734")), into: $0) }
          == hx("3925841d02dc09fbdc118597196a0b32"))
    for i in 0..<40 {
        let kk = Ref.sha256(seq(i)), key = cut(kk, 0, 16), blk = tail(kk, 16)
        let enc = produce(16) { RadioCrypto.aesEncrypt(key: keep(key), keep(blk), into: $0) }
        check(enc == Ref.aes(key, blk))
        let buf = bytes(16); buf.copyBytes(from: enc)
        check(RadioCrypto.aesDecrypt(key: keep(key), Bytes.frozen(buf), into: buf) && array(buf) == blk)
    }
    check(attempt(16) { RadioCrypto.aesEncrypt(key: keep(seq(15)), keep(p), into: $0) } == nil)

    // RFC 4493.
    let ck = keep(hx("2b7e151628aed2a6abf7158809cf4f3c"))
    let msg = hx("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")
    for (n, want) in [(0, "bb1d6929e95937287fa37d129b756746"), (16, "070a16b46b4d4144f79bdd9dd04a287c"),
                      (40, "dfa66747de9ae63030ca32611497c827"), (64, "51f0bebf7e3b9d92fc49741779363cfe")] {
        let d = cut(msg, 0, n)
        check(produce(16) { RadioCrypto.cmac(key: ck, keep(d), into: $0) } == hx(want))
        let s = n / 3
        check(produce(16) { RadioCrypto.cmac(key: ck, keep(cut(d, 0, s)), keep(cut(d, s, s)), keep(tail(d, 2 * s)), into: $0) } == hx(want))
    }

    // RFC 3394.
    let w = hx("1fa68b0a8112b447aef34bd8fb5a7b829d3e862371d2cfe5")
    check(produce(24) { RadioCrypto.aesWrap(key: k, keep(p), into: $0) } == w)
    check(produce(16) { RadioCrypto.aesUnwrap(key: k, keep(w), into: $0) } == p)
    check(produce(40) { RadioCrypto.aesWrap(key: k, keep(seq(32, 9)), into: $0) } == Ref.wrap(seq(16), seq(32, 9)))
    let o = bytes(16); o.initializeMemory(as: UInt8.self, repeating: 0x55)
    check(!RadioCrypto.aesUnwrap(key: k, keep(flip(w, 20)), into: o) && array(o) == rep(0, 16))
    check(attempt(8) { RadioCrypto.aesUnwrap(key: k, keep(seq(16)), into: $0) } == nil)
    check(attempt(24) { RadioCrypto.aesWrap(key: k, keep(seq(17)), into: $0) } == nil)

    // RFC 3610.
    let ccmKey = keep(seq(16, 0xc0)), nonce = keep(hx("00000003020100a0a1a2a3a4a5"))
    let sealed = hx("588c979a61c663d2f066d0c2c0f989806d5f6b61dac38417e8d12cfdf926e0")
    check(produce(31) { RadioCrypto.ccmSeal(key: ccmKey, nonce: nonce, aad: keep(seq(8)), keep(seq(23, 8)), into: $0) } == sealed)
    check(produce(23) { RadioCrypto.ccmOpen(key: ccmKey, nonce: nonce, aad: keep(seq(8)), keep(sealed), into: $0) } == seq(23, 8))
    check(attempt(23) { RadioCrypto.ccmOpen(key: ccmKey, nonce: nonce, aad: keep(seq(8, 1)), keep(sealed), into: $0) } == nil)

    // IEEE 802.11 CCMP vector.
    let tk = keep(hx("c97c1f67ce371185514a8a19f2bdd52f"))
    let head = hx("0848c32c0fd2e128a57c5030f1844408abaea5b8fcba8033"), body = hx("f8ba1a55d02f85ae967bb62fb6cda8eb7e78a050")
    let prot = head + hx("0ce70020769703b5f3d0a2fe9a3dbf2342a643e43246e80c3c04d0197845ce0b16f97623")
    check(sized { WPACCMP.seal(key: tk, counter: 0xB5039776E70C, keep(head + body), into: $0) } == prot)
    check(WPACCMP.header(keep(prot))?.counter == 0xB5039776E70C)
    var clear = head + body; clear[1] = 0x08
    check(sized { WPACCMP.open(key: tk, keep(prot), into: $0) } == clear)
    check(sized { WPACCMP.open(key: tk, keep(flip(prot, 12)), into: $0) } == nil)
    check(sized { WPACCMP.open(key: tk, keep(flip(prot, 40)), into: $0) } == nil)
    check(sized { WPACCMP.open(key: tk, keep(cut(prot, 0, 30)), into: $0) } == nil)
    let qos = hx("88020000") + seq(18, 2) + hx("1000") + [0x15, 0] + seq(50)
    let q = sized { WPACCMP.seal(key: tk, counter: 77, keyIndex: 2, keep(qos), into: $0) }!
    check(WPACCMP.header(keep(q))?.keyIndex == 2 && sized { WPACCMP.open(key: tk, keep(q), into: $0) } == qos)

    let mk = keep(hx("66ed21042f9f26d7115706e40414cf2e"))
    let mf = hx("c00000000200000001000200000000000200000000006000")
    check(sized { WPACCMP.seal(key: mk, counter: 1, keep(mf + [2, 0]), into: $0) }
          == hx("c040") + tail(mf, 2) + hx("0100002000000000") + hx("1d07cafd0409bb8bafef"))
    let ik = keep(hx("4ea9543e09cf2b1eca66ffc58bdecbcf"))
    let bf = hx("c0000000ffffffffffff02000000000002000000000009000200")
    let bp = bf + hx("4c10040004000000000048dfbfa7b8278872")
    check(sized { WPABIP.protect(key: ik, keyIndex: 4, counter: 4, keep(bf), into: $0) } == bp)
    check(WPABIP.verify(key: ik, keep(bp)) && !WPABIP.verify(key: ik, keep(flip(bp, 24))))
}

func curveTests() {
    // RFC 5903.
    let i = keep(hx("C88F01F510D9AC3F70A292DAA2316DE544E9AAB8AFE84049C62A9C57862D1433"))
    let gi = hx("DAD0B65394221CF9B051E1FECA5787D098DFE637FC90B9EF945D0C37725811805271A0461CDB8252D61F1C456FA3E59AB1F45B33ACCF5F58389E0577B8990BB3")
    let rr = keep(hx("C6EF9C5D78AE012A011164ACB397CE2088685D8F06BF9BE0B283AB46476BEE53"))
    let gr = hx("D12DFB5289C8D4F81208B70270398C342296970A0BCCB74C736FC7554494BF6356FBF3CA366CC23E8157854C13C58D6AAC23F046ADA30F8353E74F33039872AB")
    let z = hx("D6840F6B42F6EDAFD13116E0E12565202FEF8E9ECE7DCE03812464D04B9442DE")
    check(produce(64) { CurveP256.publicKey(privateKey: i, into: $0) } == gi)
    check(produce(64) { CurveP256.publicKey(privateKey: rr, into: $0) } == gr)
    check(produce(32) { CurveP256.sharedSecret(privateKey: i, peer: keep(gr), into: $0) } == z)
    check(produce(32) { CurveP256.sharedSecret(privateKey: rr, peer: keep(gi), into: $0) } == z)
    check(CurveP256.isValid(publicKey: keep(gi)))
    for bad in [flip(gi, 63), rep(0, 64), prime + gy, gx + prime, cut(gi, 0, 63)] {
        check(!CurveP256.isValid(publicKey: keep(bad)))
        check(attempt(32) { CurveP256.sharedSecret(privateKey: i, peer: keep(bad), into: $0) } == nil)
    }
    for bad in [rep(0, 32), order, rep(0xff, 32), rep(1, 31)] {
        check(attempt(64) { CurveP256.publicKey(privateKey: keep(bad), into: $0) } == nil)
    }
    let g = gx + gy
    check(produce(64) { CurveP256.publicKey(privateKey: keep(small(1)), into: $0) } == g)
    let g2 = hx("7cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc4766997807775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1")
    check(ecAdd(g, g) == g2 && ecMul(small(2), g) == g2)
    check(ecMul(bigSub(order, small(1)), g) == ecNeg(g))
    check(produce(64) { CurveP256.negate(keep(g), into: $0) } == ecNeg(g))
    check(attempt(64) { CurveP256.add(keep(g), keep(ecNeg(g)), into: $0) } == nil)
    check(ecAdd(g2, ecNeg(g)) == g)
    check(produce(64) { CurveP256.decompress(x: keep(gx), odd: true, into: $0) } == g)
    check(attempt(64) { CurveP256.decompress(x: keep(prime), odd: true, into: $0) } == nil)
    check(produce(32) { CurveP256.prime(into: $0) } == prime)
    check(produce(32) { CurveP256.addScalars(keep(bigSub(order, small(1))), keep(small(5)), into: $0) } == small(4))
    check(CurveP256.isCommitScalar(keep(small(2))) && !CurveP256.isCommitScalar(keep(small(1))) && !CurveP256.isCommitScalar(keep(order)))
    check(produce(32) { CurveP256.reduceScalar(keep(bigSub(order, small(1))), into: $0) } == small(1))
    // RFC 9380 J.1.2.
    check(produce(64) { CurveP256.mapToCurve(keep(hx("c7f96eadac763e176629b09ed0c11992225b3a5ae99479760601cbd69c221e58")), into: $0) }
          == hx("fc3f5d734e8dce41ddac49f47dd2b8a57257522a865c124ed02b92b5237befa4fe4d197ecf5a62645b9690599e1d80e82c500b22ac705a0b421fac7b47157866"))

    var rnd = MockRandom()
    rnd.queued = [rep(0xff, 32), rep(0, 32)]
    let sk = bytes(32), pk = bytes(64)
    check(CurveP256.generate(&rnd, privateKey: sk, publicKey: pk))
    let host = try! P256.KeyAgreement.PrivateKey(rawRepresentation: array(sk))
    check(B(host.publicKey.rawRepresentation) == array(pk))
    rnd.fail = true
    check(!CurveP256.generate(&rnd, privateKey: sk, publicKey: pk))
}

// MARK: SAE

let sta: UInt64 = 0x0211_2233_4455
let bss: UInt64 = 0x0a66_7788_99aa

func authBody(_ t: Int, _ s: Int, _ d: B = [], alg: Int = 3) -> B { le16(alg) + le16(t) + le16(s) + d }

/// The access point's half of SAE, written separately from the supplicant.
final class RefSAE {
    let pwe: B, h2e: Bool
    let rand = Ref.sha256(txt("ap rand")), mask = Ref.sha256(txt("ap mask"))
    lazy var commit: B = modAdd(rand, mask) + ecNeg(ecMul(mask, pwe))
    var peer = B(), kck = B(), pmk = B(), pmkid = B()
    var rejected = B()

    static func hunt(_ pw: B, _ a: UInt64, _ b: UInt64) -> B {
        let salt = mac(max(a, b)) + mac(min(a, b))
        for c in 1...255 {
            let seed = Ref.hmac(salt, pw + [UInt8(c)])
            if let p = ecLift(Ref.kdf(seed, "SAE Hunting and Pecking", prime, 32), odd: seed[31] & 1 == 1) { return p }
        }
        fatalError()
    }
    static func direct(_ pw: B, _ ssid: B, _ a: UInt64, _ b: UInt64) -> B {
        let seed = Ref.hmac(ssid, pw)
        func map(_ l: String) -> B { produce(64) { CurveP256.mapToCurve(keep(Ref.expand(seed, l, 48)), into: $0) } }
        let pt = ecAdd(map("SAE Hash to Element u1 P1"), map("SAE Hash to Element u2 P2"))
        let m1 = bigSub(order, small(1))
        var v = Ref.hmac(rep(0, 32), mac(max(a, b)) + mac(min(a, b)))
        if !v.lexicographicallyPrecedes(m1) { v = bigSub(v, m1) }
        return ecMul(bigAdd(v, small(1)).0, pt)
    }
    init(_ pwe: B, h2e: Bool) { self.pwe = pwe; self.h2e = h2e }

    var message: B { authBody(1, h2e ? 126 : 0, le16(19) + commit + (rejected.isEmpty ? [] : ie(255, [92] + rejected))) }
    func process(_ c: B) {
        peer = c
        let k = cut(ecMul(rand, ecAdd(ecMul(cut(c, 0, 32), pwe), tail(c, 32))), 0, 32)
        let sum = modAdd(cut(commit, 0, 32), cut(c, 0, 32))
        let keys = Ref.kdf(Ref.hmac(rejected.isEmpty ? rep(0, 32) : rejected, k), "SAE KCK and PMK", sum, 64)
        kck = cut(keys, 0, 32); pmk = tail(keys, 32); pmkid = cut(sum, 0, 16)
    }
    func confirm(_ n: Int = 1) -> B { authBody(2, 0, le16(n) + Ref.hmac(kck, le16(n) + commit + peer)) }
    func verify(_ m: B) -> Bool {
        m.count == 40 && cut(m, 0, 6) == authBody(2, 0) && tail(m, 8) == Ref.hmac(kck, cut(m, 6, 2) + peer + commit)
    }
}

func saeStep(_ s: inout WPASAE, _ m: B) -> (WPASAEStep, B) {
    var o = rep(0, 600)
    let st = o.withUnsafeMutableBytes { o in r(m) { s.receive($0, into: o) } }
    if case .reply(let n) = st { return (st, Array(o[0..<n])) }
    return (st, [])
}
func saeKeys(_ s: WPASAE) -> (B, B)? {
    let a = bytes(32), b = bytes(16)
    return s.export(pmk: a, pmkid: b) ? (array(a), array(b)) : nil
}
func saeStart(_ pw: String, h2e: Bool, id: String = "") -> WPASAE {
    var s = WPASAE(), rnd = MockRandom(99)
    check(s.prepare(password: keep(pw), ssid: keep("net"), own: sta, peer: bss, hashToElement: h2e, identifier: keep(id), random: &rnd))
    return s
}

func saeTests() {
    // IEEE 802.11-2020 J.10.
    var rnd = MockRandom()
    rnd.queued = [hx("992465fd3daa3c60aa6565b7f62a2a7f2e12dd12f198faf4fbed89d7ff1ace94"),
                  hx("9507a90f777a044d6a0830b91ea3d5dd70bece44e1acffb86983b5e1bf9fb322")]
    let local = hx("13002e2c0f0db52440ad146d967114ce005ce1eab0aa2c2e5c2871b774f6c2575c65d5ad9e00829707aa36ba8b859738fc961d08243505f47c035376d7ac4bc8d7b95083bf43827d0fc31ed778dd3671fd21a46d1091d64b6f9a1e1272621325dbe1")
    let peer = hx("1300591b96f3397fb945100848e7b550543b6720d88337ee93fc49fd6df7e08b5223e71b9bb048d3873f20556953a96c91536fd8ee6ca9b4a68a148b056a909be03e83ae208f60f8ef5537858074db06687032399862999b511e0a1552a5fea317c2")
    let kck = hx("1e733f6d9bd53256287304338831b09a39406d121017073a5c30db36f36cb81a")
    var s = WPASAE()
    check(s.prepare(password: keep("mekmitasdigoat"), ssid: keep("byteme"), own: 0x4d3f2fffe387, peer: 0xa5d8aa958e3c, hashToElement: false, random: &rnd))
    check(sized { s.writeCommit(into: $0) } == authBody(1, 0, local))
    let (st, conf) = saeStep(&s, authBody(1, 0, peer))
    check(st == .reply(40) && conf == authBody(2, 0, le16(1) + Ref.hmac(kck, le16(1) + tail(local, 2) + tail(peer, 2))))
    check(saeKeys(s) == nil)
    check(saeStep(&s, authBody(2, 0, le16(1) + Ref.hmac(kck, le16(1) + tail(peer, 2) + tail(local, 2)))).0 == .accepted)
    let keys = saeKeys(s)!
    check(keys.0 == hx("4e4dfab1a2dd8ac1a91790f953faaa452ae5c6873ab75b63605ba663f8a7fe59") && keys.1 == hx("8747a600eea3f9f22475df58ca1e5498"))
    check(produce(64) { WPASAE.hashToElement(password: keep("mekmitasdigoat"), ssid: keep("byteme"), identifier: keep("psk4internet"),
                                             0x00095b66ec1e, 0x000b6bd90246, into: $0) }
          == hx("c93049b9e64000f848201649e999f2b5c22dea69b5632c9df4d633b8aa1f6c1e73634e94b53d82e7383a8d258199d9dc1a5ee8269d060382ccbf33e614ff59a0"))

    for h2e in [false, true] {
        let pwe = h2e ? RefSAE.direct(txt("secret"), txt("net"), sta, bss) : RefSAE.hunt(txt("secret"), sta, bss)
        let ap = RefSAE(pwe, h2e: h2e)
        if h2e { ap.rejected = le16(20) }
        let base = saeStart("secret", h2e: h2e)
        let status = h2e ? 126 : 0
        let mine = sized { base.writeCommit(into: $0) }!
        check(cut(mine, 0, 8) == authBody(1, status, le16(19)) && mine.count == 104)
        s = base
        let token = seq(32, 100)
        let ask = authBody(1, 76, le16(19) + (h2e ? ie(255, [93] + token) : token))
        let again = saeStep(&s, ask).1
        check(again == (h2e ? mine + ie(255, [93] + token) : authBody(1, 0, le16(19) + token + tail(mine, 8))))
        check(sized { s.retransmit(into: $0) } == again)
        // Malformed and reflected commits change nothing.
        let good = ap.message
        var junk = [mine, authBody(2, 0, rep(0, 34)), authBody(1, 0, [], alg: 0), cut(good, 0, 50),
                    cut(good, 0, 8) + small(1) + tail(good, 40), cut(good, 0, 8) + order + tail(good, 40), flip(good, 100)]
        if h2e { junk.append(cut(good, 0, 104) + ie(255, [92] + le16(19))); junk.append(cut(good, 0, 104) + ie(255, [33, 65])) }
        for j in junk { check(saeStep(&s, j).0 == .ignored && s.state == .committed) }
        ap.process(tail(mine, 8))
        let c1 = saeStep(&s, good).1
        check(ap.verify(c1) && getLE(c1, 6, 2) == 1)
        let c2 = saeStep(&s, good).1
        check(ap.verify(c2) && getLE(c2, 6, 2) == 2)
        check(saeStep(&s, flip(ap.confirm(), 20)).0 == .ignored)
        check(saeStep(&s, c1).0 == .ignored)
        check(saeStep(&s, ap.confirm()).0 == .accepted)
        let k = saeKeys(s)!
        check(k.0 == ap.pmk && k.1 == ap.pmkid)

        s = base; check(saeStep(&s, authBody(1, 77, le16(19))).0 == .failed(77) && s.state == .failed)
        s = base; check(saeStep(&s, authBody(1, h2e ? 0 : 126, tail(good, 6))).0 == .failed(1))
        s = base; check(saeStep(&s, authBody(1, status, le16(20) + tail(good, 8))).0 == .failed(77))
        s = base
        for _ in 0..<3 { _ = saeStep(&s, ask) }
        check(saeStep(&s, ask).0 == .failed(76))
        s = base; _ = saeStep(&s, good)
        check(saeStep(&s, authBody(2, 15)).0 == .failed(15))
    }
    s = saeStart("secret", h2e: true, id: "bob")
    check(tail(sized { s.writeCommit(into: $0) }!, 104) == ie(255, [33] + txt("bob")))
    rnd.fail = true
    check(!s.prepare(password: keep("x"), ssid: keep("y"), own: 1, peer: 2, hashToElement: true, random: &rnd))
}

// MARK: Authenticator

func suite(_ n: UInt8) -> B { [0x00, 0x0f, 0xac, n] }
func rsn(_ akms: [UInt8], caps: Int = 0, group: UInt8 = 4, pair: [UInt8] = [4]) -> B {
    le16(1) + suite(group) + le16(pair.count) + pair.flatMap(suite) + le16(akms.count) + akms.flatMap(suite) + le16(caps)
}
func kde(_ t: UInt8, _ d: B) -> B { ie(0xdd, suite(t) + d) }

final class Authenticator {
    let akm: Int
    var pmk: B
    var rsnBody: B
    var rsnx: B
    var pmf: Bool
    var counter: UInt64 = 0
    var anonce = Ref.sha256(txt("anonce"))
    var ptk = B()
    var gtk = seq(16, 0x40), gtkIndex: UInt8 = 1
    var igtk = seq(16, 0x80), igtkIndex = 4
    var rsc: UInt64 = 0x0102_0304_0506
    var ipn: UInt64 = 10
    var snonce = B()

    init(akm: Int, pmk: B, rsn: B, rsnx: B = [], pmf: Bool = false) {
        self.akm = akm; self.pmk = pmk; rsnBody = rsn; self.rsnx = rsnx; self.pmf = pmf
    }
    var version: Int { akm == 2 ? 2 : akm == 6 ? 3 : 0 }
    var tk: B { tail(ptk, 32) }

    func mic(_ f: B) -> B {
        var z = f
        z.replaceSubrange(81..<97, with: rep(0, 16))
        let k = cut(ptk, 0, 16)
        switch akm {
        case 2: return cut(Ref.hmac1(k, z), 0, 16)
        case 18: return cut(Ref.hmac(k, z), 0, 16)
        default: return Ref.cmac(k, z)
        }
    }
    func sign(_ f: B) -> B { var g = f; g.replaceSubrange(81..<97, with: mic(f)); return g }
    func valid(_ f: B) -> Bool { f.count >= 99 && cut(f, 81, 16) == mic(f) }

    func frame(_ info: Int, len: Int = 16, nonce: B = rep(0, 32), rsc: UInt64 = 0, data: B = [], signed: Bool = true) -> B {
        counter += 1
        var f = [2, 3] + be16(95 + data.count) + [2] + be16(info | version) + be16(len) + be(counter, 8) + nonce
        f += rep(0, 16) + le(rsc, 8) + rep(0, 24) + be16(data.count) + data
        return signed ? sign(f) : f
    }
    func m1() -> B { frame(0x88, nonce: anonce, data: kde(4, seq(16)), signed: false) }
    func derive(_ m2: B) {
        snonce = cut(m2, 17, 32)
        let (a, b) = anonce.lexicographicallyPrecedes(snonce) ? (anonce, snonce) : (snonce, anonce)
        let d = mac(min(sta, bss)) + mac(max(sta, bss)) + a + b
        ptk = akm == 2 ? Ref.prf(pmk, "Pairwise key expansion", d, 48) : Ref.kdf(pmk, "Pairwise key expansion", d, 48)
    }
    func wrap(_ d: B) -> B {
        var p = d
        if p.count < 16 || p.count % 8 != 0 { p.append(0xdd); while p.count < 16 || p.count % 8 != 0 { p.append(0) } }
        return Ref.wrap(cut(ptk, 16, 16), p)
    }
    var groupKeys: B { kde(1, [gtkIndex, 0] + gtk) + (pmf ? kde(9, le16(igtkIndex) + le(ipn, 6) + igtk) : []) }
    var elements: B { ie(48, rsnBody) + (rsnx.isEmpty ? [] : ie(244, rsnx)) }
    func m3(_ data: B? = nil, info: Int = 0x13c8, len: Int = 16) -> B {
        frame(info, len: len, nonce: anonce, rsc: rsc, data: wrap(data ?? elements + groupKeys))
    }
    func g1(_ data: B? = nil) -> B { frame(0x1380, len: 0, rsc: rsc, data: wrap(data ?? groupKeys)) }
}

struct InstalledKey: Equatable {
    var index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: B, counter: UInt64
}

final class Host: WPASupplicantHost {
    var sent = [B](), keys = [InstalledKey](), log = [String]()
    var failInstall = false, noBIP = false
    func sendEAPOL(_ f: In) -> DriverStatus { sent.append(array(f)); log.append("send"); return .success }
    func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: In, receiveCounter: UInt64) -> DriverStatus {
        if failInstall { return .fault }
        if noBIP && cipher == .bipCMAC128 { return .unsupported }
        keys.append(InstalledKey(index: index, cipher: cipher, pairwise: pairwise, key: array(key), counter: receiveCounter))
        log.append("key")
        return .success
    }
}

final class Pair {
    var s = WPASupplicant()
    var host = Host()
    var rnd = MockRandom(7)
    let a: Authenticator
    init(_ akm: WPAAKM = .psk, pmf: Bool = false, rsnx: B = []) {
        let body = rsn([akm.rawValue], caps: pmf ? 0xc0 : 0)
        a = Authenticator(akm: Int(akm.rawValue), pmk: seq(32, 3), rsn: body, rsnx: rsnx, pmf: pmf)
        check(s.start(WPASelection(akm: akm, managementProtection: pmf), pmk: keep(a.pmk), authenticator: bss, supplicant: sta,
                      rsn: keep(body), rsnx: keep(rsnx)))
    }
    func rx(_ f: B, enc: Bool = false) -> WPAStep { r(f) { s.receive($0, encrypted: enc, host: &host, random: &rnd) } }
    @discardableResult func begin() -> B { check(rx(a.m1()) == .progress); a.derive(host.sent.last!); return host.sent.last! }
    func finish() { begin(); check(rx(a.m3()) == .completed) }
}

func supplicantTests() {
    // Selection.
    func pick(_ s: WirelessSecurity, _ b: B, _ x: B = [], _ band: WirelessBand = .ghz5) -> WPASelection? {
        WPASelection.choose(s, rsn: keep(b), rsnx: keep(x), band: band)
    }
    check(pick(.wpa2Personal, rsn([2])) == WPASelection(akm: .psk, managementProtection: false))
    check(pick(.wpa2Personal, rsn([2, 6], caps: 0x80)) == WPASelection(akm: .pskSHA256, managementProtection: true))
    check(pick(.wpa2Personal, rsn([2], caps: 0xc0)) == WPASelection(akm: .psk, managementProtection: true))
    check(pick(.wpa2Personal, rsn([2], group: 2, pair: [2, 4])) == nil)
    check(pick(.wpa2Personal, rsn([2], caps: 0x40)) == nil)
    check(pick(.wpa3Personal, rsn([2, 8], caps: 0x80), [0x20]) == WPASelection(akm: .sae, managementProtection: true, hashToElement: true))
    check(pick(.wpa3Personal, rsn([8])) == nil && pick(.wpa3Personal, rsn([2], caps: 0xc0)) == nil)
    check(pick(.wpa3Personal, rsn([8], caps: 0xc0), [], .ghz6) == nil)
    check(pick(.wpa3Personal, rsn([8], caps: 0xc0), [0x20], .ghz6) != nil)
    check(pick(.enhancedOpen, rsn([18], caps: 0xc0))?.akm == .owe)
    check(WPARSNElement(keep(cut(rsn([2]), 0, 11))) == nil && WPARSNElement(keep([2, 0])) == nil)
    check(WPARSNElement(keep(rsn([2], caps: 0xc0) + le16(0) + suite(6)))?.groupManagement == 6)
    check(sized { WPASelection(akm: .sae, managementProtection: true).write(into: $0) }
          == hx("30140100000fac040100000fac040100000fac08c000f40120"))

    for (akm, pmf, x) in [(WPAAKM.psk, false, B()), (.psk, true, []), (.pskSHA256, true, []), (.sae, true, [0x20]), (.owe, true, [])] {
        let p = Pair(akm, pmf: pmf, rsnx: x), a = p.a
        let m2 = p.begin()
        check(a.valid(m2) && getBE(m2, 5, 2) == a.version | 0x108 && getBE(m2, 7, 2) == 0 && getBE(m2, 9, 8) == 1)
        check(getBE(m2, 2, 2) == m2.count - 4 && getBE(m2, 97, 2) == m2.count - 99 && m2[4] == 2)
        check(tail(m2, 99) == sized { p.s.selection.write(into: $0) }!)
        // A repeated message 1 keeps the same nonce.
        let m2b = p.begin()
        check(cut(m2b, 17, 32) == cut(m2, 17, 32) && a.valid(m2b))
        p.host.log = []
        let m3 = a.m3()
        check(p.rx(m3 + rep(0, 6)) == .completed && p.s.state == .established)
        let m4 = p.host.sent.last!
        check(a.valid(m4) && getBE(m4, 5, 2) == a.version | 0x308 && m4.count == 99 && cut(m4, 17, 32) == rep(0, 32))
        check(p.host.log.prefix(2) == ["send", "key"])
        var want = [InstalledKey(index: 0, cipher: .ccmp128, pairwise: true, key: a.tk, counter: 0),
                    InstalledKey(index: 1, cipher: .ccmp128, pairwise: false, key: a.gtk, counter: a.rsc)]
        if pmf { want.append(InstalledKey(index: 4, cipher: .bipCMAC128, pairwise: false, key: a.igtk, counter: 10)) }
        check(p.host.keys == want)

        // Replay, then a genuine retransmission that must not reinstall.
        check(p.rx(m3) == .ignored && p.s.problem == .replay)
        let n = p.host.sent.count
        check(p.rx(a.m3()) == .progress && p.host.sent.count == n + 1 && a.valid(p.host.sent.last!))
        check(p.host.keys == want)

        // Group rekey.
        a.gtk = seq(16, 0x50); a.gtkIndex = 2; a.igtk = seq(16, 0x90); a.igtkIndex = 5
        let g = a.g1()
        check(p.rx(flip(g, 90), enc: true) == .ignored && p.s.problem == .badMIC)
        check(p.rx(g, enc: true) == .progress && p.s.groupRekeys == 1)
        let g2 = p.host.sent.last!
        check(a.valid(g2) && getBE(g2, 5, 2) == a.version | 0x300)
        check(p.host.keys.contains(InstalledKey(index: 2, cipher: .ccmp128, pairwise: false, key: a.gtk, counter: a.rsc)))
        let count = p.host.keys.count
        check(p.rx(g, enc: true) == .ignored)
        check(p.rx(a.g1(), enc: true) == .progress && p.host.keys.count == count && p.s.groupRekeys == 1)

        if pmf {
            func bip(_ c: UInt64, _ k: B) -> B {
                let f = hx("c0000000ffffffffffff") + mac(bss) + mac(bss) + [0, 0, 2, 0]
                let m = [0x4c, 16] + le16(5) + le(c, 6)
                return f + m + cut(Ref.cmac(k, cut(f, 0, 2) + cut(f, 4, 18) + [2, 0] + m + rep(0, 8)), 0, 8)
            }
            check(!p.s.verifyGroupManagement(keep(bip(10, a.igtk))))
            check(!p.s.verifyGroupManagement(keep(bip(11, seq(16)))))
            check(p.s.verifyGroupManagement(keep(bip(11, a.igtk))))
            check(!p.s.verifyGroupManagement(keep(bip(11, a.igtk))))
            check(p.rx(a.m1()) == .ignored && p.s.problem == .unprotected)
        }

        // Pairwise rekey uses a fresh nonce; until it completes the old key works.
        let old = a.ptk
        a.anonce = Ref.sha256(txt("again"))
        check(p.rx(a.m1(), enc: true) == .progress)
        let re = p.host.sent.last!
        check(getBE(re, 5, 2) == a.version | 0x308 && cut(re, 17, 32) != cut(m2, 17, 32))
        a.gtk = seq(16, 0x60)
        check(p.rx(a.g1(), enc: true) == .progress && a.valid(p.host.sent.last!))
        a.derive(re)
        check(a.ptk != old && p.rx(a.m3(), enc: true) == .progress)
        check(p.host.keys.last == InstalledKey(index: 0, cipher: .ccmp128, pairwise: true, key: a.tk, counter: 0))
    }

    // Forged and malformed frames are ignored.
    var p = Pair()
    p.a.ptk = seq(48)
    check(p.rx(p.a.m3()) == .ignored && p.s.problem == .outOfOrder)
    check(p.rx(p.a.g1()) == .ignored)
    let m1 = p.a.m1()
    for n in 0..<m1.count { check(p.rx(cut(m1, 0, n)) == .ignored) }
    var bad = m1; bad[6] = 0x8b
    check(p.rx(bad) == .ignored && p.s.problem == .wrongVersion)
    bad = m1; bad[6] = 0x0a
    check(p.rx(bad) == .ignored)
    bad = m1; bad[98] = 200
    check(p.rx(bad) == .ignored)
    // A forged message 1 with a huge counter does not lock out the real one.
    bad = m1; bad[9] = 0x7f
    check(p.rx(bad) == .progress)
    p.begin()
    let m3 = p.a.m3()
    check(p.rx(flip(m3, 85)) == .ignored && p.s.problem == .badMIC && p.host.keys.isEmpty)
    check(p.rx(m3) == .completed)

    func fatal(_ want: WPAStep, _ why: WPAProblem, _ akm: WPAAKM = .psk, pmf: Bool = false, x: B = [], line: UInt = #line,
               _ make: (Authenticator) -> B) {
        let q = Pair(akm, pmf: pmf, rsnx: x)
        q.begin()
        check(q.rx(make(q.a)) == want && q.s.problem == why && q.host.keys.isEmpty && q.host.sent.count == 1, "\(q.s.problem)", line: line)
        check(q.rx(q.a.m3()) == .ignored)
    }
    fatal(.failed(17), .downgrade) { $0.m3(ie(48, rsn([2, 8], caps: 0x80)) + $0.groupKeys) }
    fatal(.failed(17), .downgrade) { $0.m3($0.groupKeys) }
    fatal(.failed(17), .downgrade, .sae, pmf: true) { $0.m3(ie(48, $0.rsnBody) + ie(244, [0x20]) + $0.groupKeys) }
    fatal(.failed(17), .downgrade, .sae, pmf: true, x: [0x20]) { $0.m3(ie(48, $0.rsnBody) + $0.groupKeys) }
    fatal(.failed(1), .missingKey) { $0.m3($0.elements) }
    fatal(.failed(1), .badKeyLength) { $0.m3(len: 32) }
    fatal(.failed(1), .badKeyLength) { $0.m3($0.elements + kde(1, [1, 0] + seq(32))) }
    fatal(.failed(1), .badKeyData) { $0.frame(0x13c8, nonce: $0.anonce, data: seq(40)) }
    fatal(.failed(1), .badKeyData) { $0.frame(0x3c8, nonce: $0.anonce, data: $0.elements + $0.groupKeys) }
    fatal(.failed(1), .badKeyData) { $0.m3(info: 0x1388) }
    fatal(.failed(1), .badKeyData, .pskSHA256, pmf: true) { $0.igtkIndex = 9; return $0.m3() }
    fatal(.failed(1), .nonceMismatch) { $0.anonce[0] ^= 1; return $0.m3() }
    p = Pair(); p.begin(); p.host.failInstall = true
    check(p.rx(p.a.m3()) == .failed(1) && p.s.problem == .installFailed)
    p = Pair(.pskSHA256, pmf: true); p.host.noBIP = true; p.finish()
    check(p.host.keys.count == 2 && p.s.igtkIndex == 4)
    p = Pair(); p.rnd.fail = true
    check(p.rx(p.a.m1()) == .failed(1) && p.s.problem == .noRandom)
}

// MARK: Access point and chip simulation

func elements(_ b: B) -> [(UInt8, B)] {
    var o = 0, out = [(UInt8, B)]()
    while o + 2 <= b.count { let n = Int(b[o + 1]); check(o + 2 + n <= b.count); out.append((b[o], cut(b, o + 2, n))); o += 2 + n }
    check(o == b.count)
    return out
}

final class SimAP {
    var id = bss
    var name = "home"
    var mhz: UInt16 = 2437
    var dBm: Int8 = -50
    var akms: [UInt8] = [2]
    var caps = 0
    var rsnx = B()
    var password = "correct horse"
    var pmk = B()
    var extraRates = B()

    var authStatus = 0, assocStatus = 0, comeback = 0
    var dropAuth = 0, dropAssoc = 0
    var holdHandshake = false, earlyM1 = false, answerQueries = true
    var token: B?
    var rejectConfirm = false
    var tamperM3 = false
    var pwe: B?

    var sae: RefSAE?
    var auth: Authenticator?
    var clientRSN = B(), clientRSNX = B(), request = B()
    var auths = [B](), assocs = 0, departures = [(Int, Bool)](), queries = [B]()
    var badMICs = 0, acks = 0
    var authorized = false
    var oweKey = try! P256.KeyAgreement.PrivateKey(rawRepresentation: Ref.sha256(txt("owe")))
    weak var chip: SimChip?

    init(_ akms: [UInt8] = [2], caps: Int = 0, rsnx: B = []) { self.akms = akms; self.caps = caps; self.rsnx = rsnx }
    var rsnBody: B { rsn(akms, caps: caps) }
    var h2e: Bool { !rsnx.isEmpty && rsnx[0] & 0x20 != 0 }

    func mgmt(_ sub: Int, _ body: B, to: UInt64 = sta, protect: Bool = false) -> B {
        [UInt8(sub << 4), protect ? 0x40 : 0, 0, 0] + mac(to) + mac(id) + mac(id) + [0x10, 0] + body
    }
    var rates: B { mhz < 3000 ? [0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24] : [0x8c, 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c] }
    func beacon(probe: Bool = false, hide: Bool = false) -> B {
        var b = rep(0, 8) + le16(100) + le16(akms.isEmpty ? 0x401 : 0x411)
        b += ie(0, hide ? [] : txt(name)) + ie(1, rates)
        if mhz < 3000 { b += ie(3, [UInt8((Int(mhz) - 2407) / 5)]) }
        if !probe { b += ie(5, [0, 3, 0, 0]) }
        if !akms.isEmpty { b += ie(48, rsnBody) }
        let more = (mhz < 3000 ? [0x30, 0x48, 0x60, 0x6c] : B()) + extraRates
        if !more.isEmpty { b += ie(50, more) }
        if !rsnx.isEmpty { b += ie(244, rsnx) }
        return mgmt(probe ? 5 : 8, b, to: probe ? sta : 0xffff_ffff_ffff)
    }
    func send(_ f: B) { chip!.events.append((.management(length: f.count, frequencyMHz: mhz, signalDBm: dBm), f)) }
    func data(_ type: Int, _ d: B, enc: Bool, from: UInt64? = nil, to: UInt64 = sta) {
        let f = mac(to) + mac(from ?? id) + be16(type) + d
        chip!.events.append((.data(length: f.count, decrypted: enc), f))
    }
    func eapol(_ f: B) { data(0x888e, f, enc: authorized) }
    func kick(_ reason: Int = 3, protect: Bool? = nil) { send(mgmt(12, le16(reason), protect: protect ?? (auth?.pmf == true && authorized))) }

    func receive(_ f: B) {
        check(addr(f, 4) == id && addr(f, 10) == sta && addr(f, 16) == id)
        let body = tail(f, 24), prot = f[1] & 0x40 != 0
        switch f[0] >> 4 {
        case 11: authentication(body)
        case 0: association(body)
        case 12: departures.append((getLE(body, 0, 2), prot)); authorized = false
        case 13:
            check(prot && body[0] == 8)
            queries.append(body)
            if body[1] == 0 && answerQueries { send(mgmt(13, [8, 1] + tail(body, 2), protect: true)) }
        default: check(false, "unexpected management frame")
        }
    }

    func authentication(_ b: B) {
        auths.append(b)
        if dropAuth > 0 { dropAuth -= 1; return }
        authorized = false
        if authStatus != 0 { send(mgmt(11, authBody(getLE(b, 0, 2) == 3 ? 1 : 2, authStatus, alg: getLE(b, 0, 2)))); return }
        if getLE(b, 0, 2) == 0 { check(b == [0, 0, 1, 0, 0, 0]); send(mgmt(11, authBody(2, 0, alg: 0))); return }
        check(getLE(b, 0, 2) == 3 && akms.contains(8))
        if getLE(b, 2, 2) == 1 {
            check(getLE(b, 4, 2) == (h2e ? 126 : 0) && getLE(b, 6, 2) == 19)
            var c = tail(b, 8)
            if let t = token {
                let want = h2e ? ie(255, [93] + t) : t
                if c.count == 96 { send(mgmt(11, authBody(1, 76, le16(19) + want))); return }
                if h2e { check(tail(c, 96) == want); c = cut(c, 0, 96) } else { check(cut(c, 0, t.count) == t); c = tail(c, t.count) }
            }
            check(c.count == 96)
            if pwe == nil { pwe = h2e ? RefSAE.direct(txt(password), txt(name), sta, id) : RefSAE.hunt(txt(password), sta, id) }
            let s = RefSAE(pwe!, h2e: h2e)
            s.process(c); sae = s; pmk = s.pmk
            send(mgmt(11, s.message))
        } else if sae!.verify(b) { send(mgmt(11, sae!.confirm())) }
        else if rejectConfirm { send(mgmt(11, authBody(2, 15))) }
    }

    func association(_ b: B) {
        assocs += 1; request = b
        if dropAssoc > 0 { dropAssoc -= 1; return }
        check(getLE(b, 0, 2) & 0x11 == (akms.isEmpty ? 1 : 0x11))
        let ies = elements(tail(b, 4))
        func get(_ i: UInt8) -> B? { ies.first { $0.0 == i }?.1 }
        check(get(0) == txt(name))
        check(get(1) == rates.map { $0 & 0x7f })
        if comeback > 0 { comeback -= 1; send(mgmt(1, le16(0x411) + le16(30) + le16(0) + ie(56, [3] + le32(500)))); return }
        if assocStatus != 0 { send(mgmt(1, le16(0x411) + le16(assocStatus) + le16(0))); return }
        var resp = le16(akms.isEmpty ? 0x401 : 0x411) + le16(0) + le16(0xc005) + ie(1, rates) + ie(255, [36, 0, 0, 0, 0, 0, 0])
        if akms.isEmpty { check(get(48) == nil); send(mgmt(1, resp)); return }
        clientRSN = get(48)!; clientRSNX = get(244) ?? []
        let akm = clientRSN[17], pmf = clientRSN[18] & 0x80 != 0
        check(akms.contains(akm) && cut(clientRSN, 0, 17) == cut(rsn([akm]), 0, 17))
        if caps & 0x40 != 0 { check(pmf) }
        if akm == 8 { check(clientRSNX == [0x20] && sae != nil) }
        if akm == 18 {
            let dh = get(255)!
            check(cut(dh, 0, 3) == [32, 19, 0])
            let c = tail(dh, 3), a = cut(B(oweKey.publicKey.rawRepresentation), 0, 32)
            let peer = try! P256.KeyAgreement.PublicKey(compressedRepresentation: [2] + c)
            let z = try! oweKey.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { B($0) }
            pmk = Ref.expand(Ref.hmac(c + a + le16(19), z), "OWE Key Generation", 32)
            resp += ie(255, [32, 19, 0] + a)
        }
        if pmk.isEmpty { pmk = Ref.pbkdf2(password, name) }
        let a = Authenticator(akm: Int(akm), pmk: pmk, rsn: rsnBody, rsnx: rsnx, pmf: pmf)
        auth = a
        if earlyM1 { eapol(a.m1()) }
        send(mgmt(1, resp))
        if !earlyM1 && !holdHandshake { eapol(a.m1()) }
    }

    func receiveEAPOL(_ f: B) {
        let a = auth!, info = getBE(f, 5, 2)
        check(UInt64(getBE(f, 9, 8)) == a.counter)
        if info & 0x08 != 0 && f.count > 99 {
            a.derive(f)
            guard a.valid(f) else { badMICs += 1; return }
            check(tail(f, 99) == ie(48, clientRSN) + (clientRSNX.isEmpty ? [] : ie(244, clientRSNX)))
            eapol(tamperM3 ? a.m3(ie(48, rsn(akms, caps: caps | 0x0c)) + a.groupKeys) : a.m3())
        } else {
            check(a.valid(f))
            acks += 1; authorized = true
        }
    }
}

final class SimChip: WirelessLink {
    var address = sta
    var aps: [SimAP]
    var events = [(WirelessLinkEvent, B)]()
    var current: SimAP?
    var log = [String]()
    var keys = [InstalledKey]()
    var sent = [B]()
    var assoc: WirelessAssociation?
    var prepared = B()
    var fail: String?
    var on = false, authorized = false
    var holdScan = false

    init(_ aps: SimAP...) { self.aps = aps; for a in aps { a.chip = self } }
    func op(_ s: String) -> DriverStatus { log.append(s); return fail == s ? .fault : .success }
    func power(_ on: Bool) -> DriverStatus { let s = op("power"); if s == .success { self.on = on }; return s }
    func setCountry(_ code: UInt16) -> DriverStatus { op("country") }
    func beginScan() -> DriverStatus {
        for a in aps { a.send(a.beacon()); a.send(a.beacon(probe: true)) }
        if !holdScan { events.append((.scanDone, [])) }
        return op("scan")
    }
    func prepareJoin(_ n: WirelessNetwork, beacon: In) -> DriverStatus {
        current = aps.first { $0.id == n.bssid }; prepared = array(beacon); keys = []; authorized = false
        return op("prepare")
    }
    func sendManagement(_ f: In) -> DriverStatus { current!.receive(array(f)); return .success }
    func associated(_ a: WirelessAssociation, response: In) -> DriverStatus {
        check(response[0] == 0x10); assoc = a; return op("associated")
    }
    func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: In, receiveCounter: UInt64) -> DriverStatus {
        keys.append(InstalledKey(index: index, cipher: cipher, pairwise: pairwise, key: array(key), counter: receiveCounter))
        return op("key")
    }
    func authorize() -> DriverStatus { authorized = true; return op("authorize") }
    func sendData(_ e: In) -> DriverStatus {
        let f = array(e)
        if getBE(f, 12, 2) == 0x888e {
            check(addr(f, 0) == current!.id && addr(f, 6) == sta)
            log.append("eapol"); current!.receiveEAPOL(tail(f, 14))
        } else { check(authorized); sent.append(f) }
        return .success
    }
    func leave() -> DriverStatus { current = nil; authorized = false; return op("leave") }
    func nextEvent(into b: Out) -> WirelessLinkEvent {
        guard !events.isEmpty else { return .none }
        let (e, f) = events.removeFirst()
        b.copyBytes(from: f)
        return e
    }
}

typealias MLME = WirelessMLME<SimChip, MockClock, MockRandom>
let pskHex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

final class Rig {
    let chip: SimChip
    let clock = MockClock()
    let rnd = MockRandom(21)
    var m: MLME
    var found = [WirelessNetwork]()

    init(_ aps: SimAP..., scan: Bool = true) {
        chip = SimChip()
        chip.aps = aps
        for a in aps { a.chip = chip; if a.pmk.isEmpty && !a.akms.contains(8) { a.pmk = hx(pskHex) } }
        clock.step = 0
        var ar = arena(MLME.storageNeeded(beacons: 4, receiveSlots: 4))
        m = MLME(link: chip, clock: clock, random: rnd, arena: &ar, beacons: 4, receiveSlots: 4)!
        check(m.power(true) == .success)
        if scan { _ = self.scan() }
    }
    convenience init() { self.init(SimAP()) }

    func drain() -> [String] {
        var out = [String]()
        while true {
            switch m.nextEvent() {
            case .none: return out
            case .found(let b): found.append(b.network); out.append("found")
            case .scanDone: out.append("done")
            case .joined: out.append("joined")
            case .left(let r): out.append("left \(r)")
            case .failed: out.append("failed")
            }
        }
    }
    func wait(_ ms: Int) -> [String] {
        var out = [String]()
        for _ in stride(from: 0, to: ms, by: 100) { clock.t += 100_000; out += drain() }
        return out
    }
    @discardableResult func scan() -> [String] { found = []; check(m.beginScan() == .success); return drain() }
    func join(_ c: String = pskHex, _ i: Int = 0) -> [String] {
        check(m.beginJoin(found[i], credential: keep(c)) == .success)
        return drain()
    }
    func recv() -> B? {
        let b = bytes(2000)
        if case .frame(let n) = m.receive(into: b) { return Array(array(b)[0..<n]) }
        return nil
    }
    func xmit(_ type: Int = 0x800, from: UInt64 = sta) -> DriverStatus { m.transmit(keep(mac(bss) + mac(from) + be16(type) + seq(40))) }
}

func mlmeTests() {
    // Lifecycle and scanning.
    var tiny = arena(1000)
    check(MLME(link: SimChip(), clock: MockClock(), random: MockRandom(), arena: &tiny) == nil)
    var ap = SimAP()
    var g = Rig(ap, scan: false)
    check(g.m.hardwareAddress == sta && g.m.capabilities.medium == .wifi && g.m.carrier.state == .down)
    check(g.m.setCountry(0x5553) == .success && g.m.leave() == .notReady && g.xmit() == .notReady)
    let ghost = WirelessNetwork(ssid: WirelessSSID(keep("home"))!, bssid: bss, frequencyMHz: 2437, signalDBm: -50, security: .wpa2Personal)
    check(g.m.beginJoin(ghost, credential: keep(pskHex)) == .invalidArgument && g.m.diagnostics.problem == .unknownNetwork)
    check(g.scan() == ["found", "done"])
    var lie = g.found[0]; lie.security = .open
    check(g.m.beginJoin(lie, credential: keep("")) == .denied && g.m.diagnostics.problem == .securityMismatch)
    lie = g.found[0]; lie.ssid = WirelessSSID(keep("other"))!
    check(g.m.beginJoin(lie, credential: keep(pskHex)) == .denied)
    check(g.m.beginJoin(g.found[0], credential: keep("short")) == .invalidArgument)

    // WPA2 with a passphrase, gating, and data.
    ap.pmk = []; ap.holdHandshake = true
    check(g.join("correct horse").isEmpty && g.m.state == .handshaking && g.m.carrier.state == .negotiating)
    check(g.chip.prepared == ap.beacon())
    check(g.chip.assoc == WirelessAssociation(bssid: bss, frequencyMHz: 2437, associationID: 5, beaconInterval: 100,
                                              capabilities: 0x411, dtimPeriod: 3, protected: true, generation: 6))
    check(elements(tail(ap.request, 4)).first { $0.0 == 50 }?.1 == [0x30, 0x48, 0x60, 0x6c])
    check(g.xmit() == .notReady && g.m.beginScan() == .busy)
    ap.data(0x800, seq(50), enc: false)
    ap.data(0x888e, ap.auth!.m1(), enc: false, from: 0x0200_0000_0001)
    check(g.recv() == nil && g.m.diagnostics.droppedGated == 1 && g.m.diagnostics.droppedEAPOL == 1)
    ap.auth!.counter = 0
    ap.eapol(ap.auth!.m1())
    check(g.drain() == ["joined"] && g.m.carrier.state == .up && ap.authorized)
    check(Array(g.chip.log.suffix(5)) == ["eapol", "eapol", "key", "key", "authorize"])
    check(g.chip.keys[0].key == ap.auth!.tk)
    ap.data(0x800, seq(50), enc: false)
    ap.data(0x800, seq(50), enc: true, from: sta)
    ap.data(0x800, seq(50), enc: true, to: 0x0200_0000_0009)
    check(g.recv() == nil && g.m.diagnostics.droppedUnprotected == 1)
    ap.data(0x806, seq(30), enc: true, to: 0xffff_ffff_ffff)
    check(g.m.receive(into: bytes(20)) == .bufferTooSmall(required: 44))
    check(g.recv() == mac(0xffff_ffff_ffff) + mac(bss) + be16(0x806) + seq(30))
    for _ in 0..<6 { ap.data(0x800, seq(50), enc: true) }
    g.m.poll()
    check(g.m.diagnostics.droppedOverflow == 2)
    for _ in 0..<4 { check(g.recv() != nil) }
    check(g.xmit() == .success && g.chip.sent.count == 1)
    check(g.xmit(0x888e) == .denied && g.xmit(from: bss) == .invalidArgument)
    check(g.m.installKey(index: 0, cipher: .ccmp128, pairwise: true, key: keep(seq(16))) == .unsupported)
    ap.auth!.gtk = seq(16, 1); ap.auth!.gtkIndex = 2
    ap.eapol(ap.auth!.g1())
    check(g.drain().isEmpty && g.m.diagnostics.groupRekeys == 1 && ap.acks == 2 && g.chip.keys.count == 3)
    check(g.scan() == ["found", "done"] && g.m.state == .connected)
    check(rendered { g.m.describe(&$0) }.contains("akm=2"))
    // Deauthentication from someone else is ignored.
    let other = SimAP(); other.id = 0x0200_0000_0002
    ap.send(other.mgmt(12, le16(3)))
    check(g.drain().isEmpty)
    ap.kick(8)
    check(g.drain() == ["left 8"] && g.m.diagnostics.problem == .peerLeft && g.m.diagnostics.code == 8 && g.xmit() == .notReady)
    ap.holdHandshake = false; ap.earlyM1 = true
    check(g.join("correct horse") == ["joined"])
    check(g.m.leave() == .success && ap.departures.last! == (3, false) && g.drain().isEmpty)

    // Wrong passphrase.
    ap = SimAP(); g = Rig(ap)
    check(g.join("wrong password").isEmpty && ap.badMICs == 1)
    ap.eapol(ap.auth!.m3())
    check(g.drain().isEmpty && g.m.diagnostics.handshake == .badMIC && g.chip.keys.isEmpty)
    check(g.wait(9000) == ["left 15"] && g.m.diagnostics.problem == .handshakeTimeout && ap.departures.last! == (15, false))
    ap.tamperM3 = true
    check(g.join() == ["left 17"] && g.m.diagnostics.handshake == .downgrade && g.m.diagnostics.failedIn == .handshaking)

    // Retries, timeouts, and refusals.
    ap = SimAP(); g = Rig(ap)
    ap.dropAuth = 2; ap.dropAssoc = 1
    check(g.join().isEmpty && g.wait(2000) == ["joined"] && g.m.diagnostics.retries == 3)
    g.chip.events.append((.beaconLoss, []))
    check(g.drain() == ["left 4"])
    ap.dropAuth = 100
    check(g.join().isEmpty && g.wait(2000) == ["left 2"] && g.m.diagnostics.problem == .authTimeout)
    ap.dropAuth = 0; ap.dropAssoc = 100
    check(g.join().isEmpty && g.wait(2000) == ["left 1"] && g.m.diagnostics.problem == .assocTimeout)
    ap.dropAssoc = 0; ap.authStatus = 13
    check(g.join() == ["left 2"] && g.m.diagnostics.code == 13)
    ap.authStatus = 0; ap.assocStatus = 17
    check(g.join() == ["left 1"] && g.m.diagnostics.problem == .assocRejected && g.m.diagnostics.code == 17)
    ap.assocStatus = 0; ap.comeback = 1
    check(g.join().isEmpty && g.wait(400).isEmpty && g.wait(300) == ["joined"])
    g.chip.events.append((.failed, []))
    check(g.drain() == ["failed"] && g.m.carrier.state == .faulted && g.m.receive(into: bytes(100)) == .fault)
    check(g.m.power(true) == .success && g.m.state == .idle)
    g.scan()
    g.chip.fail = "prepare"
    check(g.m.beginJoin(g.found[0], credential: keep(pskHex)) == .fault)
    for step in ["associated", "key", "authorize"] {
        g.chip.fail = step
        check(g.join() == ["left 1"] && g.m.diagnostics.linkStatus == .fault && g.chip.current == nil, step)
    }
    g.chip.fail = nil
    g.rnd.fail = true
    check(g.join() == ["left 1"] && g.m.diagnostics.handshake == .noRandom)
    g.chip.holdScan = true
    check(g.scan() == ["found"] && g.m.beginScan() == .busy && g.wait(12_500) == ["done"])
    check(g.m.power(false) == .success && g.m.beginScan() == .notReady)

    // Open network, hidden network, cache pressure, malformed events.
    ap = SimAP([]); g = Rig(ap)
    check(g.m.setCapabilityElements(.ghz2, keep([45, 1, 9])) == .success && g.m.setCapabilityElements(.ghz2, keep([45, 9])) == .invalidArgument)
    check(g.join("") == ["joined"] && g.chip.assoc?.protected == false)
    check(elements(tail(ap.request, 4)).last! == (45, [9]))
    ap.data(0x800, seq(50), enc: false)
    check(g.recv() != nil)
    _ = g.m.leave()
    g.chip.holdScan = true
    check(g.m.beginScan() == .success)
    g.chip.events = []
    ap.send(ap.beacon(hide: true)); ap.send(ap.beacon(probe: true))
    for i in 0..<6 { let o = SimAP([]); o.id = 0x0200_0000_0100 + UInt64(i); o.dBm = -90; o.chip = g.chip; o.send(o.beacon()) }
    g.chip.events.append((.management(length: 99999, frequencyMHz: 2437, signalDBm: 0), []))
    g.chip.events.append((.data(length: -5, decrypted: true), []))
    g.chip.events.append((.scanDone, []))
    g.found = []
    _ = g.drain()
    check(g.found.count == 5 && g.found[0].ssid.count == 0 && g.found[1].ssid.count == 4)
    check(g.join("", 1) == ["joined"])

    // AKM 6 with protected management frames.
    ap = SimAP([2, 6], caps: 0xc0); ap.mhz = 5180; g = Rig(ap)
    check(g.join() == ["joined"] && g.m.diagnostics.selection?.akm == .pskSHA256 && g.chip.assoc?.managementProtection == true)
    check(g.chip.keys.last?.cipher == .bipCMAC128)
    ap.kick(3, protect: false)
    ap.send(ap.mgmt(12, le16(3), to: 0xffff_ffff_ffff))
    check(g.drain().isEmpty && g.m.diagnostics.droppedManagement == 2)
    ap.send(ap.mgmt(13, [8, 0, 0x34, 0x12], protect: true))
    // The same with the CCMP header and MIC still attached.
    ap.send(ap.mgmt(13, hx("0100002000000000") + [8, 0, 0x78, 0x56] + rep(0, 8), protect: true))
    check(g.drain().isEmpty && ap.queries == [[8, 1, 0x34, 0x12], [8, 1, 0x78, 0x56]])
    ap.kick(7, protect: false)
    check(g.wait(1500).isEmpty && ap.queries.count == 3 && g.m.state == .connected)
    let a = ap.auth!
    let bc = ap.mgmt(12, le16(5), to: 0xffff_ffff_ffff)
    let mmie = [0x4c, 16] + le16(4) + le(11, 6)
    let signed = bc + mmie + cut(Ref.cmac(a.igtk, cut(bc, 0, 2) + cut(bc, 4, 18) + le16(5) + mmie + rep(0, 8)), 0, 8)
    ap.send(flip(signed, 40))
    check(g.drain().isEmpty)
    ap.send(signed)
    check(g.drain() == ["left 5"])
    check(g.join() == ["joined"])
    ap.send(ap.mgmt(10, hx("0200002000000000") + le16(8) + rep(0, 8), protect: true))
    check(g.drain() == ["left 8"])
    check(g.join() == ["joined"])
    ap.answerQueries = false
    ap.kick(6, protect: false)
    check(g.wait(1500) == ["left 2"] && g.m.diagnostics.problem == .peerGone)
    check(g.join() == ["joined"] && g.m.leave() == .success && ap.departures.last! == (3, true))

    // WPA3.
    ap = SimAP([2, 8], caps: 0x80); g = Rig(ap)
    ap.token = seq(32, 5); ap.dropAuth = 1
    check(g.join("correct horse").isEmpty && g.wait(1100) == ["joined"])
    check(g.m.diagnostics.selection == WPASelection(akm: .sae, managementProtection: true) && g.chip.keys[0].key == ap.auth!.tk)
    _ = g.m.leave()
    ap.token = nil
    check(g.join("wrong horse").isEmpty && g.wait(4000) == ["left 2"] && g.m.diagnostics.problem == .authTimeout)
    ap.rejectConfirm = true
    check(g.join("wrong horse") == ["left 2"] && g.m.diagnostics.code == 15)

    ap = SimAP([8], caps: 0xc0, rsnx: [0x20]); ap.mhz = 5955; ap.extraRates = [0xfb]; g = Rig(ap)
    ap.token = seq(32, 9)
    check(g.join("correct horse") == ["joined"] && g.m.diagnostics.selection?.hashToElement == true)
    ap.kick(1)
    check(g.drain() == ["left 1"])
    ap.authStatus = 77
    check(g.join("correct horse") == ["left 2"] && g.m.diagnostics.code == 77)

    // OWE.
    ap = SimAP([18], caps: 0xc0); g = Rig(ap)
    check(g.join("") == ["joined"] && g.chip.keys[0].key == ap.auth!.tk)

    // Driven through WirelessStation and the managed interface.
    ap = SimAP(); g = Rig(ap, scan: false)
    var station = WirelessStation(radio: g.m, clock: g.clock, storage: storage(4))
    var net = ManagedNetworkInterface(driver: g.m)
    check(station.setRadioEnabled(true) == .success && station.startScan() == .success)
    station.poll()
    check(station.associate(with: station.scanResult(at: 0)!, credential: keep(pskHex)) == .success)
    station.poll()
    check(station.state == .associated && net.carrier.state == .up)
    ap.data(0x800, seq(50), enc: true)
    check(net.receive(into: bytes(200)) == .frame(byteCount: 64))
    ap.kick(4); station.poll()
    check(station.state == .idle && station.lastReason == 4 && net.carrier.state == .down)
}

@main struct WPATests {
    static func main() {
        hashTests(); derivationTests(); aesTests(); curveTests()
        saeTests(); supplicantTests(); mlmeTests()
        print("wpa tests: \(checksRun) checks passed")
    }
}
