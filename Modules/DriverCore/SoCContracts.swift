// Contracts for the shared resources inside a system on chip. Identifiers are
// opaque to consumers and come from firmware description (Device Tree cells,
// ACPI, or SCMI IDs).

// MARK: - Clocks, resets, power

public protocol ClockController {
    mutating func enable(clock: UInt32) -> DriverStatus
    mutating func disable(clock: UInt32) -> DriverStatus
    mutating func rate(clock: UInt32) -> UInt64?
    /// Returns the rate actually programmed.
    mutating func setRate(clock: UInt32, hertz: UInt64) -> UInt64?
}

public protocol ResetController {
    mutating func setReset(_ reset: UInt32, asserted: Bool) -> DriverStatus
    mutating func isAsserted(_ reset: UInt32) -> Bool?
}

public protocol PowerDomainController {
    mutating func setPowered(domain: UInt32, _ powered: Bool) -> DriverStatus
    mutating func isPowered(domain: UInt32) -> Bool?
    mutating func setPerformanceLevel(domain: UInt32, level: UInt32) -> DriverStatus
}

public extension PowerDomainController {
    mutating func setPerformanceLevel(domain: UInt32, level: UInt32) -> DriverStatus {
        .unsupported
    }
}

public protocol RegulatorController {
    mutating func setEnabled(regulator: UInt32, _ enabled: Bool) -> DriverStatus
    mutating func setVoltage(regulator: UInt32, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus
    mutating func voltage(regulator: UInt32) -> UInt32?
}

public protocol InterconnectController {
    /// Votes for bandwidth on one path, in kilobytes per second.
    mutating func vote(path: UInt32, averageKBps: UInt32, peakKBps: UInt32) -> DriverStatus
}

/// Reference counts for a resource shared by several consumers, such as a
/// clock or power domain. Hardware changes only on the 0<->1 transitions.
public struct SharedResourceCounter {
    private let counts: UnsafeMutableBufferPointer<UInt16>

    public init(storage: UnsafeMutableBufferPointer<UInt16>) {
        counts = storage
        var index = 0
        while index < storage.count {
            storage[index] = 0
            index += 1
        }
    }

    public func users(_ id: Int) -> Int {
        id >= 0 && id < counts.count ? Int(counts[id]) : 0
    }

    public func acquire(_ id: Int, enable: () -> DriverStatus) -> DriverStatus {
        guard id >= 0, id < counts.count else { return .invalidArgument }
        guard counts[id] < UInt16.max else { return .exhausted }
        if counts[id] == 0 {
            let status = enable()
            guard status == .success else { return status }
        }
        counts[id] += 1
        return .success
    }

    public func release(_ id: Int, disable: () -> DriverStatus) -> DriverStatus {
        guard id >= 0, id < counts.count, counts[id] > 0 else { return .invalidArgument }
        if counts[id] == 1 {
            let status = disable()
            guard status == .success else { return status }
        }
        counts[id] -= 1
        return .success
    }
}

/// One step in bringing a device's platform resources up.
public enum ResourceStep: Equatable {
    case regulator(UInt32)
    case powerDomain(UInt32)
    case clock(UInt32)
    case deassertReset(UInt32)
    case delayMicroseconds(UInt32)
}

public protocol ResourceStepExecutor {
    mutating func apply(_ step: ResourceStep) -> DriverStatus
    mutating func revert(_ step: ResourceStep) -> DriverStatus
}

/// Applies resource steps in order and unwinds them in reverse on failure.
public enum ResourceSequence {
    public static func bringUp<Executor: ResourceStepExecutor>(
        _ steps: UnsafeBufferPointer<ResourceStep>,
        using executor: inout Executor
    ) -> DriverStatus {
        var index = 0
        while index < steps.count {
            let status = executor.apply(steps[index])
            guard status == .success else {
                let unwound = tearDown(steps, count: index, using: &executor)
                return unwound == .success ? status : .fault
            }
            index += 1
        }
        return .success
    }

