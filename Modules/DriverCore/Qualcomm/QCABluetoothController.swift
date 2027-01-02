/// H4 transport that speaks Qualcomm in-band sleep and filters out the
/// controller's diagnostic traffic.
public struct QCABluetoothTransport<Port: SerialPortDriver, Clock: DriverClock>: HCITransport {
    public var h4: H4Transport<Port>
    var clock: Clock
    public private(set) var sleep = QCAInBandSleep()
    public private(set) var sleepEnabled = false
    let held: UnsafeMutableRawBufferPointer
    let scratch: UnsafeMutableRawBufferPointer
    var heldBytes = 0
    var lastSend: UInt64 = 0
    public private(set) var diagnostics = 0
    public private(set) var wakeFailures = 0
    /// The controller began dumping its memory after a crash.
    public private(set) var crashed = false

    init?(port: Port, clock: Clock, arena: inout StorageArena) {
        guard var t = H4Transport(port: port, buffer: arena.bytes(1100)) else { return nil }
        t.stopsAtSignal = true
        h4 = t; self.clock = clock
        held = arena.bytes(4096); scratch = arena.bytes(1100)
        guard !arena.exhausted else { return nil }
    }

    mutating func enableSleep(_ on: Bool) { sleepEnabled = on; sleep = QCAInBandSleep(); lastSend = clock.now() }

    mutating func clear() {
        var n = 0
        while n < 8192 && h4.port.read() != nil { n += 1 }
        h4.resynchronize(); _ = h4.takeSignal()
        heldBytes = 0; crashed = false
    }

    mutating func pull(_ out: UnsafeMutableRawBufferPointer) -> (type: HCIPacketType, length: Int)? {
        var budget = 256
        while budget > 0 {
            budget -= 1
            let got = h4.receive(into: out)
            let s = h4.takeSignal()
            if s != 0 {
                if sleepEnabled, let back = sleep.received(s) { _ = h4.put(back) }
                continue
            }
            guard let got else { return nil }
            let b = Bytes.frozen(out, got.length)
            if got.type == .acl && Bytes.r16(b, 0) == 0x2edc { diagnostics += 1; continue }
            if got.type == .event && got.length >= 4 && b[0] == 0xff && b[2] == 0x01 && b[3] == 0x08 { crashed = true; continue }
            return got
        }
        return nil
    }

    mutating func wake() -> Bool {
        var tries = 0
        while let w = sleep.beforeSending() {
            guard tries < 10 else { wakeFailures += 1; return false }
            tries += 1
            guard h4.put(w) else { return false }
            let start = clock.now(), budget = clock.ticksPerSecond / 10
            while !sleep.awake && clock.now() &- start < budget {
                if let (t, n) = pull(scratch) {
                    if heldBytes + 3 + n <= held.count {
                        held[heldBytes] = t.rawValue
                        Bytes.w16(UInt16(n), held, heldBytes + 1)
                        Bytes.copy(Bytes.frozen(scratch, n), into: held, at: heldBytes + 3)
                        heldBytes += 3 + n
                    }
                } else { clock.relax() }
            }
        }
        return true
    }

    public mutating func send(_ type: HCIPacketType, _ packet: UnsafeRawBufferPointer) -> DriverStatus {
        if sleepEnabled {
            guard wake() else { return .timedOut }
            lastSend = clock.now()
        }
        return h4.send(type, packet)
    }

    public mutating func receive(into out: UnsafeMutableRawBufferPointer) -> (type: HCIPacketType, length: Int)? {
        if heldBytes > 0 {
            let q = Bytes.frozen(held, heldBytes)
            let t = HCIPacketType(rawValue: q[0]) ?? .event, n = Int(Bytes.r16(q, 1))
            let ok = Bytes.copy(Bytes.part(q, 3, n), into: out)
            Bytes.copy(Bytes.rest(q, from: n + 3), into: held)
            heldBytes -= n + 3
            if ok { return (t, n) }
        }
        let got = pull(out)
        if got == nil && sleepEnabled && sleep.awake && clock.now() &- lastSend >= clock.ticksPerSecond * 2, let s = sleep.idle() { _ = h4.put(s) }
        return got
    }
}

