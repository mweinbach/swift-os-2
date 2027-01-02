// ARM SMMUv2 (MMU-500), including the Qualcomm and Adreno variants.

/// Packs a stream ID and its don't-care mask into one `IOMMUDriver`
/// stream value: ID in bits 15:0, mask in bits 31:16.
public enum SMMUv2Stream {
    public static func encode(id: UInt32, mask: UInt32 = 0) -> UInt32 { (id & 0xffff) | (mask & 0xffff) << 16 }
    public static func id(_ s: UInt32) -> UInt32 { s & 0xffff }
    public static func mask(_ s: UInt32) -> UInt32 { s >> 16 }
    /// From the two cells of an `iommus` specifier.
    public static func encode(_ r: GraphResource) -> UInt32? {
        guard r.kind == .dmaStream, r.value <= 0xffff, r.extra <= 0xffff else { return nil }
        return encode(id: UInt32(r.value), mask: UInt32(r.extra))
    }
    static func overlaps(_ a: UInt32, _ b: UInt32) -> Bool { id(a ^ b) & ~(mask(a) | mask(b)) == 0 }
    static func same(_ a: UInt32, _ b: UInt32) -> Bool { mask(a) == mask(b) && overlaps(a, b) }
}

public enum SMMUv2Variant: UInt8 {
    case generic, mmu500, qualcomm, adreno

    /// Accepts one compatible string or a NUL-separated list.
    public init?(compatible c: UnsafeRawBufferPointer) {
        if Bytes.containsIgnoringCase(c, "qcom,adreno-smmu") { self = .adreno }
        else if Bytes.containsIgnoringCase(c, "qcom,smmu-500") || Bytes.containsIgnoringCase(c, "qcom,smmu-v2") { self = .qualcomm }
        else if Bytes.containsIgnoringCase(c, "arm,mmu-500") { self = .mmu500 }
        else if Bytes.containsIgnoringCase(c, "arm,smmu-v2") { self = .generic }
        else { return nil }
    }

    var isQualcomm: Bool { self == .qualcomm || self == .adreno }
}

public enum SMMURoute: UInt8 { case translate, bypass, block }

/// Geometry and features read from the ID registers.
public struct SMMUv2Info: Equatable {
    public var id0: UInt32 = 0, id1: UInt32 = 0, id2: UInt32 = 0, id7: UInt32 = 0
    public var control: UInt32 = 0
    public var groups = 0, banks = 0, stage2Banks = 0
    public var registerPage: UInt64 = 4096
    public var bankBase: UInt64 = 0
    public var streamBits = 0
    public var inputBits = 0, intermediateBits = 0, outputBits = 0

    public var stage1: Bool { id0 & (1 << 30) != 0 }
    public var stage2: Bool { id0 & (1 << 29) != 0 }
    public var coherentWalk: Bool { id0 & (1 << 14) != 0 }
    public var translationOps: Bool { stage1 && id0 & (1 << 26) == 0 }
    public var granule4K: Bool { id2 & (1 << 12) != 0 }
    public var enabled: Bool { control & 1 == 0 }
    public var extendedIDs: Bool { control & 8 != 0 }
    public var blocksUnmatched: Bool { control & (1 << 10) != 0 }

    func bank(_ i: Int) -> UInt64 { bankBase + UInt64(i) * registerPage }
    func cbar(_ i: Int) -> UInt64 { registerPage + UInt64(i) * 4 }
    func cba2r(_ i: Int) -> UInt64 { registerPage + 0x800 + UInt64(i) * 4 }
    func syndrome(_ i: Int) -> UInt64 { registerPage + 0x400 + UInt64(i) * 4 }
}

public struct SMMUv2Mapping: Equatable {
    public var index: Int
    public var stream: UInt32
    public var route: SMMURoute
    public var bank: Int
    public var rawMatch: UInt32
    public var rawRoute: UInt32
    /// Left configured by firmware and untouched by this driver.
    public var inherited = true
}

public struct SMMUv2Bank: Equatable {
    public var index: Int
    public var cbar: UInt32, cba2r: UInt32, sctlr: UInt32, tcr: UInt32, tcr2: UInt32
    public var ttbr0: UInt64, ttbr1: UInt64
    public var mair: UInt64
    public var faultStatus: UInt32

    public var translating: Bool { sctlr & 1 != 0 }
    public var stage: IOPageTableStage { (cbar >> 16) & 3 == 0 ? .two : .one }
    public var aarch64: Bool { cba2r & 1 != 0 }
    public var asid: UInt16 { UInt16(truncatingIfNeeded: (tcr & (1 << 22) != 0 ? ttbr1 : ttbr0) >> 48) }
    public var vmid: UInt16 { UInt16(cba2r >> 16 != 0 ? cba2r >> 16 : cbar & 0xff) }
}

/// Read-only view of an SMMUv2. Nothing here writes a register.
public struct SMMUv2Inspector<Regs: SMMUWideAccess> {
    public var regs: Regs
    public internal(set) var info: SMMUv2Info

    public init?(regs: Regs) {
        var r = regs
        guard let i = Self.probe(&r) else { return nil }
        self.regs = r; info = i
    }

    static func probe(_ r: inout Regs) -> SMMUv2Info? {
        guard r.apertureByteCount >= 0x4000 else { return nil }
        var i = SMMUv2Info()
        i.id0 = r.read32(0x20); i.id1 = r.read32(0x24); i.id2 = r.read32(0x28); i.id7 = r.read32(0x3c)
        i.control = r.read32(0)
        guard i.id0 != 0, i.id0 != .max, i.id0 & (1 << 27) != 0, i.stage1 || i.stage2 else { return nil }
        i.groups = Int(i.id0 & 0xff)
        i.streamBits = i.id0 & (1 << 8) != 0 ? 16 : Int((i.id0 >> 9) & 0xf)
        i.banks = Int(i.id1 & 0xff)
        i.stage2Banks = Int((i.id1 >> 16) & 0xff)
        i.registerPage = i.id1 & (1 << 31) != 0 ? 0x10000 : 0x1000
        let pages = UInt64(1) << UInt64(((i.id1 >> 28) & 7) + 1)
        i.bankBase = pages * i.registerPage
        guard i.groups > 0, i.banks > 0, i.banks <= 128, i.stage2Banks <= i.banks, UInt64(i.banks) <= pages,
              i.bank(i.banks) <= r.apertureByteCount else { return nil }
        i.intermediateBits = IOPageTableConfig.bits(code: i.id2 & 0xf)
        i.outputBits = IOPageTableConfig.bits(code: (i.id2 >> 4) & 0xf)
        i.inputBits = IOPageTableConfig.bits(code: (i.id2 >> 8) & 0xf)
        return i
    }

