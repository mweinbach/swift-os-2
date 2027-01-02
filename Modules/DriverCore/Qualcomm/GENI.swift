public enum GENIProtocol: UInt8 { case spi = 1, uart = 2, i2c = 3, i3c = 4 }

/// Why the last I2C transfer failed.
public enum GENII2CFault: UInt8 { case none, addressNACK, dataNACK, busError, arbitrationLost, command, short, timeout }

/// Shared setup for a Qualcomm GENI serial engine. Clocks and pins must
/// already be on.
public enum GENI {
    public static func version<R: RegisterAccess>(wrapper: inout R) -> UInt32 { wrapper.read32(4) }
    /// 0xff means the boot firmware left the engine empty.
    public static func loaded<R: RegisterAccess>(_ r: inout R) -> UInt8 { UInt8(truncatingIfNeeded: r.read32(0x68) >> 8) }
    /// Such engines are reachable only through GPI DMA.
    public static func fifoDisabled<R: RegisterAccess>(_ r: inout R) -> Bool { r.read32(0x64) & 1 != 0 }

    static func depth<R: RegisterAccess>(_ r: inout R, _ version: UInt32, _ reg: UInt64) -> UInt32 {
        (r.read32(reg) >> 16) & (version >= 0x300a_0000 ? 0xff : 0x3f)
    }

    /// Turns on the wrapper and engine clocks and routes the pins.
    public static func powerOn<W: DeviceResources, E: DeviceResources>(wrapper: inout W, engine: inout E) -> DriverStatus {
        var s = wrapper.setClocks("m-ahb s-ahb", on: true)
        if s == .success { s = engine.setClock("se", on: true) }
        guard s == .success else { return s }
        s = engine.selectPins("default")
        return s == .unsupported ? .success : s
    }

    public static func firmware(_ image: UnsafeRawBufferPointer, _ p: GENIProtocol) -> UnsafeRawBufferPointer? {
        guard let elf = FirmwareELF(image) else { return nil }
        var i = 0
        while i < elf.segmentCount {
            let s = elf.segment(i)
            i += 1
            let access = (s.flags >> 21) & 7
            guard s.isLoadable, s.flags & 0x10_0000 == 0, access != 3, access != 4,
                  let b = elf.contents(s), b.count >= 28, Bytes.r32(b, 0) == 0x5746_4553, Bytes.r32(b, 4) == 1,
                  Bytes.r16(b, 12) == UInt16(p.rawValue) else { continue }
            let words = Bytes.alignUp(Int(Bytes.r16(b, 18)), 2), n = Int(Bytes.r16(b, 22))
            guard Bytes.fits(b.count, at: Int(Bytes.r16(b, 20)), length: words * 4),
                  Bytes.fits(b.count, at: Int(Bytes.r16(b, 24)), length: n),
                  Bytes.fits(b.count, at: Int(Bytes.r16(b, 26)), length: n * 4) else { continue }
            return b
        }
        return nil
    }

