import SwiftOSDriverCore
import SwiftOSFirmware

/// Opens the SPMI bus for writes only around one peripheral's accesses.
struct CorePMICWriter: SPMIController {
    var bus: CoreSPMI
    func read(slave: UInt8, register: UInt16, into buffer: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var b = bus
        return b.read(slave: slave, register: register, into: buffer)
    }
    func write(slave: UInt8, register: UInt16, from buffer: UnsafeRawBufferPointer) -> DriverStatus {
        var b = bus
        let was = b.readOnly
        b.readOnly = false
        let s = b.write(slave: slave, register: register, from: buffer)
        b.readOnly = was
        return s
    }
}

typealias CoreRepeater = USBRepeater<CorePMICWriter, CoreResources, BringUpDriverClock>
typealias CoreUSBPHY = USBEUSB2PHY<BringUpRegisters, CoreResources, BringUpDriverClock, CoreRepeater>
typealias CoreUSB3PHY = USB3QMPPHY<BringUpRegisters, CoreResources, BringUpDriverClock>
typealias CoreUSBPair = USBPHYPair<CoreUSBPHY, CoreUSB3PHY>
typealias CoreUSBGlue = USBQualcommGlue<BringUpRegisters, CoreResources, BringUpDriverClock, CoreUSBPair>
typealias CoreUSBDevice = USBQualcommDevice<BringUpRegisters, CoreResources, BringUpDriverClock, CoreUSBPHY, CoreDMA>
typealias CoreGadget = USBSerialGadget<CoreUSBDevice, CoreDMA>
typealias CoreXHCI = XHCIController<BringUpRegisters, BringUpDriverClock, CoreDMA>
typealias CoreUSBHost = USBSharedHost<CoreXHCI>
typealias CoreUSBDisk = USBMassStorage<CoreUSBHost, BringUpDriverClock, CoreDMA>
typealias CoreUSBKeys = USBKeyboard<CoreUSBHost, CoreDMA>

struct BringUpConsole {
    var gadget: CoreGadget
    var session = ConsoleSession()
    var scratch: UnsafeMutableRawBufferPointer
    var lines: ConsoleLines
    var input: UnsafeMutableRawBufferPointer
    var output: UnsafeMutableRawBufferPointer
    var heard: UInt64 = 0
    /// Commands wait until every driver has started.
    var ready = false
    var busy = false
    var pumped: UInt64 = 0
    var seen = USBSerialStep.idle
    /// Sends the log as it grows, so it survives a machine that resets.
    var tracing = false
    var following = false
    var sent = 0
    var port = 0
    var late = false
    var used = false
}

/// Watches for a development computer plugged in after startup.
struct BringUpLinkWatch {
    var on = false
    var next: UInt64 = 0
    var tries = 0
    var tried = -1
}

struct BringUpUSBBus {
    var host: UnsafeMutablePointer<CoreXHCI>
    var dma: CoreDMA
    var scanner: USBEnumerator
    var glue: UnsafeMutablePointer<CoreUSBGlue>?
    var pci: BringUpPCIFunction?
    var slots: UnsafeMutableBufferPointer<UInt8>
    var keys: UnsafeMutablePointer<CoreUSBKeys>?
    var next: UInt64 = 0
    var count = 0
}

extension BringUpDrivers {
    func describe(_ p: CoreUSBPHY, _ w: inout TextWriter) {
        w.kv("phy", Int((p.step == .failed ? p.failedStep : p.step).rawValue))
        w.kv("phy-err", hex: UInt64(p.lastError))
        let r = p.repeater
        w.kv("repeater", Int((r.step == .failed ? r.failedStep : r.step).rawValue))
        w.kv("repeater-err", hex: UInt64(r.lastError))
    }

    /// The high-speed PHY of a Qualcomm USB controller.
    func usbPHY(_ n: Int) -> CoreUSBPHY? {
        let t = tree
        guard let p = t.reference(n, "phys"), t.isCompatible(p, "qcom,sm8750-m31-eusb2-phy"), let regs = registers(p),
              let r = t.reference(p, "phys"), t.isCompatible(r, "qcom,smb2370-eusb2-repeater"),
              let (bus, q) = spmi(r) else { failed("USB", "phy", .unsupported); return nil }
        vote(n); assignClocks(n)
        let rep = CoreRepeater(bus: CorePMICWriter(bus: bus), slave: q.slave, base: q.base, resources: resources(r), clock: clock)
        return CoreUSBPHY(regs: regs, resources: resources(p), clock: clock, repeater: rep)
    }

