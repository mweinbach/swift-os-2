public enum DWC3Step: UInt8 {
    case idle, identify, memory, role, softReset, globalSetup, eventRing, controlEndpoint, run, running
    case busReset, connected, enumerated, stopped, failed
}

/// Where the control endpoint is in its current transfer.
public enum DWC3ControlPhase: UInt8 {
    case off, setup, request, data, received, waitStatus, status
}

public struct DWC3Options {
    /// Offer at most 480 Mb/s. Clear to allow SuperSpeed.
    public var highSpeedOnly = true
    /// Reference clock in hertz, or 0 to keep the hardware's frame timing.
    public var referenceHertz: UInt32 = 0
    /// Raise the interrupt line while events wait. Polling works either way.
    public var interrupts = false
    public init(highSpeedOnly: Bool = true, referenceHertz: UInt32 = 0) {
        self.highSpeedOnly = highSpeedOnly; self.referenceHertz = referenceHertz
    }
}

public struct DWC3Statistics {
    public var resets = 0, connects = 0, disconnects = 0, setups = 0, stalls = 0
    public var transfers = 0, errors = 0, recoveries = 0
    public var lastEvent: UInt32 = 0
    public var lastSetup = USBSetup(0, 0)
    public init() {}
}

/// Global setup shared by the device and host roles of one DWC3 core.
public struct DWC3Global<R: RegisterAccess, C: DriverClock> {
    public var regs: R
    public var clock: C
    public private(set) var id: UInt32 = 0
    public private(set) var version: UInt32 = 0
    public private(set) var hw0: UInt32 = 0, hw1: UInt32 = 0, hw3: UInt32 = 0

    public init(regs: R, clock: C) { self.regs = regs; self.clock = clock }

    /// DWC_usb3 rather than DWC_usb31 or later.
    public var legacy: Bool { id >> 16 == 0x5533 }
    func before(_ v: UInt32) -> Bool { legacy && id < 0x5533_0000 | v }
    var lateReset: Bool { (id >> 16 == 0x3331 && version >= 0x3139_302a) || id >> 16 == 0x3332 || id >> 16 == 0x3430 }
    var busBytes: UInt32 { max(4, ((hw0 >> 8) & 0xff) / 8) }

    mutating func wait(_ o: UInt64, _ mask: UInt32, _ want: UInt32, _ us: UInt64) -> Bool {
        var r = regs
        defer { regs = r }
        return clock.wait(microseconds: us) { r.read32(o) & mask == want }
    }

    mutating func control(clear: UInt32 = 0, set: UInt32 = 0) {
        // Bits 8:5 request a link state change and must not be repeated.
        regs.modify32(0xc704, clear: clear | 0x1e0, set: set)
    }

    public mutating func identify() -> DriverStatus {
        guard regs.apertureByteCount >= 0xcc00 else { return .invalidArgument }
        id = regs.read32(0xc120)
        let family = id >> 16
        guard family == 0x5533 || family == 0x3331 || family == 0x3332 || family == 0x3430 else { return .unsupported }
        version = legacy ? id : regs.read32(0xc1a0)
        hw0 = regs.read32(0xc140); hw1 = regs.read32(0xc144); hw3 = regs.read32(0xc14c)
        return .success
    }

    /// Stops whatever firmware left running and selects a role.
    public mutating func select(_ role: USBRole) -> DriverStatus {
        guard role != .none else { return .invalidArgument }
        let mode = hw0 & 3
        if (mode == 1 && role == .device) || (mode == 0 && role == .host) { return .unsupported }
        // PHY suspend during commands can hang the core.
        regs.modify32(0xc200, clear: 1 << 31 | 1 << 8 | 1 << 6)
        regs.modify32(0xc2c0, clear: 1 << 31 | 1 << 27 | 1 << 17)
        let now = (regs.read32(0xc110) >> 12) & 3
        let want: UInt32 = role == .host ? 1 : 2
        if now == 1 {
            let op = UInt64(regs.read32(0) & 0xff)
            if op >= 0x20 && op & 3 == 0 && regs.read32(op) & 1 != 0 {
                regs.modify32(op, clear: 1 | 4)
                _ = wait(op + 4, 1, 1, 100_000)
            }
        } else if now == 2 && regs.read32(0xc704) & (1 << 31) != 0 {
            control(clear: 1 << 31)
            _ = wait(0xc70c, 1 << 22, 1 << 22, 500_000)
        }
        if now != want && now != 0 && !lateReset {
            regs.modify32(0xc110, set: 1 << 11)
            clock.delay(microseconds: 100_000)
            regs.modify32(0xc110, clear: 1 << 11)
        }
        regs.modify32(0xc110, clear: 3 << 12, set: want << 12)
        return (regs.read32(0xc110) >> 12) & 3 == want ? .success : .fault
    }

    public mutating func softReset() -> DriverStatus {
        control(clear: 1 << 31, set: 1 << 30)
        guard wait(0xc704, 1 << 30, 0, 500_000) else { return .timedOut }
        if !legacy && !lateReset { clock.delay(microseconds: 50_000) }
        return .success
    }

