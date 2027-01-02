/// What a clock controller may take away from firmware.
public struct ClockPolicy: Equatable {
    /// Clocks and domains found on before first use stay on.
    public var keepInherited = true
    /// Generators found running are never slowed down.
    public var holdInheritedRates = true
    /// Clocks marked critical or always on stay on.
    public var keepCritical = true
    /// Locked clocks and resets, such as those the secure world uses, are
    /// never switched off, retuned, or asserted.
    public var keepLocked = true

    public init() {}
    public static var safe: ClockPolicy { ClockPolicy() }
    public static var permissive: ClockPolicy {
        var p = ClockPolicy()
        p.keepInherited = false; p.holdInheritedRates = false; p.keepCritical = false; p.keepLocked = false
        return p
    }
}

public enum ClockStep: UInt8 {
    case idle, lookup, branch, rootStart, rootUpdate, pllLock, pllLatch, rate, parent, reset, domainOn, domainOff, upstream

    public var label: StaticString {
        switch self {
        case .idle: return "idle"
        case .lookup: return "lookup"
        case .branch: return "branch"
        case .rootStart: return "root-start"
        case .rootUpdate: return "root-update"
        case .pllLock: return "pll-lock"
        case .pllLatch: return "pll-latch"
        case .rate: return "rate"
        case .parent: return "parent"
        case .reset: return "reset"
        case .domainOn: return "domain-on"
        case .domainOff: return "domain-off"
        case .upstream: return "upstream"
        }
    }
}

/// The most recent failure, with the register that explains it.
public struct ClockFault {
    public var step = ClockStep.idle
    public var status = DriverStatus.success
    public var id: UInt32 = 0
    public var register: UInt32 = 0
    public var value: UInt32 = 0
    public var count = 0
    public init() {}

    public func describe(_ w: inout TextWriter) {
        w.text("clock-fault"); w.kv("step", step.label); w.kv("status", status.label)
        w.kv("id", UInt64(id)); w.kv("reg", hex: UInt64(register)); w.kv("value", hex: UInt64(value)); w.kv("count", count)
        w.byte(10)
    }
}

/// One firmware-programmed rate of a serial engine clock.
public struct ClockSlot: Equatable {
    /// The value the engine writes to its clock select register.
    public var slot: UInt8
    public var hertz: UInt64
    public init(slot: UInt8, hertz: UInt64) { self.slot = slot; self.hertz = hertz }
}

public struct ClockSurveyEntry {
    public var id: UInt32
    public var name: UnsafeRawBufferPointer
    public var isDomain: Bool
    public var kind: ClockKind
    public var on: Bool
    public var hertz: UInt64
    public var users: Int
    /// Disabling it would have no effect.
    public var kept: Bool
    public var register: UInt32
    public var value: UInt32
}

/// Clocks, resets, and power switches of one Qualcomm clock controller.
/// Construction reads nothing. Each resource is inspected on first use, and
/// whatever was already running then is treated as owned by firmware.
/// Enables are counted, so shared clocks stay on until the last user.
public struct ClockBlock<R: RegisterAccess, C: DriverClock>: ClockController, ResetController, PowerDomainController {
    public var regs: R
    public var timer: C
    public var policy: ClockPolicy
    public let name: StaticString
    public private(set) var fault = ClockFault()
    var model: ClockModel
    var upstream: UnsafeMutablePointer<ClockBlock<R, C>>?

    public init?(table: ClockTable, regs: R, clock: C, arena: inout StorageArena, policy: ClockPolicy = .safe) {
        var line = 0
        guard let m = ClockModel(Bytes.view(table.text), arena: &arena, failure: &line),
              m.extent <= regs.apertureByteCount else { return nil }
        model = m; self.regs = regs; timer = clock; self.policy = policy; name = table.name
    }

    /// Loads a description that is not a compiled-in table. The text must
    /// outlive the block. `line` reports where decoding stopped.
    public init?(text: UnsafeRawBufferPointer, name: StaticString, regs: R, clock: C, arena: inout StorageArena,
                 policy: ClockPolicy = .safe, line: inout Int) {
        guard let m = ClockModel(text, arena: &arena, failure: &line) else { return nil }
        guard m.extent <= regs.apertureByteCount else { line = -3; return nil }
        model = m; self.regs = regs; timer = clock; self.policy = policy; self.name = name
    }

