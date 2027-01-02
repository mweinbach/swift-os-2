extension BluetoothSecurityPolicy {
    /// Identity key this side hands to peers. Zero keeps it private.
    var distributesIdentity: Bool { !localIdentityKey.isZero }
}

/// LE Security Manager in the initiator role. Outgoing PDUs go to the
/// transmit queue; the owner watches `state` to start encryption and to
/// collect the result.
public struct BluetoothSecurityManager {
    public enum State: UInt8 {
        case idle, response, consent, publicKey, passkey, confirm, random, compare, check, encrypting, keys, done, failed
    }
    public enum Reason {
        public static let passkeyFailed: UInt8 = 0x01, authentication: UInt8 = 0x03, confirmFailed: UInt8 = 0x04
        public static let notSupported: UInt8 = 0x05, keySize: UInt8 = 0x06, commandNotSupported: UInt8 = 0x07
        public static let unspecified: UInt8 = 0x08, invalid: UInt8 = 0x0a, checkFailed: UInt8 = 0x0b
        public static let comparisonFailed: UInt8 = 0x0c, keyRejected: UInt8 = 0x0f
        /// Local only: the peer stopped answering.
        public static let timeout: UInt8 = 0xff
    }

    // Workspace offsets. PDUs stay in wire order; everything else is in
    // specification order.
    enum At {
        static let preq = 0, pres = 8, a1 = 16, a2 = 24, secret = 32, pkA = 64, pkB = 128, dh = 192
        static let na = 224, nb = 240, cb = 256, mac = 272, ltk = 288, r = 304, tmp = 320, out = 336
    }
    public static var workspaceBytes: Int { 416 }

    static let debugKey: [32 of UInt8] = [0x20, 0xb0, 0x03, 0xd2, 0xf2, 0x97, 0xbe, 0x2c, 0x5e, 0x2c, 0x83, 0xa7, 0xe9, 0xf9, 0xa5, 0xb9,
                                          0xef, 0xf4, 0x91, 0x11, 0xac, 0xf4, 0xfd, 0xdb, 0xcc, 0x03, 0x01, 0x48, 0x0e, 0x35, 0x9d, 0xe6]

    let m: UnsafeMutableRawBufferPointer
    var handle: UInt16 = 0
    var policy = BluetoothSecurityPolicy()
    public private(set) var state = State.idle
    public private(set) var method = BluetoothPairingMethod.justWorks
    public private(set) var reason: UInt8 = 0
    /// The key that starts encryption.
    public private(set) var sessionKey = BluetoothKey()
    /// Valid once `state` is `.done`.
    public private(set) var bond = BluetoothBond(address: 0)
    public private(set) var bonded = false
    public private(set) var secure = false
    var passkey: UInt32 = 0
    var round = 0
    var expected: UInt8 = 0, give: UInt8 = 0, nextKey: UInt8 = 0
    var deadline: UInt64 = 0, now: UInt64 = 0
    var mustAuthenticate = false

    public init?(workspace: UnsafeMutableRawBufferPointer) {
        guard workspace.count >= Self.workspaceBytes else { return nil }
        m = workspace
    }

    func w(_ o: Int, _ n: Int = 16) -> UnsafeMutableRawBufferPointer { Bytes.part(m, o, n) }
    func r(_ o: Int, _ n: Int = 16) -> UnsafeRawBufferPointer { Bytes.frozen(w(o, n)) }
    func swapIn(_ b: UnsafeRawBufferPointer, _ o: Int) { BluetoothSMPCrypto.reverse(b, into: w(o, b.count)) }
    func key(_ o: Int) -> BluetoothKey { BluetoothSMPCrypto.reverse(r(o), into: w(At.tmp)); return BluetoothKey(r(At.tmp)) }

    public var active: Bool { state != .idle && state != .done && state != .failed }

    public var prompt: BluetoothPrompt? {
        switch state {
        case .consent: return .consent
        case .compare: return .compare(passkey)
        case .passkey: return .enterPasskey
        case .confirm, .random, .check: return method == .displayPasskey ? .display(passkey) : nil
        default: return nil
        }
    }

    public mutating func reset() {
        Bytes.wipe(m)
        state = .idle; reason = 0; sessionKey = BluetoothKey(); bond = BluetoothBond(address: 0); bonded = false; passkey = 0
    }