/// Power and firmware bring-up for a WCN7850 Bluetooth controller on a UART.
public struct QCABluetoothController<Port: SerialPortDriver, Clock: DriverClock, Res: DeviceResources, FW: FirmwareStore> {
    public typealias Host = BluetoothHost<QCABluetoothTransport<Port, Clock>, Clock>
    public enum Step: UInt8 { case off, power, port, version, speed, patch, board, config, start, address, ready }

    public var host: Host
    public var resources: Res
    let firmware: FW
    let scratch: UnsafeMutableRawBufferPointer
    let label: UnsafeMutableRawBufferPointer
    var labelBytes = 0
    public var baud: UInt32
    /// Address to program. Zero keeps the controller's own.
    public var address: UInt64
    public var inBandSleep = true
    public var attempts = 3
    public private(set) var step = Step.off
    public private(set) var status = DriverStatus.success
    public private(set) var version: QCABluetoothVersion?
    public private(set) var boardID: UInt16 = 0
    public private(set) var genericConfig = false
    /// The controller still uses the placeholder address from its firmware.
    public private(set) var defaultAddress = false
    public private(set) var speedConfirmed = false
    var powered = 0

    public static var memory: Int { 36_000 }
    public var buildLabel: UnsafeRawBufferPointer { Bytes.frozen(label, labelBytes) }

    /// `resources` are those of the `bluetooth` node; switching on its
    /// supplies is expected to raise the module's enable line. `baud` is
    /// the node's `max-speed`.
    public init?(port: Port, clock: Clock, resources: Res, firmware: FW, arena: inout StorageArena,
                 baud: UInt32 = 3_200_000, address: UInt64 = 0) {
        guard QCABluetooth.baudCode(baud) != nil, let t = QCABluetoothTransport(port: port, clock: clock, arena: &arena),
              let h = Host(transport: t, clock: clock, arena: &arena) else { return nil }
        host = h; self.resources = resources; self.firmware = firmware; self.baud = baud; self.address = address
        scratch = arena.bytes(16384); label = arena.bytes(64)
        guard !arena.exhausted else { return nil }
    }

    static func supply(_ i: Int) -> StaticString {
        switch i {
        case 0: return "vddaon"
        case 1: return "vddwlcx"
        case 2: return "vddwlmx"
        case 3: return "vddrfacmn"
        case 4: return "vddrfa0p8"
        case 5: return "vddrfa1p2"
        default: return "vddrfa1p8"
        }
    }

    mutating func powerUp() -> DriverStatus {
        while powered < 7 {
            let s = resources.setSupply(Self.supply(powered), on: true)
            guard s == .success else { return s }
            powered += 1
        }
        host.clock.delay(microseconds: 100_000)
        return .success
    }

    mutating func powerDown() {
        host.transport.enableSleep(false)
        while powered > 0 { powered -= 1; _ = resources.setSupply(Self.supply(powered), on: false) }
    }

    /// Powers the controller and loads firmware. `host` is then initialized.
    public mutating func start() -> DriverStatus {
        var n = 0
        repeat {
            n += 1
            status = bringUp()
            if status == .success { step = .ready; return .success }
            powerDown()
            // Missing or malformed firmware will not improve on retry.
            if status == .invalidArgument || status == .exhausted || (status == .notReady && (step == .patch || step == .config)) { break }
        } while n < attempts
        return status
    }

    /// If `host` was handed to a stack, assign it back first.
    public mutating func stop() {
        if step == .ready && !host.transport.crashed {
            _ = QCABluetooth.shutdown(&host)
            host.clock.delay(microseconds: 10_000)
        }
        powerDown()
        step = .off
    }

