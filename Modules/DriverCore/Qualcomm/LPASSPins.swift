public enum LPASSBias: UInt8 { case none = 0, down, hold, up }

public struct LPASSPinConfig {
    public var pin: UInt8
    /// Multiplexer slot on this pin; 0 is plain GPIO.
    public var function: UInt8
    public var bias: LPASSBias
    public var milliamps: UInt8
    public var slew: UInt8?
    /// Nil leaves the output driver off.
    public var output: Bool?

    public init(_ pin: UInt8, function: UInt8, bias: LPASSBias = .none, milliamps: UInt8 = 2,
                slew: UInt8? = nil, output: Bool? = nil) {
        self.pin = pin; self.function = function; self.bias = bias
        self.milliamps = milliamps; self.slew = slew; self.output = output
    }
}

/// Pin groups of the sm8650-compatible layout Glymur uses.
public enum LPASSPinGroup: UInt8 { case txBus, rxBus, speakerBus, speakerBus2, microphones01, microphones23, microphones45 }

/// Low-power island pin controller of the audio subsystem. Its registers
/// are reachable only while the subsystem votes are held.
public struct LPASSPins<R: RegisterAccess, P: DeviceResources>: GPIOController, PinController {
    public var registers: R
    public var resources: P
    public let lineCount: UInt32
    public private(set) var powered = false
    public private(set) var lastError = DriverStatus.success
    let reserved: UInt32

    public init?(registers: R, resources: P, pins: UInt32 = 23, reserved: UInt32 = 0) {
        guard pins > 0, pins <= 32, registers.apertureByteCount >= UInt64(pins) * 0x1000 else { return nil }
        self.registers = registers; self.resources = resources; lineCount = pins; self.reserved = reserved
    }

    public mutating func start() -> DriverStatus {
        if powered { return .success }
        var s = resources.setClock("core", on: true)
        if s == .success {
            s = resources.setClock("audio", on: true)
            if s != .success { _ = resources.setClock("core", on: false) }
        }
        lastError = s
        powered = s == .success
        return s
    }

    public mutating func stop() {
        guard powered else { return }
        powered = false
        _ = resources.setClock("audio", on: false)
        _ = resources.setClock("core", on: false)
    }

    func check(_ p: UInt32) -> DriverStatus {
        guard p < lineCount else { return .invalidArgument }
        guard reserved & (1 << p) == 0 else { return .denied }
        return powered ? .success : .notReady
    }

    func base(_ p: UInt32) -> UInt64 { UInt64(p) * 0x1000 }

    static func drive(_ ma: UInt8) -> UInt32? { ma >= 2 && ma <= 16 && ma % 2 == 0 ? UInt32(ma / 2 - 1) << 6 : nil }

    /// Pins 0-5, 10, 11, 14-16, 19 and 20 have a slew field.
    static func hasSlew(_ p: UInt32) -> Bool { p < 32 && 0x19_cc3f & (1 << p) != 0 }

    public mutating func apply(_ c: LPASSPinConfig) -> DriverStatus {
        let p = UInt32(c.pin)
        let s = check(p)
        guard s == .success else { return s }
        guard c.function < 16, (c.slew ?? 0) < 4, let d = Self.drive(c.milliamps) else { return .invalidArgument }
        let b = base(p)
        var v = registers.read32(b) & ~0x3ff
        v |= UInt32(c.bias.rawValue) | UInt32(c.function) << 2 | d
        if let slew = c.slew, Self.hasSlew(p) { v = (v & ~0x1800) | UInt32(slew) << 11 }
        if let high = c.output {
            registers.write32(high ? 2 : 0, b + 4)
            v |= 0x200
        }
        registers.write32(v, b)
        return .success
    }

    public mutating func apply(_ g: LPASSPinGroup) -> DriverStatus {
        func bus(_ p: UInt8, _ f: UInt8, clock: Bool) -> LPASSPinConfig {
            LPASSPinConfig(p, function: f, bias: clock ? .none : .hold, milliamps: 2, slew: 1)
        }
        func mic(_ p: UInt8, clock: Bool) -> LPASSPinConfig {
            LPASSPinConfig(p, function: 1, milliamps: 8, output: clock ? true : nil)
        }
        let a: LPASSPinConfig, b: LPASSPinConfig
        var extra: LPASSPinConfig?
        switch g {
        case .txBus: a = bus(0, 1, clock: true); b = bus(1, 1, clock: false); extra = bus(2, 1, clock: false)
        case .rxBus: a = bus(3, 1, clock: true); b = bus(4, 1, clock: false); extra = bus(5, 1, clock: false)
        case .speakerBus: a = bus(10, 2, clock: true); b = bus(11, 2, clock: false)
        case .speakerBus2: a = bus(15, 2, clock: true); b = bus(16, 2, clock: false)
        case .microphones01: a = mic(6, clock: true); b = mic(7, clock: false)
        case .microphones23: a = mic(8, clock: true); b = mic(9, clock: false)
        case .microphones45: a = mic(17, clock: true); b = mic(18, clock: false)
        }
        var s = apply(a)
        if s == .success { s = apply(b) }
        if s == .success, let e = extra { s = apply(e) }
        return s
    }

    // MARK: PinController

    public mutating func selectFunction(pin: UInt32, function: UInt32) -> DriverStatus {
        let s = check(pin)
        guard s == .success else { return s }
        guard function < 16 else { return .invalidArgument }
        registers.modify32(base(pin), clear: 0x3c, set: function << 2)
        return .success
    }

    public mutating func setDriveStrength(pin: UInt32, milliamps: UInt8) -> DriverStatus {
        let s = check(pin)
        guard s == .success else { return s }
        guard let d = Self.drive(milliamps) else { return .invalidArgument }
        registers.modify32(base(pin), clear: 0x1c0, set: d)
        return .success
    }

    // MARK: GPIOController

    public mutating func configure(line: UInt32, direction: PinDirection, pull: PinPull) -> DriverStatus {
        let s = check(line)
        guard s == .success else { return s }
        let b = base(line)
        let bias: UInt32 = pull == .up ? 3 : pull == .down ? 1 : 0
        var v = (registers.read32(b) & ~0x23f) | bias
        if direction == .output {
            // Taking over a driven pin must not glitch it.
            if registers.read32(b) & 0x200 != 0 { registers.write32(registers.read32(b + 4) & 1 != 0 ? 2 : 0, b + 4) }
            v |= 0x200
        }
        registers.write32(v, b)
        return .success
    }

    public mutating func read(line: UInt32) -> Bool? {
        check(line) == .success ? registers.read32(base(line) + 4) & 1 != 0 : nil
    }

    /// Sets the level first and then turns the driver on.
    public mutating func write(line: UInt32, high: Bool) -> DriverStatus {
        let s = check(line)
        guard s == .success else { return s }
        registers.write32(high ? 2 : 0, base(line) + 4)
        registers.modify32(base(line), clear: 0x3c, set: 0x200)
        return .success
    }

    public mutating func configureInterrupt(line: UInt32, trigger: InterruptTrigger, enabled: Bool) -> DriverStatus {
        .unsupported
    }
}
