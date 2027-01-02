/// Container formats for Qualcomm Wi-Fi 7 firmware and board data.
public enum QCAWirelessFiles {
    public static func elements(_ b: UnsafeRawBufferPointer, _ body: (UInt32, UnsafeRawBufferPointer) -> Bool) -> Bool {
        var o = 0
        while b.count - o >= 8 {
            let n = Int(Bytes.r32(b, o + 4))
            guard n <= b.count - o - 8 else { return false }
            if !body(Bytes.r32(b, o), Bytes.part(b, o + 8, n)) { return true }
            o = min(b.count, o + 8 + Bytes.alignUp(n, 4))
        }
        return true
    }

    static func contents(_ b: UnsafeRawBufferPointer, _ magic: StaticString) -> UnsafeRawBufferPointer? {
        guard Bytes.hasPrefix(b, magic), Bytes.u8(b, magic.utf8CodeUnitCount) == 0 else { return nil }
        return Bytes.rest(b, from: Bytes.alignUp(magic.utf8CodeUnitCount + 1, 4))
    }

    /// Element 2 is the main image and 3 the companion image.
    public static func firmware(_ file: UnsafeRawBufferPointer, _ id: UInt32) -> UnsafeRawBufferPointer? {
        guard let c = contents(file, "QCOM-ATH12K-FW") else { return nil }
        var hit: UnsafeRawBufferPointer?
        _ = elements(c) { k, v in if k == id { hit = v; return false }; return true }
        return hit
    }

    public static func board(_ file: UnsafeRawBufferPointer, name: UnsafeRawBufferPointer, regulatory: Bool = false) -> UnsafeRawBufferPointer? {
        guard let c = contents(file, "QCA-ATH12K-BOARD") else { return nil }
        var hit: UnsafeRawBufferPointer?
        _ = elements(c) { k, v in
            guard k == (regulatory ? 1 : 0) else { return true }
            var match = false
            _ = elements(v) { k, d in
                if k == 0 && Bytes.equal(d, name) { match = true }
                if k == 1 && match { hit = d; return false }
                return true
            }
            return hit == nil
        }
        return hit
    }

    public static func boardName(vendor: UInt16, device: UInt16, subVendor: UInt16, subDevice: UInt16,
                                 chip: UInt32, board: UInt32, _ w: inout TextWriter) {
        w.text("bus=pci,vendor="); w.hexDigits(UInt64(vendor), digits: 4)
        w.text(",device="); w.hexDigits(UInt64(device), digits: 4)
        w.text(",subsystem-vendor="); w.hexDigits(UInt64(subVendor), digits: 4)
        w.text(",subsystem-device="); w.hexDigits(UInt64(subDevice), digits: 4)
        fallbackTail(chip, board, &w)
    }

    public static func fallbackName(chip: UInt32, board: UInt32, _ w: inout TextWriter) {
        w.text("bus=pci"); fallbackTail(chip, board, &w)
    }

    static func fallbackTail(_ chip: UInt32, _ board: UInt32, _ w: inout TextWriter) {
        w.text(",qmi-chip-id="); w.decimal(UInt64(chip))
        w.text(",qmi-board-id="); w.decimal(UInt64(board))
    }
}

public struct QCAWirelessInfo {
    public var chip: UInt32 = 0
    public var family: UInt32 = 0
    public var board: UInt32 = 0xff
    public var soc: UInt32 = 0
    public var firmware: UInt32 = 0
    public var radios: UInt8 = 0
    public var build = HardwareName()
}

public struct QCACopyEngine {
    public var pipe: UInt32, direction: UInt32, entries: UInt32, bytes: UInt32, flags: UInt32
    public init(_ p: UInt32, _ d: UInt32, _ e: UInt32, _ b: UInt32, _ f: UInt32) {
        pipe = p; direction = d; entries = e; bytes = b; flags = f
    }
}

