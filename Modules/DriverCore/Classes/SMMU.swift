// Pieces shared by the SMMU and ITS drivers.

/// Register access with single 64-bit transfers. SMMUv3 and ITS base
/// registers are architecturally 64-bit, and some implementations and
/// hypervisors reject halves. The defaults split into two 32-bit halves,
/// low first, which suits QEMU and most SMMUv2 blocks.
public protocol SMMUWideAccess: RegisterAccess {
    mutating func load64(_ offset: UInt64) -> UInt64
    mutating func store64(_ value: UInt64, _ offset: UInt64)
}

public extension SMMUWideAccess {
    mutating func load64(_ offset: UInt64) -> UInt64 { read64(offset) }
    mutating func store64(_ value: UInt64, _ offset: UInt64) { write64(value, offset) }
}

/// Adapts plain 32-bit register access, optionally adding 64-bit transfers
/// through functions that take the absolute address `base + offset`.
public struct SMMURegisters<R: RegisterAccess>: SMMUWideAccess {
    public typealias Load = @convention(c) (UInt64) -> UInt64
    public typealias Store = @convention(c) (UInt64, UInt64) -> Void

    public var inner: R
    public let base: UInt64
    private let load: Load?
    private let store: Store?

    /// `store` receives the value first and the address second.
    public init(_ inner: R, base: UInt64 = 0, load: Load? = nil, store: Store? = nil) {
        self.inner = inner; self.base = base; self.load = load; self.store = store
    }

    public var apertureByteCount: UInt64 { inner.apertureByteCount }
    public var isWide: Bool { load != nil && store != nil }
    public mutating func read32(_ o: UInt64) -> UInt32 { inner.read32(o) }
    public mutating func write32(_ v: UInt32, _ o: UInt64) { inner.write32(v, o) }
    public mutating func barrier() { inner.barrier() }
    public mutating func relax() { inner.relax() }

    public mutating func load64(_ o: UInt64) -> UInt64 {
        guard let load, isWide else { return inner.read64(o) }
        return o & 7 == 0 && apertureByteCount >= 8 && o <= apertureByteCount - 8 ? load(base &+ o) : 0
    }

    public mutating func store64(_ v: UInt64, _ o: UInt64) {
        guard let store, isWide else { inner.write64(v, o); return }
        if o & 7 == 0 && apertureByteCount >= 8 && o <= apertureByteCount - 8 { store(v, base &+ o) }
    }
}

enum SMMUWait {
    /// Bounded wait that also ends if the clock never advances.
    static func until<C: DriverClock>(_ clock: inout C, _ microseconds: UInt64 = 1_000_000, _ done: () -> Bool) -> Bool {
        if done() { return true }
        var spins = 0
        return clock.wait(microseconds: microseconds) {
            spins += 1
            return done() || spins > 20_000_000
        } && spins <= 20_000_000
    }
}

public enum SMMUFaultKind: UInt8 {
    case translation, permission, accessFlag, addressSize, external
    case unknownStream, blockedStream, configuration, other

    public var label: StaticString {
        switch self {
        case .translation: return "translation"
        case .permission: return "permission"
        case .accessFlag: return "access-flag"
        case .addressSize: return "address-size"
        case .external: return "external"
        case .unknownStream: return "unknown-stream"
        case .blockedStream: return "blocked-stream"
        case .configuration: return "configuration"
        case .other: return "other"
        }
    }
}

public struct SMMUFault: Equatable {
    public var kind: SMMUFaultKind
    public var stream: UInt32
    public var address: UInt64
    public var write: Bool
    /// Domain that owned the stream, when this driver did.
    public var domain: UInt32?
    /// The transaction was stalled and has been terminated.
    public var stalled = false
    /// SMMUv2 FSR or GFSR, or the SMMUv3 event number.
    public var status: UInt32
    /// SMMUv2 FSYNR0 or GFSYNR0, or the SMMUv3 event flags.
    public var syndrome: UInt32
    public var detail: UInt32 = 0

