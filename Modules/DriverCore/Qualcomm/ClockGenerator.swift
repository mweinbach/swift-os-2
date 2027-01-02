/// Settings of a root clock generator. `n` is zero when the fractional
/// divider is bypassed.
struct ClockRootConfig {
    var cfg: UInt32
    var m: UInt32 = 0
    var n: UInt32 = 0
    var select: UInt8 { UInt8((cfg >> 8) & 7) }
}

extension ClockBlock {
    static func divide(_ parent: UInt64, _ g: ClockRootConfig) -> UInt64 {
        var r = parent
        let h = UInt64(g.cfg & 0x1f)
        if h > 0 { r = r * 2 / (h + 1) }
        if g.n > 0 { r = r * UInt64(g.m) / UInt64(g.n) }
        return r
    }

    static func decode(_ cfg: UInt32, _ m: UInt32, _ n: UInt32, _ width: UInt8) -> ClockRootConfig {
        var g = ClockRootConfig(cfg: cfg)
        if width > 0 && cfg & 0x3000 != 0 {
            let k = mask(width)
            g.m = m & k
            g.n = (~n & k) + g.m
        }
        return g
    }

    static func encode(_ c: ClockNode, base: UInt32, select: UInt8, halving: UInt8, m: UInt32, n: UInt32) -> ClockRootConfig {
        var g = ClockRootConfig(cfg: (base & ~0x10_371f) | UInt32(halving & 0x1f) | UInt32(select & 7) << 8)
        if c.width > 0 && n > 0 && m != n { g.cfg |= 0x2000; g.m = m; g.n = n }
        if c.has(ClockFlag.hwControl) { g.cfg |= 1 << 20 }
        return g
    }

    mutating func slotted(_ c: ClockNode) -> Bool { c.has(ClockFlag.slots) && rd(c.reg + 0x14) & 1 != 0 }

    mutating func slotConfig(_ c: ClockNode, _ s: Int) -> ClockRootConfig {
        let o = c.reg + UInt32(s & 7) * 4
        let cfg = rd(o + 0x1c)
        guard c.width > 0, cfg & 0x3000 != 0 else { return ClockRootConfig(cfg: cfg) }
        let m = rd(o + 0x5c), n = rd(o + 0x9c)
        return ClockBlock.decode(cfg, m, n, c.width)
    }

    mutating func liveSlot(_ c: ClockNode) -> Int { Int((rd(c.reg + 0x14) >> 1) & 7) }

    mutating func rootConfig(_ i: Int) -> ClockRootConfig {
        let c = model.nodes[i]
        if slotted(c) {
            let s = c.marked(ClockState.chose) ? Int(c.slot) : liveSlot(c)
            return slotConfig(c, s)
        }
        if c.marked(ClockState.parked) { return ClockRootConfig(cfg: c.saved, m: UInt32(c.savedM), n: UInt32(c.savedN)) }
        let cfg = rd(c.reg + 4)
        guard c.width > 0, cfg & 0x3000 != 0 else { return ClockRootConfig(cfg: cfg) }
        let m = rd(c.reg + 8), n = rd(c.reg + 0xc)
        return ClockBlock.decode(cfg, m, n, c.width)
    }

    func park(_ i: Int, _ g: ClockRootConfig) {
        model.nodes[i].saved = g.cfg
        model.nodes[i].savedM = UInt16(truncatingIfNeeded: g.m)
        model.nodes[i].savedN = UInt16(truncatingIfNeeded: g.n)
        model.nodes[i].state |= ClockState.parked
    }

    /// Shared generators change settings only while forced on, and rest on
    /// the crystal while idle. Generators fed by a PHY are written directly.
    func shared(_ c: ClockNode) -> Bool { !c.has(ClockFlag.halving | ClockFlag.fractional) }

    mutating func commit(_ i: Int, _ g: ClockRootConfig) -> DriverStatus {
        let c = model.nodes[i]
        let forced = shared(c) && rd(c.reg) & 2 == 0
        if forced {
            mod(c.reg, 0, 2)
            guard wait(c.reg, 1 << 31, 0, 1000) else {
                let s = failAt(.rootStart, i, c.reg)
                mod(c.reg, 2, 0)
                return s
            }
        }
        if c.width > 0 && g.n > g.m {
            let k = ClockBlock.mask(c.width), rest = g.n - g.m
            let duty = max(min(g.n, rest * 2), g.m)
            mod(c.reg + 8, k, g.m & k)
            mod(c.reg + 0xc, k, ~rest & k)
            mod(c.reg + 0x10, k, ~duty & k)
        }
        wr(g.cfg, c.reg + 4)
        mod(c.reg, 0, 1)
        let ok = wait(c.reg, 1, 0, 1000)
        let s = ok ? DriverStatus.success : failAt(.rootUpdate, i, c.reg)
        if forced { mod(c.reg, 2, 0) }
        return s
    }

