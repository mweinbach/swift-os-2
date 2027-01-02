// The single station connection: joining, management frames, keys, and
// leaving.

/// Capabilities read from an access point's elements.
struct QCAWirelessOffer {
    static let rates: [12 of UInt8] = [2, 4, 11, 22, 12, 18, 24, 36, 48, 72, 96, 108]
    var rates: UInt16 = 0
    var qos = false
    var ht = false
    var htCaps: UInt16 = 0
    var ampdu: UInt8 = 0
    var mcs: UInt16 = 0
    var dtim: UInt8 = 0

    init() {}

    init(_ ies: UnsafeRawBufferPointer, low: Bool) {
        var me = QCAWirelessOffer()
        IEEE80211.elements(ies) { id, d in
            switch id {
            case 1, 50:
                var i = 0
                while i < d.count {
                    var k = low ? 0 : 4
                    while k < 12 { if Self.rates[k] == d[i] & 0x7f { me.rates |= 1 << UInt16(k) }; k += 1 }
                    i += 1
                }
            case 5: if d.count >= 2 { me.dtim = d[1] }
            case 45:
                if d.count >= 26 { me.ht = true; me.htCaps = Bytes.r16(d, 0); me.ampdu = d[2]; me.mcs = Bytes.r16(d, 3) }
            case 221:
                if d.count >= 7 && Bytes.r32be(d, 0) == 0x0050_f202 { me.qos = true }
            default: break
            }
        }
        self = me
    }
}

struct QCAWirelessConnection {
    var bssid: UInt64 = 0
    var channel = QCAWirelessChannel(mhz: 0, dBm: 0)
    var offer = QCAWirelessOffer()
    var interval: UInt16 = 100
    var listen: UInt16 = 10
    var asked = false, askedQoS = false, askedHT = false
    var peer = false, mapped = false, queues = false, started = false, up = false
    var authorized = false, lost = false
    var peerID: UInt32 = 0
    var search: UInt32 = 0
    /// Hardware cipher codes; 7 is none.
    var cipher: UInt32 = 7
    var groupCipher: UInt32 = 7
    var groupKeys = BitSet64()
    var groupKey = 0
    var keyIndex: UInt8 = 0
    var managementCounter: UInt64 = 0
    var sequence: UInt16 = 0

    static func code(_ c: WirelessCipher) -> UInt32 {
        switch c {
        case .ccmp128: return 6
        case .gcmp128: return 9
        case .gcmp256: return 10
        case .bipCMAC128: return 7
        }
    }
    static func mic(_ code: UInt32) -> Int { code == 6 ? 8 : 16 }
}

extension QCAWirelessCore {
    mutating func forget() {
        link = QCAWirelessConnection()
        Bytes.zero(UnsafeMutableRawBufferPointer(counters))
    }

    mutating func peerRecord(_ id: UInt32, _ tag: UInt16, _ n: Int) -> UnsafeMutableRawBufferPointer {
        command.begin(id)
        let r = command.record(tag, n)
        QCAWirelessCommand.put(link.bssid, r, 4)
        return r
    }

    mutating func peerParam(_ id: UInt32, _ v: UInt32) -> DriverStatus {
        let r = peerRecord(0x6004, 100, 20)
        Bytes.w32(id, r, 12); Bytes.w32(v, r, 16)
        return sendControl()
    }

    // MARK: Joining

    mutating func prepareJoin(_ n: WirelessNetwork, _ beacon: UnsafeRawBufferPointer) -> DriverStatus {
        guard running, !dead else { return .notReady }
        guard link.bssid == 0 else { return .busy }
        guard LinkAddress.isUnicast(n.bssid), let h = IEEE80211Header(beacon), h.type == 0,
              h.subtype == 8 || h.subtype == 5, beacon.count >= h.length + 12 else { return .invalidArgument }
        guard let at = channels.firstIndex({ $0.mhz == n.frequencyMHz }) else { return .unsupported }
        if scanning { stopScan(); emit(.scanDone) }
        forget()
        link.bssid = n.bssid
        link.channel = channels[at]
        link.offer = QCAWirelessOffer(Bytes.rest(beacon, from: h.length + 12), low: link.channel.isLow)
        let interval = Bytes.r16(beacon, h.length + 8)
        if interval > 0 { link.interval = interval }
        let s = join()
        if s != .success { let code = diag.code; _ = leave(); diag.code = code }
        return s
    }

