// GICv3 interrupt translation service and LPIs.

/// Encodings of ITS commands. The fourth word is always zero.
public enum GICITSCommand {
    public typealias Words = (UInt64, UInt64, UInt64)
    private static func op(_ c: UInt64, _ dev: UInt32) -> UInt64 { c | UInt64(dev) << 32 }
    private static func target(_ t: UInt64) -> UInt64 { t & 0x000f_ffff_ffff_0000 }

    /// `eventBits` is at least 1.
    public static func mapDevice(_ dev: UInt32, table: UInt64, eventBits: Int, valid: Bool = true) -> Words {
        (op(0x08, dev), UInt64(max(eventBits, 1) - 1) & 0x1f, (table & 0x000f_ffff_ffff_ff00) | (valid ? 1 << 63 : 0))
    }
    /// `target` is a redistributor address, or a processor number << 16.
    public static func mapCollection(_ c: UInt16, target t: UInt64, valid: Bool = true) -> Words {
        (0x09, 0, UInt64(c) | target(t) | (valid ? 1 << 63 : 0))
    }
    public static func mapEvent(_ dev: UInt32, _ event: UInt32, line: UInt32, collection: UInt16) -> Words {
        (op(0x0a, dev), UInt64(event) | UInt64(line) << 32, UInt64(collection))
    }
    public static func move(_ dev: UInt32, _ event: UInt32, collection: UInt16) -> Words { (op(0x01, dev), UInt64(event), UInt64(collection)) }
    public static func raise(_ dev: UInt32, _ event: UInt32) -> Words { (op(0x03, dev), UInt64(event), 0) }
    public static func clear(_ dev: UInt32, _ event: UInt32) -> Words { (op(0x04, dev), UInt64(event), 0) }
    public static func invalidate(_ dev: UInt32, _ event: UInt32) -> Words { (op(0x0c, dev), UInt64(event), 0) }
    public static func invalidateAll(_ c: UInt16) -> Words { (0x0d, 0, UInt64(c)) }
    public static func discard(_ dev: UInt32, _ event: UInt32) -> Words { (op(0x0f, dev), UInt64(event), 0) }
    public static func sync(target t: UInt64) -> Words { (0x05, 0, target(t)) }
}

public struct GICITSOptions {
    /// LPI identifier width, 14 to 16. 14 gives 8192 LPIs.
    public var idBits = 14
    public var priority: UInt8 = 0xa0
    /// Ask for cacheable, shareable tables. Hardware may still refuse.
    public var coherent = true
    /// Caps the device ID width. Nil covers what the hardware offers, up
    /// to 24 bits.
    public var deviceBits: Int?
    public var maxDevices = 64
    public var maxCollections = 32
    public init() {}
}

/// One ITS together with the LPI tables of the redistributors it targets.
/// `regs` covers the ITS control frame; `redistributors` covers a region
/// of redistributor frames whose physical base is `redistributorBase`.
public struct GICITS<Regs: SMMUWideAccess, Memory: DeviceDMA, Clock: DriverClock>: IRQChip {
    public enum Step: UInt8 { case idle, probe, quiesce, tables, commandQueue, properties, enable, redistributor, collection, ready, command, stopped }

    private struct Collection { var offset: UInt64; var target: UInt64; var pending: DMABuffer }
    private struct Device { var allocation: MSIAllocation; var table: DMABuffer; var bits: Int; var collection: UInt16 }

    public static var firstLine: UInt32 { 8192 }
    private static var queueBytes: Int { 4096 }
    private static var limit: UInt64 { 1 << 48 }

    public var regs: Regs
    public var redistributors: Regs
    public var memory: Memory
    public var clock: Clock
    public let base: UInt64
    public let redistributorBase: UInt64
    public let options: GICITSOptions
    public private(set) var step = Step.idle
    public private(set) var lastStatus = DriverStatus.success
    public private(set) var lastError: UInt64 = 0
    public private(set) var typer: UInt64 = 0
    public private(set) var deviceBits = 0
    public private(set) var eventBits = 0
    public private(set) var indirect = false
    public private(set) var tablePageBytes = 0
    public private(set) var idBits = 14
    /// The ITS or a redistributor declined shareable access. `memory`
    /// must then flush caches in `syncForDevice`.
    public private(set) var nonCoherent = false
    public private(set) var wedged = false

