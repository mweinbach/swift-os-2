public enum DMADirection: UInt8 { case toDevice, fromDevice, bidirectional }

/// Memory a device and the CPU both reach.
public struct DMABuffer {
    public let cpu: UnsafeMutableRawBufferPointer
    public let physical: UInt64
    public var device: UInt64
    public var length: UInt64 { UInt64(cpu.count) }

    public init(cpu: UnsafeMutableRawBufferPointer, physical: UInt64, device: UInt64? = nil) {
        self.cpu = cpu
        self.physical = physical
        self.device = device ?? physical
    }

    public func slice(_ offset: Int, _ n: Int) -> DMABuffer? {
        guard n > 0, Bytes.fits(cpu.count, at: offset, length: n) else { return nil }
        return DMABuffer(cpu: Bytes.part(cpu, offset, n), physical: physical + UInt64(offset), device: device + UInt64(offset))
    }
}

/// Platform services behind the DMA API.
public protocol DMABackend {
    /// Contiguous, zeroed memory lying entirely below `limit`.
    mutating func allocate(bytes: UInt64, alignment: UInt64, below limit: UInt64) -> DMABuffer?
    mutating func free(_ buffer: DMABuffer)
    /// Writes CPU caches back to memory.
    mutating func clean(_ buffer: DMABuffer)
    /// Drops CPU cache lines so device writes become visible.
    mutating func invalidate(_ buffer: DMABuffer)
}

/// Translation between CPU and device addresses on one bus.
public struct DMAWindow: Equatable {
    public var cpuBase: UInt64
    public var deviceBase: UInt64
    public var length: UInt64

    public init(cpuBase: UInt64 = 0, deviceBase: UInt64 = 0, length: UInt64 = UInt64.max) {
        self.cpuBase = cpuBase
        self.deviceBase = deviceBase
        self.length = length
    }

    public func deviceAddress(_ physical: UInt64, _ n: UInt64) -> UInt64? {
        guard physical >= cpuBase, n <= length, physical - cpuBase <= length - n else { return nil }
        let (out, overflow) = deviceBase.addingReportingOverflow(physical - cpuBase)
        return overflow || n > UInt64.max - out ? nil : out
    }
}

public func dmaAddressLimit(bits: UInt8) -> UInt64 {
    bits >= 64 ? UInt64.max : UInt64(1) << UInt64(bits)
}

/// DMA for one device without an IOMMU.
public struct DirectDMA<Backend: DMABackend> {
    public var backend: Backend
    public let requirements: DMARequirements
    public let window: DMAWindow
    public let budget: UInt64
    public private(set) var inUse: UInt64 = 0

    public init?(backend: Backend, requirements: DMARequirements, window: DMAWindow = DMAWindow(),
                 budget: UInt64 = 64 << 20, policy: DMAAdmissionPolicy = .isolateExternal, external: Bool = false) {
        guard requirements.translation == .identity || requirements.translation == .busWindow,
              requirements.addressBits >= 20, policy.admits(requirements, external: external) else { return nil }
        self.backend = backend
        self.requirements = requirements
        self.window = window
        self.budget = budget
    }

    public func accepts(_ physical: UInt64, _ n: UInt64) -> UInt64? {
        guard n > 0, let d = window.deviceAddress(physical, n) else { return nil }
        let limit = dmaAddressLimit(bits: requirements.addressBits)
        return d < limit && n <= limit - d ? d : nil
    }

    public mutating func allocate(bytes: UInt64, alignment: UInt64 = 4096) -> DMABuffer? {
        guard bytes > 0, let size = Bytes.alignUp(bytes, 64), Bytes.alignUp(0, alignment) != nil,
              size <= budget - inUse else { return nil }
        let limit = dmaAddressLimit(bits: requirements.addressBits)
        // Highest CPU address the device can reach through this window.
        var ceiling = UInt64.max
        if limit != UInt64.max {
            guard limit > window.deviceBase else { return nil }
            let (c, overflow) = window.cpuBase.addingReportingOverflow(limit - window.deviceBase)
            ceiling = overflow ? UInt64.max : c
        }
        let (top, unbounded) = window.cpuBase.addingReportingOverflow(window.length)
        if !unbounded { ceiling = min(ceiling, top) }
        guard var b = backend.allocate(bytes: size, alignment: max(alignment, 64), below: ceiling) else { return nil }
        guard b.length >= size, b.physical & (alignment - 1) == 0, let d = accepts(b.physical, b.length),
              b.length <= budget - inUse else {
            backend.free(b)
            return nil
        }
        b.device = d
        inUse += b.length
        if !requirements.coherent { backend.clean(b); backend.invalidate(b) }
        return b
    }

    public mutating func free(_ b: DMABuffer) {
        inUse -= min(inUse, b.length)
        backend.free(b)
    }