    /// Reverts every applied step even if one revert fails.
    @discardableResult
    public static func tearDown<Executor: ResourceStepExecutor>(
        _ steps: UnsafeBufferPointer<ResourceStep>,
        count: Int? = nil,
        using executor: inout Executor
    ) -> DriverStatus {
        var result = DriverStatus.success
        var index = min(count ?? steps.count, steps.count)
        while index > 0 {
            index -= 1
            let status = executor.revert(steps[index])
            if status != .success && result == .success { result = status }
        }
        return result
    }
}

// MARK: - Pins and low-speed buses

public enum PinPull: UInt8 { case none, up, down }
public enum PinDirection: UInt8 { case input, output }

public protocol GPIOController {
    var lineCount: UInt32 { get }
    mutating func configure(line: UInt32, direction: PinDirection, pull: PinPull) -> DriverStatus
    mutating func read(line: UInt32) -> Bool?
    mutating func write(line: UInt32, high: Bool) -> DriverStatus
    mutating func configureInterrupt(line: UInt32, trigger: InterruptTrigger, enabled: Bool) -> DriverStatus
}

public protocol PinController {
    mutating func selectFunction(pin: UInt32, function: UInt32) -> DriverStatus
    mutating func setDriveStrength(pin: UInt32, milliamps: UInt8) -> DriverStatus
}

public protocol I2CController {
    /// Performs a write followed by an optional repeated-start read.
    mutating func transfer(
        address: UInt16,
        write: UnsafeRawBufferPointer,
        read: UnsafeMutableRawBufferPointer
    ) -> DriverStatus
}

public extension I2CController {
    mutating func readRegister(address: UInt16, register: UInt8) -> UInt8? {
        var command = register
        var value: UInt8 = 0
        let status = withUnsafeBytes(of: &command) { out in
            withUnsafeMutableBytes(of: &value) { input in
                transfer(address: address, write: out, read: input)
            }
        }
        return status == .success ? value : nil
    }

    mutating func writeRegister(address: UInt16, register: UInt8, value: UInt8) -> DriverStatus {
        var command = (register, value)
        return withUnsafeBytes(of: &command) {
            transfer(address: address, write: $0, read: UnsafeMutableRawBufferPointer(start: nil, count: 0))
        }
    }
}

public struct SPIConfiguration: Equatable {
    public var chipSelect: UInt8
    public var mode: UInt8
    public var maximumHertz: UInt32

    public init?(chipSelect: UInt8, mode: UInt8, maximumHertz: UInt32) {
        guard mode <= 3, maximumHertz > 0 else { return nil }
        self.chipSelect = chipSelect
        self.mode = mode
        self.maximumHertz = maximumHertz
    }
}

public protocol SPIController {
    /// Full-duplex transfer; both buffers have the same length.
    mutating func transfer(
        _ configuration: SPIConfiguration,
        write: UnsafeRawBufferPointer,
        read: UnsafeMutableRawBufferPointer
    ) -> DriverStatus
}

/// System Power Management Interface used by many PMICs.
public protocol SPMIController {
    mutating func read(slave: UInt8, register: UInt16, into buffer: UnsafeMutableRawBufferPointer) -> DriverStatus
    mutating func write(slave: UInt8, register: UInt16, from buffer: UnsafeRawBufferPointer) -> DriverStatus
}

public protocol MailboxController {
    mutating func send(channel: UInt32, message: UInt64) -> DriverStatus
    mutating func receive(channel: UInt32) -> UInt64?
}

public protocol DMAEngine {
    mutating func startCopy(channel: UInt32, source: UInt64, destination: UInt64, length: UInt64) -> UInt64?
    /// `.busy` while the transfer identified by `cookie` is in flight.
    mutating func poll(cookie: UInt64) -> DriverStatus
    mutating func abort(channel: UInt32) -> DriverStatus
}

// MARK: - Thermal and power management

public protocol ThermalSensor {
    var zoneCount: Int { get }
    mutating func temperature(zone: Int) -> Int32?  // millidegrees Celsius
}

public protocol CoolingDevice {
    var maximumLevel: UInt32 { get }
    mutating func setLevel(_ level: UInt32) -> DriverStatus
    mutating func fanRPM() -> UInt32?
}

public enum ThermalAction: Equatable {
    case cool(level: UInt32)
    case throttle(level: UInt32)
    case shutdown
}

/// Trip points with hysteresis. A sensor that stops answering is treated as
/// critical after `maximumMissedReadings`, so a dead sensor cannot hide heat.
public struct ThermalGovernor {
    public let activeMilliC: Int32
    public let passiveMilliC: Int32
    public let criticalMilliC: Int32
    public let hysteresisMilliC: Int32
    public let levels: UInt32
    public var maximumMissedReadings = 3
    public private(set) var level: UInt32 = 0
    private var missed = 0

