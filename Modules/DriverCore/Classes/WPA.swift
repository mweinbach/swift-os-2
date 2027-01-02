// RSN negotiation, key derivation, and frame protection for WPA2 and WPA3.

/// Owned bytes of fixed capacity.
struct WPABytes<let N: Int> {
    var raw = [N of UInt8](repeating: 0)
    var count = N

    init() {}
    init(_ b: UnsafeRawBufferPointer) { count = 0; set(b) }

    @discardableResult
    mutating func set(_ b: UnsafeRawBufferPointer) -> Bool {
        guard b.count <= N else { return false }
        count = b.count
        withUnsafeMutableBytes(of: &raw) { _ = Bytes.copy(b, into: $0) }
        return true
    }
    func with<R>(_ body: (UnsafeRawBufferPointer) -> R) -> R {
        withUnsafeBytes(of: raw) { body(Bytes.part($0, 0, count)) }
    }
    mutating func edit<R>(_ body: (UnsafeMutableRawBufferPointer) -> R) -> R {
        let n = count
        return withUnsafeMutableBytes(of: &raw) { body(Bytes.part($0, 0, n)) }
    }
    func matches(_ b: UnsafeRawBufferPointer) -> Bool { with { Bytes.constantTimeEqual($0, b) } }
    func copy(into out: UnsafeMutableRawBufferPointer) -> Bool { with { Bytes.copy($0, into: out) } }
    mutating func wipe() { CryptoScratch.wipe(&raw) }
}

/// Authentication and key management suites, by their 00-0F-AC number.
public enum WPAAKM: UInt8 {
    case psk = 2
    case pskSHA256 = 6
    case sae = 8
    case owe = 18

    var descriptorVersion: UInt16 {
        switch self {
        case .psk: return 2
        case .pskSHA256: return 3
        case .sae, .owe: return 0
        }
    }
}

/// The contents of an RSN element.
public struct WPARSNElement: Equatable {
    public var group: UInt8 = 0
    /// Bit n is set when CCMP-style suite n is offered as a pairwise cipher.
    public var pairwise: UInt32 = 0
    public var akms: UInt32 = 0
    public var capabilities: UInt16 = 0
    public var groupManagement: UInt8 = 6

    public var protectionRequired: Bool { capabilities & 0x40 != 0 }
    public var protectionCapable: Bool { capabilities & 0x80 != 0 }
    public func offers(_ a: WPAAKM) -> Bool { akms & (1 << UInt32(a.rawValue)) != 0 }

    /// Suite number under 00-0F-AC, or 0 for anything else.
    static func suite(_ v: UInt32) -> UInt8 { v >> 8 == 0x000fac ? UInt8(v & 0xff) : 0 }

    /// Parses the element body. Fields after the version are optional.
    public init?(_ body: UnsafeRawBufferPointer) {
        var r = ByteReader(body)
        guard r.u16() == 1 else { return nil }
        group = 4; pairwise = 1 << 4; akms = 1 << 1
        guard r.remaining > 0 else { return }
        group = Self.suite(Bytes.r32be(r.take(4), 0))
        guard r.ok else { return nil }
        guard r.remaining > 0 else { return }
        guard let p = Self.list(&r) else { return nil }
        pairwise = p
        guard r.remaining > 0 else { return }
        guard let a = Self.list(&r) else { return nil }
        akms = a
        guard r.remaining > 0 else { return }
        capabilities = r.u16()
        guard r.ok else { return nil }
        guard r.remaining > 0 else { return }
        r.skip(Int(r.u16()) * 16)
        guard r.ok else { return nil }
        guard r.remaining > 0 else { return }
        groupManagement = Self.suite(Bytes.r32be(r.take(4), 0))
        guard r.ok else { return nil }
    }

    private static func list(_ r: inout ByteReader) -> UInt32? {
        let n = Int(r.u16())
        guard r.ok, n > 0, n <= r.remaining / 4 else { return nil }
        var bits: UInt32 = 0, i = 0
        while i < n {
            let s = suite(Bytes.r32be(r.take(4), 0))
            if s > 0 && s < 32 { bits |= 1 << UInt32(s) }
            i += 1
        }
        return bits
    }
}

/// What this station chose from an access point's offer.
public struct WPASelection: Equatable {
    public var akm: WPAAKM
    public var managementProtection: Bool
    public var hashToElement = false

    public init(akm: WPAAKM, managementProtection: Bool, hashToElement: Bool = false) {
        self.akm = akm; self.managementProtection = managementProtection; self.hashToElement = hashToElement
    }

