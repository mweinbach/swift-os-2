// AArch64 translation tables for I/O masters: 4 KiB granule, 2 MiB blocks.

extension Bytes {
    /// Single-access 64-bit transfers for descriptors a walker may read
    /// while they change.
    static func ioptLoad(_ b: UnsafeMutableRawBufferPointer, _ o: Int) -> UInt64 {
        guard fits(b.count, at: o, length: 8), let p = b.baseAddress else { return 0 }
        guard (Int(bitPattern: p) &+ o) & 7 == 0 else { return r64(frozen(b), o) }
        return UInt64(littleEndian: p.load(fromByteOffset: o, as: UInt64.self))
    }

    static func ioptStore(_ v: UInt64, _ b: UnsafeMutableRawBufferPointer, _ o: Int) {
        guard fits(b.count, at: o, length: 8), let p = b.baseAddress else { return }
        guard (Int(bitPattern: p) &+ o) & 7 == 0 else { w64(v, b, o); return }
        p.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt64.self)
    }
}

/// Table memory straight from a `DMABackend`, kept below `limit`.
public struct IOPageTableBackend<Backend: DMABackend>: DeviceDMA {
    public var backend: Backend
    public let coherent: Bool
    public var limit: UInt64

    public init(_ backend: Backend, coherent: Bool, limit: UInt64 = 1 << 48) {
        self.backend = backend; self.coherent = coherent; self.limit = limit
    }

    public mutating func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        guard bytes > 0, alignment > 0 else { return nil }
        guard var b = backend.allocate(bytes: UInt64(bytes), alignment: UInt64(alignment), below: limit) else { return nil }
        b.device = b.physical
        if !coherent { backend.clean(b); backend.invalidate(b) }
        return b
    }
    public mutating func free(_ b: DMABuffer) { backend.free(b) }
    public mutating func syncForDevice(_ b: DMABuffer) { if !coherent { backend.clean(b) } }
    public mutating func syncForCPU(_ b: DMABuffer) { if !coherent { backend.invalidate(b) } }
}

extension DeviceDMA {
    /// Zeroed, aligned memory that lies below `limit` and is visible to the
    /// device.
    mutating func ioptAllocate(_ bytes: Int, alignment: Int = 4096, below limit: UInt64) -> DMABuffer? {
        let align = max(alignment, 64)
        guard bytes > 0, let b = allocate(bytes: bytes, alignment: align) else { return nil }
        let n = UInt64(bytes)
        guard b.length >= n, b.cpu.baseAddress != nil, b.device & UInt64(align - 1) == 0,
              Int(bitPattern: b.cpu.baseAddress) & 7 == 0, b.device < limit, n <= limit - b.device else {
            free(b)
            return nil
        }
        syncForDevice(b)
        return b
    }

    mutating func ioptSync(_ b: DMABuffer, _ offset: Int, _ n: Int) {
        if let s = b.slice(offset, n) { syncForDevice(s) }
    }
}

public enum IOPageTableStage: UInt8 { case one = 1, two = 2 }

public enum IOPageTableMemory: UInt8 {
    /// Normal memory, not cached. Right for masters that do not snoop.
    case uncached
    /// Normal write-back memory, inner shareable. For coherent masters.
    case cached
    /// Device-nGnRE, for registers such as an MSI doorbell.
    case device
}

public struct IOPageTableAttributes: Equatable {
    public var access: IOMMUAccess
    public var memory: IOPageTableMemory
    public var executable: Bool
    /// Stage 1 only: restricts access to privileged transactions.
    public var privileged: Bool

    public init(_ access: IOMMUAccess = .readWrite, memory: IOPageTableMemory = .uncached,
                executable: Bool = false, privileged: Bool = false) {
        self.access = access; self.memory = memory; self.executable = executable; self.privileged = privileged
    }
}

public struct IOPageTableConfig: Equatable {
    public var stage: IOPageTableStage
    public var inputBits: Int
    public var outputBits: Int
    /// The walker snoops CPU caches.
    public var coherentWalk: Bool
    /// Covers the top of the address space, for TTBR1.
    public var upperHalf: Bool
    public var allowBlocks: Bool
    /// Attributes used when a mapping names only its access rights.
    public var memory: IOPageTableMemory
    public var executable: Bool

