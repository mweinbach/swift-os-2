public enum L2CAP {
    public static let signaling: UInt16 = 0x0001
    public static let attributes: UInt16 = 0x0004
    public static let leSignaling: UInt16 = 0x0005
    public static let security: UInt16 = 0x0006
    public static let classicSecurity: UInt16 = 0x0007
    public static let sdp: UInt16 = 0x0001
    public static let hidControl: UInt16 = 0x0011
    public static let hidInterrupt: UInt16 = 0x0013

    /// Classic PSMs are odd with bit 8 clear.
    static func validPSM(_ psm: UInt16, le: Bool) -> Bool {
        le ? psm >= 1 && psm <= 0xff : psm & 0x0101 == 1
    }
}

/// Outgoing frames waiting for controller credits. A frame larger than the
/// controller's buffers leaves in pieces as credits return.
public struct L2CAPTransmitQueue {
    let storage: UnsafeMutableRawBufferPointer
    var used = 0
    var sent = 0
    public private(set) var dropped = 0

    public init(storage: UnsafeMutableRawBufferPointer) { self.storage = storage }
    public var isEmpty: Bool { used == 0 }

    /// Queues `head` followed by `body` as one frame.
    @discardableResult
    public mutating func push(_ handle: UInt16, _ channel: UInt16, _ head: UnsafeRawBufferPointer, _ body: UnsafeRawBufferPointer = Bytes.empty) -> Bool {
        let n = head.count + body.count
        guard n <= 0xffff, used + 6 + n <= storage.count else { dropped += 1; return false }
        Bytes.w16(handle, storage, used); Bytes.w16(channel, storage, used + 2); Bytes.w16(UInt16(n), storage, used + 4)
        Bytes.copy(head, into: storage, at: used + 6)
        Bytes.copy(body, into: storage, at: used + 6 + head.count)
        used += 6 + n
        return true
    }

    mutating func drop(_ at: Int, _ n: Int) {
        Bytes.copy(Bytes.part(Bytes.frozen(storage), at + n, used - at - n), into: storage, at: at)
        used -= n
    }

    public mutating func flush<T: HCITransport, C: DriverClock>(_ host: inout BluetoothHost<T, C>) {
        while used > 0 {
            let q = Bytes.frozen(storage, used)
            let n = Int(Bytes.r16(q, 4))
            if let now = host.sendPart(Bytes.r16(q, 0), channel: Bytes.r16(q, 2), Bytes.part(q, 6, n), from: sent) {
                sent = now
                if sent < n + 4 { return }
            }
            sent = 0
            drop(0, n + 6)
        }
    }

    /// Forgets frames of a closed link.
    public mutating func purge(_ handle: UInt16) {
        var o = 0
        while o < used {
            let q = Bytes.frozen(storage, used)
            let n = Int(Bytes.r16(q, 4)) + 6
            if Bytes.r16(q, o) == handle {
                if o == 0 { sent = 0 }
                drop(o, n)
            } else { o += n }
        }
    }
}

public struct L2CAPChannel {
    public enum State: UInt8 { case closed, connecting, waiting, configuring, open, closing }
    public internal(set) var state = State.closed
    public internal(set) var psm: UInt16 = 0
    public internal(set) var local: UInt16 = 0
    public internal(set) var remote: UInt16 = 0
    /// Largest payload each side accepts.
    public internal(set) var mtu: UInt16 = 672
    public internal(set) var remoteMTU: UInt16 = 672
    public internal(set) var incoming = false
    public internal(set) var creditBased = false
    public internal(set) var credits: UInt16 = 0
    public internal(set) var remoteCredits: UInt16 = 0
    public internal(set) var mps: UInt16 = 0
    public internal(set) var remoteMPS: UInt16 = 0
    var ident: UInt8 = 0
    var ours = false, theirs = false
    var attempts: UInt8 = 0
    var deadline: UInt64 = 0
    // Reassembly and segmentation for credit-based channels.
    var rx = Bytes.emptyMutable, tx = Bytes.emptyMutable
    var rxLength = -1, rxFilled = 0
    var txLength = -1, txSent = 0
    var owed: UInt16 = 0
}

public enum L2CAPEvent: Equatable {
    case opened(channel: UInt16, psm: UInt16)
    /// `reason` is the connection result, or 0xffff for a timeout or a
    /// failed configuration.
    case closed(channel: UInt16, psm: UInt16, reason: UInt16)
    /// An incoming channel waits for `answer`.
    case requested(channel: UInt16, psm: UInt16)
    case parameters(BluetoothLEParameters)
}

