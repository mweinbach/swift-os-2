/// Returns nonzero when the interrupt belonged to this handler.
public typealias IRQHandler = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> UInt32

/// A controller that masks and unmasks numbered lines.
public protocol IRQChip {
    mutating func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus
    mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus
}

public struct IRQAction {
    public var line: UInt32
    public var owner: UInt16
    public var shared: Bool
    public var handler: IRQHandler
    public var context: UnsafeMutableRawPointer?
    public var count: UInt64 = 0
}

public struct IRQLineState {
    public var line: UInt32
    public var trigger: InterruptTrigger
    public var masked = false
    public var stormy = false
    public var unhandledRun: UInt32 = 0
}

/// Handler table for one interrupt controller. A line that keeps firing
/// with nobody claiming it is masked, so one stray device cannot hang boot.
public struct IRQDispatcher<Chip: IRQChip> {
    public var chip: Chip
    public private(set) var actions: FixedList<IRQAction>
    public private(set) var lines: FixedList<IRQLineState>
    public var stormLimit: UInt32 = 1000
    public private(set) var spurious: UInt64 = 0

    public init(chip: Chip, actions: UnsafeMutableBufferPointer<IRQAction>, lines: UnsafeMutableBufferPointer<IRQLineState>) {
        self.chip = chip
        self.actions = FixedList(actions)
        self.lines = FixedList(lines)
    }

    private func lineIndex(_ line: UInt32) -> Int? { lines.firstIndex { $0.line == line } }

    public func state(_ line: UInt32) -> IRQLineState? { lineIndex(line).map { lines[$0] } }

    public mutating func request(
        line: UInt32, trigger: InterruptTrigger, owner: UInt16, shared: Bool = false,
        context: UnsafeMutableRawPointer? = nil, handler: IRQHandler
    ) -> DriverStatus {
        guard !actions.isFull else { return .exhausted }
        let action = IRQAction(line: line, owner: owner, shared: shared, handler: handler, context: context)
        if let l = lineIndex(line) {
            guard shared, lines[l].trigger == trigger else { return .busy }
            var i = 0
            while i < actions.count {
                if actions[i].line == line && (!actions[i].shared || actions[i].owner == owner) { return .busy }
                i += 1
            }
            actions.append(action)
            return .success
        }
        guard !lines.isFull else { return .exhausted }
        var status = chip.configure(line: line, trigger: trigger)
        guard status == .success else { return status }
        actions.append(action)
        lines.append(IRQLineState(line: line, trigger: trigger))
        status = chip.setMasked(line: line, false)
        if status != .success {
            actions.remove(at: actions.count - 1)
            lines.remove(at: lines.count - 1)
        }
        return status
    }

    public mutating func release(line: UInt32, owner: UInt16) -> DriverStatus {
        guard let a = actions.firstIndex({ $0.line == line && $0.owner == owner }),
              let l = lineIndex(line) else { return .invalidArgument }
        actions.remove(at: a)
        if actions.firstIndex({ $0.line == line }) != nil { return .success }
        lines.remove(at: l)
        return chip.setMasked(line: line, true)
    }

    public mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        guard let l = lineIndex(line) else { return .invalidArgument }
        let status = chip.setMasked(line: line, masked)
        if status == .success {
            lines[l].masked = masked
            if !masked { lines[l].stormy = false; lines[l].unhandledRun = 0 }
        }
        return status
    }

    /// Runs every handler on `line`. Handlers must not change the table.
    @discardableResult
    public mutating func dispatch(_ line: UInt32) -> Bool {
        guard let l = lineIndex(line) else { spurious &+= 1; return false }
        var handled = false
        var i = 0
        while i < actions.count {
            if actions[i].line == line && actions[i].handler(actions[i].context, line) != 0 {
                actions[i].count &+= 1
                handled = true
            }
            i += 1
        }
        if handled {
            lines[l].unhandledRun = 0
        } else {
            spurious &+= 1
            lines[l].unhandledRun &+= 1
            // A failed mask attempt is retried on the next stray interrupt.
            if lines[l].unhandledRun >= stormLimit && !(lines[l].stormy && lines[l].masked) {
                lines[l].stormy = true
                _ = setMasked(line: line, true)
            }
        }
        return handled
    }
}

