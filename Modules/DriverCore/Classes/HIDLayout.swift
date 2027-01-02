public enum HIDReportKind: UInt8 { case input, output, feature }

public struct HIDField: Equatable {
    public var kind: HIDReportKind
    public var report: UInt8
    public var usage: UInt32
    /// Last usage of an array field or of a collapsed run; equal to
    /// `usage` otherwise.
    public var usageMax: UInt32
    public var bit: UInt16
    public var size: UInt8
    /// Elements. More than one outside an array marks a collapsed blob.
    public var count: UInt16
    public var minimum: Int32
    public var maximum: Int32
    public var relative: Bool
    public var array: Bool
    /// Index of the enclosing collection, to group one finger's fields.
    public var group: UInt8
    /// Usage of the top-level collection.
    public var application: UInt32 = 0
    /// Bits in the whole report, padding included.
    var extent: UInt16 = 0
    /// Scattered usages of an array field, kept in the layout.
    var runs: UInt16 = 0, runCount: UInt16 = 0

    public var page: UInt16 { UInt16(usage >> 16) }

    public func value(_ r: UnsafeRawBufferPointer, _ i: Int = 0) -> Int32? {
        guard i >= 0, i < Int(count), size > 0, size <= 32 else { return nil }
        let start = Int(bit) + i * Int(size)
        guard start + Int(size) <= r.count * 8 else { return nil }
        var v: UInt64 = 0, k = 0
        let first = start / 8, last = (start + Int(size) - 1) / 8
        while first + k <= last { v |= UInt64(r[first + k]) << UInt64(k * 8); k += 1 }
        v = (v >> UInt64(start % 8)) & ((1 << UInt64(size)) - 1)
        if minimum < 0 && v & (1 << UInt64(size - 1)) != 0 { v |= ~((1 << UInt64(size)) - 1) }
        return Int32(truncatingIfNeeded: v)
    }

    public func store(_ v: Int32, _ r: UnsafeMutableRawBufferPointer) -> Bool {
        guard size > 0, size <= 32, Int(bit) + Int(size) <= r.count * 8 else { return false }
        var k = 0
        while k < Int(size) {
            let b = Int(bit) + k, m = UInt8(1) << UInt8(b % 8)
            r[b / 8] = (v >> Int32(k)) & 1 != 0 ? r[b / 8] | m : r[b / 8] & ~m
            k += 1
        }
        return true
    }
}

/// The coordinate range of a touch surface.
public struct HIDSurface: Equatable {
    public var minX: Int32 = 0, maxX: Int32 = 0, minY: Int32 = 0, maxY: Int32 = 0
    /// Zero when the descriptor gives no physical size.
    public var widthMicrometres: UInt32 = 0, heightMicrometres: UInt32 = 0
    public init() {}
    public init(width: Int32, height: Int32, widthMicrometres: UInt32 = 0, heightMicrometres: UInt32 = 0) {
        maxX = width; maxY = height; self.widthMicrometres = widthMicrometres; self.heightMicrometres = heightMicrometres
    }
}

/// A flattened HID report descriptor.
public struct HIDLayout {
    public private(set) var fields: FixedList<HIDField>
    public private(set) var kind = InputKind.unknown
    public private(set) var numbered = false
    public private(set) var truncated = false
    public private(set) var surface = HIDSurface()
    /// Built with the lifted limits.
    public private(set) var extended = false
    var spare = 0
    var lengths = UnsafeMutableBufferPointer<UInt16>(start: nil, count: 0)

    struct Globals {
        var page: UInt32 = 0, lo: Int32 = 0, hi: Int32 = 0, rawHi: UInt32 = 0, size: UInt32 = 0, count: UInt32 = 0, report: UInt8 = 0
        var plo: Int32 = 0, phi: Int32 = 0, rawPhi: UInt32 = 0, unit: UInt32 = 0, exponent: Int32 = 0
    }

    /// One local usage or usage range as written.
    struct Run { var lo: UInt32 = 0, hi: UInt32 = 0, loFull = false, hiFull = false }

