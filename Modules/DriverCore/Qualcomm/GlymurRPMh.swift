/// Hardware facts about one regulator on the PMICs that ship with Glymur.
public struct GlymurRegulator {
    public enum Kind: UInt8 { case buck, lowLDO, highLDO, midLDO, boost }
    public var kind: Kind
    /// Prefix of the `*-supply` property on the PMIC node that feeds it.
    public var supply: UnsafeRawBufferPointer

    public var minimum: UInt32 {
        switch kind {
        case .buck: return 252_000
        case .lowLDO: return 320_000
        case .highLDO: return 1_504_000
        case .midLDO: return 1_800_000
        case .boost: return 3_000_000
        }
    }
    public var maximum: UInt32 {
        switch kind {
        case .buck: return 2_744_000
        case .lowLDO: return 2_000_000
        case .highLDO: return 3_544_000
        case .midLDO: return 3_296_000
        case .boost: return 3_992_000
        }
    }

    /// The lowest voltage the hardware produces at or above `microvolts`.
    public func round(_ microvolts: UInt32) -> UInt32? {
        guard microvolts <= maximum else { return nil }
        var base = minimum, step: UInt32 = 8000
        if kind == .boost { step = 32_000 }
        if kind == .buck { if microvolts <= 1_472_000 { step = 4000 } else { base = 1_480_000 } }
        guard microvolts > base else { return base }
        return base + (microvolts - base + step - 1) / step * step
    }

    /// Hardware mode for a `regulator-initial-mode` value.
    public func mode(_ requested: UInt32) -> UInt32? {
        switch requested {
        case 0: return kind == .boost ? nil : 3
        case 1: return 4
        case 2: return kind == .buck || kind == .boost ? 6 : kind == .midLDO ? nil : 5
        case 3: return 7
        default: return nil
        }
    }
}

/// Interconnect paths with a fixed vote sized for their usual traffic.
public enum GlymurBusPath: UInt8 {
    case qup0Core, qup1Core, qup2Core, qupMemory, config
    case usb2, usb3, usb3Tertiary, usb3Multiport
    case pcieMemory, pcieConfig
    case gpu, display, displayConfig, camera, cameraControl
    case cpu, crypto, storage, ufs
    case audio, compute

    public static var count: Int { 22 }

    /// Average and peak kilobytes per second.
    public var bandwidth: (average: UInt32, peak: UInt32) {
        switch self {
        case .qup0Core, .qup1Core, .qup2Core: return (50_000, 50_000)
        case .qupMemory: return (50_000, 100_000)
        case .config, .displayConfig: return (0, 40_000)
        case .usb2: return (240_000, 700_000)
        case .usb3, .usb3Tertiary, .usb3Multiport: return (1_000_000, 2_500_000)
        case .pcieMemory: return (0, 7_876_000)
        case .pcieConfig: return (0, 1)
        case .gpu: return (4_000_000, 8_000_000)
        case .display: return (2_000_000, 4_000_000)
        case .camera: return (1_000_000, 2_000_000)
        case .cameraControl: return (100_000, 200_000)
        case .cpu: return (4_000_000, 8_000_000)
        case .crypto: return (300_000, 300_000)
        case .storage: return (100_000, 200_000)
        case .ufs: return (1_000_000, 2_500_000)
        case .audio: return (100_000, 500_000)
        case .compute: return (1_000_000, 2_000_000)
        }
    }

    var buses: UInt32 {
        let memory: UInt32 = 1 << 0 | 1 << 1 | 1 << 2 | 1 << 3
        switch self {
        case .qup0Core: return 1 << 13
        case .qup1Core: return 1 << 14
        case .qup2Core: return 1 << 15
        case .qupMemory, .usb2, .usb3Multiport, .storage: return memory | 1 << 4 | 1 << 7
        case .config: return 1 << 2 | 1 << 12
        case .displayConfig: return 1 << 2 | 1 << 12 | 1 << 16
        case .usb3: return memory | 1 << 8
        case .usb3Tertiary, .ufs: return memory | 1 << 4 | 1 << 6
        case .pcieMemory: return memory | 1 << 9
        case .pcieConfig: return 1 << 2 | 1 << 9
        case .gpu, .cpu: return memory
        case .display, .camera: return memory | 1 << 10 | 1 << 11
        case .cameraControl: return memory | 1 << 11
        case .crypto: return memory | 1 << 4 | 1 << 5 | 1 << 17
        case .audio: return memory | 1 << 18
        case .compute: return memory | 1 << 19
        }
    }

