/// The 48-bit identity a peripheral reports during enumeration.
public struct SoundWireID: Equatable {
    public var raw: UInt64
    public init(_ raw: UInt64) { self.raw = raw & 0xffff_ffff_ffff }
    public var version: UInt8 { UInt8(raw >> 44) }
    public var unique: UInt8 { UInt8((raw >> 40) & 0xf) }
    public var manufacturer: UInt16 { UInt16(truncatingIfNeeded: raw >> 24) }
    public var part: UInt16 { UInt16(truncatingIfNeeded: raw >> 8) }
    public var deviceClass: UInt8 { UInt8(truncatingIfNeeded: raw) }
}

public struct SoundWireFrame: Equatable {
    static let rowTable: [24 of UInt16] = [48, 50, 60, 64, 75, 80, 125, 147, 96, 100, 120, 128,
                                           150, 160, 250, 0, 192, 200, 240, 256, 72, 144, 90, 180]
    public let rows: Int
    public let columns: Int
    /// Encoding shared by the peripheral and controller frame registers.
    public let code: UInt8

    public init?(rows: Int, columns: Int) {
        guard columns >= 2, columns <= 16, columns % 2 == 0, rows > 0 else { return nil }
        var i = 0
        while i < 24 && Int(Self.rowTable[i]) != rows { i += 1 }
        guard i < 24 else { return nil }
        self.rows = rows; self.columns = columns
        code = UInt8(i << 3 | (columns / 2 - 1))
    }

    public var bits: Int { rows * columns }
}

/// Where a port's samples sit in the frame.
public struct SoundWireTransport: Equatable {
    /// Frame bits between samples, 1...65536.
    public var interval: Int
    public var offset1: UInt8
    public var offset2: UInt8?
    public var bitsPerSample: UInt8
    public var blockPacking: UInt8?
    public var groupCount: UInt8?
    public var hStart: UInt8?
    public var hStop: UInt8?
    public var lane: UInt8?
    public var flowMode: UInt8 = 0
    public var dataMode: UInt8 = 0

    public init(interval: Int, offset1: UInt8, offset2: UInt8? = nil, bitsPerSample: UInt8 = 1,
                blockPacking: UInt8? = nil, groupCount: UInt8? = nil,
                hStart: UInt8? = nil, hStop: UInt8? = nil, lane: UInt8? = nil) {
        self.interval = interval; self.offset1 = offset1; self.offset2 = offset2
        self.bitsPerSample = bitsPerSample; self.blockPacking = blockPacking; self.groupCount = groupCount
        self.hStart = hStart; self.hStop = hStop; self.lane = lane
    }

    var isValid: Bool {
        interval >= 1 && interval <= 65536 && bitsPerSample >= 1 && bitsPerSample <= 64
            && (hStart ?? 0) < 16 && (hStop ?? 0) < 16 && flowMode < 4 && dataMode < 4
    }
}

public enum SoundWirePortKind: UInt8 {
    /// Only the low interval byte and one offset are programmable.
    case simple
    case reduced
    case full
}

/// One peripheral port wired to one controller port.
public struct SoundWireLink {
    public var device: UInt8
    public var port: UInt8
    public var controllerPort: UInt8
    public var channels: UInt8
    public var kind: SoundWirePortKind
    public var fixedWordLength: Bool
    /// Zero when the port needs no prepare handshake.
    public var prepareMicroseconds: UInt64
    /// Nil asks the controller for its fixed layout.
    public var transport: SoundWireTransport?

    public init(device: UInt8, port: UInt8, controllerPort: UInt8, channels: UInt8,
                kind: SoundWirePortKind = .full, fixedWordLength: Bool = false,
                prepareMicroseconds: UInt64 = 0, transport: SoundWireTransport? = nil) {
        self.device = device; self.port = port; self.controllerPort = controllerPort; self.channels = channels
        self.kind = kind; self.fixedWordLength = fixedWordLength
        self.prepareMicroseconds = prepareMicroseconds; self.transport = transport
    }
}

public enum SoundWirePresence: UInt8 { case absent, attached, alert, reserved }

