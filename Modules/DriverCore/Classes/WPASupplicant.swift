// The supplicant side of the 4-way and group key handshakes.

/// Where a supplicant's output goes. Message 4 is sent before the key it
/// confirms is installed.
public protocol WPASupplicantHost {
    mutating func sendEAPOL(_ frame: UnsafeRawBufferPointer) -> DriverStatus
    mutating func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: UnsafeRawBufferPointer,
                             receiveCounter: UInt64) -> DriverStatus
}

public enum WPAStep: Equatable {
    case ignored
    case progress
    /// The first handshake finished and traffic may flow.
    case completed
    /// Disconnect with this reason code.
    case failed(UInt16)
}

public enum WPAProblem: UInt8 {
    case none, malformed, wrongVersion, replay, outOfOrder, badMIC, unprotected, badKeyData
    case downgrade, nonceMismatch, badKeyLength, missingKey, installFailed, noRandom, sendFailed
}

struct WPAKeyData {
    var rsn = Bytes.empty, rsnx = Bytes.empty, gtk = Bytes.empty, igtk = Bytes.empty
    var hasRSNX = false, hasGTK = false, hasIGTK = false

    init?(_ b: UnsafeRawBufferPointer) {
        var o = 0
        while o < b.count {
            if b[o] == 0xdd && (o == b.count - 1 || b[o + 1] == 0) { break } // padding
            guard b.count - o >= 2, Int(b[o + 1]) <= b.count - o - 2 else { return nil }
            let d = Bytes.part(b, o + 2, Int(b[o + 1]))
            switch b[o] {
            // A second RSN element may follow; only the first is compared.
            case 48: if rsn.count == 0 { rsn = d }
            case 244: rsnx = d; hasRSNX = true
            case 0xdd where d.count >= 4 && Bytes.r32be(d, 0) >> 8 == 0x000fac:
                let v = Bytes.rest(d, from: 4)
                if d[3] == 1 { gtk = v; hasGTK = true }
                if d[3] == 9 { igtk = v; hasIGTK = true }
            default: break
            }
            o += 2 + d.count
        }
    }
}

public struct WPASupplicant {
    public enum State: UInt8 { case idle, waiting, answered, established, failed }
    public private(set) var state = State.idle
    public private(set) var problem = WPAProblem.none
    public private(set) var dropped = 0
    public private(set) var groupRekeys = 0
    public private(set) var selection = WPASelection(akm: .psk, managementProtection: false)

    var authenticator: UInt64 = 0, supplicant: UInt64 = 0
    var pmk = WPABytes<32>()
    var snonce = WPABytes<32>()
    var anonce = WPABytes<32>()
    var installedNonce = WPABytes<32>()
    var tentative = WPABytes<48>()
    var ptk = WPABytes<48>()
    var gtk = WPABytes<16>()
    var igtk = WPABytes<16>()
    var apRSN = WPABytes<255>(Bytes.empty)
    var apRSNX = WPABytes<255>(Bytes.empty)
    var hasTentative = false, hasPTK = false, hasGTK = false, hasIGTK = false, renew = true
    var replay: UInt64?
    public private(set) var igtkIndex: UInt16 = 0
    var igtkCounter: UInt64 = 0

    public init() {}

    @inline(never)
    public mutating func wipe() {
        pmk.wipe(); tentative.wipe(); ptk.wipe(); gtk.wipe(); igtk.wipe()
        state = .idle; problem = .none; dropped = 0; groupRekeys = 0
        hasTentative = false; hasPTK = false; hasGTK = false; hasIGTK = false; renew = true
        replay = nil; igtkIndex = 0; igtkCounter = 0
    }

    /// `rsn` and `rsnx` are the element bodies the access point advertised.
    public mutating func start(_ s: WPASelection, pmk key: UnsafeRawBufferPointer, authenticator a: UInt64,
                               supplicant me: UInt64, rsn: UnsafeRawBufferPointer,
                               rsnx: UnsafeRawBufferPointer = Bytes.empty) -> Bool {
        wipe()
        guard key.count == 32, rsn.count > 0, apRSN.set(rsn), apRSNX.set(rsnx) else { return false }
        selection = s; pmk.set(key); authenticator = a; supplicant = me
        state = .waiting
        return true
    }

    private mutating func drop(_ p: WPAProblem) -> WPAStep { problem = p; dropped &+= 1; return .ignored }
    private mutating func fail(_ p: WPAProblem, _ reason: UInt16 = 1) -> WPAStep {
        wipe(); state = .failed; problem = p
        return .failed(reason)
    }