public struct QCAServiceRoute {
    public var service: UInt32, direction: UInt32, pipe: UInt32
    public init(_ s: UInt32, _ d: UInt32, _ p: UInt32) { service = s; direction = d; pipe = p }
}

/// Bring-up conversation with Wi-Fi firmware over QMI. Call the steps in
/// declaration order.
public struct QCAWirelessLoader<C: MessageChannel, K: DriverClock> {
    public static var service: UInt32 { 0x45 }
    public var client: QMIClient<C, K>
    public private(set) var info = QCAWirelessInfo()
    public var memoryBudget: UInt64 = 128 << 20

    public init(_ client: QMIClient<C, K>) { self.client = client; self.client.timeout = 10_000_000 }

    mutating func ask(_ id: UInt16, _ b: (inout QMIBuilder) -> Void) -> DriverStatus {
        client.call(id, b) != nil ? .success : (client.lastError == 0xffff ? .timedOut : .fault)
    }

    public mutating func register() -> DriverStatus {
        let s = ask(0x20) { q in
            q.field(0x10, 1, 1); q.field(0x15, 0x4b4e_454c)
            q.field(0x16, 1, 1); q.field(0x17, 1, 1); q.field(0x18, 1, 1); q.field(0x1b, 1, 1)
        }
        guard s == .success else { return s }
        return ask(0x34) { q in
            q.field(0x10, 1); q.field(0x13, 0x0e, 1); q.field(0x14, 1, 1); q.field(0x16, 1, 1)
            q.field(0x17, 1, 1); q.field(0x1a, 0, 1); q.field(0x1c, 0, 1); q.field(0x27, 0x18, 8)
        }
    }

