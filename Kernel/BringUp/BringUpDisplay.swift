import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreDisplay = EDPDisplayController<BringUpRegisters, CoreResources, CoreDMA, BringUpDriverClock>

struct BringUpDisplay {
    var screen: CoreDisplay
    var original: ScanoutSurface?
    var fence: UInt64 = 0
    var cold = false

    mutating func show(_ s: ScanoutSurface) -> DriverStatus {
        fence += 1
        let f = fence
        var e = screen.engine
        let r = withUnsafePointer(to: ScanoutLayer(s)) { e.commit(UnsafeBufferPointer(start: $0, count: 1), fence: f) }
        screen.engine = e
        return r == .success ? screen.engine.waitForFlip(microseconds: 200_000) : r
    }
}

extension BringUpDrivers {
    /// The DPU port wired to an output controller.
    func displayPort(of output: Int) -> Int? {
        let t = tree
        guard let ports = t.child(output, "ports") else { return nil }
        var found: Int?
        t.forEachChild(ports) { p in
            guard t.cell(p, "reg") == 0, let e = t.child(p, "endpoint"), let far = t.reference(e, "remote-endpoint"),
                  let port = t.parent(far), let n = t.cell(port, "reg") else { return }
            found = Int(n)
        }
        return found
    }

    func describe(_ s: CoreDisplay) {
        report("EDP") { w in
            s.trace.write(&w)
            if let x = s.description {
                w.kv("vendor", hex: UInt64(x.vendor)); w.kv("product", hex: UInt64(x.product))
                w.text(" model="); w.name(x.model.isEmpty ? x.name : x.model)
                if x.peakNits > 0 { w.kv("nits", Int(x.peakNits)) }
            }
            w.kv("dpcd", hex: UInt64(s.dp.caps.revision))
            if let l = s.dp.link { w.kv("rate", Int(l.rate)); w.kv("lanes", Int(l.lanes)) }
            w.kv("hpd", s.hpdSeen ? 1 : 0)
            w.kv("light", Int(s.backlight.kind.rawValue)); w.kv("level", Int(s.backlight.level)); w.kv("max", Int(s.backlight.maximum))
            if let t = s.timing { w.kv("mhz", Int(t.milliHertz)) }
        }
        line { s.engine.write(&$0) }
    }

