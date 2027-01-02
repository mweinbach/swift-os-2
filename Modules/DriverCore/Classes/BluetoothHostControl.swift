public extension HCI {
    static let inquiryCancel: UInt16 = 0x0402
    static let createConnection: UInt16 = 0x0405
    static let cancelConnection: UInt16 = 0x0408
    static let acceptConnection: UInt16 = 0x0409
    static let rejectConnection: UInt16 = 0x040a
    static let linkKeyReply: UInt16 = 0x040b
    static let linkKeyDeny: UInt16 = 0x040c
    static let pinReply: UInt16 = 0x040d
    static let pinDeny: UInt16 = 0x040e
    static let authenticate: UInt16 = 0x0411
    static let encrypt: UInt16 = 0x0413
    static let remoteName: UInt16 = 0x0419
    static let readRemoteFeatures: UInt16 = 0x041b
    static let readRemoteExtendedFeatures: UInt16 = 0x041c
    static let capabilityReply: UInt16 = 0x042b
    static let confirm: UInt16 = 0x042c
    static let confirmDeny: UInt16 = 0x042d
    static let passkeyReply: UInt16 = 0x042e
    static let passkeyDeny: UInt16 = 0x042f
    static let outOfBandDeny: UInt16 = 0x0433
    static let capabilityDeny: UInt16 = 0x0434
    static let writeDefaultLinkPolicy: UInt16 = 0x080f
    static let deleteStoredKeys: UInt16 = 0x0c12
    static let writeLocalName: UInt16 = 0x0c13
    static let writeScanEnable: UInt16 = 0x0c1a
    static let writeClassOfDevice: UInt16 = 0x0c24
    static let writeInquiryMode: UInt16 = 0x0c45
    static let writeSimplePairing: UInt16 = 0x0c56
    static let writeLEHostSupport: UInt16 = 0x0c6d
    static let writeSecureConnections: UInt16 = 0x0c7a
    static let readCommands: UInt16 = 0x1002
    static let readExtendedFeatures: UInt16 = 0x1004
    static let readKeySize: UInt16 = 0x1408
    static let leReadFeatures: UInt16 = 0x2003
    static let leUpdateConnection: UInt16 = 0x2013
    static let leStartEncryption: UInt16 = 0x2019
    static let leKeyDeny: UInt16 = 0x201b
    static let leParametersReply: UInt16 = 0x2020
    static let leParametersDeny: UInt16 = 0x2021
    static let leWriteDefaultDataLength: UInt16 = 0x2024
}

extension BluetoothPeer {
    mutating func setName(_ name: UnsafeRawBufferPointer) {
        let n = min(name.count, 32)
        guard n > 0 else { return }
        nameLength = n
        withUnsafeMutableBytes(of: &nameWords) { _ = Bytes.copy(Bytes.part(name, 0, n), into: $0) }
    }
}

/// LE connection timing in the units HCI uses.
public struct BluetoothLEParameters: Equatable {
    public var minimum: UInt16, maximum: UInt16, latency: UInt16, timeout: UInt16
    public init(minimum: UInt16, maximum: UInt16, latency: UInt16, timeout: UInt16) {
        self.minimum = minimum; self.maximum = maximum; self.latency = latency; self.timeout = timeout
    }
    init(_ b: UnsafeRawBufferPointer, _ o: Int) {
        self.init(minimum: Bytes.r16(b, o), maximum: Bytes.r16(b, o + 2), latency: Bytes.r16(b, o + 4), timeout: Bytes.r16(b, o + 6))
    }
    /// The supervision timeout (10 ms units) must exceed twice the longest
    /// gap between events (1.25 ms units).
    public var isValid: Bool {
        minimum >= 6 && maximum <= 3200 && minimum <= maximum && latency <= 499 && timeout >= 10 && timeout <= 3200
            && Int(timeout) * 4 > (1 + Int(latency)) * Int(maximum)
    }
    func write(_ w: inout ByteWriter, _ handle: UInt16) {
        w.u16(handle); w.u16(minimum); w.u16(maximum); w.u16(latency); w.u16(timeout); w.u16(0); w.u16(0)
    }
}

extension BluetoothHost {
    mutating func add(_ l: BluetoothLink) {
        if let i = links.firstIndex({ $0.handle == l.handle }) { links[i] = l } else { links.append(l) }
    }

    public func link(_ handle: UInt16) -> BluetoothLink? {
        links.firstIndex({ $0.handle == handle }).map { links[$0] }
    }

    mutating func update(_ handle: UInt16, _ change: (inout BluetoothLink) -> Void) {
        guard let i = links.firstIndex({ $0.handle == handle }) else { return }
        var l = links[i]
        change(&l)
        links[i] = l
    }