    /// Loads protocol firmware into an engine the boot firmware left empty.
    /// With `gpi` the engine is left for GPI DMA with its FIFO off.
    public static func load<R: RegisterAccess, W: RegisterAccess>(_ image: UnsafeRawBufferPointer, _ p: GENIProtocol,
                                                                  into r: inout R, wrapper: inout W, gpi: Bool = false) -> DriverStatus {
        guard r.apertureByteCount >= 0x2010, wrapper.apertureByteCount >= 0x220, !(gpi && p == .uart) else { return .invalidArgument }
        guard let b = firmware(image, p) else { return .unsupported }
        let words = Bytes.alignUp(Int(Bytes.r16(b, 18)), 2), code = Int(Bytes.r16(b, 20))
        let n = Int(Bytes.r16(b, 22)), idx = Int(Bytes.r16(b, 24)), val = Int(Bytes.r16(b, 26))
        let hw = r.read32(0xe2c)
        let fixed = hw & 0x1000 != 0 && hw & (1 << (12 + UInt32(p.rawValue))) != 0
        let rx = depth(&r, version(wrapper: &wrapper), 0xe28)
        guard rx > 2, fixed || (words < Int(hw & 0x7ff) && words < 1020) else { return .exhausted }
        wrapper.modify32(0x120, set: 1); wrapper.modify32(0x118, set: 1); wrapper.modify32(0x21c, set: 1)
        r.write32(0, 0x24)
        r.modify32(0x28, set: 0x300); r.write32(0, 0x2000); r.modify32(0x28, clear: 0x300)
        r.modify32(0xe30, set: 0xf); r.write32(0x7f, 0x28)
        let cfg = UInt32(Bytes.r16(b, 16))
        r.write32(cfg, 0); r.write32(cfg, 4)
        var i = 0
        while i < n { r.write32(Bytes.r32(b, val + i * 4), 0x100 + UInt64(b[idx + i]) * 4); i += 1 }
        r.write32(rx - 2, 0x814)
        r.modify32(0x24, set: 0x7f)
        if gpi { r.modify32(0x258, set: 1); r.write32(0, 0xe1c); r.write32(0xf, 0xe18) }
        else { r.modify32(0x258, clear: 1); r.write32(0xf, 0xe1c); r.write32(0, 0xe18) }
        r.write32(0x33c0_007e, 0x614); r.write32(0x0300_1e36, 0x644)
        r.write32(0xd, 0xc4c); r.write32(0x1d, 0xd4c)
        let rev = UInt32(p.rawValue) << 8 | UInt32(b[14])
        r.write32(rev, 0x1000); r.write32(rev, 0x1004)
        i = 0
        while !fixed && i < words { r.write32(Bytes.r32(b, code + i * 4), 0x1010 + UInt64(i * 4)); i += 1 }
        r.write32(1, 0x20)
        r.modify32(0x28, set: 0x300); r.modify32(0x2000, set: 1); r.modify32(0x28, clear: 0x300)
        r.modify32(0x2004, set: 1)
        if gpi { r.modify32(0x2008, set: 1) } else { r.modify32(0x2008, clear: 1) }
        return loaded(&r) == p.rawValue ? .success : .fault
    }

    static func clearStatus<R: RegisterAccess>(_ r: inout R) {
        r.write32(0xffff_ffff, 0x618); r.write32(0xffff_ffff, 0x648)
        r.write32(0xffff_ffff, 0xc44); r.write32(0xffff_ffff, 0xd44)
    }

    /// Prepares FIFO access and returns the transmit depth in words.
    static func prepare<R: RegisterAccess>(_ r: inout R, _ p: GENIProtocol, _ version: UInt32, msbFirst: Bool) -> UInt32? {
        guard r.apertureByteCount >= 0x1000, loaded(&r) == p.rawValue, !fifoDisabled(&r) else { return nil }
        let d = depth(&r, version, 0xe24), rx = depth(&r, version, 0xe28)
        guard d >= 4 else { return nil }
        r.write32(0, 0xe18)
        clearStatus(&r)
        r.modify32(0x28, set: 0x7f); r.modify32(0xe30, set: 0xf)
        r.write32(0x7f, 0x24); r.write32(1, 0x20)
        r.write32(0xf, 0xe1c); r.modify32(0x258, clear: 1)
        r.write32(0x33c0_007f, 0x614); r.write32(0x0300_3e3e, 0x644)
        r.write32(2, 0x810); r.write32(min((rx >= 4 ? rx : d) - 2, 63), 0x814); r.write32(0, 0x80c)
        let a: UInt32 = msbFirst ? 0x7f8fe : 0x4380e, b: UInt32 = msbFirst ? 0xffefe : 0xc3e0e
        r.write32(a, 0x260); r.write32(b, 0x264); r.write32(a, 0x284); r.write32(b, 0x288); r.write32(0, 0x254)
        return d
    }

    /// Hands the engine to GPI DMA. Its own interrupt line stays off.
    static func prepareGPI<R: RegisterAccess>(_ r: inout R) {
        r.write32(0, 0xe18)
        clearStatus(&r)
        r.write32(0, 0xe1c)
        r.modify32(0x614, clear: 0x4c00_0001)
        r.write32(1, 0x258)
        r.write32(0xf, 0xe18)
    }

    static func awaitStatus<R: RegisterAccess, C: DriverClock>(_ r: inout R, _ c: inout C, _ mask: UInt32, _ us: UInt64) -> Bool {
        var rr = r
        defer { r = rr }
        return c.wait(microseconds: us) { rr.read32(0x610) & mask != 0 }
    }