    /// The path between two device tree interconnect endpoints.
    public static func find(from: UnsafeRawBufferPointer, _ source: UInt32,
                            to: UnsafeRawBufferPointer, _ target: UInt32) -> GlymurBusPath? {
        func on(_ c: UnsafeRawBufferPointer, _ n: StaticString) -> Bool {
            Bytes.hasPrefix(c, "qcom,glymur-") && Bytes.equal(Bytes.rest(c, from: 12), n)
        }
        if on(from, "clk-virt") { return source < 3 && on(to, "clk-virt") ? GlymurBusPath(rawValue: UInt8(source)) : nil }
        if on(from, "hscnoc") && source == 3 {
            if on(to, "cnoc-cfg") { return target == 9 ? .displayConfig : .config }
            if on(to, "cnoc-main") { return .config }
            if on(to, "pcie-east-slv-noc") || on(to, "pcie-west-slv-noc") { return .pcieConfig }
        }
        guard on(to, "mc-virt") else { return nil }
        if on(from, "hscnoc") { return source == 5 ? .gpu : source < 15 ? .cpu : nil }
        if on(from, "pcie-east-anoc") { return source >= 1 && source <= 3 ? .pcieMemory : nil }
        if on(from, "pcie-west-anoc") { return source >= 1 && source <= 5 ? .pcieMemory : nil }
        if on(from, "aggre4-noc") { return source < 4 ? .usb3 : nil }
        if on(from, "aggre2-noc") { return source == 0 ? .ufs : source < 3 ? .usb3Tertiary : nil }
        if on(from, "aggre1-noc") { return source == 0 ? .crypto : nil }
        if on(from, "lpass-lpicx-noc") || on(from, "lpass-lpiaon-noc") || on(from, "lpass-ag-noc") { return source == 0 ? .audio : nil }
        if on(from, "nsp-noc") { return source == 0 ? .compute : nil }
        if on(from, "aggre3-noc") {
            return source > 8 ? nil : source == 8 ? .usb3Multiport : source == 7 ? .usb2 : source >= 5 ? .storage : .qupMemory
        }
        if on(from, "mmss-noc") { return source > 9 ? nil : source == 5 ? .display : source == 1 ? .camera : .cameraControl }
        return nil
    }
}

/// Names and limits of the resources Glymur reaches through RPMh.
public enum GlymurRPMhNames {
    public static var domainCompatible: StaticString { "qcom,glymur-rpmhpd" }
    public static var clockCompatible: StaticString { "qcom,glymur-rpmh-clk" }
    public static var domainLimit: Int { 21 }
    public static var clockLimit: Int { 23 }

    /// Level resource of a `qcom,glymur-rpmhpd` domain.
    public static func domain(_ id: UInt32) -> StaticString? {
        id <= 13 || id == 19 || id == 20 ? RPMhNames.domain(id) : nil
    }

    /// The domain that shares this one's rail. Odd members of a pair hold
    /// the rail only while the CPUs run.
    public static func rail(_ id: UInt32) -> UInt32 {
        id == 1 || id == 7 || id == 9 || id == 11 ? id - 1 : id
    }

    /// Rails that belong to one accelerator, which firmware leaves off.
    public static func isDedicated(_ id: UInt32) -> Bool { id == 3 || id == 13 || id == 20 }

    public static func clock(_ id: UInt32) -> StaticString? { RPMhNames.glymurClock(id) }
    /// The clock that shares this one's output.
    public static func clockOutput(_ id: UInt32) -> UInt32 { id == 20 || id == 22 ? id - 1 : id < 19 ? id & ~1 : id }
    /// The crystal reference is halved; the PMIC clock outputs are not.
    public static func clockRate(_ id: UInt32) -> UInt64 { id < 2 ? GlymurClocks.referenceHertz : GlymurClocks.crystalHertz }

    public static func isRegulatorGroup(_ compatible: UnsafeRawBufferPointer) -> Bool {
        Bytes.hasPrefix(compatible, "qcom,pm") && Bytes.hasSuffix(compatible, "-rpmh-regulators")
    }

    /// `compatible` is the PMIC node's, such as "qcom,pmh0101-rpmh-regulators".
    public static func regulator(compatible: UnsafeRawBufferPointer, node: UnsafeRawBufferPointer) -> GlymurRegulator? {
        guard isRegulatorGroup(compatible) else { return nil }
        let chip = Bytes.part(compatible, 5, compatible.count - 21)
        var t = ClockText(Bytes.view(regulators))
        while t.nextLine() {
            guard Bytes.equal(t.word(), chip), Bytes.equal(t.word(), node) else { continue }
            let k = t.word()[0]
            let kind: GlymurRegulator.Kind = k == 115 ? .buck : k == 110 ? .lowLDO : k == 112 ? .highLDO : k == 109 ? .midLDO : .boost
            return GlymurRegulator(kind: kind, supply: t.word())
        }
        return nil
    }

