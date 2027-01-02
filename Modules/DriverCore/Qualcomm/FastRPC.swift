/// Identifiers the secure world and shared memory use for a coprocessor.
public struct QualcommRemoteIDs: Equatable {
    public var role: RemoteProcessorRole
    public var image: UInt32
    public var deviceTree: UInt32
    public var crashItem: UInt16

    public init?(compatible: UnsafeRawBufferPointer) {
        guard Bytes.hasPrefix(compatible, "qcom,"), Bytes.hasSuffix(compatible, "-pas") else { return nil }
        if Bytes.hasSuffix(compatible, "-adsp-pas") { role = .audio; image = 1; deviceTree = 0x24; crashItem = 423 }
        else if Bytes.hasSuffix(compatible, "-cdsp-pas") { role = .compute; image = 18; deviceTree = 0x25; crashItem = 601 }
        else if Bytes.hasSuffix(compatible, "-soccp-pas") { role = .systemControl; image = 51; deviceTree = 0x41; crashItem = 656 }
        else { return nil }
    }
}

/// Status codes FastRPC calls return. DSP-side codes carry an offset.
public enum FastRPCError {
    public static var failed: Int32 { 0x01 }
    public static var noMemory: Int32 { 0x02 }
    public static var badState: Int32 { 0x0d }
    public static var badParameter: Int32 { 0x0e }
    public static var unsupported: Int32 { 0x14 }
    public static var badHandle: Int32 { 0x2c }
    public static var interrupted: Int32 { 46 }
    public static var noSuchModule: Int32 { 0x3e }
    public static var noSuchMapping: Int32 { 0x48 }
    public static var badSize: Int32 { 0x4d }
    public static var badDescriptor: Int32 { 0x4f }
    public static var noSharedMemory: Int32 { 0x68 }
    public static var transport: Int32 { 0x200 }
    public static var file: Int32 { 0x201 }

    public static func remote(_ code: Int32) -> Int32 { Int32(bitPattern: 0x8000_0400 &+ UInt32(bitPattern: code)) }
    /// The code without the DSP offset.
    public static func code(_ status: Int32) -> Int32 {
        let v = UInt32(bitPattern: status)
        return v >= 0x8000_0400 && v < 0x8001_0400 ? Int32(v - 0x8000_0400) : status
    }
    public static func status(_ r: Int32?) -> DriverStatus {
        guard let r else { return .timedOut }
        switch code(r) {
        case 0: return .success
        case noMemory, noSharedMemory: return .exhausted
        case badParameter, badSize: return .invalidArgument
        case unsupported: return .unsupported
        case badState: return .notReady
        default: return .fault
        }
    }
}

/// Wire format for calls into Hexagon DSPs.
public enum FastRPCWire {
    public static var messageBytes: Int { 40 }
    public static var initHandle: UInt32 { 1 }
    public static var utilitiesHandle: UInt32 { 2 }
    public static var channelName: StaticString { "fastrpcglink-apps-dsp" }
    /// Context value that marks a process state notification.
    public static var notificationContext: UInt64 { 0xabcd_abcd }
    public static var pollEarly: UInt32 { 0xabbc_cdde }
    public static var pollDone: UInt32 { 0xdecaf }

    public static func scalars(method: UInt8, inputs: Int, outputs: Int) -> UInt32? {
        guard method < 32, inputs >= 0, inputs < 256, outputs >= 0, outputs < 256 else { return nil }
        return UInt32(method) << 24 | UInt32(inputs) << 16 | UInt32(outputs) << 8
    }
    public static func method(_ sc: UInt32) -> Int { Int(sc >> 24) & 0x1f }
    public static func inputs(_ sc: UInt32) -> Int { Int(sc >> 16) & 0xff }
    public static func outputs(_ sc: UInt32) -> Int { Int(sc >> 8) & 0xff }
    public static func handles(_ sc: UInt32) -> Int { Int(sc >> 4 & 0xf) + Int(sc & 0xf) }

    /// Bits 0-3 name the protection domain (0 root, 1 user, 2 sensors),
    /// bits 4-7 stay clear for synchronous calls, then slot and sequence.
    public static func context(slot: UInt8, sequence: UInt32, domain: UInt8) -> UInt64 {
        UInt64(sequence) << 16 | UInt64(slot) << 8 | UInt64(domain)
    }

    /// Replies may come back with the domain bits changed.
    public static func sameCall(_ a: UInt64, _ b: UInt64) -> Bool { (a ^ b) & ~0xff == 0 }

    public static func metadataBytes(_ n: Int) -> Int { n * 40 + 16 * 8 + 64 * 4 + 4 }

