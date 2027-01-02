public enum USBRole: UInt8 { case none, host, device }
public enum USBSpeed: UInt8 { case unknown, low, full, high, superSpeed, superSpeedPlus }

public protocol USBRoleSwitch {
    var role: USBRole { get }
    mutating func setRole(_ role: USBRole) -> DriverStatus
}

public protocol PHYDriver {
    mutating func powerOn() -> DriverStatus
    mutating func powerOff() -> DriverStatus
    /// Selects a lane arrangement, such as USB plus DisplayPort.
    mutating func setMode(_ mode: UInt32, flipped: Bool) -> DriverStatus
    /// False when a PHY asked for SuperSpeed came up without it.
    var carriesSuperSpeed: Bool { get }
}

public extension PHYDriver {
    var carriesSuperSpeed: Bool { true }
}

// MARK: - Descriptors

public struct USBSetup: Equatable {
    public var requestType: UInt8
    public var request: UInt8
    public var value: UInt16
    public var index: UInt16
    public var length: UInt16

    public init(_ type: UInt8, _ request: UInt8, _ value: UInt16 = 0, _ index: UInt16 = 0, _ length: UInt16 = 0) {
        requestType = type; self.request = request; self.value = value; self.index = index; self.length = length
    }
    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 8 else { return nil }
        self.init(b[0], b[1], Bytes.r16(b, 2), Bytes.r16(b, 4), Bytes.r16(b, 6))
    }
    public var toHost: Bool { requestType & 0x80 != 0 }
    public func encode(into out: UnsafeMutableRawBufferPointer) -> Bool {
        var w = ByteWriter(out)
        w.u8(requestType); w.u8(request); w.u16(value); w.u16(index); w.u16(length)
        return w.ok
    }
}

public struct USBDeviceDescriptor: Equatable {
    public var usbVersion: UInt16
    public var deviceClass: UInt8
    public var maxPacket0: UInt8
    public var vendor: UInt16
    public var product: UInt16
    public var release: UInt16
    public var configurations: UInt8

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 18, b[0] >= 18, b[1] == 1 else { return nil }
        usbVersion = Bytes.r16(b, 2); deviceClass = b[4]; maxPacket0 = b[7]
        vendor = Bytes.r16(b, 8); product = Bytes.r16(b, 10); release = Bytes.r16(b, 12); configurations = b[17]
    }
}

public struct USBInterfaceDescriptor: Equatable {
    public var number: UInt8
    public var alternate: UInt8
    public var endpoints: UInt8
    public var classCode: UInt32

    public init(number: UInt8, alternate: UInt8 = 0, endpoints: UInt8, classCode: UInt32) {
        self.number = number; self.alternate = alternate; self.endpoints = endpoints; self.classCode = classCode
    }
}

public struct USBEndpointDescriptor: Equatable {
    public var address: UInt8
    public var attributes: UInt8
    public var maxPacket: UInt16
    public var interval: UInt8
    public var isIn: Bool { address & 0x80 != 0 }
    public var transferType: UInt8 { attributes & 3 }

    public init(address: UInt8, attributes: UInt8, maxPacket: UInt16, interval: UInt8 = 0) {
        self.address = address; self.attributes = attributes; self.maxPacket = maxPacket; self.interval = interval
    }

    /// Physical index: number doubled, plus one for IN.
    public var slot: Int { Int(address & 0xf) << 1 | (isIn ? 1 : 0) }
}

public enum USBDescriptors {
    /// Walks a configuration descriptor. False on malformed input.
    @discardableResult
    public static func walk(_ b: UnsafeRawBufferPointer, interface: (USBInterfaceDescriptor) -> Void,
                            endpoint: (USBEndpointDescriptor) -> Void) -> Bool {
        guard b.count >= 9, b[1] == 2 else { return false }
        let total = Int(Bytes.r16(b, 2))
        guard total >= 9, total <= b.count else { return false }
        var o = Int(b[0])
        guard o >= 9 else { return false }
        while o < total {
            guard total - o >= 2 else { return false }
            let n = Int(b[o])
            guard n >= 2, n <= total - o else { return false }
            switch b[o + 1] {
            case 4:
                guard n >= 9 else { return false }
                interface(USBInterfaceDescriptor(number: b[o + 2], alternate: b[o + 3], endpoints: b[o + 4],
                                                 classCode: UInt32(b[o + 5]) << 16 | UInt32(b[o + 6]) << 8 | UInt32(b[o + 7])))
            case 5:
                guard n >= 7 else { return false }
                endpoint(USBEndpointDescriptor(address: b[o + 2], attributes: b[o + 3],
                                               maxPacket: Bytes.r16(b, o + 4) & 0x7ff, interval: b[o + 6]))
            default: break
            }
            o += n
        }
        return true
    }

