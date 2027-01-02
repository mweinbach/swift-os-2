public struct GLINKChannelState {
    public var name = HardwareName()
    public var local: UInt16 = 0
    public var remote: UInt16 = 0
    public var requested = false
    public var acknowledged = false
    public var remoteOpen = false
    public var advertised = false
    public var intentRequested = false
    public var intentRefused = false
    var slots = Bytes.emptyMutable
    var slotBytes = 0
    public var isOpen: Bool { acknowledged && remoteOpen && advertised }
}

public struct GLINKIntent {
    var channel: UInt16
    var id: UInt32
    var size: Int
    var filled = 0
    var slot = -1
    var busy = false
    var complete = false
    /// Offered to the peer.
    var offered = false
    /// Held back to satisfy an explicit request from the peer.
    var spare = false
    var order: UInt32 = 0
}

/// GLINK over shared memory: named channels with credit-based flow control.
/// The peer may only send into receive buffers ("intents") offered to it.
public struct GLINK<Bell: MailboxController>: MessageChannelHost {
    public static var descriptorItem: UInt16 { 478 }
    public static var transmitItem: UInt16 { 479 }
    public static var receiveItem: UInt16 { 480 }

    let descriptor: UnsafeMutableRawBufferPointer
    let tx: UnsafeMutableRawBufferPointer
    var rx: UnsafeRawBufferPointer
    let txAt: Int
    let rxAt: Int
    public var bell: Bell
    let bellChannel: UInt32
    public private(set) var channels: FixedList<GLINKChannelState>
    var local: FixedList<GLINKIntent>
    var remote: FixedList<GLINKIntent>
    public private(set) var negotiated = false
    public private(set) var faulted = false
    public private(set) var features: UInt32 = 1
    public private(set) var dropped = 0
    /// Asks the peer for a doorbell once it frees room in a full FIFO.
    /// Off by default because it adds a command to the wire.
    public var notifyWhenBlocked = false
    public private(set) var notifications = 0
    var notifiedAt = -1
    var staging = Bytes.emptyMutable
    var chunkBytes = 0
    var splitChannel: UInt16 = 0
    var splitIntent: UInt32 = 0
    var splitSent = 0
    var splitTotal = 0
    var sequence: UInt32 = 0
    var nextIntent: UInt32 = 1

    /// `descriptor` holds tail and head for each direction. `peerSide`
    /// selects the opposite pair, which only a test peer needs.
    public init?(descriptor: UnsafeMutableRawBufferPointer, transmit: UnsafeMutableRawBufferPointer,
                 receive: UnsafeRawBufferPointer = Bytes.empty, bell: Bell, bellChannel: UInt32,
                 arena: inout StorageArena, channels: Int = 16, intents: Int = 128, peerSide: Bool = false) {
        guard descriptor.count >= 16, transmit.count >= 256, transmit.count % 8 == 0,
              receive.count == 0 || (receive.count >= 256 && receive.count % 8 == 0) else { return nil }
        self.descriptor = descriptor
        tx = transmit; rx = receive
        txAt = peerSide ? 8 : 0; rxAt = peerSide ? 0 : 8
        self.bell = bell; self.bellChannel = bellChannel
        self.channels = FixedList(arena.table(GLINKChannelState.self, channels))
        local = FixedList(arena.table(GLINKIntent.self, intents))
        remote = FixedList(arena.table(GLINKIntent.self, intents))
        guard !arena.exhausted else { return nil }
        Bytes.setShared32(0, descriptor, txAt + 4)
        Bytes.setShared32(0, descriptor, rxAt)
    }

    /// The peer creates the receive FIFO when it starts.
    public mutating func attachReceive(_ fifo: UnsafeRawBufferPointer) -> Bool {
        guard fifo.count >= 256, fifo.count % 8 == 0 else { return false }
        rx = fifo
        return true
    }
    public var hasReceive: Bool { rx.count > 0 }

