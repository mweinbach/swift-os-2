public struct QRTRAddress: Equatable {
    public var node: UInt32
    public var port: UInt32
    public init(_ node: UInt32, _ port: UInt32) { self.node = node; self.port = port }
    public static var control: UInt32 { 0xffff_fffe }
    public static var broadcast: UInt32 { 0xffff_ffff }
}

public struct QRTRPacket {
    public var type: UInt8
    public var source: QRTRAddress
    public var destination: QRTRAddress
    public var wantsAck: Bool
    public var payload: UnsafeRawBufferPointer

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 16 else { return nil }
        let size: Int, head: Int
        func port(_ p: UInt32) -> UInt32 { p == 0xfffe || p == 0xffff ? QRTRAddress.control : p }
        switch b[0] {
        case 1:
            guard b.count >= 32, Bytes.r32(b, 4) <= 0xff else { return nil }
            type = UInt8(Bytes.r32(b, 4))
            source = QRTRAddress(Bytes.r32(b, 8), Bytes.r32(b, 12))
            wantsAck = Bytes.r32(b, 16) != 0
            size = Int(Bytes.r32(b, 20))
            let d = Bytes.r32(b, 28)
            destination = QRTRAddress(Bytes.r32(b, 24), d == 0xffff ? QRTRAddress.control : d)
            head = 32
        case 3:
            type = b[1]; wantsAck = b[2] & 1 != 0
            head = 16 + Int(b[3]); size = Int(Bytes.r32(b, 4))
            source = QRTRAddress(UInt32(Bytes.r16(b, 8)), port(UInt32(Bytes.r16(b, 10))))
            destination = QRTRAddress(UInt32(Bytes.r16(b, 12)), port(UInt32(Bytes.r16(b, 14))))
        default: return nil
        }
        guard size > 0, size <= b.count, b.count == head + Bytes.alignUp(size, 4) else { return nil }
        payload = Bytes.part(b, head, size)
    }

    public static func encode(type: UInt8, from: QRTRAddress, to: QRTRAddress, ack: Bool = false,
                              _ payload: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard payload.count > 0, payload.count < 1 << 20 else { return nil }
        var w = ByteWriter(out)
        w.u32(1); w.u32(UInt32(type)); w.u32(from.node); w.u32(from.port)
        w.u32(ack ? 1 : 0); w.u32(UInt32(payload.count)); w.u32(to.node); w.u32(to.port)
        w.raw(payload); w.align(4)
        return w.result
    }
}

public struct QRTRService: Equatable {
    public var service: UInt32
    /// Version in the low byte, instance above it.
    public var instance: UInt32
    public var address: QRTRAddress
    public var local = false
    public init(service: UInt32, version: UInt8, instance: UInt32, address: QRTRAddress) {
        self.service = service; self.instance = instance << 8 | UInt32(version); self.address = address
    }
}

/// Host side of one Qualcomm IPC router link. Channel ids are local ports
/// in the range 0x4000-0x403f, each bound to one remote endpoint.
public struct QRTRLink<Link: MessageChannel>: MessageChannelHost {
    public var link: Link
    public let node: UInt32
    public private(set) var peer = QRTRAddress.broadcast
    public private(set) var greeted = false
    public private(set) var heard = false
    public private(set) var services: FixedList<QRTRService>
    let tx: UnsafeMutableRawBufferPointer
    let rx: UnsafeMutableRawBufferPointer
    let peers: UnsafeMutableBufferPointer<QRTRAddress>
    let sent: UnsafeMutableBufferPointer<UInt8>
    var used = BitSet64()
    /// A data packet received while another port was being polled.
    var held: (slot: Int, offset: Int, length: Int)?
    var announce = false

    public init?(link: Link, node: UInt32 = 1, arena: inout StorageArena, mtu: Int = 8192, services: Int = 64) {
        self.link = link; self.node = node
        self.services = FixedList(arena.table(QRTRService.self, services))
        peers = arena.table(QRTRAddress.self, 64); sent = arena.table(UInt8.self, 64)
        tx = arena.bytes(mtu); rx = arena.bytes(mtu)
        guard mtu >= 128, !arena.exhausted else { return nil }
    }