    /// The first active command set in a `qcom,tcs-config` list, and how
    /// many there are.
    public static func activeSets(_ config: UnsafeRawBufferPointer) -> (first: UInt32, count: UInt32)? {
        var o = 0, first: UInt32 = 0
        while o + 8 <= config.count {
            let kind = Bytes.r32be(config, o), n = Bytes.r32be(config, o + 4)
            guard kind < 4, n <= 16, first + n <= 16 else { return nil }
            if kind == 2 { return n > 0 ? (first, n) : nil }
            if kind != 3 { first += n }
            o += 8
        }
        return nil
    }

    static var regulators: StaticString { """
pmh0101 ldo1 n vdd-l1-l4-l10
pmh0101 ldo2 p vdd-l2-l13-l14
pmh0101 ldo3 n vdd-l3-l11
pmh0101 ldo4 n vdd-l1-l4-l10
pmh0101 ldo5 p vdd-l5-l16
pmh0101 ldo6 p vdd-l6-l7
pmh0101 ldo7 p vdd-l6-l7
pmh0101 ldo8 p vdd-l8-l9
pmh0101 ldo9 m vdd-l8-l9
pmh0101 ldo10 n vdd-l1-l4-l10
pmh0101 ldo11 n vdd-l3-l11
pmh0101 ldo12 n vdd-l12
pmh0101 ldo13 p vdd-l2-l13-l14
pmh0101 ldo14 p vdd-l2-l13-l14
pmh0101 ldo15 n vdd-l15
pmh0101 ldo16 p vdd-l5-l16
pmh0101 ldo17 m vdd-l17
pmh0101 ldo18 n vdd-l18
pmh0101 bob1 b vdd-bob1
pmh0101 bob2 b vdd-bob2
pmh0104 smps1 s vdd-s1
pmh0104 smps2 s vdd-s2
pmh0104 smps3 s vdd-s3
pmh0104 smps4 s vdd-s4
pmh0110 smps1 s vdd-s1
pmh0110 smps2 s vdd-s2
pmh0110 smps3 s vdd-s3
pmh0110 smps4 s vdd-s4
pmh0110 smps5 s vdd-s5
pmh0110 smps6 s vdd-s6
pmh0110 smps7 s vdd-s7
pmh0110 smps8 s vdd-s8
pmh0110 smps9 s vdd-s9
pmh0110 smps10 s vdd-s10
pmh0110 ldo1 n vdd-l1
pmh0110 ldo2 n vdd-l2
pmh0110 ldo3 n vdd-l3
pmh0110 ldo4 n vdd-l4
pmcx0102 smps1 s vdd-s1
pmcx0102 smps2 s vdd-s2
pmcx0102 smps3 s vdd-s3
pmcx0102 smps4 s vdd-s4
pmcx0102 smps5 s vdd-s5
pmcx0102 smps6 s vdd-s6
pmcx0102 smps7 s vdd-s7
pmcx0102 smps8 s vdd-s8
pmcx0102 smps9 s vdd-s9
pmcx0102 smps10 s vdd-s10
pmcx0102 ldo1 n vdd-l1
pmcx0102 ldo2 n vdd-l2
pmcx0102 ldo3 n vdd-l3
pmcx0102 ldo4 n vdd-l4
""" }

    // Name, link width, channels, enable mask, scale, and the megabytes per
    // second (kilobytes for QUP) held for firmware when its vote is unknown.
    // Order matches the bits in GlymurBusPath.buses.
    static var buses: StaticString { """
MC0 4 12 0 1000 12000
ACV 4 12 8 1000 1
SH1 32 1 1 1000 1
SH0 16 12 0 1000 12000
SN0 64 1 0 1000 1000
SN2 16 1 0 1000 0
SN3 16 1 0 1000 0
SN4 32 1 0 1000 0
SN5 32 1 0 1000 0
SN6 32 1 0 1000 0
MM0 32 2 0 1000 4000
MM1 32 2 1 1000 1
CN0 4 1 1 1000 1
QUP0 4 1 0 1 50000
QUP1 4 1 0 1 50000
QUP2 4 1 0 1 50000
CN1 4 1 0 1000 0
CE0 8 1 0 1000 0
LP0 16 1 0 1000 0
CO0 32 4 1 1000 0
""" }
    static var busCount: Int { 20 }
}

extension RPMhController {
    /// Opens the controller Glymur gives the application processors.
    /// `regs` covers the `drv-2` window.
    public static func glymur(regs: Regs, clock: Clock, setOffset: UInt64 = 0xd00,
                              config: UnsafeRawBufferPointer = Bytes.empty) -> RPMhController? {
        var sets: (first: UInt32, count: UInt32) = (0, 2)
        if config.count > 0 {
            guard let s = GlymurRPMhNames.activeSets(config) else { return nil }
            sets = s
        }
        guard var c = RPMhController(regs: regs, clock: clock, setOffset: setOffset, activeSet: sets.first) else { return nil }
        if sets.count > 1 { c.spareSet = sets.first + 1 }
        return c
    }
}

