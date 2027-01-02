// Control conversation with WCN7850 firmware: transport setup, capability
// exchange, channel rules, and scanning.

/// Builds one control command out of tagged, zero-filled records.
struct QCAWirelessCommand {
    let storage: UnsafeMutableRawBufferPointer
    var w: ByteWriter
    var open = 0

    init(_ s: UnsafeMutableRawBufferPointer) { storage = s; w = ByteWriter(s) }

    mutating func begin(_ id: UInt32) { w = ByteWriter(storage); w.u32(id) }

    /// Appends a record and returns its body for filling in.
    @discardableResult
    mutating func record(_ tag: UInt16, _ n: Int) -> UnsafeMutableRawBufferPointer {
        w.u32(WMIMessage.header(tag, n))
        let at = w.count
        w.zeros(n)
        return w.ok ? Bytes.part(storage, at, n) : Bytes.emptyMutable
    }

    mutating func words(_ tag: UInt16, _ a: UInt32, _ b: UInt32? = nil, _ c: UInt32? = nil) {
        let r = record(tag, c != nil ? 12 : b != nil ? 8 : 4)
        Bytes.w32(a, r, 0)
        if let b { Bytes.w32(b, r, 4) }
        if let c { Bytes.w32(c, r, 8) }
    }

    mutating func bytes(_ b: UnsafeRawBufferPointer) {
        let r = record(17, Bytes.alignUp(b.count, 4))
        _ = Bytes.move(b, into: r)
    }

    static func put(_ a: UInt64, _ r: UnsafeMutableRawBufferPointer, _ o: Int) {
        var w = ByteWriter(Bytes.part(r, o, 6))
        LinkAddress.write(a, &w)
    }
}

/// Walks tagged records.
struct QCAWirelessRecords {
    let b: UnsafeRawBufferPointer
    var o = 0
    init(_ b: UnsafeRawBufferPointer) { self.b = b }
    mutating func next() -> (tag: UInt16, body: UnsafeRawBufferPointer)? {
        guard b.count - o >= 4 else { return nil }
        let n = Int(Bytes.r16(b, o))
        guard n <= b.count - o - 4 else { return nil }
        defer { o += 4 + n }
        return (Bytes.r16(b, o + 2), Bytes.part(b, o + 4, n))
    }
}

/// Completions the driver waits for.
enum QCAWirelessSignal: Int {
    case services, extended, extended2, ready, version, cumac, rules, scanned, started, stopped, deleted
    case mapped, unmapped, associated, peerGone, keyed
}

struct QCAWirelessEvent { var event: WirelessLinkEvent }

struct QCAWirelessChannel {
    var mhz: UInt16
    var dBm: UInt8
    var gain: UInt8 = 0
    var passive = false
    var radar = false
    var isLow: Bool { mhz < 3000 }
}

/// What firmware says the radio can do.
struct QCAWirelessRadio {
    var chains: UInt32 = 1
    var txMask: UInt32 = 0, rxMask: UInt32 = 0
    var htLow: UInt32 = 0, htHigh: UInt32 = 0
    var bands: UInt32 = 3
    var maxDBm: UInt32 = 30
    var metadata: UInt32 = 0
    var lowLimit: UInt32 = 0, lowTop: UInt32 = 0, highLimit: UInt32 = 0, highTop: UInt32 = 0
    var mode: UInt32?
    /// One nibble pair (mode, bands) per capability record seen.
    var offered: UInt64 = 0
    var offers = 0
    var lowRules: UInt32 = 0, highRules: UInt32 = 0, otherRules: UInt32 = 0

    /// Modes that run both bands at once rank highest.
    static func rank(_ mode: UInt32) -> Int {
        switch mode {
        case 4: return 6
        case 1: return 5
        case 5: return 4
        case 3: return 3
        case 2: return 2
        case 0: return 1
        default: return 0
        }
    }

    var tx: UInt32 { UInt32(max(txMask.nonzeroBitCount, 1)) }
    var rx: UInt32 { UInt32(max(rxMask.nonzeroBitCount, 1)) }
    func ht(_ low: Bool) -> UInt32 { low ? htLow : htHigh }
    func covers(_ mhz: UInt16) -> Bool {
        let f = UInt32(mhz)
        if f < 3000 { return bands & 1 != 0 && (lowTop == 0 || (f >= lowLimit && f <= lowTop)) }
        return bands & 2 != 0 && (highTop == 0 || (f >= highLimit && f <= highTop))
    }
}