    mutating func startRoot(_ i: Int) -> DriverStatus {
        let c = model.nodes[i]
        guard c.marked(ClockState.parked) else { return .success }
        let s = commit(i, rootConfig(i))
        if s == .success { model.nodes[i].state &= ~ClockState.parked }
        return s
    }

    mutating func parkRoot(_ i: Int) -> DriverStatus {
        let c = model.nodes[i]
        guard shared(c), !c.marked(ClockState.parked) else { return .success }
        let g = rootConfig(i)
        let safe = model.sources[Int(c.map)].select
        park(i, g)
        if g.cfg & 0x371f == UInt32(safe) << 8 { return .success }
        _ = commit(i, ClockRootConfig(cfg: UInt32(safe) << 8))
        return .success
    }

    mutating func apply(_ i: Int, _ g: ClockRootConfig) -> DriverStatus {
        let c = model.nodes[i]
        guard c.marked(ClockState.live) else {
            // A generator firmware runs keeps serving its other users.
            if shared(c) && !c.marked(ClockState.inherited) { park(i, g); return .success }
            if shared(c) {
                let s = acquire(model.source(c, g.select))
                guard s == .success else { return s }
            }
            return commit(i, g)
        }
        let p = model.source(c, g.select)
        let moved = p != c.held
        if moved {
            let s = acquire(p)
            guard s == .success else { return s }
        }
        let s = commit(i, g)
        guard s == .success else { if moved { _ = release(p) }; return s }
        if moved {
            model.nodes[i].held = p
            // A source firmware chose stays as it was.
            if !(policy.keepInherited && c.marked(ClockState.inherited)) { _ = release(c.held) }
        }
        return s
    }

    mutating func tuneRoot(_ i: Int, _ want: UInt64) -> UInt64? {
        let c = model.nodes[i]
        observe(i)
        if slotted(c) {
            guard let s = chooseSlot(i, want, 1) else { fail(.rate, .unsupported, i, c.reg); return nil }
            return s.hertz
        }
        if locked(c) {
            let now = hertz(UInt16(i))
            if ClockBlock.near(now, want) { return now }
            fail(.rate, .denied, i, c.reg)
            return nil
        }
        let now = rootConfig(i)
        if !shared(c) { return tunePHYRoot(i, now, want) }

        var pick = -1, k = 0
        let base = Int(c.table), n = Int(c.tableCount)
        if c.has(ClockFlag.floor) {
            while k < n && UInt64(model.rates[base + k].hertz) <= want + want / 50_000 { pick = k; k += 1 }
        } else {
            while k < n && UInt64(model.rates[base + k].hertz) + want / 50_000 < want { k += 1 }
            pick = min(k, n - 1)
        }
        guard pick >= 0 else { fail(.rate, .invalidArgument, i, c.reg); return nil }
        let r = model.rates[base + pick]
        let target = UInt64(r.hertz)
        if policy.holdInheritedRates && c.marked(ClockState.inherited) {
            let cur = hertz(UInt16(i))
            if cur > 0 && (target < cur || ClockBlock.near(cur, target)) { return cur }
        }
        let p = model.source(c, r.select)
        let g = ClockBlock.encode(c, base: now.cfg, select: r.select, halving: r.halving, m: UInt32(r.m), n: UInt32(r.n))
        if tunable(p) {
            var need = target
            if r.halving > 0 { need = need * UInt64(r.halving + 1) / 2 }
            if r.n > 0 { need = need * UInt64(r.n) / UInt64(r.m) }
            guard tune(p, need) != nil else { return nil }
        }
        guard apply(i, g) == .success else { return nil }
        let got = nominal(c, ClockBlock.divide(hertz(p), g))
        return got > 0 ? got : target
    }