struct GlymurRail {
    var address: UInt32 = 0
    var corners = Bytes.empty
    var count: UInt32 = 0
    var lowest: UInt32 = 0
    var floor: UInt32 = 0
    var sent: UInt32 = 0
    var voted = false
    var pinned = false

    func level(_ c: UInt32) -> UInt32 { UInt32(Bytes.r16(corners, Int(c) * 2)) }
    func corner(_ want: UInt32) -> UInt32 {
        var c = lowest
        while c + 1 < count && level(c) < want { c += 1 }
        return c
    }
}

struct GlymurSwitch {
    var address: UInt32 = 0
    var on: UInt32 = 1
    var users: UInt16 = 0
    var seen = false
    var kept = false
    var live = false
}

struct GlymurSupply {
    var power = GlymurSwitch()
    var facts: GlymurRegulator
    var limits: RegulatorLimits
    var microvolts: UInt32
    var floor: UInt32 = 0
    var mode: UInt32 = 0
    var switchOnly = false
}

struct GlymurBus {
    var name = Bytes.empty
    var address: UInt32 = 0
    var unit: UInt32 = 1
    var width: UInt32 = 1
    var link: UInt32 = 1
    var channels: UInt32 = 1
    var mask: UInt32 = 0
    var scale: UInt32 = 1000
    var group: UInt8 = 0
    var alive = false
    var blind: UInt64 = 0
    var floorX: UInt32 = 0, floorY: UInt32 = 0
    var x: UInt32 = 0, y: UInt32 = 0
    var seen = false, sent = false

    func vote(_ kbps: UInt64, peak: Bool) -> UInt32 {
        guard kbps > 0 else { return 0 }
        if mask != 0 { return mask }
        let v = min(kbps, 1 << 34) * UInt64(width) / UInt64(link * (peak ? 1 : channels))
        return UInt32(min(max(max(v, 1) * UInt64(scale) / UInt64(unit), 1), 0x3fff))
    }
}

struct GlymurBusVote { var average: UInt32 = 0; var peak: UInt32 = 0; var users: UInt16 = 0 }

/// Power rails, PMIC regulators, PMIC clocks, and bus votes of Glymur.
/// Domain and clock IDs are the device tree numbers, regulator IDs come
/// from `addRegulator`, and path IDs are `GlymurBusPath` values.
///
/// Under the safe policy, shared rails are held at their top level, bus
/// votes only rise, a regulator once voted on stays on, and clocks stay on
/// unless a read showed that they were off.
public struct GlymurRPMh<T: RPMhTransport>: PowerDomainController, ClockController, RegulatorController, InterconnectController {
    public var transport: T
    public var policy: ClockPolicy
    /// Asks RPMh for the earlier vote on each resource before changing it.
    /// Clocks then known to have been off may be turned off again.
    public var readBack: Bool
    public private(set) var lastStatus = DriverStatus.success
    public private(set) var lastAddress: UInt32 = 0
    let db: CommandDatabase
    let rails: UnsafeMutableBufferPointer<GlymurRail>
    let wants: UnsafeMutableBufferPointer<GlymurBusVote>
    let clocks: UnsafeMutableBufferPointer<GlymurSwitch>
    var supplies: FixedList<GlymurSupply>
    let buses: UnsafeMutableBufferPointer<GlymurBus>
    let votes: UnsafeMutableBufferPointer<GlymurBusVote>

    public static var storage: Int { 12 * 1024 }

