public enum CamSSGeneration: UInt8 {
    /// X1E80100 and Glymur.
    case v680
    /// Kaanapali.
    case v1080
}

/// One CSID wired to its VFE, with the resources that power the pair.
public struct CamSSPath {
    public var generation: CamSSGeneration
    public var lite: Bool
    /// Hardware CSID number used by the routing wrapper.
    public var csidID: UInt8
    public var csid: MMIORange, vfe: MMIORange, wrapper: MMIORange
    /// GIC interrupt identifiers (SPI + 32).
    public var csidInterrupt: UInt32, vfeInterrupt: UInt32
    public var domain: StaticString?
    /// Space-separated clocks in power-up order, VFE clocks first.
    public var clocks: StaticString
    public var coreClock: StaticString, decoderClock: StaticString, receiverClock: StaticString
    /// Claimed by secure firmware on this board.
    public var reserved = false

    public init(generation: CamSSGeneration, lite: Bool, csidID: UInt8, csid: MMIORange, vfe: MMIORange, wrapper: MMIORange = MMIORange(),
                csidInterrupt: UInt32 = 0, vfeInterrupt: UInt32 = 0, domain: StaticString?, clocks: StaticString,
                coreClock: StaticString, decoderClock: StaticString, receiverClock: StaticString) {
        self.generation = generation; self.lite = lite; self.csidID = csidID; self.csid = csid; self.vfe = vfe; self.wrapper = wrapper
        self.csidInterrupt = csidInterrupt; self.vfeInterrupt = vfeInterrupt; self.domain = domain; self.clocks = clocks
        self.coreClock = coreClock; self.decoderClock = decoderClock; self.receiverClock = receiverClock
    }

    /// Device tree `reg-names` of this path's blocks.
    public var names: (csid: StaticString, vfe: StaticString) {
        switch (lite, csidID) {
        case (false, 0): return ("csid0", "vfe0")
        case (false, 1): return ("csid1", "vfe1")
        case (false, _): return ("csid2", "vfe2")
        case (true, 3): return ("csid_lite0", "vfe_lite0")
        default: return ("csid_lite1", "vfe_lite1")
        }
    }
}

public struct CamSSBlock {
    public var id: UInt8
    public var range: MMIORange
    public var interrupt: UInt32
    /// Clock controller identifiers for the block's clocks, in binding order.
    public var clock0: UInt32 = 0, clock1: UInt32 = 0, clock2: UInt32 = 0
}

public struct CamSSClock {
    public var name: StaticString
    public var id: UInt32
    /// Provided by the global clock controller instead of the camera one.
    public var global: Bool
}

public struct CamSSBandwidth {
    public var name: StaticString
    public var averageKBps: UInt32, peakKBps: UInt32
}

/// Built-in description of the Glymur camera subsystem for boards whose
/// device tree has no "qcom,glymur-camss" node. Clock and domain numbers
/// are those of the camera clock controller at `clockController`.
public enum CamSSGlymur {
    public static var clockController: MMIORange { MMIORange(base: 0xade_0000, length: 0x2_0000) }
    public static var wrapper: MMIORange { MMIORange(base: 0xacb_6000, length: 0x1000) }
    public static var topDomain: UInt32 { 4 }
    /// Streams 0x800 and 0x820.
    public static var dma: DMARequirements { DMARequirements(translation: .iommu, addressBits: 32, coherent: false, streamID: 0x800) }
    public static var streamMask: UInt32 { 0x20 }

    public static var pathCount: Int { 4 }