    /// The SuperSpeed PHY of a Qualcomm USB controller.
    func usb3PHY(_ n: Int, flipped: Bool) -> CoreUSB3PHY? {
        let t = tree
        guard let names = t.property(n, "phy-names"), StringList.index(of: "usb3-phy", in: names) == 1,
              let first = t.reference(n, "phys"), let cells = t.cell(first, "#phy-cells"), cells < 4,
              let p = t.reference(n, "phys", Int(cells) + 1), t[p].enabled,
              t.isCompatible(p, "qcom,glymur-qmp-usb3-dp-phy"), let regs = registers(p) else { return nil }
        return CoreUSB3PHY(regs: regs, resources: resources(p), clock: clock, flipped: flipped)
    }

    func portStatus() -> UnsafeMutablePointer<BringUpPorts>? {
        if d.pointee.shared.ports == nil && d.pointee.shared.system == nil && machine.remote(.systemControl) != nil {
            _ = startBattery()
        }
        return d.pointee.shared.ports
    }

    func status(of p: MachinePort) -> TypeCPortStatus? {
        guard let s = d.pointee.shared.ports, Int(p.index) < s.pointee.count else { return nil }
        return s.pointee.known[Int(p.index)]
    }

    /// The port a development computer is attached to. A charger also
    /// presents itself as a host, so a partner without power delivery wins.
    func linkPort() -> MachinePort? {
        let m = machine
        var forced: Int?
        if wants("link0") { forced = 0 } else if wants("link1") { forced = 1 } else if wants("link2") { forced = 2 }
        if let forced { return m.ports.firstIndex { Int($0.index) == forced }.map { m.ports[$0] } }
        let known = portStatus() != nil
        var best: MachinePort?, score = 0, i = 0
        while let p = m.ports.at(i) {
            i += 1
            guard p.canDevice, let n = node(p.usb), tree.isCompatible(n, "qcom,snps-dwc3") else { continue }
            var s = 0
            if known {
                guard let st = status(of: p), st.connected, st.dataRole == .device else { continue }
                s = st.powerDelivery ? 1 : 3
            } else { s = 1 }
            if p.location == .right { s += 1 }
            if s > score { score = s; best = p }
        }
        return best
    }

    func startLink() -> Bool {
        guard let p = linkPort() else {
            if core.host.plan.resident { report("LINK") { $0.text(" waiting for a cable") }; return false }
            return failed("LINK", "port", .notReady)
        }
        return startLink(on: p, late: false)
    }

    func startLink(on p: MachinePort, late: Bool) -> Bool {
        guard let n = node(p.usb), tree.isCompatible(n, "qcom,snps-dwc3"), let regs = registers(n) else {
            return failed("LINK", "port", .notReady)
        }
        guard let phy = usbPHY(n) else { return false }
        let mem = dma(n, budget: 4 << 20)
        guard mem.isUsable else { return false }
        requireReset()
        let dev = CoreUSBDevice(regs: regs, resources: resources(n), clock: clock, phy: phy, dma: mem)
        guard let g = CoreGadget(controller: dev, dma: mem, unit: UInt32(p.index), transmitBytes: 128 << 10, prefix: "SWKERN"),
              let c = place(BringUpConsole(gadget: g, scratch: bytes(1024),
                                              lines: ConsoleLines(lines: bytes(2048), data: bytes(1 << 20)),
                                              input: bytes(4096), output: bytes(1 << 20))) else { return failed("LINK", "memory", .exhausted) }
        let s = c.pointee.gadget.start()
        guard s == .success else {
            let x = c.pointee.gadget.controller.glue.phy
            failed("LINK", "start", s) { w in w.kv("at", hex: regs.base); describe(x, &w) }
            block { c.pointee.gadget.controller.describe(&$0) }
            _ = c.pointee.gadget.controller.shutdown()
            return false
        }
        report("LINK") { w in w.kv("port", Int(p.index)); w.kv("at", p.location.label); w.kv("usb", hex: regs.base) }
        d.pointee.shared.console = c
        c.pointee.port = Int(p.index); c.pointee.late = late; c.pointee.ready = late
        if core.host.plan.resident { d.pointee.linkWatch.on = true; d.pointee.linkWatch.tried = Int(p.index) }
        _ = wait(ms: late ? 1500 : 3000) { c.pointee.gadget.poll(); return c.pointee.gadget.isConfigured }
        c.pointee.used = c.pointee.gadget.isConfigured
        block { c.pointee.gadget.describe(&$0) }
        if !c.pointee.gadget.isConfigured { block { c.pointee.gadget.controller.describe(&$0) } }
        c.pointee.seen = c.pointee.gadget.step
        if wants("trace") {
            c.pointee.tracing = true
            _ = wait(ms: 10_000) { pollConsole(c); return c.pointee.following }
            if !c.pointee.following { report("LINK") { $0.text(" nobody is following the log") } }
        }
        return keep("link", c, poll: { BringUpDrivers.current?.pollConsole($0.assumingMemoryBound(to: BringUpConsole.self)) },
                    stop: { BringUpDrivers.current?.stopConsole($0.assumingMemoryBound(to: BringUpConsole.self)) ?? true })
    }

