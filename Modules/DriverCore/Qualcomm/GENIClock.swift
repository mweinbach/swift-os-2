/// One source rate and the divider applied to it inside the engine.
public struct GENIClockChoice: Equatable {
    public var slot: UInt8
    public var sourceHertz: UInt32
    public var divider: UInt32
    public init(slot: UInt8 = 0, sourceHertz: UInt32, divider: UInt32 = 1) {
        self.slot = slot; self.sourceHertz = sourceHertz; self.divider = divider
    }
    public var hertz: UInt32 { divider == 0 ? 0 : sourceHertz / divider }
}

/// An engine clock whose generator the platform retunes on demand.
public struct GENIClockTuner {
    var rates = [16 of UInt32](repeating: 0)
    public private(set) var count = 0
    let id: UInt32
    /// Sets the rate and returns what was reached, or 0.
    let tune: @convention(c) (UInt32, UInt32) -> UInt32

    public init(id: UInt32, tune: @convention(c) (UInt32, UInt32) -> UInt32) { self.id = id; self.tune = tune }

    public mutating func offer(_ hertz: UInt32) {
        guard hertz > 0, count < 16 else { return }
        rates[count] = hertz; count += 1
    }

    /// The closest output to `want`, preferring the slower source on a tie.
    public func nearest(_ want: UInt32) -> GENIClockChoice? {
        var best: GENIClockChoice?, miss = UInt32.max, i = 0
        while i < count {
            if let c = GENIClockTable(fixed: rates[i]).nearest(want) {
                let m = c.hertz > want ? c.hertz - want : want - c.hertz
                if m < miss || (m == miss && c.sourceHertz < (best?.sourceHertz ?? 0)) { best = c; miss = m }
            }
            i += 1
        }
        return best
    }

    func set(_ hertz: UInt32) -> UInt32 { tune(id, hertz) }
}

/// The rates an engine clock offers. With dynamic selection on, firmware
/// fixes up to eight rates and the engine picks one through its select
/// register. Otherwise there is a single rate in slot 0.
public struct GENIClockTable {
    var rates = [8 of UInt32](repeating: 0)
    public private(set) var selectable = false
    /// The slot the generator was running when read.
    public private(set) var current: UInt8 = 0

    public init() {}
    public init(fixed hertz: UInt32) { rates[0] = hertz }

    public func rate(_ slot: Int) -> UInt32 { slot >= 0 && slot < 8 ? rates[slot] : 0 }

    public mutating func set(_ slot: Int, hertz: UInt32) {
        guard slot >= 0 && slot < 8 else { return }
        rates[slot] = hertz; selectable = true
    }

    /// The slot running exactly `hertz`.
    public func exact(_ hertz: UInt32) -> GENIClockChoice? {
        var i = 0
        while i < 8 {
            if hertz > 0 && rates[i] == hertz { return GENIClockChoice(slot: UInt8(i), sourceHertz: hertz) }
            i += 1
        }
        return nil
    }

    /// The fastest output not above `limit`, preferring the slower source on a tie.
    public func atMost(_ limit: UInt32) -> GENIClockChoice? {
        guard limit > 0 else { return nil }
        var best: GENIClockChoice?, i = 0
        while i < 8 {
            let r = rates[i]
            if r > 0 {
                let d = (r - 1) / limit + 1
                let c = GENIClockChoice(slot: UInt8(i), sourceHertz: r, divider: d)
                if d < 4096 {
                    if let b = best {
                        if c.hertz > b.hertz || (c.hertz == b.hertz && r < b.sourceHertz) { best = c }
                    } else { best = c }
                }
            }
            i += 1
        }
        return best
    }

    /// The output closest to `want`, preferring the slower source on a tie.
    public func nearest(_ want: UInt32) -> GENIClockChoice? {
        guard want > 0 else { return nil }
        var best: GENIClockChoice?, miss = UInt32.max, i = 0
        while i < 8 {
            let r = rates[i]
            let d = UInt32((UInt64(r) + UInt64(want) / 2) / UInt64(want))
            if d >= 1 && d < 4096 {
                let c = GENIClockChoice(slot: UInt8(i), sourceHertz: r, divider: d)
                let m = c.hertz > want ? c.hertz - want : want - c.hertz
                if m < miss || (m == miss && r < (best?.sourceHertz ?? 0)) { best = c; miss = m }
            }
            i += 1
        }
        return best
    }

    /// Output of a root clock generator from its configuration words.
    static func decode(_ cfg: UInt32, _ m: UInt32, _ n: UInt32, post: UInt64) -> UInt32 {
        var r: UInt64
        switch (cfg >> 8) & 7 {
        case 0: r = 19_200_000
        case 1: r = 600_000_000
        case 4: r = 1_066_000_000
        case 6: r = 300_000_000
        default: return 0
        }
        let div = UInt64(cfg & 0x1f)
        if div > 0 { r = r * 2 / (div + 1) }
        if (cfg >> 12) & 3 != 0 {
            let num = UInt64(m & 0xffff), den = UInt64(~n & 0xffff) + num
            guard num > 0, num <= den else { return 0 }
            r = r * num / den
        }
        return UInt32(clamping: r / max(post, 1))
    }

    /// Reads the generator whose command register is at `offset`.
    public init?<R: RegisterAccess>(generator g: inout R, at offset: UInt64, postDivider: UInt32 = 1) {
        guard offset & 3 == 0, offset <= g.apertureByteCount, g.apertureByteCount - offset >= 0xbc, postDivider > 0 else { return nil }
        let post = UInt64(postDivider), ctl = g.read32(offset + 0x14)
        if ctl & 1 == 0 {
            rates[0] = GENIClockTable.decode(g.read32(offset + 4), g.read32(offset + 8), g.read32(offset + 0xc), post: post)
            return
        }
        selectable = true
        current = UInt8((ctl >> 1) & 7)
        var i = 0
        while i < 8 {
            let o = offset + UInt64(i * 4)
            rates[i] = GENIClockTable.decode(g.read32(o + 0x1c), g.read32(o + 0x5c), g.read32(o + 0x9c), post: post)
            i += 1
        }
    }

    static let glymurGenerators: [8 of UInt32] = [0x14, 0x150, 0x7a0, 0x8d0, 0x2b4, 0x3f0, 0x66c, 0x540]
    // Engines 2, 3 and 6 sit behind a fixed divider.
    static let glymurDividers: [8 of UInt32] = [0, 0, 0x28c, 0x2a0, 0, 0, 0x52c, 0]

    /// Reads the clock of the Glymur engine at physical address `engine`
    /// from the global clock controller.
    public static func glymur<R: RegisterAccess>(gcc: inout R, engine: UInt64) -> GENIClockTable? {
        guard engine & 0x3fff == 0 else { return nil }
        let base: UInt64
        switch engine & ~0x1_ffff {
        case 0xb8_0000: base = 0x28000
        case 0xa8_0000: base = 0xb3000
        case 0x88_0000: base = 0xb4000
        default: return nil
        }
        let i = Int((engine >> 14) & 7), d = UInt64(glymurDividers[i])
        guard gcc.apertureByteCount >= base + 0x1000 else { return nil }
        let post = d == 0 ? 1 : (gcc.read32(base + d) & 0xf) + 1
        return GENIClockTable(generator: &gcc, at: base + UInt64(glymurGenerators[i]), postDivider: post)
    }
}
