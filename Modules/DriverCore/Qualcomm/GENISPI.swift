/// GENI SPI controller in FIFO mode, eight bits per word, most significant
/// bit first.
public struct GENISPI<R: RegisterAccess, C: DriverClock>: SPIController {
    var regs: R
    var clock: C
    let clocks: GENIClockTable
    let window: Int
    let sampling: UInt32
    var applied: SPIConfiguration?
    var stuck = false
    /// The rate in use.
    public private(set) var hertz: UInt32 = 0
    public private(set) var lastStatus: UInt32 = 0

    public init?(regs: R, clock: C, version: UInt32, clocks: GENIClockTable) {
        var r = regs
        guard let d = GENI.prepare(&r, .spi, version, msbFirst: true) else { return nil }
        let rx = GENI.depth(&r, version, 0xe28)
        r.write32(0, 0x22c); r.write32(0, 0x250); r.write32(0, 0x224); r.write32(0, 0x230); r.write32(0, 0x24c)
        r.modify32(0x25c, clear: 2)
        r.write32(4, 0x268)
        self.regs = r; self.clock = clock; self.clocks = clocks
        // Keep in flight no more than the receive FIFO holds.
        window = Int(min(d, rx > 0 ? rx : d)) * 4
        sampling = version >> 16 == 0x1000 ? 2 : 1
    }

    public init?(regs: R, clock: C, version: UInt32, sourceHertz: UInt32 = 19_200_000, slot: UInt8 = 0) {
        guard slot < 8 else { return nil }
        var t = GENIClockTable()
        t.set(Int(slot), hertz: sourceHertz)
        self.init(regs: regs, clock: clock, version: version, clocks: t)
    }

    public mutating func setLoopback(_ on: Bool) { regs.write32(on ? 1 : 0, 0x22c) }

    mutating func apply(_ c: SPIConfiguration) -> DriverStatus {
        guard c.chipSelect < 4, c.mode <= 3, c.maximumHertz > 0 else { return .invalidArgument }
        if stuck || regs.read32(0x40) & 1 != 0 {
            stuck = !GENI.stop(&regs, &clock)
            if stuck { return .busy }
        }
        if applied == c { return .success }
        guard let k = clocks.atMost(min(c.maximumHertz, 50_000_000) * sampling) else { return .unsupported }
        regs.write32(UInt32(c.chipSelect), 0x250)
        regs.write32(c.mode & 1 != 0 ? 1 : 0, 0x224)
        regs.write32(c.mode & 2 != 0 ? 4 : 0, 0x230)
        regs.write32(UInt32(k.slot), 0x7c); regs.write32(k.divider << 4 | 1, 0x48)
        hertz = k.hertz / sampling
        applied = c
        return .success
    }

    public mutating func transfer(_ configuration: SPIConfiguration, write: UnsafeRawBufferPointer,
                                  read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard write.count == read.count else { return .invalidArgument }
        return exchange(configuration, write: write, read: read)
    }

    /// Either buffer may be empty for a one-way transfer. `hold` keeps chip
    /// select asserted for the transfer that follows.
    public mutating func exchange(_ configuration: SPIConfiguration, write: UnsafeRawBufferPointer,
                                  read: UnsafeMutableRawBufferPointer, hold: Bool = false) -> DriverStatus {
        let n = max(write.count, read.count)
        guard n < 1 << 20, write.count == 0 || read.count == 0 || write.count == read.count else { return .invalidArgument }
        let s = apply(configuration)
        guard s == .success, n > 0 else { return s }
        var r = regs
        let limit = window
        let op: UInt32 = (write.count > 0 ? 1 : 0) | (read.count > 0 ? 2 : 0)
        GENI.drain(&r)
        r.write32(0xffff_ffff, 0x618)
        if op & 1 != 0 { r.write32(UInt32(n), 0x26c) }
        if op & 2 != 0 { r.write32(UInt32(n), 0x270) }
        r.write32(op << 27 | (hold ? 4 : 0), 0x600)
        var tx = 0, rx = 0, st: UInt32 = 0
        let errors: UInt32 = 0x3300_000e
        let ok = clock.wait(microseconds: 200_000 + UInt64(n) * 32_000_000 / UInt64(max(hertz, 1))) {
            st = r.read32(0x610)
            if st & errors != 0 { return true }
            if op & 2 != 0 {
                var w = r.read32(0x804) & 0x1ff_ffff
                while w > 0 && rx < n { rx = GENI.unpack(r.read32(0x780), read, rx); w -= 1 }
            }
            if op & 1 != 0 {
                if op & 2 != 0 {
                    while tx < n && tx - rx + 4 <= limit { r.write32(GENI.word(write, tx), 0x700); tx += 4 }
                } else {
                    while tx < n && Int(r.read32(0x800) & 0x0fff_ffff) * 4 < limit { r.write32(GENI.word(write, tx), 0x700); tx += 4 }
                }
            }
            return st & 1 != 0
        }
        regs = r
        if ok && st & errors == 0 {
            regs.write32(0xffff_ffff, 0x618)
            if (op & 1 == 0 || tx >= n) && (op & 2 == 0 || rx >= n) { return .success }
            lastStatus = st
            return .fault
        }
        lastStatus = st
        stuck = !GENI.stop(&regs, &clock)
        GENI.drain(&regs)
        return ok ? .fault : .timedOut
    }
}
