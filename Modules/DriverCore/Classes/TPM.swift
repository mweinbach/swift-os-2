public enum TPMProperty: UInt32 {
    case family = 0x100
    case revision = 0x102
    case manufacturer = 0x105
    case vendorString1 = 0x106
    case vendorString2 = 0x107
    case firmwareVersion1 = 0x10b
    case firmwareVersion2 = 0x10c
    case pcrCount = 0x112
    case maximumCommand = 0x11e
    case maximumResponse = 0x11f
    case permanent = 0x200
    case startupClear = 0x201
}

public struct TPMIdentity: Equatable {
    public var manufacturer: UInt32 = 0
    public var revision: UInt32 = 0
    public var firmware: UInt64 = 0
    public var pcrCount: UInt32 = 0
    public var maximumCommand: UInt32 = 0
    public var ownerSet = false
    public var lockedOut = false
}

public struct TPMClockReading: Equatable {
    public var timeMilliseconds: UInt64
    public var clockMilliseconds: UInt64
    public var resetCount: UInt32
    public var restartCount: UInt32
    public var safe: Bool
}

public struct TPMNVPublic: Equatable {
    public var index: UInt32
    public var nameAlgorithm: UInt16
    public var attributes: UInt32
    public var size: UInt16
}

public extension TPMResult {
    /// TPM_RC_RETRY, TPM_RC_YIELDED, and TPM_RC_TESTING ask for a resend.
    var isTransient: Bool {
        if case .rejected(let c) = self { return c == 0x922 || c == 0x908 || c == 0x90a }
        return false
    }
}

public extension TPM2Client {
    private mutating func simple(_ code: UInt32, _ fill: (inout ByteWriter) -> Void) -> (TPMResult, ByteReader) {
        var w = ByteWriter(commandBuffer, bigEndian: true)
        w.u16(0x8001); w.u32(0); w.u32(code)
        fill(&w)
        guard let n = w.result else { return (.invalidArgument, ByteReader(Bytes.empty)) }
        w.patch(UInt64(n), 4, at: 2)
        let r = execute(size: n, tag: 0x8001)
        guard case .success(let len) = r else { return (r, ByteReader(Bytes.empty)) }
        return (r, ByteReader(response(len), bigEndian: true, at: 10))
    }

    /// A command with one handle authorized by an empty password.
    private mutating func authorized(_ code: UInt32, _ first: UInt32?, _ handle: UInt32,
                                     _ fill: (inout ByteWriter) -> Void) -> (TPMResult, ByteReader) {
        var w = ByteWriter(commandBuffer, bigEndian: true)
        w.u16(0x8002); w.u32(0); w.u32(code)
        if let first { w.u32(first) }
        w.u32(handle)
        w.u32(9); w.u32(0x4000_0009); w.zeros(5)
        fill(&w)
        guard let n = w.result else { return (.invalidArgument, ByteReader(Bytes.empty)) }
        w.patch(UInt64(n), 4, at: 2)
        let r = execute(size: n, tag: 0x8002)
        guard case .success(let len) = r else { return (r, ByteReader(Bytes.empty)) }
        var reader = ByteReader(response(len), bigEndian: true, at: 10)
        let size = Int(reader.u32())
        let params = reader.take(size)
        guard reader.ok else { return (.malformedResponse, reader) }
        return (r, ByteReader(params, bigEndian: true))
    }

    private func done(_ r: TPMResult) -> TPMResult {
        if case .success = r { return .success(byteCount: 0) }
        return r
    }

    /// TPM_RC_INITIALIZE means firmware already started the TPM.
    mutating func startup(resume: Bool = false) -> TPMResult {
        let r = simple(0x144) { $0.u16(resume ? 1 : 0) }.0
        return r == .rejected(code: 0x100) ? .success(byteCount: 0) : done(r)
    }

    mutating func shutdown(suspend: Bool = false) -> TPMResult { done(simple(0x145) { $0.u16(suspend ? 1 : 0) }.0) }
    mutating func selfTest(full: Bool) -> TPMResult { done(simple(0x143) { $0.u8(full ? 1 : 0) }.0) }

    mutating func property(_ p: TPMProperty) -> UInt32? {
        var (r, b) = simple(0x17a) { $0.u32(6); $0.u32(p.rawValue); $0.u32(1) }
        guard case .success = r else { return nil }
        b.skip(1)
        guard b.u32() == 6, b.u32() >= 1, b.u32() == p.rawValue else { return nil }
        let v = b.u32()
        return b.ok ? v : nil
    }

