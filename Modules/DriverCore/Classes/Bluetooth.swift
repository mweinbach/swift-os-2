/// Bluetooth addresses are packed big-endian in the low 48 bits, like
/// network addresses. HCI carries them least significant byte first.
public enum BluetoothAddress {
    public static func read(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt64 {
        var v: UInt64 = 0, i = 0
        while i < 6 { v |= UInt64(Bytes.r8(b, o + i)) << UInt64(i * 8); i += 1 }
        return v
    }
    public static func write(_ a: UInt64, _ w: inout ByteWriter) { w.put(a & 0xffff_ffff_ffff, 6) }
}

public enum HCIPacketType: UInt8 { case command = 1, acl = 2, sco = 3, event = 4, iso = 5 }

public protocol HCITransport {
    mutating func send(_ type: HCIPacketType, _ packet: UnsafeRawBufferPointer) -> DriverStatus
    mutating func receive(into out: UnsafeMutableRawBufferPointer) -> (type: HCIPacketType, length: Int)?
}

public enum HCI {
    public static let disconnect: UInt16 = 0x0406
    public static let inquiry: UInt16 = 0x0401
    public static let setEventMask: UInt16 = 0x0c01
    public static let reset: UInt16 = 0x0c03
    public static let readVersion: UInt16 = 0x1001
    public static let readFeatures: UInt16 = 0x1003
    public static let readBufferSize: UInt16 = 0x1005
    public static let readAddress: UInt16 = 0x1009
    public static let leSetEventMask: UInt16 = 0x2001
    public static let leReadBufferSize: UInt16 = 0x2002
    public static let leSetScanParameters: UInt16 = 0x200b
    public static let leSetScanEnable: UInt16 = 0x200c
    public static let leCreateConnection: UInt16 = 0x200d
    public static let leCancelConnection: UInt16 = 0x200e

    public static func command(_ op: UInt16, _ params: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard params.count <= 255 else { return nil }
        var w = ByteWriter(out)
        w.u16(op); w.u8(UInt8(params.count)); w.raw(params)
        return w.result
    }

    /// Total packet length once the header is present.
    public static func length(_ type: HCIPacketType, _ b: UnsafeRawBufferPointer) -> Int? {
        switch type {
        case .command: return b.count >= 3 ? 3 + Int(b[2]) : nil
        case .acl: return b.count >= 4 ? 4 + Int(Bytes.r16(b, 2)) : nil
        case .sco: return b.count >= 3 ? 3 + Int(b[2]) : nil
        case .event: return b.count >= 2 ? 2 + Int(b[1]) : nil
        case .iso: return b.count >= 4 ? 4 + Int(Bytes.r16(b, 2) & 0x3fff) : nil
        }
    }
}

/// H4 framing over a UART. Single-byte in-band sleep signals between
/// packets are kept for the vendor layer.
public struct H4Transport<Port: SerialPortDriver>: HCITransport {
    public var port: Port
    let buffer: UnsafeMutableRawBufferPointer
    var filled = 0
    var type: HCIPacketType?
    public private(set) var signal: UInt8 = 0
    public private(set) var discarded = 0
    public var spinLimit = 1_000_000
    /// Longest packet believed to be genuine. An oversized packet up to
    /// this length is skipped whole; a longer one is taken for line noise.
    public var skipLimit = 2048
    var skipping = 0
    /// Return from `receive` at each signal so that none is overwritten.
    var stopsAtSignal = false

    public init?(port: Port, buffer: UnsafeMutableRawBufferPointer) {
        guard buffer.count >= 260 else { return nil }
        self.port = port; self.buffer = buffer
    }

    public mutating func put(_ b: UInt8) -> Bool {
        var n = 0
        while !port.write(b) { n += 1; if n > spinLimit { return false } }
        return true
    }

    public mutating func send(_ type: HCIPacketType, _ packet: UnsafeRawBufferPointer) -> DriverStatus {
        guard put(type.rawValue) else { return .timedOut }
        var i = 0, spins = 0
        while i < packet.count {
            let n = port.write(Bytes.rest(packet, from: i))
            if n > 0 { i += n; spins = 0 } else { spins += 1; if spins > spinLimit { return .timedOut } }
        }
        return .success
    }

