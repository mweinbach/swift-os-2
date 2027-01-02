/// The built-in eDP screen: DPU scanout, DisplayPort link, panel power, and
/// backlight behind one DisplayController and ScanoutEngine.
public struct EDPDisplayController<R: RegisterAccess, P: DeviceResources, D: DeviceDMA, C: DriverClock>: DisplayController, ScanoutEngine {
    public typealias Engine = DPUEngine<R, P, D, C>
    public typealias Link = DisplayPortController<R, P, C>
    public enum State: UInt8 { case off, adopted, probed, running }

    /// Arena bytes the constructor takes.
    public static var storageBytes: Int { 1024 }

    public var engine: Engine
    public var dp: Link
    public var panel: EDPPanel<P, C>
    public var backlight: EDPBacklight<DisplayPortAuxEngine<R, C>>
    /// Resources of the enclosing display subsystem.
    public var subsystem: P
    public private(set) var state = State.off
    public private(set) var trace = EDPTrace()
    public private(set) var description: DisplayDescription?
    public private(set) var modes: FixedList<VideoTiming>
    /// The surface `start` allocated.
    public private(set) var framebuffer: ScanoutSurface?
    public private(set) var hpdSeen = false
    public private(set) var linkLost = false
    public private(set) var brightness: UInt8 = 80
    /// Deepest color to send. The EDID may lower it.
    public var maxBitsPerColor: UInt8 = 10
    /// Used when the panel returns no EDID.
    public var fallback: VideoTiming?
    let boardSamsung: Bool
    let edid: UnsafeMutableRawBufferPointer
    let table: UnsafeMutableBufferPointer<VideoTiming>
    var held = false

    /// `boardSamsung` says the board description names a Samsung AMOLED; it
    /// matters only when the EDID cannot be read.
    public init?(engine: Engine, dp: Link, panel: P, subsystem: P, clock: C, arena: inout StorageArena, boardSamsung: Bool = false) {
        edid = arena.bytes(512)
        table = arena.table(VideoTiming.self, 8)
        let list = arena.table(VideoTiming.self, 8)
        guard edid.count == 512, table.count == 8, list.count == 8 else { return nil }
        modes = FixedList(list)
        self.engine = engine; self.dp = dp; self.subsystem = subsystem; self.boardSamsung = boardSamsung
        self.panel = EDPPanel(resources: panel, clock: clock, timing: .choose(nil, boardSamsung: boardSamsung))
        backlight = EDPBacklight(dp.aux)
    }

    public var timing: VideoTiming? { engine.timing }

    mutating func identify() {
        description = nil
        if let n = dp.readEDID(into: edid) { description = DisplayDescription(edid: Bytes.frozen(edid, n), storage: table) }
        panel.timing = .choose(description, boardSamsung: boardSamsung)
        backlight = EDPBacklight(dp.aux)
        var nits: UInt16 = 0
        if let d = description { nits = d.sustainedNits > 0 ? d.sustainedNits : d.peakNits }
        _ = backlight.probe(samsung: panel.timing.samsung, nits: nits)
    }

    mutating func offer(_ t: VideoTiming) {
        guard Engine.supports(t), dp.supports(t) else { return }
        var i = 0
        while let m = modes.at(i) { if m.mode == t.mode { return }; i += 1 }
        _ = modes.append(t)
    }

    // MARK: Firmware handoff

    /// Takes over the running screen. The scanout path is only read. When
    /// AUX is unavailable the screen still works, without backlight control,
    /// and `trace` says why.
    public mutating func adopt() -> DriverStatus {
        guard state == .off else { return .busy }
        trace = EDPTrace()
        guard engine.adopt() == .success else { trace = engine.trace; return trace.status }
        panel.adopt()
        state = .adopted
        modes.removeAll()
        trace.at("adopted")
        if dp.adopt() == .success {
            hpdSeen = dp.aux.isConnected()
            identify()
            // The EDID timing closest to the measured refresh replaces it.
            let now = Int64(engine.timing?.milliHertz ?? 0)
            var i = 0, gap = Int64.max
            while let t = description?.timings.at(i) {
                let g = abs(Int64(t.milliHertz) - now)
                if UInt32(t.width) == engine.path.width && UInt32(t.height) == engine.path.height && g < gap {
                    gap = g; modes.removeAll(); modes.append(t)
                }
                i += 1
            }
            if backlight.maximum > 0 && backlight.level > 0 {
                // Inverse of the quadratic curve in set(percent:).
                let scaled = UInt64(backlight.level) * 10_000 / UInt64(backlight.maximum)
                var p: UInt64 = 1
                while p < 100 && (p + 1) * (p + 1) <= scaled { p += 1 }
                brightness = UInt8(p)
            }
        } else { trace = dp.trace }
        if let t = modes.at(0) { engine.timing = t } else if let t = engine.timing { _ = modes.append(t) }
        return .success
    }

