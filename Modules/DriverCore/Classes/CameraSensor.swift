/// A sequence of sensor register writes.
public struct CameraScript {
    var custom = UnsafeBufferPointer<SensorRegister>(start: nil, count: 0)
    var start = 0, length = 0

    public init() {}
    public init(_ table: UnsafeBufferPointer<SensorRegister>) { custom = table }
    init(_ range: Range<Int>) { start = range.lowerBound; length = range.count }

    public var count: Int { custom.count + length }

    // Built-in words: operation, 16-bit address, 8-bit operand.
    static let fill: UInt32 = 1 << 24, delay: UInt32 = 2 << 24, setBits: UInt32 = 3 << 24, clearBits: UInt32 = 4 << 24

    func run<B: I2CController, C: DriverClock>(_ bus: inout SensorBus<B>, _ clock: inout C, failed: inout UInt32) -> DriverStatus {
        var i = 0
        while i < custom.count {
            let s = bus.write(custom[i])
            if s != .success { failed = UInt32(custom[i].address); return s }
            i += 1
        }
        i = start
        while i < start + length {
            let w = CameraSensorTables.bank[i], a = UInt16(truncatingIfNeeded: w >> 8), v = UInt8(truncatingIfNeeded: w)
            var s = DriverStatus.success
            i += 1
            switch w & 0xff00_0000 {
            case Self.fill:
                guard i < start + length else { return .invalidArgument }
                s = bus.fill(a, count: Int(CameraSensorTables.bank[i]), with: v); i += 1
            case Self.delay: clock.delay(microseconds: UInt64(w & 0xff_ffff))
            case Self.setBits, Self.clearBits:
                guard let old = bus.read(a) else { failed = UInt32(a); return .fault }
                let new = w & 0xff00_0000 == Self.setBits ? UInt8(old) | v : UInt8(old) & ~v
                s = bus.write(SensorRegister(a, UInt16(new)))
            default: s = bus.write(SensorRegister(a, UInt16(v)))
            }
            if s != .success { failed = UInt32(a); return s }
        }
        return .success
    }
}

/// A big-endian control field: the register holds `value << shift`.
public struct CameraField {
    public var address: UInt16, width: UInt8, shift: UInt8
    public init(_ address: UInt16, width: UInt8, shift: UInt8 = 0) { self.address = address; self.width = width; self.shift = shift }
    var isValid: Bool { width >= 1 && width <= 4 && shift < 16 }
    func write<B: I2CController>(_ v: UInt32, _ bus: inout SensorBus<B>) -> DriverStatus {
        bus.write(address, v << UInt32(shift), width: Int(width))
    }
}

/// Linear gain: register code `unity` is 1x.
public struct CameraGain {
    public var field: CameraField
    public var unity: UInt32, maximum: UInt32
    public init(_ field: CameraField, unity: UInt32, maximum: UInt32) { self.field = field; self.unity = unity; self.maximum = maximum }
    var isValid: Bool { field.isValid && unity > 0 && unity <= 1 << 16 && maximum >= unity && maximum <= unity * 256 }
    /// In `SensorExposure` units.
    public var limit: UInt32 { isValid ? maximum * 256 / unity : 256 }
}

public struct CameraSensorMode {
    public var mode: SensorMode
    public var script: CameraScript
    /// The sensor counts `1 << unitShift` register units per line.
    public var unitShift: UInt8
    public init(_ mode: SensorMode, _ script: CameraScript, unitShift: UInt8 = 0) {
        self.mode = mode; self.script = script; self.unitShift = unitShift
    }
}

/// Everything `CameraSensor` needs to drive one sensor model.
public struct CameraSensorModel {
    public var name: StaticString
    public var idRegister: UInt16, idWidth: UInt8, id: UInt32
    public var order: BayerOrder
    public var clockHertz: UInt64
    public var stream: CameraField
    public var streamOn: UInt32 = 1, streamOff: UInt32 = 0
    public var exposure: CameraField
    public var minExposure: UInt32 = 4
    public var frameLength: CameraField?
    public var gain: CameraGain
    /// Used beyond the analog limit when present.
    public var digitalGain: CameraGain?
    public var setup = CameraScript()
    public var patternOn = CameraScript(), patternOff = CameraScript()
    public var resetHold: UInt64 = 2000, resetRelease: UInt64 = 6000
    var modes = UnsafeBufferPointer<CameraSensorMode>(start: nil, count: 0)
    var builtIn: CameraSensorTables.Set?

