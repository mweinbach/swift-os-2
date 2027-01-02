public struct FirmwareSegment: Equatable {
    public var type: UInt32
    public var flags: UInt32
    public var offset: UInt64
    public var address: UInt64
    public var fileBytes: UInt64
    public var memoryBytes: UInt64

    /// Qualcomm marks its hash table segment and relocatable images in the
    /// upper flag bits.
    public var isHashTable: Bool { flags & 0x0700_0000 == 0x0200_0000 }
    public var isRelocatable: Bool { flags & 0x0800_0000 != 0 }
    public var isLoadable: Bool { type == 1 && !isHashTable && memoryBytes > 0 }
}

/// Little-endian ELF firmware for coprocessors and radios.
public struct FirmwareELF {
    public let image: UnsafeRawBufferPointer
    public let is64: Bool
    public let machine: UInt16
    public let entry: UInt64
    public let segmentCount: Int
    let table: Int
    /// Span covered by loadable segments, in link addresses.
    public private(set) var span = MMIORange()
    public private(set) var relocatable = false

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 52, Bytes.r32(b, 0) == 0x464c_457f, b[5] == 1, b[4] == 1 || b[4] == 2 else { return nil }
        image = b
        is64 = b[4] == 2
        machine = Bytes.r16(b, 18)
        let stride: Int
        if is64 {
            guard b.count >= 64, Bytes.r16(b, 54) == 56 else { return nil }
            entry = Bytes.r64(b, 24)
            let t = Bytes.r64(b, 32)
            guard t < UInt64(b.count) else { return nil }
            table = Int(t); segmentCount = Int(Bytes.r16(b, 56)); stride = 56
        } else {
            guard Bytes.r16(b, 42) == 32 else { return nil }
            entry = UInt64(Bytes.r32(b, 24))
            table = Int(Bytes.r32(b, 28)); segmentCount = Int(Bytes.r16(b, 44)); stride = 32
        }
        guard segmentCount > 0, segmentCount <= 256, Bytes.fits(b.count, at: table, length: segmentCount * stride) else { return nil }
        var lo = UInt64.max, hi: UInt64 = 0
        var i = 0
        while i < segmentCount {
            let s = segment(i)
            if s.isLoadable {
                guard s.fileBytes <= s.memoryBytes, s.memoryBytes <= UInt64.max - s.address,
                      let end = Bytes.alignUp(s.address + s.memoryBytes, 4096) else { return nil }
                lo = min(lo, s.address); hi = max(hi, end)
                if s.isRelocatable { relocatable = true }
            }
            i += 1
        }
        guard lo < hi else { return nil }
        span = MMIORange(base: lo, length: hi - lo)
    }

    public func segment(_ i: Int) -> FirmwareSegment {
        if is64 {
            let o = table + i * 56
            return FirmwareSegment(type: Bytes.r32(image, o), flags: Bytes.r32(image, o + 4), offset: Bytes.r64(image, o + 8),
                                   address: Bytes.r64(image, o + 24), fileBytes: Bytes.r64(image, o + 32),
                                   memoryBytes: Bytes.r64(image, o + 40))
        }
        let o = table + i * 32
        return FirmwareSegment(type: Bytes.r32(image, o), flags: Bytes.r32(image, o + 24), offset: UInt64(Bytes.r32(image, o + 4)),
                               address: UInt64(Bytes.r32(image, o + 12)), fileBytes: UInt64(Bytes.r32(image, o + 16)),
                               memoryBytes: UInt64(Bytes.r32(image, o + 20)))
    }

    public func contents(_ s: FirmwareSegment) -> UnsafeRawBufferPointer? {
        guard s.offset <= UInt64(image.count), s.fileBytes <= UInt64(image.count) else { return nil }
        return Bytes.slice(image, at: Int(s.offset), length: Int(s.fileBytes))
    }

    /// Headers followed by the hash table, which the secure world checks first.
    public func writeMetadata(into out: UnsafeMutableRawBufferPointer) -> Int? {
        let head = segment(0)
        guard head.type != 1, head.fileBytes <= UInt64(image.count),
              let h = Bytes.slice(image, at: 0, length: Int(head.fileBytes)) else { return nil }
        var i = 1
        while i < segmentCount {
            let s = segment(i)
            if s.isHashTable {
                guard s.fileBytes <= UInt64(image.count) else { return nil }
                let packed = h.count + Int(s.fileBytes) == image.count
                guard let t = packed ? Bytes.slice(image, at: h.count, length: Int(s.fileBytes)) : contents(s),
                      Bytes.copy(h, into: out), Bytes.copy(t, into: out, at: h.count) else { return nil }
                return h.count + t.count
            }
            i += 1
        }
        return nil
    }

    /// Whether every loadable segment fits `region` and is present.
    public func fits(_ region: MMIORange) -> Bool {
        let origin = relocatable ? span.base : region.base
        var i = 0
        while i < segmentCount {
            let s = segment(i)
            if s.isLoadable {
                guard s.address >= origin, s.address - origin <= region.length,
                      s.memoryBytes <= region.length - (s.address - origin),
                      s.fileBytes == 0 || contents(s) != nil else { return false }
            }
            i += 1
        }
        return true
    }

    public func load(into target: DMABuffer) -> DriverStatus {
        guard fits(MMIORange(base: target.physical, length: target.length)) else { return .invalidArgument }
        let origin = relocatable ? span.base : target.physical
        var i = 0
        while i < segmentCount {
            let s = segment(i)
            if s.isLoadable {
                let at = Int(s.address - origin)
                if s.fileBytes > 0, let c = contents(s) { _ = Bytes.move(c, into: target.cpu, at: at) }
                Bytes.zero(Bytes.part(target.cpu, at + Int(s.fileBytes), Int(s.memoryBytes - s.fileBytes)))
            }
            i += 1
        }
        return .success
    }
}