    /// Ends the running command, gently first so that an I2C bus is released.
    /// False when the engine ignored even an abort.
    @discardableResult
    static func stop<R: RegisterAccess, C: DriverClock>(_ r: inout R, _ c: inout C) -> Bool {
        r.write32(0x30, 0x618)
        r.write32(4, 0x604)
        var ok = awaitStatus(&r, &c, 0x10, 50_000)
        if !ok { r.write32(2, 0x604); ok = awaitStatus(&r, &c, 0x20, 100_000) }
        r.write32(0xffff_ffff, 0x618)
        return ok
    }

    static func drain<R: RegisterAccess>(_ r: inout R) {
        var n = 256
        while n > 0 && r.read32(0x804) & 0x1ff_ffff != 0 { _ = r.read32(0x780); n -= 1 }
    }

    static func word(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
        var v: UInt32 = 0, k = 0
        while k < 4 && o + k < b.count { v |= UInt32(b[o + k]) << UInt32(k * 8); k += 1 }
        return v
    }

    /// Stores up to four bytes and returns the new offset.
    static func unpack(_ v: UInt32, _ b: UnsafeMutableRawBufferPointer, _ o: Int) -> Int {
        var k = 0
        while k < 4 && o + k < b.count { b[o + k] = UInt8(truncatingIfNeeded: v >> UInt32(k * 8)); k += 1 }
        return o + k
    }

    struct I2CTiming {
        var divider: UInt32, high: UInt32, low: UInt32, cycle: UInt32
        init?(_ source: UInt32, _ hertz: UInt32) {
            switch (source, hertz) {
            case (19_200_000, 100_000): (divider, high, low, cycle) = (7, 10, 12, 26)
            case (19_200_000, 400_000): (divider, high, low, cycle) = (2, 5, 11, 22)
            case (19_200_000, 1_000_000): (divider, high, low, cycle) = (1, 2, 8, 18)
            case (32_000_000, 100_000): (divider, high, low, cycle) = (12, 9, 10, 26)
            case (32_000_000, 400_000): (divider, high, low, cycle) = (4, 3, 9, 19)
            case (32_000_000, 1_000_000): (divider, high, low, cycle) = (2, 3, 5, 15)
            default: return nil
            }
        }
        func apply<R: RegisterAccess>(_ r: inout R, slot: UInt8) {
            r.write32(UInt32(slot), 0x7c); r.write32(divider << 4 | 1, 0x48)
            r.write32(high << 20 | low << 10 | cycle, 0x278)
        }
    }

    /// The source rate I2C timing is characterized for.
    public static func i2cSource(_ t: GENIClockTable) -> GENIClockChoice? { t.exact(19_200_000) ?? t.exact(32_000_000) }

    static let i2cErrors: UInt32 = 0x340e

    static func i2cTimeout(_ n: Int, _ hertz: UInt32) -> UInt64 { 300_000 + UInt64(n) * 90_000_000 / UInt64(hertz) }

    /// Classifies engine status bits. `moved` is the byte count so far.
    static func i2cFault(_ st: UInt32, moved: UInt32, reading: Bool) -> GENII2CFault {
        if st & 0x2000 != 0 { return .arbitrationLost }
        if st & 0x400 != 0 { return moved == 0 ? .addressNACK : reading ? .busError : .dataNACK }
        return st & 0x1000 != 0 ? .busError : .command
    }
}

public struct GENII2C<R: RegisterAccess, C: DriverClock>: I2CController {
    var regs: R
    var clock: C
    let depth: UInt32
    let hertz: UInt32
    public private(set) var fault = GENII2CFault.none
    /// Engine status at the last failure.
    public private(set) var lastStatus: UInt32 = 0
    var stuck = false

    /// `slot` selects the rate `sourceHertz` names when the clock has
    /// dynamic selection; see `GENI.i2cSource`.
    public init?(regs: R, clock: C, version: UInt32, sourceHertz: UInt32 = 19_200_000, hertz: UInt32 = 400_000, slot: UInt8 = 0) {
        var r = regs
        guard slot < 8, let t = GENI.I2CTiming(sourceHertz, hertz),
              let d = GENI.prepare(&r, .i2c, version, msbFirst: true) else { return nil }
        r.modify32(0x614, set: 0x3400)
        t.apply(&r, slot: slot)
        self.regs = r; self.clock = clock; depth = d; self.hertz = hertz
    }