    /// 0 and 1 are the full front ends, 2 and 3 the lite ones. The last is
    /// the secure ISP ("SISP") in ACPI and is marked reserved.
    public static func path(_ i: Int) -> CamSSPath? {
        func r(_ b: UInt64, _ n: UInt64) -> MMIORange { MMIORange(base: b, length: n) }
        switch i {
        case 0:
            return CamSSPath(generation: .v680, lite: false, csidID: 0, csid: r(0xacb_7000, 0x2000), vfe: r(0xac6_2000, 0xf000), wrapper: wrapper,
                             csidInterrupt: 633, vfeInterrupt: 302, domain: "ife0",
                             clocks: "camnoc_rt_axi camnoc_nrt_axi cpas_ahb cpas_fast_ahb cpas_vfe0 vfe0_fast_ahb vfe0 gcc_axi_hf gcc_axi_sf csid csid_csiphy_rx",
                             coreClock: "vfe0", decoderClock: "csid", receiverClock: "csid_csiphy_rx")
        case 1:
            return CamSSPath(generation: .v680, lite: false, csidID: 1, csid: r(0xacb_9000, 0x2000), vfe: r(0xac7_1000, 0xf000), wrapper: wrapper,
                             csidInterrupt: 635, vfeInterrupt: 303, domain: "ife1",
                             clocks: "camnoc_rt_axi camnoc_nrt_axi cpas_ahb cpas_fast_ahb cpas_vfe1 vfe1_fast_ahb vfe1 gcc_axi_hf gcc_axi_sf csid csid_csiphy_rx",
                             coreClock: "vfe1", decoderClock: "csid", receiverClock: "csid_csiphy_rx")
        case 2, 3:
            let o = UInt64(i - 2) * 0x4000
            var p = CamSSPath(generation: .v680, lite: true, csidID: UInt8(i + 1), csid: r(0xacc_6000 + o, 0x1000), vfe: r(0xacc_7000 + o, 0x2000),
                              wrapper: wrapper, csidInterrupt: i == 2 ? 489 : 468, vfeInterrupt: i == 2 ? 490 : 892, domain: nil,
                              clocks: "camnoc_rt_axi camnoc_nrt_axi cpas_ahb vfe_lite_ahb cpas_vfe_lite vfe_lite vfe_lite_csid gcc_axi_hf gcc_axi_sf cpas_fast_ahb vfe_lite_cphy_rx",
                              coreClock: "vfe_lite", decoderClock: "vfe_lite_csid", receiverClock: "vfe_lite_cphy_rx")
            p.reserved = i == 3
            return p
        default: return nil
        }
    }

    /// The PHY behind input `port` 0-2. Clocks: core, timer, ahb.
    public static func phy(port: Int) -> CamSSBlock? {
        guard port >= 0, port < 3 else { return nil }
        let id: UInt8 = port == 2 ? 4 : UInt8(port)
        return CamSSBlock(id: id, range: MMIORange(base: 0xace_4000 + UInt64(id) * 0x2000, length: 0x2000),
                          interrupt: port == 2 ? 154 : 509 + UInt32(port), clock0: 31 + UInt32(port), clock1: 22 + UInt32(port) * 2, clock2: 13)
    }

    public static func pattern(_ i: Int) -> CamSSBlock? {
        i >= 0 && i < 3 ? CamSSBlock(id: UInt8(i), range: MMIORange(base: 0xacf_6000 + UInt64(i) * 0x1000, length: 0x1000), interrupt: 0) : nil
    }

    /// CCI controllers. Clocks: ahb, cci.
    public static func cci(_ i: Int) -> CamSSBlock? {
        i == 0 || i == 1 ? CamSSBlock(id: UInt8(i), range: MMIORange(base: 0xac1_5000 + UInt64(i) * 0x1000, length: 0x1000),
                                      interrupt: i == 0 ? 488 : 891, clock0: 14, clock1: 9 + UInt32(i) * 2) : nil
    }

    /// SDA pin of a CCI bus; SCL is the next pin. CCI1 bus 1 uses the
    /// "asc_cci" function, the others "cci_i2c_sda" and "cci_i2c_scl".
    public static func cciPin(controller: Int, master: Int) -> UInt32? {
        switch (controller, master) { case (0, 0): return 101; case (0, 1): return 103; case (1, 0): return 105; case (1, 1): return 235; default: return nil }
    }

    public static func domain(_ name: UnsafeRawBufferPointer) -> UInt32? {
        Bytes.equal(name, "ife0") ? 1 : Bytes.equal(name, "ife1") ? 2 : Bytes.equal(name, "top") ? topDomain : nil
    }

