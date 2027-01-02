/// Brightness control through DPCD registers.
public struct EDPBacklight<A: DisplayPortAux>: BacklightDriver {
    public enum Kind: UInt8 {
        case none
        /// VESA level in 0x722.
        case vesa
        /// VESA level on a Samsung AMOLED, which may report a zero bit count.
        case samsung
        /// VESA luminance in 0x734.
        case luminance
        /// Vendor luminance in 0x354, used when VESA control is absent.
        case vendorNits
    }

    public var aux: A
    public private(set) var kind = Kind.none
    public private(set) var maximum: UInt32 = 0
    public private(set) var level: UInt32 = 0
    public private(set) var isOn = false
    var wide = false, auxEnable = false, auxSet = false
    var bitCount: UInt8 = 0

    public init(_ aux: A) { self.aux = aux }

    /// Discovers the interface without changing the panel. `nits` caps
    /// luminance-based control and normally comes from the EDID.
    public mutating func probe(samsung: Bool = false, nits: UInt16 = 0) -> DriverStatus {
        self = EDPBacklight(aux)
        var c = DisplayPortBytes()
        let s = aux.dpcdRead(0x700, 4, &c)
        guard s == .success else { return s }
        let top = UInt32(nits > 0 ? min(nits, 4000) : 400)
        let mode = aux.dpcdByte(0x721) ?? 0
        auxEnable = c[1] & 4 != 0
        auxSet = c[2] & 2 != 0
        wide = c[2] & 4 != 0
        let canNits = c[0] >= 5 && c[3] & 0x10 != 0
        var d = DisplayPortBytes()
        if c[1] & 1 != 0 && canNits && (!auxSet || mode & 0x80 != 0) {
            kind = .luminance; maximum = top
            if mode & 0x80 != 0 && aux.dpcdRead(0x734, 3, &d) == .success { level = UInt32(d.low) / 1000; isOn = true }
        } else if c[1] & 1 != 0 && auxSet {
            let r = aux.dpcdRead(0x724, 3, &d)
            guard r == .success else { return r }
            let now = d[0] & 0x1f, low = d[1] & 0x1f, high = d[2] & 0x1f
            var bits = now
            if low <= high && high > 0 {
                if now < low { bits = low; bitCount = low } else if now > high { bits = high }
            }
            if bits == 0 || bits > 16 { bits = wide ? (samsung ? 11 : 16) : 8 }
            if !wide { bits = min(bits, 8) }
            kind = samsung ? .samsung : .vesa
            maximum = (1 << UInt32(bits)) - 1
            if mode & 3 == 2 && aux.dpcdRead(0x722, 2, &d) == .success {
                level = wide ? UInt32(d[0]) << 8 | UInt32(d[1]) : UInt32(d[0]); isOn = true
            }
        } else if aux.dpcdRead(0x340, 5, &d) == .success && d[0] >= 1 && d[0] != 0xff && d[1] & 0x10 != 0 && d[2] & 1 != 0 {
            kind = .vendorNits; maximum = top
            var v = DisplayPortBytes()
            if d[4] & 0x10 != 0 && aux.dpcdRead(0x354, 2, &v) == .success { level = UInt32(v.low); isOn = true }
        } else { return .unsupported }
        if isOn && auxEnable && kind != .vendorNits && (aux.dpcdByte(0x720) ?? 0) & 1 == 0 { isOn = false }
        level = min(level, maximum)
        return .success
    }

    mutating func send(_ v: UInt32) -> DriverStatus {
        switch kind {
        case .none: return .unsupported
        case .luminance: return aux.dpcdWrite(0x734, 3, DisplayPortBytes(UInt64(v) * 1000))
        case .vendorNits: return aux.dpcdWrite(0x354, 4, DisplayPortBytes(UInt64(v)))
        case .vesa, .samsung:
            return aux.dpcdWrite(0x722, 2, DisplayPortBytes(wide ? UInt64(v >> 8 | (v & 0xff) << 8) : UInt64(v)))
        }
    }

    public mutating func enable(_ v: UInt32) -> DriverStatus {
        guard kind != .none else { return .unsupported }
        let v = min(v, maximum)
        var s: DriverStatus
        if kind == .vendorNits {
            s = send(v)
            if s == .success { s = aux.dpcdModify(0x344, clear: 0, set: 0x10) }
        } else {
            // A zero bit count confuses Samsung panels.
            if bitCount > 0 { _ = aux.dpcdSet(0x724, bitCount) }
            s = aux.dpcdSet(0x721, (auxSet ? 2 : 0) | (kind == .luminance ? 0x80 : 0))
            if s == .success { s = send(v) }
            if s == .success && auxEnable { s = aux.dpcdModify(0x720, clear: 0, set: 1) }
        }
        if s == .success { level = v; isOn = true }
        return s
    }