    public mutating func configure(_ o: DWC3Options, role: USBRole) {
        var g = regs.read32(0xc110) & ~(0x30 | 0x8 | 0x2)
        let power = (hw1 >> 24) & 3
        if power == 1 {
            if role == .host && !before(0x210a) && before(0x250b) { g |= 1 | 1 << 10 } else { g &= ~1 }
        }
        // DWC_usb31 2.00a misbehaves with clock gating outside gadget-only builds.
        if power != 0 && hw0 & 3 != 0 && id >> 16 == 0x3331 && version == 0x3230_302a { g |= 1 }
        if before(0x190a) { g |= 1 << 16 }
        regs.write32(g, 0xc110)

        if o.referenceHertz >= 1_000_000 && o.referenceHertz <= 240_000_000 {
            let rate = UInt64(o.referenceHertz), period = 1_000_000_000 / rate
            regs.modify32(0xc12c, clear: 0xffc0_0000, set: UInt32(period & 0x3ff) << 22)
            if !before(0x250a) {
                let adj = (125_000 * 1_000_000_000) / (rate * period) - 125_000
                let decr = 480_000_000 / rate
                var f = regs.read32(0xc630) & ~(0x3fff << 8 | 0xff << 24)
                f |= UInt32(adj & 0x3fff) << 8 | UInt32((decr >> 1) & 0x7f) << 24 | UInt32(decr & 1) << 31
                regs.write32(f, 0xc630)
            }
        }
        if legacy && !before(0x310a) { regs.modify32(0xc19c, set: 1 << 14) }
        if legacy && id == 0x5533_320a { regs.modify32(0xc19c, clear: 1 << 19) }
        if !before(0x250a) {
            var u = regs.read32(0xc11c)
            if !before(0x290a) { u |= 1 << 24 }
            if !before(0x300a) { u |= 1 << 31 }
            if legacy && !before(0x290a) { u = o.highSpeedOnly ? u | 1 << 26 : u & ~(1 << 26) }
            regs.write32(u, 0xc11c)
        }
        if id >> 16 == 0x3331 && version >= 0x3137_302a && version <= 0x3138_302a { regs.modify32(0xc60c, set: 1 << 16) }
    }
}

/// DWC3 in device mode. One transfer per endpoint is in flight at a time.
/// Needs `memoryBytes` of device memory.
public struct DWC3DeviceController<R: RegisterAccess, C: DriverClock, M: DeviceDMA>: USBDeviceController {
    struct Endpoint {
        var buffer = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
        var maxPacket: UInt16 = 0
        var type: UInt8 = 0, interval: UInt8 = 0
        var resource: UInt8 = 0
        var cursor: UInt8 = 0, first: UInt8 = 0, last: UInt8 = 0
        var flags: UInt16 = 0
        func has(_ f: UInt16) -> Bool { flags & f != 0 }
        mutating func mark(_ f: UInt16, _ on: Bool = true) { flags = on ? flags | f : flags & ~f }
    }
    static var on: UInt16 { 1 }
    static var reserved: UInt16 { 2 }
    static var started: UInt16 { 4 }
    static var busy: UInt16 { 8 }
    static var halted: UInt16 { 16 }
    static var needStop: UInt16 { 32 }
    static var needConfig: UInt16 { 64 }
    static var needClear: UInt16 { 128 }
    static var needStart: UInt16 { 256 }
    static var pending: UInt16 { 32 | 64 | 128 | 256 }

    // Layout of the single allocation.
    static var ringBytes: Int { 4096 }
    static var trbBase: Int { 4096 }
    static var setupBase: Int { 8192 }
    static var padBase: Int { 9216 }
    static var dataBase: Int { 12288 }
    static var dataBytes: Int { 4096 }
    public static var memoryBytes: Int { 16384 }
    static var ringSlots: UInt8 { 7 }

    public var core: DWC3Global<R, C>
    public var dma: M
    public var options: DWC3Options
    public private(set) var step = DWC3Step.idle
    public private(set) var failedStep = DWC3Step.idle
    /// Raw value behind the last failure: a command register, event, or ID.
    public private(set) var lastError: UInt32 = 0
    public private(set) var phase = DWC3ControlPhase.off
    public private(set) var speed = USBSpeed.unknown
    public private(set) var stats = DWC3Statistics()
    public private(set) var endpointCount = 0
    public private(set) var suspended = false

    var mem = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var eps = [32 of Endpoint](repeating: Endpoint())
    var inCount = 0
    var head = 0
    var running = false
    var linked = false
    var configuredOnce = false
    var request = USBSetup(0, 0)
    var controlMax = 64
    var controlLength = 0, controlSpan = 0
    var controlResource: UInt32 = 0
    var statusAsked = false, aborted = false, broken = false
    var statusEndpoint = 1
    var fifoNext: UInt32 = 0, fifoEnd: UInt32 = 0, fifoPlaced: UInt32 = 0
    var recoveryRun = 0

