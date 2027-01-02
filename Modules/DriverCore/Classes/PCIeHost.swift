/// Configuration access through an object kept at a stable address, for
/// controllers that hold state.
public struct PCIHostShared<B: PCIBusConfig>: PCIBusConfig {
    public let inner: UnsafeMutablePointer<B>
    public init(_ inner: UnsafeMutablePointer<B>) { self.inner = inner }
    public func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32 {
        inner.pointee.read32(bus: bus, device: device, function: function, offset: offset)
    }
    public func write32(_ v: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) {
        inner.pointee.write32(v, bus: bus, device: device, function: function, offset: offset)
    }
}

public struct PCIeBAR {
    public var kind = PCIHostWindow.Kind.none
    public var wide = false
    public var prefetchable = false
    public var assigned = false
    /// Adopted from firmware outside every host window and taken as
    /// identity mapped.
    public var outsideWindows = false
    public var bus: UInt64 = 0
    public var cpu: UInt64 = 0
    /// Zero when the size of an adopted BAR was not measured.
    public var size: UInt64 = 0
    /// The size, or an upper bound on it when unknown.
    public var bound: UInt64 = 0
    var pool: UInt8 = 0
    var narrowIO = false

    public init() {}

    public var range: MMIORange { assigned ? MMIORange(base: cpu, length: bound) : MMIORange() }
}

/// A forwarding window of a PCI-to-PCI bridge, in bus addresses.
public struct PCIeBridgeWindow {
    public var base: UInt64 = 0
    public var size: UInt64 = 0
    var align: UInt64 = 0
    public var isOpen: Bool { size > 0 }
    public func contains(_ a: UInt64) -> Bool { a >= base && a - base < size }
}

public struct PCIeDevice {
    public let location: PCIeLocation
    public let vendor: UInt16
    public let device: UInt16
    /// Class, subclass, and programming interface.
    public let classCode: UInt32
    public let revision: UInt8
    public let header: UInt8
    public var subsystem: UInt32 = 0
    public var interruptPin: UInt8 = 0
    /// Offset of the PCI Express capability, or 0.
    public var express: UInt16 = 0
    public var port = PCIeLink.Port.unknown
    /// Index of the bridge above, or -1 on the root bus.
    public var parent = -1
    public var depth = 0
    /// One past the last descendant.
    var end = 0
    var bars = [6 of PCIeBAR](repeating: PCIeBAR())
    public var secondary: UInt8 = 0
    public var subordinate: UInt8 = 0
    public var memoryWindow = PCIeBridgeWindow()
    public var prefetchWindow = PCIeBridgeWindow()
    public var ioWindow = PCIeBridgeWindow()
    var hasPrefetch = false, widePrefetch = false, hasIO = false, wideIO = false

    init(_ l: PCIeLocation, id: UInt32, classWord: UInt32, header: UInt8) {
        location = l; vendor = UInt16(truncatingIfNeeded: id); device = UInt16(id >> 16)
        classCode = classWord >> 8; revision = UInt8(truncatingIfNeeded: classWord); self.header = header
    }

    public var isBridge: Bool { header == 1 }
    public var barCount: Int { header == 0 ? 6 : header == 1 ? 2 : 0 }
    public func bar(_ i: Int) -> PCIeBAR { i >= 0 && i < 6 ? bars[i] : PCIeBAR() }

    /// The first assigned memory BAR.
    public var firstMemory: PCIeBAR? {
        var i = 0
        while i < 6 { if bars[i].assigned && bars[i].kind == .memory { return bars[i] }; i += 1 }
        return nil
    }

    func window(_ pool: UInt8) -> PCIeBridgeWindow { pool == 1 ? memoryWindow : pool == 2 ? prefetchWindow : ioWindow }
    mutating func setWindow(_ pool: UInt8, _ w: PCIeBridgeWindow) {
        if pool == 1 { memoryWindow = w } else if pool == 2 { prefetchWindow = w } else { ioWindow = w }
    }
}

public enum PCIHostMode: UInt8 {
    /// Number buses and assign every BAR afresh.
    case assign
    /// Read what firmware configured and write nothing.
    case adopt
    /// Keep firmware's layout but probe each BAR's size and restore it.
    case adoptMeasured
    /// Adopt when firmware left an endpoint BAR assigned, else assign.
    case automatic
}