    // MARK: FIFOs

    private func positions(_ at: Int, _ size: Int) -> (tail: Int, head: Int)? {
        let t = Int(Bytes.shared32(descriptor, at)), h = Int(Bytes.shared32(descriptor, at + 4))
        guard t < size, h < size, (t | h) & 7 == 0 else { return nil }
        return (t, h)
    }

    private mutating func post(_ cmd: UInt16, _ a: UInt16, _ b: UInt32, extra: (UInt32, UInt32)? = nil,
                               _ body: UnsafeRawBufferPointer = Bytes.empty) -> DriverStatus {
        guard !faulted else { return .fault }
        guard let (t, h) = positions(txAt, tx.count) else { faulted = true; return .fault }
        let head = extra == nil ? 8 : 16
        let total = Bytes.alignUp(head + body.count, 8)
        guard total <= tx.count - 16 else { return .invalidArgument }
        let free = t <= h ? tx.count - h + t : t - h
        guard total + 16 <= free else {
            if notifyWhenBlocked && notifiedAt != t && free >= 24 {
                // Uses the eight bytes held back for this request.
                var words: (UInt32, UInt32) = (UInt32(13).littleEndian, 0)
                withUnsafeBytes(of: &words) { Bytes.ringWrite($0, into: tx, at: h) }
                Bytes.setShared32(UInt32((h + 8) % tx.count), descriptor, txAt + 4)
                _ = bell.send(channel: bellChannel, message: 0)
                notifiedAt = t
                notifications += 1
            }
            return .busy
        }
        notifiedAt = -1
        var words: (UInt32, UInt32, UInt32, UInt32) = ((UInt32(cmd) | UInt32(a) << 16).littleEndian, b.littleEndian,
                                                       (extra?.0 ?? 0).littleEndian, (extra?.1 ?? 0).littleEndian)
        withUnsafeBytes(of: &words) { Bytes.ringWrite(Bytes.part($0, 0, head), into: tx, at: h) }
        Bytes.ringWrite(body, into: tx, at: h + head)
        Bytes.setShared32(UInt32((h + total) % tx.count), descriptor, txAt + 4)
        _ = bell.send(channel: bellChannel, message: 0)
        return .success
    }

    public mutating func start() -> DriverStatus { post(0, 1, features) }

    // MARK: Channels

    public func channel(_ name: StaticString) -> UInt16? {
        channels.firstIndex { $0.name.matches(name) }.map { channels[$0].local }
    }

    private func index(local id: UInt16) -> Int? { channels.firstIndex { $0.local == id } }
    private func index(remote id: UInt16) -> Int? { channels.firstIndex { $0.remoteOpen && $0.remote == id } }

    public func isOpen(_ id: UInt16) -> Bool { index(local: id).map { channels[$0].isOpen } ?? false }

    private mutating func entry(_ name: HardwareName) -> Int? {
        if let i = channels.firstIndex({ $0.name == name }) { return i }
        var c = GLINKChannelState()
        c.name = name
        c.local = UInt16(channels.count + 1)
        return channels.append(c) ? channels.count - 1 : nil
    }

    /// Opens a named channel. `storage` is split into `slots` receive buffers.
    public mutating func open(_ name: StaticString, storage: UnsafeMutableRawBufferPointer, slots: Int = 4) -> UInt16? {
        guard negotiated, slots > 1, slots <= 32, storage.count / slots >= 64,
              local.capacity - local.count >= slots,
              let i = entry(HardwareName(literal: name)), !channels[i].requested else { return nil }
        let id = channels[i].local
        guard post(2, id, UInt32(name.utf8CodeUnitCount + 1),
                   UnsafeRawBufferPointer(start: name.utf8Start, count: name.utf8CodeUnitCount + 1)) == .success
        else { return nil }
        channels[i].requested = true
        channels[i].slots = storage
        channels[i].slotBytes = storage.count / slots
        var k = 0
        while k < slots {
            local.append(GLINKIntent(channel: id, id: nextIntent, size: channels[i].slotBytes, slot: k, spare: k == slots - 1))
            nextIntent += 1
            k += 1
        }
        finishOpen(i)
        return id
    }

