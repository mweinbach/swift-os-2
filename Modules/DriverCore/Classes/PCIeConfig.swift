/// Bus, device, and function of one PCI function.
public struct PCIeLocation: Equatable {
    public let bus: UInt8, device: UInt8, function: UInt8

    public init(_ bus: UInt8 = 0, _ device: UInt8 = 0, _ function: UInt8 = 0) {
        self.bus = bus; self.device = device & 31; self.function = function & 7
    }
    public init(requester r: UInt16) { self.init(UInt8(r >> 8), UInt8((r >> 3) & 31), UInt8(r & 7)) }

    public var requester: UInt16 { UInt16(bus) << 8 | UInt16(device) << 3 | UInt16(function) }

    public func write(_ w: inout TextWriter) {
        w.hexDigits(UInt64(bus), digits: 2); w.byte(58)
        w.hexDigits(UInt64(device), digits: 2); w.byte(46)
        w.hexDigits(UInt64(function), digits: 1)
    }
}

/// Enhanced configuration access: 4 KiB per function, 1 MiB per bus.
public struct PCIeECAM<R: RegisterAccess>: PCIBusConfig {
    public var regs: R
    public let firstBus: UInt8
    public let lastBus: UInt8
    let origin: UInt8

    /// Offset 0 of `regs` is `firstBus`, as in a device tree. Pass
    /// `origin: 0` when `regs` starts at an MCFG base address.
    public init?(_ regs: R, firstBus: UInt8 = 0, lastBus: UInt8 = 255, origin: UInt8? = nil) {
        let o = origin ?? firstBus
        guard o <= firstBus, lastBus >= firstBus else { return nil }
        let buses = regs.apertureByteCount >> 20
        guard buses > UInt64(firstBus - o) else { return nil }
        self.regs = regs; self.firstBus = firstBus; self.origin = o
        self.lastBus = UInt8(min(UInt64(lastBus), UInt64(o) + buses - 1))
    }

    func at(_ b: UInt8, _ d: UInt8, _ f: UInt8, _ o: UInt16) -> UInt64? {
        guard b >= firstBus, b <= lastBus, d < 32, f < 8, o < 4096 else { return nil }
        return UInt64(b - origin) << 20 | UInt64(d) << 15 | UInt64(f) << 12 | UInt64(o & 0xffc)
    }

    public mutating func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32 {
        guard let a = at(bus, device, function, offset) else { return 0xffff_ffff }
        return regs.read32(a)
    }

    public mutating func write32(_ value: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) {
        if let a = at(bus, device, function, offset) { regs.write32(value, a) }
    }
}

public enum PCIeCapability: UInt8 {
    case power = 0x01, msi = 0x05, vendor = 0x09, express = 0x10, msix = 0x11
}

public enum PCIeExtendedCapability: UInt16 {
    case errors = 0x01, serial = 0x03, vendor = 0x0b, accessControl = 0x0d, ari = 0x0e, ats = 0x0f
    case sriov = 0x10, resizableBAR = 0x15, latency = 0x18, secondary = 0x19, containment = 0x1d
    case l1Substates = 0x1e, precisionTime = 0x1f, dvsec = 0x23, dataLink = 0x25
    case gen4 = 0x26, margining = 0x27, gen5 = 0x2a
}

public extension PCIBusConfig {
    mutating func read(_ l: PCIeLocation, _ o: UInt16) -> UInt32 {
        read32(bus: l.bus, device: l.device, function: l.function, offset: o & 0xfffc)
    }

    mutating func write(_ v: UInt32, _ l: PCIeLocation, _ o: UInt16) {
        write32(v, bus: l.bus, device: l.device, function: l.function, offset: o & 0xfffc)
    }

    mutating func read16(_ l: PCIeLocation, _ o: UInt16) -> UInt16 {
        UInt16(truncatingIfNeeded: read(l, o) >> UInt32((o & 2) * 8))
    }

    mutating func read8(_ l: PCIeLocation, _ o: UInt16) -> UInt8 {
        UInt8(truncatingIfNeeded: read(l, o) >> UInt32((o & 3) * 8))
    }

    /// Writes the low half of a word whose high half is write-one-to-clear
    /// status, leaving that status alone.
    mutating func writeControl(_ v: UInt16, _ l: PCIeLocation, _ o: UInt16) { write(UInt32(v), l, o) }