    public static func encode(client: UInt32, thread: UInt32, context: UInt64, handle: UInt32, scalars: UInt32,
                              address: UInt64, size: UInt64, into out: UnsafeMutableRawBufferPointer) -> Bool {
        var w = ByteWriter(out)
        w.u32(client); w.u32(thread); w.u64(context); w.u32(handle); w.u32(scalars); w.u64(address); w.u64(size)
        return w.ok
    }

    public static func decodeReply(_ b: UnsafeRawBufferPointer) -> (context: UInt64, status: Int32)? {
        guard b.count >= 12 else { return nil }
        return (Bytes.r64(b, 0), Int32(bitPattern: Bytes.r32(b, 8)))
    }
}

/// Any message the DSP sends back.
public enum FastRPCMessage: Equatable {
    public enum Kind: UInt8 {
        case complete = 0
        /// The status is final; completion shows in the poll word.
        case early = 1
        /// Completion is near; a full reply follows.
        case hint = 2
        case signaled = 3
    }
    case reply(context: UInt64, status: Int32, kind: Kind, hintMicroseconds: UInt32)
    /// 0 up, 1 exited, 2 killed, 3 exception, 4 subsystem restart.
    case process(client: UInt32, state: UInt32)
    case signal(client: UInt32, id: UInt32)

    public init?(_ b: UnsafeRawBufferPointer) {
        if b.count == 8 { self = .signal(client: Bytes.r32(b, 4), id: Bytes.r32(b, 0)); return }
        guard let r = FastRPCWire.decodeReply(b) else { return nil }
        if r.context == FastRPCWire.notificationContext {
            guard b.count >= 20, Bytes.r32(b, 8) == 4 else { return nil }
            self = .process(client: Bytes.r32(b, 12), state: Bytes.r32(b, 16))
        } else if b.count >= 24 {
            guard Bytes.r32(b, 20) == 2, let k = Kind(rawValue: UInt8(clamping: Bytes.r32(b, 12))) else { return nil }
            self = .reply(context: r.context, status: r.status, kind: k, hintMicroseconds: Bytes.r32(b, 16))
        } else {
            self = .reply(context: r.context, status: r.status, kind: .complete, hintMicroseconds: 0)
        }
    }
}

/// The DSP a FastRPC node serves, from its `label`.
public enum FastRPCDomain: UInt8 {
    case audio = 0, modem, sensors, compute, general

    public init?(label: UnsafeRawBufferPointer) {
        if Bytes.equal(label, "adsp") { self = .audio }
        else if Bytes.equal(label, "mdsp") { self = .modem }
        else if Bytes.equal(label, "sdsp") { self = .sensors }
        else if Bytes.equal(label, "cdsp") { self = .compute }
        else if Bytes.equal(label, "gdsp") { self = .general }
        else { return nil }
    }
    public var allowsUnsigned: Bool { self == .compute || self == .general }
    public var name: StaticString {
        switch self {
        case .audio: return "adsp"
        case .modem: return "mdsp"
        case .sensors: return "sdsp"
        case .compute: return "cdsp"
        case .general: return "gdsp"
        }
    }
}

/// Addressing rules of one FastRPC node.
public struct FastRPCPlatform: Equatable {
    public var domain: FastRPCDomain
    public var streamShift: UInt64
    public var addressBits: UInt8
    public var pollMode: Bool

    /// `compatible` may be one string or a node's NUL-separated list.
    public init?(compatible: UnsafeRawBufferPointer, label: UnsafeRawBufferPointer) {
        guard let d = FastRPCDomain(label: label) else { return nil }
        var o = 0
        while o < compatible.count {
            let c = Bytes.text(compatible, o, compatible.count - o)
            if Bytes.equal(c, "qcom,kaanapali-fastrpc") || Bytes.equal(c, "qcom,glymur-fastrpc") {
                self.init(domain: d); return
            }
            if Bytes.equal(c, "qcom,fastrpc") {
                self.init(domain: d, streamShift: 32, addressBits: 32, pollMode: false); return
            }
            o += c.count + 1
        }
        return nil
    }

    /// Defaults describe `qcom,kaanapali-fastrpc`.
    public init(domain: FastRPCDomain = .compute, streamShift: UInt64 = 56, addressBits: UInt8? = nil, pollMode: Bool = true) {
        self.domain = domain; self.streamShift = streamShift
        self.addressBits = addressBits ?? (domain == .compute ? 34 : 32)
        self.pollMode = pollMode
    }

    /// One past the highest usable device address.
    public var addressLimit: UInt64 { 1 << UInt64(min(addressBits, 62)) }