    static func decode(_ index: Int, _ smr: UInt32, _ s2cr: UInt32, extended: Bool) -> SMMUv2Mapping? {
        guard extended ? s2cr & (1 << 10) != 0 : smr & (1 << 31) != 0 else { return nil }
        let type = (s2cr >> 16) & 3
        return SMMUv2Mapping(index: index, stream: extended ? smr : smr & 0x7fff_ffff,
                             route: type == 0 ? .translate : type == 1 ? .bypass : .block,
                             bank: Int(s2cr & 0xff), rawMatch: smr, rawRoute: s2cr)
    }

    public mutating func mapping(_ index: Int) -> SMMUv2Mapping? {
        guard index >= 0, index < info.groups else { return nil }
        let smr = regs.read32(0x800 + UInt64(index) * 4), s2cr = regs.read32(0xc00 + UInt64(index) * 4)
        return Self.decode(index, smr, s2cr, extended: info.extendedIDs)
    }

    public mutating func mapping(stream: UInt32) -> SMMUv2Mapping? {
        var i = 0
        while i < info.groups {
            if let m = mapping(i), SMMUv2Stream.overlaps(m.stream, stream) { return m }
            i += 1
        }
        return nil
    }

    public mutating func bank(_ i: Int) -> SMMUv2Bank? {
        guard i >= 0, i < info.banks else { return nil }
        let b = info.bank(i)
        return SMMUv2Bank(index: i, cbar: regs.read32(info.cbar(i)), cba2r: regs.read32(info.cba2r(i)),
                          sctlr: regs.read32(b), tcr: regs.read32(b + 0x30), tcr2: regs.read32(b + 0x10),
                          ttbr0: regs.load64(b + 0x20), ttbr1: regs.load64(b + 0x28),
                          mair: regs.load64(b + 0x38), faultStatus: regs.read32(b + 0x58))
    }

    /// Follows the tables a bank points at. `read` supplies descriptors
    /// from memory this driver does not own. Only 4 KiB granules decode.
    public mutating func translate(bank i: Int, _ address: UInt64, read: (UInt64) -> UInt64?) -> IOPageTableMapping? {
        guard let b = bank(i), b.translating, b.aarch64 else { return nil }
        if b.stage == .two {
            let bits = 64 - Int(b.tcr & 0x3f), level = 2 - Int((b.tcr >> 6) & 3)
            guard (b.tcr >> 14) & 3 == 0, bits <= 48, address >> UInt64(bits) == 0 else { return nil }
            return IOPageTableInspector.lookup(address, root: b.ttbr0, inputBits: bits, startLevel: level, stage: .two, read: read)
        }
        let upper = address >> 55 & 1 != 0
        let t = upper ? b.tcr >> 16 : b.tcr
        guard t & 0x80 == 0, (t >> 14) & 3 == (upper ? 2 : 0) else { return nil }
        let bits = 64 - Int(t & 0x3f)
        guard bits <= 48 else { return nil }
        let high = address >> UInt64(bits)
        guard high == (upper ? UInt64.max >> UInt64(bits) : 0) else { return nil }
        return IOPageTableInspector.lookup(address, root: upper ? b.ttbr1 : b.ttbr0, inputBits: bits, read: read)
    }

    public mutating func describe(_ w: inout TextWriter) {
        w.text("smmuv2"); w.kv("cr0", hex: UInt64(info.control)); w.kv("groups", info.groups); w.kv("banks", info.banks)
        w.kv("va", info.inputBits); w.kv("pa", info.outputBits); w.byte(10)
        var i = 0
        while i < info.groups {
            if let m = mapping(i) {
                w.text(" smr"); w.kv("i", i); w.kv("sid", hex: UInt64(SMMUv2Stream.id(m.stream)))
                w.kv("mask", hex: UInt64(SMMUv2Stream.mask(m.stream)))
                switch m.route {
                case .block: w.text(" block")
                case .bypass: w.text(" bypass")
                case .translate:
                    w.kv("cb", m.bank)
                    if let b = bank(m.bank) {
                        if b.translating {
                            w.kv("sctlr", hex: UInt64(b.sctlr)); w.kv("tcr", hex: UInt64(b.tcr)); w.kv("ttbr0", hex: b.ttbr0)
                        } else { w.text(" untranslated") }
                    }
                }
                w.byte(10)
            }
            i += 1
        }
    }
}

public struct SMMUv2Options {
    public enum Mode: UInt8 {
        /// Keep every stream and context bank firmware configured, and
        /// leave the global configuration as found.
        case takeover
        /// Clear all streams and banks and block unmatched streams.
        case reset
    }
    public var mode = Mode.takeover
    /// Whether table walks snoop caches (`dma-coherent`). Nil trusts ID0.
    public var coherentWalk: Bool?
    /// Raise fault interrupts. Off for polled use.
    public var interrupts = false
    public var maxDomains = 32
    public var maxTables = 1024
    public var maxContexts = 16
    /// Caps the input address width.
    public var inputBits = 48
    public var stage: IOPageTableStage?
    public init(mode: Mode = .takeover, coherentWalk: Bool? = nil) { self.mode = mode; self.coherentWalk = coherentWalk }
}

/// What a GPU driver needs to switch page tables itself.
public struct SMMUv2Context: Equatable {
    public var bank: Int
    public var asid: UInt16
    /// Complete TTBR0 value, ASID included.
    public var ttbr0: UInt64
    public var ttbr1: UInt64
    public var tcr: UInt32
    /// Offset of this bank's TTBR0 register in the SMMU aperture.
    public var ttbr0Offset: UInt64
}

public struct SMMUv2<Regs: SMMUWideAccess, Memory: DeviceDMA, Clock: DriverClock>: SMMUDriver {
    public enum Step: UInt8 { case idle, probe, quirk, reset, activate, ready, bank, stream, sync, stopped }

