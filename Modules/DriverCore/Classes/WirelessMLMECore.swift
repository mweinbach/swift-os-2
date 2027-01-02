enum WirelessMLMELimits {
    static var frame: Int { 2560 }
    static var beacon: Int { 2304 }
}

struct WirelessMLMEBeacon {
    var bssid: UInt64 = 0
    var mhz: UInt16 = 0
    var dBm: Int8 = 0
    var length = 0
    var round = 0
    var hidden = false
    var dtim: UInt8 = 0
}

struct WirelessMLMEHost<Link: WirelessLink>: WPASupplicantHost {
    var link: Link
    let buffer: UnsafeMutableRawBufferPointer
    let bssid: UInt64
    var last = DriverStatus.success

    mutating func sendEAPOL(_ frame: UnsafeRawBufferPointer) -> DriverStatus {
        var w = ByteWriter(buffer)
        LinkAddress.write(bssid, &w); LinkAddress.write(link.address, &w)
        w.u16(0x8e88); w.raw(frame)
        guard w.ok else { return .invalidArgument }
        last = link.sendData(w.written)
        return last
    }
    mutating func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: UnsafeRawBufferPointer,
                             receiveCounter: UInt64) -> DriverStatus {
        last = link.installKey(index: index, cipher: cipher, pairwise: pairwise, key: key, receiveCounter: receiveCounter)
        return last
    }
}

struct WirelessMLMECore<Link: WirelessLink, Clock: DriverClock, Random: RandomSource> {
    var link: Link
    var clock: Clock
    var random: Random
    let beacons: UnsafeMutableBufferPointer<WirelessMLMEBeacon>
    let store: UnsafeMutableRawBufferPointer
    var events: FixedQueue<WirelessRadioEvent>
    let lengths: UnsafeMutableBufferPointer<Int>
    let slots: UnsafeMutableRawBufferPointer
    let rx: UnsafeMutableRawBufferPointer
    let tx: UnsafeMutableRawBufferPointer
    /// 0..<1024 holds an early EAPOL frame; capability elements follow.
    let extra: UnsafeMutableRawBufferPointer

    var state = WirelessMLMEState.off
    var diag = WirelessMLMEDiagnostics()
    var association: WirelessAssociation?
    var extraLength = [3 of Int](repeating: 0)
    var head = 0, queued = 0

    var scanning = false
    var round = 0
    var scanDeadline: UInt64 = 0

    var bssid: UInt64 = 0
    var mhz: UInt16 = 0
    var ssid = WirelessSSID(Bytes.empty)!
    var band = WirelessBand.ghz2
    var entry = 0
    var sequence: UInt16 = 0
    var selection: WPASelection?
    var sae = WPASAE()
    var wpa = WPASupplicant()
    var pmk = WPABytes<32>()
    var oweKey = WPABytes<32>()
    var owePublic = WPABytes<32>()
    var early = 0
    var deadline: UInt64 = 0
    var limit: UInt64 = 0
    var tries = 0
    var comebacks = 0
    var query: UInt16?
    var queryEnd: UInt64 = 0

    init(link: Link, clock: Clock, random: Random, beacons: UnsafeMutableBufferPointer<WirelessMLMEBeacon>,
         store: UnsafeMutableRawBufferPointer, events: FixedQueue<WirelessRadioEvent>,
         lengths: UnsafeMutableBufferPointer<Int>, slots: UnsafeMutableRawBufferPointer,
         rx: UnsafeMutableRawBufferPointer, tx: UnsafeMutableRawBufferPointer, extra: UnsafeMutableRawBufferPointer) {
        self.link = link; self.clock = clock; self.random = random; self.beacons = beacons; self.store = store
        self.events = events; self.lengths = lengths; self.slots = slots; self.rx = rx; self.tx = tx; self.extra = extra
    }

    // Getters are mutating so that calling them does not copy the state.
    var isOn: Bool { mutating get { state != .off && state != .faulted } }
    var isJoining: Bool { mutating get { state == .authenticating || state == .associating || state == .handshaking } }
    var pmf: Bool { mutating get { state == .connected && selection?.managementProtection == true } }

