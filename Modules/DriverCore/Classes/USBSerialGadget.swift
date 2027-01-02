public enum USBSerialStep: UInt8 {
    case idle, connect, waiting, attached, addressed, configured, stopped, failed
}

/// A CDC-ACM serial port offered to a USB host. Output written while no
/// program has the port open is kept, newest last, and sent on open.
public struct USBSerialGadget<D: USBDeviceController, M: DeviceDMA>: SerialPortDriver {
    struct Fifo {
        let mem: UnsafeMutableRawBufferPointer
        var head = 0, count = 0
        var free: Int { mem.count - count }
        mutating func put(_ b: UnsafeRawBufferPointer) { Bytes.ringWrite(b, into: mem, at: (head + count) % mem.count); count += b.count }
        func peek(_ out: UnsafeMutableRawBufferPointer, _ n: Int) { Bytes.ringRead(Bytes.frozen(mem), at: head, into: out, n) }
        mutating func drop(_ n: Int) { let k = min(n, count); head = (head + k) % mem.count; count -= k }
        mutating func clear() { head = 0; count = 0 }
        mutating func putBack(_ b: UnsafeRawBufferPointer) {
            head = (head + mem.count - b.count) % mem.count; count += b.count
            Bytes.ringWrite(b, into: mem, at: head)
        }
    }

    static var outEndpoint: UInt8 { 0x01 }
    static var inEndpoint: UInt8 { 0x81 }
    static var noteEndpoint: UInt8 { 0x82 }
    static var chunk: Int { 4096 }
    static var fixedBytes: Int { 4096 + 4096 + 1024 + 1024 }
    /// Device memory needed with the default buffer sizes.
    public static var memoryBytes: Int { fixedBytes + 65536 + 16384 }

    public var controller: D
    public var dma: M
    public private(set) var gadget: USBGadget
    public private(set) var step = USBSerialStep.idle
    public private(set) var failedStep = USBSerialStep.idle
    public private(set) var lastError = DriverStatus.success
    public private(set) var speed = USBSpeed.unknown
    public private(set) var baud: UInt32 = 115200
    public private(set) var lineFormat: UInt32 = 8 << 16
    /// DTR in bit 0 and RTS in bit 1, as the host set them.
    public private(set) var lines: UInt8 = 0
    public private(set) var opens = 0, breaks = 0, dropped = 0, sent = 0, received = 0, stalls = 0
    /// Hold output until the host raises DTR. Clear for hosts that never do.
    public var waitForDTR = true
    /// Discard the oldest output when the buffer is full, even while open.
    public var overwrite = false

    let mem: DMABuffer
    var tx: Fifo, rx: Fifo
    var running = false, active = false, heard = false
    var txBusy = false, rxBusy = false, noteBusy = false, noteDue = false, zeroDue = false
    var txLength = 0
    var packet = 512
    var awaiting: UInt8 = 0

    /// The serial number is `prefix` followed by `unit`.
    public init?(controller: D, dma: M, unit: UInt32 = 0, transmitBytes: Int = 65536, receiveBytes: Int = 16384,
                 prefix: StaticString = "SWLINK") {
        var m = dma
        guard prefix.utf8CodeUnitCount <= 20, transmitBytes >= 1024, receiveBytes >= 1024, transmitBytes <= 1 << 24, receiveBytes <= 1 << 24 else { return nil }
        let total = Self.fixedBytes + transmitBytes + receiveBytes
        guard let b = m.allocate(bytes: total, alignment: 4096) else { return nil }
        guard b.cpu.count >= total else { m.free(b); return nil }
        let d = Bytes.part(b.cpu, 9216, 1024)
        Self.device(Bytes.part(d, 0, 32), fast: false)
        Self.device(Bytes.part(d, 32, 32), fast: true)
        let hs = Self.configuration(Bytes.part(d, 64, 128), .high)
        _ = Self.configuration(Bytes.part(d, 192, 128), .full)
        _ = Self.configuration(Bytes.part(d, 320, 128), .superSpeed)
        Self.capabilities(Bytes.part(d, 448, 32))
        var w = TextWriter(storage: Bytes.part(d, 480, 32))
        w.text(prefix); w.decimal(UInt64(unit))
        guard var g = USBGadget(device: Bytes.part(Bytes.frozen(d), 0, 18), configuration: Bytes.part(Bytes.frozen(d), 64, hs),
                                product: "SwiftOS Link") else { m.free(b); return nil }
        g.manufacturer = Bytes.view("SwiftOS")
        g.serial = w.written
        g.otherSpeed = Bytes.part(Bytes.frozen(d), 192, 128)
        self.controller = controller; self.dma = m; gadget = g; mem = b
        tx = Fifo(mem: Bytes.part(b.cpu, Self.fixedBytes, transmitBytes))
        rx = Fifo(mem: Bytes.part(b.cpu, Self.fixedBytes + transmitBytes, receiveBytes))
    }