enum QCAWirelessTables {
    static let resources: [72 of UInt32] = [
        4, 16, 3, 3, 2, 32, 16, 0, 0, 100, 100, 100, 40, 1, 4, 3, 3, 8, 0, 0, 0, 0x400, 0, 0,
        0, 0, 0, 2, 0x400, 10, 1, 8, 2, 32, 22, 0, 0, 0, 0, 0, 0, 0, 0, 0x40020, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x40200, 0, 0, 0, 0,
    ]

    static var channelCount: Int { 42 }
    /// The 20 MHz channels of the 2.4 and 5 GHz bands.
    static func channel(_ i: Int) -> UInt16 {
        if i < 13 { return UInt16(2412 + 5 * i) }
        if i == 13 { return 2484 }
        if i < 22 { return UInt16(5180 + 20 * (i - 14)) }
        if i < 34 { return UInt16(5500 + 20 * (i - 22)) }
        return UInt16(5745 + 20 * (i - 34))
    }
}

extension QCAWirelessCore {
    // MARK: Transport

    mutating func receiveTransport(_ b: UnsafeRawBufferPointer) {
        guard let f = HTCFrame(b) else { diag.malformed &+= 1; return }
        let end = controlEnd
        var back = 0
        f.forEachCredit { e, n in if e == end && end != 0 { back += Int(n) } }
        credits = min(credits + back, creditLimit)
        guard f.payload.count > 0 else { return }
        if f.endpoint == 0 {
            reply = Bytes.r64(f.payload, 0)
            if f.payload.count < 8 { reply = UInt64(Bytes.r32(f.payload, 0)) }
            replied = true
        } else if f.endpoint == controlEnd {
            if let m = WMIMessage(f.payload) { receiveControl(m) } else { diag.malformed &+= 1 }
        } else if f.endpoint == dataEnd {
            receiveDataControl(f.payload)
        }
    }

    mutating func awaitReply() -> Bool {
        until { $0.pump(); return $0.replied || $0.dead } && !dead
    }

    mutating func connect(_ service: UInt16, credits c: UInt8?) -> (endpoint: UInt8, limit: Int)? {
        replied = false
        guard let n = HTCFrame.connect(service, credits: c, into: scratch),
              sendEngine(L.setup, endpoint: 0, sequence: setupSeq, credit: false, Bytes.frozen(scratch, n)) == .success
        else { return nil }
        setupSeq &+= 1
        guard awaitReply() else { return nil }
        var r = reply.littleEndian
        return withUnsafeBytes(of: &r) { b in
            guard let a = HTCFrame.connected(b), a.service == service, a.endpoint != 0, a.limit > 0 else {
                diag.code = Bytes.r32(b, 4); return nil
            }
            return (a.endpoint, Int(a.limit))
        }
    }

    mutating func sendControl() -> DriverStatus {
        guard !dead else { return .fault }
        guard command.w.ok, command.w.count <= controlLimit else { return .invalidArgument }
        let body = command.w.written
        let cost = (body.count + 8 + creditSize - 1) / creditSize
        guard cost <= creditLimit else { return .invalidArgument }
        if credits < cost || !rings[L.controlOut].hasRoom {
            _ = until { $0.pump(); return $0.dead || ($0.credits >= cost && $0.rings[L.controlOut].hasRoom) }
            if dead { return .fault }
            guard credits >= cost, rings[L.controlOut].hasRoom else {
                fail(.timedOut, 0x4300_0000 | Bytes.r32(body, 0)); return .timedOut
            }
        }
        let s = sendEngine(L.controlOut, endpoint: controlEnd, sequence: controlSeq, credit: true, body)
        if s == .success { credits -= cost; controlSeq &+= 1; diag.lastCommand = Bytes.r32(body, 0) }
        return s
    }

