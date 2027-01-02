/// Bits of the SMP2P words that report a coprocessor's state.
public struct QualcommRemoteSignals {
    public var fatal: UInt8 = 0
    public var ready: UInt8 = 1
    public var handover: UInt8 = 2
    public var stopAcknowledged: UInt8 = 3
    public var stop: UInt8 = 0
    /// Raised when the coprocessor finished a shutdown asked over QRTR.
    /// 32 or more means absent.
    public var shutdownAcknowledged: UInt8 = 7
    public init() {}

    var shutdownBit: UInt32 { shutdownAcknowledged < 32 ? 1 << UInt32(shutdownAcknowledged) : 0 }

    func bit(_ s: RemoteSignal) -> UInt32 {
        switch s {
        case .fatal: return 1 << UInt32(fatal & 31)
        case .ready: return 1 << UInt32(ready & 31)
        case .handover: return 1 << UInt32(handover & 31)
        case .stopAcknowledged: return 1 << UInt32(stopAcknowledged & 31)
        case .watchdog: return 0
        }
    }

    /// The most urgent signal raised in `now` and not yet in `seen`.
    public func next(_ now: UInt32, seen: UInt32) -> RemoteSignal? {
        let fresh = now & ~seen
        if fresh & bit(.fatal) != 0 { return .fatal }
        if fresh & bit(.ready) != 0 { return .ready }
        if fresh & bit(.handover) != 0 { return .handover }
        if fresh & bit(.stopAcknowledged) != 0 { return .stopAcknowledged }
        return nil
    }
}

/// What the rest of the platform provides to boot one coprocessor.
public protocol QualcommRemoteHost {
    /// Raises the power and interconnect votes the coprocessor needs until
    /// it takes over.
    mutating func holdVotes(_ on: Bool) -> DriverStatus
    /// Rings the coprocessor's SMP2P doorbell.
    mutating func ring()
    /// True once after the coprocessor's watchdog fired.
    mutating func takeWatchdog() -> Bool
    /// Tells the always-on processor that an image is loaded. Outlives the
    /// votes.
    mutating func setLoaded(_ on: Bool) -> DriverStatus
    /// Gives the coprocessor a private address space, or takes it away.
    mutating func setAddressSpace(_ on: Bool) -> DriverStatus
    mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus
    /// `flags` are the resource table's: 4 cached, 8 no execute, 16 registers, 32 privileged.
    mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess, flags: UInt32) -> DriverStatus
    mutating func unmapMemory(device: UInt64, length: UInt64)
    /// Frees the shared memory lock if `owner` died holding it.
    mutating func breakLock(owner: UInt32)
    /// Zeroed memory for a region the resource table asks for when the
    /// pool cannot supply it. The host keeps it until the address space closes.
    mutating func carveout(_ length: UInt64) -> UInt64?
    /// Gives the CPUs access to an image region or a metadata buffer, or
    /// takes it away. The secure world protects this memory once it has
    /// it, and even a speculative access through a leftover mapping can
    /// reset the machine. Turning access on twice is harmless.
    mutating func setCPUAccess(_ region: MMIORange, _ on: Bool) -> DriverStatus
}

public extension QualcommRemoteHost {
    mutating func setLoaded(_ on: Bool) -> DriverStatus { .success }
    mutating func setAddressSpace(_ on: Bool) -> DriverStatus { .unsupported }
    mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus { .unsupported }
    mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess, flags: UInt32) -> DriverStatus {
        mapMemory(device: device, physical: physical, length: length, access: access)
    }
    mutating func unmapMemory(device: UInt64, length: UInt64) {}
    mutating func breakLock(owner: UInt32) {}
    mutating func carveout(_ length: UInt64) -> UInt64? { nil }
    mutating func setCPUAccess(_ region: MMIORange, _ on: Bool) -> DriverStatus { .success }
}

/// Choices beyond the plain boot sequence.
public struct HexagonBootOptions {
    /// Authenticates the device tree before the main image is announced.
    public var treeFirst = false
    /// Shares metadata and image memory with the secure world explicitly.
    /// Needed when no hypervisor does it, as when the kernel entered at EL2.
    /// The caller has enabled shared bridges.
    public var bridges = false
    /// Scratch for the resource table the secure world supplies. Setting it
    /// also gives the coprocessor its own address space. Page aligned, at
    /// least `HexagonBootOptions.tableBytes`.
    public var resourceTable: DMABuffer?
    /// Physical memory for extra regions the resource table may ask for.
    public var pool = MMIORange()
    public static var tableBytes: Int { 0x5000 }
    /// Room for the tables current compute DSPs report.
    public static var roomyTableBytes: Int { 0x11000 }
    /// Records mappings beyond the 32 kept inline, two words each.
    public var mapStorage = UnsafeMutableBufferPointer<UInt64>(start: nil, count: 0)
    /// Receives each `HexagonBootStep` entered, and 0x80 with the device
    /// address of each mapping about to be made.
    public var progress: DriverProgress?
    public init() {}
}