    public init(regs: R, clock: C, dma: M, options: DWC3Options = DWC3Options()) {
        core = DWC3Global(regs: regs, clock: clock); self.dma = dma; self.options = options
    }

    mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus {
        failedStep = step; lastError = raw; step = .failed; stats.errors += 1
        return s
    }

    func part(_ o: Int, _ n: Int) -> DMABuffer { mem.slice(o, n) ?? mem }
    func trb(_ e: Int, _ i: Int = 0) -> Int { Self.trbBase + e * 128 + i * 16 }
    var superSpeed: Bool { speed == .superSpeed || speed == .superSpeedPlus }

    // MARK: Commands

    mutating func command(_ e: Int, _ cmd: UInt32, _ p0: UInt32 = 0, _ p1: UInt32 = 0) -> DriverStatus {
        let o = 0xc800 + UInt64(e) * 16
        core.regs.write32(p0, o + 8); core.regs.write32(p1, o + 4); core.regs.write32(0, o)
        core.regs.barrier()
        core.regs.write32(cmd | 1 << 10, o + 12)
        if cmd & 0xf == 8 {
            // Without a completion event the core gives no reliable signal.
            core.clock.delay(microseconds: 1000)
            return .success
        }
        guard core.wait(o + 12, 1 << 10, 0, 10_000) else {
            lastError = UInt32(e) << 24 | cmd; stats.errors += 1
            return .timedOut
        }
        let v = core.regs.read32(o + 12)
        guard (v >> 12) & 0xf == 0 else { lastError = UInt32(e) << 24 | (v & 0xff_ffff); stats.errors += 1; return .fault }
        return .success
    }

    mutating func resource(_ e: Int) -> UInt32 { (core.regs.read32(0xc80c + UInt64(e) * 16) >> 16) & 0x7f }

    func put(_ at: Int, _ address: UInt64, _ n: Int, _ ctl: UInt32) {
        Bytes.setShared32(UInt32(truncatingIfNeeded: address), mem.cpu, at)
        Bytes.setShared32(UInt32(truncatingIfNeeded: address >> 32), mem.cpu, at + 4)
        Bytes.setShared32(UInt32(n), mem.cpu, at + 8)
        Bytes.setShared32(ctl | 1, mem.cpu, at + 12)
    }

    mutating func start(_ e: Int, _ at: Int) -> DriverStatus {
        let a = mem.device + UInt64(at)
        return command(e, 6, UInt32(truncatingIfNeeded: a >> 32), UInt32(truncatingIfNeeded: a))
    }

    // MARK: Bring-up

    public mutating func connect() -> DriverStatus {
        if running { return .success }
        step = .identify
        var s = core.identify()
        guard s == .success else { return fail(s, core.id) }
        endpointCount = min(32, Int((core.hw3 >> 12) & 0x3f))
        inCount = min(16, Int((core.hw3 >> 18) & 0x1f))
        guard endpointCount >= 2, inCount >= 1 else { return fail(.unsupported, core.hw3) }
        step = .memory
        if mem.cpu.count == 0 {
            guard let m = dma.allocate(bytes: Self.memoryBytes, alignment: 4096) else { return fail(.exhausted) }
            guard m.cpu.count >= Self.memoryBytes else { dma.free(m); return fail(.exhausted) }
            mem = m
        }
        step = .role
        s = core.select(.device)
        guard s == .success else { return fail(s, core.regs.read32(0xc110)) }
        step = .softReset
        s = core.softReset()
        guard s == .success else { return fail(s, core.regs.read32(0xc704)) }
        step = .globalSetup
        core.regs.modify32(0xc200, clear: 1 << 8 | 1 << 6)
        core.regs.modify32(0xc2c0, clear: 1 << 17)
        core.configure(options, role: .device)

        step = .eventRing
        Bytes.zero(mem.cpu)
        dma.syncForDevice(mem)
        head = 0
        core.regs.write64(mem.device, 0xc400)
        core.regs.write32(UInt32(Self.ringBytes) | (options.interrupts ? 0 : 1 << 31), 0xc408)
        let stale = core.regs.read32(0xc40c)
        core.regs.write32(stale, 0xc40c)
        if !core.before(0x300a) && !(core.id >> 16 == 0x3331 && core.version < 0x3132_302a) && core.id >> 16 != 0x3430 {
            core.regs.write32(0, 0xca00)
        }
        core.regs.modify32(0xc10c, clear: core.legacy ? 1 << 29 : 1 << 26)

        var d = core.regs.read32(0xc700) & ~(7 | 0x7f << 3 | 0x1f << 17 | 1 << 22)
        if core.id >> 16 == 0x3332 { d &= ~(3 << 30) }
        let ram2 = (core.regs.read32(0xc15c) >> 16) * core.busBytes
        let nump = ram2 > 1064 ? min(16, (ram2 - 40) / 1024) : 1
        d |= nump << 17 | 1 << 23
        if !options.highSpeedOnly && core.hw3 & 3 != 0 { d |= core.legacy || core.hw3 & 3 == 1 ? 4 : 5 }
        else if core.before(0x220a) { d |= 4 }
        core.regs.write32(d, 0xc700)
        core.control(clear: 0x1f << 24 | (core.before(0x194a) ? 0 : 3 << 18) | 0xf << 9 | 0x1e)
        planFifos()

        step = .controlEndpoint
        var i = 0
        while i < 32 { eps[i] = Endpoint(); i += 1 }
        configuredOnce = false; linked = false; suspended = false; speed = .unknown
        statusAsked = false; aborted = false; broken = false
        controlMax = 512
        s = command(0, 9)
        if s == .success { s = configureControl(modify: false) }
        if s == .success { s = command(0, 2, 1) }
        if s == .success { s = command(1, 2, 1) }
        guard s == .success else { return fail(s, lastError) }
        core.regs.write32(3, 0xc720)
        s = armSetup()
        guard s == .success else { return fail(s, lastError) }
        // Overflow, command done, erratic error, suspend, wakeup, connect, reset, disconnect.
        core.regs.write32(0xe17 | (core.before(0x230a) ? 0 : 0x40) | (core.before(0x250a) ? 8 : 0), 0xc708)

        step = .run
        core.control(set: 1 << 31)
        guard core.wait(0xc70c, 1 << 22, 0, 2_000_000) else {
            core.control(clear: 1 << 31)
            return fail(.timedOut, core.regs.read32(0xc70c))
        }
        running = true
        step = .running
        return .success
    }

