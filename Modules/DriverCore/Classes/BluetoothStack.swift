public enum BluetoothPhase: UInt8 {
    case free
    /// Waiting for a reconnecting device to secure the link itself.
    case idle
    case features, authenticating, pairing, encrypting
    case discovery, opening, ready, closing
}

public enum BluetoothFailure: UInt8 {
    case none, connection, legacyRefused, pairingRefused, pairingFailed, keyRejected, encryption, weakKey, timeout, noInput, transport, protocolError
}

public enum BluetoothEvent: Equatable {
    case connected(handle: UInt16, peer: UInt64)
    case prompt(handle: UInt16)
    case bonded(handle: UInt16, peer: UInt64)
    case ready(handle: UInt16, kind: InputKind)
    /// `code` is the HCI status, SMP reason, or ATT error behind `failure`.
    case disconnected(handle: UInt16, peer: UInt64, failure: BluetoothFailure, code: UInt8)
    case connectFailed(peer: UInt64, code: UInt8)
    case fault(code: UInt8)
}

/// State of one connected device.
public struct BluetoothConnection {
    public internal(set) var handle: UInt16 = 0
    public internal(set) var peer: UInt64 = 0
    public internal(set) var random = false
    public internal(set) var lowEnergy = false
    public internal(set) var incoming = false
    public internal(set) var phase = BluetoothPhase.free
    /// Last phase reached before a failure.
    public internal(set) var reached = BluetoothPhase.free
    public internal(set) var failure = BluetoothFailure.none
    public internal(set) var code: UInt8 = 0
    public internal(set) var method = BluetoothPairingMethod.justWorks
    public internal(set) var encrypted = false
    public internal(set) var authenticated = false
    public internal(set) var classOfDevice: UInt32 = 0
    var appearance: UInt16 = 0
    var deadline: UInt64 = 0
    var mayPair = false
    var bond: BluetoothBond?
    var fresh = false
    var usedStoredKey = false
    var pairing = false
    var remoteIO: UInt8 = 0xff, remoteAuth: UInt8 = 0xff, localAuth: UInt8 = 0
    var ask: BluetoothPrompt?
    var sdp: UInt16 = 0, control: UInt16 = 0, interrupt: UInt16 = 0
    var controlPSM = L2CAP.hidControl, interruptPSM = L2CAP.hidInterrupt
    var described = false, bootable = false
    var subclass: UInt8 = 0
    var hidDeadline: UInt64 = 0
    var reassembler: L2CAPReassembler
    public internal(set) var l2cap: L2CAPLink
    public internal(set) var security: BluetoothSecurityManager
    public internal(set) var gatt: BluetoothGATTClient
    public internal(set) var hogp: BluetoothGATTInput
    public internal(set) var browser: BluetoothSDPClient
    public internal(set) var hid: BluetoothHIDHost
    public internal(set) var input: BluetoothInput

    init?(arena: inout StorageArena, listeners: FixedList<L2CAPListener>) {
        reassembler = L2CAPReassembler(buffer: arena.bytes(1100))
        guard let l = L2CAPLink(arena: &arena, mtu: 1024, listeners: listeners),
              let s = BluetoothSecurityManager(workspace: arena.bytes(BluetoothSecurityManager.workspaceBytes)),
              let g = BluetoothGATTClient(arena: &arena), let h = BluetoothGATTInput(arena: &arena),
              let i = BluetoothInput(arena: &arena) else { return nil }
        l2cap = l; security = s; gatt = g; hogp = h; input = i
        browser = BluetoothSDPClient(buffer: arena.bytes(2048))
        hid = BluetoothHIDHost(reply: arena.bytes(128))
        guard !arena.exhausted else { return nil }
    }

    public var prompt: BluetoothPrompt? { lowEnergy ? security.prompt : ask }
    public var battery: UInt8? { input.battery }
    var live: Bool { phase != .free && phase != .closing }

    mutating func advanceGATT(_ out: UnsafeMutableRawBufferPointer) -> Int { hogp.advance(&gatt, &input, out) }