public enum HexagonBootStep: UInt8 {
    case idle, votes, loadState, addressSpace, resourceTable, resources, treeMetadata, treeLoad, treeStart
    case metadata, start, handshake, running, stopping, stopped, adopting

    public var label: StaticString {
        switch self {
        case .idle: return "idle"
        case .votes: return "votes"
        case .loadState: return "load-state"
        case .addressSpace: return "address-space"
        case .resourceTable: return "resource-table"
        case .resources: return "resources"
        case .treeMetadata: return "tree-metadata"
        case .treeLoad: return "tree-load"
        case .treeStart: return "tree-start"
        case .metadata: return "metadata"
        case .start: return "start"
        case .handshake: return "handshake"
        case .running: return "running"
        case .stopping: return "stopping"
        case .stopped: return "stopped"
        case .adopting: return "adopting"
        }
    }
}

/// Boots a Qualcomm coprocessor through peripheral authentication in the
/// secure world and follows its state over SMP2P.
public struct QualcommRemoteBoot<Conduit: SecureCallConduit, Host: QualcommRemoteHost, Clock: DriverClock>: RemoteProcessorPlatform {
    public var monitor: QualcommSecureMonitor<Conduit>
    public var host: Host
    public var clock: Clock
    public let ids: QualcommRemoteIDs
    public let signals: QualcommRemoteSignals
    public var options = HexagonBootOptions()
    public private(set) var step = HexagonBootStep.idle {
        didSet { options.progress?(step.rawValue, tableDetail) }
    }
    /// Size or offending entry type of the last resource table.
    public private(set) var tableDetail: UInt64 = 0
    public private(set) var mappedCount = 0
    let memory: SMEM
    let peer: UInt16
    let inbound: UInt16
    let outbound: SMP2P
    let region: DMABuffer
    let metadata: DMABuffer
    let treeMetadata: DMABuffer?
    var tree: (image: FirmwareELF, memory: DMABuffer)?
    var treeRunning = false
    var running = false
    var held = false
    var seen: UInt32 = 0
    /// Word left by an earlier run. Ignored until it changes.
    var stale: UInt32?
    var loaded = false
    var spaced = false
    var bridges: [3 of UInt64?] = [nil, nil, nil]
    var maps: [64 of UInt64] = .init(repeating: 0)

    /// `metadata` buffers must be page aligned and reachable by the secure
    /// world, and `host` must be able to hide them from the CPUs.
    /// `outbound` is the SMP2P item this side owns.
    public init(monitor: QualcommSecureMonitor<Conduit>, host: Host, clock: Clock, ids: QualcommRemoteIDs,
                signals: QualcommRemoteSignals = QualcommRemoteSignals(), memory: SMEM, peer: UInt16,
                inbound: UInt16, outbound: SMP2P, region: DMABuffer, metadata: DMABuffer,
                tree: (image: FirmwareELF, memory: DMABuffer, metadata: DMABuffer)? = nil) {
        self.monitor = monitor; self.host = host; self.clock = clock; self.ids = ids; self.signals = signals
        self.memory = memory; self.peer = peer; self.inbound = inbound; self.outbound = outbound
        self.region = region; self.metadata = metadata
        treeMetadata = tree?.metadata
        if let tree { self.tree = (tree.image, tree.memory) }
    }

    public var holdsImage: Bool { running || treeRunning }

    func remote() -> SMP2P? { memory.writableItem(inbound, host: peer).flatMap { SMP2P(existing: $0) } }

    /// State word from the coprocessor, once it has created its item.
    public func state() -> UInt32? {
        guard let s = remote(), let e = s.entry("slave-kernel") else { return nil }
        return s.value(e)
    }

