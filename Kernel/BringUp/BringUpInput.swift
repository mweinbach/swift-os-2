import SwiftOSDriverCore
import SwiftOSFirmware

/// An I2C bus on a serial engine, shared by the devices on it.
struct CoreI2C: I2CController {
    enum Engine {
        case fifo(GENII2C<BringUpRegisters, BringUpDriverClock>)
        case dma(GENIGPII2C<BringUpRegisters, CoreDMA, BringUpDriverClock>)
    }
    struct State { var node: Int; var engine: Engine }
    let state: UnsafeMutablePointer<State>

    func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        switch state.pointee.engine {
        case .fifo(var e):
            let s = e.transfer(address: address, write: write, read: read)
            state.pointee.engine = .fifo(e)
            return s
        case .dma(var e):
            let s = e.transfer(address: address, write: write, read: read)
            state.pointee.engine = .dma(e)
            return s
        }
    }

    func describe(_ w: inout TextWriter) {
        switch state.pointee.engine {
        case .fifo(let e): w.kv("i2c", Int(e.fault.rawValue)); w.kv("raw", hex: UInt64(e.lastStatus))
        case .dma(let e):
            w.kv("i2c", Int(e.fault.rawValue)); w.kv("raw", hex: UInt64(e.lastStatus))
            w.kv("gpi", Int(e.gpi.step.rawValue)); w.kv("gpi-error", hex: UInt64(e.gpi.lastError))
        }
    }

    func stop() -> Bool {
        guard case .dma(var e) = state.pointee.engine else { return true }
        let s = e.stop()
        state.pointee.engine = .dma(e)
        return s == .success
    }
}

struct BringUpEngine {
    var regs: BringUpRegisters
    var wrapper: Int
    var version: UInt32
    var clocks: GENIClockTable
    var needsDMA: Bool
}

typealias CoreHID = HIDDevice<CoreI2C, CorePins, CoreResources, BringUpDriverClock>

struct BringUpInputDevice {
    var bus: CoreI2C
    var device: CoreHID
    var pointer: InputPointer
    var x: Int32 = 0, y: Int32 = 0
    var reported: UInt64 = 0
    var down = false
}

/// Collects keystrokes from every keyboard.
struct BringUpConsoleInput {
    var keys = InputKeyboard()
    var text: UnsafeMutableRawBufferPointer
    var count = 0
}

struct BringUpEC {
    var ec: EmbeddedControllerYoga<CoreI2C, BringUpDriverClock>
    var next: UInt64 = 0
}

extension InputKind {
    var label: StaticString {
        switch self {
        case .unknown: return "unknown"
        case .keyboard: return "keyboard"
        case .mouse: return "mouse"
        case .touchpad: return "touchpad"
        case .touchscreen: return "touchscreen"
        case .pen: return "pen"
        case .consumer: return "consumer"
        case .switches: return "switches"
        }
    }
}