    mutating func clear() {
        phase = .free; reached = .free; failure = .none; code = 0; method = .justWorks
        encrypted = false; authenticated = false; classOfDevice = 0; appearance = 0; deadline = 0
        mayPair = false; bond = nil; fresh = false; usedStoredKey = false; pairing = false
        remoteIO = 0xff; remoteAuth = 0xff; localAuth = 0; ask = nil
        sdp = 0; control = 0; interrupt = 0; controlPSM = L2CAP.hidControl; interruptPSM = L2CAP.hidInterrupt
        described = false; bootable = false; subclass = 0; hidDeadline = 0; incoming = false
        reassembler.reset(); security.reset(); gatt.reset(); hogp.reset(); browser.reset(); hid.reset(); input.reset()
    }
}

/// Bluetooth host for keyboards and mice: pairing, bonding, reconnection,
/// and input over both classic and LE links.
public struct BluetoothStack<T: HCITransport, C: DriverClock, K: BluetoothKeyStore, R: RandomSource>: InputSource {
    public var host: BluetoothHost<T, C>
    public var keys: K
    public var random: R
    public var policy: BluetoothSecurityPolicy
    public internal(set) var connections: FixedList<BluetoothConnection>
    var queue: L2CAPTransmitQueue
    var events: FixedQueue<BluetoothEvent>
    var signals: FixedQueue<InputSignal>
    let packet: UnsafeMutableRawBufferPointer
    let out: UnsafeMutableRawBufferPointer
    var now: UInt64 = 0
    var lastKind = InputKind.unknown
    /// Connection attempt in progress.
    public internal(set) var connecting: BluetoothPeer?
    var connectBy: UInt64 = 0
    var background = false
    var accepted: (address: UInt64, cod: UInt32)?
    /// Reconnect to bonded devices on their own.
    public internal(set) var reconnecting = false
    var scanning = false
    var userScan = false
    var retryAfter: UInt64 = 0
    public var connectTimeout: UInt64 = 15_000
    public private(set) var started = false

    /// Arena bytes needed for `n` simultaneous connections.
    public static func memory(connections n: Int) -> Int { 24_000 + n * 25_000 }

    public init?(host: BluetoothHost<T, C>, keys: K, random: R, policy: BluetoothSecurityPolicy = BluetoothSecurityPolicy(),
                 arena: inout StorageArena, connections n: Int = 4) {
        self.host = host; self.keys = keys; self.random = random; self.policy = policy
        queue = L2CAPTransmitQueue(storage: arena.bytes(8192))
        events = FixedQueue(arena.table(BluetoothEvent.self, 32))
        signals = FixedQueue(arena.table(InputSignal.self, 256))
        packet = arena.bytes(1100); out = arena.bytes(300)
        let routed = arena.bytes(8192)
        var listeners = FixedList(arena.table(L2CAPListener.self, 2))
        listeners.append(L2CAPListener(psm: L2CAP.hidControl, deferred: true))
        listeners.append(L2CAPListener(psm: L2CAP.hidInterrupt, deferred: true))
        connections = FixedList(arena.table(BluetoothConnection.self, n))
        var i = 0
        while i < n {
            guard let c = BluetoothConnection(arena: &arena, listeners: listeners) else { return nil }
            connections.append(c); i += 1
        }
        guard n > 0, !arena.exhausted else { return nil }
        self.host.routeEvents(storage: routed)
    }

    /// Brings the controller up and enables reconnection of bonded devices.
    public mutating func start(name: StaticString = "SwiftOS") -> DriverStatus {
        started = false
        if !host.ready { let s = host.initialize(); guard s == .success else { return s } }
        let s = host.configure(name: name)
        guard s == .success else { return s }
        var i = 0
        while i < connections.count { connections[i].clear(); i += 1 }
        connecting = nil; scanning = false; userScan = false; accepted = nil
        started = true
        tick()
        return setReconnect(true)
    }

    mutating func tick() {
        let rate = max(host.clock.ticksPerSecond, 1000)
        now = host.clock.now() / (rate / 1000)
    }