/// A service that accepts incoming channels.
public struct L2CAPListener {
    public var psm: UInt16
    public var lowEnergy: Bool
    /// Hold requests until the owner calls `answer`.
    public var deferred: Bool
    public init(psm: UInt16, lowEnergy: Bool = false, deferred: Bool = false) {
        self.psm = psm; self.lowEnergy = lowEnergy; self.deferred = deferred
    }
}

/// Signaling and channels of one ACL link. Times are in milliseconds.
public struct L2CAPLink {
    public internal(set) var handle: UInt16 = 0
    public internal(set) var lowEnergy = false
    public internal(set) var channels: FixedList<L2CAPChannel>
    var events: FixedQueue<L2CAPEvent>
    var listeners: FixedList<L2CAPListener>
    let mtu: UInt16
    var ident: UInt8 = 0
    var nextChannel: UInt16 = 0x40
    var now: UInt64 = 0
    public internal(set) var remoteFeatures: UInt32 = 0
    public var timeout: UInt64 = 15_000
    /// Fixed channels beyond signaling that this side serves, as a bit mask.
    public var fixedChannels: UInt64 = 0
    static var grant: UInt16 { 8 }

    public init?(arena: inout StorageArena, channels count: Int = 6, mtu: Int = 1024, listeners: FixedList<L2CAPListener>,
                 creditChannels: Int = 0) {
        self.mtu = UInt16(clamping: max(mtu, 48))
        self.listeners = listeners
        channels = FixedList(arena.table(L2CAPChannel.self, count))
        events = FixedQueue(arena.table(L2CAPEvent.self, 16))
        var i = 0
        while i < count {
            var c = L2CAPChannel()
            if i >= count - creditChannels { c.rx = arena.bytes(Int(self.mtu)); c.tx = arena.bytes(Int(self.mtu) + 2) }
            channels.append(c)
            i += 1
        }
        guard !arena.exhausted else { return nil }
    }

    public mutating func attach(_ handle: UInt16, lowEnergy: Bool) {
        self.handle = handle; self.lowEnergy = lowEnergy
        remoteFeatures = 0
        var i = 0
        while i < channels.count { channels[i].state = .closed; i += 1 }
        events.removeAll()
    }

    public mutating func nextEvent() -> L2CAPEvent? { events.pop() }
    mutating func post(_ e: L2CAPEvent) { _ = events.push(e) }

    func index(_ local: UInt16) -> Int? { channels.firstIndex { $0.state != .closed && $0.local == local } }
    public func channel(_ local: UInt16) -> L2CAPChannel? { index(local).map { channels[$0] } }
    public func channel(psm: UInt16) -> L2CAPChannel? { channels.firstIndex { $0.state != .closed && $0.psm == psm }.map { channels[$0] } }

    mutating func nextIdent() -> UInt8 { ident = ident == 255 ? 1 : ident + 1; return ident }

    mutating func allocate(_ psm: UInt16, credit: Bool) -> Int? {
        guard let i = channels.firstIndex({ $0.state == .closed && ($0.rx.count > 0) == credit }) else { return nil }
        var c = L2CAPChannel()
        c.rx = channels[i].rx; c.tx = channels[i].tx
        repeat {
            nextChannel = nextChannel >= (lowEnergy ? 0x7f : 0x3ff) || nextChannel < 0x40 ? 0x40 : nextChannel + 1
        } while index(nextChannel) != nil
        c.local = nextChannel; c.psm = psm; c.mtu = mtu; c.creditBased = credit
        if credit { c.mps = min(mtu, 247); c.credits = Self.grant }
        c.deadline = now + timeout
        channels[i] = c
        return i
    }

    // MARK: Signaling output

    @discardableResult
    mutating func signal(_ q: inout L2CAPTransmitQueue, _ code: UInt8, _ id: UInt8, _ body: (inout ByteWriter) -> Void) -> Bool {
        let h = handle, cid = lowEnergy ? L2CAP.leSignaling : L2CAP.signaling
        return withUnsafeTemporaryAllocation(byteCount: 64, alignment: 2) { b -> Bool in
            var w = ByteWriter(b)
            w.u8(code); w.u8(id); w.u16(0)
            body(&w)
            w.patch(UInt64(w.count - 4), 2, at: 2)
            return w.ok && q.push(h, cid, w.written)
        }
    }