    public init(stage: IOPageTableStage = .one, inputBits: Int = 40, outputBits: Int = 40, coherentWalk: Bool = true,
                upperHalf: Bool = false, allowBlocks: Bool = true, memory: IOPageTableMemory = .uncached,
                executable: Bool = false) {
        self.stage = stage; self.inputBits = inputBits; self.outputBits = outputBits
        self.coherentWalk = coherentWalk; self.upperHalf = upperHalf; self.allowBlocks = allowBlocks
        self.memory = memory; self.executable = executable
    }

    /// Output width for a three-bit size code. Unknown codes read as 48.
    public static func bits(code: UInt32) -> Int {
        switch code {
        case 0: return 32
        case 1: return 36
        case 2: return 40
        case 3: return 42
        case 4: return 44
        default: return 48
        }
    }

    /// Size code for the widest supported output not above `bits`.
    public static func code(bits: Int) -> UInt32 {
        var c: UInt32 = 5
        while c > 0 && Self.bits(code: c) > bits { c -= 1 }
        return c
    }

    public var isValid: Bool {
        guard inputBits >= 25, inputBits <= 48, outputBits >= 32,
              Self.bits(code: Self.code(bits: outputBits)) == outputBits else { return false }
        if stage == .two { return !upperHalf && inputBits <= outputBits }
        return true
    }

    /// First lookup level. A stage-2 walk cannot start at level 0 when the
    /// output is 40 or 42 bits wide, so it concatenates level-1 tables.
    public var startLevel: Int {
        let level = 3 - (inputBits - 12 - 1) / 9
        return stage == .two && level == 0 && outputBits <= 42 ? 1 : level
    }

    public var rootEntries: Int { 1 << (inputBits - (12 + 9 * (3 - startLevel))) }
    public var size: UInt64 { UInt64(1) << UInt64(inputBits) }
    public var base: UInt64 { upperHalf ? 0 &- size : 0 }
    public var outputLimit: UInt64 { UInt64(1) << UInt64(outputBits) }

    /// Cacheability and shareability of walks, in TCR positions.
    var walkBits: UInt32 { coherentWalk ? 0x3500 : 0x2000 }
    public var sizeField: UInt32 { UInt32(64 - inputBits) }
    public var outputCode: UInt32 { Self.code(bits: outputBits) }

    /// T0SZ, IRGN0, ORGN0, SH0, and TG0 of TCR_EL1.
    public var tcr0: UInt32 { sizeField | walkBits }
    /// The same fields for TTBR1, where a 4 KiB granule is encoded as 2.
    public var tcr1: UInt32 { (sizeField | walkBits | 0x8000) << 16 }
    /// T0SZ through PS of VTCR_EL2.
    public var vtcr: UInt32 { sizeField | UInt32(2 - startLevel) << 6 | walkBits | outputCode << 16 }
    public static var mair: UInt64 { 0xf404_ff44 }

    func encode(_ a: IOPageTableAttributes) -> UInt64? {
        guard a.access.bits != 0, a.access.bits & ~3 == 0 else { return nil }
        var d: UInt64 = 1 << 10
        d |= a.memory == .cached ? 3 << 8 : 2 << 8
        if !a.executable || a.memory == .device { d |= 3 << 53 }
        if stage == .one {
            // Stage 1 has no write-only encoding; writes imply reads.
            d |= 1 << 11
            if !a.privileged { d |= 1 << 6 }
            if a.access == .read { d |= 1 << 7 }
            d |= UInt64(a.memory.rawValue) << 2
        } else {
            d |= UInt64(a.access.bits) << 6
            switch a.memory {
            case .uncached: d |= 0x5 << 2
            case .cached: d |= 0xf << 2
            case .device: d |= 0x1 << 2
            }
        }
        return d
    }

    func decode(_ d: UInt64) -> IOPageTableAttributes {
        var a = IOPageTableAttributes(executable: d & (3 << 53) == 0)
        if stage == .one {
            a.access = d & (1 << 7) != 0 ? .read : .readWrite
            a.privileged = d & (1 << 6) == 0
            a.memory = IOPageTableMemory(rawValue: UInt8((d >> 2) & 7)) ?? .uncached
        } else {
            a.access = IOMMUAccess(bits: UInt8((d >> 6) & 3))
            switch (d >> 2) & 0xf {
            case 0xf: a.memory = .cached
            case 0x1: a.memory = .device
            default: a.memory = .uncached
            }
        }
        return a
    }
}