extension BringUpDrivers {
    /// Powers a serial engine and makes sure it runs `proto`.
    func engine(_ n: Int, _ proto: GENIProtocol) -> BringUpEngine? {
        let t = tree
        guard let w = t.parent(n), t.isCompatible(w, "qcom,geni-se-qup"), let gccNode = t.find("qcom,glymur-gcc"),
              var gcc = registers(gccNode), var regs = registers(n), var wrap = registers(w) else {
            failed("GENI", "find", .unsupported); return nil
        }
        let at = regs.base
        vote(n)
        var wr = resources(w), er = resources(n)
        let s = GENI.powerOn(wrapper: &wr, engine: &er)
        guard s == .success else { failed("GENI", "power", s) { $0.kv("at", hex: at) }; return nil }
        let version = GENI.version(wrapper: &wrap)
        var loaded = GENI.loaded(&regs)
        if loaded == 0xff {
            guard let image = firmware.image("qcom/glymur/qupv3fw.elf") ?? firmware.image("qupv3fw.elf") else {
                failed("GENI", "firmware", .notReady) { $0.kv("at", hex: at) }; return nil
            }
            let l = GENI.load(image, proto, into: &regs, wrapper: &wrap, gpi: proto == .i2c && t.has(n, "dmas"))
            guard l == .success else { failed("GENI", "load", l) { $0.kv("at", hex: at) }; return nil }
            requireReset()
            loaded = GENI.loaded(&regs)
        }
        let dmaOnly = GENI.fifoDisabled(&regs), proto2 = loaded
        guard loaded == proto.rawValue else {
            failed("GENI", "protocol", .unsupported) { $0.kv("at", hex: at); $0.kv("loaded", Int(proto2)) }; return nil
        }
        guard let clocks = GENIClockTable.glymur(gcc: &gcc, engine: at) else {
            failed("GENI", "clock", .unsupported) { $0.kv("at", hex: at) }; return nil
        }
        report("GENI") { w in
            w.kv("at", hex: at); w.kv("version", hex: UInt64(version)); w.kv("proto", Int(proto2))
            w.text(dmaOnly ? " gpi" : " fifo")
            w.text(" khz=")
            var i = 0
            while i < (clocks.selectable ? 8 : 1) { if i > 0 { w.byte(44) }; w.decimal(UInt64(clocks.rate(i) / 1000)); i += 1 }
        }
        return BringUpEngine(regs: regs, wrapper: w, version: version, clocks: clocks, needsDMA: dmaOnly)
    }

    func i2c(_ n: Int) -> CoreI2C? {
        var i = 0
        while let b = d.pointee.shared.buses.at(i) { if b.state.pointee.node == n { return b }; i += 1 }
        guard let e = engine(n, .i2c) else { return nil }
        let t = tree, hz = t.cell(n, "clock-frequency") ?? 100_000
        let made: CoreI2C.Engine
        if e.needsDMA {
            guard let g = t.reference(n, "dmas"), let index = t.cell(n, "dmas", 2), index < 256, let gpi = registers(g) else {
                failed("GENI", "gpi", .unsupported); return nil
            }
            let mask = t.cell(g, "dma-channel-mask") ?? 0xf
            var chosen: GENIGPII2C<BringUpRegisters, CoreDMA, BringUpDriverClock>?
            var used: UInt32 = 0, last = DriverStatus.exhausted, step = 0, raw: UInt32 = 0
            let rings = dma(g), payload = dma(e.wrapper)
            while chosen == nil, let k = GPIEngine<BringUpRegisters, CoreDMA, BringUpDriverClock>.firstInstance(mask: mask, skipping: used) {
                used |= 1 << UInt32(k)
                guard var b = GENIGPII2C(regs: e.regs, gpi: gpi, dma: rings, payload: payload, clock: clock, instance: k,
                                         engine: UInt8(index), clocks: e.clocks, hertz: hz) else { last = .invalidArgument; break }
                last = b.start()
                step = Int(b.gpi.step.rawValue); raw = b.gpi.lastError
                if last == .success { chosen = b; break }
                _ = b.destroy()
                if last != .busy { break }
            }
            guard let chosen else {
                let st = step, r = raw
                failed("GENI", "gpi", last) { $0.kv("gpi", st); $0.kv("raw", hex: UInt64(r)) }
                return nil
            }
            made = .dma(chosen)
        } else {
            guard let b = GENII2C(regs: e.regs, clock: clock, version: e.version, clocks: e.clocks, hertz: hz) else {
                failed("GENI", "timing", .unsupported); return nil
            }
            made = .fifo(b)
        }
        guard let st = place(CoreI2C.State(node: n, engine: made)) else { return nil }
        let bus = CoreI2C(state: st)
        d.pointee.shared.buses.append(bus)
        _ = keep("i2c", st, stop: { CoreI2C(state: $0.assumingMemoryBound(to: CoreI2C.State.self)).stop() })
        return bus
    }

    func consoleInput() -> UnsafeMutablePointer<BringUpConsoleInput>? {
        if let c = d.pointee.shared.typing { return c }
        let c = place(BringUpConsoleInput(text: bytes(128)))
        d.pointee.shared.typing = c
        return c
    }

