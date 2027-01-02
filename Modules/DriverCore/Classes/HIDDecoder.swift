/// Turns HID reports into signals by comparing with the previous report.
public struct HIDDecoder {
    public let layout: HIDLayout
    var queue: FixedQueue<InputSignal>
    let previous: UnsafeMutableRawBufferPointer
    let stride: Int
    let ids: UnsafeMutableBufferPointer<UInt8>
    var used = 0
    var touch = Touch()
    /// Signals lost because the queue was full.
    public private(set) var dropped: UInt32 = 0

    struct Contact { var id: Int32 = 0, x: Int32 = 0, y: Int32 = 0, down = false, seen = false }

    /// State of a multitouch frame, which may span several reports.
    struct Touch {
        var active = false
        var report: UInt8 = 0
        var count = -1
        var expected = 0, received = 0
        var buttons: UInt8 = 0, shown: UInt8 = 0
        var contacts = UnsafeMutableBufferPointer<Contact>(start: nil, count: 0)
    }

    public init?(layout: HIDLayout, arena: inout StorageArena, reportBytes: Int = 128) {
        guard reportBytes > 0, reportBytes <= 65536 else { return nil }
        self.layout = layout; stride = reportBytes
        var slots = 8
        if layout.extended {
            slots = 0
            var i = 0
            while i < layout.fields.count {
                let f = layout.fields[i]
                if f.kind == .input && HIDDecoder.decodes(f) && !HIDDecoder.earlier(layout, i) { slots += 1 }
                i += 1
            }
        }
        queue = FixedQueue(arena.table(InputSignal.self, 128))
        previous = arena.bytes(reportBytes * max(slots, 1))
        ids = arena.table(UInt8.self, max(slots, 1))
        if layout.extended { touch.contacts = arena.table(Contact.self, 16) }
        guard !arena.exhausted else { return nil }
        guard layout.extended else { return }
        var i = 0, k = 0
        while i < 16 { touch.contacts[i] = Contact(); i += 1 }
        i = 0
        while i < layout.fields.count {
            let f = layout.fields[i]
            if f.kind == .input && HIDDecoder.decodes(f) {
                if !HIDDecoder.earlier(layout, i) { ids[k] = f.report; k += 1 }
                if !touch.active && f.usage == 0xd_0054 && (f.application == 0xd_0004 || f.application == 0xd_0005) {
                    touch.active = true; touch.report = f.report; touch.count = i
                }
            }
            i += 1
        }
        used = k
    }
    static func earlier(_ l: HIDLayout, _ i: Int) -> Bool {
        var k = 0
        while k < i {
            let f = l.fields[k]
            if f.kind == .input && f.report == l.fields[i].report && decodes(f) { return true }
            k += 1
        }
        return false
    }

    static func isKey(_ u: UInt32) -> Bool {
        let page = u >> 16
        return page == 7 || page == 9 || page == 0xc || page == 0xb || (u >= 0x1_0081 && u <= 0x1_00c7)
            || u == 0xd_0044 || u == 0xd_005a || u == 0xd_0045
    }

    /// Whether a field can produce signals.
    static func decodes(_ f: HIDField) -> Bool {
        if f.array { return f.page == 7 || f.page == 9 || f.page == 0xc || f.page == 0xb || f.page == 1 }
        switch f.usage {
        case 0x1_0030, 0x1_0031, 0x1_0038, 0xc_0238, 0xd_0042, 0xd_0051, 0xd_0047, 0xd_0054: return true
        default: return f.size == 1 && isKey(f.usage)
        }
    }

    public mutating func next() -> InputSignal? { queue.pop() }
    public var pending: Int { queue.count }

    mutating func emit(_ s: InputSignal) { if !queue.push(s) { dropped &+= 1 } }

    func held(_ f: HIDField, _ r: UnsafeRawBufferPointer, _ v: Int32) -> Bool {
        var i = 0
        while i < Int(f.count) { if f.value(r, i) == v { return true }; i += 1 }
        return false
    }

    /// Keyboards fill the array with ErrorRollOver when too many keys are down.
    func rolledOver(_ f: HIDField, _ r: UnsafeRawBufferPointer) -> Bool {
        guard f.page == 7 else { return false }
        var i = 0
        while i < Int(f.count) { if let v = f.value(r, i), layout.usage(f, v) == 0x7_0001 { return true }; i += 1 }
        return false
    }