public struct PCIHostOptions {
    public var mode = PCIHostMode.assign
    public var firstBus: UInt8 = 0
    public var lastBus: UInt8 = 255
    /// Place 64-bit BARs above 4 GiB even when they fit below.
    public var preferHigh = false
    /// Let non-prefetchable 64-bit BARs pass through a bridge's
    /// prefetchable window.
    public var relaxedPrefetch = false
    /// Leave the BARs of bridges on the root bus alone.
    public var skipRootBARs = false
    public var segment: UInt16 = 0
    public init(_ mode: PCIHostMode = .assign) { self.mode = mode }
}

/// Enumerates the functions behind one host bridge and places their BARs.
public struct PCIHost<B: PCIBusConfig> {
    public enum Step: UInt8 { case idle, scan, measure, place, ready }

    public var config: B
    public let windows: PCIHostWindows
    public var options: PCIHostOptions
    public var iommuMap = PCIHostIDMap()
    public var msiMap = PCIHostIDMap()
    public private(set) var devices: FixedList<PCIeDevice>
    public private(set) var step = Step.idle
    public private(set) var adopted = false
    /// BARs that found no address space.
    public private(set) var unplaced = 0
    /// Bridges left closed for lack of bus numbers or table space.
    public private(set) var skipped = 0
    /// The function involved in the latest problem.
    public private(set) var lastProblem: PCIeLocation?

    public static func storageBytes(devices n: Int) -> Int { MemoryLayout<PCIeDevice>.stride * min(max(n, 0), 65536) + 16 }

    public init(config: B, windows: PCIHostWindows = PCIHostWindows(), options: PCIHostOptions = PCIHostOptions(),
                storage: UnsafeMutableBufferPointer<PCIeDevice>) {
        self.config = config; self.windows = windows; self.options = options; devices = FixedList(storage)
    }

    public init?(config: B, windows: PCIHostWindows = PCIHostWindows(), options: PCIHostOptions = PCIHostOptions(),
                 capacity: Int = 64, arena: inout StorageArena) {
        guard capacity > 0, capacity <= 65536 else { return nil }
        let t = arena.table(PCIeDevice.self, capacity)
        guard t.count == capacity else { return nil }
        self.init(config: config, windows: windows, options: options, storage: t)
    }

    public var count: Int { devices.count }
    public func device(_ i: Int) -> PCIeDevice? { devices.at(i) }

    public func find(_ l: PCIeLocation) -> Int? { devices.firstIndex { $0.location == l } }
    public func find(vendor: UInt16, device: UInt16) -> Int? { devices.firstIndex { $0.vendor == vendor && $0.device == device } }
    /// The next function whose class matches under `mask`.
    public func find(classCode: UInt32, mask: UInt32 = 0xffffff, from start: Int = 0) -> Int? {
        var i = max(start, 0)
        while i < count { if devices[i].classCode & mask == classCode & mask { return i }; i += 1 }
        return nil
    }

    // MARK: Enumeration

    public mutating func enumerate() -> DriverStatus { enumerate(retry: { _ in false }) }

    /// Waits up to a second for functions that answer with a retry status.
    public mutating func enumerate<C: DriverClock>(clock: inout C) -> DriverStatus {
        var c = clock
        defer { clock = c }
        return enumerate(retry: { tries in
            guard tries < 50 else { return false }
            c.delay(microseconds: 20_000)
            return true
        })
    }

    mutating func enumerate(retry: (Int) -> Bool) -> DriverStatus {
        guard options.lastBus >= options.firstBus, devices.capacity > 0 else { return .invalidArgument }
        devices.removeAll(); unplaced = 0; skipped = 0; lastProblem = nil
        step = .scan
        adopted = options.mode != .assign
        scan(retry)
        if options.mode == .automatic && !firmwareAssigned() {
            adopted = false; devices.removeAll(); skipped = 0; lastProblem = nil
            scan(retry)
        }
        step = .measure
        var i = 0
        while i < count {
            if adopted {
                if options.mode == .adoptMeasured { measure(i) } else { peek(i) }
            } else if !(options.skipRootBARs && devices[i].isBridge && devices[i].parent < 0) {
                measure(i)
            }
            i += 1
        }
        step = .place
        if adopted { boundAdopted() } else { place() }
        step = .ready
        return skipped > 0 || unplaced > 0 ? .exhausted : .success
    }

