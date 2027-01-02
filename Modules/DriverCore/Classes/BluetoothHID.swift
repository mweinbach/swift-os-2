/// Report decoding for one Bluetooth input device.
public struct BluetoothInput: InputSource {
    let fields: UnsafeMutableBufferPointer<HIDField>
    let memory: UnsafeMutableRawBufferPointer
    let scratch: UnsafeMutableRawBufferPointer
    /// Storage for the report descriptor.
    public let descriptor: UnsafeMutableRawBufferPointer
    var decoder: HIDDecoder?
    public internal(set) var battery: UInt8?
    public internal(set) var boot = false
    public private(set) var reports = 0
    var seen: UInt64 = 0, seenHigh: UInt64 = 0, seenTop: (UInt64, UInt64) = (0, 0)

    static let bootKeyboard: [63 of UInt8] = [
        0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
        0x95, 0x01, 0x75, 0x08, 0x81, 0x01, 0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02, 0x95, 0x01, 0x75, 0x03,
        0x91, 0x01, 0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00, 0xc0]
    static let bootMouse: [50 of UInt8] = [
        0x05, 0x01, 0x09, 0x02, 0xa1, 0x01, 0x09, 0x01, 0xa1, 0x00, 0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x95, 0x03,
        0x75, 0x01, 0x81, 0x02, 0x95, 0x01, 0x75, 0x05, 0x81, 0x01, 0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x81, 0x25, 0x7f, 0x75, 0x08,
        0x95, 0x02, 0x81, 0x06, 0xc0, 0xc0]

    public init?(arena: inout StorageArena, fields n: Int = 256, descriptorBytes: Int = 1024) {
        fields = arena.table(HIDField.self, n)
        memory = arena.bytes(8192)
        scratch = arena.bytes(160)
        descriptor = arena.bytes(descriptorBytes)
        guard !arena.exhausted else { return nil }
    }

    public var kind: InputKind { decoder?.layout.kind ?? .unknown }
    public var layout: HIDLayout? { decoder?.layout }
    public var isReady: Bool { decoder != nil }
    public mutating func next() -> InputSignal? { decoder?.next() }

    mutating func reset() {
        decoder = nil; battery = nil; boot = false; reports = 0
        seen = 0; seenHigh = 0; seenTop = (0, 0)
    }

    public mutating func load(_ d: UnsafeRawBufferPointer) -> Bool {
        guard d.count > 0, let l = HIDLayout(d, storage: fields), l.fields.count > 0 else { decoder = nil; return false }
        var a = StorageArena(memory)
        decoder = HIDDecoder(layout: l, arena: &a)
        return decoder != nil
    }

    mutating func loadBoot(keyboard: Bool) -> Bool {
        boot = true
        var me = self
        let ok = keyboard ? withUnsafeBytes(of: Self.bootKeyboard) { me.load($0) } : withUnsafeBytes(of: Self.bootMouse) { me.load($0) }
        self = me
        return ok
    }

    /// The field carrying battery charge, if the descriptor has one.
    var batteryField: HIDField? {
        guard let l = layout else { return nil }
        var i = 0
        while i < l.fields.count {
            let f = l.fields[i]
            if (f.usage == 0x6_0020 || f.usage == 0x85_0065) && f.kind != .output && !f.array && f.maximum > f.minimum { return f }
            i += 1
        }
        return nil
    }

    mutating func noteBattery(_ id: UInt8, _ k: HIDReportKind, _ body: UnsafeRawBufferPointer) {
        guard let f = batteryField, f.report == id, f.kind == k, let v = f.value(body), v >= f.minimum, v <= f.maximum else { return }
        battery = UInt8((Int64(v) - Int64(f.minimum)) * 100 / (Int64(f.maximum) - Int64(f.minimum)))
    }

    func mark(_ id: UInt8) -> (Int, UInt64) { (Int(id) / 64, 1 << UInt64(id % 64)) }

    /// Feeds one input report. `id` is ignored when reports are unnumbered.
    @discardableResult
    mutating func feed(_ id: UInt8, _ body: UnsafeRawBufferPointer) -> Bool {
        guard let numbered = decoder?.layout.numbered, body.count > 0, body.count < scratch.count else { return false }
        noteBattery(numbered ? id : 0, .input, body)
        var n = 0
        if numbered {
            scratch[0] = id; n = 1
            let (i, b) = mark(id)
            switch i { case 0: seen |= b; case 1: seenHigh |= b; case 2: seenTop.0 |= b; default: seenTop.1 |= b }
        } else { seen |= 1 }
        Bytes.copy(body, into: scratch, at: n)
        reports += 1
        return decoder!.feed(Bytes.frozen(scratch, n + body.count))
    }