    public mutating func takeSignal() -> UInt8 { defer { signal = 0 }; return signal }

    /// Forgets a partial packet, as after a change of line speed.
    public mutating func resynchronize() { type = nil; filled = 0; skipping = 0 }

    public mutating func receive(into out: UnsafeMutableRawBufferPointer) -> (type: HCIPacketType, length: Int)? {
        while let b = port.read() {
            if skipping > 0 { skipping -= 1; continue }
            guard let t = type else {
                if let t = HCIPacketType(rawValue: b) { type = t; filled = 0 }
                else if b >= 0xfc { signal = b; if stopsAtSignal { return nil } }
                else { discarded += 1 }
                continue
            }
            buffer[filled] = b
            filled += 1
            guard let total = HCI.length(t, Bytes.frozen(buffer, filled)) else { continue }
            if total > buffer.count {
                // The body must be consumed, or its bytes would be read as headers.
                if total <= skipLimit { skipping = total - filled }
                type = nil; filled = 0; discarded += 1
                continue
            }
            if filled == total {
                type = nil
                guard total <= out.count else { discarded += 1; continue }
                Bytes.copy(Bytes.frozen(buffer, total), into: out)
                return (t, total)
            }
        }
        return nil
    }
}

public struct BluetoothControllerInfo: Equatable {
    public var hciVersion: UInt8 = 0
    public var manufacturer: UInt16 = 0
    public var address: UInt64 = 0
    public var features: UInt64 = 0
    public var aclBytes: UInt16 = 0
    public var aclCredits: UInt16 = 0
    public var leBytes: UInt16 = 0
    public var leCredits: UInt16 = 0
    public var leFeatures: UInt64 = 0
    /// Whether Read Encryption Key Size and Secure Connections host support work.
    public var readsKeySize = false
    public var secureConnections = false
    public init() {}
    public var supportsLE: Bool { features & (1 << 38) != 0 }
    public var supportsClassic: Bool { features & (1 << 37) == 0 }
}

public struct BluetoothPeer: Equatable {
    public var address: UInt64
    public var random: Bool
    public var lowEnergy: Bool
    public var connectable: Bool
    public var rssi: Int8
    public var classOfDevice: UInt32 = 0
    public var appearance: UInt16 = 0
    var nameWords: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    public var nameLength = 0
    /// Advertising data listed the HID service.
    public var advertisesHID = false
    public var pageScanMode: UInt8 = 1
    public var clockOffset: UInt16 = 0

    public init(address: UInt64, random: Bool, lowEnergy: Bool, connectable: Bool, rssi: Int8) {
        self.address = address; self.random = random; self.lowEnergy = lowEnergy
        self.connectable = connectable; self.rssi = rssi
    }

    public static func == (a: BluetoothPeer, b: BluetoothPeer) -> Bool { a.address == b.address && a.random == b.random }

    public func withName<R>(_ body: (UnsafeRawBufferPointer) -> R) -> R {
        withUnsafeBytes(of: nameWords) { body(Bytes.part($0, 0, nameLength)) }
    }

    /// Picks the name and appearance out of advertising data.
    public mutating func parse(_ ad: UnsafeRawBufferPointer) {
        var o = 0
        while o < ad.count {
            let n = Int(ad[o])
            guard n > 0, n < ad.count - o else { return }
            let d = Bytes.part(ad, o + 2, n - 1)
            switch ad[o + 1] {
            case 0x08, 0x09:
                if ad[o + 1] == 0x09 || nameLength == 0 {
                    nameLength = min(d.count, 32)
                    withUnsafeMutableBytes(of: &nameWords) { _ = Bytes.copy(Bytes.part(d, 0, min(d.count, 32)), into: $0) }
                }
            case 0x19: appearance = Bytes.r16(d, 0)
            case 0x02, 0x03:
                var i = 0
                while i + 1 < d.count { if Bytes.r16(d, i) == 0x1812 || Bytes.r16(d, i) == 0x1124 { advertisesHID = true }; i += 2 }
            default: break
            }
            o += n + 1
        }
    }

