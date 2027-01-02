/// Ordered power-up of a clock list with rollback.
struct CamSSClocks {
    var on = 0

    static func name(_ list: StaticString, _ index: Int) -> UnsafeRawBufferPointer? {
        let all = Bytes.view(list)
        var o = 0, i = 0
        while o < all.count {
            var e = o
            while e < all.count && all[e] != 32 { e += 1 }
            if e > o {
                if i == index { return Bytes.part(all, o, e - o) }
                i += 1
            }
            o = e + 1
        }
        return nil
    }

    mutating func enable<Res: DeviceResources>(_ list: StaticString, _ r: inout Res) -> DriverStatus {
        while let n = Self.name(list, on) {
            let s = r.setClock(named: n, on: true)
            if s != .success { return s }
            on += 1
        }
        return .success
    }

    mutating func disable<Res: DeviceResources>(_ list: StaticString, _ r: inout Res) {
        while on > 0 {
            on -= 1
            if let n = Self.name(list, on) { _ = r.setClock(named: n, on: false) }
        }
    }
}

/// Lane wiring between a sensor and a D-PHY.
public struct CamSSLanes: Equatable {
    public var count: UInt8
    /// Zero-based physical lane for each logical lane, one nibble each.
    public var map: UInt16
    /// Bit 0 inverts the clock lane, bits 1-4 the logical data lanes, in
    /// the order of the device tree `lane-polarities` property.
    public var inverted: UInt8

    public init(count: UInt8 = 4, map: UInt16 = 0x3210, inverted: UInt8 = 0) {
        self.count = count; self.map = map; self.inverted = inverted
    }

    func physical(_ i: Int) -> Int { Int(map >> UInt16(i * 4)) & 0xf }
    var assignment: UInt32 { UInt32(map) & ((1 << (UInt32(count) * 4)) - 1) }

    var isValid: Bool {
        guard count >= 1, count <= 4, inverted < 0x20 else { return false }
        var seen = 0, i = 0
        while i < Int(count) {
            let p = physical(i)
            if p > 3 || seen & (1 << p) != 0 { return false }
            seen |= 1 << p; i += 1
        }
        return true
    }
}

/// Qualcomm CSI-2 receiver PHY in D-PHY mode ("qcom,x1e80100-csi2-phy").
public struct CamSSPhy<R: RegisterAccess, Res: DeviceResources, C: DriverClock> {
    var regs: R
    public var resources: Res
    var clock: C
    /// Hardware PHY number, as the CSID selects it.
    public let id: UInt8
    public let lanes: CamSSLanes
    let statusBase: UInt64
    var clocks = CamSSClocks()
    var rails = 0
    public private(set) var running = false
    public private(set) var version: UInt32 = 0
    public private(set) var settle: UInt8 = 0
    /// Index of the supply, domain, or clock that failed.
    public private(set) var lastError: UInt32 = 0

    public init?(regs: R, resources: Res, clock: C, id: UInt8, lanes: CamSSLanes = CamSSLanes(), generation: CamSSGeneration = .v680) {
        guard regs.apertureByteCount >= 0x1200, id < 8, lanes.isValid else { return nil }
        self.regs = regs; self.resources = resources; self.clock = clock; self.id = id; self.lanes = lanes
        statusBase = generation == .v1080 ? 0x1138 : 0x10b0
    }

    static var clockList: StaticString { "core timer ahb" }

    mutating func rail(_ i: Int, _ on: Bool) -> DriverStatus {
        switch i {
        case 0: return resources.setSupply("vdda-0p9", on: on)
        case 1: return resources.setSupply("vdda-1p2", on: on)
        case 2: return resources.setPowerDomain("mmcx", on: on)
        case 3: return resources.setPowerDomain("mx", on: on)
        default: return resources.setPowerDomain("top", on: on)
        }
    }

    /// High-speed settle time of 85 ns plus 6 unit intervals, in timer ticks
    /// less the fixed latency of 6.
    public static func settleCount(linkHertz: UInt64, timerHertz: UInt64) -> UInt8? {
        guard linkHertz >= 10_000_000, linkHertz <= 4_000_000_000, timerHertz >= 10_000_000, timerHertz <= 2_000_000_000 else { return nil }
        let ps: UInt64 = 1_000_000_000_000
        let n = (85_000 + 6 * (ps / linkHertz / 2)) / (ps / timerHertz)
        return n > 6 && n <= 261 ? UInt8(n - 6) : nil
    }