    func startDisplay(cold: Bool) -> Bool {
        let m = machine, t = tree
        guard let dpu = node(m.display.controller), t.isCompatible(dpu, "qcom,glymur-dpu"), let mdss = t.parent(dpu),
              let out = node(m.display.output), t.isCompatible(out, "qcom,glymur-dp"),
              let phyNode = t.reference(out, "phys"), t.isCompatible(phyNode, "qcom,glymur-dp-phy"),
              let panel = node(m.display.panel) else { return failed("EDP", "find", .unsupported) }
        let fb = core.host.record.framebuffer
        // Reading an unclocked display block can hang the bus.
        guard cold || fb != nil else { return failed("EDP", "inherited", .notReady) }
        guard let mdp = registers(dpu, named: "mdp"), let vbif = registers(dpu, named: "vbif"),
              let a = registers(out, 0), let b = registers(out, 1), let c = registers(out, 2), let e = registers(out, 3),
              let p0 = registers(phyNode, 0), let p1 = registers(phyNode, 1), let p2 = registers(phyNode, 2),
              let p3 = registers(phyNode, 3) else { return failed("EDP", "map") }
        if cold {
            requireReset()
            vote(mdss)
            assignClocks(out)
        }
        guard let phy = EDPPHY(common: p0, tx0: p1, tx1: p2, pll: p3, resources: resources(phyNode), clock: clock),
              let dp = CoreDisplay.Link(ahb: a, aux: b, link: c, stream: e, phy: phy, resources: resources(out), clock: clock),
              let engine = CoreDisplay.Engine(mdp: mdp, vbif: vbif, resources: resources(dpu), dma: .direct(BringUpDeviceDMA()), clock: clock,
                                              interface: displayPort(of: out) ?? 5) else { return failed("EDP", "layout", .invalidArgument) }
        let samsung = Bytes.hasPrefix(t.string(panel, "compatible") ?? Bytes.empty, "samsung,atna")
        let pr = resources(panel), sr = resources(mdss)
        guard let made = withArena({ CoreDisplay(engine: engine, dp: dp, panel: pr, subsystem: sr, clock: clock,
                                                 arena: &$0, boardSamsung: samsung) }),
              let s = place(BringUpDisplay(screen: made)) else { return failed("EDP", "memory", .exhausted) }

        var inherited: ScanoutSurface?
        if let fb {
            inherited = ScanoutSurface(DMABuffer(cpu: BringUp.area(fb.range), physical: fb.range.base),
                                       fb.format == .bgrx8888 ? .xrgb8888 : .xbgr8888, fb.width, fb.height,
                                       stride: fb.strideInPixels * 4)
        }
        let adopted = fb == nil ? .notReady : s.pointee.screen.adopt()
        describe(s.pointee.screen)
        if adopted == .success {
            // Only trust the inherited buffer when the pipe scans it out.
            if let i = inherited, UInt64(s.pointee.screen.engine.path.address) == i.buffer.device { s.pointee.original = i }
            _ = measureVblank(s)
        }

        if cold {
            guard let i = inherited else { return failed("EDP", "framebuffer", .unsupported) }
            s.pointee.screen.fallback = s.pointee.screen.timing
            let r = s.pointee.screen.start(surface: i)
            describe(s.pointee.screen)
            guard r == .success else { return false }
            s.pointee.cold = true
            guard measureVblank(s) else { return false }
        } else {
            guard adopted == .success else { return false }
            if wants("flip"), let i = s.pointee.original { tryFlip(s, i) }
        }
        if wants("dim") {
            let level = s.pointee.screen.backlight.level
            if level > 0 {
                let r = s.pointee.screen.backlight.set(max(1, level / 2))
                let now = s.pointee.screen.backlight.level
                delay(ms: 500)
                let back = s.pointee.screen.backlight.set(level)
                report("BACKLIGHT") { w in w.kv("from", Int(level)); w.kv("to", Int(now)); w.kv("status", r.label); w.kv("back", back.label) }
            } else { failed("BACKLIGHT", "level", .unsupported) }
        }
        d.pointee.shared.display = s
        return keep("display", s, stop: { c in
            let s = c.assumingMemoryBound(to: BringUpDisplay.self)
            BringUpDrivers.current?.d.pointee.shared.display = nil
            if !s.pointee.cold { s.pointee.screen.dp.close() }
            return true
        })
    }

    func measureVblank(_ s: UnsafeMutablePointer<BringUpDisplay>) -> Bool {
        let began = now()
        guard s.pointee.screen.engine.waitForVblank() else {
            let span = now() - began
            return failed("VBLANK", "wait", .timedOut) { $0.kv("us", span) }
        }
        var frames = 0
        let t0 = now()
        while frames < 6 && s.pointee.screen.engine.waitForVblank() { frames += 1 }
        let span = now() - t0, n = frames
        report("VBLANK") { w in w.kv("frames", n); w.kv("us", span) }
        return n == 6
    }

    /// Shows a copy of the console from new memory, then goes back.
    func tryFlip(_ s: UnsafeMutablePointer<BringUpDisplay>, _ original: ScanoutSurface) {
        guard let copy = s.pointee.screen.engine.dma.allocate(bytes: original.buffer.cpu.count) else {
            failed("FLIP", "memory", .exhausted); return
        }
        _ = Bytes.move(Bytes.frozen(original.buffer.cpu), into: copy.cpu)
        var other = original
        other.buffer = copy
        let there = s.pointee.show(other)
        var back = DriverStatus.success
        if there == .success || there == .timedOut {
            delay(ms: 300)
            back = s.pointee.show(original)
        }
        if there != .timedOut && back == .success { s.pointee.screen.engine.dma.free(copy) } else { requireReset() }
        report("FLIP") { w in w.kv("to", hex: copy.device); w.kv("status", there.label); w.kv("back", back.label) }
    }
}