    mutating func firmwareAssigned() -> Bool {
        var i = 0
        while i < count {
            let d = devices[i]
            i += 1
            guard d.header == 0 else { continue }
            var k = 0
            while k < 6 {
                let o = UInt16(0x10 + k * 4), v = config.read(d.location, o)
                k += 1
                if v & 1 != 0 { continue }
                var a = UInt64(v & ~0xf)
                if v & 6 == 4 && k < 6 { a |= UInt64(config.read(d.location, o + 4)) << 32; k += 1 }
                if a != 0 { return true }
            }
        }
        return false
    }

    struct Frame { var parent = -1; var bus: UInt8 = 0; var slot = 0; var last = 255; var multi = false }

    mutating func scan(_ retry: (Int) -> Bool) {
        var stack = [24 of Frame](repeating: Frame())
        stack[0] = Frame(bus: options.firstBus)
        var top = 0, nextBus = Int(options.firstBus) + 1
        while top >= 0 {
            let f = stack[top]
            if f.slot > f.last {
                if f.parent >= 0 {
                    devices[f.parent].end = count
                    if !adopted {
                        let sub = UInt8(nextBus - 1)
                        devices[f.parent].subordinate = sub
                        config.modify(devices[f.parent].location, 0x18, clear: 0xff0000, set: UInt32(sub) << 16)
                    }
                }
                top -= 1
                continue
            }
            let dev = UInt8(f.slot >> 3), fn = UInt8(f.slot & 7)
            let l = PCIeLocation(f.bus, dev, fn)
            var id = config.read(l, 0), tries = 0
            while id & 0xffff == 1 && retry(tries) { tries += 1; id = config.read(l, 0) }
            let v = id & 0xffff
            if v == 0xffff || v == 0 || v == 1 {
                if v == 1 { lastProblem = l }
                stack[top].slot = fn == 0 || !f.multi ? (f.slot | 7) + 1 : f.slot + 1
                continue
            }
            let hdr = UInt8(truncatingIfNeeded: config.read(l, 0xc) >> 16)
            if fn == 0 { stack[top].multi = hdr & 0x80 != 0 }
            stack[top].slot = stack[top].multi ? f.slot + 1 : (f.slot | 7) + 1
            guard !devices.isFull else { skipped += 1; lastProblem = l; continue }

            var d = PCIeDevice(l, id: id, classWord: config.read(l, 8), header: hdr & 0x7f)
            let i = count
            d.parent = f.parent; d.depth = top; d.end = i + 1
            d.interruptPin = config.read8(l, 0x3d)
            if d.header == 0 { d.subsystem = config.read(l, 0x2c) }
            if let c = config.capability(.express, l) {
                d.express = c
                d.port = PCIeLink.Port(rawValue: UInt8((config.read(l, c) >> 20) & 0xf)) ?? .unknown
            }
            if !adopted {
                config.setCommand(l, clear: 7)
                if d.express != 0 && d.express <= 0xf4 && f.parent >= 0 { inheritPayload(d) }
            }
            guard d.isBridge else { devices.append(d); continue }

            let buses = config.read(l, 0x18)
            var child: UInt8 = 0
            if adopted {
                child = UInt8(truncatingIfNeeded: buses >> 8)
                d.subordinate = UInt8(truncatingIfNeeded: buses >> 16)
                readWindows(&d)
                let limit = f.parent >= 0 ? devices[f.parent].subordinate : options.lastBus
                guard child > f.bus, child <= d.subordinate, d.subordinate <= limit else {
                    devices.append(d); continue
                }
            } else {
                probeWindows(&d)
                guard nextBus <= Int(options.lastBus), top + 1 < 24 else {
                    config.write(buses & 0xff00_0000, l, 0x18)
                    skipped += 1; lastProblem = l
                    devices.append(d); continue
                }
                child = UInt8(nextBus); nextBus += 1
                d.subordinate = options.lastBus
                config.write(buses & 0xff00_0000 | UInt32(options.lastBus) << 16 | UInt32(child) << 8 | UInt32(f.bus), l, 0x18)
            }
            d.secondary = child
            devices.append(d)
            guard top + 1 < 24 else { skipped += 1; lastProblem = l; continue }
            top += 1
            // A point-to-point link carries only device 0.
            let single = d.port == .rootPort || d.port == .downstream || d.port == .toExpress
            stack[top] = Frame(parent: i, bus: child, last: single ? 7 : 255)
        }
    }