    mutating func bringUp() -> DriverStatus {
        host.transport.enableSleep(false)
        speedConfirmed = false; labelBytes = 0; boardID = 0
        step = .power
        var s = powerUp()
        guard s == .success else { return s }
        step = .port
        s = host.transport.h4.port.configure(baud: 115_200)
        guard s == .success else { return s }
        host.transport.clear()

        step = .version
        guard let v = QCABluetooth.version(&host) else { return .fault }
        version = v
        // Look the patch up before touching the controller further.
        let patch = withUnsafeTemporaryAllocation(byteCount: 32, alignment: 1) { b -> UnsafeRawBufferPointer? in
            var w = TextWriter(storage: b)
            QCABluetooth.patchPath(v, &w)
            return firmware.image(w.written)
        }
        step = .patch
        guard let patch else { return .notReady }
        guard let head = QCABluetoothPatch(patch), QCABluetoothVersion(product: 0, patch: 0, rom: head.rom, soc: 0).romCode == v.romCode else { return .invalidArgument }

        if baud != 115_200 {
            step = .speed
            s = switchSpeed()
            guard s == .success else { return s }
        }
        step = .patch
        s = QCABluetooth.download(&host, patch)
        guard s == .success else { return s }
        host.clock.delay(microseconds: 10_000)

        step = .board
        boardID = QCABluetooth.boardID(&host) ?? 0
        step = .config
        guard let (image, generic) = QCABluetooth.config(firmware, v, board: boardID) else { return .notReady }
        genericConfig = generic
        guard Bytes.copy(image, into: scratch) else { return .exhausted }
        let copy = Bytes.part(scratch, 0, image.count)
        s = QCABluetooth.prepareConfig(copy, baud: baud, inBandSleep: inBandSleep)
        guard s == .success else { return s }
        s = QCABluetooth.download(&host, Bytes.frozen(copy))
        guard s == .success else { return s }

        step = .start
        // Logging left on is filtered out by the transport.
        s = host.command(0xfc17) { $0.u8(0x14); $0.u8(0) }
        guard s == .success || s == .denied else { return s }
        s = host.command(HCI.reset).0
        guard s == .success else { return s }
        labelBytes = QCABluetooth.buildLabel(&host, into: label) ?? 0
        s = host.initialize()
        guard s == .success else { return s }
        if address != 0 {
            // After the last reset, which could restore the default.
            step = .address
            // The read-back below decides whether it took.
            s = QCABluetooth.setAddress(&host, address)
            guard s == .success || s == .denied else { return s }
            let (r, n) = host.command(HCI.readAddress, into: scratch)
            guard r == .success, n >= 7 else { return .fault }
            host.info.address = BluetoothAddress.read(Bytes.frozen(scratch), 1)
            guard host.info.address == address else { return .fault }
        }
        defaultAddress = host.info.address == QCABluetooth.configAddress(image)
        host.transport.enableSleep(inBandSleep)
        return .success
    }

    mutating func switchSpeed() -> DriverStatus {
        // The controller must not answer while the line changes speed.
        host.transport.h4.port.holdReceive(true)
        defer { host.transport.h4.port.holdReceive(false) }
        var s = QCABluetooth.requestBaud(&host, baud)
        guard s == .success else { return s }
        // Let the five command bytes leave the UART before the rate changes.
        host.clock.delay(microseconds: 1_000)
        s = host.transport.h4.port.configure(baud: baud)
        guard s == .success else { return s }
        host.transport.h4.resynchronize()
        host.transport.h4.port.holdReceive(false)
        // The controller confirms at the new rate.
        let start = host.clock.now(), budget = host.clock.ticksPerSecond / 5
        while !speedConfirmed && host.clock.now() &- start < budget {
            if let (t, n) = host.transport.receive(into: scratch) {
                if t == .event && n >= 2 && (scratch[0] == 0xff || scratch[0] == 0x0e) { speedConfirmed = true }
            } else { host.clock.relax() }
        }
        if speedConfirmed { return .success }
        // Without control of the flow lines the confirmation can be lost.
        host.transport.clear()
        return QCABluetooth.version(&host) != nil ? .success : .timedOut
    }
}