    mutating func post(_ e: BluetoothEvent) { _ = events.push(e) }
    public mutating func nextEvent() -> BluetoothEvent? { events.pop() }

    func slot(_ h: UInt16) -> Int? { connections.firstIndex { $0.phase != .free && $0.handle == h } }
    func slot(peer: UInt64, le: Bool = false) -> Int? { connections.firstIndex { $0.phase != .free && $0.peer == peer && $0.lowEnergy == le } }
    public func connection(_ h: UInt16) -> BluetoothConnection? { slot(h).map { connections[$0] } }

    // MARK: Control

    public mutating func discover(_ on: Bool) -> DriverStatus {
        guard started else { return .notReady }
        if on && connecting != nil {
            guard background else { return .busy }
            cancelAttempt()
        }
        stopScan()
        let s = host.discover(on)
        userScan = on && s == .success
        return s
    }

    /// Connects to a device, pairing first when no bond exists.
    public mutating func connect(_ p: BluetoothPeer) -> DriverStatus {
        guard started else { return .notReady }
        if slot(peer: p.address, le: p.lowEnergy) != nil { return .invalidArgument }
        if connecting != nil { guard background else { return .busy }; cancelAttempt() }
        guard connections.firstIndex({ $0.phase == .free }) != nil else { return .exhausted }
        tick()
        stopScan()
        if userScan { _ = host.discover(false); userScan = false }
        let s = host.connect(p)
        guard s == .success else { return s }
        connecting = p; background = false; connectBy = now + connectTimeout
        return s
    }

    mutating func cancelAttempt() {
        guard let p = connecting else { return }
        connecting = nil
        // The controller reports the cancelled attempt; swallow it.
        if host.cancelConnection(p) == .success { cancelled = p }
    }
    var cancelled: BluetoothPeer?

    public mutating func disconnect(_ h: UInt16) -> DriverStatus {
        guard let i = slot(h) else { return .invalidArgument }
        drop(i, .none, 0)
        return .success
    }

    /// Removes a bond and closes its link.
    public mutating func forget(_ address: UInt64, random r: Bool = false, lowEnergy le: Bool = false) -> DriverStatus {
        guard let b = keys.find(address, random: r, lowEnergy: le) else { return .invalidArgument }
        if let i = connections.firstIndex({ $0.live && $0.lowEnergy == le && ($0.peer == address || $0.bond?.address == b.address) }) { drop(i, .none, 0) }
        return keys.remove(b.address, random: b.random, lowEnergy: le)
    }

    public mutating func setReconnect(_ on: Bool) -> DriverStatus {
        guard started else { return .notReady }
        reconnecting = on
        if !on { stopScan() }
        return updatePageScan()
    }

    mutating func updatePageScan() -> DriverStatus {
        guard host.info.supportsClassic else { return .success }
        var any = policy.acceptRemotePairing
        var i = 0
        while i < keys.count { if keys.bond(at: i)?.lowEnergy == false { any = true }; i += 1 }
        return host.setConnectable(reconnecting && any)
    }

    mutating func stopScan() {
        guard scanning else { return }
        _ = host.command(HCI.leSetScanEnable) { $0.u8(0); $0.u8(0) }
        scanning = false
    }

    /// Scans passively while a bonded LE device is away.
    mutating func updateScan() {
        guard host.info.supportsLE else { return }
        var want = false
        if reconnecting && !userScan && connecting == nil && now >= retryAfter && connections.firstIndex({ $0.phase == .free }) != nil {
            var i = 0
            while i < keys.count && !want {
                if let b = keys.bond(at: i), b.lowEnergy, connections.firstIndex({ $0.phase != .free && $0.bond?.address == b.address && $0.lowEnergy }) == nil { want = true }
                i += 1
            }
        }
        if !want { stopScan(); return }
        guard !scanning else { return }
        var s = host.command(HCI.leSetScanParameters) { w in w.u8(0); w.u16(0x60); w.u16(0x30); w.u8(0); w.u8(0) }
        if s == .success { s = host.command(HCI.leSetScanEnable) { w in w.u8(1); w.u8(0) } }
        scanning = s == .success
        if !scanning { retryAfter = now + 5000 }
    }