    /// Chooses CCMP-128 and the strongest suite of the requested class.
    /// `rsn` and `rsnx` are element bodies.
    public static func choose(_ security: WirelessSecurity, rsn body: UnsafeRawBufferPointer,
                              rsnx: UnsafeRawBufferPointer = Bytes.empty, band: WirelessBand = .ghz2) -> WPASelection? {
        guard let r = WPARSNElement(body), r.group == 4, r.pairwise & (1 << 4) != 0 else { return nil }
        if r.protectionRequired && !r.protectionCapable { return nil }
        let pmf = r.protectionCapable && r.groupManagement == 6
        if r.protectionRequired && !pmf { return nil }
        switch security {
        case .wpa2Personal:
            guard band != .ghz6 else { return nil }
            if pmf && r.offers(.pskSHA256) { return WPASelection(akm: .pskSHA256, managementProtection: true) }
            if r.offers(.psk) { return WPASelection(akm: .psk, managementProtection: pmf) }
            if r.offers(.pskSHA256) { return WPASelection(akm: .pskSHA256, managementProtection: pmf) }
            return nil
        case .wpa3Personal:
            guard pmf, r.offers(.sae) else { return nil }
            let h2e = Bytes.r8(rsnx, 0) & 0x20 != 0
            // 6 GHz allows only hash-to-element with protection required.
            if band == .ghz6 && !(h2e && r.protectionRequired) { return nil }
            return WPASelection(akm: .sae, managementProtection: true, hashToElement: h2e)
        case .enhancedOpen:
            guard pmf, r.offers(.owe) else { return nil }
            return WPASelection(akm: .owe, managementProtection: true)
        default: return nil
        }
    }

    /// Writes this station's RSN element and, for SAE, its RSN extension
    /// element. The same bytes go in the association request and message 2.
    public func write(into out: UnsafeMutableRawBufferPointer) -> Int? {
        var w = ByteWriter(out)
        w.u8(48); w.u8(20); w.u16(1)
        w.u32(0x04ac_0f00)
        w.u16(1); w.u32(0x04ac_0f00)
        w.u16(1); w.u32(0x00ac_0f00 | UInt32(akm.rawValue) << 24)
        let required = akm == .sae || akm == .owe
        w.u16(managementProtection ? (required ? 0xc0 : 0x80) : 0)
        if akm == .sae { w.u8(244); w.u8(1); w.u8(0x20) }
        return w.result
    }
}

public enum WPAKeys {
    /// The 32-byte PMK for a passphrase of 8...63 characters or 64 hex digits.
    public static func pmk(credential c: UnsafeRawBufferPointer, ssid: UnsafeRawBufferPointer,
                           into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 32, ssid.count <= 32,
              WirelessJoinPolicy.validate(security: .wpa2Personal, credential: c, allowOpen: false) == .success
        else { return false }
        guard c.count == 64 else { return RadioCrypto.pbkdf2SHA1(password: c, salt: ssid, iterations: 4096, into: out) }
        func digit(_ v: UInt8) -> UInt8 { let f = Bytes.fold(v); return f >= 97 ? f - 87 : f - 48 }
        var i = 0
        while i < 32 { out[i] = digit(c[i * 2]) << 4 | digit(c[i * 2 + 1]); i += 1 }
        return true
    }

    /// KCK || KEK || TK, 16 bytes each.
    public static func ptk(_ akm: WPAAKM, pmk: UnsafeRawBufferPointer, authenticator: UInt64, supplicant: UInt64,
                           anonce: UnsafeRawBufferPointer, snonce: UnsafeRawBufferPointer,
                           into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard pmk.count == 32, anonce.count == 32, snonce.count == 32, out.count == 48 else { return false }
        return CryptoScratch.with(76) { d in
            var w = ByteWriter(d)
            LinkAddress.write(min(authenticator, supplicant), &w); LinkAddress.write(max(authenticator, supplicant), &w)
            var i = 0
            while i < 32 && anonce[i] == snonce[i] { i += 1 }
            let aFirst = i == 32 || anonce[i] < snonce[i]
            w.raw(aFirst ? anonce : snonce); w.raw(aFirst ? snonce : anonce)
            let label = Bytes.view("Pairwise key expansion")
            return akm == .psk ? RadioCrypto.prfSHA1(key: pmk, label: label, data: w.written, into: out)
                               : RadioCrypto.kdfSHA256(key: pmk, label: label, context: w.written, into: out)
        }
    }

