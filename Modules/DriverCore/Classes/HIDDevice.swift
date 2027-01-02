public enum HIDStep: UInt8 { case idle, power, descriptor, wake, reset, layout, mode, running, asleep }

/// A keyboard, touchpad or touchscreen on HID over I2C. The interrupt line
/// is watched by level; call `poll()` or just `next()` regularly.
public struct HIDDevice<Bus: I2CController, G: GPIOController, P: DeviceResources, C: DriverClock>: InputSource {
    /// Arena bytes one device needs.
    public static var memoryBytes: Int { 40 * 1024 }

    var bus: Bus
    public var gpio: G
    public var resources: P
    public var clock: C
    public let address: UInt16, descriptor: UInt16, line: UInt32
    public let activeLow: Bool
    public var powerOnMilliseconds: UInt32
    /// Set when the device has a `reset-gpios` line.
    public var hasResetPin = false
    public var resetMilliseconds: UInt32 = 0
    public var wakes = false
    /// Silence after which held contacts are lifted; zero waits forever.
    public var liftAfterMilliseconds: UInt32 = 500
    let hint: InputKind

    public private(set) var hid: HIDOverI2C<Bus, C>?
    var decoder: HIDDecoder?
    let layoutStore: UnsafeMutableRawBufferPointer, buffer: UnsafeMutableRawBufferPointer, scratch: UnsafeMutableRawBufferPointer
    var arena: StorageArena
    public private(set) var step = HIDStep.idle
    public private(set) var status = DriverStatus.success
    /// Whether the device acknowledged reset with an empty report.
    public private(set) var resetConfirmed = false
    public private(set) var multitouch = false
    public private(set) var maximumContacts = 0
    /// The surface itself is the button.
    public private(set) var clickpad = true
    public private(set) var reports: UInt32 = 0, errors: UInt32 = 0, resets: UInt32 = 0
    var failures = 0
    var lastTouch: UInt64 = 0

    public init?(bus: Bus, gpio: G, resources: P, clock: C, arena outer: inout StorageArena, address: UInt16, descriptor: UInt16,
                 line: UInt32, activeLow: Bool = true, powerOnMilliseconds: UInt32 = 0, kind: InputKind = .unknown) {
        guard address < 128, line < gpio.lineCount else { return nil }
        layoutStore = outer.bytes(8192); buffer = outer.bytes(4096); scratch = outer.bytes(1024)
        arena = StorageArena(outer.bytes(HIDDevice.memoryBytes - 13 * 1024 - 64))
        guard !outer.exhausted else { return nil }
        self.bus = bus; self.gpio = gpio; self.resources = resources; self.clock = clock
        self.address = address; self.descriptor = descriptor; self.line = line; self.activeLow = activeLow
        self.powerOnMilliseconds = powerOnMilliseconds; hint = kind
    }

    public init?(_ m: MachineInput, bus: Bus, gpio: G, resources: P, clock: C, arena: inout StorageArena) {
        guard m.interrupt.domain == .secondary else { return nil }
        let t = m.interrupt.trigger
        self.init(bus: bus, gpio: gpio, resources: resources, clock: clock, arena: &arena, address: m.i2c.address,
                  descriptor: m.descriptor, line: m.interrupt.number, activeLow: t != .levelHigh && t != .edgeRising,
                  powerOnMilliseconds: m.powerOnMilliseconds, kind: m.kind)
        wakes = m.wakes
    }

    public var layout: HIDLayout? { decoder?.layout }
    public var surface: HIDSurface { decoder?.layout.surface ?? HIDSurface() }
    public var kind: InputKind {
        let k = decoder?.layout.kind ?? .unknown
        return k == .unknown ? hint : k
    }

    var model: UInt32 { UInt32(hid?.vendor ?? 0) << 16 | UInt32(hid?.product ?? 0) }

    /// Devices that never raise the line after a reset.
    var quietReset: Bool {
        switch model {
        case 0x048d_83db, 0x0911_5288, 0x103c_184f, 0x2386_3118, 0x0488_d0c1, 0x36b6_c001: return true
        default: return false
        }
    }

    mutating func fail(_ s: DriverStatus) -> DriverStatus { status = s; return s }

    /// Absent optional resources are not an error.
    func optional(_ s: DriverStatus) -> DriverStatus { s == .unsupported ? .success : s }

    mutating func wait(milliseconds: UInt32) {
        if milliseconds > 0 { clock.delay(microseconds: UInt64(min(milliseconds, 5000)) * 1000) }
    }

    mutating func supply() -> DriverStatus {
        step = .power
        var s = optional(resources.selectPins("default"))
        if s == .success && hasResetPin { s = resources.setPin("reset", active: true) }
        if s == .success { s = optional(resources.setSupply("vdd", on: true)) }
        guard s == .success else { return s }
        s = optional(resources.setSupply("vddl", on: true))
        guard s == .success else { _ = resources.setSupply("vdd", on: false); return s }
        wait(milliseconds: powerOnMilliseconds)
        guard hasResetPin else { return .success }
        s = resources.setPin("reset", active: false)
        if s == .success { wait(milliseconds: resetMilliseconds) } else { cut() }
        return s
    }

