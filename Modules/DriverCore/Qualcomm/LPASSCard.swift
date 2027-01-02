/// Register blocks of the built-in audio hardware.
public struct LPASSCardBlocks<R: RegisterAccess> {
    public var pins: R
    public var microphones: R
    public var leftMacro: R
    public var leftBus: R
    public var rightMacro: R?
    public var rightBus: R?

    public init(pins: R, microphones: R, leftMacro: R, leftBus: R, rightMacro: R? = nil, rightBus: R? = nil) {
        self.pins = pins; self.microphones = microphones
        self.leftMacro = leftMacro; self.leftBus = leftBus
        self.rightMacro = rightMacro; self.rightBus = rightBus
    }
}

/// Board wiring. Defaults match the Glymur Yoga Slim 7x.
public struct LPASSCardWiring {
    public var microphoneClock: UInt32 = 57
    public var leftClock: UInt32 = 66
    public var rightClock: UInt32 = 68
    /// Active-low reset lines shared by the amplifiers of one side.
    public var leftReset: UInt32 = 12
    public var rightReset: UInt32 = 13
    public var microphoneRate: UInt32 = 4_800_000
    public var microphones = 4
    /// True when the board switches a "vdd-micb" supply for the microphones.
    public var microphoneBias = false
    public var amplifierGainLimit = 0
    public var amplifierGain = -600
    public var digitalGainLimit = -3
    public init() {}
}

public enum LPASSCardStep: UInt8 { case off, dsp, pins, microphones, macro, amplifiers, bus, attach, ready }

struct LPASSCardHub<R: RegisterAccess, C: MessageChannel, K: DriverClock, P: DeviceResources> {
    typealias Wiring = LPASSCardResources<R, C, K, P>
    var clocks: LPASSClocks<C, K>
    var board: P
    var wiring: LPASSCardWiring
    var pins: LPASSPins<R, Wiring>?
    var va: LPASSVAMacro<R, K, Wiring>?
    var left: LPASSWSAMacro<R, Wiring>?
    var right: LPASSWSAMacro<R, Wiring>?
    var ioUsers = 0
    var coreUsers = 0
}

/// Resolves the clocks, pins and supplies of one block of the card.
public struct LPASSCardResources<R: RegisterAccess, C: MessageChannel, K: DriverClock, P: DeviceResources>: DeviceResources {
    enum Role: UInt8 { case pins, microphones, leftMacro, rightMacro, leftBus, rightBus, leftAmp, rightAmp }
    let hub: UnsafeMutablePointer<LPASSCardHub<R, C, K, P>>
    let role: Role

    var mclk: UInt32? {
        switch role {
        case .microphones: return hub.pointee.wiring.microphoneClock
        case .leftMacro: return hub.pointee.wiring.leftClock
        case .rightMacro: return hub.pointee.wiring.rightClock
        default: return nil
        }
    }

    public func setClock(named n: UnsafeRawBufferPointer, on: Bool) -> DriverStatus {
        let c = hub.pointee.clocks
        func vote(_ id: UInt32) -> DriverStatus { on ? c.enable(clock: id) : c.disable(clock: id) }
        if Bytes.equal(n, "macro") || Bytes.equal(n, "core") { return vote(102) }
        if Bytes.equal(n, "dcodec") || Bytes.equal(n, "audio") { return vote(103) }
        if Bytes.equal(n, "mclk"), let id = mclk { return vote(id) }
        if Bytes.equal(n, "fsgen"), let va = hub.pointee.va { return on ? va.enable(clock: 0) : va.disable(clock: 0) }
        if Bytes.equal(n, "iface"), let m = role == .rightBus ? hub.pointee.right : hub.pointee.left {
            return on ? m.enable(clock: 0) : m.disable(clock: 0)
        }
        return .invalidArgument
    }

    public func setClockRate(_ n: StaticString, hertz: UInt64) -> UInt64? {
        guard Bytes.equal(Bytes.view(n), "mclk"), let id = mclk else { return nil }
        return hub.pointee.clocks.setRate(clock: id, hertz: hertz)
    }

    public func setReset(_ n: StaticString, asserted: Bool) -> DriverStatus { .unsupported }
    public func setSupplyVoltage(_ n: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        hub.pointee.board.setSupplyVoltage(n, minimumMicrovolts: minimumMicrovolts, maximumMicrovolts: maximumMicrovolts)
    }
    public func setPowerDomain(_ n: StaticString, on: Bool) -> DriverStatus { hub.pointee.board.setPowerDomain(n, on: on) }

