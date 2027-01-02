/// Configuration space of the root port itself, through the DBI block.
struct PCIeRootConfig<R: RegisterAccess>: PCIBusConfig {
    var dbi: R
    mutating func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32 {
        UInt64(offset) + 4 <= dbi.apertureByteCount ? dbi.read32(UInt64(offset)) : 0xffff_ffff
    }
    mutating func write32(_ v: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) {
        if UInt64(offset) + 4 <= dbi.apertureByteCount { dbi.write32(v, UInt64(offset)) }
    }
}

/// Unrolled address translation unit of the DesignWare core.
public struct PCIeATU<R: RegisterAccess> {
    public enum Kind: UInt32 { case memory = 0, io = 2, config0 = 4, config1 = 5 }

    public struct Region: Equatable {
        public var index: Int
        public var kind: UInt32
        public var base: UInt64
        public var length: UInt64
        public var target: UInt64
        /// Config accesses take the requester ID from address bits 27:12.
        public var shifted: Bool
    }

    public var regs: R
    public private(set) var outbound = 0
    public private(set) var inbound = 0
    public private(set) var alignment: UInt64 = 4096
    /// Highest address bit pattern one region may span.
    public private(set) var span: UInt64 = 0xffff_ffff

    public init(_ regs: R) { self.regs = regs }

    var slots: Int { Int(min(regs.apertureByteCount / 0x200, 256)) }
    func at(_ i: Int, _ inbound: Bool) -> UInt64 { UInt64(i) * 0x200 + (inbound ? 0x100 : 0) }

    /// Counts the regions and turns them all off.
    public mutating func detect() -> DriverStatus {
        func count(_ r: inout R, _ dir: UInt64, _ n: Int) -> Int {
            var i = 0
            while i < n {
                let o = UInt64(i) * 0x200 + dir
                r.write32(0, o + 4)
                r.write32(0x5a5a_0000, o + 0x14)
                if r.read32(o + 0x14) != 0x5a5a_0000 { break }
                r.write32(0, o + 0x14)
                i += 1
            }
            return i
        }
        let n = slots
        outbound = count(&regs, 0, n)
        inbound = count(&regs, 0x100, n)
        guard outbound > 0 else { return .unsupported }
        regs.write32(0, 0x10)
        let low = UInt64(regs.read32(0x10)) | 0xfff
        alignment = 1 << UInt64(64 - low.leadingZeroBitCount)
        regs.write32(0xffff_ffff, 0x20)
        span = UInt64(regs.read32(0x20)) << 32 | 0xffff_ffff
        regs.write32(0, 0x20)
        return .success
    }

    /// Accepts regions firmware programmed without changing them.
    public mutating func inspect() { outbound = slots; inbound = slots }

    public mutating func region(_ i: Int, inbound ib: Bool = false) -> Region? {
        guard i >= 0, i < (ib ? inbound : outbound) else { return nil }
        let o = at(i, ib), c2 = regs.read32(o + 4)
        guard c2 != 0xffff_ffff, c2 & (1 << 31) != 0 else { return nil }
        let c1 = regs.read32(o), base = regs.read64(o + 8)
        var last = UInt64(regs.read32(o + 0x10)) | base & ~0xffff_ffff
        if c1 & (1 << 13) != 0 { last = UInt64(regs.read32(o + 0x20)) << 32 | (last & 0xffff_ffff) }
        guard last >= base, last - base < UInt64.max else { return nil }
        return Region(index: i, kind: c1 & 0x1f, base: base, length: last - base + 1, target: regs.read64(o + 0x14),
                      shifted: c2 & (1 << 28) != 0)
    }

    public mutating func program(_ i: Int, _ kind: Kind, base: UInt64, target: UInt64, length: UInt64,
                                 inbound ib: Bool = false) -> DriverStatus {
        guard i >= 0, i < (ib ? inbound : outbound) else { return .exhausted }
        guard length > 0, length - 1 <= UInt64.max - base, (base | target) & (alignment - 1) == 0 else { return .invalidArgument }
        let last = base + length - 1
        guard (base ^ last) & ~span == 0 else { return .invalidArgument }
        let o = at(i, ib)
        regs.write32(0, o + 4)
        regs.write64(base, o + 8)
        regs.write32(UInt32(truncatingIfNeeded: last), o + 0x10)
        regs.write32(UInt32(last >> 32), o + 0x20)
        regs.write64(target, o + 0x14)
        regs.write32(kind.rawValue | (base >> 32 != last >> 32 ? 1 << 13 : 0), o)
        // Outbound, bit 27 keeps the core's own DMA engine out of the
        // translation. Inbound, it would loosen type matching.
        regs.write32(ib ? 1 << 31 : 1 << 31 | 1 << 27, o + 4)
        return regs.poll32(o + 4, mask: 1 << 31, equals: 1 << 31, attempts: 1000) != nil ? .success : .timedOut
    }