    // MARK: User confirmation

    /// The first pairing question waiting for the user.
    public var prompt: (handle: UInt16, peer: UInt64, prompt: BluetoothPrompt)? {
        var i = 0
        while i < connections.count {
            if connections[i].live, let p = connections[i].prompt { return (connections[i].handle, connections[i].peer, p) }
            i += 1
        }
        return nil
    }

    public mutating func confirm(_ h: UInt16, _ accept: Bool) -> DriverStatus {
        guard let i = slot(h), connections[i].live else { return .invalidArgument }
        tick()
        defer { settle(i) }
        if connections[i].lowEnergy { return connections[i].security.answer(accept: accept, &random, &queue) }
        return confirmClassic(i, accept)
    }

    public mutating func enterPasskey(_ h: UInt16, _ passkey: UInt32) -> DriverStatus {
        guard let i = slot(h), connections[i].live else { return .invalidArgument }
        guard passkey < 1_000_000 else { return .invalidArgument }
        tick()
        defer { settle(i) }
        if connections[i].lowEnergy { return connections[i].security.enter(passkey: passkey, &random, &queue) }
        guard connections[i].ask == .enterPasskey else { return .notReady }
        connections[i].ask = nil
        return reply(i, HCI.passkeyReply) { $0.u32(passkey) }
    }

    // MARK: Input

    public var kind: InputKind {
        if lastKind != .unknown { return lastKind }
        return connections.firstIndex { $0.phase == .ready }.map { connections[$0].input.kind } ?? .unknown
    }

    public mutating func next() -> InputSignal? {
        if signals.count == 0 { poll() }
        return signals.pop()
    }

    mutating func drain(_ i: Int) {
        while !signals.isFull, let s = connections[i].input.next() { _ = signals.push(s); lastKind = connections[i].input.kind }
    }

    public func battery(_ h: UInt16) -> UInt8? { connection(h)?.battery }

    /// Asks the device for its charge. The value appears in `battery(_:)`.
    public mutating func refreshBattery(_ h: UInt16) -> DriverStatus {
        guard let i = slot(h), connections[i].phase == .ready else { return .notReady }
        tick()
        if connections[i].lowEnergy {
            guard connections[i].hogp.refreshBattery() else { return connections[i].hogp.step == .refresh ? .busy : .unsupported }
            pumpGATT(i)
        } else {
            guard connections[i].input.batteryField != nil else { return .unsupported }
            guard !connections[i].hid.isBusy else { return .busy }
            readClassicBattery(i)
        }
        queue.flush(&host)
        return .success
    }

    /// Sends an output report, such as keyboard LEDs.
    public mutating func output(_ h: UInt16, id: UInt8 = 0, _ body: UnsafeRawBufferPointer) -> DriverStatus {
        guard let i = slot(h), connections[i].phase == .ready else { return .notReady }
        let s: DriverStatus
        if connections[i].lowEnergy {
            var g = connections[i].gatt
            let n = connections[i].hogp.output(&g, id: id, body, out)
            connections[i].gatt = g
            guard n > 0 else { return .unsupported }
            s = connections[i].l2cap.send(L2CAP.attributes, Bytes.frozen(out, n), &queue)
        } else {
            let boot = connections[i].input.boot
            let n = BluetoothHIDHost.output(id: boot ? 1 : id, numbered: boot || connections[i].input.layout?.numbered == true, body, out)
            guard n > 0 else { return .invalidArgument }
            let c = connections[i].interrupt
            s = connections[i].l2cap.send(c, Bytes.frozen(out, n), &queue)
        }
        queue.flush(&host)
        return s
    }

    // MARK: Service loop