    /// The 16-byte MIC of an EAPOL-Key frame whose MIC field is taken as zero.
    public static func mic(_ akm: WPAAKM, kck: UnsafeRawBufferPointer, frame: UnsafeRawBufferPointer,
                           into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard kck.count == 16, out.count == 16, frame.count >= 99 else { return false }
        return CryptoScratch.with(48) { t in
            let zero = Bytes.part(Bytes.frozen(t), 32, 16)
            let head = Bytes.part(frame, 0, 81), tail = Bytes.rest(frame, from: 97)
            switch akm {
            case .pskSHA256, .sae: return RadioCrypto.cmac(key: kck, head, zero, tail, into: out)
            case .psk, .owe:
                let h: RadioHash = akm == .psk ? .sha1 : .sha256
                guard RadioCrypto.hmac(h, key: kck, head, zero, tail, into: Bytes.part(t, 0, h.length)) else { return false }
                return Bytes.copy(Bytes.frozen(t, 16), into: out)
            }
        }
    }

    /// OWE (RFC 8110) PMK and PMKID from 32-byte compact public keys.
    public static func owe(privateKey: UnsafeRawBufferPointer, client: UnsafeRawBufferPointer, ap: UnsafeRawBufferPointer,
                           isClient: Bool = true, pmk: UnsafeMutableRawBufferPointer,
                           pmkid: UnsafeMutableRawBufferPointer) -> Bool {
        guard client.count == 32, ap.count == 32, pmk.count == 32, pmkid.count == 16,
              !Bytes.equal(client, ap) else { return false }
        return CryptoScratch.with(200) { t in
            let peer = Bytes.part(t, 0, 64), z = Bytes.part(t, 64, 32), prk = Bytes.part(t, 96, 32), salt = Bytes.part(t, 128, 66)
            guard CurveP256.decompress(x: isClient ? ap : client, odd: false, into: peer),
                  CurveP256.sharedSecret(privateKey: privateKey, peer: Bytes.frozen(peer), into: z) else { return false }
            Bytes.copy(client, into: salt); Bytes.copy(ap, into: salt, at: 32); Bytes.w16(19, salt, 64)
            guard RadioCrypto.hmac(.sha256, key: Bytes.frozen(salt), Bytes.frozen(z), into: prk),
                  RadioCrypto.hkdfExpandSHA256(key: Bytes.frozen(prk), info: Bytes.view("OWE Key Generation"), into: pmk),
                  RadioCrypto.hash(.sha256, Bytes.frozen(salt, 64), into: z) else { return false }
            return Bytes.copy(Bytes.frozen(z, 16), into: pmkid)
        }
    }
}

/// CCMP-128 protection of whole 802.11 frames.
public enum WPACCMP {
    /// Builds the authenticated data and nonce. Returns the AAD length.
    private static func context(_ h: IEEE80211Header, _ f: UnsafeRawBufferPointer, _ pn: UInt64,
                                _ aad: UnsafeMutableRawBufferPointer, _ nonce: UnsafeMutableRawBufferPointer) -> Int? {
        guard h.type == 0 || h.type == 2 else { return nil }
        var fc = (h.control & ~0x3800) | 0x4000
        var flags: UInt8 = 0
        if h.type == 2 { fc &= ~0x0070 } else { flags = 0x10 }
        if h.control & 0x8000 != 0 && (h.isQoS || h.type == 0) { fc &= ~0x8000 }
        let four = h.type == 2 && h.toDS && h.fromDS
        let q = four ? 30 : 24
        if h.isQoS { flags = f[q] & 0x0f }
        var w = ByteWriter(aad)
        w.u16(fc); w.raw(Bytes.part(f, 4, 18)); w.u16(h.sequence & 0x0f)
        if four { w.raw(Bytes.part(f, 24, 6)) }
        if h.isQoS { w.u16(UInt16(flags)) }
        nonce[0] = flags
        Bytes.copy(Bytes.part(f, 10, 6), into: nonce, at: 1)
        Bytes.putBE(pn, width: 6, into: nonce, at: 7)
        return w.result
    }

    /// Inserts a CCMP header and appends the MIC. Returns the new length.
    public static func seal(key: UnsafeRawBufferPointer, counter pn: UInt64, keyIndex: UInt8 = 0,
                            _ frame: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard let h = IEEE80211Header(frame), pn >> 48 == 0, keyIndex < 4, out.count >= frame.count + 16 else { return nil }
        return CryptoScratch.with(48) { t -> Int? in
            let aad = Bytes.part(t, 0, 32), nonce = Bytes.part(t, 32, 13)
            guard let n = context(h, frame, pn, aad, nonce) else { return nil }
            let o = h.length, body = frame.count - o
            Bytes.copy(Bytes.part(frame, 0, o), into: out)
            out[1] |= 0x40
            Bytes.putLE(pn, width: 2, into: out, at: o)
            out[o + 2] = 0; out[o + 3] = 0x20 | keyIndex << 6
            Bytes.putLE(pn >> 16, width: 4, into: out, at: o + 4)
            guard RadioCrypto.ccmSeal(key: key, nonce: Bytes.frozen(nonce), aad: Bytes.frozen(aad, n),
                                      Bytes.rest(frame, from: o), into: Bytes.part(out, o + 8, body + 8)) else { return nil }
            return frame.count + 16
        }
    }