    public func describe(_ w: inout TextWriter) {
        w.text("smmu fault"); w.kv("kind", kind.label); w.kv("sid", hex: UInt64(stream))
        w.kv("addr", hex: address); w.kv("op", write ? "write" : "read")
        if let domain { w.kv("domain", UInt64(domain)) }
        w.kv("status", hex: UInt64(status)); w.kv("syn", hex: UInt64(syndrome))
        if detail != 0 { w.kv("detail", hex: UInt64(detail)) }
        if stalled { w.text(" stalled") }
        w.byte(10)
    }
}

/// Keeps the oldest faults until they are collected.
struct SMMUFaultLog {
    var queue: FixedQueue<SMMUFault>
    var total: UInt64 = 0
    var dropped: UInt64 = 0
    var last: SMMUFault?

    init(_ arena: inout StorageArena, _ n: Int = 16) { queue = FixedQueue(arena.table(SMMUFault.self, n)) }

    mutating func add(_ f: SMMUFault) {
        total &+= 1
        last = f
        if !queue.push(f) { dropped &+= 1 }
    }
}

/// What the SMMU drivers offer beyond `IOMMUDriver`.
public protocol SMMUDriver: IOMMUDriver {
    var inputBits: Int { get }
    var outputBits: Int { get }
    /// Lets `stream` reach physical memory untranslated.
    mutating func bypass(stream: UInt32) -> DriverStatus
    /// Selects the memory type of later mappings in `domain`.
    mutating func setMemory(domain: UInt32, _ memory: IOPageTableMemory) -> DriverStatus
    /// Lets a processor behind `domain` run code from later mappings.
    mutating func allowExecution(domain: UInt32) -> DriverStatus
    mutating func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64,
                      attributes: IOPageTableAttributes) -> DriverStatus
    func translate(domain: UInt32, _ address: UInt64) -> UInt64?
    /// Collects pending faults and returns how many arrived.
    mutating func poll() -> Int
    mutating func nextFault() -> SMMUFault?
}

public extension SMMUDriver {
    mutating func allowExecution(domain: UInt32) -> DriverStatus { .unsupported }
}

extension SharedIOMMU: SMMUDriver where D: SMMUDriver {
    public func allowExecution(domain: UInt32) -> DriverStatus { driver.pointee.allowExecution(domain: domain) }
    public var inputBits: Int { driver.pointee.inputBits }
    public var outputBits: Int { driver.pointee.outputBits }
    public func bypass(stream: UInt32) -> DriverStatus { driver.pointee.bypass(stream: stream) }
    public func setMemory(domain: UInt32, _ memory: IOPageTableMemory) -> DriverStatus {
        driver.pointee.setMemory(domain: domain, memory)
    }
    public func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64,
                    attributes: IOPageTableAttributes) -> DriverStatus {
        driver.pointee.map(domain: domain, deviceAddress: deviceAddress, physicalAddress: physicalAddress,
                           length: length, attributes: attributes)
    }
    public func translate(domain: UInt32, _ address: UInt64) -> UInt64? { driver.pointee.translate(domain: domain, address) }
    public func poll() -> Int { driver.pointee.poll() }
    public func nextFault() -> SMMUFault? { driver.pointee.nextFault() }
}

/// Domain handles carry a generation so a stale handle cannot reach the
/// domain that reused its slot.
enum SMMUHandle {
    static func make(_ slot: Int, _ generation: UInt16) -> UInt32 { UInt32(generation) << 16 | UInt32(slot & 0xffff) }
    static func slot(_ h: UInt32) -> Int { Int(h & 0xffff) }
    static func next(_ g: UInt16) -> UInt16 { g == 0xffff ? 1 : g + 1 }
}