    // MARK: Descriptors

    static func device(_ out: UnsafeMutableRawBufferPointer, fast: Bool) {
        var w = ByteWriter(out)
        w.u8(18); w.u8(1); w.u16(fast ? 0x0300 : 0x0200)
        w.u8(0xef); w.u8(0x02); w.u8(0x01); w.u8(fast ? 9 : 64)
        // A release of its own keeps hosts from reusing cached descriptors
        // of other gadgets that share this identity.
        w.u16(0x1209); w.u16(0x5a17); w.u16(0x0300)
        w.u8(1); w.u8(2); w.u8(3); w.u8(1)
    }

    static func capabilities(_ out: UnsafeMutableRawBufferPointer) {
        var w = ByteWriter(out)
        w.u8(5); w.u8(15); w.u16(22); w.u8(2)
        w.u8(7); w.u8(16); w.u8(2); w.u32(0)
        w.u8(10); w.u8(16); w.u8(3); w.u8(0); w.u16(0x000e); w.u8(1); w.u8(10); w.u16(0x7ff)
    }

    static func endpoint(_ i: Int, _ s: USBSpeed) -> USBEndpointDescriptor {
        let fast = s == .superSpeed || s == .superSpeedPlus
        let size: UInt16 = fast ? 1024 : s == .full ? 64 : 512
        switch i {
        case 0: return USBEndpointDescriptor(address: noteEndpoint, attributes: 3, maxPacket: 16, interval: s == .full ? 32 : 9)
        case 1: return USBEndpointDescriptor(address: outEndpoint, attributes: 2, maxPacket: size)
        default: return USBEndpointDescriptor(address: inEndpoint, attributes: 2, maxPacket: size)
        }
    }

    static func configuration(_ out: UnsafeMutableRawBufferPointer, _ s: USBSpeed) -> Int {
        let fast = s == .superSpeed
        var w = ByteWriter(out)
        let total = fast ? 93 : 75
        w.u8(9); w.u8(2); w.u16(UInt16(total)); w.u8(2); w.u8(1); w.u8(0); w.u8(0x80); w.u8(fast ? 13 : 50)
        func bytes(_ v: UInt64, _ n: Int) { w.put(v, n) }
        bytes(0x0001_0202_0200_0b08, 8)       // Association of both interfaces.
        bytes(0x0102_0201_0000_0409, 8); w.u8(0)
        bytes(0x0110_0024_05, 5)              // Header, CDC 1.10.
        bytes(0x0100_0124_05, 5)              // Call management.
        bytes(0x0602_2404, 4)                 // Line coding, line state, break.
        bytes(0x0100_0624_05, 5)              // Union.
        var i = 0
        while i < 3 {
            if i == 1 { bytes(0x0000_0a02_0001_0409, 8); w.u8(0) }
            let e = endpoint(i, s)
            w.u8(7); w.u8(5); w.u8(e.address); w.u8(e.attributes); w.u16(e.maxPacket); w.u8(e.interval)
            if fast { w.u8(6); w.u8(0x30); w.u8(0); w.u8(0); w.u16(e.transferType == 3 ? e.maxPacket : 0) }
            i += 1
        }
        return w.count
    }

    func area(_ o: Int, _ n: Int) -> DMABuffer { mem.slice(o, n) ?? mem }
    var txArea: DMABuffer { area(0, Self.chunk) }
    var rxArea: DMABuffer { area(4096, packet) }
    var noteArea: DMABuffer { area(8192, 10) }
    var reply: UnsafeMutableRawBufferPointer { Bytes.part(mem.cpu, 9216 + 512, 512) }
    func table(_ o: Int, _ n: Int) -> UnsafeRawBufferPointer { Bytes.part(Bytes.frozen(mem.cpu), 9216 + o, n) }