    /// Calls `body` for each memory entry of the last resource table:
    /// type, device address, physical address, length, flags, name.
    public func forEachResource(_ body: (UInt32, UInt32, UInt32, UInt32, UInt32, UnsafeRawBufferPointer) -> Void) {
        guard let b = options.resourceTable, b.cpu.count > 4096 + 16 else { return }
        let t = Bytes.part(Bytes.frozen(b.cpu), 4096, b.cpu.count - 4096)
        let n = min(Int(Bytes.r32(t, 4)), 1024)
        var i = 0
        while i < n {
            let o = Int(Bytes.r32(t, 16 + i * 4))
            i += 1
            guard o >= 16, Bytes.fits(t.count, at: o, length: 56) else { continue }
            body(Bytes.r32(t, o), Bytes.r32(t, o + 4), Bytes.r32(t, o + 8), Bytes.r32(t, o + 12), Bytes.r32(t, o + 16),
                 Bytes.text(t, o + 24, 32))
        }
    }

    public func crashReason() -> UnsafeRawBufferPointer? {
        guard let b = memory.item(ids.crashItem, host: peer) else { return nil }
        let t = Bytes.text(b, 0, b.count)
        return t.count > 0 ? t : nil
    }

    public mutating func acquireResources() -> DriverStatus {
        guard outbound.add("master-kernel") != nil else { return .exhausted }
        step = .votes
        let s = host.holdVotes(true)
        held = s == .success
        return s
    }

    public mutating func releaseResources() {
        dropBridges()
        if held { _ = host.holdVotes(false); held = false }
    }

    /// A processor firmware started already holds its own votes.
    public mutating func adopt() -> DriverStatus {
        step = .adopting
        guard let r = remote(), r.version != 0, let v = state() else { return .notReady }
        if v & signals.bit(.fatal) != 0 { return .fault }
        guard v & (signals.bit(.stopAcknowledged) | signals.shutdownBit) == 0, v & signals.bit(.ready) != 0 else { return .notReady }
        guard outbound.add("master-kernel") != nil else { return .exhausted }
        if !outbound.negotiate(with: r) { host.ring() }
        if outbound.acknowledgeRestart(from: r) { host.ring() }
        seen = v; stale = nil
        _ = host.takeWatchdog()
        step = .running
        return .success
    }

    func whole(_ b: DMABuffer) -> MMIORange { MMIORange(base: b.physical, length: b.length) }

    mutating func share(_ i: Int, _ b: DMABuffer) -> Bool {
        guard options.bridges, bridges[i] == nil else { return true }
        bridges[i] = monitor.createSharedBridge(whole(b))
        return bridges[i] != nil
    }

    mutating func unshare(_ h: UInt64) {
        // Only the transport status is meaningful here.
        _ = monitor.call(QualcommSecureMonitor<Conduit>.function(service: 0x0c, command: 0x1d), 1, h)
    }

    mutating func dropBridges() {
        var i = 0
        while i < 3 { if let h = bridges[i] { unshare(h); bridges[i] = nil }; i += 1 }
    }

    mutating func announce(_ id: UInt32, _ image: FirmwareELF, _ region: MMIORange, _ meta: DMABuffer, _ slot: Int) -> DriverStatus {
        // The secure world claims whole pages.
        guard !image.relocatable || image.span.length <= region.length else { return .invalidArgument }
        var s = host.setCPUAccess(whole(meta), true)
        guard s == .success else { return s }
        guard image.writeMetadata(into: meta.cpu) != nil else { return .invalidArgument }
        // The secure world protects whole pages until the image is gone. A
        // dirty cache line in the unused tail or a prefetch into it faults.
        monitor.conduit.flush(meta.cpu)
        s = host.setCPUAccess(whole(meta), false)
        guard s == .success else { return s }
        guard share(slot, meta) else { return .denied }
        s = monitor.initializeImage(id, metadata: meta.physical)
        guard s == .success, image.relocatable else { return s }
        return monitor.setupMemory(id, MMIORange(base: region.base, length: image.span.length))
    }

    mutating func map(_ device: UInt64, _ physical: UInt64, _ length: UInt64, _ access: IOMMUAccess,
                      flags: UInt32 = 0) -> DriverStatus {
        guard spaced else { return .success }
        let k = mappedCount * 2
        guard mappedCount < 32 + options.mapStorage.count / 2 else { return .exhausted }
        options.progress?(0x80, device)
        let s = host.mapMemory(device: device, physical: physical, length: length, access: access, flags: flags)
        guard s == .success else { return s }
        if k < 64 { maps[k] = device; maps[k + 1] = length }
        else { options.mapStorage[k - 64] = device; options.mapStorage[k - 63] = length }
        mappedCount += 1
        return s
    }

