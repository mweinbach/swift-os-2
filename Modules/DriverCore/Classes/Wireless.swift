public enum WirelessBand: UInt8 { case ghz2, ghz5, ghz6 }

public enum LinkAddress {
    public static func read(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt64 {
        UInt64(Bytes.r32be(b, o)) << 16 | UInt64(Bytes.r16be(b, o + 4))
    }
    public static func write(_ a: UInt64, _ w: inout ByteWriter) {
        var i = 5
        while i >= 0 { w.u8(UInt8(truncatingIfNeeded: a >> UInt64(i * 8))); i -= 1 }
    }
    public static func isUnicast(_ a: UInt64) -> Bool { a != 0 && a >> 48 == 0 && (a >> 40) & 1 == 0 }
    /// A stable locally administered address derived from a seed.
    public static func local(seed: UInt64) -> UInt64 {
        var x = seed &* 0x9e37_79b9_7f4a_7c15
        x ^= x >> 29
        return (x & 0xfcff_ffff_ffff) | 0x0200_0000_0000
    }
}

public enum WirelessChannel {
    public static func band(_ mhz: UInt16) -> WirelessBand? {
        switch mhz {
        case 2412...2484: return .ghz2
        case 5160...5885: return .ghz5
        case 5935, 5955...7115: return .ghz6
        default: return nil
        }
    }

    public static func number(_ mhz: UInt16) -> UInt8? {
        switch band(mhz) {
        case .ghz2?: return mhz == 2484 ? 14 : UInt8((mhz - 2407) / 5)
        case .ghz5?: return UInt8((mhz - 5000) / 5)
        case .ghz6?: return mhz == 5935 ? 2 : UInt8((mhz - 5950) / 5)
        case nil: return nil
        }
    }

    public static func frequency(_ band: WirelessBand, _ ch: UInt8) -> UInt16? {
        let c = UInt16(ch)
        let f: UInt16
        switch band {
        case .ghz2: guard c >= 1 && c <= 14 else { return nil }; f = c == 14 ? 2484 : 2407 + c * 5
        case .ghz5: f = 5000 + c * 5
        case .ghz6: f = c == 2 ? 5935 : 5950 + c * 5
        }
        return self.band(f) == band ? f : nil
    }
}

public struct RegulatoryRule: Equatable {
    public var low: UInt16
    public var high: UInt16
    public var maxWidth: UInt16
    public var maxDBm: Int8
    /// Listen only until an access point is heard.
    public var passive: Bool
    public var radar: Bool
    public init(_ low: UInt16, _ high: UInt16, width: UInt16, dBm: Int8, passive: Bool = false, radar: Bool = false) {
        self.low = low; self.high = high; maxWidth = width; maxDBm = dBm; self.passive = passive; self.radar = radar
    }
    public func covers(_ mhz: UInt16, width: UInt16 = 20) -> Bool {
        mhz >= width / 2 && mhz - width / 2 >= low && UInt32(mhz) + UInt32(width / 2) <= UInt32(high) && width <= maxWidth
    }
}

public enum RegulatoryDomain {
    /// Conservative rules used before a country is known.
    public static func world(_ mhz: UInt16) -> RegulatoryRule? {
        switch mhz {
        case 2412...2462: return RegulatoryRule(2402, 2472, width: 40, dBm: 20)
        case 2467...2472: return RegulatoryRule(2457, 2482, width: 20, dBm: 20, passive: true)
        case 5180...5240: return RegulatoryRule(5170, 5250, width: 80, dBm: 20, passive: true)
        case 5260...5320, 5500...5720: return RegulatoryRule(5250, 5730, width: 80, dBm: 20, passive: true, radar: true)
        case 5745...5825: return RegulatoryRule(5735, 5835, width: 80, dBm: 20, passive: true)
        default: return nil
        }
    }
}

public struct IEEE80211Header: Equatable {
    public var control: UInt16
    public var address1: UInt64
    public var address2: UInt64
    public var address3: UInt64
    public var sequence: UInt16
    public var length: Int