    mutating func join() -> DriverStatus {
        _ = peerRecord(0x6001, 97, 28)
        command.w.u32(WMIMessage.header(18, 8))
        command.record(981, 4)
        expect(.mapped)
        var s = sendControl()
        guard s == .success else { return s }
        link.peer = true
        s = waitFor(.mapped)
        if s == .success { s = peerParam(19, 3) }
        if s == .success { s = createQueues() }
        guard s == .success else { return s }

        command.begin(0x5003)
        let r = command.record(88, 112)
        Bytes.w32(UInt32(link.interval), r, 8)
        Bytes.w32(UInt32(max(link.offer.dtim, 1)), r, 12)
        Bytes.w32(8, r, 16)
        Bytes.w32(radio.tx, r, 72); Bytes.w32(radio.rx, r, 76)
        Bytes.w32(1, r, 96); Bytes.w32(0xffff_ffff, r, 108)
        // The interface always starts in the widest generation the radio
        // has; the peer's own mode narrows what is used.
        let low = link.channel.isLow
        putChannel(link.channel, mode: has(289) ? (low ? 31 : 24) : (low ? 21 : 16), list: false)
        command.record(18, 0)
        s = transact(.started)
        if s == .success || s == .timedOut { link.started = true }
        return s
    }

    // MARK: Management frames

    /// Capabilities this station offers on the current channel.
    var offeredHT: UInt16 {
        let own = radio.ht(link.channel.isLow)
        var c: UInt16 = 0x000c // no spatial multiplexing power save
        if own & 0x1000 != 0 { c |= 0x0001 }
        if own & 0x2 != 0 { c |= 0x0020 }
        if own & 0x8 != 0 && radio.tx > 1 { c |= 0x0080 }
        if own & 0x30 != 0 { c |= 0x0100 }
        return c
    }
    var streams: Int { Int(min(max(radio.rx, 1), 2)) }
    var canHT: Bool { options.allowHT && radio.ht(link.channel.isLow) & 1 != 0 }

    mutating func sendManagement(_ f: UnsafeRawBufferPointer) -> DriverStatus {
        guard running, !dead, link.started else { return .notReady }
        guard let h = IEEE80211Header(f), h.type == 0, f.count <= 1900 else { return .invalidArgument }
        if h.isProtected && link.cipher == 7 { return .notReady }
        if managementBusy.count >= L.managementBuffers {
            _ = until(min(options.timeout, 500_000)) { $0.pump(); return $0.dead || $0.managementBusy.count < L.managementBuffers }
        }
        guard let i = managementBusy.claim(below: L.managementBuffers),
              let buf = managementMemory.slice(i * 2048, 2048) else { return .busy }
        var w = ByteWriter(buf.cpu)
        w.raw(Bytes.part(f, 0, h.length))
        let body = Bytes.rest(f, from: h.length)
        if h.isProtected {
            // Firmware encrypts in place and expects room around the body.
            link.managementCounter += 1
            let pn = link.managementCounter
            w.u16(UInt16(truncatingIfNeeded: pn)); w.u8(0); w.u8(0x20 | link.keyIndex << 6)
            w.u32(UInt32(truncatingIfNeeded: pn >> 16))
            w.raw(body)
            w.zeros(QCAWirelessConnection.mic(link.cipher))
        } else if (h.subtype == 0 || h.subtype == 2) && body.count >= (h.subtype == 0 ? 4 : 10) {
            let fixed = h.subtype == 0 ? 4 : 10
            let ies = Bytes.rest(body, from: fixed)
            let asked = QCAWirelessOffer(ies, low: link.channel.isLow)
            let qos = link.offer.qos, ht = qos && link.offer.ht && canHT
            link.listen = max(Bytes.r16(body, 2), 1)
            link.asked = true
            link.askedQoS = asked.qos || qos
            link.askedHT = asked.ht || ht
            w.raw(Bytes.part(body, 0, fixed))
            var added = asked.ht || !ht
            IEEE80211.elements(ies) { id, d in
                // Capabilities belong ahead of extended elements.
                if !added && (id == 127 || id == 221 || id == 244 || id == 255) { putHT(&w); added = true }
                w.u8(id); w.u8(UInt8(d.count)); w.raw(d)
            }
            if !added { putHT(&w) }
            if qos && !asked.qos { w.u16(0x07dd); w.u32(0x02f2_5000); w.u16(0x0100); w.u8(0) }
        } else { w.raw(body) }
        guard let n = w.result, let used = buf.slice(0, n) else { managementBusy.remove(i); return .invalidArgument }
        dma.pointee.syncForDevice(used)
        command.begin(0x7008)
        let r = command.record(422, 32)
        let inline = min(n, 64)
        Bytes.w32(UInt32(i), r, 4)
        Bytes.w64(buf.device, r, 12)
        Bytes.w32(UInt32(n), r, 20); Bytes.w32(UInt32(inline), r, 24)
        command.bytes(Bytes.part(w.written, 0, inline))
        let s = sendControl()
        if s == .success { diag.managementSent &+= 1 } else { managementBusy.remove(i) }
        return s
    }

