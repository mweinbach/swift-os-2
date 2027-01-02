public struct QCABluetoothVersion: Equatable {
    public var product: UInt32
    public var patch: UInt16
    public var rom: UInt16
    public var soc: UInt32
    /// Two hex digits used in firmware file names.
    public var romCode: UInt8 { UInt8(((rom & 0xf00) >> 4) | (rom & 0xf)) }
    public init(product: UInt32, patch: UInt16, rom: UInt16, soc: UInt32) {
        self.product = product; self.patch = patch; self.rom = rom; self.soc = soc
    }
}

/// Header of a TLV patch image.
public struct QCABluetoothPatch: Equatable {
    public var product: UInt16
    public var rom: UInt16
    public var version: UInt16
    public var downloadMode: UInt8
    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 28, b[0] == 1 else { return nil }
        downloadMode = b[14]; product = Bytes.r16(b, 16); rom = Bytes.r16(b, 18); version = Bytes.r16(b, 20)
    }
}

/// Firmware download for Qualcomm Bluetooth controllers of the WCN3991
/// generation and later, which answer in command-complete events.
public enum QCABluetooth {
    public static var segmentBytes: Int { 243 }

    public static func baudCode(_ baud: UInt32) -> UInt8? {
        switch baud {
        case 115_200: return 0
        case 230_400: return 5
        case 460_800: return 7
        case 921_600: return 10
        case 1_000_000: return 11
        case 2_000_000: return 13
        case 3_000_000: return 14
        case 3_200_000: return 17
        default: return nil
        }
    }

