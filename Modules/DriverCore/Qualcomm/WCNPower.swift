/// One of the two radios behind a WCN7850 power management unit.
public enum WCNFunction: UInt8 { case wifi = 0, bluetooth = 1 }

/// Power sequencing for the WCN7850 module ("qcom,wcn7850-pmu"). Both
/// radios share the supplies and each has its own enable pin. Wi-Fi must be
/// powered here before the PCIe link is trained.
public struct WCNPowerSequencer<R: DeviceResources, C: DriverClock> {
    public enum Step: UInt8 { case idle, pins, supply, clock, enable, settle, on, disable }

    public var resources: R
    public var clock: C
    public private(set) var step = Step.idle
    public private(set) var status = DriverStatus.success
    /// Index of the supply that failed, in device tree order.
    public private(set) var failedSupply: Int = -1
    /// Time between raising an enable pin and using that radio.
    public var settleMicroseconds: UInt64 = 100_000
    /// Minimum time an enable pin stays low before it is raised again.
    public var holdOffMicroseconds: UInt64 = 50_000

    var supplies = BitSet64()
    var clocked = false
    var prepared = false
    var enabled = BitSet64()
    var lowered = (UInt64(0), UInt64(0))
    var held = BitSet64()

    public init(resources: R, clock: C) { self.resources = resources; self.clock = clock }

    static var supplyCount: Int { 7 }
    static func supply(_ i: Int) -> StaticString {
        switch i {
        case 0: return "vdd"
        case 1: return "vddio"
        case 2: return "vddio1p2"
        case 3: return "vddaon"
        case 4: return "vdddig"
        case 5: return "vddrfa1p2"
        default: return "vddrfa1p8"
        }
    }
    static func pin(_ f: WCNFunction) -> StaticString { f == .wifi ? "wlan-enable" : "bt-enable" }

    public func isOn(_ f: WCNFunction) -> Bool { enabled.contains(Int(f.rawValue)) }

    func ticks(_ us: UInt64) -> UInt64 { us * (clock.ticksPerSecond / 1000) / 1000 }

    mutating func fail(_ s: DriverStatus) -> DriverStatus {
        let at = step
        if enabled.isEmpty { _ = dropShared() }
        step = at; status = s
        return s
    }

    mutating func lower(_ f: WCNFunction) -> DriverStatus {
        let s = resources.setPin(Self.pin(f), active: false)
        // A pin that is not described is strapped on.
        guard s == .success || s == .unsupported else { return s }
        let now = clock.now()
        if f == .wifi { lowered.0 = now } else { lowered.1 = now }
        if s == .success { held.insert(Int(f.rawValue)) }
        return .success
    }

    mutating func raiseShared() -> DriverStatus {
        if !prepared {
            step = .pins
            var s = resources.selectPins("default")
            if s != .success && s != .unsupported { return s }
            // Start from a known state even when firmware left a radio on.
            s = lower(.wifi)
            if s == .success { s = lower(.bluetooth) }
            if s != .success { return s }
            prepared = true
        }
        step = .supply
        var i = 0
        while i < Self.supplyCount {
            if !supplies.contains(i) {
                let s = resources.setSupply(Self.supply(i), on: true)
                if s == .success { supplies.insert(i) }
                // Only vddio1p2 is optional in the binding.
                else if !(i == 2 && s == .unsupported) { failedSupply = i; return s }
            }
            i += 1
        }
        step = .clock
        if !clocked {
            let s = resources.setClock("", on: true)
            if s == .success { clocked = true } else if s != .unsupported { return s }
        }
        return .success
    }

    mutating func dropShared() -> DriverStatus {
        var worst = DriverStatus.success
        if clocked {
            let s = resources.setClock("", on: false)
            if s == .success { clocked = false } else { worst = s }
        }
        var i = Self.supplyCount - 1
        while i >= 0 {
            if supplies.contains(i) {
                let s = resources.setSupply(Self.supply(i), on: false)
                if s == .success { supplies.remove(i) } else if worst == .success { worst = s; failedSupply = i }
            }
            i -= 1
        }
        return worst
    }

    public mutating func set(_ f: WCNFunction, on: Bool) -> DriverStatus {
        failedSupply = -1; status = .success
        let bit = Int(f.rawValue)
        if !on {
            step = .disable
            if enabled.contains(bit) {
                let s = lower(f)
                guard s == .success else { status = s; return s }
                enabled.remove(bit)
            }
            if enabled.isEmpty { status = dropShared() }
            if status == .success { step = .idle }
            return status
        }
        if enabled.contains(bit) { return .success }
        var s = raiseShared()
        guard s == .success else { return fail(s) }
        step = .enable
        if held.contains(bit) {
            let since = clock.now() &- (f == .wifi ? lowered.0 : lowered.1), need = ticks(holdOffMicroseconds)
            if since < need && clock.ticksPerSecond >= 1000 {
                clock.delay(microseconds: (need - since) * 1000 / (clock.ticksPerSecond / 1000) + 1)
            }
        }
        s = resources.setPin(Self.pin(f), active: true)
        guard s == .success || s == .unsupported else { return fail(s) }
        enabled.insert(bit); held.remove(bit)
        step = .settle
        clock.delay(microseconds: settleMicroseconds)
        step = .on
        return .success
    }
}

/// Presents one radio's share of a sequencer as the resources of that
/// radio's own device tree node. Every supply named there is an output of
/// the module's PMU, so the radio is powered while any of them is on.
public struct WCNFunctionResources<R: DeviceResources, C: DriverClock>: DeviceResources {
    public let sequencer: UnsafeMutablePointer<WCNPowerSequencer<R, C>>
    public let function: WCNFunction
    var held = BitSet64()

    public init(_ sequencer: UnsafeMutablePointer<WCNPowerSequencer<R, C>>, _ function: WCNFunction) {
        self.sequencer = sequencer; self.function = function
    }

    func index(_ name: StaticString) -> Int? {
        let n = Bytes.view(name)
        func is_(_ t: StaticString) -> Bool { Bytes.equal(n, t) }
        if n.count == 0 || is_("vddaon") { return 0 }
        if is_("vddwlcx") { return 1 }
        if is_("vddwlmx") { return 2 }
        if is_("vddrfacmn") { return 3 }
        if is_("vddrfa0p8") { return 4 }
        if is_("vddrfa1p2") { return 5 }
        if is_("vddrfa1p8") { return 6 }
        guard function == .wifi else { return nil }
        if is_("vddpcie0p9") { return 7 }
        if is_("vddpcie1p8") { return 8 }
        return nil
    }

    public mutating func setSupply(_ name: StaticString, on: Bool) -> DriverStatus {
        guard let i = index(name) else { return .unsupported }
        var next = held
        if on { next.insert(i) } else { next.remove(i) }
        if next.isEmpty != held.isEmpty {
            let s = sequencer.pointee.set(function, on: on)
            guard s == .success else { return s }
        }
        held = next
        return .success
    }

    public func setClock(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus { .unsupported }
    public func setClockRate(_ name: StaticString, hertz: UInt64) -> UInt64? { nil }
    public func setReset(_ name: StaticString, asserted: Bool) -> DriverStatus { .unsupported }
    public func setSupplyVoltage(_ name: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        index(name) == nil ? .unsupported : .success
    }
    public func setPowerDomain(_ name: StaticString, on: Bool) -> DriverStatus { .unsupported }
    public func setPin(_ name: StaticString, active: Bool) -> DriverStatus { .unsupported }
    public func pin(_ name: StaticString) -> Bool? { nil }
    public func selectPins(_ state: StaticString) -> DriverStatus { .unsupported }
}
