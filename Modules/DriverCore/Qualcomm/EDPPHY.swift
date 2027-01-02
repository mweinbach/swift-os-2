/// Diagnostics shared by the display drivers: the last step entered and the
/// raw register or status value seen when it failed.
public struct EDPTrace {
    public var step: StaticString = "idle"
    public var status = DriverStatus.success
    public var raw: UInt32 = 0
    public init() {}
    mutating func at(_ s: StaticString) { step = s }
    mutating func fail(_ s: DriverStatus, _ v: UInt32 = 0) -> DriverStatus { status = s; raw = v; return s }
    mutating func check(_ s: DriverStatus, _ v: UInt32 = 0) -> Bool {
        if s != .success { status = s; raw = v }
        return s == .success
    }
    public func write(_ w: inout TextWriter) {
        w.kv("step", step); w.kv("status", status.label)
        if raw != 0 { w.kv("raw", hex: UInt64(raw)) }
    }
}

enum EDPPHYTables {
    static let auxSetup: [13 of UInt8] = [0x00, 0x13, 0xa4, 0x00, 0x0a, 0x26, 0x0a, 0x03, 0x37, 0x03, 0x02, 0x02, 0x04]
    // Each entry is offset << 8 | value. With bit 31 set the low byte
    // indexes the per-rate row below.
    static let pllSetup: [31 of UInt32] = [
        0x18001, 0x1103b, 0xe402, 0xe00c, 0xe806, 0x16430, 0x80003c00, 0xf407,
        0x80012001, 0x7836, 0x7416, 0x7006, 0x80008802, 0x9000, 0x80009403, 0x80009804,
        0x80017405, 0xa03f, 0xa400, 0x14000, 0x80008006, 0x80008407, 0xbc0a, 0x80007c08,
        0x13c00, 0xdc1f, 0x80017009, 0x8000a80a, 0x8000ac0b, 0x8000580c, 0x80005c0d]
    static let rowSize = 19, rateValues = 14
    // Per-rate PLL values, then spread step, AUX-less setup and silence,
    // wake period, and pixel source divider. Rows: 1.62, 2.7, 5.4, 8.1 Gbit/s.
    static let perRate: [76 of UInt8] = [
        0x04, 0x04, 0x54, 0x00, 0x06, 0x76, 0x1c, 0x02, 0x14, 0x60, 0xfe, 0x00, 0x8d, 0x27, 0x83, 0x03, 0x06, 0x00, 0x00,
        0x03, 0x08, 0x46, 0x00, 0x05, 0x96, 0x08, 0x07, 0x14, 0x00, 0xae, 0x02, 0xf6, 0x20, 0x18, 0x04, 0x08, 0x11, 0x00,
        0x01, 0x08, 0x46, 0x00, 0x05, 0x56, 0x10, 0x0e, 0x14, 0x00, 0xae, 0x02, 0xf6, 0x20, 0x18, 0x09, 0x11, 0x33, 0x02,
        0x02, 0x08, 0x4f, 0xa0, 0x01, 0x96, 0x18, 0x15, 0x0a, 0x00, 0xa0, 0x01, 0x14, 0x25, 0x5b, 0x0f, 0x1a, 0x55, 0x01]
    static let laneSetup: [18 of UInt32] = [
        0x000f, 0x2000, 0x7c00, 0x4c00, 0x3403, 0x1810, 0x7801, 0x0406, 0x6400,
        0x6800, 0x1412, 0x6000, 0x1000, 0x1c03, 0x2804, 0x2c00, 0x3c60, 0x4060]
    // Per-unit lane trim: two termination offsets and two unnamed settings.
    static let trimAt: [4 of UInt8] = [0x44, 0x48, 0x88, 0x90]
    static let trimDefault: [4 of UInt8] = [0x06, 0x06, 0x44, 0x01]
    // Drive and emphasis codes, indexed by swing * 4 + emphasis.
    static let slowDrive: [16 of UInt8] = [0x07, 0x0f, 0x16, 0x1f, 0x0d, 0x16, 0x1e, 0xff, 0x11, 0x1b, 0xff, 0xff, 0x16, 0xff, 0xff, 0xff]
    static let slowEmphasis: [16 of UInt8] = [0x05, 0x11, 0x17, 0x1d, 0x05, 0x11, 0x18, 0xff, 0x06, 0x11, 0xff, 0xff, 0x00, 0xff, 0xff, 0xff]
    static let fastDrive: [16 of UInt8] = [0x0b, 0x11, 0x17, 0x1c, 0x10, 0x19, 0x1f, 0xff, 0x19, 0x1f, 0xff, 0xff, 0x1f, 0xff, 0xff, 0xff]
    static let fastEmphasis: [16 of UInt8] = [0x0c, 0x15, 0x19, 0x1e, 0x0b, 0x15, 0x19, 0xff, 0x0e, 0x14, 0xff, 0xff, 0x0d, 0xff, 0xff, 0xff]
}