    public mutating func poll() {
        guard started else { return }
        tick()
        var budget = 64
        while budget > 0 {
            budget -= 1
            queue.flush(&host)
            guard let p = host.next(into: packet) else { break }
            switch p {
            case .event(let n): event(Bytes.frozen(packet, n))
            case .data(let h, let first, let n):
                guard let i = slot(h), connections[i].live else { continue }
                connections[i].l2cap.expire(now: now, &queue)
                guard let (cid, frame) = connections[i].reassembler.push(Bytes.frozen(packet, n), first: first) else { continue }
                let got = connections[i].l2cap.receive(cid, frame, &queue)
                channels(i)
                if let got, connections[i].live { data(i, got.channel, got.payload) }
                settle(i)
            }
        }
        guard started else { return }
        if let p = connecting, now >= connectBy {
            cancelAttempt()
            if background { retryAfter = now + 2000 } else { post(.connectFailed(peer: p.address, code: 0x08)) }
        }
        var i = 0
        while i < connections.count {
            if connections[i].live { timers(i); settle(i) }
            else if connections[i].phase == .closing && now >= connections[i].deadline { closed(i, 0x16) }
            i += 1
        }
        queue.flush(&host)
        updateScan()
    }

    mutating func timers(_ i: Int) {
        connections[i].l2cap.expire(now: now, &queue)
        channels(i)
        guard connections[i].live else { return }
        if connections[i].lowEnergy {
            connections[i].security.expire(now: now, &queue)
            connections[i].gatt.expire(now: now)
            pumpGATT(i)
        } else if connections[i].hid.isBusy && now >= connections[i].hidDeadline { connections[i].hid.abandon() }
        let c = connections[i]
        guard c.live, c.phase != .ready, c.deadline != 0, now >= c.deadline else { return }
        if c.phase == .idle { authenticate(i) }
        else if c.phase == .opening && c.incoming && c.hidDeadline == 0 && (c.control == 0 || c.interrupt == 0) {
            connections[i].hidDeadline = 1
            enter(i, .opening)
            progressClassic(i)
        } else { drop(i, .timeout, 0) }
    }

    mutating func enter(_ i: Int, _ p: BluetoothPhase, within ms: UInt64 = 30_000) {
        connections[i].phase = p; connections[i].reached = p
        connections[i].deadline = p == .ready ? 0 : now + ms
    }

    mutating func drop(_ i: Int, _ f: BluetoothFailure, _ code: UInt8) {
        guard connections[i].live else { return }
        connections[i].failure = f; connections[i].code = code
        connections[i].phase = .closing; connections[i].deadline = now + 5000
        connections[i].ask = nil
        connections[i].input.releaseAll()
        drain(i)
        let reason: UInt8 = f == .none || f == .noInput || f == .timeout ? 0x13 : 0x05
        if host.disconnect(connections[i].handle, reason: reason) != .success { closed(i, reason) }
    }

    mutating func closed(_ i: Int, _ reason: UInt8) {
        let c = connections[i]
        connections[i].input.releaseAll()
        drain(i)
        queue.purge(c.handle)
        if c.lowEnergy && c.failure != .none { retryAfter = now + 5000 }
        post(.disconnected(handle: c.handle, peer: c.peer, failure: c.failure, code: c.failure == .none ? reason : c.code))
        connections[i].clear()
        connections[i].reached = c.reached; connections[i].failure = c.failure; connections[i].code = c.code
    }

    // MARK: HCI events

