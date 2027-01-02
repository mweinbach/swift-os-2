/// Registers x0 through x7 of a secure monitor call.
public struct SecureCallFrame: Equatable {
    public var x0: UInt64, x1: UInt64, x2: UInt64, x3: UInt64
    public var x4: UInt64, x5: UInt64, x6: UInt64, x7: UInt64

    public init(_ x0: UInt64 = 0, _ x1: UInt64 = 0, _ x2: UInt64 = 0, _ x3: UInt64 = 0,
                _ x4: UInt64 = 0, _ x5: UInt64 = 0, _ x6: UInt64 = 0, _ x7: UInt64 = 0) {
        self.x0 = x0; self.x1 = x1; self.x2 = x2; self.x3 = x3
        self.x4 = x4; self.x5 = x5; self.x6 = x6; self.x7 = x7
    }

    public var status: Int32 { Int32(truncatingIfNeeded: x0) }
}

/// Full-width monitor call plus the housekeeping that shared buffers need.
public protocol SecureCallConduit {
    mutating func call(_ frame: inout SecureCallFrame)
    /// Makes CPU writes to shared memory visible to the secure world and
    /// drops stale lines.
    mutating func flush(_ memory: UnsafeMutableRawBufferPointer)
    mutating func pause(milliseconds: UInt32)
}

/// Qualcomm SCM calls with up to four arguments, resumption of interrupted
/// calls, and bounded retries while the secure world is busy.
public struct QualcommSecureMonitor<Conduit: SecureCallConduit> {
    public var conduit: Conduit
    public var busyRetries = 20
    public private(set) var lastStatus: Int32 = 0

    public init(conduit: Conduit) { self.conduit = conduit }

    public static func function(owner: UInt32 = 2, service: UInt32, command: UInt32, fast: Bool = false) -> UInt64 {
        (fast ? 0xc000_0000 : 0x4000_0000) | UInt64(owner & 0x3f) << 24 | UInt64(service & 0xff) << 8 | UInt64(command & 0xff)
    }

    public mutating func call(_ function: UInt64, _ info: UInt64, _ a: UInt64 = 0, _ b: UInt64 = 0,
                              _ c: UInt64 = 0, _ d: UInt64 = 0) -> SecureCallFrame {
        var attempt = 0
        while true {
            var request = SecureCallFrame(function, info, a, b, c, d)
            var f = request
            conduit.call(&f)
            var resumes = 0
            while f.status == 1 && resumes < 100_000 {
                // x6 carries the continuation the secure world handed back.
                request.x0 = 1
                request.x6 = f.x6
                f = request
                conduit.call(&f)
                resumes += 1
            }
            // Status 2 parks the call on a wait queue that needs its own
            // interrupt. It is reported to the caller as busy.
            lastStatus = f.status
            if f.status == -12 && attempt < busyRetries {
                attempt += 1
                conduit.pause(milliseconds: 30)
                continue
            }
            return f
        }
    }

    public static func status(_ f: SecureCallFrame) -> DriverStatus {
        if f.status == 2 { return .busy }
        return QualcommSCM<NullConduit>.status(FirmwareCallResult(f.x0, f.x1))
    }

    public mutating func isAvailable(service: UInt32, command: UInt32) -> Bool {
        let f = call(Self.function(service: 6, command: 1), 1, 0x0200_0000 | UInt64(service & 0xff) << 8 | UInt64(command & 0xff))
        return f.status == 0 && f.x1 != 0
    }

    public mutating func supportsPeripheral(_ id: UInt32) -> Bool {
        guard isAvailable(service: 2, command: 7) else { return false }
        let f = call(Self.function(service: 2, command: 7), 1, UInt64(id))
        return f.status == 0 && f.x1 != 0
    }

    public mutating func initializeImage(_ id: UInt32, metadata: UInt64) -> DriverStatus {
        Self.status(call(Self.function(service: 2, command: 1), 0x82, UInt64(id), metadata))
    }

    public mutating func setupMemory(_ id: UInt32, _ region: MMIORange) -> DriverStatus {
        guard region.isValid else { return .invalidArgument }
        return Self.status(call(Self.function(service: 2, command: 2), 3, UInt64(id), region.base, region.length))
    }