    public static var channelName: StaticString { "IPCRTR" }

    mutating func control(_ type: UInt8, _ a: UInt32 = 0, _ b: UInt32 = 0, _ c: UInt32 = 0, _ d: UInt32 = 0,
                          from: QRTRAddress? = nil, to: QRTRAddress? = nil) -> DriverStatus {
        var body = (type32(type), type32(a), type32(b), type32(c), type32(d))
        let n = withUnsafeBytes(of: &body) {
            QRTRPacket.encode(type: type, from: from ?? QRTRAddress(node, QRTRAddress.control),
                              to: to ?? QRTRAddress(peer, QRTRAddress.control), $0, into: tx)
        }
        return n.map { link.send(Bytes.frozen(tx, $0)) } ?? .invalidArgument
    }
    func type32(_ v: UInt32) -> UInt32 { v.littleEndian }
    func type32(_ v: UInt8) -> UInt32 { UInt32(v).littleEndian }

    public mutating func start() -> DriverStatus {
        if greeted { return .success }
        let s = control(2)
        if s == .success { greeted = true }
        return s
    }

    public func find(_ service: UInt32, instance: UInt32? = nil) -> QRTRService? {
        services.firstIndex { !$0.local && $0.service == service && (instance == nil || $0.instance >> 8 == instance!) }
            .map { services[$0] }
    }

    public mutating func bind(to remote: QRTRAddress) -> UInt16? {
        guard let i = used.claim() else { return nil }
        peers[i] = remote; sent[i] = 0
        return UInt16(0x4000 + i)
    }

    /// Publishes a service hosted here. Replies go to the latest caller.
    public mutating func publish(_ service: UInt32, version: UInt8, instance: UInt32) -> UInt16? {
        guard !services.isFull, let id = bind(to: QRTRAddress(0, 0)) else { return nil }
        var s = QRTRService(service: service, version: version, instance: instance, address: QRTRAddress(node, UInt32(id)))
        s.local = true
        services.append(s)
        if heard { _ = control(4, s.service, s.instance, node, UInt32(id)) }
        return id
    }

    public mutating func unbind(_ id: UInt16) {
        let i = Int(id) - 0x4000
        guard used.contains(i) else { return }
        used.remove(i)
        if held?.slot == i { held = nil }
        if let k = services.firstIndex({ $0.local && $0.address.port == UInt32(id) }) {
            let s = services[k]
            services.swapRemove(k)
            _ = control(5, s.service, s.instance, node, UInt32(id))
        }
        _ = control(6, node, UInt32(id))
    }

    public mutating func send(_ id: UInt16, _ message: UnsafeRawBufferPointer) -> DriverStatus {
        let i = Int(id) - 0x4000
        guard used.contains(i) else { return .invalidArgument }
        guard greeted else { return .notReady }
        if sent[i] >= 10 { pump(); if sent[i] >= 10 { return .busy } }
        guard let n = QRTRPacket.encode(type: 1, from: QRTRAddress(node, UInt32(id)), to: peers[i],
                                        ack: sent[i] == 4, message, into: tx) else { return .invalidArgument }
        let s = link.send(Bytes.frozen(tx, n))
        if s == .success { sent[i] += 1 }
        return s
    }

    public mutating func receive(_ id: UInt16, into out: UnsafeMutableRawBufferPointer) -> Int? {
        pump()
        guard let h = held, h.slot == Int(id) - 0x4000 else { return nil }
        held = nil
        return Bytes.copy(Bytes.part(Bytes.frozen(rx), h.offset, h.length), into: out) ? h.length : nil
    }

    /// A departed peer will never acknowledge, so its credit is returned.
    func forget(_ a: QRTRAddress?) {
        var k = 0
        while k < 64 { if used.contains(k) && (a == nil || peers[k] == a!) { sent[k] = 0 }; k += 1 }
    }