    public static func method(initiator i: BluetoothIOCapability, responder p: BluetoothIOCapability, secure: Bool) -> BluetoothPairingMethod {
        if i == .none || p == .none { return .justWorks }
        if i == .keyboardOnly { return .enterPasskey }
        if p == .keyboardOnly { return .displayPasskey }
        switch (i, p) {
        case (.keyboardDisplay, .displayOnly): return .enterPasskey
        case (.displayOnly, .keyboardDisplay): return .displayPasskey
        case (.displayOnly, _), (_, .displayOnly): return .justWorks
        default:
            if secure { return .numericComparison }
            if i == .displayYesNo && p == .displayYesNo { return .justWorks }
            return i == .displayYesNo ? .displayPasskey : p == .displayYesNo ? .enterPasskey : .displayPasskey
        }
    }

    // MARK: Output

    mutating func emit(_ code: UInt8, _ body: UnsafeRawBufferPointer, _ q: inout L2CAPTransmitQueue) {
        deadline = now + 30_000
        let ok = withUnsafeBytes(of: code) { q.push(handle, L2CAP.security, $0, body) }
        if !ok { fail(Reason.unspecified, &q, quiet: true) }
    }

    /// Sends a workspace value in wire order.
    mutating func emitReversed(_ code: UInt8, _ o: Int, _ q: inout L2CAPTransmitQueue) {
        BluetoothSMPCrypto.reverse(r(o), into: w(At.out))
        emit(code, r(At.out), &q)
    }

    mutating func fail(_ why: UInt8, _ q: inout L2CAPTransmitQueue, quiet: Bool = false) {
        if !quiet { withUnsafeBytes(of: (UInt16(5) | UInt16(why) << 8).littleEndian) { _ = q.push(handle, L2CAP.security, $0) } }
        reset()
        state = .failed; reason = why
    }

    // MARK: Start

    /// `requireAuthentication` guards against replacing an authenticated
    /// bond with a weaker one.
    public mutating func start(handle h: UInt16, local: UInt64, peer: UInt64, peerRandom: Bool, policy p: BluetoothSecurityPolicy,
                               requireAuthentication: Bool = false, now t: UInt64, _ q: inout L2CAPTransmitQueue) {
        reset()
        handle = h; policy = p; now = t; round = 0; secure = false
        mustAuthenticate = requireAuthentication || p.requireAuthentication
        bond = BluetoothBond(address: peer, random: peerRandom, lowEnergy: true)
        m[At.a1] = 0; Bytes.putBE(local, width: 6, into: m, at: At.a1 + 1)
        m[At.a2] = peerRandom ? 1 : 0; Bytes.putBE(peer, width: 6, into: m, at: At.a2 + 1)
        var auth: UInt8 = 0x08 | (p.bond ? 1 : 0)
        if p.capability != .none || mustAuthenticate { auth |= 0x04 }
        let legacy: UInt8 = p.allowLegacyLE ? 1 : 0
        var o = ByteWriter(w(At.preq, 7))
        o.u8(1); o.u8(p.capability.rawValue); o.u8(0); o.u8(auth); o.u8(16)
        o.u8(p.bond ? (p.distributesIdentity ? 2 : 0) | legacy : 0)
        o.u8(p.bond ? 0x06 | legacy : 0)
        state = .response
        emit(1, r(At.preq + 1, 6), &q)
    }

    public mutating func expire(now t: UInt64, _ q: inout L2CAPTransmitQueue) {
        now = t
        // The specification forbids any further SMP traffic after a timeout.
        if active && t >= deadline { fail(Reason.timeout, &q, quiet: true) }
    }

    // MARK: User input

    public mutating func answer<R: RandomSource>(accept: Bool, _ rng: inout R, _ q: inout L2CAPTransmitQueue) -> DriverStatus {
        switch state {
        case .consent:
            if accept { proceed(&rng, &q) } else { fail(Reason.unspecified, &q) }
        case .compare:
            if accept { sendCheck(&q) } else { fail(Reason.comparisonFailed, &q) }
        case .passkey where !accept: fail(Reason.passkeyFailed, &q)
        case .confirm, .random, .response, .publicKey, .check:
            guard !accept else { return .invalidArgument }
            fail(method == .displayPasskey ? Reason.passkeyFailed : Reason.unspecified, &q)
        default: return .notReady
        }
        return .success
    }

