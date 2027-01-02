import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreUART = GENIUART<BringUpRegisters>
typealias CoreRadioPower = WCNPowerSequencer<CoreResources, BringUpDriverClock>
typealias CoreRadioSupply = WCNFunctionResources<CoreResources, BringUpDriverClock>
typealias CoreBluetoothRadio = QCABluetoothController<CoreUART, BringUpDriverClock, CoreRadioSupply, BringUpFirmware>
typealias CoreBluetooth = BluetoothStack<QCABluetoothTransport<CoreUART, BringUpDriverClock>, BringUpDriverClock, BluetoothMemoryKeys, BringUpRandom>

struct BringUpBluetooth {
    var radio: CoreBluetoothRadio
    var stack: CoreBluetooth
    var scanEnd: UInt64 = 0
    var pairs = false
    var next: UInt64 = 0
}

extension BringUpDrivers {
    /// Power sequencing shared by Wi-Fi and Bluetooth.
    func radioPower() -> UnsafeMutablePointer<CoreRadioPower>? {
        if let p = d.pointee.shared.radioPower { return p }
        guard let n = tree.find("qcom,wcn7850-pmu"), let p = place(CoreRadioPower(resources: resources(n), clock: clock)) else { return nil }
        d.pointee.shared.radioPower = p
        return p
    }

    func describeRadioPower(_ w: inout TextWriter) {
        guard let p = d.pointee.shared.radioPower?.pointee, p.status != .success else { return }
        w.kv("power", Int(p.step.rawValue))
        if p.failedSupply >= 0 { w.kv("supply", p.failedSupply) }
    }

    func describe(_ r: CoreBluetoothRadio) {
        report("BT") { w in
            w.kv("step", Int(r.step.rawValue)); w.kv("status", r.status.label)
            if let v = r.version {
                w.kv("product", hex: UInt64(v.product)); w.kv("rom", hex: UInt64(v.rom)); w.kv("soc", hex: UInt64(v.soc))
            }
            w.kv("board", hex: UInt64(r.boardID))
            let u = r.host.transport.h4.port
            w.kv("baud", Int(u.baud))
            if r.speedConfirmed { w.text(" confirmed") }
            if r.host.lastError != 0 { w.kv("hci", hex: UInt64(r.host.lastError)) }
            if u.overruns + u.framingErrors + u.breaks > 0 {
                w.kv("overruns", Int(u.overruns)); w.kv("framing", Int(u.framingErrors)); w.kv("breaks", Int(u.breaks))
            }
            if r.host.transport.h4.discarded > 0 { w.kv("noise", r.host.transport.h4.discarded) }
            if r.host.ready {
                w.kv("addr", hex: r.host.info.address); w.kv("version", Int(r.host.info.hciVersion))
                w.kv("build", bytes: r.buildLabel)
            }
            describeRadioPower(&w)
        }
    }

    func startBluetooth() -> Bool {
        let m = machine
        guard let n = node(m.bluetooth.device), tree.isCompatible(n, "qcom,wcn7850-bt"), let b = node(m.bluetooth.bus),
              let power = radioPower() else { return failed("BT", "find", .unsupported) }
        guard let e = engine(b, .uart) else { return false }
        guard var uart = CoreUART(regs: e.regs, version: e.version, clocks: e.clocks, flowControl: true) else {
            return failed("BT", "uart", .unsupported)
        }
        uart.buffer(receive: bytes(8192))
        if !e.clocks.selectable, let c = tree.resourceClock(b, named: "se"), let gcc = hub()?.pointee.platform.clocks.block(.gcc) {
            var tuner = GENIClockTuner(id: c.id) { id, hz in
                guard let g = BringUpDrivers.current?.hub()?.pointee.platform.clocks.block(.gcc) else { return 0 }
                return UInt32(clamping: g.pointee.setRate(clock: id, hertz: UInt64(hz)) ?? 0)
            }
            var i = 0
            // Faster rates serve only SPI engines.
            while let hz = gcc.pointee.tunableRate(c.id, i) { if hz <= 120_000_000 { tuner.offer(UInt32(hz)) }; i += 1 }
            if tuner.count > 0 { uart.tuner = tuner }
        }
        var address = m.bluetooth.address
        // Without a factory address, use a fresh locally administered one.
        if address == 0, let r = core.s.pointee.random.nextUInt64() { address = (r & 0xffff_ffff_ffff) & ~0x0100_0000_0000 | 0x0200_0000_0000 }
        let fw = firmware
        var baud = wants("slowbt") ? 115_200 : m.bluetooth.baud
        // Fall back to the fastest rate the engine clock can produce.
        let rates: [6 of UInt32] = [3_000_000, 2_000_000, 1_000_000, 921_600, 460_800, 115_200]
        var k = 0
        while !uart.supports(baud: baud) && k < 6 { if rates[k] < baud { baud = rates[k] }; k += 1 }
        guard let made = withArena({ CoreBluetoothRadio(port: uart, clock: clock, resources: CoreRadioSupply(power, .bluetooth),
                                                        firmware: fw, arena: &$0, baud: baud, address: address) }),
              let radio = place(made) else { return failed("BT", "memory", .exhausted) }
        radio.pointee.attempts = 2
        let s = radio.pointee.start()
        describe(radio.pointee)
        guard s == .success else { radio.pointee.host.transport.h4.port.shutdown(); return false }

        var policy = BluetoothSecurityPolicy()
        // Asking for pairing on the command line is the consent.
        policy.confirmJustWorks = false
        let keys = BluetoothMemoryKeys(storage: table(BluetoothBond.self, 8)), host = radio.pointee.host
        guard let stack = withArena({ CoreBluetooth(host: host, keys: keys, random: BringUpRandom(), policy: policy,
                                                    arena: &$0, connections: 2) }),
              let bt = place(BringUpBluetooth(radio: radio.pointee, stack: stack)) else {
            radio.pointee.stop(); return failed("BT", "memory", .exhausted)
        }
        let up = bt.pointee.stack.start()
        guard up == .success else {
            let code = bt.pointee.stack.host.lastError
            bt.pointee.radio.host = bt.pointee.stack.host; bt.pointee.radio.stop()
            return failed("BT", "stack", up) { $0.kv("hci", hex: UInt64(code)) }
        }
        bt.pointee.pairs = wants("pair")
        let scan = bt.pointee.stack.discover(true)
        if scan != .success { failed("BT", "scan", scan) }
        else if core.host.plan.stay > 0 { bt.pointee.scanEnd = now() + 6_000_000 }
        else {
            _ = wait(ms: 4000) { bt.pointee.stack.poll(); return false }
            finishScan(bt)
        }
        return keep("bt", bt, poll: { BringUpDrivers.current?.pollBluetooth($0.assumingMemoryBound(to: BringUpBluetooth.self)) },
                    stop: { c in
            let bt = c.assumingMemoryBound(to: BringUpBluetooth.self)
            if bt.pointee.scanEnd != 0 { BringUpDrivers.current?.finishScan(bt) }
            var i = 0
            while let k = bt.pointee.stack.connections.at(i) {
                if k.phase != .free { _ = bt.pointee.stack.disconnect(k.handle) }
                i += 1
            }
            bt.pointee.stack.poll()
            bt.pointee.radio.host = bt.pointee.stack.host
            bt.pointee.radio.stop()
            bt.pointee.radio.host.transport.h4.port.shutdown()
            return true
        })
    }

