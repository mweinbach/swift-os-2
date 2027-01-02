struct LPASSClockVote {
    var id: UInt32
    var hertz: UInt32 = 19_200_000
    var attribute: UInt32 = 1
    var users = 0
}

/// Clocks and power votes of the audio subsystem, granted by the resource
/// manager on the DSP. Identifiers are the first cell of the device tree
/// clock specifier. Copies share the vote counts.
public struct LPASSClocks<C: MessageChannel, K: DriverClock>: ClockController {
    public static var macroVote: UInt32 { 102 }
    public static var codecVote: UInt32 { 103 }
    public static var awakeVote: UInt32 { 104 }
    public static var arenaBytes: Int { 1024 }

    struct State {
        var votes: FixedList<LPASSClockVote>
        var lastClock: UInt32 = 0
        var lastError: UInt32 = 0
    }

    public let link: AudioReachLink<C, K>
    let state: UnsafeMutablePointer<State>

    public init?(link: AudioReachLink<C, K>, arena: inout StorageArena) {
        let t = arena.table(LPASSClockVote.self, 24)
        guard !arena.exhausted, let s = arena.place(State(votes: FixedList(t))) else { return nil }
        self.link = link; state = s
    }

    /// Clock and raw status behind the last refused vote.
    public var lastClock: UInt32 { state.pointee.lastClock }
    public var lastError: UInt32 { state.pointee.lastError }

    /// The DSP's number for a clock, or nil for votes and unknown clocks.
    public static func dspID(_ c: UInt32) -> UInt32? {
        switch c {
        case 1...23: return 0x100 + (c - 1)
        case 46...49: return 0x300 + (c - 46)
        case 53...56: return 0x304 + (c - 53)
        case 57...60: return 0x30c + (c - 57)
        case 61: return 0x308
        case 62...70: return 0x310 + (c - 62)
        case 71...96: return 0x500 + (c - 71)
        case 97...98: return 0x550 + (c - 97)
        default: return nil
        }
    }

    static func known(_ c: UInt32) -> Bool { (c >= 102 && c <= 104) || dspID(c) != nil }

    func slot(_ c: UInt32) -> Int? {
        guard Self.known(c) else { return nil }
        if let i = state.pointee.votes.firstIndex({ $0.id == c }) { return i }
        return state.pointee.votes.append(LPASSClockVote(id: c)) ? state.pointee.votes.count - 1 : nil
    }

    /// Second cell of the clock specifier: 1 uncoupled, 2 coupled.
    public func setAttribute(clock c: UInt32, _ a: UInt32) -> DriverStatus {
        guard a >= 1, a <= 4, let i = slot(c) else { return .invalidArgument }
        state.pointee.votes[i].attribute = a
        return .success
    }

    func vote(_ v: LPASSClockVote, on: Bool) -> DriverStatus {
        var w = ByteWriter(link.scratch)
        w.u32(2)
        if let id = Self.dspID(v.id) {
            w.u32(0x0800_102c); w.u32(on ? 20 : 8); w.u32(0); w.u32(1); w.u32(id)
            if on { w.u32(v.hertz); w.u32(v.attribute); w.u32(0) }
        } else {
            w.u32(v.id == 104 ? 0x0800_1a6e : 0x0800_1032); w.u32(4); w.u32(0)
            w.u32(v.id == 103 ? 2 : 1)
        }
        var s: DriverStatus
        if let r = link.request(on ? 0x0100_100f : 0x0100_1010, from: 2, to: 2, expect: on ? 0x0200_1002 : 0x0200_1003,
                                w.written, header: (0, 0, UInt32(w.count))) {
            if r.count < 8 { s = .fault; state.pointee.lastError = 0xffff_fffe } else {
                let code = Bytes.r32(r, 4)
                s = code == 0 ? .success : .denied
                if code != 0 { state.pointee.lastError = code }
            }
        } else {
            s = link.failure
            state.pointee.lastError = link.lastStatus
        }
        if s != .success { state.pointee.lastClock = v.id }
        return s
    }

    public func enable(clock c: UInt32) -> DriverStatus {
        guard Self.known(c) else { return .invalidArgument }
        guard let i = slot(c) else { return .exhausted }
        if state.pointee.votes[i].users == 0 {
            let s = vote(state.pointee.votes[i], on: true)
            guard s == .success else { return s }
        }
        state.pointee.votes[i].users += 1
        return .success
    }

    public func disable(clock c: UInt32) -> DriverStatus {
        guard let i = state.pointee.votes.firstIndex({ $0.id == c }), state.pointee.votes[i].users > 0 else {
            return .invalidArgument
        }
        state.pointee.votes[i].users -= 1
        return state.pointee.votes[i].users == 0 ? vote(state.pointee.votes[i], on: false) : .success
    }

    public func users(clock c: UInt32) -> Int {
        state.pointee.votes.firstIndex { $0.id == c }.map { state.pointee.votes[$0].users } ?? 0
    }

    public func rate(clock c: UInt32) -> UInt64? {
        guard Self.dspID(c) != nil else { return nil }
        return UInt64(state.pointee.votes.firstIndex { $0.id == c }.map { state.pointee.votes[$0].hertz } ?? 19_200_000)
    }

    public func setRate(clock c: UInt32, hertz: UInt64) -> UInt64? {
        guard Self.dspID(c) != nil, hertz > 0, hertz <= 200_000_000, let i = slot(c) else { return nil }
        var v = state.pointee.votes[i]
        if UInt64(v.hertz) == hertz { return hertz }
        v.hertz = UInt32(hertz)
        if v.users > 0 && vote(v, on: true) != .success { return nil }
        state.pointee.votes[i] = v
        return hertz
    }
}