    /// Grants the memory firmware asks for. `allocate` returns a device
    /// address for (bytes, kind).
    public mutating func provideMemory(_ allocate: (UInt32, UInt32) -> UInt64?) -> DriverStatus {
        guard let m = client.waitFor(0x35) else { return .timedOut }
        guard let f = m.field(1), f.count >= 1 else { return .fault }
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 104) { grants -> DriverStatus in
            var r = ByteReader(f)
            let n = Int(r.u8())
            guard n <= 52 else { return .fault }
            var total: UInt64 = 0, i = 0
            while i < n {
                let size = r.u32(), kind = r.u32()
                r.skip(Int(r.u8()) * 13)
                guard r.ok else { return .fault }
                total += UInt64(size)
                guard total <= memoryBudget else { return .exhausted }
                grants[i * 2 + 1] = UInt64(size) | UInt64(kind) << 32
                i += 1
            }
            i = 0
            while i < n {
                let g = grants[i * 2 + 1]
                guard let a = allocate(UInt32(truncatingIfNeeded: g), UInt32(g >> 32)) else { return .exhausted }
                grants[i * 2] = a
                i += 1
            }
            let s = ask(0x36) { q in
                q.begin(1); q.put(UInt64(n), 1)
                var k = 0
                while k < n { q.put(grants[k * 2], 8); q.put(grants[k * 2 + 1], 8); q.put(0, 1); k += 1 }
                q.end()
            }
            guard s == .success else { return s }
            return client.waitFor(0x37) != nil ? .success : .timedOut
        }
    }

    public mutating func identify() -> DriverStatus {
        guard let m = client.call(0x24) else { return client.lastError == 0xffff ? .timedOut : .fault }
        if let f = m.field(0x10), f.count == 8 { info.chip = Bytes.r32(f, 0); info.family = Bytes.r32(f, 4) }
        info.board = m.value(0x11, 4).map { UInt32($0) } ?? 0xff
        info.soc = UInt32(m.value(0x12, 4) ?? 0)
        info.firmware = Bytes.r32(m.field(0x13) ?? Bytes.empty, 0)
        info.radios = UInt8(m.value(0x15, 1) ?? 0)
        if let f = m.field(0x14) {
            info.build = HardwareName()
            var i = 0
            while i < f.count { let c = f[i]; info.build.append(c > 0x20 && c < 0x7f ? c : 0x5f); i += 1 }
        }
        return .success
    }

    /// Kind 4 is regulatory data, 5 calibration; nil picks the board format.
    public mutating func download(_ file: UnsafeRawBufferPointer, kind: UInt8? = nil) -> DriverStatus {
        guard file.count > 0, file.count < 16 << 20 else { return .invalidArgument }
        let k = kind ?? (Bytes.r32(file, 0) == 0x464c_457f ? 1 : 0)
        let id = UInt64(info.board)
        var o = 0, seg: UInt64 = 0
        while o < file.count {
            let left = file.count - o, n = min(left, 6144)
            let part = Bytes.part(file, o, n)
            let s = ask(0x25) { q in
                q.field(1, 1, 1); q.field(0x10, id); q.field(0x11, UInt64(left)); q.field(0x12, seg)
                q.begin(0x13); q.put(UInt64(n), 2); q.raw(part); q.end()
                q.field(0x14, n == left ? 1 : 0, 1); q.field(0x15, UInt64(k), 1)
            }
            guard s == .success else { return s }
            o += n; seg += 1
        }
        return .success
    }

    public mutating func finish(companion: DMABuffer) -> DriverStatus {
        let s = ask(0x3c) { q in q.field(1, companion.device, 8); q.field(2, companion.length) }
        guard s == .success else { return s }
        return client.waitFor(0x38) != nil ? .success : .timedOut
    }

    public mutating func configure(_ engines: UnsafeBufferPointer<QCACopyEngine>, _ routes: UnsafeBufferPointer<QCAServiceRoute>,
                                   shadows: UnsafeBufferPointer<UInt32>) -> DriverStatus {
        guard engines.count <= 12, routes.count <= 24, shadows.count <= 60 else { return .invalidArgument }
        return ask(0x23) { q in
            q.field(0x10, Bytes.view("WIN"))
            q.begin(0x11); q.put(UInt64(engines.count), 1)
            var i = 0
            while i < engines.count {
                let e = engines[i]
                q.put(UInt64(e.pipe), 4); q.put(UInt64(e.direction), 4); q.put(UInt64(e.entries), 4)
                q.put(UInt64(e.bytes), 4); q.put(UInt64(e.flags), 4); i += 1
            }
            q.end()
            q.begin(0x12); q.put(UInt64(routes.count), 1)
            i = 0
            while i < routes.count {
                q.put(UInt64(routes[i].service), 4); q.put(UInt64(routes[i].direction), 4); q.put(UInt64(routes[i].pipe), 4); i += 1
            }
            q.end()
            if shadows.count > 0 {
                q.begin(0x17); q.put(UInt64(shadows.count), 1)
                i = 0
                while i < shadows.count { q.put(UInt64(shadows[i]), 4); i += 1 }
                q.end()
            }
        }
    }

    public mutating func setRunning(_ on: Bool) -> DriverStatus {
        ask(0x22) { q in q.field(1, on ? 0 : 4); q.field(0x10, 0, 1) }
    }
}

/// Transport framing on the Wi-Fi copy engines.
public struct HTCFrame {
    public var endpoint: UInt8
    public var payload: UnsafeRawBufferPointer
    public var trailer: UnsafeRawBufferPointer

    public init?(_ b: UnsafeRawBufferPointer) {
        let n = Int(Bytes.r16(b, 2))
        guard b.count >= 8, n <= b.count - 8 else { return nil }
        endpoint = b[0]
        let t = b[1] & 2 != 0 ? Int(b[4]) : 0
        guard t <= n else { return nil }
        payload = Bytes.part(b, 8, n - t); trailer = Bytes.part(b, 8 + n - t, t)
    }