    /// Keeps a function's payload size within what its parent uses.
    mutating func inheritPayload(_ d: PCIeDevice) {
        let p = devices[d.parent]
        guard p.express != 0, p.express <= 0xf4 else { return }
        let up = (config.read16(p.location, p.express + 8) >> 5) & 7
        let own = UInt16(config.read(d.location, d.express + 4) & 7)
        let ctl = config.read16(d.location, d.express + 8)
        let want = min(up, own)
        if (ctl >> 5) & 7 != want { config.writeControl(ctl & ~0x80e0 | want << 5, d.location, d.express + 8) }
    }

    // MARK: Bridge windows

    mutating func readWindows(_ d: inout PCIeDevice) {
        let l = d.location
        func span(_ lo: UInt64, _ hi: UInt64, _ g: UInt64) -> PCIeBridgeWindow {
            hi >= lo && hi <= UInt64.max - g ? PCIeBridgeWindow(base: lo, size: hi - lo + g) : PCIeBridgeWindow()
        }
        let m = UInt64(config.read(l, 0x20))
        d.memoryWindow = span((m & 0xfff0) << 16, (m >> 16 & 0xfff0) << 16, 1 << 20)
        let p = UInt64(config.read(l, 0x24))
        d.widePrefetch = p & 0xf == 1
        var lo = (p & 0xfff0) << 16, hi = (p >> 16 & 0xfff0) << 16
        if d.widePrefetch { lo |= UInt64(config.read(l, 0x28)) << 32; hi |= UInt64(config.read(l, 0x2c)) << 32 }
        d.hasPrefetch = p != 0
        if d.hasPrefetch { d.prefetchWindow = span(lo, hi, 1 << 20) }
        let io = UInt64(config.read(l, 0x1c) & 0xffff)
        d.wideIO = io & 0xf == 1
        d.hasIO = io != 0
        lo = (io & 0xf0) << 8; hi = (io >> 8 & 0xf0) << 8
        if d.wideIO { let u = UInt64(config.read(l, 0x30)); lo |= (u & 0xffff) << 16; hi |= u & 0xffff_0000 }
        if d.hasIO { d.ioWindow = span(lo, hi, 4096) }
    }

    mutating func probeWindows(_ d: inout PCIeDevice) {
        let l = d.location
        config.write(0x0000_fff0, l, 0x24)
        let p = config.read(l, 0x24)
        d.hasPrefetch = p & 0xfff0_fff0 == 0x0000_fff0
        d.widePrefetch = d.hasPrefetch && p & 0xf == 1
        config.write(0x00f0, l, 0x1c)
        let io = config.read(l, 0x1c) & 0xffff
        d.hasIO = io & 0xf0f0 == 0x00f0
        d.wideIO = d.hasIO && io & 0xf == 1
        programWindows(d)
    }

    mutating func programWindows(_ d: PCIeDevice) {
        let l = d.location
        func pair(_ w: PCIeBridgeWindow) -> UInt32 {
            guard w.isOpen else { return 0x0000_fff0 }
            let lo = UInt32(truncatingIfNeeded: w.base >> 16) & 0xfff0
            let hi = UInt32(truncatingIfNeeded: (w.base + w.size - 1) >> 16) & 0xfff0
            return hi << 16 | lo
        }
        config.write(pair(d.memoryWindow), l, 0x20)
        if d.hasPrefetch {
            let w = d.prefetchWindow
            if d.widePrefetch {
                config.write(w.isOpen ? UInt32(w.base >> 32) : 0xffff_ffff, l, 0x28)
                config.write(w.isOpen ? UInt32((w.base + w.size - 1) >> 32) : 0, l, 0x2c)
            }
            config.write(pair(w), l, 0x24)
        }
        if d.hasIO {
            let w = d.ioWindow
            let last = w.isOpen ? w.base + w.size - 1 : 0
            if d.wideIO { config.write(w.isOpen ? UInt32(last & 0xffff_0000) | UInt32(w.base >> 16) : 0x0000_ffff, l, 0x30) }
            config.write(w.isOpen ? UInt32((last >> 8) & 0xf0) << 8 | UInt32((w.base >> 8) & 0xf0) : 0x00f0, l, 0x1c)
        }
    }