    func copyBits(_ r: UnsafeRawBufferPointer, _ store: UnsafeMutableRawBufferPointer, _ from: Int, _ to: Int) {
        var b = from
        let end = min(to, r.count * 8)
        while b < end {
            if b % 8 == 0 && b + 8 <= end { store[b / 8] = r[b / 8]; b += 8; continue }
            let m = UInt8(1) << UInt8(b % 8)
            store[b / 8] = store[b / 8] & ~m | r[b / 8] & m
            b += 1
        }
    }

    func slot(_ id: UInt8) -> Int? {
        var i = 0
        if layout.extended {
            while i < used { if ids[i] == id { return i }; i += 1 }
            return nil
        }
        while i < 8 { if ids[i] == id { return i }; if ids[i] == 0 { ids[i] = id; return i }; i += 1 }
        return nil
    }

    mutating func keys(_ f: HIDField, _ old: UnsafeRawBufferPointer, _ r: UnsafeRawBufferPointer) {
        var pass = 0, k = 0
        while pass < 2 {
            let a = pass == 0 ? old : r, b = pass == 0 ? r : old
            k = 0
            while k < Int(f.count) {
                let c = f.value(a, k) ?? 0
                k += 1
                guard let use = layout.usage(f, c), use & 0xffff != 0, !held(f, b, c) else { continue }
                if layout.extended && use >> 16 == 7 && use & 0xffff < 4 { continue }
                emit(.key(usage: use, down: pass == 1))
            }
            pass += 1
        }
    }

    // MARK: Multitouch frames

    func contact(_ id: Int32) -> Int? {
        var i = 0
        while i < 16 { if touch.contacts[i].down && touch.contacts[i].id == id { return i }; i += 1 }
        return nil
    }

    mutating func place(_ id: Int32, _ x: Int32, _ y: Int32, _ down: Bool) {
        guard touch.received < touch.expected else { return }
        touch.received += 1
        if let i = contact(id) {
            guard !touch.contacts[i].seen else { return }
            touch.contacts[i] = Contact(id: id, x: x, y: y, down: down, seen: true)
            emit(.contact(id: UInt8(i), x: x, y: y, down: down))
        } else if down {
            var i = 0
            while i < 16 && (touch.contacts[i].down || touch.contacts[i].seen) { i += 1 }
            guard i < 16 else { return }
            touch.contacts[i] = Contact(id: id, x: x, y: y, down: true, seen: true)
            emit(.contact(id: UInt8(i), x: x, y: y, down: true))
        }
    }

    mutating func endFrame() {
        var i = 0
        while i < 16 {
            let c = touch.contacts[i]
            // A contact missing from a complete frame has lifted.
            if c.down && !c.seen { emit(.contact(id: UInt8(i), x: c.x, y: c.y, down: false)); touch.contacts[i].down = false }
            touch.contacts[i].seen = false
            i += 1
        }
        var b: UInt8 = 0
        while b < 8 {
            let m = UInt8(1) << b
            if (touch.buttons ^ touch.shown) & m != 0 { emit(.key(usage: 0x9_0001 + UInt32(b), down: touch.buttons & m != 0)) }
            b += 1
        }
        touch.shown = touch.buttons
        touch.expected = 0; touch.received = 0
        emit(.sync)
    }

    /// True while any contact of a multitouch surface is down.
    public var touching: Bool {
        var i = 0
        while i < touch.contacts.count { if touch.contacts[i].down { return true }; i += 1 }
        return false
    }

    mutating func frame(_ r: UnsafeRawBufferPointer) -> Bool {
        guard let n = layout.fields[touch.count].value(r), n >= 0 else { return false }
        // A zero count continues a frame begun in an earlier report.
        if n > 0 || touch.received == 0 {
            if touch.received > 0 { endFrame() }
            touch.expected = Int(min(n, 64)); touch.received = 0; touch.buttons = 0
        }
        let first = touch.received == 0
        var group = -1, down: Bool?, x: Int32?, y: Int32?, id: Int32 = 0, sure = true, ordinal: Int32 = 0
        var i = 0
        while i <= layout.fields.count {
            let end = i == layout.fields.count
            if !end && (layout.fields[i].kind != .input || layout.fields[i].report != touch.report) { i += 1; continue }
            if end || Int(layout.fields[i].group) != group {
                if let d = down, let x, let y { place(id, x, y, d && sure); ordinal += 1 }
                down = nil; x = nil; y = nil; sure = true; id = ordinal
                if end { break }
                group = Int(layout.fields[i].group)
            }
            let f = layout.fields[i]
            i += 1
            guard !f.array, let v = f.value(r) else { continue }
            switch f.usage {
            case 0x1_0030: if x == nil { x = v }
            case 0x1_0031: if y == nil { y = v }
            case 0xd_0042: down = v != 0
            case 0xd_0047: sure = v != 0
            case 0xd_0051: id = v
            case 0x9_0001...0x9_0008:
                if first && v != 0 { touch.buttons |= UInt8(1) << UInt8((f.usage & 0xf) - 1) }
            default: break
            }
        }
        if touch.received >= touch.expected { endFrame() }
        return true
    }