    /// Whether discovery data suggests a keyboard, mouse, or other input device.
    public var isInputDevice: Bool {
        advertisesHID || appearance >> 6 == 0x0f || (classOfDevice >> 8) & 0x1f == 5
    }
}

public struct BluetoothLink: Equatable {
    public var handle: UInt16
    public var peer: UInt64
    public var lowEnergy: Bool
    public var encrypted = false
    var pending = 0
    /// The peer's address is random (LE only).
    public var random = false
    /// This side is the peripheral of the link.
    public var peripheral = false
    /// Raw Encryption Enabled value: 1 for E0 or AES-CCM on LE, 2 for AES-CCM on BR/EDR.
    public var cipher: UInt8 = 0
    public var keyBytes: UInt8 = 0
    /// The key behind the encryption was established with protection against interception.
    public var authenticated = false
    public var interval: UInt16 = 0, latency: UInt16 = 0, supervision: UInt16 = 0
}

/// One packet taken from a host that routes events.
public enum BluetoothPacket: Equatable {
    /// `length` bytes of an HCI event, header included.
    case event(length: Int)
    case data(handle: UInt16, first: Bool, length: Int)
}

/// HCI host core: synchronous commands, discovery, links, and ACL credits.
public struct BluetoothHost<T: HCITransport, Clock: DriverClock> {
    public var transport: T
    public var clock: Clock
    let scratch: UnsafeMutableRawBufferPointer
    /// Data packets that arrived while a command waited for its reply.
    let held: UnsafeMutableRawBufferPointer
    var heldBytes = 0
    public internal(set) var dropped = 0
    public var timeoutMicroseconds: UInt64 = 2_000_000
    public internal(set) var info = BluetoothControllerInfo()
    public private(set) var ready = false
    public internal(set) var peers: FixedList<BluetoothPeer>
    public internal(set) var links: FixedList<BluetoothLink>
    public private(set) var credits = 0
    public private(set) var leCredits = 0
    public private(set) var lastError: UInt8 = 0
    public internal(set) var discovering = false
    public internal(set) var inquiring = false
    /// Set by `configure()`. Enables classic connections and inquiry.
    public internal(set) var configured = false
    /// Events and data in arrival order, once `routeEvents` is on.
    var routed = Bytes.emptyMutable
    var routedBytes = 0
    public private(set) var hardwareError: UInt8 = 0

    public init?(transport: T, clock: Clock, arena: inout StorageArena, peers: Int = 64, links: Int = 8) {
        self.transport = transport; self.clock = clock
        scratch = arena.bytes(1100)
        held = arena.bytes(4096)
        self.peers = FixedList(arena.table(BluetoothPeer.self, peers))
        self.links = FixedList(arena.table(BluetoothLink.self, links))
        guard !arena.exhausted else { return nil }
    }

    public mutating func send(_ op: UInt16, _ params: UnsafeRawBufferPointer = Bytes.empty) -> DriverStatus {
        withUnsafeTemporaryAllocation(byteCount: 258, alignment: 1) { b in
            guard let n = HCI.command(op, params, into: b) else { return .invalidArgument }
            return transport.send(.command, Bytes.frozen(b, n))
        }
    }

