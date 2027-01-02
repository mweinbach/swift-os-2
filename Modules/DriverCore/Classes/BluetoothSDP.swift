/// One SDP data element.
public struct BluetoothSDPElement {
    public let type: UInt8
    public let body: UnsafeRawBufferPointer
    /// Bytes used including the header.
    public let size: Int

    public init?(_ b: UnsafeRawBufferPointer, at o: Int = 0) {
        guard o >= 0, o < b.count else { return nil }
        type = b[o] >> 3
        let s = Int(b[o] & 7)
        var head = 1, n = 0
        if type == 0 { n = 0 }
        else if s < 5 { n = 1 << s }
        else {
            let k = 1 << (s - 5)
            guard Bytes.fits(b.count, at: o + 1, length: k) else { return nil }
            var r = ByteReader(b, bigEndian: true, at: o + 1)
            n = Int(r.value(k)); head += k
        }
        guard type <= 8, Bytes.fits(b.count, at: o + head, length: n) else { return nil }
        if (type == 4 || type == 6 || type == 7 || type == 8) && s < 5 { return nil }
        body = Bytes.part(b, o + head, n); size = head + n
    }

    public var isSequence: Bool { type == 6 || type == 7 }
    public var number: UInt32? {
        guard type == 1 || type == 2 || type == 5, body.count <= 4, body.count > 0 else { return nil }
        var r = ByteReader(body, bigEndian: true)
        return UInt32(r.value(body.count))
    }
    /// The 16- or 32-bit form of a UUID on the Bluetooth base.
    public var uuid: UInt32? {
        guard type == 3 else { return nil }
        if body.count == 2 { return UInt32(Bytes.r16be(body, 0)) }
        if body.count == 4 { return Bytes.r32be(body, 0) }
        guard body.count == 16, Bytes.r32be(body, 4) == 0x1000, Bytes.be64(body, 8) == 0x8000_0080_5f9b_34fb else { return nil }
        return Bytes.r32be(body, 0)
    }

    public func forEach(_ visit: (BluetoothSDPElement) -> Bool) {
        guard isSequence else { return }
        var o = 0
        while let e = BluetoothSDPElement(body, at: o) { if !visit(e) { return }; o += e.size }
    }

    /// The value of attribute `id` in a record.
    public func attribute(_ id: UInt16) -> BluetoothSDPElement? {
        var found: BluetoothSDPElement?, match = false, isID = true
        forEach { e in
            if isID { match = e.type == 1 && e.number == UInt32(id) }
            else if match { found = e; return false }
            isID.toggle()
            return true
        }
        return found
    }
}

/// What an HID service record says about a device.
public struct BluetoothHIDRecord {
    public var descriptor = Bytes.empty
    public var control: UInt16 = L2CAP.hidControl
    public var interrupt: UInt16 = L2CAP.hidInterrupt
    public var subclass: UInt8 = 0
    public var virtualCable = false
    public var reconnects = false
    public var bootDevice = false
    public var normallyConnectable = false

    static func psm(_ list: BluetoothSDPElement?) -> UInt16? {
        var found: UInt16?
        list?.forEach { proto in
            var i = 0, l2cap = false
            proto.forEach { e in
                if i == 0 { l2cap = e.uuid == 0x0100 }
                else if i == 1 && l2cap, let v = e.number, v <= 0xffff { found = UInt16(v) }
                i += 1
                return true
            }
            return found == nil
        }
        return found
    }

    /// Reads the first record of a ServiceSearchAttribute response.
    public init?(_ lists: UnsafeRawBufferPointer) {
        guard let outer = BluetoothSDPElement(lists), outer.isSequence, let rec = BluetoothSDPElement(outer.body), rec.isSequence else { return nil }
        if let v = Self.psm(rec.attribute(0x0004)) { control = v }
        if let more = rec.attribute(0x000d), let first = BluetoothSDPElement(more.body), let v = Self.psm(first) { interrupt = v }
        subclass = UInt8(truncatingIfNeeded: rec.attribute(0x0202)?.number ?? 0)
        virtualCable = rec.attribute(0x0204)?.number == 1
        reconnects = rec.attribute(0x0205)?.number == 1
        normallyConnectable = rec.attribute(0x020d)?.number == 1
        bootDevice = rec.attribute(0x020e)?.number == 1
        var d = Bytes.empty
        rec.attribute(0x0206)?.forEach { entry in
            var kind: UInt32 = 0, i = 0
            entry.forEach { e in
                if i == 0 { kind = e.number ?? 0 } else if i == 1 && kind == 0x22 && e.type == 4 { d = e.body }
                i += 1
                return true
            }
            return d.count == 0
        }
        descriptor = d
    }
}

/// SDP client for one ServiceSearchAttribute query, following continuations.
public struct BluetoothSDPClient {
    public enum State: UInt8 { case idle, waiting, done, failed }
    let buffer: UnsafeMutableRawBufferPointer
    public private(set) var state = State.idle
    public private(set) var error: UInt16 = 0
    var filled = 0
    var transaction: UInt16 = 0
    var service: UInt16 = 0
    var limit: UInt16 = 0
    var rounds = 0

    public init(buffer: UnsafeMutableRawBufferPointer) { self.buffer = buffer }
    public var result: UnsafeRawBufferPointer { state == .done ? Bytes.frozen(buffer, filled) : Bytes.empty }
    public mutating func reset() { state = .idle; filled = 0; error = 0 }

    /// Asks for every attribute of the records matching `uuid`. The request
    /// is written to `out`.
    public mutating func search(_ uuid: UInt16, mtu: Int, into out: UnsafeMutableRawBufferPointer) -> Int? {
        reset()
        service = uuid; rounds = 0
        limit = UInt16(clamping: max(7, min(mtu - 9 - 16, 0xffff)))
        state = .waiting
        return request(Bytes.empty, out)
    }

    mutating func request(_ more: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int? {
        transaction &+= 1
        var w = ByteWriter(out, bigEndian: true)
        w.u8(0x06); w.u16(transaction); w.u16(UInt16(15 + more.count))
        w.u8(0x35); w.u8(3); w.u8(0x19); w.u16(service)
        w.u16(limit)
        w.u8(0x35); w.u8(5); w.u8(0x0a); w.u32(0x0000_ffff)
        w.u8(UInt8(more.count)); w.raw(more)
        return w.result
    }

    /// Consumes a response. Returns the length of a follow-up request in `out`, or 0.
    public mutating func receive(_ p: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Int {
        guard state == .waiting else { return 0 }
        var r = ByteReader(p, bigEndian: true)
        let code = r.u8(), id = r.u16(), n = Int(r.u16())
        guard r.ok, n == r.remaining else { state = .failed; return 0 }
        guard id == transaction else { return 0 }
        if code == 1 { error = r.u16(); state = .failed; return 0 }
        guard code == 7 else { state = .failed; return 0 }
        let k = Int(r.u16())
        let data = r.take(k)
        let c = Int(r.u8())
        let more = r.take(c)
        rounds += 1
        guard r.ok, c <= 16, rounds <= 64, Bytes.copy(data, into: buffer, at: filled) else { state = .failed; return 0 }
        filled += k
        if c == 0 { state = .done; return 0 }
        guard k > 0, let len = request(more, out) else { state = .failed; return 0 }
        return len
    }
}
