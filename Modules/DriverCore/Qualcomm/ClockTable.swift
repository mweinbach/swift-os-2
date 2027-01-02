// Hardware description of one Qualcomm clock controller, decoded from text
// into caller-owned storage.

/// Walks a text table of space-separated fields, one record per line.
struct ClockText {
    let text: UnsafeRawBufferPointer
    var at = 0
    var end = 0
    var ok = true
    var line = 0

    init(_ text: UnsafeRawBufferPointer) { self.text = text }

    /// Moves to the next non-empty line.
    mutating func nextLine() -> Bool {
        at = end
        while at < text.count {
            var e = at
            while e < text.count && text[e] != 10 { e += 1 }
            end = e + 1
            line += 1
            skip()
            if at < limit { return true }
            at = end
        }
        return false
    }

    var limit: Int { min(end, text.count) }
    var done: Bool { var c = self; c.skip(); return c.at >= c.limit }

    mutating func skip() {
        while at < limit && (text[at] == 32 || text[at] == 10 || text[at] == 9) { at += 1 }
    }

    mutating func word() -> UnsafeRawBufferPointer {
        skip()
        let s = at
        while at < limit && text[at] != 32 && text[at] != 10 { at += 1 }
        if at == s { ok = false }
        return Bytes.part(text, s, at - s)
    }

    /// The next piece of a word split at `separator`.
    mutating func piece(_ separator: UInt8) -> UnsafeRawBufferPointer {
        skip()
        let s = at
        while at < limit && text[at] != 32 && text[at] != 10 && text[at] != separator { at += 1 }
        let p = Bytes.part(text, s, at - s)
        if at < limit && text[at] == separator { at += 1 }
        if p.count == 0 { ok = false }
        return p
    }

    var morePieces: Bool { at > 0 && at <= limit && text[at - 1] == 58 }

    static func parse(_ w: UnsafeRawBufferPointer) -> UInt64? {
        var i = 0, base: UInt64 = 10, v: UInt64 = 0
        if w.count > 2 && w[0] == 48 && w[1] == 120 { i = 2; base = 16 }
        guard w.count > i else { return nil }
        while i < w.count {
            let c = w[i]
            let d: UInt64
            if c >= 48 && c <= 57 { d = UInt64(c - 48) }
            else if base == 16 && c >= 97 && c <= 102 { d = UInt64(c - 87) }
            else { return nil }
            guard v <= (UInt64(UInt32.max) * 16 - d) / base else { return nil }
            v = v * base + d
            i += 1
        }
        return v
    }

    mutating func value(_ w: UnsafeRawBufferPointer, max limit: UInt64 = 0xffff_ffff) -> UInt64 {
        guard let v = ClockText.parse(w), v <= limit else { ok = false; return 0 }
        return v
    }

    mutating func num(_ limit: UInt64 = 0xffff_ffff) -> UInt32 { let w = word(); return UInt32(truncatingIfNeeded: value(w, max: limit)) }
    mutating func reg() -> UInt32 {
        let r = num(0x0fff_fffc)
        if r & 3 != 0 { ok = false }
        return r
    }
    mutating func optional(_ limit: UInt64) -> UInt32? {
        let w = word()
        return ClockText.isDash(w) ? nil : UInt32(truncatingIfNeeded: value(w, max: limit))
    }

    static func isDash(_ w: UnsafeRawBufferPointer) -> Bool { w.count == 1 && w[0] == 45 }

    mutating func ref() -> UInt16 {
        let w = word()
        return ref(w)
    }

    mutating func ref(_ w: UnsafeRawBufferPointer) -> UInt16 {
        if ClockText.isDash(w) { return ClockRef.none }
        if w.count > 1 && w[0] == 105 { return ClockRef.input | UInt16(value(Bytes.rest(w, from: 1), max: 63)) }
        return UInt16(value(w, max: UInt64(ClockRef.limit - 1)))
    }

    /// Each letter in `known` maps to the bit of its position.
    mutating func flags(_ known: StaticString) -> UInt16 {
        let w = word(), k = Bytes.view(known)
        if ClockText.isDash(w) { return 0 }
        var f: UInt16 = 0, i = 0
        while i < w.count {
            var j = 0
            while j < k.count && k[j] != w[i] { j += 1 }
            if j == k.count || j > 15 { ok = false } else { f |= 1 << UInt16(j) }
            i += 1
        }
        return f
    }
}