    mutating func reject(_ q: inout L2CAPTransmitQueue, _ id: UInt8) { signal(&q, 0x01, id) { $0.u16(0) } }
    mutating func rejectChannels(_ q: inout L2CAPTransmitQueue, _ id: UInt8, _ local: UInt16, _ remote: UInt16) {
        signal(&q, 0x01, id) { $0.u16(2); $0.u16(local); $0.u16(remote) }
    }

    mutating func close(_ i: Int, _ reason: UInt16) {
        let c = channels[i]
        channels[i].state = .closed
        post(.closed(channel: c.local, psm: c.psm, reason: reason))
    }

    mutating func opened(_ i: Int) {
        channels[i].state = .open
        post(.opened(channel: channels[i].local, psm: channels[i].psm))
    }

    // MARK: Requests from the owner

    /// Opens a channel. Returns the local channel id; the outcome follows
    /// as an event.
    public mutating func connect(psm: UInt16, _ q: inout L2CAPTransmitQueue) -> UInt16? {
        guard L2CAP.validPSM(psm, le: lowEnergy), let i = allocate(psm, credit: lowEnergy) else { return nil }
        let id = nextIdent()
        channels[i].state = .connecting; channels[i].ident = id
        let c = channels[i]
        let ok = c.creditBased
            ? signal(&q, 0x14, id) { $0.u16(psm); $0.u16(c.local); $0.u16(c.mtu); $0.u16(c.mps); $0.u16(c.credits) }
            : signal(&q, 0x02, id) { $0.u16(psm); $0.u16(c.local) }
        guard ok else { channels[i].state = .closed; return nil }
        return c.local
    }

    /// Accepts (result 0) or refuses a deferred incoming channel.
    public mutating func answer(_ local: UInt16, result: UInt16, _ q: inout L2CAPTransmitQueue) {
        guard let i = index(local), channels[i].state == .waiting else { return }
        respond(i, result, &q)
    }

    mutating func respond(_ i: Int, _ result: UInt16, _ q: inout L2CAPTransmitQueue) {
        let c = channels[i]
        let dcid = result == 0 ? c.local : 0
        if c.creditBased {
            signal(&q, 0x15, c.ident) { $0.u16(dcid); $0.u16(c.mtu); $0.u16(c.mps); $0.u16(c.credits); $0.u16(result) }
            if result == 0 { opened(i) } else { channels[i].state = .closed }
        } else {
            signal(&q, 0x03, c.ident) { $0.u16(dcid); $0.u16(c.remote); $0.u16(result); $0.u16(0) }
            if result == 0 { configure(i, &q) } else { channels[i].state = .closed }
        }
    }

    mutating func configure(_ i: Int, _ q: inout L2CAPTransmitQueue) {
        let id = nextIdent()
        channels[i].state = .configuring; channels[i].ident = id; channels[i].deadline = now + timeout
        channels[i].attempts += 1
        let c = channels[i]
        signal(&q, 0x04, id) { w in
            w.u16(c.remote); w.u16(0)
            w.u8(1); w.u8(2); w.u16(c.mtu)
        }
    }

    public mutating func disconnect(_ local: UInt16, _ q: inout L2CAPTransmitQueue) {
        guard let i = index(local) else { return }
        let c = channels[i]
        switch c.state {
        case .closing, .closed: return
        case .connecting: close(i, 0); return
        case .waiting: respond(i, c.creditBased ? 6 : 3, &q); return
        case .configuring, .open:
            let id = nextIdent()
            channels[i].state = .closing; channels[i].ident = id; channels[i].deadline = now + 2000
            signal(&q, 0x06, id) { $0.u16(c.remote); $0.u16(c.local) }
        }
    }

    /// Asks the peer which extended features it has.
    public mutating func requestFeatures(_ q: inout L2CAPTransmitQueue) {
        guard !lowEnergy else { return }
        let id = nextIdent()
        signal(&q, 0x0a, id) { $0.u16(2) }
    }

    public mutating func expire(now t: UInt64, _ q: inout L2CAPTransmitQueue) {
        now = t
        var i = 0
        while i < channels.count {
            let c = channels[i]
            if c.state != .closed && c.state != .open && t >= c.deadline {
                if c.state == .configuring { disconnect(c.local, &q) }
                close(i, c.state == .closing ? 0 : 0xffff)
            }
            i += 1
        }
    }

    // MARK: Data