    public mutating func authenticateAndReset(_ id: UInt32) -> DriverStatus {
        Self.status(call(Self.function(service: 2, command: 5), 1, UInt64(id)))
    }

    public mutating func shutdown(_ id: UInt32) -> DriverStatus {
        Self.status(call(Self.function(service: 2, command: 6), 1, UInt64(id)))
    }

    /// Turns on shared-memory bridges. There is no matching disable.
    public mutating func enableSharedBridges() -> DriverStatus {
        guard isAvailable(service: 0x0c, command: 0x1c) else { return .unsupported }
        let f = call(Self.function(service: 0x0c, command: 0x1c), 0)
        if f.status == 0 && f.x1 == 4 { return .unsupported }
        return Self.status(f)
    }

    public mutating func createSharedBridge(_ region: MMIORange) -> UInt64? {
        guard region.isValid, (region.base | region.length) & 0xfff == 0 else { return nil }
        let f = call(Self.function(service: 0x0c, command: 0x1e), 4, region.base | 6, region.base | 6, region.length | (1 << 9), 3)
        return f.status == 0 && f.x1 == 0 ? f.x2 : nil
    }

    public mutating func deleteSharedBridge(_ handle: UInt64) -> DriverStatus {
        Self.status(call(Self.function(service: 0x0c, command: 0x1d), 1, handle))
    }
}

struct NullConduit: FirmwareCallConduitDriver {
    mutating func call(_ f: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64) -> FirmwareCallResult { FirmwareCallResult(UInt64.max) }
}

// MARK: - QTEE object calls

/// One call on a QTEE object: up to two input buffers, one output buffer,
/// one input object, and one output object.
public struct QTEECall {
    public var object: UInt32
    public var op: UInt32
    public var input0: UnsafeRawBufferPointer?
    public var input1: UnsafeRawBufferPointer?
    public var output: UnsafeMutableRawBufferPointer?
    public var objectIn: UInt32?
    public var wantsObject = false
    public var outputLength = 0
    public var objectOut: UInt32 = 0

    public init(_ object: UInt32, _ op: UInt32) { self.object = object; self.op = op }
}

public protocol QTEEInvoker {
    mutating func invoke(_ call: inout QTEECall) -> DriverStatus
}

public extension QTEEInvoker {
    mutating func release(_ object: UInt32) {
        guard object > 1 else { return }
        var c = QTEECall(object, 0xffff)
        _ = invoke(&c)
    }

    /// Opens a service by its numeric identifier.
    mutating func open(service uid: UInt32) -> UInt32? {
        var reg = QTEECall(1, 5)
        reg.objectIn = 0
        reg.wantsObject = true
        guard invoke(&reg) == .success, reg.objectOut != 0 else { return nil }
        defer { release(reg.objectOut) }
        var id = uid.littleEndian
        return withUnsafeBytes(of: &id) { bytes -> UInt32? in
            var c = QTEECall(reg.objectOut, 0)
            c.input0 = bytes
            c.wantsObject = true
            return invoke(&c) == .success && c.objectOut != 0 ? c.objectOut : nil
        }
    }

    /// Packed QTEE version: major in bits 22-29, minor 12-19, patch 0-11.
    mutating func version() -> UInt32? {
        guard let s = open(service: 2033) else { return nil }
        defer { release(s) }
        var id: UInt32 = UInt32(10).littleEndian
        var out: UInt32 = 0
        return withUnsafeBytes(of: &id) { i in
            withUnsafeMutableBytes(of: &out) { o -> UInt32? in
                var c = QTEECall(s, 0)
                c.input0 = i
                c.output = o
                return invoke(&c) == .success && c.outputLength >= 4 ? Bytes.r32(Bytes.frozen(o), 0) : nil
            }
        }
    }
}

public struct QTEEClient<Conduit: SecureCallConduit>: QTEEInvoker {
    public var monitor: QualcommSecureMonitor<Conduit>
    let request: DMABuffer
    let callback: DMABuffer
    public private(set) var lastResult: Int32 = 0
    public private(set) var lastType: UInt64 = 0
    public private(set) var callbacks = 0