/// Translates a PCI requester ID through an `iommu-map` or `msi-map`
/// property: big-endian (rid base, phandle, output base, length) entries.
public enum SMMUMap {
    public static func lookup(_ property: UnsafeRawBufferPointer, rid: UInt32, mask: UInt32 = 0xffff_ffff)
        -> (controller: UInt32, id: UInt32)? {
        let r = rid & mask
        var o = 0
        while Bytes.fits(property.count, at: o, length: 16) {
            let base = Bytes.r32be(property, o), out = Bytes.r32be(property, o + 8), n = Bytes.r32be(property, o + 12)
            if r >= base && r - base < n {
                let (id, overflow) = out.addingReportingOverflow(r - base)
                return overflow ? nil : (Bytes.r32be(property, o + 4), id)
            }
            o += 16
        }
        return nil
    }
}

// MARK: - DMA for one stream

public enum SMMUStreamMode: UInt8 {
    /// Buffers appear at private device addresses with guard gaps.
    case isolated
    /// Buffers appear at their physical addresses; nothing else is mapped.
    case identity
    /// The stream bypasses translation entirely.
    case bypass
}

/// Device memory for one stream behind an SMMU.
public struct SMMUStreamDMA<Backend: DMABackend, Driver: SMMUDriver>: DeviceDMA {
    public let mode: SMMUStreamMode
    public let stream: UInt32
    public private(set) var isolated: IsolatedDMA<Backend, Driver>?
    public private(set) var direct: DirectDMA<Backend>?
    private var driver: Driver
    private var doorbell: (physical: UInt64, device: UInt64)?
    public private(set) var closed = false

    /// Default window for isolated buffers: inside 32 bits, above the
    /// usual MSI doorbell range.
    public static var defaultAperture: MMIORange { MMIORange(base: 0x1000_0000, length: 0xe000_0000) }

    /// `aperture` bounds device addresses. `mappings` is the number of
    /// buffers that may be live at once.
    public init?(driver: Driver, backend: Backend, stream: UInt32, mode: SMMUStreamMode = .isolated,
                 coherent: Bool, aperture: MMIORange? = nil, budget: UInt64 = 64 << 20, mappings: Int = 256,
                 arena: inout StorageArena) {
        self.init(driver, backend, stream, mode, coherent, aperture, budget, mappings, 64, &arena)
    }

    private init?(_ driver: Driver, _ backend: Backend, _ stream: UInt32, _ mode: SMMUStreamMode, _ coherent: Bool,
                  _ aperture: MMIORange?, _ budget: UInt64, _ mappings: Int, _ reach: UInt8, _ arena: inout StorageArena) {
        var d = driver
        self.mode = mode; self.stream = stream; self.driver = driver
        let limit = UInt64(1) << UInt64(min(max(d.inputBits, 25), 48))
        if mode == .bypass {
            let bits = min(reach, UInt8(min(max(d.outputBits, 20), 64)))
            guard let x = DirectDMA(backend: backend, requirements: DMARequirements(translation: .identity, addressBits: bits,
                                    coherent: coherent, streamID: stream), budget: budget, policy: .permissive),
                  d.bypass(stream: stream) == .success else { return nil }
            direct = x
            return
        }
        guard mappings > 0, mappings <= 65536 else { return nil }
        let window = aperture ?? (mode == .identity ? MMIORange(base: 0, length: limit)
            : limit < 1 << 32 ? MMIORange(base: limit / 4, length: limit / 2) : Self.defaultAperture)
        guard window.isValid, window.base + window.length <= limit else { return nil }
        let spans = arena.table(AddressSpan.self, mappings), maps = arena.table(IOMMUMapping.self, mappings)
        guard spans.count == mappings, maps.count == mappings,
              let addresses = DeviceAddressAllocator(aperture: window, guardGap: mode == .identity ? 0 : 4096, storage: spans),
              var domain = DMAIsolationDomain(driver: d, stream: stream, byteBudget: budget, storage: maps) else { return nil }
        guard d.setMemory(domain: domain.domain, coherent ? .cached : .uncached) == .success else {
            _ = domain.close()
            return nil
        }
        isolated = IsolatedDMA(backend: backend, domain: domain, addresses: addresses, coherent: coherent,
                               identity: mode == .identity)
    }

