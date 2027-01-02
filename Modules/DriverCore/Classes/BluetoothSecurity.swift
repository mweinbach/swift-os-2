/// A 128-bit key in the byte order HCI and SMP carry it.
public struct BluetoothKey: Equatable {
    var low: UInt64 = 0, high: UInt64 = 0
    public init() {}
    public init(_ b: UnsafeRawBufferPointer) { low = Bytes.r64(b, 0); high = Bytes.r64(b, 8) }
    public var isZero: Bool { low == 0 && high == 0 }
    public func store(_ out: UnsafeMutableRawBufferPointer, at o: Int = 0) { Bytes.w64(low, out, o); Bytes.w64(high, out, o + 8) }
    public func write(_ w: inout ByteWriter) { w.u64(low); w.u64(high) }
    public func withBytes<R>(_ body: (UnsafeRawBufferPointer) -> R) -> R {
        withUnsafeBytes(of: (low.littleEndian, high.littleEndian)) { body($0) }
    }
}

/// What is kept about a bonded device.
public struct BluetoothBond: Equatable {
    /// For LE devices with an identity key this is the identity address.
    public var address: UInt64
    public var random = false
    public var lowEnergy = false
    /// Link key or long term key.
    public var key = BluetoothKey()
    /// HCI link key type for classic bonds.
    public var keyType: UInt8 = 0
    public var keyBytes: UInt8 = 16
    public var authenticated = false
    public var secureConnections = false
    /// Legacy LE pairing only.
    public var diversifier: UInt16 = 0
    public var randomizer: UInt64 = 0
    public var identityKey = BluetoothKey()
    public var signingKey = BluetoothKey()
    public var classOfDevice: UInt32 = 0
    public var appearance: UInt16 = 0

    public init(address: UInt64, random: Bool = false, lowEnergy: Bool = false) {
        self.address = address; self.random = random; self.lowEnergy = lowEnergy
    }

    public static var encodedBytes: Int { 80 }

    /// Fixed layout for persistent storage.
    public func encode(into out: UnsafeMutableRawBufferPointer) -> Bool {
        var w = ByteWriter(out)
        w.u8(1)
        w.u8((random ? 1 : 0) | (lowEnergy ? 2 : 0) | (authenticated ? 4 : 0) | (secureConnections ? 8 : 0))
        BluetoothAddress.write(address, &w)
        key.write(&w)
        w.u8(keyType); w.u8(keyBytes); w.u16(diversifier); w.u64(randomizer)
        identityKey.write(&w); signingKey.write(&w)
        w.u32(classOfDevice); w.u16(appearance); w.zeros(6)
        return w.ok
    }

    public init?(encoded b: UnsafeRawBufferPointer) {
        var r = ByteReader(b)
        guard r.u8() == 1 else { return nil }
        let f = r.u8()
        self.init(address: r.value(6), random: f & 1 != 0, lowEnergy: f & 2 != 0)
        authenticated = f & 4 != 0; secureConnections = f & 8 != 0
        key = BluetoothKey(r.take(16))
        keyType = r.u8(); keyBytes = r.u8(); diversifier = r.u16(); randomizer = r.u64()
        identityKey = BluetoothKey(r.take(16)); signingKey = BluetoothKey(r.take(16))
        classOfDevice = r.u32(); appearance = r.u16(); r.skip(6)
        guard r.ok, keyBytes >= 7, keyBytes <= 16 else { return nil }
    }

    /// Whether `a`, as seen on the air, belongs to this device.
    public func matches(_ a: UInt64, random rnd: Bool, lowEnergy le: Bool) -> Bool {
        guard le == lowEnergy else { return false }
        if a == address && rnd == random { return true }
        return le && rnd && !identityKey.isZero && BluetoothSMPCrypto.resolves(a, identityKey)
    }
}

/// Persistent storage for bonds. Implementations enumerate with `bond(at:)`.
public protocol BluetoothKeyStore {
    var count: Int { get }
    func bond(at index: Int) -> BluetoothBond?
    /// Replaces any bond for the same address and transport.
    mutating func save(_ bond: BluetoothBond) -> DriverStatus
    mutating func remove(_ address: UInt64, random: Bool, lowEnergy: Bool) -> DriverStatus
}

public extension BluetoothKeyStore {
    func find(_ address: UInt64, random: Bool = false, lowEnergy: Bool = false) -> BluetoothBond? {
        var i = 0
        while i < count {
            if let b = bond(at: i), b.matches(address, random: random, lowEnergy: lowEnergy) { return b }
            i += 1
        }
        return nil
    }
}

