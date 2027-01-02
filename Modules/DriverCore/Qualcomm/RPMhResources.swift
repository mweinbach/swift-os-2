public extension CommandDatabase {
    func find(named name: UnsafeRawBufferPointer) -> RPMhResource? {
        var found: RPMhResource?
        forEach { r in
            if Bytes.equal(r.name, name) { found = r; return false }
            return true
        }
        return found
    }

    /// The resource behind one regulator of a PMIC. `node` is a name such
    /// as `ldo15` and `pmic` an identifier such as `b` or `B_E0`.
    func regulator(pmic: UnsafeRawBufferPointer, node: UnsafeRawBufferPointer) -> RPMhResource? {
        let prefix: StaticString, letter: StaticString
        if Bytes.hasPrefix(node, "ldo") { (prefix, letter) = ("ldo", "L") }
        else if Bytes.hasPrefix(node, "smps") { (prefix, letter) = ("smp", "S") }
        else if Bytes.hasPrefix(node, "bob") { (prefix, letter) = ("bob", "B") }
        else { return nil }
        var digits = Bytes.rest(node, from: Bytes.hasPrefix(node, "smps") ? 4 : 3)
        // PMICs with a single boost regulator leave it unnumbered.
        if digits.count == 0 && Bytes.hasPrefix(node, "bob") { digits = Bytes.view("1") }
        guard digits.count > 0, digits.count <= 2, pmic.count > 0, pmic.count <= 4 else { return nil }
        var i = 0
        while i < digits.count { guard digits[i] >= 48 && digits[i] <= 57 else { return nil }; i += 1 }
        var buf: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &buf) { b -> RPMhResource? in
            var w = ByteWriter(b)
            if pmic.count > 2 && pmic[1] == 0x5f && pmic[2] == 0x45 {
                w.raw(Bytes.view(letter)); w.raw(digits); w.raw(pmic)
            } else {
                w.raw(Bytes.view(prefix)); w.raw(pmic); w.raw(digits)
            }
            guard let n = w.result, n <= 8 else { return nil }
            return find(named: w.written)
        }
    }
}

/// Names that device tree identifiers stand for on Qualcomm SoCs.
public enum RPMhNames {
    /// Level resource for a `qcom,*-rpmhpd` domain. Odd identifiers in a
    /// pair are the variant that stays on only while the CPUs run.
    public static func domain(_ id: UInt32) -> StaticString? {
        switch id {
        case 0, 1: return "cx.lvl"
        case 2: return "ebi.lvl"
        case 3: return "gfx.lvl"
        case 4: return "lcx.lvl"
        case 5: return "lmx.lvl"
        case 6, 7: return "mmcx.lvl"
        case 8, 9: return "mx.lvl"
        case 10, 11: return "mxc.lvl"
        case 12: return "mss.lvl"
        case 13: return "nsp.lvl"
        case 14: return "nsp0.lvl"
        case 15: return "nsp1.lvl"
        case 16: return "qphy.lvl"
        case 17: return "ddr.lvl"
        case 18: return "xo.lvl"
        case 19: return "nsp2.lvl"
        case 20: return "gmxc.lvl"
        case 21: return "dcx.lvl"
        case 22: return "gbx.lvl"
        case 23: return "nsp3.lvl"
        case 24: return "gfx1.lvl"
        case 25: return "nmxc.lvl"
        default: return nil
        }
    }

    /// Resource for a `qcom,glymur-rpmh-clk` clock.
    public static func glymurClock(_ id: UInt32) -> StaticString? {
        switch id {
        case 0, 1: return "xo.lvl"
        case 2, 3: return "C7A_E0"
        case 4, 5: return "C8A_E0"
        case 10, 11: return "C3A_E0"
        case 19, 20: return "C4A_E0"
        case 21, 22: return "C5A_E0"
        default: return nil
        }
    }
}

extension RPMhTransport {
    mutating func submit(_ c: RPMhCommand) -> DriverStatus {
        var c = c
        return withUnsafePointer(to: &c) { submit(UnsafeBufferPointer(start: $0, count: 1)) }
    }
}

public struct RPMhSupply {
    public var address: UInt32
    public var limits: RegulatorLimits
    public var microvolts: UInt32
    /// Nil while the state firmware left is unknown.
    public var enabled: Bool?

    public init(address: UInt32, limits: RegulatorLimits) {
        self.address = address; self.limits = limits; microvolts = limits.minimum
    }
}

/// PMIC regulators reached through RPMh. IDs index the table.
public struct RPMhRegulators<T: RPMhTransport>: RegulatorController {
    public var transport: T
    public let supplies: UnsafeMutableBufferPointer<RPMhSupply>
    public init(transport: T, supplies: UnsafeMutableBufferPointer<RPMhSupply>) { self.transport = transport; self.supplies = supplies }