    // MARK: BARs

    mutating func peek(_ i: Int) {
        let l = devices[i].location, n = devices[i].barCount
        var k = 0
        while k < n {
            let o = UInt16(0x10 + k * 4), v = config.read(l, o)
            var b = PCIeBAR()
            if v & 1 != 0 {
                b.kind = .io; b.bus = UInt64(v & ~3)
            } else {
                b.kind = .memory; b.prefetchable = v & 8 != 0; b.bus = UInt64(v & ~0xf)
                if v & 6 == 4 && k + 1 < n { b.wide = true; b.bus |= UInt64(config.read(l, o + 4)) << 32 }
            }
            if b.bus != 0 && v != 0xffff_ffff { b.assigned = true; devices[i].bars[k] = b }
            k += b.wide ? 2 : 1
        }
    }

    mutating func measure(_ i: Int) {
        let l = devices[i].location, n = devices[i].barCount
        guard n > 0 else { return }
        let cmd = config.command(l)
        config.writeControl(cmd & ~3, l, 4)
        var k = 0
        while k < n {
            let o = UInt16(0x10 + k * 4), v = config.read(l, o)
            config.write(0xffff_ffff, l, o)
            let m = config.read(l, o)
            config.write(v, l, o)
            var b = PCIeBAR()
            var mask: UInt64
            if m == 0 || m == 0xffff_ffff { k += 1; continue }
            if m & 1 != 0 {
                b.kind = .io; b.bus = UInt64(v & ~3)
                mask = UInt64(m & ~3)
                b.narrowIO = m >> 16 == 0
            } else {
                b.kind = .memory; b.prefetchable = m & 8 != 0; b.bus = UInt64(v & ~0xf)
                mask = UInt64(m & ~0xf)
                if m & 6 == 4 {
                    guard k + 1 < n else { break }
                    let h = config.read(l, o + 4)
                    config.write(0xffff_ffff, l, o + 4)
                    mask |= UInt64(config.read(l, o + 4)) << 32
                    config.write(h, l, o + 4)
                    b.wide = true; b.bus |= UInt64(h) << 32
                }
            }
            b.size = mask & (~mask &+ 1)
            b.bound = b.size
            if b.size != 0 && b.size <= 1 << 60 {
                b.assigned = adopted && b.bus != 0
                if !adopted { b.bus = 0 }
                devices[i].bars[k] = b
            }
            k += b.wide ? 2 : 1
        }
        config.writeControl(cmd, l, 4)
    }

    /// Learns the sizes of one adopted function's BARs. Decoding is off
    /// briefly and every register is put back.
    public mutating func measureDevice(_ i: Int) -> DriverStatus {
        guard let d = devices.at(i) else { return .invalidArgument }
        guard adopted else { return .success }
        var k = 0
        while k < 6 { devices[i].bars[k] = PCIeBAR(); k += 1 }
        measure(i)
        boundAdopted()
        return d.barCount > 0 ? .success : .unsupported
    }

    mutating func boundAdopted() {
        var i = 0
        while i < count {
            var k = 0
            while k < 6 {
                var b = devices[i].bars[k]
                defer { k += 1 }
                guard b.assigned else { continue }
                var room = b.size
                if room == 0 {
                    // A BAR is aligned to its own size.
                    room = min(b.bus & (~b.bus &+ 1), 1 << 40)
                    let p = devices[i].parent
                    if p >= 0 {
                        var pool: UInt8 = 1
                        while pool <= 3 {
                            let w = devices[p].window(pool)
                            if (pool == 3) == (b.kind == .io) && w.contains(b.bus) { room = min(room, w.base + w.size - b.bus) }
                            pool += 1
                        }
                    }
                    var j = 0
                    while j < count {
                        var q = 0
                        while q < 6 {
                            let o = devices[j].bars[q]
                            if o.assigned && o.kind == b.kind && o.bus > b.bus { room = min(room, o.bus - b.bus) }
                            q += 1
                        }
                        j += 1
                    }
                }
                if let w = windows.find(b.bus, kind: b.kind) {
                    if b.size == 0 { room = min(room, w.end - b.bus) }
                    b.cpu = w.cpu + (b.bus - w.bus)
                } else {
                    b.cpu = b.bus; b.outsideWindows = windows.count > 0
                }
                b.bound = min(room, UInt64.max - b.cpu)
                devices[i].bars[k] = b
            }
            i += 1
        }
    }

