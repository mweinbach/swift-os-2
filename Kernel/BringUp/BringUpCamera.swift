import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreCameraPMIC = PM8010<CoreI2C>

/// What the blocks of the camera subsystem share.
struct BringUpCameraBoard {
    let camera: UnsafeMutablePointer<CoreClocks.Block>
    let global: UnsafeMutablePointer<CoreClocks.Block>
    let power: UnsafeMutablePointer<CoreRPMh>
    let pins: UnsafeMutablePointer<TLMM<BringUpRegisters>>
    var pmic: CoreCameraPMIC?
    var low: UInt32 = 0, high: UInt32 = 0
    var held: UInt8 = 0
    var tracing = false

    func mark(_ what: StaticString, _ name: UnsafeRawBufferPointer, _ v: UInt64 = 0) {
        guard tracing, let k = BringUpDrivers.current else { return }
        k.report("CAMERA") { w in w.text(" "); w.text(what); w.byte(32); w.sanitized(name); if v != 0 { w.kv("v", hex: v) } }
        k.pushTrace()
    }
}

/// Resources of one camera block, for boards whose device tree does not
/// describe the camera.
struct CoreCameraResources: DeviceResources {
    enum Role { case capture, phy, cci, sensor }
    let board: UnsafeMutablePointer<BringUpCameraBoard>
    let role: Role
    var block = CamSSGlymur.pattern(0)!

    func isNamed(_ n: StaticString, _ m: StaticString) -> Bool { Bytes.equal(Bytes.view(n), m) }

    func find(_ n: UnsafeRawBufferPointer) -> (UnsafeMutablePointer<CoreClocks.Block>, UInt32)? {
        let c = board.pointee.camera
        switch role {
        case .capture:
            guard let k = CamSSGlymur.clock(named: n) else { return nil }
            return (k.global ? board.pointee.global : c, k.id)
        case .phy:
            if Bytes.equal(n, "core") { return (c, block.clock0) }
            if Bytes.equal(n, "timer") { return (c, block.clock1) }
            return Bytes.equal(n, "ahb") ? (c, block.clock2) : nil
        case .cci:
            if Bytes.equal(n, "ahb") { return (c, block.clock0) }
            return Bytes.equal(n, "cci") ? (c, block.clock1) : nil
        case .sensor: return n.count == 0 ? (c, CamSSYogaCamera.clockID) : nil
        }
    }

    func setClock(named n: UnsafeRawBufferPointer, on: Bool) -> DriverStatus {
        guard let (c, id) = find(n) else { return .unsupported }
        if on { board.pointee.mark("clock", n) }
        return on ? c.pointee.enable(clock: id) : c.pointee.disable(clock: id)
    }

    func setClockRate(_ n: StaticString, hertz: UInt64) -> UInt64? {
        guard let (c, id) = find(Bytes.view(n)) else { return nil }
        board.pointee.mark("rate", Bytes.view(n), hertz)
        // The PHY shares its source with the decoder, which may need more.
        if role == .phy && isNamed(n, "core"), c.pointee.users(id) == 0, let now = c.pointee.rate(clock: id), now >= hertz { return now }
        return c.pointee.setRate(clock: id, hertz: hertz)
    }