    public static func bandwidth(_ i: Int) -> CamSSBandwidth? {
        switch i {
        case 0: return CamSSBandwidth(name: "ahb", averageKBps: 150_000, peakKBps: 300_000)
        case 1: return CamSSBandwidth(name: "hf_mnoc", averageKBps: 2_097_152, peakKBps: 2_097_152)
        case 2: return CamSSBandwidth(name: "sf_mnoc", averageKBps: 2_097_152, peakKBps: 2_097_152)
        case 3: return CamSSBandwidth(name: "sf_icp_mnoc", averageKBps: 2_097_152, peakKBps: 2_097_152)
        default: return nil
        }
    }

    public static func clock(_ i: Int) -> CamSSClock? {
        let n: StaticString, id: UInt32
        switch i {
        case 0: (n, id) = ("camnoc_nrt_axi", 4)
        case 1: (n, id) = ("camnoc_rt_axi", 5)
        case 2: (n, id) = ("core_ahb", 13)
        case 3: (n, id) = ("cpas_ahb", 14)
        case 4: (n, id) = ("cpas_fast_ahb", 16)
        case 5: (n, id) = ("cpas_vfe0", 17)
        case 6: (n, id) = ("cpas_vfe1", 18)
        case 7: (n, id) = ("cpas_vfe_lite", 19)
        case 8: (n, id) = ("csid", 28)
        case 9: (n, id) = ("csid_csiphy_rx", 30)
        case 10: (n, id) = ("gcc_axi_hf", 30)
        case 11: (n, id) = ("gcc_axi_sf", 31)
        case 12: (n, id) = ("vfe0", 39)
        case 13: (n, id) = ("vfe0_fast_ahb", 42)
        case 14: (n, id) = ("vfe1", 43)
        case 15: (n, id) = ("vfe1_fast_ahb", 46)
        case 16: (n, id) = ("vfe_lite", 48)
        case 17: (n, id) = ("vfe_lite_ahb", 47)
        case 18: (n, id) = ("vfe_lite_cphy_rx", 50)
        case 19: (n, id) = ("vfe_lite_csid", 51)
        default: return nil
        }
        return CamSSClock(name: n, id: id, global: i == 10 || i == 11)
    }

    public static func clock(named name: UnsafeRawBufferPointer) -> CamSSClock? {
        var i = 0
        while let c = clock(i) { if Bytes.equal(name, c.name) { return c }; i += 1 }
        return nil
    }
}

/// Wiring of the front camera on the Lenovo Yoga Slim 7x (83QR). ACPI does
/// not name the sensor; these values come from a third-party report for the
/// same model number and should be confirmed by reading the sensor ID.
public enum CamSSYogaCamera {
    public static var model: CameraSensorModel? { .ov08x40(lanes: 4) }
    public static var address: UInt16 { 0x10 }
    /// Other address the same sensor commonly uses.
    public static var alternateAddress: UInt16 { 0x36 }
    public static var cci: Int { 1 }
    public static var cciMaster: Int { 1 }
    public static var port: Int { 2 }
    public static var lanes: UInt8 { 4 }
    public static var linkHertz: UInt64 { 400_000_000 }
    /// Active low.
    public static var resetPin: UInt32 { 239 }
    public static var clockID: UInt32 { 69 }
    public static var clockPin: UInt32 { 100 }
    public static var indicatorPin: UInt32 { 111 }
    /// Active low.
    public static var privacyPin: UInt32 { 99 }
    /// PM8010 camera PMIC on the I2C bus at `pmicBus`.
    public static var pmicBus: UInt64 { 0xb9_4000 }
    public static var pmicAddress: UInt16 { 0x08 }
    public static var pmicResetPin: UInt32 { 106 }

    /// PM8010 LDO number and voltage for a sensor supply.
    public static func supply(_ name: UnsafeRawBufferPointer) -> (ldo: UInt8, microvolts: UInt32)? {
        if Bytes.equal(name, "avdd") { return (7, 2_800_000) }
        if Bytes.equal(name, "dovdd") { return (4, 1_800_000) }
        if Bytes.equal(name, "dvdd") { return (2, 1_104_000) }
        return nil
    }
}