    /// Keeps the original limits: one level of push and 64 reports.
    public init?(_ d: UnsafeRawBufferPointer, storage: UnsafeMutableBufferPointer<HIDField>) {
        fields = FixedList(storage)
        guard build(d) else { return nil }
    }

    /// Accepts nested push and every report id, and has `HIDDecoder`
    /// assemble multitouch frames.
    public init?(_ d: UnsafeRawBufferPointer, arena: inout StorageArena, fields room: Int = 128) {
        guard room > 0, room <= 4096 else { return nil }
        fields = FixedList(arena.table(HIDField.self, room))
        lengths = arena.table(UInt16.self, 768)
        extended = true
        guard !arena.exhausted, build(d) else { return nil }
    }

    mutating func build(_ d: UnsafeRawBufferPointer) -> Bool {
        var me = self
        var runs = InlineArray<64, Run>(repeating: Run())
        var stack = InlineArray<8, Globals>(repeating: Globals())
        var table = InlineArray<768, UInt16>(repeating: 0)
        let ok = withUnsafeMutableBytes(of: &runs) { r in
            withUnsafeMutableBytes(of: &stack) { s in
                withUnsafeMutableBytes(of: &table) { t in
                    me.parse(d, me.extended ? me.lengths : t.bindMemory(to: UInt16.self),
                             r.bindMemory(to: Run.self), s.bindMemory(to: Globals.self))
                }
            }
        }
        self = me
        return ok
    }

    static func index(_ k: HIDReportKind, _ id: UInt8) -> Int { Int(k.rawValue) * 256 + Int(id) }

    static func micrometres(_ g: Globals) -> UInt32 {
        let top = g.plo >= 0 && g.phi < 0 ? Int32(clamping: g.rawPhi) : g.phi
        let span = Int64(top) - Int64(g.plo)
        var v: Int64
        switch g.unit {
        case 0x11: v = span * 10_000
        case 0x13: v = span * 25_400
        default: return 0
        }
        guard span > 0 else { return 0 }
        var e = g.exponent
        while e < 0 { v /= 10; e += 1 }
        while e > 0 && v < 100_000_000 { v *= 10; e -= 1 }
        return UInt32(clamping: v)
    }

    static func classify(_ u: UInt32) -> InputKind {
        switch u {
        case 0x1_0006, 0x1_0007: return .keyboard
        case 0x1_0002: return .mouse
        case 0xd_0005: return .touchpad
        case 0xd_0004: return .touchscreen
        case 0xd_0002: return .pen
        case 0xc_0001: return .consumer
        default: return .unknown
        }
    }

    mutating func add(_ f: HIDField) -> Bool {
        guard fields.count < fields.capacity - spare, fields.append(f) else { truncated = true; return false }
        return true
    }

    // Scattered usages fill the field storage from its far end.
    func run(_ i: Int) -> HIDField { fields.storage[fields.capacity - 1 - i] }