    static var invokeFunction: UInt64 { QualcommSecureMonitor<Conduit>.function(owner: 50, service: 6, command: 2) }
    static var replyFunction: UInt64 { QualcommSecureMonitor<Conduit>.function(owner: 50, service: 6, command: 1) }

    /// An empty call fails with a generic error only when the interface is absent.
    public static func isPresent(_ m: inout QualcommSecureMonitor<Conduit>) -> Bool {
        let f = m.call(invokeFunction, 0x224)
        return f.status != -1 && f.status != -4
    }

    public init?(monitor: QualcommSecureMonitor<Conduit>, request: DMABuffer, callback: DMABuffer) {
        guard request.cpu.count >= 4096, callback.cpu.count >= 4096,
              (request.physical | callback.physical) & 0xfff == 0 else { return nil }
        self.monitor = monitor
        self.request = request
        self.callback = callback.slice(0, 4096)!
    }

    public mutating func invoke(_ c: inout QTEECall) -> DriverStatus {
        let m = request.cpu
        let ib = (c.input0 != nil ? 1 : 0) + (c.input1 != nil ? 1 : 0)
        let ob = c.output != nil ? 1 : 0
        let io = c.objectIn != nil ? 1 : 0
        let oo = c.wantsObject ? 1 : 0
        var offset = Bytes.alignUp(12 + 8 * (ib + ob + io + oo), 8)
        let need = offset + Bytes.alignUp(c.input0?.count ?? 0, 8) + Bytes.alignUp(c.input1?.count ?? 0, 8)
            + Bytes.alignUp(c.output?.count ?? 0, 8)
        // The secure world accepts only whole pages.
        let span = Bytes.alignUp(need, 4096)
        guard span <= m.count, c.op <= 0xffff else { return .invalidArgument }
        Bytes.wipe(Bytes.part(m, 0, span))
        Bytes.w32(c.object, m, 0)
        Bytes.w32(c.op, m, 4)
        Bytes.w32(UInt32(ib | ob << 4 | io << 8 | oo << 12), m, 8)
        var arg = 12
        func place(_ n: Int) -> Int {
            Bytes.w32(UInt32(offset), m, arg)
            Bytes.w32(UInt32(n), m, arg + 4)
            let at = offset
            offset += Bytes.alignUp(n, 8)
            arg += 8
            return at
        }
        if let i = c.input0 { Bytes.copy(i, into: m, at: place(i.count)) }
        if let i = c.input1 { Bytes.copy(i, into: m, at: place(i.count)) }
        var outArg = 0, outAt = 0
        if let o = c.output { outArg = arg; outAt = place(o.count) }
        if let o = c.objectIn { Bytes.w32(o, m, arg); arg += 8 }

        let used = Bytes.part(m, 0, span)
        defer { Bytes.wipe(used) }
        let cb = callback.cpu
        Bytes.wipe(cb)
        monitor.conduit.flush(used)
        monitor.conduit.flush(cb)
        var f = monitor.call(Self.invokeFunction, 0x224, request.physical, UInt64(span), callback.physical, 4096)
        var rounds = 0
        while f.status == 0 && f.x1 == 3 {
            rounds += 1
            callbacks += 1
            guard rounds < 10_000 else { return .timedOut }
            monitor.conduit.flush(cb)
            serveCallback()
            monitor.conduit.flush(cb)
            f = monitor.call(Self.replyFunction, 0x22, callback.physical, 4096)
        }
        monitor.conduit.flush(used)
        lastType = f.x1
        lastResult = Int32(truncatingIfNeeded: f.x2)
        guard f.status == 0 else { return QualcommSecureMonitor<Conduit>.status(f) }
        guard lastResult == 0 else {
            switch lastResult {
            case 2: return .unsupported
            case -99: return .busy
            case -96: return .notReady
            default: return .denied
            }
        }
        let r = Bytes.frozen(used)
        if let o = c.output {
            let n = Int(Bytes.r32(r, outArg + 4))
            guard n <= o.count else { return .fault }
            Bytes.copy(Bytes.part(r, outAt, n), into: o)
            c.outputLength = n
        }
        if c.wantsObject {
            let o = Bytes.r32(r, arg)
            guard o & 0x8000_0000 == 0 else { return .fault }
            c.objectOut = o
        }
        return .success
    }

