/// ATT opcodes and the fixed layout of discovery responses.
public enum BluetoothATT {
    public static let error: UInt8 = 0x01, mtu: UInt8 = 0x02, findInfo: UInt8 = 0x04, findByType: UInt8 = 0x06
    public static let readByType: UInt8 = 0x08, read: UInt8 = 0x0a, readBlob: UInt8 = 0x0c, readByGroup: UInt8 = 0x10
    public static let write: UInt8 = 0x12, notify: UInt8 = 0x1b, indicate: UInt8 = 0x1d, confirm: UInt8 = 0x1e, command: UInt8 = 0x52

    public static let notFound: UInt8 = 0x0a

    /// Whether an error asks for a stronger link.
    public static func needsSecurity(_ e: UInt8) -> Bool { e == 0x05 || e == 0x08 || e == 0x0c || e == 0x0f }

    /// 16-bit UUID, or 0 for vendor UUIDs.
    public static func uuid(_ b: UnsafeRawBufferPointer) -> UInt16 {
        if b.count == 2 { return Bytes.r16(b, 0) }
        guard b.count == 16, Bytes.r64(b, 0) == 0x8000_0080_5f9b_34fb, Bytes.r32(b, 8) == 0x1000, Bytes.r16(b, 14) == 0 else { return 0 }
        return Bytes.r16(b, 12)
    }

    /// Answers requests a peer sends to this side, which serves nothing.
    /// Returns the response length, or 0 when none is due.
    public static func serve(_ p: UnsafeRawBufferPointer, mtu size: UInt16, into out: UnsafeMutableRawBufferPointer) -> Int {
        guard p.count > 0 else { return 0 }
        let op = p[0]
        var w = ByteWriter(out)
        if op == mtu && p.count == 3 { w.u8(mtu + 1); w.u16(size); return w.count }
        // Requests have even opcodes below 0x20.
        guard op & 1 == 0, op >= 0x02, op <= 0x20 else { return 0 }
        let code: UInt8
        switch op {
        case findInfo, findByType, readByType, readByGroup: code = notFound
        case read, readBlob, write: code = 0x01
        default: code = 0x06
        }
        w.u8(error); w.u8(op); w.u16(Bytes.r16(p, 1)); w.u8(code)
        return w.result ?? 0
    }
}

public struct BluetoothGATTService: Equatable {
    public var start: UInt16, end: UInt16, uuid: UInt16
}

public struct BluetoothGATTCharacteristic: Equatable {
    public var handle: UInt16
    /// Last handle of this characteristic's descriptors.
    public var end: UInt16
    public var uuid: UInt16
    public var properties: UInt8
}

/// GATT client with one procedure in flight. Each call returns the length
/// of the next request written to `out`.
public struct BluetoothGATTClient {
    public enum Procedure: UInt8 { case none, mtu, services, characteristics, descriptors, read, write }
    public enum State: UInt8 { case idle, busy, done, failed }

    public private(set) var mtu: UInt16 = 23
    public var wantedMTU: UInt16 = 247
    public private(set) var procedure = Procedure.none
    public private(set) var state = State.idle
    /// ATT error code of a failed procedure; 0xff for a malformed reply.
    public private(set) var error: UInt8 = 0
    public private(set) var services: FixedList<BluetoothGATTService>
    public private(set) var characteristics: FixedList<BluetoothGATTCharacteristic>
    /// Descriptors found by the last `discoverDescriptors`; `end` is unused.
    public private(set) var descriptors: FixedList<BluetoothGATTCharacteristic>
    var value = Bytes.emptyMutable
    var filled = 0
    var op: UInt8 = 0
    var cursor: UInt16 = 0, limit: UInt16 = 0
    var filter: UInt16 = 0
    var deadline: UInt64 = 0
    var now: UInt64 = 0

    public init?(arena: inout StorageArena, services s: Int = 16, characteristics c: Int = 32) {
        services = FixedList(arena.table(BluetoothGATTService.self, s))
        characteristics = FixedList(arena.table(BluetoothGATTCharacteristic.self, c))
        descriptors = FixedList(arena.table(BluetoothGATTCharacteristic.self, 8))
        guard !arena.exhausted else { return nil }
    }

    public var result: UnsafeRawBufferPointer { Bytes.frozen(value, filled) }
    public var isBusy: Bool { state == .busy }