    public func forEachCredit(_ body: (UInt8, UInt8) -> Void) {
        var o = 0
        while trailer.count - o >= 4 {
            let n = Int(trailer[o + 1])
            guard n <= trailer.count - o - 4 else { return }
            if trailer[o] == 1 {
                var k = 0
                while k + 4 <= n { body(trailer[o + 4 + k], trailer[o + 5 + k]); k += 4 }
            }
            o += 4 + n
        }
    }

    public static func encode(_ endpoint: UInt8, sequence: UInt8, credit: Bool, _ p: UnsafeRawBufferPointer,
                              into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard p.count <= 0xffff else { return nil }
        var w = ByteWriter(out)
        w.u8(endpoint); w.u8(credit ? 1 : 0); w.u16(UInt16(p.count)); w.u8(0); w.u8(sequence); w.u16(0); w.raw(p)
        return w.result
    }

    public static func ready(_ p: UnsafeRawBufferPointer) -> (credits: UInt16, size: UInt16, endpoints: UInt8)? {
        guard p.count >= 8, Bytes.r16(p, 0) == 1, Bytes.r16(p, 4) > 0 else { return nil }
        return (Bytes.r16(p, 2), Bytes.r16(p, 4), p[6])
    }

    public static var controlService: UInt16 { 0x100 }
    public static var dataService: UInt16 { 0x300 }

    public static func connect(_ service: UInt16, credits: UInt8?, into out: UnsafeMutableRawBufferPointer) -> Int? {
        var w = ByteWriter(out)
        w.u16(2); w.u16(service); w.u16(credits.map { UInt16($0) << 8 } ?? 8); w.u16(0)
        return w.result
    }

    public static func connected(_ p: UnsafeRawBufferPointer) -> (service: UInt16, endpoint: UInt8, limit: UInt16)? {
        guard p.count >= 8, Bytes.r16(p, 0) == 3, p[4] == 0 else { return nil }
        return (Bytes.r16(p, 2), p[5], Bytes.r16(p, 6))
    }

    public static func complete(into out: UnsafeMutableRawBufferPointer) -> Int? {
        var w = ByteWriter(out); w.u32(5); w.u64(0); return w.result
    }
}

/// Control messages between the host and Wi-Fi firmware.
public struct WMIMessage {
    public static var serviceReady: UInt32 { 1 }
    public static var ready: UInt32 { 2 }
    public static var scan: UInt32 { 0x3001 }
    public static var management: UInt32 { 0x7001 }
    public let id: UInt32
    public let body: UnsafeRawBufferPointer

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 4 else { return nil }
        id = Bytes.r32(b, 0) & 0xff_ffff; body = Bytes.rest(b, from: 4)
    }

    public func field(_ tag: UInt16) -> UnsafeRawBufferPointer? {
        var o = 0
        while body.count - o >= 4 {
            let n = Int(Bytes.r16(body, o))
            guard n <= body.count - o - 4 else { return nil }
            if Bytes.r16(body, o + 2) == tag { return Bytes.part(body, o + 4, n) }
            o += 4 + n
        }
        return nil
    }

    public var address: UInt64? {
        guard id == Self.ready, let f = field(35), f.count >= 36, Bytes.r32(f, 32) == 0 else { return nil }
        return LinkAddress.read(f, 24)
    }

    public var received: (frame: UnsafeRawBufferPointer, mhz: UInt16, dBm: Int8)? {
        guard id == Self.management, let h = field(44), h.count >= 68, let d = field(17) else { return nil }
        let n = Int(Bytes.r32(h, 16)), f = Bytes.r32(h, 64)
        guard n > 0, n <= d.count, f <= 7200, WirelessChannel.band(UInt16(f)) != nil else { return nil }
        let dbm = Int(min(Bytes.r32(h, 4), 95)) - 95
        return (Bytes.part(d, 0, n), UInt16(f), Int8(dbm))
    }

    public static func header(_ tag: UInt16, _ n: Int) -> UInt32 { UInt32(tag) << 16 | UInt32(truncatingIfNeeded: n) & 0xffff }
}
