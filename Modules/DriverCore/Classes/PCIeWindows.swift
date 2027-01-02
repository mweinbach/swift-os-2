/// One range a host bridge forwards between the CPU and the bus.
public struct PCIHostWindow: Equatable {
    public enum Kind: UInt8 { case none, io, memory }
    public var kind: Kind
    public var bus: UInt64
    public var cpu: UInt64
    public var length: UInt64
    public var wide: Bool
    public var prefetchable: Bool

    public init(_ kind: Kind = .none, bus: UInt64 = 0, cpu: UInt64? = nil, length: UInt64 = 0,
                wide: Bool = false, prefetchable: Bool = false) {
        self.kind = kind; self.bus = bus; self.cpu = cpu ?? bus; self.length = length
        self.wide = wide; self.prefetchable = prefetchable
    }

    public var isValid: Bool {
        kind != .none && length > 0 && length <= UInt64.max - bus && length <= UInt64.max - cpu
    }
    public var end: UInt64 { bus &+ length }
    public var isIdentity: Bool { bus == cpu }

    public func contains(_ a: UInt64, _ n: UInt64 = 1) -> Bool {
        isValid && a >= bus && n <= length && a - bus <= length - n
    }

    public func cpuAddress(_ a: UInt64) -> UInt64? { contains(a) ? cpu + (a - bus) : nil }
}

/// The forwarding windows of one host bridge.
public struct PCIHostWindows {
    var slots = [6 of PCIHostWindow](repeating: PCIHostWindow())
    public private(set) var count = 0

    public init() {}

    /// Decodes a device tree `ranges` property.
    public init?(ranges: UnsafeRawBufferPointer, parentCells: Int = 2, sizeCells: Int = 2) {
        guard parentCells >= 1, parentCells <= 2, sizeCells >= 1, sizeCells <= 2 else { return nil }
        let stride = (3 + parentCells + sizeCells) * 4
        guard ranges.count % stride == 0 else { return nil }
        func cells(_ o: Int, _ n: Int) -> UInt64 {
            n == 1 ? UInt64(Bytes.r32be(ranges, o)) : UInt64(Bytes.r32be(ranges, o)) << 32 | UInt64(Bytes.r32be(ranges, o + 4))
        }
        var o = 0
        while o < ranges.count {
            let hi = Bytes.r32be(ranges, o), space = (hi >> 24) & 3
            let w = PCIHostWindow(space == 1 ? .io : .memory, bus: cells(o + 4, 2), cpu: cells(o + 12, parentCells),
                                  length: cells(o + 12 + parentCells * 4, sizeCells), wide: space == 3,
                                  prefetchable: hi & (1 << 30) != 0)
            o += stride
            if space == 0 || w.length == 0 { continue }
            guard add(w) else { return nil }
        }
    }

    @discardableResult
    public mutating func add(_ w: PCIHostWindow) -> Bool {
        guard w.isValid, count < 6 else { return false }
        slots[count] = w; count += 1
        return true
    }

    public subscript(_ i: Int) -> PCIHostWindow { i >= 0 && i < count ? slots[i] : PCIHostWindow() }

    public func find(_ a: UInt64, _ n: UInt64 = 1, kind: PCIHostWindow.Kind = .memory) -> PCIHostWindow? {
        var i = 0
        while i < count {
            if slots[i].kind == kind && slots[i].contains(a, n) { return slots[i] }
            i += 1
        }
        return nil
    }

    /// The part of the largest memory window below 4 GiB.
    public var low: PCIHostWindow {
        var best = PCIHostWindow(), i = 0
        while i < count {
            var w = slots[i]; i += 1
            guard w.kind == .memory, w.bus < 1 << 32 else { continue }
            if w.end > 1 << 32 { w.length = (1 << 32) - w.bus }
            let better = best.kind == .none || (best.prefetchable && !w.prefetchable)
                || (best.prefetchable == w.prefetchable && w.length > best.length)
            if better { best = w }
        }
        return best
    }

    /// The part of the largest memory window above 4 GiB.
    public var high: PCIHostWindow {
        var best = PCIHostWindow(), i = 0
        while i < count {
            var w = slots[i]; i += 1
            guard w.kind == .memory, w.end > 1 << 32 else { continue }
            if w.bus < 1 << 32 {
                let cut = (1 << 32) - w.bus
                w.bus += cut; w.cpu += cut; w.length -= cut
            }
            if w.length > best.length { best = w }
        }
        return best
    }