    /// Connects inputs that come from another block, such as the PLL feeds
    /// from the global controller into the GPU controller.
    public mutating func attach(upstream u: UnsafeMutablePointer<ClockBlock<R, C>>) { upstream = u }

    // MARK: Lookup

    public var idLimit: UInt32 { UInt32(model.nodes.count) }
    public var clockCount: Int { model.count }
    public var resetLimit: UInt32 { UInt32(model.resets.count) }
    public var domainLimit: UInt32 { UInt32(model.domains.count) }
    public var inputCount: Int { model.inputs.count }

    func index(_ id: UInt32) -> Int? {
        Int(id) < model.nodes.count && model.nodes[Int(id)].kind != .absent ? Int(id) : nil
    }

    public func kind(_ id: UInt32) -> ClockKind { index(id).map { model.nodes[$0].kind } ?? .absent }
    public func clockName(_ id: UInt32) -> UnsafeRawBufferPointer {
        guard let i = index(id) else { return Bytes.empty }
        return model.name(model.nodes[i].nameAt, model.nodes[i].nameLength)
    }
    public func clockRegister(_ id: UInt32) -> UInt32? { index(id).map { model.nodes[$0].reg } }
    public func users(_ id: UInt32) -> Int { index(id).map { Int(model.nodes[$0].users) } ?? 0 }

    public func find(_ name: UnsafeRawBufferPointer) -> UInt32? {
        var i = 0
        while i < model.nodes.count {
            let c = model.nodes[i]
            if c.kind != .absent && Bytes.equal(model.name(c.nameAt, c.nameLength), name) { return UInt32(i) }
            i += 1
        }
        return nil
    }
    public func find(_ name: StaticString) -> UInt32? { find(Bytes.view(name)) }

    /// The clock inside this block that feeds `id`, or nil for an input.
    public mutating func parent(of id: UInt32) -> UInt32? {
        guard let i = index(id) else { return nil }
        let p = source(i)
        return ClockRef.isClock(p) ? UInt32(p) : nil
    }

    /// The rates a generator's table offers, for inspection.
    public func tableRate(_ id: UInt32, _ n: Int) -> UInt64? {
        guard let i = index(id), model.nodes[i].kind == .root, n >= 0, n < Int(model.nodes[i].tableCount) else { return nil }
        return UInt64(model.rates[Int(model.nodes[i].table) + n].hertz)
    }

    // MARK: Inputs

    /// Tells the block how fast an external source, such as a PHY, runs.
    @discardableResult
    public mutating func setInputRate(_ input: Int, hertz: UInt64) -> Bool {
        guard input >= 0, input < model.inputs.count, hertz <= 8_000_000_000 else { return false }
        model.inputs[input].hertz = hertz
        model.inputs[input].follows = false
        model.inputs[input].derived = 0
        return true
    }

    public mutating func inputRate(_ input: Int) -> UInt64 {
        guard input >= 0, input < model.inputs.count else { return 0 }
        let i = model.inputs[input]
        if i.linked, let u = upstream { return u.pointee.rate(clock: i.upstream) ?? i.hertz }
        if i.derived > 0 {
            // DisplayPort PHYs divide their oscillator to one of two rates.
            let link = model.inputs[Int(i.derived) - 1].hertz
            return link == 0 ? 0 : link <= 162_000_000 ? 810_000_000 : 1_350_000_000
        }
        return i.hertz
    }

    // MARK: Plumbing

    mutating func rd(_ o: UInt32) -> UInt32 { regs.read32(UInt64(o)) }
    mutating func wr(_ v: UInt32, _ o: UInt32) { regs.write32(v, UInt64(o)) }
    mutating func mod(_ o: UInt32, _ clear: UInt32, _ set: UInt32) {
        let v = rd(o)
        wr((v & ~clear) | set, o)
    }
    mutating func pause(_ us: UInt64) { timer.delay(microseconds: us) }

    mutating func wait(_ o: UInt32, _ mask: UInt32, _ want: UInt32, _ us: UInt64) -> Bool {
        var r = regs
        defer { regs = r }
        return timer.wait(microseconds: us) { r.read32(UInt64(o)) & mask == want }
    }