    public mutating func disconnect() -> DriverStatus {
        guard running else { return .success }
        running = false
        if phase != .setup && phase != .off { _ = abortControl() }
        teardown()
        core.control(clear: 1 << 31)
        let halted = core.wait(0xc70c, 1 << 22, 1 << 22, 2_000_000)
        core.regs.write32(0, 0xc708)
        core.regs.write32(0, 0xc720)
        phase = .off; linked = false; speed = .unknown; broken = false
        step = .stopped
        guard halted else { return fail(.timedOut, core.regs.read32(0xc70c)) }
        core.regs.write64(0, 0xc400)
        core.regs.write32(1 << 31, 0xc408)
        core.regs.write32(core.regs.read32(0xc40c), 0xc40c)
        return .success
    }

    /// Stops the core and returns its memory, unless it would not halt.
    public mutating func shutdown() -> DriverStatus {
        let s = disconnect()
        if s == .success && mem.cpu.count > 0 && failedStep != .stopped {
            dma.free(mem); mem = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
        }
        return s
    }

    var fifoMask: UInt32 { core.legacy ? 0xffff : 0x7fff }
    func fifoWords(_ bytes: UInt32) -> UInt32 { (bytes + core.busBytes) / core.busBytes + 1 }

    /// Keeps the hardware FIFO layout unless the first two are too small
    /// for a high-speed packet.
    mutating func planFifos() {
        fifoEnd = 0; fifoPlaced = 0
        var i = 1, short = false
        while i < min(inCount, 3) {
            if core.regs.read32(0xc300 + UInt64(i) * 4) & fifoMask < fifoWords(512) { short = true }
            i += 1
        }
        guard short else { return }
        let f0 = core.regs.read32(0xc300), base = f0 >> 16
        let single = core.hw1 & (1 << 23) != 0
        let depth = single ? core.regs.read32(0xc158) >> 16 : base + (core.regs.read32(0xc15c) & 0xffff)
        let next = base + (f0 & fifoMask)
        guard depth > next + fifoWords(1024) + 1 else { return }
        fifoNext = next; fifoEnd = depth
    }

    mutating func placeFifo(_ n: Int, _ bytes: UInt16) -> Bool {
        let o = 0xc300 + UInt64(n) * 4, now = core.regs.read32(o)
        guard fifoEnd > 0 else {
            if now & fifoMask >= UInt32(bytes) / core.busBytes { return true }
            lastError = 0xf000_0000 | UInt32(n) << 16 | (now & fifoMask)
            return false
        }
        guard fifoPlaced & (1 << UInt32(n)) == 0 else { return true }
        let size = fifoWords(1024) + 1
        guard fifoNext + size < fifoEnd else { return false }
        core.regs.write32(fifoNext << 16 | (now & 0x8000 & ~fifoMask) | size, o)
        fifoNext += size; fifoPlaced |= 1 << UInt32(n)
        return true
    }

    // MARK: Control endpoint

    mutating func configureControl(modify: Bool) -> DriverStatus {
        let p0 = UInt32(controlMax) << 3 | (modify ? 2 << 30 : 0)
        let s = command(0, 1, p0, 0x500)
        return s == .success ? command(1, 1, p0, 0x500 | 1 << 25) : s
    }

