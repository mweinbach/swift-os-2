// ARM SMMUv3.

public struct SMMUv3Options {
    public enum Layout: UInt8 { case automatic, linear, twoLevel }
    public enum Handoff: UInt8 {
        /// Abort traffic, disable the SMMU, and install fresh tables.
        case reset
        /// As `reset`, but let traffic pass while the SMMU is off.
        case resetPassing
        /// Leave an enabled SMMU alone and fail with `.busy`.
        case refuse
    }
    public var layout = Layout.automatic
    public var handoff = Handoff.reset
    /// Whether table and queue accesses snoop caches. Nil trusts IDR0.
    public var coherent: Bool?
    /// Width of the stream ID space to cover. Nil picks up to 20 bits for
    /// two-level tables and 12 for linear ones.
    public var streamBits: Int?
    public var stage: IOPageTableStage?
    public var inputBits = 48
    public var interrupts = false
    public var maxDomains = 32
    public var maxStreams = 128
    public var maxTables = 1024
    public init(layout: Layout = .automatic, coherent: Bool? = nil) { self.layout = layout; self.coherent = coherent }
}

/// State firmware left in an SMMUv3.
public struct SMMUv3Inherited: Equatable {
    public var control: UInt32 = 0
    public var bypassControl: UInt32 = 0
    public var tableBase: UInt64 = 0
    public var tableConfig: UInt32 = 0
    public var errors: UInt32 = 0
    public var enabled: Bool { control & 1 != 0 }
    public var twoLevel: Bool { (tableConfig >> 16) & 3 == 1 }

    /// Route of `stream` in the firmware's table. `read` supplies 64-bit
    /// words from that memory.
    public func route(stream: UInt32, read: (UInt64) -> UInt64?) -> SMMURoute? {
        let bits = UInt64(tableConfig & 0x3f), split = UInt64((tableConfig >> 6) & 0x1f)
        let mask: UInt64 = 0x000f_ffff_ffff_ffc0
        guard enabled, bits <= 32, UInt64(stream) >> bits == 0 else { return nil }
        var entry = (tableBase & mask) + UInt64(stream) * 64
        if twoLevel {
            guard split == 6 || split == 8 || split == 10 else { return nil }
            guard let l1 = read((tableBase & mask) + (UInt64(stream) >> split) * 8) else { return nil }
            let span = l1 & 0x1f, low = UInt64(stream) & ((1 << split) - 1)
            if span == 0 || low >> (span - 1) != 0 { return .block }
            entry = (l1 & mask) + low * 64
        }
        guard let w = read(entry) else { return nil }
        return SMMUv3Command.route(w)
    }
}

/// Encodings of SMMUv3 commands and descriptors.
public enum SMMUv3Command {
    public typealias Pair = (UInt64, UInt64)
    public static func invalidateStream(_ sid: UInt32, leaf: Bool = true) -> Pair { (0x03 | UInt64(sid) << 32, leaf ? 1 : 0) }
    public static var invalidateAllStreams: Pair { (0x04, 31) }
    public static func invalidateContext(_ sid: UInt32, substream: UInt32 = 0) -> Pair {
        (0x05 | UInt64(substream & 0xfffff) << 12 | UInt64(sid) << 32, 1)
    }
    public static func invalidateASID(_ asid: UInt16) -> Pair { (0x11 | UInt64(asid) << 48, 0) }
    public static func invalidateVMID(_ vmid: UInt16) -> Pair { (0x28 | UInt64(vmid) << 32, 0) }
    public static var invalidateAllEL2: Pair { (0x20, 0) }
    public static var invalidateAll: Pair { (0x30, 0) }
    public static func abortStalled(_ sid: UInt32, tag: UInt16) -> Pair { (0x44 | 2 << 12 | UInt64(sid) << 32, UInt64(tag)) }
    public static var sync: Pair { (0x46, 0) }