    @discardableResult
    mutating func fail(_ step: ClockStep, _ status: DriverStatus, _ id: Int, _ reg: UInt32 = 0, _ value: UInt32 = 0) -> DriverStatus {
        fault.step = step; fault.status = status; fault.id = UInt32(truncatingIfNeeded: id)
        fault.register = reg; fault.value = value; fault.count += 1
        return status
    }

    mutating func failAt(_ step: ClockStep, _ id: Int, _ reg: UInt32) -> DriverStatus {
        let v = rd(reg)
        return fail(step, .timedOut, id, reg, v)
    }

    static func bit(_ n: UInt8) -> UInt32 { 1 << UInt32(n & 31) }
    static func mask(_ n: UInt8) -> UInt32 { n >= 32 ? .max : (1 << UInt32(n)) - 1 }

    // MARK: State

    mutating func source(_ i: Int) -> UInt16 {
        let c = model.nodes[i]
        switch c.kind {
        case .root:
            let cfg = rootConfig(i).cfg
            let s = model.source(c, UInt8((cfg >> 8) & 7))
            return s != ClockRef.none ? s : model.sources[Int(c.map)].ref
        case .mux:
            return model.source(c, UInt8(rd(c.reg) & ClockBlock.mask(c.width)))
        default: return c.parent
        }
    }

    /// Whether hardware has this clock switched on.
    mutating func running(_ i: Int) -> Bool {
        let c = model.nodes[i]
        switch c.kind {
        case .branch, .gate: return rd(c.aux) & ClockBlock.bit(c.shift) != 0
        case .phyMux: return rd(c.reg) & 3 == 0
        case .pll: return pllRunning(c)
        case .root: return rd(c.reg) & (1 << 31) == 0
        case .divider, .mux: return c.users > 0
        case .absent: return false
        }
    }

    /// Whether firmware was using a generator. Its own status bit can read
    /// as running with nothing attached, so the branches below decide.
    mutating func rootInUse(_ i: Int) -> Bool {
        if rd(model.nodes[i].reg) & 2 != 0 { return true }
        var any = false, k = 0
        while k < model.nodes.count {
            if model.nodes[k].kind == .branch && descends(k, from: i) {
                any = true
                if running(k) { return true }
            }
            k += 1
        }
        return any ? false : running(i)
    }

    func descends(_ k: Int, from root: Int) -> Bool {
        var p = model.nodes[k].parent
        while ClockRef.isClock(p) {
            if Int(p) == root { return true }
            let c = model.nodes[Int(p)]
            guard c.kind == .divider || c.kind == .branch else { return false }
            p = c.parent
        }
        return false
    }

    mutating func observe(_ i: Int) {
        guard !model.nodes[i].marked(ClockState.seen) else { return }
        let c = model.nodes[i]
        var on = false
        switch c.kind {
        case .root: on = rootInUse(i)
        case .divider, .mux, .absent: break
        default: on = running(i)
        }
        model.nodes[i].state |= ClockState.seen | (on ? ClockState.inherited : 0)
    }

    func kept(_ c: ClockNode) -> Bool {
        (policy.keepInherited && c.marked(ClockState.inherited)) || (policy.keepCritical && c.has(ClockFlag.keep))
            || (policy.keepLocked && c.has(ClockFlag.locked))
    }
    func locked(_ c: ClockNode) -> Bool { policy.keepLocked && c.has(ClockFlag.locked) }

    /// Records what firmware left running before anything else changes it.
    /// Returns how many clocks and domains were on.
    @discardableResult
    public mutating func adopt() -> Int {
        var n = 0, i = 0
        while i < model.nodes.count {
            if model.nodes[i].kind != .absent {
                observe(i)
                if model.nodes[i].marked(ClockState.inherited) { n += 1 }
            }
            i += 1
        }
        i = 0
        while i < model.domains.count {
            if model.domains[i].present && !model.domains[i].has(ClockDomainFlag.managed) {
                observeDomain(i)
                if model.domains[i].state & ClockState.inherited != 0 { n += 1 }
            }
            i += 1
        }
        return n
    }