    /// Runs a command. For command-complete events the return parameters,
    /// starting with the status byte, are copied to `out`.
    @discardableResult
    public mutating func command(_ op: UInt16, _ params: UnsafeRawBufferPointer = Bytes.empty,
                                 into out: UnsafeMutableRawBufferPointer = Bytes.emptyMutable) -> (DriverStatus, Int) {
        let s = send(op, params)
        guard s == .success else { return (s, 0) }
        let start = clock.now()
        let budget = timeoutMicroseconds * (clock.ticksPerSecond / 1000) / 1000
        var seen = 0
        while true {
            seen += 1
            guard let (t, n) = transport.receive(into: scratch) else {
                if clock.now() &- start >= budget { return (.timedOut, 0) }
                clock.relax()
                continue
            }
            // A steady stream of other traffic must not hide the deadline.
            if seen % 64 == 0 && clock.now() &- start >= budget { return (.timedOut, 0) }
            let e = Bytes.frozen(scratch, n)
            if routed.count > 0 && (t == .acl || t == .event) {
                guard HCI.length(t, e) == n else { continue }
                let reply = t == .event && ((e[0] == 0x0e && n >= 5 && Bytes.r16(e, 3) == op) || (e[0] == 0x0f && n >= 6 && Bytes.r16(e, 4) == op))
                if !reply { hold(t, e); continue }
            }
            if t == .acl {
                guard HCI.length(t, e) == n else { continue }
                if heldBytes + 2 + n > held.count { dropped += 1; continue }
                Bytes.w16(UInt16(n), held, heldBytes)
                Bytes.copy(e, into: held, at: heldBytes + 2)
                heldBytes += 2 + n
                continue
            }
            guard t == .event else { continue }
            guard n >= 2, Int(e[1]) == n - 2 else { continue }
            if e[0] == 0x0e && n >= 5 && Bytes.r16(e, 3) == op {
                let r = Bytes.rest(e, from: 5)
                let len = min(r.count, out.count)
                Bytes.copy(Bytes.part(r, 0, len), into: out)
                lastError = Bytes.r8(r, 0)
                return (lastError == 0 ? .success : .denied, len)
            }
            if e[0] == 0x0f && n >= 6 && Bytes.r16(e, 4) == op {
                lastError = e[2]
                return (lastError == 0 ? .success : .denied, 0)
            }
            handle(e)
        }
    }

    public mutating func command(_ op: UInt16, build: (inout ByteWriter) -> Void) -> DriverStatus {
        withUnsafeTemporaryAllocation(byteCount: 255, alignment: 1) { b in
            var w = ByteWriter(b)
            build(&w)
            return w.ok ? command(op, w.written).0 : .invalidArgument
        }
    }

    public mutating func initialize() -> DriverStatus {
        ready = false; discovering = false; inquiring = false; configured = false
        links.removeAll(); peers.removeAll()
        heldBytes = 0; routedBytes = 0
        return withUnsafeTemporaryAllocation(byteCount: 16, alignment: 8) { b -> DriverStatus in
            let r = Bytes.frozen(b)
            func ask(_ op: UInt16, _ need: Int) -> Bool {
                let (s, n) = command(op, into: b)
                return s == .success && n >= need
            }
            guard ask(HCI.reset, 1), ask(HCI.readVersion, 9) else { return .fault }
            info = BluetoothControllerInfo()
            info.hciVersion = r[1]
            info.manufacturer = Bytes.r16(r, 5)
            guard ask(HCI.readFeatures, 9) else { return .fault }
            info.features = Bytes.r64(r, 1)
            guard ask(HCI.readAddress, 7) else { return .fault }
            info.address = BluetoothAddress.read(r, 1)
            if info.supportsClassic {
                guard ask(HCI.readBufferSize, 8) else { return .fault }
                info.aclBytes = Bytes.r16(r, 1); info.aclCredits = Bytes.r16(r, 4)
            }
            guard command(HCI.setEventMask, build: { $0.u64(0x3fff_ffff_ffff_ffff) }) == .success else { return .fault }
            if info.supportsLE {
                guard ask(HCI.leReadBufferSize, 4) else { return .fault }
                info.leBytes = Bytes.r16(r, 1); info.leCredits = UInt16(r[3])
                guard command(HCI.leSetEventMask, build: { $0.u64(0x1f) }) == .success else { return .fault }
            }
            credits = Int(info.aclCredits); leCredits = Int(info.leCredits)
            ready = true
            return .success
        }
    }