    public init(name: StaticString, idRegister: UInt16, idWidth: UInt8, id: UInt32, order: BayerOrder, clockHertz: UInt64,
                stream: CameraField, exposure: CameraField, frameLength: CameraField? = nil, gain: CameraGain,
                modes: UnsafeBufferPointer<CameraSensorMode>) {
        self.name = name; self.idRegister = idRegister; self.idWidth = idWidth; self.id = id; self.order = order
        self.clockHertz = clockHertz; self.stream = stream; self.exposure = exposure; self.frameLength = frameLength
        self.gain = gain; self.modes = modes
    }

    public func mode(_ i: Int) -> CameraSensorMode? {
        guard i >= 0 else { return nil }
        if let b = builtIn { return CameraSensorTables.mode(b, i) }
        return i < modes.count ? modes[i] : nil
    }

    var maxGain: UInt32 {
        guard let d = digitalGain else { return gain.limit }
        return UInt32(min(UInt64(gain.limit) * UInt64(d.limit) / 256, 1 << 20))
    }

    var isValid: Bool {
        guard clockHertz < 1 << 40, idWidth >= 1, idWidth <= 4, stream.isValid, exposure.isValid, frameLength?.isValid ?? true, gain.isValid,
              digitalGain?.isValid ?? true, minExposure >= 1, resetHold <= 1_000_000, resetRelease <= 1_000_000, mode(0) != nil else { return false }
        var i = 0
        while let m = mode(i) {
            guard i < 64, m.mode.isValid, m.unitShift <= 4, m.mode.maxExposure >= minExposure,
                  ImageFormat.packedBayer(order, bits: m.mode.bits).isValid else { return false }
            i += 1
        }
        return true
    }
}

public enum CameraSensorStep: UInt8 { case off, power, identify, ready, configure, exposure, stream }

/// Table-driven image sensor on an I2C bus. Resources: the first clock,
/// supplies "dovdd", "avdd", "dvdd", and the optional "reset" pin and
/// "privacy" indicator pin.
public struct CameraSensor<B: I2CController, Res: DeviceResources, C: DriverClock>: ImageSensor {
    public var bus: SensorBus<B>
    public var resources: Res
    var clock: C
    public let model: CameraSensorModel
    public private(set) var step = CameraSensorStep.off
    public private(set) var status = DriverStatus.success
    /// The identifier read, or the register whose access failed.
    public private(set) var lastError: UInt32 = 0
    public private(set) var powered = false
    public private(set) var streaming = false
    public private(set) var current: CameraSensorMode?
    public private(set) var exposure: SensorExposure?
    var pattern = false
    var rails = 0

    public init?(model: CameraSensorModel, bus: SensorBus<B>, resources: Res, clock: C) {
        guard model.isValid else { return nil }
        self.model = model; self.bus = bus; self.resources = resources; self.clock = clock
    }

    public var order: BayerOrder { model.order }
    public var maxGain: UInt32 { model.maxGain }
    public func mode(_ i: Int) -> SensorMode? { model.mode(i)?.mode }

    mutating func fail(_ s: DriverStatus, _ raw: UInt32) -> DriverStatus { status = s; lastError = raw; return s }
    mutating func abort(_ s: DriverStatus, _ raw: UInt32) -> DriverStatus { _ = fail(s, raw); powerOff(); return s }
    mutating func done() -> DriverStatus { status = .success; step = .ready; return .success }

    static func rail(_ i: Int) -> StaticString { i == 0 ? "dovdd" : i == 1 ? "avdd" : "dvdd" }

    /// Powers the sensor and checks its identifier.
    public mutating func powerOn() -> DriverStatus {
        guard !powered else { return .success }
        step = .power
        var s = resources.selectPins("default")
        if s != .success && s != .unsupported { return fail(s, 0) }
        if let hz = resources.setClockRate("", hertz: model.clockHertz), hz < model.clockHertz - model.clockHertz / 100 || hz > model.clockHertz + model.clockHertz / 100 {
            return fail(.unsupported, UInt32(truncatingIfNeeded: hz))
        }
        s = resources.setClock("", on: true)
        guard s == .success else { return fail(s, 0) }
        powered = true
        s = resources.setPin("reset", active: true)
        if s != .success && s != .unsupported { return abort(s, 0) }
        clock.delay(microseconds: model.resetHold)
        while rails < 3 {
            s = resources.setSupply(Self.rail(rails), on: true)
            if s != .success { return abort(s, UInt32(rails)) }
            rails += 1
        }
        _ = resources.setPin("reset", active: false)
        clock.delay(microseconds: model.resetRelease)
        step = .identify
        guard let id = bus.read(model.idRegister, width: Int(model.idWidth)) else { return abort(.fault, UInt32(model.idRegister)) }
        guard id == model.id else { return abort(.unsupported, id) }
        return done()
    }