    /// Switches on the critical clocks that have no consumer of their own.
    /// Call once before using a secondary controller such as the GPU or
    /// camera block.
    public mutating func startCritical() -> DriverStatus {
        var worst = DriverStatus.success, i = 0
        while i < model.nodes.count {
            let c = model.nodes[i]
            if c.kind == .branch && c.has(ClockFlag.keep) && c.has(ClockFlag.skip) && !c.has(ClockFlag.locked) && !c.marked(ClockState.live) {
                observe(i)
                let s = start(i)
                if s != .success { worst = s }
            }
            i += 1
        }
        return worst
    }

    public mutating func isEnabled(clock id: UInt32) -> Bool? {
        guard let i = index(id) else { return nil }
        // A generator runs only while a branch below it draws on it.
        return running(i) || (model.nodes[i].kind == .root && model.nodes[i].users > 0)
    }

    // MARK: Switching

    public mutating func enable(clock id: UInt32) -> DriverStatus {
        guard let i = index(id) else { return fail(.lookup, .invalidArgument, Int(id)) }
        return acquire(UInt16(i))
    }

    /// Releasing a clock that is not held, or that policy keeps on,
    /// succeeds without touching hardware.
    public mutating func disable(clock id: UInt32) -> DriverStatus {
        guard let i = index(id) else { return fail(.lookup, .invalidArgument, Int(id)) }
        return release(UInt16(i))
    }

    mutating func acquire(_ r: UInt16) -> DriverStatus {
        if ClockRef.isInput(r) {
            let input = model.inputs[Int(r & 0x3f)]
            guard input.linked, let u = upstream else { return .success }
            let s = u.pointee.enable(clock: input.upstream)
            return s == .success ? s : fail(.upstream, s, Int(input.upstream))
        }
        guard ClockRef.isClock(r) else { return .success }
        let i = Int(r)
        guard model.nodes[i].users < .max else { return fail(.lookup, .exhausted, i) }
        if model.nodes[i].users == 0 && !model.nodes[i].marked(ClockState.live) {
            observe(i)
            let s = start(i)
            guard s == .success else { return s }
        }
        model.nodes[i].users += 1
        return .success
    }

    mutating func release(_ r: UInt16) -> DriverStatus {
        if ClockRef.isInput(r) {
            let input = model.inputs[Int(r & 0x3f)]
            guard input.linked, let u = upstream else { return .success }
            return u.pointee.disable(clock: input.upstream)
        }
        guard ClockRef.isClock(r), model.nodes[Int(r)].users > 0 else { return .success }
        let i = Int(r)
        model.nodes[i].users -= 1
        guard model.nodes[i].users == 0, !kept(model.nodes[i]) else { return .success }
        let s = stop(i)
        model.nodes[i].state &= ~ClockState.live
        let h = model.nodes[i].held
        model.nodes[i].held = ClockRef.none
        let t = release(h)
        return s == .success ? t : s
    }

    mutating func start(_ i: Int) -> DriverStatus {
        let c = model.nodes[i]
        if c.kind == .pll { preparePLL(i) }
        var p = source(i)
        var s: DriverStatus
        if c.kind == .root && slotted(c) {
            // The engine may move between slots on its own, so every
            // source the slots use has to run.
            p = ClockRef.none
            s = holdSlotSources(i, true)
        } else { s = acquire(p) }
        guard s == .success else { return s }
        switch c.kind {
        case .branch: s = startBranch(i)
        case .gate:
            if rd(c.reg) & 1 == 0 { mod(c.reg, 0, 1); pause(10) }
        case .phyMux: if rd(c.reg) & 3 != 0 { mod(c.reg, 3, 0) }
        case .root: s = startRoot(i)
        case .pll: s = startPLL(i)
        default: break
        }
        guard s == .success else { _ = release(p); return s }
        model.nodes[i].held = p
        model.nodes[i].state |= ClockState.live
        return .success
    }

    mutating func stop(_ i: Int) -> DriverStatus {
        let c = model.nodes[i]
        switch c.kind {
        case .branch: return stopBranch(i)
        case .gate: mod(c.reg, 1, 0); pause(10)
        case .phyMux: mod(c.reg, 3, 2)
        case .root:
            if slotted(c) { return holdSlotSources(i, false) }
            return parkRoot(i)
        case .pll: stopPLL(i)
        default: break
        }
        return .success
    }