    mutating func after(_ ms: UInt64) -> UInt64 { clock.now() &+ ms &* (clock.ticksPerSecond / 1000) }
    mutating func passed(_ t: UInt64) -> Bool { Int64(bitPattern: clock.now() &- t) >= 0 }
    mutating func stored(_ i: Int) -> UnsafeRawBufferPointer {
        Bytes.part(Bytes.frozen(store), i * WirelessMLMELimits.beacon, beacons[i].length)
    }

    mutating func emit(_ e: WirelessRadioEvent) {
        if events.isFull { _ = events.pop() }
        _ = events.push(e)
    }

    mutating func reset() {
        sae.wipe(); wpa.wipe(); pmk.wipe(); oweKey.wipe()
        selection = nil; association = nil; query = nil
        early = 0; tries = 0; comebacks = 0; head = 0; queued = 0; bssid = 0
    }

    mutating func forget() {
        var i = 0
        while i < beacons.count { beacons[i] = WirelessMLMEBeacon(); i += 1 }
        scanning = false
        events.removeAll()
    }

    mutating func note(_ p: WirelessMLMEProblem, _ code: UInt16 = 0, _ s: DriverStatus = .success) {
        diag.problem = p; diag.failedIn = state; diag.code = code; diag.linkStatus = s
        if wpa.state != .idle { diag.handshake = wpa.problem }
    }

    // MARK: Control

    mutating func power(_ on: Bool) -> DriverStatus {
        if !on && isOn && state != .idle { _ = leave() }
        let s = link.power(on)
        reset(); forget()
        if s == .success { state = on ? .idle : .off }
        else { note(.linkFailed, 0, s); if state != .off { state = .faulted } }
        return s
    }

    mutating func beginScan() -> DriverStatus {
        guard isOn else { return .notReady }
        guard !scanning, !isJoining else { return .busy }
        let s = link.beginScan()
        guard s == .success else { note(.linkFailed, 0, s); return s }
        scanning = true; round += 1
        scanDeadline = after(12_000)
        return s
    }

    mutating func beginJoin(_ n: WirelessNetwork, _ credential: UnsafeRawBufferPointer) -> DriverStatus {
        guard isOn else { return .notReady }
        guard state == .idle, !scanning else { return .busy }
        let valid = WirelessJoinPolicy.validate(security: n.security, credential: credential, allowOpen: true)
        guard valid == .success else { return valid }
        guard n.security != .enterprise else { return .unsupported }
        var found: Int?
        var i = 0
        while i < beacons.count { if beacons[i].length > 0 && beacons[i].bssid == n.bssid { found = i }; i += 1 }
        guard let at = found, let h = IEEE80211Header(stored(at)),
              let b = IEEE80211.beacon(stored(at), mhz: beacons[at].mhz, dBm: beacons[at].dBm),
              let here = WirelessChannel.band(b.network.frequencyMHz) else { note(.unknownNetwork); return .invalidArgument }
        guard b.network.security == n.security, n.ssid.count > 0,
              beacons[at].hidden || b.network.ssid == n.ssid else { note(.securityMismatch); return .denied }

        reset(); events.removeAll()
        diag = WirelessMLMEDiagnostics()
        let frame = stored(at)
        let ies = Bytes.rest(frame, from: h.length + 12)
        let me = link.address
        band = here; entry = at; ssid = n.ssid; mhz = b.network.frequencyMHz
        if n.security != .open {
            let (rsn, rsnx) = Self.security(ies)
            guard var s = WPASelection.choose(n.security, rsn: rsn, rsnx: rsnx, band: band) else {
                note(.noCommonSecurity); return .unsupported
            }
            if s.akm == .sae && Self.requiresHashToElement(ies) { s.hashToElement = true }
            selection = s; diag.selection = s
            let name = Bytes.part(tx, 0, 32)
            n.ssid.withBytes { _ = Bytes.copy($0, into: name) }
            let ready = prepareKeys(s, credential, Bytes.frozen(name, n.ssid.count), me, n.bssid)
            guard ready else { note(.noRandom); reset(); return .notReady }
        }
        var target = n
        target.frequencyMHz = mhz
        let s = link.prepareJoin(target, beacon: frame)
        guard s == .success else { note(.linkFailed, 0, s); reset(); return s }
        bssid = n.bssid
        state = .authenticating
        // Finish before `WirelessStation` gives up at 15 seconds.
        limit = after(13_000)
        sendAuthentication()
        return .success
    }

