import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreRSC = RPMhController<BringUpRegisters, BringUpDriverClock>
typealias CoreRPMh = GlymurRPMh<CoreRSC>
typealias CoreClocks = GlymurClockSet<BringUpRegisters, BringUpDriverClock>
typealias CoreControllers = DeviceTreeResourcesGlymur<BringUpRegisters, BringUpDriverClock, CoreRSC, CoreSideResources>
typealias CoreHub = DeviceTreeResourcesHub<CoreControllers>
typealias CoreTreeResources = DeviceTreeResources<CoreControllers>
typealias CoreSidePins = PMICPins<SPMIPolledHost<CorePMICWriter>>

/// Resources outside the main controllers: PMIC pins and the outputs of
/// PHYs, which run whenever their PHY does.
struct CoreSideResources: DeviceTreeResourcesPlatform {
    let tree: DeviceTreeIndex
    var pins = FixedList<(node: Int, pins: UnsafeMutablePointer<CoreSidePins>)>(UnsafeMutableBufferPointer(start: nil, count: 0))

    func isPHY(_ n: Int) -> Bool { tree.has(n, "#phy-cells") }
    func setClock(_ c: DeviceTreeResourcesRef, on: Bool) -> DriverStatus { isPHY(c.provider) ? .success : .unsupported }
    func clockRate(_ c: DeviceTreeResourcesRef) -> UInt64? { nil }
    func setClockRate(_ c: DeviceTreeResourcesRef, hertz: UInt64) -> UInt64? { nil }
    func setReset(_ r: DeviceTreeResourcesRef, asserted: Bool) -> DriverStatus { .unsupported }
    func setPowerDomain(_ d: DeviceTreeResourcesRef, on: Bool) -> DriverStatus { .unsupported }

    /// Outputs of the radio module's own regulator follow its enable pins.
    func setRegulator(node: Int, limits: RegulatorLimits, on: Bool) -> DriverStatus {
        guard let g = tree.parent(node), let m = tree.parent(g), tree.isCompatible(m, "qcom,wcn7850-pmu") else { return .unsupported }
        return .success
    }

    mutating func controller(_ n: Int) -> UnsafeMutablePointer<CoreSidePins>? {
        if let i = pins.firstIndex({ $0.node == n }) { return pins[i].pins }
        guard let me = BringUpDrivers.current, let (bus, q) = me.spmi(n),
              var g = SPMIDiscovery.pins(tree, q, SPMIPolledHost(CorePMICWriter(bus: bus))), g.start() == .success,
              let p = me.place(g), pins.append((n, p)) else { return nil }
        return p
    }

    mutating func drivePin(_ p: DeviceTreeResourcesRef, high: Bool) -> DriverStatus {
        guard let g = controller(p.provider) else { return .unsupported }
        guard let now = g.pointee.state(line: p.id) else { return .unsupported }
        if now.enabled && now.high == high && (now.mode == .output || now.mode == .both) { return .success }
        var c = PMICPinConfig()
        c.high = high; c.output = true
        c.input = now.drive != .pushPull
        return Self.tolerate(g.pointee.apply(c, line: p.id))
    }

    mutating func readPin(_ p: DeviceTreeResourcesRef) -> Bool? { controller(p.provider)?.pointee.read(line: p.id) }

    mutating func configurePin(_ c: DeviceTreeResourcesPinConfig) -> DriverStatus {
        guard let g = controller(c.provider) else { return .unsupported }
        guard let line = PMICPinConfig.line(named: c.pin) else { return .invalidArgument }
        var cfg = PMICPinConfig(), ok = true
        tree.forEachProperty(c.node) { k, v in ok = cfg.take(k, v); return ok }
        return ok ? Self.tolerate(g.pointee.apply(cfg, line: line)) : .invalidArgument
    }

    /// Firmware may own the pin. A regulator it turned on still counts.
    static func tolerate(_ s: DriverStatus) -> DriverStatus { s == .success ? s : .unsupported }
}

/// The resources of one device. Without platform controllers, firmware is
/// assumed to have left the device running.
enum CoreResources: DeviceResources {
    case tree(CoreTreeResources)
    case inherited

    var live: CoreTreeResources? { if case .tree(let r) = self { return r }; return nil }
    func releaseAll() { live?.releaseAll() }