    private mutating func finishOpen(_ i: Int) {
        let c = channels[i]
        guard c.requested, c.remoteOpen else { return }
        if !c.advertised {
            guard post(4, c.remote, 0) == .success else { return }
            channels[i].advertised = true
        }
        var k = 0
        while k < local.count {
            if local[k].channel == c.local && !local[k].offered && !local[k].spare && !offer(k) { return }
            k += 1
        }
    }

    private mutating func offer(_ k: Int) -> Bool {
        guard post(5, local[k].channel, 1, extra: (UInt32(local[k].size), local[k].id)) == .success else { return false }
        local[k].offered = true
        return true
    }

    public mutating func close(_ id: UInt16) -> DriverStatus {
        guard let i = index(local: id), channels[i].requested else { return .invalidArgument }
        let s = post(3, id, 0)
        guard s == .success else { return s }
        forget(i)
        return s
    }

    private mutating func forget(_ i: Int) {
        let id = channels[i].local
        if splitChannel == id { splitTotal = 0; splitSent = 0; splitChannel = 0 }
        var k = local.count
        while k > 0 { k -= 1; if local[k].channel == id { local.swapRemove(k) } }
        k = remote.count
        while k > 0 { k -= 1; if remote[k].channel == id { remote.swapRemove(k) } }
        var c = GLINKChannelState()
        c.name = channels[i].name
        c.local = id
        channels[i] = c
    }

    // MARK: Data

    /// Lets `send` accept messages longer than one FIFO command. The
    /// remainder of a message waits in `staging` and leaves from `poll()`.
    public mutating func enableSplitting(staging buffer: UnsafeMutableRawBufferPointer, chunk: Int = 8192) -> DriverStatus {
        guard splitTotal == 0 else { return .busy }
        let limit = min(chunk, (tx.count - 32) / 2) & ~7
        guard buffer.count > 0, buffer.count < 1 << 30, limit >= 64 else { return .invalidArgument }
        staging = buffer; chunkBytes = limit
        return .success
    }

    /// Bytes of a split message that have not reached the FIFO.
    public var pendingBytes: Int { splitTotal - splitSent }

    private mutating func flushSplit() {
        while splitSent < splitTotal {
            let n = min(chunkBytes, splitTotal - splitSent)
            let s = post(12, splitChannel, splitIntent, extra: (UInt32(n), UInt32(splitTotal - splitSent - n)),
                         Bytes.part(Bytes.frozen(staging), splitSent, n))
            guard s == .success else { return }
            splitSent += n
        }
        splitTotal = 0; splitSent = 0; splitChannel = 0
    }

    public mutating func send(_ id: UInt16, _ message: UnsafeRawBufferPointer) -> DriverStatus {
        guard !faulted else { return .fault }
        guard let i = index(local: id), channels[i].isOpen else { return .notReady }
        let split = chunkBytes > 0 && message.count > chunkBytes && message.count <= staging.count
        guard message.count > 0, split || message.count + 32 <= tx.count else { return .invalidArgument }
        if splitTotal > 0 {
            flushSplit()
            if splitTotal > 0 && (split || splitChannel == id) { return .busy }
        }
        var best = -1, k = 0
        while k < remote.count {
            let r = remote[k]
            if r.channel == id && !r.busy && r.size >= message.count && (best < 0 || r.size < remote[best].size) { best = k }
            k += 1
        }
        guard best >= 0 else {
            if channels[i].intentRefused { channels[i].intentRefused = false; return .exhausted }
            if !channels[i].intentRequested && post(7, id, UInt32(message.count)) == .success {
                channels[i].intentRequested = true
            }
            return .busy
        }
        if split {
            let intent = remote[best].id
            let s = post(9, id, intent, extra: (UInt32(chunkBytes), UInt32(message.count - chunkBytes)),
                         Bytes.part(message, 0, chunkBytes))
            guard s == .success else { return s }
            remote[best].busy = true; channels[i].intentRefused = false
            _ = Bytes.move(message, into: staging)
            splitChannel = id; splitIntent = intent; splitSent = chunkBytes; splitTotal = message.count
            flushSplit()
            return .success
        }
        let s = post(9, id, remote[best].id, extra: (UInt32(message.count), 0), message)
        if s == .success { remote[best].busy = true; channels[i].intentRefused = false }
        return s
    }