    private var queue: DMABuffer?
    private var writer = 0
    private var properties: DMABuffer?
    private var deviceTable: DMABuffer?
    private var deviceLimit: UInt64 = 0
    private var perLeaf: UInt64 = 1
    private var collectionLimit = 0
    private var owned: FixedList<DMABuffer>
    private var collections: FixedList<Collection>
    private var devices: FixedList<Device>
    private var lines: MSIAllocator
    private var running = false
    private var enabled = false

    /// `base` is the physical address of the ITS. `distributorType` is
    /// GICD_TYPER when known.
    public init?(regs: Regs, base: UInt64, redistributors: Regs, redistributorBase: UInt64, memory: Memory, clock: Clock,
                 distributorType: UInt32? = nil, options: GICITSOptions = GICITSOptions(), arena: inout StorageArena) {
        guard regs.apertureByteCount >= 0x10000, redistributors.apertureByteCount >= 0x100,
              options.idBits >= 14, options.idBits <= 16, options.maxDevices > 0, options.maxDevices <= 4096,
              options.maxCollections > 0, options.maxCollections <= 1024 else { return nil }
        var bits = options.idBits
        var count: UInt32
        if let t = distributorType {
            let width = Int((t >> 19) & 0x1f) + 1
            guard t & (1 << 17) != 0, width >= 14 else { return nil }
            bits = min(bits, width)
        }
        count = (UInt32(1) << UInt32(bits)) - 8192
        if let t = distributorType, (t >> 11) & 0x1f != 0 { count = min(count, UInt32(1) << (((t >> 11) & 0x1f) + 1)) }
        self.regs = regs; self.base = base; self.redistributors = redistributors
        self.redistributorBase = redistributorBase; self.memory = memory; self.clock = clock; self.options = options
        idBits = bits
        owned = FixedList(arena.table(DMABuffer.self, 8 + options.maxDevices))
        collections = FixedList(arena.table(Collection.self, options.maxCollections))
        devices = FixedList(arena.table(Device.self, options.maxDevices))
        lines = MSIAllocator(base: 8192, capacity: count, doorbell: base &+ 0x10040,
                             storage: arena.table(MSIAllocation.self, options.maxDevices))
        guard !arena.exhausted else { return nil }
    }

    /// Physical address devices write to raise an interrupt.
    public var doorbell: UInt64 { base &+ 0x10040 }
    public var collectionCount: Int { collections.count }
    public var lineCapacity: UInt32 { lines.capacity }

    private mutating func fail(_ s: DriverStatus, _ raw: UInt64 = 0) -> DriverStatus {
        lastStatus = s; lastError = raw
        return s
    }

    private mutating func take(_ n: Int, _ align: Int = 4096) -> DMABuffer? {
        memory.ioptAllocate(n, alignment: align, below: Self.limit)
    }

    // MARK: Bring-up

    /// Sets up the ITS and, when given, the first target redistributor.
    /// If only that redistributor fails, the ITS stays up and another
    /// may be added.
    public mutating func start(redistributor offset: UInt64? = 0) -> DriverStatus {
        guard step == .idle else { return .busy }
        step = .probe
        typer = regs.load64(8)
        guard typer & 1 != 0, typer != .max else { return fail(.unsupported, typer) }
        eventBits = Int((typer >> 8) & 0x1f) + 1
        deviceBits = min(Int((typer >> 13) & 0x1f) + 1, max(1, options.deviceBits ?? 24))
        deviceLimit = UInt64(1) << UInt64(deviceBits)
        collectionLimit = Int((typer >> 24) & 0xff)

        step = .quiesce
        var s = quiesce()
        guard s == .success else { return s }
        step = .tables
        s = buildTables()
        if s == .success { step = .commandQueue; s = buildQueue() }
        if s == .success { step = .properties; s = buildProperties() }
        guard s == .success else { releaseAll(); return s }
        step = .enable
        regs.barrier()
        regs.write32(regs.read32(0) | 1, 0)
        enabled = true
        running = true
        step = .ready
        if let offset { return addRedistributor(offset: offset) }
        return .success
    }

    private mutating func quiesce() -> DriverStatus {
        let c = regs.read32(0)
        if c & 1 == 0 && c & (1 << 31) != 0 { return .success }
        regs.write32(c & ~3, 0)
        var r = regs, k = clock
        var v: UInt32 = 0
        let ok = SMMUWait.until(&k) { v = r.read32(0); return v & (1 << 31) != 0 }
        regs = r; clock = k
        return ok ? .success : fail(.timedOut, UInt64(v))
    }