    mutating func modify(_ l: PCIeLocation, _ o: UInt16, clear: UInt32 = 0, set: UInt32 = 0) {
        write((read(l, o) & ~clear) | set, l, o)
    }

    /// False for an empty slot. Zero is refused too, since some register
    /// windows return it outside their aperture.
    mutating func isPresent(_ l: PCIeLocation) -> Bool {
        let v = read(l, 0) & 0xffff
        return v != 0xffff && v != 0
    }

    mutating func command(_ l: PCIeLocation) -> UInt16 { read16(l, 4) }

    mutating func setCommand(_ l: PCIeLocation, clear: UInt16 = 0, set: UInt16 = 0) {
        writeControl((command(l) & ~clear) | set, l, 4)
    }

    mutating func setBusMaster(_ l: PCIeLocation, _ on: Bool) {
        if on { setCommand(l, set: 4) } else { setCommand(l, clear: 4) }
    }

    mutating func capability(_ c: PCIeCapability, _ l: PCIeLocation) -> UInt16? { capability(id: c.rawValue, l) }

    /// Offset of the capability after `previous`, or of the first one.
    mutating func capability(id: UInt8, _ l: PCIeLocation, after previous: UInt16? = nil) -> UInt16? {
        guard read(l, 4) & (1 << 20) != 0 else { return nil }
        let cardbus = (read(l, 0xc) >> 16) & 0x7f == 2
        var at = read(l, previous ?? (cardbus ? 0x14 : 0x34))
        at = (previous == nil ? at : at >> 8) & 0xfc
        var hops = 0
        while at >= 0x40 && hops < 48 {
            let h = read(l, UInt16(at))
            if h & 0xff == 0xff { return nil }
            if h & 0xff == UInt32(id) { return UInt16(at) }
            at = (h >> 8) & 0xfc
            hops += 1
        }
        return nil
    }

    mutating func extendedCapability(_ c: PCIeExtendedCapability, _ l: PCIeLocation) -> UInt16? {
        extendedCapability(id: c.rawValue, l)
    }

    mutating func extendedCapability(id: UInt16, _ l: PCIeLocation, after previous: UInt16? = nil) -> UInt16? {
        var at: UInt32 = 0x100
        if let p = previous { at = (read(l, p) >> 20) & 0xffc }
        var hops = 0
        while at >= 0x100 && hops < 960 {
            let h = read(l, UInt16(at))
            if h == 0 || h == 0xffff_ffff { return nil }
            if h & 0xffff == UInt32(id) { return UInt16(at) }
            at = (h >> 20) & 0xffc
            hops += 1
        }
        return nil
    }

    mutating func link(_ l: PCIeLocation) -> PCIeLink? {
        guard let c = capability(.express, l) else { return nil }
        let h = read(l, c), cap = read(l, c + 0xc), s = read(l, c + 0x10)
        guard h != 0xffff_ffff, cap != 0xffff_ffff else { return nil }
        return PCIeLink(flags: UInt16(h >> 16), capabilities: cap, control: UInt16(truncatingIfNeeded: s),
                        status: UInt16(s >> 16))
    }

    /// 0 for D0 through 3 for D3hot. Nil without power management.
    mutating func powerState(_ l: PCIeLocation) -> UInt8? {
        guard let c = capability(.power, l) else { return nil }
        return UInt8(read(l, c + 4) & 3)
    }

    /// Moves a function to D0 and waits for it to settle.
    mutating func powerUp<C: DriverClock>(_ l: PCIeLocation, clock: inout C) -> DriverStatus {
        guard let c = capability(.power, l) else { return .success }
        let v = read(l, c + 4)
        guard v & 3 != 0 else { return .success }
        write(v & ~0x8003, l, c + 4)
        clock.delay(microseconds: v & 3 == 3 ? 10_000 : 200)
        return read(l, c + 4) & 3 == 0 ? .success : .fault
    }

    /// Turns off ASPM and L1 substates on one side of a link. Call it on
    /// the upstream side of the link first.
    mutating func disableLinkPower(_ l: PCIeLocation) {
        if let c = capability(.express, l) { writeControl(read16(l, c + 0x10) & ~0x0103, l, c + 0x10) }
        if let c = extendedCapability(.l1Substates, l), c <= 0xff4 { modify(l, c + 8, clear: 0xf) }
    }