    // MARK: Branches

    static func branchOn(_ v: UInt32) -> Bool { v & (1 << 31) == 0 || (v >> 28) & 7 == 2 }

    mutating func startBranch(_ i: Int) -> DriverStatus {
        let c = model.nodes[i], b = ClockBlock.bit(c.shift)
        let hold: UInt32 = (c.has(ClockFlag.memCore) ? 1 << 14 : 0) | (c.has(ClockFlag.periph) ? 1 << 13 : 0)
        if hold != 0 && rd(c.reg) & hold != hold { mod(c.reg, 0, hold) }
        let was = rd(c.aux) & b != 0
        if !was { mod(c.aux, 0, b) }
        if c.has(ClockFlag.skip) { return .success }
        if c.has(ClockFlag.autoGate) && rd(c.reg) & 2 != 0 { return .success }
        if c.has(ClockFlag.delay) { pause(10); return .success }
        var r = regs
        let o = UInt64(c.reg)
        let ok = timer.wait(microseconds: 500) { ClockBlock.branchOn(r.read32(o)) }
        regs = r
        if ok { return .success }
        let s = failAt(.branch, i, c.reg)
        // A clock firmware left in this state was presumably meant that way.
        if was { return .success }
        mod(c.aux, b, 0)
        return s
    }

    mutating func stopBranch(_ i: Int) -> DriverStatus {
        let c = model.nodes[i]
        mod(c.aux, ClockBlock.bit(c.shift), 0)
        if c.has(ClockFlag.skip) { return .success }
        if c.has(ClockFlag.autoGate) && rd(c.reg) & 2 != 0 { return .success }
        if c.has(ClockFlag.delay | ClockFlag.voted) { pause(10); return .success }
        // The enable is already dropped, so a slow halt is only recorded.
        if !wait(c.reg, 1 << 31, 1 << 31, 500) { _ = failAt(.branch, i, c.reg) }
        return .success
    }

    // MARK: Rates

    public mutating func rate(clock id: UInt32) -> UInt64? {
        guard let i = index(id) else { return nil }
        let r = hertz(UInt16(i))
        return r > 0 ? r : nil
    }

    mutating func hertz(_ r: UInt16) -> UInt64 {
        if ClockRef.isInput(r) { return inputRate(Int(r & 0x3f)) }
        guard ClockRef.isClock(r) else { return 0 }
        let i = Int(r), c = model.nodes[i]
        switch c.kind {
        case .root:
            let g = rootConfig(i)
            let p = source(i)
            return nominal(c, ClockBlock.divide(hertz(p), g))
        case .divider:
            let d = divisor(c)
            return hertz(c.parent) / d
        case .pll: return pllRate(i)
        case .mux:
            let p = source(i)
            return hertz(p)
        default: return hertz(c.parent)
        }
    }

    mutating func divisor(_ c: ClockNode) -> UInt64 {
        let m = ClockBlock.mask(c.width)
        var v = rd(c.reg)
        if c.has(ClockFlag.postDivider) && ClockRef.isClock(c.parent) {
            let p = model.nodes[Int(c.parent)]
            if p.kind == .pll && p.tableCount > 0 && !p.marked(ClockState.configured) && !pllRunning(p) {
                v = model.setups[Int(p.table)].u0
            }
        }
        return UInt64((v >> UInt32(c.shift)) & m) + 1
    }

    public mutating func setRate(clock id: UInt32, hertz want: UInt64) -> UInt64? {
        guard let i = index(id) else { fail(.lookup, .invalidArgument, Int(id)); return nil }
        guard want > 0, want <= 8_000_000_000 else { fail(.rate, .invalidArgument, i); return nil }
        return tune(UInt16(i), want)
    }