    public mutating func enter<R: RandomSource>(passkey v: UInt32, _ rng: inout R, _ q: inout L2CAPTransmitQueue) -> DriverStatus {
        guard state == .passkey else { return .notReady }
        guard v < 1_000_000 else { return .invalidArgument }
        usePasskey(v, &rng, &q)
        return .success
    }

    mutating func usePasskey<R: RandomSource>(_ v: UInt32, _ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        passkey = v
        Bytes.wipe(w(At.r))
        Bytes.putBE(UInt64(v), width: 4, into: m, at: At.r + 12)
        round = 0
        sendConfirm(&rng, &q)
    }

    mutating func nonce<R: RandomSource>(_ rng: inout R) -> Bool { rng.fill(w(At.na)) == .success }

    // MARK: Steps

    mutating func proceed<R: RandomSource>(_ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        if secure {
            guard CurveP256.generate(&rng, privateKey: w(At.secret, 32), publicKey: w(At.pkA, 64)) else { fail(Reason.unspecified, &q); return }
            BluetoothSMPCrypto.reverse(r(At.pkA, 32), into: w(At.out, 32))
            BluetoothSMPCrypto.reverse(r(At.pkA + 32, 32), into: w(At.out + 32, 32))
            state = .publicKey
            emit(0x0c, r(At.out, 64), &q)
        } else { authenticate(&rng, &q) }
    }

    mutating func authenticate<R: RandomSource>(_ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        switch method {
        case .enterPasskey: state = .passkey; deadline = now + 30_000
        case .displayPasskey:
            guard rng.fill(w(At.tmp, 4)) == .success else { fail(Reason.unspecified, &q); return }
            usePasskey(Bytes.r32(r(At.tmp, 4), 0) % 1_000_000, &rng, &q)
        default:
            if secure { state = .confirm } else { sendConfirm(&rng, &q) }
        }
    }

    var passkeyMethod: Bool { method == .displayPasskey || method == .enterPasskey }
    var z: UInt8 { passkeyMethod ? 0x80 | UInt8((passkey >> UInt32(round)) & 1) : 0 }

    func legacyConfirm(_ nonce: Int) -> Bool {
        withUnsafeTemporaryAllocation(byteCount: 14, alignment: 1) { b -> Bool in
            BluetoothSMPCrypto.reverse(r(At.preq, 7), into: Bytes.part(b, 0, 7))
            BluetoothSMPCrypto.reverse(r(At.pres, 7), into: Bytes.part(b, 7, 7))
            let f = Bytes.frozen(b)
            return BluetoothSMPCrypto.c1(k: r(At.r), r: r(nonce), preq: Bytes.part(f, 0, 7), pres: Bytes.part(f, 7, 7),
                                         iat: m[At.a1], ia: r(At.a1 + 1, 6), rat: m[At.a2], ra: r(At.a2 + 1, 6), into: w(At.tmp))
        }
    }

    mutating func sendConfirm<R: RandomSource>(_ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        guard nonce(&rng) else { fail(Reason.unspecified, &q); return }
        let ok = secure ? BluetoothSMPCrypto.f4(u: r(At.pkA, 32), v: r(At.pkB, 32), x: r(At.na), z: z, into: w(At.tmp)) : legacyConfirm(At.na)
        guard ok else { fail(Reason.unspecified, &q); return }
        state = .confirm
        emitReversed(3, At.tmp, &q)
    }

    func checkValue(mine: Bool, _ out: Int) -> Bool {
        // IOcap is AuthReq, OOB flag, IO capability.
        let p = mine ? At.preq : At.pres
        let cap = (UInt32(m[p + 3]) | UInt32(m[p + 2]) << 8 | UInt32(m[p + 1]) << 16).littleEndian
        return withUnsafeBytes(of: cap) { c in
            BluetoothSMPCrypto.f6(w: r(At.mac), n1: r(mine ? At.na : At.nb), n2: r(mine ? At.nb : At.na), r: r(At.r),
                                  ioCap: Bytes.part(c, 0, 3), a1: r(mine ? At.a1 : At.a2, 7), a2: r(mine ? At.a2 : At.a1, 7), into: w(out))
        }
    }