    /// Sends on a fixed or dynamic channel.
    public mutating func send(_ local: UInt16, _ payload: UnsafeRawBufferPointer, _ q: inout L2CAPTransmitQueue) -> DriverStatus {
        if local < 0x40 { return q.push(handle, local, payload) ? .success : .busy }
        guard let i = index(local), channels[i].state == .open else { return .notReady }
        let c = channels[i]
        guard payload.count <= Int(c.remoteMTU) else { return .invalidArgument }
        guard c.creditBased else { return q.push(handle, c.remote, payload) ? .success : .busy }
        guard c.txLength < 0 else { return .busy }
        guard payload.count + 2 <= c.tx.count else { return .invalidArgument }
        Bytes.w16(UInt16(payload.count), c.tx, 0)
        Bytes.copy(payload, into: c.tx, at: 2)
        channels[i].txLength = payload.count + 2; channels[i].txSent = 0
        segment(i, &q)
        return .success
    }

    mutating func segment(_ i: Int, _ q: inout L2CAPTransmitQueue) {
        var c = channels[i]
        while c.txLength >= 0 && c.remoteCredits > 0 {
            let n = min(Int(c.remoteMPS), c.txLength - c.txSent)
            guard q.push(handle, c.remote, Bytes.part(Bytes.frozen(c.tx), c.txSent, n)) else { break }
            c.remoteCredits -= 1; c.txSent += n
            if c.txSent == c.txLength { c.txLength = -1 }
        }
        channels[i] = c
    }

    /// Retries segments that found the transmit queue full.
    public mutating func resume(_ q: inout L2CAPTransmitQueue) {
        var i = 0
        while i < channels.count { if channels[i].state == .open && channels[i].txLength >= 0 { segment(i, &q) }; i += 1 }
    }

    /// Consumes one received frame. Returns the channel and payload meant
    /// for the owner, if any.
    public mutating func receive(_ cid: UInt16, _ p: UnsafeRawBufferPointer, _ q: inout L2CAPTransmitQueue) -> (channel: UInt16, payload: UnsafeRawBufferPointer)? {
        if cid == (lowEnergy ? L2CAP.leSignaling : L2CAP.signaling) {
            var o = 0
            while o + 4 <= p.count {
                let n = Int(Bytes.r16(p, o + 2)), id = p[o + 1]
                guard n <= p.count - o - 4 else { if id != 0 && p[o] != 1 { reject(&q, id) }; return nil }
                // LE signaling carries one command per frame.
                if lowEnergy && n != p.count - 4 { if id != 0 && p[o] != 1 { reject(&q, id) }; return nil }
                if id != 0 { command(p[o], id, Bytes.part(p, o + 4, n), &q) }
                o += 4 + n
            }
            return nil
        }
        if cid < 0x40 { return fixedChannels & (1 << UInt64(cid)) != 0 ? (cid, p) : nil }
        guard let i = index(cid), channels[i].state == .open else { return nil }
        var c = channels[i]
        guard c.creditBased else { return p.count <= Int(c.mtu) ? (cid, p) : nil }
        guard c.credits > 0 else { disconnect(cid, &q); return nil }
        c.credits -= 1; c.owed += 1
        var body = p
        var bad = p.count > Int(c.mps)
        if !bad && c.rxLength < 0 {
            if p.count < 2 || Bytes.r16(p, 0) > c.mtu { bad = true }
            else { c.rxLength = Int(Bytes.r16(p, 0)); c.rxFilled = 0; body = Bytes.rest(p, from: 2) }
        }
        if !bad && body.count > c.rxLength - c.rxFilled { bad = true }
        if bad { disconnect(cid, &q); return nil }
        Bytes.copy(body, into: c.rx, at: c.rxFilled)
        c.rxFilled += body.count
        if c.owed >= Self.grant / 2 {
            let n = c.owed, id = nextIdent()
            if signal(&q, 0x16, id, { $0.u16(cid); $0.u16(n) }) { c.credits += n; c.owed = 0 }
        }
        var out: (channel: UInt16, payload: UnsafeRawBufferPointer)?
        if c.rxFilled == c.rxLength { out = (cid, Bytes.frozen(c.rx, c.rxLength)); c.rxLength = -1 }
        channels[i] = c
        return out
    }

    // MARK: Signaling input

    func pending(_ id: UInt8, _ s: L2CAPChannel.State) -> Int? { channels.firstIndex { $0.state == s && $0.ident == id } }

    func validRemote(_ cid: UInt16) -> Bool { cid >= 0x40 && (!lowEnergy || cid <= 0x7f) }
    func remoteInUse(_ cid: UInt16) -> Bool { channels.firstIndex { $0.state != .closed && $0.remote == cid } != nil }