    /// Processes control traffic. Stops at the first data packet.
    public mutating func pump() {
        if !greeted { _ = start() }
        if announce && greeted {
            announce = false
            var k = 0
            while k < services.count {
                let s = services[k]
                if s.local { _ = control(4, s.service, s.instance, node, s.address.port) }
                k += 1
            }
        }
        var budget = 64
        while held == nil && budget > 0, let n = link.receive(into: rx) {
            budget -= 1
            guard let p = QRTRPacket(Bytes.frozen(rx, n)), p.source.node != node else { continue }
            if peer == QRTRAddress.broadcast { peer = p.source.node }
            let b = p.payload
            let slot = Int(p.destination.port) - 0x4000
            switch p.type {
            case 1:
                if p.wantsAck {
                    _ = control(7, p.destination.node, p.destination.port, from: p.destination, to: p.source)
                }
                guard used.contains(slot) else { continue }
                if services.firstIndex({ $0.local && $0.address.port == p.destination.port }) != nil {
                    if peers[slot] != p.source { sent[slot] = 0 }
                    peers[slot] = p.source
                }
                else if peers[slot] != p.source { continue }
                held = (slot, Int(bitPattern: b.baseAddress) - Int(bitPattern: rx.baseAddress), b.count)
            case 2: heard = true; announce = true
            case 3:
                var k = services.count - 1
                while k >= 0 { if !services[k].local { services.swapRemove(k) }; k -= 1 }
                heard = false
                forget(nil)
            case 4:
                guard b.count >= 20 else { continue }
                let a = QRTRAddress(Bytes.r32(b, 12), Bytes.r32(b, 16))
                guard a.node != node, services.firstIndex({ $0.address == a }) == nil else { continue }
                var s = QRTRService(service: Bytes.r32(b, 4), version: 0, instance: 0, address: a)
                s.instance = Bytes.r32(b, 8)
                services.append(s)
            case 5:
                let a = QRTRAddress(Bytes.r32(b, 12), Bytes.r32(b, 16))
                if b.count >= 20, let k = services.firstIndex({ !$0.local && $0.address == a }) { services.swapRemove(k) }
                if b.count >= 20 { forget(a) }
            case 6:
                if b.count >= 20 { forget(QRTRAddress(Bytes.r32(b, 4), Bytes.r32(b, 8))) }
            case 7:
                guard b.count >= 20 else { continue }
                let a = QRTRAddress(Bytes.r32(b, 4), Bytes.r32(b, 8))
                var k = 0
                while k < 64 { if used.contains(k) && peers[k] == a { sent[k] = 0 }; k += 1 }
            default: break
            }
        }
        if announce && greeted { pump() }
    }
}

// MARK: - QMI

public struct QMIMessage {
    public static var request: UInt8 { 0 }
    public static var response: UInt8 { 2 }
    public static var indication: UInt8 { 4 }
    public let type: UInt8
    public let transaction: UInt16
    public let id: UInt16
    public let body: UnsafeRawBufferPointer

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 7, Int(Bytes.r16(b, 5)) == b.count - 7 else { return nil }
        type = b[0]; transaction = Bytes.r16(b, 1); id = Bytes.r16(b, 3); body = Bytes.rest(b, from: 7)
        var o = 0
        while o < body.count {
            guard body.count - o >= 3 else { return nil }
            o += 3 + Int(Bytes.r16(body, o + 1))
            guard o <= body.count else { return nil }
        }
    }

    public func field(_ tag: UInt8) -> UnsafeRawBufferPointer? {
        var o = 0
        while o < body.count {
            let n = Int(Bytes.r16(body, o + 1))
            if body[o] == tag { return Bytes.part(body, o + 3, n) }
            o += 3 + n
        }
        return nil
    }

    public func value(_ tag: UInt8, _ width: Int) -> UInt64? {
        guard let f = field(tag), f.count == width else { return nil }
        var r = ByteReader(f)
        return r.value(width)
    }

    /// Nil on success, otherwise the firmware error code.
    public var error: UInt16? {
        guard let f = field(2), f.count == 4 else { return 1 }
        return Bytes.r16(f, 0) == 0 ? nil : max(Bytes.r16(f, 2), 1)
    }
}

public struct QMIBuilder {
    var w: ByteWriter
    var open = 0

    public init(_ out: UnsafeMutableRawBufferPointer, type: UInt8 = 0, transaction: UInt16, id: UInt16) {
        w = ByteWriter(out)
        w.u8(type); w.u16(transaction); w.u16(id); w.u16(0)
    }