enum ClockRef {
    static var none: UInt16 { 0xffff }
    static var input: UInt16 { 0x8000 }
    static var limit: Int { 2048 }
    static func isClock(_ r: UInt16) -> Bool { r < 0x8000 }
    static func isInput(_ r: UInt16) -> Bool { r & 0xffc0 == 0x8000 }
}

public enum ClockKind: UInt8 {
    case absent, branch, gate, root, divider, mux, phyMux, pll

    public var label: StaticString {
        switch self {
        case .absent: return "absent"
        case .branch: return "branch"
        case .gate: return "gate"
        case .root: return "root"
        case .divider: return "divider"
        case .mux: return "mux"
        case .phyMux: return "phy-mux"
        case .pll: return "pll"
        }
    }
}

/// Static and runtime flags of a clock.
enum ClockFlag {
    // Every kind.
    static var keep: UInt16 { 1 << 0 }
    static var locked: UInt16 { 1 << 1 }
    static var propagate: UInt16 { 1 << 2 }
    // Branches.
    static var voted: UInt16 { 1 << 3 }
    static var skip: UInt16 { 1 << 4 }
    static var delay: UInt16 { 1 << 5 }
    static var autoGate: UInt16 { 1 << 6 }
    static var memCore: UInt16 { 1 << 7 }
    static var periph: UInt16 { 1 << 8 }
    // Generators.
    static var floor: UInt16 { 1 << 3 }
    static var slots: UInt16 { 1 << 4 }
    static var hwControl: UInt16 { 1 << 5 }
    static var halving: UInt16 { 1 << 6 }
    static var fractional: UInt16 { 1 << 7 }
    // Dividers.
    static var writable: UInt16 { 1 << 3 }
    static var postDivider: UInt16 { 1 << 4 }
    // PLLs.
    static var tunable: UInt16 { 1 << 3 }
    static var integer: UInt16 { 1 << 4 }
    static var pllVoted: UInt16 { 1 << 5 }
}

enum ClockState {
    static var seen: UInt8 { 1 }
    static var inherited: UInt8 { 2 }
    static var parked: UInt8 { 4 }
    static var configured: UInt8 { 8 }
    static var chose: UInt8 { 16 }
    static var live: UInt8 { 32 }
}

struct ClockNode {
    var nameAt: UInt32 = 0
    var reg: UInt32 = 0
    var aux: UInt32 = 0
    var saved: UInt32 = 0
    var savedM: UInt16 = 0
    var savedN: UInt16 = 0
    var parent: UInt16 = ClockRef.none
    var held: UInt16 = ClockRef.none
    var map: UInt16 = 0
    var table: UInt16 = 0
    var flags: UInt16 = 0
    var users: UInt16 = 0
    var nameLength: UInt8 = 0
    var kind = ClockKind.absent
    var shift: UInt8 = 0
    var width: UInt8 = 0
    var mapCount: UInt8 = 0
    var tableCount: UInt8 = 0
    var state: UInt8 = 0
    var slot: UInt8 = 0

    func has(_ f: UInt16) -> Bool { flags & f != 0 }
    func marked(_ s: UInt8) -> Bool { state & s != 0 }
}

struct ClockSource { var ref: UInt16; var select: UInt8 }
struct ClockRate { var hertz: UInt32; var m: UInt16; var n: UInt16; var select: UInt8; var halving: UInt8 }
struct ClockSpan { var first: UInt16; var count: UInt8 }
struct ClockPLLSetup {
    var l: UInt32 = 0, alpha: UInt32 = 0
    var c0: UInt32 = 0, c1: UInt32 = 0, c2: UInt32 = 0, c3: UInt32 = 0
    var u0: UInt32 = 0, u1: UInt32 = 0
}
struct ClockInput {
    var hertz: UInt64 = 0
    var upstream: UInt32 = 0
    var linked = false
    /// A display link clock that runs at whatever rate its consumer asks.
    var follows = false
    /// The link input this pixel source is derived from, plus one.
    var derived: UInt8 = 0
}
struct ClockReset { var reg: UInt32 = 0; var bit: UInt8 = 0; var present = false; var locked = false }

