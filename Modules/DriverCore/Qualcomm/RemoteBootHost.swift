/// Fixed facts about one Glymur coprocessor that the device tree omits.
public struct HexagonBootProfile {
    public let ids: QualcommRemoteIDs
    /// Instance of the subsystem control service on QRTR, or 0.
    public let controlInstance: UInt32
    /// Whether the always-on processor is told about the image.
    public let reportsLoad: Bool
    /// Whether the shared memory lock may be left held by this processor.
    public let sharesLock: Bool
    public let domainCount: Int
    /// Reference-board images, used when the device tree names none.
    public let firmware: StaticString
    public let treeFirmware: StaticString

    public init?(compatible: UnsafeRawBufferPointer) {
        guard let ids = QualcommRemoteIDs(compatible: compatible) else { return nil }
        self.ids = ids
        switch ids.role {
        case .audio:
            controlInstance = 0x14; reportsLoad = true; sharesLock = true; domainCount = 2
            firmware = "qcom/glymur/adsp.mbn"; treeFirmware = "qcom/glymur/adsp_dtb.mbn"
        case .compute:
            controlInstance = 0x17; reportsLoad = true; sharesLock = true; domainCount = 3
            firmware = "qcom/glymur/cdsp.mbn"; treeFirmware = "qcom/glymur/cdsp_dtb.mbn"
        default:
            controlInstance = 0; reportsLoad = false; sharesLock = false; domainCount = 2
            firmware = "soccp.mbn"; treeFirmware = "soccp_dtb.mbn"
        }
    }

    /// Power domains voted for until handover.
    public func domain(_ i: Int) -> StaticString {
        switch (ids.role, i) {
        case (.audio, 0): return "lcx"
        case (.audio, _): return "lmx"
        case (.compute, 1): return "mxc"
        case (.compute, 2): return "nsp"
        case (.systemControl, 1): return "mx"
        default: return "cx"
        }
    }

    /// Text for the always-on processor's mailbox.
    public func loadMessage(_ on: Bool, into out: UnsafeMutableRawBufferPointer) -> UnsafeRawBufferPointer {
        var w = TextWriter(storage: out)
        w.text("{class: image, res: load_state, name: "); w.text(ids.role.label)
        w.text(on ? ", val: on}" : ", val: off}")
        return w.written
    }
}

/// Shared platform services one coprocessor boot leans on.
public protocol HexagonBootLink {
    mutating func ring(_ channel: UInt32)
    /// Sends text to the always-on processor.
    mutating func tellAlwaysOn(_ text: UnsafeRawBufferPointer) -> DriverStatus
    /// Raises or drops the coprocessor's path to memory and the path the
    /// secure world uses to check images.
    mutating func voteBandwidth(_ on: Bool) -> DriverStatus
    mutating func takeWatchdog() -> Bool
    mutating func setAddressSpace(_ on: Bool) -> DriverStatus
    mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus
    /// `flags` are the resource table's: 4 cached, 8 no execute, 16 registers, 32 privileged.
    mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess, flags: UInt32) -> DriverStatus
    mutating func unmapMemory(device: UInt64, length: UInt64)
    mutating func breakLock(owner: UInt32)
    mutating func carveout(_ length: UInt64) -> UInt64?
    mutating func setCPUAccess(_ region: MMIORange, _ on: Bool) -> DriverStatus
}

public extension HexagonBootLink {
    mutating func voteBandwidth(_ on: Bool) -> DriverStatus { .success }
    mutating func takeWatchdog() -> Bool { false }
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

/// Votes, doorbell, and load state for one coprocessor.
public struct HexagonBootHost<Resources: DeviceResources, Link: HexagonBootLink>: QualcommRemoteHost {
    public var resources: Resources
    public var link: Link
    public let profile: HexagonBootProfile
    public let bell: UInt32
    /// Set from the watchdog interrupt handler.
    public var watchdogFired = false
    /// Name of the resource that last refused.
    public private(set) var failed: StaticString = ""
    var raised = 0
    var clocked = false, voted = false