    public init?(transport: T, database: CommandDatabase, arena: inout StorageArena,
                 policy: ClockPolicy = .safe, readBack: Bool = true) {
        self.transport = transport; db = database; self.policy = policy; self.readBack = readBack
        rails = ClockModel.fill(&arena, GlymurRPMhNames.domainLimit, GlymurRail())
        wants = ClockModel.fill(&arena, GlymurRPMhNames.domainLimit, GlymurBusVote())
        clocks = ClockModel.fill(&arena, GlymurRPMhNames.clockLimit, GlymurSwitch())
        supplies = FixedList(arena.table(GlymurSupply.self, 64))
        buses = ClockModel.fill(&arena, GlymurRPMhNames.busCount, GlymurBus())
        votes = ClockModel.fill(&arena, GlymurBusPath.count, GlymurBusVote())
        guard !arena.exhausted, supplies.capacity == 64, votes.count == GlymurBusPath.count else { return nil }

        var i = 0
        while i < rails.count {
            let id = UInt32(i)
            i += 1
            guard GlymurRPMhNames.rail(id) == id, let n = GlymurRPMhNames.domain(id), let r = db.find(n),
                  r.kind == .level, r.address != 0, r.cornerCount > 0 else { continue }
            var rail = GlymurRail(address: r.address, corners: r.auxiliary, count: UInt32(min(r.cornerCount, 32)))
            // Hardware does not run at the retention level.
            rail.lowest = min(1, rail.count - 1)
            while rail.lowest + 1 < rail.count && rail.level(rail.lowest) <= 16 { rail.lowest += 1 }
            if policy.keepInherited && !GlymurRPMhNames.isDedicated(id) { rail.pinned = true; rail.floor = rail.count - 1 }
            rails[Int(id)] = rail
        }
        i = 0
        while i < clocks.count {
            if GlymurRPMhNames.clockOutput(UInt32(i)) == UInt32(i), let n = GlymurRPMhNames.clock(UInt32(i)),
               let r = db.find(n), let c = RPMhClock(r) {
                clocks[i] = GlymurSwitch(address: c.address, on: c.on)
            }
            i += 1
        }
        var t = ClockText(Bytes.view(GlymurRPMhNames.buses))
        i = 0
        while t.nextLine() && i < buses.count {
            var b = GlymurBus()
            b.name = t.word(); b.link = t.num(); b.channels = t.num(); b.mask = t.num(); b.scale = t.num()
            let hold = UInt64(t.num())
            b.alive = hold != 0
            b.blind = b.scale == 1 ? hold : hold * 1000
            if let r = db.find(named: b.name), r.kind == .bandwidth, r.address != 0, r.auxiliary.count >= 8 {
                b.unit = Bytes.r32(r.auxiliary, 0); b.width = UInt32(Bytes.r16(r.auxiliary, 4)); b.group = r.auxiliary[6]
                if b.mask != 0 || (b.unit > 0 && b.width > 0) { b.address = r.address }
            }
            if b.alive && (policy.keepInherited || policy.keepCritical) {
                b.floorX = b.vote(1, peak: false); b.floorY = b.vote(1, peak: true)
            }
            buses[i] = b
            i += 1
        }
    }

    mutating func send(_ c: RPMhCommand) -> DriverStatus {
        let s = transport.submit(c)
        if s != .success { lastStatus = s; lastAddress = c.address }
        return s
    }

    // MARK: Power rails

    func rail(_ id: UInt32) -> Int? {
        guard Int(id) < rails.count, GlymurRPMhNames.domain(id) != nil else { return nil }
        let r = Int(GlymurRPMhNames.rail(id))
        return rails[r].address != 0 ? r : nil
    }

    mutating func settle(_ r: Int) -> DriverStatus {
        var c = rails[r].floor, i = r
        while i < min(r + 2, wants.count) {
            if Int(GlymurRPMhNames.rail(UInt32(i))) == r && wants[i].users > 0 { c = max(c, wants[i].average, rails[r].lowest) }
            i += 1
        }
        if rails[r].voted && c == rails[r].sent { return .success }
        if !rails[r].voted && c == 0 { return .success }
        let s = send(RPMhCommand(rails[r].address, c))
        if s == .success { rails[r].sent = c; rails[r].voted = true }
        return s
    }

    public mutating func setPowered(domain: UInt32, _ powered: Bool) -> DriverStatus {
        guard let r = rail(domain) else { return .invalidArgument }
        let i = Int(domain), old = wants[i]
        if powered {
            guard old.users < .max else { return .exhausted }
            wants[i].users += 1
        } else {
            guard old.users > 0 else { return .success }
            wants[i].users -= 1
        }
        let s = settle(r)
        if s != .success && powered { wants[i] = old }
        return s
    }

    public mutating func isPowered(domain: UInt32) -> Bool? {
        guard let r = rail(domain) else { return nil }
        return wants[Int(domain)].users > 0 || rails[r].sent > 0
    }

    /// Sets the level, such as 256 for nominal, that this domain needs
    /// while powered. Levels above the top corner use the top corner.
    public mutating func setPerformanceLevel(domain: UInt32, level: UInt32) -> DriverStatus {
        guard let r = rail(domain), level <= 0xffff else { return .invalidArgument }
        let i = Int(domain), old = wants[i]
        wants[i].average = level == 0 ? 0 : rails[r].corner(level)
        let s = settle(r)
        if s != .success { wants[i] = old }
        return s
    }

    /// The level last voted on the rail behind `domain`.
    public func level(domain: UInt32) -> UInt32? {
        guard let r = rail(domain) else { return nil }
        return rails[r].level(rails[r].sent)
    }

    // MARK: Switching shared resources

    mutating func observe(_ w: inout GlymurSwitch, critical: Bool) {
        guard !w.seen else { return }
        w.seen = true
        if critical && policy.keepCritical { w.kept = true }
        if policy.keepInherited && !w.kept {
            let before = readBack ? transport.read(w.address) : nil
            if before == nil || before != 0 { w.kept = true }
        }
    }

    // MARK: Clocks

    func clock(_ id: UInt32) -> Int? {
        guard Int(id) < clocks.count, GlymurRPMhNames.clock(id) != nil else { return nil }
        let i = Int(GlymurRPMhNames.clockOutput(id))
        return clocks[i].address != 0 ? i : nil
    }