    func awaitLink() -> Bool {
        guard d.pointee.shared.ports != nil else { return false }
        d.pointee.linkWatch.on = true
        return true
    }

    /// Starts the console when a computer is plugged in later, and moves
    /// it off a port where nothing ever answered.
    func watchLink() {
        guard d.pointee.linkWatch.on, let ports = d.pointee.shared.ports else { return }
        let t = now()
        guard t >= d.pointee.linkWatch.next, d.pointee.linkWatch.tries < 4 else { return }
        d.pointee.linkWatch.next = t + 1_000_000
        let c = d.pointee.shared.console
        if let c {
            if c.pointee.gadget.isConfigured { c.pointee.used = true; return }
        }
        let tried = d.pointee.linkWatch.tried
        if tried >= 0 && tried < ports.pointee.count && !ports.pointee.known[tried].connected {
            d.pointee.linkWatch.tried = -1
        }
        guard let p = linkPort(), Int(p.index) != d.pointee.linkWatch.tried else { return }
        if let c {
            if Int(p.index) == c.pointee.port { return }
            let old = c.pointee.port < ports.pointee.count ? ports.pointee.known[c.pointee.port] : TypeCPortStatus()
            // A port that worked keeps the console while its cable stays in.
            if c.pointee.used && old.connected { return }
            let ctx = UnsafeMutableRawPointer(c)
            if let i = d.pointee.running.firstIndex({ $0.context == ctx }) { d.pointee.running.remove(at: i) }
            allow(seconds: 20)
            _ = stopConsole(c)
        }
        d.pointee.linkWatch.tries += 1
        d.pointee.linkWatch.tried = Int(p.index)
        allow(seconds: 20)
        _ = startLink(on: p, late: true)
    }

    func stopConsole(_ c: UnsafeMutablePointer<BringUpConsole>) -> Bool {
        d.pointee.shared.console = nil
        block { c.pointee.gadget.describe(&$0) }
        follow(c)
        var k = clock
        if c.pointee.gadget.isOpen { _ = c.pointee.gadget.drain(microseconds: 500_000, clock: &k) }
        _ = c.pointee.gadget.stop()
        return c.pointee.gadget.controller.shutdown() == .success
    }

    /// Keeps the USB side alive while other drivers start.
    func pumpConsole() {
        guard let c = d.pointee.shared.console, !c.pointee.busy else { return }
        let t = AArch64.counterValue
        guard t &- c.pointee.pumped > core.s.pointee.hertz / 1000 else { return }
        c.pointee.pumped = t
        c.pointee.busy = true
        follow(c)
        c.pointee.gadget.poll()
        c.pointee.busy = false
    }

    func follow(_ c: UnsafeMutablePointer<BringUpConsole>) {
        guard c.pointee.following else { return }
        let log = core.host.log.written, total = core.host.logged, gone = total - log.count
        guard total > c.pointee.sent else { return }
        if c.pointee.sent < gone { c.pointee.sent = gone }
        c.pointee.sent += c.pointee.gadget.write(Bytes.rest(log, from: c.pointee.sent - gone))
    }

    /// Gets the log to a following host before hardware is touched.
    func pushTrace() {
        guard let c = d.pointee.shared.console, c.pointee.tracing, !c.pointee.busy else { return }
        pollConsole(c)
        guard c.pointee.following else { return }
        c.pointee.busy = true
        var k = clock
        _ = c.pointee.gadget.drain(microseconds: 100_000, clock: &k)
        c.pointee.busy = false
    }