enum ClockDomainFlag {
    static var keep: UInt16 { 1 << 0 }
    static var config: UInt16 { 1 << 1 }
    static var retain: UInt16 { 1 << 2 }
    static var votable: UInt16 { 1 << 3 }
    static var retention: UInt16 { 1 << 4 }
    static var hwAuto: UInt16 { 1 << 5 }
    static var hwTrigger: UInt16 { 1 << 6 }
    static var managed: UInt16 { 1 << 7 }
}

struct ClockDomain {
    var nameAt: UInt32 = 0
    var reg: UInt32 = 0
    var status: UInt32 = 0
    var collapse: UInt32 = 0
    var waits: UInt32 = 0
    var parent: UInt16 = ClockRef.none
    var flags: UInt16 = 0
    var users: UInt16 = 0
    var bit: UInt8 = 0
    var nameLength: UInt8 = 0
    var state: UInt8 = 0
    var present = false

    func has(_ f: UInt16) -> Bool { flags & f != 0 }
}

/// The description of one clock controller block.
///
/// Records, one per line. Numbers are decimal or `0x` hex, `-` means none,
/// and a source is a clock ID or `iN` for input N. Maps, rate lists, and
/// PLL setups are numbered from zero in the order they appear.
///
///     in <index> <hertz> [upstream clock]
///     link <index>
///     vco <index> <link index>
///     map <select>=<source> ...
///     rates <hertz>:<select>:<half divider>[:<m>:<n>] ...
///     setup <l> <alpha> <c0> <c1> <c2> <c3> <u0> <u1>
///     branch <id> <name> <status> <enable> <bit> <source> <flags>
///     gate <id> <name> <reg> <source> <flags>
///     root <id> <name> <reg> <mnd bits> <map> <rates> <flags>
///     div <id> <name> <reg> <shift> <bits> <source> <flags>
///     mux <id> <name> <reg> <bits> <map> <flags>
///     phy <id> <name> <reg> <source> <flags>
///     pll <id> <name> <reg> <vote> <bit> <source> <setup> <flags>
///     reset <id> <reg> <bit> <flags>
///     domain <id> <name> <reg> <status> <collapse> <bit> <waits> <parent> <flags>
///
/// Flags for every clock: k never off, x never changed, p passes rate
/// requests up. Branch: v voted, s no status check, d fixed delay, g
/// hardware gating, m and e hold core and peripheral memory on. Root: f
/// round down, q firmware-managed slots, h hardware control, l half
/// divider only, w fractional only. Divider: w writable, o PLL output.
/// PLL: t tunable, i integer only, v voted. Domain: k never off, c status
/// in the next register, f retain flops, v voted, r retention only, h
/// hardware control, t hardware control on request, g run by firmware.
public struct ClockTable {
    public let name: StaticString
    public let compatible: StaticString
    public let text: StaticString
    /// Bytes of the register block the table reaches.
    public let aperture: UInt64
    /// Arena bytes that suffice to load the table.
    public let storage: Int

    public init(name: StaticString, compatible: StaticString, aperture: UInt64, storage: Int, text: StaticString) {
        self.name = name; self.compatible = compatible; self.aperture = aperture; self.storage = storage; self.text = text
    }
}

struct ClockModel {
    let text: UnsafeRawBufferPointer
    var nodes: UnsafeMutableBufferPointer<ClockNode>
    var sources: FixedList<ClockSource>
    var rates: FixedList<ClockRate>
    var maps: FixedList<ClockSpan>
    var lists: FixedList<ClockSpan>
    var setups: FixedList<ClockPLLSetup>
    var inputs: UnsafeMutableBufferPointer<ClockInput>
    var resets: UnsafeMutableBufferPointer<ClockReset>
    var domains: UnsafeMutableBufferPointer<ClockDomain>
    var extent: UInt64 = 0
    var count = 0

