public enum DeviceState: UInt8, Equatable {
    /// Discovered; no driver has claimed it.
    case discovered
    /// A matching driver is waiting for a dependency.
    case deferred
    case probing
    case bound
    case suspended
    /// The matching driver declined this instance.
    case declined
    case failed
    /// Hardware may still own memory. The slot can never be reused.
    case quarantined

    public var label: StaticString {
        switch self {
        case .discovered: return "discovered"
        case .deferred: return "deferred"
        case .probing: return "probing"
        case .bound: return "bound"
        case .suspended: return "suspended"
        case .declined: return "declined"
        case .failed: return "failed"
        case .quarantined: return "quarantined"
        }
    }
}

public struct DeviceRecord {
    public internal(set) var descriptor: DeviceDescriptor
    public internal(set) var state: DeviceState
    /// Index of the owning driver, or -1.
    public internal(set) var driverIndex: Int
    public internal(set) var bindOrder: UInt32
    var generation: UInt32
    var occupied: Bool
}

/// Fixed-capacity device table over caller-owned storage. Callers serialize
/// mutation; the table itself performs no locking.
public struct DeviceRegistry {
    private let records: UnsafeMutableBufferPointer<DeviceRecord>
    public private(set) var count = 0
    public private(set) var rejectedCount = 0
    var nextBindOrder: UInt32 = 1

    public init(storage: UnsafeMutableBufferPointer<DeviceRecord>) {
        records = storage
        let empty = DeviceRecord(
            descriptor: DeviceDescriptor(identity: DeviceIdentity(bus: .deviceTree)),
            state: .discovered,
            driverIndex: -1,
            bindOrder: 0,
            generation: 0,
            occupied: false
        )
        var index = 0
        while index < storage.count {
            storage.baseAddress!.advanced(by: index).initialize(to: empty)
            index += 1
        }
    }

    public var capacity: Int { records.count }

    /// Registers one device. A second registration of the same identity at
    /// the same location, or an overlapping primary register range, fails.
    @discardableResult
    public mutating func register(_ descriptor: DeviceDescriptor) -> DeviceHandle? {
        if descriptor.registers.length != 0 && !descriptor.registers.isValid {
            rejectedCount += 1
            return nil
        }
        if descriptor.parent.isValid && record(descriptor.parent) == nil {
            rejectedCount += 1
            return nil
        }
        var free = -1
        var index = 0
        while index < records.count {
            let existing = records[index]
            if existing.occupied {
                let other = existing.descriptor
                if other.identity == descriptor.identity
                    && other.location == descriptor.location
                    && other.parent == descriptor.parent
                    && other.registers == descriptor.registers {
                    rejectedCount += 1
                    return nil
                }
                if other.registers.overlaps(descriptor.registers) {
                    rejectedCount += 1
                    return nil
                }
            } else if free < 0 && existing.generation != UInt32.max {
                free = index
            }
            index += 1
        }
        guard free >= 0 else {
            rejectedCount += 1
            return nil
        }
        let generation = records[free].generation + 1
        records[free] = DeviceRecord(
            descriptor: descriptor,
            state: .discovered,
            driverIndex: -1,
            bindOrder: 0,
            generation: generation,
            occupied: true
        )
        count += 1
        return DeviceHandle(slot: free, generation: generation)
    }

    /// Removes an unowned leaf device. Bound and quarantined devices stay,
    /// as do devices whose driver is still finishing an asynchronous probe.
    public mutating func unregister(_ handle: DeviceHandle) -> DriverStatus {
        guard let existing = record(handle) else { return .invalidArgument }
        switch existing.state {
        case .discovered, .declined, .failed: break
        case .deferred: if existing.driverIndex >= 0 { return .busy }
        case .probing, .bound, .suspended: return .busy
        case .quarantined: return .denied
        }
        var index = 0
        while index < records.count {
            if records[index].occupied && records[index].descriptor.parent == handle {
                return .busy
            }
            index += 1
        }
        records[handle.slot].occupied = false
        count -= 1
        return .success
    }

    public func record(_ handle: DeviceHandle) -> DeviceRecord? {
        guard handle.isValid, handle.slot < records.count else { return nil }
        let existing = records[handle.slot]
        guard existing.occupied, existing.generation == handle.generation else {
            return nil
        }
        return existing
    }

    public func descriptor(_ handle: DeviceHandle) -> DeviceDescriptor? {
        record(handle)?.descriptor
    }

    public func state(_ handle: DeviceHandle) -> DeviceState? {
        record(handle)?.state
    }

    public func handle(atSlot slot: Int) -> DeviceHandle? {
        guard slot >= 0, slot < records.count, records[slot].occupied else { return nil }
        return DeviceHandle(slot: slot, generation: records[slot].generation)
    }

    /// Returns the `ordinal`-th device of a class in slot order.
    public func find(
        _ deviceClass: DeviceClass,
        ordinal: Int = 0,
        state: DeviceState? = nil
    ) -> DeviceHandle? {
        var remaining = ordinal
        var index = 0
        while index < records.count {
            if records[index].occupied,
               records[index].descriptor.deviceClass == deviceClass,
               state == nil || records[index].state == state {
                if remaining == 0 { return handle(atSlot: index) }
                remaining -= 1
            }
            index += 1
        }
        return nil
    }

    public func count(in state: DeviceState) -> Int {
        var total = 0
        var index = 0
        while index < records.count {
            if records[index].occupied && records[index].state == state { total += 1 }
            index += 1
        }
        return total
    }

    func slotRecord(_ slot: Int) -> DeviceRecord? {
        records[slot].occupied ? records[slot] : nil
    }

    mutating func update(_ slot: Int, state: DeviceState, driverIndex: Int) {
        records[slot].state = state
        records[slot].driverIndex = driverIndex
        if state == .bound && records[slot].bindOrder == 0 {
            records[slot].bindOrder = nextBindOrder
            nextBindOrder &+= 1
        } else if state != .bound && state != .suspended {
            records[slot].bindOrder = 0
        }
    }

    /// Records that a bound device stopped working after probe.
    @discardableResult
    public mutating func reportFault(_ handle: DeviceHandle, quarantine: Bool) -> Bool {
        guard let existing = record(handle),
              existing.state == .bound || existing.state == .suspended
                || existing.state == .deferred
        else { return false }
        update(
            handle.slot,
            state: quarantine ? .quarantined : .failed,
            driverIndex: existing.driverIndex
        )
        return true
    }

    /// Completes a probe that the driver had deferred to later work.
    @discardableResult
    public mutating func completeDeferredProbe(_ handle: DeviceHandle) -> Bool {
        guard let existing = record(handle), existing.state == .deferred,
              existing.driverIndex >= 0
        else { return false }
        update(handle.slot, state: .bound, driverIndex: existing.driverIndex)
        return true
    }
}