    public static func classify(_ classCode: UInt32) -> DeviceClass {
        switch classCode >> 16 {
        case 0x01: return .audio
        case 0x02: return (classCode >> 8) & 0xff == 0x02 ? .serial : .ethernet
        case 0x03: return .input
        case 0x08: return .storage
        case 0x09: return .busBridge
        case 0x0e: return .camera
        case 0xe0: return classCode & 0xffff == 0x0101 ? .bluetooth : .wireless
        default: return .unknown
        }
    }
}

// MARK: - Host and device controllers

public protocol USBHostController {
    var portCount: Int { get }
    mutating func portSpeed(_ port: Int) -> USBSpeed
    mutating func resetPort(_ port: Int) -> DriverStatus
    mutating func attach(port: Int) -> UInt8?
    mutating func detach(slot: UInt8)
    mutating func control(slot: UInt8, _ setup: USBSetup, _ data: UnsafeMutableRawBufferPointer) -> Int?
    mutating func configure(slot: UInt8, _ endpoint: USBEndpointDescriptor) -> DriverStatus
    mutating func transfer(slot: UInt8, endpoint: UInt8, _ buffer: DMABuffer) -> UInt64?
    /// Bytes moved, or nil while the transfer is pending. Negative on error.
    mutating func completion(_ cookie: UInt64) -> Int?
    /// Abandons a pending transfer. Its buffer is free again on success.
    mutating func cancel(_ cookie: UInt64) -> DriverStatus
    /// Clears a halt on both sides of an endpoint.
    mutating func clearHalt(slot: UInt8, endpoint: UInt8) -> DriverStatus
}

public extension USBHostController {
    mutating func cancel(_ cookie: UInt64) -> DriverStatus { .unsupported }
    mutating func clearHalt(slot: UInt8, endpoint: UInt8) -> DriverStatus {
        control(slot: slot, USBSetup(0x02, 1, 0, UInt16(endpoint), 0), Bytes.emptyMutable) != nil ? .success : .fault
    }
}

/// Negative results of `USBHostController.completion`.
public enum USBTransferError {
    public static var stall: Int { -6 }
    public static var cancelled: Int { -1 }
    public static var gone: Int { -2 }
    public static var timedOut: Int { -3 }
    /// The controller may still use the buffer.
    public static var stuck: Int { -4 }
}

public enum USBDeviceEvent: Equatable {
    case none, reset, connected(USBSpeed), disconnected, suspend, resume
    case setup(USBSetup)
    case completed(endpoint: UInt8, bytes: Int)
}

/// After `.reset` or `.disconnected` every endpoint is off and no queued
/// transfer will complete.
public protocol USBDeviceController {
    mutating func connect() -> DriverStatus
    mutating func disconnect() -> DriverStatus
    mutating func setAddress(_ address: UInt8) -> DriverStatus
    mutating func enable(_ endpoint: USBEndpointDescriptor) -> DriverStatus
    /// An empty buffer on an IN endpoint sends a zero-length packet.
    mutating func queue(endpoint: UInt8, _ buffer: DMABuffer) -> DriverStatus
    mutating func stall(endpoint: UInt8) -> DriverStatus
    mutating func nextEvent() -> USBDeviceEvent

    var speed: USBSpeed { get }
    mutating func disable(endpoint: UInt8) -> DriverStatus
    mutating func clearStall(endpoint: UInt8) -> DriverStatus
    /// Answers the current setup with data, followed by the status stage.
    mutating func controlReply(_ data: UnsafeRawBufferPointer) -> DriverStatus
    /// Accepts the data stage of a host-to-device request. It arrives as
    /// `.completed(endpoint: 0, bytes:)` and is read through `controlData`.
    /// The request then needs `controlAcknowledge` or a stall.
    mutating func controlReceive() -> DriverStatus
    var controlData: UnsafeRawBufferPointer { get }
    /// Finishes a request that has no device-to-host data.
    mutating func controlAcknowledge() -> DriverStatus
}