    public var type: UInt8 { UInt8((control >> 2) & 3) }
    public var subtype: UInt8 { UInt8((control >> 4) & 0xf) }
    public var toDS: Bool { control & 0x100 != 0 }
    public var fromDS: Bool { control & 0x200 != 0 }
    public var isProtected: Bool { control & 0x4000 != 0 }
    public var isQoS: Bool { type == 2 && subtype & 8 != 0 }

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 24 else { return nil }
        control = Bytes.r16(b, 0)
        guard control & 3 == 0, (control >> 2) & 3 != 1 else { return nil }
        address1 = LinkAddress.read(b, 4); address2 = LinkAddress.read(b, 10); address3 = LinkAddress.read(b, 16)
        sequence = Bytes.r16(b, 22)
        length = 24
        if type == 2 {
            if toDS && fromDS { length += 6 }
            if isQoS { length += 2; if control & 0x8000 != 0 { length += 4 } }
        } else if type == 0 && control & 0x8000 != 0 { length += 4 }
        guard b.count >= length else { return nil }
    }
}

public struct WirelessBeacon {
    public var network: WirelessNetwork
    public var generation: UInt8 = 4
    public var managementProtection = false
    public var country: UInt16 = 0
    public var interval: UInt16 = 0
    public init(network: WirelessNetwork) { self.network = network }
}

public enum IEEE80211 {
    /// Visits information elements. False when one runs past the end.
    @discardableResult
    public static func elements(_ b: UnsafeRawBufferPointer, _ body: (UInt8, UnsafeRawBufferPointer) -> Void) -> Bool {
        var o = 0
        while o < b.count {
            guard b.count - o >= 2, Int(b[o + 1]) <= b.count - o - 2 else { return false }
            body(b[o], Bytes.part(b, o + 2, Int(b[o + 1])))
            o += 2 + Int(b[o + 1])
        }
        return true
    }

    /// Classifies an RSN element. Unknown or malformed suites are legacy,
    /// which the join policy refuses.
    public static func security(rsn b: UnsafeRawBufferPointer) -> (WirelessSecurity, protected: Bool) {
        var r = ByteReader(b)
        guard r.u16() == 1 else { return (.legacy, false) }
        let group = r.u32()
        let pairs = Int(r.u16())
        guard pairs > 0, pairs <= 16 else { return (.legacy, false) }
        var strong = false, i = 0
        while i < pairs { let c = r.u32(); if c == 0x04ac_0f00 || c == 0x08ac_0f00 || c == 0x09ac_0f00 || c == 0x0aac_0f00 { strong = true }; i += 1 }
        let akms = Int(r.u16())
        guard akms > 0, akms <= 16 else { return (.legacy, false) }
        var best = WirelessSecurity.legacy
        i = 0
        while i < akms {
            let a = r.u32()
            i += 1
            guard a & 0xff_ffff == 0xac_0f00 else { continue }
            switch a >> 24 {
            case 8, 9, 24, 25: best = .wpa3Personal
            case 2, 6: if best != .wpa3Personal { best = .wpa2Personal }
            case 1, 3, 5, 11, 12, 13: if best == .legacy { best = .enterprise }
            case 18: if best == .legacy { best = .enhancedOpen }
            default: break
            }
        }
        guard r.ok, strong, group != 0x01ac_0f00, group != 0x05ac_0f00 else { return (.legacy, false) }
        return (best, r.remaining >= 2 && r.u16() & 0x80 != 0)
    }