    /// Handles one signal from any keyboard. Escape ends the run.
    func typed(_ k: InputKeystroke) {
        if let sh = d.pointee.shared.shell { shellKey(sh, k); return }
        if core.host.plan.resident { return }
        guard let c = consoleInput() else { return }
        switch k.key {
        case .character:
            if c.pointee.count < c.pointee.text.count { c.pointee.text[c.pointee.count] = k.character; c.pointee.count += 1 }
            if let s = core.host.screen {
                var s = s
                var ch = k.character
                withUnsafeBytes(of: &ch) { s.write($0, s.accent) }
                core.host.screen = s
            }
        case .backspace: if c.pointee.count > 0 { c.pointee.count -= 1 }
        case .enter: flushTyped()
        case .escape: flushTyped(); d.pointee.finished = true
        default:
            report("KEY") { w in w.kv("usage", hex: UInt64(k.usage)); w.kv("mods", hex: UInt64(k.modifiers.bits)) }
        }
    }

    func flushTyped() {
        guard let c = d.pointee.shared.typing, c.pointee.count > 0 else { return }
        let text = Bytes.frozen(c.pointee.text, c.pointee.count)
        if let s = core.host.screen { var s = s; s.newline(); core.host.screen = s }
        report("TYPED") { $0.kv("text", bytes: text) }
        c.pointee.count = 0
    }

    func key(_ s: InputSignal) {
        guard let c = consoleInput() else { return }
        if let k = c.pointee.keys.feed(s, now: now() / 1000) { typed(k) }
    }

    func startInput() -> Bool {
        let m = machine
        guard m.inputs.count > 0, let gpio = pins() else { return failed("INPUT", "find", .unsupported) }
        guard let typing = consoleInput() else { return false }
        _ = keep("typing", typing, poll: { c in
            guard let me = BringUpDrivers.current else { return }
            let t = c.assumingMemoryBound(to: BringUpConsoleInput.self)
            if let k = t.pointee.keys.poll(now: me.now() / 1000) { me.typed(k) }
        }, stop: { _ in BringUpDrivers.current?.flushTyped(); return true })
        var up = 0, i = 0
        while let input = m.inputs.at(i) {
            i += 1
            guard let n = node(input.device), let b = node(input.i2c.bus), let bus = i2c(b) else { continue }
            let res = resources(n)
            guard var dev = withArena({ CoreHID(input, bus: bus, gpio: gpio, resources: res, clock: clock, arena: &$0) }) else {
                failed("INPUT", "setup", .unsupported); continue
            }
            let s = dev.start(), x = dev
            report("INPUT") { w in
                w.kv("kind", x.kind.label); w.kv("addr", hex: UInt64(x.address)); w.kv("status", s.label)
                if let h = x.hid { w.kv("id", hex: UInt64(h.vendor) << 16 | UInt64(h.product)); w.kv("layout", h.layoutBytes) }
                guard s == .success else { w.kv("step", Int(x.step.rawValue)); bus.describe(&w); return }
                if let l = x.layout { w.kv("fields", l.fields.count) }
                if x.multitouch { w.kv("contacts", x.maximumContacts) }
                if x.surface.maxX > 0 { w.text(" size="); w.signed(Int64(x.surface.maxX)); w.byte(120); w.signed(Int64(x.surface.maxY)) }
                if !x.resetConfirmed { w.text(" quiet-reset") }
            }
            guard s == .success, let kept = place(BringUpInputDevice(bus: bus, device: dev,
                                                                     pointer: InputPointer(dev.surface, clickpad: dev.clickpad)))
            else { continue }
            up += 1
            _ = keep("input", kept, poll: { BringUpDrivers.current?.pollInput($0.assumingMemoryBound(to: BringUpInputDevice.self)) },
                     stop: { c in
                let p = c.assumingMemoryBound(to: BringUpInputDevice.self)
                let x = p.pointee.device
                BringUpDrivers.current?.report("INPUT") { w in
                    w.kv("kind", x.kind.label); w.kv("reports", Int(x.reports)); w.kv("errors", Int(x.errors))
                }
                p.pointee.device.stop()
                return true
            })
        }
        return up > 0
    }