    /// Programs a GITS base register, falling back to uncached access when
    /// the hardware drops shareability.
    private mutating func program(_ o: UInt64, _ value: UInt64) -> UInt64 {
        let attrs: UInt64 = 7 << 59 | 3 << 10
        var v = value | 1 << 63 | (options.coherent ? 7 << 59 | 1 << 10 : 1 << 59)
        regs.store64(v, o)
        var got = regs.load64(o)
        if options.coherent && got & (3 << 10) == 0 {
            nonCoherent = true
            v = (v & ~attrs) | 1 << 59
            regs.store64(v, o)
            got = regs.load64(o)
        }
        return got
    }

    private mutating func buildTables() -> DriverStatus {
        var i = 0
        while i < 8 {
            let o = 0x100 + UInt64(i) * 8
            i += 1
            let raw = regs.load64(o)
            let type = (raw >> 56) & 7
            guard type == 1 || type == 2 || type == 4 else {
                if raw & (1 << 63) != 0 { regs.store64(raw & ~(3 << 62), o) }
                continue
            }
            let fixed = raw & (0x7 << 56 | 0x1f << 48)
            let entry = Int((raw >> 48) & 0x1f) + 1
            // Prefer 64 KiB pages; some parts fix the size.
            var code: UInt64 = 2
            while true {
                regs.store64(fixed | code << 8, o)
                if (regs.load64(o) >> 8) & 3 == code { break }
                guard code > 0 else { return fail(.unsupported, raw) }
                code -= 1
            }
            let page = 4096 << Int(code * 2)
            var pages = 1, two = false
            if type == 1 {
                let ids = UInt64(1) << UInt64(deviceBits)
                let flat = ids * UInt64(entry)
                if flat > UInt64(page * 2) {
                    regs.store64(fixed | code << 8 | 1 << 62, o)
                    two = regs.load64(o) & (1 << 62) != 0
                }
                var need = flat
                if two {
                    perLeaf = UInt64(1) << UInt64(63 - UInt64(page / entry).leadingZeroBitCount)
                    need = ((ids + perLeaf - 1) / perLeaf) * 8
                }
                // Flat tables stop at 1 MiB unless the caller asked for more.
                let cap = two || options.deviceBits != nil ? 256 : max(1, (1 << 20) / page)
                pages = Int(min((need + UInt64(page) - 1) / UInt64(page), UInt64(cap)))
                let bytes = UInt64(pages * page)
                deviceLimit = min(ids, two ? bytes / 8 * perLeaf : bytes / UInt64(entry))
                indirect = two
                tablePageBytes = page
            } else if type == 4 {
                collectionLimit = max(collectionLimit, page / entry)
            }
            // Virtual CPU tables get one page; they are never used.
            guard let b = take(pages * page, page) else { return fail(.exhausted) }
            owned.append(b)
            if type == 1 { deviceTable = b }
            let want = b.device | fixed | code << 8 | UInt64(pages - 1) | (two ? 1 << 62 : 0)
            let got = program(o, want)
            let care: UInt64 = 0xc000_ffff_ffff_f3ff
            guard (got ^ (want | 1 << 63)) & care == 0 else { return fail(.fault, got) }
        }
        return .success
    }

    private mutating func buildQueue() -> DriverStatus {
        guard let q = take(Self.queueBytes, 0x10000) else { return fail(.exhausted) }
        queue = q
        writer = 0
        let got = program(0x80, q.device)
        guard got & (1 << 63) != 0, got & 0x000f_ffff_ffff_f000 == q.device else { return fail(.fault, got) }
        regs.store64(0, 0x88)
        return .success
    }

    private var idleProperty: UInt8 { options.priority & 0xfc | 2 }

    private mutating func buildProperties() -> DriverStatus {
        let n = (1 << idBits) - 8192
        guard let p = take(n) else { return fail(.exhausted) }
        p.cpu.baseAddress!.initializeMemory(as: UInt8.self, repeating: idleProperty, count: n)
        memory.syncForDevice(p)
        properties = p
        return .success
    }

    private mutating func releaseAll() {
        var i = 0
        while i < 8 {
            let o = 0x100 + UInt64(i) * 8, v = regs.load64(o)
            if v & (1 << 63) != 0 { regs.store64(v & ~(3 << 62), o) }
            i += 1
        }
        if let q = queue { regs.store64(0, 0x80); memory.free(q) }
        if let p = properties { memory.free(p) }
        i = 0
        while i < owned.count { memory.free(owned[i]); i += 1 }
        owned.removeAll()
        queue = nil; properties = nil; deviceTable = nil
    }