    mutating func tune(_ r: UInt16, _ want: UInt64) -> UInt64? {
        guard ClockRef.isClock(r) else { return nil }
        let i = Int(r), c = model.nodes[i]
        switch c.kind {
        case .branch, .gate:
            guard c.has(ClockFlag.propagate), ClockRef.isClock(c.parent) else { return fixed(i, want) }
            return tune(c.parent, want)
        case .divider:
            if c.has(ClockFlag.writable) {
                let p = hertz(c.parent)
                guard p > 0 else { fail(.rate, .notReady, i, c.reg); return nil }
                let d = min(max((p + want / 2) / want, 1), UInt64(ClockBlock.mask(c.width)) + 1)
                let sh = UInt32(c.shift)
                mod(c.reg, ClockBlock.mask(c.width) << sh, UInt32(d - 1) << sh)
                return p / d
            }
            guard c.has(ClockFlag.propagate) else { return fixed(i, want) }
            let d = divisor(c)
            return tune(c.parent, want * d).map { $0 / d }
        case .root: return tuneRoot(i, want)
        case .pll: return tunePLL(i, want)
        default: return fixed(i, want)
        }
    }

    /// A clock that cannot change accepts only the rate it already has.
    mutating func fixed(_ i: Int, _ want: UInt64) -> UInt64? {
        let now = hertz(UInt16(i))
        if now > 0 && ClockBlock.near(now, want) { return now }
        fail(.rate, .unsupported, i, model.nodes[i].reg)
        return nil
    }

    /// PLL fractions leave rates a few hundred hertz off their nominal value.
    static func near(_ a: UInt64, _ b: UInt64) -> Bool { (a > b ? a - b : b - a) <= max(b / 20_000, 1000) }

    /// Routes a generator or mux to one of its sources.
    public mutating func setParent(clock id: UInt32, input: Int) -> DriverStatus {
        guard input >= 0, input < 64 else { return fail(.parent, .invalidArgument, Int(id)) }
        return reparent(id, ClockRef.input | UInt16(input))
    }

    public mutating func setParent(clock id: UInt32, parent: UInt32) -> DriverStatus {
        guard let p = index(parent) else { return fail(.parent, .invalidArgument, Int(id)) }
        return reparent(id, UInt16(p))
    }

    mutating func reparent(_ id: UInt32, _ p: UInt16) -> DriverStatus {
        guard var i = index(id) else { return fail(.lookup, .invalidArgument, Int(id)) }
        while model.nodes[i].kind == .branch || model.nodes[i].kind == .divider {
            guard ClockRef.isClock(model.nodes[i].parent) else { break }
            i = Int(model.nodes[i].parent)
        }
        let c = model.nodes[i]
        guard c.kind == .root || c.kind == .mux, let sel = model.select(c, p) else { return fail(.parent, .invalidArgument, i, c.reg) }
        guard !locked(c), !(c.kind == .root && slotted(c)) else { return fail(.parent, .denied, i, c.reg) }
        observe(i)
        if source(i) == p { return .success }
        if c.kind == .mux {
            if c.marked(ClockState.live) {
                let s = acquire(p)
                guard s == .success else { return s }
            }
            mod(c.reg, ClockBlock.mask(c.width), UInt32(sel))
            if c.marked(ClockState.live) { _ = release(c.held); model.nodes[i].held = p }
            return .success
        }
        var g = rootConfig(i)
        g.cfg = (g.cfg & ~0x700) | UInt32(sel) << 8
        return apply(i, g)
    }

    // MARK: Resets

    public mutating func setReset(_ reset: UInt32, asserted: Bool) -> DriverStatus {
        guard Int(reset) < model.resets.count, model.resets[Int(reset)].present else { return fail(.reset, .invalidArgument, Int(reset)) }
        let r = model.resets[Int(reset)], b = ClockBlock.bit(r.bit)
        if asserted && r.locked && policy.keepLocked { return fail(.reset, .denied, Int(reset), r.reg) }
        mod(r.reg, b, asserted ? b : 0)
        _ = rd(r.reg)
        return .success
    }

    public mutating func isAsserted(_ reset: UInt32) -> Bool? {
        guard Int(reset) < model.resets.count, model.resets[Int(reset)].present else { return nil }
        let r = model.resets[Int(reset)]
        return rd(r.reg) & ClockBlock.bit(r.bit) != 0
    }

    // MARK: Survey