/// What a SoundWire controller offers the bus layer. Registers here are
/// the 16-bit addresses carried on the wire.
public protocol SoundWireController {
    /// True when the controller assigns device numbers itself.
    var enumeratesInHardware: Bool { get }
    var frame: SoundWireFrame { get }
    /// Bits per second on one lane.
    var bitRate: UInt32 { get }
    mutating func start() -> DriverStatus
    mutating func read(device: UInt8, register: UInt16) -> UInt8?
    mutating func write(device: UInt8, register: UInt16, _ value: UInt8) -> DriverStatus
    mutating func presence(_ device: UInt8) -> SoundWirePresence
    mutating func hardwareID(_ device: UInt8) -> SoundWireID?
    mutating func activeBank() -> UInt8
    func transport(port: UInt8) -> SoundWireTransport?
    mutating func configure(port: UInt8, bank: UInt8, _ t: SoundWireTransport, channels: UInt8) -> DriverStatus
    mutating func setFrame(_ f: SoundWireFrame, bank: UInt8) -> DriverStatus
    /// Clears controller events and returns their raw bits.
    mutating func service() -> UInt32
}

public extension SoundWireController {
    var enumeratesInHardware: Bool { false }
    mutating func hardwareID(_ device: UInt8) -> SoundWireID? { nil }
    func transport(port: UInt8) -> SoundWireTransport? { nil }
    mutating func service() -> UInt32 { 0 }
}

public struct SoundWireDevice {
    public var number: UInt8 = 0
    public var id = SoundWireID(0)
    public var present = false
    /// Counts attachments, so a driver can tell that registers were lost.
    public var generation: UInt32 = 0
    public var parityErrors = 0
    public var clashes = 0
    public var vendorAlerts = 0
    public var portAlerts: UInt16 = 0
    var page: Int32 = -1
}

public enum SoundWireStep: UInt8 {
    case idle, controller, enumeration, running, configure, prepare, enable, disable, bankSwitch
}

public enum SoundWireStreamState: UInt8 { case free, configured, prepared, enabled }

struct SoundWireEntry {
    var link: SoundWireLink
    var transport: SoundWireTransport
    var stream: UInt8
}

struct SoundWireBusState<M: SoundWireController, K: DriverClock> {
    var controller: M
    var clock: K
    var devices: UnsafeMutableBufferPointer<SoundWireDevice>
    var entries: FixedList<SoundWireEntry>
    var streams = [8 of SoundWireStreamState](repeating: .free)
    var bank: UInt8 = 0
    var step = SoundWireStep.idle
    var lastError: UInt32 = 0
    var events: UInt32 = 0
    var running = false
    var frame: SoundWireFrame
}

/// A SoundWire bus. Copies share one state, so every peripheral driver can
/// hold its own handle.
public struct SoundWireBus<M: SoundWireController, K: DriverClock> {
    public static var broadcast: UInt8 { 15 }
    public static var maxDevices: Int { 11 }
    public static var arenaBytes: Int { 8192 }

    let state: UnsafeMutablePointer<SoundWireBusState<M, K>>

    public init?(controller: M, clock: K, arena: inout StorageArena) {
        let d = arena.table(SoundWireDevice.self, 12)
        let e = arena.table(SoundWireEntry.self, 48)
        guard !arena.exhausted else { return nil }
        var i = 0
        while i < 12 {
            var v = SoundWireDevice(); v.number = UInt8(i)
            d.baseAddress!.advanced(by: i).initialize(to: v); i += 1
        }
        guard let s = arena.place(SoundWireBusState(controller: controller, clock: clock, devices: d,
                                                    entries: FixedList(e), frame: controller.frame)) else { return nil }
        state = s
    }

    public var controller: M {
        get { state.pointee.controller }
        nonmutating set { state.pointee.controller = newValue }
    }
    public var step: SoundWireStep { state.pointee.step }
    /// Device number in bits 23:16 and wire register in bits 15:0.
    public var lastError: UInt32 { state.pointee.lastError }
    public var events: UInt32 { state.pointee.events }
    public var bank: UInt8 { state.pointee.bank }
    public var isRunning: Bool { state.pointee.running }

    public func device(_ n: UInt8) -> SoundWireDevice? {
        n >= 1 && n <= 11 && state.pointee.devices[Int(n)].present ? state.pointee.devices[Int(n)] : nil
    }

    public var deviceCount: Int {
        var n = 0, i = 1
        while i <= 11 { if state.pointee.devices[i].present { n += 1 }; i += 1 }
        return n
    }