    /// Lifts every contact and key, as when a device goes away.
    public mutating func releaseAll() {
        if touch.active && (touching || touch.shown != 0) {
            var i = 0
            while i < 16 { touch.contacts[i].seen = false; i += 1 }
            touch.buttons = 0
            endFrame()
        }
        guard layout.extended else { return }
        var k = 0
        while k < used {
            let id = ids[k], store = Bytes.part(previous, k * stride, stride), old = Bytes.frozen(store)
            k += 1
            let before = queue.count
            var i = 0
            while i < layout.fields.count {
                let f = layout.fields[i]
                i += 1
                guard f.kind == .input, f.report == id, HIDDecoder.decodes(f) else { continue }
                if f.array {
                    var j = 0
                    while j < Int(f.count) {
                        if let c = f.value(old, j), let use = layout.usage(f, c), use & 0xffff != 0 { emit(.key(usage: use, down: false)) }
                        j += 1
                    }
                } else if f.size == 1 && HIDDecoder.isKey(f.usage) && (f.value(old) ?? 0) != 0 {
                    emit(.key(usage: f.usage, down: false))
                }
            }
            if queue.count != before { emit(.sync) }
            Bytes.zero(store)
        }
    }

    // MARK: Reports

    public mutating func feed(_ report: UnsafeRawBufferPointer) -> Bool {
        guard report.count > 0 else { return false }
        let id = layout.numbered ? report[0] : 0
        let r = layout.numbered ? Bytes.rest(report, from: 1) : report
        guard r.count > 0, r.count <= stride, let slot = slot(id) else { return false }
        if touch.active && id == touch.report { return frame(r) }
        let store = Bytes.part(previous, slot * stride, stride)
        let old = Bytes.frozen(store, r.count)
        var dx: Int32 = 0, dy: Int32 = 0, sx: Int32 = 0, sy: Int32 = 0
        var group: Int = -1, down: Bool?, x: Int32?, y: Int32?, finger: UInt8 = 0, keep = false
        var i = 0
        while i < layout.fields.count {
            let f = layout.fields[i]
            i += 1
            guard f.kind == .input, f.report == id, let v = f.value(r) else { continue }
            if Int(f.group) != group {
                if let d = down, let x, let y { emit(.contact(id: finger, x: x, y: y, down: d)) }
                down = nil; x = nil; y = nil; group = Int(f.group)
            }
            if f.array {
                if layout.extended && !HIDDecoder.decodes(f) { continue }
                if rolledOver(f, r) { keep = true; continue }
                keys(f, old, r)
                continue
            }
            switch f.usage {
            case 0x1_0030: if f.relative { dx = v } else { x = v }
            case 0x1_0031: if f.relative { dy = v } else { y = v }
            case 0x1_0038: sy = v
            case 0xc_0238: sx = v
            case 0xd_0042: down = v != 0
            case 0xd_0051: finger = UInt8(truncatingIfNeeded: v)
            default:
                let key = layout.extended ? HIDDecoder.isKey(f.usage) : f.page == 7 || f.page == 9 || f.page == 0xc
                if key && f.size == 1 && (v != 0) != ((f.value(old) ?? 0) != 0) {
                    emit(.key(usage: f.usage, down: v != 0))
                }
            }
        }
        if let d = down, let x, let y { emit(.contact(id: finger, x: x, y: y, down: d)) }
        if dx != 0 || dy != 0 { emit(.motion(dx: dx, dy: dy)) }
        if sx != 0 || sy != 0 { emit(.scroll(dx: sx, dy: sy)) }
        emit(.sync)
        if keep {
            // Keys held before a rollover stay held until a valid report.
            var b = 0
            i = 0
            while i < layout.fields.count {
                let f = layout.fields[i]
                i += 1
                guard f.kind == .input, f.report == id, f.array, rolledOver(f, r) else { continue }
                copyBits(r, store, b, Int(f.bit))
                b = Int(f.bit) + Int(f.size) * Int(f.count)
            }
            copyBits(r, store, b, r.count * 8)
        } else { Bytes.copy(r, into: store) }
        return true
    }
}