    mutating func adopt(_ s: USBSpeed) {
        guard s != .unknown else { return }
        speed = s
        packet = Int(Self.endpoint(1, s).maxPacket)
        switch s {
        case .superSpeed, .superSpeedPlus:
            _ = gadget.replace(device: table(32, 18), configuration: table(320, 128)); gadget.otherSpeed = Bytes.empty
        case .full:
            _ = gadget.replace(device: table(0, 18), configuration: table(192, 128)); gadget.otherSpeed = table(64, 128)
        default:
            _ = gadget.replace(device: table(0, 18), configuration: table(64, 128)); gadget.otherSpeed = table(192, 128)
        }
    }

    // MARK: Control

    public var isConfigured: Bool { active }
    /// True once a program on the host has the port open.
    public var isOpen: Bool { active && (!waitForDTR || lines & 1 != 0 || heard) }
    public var available: Int { rx.count }
    public var pendingOutput: Int { tx.count + txLength }
    public var writable: Int { tx.free }

    mutating func fail(_ s: DriverStatus) -> DriverStatus {
        failedStep = step; lastError = s; step = .failed
        return s
    }

    public mutating func start() -> DriverStatus {
        if running { return .success }
        step = .connect
        let s = controller.connect()
        guard s == .success else { return fail(s) }
        running = true; step = .waiting
        return .success
    }

    public mutating func stop() -> DriverStatus {
        guard running else { return .success }
        let s = controller.disconnect()
        running = false; forget(); step = .stopped
        return s
    }

    mutating func forget() {
        quiet(); gadget.reset(); awaiting = 0; rx.clear()
    }

    mutating func quiet() {
        // Unsent output stays in the buffer for the next connection.
        if txBusy && txLength > 0 {
            let k = min(txLength, tx.free)
            dropped += txLength - k
            tx.putBack(Bytes.part(Bytes.frozen(mem.cpu), txLength - k, k))
        }
        active = false; heard = false; lines = 0
        txBusy = false; rxBusy = false; noteBusy = false; noteDue = false; zeroDue = false; txLength = 0
    }

    mutating func close() {
        if active {
            var i = 0
            while i < 3 { _ = controller.disable(endpoint: Self.endpoint(i, speed).address); i += 1 }
        }
        quiet()
    }

    mutating func open() -> DriverStatus {
        var i = 0
        while i < 3 {
            let s = controller.enable(Self.endpoint(i, speed))
            if s != .success {
                while i > 0 { i -= 1; _ = controller.disable(endpoint: Self.endpoint(i, speed).address) }
                return s
            }
            i += 1
        }
        active = true; noteDue = true; step = .configured
        return .success
    }

    /// Services the controller. Call often, at least every few milliseconds
    /// while the host enumerates.
    public mutating func poll() {
        guard running else { return }
        var n = 0
        while n < 64 {
            let e = controller.nextEvent()
            n += 1
            switch e {
            case .none: pump(); return
            case .reset: forget(); step = .attached
            case .disconnected: forget(); speed = .unknown; step = .waiting
            case .connected(let s): adopt(s); step = .attached
            case .suspend, .resume: break
            case .setup(let s): handle(s)
            case .completed(let a, let k): completed(a, k)
            }
        }
        pump()
    }

    mutating func refuse() { stalls += 1; _ = controller.stall(endpoint: 0) }
    mutating func accept() { if controller.controlAcknowledge() != .success { refuse() } }

    mutating func answer(_ b: UnsafeRawBufferPointer, _ s: USBSetup) {
        let n = min(b.count, Int(s.length))
        let r = controller.controlReply(Bytes.part(b, 0, n))
        guard r != .success else { return }
        guard r == .unsupported, n > 0 else { refuse(); return }
        let a = area(9216 + 512, n)
        if b.baseAddress != UnsafeRawPointer(a.cpu.baseAddress) { Bytes.copy(Bytes.part(b, 0, n), into: a.cpu) }
        dma.syncForDevice(a)
        if controller.queue(endpoint: 0x80, a) != .success { refuse() }
    }

    mutating func expect(_ what: UInt8) {
        awaiting = what
        if controller.controlReceive() != .success { awaiting = 0; refuse() }
    }

