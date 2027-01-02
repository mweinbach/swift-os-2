public struct GPRPacket {
    public var source: UInt32, destination: UInt32, token: UInt32, opcode: UInt32
    public var payload: UnsafeRawBufferPointer

    public init?(_ b: UnsafeRawBufferPointer) {
        let h = Bytes.r32(b, 0)
        let head = Int((h >> 4) & 0xf) * 4, size = Int(h >> 8)
        guard b.count >= 24, h & 0xf == 0, head >= 24, size >= head, size <= b.count else { return nil }
        source = Bytes.r32(b, 8); destination = Bytes.r32(b, 12); token = Bytes.r32(b, 16); opcode = Bytes.r32(b, 20)
        payload = Bytes.part(b, head, size - head)
    }

    public static func header(_ w: inout ByteWriter, domain: UInt8, from: UInt32, to: UInt32, token: UInt32, opcode: UInt32, bytes: Int) {
        w.u32(0x60 | UInt32(bytes + 24) << 8); w.u32(UInt32(domain) | 3 << 8)
        w.u32(from); w.u32(to); w.u32(token); w.u32(opcode)
    }
}

public enum AudioGraphStep: UInt32 { case prepare = 0x0100_1001, start, stop, close, flush }

/// Client of the audio graph manager on the DSP. Graph descriptions are
/// supplied by the caller as encoded parameter blocks.
public struct AudioReach<C: MessageChannel, K: DriverClock> {
    public static var channelName: StaticString { "adsp_apps" }
    public var channel: C
    public var clock: K
    public let domain: UInt8
    public fileprivate(set) var lastStatus: UInt32 = 0
    let tx: UnsafeMutableRawBufferPointer, rx: UnsafeMutableRawBufferPointer
    var token: UInt32 = 0x8000_0000
    var finished: FixedQueue<UInt32>

    public init?(channel: C, clock: K, domain: UInt8 = 2, arena: inout StorageArena) {
        self.channel = channel; self.clock = clock; self.domain = domain
        tx = arena.bytes(4096); rx = arena.bytes(4096)
        finished = FixedQueue(arena.table(UInt32.self, 64))
        guard !arena.exhausted else { return nil }
    }

    mutating func note(_ b: UnsafeRawBufferPointer) {
        if let p = GPRPacket(b), p.opcode == 0x0500_1004 || p.opcode == 0x0500_1005 { _ = finished.push(p.token) }
    }

    mutating func call(_ op: UInt32, _ bytes: Int, expect: UInt32 = 0x0200_1005, framed: Bool = true, _ body: (inout ByteWriter) -> Void) -> UInt32? {
        token = (token &+ 1) | 0x8000_0000
        let t = token
        var w = ByteWriter(tx)
        // Memory mapping commands carry their payload without the command header.
        let head = framed ? 16 : 0
        GPRPacket.header(&w, domain: domain, from: 1, to: 1, token: t, opcode: op, bytes: bytes + head)
        if framed { w.zeros(12); w.u32(UInt32(bytes)) }
        body(&w)
        guard w.ok, w.count == bytes + head + 24 else { return nil }
        var me = self, c = channel, k = clock
        let n = c.transact(w.written, into: rx, clock: &k, other: { me.note($0) }) {
            guard let p = GPRPacket($0) else { return false }
            return p.token == t && (p.opcode == expect || p.opcode == 0x0200_1005)
        }
        finished = me.finished; channel = c; clock = k
        guard let n, let p = GPRPacket(Bytes.frozen(rx, n)) else { lastStatus = 0xffff_ffff; return nil }
        if p.opcode == 0x0200_1005 {
            lastStatus = p.payload.count >= 8 ? Bytes.r32(p.payload, 4) : 0xffff_ffff
            return lastStatus == 0 && expect == p.opcode ? 0 : nil
        }
        lastStatus = 0
        return Bytes.le32(p.payload, 0)
    }

    public mutating func isReady() -> Bool { (call(0x0100_1021, 0, expect: 0x0200_1007) { _ in } ?? 0) != 0 }

    public mutating func open(_ graph: UnsafeRawBufferPointer) -> DriverStatus {
        guard graph.count > 0, graph.count <= 4000, graph.count % 8 == 0 else { return .invalidArgument }
        return call(0x0100_1000, graph.count) { $0.raw(graph) } != nil ? .success : .fault
    }