    mutating func controlStart(_ e: Int, type: UInt32, at: Int, _ n: Int, zero: Bool = false) -> DriverStatus {
        let t = trb(0), a = mem.device + UInt64(at)
        if zero {
            put(t, a, n, type << 4 | 1 << 10 | 4)
            put(t + 16, a, 0, type << 4 | 0xc02)
        } else { put(t, a, n, type << 4 | 0xc02) }
        dma.syncForDevice(part(t, 128))
        let s = start(e, t)
        if s == .success { controlResource = resource(e) }
        return s
    }

    mutating func armSetup() -> DriverStatus {
        phase = .setup; statusAsked = false; aborted = false
        dma.syncForDevice(part(Self.setupBase, 64))
        let s = controlStart(0, type: 2, at: Self.setupBase, 8)
        if s == .success { settleAll() } else { broken = true }
        return s
    }

    mutating func stallControl() -> DriverStatus {
        stats.stalls += 1
        let s = command(0, 4)
        let a = armSetup()
        return s == .success ? a : s
    }

    var dataIn: Bool { request.length > 0 && request.toHost }

    mutating func abortControl() -> DriverStatus {
        if phase == .data { _ = command(dataIn ? 1 : 0, 8 | controlResource << 16) }
        return stallControl()
    }

    mutating func maybeStatus() -> DriverStatus {
        guard phase == .waitStatus, statusAsked else { return .success }
        if aborted { return stallControl() }
        phase = .status; statusAsked = false
        let s = controlStart(statusEndpoint, type: request.length > 0 ? 4 : 3, at: Self.setupBase, 0)
        if s != .success { _ = stallControl() }
        return s
    }

    public mutating func setAddress(_ address: UInt8) -> DriverStatus {
        guard address < 128 else { return .invalidArgument }
        guard running else { return .notReady }
        // The core applies the address itself after the status stage.
        core.regs.modify32(0xc700, clear: 0x7f << 3, set: UInt32(address) << 3)
        return .success
    }

    public mutating func controlReply(_ data: UnsafeRawBufferPointer) -> DriverStatus {
        guard phase == .request else { return .notReady }
        guard request.length > 0 else { return controlAcknowledge() }
        guard dataIn else { return .invalidArgument }
        let n = min(data.count, Int(request.length))
        guard n <= Self.dataBytes else { return .exhausted }
        let b = part(Self.dataBase, Self.dataBytes)
        Bytes.copy(Bytes.part(data, 0, n), into: b.cpu)
        dma.syncForDevice(b)
        controlLength = n; controlSpan = n
        phase = .data
        // A short reply that fills its last packet needs an empty one after it.
        let s = controlStart(1, type: 5, at: Self.dataBase, n, zero: n > 0 && n < Int(request.length) && n % controlMax == 0)
        if s != .success { _ = stallControl() }
        return s
    }

    public mutating func controlReceive() -> DriverStatus {
        guard phase == .request else { return .notReady }
        guard request.length > 0, !request.toHost else { return .invalidArgument }
        let n = Int(request.length)
        guard n <= Self.dataBytes else { return .exhausted }
        controlLength = n
        controlSpan = (n + controlMax - 1) / controlMax * controlMax
        dma.syncForDevice(part(Self.dataBase, controlSpan))
        phase = .data
        let s = controlStart(0, type: 5, at: Self.dataBase, controlSpan)
        if s != .success { _ = stallControl() }
        return s
    }

    public var controlData: UnsafeRawBufferPointer {
        phase == .received ? Bytes.part(Bytes.frozen(mem.cpu), Self.dataBase, controlLength) : Bytes.empty
    }

    public mutating func controlAcknowledge() -> DriverStatus {
        switch phase {
        case .request:
            if request.length > 0 { return dataIn ? controlReply(Bytes.empty) : .invalidArgument }
        case .received: break
        default: return .notReady
        }
        phase = .waitStatus
        return maybeStatus()
    }

    mutating func controlDone(_ e: Int) -> USBDeviceEvent {
        let t = trb(0)
        dma.syncForCPU(part(t, 128))
        let w = Bytes.shared32(mem.cpu, t + 8)
        let left = Int(w & 0xff_ffff), early = w >> 28 == 2
        switch phase {
        case .setup:
            let b = part(Self.setupBase, 64)
            dma.syncForCPU(b)
            guard let s = USBSetup(Bytes.frozen(b.cpu)) else { return .none }
            request = s; stats.setups += 1; stats.lastSetup = s
            phase = .request; statusAsked = false; aborted = false
            if !linked { linked = true; adoptSpeed() }
            if s.requestType == 0 && s.request == 9 { _ = startConfiguration() }
            return .setup(s)
        case .data:
            if early { aborted = true; phase = .waitStatus; return .none }
            let moved = max(0, controlSpan - left)
            if dataIn {
                if moved < controlLength { _ = stallControl() } else { phase = .waitStatus }
                return .none
            }
            controlLength = min(moved, controlLength)
            dma.syncForCPU(part(Self.dataBase, controlSpan))
            phase = .received
            return .completed(endpoint: 0, bytes: controlLength)
        case .status:
            if request.requestType == 0 && request.request == 9 && request.value != 0 { step = .enumerated; recoveryRun = 0 }
            _ = armSetup()
            return .none
        default: return .none
        }
    }