/// Bonds kept in memory.
public struct BluetoothMemoryKeys: BluetoothKeyStore {
    var list: FixedList<BluetoothBond>
    public init(storage: UnsafeMutableBufferPointer<BluetoothBond>) { list = FixedList(storage) }
    public var count: Int { list.count }
    public func bond(at index: Int) -> BluetoothBond? { list.at(index) }
    func index(_ a: UInt64, _ r: Bool, _ le: Bool) -> Int? {
        list.firstIndex { $0.address == a && $0.random == r && $0.lowEnergy == le }
    }
    public mutating func save(_ b: BluetoothBond) -> DriverStatus {
        if let i = index(b.address, b.random, b.lowEnergy) { list[i] = b; return .success }
        return list.append(b) ? .success : .exhausted
    }
    public mutating func remove(_ a: UInt64, random: Bool, lowEnergy: Bool) -> DriverStatus {
        guard let i = index(a, random, lowEnergy) else { return .invalidArgument }
        list[i] = BluetoothBond(address: 0)
        list.remove(at: i)
        return .success
    }
}

/// Numbered as in the SMP pairing request. Classic links have no
/// keyboard-display value and use display-yes-no in its place.
public enum BluetoothIOCapability: UInt8 { case displayOnly, displayYesNo, keyboardOnly, none, keyboardDisplay }

public enum BluetoothPairingMethod: UInt8 { case justWorks, numericComparison, displayPasskey, enterPasskey, legacyPIN }

/// What the user is asked to do during pairing.
public enum BluetoothPrompt: Equatable {
    /// Accept or reject pairing without verification.
    case consent
    /// Confirm that both devices show this six-digit number.
    case compare(UInt32)
    /// Show this number for the user to type on the other device.
    case display(UInt32)
    /// Ask the user for the number the other device shows.
    case enterPasskey
    /// Ask the user for a legacy PIN.
    case enterPIN
}

public struct BluetoothSecurityPolicy {
    public var capability = BluetoothIOCapability.displayYesNo
    public var allowLegacyPIN = false
    public var allowLegacyLE = false
    /// Refuse Just Works pairing.
    public var requireAuthentication = false
    /// Ask the user before Just Works pairing that this side started.
    public var confirmJustWorks = true
    /// Accept pairing that a remote classic device starts unprompted.
    public var acceptRemotePairing = false
    public var minimumKeyBytes: UInt8 = 7
    public var bond = true
    /// Identity key offered to LE peers. Left zero, none is distributed.
    public var localIdentityKey = BluetoothKey()
    public init() {}
}

/// Security Manager toolbox. Arguments and results are in the byte order
/// of the Core specification, most significant octet first.
public enum BluetoothSMPCrypto {
    static let salt: [16 of UInt8] = [0x6c, 0x88, 0x83, 0x91, 0xaa, 0xf5, 0xa5, 0x38, 0x60, 0x37, 0x0b, 0xdb, 0x5a, 0x60, 0x83, 0xbe]

    public static func f4(u: UnsafeRawBufferPointer, v: UnsafeRawBufferPointer, x: UnsafeRawBufferPointer, z: UInt8,
                          into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard u.count == 32, v.count == 32, x.count == 16, out.count == 16 else { return false }
        return withUnsafeBytes(of: z) { RadioCrypto.cmac(key: x, u, v, $0, into: out) }
    }

    public static func f5(w: UnsafeRawBufferPointer, n1: UnsafeRawBufferPointer, n2: UnsafeRawBufferPointer,
                          a1: UnsafeRawBufferPointer, a2: UnsafeRawBufferPointer,
                          macKey: UnsafeMutableRawBufferPointer, ltk: UnsafeMutableRawBufferPointer) -> Bool {
        guard w.count == 32, n1.count == 16, n2.count == 16, a1.count == 7, a2.count == 7, macKey.count == 16, ltk.count == 16 else { return false }
        return withUnsafeTemporaryAllocation(byteCount: 80, alignment: 8) { b -> Bool in
            defer { Bytes.wipe(b) }
            let t = Bytes.part(b, 0, 16), m = Bytes.part(b, 16, 53)
            guard withUnsafeBytes(of: salt, { RadioCrypto.cmac(key: $0, w, into: t) }) else { return false }
            var o = ByteWriter(m)
            o.u8(0); o.u32(0x656c_7462) // "btle"
            o.raw(n1); o.raw(n2); o.raw(a1); o.raw(a2); o.u16(1)
            guard RadioCrypto.cmac(key: Bytes.frozen(t), Bytes.frozen(m), into: macKey) else { return false }
            m[0] = 1
            return RadioCrypto.cmac(key: Bytes.frozen(t), Bytes.frozen(m), into: ltk)
        }
    }