    public init(resources: Resources, link: Link, profile: HexagonBootProfile, bell: UInt32) {
        self.resources = resources; self.link = link; self.profile = profile; self.bell = bell
    }

    mutating func drop() {
        if clocked { _ = resources.setClock("xo", on: false); clocked = false }
        while raised > 0 { raised -= 1; _ = resources.setPowerDomain(profile.domain(raised), on: false) }
        if voted { _ = link.voteBandwidth(false); voted = false }
    }

    public mutating func holdVotes(_ on: Bool) -> DriverStatus {
        guard on else { drop(); return .success }
        guard !voted else { return .success }
        var s = link.voteBandwidth(true)
        guard s == .success else { failed = "interconnect"; return s }
        voted = true
        while raised < profile.domainCount {
            let d = profile.domain(raised)
            s = resources.setPowerDomain(d, on: true)
            guard s == .success else { failed = d; drop(); return s }
            raised += 1
        }
        s = resources.setClock("xo", on: true)
        guard s == .success else { failed = "xo"; drop(); return s }
        clocked = true
        return .success
    }

    public mutating func ring() { link.ring(bell) }

    public mutating func takeWatchdog() -> Bool {
        let w = link.takeWatchdog() || watchdogFired
        watchdogFired = false
        return w
    }

    public mutating func setLoaded(_ on: Bool) -> DriverStatus {
        guard profile.reportsLoad else { return .success }
        var l = link
        let p = profile
        let s = withUnsafeTemporaryAllocation(byteCount: 64, alignment: 4) { l.tellAlwaysOn(p.loadMessage(on, into: $0)) }
        link = l
        if s != .success { failed = "qmp" }
        return s
    }

    public mutating func setAddressSpace(_ on: Bool) -> DriverStatus { link.setAddressSpace(on) }
    public mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        link.mapMemory(device: device, physical: physical, length: length, access: access)
    }
    public mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess, flags: UInt32) -> DriverStatus {
        link.mapMemory(device: device, physical: physical, length: length, access: access, flags: flags)
    }
    public mutating func unmapMemory(device: UInt64, length: UInt64) { link.unmapMemory(device: device, length: length) }
    public mutating func carveout(_ length: UInt64) -> UInt64? { link.carveout(length) }
    public mutating func setCPUAccess(_ region: MMIORange, _ on: Bool) -> DriverStatus { link.setCPUAccess(region, on) }
    public mutating func breakLock(owner: UInt32) { if profile.sharesLock { link.breakLock(owner: owner) } }
}

public extension TCSRMutex {
    /// Frees the lock when a coprocessor that is now off still holds it.
    mutating func breakLock(heldBy other: UInt32) -> Bool {
        guard other != 0, other != owner, regs.read32(offset) == other else { return false }
        regs.write32(0, offset)
        return true
    }
}

/// The address space of one coprocessor behind an IOMMU. `stream` and
/// `mask` come from the node's `iommus` property.
public struct HexagonAddressSpace<D: IOMMUDriver> {
    public var iommu: D
    public let stream: UInt32
    public let mask: UInt32
    public private(set) var domain: UInt32?

    public init?(iommu: D, stream: UInt32, mask: UInt32 = 0) {
        guard mask.nonzeroBitCount <= 4 else { return nil }
        self.iommu = iommu; self.stream = stream & ~mask; self.mask = mask
    }

    /// The next stream covered by the mask, or nil after the last.
    func after(_ s: UInt32) -> UInt32? {
        let bits = s & mask
        return bits == mask ? nil : stream | ((bits &- mask) & mask)
    }