    public mutating func configure(_ params: UnsafeRawBufferPointer) -> DriverStatus {
        guard params.count > 0, params.count <= 4000, params.count % 8 == 0 else { return .invalidArgument }
        return call(0x0100_1006, params.count) { $0.raw(params) } != nil ? .success : .fault
    }

    public mutating func step(_ s: AudioGraphStep, _ subgraphs: UnsafeBufferPointer<UInt32>) -> DriverStatus {
        guard subgraphs.count > 0, subgraphs.count <= 32 else { return .invalidArgument }
        let inner = Bytes.alignUp(4 + subgraphs.count * 4, 8)
        return call(s.rawValue, 16 + inner) { w in
            w.u32(1); w.u32(0x0800_1005); w.u32(UInt32(inner)); w.u32(0); w.u32(UInt32(subgraphs.count))
            var i = 0
            while i < subgraphs.count { w.u32(subgraphs[i]); i += 1 }
            w.align(8)
        } != nil ? .success : .fault
    }

    public mutating func map(_ b: DMABuffer) -> UInt32? {
        guard b.device & 0xfff == 0, b.length > 0, b.length < 1 << 30 else { return nil }
        return call(0x0100_100c, 20, expect: 0x0200_1001, framed: false) { w in
            w.u16(3); w.u16(1); w.u32(0); w.u64(b.device); w.u32(UInt32(Bytes.alignUp(Int(b.length), 4096)))
        }
    }

    public mutating func unmap(_ h: UInt32) -> DriverStatus {
        call(0x0100_100d, 4, framed: false) { $0.u32(h) } != nil ? .success : .fault
    }

    /// Queues one period on a shared-memory endpoint.
    public mutating func queue(port: UInt32, endpoint: UInt32, handle: UInt32, address: UInt64, bytes: UInt32,
                               capture: Bool, tag: UInt32) -> DriverStatus {
        guard tag < 0x8000_0000 else { return .invalidArgument }
        return withUnsafeTemporaryAllocation(byteCount: 68, alignment: 4) { b -> DriverStatus in
            var w = ByteWriter(b)
            GPRPacket.header(&w, domain: domain, from: port, to: endpoint, token: tag,
                             opcode: capture ? 0x0400_100b : 0x0400_100a, bytes: capture ? 32 : 44)
            w.u64(address); w.u32(handle); w.u32(bytes)
            w.zeros(capture ? 16 : 28)
            return channel.send(w.written)
        }
    }

    public mutating func completed() -> UInt32? {
        var budget = 16
        while finished.count == 0 && budget > 0, let n = channel.receive(into: rx) { note(Bytes.frozen(rx, n)); budget -= 1 }
        return finished.pop()
    }
}

/// A finished period on a shared-memory endpoint.
public struct AudioReachCompletion {
    public var port: UInt32
    public var tag: UInt32
    public var capture: Bool
    public var address: UInt64
    public var status: UInt32
    public var bytes: UInt32
}

struct AudioReachLinkState<C: MessageChannel, K: DriverClock> {
    var core: AudioReach<C, K>
    var done: FixedList<AudioReachCompletion>
    var scratch: UnsafeMutableRawBufferPointer
    var nextPort: UInt32 = 0x1000_0000
    var lastOpcode: UInt32 = 0
    var lastSend = DriverStatus.success
    var dropped = 0
    var timeout: UInt64 = 2_000_000
    var claimed: UInt8 = 0
}

/// The one GPR channel to the audio DSP, shared by the clock manager and
/// every stream. Copies refer to the same state.
public struct AudioReachLink<C: MessageChannel, K: DriverClock> {
    public static var arenaBytes: Int { 16384 }
    let state: UnsafeMutablePointer<AudioReachLinkState<C, K>>

    public init?(channel: C, clock: K, domain: UInt8 = 2, arena: inout StorageArena) {
        guard let core = AudioReach(channel: channel, clock: clock, domain: domain, arena: &arena) else { return nil }
        let done = FixedList(arena.table(AudioReachCompletion.self, 48))
        let scratch = arena.bytes(2048)
        guard !arena.exhausted, let s = arena.place(AudioReachLinkState(core: core, done: done, scratch: scratch)) else { return nil }
        state = s
    }

    /// Raw status of the last command; all ones when no reply came.
    public var lastStatus: UInt32 { state.pointee.core.lastStatus }
    public var lastOpcode: UInt32 { state.pointee.lastOpcode }
    public var dropped: Int { state.pointee.dropped }
    public var timeoutMicroseconds: UInt64 {
        get { state.pointee.timeout }
        nonmutating set { state.pointee.timeout = min(max(newValue, 1000), 10_000_000) }
    }
    var scratch: UnsafeMutableRawBufferPointer { state.pointee.scratch }

