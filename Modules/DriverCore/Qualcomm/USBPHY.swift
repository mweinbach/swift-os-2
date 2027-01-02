public enum USBPHYStep: UInt8 { case off, supply, repeater, clock, reset, enable, tune, ready, on, failed }

enum USBPHYTables {
    /// Offset in bits 31:16, mask in 15:8, value in 7:0.
    static let setup: [18 of UInt32] = [
        0x0094_0202, 0x0050_0202, 0x0054_0101, 0x0154_0100, 0x00b8_0101,
        0x0054_7060, // 38.4 MHz reference.
        0x016c_0c00, 0x017c_0f07, 0x0168_0700, 0x015c_0300,
        0x0064_0808, 0x0064_0404, 0x003c_0101, 0x0054_0202, 0x0054_0400,
        0x0050_0200, 0x0064_0800, 0x0094_0200,
    ]
    static let tuning: [4 of UInt16] = [0x5104, 0x5403, 0x5507, 0x5700]

    static func optional(_ s: DriverStatus) -> DriverStatus { s == .unsupported ? .success : s }
}

/// Stands in for a PHY that firmware left running or that is absent.
public struct USBAbsentPHY: PHYDriver {
    public init() {}
    public func powerOn() -> DriverStatus { .success }
    public func powerOff() -> DriverStatus { .success }
    public func setMode(_ mode: UInt32, flipped: Bool) -> DriverStatus { .success }
}

/// SMB2370 eUSB2 repeater inside a PMIC. `setMode` takes a `USBRole`.
public struct USBRepeater<S: SPMIController, P: DeviceResources, C: DriverClock>: PHYDriver {
    public var bus: S
    public var resources: P
    public var clock: C
    public let slave: UInt8
    public let base: UInt16
    public private(set) var step = USBPHYStep.off
    public private(set) var failedStep = USBPHYStep.off
    /// Register in bits 15:8 and the value read or written in 7:0.
    public private(set) var lastError: UInt32 = 0
    public private(set) var role = USBRole.none
    var on = false

    public init(bus: S, slave: UInt8, base: UInt16 = 0xfd00, resources: P, clock: C) {
        self.bus = bus; self.slave = slave; self.base = base; self.resources = resources; self.clock = clock
    }

    mutating func put(_ r: UInt8, _ v: UInt8) -> DriverStatus {
        var b = v
        let s = withUnsafeBytes(of: &b) { bus.write(slave: slave, register: base | UInt16(r), from: $0) }
        if s != .success { lastError = UInt32(r) << 8 | UInt32(v) }
        return s
    }

    mutating func get(_ r: UInt8) -> UInt8? {
        var b: UInt8 = 0
        let s = withUnsafeMutableBytes(of: &b) { bus.read(slave: slave, register: base | UInt16(r), into: $0) }
        return s == .success ? b : nil
    }

    mutating func fail(_ s: DriverStatus) -> DriverStatus {
        failedStep = step; step = .failed
        return s
    }

    public mutating func powerOn() -> DriverStatus {
        if on { return .success }
        step = .supply
        guard slave < 16, base & 0xff == 0 else { return fail(.invalidArgument) }
        var s = resources.setSupply("vdd18", on: true)
        guard s == .success else { return fail(s) }
        s = resources.setSupply("vdd3", on: true)
        guard s == .success else { _ = resources.setSupply("vdd18", on: false); return fail(s) }
        on = true
        step = .enable
        s = put(0x46, 0x80)
        if s == .success {
            step = .tune
            var i = 0
            while i < 4 && s == .success {
                let t = USBPHYTables.tuning[i]
                s = put(UInt8(t >> 8), UInt8(t & 0xff)); i += 1
            }
        }
        if s == .success {
            step = .ready
            var seen: UInt8?, c = clock
            let ok = c.wait(microseconds: 5000) { seen = get(0x08); return (seen ?? 0) & 0x80 != 0 }
            clock = c
            if !ok { lastError = 0x0800 | UInt32(seen ?? 0); s = seen == nil ? .fault : .timedOut }
        }
        if s == .success && role != .none { s = apply(role) }
        guard s == .success else { let f = fail(s); release(); return f }
        step = .on
        return .success
    }