    public mutating func disable(_ i: Int, inbound ib: Bool = false) {
        if i >= 0 && i < (ib ? inbound : outbound) { regs.write32(0, at(i, ib) + 4) }
    }

    /// Maps a host window, splitting it where one region cannot span it.
    /// Returns the next free region.
    public mutating func map(_ w: PCIHostWindow, from first: Int, inbound ib: Bool = false) -> Int? {
        guard w.isValid else { return nil }
        var i = first, done: UInt64 = 0
        let src = ib ? w.bus : w.cpu, dst = ib ? w.cpu : w.bus
        while done < w.length {
            let b = src + done
            let room = span == UInt64.max ? UInt64.max : span - (b & span) + 1
            let n = min(room, w.length - done)
            guard program(i, w.kind == .io ? .io : .memory, base: b, target: dst + done, length: n, inbound: ib) == .success else {
                var k = first
                while k < i { disable(k, inbound: ib); k += 1 }
                return nil
            }
            done += n; i += 1
        }
        return i
    }
}

/// The core's built-in MSI receiver. Each group of 32 vectors raises one
/// wired line, "msi0" through "msi7". No ITS is involved.
public struct PCIeMSIReceiver<R: RegisterAccess>: CascadedIRQChip {
    public var dbi: R
    public let target: UInt64
    public let vectors: Int
    var used = [8 of UInt32](repeating: 0)

    /// The core swallows writes to `target`, so any unused address works.
    /// Keep it below 4 GiB for devices with 32-bit MSI.
    public init?(dbi: R, target: UInt64, groups: Int = 8) {
        guard groups >= 1, groups <= 8, target & 3 == 0, dbi.apertureByteCount >= 0x828 + UInt64(groups) * 12 else { return nil }
        self.dbi = dbi; self.target = target; vectors = groups * 32
        var g = 0
        while g < groups {
            let o = 0x828 + UInt64(g) * 12
            self.dbi.write32(0xffff_ffff, o + 4)
            self.dbi.write32(0xffff_ffff, o + 8)
            self.dbi.write32(0xffff_ffff, o)
            g += 1
        }
        self.dbi.write64(target, 0x820)
    }

    func block(_ v: Int) -> UInt64 { 0x828 + UInt64(v / 32) * 12 }

    /// Claims `count` vectors, a power of two up to 32, aligned for
    /// multi-message MSI. Returns the first vector.
    public mutating func allocate(_ count: Int = 1) -> Int? {
        guard count > 0, count <= 32, count & (count - 1) == 0 else { return nil }
        let m: UInt32 = count == 32 ? 0xffff_ffff : (1 << UInt32(count)) - 1
        var v = 0
        while v < vectors {
            let bits = m << UInt32(v % 32)
            if used[v / 32] & bits == 0 {
                used[v / 32] |= bits
                dbi.write32(bits, block(v) + 8)
                dbi.modify32(block(v) + 4, clear: bits)
                return v
            }
            v += count
        }
        return nil
    }

    public mutating func free(_ first: Int, _ count: Int = 1) {
        guard first >= 0, count > 0, count <= 32, first <= vectors - count else { return }
        var v = first
        while v < first + count {
            let bit = UInt32(1) << UInt32(v % 32)
            used[v / 32] &= ~bit
            dbi.modify32(block(v) + 4, set: bit)
            dbi.write32(bit, block(v) + 8)
            v += 1
        }
    }

    public func message(_ v: Int) -> MSIMessage? {
        v >= 0 && v < vectors ? MSIMessage(address: target, data: UInt32(v)) : nil
    }

    public func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus {
        Int(line) < vectors ? .success : .invalidArgument
    }

    public mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        guard Int(line) < vectors else { return .invalidArgument }
        let bit = UInt32(1) << (line % 32)
        if masked { dbi.modify32(block(Int(line)) + 4, set: bit) } else { dbi.modify32(block(Int(line)) + 4, clear: bit) }
        return .success
    }

    /// Acknowledges and returns one pending vector of `group`.
    public mutating func nextPending(group g: Int) -> UInt32? {
        guard g >= 0, g < vectors / 32 else { return nil }
        let o = 0x828 + UInt64(g) * 12
        let s = dbi.read32(o + 8)
        guard s != 0 else { return nil }
        let live = s & ~dbi.read32(o + 4)
        guard live != 0 else { return nil }
        let b = live.trailingZeroBitCount
        dbi.write32(1 << UInt32(b), o + 8)
        return UInt32(g * 32 + b)
    }

    public mutating func nextPending() -> UInt32? {
        var g = 0
        while g < vectors / 32 { if let v = nextPending(group: g) { return v }; g += 1 }
        return nil
    }

    public mutating func poll(_ handle: (UInt32) -> Void) {
        var n = 0
        while n < vectors, let v = nextPending() { handle(v); n += 1 }
    }
}