public extension USBDeviceController {
    var speed: USBSpeed { .unknown }
    mutating func disable(endpoint: UInt8) -> DriverStatus { .unsupported }
    mutating func clearStall(endpoint: UInt8) -> DriverStatus { .unsupported }
    mutating func controlReply(_ data: UnsafeRawBufferPointer) -> DriverStatus { .unsupported }
    mutating func controlReceive() -> DriverStatus { .unsupported }
    var controlData: UnsafeRawBufferPointer { Bytes.empty }
    mutating func controlAcknowledge() -> DriverStatus {
        queue(endpoint: 0x80, DMABuffer(cpu: Bytes.emptyMutable, physical: 0))
    }
}

public enum USBControlReply: Equatable {
    case data(Int)
    case acknowledge
    case stall
}

/// Standard control handling for a single-configuration USB device.
public struct USBGadget {
    public private(set) var device: UnsafeRawBufferPointer
    public private(set) var configuration: UnsafeRawBufferPointer
    public let product: StaticString
    /// Strings 1 and 3. Both repeat `product` unless replaced.
    public var manufacturer: UnsafeRawBufferPointer
    public var serial: UnsafeRawBufferPointer
    /// Answers device qualifier and other-speed requests, as a high-speed
    /// capable device should.
    public var otherSpeed = Bytes.empty
    public private(set) var address: UInt8 = 0
    public private(set) var configured = false
    var halted: UInt32 = 0

    public init?(device: UnsafeRawBufferPointer, configuration: UnsafeRawBufferPointer, product: StaticString) {
        guard USBDeviceDescriptor(device) != nil, USBDescriptors.walk(configuration, interface: { _ in }, endpoint: { _ in })
        else { return nil }
        self.device = device; self.configuration = configuration; self.product = product
        manufacturer = Bytes.view(product); serial = manufacturer
    }

    /// Swaps in descriptors for another bus speed.
    public mutating func replace(device d: UnsafeRawBufferPointer, configuration c: UnsafeRawBufferPointer) -> Bool {
        guard USBDeviceDescriptor(d) != nil, USBDescriptors.walk(c, interface: { _ in }, endpoint: { _ in }) else { return false }
        device = d; configuration = c
        return true
    }

    public mutating func reset() { address = 0; configured = false; halted = 0 }

    public func hasInterface(_ n: UInt16, alternate: UInt16 = 0) -> Bool {
        var found = false
        USBDescriptors.walk(configuration, interface: { if UInt16($0.number) == n && UInt16($0.alternate) == alternate { found = true } },
                            endpoint: { _ in })
        return found
    }

    func endpointSlot(_ index: UInt16) -> Int? {
        guard index & 0xff70 == 0 else { return nil }
        let a = UInt8(index)
        let slot = Int(a & 0xf) << 1 | (a & 0x80 != 0 ? 1 : 0)
        if slot < 2 { return slot }
        var found = false
        USBDescriptors.walk(configuration, interface: { _ in }, endpoint: { if $0.address == a { found = true } })
        return found ? slot : nil
    }

    public func isHalted(_ endpoint: UInt8) -> Bool {
        guard let s = endpointSlot(UInt16(endpoint)) else { return false }
        return halted & (1 << UInt32(s)) != 0
    }

    public mutating func setHalted(_ endpoint: UInt8, _ on: Bool) {
        guard let s = endpointSlot(UInt16(endpoint)), s > 1 else { return }
        if on { halted |= 1 << UInt32(s) } else { halted &= ~(1 << UInt32(s)) }
    }

