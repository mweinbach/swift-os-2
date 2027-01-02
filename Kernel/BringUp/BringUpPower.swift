import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreLink = CoprocessorLink<BringUpRegisters, IPCC<BringUpRegisters>, BringUpDriverClock>
typealias CoreChannel = HostedChannel<CoreLink.Host>
typealias CorePMICGlink = PMICGlink<CoreChannel, BringUpDriverClock>

extension BringUpDrivers {
    /// The link to a coprocessor, before it is connected.
    func coprocessor(_ r: MachineRemote) -> CoreLink? {
        let f = machine.fabric
        guard let smem = core.openSharedMemory(f.sharedMemory),
              let l = registers(f.sharedLock), let lock = TCSRMutex(regs: l, lock: f.sharedLockIndex),
              let b = registers(f.doorbells) else { return nil }
        return CoreLink(remote: r, memory: smem, lock: lock, bell: IPCC(regs: b), clock: clock)
    }

    func describe(_ l: CoreLink, _ w: inout TextWriter) {
        w.kv("role", l.remote.role.label)
        if let s = l.state { w.kv("state", hex: UInt64(s)) }
        let p = l.positions
        w.text(" fifo="); w.decimal(UInt64(p.0)); w.byte(47); w.decimal(UInt64(p.1))
        w.byte(44); w.decimal(UInt64(p.2)); w.byte(47); w.decimal(UInt64(p.3))
        if l.reused { w.text(" reused") }
    }

    func listChannels(_ l: CoreLink) {
        report("GLINK") { w in
            describe(l, &w)
            w.text(" channels=")
            var first = true
            l.forEachChannel { n in if !first { w.byte(44) }; first = false; w.name(n) }
        }
    }

    /// Connects to a coprocessor that firmware started.
    func attach(_ r: MachineRemote) -> UnsafeMutablePointer<CoreLink>? {
        guard var l = coprocessor(r) else { failed("GLINK", "map"); return nil }
        let s = withArena { l.attach(arena: &$0) }
        guard s == .success else {
            let x = l
            failed("GLINK", l.step.label, s) { describe(x, &$0) }
            return nil
        }
        _ = wait(ms: 100) { l.poll(); return false }
        listChannels(l)
        return place(l)
    }

    func startBattery() -> Bool {
        let m = machine
        guard let r = m.remote(.systemControl), r.prestarted else { return failed("BATTERY", "find", .unsupported) }
        // A coprocessor that keeps running cannot start a second session.
        d.pointee.needsReset = true
        guard let link = attach(r) else { return false }
        d.pointee.shared.system = link
        _ = keep("soccp", link, poll: { $0.assumingMemoryBound(to: CoreLink.self).pointee.poll() },
                 stop: { $0.assumingMemoryBound(to: CoreLink.self).pointee.close(); return true })
        let name = CorePMICGlink.channelName(onSystemController: true)
        guard let ch = link.pointee.open(name, storage: bytes(8 * 2048)) else { return failed("BATTERY", "open", .timedOut) }
        guard var p = CorePMICGlink(channel: ch, clock: clock, scratch: bytes(2048)) else { return false }
        let notified = p.enableNotifications()
        let info = p.info(), reading = p.reading()
        guard let info, let reading else {
            return failed("BATTERY", info == nil ? "info" : "reading", .timedOut) { $0.kv("notify", notified ? 1 : 0) }
        }
        reportBattery(info, reading)

        guard var u = CoreUCSI(transport: p, clock: clock, scratch: bytes(1024)) else { return false }
        let s = u.start()
        let v = u.version, n = u.portCount
        report("UCSI") { w in w.kv("status", s.label); w.kv("version", hex: UInt64(v)); w.kv("ports", n) }
        var ports = BringUpPorts(ucsi: u, known: table(TypeCPortStatus.self, 8))
        guard s == .success, ports.known.count == 8 else { return true }
        ports.count = min(n, 8)
        var i = 0
        while i < 8 { ports.known[i] = TypeCPortStatus(); i += 1 }
        // Connections reappear shortly after the controller resets.
        let end = AArch64.counterValue &+ core.ticks(ms: 2500)
        repeat {
            ports.refresh()
            if ports.connected == ports.count { break }
            delay(ms: 100)
        } while AArch64.counterValue < end
        i = 0
        while i < ports.count { reportPort(i, ports.known[i]); i += 1 }
        guard let kept = place(ports) else { return false }
        d.pointee.shared.ports = kept
        return keep("battery", kept, poll: { c in
            let p = c.assumingMemoryBound(to: BringUpPorts.self)
            guard let me = BringUpDrivers.current else { return }
            p.pointee.ucsi.transport.poll()
            guard p.pointee.ucsi.transport.portsChanged || p.pointee.ucsi.transport.batteryChanged else { return }
            if p.pointee.ucsi.transport.batteryChanged, let i = p.pointee.ucsi.transport.info(),
               let r = p.pointee.ucsi.transport.reading() { me.reportBattery(i, r) }
            if p.pointee.ucsi.transport.portsChanged {
                var k = 0
                while k < 8, let port = p.pointee.ucsi.changedPort() {
                    k += 1
                    guard port < p.pointee.count, let st = p.pointee.ucsi.status(port: port) else { continue }
                    if st != p.pointee.known[port] { p.pointee.known[port] = st; me.reportPort(port, st) }
                }
            }
        })
    }

