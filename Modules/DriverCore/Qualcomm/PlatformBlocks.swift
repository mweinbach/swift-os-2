/// TSENS v2 temperature sensors. Firmware calibrates and starts them.
public struct TSENS<Regs: RegisterAccess>: ThermalSensor {
    public var regs: Regs
    public let zoneCount: Int

    public init?(regs: Regs, sensors: Int) {
        guard sensors > 0, sensors <= 16, regs.apertureByteCount >= 0x100 else { return nil }
        self.regs = regs; zoneCount = sensors
    }

    /// Version and enabled state from the control block.
    public static func control(_ regs: inout Regs) -> (major: UInt32, minor: UInt32, enabled: Bool, sensors: UInt32) {
        let v = regs.read32(0), c = regs.read32(4)
        return (v >> 28, (v >> 16) & 0xfff, c & 1 != 0, (c >> 3) & 0xffff)
    }

    static func milliC(_ raw: UInt32) -> Int32 { ((Int32(raw & 0xfff) << 20) >> 20) * 100 }

    public mutating func temperature(zone: Int) -> Int32? {
        guard zone >= 0, zone < zoneCount else { return nil }
        let o = 0xa0 + UInt64(zone) * 4
        var previous: UInt32 = 0
        var i = 0
        while i < 3 {
            let v = regs.read32(o)
            if v == UInt32.max { return nil }
            // A sample taken mid-update is accepted only when it repeats.
            if v & (1 << 21) != 0 || (i > 0 && v & 0xfff == previous && v != 0) { return Self.milliC(v) }
            previous = v & 0xfff
            i += 1
        }
        return nil
    }

    public mutating func hottest() -> Int32? {
        var best: Int32?
        var i = 0
        while i < zoneCount { if let t = temperature(zone: i), t > (best ?? Int32.min) { best = t }; i += 1 }
        return best
    }

    /// Arms an interrupt when the sensor leaves the window.
    public mutating func setWindow(zone: Int, low: Int32, high: Int32) -> DriverStatus {
        guard zone >= 0, zone < zoneCount, low < high, low >= -204_000, high <= 204_000 else { return .invalidArgument }
        let z = UInt32(zone); let bits: UInt32 = (1 << z) | (1 << (z + 16))
        regs.write32((UInt32(bitPattern: low / 100) & 0xfff) | (UInt32(bitPattern: high / 100) & 0xfff) << 12, 0x20 + UInt64(z) * 4)
        // The clear bits stay asserted until software drops them.
        regs.write32(bits, 0x0c)
        regs.write32(0, 0x0c)
        regs.modify32(0x10, clear: bits)
        regs.modify32(0x04, set: 7)
        return .success
    }

    /// Acknowledges window interrupts and returns the sensors involved.
    public mutating func acknowledge() -> UInt32 {
        let s = regs.read32(0x08)
        regs.write32(s, 0x0c)
        regs.write32(0, 0x0c)
        return (s | s >> 16) & 0xffff
    }
}

/// Top-level pin controller. Pins reserved for the secure world are never
/// touched, because reading one can reset the machine.
public struct TLMM<Regs: RegisterAccess>: GPIOController, PinController, CascadedIRQChip {
    public var regs: Regs
    public let lineCount: UInt32
    /// Big-endian (first, count) pairs, as in `gpio-reserved-ranges`.
    let reserved: UnsafeRawBufferPointer
    var armed: UnsafeMutableBufferPointer<UInt16>
    var armedCount = 0
    let target: UInt32
    let targetShift: UInt32
    /// The function number that hands a shared pin to the audio island.
    public var islandFunction: UInt32 = 11

    public init?(regs: Regs, lines: UInt32, reserved: UnsafeRawBufferPointer = Bytes.empty,
                 interruptStorage: UnsafeMutableBufferPointer<UInt16> = UnsafeMutableBufferPointer(start: nil, count: 0),
                 target: UInt32 = 3, targetShift: UInt32 = 5) {
        guard lines > 0, lines <= 1024, regs.apertureByteCount >= UInt64(lines) * 0x1000,
              reserved.count % 8 == 0, target < 8, targetShift <= 8 else { return nil }
        self.regs = regs; lineCount = lines; self.reserved = reserved
        armed = interruptStorage; self.target = target; self.targetShift = targetShift
    }