    public func find(manufacturer: UInt16, part: UInt16, unique: UInt8) -> UInt8? {
        var i = 1
        while i <= 11 {
            let d = state.pointee.devices[i]
            if d.present && d.id.manufacturer == manufacturer && d.id.part == part && d.id.unique == unique { return d.number }
            i += 1
        }
        return nil
    }

    func wait(_ microseconds: UInt64, _ done: () -> Bool) -> Bool {
        var k = state.pointee.clock
        let r = k.wait(microseconds: microseconds, until: done)
        state.pointee.clock = k
        return r
    }

    // MARK: Register access

    func fail(_ n: UInt8, _ r: UInt16) { state.pointee.lastError = UInt32(n) << 16 | UInt32(r) }

    func rawRead(_ n: UInt8, _ r: UInt16) -> UInt8? {
        let v = state.pointee.controller.read(device: n, register: r)
        if v == nil { fail(n, r) }
        return v
    }

    @discardableResult
    func rawWrite(_ n: UInt8, _ r: UInt16, _ v: UInt8) -> DriverStatus {
        let s = state.pointee.controller.write(device: n, register: r, v)
        if s != .success { fail(n, r) }
        return s
    }

    /// Maps a 32-bit address onto the wire, selecting a page when needed.
    func wire(_ n: UInt8, _ a: UInt32) -> UInt16? {
        guard device(n) != nil, a < 0x4800_0000 else { return nil }
        if a < 0x8000 { return UInt16(a) }
        let page = Int32(a >> 15)
        if state.pointee.devices[Int(n)].page != page {
            state.pointee.devices[Int(n)].page = -1
            guard rawWrite(n, 0x48, UInt8(truncatingIfNeeded: page >> 8)) == .success,
                  rawWrite(n, 0x49, UInt8(truncatingIfNeeded: page)) == .success else { return nil }
            state.pointee.devices[Int(n)].page = page
        }
        return UInt16(0x8000 | (a & 0x7fff))
    }

    public func read(_ n: UInt8, _ a: UInt32) -> UInt8? {
        guard let r = wire(n, a) else { return nil }
        return rawRead(n, r)
    }

    @discardableResult
    public func write(_ n: UInt8, _ a: UInt32, _ v: UInt8) -> DriverStatus {
        guard device(n) != nil else { return .notReady }
        guard a < 0x4800_0000 else { return .invalidArgument }
        guard let r = wire(n, a) else { return .fault }
        return rawWrite(n, r, v)
    }

    @discardableResult
    public func update(_ n: UInt8, _ a: UInt32, mask: UInt8, _ v: UInt8) -> DriverStatus {
        guard let old = read(n, a) else { return device(n) == nil ? .notReady : .fault }
        let new = (old & ~mask) | (v & mask)
        return new == old ? .success : write(n, a, new)
    }

    public func read(_ n: UInt8, _ a: UInt32, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard out.count <= 4096, a < 0x4800_0000 else { return .invalidArgument }
        var i = 0
        while i < out.count {
            guard let v = read(n, a + UInt32(i)) else { return .fault }
            out[i] = v; i += 1
        }
        return .success
    }

    public func write(_ n: UInt8, _ a: UInt32, from b: UnsafeRawBufferPointer) -> DriverStatus {
        guard b.count <= 4096, a < 0x4800_0000 else { return .invalidArgument }
        var i = 0
        while i < b.count {
            let s = write(n, a + UInt32(i), b[i])
            if s != .success { return s }
            i += 1
        }
        return .success
    }

    // MARK: Enumeration

    /// Starts the controller and waits until `expected` peripherals answer.
    public func start(expected: Int = 1, microseconds: UInt64 = 200_000) -> DriverStatus {
        var i = 1
        while i <= 11 { state.pointee.devices[i].present = false; i += 1 }
        state.pointee.entries.removeAll()
        state.pointee.streams = [8 of SoundWireStreamState](repeating: .free)
        state.pointee.running = false
        state.pointee.step = .controller
        let s = state.pointee.controller.start()
        guard s == .success else { return s }
        state.pointee.running = true
        state.pointee.frame = state.pointee.controller.frame
        state.pointee.bank = state.pointee.controller.activeBank() & 1
        state.pointee.step = .enumeration
        var result = DriverStatus.success
        let done = wait(microseconds) {
            result = enumerate()
            return result != .success || deviceCount >= expected
        }
        guard result == .success else { return result }
        guard done else { return .timedOut }
        state.pointee.step = .running
        return .success
    }