    mutating func simple(_ id: UInt32, _ tag: UInt16, _ a: UInt32 = 0, _ b: UInt32? = nil, _ c: UInt32? = nil) -> DriverStatus {
        command.begin(id); command.words(tag, a, b, c)
        return sendControl()
    }
    mutating func radioParam(_ id: UInt32, _ v: UInt32) -> DriverStatus { simple(0x4003, 82, 0, id, v) }
    mutating func param(_ id: UInt32, _ v: UInt32) -> DriverStatus { simple(0x5008, 95, 0, id, v) }

    mutating func signal(_ s: QCAWirelessSignal, _ v: UInt32 = 0) { seen.insert(s.rawValue); results[s.rawValue] = v }
    mutating func expect(_ s: QCAWirelessSignal) { seen.remove(s.rawValue) }

    mutating func waitFor(_ s: QCAWirelessSignal, _ limit: UInt64? = nil) -> DriverStatus {
        let ok = until(limit) { $0.pump(); return $0.seen.contains(s.rawValue) || $0.dead }
        if dead { return diag.status }
        if !ok { diag.code = 0x5700_0000 | UInt32(s.rawValue); return .timedOut }
        seen.remove(s.rawValue)
        result = results[s.rawValue]
        return .success
    }

    /// Sends the built command and waits for a completion with status zero.
    mutating func transact(_ s: QCAWirelessSignal) -> DriverStatus {
        expect(s)
        var r = sendControl()
        if r == .success { r = waitFor(s) }
        if r == .success && result != 0 { diag.code = result; return .fault }
        return r
    }

    func has(_ service: Int) -> Bool {
        service / 32 < services.count && services[service / 32] & (1 << UInt32(service % 32)) != 0
    }

    // MARK: Start-up

    mutating func startControl() -> DriverStatus {
        dataTaken = 0; controlTaken = 0; credits = 0; creditLimit = 0; creditSize = 1
        controlEnd = 0; dataEnd = 0; replied = false; seen = BitSet64()
        radio = QCAWirelessRadio(); channels.removeAll(); channelsStale = false
        Bytes.zero(UnsafeMutableRawBufferPointer(services))
        Bytes.zero(devicePointers.cpu); Bytes.zero(hostPointers.cpu)
        dma.pointee.syncForDevice(devicePointers); dma.pointee.syncForDevice(hostPointers)

        enter(.transport)
        startEngines()
        startDataPath()
        postEngineBuffers()
        guard awaitReply() else { return dead ? diag.status : .timedOut }
        var r = reply.littleEndian
        let offer = withUnsafeBytes(of: &r) { HTCFrame.ready($0) }
        guard let offer, offer.credits > 0 else { diag.code = UInt32(truncatingIfNeeded: reply >> 16); return .fault }
        creditSize = Int(offer.size); creditLimit = min(Int(offer.credits), 255)

        enter(.connect)
        guard let d = connect(HTCFrame.dataService, credits: nil) else { return dead ? diag.status : diag.code != 0 ? .fault : .timedOut }
        dataEnd = d.endpoint
        guard let c = connect(HTCFrame.controlService, credits: UInt8(creditLimit)) else { return dead ? diag.status : diag.code != 0 ? .fault : .timedOut }
        controlEnd = c.endpoint; credits = creditLimit
        controlLimit = min(c.limit, 2040, creditSize * creditLimit - 8)
        let n = HTCFrame.complete(into: scratch) ?? 0
        var s = sendEngine(L.setup, endpoint: 0, sequence: setupSeq, credit: false, Bytes.frozen(scratch, n))
        guard s == .success else { return s }

        enter(.services)
        s = waitFor(.services)
        if s == .success && has(77) {
            s = waitFor(.extended)
            if s == .success && has(220) { s = waitFor(.extended2) }
        }
        guard s == .success else { return s }
        let all = (UInt32(1) << radio.chains) - 1
        if radio.txMask == 0 { radio.txMask = all }
        if radio.rxMask == 0 { radio.rxMask = all }

        enter(.initialize)
        startReceiveRings()
        command.begin(1)
        command.record(74, 28)
        let cfg = command.record(75, 288)
        var i = 0
        while i < 72 { Bytes.w32(QCAWirelessTables.resources[i], cfg, i * 4); i += 1 }
        Bytes.w32(all, cfg, 28); Bytes.w32(all, cfg, 32)
        var flags2 = QCAWirelessTables.resources[67] | (has(365) ? 2 : radio.metadata) << 4
        if has(421) { flags2 |= 0x40_0000 }
        Bytes.w32(flags2, cfg, 268)
        Bytes.w32((has(281) ? 0x10 : 0) | (has(520) ? 0x800_0000 : 0), cfg, 272)
        command.record(18, 0)
        expect(.ready)
        s = sendControl()
        guard s == .success else { return s }

        enter(.ready)
        s = waitFor(.ready)
        guard s == .success else { return s }
        guard result == 0 else { diag.code = result; return .fault }
        s = simple(0x401e, 515, 0, 1, 0)
        guard s == .success else { return s }

        enter(.dataVersion)
        s = sendDataControl(0, 0x2_0405)
        if s == .success { s = waitFor(.version) }
        guard s == .success else { return s }
        guard (dataVersion >> 16) & 0xff == 3 else { diag.code = dataVersion; return .unsupported }

        enter(.dataRings)
        s = startFirmwareRings()
        guard s == .success else { return s }
        if has(520) {
            command.begin(0x405d); command.words(1402, 0, 0)
            s = transact(.cumac)
            guard s == .success else { return s }
        }

        enter(.radio)
        // Firmware normally announces its rules right after it is ready.
        if has(281) && channels.count == 0 { _ = waitFor(.rules, min(options.timeout, 2_000_000)) }
        if dead { return diag.status }
        if channels.count == 0 { worldChannels() }
        let steps: [10 of UInt32] = [34, 1, 10, 1, 35, 0, 0, 0, 143, 1]
        i = 0
        while i < 10 && s == .success {
            s = steps[i] == 0 ? simple(0xa005, 592) : radioParam(steps[i], steps[i + 1])
            i += 2
        }
        if s == .success { s = radioParam(1, radio.txMask) }
        if s == .success { s = radioParam(2, radio.rxMask) }
        if s == .success { s = sendChannels() }
        guard s == .success else { return s }

        enter(.interface)
        s = createInterface()
        guard s == .success else { return s }
        if wantedCountry != 0 { _ = requestCountry(wantedCountry) }
        return dead ? diag.status : .success
    }

