enum USB3PHYTable {
    static let count = 296
    /// Offset in bits 23:8 and value in 7:0.
    static let setup: [296 of UInt32] = [
        0x1000e1, 0x100401, 0x101006, 0x101416, 0x101836, 0x101c02, 0x10201a, 0x102441,
        0x102841, 0x102c00, 0x1030ab, 0x1034aa, 0x103801, 0x103c13, 0x1040ff, 0x10484d,
        0x104c03, 0x105095, 0x10541e, 0x10584b, 0x105c0f, 0x1060e1, 0x106401, 0x107006,
        0x107416, 0x107836, 0x107c05, 0x10800a, 0x10841a, 0x108841, 0x108c00, 0x1090ab,
        0x1094aa, 0x109801, 0x109c00, 0x10a0ff, 0x10a84d, 0x10ac03, 0x10bc0a, 0x10c001,
        0x10cc62, 0x10d002, 0x10e80a, 0x10f40f, 0x10f80f, 0x11101a, 0x112004, 0x112404,
        0x113c00, 0x114014, 0x1170a0, 0x117476, 0x11800a, 0x11a001, 0x12b800, 0x12d840,
        0x12dc01, 0x12e060, 0x12f025, 0x12f433, 0x12fcaf, 0x405c85, 0x40840d, 0x40a000,
        0x40a400, 0x40a880, 0x40ac8e, 0x40b013, 0x40cc0c, 0x40d040, 0x40d411, 0x40d801,
        0x40ec20, 0x410002, 0x40f410, 0x410c00, 0x411000, 0x412800, 0x413000, 0x4154a4,
        0x4158a2, 0x415c6e, 0x416051, 0x41640a, 0x416826, 0x416c12, 0x41702a, 0x41741c,
        0x417893, 0x417c7c, 0x418064, 0x418404, 0x418857, 0x418c12, 0x41901a, 0x41d80c,
        0x424826, 0x424c26, 0x425026, 0x425426, 0x427411, 0x427811, 0x428403, 0x428803,
        0x42b415, 0x42b800, 0x42bc19, 0x42c000, 0x42dc22, 0x42ecff, 0x42f000, 0x42f4ff,
        0x42f800, 0x431016, 0x43140a, 0x43342f, 0x434000, 0x434400, 0x435485, 0x435845,
        0x436400, 0x436800, 0x43a80c, 0x43aca3, 0x43b004, 0x43b40e, 0x43b814, 0x43bc00,
        0x43c066, 0x43ccff, 0x43d032, 0x43f807, 0x43fc0a, 0x440c05, 0x441005, 0x442476,
        0x442855, 0x443020, 0x443400, 0x443c33, 0x444043, 0x444800, 0x444c51, 0x441cd5,
        0x4454f5, 0x445c1f, 0x446007, 0x4468d0, 0x44841f, 0x448888, 0x448c88, 0x449c00,
        0x44a800, 0x44d40a, 0x44d80a, 0x44dcaa, 0x44fc77, 0x450c00, 0x4514dd, 0x4518d8,
        0x45941c, 0x45981c, 0x459c18, 0x45a010, 0x45a400, 0x45ac10, 0x45e81c, 0x46241c,
        0x489837, 0x505c85, 0x50840d, 0x50a000, 0x50a400, 0x50a880, 0x50ac8e, 0x50b013,
        0x50cc0c, 0x50d040, 0x50d411, 0x50d801, 0x50ec20, 0x510002, 0x50f410, 0x510c00,
        0x511000, 0x512800, 0x513000, 0x5154a4, 0x5158a2, 0x515c6e, 0x516051, 0x51640a,
        0x516826, 0x516c12, 0x51702a, 0x51741c, 0x517893, 0x517c7c, 0x518064, 0x518404,
        0x518857, 0x518c12, 0x51901a, 0x51d80c, 0x524826, 0x524c26, 0x525026, 0x525426,
        0x527411, 0x527811, 0x528403, 0x528803, 0x52b415, 0x52b800, 0x52bc19, 0x52c000,
        0x52dc22, 0x52ecff, 0x52f000, 0x52f4ff, 0x52f800, 0x531016, 0x53140a, 0x53342f,
        0x534000, 0x534400, 0x535485, 0x535845, 0x536400, 0x536800, 0x53a80c, 0x53aca3,
        0x53b004, 0x53b40e, 0x53b814, 0x53bc00, 0x53c066, 0x53ccff, 0x53d032, 0x53f807,
        0x53fc0a, 0x540c05, 0x541005, 0x542476, 0x542855, 0x543020, 0x543400, 0x543c33,
        0x544043, 0x544800, 0x544c51, 0x541cd5, 0x5454f5, 0x545c1f, 0x546007, 0x5468d0,
        0x54841f, 0x548888, 0x548c88, 0x549c00, 0x54a800, 0x54d40a, 0x54d80a, 0x54dcaa,
        0x54fc77, 0x550c00, 0x5514dd, 0x5518d8, 0x55941c, 0x55981c, 0x559c18, 0x55a010,
        0x55a400, 0x55ac10, 0x55e81c, 0x56241c, 0x589837, 0x16c4c4, 0x16c889, 0x16cc20,
        0x16d813, 0x16dc21, 0x178855, 0x1790e7, 0x179403, 0x17aca4, 0x17b00a, 0x17b404,
        0x17c0d4, 0x17c430, 0x17d00c, 0x17dc4b, 0x17ec00, 0x140801, 0x1918f8, 0x193c07,
    ]
}