    func putHT(_ w: inout ByteWriter) {
        w.u8(45); w.u8(26); w.u16(offeredHT)
        w.u8(3 | UInt8((radio.ht(link.channel.isLow) >> 8) & 7) << 2)
        w.u16(streams > 1 ? 0xffff : 0xff)
        w.zeros(10); w.u8(1); w.zeros(10)
    }

    mutating func receiveManagement(_ frame: UnsafeRawBufferPointer, _ mhz: UInt16, _ dBm: Int8) {
        guard let h = IEEE80211Header(frame), h.type == 0 else { return }
        var head = frame, tail = Bytes.empty
        if h.isProtected && (h.address1 >> 40) & 1 == 0 {
            let mic = QCAWirelessConnection.mic(link.cipher)
            guard link.cipher != 7, frame.count >= h.length + 8 + mic else { diag.dropped &+= 1; return }
            let c = Bytes.rest(frame, from: h.length)
            if c[2] == 0 && c[3] & 0x3f == 0x20 {
                let pn = UInt64(Bytes.r16(c, 0)) | UInt64(Bytes.r32(c, 4)) << 16
                guard pn > counters[85] else { diag.replayed &+= 1; return }
                counters[85] = pn
                head = Bytes.part(frame, 0, h.length)
                tail = Bytes.part(c, 8, c.count - 8 - mic)
            }
        }
        let n = head.count + tail.count
        // Keep a few entries for control events.
        guard events.count < events.capacity - 4, n <= eventMemory.count - eventUsed else { diag.overflowed &+= 1; return }
        let at = (eventHead + eventUsed) % eventMemory.count
        Bytes.ringWrite(head, into: eventMemory, at: at)
        Bytes.ringWrite(tail, into: eventMemory, at: (at + head.count) % eventMemory.count)
        eventUsed += n
        diag.managementReceived &+= 1
        emit(.management(length: n, frequencyMHz: mhz, signalDBm: dBm))
    }

    // MARK: Association

