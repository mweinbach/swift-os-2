/// Battery and USB-C services hosted by a coprocessor, multiplexed on one
/// GLINK channel.
public struct PMICGlink<Channel: MessageChannel, Clock: DriverClock>: BatteryDriver, PowerSupplyDriver, UCSITransport {
    public static func channelName(onSystemController: Bool) -> StaticString {
        onSystemController ? "PMIC_RTR_SOCCP_APPS" : "PMIC_RTR_ADSP_APPS"
    }
    static var battery: UInt32 { 32778 }
    static var usbc: UInt32 { 32779 }

    public var channel: Channel
    public var clock: Clock
    let buffer: UnsafeMutableRawBufferPointer
    public var timeoutMicroseconds: UInt64 = 1_000_000
    public private(set) var batteryChanged = false
    public private(set) var portsChanged = false
    var cached: BatteryInfo?

    public init?(channel: Channel, clock: Clock, scratch: UnsafeMutableRawBufferPointer) {
        guard scratch.count >= 1024 else { return nil }
        self.channel = channel; self.clock = clock; buffer = scratch
    }

    private mutating func note(_ m: UnsafeRawBufferPointer) {
        let owner = Bytes.r32(m, 0), op = Bytes.r32(m, 8)
        if owner == Self.battery && op == 7 {
            batteryChanged = true
            if Bytes.r32(m, 12) == 0x81 { cached = nil }
        }
        if owner == Self.usbc && op == 0x13 { portsChanged = true }
    }

    public mutating func poll() {
        var n = 0
        while n < 16, let len = channel.receive(into: buffer) { note(Bytes.frozen(buffer, len)); n += 1 }
    }

    private mutating func call(_ owner: UInt32, _ op: UInt32, body: Int, type: UInt32 = 1) -> UnsafeRawBufferPointer? {
        Bytes.w32(owner, buffer, 0); Bytes.w32(type, buffer, 4); Bytes.w32(op, buffer, 8)
        var changed = false, stale = false, ports = false
        let n = channel.transact(Bytes.frozen(buffer, 12 + body), into: buffer, clock: &clock,
                                 microseconds: timeoutMicroseconds, other: { m in
            let o = Bytes.r32(m, 0), c = Bytes.r32(m, 8)
            if o == 32778 && c == 7 { changed = true; if Bytes.r32(m, 12) == 0x81 { stale = true } }
            if o == 32779 && c == 0x13 { ports = true }
        }, accept: { $0.count >= 12 && Bytes.r32($0, 0) == owner && Bytes.r32($0, 8) == op })
        if changed { batteryChanged = true }
        if stale { cached = nil }
        if ports { portsChanged = true }
        return n.map { Bytes.rest(Bytes.frozen(buffer, $0), from: 12) }
    }

    private mutating func query(_ op: UInt32) -> UnsafeRawBufferPointer? {
        Bytes.w32(0, buffer, 12)
        return call(Self.battery, op, body: 4)
    }

    public mutating func enableNotifications() -> Bool {
        Bytes.wipe(Bytes.part(buffer, 12, 16))
        return call(Self.battery, 4, body: 16, type: 2) != nil
    }

    public mutating func info() -> BatteryInfo? {
        if let cached { return cached }
        guard let b = query(9), b.count >= 68 else { return nil }
        var i = BatteryInfo()
        i.inMilliampHours = Bytes.r32(b, 0) == 1
        i.designCapacity = Bytes.r32(b, 4)
        i.fullCapacity = Bytes.r32(b, 8)
        i.designMillivolts = Bytes.r32(b, 16)
        i.cycles = Bytes.r32(b, 28)
        if i.fullCapacity > 0 { cached = i }
        return i
    }

    public mutating func reading() -> BatteryReading? {
        guard let b = query(1), b.count >= 28 else { return nil }
        batteryChanged = false
        var r = BatteryReading()
        let state = Bytes.r32(b, 0), power = Bytes.r32(b, 16)
        r.remaining = Bytes.r32(b, 4)
        r.rate = UInt32(Int32(bitPattern: Bytes.r32(b, 8)).magnitude)
        r.millivolts = Bytes.r32(b, 12)
        r.discharging = state & 1 != 0
        r.charging = !r.discharging && state & 2 != 0
        r.critical = state & 4 != 0
        r.external = power & 1 != 0
        r.milliC = max(min(Int32(bitPattern: Bytes.r32(b, 24)), 100_000), -100_000) * 10
        return r
    }