    mutating func controlAsked(_ e: Int, _ what: UInt32) {
        switch what & 3 {
        case 1:
            guard phase == .request || phase == .data, request.length > 0 else { return }
            if (e == 1) != dataIn { _ = abortControl() }
        case 2:
            switch phase {
            case .request where request.length == 0, .received: statusAsked = true; statusEndpoint = e
            case .waitStatus: statusAsked = true; statusEndpoint = e; _ = maybeStatus()
            default: break
            }
        default: break
        }
    }

    // MARK: Other endpoints

    func index(_ a: UInt8) -> Int? {
        guard a & 0x70 == 0 else { return nil }
        let e = Int(a & 0xf) << 1 | (a & 0x80 != 0 ? 1 : 0)
        return e < endpointCount && (e & 1 == 0 || e >> 1 < inCount) ? e : nil
    }
    func address(_ e: Int) -> UInt8 { UInt8(e >> 1) | (e & 1 != 0 ? 0x80 : 0) }

    /// Transfer resources for endpoints 1 and up restart once per connection.
    mutating func startConfiguration() -> DriverStatus {
        if configuredOnce { return .success }
        let s = command(0, 9 | 2 << 16)
        guard s == .success else { return s }
        configuredOnce = true
        var i = 2
        while i < 32 { eps[i].mark(Self.reserved, false); i += 1 }
        return .success
    }

    public mutating func enable(_ d: USBEndpointDescriptor) -> DriverStatus {
        guard let e = index(d.address), e > 1, d.maxPacket > 0, d.maxPacket <= 1024 else { return .invalidArgument }
        guard d.transferType >= 2 else { return .unsupported }
        guard running, linked else { return .notReady }
        if eps[e].has(Self.on) { return .busy }
        let c = startConfiguration()
        guard c == .success else { return c }
        if e & 1 != 0 && !placeFifo(e >> 1, d.maxPacket) { return .exhausted }
        eps[e].maxPacket = d.maxPacket; eps[e].type = d.transferType; eps[e].interval = d.interval
        eps[e].mark(Self.on); eps[e].mark(Self.needConfig); eps[e].mark(Self.halted, false)
        let s = settle(e)
        if s != .success { eps[e].mark(Self.on | Self.needConfig, false) }
        return s
    }

    public mutating func disable(endpoint a: UInt8) -> DriverStatus {
        guard let e = index(a), e > 1 else { return .invalidArgument }
        guard eps[e].has(Self.on) else { return .success }
        drop(e)
        return settle(e)
    }

    mutating func drop(_ e: Int) {
        if eps[e].has(Self.started) { eps[e].mark(Self.needStop) }
        if eps[e].has(Self.halted) { eps[e].mark(Self.needClear) }
        eps[e].mark(Self.on | Self.busy | Self.halted | Self.needConfig | Self.needStart, false)
        eps[e].buffer = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    }

    /// Carries out deferred endpoint work. Ending a transfer has to wait
    /// until the control endpoint is ready for the next setup packet.
    mutating func settle(_ e: Int) -> DriverStatus {
        if eps[e].has(Self.needStop) {
            // While the host waits for the status of a request without data
            // no new setup is expected, so finish before answering it.
            guard phase == .setup || (phase == .request && request.length == 0) else { return .success }
            _ = command(e, 8 | UInt32(eps[e].resource) << 16)
            eps[e].mark(Self.needStop | Self.started, false)
        }
        if eps[e].has(Self.needClear) {
            let s = command(e, 5 | (e & 1 != 0 && superSpeed && !core.before(0x260a) ? 1 << 11 : 0))
            eps[e].mark(Self.needClear, false)
            if s != .success { return s }
        }
        if !eps[e].has(Self.on) { core.regs.modify32(0xc720, clear: 1 << UInt32(e)); return .success }
        if eps[e].has(Self.needConfig) {
            let x = eps[e]
            var p1 = UInt32(e) << 25 | 0x300
            if x.interval > 0 { p1 |= UInt32(min(x.interval - 1, 13)) << 16 }
            var s = command(e, 1, UInt32(x.type) << 1 | UInt32(x.maxPacket) << 3 | (e & 1 != 0 ? UInt32(e >> 1) << 17 : 0), p1)
            if s == .success && !x.has(Self.reserved) {
                s = command(e, 2, 1)
                if s == .success { eps[e].mark(Self.reserved) }
            }
            guard s == .success else { return s }
            eps[e].mark(Self.needConfig, false)
            core.regs.modify32(0xc720, set: 1 << UInt32(e))
            resetRing(e)
        }
        if eps[e].has(Self.needStart) && !eps[e].has(Self.halted) { return kick(e) }
        return .success
    }

    mutating func settleAll() {
        var e = 2
        while e < endpointCount { if eps[e].flags & Self.pending != 0 { _ = settle(e) }; e += 1 }
    }