    public init?(regs: R, clock: C, version: UInt32, clocks: GENIClockTable, hertz: UInt32 = 400_000) {
        guard let c = GENI.i2cSource(clocks) else { return nil }
        self.init(regs: regs, clock: clock, version: version, sourceHertz: c.sourceHertz, hertz: hertz, slot: c.slot)
    }

    mutating func run(_ op: UInt32, _ param: UInt32, _ out: UnsafeRawBufferPointer, _ into: UnsafeMutableRawBufferPointer) -> DriverStatus {
        if stuck || regs.read32(0x40) & 1 != 0 {
            stuck = !GENI.stop(&regs, &clock)
            if stuck { fault = .command; return .busy }
        }
        var r = regs
        let n = max(out.count, into.count), d = depth
        GENI.drain(&r)
        r.write32(0xffff_ffff, 0x618)
        if op == 1 { r.write32(UInt32(n), 0x26c) }
        if op == 2 { r.write32(UInt32(n), 0x270) }
        r.write32(op << 27 | param, 0x600)
        var o = 0, st: UInt32 = 0
        let errors = GENI.i2cErrors
        let ok = clock.wait(microseconds: GENI.i2cTimeout(n, hertz)) {
            st = r.read32(0x610)
            if st & errors != 0 { return true }
            if op == 1 {
                while o < n && r.read32(0x800) & 0x0fff_ffff < d { r.write32(GENI.word(out, o), 0x700); o += 4 }
            } else if op == 2 {
                var w = r.read32(0x804) & 0x1ff_ffff
                while w > 0 && o < n { o = GENI.unpack(r.read32(0x780), into, o); w -= 1 }
            }
            return st & 1 != 0
        }
        regs = r
        if ok && st & errors == 0 {
            regs.write32(0xffff_ffff, 0x618)
            if o >= n { return .success }
            fault = .short; lastStatus = st
            return .fault
        }
        lastStatus = st
        if ok {
            fault = GENI.i2cFault(st, moved: regs.read32(0x910), reading: op == 2)
            // The engine ends a refused transfer by itself.
            if fault == .addressNACK && GENI.awaitStatus(&regs, &clock, 1, 5_000) {
                regs.write32(0xffff_ffff, 0x618)
                GENI.drain(&regs)
                return .fault
            }
        } else { fault = .timeout }
        stuck = !GENI.stop(&regs, &clock)
        GENI.drain(&regs)
        if !ok { return .timedOut }
        return fault == .arbitrationLost ? .busy : .fault
    }

    public mutating func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard address < 128, write.count < 1 << 20, read.count < 1 << 20 else { return .invalidArgument }
        fault = .none
        let a = UInt32(address) << 9
        if write.count == 0 && read.count == 0 { return run(4, a, write, read) }
        if write.count > 0 {
            let s = run(1, a | (read.count > 0 ? 4 : 0), write, Bytes.emptyMutable)
            if s != .success || read.count == 0 { return s }
        }
        return run(2, a, Bytes.empty, read)
    }
}

/// Polled 8N1 UART. `sourceHertz` is the engine clock the platform set,
/// unless a table of selectable rates was given.
public struct GENIUART<R: RegisterAccess>: SerialPortDriver {
    var regs: R
    public var sourceHertz: UInt32
    public private(set) var slot: UInt8
    public var clocks: GENIClockTable?
    /// Used in place of `clocks` when the generator can be retuned.
    public var tuner: GENIClockTuner?
    public private(set) var baud: UInt32 = 0
    public private(set) var overruns: UInt32 = 0, framingErrors: UInt32 = 0, breaks: UInt32 = 0
    let depth: UInt32
    let sampling: UInt32
    let flow: Bool
    var held: UInt32 = 0
    var left = 0
    // Words up to and including the one that ends a burst, and its fill.
    var burst = 0, tail = 4
    var breaking = false
    var spare = Bytes.emptyMutable
    var spareHead = 0, spareCount = 0

    public init?(regs: R, version: UInt32, sourceHertz: UInt32, flowControl: Bool, slot: UInt8 = 0) {
        var r = regs
        guard slot < 8, let d = GENI.prepare(&r, .uart, version, msbFirst: false) else { return nil }
        r.modify32(0x644, set: 1)
        self.regs = r; self.sourceHertz = sourceHertz; self.slot = slot; flow = flowControl; depth = d
        sampling = version >= 0x2005_0000 ? 16 : 32
    }