    public mutating func disable() -> DriverStatus {
        guard kind != .none else { return .unsupported }
        let s = auxEnable && kind != .vendorNits ? aux.dpcdModify(0x720, clear: 1, set: 0) : send(0)
        if s == .success { isOn = false }
        return s
    }

    /// Zero turns the light off.
    public mutating func set(_ v: UInt32) -> DriverStatus {
        guard kind != .none else { return .unsupported }
        if v == 0 { let s = disable(); if s == .success { level = 0 }; return s }
        guard isOn else { return enable(v) }
        let v = min(v, maximum)
        let s = send(v)
        if s == .success { level = v }
        return s
    }
}

/// Power sequencing delays in milliseconds.
public struct EDPPanelTiming {
    public var offTime: UInt32 = 500
    public var hpdWait: UInt32 = 200
    public var enableDelay: UInt32 = 200
    public var disableDelay: UInt32 = 50
    public var unprepareDelay: UInt32 = 0
    /// The enable pin may rise only once per power cycle.
    public var cycleAfterDisable = false
    public var samsung = false

    public init() {}
    public static var samsungAMOLED: EDPPanelTiming {
        var t = EDPPanelTiming()
        t.enableDelay = 400; t.disableDelay = 20; t.unprepareDelay = 150
        t.cycleAfterDisable = true; t.samsung = true
        return t
    }

    /// Picks sequencing from the EDID identity, using the board description
    /// only when there is no EDID.
    public static func choose(_ d: DisplayDescription?, boardSamsung: Bool) -> EDPPanelTiming {
        guard let d else { return boardSamsung ? .samsungAMOLED : EDPPanelTiming() }
        // "SDC" with an ATNA part number is the Samsung AMOLED family.
        if d.vendor == 0x4c83 && (d.model.hasPrefix("ATNA") || d.name.hasPrefix("ATNA")) { return .samsungAMOLED }
        return EDPPanelTiming()
    }
}

/// An eDP panel's supply ("power") and emission or backlight pin ("enable").
public struct EDPPanel<P: DeviceResources, C: DriverClock> {
    public var resources: P
    var clock: C
    public var timing: EDPPanelTiming
    public private(set) var powered = false
    public private(set) var lit = false
    public private(set) var needsCycle = false
    var onAt: UInt64?, offAt: UInt64?, darkAt: UInt64?

    public init(resources: P, clock: C, timing: EDPPanelTiming = EDPPanelTiming()) {
        self.resources = resources; self.clock = clock; self.timing = timing
    }

    mutating func hold(_ since: UInt64?, _ ms: UInt32) {
        guard let since, ms > 0 else { return }
        let perMs = max(1, clock.ticksPerSecond / 1000)
        let gone = (clock.now() &- since) / perMs
        if gone < UInt64(ms) { clock.delay(microseconds: (UInt64(ms) - gone) * 1000) }
    }

    /// Records that firmware left the panel running.
    public mutating func adopt() { powered = true; lit = true; needsCycle = false }

    public mutating func powerOn() -> DriverStatus {
        if powered { return .success }
        hold(offAt, timing.offTime)
        _ = resources.selectPins("default")
        _ = resources.setPin("enable", active: false)
        let s = resources.setSupply("power", on: true)
        guard s == .success else { return s }
        powered = true; needsCycle = false
        onAt = clock.now()
        return .success
    }

    /// Lets the panel emit. Call once video is flowing.
    public mutating func enable() -> DriverStatus {
        guard powered, !needsCycle else { return .notReady }
        if lit { return .success }
        hold(onAt, timing.enableDelay)
        let s = resources.setPin("enable", active: true)
        guard s == .success || (s == .unsupported && !timing.samsung) else { return s }
        lit = true
        return .success
    }

    public mutating func disable() {
        guard lit else { return }
        _ = resources.setPin("enable", active: false)
        lit = false
        darkAt = clock.now()
        needsCycle = timing.cycleAfterDisable
        clock.delay(microseconds: UInt64(timing.disableDelay) * 1000)
    }

    public mutating func powerOff() -> DriverStatus {
        guard powered else { return .success }
        disable()
        hold(darkAt, timing.unprepareDelay)
        let s = resources.setSupply("power", on: false)
        guard s == .success else { return s }
        powered = false; needsCycle = false
        offAt = clock.now(); onAt = nil; darkAt = nil
        return .success
    }
}