    mutating func sendCheck(_ q: inout L2CAPTransmitQueue) {
        guard BluetoothSMPCrypto.f5(w: r(At.dh, 32), n1: r(At.na), n2: r(At.nb), a1: r(At.a1, 7), a2: r(At.a2, 7), macKey: w(At.mac), ltk: w(At.ltk)),
              checkValue(mine: true, At.cb) else { fail(Reason.unspecified, &q); return }
        Bytes.wipe(w(At.dh, 32))
        state = .check
        emitReversed(0x0d, At.cb, &q)
    }

    mutating func startEncryption() {
        Bytes.wipe(w(At.ltk, 16 - Int(bond.keyBytes)))
        sessionKey = key(At.ltk)
        if secure { bond.key = sessionKey }
        state = .encrypting
        deadline = now + 30_000
    }

    // MARK: Input

    static func length(_ code: UInt8) -> Int {
        switch code {
        case 1, 2: return 7
        case 3, 4, 6, 8, 0x0a, 0x0d: return 17
        case 5, 0x0b, 0x0e: return 2
        case 7: return 11
        case 9: return 8
        case 0x0c: return 65
        default: return 0
        }
    }

    /// Handles one SMP PDU while pairing is active.
    public mutating func receive<R: RandomSource>(_ p: UnsafeRawBufferPointer, now t: UInt64, _ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        now = t
        guard active, p.count > 0 else { return }
        let code = p[0], n = Self.length(code), d = Bytes.rest(p, from: 1)
        guard n > 0 else { fail(Reason.commandNotSupported, &q); return }
        guard p.count == n else { fail(Reason.invalid, &q); return }
        switch (code, state) {
        case (5, _): fail(d[0] == 0 ? Reason.unspecified : d[0], &q, quiet: true)
        case (0x0b, _), (0x0e, _): break
        case (2, .response): negotiate(p, &rng, &q)
        case (0x0c, .publicKey):
            swapIn(Bytes.part(d, 0, 32), At.pkB); swapIn(Bytes.part(d, 32, 32), At.pkB + 32)
            let peerX = r(At.pkB, 32)
            let debug = withUnsafeBytes(of: Self.debugKey) { Bytes.equal($0, peerX) }
            guard !debug, !Bytes.equal(peerX, r(At.pkA, 32)), CurveP256.isValid(publicKey: r(At.pkB, 64)),
                  CurveP256.sharedSecret(privateKey: r(At.secret, 32), peer: r(At.pkB, 64), into: w(At.dh, 32)) else {
                fail(Reason.checkFailed, &q); return
            }
            Bytes.wipe(w(At.secret, 32))
            authenticate(&rng, &q)
        case (3, .confirm):
            swapIn(d, At.cb)
            if secure && !passkeyMethod && !nonce(&rng) { fail(Reason.unspecified, &q); return }
            state = .random
            emitReversed(4, At.na, &q)
        case (4, .random):
            swapIn(d, At.nb)
            let ok = secure ? BluetoothSMPCrypto.f4(u: r(At.pkB, 32), v: r(At.pkA, 32), x: r(At.nb), z: z, into: w(At.tmp)) : legacyConfirm(At.nb)
            guard ok else { fail(Reason.unspecified, &q); return }
            guard Bytes.constantTimeEqual(r(At.tmp), r(At.cb)) else { fail(Reason.confirmFailed, &q); return }
            if !secure {
                guard BluetoothSMPCrypto.s1(k: r(At.r), r1: r(At.nb), r2: r(At.na), into: w(At.ltk)) else { fail(Reason.unspecified, &q); return }
                startEncryption()
            } else if passkeyMethod && round < 19 {
                round += 1
                sendConfirm(&rng, &q)
            } else if method == .numericComparison {
                guard let v = BluetoothSMPCrypto.g2(u: r(At.pkA, 32), v: r(At.pkB, 32), x: r(At.na), y: r(At.nb)) else { fail(Reason.unspecified, &q); return }
                passkey = v % 1_000_000
                state = .compare; deadline = now + 30_000
            } else { sendCheck(&q) }
        case (0x0d, .check):
            swapIn(d, At.cb)
            guard checkValue(mine: false, At.tmp), Bytes.constantTimeEqual(r(At.tmp), r(At.cb)) else { fail(Reason.checkFailed, &q); return }
            startEncryption()
        case (6...0x0a, .keys) where code == nextKey: receiveKey(code, d, &rng, &q)
        default: fail(Reason.unspecified, &q)
        }
    }