    public mutating func discover(_ on: Bool) -> DriverStatus {
        guard ready else { return .notReady }
        if configured { return discoverAll(on) }
        guard info.supportsLE else { return .unsupported }
        if on {
            peers.removeAll()
            let s = command(HCI.leSetScanParameters) { w in w.u8(1); w.u16(0x60); w.u16(0x30); w.u8(0); w.u8(0) }
            guard s == .success else { return s }
        }
        let s = command(HCI.leSetScanEnable) { w in w.u8(on ? 1 : 0); w.u8(0) }
        if s == .success { discovering = on }
        return s
    }

    public mutating func connect(_ p: BluetoothPeer) -> DriverStatus {
        guard ready else { return .notReady }
        if configured {
            guard !links.isFull else { return .exhausted }
            if discovering || inquiring { _ = discoverAll(false) }
            if !p.lowEnergy { return connectClassic(p) }
            guard info.supportsLE else { return .unsupported }
        }
        guard p.lowEnergy else { return .unsupported }
        guard !links.isFull else { return .exhausted }
        if discovering { _ = discover(false) }
        return command(HCI.leCreateConnection) { w in
            w.u16(0x60); w.u16(0x30); w.u8(0); w.u8(p.random ? 1 : 0)
            BluetoothAddress.write(p.address, &w)
            w.u8(0); w.u16(24); w.u16(40); w.u16(0); w.u16(400); w.u16(0); w.u16(0)
        }
    }

    public mutating func disconnect(_ handle: UInt16) -> DriverStatus {
        guard links.firstIndex({ $0.handle == handle }) != nil else { return .invalidArgument }
        return command(HCI.disconnect) { w in w.u16(handle); w.u8(0x13) }
    }

    mutating func remember(_ p: BluetoothPeer) {
        // A dual-mode device is listed once per transport.
        if let i = peers.firstIndex({ $0 == p && $0.lowEnergy == p.lowEnergy }) {
            var m = p
            if m.nameLength == 0 { m.nameWords = peers[i].nameWords; m.nameLength = peers[i].nameLength }
            if m.appearance == 0 { m.appearance = peers[i].appearance }
            m.connectable = m.connectable || peers[i].connectable
            m.advertisesHID = m.advertisesHID || peers[i].advertisesHID
            peers[i] = m
        } else if !peers.append(p) {
            var weakest = 0, i = 1
            while i < peers.count { if peers[i].rssi < peers[weakest].rssi { weakest = i }; i += 1 }
            if peers.count > 0 && peers[weakest].rssi < p.rssi { peers[weakest] = p }
        }
    }

    mutating func release(_ n: Int, le: Bool) {
        if le && info.leCredits > 0 { leCredits = min(leCredits + n, Int(info.leCredits)) }
        else { credits = min(credits + n, Int(info.aclCredits)) }
    }