    // MARK: Placement

    func canGoHigh(_ i: Int, _ b: PCIeBAR) -> Bool {
        guard b.kind == .memory, b.wide else { return false }
        var p = devices[i].parent
        if p >= 0 && !b.prefetchable && !options.relaxedPrefetch { return false }
        while p >= 0 { if !devices[p].widePrefetch { return false }; p = devices[p].parent }
        return true
    }

    func canGoIO(_ i: Int) -> Bool {
        var p = devices[i].parent
        while p >= 0 { if !devices[p].hasIO { return false }; p = devices[p].parent }
        return true
    }

    func pool(_ n: UInt8) -> (start: UInt64, end: UInt64) {
        let w = n == 1 ? windows.low : n == 2 ? windows.high : windows.io
        guard w.isValid else { return (0, 0) }
        // Address 0 reads as unassigned, and low ports are legacy ones.
        let start = max(w.bus, n == 3 ? 0x1000 : 0x10000)
        let end = n == 3 ? min(w.end, 1 << 32) : w.end
        return start < end ? (start, end) : (0, 0)
    }

    mutating func place() {
        let low = pool(1), high = pool(2)
        let hasLow = low.end > 0, hasHigh = high.end > 0
        var i = 0
        while i < count {
            var k = 0
            while k < 6 {
                let b = devices[i].bars[k]
                var p: UInt8 = 0
                if b.kind == .io { p = canGoIO(i) ? 3 : 0 }
                else if b.kind == .memory {
                    let up = hasHigh && canGoHigh(i, b)
                    p = up && (options.preferHigh || !hasLow || b.size > low.end - low.start) ? 2 : hasLow ? 1 : 0
                }
                devices[i].bars[k].pool = p
                k += 1
            }
            i += 1
        }
        if hasHigh && hasLow {
            var rounds = 0
            while rounds < 256 && demand(1) > low.end {
                rounds += 1
                // Spill the largest movable BAR.
                var bi = -1, bk = 0, best: UInt64 = 0
                i = 0
                while i < count {
                    var k = 0
                    while k < 6 {
                        let b = devices[i].bars[k]
                        if b.pool == 1 && b.size > best && b.size <= high.end - high.start && canGoHigh(i, b) { bi = i; bk = k; best = b.size }
                        k += 1
                    }
                    i += 1
                }
                guard bi >= 0 else { break }
                devices[bi].bars[bk].pool = 2
            }
        }
        var p: UInt8 = 1
        while p <= 3 {
            let r = pool(p)
            _ = demand(p)
            _ = layout(-1, p, r.start, r.end, commit: true)
            p += 1
        }
        i = 0
        while i < count {
            let l = devices[i].location
            var k = 0
            while k < 6 {
                let b = devices[i].bars[k]
                if b.kind != .none {
                    let o = UInt16(0x10 + k * 4)
                    if b.assigned {
                        config.write(UInt32(truncatingIfNeeded: b.bus), l, o)
                        if b.wide { config.write(UInt32(b.bus >> 32), l, o + 4) }
                        var back = UInt64(config.read(l, o) & (b.kind == .io ? ~3 : ~0xf))
                        if b.wide { back |= UInt64(config.read(l, o + 4)) << 32 }
                        if back != b.bus { devices[i].bars[k].assigned = false; unplaced += 1; lastProblem = l }
                    } else if b.kind != .io || pool(3).end > 0 {
                        // I/O ports are optional where the host offers none.
                        unplaced += 1; lastProblem = l
                    }
                }
                k += 1
            }
            let d = devices[i]
            if d.isBridge && d.secondary != 0 {
                programWindows(d)
                var on: UInt16 = 0
                if d.memoryWindow.isOpen || d.prefetchWindow.isOpen || d.firstMemory != nil { on |= 2 }
                if d.ioWindow.isOpen { on |= 1 }
                if on != 0 { config.setCommand(l, set: on) }
            }
            i += 1
        }
    }