    static func route(_ w0: UInt64) -> SMMURoute {
        guard w0 & 1 != 0 else { return .block }
        let c = (w0 >> 1) & 7
        return c == 4 ? .bypass : c > 4 ? .translate : .block
    }

    public static func decodeEvent(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) -> SMMUFault {
        let id = UInt32(w0 & 0xff)
        let kind: SMMUFaultKind
        switch id {
        case 0x02: kind = .unknownStream
        case 0x03, 0x09, 0x0b: kind = .external
        case 0x04, 0x08, 0x0a: kind = .configuration
        case 0x05, 0x06, 0x07: kind = .blockedStream
        case 0x10: kind = .translation
        case 0x11: kind = .addressSize
        case 0x12: kind = .accessFlag
        case 0x13: kind = .permission
        default: kind = .other
        }
        let walk = id >= 0x10 && id <= 0x13
        var f = SMMUFault(kind: kind, stream: UInt32(w0 >> 32), address: walk ? w2 : (id == 0x03 || id == 0x09 ? w3 : w2),
                          write: walk && w1 & (1 << 35) == 0, domain: nil, status: id, syndrome: UInt32(w1 >> 32))
        f.stalled = walk && w1 & (1 << 31) != 0
        f.detail = UInt32(truncatingIfNeeded: w1)
        return f
    }
}

public struct SMMUv3<Regs: SMMUWideAccess, Memory: DeviceDMA, Clock: DriverClock>: SMMUDriver {
    public enum Step: UInt8 {
        case idle, probe, allocate, handoff, disable, configure, commandQueue, invalidate, eventQueue, enable, ready, command, stopped
    }

    private struct Domain {
        var table: IOPageTable<Memory>?
        var context: DMABuffer?
        var generation: UInt16 = 0
        var handle: UInt32 = 0
        var streams = 0
    }
    private struct Stream { var id: UInt32; var domain: Int }
    private struct Leaf { var index: UInt32; var buffer: DMABuffer }

    public var regs: Regs
    public var memory: Memory
    public var clock: Clock
    public let options: SMMUv3Options
    public private(set) var step = Step.idle
    public private(set) var lastStatus = DriverStatus.success
    /// Register value or command error behind the last failure.
    public private(set) var lastError: UInt32 = 0
    public private(set) var idr0: UInt32 = 0, idr1: UInt32 = 0, idr5: UInt32 = 0, iidr: UInt32 = 0
    public private(set) var inherited = SMMUv3Inherited()
    public private(set) var tableConfig = IOPageTableConfig()
    public private(set) var twoLevel = false
    public private(set) var streamBits = 0
    public private(set) var globalErrors: UInt32 = 0
    public private(set) var eventOverflows: UInt64 = 0
    /// Set when the command queue stopped responding.
    public private(set) var wedged = false

    private var table: DMABuffer?
    private var commands: DMABuffer?
    private var events: DMABuffer?
    private var commandBits: UInt32 = 0, eventBits: UInt32 = 0
    private var produced: UInt32 = 0, consumed: UInt32 = 0
    private var eventPage: UInt64 = 0x10000
    private var domains: UnsafeMutableBufferPointer<Domain>
    private var streams: FixedList<Stream>
    private var leaves: FixedList<Leaf>
    private var contextPages: FixedList<DMABuffer>
    private let records: UnsafeMutableBufferPointer<IOPageTableRecord>
    private var faults: SMMUFaultLog
    private var running = false
    private var touched = false

    public var kind: IOMMUKind { .armSMMUv3 }
    public var pageSize: UInt64 { 4096 }
    public var inputBits: Int { tableConfig.inputBits }
    public var outputBits: Int { tableConfig.outputBits }
    public var faultCount: UInt64 { faults.total }
    public var droppedFaults: UInt64 { faults.dropped }
    public var lastFault: SMMUFault? { faults.last }

    private var coherent: Bool { tableConfig.coherentWalk }
    private var limit: UInt64 { tableConfig.outputLimit }