    public func isUsable(_ pin: UInt32) -> Bool {
        guard pin < lineCount else { return false }
        var o = 0
        while o < reserved.count {
            let first = Bytes.r32be(reserved, o), n = Bytes.r32be(reserved, o + 4)
            if pin >= first && pin - first < n { return false }
            o += 8
        }
        return true
    }

    private func at(_ pin: UInt32) -> UInt64 { UInt64(pin) * 0x1000 }

    public mutating func configure(line: UInt32, direction: PinDirection, pull: PinPull) -> DriverStatus {
        guard isUsable(line) else { return .denied }
        let p: UInt32 = pull == .down ? 1 : pull == .up ? 3 : 0
        var set = p | (direction == .output ? 1 << 9 : 0)
        // Pins shared with the audio island must be claimed first.
        if regs.read32(at(line)) & (1 << 11) != 0 { set |= 1 << 12 }
        regs.modify32(at(line), clear: 0x3f | 1 << 9, set: set)
        return .success
    }

    public mutating func read(line: UInt32) -> Bool? { isUsable(line) ? regs.read32(at(line) + 4) & 1 != 0 : nil }

    public mutating func write(line: UInt32, high: Bool) -> DriverStatus {
        guard isUsable(line) else { return .denied }
        regs.write32(high ? 2 : 0, at(line) + 4)
        return .success
    }

    public mutating func selectFunction(pin: UInt32, function: UInt32) -> DriverStatus {
        guard isUsable(pin) else { return .denied }
        guard function < 16 else { return .invalidArgument }
        let v = regs.read32(at(pin))
        regs.write32(muxed(v, function), at(pin))
        return .success
    }

    /// Pins shared with the audio island belong to this controller only
    /// while bit 12 is set.
    func muxed(_ v: UInt32, _ function: UInt32) -> UInt32 {
        let shared = v & (1 << 11) != 0
        if shared && function == islandFunction { return v & ~(1 << 12) }
        return (v & ~0x3c) | function << 2 | (shared ? 1 << 12 : 0)
    }

    /// Applies one pin configuration in a single write. Nil leaves a
    /// setting alone. `output` drives the given level.
    public mutating func apply(pin: UInt32, function: UInt32? = nil, bias: GlymurPinBias? = nil,
                               milliamps: UInt8? = nil, output: Bool? = nil, input: Bool = false) -> DriverStatus {
        guard isUsable(pin) else { return .denied }
        if let f = function, f >= 16 { return .invalidArgument }
        if let m = milliamps, m < 2 || m > 16 || m % 2 != 0 { return .invalidArgument }
        var v = regs.read32(at(pin))
        if let f = function { v = muxed(v, f) }
        if let b = bias { v = (v & ~3) | UInt32(b.rawValue) }
        if let m = milliamps { v = (v & ~0x1c0) | UInt32(m / 2 - 1) << 6 }
        if let high = output {
            regs.write32(high ? 2 : 0, at(pin) + 4)
            v |= 1 << 9
        } else if input { v &= ~(1 << 9) }
        regs.write32(v, at(pin))
        return .success
    }

    /// Drives a pin as a GPIO, keeping the pull and drive strength that
    /// pin configuration chose. The level is set before the driver turns on.
    public mutating func drive(line: UInt32, high: Bool) -> DriverStatus {
        apply(pin: line, function: 0, output: high)
    }

    public mutating func control(pin: UInt32) -> UInt32? { isUsable(pin) ? regs.read32(at(pin)) : nil }

    public mutating func setDriveStrength(pin: UInt32, milliamps: UInt8) -> DriverStatus {
        guard isUsable(pin) else { return .denied }
        guard milliamps >= 2, milliamps <= 16, milliamps % 2 == 0 else { return .invalidArgument }
        regs.modify32(at(pin), clear: 0x1c0, set: UInt32(milliamps / 2 - 1) << 6)
        return .success
    }

    public mutating func configureInterrupt(line: UInt32, trigger: InterruptTrigger, enabled: Bool) -> DriverStatus {
        guard isUsable(line) else { return .denied }
        if enabled {
            let s = configure(line: line, trigger: trigger)
            guard s == .success else { return s }
        }
        return setMasked(line: line, !enabled)
    }