    public mutating func handle(_ s: USBSetup, into out: UnsafeMutableRawBufferPointer) -> USBControlReply {
        guard s.requestType & 0x60 == 0 else { return .stall }
        let to = s.requestType & 0x1f
        // Every standard request has one legal direction.
        let reads = s.request == 0 || s.request == 6 || s.request == 8 || s.request == 10 || s.request == 12
        guard s.toHost == reads, to <= 2 else { return .stall }
        if !reads && s.request != 7 && s.request != 48 && s.length != 0 { return .stall }
        func reply(_ b: UnsafeRawBufferPointer) -> USBControlReply {
            let n = min(b.count, Int(s.length))
            return Bytes.copy(Bytes.part(b, 0, n), into: out) ? .data(n) : .stall
        }
        func status(_ v: UInt16, _ width: Int) -> USBControlReply {
            guard out.count >= width else { return .stall }
            if width == 2 { Bytes.w16(v, out, 0) } else { out[0] = UInt8(truncatingIfNeeded: v) }
            return .data(min(width, Int(s.length)))
        }
        switch s.request {
        case 0:
            switch to {
            case 0: return status(configuration[7] & 0x40 != 0 ? 1 : 0, 2)
            case 1: return hasInterface(s.index & 0xff) ? status(0, 2) : .stall
            default:
                guard let e = endpointSlot(s.index) else { return .stall }
                return status(halted & (1 << UInt32(e)) != 0 ? 1 : 0, 2)
            }
        case 1, 3:
            guard to == 2, s.value == 0, let e = endpointSlot(s.index) else { return .stall }
            if e < 2 { return s.request == 1 ? .acknowledge : .stall }
            setHalted(UInt8(s.index), s.request == 3)
            return .acknowledge
        case 5:
            guard to == 0, s.value < 128, s.index == 0 else { return .stall }
            address = UInt8(s.value)
            return .acknowledge
        case 6:
            guard to == 0 else { return .stall }
            let i = s.value & 0xff
            switch s.value >> 8 {
            case 1: return i == 0 ? reply(device) : .stall
            case 2: return i == 0 ? reply(Bytes.part(configuration, 0, Int(Bytes.r16(configuration, 2)))) : .stall
            case 3:
                var w = ByteWriter(out)
                if i == 0 { w.u8(4); w.u8(3); w.u16(0x0409) }
                else {
                    let t = i == 1 ? manufacturer : i == 3 ? serial : Bytes.view(product)
                    guard i <= 3, t.count <= 126 else { return .stall }
                    w.u8(UInt8(2 + t.count * 2)); w.u8(3)
                    var k = 0
                    while k < t.count { w.u16(UInt16(t[k])); k += 1 }
                }
                return w.ok ? .data(min(w.count, Int(s.length))) : .stall
            case 6:
                guard i == 0, otherSpeed.count >= 9 else { return .stall }
                var w = ByteWriter(out)
                w.u8(10); w.u8(6); w.raw(Bytes.part(device, 2, 6)); w.u8(device[17]); w.u8(0)
                return w.ok ? .data(min(w.count, Int(s.length))) : .stall
            case 7:
                let total = Int(Bytes.r16(otherSpeed, 2))
                guard i == 0, total >= 9, total <= otherSpeed.count else { return .stall }
                let r = reply(Bytes.part(otherSpeed, 0, total))
                if case .data(let n) = r, n > 1 { out[1] = 7 }
                return r
            default: return .stall
            }
        case 8:
            return to == 0 ? status(configured ? UInt16(configuration[5]) : 0, 1) : .stall
        case 9:
            guard to == 0, s.value == 0 || s.value == UInt16(configuration[5]) else { return .stall }
            configured = s.value != 0
            halted = 0
            return .acknowledge
        case 10:
            return to == 1 && hasInterface(s.index) ? status(0, 1) : .stall
        case 11: return to == 1 && s.value == 0 && hasInterface(s.index) ? .acknowledge : .stall
        case 49: return to == 0 ? .acknowledge : .stall
        default: return .stall
        }
    }
}

// MARK: - Type-C

public struct TypeCPortStatus: Equatable {
    public var connected = false
    public var sourcing = false
    public var dataRole = USBRole.none
    public var powerDelivery = false
    public var alternateMode = false
    public var usb4 = false
    public var flipped = false
    /// Operating current from the negotiated request, when known.
    public var milliamps: UInt32 = 0
    public init() {}
}

public protocol TypeCController {
    var portCount: Int { get }
    mutating func status(port: Int) -> TypeCPortStatus?
    mutating func requestDataRole(port: Int, _ role: USBRole) -> DriverStatus
    mutating func requestPowerRole(port: Int, source: Bool) -> DriverStatus
    /// The next port whose state changed.
    mutating func changedPort() -> Int?
}

/// Access to the UCSI mailbox.
public protocol UCSITransport {
    mutating func read(into out: UnsafeMutableRawBufferPointer) -> Int?
    mutating func write(_ mailbox: UnsafeRawBufferPointer) -> DriverStatus
}

