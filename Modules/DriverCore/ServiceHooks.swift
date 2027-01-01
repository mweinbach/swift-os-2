/// One bounded unit of polling work for a driver.
public typealias ServiceHook = @convention(c) () -> Void

/// Execution contexts in which a service hook may run.
public struct ServiceContext: Equatable {
    public var bits: UInt8
    public init(bits: UInt8) { self.bits = bits }

    /// The kernel's cooperative main loop.
    public static var cooperative: ServiceContext { ServiceContext(bits: 1) }
    /// The owning processor's timer interrupt. Only hooks safe in interrupt
    /// context may opt in.
    public static var timerInterrupt: ServiceContext { ServiceContext(bits: 2) }
    /// A foreground loop that services input itself.
    public static var background: ServiceContext { ServiceContext(bits: 4) }

    public func union(_ other: ServiceContext) -> ServiceContext {
        ServiceContext(bits: bits | other.bits)
    }

    public func intersects(_ other: ServiceContext) -> Bool {
        bits & other.bits != 0
    }
}

struct ServiceSlot {
    var hook: ServiceHook?
    var owner: UInt16 = 0
    var context: UInt8 = 0
}

/// Fixed table of polling hooks owned by one processor. Hooks run in
/// registration order. Registration and dispatch must be serialized by the
/// owner; a hook may remove itself during dispatch.
public struct ServiceHookTable {
    public static var capacity: Int { 8 }

    private var slots = (
        ServiceSlot(), ServiceSlot(), ServiceSlot(), ServiceSlot(),
        ServiceSlot(), ServiceSlot(), ServiceSlot(), ServiceSlot()
    )

    public init() {}

    private func slot(_ index: Int) -> ServiceSlot {
        switch index {
        case 0: return slots.0
        case 1: return slots.1
        case 2: return slots.2
        case 3: return slots.3
        case 4: return slots.4
        case 5: return slots.5
        case 6: return slots.6
        default: return slots.7
        }
    }

    private mutating func set(_ index: Int, _ value: ServiceSlot) {
        switch index {
        case 0: slots.0 = value
        case 1: slots.1 = value
        case 2: slots.2 = value
        case 3: slots.3 = value
        case 4: slots.4 = value
        case 5: slots.5 = value
        case 6: slots.6 = value
        default: slots.7 = value
        }
    }

    /// Installs or replaces the hook for `owner`.
    @discardableResult
    public mutating func install(
        _ hook: ServiceHook,
        owner: UInt16,
        in context: ServiceContext
    ) -> Bool {
        guard context.bits != 0 else { return false }
        var target = -1
        var index = 0
        while index < Self.capacity {
            let existing = slot(index)
            if existing.hook != nil && existing.owner == owner {
                target = index
                break
            }
            if existing.hook == nil && target < 0 { target = index }
            index += 1
        }
        guard target >= 0 else { return false }
        set(target, ServiceSlot(hook: hook, owner: owner, context: context.bits))
        return true
    }

    @discardableResult
    public mutating func remove(owner: UInt16) -> Bool {
        var index = 0
        while index < Self.capacity {
            let existing = slot(index)
            if existing.hook != nil && existing.owner == owner {
                set(index, ServiceSlot())
                return true
            }
            index += 1
        }
        return false
    }

    public func hasWork(in context: ServiceContext) -> Bool {
        var index = 0
        while index < Self.capacity {
            if slot(index).context & context.bits != 0 { return true }
            index += 1
        }
        return false
    }

    /// Returns the hook in `slot` when it participates in `context`. Owners
    /// that keep the table in global storage iterate with this accessor so a
    /// hook observes removals made by an earlier hook in the same pass.
    public func hook(atSlot index: Int, in context: ServiceContext) -> ServiceHook? {
        guard index >= 0, index < Self.capacity else { return nil }
        let existing = slot(index)
        return existing.context & context.bits != 0 ? existing.hook : nil
    }

    @discardableResult
    public func run(_ context: ServiceContext) -> Int {
        var ran = 0
        var index = 0
        while index < Self.capacity {
            if let hook = hook(atSlot: index, in: context) {
                hook()
                ran += 1
            }
            index += 1
        }
        return ran
    }
}