    mutating func handle(_ e: UnsafeRawBufferPointer) {
        let p = Bytes.rest(e, from: 2)
        switch e[0] {
        case 0x01:
            inquiring = false
            if !configured { discovering = false }
        case 0x02:
            var i = 0
            while i < Int(Bytes.r8(p, 0)) && 1 + (i + 1) * 14 <= p.count {
                let o = 1 + i * 14
                var peer = BluetoothPeer(address: BluetoothAddress.read(p, o), random: false, lowEnergy: false, connectable: true, rssi: -127)
                peer.pageScanMode = p[o + 6]
                peer.classOfDevice = Bytes.r32(p, o + 9) & 0xff_ffff
                peer.clockOffset = Bytes.r16(p, o + 12)
                remember(peer)
                i += 1
            }
        case 0x03:
            if p.count >= 11 && p[0] == 0 && (p[9] == 1 || !configured) {
                var l = BluetoothLink(handle: Bytes.r16(p, 1) & 0xfff, peer: BluetoothAddress.read(p, 3), lowEnergy: false)
                l.encrypted = p[10] != 0; l.cipher = p[10]
                add(l)
            }
        case 0x07:
            if p.count >= 8 && p[0] == 0, let i = peers.firstIndex({ $0.address == BluetoothAddress.read(p, 1) && !$0.lowEnergy }) {
                let name = Bytes.text(p, 7, p.count - 7)
                peers[i].setName(name)
            }
        case 0x05:
            if p.count >= 4 && p[0] == 0, let i = links.firstIndex({ $0.handle == Bytes.r16(p, 1) & 0xfff }) {
                // The controller drops unreported packets of a closed link silently.
                release(links[i].pending, le: links[i].lowEnergy)
                links.swapRemove(i)
            }
        case 0x08:
            if p.count >= 4 && p[0] == 0, let i = links.firstIndex({ $0.handle == Bytes.r16(p, 1) & 0xfff }) {
                links[i].encrypted = p[3] != 0; links[i].cipher = p[3]
                if p[3] == 0 { links[i].authenticated = false; links[i].keyBytes = 0 }
            }
        case 0x12:
            if p.count >= 8 && p[0] == 0, let i = links.firstIndex({ $0.peer == BluetoothAddress.read(p, 1) && !$0.lowEnergy }) {
                links[i].peripheral = p[7] == 1
            }
        case 0x10: ready = false; hardwareError = Bytes.r8(p, 0)
        case 0x13:
            var i = 0
            while i < Int(Bytes.r8(p, 0)) && 5 + i * 4 <= p.count {
                let h = Bytes.r16(p, 1 + i * 4) & 0xfff, n = Int(Bytes.r16(p, 3 + i * 4))
                if let l = links.firstIndex({ $0.handle == h }) {
                    links[l].pending -= min(n, links[l].pending)
                    release(n, le: links[l].lowEnergy)
                } else { release(n, le: false) }
                i += 1
            }
        case 0x22, 0x2f:
            var i = 0
            let count = e[0] == 0x2f ? 1 : Int(Bytes.r8(p, 0))
            while i < count && 1 + (i + 1) * 14 <= p.count {
                let o = 1 + i * 14
                var peer = BluetoothPeer(address: BluetoothAddress.read(p, o), random: false, lowEnergy: false,
                                         connectable: true, rssi: Int8(bitPattern: p[o + 13]))
                peer.classOfDevice = Bytes.r32(p, o + 8) & 0xff_ffff
                peer.pageScanMode = p[o + 6]
                peer.clockOffset = Bytes.r16(p, o + 11)
                if e[0] == 0x2f { peer.parse(Bytes.rest(p, from: 15)) }
                remember(peer)
                i += 1
            }
        case 0x3e:
            switch Bytes.r8(p, 0) {
            case 0x01, 0x0a:
                if p.count >= 19 && p[1] == 0 {
                    var l = BluetoothLink(handle: Bytes.r16(p, 2) & 0xfff, peer: BluetoothAddress.read(p, 6), lowEnergy: true)
                    l.peripheral = p[4] == 1; l.random = p[5] & 1 != 0
                    let o = p[0] == 0x0a ? 24 : 12
                    l.interval = Bytes.r16(p, o); l.latency = Bytes.r16(p, o + 2); l.supervision = Bytes.r16(p, o + 4)
                    add(l)
                }
            case 0x03:
                if p.count >= 10 && p[1] == 0, let i = links.firstIndex({ $0.handle == Bytes.r16(p, 2) & 0xfff }) {
                    links[i].interval = Bytes.r16(p, 4); links[i].latency = Bytes.r16(p, 6); links[i].supervision = Bytes.r16(p, 8)
                }
            case 0x02:
                var i = 0, o = 2
                while i < Int(Bytes.r8(p, 1)) && o + 10 <= p.count {
                    let n = Int(p[o + 8])
                    guard o + 10 + n <= p.count else { break }
                    var peer = BluetoothPeer(address: BluetoothAddress.read(p, o + 2), random: p[o + 1] != 0, lowEnergy: true,
                                             connectable: p[o] <= 1, rssi: Int8(bitPattern: p[o + 9 + n]))
                    peer.parse(Bytes.part(p, o + 9, n))
                    remember(peer)
                    o += 10 + n
                    i += 1
                }
            default: break
            }
        default: break
        }
    }

