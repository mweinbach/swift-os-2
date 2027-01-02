public enum LPASSMacroStep: UInt8 { case off, pins, clocks, version, ready, configured, running }

enum LPASSMacro {
    static var hertz: UInt64 { 19_200_000 }

    static func rateCode(_ hz: UInt32) -> UInt32? {
        switch hz {
        case 8000: return 0
        case 16000: return 1
        case 32000: return 3
        case 48000: return 4
        case 96000: return 5
        case 192000: return 6
        default: return nil
        }
    }

    static func gainByte(_ db: Int) -> UInt32 { UInt32(UInt8(bitPattern: Int8(max(-84, min(40, db))))) }

    static func clockName(_ i: Int) -> StaticString {
        i == 0 ? "macro" : i == 1 ? "dcodec" : i == 2 ? "mclk" : "fsgen"
    }

    /// Switches clocks on in order and returns how many came up.
    static func clocksOn<P: DeviceResources>(_ r: inout P, _ n: Int, _ held: inout Int) -> DriverStatus {
        _ = r.setClockRate("mclk", hertz: hertz)
        while held < n {
            let s = r.setClock(clockName(held), on: true)
            if s != .success { clocksOff(&r, &held); return s }
            held += 1
        }
        return .success
    }

    static func clocksOff<P: DeviceResources>(_ r: inout P, _ held: inout Int) {
        while held > 0 { held -= 1; _ = r.setClock(clockName(held), on: false) }
    }
}

/// Voice-activation macro. It decimates up to four digital microphones and
/// generates the frame clock the other macros run on. As a clock
/// controller its only output is that frame clock ("fsgen").
public struct LPASSVAMacro<R: RegisterAccess, K: DriverClock, P: DeviceResources>: AudioCodec, ClockController {
    public static var arenaBytes: Int { 1024 }
    public static var defaultGain: Int { 16 }

    struct State {
        var registers: R
        var clock: K
        var resources: P
        var divider: UInt32
        var microphones: UInt32
        var available: Int
        var step = LPASSMacroStep.off
        var lastError: UInt32 = 0
        var version: UInt16 = 0
        var held = 0
        var users = 0
        var channels = 0
        var rate: UInt32 = 4
        var ceiling: Int
        var gain: Int
        var silent = false
        var muted = true
        var bias = false
    }

    let state: UnsafeMutablePointer<State>

    /// `microphones` lists the input wired to each channel, one nibble per
    /// channel starting at the low end.
    public init?(registers: R, clock: K, resources: P, microphoneRate: UInt32 = 4_800_000,
                 microphones: UInt32 = 0x3210, available: Int = 4, gain: Int = 16, arena: inout StorageArena) {
        guard registers.apertureByteCount >= 0x600, available >= 1, available <= 4 else { return nil }
        let d: UInt32
        switch microphoneRate {
        case 4_800_000: d = 0
        case 3_200_000: d = 1
        case 2_400_000: d = 2
        case 1_600_000: d = 3
        case 1_200_000: d = 4
        case 600_000: d = 5
        default: return nil
        }
        var i = 0
        while i < available { guard (microphones >> UInt32(i * 4)) & 0xf < 8 else { return nil }; i += 1 }
        let g = max(-40, min(40, gain))
        guard let s = arena.place(State(registers: registers, clock: clock, resources: resources, divider: d,
                                        microphones: microphones, available: available, ceiling: g, gain: g)) else { return nil }
        state = s
    }

    public var step: LPASSMacroStep { state.pointee.step }
    public var lastError: UInt32 { state.pointee.lastError }
    /// Codec generation as major << 8 | minor.
    public var version: UInt16 { state.pointee.version }
    public var gain: Int { state.pointee.gain }
    /// Decimators in use, for the DSP's channel mask.
    public var channelMask: UInt32 { (1 << UInt32(state.pointee.channels)) - 1 }

    func mod(_ o: UInt64, _ mask: UInt32, _ v: UInt32) { state.pointee.registers.modify32(o, clear: mask, set: v) }
    func path(_ i: Int) -> UInt64 { 0x400 + 0x80 * UInt64(i) }
    func mic(_ i: Int) -> Int { Int((state.pointee.microphones >> UInt32(i * 4)) & 0xf) }