    public init?(regs: Regs, memory: Memory, clock: Clock, options: SMMUv3Options = SMMUv3Options(),
                 arena: inout StorageArena) {
        guard regs.apertureByteCount >= 0x1000, options.maxDomains > 0, options.maxDomains <= 255,
              options.maxStreams > 0, options.maxStreams <= 65536, options.maxTables > 0, options.maxTables <= 1 << 20
        else { return nil }
        self.regs = regs; self.memory = memory; self.clock = clock; self.options = options
        domains = arena.table(Domain.self, options.maxDomains)
        streams = FixedList(arena.table(Stream.self, options.maxStreams))
        leaves = FixedList(arena.table(Leaf.self, min(options.maxStreams, 64)))
        contextPages = FixedList(arena.table(DMABuffer.self, (options.maxDomains + 63) / 64))
        records = arena.table(IOPageTableRecord.self, options.maxTables)
        faults = SMMUFaultLog(&arena, 32)
        guard !arena.exhausted else { return nil }
        domains.initialize(repeating: Domain())
        // Implementations with a single 64 KiB page keep queue indices there.
        eventPage = regs.apertureByteCount >= 0x10100 ? 0x10000 : 0
    }

    private mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus {
        lastStatus = s; lastError = raw
        return s
    }

    private mutating func wait(_ o: UInt64, mask: UInt32 = .max, _ want: UInt32) -> DriverStatus {
        var r = regs, c = clock
        var v: UInt32 = 0
        let ok = SMMUWait.until(&c) { v = r.read32(o); return v & mask == want }
        regs = r; clock = c
        return ok ? .success : fail(.timedOut, v)
    }

    private mutating func setControl(_ v: UInt32) -> DriverStatus { regs.write32(v, 0x20); return wait(0x24, v) }

    private mutating func setBypass(abort: Bool) -> DriverStatus {
        let s = wait(0x44, mask: 1 << 31, 0)
        guard s == .success else { return s }
        let v = regs.read32(0x44)
        regs.write32((abort ? v | 1 << 20 : v & ~(1 << 20)) | 1 << 31, 0x44)
        return wait(0x44, mask: 1 << 31, 0)
    }

    // MARK: Bring-up

    /// Captures firmware state without changing it.
    public mutating func inspect() -> SMMUv3Inherited {
        var h = SMMUv3Inherited()
        h.control = regs.read32(0x20); h.bypassControl = regs.read32(0x44)
        h.tableBase = regs.load64(0x80); h.tableConfig = regs.read32(0x88)
        h.errors = regs.read32(0x60) ^ regs.read32(0x64)
        return h
    }

    public mutating func start() -> DriverStatus {
        guard step == .idle else { return .busy }
        step = .probe
        let p = probe()
        guard p == .success else { return p }
        inherited = inspect()
        if inherited.enabled && options.handoff == .refuse { step = .handoff; return fail(.busy, inherited.control) }
        step = .allocate
        var s = allocate()
        if s == .success { s = bringUp() }
        guard s == .success else {
            // Memory the SMMU may still read is kept.
            if !touched || setControl(0) == .success { releaseAll() }
            return s
        }
        running = true
        step = .ready
        return .success
    }