    mutating func createInterface() -> DriverStatus {
        command.begin(0x5001)
        let r = command.record(86, 44)
        Bytes.w32(2, r, 4)
        QCAWirelessCommand.put(address, r, 12)
        Bytes.w32(2, r, 20); Bytes.w32(1, r, 28); Bytes.w32(1, r, 36)
        command.w.u32(WMIMessage.header(18, 32))
        command.words(411, 0, radio.bands & 1 != 0 ? radio.tx : 0, radio.bands & 1 != 0 ? radio.rx : 0)
        command.words(411, 1, radio.bands & 2 != 0 ? radio.tx : 0, radio.bands & 2 != 0 ? radio.rx : 0)
        var s = sendControl()
        // Native 802.11 framing both ways.
        if s == .success { s = param(48, 1) }
        if s == .success { s = param(91, 1) }
        if s == .success { s = param(34, radio.tx) }
        if s == .success { s = simple(0x9002, 109, 0, 0, 0) }
        if s == .success { s = simple(0x9002, 109, 0, 1, 1) }
        if s == .success { s = simple(0x9002, 109, 0, 2, 0) }
        if s == .success { s = simple(0x9001, 108, 0, 0) }
        if s == .success { s = param(1, 0xffff_ffff) }
        return s
    }

    // MARK: Events

