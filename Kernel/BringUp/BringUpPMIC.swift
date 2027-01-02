import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreSPMI = SPMIBus<BringUpRegisters, BringUpDriverClock>

struct BringUpSPMIBus {
    var node: Int
    var bus: CoreSPMI
}

struct BringUpPMICPins {
    var node: Int
    var pins: UnsafeMutablePointer<PMICPins<CoreSPMI>>
}

struct BringUpPMIC {
    var buses: FixedList<BringUpSPMIBus>
    var pins: FixedList<BringUpPMICPins>
    var key: PMICPowerKey<CoreSPMI>?
    var next: UInt64 = 0
}

extension BringUpDrivers {
    /// Opens every SPMI bus read-only. Other drivers call this on demand.
    func pmic() -> UnsafeMutablePointer<BringUpPMIC>? {
        if let p = d.pointee.shared.pmic { return p }
        guard let p = place(BringUpPMIC(buses: FixedList(table(BringUpSPMIBus.self, 4)),
                                        pins: FixedList(table(BringUpPMICPins.self, 24)))) else { return nil }
        d.pointee.shared.pmic = p
        let t = tree
        SPMIDiscovery.forEachBus(t) { b in
            guard let w = b.windows({ registers($0) }) else { failed("SPMI", "map"); return }
            var bus = CoreSPMI(w, bus: b.index, ee: b.ee, readOnly: true, clock: clock)
            let s = withArena { bus.start(arena: &$0) }
            let x = bus
            line { w in x.describe(to: &w); if s != .success { w.kv("status", s.label) } }
            if s == .success { p.pointee.buses.append(BringUpSPMIBus(node: b.node, bus: bus)) }
        }
        return p.pointee.buses.count > 0 ? p : nil
    }

    /// The bus and address of a peripheral in the device tree.
    func spmi(_ node: Int) -> (bus: CoreSPMI, peripheral: SPMIDiscovery.Peripheral)? {
        guard let q = SPMIDiscovery.peripheral(tree, node), let p = pmic(),
              let i = p.pointee.buses.firstIndex({ $0.node == q.bus }) else { return nil }
        return (p.pointee.buses[i].bus, q)
    }

    /// The PMIC pin controller at `node`.
    func pmicPins(_ node: Int) -> UnsafeMutablePointer<PMICPins<CoreSPMI>>? {
        guard let p = pmic() else { return nil }
        if let i = p.pointee.pins.firstIndex({ $0.node == node }) { return p.pointee.pins[i].pins }
        guard let (bus, q) = spmi(node), var g = SPMIDiscovery.pins(tree, q, bus), g.start() == .success,
              let kept = place(g), p.pointee.pins.append(BringUpPMICPins(node: node, pins: kept)) else { return nil }
        return kept
    }

    func startPMIC() -> Bool {
        guard let p = pmic() else { return failed("PMIC", "find", .unsupported) }
        let t = tree
        var pins = 0, sensors = 0, hot = 0, warmest: Int32 = 0, scratch = 0, bad = 0
        SPMIDiscovery.forEachBus(t) { b in
            guard let i = p.pointee.buses.firstIndex({ $0.node == b.node }) else { return }
            var bus = p.pointee.buses[i].bus
            var ids = TextWriter(storage: bytes(512))
            SPMIDiscovery.forEachPMIC(t, b) { _, sid in
                ids.byte(32); ids.decimal(UInt64(sid)); ids.byte(61)
                if let id = PMICIdentity.read(&bus, slave: sid) {
                    ids.text(id.name); ids.byte(47); ids.hex(UInt64(id.model))
                } else { ids.text("?"); bad += 1 }
            }
            let found = ids.written
            report("PMIC") { w in w.kv("bus", b.index); w.raw(found) }
            SPMIDiscovery.forEachPeripheral(t, b) { q in
                switch q.kind {
                case .pins:
                    if let g = pmicPins(q.node) { pins += Int(g.pointee.lineCount) } else { bad += 1 }
                case .key:
                    guard var k = SPMIDiscovery.key(t, q, bus) else { return }
                    let s = k.start(), x = k
                    report("KEY") { w in
                        w.kv("code", Int(x.code)); w.kv("status", s.label); w.text(x.isPressed ? " pressed" : " released")
                        if let l = x.interrupt { w.kv("irq", hex: UInt64(l.line)) }
                    }
                    if s == .success && k.code == 116 { p.pointee.key = k }
                case .clock:
                    guard var c = SPMIDiscovery.clock(t, q, bus) else { return }
                    let s = c.start(), v = c.counter() ?? 0, x = c
                    report("RTC") { w in
                        w.kv("status", s.label); w.kv("seconds", Int(v)); w.text(x.running ? " running" : " stopped")
                    }
                case .thermal:
                    var a = PMICThermalAlarm(bus, slave: q.slave, base: q.base)
                    if a.start() == .success, let v = a.temperature(zone: 0) {
                        sensors += 1; warmest = max(warmest, v)
                        if a.stage > 0 { hot += 1 }
                    } else { bad += 1 }
                case .scratch:
                    var s = PMICScratch(bus, slave: q.slave, base: q.base)
                    if s.start() == .success { scratch += 1 } else { bad += 1 }
                case .other: break
                }
            }
        }
        report("PMIC") { w in
            w.kv("pins", pins); w.kv("alarms", sensors); w.kv("tripped", hot)
            if sensors > 0 { w.text(" max="); w.signed(Int64(warmest / 1000)); w.byte(67) }
            w.kv("scratch", scratch)
            if bad > 0 { w.kv("unreadable", bad) }
        }
        return keep("pmic", p, poll: { c in
            let p = c.assumingMemoryBound(to: BringUpPMIC.self)
            guard let me = BringUpDrivers.current, p.pointee.key != nil else { return }
            let now = me.now()
            guard now >= p.pointee.next else { return }
            p.pointee.next = now + 20_000
            switch p.pointee.key!.poll(now: now) {
            case .none: break
            case .pressed: me.report("KEY") { $0.text(" pressed") }
            case .released, .tapped:
                let held = p.pointee.key!.heldMicroseconds / 1000
                me.report("KEY") { w in w.text(" released"); w.kv("ms", held) }
            }
        })
    }
}