    public mutating func start(linkHertz: UInt64) -> DriverStatus {
        guard !running else { return .success }
        let need = linkHertz / 4
        guard linkHertz >= 10_000_000, need <= 480_000_000 else { lastError = 0x100; return .unsupported }
        while rails < 5 {
            let s = rail(rails, true)
            if s != .success { lastError = UInt32(rails); stop(); return s }
            rails += 1
        }
        _ = resources.setClockRate("core", hertz: need <= 300_000_000 ? 300_000_000 : need <= 400_000_000 ? 400_000_000 : 480_000_000)
        let want: UInt64 = need <= 266_666_667 ? 266_666_667 : 400_000_000
        let timer = resources.setClockRate("timer", hertz: want) ?? want
        guard let n = Self.settleCount(linkHertz: linkHertz, timerHertz: timer) else {
            lastError = UInt32(truncatingIfNeeded: timer); stop(); return .unsupported
        }
        settle = n
        let s = clocks.enable(Self.clockList, &resources)
        if s != .success { lastError = 0x10 + UInt32(clocks.on); stop(); return s }

        regs.write32(1, 0x1000)
        clock.delay(microseconds: 5000)
        regs.write32(0, 0x1000)
        regs.write32(2, 0x1018)
        version = 0
        var i = 0
        while i < 4 { version |= (regs.read32(statusBase + 0x30 + UInt64(i * 4)) & 0xff) << UInt32(i * 8); i += 1 }

        var mask: UInt32 = 0x80
        i = 0
        while i < Int(lanes.count) { mask |= 1 << UInt32(lanes.physical(i) * 2); i += 1 }
        regs.write32(mask, 0x1014)
        if lanes.inverted & 1 != 0 { regs.write32(4, 0xe24) }
        i = 0
        while i < Int(lanes.count) {
            if lanes.inverted & (2 << UInt8(i)) != 0 { regs.write32(4, UInt64(lanes.physical(i)) * 0x400 + 0x24) }
            i += 1
        }
        regs.write32(1, 0x1018); regs.write32(2, 0x101c); regs.write32(0, 0x1000)
        regs.write32(0x7a, 0x101c); regs.write32(1, 0x1018)
        // All lanes are programmed; the clock lane goes after the first.
        dataLane(0); clockLane(); dataLane(1); dataLane(2); dataLane(3)
        i = 0
        while i < 11 { regs.write32(0, 0x102c + UInt64(i * 4)); i += 1 }
        running = true
        return .success
    }

    public mutating func stop() {
        if running { regs.write32(0, 0x1014); regs.write32(0, 0x1018); running = false }
        clocks.disable(Self.clockList, &resources)
        while rails > 0 { rails -= 1; _ = rail(rails, false) }
    }

    mutating func put(_ w: UInt32, _ base: UInt64) {
        regs.write32(w & 0x20000 != 0 ? UInt32(settle) : w & 0xff, base + UInt64((w >> 8) & 0xff))
        if w & 0x10000 != 0 { clock.delay(microseconds: 1) }
    }
    mutating func dataLane(_ n: UInt64) { var i = 0; while i < 17 { put(CamSSPhyTable.data[i], n * 0x400); i += 1 } }
    mutating func clockLane() { var i = 0; while i < 19 { put(CamSSPhyTable.clockLaneSettings[i], 0xe00); i += 1 } }
}

// Offset << 8 | value; bit 16 waits 1 us, bit 17 substitutes the settle count.
enum CamSSPhyTable {
    static let data: [17 of UInt32] = [0x09400, 0x0a000, 0x0900f, 0x09808, 0x19407, 0x03000, 0x0008e, 0x038fe, 0x02c01,
                                       0x0340f, 0x01c0a, 0x01460, 0x03cb8, 0x0040c, 0x02000, 0x20810, 0x01052]
    static let clockLaneSettings: [19 of UInt32] = [0x09400, 0x0a000, 0x0900f, 0x09808, 0x19407, 0x03000, 0x02804, 0x00080, 0x00cff, 0x0381f,
                                                    0x02c01, 0x0340f, 0x01c0a, 0x01460, 0x03cb8, 0x0040c, 0x02000, 0x20810, 0x01052]
}
