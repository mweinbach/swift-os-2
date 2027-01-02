/// Per-context address spaces for the Adreno driver on its SMMU. The first
/// domain created serves the GPU in bank 0; later ones are plain domains.
/// The SMMU's power domain has to stay on while this is in use.
public struct AdrenoSMMU<R: SMMUWideAccess, M: DeviceDMA, C: DriverClock>: AdrenoIOMMU {
    public typealias Unit = SMMUv2<R, M, C>
    public let unit: UnsafeMutablePointer<Unit>
    public private(set) var gpu: UInt32?
    public private(set) var lastFault: SMMUFault?
    /// Run every context in the kernel domain, one at a time.
    public let shared: Bool
    /// Enforce privileged-only mappings.
    public var enforcePrivilege: Bool
    var taken = false
    var live = [32 of AddressSpan](repeating: AddressSpan(base: 0, length: 0))
    var liveCount = 0

    // SMMU handles use 16 bits of slot; this bit marks a context.
    static var tag: UInt32 { 0x8000 }

    public init(_ unit: UnsafeMutablePointer<Unit>, shared: Bool = false, enforcePrivilege: Bool = true) {
        self.unit = unit; self.shared = shared; self.enforcePrivilege = enforcePrivilege
    }

    public var kind: IOMMUKind { .armSMMUv2 }
    public var pageSize: UInt64 { 4096 }
    public var contextBank: UInt32 { 0 }
    public var addressBits: UInt8 { UInt8(truncatingIfNeeded: min(unit.pointee.inputBits, 48)) }
    public var sharedBase: UInt64? { shared ? 0x0100_0000 : nil }
    public var survivesPowerLoss: Bool { false }

    func isContext(_ d: UInt32) -> Bool { d & Self.tag != 0 }

    public mutating func createDomain() -> UInt32? {
        if gpu == nil { gpu = unit.pointee.createGPUDomain(); return gpu }
        return unit.pointee.createDomain()
    }

    public mutating func createContextDomain(parent: UInt32) -> UInt32? {
        guard parent == gpu else { return nil }
        if shared {
            guard !taken else { return nil }
            taken = true
            return Self.tag
        }
        return unit.pointee.createContext(domain: parent).map { $0 | Self.tag }
    }

    public mutating func destroyDomain(_ d: UInt32) -> DriverStatus {
        if isContext(d) {
            guard shared else { return unit.pointee.destroyContext(d & ~Self.tag) }
            guard taken, let g = gpu else { return .invalidArgument }
            while liveCount > 0 {
                let m = live[liveCount - 1]
                let s = unit.pointee.unmap(domain: g, deviceAddress: m.base, length: m.length)
                guard s == .success else { return s }
                liveCount -= 1
            }
            taken = false
            return .success
        }
        let s = unit.pointee.destroyDomain(d)
        if s == .success && d == gpu { gpu = nil }
        return s
    }

    public func attach(stream: UInt32, to d: UInt32) -> DriverStatus { unit.pointee.attach(stream: stream, to: d) }
    public func detach(stream: UInt32) -> DriverStatus { unit.pointee.detach(stream: stream) }

    public func translation(domain d: UInt32) -> AdrenoTranslation? {
        guard !shared, let x = isContext(d) ? unit.pointee.contextRegisters(d & ~Self.tag) : unit.pointee.context(domain: d)
        else { return nil }
        return AdrenoTranslation(root: x.ttbr0 & 0xffff_ffff_ffff, asid: x.asid)
    }

    public mutating func restore(domain d: UInt32) -> DriverStatus {
        _ = takeFault(domain: d)
        let s = unit.pointee.switchContext(domain: d, to: nil)
        return s == .success ? unit.pointee.invalidate(domain: d) : s
    }

    mutating func put(_ d: UInt32, _ a: UInt64, _ p: UInt64, _ n: UInt64, _ access: IOMMUAccess, _ privileged: Bool) -> DriverStatus {
        // The management unit and the sequencer fetch code through these tables.
        let at = IOPageTableAttributes(access, memory: .uncached, executable: true, privileged: privileged && enforcePrivilege)
        guard isContext(d) else { return unit.pointee.map(domain: d, deviceAddress: a, physicalAddress: p, length: n, attributes: at) }
        guard shared else { return unit.pointee.map(context: d & ~Self.tag, a, to: p, length: n, attributes: at) }
        guard taken, let g = gpu else { return .invalidArgument }
        guard liveCount < 32 else { return .exhausted }
        let s = unit.pointee.map(domain: g, deviceAddress: a, physicalAddress: p, length: n, attributes: at)
        if s == .success { live[liveCount] = AddressSpan(base: a, length: n); liveCount += 1 }
        return s
    }

    public mutating func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        put(domain, deviceAddress, physicalAddress, length, access, false)
    }
    public mutating func mapPrivileged(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        put(domain, deviceAddress, physicalAddress, length, access, true)
    }

    public mutating func unmap(domain d: UInt32, deviceAddress a: UInt64, length n: UInt64) -> DriverStatus {
        guard isContext(d) else { return unit.pointee.unmap(domain: d, deviceAddress: a, length: n) }
        guard shared else { return unit.pointee.unmap(context: d & ~Self.tag, a, length: n) }
        guard let g = gpu else { return .invalidArgument }
        let s = unit.pointee.unmap(domain: g, deviceAddress: a, length: n)
        guard s == .success else { return s }
        var i = 0
        while i < liveCount {
            if live[i].base == a { liveCount -= 1; live[i] = live[liveCount]; break }
            i += 1
        }
        return s
    }

    public func invalidate(domain d: UInt32) -> DriverStatus {
        guard isContext(d) else { return unit.pointee.invalidate(domain: d) }
        if shared { return gpu.map { unit.pointee.invalidate(domain: $0) } ?? .invalidArgument }
        return unit.pointee.invalidate(context: d & ~Self.tag)
    }

    public mutating func takeFault(domain d: UInt32) -> AdrenoTranslationFault? {
        guard unit.pointee.poll() > 0, let f = unit.pointee.nextFault() else { return nil }
        while unit.pointee.nextFault() != nil {}
        lastFault = f
        return AdrenoTranslationFault(address: f.address, root: unit.pointee.liveRoot(domain: d) ?? 0, status: f.status)
    }
}