    mutating func handle(_ s: USBSetup) {
        awaiting = 0
        if speed == .unknown { adopt(controller.speed) }
        if s.requestType & 0x60 == 0x20 { handleClass(s); return }
        if s == USBSetup(0x80, 6, 0x0f00, 0, s.length) && gadget.device[3] == 3 { answer(table(448, 22), s); return }
        if s == USBSetup(0x00, 48, 0, 0, 6) && gadget.device[3] == 3 { expect(48); return }
        let was = gadget.configured
        switch gadget.handle(s, into: reply) {
        case .stall: refuse()
        case .data(let n): answer(Bytes.frozen(reply, n), s)
        case .acknowledge:
            let a = UInt8(truncatingIfNeeded: s.index)
            switch s.request {
            case 5:
                guard controller.setAddress(gadget.address) == .success else { refuse(); return }
                step = .addressed
            case 9:
                if was || active { close() }
                rx.clear()
                if gadget.configured {
                    let r = open()
                    if r != .success {
                        _ = gadget.handle(USBSetup(0, 9), into: reply)
                        lastError = r; failedStep = .configured; refuse(); return
                    }
                } else { step = .addressed }
            case 11:
                // Selecting the setting again resets the data toggles.
                if active {
                    var i = 0
                    while i < 3 {
                        let e = Self.endpoint(i, speed).address
                        if (i == 0) == (s.index == 0) { gadget.setHalted(e, false); _ = controller.clearStall(endpoint: e) }
                        i += 1
                    }
                }
            case 1: if a & 0xf != 0 { _ = controller.clearStall(endpoint: a) }
            case 3:
                let r = controller.stall(endpoint: a)
                if r != .success { gadget.setHalted(a, false); refuse(); return }
            default: break
            }
            accept()
        }
    }

    mutating func handleClass(_ s: USBSetup) {
        guard active, s.index == 0 else { refuse(); return }
        switch (s.requestType, s.request) {
        case (0x21, 0x20):
            if s.length == 7 { expect(0x20) } else { refuse() }
        case (0xa1, 0x21):
            Bytes.w32(baud, reply, 0); Bytes.w32(lineFormat, reply, 4)
            answer(Bytes.frozen(reply, 7), s)
        case (0x21, 0x22):
            guard s.length == 0 else { refuse(); return }
            let before = lines & 1
            lines = UInt8(s.value & 3)
            if before == 0 && lines & 1 != 0 { opens += 1 }
            if before != 0 && lines & 1 == 0 { heard = false }
            noteDue = true
            accept()
        case (0x21, 0x23):
            guard s.length == 0 else { refuse(); return }
            if s.value != 0 { breaks += 1 }
            accept()
        default: refuse()
        }
    }

    mutating func completed(_ a: UInt8, _ n: Int) {
        switch a {
        case 0:
            let d = controller.controlData, what = awaiting
            awaiting = 0
            if what == 0x20 && d.count == 7 {
                baud = Bytes.r32(d, 0)
                lineFormat = UInt32(d[4]) | UInt32(d[5]) << 8 | UInt32(d[6]) << 16
                accept()
            } else if what == 48 && d.count == 6 { accept() } else { refuse() }
        case Self.outEndpoint:
            guard rxBusy else { return }
            rxBusy = false
            let b = rxArea, k = min(max(n, 0), b.cpu.count, rx.free)
            dma.syncForCPU(b)
            rx.put(Bytes.frozen(b.cpu, k)); received += k
            // Some hosts never raise DTR. Traffic shows the port is in use.
            if k > 0 && !heard { if !isOpen { opens += 1 }; heard = true }
        case Self.inEndpoint:
            guard txBusy else { return }
            txBusy = false
            sent += txLength
            zeroDue = txLength > 0 && txLength % packet == 0
            txLength = 0
        case Self.noteEndpoint: noteBusy = false
        default: break
        }
    }

    mutating func pump() {
        guard active else { return }
        if !rxBusy && rx.free >= packet {
            dma.syncForDevice(rxArea)
            let r = controller.queue(endpoint: Self.outEndpoint, rxArea)
            if r == .success { rxBusy = true } else { lastError = r }
        }
        if noteDue && !noteBusy {
            let b = noteArea
            var w = ByteWriter(b.cpu)
            // SERIAL_STATE with carrier and data set ready.
            w.u8(0xa1); w.u8(0x20); w.u16(0); w.u16(0); w.u16(2); w.u16(3)
            dma.syncForDevice(b)
            if controller.queue(endpoint: Self.noteEndpoint, b) == .success { noteBusy = true; noteDue = false }
        }
        guard !txBusy, isOpen else { return }
        let n = min(tx.count, Self.chunk)
        guard n > 0 || zeroDue else { return }
        let b = n > 0 ? area(0, n) : DMABuffer(cpu: Bytes.emptyMutable, physical: txArea.physical, device: txArea.device)
        if n > 0 { tx.peek(b.cpu, n); dma.syncForDevice(b) }
        let r = controller.queue(endpoint: Self.inEndpoint, b)
        if r == .success { tx.drop(n); txBusy = true; txLength = n; zeroDue = false } else { lastError = r }
    }