    mutating func resetRing(_ e: Int) {
        let r = part(trb(e), 128)
        Bytes.zero(r.cpu)
        put(trb(e, Int(Self.ringSlots)), r.device, 0, 8 << 4)
        dma.syncForDevice(r)
        eps[e].cursor = 0
    }

    mutating func kick(_ e: Int) -> DriverStatus {
        let x = eps[e]
        let n = x.buffer.cpu.count, maxp = Int(x.maxPacket)
        let isIn = e & 1 != 0
        var c = Int(x.cursor)
        let first = c
        let base: UInt32 = 1 << 4 | (isIn ? 0 : 8)
        let a = n > 0 ? x.buffer.device : mem.device + UInt64(Self.padBase)
        let pad = isIn ? 0 : (n == 0 ? maxp : (maxp - n % maxp) % maxp)
        if pad > 0 {
            let body = n > 0
            let tail = body ? (c + 1) % Int(Self.ringSlots) : c
            put(trb(e, tail), mem.device + UInt64(Self.padBase), pad, base | 1 << 11)
            if body { put(trb(e, c), a, n, base | 4) }
            c = tail
        } else { put(trb(e, c), a, n, base | 1 << 11) }
        if n > 0 { dma.syncForDevice(x.buffer) }
        dma.syncForDevice(part(trb(e), 128))
        eps[e].first = UInt8(first); eps[e].last = UInt8(c)
        eps[e].cursor = UInt8((c + 1) % Int(Self.ringSlots))
        eps[e].mark(Self.needStart, false)
        if x.has(Self.started) {
            core.regs.barrier()
            core.regs.write32(7 | UInt32(x.resource) << 16, 0xc80c + UInt64(e) * 16)
            return .success
        }
        let s = start(e, trb(e, first))
        guard s == .success else {
            resetRing(e); eps[e].mark(Self.busy, false)
            return s
        }
        eps[e].resource = UInt8(resource(e))
        eps[e].mark(Self.started)
        return .success
    }

    public mutating func queue(endpoint a: UInt8, _ buffer: DMABuffer) -> DriverStatus {
        guard let e = index(a) else { return .invalidArgument }
        if e < 2 {
            if request.length == 0 || phase == .received { return controlAcknowledge() }
            return dataIn ? controlReply(Bytes.frozen(buffer.cpu)) : controlReceive()
        }
        guard running, eps[e].has(Self.on) else { return .notReady }
        guard !eps[e].has(Self.busy) else { return .busy }
        guard buffer.cpu.count < 0x100_0000 else { return .invalidArgument }
        eps[e].buffer = buffer
        eps[e].mark(Self.busy | Self.needStart)
        return settle(e)
    }

    public mutating func stall(endpoint a: UInt8) -> DriverStatus {
        guard let e = index(a) else { return .invalidArgument }
        if e < 2 {
            guard phase == .request || phase == .received || phase == .waitStatus else { return .notReady }
            return stallControl()
        }
        guard eps[e].has(Self.on) else { return .notReady }
        if eps[e].has(Self.halted) { return .success }
        if eps[e].has(Self.needStop | Self.needConfig) { return .busy }
        let s = command(e, 4)
        if s == .success { eps[e].mark(Self.halted) }
        return s
    }

    /// Clears a halt and resets the data toggle. A transfer in flight is
    /// started over.
    public mutating func clearStall(endpoint a: UInt8) -> DriverStatus {
        guard let e = index(a) else { return .invalidArgument }
        if e < 2 { return .success }
        guard eps[e].has(Self.on) else { return .notReady }
        if eps[e].has(Self.started) { eps[e].mark(Self.needStop) }
        if eps[e].has(Self.busy) { eps[e].mark(Self.needStart) }
        eps[e].mark(Self.halted, false)
        eps[e].mark(Self.needClear)
        return settle(e)
    }

    mutating func finished(_ e: Int, _ status: UInt32) -> USBDeviceEvent {
        let x = eps[e]
        guard x.has(Self.on), x.has(Self.busy), !x.has(Self.needStart), !x.has(Self.needStop) else { return .none }
        dma.syncForCPU(part(trb(e), 128))
        let n = x.buffer.cpu.count
        let t = trb(e, Int(x.first))
        // A descriptor the core still owns means the event is stale.
        guard Bytes.shared32(mem.cpu, t + 12) & 1 == 0 else { return .none }
        let left = Int(Bytes.shared32(mem.cpu, t + 8) & 0xff_ffff)
        if x.first != x.last {
            Bytes.setShared32(0, mem.cpu, trb(e, Int(x.last)) + 12)
            dma.syncForDevice(part(trb(e), 128))
        }
        eps[e].mark(Self.busy, false)
        eps[e].buffer = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
        if status & 1 != 0 { stats.errors += 1; lastError = UInt32(e) << 24 | 0xbad }
        stats.transfers += 1
        if e & 1 == 0 && n > 0 { dma.syncForCPU(x.buffer) }
        return .completed(endpoint: address(e), bytes: max(0, n - left))
    }

