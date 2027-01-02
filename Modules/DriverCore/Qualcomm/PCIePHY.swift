/// One register write of a PHY setup sequence, at an absolute offset.
public struct PCIePHYWrite {
    public var offset: UInt32
    public var value: UInt32
    public init(_ offset: UInt32, _ value: UInt32) { self.offset = offset; self.value = value }
}

/// A PHY that needs no handling, such as one firmware keeps running.
public struct PCIeNoPHY: PHYDriver {
    public init() {}
    public func powerOn() -> DriverStatus { .success }
    public func powerOff() -> DriverStatus { .success }
    public func setMode(_ mode: UInt32, flipped: Bool) -> DriverStatus { .success }
}

/// QMP PCIe PHY on Glymur. No cold setup sequence is published for these
/// parts, so the driver reuses the one firmware loaded unless the caller
/// supplies `sequence`.
public struct PCIeQMPPHY<R: RegisterAccess, S: DeviceResources, C: DriverClock>: PHYDriver {
    public enum Kind: UInt8 { case gen4x2, gen5x4 }
    public enum Step: UInt8 { case off, domain, supply, inspect, reset, clocks, program, pipe, release, calibrate, ready }

    public struct Layout {
        public var serdes: UInt64, pcs: UInt64, misc: UInt64, lanes: UInt64
        public var status: UInt64, power: UInt64, start: UInt64
        /// Nil where the software reset register is not known.
        public var softReset: UInt64?
        public var laneCount: Int
        public var bytes: UInt64
    }

    public static var rootComplexMode: UInt32 { 0 }
    public static var endpointMode: UInt32 { 1 }

    public var regs: R
    public var resources: S
    public var clock: C
    public let kind: Kind
    public let layout: Layout
    /// Cold setup writes. Used only when firmware left no configuration.
    public var sequence: UnsafeBufferPointer<PCIePHYWrite>
    public var timeout: UInt64 = 10_000
    public private(set) var step = Step.off
    public private(set) var status = DriverStatus.success
    /// Raw PCS status behind the latest failure.
    public private(set) var lastError: UInt32 = 0
    public private(set) var failedResource = HardwareName()
    /// True when the configuration in use came from firmware.
    public private(set) var inherited = false
    var held = BitSet64()
    var programmed = false

    public static func kind(compatible c: UnsafeRawBufferPointer) -> Kind? {
        if Bytes.equal(c, "qcom,glymur-qmp-gen4x2-pcie-phy") { return .gen4x2 }
        if Bytes.equal(c, "qcom,glymur-qmp-gen5x4-pcie-phy") { return .gen5x4 }
        return nil
    }

    public static func layout(_ k: Kind) -> Layout {
        switch k {
        case .gen4x2:
            return Layout(serdes: 0x1000, pcs: 0x1400, misc: 0x1800, lanes: 0, status: 0x14, power: 0x40, start: 0x44,
                          softReset: 0, laneCount: 2, bytes: 0x2000)
        case .gen5x4:
            return Layout(serdes: 0x8000, pcs: 0x9000, misc: 0, lanes: 0xd000, status: 0x10, power: 0x64, start: 0x5c,
                          softReset: nil, laneCount: 4, bytes: 0x10000)
        }
    }

    public init?(_ kind: Kind, regs: R, resources: S, clock: C,
                 sequence: UnsafeBufferPointer<PCIePHYWrite> = UnsafeBufferPointer(start: nil, count: 0)) {
        let l = Self.layout(kind)
        guard regs.apertureByteCount >= l.pcs + 0x100 else { return nil }
        var i = 0
        while i < sequence.count {
            let o = UInt64(sequence[i].offset)
            guard o & 3 == 0, o + 4 <= regs.apertureByteCount else { return nil }
            i += 1
        }
        self.kind = kind; layout = l; self.regs = regs; self.resources = resources; self.clock = clock
        self.sequence = sequence
    }

    public init?(compatible: UnsafeRawBufferPointer, regs: R, resources: S, clock: C) {
        guard let k = Self.kind(compatible: compatible) else { return nil }
        self.init(k, regs: regs, resources: resources, clock: clock)
    }

    // 0 domain, 1-2 supplies, 3-6 clocks, 7-8 pipe clocks.
    static func name(_ i: Int) -> StaticString {
        switch i {
        case 0: return ""
        case 1: return "vdda-phy"
        case 2: return "vdda-pll"
        case 3: return "aux"
        case 4: return "cfg_ahb"
        case 5: return "ref"
        case 6: return "rchng"
        case 7: return "pipe"
        default: return "pipediv2"
        }
    }

    mutating func toggle(_ i: Int, _ on: Bool) -> DriverStatus {
        let n = Self.name(i)
        if i == 0 { return resources.setPowerDomain(n, on: on) }
        return i < 3 ? resources.setSupply(n, on: on) : resources.setClock(n, on: on)
    }

    mutating func take(_ range: ClosedRange<Int>) -> DriverStatus {
        var i = range.lowerBound
        while i <= range.upperBound {
            if !held.contains(i) {
                let s = toggle(i, true)
                if s == .success { held.insert(i) }
                // The pipe clock is the one part that cannot be missing.
                else if s != .unsupported || i == 7 { failedResource = HardwareName(literal: Self.name(i)); return s }
            }
            i += 1
        }
        return .success
    }