    /// Handles events until ACL data arrives or the transport is empty.
    public mutating func poll(into out: UnsafeMutableRawBufferPointer) -> (handle: UInt16, first: Bool, length: Int)? {
        var budget = 64
        while budget > 0 {
            budget -= 1
            let t: HCIPacketType, n: Int
            if heldBytes > 0 {
                t = .acl; n = Int(Bytes.r16(Bytes.frozen(held), 0))
                Bytes.copy(Bytes.part(Bytes.frozen(held), 2, n), into: scratch)
                Bytes.copy(Bytes.part(Bytes.frozen(held), n + 2, heldBytes - n - 2), into: held)
                heldBytes -= n + 2
            } else {
                guard let next = transport.receive(into: scratch) else { break }
                (t, n) = next
            }
            let b = Bytes.frozen(scratch, n)
            guard HCI.length(t, b) == n else { continue }
            if t == .event { handle(b) }
            else if t == .acl {
                let h = Bytes.r16(b, 0)
                guard links.firstIndex({ $0.handle == h & 0xfff }) != nil, n - 4 <= out.count else { continue }
                Bytes.copy(Bytes.rest(b, from: 4), into: out)
                return (h & 0xfff, (h >> 12) & 3 != 1, n - 4)
            }
        }
        return nil
    }

    /// Sends one L2CAP frame, fragmented to the controller's buffer size.
    public mutating func sendL2CAP(_ handle: UInt16, channel: UInt16, _ payload: UnsafeRawBufferPointer) -> DriverStatus {
        guard let l = links.firstIndex({ $0.handle == handle }) else { return .notReady }
        let le = links[l].lowEnergy
        let own = le && info.leCredits > 0
        let mtu = Int(own ? info.leBytes : info.aclBytes)
        guard mtu >= 4, mtu + 4 <= scratch.count, payload.count <= 0xffff else { return .invalidArgument }
        let total = payload.count + 4
        guard (total + mtu - 1) / mtu <= (own ? leCredits : credits) else { return .busy }
        var sent = 0
        while sent < total {
            let n = min(mtu, total - sent)
            let s = fragment(l, channel: channel, payload, from: sent, n)
            guard s == .success else { return s }
            sent += n
        }
        return .success
    }

    /// Sends bytes `from..<from+n` of the frame made of header and payload.
    mutating func fragment(_ l: Int, channel: UInt16, _ payload: UnsafeRawBufferPointer, from sent: Int, _ n: Int) -> DriverStatus {
        let le = links[l].lowEnergy
        let own = le && info.leCredits > 0
        let flags: UInt16 = sent > 0 ? 1 : le ? 0 : 2
        Bytes.w16(links[l].handle | flags << 12, scratch, 0)
        Bytes.w16(UInt16(n), scratch, 2)
        var at = 4
        if sent == 0 {
            Bytes.w16(UInt16(payload.count), scratch, 4); Bytes.w16(channel, scratch, 6)
            at = 8
        }
        Bytes.copy(Bytes.part(payload, sent + at - 8, n - (at - 4)), into: scratch, at: at)
        let s = transport.send(.acl, Bytes.frozen(scratch, n + 4))
        guard s == .success else { return s }
        if own { leCredits -= 1 } else { credits -= 1 }
        links[l].pending += 1
        return s
    }
}

/// Reassembles L2CAP frames for one link.
public struct L2CAPReassembler {
    let buffer: UnsafeMutableRawBufferPointer
    var filled = -1
    public init(buffer: UnsafeMutableRawBufferPointer) { self.buffer = buffer }

    public mutating func reset() { filled = -1 }

    public mutating func push(_ fragment: UnsafeRawBufferPointer, first: Bool) -> (channel: UInt16, payload: UnsafeRawBufferPointer)? {
        if first { filled = 0 }
        guard filled >= 0, Bytes.copy(fragment, into: buffer, at: filled) else { filled = -1; return nil }
        filled += fragment.count
        guard filled >= 4 else { return nil }
        let b = Bytes.frozen(buffer, filled)
        let n = Int(Bytes.r16(b, 0))
        if filled < n + 4 { return nil }
        defer { filled = -1 }
        return filled == n + 4 ? (Bytes.r16(b, 2), Bytes.rest(b, from: 4)) : nil
    }
}