    public init?(
        activeMilliC: Int32, passiveMilliC: Int32, criticalMilliC: Int32,
        hysteresisMilliC: Int32, levels: UInt32
    ) {
        guard levels > 0, levels <= 1000, hysteresisMilliC >= 0,
              activeMilliC < passiveMilliC, passiveMilliC < criticalMilliC,
              activeMilliC > -100_000, criticalMilliC < 250_000,
              hysteresisMilliC < 50_000
        else { return nil }
        self.activeMilliC = activeMilliC
        self.passiveMilliC = passiveMilliC
        self.criticalMilliC = criticalMilliC
        self.hysteresisMilliC = hysteresisMilliC
        self.levels = levels
    }

    private func target(_ temperature: Int32) -> UInt32 {
        if temperature < activeMilliC { return 0 }
        if temperature >= passiveMilliC { return levels }
        let span = Int64(passiveMilliC - activeMilliC)
        return UInt32(Int64(temperature - activeMilliC) * Int64(levels) / span) + 1
    }

    public mutating func update(_ reading: Int32?) -> ThermalAction {
        guard let reading, reading > -100_000, reading < 250_000 else {
            missed += 1
            if missed >= maximumMissedReadings { return .shutdown }
            level = levels
            return .throttle(level: level)
        }
        missed = 0
        if reading >= criticalMilliC { return .shutdown }
        let rising = target(reading)
        if rising > level {
            level = rising
        } else {
            let falling = target(reading + hysteresisMilliC)
            if falling < level { level = falling }
        }
        return reading >= passiveMilliC ? .throttle(level: level) : .cool(level: level)
    }
}

public struct PowerSupplyStatus: Equatable {
    public var externalPowerPresent: Bool
    public var batteryPresent: Bool
    public var charging: Bool
    public var chargePercent: UInt8
    public var millivolts: UInt32
    /// Positive while charging, negative while discharging.
    public var milliamps: Int32

    public init(
        externalPowerPresent: Bool, batteryPresent: Bool, charging: Bool,
        chargePercent: UInt8, millivolts: UInt32, milliamps: Int32
    ) {
        self.externalPowerPresent = externalPowerPresent
        self.batteryPresent = batteryPresent
        self.charging = charging
        self.chargePercent = min(chargePercent, 100)
        self.millivolts = millivolts
        self.milliamps = milliamps
    }
}

public protocol PowerSupplyDriver {
    mutating func status() -> PowerSupplyStatus?
}

public enum EmbeddedControllerEvent: Equatable {
    case none
    case hotKey(UInt16)
    case lid(closed: Bool)
    case powerChanged
    case thermalAlert
    case unknown(UInt32)
}

public protocol EmbeddedControllerDriver {
    mutating func nextEvent() -> EmbeddedControllerEvent
    mutating func setKeyboardBacklight(percent: UInt8) -> DriverStatus
}

public protocol PerformanceController {
    mutating func levelCount(domain: UInt32) -> UInt32
    mutating func frequency(domain: UInt32, level: UInt32) -> UInt64?
    mutating func setLevel(domain: UInt32, level: UInt32) -> DriverStatus
}

public enum SystemSleepState: UInt8 { case idle, suspendToRAM, hibernate }

public protocol SystemPowerController {
    /// These return only on failure.
    mutating func powerOff() -> DriverStatus
    mutating func restart() -> DriverStatus
    func supports(_ state: SystemSleepState) -> Bool
    mutating func enter(_ state: SystemSleepState) -> DriverStatus
}

/// PSCI 0.2+ system power control.
public struct PSCIPowerController<Conduit: FirmwareCallConduitDriver>: SystemPowerController {
    private var conduit: Conduit
    public init(conduit: Conduit) { self.conduit = conduit }

    public mutating func powerOff() -> DriverStatus {
        _ = conduit.call(0x8400_0008, 0, 0, 0)
        return .fault
    }

    public mutating func restart() -> DriverStatus {
        _ = conduit.call(0x8400_0009, 0, 0, 0)
        return .fault
    }