    func reportBattery(_ info: BatteryInfo, _ reading: BatteryReading) {
        report("BATTERY") { w in describeBattery(info, reading, &w) }
    }

    func describeBattery(_ info: BatteryInfo, _ reading: BatteryReading, _ w: inout TextWriter) {
        do {
            if let pc = reading.percent(info) { w.kv("percent", Int(pc)) }
            w.kv("state", reading.charging ? "charging" : reading.discharging ? "discharging" : "idle")
            w.kv("external", reading.external ? 1 : 0)
            w.kv("mv", Int(reading.millivolts)); w.kv("rate", Int(reading.rate))
            w.kv("left", Int(reading.remaining)); w.kv("full", Int(info.fullCapacity)); w.kv("design", Int(info.designCapacity))
            w.kv("unit", info.inMilliampHours ? "mAh" : "mWh")
            w.kv("cycles", Int(info.cycles)); w.kv("health", Int(info.healthPercent))
            w.text(" temp="); w.signed(Int64(reading.milliC / 1000)); w.byte(67)
        }
    }

    func reportPort(_ index: Int, _ st: TypeCPortStatus) {
        let m = machine
        let place = m.ports.firstIndex { Int($0.index) == index }.map { m.ports[$0].location } ?? .unknown
        report("PORT") { w in
            w.kv("index", index); w.kv("at", place.label)
            guard st.connected else { w.text(" empty"); return }
            w.kv("data", st.dataRole == .host ? "host" : st.dataRole == .device ? "device" : "none")
            w.kv("power", st.sourcing ? "source" : "sink")
            if st.powerDelivery { w.text(" pd"); w.kv("ma", Int(st.milliamps)) }
            if st.alternateMode { w.text(" alt") }
            if st.flipped { w.text(" flipped") }
        }
    }
}

typealias CoreUCSI = UCSIController<CorePMICGlink, BringUpDriverClock>

struct BringUpPorts {
    var ucsi: CoreUCSI
    var known: UnsafeMutableBufferPointer<TypeCPortStatus>
    var count = 0

    var connected: Int {
        var n = 0, i = 0
        while i < count { if known[i].connected { n += 1 }; i += 1 }
        return n
    }

    mutating func refresh() {
        var k = 0
        while k < 8 && ucsi.changedPort() != nil { k += 1 }
        var i = 0
        while i < count {
            if let st = ucsi.status(port: i) { known[i] = st }
            i += 1
        }
    }
}
