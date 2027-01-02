// Simultaneous Authentication of Equals (WPA3-Personal) over group 19.

public enum WPASAEStep: Equatable {
    /// The frame was unusable and changed nothing.
    case ignored
    /// Send the reply of this many bytes.
    case reply(Int)
    case accepted
    /// The peer refused, with its status code.
    case failed(UInt16)
}

/// One side of an SAE exchange. Messages are authentication frame bodies:
/// algorithm, transaction, status, then the payload.
public struct WPASAE {
    public enum State: UInt8 { case idle, committed, confirmed, accepted, failed }
    public private(set) var state = State.idle
    public private(set) var hashToElement = false
    public private(set) var tokenRequests = 0

    var pwe = CurveMath.infinity
    var secret = CurveLimbs()
    var own = WPABytes<96>()
    var peer = WPABytes<96>()
    var keys = WPABytes<64>()
    var id = WPABytes<16>()
    var token = WPABytes<254>(Bytes.empty)
    var identifier = WPABytes<64>(Bytes.empty)
    var sent: UInt16 = 0
    var resyncs = 0

    public init() {}

    @inline(never)
    public mutating func wipe() {
        pwe = CurveMath.infinity; secret = CurveLimbs()
        own.wipe(); peer.wipe(); keys.wipe()
        token.count = 0; identifier.count = 0
        state = .idle; hashToElement = false; tokenRequests = 0; sent = 0; resyncs = 0
    }

    static func addresses(_ a: UInt64, _ b: UInt64, _ out: UnsafeMutableRawBufferPointer) -> UnsafeRawBufferPointer {
        Bytes.putBE(max(a, b), width: 6, into: out, at: 0)
        Bytes.putBE(min(a, b), width: 6, into: out, at: 6)
        return Bytes.frozen(out, 12)
    }

    /// Hunting and pecking. Every candidate costs the same work and at
    /// least 40 are tried, so timing hides which one succeeded.
    static func hunt(_ password: UnsafeRawBufferPointer, _ a: UInt64, _ b: UInt64) -> CurvePoint? {
        CryptoScratch.with(112) { t -> CurvePoint? in
            let salt = addresses(a, b, t)
            CurveMath.p.store(t, 16)
            let prime = Bytes.part(Bytes.frozen(t), 16, 32)
            let seed = Bytes.part(t, 48, 32), value = Bytes.part(t, 80, 32)
            var base = CryptoHMAC(.sha256, key: salt)
            base.update(password)
            defer { base.wipe() }
            var found: UInt64 = 0, odd: UInt64 = 0
            var x = CurveLimbs(), y = CurveLimbs()
            var counter = 1
            while counter <= 200 && (counter <= 40 || found == 0) {
                var h = base
                h.inner.update(byte: UInt8(counter))
                h.finish(seed)
                _ = RadioCrypto.kdfSHA256(key: Bytes.frozen(seed), label: Bytes.view("SAE Hunting and Pecking"),
                                          context: prime, into: value)
                let v = CurveLimbs(Bytes.frozen(value))
                let mx = CurveMath.enter(CurveLimbs.reduce(v, 0, CurveMath.p))
                let (my, ok) = CurveMath.sqrt(CurveMath.curve(mx))
                let take = ok & v.below(CurveMath.p) & ~found
                x = CurveLimbs.pick(take, mx, x); y = CurveLimbs.pick(take, my, y)
                odd = (UInt64(seed[31]) & take) | (odd & ~take)
                found |= take
                counter += 1
            }
            guard found != 0 else { return nil }
            return CurvePoint(x: x, y: CurveMath.signed(y, odd: odd), z: CurveMath.one)
        }
    }

    /// The hash-to-element password element for a pair of stations.
    public static func hashToElement(password: UnsafeRawBufferPointer, ssid: UnsafeRawBufferPointer,
                                     identifier: UnsafeRawBufferPointer = Bytes.empty, _ a: UInt64, _ b: UInt64,
                                     into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count == 64, password.count > 0 else { return false }
        return CryptoScratch.with(256) { t in
            let seed = Bytes.part(t, 0, 32), u = Bytes.part(t, 32, 48)
            let p1 = Bytes.part(t, 80, 64), p2 = Bytes.part(t, 144, 64), zero = Bytes.frozen(t, 256)
            guard RadioCrypto.hmac(.sha256, key: ssid, password, identifier, into: seed),
                  RadioCrypto.hkdfExpandSHA256(key: Bytes.frozen(seed), info: Bytes.view("SAE Hash to Element u1 P1"), into: u),
                  CurveP256.mapToCurve(Bytes.frozen(u), into: p1),
                  RadioCrypto.hkdfExpandSHA256(key: Bytes.frozen(seed), info: Bytes.view("SAE Hash to Element u2 P2"), into: u),
                  CurveP256.mapToCurve(Bytes.frozen(u), into: p2),
                  CurveP256.add(Bytes.frozen(p1), Bytes.frozen(p2), into: p1) else { return false }
            let pair = addresses(a, b, Bytes.part(t, 208, 12))
            guard RadioCrypto.hmac(.sha256, key: Bytes.part(zero, 224, 32), pair, into: seed),
                  CurveP256.reduceScalar(Bytes.frozen(seed), into: seed) else { return false }
            return CurveP256.multiply(Bytes.frozen(seed), Bytes.frozen(p1), into: out)
        }
    }