    mutating func receiveControl(_ m: WMIMessage) {
        diag.lastEvent = m.id
        func f(_ tag: UInt16, _ n: Int) -> UnsafeRawBufferPointer? {
            guard let b = m.field(tag), b.count >= n else { return nil }
            return b
        }
        switch m.id {
        case 1:
            guard let b = f(32, 60) else { break }
            radio.chains = min(max(Bytes.r32(b, 36), 1), 8)
            radio.htLow = Bytes.r32(b, 40); radio.htHigh = radio.htLow
            if Bytes.r32(b, 56) > 0 { radio.maxDBm = min(Bytes.r32(b, 56), 60) }
            if let map = m.field(16) {
                var i = 0
                while i < 32 && i * 4 + 4 <= map.count {
                    services[i / 8] |= (Bytes.r32(map, i * 4) & 0xf) << UInt32((i % 8) * 4); i += 1
                }
            }
            signal(.services); return
        case 3:
            guard let b = f(559, 20) else { break }
            var i = 0
            while i < 4 { services[4 + i] = Bytes.r32(b, 4 + i * 4); i += 1 }
            if let map = m.field(16) {
                i = 0
                while 8 + i < services.count && i * 4 + 4 <= map.count { services[8 + i] = Bytes.r32(map, i * 4); i += 1 }
            }
            return
        case 0x4009:
            var outer = QCAWirelessRecords(m.body)
            while let t = outer.next() {
                guard t.tag == 18 else { continue }
                var inner = QCAWirelessRecords(t.body)
                while let e = inner.next() { learn(e.tag, e.body) }
            }
            signal(.extended); return
        case 0x4022:
            if let b = m.field(820) { radio.metadata = Bytes.r32(b, 28) & 3 }
            signal(.extended2); return
        case 2:
            guard let b = f(35, 36) else { break }
            let a = LinkAddress.read(b, 24)
            if options.address == 0 && LinkAddress.isUnicast(a) { address = a }
            signal(.ready, Bytes.r32(b, 32)); return
        case 0x4038:
            guard let b = f(1403, 8) else { break }
            signal(.cumac, Bytes.r32(b, 4)); return
        case 0x3a003:
            guard let b = f(938, 56) else { break }
            learnRules(b, m.field(18) ?? Bytes.empty); return
        case 0x3001:
            guard let b = f(36, 24) else { break }
            let kind = Bytes.r32(b, 0)
            if kind == 2 || kind == 0x10 || kind == 0x40, Bytes.r32(b, 16) == scanID || kind == 0x40 {
                seen.insert(QCAWirelessSignal.scanned.rawValue)
                if scanning { scanning = false; diag.scanReason = Bytes.r32(b, 4); emit(.scanDone) }
            }
            return
        case 0x7001:
            guard let h = f(44, 68), let d = m.field(17) else { break }
            let n = Int(Bytes.r32(h, 16))
            guard n >= 24, n <= d.count else { break }
            if Bytes.r32(h, 20) & 0x39 != 0 { diag.dropped &+= 1; return }
            var mhz = Bytes.r32(h, 64)
            let ch = Bytes.r32(h, 0)
            if mhz == 0 && ch > 0 && ch <= 177 {
                mhz = UInt32(WirelessChannel.frequency(ch <= 14 ? .ghz2 : .ghz5, UInt8(ch)) ?? 0)
            }
            guard mhz <= 7200, WirelessChannel.band(UInt16(mhz)) != nil else { return }
            let snr = Int32(bitPattern: Bytes.r32(h, 4))
            receiveManagement(Bytes.part(d, 0, n), UInt16(mhz), Int8(min(max(Int(snr), 0), 95) - 95))
            return
        case 0x7006:
            guard let b = f(423, 8) else { break }
            let id = Int(Bytes.r32(b, 0) & 0xff)
            managementBusy.remove(id)
            if Bytes.r32(b, 4) != 0 { diag.managementFailed &+= 1 }
            return
        case 0x5001:
            guard let b = f(40, 16) else { break }
            signal(.started, Bytes.r32(b, 12)); return
        case 0x5002: signal(.stopped); return
        case 0x5003:
            guard let b = f(42, 24) else { break }
            signal(.keyed, Bytes.r32(b, 20)); return
        case 0x5006: signal(.deleted); return
        case 0x6006: signal(.associated); return
        case 0x6007: signal(.peerGone); return
        case 0x6001:
            guard let b = f(43, 12) else { break }
            if link.up && LinkAddress.read(b, 0) == link.bssid && Bytes.r32(b, 8) == 2 { lost() }
            return
        case 0xb001:
            guard let b = f(48, 8) else { break }
            if link.up && Bytes.r32(b, 4) & 0xf == 2 { lost() }
            return
        default: return
        }
        diag.malformed &+= 1
    }

    mutating func lost() {
        if !link.lost { link.lost = true; emit(.beaconLoss) }
    }