    public func start() -> DriverStatus {
        if state.pointee.held > 0 { return .success }
        state.pointee.step = .pins
        var s = state.pointee.resources.selectPins("default")
        guard s == .success || s == .unsupported else { return s }
        state.pointee.step = .clocks
        var held = 0
        s = LPASSMacro.clocksOn(&state.pointee.resources, 3, &held)
        guard s == .success else { return s }
        state.pointee.held = held
        state.pointee.step = .version
        let major = state.pointee.registers.read32(0xc0) & 0xff
        let present = state.pointee.registers.read32(0xc4) & 0xff
        let minor = state.pointee.registers.read32(0xc8) & 0xff
        guard present & 8 != 0, major == 1 || major == 2 else {
            state.pointee.lastError = major << 16 | present << 8 | minor
            release(); return .unsupported
        }
        state.pointee.version = major == 1 ? 0x200 : UInt16(0x200 | minor >> 4)
        mod(0xd0, 0xee, 0xcc); mod(0xd4, 0xee, 0xcc); mod(0xd8, 0xee, 0xcc)
        mod(0x8, 3, 2); mod(0x8, 3, 3); mod(0x8, 3, 1)
        state.pointee.step = .ready
        return .success
    }

    func release() {
        var held = state.pointee.held
        LPASSMacro.clocksOff(&state.pointee.resources, &held)
        state.pointee.held = 0
    }

    public func stop() {
        guard state.pointee.held > 0 else { return }
        halt()
        if state.pointee.users > 0 { generator(false); state.pointee.users = 0 }
        mod(0x8, 1, 0)
        release()
        state.pointee.step = .off
    }

    // MARK: Frame clock

    func generator(_ on: Bool) {
        if on {
            mod(0x0, 1, 1); mod(0x4, 3, 3); mod(0x4, 3, 1); mod(0x80, 2, 2); mod(0x8, 1, 1)
        } else {
            mod(0x8, 1, 0); mod(0x0, 1, 0); mod(0x4, 1, 0); mod(0x80, 2, 0)
        }
    }

    public func enable(clock: UInt32) -> DriverStatus {
        guard state.pointee.held > 0 else { return .notReady }
        if state.pointee.users == 0 { generator(true) }
        state.pointee.users += 1
        return .success
    }

    public func disable(clock: UInt32) -> DriverStatus {
        guard state.pointee.users > 0 else { return .invalidArgument }
        state.pointee.users -= 1
        if state.pointee.users == 0 { generator(false) }
        return .success
    }

    public func rate(clock: UInt32) -> UInt64? { LPASSMacro.hertz }
    public func setRate(clock: UInt32, hertz: UInt64) -> UInt64? { hertz == LPASSMacro.hertz ? hertz : nil }

    // MARK: Capture

    var pairs: UInt32 {
        var m: UInt32 = 0, i = 0
        while i < state.pointee.channels { m |= 1 << UInt32(mic(i) / 2); i += 1 }
        return m
    }

    public func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus {
        guard capture else { return .unsupported }
        guard state.pointee.held > 0 else { return .notReady }
        guard state.pointee.step != .running else { return .busy }
        guard let code = LPASSMacro.rateCode(f.sampleRate), Int(f.channels) <= state.pointee.available else { return .unsupported }
        state.pointee.rate = code
        state.pointee.channels = Int(f.channels)
        state.pointee.muted = true
        var i = 0
        while i < 4 {
            let mux = 0x100 + 8 * UInt64(i)
            mod(mux, 0xf0, i < state.pointee.channels ? UInt32(mic(i) + 1) << 4 : 0)
            if i < state.pointee.channels {
                mod(mux + 4, 3, 0)
                mod(path(i), 0x1f, code | 0x10)
                mod(path(i) + 4, 0x86, 0x80)
            }
            i += 1
        }
        state.pointee.step = .configured
        return .success
    }

    func each(_ body: (UInt64) -> Void) {
        var i = 0
        while i < state.pointee.channels { body(path(i)); i += 1 }
    }

    func delay(_ us: UInt64) { state.pointee.clock.delay(microseconds: us) }

    func run() -> DriverStatus {
        let s = state.pointee.resources.setSupply("vdd-micb", on: true)
        // The microphone bias supply is optional.
        guard s == .success || s == .unsupported || s == .invalidArgument else { return s }
        state.pointee.bias = s == .success
        _ = enable(clock: 0)
        let m = pairs
        mod(0x94, 0x80, 0)
        var p = 0
        while p < 4 {
            if m & (1 << UInt32(p)) != 0 {
                mod(0x84 + 4 * UInt64(p), 0xe, state.pointee.divider << 1)
                mod(0x84 + 4 * UInt64(p), 1, 1)
            }
            p += 1
        }
        each { mod($0, 0x20, 0x20); mod($0 + 0x18, 1, 0) }
        delay(1000)
        // A new high-pass cutoff takes effect only when latched.
        each { mod($0 + 4, 0x60, 0x40); mod($0 + 0x18, 2, 2) }
        delay(1000)
        each { mod($0 + 0x18, 2, 0) }
        delay(1000)
        each { mod($0 + 0x18, 1, 1) }
        delay(6000)
        state.pointee.step = .running
        writeGain()
        return .success
    }