    // MARK: Data

    /// The host chooses the rate. Any rate is carried at bus speed.
    public mutating func configure(baud b: UInt32) -> DriverStatus { b > 0 ? .success : .invalidArgument }

    var lossy: Bool { overwrite || !isOpen }

    /// Queues output and returns how much was taken. While the port is
    /// open a short count means the buffer is full.
    @discardableResult
    public mutating func write(_ data: UnsafeRawBufferPointer) -> Int {
        guard data.count > 0 else { return 0 }
        if data.count > tx.free { poll() }
        let n = store(data)
        pump()
        return n
    }

    @discardableResult
    public mutating func write(_ text: StaticString) -> Int { write(Bytes.view(text)) }

    mutating func store(_ data: UnsafeRawBufferPointer) -> Int {
        guard lossy else {
            let n = min(data.count, tx.free)
            tx.put(Bytes.part(data, 0, n))
            return n
        }
        let keep = Bytes.rest(data, from: max(0, data.count - tx.mem.count))
        dropped += data.count - keep.count
        if keep.count > tx.free { let k = keep.count - tx.free; tx.drop(k); dropped += k }
        tx.put(keep)
        return data.count
    }

    public mutating func read(into out: UnsafeMutableRawBufferPointer) -> Int {
        if rx.count == 0 { poll() }
        let n = min(out.count, rx.count)
        guard n > 0 else { return 0 }
        rx.peek(out, n); rx.drop(n)
        if !rxBusy { pump() }
        return n
    }

    public mutating func write(_ byte: UInt8) -> Bool {
        if tx.free == 0 { poll() }
        var b = byte
        let n = withUnsafeBytes(of: &b) { store($0) }
        if byte == 10 || tx.count >= packet { pump() }
        return n == 1
    }

    public mutating func read() -> UInt8? {
        if rx.count == 0 { poll() }
        guard rx.count > 0 else { return nil }
        let b = rx.mem[rx.head]
        rx.drop(1)
        if !rxBusy { pump() }
        return b
    }

    /// Services the port until output has left or the time is up.
    public mutating func drain<C: DriverClock>(microseconds: UInt64, clock: inout C) -> Bool {
        clock.wait(microseconds: microseconds) { poll(); return pendingOutput == 0 }
    }

    public func describe(_ w: inout TextWriter) {
        w.text("usb-serial"); w.kv("step", Int(step.rawValue)); w.kv("speed", Int(speed.rawValue))
        if failedStep != .idle { w.kv("failed", Int(failedStep.rawValue)) }
        if lastError != .success { w.kv("err", lastError.label) }
        w.kv("addr", Int(gadget.address)); w.kv("lines", Int(lines)); w.kv("opens", opens)
        w.kv("tx", sent); w.kv("rx", received); w.kv("queued", pendingOutput); w.kv("dropped", dropped); w.kv("stalls", stalls)
        w.byte(10)
    }
}

// Allocating through the controller's own allocator keeps the two apart
// when that allocator is a value such as `BumpDMA`.
public extension USBSerialGadget {
    init?<R: RegisterAccess, C: DriverClock>(controller: DWC3DeviceController<R, C, M>, unit: UInt32 = 0, prefix: StaticString = "SWLINK")
        where D == DWC3DeviceController<R, C, M> {
        var c = controller
        self.init(controller: c, dma: c.dma, unit: unit, prefix: prefix)
        c.dma = dma
        self.controller = c
    }

    init?<R: RegisterAccess, P: DeviceResources, C: DriverClock, X: PHYDriver>(
        controller: USBQualcommDevice<R, P, C, X, M>, unit: UInt32 = 0, prefix: StaticString = "SWLINK") where D == USBQualcommDevice<R, P, C, X, M> {
        var c = controller
        self.init(controller: c, dma: c.device.dma, unit: unit, prefix: prefix)
        c.device.dma = dma
        self.controller = c
    }
}