    public mutating func begin(_ tag: UInt8) { open = w.count; w.u8(tag); w.u16(0) }
    public mutating func end() { w.patch(UInt64(truncatingIfNeeded: w.count - open - 3), 2, at: open + 1) }
    public mutating func put(_ v: UInt64, _ width: Int) { w.put(v, width) }
    public mutating func raw(_ b: UnsafeRawBufferPointer) { w.raw(b) }
    public mutating func field(_ tag: UInt8, _ v: UInt64, _ width: Int = 4) { begin(tag); w.put(v, width); end() }
    public mutating func field(_ tag: UInt8, _ b: UnsafeRawBufferPointer) { begin(tag); w.raw(b); end() }
    public mutating func success() { field(2, 0, 4) }

    public func finish() -> UnsafeRawBufferPointer? {
        guard w.ok, w.count - 7 <= 0xffff else { return nil }
        w.patch(UInt64(w.count - 7), 2, at: 5)
        return w.written
    }
}

/// One client of a QMI service. Indications that arrive early are queued.
public struct QMIClient<Channel: MessageChannel, Clock: DriverClock> {
    public var channel: Channel
    public var clock: Clock
    public var timeout: UInt64 = 5_000_000
    public private(set) var lastError: UInt16 = 0
    /// The error field as sent, which may be zero on a failed reply.
    public private(set) var rawError: UInt16 = 0
    let tx: UnsafeMutableRawBufferPointer
    let rx: UnsafeMutableRawBufferPointer
    let queue: UnsafeMutableRawBufferPointer
    var queued = 0
    var transaction: UInt16 = 0

    public init?(channel: Channel, clock: Clock, arena: inout StorageArena, mtu: Int = 8192) {
        self.channel = channel; self.clock = clock
        tx = arena.bytes(mtu); rx = arena.bytes(mtu); queue = arena.bytes(mtu)
        guard mtu >= 64, !arena.exhausted else { return nil }
    }

    mutating func keep(_ b: UnsafeRawBufferPointer) {
        guard QMIMessage(b)?.type == QMIMessage.indication, b.count <= 0xffff, b.count + 2 <= queue.count - queued else { return }
        Bytes.w16(UInt16(b.count), queue, queued)
        Bytes.copy(b, into: queue, at: queued + 2)
        queued += b.count + 2
    }

    /// The reply stays valid until the next call on this client.
    public mutating func call(_ id: UInt16, _ build: (inout QMIBuilder) -> Void = { _ in }) -> QMIMessage? {
        transaction &+= 1
        let t = transaction
        var q = QMIBuilder(tx, transaction: t, id: id)
        build(&q)
        guard let req = q.finish() else { lastError = 0xffff; return nil }
        var me = self
        var c = clock, ch = channel
        let n = ch.transact(req, into: rx, clock: &c, microseconds: timeout, other: { me.keep($0) }) {
            guard let m = QMIMessage($0) else { return false }
            return m.type == QMIMessage.response && m.transaction == t && m.id == id
        }
        queued = me.queued; clock = c; channel = ch
        guard let n, let m = QMIMessage(Bytes.frozen(rx, n)) else { lastError = 0xffff; return nil }
        lastError = m.error ?? 0
        rawError = Bytes.r16(m.field(2) ?? Bytes.empty, 2)
        return lastError == 0 ? m : nil
    }

    public mutating func nextIndication() -> QMIMessage? {
        while queued == 0 {
            guard let n = channel.receive(into: rx) else { return nil }
            keep(Bytes.frozen(rx, n))
        }
        let n = Int(Bytes.r16(Bytes.frozen(queue), 0))
        Bytes.copy(Bytes.part(Bytes.frozen(queue), 2, n), into: rx)
        var i = 0
        while i < queued - n - 2 { queue[i] = queue[i + n + 2]; i += 1 }
        queued -= n + 2
        return QMIMessage(Bytes.frozen(rx, n))
    }

    public mutating func waitFor(_ id: UInt16) -> QMIMessage? {
        var me = self, c = clock
        var got: QMIMessage?
        _ = c.wait(microseconds: timeout) {
            while let m = me.nextIndication() { if m.id == id { got = m; return true } }
            return false
        }
        self = me; clock = c
        return got
    }
}