    public mutating func status() -> PowerSupplyStatus? {
        guard let i = info(), let r = reading() else { return nil }
        return r.status(i)
    }

    public mutating func setChargeLimit(percent: UInt8) -> DriverStatus {
        guard percent >= 55, percent <= 100 else { return .invalidArgument }
        Bytes.w32(1, buffer, 12); Bytes.w32(UInt32(percent), buffer, 16); Bytes.w32(5, buffer, 20)
        return call(Self.battery, 0x48, body: 12) != nil ? .success : .timedOut
    }

    public mutating func read(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard let b = call(Self.usbc, 0x11, body: 0), b.count >= 52 else { return nil }
        let n = b.count >= 532 ? 528 : 48
        guard Bytes.r32(b, n) == 0, Bytes.copy(Bytes.part(b, 0, n), into: out) else { return nil }
        portsChanged = false
        return n
    }

    public mutating func write(_ mailbox: UnsafeRawBufferPointer) -> DriverStatus {
        guard mailbox.count == 48 || mailbox.count == 528 else { return .invalidArgument }
        Bytes.copy(mailbox, into: buffer, at: 12)
        Bytes.w32(0, buffer, 12 + mailbox.count)
        guard let b = call(Self.usbc, 0x12, body: mailbox.count + 4) else { return .timedOut }
        return b.count >= 4 && Bytes.r32(b, 0) == 0 ? .success : .fault
    }
}

/// Text mailbox to the always-on processor.
public struct AOSSMailbox<Regs: RegisterAccess, Bell: MailboxController, Clock: DriverClock> {
    public var regs: Regs
    public var bell: Bell
    public var clock: Clock
    let bellChannel: UInt32
    let offset: UInt64

    public init?(regs: Regs, bell: Bell, bellChannel: UInt32, clock: Clock) {
        var r = regs
        guard r.apertureByteCount >= 0x40, r.read32(0) == 0x4d41_494c, r.read32(4) == 1 else { return nil }
        offset = UInt64(r.read32(0x38))
        guard r.read32(0x34) >= 68, offset >= 0x3c, offset & 3 == 0, offset + 68 <= r.apertureByteCount else { return nil }
        self.regs = r; self.bell = bell; self.bellChannel = bellChannel; self.clock = clock
    }

    private mutating func kick(_ o: UInt64, _ want: UInt32) -> Bool {
        _ = bell.send(channel: bellChannel, message: 0)
        var r = regs
        let ok = clock.wait(microseconds: 1_000_000) { r.read32(o) == want }
        regs = r
        return ok
    }

    public mutating func open() -> DriverStatus {
        let up: UInt32 = 0xffff
        regs.write32(regs.read32(0x0c), 0x10)
        regs.write32(up, 0x24)
        guard kick(0x28, up) else { close(); return .timedOut }
        regs.write32(up, 0x2c)
        guard kick(0x14, up) else { close(); return .timedOut }
        regs.write32(up, 0x18)
        guard kick(0x30, up) else { close(); return .timedOut }
        return .success
    }

    public mutating func close() {
        regs.write32(0xffff_0000, 0x2c)
        regs.write32(0xffff_0000, 0x24)
        _ = bell.send(channel: bellChannel, message: 0)
    }

    public mutating func send(_ text: UnsafeRawBufferPointer) -> DriverStatus {
        guard text.count > 0, text.count < 64 else { return .invalidArgument }
        var i = 0
        while i < 64 {
            var w: UInt32 = 0
            var k = 0
            while k < 4 { w |= UInt32(Bytes.r8(text, i + k)) << UInt32(k * 8); k += 1 }
            regs.write32(w, offset + 4 + UInt64(i))
            i += 4
        }
        regs.write32(64, offset)
        guard kick(offset, 0) else { regs.write32(0, offset); return .timedOut }
        return .success
    }

    public mutating func send(_ text: StaticString) -> DriverStatus { send(Bytes.view(text)) }
}