    func setReset(_ n: StaticString, asserted: Bool) -> DriverStatus { .unsupported }
    func setSupplyVoltage(_ n: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus { .unsupported }

    func setPowerDomain(_ n: StaticString, on: Bool) -> DriverStatus {
        // The rails behind the whole subsystem are held by its owner.
        if isNamed(n, "mmcx") || isNamed(n, "mx") { return .success }
        guard let id = n.utf8CodeUnitCount == 0 ? CamSSGlymur.topDomain : CamSSGlymur.domain(Bytes.view(n)) else { return .unsupported }
        if on { board.pointee.mark("power", Bytes.view(n)) }
        return board.pointee.camera.pointee.setPowered(domain: id, on)
    }

    func setSupply(_ n: StaticString, on: Bool) -> DriverStatus {
        if role == .phy {
            let low = isNamed(n, "vdda-0p9")
            guard low || isNamed(n, "vdda-1p2") else { return .unsupported }
            let bit: UInt8 = low ? 1 : 2
            guard (board.pointee.held & bit != 0) != on else { return .success }
            let s = board.pointee.power.pointee.setEnabled(regulator: low ? board.pointee.low : board.pointee.high, on)
            if s == .success || !on { board.pointee.held ^= bit }
            return s
        }
        guard role == .sensor, let (ldo, uv) = CamSSYogaCamera.supply(Bytes.view(n)), var p = board.pointee.pmic else { return .unsupported }
        var s = on ? p.setVoltage(regulator: UInt32(ldo), minimumMicrovolts: uv, maximumMicrovolts: uv) : .success
        if s == .success { s = p.setEnabled(regulator: UInt32(ldo), on) }
        board.pointee.pmic = p
        return s
    }

    func setPin(_ n: StaticString, active: Bool) -> DriverStatus {
        guard role == .sensor else { return .unsupported }
        if isNamed(n, "reset") { return board.pointee.pins.pointee.drive(line: CamSSYogaCamera.resetPin, high: !active) }
        if isNamed(n, "privacy") { return board.pointee.pins.pointee.drive(line: CamSSYogaCamera.indicatorPin, high: active) }
        return .unsupported
    }
    func pin(_ n: StaticString) -> Bool? { nil }

    func mux(_ pin: UInt32, _ f: StaticString, _ bias: GlymurPinBias, _ ma: UInt8) -> DriverStatus {
        guard let i = GlymurPins.function(pin: pin, named: f) else { return .invalidArgument }
        return board.pointee.pins.pointee.apply(pin: pin, function: i, bias: bias, milliamps: ma, input: true)
    }

    func selectPins(_ state: StaticString) -> DriverStatus {
        let awake = isNamed(state, "default")
        switch role {
        case .cci:
            guard let sda = CamSSGlymur.cciPin(controller: CamSSYogaCamera.cci, master: CamSSYogaCamera.cciMaster) else { return .unsupported }
            let s = mux(sda, "asc_cci", awake ? .up : .down, 2)
            return s == .success ? mux(sda + 1, "asc_cci", awake ? .up : .down, 2) : s
        case .sensor:
            let s = board.pointee.pins.pointee.apply(pin: CamSSYogaCamera.resetPin, function: 0, bias: GlymurPinBias.none, milliamps: 2)
            return s == .success ? mux(CamSSYogaCamera.clockPin, "cam_asc_mclk4", GlymurPinBias.none, 4) : s
        default: return .unsupported
        }
    }
}

typealias CoreCapture = CamSSCapture<BringUpRegisters, CoreCameraResources, BringUpDriverClock, CoreDMA>
typealias CoreISP = ISPCamera<CoreCapture, CoreDMA>
typealias CoreCCI = CCIMaster<BringUpRegisters, CoreCameraResources, BringUpDriverClock>
typealias CoreSensor = CameraSensor<CoreCCI, CoreCameraResources, BringUpDriverClock>

extension BringUpDrivers {
    /// A regulator of the main PMICs by its `regulator-name`.
    func regulator(_ name: StaticString) -> UInt32? {
        let t = tree
        guard let h = hub() else { return nil }
        var i = 0
        while i < t.count {
            if let n = t.string(i, "regulator-name"), Bytes.equal(n, name), let g = t.parent(i),
               let c = t.string(g, "compatible"), let id = t.string(g, "qcom,pmic-id") {
                return h.pointee.platform.rpmh?.pointee.addRegulator(compatible: c, pmic: id, node: t.name(i),
                                                                     limits: t.resourceLimits(i), mode: t.cell(i, "regulator-initial-mode"))
            }
            i += 1
        }
        return nil
    }

    func capture(_ i: Int, _ source: CamSSSource<BringUpRegisters, CoreCameraResources, BringUpDriverClock>, _ b: UnsafeMutablePointer<BringUpCameraBoard>, _ mem: CoreDMA) -> CoreCapture? {
        guard let p = CamSSGlymur.path(i), let csid = registers(p.csid), let vfe = registers(p.vfe), let w = registers(p.wrapper) else { return nil }
        var c = CoreCapture(path: p, csid: csid, vfe: vfe, wrapper: w, source: source,
                            resources: CoreCameraResources(board: b, role: .capture), clock: clock, dma: mem)
        c?.interconnect = CamSSInterconnect(b.pointee.power, ahb: UInt32(GlymurBusPath.config.rawValue),
                                            hf: UInt32(GlymurBusPath.camera.rawValue), sf: UInt32(GlymurBusPath.cameraControl.rawValue))
        if d.pointee.tracing { c?.progress = { s, v in BringUpDrivers.current?.mark("CAMERA", s >= 0x80 ? "touch" : "step", UInt64(s) << 32 | v) } }
        c?.holdAddress = wants("camhold")
        return c
    }