    @inline(never)
    mutating func prepareKeys(_ s: WPASelection, _ credential: UnsafeRawBufferPointer, _ name: UnsafeRawBufferPointer,
                              _ me: UInt64, _ peer: UInt64) -> Bool {
        switch s.akm {
        case .psk, .pskSHA256: return pmk.edit { WPAKeys.pmk(credential: credential, ssid: name, into: $0) }
        case .sae:
            return sae.prepare(password: credential, ssid: name, own: me, peer: peer,
                               hashToElement: s.hashToElement, random: &random)
        case .owe:
            return CryptoScratch.with(64) { t in
                guard oweKey.edit({ CurveP256.generate(&random, privateKey: $0, publicKey: t) }) else { return false }
                return owePublic.set(Bytes.frozen(t, 32))
            }
        }
    }

    static func security(_ ies: UnsafeRawBufferPointer) -> (UnsafeRawBufferPointer, UnsafeRawBufferPointer) {
        var rsn = Bytes.empty, rsnx = Bytes.empty
        IEEE80211.elements(ies) { id, d in
            if id == 48 && rsn.count == 0 { rsn = d }
            if id == 244 && rsnx.count == 0 { rsnx = d }
        }
        return (rsn, rsnx)
    }

    /// Membership selector 123 marks a network that accepts only H2E.
    static func requiresHashToElement(_ ies: UnsafeRawBufferPointer) -> Bool {
        var r = false
        IEEE80211.elements(ies) { id, d in
            guard id == 1 || id == 50 else { return }
            var i = 0
            while i < d.count { if d[i] == 0xfb { r = true }; i += 1 }
        }
        return r
    }

    mutating func leave() -> DriverStatus {
        guard isOn, state != .idle else { return .notReady }
        sendDeparture(3)
        let s = link.leave()
        reset(); state = .idle
        return s
    }

    mutating func end(_ p: WirelessMLMEProblem, reason: UInt16, code: UInt16 = 0, tell: Bool = false,
                      _ s: DriverStatus = .success) {
        note(p, code, s)
        if tell { sendDeparture(reason) }
        _ = link.leave()
        reset(); state = .idle
        emit(.left(reason: reason))
    }

    // MARK: Transmission

    mutating func header(_ subtype: UInt16, protect: Bool = false) -> ByteWriter {
        var w = ByteWriter(tx)
        w.u16(subtype << 4 | (protect ? 0x4000 : 0)); w.u16(0)
        LinkAddress.write(bssid, &w); LinkAddress.write(link.address, &w); LinkAddress.write(bssid, &w)
        w.u16(sequence << 4)
        sequence = (sequence &+ 1) & 0xfff
        return w
    }

    mutating func send(_ w: ByteWriter) {
        guard w.ok else { return }
        let s = link.sendManagement(w.written)
        if s != .success { diag.linkStatus = s }
    }

    mutating func sendBody(_ subtype: UInt16, _ n: Int) {
        let s = link.sendManagement(Bytes.frozen(tx, 24 + n))
        if s != .success { diag.linkStatus = s }
    }

    mutating func sendDeparture(_ reason: UInt16) {
        var w = header(12, protect: pmf)
        w.u16(reason)
        send(w)
    }

    var body: UnsafeMutableRawBufferPointer { mutating get { Bytes.part(tx, 24, 1024) } }

    mutating func sendAuthentication() {
        tries += 1
        var w = header(11)
        if selection?.akm == .sae {
            let out = body
            if let n = sae.retransmit(into: out) { sendBody(11, n) }
            deadline = after(1000)
        } else {
            w.u16(0); w.u16(1); w.u16(0)
            send(w)
            deadline = after(300)
        }
    }

    static func knownRate(_ r: UInt8, _ band: WirelessBand) -> Bool {
        switch r & 0x7f {
        case 2, 4, 11, 22: return band == .ghz2
        case 12, 18, 24, 36, 48, 72, 96, 108: return true
        default: return false
        }
    }