    /// Turns on what pairing and classic links need. Call after `initialize()`.
    public mutating func configure(name: StaticString = "SwiftOS") -> DriverStatus {
        guard ready else { return .notReady }
        let classic = info.supportsClassic, le = info.supportsLE
        return withUnsafeTemporaryAllocation(byteCount: 80, alignment: 8) { b -> DriverStatus in
            Bytes.wipe(b)
            let (s, n) = command(HCI.readCommands, into: b)
            if s == .timedOut || s == .fault { return s }
            let c = s == .success ? Bytes.rest(Bytes.frozen(b, n), from: 1) : Bytes.empty
            func has(_ byte: Int, _ bit: UInt8) -> Bool { Bytes.r8(c, byte) & (1 << bit) != 0 }
            let keySize = has(20, 4), forget = has(6, 7), policy = has(5, 4), dataLength = has(34, 0)
            let ext = Bytes.part(b, 0, 16)
            if classic {
                guard info.features & (1 << 51) != 0 else { return .unsupported }
                let r = command(HCI.writeSimplePairing) { $0.u8(1) }
                guard r == .success else { return r }
                info.readsKeySize = keySize
                if forget { _ = command(HCI.deleteStoredKeys) { $0.zeros(6); $0.u8(1) } }
                if policy {
                    // Role switch and sniff let HID devices save power.
                    let bits: UInt16 = (info.features & 0x20 != 0 ? 1 : 0) | (info.features & 0x80 != 0 ? 4 : 0)
                    _ = command(HCI.writeDefaultLinkPolicy) { $0.u16(bits) }
                }
                let mode: UInt8 = info.features & (1 << 48) != 0 ? 2 : 1
                _ = command(HCI.writeInquiryMode) { $0.u8(mode) }
                _ = command(HCI.writeClassOfDevice) { $0.put(0x00010c, 3) }
                _ = command(HCI.writeLocalName) { w in
                    let t = Bytes.view(name), k = min(t.count, 248)
                    w.raw(Bytes.part(t, 0, k)); w.zeros(248 - k)
                }
                if info.features >> 63 != 0 {
                    var page: UInt8 = 2
                    let (r, k) = withUnsafeBytes(of: &page) { command(HCI.readExtendedFeatures, $0, into: ext) }
                    if r == .success && k >= 11 && ext[2] >= 2 && ext[4] & 1 != 0 {
                        info.secureConnections = command(HCI.writeSecureConnections) { $0.u8(1) } == .success
                    }
                }
                if le {
                    let r = command(HCI.writeLEHostSupport) { $0.u8(1); $0.u8(0) }
                    guard r == .success else { return r }
                }
            }
            if le {
                let (r, k) = command(HCI.leReadFeatures, into: ext)
                guard r == .success, k >= 9 else { return r == .success ? .fault : r }
                info.leFeatures = Bytes.r64(Bytes.frozen(ext), 1)
                var mask: UInt64 = 0x1f
                if info.leFeatures & 0x02 != 0 { mask |= 0x20 }
                if info.leFeatures & 0x20 != 0 { mask |= 0x40 }
                let m = command(HCI.leSetEventMask) { $0.u64(mask) }
                guard m == .success else { return m }
                if info.leFeatures & 0x20 != 0 && dataLength {
                    _ = command(HCI.leWriteDefaultDataLength) { $0.u16(251); $0.u16(2120) }
                }
            }
            configured = true
            return .success
        }
    }

    mutating func discoverAll(_ on: Bool) -> DriverStatus {
        var result = DriverStatus.success
        if on {
            peers.removeAll()
            if info.supportsLE {
                result = command(HCI.leSetScanParameters) { w in w.u8(1); w.u16(0x60); w.u16(0x30); w.u8(0); w.u8(0) }
                if result == .success { result = command(HCI.leSetScanEnable) { w in w.u8(1); w.u8(0) } }
                discovering = result == .success
            }
            if info.supportsClassic && !inquiring {
                // General inquiry access code, about ten seconds.
                let s = command(HCI.inquiry) { w in w.put(0x9e8b33, 3); w.u8(8); w.u8(0) }
                inquiring = s == .success
                if !discovering { result = s }
            }
            return result
        }
        if discovering {
            result = command(HCI.leSetScanEnable) { w in w.u8(0); w.u8(0) }
            discovering = false
        }
        if inquiring {
            _ = command(HCI.inquiryCancel)
            inquiring = false
        }
        return result
    }

    public mutating func connectClassic(_ p: BluetoothPeer) -> DriverStatus {
        guard ready else { return .notReady }
        guard info.supportsClassic else { return .unsupported }
        guard !links.isFull else { return .exhausted }
        return command(HCI.createConnection) { w in
            BluetoothAddress.write(p.address, &w)
            w.u16(0xcc18); w.u8(min(p.pageScanMode, 2)); w.u8(0)
            w.u16(p.clockOffset != 0 ? p.clockOffset | 0x8000 : 0); w.u8(1)
        }
    }

    public mutating func cancelConnection(_ p: BluetoothPeer) -> DriverStatus {
        p.lowEnergy ? command(HCI.leCancelConnection).0 : command(HCI.cancelConnection) { BluetoothAddress.write(p.address, &$0) }
    }