    private mutating func probe() -> DriverStatus {
        idr0 = regs.read32(0); idr1 = regs.read32(4); idr5 = regs.read32(0x14); iidr = regs.read32(0x18)
        guard idr0 != .max, idr0 & 3 != 0, idr0 & 8 != 0 else { return fail(.unsupported, idr0) }
        let endian = (idr0 >> 21) & 3
        guard endian == 0 || endian == 2 else { return fail(.unsupported, idr0) }
        guard idr1 & (7 << 28) == 0 else { return fail(.unsupported, idr1) }
        guard idr5 & 0x10 != 0 else { return fail(.unsupported, idr5) }
        let stage = options.stage ?? (idr0 & 2 != 0 ? .one : .two)
        guard idr0 & (stage == .one ? 2 : 1) != 0 else { return fail(.unsupported, idr0) }
        let out = IOPageTableConfig.bits(code: idr5 & 7)
        tableConfig = IOPageTableConfig(stage: stage, inputBits: min(options.inputBits, stage == .one ? 48 : out),
                                        outputBits: out, coherentWalk: options.coherent ?? (idr0 & 0x10 != 0))
        guard tableConfig.isValid else { return fail(.invalidArgument) }
        commandBits = min((idr1 >> 21) & 0x1f, 8)
        eventBits = min((idr1 >> 16) & 0x1f, 7)
        let sidBits = Int(idr1 & 0x3f)
        guard commandBits >= 2, eventBits >= 1, sidBits > 0, sidBits <= 32 else { return fail(.unsupported, idr1) }
        let canSplit = (idr0 >> 27) & 3 == 1 && sidBits > 8
        switch options.layout {
        case .automatic: twoLevel = canSplit
        case .linear: twoLevel = false
        case .twoLevel:
            guard canSplit else { return fail(.unsupported, idr0) }
            twoLevel = true
        }
        streamBits = min(sidBits, options.streamBits ?? (twoLevel ? 20 : 12))
        guard streamBits > (twoLevel ? 8 : 0), streamBits <= (twoLevel ? 24 : 16) else { return fail(.invalidArgument) }
        return .success
    }

    private mutating func take(_ n: Int) -> DMABuffer? {
        memory.ioptAllocate(max(n, 64), alignment: max(n, 4096), below: limit)
    }

    private mutating func allocate() -> DriverStatus {
        commands = take(16 << Int(commandBits))
        events = take(32 << Int(eventBits))
        table = take(twoLevel ? 8 << (streamBits - 8) : 64 << streamBits)
        guard commands != nil, events != nil, let t = table else { return fail(.exhausted) }
        if !twoLevel { blockAll(t, 1 << streamBits) }
        if tableConfig.stage == .one {
            while !contextPages.isFull {
                guard let p = take(4096) else { return fail(.exhausted) }
                contextPages.append(p)
            }
        }
        return .success
    }

    private mutating func blockAll(_ t: DMABuffer, _ n: Int) {
        var i = 0
        while i < n { Bytes.ioptStore(1, t.cpu, i * 64); i += 1 }
        memory.syncForDevice(t)
    }

    private mutating func bringUp() -> DriverStatus {
        guard let t = table, let cq = commands, let eq = events else { return .notReady }
        touched = true
        if inherited.enabled {
            step = .handoff
            let s = setBypass(abort: options.handoff != .resetPassing)
            guard s == .success else { return s }
        }
        step = .disable
        var s = setControl(0)
        guard s == .success else { return s }
        if regs.read32(0x50) != 0 {
            regs.write32(0, 0x50)
            s = wait(0x54, 0)
            guard s == .success else { return s }
        }

        step = .configure
        let attr: UInt32 = coherent ? 0x35 : 0x20
        regs.write32(attr | attr << 6, 0x28)
        // Private TLB maintenance; record invalid stream IDs.
        regs.write32(0x6, 0x2c)
        regs.store64(t.device | 1 << 62, 0x80)
        regs.write32(UInt32(streamBits) | (twoLevel ? 1 << 16 | 8 << 6 : 0), 0x88)
        let errors = regs.read32(0x60)
        if errors != regs.read32(0x64) { regs.write32(errors, 0x64) }

        step = .commandQueue
        produced = 0; consumed = 0
        regs.store64(cq.device | 1 << 62 | UInt64(commandBits), 0x90)
        regs.write32(0, 0x98); regs.write32(0, 0x9c)
        var on: UInt32 = 8
        s = setControl(on)
        guard s == .success else { return s }

        step = .invalidate
        s = issue(SMMUv3Command.invalidateAllStreams)
        if s == .success && idr0 & (1 << 9) != 0 { s = issue(SMMUv3Command.invalidateAllEL2) }
        if s == .success { s = issue(SMMUv3Command.invalidateAll) }
        guard s == .success else { return s }
        step = .eventQueue
        regs.store64(eq.device | 1 << 62 | UInt64(eventBits), 0xa0)
        regs.write32(0, eventPage + 0xa8); regs.write32(0, eventPage + 0xac)
        on |= 4
        s = setControl(on)
        guard s == .success else { return s }
        // Reject pre-translated requests, since ATS is never granted.
        if idr0 & (1 << 10) != 0 { on |= 0x10 }
        if options.interrupts {
            regs.write32(5, 0x50)
            s = wait(0x54, 5)
            guard s == .success else { return s }
        }
        step = .enable
        return setControl(on | 1)
    }