    mutating func parse(_ d: UnsafeRawBufferPointer, _ table: UnsafeMutableBufferPointer<UInt16>,
                        _ runs: UnsafeMutableBufferPointer<Run>, _ stack: UnsafeMutableBufferPointer<Globals>) -> Bool {
        var i = 0
        while i < 768 { table[i] = 0; i += 1 }
        var seen = [12 of UInt64](repeating: 0), reports = 0
        var groups = [16 of UInt8](repeating: 0)
        var g = Globals(), pushed = 0
        var n = 0, open = false, alternate = false
        var depth = 0, group: UInt8 = 0, next: UInt8 = 0, app: UInt32 = 0
        var o = 0
        while o < d.count {
            let p = d[o]
            if p == 0xfe {
                guard o + 2 < d.count, o + 3 + Int(d[o + 1]) <= d.count else { return false }
                o += 3 + Int(d[o + 1]); continue
            }
            let w = p & 3 == 3 ? 4 : Int(p & 3)
            guard o + 1 + w <= d.count else { return false }
            var r = ByteReader(d, at: o + 1)
            let u = w > 0 ? UInt32(r.value(w)) : 0
            let s = w == 0 || w == 4 ? Int32(bitPattern: u) : Int32(bitPattern: u << UInt32(32 - w * 8)) >> Int32(32 - w * 8)
            o += 1 + w
            let full = w == 4
            switch p & 0xfc {
            case 0x04: g.page = u & 0xffff
            case 0x14: g.lo = s
            case 0x24: g.hi = s; g.rawHi = u
            case 0x34: g.plo = s
            case 0x44: g.phi = s; g.rawPhi = u
            case 0x54: g.exponent = Int32(u & 15) - (u & 8 != 0 ? 16 : 0)
            case 0x64: g.unit = u
            case 0x74: g.size = u
            case 0x94: g.count = u
            case 0x84: guard u > 0 && u < 256 else { return false }; g.report = UInt8(u); numbered = true
            case 0xa4:
                guard pushed < (extended ? 8 : 1) else { return false }
                stack[pushed] = g; pushed += 1
            case 0xb4:
                guard pushed > 0 else { return false }
                pushed -= 1; g = stack[pushed]
            case 0x08, 0x18:
                guard !alternate else { continue }
                guard n < 64 else { truncated = true; continue }
                runs[n] = Run(lo: u, hi: u, loFull: full, hiFull: full); n += 1
                open = p & 0xfc == 0x18
            case 0x28:
                if open && !alternate { runs[n - 1].hi = u; runs[n - 1].hiFull = full; open = false }
            case 0xa8:
                // Only the first set of alternatives is kept.
                if u == 0 { alternate = true }
            default:
                guard p & 0x0c == 0 else { continue }
                // Short usages take the page in effect at the main item.
                var m = 0
                i = 0
                while i < n {
                    var q = runs[i]
                    i += 1
                    if !q.loFull { q.lo = g.page << 16 | q.lo }
                    if !q.hiFull { q.hi = g.page << 16 | q.hi }
                    if q.hi < q.lo { q.hi = q.lo }
                    if m > 0 && runs[m - 1].hi &+ 1 == q.lo && runs[m - 1].hi >> 16 == q.lo >> 16 { runs[m - 1].hi = q.hi }
                    else { runs[m] = q; m += 1 }
                }
                n = 0; open = false; alternate = false
                switch p & 0xfc {
                case 0xa0:
                    if depth == 0 {
                        app = m > 0 ? runs[0].lo : 0
                        let k = HIDLayout.classify(app)
                        if kind == .unknown || (kind == .mouse && (k == .touchpad || k == .touchscreen)) { kind = k }
                    }
                    if depth < 16 { groups[depth] = group }
                    depth += 1
                    next &+= 1; group = next
                case 0xc0:
                    guard depth > 0 else { return false }
                    depth -= 1
                    if depth < 16 { group = groups[depth] }
                    if depth == 0 { app = 0 }
                case 0x80, 0x90, 0xb0:
                    let k: HIDReportKind = p & 0xfc == 0x80 ? .input : p & 0xfc == 0x90 ? .output : .feature
                    guard g.size <= 256, g.count <= 4096 else { return false }
                    let slot = HIDLayout.index(k, g.report), mask = UInt64(1) << UInt64(slot % 64)
                    if seen[slot / 64] & mask == 0 {
                        seen[slot / 64] |= mask; reports += 1
                        guard extended || reports <= 64 else { return false }
                    }
                    var bit = UInt32(table[slot])
                    let total = g.size * g.count
                    guard bit + total <= 0xffff else { return false }
                    table[slot] = UInt16(bit + total)
                    guard u & 1 == 0, g.size > 0, g.size <= 32, g.count > 0, m > 0 else { continue }
                    let top = g.lo >= 0 && g.hi < 0 ? Int32(clamping: g.rawHi) : g.hi
                    var f = HIDField(kind: k, report: g.report, usage: runs[0].lo, usageMax: runs[0].hi,
                                     bit: UInt16(bit), size: UInt8(g.size), count: UInt16(g.count), minimum: g.lo, maximum: top,
                                     relative: u & 4 != 0, array: u & 2 == 0, group: group, application: app)
                    if f.array {
                        if m > 1 {
                            guard fields.capacity - spare - fields.count > m, spare + m < 0xffff else { truncated = true; continue }
                            f.runs = UInt16(spare); f.runCount = UInt16(m); f.usageMax = runs[m - 1].hi
                            var e = f
                            e.count = 0
                            i = 0
                            while i < m {
                                e.usage = runs[i].lo; e.usageMax = runs[i].hi
                                fields.storage.baseAddress?.advanced(by: fields.capacity - 1 - spare).initialize(to: e)
                                spare += 1; i += 1
                            }
                        }
                        _ = add(f)
                        continue
                    }
                    var c: UInt32 = 0, at = 0, use = runs[0].lo
                    while c < g.count {
                        f.usage = use; f.usageMax = use; f.bit = UInt16(bit); f.count = 1
                        let left = g.count - c, inRun = runs[at].hi - use
                        var take: UInt32 = 1
                        if left > 1 {
                            if use >> 16 >= 0xff00 {
                                // Opaque vendor data needs one entry, not one per byte.
                                take = at == m - 1 ? left : min(left, inRun + 1)
                                f.usageMax = use + min(take - 1, inRun)
                            } else if at == m - 1 && inRun == 0 && !(g.size == 1 && (f.page == 7 || f.page == 9 || f.page == 0xc)) {
                                take = left
                            }
                        }
                        f.count = UInt16(take)
                        if k == .input && !f.relative && (use == 0x1_0030 || use == 0x1_0031) {
                            if use == 0x1_0030 && surface.maxX == 0 {
                                surface.minX = g.lo; surface.maxX = top; surface.widthMicrometres = HIDLayout.micrometres(g)
                            } else if use == 0x1_0031 && surface.maxY == 0 {
                                surface.minY = g.lo; surface.maxY = top; surface.heightMicrometres = HIDLayout.micrometres(g)
                            }
                        }
                        guard add(f) else { break }
                        bit += g.size * take; c += take
                        if inRun >= take { use += take }
                        else if at < m - 1 { at += 1; use = runs[at].lo }
                        else { use = runs[at].hi }
                    }
                default: break
                }
            }
        }
        i = 0
        while i < fields.count { fields[i].extent = table[HIDLayout.index(fields[i].kind, fields[i].report)]; i += 1 }
        return depth == 0
    }