    public mutating func enable(clock id: UInt32) -> DriverStatus {
        guard let i = clock(id) else { return .invalidArgument }
        var w = clocks[i]
        guard w.users < .max else { return .exhausted }
        observe(&w, critical: i == 0)
        if !w.live {
            let s = send(RPMhCommand(w.address, w.on))
            guard s == .success else { clocks[i] = w; return s }
            w.live = true
        }
        w.users += 1
        clocks[i] = w
        return .success
    }

    public mutating func disable(clock id: UInt32) -> DriverStatus {
        guard let i = clock(id) else { return .invalidArgument }
        guard clocks[i].users > 0 else { return .success }
        clocks[i].users -= 1
        guard clocks[i].users == 0, !clocks[i].kept else { return .success }
        let s = send(RPMhCommand(clocks[i].address, 0))
        if s == .success { clocks[i].live = false }
        return s
    }

    public mutating func rate(clock id: UInt32) -> UInt64? { clock(id) == nil ? nil : GlymurRPMhNames.clockRate(id) }
    public mutating func setRate(clock id: UInt32, hertz: UInt64) -> UInt64? { rate(clock: id) }

    // MARK: Regulators

    /// Registers one regulator and returns its ID. `compatible` and `pmic`
    /// come from the PMIC node, `node` is a name such as "ldo15", and
    /// `mode` is the `regulator-initial-mode` value. Registering the same
    /// regulator again returns the same ID.
    public mutating func addRegulator(compatible: UnsafeRawBufferPointer, pmic: UnsafeRawBufferPointer,
                                      node: UnsafeRawBufferPointer, limits: RegulatorLimits, mode: UInt32? = nil) -> UInt32? {
        guard let f = GlymurRPMhNames.regulator(compatible: compatible, node: node),
              let r = db.regulator(pmic: pmic, node: node), r.kind == .regulator, r.address != 0, r.address < 0xffff_fff0
        else { return nil }
        if let i = supplies.firstIndex({ $0.power.address == r.address + 4 }) { return UInt32(i) }
        if policy.keepLocked {
            // Core and memory rails share addresses with some regulators.
            var core = false
            db.forEach { o in
                if o.address == r.address && (Bytes.hasPrefix(o.name, "vrm.") || Bytes.hasPrefix(o.name, "vdd2")) { core = true }
                return !core
            }
            if core { return nil }
        }
        var l = limits
        l.minimum = max(l.minimum, f.minimum)
        l.maximum = l.maximum == 0 ? f.maximum : min(l.maximum, f.maximum)
        guard let v = f.round(l.minimum), v <= l.maximum else { return nil }
        var s = GlymurSupply(power: GlymurSwitch(address: r.address + 4), facts: f, limits: l, microvolts: v)
        // Firmware gives some rails a slot that can only switch.
        s.switchOnly = r.auxiliary.count >= 4 && r.auxiliary[0] & 0xf == 2
        if let m = mode { s.mode = f.mode(m) ?? 0 }
        guard supplies.append(s) else { return nil }
        return UInt32(supplies.count - 1)
    }

    public var regulatorCount: Int { supplies.count }

    public mutating func setEnabled(regulator: UInt32, _ enabled: Bool) -> DriverStatus {
        let i = Int(regulator)
        guard i < supplies.count else { return .invalidArgument }
        var s = supplies[i]
        let base = s.power.address - 4
        if !enabled {
            guard s.power.users > 0 else { return .success }
            s.power.users -= 1
            supplies[i] = s
            guard s.power.users == 0, !s.power.kept, !s.limits.alwaysOn else { return .success }
            let st = send(.enable(base, false))
            if st == .success { supplies[i].power.live = false }
            return st
        }
        guard s.power.users < .max else { return .exhausted }
        if !s.power.seen {
            var w = s.power
            observe(&w, critical: s.limits.alwaysOn)
            let inherited = w.kept
            // A zero read only says this client holds no vote. Firmware may
            // still run the regulator for consumers the tree omits, and
            // withdrawing a vote can then switch it off under them.
            if policy.keepInherited { w.kept = true }
            s.power = w
            if inherited && policy.keepInherited && readBack && !s.switchOnly, let mv = transport.read(base) {
                let v = (mv & 0x1fff) * 1000
                if v >= s.limits.minimum && v <= s.limits.maximum { s.floor = v; s.microvolts = max(s.microvolts, v) }
            }
            supplies[i] = s
        }
        if !s.power.live {
            var st = DriverStatus.success
            if !s.switchOnly {
                st = send(.voltage(base, millivolts: (s.microvolts + 999) / 1000))
                if st == .success && s.mode != 0 { st = send(.mode(base, s.mode)) }
            }
            if st == .success { st = send(.enable(base, true)) }
            guard st == .success else { return st }
            s.power.live = true
        }
        s.power.users += 1
        supplies[i] = s
        return .success
    }