    // MARK: Redistributors

    /// Offset of the redistributor frame for an affinity packed as in
    /// GICR_TYPER[63:32].
    public mutating func findRedistributor(affinity: UInt32, stride: UInt64 = 0) -> UInt64? {
        var o: UInt64 = 0
        while o + 0x100 <= redistributors.apertureByteCount {
            let t = redistributors.load64(o + 8)
            if UInt32(t >> 32) == affinity { return o }
            if t & 0x10 != 0 { return nil }
            o += stride >= 0x20000 ? stride : (t & 2 != 0 ? 0x40000 : 0x20000)
        }
        return nil
    }

    private mutating func disableLPIs(_ o: UInt64) -> DriverStatus {
        let c = redistributors.read32(o)
        guard c & 1 != 0 else { return .success }
        redistributors.write32(c & ~1, o)
        redistributors.barrier()
        var r = redistributors, k = clock
        var v: UInt32 = 0
        let ok = SMMUWait.until(&k) { v = r.read32(o); return v & 8 == 0 }
        redistributors = r; clock = k
        guard ok else { return fail(.timedOut, UInt64(v)) }
        // Some implementations never let LPIs be turned off again.
        return v & 1 == 0 ? .success : fail(.busy, UInt64(v))
    }

    private mutating func programLPI(_ o: UInt64, _ value: UInt64) -> UInt64 {
        var v = value | (options.coherent ? 7 << 7 | 1 << 10 : 1 << 7)
        redistributors.store64(v, o)
        var got = redistributors.load64(o)
        if options.coherent && got & (3 << 10) == 0 {
            nonCoherent = true
            v = value | 1 << 7
            redistributors.store64(v, o)
            got = redistributors.load64(o)
        }
        return got
    }

    /// Enables LPIs on the redistributor at `offset` in the region and
    /// maps a collection to it. Collections are numbered in call order.
    public mutating func addRedistributor(offset o: UInt64) -> DriverStatus {
        guard running, let p = properties else { return .notReady }
        guard o & 0xffff == 0, o <= redistributors.apertureByteCount - 0x100 else { return .invalidArgument }
        guard collections.firstIndex({ $0.offset == o }) == nil else { return .busy }
        guard !collections.isFull, collections.count < collectionLimit else { return fail(.exhausted) }
        step = .redistributor
        let t = redistributors.load64(o + 8)
        guard t & 1 != 0 else { return fail(.unsupported, t) }
        var s = disableLPIs(o)
        guard s == .success else { return s }
        guard let pending = take(max(0x10000, (1 << idBits) / 8), 0x10000) else { return fail(.exhausted) }
        let prop = programLPI(o + 0x70, p.device | UInt64(idBits - 1))
        // Bit 62 tells the GIC the pending table is already zero.
        let pend = programLPI(o + 0x78, pending.device | 1 << 62)
        guard prop & 0x000f_ffff_ffff_f000 == p.device, pend & 0x000f_ffff_ffff_0000 == pending.device else {
            memory.free(pending)
            return fail(.fault, prop & 0x000f_ffff_ffff_f000 == p.device ? pend : prop)
        }
        redistributors.barrier()
        redistributors.write32(redistributors.read32(o) | 1, o)
        let target = typer & (1 << 19) != 0 ? redistributorBase &+ o : ((t >> 8) & 0xffff) << 16
        let id = UInt16(collections.count)
        collections.append(Collection(offset: o, target: target, pending: pending))
        step = .collection
        s = run(GICITSCommand.mapCollection(id, target: target), sync: target)
        if s == .success { s = run(GICITSCommand.invalidateAll(id), sync: target) }
        if s == .success { step = .ready }
        return s
    }

    // MARK: Commands

    private mutating func push(_ c: GICITSCommand.Words, _ q: DMABuffer) {
        Bytes.ioptStore(c.0, q.cpu, writer); Bytes.ioptStore(c.1, q.cpu, writer + 8)
        Bytes.ioptStore(c.2, q.cpu, writer + 16); Bytes.ioptStore(0, q.cpu, writer + 24)
        memory.ioptSync(q, writer, 32)
        writer = (writer + 32) % Self.queueBytes
    }