/// The Glymur eDP PHY (qcom,glymur-dp-phy). Windows follow the device tree
/// order: common, lanes 0-1, lanes 2-3, PLL.
public struct EDPPHY<R: RegisterAccess, P: DeviceResources, C: DriverClock> {
    var common: R, tx0: R, tx1: R, pll: R
    public var resources: P
    var clock: C
    public private(set) var trace = EDPTrace()
    public private(set) var link: DisplayPortLink?
    public private(set) var isOn = false
    /// Trim for both lane pairs, packed one byte per setting.
    var trim0: UInt32 = 0, trim1: UInt32 = 0
    var trimmed = false

    /// Supported rates, as a mask for `DisplayPortCapabilities.read`.
    public static var rates: UInt8 { 0b1111 }

    public init?(common: R, tx0: R, tx1: R, pll: R, resources: P, clock: C) {
        guard common.apertureByteCount >= 0x114, tx0.apertureByteCount >= 0xe4, tx1.apertureByteCount >= 0xe4,
              pll.apertureByteCount >= 0x340 else { return nil }
        self.common = common; self.tx0 = tx0; self.tx1 = tx1; self.pll = pll
        self.resources = resources; self.clock = clock
    }

    /// Clock the PHY feeds to the pixel clock generator, in hertz.
    public static func pixelSourceHertz(_ rate: UInt32) -> UInt64 { rate == 162 ? 810_000_000 : 1_350_000_000 }

    static func row(_ rate: UInt32) -> Int? {
        let i = rate == 162 ? 0 : rate == 270 ? 1 : rate == 540 ? 2 : rate == 810 ? 3 : -1
        return i < 0 ? nil : i * EDPPHYTables.rowSize
    }
    static func value(_ i: Int) -> UInt32 { UInt32(EDPPHYTables.perRate[i]) }

    /// Remembers the lane trim firmware chose for this unit. Only reads.
    public mutating func adopt() {
        guard common.read32(0x1c) & 0x0d == 0x0d else { return }
        var i = 0
        trim0 = 0; trim1 = 0
        while i < 4 {
            let o = UInt64(EDPPHYTables.trimAt[i]), s = UInt32(i * 8)
            trim0 |= (tx0.read32(o) & 0xff) << s
            trim1 |= (tx1.read32(o) & 0xff) << s
            i += 1
        }
        trimmed = true
    }

    mutating func lanes(_ o: UInt64, _ v: UInt32) { tx0.write32(v, o); tx1.write32(v, o) }

    mutating func waitFor(_ r: inout R, _ o: UInt64, _ bits: UInt32) -> Bool {
        var w = r, v: UInt32 = 0
        let ok = clock.wait(microseconds: 10_000) { v = w.read32(o); return v & bits == bits }
        r = w
        if !ok { _ = trace.fail(.timedOut, v) }
        return ok
    }

    /// Powers the PHY far enough for AUX traffic.
    public mutating func powerUp() -> DriverStatus {
        if isOn { return .success }
        trace = EDPTrace(); trace.at("phy-power")
        guard trace.check(resources.setPowerDomain("", on: true)),
              trace.check(resources.setSupply("vdda-phy", on: true)),
              trace.check(resources.setSupply("vdda-pll", on: true)),
              trace.check(resources.setClocks("aux cfg_ahb ref", on: true)) else { return trace.status }
        trace.at("phy-init")
        pll.write32(0x3f, 0x2f4)
        common.write32(0x65, 0x1c)
        pll.write32(0x1f, 0xdc)
        common.write32(0x02, 0x1c)
        clock.delay(microseconds: 20_000)
        common.write32(0x7d, 0x1c)
        common.write32(0xfc, 0x20)
        var i = 0
        while i < 13 { common.write32(UInt32(EDPPHYTables.auxSetup[i]), 0x24 + UInt64(i) * 4); i += 1 }
        common.write32(0x1f, 0x58)
        clock.delay(microseconds: 20_000)
        isOn = true
        return .success
    }

    mutating func regulators(_ l: DisplayPortLink) {
        let v: UInt32 = l.rate == 540 && l.lanes == 4 ? 0x91 : 0xd0
        tx0.write32(v, 0x84); tx1.write32(l.lanes > 2 ? v : 0, 0x84)
        common.write32(0x03, 0xf0)
    }

    mutating func calibrationOff() { lanes(0xc8, 6); lanes(0xd0, 6) }