    public mutating func setVoltage(regulator: UInt32, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        let i = Int(regulator)
        guard i < supplies.count else { return .invalidArgument }
        let s = supplies[i]
        guard let want = s.limits.choose(minimumMicrovolts, maximumMicrovolts), var v = s.facts.round(want),
              v <= min(maximumMicrovolts, s.limits.maximum) else { return .invalidArgument }
        if s.switchOnly { return .success }
        if policy.holdInheritedRates && v < s.floor { v = s.floor }
        if s.power.live && v != s.microvolts {
            let st = send(.voltage(s.power.address - 4, millivolts: (v + 999) / 1000))
            guard st == .success else { return st }
        }
        supplies[i].microvolts = v
        return .success
    }

    public mutating func voltage(regulator: UInt32) -> UInt32? { supplies.at(Int(regulator))?.microvolts }

    // MARK: Buses

    /// Holds the fixed vote for `path` until a matching release.
    public mutating func hold(_ path: GlymurBusPath) -> DriverStatus {
        let i = Int(path.rawValue)
        guard votes[i].users < .max else { return .exhausted }
        votes[i].users += 1
        guard votes[i].users == 1 else { return .success }
        let s = commit(path.buses)
        if s != .success { votes[i].users = 0 }
        return s
    }

    public mutating func release(_ path: GlymurBusPath) -> DriverStatus {
        let i = Int(path.rawValue)
        guard votes[i].users > 0 else { return .success }
        votes[i].users -= 1
        return votes[i].users == 0 ? commit(path.buses) : .success
    }

    /// A vote beside any hold on the same path. The larger of the two
    /// applies. Under the safe policy an unlimited request, which boot
    /// code uses for a moment, gets the path's fixed vote, since votes
    /// never come back down.
    public mutating func vote(path: UInt32, averageKBps: UInt32, peakKBps: UInt32) -> DriverStatus {
        guard path < UInt32(votes.count), let p = GlymurBusPath(rawValue: UInt8(path)) else { return .invalidArgument }
        let i = Int(path), old = votes[i], fixed = p.bandwidth
        func bound(_ v: UInt32, _ f: UInt32) -> UInt32 { policy.keepInherited && v >= 0x7fff_ffff ? max(f, 1) : v }
        votes[i].average = bound(averageKBps, fixed.average); votes[i].peak = bound(peakKBps, fixed.peak)
        let s = commit(p.buses)
        if s != .success { votes[i] = old }
        return s
    }

    /// Sends the floor votes for every bus firmware relies on.
    public mutating func holdFirmwareBuses() -> DriverStatus {
        var m: UInt32 = 0, i = 0
        while i < buses.count { if buses[i].alive { m |= 1 << UInt32(i) }; i += 1 }
        return commit(m)
    }

    mutating func commit(_ mask: UInt32) -> DriverStatus {
        var todo = mask
        var batch = [8 of RPMhCommand](repeating: RPMhCommand(0, 0))
        var i = 0
        while i < buses.count {
            defer { i += 1 }
            guard todo & (1 << UInt32(i)) != 0, buses[i].address != 0 else { continue }
            // Buses in one clock group are committed together.
            let group = buses[i].group
            var n = 0, members: UInt32 = 0, k = i
            while k < buses.count && n < 8 {
                defer { k += 1 }
                guard todo & (1 << UInt32(k)) != 0, buses[k].address != 0, buses[k].group == group else { continue }
                todo &= ~(1 << UInt32(k))
                var b = buses[k]
                if !b.seen {
                    b.seen = true
                    if policy.keepInherited {
                        if readBack, let v = transport.read(b.address) {
                            b.floorX = max(b.floorX, (v >> 14) & 0x3fff); b.floorY = max(b.floorY, v & 0x3fff)
                        } else if b.alive {
                            // Enough for the framebuffer and the CPUs.
                            b.floorX = max(b.floorX, b.vote(b.blind, peak: false)); b.floorY = max(b.floorY, b.vote(b.blind, peak: true))
                        }
                    }
                    buses[k] = b
                }
                var avg: UInt64 = 0, peak: UInt64 = 0, p = 0
                while p < votes.count {
                    if let q = GlymurBusPath(rawValue: UInt8(p)), q.buses & (1 << UInt32(k)) != 0 {
                        var a = votes[p].average, m = votes[p].peak
                        if votes[p].users > 0 { let f = q.bandwidth; a = max(a, f.average); m = max(m, f.peak) }
                        avg += UInt64(a); peak = max(peak, UInt64(m))
                    }
                    p += 1
                }
                var x = b.vote(avg, peak: false), y = b.vote(peak, peak: true)
                if b.mask != 0 { y = b.vote(avg | peak, peak: true); x = 0 }
                x = max(x, b.floorX); y = max(y, b.floorY)
                if b.sent && x == b.x && y == b.y { continue }
                if !b.sent && x == 0 && y == 0 { continue }
                batch[n] = .bandwidth(b.address, average: x, peak: y, commit: false)
                members |= 1 << UInt32(k)
                n += 1
            }
            guard n > 0 else { continue }
            batch[n - 1].data |= 1 << 30
            let s = withUnsafeBytes(of: &batch) { raw in
                transport.submit(UnsafeBufferPointer(rebasing: raw.bindMemory(to: RPMhCommand.self)[..<n]))
            }
            guard s == .success else { lastStatus = s; lastAddress = batch[0].address; return s }
            k = i
            var j = 0
            while j < n {
                if members & (1 << UInt32(k)) != 0 {
                    let d = batch[j].data
                    buses[k].x = (d >> 14) & 0x3fff; buses[k].y = d & 0x3fff; buses[k].sent = true
                    if policy.keepInherited { buses[k].floorX = buses[k].x; buses[k].floorY = buses[k].y }
                    j += 1
                }
                k += 1
            }
        }
        return .success
    }