    static func edl<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>, _ sub: UInt8,
                                                     _ out: UnsafeMutableRawBufferPointer) -> Int? {
        var c = sub
        let (s, n) = withUnsafeBytes(of: &c) { h.command(0xfc00, $0, into: out) }
        return s == .success && n >= 2 && out[1] == sub ? n : nil
    }

    public static func version<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>) -> QCABluetoothVersion? {
        withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { b -> QCABluetoothVersion? in
            guard edl(&h, 0x19, b) == 15 else { return nil }
            let r = Bytes.frozen(b)
            let v = QCABluetoothVersion(product: Bytes.r32(r, 3), patch: Bytes.r16(r, 7), rom: Bytes.r16(r, 9), soc: Bytes.r32(r, 11))
            return v.soc != 0 && v.rom != 0 ? v : nil
        }
    }

    public static func boardID<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>) -> UInt16? {
        withUnsafeTemporaryAllocation(byteCount: 8, alignment: 4) { b -> UInt16? in
            guard let n = edl(&h, 0x23, b), n >= 5 else { return nil }
            return Bytes.r16be(Bytes.frozen(b), 3)
        }
    }

    /// Asks the controller to change speed. The host follows after a pause.
    public static func requestBaud<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>, _ baud: UInt32) -> DriverStatus {
        guard var code = baudCode(baud) else { return .unsupported }
        return withUnsafeBytes(of: &code) { h.send(0xfc48, $0) }
    }

    /// Whether the controller skips acknowledgements for this image.
    public static func skipsAcks(_ image: UnsafeRawBufferPointer) -> Bool? {
        if Bytes.r32(image, 0) == 0x464c_457f { return image.count >= 52 ? true : nil }
        let head = Bytes.r32(image, 0)
        guard image.count >= 4, Int(head >> 8) <= image.count - 4 else { return nil }
        switch head & 0xff {
        case 1: return image.count >= 28 ? image[14] & 1 != 0 : nil
        case 2, 4: return false
        default: return nil
        }
    }

    public static func download<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>, _ image: UnsafeRawBufferPointer) -> DriverStatus {
        guard let skip = skipsAcks(image) else { return .invalidArgument }
        return withUnsafeTemporaryAllocation(byteCount: 256, alignment: 1) { b -> DriverStatus in
            let reply = Bytes.part(b, 248, 8)
            var o = 0
            while o < image.count {
                let n = min(segmentBytes, image.count - o)
                b[0] = 0x1e; b[1] = UInt8(n)
                Bytes.copy(Bytes.part(image, o, n), into: b, at: 2)
                o += n
                let cmd = Bytes.frozen(b, n + 2)
                if skip && o < image.count {
                    let s = h.send(0xfc00, cmd)
                    guard s == .success else { return s }
                } else {
                    let (s, len) = h.command(0xfc00, cmd, into: reply)
                    guard s == .success else { return s }
                    guard len == 2, reply[1] == 0x1e else { return .fault }
                }
            }
            return .success
        }
    }

    /// Adjusts a writable copy of the configuration image.
    public static func prepareConfig(_ image: UnsafeMutableRawBufferPointer, baud: UInt32, inBandSleep: Bool,
                                     address: UInt64? = nil) -> DriverStatus {
        guard let code = baudCode(baud) else { return .unsupported }
        let r = Bytes.frozen(image)
        var o = 0
        if r.count >= 8 && r[0] == 4 { o = 4 }
        let head = Bytes.r32(r, o)
        let end = o + 4 + Int(head >> 8)
        guard head & 0xff == 2, end <= r.count else { return .invalidArgument }
        o += 4
        while o + 12 <= end {
            let tag = Bytes.r16(r, o), n = Int(Bytes.r16(r, o + 2))
            let d = o + 12
            guard n <= end - d else { return .invalidArgument }
            switch tag {
            case 2:
                guard n == 6 else { return .invalidArgument }
                if let address { Bytes.putLE(address, width: 6, into: image, at: d) }
            case 17:
                guard n >= 3 else { return .invalidArgument }
                image[d] = inBandSleep ? image[d] | 0x80 : image[d] & 0x7f
                image[d + 1] = code
            case 27:
                guard n >= 1 else { return .invalidArgument }
                if inBandSleep { image[d] |= 1 }
            default: break
            }
            o = d + n
        }
        return .success
    }

    public static func finish<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>) -> DriverStatus {
        let s = h.command(0xfc17) { w in w.u8(0x14); w.u8(0) }
        return s == .success ? h.initialize() : s
    }

    /// Sets the public address of a running controller. Unlike HCI, this
    /// command takes the address most significant byte first.
    /// The reply may be a command-complete or a vendor event.
    public static func setAddress<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>, _ a: UInt64) -> DriverStatus {
        let s = withUnsafeBytes(of: (a << 16).byteSwapped.littleEndian) { h.send(0xfc14, Bytes.part($0, 0, 6)) }
        guard s == .success else { return s }
        let start = h.clock.now(), budget = h.timeoutMicroseconds * (h.clock.ticksPerSecond / 1000) / 1000
        while h.clock.now() &- start < budget {
            guard let (t, n) = h.transport.receive(into: h.scratch) else { h.clock.relax(); continue }
            let e = Bytes.frozen(h.scratch, n)
            guard t == .event, HCI.length(t, e) == n else { continue }
            if e[0] == 0xff { return .success }
            if e[0] == 0x0e && n >= 5 && Bytes.r16(e, 3) == 0xfc14 { return Bytes.r8(e, 5) == 0 ? .success : .denied }
            if e[0] == 0x0f && n >= 6 && Bytes.r16(e, 4) == 0xfc14 && e[2] != 0 { return .denied }
        }
        return .timedOut
    }

    /// Copies the firmware build label to `out`.
    public static func buildLabel<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>, into out: UnsafeMutableRawBufferPointer) -> Int? {
        withUnsafeTemporaryAllocation(byteCount: 256, alignment: 1) { b -> Int? in
            guard let n = edl(&h, 0x20, b), n >= 3, 3 + Int(b[2]) <= n else { return nil }
            let k = min(Int(b[2]), out.count)
            Bytes.copy(Bytes.part(Bytes.frozen(b), 3, k), into: out)
            return k
        }
    }

    /// "qca/hmtbtfw20.tlv" for WCN7850 ROM 2.0.
    public static func patchPath(_ v: QCABluetoothVersion, _ w: inout TextWriter) {
        w.text("qca/hmtbtfw"); w.hexDigits(UInt64(v.romCode), digits: 2); w.text(".tlv")
    }

    /// "qca/hmtnv20.b10f" for a board, or "qca/hmtnv20.bin" when the board
    /// has no identity.
    public static func configPath(_ v: QCABluetoothVersion, board: UInt16, _ w: inout TextWriter) {
        w.text("qca/hmtnv"); w.hexDigits(UInt64(v.romCode), digits: 2)
        if board == 0 || board == 0xffff { w.text(".bin"); return }
        w.text(".b")
        w.hexDigits(UInt64(board), digits: board > 0xfff ? 4 : board > 0xff ? 3 : 2)
    }

    /// The board's configuration, falling back to the generic one.
    public static func config<F: FirmwareStore>(_ fw: F, _ v: QCABluetoothVersion, board: UInt16) -> (image: UnsafeRawBufferPointer, generic: Bool)? {
        withUnsafeTemporaryAllocation(byteCount: 32, alignment: 1) { b -> (image: UnsafeRawBufferPointer, generic: Bool)? in
            var w = TextWriter(storage: b)
            configPath(v, board: board, &w)
            let generic = board == 0 || board == 0xffff
            if let i = fw.image(w.written) { return (i, generic) }
            if generic { return nil }
            w = TextWriter(storage: b)
            configPath(v, board: 0, &w)
            return fw.image(w.written).map { ($0, true) }
        }
    }

    /// The placeholder address stored in a configuration image.
    public static func configAddress(_ r: UnsafeRawBufferPointer) -> UInt64? {
        var o = r.count >= 8 && r[0] == 4 ? 4 : 0
        let head = Bytes.r32(r, o), end = o + 4 + Int(head >> 8)
        guard head & 0xff == 2, end <= r.count else { return nil }
        o += 4
        while o + 12 <= end {
            let n = Int(Bytes.r16(r, o + 2))
            guard n <= end - o - 12 else { return nil }
            if Bytes.r16(r, o) == 2 { return n == 6 ? BluetoothAddress.read(r, o + 12) : nil }
            o += 12 + n
        }
        return nil
    }

    public static func shutdown<T: HCITransport, C: DriverClock>(_ h: inout BluetoothHost<T, C>) -> DriverStatus {
        h.command(0xfc08).0
    }
}

/// In-band sleep signalling between H4 packets.
public struct QCAInBandSleep {
    public static var sleep: UInt8 { 0xfe }
    public static var wake: UInt8 { 0xfd }
    public static var ack: UInt8 { 0xfc }
    public private(set) var awake = false
    public init() {}

    /// Returns the byte to send back, if any.
    public mutating func received(_ b: UInt8) -> UInt8? {
        switch b {
        case Self.wake: return Self.ack
        case Self.ack: awake = true
        default: break
        }
        return nil
    }

    public mutating func beforeSending() -> UInt8? { awake ? nil : Self.wake }
    public mutating func idle() -> UInt8? { guard awake else { return nil }; awake = false; return Self.sleep }
}