    /// Only the built-in yield and sleep requests are served.
    private mutating func serveCallback() {
        let cb = callback.cpu
        let r = Bytes.frozen(cb)
        let object = Bytes.r32(r, 4), op = Bytes.r32(r, 8) & 0xffff, counts = Bytes.r32(r, 12)
        var result: Int32 = -96
        if object == 0x8000_0000 {
            switch op {
            case 1, 0xfffe, 0xffff: result = 0
            case 2:
                let at = Int(Bytes.r32(r, 16)), n = Int(Bytes.r32(r, 20))
                if counts & 0xffff == 1 && n >= 4 && Bytes.fits(r.count, at: at, length: n) {
                    monitor.conduit.pause(milliseconds: min(Bytes.r32(r, at), 1000))
                    result = 0
                }
            default: break
            }
        }
        Bytes.w32(UInt32(bitPattern: result), cb, 0)
    }
}

// MARK: - TPM behind QTEE

public enum QTEETPMKind: UInt8 { case unknown, firmware, discrete }

public struct QTEETPMTransport<Invoker: QTEEInvoker>: TPMTransport {
    public var invoker: Invoker
    public private(set) var service: UInt32 = 0
    public private(set) var version: UInt32 = 0
    public private(set) var kind = QTEETPMKind.unknown
    public var interface: TPMInterface { .trustedApplication }

    public init(invoker: Invoker) { self.invoker = invoker }

    private mutating func send(_ req: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> Int? {
        var locality: UInt8 = 0
        return withUnsafeBytes(of: &locality) { l -> Int? in
            var c = QTEECall(service, 0)
            c.input0 = l
            c.input1 = req
            c.output = Bytes.part(out, 0, min(out.count, 4096))
            guard invoker.invoke(&c) == .success, c.outputLength >= 0, c.outputLength <= min(out.count, 4096) else { return nil }
            return c.outputLength
        }
    }

    private mutating func manage(_ id: UInt32, _ arg: UInt32? = nil, reply: Int) -> (UInt32, UInt32, UInt32)? {
        var req: (UInt32, UInt32) = (id.littleEndian, (arg ?? 0).littleEndian)
        var out: (UInt32, UInt32, UInt32) = (0, 0, 0)
        return withUnsafeBytes(of: &req) { i in
            withUnsafeMutableBytes(of: &out) { o -> (UInt32, UInt32, UInt32)? in
                guard let n = send(Bytes.part(i, 0, arg == nil ? 4 : 8), Bytes.part(o, 0, reply)), n >= reply else { return nil }
                let r = Bytes.frozen(o)
                return (Bytes.r32(r, 0), Bytes.r32(r, 4), Bytes.r32(r, 8))
            }
        }
    }

    public mutating func open() -> DriverStatus {
        guard service == 0 else { return .success }
        guard let s = invoker.open(service: 81) else { return .unsupported }
        service = s
        guard let v = manage(0x1000, reply: 12), v.0 == 0, let t = manage(0x80000, reply: 12), t.1 == 0 else {
            close(); return .fault
        }
        version = v.2
        switch t.2 {
        case 0x6654_504d: kind = .firmware
        case 0x6454_504d: kind = .discrete
        default: close(); return .unsupported
        }
        return .success
    }

    public mutating func close() {
        invoker.release(service)
        service = 0
        kind = .unknown
    }

    private mutating func transfer(_ on: Bool) -> Bool {
        guard kind == .discrete else { return true }
        return manage(2, on ? 1 : 0, reply: 8)?.1 == 0
    }

    public mutating func transact(command: UnsafeRawBufferPointer, response: UnsafeMutableRawBufferPointer) -> Int? {
        // Requiring a TPM tag keeps callers away from management commands.
        let tag = Bytes.r16be(command, 0)
        guard service != 0, command.count >= 10, command.count <= 4096, tag == 0x8001 || tag == 0x8002,
              transfer(true) else { return nil }
        let n = send(command, response)
        guard transfer(false), let n, n >= 10 else { return nil }
        let declared = Int(Bytes.r32be(Bytes.frozen(response, n), 2))
        return declared >= 10 && declared <= n ? declared : nil
    }
}