    /// Derives the password element and draws this side's commitment.
    public mutating func prepare<R: RandomSource>(password: UnsafeRawBufferPointer, ssid: UnsafeRawBufferPointer,
                                                  own me: UInt64, peer other: UInt64, hashToElement h2e: Bool,
                                                  identifier pw: UnsafeRawBufferPointer = Bytes.empty,
                                                  random: inout R) -> Bool {
        wipe()
        guard password.count > 0, password.count <= 128, ssid.count <= 32, me != other,
              pw.count == 0 || (h2e && identifier.set(pw)) else { return false }
        hashToElement = h2e
        let element: CurvePoint?
        if h2e {
            element = CryptoScratch.with(64) { t in
                Self.hashToElement(password: password, ssid: ssid, identifier: pw, me, other, into: t)
                    ? CurveMath.decode(Bytes.frozen(t)) : nil
            }
        } else { element = Self.hunt(password, me, other) }
        guard let element else { wipe(); return false }
        pwe = element
        var tries = 0
        while tries < 16 {
            tries += 1
            guard let r = CurveMath.draw(&random, least: 2), var m = CurveMath.draw(&random, least: 2) else { break }
            let s = r.addMod(m, CurveMath.n)
            if s.below(CurveLimbs(2)) != 0 { continue }
            secret = r
            let e = CurveMath.invert(CurveMath.multiply(m, element))
            CryptoScratch.wipe(&m)
            guard own.edit({ s.store($0); return CurveMath.encode(e, Bytes.part($0, 32, 64)) }) else { break }
            state = .committed
            return true
        }
        wipe()
        return false
    }

    private mutating func header(_ w: inout ByteWriter, _ transaction: UInt16, _ status: UInt16) {
        w.u16(3); w.u16(transaction); w.u16(status)
    }

    private static func ext(_ w: inout ByteWriter, _ id: UInt8, _ body: UnsafeRawBufferPointer) {
        w.u8(255); w.u8(UInt8(truncatingIfNeeded: body.count + 1)); w.u8(id); w.raw(body)
    }

    public func writeCommit(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard state == .committed || state == .confirmed else { return nil }
        var w = ByteWriter(out)
        w.u16(3); w.u16(1); w.u16(hashToElement ? 126 : 0)
        w.u16(19)
        if !hashToElement { token.with { w.raw($0) } }
        own.with { w.raw($0) }
        if identifier.count > 0 { identifier.with { Self.ext(&w, 33, $0) } }
        if hashToElement && token.count > 0 { token.with { Self.ext(&w, 93, $0) } }
        return w.result
    }

    private mutating func proof(_ counter: UnsafeRawBufferPointer, mine: Bool, _ out: UnsafeMutableRawBufferPointer) {
        keys.with { k in own.with { o in peer.with { p in
            _ = RadioCrypto.hmac(.sha256, key: Bytes.part(k, 0, 32), counter, mine ? o : p, mine ? p : o, into: out)
        } } }
    }

    public mutating func writeConfirm(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard state == .confirmed || state == .accepted, out.count >= 40 else { return nil }
        var w = ByteWriter(out)
        header(&w, 2, 0)
        if sent < 0xffff { sent += 1 }
        w.u16(sent)
        proof(Bytes.part(w.written, 6, 2), mine: true, Bytes.part(out, 8, 32))
        return 40
    }

    /// The message to repeat when the peer stays silent.
    public mutating func retransmit(into out: UnsafeMutableRawBufferPointer) -> Int? {
        state == .committed ? writeCommit(into: out) : state == .confirmed ? writeConfirm(into: out) : nil
    }

    private mutating func fail(_ status: UInt16) -> WPASAEStep {
        wipe(); state = .failed
        return .failed(status)
    }

    private mutating func reply(_ n: Int?) -> WPASAEStep {
        guard let n else { return fail(1) }
        return .reply(n)
    }