    /// Lets bonded classic devices reconnect.
    public mutating func setConnectable(_ on: Bool) -> DriverStatus {
        guard ready else { return .notReady }
        guard info.supportsClassic else { return .unsupported }
        return command(HCI.writeScanEnable) { $0.u8(on ? 2 : 0) }
    }

    public mutating func requestName(_ p: BluetoothPeer) -> DriverStatus {
        command(HCI.remoteName) { w in
            BluetoothAddress.write(p.address, &w); w.u8(min(p.pageScanMode, 2)); w.u8(0)
            w.u16(p.clockOffset != 0 ? p.clockOffset | 0x8000 : 0)
        }
    }

    public mutating func disconnect(_ handle: UInt16, reason: UInt8) -> DriverStatus {
        guard link(handle) != nil else { return .invalidArgument }
        return command(HCI.disconnect) { w in w.u16(handle); w.u8(reason) }
    }

    public mutating func updateConnection(_ handle: UInt16, _ p: BluetoothLEParameters) -> DriverStatus {
        guard let l = link(handle), l.lowEnergy else { return .invalidArgument }
        guard p.isValid else { return .invalidArgument }
        return command(HCI.leUpdateConnection) { p.write(&$0, handle) }
    }

    mutating func startEncryption(_ handle: UInt16, key: BluetoothKey, random: UInt64 = 0, diversifier: UInt16 = 0) -> DriverStatus {
        command(HCI.leStartEncryption) { w in w.u16(handle); w.u64(random); w.u16(diversifier); key.write(&w) }
    }

    mutating func readKeySize(_ handle: UInt16) -> UInt8? {
        var h = handle.littleEndian
        return withUnsafeTemporaryAllocation(byteCount: 8, alignment: 2) { b -> UInt8? in
            let (s, n) = withUnsafeBytes(of: &h) { command(HCI.readKeySize, $0, into: b) }
            return s == .success && n >= 4 ? b[3] : nil
        }
    }

    // MARK: Event routing

    /// From now on events reach the caller through `next(into:)`, in order
    /// with the data around them.
    public mutating func routeEvents(storage: UnsafeMutableRawBufferPointer) {
        routed = storage; routedBytes = 0
    }

    mutating func hold(_ t: HCIPacketType, _ e: UnsafeRawBufferPointer) {
        if t == .event {
            // Credits are needed while other traffic waits.
            if e[0] == 0x13 { handle(e); return }
            if e[0] == 0x0e || e[0] == 0x0f || e[0] == 0xff { return }
        }
        guard routedBytes + 3 + e.count <= routed.count else { dropped += 1; return }
        routed[routedBytes] = t.rawValue
        Bytes.w16(UInt16(e.count), routed, routedBytes + 1)
        Bytes.copy(e, into: routed, at: routedBytes + 3)
        routedBytes += 3 + e.count
    }

    public mutating func next(into out: UnsafeMutableRawBufferPointer) -> BluetoothPacket? {
        var budget = 64
        while budget > 0 {
            budget -= 1
            let t: HCIPacketType, n: Int
            if routedBytes > 0 {
                let q = Bytes.frozen(routed, routedBytes)
                t = HCIPacketType(rawValue: q[0]) ?? .event; n = Int(Bytes.r16(q, 1))
                Bytes.copy(Bytes.part(q, 3, n), into: scratch)
                Bytes.copy(Bytes.rest(q, from: n + 3), into: routed)
                routedBytes -= n + 3
            } else {
                guard let got = transport.receive(into: scratch) else { return nil }
                (t, n) = got
            }
            let b = Bytes.frozen(scratch, n)
            guard HCI.length(t, b) == n else { continue }
            if t == .event {
                handle(b)
                if b[0] == 0x13 || b[0] == 0x0e || b[0] == 0x0f || b[0] == 0xff { continue }
                guard Bytes.copy(b, into: out) else { continue }
                return .event(length: n)
            }
            if t == .acl {
                let h = Bytes.r16(b, 0)
                guard link(h & 0xfff) != nil, Bytes.copy(Bytes.rest(b, from: 4), into: out) else { continue }
                return .data(handle: h & 0xfff, first: (h >> 12) & 3 != 1, length: n - 4)
            }
        }
        return nil
    }

    /// Sends as much of a frame as credits allow, starting at byte `sent`
    /// of header plus payload. Returns the new offset, or nil when the link
    /// or transport failed.
    public mutating func sendPart(_ handle: UInt16, channel: UInt16, _ payload: UnsafeRawBufferPointer, from start: Int) -> Int? {
        guard let l = links.firstIndex({ $0.handle == handle }), payload.count <= 0xffff else { return nil }
        let own = links[l].lowEnergy && info.leCredits > 0
        let mtu = min(Int(own ? info.leBytes : info.aclBytes), scratch.count - 4)
        guard mtu >= 4 else { return nil }
        var sent = start
        while sent < payload.count + 4 && (own ? leCredits : credits) > 0 {
            let n = min(mtu, payload.count + 4 - sent)
            guard fragment(l, channel: channel, payload, from: sent, n) == .success else { return nil }
            sent += n
        }
        return sent
    }
}