    private mutating func releaseAll() {
        if let b = commands { memory.free(b) }
        if let b = events { memory.free(b) }
        if let b = table { memory.free(b) }
        commands = nil; events = nil; table = nil
        var i = 0
        while i < leaves.count { memory.free(leaves[i].buffer); i += 1 }
        i = 0
        while i < contextPages.count { memory.free(contextPages[i]); i += 1 }
        leaves.removeAll(); contextPages.removeAll()
    }

    // MARK: Command queue

    private mutating func push(_ c: SMMUv3Command.Pair, _ q: DMABuffer) {
        let o = Int(produced & ((1 << commandBits) - 1)) * 16
        Bytes.ioptStore(c.0, q.cpu, o); Bytes.ioptStore(c.1, q.cpu, o + 8)
        memory.ioptSync(q, o, 16)
        produced = (produced + 1) & ((2 << commandBits) - 1)
    }

    /// Runs one command and waits for it to complete.
    private mutating func issue(_ c: SMMUv3Command.Pair) -> DriverStatus {
        guard let q = commands else { return .notReady }
        guard !wedged else { return .fault }
        push(c, q); push(SMMUv3Command.sync, q)
        regs.barrier()
        regs.write32(produced, 0x98)
        let mask: UInt32 = (2 << commandBits) - 1
        var result = DriverStatus.success
        var retries = 0
        while true {
            var r = regs, k = clock
            let want = produced
            var cons: UInt32 = 0, err: UInt32 = 0
            let ok = SMMUWait.until(&k) {
                cons = r.read32(0x9c)
                if cons & mask == want { return true }
                err = (r.read32(0x60) ^ r.read32(0x64)) & 0x101
                return err != 0
            }
            regs = r; clock = k
            guard ok, err & 0x100 == 0, retries < 4 else {
                wedged = true
                if running { step = .command }
                return fail(ok ? .fault : .timedOut, err != 0 ? err : cons)
            }
            if cons & mask == want { return result }
            retries += 1
            let code = (cons >> 24) & 0x7f
            globalErrors |= err
            if running { step = .command }
            result = fail(.fault, code)
            // An illegal command is replaced so the queue can drain; fetch
            // aborts are retried as they are.
            if code != 2 && code != 3 {
                let o = Int(cons & (mask >> 1)) * 16
                Bytes.ioptStore(SMMUv3Command.sync.0, q.cpu, o); Bytes.ioptStore(0, q.cpu, o + 8)
                memory.ioptSync(q, o, 16)
                regs.barrier()
            }
            regs.write32(regs.read32(0x64) ^ 1, 0x64)
        }
    }

    // MARK: Stream table

    private func inRange(_ sid: UInt32) -> Bool { UInt64(sid) >> UInt64(streamBits) == 0 }

    private func entry(_ sid: UInt32) -> DMABuffer? {
        guard inRange(sid), let t = table else { return nil }
        if !twoLevel { return t.slice(Int(sid) * 64, 64) }
        guard let i = leaves.firstIndex({ $0.index == sid >> 8 }) else { return nil }
        return leaves[i].buffer.slice(Int(sid & 0xff) * 64, 64)
    }