    // MARK: Cold start

    mutating func hold() -> Bool {
        if held { return true }
        trace.at("subsystem-power")
        guard trace.check(subsystem.setPowerDomain("", on: true)) else { return false }
        held = true
        guard engine.powerUp() == .success else { trace = engine.trace; release(); return false }
        return true
    }

    mutating func release() {
        dp.close()
        _ = panel.powerOff()
        engine.powerDown()
        if held { _ = subsystem.setPowerDomain("", on: false); held = false }
        state = .off
    }

    /// Powers the panel and reads its capabilities and modes.
    public mutating func probe() -> DriverStatus {
        if state == .probed { return .success }
        guard state == .off else { return .busy }
        trace = EDPTrace()
        guard hold() else { return trace.status }
        // The controller comes up first so it can see hot-plug rise.
        guard dp.open() == .success else { trace = dp.trace; release(); return trace.status }
        trace.at("panel-power")
        guard trace.check(panel.powerOn()) else { release(); return trace.status }
        // Some boards leave hot-plug unwired, so AUX has the last word.
        hpdSeen = dp.aux.waitForConnection(microseconds: UInt64(panel.timing.hpdWait) * 1000)
        _ = dp.aux.takeEvents()
        guard dp.probe() == .success else {
            trace = dp.trace
            if !hpdSeen { trace.at("panel-hpd") }
            release()
            return trace.status
        }
        identify()
        modes.removeAll()
        var i = 0
        while let t = description?.timings.at(i) { offer(t); i += 1 }
        if modes.count == 0, let t = fallback { offer(t) }
        state = .probed
        trace.at("modes")
        guard modes.count > 0 else {
            let s = trace.fail(description == nil ? .fault : .unsupported, dp.aux.lastError)
            release()
            return s
        }
        trace.at("probed")
        return .success
    }

    /// Lights the panel from cold in `t`, or the preferred mode. Without a
    /// `surface`, a black framebuffer is allocated and kept in `framebuffer`.
    public mutating func start(_ t: VideoTiming? = nil, surface: ScanoutSurface? = nil) -> DriverStatus {
        if state == .adopted {
            let s = shutdown()
            guard s == .success else { return s }
        }
        var s = probe()
        guard s == .success else { return s }
        guard let t = t ?? modes.at(0), Engine.supports(t) else { trace.at("mode"); release(); return trace.fail(.unsupported) }
        var screen = surface
        if screen == nil {
            trace.at("framebuffer")
            let stride = (UInt32(t.width) * 4 + 63) & ~63
            guard let b = engine.dma.allocate(bytes: Int(stride) * Int(t.height)) else { release(); return trace.fail(.exhausted) }
            screen = ScanoutSurface(b, .xrgb8888, UInt32(t.width), UInt32(t.height), stride: stride)
            framebuffer = screen
            if screen == nil { engine.dma.free(b) }
        }
        guard let screen else { release(); return trace.fail(.invalidArgument) }
        s = light(t, screen)
        if s != .success { teardown() }
        return s
    }

    mutating func light(_ t: VideoTiming, _ screen: ScanoutSurface) -> DriverStatus {
        let bpc = min(maxBitsPerColor, description?.bitsPerColor ?? 8)
        guard dp.train(t, bpc: bpc) == .success else { trace = dp.trace; return trace.status }
        guard engine.prepare(t) == .success else { trace = engine.trace; return trace.status }
        trace.at("first-frame")
        let layer = ScanoutLayer(screen)
        var e = engine
        let s = withUnsafePointer(to: layer) { e.commit(UnsafeBufferPointer(start: $0, count: 1), fence: 0) }
        engine = e
        guard trace.check(s) else { return s }
        guard dp.startStream(t) == .success else { trace = dp.trace; return trace.status }
        _ = engine.start()
        guard engine.waitForFlip(microseconds: 200_000) == .success else { trace = engine.trace; return trace.status }
        trace.at("panel-enable")
        guard trace.check(panel.enable()) else { return trace.status }
        if backlight.kind != .none {
            trace.at("backlight")
            guard trace.check(backlight.set(percent: brightness), dp.aux.lastError) else { return trace.status }
        }
        _ = dp.aux.takeEvents()
        linkLost = false
        state = .running
        trace.at("running")
        return .success
    }

