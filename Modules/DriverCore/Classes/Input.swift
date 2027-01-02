public enum InputKind: UInt8 { case unknown, keyboard, mouse, touchpad, touchscreen, pen, consumer, switches }

public enum InputSignal: Equatable {
    /// `usage` packs the HID page above the usage id.
    case key(usage: UInt32, down: Bool)
    case motion(dx: Int32, dy: Int32)
    case scroll(dx: Int32, dy: Int32)
    case contact(id: UInt8, x: Int32, y: Int32, down: Bool)
    case lid(closed: Bool)
    case sync
}

public protocol InputSource {
    var kind: InputKind { get }
    mutating func next() -> InputSignal?
}

/// HID over I2C, version 1.0.
public struct HIDOverI2C<Bus: I2CController, Clock: DriverClock> {
    public var bus: Bus
    public var clock: Clock
    public let address: UInt16
    public private(set) var vendor: UInt16 = 0, product: UInt16 = 0
    public private(set) var layoutBytes = 0, inputBytes = 0
    public var powerOnMicroseconds: UInt64 = 60_000
    var layoutReg: UInt16 = 0, inputReg: UInt16 = 0, outputReg: UInt16 = 0, outputBytes = 0
    var commandReg: UInt16 = 0, dataReg: UInt16 = 0

    public init?(bus: Bus, clock: Clock, address: UInt16, descriptor: UInt16) {
        self.bus = bus; self.clock = clock; self.address = address
        var ok = false
        withUnsafeTemporaryAllocation(byteCount: 30, alignment: 2) { b in
            guard read(descriptor, b) == .success else { return }
            let r = Bytes.frozen(b)
            guard Bytes.r16(r, 0) == 30, Bytes.r16(r, 2) == 0x100 else { return }
            layoutBytes = Int(Bytes.r16(r, 4)); layoutReg = Bytes.r16(r, 6)
            inputReg = Bytes.r16(r, 8); inputBytes = Int(Bytes.r16(r, 10))
            outputReg = Bytes.r16(r, 12); outputBytes = Int(Bytes.r16(r, 14))
            commandReg = Bytes.r16(r, 16); dataReg = Bytes.r16(r, 18)
            vendor = Bytes.r16(r, 20); product = Bytes.r16(r, 22)
            ok = layoutBytes > 0 && layoutBytes <= 8192 && inputBytes > 2 && inputBytes <= 4096
        }
        guard ok else { return nil }
    }

    mutating func read(_ reg: UInt16, _ out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var c = reg.littleEndian
        let a = address
        return withUnsafeBytes(of: &c) { bus.transfer(address: a, write: $0, read: out) }
    }

    mutating func command(_ op: UInt8, _ arg: UInt8 = 0) -> DriverStatus {
        var c = (UInt32(commandReg) | UInt32(arg) << 16 | UInt32(op) << 24).littleEndian
        let a = address
        return withUnsafeBytes(of: &c) { bus.transfer(address: a, write: $0, read: Bytes.emptyMutable) }
    }

    public mutating func setPower(_ on: Bool) -> DriverStatus {
        let s = command(8, on ? 0 : 1)
        if on { clock.delay(microseconds: powerOnMicroseconds) }
        return s
    }

    /// Powers up and resets. The device confirms with an empty report.
    public mutating func start(_ scratch: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard scratch.count >= inputBytes else { return .invalidArgument }
        var s = setPower(true)
        if s == .success { s = command(1) }
        guard s == .success else { return s }
        var me = self, c = clock
        let n = inputBytes
        let ok = c.wait(microseconds: 1_000_000) { me.receive(into: Bytes.part(scratch, 0, n)) == 0 }
        self = me; clock = c
        return ok ? .success : .timedOut
    }

    public mutating func readLayout(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard out.count >= layoutBytes else { return nil }
        return read(layoutReg, Bytes.part(out, 0, layoutBytes)) == .success ? layoutBytes : nil
    }