    /// Parses a beacon or probe response.
    public static func beacon(_ f: UnsafeRawBufferPointer, mhz: UInt16, dBm: Int8) -> WirelessBeacon? {
        guard let h = IEEE80211Header(f), h.type == 0, h.subtype == 8 || h.subtype == 5, f.count >= h.length + 12,
              LinkAddress.isUnicast(h.address3), let band = WirelessChannel.band(mhz) else { return nil }
        let caps = Bytes.r16(f, h.length + 10)
        var ssid = WirelessSSID(Bytes.empty)!
        var sec: WirelessSecurity = caps & 0x10 != 0 ? .legacy : .open
        var out = WirelessBeacon(network: WirelessNetwork(ssid: ssid, bssid: h.address3, frequencyMHz: mhz, signalDBm: dBm, security: sec))
        out.interval = Bytes.r16(f, h.length + 8)
        var freq = mhz
        let ok = elements(Bytes.rest(f, from: h.length + 12)) { id, d in
            switch id {
            case 0: if let s = WirelessSSID(d) { ssid = s }
            case 3: if band != .ghz6, d.count == 1, let m = WirelessChannel.frequency(band, d[0]) { freq = m }
            case 7: if d.count >= 2 { out.country = Bytes.r16be(d, 0) }
            case 48: let (s, p) = security(rsn: d); sec = s; out.managementProtection = p
            case 191: out.generation = max(out.generation, 5)
            case 255:
                if Bytes.r8(d, 0) == 35 { out.generation = max(out.generation, 6) }
                if Bytes.r8(d, 0) == 108 { out.generation = 7 }
            default: break
            }
        }
        guard ok else { return nil }
        // 6 GHz forbids open and WPA2 networks.
        if band == .ghz6 && (sec == .open || sec == .wpa2Personal) { sec = .legacy }
        out.network = WirelessNetwork(ssid: ssid, bssid: h.address3, frequencyMHz: freq, signalDBm: dBm, security: sec)
        return out
    }

    /// Converts a decrypted data frame from an access point to Ethernet.
    public static func toEthernet(_ f: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard let h = IEEE80211Header(f), h.type == 2, h.subtype & 4 == 0, h.fromDS, !h.toDS else { return nil }
        if h.isQoS && Bytes.r8(f, 24) & 0x80 != 0 { return nil } // aggregate
        let body = Bytes.rest(f, from: h.length)
        guard body.count >= 8, Bytes.r32be(body, 0) == 0xaaaa_0300, Bytes.r16be(body, 4) == 0 else { return nil }
        var w = ByteWriter(out)
        LinkAddress.write(h.address1, &w); LinkAddress.write(h.address3, &w)
        w.raw(Bytes.rest(body, from: 6))
        return w.result
    }

    public static func fromEthernet(_ e: UnsafeRawBufferPointer, bssid: UInt64, sequence: UInt16, protect: Bool,
                                    into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard e.count >= 14 else { return nil }
        var w = ByteWriter(out)
        w.u16(protect ? 0x4188 : 0x0188); w.u16(0)
        LinkAddress.write(bssid, &w); w.raw(Bytes.part(e, 6, 6)); w.raw(Bytes.part(e, 0, 6))
        w.u16(sequence << 4); w.u16(0)
        w.u32(0x0003_aaaa); w.u16(0)
        w.raw(Bytes.rest(e, from: 12))
        return w.result
    }
}

/// Deduplicated scan results. The weakest entry is evicted when full.
public struct WirelessScanCache {
    public private(set) var entries: FixedList<WirelessBeacon>
    public init(storage: UnsafeMutableBufferPointer<WirelessBeacon>) { entries = FixedList(storage) }
    public var count: Int { entries.count }
    public subscript(_ i: Int) -> WirelessBeacon { entries[i] }
    public mutating func clear() { entries.removeAll() }

    public mutating func add(_ b: WirelessBeacon) {
        if let i = entries.firstIndex({ $0.network.bssid == b.network.bssid }) {
            var m = b
            if m.network.ssid.count == 0 { m.network.ssid = entries[i].network.ssid }
            entries[i] = m
            return
        }
        guard !entries.append(b), entries.count > 0 else { return }
        var w = 0, i = 1
        while i < entries.count { if entries[i].network.signalDBm < entries[w].network.signalDBm { w = i }; i += 1 }
        if entries[w].network.signalDBm < b.network.signalDBm { entries[w] = b }
    }

    /// Best access point for an SSID, preferring faster bands.
    public func best(_ ssid: WirelessSSID, security: WirelessSecurity) -> WirelessNetwork? {
        func score(_ n: WirelessNetwork) -> Int {
            switch WirelessChannel.band(n.frequencyMHz) {
            case .ghz6?: return Int(n.signalDBm) + 12
            case .ghz5?: return Int(n.signalDBm) + 10
            default: return Int(n.signalDBm)
            }
        }
        var pick: WirelessNetwork?
        var i = 0
        while i < entries.count {
            let n = entries[i].network
            if n.ssid == ssid && n.security == security && (pick == nil || score(n) > score(pick!)) { pick = n }
            i += 1
        }
        return pick
    }
}