    public mutating func syncForDevice(_ b: DMABuffer, _ dir: DMADirection) {
        guard !requirements.coherent else { return }
        backend.clean(b)
        if dir != .toDevice { backend.invalidate(b) }
    }

    public mutating func syncForCPU(_ b: DMABuffer, _ dir: DMADirection) {
        guard !requirements.coherent, dir != .toDevice else { return }
        backend.invalidate(b)
    }
}

public struct AddressSpan: Equatable {
    public var base: UInt64
    public var length: UInt64
    public init(base: UInt64, length: UInt64) { self.base = base; self.length = length }
}

/// First-fit allocator for a device address space. A guard gap after each
/// allocation turns small overruns into faults.
public struct DeviceAddressAllocator {
    public let aperture: MMIORange
    public let granule: UInt64
    public let guardGap: UInt64
    public private(set) var spans: FixedList<AddressSpan>

    public init?(aperture: MMIORange, granule: UInt64 = 4096, guardGap: UInt64 = 4096,
                 storage: UnsafeMutableBufferPointer<AddressSpan>) {
        guard aperture.isValid, Bytes.alignUp(0, granule) != nil,
              (aperture.base | aperture.length | guardGap) & (granule - 1) == 0 else { return nil }
        self.aperture = aperture
        self.granule = granule
        self.guardGap = guardGap
        spans = FixedList(storage)
    }

    public mutating func allocate(_ bytes: UInt64, alignment: UInt64 = 0) -> AddressSpan? {
        guard bytes > 0, !spans.isFull, let n = Bytes.alignUp(bytes, granule), n <= aperture.length else { return nil }
        let align = max(alignment, granule)
        let end = aperture.base + aperture.length
        var cursor = aperture.base
        var i = 0
        while i <= spans.count {
            let limit = i < spans.count ? spans[i].base : end
            if let start = Bytes.alignUp(cursor, align), start <= limit, limit - start >= n,
               i == spans.count || limit - start - n >= guardGap {
                let span = AddressSpan(base: start, length: n)
                spans.append(span)
                var k = spans.count - 1
                while k > i { spans[k] = spans[k - 1]; k -= 1 }
                spans[i] = span
                return span
            }
            if i == spans.count { break }
            cursor = spans[i].base + spans[i].length + min(guardGap, end - (spans[i].base + spans[i].length))
            i += 1
        }
        return nil
    }

    /// Claims one particular range, as for an identity mapping.
    public mutating func reserve(_ base: UInt64, _ bytes: UInt64) -> AddressSpan? {
        let end = aperture.base + aperture.length
        guard bytes > 0, !spans.isFull, (base | bytes) & (granule - 1) == 0,
              base >= aperture.base, base < end, bytes <= end - base else { return nil }
        var i = 0
        while i < spans.count && spans[i].base < base { i += 1 }
        if i > 0 {
            let before = spans[i - 1].base + spans[i - 1].length
            if before > base || base - before < guardGap { return nil }
        }
        if i < spans.count && (spans[i].base < base + bytes || spans[i].base - (base + bytes) < guardGap) { return nil }
        let span = AddressSpan(base: base, length: bytes)
        spans.append(span)
        var k = spans.count - 1
        while k > i { spans[k] = spans[k - 1]; k -= 1 }
        spans[i] = span
        return span
    }

    public mutating func free(_ base: UInt64) -> Bool {
        guard let i = spans.firstIndex({ $0.base == base }) else { return false }
        spans.remove(at: i)
        return true
    }
}

/// DMA for one device behind an IOMMU. Memory is returned to the backend
/// only after the translation is gone; a failed unmap leaks it on purpose.
public struct IsolatedDMA<Backend: DMABackend, Driver: IOMMUDriver> {
    public var backend: Backend
    public private(set) var domain: DMAIsolationDomain<Driver>
    public private(set) var addresses: DeviceAddressAllocator
    public let coherent: Bool
    /// Each buffer is mapped at its own physical address.
    public let identity: Bool
    /// Outcome of the last release made through `DeviceDMA`.
    public internal(set) var lastRelease = DriverStatus.success

    public init(backend: Backend, domain: DMAIsolationDomain<Driver>, addresses: DeviceAddressAllocator, coherent: Bool,
                identity: Bool = false) {
        self.backend = backend
        self.domain = domain
        self.addresses = addresses
        self.coherent = coherent
        self.identity = identity
    }

    public mutating func allocate(bytes: UInt64, access: IOMMUAccess = .readWrite) -> DMABuffer? {
        allocate(bytes: bytes, alignment: 0, access: access)
    }

