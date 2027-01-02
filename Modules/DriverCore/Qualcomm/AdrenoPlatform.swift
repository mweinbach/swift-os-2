// Services the Adreno driver needs beyond the shared device seams.

/// Page table root the command processor loads into the SMMU.
public struct AdrenoTranslation: Equatable {
    public var root: UInt64
    public var asid: UInt16
    public init(root: UInt64, asid: UInt16) { self.root = root; self.asid = asid }
}

public struct AdrenoTranslationFault: Equatable {
    public var address: UInt64
    /// Root that was active, or 0 when unknown.
    public var root: UInt64
    public var status: UInt32
    public init(address: UInt64, root: UInt64 = 0, status: UInt32 = 0) {
        self.address = address; self.root = root; self.status = status
    }
}

/// An SMMU whose GPU context bank the command processor may repoint.
///
/// The driver attaches the GPU streams to one kernel domain. Each context
/// gets its own unattached domain, whose table must use the same format and
/// control settings as the kernel domain. `invalidate(domain:)` on such a
/// domain must flush its ASID in the GPU bank.
public protocol AdrenoIOMMU: IOMMUDriver {
    /// Nil when the domain cannot be switched to.
    func translation(domain: UInt32) -> AdrenoTranslation?
    /// Reprograms the SMMU after its power domain came up, points the GPU
    /// bank back at `domain`, and clears any stalled fault.
    mutating func restore(domain: UInt32) -> DriverStatus
    /// SMMU context bank that serves the GPU streams.
    var contextBank: UInt32 { get }
    var addressBits: UInt8 { get }
    /// Base of a range that every context sees through the kernel domain,
    /// as with split TTBR1 tables. Nil mirrors kernel buffers into each
    /// context domain.
    var sharedBase: UInt64? { get }
    /// False when `restore` cannot rebuild the SMMU after its power domain
    /// collapsed. The driver then keeps that domain on.
    var survivesPowerLoss: Bool { get }
    /// A domain for one context.
    mutating func createContextDomain(parent: UInt32) -> UInt32?
    /// Mapping only privileged command processor accesses may use.
    mutating func mapPrivileged(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus
    mutating func takeFault(domain: UInt32) -> AdrenoTranslationFault?
}

public extension AdrenoIOMMU {
    var contextBank: UInt32 { 0 }
    var addressBits: UInt8 { 40 }
    var sharedBase: UInt64? { nil }
    var survivesPowerLoss: Bool { true }
    mutating func createContextDomain(parent: UInt32) -> UInt32? { createDomain() }
    mutating func mapPrivileged(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        map(domain: domain, deviceAddress: deviceAddress, physicalAddress: physicalAddress, length: length, access: access)
    }
    mutating func takeFault(domain: UInt32) -> AdrenoTranslationFault? { nil }
}

/// Runs one context inside the kernel domain of a plain IOMMU. Enough for
/// bring-up and the self-test before TTBR switching exists. The GPU power
/// domain stays on once raised, because a plain IOMMU cannot be restored.
public struct AdrenoSharedIOMMU<D: IOMMUDriver>: AdrenoIOMMU {
    public var inner: D
    let bits: UInt8
    static var alias: UInt32 { 0xffff_fff0 }
    var parent: UInt32?
    var taken = false
    var live = [32 of AddressSpan](repeating: AddressSpan(base: 0, length: 0))
    var liveCount = 0

    public init(_ inner: D, addressBits: UInt8 = 40) { self.inner = inner; bits = addressBits }

    public var kind: IOMMUKind { inner.kind }
    public var pageSize: UInt64 { inner.pageSize }
    public var addressBits: UInt8 { bits }
    public var sharedBase: UInt64? { 0x0100_0000 }
    public var survivesPowerLoss: Bool { false }
    public func translation(domain: UInt32) -> AdrenoTranslation? { nil }
    public mutating func restore(domain: UInt32) -> DriverStatus { inner.invalidate(domain: domain) }
    public mutating func createDomain() -> UInt32? { inner.createDomain() }
    public mutating func createContextDomain(parent p: UInt32) -> UInt32? {
        guard !taken else { return nil }
        parent = p; taken = true
        return Self.alias
    }
    public mutating func destroyDomain(_ d: UInt32) -> DriverStatus {
        guard d == Self.alias else { return inner.destroyDomain(d) }
        guard taken, let p = parent else { return .invalidArgument }
        while liveCount > 0 {
            let m = live[liveCount - 1]
            let s = inner.unmap(domain: p, deviceAddress: m.base, length: m.length)
            guard s == .success else { return s }
            liveCount -= 1
        }
        taken = false
        return inner.invalidate(domain: p)
    }
    func real(_ d: UInt32) -> UInt32 { d == Self.alias ? parent ?? d : d }
    public mutating func attach(stream: UInt32, to d: UInt32) -> DriverStatus { inner.attach(stream: stream, to: d) }
    public mutating func detach(stream: UInt32) -> DriverStatus { inner.detach(stream: stream) }
    public mutating func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        guard domain == Self.alias else {
            return inner.map(domain: domain, deviceAddress: deviceAddress, physicalAddress: physicalAddress, length: length, access: access)
        }
        guard taken, let p = parent else { return .invalidArgument }
        guard liveCount < 32 else { return .exhausted }
        let s = inner.map(domain: p, deviceAddress: deviceAddress, physicalAddress: physicalAddress, length: length, access: access)
        if s == .success { live[liveCount] = AddressSpan(base: deviceAddress, length: length); liveCount += 1 }
        return s
    }
    public mutating func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus {
        let s = inner.unmap(domain: real(domain), deviceAddress: deviceAddress, length: length)
        guard s == .success, domain == Self.alias else { return s }
        var i = 0
        while i < liveCount {
            if live[i].base == deviceAddress { liveCount -= 1; live[i] = live[liveCount]; break }
            i += 1
        }
        return s
    }
    public mutating func invalidate(domain: UInt32) -> DriverStatus { inner.invalidate(domain: real(domain)) }
}