    public mutating func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus {
        guard isUsable(line) else { return .denied }
        let mode: UInt32
        switch trigger {
        case .levelLow: mode = 0
        case .levelHigh: mode = 2
        case .edgeRising: mode = 1 << 2 | 2
        case .edgeFalling: mode = 2 << 2 | 2
        case .edgeBoth: mode = 3 << 2 | 2
        case .unspecified: return .invalidArgument
        }
        var i = 0
        while i < armedCount && armed[i] != UInt16(line) { i += 1 }
        if i == armedCount {
            guard armedCount < armed.count else { return .exhausted }
            armed[i] = UInt16(line); armedCount += 1
        }
        regs.modify32(at(line) + 8, clear: 0x1f | 7 << targetShift, set: mode | 1 << 4 | target << targetShift)
        regs.write32(0, at(line) + 0xc)
        return .success
    }

    public mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        guard isUsable(line) else { return .denied }
        regs.modify32(at(line) + 8, clear: 1, set: masked ? 0 : 1)
        return .success
    }

    public mutating func nextPending() -> UInt32? {
        var i = 0
        while i < armedCount {
            let pin = UInt32(armed[i])
            if regs.read32(at(pin) + 0xc) & 1 != 0 && regs.read32(at(pin) + 8) & 1 != 0 {
                regs.write32(0, at(pin) + 0xc)
                return pin
            }
            i += 1
        }
        return nil
    }
}

/// Wake-capable interrupt front end ahead of the GIC.
public struct PDC<Regs: RegisterAccess>: IRQChip {
    public var regs: Regs
    public let version: UInt32
    public let directLines: UInt32
    public let lineCount: UInt32

    public init?(regs: Regs) {
        var r = regs
        guard r.apertureByteCount >= 0x1010 else { return nil }
        version = r.read32(0x1000) & 0xff_ffff
        let p = r.read32(0x100c)
        directLines = p & 0xff
        lineCount = min(directLines + ((p >> 8) & 0xff), 256)
        guard version >= 0x2_0000, version < 0x10_0000, lineCount > 0 else { return nil }
        self.regs = r
    }

    private func cfg(_ line: UInt32) -> UInt64 { 0x110 + UInt64(line) * 4 }

    public mutating func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus {
        guard line < lineCount else { return .invalidArgument }
        let t: UInt32
        switch trigger {
        case .levelLow: t = 0
        case .edgeFalling: t = 2
        case .levelHigh: t = 4
        case .edgeRising: t = 6
        case .edgeBoth: t = 7
        case .unspecified: return .invalidArgument
        }
        regs.modify32(cfg(line), clear: 7, set: t)
        return .success
    }

    /// The GIC always sees the active-high form.
    public static func parentTrigger(_ t: InterruptTrigger) -> InterruptTrigger {
        t == .levelLow || t == .levelHigh ? .levelHigh : .edgeRising
    }

    public mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        guard line < lineCount else { return .invalidArgument }
        if version >= 0x3_0200 {
            regs.modify32(cfg(line), clear: 8, set: masked ? 0 : 8)
        } else {
            let bit: UInt32 = 1 << (line % 32)
            regs.modify32(0x10 + UInt64(line / 32) * 4, clear: bit, set: masked ? 0 : bit)
        }
        return .success
    }

    /// Decodes `qcom,pdc-ranges` into maps onto GIC interrupt IDs.
    public static func maps(_ ranges: UnsafeRawBufferPointer, controller: UInt32, into out: inout FixedList<IRQRangeMap>) -> Bool {
        guard ranges.count % 12 == 0 else { return false }
        var o = 0
        while o < ranges.count {
            let pin = Bytes.r32be(ranges, o), spi = Bytes.r32be(ranges, o + 4), n = Bytes.r32be(ranges, o + 8)
            guard pin < 1024, n > 0, n <= 1024, (n <= 988 && spi <= 988 - n) || (spi >= 4096 && spi <= 5120 - n),
                  out.append(IRQRangeMap(controller: controller, first: pin, parentFirst: spi >= 4096 ? spi : spi + 32, count: n))
            else { return false }
            o += 12
        }
        return true
    }
}