    /// Device addresses inside `range` that no memory window covers. A
    /// transfer aimed at another function's registers may never reach the
    /// IOMMU. Takes the lowest gap that holds `need` bytes, else the largest.
    public func dmaAperture(within range: MMIORange, need: UInt64) -> MMIORange {
        guard range.isValid else { return range }
        let top = range.base + range.length
        var at = range.base, best = MMIORange()
        while at < top {
            var next = top, i = 0
            while i < count {
                let w = slots[i]
                i += 1
                guard w.kind == .memory, w.end > at else { continue }
                if w.bus <= at { at = w.end; next = at; break }
                next = min(next, w.bus)
            }
            if next > at {
                let gap = MMIORange(base: at, length: next - at)
                if gap.length >= need { return gap }
                if gap.length > best.length { best = gap }
                at = next
            }
        }
        return best.isValid ? best : range
    }

    public var io: PCIHostWindow {
        var i = 0
        while i < count { if slots[i].kind == .io { return slots[i] }; i += 1 }
        return PCIHostWindow()
    }
}

/// Translation of requester IDs through `iommu-map` or `msi-map`.
public struct PCIHostIDMap {
    public struct Entry: Equatable {
        public var input: UInt32
        public var target: UInt32
        public var output: UInt32
        /// Second specifier cell, such as an SMMUv2 mask.
        public var extra: UInt32
        public var length: UInt32
        public init(input: UInt32, target: UInt32, output: UInt32, extra: UInt32 = 0, length: UInt32) {
            self.input = input; self.target = target; self.output = output; self.extra = extra; self.length = length
        }
    }

    public struct Target: Equatable {
        /// Phandle of the IOMMU or interrupt controller.
        public var target: UInt32
        public var id: UInt32
        public var extra: UInt32
    }

    let table: UnsafeRawBufferPointer
    let single: Entry?
    public let cells: Int
    public let mask: UInt32

    /// An absent map.
    public init() { table = Bytes.empty; single = nil; cells = 1; mask = 0xffff_ffff }

    /// One range, as an ACPI IORT gives it.
    public init(_ e: Entry, mask: UInt32 = 0xffff_ffff) { table = Bytes.empty; single = e; cells = 1; self.mask = mask }

    /// `cells` is the target's `#iommu-cells` or `#msi-cells`.
    public init?(_ property: UnsafeRawBufferPointer, mask: UInt32 = 0xffff_ffff, cells: Int = 1) {
        guard cells >= 1, cells <= 4, property.count % 4 == 0 else { return nil }
        var n = cells
        // Older trees use one cell for a two-cell SMMU.
        if cells == 2 && property.count > 0 && property.count % 16 == 0 {
            var o = 0, legacy = true
            while o < property.count {
                if Bytes.r32be(property, o + 4) != Bytes.r32be(property, 4) || Bytes.r32be(property, o + 12) != 1 { legacy = false; break }
                o += 16
            }
            if legacy { n = 1 }
        }
        let stride = (3 + n) * 4
        guard property.count % stride == 0 else { return nil }
        table = property; single = nil; self.cells = n; self.mask = mask
        var i = 0
        while let e = entry(i) {
            guard e.input & ~mask == 0, e.target != 0, UInt64(e.output) + UInt64(e.length) <= 1 << 32,
                  UInt64(e.input) + UInt64(e.length) <= 1 << 32 else { return nil }
            i += 1
        }
    }

    var stride: Int { (3 + cells) * 4 }
    public var count: Int { single != nil ? 1 : table.count / stride }
    public var isEmpty: Bool { count == 0 }

    public func entry(_ i: Int) -> Entry? {
        guard i >= 0, i < count else { return nil }
        if let s = single { return s }
        let o = i * stride
        return Entry(input: Bytes.r32be(table, o), target: Bytes.r32be(table, o + 4), output: Bytes.r32be(table, o + 8),
                     extra: cells > 1 ? Bytes.r32be(table, o + 12) : 0, length: Bytes.r32be(table, o + stride - 4))
    }

    public func translate(_ id: UInt32) -> Target? {
        let m = id & mask
        var i = 0
        while let e = entry(i) {
            i += 1
            guard m >= e.input, m - e.input < e.length else { continue }
            guard cells == 1 || e.length == 1 else { return nil }
            return Target(target: e.target, id: e.output &+ (m - e.input), extra: e.extra)
        }
        return nil
    }

    public func translate(_ l: PCIeLocation) -> Target? { translate(UInt32(l.requester)) }
}
