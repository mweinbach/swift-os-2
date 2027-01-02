/// Chip register space behind BAR0 of the WCN7850. The first 512 KiB is
/// direct; everything above it is reached through one movable window.
public struct QCAWirelessWindow<R: RegisterAccess>: RegisterAccess {
    public var bar: R
    var selected: UInt32 = 0xffff_ffff

    public init(_ bar: R) { self.bar = bar }
    public var apertureByteCount: UInt64 { 0x200_0000 }

    mutating func map(_ o: UInt64) -> UInt64? {
        guard o < apertureByteCount, o & 3 == 0 else { return nil }
        if o < 0x8_0000 { return o }
        // The MHI block also has a chip address that aliases the direct one.
        if o >= 0x1e0_e100 && o <= 0x1e0_effc { return o - 0x1e0_e100 }
        let w = UInt32(o >> 19) & 0x3f
        if w != selected { select(w) }
        return 0x8_0000 + (o & 0x7_ffff)
    }

    mutating func select(_ w: UInt32) {
        bar.write32(0x4000_0000 | w, 0x310c)
        _ = bar.read32(0x310c)
        selected = w
    }

    /// A reset forgets the window.
    public mutating func restore() { select(selected == 0xffff_ffff ? 0 : selected) }

    public mutating func read32(_ o: UInt64) -> UInt32 { map(o).map { bar.read32($0) } ?? 0xffff_ffff }
    public mutating func write32(_ v: UInt32, _ o: UInt64) { if let m = map(o) { bar.write32(v, m) } }
    public mutating func barrier() { bar.barrier() }
    public mutating func relax() { bar.relax() }
}

/// Message the chip writes to raise an interrupt. `vectors` is 16 or 1.
public struct QCAWirelessMSI: Equatable {
    public var address: UInt64
    public var data: UInt16
    public var vectors: UInt8
    public init(address: UInt64, data: UInt16, vectors: UInt8 = 1) {
        self.address = address; self.data = data; self.vectors = vectors
    }
    /// Vectors 0-2 serve MHI, 3-7 the copy engines, 8-15 the data rings.
    public func engine(_ i: Int) -> UInt32 { UInt32(data) + (vectors >= 16 ? UInt32(3 + i % 5) : 0) }
    public func ring(_ i: Int) -> UInt32 { UInt32(data) + (vectors >= 16 ? UInt32(8 + i % 8) : 0) }
}

/// PCI side of the WCN7850: identification, reset, and interrupts.
public struct QCAWirelessPCI<R: RegisterAccess, P: PCIBusConfig, C: DriverClock> {
    public var regs: QCAWirelessWindow<R>
    public var config: P
    public var clock: C
    public let bus: UInt8, device: UInt8, function: UInt8
    public private(set) var subVendor: UInt16 = 0
    public private(set) var subDevice: UInt16 = 0
    public private(set) var version: UInt32 = 0
    public private(set) var resetCause: UInt32 = 0
    public private(set) var lastError: UInt32 = 0
    public private(set) var msi: QCAWirelessMSI?
    var msiCap: UInt16 = 0, expressCap: UInt16 = 0
    var savedLink: UInt32 = 0

    public init(bar: R, config: P, clock: C, bus: UInt8 = 1, device: UInt8 = 0, function: UInt8 = 0) {
        regs = QCAWirelessWindow(bar); self.config = config; self.clock = clock
        self.bus = bus; self.device = device; self.function = function
    }

    mutating func cfg(_ o: UInt16) -> UInt32 { config.read32(bus: bus, device: device, function: function, offset: o) }
    mutating func setCfg(_ v: UInt32, _ o: UInt16) { config.write32(v, bus: bus, device: device, function: function, offset: o) }

    public mutating func identify() -> DriverStatus {
        let id = cfg(0)
        guard id == 0x1107_17cb else { lastError = id; return id == 0xffff_ffff ? .notReady : .unsupported }
        guard regs.bar.apertureByteCount >= 0x10_0000 else { lastError = UInt32(truncatingIfNeeded: regs.bar.apertureByteCount); return .invalidArgument }
        let sub = cfg(0x2c)
        subVendor = UInt16(truncatingIfNeeded: sub); subDevice = UInt16(sub >> 16)
        // Memory decoding and bus mastering. The upper half is write-one-to-clear.
        let cmd = cfg(4) & 0xffff
        if cmd & 6 != 6 { setCfg(cmd | 6, 4) }
        msiCap = 0; expressCap = 0
        var cap = UInt16(cfg(0x34) & 0xfc), hops = 0
        while cap >= 0x40 && hops < 48 {
            let h = cfg(cap)
            if h & 0xff == 5 { msiCap = cap }
            if h & 0xff == 0x10 && cap <= 0xec { expressCap = cap }
            cap = UInt16((h >> 8) & 0xfc); hops += 1
        }
        regs.restore()
        version = regs.read32(0x1b0_0000)
        guard version != 0xffff_ffff else { lastError = version; return .fault }
        guard (version >> 8) & 0xf == 2 else { lastError = version; return .unsupported }
        return .success
    }