    mutating func release() {
        let saved = lastError
        _ = put(0x46, 0)
        lastError = saved
        _ = resources.setSupply("vdd3", on: false)
        _ = resources.setSupply("vdd18", on: false)
        on = false
    }

    public mutating func powerOff() -> DriverStatus {
        if on { release() }
        step = .off
        return .success
    }

    mutating func apply(_ r: USBRole) -> DriverStatus {
        // Host mode holds the repeater's 19.2 MHz clock on.
        let v: UInt8 = r == .host ? 0x40 : 0
        let s = put(0xe8, v)
        return s == .success ? put(0xed, v) : s
    }

    public mutating func setMode(_ mode: UInt32, flipped: Bool) -> DriverStatus {
        guard let r = USBRole(rawValue: UInt8(truncatingIfNeeded: mode)), mode < 3, r != .none else { return .invalidArgument }
        role = r
        return on ? apply(r) : .success
    }
}

/// M31 eUSB2 PHY (qcom,sm8750-m31-eusb2-phy) with its repeater.
public struct USBEUSB2PHY<R: RegisterAccess, P: DeviceResources, C: DriverClock, X: PHYDriver>: PHYDriver {
    public var regs: R
    public var resources: P
    public var clock: C
    public var repeater: X
    public private(set) var step = USBPHYStep.off
    public private(set) var failedStep = USBPHYStep.off
    /// First register that did not read back, as offset << 16 | value.
    public private(set) var lastError: UInt32 = 0
    public private(set) var mismatches = 0
    var on = false

    public init(regs: R, resources: P, clock: C, repeater: X) {
        self.regs = regs; self.resources = resources; self.clock = clock; self.repeater = repeater
    }

    mutating func fail(_ s: DriverStatus) -> DriverStatus {
        failedStep = step; step = .failed
        return s
    }

    mutating func unpower() {
        _ = resources.setSupply("vdda12", on: false)
        _ = resources.setSupply("vdd", on: false)
    }

    public mutating func powerOn() -> DriverStatus {
        if on { return .success }
        step = .supply
        guard regs.apertureByteCount >= 0x180 else { return fail(.invalidArgument) }
        var s = resources.setSupply("vdd", on: true)
        guard s == .success else { return fail(s) }
        s = resources.setSupply("vdda12", on: true)
        guard s == .success else { _ = resources.setSupply("vdd", on: false); return fail(s) }
        step = .repeater
        s = repeater.powerOn()
        guard s == .success else { unpower(); return fail(s) }
        step = .clock
        s = resources.setClock("ref", on: true)
        guard s == .success else { _ = repeater.powerOff(); unpower(); return fail(s) }
        step = .reset
        s = USBPHYTables.optional(resources.pulseReset("", microseconds: 10, clock: &clock))
        guard s == .success else {
            _ = resources.setClock("ref", on: false); _ = repeater.powerOff(); unpower()
            return fail(s)
        }
        step = .enable
        mismatches = 0; lastError = 0
        var i = 0
        while i < 18 {
            let t = USBPHYTables.setup[i]
            let o = UInt64(t >> 16), mask = (t >> 8) & 0xff, v = t & 0xff
            regs.modify32(o, clear: mask, set: v)
            let got = regs.read32(o)
            // Some fields are overridden by the PHY itself once running.
            if got & mask != v {
                if mismatches == 0 { lastError = UInt32(o) << 16 | (got & 0xffff) }
                mismatches += 1
            }
            i += 1
        }
        if mismatches == 18 {
            _ = resources.setClock("ref", on: false); _ = repeater.powerOff(); unpower()
            return fail(.fault)
        }
        on = true; step = .on
        return .success
    }

    public mutating func powerOff() -> DriverStatus {
        guard on else { return .success }
        _ = resources.setClock("ref", on: false)
        unpower()
        on = false; step = .off
        return repeater.powerOff()
    }

    public mutating func setMode(_ mode: UInt32, flipped: Bool) -> DriverStatus {
        repeater.setMode(mode, flipped: flipped)
    }
}