    /// Sizes every bridge window for one pool and returns where the root
    /// layout would end.
    mutating func demand(_ p: UInt8) -> UInt64 {
        let g: UInt64 = p == 3 ? 4096 : 1 << 20
        var i = count - 1
        while i >= 0 {
            if devices[i].isBridge {
                var w = PCIeBridgeWindow()
                let used = layout(i, p, 0, UInt64.max, commit: false)
                if used > 0 {
                    w.size = Bytes.alignUp(used, g) ?? UInt64.max
                    w.align = max(g, widest(i, p))
                }
                devices[i].setWindow(p, w)
            }
            i -= 1
        }
        return layout(-1, p, pool(p).start, UInt64.max, commit: false)
    }

    /// Calls `body` for each item directly on the bus below `parent`.
    /// Item 6 is a child bridge's window.
    func each(_ parent: Int, _ p: UInt8, _ body: (Int, Int, UInt64, UInt64) -> Void) {
        var i = parent + 1
        let end = parent < 0 ? count : devices[parent].end
        while i < end {
            var k = 0
            while k < 6 {
                let b = devices[i].bars[k]
                if b.pool == p { body(i, k, b.size, b.size) }
                k += 1
            }
            if devices[i].isBridge {
                let w = devices[i].window(p)
                if w.size > 0 { body(i, 6, w.size, w.align) }
            }
            i = devices[i].end
        }
    }

    func widest(_ parent: Int, _ p: UInt8) -> UInt64 {
        var a: UInt64 = 0
        each(parent, p) { _, _, _, al in a = max(a, al) }
        return a
    }

    /// Packs one bus, strictest alignment first, which leaves no gaps
    /// inside an aligned window.
    mutating func layout(_ parent: Int, _ p: UInt8, _ start: UInt64, _ end: UInt64, commit: Bool) -> UInt64 {
        var cursor = start
        var a = widest(parent, p)
        let host = p == 1 ? windows.low : p == 2 ? windows.high : windows.io
        let table = devices
        while a > 0 {
            var next: UInt64 = 0
            each(parent, p) { i, k, size, al in
                if al < a { next = max(next, al); return }
                guard al == a else { return }
                guard let at = Bytes.alignUp(cursor, a), size <= UInt64.max - at else {
                    if !commit { cursor = UInt64.max }
                    return
                }
                if !commit { cursor = at + size; return }
                var limit = end
                if p == 3 {
                    if k < 6 && table[i].bars[k].narrowIO { limit = min(limit, 0x10000) }
                    if k == 6 && !table[i].wideIO { limit = min(limit, 0x10000) }
                }
                guard at + size <= limit else {
                    if k == 6 { table[i].setWindow(p, PCIeBridgeWindow()) }
                    return
                }
                cursor = at + size
                if k == 6 {
                    var w = table[i].window(p); w.base = at; table[i].setWindow(p, w)
                } else {
                    table[i].bars[k].bus = at
                    table[i].bars[k].cpu = host.cpu + (at - host.bus)
                    table[i].bars[k].assigned = true
                }
            }
            a = next
        }
        if commit {
            var i = parent + 1
            let stop = parent < 0 ? count : devices[parent].end
            while i < stop {
                let w = devices[i].window(p)
                if devices[i].isBridge && w.size > 0 {
                    _ = layout(i, p, w.base, w.base + w.size, commit: true)
                    // Trim what a dropped item left unused.
                    var top: UInt64 = w.base
                    each(i, p) { j, k, size, _ in
                        if k == 6 { top = max(top, devices[j].window(p).base + size) }
                        else if devices[j].bars[k].assigned { top = max(top, devices[j].bars[k].bus + size) }
                    }
                    let g: UInt64 = p == 3 ? 4096 : 1 << 20
                    var t = w
                    t.size = min(w.size, Bytes.alignUp(top - w.base, g) ?? w.size)
                    devices[i].setWindow(p, t)
                }
                i = devices[i].end
            }
        }
        return cursor
    }

    // MARK: Use