extension CamSSPath {
    /// A path of the 1080 generation ("qcom,kaanapali-camss"). Indices 0-2
    /// are full front ends, 3 and 4 lite ones.
    public static func v1080(_ i: Int, csid: MMIORange, vfe: MMIORange) -> CamSSPath? {
        let d: StaticString?, c: StaticString, core: StaticString
        switch i {
        case 0: (d, core, c) = ("ife0", "vfe0", "cpas_fast_ahb cpas_ahb gcc_axi_hf vfe0_fast_ahb vfe0 cpas_vfe0 cpas_vfe1 cpas_vfe2 camnoc_rt_axi camnoc_nrt_axi qdss_debug_xo csid csiphy_rx")
        case 1: (d, core, c) = ("ife1", "vfe1", "cpas_fast_ahb cpas_ahb gcc_axi_hf vfe1_fast_ahb vfe1 cpas_vfe0 cpas_vfe1 cpas_vfe2 camnoc_rt_axi camnoc_nrt_axi qdss_debug_xo csid csiphy_rx")
        case 2: (d, core, c) = ("ife2", "vfe2", "cpas_fast_ahb cpas_ahb gcc_axi_hf vfe2_fast_ahb vfe2 cpas_vfe0 cpas_vfe1 cpas_vfe2 camnoc_rt_axi camnoc_nrt_axi qdss_debug_xo csid csiphy_rx")
        case 3, 4: (d, core, c) = (nil, "vfe_lite", "cpas_fast_ahb cpas_ahb gcc_axi_hf vfe_lite_ahb vfe_lite cpas_vfe_lite camnoc_rt_axi camnoc_nrt_axi qdss_debug_xo vfe_lite_csid vfe_lite_cphy_rx")
        default: return nil
        }
        let lite = i >= 3
        return CamSSPath(generation: .v1080, lite: lite, csidID: UInt8(i), csid: csid, vfe: vfe, domain: d, clocks: c, coreClock: core,
                         decoderClock: lite ? "vfe_lite_csid" : "csid", receiverClock: lite ? "vfe_lite_cphy_rx" : "csiphy_rx")
    }

    /// Lowest supported core clock above `need`, or nil when none suffices.
    func coreRate(above need: UInt64) -> UInt64? {
        var i = lite ? 10 : generation == .v1080 ? 5 : 0
        let end = lite ? 13 : i + 5
        while i < end { if UInt64(Self.rates[i]) > need { return UInt64(Self.rates[i]) }; i += 1 }
        return nil
    }
    static let rates: [13 of UInt32] = [345_600_000, 432_000_000, 594_000_000, 675_000_000, 727_000_000,
                                        360_280_000, 480_000_000, 630_000_000, 716_000_000, 833_000_000,
                                        266_666_667, 400_000_000, 480_000_000]
}

/// Bandwidth votes for the camera interconnect paths, which
/// `DeviceResources` does not cover.
public struct CamSSInterconnect {
    let context: UnsafeMutableRawPointer
    let vote: (UnsafeMutableRawPointer, UInt32, UInt32, UInt32) -> DriverStatus
    let paths: (UInt32, UInt32, UInt32, UInt32)
    let count: Int

    /// Controller path identifiers in `interconnect-names` order.
    public init<I: InterconnectController>(_ controller: UnsafeMutablePointer<I>, ahb: UInt32, hf: UInt32, sf: UInt32? = nil, icp: UInt32? = nil) {
        context = UnsafeMutableRawPointer(controller)
        vote = { c, p, a, k in c.assumingMemoryBound(to: I.self).pointee.vote(path: p, averageKBps: a, peakKBps: k) }
        paths = (ahb, hf, sf ?? 0, icp ?? 0)
        count = sf == nil ? 2 : icp == nil ? 3 : 4
    }

    func apply(_ on: Bool) -> DriverStatus {
        var i = 0
        while i < count, let b = CamSSGlymur.bandwidth(i) {
            let p = i == 0 ? paths.0 : i == 1 ? paths.1 : i == 2 ? paths.2 : paths.3
            let s = vote(context, p, on ? b.averageKBps : 0, on ? b.peakKBps : 0)
            if on && s != .success { _ = apply(false); return s }
            i += 1
        }
        return .success
    }
}