    private enum Owner: UInt8 { case free, firmware, driver, blocked, bypass }
    private struct Group { var owner = Owner.free; var stream: UInt32 = 0; var domain = -1 }
    private struct Domain {
        var table: IOPageTable<Memory>?
        var generation: UInt16 = 0
        var bank = -1
        var asid: UInt16 = 0
        var streams = 0
        var gpu = false, split = false, stall = false
        var actlr: UInt32?
        var active = -1
        var handle: UInt32 = 0
    }
    private struct Context { var table: IOPageTable<Memory>?; var domain: UInt32 = 0; var asid: UInt16 = 0; var handle: UInt32 = 0; var generation: UInt16 = 0 }

    public private(set) var inspector: SMMUv2Inspector<Regs>
    public var memory: Memory
    public var clock: Clock
    public let variant: SMMUv2Variant
    public let options: SMMUv2Options
    public private(set) var step = Step.idle
    public private(set) var lastStatus = DriverStatus.success
    /// Register value behind the last failure.
    public private(set) var lastError: UInt32 = 0
    /// sCR0 as firmware left it.
    public let inheritedControl: UInt32
    public private(set) var inheritedStreams = 0
    /// The hypervisor turns bypass writes into faults and ignores fault
    /// writes.
    public private(set) var bypassQuirk = false
    public private(set) var bypassBank = -1
    public private(set) var tableConfig: IOPageTableConfig
    /// Set after a TLB sync timed out; later changes are refused.
    public private(set) var wedged = false

    private var groups: UnsafeMutableBufferPointer<Group>
    private var bankUse: UnsafeMutableBufferPointer<UInt8>
    private var firmwareASID: UnsafeMutableBufferPointer<UInt16>
    private var domains: UnsafeMutableBufferPointer<Domain>
    private var contexts: UnsafeMutableBufferPointer<Context>
    private let records: UnsafeMutableBufferPointer<IOPageTableRecord>
    private var faults: SMMUFaultLog
    private var usableGroups: Int
    private var running = false

    public var info: SMMUv2Info { inspector.info }
    public var kind: IOMMUKind { .armSMMUv2 }
    public var pageSize: UInt64 { 4096 }
    public var inputBits: Int { tableConfig.inputBits }
    public var outputBits: Int { tableConfig.outputBits }
    public var faultCount: UInt64 { faults.total }
    public var droppedFaults: UInt64 { faults.dropped }
    public var lastFault: SMMUFault? { faults.last }

    /// Powers the GPU SMMU: its unnamed power domain, then clock "hlos".
    public static func powerOn<R: DeviceResources>(_ r: inout R, variant: SMMUv2Variant) -> DriverStatus {
        guard variant == .adreno else { return .success }
        let s = r.setPowerDomain("", on: true)
        guard s == .success else { return s }
        let c = r.setClock("hlos", on: true)
        if c != .success { _ = r.setPowerDomain("", on: false) }
        return c
    }

    public static func powerOff<R: DeviceResources>(_ r: inout R, variant: SMMUv2Variant) {
        guard variant == .adreno else { return }
        _ = r.setClock("hlos", on: false)
        _ = r.setPowerDomain("", on: false)
    }

    /// Reads the ID registers only. Call `start()` next.
    public init?(regs: Regs, memory: Memory, clock: Clock, variant: SMMUv2Variant = .mmu500,
                 options: SMMUv2Options = SMMUv2Options(), arena: inout StorageArena) {
        guard options.maxDomains > 0, options.maxDomains <= 128, options.maxTables > 0, options.maxTables <= 1 << 20,
              options.maxContexts >= 0, options.maxContexts <= 4096,
              let view = SMMUv2Inspector(regs: regs), view.info.granule4K else { return nil }
        let i = view.info
        let stage = options.stage ?? (i.stage1 && i.stage2Banks < i.banks ? .one : .two)
        guard stage == .one ? i.stage1 && i.stage2Banks < i.banks : i.stage2 else { return nil }
        let out = stage == .one ? min(i.intermediateBits, i.outputBits) : i.outputBits
        let input = min(options.inputBits, stage == .one ? i.inputBits : min(i.intermediateBits, out))
        tableConfig = IOPageTableConfig(stage: stage, inputBits: input, outputBits: out,
                                        coherentWalk: options.coherentWalk ?? i.coherentWalk)
        guard tableConfig.isValid else { return nil }
        inspector = view; self.memory = memory; self.clock = clock; self.variant = variant; self.options = options
        inheritedControl = i.control
        usableGroups = i.groups
        groups = arena.table(Group.self, i.groups)
        bankUse = arena.table(UInt8.self, i.banks)
        firmwareASID = arena.table(UInt16.self, i.banks)
        domains = arena.table(Domain.self, options.maxDomains)
        let n = variant == .adreno ? options.maxContexts : 0
        contexts = arena.table(Context.self, n)
        records = arena.table(IOPageTableRecord.self, options.maxTables)
        faults = SMMUFaultLog(&arena)
        guard !arena.exhausted else { return nil }
        groups.initialize(repeating: Group())
        domains.initialize(repeating: Domain())
        contexts.initialize(repeating: Context())
    }

    private mutating func rd(_ o: UInt64) -> UInt32 { inspector.regs.read32(o) }
    private mutating func wr(_ v: UInt32, _ o: UInt64) { inspector.regs.write32(v, o) }
    private func smr(_ i: Int) -> UInt64 { 0x800 + UInt64(i) * 4 }
    private func s2cr(_ i: Int) -> UInt64 { 0xc00 + UInt64(i) * 4 }
    private func cb(_ i: Int, _ o: UInt64 = 0) -> UInt64 { info.bank(i) + o }

    private mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus {
        lastStatus = s; lastError = raw
        return s
    }

    // MARK: Bring-up

    public mutating func start() -> DriverStatus {
        guard step == .idle else { return .busy }
        step = .probe
        if options.mode == .takeover { adopt() }
        if variant == .qualcomm { probeQuirk() }
        if options.mode == .reset {
            step = .reset
            let s = reset()
            guard s == .success else { return s }
        } else if variant == .adreno {
            unlockAuxiliary()
        }
        running = true
        step = .ready
        return .success
    }

    private mutating func adopt() {
        var i = 0
        while i < info.groups {
            if let m = inspector.mapping(i) {
                groups[i] = Group(owner: .firmware, stream: m.stream)
                inheritedStreams += 1
                if m.route == .translate && m.bank < info.banks { reserve(m.bank) }
            }
            i += 1
        }
    }