    /// Turns on decoding and bus mastering here and on every bridge above.
    public mutating func enable(_ i: Int, busMaster: Bool = true) -> DriverStatus {
        guard let d = devices.at(i) else { return .invalidArgument }
        guard config.isPresent(d.location) else { lastProblem = d.location; return .notReady }
        var on: UInt16 = busMaster ? 4 : 0, k = 0
        while k < 6 {
            let b = d.bars[k]
            if b.assigned { on |= b.kind == .io ? 1 : 2 }
            k += 1
        }
        if d.isBridge { on |= 2 }
        var p = d.parent
        while p >= 0 { config.setCommand(devices[p].location, set: on); p = devices[p].parent }
        config.setCommand(d.location, set: on)
        return config.command(d.location) & on == on ? .success : .fault
    }

    /// Moves a function to D0. Leaving D3hot may reset it, so its BARs are
    /// written back where they changed.
    public mutating func powerUp<C: DriverClock>(_ i: Int, clock: inout C) -> DriverStatus {
        guard let d = devices.at(i) else { return .invalidArgument }
        let l = d.location
        guard let state = config.powerState(l), state != 0 else { return .success }
        var saved = [6 of UInt32](repeating: 0), k = 0
        while k < d.barCount { saved[k] = config.read(l, UInt16(0x10 + k * 4)); k += 1 }
        let s = config.powerUp(l, clock: &clock)
        guard s == .success else { lastProblem = l; return s }
        k = 0
        while k < d.barCount {
            let o = UInt16(0x10 + k * 4)
            if config.read(l, o) != saved[k] { config.write(saved[k], l, o) }
            k += 1
        }
        return .success
    }

    public mutating func disable(_ i: Int) -> DriverStatus {
        guard let d = devices.at(i) else { return .invalidArgument }
        config.setCommand(d.location, clear: 7)
        return .success
    }

    public mutating func link(_ i: Int) -> PCIeLink? {
        guard let d = devices.at(i) else { return nil }
        return config.link(d.location)
    }

    /// Turns off link power saving on the path to this function.
    public mutating func disableLinkPower(_ i: Int) {
        var p = i
        while let d = devices.at(p) { config.disableLinkPower(d.location); p = d.parent }
    }

    /// The requester ID the root complex sees. Conventional bridges
    /// substitute their own.
    public func requester(_ i: Int) -> PCIeLocation? {
        guard let d = devices.at(i) else { return nil }
        var r = d.location, p = d.parent
        while p >= 0 {
            let b = devices[p]
            if b.express == 0 { r = b.location }
            else if b.port == .toPCI { r = PCIeLocation(b.secondary) }
            p = b.parent
        }
        return r
    }

    public func streamID(_ i: Int) -> PCIHostIDMap.Target? { requester(i).flatMap { iommuMap.translate($0) } }
    public func msiID(_ i: Int) -> PCIHostIDMap.Target? { requester(i).flatMap { msiMap.translate($0) } }

    public func descriptor(_ i: Int, coherent: Bool = true) -> DeviceDescriptor? {
        guard let d = devices.at(i) else { return nil }
        var dma = DMARequirements(translation: .identity, coherent: coherent)
        if let s = streamID(i) { dma.translation = .iommu; dma.streamID = s.id }
        var irq = InterruptRoute()
        if let m = msiID(i) { irq = InterruptRoute(domain: .message, number: m.id, trigger: .edgeRising, controller: m.target) }
        return HardwareCatalog.classified(DeviceDescriptor(
            identity: .pci(vendor: d.vendor, device: d.device, classCode: d.classCode),
            registers: d.firstMemory?.range ?? MMIORange(), interrupt: irq, dma: dma,
            location: UInt64(options.segment) << 16 | UInt64(d.location.requester)))
    }

    public func write(_ w: inout TextWriter) {
        var i = 0
        while i < count {
            let d = devices[i]
            i += 1
            w.text("pci "); d.location.write(&w); w.byte(32)
            w.hexDigits(UInt64(d.vendor), digits: 4); w.byte(58); w.hexDigits(UInt64(d.device), digits: 4)
            w.kv("class", hex: UInt64(d.classCode))
            if d.isBridge { w.kv("bus", UInt64(d.secondary)); w.kv("last", UInt64(d.subordinate)) }
            var k = 0
            while k < 6 {
                let b = d.bars[k]
                if b.kind != .none {
                    w.text(b.kind == .io ? " io" : " bar"); w.decimal(UInt64(k)); w.byte(61)
                    if b.assigned { w.hex(b.cpu); w.byte(43); w.hex(b.bound) } else { w.text("none") }
                }
                k += 1
            }
            w.byte(10)
        }
    }
}