public struct IOPageTableMapping: Equatable {
    public var address: UInt64
    public var physical: UInt64
    /// Size of the leaf: 4 KiB or 2 MiB.
    public var leafSize: UInt64
    public var attributes: IOPageTableAttributes
}

/// Bookkeeping for one table page. Opaque to callers.
public struct IOPageTableRecord {
    var buffer: DMABuffer
    var owner: UInt64
}

/// One address space. Copies share their tables, so keep a single owner.
/// Intermediate tables stay allocated until `teardown`, which lets the
/// caller defer TLB invalidation.
public struct IOPageTable<Memory: DeviceDMA> {
    public static var pageBytes: UInt64 { 4096 }
    public static var blockBytes: UInt64 { 2 << 20 }
    static var addressMask: UInt64 { 0x0000_ffff_ffff_f000 }

    public var memory: Memory
    public private(set) var config: IOPageTableConfig
    private let records: UnsafeMutableBufferPointer<IOPageTableRecord>
    private var ownedRecords: DMABuffer?
    private var rootBuffer: DMABuffer
    private var hint = 0
    public private(set) var tableCount = 0
    public private(set) var mappedBytes: UInt64 = 0
    public private(set) var live = true

    /// Records for up to `capacity` table pages come from `arena`.
    public init?(memory: Memory, config: IOPageTableConfig = IOPageTableConfig(),
                 arena: inout StorageArena, capacity: Int = 512) {
        guard config.isValid, capacity > 0, capacity <= 1 << 20 else { return nil }
        let r = arena.table(IOPageTableRecord.self, capacity)
        guard r.count == capacity else { return nil }
        self.init(memory: memory, config: config, records: r)
    }

    /// Shares zeroed `records` with other tables.
    init?(memory: Memory, config: IOPageTableConfig, records: UnsafeMutableBufferPointer<IOPageTableRecord>) {
        guard config.isValid, records.count > 0 else { return nil }
        var m = memory
        let n = max(4096, config.rootEntries * 8)
        guard let root = m.ioptAllocate(n, alignment: n, below: config.outputLimit) else { return nil }
        self.memory = m; self.config = config; self.records = records; rootBuffer = root
        guard claim(root) else { self.memory.free(root); return nil }
    }

    /// Keeps the records in one extra page from `memory`, enough for about
    /// a hundred tables.
    public init?(memory: Memory, config: IOPageTableConfig = IOPageTableConfig()) {
        guard config.isValid else { return nil }
        var m = memory
        let n = max(4096, config.rootEntries * 8)
        guard let root = m.ioptAllocate(n, alignment: n, below: config.outputLimit) else { return nil }
        guard let page = m.ioptAllocate(4096, below: UInt64.max), let p = page.cpu.baseAddress else { m.free(root); return nil }
        Bytes.zero(page.cpu)
        let count = 4096 / MemoryLayout<IOPageTableRecord>.stride
        records = UnsafeMutableBufferPointer(start: p.bindMemory(to: IOPageTableRecord.self, capacity: count), count: count)
        self.memory = m; self.config = config; rootBuffer = root; ownedRecords = page
        _ = claim(root)
    }

    /// Address of the root table, as written to TTBR.
    public var root: UInt64 { rootBuffer.device }

    public mutating func setDefaultMemory(_ m: IOPageTableMemory) { config.memory = m }
    public mutating func setDefaultExecutable(_ on: Bool) { config.executable = on }

    // MARK: Records

    private var tag: UInt64 { rootBuffer.device | 1 }

    private mutating func claim(_ b: DMABuffer) -> Bool {
        var k = 0
        while k < records.count {
            let i = (hint + k) % records.count
            if records[i].owner == 0 {
                records.baseAddress!.advanced(by: i).initialize(to: IOPageTableRecord(buffer: b, owner: tag))
                hint = i
                tableCount += 1
                return true
            }
            k += 1
        }
        return false
    }

    private func find(_ address: UInt64) -> DMABuffer? {
        let t = tag
        if hint < records.count, records[hint].owner == t, records[hint].buffer.device == address { return records[hint].buffer }
        var i = 0
        while i < records.count {
            if records[i].owner == t && records[i].buffer.device == address { return records[i].buffer }
            i += 1
        }
        return nil
    }