    /// Reports the state of every switchable clock and domain without
    /// writing a register or changing what the block remembers.
    public mutating func survey(includeOff: Bool = false, _ body: (ClockSurveyEntry) -> Void) {
        var i = 0
        while i < model.domains.count {
            let d = model.domains[i]
            if d.present {
                let on = domainOn(d)
                if on || includeOff {
                    let inherited = d.state & ClockState.seen != 0 ? d.state & ClockState.inherited != 0 : on
                    var seen = d
                    if inherited { seen.state |= ClockState.inherited }
                    body(ClockSurveyEntry(id: UInt32(i), name: model.name(d.nameAt, d.nameLength), isDomain: true, kind: .absent,
                                          on: on, hertz: 0, users: Int(d.users), kept: kept(seen), register: d.reg, value: rd(d.reg)))
                }
            }
            i += 1
        }
        i = 0
        while i < model.nodes.count {
            var c = model.nodes[i]
            if c.kind == .branch || c.kind == .gate || c.kind == .pll || c.kind == .root || c.kind == .phyMux {
                let on = running(i)
                if on || includeOff {
                    if !c.marked(ClockState.seen) && on {
                        if c.kind != .root || rootInUse(i) { c.state |= ClockState.inherited }
                    }
                    let hz = hertz(UInt16(i))
                    body(ClockSurveyEntry(id: UInt32(i), name: model.name(c.nameAt, c.nameLength), isDomain: false, kind: c.kind,
                                          on: on, hertz: hz, users: Int(c.users), kept: kept(c), register: c.reg, value: rd(c.reg)))
                }
            }
            i += 1
        }
    }

    /// One line per running clock and domain.
    public mutating func describe(into w: inout TextWriter, includeOff: Bool = false) {
        w.text("clocks "); w.text(name); w.byte(10)
        var out = w
        survey(includeOff: includeOff) { e in
            out.text(e.isDomain ? "domain " : "clock "); out.decimal(UInt64(e.id)); out.byte(32)
            out.raw(e.name); out.text(e.on ? " on" : " off")
            if !e.isDomain { out.byte(32); out.text(e.kind.label); out.kv("hz", e.hertz) }
            if e.users > 0 { out.kv("users", e.users) }
            if e.kept { out.text(" kept") }
            out.kv("reg", hex: UInt64(e.register)); out.kv("value", hex: UInt64(e.value))
            out.byte(10)
        }
        w = out
        if fault.count > 0 { fault.describe(&w) }
    }
}

/// A clock block at a stable address, for handing to several consumers.
public struct ClockShared<R: RegisterAccess, C: DriverClock>: ClockController, ResetController, PowerDomainController {
    public let block: UnsafeMutablePointer<ClockBlock<R, C>>
    public init(_ block: UnsafeMutablePointer<ClockBlock<R, C>>) { self.block = block }
    public func enable(clock: UInt32) -> DriverStatus { block.pointee.enable(clock: clock) }
    public func disable(clock: UInt32) -> DriverStatus { block.pointee.disable(clock: clock) }
    public func rate(clock: UInt32) -> UInt64? { block.pointee.rate(clock: clock) }
    public func setRate(clock: UInt32, hertz: UInt64) -> UInt64? { block.pointee.setRate(clock: clock, hertz: hertz) }
    public func setReset(_ reset: UInt32, asserted: Bool) -> DriverStatus { block.pointee.setReset(reset, asserted: asserted) }
    public func isAsserted(_ reset: UInt32) -> Bool? { block.pointee.isAsserted(reset) }
    public func setPowered(domain: UInt32, _ powered: Bool) -> DriverStatus { block.pointee.setPowered(domain: domain, powered) }
    public func isPowered(domain: UInt32) -> Bool? { block.pointee.isPowered(domain: domain) }
}

/// Register access for a serial engine driver that always selects slot 0.
/// Writes to the engine's clock select register land on `slot` instead.
public struct ClockSlotWindow<R: RegisterAccess>: RegisterAccess {
    public var inner: R
    public var slot: UInt8
    public init(_ inner: R, slot: UInt8) { self.inner = inner; self.slot = slot & 7 }
    public var apertureByteCount: UInt64 { inner.apertureByteCount }
    public mutating func read32(_ o: UInt64) -> UInt32 { inner.read32(o) }
    public mutating func write32(_ v: UInt32, _ o: UInt64) { inner.write32(o == 0x7c ? UInt32(slot) : v, o) }
    public mutating func barrier() { inner.barrier() }
    public mutating func relax() { inner.relax() }
}