public struct UCSIController<T: UCSITransport, Clock: DriverClock>: TypeCController {
    public var transport: T
    public var clock: Clock
    let box: UnsafeMutableRawBufferPointer
    public private(set) var version: UInt16 = 0
    public private(set) var portCount = 0
    public var timeoutMicroseconds: UInt64 = 2_000_000

    public init?(transport: T, clock: Clock, scratch: UnsafeMutableRawBufferPointer) {
        guard scratch.count >= 528 else { return nil }
        self.transport = transport; self.clock = clock; box = scratch
    }

    var size: Int { version >= 0x200 ? 528 : 48 }

    private mutating func cci() -> UInt32? {
        guard let n = transport.read(into: box), n >= 16 else { return nil }
        return Bytes.r32(Bytes.frozen(box), 4)
    }

    private mutating func issue(_ cmd: UInt64) -> DriverStatus {
        Bytes.wipe(Bytes.part(box, 0, size))
        Bytes.w64(cmd, box, 8)
        return transport.write(Bytes.frozen(box, size))
    }

    private mutating func waitFor(_ bit: UInt32) -> UInt32? {
        let start = clock.now()
        let budget = timeoutMicroseconds * (clock.ticksPerSecond / 1000) / 1000
        while true {
            guard let c = cci() else { return nil }
            if c & bit != 0 { return c }
            if clock.now() &- start >= budget { return nil }
            clock.delay(microseconds: 5000)
        }
    }

    /// Runs a command and leaves its reply in the mailbox.
    private mutating func run(_ cmd: UInt64, _ out: UnsafeMutableRawBufferPointer = Bytes.emptyMutable) -> DriverStatus {
        var s = issue(cmd)
        guard s == .success else { return s }
        guard let c = waitFor(1 << 31) else { return .timedOut }
        let n = min(Int((c >> 8) & 0xff), out.count, size - 16)
        Bytes.copy(Bytes.part(Bytes.frozen(box), 16, n), into: out)
        if c & (1 << 25) != 0 { s = .unsupported } else if c & (1 << 30) != 0 { s = .fault }
        let a = issue(0x04 | 1 << 17)
        guard a == .success else { return a }
        guard waitFor(1 << 29) != nil else { return .timedOut }
        return s
    }

    public mutating func start() -> DriverStatus {
        guard cci() != nil else { return .notReady }
        version = Bytes.r16(Bytes.frozen(box), 0)
        guard version >= 0x100, version < 0x400 else { return .unsupported }
        var s = issue(0x01)
        guard s == .success else { return s }
        guard waitFor(1 << 27) != nil else { return .timedOut }
        s = run(0x05 | 0xdbe7_0000)
        guard s == .success else { return s }
        var cap: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &cap) { b in
            let r = run(0x06, b)
            if r == .success { portCount = Int(b[4] & 0x7f) }
            return r
        }
    }

    private func port(_ p: Int) -> UInt64? { p >= 0 && p < portCount ? UInt64(p + 1) << 16 : nil }

    public static func decode(_ b: UnsafeRawBufferPointer, version: UInt16) -> TypeCPortStatus? {
        guard b.count >= 9 else { return nil }
        let w = Bytes.r32(b, 0)
        var s = TypeCPortStatus()
        s.connected = w & (1 << 19) != 0
        guard s.connected else { return TypeCPortStatus() }
        s.sourcing = w & (1 << 20) != 0
        s.powerDelivery = (w >> 16) & 7 == 3
        s.alternateMode = w & (1 << 22) != 0
        s.usb4 = w & (3 << 23) != 0
        switch w >> 29 {
        case 1: s.dataRole = .device
        case 2, 4: s.dataRole = .host
        default: s.dataRole = .none
        }
        if s.powerDelivery { s.milliamps = ((Bytes.r32(b, 4) >> 10) & 0x3ff) * 10 }
        if version >= 0x200 && b.count >= 11 { s.flipped = b[10] & 0x40 != 0 }
        return s
    }

    public mutating func status(port p: Int) -> TypeCPortStatus? {
        guard let c = port(p) else { return nil }
        return withUnsafeTemporaryAllocation(byteCount: 32, alignment: 8) { b -> TypeCPortStatus? in
            Bytes.wipe(b)
            return run(0x12 | c, b) == .success ? Self.decode(Bytes.frozen(b), version: version) : nil
        }
    }

    public mutating func requestDataRole(port p: Int, _ role: USBRole) -> DriverStatus {
        guard let c = port(p), role != .none else { return .invalidArgument }
        return run(0x09 | c | UInt64(role == .host ? 1 : 2) << 23 | 1 << 25)
    }

    public mutating func requestPowerRole(port p: Int, source: Bool) -> DriverStatus {
        guard let c = port(p) else { return .invalidArgument }
        return run(0x0b | c | UInt64(source ? 1 : 2) << 23 | 1 << 25)
    }

    public mutating func changedPort() -> Int? {
        guard let c = cci() else { return nil }
        let p = Int((c >> 1) & 0x7f)
        guard p > 0, p <= portCount else { return nil }
        _ = status(port: p - 1)
        if issue(0x04 | 1 << 16) == .success { _ = waitFor(1 << 29) }
        return p - 1
    }
}