    mutating func associated(_ a: WirelessAssociation, _ response: UnsafeRawBufferPointer) -> DriverStatus {
        guard running, !dead, link.started else { return .notReady }
        guard !link.up else { return .busy }
        guard a.bssid == link.bssid, a.associationID & 0x3fff != 0, let h = IEEE80211Header(response), h.type == 0,
              h.subtype == 1 || h.subtype == 3, response.count >= h.length + 6 else { return .invalidArgument }
        let low = link.channel.isLow
        var o = QCAWirelessOffer(Bytes.rest(response, from: h.length + 6), low: low)
        if o.rates == 0 { o.rates = link.offer.rates }
        if o.rates == 0 { o.rates = low ? 0x000f : 0x0070 }
        let qos = o.qos || link.offer.qos
        let ht = qos && o.ht && canHT && (link.askedHT || !link.asked)

        var flags: UInt32 = a.protected ? 4 : 1
        if a.managementProtection { flags |= 0x800_0000 }
        if qos { flags |= 2 }
        var mode: UInt32 = low ? (o.rates & 0xff0 != 0 ? 1 : 2) : 0
        var rateCaps: UInt32 = 0, nss: UInt32 = 1, smps: UInt32 = 0
        var legacy = [12 of UInt8](repeating: 0), fast = [16 of UInt8](repeating: 0)
        var nLegacy = 0, nFast = 0, i = 0
        while i < 12 {
            if o.rates & (1 << UInt16(i)) != 0 { legacy[nLegacy] = QCAWirelessOffer.rates[i] | (i < 4 ? 0x80 : 0); nLegacy += 1 }
            i += 1
        }
        command.begin(0x6005)
        let r = command.record(101, 244)
        QCAWirelessCommand.put(link.bssid, r, 0)
        Bytes.w32(1, r, 12)
        Bytes.w32(UInt32(a.associationID & 0x3fff), r, 16)
        Bytes.w32(UInt32(a.capabilities), r, 24)
        Bytes.w32(UInt32(link.listen), r, 28)
        if ht {
            let own = radio.ht(low)
            // Keep only what both ends do at 20 MHz.
            var caps = o.htCaps & 0x1c0c
            if own & 0x2000 != 0 || own & 0x40 != 0 { caps |= o.htCaps & 0x1 }
            if own & 0x2 != 0 { caps |= o.htCaps & 0x20 }
            if own & 0x30 != 0 { caps |= o.htCaps & 0x80 }
            if own & 0x8 != 0 && radio.tx > 1 && o.htCaps & 0x300 != 0 { caps |= 0x100 }
            flags |= 0x1000; rateCaps = 8; mode = low ? 5 : 4
            if caps & 0x1 != 0 { flags |= 0x1_0000 }
            if caps & 0x20 != 0 { rateCaps |= 4 }
            if caps & 0x80 != 0 { rateCaps |= 0x20; flags |= 0x8000 }
            if caps & 0x300 != 0 { rateCaps |= 0x40; flags |= 0x8000 }
            switch (caps >> 2) & 3 {
            case 0: flags |= 0x4_0000; smps = 1
            case 1: flags |= 0x2_0000; smps = 2
            case 3: flags |= 0x20_0000
            default: break
            }
            var mcs = o.mcs & (radio.tx > 1 ? 0xffff : 0xff)
            if mcs == 0 { mcs = 0xff }
            if mcs >> 8 != 0 { rateCaps |= 1; nss = 2 }
            i = 0
            while i < 16 { if mcs & (1 << UInt16(i)) != 0 { fast[nFast] = UInt8(i); nFast += 1 }; i += 1 }
            let density = Int((o.ampdu >> 2) & 7)
            Bytes.w32(UInt32(caps), r, 32)
            Bytes.w32((UInt32(1) << UInt32(13 + (o.ampdu & 3))) - 1, r, 36)
            Bytes.w32(density < 4 ? 1 : 2 << UInt32(density - 4), r, 40)
        }
        Bytes.w32(flags, r, 20); Bytes.w32(rateCaps, r, 44); Bytes.w32(nss, r, 48); Bytes.w32(mode, r, 56)
        Bytes.w32(UInt32(nLegacy), r, 68); Bytes.w32(UInt32(nFast), r, 72)
        withUnsafeBytes(of: legacy) { command.bytes(Bytes.part($0, 0, nLegacy)) }
        withUnsafeBytes(of: fast) { command.bytes(Bytes.part($0, 0, nFast)) }
        command.record(102, 20)
        i = 0
        while i < 9 { command.record(18, 0); i += 1 }
        var s = transact(.associated)
        if s == .success && ht { s = peerParam(1, smps) }
        guard s == .success else { return s }

        command.begin(0x5005)
        let up = command.record(92, 32)
        Bytes.w32(UInt32(a.associationID & 0x3fff), up, 4)
        QCAWirelessCommand.put(link.bssid, up, 8)
        s = sendControl()
        guard s == .success else { return s }
        link.up = true
        s = param(71, 3)
        if s == .success { s = param(3, UInt32(a.beaconInterval > 0 ? a.beaconInterval : link.interval)) }
        if s == .success { s = param(13, UInt32(max(a.dtimPeriod, 1))) }
        if s == .success { s = param(7, !low || a.capabilities & 0x400 != 0 ? 2 : 1) }
        if s == .success { s = param(8, !low || a.capabilities & 0x20 != 0 ? 2 : 1) }
        return s
    }