    mutating func identity() -> TPMIdentity? {
        guard let m = property(.manufacturer) else { return nil }
        var id = TPMIdentity()
        id.manufacturer = m
        id.revision = property(.revision) ?? 0
        id.firmware = UInt64(property(.firmwareVersion1) ?? 0) << 32 | UInt64(property(.firmwareVersion2) ?? 0)
        id.pcrCount = property(.pcrCount) ?? 0
        id.maximumCommand = property(.maximumCommand) ?? 0
        let perm = property(.permanent) ?? 0
        id.ownerSet = perm & 1 != 0
        id.lockedOut = perm & (1 << 9) != 0
        return id
    }

    /// Bit mask of PCRs allocated in the SHA-256 bank.
    mutating func sha256Bank() -> UInt32? {
        var (r, b) = simple(0x17a) { $0.u32(5); $0.u32(0); $0.u32(1) }
        guard case .success = r else { return nil }
        b.skip(1)
        guard b.u32() == 5 else { return nil }
        let banks = b.u32()
        guard banks <= 16 else { return nil }
        var mask: UInt32 = 0
        var i: UInt32 = 0
        while i < banks {
            let alg = b.u16()
            let sel = b.take(Int(b.u8()))
            if alg == 0x000b {
                var k = 0
                while k < min(sel.count, 4) { mask |= UInt32(sel[k]) << UInt32(k * 8); k += 1 }
            }
            i += 1
        }
        return b.ok ? mask : nil
    }

    mutating func readClock() -> TPMClockReading? {
        var (r, b) = simple(0x181) { _ in }
        guard case .success = r else { return nil }
        let c = TPMClockReading(timeMilliseconds: b.u64(), clockMilliseconds: b.u64(),
                                resetCount: b.u32(), restartCount: b.u32(), safe: b.u8() != 0)
        return b.ok ? c : nil
    }

    /// Only PCRs 16 and 23 accept a reset from locality 0.
    mutating func resetPCR(_ index: UInt8) -> TPMResult {
        guard index == 16 || index == 23 else { return .invalidArgument }
        return done(authorized(0x13d, nil, UInt32(index)) { _ in }.0)
    }

    /// Hashes up to 96 bytes inside the TPM.
    mutating func hashSHA256(_ data: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> TPMResult {
        guard data.count <= 96, out.count >= 32 else { return .invalidArgument }
        var (r, b) = simple(0x17d) { $0.u16(UInt16(data.count)); $0.raw(data); $0.u16(0x000b); $0.u32(0x4000_0007) }
        guard case .success = r else { return r }
        guard b.u16() == 32 else { return .malformedResponse }
        let d = b.take(32)
        guard b.ok else { return .malformedResponse }
        Bytes.copy(d, into: out)
        return .success(byteCount: 32)
    }

    mutating func nvPublic(_ index: UInt32) -> TPMNVPublic? {
        guard index >> 24 == 1 else { return nil }
        var (r, b) = simple(0x169) { $0.u32(index) }
        guard case .success = r else { return nil }
        var p = ByteReader(b.take(Int(b.u16())), bigEndian: true)
        let i = p.u32(), alg = p.u16(), attr = p.u32()
        p.skip(Int(p.u16()))
        let size = p.u16()
        guard b.ok, p.ok, i == index else { return nil }
        return TPMNVPublic(index: i, nameAlgorithm: alg, attributes: attr, size: size)
    }

    /// Reads an NV index that allows password-less reads with its own handle.
    mutating func nvRead(_ index: UInt32, offset: UInt16 = 0, into out: UnsafeMutableRawBufferPointer) -> TPMResult {
        guard index >> 24 == 1, out.count > 0, out.count <= 0xffff, out.count <= responseBuffer.count - 32 else { return .invalidArgument }
        var (r, b) = authorized(0x14e, index, index) { $0.u16(UInt16(out.count)); $0.u16(offset) }
        guard case .success = r else { return r }
        let n = Int(b.u16())
        let d = b.take(n)
        guard b.ok, n <= out.count else { return .malformedResponse }
        Bytes.copy(d, into: out)
        return .success(byteCount: n)
    }
}

// MARK: - Standard transports

/// TCG command response buffer. `control` starts at the control area named
/// in the ACPI table (offset 0x40 of the locality page).
public struct TPMCRBTransport<Regs: RegisterAccess, Clock: DriverClock>: TPMTransport {
    public var control: Regs
    public var clock: Clock
    let command: UnsafeMutableRawBufferPointer
    let reply: UnsafeMutableRawBufferPointer
    public var timeoutMicroseconds: UInt64 = 5_000_000

    public var interface: TPMInterface { .commandResponseBuffer }

    /// Where the buffers live, as (address, length) for command and response.
    public static func buffers<R: RegisterAccess>(_ control: inout R) -> (MMIORange, MMIORange) {
        (MMIORange(base: control.read64(0x1c), length: UInt64(control.read32(0x18))),
         MMIORange(base: control.read64(0x28), length: UInt64(control.read32(0x24))))
    }