    /// The address the DSP expects: the `reg` of the context bank above
    /// the device address.
    public func address(_ device: UInt64, length: UInt64, stream: UInt32) -> UInt64? {
        guard streamShift >= 32, streamShift <= 56, stream < 256, device < addressLimit, length <= addressLimit - device,
              (device + length - (length > 0 ? 1 : 0)) >> streamShift == 0 else { return nil }
        return device | UInt64(stream) << streamShift
    }
}

/// One call in flight through its own packet buffer.
struct FastRPCLane {
    var packet: DMABuffer
    let tag: UInt64
    let slot: UInt8
    /// Extra metadata reserved after the poll word.
    let reserve: Int
    var context: UInt64 = 0
    var count = 0, inputs = 0, used = 0
    var direct: UInt64 = 0
    var busy = false
    var result: Int32?
    var early: Int32?
    var polled = false

    init(packet: DMABuffer, tag: UInt64, slot: UInt8, reserve: Int = 0) {
        self.packet = packet; self.tag = tag; self.slot = slot; self.reserve = reserve
    }

    var base: UInt64 { packet.device | tag }
    var first: Int { Bytes.alignUp(FastRPCWire.metadataBytes(count) + reserve, 128) }
    var pollOffset: Int { FastRPCWire.metadataBytes(count) - 4 }
    var span: DMABuffer { packet.slice(0, used) ?? packet }

    static func needed(_ args: UnsafeBufferPointer<RemoteCallArgument>, direct: UInt64, reserve: Int) -> Int {
        var off = Bytes.alignUp(FastRPCWire.metadataBytes(args.count) + reserve, 128)
        for i in 0..<args.count where args[i].buffer.cpu.count > 0 && !isDirect(direct, i) {
            off = Bytes.alignUp(off + min(args[i].buffer.cpu.count, 1 << 40), 128)
        }
        return Bytes.alignUp(off, 4096)
    }
    static func isDirect(_ mask: UInt64, _ i: Int) -> Bool { i < 64 && mask & (1 << UInt64(i)) != 0 }

    /// Lays out the arguments. Bit i of `direct` passes argument i in place.
    mutating func pack(method: UInt8, _ args: UnsafeBufferPointer<RemoteCallArgument>, direct: UInt64 = 0) -> (UInt32?, DriverStatus) {
        let n = args.count
        var ins = 0
        while ins < n && !args[ins].writable { ins += 1 }
        for i in ins..<n where !args[i].writable { return (nil, .invalidArgument) }
        guard let sc = FastRPCWire.scalars(method: method, inputs: ins, outputs: n - ins) else { return (nil, .invalidArgument) }
        let m = packet.cpu
        let size = Self.needed(args, direct: direct, reserve: reserve)
        guard size <= m.count else { return (nil, .exhausted) }
        count = n; inputs = ins; used = size; self.direct = direct
        result = nil; early = nil; polled = false
        Bytes.zero(Bytes.part(m, 0, first))
        var off = first
        for i in 0..<n {
            let a = args[i].buffer, len = a.cpu.count
            Bytes.w64(UInt64(len), m, i * 16 + 8)
            Bytes.w32(UInt32(i), m, n * 16 + i * 8 + 4)
            guard len > 0 else { continue }
            Bytes.w32(1, m, n * 16 + i * 8)
            if Self.isDirect(direct, i) {
                let skew = a.device & 0xfff
                Bytes.w64(a.device, m, i * 16)
                Bytes.w64((a.device - skew) | tag, m, n * 24 + i * 16)
                Bytes.w64((skew + UInt64(len) + 0xfff) & ~0xfff, m, n * 24 + i * 16 + 8)
            } else {
                Bytes.w64(packet.device + UInt64(off), m, i * 16)
                let page = off & ~0xfff
                Bytes.w64(base + UInt64(page), m, n * 24 + i * 16)
                Bytes.w64(UInt64(Bytes.alignUp(off + len, 4096) - page), m, n * 24 + i * 16 + 8)
                if i < ins { _ = Bytes.move(Bytes.frozen(a.cpu), into: m, at: off) } else { Bytes.zero(Bytes.part(m, off, len)) }
                off = Bytes.alignUp(off + len, 128)
            }
        }
        return (sc, .success)
    }

    /// Where argument `i` sits in the packet, from the layout `pack` used.
    func offset(_ i: Int, _ args: UnsafeBufferPointer<RemoteCallArgument>) -> Int {
        var off = first
        for k in 0..<i where args[k].buffer.cpu.count > 0 && !Self.isDirect(direct, k) {
            off = Bytes.alignUp(off + args[k].buffer.cpu.count, 128)
        }
        return off
    }