    private mutating func drain() -> DriverStatus {
        guard !wedged else { return .fault }
        regs.barrier()
        regs.store64(UInt64(writer), 0x88)
        var r = regs, k = clock
        let want = UInt64(writer)
        var v: UInt64 = 0
        let ok = SMMUWait.until(&k) { v = r.load64(0x90); return v & 1 != 0 || v & 0xfffe0 == want }
        regs = r; clock = k
        if ok && v & 1 == 0 { return .success }
        wedged = true; step = .command
        return fail(ok ? .fault : .timedOut, v)
    }

    private mutating func run(_ c: GICITSCommand.Words, sync target: UInt64? = nil) -> DriverStatus {
        guard let q = queue, running else { return .notReady }
        guard !wedged else { return .fault }
        push(c, q)
        if let target { push(GICITSCommand.sync(target: target), q) }
        return drain()
    }

    /// Issues the same kind of command for every event of a device.
    private mutating func each(_ d: Device, _ make: (UInt32) -> GICITSCommand.Words) -> DriverStatus {
        guard let q = queue, running else { return .notReady }
        guard !wedged else { return .fault }
        var e: UInt32 = 0, batch = 0
        while e < d.allocation.count {
            push(make(e), q)
            e += 1; batch += 1
            if batch == 64 { let s = drain(); guard s == .success else { return s }; batch = 0 }
        }
        return run(GICITSCommand.sync(target: collections[Int(d.collection)].target))
    }

    // MARK: Devices

    private mutating func ensureDevice(_ id: UInt32) -> DriverStatus {
        guard UInt64(id) < deviceLimit else { return .invalidArgument }
        guard indirect, let t = deviceTable else { return .success }
        let o = Int(UInt64(id) / perLeaf) * 8
        if Bytes.ioptLoad(t.cpu, o) & (1 << 63) != 0 { return .success }
        guard !owned.isFull, let leaf = take(tablePageBytes, tablePageBytes) else { return fail(.exhausted) }
        owned.append(leaf)
        regs.barrier()
        Bytes.ioptStore(leaf.device | 1 << 63, t.cpu, o)
        memory.ioptSync(t, o, 8)
        return .success
    }

    private func find(_ id: UInt32) -> Int? { devices.firstIndex { $0.allocation.device == id } }

    private func locate(_ line: UInt32) -> (Int, UInt32)? {
        guard let i = devices.firstIndex({ line >= $0.allocation.firstLine && line - $0.allocation.firstLine < $0.allocation.count })
        else { return nil }
        return (i, line - devices[i].allocation.firstLine)
    }

    private mutating func setProperty(_ line: UInt32, _ count: UInt32, on: Bool) {
        guard let p = properties else { return }
        let o = Int(line - 8192)
        var i = 0
        while i < Int(count) { p.cpu[o + i] = idleProperty | (on ? 1 : 0); i += 1 }
        memory.ioptSync(p, o, Int(count))
    }

    /// Maps `count` consecutive events of `device`, starting at event 0,
    /// onto fresh LPIs delivered through `collection`.
    public mutating func allocate(device: UInt32, count: UInt32, collection: Int = 0, enabled on: Bool = true) -> MSIAllocation? {
        guard running, !wedged else { if !wedged { lastStatus = .notReady }; return nil }
        guard count > 0, count <= 2048, collection >= 0, collection < collections.count else { _ = fail(.invalidArgument); return nil }
        guard find(device) == nil else { _ = fail(.busy); return nil }
        var bits = 1
        while UInt32(1) << UInt32(bits) < count { bits += 1 }
        guard bits <= eventBits else { _ = fail(.invalidArgument); return nil }
        var s = ensureDevice(device)
        guard s == .success else { lastStatus = s; return nil }
        guard let a = lines.allocate(device: device, count: count) else { _ = fail(.exhausted); return nil }
        let size = max(256, (Int((typer >> 4) & 0xf) + 1) << bits)
        guard let itt = take(size, 256) else { _ = lines.free(device: device); _ = fail(.exhausted); return nil }
        let d = Device(allocation: a, table: itt, bits: bits, collection: UInt16(collection))
        setProperty(a.firstLine, count, on: on)
        s = run(GICITSCommand.mapDevice(device, table: itt.device, eventBits: bits))
        if s == .success {
            s = each(d) { GICITSCommand.mapEvent(device, $0, line: a.firstLine + $0, collection: d.collection) }
        }
        if s == .success { s = each(d) { GICITSCommand.invalidate(device, $0) } }
        // On failure the queue is wedged and the table stays allocated.
        guard s == .success else { return nil }
        devices.append(d)
        return a
    }