    private mutating func grow() -> DMABuffer? {
        guard let b = memory.ioptAllocate(4096, below: config.outputLimit) else { return nil }
        guard claim(b) else { memory.free(b); return nil }
        return b
    }

    // MARK: Walking

    private func shift(_ level: Int) -> UInt64 { UInt64(12 + 9 * (3 - level)) }
    private func span(_ level: Int) -> UInt64 { UInt64(1) << shift(level) }
    private func slot(_ offset: UInt64, _ level: Int) -> Int {
        let i = offset >> shift(level)
        return Int(level == config.startLevel ? i : i & 511) * 8
    }

    /// Offset of `address` inside this table's half.
    private func offset(_ address: UInt64, _ length: UInt64) -> UInt64? {
        guard address >= config.base, length > 0 else { return nil }
        let o = address - config.base
        return o < config.size && length <= config.size - o ? o : nil
    }

    private func valid(_ address: UInt64, _ length: UInt64) -> UInt64? {
        (address | length) & 0xfff == 0 ? offset(address, length) : nil
    }

    private struct Leaf { var table: DMABuffer; var slot: Int; var level: Int; var entry: UInt64 }

    /// Descends to the leaf or the first empty slot covering `o`.
    private func walk(_ o: UInt64) -> Leaf {
        var t = rootBuffer, level = config.startLevel
        while true {
            let s = slot(o, level), e = Bytes.ioptLoad(t.cpu, s)
            if level == 3 || e & 3 != 3 { return Leaf(table: t, slot: s, level: level, entry: e) }
            guard let next = find(e & Self.addressMask) else { return Leaf(table: t, slot: s, level: level, entry: 0) }
            t = next; level += 1
        }
    }

    private func isLeaf(_ l: Leaf) -> Bool { l.level == 3 ? l.entry & 3 == 3 : l.entry & 3 == 1 }

    // MARK: Operations

    public mutating func map(_ address: UInt64, to physical: UInt64, length: UInt64,
                             access: IOMMUAccess = .readWrite) -> DriverStatus {
        map(address, to: physical, length: length,
            attributes: IOPageTableAttributes(access, memory: config.memory, executable: config.executable))
    }

    /// Maps the whole range or nothing. An existing mapping in the range
    /// yields `.busy`.
    public mutating func map(_ address: UInt64, to physical: UInt64, length: UInt64,
                             attributes: IOPageTableAttributes) -> DriverStatus {
        guard live else { return .notReady }
        guard let start = valid(address, length), physical & 0xfff == 0, physical < config.outputLimit,
              length <= config.outputLimit - physical, let bits = config.encode(attributes) else { return .invalidArgument }
        let end = start + length
        var o = start
        while o < end {
            let l = walk(o)
            if isLeaf(l) { return .busy }
            o = (o & ~(span(l.level) - 1)) + span(l.level)
        }
        o = start
        while o < end {
            let pa = physical + (o - start)
            var t = rootBuffer, level = config.startLevel
            while true {
                let s = slot(o, level)
                if level == 3 {
                    var k = s
                    let first = k
                    var p = pa
                    while k < 4096 && o < end {
                        Bytes.ioptStore(p | bits | 3, t.cpu, k)
                        k += 8; o += 4096; p += 4096
                    }
                    memory.ioptSync(t, first, k - first)
                    break
                }
                let e = Bytes.ioptLoad(t.cpu, s)
                if level == 2 && config.allowBlocks && e == 0 && (o | pa) & (Self.blockBytes - 1) == 0
                    && end - o >= Self.blockBytes {
                    Bytes.ioptStore(pa | bits | 1, t.cpu, s)
                    memory.ioptSync(t, s, 8)
                    o += Self.blockBytes
                    break
                }
                if e & 3 == 3, let next = find(e & Self.addressMask) {
                    t = next
                } else {
                    guard let next = grow() else {
                        if o > start { clear(start, o) }
                        return .exhausted
                    }
                    Bytes.ioptStore(next.device | 3, t.cpu, s)
                    memory.ioptSync(t, s, 8)
                    t = next
                }
                level += 1
            }
        }
        mappedBytes += length
        return .success
    }