    private func slot(_ c: Int, _ n: GLINKIntent) -> UnsafeMutableRawBufferPointer {
        Bytes.part(channels[c].slots, n.slot * channels[c].slotBytes, n.size)
    }

    public mutating func receive(_ id: UInt16, into out: UnsafeMutableRawBufferPointer) -> Int? {
        poll()
        guard let i = index(local: id) else { return nil }
        while true {
            var best = -1, k = 0
            while k < local.count {
                let n = local[k]
                if n.channel == id && n.complete && (best < 0 || n.order &- local[best].order > 0x8000_0000) { best = k }
                k += 1
            }
            guard best >= 0 else { return nil }
            let n = local[best]
            let reuse = features & 1 != 0 && !n.spare
            guard post(reuse ? 14 : 6, id, n.id) == .success else { return nil }
            let fits = n.filled <= out.count
            if fits { Bytes.copy(Bytes.frozen(slot(i, n), n.filled), into: out) } else { dropped += 1 }
            local[best].busy = false; local[best].complete = false; local[best].filled = 0
            if !reuse {
                local[best].offered = false
                local[best].id = nextIntent
                nextIntent += 1
                finishOpen(i)
            }
            if fits { return n.filled }
        }
    }

    // MARK: Receive path

    /// Processes waiting commands. Stops when a reply cannot be queued.
    public mutating func poll() {
        guard rx.count > 0, !faulted else { return }
        var c = 0
        while c < channels.count { finishOpen(c); c += 1 }
        if splitTotal > 0 { flushSplit() }
        var budget = 256
        while budget > 0 {
            budget -= 1
            guard let (t, h) = positions(rxAt, rx.count) else { faulted = true; return }
            let avail = h >= t ? h - t : rx.count - t + h
            guard avail >= 8 else { return }
            var words: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
            withUnsafeMutableBytes(of: &words) { Bytes.ringRead(rx, at: t, into: $0, min(avail, 16)) }
            let w0 = UInt32(littleEndian: words.0), b = UInt32(littleEndian: words.1)
            let x = UInt32(littleEndian: words.2), y = UInt32(littleEndian: words.3)
            let used = handle(UInt16(truncatingIfNeeded: w0), UInt16(w0 >> 16), b, x, y, t, avail)
            guard used > 0 else { return }
            Bytes.setShared32(UInt32((t + Bytes.alignUp(used, 8)) % rx.count), descriptor, rxAt)
        }
    }

    private mutating func reply(_ cmd: UInt16, _ a: UInt16, _ b: UInt32, _ used: Int = 8) -> Int {
        post(cmd, a, b) == .busy ? 0 : used
    }

    private mutating func fail() -> Int { faulted = true; return 0 }