/// SuperSpeed half of the Glymur USB3/DisplayPort combo PHY
/// (qcom,glymur-qmp-usb3-dp-phy). DisplayPort stays off.
public struct USB3QMPPHY<R: RegisterAccess, P: DeviceResources, C: DriverClock>: PHYDriver {
    static var pcs: UInt64 { 0x1600 }
    public var regs: R
    public var resources: P
    public var clock: C
    /// The plug is upside down, so the lanes swap.
    public var flipped: Bool
    public var timeout: UInt64 = 20_000
    public private(set) var step = USBPHYStep.off
    public private(set) var failedStep = USBPHYStep.off
    public private(set) var status = DriverStatus.success
    /// PCS status behind a timeout, or the index of a resource that failed.
    public private(set) var lastError: UInt32 = 0
    var held = BitSet64()
    var on = false

    public init(regs: R, resources: P, clock: C, flipped: Bool = false) {
        self.regs = regs; self.resources = resources; self.clock = clock; self.flipped = flipped
    }

    public var isOn: Bool { on }

    static func name(_ i: Int) -> StaticString {
        switch i {
        case 0: ""
        case 1: "vdda-phy"
        case 2: "vdda-pll"
        case 3: "refgen"
        case 4: "aux"
        case 5: "ref"
        case 6: "com_aux"
        default: "usb3_pipe"
        }
    }

    mutating func toggle(_ i: Int, _ on: Bool) -> DriverStatus {
        let n = Self.name(i)
        if i == 0 { return resources.setPowerDomain(n, on: on) }
        return i < 4 ? resources.setSupply(n, on: on) : resources.setClock(n, on: on)
    }

    mutating func take(_ first: Int, _ last: Int) -> DriverStatus {
        var i = first
        while i <= last {
            let s = toggle(i, true)
            if s == .success { held.insert(i) }
            else if s != .unsupported || i == 4 || i == 7 { lastError = UInt32(i); return s }
            i += 1
        }
        return .success
    }

    mutating func drop(from first: Int) {
        var i = 7
        while i >= first {
            if held.contains(i) { _ = toggle(i, false); held.remove(i) }
            i -= 1
        }
    }

    mutating func reset(_ on: Bool) -> DriverStatus {
        let s = USBPHYTables.optional(resources.setReset("phy", asserted: on))
        return s == .success ? USBPHYTables.optional(resources.setReset("common", asserted: on)) : s
    }

    mutating func release() {
        _ = reset(true)
        drop(from: 0)
    }