    /// The rates `setRate` can give clock `id` through the generator
    /// behind it. Empty when that generator cannot be retuned.
    public mutating func tunableRate(_ id: UInt32, _ n: Int) -> UInt64? {
        guard let i = index(id), n >= 0 else { return nil }
        var r = UInt16(i), d: UInt64 = 1
        while ClockRef.isClock(r) {
            let k = Int(r), c = model.nodes[k]
            switch c.kind {
            case .branch, .gate:
                guard c.has(ClockFlag.propagate) else { return nil }
            case .divider:
                guard !c.has(ClockFlag.writable), c.has(ClockFlag.propagate) else { return nil }
                d *= divisor(c)
            case .root:
                guard !slotted(c), !locked(c), shared(c), n < Int(c.tableCount) else { return nil }
                observe(k)
                let t = UInt64(model.rates[Int(c.table) + n].hertz)
                if policy.holdInheritedRates && c.marked(ClockState.inherited) {
                    let cur = hertz(r)
                    if cur > 0 && t < cur && !ClockBlock.near(cur, t) { return 0 }
                }
                return t / d
            default: return nil
            }
            r = c.parent
        }
        return nil
    }

    /// Consumers compare rates exactly, so rounding error from a PLL
    /// fraction is folded back onto the table entry.
    func nominal(_ c: ClockNode, _ r: UInt64) -> UInt64 {
        var k = 0
        while k < Int(c.tableCount) {
            let t = UInt64(model.rates[Int(c.table) + k].hertz)
            if (r > t ? r - t : t - r) <= t / 50_000 { return t }
            k += 1
        }
        return r
    }

    func tunable(_ r: UInt16) -> Bool {
        var p = r
        while ClockRef.isClock(p) {
            let c = model.nodes[Int(p)]
            if c.kind == .pll { return c.has(ClockFlag.tunable) }
            guard c.kind == .divider, c.has(ClockFlag.propagate) else { return false }
            p = c.parent
        }
        return false
    }

    mutating func tunePHYRoot(_ i: Int, _ now: ClockRootConfig, _ want: UInt64) -> UInt64? {
        let c = model.nodes[i], p = model.source(c, now.select)
        if c.has(ClockFlag.halving) && ClockRef.isInput(p) && model.inputs[Int(p & 0x3f)].follows {
            model.inputs[Int(p & 0x3f)].hertz = want
        }
        let src = hertz(p)
        guard src > 0 else { fail(.rate, .notReady, i, c.reg, now.cfg); return nil }
        let g: ClockRootConfig
        if c.has(ClockFlag.halving) {
            let halves = (src * 2 + want - 1) / want
            guard halves >= 2 || ClockBlock.near(src, want) else { fail(.rate, .invalidArgument, i, c.reg, now.cfg); return nil }
            g = ClockBlock.encode(c, base: now.cfg, select: now.select, halving: UInt8(min(max(halves, 2) - 1, 31)), m: 0, n: 0)
        } else {
            guard want <= src || ClockBlock.near(src, want) else { fail(.rate, .invalidArgument, i, c.reg, now.cfg); return nil }
            let f = ClockBlock.fraction(min(want, src), src, limit: UInt64(ClockBlock.mask(c.width)))
            guard f.m > 0 else { fail(.rate, .invalidArgument, i, c.reg, now.cfg); return nil }
            g = ClockBlock.encode(c, base: now.cfg, select: now.select, halving: 1, m: UInt32(f.m), n: UInt32(f.n))
        }
        guard apply(i, g) == .success else { return nil }
        return ClockBlock.divide(src, g)
    }

    /// The closest fraction to a/b whose terms fit in `limit`, found by
    /// continued fractions.
    static func fraction(_ a: UInt64, _ b: UInt64, limit: UInt64) -> (m: UInt64, n: UInt64) {
        var x = a, y = b
        var m0: UInt64 = 0, n0: UInt64 = 1, m1: UInt64 = 1, n1: UInt64 = 0
        var steps = 0
        while y != 0 && steps < 64 {
            let q = x / y
            let m2 = q * m1 + m0, n2 = q * n1 + n0
            if m2 > limit || n2 > limit {
                // Take the largest partial step that still fits.
                var t = q
                if m1 > 0 { t = min(t, (limit - m0) / m1) }
                if n1 > 0 { t = min(t, (limit - n0) / n1) }
                if t * 2 >= q && t > 0 { return (t * m1 + m0, t * n1 + n0) }
                break
            }
            m0 = m1; n0 = n1; m1 = m2; n1 = n2
            let r = x % y
            x = y; y = r
            steps += 1
        }
        return (m1, n1)
    }

