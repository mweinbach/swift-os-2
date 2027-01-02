extension BluetoothStack {
    @discardableResult
    mutating func reply(_ i: Int, _ op: UInt16, _ more: (inout ByteWriter) -> Void = { _ in }) -> DriverStatus {
        let a = connections[i].peer
        return host.command(op) { BluetoothAddress.write(a, &$0); more(&$0) }
    }

    mutating func connectionRequest(_ a: UInt64, cod: UInt32, type: UInt8) {
        let known = keys.find(a) != nil
        let room = accepted == nil && connections.firstIndex({ $0.phase == .free }) != nil && slot(peer: a) == nil
        guard type == 1, room, (known && reconnecting) || (!known && policy.acceptRemotePairing) else {
            _ = host.command(HCI.rejectConnection) { BluetoothAddress.write(a, &$0); $0.u8(type == 1 && room ? 0x0f : 0x0d) }
            return
        }
        // Ask to become central so that several devices can coexist.
        let role: UInt8 = host.info.features & 0x20 != 0 ? 0 : 1
        if host.command(HCI.acceptConnection, build: { BluetoothAddress.write(a, &$0); $0.u8(role) }) == .success { accepted = (a, cod) }
    }

    // MARK: Authentication

    mutating func authenticate(_ i: Int) {
        let h = connections[i].handle
        if let b = connections[i].bond {
            if b.keyType == 0 && !policy.allowLegacyPIN { drop(i, .legacyRefused, 0); return }
            if policy.requireAuthentication && !b.authenticated { drop(i, .weakKey, 0); return }
        }
        enter(i, .features)
        if host.command(HCI.readRemoteFeatures, build: { $0.u16(h) }) != .success { drop(i, .connection, host.lastError) }
    }

    mutating func remoteFeatures(_ i: Int, _ status: UInt8, _ f: UInt64) {
        guard status == 0 else { drop(i, .connection, status); return }
        guard f & (1 << 51) != 0, f >> 63 != 0 else { featuresKnown(i, ssp: false); return }
        let h = connections[i].handle
        if host.command(HCI.readRemoteExtendedFeatures, build: { $0.u16(h); $0.u8(1) }) != .success { featuresKnown(i, ssp: false) }
    }

    mutating func featuresKnown(_ i: Int, ssp: Bool) {
        if !ssp && !policy.allowLegacyPIN { drop(i, .legacyRefused, 0); return }
        // A device bonded through Secure Simple Pairing must not fall back.
        if !ssp, let b = connections[i].bond, b.keyType != 0 { drop(i, .legacyRefused, 0); return }
        let h = connections[i].handle
        enter(i, .authenticating, within: 60_000)
        if host.command(HCI.authenticate, build: { $0.u16(h) }) != .success {
            // The peer may be authenticating already; its outcome arrives as encryption.
            if host.lastError == 0x0c && (connections[i].usedStoredKey || connections[i].incoming) {
                if connections[i].encrypted { openClassic(i) } else { enter(i, .encrypting) }
            } else { drop(i, .pairingFailed, host.lastError) }
        }
    }

    mutating func authenticationDone(_ i: Int, _ status: UInt8) {
        guard connections[i].phase == .authenticating || connections[i].phase == .pairing else { return }
        connections[i].ask = nil
        if status != 0 { drop(i, connections[i].usedStoredKey ? .keyRejected : .pairingFailed, status); return }
        guard connections[i].bond != nil else { drop(i, .pairingFailed, 0x06); return }
        if connections[i].encrypted { openClassic(i); return }
        let h = connections[i].handle
        enter(i, .encrypting)
        if host.command(HCI.encrypt, build: { $0.u16(h); $0.u8(1) }) != .success {
            // The peer may have started encryption at the same moment.
            if host.lastError != 0x0c { drop(i, .encryption, host.lastError) }
        }
    }

    mutating func encryptedClassic(_ i: Int) {
        // Encryption without a key this side vouched for is not trusted.
        guard connections[i].bond != nil, connections[i].usedStoredKey || connections[i].fresh else { drop(i, .encryption, 0x06); return }
        let h = connections[i].handle
        if host.info.readsKeySize {
            guard let n = host.readKeySize(h), n >= max(policy.minimumKeyBytes, 7), n <= 16 else { drop(i, .weakKey, 0); return }
            connections[i].bond?.keyBytes = n
            host.update(h) { $0.keyBytes = n }
        }
        secured(i)
        if connections[i].fresh {
            connections[i].fresh = false
            if connections[i].remoteAuth > 1 { save(i) }
        }
        connections[i].pairing = false; connections[i].ask = nil
        if connections[i].phase == .features || connections[i].phase == .authenticating { return }
        openClassic(i)
    }

    var classicIO: UInt8 { policy.capability == .keyboardDisplay ? 1 : policy.capability.rawValue }

    mutating func ask(_ i: Int, _ p: BluetoothPrompt) {
        connections[i].ask = p
        connections[i].deadline = now + 60_000
        post(.prompt(handle: connections[i].handle))
    }

    mutating func confirmClassic(_ i: Int, _ accept: Bool) -> DriverStatus {
        guard let p = connections[i].ask else { return .notReady }
        let s: DriverStatus
        switch p {
        case .consent, .compare: s = reply(i, accept ? HCI.confirm : HCI.confirmDeny)
        case .enterPasskey:
            guard !accept else { return .invalidArgument }
            s = reply(i, HCI.passkeyDeny)
        case .enterPIN:
            guard !accept else { return .invalidArgument }
            s = reply(i, HCI.pinDeny)
        case .display:
            guard !accept else { return .invalidArgument }
            s = .success
            drop(i, .pairingFailed, 0x05)
        }
        connections[i].ask = nil
        return s
    }

    /// Answers a legacy PIN request. Only used when `allowLegacyPIN` is set.
    public mutating func enterPIN(_ h: UInt16, _ pin: UnsafeRawBufferPointer) -> DriverStatus {
        guard let i = slot(h), connections[i].live, connections[i].ask == .enterPIN else { return .notReady }
        guard pin.count >= 1, pin.count <= 16 else { return .invalidArgument }
        connections[i].ask = nil
        return reply(i, HCI.pinReply) { $0.u8(UInt8(pin.count)); $0.raw(pin); $0.zeros(16 - pin.count) }
    }

    mutating func pairingEvent(_ code: UInt8, _ p: UnsafeRawBufferPointer) {
        let a = BluetoothAddress.read(p, code == 0x36 ? 1 : 0)
        guard let i = slot(peer: a), connections[i].live else {
            // Unanswered requests would stall the controller.
            let deny: UInt16
            switch code {
            case 0x16: deny = HCI.pinDeny
            case 0x17: deny = HCI.linkKeyDeny
            case 0x31: deny = HCI.capabilityDeny
            case 0x33: deny = HCI.confirmDeny
            case 0x34: deny = HCI.passkeyDeny
            case 0x35: deny = HCI.outOfBandDeny
            default: return
            }
            _ = host.command(deny) { BluetoothAddress.write(a, &$0); if deny == HCI.capabilityDeny { $0.u8(0x18) } }
            return
        }
        let c = connections[i]
        switch code {
        case 0x17:
            if let b = c.bond, b.keyType != 0 || policy.allowLegacyPIN, b.authenticated || !policy.requireAuthentication {
                connections[i].usedStoredKey = true
                reply(i, HCI.linkKeyReply) { b.key.write(&$0) }
            } else { reply(i, HCI.linkKeyDeny) }
        case 0x16:
            guard policy.allowLegacyPIN else { reply(i, HCI.pinDeny); drop(i, .legacyRefused, 0); return }
            guard c.mayPair, c.bond == nil else { reply(i, HCI.pinDeny); return }
            connections[i].pairing = true; connections[i].method = .legacyPIN
            if c.phase == .authenticating { enter(i, .pairing, within: 60_000) }
            ask(i, .enterPIN)
        case 0x32 where p.count >= 9:
            connections[i].remoteIO = p[6]; connections[i].remoteAuth = p[8]
        case 0x31:
            guard c.mayPair, c.bond == nil else {
                reply(i, HCI.capabilityDeny) { $0.u8(0x18) }
                drop(i, c.bond != nil ? .keyRejected : .pairingRefused, 0x18)
                return
            }
            let io = classicIO
            let mitm: UInt8 = io != 3 || policy.requireAuthentication ? 1 : 0
            let auth = (policy.bond && c.remoteAuth > 1 ? 4 : 0) | mitm
            connections[i].localAuth = auth; connections[i].pairing = true
            enter(i, .pairing, within: 60_000)
            reply(i, HCI.capabilityReply) { $0.u8(io); $0.u8(0); $0.u8(auth) }
        case 0x33 where p.count >= 10:
            guard c.pairing else { reply(i, HCI.confirmDeny); return }
            let v = Bytes.r32(p, 6) % 1_000_000
            let compare = classicIO == 1 && c.remoteIO == 1 && (c.localAuth | (c.remoteAuth == 0xff ? 0 : c.remoteAuth)) & 1 != 0
            if compare { connections[i].method = .numericComparison; ask(i, .compare(v)); return }
            connections[i].method = .justWorks
            if policy.requireAuthentication { reply(i, HCI.confirmDeny); return }
            if (policy.confirmJustWorks || c.incoming) && classicIO != 3 { ask(i, .consent) } else { reply(i, HCI.confirm) }
        case 0x34:
            guard c.pairing else { reply(i, HCI.passkeyDeny); return }
            connections[i].method = .enterPasskey
            ask(i, .enterPasskey)
        case 0x3b where p.count >= 10:
            guard c.pairing else { return }
            connections[i].method = .displayPasskey
            ask(i, .display(Bytes.r32(p, 6) % 1_000_000))
        case 0x35: reply(i, HCI.outOfBandDeny)
        case 0x36 where p.count >= 7:
            connections[i].ask = nil
            if p[0] != 0 && c.pairing { drop(i, .pairingFailed, p[0]) }
        case 0x18 where p.count >= 23: linkKey(i, BluetoothKey(Bytes.part(p, 6, 16)), type: p[22])
        default: break
        }
    }

    mutating func linkKey(_ i: Int, _ key: BluetoothKey, type: UInt8) {
        let c = connections[i]
        guard !key.isZero else { drop(i, .weakKey, type); return }
        if type == 6 {
            // A changed key keeps the strength of the one it replaces.
            guard var b = c.bond, c.usedStoredKey || c.encrypted else { drop(i, .protocolError, type); return }
            b.key = key
            connections[i].bond = b
            if c.encrypted { save(i) } else { connections[i].fresh = true }
            return
        }
        guard c.pairing else { drop(i, .pairingRefused, type); return }
        var b = BluetoothBond(address: c.peer)
        b.key = key; b.keyType = type
        switch type {
        case 0: guard policy.allowLegacyPIN && c.method == .legacyPIN else { drop(i, .legacyRefused, type); return }
        case 4, 7: break
        case 5, 8: b.authenticated = true
        default: drop(i, .weakKey, type); return // Unit and debug keys.
        }
        b.secureConnections = type >= 7
        if policy.requireAuthentication && !b.authenticated { drop(i, .weakKey, type); return }
        connections[i].bond = b; connections[i].fresh = true; connections[i].ask = nil
        if c.phase == .pairing && c.incoming { enter(i, .encrypting) }
    }

    // MARK: HID channels

    mutating func openClassic(_ i: Int) {
        connections[i].l2cap.requestFeatures(&queue)
        enter(i, .discovery)
        guard let c = connections[i].l2cap.connect(psm: L2CAP.sdp, &queue) else { drop(i, .noInput, 0); return }
        connections[i].sdp = c
        // Admit channels the device opened while security was pending.
        var k = 0
        while k < connections[i].l2cap.channels.count {
            let ch = connections[i].l2cap.channels[k]
            if ch.state == .waiting { connections[i].l2cap.answer(ch.local, result: 0, &queue) }
            k += 1
        }
    }

    mutating func requested(_ i: Int, _ c: UInt16, _ psm: UInt16) {
        let control = psm == L2CAP.hidControl
        let conn = connections[i]
        // The interrupt channel may only follow the control channel.
        guard conn.bond != nil || conn.mayPair, control ? conn.control == 0 : conn.control != 0 && conn.interrupt == 0 else {
            connections[i].l2cap.answer(c, result: 3, &queue); return
        }
        if control { connections[i].control = c } else { connections[i].interrupt = c }
        if conn.encrypted && conn.phase.rawValue >= BluetoothPhase.discovery.rawValue { connections[i].l2cap.answer(c, result: 0, &queue) }
        else if conn.phase == .idle && !conn.usedStoredKey { authenticate(i) }
    }

    mutating func sendClassic(_ i: Int, _ c: UInt16, _ n: Int) {
        if n > 0 { _ = connections[i].l2cap.send(c, Bytes.frozen(out, n), &queue) }
    }

    mutating func channelOpened(_ i: Int, _ c: UInt16) {
        if c == connections[i].sdp {
            let mtu = Int(connections[i].l2cap.channel(c)?.remoteMTU ?? 48)
            sendClassic(i, c, connections[i].browser.search(0x1124, mtu: mtu, into: out) ?? 0)
        } else if c == connections[i].control || c == connections[i].interrupt { progressClassic(i) }
    }

    mutating func channelClosed(_ i: Int, _ c: UInt16, _ why: UInt16) {
        let conn = connections[i]
        if c == conn.sdp {
            connections[i].sdp = 0
            if !conn.described { described(i, nil) }
        } else if c == conn.control || c == conn.interrupt {
            drop(i, conn.phase == .ready ? .none : .noInput, UInt8(truncatingIfNeeded: why))
        }
    }

    mutating func described(_ i: Int, _ rec: BluetoothHIDRecord?) {
        connections[i].described = true
        var ok = false
        if let rec {
            connections[i].subclass = rec.subclass; connections[i].bootable = rec.bootDevice
            if L2CAP.validPSM(rec.control, le: false) && L2CAP.validPSM(rec.interrupt, le: false) {
                connections[i].controlPSM = rec.control; connections[i].interruptPSM = rec.interrupt
            }
            ok = connections[i].input.load(rec.descriptor)
        }
        if !ok {
            let kind = (rec != nil ? UInt32(connections[i].subclass) : connections[i].classOfDevice) & 0xc0
            // Fall back to the boot protocol when the device offers it.
            guard kind != 0, rec == nil || connections[i].bootable, connections[i].input.loadBoot(keyboard: kind & 0x40 != 0) else {
                drop(i, .noInput, 0); return
            }
        }
        enter(i, .opening, within: connections[i].incoming ? 3000 : 30_000)
        progressClassic(i)
    }

    mutating func progressClassic(_ i: Int) {
        let c = connections[i]
        guard c.phase == .opening else { return }
        let controlOpen = c.l2cap.channel(c.control)?.state == .open, interruptOpen = c.l2cap.channel(c.interrupt)?.state == .open
        if controlOpen && interruptOpen {
            becomeReady(i)
            if c.input.boot {
                connections[i].hidDeadline = now + 5000
                sendClassic(i, c.control, connections[i].hid.setProtocol(boot: true, out))
            } else { readClassicBattery(i) }
            return
        }
        // A device that reconnected normally opens the channels itself.
        guard !c.incoming || c.hidDeadline == 1 else { return }
        if c.control == 0 {
            guard let ch = connections[i].l2cap.connect(psm: c.controlPSM, &queue) else { drop(i, .noInput, 0); return }
            connections[i].control = ch
        } else if controlOpen && c.interrupt == 0 {
            guard let ch = connections[i].l2cap.connect(psm: c.interruptPSM, &queue) else { drop(i, .noInput, 0); return }
            connections[i].interrupt = ch
        }
    }

    mutating func readClassicBattery(_ i: Int) {
        guard let f = connections[i].input.batteryField else { return }
        connections[i].hidDeadline = now + 5000
        let numbered = connections[i].input.layout?.numbered == true
        sendClassic(i, connections[i].control, connections[i].hid.getReport(f.kind, id: f.report, numbered: numbered, out))
    }

    mutating func classicData(_ i: Int, _ c: UInt16, _ p: UnsafeRawBufferPointer) {
        let conn = connections[i]
        guard conn.encrypted else { return }
        var input = conn.input
        if c == conn.sdp && conn.sdp != 0 {
            let n = connections[i].browser.receive(p, into: out)
            sendClassic(i, c, n)
            let s = connections[i].browser.state
            guard s == .done || s == .failed else { return }
            connections[i].sdp = 0
            connections[i].l2cap.disconnect(c, &queue)
            described(i, s == .done ? BluetoothHIDRecord(connections[i].browser.result) : nil)
        } else if c == conn.control && conn.control != 0 {
            let e = connections[i].hid.control(p, &input)
            connections[i].input = input
            if e == .unplugged {
                if let b = conn.bond { _ = keys.remove(b.address, random: false, lowEnergy: false); _ = updatePageScan() }
                drop(i, .none, 0)
            }
        } else if c == conn.interrupt && conn.interrupt != 0 && conn.phase == .ready {
            _ = conn.hid.interrupt(p, &input)
            connections[i].input = input
        }
    }
}