    /// The report begins at offset 2 of `out`.
    public mutating func receive(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard out.count >= inputBytes,
              bus.transfer(address: address, write: Bytes.empty, read: Bytes.part(out, 0, inputBytes)) == .success else { return nil }
        let n = Int(Bytes.r16(Bytes.frozen(out), 0))
        if n == 0 { return 0 }
        return n > 2 && n <= inputBytes ? n - 2 : nil
    }

    public mutating func setFeature(_ id: UInt8, _ data: UnsafeRawBufferPointer) -> DriverStatus {
        guard data.count > 0, data.count <= 200 else { return .invalidArgument }
        return withUnsafeTemporaryAllocation(byteCount: 216, alignment: 1) { b -> DriverStatus in
            var w = ByteWriter(b)
            w.u16(commandReg); w.u8(0x30 | min(id, 15)); w.u8(3)
            if id >= 15 { w.u8(id) }
            w.u16(dataReg); w.u16(UInt16(data.count + (id != 0 ? 3 : 2)))
            if id != 0 { w.u8(id) }
            w.raw(data)
            return bus.transfer(address: address, write: w.written, read: Bytes.emptyMutable)
        }
    }

    public mutating func output(_ report: UnsafeRawBufferPointer) -> DriverStatus {
        guard report.count > 0, report.count + 2 <= outputBytes, report.count <= 250 else { return .invalidArgument }
        return withUnsafeTemporaryAllocation(byteCount: 256, alignment: 1) { b -> DriverStatus in
            var w = ByteWriter(b)
            w.u16(outputReg); w.u16(UInt16(report.count + 2)); w.raw(report)
            return bus.transfer(address: address, write: w.written, read: Bytes.emptyMutable)
        }
    }

    /// Reads a feature report's payload into `out` and returns its length.
    public mutating func getFeature(_ id: UInt8, into out: UnsafeMutableRawBufferPointer) -> Int? {
        let head = id != 0 ? 3 : 2, n = out.count
        guard n > 0, n <= 1024 else { return nil }
        return StackScratch.bytes(n + 16) { b -> Int? in
            var w = ByteWriter(Bytes.part(b, 0, 8))
            w.u16(commandReg); w.u8(0x30 | min(id, 15)); w.u8(2)
            if id >= 15 { w.u8(id) }
            w.u16(dataReg)
            let reply = Bytes.part(b, 8, n + head)
            guard bus.transfer(address: address, write: w.written, read: reply) == .success else { return nil }
            let r = Bytes.frozen(reply), total = min(Int(Bytes.r16(r, 0)), n + head)
            guard total > head, id == 0 || r[2] == id else { return nil }
            Bytes.copy(Bytes.part(r, head, total - head), into: out)
            return total - head
        }
    }

    /// Switches a precision touchpad from mouse emulation to multitouch.
    public mutating func enableMultitouch(_ l: HIDLayout) -> DriverStatus {
        guard let i = l.find(0xd_0052, .feature) else { return .unsupported }
        let f = l.fields[i]
        let n = l.bytes(f.report, .feature)
        guard n <= 200 else { return .unsupported }
        return withUnsafeTemporaryAllocation(byteCount: 200, alignment: 1) { b -> DriverStatus in
            Bytes.wipe(b)
            _ = f.store(3, b)
            return setFeature(f.report, Bytes.frozen(b, n))
        }
    }
}

/// A debounced switch on a GPIO line.
public struct GPIOSwitch<G: GPIOController> {
    public var gpio: G
    public let line: UInt32
    public let activeLow: Bool
    public let settle: UInt64
    public private(set) var active: Bool
    var candidate: Bool
    var since: UInt64 = 0

    public init?(gpio: G, line: UInt32, activeLow: Bool, settle: UInt64) {
        var g = gpio
        guard let v = g.read(line: line) else { return nil }
        self.gpio = g; self.line = line; self.activeLow = activeLow; self.settle = settle
        active = v != activeLow; candidate = active
    }

    /// Returns the new state once it has held for `settle` ticks.
    public mutating func poll(now: UInt64) -> Bool? {
        guard let v = gpio.read(line: line) else { return nil }
        let a = v != activeLow
        if a != candidate { candidate = a; since = now }
        guard a != active, now &- since >= settle else { return nil }
        active = a
        return a
    }
}