    public mutating func open() -> DriverStatus {
        guard domain == nil else { return .success }
        guard let d = iommu.createDomain() else { return .exhausted }
        var s: UInt32? = stream
        while let id = s {
            let r = iommu.attach(stream: id, to: d)
            if r != .success {
                var u: UInt32? = stream
                while let k = u, k != id { _ = iommu.detach(stream: k); u = after(k) }
                _ = iommu.destroyDomain(d)
                return r
            }
            s = after(id)
        }
        domain = d
        return .success
    }

    public mutating func close() {
        guard let d = domain else { return }
        var s: UInt32? = stream
        while let id = s { _ = iommu.detach(stream: id); s = after(id) }
        _ = iommu.destroyDomain(d)
        domain = nil
    }

    public mutating func map(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        guard let d = domain else { return .notReady }
        let s = iommu.map(domain: d, deviceAddress: device, physicalAddress: physical, length: length, access: access)
        return s == .success ? iommu.invalidate(domain: d) : s
    }

    public mutating func unmap(device: UInt64, length: UInt64) {
        guard let d = domain else { return }
        _ = iommu.unmap(domain: d, deviceAddress: device, length: length)
        _ = iommu.invalidate(domain: d)
    }
}

/// `HexagonBootLink` over the standard Qualcomm blocks. The always-on
/// mailbox and the IOMMU are shared with other coprocessors.
public struct HexagonPlatformLink<R: RegisterAccess, B: MailboxController, C: DriverClock,
                                  I: InterconnectController, D: IOMMUDriver>: HexagonBootLink {
    public var bell: B
    public let alwaysOn: UnsafeMutablePointer<AOSSMailbox<R, B, C>>?
    public var bus: I
    /// Paths in `bus`: the coprocessor's own and the secure world's.
    public let paths: (UInt32?, UInt32?)
    public var space: HexagonAddressSpace<D>?
    public var lock: TCSRMutex<R>?
    /// Set by the interrupt handler.
    public let watchdog: UnsafeMutablePointer<Bool>?

    public init(bell: B, alwaysOn: UnsafeMutablePointer<AOSSMailbox<R, B, C>>?, bus: I, path: UInt32? = nil,
                securePath: UInt32? = nil, space: HexagonAddressSpace<D>? = nil, lock: TCSRMutex<R>? = nil,
                watchdog: UnsafeMutablePointer<Bool>? = nil) {
        self.bell = bell; self.alwaysOn = alwaysOn; self.bus = bus; paths = (path, securePath)
        self.space = space; self.lock = lock; self.watchdog = watchdog
    }

    public mutating func ring(_ channel: UInt32) { _ = bell.send(channel: channel, message: 0) }
    public mutating func tellAlwaysOn(_ text: UnsafeRawBufferPointer) -> DriverStatus {
        alwaysOn?.pointee.send(text) ?? .notReady
    }

    public mutating func voteBandwidth(_ on: Bool) -> DriverStatus {
        let peak: UInt32 = on ? .max : 0
        if let p = paths.0 {
            let s = bus.vote(path: p, averageKBps: 0, peakKBps: peak)
            if s != .success && on { return s }
        }
        if let p = paths.1 {
            let s = bus.vote(path: p, averageKBps: 0, peakKBps: peak)
            if s != .success && on {
                if let q = paths.0 { _ = bus.vote(path: q, averageKBps: 0, peakKBps: 0) }
                return s
            }
        }
        return .success
    }

    public mutating func takeWatchdog() -> Bool {
        guard let w = watchdog, w.pointee else { return false }
        w.pointee = false
        return true
    }

    public mutating func setAddressSpace(_ on: Bool) -> DriverStatus {
        guard space != nil else { return .unsupported }
        if on { return space!.open() }
        space!.close()
        return .success
    }
    public mutating func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        space?.map(device: device, physical: physical, length: length, access: access) ?? .unsupported
    }
    public mutating func unmapMemory(device: UInt64, length: UInt64) { space?.unmap(device: device, length: length) }
    public mutating func breakLock(owner: UInt32) { _ = lock?.breakLock(heldBy: owner) }
}