    mutating func negotiate<R: RandomSource>(_ p: UnsafeRawBufferPointer, _ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        Bytes.copy(p, into: m, at: At.pres)
        guard let theirs = BluetoothIOCapability(rawValue: p[1]), p[2] <= 1, p[4] >= 7, p[4] <= 16 else { fail(Reason.invalid, &q); return }
        guard p[4] >= policy.minimumKeyBytes else { fail(Reason.keySize, &q); return }
        secure = p[3] & 0x08 != 0
        guard secure || policy.allowLegacyLE else { fail(Reason.authentication, &q); return }
        let mine = m[At.preq + 3]
        method = (mine | p[3]) & 0x04 != 0 ? Self.method(initiator: policy.capability, responder: theirs, secure: secure) : .justWorks
        if method == .justWorks && mustAuthenticate { fail(Reason.authentication, &q); return }
        bonded = mine & 3 == 1 && p[3] & 3 == 1
        // Secure Connections derives the long term key itself.
        let usable: UInt8 = !bonded ? 0 : secure ? 0x06 : 0x07
        give = p[5] & m[At.preq + 5] & usable
        expected = p[6] & m[At.preq + 6] & usable
        if !secure && expected & 1 == 0 { bonded = false }
        bond.keyBytes = p[4]
        bond.authenticated = method != .justWorks
        bond.secureConnections = secure
        if method == .justWorks && policy.confirmJustWorks && policy.capability != .none {
            state = .consent; deadline = now + 30_000
        } else { proceed(&rng, &q) }
    }

    // MARK: Key distribution

    /// Called once the link is encrypted with `sessionKey`.
    public mutating func encrypted<R: RandomSource>(now t: UInt64, _ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        guard state == .encrypting else { return }
        now = t; deadline = t + 30_000
        state = .keys
        advance(&rng, &q)
    }

    mutating func receiveKey<R: RandomSource>(_ code: UInt8, _ d: UnsafeRawBufferPointer, _ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        switch code {
        case 6:
            Bytes.copy(d, into: m, at: At.tmp)
            Bytes.wipe(w(At.tmp + Int(bond.keyBytes), 16 - Int(bond.keyBytes)))
            bond.key = BluetoothKey(r(At.tmp))
            nextKey = 7; return
        case 7:
            bond.diversifier = Bytes.r16(d, 0); bond.randomizer = Bytes.r64(d, 2); expected &= ~1
        case 8:
            bond.identityKey = BluetoothKey(d)
            nextKey = 9; return
        case 9:
            let a = BluetoothAddress.read(d, 1)
            guard d[0] <= 1 else { fail(Reason.invalid, &q); return }
            // Only public and static random addresses identify a device.
            if a != 0 && (d[0] == 0 || a >> 46 == 3) { bond.address = a; bond.random = d[0] == 1 }
            else { bond.identityKey = BluetoothKey() }
            expected &= ~2
        default:
            bond.signingKey = BluetoothKey(d); expected &= ~4
        }
        advance(&rng, &q)
    }

    mutating func advance<R: RandomSource>(_ rng: inout R, _ q: inout L2CAPTransmitQueue) {
        if expected & 1 != 0 { nextKey = 6; return }
        if expected & 2 != 0 { nextKey = 8; return }
        if expected & 4 != 0 { nextKey = 0x0a; return }
        if give & 1 != 0 {
            // This side never acts as peripheral, so the key is not kept.
            guard rng.fill(w(At.out, 26)) == .success else { fail(Reason.unspecified, &q); return }
            Bytes.wipe(w(At.out + Int(bond.keyBytes), 16 - Int(bond.keyBytes)))
            emit(6, r(At.out), &q)
            guard active else { return }
            emit(7, r(At.out + 16, 10), &q)
            guard active else { return }
        }
        if give & 2 != 0 {
            policy.localIdentityKey.store(w(At.out))
            emit(8, r(At.out), &q)
            guard active else { return }
            m[At.out] = 0
            BluetoothSMPCrypto.reverse(r(At.a1 + 1, 6), into: w(At.out + 1, 6))
            emit(9, r(At.out, 7), &q)
            guard active else { return }
        }
        Bytes.wipe(m)
        state = .done
    }
}