    mutating func fail(_ s: DriverStatus) -> DriverStatus {
        failedStep = step; status = s; step = .failed
        release()
        return s
    }

    public mutating func powerOn() -> DriverStatus {
        if on { return .success }
        status = .success; lastError = 0; failedStep = .off
        step = .supply
        guard regs.apertureByteCount >= 0x6000 else { failedStep = step; status = .invalidArgument; step = .failed; return status }
        var s = take(0, 3)
        guard s == .success else { return fail(s) }
        step = .reset
        s = reset(true)
        if s == .success { clock.delay(microseconds: 10); s = reset(false) }
        guard s == .success else { return fail(s) }
        step = .clock
        s = take(4, 7)
        guard s == .success else { return fail(s) }

        step = .enable
        regs.modify32(0x08, set: 1)
        regs.modify32(0x1c, set: 0x3f)          // every sub-block held in reset
        regs.modify32(0x108, clear: 1)
        regs.modify32(0x110, clear: 1)
        regs.write32(flipped ? 3 : 2, 0x10)
        regs.write32(1, 0x00)                   // USB3 alone
        regs.modify32(0x1c, clear: 0x0c)
        regs.modify32(0x0c, clear: 3)
        regs.modify32(0x04, clear: 1)
        let p = Self.pcs
        regs.modify32(p + 0x40, set: 1)

        step = .tune
        var i = 0
        while i < USB3PHYTable.count {
            let t = USB3PHYTable.setup[i]
            regs.write32(t & 0xff, UInt64(t >> 8))
            i += 1
        }
        regs.modify32(p, clear: 1)
        regs.modify32(p + 0x44, set: 3)

        step = .ready
        var r = regs, v: UInt32 = 0
        let ok = clock.wait(microseconds: timeout) { v = r.read32(p + 0x14); return v & 0x40 == 0 }
        regs = r
        guard ok else { lastError = v; halt(); return fail(.timedOut) }
        on = true; step = .on
        return .success
    }

    mutating func halt() {
        let p = Self.pcs
        regs.modify32(p, set: 1)
        regs.modify32(p + 0x44, clear: 3)
        regs.modify32(p + 0x40, clear: 1)
    }

    public mutating func powerOff() -> DriverStatus {
        guard on else { return .success }
        halt()
        release()
        on = false; step = .off
        return .success
    }

    public mutating func setMode(_ mode: UInt32, flipped f: Bool) -> DriverStatus {
        guard mode == 1 || mode == 2 else { return .invalidArgument }
        if f == flipped { return .success }
        guard on else { flipped = f; return .success }
        _ = powerOff()
        flipped = f
        return powerOn()
    }
}

/// The high-speed and SuperSpeed PHYs of one port. A SuperSpeed PHY that
/// fails to start leaves the port usable at high speed.
public struct USBPHYPair<H: PHYDriver, S: PHYDriver>: PHYDriver {
    public var high: H
    public var superSpeed: S?
    public var flipped: Bool
    public private(set) var superSpeedStatus = DriverStatus.unsupported

    public init(high: H, superSpeed: S?, flipped: Bool = false) {
        self.high = high; self.superSpeed = superSpeed; self.flipped = flipped
    }

    public var hasSuperSpeed: Bool { superSpeedStatus == .success }
    public var carriesSuperSpeed: Bool { hasSuperSpeed }

    public mutating func powerOn() -> DriverStatus {
        let s = high.powerOn()
        guard s == .success else { return s }
        if superSpeed != nil { superSpeedStatus = superSpeed!.powerOn() }
        return .success
    }

    public mutating func powerOff() -> DriverStatus {
        if hasSuperSpeed { _ = superSpeed?.powerOff(); superSpeedStatus = .notReady }
        return high.powerOff()
    }

    public mutating func setMode(_ mode: UInt32, flipped: Bool) -> DriverStatus {
        if hasSuperSpeed { superSpeedStatus = superSpeed!.setMode(mode, flipped: self.flipped) }
        return high.setMode(mode, flipped: self.flipped)
    }
}