    func now() -> UInt64 { state.pointee.core.clock.now() }
    var ticksPerSecond: UInt64 { state.pointee.core.clock.ticksPerSecond }

    /// Each direction has one fixed graph.
    func claim(capture: Bool) -> Bool {
        let bit: UInt8 = capture ? 2 : 1
        guard state.pointee.claimed & bit == 0 else { return false }
        state.pointee.claimed |= bit
        return true
    }
    func unclaim(capture: Bool) { state.pointee.claimed &= ~(capture ? 2 : 1) }

    func allocatePort() -> UInt32 {
        let p = state.pointee.nextPort
        state.pointee.nextPort = p >= 0x1fff_ffff ? 0x1000_0000 : p + 1
        return p
    }

    func note(_ b: UnsafeRawBufferPointer) {
        guard let p = GPRPacket(b) else { return }
        let d = p.payload
        let c: AudioReachCompletion
        switch p.opcode {
        case 0x0500_1004 where d.count >= 16:
            c = AudioReachCompletion(port: p.destination, tag: p.token, capture: false, address: Bytes.r64(d, 0),
                                     status: Bytes.r32(d, 12), bytes: 0)
        case 0x0500_1005 where d.count >= 20:
            // Samples start at the buffer's address. A timestamp follows the size.
            c = AudioReachCompletion(port: p.destination, tag: p.token, capture: true, address: Bytes.r64(d, 4),
                                     status: Bytes.r32(d, 0), bytes: Bytes.r32(d, 16))
        case 0x0200_1005 where d.count >= 8 && p.token < 0x8000_0000 && Bytes.r32(d, 4) != 0:
            // A refused data command comes back as a basic result.
            let op = Bytes.r32(d, 0)
            guard op == 0x0400_100a || op == 0x0400_100b else { return }
            c = AudioReachCompletion(port: p.destination, tag: p.token, capture: op == 0x0400_100b, address: 0,
                                     status: Bytes.r32(d, 4), bytes: 0)
        default:
            return
        }
        if state.pointee.done.isFull { state.pointee.done.remove(at: 0); state.pointee.dropped += 1 }
        state.pointee.done.append(c)
    }

    public func poll() {
        let rx = state.pointee.core.rx
        var budget = 32
        while budget > 0, let n = state.pointee.core.channel.receive(into: rx) {
            note(Bytes.frozen(rx, n)); budget -= 1
        }
    }

    func completion(port: UInt32) -> AudioReachCompletion? {
        guard let i = state.pointee.done.firstIndex({ $0.port == port }) else { return nil }
        let c = state.pointee.done[i]
        state.pointee.done.remove(at: i)
        return c
    }

    func forget(port: UInt32) {
        poll()
        var i = state.pointee.done.count
        while i > 0 { i -= 1; if state.pointee.done[i].port == port { state.pointee.done.remove(at: i) } }
    }

    /// Sends one command and waits for its reply. Returns the reply
    /// payload, valid until the next call.
    func request(_ op: UInt32, from: UInt32 = 1, to: UInt32 = 1, expect: UInt32 = 0x0200_1005,
                 _ body: UnsafeRawBufferPointer, header: (UInt64, UInt32, UInt32)? = nil) -> UnsafeRawBufferPointer? {
        let tx = state.pointee.core.tx, rx = state.pointee.core.rx
        let t = (state.pointee.core.token &+ 1) | 0x8000_0000
        state.pointee.core.token = t
        state.pointee.lastOpcode = op
        state.pointee.core.lastStatus = 0xffff_ffff
        var w = ByteWriter(tx)
        GPRPacket.header(&w, domain: state.pointee.core.domain, from: from, to: to, token: t, opcode: op,
                         bytes: body.count + (header == nil ? 0 : 16))
        if let h = header { w.u64(h.0); w.u32(h.1); w.u32(h.2) }
        w.raw(body)
        guard w.ok else { state.pointee.lastSend = .invalidArgument; return nil }
        var k = state.pointee.core.clock
        let limit = state.pointee.timeout
        let packet = w.written
        var sent = DriverStatus.busy
        _ = k.wait(microseconds: limit) {
            sent = state.pointee.core.channel.send(packet)
            guard sent == .busy else { return true }
            if let n = state.pointee.core.channel.receive(into: rx) { note(Bytes.frozen(rx, n)) }
            return false
        }
        state.pointee.lastSend = sent
        var got: Int?
        if sent == .success {
            _ = k.wait(microseconds: limit) {
                guard let n = state.pointee.core.channel.receive(into: rx), n <= rx.count else { return false }
                let b = Bytes.frozen(rx, n)
                if let p = GPRPacket(b), p.token == t, p.opcode == expect || p.opcode == 0x0200_1005 { got = n; return true }
                note(b)
                return false
            }
        }
        state.pointee.core.clock = k
        guard let n = got, let p = GPRPacket(Bytes.frozen(rx, n)) else { return nil }
        if p.opcode == 0x0200_1005 {
            guard p.payload.count >= 8 else { return nil }
            state.pointee.core.lastStatus = Bytes.r32(p.payload, 4)
            return expect == p.opcode && Bytes.r32(p.payload, 4) == 0 ? p.payload : nil
        }
        state.pointee.core.lastStatus = 0
        return p.payload
    }