    @inline(never)
    private mutating func verify(fresh: Bool, _ f: UnsafeRawBufferPointer) -> Bool {
        let key = fresh ? tentative : ptk
        let akm = selection.akm
        return CryptoScratch.with(16) { t in
            key.with { WPAKeys.mic(akm, kck: Bytes.part($0, 0, 16), frame: f, into: t) }
                && Bytes.constantTimeEqual(Bytes.frozen(t), Bytes.part(f, 81, 16))
        }
    }

    private mutating func answer<H: WPASupplicantHost>(_ info: UInt16, _ counter: UInt64, fresh: Bool, second: Bool,
                                              _ host: inout H) -> DriverStatus {
        let key = fresh ? tentative : ptk
        let akm = selection.akm, sel = selection, nonce = snonce
        return CryptoScratch.with(160) { t in
            var n = 0
            if second { n = sel.write(into: Bytes.part(t, 99, 61)) ?? 0 }
            var w = ByteWriter(t, bigEndian: true)
            w.u8(1); w.u8(3); w.u16(UInt16(95 + n)); w.u8(2)
            w.u16(akm.descriptorVersion | info); w.u16(0); w.u64(counter)
            if second { nonce.with { w.raw($0) } }
            Bytes.putBE(UInt64(n), width: 2, into: t, at: 97)
            let f = Bytes.frozen(t, 99 + n)
            guard key.with({ WPAKeys.mic(akm, kck: Bytes.part($0, 0, 16), frame: f, into: Bytes.part(t, 81, 16)) })
            else { return .fault }
            return host.sendEAPOL(f)
        }
    }

    /// Handles one EAPOL frame. `encrypted` tells whether it arrived
    /// protected by the installed pairwise key.
    public mutating func receive<H: WPASupplicantHost, R: RandomSource>(
        _ frame: UnsafeRawBufferPointer, encrypted: Bool, host: inout H, random: inout R) -> WPAStep {
        guard state != .idle && state != .failed else { return .ignored }
        guard frame.count >= 99, frame[1] == 3, frame[4] == 2 else { return drop(.malformed) }
        let length = 4 + Int(Bytes.r16be(frame, 2)), dataLength = Int(Bytes.r16be(frame, 97))
        guard length >= 99, length <= frame.count, dataLength <= length - 99, dataLength <= 1024 else { return drop(.malformed) }
        let f = Bytes.part(frame, 0, length)
        let info = Bytes.r16be(f, 5), counter = Bytes.be64(f, 9) ?? 0
        let nonce = Bytes.part(f, 17, 32), data = Bytes.part(f, 99, dataLength)
        guard info & 7 == selection.akm.descriptorVersion else { return drop(.wrongVersion) }
        // Only acknowledgements from the authenticator.
        guard info & 0x80 != 0, info & 0x2c30 == 0 else { return drop(.malformed) }
        if let r = replay, counter <= r { return drop(.replay) }
        let pairwise = info & 0x08 != 0

        if info & 0x100 == 0 {
            guard pairwise, info & 0x1040 == 0 else { return drop(.malformed) }
            if hasPTK && selection.managementProtection && !encrypted { return drop(.unprotected) }
            if renew {
                guard snonce.edit({ random.fill($0) }) == .success else { return fail(.noRandom) }
                renew = false
            }
            let akm = selection.akm, a = authenticator, me = supplicant, mine = snonce
            guard pmk.with({ k in mine.with { s in tentative.edit {
                WPAKeys.ptk(akm, pmk: k, authenticator: a, supplicant: me, anonce: nonce, snonce: s, into: $0)
            } } }) else { return fail(.malformed) }
            anonce.set(nonce)
            hasTentative = true
            if !hasPTK { state = .answered }
            // A lost reply is repaired when the authenticator repeats itself.
            if answer(hasPTK ? 0x308 : 0x108, counter, fresh: true, second: true, &host) != .success { problem = .sendFailed }
            return .progress
        }

        var fresh = false
        if pairwise && hasTentative && verify(fresh: true, f) { fresh = true }
        else if !(hasPTK && verify(fresh: false, f)) { return drop(hasTentative || hasPTK ? .badMIC : .outOfOrder) }
        replay = counter
        let key = fresh ? tentative : ptk

        guard info & 0x1200 == 0x1200, !pairwise || info & 0x40 != 0, dataLength >= 24, dataLength % 8 == 0
        else { return fail(.badKeyData) }
        return CryptoScratch.large(dataLength - 8) { plain -> WPAStep in
            guard key.with({ RadioCrypto.aesUnwrap(key: Bytes.part($0, 16, 16), data, into: plain) }), let k = WPAKeyData(Bytes.frozen(plain))
            else { return fail(.badKeyData) }
            let rsc = Bytes.r64(f, 65) & 0xffff_ffff_ffff
            if pairwise {
                guard apRSN.matches(k.rsn) else { return fail(.downgrade, 17) }
                // Outside SAE nothing here depends on the extension element,
                // and some access points leave it out of message 3.
                if selection.akm == .sae || (k.hasRSNX && apRSNX.count > 0) {
                    guard k.hasRSNX == (apRSNX.count > 0), apRSNX.matches(k.rsnx) else { return fail(.downgrade, 17) }
                }
                guard (fresh ? anonce : installedNonce).matches(nonce) else { return fail(.nonceMismatch) }
                guard Bytes.r16be(f, 7) == 16 else { return fail(.badKeyLength) }
            }
            if let p = check(k) { return fail(p) }

            if pairwise {
                let first = !hasPTK
                if answer(0x308, counter, fresh: fresh, second: false, &host) != .success {
                    // Once the key is in, a repeated answer would be
                    // unreadable to an authenticator that missed this one.
                    if first { return fail(.sendFailed) }
                    problem = .sendFailed
                }
                if fresh {
                    // A tentative key is promoted once, so a repeated
                    // message 3 cannot reset packet numbers.
                    ptk = tentative; installedNonce = anonce
                    tentative.wipe(); hasTentative = false; hasPTK = true; renew = true
                    guard ptk.with({ host.installKey(index: 0, cipher: .ccmp128, pairwise: true,
                                                     key: Bytes.part($0, 32, 16), receiveCounter: 0) }) == .success
                    else { return fail(.installFailed) }
                }
                guard installGroup(k, rsc, &host) else { return fail(.installFailed) }
                state = .established
                problem = .none
                return first ? .completed : .progress
            }
            let changed = !gtk.matches(Bytes.rest(k.gtk, from: 2))
            guard installGroup(k, rsc, &host) else { return fail(.installFailed) }
            if changed { groupRekeys += 1 }
            if answer(0x300, counter, fresh: fresh, second: false, &host) != .success { problem = .sendFailed }
            return .progress
        }
    }