    static func fill<T>(_ a: inout StorageArena, _ n: Int, _ v: T) -> UnsafeMutableBufferPointer<T> {
        let t = a.table(T.self, n)
        t.initialize(repeating: v)
        return t
    }

    /// `failure` receives the line that could not be decoded.
    init?(_ text: UnsafeRawBufferPointer, arena a: inout StorageArena, failure: inout Int) {
        guard text.count < 1 << 24 else { return nil }
        self.text = text
        var clocks = 0, resets = 0, domains = 0, inputs = 0
        var maps = 0, sources = 0, lists = 0, rates = 0, setups = 0
        var t = ClockText(text)
        while t.nextLine() {
            let tag = t.word()
            var words = 0
            var c = t
            while !c.done { _ = c.word(); words += 1 }
            if Bytes.equal(tag, "map") { maps += 1; sources += words }
            else if Bytes.equal(tag, "rates") { lists += 1; rates += words }
            else if Bytes.equal(tag, "setup") { setups += 1 }
            else {
                let id = Int(t.num(UInt64(ClockRef.limit - 1))) + 1
                if Bytes.equal(tag, "in") || Bytes.equal(tag, "link") || Bytes.equal(tag, "vco") { inputs = max(inputs, min(id, 64)) }
                else if Bytes.equal(tag, "reset") { resets = max(resets, id) }
                else if Bytes.equal(tag, "domain") { domains = max(domains, id) }
                else { clocks = max(clocks, id) }
            }
            guard t.ok, sources < 30000, rates < 30000 else { failure = t.line; return nil }
        }
        nodes = ClockModel.fill(&a, clocks, ClockNode())
        self.sources = FixedList(a.table(ClockSource.self, sources))
        self.rates = FixedList(a.table(ClockRate.self, rates))
        self.maps = FixedList(a.table(ClockSpan.self, maps))
        self.lists = FixedList(a.table(ClockSpan.self, lists))
        self.setups = FixedList(a.table(ClockPLLSetup.self, setups))
        self.inputs = ClockModel.fill(&a, inputs, ClockInput())
        self.resets = ClockModel.fill(&a, resets, ClockReset())
        self.domains = ClockModel.fill(&a, domains, ClockDomain())
        guard nodes.count == clocks, self.inputs.count == inputs, self.resets.count == resets,
              self.domains.count == domains, self.sources.capacity == sources, self.rates.capacity == rates,
              self.maps.capacity == maps, self.lists.capacity == lists, self.setups.capacity == setups
        else { failure = -1; return nil }

        t = ClockText(text)
        while t.nextLine() {
            decode(&t)
            guard t.ok, t.done else { failure = t.line; return nil }
        }
        guard acyclic() else { failure = -2; return nil }
    }

    mutating func reach(_ r: UInt32, _ n: UInt64 = 4) { extent = max(extent, UInt64(r) + n) }

    func offset(_ w: UnsafeRawBufferPointer) -> UInt32 {
        UInt32(truncatingIfNeeded: Int(bitPattern: w.baseAddress) &- Int(bitPattern: text.baseAddress))
    }

    func name(_ at: UInt32, _ n: UInt8) -> UnsafeRawBufferPointer { Bytes.part(text, Int(at), Int(n)) }