/// Firmware services outside the GPU block. `.unsupported` tells the driver
/// the service is absent.
public protocol AdrenoPlatform {
    /// Asks the secure world to set up GPU fuses and limiters.
    mutating func initializeSecureRegisters(_ request: UInt32) -> DriverStatus
    /// Lets the command processor write the given SMMU bank.
    mutating func openTranslationAperture(bank: UInt32) -> DriverStatus
    /// Loads and starts the signed shader that leaves secure mode.
    mutating func startZapShader(_ image: FirmwareELF, region: DMABuffer, metadata: DMABuffer) -> DriverStatus
    /// Sends a text request to the always-on processor.
    mutating func sendAlwaysOn(_ text: StaticString) -> DriverStatus
}

/// No secure world and no always-on mailbox.
public struct AdrenoNoPlatform: AdrenoPlatform {
    public init() {}
    public func initializeSecureRegisters(_ request: UInt32) -> DriverStatus { .unsupported }
    public func openTranslationAperture(bank: UInt32) -> DriverStatus { .unsupported }
    public func startZapShader(_ image: FirmwareELF, region: DMABuffer, metadata: DMABuffer) -> DriverStatus { .unsupported }
    public func sendAlwaysOn(_ text: StaticString) -> DriverStatus { .unsupported }
}

/// Text link to the always-on processor.
public protocol AdrenoAlwaysOn {
    mutating func send(_ text: StaticString) -> DriverStatus
}

extension AOSSMailbox: AdrenoAlwaysOn {}

public struct AdrenoNoAlwaysOn: AdrenoAlwaysOn {
    public init() {}
    public func send(_ text: StaticString) -> DriverStatus { .unsupported }
}

/// Platform services over Qualcomm SCM and an opened AOSS mailbox.
public struct AdrenoSecurePlatform<C: SecureCallConduit, A: AdrenoAlwaysOn>: AdrenoPlatform {
    public var monitor: QualcommSecureMonitor<C>
    public var alwaysOn: A
    static var zapID: UInt32 { 13 }

    public init(monitor: QualcommSecureMonitor<C>, alwaysOn: A) { self.monitor = monitor; self.alwaysOn = alwaysOn }

    // These calls return nothing in x1, so only x0 is meaningful.
    private func plain(_ f: SecureCallFrame) -> DriverStatus {
        QualcommSecureMonitor<C>.status(SecureCallFrame(f.x0))
    }

    public mutating func initializeSecureRegisters(_ request: UInt32) -> DriverStatus {
        plain(monitor.call(QualcommSecureMonitor<C>.function(service: 0x28, command: 1), 1, UInt64(request)))
    }

    public mutating func openTranslationAperture(bank: UInt32) -> DriverStatus {
        guard bank < 0x100 else { return .invalidArgument }
        guard monitor.isAvailable(service: 0x0c, command: 0x1b) else { return .unsupported }
        return plain(monitor.call(QualcommSecureMonitor<C>.function(service: 0x0c, command: 0x1b), 4,
                                  0xffff_0000 | UInt64(bank), 0xffff_ffff, 0xffff_ffff, 0xffff_ffff))
    }

    public mutating func startZapShader(_ image: FirmwareELF, region: DMABuffer, metadata: DMABuffer) -> DriverStatus {
        guard image.fits(MMIORange(base: region.physical, length: region.length)), metadata.physical & 0xfff == 0,
              image.writeMetadata(into: metadata.cpu) != nil else { return .invalidArgument }
        monitor.conduit.flush(metadata.cpu)
        var s = monitor.initializeImage(Self.zapID, metadata: metadata.physical)
        if s == .success && image.relocatable {
            s = monitor.setupMemory(Self.zapID, MMIORange(base: region.physical, length: image.span.length))
        }
        if s == .success { s = image.load(into: region) }
        guard s == .success else { return s }
        monitor.conduit.flush(region.cpu)
        return monitor.authenticateAndReset(Self.zapID)
    }

    public mutating func sendAlwaysOn(_ text: StaticString) -> DriverStatus { alwaysOn.send(text) }
}

public extension AdrenoSecurePlatform where A == AdrenoNoAlwaysOn {
    init(monitor: QualcommSecureMonitor<C>) { self.init(monitor: monitor, alwaysOn: AdrenoNoAlwaysOn()) }
}