    public func allocation(device: UInt32) -> MSIAllocation? { find(device).map { devices[$0].allocation } }

    /// The write that raises event `index`. Behind an SMMU, pass it
    /// through `SMMUStreamDMA.mapDoorbell`.
    public func message(device: UInt32, index: UInt32 = 0) -> MSIMessage? {
        allocation(device: device).flatMap { lines.message($0, index) }
    }

    public mutating func release(device: UInt32) -> DriverStatus {
        guard let i = find(device) else { return .invalidArgument }
        let d = devices[i]
        setProperty(d.allocation.firstLine, d.allocation.count, on: false)
        var s = each(d) { GICITSCommand.discard(device, $0) }
        if s == .success { s = run(GICITSCommand.mapDevice(device, table: d.table.device, eventBits: d.bits, valid: false)) }
        guard s == .success else { return s }
        memory.free(d.table)
        _ = lines.free(device: device)
        devices.swapRemove(i)
        return .success
    }

    /// Moves all of a device's interrupts to another collection.
    public mutating func retarget(device: UInt32, collection: Int) -> DriverStatus {
        guard let i = find(device), collection >= 0, collection < collections.count else { return .invalidArgument }
        let old = collections[Int(devices[i].collection)].target
        devices[i].collection = UInt16(collection)
        let s = each(devices[i]) { GICITSCommand.move(device, $0, collection: UInt16(collection)) }
        return s == .success ? run(GICITSCommand.sync(target: old)) : s
    }

    private mutating func command(_ line: UInt32, _ make: (UInt32, UInt32) -> GICITSCommand.Words) -> DriverStatus {
        guard let (i, e) = locate(line) else { return .invalidArgument }
        return run(make(devices[i].allocation.device, e), sync: collections[Int(devices[i].collection)].target)
    }

    /// Raises an LPI from software, for self-tests.
    public mutating func trigger(line: UInt32) -> DriverStatus { command(line) { GICITSCommand.raise($0, $1) } }
    public mutating func clear(line: UInt32) -> DriverStatus { command(line) { GICITSCommand.clear($0, $1) } }

    public func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus {
        guard locate(line) != nil else { return .invalidArgument }
        return trigger == .edgeRising || trigger == .unspecified ? .success : .unsupported
    }

    public mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        guard locate(line) != nil else { return .invalidArgument }
        setProperty(line, 1, on: !masked)
        return command(line) { GICITSCommand.invalidate($0, $1) }
    }

    /// An `IRQChip` handle for `IRQDispatcher`, sharing this instance.
    public static func chip(_ p: UnsafeMutablePointer<GICITS>) -> GICITSChip<Regs, Memory, Clock> { GICITSChip(its: p) }

    /// Stops the ITS and turns LPIs off. Memory is kept if the hardware
    /// will not let go of it.
    public mutating func stop() -> DriverStatus {
        guard enabled else { return .notReady }
        while devices.count > 0 && !wedged {
            let s = release(device: devices[0].allocation.device)
            guard s == .success else { break }
        }
        var s = quiesce()
        guard s == .success else { return s }
        running = false; enabled = false; step = .stopped
        var i = 0
        while i < devices.count { memory.free(devices[i].table); i += 1 }
        devices.removeAll()
        var kept = false
        i = 0
        while i < collections.count {
            let c = disableLPIs(collections[i].offset)
            if c == .success { memory.free(collections[i].pending) } else { kept = true; s = c }
            i += 1
        }
        collections.removeAll()
        if kept { properties = nil }
        releaseAll()
        return s
    }

    public func describe(_ w: inout TextWriter) {
        w.text("its"); w.kv("step", UInt64(step.rawValue)); w.kv("status", lastStatus.label)
        w.kv("err", hex: lastError); w.kv("typer", hex: typer); w.kv("devbits", deviceBits)
        w.kv("indirect", indirect ? 1 : 0); w.kv("collections", collections.count); w.kv("devices", devices.count)
        w.byte(10)
    }
}

public struct GICITSChip<Regs: SMMUWideAccess, Memory: DeviceDMA, Clock: DriverClock>: IRQChip {
    public let its: UnsafeMutablePointer<GICITS<Regs, Memory, Clock>>
    public func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus { its.pointee.configure(line: line, trigger: trigger) }
    public func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus { its.pointee.setMasked(line: line, masked) }
}
