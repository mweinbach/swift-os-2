// Trusted applications that firmware loads before the kernel starts, reached
// through the older QSEECOM calls. Retail Snapdragon laptops keep their TPM
// behind this interface.

/// The implementation behind the TPM, as the secure world reports it.
public enum QualcommTPMBackend: UInt32 {
    case firmware = 0x6654_504d
    case discrete = 0x6454_504d
    case secureProcessor = 0x7354_504d

    public var label: StaticString {
        switch self {
        case .firmware: return "firmware"
        case .discrete: return "discrete"
        case .secureProcessor: return "secure-processor"
        }
    }
}

public extension QualcommSecureMonitor {
    /// The raw four-character code of the TPM backend.
    mutating func tpmBackendCode() -> UInt32? {
        let f = call(Self.function(service: 0x20, command: 1, fast: true), 0)
        return f.status == 0 ? UInt32(truncatingIfNeeded: f.x1) : nil
    }

    mutating func tpmBackend() -> QualcommTPMBackend? {
        tpmBackendCode().flatMap { QualcommTPMBackend(rawValue: $0) }
    }

    mutating func qseecomVersion() -> UInt32? {
        let f = call(Self.function(service: 6, command: 3), 1, 10)
        return f.status == 0 ? UInt32(truncatingIfNeeded: f.x1) : nil
    }

    /// Shares a firmware-owned window with the secure world for this
    /// system alone. The handle is zero when bridges are not offered.
    mutating func shareFirmwareWindow(_ region: MMIORange) -> UInt64? {
        guard region.isValid, (region.base | region.length) & 0xfff == 0 else { return nil }
        let f = call(Self.function(service: 0x0c, command: 0x1e), 4, region.base, region.base | 6,
                     region.length | 6 << 2 | 2, 0)
        if f.status == -1 || f.status == -4 || (f.status == 0 && f.x1 == 4) { return 0 }
        return f.status == 0 && f.x1 == 0 ? f.x2 : nil
    }
}

public struct QSEECOMClient<Conduit: SecureCallConduit> {
    public var monitor: QualcommSecureMonitor<Conduit>
    let request: DMABuffer
    let reply: DMABuffer
    let extra: DMABuffer
    public private(set) var lastResult: UInt32 = 0
    public private(set) var lastStatus = DriverStatus.success
    public private(set) var lastType: UInt64 = 0

    public static var memoryBytes: Int { 3 * 4096 }

    /// `memory` holds three pages that the secure world can reach.
    public init?(monitor: QualcommSecureMonitor<Conduit>, memory: DMABuffer) {
        guard memory.physical & 0xfff == 0, let a = memory.slice(0, 4096), let b = memory.slice(4096, 4096),
              let c = memory.slice(8192, 4096) else { return nil }
        self.monitor = monitor
        request = a; reply = b; extra = c
    }

    private mutating func finish(_ f: SecureCallFrame) -> DriverStatus {
        lastResult = UInt32(truncatingIfNeeded: f.x1)
        lastType = f.x2
        lastStatus = Self.outcome(f)
        return lastStatus
    }

    private static func outcome(_ f: SecureCallFrame) -> DriverStatus {
        guard f.status == 0 else { return QualcommSecureMonitor<Conduit>.status(f) }
        switch UInt32(truncatingIfNeeded: f.x1) {
        case 0: return .success
        // The application wants a listener on this side, which we lack.
        case 1, 2: return .notReady
        default: return .fault
        }
    }

    /// Identifier of a loaded application.
    public mutating func find(_ name: StaticString) -> UInt32? {
        let n = Bytes.view(name)
        guard n.count > 0, n.count < 64 else { return nil }
        let b = Bytes.part(request.cpu, 0, 64)
        Bytes.wipe(b)
        Bytes.copy(n, into: b)
        monitor.conduit.flush(b)
        let f = monitor.call(QualcommSecureMonitor<Conduit>.function(owner: 50, service: 1, command: 3), 0x22,
                             request.physical, UInt64(n.count))
        guard finish(f) == .success, f.x2 == 0xee01 else { return nil }
        return UInt32(truncatingIfNeeded: f.x3)
    }

    /// Sends a request that starts with up to two words and is padded with
    /// zeros. The reply stays valid until the next call.
    public mutating func send(_ app: UInt32, _ command: UInt32, _ argument: UInt32 = 0,
                              requestBytes: Int = 4, replyBytes: Int = 12) -> UnsafeRawBufferPointer? {
        guard requestBytes >= 4, requestBytes <= 4096, replyBytes > 0, replyBytes <= 4096 else { return nil }
        let q = Bytes.part(request.cpu, 0, requestBytes), r = Bytes.part(reply.cpu, 0, replyBytes)
        let x = Bytes.part(extra.cpu, 0, 64)
        Bytes.wipe(q); Bytes.wipe(r); Bytes.wipe(x)
        Bytes.w32(command, q, 0)
        Bytes.w32(argument, q, 4)
        // Calls with more than four arguments pass the rest in memory.
        Bytes.w64(reply.physical, x, 0)
        Bytes.w64(UInt64(replyBytes), x, 8)
        monitor.conduit.flush(q); monitor.conduit.flush(r); monitor.conduit.flush(x)
        let f = monitor.call(QualcommSecureMonitor<Conduit>.function(owner: 48, service: 0, command: 1), 0x885,
                             UInt64(app), request.physical, UInt64(requestBytes), extra.physical)
        monitor.conduit.flush(r)
        return finish(f) == .success ? Bytes.frozen(r) : nil
    }
}