    private mutating func ensureEntry(_ sid: UInt32) -> DriverStatus {
        if entry(sid) != nil { return .success }
        guard let t = table else { return .notReady }
        guard !leaves.isFull, let leaf = take(256 * 64) else { return fail(.exhausted) }
        blockAll(leaf, 256)
        leaves.append(Leaf(index: sid >> 8, buffer: leaf))
        let o = Int(sid >> 8) * 8
        regs.barrier()
        Bytes.ioptStore(leaf.device | 9, t.cpu, o)
        memory.ioptSync(t, o, 8)
        // The SMMU may have cached the empty first-level entry.
        return issue(SMMUv3Command.invalidateStream(sid, leaf: false))
    }

    private var shareability: UInt64 { idr1 & (1 << 27) != 0 ? 1 << 44 : 0 }

    /// Replaces an entry through the invalid state so the SMMU never sees
    /// a mixture of old and new.
    private mutating func write(_ sid: UInt32, _ w0: UInt64, _ w1: UInt64 = 0, _ w2: UInt64 = 0, _ w3: UInt64 = 0) -> DriverStatus {
        guard let e = entry(sid) else { return .invalidArgument }
        let old = Bytes.ioptLoad(e.cpu, 0)
        if old & 1 != 0 && SMMUv3Command.route(old) != .block {
            Bytes.ioptStore(1, e.cpu, 0)
            memory.syncForDevice(e)
            let s = issue(SMMUv3Command.invalidateStream(sid, leaf: false))
            guard s == .success, w0 != 1 else { return s }
        }
        Bytes.ioptStore(w1, e.cpu, 8); Bytes.ioptStore(w2, e.cpu, 16); Bytes.ioptStore(w3, e.cpu, 24)
        memory.syncForDevice(e)
        regs.barrier()
        Bytes.ioptStore(w0, e.cpu, 0)
        memory.syncForDevice(e)
        return issue(SMMUv3Command.invalidateStream(sid, leaf: false))
    }

    /// Current route of a stream in this driver's table.
    public func route(stream: UInt32) -> SMMURoute {
        guard let e = entry(stream) else { return .block }
        return SMMUv3Command.route(Bytes.ioptLoad(e.cpu, 0))
    }

    // MARK: Domains

    private func index(_ h: UInt32) -> Int? {
        let i = SMMUHandle.slot(h)
        return i < domains.count && domains[i].table != nil && domains[i].handle == h ? i : nil
    }

    /// ASID or VMID of a slot. Zero stays reserved.
    private func tag(_ d: Int) -> UInt16 { UInt16(d + 1) }

    private mutating func edit(_ d: Int, _ body: (inout IOPageTable<Memory>) -> DriverStatus) -> DriverStatus {
        guard var t = domains[d].table else { return .invalidArgument }
        t.memory = memory
        let s = body(&t)
        memory = t.memory
        domains[d].table = t
        return s
    }

    private var ready: DriverStatus { !running ? .notReady : wedged ? .fault : .success }

    public mutating func createDomain() -> UInt32? {
        guard ready == .success else { if !wedged { lastStatus = .notReady }; return nil }
        var d = 0
        while d < domains.count && domains[d].table != nil { d += 1 }
        guard d < domains.count, let t = IOPageTable(memory: memory, config: tableConfig, records: records) else {
            _ = fail(.exhausted); return nil
        }
        memory = t.memory
        let g = SMMUHandle.next(domains[d].generation)
        var m = Domain(table: t, generation: g, handle: SMMUHandle.make(d, g))
        if tableConfig.stage == .one, let cd = contextPages[d / 64].slice((d % 64) * 64, 64) {
            var w0 = UInt64(tableConfig.tcr0) | 1 << 30 | 1 << 31 | UInt64(tableConfig.outputCode) << 32
            // AArch64, record faults, abort them, private ASID set.
            w0 |= 1 << 41 | 1 << 45 | 1 << 46 | 1 << 47 | UInt64(tag(d)) << 48
            Bytes.zero(cd.cpu)
            Bytes.ioptStore(t.root, cd.cpu, 8)
            Bytes.ioptStore(IOPageTableConfig.mair, cd.cpu, 24)
            Bytes.ioptStore(w0, cd.cpu, 0)
            memory.syncForDevice(cd)
            m.context = cd
        }
        domains[d] = m
        return m.handle
    }