    // MARK: Events

    mutating func teardown() {
        var e = 2
        while e < endpointCount {
            if eps[e].flags & ~Self.reserved != 0 { drop(e); _ = settle(e) }
            e += 1
        }
        configuredOnce = false
    }

    mutating func adoptSpeed() {
        switch core.regs.read32(0xc70c) & 7 {
        case 0: speed = .high
        case 1, 3: speed = .full
        case 4: speed = .superSpeed
        case 5: speed = .superSpeedPlus
        default: speed = .high
        }
        controlMax = superSpeed ? 512 : 64
        _ = configureControl(modify: true)
    }

    mutating func deviceEvent(_ type: UInt32, _ info: UInt32) -> USBDeviceEvent {
        switch type {
        case 0, 1:
            if phase != .setup && phase != .off { _ = abortControl() }
            teardown()
            suspended = false; speed = .unknown
            core.regs.modify32(0xc700, clear: 0x7f << 3)
            core.control(clear: 0x1e | 0xf << 9)
            if type == 1 {
                linked = true; stats.resets += 1; step = .busReset
                return .reset
            }
            linked = false; stats.disconnects += 1; step = .running
            // Ask the link to look for a partner again.
            if !core.before(0x194a) && core.wait(0xc70c, 1 << 29, 0, 50_000) {
                core.control()
                core.regs.modify32(0xc704, set: 5 << 5)
            }
            return .disconnected
        case 2:
            if !linked { teardown(); linked = true }
            adoptSpeed()
            stats.connects += 1; step = .connected
            return .connected(speed)
        case 3:
            if info & 0xf == 3 && !suspended { suspended = true; return .suspend }
            if (info & 0xf == 0 || info & 0xf == 15) && suspended { suspended = false; return .resume }
            return .none
        case 4:
            suspended = false
            return .resume
        case 6:
            guard info & 0xf == 3, !suspended else { return .none }
            suspended = true
            return .suspend
        case 9, 11:
            stats.errors += 1; lastError = 0xe000_0000 | type
            return type == 11 ? recover() : .none
        default: return .none
        }
    }

    /// Restarts the core after lost events, a few times at most.
    mutating func recover() -> USBDeviceEvent {
        let raw = lastError
        recoveryRun += 1; stats.recoveries += 1
        _ = disconnect()
        if recoveryRun <= 3 {
            if connect() == .success { lastError = raw }
        } else { step = .eventRing; _ = fail(.fault, raw) }
        return .disconnected
    }

    public mutating func nextEvent() -> USBDeviceEvent {
        if running && broken { return recover() }
        var budget = 256
        while running && budget > 0 {
            budget -= 1
            let count = Int(core.regs.read32(0xc40c) & 0xfffc)
            guard count > 0 else { return .none }
            guard count <= Self.ringBytes else { lastError = UInt32(count); return recover() }
            dma.syncForCPU(part(head & ~63, 64))
            let ev = Bytes.shared32(mem.cpu, head)
            head = (head + 4) % Self.ringBytes
            core.regs.write32(4, 0xc40c)
            stats.lastEvent = ev
            var out = USBDeviceEvent.none
            if ev & 1 == 0 {
                let e = Int((ev >> 1) & 0x1f), kind = (ev >> 6) & 0xf, status = (ev >> 12) & 0xf
                if e < 2 {
                    if kind == 1 { out = controlDone(e) } else if kind == 3 { controlAsked(e, status) }
                } else if e < endpointCount && (kind == 1 || kind == 2) {
                    out = finished(e, status)
                    if kind == 1 { eps[e].mark(Self.started, false) }
                }
            } else if ev & 0xfe == 0 {
                out = deviceEvent((ev >> 8) & 0xf, (ev >> 16) & 0x1ff)
            }
            if out != .none { return out }
        }
        return .none
    }

    public mutating func describe(_ w: inout TextWriter) {
        w.text("dwc3"); w.kv("step", Int(step.rawValue)); w.kv("phase", Int(phase.rawValue))
        w.kv("id", hex: UInt64(core.id)); w.kv("ver", hex: UInt64(core.version))
        if failedStep != .idle { w.kv("failed", Int(failedStep.rawValue)) }
        if lastError != 0 { w.kv("err", hex: UInt64(lastError)) }
        if core.hw0 != 0 {
            w.kv("gctl", hex: UInt64(core.regs.read32(0xc110))); w.kv("dcfg", hex: UInt64(core.regs.read32(0xc700)))
            w.kv("dctl", hex: UInt64(core.regs.read32(0xc704))); w.kv("dsts", hex: UInt64(core.regs.read32(0xc70c)))
        }
        w.kv("resets", stats.resets); w.kv("setups", stats.setups); w.kv("stalls", stats.stalls)
        w.kv("xfers", stats.transfers); w.kv("errors", stats.errors)
        w.kv("event", hex: UInt64(stats.lastEvent))
        w.byte(10)
    }
}