    mutating func sendAssociation() {
        tries += 1
        deadline = after(300)
        var w = header(0)
        let frame = stored(entry)
        let o = IEEE80211Header(frame)?.length ?? 24
        let ies = Bytes.rest(frame, from: o + 12)
        var caps: UInt16 = 0x0001
        if selection != nil { caps |= 0x0010 }
        if band == .ghz2 { caps |= 0x0420 }
        w.u16(caps); w.u16(10)
        w.u8(0); w.u8(UInt8(ssid.count)); ssid.withBytes { w.raw($0) }

        var rates = [12 of UInt8](repeating: 0)
        var count = 0
        let here = band
        IEEE80211.elements(ies) { id, d in
            guard id == 1 || id == 50 else { return }
            var i = 0
            while i < d.count {
                let r = d[i] & 0x7f
                var seen = false, k = 0
                while k < count { if rates[k] == r { seen = true }; k += 1 }
                if !seen && count < 12 && Self.knownRate(r, here) { rates[count] = r; count += 1 }
                i += 1
            }
        }
        withUnsafeBytes(of: rates) { r in
            if count > 0 { w.u8(1); w.u8(UInt8(min(count, 8))); w.raw(Bytes.part(r, 0, min(count, 8))) }
            if count > 8 { w.u8(50); w.u8(UInt8(count - 8)); w.raw(Bytes.part(r, 8, count - 8)) }
        }
        CryptoScratch.with(32) { t in
            let n = selection?.write(into: t) ?? 0
            let mine = Bytes.frozen(t, n)
            w.raw(Bytes.part(mine, 0, min(n, 22)))
            let i = Int(here.rawValue)
            w.raw(Bytes.part(Bytes.frozen(extra), 1024 + i * 512, extraLength[i]))
            if n > 22 { w.raw(Bytes.rest(mine, from: 22)) }
        }
        if selection?.akm == .owe {
            w.u8(255); w.u8(35); w.u8(32); w.u16(19)
            owePublic.with { w.raw($0) }
        }
        send(w)
    }

    mutating func sendQuery(_ action: UInt8, _ id: UInt16) {
        var w = header(13, protect: true)
        w.u8(8); w.u8(action); w.u16(id)
        send(w)
    }

    mutating func transmit(_ f: UnsafeRawBufferPointer) -> DriverStatus {
        guard state == .connected else { return .notReady }
        guard f.count >= 14, f.count <= 1518, LinkAddress.read(f, 6) == link.address else { return .invalidArgument }
        guard Bytes.r16be(f, 12) != 0x888e else { return .denied }
        return link.sendData(f)
    }

    // MARK: Reception

    mutating func nextEvent() -> WirelessRadioEvent {
        if let e = events.pop() { return e }
        var budget = 64
        while budget > 0 && isOn {
            budget -= 1
            guard let e = step() else { break }
            if let e { return e }
        }
        timers()
        return events.pop() ?? .none
    }

    mutating func pump() {
        var budget = 64
        while budget > 0 && isOn && !events.isFull {
            budget -= 1
            guard let e = step() else { break }
            if let e { emit(e) }
        }
        timers()
    }

    mutating func receive(_ out: UnsafeMutableRawBufferPointer) -> FrameReceive {
        if state == .faulted { return .fault }
        if queued == 0 { pump() }
        guard queued > 0 else { return state == .faulted ? .fault : .empty }
        let n = lengths[head]
        guard out.count >= n else { return .bufferTooSmall(required: n) }
        _ = Bytes.move(Bytes.part(Bytes.frozen(slots), head * WirelessMLMELimits.frame, n), into: out)
        head = (head + 1) % lengths.count; queued -= 1
        return .frame(byteCount: n)
    }

    /// Handles one link event. The outer nil means the link is idle.
    mutating func step() -> WirelessRadioEvent?? {
        let e = link.nextEvent(into: rx)
        switch e {
        case .none: return nil
        case .management(let n, let f, let d):
            guard n >= 24, n <= rx.count else { diag.droppedManagement += 1; return .some(nil) }
            return .some(management(Bytes.frozen(rx, n), f, d))
        case .data(let n, let decrypted):
            guard n >= 14, n <= rx.count else { return .some(nil) }
            data(Bytes.frozen(rx, n), decrypted)
        case .scanDone:
            if scanning { scanning = false; emit(.scanDone) }
        case .beaconLoss:
            if state == .connected || state == .handshaking { end(.beaconLoss, reason: 4) }
        case .failed:
            note(.linkFailed, 0, .fault)
            reset(); forget(); state = .faulted
            emit(.failed)
        }
        return .some(events.pop())
    }