    /// Each `configure` picks the best rate in `clocks`.
    public init?(regs: R, version: UInt32, clocks: GENIClockTable, flowControl: Bool) {
        self.init(regs: regs, version: version, sourceHertz: clocks.rate(Int(clocks.current)), flowControl: flowControl)
        self.clocks = clocks
    }

    /// Storage that holds received bytes while a blocking send waits.
    public mutating func buffer(receive storage: UnsafeMutableRawBufferPointer) {
        spare = storage; spareHead = 0; spareCount = 0
    }

    mutating func stopReceive() {
        guard regs.read32(0x40) & 0x1000 != 0 else { return }
        regs.write32(2, 0x634)
        _ = regs.poll32(0x634, mask: 2, equals: 0)
        regs.write32(0xffff_ffff, 0x648); regs.write32(1, 0x20)
    }

    mutating func stopTransmit() {
        guard regs.read32(0x40) & 1 != 0 else { return }
        regs.write32(0x30, 0x618); regs.write32(4, 0x604)
        if regs.poll32(0x610, mask: 0x10, equals: 0x10, attempts: 20_000) == nil {
            regs.write32(2, 0x604)
            _ = regs.poll32(0x610, mask: 0x20, equals: 0x20, attempts: 20_000)
        }
        regs.write32(0xffff_ffff, 0x618)
    }

    func choice(_ baud: UInt32) -> GENIClockChoice? {
        guard baud >= 1200, baud <= 8_000_000 else { return nil }
        let want = baud * sampling
        var found: GENIClockChoice?
        if let tuner { found = tuner.nearest(want) } else {
            var table = GENIClockTable()
            if let clocks { table = clocks } else { table.set(Int(slot), hertz: sourceHertz) }
            found = table.nearest(want)
        }
        guard let c = found else { return nil }
        let got = c.hertz
        return (got > want ? got - want : want - got) <= want / 50 ? c : nil
    }

    /// Whether the engine clock can produce `baud` closely enough.
    public func supports(baud: UInt32) -> Bool { choice(baud) != nil }

    public mutating func configure(baud: UInt32) -> DriverStatus {
        guard baud >= 1200, baud <= 8_000_000 else { return .invalidArgument }
        guard let c = choice(baud) else { return .unsupported }
        stopTransmit()
        stopReceive()
        if let tuner, c.sourceHertz != sourceHertz {
            let got = tuner.set(c.sourceHertz)
            guard got > 0 else { self.baud = 0; return .fault }
            sourceHertz = got
            let want = baud * sampling, out = got / c.divider
            guard (out > want ? out - want : want - out) <= want / 50 else { self.baud = 0; return .unsupported }
        } else { sourceHertz = c.sourceHertz }
        slot = c.slot; self.baud = baud
        GENI.drain(&regs)
        left = 0; burst = 0; breaking = false; spareHead = 0; spareCount = 0
        regs.write32(c.divider << 4 | 1, 0x48); regs.write32(c.divider << 4 | 1, 0x4c); regs.write32(UInt32(c.slot), 0x7c)
        regs.write32(0, 0x22c)
        regs.modify32(0x25c, clear: 3, set: flow ? 0 : 2); regs.modify32(0x280, clear: 0x10)
        regs.write32(0, 0x2a4); regs.write32(0, 0x2a8)
        regs.write32(8, 0x268); regs.write32(8, 0x28c); regs.write32(0, 0x26c); regs.write32(160, 0x294)
        regs.write32(0, 0x2ac)
        regs.write32(0xffff_ffff, 0x648)
        regs.write32(1 << 27, 0x630)
        return .success
    }

    /// Stops both directions.
    public mutating func shutdown() {
        stopTransmit(); stopReceive()
        baud = 0; left = 0; burst = 0; spareHead = 0; spareCount = 0
    }

    /// Holds off the far end through the flow control line.
    public mutating func holdReceive(_ hold: Bool) { regs.write32(hold ? 0x8000_0002 : 0, 0x2ac) }

    public mutating func setLoopback(_ on: Bool) { regs.write32(on ? 3 : 0, 0x22c) }

    public var transmitIdle: Bool { mutating get { regs.read32(0x40) & 1 == 0 } }