/// A gated branch clock in a Qualcomm clock controller. `ClockBlock`
/// supersedes this and the two controllers below.
public struct BranchClock {
    public var offset: UInt32
    public var enableOffset: UInt32
    public var enableBit: UInt32
    public var hertz: UInt64
    /// Clocks firmware left on for the boot path are never gated.
    public var keepOn: Bool

    public init(offset: UInt32, vote: UInt32? = nil, bit: UInt32 = 1, hertz: UInt64 = 0, keepOn: Bool = false) {
        self.offset = offset; enableOffset = vote ?? offset; enableBit = bit; self.hertz = hertz; self.keepOn = keepOn
    }
}

public struct BranchClockController<Regs: RegisterAccess>: ClockController {
    public var regs: Regs
    let clocks: UnsafeBufferPointer<BranchClock>
    public init(regs: Regs, clocks: UnsafeBufferPointer<BranchClock>) { self.regs = regs; self.clocks = clocks }

    public mutating func isRunning(_ id: UInt32) -> Bool {
        Int(id) < clocks.count && regs.read32(UInt64(clocks[Int(id)].offset)) & (1 << 31) == 0
    }
    public mutating func enable(clock: UInt32) -> DriverStatus {
        guard Int(clock) < clocks.count else { return .invalidArgument }
        let c = clocks[Int(clock)]
        regs.modify32(UInt64(c.enableOffset), set: c.enableBit)
        return regs.poll32(UInt64(c.offset), mask: 1 << 31, equals: 0, attempts: 20_000) != nil ? .success : .timedOut
    }
    public mutating func disable(clock: UInt32) -> DriverStatus {
        guard Int(clock) < clocks.count else { return .invalidArgument }
        let c = clocks[Int(clock)]
        if !c.keepOn { regs.modify32(UInt64(c.enableOffset), clear: c.enableBit) }
        return .success
    }
    public mutating func rate(clock: UInt32) -> UInt64? {
        Int(clock) < clocks.count && clocks[Int(clock)].hertz > 0 ? clocks[Int(clock)].hertz : nil
    }
    public mutating func setRate(clock: UInt32, hertz: UInt64) -> UInt64? { rate(clock: clock) == hertz ? hertz : nil }
}

/// Block resets where bit 0 of a register holds the block in reset.
public struct BitResetController<Regs: RegisterAccess>: ResetController {
    public var regs: Regs
    let offsets: UnsafeBufferPointer<UInt32>
    public init(regs: Regs, offsets: UnsafeBufferPointer<UInt32>) { self.regs = regs; self.offsets = offsets }
    public mutating func setReset(_ reset: UInt32, asserted: Bool) -> DriverStatus {
        guard Int(reset) < offsets.count else { return .invalidArgument }
        regs.modify32(UInt64(offsets[Int(reset)]), clear: 1, set: asserted ? 1 : 0)
        return .success
    }
    public mutating func isAsserted(_ reset: UInt32) -> Bool? {
        Int(reset) < offsets.count ? regs.read32(UInt64(offsets[Int(reset)])) & 1 != 0 : nil
    }
}

/// Collapsible power switches (GDSC).
public struct GDSCController<Regs: RegisterAccess>: PowerDomainController {
    public var regs: Regs
    let offsets: UnsafeBufferPointer<UInt32>
    public init(regs: Regs, offsets: UnsafeBufferPointer<UInt32>) { self.regs = regs; self.offsets = offsets }
    public mutating func isPowered(domain: UInt32) -> Bool? {
        Int(domain) < offsets.count ? regs.read32(UInt64(offsets[Int(domain)])) & (1 << 31) != 0 : nil
    }
    public mutating func setPowered(domain: UInt32, _ powered: Bool) -> DriverStatus {
        guard Int(domain) < offsets.count else { return .invalidArgument }
        let o = UInt64(offsets[Int(domain)])
        regs.modify32(o, clear: 1, set: powered ? 0 : 1)
        return regs.poll32(o, mask: 1 << 31, equals: powered ? 1 << 31 : 0, attempts: 50_000) != nil ? .success : .timedOut
    }
}