    mutating func incoming(_ id: UInt8, psm: UInt16, remote: UInt16, _ d: UnsafeRawBufferPointer, _ q: inout L2CAPTransmitQueue) {
        let le = lowEnergy
        func refuse(_ me: inout L2CAPLink, _ q: inout L2CAPTransmitQueue, _ r: UInt16) {
            if le { me.signal(&q, 0x15, id) { $0.zeros(8); $0.u16(r) } }
            else { me.signal(&q, 0x03, id) { $0.u16(0); $0.u16(remote); $0.u16(r); $0.u16(0) } }
        }
        guard let l = listeners.firstIndex({ $0.psm == psm && $0.lowEnergy == le }) else { refuse(&self, &q, 2); return }
        guard validRemote(remote) else { refuse(&self, &q, le ? 9 : 6); return }
        guard !remoteInUse(remote) else { refuse(&self, &q, le ? 0xa : 7); return }
        if le && (Bytes.r16(d, 4) < 23 || Bytes.r16(d, 6) < 23) { refuse(&self, &q, 0xb); return }
        guard let i = allocate(psm, credit: le) else { refuse(&self, &q, 4); return }
        channels[i].remote = remote; channels[i].incoming = true; channels[i].ident = id
        if le {
            channels[i].remoteMTU = Bytes.r16(d, 4); channels[i].remoteMPS = Bytes.r16(d, 6); channels[i].remoteCredits = Bytes.r16(d, 8)
        }
        guard listeners[l].deferred else { respond(i, 0, &q); return }
        channels[i].state = .waiting; channels[i].deadline = now + 30_000
        let local = channels[i].local
        if !le { signal(&q, 0x03, id) { $0.u16(local); $0.u16(remote); $0.u16(1); $0.u16(1) } }
        post(.requested(channel: local, psm: psm))
    }

    mutating func command(_ code: UInt8, _ id: UInt8, _ d: UnsafeRawBufferPointer, _ q: inout L2CAPTransmitQueue) {
        let a = Bytes.r16(d, 0), b = Bytes.r16(d, 2)
        switch (code, lowEnergy) {
        case (0x01, _):
            if let i = channels.firstIndex({ $0.state != .closed && $0.state != .open && $0.state != .waiting && $0.ident == id }) { close(i, 0xffff) }
        case (0x02, false) where d.count == 4, (0x14, true) where d.count == 10:
            incoming(id, psm: a, remote: b, d, &q)
        case (0x03, false) where d.count == 8:
            guard let i = pending(id, .connecting), channels[i].local == b else { return }
            switch Bytes.r16(d, 4) {
            case 0:
                guard validRemote(a), !remoteInUse(a) else { close(i, 0xffff); return }
                channels[i].remote = a
                configure(i, &q)
            case 1: channels[i].deadline = now + 60_000
            case let r: close(i, r)
            }
        case (0x04, false) where d.count >= 4:
            guard let i = index(a), channels[i].state == .configuring || channels[i].state == .open else { rejectChannels(&q, id, a, 0); return }
            configureRequest(i, id, more: b & 1 != 0, Bytes.rest(d, from: 4), &q)
        case (0x05, false) where d.count >= 6:
            guard let i = pending(id, .configuring), channels[i].local == a else { return }
            switch Bytes.r16(d, 4) {
            case 0:
                if b & 1 != 0 {
                    // Fetch the rest of a split response.
                    let n = nextIdent(), remote = channels[i].remote
                    channels[i].ident = n
                    signal(&q, 0x04, n) { $0.u16(remote); $0.u16(0) }
                    return
                }
                channels[i].ours = true
                if channels[i].theirs { opened(i) }
            case 1:
                // Adopt a smaller MTU the peer proposes.
                var o = 6
                while o + 2 <= d.count {
                    let n = Int(d[o + 1])
                    guard o + 2 + n <= d.count else { break }
                    if d[o] & 0x7f == 1 && n == 2 { channels[i].mtu = max(48, min(channels[i].mtu, Bytes.r16(d, o + 2))) }
                    o += 2 + n
                }
                if channels[i].attempts < 3 { configure(i, &q) } else { abandon(i, &q) }
            case 4: channels[i].deadline = now + 60_000
            default: abandon(i, &q)
            }
        case (0x06, _) where d.count == 4:
            guard let i = index(a), channels[i].remote == b, channels[i].state != .connecting else { rejectChannels(&q, id, a, b); return }
            signal(&q, 0x07, id) { $0.u16(a); $0.u16(b) }
            close(i, 0)
        case (0x07, _) where d.count == 4:
            if let i = pending(id, .closing), channels[i].local == b, channels[i].remote == a { close(i, 0) }
        case (0x08, false):
            withUnsafeBytes(of: (UInt32(9) | UInt32(id) << 8 | UInt32(min(d.count, 44)) << 16).littleEndian) {
                _ = q.push(handle, L2CAP.signaling, $0, Bytes.part(d, 0, min(d.count, 44)))
            }
        case (0x09, false): break
        case (0x0a, false) where d.count == 2:
            let fixed = fixedChannels | 2
            switch a {
            case 2: signal(&q, 0x0b, id) { $0.u16(2); $0.u16(0); $0.u32(0x80) }
            case 3: signal(&q, 0x0b, id) { $0.u16(3); $0.u16(0); $0.u64(fixed) }
            default: signal(&q, 0x0b, id) { $0.u16(a); $0.u16(1) }
            }
        case (0x0b, false) where d.count >= 4:
            if a == 2 && b == 0 && d.count >= 8 { remoteFeatures = Bytes.r32(d, 4) }
        case (0x12, true) where d.count == 8:
            let p = BluetoothLEParameters(d, 0)
            signal(&q, 0x13, id) { $0.u16(p.isValid ? 0 : 1) }
            if p.isValid { post(.parameters(p)) }
        case (0x15, true) where d.count == 10:
            guard let i = pending(id, .connecting) else { return }
            let r = Bytes.r16(d, 8)
            guard r == 0 else { close(i, r); return }
            guard validRemote(a), !remoteInUse(a), b >= 23, Bytes.r16(d, 4) >= 23 else { close(i, 0xffff); return }
            channels[i].remote = a; channels[i].remoteMTU = b
            channels[i].remoteMPS = Bytes.r16(d, 4); channels[i].remoteCredits = Bytes.r16(d, 6)
            opened(i)
        case (0x16, true) where d.count == 4:
            guard let i = channels.firstIndex({ $0.state == .open && $0.creditBased && $0.remote == a }) else { return }
            let total = Int(channels[i].remoteCredits) + Int(b)
            guard b > 0, total <= 0xffff else { disconnect(channels[i].local, &q); return }
            channels[i].remoteCredits = UInt16(total)
            segment(i, &q)
        case (0x13, true), (0x18, _), (0x1a, _): break
        default: reject(&q, id)
        }
    }