    /// The vote last sent to a bus clock manager such as "MC0".
    public func busVote(_ name: StaticString) -> (average: UInt32, peak: UInt32)? {
        var i = 0
        while i < buses.count {
            if Bytes.equal(buses[i].name, name) { return buses[i].address != 0 ? (buses[i].x, buses[i].y) : nil }
            i += 1
        }
        return nil
    }

    /// Lists the votes sent so far.
    public func describe(into w: inout TextWriter) {
        w.text("rpmh"); w.kv("regulators", supplies.count)
        if lastStatus != .success { w.kv("status", lastStatus.label); w.kv("at", hex: UInt64(lastAddress)) }
        w.byte(10)
        var i = 0
        while i < rails.count {
            if rails[i].voted, let n = GlymurRPMhNames.domain(UInt32(i)) {
                w.text("rail "); w.text(n); w.kv("level", UInt64(rails[i].level(rails[i].sent)))
                if rails[i].pinned { w.text(" kept") }
                w.byte(10)
            }
            i += 1
        }
        i = 0
        while i < supplies.count {
            let s = supplies[i]
            if s.power.live {
                w.text("supply"); w.kv("at", hex: UInt64(s.power.address - 4)); w.kv("uv", UInt64(s.microvolts)); w.kv("users", Int(s.power.users))
                if s.power.kept { w.text(" kept") }
                w.byte(10)
            }
            i += 1
        }
        i = 0
        while i < buses.count {
            if buses[i].sent {
                w.text("bus "); w.raw(buses[i].name); w.kv("avg", UInt64(buses[i].x)); w.kv("peak", UInt64(buses[i].y)); w.byte(10)
            }
            i += 1
        }
    }
}

/// A `GlymurRPMh` at a stable address.
public struct GlymurSharedRPMh<T: RPMhTransport>: PowerDomainController, ClockController, RegulatorController, InterconnectController {
    public let rpmh: UnsafeMutablePointer<GlymurRPMh<T>>
    public init(_ rpmh: UnsafeMutablePointer<GlymurRPMh<T>>) { self.rpmh = rpmh }
    public func setPowered(domain: UInt32, _ powered: Bool) -> DriverStatus { rpmh.pointee.setPowered(domain: domain, powered) }
    public func isPowered(domain: UInt32) -> Bool? { rpmh.pointee.isPowered(domain: domain) }
    public func setPerformanceLevel(domain: UInt32, level: UInt32) -> DriverStatus { rpmh.pointee.setPerformanceLevel(domain: domain, level: level) }
    public func enable(clock: UInt32) -> DriverStatus { rpmh.pointee.enable(clock: clock) }
    public func disable(clock: UInt32) -> DriverStatus { rpmh.pointee.disable(clock: clock) }
    public func rate(clock: UInt32) -> UInt64? { rpmh.pointee.rate(clock: clock) }
    public func setRate(clock: UInt32, hertz: UInt64) -> UInt64? { rpmh.pointee.setRate(clock: clock, hertz: hertz) }
    public func setEnabled(regulator: UInt32, _ enabled: Bool) -> DriverStatus { rpmh.pointee.setEnabled(regulator: regulator, enabled) }
    public func setVoltage(regulator: UInt32, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        rpmh.pointee.setVoltage(regulator: regulator, minimumMicrovolts: minimumMicrovolts, maximumMicrovolts: maximumMicrovolts)
    }
    public func voltage(regulator: UInt32) -> UInt32? { rpmh.pointee.voltage(regulator: regulator) }
    public func vote(path: UInt32, averageKBps: UInt32, peakKBps: UInt32) -> DriverStatus {
        rpmh.pointee.vote(path: path, averageKBps: averageKBps, peakKBps: peakKBps)
    }
}