    func attach(_ n: UInt8, _ id: SoundWireID) {
        var d = SoundWireDevice()
        d.number = n; d.id = id; d.present = true
        d.generation = state.pointee.devices[Int(n)].generation &+ 1
        state.pointee.devices[Int(n)] = d
        if id.deviceClass != 0 { _ = programClock(n) }
    }

    /// Tells a SoundWire 1.2 peripheral the bus clock.
    public func programClock(_ n: UInt8) -> DriverStatus {
        let hz = state.pointee.controller.bitRate / 2
        guard hz > 0 else { return .invalidArgument }
        let bases: [5 of UInt32] = [19_200_000, 24_000_000, 24_576_000, 22_579_200, 32_000_000]
        var i = 0
        while i < 5 {
            let base = bases[i], ratio = base / hz
            if base % hz == 0 && ratio >= 1 && ratio <= 64 && ratio & (ratio - 1) == 0 {
                let scale = UInt8(ratio.trailingZeroBitCount + 1)
                var s = write(n, 0x4d, UInt8(i + 1))
                if s == .success { s = write(n, 0x62, scale) }
                if s == .success { s = write(n, 0x72, scale) }
                return s
            }
            i += 1
        }
        return .unsupported
    }

    /// Brings the device table in line with the bus.
    @discardableResult
    public func enumerate() -> DriverStatus {
        guard state.pointee.running else { return .notReady }
        state.pointee.events |= state.pointee.controller.service()
        var n: UInt8 = 1
        while n <= 11 {
            let p = state.pointee.controller.presence(n)
            let here = p == .attached || p == .alert
            let known = state.pointee.devices[Int(n)].present
            if !here && known { state.pointee.devices[Int(n)].present = false }
            if here && !known && state.pointee.controller.enumeratesInHardware {
                if let id = state.pointee.controller.hardwareID(n), id.raw != 0 { attach(n, id) }
            }
            n += 1
        }
        if state.pointee.controller.enumeratesInHardware { return .success }
        var rounds = 0
        while rounds < 11 {
            let p = state.pointee.controller.presence(0)
            guard p == .attached || p == .alert else { return .success }
            var raw: UInt64 = 0, k: UInt16 = 0
            while k < 6 {
                guard let b = rawRead(0, 0x50 + k) else { return .fault }
                raw = raw << 8 | UInt64(b); k += 1
            }
            guard raw != 0 else { return .fault }
            let id = SoundWireID(raw)
            // A returning peripheral gets its old number back.
            var slot = state.pointee.devices.firstIndex { $0.number != 0 && !$0.present && $0.id == id }
            if slot == nil { slot = state.pointee.devices.firstIndex { $0.number != 0 && $0.generation == 0 } }
            if slot == nil { slot = state.pointee.devices.firstIndex { $0.number != 0 && !$0.present } }
            guard let slot else { return .exhausted }
            let num = UInt8(slot)
            let s = rawWrite(0, 0x46, num)
            guard s == .success else { return s }
            let arrived = wait(50_000) {
                let q = state.pointee.controller.presence(num)
                return q == .attached || q == .alert
            }
            guard arrived else { fail(num, 0x46); return .timedOut }
            attach(num, id)
            rounds += 1
        }
        return .success
    }

    /// Collects attach changes and acknowledges peripheral alerts.
    public func poll() {
        guard enumerate() == .success else { return }
        var n: UInt8 = 1
        while n <= 11 {
            if state.pointee.devices[Int(n)].present && state.pointee.controller.presence(n) == .alert { acknowledge(n) }
            n += 1
        }
    }