    func setClock(named n: UnsafeRawBufferPointer, on: Bool) -> DriverStatus { live?.setClock(named: n, on: on) ?? .success }
    func setClockRate(_ n: StaticString, hertz: UInt64) -> UInt64? { live?.setClockRate(n, hertz: hertz) }
    func setReset(_ n: StaticString, asserted: Bool) -> DriverStatus { live?.setReset(n, asserted: asserted) ?? .unsupported }
    func setSupply(_ n: StaticString, on: Bool) -> DriverStatus { live?.setSupply(n, on: on) ?? .success }
    func setSupplyVoltage(_ n: StaticString, minimumMicrovolts lo: UInt32, maximumMicrovolts hi: UInt32) -> DriverStatus {
        live?.setSupplyVoltage(n, minimumMicrovolts: lo, maximumMicrovolts: hi) ?? .success
    }
    func setPowerDomain(_ n: StaticString, on: Bool) -> DriverStatus { live?.setPowerDomain(n, on: on) ?? .success }
    func setPin(_ n: StaticString, active: Bool) -> DriverStatus { live?.setPin(n, active: active) ?? .unsupported }
    func pin(_ n: StaticString) -> Bool? { live?.pin(n) }
    func selectPins(_ s: StaticString) -> DriverStatus { live?.selectPins(s) ?? .success }
}

/// The main pin controller, shared.
struct CorePins: GPIOController {
    let p: UnsafeMutablePointer<TLMM<BringUpRegisters>>
    var lineCount: UInt32 { p.pointee.lineCount }
    func configure(line: UInt32, direction: PinDirection, pull: PinPull) -> DriverStatus {
        p.pointee.configure(line: line, direction: direction, pull: pull)
    }
    func read(line: UInt32) -> Bool? { p.pointee.read(line: line) }
    func write(line: UInt32, high: Bool) -> DriverStatus { p.pointee.write(line: line, high: high) }
    func configureInterrupt(line: UInt32, trigger: InterruptTrigger, enabled: Bool) -> DriverStatus {
        p.pointee.configureInterrupt(line: line, trigger: trigger, enabled: enabled)
    }
}

extension BringUpDrivers {
    /// Opens the clock, power, and pin controllers on first use.
    func hub() -> UnsafeMutablePointer<CoreHub>? {
        if let h = d.pointee.shared.hub { return h }
        guard !d.pointee.shared.hubTried else { return nil }
        d.pointee.shared.hubTried = true
        let t = tree
        guard t.find("qcom,glymur-gcc") != nil, !wants("noclocks") else { return nil }
        guard let set = withArena({ CoreClocks(clock: clock, arena: &$0) }) else { failed("CLOCKS", "memory", .exhausted); return nil }

        var power: UnsafeMutablePointer<CoreRPMh>?
        var version: UInt32 = 0
        if let r = DeviceTreeResourcesRSC(t), let regs = registers(r.range), let db = commandTable(),
           let rsc = CoreRSC.glymur(regs: regs, clock: clock, setOffset: r.setOffset, config: r.config),
           let made = withArena({ CoreRPMh(transport: rsc, database: db, arena: &$0, readBack: !wants("noread")) }) {
            version = rsc.major << 8 | rsc.minor
            power = place(made)
        } else { failed("CLOCKS", "rpmh", .unsupported) }

        var pins: UnsafeMutablePointer<TLMM<BringUpRegisters>>?
        if let n = t.find(GlymurPins.compatible), let regs = registers(n),
           let g = TLMM.glymur(regs: regs, reserved: CoreControllers.reservedPins(t)) { pins = place(g) }

        var side = CoreSideResources(tree: t)
        side.pins = FixedList(table((node: Int, pins: UnsafeMutablePointer<CoreSidePins>).self, 8))
        var platform = CoreControllers(tree: t, clocks: set, rpmh: power, pins: pins, fallback: side,
                                    map: { BringUpDrivers.current?.registers($0) })
        let s = platform.load(.gcc)
        if s != .success { failed("CLOCKS", "gcc", s) }
        guard let gcc = set.block(.gcc) else { return nil }
        // Assigned clocks are applied only where a driver starts from cold.
        guard let h = withArena({ CoreHub.make(tree: t, platform: platform, arena: &$0) }) else { return nil }
        h.pointee.autoAssign = false
        d.pointee.shared.hub = h
        let count = gcc.pointee.clockCount, v = version, lines = pins?.pointee.lineCount ?? 0
        report("CLOCKS") { w in w.kv("gcc", count); w.kv("rsc", hex: UInt64(v)); w.kv("pins", Int(lines)) }
        _ = keep("clocks", h, stop: { _ in BringUpDrivers.current?.describeResources(); return true })
        return h
    }

    func resources(_ node: Int) -> CoreResources {
        guard let h = hub() else { return .inherited }
        guard let r = CoreTreeResources(hub: h, node: node) else { failed("CLOCKS", "devices", .exhausted); return .inherited }
        return .tree(r)
    }