    /// The usage an array field's value selects.
    public func usage(_ f: HIDField, _ v: Int32) -> UInt32? {
        guard f.array, v >= f.minimum, v <= f.maximum else { return nil }
        var k = UInt32(bitPattern: v &- f.minimum)
        if f.runCount == 0 {
            let u = f.usage &+ k
            return u > f.usageMax ? nil : u
        }
        var i = 0
        while i < Int(f.runCount) {
            let e = run(Int(f.runs) + i), span = e.usageMax - e.usage
            if k <= span { return e.usage + k }
            k -= span + 1; i += 1
        }
        return nil
    }

    public func find(_ usage: UInt32, _ k: HIDReportKind = .input, after: Int = -1) -> Int? {
        guard after < fields.count else { return nil }
        var i = max(after, -1) + 1
        while i < fields.count { if fields[i].usage == usage && fields[i].kind == k { return i }; i += 1 }
        return nil
    }

    /// Payload bytes of a report, without its id.
    public func bytes(_ report: UInt8, _ k: HIDReportKind = .input) -> Int {
        if lengths.count == 768 { return (Int(lengths[HIDLayout.index(k, report)]) + 7) / 8 }
        var end = 0, i = 0
        while i < fields.count {
            let f = fields[i]
            if f.report == report && f.kind == k { end = max(end, Int(f.extent), Int(f.bit) + Int(f.size) * Int(f.count)) }
            i += 1
        }
        return (end + 7) / 8
    }

    /// The longest payload of any report of one kind.
    public func longest(_ k: HIDReportKind = .input) -> Int {
        var end = 0, i = 0
        while i < lengths.count { if i / 256 == Int(k.rawValue) { end = max(end, Int(lengths[i])) }; i += 1 }
        i = 0
        while i < fields.count { if fields[i].kind == k { end = max(end, Int(fields[i].extent)) }; i += 1 }
        return (end + 7) / 8
    }
}