/// A block of lines on a secondary controller that map one-to-one onto
/// lines of its parent, as on a wake-up controller in front of the GIC.
public struct IRQRangeMap: Equatable {
    public var controller: UInt32
    public var first: UInt32
    public var parentFirst: UInt32
    public var count: UInt32

    public init(controller: UInt32, first: UInt32, parentFirst: UInt32, count: UInt32) {
        self.controller = controller
        self.first = first
        self.parentFirst = parentFirst
        self.count = count
    }

    public func translate(_ line: UInt32) -> UInt32? {
        guard line >= first, line - first < count else { return nil }
        let (out, overflow) = parentFirst.addingReportingOverflow(line - first)
        return overflow ? nil : out
    }
}

public enum IRQHierarchy {
    /// Follows range maps up to a system interrupt.
    public static func resolve(_ route: InterruptRoute, through maps: UnsafeBufferPointer<IRQRangeMap>) -> InterruptRoute? {
        if route.domain == .system { return route }
        guard route.domain == .secondary else { return nil }
        var i = 0
        while i < maps.count {
            if maps[i].controller == route.controller, let line = maps[i].translate(route.number) {
                return InterruptRoute(domain: .system, number: line, trigger: route.trigger)
            }
            i += 1
        }
        return nil
    }
}

/// A controller whose lines share one parent interrupt.
public protocol CascadedIRQChip: IRQChip {
    /// Acknowledges and returns the next pending line.
    mutating func nextPending() -> UInt32?
}

public enum CascadedIRQ {
    /// Drains a bounded number of pending lines. Returns how many ran.
    @discardableResult
    public static func drain<Chip: CascadedIRQChip>(_ d: inout IRQDispatcher<Chip>, limit: Int = 64) -> Int {
        var n = 0
        while n < limit, let line = d.chip.nextPending() {
            d.dispatch(line)
            n += 1
        }
        return n
    }
}

public struct MSIMessage: Equatable {
    public var address: UInt64
    public var data: UInt32
    public init(address: UInt64, data: UInt32) { self.address = address; self.data = data }
}

public struct MSIAllocation: Equatable {
    public var device: UInt32
    public var firstEvent: UInt32
    public var firstLine: UInt32
    public var count: UInt32
}

/// Hands out message-signaled interrupt vectors from a fixed range.
public struct MSIAllocator {
    public let base: UInt32
    public let capacity: UInt32
    public let doorbell: UInt64
    public private(set) var allocations: FixedList<MSIAllocation>

    public init(base: UInt32, capacity: UInt32, doorbell: UInt64, storage: UnsafeMutableBufferPointer<MSIAllocation>) {
        self.base = base
        // Every line number must fit in 32 bits.
        let room = UInt64(UInt32.max) - UInt64(base) + 1
        self.capacity = UInt64(capacity) > room ? UInt32(room) : capacity
        self.doorbell = doorbell
        allocations = FixedList(storage)
    }

    public mutating func allocate(device: UInt32, count: UInt32) -> MSIAllocation? {
        guard count > 0, count <= capacity, !allocations.isFull,
              allocations.firstIndex({ $0.device == device }) == nil else { return nil }
        var offset: UInt64 = 0
        while offset + UInt64(count) <= UInt64(capacity) {
            var clash: UInt64? = nil
            var i = 0
            while i < allocations.count {
                let a = allocations[i]
                let start = UInt64(a.firstLine - base), end = start + UInt64(a.count)
                if offset < end && start < offset + UInt64(count) { clash = end; break }
                i += 1
            }
            guard let next = clash else {
                let a = MSIAllocation(device: device, firstEvent: 0, firstLine: base + UInt32(offset), count: count)
                allocations.append(a)
                return a
            }
            offset = next
        }
        return nil
    }

    public func message(_ a: MSIAllocation, _ index: UInt32) -> MSIMessage? {
        index < a.count ? MSIMessage(address: doorbell, data: a.firstEvent &+ index) : nil
    }

    public mutating func free(device: UInt32) -> Bool {
        guard let i = allocations.firstIndex({ $0.device == device }) else { return false }
        allocations.swapRemove(i)
        return true
    }
}