    func send(_ c: UnsafeMutablePointer<BringUpConsole>, _ data: UnsafeRawBufferPointer) {
        var o = 0
        var end = now() + 3_000_000
        while o < data.count && c.pointee.gadget.isOpen && now() < end {
            let n = c.pointee.gadget.write(Bytes.rest(data, from: o))
            if n > 0 { o += n; end = now() + 3_000_000 }
            c.pointee.gadget.poll()
            feed()
        }
    }

    func reply(_ c: UnsafeMutablePointer<BringUpConsole>, _ data: UnsafeRawBufferPointer) {
        withUnsafeTemporaryAllocation(byteCount: 32, alignment: 8) { b in
            var w = TextWriter(storage: b)
            w.byte(10)
            ConsoleSession.header(data.count, &w)
            send(c, w.written)
        }
        send(c, data)
    }

    func reply(_ c: UnsafeMutablePointer<BringUpConsole>, _ text: StaticString) { reply(c, Bytes.view(text)) }

    func pollConsole(_ c: UnsafeMutablePointer<BringUpConsole>) {
        guard !c.pointee.busy else { return }
        c.pointee.busy = true
        defer { c.pointee.busy = false }
        c.pointee.gadget.poll()
        let step = c.pointee.gadget.step
        if step != c.pointee.seen && (step == .configured || step == .failed || c.pointee.seen == .configured) {
            c.pointee.seen = step
            block { c.pointee.gadget.describe(&$0) }
        }
        guard c.pointee.ready || c.pointee.tracing else { return }
        follow(c)
        if c.pointee.lines.missing > 0 && now() - c.pointee.heard > 10_000_000 { c.pointee.lines.abandon() }
        while true {
            let input = c.pointee.input
            let n = c.pointee.gadget.read(into: input)
            guard n > 0 else { return }
            c.pointee.heard = now()
            var o = 0
            while o < n {
                let (used, e) = c.pointee.lines.feed(Bytes.part(Bytes.frozen(input), o, n - o))
                o += used
                switch e {
                case .none: break
                case .rejected: reply(c, "error: command or data too long\n")
                case .line: command(c)
                }
            }
        }
    }

    func command(_ c: UnsafeMutablePointer<BringUpConsole>) {
        let l = c.pointee.lines, text = l.text
        var s = ConsoleCommand.unknown
        if l.payload.count == 0 {
            var i = 0
            while i < text.count { _ = c.pointee.session.feed(text[i]); i += 1 }
            s = c.pointee.session.feed(10)
        }
        switch s {
        case .none: break
        case .follow:
            c.pointee.following = true
            c.pointee.sent = 0
            follow(c)
        case .hello: reply(c, "SwiftOS kernel console\n")
        case .log: reply(c, core.host.log.written)
        case .status:
            var w = TextWriter(storage: c.pointee.scratch)
            w.text("up="); w.decimal(UInt64(d.pointee.started)); w.kv("down", d.pointee.failed)
            w.kv("seconds", now() / 1_000_000); w.byte(10)
            var i = 0
            while let r = d.pointee.running.at(i) { w.text("running "); w.text(r.name); w.byte(10); i += 1 }
            c.pointee.gadget.describe(&w)
            reply(c, w.written)
        case .done where core.host.plan.resident && !d.pointee.rescuing:
            allow(seconds: 20)
            if depart(.reset, link: true) {
                if c.pointee.following { send(c, Bytes.view("SWIFTOS:FOLLOWED\n")) } else { reply(c, "ok\n") }
            } else { reply(c, "error: cannot ask for the link\n") }
        case .done:
            if c.pointee.following { send(c, Bytes.view("SWIFTOS:FOLLOWED\n")) } else { reply(c, "ok\n") }
            d.pointee.finished = true
        case .reset: reply(c, "ok\n"); core.host.plan.exit = .reset; d.pointee.finished = true
            if core.host.plan.resident { core.host.plan.hold = 0 }
        case .off: reply(c, "ok\n"); core.host.plan.exit = .off; d.pointee.finished = true
            if core.host.plan.resident { core.host.plan.hold = 0 }
        case .unknown:
            guard c.pointee.ready, !d.pointee.rescuing else { reply(c, "error: not now\n"); return }
            allow(seconds: 60)
            let mark = core.host.logged
            if networkCommand(l) || gpuCommand(l) {
                reply(c, since(mark))
            } else if let n = fileCommand(l, into: c.pointee.output) ?? systemCommand(l, into: c.pointee.output, remote: true) {
                reply(c, Bytes.frozen(c.pointee.output, n))
            } else {
                reply(c, "commands: hello log follow status done reset off link net ping dns info disk date gpu; fs help lists file commands\n")
            }
        }
    }