    mutating func pause(_ ms: UInt64) { clock.delay(microseconds: ms * 1000) }

    /// Returns the chip to its boot ROM.
    public mutating func reset(cold: Bool) -> DriverStatus {
        if cold {
            var v = regs.read32(0x1e0_81b0), tries = 0
            while v != 0x111 && tries < 5 {
                if v == 0xffff_ffff { pause(5) }
                regs.write32(0x111, 0x1e0_81b0)
                v = regs.read32(0x1e0_81b0); tries += 1
            }
            regs.modify32(0x1e4_0304, set: 0x10)
            _ = regs.read32(0x1e4_0304)
            pause(5)
            regs.write32(0xffff_ffff, 0x1e0_8228)
            regs.modify32(0x1f8_031c, clear: 4)
        }
        // Stale load vectors would confuse the boot ROM.
        regs.write32(0, 0x360); regs.write32(0, 0x368); regs.write32(0, 0x394); regs.write32(0, 0x39c)
        pause(10)
        regs.write32(0, 0x1f8_0504)
        pause(10)
        resetCause = regs.read32(0x1f8_060c)
        let g = regs.read32(0x3008)
        regs.write32(g | 1, 0x3008); _ = regs.read32(0x3008); pause(10)
        regs.write32(g & ~1, 0x3008); _ = regs.read32(0x3008); pause(10)
        let after = regs.read32(0x3008)
        regs.restore()
        guard after != 0xffff_ffff else { lastError = after; return .fault }
        regs.write32(2, 0x38)
        pause(10)
        return .success
    }

    /// Link power saving stays off while the driver polls.
    public mutating func holdLink() {
        guard expressCap != 0 else { return }
        savedLink = cfg(expressCap + 0x10) & 0xffff
        setCfg(savedLink & ~3, expressCap + 0x10)
    }

    /// Programs `message`, or adopts one the caller already programmed.
    public mutating func enableMSI(_ message: QCAWirelessMSI?) -> DriverStatus {
        guard msiCap != 0, msiCap <= 0xe8 else { return .unsupported }
        let h = cfg(msiCap)
        var control = h >> 16
        let wide = control & 0x80 != 0
        let dataAt = msiCap + (wide ? 0xc : 8)
        var m: QCAWirelessMSI
        if let given = message {
            guard given.address & 3 == 0, wide || given.address >> 32 == 0 else { return .invalidArgument }
            m = given
            let many = m.vectors >= 16 && (control >> 1) & 7 >= 4
            m.vectors = many ? 16 : 1
            control = control & ~0x71 | (many ? 4 << 4 : 0)
            setCfg(UInt32(truncatingIfNeeded: m.address), msiCap + 4)
            if wide { setCfg(UInt32(truncatingIfNeeded: m.address >> 32), msiCap + 8) }
            setCfg(cfg(dataAt) & 0xffff_0000 | UInt32(m.data), dataAt)
        } else {
            var a = UInt64(cfg(msiCap + 4))
            if wide { a |= UInt64(cfg(msiCap + 8)) << 32 }
            guard a != 0 else { return .notReady }
            m = QCAWirelessMSI(address: a, data: UInt16(truncatingIfNeeded: cfg(dataAt)),
                               vectors: (control >> 4) & 7 >= 4 ? 16 : 1)
        }
        if control & 0x100 != 0 { setCfg(0, dataAt + 4) }
        setCfg((control | 1) << 16 | h & 0xffff, msiCap)
        msi = m
        return .success
    }

    public var hasMSI: Bool { msiCap != 0 }

    public mutating func disableMSI() {
        guard msiCap != 0 else { return }
        setCfg(cfg(msiCap) & ~(1 << 16), msiCap)
    }

    /// Wakes the chip through the always-on block before shutting it down.
    public mutating func forceWake() { regs.write32(1, 0x3004); pause(5) }

    public mutating func shutdown() {
        forceWake()
        disableMSI()
        _ = reset(cold: false)
        if expressCap != 0 { setCfg(cfg(expressCap + 0x10) & 0xfffc | savedLink & 3, expressCap + 0x10) }
    }
}