    // MARK: Keys

    mutating func installKey(_ index: UInt8, _ cipher: WirelessCipher, _ pairwise: Bool,
                             _ key: UnsafeRawBufferPointer, _ counter: UInt64) -> DriverStatus {
        guard running, !dead, link.up else { return .notReady }
        let integrity = cipher == .bipCMAC128
        guard key.count == (cipher == .gcmp256 ? 32 : 16), counter >> 48 == 0,
              integrity ? !pairwise && (index == 4 || index == 5) : index < 4 else { return .invalidArgument }
        // Firmware refuses a group key ahead of the pairwise one.
        guard pairwise || link.cipher != 7 else { return .notReady }
        // The last handshake message must leave in the clear.
        if pairwise && !transmitBusy.isEmpty {
            _ = until(min(options.timeout, 200_000)) { $0.pump(); return $0.dead || $0.transmitBusy.isEmpty }
        }
        let r = peerRecord(0x5009, 96, 100)
        Bytes.w32(UInt32(index), r, 12)
        Bytes.w32(pairwise ? 0 : 1, r, 16)
        Bytes.w32(integrity ? 7 : cipher == .ccmp128 ? 4 : 9, r, 20)
        Bytes.w64(counter, r, 24)
        Bytes.w32(UInt32(key.count), r, 80)
        command.bytes(key)
        let s = transact(.keyed)
        Bytes.wipe(command.storage)
        guard s == .success else { return s }
        if integrity { return .success }
        let base = pairwise ? 0 : 17 * (Int(index) + 1)
        var i = 0
        while i < 17 { counters[base + i] = counter; i += 1 }
        if pairwise {
            link.cipher = QCAWirelessConnection.code(cipher); link.keyIndex = index
            counters[85] = counter
            // Replay checks in software cover for a silent reorder engine.
            let g = guardQueues()
            return g == .timedOut ? .success : g
        }
        link.groupCipher = QCAWirelessConnection.code(cipher)
        link.groupKeys.insert(Int(index)); link.groupKey = Int(index)
        return .success
    }

    mutating func authorize() -> DriverStatus {
        guard running, !dead, link.up else { return .notReady }
        let s = peerParam(3, 1)
        if s == .success { link.authorized = true }
        return s
    }

    // MARK: Leaving

    mutating func leave() -> DriverStatus {
        guard running, !dead else { return .notReady }
        guard link.bssid != 0 else { return .success }
        // Let a parting deauthentication reach the air.
        if !managementBusy.isEmpty {
            _ = until(min(options.timeout, 200_000)) { $0.pump(); return $0.dead || $0.managementBusy.isEmpty }
        }
        var worst = DriverStatus.success
        func note(_ s: DriverStatus) { if worst == .success { worst = s } }
        if link.up { link.up = false; note(simple(0x5007, 94)) }
        if link.started {
            command.begin(0x5006); command.words(93, 0)
            note(transact(.stopped))
        }
        if link.queues { note(dropQueues()) }
        if link.peer {
            _ = peerRecord(0x6002, 98, 12)
            expect(.unmapped); expect(.peerGone)
            var s = sendControl()
            if s == .success && link.mapped { s = waitFor(.unmapped) }
            if s == .success { s = waitFor(.peerGone) }
            note(s)
        }
        discardData()
        forget()
        return worst
    }
}