    /// Locks the PLL and brings up the requested lanes.
    public mutating func start(_ l: DisplayPortLink, spread: Bool) -> DriverStatus {
        guard isOn else { return .notReady }
        guard let row = Self.row(l.rate), l.lanes == 2 || l.lanes == 4 else { return trace.fail(.unsupported, l.rate) }
        let x = row + EDPPHYTables.rateValues, fastest = l.rate == 810, four = l.lanes == 4
        trace.at("phy-ready")
        common.write32(0x7d, 0x1c); common.write32(0xfc, 0x20)
        var w = pll
        guard waitFor(&w, 0x314, 0x80) else { pll = w; return trace.status }
        pll = w
        calibrationOff()
        common.write32(0x0f, 0x14); common.write32(0, 0xcc)
        common.write32(Self.value(x + 1), 0xdc); common.write32(Self.value(x + 2), 0xe0)
        common.write32(0x08, 0xd8); common.write32(Self.value(x + 3), 0xd4)
        common.write32(0x0f, 0x14)
        regulators(l)
        lanes(0x64, 0)
        if spread {
            pll.write32(1, 0xc0); pll.write32(0, 0xc4); pll.write32(0x6b, 0xcc); pll.write32(2, 0xd0)
            pll.write32(Self.value(x), 0x60); pll.write32(2, 0x64)
        } else { pll.write32(0, 0xc0) }
        var i = 0
        while i < EDPPHYTables.pllSetup.count {
            let e = EDPPHYTables.pllSetup[i]
            pll.write32(e >> 31 != 0 ? Self.value(row + Int(e & 0xff)) : e & 0xff, UInt64(e >> 8 & 0xffff))
            i += 1
        }
        common.write32(5, 0x7c); common.write32(5, 0xc0)
        common.write32(0x12, 0xe4); common.write32(0x12, 0xe8)
        i = 0
        while i < EDPPHYTables.laneSetup.count {
            let e = EDPPHYTables.laneSetup[i]
            lanes(UInt64(e >> 8), e & 0xff)
            i += 1
        }
        lanes(0x24, fastest ? 7 : 5)
        i = 0
        while i < 4 {
            let o = UInt64(EDPPHYTables.trimAt[i]), s = UInt32(i * 8), d = UInt32(EDPPHYTables.trimDefault[i])
            tx0.write32(trimmed ? trim0 >> s & 0xff : d, o)
            tx1.write32(trimmed ? trim1 >> s & 0xff : d, o)
            i += 1
        }
        common.write32(Self.value(x + 4), 0x74)
        common.write32(fastest ? 0xa0 : 0xa4, 0x2c)
        common.write32(0x01, 0x10); common.write32(0x05, 0x10); common.write32(0x01, 0x10); common.write32(0x09, 0x10)
        trace.at("phy-lock")
        pll.write32(0x20, 0x118)
        w = pll
        let locked = waitFor(&w, 0x33c, 1)
        pll = w
        guard locked else { return trace.status }
        common.write32(0x19, 0x10)
        let idle: UInt32 = four ? 0x1f : 0x1b
        tx0.write32(idle, 0x58); tx0.write32(3, 0x54); tx0.write32(4, 0x58); tx0.write32(0, 0x5c)
        tx1.write32(idle, 0x58); tx1.write32(3, 0x54); tx1.write32(4, 0x58)
        if !four { tx1.write32(0x50, 0x10) }
        tx1.write32(0, 0x5c)
        // Align the lanes.
        lanes(0x1c, 0x0f)
        common.write32(0x03, 0x78); common.write32(0x23, 0x78); common.write32(0x22, 0x78)
        lanes(0x1c, 0x0a)
        common.write32(0x3e, 0x78)
        common.write32(0x08, 0x10)
        clock.delay(microseconds: 500)
        common.write32(0x09, 0x10)
        trace.at("phy-start")
        w = common
        let up = waitFor(&w, 0x110, 2)
        common = w
        guard up else { return trace.status }
        trace.at("phy-calibrate")
        tx0.write32(7, 0xc8); tx0.write32(7, 0xd0)
        if four { tx1.write32(7, 0xc8); tx1.write32(7, 0xd0) }
        w = tx0
        var done = waitFor(&w, 0xe0, 3)
        tx0 = w
        if done && four { w = tx1; done = waitFor(&w, 0xe0, 3); tx1 = w }
        calibrationOff()
        guard done else { return trace.status }
        link = l
        return .success
    }

    public mutating func drive(swing: UInt8, emphasis: UInt8) -> DriverStatus {
        guard let l = link else { return .notReady }
        guard swing < 4, emphasis < 4 - swing else { return .invalidArgument }
        let i = Int(swing) * 4 + Int(emphasis), fast = l.rate > 270
        regulators(l)
        lanes(0x14, UInt32(fast ? EDPPHYTables.fastDrive[i] : EDPPHYTables.slowDrive[i]))
        lanes(0x04, UInt32(fast ? EDPPHYTables.fastEmphasis[i] : EDPPHYTables.slowEmphasis[i]))
        return .success
    }

    /// Moves the lane regulators from their training setting to the running one.
    public mutating func videoStarted() {
        if let l = link, l.rate == 540 && l.lanes == 4 { lanes(0x84, 0xd0) }
    }

    public mutating func stop() {
        guard isOn else { return }
        common.write32(0x02, 0x1c)
        link = nil
    }

    public mutating func powerDown() {
        guard isOn else { return }
        stop()
        isOn = false
        _ = resources.setClocks("ref cfg_ahb aux", on: false)
        _ = resources.setSupply("vdda-pll", on: false)
        _ = resources.setSupply("vdda-phy", on: false)
        _ = resources.setPowerDomain("", on: false)
    }
}