    func finishScan(_ bt: UnsafeMutablePointer<BringUpBluetooth>) {
        bt.pointee.scanEnd = 0
        _ = bt.pointee.stack.discover(false)
        let peers = bt.pointee.stack.host.peers
        var inputs = 0, best: BluetoothPeer?
        var i = 0
        while let p = peers.at(i) {
            i += 1
            if p.isInputDevice {
                inputs += 1
                if p.connectable && (best == nil || p.rssi > best!.rssi) { best = p }
            }
            guard i <= 24 else { continue }
            report("BTPEER") { w in
                w.kv("addr", hex: p.address); w.text(p.lowEnergy ? " le" : " classic")
                w.text(" rssi="); w.signed(Int64(p.rssi))
                if p.isInputDevice { w.text(" input") }
                if p.nameLength > 0 { p.withName { w.kv("name", bytes: $0) } }
            }
        }
        let n = inputs
        report("BTSCAN") { w in w.kv("peers", peers.count); w.kv("inputs", n) }
        if bt.pointee.pairs, let p = best {
            let s = bt.pointee.stack.connect(p)
            report("BT") { w in w.kv("pairing", hex: p.address); w.kv("status", s.label) }
        }
    }

    func pollBluetooth(_ bt: UnsafeMutablePointer<BringUpBluetooth>) {
        let t = now()
        guard t >= bt.pointee.next else { return }
        bt.pointee.next = t + 500
        bt.pointee.stack.poll()
        if bt.pointee.scanEnd != 0 && t >= bt.pointee.scanEnd { finishScan(bt) }
        while let e = bt.pointee.stack.nextEvent() {
            switch e {
            case .connected(_, let p): report("BT") { $0.kv("connected", hex: p) }
            case .bonded(_, let p): report("BT") { $0.kv("bonded", hex: p) }
            case .ready(let h, let k):
                let level = bt.pointee.stack.battery(h)
                report("BT") { w in w.kv("ready", k.label); if let level { w.kv("battery", Int(level)) } }
            case .disconnected(_, let p, let f, let c):
                report("BT") { w in w.kv("gone", hex: p); w.kv("why", Int(f.rawValue)); w.kv("code", hex: UInt64(c)) }
            case .connectFailed(let p, let c): report("BT") { w in w.kv("unreachable", hex: p); w.kv("code", hex: UInt64(c)) }
            case .fault(let c): failed("BT", "controller") { $0.kv("code", hex: UInt64(c)) }
            case .prompt(let h):
                guard let q = bt.pointee.stack.prompt else { break }
                switch q.prompt {
                case .consent: _ = bt.pointee.stack.confirm(h, bt.pointee.pairs)
                case .compare(let n):
                    report("BT") { $0.kv("compare", Int(n)) }
                    _ = bt.pointee.stack.confirm(h, bt.pointee.pairs)
                case .display(let n): report("BT") { $0.kv("type", Int(n)) }
                case .enterPasskey, .enterPIN: _ = bt.pointee.stack.confirm(h, false)
                }
            }
        }
        while let s = bt.pointee.stack.next() {
            switch s {
            case .motion(let x, let y): report("BT") { w in w.text(" move="); w.signed(Int64(x)); w.byte(44); w.signed(Int64(y)) }
            case .scroll(_, let y): report("BT") { w in w.text(" scroll="); w.signed(Int64(y)) }
            default: key(s)
            }
        }
    }
}