    /// Asks a downstream port to retrain and waits for the result.
    mutating func retrain<C: DriverClock>(_ l: PCIeLocation, clock: inout C) -> DriverStatus {
        guard let c = capability(.express, l) else { return .unsupported }
        var me = self
        defer { self = me }
        let ctl = me.read16(l, c + 0x10)
        me.writeControl(ctl | 0x20, l, c + 0x10)
        clock.delay(microseconds: 1000)
        return clock.wait(microseconds: 1_000_000, until: { me.read(l, c + 0x10) & (0x800 << 16) == 0 }) ? .success : .timedOut
    }
}

public struct PCIeLink: Equatable {
    public enum Port: UInt8 {
        case endpoint = 0, legacyEndpoint = 1, rootPort = 4, upstream = 5, downstream = 6
        case toPCI = 7, toExpress = 8, integrated = 9, eventCollector = 10, unknown = 15
    }

    public let flags: UInt16
    public let capabilities: UInt32
    public let control: UInt16
    public let status: UInt16

    public init(flags: UInt16, capabilities: UInt32, control: UInt16, status: UInt16) {
        self.flags = flags; self.capabilities = capabilities; self.control = control; self.status = status
    }

    public var port: Port { Port(rawValue: UInt8((flags >> 4) & 0xf)) ?? .unknown }
    /// Generation, 1 through 6.
    public var speed: UInt8 { UInt8(status & 0xf) }
    public var width: UInt8 { UInt8((status >> 4) & 0x3f) }
    public var maxSpeed: UInt8 { UInt8(capabilities & 0xf) }
    public var maxWidth: UInt8 { UInt8((capabilities >> 4) & 0x3f) }
    public var training: Bool { status & 0x800 != 0 }
    public var reportsActive: Bool { capabilities & (1 << 20) != 0 }
    public var active: Bool { reportsActive ? status & 0x2000 != 0 : width > 0 && speed > 0 }
    public var aspm: UInt8 { UInt8(control & 3) }
    public var isDownstream: Bool { port == .rootPort || port == .downstream }

    /// Payload rate in one direction, in kilobits per second.
    public var kilobitsPerSecond: UInt64 {
        let lane: UInt64
        switch speed {
        case 1: lane = 2_000_000
        case 2: lane = 4_000_000
        case 3: lane = 7_876_923
        case 4: lane = 15_753_846
        case 5: lane = 31_507_692
        case 6: lane = 60_500_000
        default: lane = 0
        }
        return lane * UInt64(width)
    }
}

/// Message-signaled interrupts through the MSI capability.
public enum PCIeMSI {
    /// Vectors the function supports, or 0 without MSI.
    public static func capacity<B: PCIBusConfig>(_ b: inout B, _ l: PCIeLocation) -> Int {
        guard let c = b.capability(.msi, l) else { return 0 }
        let q = Int((b.read(l, c) >> 17) & 7)
        return q <= 5 ? 1 << q : 0
    }

    public static func supports64<B: PCIBusConfig>(_ b: inout B, _ l: PCIeLocation) -> Bool {
        guard let c = b.capability(.msi, l) else { return false }
        return b.read(l, c) & (0x80 << 16) != 0
    }

    /// `count` must be a power of two and `message.data` aligned to it.
    public static func enable<B: PCIBusConfig>(_ b: inout B, _ l: PCIeLocation, _ message: MSIMessage, count: Int = 1) -> DriverStatus {
        guard let c = b.capability(.msi, l) else { return .unsupported }
        let h = b.read(l, c), f = h >> 16
        let wide = f & 0x80 != 0, masks = f & 0x100 != 0
        let data: UInt16 = c + (wide ? 0xc : 8)
        guard data <= (masks ? 0xf8 : 0xfc) else { return .fault }
        guard count > 0, count & (count - 1) == 0, count <= capacity(&b, l),
              message.data & UInt32(count - 1) == 0, message.address & 3 == 0 else { return .invalidArgument }
        guard wide || message.address >> 32 == 0 else { return .unsupported }
        let extended = f & 0x200 != 0
        guard extended || message.data <= 0xffff else { return .unsupported }
        let base = h & ~(UInt32(0x471) << 16)
        b.write(base, l, c)
        if masks { b.write(0xffff_ffff, l, data + 4) }
        b.write(UInt32(truncatingIfNeeded: message.address), l, c + 4)
        if wide { b.write(UInt32(message.address >> 32), l, c + 8) }
        var on = base | UInt32(count.trailingZeroBitCount) << 20 | 1 << 16
        if extended && message.data > 0xffff {
            b.write(message.data, l, data); on |= 0x400 << 16
        } else {
            b.modify(l, data, clear: 0xffff, set: message.data)
        }
        b.setCommand(l, set: 0x400)
        b.write(on, l, c)
        if masks { b.write(count == 32 ? 0 : 0xffff_ffff << UInt32(count), l, data + 4) }
        return .success
    }