/// Memory and firmware gathered for one coprocessor.
public struct HexagonBootImage {
    public var firmware = Bytes.empty
    public var tree: FirmwareELF?
    /// Scratch each metadata buffer should have.
    public static var metadataBytes: Int { 0x4000 }

    /// Looks up the images the device tree names, falling back to the
    /// reference-board names only when it names none.
    public init?<S: FirmwareStore>(store: S, remote: MachineRemote, profile: HexagonBootProfile) {
        if remote.prestarted { return }
        let named = !remote.firmware.isEmpty
        guard let f = store.image(named ? remote.firmware.bytes : Bytes.view(profile.firmware)) else { return nil }
        firmware = f
        if remote.treeMemory.isValid {
            let path = named ? remote.treeFirmware.bytes : Bytes.view(profile.treeFirmware)
            guard let t = store.image(path), let e = FirmwareELF(t) else { return nil }
            tree = e
        }
    }
}

public extension QualcommRemoteBoot {
    /// Builds the boot sequence for a coprocessor found in the device tree.
    /// `region` and `treeMemory` map the reserved regions. `scratch` is
    /// physically contiguous, page aligned memory of `scratchBytes`.
    /// `metadata`, when given, holds the two metadata buffers instead, and
    /// all of `scratch` serves the resource table.
    /// `direct` is for kernels entered at EL2, where no hypervisor shares
    /// memory with the secure world or maps it for the coprocessor.
    /// The caller holds the shared memory lock.
    static func scratchBytes(direct: Bool, table: Int = HexagonBootOptions.tableBytes) -> Int {
        metadataBytes + (direct ? table : 0)
    }
    /// Room for the metadata of the image and of its device tree.
    static var metadataBytes: Int { 2 * HexagonBootImage.metadataBytes }

    init?(remote: MachineRemote, profile: HexagonBootProfile, image: HexagonBootImage,
          monitor: QualcommSecureMonitor<Conduit>, host: Host, clock: Clock, memory: SMEM,
          region: DMABuffer, treeMemory: DMABuffer?, scratch: DMABuffer, direct: Bool, pool: MMIORange = MMIORange(),
          metadata: DMABuffer? = nil) {
        let m = HexagonBootImage.metadataBytes, store = metadata ?? scratch
        let skip = metadata == nil ? 2 * m : 0
        guard remote.stateOut != 0, scratch.cpu.count >= Self.scratchBytes(direct: direct) - 2 * m + skip,
              let meta = store.slice(0, m), let treeMeta = store.slice(m, m) else { return nil }
        var out: SMP2P?
        if let item = memory.writableItem(remote.stateOut, host: remote.peer) {
            out = SMP2P(existing: item) ?? SMP2P(create: item, local: 0, remote: remote.peer)
        } else if memory.allocate(remote.stateOut, host: remote.peer, size: SMP2P.byteCount) == .success,
                  let item = memory.writableItem(remote.stateOut, host: remote.peer) {
            out = SMP2P(create: item, local: 0, remote: remote.peer)
        }
        guard let out else { return nil }
        var tree: (image: FirmwareELF, memory: DMABuffer, metadata: DMABuffer)?
        if let t = image.tree {
            guard let treeMemory else { return nil }
            tree = (t, treeMemory, treeMeta)
        }
        var signals = remote.signals
        if profile.controlInstance == 0 { signals.shutdownAcknowledged = 32 }
        self.init(monitor: monitor, host: host, clock: clock, ids: profile.ids, signals: signals, memory: memory,
                  peer: remote.peer, inbound: remote.stateIn, outbound: out, region: region, metadata: meta, tree: tree)
        options.treeFirst = true
        options.bridges = direct
        options.pool = pool
        // Only the DSPs sit behind an IOMMU.
        if direct && profile.controlInstance != 0 { options.resourceTable = scratch.slice(skip, (scratch.cpu.count - skip) & ~0xfff) }
    }
}