    mutating func cut() {
        if hasResetPin { _ = resources.setPin("reset", active: true) }
        _ = resources.setSupply("vddl", on: false)
        _ = resources.setSupply("vdd", on: false)
    }

    /// True while the device asks for attention.
    public mutating func asserted() -> Bool { gpio.read(line: line).map { $0 != activeLow } ?? false }

    mutating func wake() -> DriverStatus {
        var s = hid!.command(8)
        if s != .success { clock.delay(microseconds: 500); s = hid!.command(8) }
        if s == .success { clock.delay(microseconds: 60_000) }
        return s
    }

    mutating func reset() -> DriverStatus {
        step = .wake
        var s = wake()
        guard s == .success else { return s }
        step = .reset
        s = hid!.command(1)
        guard s == .success else { _ = hid!.setPower(false); return s }
        resetConfirmed = false
        if quietReset { clock.delay(microseconds: 100_000) }
        else {
            var me = self, c = clock
            resetConfirmed = c.wait(microseconds: 1_000_000) { me.asserted() && me.hid!.receive(into: me.buffer) == 0 }
            gpio = me.gpio; hid = me.hid; clock = c
        }
        // Some devices fall back asleep after reset.
        return hid!.vendor == 0x04f3 ? .success : wake()
    }

    public mutating func start() -> DriverStatus {
        guard step != .running else { return .success }
        if step == .asleep { return resume() }
        status = .success
        var s = supply()
        guard s == .success else { return fail(s) }
        s = bringUp()
        if s != .success { cut(); return fail(s) }
        return .success
    }

    mutating func bringUp() -> DriverStatus {
        step = .descriptor
        hid = HIDOverI2C(bus: bus, clock: clock, address: address, descriptor: descriptor)
        if hid == nil {
            clock.delay(microseconds: 1000)
            hid = HIDOverI2C(bus: bus, clock: clock, address: address, descriptor: descriptor)
        }
        guard hid != nil else { return .fault }
        var s = reset(), tries = 0
        while s != .success && tries < 2 { clock.delay(microseconds: 200_000); s = reset(); tries += 1 }
        guard s == .success else { return s }
        step = .layout
        guard let n = hid!.readLayout(into: layoutStore) else { return .fault }
        decoder = nil
        var a = arena
        guard let l = HIDLayout(Bytes.frozen(layoutStore, n), arena: &a) else { return a.exhausted ? .exhausted : .fault }
        guard let d = HIDDecoder(layout: l, arena: &a, reportBytes: max(hid!.inputBytes - 2, 1)) else { return .exhausted }
        decoder = d
        configure()
        if hid!.vendor == 0x6243 { _ = wake() }
        failures = 0
        step = .running
        return .success
    }

    mutating func feature(_ l: HIDLayout, _ usage: UInt32) -> Int32? {
        guard let i = l.find(usage, .feature) else { return nil }
        let f = l.fields[i], n = l.bytes(f.report, .feature)
        guard n > 0, n <= scratch.count else { return nil }
        Bytes.zero(Bytes.part(scratch, 0, n))
        guard let got = hid!.getFeature(f.report, into: Bytes.part(scratch, 0, n)) else { return nil }
        return f.value(Bytes.frozen(scratch, got))
    }

    /// Writes every mode setting that shares a feature report with `usage`.
    mutating func modes(_ l: HIDLayout, _ usage: UInt32, on: Bool) -> DriverStatus {
        guard let i = l.find(usage, .feature) else { return .unsupported }
        let id = l.fields[i].report, n = l.bytes(id, .feature)
        guard n > 0, n <= 200 else { return .unsupported }
        let b = Bytes.part(scratch, 0, n)
        Bytes.zero(b)
        var k = 0
        while k < l.fields.count {
            let f = l.fields[k]
            k += 1
            guard f.kind == .feature, f.report == id else { continue }
            switch f.usage {
            case 0xd_0052: _ = f.store(l.kind == .touchscreen ? 2 : 3, b)
            case 0xd_0057, 0xd_0058: _ = f.store(on ? 1 : 0, b)
            case 0xd_0060: _ = f.store(on ? 0 : 1, b)
            default: break
            }
        }
        return hid!.setFeature(id, Bytes.frozen(b))
    }

    mutating func applyModes(_ l: HIDLayout, on: Bool) -> DriverStatus {
        let s = modes(l, 0xd_0052, on: on)
        var done = [4 of UInt64](repeating: 0)
        if let k = l.find(0xd_0052, .feature) { let id = Int(l.fields[k].report); done[id / 64] |= 1 << UInt64(id % 64) }
        var k = 0
        while k < l.fields.count {
            let f = l.fields[k], id = Int(f.report), m = UInt64(1) << UInt64(id % 64)
            k += 1
            guard f.kind == .feature, f.usage == 0xd_0057 || f.usage == 0xd_0058 || f.usage == 0xd_0060, done[id / 64] & m == 0 else { continue }
            done[id / 64] |= m
            _ = modes(l, f.usage, on: on)
        }
        return s
    }