    /// The packet number and key index in a protected frame's CCMP header.
    public static func header(_ frame: UnsafeRawBufferPointer) -> (counter: UInt64, keyIndex: UInt8)? {
        guard let h = IEEE80211Header(frame), h.isProtected, frame.count >= h.length + 16,
              frame[h.length + 3] & 0x20 != 0 else { return nil }
        let pn = UInt64(Bytes.r16(frame, h.length)) | UInt64(Bytes.r32(frame, h.length + 4)) << 16
        return (pn, frame[h.length + 3] >> 6)
    }

    /// Writes the frame without its CCMP header and MIC, with the protected
    /// bit cleared. The caller checks the counter for replays.
    public static func open(key: UnsafeRawBufferPointer, _ frame: UnsafeRawBufferPointer,
                            into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard let h = IEEE80211Header(frame), let (pn, _) = header(frame), out.count >= frame.count - 16 else { return nil }
        return CryptoScratch.with(48) { t -> Int? in
            let aad = Bytes.part(t, 0, 32), nonce = Bytes.part(t, 32, 13)
            guard let n = context(h, frame, pn, aad, nonce) else { return nil }
            let body = frame.count - h.length - 16
            guard RadioCrypto.ccmOpen(key: key, nonce: Bytes.frozen(nonce), aad: Bytes.frozen(aad, n),
                                      Bytes.rest(frame, from: h.length + 8), into: Bytes.part(out, h.length, body)) else { return nil }
            Bytes.copy(Bytes.part(frame, 0, h.length), into: out)
            out[1] &= ~0x40
            return frame.count - 16
        }
    }
}

/// BIP-CMAC-128 integrity for group-addressed management frames.
public enum WPABIP {
    private static func mic(_ key: UnsafeRawBufferPointer, _ f: UnsafeRawBufferPointer, _ body: Int) -> CryptoBlock? {
        CryptoScratch.with(48) { t -> CryptoBlock? in
            Bytes.w16(Bytes.r16(f, 0) & ~0x3800, t, 0)
            Bytes.copy(Bytes.part(f, 4, 18), into: t, at: 2)
            let v = Bytes.frozen(t)
            guard RadioCrypto.cmac(key: key, Bytes.part(v, 0, 20), Bytes.part(f, 24, body), Bytes.part(v, 20, 8),
                                   into: Bytes.part(t, 32, 16)) else { return nil }
            return CryptoBlock(v, 32)
        }
    }

    /// Appends a management MIC element. Returns the new length.
    public static func protect(key: UnsafeRawBufferPointer, keyIndex: UInt16, counter: UInt64,
                               _ frame: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard let h = IEEE80211Header(frame), h.type == 0, h.length == 24, out.count >= frame.count + 18 else { return nil }
        var w = ByteWriter(out)
        w.raw(frame); w.u8(76); w.u8(16); w.u16(keyIndex); w.put(counter, 6)
        guard let m = mic(key, w.written, frame.count - 24 + 10) else { return nil }
        Bytes.putBE(m.hi, width: 8, into: out, at: frame.count + 10)
        return frame.count + 18
    }

    /// The key index and packet number of a trailing MIC element.
    public static func trailer(_ frame: UnsafeRawBufferPointer) -> (counter: UInt64, keyIndex: UInt16)? {
        let o = frame.count - 18
        guard o >= 24, frame[o] == 76, frame[o + 1] == 16 else { return nil }
        return (Bytes.r64(frame, o + 4) & 0xffff_ffff_ffff, Bytes.r16(frame, o + 2))
    }

    public static func verify(key: UnsafeRawBufferPointer, _ frame: UnsafeRawBufferPointer) -> Bool {
        guard trailer(frame) != nil, let h = IEEE80211Header(frame), h.type == 0, h.length == 24,
              let m = mic(key, frame, frame.count - 32) else { return false }
        return CryptoBlock.same(m.hi, Bytes.be64(frame, frame.count - 8) ?? 0)
    }
}