    public func supports(_ state: SystemSleepState) -> Bool { false }
    public mutating func enter(_ state: SystemSleepState) -> DriverStatus { .unsupported }
}

public protocol WatchdogDriver {
    var maximumTimeoutSeconds: UInt32 { get }
    mutating func start(timeoutSeconds: UInt32) -> DriverStatus
    mutating func service() -> DriverStatus
    mutating func stop() -> DriverStatus
}

public protocol RealTimeClockDriver {
    /// Seconds since the Unix epoch.
    mutating func read() -> UInt64?
    mutating func write(seconds: UInt64) -> DriverStatus
}

// MARK: - Coprocessors and accelerators

public enum RemoteProcessorState: UInt8 { case offline, starting, running, crashed }

/// DSPs and management cores such as Qualcomm ADSP/CDSP or NVIDIA BPMP.
public protocol RemoteProcessorDriver {
    var state: RemoteProcessorState { get }
    mutating func boot(firmware: UnsafeRawBufferPointer) -> DriverStatus
    mutating func shutdown() -> DriverStatus
    mutating func send(channel: UInt32, message: UnsafeRawBufferPointer) -> DriverStatus
    mutating func receive(channel: UInt32, into buffer: UnsafeMutableRawBufferPointer) -> Int?
}

public struct AcceleratorCapabilities: Equatable {
    public var supportsInt8: Bool
    public var supportsFloat16: Bool
    public var supportsBFloat16: Bool
    public var maximumBufferBytes: UInt64
    public var queueCount: UInt16

    public init(
        supportsInt8: Bool, supportsFloat16: Bool, supportsBFloat16: Bool,
        maximumBufferBytes: UInt64, queueCount: UInt16
    ) {
        self.supportsInt8 = supportsInt8
        self.supportsFloat16 = supportsFloat16
        self.supportsBFloat16 = supportsBFloat16
        self.maximumBufferBytes = maximumBufferBytes
        self.queueCount = queueCount
    }
}

/// Submission interface for NPUs and other compute accelerators. Command
/// streams are vendor-specific; queueing and completion are shared.
public protocol AcceleratorDriver {
    var capabilities: AcceleratorCapabilities { get }
    /// Returns a fence value for the submitted work.
    mutating func submit(queue: UInt16, commands: UnsafeRawBufferPointer) -> UInt64?
    mutating func isComplete(queue: UInt16, fence: UInt64) -> Bool
    mutating func reset() -> DriverStatus
}

// MARK: - Media and display

public struct AudioFormat: Equatable {
    public var sampleRate: UInt32
    public var channels: UInt8
    public var bitsPerSample: UInt8

    public init?(sampleRate: UInt32, channels: UInt8, bitsPerSample: UInt8) {
        guard sampleRate >= 8000, sampleRate <= 384_000, channels >= 1, channels <= 32,
              bitsPerSample == 16 || bitsPerSample == 24 || bitsPerSample == 32
        else { return nil }
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
    }
}

public protocol AudioDriver {
    mutating func configure(_ format: AudioFormat, capture: Bool) -> DriverStatus
    mutating func start() -> DriverStatus
    mutating func stop() -> DriverStatus
    /// Returns the number of bytes accepted.
    mutating func write(_ samples: UnsafeRawBufferPointer) -> Int
    mutating func read(into samples: UnsafeMutableRawBufferPointer) -> Int
    mutating func setVolume(percent: UInt8) -> DriverStatus
}

public struct DisplayOutputMode: Equatable {
    public var width: UInt32
    public var height: UInt32
    public var refreshMilliHertz: UInt32

    public init(width: UInt32, height: UInt32, refreshMilliHertz: UInt32) {
        self.width = width
        self.height = height
        self.refreshMilliHertz = refreshMilliHertz
    }
}

public protocol DisplayController {
    var outputCount: Int { get }
    mutating func isConnected(output: Int) -> Bool
    mutating func mode(output: Int, index: Int) -> DisplayOutputMode?
    mutating func setMode(output: Int, _ mode: DisplayOutputMode) -> DriverStatus
    mutating func setBacklight(output: Int, percent: UInt8) -> DriverStatus
}

public protocol CameraDriver {
    mutating func configure(width: UInt32, height: UInt32, framesPerSecond: UInt16) -> DriverStatus
    mutating func start() -> DriverStatus
    mutating func stop() -> DriverStatus
    mutating func dequeueFrame(into buffer: UnsafeMutableRawBufferPointer) -> Int?
}

public protocol SerialPortDriver {
    mutating func configure(baud: UInt32) -> DriverStatus
    mutating func write(_ byte: UInt8) -> Bool
    mutating func read() -> UInt8?
    /// Queues a prefix of `bytes` without waiting and returns its length.
    mutating func write(_ bytes: UnsafeRawBufferPointer) -> Int
    /// Holds off the far end through the flow control line, where there is one.
    mutating func holdReceive(_ hold: Bool)
}

public extension SerialPortDriver {
    mutating func write(_ bytes: UnsafeRawBufferPointer) -> Int {
        var n = 0
        while n < bytes.count && write(bytes[n]) { n += 1 }
        return n
    }
    mutating func holdReceive(_ hold: Bool) {}
}
