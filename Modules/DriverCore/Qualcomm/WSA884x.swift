/// Controller ports behind the four playback ports of one amplifier, taken
/// from the first entries of `qcom,port-mapping`.
public struct WSAPortMap: Equatable {
    public var dac: UInt8, compander: UInt8, boost: UInt8, protection: UInt8
    public init(_ dac: UInt8, _ compander: UInt8, _ boost: UInt8, _ protection: UInt8) {
        self.dac = dac; self.compander = compander; self.boost = boost; self.protection = protection
    }
    public static var first: WSAPortMap { WSAPortMap(1, 2, 3, 7) }
    public static var second: WSAPortMap { WSAPortMap(4, 5, 6, 7) }
    func port(_ i: Int) -> UInt8 { i == 0 ? dac : i == 1 ? compander : i == 2 ? boost : protection }
}

public enum WSAStep: UInt8 { case off, reset, supplies, released, identify, initialize, ready, linked, playing }

enum WSATables {
    /// Register in the upper bits, value in the low byte.
    static let setup: [49 of UInt32] = [
        0x300466, 0x300bd1, 0x30906a, 0x309124, 0x30a0f8, 0x30aae3, 0x30ba13, 0x3432e6, 0x345879, 0x345905,
        0x346111, 0x34730a, 0x347408, 0x3475f3, 0x347607, 0x347779, 0x34790b, 0x347b8a, 0x347c9b, 0x347d68,
        0x347ff0, 0x348020, 0x348183, 0x34827f, 0x34839d, 0x348482, 0x34858b, 0x34869b, 0x34873f, 0x34b070,
        0x34d067, 0x34e15b, 0x34e262, 0x34e36a, 0x34e472, 0x34e579, 0x34e67e, 0x34e784, 0x34e88b, 0x34e990,
        0x34ea9d, 0x34ebaa, 0x34ecb7, 0x34edc1, 0x34eed0, 0x34efec, 0x350500, 0x38a600, 0x38a820,
    ]
}

/// WSA8840/8845 speaker amplifier on SoundWire. Gains are in centibels and
/// move in 1.5 dB steps from -6 dB to +21 dB.
public struct WSA884x<M: SoundWireController, K: DriverClock, P: DeviceResources>: AudioCodec {
    public static var manufacturer: UInt16 { 0x0217 }
    public static var part: UInt16 { 0x0204 }
    public static var minimumGain: Int { -600 }
    public static var maximumGain: Int { 2100 }
    /// Without active speaker protection the output stays at or below 0 dB.
    public static var defaultGainLimit: Int { 0 }

    public let bus: SoundWireBus<M, K>
    public var clock: K
    public var resources: P
    public let unique: UInt8
    public let ports: WSAPortMap
    /// False for the second amplifier on a shared reset line.
    public let ownsReset: Bool
    public private(set) var step = WSAStep.off
    public private(set) var device: UInt8 = 0
    public private(set) var variant: UInt8 = 0
    public private(set) var lastError: UInt32 = 0
    public private(set) var gainLimit: Int
    public private(set) var gain: Int
    public private(set) var stream: UInt8?
    var ownsStream = false
    var generation: UInt32 = 0
    var resetPath: UInt8 = 0
    var supplies = 0
    var temperature: Int?

    public init(bus: SoundWireBus<M, K>, clock: K, resources: P, unique: UInt8, ports: WSAPortMap? = nil,
                ownsReset: Bool = true, gainLimit: Int = 0, gain: Int = -600) {
        self.bus = bus; self.clock = clock; self.resources = resources
        self.unique = unique & 0xf
        self.ports = ports ?? (unique & 1 == 0 ? .first : .second)
        self.ownsReset = ownsReset
        let limit = Self.quantize(gainLimit)
        self.gainLimit = limit
        self.gain = min(Self.quantize(gain), limit)
    }

    /// Rounds down to a step the hardware has.
    static func quantize(_ c: Int) -> Int {
        let v = max(minimumGain, min(maximumGain, c))
        return minimumGain + (v - minimumGain) / 150 * 150
    }
    /// Code 0 is +21 dB and code 18 is -6 dB.
    static func code(_ c: Int) -> UInt8 { UInt8((maximumGain - quantize(c)) / 150) }

    // MARK: Power