    mutating func timers() {
        guard isOn else { return }
        if scanning && passed(scanDeadline) { scanning = false; emit(.scanDone) }
        if isJoining && passed(limit) {
            switch state {
            case .authenticating: end(.authTimeout, reason: 2, tell: true)
            case .associating: end(.assocTimeout, reason: 1, tell: true)
            default: end(.handshakeTimeout, reason: 15, tell: true)
            }
            return
        }
        switch state {
        case .authenticating:
            guard passed(deadline) else { return }
            if tries >= 3 && selection?.akm == .sae || tries >= 4 { end(.authTimeout, reason: 2, tell: true) }
            else { diag.retries += 1; sendAuthentication() }
        case .associating:
            guard passed(deadline) else { return }
            if tries >= 4 { end(.assocTimeout, reason: 1, tell: true) }
            else { diag.retries += 1; sendAssociation() }
        case .handshaking:
            if passed(deadline) { end(.handshakeTimeout, reason: 15, tell: true) }
        case .connected:
            guard let q = query, passed(deadline) else { return }
            if passed(queryEnd) { end(.peerGone, reason: 2); return }
            sendQuery(0, q)
            deadline = after(200)
        default: break
        }
    }

    mutating func heard(_ f: UnsafeRawBufferPointer, _ h: IEEE80211Header, _ freq: UInt16, _ dBm: Int8) -> WirelessRadioEvent? {
        guard f.count <= WirelessMLMELimits.beacon, var b = IEEE80211.beacon(f, mhz: freq, dBm: dBm) else { return nil }
        var dtim: UInt8 = 0
        IEEE80211.elements(Bytes.rest(f, from: h.length + 12)) { id, d in if id == 5 && d.count >= 2 { dtim = d[1] } }
        let hidden = b.network.ssid.withBytes { s -> Bool in
            var i = 0
            while i < s.count { if s[i] != 0 { return false }; i += 1 }
            return true
        }
        if hidden { b.network.ssid = WirelessSSID(Bytes.empty)! }
        guard scanning else {
            if bssid != 0 && h.address3 == bssid && dtim > 0 { beacons[entry].dtim = dtim }
            return nil
        }
        var slot = -1, victim = -1, i = 0
        while i < beacons.count {
            let c = beacons[i]
            if c.length > 0 && c.bssid == h.address3 { slot = i; break }
            // The entry of the current connection stays.
            if !(bssid != 0 && i == entry) {
                if victim < 0 { victim = i }
                else {
                    let v = beacons[victim]
                    if c.round < v.round || (c.round == v.round && c.dBm < v.dBm) { victim = i }
                }
            }
            i += 1
        }
        if slot >= 0 {
            let c = beacons[slot]
            if dtim == 0 { dtim = c.dtim }
            if c.round == round && !(c.hidden && !hidden) {
                beacons[slot].dtim = dtim
                return nil
            }
        } else {
            guard victim >= 0 else { return nil }
            if beacons[victim].round == round && beacons[victim].dBm >= dBm { return nil }
            slot = victim
        }
        _ = Bytes.move(f, into: store, at: slot * WirelessMLMELimits.beacon)
        beacons[slot] = WirelessMLMEBeacon(bssid: h.address3, mhz: freq, dBm: dBm, length: f.count, round: round,
                                           hidden: hidden, dtim: dtim)
        return .found(b)
    }