    func halt() {
        guard state.pointee.step == .running else { return }
        each { mod($0, 0x30, 0x10) }
        let m = pairs
        var p = 0
        while p < 4 { if m & (1 << UInt32(p)) != 0 { mod(0x84 + 4 * UInt64(p), 0xf, 0) }; p += 1 }
        _ = disable(clock: 0)
        if state.pointee.bias { _ = state.pointee.resources.setSupply("vdd-micb", on: false); state.pointee.bias = false }
        state.pointee.step = .configured
        state.pointee.muted = true
    }

    func writeGain() {
        guard state.pointee.step == .running else { return }
        let g = LPASSMacro.gainByte(state.pointee.gain)
        each { state.pointee.registers.write32(g, $0 + 0xc) }
    }

    func writeMute() {
        guard state.pointee.step == .running else { return }
        let off = state.pointee.muted || state.pointee.silent
        each { mod($0, 0x10, off ? 0x10 : 0) }
    }

    /// Microphones are clocked only while unmuted.
    public func setMuted(_ m: Bool, capture: Bool) -> DriverStatus {
        guard capture else { return .unsupported }
        if m { halt(); return .success }
        guard state.pointee.step == .configured || state.pointee.step == .running else { return .notReady }
        if state.pointee.step == .configured {
            let s = run()
            guard s == .success else { return s }
        }
        state.pointee.muted = false
        writeMute()
        return .success
    }

    public func setGain(percent: UInt8, capture: Bool) -> DriverStatus {
        guard capture else { return .unsupported }
        state.pointee.silent = percent == 0
        state.pointee.gain = state.pointee.ceiling - AudioGain.attenuation(percent: percent)
        writeGain(); writeMute()
        return .success
    }

    public func endpoint(_ i: Int) -> AudioEndpoint? {
        i == 0 ? AudioEndpoint(.microphone, capture: true, channels: UInt8(state.pointee.available),
                               connected: state.pointee.held > 0) : nil
    }
}

/// Speaker macro: two interpolators that turn PCM into the PDM streams the
/// amplifiers take. As a clock controller its only output feeds the
/// SoundWire controller ("iface").
public struct LPASSWSAMacro<R: RegisterAccess, P: DeviceResources>: AudioCodec, ClockController {
    public static var arenaBytes: Int { 1024 }
    /// Ceiling for speakers without active protection.
    public static var defaultGainLimit: Int { -3 }

    struct State {
        var registers: R
        var resources: P
        var step = LPASSMacroStep.off
        var lastError: UInt32 = 0
        var wide = true
        var held = 0
        var users = 0
        var channels = 0
        var limit: Int
        var gain: Int
        var silent = false
        var muted = true
    }

    let state: UnsafeMutablePointer<State>

    public init?(registers: R, resources: P, gainLimit: Int = -3, gain: Int = -3, arena: inout StorageArena) {
        let l = max(-84, min(40, gainLimit))
        guard registers.apertureByteCount >= 0x700,
              let s = arena.place(State(registers: registers, resources: resources, limit: l,
                                        gain: max(-84, min(l, gain)))) else { return nil }
        state = s
    }

    public var step: LPASSMacroStep { state.pointee.step }
    public var lastError: UInt32 { state.pointee.lastError }
    public var gain: Int { state.pointee.gain }
    public var gainLimit: Int { state.pointee.limit }

    func mod(_ o: UInt64, _ mask: UInt32, _ v: UInt32) { state.pointee.registers.modify32(o, clear: mask, set: v) }
    func path(_ i: Int) -> UInt64 { 0x400 + 0x80 * UInt64(i) }
    func boost(_ i: Int) -> UInt64 { 0x500 + 0x40 * UInt64(i) }

    /// `version` comes from the voice-activation macro.
    public func start(version: UInt16 = 0x205) -> DriverStatus {
        if state.pointee.held > 0 { return .success }
        state.pointee.step = .version
        guard version >> 8 == 2 || version >> 8 == 1 else { state.pointee.lastError = UInt32(version); return .unsupported }
        state.pointee.wide = version >= 0x205
        state.pointee.step = .clocks
        var held = 0
        let s = LPASSMacro.clocksOn(&state.pointee.resources, 4, &held)
        guard s == .success else { return s }
        state.pointee.held = held
        mod(0x8, 3, 2); mod(0x8, 3, 3); mod(0x8, 3, 1)
        mod(0x88, 1, 1); mod(0x0, 1, 1); mod(0x4, 1, 1)
        var i = 0
        while i < 2 {
            let comp = 0x580 + UInt64(i) * (state.pointee.wide ? 0x60 : 0x40)
            mod(path(i) + 8, 8, 8)
            mod(comp + 0xc, 0x80, 0); mod(comp + 0x1c, 1, 0)
            mod(boost(i) + 4, 0x7c, 0x44)
            i += 1
        }
        state.pointee.step = .ready
        return .success
    }

