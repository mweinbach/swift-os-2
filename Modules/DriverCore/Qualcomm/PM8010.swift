/// The seven regulators of a PM8008 or PM8010 camera PMIC on I2C. The chip
/// answers at `address` and its regulators at the address after it.
/// Regulator numbers run from 1 to 7, as in the "ldoN" node names.
public struct PM8010<B: I2CController>: RegulatorController {
    public enum Kind: UInt8 { case pm8008, pm8010 }

    public var bus: B
    public let address: UInt16
    public let kind: Kind
    /// Peripheral type and subtype of the first regulator.
    public private(set) var identity: UInt16 = 0

    public init(bus: B, address: UInt16 = 0x08, kind: Kind = .pm8010) {
        self.bus = bus; self.address = address; self.kind = kind
    }

    public init?(compatible: UnsafeRawBufferPointer, bus: B, address: UInt16) {
        if Bytes.equal(compatible, "qcom,pm8010-i2c") { self.init(bus: bus, address: address, kind: .pm8010) }
        else if Bytes.equal(compatible, "qcom,pm8008") { self.init(bus: bus, address: address, kind: .pm8008) }
        else { return nil }
    }

    /// The lowest voltage `regulator` produces at or above `microvolts`.
    public static func round(_ kind: Kind, _ regulator: UInt32, _ microvolts: UInt32) -> UInt32? {
        func grid(_ base: UInt32, _ step: UInt32, _ top: UInt32) -> UInt32? {
            if microvolts <= base { return base }
            if microvolts > top { return nil }
            return base + (microvolts - base + step - 1) / step * step
        }
        guard regulator >= 1, regulator <= 7 else { return nil }
        if regulator <= 2 { return grid(528_000, 8000, kind == .pm8010 ? 1_544_000 : 1_504_000) }
        if kind == .pm8008 { return grid(1_504_000, 8000, 3_400_000) }
        if regulator == 5 || regulator == 7 { return grid(1_504_000, 8000, 3_544_000) }
        return grid(1_800_000, 200_000, 2_200_000) ?? grid(2_608_000, 16_000, 3_008_000)
            ?? grid(3_104_000, 96_000, 3_200_000) ?? grid(3_312_000, 1, 3_312_000)
    }

    func base(_ r: UInt32) -> UInt16? { r >= 1 && r <= 7 ? UInt16(0x3f00 + r * 0x100) : nil }

    mutating func read(_ reg: UInt16, _ n: Int = 1) -> UInt32? {
        var cmd = reg.bigEndian, v: UInt32 = 0
        let a = address &+ 1
        let s = withUnsafeBytes(of: &cmd) { c in
            withUnsafeMutableBytes(of: &v) { bus.transfer(address: a, write: c, read: Bytes.part($0, 0, n)) }
        }
        return s == .success ? UInt32(littleEndian: v) : nil
    }

    mutating func write(_ reg: UInt16, _ v: UInt32, _ n: Int = 1) -> DriverStatus {
        var cmd = (UInt32(reg >> 8) | UInt32(reg & 0xff) << 8 | v << 16).littleEndian
        let a = address &+ 1
        return withUnsafeBytes(of: &cmd) { bus.transfer(address: a, write: Bytes.part($0, 0, 2 + n), read: Bytes.emptyMutable) }
    }

    mutating func update(_ reg: UInt16, _ mask: UInt32, _ v: UInt32) -> DriverStatus {
        guard let old = read(reg) else { return .fault }
        let new = old & ~mask | v
        return new == old ? .success : write(reg, new)
    }

    /// Checks that the regulators answer. Changes nothing.
    public mutating func probe() -> DriverStatus {
        guard let t = read(0x4004, 2) else { return .fault }
        identity = UInt16(t & 0xff) << 8 | UInt16(t >> 8)
        // 4 is the peripheral type of a linear regulator.
        return t & 0xff == 4 ? .success : .unsupported
    }

    public mutating func isEnabled(regulator r: UInt32) -> Bool? {
        guard let b = base(r), let v = read(b + 0x46) else { return nil }
        return v & 0x80 != 0
    }

    public mutating func setEnabled(regulator r: UInt32, _ enabled: Bool) -> DriverStatus {
        guard let b = base(r) else { return .invalidArgument }
        if enabled && kind == .pm8010 {
            let s = update(b + 0x45, 7, 7)
            guard s == .success else { return s }
        }
        return update(b + 0x46, 0x80, enabled ? 0x80 : 0)
    }

    public mutating func setVoltage(regulator r: UInt32, minimumMicrovolts lo: UInt32, maximumMicrovolts hi: UInt32) -> DriverStatus {
        guard let b = base(r), let v = Self.round(kind, r, lo), v <= hi else { return .invalidArgument }
        return write(b + 0x40, v / 1000, 2)
    }

    public mutating func voltage(regulator r: UInt32) -> UInt32? {
        guard let b = base(r), let v = read(b + 0x40, 2) else { return nil }
        return v * 1000
    }
}