    mutating func management(_ f: UnsafeRawBufferPointer, _ freq: UInt16, _ dBm: Int8) -> WirelessRadioEvent? {
        guard let h = IEEE80211Header(f), h.type == 0 else { return nil }
        if h.subtype == 8 || h.subtype == 5 { return heard(f, h, freq, dBm) }
        guard state != .idle, h.address2 == bssid, h.address3 == bssid else { return nil }
        let group = (h.address1 >> 40) & 1 != 0
        guard group || h.address1 == link.address else { return nil }
        var d = Bytes.rest(f, from: h.length)
        switch h.subtype {
        case 11: if !group && !h.isProtected && state == .authenticating { authentication(d) }
        case 1: if !group && !h.isProtected && state == .associating { associated(f, d) }
        case 10, 12, 13:
            if pmf {
                if group {
                    if WPABIP.trailer(f) != nil {
                        guard wpa.verifyGroupManagement(f) else { diag.droppedManagement += 1; return nil }
                        d = Bytes.part(d, 0, d.count - 18)
                    } else if !h.isProtected {
                        // Only a chip that checked and removed the MIC sets
                        // the Protected bit on a group frame.
                        diag.droppedManagement += 1; return nil
                    }
                } else if h.isProtected {
                    d = Self.unwrapped(d, h.subtype)
                } else {
                    diag.droppedManagement += 1
                    let r = Bytes.r16(d, 0)
                    if h.subtype != 13 && (r == 6 || r == 7) && query == nil { startQuery() }
                    return nil
                }
            } else if h.isProtected { diag.droppedManagement += 1; return nil }
            if h.subtype == 13 {
                guard pmf, !group, d.count >= 4, d[0] == 8 else { return nil }
                let id = Bytes.r16(d, 2)
                if d[1] == 0 { sendQuery(1, id) } else if d[1] == 1 && query == id { query = nil }
            } else if d.count >= 2 {
                let r = Bytes.r16(d, 0)
                end(.peerLeft, reason: r, code: r)
            }
        default: break
        }
        return nil
    }

    /// Some firmware leaves the CCMP header and MIC around a clear body.
    static func unwrapped(_ d: UnsafeRawBufferPointer, _ subtype: UInt8) -> UnsafeRawBufferPointer {
        guard d.count >= 18, d[2] == 0, d[3] == 0x20 else { return d }
        if subtype == 13 ? d[0] == 8 && d[8] != 8 : d.count != 18 { return d }
        return Bytes.part(d, 8, d.count - 16)
    }

    mutating func startQuery() {
        var id: UInt16 = 0
        _ = withUnsafeMutableBytes(of: &id) { random.fill($0) }
        query = id
        queryEnd = after(1000); deadline = after(200)
        sendQuery(0, id)
    }

    mutating func authentication(_ d: UnsafeRawBufferPointer) {
        guard d.count >= 6 else { return }
        if selection?.akm == .sae {
            _ = header(11)
            let out = body
            switch sae.receive(d, into: out) {
            case .ignored: diag.droppedManagement += 1
            case .reply(let n):
                sendBody(11, n)
                tries = 1; deadline = after(1000)
            case .accepted:
                var key = WPABytes<32>()
                let ok = CryptoScratch.with(16) { t in key.edit { sae.export(pmk: $0, pmkid: t) } }
                pmk = key; key.wipe()
                sae.wipe()
                if ok { startAssociation() } else { end(.badResponse, reason: 2, tell: true) }
            case .failed(let s): end(.authRejected, reason: 2, code: s)
            }
            return
        }
        guard Bytes.r16(d, 0) == 0, Bytes.r16(d, 2) == 2 else { diag.droppedManagement += 1; return }
        let s = Bytes.r16(d, 4)
        if s == 0 { startAssociation() } else { end(.authRejected, reason: 2, code: s) }
    }

    mutating func startAssociation() {
        state = .associating; tries = 0
        sendAssociation()
    }