    public func table(domain: UInt32) -> IOPageTable<Memory>? { index(domain).flatMap { domains[$0].table } }

    private mutating func flush(_ d: Int) -> DriverStatus {
        issue(tableConfig.stage == .one ? SMMUv3Command.invalidateASID(tag(d)) : SMMUv3Command.invalidateVMID(tag(d)))
    }

    public mutating func destroyDomain(_ domain: UInt32) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        guard domains[d].streams == 0 else { return .busy }
        if let cd = domains[d].context { Bytes.ioptStore(0, cd.cpu, 0); memory.syncForDevice(cd) }
        let s = flush(d)
        guard s == .success else { return s }
        _ = edit(d) { $0.teardown(); return .success }
        domains[d] = Domain(generation: domains[d].generation)
        return .success
    }

    private func find(_ sid: UInt32) -> Int? { streams.firstIndex { $0.id == sid } }

    public mutating func attach(stream: UInt32, to domain: UInt32) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        guard ready == .success else { return ready }
        guard inRange(stream) else { return .invalidArgument }
        if let i = find(stream) { return streams[i].domain == d ? .success : .busy }
        guard !streams.isFull else { return .exhausted }
        var s = ensureEntry(stream)
        guard s == .success else { return s }
        if let cd = domains[d].context {
            var w1: UInt64 = coherent ? 0xd6 : 0x82
            if (idr0 >> 24) & 3 == 0 { w1 |= 1 << 27 }
            s = write(stream, 0xb | cd.device, w1)
        } else {
            let w2 = UInt64(tag(d)) | UInt64(tableConfig.vtcr) << 32 | 1 << 51 | 1 << 58
            s = write(stream, 0xd, shareability, w2, domains[d].table?.root ?? 0)
        }
        // Even after a failure the entry may be live, so the domain stays
        // pinned until a detach succeeds.
        streams.append(Stream(id: stream, domain: d))
        domains[d].streams += 1
        return s
    }

    public mutating func detach(stream: UInt32) -> DriverStatus {
        guard let i = find(stream) else { return .invalidArgument }
        let d = streams[i].domain
        let s = write(stream, 1)
        guard s == .success else { return s }
        streams.swapRemove(i)
        guard d >= 0 else { return .success }
        domains[d].streams -= 1
        return flush(d)
    }

    public mutating func bypass(stream: UInt32) -> DriverStatus {
        guard ready == .success else { return ready }
        guard inRange(stream) else { return .invalidArgument }
        if let i = find(stream) { return streams[i].domain < 0 ? .success : .busy }
        guard !streams.isFull else { return .exhausted }
        var s = ensureEntry(stream)
        guard s == .success else { return s }
        s = write(stream, 0x9, shareability)
        streams.append(Stream(id: stream, domain: -1))
        return s
    }

    public mutating func setMemory(domain: UInt32, _ m: IOPageTableMemory) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        return edit(d) { $0.setDefaultMemory(m); return .success }
    }

    public mutating func allowExecution(domain: UInt32) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        return edit(d) { $0.setDefaultExecutable(true); return .success }
    }

    public mutating func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64,
                             access: IOMMUAccess) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        guard !wedged else { return .fault }
        let s = edit(d) { $0.map(deviceAddress, to: physicalAddress, length: length, access: access) }
        regs.barrier()
        return s
    }

    public mutating func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64,
                             attributes: IOPageTableAttributes) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        guard !wedged else { return .fault }
        let s = edit(d) { $0.map(deviceAddress, to: physicalAddress, length: length, attributes: attributes) }
        regs.barrier()
        return s
    }

    /// Invalidates before returning.
    public mutating func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        guard !wedged else { return .fault }
        let s = edit(d) { $0.unmap(deviceAddress, length: length) }
        return s == .success ? flush(d) : s
    }

    public mutating func invalidate(domain: UInt32) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        return flush(d)
    }

    public func translate(domain: UInt32, _ address: UInt64) -> UInt64? { table(domain: domain)?.translate(address) }

    // MARK: Events

    @discardableResult
    public mutating func poll() -> Int {
        guard running, let q = events else { return 0 }
        let g = regs.read32(0x60), active = (g ^ regs.read32(0x64)) & 0x1fd
        if active != 0 {
            globalErrors |= active
            if active & 0x100 != 0 { wedged = true; _ = fail(.fault, active) }
            // A pending command error belongs to the issuer.
            let ack = active & ~1
            if ack != 0 { regs.write32(regs.read32(0x64) ^ ack, 0x64) }
        }
        let head = regs.read32(eventPage + 0xa8)
        let mask: UInt32 = (2 << eventBits) - 1
        var n = 0
        while consumed & mask != head & mask && n < 1 << Int(eventBits) {
            let o = Int(consumed & (mask >> 1)) * 32
            if let e = q.slice(o, 32) {
                memory.syncForCPU(e)
                let w1 = Bytes.ioptLoad(e.cpu, 8)
                var f = SMMUv3Command.decodeEvent(Bytes.ioptLoad(e.cpu, 0), w1, Bytes.ioptLoad(e.cpu, 16), Bytes.ioptLoad(e.cpu, 24))
                if let i = find(f.stream), streams[i].domain >= 0 { f.domain = domains[streams[i].domain].handle }
                if f.stalled { _ = issue(SMMUv3Command.abortStalled(f.stream, tag: UInt16(truncatingIfNeeded: w1))) }
                faults.add(f)
            }
            consumed = (consumed & ~mask) | ((consumed &+ 1) & mask)
            n += 1
        }
        let lost = (head ^ consumed) & (1 << 31) != 0
        if lost { eventOverflows &+= 1; consumed ^= 1 << 31 }
        if n > 0 || lost { regs.write32(consumed, eventPage + 0xac) }
        return n
    }

    public mutating func nextFault() -> SMMUFault? { faults.queue.pop() }

    /// Disables the SMMU and frees its memory. Traffic is aborted unless
    /// `passTraffic` is set.
    public mutating func stop(passTraffic: Bool = false) -> DriverStatus {
        guard running else { return .notReady }
        var s = setBypass(abort: !passTraffic)
        guard s == .success else { return s }
        s = setControl(0)
        guard s == .success else { return s }
        var d = 0
        while d < domains.count {
            if domains[d].table != nil {
                _ = edit(d) { $0.teardown(); return .success }
                domains[d] = Domain(generation: domains[d].generation)
            }
            d += 1
        }
        streams.removeAll()
        releaseAll()
        running = false
        step = .stopped
        return .success
    }

    public func describe(_ w: inout TextWriter) {
        w.text("smmuv3"); w.kv("step", UInt64(step.rawValue)); w.kv("status", lastStatus.label)
        w.kv("err", hex: UInt64(lastError)); w.kv("idr0", hex: UInt64(idr0)); w.kv("idr1", hex: UInt64(idr1))
        w.kv("was", hex: UInt64(inherited.control)); w.kv("sidbits", streamBits); w.kv("levels", twoLevel ? 2 : 1)
        w.kv("gerror", hex: UInt64(globalErrors)); w.kv("faults", faults.total)
        w.byte(10)
    }
}