    public mutating func reset() {
        mtu = 23; procedure = .none; state = .idle; error = 0; filled = 0
        services.removeAll(); characteristics.removeAll(); descriptors.removeAll()
    }

    public func service(_ uuid: UInt16) -> BluetoothGATTService? { services.firstIndex { $0.uuid == uuid }.map { services[$0] } }
    public func characteristic(_ uuid: UInt16) -> BluetoothGATTCharacteristic? { characteristics.firstIndex { $0.uuid == uuid }.map { characteristics[$0] } }
    public func descriptor(_ uuid: UInt16) -> UInt16? { descriptors.firstIndex { $0.uuid == uuid }.map { descriptors[$0].handle } }

    mutating func begin(_ p: Procedure, _ o: UInt8, _ out: UnsafeMutableRawBufferPointer, _ body: (inout ByteWriter) -> Void) -> Int {
        guard state != .busy else { return 0 }
        procedure = p; state = .busy; error = 0
        return send(o, out, body)
    }

    mutating func send(_ o: UInt8, _ out: UnsafeMutableRawBufferPointer, _ body: (inout ByteWriter) -> Void) -> Int {
        var w = ByteWriter(out)
        w.u8(o); body(&w)
        guard w.ok else { finish(0xff); return 0 }
        op = o; deadline = now + 30_000
        return w.count
    }

    mutating func finish(_ e: UInt8 = 0) { error = e; state = e == 0 ? .done : .failed }

    public mutating func expire(now t: UInt64) {
        now = t
        if state == .busy && t >= deadline { finish(0xfe) }
    }

    /// Answers a request from the peer's client.
    public mutating func serve(_ p: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        if p.count == 3 && p[0] == BluetoothATT.mtu && Bytes.r16(p, 1) >= 23 { mtu = min(wantedMTU, Bytes.r16(p, 1)) }
        return BluetoothATT.serve(p, mtu: wantedMTU, into: out)
    }

    public mutating func exchangeMTU(_ out: UnsafeMutableRawBufferPointer) -> Int {
        let m = wantedMTU
        return begin(.mtu, BluetoothATT.mtu, out) { $0.u16(m) }
    }

    /// Discovers primary services, or only those of one type.
    public mutating func discoverServices(_ uuid: UInt16 = 0, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard state != .busy else { return 0 }
        services.removeAll(); filter = uuid; cursor = 1; limit = 0xffff
        procedure = .services; state = .busy; error = 0
        return step(out)
    }

    public mutating func discoverCharacteristics(_ s: BluetoothGATTService, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard state != .busy else { return 0 }
        characteristics.removeAll(); cursor = s.start; limit = s.end
        procedure = .characteristics; state = .busy; error = 0
        return step(out)
    }

    public mutating func discoverDescriptors(_ c: BluetoothGATTCharacteristic, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard state != .busy else { return 0 }
        descriptors.removeAll()
        procedure = .descriptors; state = .busy; error = 0
        guard c.handle < c.end else { finish(); return 0 }
        cursor = c.handle + 1; limit = c.end
        return step(out)
    }

    /// Reads a whole value, following up with blob reads when needed.
    public mutating func read(_ handle: UInt16, into v: UnsafeMutableRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard state != .busy else { return 0 }
        value = v; filled = 0; cursor = handle
        return begin(.read, BluetoothATT.read, out) { $0.u16(handle) }
    }

    public mutating func write(_ handle: UInt16, _ v: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard state != .busy else { return 0 }
        guard v.count <= Int(mtu) - 3 else { finish(0x0d); return 0 }
        return begin(.write, BluetoothATT.write, out) { $0.u16(handle); $0.raw(v) }
    }

    public mutating func subscribe(_ cccd: UInt16, indicate: Bool = false, _ out: UnsafeMutableRawBufferPointer) -> Int {
        withUnsafeBytes(of: UInt16(indicate ? 2 : 1).littleEndian) { write(cccd, $0, out) }
    }

    public func command(_ handle: UInt16, _ v: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard v.count <= Int(mtu) - 3 else { return 0 }
        var w = ByteWriter(out)
        w.u8(BluetoothATT.command); w.u16(handle); w.raw(v)
        return w.result ?? 0
    }

