public struct BatteryInfo: Equatable {
    /// Capacities are in milliwatt-hours unless `inMilliampHours`.
    public var designCapacity: UInt32 = 0
    public var fullCapacity: UInt32 = 0
    public var designMillivolts: UInt32 = 0
    public var cycles: UInt32 = 0
    public var inMilliampHours = false
    public init() {}

    public var healthPercent: UInt8 {
        designCapacity == 0 ? 0 : UInt8(min(100, UInt64(fullCapacity) * 100 / UInt64(designCapacity)))
    }
}

public struct BatteryReading: Equatable {
    public var remaining: UInt32 = 0
    /// Magnitude of the flow, in milliwatts or milliamps to match the info.
    public var rate: UInt32 = 0
    public var millivolts: UInt32 = 0
    public var milliC: Int32 = 0
    public var external = false
    public var charging = false
    public var discharging = false
    public var critical = false
    public init() {}

    public func percent(_ info: BatteryInfo) -> UInt8? {
        info.fullCapacity == 0 ? nil : UInt8(min(100, UInt64(remaining) * 100 / UInt64(info.fullCapacity)))
    }

    public func minutesLeft(_ info: BatteryInfo) -> UInt32? {
        guard rate > 0 else { return nil }
        let span: UInt32
        if discharging { span = remaining }
        else if charging { span = info.fullCapacity > remaining ? info.fullCapacity - remaining : 0 }
        else { return nil }
        return UInt32(min(UInt64(span) * 60 / UInt64(rate), 100_000))
    }

    public func status(_ info: BatteryInfo) -> PowerSupplyStatus {
        var amps = Int64(min(rate, 1_000_000))
        if !info.inMilliampHours { amps = millivolts > 0 ? amps * 1000 / Int64(millivolts) : 0 }
        return PowerSupplyStatus(externalPowerPresent: external, batteryPresent: info.fullCapacity > 0,
                                 charging: charging, chargePercent: percent(info) ?? 0, millivolts: millivolts,
                                 milliamps: Int32(discharging ? -amps : amps))
    }
}

public protocol BatteryDriver {
    mutating func info() -> BatteryInfo?
    mutating func reading() -> BatteryReading?
    /// Stops charging at `percent`. 100 removes the limit.
    mutating func setChargeLimit(percent: UInt8) -> DriverStatus
}

public enum BatteryAdvice: UInt8 { case normal, save, warn, hibernate, shutdown }

/// Turns battery readings into system policy, with hysteresis on the way up.
public struct BatteryPolicy {
    public var saveBelow: UInt8 = 20
    public var warnBelow: UInt8 = 10
    public var hibernateBelow: UInt8 = 5
    public var shutdownBelow: UInt8 = 2
    public private(set) var advice = BatteryAdvice.normal
    public init() {}

    public mutating func update(_ r: BatteryReading, _ info: BatteryInfo) -> BatteryAdvice {
        if r.external && !r.discharging { advice = .normal; return advice }
        guard let p = r.percent(info) else {
            if r.critical && advice.rawValue < BatteryAdvice.hibernate.rawValue { advice = .hibernate }
            return advice
        }
        let margin: UInt8 = advice == .normal ? 0 : 2
        func level(_ v: UInt8) -> BatteryAdvice {
            if v <= shutdownBelow { return .shutdown }
            if v <= hibernateBelow { return .hibernate }
            if v <= warnBelow { return .warn }
            return v <= saveBelow ? .save : .normal
        }
        var next = level(p)
        if next.rawValue < advice.rawValue { next = BatteryAdvice(rawValue: min(advice.rawValue, level(p >= margin ? p - margin : 0).rawValue))! }
        if r.critical && next.rawValue < BatteryAdvice.hibernate.rawValue { next = .hibernate }
        advice = next
        return next
    }
}

// MARK: - Runtime and system power

/// Idle-based runtime power for one device.
public struct RuntimePower {
    public private(set) var users = 0
    public private(set) var powered: Bool
    public private(set) var idleSince: UInt64 = 0
    public var idleDelay: UInt64

    public init(powered: Bool = false, idleDelay: UInt64) { self.powered = powered; self.idleDelay = idleDelay }

    public mutating func get(_ powerOn: () -> DriverStatus) -> DriverStatus {
        if !powered {
            let s = powerOn()
            guard s == .success else { return s }
            powered = true
        }
        users += 1
        return .success
    }

    public mutating func put(now: UInt64) {
        guard users > 0 else { return }
        users -= 1
        if users == 0 { idleSince = now }
    }

    public mutating func poll(now: UInt64, _ powerOff: () -> DriverStatus) -> Bool {
        guard powered, users == 0, now &- idleSince >= idleDelay else { return false }
        guard powerOff() == .success else { idleSince = now; return false }
        powered = false
        return true
    }
}

public protocol SuspendParticipant {
    mutating func suspend(_ device: Int) -> DriverStatus
    mutating func resume(_ device: Int) -> DriverStatus
}

/// Suspends devices consumers-first and resumes them suppliers-first.
public enum SystemSuspend {
    public static func suspend<P: SuspendParticipant>(_ g: DeviceGraph, _ p: inout P) -> DriverStatus {
        var i = g.order.count
        while i > 0 {
            i -= 1
            let s = p.suspend(g.startupDevice(i)!)
            if s != .success {
                return resume(g, &p, from: i + 1) == .success ? s : .fault
            }
        }
        return .success
    }

    @discardableResult
    public static func resume<P: SuspendParticipant>(_ g: DeviceGraph, _ p: inout P, from: Int = 0) -> DriverStatus {
        var out = DriverStatus.success
        var i = from
        while let d = g.startupDevice(i) {
            let s = p.resume(d)
            if s != .success && out == .success { out = s }
            i += 1
        }
        return out
    }
}

/// Regulator limits from firmware description. A request outside them is
/// refused before it reaches hardware.
public struct RegulatorLimits: Equatable {
    public var minimum: UInt32
    public var maximum: UInt32
    public var alwaysOn: Bool
    public init(minimum: UInt32, maximum: UInt32, alwaysOn: Bool = false) {
        self.minimum = minimum; self.maximum = maximum; self.alwaysOn = alwaysOn
    }

    /// The lowest voltage acceptable to both the consumer and the board.
    public func choose(_ lo: UInt32, _ hi: UInt32) -> UInt32? {
        let a = max(lo, minimum), b = min(hi, maximum)
        return a <= b ? a : nil
    }
}

/// A fixed regulator switched by a GPIO.
public struct FixedRegulator<GPIO: GPIOController>: RegulatorController {
    public var gpio: GPIO
    public let line: UInt32
    public let activeHigh: Bool
    public let limits: RegulatorLimits

    public init(gpio: GPIO, line: UInt32, activeHigh: Bool, microvolts: UInt32, alwaysOn: Bool) {
        self.gpio = gpio; self.line = line; self.activeHigh = activeHigh
        limits = RegulatorLimits(minimum: microvolts, maximum: microvolts, alwaysOn: alwaysOn)
    }

    public mutating func setEnabled(regulator: UInt32, _ enabled: Bool) -> DriverStatus {
        guard enabled || !limits.alwaysOn else { return .denied }
        let s = gpio.write(line: line, high: enabled == activeHigh)
        return s == .success ? gpio.configure(line: line, direction: .output, pull: .none) : s
    }
    public mutating func setVoltage(regulator: UInt32, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        limits.choose(minimumMicrovolts, maximumMicrovolts) != nil ? .success : .invalidArgument
    }
    public mutating func voltage(regulator: UInt32) -> UInt32? { limits.minimum }
}
