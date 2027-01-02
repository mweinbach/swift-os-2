public enum DriverMatch: Equatable {
    case none
    case name(DeviceBus, HardwareName)
    case namePrefix(DeviceBus, HardwareName)
    case id(DeviceBus, vendor: UInt16, device: UInt16)
    /// Matches when `(classCode & mask) == (value & mask)`.
    case classCode(DeviceBus, value: UInt32, mask: UInt32)
    case deviceClass(DeviceClass)

    public static func named(_ bus: DeviceBus, _ name: StaticString) -> DriverMatch {
        .name(bus, HardwareName(literal: name))
    }

    public static func virtio(_ device: UInt16) -> DriverMatch {
        .id(.virtio, vendor: 0x1af4, device: device)
    }

    /// Zero means no match. More specific rules outrank generic ones.
    public func specificity(for descriptor: DeviceDescriptor) -> Int {
        let identity = descriptor.identity
        switch self {
        case .none:
            return 0
        case let .name(bus, name):
            return bus == identity.bus && !name.isEmpty && name == identity.name ? 4 : 0
        case let .id(bus, vendor, device):
            return bus == identity.bus && vendor == identity.vendorID
                && device == identity.deviceID ? 4 : 0
        case let .namePrefix(bus, prefix):
            guard bus == identity.bus, !prefix.isEmpty,
                  prefix.count <= identity.name.count
            else { return 0 }
            var index = 0
            while index < Int(prefix.count) {
                if prefix.byte(at: index) != identity.name.byte(at: index) { return 0 }
                index += 1
            }
            return 3
        case let .classCode(bus, value, mask):
            return bus == identity.bus && mask != 0
                && identity.classCode & mask == value & mask ? 2 : 0
        case let .deviceClass(deviceClass):
            return deviceClass != .unknown && deviceClass == descriptor.deviceClass ? 1 : 0
        }
    }
}

public enum ProbeResult: UInt32 {
    case bound = 0
    /// This instance is unsuitable; another driver may try it.
    case declined = 1
    /// Retry on a later binding pass.
    case retryLater = 2
    /// The driver accepted the device and will finish asynchronously through
    /// `DeviceRegistry.completeDeferredProbe`.
    case pending = 3
    case failed = 4
    /// Failure after hardware may have taken ownership of memory.
    case quarantined = 5
}

/// Lifecycle hook. Arguments are the driver's context and a `DeviceHandle`
/// raw value. Hooks must not re-enter the manager that invoked them.
public typealias DriverHook = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> UInt32

/// Lifecycle hooks for one driver. `probe` returns a `ProbeResult`; the
/// others return a `DriverStatus` raw value.
public struct DriverHooks {
    public var probe: DriverHook
    public var remove: DriverHook?
    public var suspend: DriverHook?
    public var resume: DriverHook?
    public var context: UnsafeMutableRawPointer?

    public init(
        probe: DriverHook,
        remove: DriverHook? = nil,
        suspend: DriverHook? = nil,
        resume: DriverHook? = nil,
        context: UnsafeMutableRawPointer? = nil
    ) {
        self.probe = probe
        self.remove = remove
        self.suspend = suspend
        self.resume = resume
        self.context = context
    }
}

/// Binding phases. Every driver in an earlier stage binds before the next
/// stage starts.
public enum DriverStage: UInt8, Comparable {
    case core = 0
    case security
    case bus
    case storage
    case network
    case peripheral

    public static func < (a: DriverStage, b: DriverStage) -> Bool { a.rawValue < b.rawValue }
}

public struct DriverDescriptor {
    public var name: StaticString
    public var match: DriverMatch
    public var alternateMatch: DriverMatch
    public var stage: DriverStage
    /// Breaks ties between equally specific matches. Higher wins.
    public var priority: Int16
    /// Classes that must each have a bound device before probe.
    public var dependencies: DeviceClassSet
    /// Requirements this driver can satisfy. Devices needing more are skipped.
    public var supportedRequirements: DeviceRequirements
    /// Maximum simultaneously owned instances; zero means unlimited.
    public var maximumInstances: UInt16
    /// Drivers without suspend support block system suspend unless this is set.
    public var ignoresSuspend: Bool
    public var hooks: DriverHooks

    public init(
        name: StaticString,
        match: DriverMatch,
        alternateMatch: DriverMatch = .none,
        stage: DriverStage = .peripheral,
        priority: Int16 = 0,
        dependencies: DeviceClassSet = .empty,
        supportedRequirements: DeviceRequirements = .none,
        maximumInstances: UInt16 = 0,
        ignoresSuspend: Bool = false,
        hooks: DriverHooks
    ) {
        self.name = name
        self.match = match
        self.alternateMatch = alternateMatch
        self.stage = stage
        self.priority = priority
        self.dependencies = dependencies
        self.supportedRequirements = supportedRequirements
        self.maximumInstances = maximumInstances
        self.ignoresSuspend = ignoresSuspend
        self.hooks = hooks
    }