    func acknowledge(_ n: UInt8) {
        guard let s1 = rawRead(n, 0x40) else { return }
        var ports = UInt16((s1 >> 3) & 0xf)
        if s1 & 0x80 != 0, let s2 = rawRead(n, 0x42) {
            ports |= UInt16(s2 & 0x7f) << 4
            if s2 & 0x80 != 0, let s3 = rawRead(n, 0x43) { ports |= UInt16(s3 & 0xf) << 11 }
        }
        var p: UInt16 = 0
        while p < 15 {
            if ports & (1 << p) != 0, let v = rawRead(n, p << 8), v != 0 { rawWrite(n, p << 8, v) }
            p += 1
        }
        let i = Int(n)
        if s1 & 1 != 0 { state.pointee.devices[i].parityErrors += 1 }
        if s1 & 2 != 0 { state.pointee.devices[i].clashes += 1 }
        if s1 & 4 != 0 { state.pointee.devices[i].vendorAlerts += 1 }
        state.pointee.devices[i].portAlerts |= ports
        if s1 & 7 != 0 { rawWrite(n, 0x40, s1 & 7) }
    }

    // MARK: Streams

    public func createStream() -> UInt8? {
        var i = 0
        while i < 8 {
            if state.pointee.streams[i] == .free { state.pointee.streams[i] = .configured; return UInt8(i) }
            i += 1
        }
        return nil
    }

    public func streamState(_ s: UInt8) -> SoundWireStreamState { s < 8 ? state.pointee.streams[Int(s)] : .free }

    public func add(_ link: SoundWireLink, to stream: UInt8) -> DriverStatus {
        guard streamState(stream) == .configured else { return .invalidArgument }
        guard link.port >= 1, link.port <= 14, link.controllerPort >= 1, link.controllerPort < 64, link.channels != 0 else { return .invalidArgument }
        guard device(link.device) != nil else { return .notReady }
        guard let t = link.transport ?? state.pointee.controller.transport(port: link.controllerPort), t.isValid else {
            return .invalidArgument
        }
        if link.kind != .full && t.interval > 256 { return .invalidArgument }
        let clash = state.pointee.entries.firstIndex {
            ($0.link.device == link.device && $0.link.port == link.port)
                || ($0.link.controllerPort == link.controllerPort && $0.stream != stream)
        }
        guard clash == nil else { return .busy }
        return state.pointee.entries.append(SoundWireEntry(link: link, transport: t, stream: stream)) ? .success : .exhausted
    }

    /// Fills the inactive bank with every live stream and switches to it.
    func commit(changing stream: UInt8, to next: SoundWireStreamState) -> DriverStatus {
        let bank = state.pointee.bank ^ 1
        let f = state.pointee.frame
        var s = state.pointee.controller.setFrame(f, bank: bank)
        guard s == .success else { return s }
        var used = BitSet64()
        var i = 0
        while i < state.pointee.entries.count {
            let e = state.pointee.entries[i]
            let now = e.stream == stream ? next : state.pointee.streams[Int(e.stream)]
            let mask: UInt8 = now == .enabled ? e.link.channels : 0
            // A peripheral that dropped off must not block teardown.
            let gone = device(e.link.device) == nil && (e.stream != stream || state.pointee.step == .disable)
            if now == .prepared || now == .enabled {
                if !gone {
                    s = program(e, bank: bank, mask: mask)
                    guard s == .success else { return s }
                }
                let cp = Int(e.link.controllerPort)
                if !used.contains(cp) {
                    used.insert(cp)
                    var all: UInt8 = 0, k = i
                    while k < state.pointee.entries.count {
                        let o = state.pointee.entries[k]
                        if o.stream == e.stream && o.link.controllerPort == e.link.controllerPort && mask != 0 { all |= o.link.channels }
                        k += 1
                    }
                    s = state.pointee.controller.configure(port: e.link.controllerPort, bank: bank, e.transport, channels: all)
                    guard s == .success else { return s }
                }
            } else if e.stream == stream {
                // Clear what an earlier use of this bank left behind.
                if !gone { s = write(e.link.device, UInt32(e.link.port) << 8 | UInt32(0x20 + 0x10 * bank), 0) }
                if s == .success { s = state.pointee.controller.configure(port: e.link.controllerPort, bank: bank, e.transport, channels: 0) }
                guard s == .success else { return s }
            }
            i += 1
        }
        return switchBank()
    }