    mutating func drive(reset: Bool) -> DriverStatus {
        if resetPath == 0 {
            let s = resources.setPin("reset", active: reset)
            guard s == .unsupported else { return s }
            resetPath = 1
        }
        if resetPath == 1 {
            // Platforms may present a shared reset line as a reset control.
            let s = resources.setReset("", asserted: reset)
            guard s == .unsupported else { return s }
            resetPath = 2
        }
        return resources.setPin("powerdown", active: reset)
    }

    /// Holds the part in reset while its supplies come up, then releases
    /// it. Call before the bus enumerates.
    public mutating func powerUp() -> DriverStatus {
        guard step.rawValue < WSAStep.released.rawValue else { return .success }
        step = .reset
        var s: DriverStatus
        if ownsReset {
            s = drive(reset: true)
            guard s == .success else { return s }
        }
        step = .supplies
        s = resources.setSupply("vdd-io", on: true)
        guard s == .success else { return s }
        supplies = 1
        s = resources.setSupply("vdd-1p8", on: true)
        guard s == .success else { powerDown(); step = .supplies; return s }
        supplies = 2
        if ownsReset {
            clock.delay(microseconds: 5000)
            s = drive(reset: false)
            guard s == .success else { powerDown(); step = .reset; return s }
            clock.delay(microseconds: 5000)
        }
        step = .released
        return .success
    }

    public mutating func powerDown() {
        if step.rawValue >= WSAStep.ready.rawValue { _ = unlink() }
        if ownsReset { _ = drive(reset: true) }
        if supplies > 1 { _ = resources.setSupply("vdd-1p8", on: false) }
        if supplies > 0 { _ = resources.setSupply("vdd-io", on: false) }
        supplies = 0; device = 0; step = .off
    }

    // MARK: Setup

    var attached: Bool {
        guard device != 0, let d = bus.device(device) else { return false }
        return d.generation == generation
    }

    mutating func put(_ r: UInt32, _ v: UInt8) -> DriverStatus {
        let s = bus.write(device, r, v)
        if s != .success { lastError = r }
        return s
    }

    mutating func field(_ r: UInt32, _ mask: UInt8, _ v: UInt8) -> DriverStatus {
        let s = bus.update(device, r, mask: mask, v)
        if s != .success { lastError = r }
        return s
    }

    mutating func writeGain(enabled: Bool) -> DriverStatus {
        field(0x34b1, 0x3f, Self.code(min(gain, gainLimit)) << 1 | (enabled ? 1 : 0))
    }

    /// Finds the amplifier on the bus and loads its configuration.
    public mutating func attach() -> DriverStatus {
        guard step.rawValue >= WSAStep.released.rawValue, supplies == 2 else { return .notReady }
        if attached && step.rawValue >= WSAStep.ready.rawValue { return .success }
        if let st = stream, ownsStream { _ = bus.release(st) }
        stream = nil; ownsStream = false
        step = .identify
        guard let n = bus.find(manufacturer: Self.manufacturer, part: Self.part, unique: unique),
              let d = bus.device(n) else { device = 0; return .notReady }
        device = n; generation = d.generation
        guard let v = bus.read(n, 0x3880) else { lastError = 0x3880; return .fault }
        variant = v & 0xf
        step = .initialize
        // The reset value of the gain register is +18 dB, so lower it first.
        var s = field(0x3430, 1, 0)
        if s == .success { s = writeGain(enabled: false) }
        var i = 0
        while s == .success && i < 49 {
            let e = WSATables.setup[i]
            s = put(e >> 8, UInt8(truncatingIfNeeded: e)); i += 1
        }
        if s == .success { s = put(0x3504, variant == 0xc ? 0x2d : 0x1d) }
        if s == .success { s = field(0x3021, 0xe0, 1 << 5) }
        if s == .success { s = field(0x3020, 0xe0, 4 << 5) }
        if s == .success { s = field(0x34b9, 0x1f, 14) }
        if s == .success { s = field(0x34b0, 0xf7, 0xf0) }
        if s == .success { s = field(0x3091, 0xfc, ports.protection != 0 ? 0x54 : 0xd4) }
        if s == .success { s = field(0x41, 3, 3) }
        if s == .success { step = .ready }
        return s
    }

    // MARK: Stream