    public mutating func powerOff() {
        guard powered else { return }
        if streaming { _ = setStreaming(false) }
        _ = resources.setPin("reset", active: true)
        while rails > 0 { rails -= 1; _ = resources.setSupply(Self.rail(rails), on: false) }
        _ = resources.setClock("", on: false)
        powered = false; streaming = false; current = nil
        if status == .success { step = .off }
    }

    mutating func run(_ script: CameraScript) -> DriverStatus {
        var at: UInt32 = 0
        let s = script.run(&bus, &clock, failed: &at)
        return s == .success ? s : fail(s, at)
    }

    mutating func put(_ f: CameraField, _ v: UInt32) -> DriverStatus {
        let s = f.write(v, &bus)
        return s == .success ? s : fail(s, UInt32(f.address))
    }

    public mutating func configure(_ mode: SensorMode) -> DriverStatus {
        guard !streaming else { return .busy }
        var i = 0, pick: CameraSensorMode?
        while pick == nil, let m = model.mode(i) { if m.mode == mode { pick = m }; i += 1 }
        guard let m = pick else { return .unsupported }
        var s = powerOn()
        guard s == .success else { return s }
        current = nil; step = .configure
        s = run(model.setup)
        if s == .success { s = run(m.script) }
        if s == .success, let f = model.frameLength { s = put(f, mode.frameLength << UInt32(m.unitShift)) }
        if s == .success && pattern { s = run(model.patternOn) }
        guard s == .success else { return s }
        current = m
        return done()
    }

    public mutating func setStreaming(_ on: Bool) -> DriverStatus {
        guard current != nil else { return on ? .notReady : .success }
        guard on != streaming else { return .success }
        step = .stream
        let s = put(model.stream, on ? model.streamOn : model.streamOff)
        if !on || s == .success { streaming = on; _ = resources.setPin("privacy", active: on) }
        return s == .success ? done() : s
    }

    public mutating func setExposure(_ e: SensorExposure) -> DriverStatus {
        guard let m = current else { return .notReady }
        guard e.lines > 0, e.gain >= 256 else { return .invalidArgument }
        step = .exposure
        let lines = min(max(e.lines, model.minExposure), m.mode.maxExposure), gain = min(e.gain, maxGain)
        var s = put(model.exposure, lines << UInt32(m.unitShift))
        let g = model.gain, code = min(UInt32(UInt64(gain) * UInt64(g.unity) / 256), g.maximum)
        if s == .success { s = put(g.field, code) }
        if s == .success, let d = model.digitalGain {
            // Digital gain covers what the analog stage could not reach.
            let rest = UInt64(gain) * UInt64(g.unity) * UInt64(d.unity) / (UInt64(code) * 256)
            s = put(d.field, code < g.maximum ? d.unity : min(max(UInt32(clamping: rest), d.unity), d.maximum))
        }
        guard s == .success else { return s }
        exposure = SensorExposure(lines: lines, gain: gain)
        return done()
    }

    /// Switches the sensor's own color bar output.
    public mutating func setTestPattern(_ on: Bool) -> DriverStatus {
        guard model.patternOn.count > 0 else { return .unsupported }
        if current != nil {
            let s = run(on ? model.patternOn : model.patternOff)
            guard s == .success else { return s }
        }
        pattern = on
        return .success
    }

    public func describe(_ w: inout TextWriter) {
        w.text(model.name); w.kv("step", UInt64(step.rawValue)); w.kv("status", status.label); w.kv("error", hex: UInt64(lastError))
        if let m = current { w.kv("width", UInt64(m.mode.width)); w.kv("height", UInt64(m.mode.height)) }
        if let e = exposure { w.kv("lines", UInt64(e.lines)); w.kv("gain", UInt64(e.gain)) }
    }
}