    func program(_ e: SoundWireEntry, bank: UInt8, mask: UInt8) -> DriverStatus {
        let n = e.link.device, t = e.transport
        let base = UInt32(e.link.port) << 8, b = base + 0x20 + UInt32(bank) * 0x10
        let si = t.interval - 1
        var s = update(n, base + 2, mask: 0x0f, t.flowMode | t.dataMode << 2)
        func put(_ r: UInt32, _ v: UInt8?) { if s == .success, let v { s = write(n, r, v) } }
        if !e.link.fixedWordLength { put(base + 3, t.bitsPerSample - 1) }
        put(b + 2, UInt8(truncatingIfNeeded: si))
        put(b + 4, t.offset1)
        put(b + 1, t.groupCount)
        put(b + 8, t.lane)
        if e.link.kind != .simple {
            put(b + 5, t.offset2 ?? 0)
            put(b + 7, t.blockPacking ?? 0)
        }
        if e.link.kind == .full {
            put(b + 3, UInt8(truncatingIfNeeded: si >> 8))
            put(b + 6, (t.hStart ?? 0) << 4 | (t.hStop ?? 15))
        }
        put(b, mask)
        return s
    }

    /// A broadcast write of the frame shape moves the whole bus to the
    /// other bank at the next stream synchronization point.
    public func switchBank() -> DriverStatus {
        guard state.pointee.running else { return .notReady }
        let next = state.pointee.bank ^ 1
        let f = state.pointee.frame
        var s = state.pointee.controller.setFrame(f, bank: next)
        guard s == .success else { return s }
        s = rawWrite(15, 0x60 + UInt16(next) * 0x10, f.code)
        guard s == .success else { return s }
        guard wait(100_000, { state.pointee.controller.activeBank() & 1 == next }) else {
            state.pointee.step = .bankSwitch
            fail(15, 0x60 + UInt16(next) * 0x10)
            return .timedOut
        }
        state.pointee.bank = next
        return .success
    }

    func handshake(_ stream: UInt8, on: Bool) -> DriverStatus {
        var i = 0
        while i < state.pointee.entries.count {
            let e = state.pointee.entries[i]
            i += 1
            guard e.stream == stream, e.link.prepareMicroseconds > 0, on || device(e.link.device) != nil else { continue }
            let n = e.link.device, base = UInt32(e.link.port) << 8
            let s = write(n, base + 5, on ? e.link.channels : 0)
            guard s == .success else { return s }
            var broken = false
            let ready = wait(min(e.link.prepareMicroseconds, 1_000_000)) {
                guard let v = read(n, base + 4) else { broken = true; return true }
                return v & e.link.channels == 0
            }
            if broken { return .fault }
            guard ready else { fail(n, UInt16(base + 4)); return .timedOut }
        }
        return .success
    }

    func move(_ stream: UInt8, _ next: SoundWireStreamState, _ step: SoundWireStep) -> DriverStatus {
        state.pointee.step = step
        let s = commit(changing: stream, to: next)
        if s == .success { state.pointee.streams[Int(stream)] = next; state.pointee.step = .running }
        return s
    }

    public func prepare(_ stream: UInt8) -> DriverStatus {
        guard state.pointee.running else { return .notReady }
        let now = streamState(stream)
        if now == .prepared || now == .enabled { return .success }
        guard now == .configured, state.pointee.entries.firstIndex({ $0.stream == stream }) != nil else { return .invalidArgument }
        var s = move(stream, .prepared, .configure)
        guard s == .success else { return s }
        state.pointee.step = .prepare
        s = handshake(stream, on: true)
        if s == .success { state.pointee.step = .running } else {
            _ = handshake(stream, on: false)
            _ = move(stream, .configured, .prepare)
            state.pointee.step = .prepare
        }
        return s
    }

    public func enable(_ stream: UInt8) -> DriverStatus {
        switch streamState(stream) {
        case .enabled: return .success
        case .prepared: return move(stream, .enabled, .enable)
        default: return .notReady
        }
    }

    public func disable(_ stream: UInt8) -> DriverStatus {
        switch streamState(stream) {
        case .enabled: return move(stream, .prepared, .disable)
        case .free: return .invalidArgument
        default: return .success
        }
    }

    public func release(_ stream: UInt8) -> DriverStatus {
        var s = disable(stream)
        guard s == .success else { return s }
        if streamState(stream) == .prepared {
            s = handshake(stream, on: false)
            let m = move(stream, .configured, .disable)
            if s == .success { s = m }
            guard m == .success else { return m }
        }
        var i = state.pointee.entries.count
        while i > 0 { i -= 1; if state.pointee.entries[i].stream == stream { state.pointee.entries.remove(at: i) } }
        state.pointee.streams[Int(stream)] = .free
        return s
    }
}