    /// Releases every key still held, so that a lost link leaves none down.
    mutating func releaseAll() {
        guard let l = layout else { return }
        var id = 0
        while id < 256 {
            let (i, b) = mark(UInt8(id))
            let word = i == 0 ? seen : i == 1 ? seenHigh : i == 2 ? seenTop.0 : seenTop.1
            if word & b != 0 {
                Bytes.wipe(scratch)
                let n = min(max(l.bytes(UInt8(id)), 1), 128)
                if l.numbered { scratch[0] = UInt8(id); _ = decoder!.feed(Bytes.frozen(scratch, n + 1)) }
                else { _ = decoder!.feed(Bytes.frozen(scratch, n)) }
            }
            id += 1
        }
        seen = 0; seenHigh = 0; seenTop = (0, 0)
    }
}

/// Classic HID host protocol over the control and interrupt channels.
public struct BluetoothHIDHost {
    public enum Event: Equatable { case none, report, reply, handshake(UInt8), unplugged }
    var pending: UInt8 = 0
    var pendingKind = HIDReportKind.input
    var pendingID: UInt8 = 0
    public private(set) var lastHandshake: UInt8 = 0
    let reply: UnsafeMutableRawBufferPointer
    var replyBytes = 0
    public var result: UnsafeRawBufferPointer { Bytes.frozen(reply, replyBytes) }
    public var isBusy: Bool { pending != 0 }

    public init(reply: UnsafeMutableRawBufferPointer) { self.reply = reply }
    mutating func reset() { pending = 0; replyBytes = 0; lastHandshake = 0 }

    static func code(_ k: HIDReportKind) -> UInt8 { k.rawValue + 1 }

    /// GET_REPORT. The answer arrives through `control`.
    public mutating func getReport(_ k: HIDReportKind, id: UInt8, numbered: Bool, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard pending == 0, out.count >= 2 else { return 0 }
        out[0] = 0x40 | Self.code(k); out[1] = id
        pending = 0x40; pendingKind = k; pendingID = id; replyBytes = 0
        return numbered ? 2 : 1
    }

    public mutating func setReport(_ k: HIDReportKind, id: UInt8, numbered: Bool, _ body: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard pending == 0 else { return 0 }
        var w = ByteWriter(out)
        w.u8(0x50 | Self.code(k)); if numbered { w.u8(id) }; w.raw(body)
        guard w.ok else { return 0 }
        pending = 0x50
        return w.count
    }

    public mutating func setProtocol(boot: Bool, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard pending == 0, out.count >= 1 else { return 0 }
        out[0] = boot ? 0x70 : 0x71; pending = 0x70
        return 1
    }

    mutating func abandon() { pending = 0 }

    public static func output(id: UInt8, numbered: Bool, _ body: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        var w = ByteWriter(out)
        w.u8(0xa2); if numbered { w.u8(id) }; w.raw(body)
        return w.result ?? 0
    }

    public mutating func control(_ p: UnsafeRawBufferPointer, _ input: inout BluetoothInput) -> Event {
        guard p.count > 0 else { return .none }
        switch p[0] & 0xf0 {
        case 0x00:
            guard pending != 0 else { return .none }
            pending = 0; lastHandshake = p[0] & 0x0f
            return .handshake(lastHandshake)
        case 0x10: return p[0] & 0x0f == 5 ? .unplugged : .none
        case 0xa0:
            guard pending == 0x40, p[0] & 3 == Self.code(pendingKind) else { return .none }
            pending = 0; lastHandshake = 0
            var body = Bytes.rest(p, from: 1)
            if input.layout?.numbered == true {
                guard body.count > 0, body[0] == pendingID else { return .handshake(0x0e) }
                body = Bytes.rest(body, from: 1)
            }
            replyBytes = min(body.count, reply.count)
            Bytes.copy(Bytes.part(body, 0, replyBytes), into: reply)
            input.noteBattery(pendingID, pendingKind, body)
            return .reply
        default: return .none
        }
    }

    public func interrupt(_ p: UnsafeRawBufferPointer, _ input: inout BluetoothInput) -> Event {
        guard p.count > 1, p[0] == 0xa1, let l = input.layout else { return .none }
        if input.boot {
            // Boot reports are numbered 1 for keyboards and 2 for mice.
            guard p[1] == (l.kind == .keyboard ? 1 : 2) else { return .none }
            return input.feed(0, Bytes.rest(p, from: 2)) ? .report : .none
        }
        if l.numbered { return input.feed(p[1], Bytes.rest(p, from: 2)) ? .report : .none }
        return input.feed(0, Bytes.rest(p, from: 1)) ? .report : .none
    }
}
