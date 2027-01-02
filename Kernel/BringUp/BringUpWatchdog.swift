import SwiftOSDriverCore

/// Qualcomm KPSS watchdog (`qcom,kpss-wdt`). A 20-bit counter raises an
/// interrupt at the bark count and resets the machine at the bite count.
struct BringUpWatchdog<Registers: RegisterAccess>: WatchdogDriver {
    static var resetRegister: UInt64 { 0x04 }
    static var enableRegister: UInt64 { 0x08 }
    static var statusRegister: UInt64 { 0x0c }
    static var barkRegister: UInt64 { 0x10 }
    static var biteRegister: UInt64 { 0x14 }
    static var maximumCount: UInt64 { 0xf_ffff }

    var registers: Registers
    let hertz: UInt64
    private(set) var running = false
    private(set) var barkSeconds: UInt64 = 0
    private(set) var biteSeconds: UInt64 = 0
    private var savedBark: UInt32 = 0
    private var savedBite: UInt32 = 0

    init?(registers: Registers, hertz: UInt64) {
        guard registers.apertureByteCount >= 0x18, hertz >= 1000, hertz <= Self.maximumCount / 2 else { return nil }
        self.registers = registers
        self.hertz = hertz
        savedBark = self.registers.read32(Self.barkRegister)
        savedBite = self.registers.read32(Self.biteRegister)
    }

    var maximumTimeoutSeconds: UInt32 { UInt32(Self.maximumCount / hertz) }

    mutating func wasEnabled() -> Bool { registers.read32(Self.enableRegister) & 1 != 0 }

    mutating func counter() -> UInt32 { (registers.read32(Self.statusRegister) >> 1) & 0xf_ffff }

    /// Barks after `bark` seconds and bites after `bite` seconds.
    mutating func arm(bark: UInt64, bite: UInt64) -> DriverStatus {
        guard bark > 0, bite >= bark, bite <= UInt64(maximumTimeoutSeconds) else { return .invalidArgument }
        registers.write32(0, Self.enableRegister)
        registers.write32(1, Self.resetRegister)
        registers.write32(UInt32(bark * hertz), Self.barkRegister)
        registers.write32(UInt32(bite * hertz), Self.biteRegister)
        registers.barrier()
        registers.write32(1, Self.enableRegister)
        registers.barrier()
        guard registers.read32(Self.enableRegister) & 1 != 0 else { return .fault }
        running = true
        barkSeconds = bark
        biteSeconds = bite
        return .success
    }

    mutating func start(timeoutSeconds: UInt32) -> DriverStatus {
        arm(bark: UInt64(timeoutSeconds), bite: UInt64(timeoutSeconds))
    }

    mutating func service() -> DriverStatus {
        guard running else { return .notReady }
        registers.write32(1, Self.resetRegister)
        return .success
    }

    mutating func stop() -> DriverStatus {
        registers.write32(0, Self.enableRegister)
        registers.write32(1, Self.resetRegister)
        registers.write32(savedBark, Self.barkRegister)
        registers.write32(savedBite, Self.biteRegister)
        registers.barrier()
        running = false
        return registers.read32(Self.enableRegister) & 1 == 0 ? .success : .fault
    }
}