    mutating func learn(_ tag: UInt16, _ b: UnsafeRawBufferPointer) {
        if tag == 528 && b.count >= 88 {
            let mode = Bytes.r32(b, 0), bands = Bytes.r32(b, 16) & 3
            if radio.offers < 8 {
                radio.offered |= UInt64(min(mode, 15) << 4 | bands) << UInt64(radio.offers * 8); radio.offers += 1
            }
            guard bands != 0 else { return }
            if let m = radio.mode {
                if m == mode {
                    // Another radio of the same mode may serve the other band.
                    radio.bands |= bands
                } else {
                    guard QCAWirelessRadio.rank(mode) > QCAWirelessRadio.rank(m) else { return }
                    radio.bands = bands; radio.txMask = 0; radio.rxMask = 0
                }
            } else { radio.bands = bands }
            radio.mode = mode
            if Bytes.r32(b, 16) & 1 != 0 {
                radio.htLow = Bytes.r32(b, 28); radio.txMask |= Bytes.r32(b, 48) & 0xff; radio.rxMask |= Bytes.r32(b, 52) & 0xff
            }
            if Bytes.r32(b, 16) & 2 != 0 {
                radio.htHigh = Bytes.r32(b, 60); radio.txMask |= Bytes.r32(b, 80) & 0xff; radio.rxMask |= Bytes.r32(b, 84) & 0xff
            }
        } else if tag == 531 && b.count >= 40 {
            let lo = Bytes.r32(b, 24), hi = Bytes.r32(b, 28), lo5 = Bytes.r32(b, 32), hi5 = Bytes.r32(b, 36)
            if hi > 0 { radio.lowLimit = radio.lowTop == 0 ? lo : min(lo, radio.lowLimit); radio.lowTop = max(hi, radio.lowTop) }
            if hi5 > 0 { radio.highLimit = radio.highTop == 0 ? lo5 : min(lo5, radio.highLimit); radio.highTop = max(hi5, radio.highTop) }
        }
    }

    // MARK: Channel rules

    func power(_ v: Int) -> UInt8 { UInt8(min(max(v, 1), Int(radio.maxDBm))) }

    mutating func worldChannels() {
        channels.removeAll()
        var i = 0
        while i < QCAWirelessTables.channelCount {
            let f = QCAWirelessTables.channel(i)
            if let r = RegulatoryDomain.world(f), radio.covers(f) {
                channels.append(QCAWirelessChannel(mhz: f, dBm: power(Int(r.maxDBm)), passive: r.passive || r.radar, radar: r.radar))
            }
            i += 1
        }
        diag.channels = channels.count
    }

    mutating func learnRules(_ h: UnsafeRawBufferPointer, _ list: UnsafeRawBufferPointer) {
        guard Bytes.r32(h, 4) == 0 else { radio.otherRules &+= 1; return }
        let status = Bytes.r32(h, 0)
        let total = Int(min(Bytes.r32(h, 48), 64)) + Int(min(Bytes.r32(h, 52), 64))
        // Status 1 and 2 mean firmware fell back to a default domain.
        if status <= 2 && total > 0 {
            channels.removeAll()
            radio.lowRules = Bytes.r32(h, 48); radio.highRules = Bytes.r32(h, 52)
            var i = 0
            while i < QCAWirelessTables.channelCount {
                let f = QCAWirelessTables.channel(i)
                i += 1
                guard radio.covers(f) else { continue }
                var rules = QCAWirelessRecords(list), k = 0
                while k < total, let t = rules.next() {
                    k += 1
                    let r = t.body, flags = Bytes.r32(r, 8), info = Bytes.r32(r, 4)
                    let lo = UInt32(Bytes.r16(r, 0)), hi = UInt32(Bytes.r16(r, 2))
                    guard r.count >= 12, UInt32(f) - 10 >= lo, UInt32(f) + 10 <= hi else { continue }
                    guard flags & 0x801 == 0, info & 0xffff >= 20 else { break }
                    let radar = flags & 8 != 0
                    channels.append(QCAWirelessChannel(mhz: f, dBm: power(Int((info >> 16) & 0xff)), gain: UInt8(min(info >> 24, 60)),
                                                       passive: radar || flags & 2 != 0, radar: radar))
                    break
                }
            }
            if channels.count == 0 { worldChannels() }
            diag.country = Bytes.r16be(h, 8)
            diag.channels = channels.count
            channelsStale = true
        }
        signal(.rules, status)
    }