    func startCamera() -> Bool {
        let t = tree
        // The GPU's SMMU carries the same name and comes first in the tree.
        var found = t.find("qcom,glymur-smmu-500")
        while let m = found, t.isCompatible(m, "qcom,adreno-smmu") { found = t.find("qcom,glymur-smmu-500", after: m) }
        guard let mmu = found, let cam = clockBlock(.camcc),
              let gcc = hub()?.pointee.platform.clocks.block(.gcc), let power = rpmh(), let pins = pins(),
              let gen = CamSSGlymur.pattern(0), let tpg = registers(gen.range),
              let b = place(BringUpCameraBoard(camera: cam, global: gcc, power: power, pins: pins.p)) else {
            return failed("CAMERA", "find", .unsupported)
        }
        let sid = SMMUv2Stream.encode(id: CamSSGlymur.dma.streamID, mask: CamSSGlymur.streamMask)
        let mem = streamDMA(mmu, sid, coherent: false, budget: 64 << 20, mappings: 32)
        guard case .stream = mem else { return failed("CAMERA", "iommu", .unsupported) }
        b.pointee.tracing = d.pointee.tracing
        let path = wants("camlite") ? 2 : 0
        guard let c = capture(path, .pattern(regs: tpg, id: gen.id, .colorBars), b, mem) else { return failed("CAMERA", "setup", .invalidArgument) }
        let ok = shoot(CamSSPatternSensor(width: 1280, height: 720), c, mem, frames: 5, auto: false)
        guard wants("sensor") else { return ok }
        return shootSensor(path, b, mem) && ok
    }

    func shootSensor(_ path: Int, _ b: UnsafeMutablePointer<BringUpCameraBoard>, _ mem: CoreDMA) -> Bool {
        let t = tree
        typealias Y = CamSSYogaCamera
        guard t.isCompatible(0, "lenovo,yoga-slim7x-gen11") || t.isCompatible(0, "lenovo,yoga-slim7x-gen11-kalambo"),
              let model = Y.model, let pb = CamSSGlymur.phy(port: Y.port), let cb = CamSSGlymur.cci(Y.cci),
              let pr = registers(pb.range), let cr = registers(cb.range) else { return failed("SENSOR", "find", .unsupported) }
        let pins = b.pointee.pins, power = b.pointee.power
        _ = pins.pointee.apply(pin: Y.privacyPin, function: 0, input: true)
        if pins.pointee.read(line: Y.privacyPin) == false { return failed("SENSOR", "shutter", .denied) }

        var at: Int?, n = -1
        while at == nil, let e = t.find("qcom,geni-i2c", after: n) { n = e; if t.range(e)?.base == Y.pmicBus { at = e } }
        guard let at, let bus = i2c(at) else { return failed("SENSOR", "i2c", .unsupported) }
        // The boost rail that feeds the camera PMIC is missing from the tree.
        // Both feeds are shared, so RPMh keeps them on after release.
        guard let low = regulator("vreg_l1f_e1"), let high = regulator("vreg_l4f_e1"), let feed = regulator("vreg_s7f_e0"),
              let boost = power.pointee.addRegulator(compatible: Bytes.view("qcom,pmh0101-rpmh-regulators"), pmic: Bytes.view("B_E0"),
                                                     node: Bytes.view("bob1"), limits: RegulatorLimits(minimum: 3_384_000, maximum: 3_512_000), mode: 2)
        else { return failed("SENSOR", "rails", .unsupported) }
        b.pointee.low = low; b.pointee.high = high
        var s = power.pointee.setEnabled(regulator: boost, true)
        guard s == .success else { return failed("SENSOR", "boost", s) }
        defer { _ = power.pointee.setEnabled(regulator: boost, false) }
        s = power.pointee.setEnabled(regulator: feed, true)
        guard s == .success else { return failed("SENSOR", "feed", s) }
        defer { _ = power.pointee.setEnabled(regulator: feed, false) }
        s = pins.pointee.apply(pin: Y.pmicResetPin, function: 0, bias: GlymurPinBias.none, milliamps: 2, output: true)
        guard s == .success else { return failed("SENSOR", "pmic-reset", s) }
        defer { _ = pins.pointee.drive(line: Y.pmicResetPin, high: false) }
        delay(ms: 5)
        var pmic = CoreCameraPMIC(bus: bus, address: Y.pmicAddress)
        s = pmic.probe()
        let id = pmic.identity
        report("SENSOR") { w in w.kv("pmic", s.label); w.kv("id", hex: UInt64(id)); if s != .success { bus.describe(&w) } }
        guard s == .success else { return false }
        b.pointee.pmic = pmic

        guard var cci = CoreCCI(regs: cr, resources: CoreCameraResources(board: b, role: .cci, block: cb), clock: clock, master: Y.cciMaster)
        else { return false }
        s = cci.start()
        let first = cci
        line { first.describe(&$0) }
        guard s == .success else { return false }
        defer { cci.stop() }
        guard var sensor = CoreSensor(model: model, bus: SensorBus(bus: cci, address: Y.address),
                                      resources: CoreCameraResources(board: b, role: .sensor), clock: clock) else { return false }
        s = sensor.powerOn()
        let probed = sensor
        line { probed.describe(&$0) }
        if s != .success { line { probed.bus.bus.describe(&$0) }; return false }
        defer { sensor.powerOff() }
        if wants("sensorbars") { _ = sensor.setTestPattern(true) }
        guard let phy = CamSSPhy(regs: pr, resources: CoreCameraResources(board: b, role: .phy, block: pb), clock: clock, id: pb.id,
                                 lanes: CamSSLanes(count: Y.lanes)),
              let c = capture(path, .phy(phy, linkHertz: Y.linkHertz), b, mem) else { return failed("SENSOR", "setup", .invalidArgument) }
        return shoot(sensor, c, mem, frames: 20, auto: true)
    }