    // MARK: Firmware-managed slots

    /// Finds the generator behind `id` and the division on the way.
    mutating func generator(_ id: UInt32) -> (Int, UInt64)? {
        guard var i = index(id) else { return nil }
        var d: UInt64 = 1
        while model.nodes[i].kind != .root {
            let c = model.nodes[i]
            guard c.kind == .branch || c.kind == .divider, ClockRef.isClock(c.parent) else { return nil }
            if c.kind == .divider { d *= divisor(c) }
            i = Int(c.parent)
        }
        return (i, d)
    }

    mutating func slotRate(_ i: Int, _ s: Int) -> UInt64 {
        let c = model.nodes[i], g = slotConfig(c, s)
        return nominal(c, ClockBlock.divide(hertz(model.source(c, g.select)), g))
    }

    /// Whether firmware fixed this clock's rates, so that the consumer
    /// picks one by writing a slot number to its own select register.
    public mutating func hasSlots(clock id: UInt32) -> Bool {
        guard let (i, _) = generator(id) else { return false }
        return slotted(model.nodes[i])
    }

    /// The rate slot `slot` (0 to 7) gives this clock.
    public mutating func slotRate(clock id: UInt32, slot: Int) -> UInt64? {
        guard slot >= 0, slot < 8, let (i, d) = generator(id), slotted(model.nodes[i]) else { return nil }
        let r = slotRate(i, slot) / d
        return r > 0 ? r : nil
    }

    /// The slot chosen by the last rate request, or else the one running.
    public mutating func slot(clock id: UInt32) -> ClockSlot? {
        guard let (i, d) = generator(id), slotted(model.nodes[i]) else { return nil }
        let c = model.nodes[i]
        let s = c.marked(ClockState.chose) ? Int(c.slot) : liveSlot(c)
        return ClockSlot(slot: UInt8(s), hertz: slotRate(i, s) / d)
    }

    /// Picks the slowest slot at or above `hertz`, or the fastest one.
    public mutating func chooseSlot(clock id: UInt32, hertz: UInt64) -> ClockSlot? {
        guard hertz > 0, let (i, d) = generator(id), slotted(model.nodes[i]) else { return nil }
        return chooseSlot(i, hertz, d)
    }

    /// Records a slot the consumer picked itself.
    public mutating func selectSlot(clock id: UInt32, slot: Int) -> DriverStatus {
        guard slotRate(clock: id, slot: slot) != nil, let (i, _) = generator(id) else { return .invalidArgument }
        model.nodes[i].slot = UInt8(slot)
        model.nodes[i].state |= ClockState.chose
        return .success
    }

    mutating func chooseSlot(_ i: Int, _ want: UInt64, _ d: UInt64) -> ClockSlot? {
        var best = -1, bestRate: UInt64 = 0, s = 0
        while s < 8 {
            let r = slotRate(i, s) / d
            if r > 0 {
                let fits = r >= want || ClockBlock.near(r, want), had = bestRate >= want || ClockBlock.near(bestRate, want)
                if best < 0 || (fits && (!had || r < bestRate)) || (!fits && !had && r > bestRate) { best = s; bestRate = r }
            }
            s += 1
        }
        guard best >= 0 else { return nil }
        model.nodes[i].slot = UInt8(best)
        model.nodes[i].state |= ClockState.chose
        return ClockSlot(slot: UInt8(best), hertz: bestRate)
    }

    mutating func holdSlotSources(_ i: Int, _ on: Bool) -> DriverStatus {
        let c = model.nodes[i]
        var used: UInt32 = 0, s = 0
        while s < 8 { used |= 1 << UInt32(slotConfig(c, s).select); s += 1 }
        var sel: UInt8 = 0
        while sel < 8 {
            if used & (1 << UInt32(sel)) != 0 {
                let p = model.source(c, sel)
                if on {
                    let st = acquire(p)
                    if st != .success {
                        var k: UInt8 = 0
                        while k < sel { if used & (1 << UInt32(k)) != 0 { _ = release(model.source(c, k)) }; k += 1 }
                        return st
                    }
                } else { _ = release(p) }
            }
            sel += 1
        }
        return .success
    }
}
