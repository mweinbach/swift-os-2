/// A network to join, read from a text file whose first line is the SSID
/// and whose second line is the passphrase.
public struct WirelessCredential {
    public let ssid: WirelessSSID
    public let secret: UnsafeRawBufferPointer

    public init?(_ file: UnsafeRawBufferPointer) {
        func line(_ from: Int) -> (UnsafeRawBufferPointer, Int) {
            var e = from
            while e < file.count && file[e] != 10 { e += 1 }
            let n = e > from && file[e - 1] == 13 ? e - from - 1 : e - from
            return (Bytes.part(file, from, n), min(e + 1, file.count))
        }
        let (name, next) = line(0)
        guard name.count > 0, let s = WirelessSSID(name) else { return nil }
        let key = line(next).0
        guard key.count <= 64 else { return nil }
        ssid = s; secret = key
    }

    /// The strongest protection the network offers that this credential fits.
    public func choose(_ cache: WirelessScanCache) -> WirelessNetwork? {
        if secret.count == 0 { return cache.best(ssid, security: .enhancedOpen) ?? cache.best(ssid, security: .open) }
        return cache.best(ssid, security: .wpa3Personal) ?? cache.best(ssid, security: .wpa2Personal)
    }
}

public extension WirelessSecurity {
    var label: StaticString {
        switch self {
        case .open: "open"
        case .enhancedOpen: "owe"
        case .wpa2Personal: "wpa2"
        case .wpa3Personal: "wpa3"
        case .enterprise: "enterprise"
        case .legacy: "legacy"
        }
    }
}

/// Proves that a link carries traffic both ways by asking for a DHCP
/// offer. The offer is not taken up.
public enum DHCPProbe {
    public static let frameBytes = 342

    public struct Offer: Equatable {
        public var address: UInt32
        public var server: UInt32
    }

    static func put(_ v: UInt64, _ width: Int, _ b: UnsafeMutableRawBufferPointer, _ o: Int) {
        var i = 0
        while i < width { b[o + i] = UInt8(truncatingIfNeeded: v >> UInt64((width - 1 - i) * 8)); i += 1 }
    }

    static func checksum(_ b: UnsafeRawBufferPointer) -> UInt16 {
        var sum: UInt32 = 0, i = 0
        while i + 1 < b.count { sum += UInt32(Bytes.r16be(b, i)); i += 2 }
        while sum > 0xffff { sum = (sum & 0xffff) + (sum >> 16) }
        return ~UInt16(sum)
    }

    /// Writes a broadcast DISCOVER and returns its length.
    public static func discover(from mac: UInt64, id: UInt32, into b: UnsafeMutableRawBufferPointer) -> Int? {
        guard b.count >= frameBytes else { return nil }
        Bytes.zero(Bytes.part(b, 0, frameBytes))
        put(0xffff_ffff_ffff, 6, b, 0); put(mac, 6, b, 6); put(0x0800, 2, b, 12)
        let ip = 14, udp = 34, boot = 42
        b[ip] = 0x45
        put(UInt64(frameBytes - ip), 2, b, ip + 2)
        b[ip + 8] = 64; b[ip + 9] = 17
        put(0xffff_ffff, 4, b, ip + 16)
        put(UInt64(checksum(Bytes.part(Bytes.frozen(b), ip, 20))), 2, b, ip + 10)
        put(68, 2, b, udp); put(67, 2, b, udp + 2); put(UInt64(frameBytes - udp), 2, b, udp + 4)
        b[boot] = 1; b[boot + 1] = 1; b[boot + 2] = 6
        put(UInt64(id), 4, b, boot + 4)
        b[boot + 10] = 0x80
        put(mac, 6, b, boot + 28)
        put(0x6382_5363, 4, b, boot + 236)
        put(0x3501_01, 3, b, boot + 240)
        put(0x3703_0103_06ff, 6, b, boot + 243)
        return frameBytes
    }

    /// The offer in `f` if it answers the DISCOVER sent with `id`.
    public static func offer(_ f: UnsafeRawBufferPointer, to mac: UInt64, id: UInt32) -> Offer? {
        guard f.count >= 42 + 240, Bytes.r16be(f, 12) == 0x0800, f[14] >> 4 == 4, f[23] == 17 else { return nil }
        let header = Int(f[14] & 0xf) * 4
        let end = min(f.count, 14 + Int(Bytes.r16be(f, 16)))
        let udp = 14 + header, boot = udp + 8
        guard header >= 20, end >= boot + 240, Bytes.r16be(f, udp) == 67, Bytes.r16be(f, udp + 2) == 68,
              f[boot] == 2, Bytes.r32be(f, boot + 4) == id, LinkAddress.read(f, boot + 28) == mac,
              Bytes.r32be(f, boot + 236) == 0x6382_5363 else { return nil }
        var kind: UInt8 = 0, server = Bytes.r32be(f, 26), o = boot + 240
        while o < end && f[o] != 255 {
            if f[o] == 0 { o += 1; continue }
            guard o + 1 < end else { return nil }
            let n = Int(f[o + 1])
            guard o + 2 + n <= end else { return nil }
            if f[o] == 53 && n == 1 { kind = f[o + 2] }
            if f[o] == 54 && n == 4 { server = Bytes.r32be(f, o + 2) }
            o += 2 + n
        }
        let address = Bytes.r32be(f, boot + 16)
        return kind == 2 && address != 0 ? Offer(address: address, server: server) : nil
    }

    public static func write(_ a: UInt32, _ w: inout TextWriter) {
        var i = 3
        while i >= 0 {
            w.decimal(UInt64((a >> UInt32(i * 8)) & 0xff))
            if i > 0 { w.byte(46) }
            i -= 1
        }
    }
}