    public static func f6(w: UnsafeRawBufferPointer, n1: UnsafeRawBufferPointer, n2: UnsafeRawBufferPointer, r: UnsafeRawBufferPointer,
                          ioCap: UnsafeRawBufferPointer, a1: UnsafeRawBufferPointer, a2: UnsafeRawBufferPointer,
                          into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard w.count == 16, n1.count == 16, n2.count == 16, r.count == 16, ioCap.count == 3, a1.count == 7, a2.count == 7, out.count == 16 else { return false }
        return withUnsafeTemporaryAllocation(byteCount: 65, alignment: 1) { b -> Bool in
            var o = ByteWriter(b)
            o.raw(n1); o.raw(n2); o.raw(r); o.raw(ioCap); o.raw(a1); o.raw(a2)
            return RadioCrypto.cmac(key: w, o.written, into: out)
        }
    }

    /// The full 32-bit result. The displayed number is this modulo 1000000.
    public static func g2(u: UnsafeRawBufferPointer, v: UnsafeRawBufferPointer, x: UnsafeRawBufferPointer, y: UnsafeRawBufferPointer) -> UInt32? {
        guard u.count == 32, v.count == 32, x.count == 16, y.count == 16 else { return nil }
        return withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { b -> UInt32? in
            RadioCrypto.cmac(key: x, u, v, y, into: b) ? Bytes.r32be(Bytes.frozen(b), 12) : nil
        }
    }

    static func e(_ k: UnsafeRawBufferPointer, _ b: UnsafeMutableRawBufferPointer) -> Bool {
        RadioCrypto.aesEncrypt(key: k, Bytes.frozen(b), into: b)
    }

    public static func ah(k: UnsafeRawBufferPointer, r: UInt32) -> UInt32? {
        guard k.count == 16 else { return nil }
        return withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { b -> UInt32? in
            Bytes.wipe(b)
            Bytes.putBE(UInt64(r & 0xff_ffff), width: 3, into: b, at: 13)
            return e(k, b) ? Bytes.r32be(Bytes.frozen(b), 12) & 0xff_ffff : nil
        }
    }

    /// Whether a resolvable private address was made with this identity key.
    public static func resolves(_ address: UInt64, _ irk: BluetoothKey) -> Bool {
        guard address >> 46 == 1 else { return false }
        return withUnsafeTemporaryAllocation(byteCount: 16, alignment: 8) { b -> Bool in
            irk.withBytes { reverse($0, into: b) }
            return ah(k: Bytes.frozen(b), r: UInt32(truncatingIfNeeded: address >> 24)) == UInt32(address & 0xff_ffff)
        }
    }

    /// `preq` and `pres` are the seven-byte PDUs, `ia` and `ra` six-byte
    /// addresses, all most significant octet first.
    public static func c1(k: UnsafeRawBufferPointer, r: UnsafeRawBufferPointer, preq: UnsafeRawBufferPointer, pres: UnsafeRawBufferPointer,
                          iat: UInt8, ia: UnsafeRawBufferPointer, rat: UInt8, ra: UnsafeRawBufferPointer,
                          into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard k.count == 16, r.count == 16, preq.count == 7, pres.count == 7, ia.count == 6, ra.count == 6, out.count == 16 else { return false }
        return withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { p -> Bool in
            var w = ByteWriter(p)
            w.raw(pres); w.raw(preq); w.u8(rat); w.u8(iat)
            var i = 0
            while i < 16 { out[i] = r[i] ^ p[i]; i += 1 }
            guard e(k, out) else { return false }
            w = ByteWriter(p)
            w.zeros(4); w.raw(ia); w.raw(ra)
            i = 0
            while i < 16 { out[i] ^= p[i]; i += 1 }
            return e(k, out)
        }
    }

    public static func s1(k: UnsafeRawBufferPointer, r1: UnsafeRawBufferPointer, r2: UnsafeRawBufferPointer,
                          into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard k.count == 16, r1.count == 16, r2.count == 16, out.count == 16 else { return false }
        Bytes.copy(Bytes.part(r1, 8, 8), into: out)
        Bytes.copy(Bytes.part(r2, 8, 8), into: out, at: 8)
        return e(k, out)
    }

    static func reverse(_ b: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) {
        let n = min(b.count, out.count)
        var i = 0
        while i < n { out[i] = b[n - 1 - i]; i += 1 }
    }
}