    func pollInput(_ p: UnsafeMutablePointer<BringUpInputDevice>) {
        let ms = now() / 1000, kind = p.pointee.device.kind
        var budget = 64
        while budget > 0, let s = p.pointee.device.next() {
            budget -= 1
            switch kind {
            case .touchpad, .mouse:
                if core.host.plan.resident { continue }
                p.pointee.pointer.feed(s, now: ms)
                while let o = p.pointee.pointer.next() { pointed(p, o, ms) }
            case .touchscreen:
                if core.host.plan.resident { continue }
                if case .contact(let id, let x, let y, let down) = s, id == 0 {
                    if down != p.pointee.down || ms - p.pointee.reported > 250 {
                        p.pointee.down = down; p.pointee.reported = ms
                        report("TOUCH") { w in w.text(down ? " down" : " up"); w.kv("x", Int(x)); w.kv("y", Int(y)) }
                    }
                }
            default: key(s)
            }
        }
    }

    func pointed(_ p: UnsafeMutablePointer<BringUpInputDevice>, _ s: InputSignal, _ ms: UInt64) {
        switch s {
        case .motion(let dx, let dy):
            p.pointee.x &+= dx; p.pointee.y &+= dy
            guard ms - p.pointee.reported > 250 else { return }
            p.pointee.reported = ms
            let x = p.pointee.x, y = p.pointee.y
            report("POINTER") { w in w.text(" x="); w.signed(Int64(x)); w.text(" y="); w.signed(Int64(y)) }
        case .scroll(let dx, let dy):
            report("POINTER") { w in w.text(" scroll="); w.signed(Int64(dx)); w.byte(44); w.signed(Int64(dy)) }
        case .key(let u, let down):
            report("POINTER") { w in w.kv("button", Int(u & 0xffff)); w.text(down ? " down" : " up") }
        default: break
        }
    }

    func startEC() -> Bool {
        let m = machine
        guard m.profile.embeddedControllerBus != 0, let b = node(m.embeddedController.bus) else {
            return failed("EC", "find", .unsupported)
        }
        guard let bus = i2c(b) else { return false }
        var ec = EmbeddedControllerYoga(bus: bus, clock: clock, address: m.embeddedController.address)
        let s = ec.start()
        guard s == .success else {
            let c = ec.lastCommand
            return failed("EC", "start", s) { $0.kv("command", hex: UInt64(c)); bus.describe(&$0) }
        }
        var temps = InlineArray<6, Int>(repeating: -1)
        var i = 0
        while i < 6 { if let k = EmbeddedControllerSensor(rawValue: UInt8(i)), let v = ec.temperature(k) { temps[i] = v }; i += 1 }
        let fan = ec.fanRPM(), light = ec.keyboardBacklight(), lock = ec.functionLock()
        let seen = temps
        report("EC") { w in
            w.text(" temps=")
            var i = 0
            while i < 6 { if i > 0 { w.byte(44) }; w.signed(Int64(seen[i])); i += 1 }
            if let fan { w.kv("rpm", fan) }
            if let light { w.kv("backlight", Int(light)) }
            if let lock { w.kv("fnlock", lock ? 1 : 0) }
        }
        guard let kept = place(BringUpEC(ec: ec)) else { return false }
        return keep("ec", kept, poll: { c in
            let e = c.assumingMemoryBound(to: BringUpEC.self)
            guard let me = BringUpDrivers.current else { return }
            let now = me.now()
            guard now >= e.pointee.next else { return }
            e.pointee.next = now + 250_000
            switch e.pointee.ec.nextEvent() {
            case .none: break
            case .hotKey(let k): me.report("EC") { $0.kv("hotkey", hex: UInt64(k)) }
            case .unknown(let k): me.report("EC") { $0.kv("event", hex: UInt64(k)) }
            default: break
            }
        })
    }
}