    /// All amplifiers share two rails, so the board sees one request each.
    public func setSupply(_ n: StaticString, on: Bool) -> DriverStatus {
        let io = Bytes.equal(Bytes.view(n), "vdd-io")
        guard io || Bytes.equal(Bytes.view(n), "vdd-1p8") else {
            return hub.pointee.wiring.microphoneBias ? hub.pointee.board.setSupply(n, on: on) : .unsupported
        }
        var users = io ? hub.pointee.ioUsers : hub.pointee.coreUsers
        var s = DriverStatus.success
        if on {
            if users == 0 { s = hub.pointee.board.setSupply(n, on: true) }
            if s == .success { users += 1 }
        } else if users > 0 {
            users -= 1
            if users == 0 { s = hub.pointee.board.setSupply(n, on: false) }
        }
        if io { hub.pointee.ioUsers = users } else { hub.pointee.coreUsers = users }
        return s
    }

    var resetLine: UInt32? {
        role == .leftAmp ? hub.pointee.wiring.leftReset : role == .rightAmp ? hub.pointee.wiring.rightReset : nil
    }

    public func setPin(_ n: StaticString, active: Bool) -> DriverStatus {
        guard let l = resetLine, Bytes.equal(Bytes.view(n), "reset") else { return .unsupported }
        return hub.pointee.pins?.write(line: l, high: !active) ?? .notReady
    }

    public func pin(_ n: StaticString) -> Bool? {
        guard let l = resetLine, Bytes.equal(Bytes.view(n), "reset") else { return nil }
        return (hub.pointee.pins?.read(line: l)).map { !$0 }
    }

    public func selectPins(_ state: StaticString) -> DriverStatus {
        guard Bytes.equal(Bytes.view(state), "default") else { return .unsupported }
        switch role {
        case .leftBus: return hub.pointee.pins?.apply(LPASSPinGroup.speakerBus) ?? .notReady
        case .rightBus: return hub.pointee.pins?.apply(LPASSPinGroup.speakerBus2) ?? .notReady
        case .microphones:
            let s = hub.pointee.pins?.apply(LPASSPinGroup.microphones01) ?? .notReady
            guard s == .success, hub.pointee.wiring.microphones > 2 else { return s }
            return hub.pointee.pins?.apply(LPASSPinGroup.microphones23) ?? .notReady
        default: return .unsupported
        }
    }
}

/// The built-in speakers and microphones as one codec: clock votes, pin
/// control, macros, SoundWire buses and amplifiers. Copies share one state,
/// so a playback and a capture stream can each hold one.
public struct LPASSCard<R: RegisterAccess, C: MessageChannel, K: DriverClock, P: DeviceResources>: AudioCodec {
    public typealias Resources = LPASSCardResources<R, C, K, P>
    public typealias Master = SoundWireQcom<R, K, Resources>
    public typealias Bus = SoundWireBus<Master, K>
    public typealias Amplifier = WSA884x<Master, K, Resources>
    public typealias Macro = LPASSWSAMacro<R, Resources>

    public static var arenaBytes: Int { 32768 }

    struct Side {
        var macro: Macro
        var bus: Bus
        var woofer: Amplifier
        var tweeter: Amplifier
        var stream: UInt8?
    }

    struct State {
        var sides: FixedList<Side>
        var va: LPASSVAMacro<R, K, Resources>
        var step = LPASSCardStep.off
        var failedSide = 0
        var up = false
        var playing = false
        var progress: DriverProgress?
    }

    public let link: AudioReachLink<C, K>
    public let clocks: LPASSClocks<C, K>
    let hub: UnsafeMutablePointer<LPASSCardHub<R, C, K, P>>
    let state: UnsafeMutablePointer<State>