    /// Adds this amplifier's ports to a stream shared on the bus.
    public mutating func link(to st: UInt8) -> DriverStatus {
        let a = attach()
        guard a == .success else { return a }
        guard stream == nil else { return .busy }
        guard ports.dac != 0 else { return .invalidArgument }
        let masks: [4 of UInt8] = [1, 0xf, 3, 1]
        var i = 0
        while i < 4 {
            let p = ports.port(i)
            if p != 0 {
                let s = bus.add(SoundWireLink(device: device, port: UInt8(i + 1), controllerPort: p, channels: masks[i],
                                              kind: .simple, fixedWordLength: true), to: st)
                if s != .success { return s }
            }
            i += 1
        }
        stream = st; step = .linked
        return .success
    }

    public mutating func unlink() -> DriverStatus {
        guard let st = stream else { return .success }
        var s = mute()
        if ownsStream {
            let r = bus.release(st)
            if s == .success { s = r }
        }
        stream = nil; ownsStream = false
        step = .ready
        return s
    }

    mutating func mute() -> DriverStatus {
        guard step == .playing else { return .success }
        step = .linked
        guard attached else { return .notReady }
        var s = field(0x3430, 1, 0)
        let g = writeGain(enabled: false)
        let w = field(0x348b, 1, 0)
        if s == .success { s = g != .success ? g : w }
        return s
    }

    // MARK: AudioCodec

    /// The amplifier takes a PDM stream, so the PCM format only matters
    /// upstream. Standalone use opens a stream of its own.
    public mutating func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus {
        guard !capture else { return .unsupported }
        guard step != .playing else { return .busy }
        if stream != nil && !ownsStream { return attached ? .success : .notReady }
        _ = unlink()
        var s = attach()
        guard s == .success else { return s }
        guard let st = bus.createStream() else { return .exhausted }
        s = link(to: st)
        if s == .success { ownsStream = true; s = bus.prepare(st) }
        if s == .success { s = bus.enable(st) }
        if s != .success { _ = bus.release(st); stream = nil; ownsStream = false; step = .ready }
        return s
    }

    public mutating func setMuted(_ m: Bool, capture: Bool) -> DriverStatus {
        guard !capture else { return .unsupported }
        if m { return mute() }
        guard attached, let st = stream, bus.streamState(st) == .enabled else { return .notReady }
        if step == .playing { return .success }
        step = .playing
        var s = field(0x348b, 1, 1)
        if s == .success { s = writeGain(enabled: true) }
        if s == .success { s = field(0x3430, 1, 1) }
        if s != .success { _ = mute() }
        return s
    }

    /// The output stage has only a few steps and cannot reach silence, so
    /// volume control is left to the caller. `setLevel` trims the stage.
    public mutating func setGain(percent: UInt8, capture: Bool) -> DriverStatus { .unsupported }

    public func endpoint(_ i: Int) -> AudioEndpoint? {
        i == 0 ? AudioEndpoint(.speaker, capture: false, channels: 1, connected: attached) : nil
    }

    // MARK: Gain and health

    @discardableResult
    public mutating func setLevel(centibels c: Int) -> DriverStatus {
        gain = min(Self.quantize(c), gainLimit)
        return attached && step.rawValue >= WSAStep.ready.rawValue ? writeGain(enabled: step == .playing) : .success
    }

    /// Raises or lowers the ceiling. Values above 0 dB assume the board's
    /// speakers tolerate them.
    @discardableResult
    public mutating func setGainLimit(centibels c: Int) -> DriverStatus {
        gainLimit = Self.quantize(c)
        return setLevel(centibels: gain)
    }

    /// Die temperature in millidegrees Celsius. The sensor is read only
    /// while the output is off; otherwise the last reading is returned.
    public mutating func readTemperature() -> Int? {
        guard attached, step.rawValue >= WSAStep.ready.rawValue else { return nil }
        if step == .playing { return temperature }
        let n = device, b = bus
        func sample(_ r: UInt32) -> Int? {
            guard let hi = b.read(n, r), let lo = b.read(n, r + 1) else { return nil }
            return (Int(hi) << 8 | Int(lo)) >> 6
        }
        guard field(0x343d, 0xe7, 0xe7) == .success else { return nil }
        _ = field(0x3450, 1, 0)
        let now = sample(0x3452)
        _ = field(0x3450, 1, 1)
        let cold = sample(0x3881), hot = sample(0x3883)
        _ = field(0x343d, 0xe7, 0)
        guard let now, let cold, let hot, hot > cold else { return nil }
        let t = -10_000 + (now - cold) * 160_000 / (hot - cold)
        guard t >= -10_000, t <= 150_000 else { return nil }
        temperature = t
        return t
    }
}