    mutating func decode(_ t: inout ClockText) {
        let tag = t.word()
        if Bytes.equal(tag, "in") {
            let i = Int(t.num(63))
            let w = t.word()
            let hz = t.value(w, max: 8_000_000_000)
            var input = ClockInput(hertz: hz)
            if !t.done { input.upstream = t.num(); input.linked = true }
            if t.ok && i < inputs.count { inputs[i] = input }
        } else if Bytes.equal(tag, "link") || Bytes.equal(tag, "vco") {
            let i = Int(t.num(63))
            guard i < inputs.count else { t.ok = false; return }
            if Bytes.equal(tag, "link") { inputs[i].follows = true }
            else {
                let l = Int(t.num(63))
                guard l < inputs.count, inputs[l].follows else { t.ok = false; return }
                inputs[i].derived = UInt8(l + 1)
            }
        } else if Bytes.equal(tag, "map") {
            let first = sources.count
            while !t.done && t.ok {
                let s = t.piece(61), r = t.piece(61)
                sources.append(ClockSource(ref: t.ref(r), select: UInt8(t.value(s, max: 15))))
            }
            let n = sources.count - first
            if n == 0 || n > 16 { t.ok = false; return }
            maps.append(ClockSpan(first: UInt16(first), count: UInt8(n)))
        } else if Bytes.equal(tag, "rates") {
            let first = rates.count
            var last: UInt32 = 0
            while !t.done && t.ok {
                var r = ClockRate(hertz: 0, m: 0, n: 0, select: 0, halving: 0)
                var w = t.piece(58); r.hertz = UInt32(t.value(w))
                w = t.piece(58); r.select = UInt8(t.value(w, max: 7))
                w = t.piece(58); r.halving = UInt8(t.value(w, max: 31))
                if t.morePieces {
                    w = t.piece(58); r.m = UInt16(t.value(w, max: 0xffff))
                    w = t.piece(58); r.n = UInt16(t.value(w, max: 0xffff))
                    if r.m == 0 || r.m > r.n { t.ok = false }
                }
                if r.hertz <= last { t.ok = false }
                last = r.hertz
                rates.append(r)
            }
            let n = rates.count - first
            if n == 0 || n > 255 { t.ok = false; return }
            lists.append(ClockSpan(first: UInt16(first), count: UInt8(n)))
        } else if Bytes.equal(tag, "setup") {
            var s = ClockPLLSetup()
            s.l = t.num(0xffff); s.alpha = t.num(0xffff)
            s.c0 = t.num(); s.c1 = t.num(); s.c2 = t.num(); s.c3 = t.num()
            s.u0 = t.num(); s.u1 = t.num()
            setups.append(s)
        } else if Bytes.equal(tag, "reset") {
            let i = Int(t.num(UInt64(ClockRef.limit - 1)))
            var r = ClockReset(reg: t.reg(), bit: UInt8(t.num(31)), present: true)
            r.locked = t.flags("x") != 0
            guard t.ok, !resets[i].present else { t.ok = false; return }
            resets[i] = r
            reach(r.reg)
        } else if Bytes.equal(tag, "domain") {
            let i = Int(t.num(UInt64(ClockRef.limit - 1)))
            var d = ClockDomain()
            let n = t.word()
            d.nameAt = offset(n); d.nameLength = UInt8(min(n.count, 255))
            d.reg = t.reg(); d.status = t.reg(); d.collapse = t.reg()
            d.bit = UInt8(t.num(31))
            d.waits = t.num(0xfff) << 12
            d.parent = t.ref()
            d.flags = t.flags("kcfvrhtg")
            d.present = true
            guard t.ok, !domains[i].present, !ClockRef.isInput(d.parent) else { t.ok = false; return }
            domains[i] = d
            reach(d.reg, 8); reach(d.status); reach(d.collapse)
        } else {
            decodeClock(tag, &t)
        }
    }