    /// `board` supplies "vdd-io" and "vdd-1p8" for the amplifiers.
    public init?(link: AudioReachLink<C, K>, clock: K, blocks b: LPASSCardBlocks<R>, board: P,
                 wiring w: LPASSCardWiring = LPASSCardWiring(), arena: inout StorageArena) {
        guard (b.rightMacro == nil) == (b.rightBus == nil),
              let clocks = LPASSClocks(link: link, arena: &arena),
              let hub = arena.place(LPASSCardHub<R, C, K, P>(clocks: clocks, board: board, wiring: w)) else { return nil }
        func res(_ r: Resources.Role) -> Resources { Resources(hub: hub, role: r) }
        guard let pins = LPASSPins(registers: b.pins, resources: res(.pins)),
              let va = LPASSVAMacro(registers: b.microphones, clock: clock, resources: res(.microphones),
                                    microphoneRate: w.microphoneRate, available: w.microphones, arena: &arena) else { return nil }
        hub.pointee.pins = pins; hub.pointee.va = va
        var sides = FixedList(arena.table(Side.self, 2))
        guard !arena.exhausted else { return nil }
        var i = 0
        while i < 2 {
            defer { i += 1 }
            guard let m = i == 0 ? b.leftMacro : b.rightMacro, let r = i == 0 ? b.leftBus : b.rightBus else { continue }
            let amp = res(i == 0 ? .leftAmp : .rightAmp)
            guard let macro = Macro(registers: m, resources: res(i == 0 ? .leftMacro : .rightMacro),
                                    gainLimit: w.digitalGainLimit, gain: w.digitalGainLimit, arena: &arena),
                  let master = Master(registers: r, clock: clock, resources: res(i == 0 ? .leftBus : .rightBus)),
                  let bus = Bus(controller: master, clock: clock, arena: &arena) else { return nil }
            if i == 0 { hub.pointee.left = macro } else { hub.pointee.right = macro }
            sides.append(Side(macro: macro, bus: bus,
                              woofer: Amplifier(bus: bus, clock: clock, resources: amp, unique: 0,
                                                gainLimit: w.amplifierGainLimit, gain: w.amplifierGain),
                              tweeter: Amplifier(bus: bus, clock: clock, resources: amp, unique: 1, ownsReset: false,
                                                 gainLimit: w.amplifierGainLimit, gain: w.amplifierGain)))
        }
        guard let s = arena.place(State(sides: sides, va: va)) else { return nil }
        self.link = link; self.clocks = clocks; self.hub = hub; state = s
    }

    public var step: LPASSCardStep { state.pointee.step }
    /// Side (0 left, 1 right) being brought up when `start` failed.
    public var failedSide: Int { state.pointee.failedSide }
    public var microphones: LPASSVAMacro<R, K, Resources> { state.pointee.va }
    public var sideCount: Int { state.pointee.sides.count }
    public func macro(_ i: Int) -> Macro? { state.pointee.sides.at(i)?.macro }
    public func bus(_ i: Int) -> Bus? { state.pointee.sides.at(i)?.bus }
    /// Amplifiers in channel order: left woofer, left tweeter, right woofer,
    /// right tweeter.
    public func amplifier(_ i: Int) -> Amplifier? {
        guard i >= 0, let s = state.pointee.sides.at(i / 2) else { return nil }
        return i % 2 == 0 ? s.woofer : s.tweeter
    }
    /// The DSP port that matches this wiring.
    public var speakerPort: AudioReachPort { .speakers(UInt8(sideCount * 2)) }

    func side(_ i: Int) -> UnsafeMutablePointer<Side> { state.pointee.sides.storage.baseAddress! + i }

    /// Brings every block up. The DSP must be running.
    public func start() -> DriverStatus {
        if state.pointee.up { return .success }
        state.pointee.failedSide = 0
        let s = bringUp()
        if s == .success { state.pointee.up = true; state.pointee.step = .ready } else {
            let at = state.pointee.step
            shutDown(); state.pointee.step = at
        }
        return s
    }

    /// Receives each `LPASSCardStep` entered and the side it concerns.
    public func trace(_ p: DriverProgress?) { state.pointee.progress = p }

    func enter(_ s: LPASSCardStep) {
        state.pointee.step = s
        state.pointee.progress?(s.rawValue, UInt64(state.pointee.failedSide))
    }

    func bringUp() -> DriverStatus {
        enter(.dsp)
        var s = link.waitUntilReady()
        guard s == .success else { return s }
        enter(.pins)
        s = hub.pointee.pins?.start() ?? .notReady
        guard s == .success else { return s }
        enter(.microphones)
        s = state.pointee.va.start()
        var i = 0
        while s == .success && i < sideCount {
            state.pointee.failedSide = i
            let d = side(i)
            enter(.macro)
            s = d.pointee.macro.start(version: state.pointee.va.version)
            if s == .success { enter(.amplifiers); s = d.pointee.tweeter.powerUp() }
            if s == .success { s = d.pointee.woofer.powerUp() }
            if s == .success { enter(.bus); s = d.pointee.bus.start(expected: 2) }
            if s == .success { enter(.attach); s = d.pointee.woofer.attach() }
            if s == .success { s = d.pointee.tweeter.attach() }
            i += 1
        }
        return s
    }