    mutating func release(_ id: UInt32, _ b: DMABuffer) -> DriverStatus {
        var s = host.setCPUAccess(whole(b), false)
        guard s == .success else { return s }
        s = map(b.physical, b.physical, b.length, .readWrite)
        guard s == .success else { return s }
        var h: UInt64?
        if options.bridges {
            h = monitor.createSharedBridge(whole(b))
            guard h != nil else { return .denied }
        }
        s = monitor.authenticateAndReset(id)
        if let h { unshare(h) }
        return s
    }

    mutating func startTree() -> DriverStatus {
        guard let tree else { return .success }
        step = .treeStart
        let s = release(ids.deviceTree, tree.memory)
        if s == .success { treeRunning = true }
        return s
    }

    /// Asks the secure world which extra memory the coprocessor needs.
    mutating func fetchTable(_ b: DMABuffer) -> DriverStatus {
        step = .resourceTable
        guard b.cpu.count >= HexagonBootOptions.tableBytes, (b.physical | b.length) & 0xfff == 0 else { return .invalidArgument }
        guard share(2, b) else { return .denied }
        let room = b.length - 4096
        Bytes.zero(b.cpu)
        // Arguments past the third travel in memory; the input table is empty.
        Bytes.w64(b.physical + 4096, b.cpu, 0); Bytes.w64(room, b.cpu, 8)
        monitor.conduit.flush(b.cpu)
        let f = monitor.call(QualcommSecureMonitor<Conduit>.function(service: 2, command: 0x21), 0x845,
                             UInt64(ids.image), b.physical + 128, 16, b.physical)
        tableDetail = f.x3
        if f.status != 0 {
            if f.x2 == 20 { return .exhausted }
            return QualcommSecureMonitor<Conduit>.status(f)
        }
        guard f.x3 <= room else { return .fault }
        guard f.x3 > 0 else { return .success }
        monitor.conduit.flush(b.cpu)
        step = .resources
        return applyTable(Bytes.part(Bytes.frozen(b.cpu), 4096, Int(f.x3)))
    }

    mutating func applyTable(_ t: UnsafeRawBufferPointer) -> DriverStatus {
        guard t.count >= 16 else { return .fault }
        let n = Int(Bytes.r32(t, 4))
        guard n <= (t.count - 16) / 4 else { return .fault }
        var used: UInt64 = 0
        var i = 0
        while i < n {
            let o = Int(Bytes.r32(t, 16 + i * 4))
            i += 1
            guard o >= 16 + n * 4, Bytes.fits(t.count, at: o, length: 4) else { return .fault }
            let type = Bytes.r32(t, o)
            // Trace buffers and vendor records need nothing from the host.
            guard type < 2 else { continue }
            tableDetail = UInt64(type)
            guard Bytes.fits(t.count, at: o + 4, length: 52), Bytes.r32(t, o + 20) == 0 else { return .fault }
            let da = UInt64(Bytes.r32(t, o + 4)), len = UInt64(Bytes.r32(t, o + 12))
            var pa = UInt64(Bytes.r32(t, o + 8))
            let bits = UInt8(Bytes.r32(t, o + 16) & 3)
            guard len > 0, da != 0xffff_ffff, (da | len) & 0xfff == 0 else { return .unsupported }
            if type == 0 {
                if len <= options.pool.length - used { pa = options.pool.base + used; used += len }
                else if let c = host.carveout(len) { pa = c }
                else { tableDetail = len; return .exhausted }
            }
            guard pa & 0xfff == 0 else { return .unsupported }
            let s = map(da, pa, len, bits == 0 ? .readWrite : IOMMUAccess(bits: bits), flags: Bytes.r32(t, o + 16))
            guard s == .success else { return s }
        }
        tableDetail = UInt64(t.count)
        return .success
    }

    mutating func unwind() {
        while mappedCount > 0 {
            mappedCount -= 1
            let k = mappedCount * 2
            if k < 64 { host.unmapMemory(device: maps[k], length: maps[k + 1]) }
            else { host.unmapMemory(device: options.mapStorage[k - 64], length: options.mapStorage[k - 63]) }
        }
        if spaced { _ = host.setAddressSpace(false); spaced = false }
        if loaded { _ = host.setLoaded(false); loaded = false }
    }

    mutating func abandon(_ s: DriverStatus) -> DriverStatus {
        let at = step
        _ = stop()
        dropBridges()
        step = at
        return s
    }