    /// True when the last command never left the host.
    var unsent: Bool { state.pointee.lastSend != .success }

    var failure: DriverStatus {
        if state.pointee.lastSend != .success { return state.pointee.lastSend == .busy ? .timedOut : state.pointee.lastSend }
        return state.pointee.core.lastStatus == 0xffff_ffff ? .timedOut : .fault
    }

    func command(_ op: UInt32, from: UInt32 = 1, to: UInt32 = 1, _ params: UnsafeRawBufferPointer) -> DriverStatus {
        request(op, from: from, to: to, params, header: (0, 0, UInt32(params.count))) != nil ? .success : failure
    }

    /// Same command with its parameters in mapped shared memory.
    func command(_ op: UInt32, shared address: UInt64, handle: UInt32, bytes: Int) -> DriverStatus {
        request(op, Bytes.empty, header: (address, handle, UInt32(bytes))) != nil ? .success : failure
    }

    public func isReady() -> Bool {
        guard let r = request(0x0100_1021, expect: 0x0200_1007, Bytes.empty, header: (0, 0, 0)) else { return false }
        return Bytes.r32(r, 0) != 0
    }

    /// Waits for the DSP's audio framework after the processor boots.
    public func waitUntilReady(attempts: Int = 20) -> DriverStatus {
        var i = 0
        while i < min(max(attempts, 1), 100) {
            if isReady() { return .success }
            state.pointee.core.clock.delay(microseconds: 50_000)
            i += 1
        }
        return .timedOut
    }

    func step(_ s: AudioGraphStep, _ subgraph: UInt32) -> DriverStatus {
        var w = ByteWriter(scratch)
        w.u32(1); w.u32(0x0800_1005); w.u32(8); w.u32(0); w.u32(1); w.u32(subgraph)
        return command(s.rawValue, w.written)
    }

    /// Registers memory with the DSP and returns its handle.
    public func map(address: UInt64, bytes: Int) -> UInt32? {
        guard address & 0xfff == 0, bytes > 0, bytes < 1 << 30 else { return nil }
        var w = ByteWriter(scratch)
        w.u16(3); w.u16(1); w.u32(0); w.u64(address); w.u32(UInt32(Bytes.alignUp(bytes, 4096)))
        guard let r = request(0x0100_100c, expect: 0x0200_1001, w.written), r.count >= 4 else { return nil }
        let h = Bytes.r32(r, 0)
        return h == 0 ? nil : h
    }

    public func unmap(_ h: UInt32) -> DriverStatus {
        var w = ByteWriter(scratch)
        w.u32(h)
        return request(0x0100_100d, w.written) != nil ? .success : failure
    }

    func queue(port: UInt32, endpoint: UInt32, handle: UInt32, address: UInt64, bytes: UInt32,
               capture: Bool, tag: UInt32) -> DriverStatus {
        var w = ByteWriter(scratch)
        GPRPacket.header(&w, domain: state.pointee.core.domain, from: port, to: endpoint, token: tag & 0x7fff_ffff,
                         opcode: capture ? 0x0400_100b : 0x0400_100a, bytes: capture ? 32 : 44)
        w.u64(address); w.u32(handle); w.u32(bytes)
        if capture { w.zeros(16) } else { w.zeros(8); w.u32(0xff00); w.zeros(16) }
        return state.pointee.core.channel.send(w.written)
    }
}