    public func stop() {
        guard state.pointee.held > 0 else { return }
        halt()
        state.pointee.users = 0
        mod(0x8, 1, 0); mod(0x4, 1, 0); mod(0x0, 1, 0)
        var held = state.pointee.held
        LPASSMacro.clocksOff(&state.pointee.resources, &held)
        state.pointee.held = 0
        state.pointee.step = .off
    }

    public func enable(clock: UInt32) -> DriverStatus {
        guard state.pointee.held > 0 else { return .notReady }
        mod(0x8, 1, 1)
        state.pointee.users += 1
        return .success
    }

    public func disable(clock: UInt32) -> DriverStatus {
        guard state.pointee.users > 0 else { return .invalidArgument }
        state.pointee.users -= 1
        if state.pointee.users == 0 { mod(0x8, 1, 0) }
        return .success
    }

    public func rate(clock: UInt32) -> UInt64? { LPASSMacro.hertz / 2 }
    public func setRate(clock: UInt32, hertz: UInt64) -> UInt64? { hertz == LPASSMacro.hertz / 2 ? hertz : nil }

    func each(_ body: (Int) -> Void) {
        var i = 0
        while i < state.pointee.channels { body(i); i += 1 }
    }

    /// Starts the interpolators muted, so the amplifiers see a live PDM
    /// stream before they power up.
    public func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus {
        guard !capture else { return .unsupported }
        guard state.pointee.held > 0 else { return .notReady }
        guard let code = LPASSMacro.rateCode(f.sampleRate), f.channels >= 1, f.channels <= 2 else { return .unsupported }
        if state.pointee.step == .running && !state.pointee.muted { return .busy }
        halt()
        state.pointee.channels = Int(f.channels)
        state.pointee.muted = true
        let mux: UInt32 = state.pointee.wide ? 0xff : 0x3f
        each { i in
            let p = path(i)
            mod(0x100 + 8 * UInt64(i), mux, UInt32(i + 1))
            mod(p, 0x1f, code | 0x10)
            mod(p, 0x20, 0x20)
            mod(p + 0x10, 3, 3)
            mod(p + 0x30, 0x3f, 0x11)
            mod(p + 4, 6, 4)
            mod(p + 0x4c, 1, 1)
            mod(p + 8, 1, 1)
            mod(boost(i), 0x10, 0x10)
            mod(p + 0x18, 0x10, 0)
        }
        state.pointee.step = .running
        writeGain()
        return .success
    }

    public func halt() {
        guard state.pointee.step == .running else { return }
        each { i in
            let p = path(i)
            mod(p, 0x10, 0x10)
            mod(boost(i), 0x10, 0)
            mod(p + 8, 1, 0)
            mod(p + 0x4c, 1, 0)
            mod(p + 4, 4, 0)
            mod(p + 0x30, 0x3f, 0)
            mod(p, 0x20, 0)
            mod(0x100 + 8 * UInt64(i), 0xff, 0)
        }
        state.pointee.step = .ready
        state.pointee.muted = true
    }

    func writeGain() {
        guard state.pointee.step == .running else { return }
        let g = LPASSMacro.gainByte(min(state.pointee.gain, state.pointee.limit))
        each { state.pointee.registers.write32(g, path($0) + 0x14) }
    }

    func writeMute() {
        guard state.pointee.step == .running else { return }
        let off = state.pointee.muted || state.pointee.silent
        each { mod(path($0), 0x10, off ? 0x10 : 0) }
    }

    public func setMuted(_ m: Bool, capture: Bool) -> DriverStatus {
        guard !capture else { return .unsupported }
        guard state.pointee.step == .running else { return m ? .success : .notReady }
        state.pointee.muted = m
        writeMute()
        return .success
    }

    public func setGain(percent: UInt8, capture: Bool) -> DriverStatus {
        guard !capture else { return .unsupported }
        state.pointee.silent = percent == 0
        state.pointee.gain = max(-84, state.pointee.limit - AudioGain.attenuation(percent: percent))
        writeGain(); writeMute()
        return .success
    }

    public func setLevel(decibels: Int) {
        state.pointee.silent = false
        state.pointee.gain = max(-84, min(state.pointee.limit, decibels))
        writeGain(); writeMute()
    }

    public func setGainLimit(decibels: Int) {
        state.pointee.limit = max(-84, min(40, decibels))
        state.pointee.gain = min(state.pointee.gain, state.pointee.limit)
        writeGain()
    }

    public func endpoint(_ i: Int) -> AudioEndpoint? {
        i == 0 ? AudioEndpoint(.speaker, capture: false, channels: 2, connected: state.pointee.held > 0) : nil
    }
}