    public init?(control: Regs, clock: Clock, command: UnsafeMutableRawBufferPointer, reply: UnsafeMutableRawBufferPointer) {
        guard control.apertureByteCount >= 0x30, command.count >= 64, reply.count >= 64 else { return nil }
        self.control = control; self.clock = clock; self.command = command; self.reply = reply
    }

    private mutating func settle(_ offset: UInt64) -> Bool {
        var regs = control
        let ok = clock.wait(microseconds: timeoutMicroseconds) { regs.read32(offset) == 0 }
        control = regs
        return ok
    }

    public mutating func transact(command cmd: UnsafeRawBufferPointer, response: UnsafeMutableRawBufferPointer) -> Int? {
        guard cmd.count >= 10, cmd.count <= command.count else { return nil }
        control.write32(1, 0x00) // ready
        guard settle(0x00), control.read32(0x04) & 1 == 0 else { return nil }
        defer { control.write32(2, 0x00); _ = settle(0x00) }
        Bytes.copy(cmd, into: command)
        control.barrier()
        control.write32(1, 0x0c)
        guard settle(0x0c), control.read32(0x04) & 1 == 0 else { return nil }
        let n = Int(Bytes.r32be(Bytes.frozen(reply), 2))
        guard n >= 10, n <= reply.count, n <= response.count else { return nil }
        Bytes.copy(Bytes.part(Bytes.frozen(reply), 0, n), into: response)
        return n
    }
}

/// Byte-wide access for the TIS FIFO interface.
public protocol TPMFIFORegisters {
    mutating func read8(_ offset: UInt64) -> UInt8
    mutating func write8(_ value: UInt8, _ offset: UInt64)
}

/// TCG PC client FIFO interface on locality 0.
public struct TPMFIFOTransport<Regs: TPMFIFORegisters, Clock: DriverClock>: TPMTransport {
    public var regs: Regs
    public var clock: Clock
    public var timeoutMicroseconds: UInt64 = 5_000_000
    public var interface: TPMInterface { .fifo }

    public init(regs: Regs, clock: Clock) { self.regs = regs; self.clock = clock }

    private mutating func waitFor(_ offset: UInt64, _ mask: UInt8, _ want: UInt8) -> Bool {
        var r = regs
        let ok = clock.wait(microseconds: timeoutMicroseconds) { r.read8(offset) & mask == want }
        regs = r
        return ok
    }

    private mutating func burst() -> Int {
        var r = regs
        var n = 0
        _ = clock.wait(microseconds: timeoutMicroseconds) {
            n = Int(r.read8(0x19)) | Int(r.read8(0x1a)) << 8
            return n > 0
        }
        regs = r
        return n
    }

    public mutating func transact(command: UnsafeRawBufferPointer, response: UnsafeMutableRawBufferPointer) -> Int? {
        guard command.count >= 10, response.count >= 10 else { return nil }
        regs.write8(0x02, 0x00)
        guard waitFor(0x00, 0xa0, 0xa0) else { return nil }
        defer { regs.write8(0x40, 0x18); regs.write8(0x20, 0x00) }
        regs.write8(0x40, 0x18)
        guard waitFor(0x18, 0x40, 0x40) else { return nil }
        var i = 0
        while i < command.count {
            var n = min(burst(), command.count - i)
            guard n > 0 else { return nil }
            while n > 0 { regs.write8(command[i], 0x24); i += 1; n -= 1 }
        }
        guard waitFor(0x18, 0x80, 0x80), regs.read8(0x18) & 0x08 == 0 else { return nil }
        regs.write8(0x20, 0x18)
        guard waitFor(0x18, 0x90, 0x90) else { return nil }
        i = 0
        var total = 10
        while i < total {
            var n = min(burst(), total - i)
            guard n > 0 else { return nil }
            while n > 0 { response[i] = regs.read8(0x24); i += 1; n -= 1 }
            if i == 10 {
                total = Int(Bytes.r32be(Bytes.frozen(response), 2))
                guard total >= 10, total <= response.count else { return nil }
            }
        }
        return total
    }
}

// MARK: - Measured boot

public struct TPMEvent {
    public var pcr: UInt32
    public var type: UInt32
    /// SHA-256 digest, or empty when the event carries none.
    public var sha256: UnsafeRawBufferPointer
    public var data: UnsafeRawBufferPointer
}

/// Reader for the TCG crypto-agile event log that UEFI leaves behind.
public struct TPMEventLog {
    let log: UnsafeRawBufferPointer
    let algorithms: UnsafeRawBufferPointer
    let first: Int

