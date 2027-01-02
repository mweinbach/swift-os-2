/// The last step a `CoprocessorLink` attempted.
public enum CoprocessorLinkStep: UInt8 {
    case idle, state, stateItem, descriptor, transmit, receive, negotiate, ready

    public var label: StaticString {
        switch self {
        case .idle: return "idle"
        case .state: return "state"
        case .stateItem: return "state-item"
        case .descriptor: return "descriptor"
        case .transmit: return "transmit"
        case .receive: return "receive"
        case .negotiate: return "negotiate"
        case .ready: return "ready"
        }
    }
}

/// State words and message channels shared with one Qualcomm coprocessor.
public struct CoprocessorLink<Regs: RegisterAccess, Bell: MailboxController, Clock: DriverClock> {
    public typealias Host = GLINK<Bell>
    public static var fifoBytes: Int { 16384 }

    public let remote: MachineRemote
    public let memory: SMEM
    public var lock: TCSRMutex<Regs>
    public var bell: Bell
    public var clock: Clock
    public private(set) var step = CoprocessorLinkStep.idle
    public private(set) var outbound: SMP2P?
    public private(set) var host: UnsafeMutablePointer<Host>?
    /// True when an earlier owner had already used the FIFOs.
    public private(set) var reused = false
    public var timeoutMicroseconds: UInt64 = 2_000_000

    public init(remote: MachineRemote, memory: SMEM, lock: TCSRMutex<Regs>, bell: Bell, clock: Clock) {
        self.remote = remote; self.memory = memory; self.lock = lock; self.bell = bell; self.clock = clock
    }

    /// Finds an item in this coprocessor's partition, creating it if absent.
    public mutating func item(_ id: UInt16, size: Int) -> UnsafeMutableRawBufferPointer? {
        guard let p = memory.partition(with: remote.peer) else { return nil }
        func existing() -> UnsafeMutableRawBufferPointer? {
            var found: SMEMItem?
            memory.forEachItem(p) { if $0.id == id { found = $0 }; return found == nil }
            return found.map { Bytes.part(memory.memory, $0.offset, $0.size) }
        }
        if let b = existing() { return b }
        guard size > 0 else { return nil }
        var l = lock
        defer { lock = l }
        guard clock.wait(microseconds: 1_000_000, until: { l.tryLock() }) else { return nil }
        let s = memory.allocate(id, host: remote.peer, size: size)
        l.regs.barrier()
        l.unlock()
        return s == .success || s == .busy ? existing() : nil
    }

    public var inbound: SMP2P? {
        guard remote.stateIn != 0, let b = memory.writableItem(remote.stateIn, host: remote.peer) else { return nil }
        return SMP2P(existing: b)
    }

    /// The state word the coprocessor publishes.
    public var state: UInt32? { inbound.flatMap { s in s.entry("slave-kernel").map { s.value($0) } } }

    public func raised(_ s: RemoteSignal) -> Bool {
        guard let v = state else { return false }
        return v & remote.signals.bit(s) != 0
    }

    /// Publishes this side's state item.
    public mutating func openState() -> DriverStatus {
        step = .stateItem
        if outbound != nil { return .success }
        guard remote.stateOut != 0 else { return .unsupported }
        guard let b = item(remote.stateOut, size: SMP2P.byteCount) else { return .exhausted }
        let theirs = inbound?.version ?? 0
        guard let out = SMP2P(create: b, local: 0, remote: remote.peer, version: theirs >= 1 && theirs <= 2 ? theirs : 2),
              out.add("master-kernel") != nil else { return .invalidArgument }
        outbound = out
        if let i = inbound { _ = out.negotiate(with: i) }
        ringState()
        return .success
    }

    public mutating func ringState() { _ = bell.send(channel: remote.stateBell, message: 0) }