    /// Removes a fully mapped range. The range may not cut through a 2 MiB
    /// block; splitting one safely needs a TLB invalidation in between.
    public mutating func unmap(_ address: UInt64, length: UInt64) -> DriverStatus {
        guard live else { return .notReady }
        guard let start = valid(address, length) else { return .invalidArgument }
        let end = start + length
        var o = start
        while o < end {
            let l = walk(o)
            guard isLeaf(l) else { return .invalidArgument }
            let n = span(l.level)
            guard o & (n - 1) == 0, end - o >= n else { return .invalidArgument }
            o += n
        }
        clear(start, end)
        mappedBytes -= length
        return .success
    }

    private mutating func clear(_ start: UInt64, _ end: UInt64) {
        var o = start
        while o < end {
            let l = walk(o)
            if l.level == 3 {
                var k = l.slot
                while k < 4096 && o < end { Bytes.ioptStore(0, l.table.cpu, k); k += 8; o += 4096 }
                memory.ioptSync(l.table, l.slot, k - l.slot)
            } else {
                if l.entry != 0 { Bytes.ioptStore(0, l.table.cpu, l.slot); memory.ioptSync(l.table, l.slot, 8) }
                o = (o & ~(span(l.level) - 1)) + span(l.level)
            }
        }
    }

    public func lookup(_ address: UInt64) -> IOPageTableMapping? {
        guard live, let o = offset(address, 1) else { return nil }
        let l = walk(o)
        guard isLeaf(l) else { return nil }
        let n = span(l.level)
        return IOPageTableMapping(address: address, physical: (l.entry & Self.addressMask & ~(n - 1)) | (o & (n - 1)),
                                  leafSize: n, attributes: config.decode(l.entry))
    }

    public func translate(_ address: UInt64) -> UInt64? { lookup(address)?.physical }

    /// The first leaf at or after `address`, reported at its start.
    public func nextMapping(from address: UInt64) -> IOPageTableMapping? {
        guard live else { return nil }
        var o = address < config.base ? 0 : address - config.base
        while o < config.size {
            let l = walk(o)
            let n = span(l.level)
            o &= ~(n - 1)
            if isLeaf(l) { return lookup(config.base + o) }
            o += n
        }
        return nil
    }

    /// Returns every table page. The walker must already be stopped.
    public mutating func teardown() {
        guard live else { return }
        let t = tag
        var i = 0
        while i < records.count {
            if records[i].owner == t { memory.free(records[i].buffer); records[i].owner = 0 }
            i += 1
        }
        if let r = ownedRecords { memory.free(r); ownedRecords = nil }
        live = false; tableCount = 0; mappedBytes = 0
    }
}

/// Reads tables built by someone else, such as boot firmware.
public enum IOPageTableInspector {
    /// Walks foreign tables. `read` returns the descriptor at a physical
    /// address, or nil when that memory is off limits.
    public static func lookup(_ address: UInt64, root: UInt64, inputBits: Int, startLevel: Int? = nil,
                              stage: IOPageTableStage = .one, read: (UInt64) -> UInt64?) -> IOPageTableMapping? {
        guard inputBits >= 25, inputBits <= 48 else { return nil }
        let size = UInt64(1) << UInt64(inputBits)
        let first = startLevel ?? (3 - (inputBits - 12 - 1) / 9)
        guard first >= 0, first <= 2, inputBits - (12 + 9 * (3 - first)) <= 13,
              inputBits > 12 + 9 * (3 - first) else { return nil }
        let o = address & (size - 1)
        let mask: UInt64 = 0x0000_ffff_ffff_f000
        var table = root & mask, level = first
        while level <= 3 {
            let shift = UInt64(12 + 9 * (3 - level))
            let i = level == first ? o >> shift : (o >> shift) & 511
            guard let e = read(table + i * 8), e & 1 != 0 else { return nil }
            if level < 3 && e & 2 != 0 { table = e & mask; level += 1; continue }
            if level == 0 || (level == 3 && e & 2 == 0) { return nil }
            let n = UInt64(1) << shift
            let c = IOPageTableConfig(stage: stage)
            return IOPageTableMapping(address: address, physical: (e & mask & ~(n - 1)) | (o & (n - 1)),
                                      leafSize: n, attributes: c.decode(e))
        }
        return nil
    }
}