    func score(for descriptor: DeviceDescriptor) -> Int? {
        guard supportedRequirements.contains(descriptor.requirements) else { return nil }
        let specificity = max(
            match.specificity(for: descriptor),
            alternateMatch.specificity(for: descriptor)
        )
        guard specificity > 0 else { return nil }
        return specificity << 20 | (Int(priority) + 32768)
    }
}

public struct BindReport: Equatable {
    public var bound = 0
    public var deferred = 0
    public var failed = 0
    public var unbound = 0
}

/// Binds drivers to registered devices. The registry lives behind a pointer
/// so probe hooks can read their descriptor while binding is in progress.
public struct DriverManager {
    public static var maximumDriverCount: Int { 64 }

    public let registry: UnsafeMutablePointer<DeviceRegistry>
    private let drivers: UnsafeMutableBufferPointer<DriverDescriptor>
    public private(set) var driverCount = 0
    private var busy = false

    public init(
        registry: UnsafeMutablePointer<DeviceRegistry>,
        driverStorage: UnsafeMutableBufferPointer<DriverDescriptor>
    ) {
        self.registry = registry
        drivers = driverStorage
    }

    @discardableResult
    public mutating func add(_ driver: DriverDescriptor) -> Bool {
        guard !busy, driverCount < drivers.count,
              driverCount < Self.maximumDriverCount,
              driver.match != .none
        else { return false }
        drivers.baseAddress!.advanced(by: driverCount).initialize(to: driver)
        driverCount += 1
        return true
    }

    public func driverName(at index: Int) -> StaticString? {
        index >= 0 && index < driverCount ? drivers[index].name : nil
    }

    /// Probes every unclaimed device, repeating while progress unblocks
    /// dependencies. Devices whose dependencies never arrive stay deferred.
    @discardableResult
    public mutating func bindAll() -> BindReport {
        var report = BindReport()
        guard !busy else { return report }
        busy = true
        defer { busy = false }

        var progressed = true
        while progressed {
            progressed = false
            var stage = DriverStage.core.rawValue
            while stage <= DriverStage.peripheral.rawValue {
                var slot = 0
                while slot < registry.pointee.capacity {
                    defer { slot += 1 }
                    guard let record = registry.pointee.slotRecord(slot),
                          record.state == .discovered
                            || (record.state == .deferred && record.driverIndex < 0)
                    else { continue }
                    if bind(slot: slot, descriptor: record.descriptor, stage: stage) {
                        progressed = true
                    }
                }
                stage += 1
            }
        }

        var slot = 0
        while slot < registry.pointee.capacity {
            switch registry.pointee.slotRecord(slot)?.state {
            case .bound?, .suspended?: report.bound += 1
            case .deferred?: report.deferred += 1
            case .failed?, .quarantined?: report.failed += 1
            case .discovered?, .declined?, .probing?: report.unbound += 1
            case nil: break
            }
            slot += 1
        }
        return report
    }

    private func instances(of driver: Int) -> Int {
        var total = 0
        var slot = 0
        while slot < registry.pointee.capacity {
            if let record = registry.pointee.slotRecord(slot), record.driverIndex == driver {
                switch record.state {
                case .bound, .suspended, .deferred, .probing, .quarantined: total += 1
                default: break
                }
            }
            slot += 1
        }
        return total
    }

    private func dependenciesReady(_ dependencies: DeviceClassSet) -> Bool {
        var bits = dependencies.bits
        while bits != 0 {
            let bit = bits.trailingZeroBitCount
            bits &= bits - 1
            guard let deviceClass = DeviceClass(rawValue: UInt8(bit)),
                  registry.pointee.find(deviceClass, state: .bound) != nil
            else { return false }
        }
        return true
    }

    private func bind(slot: Int, descriptor: DeviceDescriptor, stage: UInt8) -> Bool {
        guard let handle = registry.pointee.handle(atSlot: slot) else { return false }
        if descriptor.parent.isValid, registry.pointee.state(descriptor.parent) != .bound {
            registry.pointee.update(slot, state: .deferred, driverIndex: -1)
            return false
        }
        var tried: UInt64 = 0
        var declined = false
        while true {
            var best = -1
            var bestScore = -1
            var index = 0
            while index < driverCount {
                if tried & (UInt64(1) << UInt64(index)) == 0,
                   let score = drivers[index].score(for: descriptor), score > bestScore {
                    let limit = Int(drivers[index].maximumInstances)
                    if limit == 0 || instances(of: index) < limit {
                        best = index
                        bestScore = score
                    }
                }
                index += 1
            }
            guard best >= 0 else {
                registry.pointee.update(
                    slot,
                    state: declined ? .declined : .discovered,
                    driverIndex: -1
                )
                return false
            }
            let driver = drivers[best]
            // A device binds in the stage of its preferred driver.
            if !declined && driver.stage.rawValue > stage { return false }
            guard dependenciesReady(driver.dependencies) else {
                registry.pointee.update(slot, state: .deferred, driverIndex: -1)
                return false
            }
            registry.pointee.update(slot, state: .probing, driverIndex: best)
            let raw = driver.hooks.probe(driver.hooks.context, handle.rawValue)
            switch ProbeResult(rawValue: raw) ?? .quarantined {
            case .bound:
                registry.pointee.update(slot, state: .bound, driverIndex: best)
                return true
            case .declined:
                tried |= UInt64(1) << UInt64(best)
                declined = true
            case .retryLater:
                registry.pointee.update(slot, state: .deferred, driverIndex: -1)
                return false
            case .pending:
                registry.pointee.update(slot, state: .deferred, driverIndex: best)
                return false
            case .failed:
                registry.pointee.update(slot, state: .failed, driverIndex: best)
                return false
            case .quarantined:
                registry.pointee.update(slot, state: .quarantined, driverIndex: best)
                return false
            }
        }
    }