    mutating func configure() {
        step = .mode
        multitouch = false
        guard let l = decoder?.layout, l.kind == .touchpad || l.kind == .touchscreen else { return }
        maximumContacts = Int(feature(l, 0xd_0055) ?? 0)
        if let t = feature(l, 0xd_0059) { clickpad = t != 1 }
        // Some pads stay in mouse mode until their certification blob is read.
        _ = feature(l, 0xff00_00c5)
        let s = applyModes(l, on: true)
        multitouch = s == .success || (s == .unsupported && l.find(0xd_0042) != nil)
        // A pad that refuses the switch still works as a mouse.
        if s != .success && s != .unsupported { status = s }
    }

    /// Reads one waiting report. Returns false when none was decoded.
    @discardableResult
    public mutating func service() -> Bool {
        guard step == .running else { return false }
        let room = hid!.inputBytes
        let s = hid!.bus.transfer(address: address, write: Bytes.empty, read: Bytes.part(buffer, 0, room))
        guard s == .success else { status = s; errors &+= 1; failures += 1; return false }
        let raw = Int(Bytes.r16(Bytes.frozen(buffer), 0)), n = raw - 2
        // Nothing to report.
        if raw == 0xffff || raw == 2 { return false }
        guard raw == 0 || (raw > 2 && raw <= room) else { errors &+= 1; failures += 1; return false }
        failures = 0
        if raw == 0 {
            // The device reset itself and lost its mode.
            resets &+= 1
            decoder!.releaseAll()
            if hid!.vendor != 0x04f3 { _ = wake() }
            configure()
            step = .running
            return true
        }
        reports &+= 1
        let ok = decoder!.feed(Bytes.part(Bytes.frozen(buffer), 2, n))
        if decoder!.touching { lastTouch = clock.now() }
        return ok
    }

    /// Drains up to `limit` reports while the line is asserted.
    @discardableResult
    public mutating func poll(limit: Int = 8) -> Int {
        guard step == .running else { return 0 }
        var n = 0
        while n < limit && decoder!.pending < 64 && asserted() {
            if !service() { break }
            n += 1
        }
        // A surface that goes quiet with fingers down lost its last frame.
        if n == 0 && liftAfterMilliseconds > 0 && decoder!.touching
            && clock.now() &- lastTouch > clock.ticksPerSecond / 1000 * UInt64(liftAfterMilliseconds) { decoder!.releaseAll() }
        return n
    }

    public mutating func next() -> InputSignal? {
        guard decoder != nil else { return nil }
        if let s = decoder!.next() { return s }
        poll(limit: 4)
        return decoder!.next()
    }

    /// Consecutive malformed or failed reads.
    public var stalled: Bool { failures >= 16 }

    /// Lights keyboard indicators: bit 0 num lock, 1 caps lock, 2 scroll lock.
    public mutating func setIndicators(_ bits: UInt8) -> DriverStatus {
        guard step == .running, let l = decoder?.layout else { return .notReady }
        guard let i = l.find(0x8_0002, .output) ?? l.find(0x8_0001, .output) else { return .unsupported }
        let id = l.fields[i].report, n = l.bytes(id, .output), head = id != 0 ? 1 : 0
        guard n > 0, n < 64 else { return .unsupported }
        Bytes.zero(Bytes.part(scratch, 0, n + head))
        scratch[0] = id
        let b = Bytes.part(scratch, head, n)
        var k = 0
        while k < 5 {
            if let j = l.find(0x8_0001 + UInt32(k), .output), l.fields[j].report == id { _ = l.fields[j].store(Int32(bits >> UInt8(k)) & 1, b) }
            k += 1
        }
        return hid!.output(Bytes.frozen(scratch, n + head))
    }

    public mutating func suspend() -> DriverStatus {
        guard step == .running, let l = decoder?.layout else { return .notReady }
        decoder!.releaseAll()
        if multitouch { _ = applyModes(l, on: wakes) }
        let s = model == 0x0488_1063 ? .success : hid!.setPower(false)
        if !wakes { cut() }
        step = .asleep
        return s
    }

    public mutating func resume() -> DriverStatus {
        guard step == .asleep, let l = decoder?.layout else { return .notReady }
        var s = wakes ? .success : supply()
        guard s == .success else { step = .asleep; return fail(s) }
        if model == 0x27c6_0d42 { wait(milliseconds: 1500) }
        step = .wake
        let hard = !wakes || hid!.vendor == 0x044e || model == 0x06cb_7a13 || model == 0x06cb_ce17
        s = hard ? reset() : wake()
        guard s == .success else { step = .asleep; return fail(s) }
        if multitouch { _ = applyModes(l, on: true) }
        failures = 0
        step = .running
        return .success
    }

    public mutating func stop() {
        guard step == .running || step == .asleep else { return }
        decoder?.releaseAll()
        if step == .running || wakes { _ = hid?.setPower(false); cut() }
        step = .idle
    }
}