    /// Whether firmware left the node's first domain and the named clock on.
    func isRunning(_ node: Int, clock name: StaticString) -> Bool {
        guard let h = hub(), let c = tree.resourceClock(node, named: name), let b = h.pointee.platform.kind(c.provider),
              let block = h.pointee.platform.clocks.block(b) else { return true }
        if let p = tree.reference(node, "power-domains"), let id = tree.cell(node, "power-domains", 1),
           let k = h.pointee.platform.kind(p), let owner = h.pointee.platform.clocks.block(k),
           owner.pointee.isPowered(domain: id) == false { return false }
        return block.pointee.isEnabled(clock: c.id) ?? true
    }

    func pins() -> CorePins? { hub()?.pointee.platform.pins.map { CorePins(p: $0) } }
    func rpmh() -> UnsafeMutablePointer<CoreRPMh>? { hub()?.pointee.platform.rpmh }

    /// Holds the bandwidth the device's interconnect paths need.
    func vote(_ node: Int) { _ = resources(node).live?.setBuses(on: true) }

    func assignClocks(_ node: Int) {
        guard let r = resources(node).live else { return }
        let s = r.applyAssignedClocks()
        if s != .success { failed("CLOCKS", "assign", s) { $0.kv("device", bytes: tree.name(node)) } }
    }

    /// A clock controller addressed directly, with its rails held up.
    func clockBlock(_ b: GlymurClockBlock) -> UnsafeMutablePointer<CoreClocks.Block>? {
        guard let h = hub(), let n = h.pointee.platform.node(b), let r = resources(n).live else { return nil }
        var s = r.setAllPowerDomains(on: true)
        guard s == .success else { failed("CLOCKS", "rails", s) { $0.kv("block", GlymurClocks.table(b).name) }; return nil }
        s = h.pointee.platform.load(b)
        if s != .success { failed("CLOCKS", "load", s) { $0.kv("block", GlymurClocks.table(b).name) } }
        return h.pointee.platform.clocks.block(b)
    }

    func reportFaults() {
        guard let h = d.pointee.shared.hub else { return }
        let f = h.pointee.fault, t = tree
        if f.count > d.pointee.shared.faults {
            d.pointee.shared.faults = f.count
            report("RESOURCE") { w in
                w.kv("what", f.what); w.kv("status", f.status.label)
                if f.device >= 0 { w.kv("device", bytes: t.name(f.device)) }
                if f.provider >= 0 { w.kv("provider", bytes: t.name(f.provider)); w.kv("id", Int(f.id)) }
            }
        }
        var i: UInt8 = 0, total = 0
        while let b = GlymurClockBlock(rawValue: i) { total += h.pointee.platform.clocks.block(b)?.pointee.fault.count ?? 0; i += 1 }
        i = total > d.pointee.shared.clockFaults ? 0 : 255
        d.pointee.shared.clockFaults = total
        while let b = GlymurClockBlock(rawValue: i) {
            i += 1
            guard let c = h.pointee.platform.clocks.block(b), c.pointee.fault.count > 0 else { continue }
            report("CLOCKS") { w in w.byte(32); w.text(c.pointee.name); w.kv("name", bytes: c.pointee.clockName(c.pointee.fault.id)) }
            block { c.pointee.fault.describe(&$0) }
        }
        if let p = h.pointee.platform.rpmh, p.pointee.lastStatus != .success {
            failed("RPMH", "send", p.pointee.lastStatus) { $0.kv("at", hex: UInt64(p.pointee.lastAddress)) }
        }
        if let p = h.pointee.platform.rpmh, p.pointee.transport.readsFailed, !d.pointee.shared.readsFailed {
            d.pointee.shared.readsFailed = true
            report("RPMH") { $0.text(" read-back unanswered") }
        }
    }

    func describeResources() {
        guard let h = d.pointee.shared.hub else { return }
        reportFaults()
        block(quiet: true) { h.pointee.describe(into: &$0) }
        if let p = h.pointee.platform.rpmh { block(quiet: true) { p.pointee.describe(into: &$0) } }
    }

    /// Lists the clocks and domains firmware left running.
    func surveyClocks() -> Bool {
        guard let h = hub(), let gcc = h.pointee.platform.clocks.block(.gcc) else { return failed("CLOCKS", "find", .unsupported) }
        var on = 0, domains = 0
        let all = wants("allclocks")
        gcc.pointee.survey { e in
            if e.isDomain { domains += 1 } else { on += 1 }
            guard e.isDomain || all else { return }
            line(quiet: true) { w in
                w.text(e.isDomain ? "DOMAIN " : "CLOCK "); w.raw(e.name)
                if !e.isDomain { w.kv("khz", e.hertz / 1000) }
                w.kv("value", hex: UInt64(e.value))
            }
        }
        let c = on, n = domains
        report("CLOCKS") { w in w.kv("running", c); w.kv("domains", n) }
        return true
    }
}