    func unpack(_ args: UnsafeBufferPointer<RemoteCallArgument>) {
        guard result == 0 else { return }
        var off = first
        for i in 0..<min(count, args.count) {
            let a = args[i].buffer.cpu
            guard a.count > 0, !Self.isDirect(direct, i) else { continue }
            if i >= inputs { _ = Bytes.move(Bytes.part(Bytes.frozen(packet.cpu), off, a.count), into: a) }
            off = Bytes.alignUp(off + a.count, 128)
        }
    }

    /// Takes a reply addressed to this call.
    mutating func accept(_ ctx: UInt64, _ status: Int32, _ kind: FastRPCMessage.Kind) -> Bool {
        guard busy, result == nil, FastRPCWire.sameCall(ctx, context) else { return false }
        switch kind {
        case .complete, .signaled: result = status
        case .early: early = status
        case .hint: break
        }
        return true
    }

    var watchesPoll: Bool { busy && result == nil && (early != nil || polled) }
    mutating func checkPoll() {
        guard watchesPoll else { return }
        let v = Bytes.shared32(packet.cpu, pollOffset)
        if v == FastRPCWire.pollDone { result = 0 } else if v == FastRPCWire.pollEarly, let e = early { result = e }
    }
}

/// One FastRPC session that runs a single call at a time. Arguments are
/// copied through the session's packet buffer.
public struct FastRPCSession<Channel: MessageChannel, Clock: DriverClock> {
    public var channel: Channel
    public var clock: Clock
    var lane: FastRPCLane
    public let client: UInt32
    /// The protection domain in the context's low bits: 0 root, 1 user.
    public let domain: UInt8
    public var timeoutMicroseconds: UInt64 = 5_000_000
    /// Set after a timeout: the DSP may still write the packet buffer.
    public private(set) var wedged = false
    /// Why the last call returned no status.
    public private(set) var failure = DriverStatus.success
    private var sequence: UInt32 = 0

    public init?(channel: Channel, clock: Clock, packet: DMABuffer, stream: UInt8, streamShift: UInt64 = 56,
                 client: UInt32, domain: UInt8 = 0) {
        guard streamShift >= 32, streamShift <= 56, packet.device >> streamShift == 0,
              packet.device & 0xfff == 0, packet.cpu.count >= 4096, packet.cpu.count % 4096 == 0,
              (packet.device + packet.length - 1) >> streamShift == 0 else { return nil }
        self.channel = channel; self.clock = clock
        lane = FastRPCLane(packet: packet, tag: UInt64(stream) << streamShift, slot: 1)
        self.client = client; self.domain = domain
    }

    public mutating func attach() -> DriverStatus {
        var id = client.littleEndian
        return withUnsafeMutableBytes(of: &id) { b in
            var a = RemoteCallArgument(DMABuffer(cpu: b, physical: 0), writable: false)
            return withUnsafePointer(to: &a) { p -> DriverStatus in
                guard let r = call(handle: FastRPCWire.initHandle, method: 0, kernel: true,
                                   UnsafeBufferPointer(start: p, count: 1)) else { return failure }
                return r == 0 ? .success : .denied
            }
        }
    }

    public mutating func call(handle: UInt32, method: UInt8, kernel: Bool = false,
                              _ args: UnsafeBufferPointer<RemoteCallArgument>) -> Int32? {
        guard !wedged else { failure = .timedOut; return nil }
        let (sc, packed) = lane.pack(method: method, args)
        guard let sc else { failure = packed; return nil }
        sequence &+= 1
        lane.context = FastRPCWire.context(slot: lane.slot, sequence: sequence, domain: domain)
        var ch = channel, l = lane, clk = clock, lost = false
        let id = client, limit = timeoutMicroseconds
        failure = withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { msg -> DriverStatus in
            _ = FastRPCWire.encode(client: kernel ? 0 : id, thread: id, context: l.context, handle: handle,
                                   scalars: sc, address: l.base, size: UInt64(l.used), into: msg)
            let sent = ch.send(Bytes.frozen(msg, 40))
            guard sent == .success else { return sent }
            l.busy = true
            var gone = false
            _ = clk.wait(microseconds: limit) {
                l.checkPoll()
                if l.result != nil { return true }
                guard let len = ch.receive(into: msg), let r = FastRPCMessage(Bytes.frozen(msg, len)) else { return false }
                switch r {
                case let .reply(ctx, status, kind, _):
                    _ = l.accept(ctx, status, kind)
                    l.checkPoll()
                case let .process(c, state):
                    gone = c == id && state != 0
                case .signal: break
                }
                return gone || l.result != nil
            }
            l.busy = false
            lost = l.result == nil
            return !lost ? .success : gone ? .fault : .timedOut
        }
        channel = ch; clock = clk; lane = l
        wedged = lost
        lane.unpack(args)
        return lane.result
    }
}