    private func call(_ hook: DriverHook?, _ driver: DriverDescriptor, _ handle: DeviceHandle) -> DriverStatus {
        guard let hook else { return .unsupported }
        return DriverStatus(rawValue: UInt8(truncatingIfNeeded: hook(driver.hooks.context, handle.rawValue)))
            ?? .fault
    }

    /// Unbinds one leaf device. The device returns to `declined` so the next
    /// binding pass does not immediately reclaim it.
    public mutating func unbind(_ handle: DeviceHandle) -> DriverStatus {
        guard !busy else { return .busy }
        guard let record = registry.pointee.record(handle) else { return .invalidArgument }
        guard record.state == .bound, record.driverIndex >= 0 else { return .notReady }
        var slot = 0
        while slot < registry.pointee.capacity {
            if let child = registry.pointee.slotRecord(slot),
               child.descriptor.parent == handle, child.driverIndex >= 0 {
                return .busy
            }
            slot += 1
        }
        busy = true
        defer { busy = false }
        let driver = drivers[record.driverIndex]
        let status = call(driver.hooks.remove, driver, handle)
        switch status {
        case .success:
            registry.pointee.update(handle.slot, state: .declined, driverIndex: -1)
        case .unsupported, .busy, .denied, .notReady, .invalidArgument, .exhausted:
            break
        case .timedOut, .fault:
            registry.pointee.update(handle.slot, state: .quarantined, driverIndex: record.driverIndex)
        }
        return status
    }

    /// Suspends bound devices newest first. Any refusal resumes the devices
    /// already suspended and returns that refusal.
    public mutating func suspendAll() -> DriverStatus {
        guard !busy else { return .busy }
        busy = true
        defer { busy = false }
        var ceiling = UInt32.max
        while let slot = newestBound(before: ceiling) {
            let record = registry.pointee.slotRecord(slot)!
            ceiling = record.bindOrder
            let driver = drivers[record.driverIndex]
            if driver.hooks.suspend == nil && driver.ignoresSuspend { continue }
            let handle = registry.pointee.handle(atSlot: slot)!
            let status = driver.hooks.resume == nil
                ? DriverStatus.unsupported
                : call(driver.hooks.suspend, driver, handle)
            guard status == .success else {
                _ = resumeLocked()
                return status
            }
            registry.pointee.update(slot, state: .suspended, driverIndex: record.driverIndex)
        }
        return .success
    }

    /// Resumes suspended devices oldest first. A device that fails to resume
    /// is quarantined and the remaining devices are still resumed.
    public mutating func resumeAll() -> DriverStatus {
        guard !busy else { return .busy }
        busy = true
        defer { busy = false }
        return resumeLocked()
    }

    private func resumeLocked() -> DriverStatus {
        var result = DriverStatus.success
        while true {
            var chosen = -1
            var order = UInt32.max
            var slot = 0
            while slot < registry.pointee.capacity {
                if let record = registry.pointee.slotRecord(slot),
                   record.state == .suspended, record.bindOrder < order {
                    chosen = slot
                    order = record.bindOrder
                }
                slot += 1
            }
            guard chosen >= 0, let record = registry.pointee.slotRecord(chosen),
                  let handle = registry.pointee.handle(atSlot: chosen)
            else { return result }
            let driver = drivers[record.driverIndex]
            let status = call(driver.hooks.resume, driver, handle)
            registry.pointee.update(
                chosen,
                state: status == .success ? .bound : .quarantined,
                driverIndex: record.driverIndex
            )
            if status != .success && result == .success { result = status }
        }
    }

    private func newestBound(before ceiling: UInt32) -> Int? {
        var chosen: Int?
        var order: UInt32 = 0
        var slot = 0
        while slot < registry.pointee.capacity {
            if let record = registry.pointee.slotRecord(slot), record.state == .bound,
               record.bindOrder < ceiling, record.bindOrder > order {
                chosen = slot
                order = record.bindOrder
            }
            slot += 1
        }
        return chosen
    }
}