    public mutating func setEnabled(regulator: UInt32, _ enabled: Bool) -> DriverStatus {
        let i = Int(regulator)
        guard i < supplies.count, supplies[i].address != 0 else { return .invalidArgument }
        let r = supplies[i]
        guard enabled || !r.limits.alwaysOn else { return .denied }
        if r.enabled == enabled { return .success }
        var s = DriverStatus.success
        guard !enabled || r.microvolts <= 8_191_000 else { return .invalidArgument }
        if enabled && r.microvolts > 0 { s = transport.submit(.voltage(r.address, millivolts: (r.microvolts + 999) / 1000)) }
        if s == .success { s = transport.submit(.enable(r.address, enabled)) }
        if s == .success { supplies[i].enabled = enabled }
        return s
    }

    public mutating func setVoltage(regulator: UInt32, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        let i = Int(regulator)
        guard i < supplies.count, supplies[i].address != 0,
              let v = supplies[i].limits.choose(minimumMicrovolts, maximumMicrovolts), v > 0, v <= 8_191_000
        else { return .invalidArgument }
        if supplies[i].enabled == true {
            let s = transport.submit(.voltage(supplies[i].address, millivolts: (v + 999) / 1000))
            guard s == .success else { return s }
        }
        supplies[i].microvolts = v
        return .success
    }

    public mutating func voltage(regulator: UInt32) -> UInt32? {
        Int(regulator) < supplies.count ? supplies[Int(regulator)].microvolts : nil
    }
}

public struct RPMhClock {
    public var address: UInt32
    public var on: UInt32
    public var hertz: UInt64
    public var keepOn: Bool

    public init?(_ r: RPMhResource, hertz: UInt64 = 19_200_000, keepOn: Bool = false) {
        guard r.address != 0, r.address < 0xffff_fff0 else { return nil }
        switch r.kind {
        case .level: address = r.address; on = 3
        case .regulator: address = r.address + 4; on = 1
        default: return nil
        }
        self.hertz = hertz; self.keepOn = keepOn
    }
}

/// Fixed-rate clocks that RPMh switches. IDs index the table.
public struct RPMhClocks<T: RPMhTransport>: ClockController {
    public var transport: T
    public let clocks: UnsafeBufferPointer<RPMhClock>
    public init(transport: T, clocks: UnsafeBufferPointer<RPMhClock>) { self.transport = transport; self.clocks = clocks }

    public mutating func enable(clock: UInt32) -> DriverStatus {
        guard Int(clock) < clocks.count else { return .invalidArgument }
        return transport.submit(RPMhCommand(clocks[Int(clock)].address, clocks[Int(clock)].on))
    }
    public mutating func disable(clock: UInt32) -> DriverStatus {
        guard Int(clock) < clocks.count else { return .invalidArgument }
        guard !clocks[Int(clock)].keepOn else { return .denied }
        return transport.submit(RPMhCommand(clocks[Int(clock)].address, 0))
    }
    public mutating func rate(clock: UInt32) -> UInt64? { Int(clock) < clocks.count ? clocks[Int(clock)].hertz : nil }
    public mutating func setRate(clock: UInt32, hertz: UInt64) -> UInt64? { rate(clock: clock) }
}

/// One bus clock manager on a path, with the width of the link it serves.
public struct RPMhBus {
    public var address: UInt32
    public var unit: UInt32
    public var width: UInt16
    public var linkWidth: UInt16
    /// Vote kept even when idle, for paths firmware relies on.
    public var floor: UInt32

    public init?(_ r: RPMhResource, linkWidth: UInt16, floor: UInt32 = 0) {
        guard r.kind == .bandwidth, r.auxiliary.count >= 8, linkWidth > 0 else { return nil }
        address = r.address; unit = Bytes.r32(r.auxiliary, 0); width = Bytes.r16(r.auxiliary, 4)
        self.linkWidth = linkWidth; self.floor = floor
        guard unit > 0, width > 0 else { return nil }
    }

    public func vote(_ kbps: UInt32) -> UInt32 {
        guard kbps > 0 else { return floor }
        guard linkWidth > 0, unit > 0 else { return floor }
        let scaled = min(UInt64(kbps) * UInt64(width) / UInt64(linkWidth), 0x3fff * UInt64(unit))
        let v = scaled * 1000 / UInt64(unit)
        return max(floor, UInt32(min(max(v, 1), 0x3fff)))
    }
}

/// Bandwidth votes where each path is one bus clock manager.
public struct RPMhInterconnect<T: RPMhTransport>: InterconnectController {
    public var transport: T
    public let buses: UnsafeBufferPointer<RPMhBus>
    public init(transport: T, buses: UnsafeBufferPointer<RPMhBus>) { self.transport = transport; self.buses = buses }

    public mutating func vote(path: UInt32, averageKBps: UInt32, peakKBps: UInt32) -> DriverStatus {
        guard Int(path) < buses.count else { return .invalidArgument }
        let b = buses[Int(path)]
        return transport.submit(.bandwidth(b.address, average: b.vote(averageKBps), peak: b.vote(peakKBps)))
    }
}