    private mutating func check(_ k: WPAKeyData) -> WPAProblem? {
        guard k.hasGTK else { return .missingKey }
        guard k.gtk.count == 18 else { return .badKeyLength }
        if selection.managementProtection && k.hasIGTK {
            guard k.igtk.count == 24 else { return .badKeyLength }
            let i = Bytes.r16(k.igtk, 0)
            guard i == 4 || i == 5 else { return .badKeyData }
        }
        return nil
    }

    /// Installs group keys that differ from those in use.
    private mutating func installGroup<H: WPASupplicantHost>(_ k: WPAKeyData, _ rsc: UInt64, _ host: inout H) -> Bool {
        let g = Bytes.rest(k.gtk, from: 2)
        if !(hasGTK && gtk.matches(g)) {
            guard host.installKey(index: k.gtk[0] & 3, cipher: .ccmp128, pairwise: false, key: g, receiveCounter: rsc) == .success
            else { return false }
            gtk.set(g); hasGTK = true
        }
        if selection.managementProtection && k.hasIGTK {
            let i = Bytes.rest(k.igtk, from: 8)
            if !(hasIGTK && igtk.matches(i)) {
                let index = Bytes.r16(k.igtk, 0), ipn = Bytes.r64(k.igtk, 2) & 0xffff_ffff_ffff
                let s = host.installKey(index: UInt8(index), cipher: .bipCMAC128, pairwise: false, key: i,
                                        receiveCounter: ipn)
                // Software checks these frames when the chip cannot.
                guard s == .success || s == .unsupported else { return false }
                igtk.set(i); igtkIndex = index; igtkCounter = ipn; hasIGTK = true
            }
        }
        return true
    }

    /// Checks and consumes the BIP protection of a group-addressed
    /// management frame.
    public mutating func verifyGroupManagement(_ frame: UnsafeRawBufferPointer) -> Bool {
        guard hasIGTK, let (c, i) = WPABIP.trailer(frame), i == igtkIndex, c > igtkCounter,
              igtk.with({ WPABIP.verify(key: $0, frame) }) else { return false }
        igtkCounter = c
        return true
    }
}