    private mutating func reserve(_ b: Int) {
        guard bankUse[b] == 0, let k = inspector.bank(b) else { return }
        bankUse[b] = 1
        firmwareASID[b] = k.asid
        // A nested bank feeds a second one.
        if (k.cbar >> 16) & 3 == 3 {
            let next = Int((k.cbar >> 8) & 0xff)
            if next < info.banks && bankUse[next] == 0 { bankUse[next] = 1 }
        }
    }

    /// Tries a bypass write on an unused entry, highest reliable one first.
    private mutating func probeQuirk() {
        step = .quirk
        var i = min(info.groups, 128) - 1
        while i >= 0 && groups[i].owner != .free { i -= 1 }
        guard i >= 0 else { return }
        let saved = rd(s2cr(i))
        wr(1 << 16 | 0xff, s2cr(i))
        let got = rd(s2cr(i))
        if (got >> 16) & 3 != 1 {
            bypassQuirk = true
            usableGroups = min(info.groups, 128)
            // Firmware may already keep a pass-through bank in the last slot.
            let last = info.banks - 1
            if bankUse[last] == 1, let k = inspector.bank(last), !k.translating, (k.cbar >> 16) & 3 == 1 {
                bypassBank = last
            }
        } else if options.mode == .takeover {
            wr(saved, s2cr(i))
        }
    }

    private mutating func unlockAuxiliary() {
        guard variant != .generic else { return }
        var acr = rd(0x10)
        // From r2p0 on, ACTLR writes are ignored while this lock is set.
        if (info.id7 >> 4) & 0xf >= 2 { acr &= ~(1 << 26) }
        if options.mode == .reset { acr |= 1 << 8 | 1 << 10 }
        wr(acr, 0x10)
    }

    private mutating func reset() -> DriverStatus {
        let g = rd(0x48)
        if g != 0 { wr(g, 0x48) }
        var i = 0
        while i < usableGroups { clearGroup(i); i += 1 }
        i = 0
        while i < info.banks {
            wr(0, cb(i)); wr(0xc000_01fe, cb(i, 0x58))
            i += 1
        }
        wr(.max, 0x6c); wr(.max, 0x68)
        var c = rd(0) | 0x12 | 1 << 10 | 1 << 11 | 1 << 12
        c &= ~(1 | 0x24 | 0xe000)
        if options.interrupts { c |= 0x24 }
        if info.id2 & (1 << 15) != 0 { c |= 1 << 31 }
        unlockAuxiliary()
        let s = syncGlobal()
        guard s == .success else { return s }
        return setControl(c)
    }

    private mutating func setControl(_ c: UInt32) -> DriverStatus {
        wr(c, 0)
        let now = rd(0)
        inspector.info.control = now
        return info.enabled ? .success : fail(.denied, now)
    }

    /// Turns on an SMMU that firmware left off. Unmatched streams keep
    /// passing unless `blockUnmatched` is set, as they did while it was off.
    public mutating func activate(blockUnmatched: Bool = false) -> DriverStatus {
        guard running else { return .notReady }
        return bringOnline(blockUnmatched)
    }

    private mutating func bringOnline(_ block: Bool) -> DriverStatus {
        step = .activate
        var c = rd(0) & ~1
        c = block ? c | 1 << 10 : c & ~(1 << 10)
        c |= 0x12
        if options.interrupts { c |= 0x24 }
        unlockAuxiliary()
        let s = setControl(c)
        if s == .success { step = .ready }
        return s
    }

    private mutating func ready() -> DriverStatus {
        guard running else { return .notReady }
        guard !wedged else { return .fault }
        return info.enabled ? .success : bringOnline(false)
    }

    // MARK: TLB

    private mutating func waitSync(_ status: UInt64) -> DriverStatus {
        var r = inspector.regs
        var c = clock
        var v: UInt32 = 0
        let ok = SMMUWait.until(&c) { v = r.read32(status); return v & 1 == 0 }
        inspector.regs = r; clock = c
        if ok { return .success }
        wedged = true; step = .sync
        return fail(.timedOut, v)
    }

    private mutating func syncGlobal() -> DriverStatus {
        inspector.regs.barrier()
        wr(.max, 0x70)
        return waitSync(0x74)
    }

    private mutating func flush(_ d: Int) -> DriverStatus {
        let b = domains[d].bank
        guard b >= 0 else { return .success }
        guard !wedged else { return .fault }
        inspector.regs.barrier()
        if tableConfig.stage == .two {
            wr(UInt32(domains[d].asid), 0x64)
            return syncGlobal()
        }
        // Whole-ASID invalidation sidesteps the per-page errata on recent
        // Qualcomm parts and needs no 64-bit register write.
        wr(UInt32(domains[d].asid), cb(b, 0x610))
        var k = 0
        while k < contexts.count {
            if contexts[k].table != nil && contexts[k].domain == domains[d].handle { wr(UInt32(contexts[k].asid), cb(b, 0x610)) }
            k += 1
        }
        wr(.max, cb(b, 0x7f0))
        return waitSync(cb(b, 0x7f4))
    }

    // MARK: Stream entries

    private func route(_ r: SMMURoute, _ bank: Int, valid: Bool) -> UInt32 {
        var v: UInt32
        switch r {
        case .translate: v = UInt32(bank)
        case .bypass: v = bypassQuirk ? UInt32(bypassBank) : 1 << 16 | 0xff
        case .block: v = (bypassQuirk ? 1 : 2) << 16 | 0xff
        }
        if valid && info.extendedIDs { v |= 1 << 10 }
        return v
    }

    private mutating func clearGroup(_ i: Int) {
        if info.extendedIDs { wr(route(.block, 0, valid: false), s2cr(i)); wr(0, smr(i)) }
        else { wr(0, smr(i)); wr(route(.block, 0, valid: false), s2cr(i)) }
    }