    public mutating func allocate(bytes: UInt64, alignment: UInt64, access: IOMMUAccess) -> DMABuffer? {
        guard Bytes.alignUp(0, max(alignment, 1)) != nil, alignment <= 1 << 40 else { return nil }
        if identity { return allocateIdentity(bytes, alignment, access) }
        guard let span = addresses.allocate(bytes, alignment: alignment) else { return nil }
        guard var b = backend.allocate(bytes: span.length, alignment: addresses.granule, below: UInt64.max) else {
            _ = addresses.free(span.base)
            return nil
        }
        if !coherent { backend.clean(b); backend.invalidate(b) }
        guard b.length == span.length,
              domain.map(deviceAddress: span.base, physicalAddress: b.physical, length: span.length, access: access) == .success
        else {
            backend.free(b)
            _ = addresses.free(span.base)
            return nil
        }
        b.device = span.base
        return b
    }

    public mutating func free(_ b: DMABuffer) -> DriverStatus {
        let status = domain.unmap(deviceAddress: b.device)
        guard status == .success else { return status }
        _ = addresses.free(b.device)
        backend.free(b)
        return .success
    }

    private mutating func allocateIdentity(_ bytes: UInt64, _ alignment: UInt64, _ access: IOMMUAccess) -> DMABuffer? {
        guard bytes > 0, let n = Bytes.alignUp(bytes, addresses.granule) else { return nil }
        let top = addresses.aperture.base + addresses.aperture.length
        guard var b = backend.allocate(bytes: n, alignment: max(alignment, addresses.granule), below: top) else { return nil }
        guard b.length == n, let span = addresses.reserve(b.physical, n) else { backend.free(b); return nil }
        if !coherent { backend.clean(b); backend.invalidate(b) }
        guard domain.map(deviceAddress: span.base, physicalAddress: b.physical, length: n, access: access) == .success else {
            _ = addresses.free(span.base)
            backend.free(b)
            return nil
        }
        b.device = span.base
        return b
    }

    /// Exposes memory the caller already owns, such as a framebuffer or a
    /// doorbell page. `at` nil picks an address, or keeps the physical one
    /// in identity mode. Returns the device address of `physical`.
    public mutating func mapFixed(physical: UInt64, length: UInt64, at fixed: UInt64? = nil,
                                  access: IOMMUAccess = .readWrite) -> UInt64? {
        let g = addresses.granule
        guard length > 0, physical < 1 << 62, length < 1 << 62 else { return nil }
        let base = physical & ~(g - 1), skew = physical - base
        guard let n = Bytes.alignUp(length + skew, g) else { return nil }
        let span: AddressSpan?
        if let f = fixed ?? (identity ? physical : nil) {
            guard f & (g - 1) == skew else { return nil }
            span = addresses.reserve(f - skew, n)
        } else {
            span = addresses.allocate(n)
        }
        guard let s = span else { return nil }
        guard domain.map(deviceAddress: s.base, physicalAddress: base, length: n, access: access) == .success else {
            _ = addresses.free(s.base)
            return nil
        }
        return s.base + skew
    }

    public mutating func unmapFixed(_ device: UInt64) -> DriverStatus {
        let base = device & ~(addresses.granule - 1)
        let status = domain.unmap(deviceAddress: base)
        if status == .success { _ = addresses.free(base) }
        return status
    }

    /// The driver copy this domain uses.
    var driver: Driver { domain.driver }

    /// Detaches the stream and destroys the domain. Buffers still live are
    /// unmapped but stay allocated.
    public mutating func close() -> DriverStatus { domain.close() }
}

extension IsolatedDMA: DeviceDMA {
    public mutating func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        bytes > 0 && alignment > 0 ? allocate(bytes: UInt64(bytes), alignment: UInt64(alignment), access: .readWrite) : nil
    }

    public mutating func free(_ buffer: DMABuffer) {
        let status: DriverStatus = free(buffer)
        lastRelease = status
    }

    public mutating func syncForDevice(_ buffer: DMABuffer) {
        guard !coherent else { return }
        backend.clean(buffer)
        backend.invalidate(buffer)
    }

    public mutating func syncForCPU(_ buffer: DMABuffer) {
        if !coherent { backend.invalidate(buffer) }
    }
}

/// Fixed-size descriptors carved from one DMA buffer.
public struct DMAPool {
    public let buffer: DMABuffer
    public let slotBytes: Int
    public let slots: Int
    private var used = BitSet64()

    public init?(_ buffer: DMABuffer, slotBytes: Int) {
        guard slotBytes > 0, buffer.cpu.count >= slotBytes else { return nil }
        self.buffer = buffer
        self.slotBytes = slotBytes
        slots = min(64, buffer.cpu.count / slotBytes)
    }

    public mutating func take() -> DMABuffer? {
        guard let i = used.claim(below: slots), let b = buffer.slice(i * slotBytes, slotBytes) else { return nil }
        Bytes.wipe(b.cpu)
        return b
    }

    public mutating func give(_ b: DMABuffer) -> Bool {
        guard b.device >= buffer.device, b.device - buffer.device < UInt64(slots * slotBytes) else { return false }
        let off = Int(b.device - buffer.device)
        guard off % slotBytes == 0, used.contains(off / slotBytes) else { return false }
        used.remove(off / slotBytes)
        return true
    }
}