    mutating func step(_ out: UnsafeMutableRawBufferPointer) -> Int {
        let a = cursor, b = limit, f = filter
        switch procedure {
        case .services where f != 0: return send(BluetoothATT.findByType, out) { $0.u16(a); $0.u16(b); $0.u16(0x2800); $0.u16(f) }
        case .services: return send(BluetoothATT.readByGroup, out) { $0.u16(a); $0.u16(b); $0.u16(0x2800) }
        case .characteristics: return send(BluetoothATT.readByType, out) { $0.u16(a); $0.u16(b); $0.u16(0x2803) }
        default: return send(BluetoothATT.findInfo, out) { $0.u16(a); $0.u16(b) }
        }
    }

    /// Moves past `last`. Returns false when the range is exhausted.
    mutating func advance(past last: UInt16) -> Bool {
        if last >= limit { finish(); return false }
        cursor = last + 1
        return true
    }

    /// Consumes a response. Returns the length of a follow-up request.
    public mutating func receive(_ p: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        guard state == .busy, p.count > 0 else { return 0 }
        let d = Bytes.rest(p, from: 1)
        if p[0] == BluetoothATT.error {
            guard p.count == 5, p[1] == op else { return 0 }
            let e = p[4]
            let discovering = procedure == .services || procedure == .characteristics || procedure == .descriptors
            if discovering && e == BluetoothATT.notFound { finish() }
            else if op == BluetoothATT.readBlob && (e == 0x07 || e == 0x0b) { finish() }
            else if procedure == .mtu && e == 0x06 { finish() }
            else { finish(e == 0 ? 0xff : e) }
            return 0
        }
        guard p[0] == op &+ 1 else { return 0 }
        switch op {
        case BluetoothATT.mtu:
            guard d.count == 2, Bytes.r16(d, 0) >= 23 else { finish(0xff); return 0 }
            mtu = min(wantedMTU, Bytes.r16(d, 0)); finish()
        case BluetoothATT.write:
            finish(d.count == 0 ? 0 : 0xff)
        case BluetoothATT.read, BluetoothATT.readBlob:
            guard Bytes.copy(d, into: value, at: filled) else { finish(0x0d); return 0 }
            filled += d.count
            guard d.count == Int(mtu) - 1, filled <= 512 else { finish(); return 0 }
            let h = cursor, o = UInt16(filled)
            return send(BluetoothATT.readBlob, out) { $0.u16(h); $0.u16(o) }
        default:
            return discovered(d, out)
        }
        return 0
    }

    mutating func discovered(_ d: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int {
        var size = 4, list = d
        switch op {
        case BluetoothATT.findByType: break
        case BluetoothATT.findInfo:
            guard d.count > 0, d[0] == 1 || d[0] == 2 else { finish(0xff); return 0 }
            size = d[0] == 1 ? 4 : 18; list = Bytes.rest(d, from: 1)
        default:
            size = Int(Bytes.r8(d, 0)); list = Bytes.rest(d, from: 1)
            let base = op == BluetoothATT.readByGroup ? 4 : 5
            guard size == base + 2 || size == base + 16 else { finish(0xff); return 0 }
        }
        guard list.count > 0, list.count % size == 0 else { finish(0xff); return 0 }
        var o = 0, last: UInt16 = 0, first = true
        while o < list.count {
            let e = Bytes.part(list, o, size)
            o += size
            let h = Bytes.r16(e, 0)
            // Handles must rise, or a hostile peer could loop discovery forever.
            guard h >= cursor, h <= limit, first || h > last else { finish(0xff); return 0 }
            first = false; last = h
            switch op {
            case BluetoothATT.findByType, BluetoothATT.readByGroup:
                let end = Bytes.r16(e, 2)
                guard end >= h else { finish(0xff); return 0 }
                last = end
                services.append(BluetoothGATTService(start: h, end: end, uuid: op == BluetoothATT.findByType ? filter : BluetoothATT.uuid(Bytes.rest(e, from: 4))))
            case BluetoothATT.readByType:
                let v = Bytes.r16(e, 3)
                guard v > h, v <= limit else { finish(0xff); return 0 }
                if characteristics.count > 0 { characteristics[characteristics.count - 1].end = h - 1 }
                characteristics.append(BluetoothGATTCharacteristic(handle: v, end: limit, uuid: BluetoothATT.uuid(Bytes.rest(e, from: 5)), properties: e[2]))
            default:
                descriptors.append(BluetoothGATTCharacteristic(handle: h, end: h, uuid: BluetoothATT.uuid(Bytes.rest(e, from: 2)), properties: 0))
            }
        }
        return advance(past: last) ? step(out) : 0
    }
}