    private mutating func install(_ i: Int, _ stream: UInt32, _ r: SMMURoute, _ bank: Int) -> DriverStatus {
        step = .stream
        let want = route(r, bank, valid: true)
        wr(want, s2cr(i))
        let got = rd(s2cr(i))
        let type = (got >> 16) & 3
        let good = r == .block ? type >= 2 : type == (want >> 16) & 3 && (type != 0 || got & 0xff == want & 0xff)
        guard good else { clearGroup(i); return fail(.denied, got) }
        let match = info.extendedIDs ? stream : stream | 1 << 31
        wr(match, smr(i))
        let back = rd(smr(i))
        let care: UInt32 = 0xffff_0000 | ~SMMUv2Stream.mask(stream) & 0xffff
        guard (back ^ match) & care == 0, !info.extendedIDs || got & (1 << 10) != 0 else {
            clearGroup(i)
            return fail(.denied, back)
        }
        step = .ready
        return .success
    }

    private func acceptable(_ s: UInt32) -> Bool {
        let bits = info.extendedIDs ? 16 : min(info.streamBits, 15)
        let allowed: UInt32 = bits >= 16 ? 0xffff : (1 << UInt32(bits)) - 1
        return (SMMUv2Stream.id(s) | SMMUv2Stream.mask(s)) & ~allowed == 0
    }

    /// Finds the entry for `s`, or a free one.
    private mutating func locate(_ s: UInt32) -> (Int, DriverStatus) {
        guard acceptable(s) else { return (-1, .invalidArgument) }
        var free = -1, hit = -1, i = 0
        while i < info.groups {
            let g = groups[i]
            if g.owner == .free {
                if free < 0 && i < usableGroups { free = i }
            } else if SMMUv2Stream.overlaps(g.stream, s) {
                if g.owner == .firmware { return (i, .denied) }
                // A blocker may be replaced by an entry covering all of it.
                let covers = g.owner == .blocked && SMMUv2Stream.mask(g.stream) & ~SMMUv2Stream.mask(s) == 0
                guard hit < 0, covers || SMMUv2Stream.same(g.stream, s) else { return (i, .busy) }
                hit = i
            }
            i += 1
        }
        if hit >= 0 { return (hit, .success) }
        return free < 0 ? (-1, .exhausted) : (free, .success)
    }

    private func owned(_ s: UInt32) -> Int? {
        var i = 0
        while i < info.groups {
            let g = groups[i]
            if (g.owner == .driver || g.owner == .bypass) && SMMUv2Stream.same(g.stream, s) { return i }
            i += 1
        }
        return nil
    }

    /// Stops traffic for an entry. The entry stays as a blocker when
    /// unmatched streams would otherwise pass.
    private mutating func release(_ i: Int) -> DriverStatus {
        if info.blocksUnmatched {
            clearGroup(i)
            groups[i] = Group()
            return .success
        }
        let s = install(i, groups[i].stream, .block, 0)
        groups[i] = Group(owner: .blocked, stream: groups[i].stream)
        return s
    }

    // MARK: Domains

    private func index(_ h: UInt32) -> Int? {
        let i = SMMUHandle.slot(h)
        return i < domains.count && domains[i].table != nil && domains[i].handle == h ? i : nil
    }

    public mutating func createDomain() -> UInt32? { makeDomain(gpu: false, split: false) }

    /// A domain pinned to context bank 0, which the GPU can reprogram.
    /// With `split`, the domain's own mappings live in the upper half
    /// (TTBR1) and per-context tables fill the lower half.
    public mutating func createGPUDomain(split: Bool = false) -> UInt32? {
        guard variant == .adreno, tableConfig.stage == .one else { return nil }
        return makeDomain(gpu: true, split: split)
    }

    private mutating func makeDomain(gpu: Bool, split: Bool) -> UInt32? {
        guard running, !wedged else { _ = fail(wedged ? .fault : .notReady); return nil }
        var i = 0
        while i < domains.count && domains[i].table != nil { i += 1 }
        guard i < domains.count else { _ = fail(.exhausted); return nil }
        var c = tableConfig
        c.upperHalf = split
        guard let t = IOPageTable(memory: memory, config: c, records: records) else { _ = fail(.exhausted); return nil }
        memory = t.memory
        let g = SMMUHandle.next(domains[i].generation)
        domains[i] = Domain(table: t, generation: g, gpu: gpu, split: split, handle: SMMUHandle.make(i, g))
        return domains[i].handle
    }

    public func table(domain: UInt32) -> IOPageTable<Memory>? { index(domain).flatMap { domains[$0].table } }

    /// Runs `body` on a table while threading one allocator state through.
    private mutating func edit(_ d: Int, _ body: (inout IOPageTable<Memory>) -> DriverStatus) -> DriverStatus {
        guard var t = domains[d].table else { return .invalidArgument }
        t.memory = memory
        let s = body(&t)
        memory = t.memory
        domains[d].table = t
        return s
    }