    public mutating func receive(_ body: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> WPASAEStep {
        guard state == .committed || state == .confirmed, body.count >= 6, Bytes.r16(body, 0) == 3 else { return .ignored }
        let transaction = Bytes.r16(body, 2), status = Bytes.r16(body, 4), d = Bytes.rest(body, from: 6)
        guard transaction == 1 || transaction == 2 else { return .ignored }
        if transaction == 1 && status == 76 { return takeToken(d, out) }
        if transaction == 2 {
            guard state == .confirmed else { return .ignored }
            guard status == 0 else { return fail(status) }
            guard d.count >= 34 else { return .ignored }
            let good = CryptoScratch.with(32) { t in
                proof(Bytes.part(d, 0, 2), mine: false, t)
                return Bytes.constantTimeEqual(Bytes.frozen(t), Bytes.part(d, 2, 32))
            }
            // A bad proof is dropped; the exchange then times out.
            guard good else { return .ignored }
            state = .accepted
            return .accepted
        }
        guard status == 0 || status == 126 else { return fail(status) }
        guard (status == 126) == hashToElement else { return fail(1) }
        guard d.count >= 2 else { return .ignored }
        guard Bytes.r16(d, 0) == 19 else { return fail(77) }
        guard d.count >= 98 else { return .ignored }
        let commit = Bytes.part(d, 2, 96)
        if state == .confirmed {
            // The peer missed our confirmation.
            guard peer.matches(commit), resyncs < 5 else { return .ignored }
            resyncs += 1
            return reply(writeConfirm(into: out))
        }
        if own.matches(commit) { return .ignored }
        let scalar = Bytes.part(commit, 0, 32)
        guard CurveP256.isCommitScalar(scalar), let e = CurveMath.decode(Bytes.rest(commit, from: 32)) else { return .ignored }

        var rejected = Bytes.empty, seenID = Bytes.empty, bad = false
        if hashToElement {
            IEEE80211.elements(Bytes.rest(d, from: 98)) { id, x in
                guard id == 255, x.count >= 1 else { return }
                let v = Bytes.rest(x, from: 1)
                if x[0] == 33 { seenID = v }
                if x[0] == 92 {
                    if v.count % 2 != 0 { bad = true }
                    var i = 0
                    while i + 1 < v.count { if Bytes.r16(v, i) == 19 { bad = true }; i += 2 }
                    rejected = v
                }
            }
        }
        guard !bad, identifier.matches(seenID) else { return .ignored }

        let shared = CurveMath.multiply(secret, CurveMath.sum(CurveMath.multiply(CurveLimbs(scalar), pwe), e))
        guard let (k, _) = CurveMath.affine(shared) else { return .ignored }
        let sum = own.with { CurveLimbs(Bytes.part($0, 0, 32)) }.addMod(CurveLimbs(scalar), CurveMath.n)
        let ok = CryptoScratch.with(128) { t in
            k.store(t); sum.store(t, 32)
            let v = Bytes.frozen(t), seed = Bytes.part(t, 64, 32)
            let salt = rejected.count > 0 ? rejected : Bytes.part(v, 96, 32)
            guard RadioCrypto.hmac(.sha256, key: salt, Bytes.part(v, 0, 32), into: seed) else { return false }
            id.set(Bytes.part(v, 32, 16))
            return keys.edit {
                RadioCrypto.kdfSHA256(key: Bytes.frozen(seed), label: Bytes.view("SAE KCK and PMK"),
                                      context: Bytes.part(v, 32, 32), into: $0)
            }
        }
        guard ok else { return fail(1) }
        peer.set(commit)
        secret = CurveLimbs(); pwe = CurveMath.infinity; token.count = 0
        state = .confirmed
        return reply(writeConfirm(into: out))
    }

    private mutating func takeToken(_ d: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> WPASAEStep {
        guard state == .committed, d.count > 2, Bytes.r16(d, 0) == 19 else { return .ignored }
        var t = Bytes.rest(d, from: 2)
        if hashToElement {
            guard t.count >= 3, t[0] == 255, t[2] == 93, Int(t[1]) <= t.count - 2 else { return .ignored }
            t = Bytes.part(t, 3, Int(t[1]) - 1)
        }
        guard t.count > 0, t.count <= 254 else { return .ignored }
        guard tokenRequests < 3 else { return fail(76) }
        tokenRequests += 1
        token.set(t)
        return reply(writeCommit(into: out))
    }

    /// Copies out the 32-byte PMK and 16-byte PMKID once accepted.
    public func export(pmk: UnsafeMutableRawBufferPointer, pmkid: UnsafeMutableRawBufferPointer) -> Bool {
        guard state == .accepted, pmk.count == 32, pmkid.count == 16 else { return false }
        _ = keys.with { Bytes.copy(Bytes.part($0, 32, 32), into: pmk) }
        return id.copy(into: pmkid)
    }
}