    public static func setMasked<B: PCIBusConfig>(_ b: inout B, _ l: PCIeLocation, _ index: Int, _ masked: Bool) -> DriverStatus {
        guard let c = b.capability(.msi, l) else { return .unsupported }
        guard index >= 0, index < 32 else { return .invalidArgument }
        let f = b.read(l, c) >> 16
        guard f & 0x100 != 0 else { return .unsupported }
        let o = c + (f & 0x80 != 0 ? 0x10 : 0xc)
        guard o <= 0xfc else { return .fault }
        let bit = UInt32(1) << UInt32(index)
        if masked { b.modify(l, o, set: bit) } else { b.modify(l, o, clear: bit) }
        return .success
    }

    public static func disable<B: PCIBusConfig>(_ b: inout B, _ l: PCIeLocation) {
        if let c = b.capability(.msi, l) { b.modify(l, c, clear: 1 << 16) }
    }
}

/// Where a function keeps its MSI-X table.
public struct PCIeMSIXLayout: Equatable {
    public let capability: UInt16
    public let count: Int
    public let tableBAR: Int
    public let tableOffset: UInt64
    public let pendingBAR: Int
    public let pendingOffset: UInt64

    public var tableBytes: UInt64 { UInt64(count) * 16 }

    public init?<B: PCIBusConfig>(_ b: inout B, _ l: PCIeLocation) {
        guard let c = b.capability(.msix, l), c <= 0xf4 else { return nil }
        let h = b.read(l, c), t = b.read(l, c + 4), p = b.read(l, c + 8)
        guard t & 7 < 6, p & 7 < 6 else { return nil }
        capability = c; count = Int((h >> 16) & 0x7ff) + 1
        tableBAR = Int(t & 7); tableOffset = UInt64(t & ~7)
        pendingBAR = Int(p & 7); pendingOffset = UInt64(p & ~7)
    }
}

/// An enabled MSI-X table. Every entry starts masked.
public struct PCIeMSIX<B: PCIBusConfig, R: RegisterAccess> {
    public var config: B
    public var bar: R
    public let location: PCIeLocation
    public let layout: PCIeMSIXLayout

    /// `bar` maps the whole BAR named by `layout.tableBAR`, with memory
    /// decoding already on.
    public init?(config: B, _ l: PCIeLocation, bar: R) {
        var b = config
        guard let t = PCIeMSIXLayout(&b, l), t.tableOffset + t.tableBytes <= bar.apertureByteCount else { return nil }
        self.config = b; self.bar = bar; location = l; layout = t
        PCIeMSI.disable(&self.config, l)
        self.config.setCommand(l, set: 0x400)
        self.config.modify(l, t.capability, set: 0xc000 << 16)
        var i = 0
        while i < t.count { setMasked(i, true); i += 1 }
        _ = self.bar.read32(t.tableOffset + 12)
        self.config.modify(l, t.capability, clear: 0x4000 << 16)
    }

    func entry(_ i: Int) -> UInt64 { layout.tableOffset + UInt64(i) * 16 }

    public mutating func program(_ i: Int, _ m: MSIMessage) -> DriverStatus {
        guard i >= 0, i < layout.count, m.address & 3 == 0 else { return .invalidArgument }
        let e = entry(i)
        bar.write32(1, e + 12)
        bar.write64(m.address, e)
        bar.write32(m.data, e + 8)
        bar.write32(0, e + 12)
        _ = bar.read32(e + 12)
        return .success
    }

    @discardableResult
    public mutating func setMasked(_ i: Int, _ masked: Bool) -> DriverStatus {
        guard i >= 0, i < layout.count else { return .invalidArgument }
        bar.modify32(entry(i) + 12, clear: 1, set: masked ? 1 : 0)
        return .success
    }

    public mutating func disable() {
        config.modify(location, layout.capability, clear: 0x8000 << 16, set: 0x4000 << 16)
    }
}