    mutating func event(_ e: UnsafeRawBufferPointer) {
        let p = Bytes.rest(e, from: 2)
        let h = Bytes.r16(p, 1) & 0xfff
        switch e[0] {
        case 0x03 where p.count >= 11:
            let a = BluetoothAddress.read(p, 3)
            if p[0] == 0 { if p[9] == 1 { opened(h, a) } } else { failedAttempt(a, le: false, p[0]) }
        case 0x04 where p.count >= 10: connectionRequest(BluetoothAddress.read(p, 0), cod: Bytes.r32(p, 6) & 0xff_ffff, type: p[9])
        case 0x05 where p.count >= 4 && p[0] == 0:
            if let i = slot(h) { closed(i, p[3]) }
        case 0x06 where p.count >= 3:
            if let i = slot(h), connections[i].live, !connections[i].lowEnergy { authenticationDone(i, p[0]) }
        case 0x08 where p.count >= 4:
            if let i = slot(h), connections[i].live { encryptionChanged(i, status: p[0], on: p[3] != 0) }
        case 0x30 where p.count >= 3:
            if let i = slot(h), connections[i].live, p[0] != 0 { drop(i, .encryption, p[0]) }
        case 0x0b where p.count >= 11:
            if let i = slot(h), connections[i].phase == .features { remoteFeatures(i, p[0], Bytes.r64(p, 3)) }
        case 0x23 where p.count >= 13:
            if let i = slot(h), connections[i].phase == .features { featuresKnown(i, ssp: p[0] == 0 && p[5] & 1 != 0) }
        case 0x10:
            var i = 0
            while i < connections.count { if connections[i].phase != .free { connections[i].failure = .transport; closed(i, 0) }; i += 1 }
            connecting = nil; started = false
            post(.fault(code: Bytes.r8(p, 0)))
        case 0x16, 0x17, 0x18, 0x31...0x36, 0x3b:
            if p.count >= 6 { pairingEvent(e[0], p) }
        case 0x3e: leEvent(p)
        default: break
        }
    }

    mutating func leEvent(_ p: UnsafeRawBufferPointer) {
        switch Bytes.r8(p, 0) {
        case 0x01 where p.count >= 19, 0x0a where p.count >= 31:
            if p[1] == 0 { opened(Bytes.r16(p, 2) & 0xfff, BluetoothAddress.read(p, 6)) }
            else { failedAttempt(nil, le: true, p[1]) }
        case 0x02 where scanning && connecting == nil:
            var k = 0, o = 2
            while k < Int(Bytes.r8(p, 1)) && o + 10 <= p.count {
                let n = Int(p[o + 8])
                guard o + 10 + n <= p.count else { break }
                let a = BluetoothAddress.read(p, o + 2), r = p[o + 1] & 1 != 0
                if p[o] <= 1, let b = keys.find(a, random: r, lowEnergy: true),
                   connections.firstIndex({ $0.phase != .free && $0.lowEnergy && $0.bond?.address == b.address }) == nil {
                    stopScan()
                    let peer = BluetoothPeer(address: a, random: r, lowEnergy: true, connectable: true, rssi: 0)
                    if host.connect(peer) == .success { connecting = peer; background = true; connectBy = now + 5000 }
                    else { retryAfter = now + 5000 }
                    return
                }
                o += 10 + n; k += 1
            }
        case 0x05 where p.count >= 13:
            // Only a peripheral is asked for a key this way.
            let h = Bytes.r16(p, 1)
            _ = host.command(HCI.leKeyDeny) { $0.u16(h) }
        case 0x06 where p.count >= 11:
            let h = Bytes.r16(p, 1), want = BluetoothLEParameters(p, 3)
            if want.isValid { _ = host.command(HCI.leParametersReply) { want.write(&$0, h) } }
            else { _ = host.command(HCI.leParametersDeny) { $0.u16(h); $0.u8(0x3b) } }
        default: break
        }
    }

    mutating func failedAttempt(_ a: UInt64?, le: Bool, _ status: UInt8) {
        if let a, accepted?.address == a { accepted = nil }
        if let c = cancelled, c.lowEnergy == le, a == nil || a == c.address { cancelled = nil; return }
        guard let p = connecting, p.lowEnergy == le, a == nil || a == p.address else { return }
        connecting = nil
        if background { retryAfter = now + 2000 } else { post(.connectFailed(peer: p.address, code: status)) }
    }