    mutating func abandon(_ i: Int, _ q: inout L2CAPTransmitQueue) {
        disconnect(channels[i].local, &q)
        close(i, 0xffff)
    }

    mutating func configureRequest(_ i: Int, _ id: UInt8, more: Bool, _ o: UnsafeRawBufferPointer, _ q: inout L2CAPTransmitQueue) {
        let remote = channels[i].remote
        var at = 0, peerMTU: UInt16?
        var result: UInt16 = 0
        var reply: UInt8 = 0, unknown = Bytes.empty
        while at < o.count {
            guard at + 2 <= o.count, at + 2 + Int(o[at + 1]) <= o.count else { reject(&q, id); return }
            let t = o[at] & 0x7f, n = Int(o[at + 1]), v = Bytes.part(o, at + 2, n)
            switch t {
            case 1 where n == 2:
                let m = Bytes.r16(v, 0)
                if m < 48 { result = 1; reply = 1 } else { peerMTU = m }
            case 2 where n == 2, 3 where n == 22, 5 where n == 1: break
            case 4 where n == 9:
                if v[0] != 0 { result = 1; reply = 4 }
            default:
                if o[at] & 0x80 == 0 && result == 0 { result = 3; unknown = Bytes.part(o, at, 2 + n) }
            }
            at += 2 + n
        }
        let flags: UInt16 = more ? 1 : 0
        signal(&q, 0x05, id) { w in
            w.u16(remote); w.u16(flags); w.u16(result)
            if reply == 1 { w.u8(1); w.u8(2); w.u16(48) }
            if reply == 4 { w.u8(4); w.u8(9); w.zeros(9) }
            if result == 3 && unknown.count <= 48 { w.raw(unknown) }
        }
        guard result == 0 else { return }
        if let peerMTU { channels[i].remoteMTU = peerMTU }
        guard !more else { return }
        channels[i].theirs = true
        if channels[i].ours && channels[i].state == .configuring { opened(i) }
    }
}