    public mutating func prepare(image: FirmwareELF) -> DriverStatus {
        guard !holdsImage else { return .busy }
        setStop(false)
        seen = 0; stale = nil
        _ = host.takeWatchdog()
        if let r = remote(), r.version != 0 {
            // A restart flagged before this boot says nothing about it.
            if outbound.acknowledgeRestart(from: r) { host.ring() }
            if let v = state(), v != 0 { stale = v }
        }
        if let tree, !tree.image.fits(whole(tree.memory)) { step = .treeLoad; return .invalidArgument }
        // An earlier boot withdrew access to these regions.
        var s = host.setCPUAccess(whole(region), true)
        if s == .success, let tree { s = host.setCPUAccess(whole(tree.memory), true) }
        guard s == .success else { return s }
        s = load(image)
        return s == .success ? s : abandon(s)
    }

    mutating func load(_ image: FirmwareELF) -> DriverStatus {
        var s: DriverStatus
        if let t = options.resourceTable {
            step = .addressSpace
            s = host.setAddressSpace(true)
            guard s == .success else { return s }
            spaced = true
            s = fetchTable(t)
            guard s == .success else { return s }
        }
        if let tree, let meta = treeMetadata {
            step = .treeMetadata
            s = announce(ids.deviceTree, tree.image, whole(tree.memory), meta, 1)
            guard s == .success else { return s }
            step = .treeLoad
            s = tree.image.load(into: tree.memory)
            guard s == .success else { return s }
            monitor.conduit.flush(tree.memory.cpu)
        }
        step = .loadState
        s = host.setLoaded(true)
        guard s == .success else { return s }
        loaded = true
        if options.treeFirst {
            s = startTree()
            guard s == .success else { return s }
        }
        step = .metadata
        return announce(ids.image, image, whole(region), metadata, 0)
    }

    public mutating func start() -> DriverStatus {
        monitor.conduit.flush(region.cpu)
        if !treeRunning {
            let s = startTree()
            guard s == .success else { return abandon(s) }
        }
        step = .start
        let s = release(ids.image, region)
        guard s == .success else { return abandon(s) }
        running = true
        step = .handshake
        return .success
    }

    public mutating func stop() -> DriverStatus {
        step = .stopping
        let was = holdsImage
        var s = DriverStatus.success
        if running { s = monitor.shutdown(ids.image); if s == .success { running = false } }
        if treeRunning {
            let t = monitor.shutdown(ids.deviceTree)
            if t == .success { treeRunning = false } else if s == .success { s = t }
        }
        setStop(false)
        if !holdsImage {
            unwind()
            dropBridges()
            if was { host.breakLock(owner: UInt32(peer) + 1) }
            step = .stopped
        }
        return s
    }

    mutating func setStop(_ on: Bool) {
        guard let e = outbound.entry("master-kernel") else { return }
        let bit: UInt32 = 1 << UInt32(signals.stop & 31)
        if outbound.update(e, mask: bit, value: on ? bit : 0) { host.ring() }
    }

    /// True once the coprocessor finished a shutdown asked over QRTR.
    public var shutdownAcknowledged: Bool { (state() ?? 0) & signals.shutdownBit != 0 }

    public mutating func requestStop() -> DriverStatus {
        // Only an acknowledgment that follows this request counts.
        seen = state() ?? 0
        stale = nil
        // Already down, or crashed: waiting would only time out.
        if seen & (signals.shutdownBit | signals.bit(.fatal)) != 0 { return .notReady }
        setStop(true)
        return .success
    }

    public mutating func waitSignal(milliseconds: UInt32) -> RemoteSignal? {
        var me = self
        var found: RemoteSignal?
        var rang = false
        _ = clock.wait(microseconds: UInt64(milliseconds) * 1000) {
            if me.host.takeWatchdog() { found = .watchdog; return true }
            guard let remote = me.remote() else { return false }
            if !me.outbound.negotiate(with: remote) {
                if !rang { me.host.ring(); rang = true }
                return false
            }
            if me.outbound.acknowledgeRestart(from: remote) { me.host.ring(); me.stale = nil }
            guard let e = remote.entry("slave-kernel") else { return false }
            let v = remote.value(e)
            if let old = me.stale {
                if v == old { return false }
                me.stale = nil
            }
            me.seen &= v
            found = me.signals.next(v, seen: me.seen)
            return found != nil
        }
        if let f = found { me.seen |= signals.bit(f) }
        host = me.host
        seen = me.seen
        stale = me.stale
        if step == .handshake && found != nil {
            let both = signals.bit(.ready) | signals.bit(.handover)
            if seen & both == both { step = .running }
        }
        return found
    }
}