    mutating func opened(_ h: UInt16, _ a: UInt64) {
        guard let l = host.link(h) else { _ = host.command(HCI.disconnect) { $0.u16(h); $0.u8(0x0d) }; return }
        var attempt = connecting
        if let p = attempt, p.lowEnergy != l.lowEnergy || p.address != a { attempt = nil }
        if let c = cancelled, c.address == a, c.lowEnergy == l.lowEnergy { cancelled = nil }
        if attempt != nil { connecting = nil }
        var incoming = false
        if let acc = accepted, !l.lowEnergy, acc.address == a { incoming = true }
        guard attempt != nil || incoming, !l.peripheral, let i = connections.firstIndex({ $0.phase == .free }) else {
            if incoming { accepted = nil }
            _ = host.disconnect(h, reason: 0x0d)
            return
        }
        connections[i].clear()
        connections[i].handle = h; connections[i].peer = a; connections[i].random = l.random
        connections[i].lowEnergy = l.lowEnergy; connections[i].incoming = incoming
        connections[i].l2cap.attach(h, lowEnergy: l.lowEnergy)
        connections[i].l2cap.fixedChannels = l.lowEnergy ? 1 << 4 | 1 << 6 : 0
        connections[i].l2cap.expire(now: now, &queue)
        connections[i].gatt.expire(now: now)
        let b = keys.find(a, random: l.random, lowEnergy: l.lowEnergy)
        connections[i].bond = b
        if let attempt {
            connections[i].classOfDevice = attempt.classOfDevice != 0 ? attempt.classOfDevice : b?.classOfDevice ?? 0
            connections[i].appearance = attempt.appearance != 0 ? attempt.appearance : b?.appearance ?? 0
            connections[i].mayPair = !background && b == nil
        } else {
            connections[i].classOfDevice = accepted?.cod ?? 0
            connections[i].mayPair = policy.acceptRemotePairing && b == nil
            accepted = nil
        }
        enter(i, .idle)
        post(.connected(handle: h, peer: a))
        if l.lowEnergy { secureLE(i) }
        else if incoming { enter(i, .idle, within: 3000) }
        else { authenticate(i) }
    }

    mutating func encryptionChanged(_ i: Int, status: UInt8, on: Bool) {
        if status != 0 {
            drop(i, connections[i].usedStoredKey && (status == 0x05 || status == 0x06) ? .keyRejected : .encryption, status)
            return
        }
        guard on else {
            // Encryption must never fall away under an input session.
            if connections[i].encrypted { connections[i].encrypted = false; drop(i, .encryption, 0) }
            return
        }
        guard !connections[i].encrypted else { return }
        if connections[i].lowEnergy { encryptedLE(i) } else { encryptedClassic(i) }
    }

    mutating func secured(_ i: Int) {
        connections[i].encrypted = true
        let auth = connections[i].bond?.authenticated ?? false, size = connections[i].bond?.keyBytes ?? 16
        connections[i].authenticated = auth
        host.update(connections[i].handle) { $0.authenticated = auth; if $0.keyBytes == 0 { $0.keyBytes = size } }
    }

    mutating func save(_ i: Int) {
        guard var b = connections[i].bond, policy.bond else { return }
        b.classOfDevice = connections[i].classOfDevice; b.appearance = connections[i].appearance
        connections[i].bond = b
        if keys.save(b) == .success {
            post(.bonded(handle: connections[i].handle, peer: b.address))
            if !b.lowEnergy { _ = updatePageScan() }
        }
    }

    // MARK: LE

    mutating func secureLE(_ i: Int) {
        let c = connections[i]
        if let b = c.bond {
            guard b.secureConnections || policy.allowLegacyLE else { drop(i, .legacyRefused, 0); return }
            guard b.keyBytes >= policy.minimumKeyBytes, b.authenticated || !policy.requireAuthentication else { drop(i, .weakKey, 0); return }
            connections[i].usedStoredKey = true
            enter(i, .encrypting)
            if host.startEncryption(c.handle, key: b.key, random: b.randomizer, diversifier: b.diversifier) != .success { drop(i, .encryption, host.lastError) }
            return
        }
        guard c.mayPair else { drop(i, .pairingRefused, 0); return }
        enter(i, .pairing, within: 120_000)
        connections[i].security.start(handle: c.handle, local: host.info.address, peer: c.peer, peerRandom: c.random, policy: policy, now: now, &queue)
    }

    mutating func encryptedLE(_ i: Int) {
        guard connections[i].phase == .encrypting else { drop(i, .protocolError, 0); return }
        if connections[i].usedStoredKey { secured(i); startGATT(i); return }
        connections[i].encrypted = true
        connections[i].security.encrypted(now: now, &random, &queue)
        settle(i)
    }