    mutating func decodeClock(_ tag: UnsafeRawBufferPointer, _ t: inout ClockText) {
        let i = Int(t.num(UInt64(ClockRef.limit - 1)))
        var c = ClockNode()
        let n = t.word()
        c.nameAt = offset(n); c.nameLength = UInt8(min(n.count, 255))
        c.reg = t.reg()
        reach(c.reg)
        if Bytes.equal(tag, "branch") {
            c.kind = .branch
            c.aux = t.reg(); c.shift = UInt8(t.num(31)); c.parent = t.ref()
            c.flags = t.flags("kxpvsdgme")
            reach(c.aux)
        } else if Bytes.equal(tag, "gate") {
            c.kind = .gate
            c.aux = c.reg; c.parent = t.ref()
            c.flags = t.flags("kxp")
        } else if Bytes.equal(tag, "root") {
            c.kind = .root
            c.width = UInt8(t.num(16))
            setMap(&c, &t)
            if let l = t.optional(0xffff) {
                guard let s = lists.at(Int(l)) else { t.ok = false; return }
                c.table = s.first; c.tableCount = s.count
            }
            c.flags = t.flags("kxpfqhlw")
            if c.tableCount == 0 && !c.has(ClockFlag.halving | ClockFlag.fractional) { t.ok = false }
            if c.has(ClockFlag.fractional) && c.width == 0 { t.ok = false }
            var k = 0
            while k < Int(c.tableCount) {
                let r = rates[Int(c.table) + k]
                if source(c, r.select) == ClockRef.none { t.ok = false }
                if r.n != 0 && UInt32(r.n) >> UInt32(c.width) != 0 { t.ok = false }
                k += 1
            }
            reach(c.reg, c.has(ClockFlag.slots) ? 0xbc : 0x14)
        } else if Bytes.equal(tag, "div") {
            c.kind = .divider
            c.shift = UInt8(t.num(31)); c.width = UInt8(t.num(8)); c.parent = t.ref()
            c.flags = t.flags("kxpwo")
            if c.width == 0 || c.shift + c.width > 32 { t.ok = false }
        } else if Bytes.equal(tag, "mux") {
            c.kind = .mux
            c.width = UInt8(t.num(4))
            setMap(&c, &t)
            c.flags = t.flags("kxp")
            if c.width == 0 { t.ok = false }
        } else if Bytes.equal(tag, "phy") {
            c.kind = .phyMux
            c.parent = t.ref()
            c.flags = t.flags("kxp")
        } else if Bytes.equal(tag, "pll") {
            c.kind = .pll
            let vote = t.optional(0x0fff_fffc)
            c.aux = vote ?? 0
            c.shift = UInt8(t.num(31)); c.parent = t.ref()
            if let s = t.optional(0xffff) {
                guard Int(s) < setups.count else { t.ok = false; return }
                c.table = UInt16(s); c.tableCount = 1
            }
            c.flags = t.flags("kxptiv")
            if c.aux & 3 != 0 || c.has(ClockFlag.pllVoted) != (vote != nil) { t.ok = false }
            reach(c.reg, 0x30); reach(c.aux)
        } else { t.ok = false }
        guard t.ok, nodes[i].kind == .absent else { t.ok = false; return }
        nodes[i] = c
        count += 1
    }

    func setMap(_ c: inout ClockNode, _ t: inout ClockText) {
        guard let s = maps.at(Int(t.num(0xffff))) else { t.ok = false; return }
        c.map = s.first; c.mapCount = s.count
    }

    func source(_ c: ClockNode, _ select: UInt8) -> UInt16 {
        var k = 0
        while k < Int(c.mapCount) {
            let s = sources[Int(c.map) + k]
            if s.select == select { return s.ref }
            k += 1
        }
        return ClockRef.none
    }

    func select(_ c: ClockNode, _ ref: UInt16) -> UInt8? {
        var k = 0
        while k < Int(c.mapCount) {
            let s = sources[Int(c.map) + k]
            if s.ref == ref { return s.select }
            k += 1
        }
        return nil
    }

    func valid(_ r: UInt16) -> Bool {
        if r == ClockRef.none { return true }
        if ClockRef.isInput(r) { return Int(r & 0x3f) < inputs.count }
        return Int(r) < nodes.count && nodes[Int(r)].kind != .absent
    }

    /// Rejects dangling references and chains too deep to walk.
    func acyclic() -> Bool {
        var budget = 200_000
        func walk(_ r: UInt16, _ depth: Int) -> Bool {
            guard valid(r), depth < 12, budget > 0 else { return false }
            budget -= 1
            guard ClockRef.isClock(r) else { return true }
            let c = nodes[Int(r)]
            if !walk(c.parent, depth + 1) { return false }
            var k = 0
            while k < Int(c.mapCount) {
                let s = sources[Int(c.map) + k].ref
                if s == ClockRef.none || !walk(s, depth + 1) { return false }
                k += 1
            }
            return true
        }
        var i = 0
        while i < nodes.count {
            if nodes[i].kind != .absent && !walk(UInt16(i), 0) { return false }
            i += 1
        }
        i = 0
        while i < domains.count {
            var p = domains[i].parent, depth = 0
            while p != ClockRef.none {
                guard Int(p) < domains.count, domains[Int(p)].present, depth < 8 else { return false }
                p = domains[Int(p)].parent; depth += 1
            }
            i += 1
        }
        return true
    }
}