    mutating func teardown() {
        if panel.lit && backlight.isOn { _ = backlight.disable() }
        panel.disable()
        dp.idleStream()
        _ = engine.disable()
        dp.stop()
        if let f = framebuffer { engine.dma.free(f.buffer); framebuffer = nil }
        release()
    }

    /// Turns the screen fully off. An adopted screen is first claimed, and
    /// left alone if the resources to control it are missing.
    public mutating func shutdown() -> DriverStatus {
        if state == .off { return .success }
        if state == .adopted {
            trace = EDPTrace(); trace.at("claim")
            guard trace.check(panel.resources.setSupply("power", on: true)) else { return trace.status }
            if panel.timing.samsung {
                guard trace.check(panel.resources.setPin("enable", active: true)) else {
                    _ = panel.resources.setSupply("power", on: false)
                    return trace.status
                }
            }
            guard hold() else { return trace.status }
        }
        teardown()
        trace.at("off")
        return .success
    }

    // MARK: Scanout

    public mutating func poll() {
        engine.poll()
        guard state == .running || state == .adopted else { return }
        let e = dp.aux.takeEvents()
        if e & 0xa != 0 || (e & 4 != 0 && !dp.linkHealthy()) { linkLost = !dp.linkHealthy() }
    }

    public var layerLimit: Int { engine.layerLimit }
    public func supports(_ f: SurfaceFormat) -> Bool { engine.supports(f) }
    public mutating func enable(_ t: VideoTiming) -> DriverStatus {
        if state == .adopted { return engine.enable(t) }
        if state == .running { return engine.timing == t ? .success : .busy }
        return start(t)
    }
    public mutating func disable() -> DriverStatus { shutdown() }
    public mutating func check(_ layers: UnsafeBufferPointer<ScanoutLayer>) -> DriverStatus { engine.check(layers) }
    public mutating func commit(_ layers: UnsafeBufferPointer<ScanoutLayer>, fence f: UInt64) -> DriverStatus {
        engine.commit(layers, fence: f)
    }
    public mutating func presented() -> UInt64 { engine.presented() }

    /// Pushes CPU drawing in `framebuffer` to the screen.
    public mutating func refresh() {
        if let f = framebuffer { engine.dma.syncForDevice(f.buffer) }
    }

    // MARK: DisplayController

    public var outputCount: Int { 1 }

    public mutating func isConnected(output: Int) -> Bool {
        guard output == 0 else { return false }
        if state == .off { return probe() == .success }
        return true
    }

    public mutating func mode(output: Int, index: Int) -> DisplayOutputMode? {
        isConnected(output: output) ? modes.at(index)?.mode : nil
    }

    public mutating func setMode(output: Int, _ m: DisplayOutputMode) -> DriverStatus {
        guard output == 0 else { return .invalidArgument }
        guard isConnected(output: output) else { return trace.status }
        var i = 0
        while let t = modes.at(i) {
            if t.mode == m {
                if (state == .running || state == .adopted) && engine.timing == t { return .success }
                let s = state == .running ? shutdown() : .success
                return s == .success ? start(t) : s
            }
            i += 1
        }
        return .unsupported
    }

    public mutating func setBacklight(output: Int, percent: UInt8) -> DriverStatus {
        guard output == 0 else { return .invalidArgument }
        let p = min(percent, 100)
        switch state {
        case .off, .probed:
            brightness = p
            return .success
        case .adopted, .running:
            let s = backlight.set(percent: p)
            if s == .success { brightness = p }
            return s
        }
    }

    public func write(_ w: inout TextWriter) {
        w.text("edp"); trace.write(&w)
        if let d = description {
            w.kv("vendor", hex: UInt64(d.vendor)); w.kv("product", hex: UInt64(d.product))
            w.text(" model="); w.name(d.model.isEmpty ? d.name : d.model)
        }
        w.kv("dpcd", hex: UInt64(dp.caps.revision))
        if let l = dp.link { w.kv("rate", UInt64(l.rate)); w.kv("lanes", UInt64(l.lanes)) }
        w.kv("bpp", UInt64(dp.bpp)); w.kv("modes", modes.count); w.kv("hpd", hpdSeen ? 1 : 0)
        w.kv("light", Int(backlight.kind.rawValue)); w.kv("level", UInt64(backlight.level)); w.kv("max", UInt64(backlight.maximum))
        if linkLost { w.text(" link-lost") }
        w.byte(10)
        engine.write(&w)
    }
}