    /// Follows up on progress of the security manager.
    mutating func settle(_ i: Int) {
        defer { queue.flush(&host) }
        guard connections[i].live else { return }
        drain(i)
        guard connections[i].lowEnergy else { return }
        let s = connections[i].security
        switch s.state {
        case .failed: drop(i, s.reason == BluetoothSecurityManager.Reason.timeout ? .timeout : .pairingFailed, s.reason)
        case .encrypting where connections[i].phase == .pairing:
            connections[i].method = s.method
            enter(i, .encrypting)
            if host.startEncryption(connections[i].handle, key: s.sessionKey) != .success { drop(i, .encryption, host.lastError) }
        case .done:
            connections[i].method = s.method
            connections[i].bond = s.bond
            connections[i].security.reset()
            secured(i)
            if s.bonded { save(i) }
            startGATT(i)
        default:
            if s.active {
                connections[i].method = s.method
                if s.prompt != connections[i].ask {
                    connections[i].ask = s.prompt
                    if s.prompt != nil { post(.prompt(handle: connections[i].handle)) }
                }
            }
        }
    }

    mutating func startGATT(_ i: Int) {
        enter(i, .discovery, within: 60_000)
        connections[i].hogp.start()
        pumpGATT(i)
    }

    mutating func pumpGATT(_ i: Int) {
        guard connections[i].phase == .discovery || connections[i].phase == .ready else { return }
        var k = 0
        while k < 8 {
            k += 1
            let n = connections[i].advanceGATT(out)
            if n > 0 { _ = connections[i].l2cap.send(L2CAP.attributes, Bytes.frozen(out, n), &queue) }
            // A write without response leaves the client idle, so carry on.
            if n == 0 || connections[i].gatt.isBusy { break }
        }
        if connections[i].phase == .discovery {
            if connections[i].hogp.isReady { becomeReady(i) }
            else if connections[i].hogp.step == .failed {
                let e = connections[i].hogp.error
                drop(i, e == 0xfe ? .timeout : BluetoothATT.needsSecurity(e) ? .weakKey : .noInput, e)
            }
        }
    }

    mutating func becomeReady(_ i: Int) {
        enter(i, .ready)
        post(.ready(handle: connections[i].handle, kind: connections[i].input.kind))
    }

    // MARK: L2CAP traffic

    mutating func data(_ i: Int, _ cid: UInt16, _ p: UnsafeRawBufferPointer) {
        guard connections[i].lowEnergy else { classicData(i, cid, p); return }
        if cid == L2CAP.security {
            if connections[i].security.active { connections[i].security.receive(p, now: now, &random, &queue) }
            // A security request is already being served or was served.
            return
        }
        guard cid == L2CAP.attributes, p.count > 0 else { return }
        if p[0] == BluetoothATT.notify || p[0] == BluetoothATT.indicate {
            guard p.count >= 3 else { return }
            if p[0] == BluetoothATT.indicate { out[0] = BluetoothATT.confirm; _ = connections[i].l2cap.send(cid, Bytes.frozen(out, 1), &queue) }
            let hogp = connections[i].hogp
            if connections[i].encrypted { hogp.notified(Bytes.r16(p, 1), Bytes.rest(p, from: 3), &connections[i].input) }
            return
        }
        var n = connections[i].gatt.serve(p, out)
        if n == 0 { n = connections[i].gatt.receive(p, out) }
        if n > 0 { _ = connections[i].l2cap.send(cid, Bytes.frozen(out, n), &queue) }
        pumpGATT(i)
    }

    mutating func channels(_ i: Int) {
        while connections[i].live, let e = connections[i].l2cap.nextEvent() {
            switch e {
            case .parameters(let want): _ = host.updateConnection(connections[i].handle, want)
            case .requested(let c, let psm): requested(i, c, psm)
            case .opened(let c, _): channelOpened(i, c)
            case .closed(let c, _, let why): channelClosed(i, c, why)
            }
        }
    }
}