    func shutDown() {
        var i = sideCount
        while i > 0 {
            i -= 1
            let d = side(i)
            unwire(d)
            d.pointee.tweeter.powerDown()
            d.pointee.woofer.powerDown()
            d.pointee.bus.controller.stop()
            d.pointee.macro.stop()
        }
        state.pointee.va.stop()
        hub.pointee.pins?.stop()
        state.pointee.up = false
    }

    public func stop() {
        shutDown()
        state.pointee.step = .off
    }

    public func poll() {
        guard state.pointee.up else { return }
        var i = 0
        while i < sideCount { side(i).pointee.bus.poll(); i += 1 }
    }

    func unwire(_ d: UnsafeMutablePointer<Side>) {
        _ = d.pointee.woofer.unlink(); _ = d.pointee.tweeter.unlink()
        if let st = d.pointee.stream { _ = d.pointee.bus.release(st); d.pointee.stream = nil }
        d.pointee.macro.halt()
    }

    func unwireAll() {
        var i = 0
        while i < sideCount { unwire(side(i)); i += 1 }
        state.pointee.playing = false
    }

    func wire(_ d: UnsafeMutablePointer<Side>, _ f: AudioFormat) -> DriverStatus {
        guard let st = d.pointee.bus.createStream() else { return .exhausted }
        d.pointee.stream = st
        var s = d.pointee.woofer.link(to: st)
        if s == .success { s = d.pointee.tweeter.link(to: st) }
        if s == .success { s = d.pointee.macro.configure(f, capture: false) }
        if s == .success { s = d.pointee.bus.prepare(st) }
        if s == .success { s = d.pointee.bus.enable(st) }
        return s
    }

    // MARK: AudioCodec

    /// The hardware runs at 48 kHz; the DSP converts other stream rates.
    public func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus {
        guard state.pointee.up else { return .notReady }
        if capture {
            guard let hw = AudioFormat(sampleRate: 48000, channels: f.channels, bitsPerSample: f.bitsPerSample) else { return .invalidArgument }
            return state.pointee.va.configure(hw, capture: true)
        }
        guard !state.pointee.playing else { return .busy }
        unwireAll()
        let hw = AudioFormat(sampleRate: 48000, channels: 2, bitsPerSample: f.bitsPerSample)!
        var i = 0
        while i < sideCount {
            let s = wire(side(i), hw)
            guard s == .success else { state.pointee.failedSide = i; unwireAll(); return s }
            i += 1
        }
        return .success
    }

    func mute(_ m: Bool) -> DriverStatus {
        var result = DriverStatus.success, i = 0
        func keep(_ s: DriverStatus) { if result == .success { result = s } }
        while i < sideCount {
            let d = side(i)
            if m {
                keep(d.pointee.macro.setMuted(true, capture: false))
                keep(d.pointee.woofer.setMuted(true, capture: false))
                keep(d.pointee.tweeter.setMuted(true, capture: false))
            } else {
                keep(d.pointee.woofer.setMuted(false, capture: false))
                keep(d.pointee.tweeter.setMuted(false, capture: false))
                if result == .success { keep(d.pointee.macro.setMuted(false, capture: false)) }
            }
            i += 1
        }
        return result
    }

    public func setMuted(_ m: Bool, capture: Bool) -> DriverStatus {
        if capture { return state.pointee.va.setMuted(m, capture: true) }
        guard state.pointee.up, side(0).pointee.stream != nil else { return m ? .success : .notReady }
        let s = mute(m)
        if !m && s != .success { _ = mute(true); state.pointee.playing = false; return s }
        state.pointee.playing = !m
        return s
    }

    public func setGain(percent: UInt8, capture: Bool) -> DriverStatus {
        if capture { return state.pointee.va.setGain(percent: percent, capture: true) }
        var i = 0
        while i < sideCount { _ = side(i).pointee.macro.setGain(percent: percent, capture: false); i += 1 }
        return .success
    }

    public func endpoint(_ i: Int) -> AudioEndpoint? {
        switch i {
        case 0: return AudioEndpoint(.speaker, capture: false, channels: 2, connected: state.pointee.up)
        case 1: return state.pointee.va.endpoint(0)
        default: return nil
        }
    }
}