    private mutating func handle(_ cmd: UInt16, _ a: UInt16, _ b: UInt32, _ x: UInt32, _ y: UInt32, _ t: Int, _ avail: Int) -> Int {
        switch cmd {
        case 0:
            guard a != 0 else { return fail() }
            if a == 1 { features &= b }
            return reply(1, 1, features)
        case 1:
            guard a != 0 else { return fail() }
            if a == 1 && b == features { negotiated = true; return 8 }
            if a == 1 { features &= b }
            return reply(0, 1, features)
        case 2:
            let n = Int(b & 0xffff)
            guard n > 0, n <= 64 else { return fail() }
            guard avail >= 8 + n else { return 0 }
            let name = withUnsafeTemporaryAllocation(byteCount: 64, alignment: 1) { buf -> HardwareName? in
                Bytes.ringRead(rx, at: t + 8, into: buf, n)
                return HardwareName(Bytes.text(Bytes.frozen(buf), 0, n))
            }
            if let name, !name.isEmpty, let i = entry(name) {
                channels[i].remote = a
                channels[i].remoteOpen = true
                finishOpen(i)
            }
            return 8 + n
        case 3:
            guard let i = index(remote: a) else { return reply(11, a, 0) }
            if channels[i].requested {
                // Each side closes its own half; make room for both messages.
                guard let (tt, th) = positions(txAt, tx.count) else { return fail() }
                guard (tt <= th ? tx.count - th + tt : tt - th) >= 32 else { return 0 }
                _ = post(3, channels[i].local, 0)
            }
            let r = reply(11, a, 0)
            if r > 0 { forget(i) }
            return r
        case 4:
            if let i = index(local: a), channels[i].requested { channels[i].acknowledged = true }
            return 8
        case 5:
            let n = Int(b)
            guard n <= (rx.count - 24) / 8 else { return fail() }
            guard avail >= 8 + n * 8 else { return 0 }
            if let i = index(remote: a) {
                var k = 0
                while k < n {
                    var pair: (UInt32, UInt32) = (0, 0)
                    withUnsafeMutableBytes(of: &pair) { Bytes.ringRead(rx, at: t + 8 + k * 8, into: $0, 8) }
                    if !remote.append(GLINKIntent(channel: channels[i].local, id: UInt32(littleEndian: pair.1),
                                                  size: Int(UInt32(littleEndian: pair.0)))) { dropped += 1 }
                    k += 1
                }
            }
            return 8 + n * 8
        case 6, 14:
            if let i = index(remote: a), let k = remote.firstIndex({ $0.channel == channels[i].local && $0.id == b }) {
                if cmd == 14 { remote[k].busy = false } else { remote.swapRemove(k) }
            }
            return 8
        case 7:
            guard let i = index(remote: a) else { return 8 }
            let id = channels[i].local
            guard let k = local.firstIndex({ $0.channel == id && !$0.offered && $0.size >= Int(b) }) else { return reply(8, id, 0) }
            guard let (tt, th) = positions(txAt, tx.count), (tt <= th ? tx.count - th + tt : tt - th) >= 40 else { return 0 }
            _ = offer(k)
            return reply(8, id, 1)
        case 8:
            if let i = index(remote: a) { channels[i].intentRequested = false; channels[i].intentRefused = b == 0 }
            return 8
        case 9, 12:
            guard avail >= 16 else { return 0 }
            let n = Int(x)
            guard n <= rx.count - 16 else { return fail() }
            guard avail >= 16 + n else { return 0 }
            guard let i = index(remote: a),
                  let k = local.firstIndex({ $0.channel == channels[i].local && $0.id == b }), local[k].offered, !local[k].complete
            else { dropped += 1; return 16 + n }
            let at = cmd == 9 ? 0 : local[k].filled
            guard n <= local[k].size - at else { return fail() }
            Bytes.ringRead(rx, at: t + 16, into: Bytes.part(slot(i, local[k]), at, n), n)
            local[k].filled = at + n
            local[k].busy = true
            if y == 0 {
                local[k].complete = true
                sequence &+= 1
                local[k].order = sequence
            }
            return 16 + n
        case 11, 15:
            return 8
        case 13:
            _ = bell.send(channel: bellChannel, message: 0)
            return 8
        default:
            return fail()
        }
    }
}