    mutating func setCountry(_ code: UInt16) -> DriverStatus {
        guard running, !dead else { return .notReady }
        let a = code >> 8, b = code & 0xff
        guard (65...90).contains(a) && (65...90).contains(b) || code == 0x3030 else { return .invalidArgument }
        return requestCountry(code)
    }

    mutating func requestCountry(_ code: UInt16) -> DriverStatus {
        wantedCountry = code
        if code == diag.country { return .success }
        command.begin(0x3a001); command.words(607, 0, UInt32(code.byteSwapped))
        expect(.rules)
        var s = sendControl()
        if s == .success { s = waitFor(.rules) }
        guard s == .success else { return s }
        let status = result
        if channelsStale { s = sendChannels() }
        if s == .success && status != 0 { diag.code = status; return .unsupported }
        return s
    }

    mutating func putChannel(_ c: QCAWirelessChannel, mode: UInt32, list: Bool) {
        let r = command.record(80, 24)
        var info = mode
        let p = UInt32(c.dBm) * (list ? 2 : 1)
        if list {
            info |= 0x2_0000
            if has(289) { info |= 0x20_0000 }
            if c.passive { info |= 0x80 }
            if c.radar { info |= 0x400 }
        }
        Bytes.w32(UInt32(c.mhz), r, 0); Bytes.w32(UInt32(c.mhz), r, 4); Bytes.w32(info, r, 12)
        Bytes.w32(p << 8 | p << 16, r, 16)
        Bytes.w32(UInt32(c.gain) * (list ? 2 : 1) | p << 8, r, 20)
    }

    mutating func sendChannels() -> DriverStatus {
        channelsStale = false
        let per = min(58, max((controlLimit - 24) / 28, 1))
        var i = 0
        while i < channels.count {
            let n = min(per, channels.count - i)
            command.begin(0x3003)
            command.words(79, UInt32(n), i > 0 ? 1 : 0, 0)
            command.w.u32(WMIMessage.header(18, n * 28))
            var k = 0
            while k < n { let c = channels[i + k]; putChannel(c, mode: c.isLow ? 1 : 0, list: true); k += 1 }
            let s = sendControl()
            guard s == .success else { return s }
            i += n
        }
        return .success
    }

    // MARK: Scanning

    mutating func beginScan() -> DriverStatus {
        guard running, !dead else { return .notReady }
        guard !scanning, link.bssid == 0 || link.up else { return .busy }
        guard channels.count > 0 else { return .notReady }
        let n = min(channels.count, max((controlLimit - 230) / 4, 1))
        scanID = 0xa000 | ((scanID &+ 1) & 0xff)
        command.begin(0x3001)
        let r = command.record(77, 156)
        let set: [24 of UInt32] = [4, 1, 12, 1, 16, 0x1f, 20, 50, 24, 150, 28, 50, 32, 500, 48, 10000, 52, 5, 56, 0x30, 68, 1, 72, 1]
        var i = 0
        while i < 24 { Bytes.w32(set[i + 1], r, Int(set[i])); i += 2 }
        Bytes.w32(scanID, r, 0); Bytes.w32(UInt32(n), r, 64)
        Bytes.w32(70, r, 144); Bytes.w32(70, r, 148)
        let list = command.record(16, n * 4)
        i = 0
        while i < n { Bytes.w32(UInt32(channels[i].mhz), list, i * 4); i += 1 }
        command.record(19, 36) // wildcard probe
        QCAWirelessCommand.put(0xffff_ffff_ffff, command.record(19, 8), 0)
        command.record(17, 0)
        expect(.scanned)
        let s = sendControl()
        guard s == .success else { return s }
        scanning = true; diag.scanReason = 0
        scanEnd = deadline(11_500_000)
        return .success
    }

    mutating func stopScan() {
        guard scanning else { return }
        scanning = false
        command.begin(0x3002)
        let r = command.record(78, 20)
        Bytes.w32(1, r, 0); Bytes.w32(scanID, r, 4)
        expect(.scanned)
        if sendControl() == .success { _ = waitFor(.scanned, min(options.timeout, 1_000_000)) }
    }
}