    /// Captures a few frames and reports their levels. No image is kept.
    func shoot<S: ImageSensor>(_ sensor: S, _ c: CoreCapture, _ mem: CoreDMA, frames: Int, auto: Bool) -> Bool {
        let w: UInt32 = 640, h: UInt32 = 360
        guard let l = ImageLayout(.nv12, w, h), let a = BringUpDMA().allocate(bytes: l.bytes, alignment: 4096, below: .max),
              let b = BringUpDMA().allocate(bytes: l.bytes, alignment: 4096, below: .max) else { return failed("CAMERA", "memory", .exhausted) }
        defer { BringUpDMA().free(a); BringUpDMA().free(b) }
        let pool = table(DMABuffer.self, 2)
        guard pool.count == 2 else { return false }
        pool.initializeElement(at: 0, to: a); pool.initializeElement(at: 1, to: b)
        guard let isp = withArena({ CoreISP(capture: c, dma: mem, arena: &$0, maxWidth: 2048) }),
              var cam = CameraPipeline(sensor: sensor, isp: isp, buffers: UnsafeBufferPointer(pool)) else { return failed("CAMERA", "isp", .invalidArgument) }
        cam.autoControl = auto
        var s = cam.configure(width: w, height: h, framesPerSecond: 30)
        if s == .success { s = cam.start() }
        var got = 0, last = ImageStatistics(luma: 0), lo = 255, hi = 0
        let began = now()
        if s == .success {
            _ = wait(ms: 5000) {
                cam.isp.poll()
                guard let (f, buf) = cam.acquire() else { return false }
                got += 1; last = f.statistics
                lo = 255; hi = 0
                var x = 0
                while x < Int(w) {
                    let v = Int(buf.cpu[Int(l.stride) * Int(h / 2) + x])
                    lo = min(lo, v); hi = max(hi, v); x += 8
                }
                _ = cam.release(f.slot)
                return got >= frames
            }
            if got < frames { s = cam.isp.status == .success ? .timedOut : cam.isp.status }
        }
        let took = (now() - began) / 1000
        let live = cam.isp.capture
        line { live.describe(&$0) }
        if case .phy(let p, _) = live.source, s != .success {
            report("CAMERA") { w in w.kv("phy", hex: UInt64(p.version)); w.kv("err", hex: UInt64(p.lastError)) }
        }
        let st = last, n = got, mn = lo, mx = hi
        report("CAMERA") { w in
            w.kv("status", s.label); w.kv("frames", n); w.kv("ms", took)
            w.kv("luma", Int(st.luma)); w.kv("r", Int(st.red)); w.kv("g", Int(st.green)); w.kv("b", Int(st.blue))
            w.kv("min", mn); w.kv("max", mx)
        }
        _ = cam.stop()
        cam.isp.release()
        d.pointee.shared.iommus?.pointee.collect()
        return s == .success
    }
}