/// Firmware TPM in the `qcom.tz.tpm` application. Commands travel through a
/// command response buffer in memory that firmware reserved.
public struct QSEECOMTPMTransport<Conduit: SecureCallConduit>: TPMTransport {
    public var client: QSEECOMClient<Conduit>
    public private(set) var app: UInt32?
    public private(set) var version: UInt32 = 0
    public private(set) var window = MMIORange()
    public private(set) var lastStatus = DriverStatus.success
    public private(set) var lastControl: UInt32 = 0
    var area = Bytes.emptyMutable
    var command = Bytes.emptyMutable
    var reply = Bytes.emptyMutable

    public static var windowBytes: UInt64 { 0x3000 }
    public var interface: TPMInterface { .trustedApplication }
    public var isAttached: Bool { area.count > 0 }

    public init(client: QSEECOMClient<Conduit>) { self.client = client }

    /// Finds the application and learns where its buffer window lies. The
    /// caller maps that window and hands it to `attach`.
    public mutating func locate() -> DriverStatus {
        guard client.monitor.tpmBackend() == .firmware, let id = client.find("qcom.tz.tpm") else { return .unsupported }
        guard let v = client.send(id, 0x1000), Bytes.r32(v, 0) == 0 else { return .fault }
        version = Bytes.r32(v, 8)
        guard let w = client.send(id, 0x4012) else { return .fault }
        let base = Bytes.r64(w, 4)
        guard base != 0, base & 0xfff == 0, base <= UInt64.max - Self.windowBytes else { return .fault }
        app = id
        window = MMIORange(base: base, length: Self.windowBytes)
        return .success
    }

    private func buffer(_ at: Int, in m: UnsafeMutableRawBufferPointer) -> UnsafeMutableRawBufferPointer? {
        let r = Bytes.frozen(m)
        let n = Int(Bytes.r32(r, at)), base = Bytes.r64(r, at + 4)
        guard n >= 10, base >= window.base, base - window.base >= 0x30, base - window.base < Self.windowBytes,
              Bytes.fits(m.count, at: Int(base - window.base), length: n) else { return nil }
        return Bytes.part(m, Int(base - window.base), n)
    }

    private mutating func run(_ code: UInt32) -> Bool {
        guard let app else { return false }
        guard client.send(app, code, 0x400, requestBytes: 0x408, replyBytes: 0x404) != nil else {
            lastStatus = client.lastStatus
            return false
        }
        return true
    }

    /// Adopts the buffer layout that firmware left in the window.
    public mutating func attach(_ memory: UnsafeMutableRawBufferPointer, announce: Bool = false) -> DriverStatus {
        guard app != nil, memory.count == Int(Self.windowBytes) else { return .invalidArgument }
        client.monitor.conduit.flush(memory)
        guard let c = buffer(0x18, in: memory), let r = buffer(0x24, in: memory) else { return .fault }
        area = memory; command = c; reply = r
        // Tells the application that its storage path is usable. Firmware
        // that keeps TPM state in its own flash answers without this.
        if announce { _ = run(0x4014) }
        lastStatus = .success
        return .success
    }

    public mutating func detach() {
        area = Bytes.emptyMutable; command = Bytes.emptyMutable; reply = Bytes.emptyMutable
    }

    public mutating func transact(command cmd: UnsafeRawBufferPointer, response: UnsafeMutableRawBufferPointer) -> Int? {
        let tag = Bytes.r16be(cmd, 0)
        guard isAttached, cmd.count >= 10, cmd.count <= command.count, Int(Bytes.r32be(cmd, 2)) == cmd.count,
              tag == 0x8001 || tag == 0x8002 else { return nil }
        // The two buffers may overlap, so clear before filling.
        Bytes.wipe(Bytes.part(reply, 0, 10))
        Bytes.copy(cmd, into: command)
        Bytes.w32(0, area, 0x00)
        Bytes.w32(0, area, 0x04)
        Bytes.w32(0, area, 0x08)
        Bytes.w32(1, area, 0x0c)
        client.monitor.conduit.flush(area)
        lastStatus = .success
        let ran = run(0x4008)
        client.monitor.conduit.flush(area)
        let r = Bytes.frozen(area)
        lastControl = Bytes.r32(r, 0x04)
        guard ran else { return nil }
        guard Bytes.r32(r, 0x0c) & 1 == 0, lastControl & 1 == 0 else { lastStatus = .fault; return nil }
        let out = Bytes.frozen(reply)
        let n = Int(Bytes.r32be(out, 2)), t = Bytes.r16be(out, 0)
        guard n >= 10, n <= reply.count, n <= response.count, t == 0x8001 || t == 0x8002 else {
            lastStatus = .fault
            return nil
        }
        Bytes.copy(Bytes.part(out, 0, n), into: response)
        Bytes.wipe(Bytes.part(reply, 0, n))
        Bytes.wipe(Bytes.part(command, 0, cmd.count))
        return n
    }
}