    mutating func drop(from first: Int) -> DriverStatus {
        var worst = DriverStatus.success, i = 8
        while i >= first {
            if held.contains(i) {
                let s = toggle(i, false)
                if s == .success { held.remove(i) } else if worst == .success { worst = s }
            }
            i -= 1
        }
        return worst
    }

    mutating func reset(_ n: StaticString, _ on: Bool) -> DriverStatus {
        let s = resources.setReset(n, asserted: on)
        if s != .success { failedResource = HardwareName(literal: n) }
        return s
    }

    mutating func fail(_ s: DriverStatus) -> DriverStatus {
        status = s
        _ = drop(from: inherited ? 1 : 0)
        return s
    }

    public var isOn: Bool { step == .ready }

    /// Whether a setup sequence is loaded and started. Needs the config
    /// clocks running.
    public mutating func isConfigured() -> Bool {
        let s = regs.read32(layout.pcs + layout.start), p = regs.read32(layout.pcs + layout.power)
        return s != 0xffff_ffff && p != 0xffff_ffff && s & 3 == 3 && p & 3 == 3
    }

    public mutating func isReady() -> Bool {
        let v = regs.read32(layout.pcs + layout.status)
        return v != 0xffff_ffff && v & 0x80 == 0
    }

    /// Holds the resources of a PHY that is carrying a live link, without
    /// disturbing it.
    public mutating func adopt() -> DriverStatus {
        if isOn { return .success }
        status = .success; lastError = 0; failedResource = HardwareName()
        step = .domain
        let s = take(0...8)
        guard s == .success else { return fail(s) }
        step = .inspect
        guard isConfigured(), isReady() else {
            lastError = regs.read32(layout.pcs + layout.status)
            return fail(.notReady)
        }
        inherited = true; step = .ready
        return .success
    }

    public mutating func powerOn() -> DriverStatus {
        if isOn { return .success }
        status = .success; lastError = 0; failedResource = HardwareName()
        step = .domain
        var s = take(0...0)
        guard s == .success else { return fail(s) }
        step = .supply
        s = take(1...2)
        guard s == .success else { return fail(s) }
        // Reading the PCS needs its bus clocks.
        step = .inspect
        s = take(3...4)
        guard s == .success else { return fail(s) }
        let reuse = isConfigured()
        if !reuse && sequence.count == 0 {
            inherited = false
            // Start and power control, as firmware left them.
            lastError = (regs.read32(layout.pcs + layout.start) & 0xffff) << 16 | (regs.read32(layout.pcs + layout.power) & 0xffff)
            return fail(.unsupported)
        }
        if reuse && !programmed { inherited = true }

        step = .reset
        if !reuse { s = reset("phy", true); if s != .success { return fail(s) } }
        s = reset("phy_nocsr", true)
        guard s == .success else { return fail(s) }
        clock.delay(microseconds: 250)
        if !reuse { s = reset("phy", false); if s != .success { return fail(s) } }

        step = .clocks
        _ = resources.setClockRate("rchng", hertz: 100_000_000)
        s = take(3...6)
        guard s == .success else { return fail(s) }

        let pcs = layout.pcs
        if !reuse {
            step = .program
            regs.modify32(pcs + layout.power, set: 3)
            var i = 0
            while i < sequence.count { regs.write32(sequence[i].value, UInt64(sequence[i].offset)); i += 1 }
        }
        step = .pipe
        s = take(7...8)
        guard s == .success else { return fail(s) }
        step = .release
        s = reset("phy_nocsr", false)
        guard s == .success else { return fail(s) }
        if !reuse {
            if let r = layout.softReset { regs.modify32(pcs + r, clear: 1) }
            regs.modify32(pcs + layout.start, set: 3)
            programmed = true; inherited = false
            clock.delay(microseconds: 1000)
        }
        step = .calibrate
        var r = regs, v: UInt32 = 0
        let at = pcs + layout.status
        let ok = clock.wait(microseconds: timeout) { v = r.read32(at); return v & 0x80 == 0 }
        regs = r
        guard ok else {
            lastError = v
            _ = resources.setReset("phy_nocsr", asserted: true)
            // A sequence that never locked is not worth keeping.
            if !reuse { regs.modify32(pcs + layout.start, clear: 3); programmed = false }
            return fail(.timedOut)
        }
        step = .ready
        return .success
    }

    /// Stops the PHY but keeps its configuration for the next start.
    public mutating func powerOff() -> DriverStatus {
        guard isOn else { return .success }
        var s = drop(from: 7)
        let r = reset("phy_nocsr", true)
        if s == .success { s = r }
        // Firmware's setup cannot be recreated if the domain loses it.
        let d = drop(from: inherited ? 1 : 0)
        if s == .success { s = d }
        step = .off; status = s
        return s
    }

    public mutating func setMode(_ mode: UInt32, flipped: Bool) -> DriverStatus {
        guard !flipped else { return .unsupported }
        if mode == Self.rootComplexMode { return .success }
        return mode == Self.endpointMode ? .unsupported : .invalidArgument
    }
}