public enum RemoteProcessorRole: UInt8 {
    case audio, compute, sensors, modem, systemControl, generalPurpose

    public var label: StaticString {
        switch self {
        case .audio: return "adsp"
        case .compute: return "cdsp"
        case .sensors: return "slpi"
        case .modem: return "modem"
        case .systemControl: return "soccp"
        case .generalPurpose: return "gpdsp"
        }
    }
}

/// Signals a coprocessor raises during its life.
public enum RemoteSignal: UInt8 { case ready, handover, fatal, watchdog, stopAcknowledged }

/// Platform side of one coprocessor.
public protocol RemoteProcessorPlatform {
    mutating func acquireResources() -> DriverStatus
    mutating func releaseResources()
    mutating func prepare(image: FirmwareELF) -> DriverStatus
    mutating func start() -> DriverStatus
    mutating func stop() -> DriverStatus
    mutating func requestStop() -> DriverStatus
    /// Waits for any of the wanted signals.
    mutating func waitSignal(milliseconds: UInt32) -> RemoteSignal?
    /// Takes over a processor that firmware already started.
    mutating func adopt() -> DriverStatus
    /// True while something the platform started could not be stopped.
    var holdsImage: Bool { get }
}

public extension RemoteProcessorPlatform {
    mutating func adopt() -> DriverStatus { acquireResources() }
    var holdsImage: Bool { false }
}

/// Lifecycle shared by all coprocessors: load, start, handshake, handover,
/// crash handling, and bounded automatic recovery.
public struct RemoteProcessor<Platform: RemoteProcessorPlatform> {
    public var platform: Platform
    public let role: RemoteProcessorRole
    public let memory: DMABuffer
    public private(set) var state = RemoteProcessorState.offline
    /// True when firmware started the processor before the kernel ran.
    public private(set) var attached = false
    public private(set) var crashes = 0
    /// The last signal that ended or disturbed the processor's life.
    public private(set) var lastSignal: RemoteSignal?
    public var recoveryLimit = 3
    public var timeoutMilliseconds: UInt32 = 5000

    public init(platform: Platform, role: RemoteProcessorRole, memory: DMABuffer) {
        self.platform = platform; self.role = role; self.memory = memory
    }

    public mutating func attach() -> DriverStatus {
        guard state == .offline else { return .busy }
        let s = platform.adopt()
        guard s == .success else { return s }
        attached = true
        state = .running
        return .success
    }

    public mutating func boot(_ firmware: UnsafeRawBufferPointer) -> DriverStatus {
        guard state == .offline else { return .busy }
        guard let elf = FirmwareELF(firmware), elf.fits(MMIORange(base: memory.physical, length: memory.length)) else {
            return .invalidArgument
        }
        var s = platform.acquireResources()
        guard s == .success else { return s }
        state = .starting
        lastSignal = nil
        s = platform.prepare(image: elf)
        if s == .success { s = elf.load(into: memory) }
        if s == .success { s = platform.start() }
        guard s == .success else {
            platform.releaseResources()
            // A leftover image must be stopped before another boot.
            state = platform.holdsImage ? .crashed : .offline
            return s
        }

        var ready = false, handed = false
        var rounds = 0
        while !(ready && handed) && rounds < 8 {
            rounds += 1
            let signal = platform.waitSignal(milliseconds: timeoutMilliseconds)
            lastSignal = signal
            switch signal {
            case .ready?: ready = true
            case .handover?: handed = true
            case .fatal?, .watchdog?: return fail(.fault)
            case .stopAcknowledged?: break
            case nil: return fail(.timedOut)
            }
        }
        guard ready && handed else { return fail(.timedOut) }
        platform.releaseResources()
        state = .running
        return .success
    }

    private mutating func fail(_ s: DriverStatus) -> DriverStatus {
        let stopped = platform.stop()
        platform.releaseResources()
        state = stopped == .success ? .offline : .crashed
        return s
    }

    /// Handles a signal that arrives while running. Returns true when the
    /// caller should boot the processor again.
    public mutating func handle(_ signal: RemoteSignal) -> Bool {
        guard state == .running, signal == .fatal || signal == .watchdog else { return false }
        state = .crashed
        lastSignal = signal
        crashes += 1
        guard !attached, platform.stop() == .success else { return false }
        state = .offline
        return crashes <= recoveryLimit
    }

    /// Looks once for a crash signal. True when the caller should boot again.
    public mutating func poll() -> Bool {
        guard state == .running, let s = platform.waitSignal(milliseconds: 0) else { return false }
        return handle(s)
    }

    public mutating func shutdown() -> DriverStatus {
        guard state == .running else { return .notReady }
        // A processor owned by firmware also serves the rest of the system.
        guard !attached else { return .denied }
        if platform.requestStop() == .success { lastSignal = platform.waitSignal(milliseconds: timeoutMilliseconds) }
        let s = platform.stop()
        state = s == .success ? .offline : .crashed
        return s
    }

    /// Retries stopping a processor left in the crashed state.
    public mutating func clear() -> DriverStatus {
        guard state == .crashed else { return .notReady }
        guard !attached else { return .denied }
        let s = platform.stop()
        if s == .success { state = .offline }
        return s
    }
}