    /// Creates this side's FIFOs. Call before starting the coprocessor.
    public mutating func prepare(arena: inout StorageArena) -> DriverStatus {
        step = .descriptor
        guard let d = item(Host.descriptorItem, size: 32), d.count == 32 else { return .exhausted }
        step = .transmit
        guard let tx = item(Host.transmitItem, size: Self.fifoBytes) else { return .exhausted }
        reused = Bytes.shared32(d, 0) != 0 || Bytes.shared32(d, 8) != 0
        guard let g = Host(descriptor: d, transmit: tx, bell: bell, bellChannel: remote.messageBell,
                           arena: &arena, channels: 32, intents: 256), let p = arena.place(g) else { return .exhausted }
        host = p
        return .success
    }

    /// Picks up the receive FIFO once it exists and processes commands.
    public mutating func poll() {
        guard let h = host else { return }
        if !h.pointee.hasReceive, let rx = item(Host.receiveItem, size: 0) {
            _ = h.pointee.attachReceive(Bytes.frozen(rx))
        }
        h.pointee.poll()
    }

    /// Agrees on a protocol version with the running coprocessor.
    public mutating func connect() -> DriverStatus {
        guard let h = host else { return .notReady }
        step = .negotiate
        let s = h.pointee.start()
        guard s == .success else { return s }
        let ok = wait { h.pointee.negotiated || h.pointee.faulted }
        if h.pointee.faulted { return .fault }
        guard ok else { if !h.pointee.hasReceive { step = .receive }; return .timedOut }
        step = .ready
        return .success
    }

    /// Attaches to a coprocessor that firmware started.
    public mutating func attach(arena: inout StorageArena) -> DriverStatus {
        step = .state
        guard state != nil else { return .notReady }
        if raised(.fatal) { return .fault }
        guard raised(.ready), !raised(.stopAcknowledged) else { return .notReady }
        var s = openState()
        if s == .success { s = prepare(arena: &arena) }
        return s == .success ? connect() : s
    }

    public mutating func wait(_ done: () -> Bool) -> Bool {
        var me = self, c = clock
        let ok = c.wait(microseconds: timeoutMicroseconds) { me.poll(); return done() }
        self = me
        clock = c
        return ok
    }

    /// Opens a channel and waits for the coprocessor to accept it.
    public mutating func open(_ name: StaticString, storage: UnsafeMutableRawBufferPointer, slots: Int = 8) -> HostedChannel<Host>? {
        guard let h = host, let id = h.pointee.open(name, storage: storage, slots: slots) else { return nil }
        guard wait({ h.pointee.isOpen(id) || h.pointee.faulted }), h.pointee.isOpen(id) else {
            _ = h.pointee.close(id)
            return nil
        }
        return HostedChannel(host: h, id: id)
    }

    /// Names of the channels the coprocessor offered.
    public func forEachChannel(_ body: (HardwareName) -> Void) {
        guard let h = host else { return }
        var i = 0
        while i < h.pointee.channels.count {
            if h.pointee.channels[i].remoteOpen { body(h.pointee.channels[i].name) }
            i += 1
        }
    }

    /// FIFO positions: our tail and head, then theirs.
    public var positions: (UInt32, UInt32, UInt32, UInt32) {
        guard let d = host?.pointee.descriptor else { return (0, 0, 0, 0) }
        return (Bytes.shared32(d, 0), Bytes.shared32(d, 4), Bytes.shared32(d, 8), Bytes.shared32(d, 12))
    }

    public mutating func close() {
        guard let h = host else { return }
        var i = 0
        while i < h.pointee.channels.count {
            if h.pointee.channels[i].requested { _ = h.pointee.close(h.pointee.channels[i].local) }
            i += 1
        }
        let saved = timeoutMicroseconds
        timeoutMicroseconds = 100_000
        _ = wait { Bytes.shared32(h.pointee.descriptor, 0) == Bytes.shared32(h.pointee.descriptor, 4) }
        timeoutMicroseconds = saved
    }
}