/// Hash table in PARF that turns requester IDs into stream IDs.
public enum PCIeStreamTable {
    static var base: UInt64 { 0x2000 }
    static var control: UInt64 { 0x2c00 }

    /// CRC-8, polynomial 7, over the requester ID in big-endian order.
    public static func hash(_ rid: UInt16) -> UInt8 {
        var c: UInt8 = 0, i = 0
        while i < 2 {
            c ^= UInt8(truncatingIfNeeded: i == 0 ? rid >> 8 : rid)
            var k = 0
            while k < 8 { c = c & 0x80 != 0 ? (c << 1) ^ 0x07 : c << 1; k += 1 }
            i += 1
        }
        return c
    }

    /// True when stream IDs follow requester IDs one to one, which the
    /// controller does on its own.
    public static func isLinear(_ map: PCIHostIDMap) -> Bool {
        guard let e = map.entry(0) else { return true }
        return map.count == 1 && e.input == 0 && e.length >= 0x10000 && map.mask & 0xffff == 0xffff
    }

    /// Loads every requester ID of `map`. Stream IDs are stored relative
    /// to the first entry's and must lie within 256 of it.
    public static func load<R: RegisterAccess>(_ map: PCIHostIDMap, _ parf: inout R) -> DriverStatus {
        guard parf.apertureByteCount >= control + 4, let first = map.entry(0) else { return .invalidArgument }
        var total: UInt64 = 0, i = 0
        while let e = map.entry(i) {
            i += 1
            guard e.length > 0 else { continue }
            guard UInt64(e.input) + UInt64(e.length) <= 0x10000, e.output >= first.output,
                  UInt64(e.output - first.output) + UInt64(e.length) <= 256 else { return .invalidArgument }
            total += UInt64(e.length)
        }
        guard total > 0 else { return .invalidArgument }
        guard total <= 256 else { return .exhausted }

        var taken = [4 of UInt64](repeating: 0)
        func isTaken(_ s: Int) -> Bool { taken[s / 64] & (1 << UInt64(s % 64)) != 0 }
        func slot(_ s: Int) -> UInt64 { base + UInt64(s) * 4 }
        i = 0
        while i < 256 { parf.write32(0, slot(i)); i += 1 }

        // Fill every home slot first so that chains never displace one.
        var pass = 0
        while pass < 2 {
            i = 0
            while let e = map.entry(i) {
                i += 1
                var k: UInt32 = 0
                while k < e.length {
                    let rid = UInt16(e.input + k)
                    let entry = UInt32(rid) << 16 | (e.output - first.output + k) << 8
                    k += 1
                    let home = Int(hash(rid))
                    if pass == 0 {
                        if !isTaken(home) { taken[home / 64] |= 1 << UInt64(home % 64); parf.write32(entry, slot(home)) }
                        continue
                    }
                    if parf.read32(slot(home)) >> 16 == UInt32(rid) { continue }
                    var tail = home, hops = 0
                    while parf.read32(slot(tail)) & 0xff != 0 && hops < 256 { tail = Int(parf.read32(slot(tail)) & 0xff); hops += 1 }
                    // A next index of 0 ends a chain.
                    var s = home + 1
                    while s < 256 && isTaken(s) { s += 1 }
                    if s == 256 { s = 1; while s < 256 && isTaken(s) { s += 1 } }
                    guard s < 256 else { return .exhausted }
                    taken[s / 64] |= 1 << UInt64(s % 64)
                    parf.write32(entry, slot(s))
                    parf.modify32(slot(tail), set: UInt32(s))
                }
            }
            pass += 1
        }
        parf.modify32(control, clear: 1)
        return .success
    }

    /// The stream offset the table gives `rid`.
    public static func lookup<R: RegisterAccess>(_ rid: UInt16, _ parf: inout R) -> UInt8? {
        guard parf.apertureByteCount >= control + 4 else { return nil }
        var s = UInt64(hash(rid)), hops = 0
        while hops < 256 {
            let v = parf.read32(base + s * 4)
            if v >> 16 == UInt32(rid) { return UInt8(truncatingIfNeeded: v >> 8) }
            s = UInt64(v & 0xff)
            if s == 0 { return nil }
            hops += 1
        }
        return nil
    }
}