    public init?(_ log: UnsafeRawBufferPointer) {
        guard Bytes.r32(log, 0) == 0, Bytes.r32(log, 4) == 3 else { return nil }
        let size = Int(Bytes.r32(log, 28))
        guard let spec = Bytes.slice(log, at: 32, length: size), spec.count >= 29,
              Bytes.hasPrefix(spec, "Spec ID Event03") else { return nil }
        let count = Int(Bytes.r32(spec, 24))
        guard count > 0, count <= 16, let algs = Bytes.slice(spec, at: 28, length: count * 4) else { return nil }
        self.log = log
        algorithms = algs
        first = 32 + size
    }

    func digestSize(_ alg: UInt16) -> Int? {
        var o = 0
        while o < algorithms.count {
            if Bytes.r16(algorithms, o) == alg { return Int(Bytes.r16(algorithms, o + 2)) }
            o += 4
        }
        return nil
    }

    /// Returns false when the log is malformed. Zero padding ends the log.
    @discardableResult
    public func forEach(_ body: (TPMEvent) -> Void) -> Bool {
        var r = ByteReader(log, at: first)
        while r.remaining >= 12 {
            let pcr = r.u32(), type = r.u32(), count = r.u32()
            if count == 0 && type == 0 { return true }
            guard count > 0, Int(count) <= algorithms.count / 4 else { return false }
            var sha = Bytes.empty
            var i: UInt32 = 0
            while i < count {
                let alg = r.u16()
                guard let n = digestSize(alg) else { return false }
                let d = r.take(n)
                if alg == 0x000b && n == 32 { sha = d }
                i += 1
            }
            let data = r.take(Int(r.u32()))
            guard r.ok else { return false }
            body(TPMEvent(pcr: pcr, type: type, sha256: sha, data: data))
        }
        while r.remaining > 0 { if r.u8() != 0 { return false } }
        return true
    }

    /// Recomputes one PCR from the log.
    public func replay<E: CryptoEngine>(pcr: UInt32, engine: inout E, into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count >= 32 else { return false }
        var ok = true
        withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { buf in
            Bytes.wipe(buf)
            // Registers for a dynamic launch start out all ones.
            if pcr >= 17 && pcr <= 22 { var i = 0; while i < 32 { buf[i] = 0xff; i += 1 } }
            var started = false
            let walked = forEach { e in
                guard ok, e.pcr == pcr else { return }
                // EV_NO_ACTION events are informational, except that the
                // startup locality seeds the last byte of PCR 0.
                if e.type == 3 {
                    if pcr == 0 && !started && e.data.count == 17 && Bytes.hasPrefix(e.data, "StartupLocality") && e.data[15] == 0 {
                        buf[31] = e.data[16]
                    }
                    return
                }
                started = true
                guard e.sha256.count == 32 else { ok = false; return }
                Bytes.copy(e.sha256, into: buf, at: 32)
                var next: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
                let s = withUnsafeMutableBytes(of: &next) {
                    engine.digest(.sha256, key: .none, input: Bytes.frozen(buf), output: $0)
                }
                guard s == .success else { ok = false; return }
                withUnsafeBytes(of: next) { _ = Bytes.copy($0, into: buf) }
            }
            ok = ok && walked
            if ok { Bytes.copy(Bytes.frozen(buf, 32), into: out) }
        }
        return ok
    }
}

/// Decides which TPM commands an unprivileged client may send. The default
/// admits only queries, so a client cannot disturb keys or PCRs that
/// another operating system on the same machine relies on.
public struct TPMCommandPolicy {
    public var allowExtend = false
    public var allowNVRead = false
    public init(allowExtend: Bool = false, allowNVRead: Bool = false) {
        self.allowExtend = allowExtend
        self.allowNVRead = allowNVRead
    }

    public func admits(_ cmd: UnsafeRawBufferPointer) -> Bool {
        guard cmd.count >= 10, Int(Bytes.r32be(cmd, 2)) == cmd.count else { return false }
        let tag = Bytes.r16be(cmd, 0)
        guard tag == 0x8001 || tag == 0x8002 else { return false }
        switch Bytes.r32be(cmd, 6) {
        case 0x17a, 0x17b, 0x17c, 0x17d, 0x17e, 0x181, 0x169: return tag == 0x8001
        case 0x182: return allowExtend
        case 0x14e: return allowNVRead
        default: return false
        }
    }
}

public struct GuardedTPMTransport<Inner: TPMTransport>: TPMTransport {
    public var inner: Inner
    public var policy: TPMCommandPolicy
    public private(set) var refused = 0
    public var interface: TPMInterface { inner.interface }

    public init(_ inner: Inner, policy: TPMCommandPolicy = TPMCommandPolicy()) {
        self.inner = inner
        self.policy = policy
    }

    public mutating func transact(command: UnsafeRawBufferPointer, response: UnsafeMutableRawBufferPointer) -> Int? {
        guard policy.admits(command) else { refused += 1; return nil }
        return inner.transact(command: command, response: response)
    }
}