public enum WirelessCipher: UInt8 { case ccmp128, gcmp128, gcmp256, bipCMAC128 }

/// The parts a Wi-Fi chip driver supplies. `WirelessStation` adds policy,
/// state tracking, and timeouts.
public protocol WirelessRadio {
    mutating func power(_ on: Bool) -> DriverStatus
    mutating func setCountry(_ code: UInt16) -> DriverStatus
    mutating func beginScan() -> DriverStatus
    mutating func beginJoin(_ n: WirelessNetwork, credential: UnsafeRawBufferPointer) -> DriverStatus
    mutating func leave() -> DriverStatus
    mutating func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: UnsafeRawBufferPointer) -> DriverStatus
    mutating func nextEvent() -> WirelessRadioEvent
}

public enum WirelessRadioEvent {
    case none
    case found(WirelessBeacon)
    case scanDone
    case joined
    case left(reason: UInt16)
    case failed
}

public struct WirelessStation<Radio: WirelessRadio, Clock: DriverClock>: WirelessDriver {
    public var radio: Radio
    public var clock: Clock
    public private(set) var state = WirelessState.off
    public private(set) var cache: WirelessScanCache
    public private(set) var current: WirelessNetwork?
    public private(set) var lastReason: UInt16 = 0
    public var allowOpen = false
    public var timeoutSeconds: UInt64 = 15
    var started: UInt64 = 0

    public init(radio: Radio, clock: Clock, storage: UnsafeMutableBufferPointer<WirelessBeacon>) {
        self.radio = radio; self.clock = clock; cache = WirelessScanCache(storage: storage)
    }

    public mutating func setRadioEnabled(_ enabled: Bool) -> DriverStatus {
        if enabled == (state != .off) && state != .faulted { return .success }
        let s = radio.power(enabled)
        if s == .success { state = enabled ? .idle : .off; current = nil; cache.clear() }
        return s
    }

    public mutating func setRegulatoryDomain(_ country: UInt16) -> DriverStatus {
        let a = UInt8(country >> 8), b = UInt8(country & 0xff)
        guard (a >= 65 && a <= 90 && b >= 65 && b <= 90) || country == 0x3030 else { return .invalidArgument }
        return state == .off ? .notReady : radio.setCountry(country)
    }

    public mutating func startScan() -> DriverStatus {
        guard state == .idle || state == .associated else { return state == .off ? .notReady : .busy }
        let s = radio.beginScan()
        if s == .success { cache.clear(); state = .scanning; started = clock.now() }
        return s
    }

    public func scanResult(at index: Int) -> WirelessNetwork? { cache.entries.at(index)?.network }

    public mutating func associate(with network: WirelessNetwork, credential: UnsafeRawBufferPointer) -> DriverStatus {
        guard state == .idle else { return state == .off ? .notReady : .busy }
        var s = WirelessJoinPolicy.validate(security: network.security, credential: credential, allowOpen: allowOpen)
        guard s == .success else { return s }
        s = radio.beginJoin(network, credential: credential)
        if s == .success { current = network; state = .associating; started = clock.now() }
        return s
    }

    public mutating func disassociate() -> DriverStatus {
        guard current != nil else { return .notReady }
        let s = radio.leave()
        current = nil
        if state != .scanning { state = .idle }
        return s
    }

    public mutating func poll() {
        var budget = 128
        while budget > 0 {
            budget -= 1
            switch radio.nextEvent() {
            case .none: budget = 0
            case .found(let b): if state == .scanning { cache.add(b) }
            case .scanDone: if state == .scanning { state = current == nil ? .idle : .associated }
            case .joined: if state == .associating { state = .associated }
            case .left(let reason):
                lastReason = reason; current = nil
                if state == .associating || state == .associated { state = .idle }
            case .failed: state = .faulted; current = nil
            }
        }
        if (state == .scanning || state == .associating) && clock.now() &- started > timeoutSeconds * clock.ticksPerSecond {
            if state == .associating { _ = radio.leave(); current = nil }
            state = current == nil ? .idle : .associated
        }
    }
}