    public mutating func destroyDomain(_ domain: UInt32) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        guard domains[d].streams == 0 else { return .busy }
        let b = domains[d].bank
        if b >= 0 {
            let s = flush(d)
            guard s == .success else { return s }
            wr(0, cb(b))
            bankUse[b] = 0
        }
        var k = 0
        while k < contexts.count {
            if contexts[k].table != nil && contexts[k].domain == domain { dropContext(k) }
            k += 1
        }
        _ = edit(d) { $0.teardown(); return .success }
        domains[d] = Domain(generation: domains[d].generation)
        return .success
    }

    private func asidTaken(_ a: UInt16) -> Bool {
        var i = 0
        while i < info.banks { if bankUse[i] == 1 && firmwareASID[i] == a { return true }; i += 1 }
        i = 0
        while i < domains.count { if domains[i].table != nil && domains[i].bank >= 0 && domains[i].asid == a { return true }; i += 1 }
        i = 0
        while i < contexts.count { if contexts[i].table != nil && contexts[i].asid == a { return true }; i += 1 }
        return false
    }

    private func freeASID(from start: Int) -> UInt16 {
        var a = UInt16(truncatingIfNeeded: max(start, 1))
        while a == 0 || asidTaken(a) { a &+= 1 }
        return a
    }

    private mutating func bind(_ d: Int, gpu: Bool) -> DriverStatus {
        step = .bank
        var b = tableConfig.stage == .one ? info.stage2Banks : 0
        var end = info.banks
        if variant == .adreno { if gpu { b = 0; end = 1 } else { b = max(b, 1) } }
        while b < end && bankUse[b] != 0 { b += 1 }
        guard b < end else { return fail(gpu ? .busy : .exhausted) }
        bankUse[b] = 2
        domains[d].bank = b
        domains[d].gpu = gpu
        domains[d].asid = freeASID(from: b + 1)
        if tableConfig.stage == .two && info.control & (1 << 31) == 0 && domains[d].asid > 255 {
            bankUse[b] = 0; domains[d].bank = -1
            return fail(.exhausted)
        }
        program(d)
        let s = flush(d)
        guard s == .success else { return s }
        wr(control(d), cb(b))
        let got = rd(cb(b))
        guard got & 1 != 0 else {
            wr(0, cb(b)); bankUse[b] = 0; domains[d].bank = -1
            return fail(.denied, got)
        }
        return .success
    }

    private func control(_ d: Int) -> UInt32 {
        var c: UInt32 = 0x27
        if options.interrupts { c |= 0x40 }
        if domains[d].stall { c |= 0x80 }
        if tableConfig.stage == .one { c |= 1 << 12 }
        // The GPU hangs if later traffic stops behind a fault.
        if variant == .adreno { c |= 1 << 8 }
        return c
    }

    private func registers(_ d: Int) -> SMMUv2Context {
        let m = domains[d], root = m.table?.root ?? 0, tag = UInt64(m.asid) << 48
        var x = SMMUv2Context(bank: m.bank, asid: m.asid, ttbr0: tag | root, ttbr1: tag,
                              tcr: tableConfig.tcr0 | 1 << 23, ttbr0Offset: cb(max(m.bank, 0), 0x20))
        if tableConfig.stage == .two { x.ttbr0 = root; x.ttbr1 = 0; x.tcr = tableConfig.vtcr | 1 << 31; return x }
        if m.split { x.ttbr0 = tag; x.ttbr1 = tag | root; x.tcr = tableConfig.tcr1 | tableConfig.tcr0 | 0x80 }
        if m.active >= 0, let t = contexts[m.active].table {
            x.asid = contexts[m.active].asid
            x.ttbr0 = UInt64(x.asid) << 48 | t.root
            x.tcr &= ~0x80
        }
        return x
    }

    private mutating func program(_ d: Int) {
        let b = domains[d].bank, x = registers(d)
        let wide = info.control & (1 << 31) != 0
        wr(0, cb(b))
        wr(0xc000_01fe, cb(b, 0x58))
        if tableConfig.stage == .one {
            wr(1, info.cba2r(b))
            wr(1 << 16 | 0xf << 12 | 3 << 8, info.cbar(b))
            if let a = domains[d].actlr { wr(a, cb(b, 4)) }
            else if variant == .adreno { wr(0x303, cb(b, 4)) }
            else if variant == .mmu500 { wr(rd(cb(b, 4)) & ~2, cb(b, 4)) }
            // TCR2 selects 16-bit ASIDs and must precede the TTBRs.
            wr(tableConfig.outputCode | 0x10 | 7 << 15, cb(b, 0x10))
            wr(x.tcr, cb(b, 0x30))
            inspector.regs.store64(x.ttbr0, cb(b, 0x20))
            inspector.regs.store64(x.ttbr1, cb(b, 0x28))
            wr(UInt32(truncatingIfNeeded: IOPageTableConfig.mair), cb(b, 0x38))
            wr(0, cb(b, 0x3c))
        } else {
            wr(1 | (wide ? UInt32(x.asid) << 16 : 0), info.cba2r(b))
            wr(wide ? 0 : UInt32(x.asid), info.cbar(b))
            wr(x.tcr, cb(b, 0x30))
            inspector.regs.store64(x.ttbr0, cb(b, 0x20))
        }
    }

    /// Overrides the implementation-defined ACTLR of a domain's bank.
    public mutating func setAuxiliaryControl(domain: UInt32, _ value: UInt32) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        domains[d].actlr = value
        if domains[d].bank >= 0 { wr(value, cb(domains[d].bank, 4)) }
        return .success
    }

    public mutating func attach(stream: UInt32, to domain: UInt32) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        let (i, found) = locate(stream)
        guard found == .success else { return found }
        if groups[i].owner == .driver { return groups[i].domain == d ? .success : .busy }
        guard groups[i].owner != .bypass else { return .busy }
        let s = ready()
        guard s == .success else { return s }
        if domains[d].bank < 0 {
            let gpu = domains[d].gpu || (variant == .adreno && SMMUv2Stream.id(stream) == 0)
            let b = bind(d, gpu: gpu)
            guard b == .success else { return b }
        }
        let r = install(i, stream, .translate, domains[d].bank)
        guard r == .success else { groups[i] = Group(); return r }
        groups[i] = Group(owner: .driver, stream: stream, domain: d)
        domains[d].streams += 1
        return .success
    }

    public mutating func detach(stream: UInt32) -> DriverStatus {
        guard let i = owned(stream) else { return .invalidArgument }
        let d = groups[i].domain
        let s = release(i)
        guard d >= 0 else { return s }
        domains[d].streams -= 1
        let f = flush(d)
        return s == .success ? f : s
    }

    public mutating func bypass(stream: UInt32) -> DriverStatus {
        let (i, found) = locate(stream)
        guard found == .success else { return found }
        if groups[i].owner == .bypass { return .success }
        guard groups[i].owner != .driver else { return .busy }
        let s = ready()
        guard s == .success else { return s }
        if bypassQuirk && bypassBank < 0 {
            var b = info.banks - 1
            while b >= info.stage2Banks && bankUse[b] != 0 { b -= 1 }
            guard b >= info.stage2Banks else { return fail(.exhausted) }
            wr(0, cb(b))
            wr(1 << 16, info.cbar(b))
            bankUse[b] = 3
            bypassBank = b
        }
        let r = install(i, stream, .bypass, 0)
        guard r == .success else { groups[i] = Group(); return r }
        groups[i] = Group(owner: .bypass, stream: stream)
        return .success
    }

    /// Gives up a stream entry firmware configured, blocking that stream
    /// so it can be attached or bypassed afterwards.
    public mutating func reclaim(stream: UInt32) -> DriverStatus {
        guard running else { return .notReady }
        var i = 0
        while i < info.groups {
            if groups[i].owner == .firmware && SMMUv2Stream.overlaps(groups[i].stream, stream) {
                guard i < usableGroups else { return .unsupported }
                let old = inspector.mapping(i)
                let s = release(i)
                inheritedStreams -= 1
                if let old, old.route == .translate, old.bank < info.banks, old.bank != bypassBank, !referenced(old.bank) {
                    wr(0, cb(old.bank))
                    bankUse[old.bank] = 0
                }
                return s
            }
            i += 1
        }
        return .invalidArgument
    }

    private mutating func referenced(_ b: Int) -> Bool {
        var i = 0
        while i < info.groups {
            if groups[i].owner == .firmware, let m = inspector.mapping(i), m.route == .translate, m.bank == b { return true }
            i += 1
        }
        return false
    }

    // MARK: Mappings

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
        inspector.regs.barrier()
        return s
    }

    public mutating func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64,
                             attributes: IOPageTableAttributes) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        guard !wedged else { return .fault }
        let s = edit(d) { $0.map(deviceAddress, to: physicalAddress, length: length, attributes: attributes) }
        inspector.regs.barrier()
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

    /// Asks the hardware walker, where the implementation offers that.
    public mutating func hardwareTranslate(domain: UInt32, _ address: UInt64) -> UInt64? {
        guard info.translationOps, tableConfig.stage == .one, let d = index(domain), domains[d].bank >= 0 else { return nil }
        let b = domains[d].bank
        inspector.regs.store64(address & ~0xfff, cb(b, 0x800))
        var r = inspector.regs, c = clock
        let at = cb(b, 0x8f0)
        let ok = SMMUWait.until(&c, 1000) { r.read32(at) & 1 == 0 }
        inspector.regs = r; clock = c
        guard ok else { return nil }
        let par = inspector.regs.load64(cb(b, 0x50))
        return par & 1 != 0 ? nil : (par & 0x0000_ffff_ffff_f000) | (address & 0xfff)
    }

    // MARK: Inspection

    /// The live entry at `index`, marked by owner.
    public mutating func mapping(_ index: Int) -> SMMUv2Mapping? {
        guard var m = inspector.mapping(index) else { return nil }
        m.inherited = !running || groups[index].owner == .firmware
        if bypassQuirk && m.route == .translate && m.bank == bypassBank { m.route = .bypass }
        return m
    }

    public mutating func mapping(stream: UInt32) -> SMMUv2Mapping? {
        guard let m = inspector.mapping(stream: stream) else { return nil }
        return mapping(m.index)
    }

    // MARK: GPU contexts

    /// Registers of a bound domain, including the active TTBR0 and ASID.
    public func context(domain: UInt32) -> SMMUv2Context? {
        guard let d = index(domain), domains[d].bank >= 0 else { return nil }
        return registers(d)
    }

    private func contextIndex(_ h: UInt32) -> Int? {
        let i = SMMUHandle.slot(h)
        return i < contexts.count && contexts[i].table != nil && contexts[i].handle == h ? i : nil
    }

    /// Creates a private TTBR0 table for a bound GPU domain.
    public mutating func createContext(domain: UInt32) -> UInt32? {
        guard let d = index(domain), domains[d].gpu, domains[d].bank >= 0 else { _ = fail(.invalidArgument); return nil }
        var k = 0
        while k < contexts.count && contexts[k].table != nil { k += 1 }
        guard k < contexts.count else { _ = fail(.exhausted); return nil }
        var c = tableConfig
        c.memory = domains[d].table?.config.memory ?? .uncached
        guard let t = IOPageTable(memory: memory, config: c, records: records) else { _ = fail(.exhausted); return nil }
        memory = t.memory
        let g = SMMUHandle.next(contexts[k].generation)
        contexts[k] = Context(table: t, domain: domain, asid: freeASID(from: 256), handle: SMMUHandle.make(k, g), generation: g)
        return contexts[k].handle
    }

    /// TTBR0 and ASID to load when switching to `context`.
    public func contextRegisters(_ context: UInt32) -> SMMUv2Context? {
        guard let k = contextIndex(context), let d = index(contexts[k].domain), let t = contexts[k].table else { return nil }
        var x = registers(d)
        x.asid = contexts[k].asid
        x.ttbr0 = UInt64(x.asid) << 48 | t.root
        x.tcr &= ~0x80
        return x
    }

    private mutating func editContext(_ k: Int, _ body: (inout IOPageTable<Memory>) -> DriverStatus) -> DriverStatus {
        guard var t = contexts[k].table else { return .invalidArgument }
        t.memory = memory
        let s = body(&t)
        memory = t.memory
        contexts[k].table = t
        return s
    }

    private mutating func dropContext(_ k: Int) {
        _ = editContext(k) { $0.teardown(); return .success }
        contexts[k] = Context(generation: contexts[k].generation)
    }

    private mutating func flushContext(_ k: Int) -> DriverStatus {
        guard let d = index(contexts[k].domain) else { return .invalidArgument }
        guard !wedged else { return .fault }
        let b = domains[d].bank
        inspector.regs.barrier()
        wr(UInt32(contexts[k].asid), cb(b, 0x610))
        wr(.max, cb(b, 0x7f0))
        return waitSync(cb(b, 0x7f4))
    }

    public mutating func map(context: UInt32, _ address: UInt64, to physical: UInt64, length: UInt64,
                             access: IOMMUAccess = .readWrite) -> DriverStatus {
        guard let k = contextIndex(context) else { return .invalidArgument }
        let s = editContext(k) { $0.map(address, to: physical, length: length, access: access) }
        inspector.regs.barrier()
        return s
    }

    public mutating func map(context: UInt32, _ address: UInt64, to physical: UInt64, length: UInt64,
                             attributes: IOPageTableAttributes) -> DriverStatus {
        guard let k = contextIndex(context) else { return .invalidArgument }
        let s = editContext(k) { $0.map(address, to: physical, length: length, attributes: attributes) }
        inspector.regs.barrier()
        return s
    }

    public mutating func unmap(context: UInt32, _ address: UInt64, length: UInt64) -> DriverStatus {
        guard let k = contextIndex(context) else { return .invalidArgument }
        let s = editContext(k) { $0.unmap(address, length: length) }
        return s == .success ? flushContext(k) : s
    }

    public func translate(context: UInt32, _ address: UInt64) -> UInt64? {
        contextIndex(context).flatMap { contexts[$0].table?.translate(address) }
    }

    /// Loads a context into TTBR0 from the CPU. Nil restores the domain's
    /// own table, or turns TTBR0 off in a split domain. A split domain
    /// starts with TTBR0 off, so call this once before the GPU switches
    /// tables on its own.
    public mutating func switchContext(domain: UInt32, to context: UInt32?) -> DriverStatus {
        guard let d = index(domain), domains[d].gpu, domains[d].bank >= 0 else { return .invalidArgument }
        var k = -1
        if let context {
            guard let i = contextIndex(context), contexts[i].domain == domain else { return .invalidArgument }
            k = i
        }
        let before = registers(d)
        domains[d].active = k
        let x = registers(d), b = x.bank
        inspector.regs.barrier()
        if x.tcr & 0x80 != 0 && before.tcr != x.tcr { wr(x.tcr, cb(b, 0x30)) }
        inspector.regs.store64(x.ttbr0, cb(b, 0x20))
        if x.tcr & 0x80 == 0 && before.tcr != x.tcr { wr(x.tcr, cb(b, 0x30)) }
        inspector.regs.barrier()
        return .success
    }

    /// The GPU must no longer be using `context`.
    public mutating func destroyContext(_ context: UInt32) -> DriverStatus {
        guard let k = contextIndex(context), let d = index(contexts[k].domain) else { return .invalidArgument }
        guard domains[d].active != k else { return .busy }
        let s = flushContext(k)
        guard s == .success else { return s }
        dropContext(k)
        return .success
    }

    /// Lets the GPU command processor write this domain's TTBR0.
    public func grantGPUAccess<C: SecureCallConduit>(domain: UInt32, monitor: inout QualcommSecureMonitor<C>) -> DriverStatus {
        guard let d = index(domain), domains[d].gpu, domains[d].bank >= 0 else { return .invalidArgument }
        guard monitor.isAvailable(service: 0x0c, command: 0x1b) else { return .unsupported }
        let f = monitor.call(QualcommSecureMonitor<C>.function(service: 0x0c, command: 0x1b), 4,
                             0xffff_0000 | UInt64(domains[d].bank & 0xff), 0xffff_ffff, 0xffff_ffff, 0xffff_ffff)
        return QualcommSecureMonitor<C>.status(f)
    }

    /// Stall faulting transactions until `poll()` collects them.
    public mutating func setStall(domain: UInt32, _ on: Bool) -> DriverStatus {
        guard let d = index(domain) else { return .invalidArgument }
        domains[d].stall = on
        if domains[d].bank >= 0 { wr(control(d), cb(domains[d].bank)) }
        return .success
    }

    // MARK: Faults

    /// Reads a bank's fault without clearing it.
    public mutating func peekFault(bank b: Int) -> SMMUFault? {
        guard b >= 0, b < info.banks else { return nil }
        let fsr = rd(cb(b, 0x58))
        guard fsr & 0xc000_01fe != 0 else { return nil }
        let syn = rd(cb(b, 0x68)), far = inspector.regs.load64(cb(b, 0x60))
        let kind: SMMUFaultKind = fsr & 2 != 0 ? .translation : fsr & 8 != 0 ? .permission : fsr & 4 != 0 ? .accessFlag
            : fsr & 0x80 != 0 ? .addressSize : fsr & 0x10 != 0 ? .external : .other
        var f = SMMUFault(kind: kind, stream: rd(info.syndrome(b)) & 0xffff, address: far, write: syn & 0x10 != 0,
                          domain: nil, status: fsr, syndrome: syn)
        f.stalled = fsr & (1 << 30) != 0
        f.detail = rd(cb(b, 0x6c))
        return f
    }

    @discardableResult
    public mutating func poll() -> Int {
        guard running else { return 0 }
        var n = 0
        let g = rd(0x48)
        if g != 0 && g != .max {
            let syn = rd(0x50)
            let kind: SMMUFaultKind = g & 2 != 0 ? .unknownStream : g & 0x20 != 0 ? .blockedStream
                : g & 0x40 != 0 ? .external : g & 0x1d != 0 ? .configuration : .other
            var f = SMMUFault(kind: kind, stream: rd(0x54) & 0xffff, address: 0, write: false,
                              domain: nil, status: g, syndrome: syn)
            f.detail = rd(0x58)
            faults.add(f)
            wr(g, 0x48)
            n += 1
        }
        var d = 0
        while d < domains.count {
            let b = domains[d].bank
            if domains[d].table != nil && b >= 0, var f = peekFault(bank: b) {
                f.domain = domains[d].handle
                faults.add(f)
                wr(f.status, cb(b, 0x58))
                if f.stalled { wr(1, cb(b, 8)) }
                n += 1
            }
            d += 1
        }
        return n
    }

    public mutating func nextFault() -> SMMUFault? { faults.queue.pop() }

    /// Removes everything this driver installed. Firmware state stays.
    public mutating func stop() -> DriverStatus {
        guard running else { return .notReady }
        var i = 0
        while i < info.groups {
            if groups[i].owner == .driver || groups[i].owner == .bypass {
                let s = detach(stream: groups[i].stream)
                guard s == .success else { return s }
            }
            i += 1
        }
        i = 0
        while i < domains.count {
            if domains[i].table != nil {
                let s = destroyDomain(domains[i].handle)
                guard s == .success else { return s }
            }
            i += 1
        }
        if options.mode == .takeover && inheritedControl & 1 != 0 && info.enabled { wr(inheritedControl, 0) }
        running = false
        step = .stopped
        return .success
    }

    public func describe(_ w: inout TextWriter) {
        w.text("smmuv2"); w.kv("step", UInt64(step.rawValue)); w.kv("status", lastStatus.label)
        w.kv("err", hex: UInt64(lastError)); w.kv("cr0", hex: UInt64(inheritedControl))
        w.kv("inherited", inheritedStreams); w.kv("quirk", bypassQuirk ? 1 : 0); w.kv("faults", faults.total)
        w.byte(10)
    }
}

public extension SMMUv2 {
    /// Flushes translations cached for one GPU context.
    mutating func invalidate(context: UInt32) -> DriverStatus {
        guard let k = contextIndex(context) else { return .invalidArgument }
        return flushContext(k)
    }

    /// TTBR0 as the hardware holds it now, whoever wrote it.
    mutating func liveRoot(domain: UInt32) -> UInt64? {
        guard let d = index(domain), domains[d].bank >= 0 else { return nil }
        return inspector.regs.load64(cb(domains[d].bank, 0x20))
    }
}
