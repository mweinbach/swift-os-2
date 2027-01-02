/// The platform resources wired to one device, addressed by the names its
/// firmware description uses: "core" for a clock, "vdda" for the
/// `vdda-supply` regulator, "perst" for `perst-gpios`. An empty name selects
/// the first resource of that kind.
public protocol DeviceResources {
    mutating func setClock(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus
    /// Returns the rate actually programmed.
    mutating func setClockRate(_ name: StaticString, hertz: UInt64) -> UInt64?
    mutating func setReset(_ name: StaticString, asserted: Bool) -> DriverStatus
    mutating func setSupply(_ name: StaticString, on: Bool) -> DriverStatus
    mutating func setSupplyVoltage(_ name: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus
    mutating func setPowerDomain(_ name: StaticString, on: Bool) -> DriverStatus
    /// Drives a pin to its logical level. Polarity is applied here.
    mutating func setPin(_ name: StaticString, active: Bool) -> DriverStatus
    mutating func pin(_ name: StaticString) -> Bool?
    /// Applies a named pin configuration such as "default".
    mutating func selectPins(_ state: StaticString) -> DriverStatus
}

public extension DeviceResources {
    mutating func setClock(_ name: StaticString, on: Bool) -> DriverStatus { setClock(named: Bytes.view(name), on: on) }

    /// Switches every clock in a space-separated list, stopping at the
    /// first failure.
    mutating func setClocks(_ names: StaticString, on: Bool) -> DriverStatus {
        let all = Bytes.view(names)
        var o = 0
        while o < all.count {
            var e = o
            while e < all.count && all[e] != 32 && all[e] != 10 { e += 1 }
            if e > o {
                let s = setClock(named: Bytes.part(all, o, e - o), on: on)
                if s != .success { return s }
            }
            o = e + 1
        }
        return .success
    }

    mutating func pulseReset<C: DriverClock>(_ name: StaticString, microseconds: UInt64, clock: inout C) -> DriverStatus {
        let s = setReset(name, asserted: true)
        guard s == .success else { return s }
        clock.delay(microseconds: microseconds)
        return setReset(name, asserted: false)
    }
}

/// Resources for a device that firmware already powered. Requests succeed
/// without effect, except that rates and pins are unknown.
public struct InheritedResources: DeviceResources {
    public init() {}
    public func setClock(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus { .success }
    public func setClockRate(_ name: StaticString, hertz: UInt64) -> UInt64? { nil }
    public func setReset(_ name: StaticString, asserted: Bool) -> DriverStatus { .unsupported }
    public func setSupply(_ name: StaticString, on: Bool) -> DriverStatus { .success }
    public func setSupplyVoltage(_ name: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus { .success }
    public func setPowerDomain(_ name: StaticString, on: Bool) -> DriverStatus { .success }
    public func setPin(_ name: StaticString, active: Bool) -> DriverStatus { .unsupported }
    public func pin(_ name: StaticString) -> Bool? { nil }
    public func selectPins(_ state: StaticString) -> DriverStatus { .success }
}

/// Configuration space of PCI functions behind one host bridge.
public protocol PCIBusConfig {
    mutating func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32
    mutating func write32(_ value: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16)
}

/// Firmware images that stay in place for the life of the system.
public protocol FirmwareStore {
    /// The image named `path`, such as "qcom/gen80100_sqe.fw".
    func image(_ path: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer?
}

public extension FirmwareStore {
    func image(_ path: StaticString) -> UnsafeRawBufferPointer? { image(Bytes.view(path)) }
}

public struct NoFirmware: FirmwareStore {
    public init() {}
    public func image(_ path: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? { nil }
}

/// A sub-window of a register block.
public struct RegisterWindow<R: RegisterAccess>: RegisterAccess {
    public var inner: R
    public let base: UInt64
    public let apertureByteCount: UInt64
    public init?(_ inner: R, base: UInt64, length: UInt64) {
        guard base & 3 == 0, length > 0, base <= inner.apertureByteCount, length <= inner.apertureByteCount - base else { return nil }
        self.inner = inner; self.base = base; apertureByteCount = length
    }
    public mutating func read32(_ o: UInt64) -> UInt32 { o < apertureByteCount ? inner.read32(base + o) : 0 }
    public mutating func write32(_ v: UInt32, _ o: UInt64) { if o < apertureByteCount { inner.write32(v, base + o) } }
    public mutating func barrier() { inner.barrier() }
    public mutating func relax() { inner.relax() }
}

/// An IOMMU driver kept at a stable address, so that several domains share
/// one instance.
public struct SharedIOMMU<D: IOMMUDriver>: IOMMUDriver {
    public let driver: UnsafeMutablePointer<D>
    public init(_ driver: UnsafeMutablePointer<D>) { self.driver = driver }
    public var kind: IOMMUKind { driver.pointee.kind }
    public var pageSize: UInt64 { driver.pointee.pageSize }
    public func createDomain() -> UInt32? { driver.pointee.createDomain() }
    public func destroyDomain(_ domain: UInt32) -> DriverStatus { driver.pointee.destroyDomain(domain) }
    public func attach(stream: UInt32, to domain: UInt32) -> DriverStatus { driver.pointee.attach(stream: stream, to: domain) }
    public func detach(stream: UInt32) -> DriverStatus { driver.pointee.detach(stream: stream) }
    public func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        driver.pointee.map(domain: domain, deviceAddress: deviceAddress, physicalAddress: physicalAddress, length: length, access: access)
    }
    public func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus {
        driver.pointee.unmap(domain: domain, deviceAddress: deviceAddress, length: length)
    }
    public func invalidate(domain: UInt32) -> DriverStatus { driver.pointee.invalidate(domain: domain) }
}

public extension Bytes {
    /// Bulk copy for large buffers such as firmware and frames.
    static func move(_ source: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer, at offset: Int = 0) -> Bool {
        guard fits(destination.count, at: offset, length: source.count) else { return false }
        guard source.count > 0, let s = source.baseAddress, let d = destination.baseAddress else { return true }
        (d + offset).copyMemory(from: s, byteCount: source.count)
        return true
    }

    static func zero(_ b: UnsafeMutableRawBufferPointer) {
        if let p = b.baseAddress, b.count > 0 { p.initializeMemory(as: UInt8.self, repeating: 0, count: b.count) }
    }
}

/// Memory for one device, already reachable at `DMABuffer.device`.
public protocol DeviceDMA {
    /// Zeroed memory.
    mutating func allocate(bytes: Int, alignment: Int) -> DMABuffer?
    mutating func free(_ buffer: DMABuffer)
    /// Makes CPU writes visible to the device.
    mutating func syncForDevice(_ buffer: DMABuffer)
    /// Makes device writes visible to the CPU.
    mutating func syncForCPU(_ buffer: DMABuffer)
}

public extension DeviceDMA {
    mutating func allocate(bytes: Int) -> DMABuffer? { allocate(bytes: bytes, alignment: 4096) }
}

/// Hands out slices of one buffer that the device can already reach.
/// Freed slices are not reused.
public struct BumpDMA: DeviceDMA {
    public let block: DMABuffer
    public private(set) var used = 0
    public init(_ block: DMABuffer) { self.block = block }

    public mutating func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        guard bytes > 0, alignment > 0, let at = Bytes.alignUp(block.device + UInt64(used), UInt64(alignment)),
              at - block.device <= block.length, let b = block.slice(Int(at - block.device), bytes) else { return nil }
        used = Int(at - block.device) + bytes
        Bytes.zero(b.cpu)
        return b
    }
    public func free(_ buffer: DMABuffer) {}
    public func syncForDevice(_ buffer: DMABuffer) {}
    public func syncForCPU(_ buffer: DMABuffer) {}
}

extension DirectDMA: DeviceDMA {
    public mutating func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        bytes > 0 && alignment > 0 ? allocate(bytes: UInt64(bytes), alignment: UInt64(alignment)) : nil
    }
    public mutating func syncForDevice(_ buffer: DMABuffer) { syncForDevice(buffer, .bidirectional) }
    public mutating func syncForCPU(_ buffer: DMABuffer) { syncForCPU(buffer, .fromDevice) }
}

/// Cryptographically strong random bytes for nonces and keys.
public protocol RandomSource {
    mutating func fill(_ output: UnsafeMutableRawBufferPointer) -> DriverStatus
}

extension SecureRandomGenerator: RandomSource {}

/// A bump allocator over a `StorageArena` that several objects share.
public struct SharedArena {
    public let arena: UnsafeMutablePointer<StorageArena>
    public init(_ arena: UnsafeMutablePointer<StorageArena>) { self.arena = arena }
    public func bytes(_ n: Int) -> UnsafeMutableRawBufferPointer { arena.pointee.bytes(n) }
    public func table<T>(_ t: T.Type, _ n: Int) -> UnsafeMutableBufferPointer<T> { arena.pointee.table(t, n) }
    public var exhausted: Bool { arena.pointee.exhausted }
}

public extension StorageArena {
    /// Stores a value at a stable address.
    mutating func place<T>(_ value: T) -> UnsafeMutablePointer<T>? {
        guard let p = table(T.self, 1).baseAddress else { return nil }
        p.initialize(to: value)
        return p
    }
}

/// Scratch memory that always lives on the stack. The standard temporary
/// allocation falls back to the heap above 1 KiB.
public enum StackScratch {
    /// Up to 2 KiB.
    @inline(never)
    public static func bytes<R>(_ count: Int, _ body: (UnsafeMutableRawBufferPointer) -> R) -> R {
        var a = InlineArray<256, UInt64>(repeating: 0)
        return withUnsafeMutableBytes(of: &a) { raw in
            body(UnsafeMutableRawBufferPointer(start: raw.baseAddress, count: min(max(count, 0), raw.count)))
        }
    }
}

/// Told of each step a driver enters, with a detail value, before the step
/// touches hardware. For tracing bring-up failures that reset the machine.
public typealias DriverProgress = @convention(c) (UInt8, UInt64) -> Void