    /// Offers the log once more after a fault cut the run short.
    func rescueConsole() {
        guard let c = d.pointee.shared.console else { return }
        c.pointee.busy = false
        c.pointee.ready = true
        d.pointee.finished = false
        if c.pointee.following {
            follow(c)
            send(c, Bytes.view("SWIFTOS:SERVING after a fault\n"))
        }
        let end = now() + 30_000_000
        while now() < end && !d.pointee.finished {
            allow(seconds: 5)
            pollConsole(c)
            AArch64.spinHint()
        }
        d.pointee.rescued = d.pointee.finished
        _ = stopConsole(c)
    }

    // MARK: Host

    func startUSB() -> Bool {
        let t = tree, m = machine
        var up = 0, n = 0
        while n < t.count {
            let i = n
            n += 1
            guard t[i].enabled, t.isCompatible(i, "pci-host-ecam-generic"), let b = pci(i) else { continue }
            var k = b.pointee.host.find(classCode: 0x0c0330)
            while let f = k {
                k = b.pointee.host.find(classCode: 0x0c0330, from: f + 1)
                guard let fn = pciFunction(b, f, budget: 16 << 20, limit: 1 << 20) else { continue }
                if hostUSB(fn.regs, fn.dma, pci: fn) { up += 1 } else { b.pointee.quiesce(f) }
            }
        }
        var i = 0
        while let p = m.ports.at(i) {
            i += 1
            guard p.canHost, let u = node(p.usb), t.isCompatible(u, "qcom,snps-dwc3") else { continue }
            if portStatus() != nil {
                guard let st = status(of: p), st.connected, st.dataRole == .host else { continue }
            }
            guard let regs = registers(u), let phy = usbPHY(u) else { continue }
            let mem = dma(u, budget: 16 << 20)
            let st = status(of: p)
            let flipped = (st?.flipped ?? false) != wants("usbflip")
            let fast = wants("usb2") ? nil : usb3PHY(u, flipped: flipped)
            guard mem.isUsable, let g = place(CoreUSBGlue(regs: regs, resources: resources(u), clock: clock,
                                                          phy: CoreUSBPair(high: phy, superSpeed: fast, flipped: flipped),
                                                          utmiOnly: fast == nil)) else { continue }
            requireReset()
            // When nothing answers, try the other lane orientation once.
            var attempt = 0
            while attempt < 2 {
                attempt += 1
                let s = g.pointee.setRole(.host)
                guard s == .success else {
                    let x = g.pointee.phy.high
                    failed("USB", "host", s) { w in w.kv("at", hex: regs.base); describe(x, &w) }
                    block { g.pointee.describe(&$0) }
                    _ = g.pointee.powerOff()
                    break
                }
                if let x = g.pointee.phy.superSpeed {
                    let r = g.pointee.phy.superSpeedStatus
                    report("USB3") { w in
                        w.kv("at", hex: regs.base); w.kv("status", r.label)
                        if x.flipped { w.text(" flipped") }
                        if r != .success { w.kv("step", Int(x.failedStep.rawValue)); w.kv("err", hex: UInt64(x.lastError)) }
                    }
                }
                let again = attempt == 1 && !g.pointee.highSpeedOnly && st != nil
                if hostUSB(regs, mem, glue: g, mayRetry: again) { up += 1; break }
                _ = g.pointee.powerOff()
                guard again, g.pointee.phy.superSpeed != nil else { break }
                g.pointee.phy.flipped.toggle()
                g.pointee.phy.superSpeed?.flipped.toggle()
                delay(ms: 200)
            }
        }
        return up > 0
    }