    mutating func begin(_ n: Int) {
        regs.write32(1, 0x618); regs.write32(UInt32(n), 0x270); regs.write32(1 << 27, 0x600)
    }

    public mutating func write(_ byte: UInt8) -> Bool {
        guard regs.read32(0x40) & 1 == 0 else { return false }
        begin(1); regs.write32(UInt32(byte), 0x700)
        return true
    }

    /// Queues as many bytes as the FIFO holds in one command, without
    /// waiting. Returns the count taken.
    public mutating func write(_ bytes: UnsafeRawBufferPointer) -> Int {
        guard bytes.count > 0, regs.read32(0x40) & 1 == 0 else { return 0 }
        let n = min(bytes.count, Int(depth) * 4)
        let b = Bytes.part(bytes, 0, n)
        begin(n)
        var o = 0
        while o < n { regs.write32(GENI.word(b, o), 0x700); o += 4 }
        return n
    }

    /// Sends everything as one command and waits until it has left.
    public mutating func send<C: DriverClock>(_ bytes: UnsafeRawBufferPointer, clock: inout C) -> DriverStatus {
        guard bytes.count < 1 << 20 else { return .invalidArgument }
        guard bytes.count > 0 else { return .success }
        let rate = UInt64(baud > 0 ? baud : 9600)
        let budget = 200_000 + UInt64(bytes.count + Int(depth) * 4) * 20_000_000 / rate
        var me = self
        defer { self = me }
        guard clock.wait(microseconds: budget, until: { me.poll(); return me.regs.read32(0x40) & 1 == 0 }) else { return .busy }
        me.begin(bytes.count)
        var o = 0
        let ok = clock.wait(microseconds: budget) {
            me.poll()
            while o < bytes.count && me.regs.read32(0x800) & 0x0fff_ffff < me.depth {
                me.regs.write32(GENI.word(bytes, o), 0x700); o += 4
            }
            return o >= bytes.count && (me.regs.read32(0x610) & 1 != 0 || me.regs.read32(0x40) & 1 == 0)
        }
        if !ok { me.stopTransmit(); return .timedOut }
        me.regs.write32(1, 0x618)
        return .success
    }

    /// Records line errors and restarts a receiver that stopped.
    mutating func watch() {
        let s = regs.read32(0x640)
        guard s != 0 else { return }
        regs.write32(s, 0x648)
        if s & (1 << 25) != 0 { overruns &+= 1 }
        if s & 0x600 != 0 { framingErrors &+= 1 }
        if s & 0x1800 != 0 { breaks &+= 1; breaking = true }
        if s & 0xf != 0 && baud > 0 && regs.read32(0x40) & 0x1000 == 0 { regs.write32(1 << 27, 0x630) }
    }

    mutating func fill() -> Bool {
        if left > 0 { return true }
        watch()
        let st = regs.read32(0x804), n = Int(st & 0x1ff_ffff)
        guard n > 0 else { burst = 0; return false }
        // Later bytes can land behind a partial word before it is read.
        if burst == 0 && st >> 31 != 0 {
            let t = Int((st >> 28) & 7)
            burst = n; tail = t == 0 || t > 4 ? 4 : t
        }
        left = 4
        if burst > 0 { burst -= 1; if burst == 0 { left = tail } }
        held = regs.read32(0x780)
        return true
    }

    mutating func take() -> UInt8? {
        while fill() {
            let b = UInt8(truncatingIfNeeded: held)
            held >>= 8; left -= 1
            if breaking { breaking = false; if b == 0 { continue } }
            return b
        }
        return nil
    }

    /// Moves received bytes into the buffer given to `buffer(receive:)`.
    public mutating func poll() {
        guard spare.count > 0 else { return }
        while spareCount < spare.count, let b = take() {
            spare[(spareHead + spareCount) % spare.count] = b
            spareCount += 1
        }
    }

    public mutating func read() -> UInt8? {
        if spareCount > 0 {
            let b = spare[spareHead]
            spareHead = (spareHead + 1) % spare.count; spareCount -= 1
            return b
        }
        return take()
    }

    public mutating func read(into out: UnsafeMutableRawBufferPointer) -> Int {
        var n = 0
        while n < out.count, let b = read() { out[n] = b; n += 1 }
        return n
    }
}
