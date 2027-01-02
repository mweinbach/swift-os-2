/// Codes carried by `EmbeddedControllerEvent.hotKey`.
public enum EmbeddedControllerKey: UInt16 {
    case functionLock = 0x0f, microphoneMute = 0x18, airplane = 0x19

    /// The HID usage that means the same, for `InputKeyboard`.
    public var usage: UInt32? {
        switch self {
        case .functionLock: return nil
        case .microphoneMute: return 0xb_002f
        case .airplane: return 0x1_00c6
        }
    }
}

public enum EmbeddedControllerSensor: UInt8 { case chargerA, processorSupply, rail5V, ambient, chargerB, sixth }

/// The Compal embedded controller of the Yoga Slim 7x Gen 11
/// (`lenovo,yoga-slim7x-gen11-ec`). Its interrupt line pulses when events
/// wait; each `nextEvent()` costs one 2 ms exchange.
public struct EmbeddedControllerYoga<Bus: I2CController, C: DriverClock>: EmbeddedControllerDriver {
    public var bus: Bus
    public var clock: C
    public let address: UInt16
    /// One bit per sensor that answered at start.
    public private(set) var sensors: UInt8 = 0
    public private(set) var ready = false
    public private(set) var status = DriverStatus.notReady
    public private(set) var lastCommand: UInt8 = 0
    var drained = 0
    var saved: UInt8?

    public init(bus: Bus, clock: C, address: UInt16 = 0x70) { self.bus = bus; self.clock = clock; self.address = address }

    /// Returns the first byte of the reply.
    mutating func command(_ c: UInt8, _ a: UInt8 = 0, _ b: UInt8 = 0) -> UInt8? {
        lastCommand = c
        var q = (UInt8(2), c, a, b, UInt8(0), UInt8(0), UInt8(0), UInt8(0))
        let at = address
        status = withUnsafeBytes(of: &q) { bus.transfer(address: at, write: $0, read: Bytes.emptyMutable) }
        guard status == .success else { return nil }
        clock.delay(microseconds: 2500)
        var one: UInt8 = 1, r: UInt64 = 0
        status = withUnsafeBytes(of: &one) { w in
            withUnsafeMutableBytes(of: &r) { bus.transfer(address: at, write: w, read: Bytes.part($0, 0, 6)) }
        }
        return status == .success ? UInt8(truncatingIfNeeded: UInt64(littleEndian: r)) : nil
    }

    mutating func read(_ a: UInt8) -> UInt8? { command(0xb0, a) }

    mutating func update(_ a: UInt8, mask: UInt8, _ v: UInt8) -> DriverStatus {
        guard ready else { return .notReady }
        guard let old = read(a) else { return status }
        _ = command(0xb1, a, (old & ~mask) | (v & mask))
        return status
    }

    public mutating func start() -> DriverStatus {
        ready = false; sensors = 0; drained = 0
        var i: UInt8 = 0
        while i < 6 {
            guard let t = read(0x12 + i) else { return status }
            if t > 0 && t <= 120 { sensors |= 1 << i }
            i += 1
        }
        guard sensors != 0 else { status = .fault; return .fault }
        // Events from before start are stale.
        var n = 0
        while n < 64, let e = command(0x84), e != 0 { n += 1 }
        ready = true; status = .success
        return .success
    }

    /// The Fn+Esc event has already toggled function lock when reported.
    public mutating func nextEvent() -> EmbeddedControllerEvent {
        guard ready else { return .none }
        guard drained < 64, let e = command(0x84), e != 0 else { drained = 0; return .none }
        drained += 1
        guard let k = EmbeddedControllerKey(rawValue: UInt16(e)) else { return .unknown(UInt32(e)) }
        if k == .functionLock, let v = read(0x1c) { _ = command(0xb1, 0x1c, v & 0x80 != 0 ? v & ~0xa0 : v | 0xa0) }
        return .hotKey(k.rawValue)
    }

    public func has(_ s: EmbeddedControllerSensor) -> Bool { sensors & (1 << s.rawValue) != 0 }

    /// Degrees Celsius.
    public mutating func temperature(_ s: EmbeddedControllerSensor) -> Int? {
        guard ready, has(s), let t = read(0x12 + s.rawValue), t > 0, t <= 120 else { return nil }
        return Int(t)
    }

    public mutating func fanRPM() -> Int? {
        guard ready, let v = command(0x46, 0x81) else { return nil }
        return Int(v) * 100
    }

    /// The backlight has three steps: off, low and high.
    public mutating func setKeyboardBacklight(percent: UInt8) -> DriverStatus {
        guard percent <= 100 else { return .invalidArgument }
        return update(0x03, mask: 3, percent == 0 ? 0 : percent <= 50 ? 1 : 2)
    }

    public mutating func keyboardBacklight() -> UInt8? {
        guard ready, let v = read(0x03) else { return nil }
        return min(v & 3, 2) * 50
    }

    public mutating func setMicrophoneLight(_ on: Bool) -> DriverStatus { update(0x03, mask: 0x40, on ? 0x40 : 0) }

    /// With lock on, the top row sends F1 to F12 without Fn.
    public mutating func functionLock() -> Bool? {
        guard ready, let v = read(0x1c) else { return nil }
        return v & 0x80 == 0
    }

    public mutating func setFunctionLock(_ on: Bool) -> DriverStatus { update(0x1c, mask: 0xa0, on ? 0 : 0xa0) }

    public mutating func suspend() -> DriverStatus {
        guard ready else { return .notReady }
        guard saved == nil else { return .success }
        guard let v = read(0x03) else { return status }
        if command(0xb1, 0x03, v & ~3) != nil { saved = v & 3 }
        return status
    }

    public mutating func resume() -> DriverStatus {
        guard let v = saved else { return .success }
        let s = update(0x03, mask: 3, v)
        if s == .success { saved = nil }
        return s
    }
}