    public init?(driver: Driver, backend: Backend, requirements: DMARequirements, mode: SMMUStreamMode = .isolated,
                 aperture: MMIORange? = nil, budget: UInt64 = 64 << 20, mappings: Int = 256, arena: inout StorageArena) {
        guard requirements.translation == .iommu, requirements.addressBits >= 20 else { return nil }
        var window = aperture
        if window == nil && mode != .bypass {
            let top = min(dmaAddressLimit(bits: requirements.addressBits), UInt64(1) << UInt64(min(max(driver.inputBits, 25), 48)))
            if mode == .identity { window = MMIORange(base: 0, length: top) }
            else if top < 0xf000_0000 { window = MMIORange(base: top / 4, length: top / 2) }
        }
        self.init(driver, backend, requirements.streamID, mode, requirements.coherent, window, budget, mappings,
                  requirements.addressBits, &arena)
    }

    public var domain: UInt32? { isolated?.domain.domain }

    /// Lets a coprocessor run code from buffers allocated from now on.
    public mutating func allowExecution() -> DriverStatus {
        guard !closed else { return .notReady }
        guard let d = domain else { return .success }
        return driver.allowExecution(domain: d)
    }

    public mutating func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        guard !closed else { return nil }
        if isolated != nil { return isolated!.allocate(bytes: bytes, alignment: alignment) }
        return direct?.allocate(bytes: bytes, alignment: alignment)
    }

    public mutating func free(_ buffer: DMABuffer) {
        if isolated != nil { isolated!.free(buffer) as Void } else { direct?.free(buffer) }
    }

    public mutating func syncForDevice(_ buffer: DMABuffer) {
        if isolated != nil { isolated!.syncForDevice(buffer) } else { direct?.syncForDevice(buffer) }
    }

    public mutating func syncForCPU(_ buffer: DMABuffer) {
        if isolated != nil { isolated!.syncForCPU(buffer) } else { direct?.syncForCPU(buffer) }
    }

    /// Maps memory the caller owns. Returns the address the device uses.
    public mutating func mapFixed(physical: UInt64, length: UInt64, at fixed: UInt64? = nil,
                                  access: IOMMUAccess = .readWrite) -> UInt64? {
        guard !closed else { return nil }
        if isolated != nil { return isolated!.mapFixed(physical: physical, length: length, at: fixed, access: access) }
        return fixed == nil || fixed == physical ? physical : nil
    }

    public mutating func unmapFixed(_ device: UInt64) -> DriverStatus {
        guard !closed else { return .notReady }
        if let known = doorbell, known.device == device & ~0xfff { doorbell = nil }
        return isolated != nil ? isolated!.unmapFixed(device) : .success
    }

    /// Routes an MSI through the SMMU by mapping its doorbell page as
    /// device memory. Later messages to the same page share the mapping.
    public mutating func mapDoorbell(_ message: MSIMessage) -> MSIMessage? {
        guard !closed else { return nil }
        guard let iso = isolated else { return message }
        let page = message.address & ~0xfff
        if let known = doorbell, known.physical == page {
            return MSIMessage(address: known.device + (message.address & 0xfff), data: message.data)
        }
        let saved = iso.coherent ? IOPageTableMemory.cached : .uncached
        var d = iso.driver
        guard d.setMemory(domain: iso.domain.domain, .device) == .success else { return nil }
        let at = isolated!.mapFixed(physical: page, length: 4096, access: .readWrite)
        _ = d.setMemory(domain: iso.domain.domain, saved)
        guard let at else { return nil }
        doorbell = (page, at)
        return MSIMessage(address: at + (message.address & 0xfff), data: message.data)
    }

    /// Blocks the stream again.
    public mutating func close() -> DriverStatus {
        guard !closed else { return .notReady }
        let s = isolated != nil ? isolated!.close() : driver.detach(stream: stream)
        if s == .success { closed = true }
        return s
    }
}