// MARK: - DesignWare USB3 core

/// Identification and role selection for the DWC3 core.
public struct DWC3Core<Regs: RegisterAccess>: USBRoleSwitch {
    public var regs: Regs
    public let id: UInt32

    public init?(regs: Regs) {
        var r = regs
        guard r.apertureByteCount >= 0xd000 else { return nil }
        id = r.read32(0xc120)
        let family = id >> 16
        guard family == 0x5533 || family == 0x3331 || family == 0x3332 || family == 0x3430 else { return nil }
        self.regs = r
    }

    public var role: USBRole {
        var r = regs
        switch (r.read32(0xc110) >> 12) & 3 {
        case 1: return .host
        case 2: return .device
        default: return .none
        }
    }

    public mutating func setRole(_ role: USBRole) -> DriverStatus {
        switch role {
        case .host: regs.modify32(0xc110, clear: 3 << 12, set: 1 << 12)
        case .device: regs.modify32(0xc110, clear: 3 << 12, set: 2 << 12)
        case .none: return .unsupported
        }
        return self.role == role ? .success : .fault
    }

    public mutating func resetDevice() -> DriverStatus {
        regs.modify32(0xc704, clear: 1 << 31, set: 1 << 30)
        return regs.poll32(0xc704, mask: 1 << 30, equals: 0) != nil ? .success : .timedOut
    }

    public mutating func setRunning(_ on: Bool) -> DriverStatus {
        regs.modify32(0xc704, clear: 1 << 31, set: on ? 1 << 31 : 0)
        return regs.poll32(0xc70c, mask: 1 << 22, equals: on ? 0 : 1 << 22) != nil ? .success : .timedOut
    }

    public mutating func setAddress(_ a: UInt8) { regs.modify32(0xc700, clear: 0x7f << 3, set: UInt32(a & 0x7f) << 3) }

    public mutating func deviceSpeed() -> USBSpeed {
        switch regs.read32(0xc70c) & 7 {
        case 0: return .high
        case 1, 3: return .full
        case 4: return .superSpeed
        case 5: return .superSpeedPlus
        default: return .unknown
        }
    }

    public mutating func setEventBuffer(_ b: DMABuffer) {
        regs.write64(b.device, 0xc400)
        regs.write32(UInt32(min(b.length, 0xfffc)), 0xc408)
        regs.write32(regs.read32(0xc40c), 0xc40c)
    }

    /// Sends a device endpoint command. `endpoint` is the physical index.
    public mutating func command(endpoint: UInt8, _ cmd: UInt8, _ p0: UInt32 = 0, _ p1: UInt32 = 0, _ p2: UInt32 = 0) -> DriverStatus {
        guard endpoint < 32 else { return .invalidArgument }
        let o = 0xc800 + UInt64(endpoint) * 16
        regs.write32(p0, o + 8); regs.write32(p1, o + 4); regs.write32(p2, o)
        regs.write32(UInt32(cmd) | 1 << 10, o + 12)
        guard let v = regs.poll32(o + 12, mask: 1 << 10, equals: 0) else { return .timedOut }
        return (v >> 12) & 0xf == 0 ? .success : .fault
    }

    /// Writes one transfer request block.
    public static func trb(_ out: UnsafeMutableRawBufferPointer, address: UInt64, length: UInt32, type: UInt8) {
        Bytes.w64(address, out, 0)
        Bytes.w32(length & 0xff_ffff, out, 8)
        Bytes.w32(1 | 2 | UInt32(type & 0x3f) << 4 | 1 << 10 | 1 << 11, out, 12)
    }
}