    /// With `mayRetry`, gives up when no device attached at SuperSpeed.
    func hostUSB(_ regs: BringUpRegisters, _ mem: CoreDMA, glue: UnsafeMutablePointer<CoreUSBGlue>? = nil,
                 pci: BringUpPCIFunction? = nil, mayRetry: Bool = false) -> Bool {
        let slots = table(UInt8.self, 64)
        guard slots.count == 64, let scanner = USBEnumerator(scratch: bytes(USBEnumerator.scratchBytes)),
              let h = place(CoreXHCI(regs: regs, clock: clock, dma: mem)) else { return false }
        let s = h.pointee.start()
        guard s == .success else { block { h.pointee.describe(&$0) }; return false }
        var i = 0
        while i < 64 { slots[i] = 0; i += 1 }
        guard let b = place(BringUpUSBBus(host: h, dma: mem, scanner: scanner, glue: glue, pci: pci, slots: slots)) else {
            _ = h.pointee.stop(); return false
        }
        // Devices announce themselves some time after the ports get power.
        let fast = glue.map { !$0.pointee.highSpeedOnly } ?? false
        func present(_ onlyFast: Bool) -> Bool {
            var p = 0
            while p < h.pointee.portCount {
                if h.pointee.isConnected(p) && (!onlyFast || h.pointee.isSuperSpeedPort(p)) { return true }
                p += 1
            }
            return false
        }
        if fast { _ = wait(ms: 1500) { present(true) } }
        _ = wait(ms: glue == nil ? 300 : 1000) { present(false) }
        delay(ms: 100)
        while h.pointee.changedPort() != nil {}
        block { h.pointee.describe(&$0) }
        // SuperSpeed ports go first, since one device may show on both.
        var pass = 0
        while pass < 2 {
            i = 0
            while i < min(h.pointee.portCount, 64) {
                if h.pointee.isSuperSpeedPort(i) == (pass == 0) && !(glue != nil && b.pointee.count > 0) { attachUSB(b, i) }
                i += 1
            }
            pass += 1
        }
        if mayRetry && b.pointee.count == 0 { _ = h.pointee.stop(); return false }
        return keep("usb", b, poll: { BringUpDrivers.current?.pollUSB($0.assumingMemoryBound(to: BringUpUSBBus.self)) },
                    stop: { c in
            let b = c.assumingMemoryBound(to: BringUpUSBBus.self)
            b.pointee.keys?.pointee.close()
            BringUpDrivers.current?.releaseDisk(b)
            let ok = b.pointee.host.pointee.stop() == .success
            if let f = b.pointee.pci { f.bus.pointee.quiesce(f.index) }
            _ = b.pointee.glue?.pointee.powerOff()
            return ok
        })
    }

    func attachUSB(_ b: UnsafeMutablePointer<BringUpUSBBus>, _ port: Int) {
        var h = CoreUSBHost(b.pointee.host)
        var got = b.pointee.scanner.enumerate(&h, port: port), tries = 1
        while got == nil {
            let e = b.pointee.scanner
            if e.step == .reset && e.status == .notReady { return }
            if tries == 3 {
                failed("USB", "enumerate", e.status) { w in w.kv("port", port); w.kv("at", Int(e.step.rawValue)) }
                block { b.pointee.host.pointee.describe(&$0) }
                return
            }
            tries += 1
            delay(ms: 200)
            got = b.pointee.scanner.enumerate(&h, port: port)
        }
        guard let dev = got else { return }
        b.pointee.slots[port] = dev.slot
        b.pointee.count += 1
        block { dev.describe(&$0) }
        // Only the container file behind /data is ever written.
        let writable = wantsFiles && !wants("fsro") && !core.host.plan.installed
        if var disk = CoreUSBDisk(host: h, clock: clock, dma: b.pointee.dma, device: dev, writable: writable) {
            let s = disk.start()
            let x = disk
            block { x.describe(&$0) }
            if s == .success { inspectDisk(&disk) }
            if s != .success || !adoptDisk(b, disk) { disk.close() }
        }
        if b.pointee.keys == nil, let k = CoreUSBKeys(host: h, dma: b.pointee.dma, device: dev) {
            b.pointee.keys = place(k)
            _ = consoleInput()
            report("USB") { $0.text(" keyboard ready") }
        }
    }

    func pollUSB(_ b: UnsafeMutablePointer<BringUpUSBBus>) {
        let t = now()
        guard t >= b.pointee.next else { return }
        b.pointee.next = t + 4000
        if let k = b.pointee.keys {
            while let s = k.pointee.next() { key(s) }
        }
        guard let p = b.pointee.host.pointee.changedPort(), p < 64 else { return }
        let old = b.pointee.slots[p]
        if old != 0 {
            releaseDisk(b, slot: old)
            if let k = b.pointee.keys, k.pointee.slot == old { k.pointee.close(); b.pointee.keys = nil }
            b.pointee.host.pointee.detach(slot: old)
            b.pointee.slots[p] = 0
            report("USB") { w in w.kv("port", p); w.text(" detached") }
        }
        if b.pointee.host.pointee.portSpeed(p) != .unknown { attachUSB(b, p) }
    }
}