    mutating func associated(_ f: UnsafeRawBufferPointer, _ d: UnsafeRawBufferPointer) {
        guard d.count >= 6 else { return }
        let caps = Bytes.r16(d, 0), status = Bytes.r16(d, 2), aid = Bytes.r16(d, 4) & 0x3fff
        let ies = Bytes.rest(d, from: 6)
        if status == 30 && comebacks < 2 {
            // The access point is checking whether an older session of
            // ours is still alive.
            var wait: UInt64 = 1000
            IEEE80211.elements(ies) { id, x in
                if id == 56 && x.count >= 5 && x[0] == 3 { wait = min(max(UInt64(Bytes.r32(x, 1)) * 1024 / 1000, 100), 3000) }
            }
            comebacks += 1; tries = 0
            deadline = after(wait)
            return
        }
        guard status == 0 else { end(.assocRejected, reason: 1, code: status); return }
        guard aid >= 1, aid <= 2007, IEEE80211.elements(ies, { _, _ in }) else {
            end(.badResponse, reason: 1, tell: true); return
        }
        let frame = stored(entry)
        let o = IEEE80211Header(frame)?.length ?? 24
        if let s = selection {
            if s.akm == .owe {
                var theirs = Bytes.empty
                IEEE80211.elements(ies) { id, x in
                    if id == 255 && x.count == 35 && x[0] == 32 && Bytes.r16(x, 1) == 19 { theirs = Bytes.rest(x, from: 3) }
                }
                let key = oweKey, mine = owePublic
                let ok = CryptoScratch.with(16) { t in key.with { k in mine.with { m in pmk.edit {
                    WPAKeys.owe(privateKey: k, client: m, ap: theirs, pmk: $0, pmkid: t)
                } } } }
                oweKey.wipe()
                guard ok else { end(.badResponse, reason: 1, tell: true); return }
            }
            let (rsn, rsnx) = Self.security(Bytes.rest(frame, from: o + 12))
            let me = link.address, ap = bssid
            let started = CryptoScratch.with(32) { t in
                pmk.copy(into: t) && wpa.start(s, pmk: Bytes.frozen(t), authenticator: ap, supplicant: me, rsn: rsn, rsnx: rsnx)
            }
            pmk.wipe()
            guard started else { end(.badResponse, reason: 1, tell: true); return }
        }
        var generation: UInt8 = 4
        IEEE80211.elements(ies) { id, x in
            if id == 191 || id == 192 { generation = max(generation, 5) }
            if id == 255 {
                let e = Bytes.r8(x, 0)
                if e == 35 || e == 36 { generation = max(generation, 6) }
                if e == 108 || e == 106 { generation = 7 }
            }
        }
        let a = WirelessAssociation(bssid: bssid, frequencyMHz: mhz, associationID: aid, beaconInterval: Bytes.r16(frame, o + 8),
                                    capabilities: caps, dtimPeriod: max(beacons[entry].dtim, 1), protected: selection != nil,
                                    managementProtection: selection?.managementProtection ?? false, generation: generation)
        let s = link.associated(a, response: f)
        guard s == .success else { end(.linkFailed, reason: 1, tell: true, s); return }
        association = a
        guard selection != nil else { authorize(); return }
        state = .handshaking
        deadline = after(8000)
        if early > 0 {
            let n = early
            early = 0
            eapol(Bytes.frozen(extra, n), false)
        }
    }

    mutating func authorize() {
        let s = link.authorize()
        guard s == .success else { end(.linkFailed, reason: 1, tell: true, s); return }
        state = .connected
        emit(.joined)
    }

    mutating func eapol(_ f: UnsafeRawBufferPointer, _ decrypted: Bool) {
        var host = WirelessMLMEHost(link: link, buffer: tx, bssid: bssid)
        let r = wpa.receive(f, encrypted: decrypted, host: &host, random: &random)
        link = host.link
        if r == .ignored { diag.droppedEAPOL += 1 }
        diag.groupRekeys = max(diag.groupRekeys, wpa.groupRekeys)
        diag.handshake = wpa.problem
        switch r {
        case .ignored, .progress: break
        case .completed: authorize()
        case .failed(let reason): end(.handshakeFailed, reason: reason, code: reason, tell: true, host.last)
        }
    }

    mutating func data(_ f: UnsafeRawBufferPointer, _ decrypted: Bool) {
        let to = LinkAddress.read(f, 0), from = LinkAddress.read(f, 6), me = link.address
        if Bytes.r16be(f, 12) == 0x888e {
            guard selection != nil, to == me, from == bssid else { diag.droppedEAPOL += 1; return }
            let e = Bytes.rest(f, from: 14)
            switch state {
            case .handshaking, .connected: eapol(e, decrypted)
            case .associating:
                // Message 1 can overtake the association response.
                if e.count <= 1024 && Bytes.move(e, into: extra) { early = e.count }
            default: break
            }
            return
        }
        guard state == .connected else { diag.droppedGated += 1; return }
        if selection != nil && !decrypted { diag.droppedUnprotected += 1; return }
        guard from != me, to == me || (to >> 40) & 1 != 0 else { return }
        guard queued < lengths.count else { diag.droppedOverflow += 1; return }
        let i = (head + queued) % lengths.count
        _ = Bytes.move(f, into: slots, at: i * WirelessMLMELimits.frame)
        lengths[i] = f.count
        queued += 1
    }
}
