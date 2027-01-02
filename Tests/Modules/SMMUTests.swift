import SwiftOSDriverCore

// MARK: - Shared simulation pieces

/// Invariants the simulated hardware enforces on every access.
func expect(_ ok: Bool, _ message: @autoclosure () -> String = "", line: UInt = #line) {
    if !ok { fatalError("model violation at line \(line): \(message())") }
}

final class SimBackend: DMABackend {
    let mem: MockDMA
    var cleans = 0, invalidates = 0
    var lastLimit: UInt64 = 0
    init(at base: UInt64 = 0x9000_0000) { mem = MockDMA(at: base) }
    func allocate(bytes: UInt64, alignment: UInt64, below limit: UInt64) -> DMABuffer? {
        lastLimit = limit
        let n = (bytes + 4095) & ~4095
        guard mem.next + n + alignment <= limit else { return nil }
        return mem.allocate(bytes: Int(n), alignment: Int(alignment))
    }
    func free(_ b: DMABuffer) { mem.free(DMABuffer(cpu: b.cpu, physical: b.physical)) }
    func clean(_ b: DMABuffer) { cleans += 1 }
    func invalidate(_ b: DMABuffer) { invalidates += 1 }
}

enum Walk {
    case ok(pa: UInt64, leaf: UInt64)
    case translation, permission, access
}

/// Independent AArch64 walker, as an SMMU would run it.
func walk(_ mem: MockDMA, root: UInt64, bits: Int, level start: Int? = nil, _ va: UInt64,
          write: Bool = false, stage2: Bool = false) -> Walk {
    let mask: UInt64 = 0x0000_ffff_ffff_f000
    let o = va & ((1 << UInt64(bits)) - 1)
    var level = start ?? 4 - (bits - 12 + 8) / 9
    var table = root & mask
    while true {
        let shift = UInt64(39 - 9 * level)
        var i = o >> shift
        if level != (start ?? 4 - (bits - 12 + 8) / 9) { i &= 511 }
        let e = mem.r64(table + i * 8)
        guard e & 1 != 0 else { return .translation }
        if level < 3 && e & 2 != 0 { table = e & mask; level += 1; continue }
        guard level > 0, level < 3 || e & 2 != 0 else { return .translation }
        guard e & (1 << 10) != 0 else { return .access }
        if stage2 {
            guard e & (write ? 0x80 : 0x40) != 0 else { return .permission }
        } else if write && e & 0x80 != 0 { return .permission }
        let n = UInt64(1) << shift
        return .ok(pa: (e & mask & ~(n - 1)) | (o & (n - 1)), leaf: e)
    }
}

func pa(_ w: Walk) -> UInt64? { if case .ok(let p, _) = w { return p }; return nil }
func leaf(_ w: Walk) -> UInt64 { if case .ok(_, let l) = w { return l }; return 0 }

/// Register file with true 64-bit access. 32-bit access to a register
/// listed in `wide` fails the test.
class SimRegs: SMMUWideAccess {
    var apertureByteCount: UInt64
    var r: [UInt64: UInt64] = [:]
    var wide: Set<UInt64> = []
    var log: [(UInt64, UInt64)] = []
    init(_ size: UInt64) { apertureByteCount = size }
    subscript(_ o: UInt64) -> UInt64 {
        get { r[o] ?? 0 }
        set { r[o] = newValue }
    }
    func onRead(_ o: UInt64) -> UInt64 { self[o] }
    func onWrite(_ o: UInt64, _ v: UInt64, _ old: UInt64) {}
    func read32(_ o: UInt64) -> UInt32 {
        expect(o + 4 <= apertureByteCount && o % 4 == 0, "read \(o)")
        expect(!wide.contains(o & ~7), "split read of \(String(o, radix: 16))")
        return UInt32(truncatingIfNeeded: onRead(o))
    }
    func write32(_ v: UInt32, _ o: UInt64) {
        expect(o + 4 <= apertureByteCount && o % 4 == 0, "write \(o)")
        expect(!wide.contains(o & ~7), "split write of \(String(o, radix: 16))")
        put(o, UInt64(v))
    }
    func load64(_ o: UInt64) -> UInt64 {
        expect(o + 8 <= apertureByteCount && o % 8 == 0)
        return onRead(o)
    }
    func store64(_ v: UInt64, _ o: UInt64) {
        expect(o + 8 <= apertureByteCount && o % 8 == 0)
        put(o, v)
    }
    func put(_ o: UInt64, _ v: UInt64) {
        let old = self[o]
        log.append((o, v))
        self[o] = v
        onWrite(o, v, old)
    }
    func barrier() {}
    func relax() {}
    func wrote(_ range: Range<UInt64>) -> Bool { log.contains { range.contains($0.0) } }
}

func share<D: IOMMUDriver>(_ d: D) -> SharedIOMMU<D> {
    let p = UnsafeMutablePointer<D>.allocate(capacity: 1)
    p.initialize(to: d)
    return SharedIOMMU(p)
}

func slowClock() -> MockClock { let c = MockClock(); c.step = 20_000; return c }

// MARK: - SMMUv2 model

final class SimV2: SimRegs {
    let mem: MockDMA
    let groups: Int, banks: Int, bankBase: UInt64
    var quirk = false
    var stuckSync = false
    var lockControl = false
    var rejectMatch = false
    var tlb: [UInt64: [UInt64: UInt64]] = [:]
    var pendingDrops: [UInt64] = []
    var resumed = 0

    init(_ mem: MockDMA, groups: Int = 16, banks: Int = 8, pagesLog: UInt32 = 3, id2: UInt32 = 0x1222,
         control: UInt64 = 0x12, stages: UInt64 = 0b111) {
        self.mem = mem; self.groups = groups; self.banks = banks
        bankBase = UInt64(4096) << UInt64(pagesLog + 1)
        super.init(bankBase * 2)
        self[0] = control
        self[0x20] = stages << 28 | 1 << 27 | 1 << 14 | 15 << 9 | UInt64(groups)
        self[0x24] = UInt64(pagesLog) << 28 | UInt64(banks)
        self[0x28] = UInt64(id2)
        self[0x3c] = 0x21
    }

    func cb(_ i: Int, _ o: UInt64 = 0) -> UInt64 { bankBase + UInt64(i) * 4096 + o }
    var extended: Bool { self[0] & 8 != 0 }

    override func onRead(_ o: UInt64) -> UInt64 {
        if stuckSync && (o == 0x74 || (o >= bankBase && o & 0xfff == 0x7f4)) { return 1 }
        return self[o]
    }

    override func onWrite(_ o: UInt64, _ v: UInt64, _ old: UInt64) {
        switch o {
        case 0: if lockControl { self[0] = old }
        case 0x48: self[o] = old & ~v
        case 0x64: pendingDrops.append(0x10000 | v)
        case 0x68: tlb = [:]
        case 0x70: drop()
        case 0xc00..<0x1000:
            guard quirk else { return }
            expect(o < 0xc00 + 128 * 4, "unreliable group written")
            let t = (v >> 16) & 3
            if t == 1 { self[o] = (v & ~0x30000) | 0x20000 }
            if t >= 2 { self[o] = old }
        case 0x800..<0xc00:
            if rejectMatch && v != 0 { self[o] = 0 }
        default:
            guard o >= bankBase else { return }
            let b = Int((o - bankBase) / 4096)
            expect(b < banks, "write past last bank")
            switch o & 0xfff {
            case 8: if v & 1 != 0 { resumed += 1; self[cb(b, 0x58)] &= ~(1 << 30) }
            case 0x58: self[o] = old & ~(v & ~0x600)
            case 0x600, 0x620: expect(false, "per-page invalidation")
            case 0x610: pendingDrops.append(v & 0xffff)
            case 0x7f0: drop()
            case 0x800: self[cb(b, 0x50)] = pa(bankWalk(b, v, false).0).map { $0 & ~0xfff } ?? 1
            default: break
            }
        }
    }

    func drop() { for t in pendingDrops { tlb[t] = nil }; pendingDrops = [] }

    func bankWalk(_ b: Int, _ va: UInt64, _ write: Bool) -> (Walk, UInt64) {
        let cbar = self[0x1000 + UInt64(b) * 4], cba2r = self[0x1800 + UInt64(b) * 4]
        let tcr = self[cb(b, 0x30)]
        expect(cba2r & 1 != 0, "bank not AArch64")
        if (cbar >> 16) & 3 == 0 {
            let bits = 64 - Int(tcr & 0x3f)
            let tag = 0x10000 | (self[0] & (1 << 31) != 0 ? cba2r >> 16 : cbar & 0xff)
            if va >> UInt64(bits) != 0 { return (.translation, tag) }
            return (walk(mem, root: self[cb(b, 0x20)], bits: bits, level: 2 - Int((tcr >> 6) & 3), va, write: write, stage2: true), tag)
        }
        let tag = self[cb(b, 0x20)] >> 48
        let upper = va >> 55 & 1 != 0
        let t = upper ? tcr >> 16 : tcr
        if t & 0x80 != 0 { return (.translation, tag) }
        expect((t >> 14) & 3 == (upper ? 2 : 0), "granule")
        let bits = 64 - Int(t & 0x3f)
        if va >> UInt64(bits) != (upper ? UInt64.max >> UInt64(bits) : 0) { return (.translation, tag) }
        return (walk(mem, root: self[cb(b, upper ? 0x28 : 0x20)], bits: bits, va, write: write), tag)
    }

    /// A device access. Nil means aborted.
    func access(_ sid: UInt32, _ va: UInt64, write: Bool = false) -> UInt64? {
        if self[0] & 1 != 0 { return va }
        var hits: [Int] = []
        for i in 0..<groups {
            let m = UInt32(self[0x800 + UInt64(i) * 4]), c = self[0xc00 + UInt64(i) * 4]
            guard extended ? c & 0x400 != 0 : m & (1 << 31) != 0 else { continue }
            let mask = extended ? m >> 16 : (m >> 16) & 0x7fff
            if (m ^ sid) & 0xffff & ~mask == 0 { hits.append(i) }
        }
        expect(hits.count <= 1, "multiple matches")
        guard let i = hits.first else {
            if self[0] & 0x400 == 0 { return va }
            self[0x48] |= 2; self[0x54] = UInt64(sid)
            return nil
        }
        let c = self[0xc00 + UInt64(i) * 4]
        switch (c >> 16) & 3 {
        case 1: return va
        case 2, 3: self[0x48] |= 0x20; self[0x54] = UInt64(sid); return nil
        default: break
        }
        let b = Int(c & 0xff)
        let sctlr = self[cb(b)]
        if sctlr & 1 == 0 { return va }
        let (w, tag) = bankWalk(b, va, write)
        if !write, let hit = tlb[tag]?[va >> 12] { return hit | (va & 0xfff) }
        var fsr: UInt64 = 0
        switch w {
        case .ok(let p, _):
            if !write { tlb[tag, default: [:]][va >> 12] = p & ~0xfff }
            return p
        case .translation: fsr = 2
        case .permission: fsr = 8
        case .access: fsr = 4
        }
        self[cb(b, 0x58)] = fsr | 0x400 | (sctlr & 0x80 != 0 ? 1 << 30 : 0)
        self[cb(b, 0x60)] = va
        self[cb(b, 0x68)] = write ? 0x10 : 0
        self[0x1400 + UInt64(b) * 4] = UInt64(sid)
        return nil
    }

    /// Firmware-style entry routing `stream` to bank `b`.
    func firmware(_ i: Int, stream: UInt32, bank b: Int, root: UInt64, asid: UInt64) {
        self[0x800 + UInt64(i) * 4] = UInt64(stream) | 1 << 31
        self[0xc00 + UInt64(i) * 4] = UInt64(b)
        self[0x1000 + UInt64(b) * 4] = 0x1f300
        self[0x1800 + UInt64(b) * 4] = 1
        self[cb(b)] = 0x27
        self[cb(b, 0x30)] = 0x803518
        self[cb(b, 0x20)] = asid << 48 | root
    }
}

typealias V2 = SMMUv2<SimV2, MockDMA, MockClock>

func v2(_ s: SimV2, _ variant: SMMUv2Variant = .mmu500, _ o: SMMUv2Options = SMMUv2Options(), start: Bool = true) -> V2 {
    var a = arena()
    var d = V2(regs: s, memory: s.mem, clock: slowClock(), variant: variant, options: o, arena: &a)!
    if start { expect(d.start() == .success) }
    return d
}

// MARK: - SMMUv3 model

final class SimV3: SimRegs {
    let mem: MockDMA
    var commands: [(UInt64, UInt64)] = []
    var config: [UInt32: [UInt64]] = [:]
    var tlb: [UInt64: [UInt64: UInt64]] = [:]
    var pending: [() -> Void] = []
    var reject: UInt64?
    var hang = false
    var stuckControl = false
    var controls: [UInt64] = []
    var abortedAtDisable: Bool?
    let mask: UInt64 = 0x000f_ffff_ffff_ffc0

    init(_ mem: MockDMA, idr0: UInt64 = 0x0d44_101b, idr1: UInt64 = 0x0273_0010, idr5: UInt64 = 0x74, size: UInt64 = 0x20000) {
        self.mem = mem
        super.init(size)
        self[0] = idr0; self[4] = idr1; self[0x14] = idr5
        wide = [0x80, 0x90, 0xa0]
    }

    var evq: UInt64 { apertureByteCount > 0x10000 ? 0x10000 : 0 }

    override func onWrite(_ o: UInt64, _ v: UInt64, _ old: UInt64) {
        switch o {
        case 0x20:
            if stuckControl && self[0x24] != 0 { return }
            if old & 1 != 0 && v & 1 == 0 { abortedAtDisable = self[0x44] & (1 << 20) != 0 }
            if v & 1 != 0 { expect(v & 8 != 0, "enabled without command queue") }
            controls.append(v); self[0x24] = v
        case 0x28, 0x2c, 0x80, 0x88: expect(self[0x24] & 1 == 0, "configured while enabled")
        case 0x90: expect(self[0x24] & 8 == 0)
        case 0xa0: expect(self[0x24] & 4 == 0)
        case 0x44: expect(v & (1 << 31) != 0); self[o] = v & ~(1 << 31)
        case 0x50: self[0x54] = v
        case 0x98, 0x64: run()
        default: break
        }
    }

    func run() {
        guard self[0x24] & 8 != 0, !hang else { return }
        let bits = self[0x90] & 0x1f, m = (UInt64(2) << bits) - 1
        var c = self[0x9c] & m
        while c != self[0x98] & m && (self[0x60] ^ self[0x64]) & 1 == 0 {
            let at = (self[0x90] & mask) + (c & (m >> 1)) * 16
            let w0 = mem.r64(at), w1 = mem.r64(at + 8)
            if reject == w0 & 0xff {
                reject = nil
                self[0x9c] = c | 1 << 24
                self[0x60] ^= 1
                return
            }
            commands.append((w0, w1))
            switch w0 & 0xff {
            case 0x03: let s = UInt32(w0 >> 32); pending.append { self.config[s] = nil }
            case 0x04: expect(w1 == 31); pending.append { self.config = [:] }
            case 0x11: let t = w0 >> 48; pending.append { self.tlb[t] = nil }
            case 0x28: let t = 0x10000 | ((w0 >> 32) & 0xffff); pending.append { self.tlb[t] = nil }
            case 0x20: expect(self[0] & (1 << 9) != 0)
            case 0x30: pending.append { self.tlb = [:] }
            case 0x44: break
            case 0x46: pending.forEach { $0() }; pending = []
            default: expect(false, "unknown command \(w0)")
            }
            c = (c + 1) & m
        }
        self[0x9c] = c
    }

    func ops() -> [UInt64] { commands.map { $0.0 & 0xff } }

    func event(_ id: UInt64, _ sid: UInt32, _ w1: UInt64 = 0, _ w2: UInt64 = 0) {
        expect(self[0x24] & 4 != 0)
        let bits = self[0xa0] & 0x1f, m = (UInt64(2) << bits) - 1
        let p = self[evq + 0xa8]
        if (p ^ self[evq + 0xac]) & m == (m >> 1) + 1 { self[evq + 0xa8] = (p & 0x7fff_ffff) | ((self[evq + 0xac] ^ (1 << 31)) & (1 << 31)); return }
        let at = (self[0xa0] & mask) + (p & (m >> 1)) * 32
        mem.w64(at, id | UInt64(sid) << 32); mem.w64(at + 8, w1); mem.w64(at + 16, w2); mem.w64(at + 24, 0)
        self[evq + 0xa8] = (p & ~m) | ((p + 1) & m)
    }

    func ste(_ sid: UInt32) -> [UInt64]? {
        if let c = config[sid] { return c }
        let cfg = self[0x88], base = self[0x80] & mask
        var at = base + UInt64(sid) * 64
        if (cfg >> 16) & 3 == 1 {
            let split = (cfg >> 6) & 0x1f
            let l1 = mem.r64(base + (UInt64(sid) >> split) * 8)
            guard l1 & 0x1f != 0 else { return nil }
            expect(l1 & 0x1f == split + 1 && (l1 & mask) % (64 << split) == 0, "l1 descriptor")
            at = (l1 & mask) + (UInt64(sid) & ((1 << split) - 1)) * 64
        }
        var e = (0..<4).map { mem.r64(at + UInt64($0) * 8) }
        if (e[0] >> 1) & 7 == 5 { e += (0..<4).map { mem.r64((e[0] & mask) + UInt64($0) * 8) } }
        config[sid] = e
        return e
    }

    func access(_ sid: UInt32, _ va: UInt64, write: Bool = false) -> UInt64? {
        if self[0x24] & 1 == 0 { return self[0x44] & (1 << 20) != 0 ? nil : va }
        if UInt64(sid) >> (self[0x88] & 0x3f) != 0 { event(2, sid); return nil }
        guard let e = ste(sid) else { event(4, sid); return nil }
        guard e[0] & 1 != 0 else { event(4, sid); return nil }
        let w: Walk, tag: UInt64
        switch (e[0] >> 1) & 7 {
        case 4: return va
        case 5:
            let cd = e[4]
            guard cd & (1 << 31) != 0, cd & (1 << 41) != 0, cd & (1 << 30) != 0, (cd >> 6) & 3 == 0 else { event(0xa, sid); return nil }
            expect(cd & (3 << 45) == 3 << 45, "faults recorded and aborted")
            tag = cd >> 48
            let bits = 64 - Int(cd & 0x3f)
            w = va >> UInt64(bits) != 0 ? .translation : walk(mem, root: e[5], bits: bits, va, write: write)
        case 6:
            expect(e[2] & (1 << 51) != 0 && e[2] & (1 << 58) != 0)
            let v = e[2] >> 32, bits = 64 - Int(v & 0x3f)
            tag = 0x10000 | (e[2] & 0xffff)
            w = va >> UInt64(bits) != 0 ? .translation
                : walk(mem, root: e[3], bits: bits, level: 2 - Int((v >> 6) & 3), va, write: write, stage2: true)
        default: return nil
        }
        if !write, let hit = tlb[tag]?[va >> 12] { return hit | (va & 0xfff) }
        let flags: UInt64 = write ? 0 : 1 << 35
        switch w {
        case .ok(let p, _):
            if !write { tlb[tag, default: [:]][va >> 12] = p & ~0xfff }
            return p
        case .translation: event(0x10, sid, flags, va)
        case .permission: event(0x13, sid, flags, va)
        case .access: event(0x12, sid, flags, va)
        }
        return nil
    }
}

typealias V3 = SMMUv3<SimV3, MockDMA, MockClock>

func v3(_ s: SimV3, _ o: SMMUv3Options = SMMUv3Options(), start: Bool = true) -> V3 {
    var a = arena()
    var d = V3(regs: s, memory: s.mem, clock: slowClock(), options: o, arena: &a)!
    if start { expect(d.start() == .success, "v3 start \(d.step)") }
    return d
}

// MARK: - ITS model

final class SimITS: SimRegs {
    let mem: MockDMA
    let rd: SimRedistributors
    var shareable = true
    var canIndirect = true
    var fixedPage: UInt64?
    var stallOn: UInt64?
    var hang = false
    var neverQuiet = false
    var commands: [[UInt64]] = []
    var devices: [UInt32: (itt: UInt64, bits: Int)] = [:]
    var collections: [UInt64: UInt64] = [:]
    var events: [UInt64: (line: UInt32, col: UInt64)] = [:]
    var props: [UInt32: UInt8] = [:]
    var delivered: [(line: UInt32, cpu: Int)] = []

    init(_ mem: MockDMA, _ rd: SimRedistributors, typer: UInt64 = 0x1f_0001_efb1,
         basers: [UInt64] = [0x0107_0000_0000_0200, 0x0407_0000_0000_0200]) {
        self.mem = mem; self.rd = rd
        super.init(0x20000)
        self[0] = 1 << 31
        self[8] = typer
        for (i, b) in basers.enumerated() { self[0x100 + UInt64(i) * 8] = b }
        wide = Set([0x8, 0x80, 0x88, 0x90] + (0..<8).map { 0x100 + UInt64($0) * 8 })
    }

    override func onWrite(_ o: UInt64, _ v: UInt64, _ old: UInt64) {
        switch o {
        case 0: self[0] = v & 1 != 0 || neverQuiet ? v & ~(1 << 31) : (v & ~1) | 1 << 31
        case 0x80:
            expect(self[0] & (1 << 31) != 0)
            if !shareable { self[o] = v & ~0xc00 }
            self[0x90] = 0
        case 0x88: run()
        case 0x100..<0x140:
            expect(self[0] & (1 << 31) != 0, "BASER written while running")
            let fixed: UInt64 = 0x071f << 48
            var n = (v & ~fixed) | (old & fixed)
            if !shareable { n &= ~0xc00 }
            if !canIndirect { n &= ~(1 << 62) }
            if let f = fixedPage { n = (n & ~0x300) | f << 8 }
            self[o] = n
        default: break
        }
    }

    func key(_ d: UInt32, _ e: UInt64) -> UInt64 { UInt64(d) << 32 | e }

    func cpu(_ target: UInt64) -> Int {
        for i in 0..<rd.count {
            let t = self[8] & (1 << 19) != 0 ? rd.base + UInt64(i) * rd.stride : ((rd[UInt64(i) * rd.stride + 8] >> 8) & 0xffff) << 16
            if t == target { return i }
        }
        fatalError("bad target \(target)")
    }

    func prop(_ line: UInt32, _ col: UInt64) -> UInt8 {
        let c = cpu(collections[col]!)
        let p = rd[UInt64(c) * rd.stride + 0x70]
        expect(UInt64(line) >> ((p & 0x1f) + 1) == 0 && line >= 8192)
        return mem.read((p & 0x000f_ffff_ffff_f000) + UInt64(line - 8192), 1)[0]
    }

    func deviceEntry(_ d: UInt32) {
        let b = self[0x100]
        expect(b >> 63 == 1)
        let page = UInt64(4096) << (((b >> 8) & 3) * 2), esz = ((b >> 48) & 0x1f) + 1
        let size = ((b & 0xff) + 1) * page, base = b & 0x0000_ffff_ffff_f000
        if b & (1 << 62) != 0 {
            let per = page / esz
            let i = UInt64(d) / per
            expect(i * 8 < size)
            let l1 = mem.r64(base + i * 8)
            expect(l1 >> 63 == 1, "missing device leaf")
            mem.w64((l1 & 0x000f_ffff_ffff_f000) + (UInt64(d) % per) * esz, 1)
        } else {
            expect(UInt64(d) * esz < size)
            mem.w64(base + UInt64(d) * esz, 1)
        }
    }

    func run() {
        guard self[0] & 1 != 0 else { expect(self[0x88] == 0); return }
        guard !hang, self[0x90] & 1 == 0 else { return }
        let base = self[0x80] & 0x000f_ffff_ffff_f000, size = ((self[0x80] & 0xff) + 1) * 4096
        expect(self[0x88] < size)
        while self[0x90] != self[0x88] {
            let c = (0..<4).map { mem.r64(base + self[0x90] + UInt64($0) * 8) }
            let op = c[0] & 0xff, d = UInt32(c[0] >> 32), e = c[1] & 0xffff_ffff
            if stallOn == op { self[0x90] |= 1; return }
            expect(c[3] == 0)
            commands.append(c)
            let col = c[2] & 0xffff, target = c[2] & 0x000f_ffff_ffff_0000
            switch op {
            case 0x09:
                _ = cpu(target)
                collections[col] = c[2] >> 63 == 1 ? target : nil
            case 0x08:
                deviceEntry(d)
                if c[2] >> 63 == 1 {
                    let itt = c[2] & 0x000f_ffff_ffff_ff00, bits = Int(c[1] & 0x1f) + 1
                    expect(itt & 0xff == 0 && devices[d] == nil)
                    _ = mem.at(itt, max(256, Int(((self[8] >> 4) & 0xf) + 1) << bits))
                    devices[d] = (itt, bits)
                } else {
                    expect(devices.removeValue(forKey: d) != nil)
                }
            case 0x0a:
                expect(e >> UInt64(devices[d]!.bits) == 0 && collections[col] != nil)
                events[key(d, e)] = (UInt32(c[1] >> 32), col)
            case 0x01: expect(collections[col] != nil); events[key(d, e)]!.col = col
            case 0x0c: let x = events[key(d, e)]!; props[x.line] = prop(x.line, x.col)
            case 0x0d: expect(collections[col] != nil)
            case 0x0f: let x = events.removeValue(forKey: key(d, e))!; props[x.line] = nil
            case 0x03: raise(d, e)
            case 0x04: let l = events[key(d, e)]!.line; delivered.removeAll { $0.line == l }
            case 0x05: _ = cpu(target)
            default: expect(false, "unknown ITS command \(op)")
            }
            self[0x90] = (self[0x90] + 32) % size
        }
    }

    func raise(_ d: UInt32, _ e: UInt64) {
        guard let x = events[key(d, e)], let p = props[x.line], p & 1 != 0 else { return }
        expect(p & 2 != 0)
        let c = cpu(collections[x.col]!)
        expect(rd[UInt64(c) * rd.stride] & 1 != 0)
        delivered.append((x.line, c))
    }

    func ops() -> [UInt64] { commands.map { $0[0] & 0xff } }
}

final class SimRedistributors: SimRegs {
    let base: UInt64, stride: UInt64, count: Int
    var sticky = false
    var shareable = true
    init(base: UInt64 = 0x080a_0000, count: Int = 2, v4: Bool = false) {
        self.base = base; self.count = count; stride = v4 ? 0x40000 : 0x20000
        super.init(stride * UInt64(count))
        for i in 0..<count {
            let o = UInt64(i) * stride
            self[o + 8] = UInt64(i) << 40 | UInt64(i + 4) << 8 | 1 | (v4 ? 2 : 0) | (i == count - 1 ? 0x10 : 0)
            wide.insert(o + 8); wide.insert(o + 0x70); wide.insert(o + 0x78)
        }
    }
    override func onWrite(_ o: UInt64, _ v: UInt64, _ old: UInt64) {
        let f = o - o % stride
        switch o % stride {
        case 0:
            if sticky && old & 1 != 0 { self[o] = v | 1 }
            if v & 1 != 0 { expect(self[f + 0x70] != 0 && self[f + 0x78] != 0) }
        case 0x70, 0x78:
            expect(self[f] & 1 == 0, "LPI base written while enabled")
            if !shareable { self[o] = v & ~0xc00 }
        default: break
        }
    }
}

typealias ITS = GICITS<SimRegs, MockDMA, MockClock>

func its(_ s: SimITS, _ o: GICITSOptions = GICITSOptions(), gicd: UInt32? = 0x037a_0008) -> ITS {
    var a = arena()
    return ITS(regs: s, base: 0x0808_0000, redistributors: s.rd, redistributorBase: s.rd.base, memory: s.mem,
               clock: slowClock(), distributorType: gicd, options: o, arena: &a)!
}

final class SimMonitor: SecureCallConduit {
    var calls: [SecureCallFrame] = []
    var available = true
    func call(_ f: inout SecureCallFrame) {
        calls.append(f)
        let probe = f.x0 == 0x4200_0601
        f = SecureCallFrame(0, probe && available ? 1 : 0)
    }
    func flush(_ m: UnsafeMutableRawBufferPointer) {}
    func pause(milliseconds: UInt32) {}
}

nonisolated(unsafe) var hookTarget: SimRegs?
nonisolated(unsafe) var hookCalls = 0

func roundTrip<D: DeviceDMA>(_ d: inout D, _ n: Int, align: Int = 4096) -> DMABuffer {
    let b = d.allocate(bytes: n, alignment: align)!
    d.syncForDevice(b); d.syncForCPU(b)
    return b
}
func release<D: DeviceDMA>(_ d: inout D, _ b: DMABuffer) { d.free(b) }

// MARK: - Tests

@main struct SMMUTests {
    static func main() {
        pageTables()
        shared()
        smmuv2Takeover()
        smmuv2Reset()
        smmuv2Qualcomm()
        smmuv2Adreno()
        smmuv3()
        smmuv3Errors()
        gicITS()
        gicITSErrors()
        streamDMA()
        print("smmu tests: \(checksRun) checks passed")
    }

    static func pageTables() {
        let c = IOPageTableConfig(inputBits: 40, outputBits: 40)
        check(c.tcr0 == 0x3518 && c.tcr1 == 0xb518_0000 && c.startLevel == 0 && c.rootEntries == 2)
        check(IOPageTableConfig(coherentWalk: false).tcr0 == 0x2018)
        let s2 = IOPageTableConfig(stage: .two, inputBits: 40, outputBits: 40)
        check(s2.startLevel == 1 && s2.rootEntries == 1024 && s2.vtcr == 0x23558)
        check(IOPageTableConfig(stage: .two, inputBits: 44, outputBits: 44).vtcr == 0x43594)
        check(IOPageTableConfig.mair & 0xffffff == 0x04ff44)
        check(IOPageTableConfig.code(bits: 41) == 2 && IOPageTableConfig.bits(code: 5) == 48)
        check(!IOPageTableConfig(inputBits: 20).isValid && !IOPageTableConfig(inputBits: 52).isValid)
        check(!IOPageTableConfig(outputBits: 41).isValid)
        check(!IOPageTableConfig(stage: .two, inputBits: 44, outputBits: 40).isValid)

        for bits in [25, 30, 32, 39, 40, 48] {
            let mem = MockDMA()
            var t = IOPageTable(memory: mem, config: IOPageTableConfig(inputBits: bits, outputBits: 48))!
            let top = (UInt64(1) << UInt64(bits)) - 4096
            check(t.map(0x5000, to: 0xa000_1000, length: 0x3000) == .success)
            check(t.map(top, to: 0x12_3456_7000, length: 4096, access: .read) == .success)
            check(pa(walk(mem, root: t.root, bits: bits, 0x6123)) == 0xa000_2123)
            check(pa(walk(mem, root: t.root, bits: bits, top)) == 0x12_3456_7000)
            check(pa(walk(mem, root: t.root, bits: bits, top, write: true)) == nil)
            check(t.translate(0x7fff) == 0xa000_3fff && t.translate(0x8000) == nil)
            check(t.map(top, to: 0, length: 8192) == .invalidArgument)
            t.teardown()
            check(mem.live.isEmpty && !t.live && t.translate(0x5000) == nil)
            check(t.map(0, to: 0, length: 4096) == .notReady)
            t.teardown()
        }

        let mem = MockDMA()
        var a = arena()
        var t = IOPageTable(memory: mem, config: c, arena: &a, capacity: 16)!
        // Pages, then two blocks, then a page.
        check(t.map(0x1ff000, to: 0x803f_f000, length: 0x402000) == .success)
        check(t.lookup(0x1ff000)!.leafSize == 4096 && t.lookup(0x200000)!.leafSize == 2 << 20)
        check(t.lookup(0x600000)!.leafSize == 4096 && t.mappedBytes == 0x402000)
        check(pa(walk(mem, root: t.root, bits: 40, 0x512345)) == 0x8071_2345)
        check(t.translate(0x512345) == 0x8071_2345)
        let l = leaf(walk(mem, root: t.root, bits: 40, 0x200000))
        check(l & 3 == 1 && l & 0xffc == 0xe40 && l >> 53 == 3, "unprivileged rw uncached xn")
        check(t.unmap(0x200000, length: 4096) == .invalidArgument)
        check(t.unmap(0x600000, length: 8192) == .invalidArgument && t.translate(0x600000) != nil)
        check(t.map(0x100000, to: 0x8000_0000, length: 0x200000) == .busy && t.translate(0x100000) == nil)
        check(t.nextMapping(from: 0)!.address == 0x1ff000 && t.nextMapping(from: 0x200001 + 0x1fffff)!.address == 0x400000)
        check(t.nextMapping(from: 0x601000) == nil)
        check(t.unmap(0x1ff000, length: 0x402000) == .success && t.mappedBytes == 0)
        check(pa(walk(mem, root: t.root, bits: 40, 0x200000)) == nil)

        let attrs = IOPageTableAttributes(.read, memory: .cached, executable: true, privileged: true)
        check(t.map(0x1000, to: 0x8000_0000, length: 4096, attributes: attrs) == .success)
        check(t.lookup(0x1000)!.attributes == attrs)
        check(leaf(walk(mem, root: t.root, bits: 40, 0x1000)) == 0x8000_0000 | 0xf87)
        check(t.map(0x2000, to: 0x8000_0000, length: 4096, access: .write) == .success)
        check(t.lookup(0x2000)!.attributes.access == .readWrite)
        check(t.map(0x3000, to: 0x0809_0000, length: 4096, attributes: IOPageTableAttributes(memory: .device, executable: true)) == .success)
        let dev = leaf(walk(mem, root: t.root, bits: 40, 0x3000))
        check((dev >> 2) & 7 == 2 && dev >> 53 == 3)

        check(t.map(0x4001, to: 0, length: 4096) == .invalidArgument)
        check(t.map(0x4000, to: 1, length: 4096) == .invalidArgument)
        check(t.map(0x4000, to: 0, length: 0) == .invalidArgument)
        check(t.map(0x4000, to: 1 << 40, length: 4096) == .invalidArgument)
        check(t.map(0x4000, to: 0, length: 4096, access: IOMMUAccess(bits: 0)) == .invalidArgument)
        check(t.map(.max & ~0xfff, to: 0, length: 0x2000) == .invalidArgument)

        // Running out of records rolls back.
        let before = t.mappedBytes
        check(t.map(0x4000_0000, to: 0x8000_1000, length: 64 << 20) == .exhausted)
        check(t.mappedBytes == before && t.nextMapping(from: 0x4000_0000) == nil)
        check(IOPageTableInspector.lookup(0x1010, root: t.root, inputBits: 40) { mem.r64($0) }!.physical == 0x8000_0010)
        check(IOPageTableInspector.lookup(0x1010, root: t.root, inputBits: 40) { _ in nil } == nil)
        check(IOPageTableInspector.lookup(0, root: 0, inputBits: 60) { _ in 3 } == nil)
        check(IOPageTableInspector.lookup(0, root: 0, inputBits: 40) { _ in 1 } == nil)
        t.teardown()
        check(mem.live.isEmpty)

        var u = IOPageTable(memory: mem, config: IOPageTableConfig(inputBits: 48, upperHalf: true))!
        check(u.map(0xffff_0000_0040_0000, to: 0x8000_0000, length: 2 << 20) == .success)
        check(u.map(0xffff_ffff_ffff_f000, to: 0x9000_0000, length: 4096) == .success)
        check(u.translate(0xffff_ffff_ffff_ffff) == 0x9000_0fff && u.translate(0x400000) == nil)
        check(u.nextMapping(from: 0)!.address == 0xffff_0000_0040_0000)
        check(pa(walk(mem, root: u.root, bits: 48, 0xffff_0000_0040_0008)) == 0x8000_0008)
        u.teardown()

        var w = IOPageTable(memory: mem, config: s2)!
        check(w.root % 8192 == 0)
        check(w.map(0xff_0000_0000, to: 0x8000_0000, length: 4096, access: .write) == .success)
        check(pa(walk(mem, root: w.root, bits: 40, level: 1, 0xff_0000_0000, write: true, stage2: true)) == 0x8000_0000)
        check(pa(walk(mem, root: w.root, bits: 40, level: 1, 0xff_0000_0000, stage2: true)) == nil)
        check(w.lookup(0xff_0000_0000)!.attributes == IOPageTableAttributes(.write))
        w.teardown()

        let be = SimBackend()
        var n = IOPageTable(memory: IOPageTableBackend(be, coherent: false, limit: 1 << 36))!
        check(be.lastLimit == 1 << 36 && be.cleans > 0)
        let k = be.cleans
        check(n.map(0, to: 0x1000, length: 4096) == .success && be.cleans > k)
        n.teardown()
        check(be.mem.live.isEmpty)
        check(IOPageTable(memory: MockDMA(at: 1 << 41)) == nil)
        var small = arena(64)
        check(IOPageTable(memory: mem, arena: &small) == nil)
    }

    static func shared() {
        let m = MockRegs()
        var split = SMMURegisters(m)
        split.store64(0x1122_3344_5566_7788, 0x10)
        check(!split.isWide && m[0x10] == 0x5566_7788 && split.load64(0x10) == 0x1122_3344_5566_7788)
        let s = SimRegs(0x100); s.wide = [0x10]; hookTarget = s
        var wide = SMMURegisters(m, base: 0x1000, load: { hookCalls += 1; return hookTarget!.load64($0 - 0x1000) },
                                 store: { hookCalls += 1; hookTarget!.store64($0, $1 - 0x1000) })
        wide.store64(0xdead_beef_0000_0001, 0x10)
        check(wide.isWide && wide.load64(0x10) == 0xdead_beef_0000_0001 && hookCalls == 2)
        check(wide.load64(0x10000) == 0 && wide.load64(0x14) == 0 && hookCalls == 2)

        let map = keep(be32(0) + be32(0xc0) + be32(0x30000) + be32(0x100) + be32(0x100) + be32(0xc0) + be32(0x30100) + be32(0xff00))
        check(SMMUMap.lookup(map, rid: 0x108)! == (0xc0, 0x30108))
        check(SMMUMap.lookup(map, rid: 0x10008, mask: 0xffff)!.id == 0x30008)
        check(SMMUMap.lookup(map, rid: 0x10000) == nil && SMMUMap.lookup(keep([1, 2, 3]), rid: 0) == nil)
        check(SMMUv2Stream.encode(GraphResource(.dmaStream, value: 0x1c00, extra: 2)) == 0x0002_1c00)
        check(SMMUv2Stream.encode(GraphResource(.dmaStream, value: 0x10000)) == nil)
    }

    static func smmuv2Takeover() {
        let mem = MockDMA()
        var fw = IOPageTable(memory: mem)!
        check(fw.map(0xe000_0000, to: 0xe000_0000, length: 8 << 20) == .success)
        let s = SimV2(mem)
        s.firmware(0, stream: SMMUv2Stream.encode(id: 0x1c00, mask: 2), bank: 0, root: fw.root, asid: 2)

        var view = SMMUv2Inspector(regs: s)!
        check(view.info.groups == 16 && view.info.banks == 8 && view.info.inputBits == 40 && view.info.enabled)
        let m = view.mapping(stream: 0x1c02)!
        check(m.index == 0 && m.bank == 0 && m.route == .translate && SMMUv2Stream.mask(m.stream) == 2)
        check(view.mapping(stream: 0x1c01) == nil && view.mapping(99) == nil)
        check(view.bank(0)!.asid == 2 && view.bank(0)!.translating)
        check(view.translate(bank: 0, 0xe020_0010) { mem.r64($0) }!.physical == 0xe020_0010)
        check(rendered { view.describe(&$0) }.contains("ttbr0"))
        check(s.log.isEmpty)

        var d = v2(s, .qualcomm)
        check(d.inheritedStreams == 1 && !d.bypassQuirk && d.kind == .armSMMUv2)
        check(s.log.allSatisfy { $0.0 == 0xc00 + 15 * 4 }, "only the probe entry is touched")
        check(d.start() == .busy)

        let dom = d.createDomain()!
        check(d.attach(stream: 0x1c02, to: dom) == .denied)
        check(d.attach(stream: SMMUv2Stream.encode(id: 0x1c00, mask: 0xff), to: dom) == .denied)
        check(d.bypass(stream: 0x1c00) == .denied)
        let sid = SMMUv2Stream.encode(id: 0x40, mask: 1)
        check(d.attach(stream: sid, to: dom) == .success)
        let mine = d.mapping(stream: 0x41)!
        check(mine.index == 1 && mine.bank == 1 && !mine.inherited && d.mapping(0)!.inherited)
        check(d.context(domain: dom)!.asid == 3, "firmware ASID avoided")
        check(s[0x804] == 0x8001_0040)

        check(d.map(domain: dom, deviceAddress: 0x1000_0000, physicalAddress: 0xa000_0000, length: 0x2000, access: .readWrite) == .success)
        check(d.map(domain: dom, deviceAddress: 0x2000_0000, physicalAddress: 0xb000_0000, length: 0x1000, access: .read) == .success)
        check(s.access(0x40, 0x1000_1004) == 0xa000_1004 && s.access(0x41, 0x1000_0000, write: true) == 0xa000_0000)
        check(d.hardwareTranslate(domain: dom, 0x1000_1004) == 0xa000_1004 && d.hardwareTranslate(domain: dom, 0) == nil)
        check(d.translate(domain: dom, 0x1000_1004) == 0xa000_1004)
        check(s.access(0x1c00, 0xe000_0000) == 0xe000_0000, "display keeps scanning")

        check(d.unmap(domain: dom, deviceAddress: 0x1000_1000, length: 0x1000) == .success)
        check(s.access(0x40, 0x1000_1004) == nil, "stale TLB entry")
        check(d.peekFault(bank: 1)!.kind == .translation)
        check(d.poll() == 1 && d.poll() == 0)
        let f = d.nextFault()!
        check(f.kind == .translation && f.stream == 0x40 && f.address == 0x1000_1004 && !f.write && f.domain == dom)
        check(rendered { f.describe(&$0) }.contains("kind=translation"))
        check(s.access(0x41, 0x2000_0000, write: true) == nil && d.poll() == 1)
        let g = d.nextFault()!
        check(g.kind == .permission && g.write && g.stream == 0x41 && d.nextFault() == nil)
        for _ in 0..<20 { _ = s.access(0x40, 0); d.poll() }
        check(d.faultCount == 22 && d.droppedFaults == 4)

        let other = d.createDomain()!
        check(d.attach(stream: 0x40, to: other) == .busy && d.attach(stream: sid, to: other) == .busy)
        check(d.attach(stream: 0x8000, to: other) == .invalidArgument)
        check(d.destroyDomain(dom) == .busy)
        check(d.detach(stream: sid) == .success && d.detach(stream: sid) == .invalidArgument)
        check(d.mapping(stream: 0x40)!.route == .block)
        check(s.access(0x40, 0x2000_0000) == nil && d.poll() == 1 && d.lastFault!.kind == .blockedStream)
        check(d.destroyDomain(dom) == .success && d.destroyDomain(dom) == .invalidArgument)
        let again = d.createDomain()!
        check(again != dom && d.invalidate(domain: dom) == .invalidArgument)
        check(d.attach(stream: sid, to: again) == .success)

        check(d.bypass(stream: 0x77) == .success && s.access(0x77, 0x1234_5000) == 0x1234_5000)
        check(d.attach(stream: 0x77, to: again) == .busy)
        check(!s.wrote(0..<4) && !s.wrote(s.cb(0)..<s.cb(1)) && !s.wrote(0x800..<0x804))

        check(d.reclaim(stream: 0x1c00) == .success && d.inheritedStreams == 0)
        check(d.attach(stream: SMMUv2Stream.encode(id: 0x1c00, mask: 2), to: other) == .success)
        check(d.mapping(stream: 0x1c00)!.bank == 0)
        check(rendered { d.describe(&$0) }.contains("smmuv2"))
        check(d.stop() == .success && d.createDomain() == nil)
        fw.teardown()
        check(mem.live.isEmpty)

        // Firmware left the block off.
        let off = SimV2(mem, control: 0x401)
        var e = v2(off)
        check(off.log.isEmpty)
        let x = e.createDomain()!
        check(e.attach(stream: 5, to: x) == .success && off[0] & 0x401 == 0)
        check(off.access(9, 0x5000) == 0x5000 && off.access(5, 0x5000) == nil)
        check(e.stop() == .success && off[0] == 0x401)
        var h = v2(off)
        check(h.activate(blockUnmatched: true) == .success && off.access(9, 0x5000) == nil)

        let locked = SimV2(mem, control: 1); locked.lockControl = true
        var l = v2(locked)
        check(l.attach(stream: 1, to: l.createDomain()!) == .denied && l.lastError == 1 && l.step == .activate)
    }

    static func smmuv2Reset() {
        let mem = MockDMA()
        let s = SimV2(mem, groups: 4, banks: 2, pagesLog: 1)
        s.firmware(0, stream: 0x10, bank: 0, root: 0x8000_0000, asid: 1)
        s[0x10] = 1 << 26
        s[s.cb(0, 4)] = 3
        var d = v2(s, .mmu500, SMMUv2Options(mode: .reset, coherentWalk: false))
        check(s[0] & 0x1c13 == 0x1c12 && s[0x10] == 0x500 && s[0x800] == 0 && s[s.cb(0)] == 0)
        check(s.access(0x10, 0) == nil && d.poll() == 1 && d.nextFault()!.kind == .unknownStream)
        let a = d.createDomain()!, b = d.createDomain()!, c = d.createDomain()!
        check(d.attach(stream: 1, to: a) == .success && d.attach(stream: 2, to: b) == .success)
        check(s[s.cb(0, 4)] == 1 && s[s.cb(0, 0x30)] == 0x802018 && s[s.cb(0, 0x10)] == 0x38012)
        check(s[s.cb(0)] == 0x1027 && s[0x1000] == 0x1f300 && s[s.cb(0, 0x38)] == 0xf404_ff44)
        check(d.attach(stream: 3, to: c) == .exhausted)
        check(d.attach(stream: 3, to: a) == .success && d.attach(stream: 4, to: a) == .success)
        check(d.attach(stream: 5, to: a) == .exhausted)
        check(d.detach(stream: 4) == .success && s[0x80c] == 0)
        s.rejectMatch = true
        check(d.attach(stream: 6, to: a) == .denied && d.step == .stream)
        s.rejectMatch = false
        s.stuckSync = true
        check(d.invalidate(domain: a) == .timedOut && d.wedged && d.step == .sync)
        check(d.map(domain: a, deviceAddress: 0, physicalAddress: 0, length: 4096, access: .read) == .fault)
        check(d.stop() == .fault)

        // Stage 2 only.
        let s2 = SimV2(mem, id2: 0x9222, stages: 0b010)
        var e = v2(s2, .generic, SMMUv2Options(mode: .reset))
        let x = e.createDomain()!
        check(e.attach(stream: 7, to: x) == .success && s2[0x1800] == 0x10001)
        check(e.map(domain: x, deviceAddress: 0x4000_0000, physicalAddress: 0x8000_0000, length: 2 << 20, access: .write) == .success)
        check(s2.access(7, 0x4000_0040, write: true) == 0x8000_0040 && s2.access(7, 0x4000_0040) == nil)
        check(e.unmap(domain: x, deviceAddress: 0x4000_0000, length: 2 << 20) == .success)
        check(s2.access(7, 0x4000_0040, write: true) == nil && e.stop() == .success)

        // Extended stream IDs.
        let ext = SimV2(mem, control: 0x41a); ext[0x20] |= 0x100
        var f = v2(ext)
        let y = f.createDomain()!
        check(f.attach(stream: 0x9001, to: y) == .success && ext[0x800] == 0x9001 && ext[0xc00] == 0x400)
        check(f.map(domain: y, deviceAddress: 0x1000, physicalAddress: 0x2000, length: 4096, access: .read) == .success)
        check(ext.access(0x9001, 0x1000) == 0x2000)
        check(f.detach(stream: 0x9001) == .success && ext[0xc00] & 0x400 == 0)

        // Garbage geometry.
        var ar = arena()
        for bad: UInt32 in [0, .max, 0x0800_0010, 0x4800_0000] {
            let r = MockRegs(0x100000); r[0x20] = bad; r[0x24] = 0x6000_0010; r[0x28] = 0x1222
            check(SMMUv2Inspector(regs: SMMURegisters(r)) == nil)
        }
        let r = MockRegs(0x10000); r[0x20] = 0x4800_5e10; r[0x24] = 0x6000_0010; r[0x28] = 0x1222
        check(SMMUv2Inspector(regs: SMMURegisters(r)) == nil)
        r.apertureByteCount = 0x100000; r[0x28] = 0x4222
        check(SMMUv2(regs: SMMURegisters(r), memory: mem, clock: MockClock(), arena: &ar) == nil)
        r[0x28] = 0x1222
        var tiny = arena(100)
        check(SMMUv2(regs: SMMURegisters(r), memory: mem, clock: MockClock(), arena: &tiny) == nil)
    }

    static func smmuv2Qualcomm() {
        check(SMMUv2Variant(compatible: keep("qcom,glymur-smmu-500\0qcom,smmu-500\0arm,mmu-500\0")) == .qualcomm)
        check(SMMUv2Variant(compatible: keep("qcom,glymur-smmu-500\0qcom,adreno-smmu\0qcom,smmu-500\0arm,mmu-500\0")) == .adreno)
        check(SMMUv2Variant(compatible: keep("arm,mmu-500")) == .mmu500 && SMMUv2Variant(compatible: keep("arm,smmu-v3")) == nil)

        let mem = MockDMA()
        let s = SimV2(mem, groups: 186, banks: 111, pagesLog: 6)
        s[0x20] |= 1 << 26
        s.quirk = true
        for i in 0..<186 { s[0xc00 + UInt64(i) * 4] = 0x200ff }
        var d = v2(s, .qualcomm)
        check(d.bypassQuirk && s.log.count == 1 && s.log[0].0 == 0xc00 + 127 * 4)
        let dom = d.createDomain()!
        check(d.attach(stream: SMMUv2Stream.encode(id: 0x1400, mask: 1), to: dom) == .success)
        check(d.hardwareTranslate(domain: dom, 0) == nil)
        check(d.bypass(stream: 0x60) == .success && d.bypassBank == 110)
        check(s[0xc04] == 110 && s[0x1000 + 110 * 4] == 0x10000 && s.access(0x60, 0xabcd_0000) == 0xabcd_0000)
        check(d.mapping(stream: 0x60)!.route == .bypass)
        check(d.detach(stream: 0x60) == .success && s.access(0x60, 0xabcd_0000) == nil)
        check(d.setAuxiliaryControl(domain: dom, 1) == .success && s[s.cb(0, 4)] == 1)
        for i in 2..<128 { check(d.bypass(stream: UInt32(0x2000 + i)) == .success) }
        check(d.bypass(stream: 0x3000) == .exhausted)
        check(d.stop() == .success && !s.wrote(0..<4))

        // A pass-through bank firmware already uses is shared.
        let f = SimV2(mem, groups: 8, banks: 4, pagesLog: 1)
        f.quirk = true
        f[0x800] = 0x8000_0020; f[0xc00] = 3; f[0x100c] = 0x10000
        var e = v2(f, .qualcomm)
        check(e.bypassBank == 3 && e.bypass(stream: 0x21) == .success && f[0xc04] == 3 && !f.wrote(f.cb(3)..<f.cb(4)))
    }

    static func smmuv2Adreno() {
        var res = MockResources()
        check(V2.powerOn(&res, variant: .qualcomm) == .success && res.log.isEmpty)
        check(V2.powerOn(&res, variant: .adreno) == .success && res.log == ["domain  on", "clock hlos on"])
        V2.powerOff(&res, variant: .adreno)
        check(res.log.suffix(2) == ["clock hlos off", "domain  off"])
        var bad = MockResources(); bad.failing = ["hlos"]
        check(V2.powerOn(&bad, variant: .adreno) == .fault && bad.log.last == "domain  off")

        let mem = MockDMA()
        let s = SimV2(mem, groups: 25, banks: 25, pagesLog: 4, id2: 0x7522, control: 1)
        s[0x10] = 1 << 26
        var d = v2(s, .adreno)
        check(d.inputBits == 48 && d.outputBits == 40 && s[0x10] == 0)
        let gmu = d.createDomain()!
        check(d.attach(stream: 5, to: gmu) == .success && d.context(domain: gmu)!.bank == 1)
        check(d.createContext(domain: gmu) == nil)
        let gpu = d.createGPUDomain(split: true)!
        check(d.context(domain: gpu) == nil)
        check(d.attach(stream: 0, to: gpu) == .success && d.attach(stream: 1, to: gpu) == .success)
        let base = d.context(domain: gpu)!
        check(base.bank == 0 && base.ttbr0Offset == 0x20020 && base.tcr == 0xb510_3590)
        check(s[s.cb(0)] == 0x1127 && s[s.cb(0, 4)] == 0x303)
        let high: UInt64 = 0xffff_0001_0000_0000
        check(d.map(domain: gpu, deviceAddress: high, physicalAddress: 0xa000_0000, length: 0x10000, access: .readWrite) == .success)
        check(s.access(0, high) == 0xa000_0000 && s.access(0, 0x4000_0000) == nil)
        d.poll()

        let c1 = d.createContext(domain: gpu)!, c2 = d.createContext(domain: gpu)!
        check(d.map(context: c1, 0x4000_0000, to: 0xb000_0000, length: 4096) == .success)
        check(d.map(context: c2, 0x4000_0000, to: 0xc000_0000, length: 4096) == .success)
        let r1 = d.contextRegisters(c1)!, r2 = d.contextRegisters(c2)!
        check(r1.asid != r2.asid && r1.asid != base.asid && r1.ttbr0 >> 48 == UInt64(r1.asid) && r1.tcr & 0x80 == 0)
        check(d.switchContext(domain: gpu, to: c1) == .success && s[0x20020] == r1.ttbr0)
        check(s.access(1, 0x4000_0000) == 0xb000_0000 && s.access(0, high) == 0xa000_0000)
        check(d.destroyContext(c1) == .busy && d.context(domain: gpu) == r1)
        // The GPU switches on its own.
        s[r2.ttbr0Offset] = r2.ttbr0
        check(s.access(0, 0x4000_0000) == 0xc000_0000)
        check(d.unmap(context: c2, 0x4000_0000, length: 4096) == .success && s.access(0, 0x4000_0000) == nil)
        check(d.unmap(domain: gpu, deviceAddress: high, length: 0x10000) == .success && s.access(0, high) == nil)
        check(d.translate(context: c1, 0x4000_0000) == 0xb000_0000 && d.translate(context: c2, 0x4000_0000) == nil)

        check(d.setStall(domain: gpu, true) == .success)
        d.poll()
        check(s.access(0, 0x5000) == nil && d.poll() == 1 && d.lastFault!.stalled && s.resumed == 1)

        var mon = QualcommSecureMonitor(conduit: SimMonitor())
        check(d.grantGPUAccess(domain: gpu, monitor: &mon) == .success)
        let call = mon.conduit.calls.last!
        check(call.x0 == 0x4200_0c1b && call.x1 == 4 && call.x2 == 0xffff_0000 && call.x5 == 0xffff_ffff)
        mon.conduit.available = false
        check(d.grantGPUAccess(domain: gpu, monitor: &mon) == .unsupported)

        check(d.destroyContext(c2) == .success && d.contextRegisters(c2) == nil)
        check(d.switchContext(domain: gpu, to: nil) == .success && s[s.cb(0, 0x30)] & 0x80 != 0)
        let dup = d.createGPUDomain()!
        check(d.attach(stream: 2, to: dup) == .busy)
        check(d.stop() == .success && mem.live.isEmpty && s[0] == 1)

        var e = v2(s, .adreno, SMMUv2Options(mode: .reset))
        let auto = e.createDomain()!
        check(e.attach(stream: 0, to: auto) == .success && e.context(domain: auto)!.bank == 0)
        check(e.createContext(domain: auto) != nil && e.stop() == .success)
    }

    static func smmuv3() {
        check(SMMUv3Command.invalidateStream(0x30100, leaf: false) == (0x0003_0100_0000_0003, 0))
        check(SMMUv3Command.invalidateASID(5) == (0x0005_0000_0000_0011, 0))
        check(SMMUv3Command.invalidateVMID(5) == (0x0000_0005_0000_0028, 0))
        check(SMMUv3Command.abortStalled(9, tag: 0x42) == (0x0000_0009_0000_2044, 0x42))

        for layout in [SMMUv3Options.Layout.twoLevel, .linear] {
            let mem = MockDMA()
            let s = SimV3(mem)
            var d = v3(s, SMMUv3Options(layout: layout))
            check(d.kind == .armSMMUv3 && d.twoLevel == (layout == .twoLevel) && d.inputBits == 48 && d.outputBits == 44)
            check(s[0x88] == (layout == .twoLevel ? 0x10210 : 12) && s[0x28] == 0xd75 && s[0x24] == 0xd)
            check(s.ops() == [0x04, 0x46, 0x30, 0x46])
            let sid: UInt32 = layout == .twoLevel ? 0x8108 : 0x108
            check(s.access(sid, 0x1000) == nil)
            let dom = d.createDomain()!
            check(d.attach(stream: sid, to: dom) == .success && d.route(stream: sid) == .translate)
            check(d.attach(stream: sid, to: dom) == .success && d.bypass(stream: sid) == .busy)
            check(d.attach(stream: 1 << 20, to: dom) == .invalidArgument)
            check(d.map(domain: dom, deviceAddress: 0x1000_0000, physicalAddress: 0x4000_0000, length: 4 << 20, access: .readWrite) == .success)
            check(s.access(sid, 0x1020_0008) == 0x4020_0008)
            let e = s.ste(sid)!
            check(e[1] == 0xd6 && e[4] == 0x0001_e204_c000_3510 && e[7] == IOPageTableConfig.mair)
            d.poll(); while d.nextFault() != nil {}
            s.commands = []
            check(d.unmap(domain: dom, deviceAddress: 0x1020_0000, length: 2 << 20) == .success)
            check(s.ops() == [0x11, 0x46])
            check(s.access(sid, 0x1020_0008, write: true) == nil && d.poll() == 1)
            let f = d.nextFault()!
            check(f.kind == .translation && f.stream == sid && f.address == 0x1020_0008 && f.write && f.domain == dom)
            // Wrap both queues.
            for _ in 0..<300 {
                check(d.invalidate(domain: dom) == .success)
                _ = s.access(sid, 0x10)
                check(d.poll() == 1 && !d.nextFault()!.write)
            }
            check(s.access(0x00ff_ffff, 0) == nil && d.poll() == 1 && d.nextFault()!.kind == .unknownStream)
            check(d.bypass(stream: sid + 1) == .success && s.access(sid + 1, 0x777) == 0x777)
            check(d.detach(stream: sid + 1) == .success && s.access(sid + 1, 0x777) == nil)
            check(d.destroyDomain(dom) == .busy)
            check(d.detach(stream: sid) == .success && s.access(sid, 0x1000_0000) == nil)
            check(d.destroyDomain(dom) == .success && d.invalidate(domain: dom) == .invalidArgument)
            let again = d.createDomain()!
            check(d.attach(stream: sid, to: again) == .success && s.access(sid, 0x1000_0000) == nil)
            check(rendered { d.describe(&$0) }.contains("smmuv3"))
            check(d.stop() == .success && mem.live.isEmpty && s.access(sid, 0x1000) == nil)
        }

        // Laptop-like: firmware left it on, 20-bit IDs, stalls, hypervisor.
        let mem = MockDMA()
        let s = SimV3(mem, idr0: 0x080c_161b, idr1: 0x0e0f_0014, idr5: 0x72)
        let fw = mem.allocate(bytes: 4096, alignment: 4096)!
        mem.w64(fw.device, 9); mem.w64(fw.device + 128, 0xb)
        s[0x20] = 0xd; s[0x24] = 0xd; s[0x80] = fw.device; s[0x88] = 6; s[0x50] = 5; s[0x54] = 5; s[0x60] = 4
        var o = SMMUv3Options(); o.handoff = .refuse
        var r = v3(s, o, start: false)
        check(r.start() == .busy && r.step == .handoff && s.log.isEmpty && mem.live.count == 1)
        let seen = r.inspect()
        check(seen.enabled && seen.errors == 4 && seen.route(stream: 0) { mem.r64($0) } == .bypass)
        check(seen.route(stream: 2) { mem.r64($0) } == .translate && seen.route(stream: 1) { mem.r64($0) } == .block)
        check(seen.route(stream: 64) { mem.r64($0) } == nil)

        o = SMMUv3Options(coherent: false); o.interrupts = true
        var d = v3(s, o)
        check(d.inherited.enabled && s.abortedAtDisable == true && d.streamBits == 20 && d.inputBits == 48)
        check(s.ops() == [0x04, 0x46, 0x20, 0x46, 0x30, 0x46] && s[0x28] == 0x820 && s[0x24] == 0x1d && s[0x54] == 5)
        check(s[0x64] == 4)
        let dom = d.createDomain()!
        check(d.attach(stream: 0x70100, to: dom) == .success && s.ste(0x70100)![1] == 0x0800_0082)
        check(d.bypass(stream: 0x30000) == .success && s.ste(0x30000)![1] == 1 << 44)
        s.commands = []
        s.event(0x13, 0x70100, 1 << 31 | 0x55, 0x9000)
        check(d.poll() == 1 && d.nextFault()!.stalled && s.commands[0] == (0x0007_0100_0000_2044, 0x55))
        for _ in 0..<130 { s.event(0x10, 0x70100) }
        check(d.poll() == 128 && d.eventOverflows == 1 && d.droppedFaults == 96 && d.poll() == 0 && d.eventOverflows == 1)
        s[0x60] ^= 4
        d.poll()
        check(d.globalErrors == 4 && s[0x60] == s[0x64])
        check(d.stop(passTraffic: true) == .success && s.access(1, 0x1000) == 0x1000)
        mem.free(fw)

        // Stage 2 only, single register page.
        let s2 = SimV3(mem, idr0: 0x0940_0019, idr1: 0x0108_0008, idr5: 0x12, size: 0x10000)
        var e = v3(s2)
        check(!e.twoLevel && e.inputBits == 40)
        let x = e.createDomain()!
        check(e.attach(stream: 3, to: x) == .success)
        check(e.map(domain: x, deviceAddress: 0x80_0000_0000, physicalAddress: 0x4000_0000, length: 4096, access: .read) == .success)
        check(s2.access(3, 0x80_0000_0000) == 0x4000_0000 && s2.access(3, 0x80_0000_0000, write: true) == nil)
        check(e.poll() == 1 && e.nextFault()!.kind == .permission)
        check(e.unmap(domain: x, deviceAddress: 0x80_0000_0000, length: 4096) == .success && s2.ops().suffix(2) == [0x28, 0x46])
        check(s2.access(3, 0x80_0000_0000) == nil && e.stop() == .success && mem.live.isEmpty)
    }

    static func smmuv3Errors() {
        let mem = MockDMA()
        for (i0, i1, i5): (UInt64, UInt64, UInt64) in [(0, 0, 0), (0xffff_ffff, 0, 0), (0x1b, 0x2273_0010, 0x74),
                                                       (0x1b, 0x0273_0010, 0x44), (0x1b, 0x0030_0010, 0x74), (0x60_001b, 0x0273_0010, 0x74)] {
            let s = SimV3(mem, idr0: i0, idr1: i1, idr5: i5)
            var d = v3(s, start: false)
            check(d.start() == .unsupported && d.step == .probe && s.log.isEmpty)
        }
        var d = v3(SimV3(mem, idr0: 0x1b), SMMUv3Options(layout: .twoLevel), start: false)
        check(d.start() == .unsupported)

        mem.limit = 8192
        let s0 = SimV3(mem)
        d = v3(s0, start: false)
        check(d.start() == .exhausted && mem.live.isEmpty && s0.log.isEmpty)
        mem.limit = .max

        let s1 = SimV3(mem); s1.hang = true
        d = v3(s1, start: false)
        check(d.start() == .timedOut && d.step == .invalidate && mem.live.isEmpty)
        let s2 = SimV3(mem); s2.stuckControl = true; s2.hang = true
        d = v3(s2, start: false)
        check(d.start() == .timedOut && d.step == .invalidate && !mem.live.isEmpty)

        let s = SimV3(mem)
        d = v3(s, start: false)
        check(d.createDomain() == nil && d.bypass(stream: 1) == .notReady)
        check(d.start() == .success)
        let dom = d.createDomain()!
        check(d.attach(stream: 8, to: dom) == .success)
        s.reject = 0x11
        check(d.invalidate(domain: dom) == .fault && d.lastError == 1 && !d.wedged && d.globalErrors == 1)
        check(d.invalidate(domain: dom) == .success)
        s.reject = 0x03
        check(d.attach(stream: 9, to: dom) == .fault)
        check(d.detach(stream: 8) == .success && d.destroyDomain(dom) == .busy && d.detach(stream: 9) == .success)
        s.hang = true
        check(d.invalidate(domain: dom) == .timedOut && d.wedged && d.step == .command)
        check(d.destroyDomain(dom) == .fault && d.createDomain() == nil)
        check(d.stop() == .success)
    }

    static func gicITS() {
        check(GICITSCommand.mapDevice(0xb0100, table: 0x8_8000_1000, eventBits: 5) == (0x000b_0100_0000_0008, 4, 0x8000_0008_8000_1000))
        check(GICITSCommand.mapCollection(3, target: 0x1714_0000) == (9, 0, 0x8000_0000_1714_0003))
        check(GICITSCommand.mapEvent(8, 2, line: 8194, collection: 1) == (0x8_0000_000a, 0x2002_0000_0002, 1))
        check(GICITSCommand.sync(target: 0x50000) == (5, 0, 0x50000))

        // QEMU-like.
        let mem = MockDMA()
        let rd = SimRedistributors()
        let s = SimITS(mem, rd)
        var g = its(s)
        check(g.allocate(device: 8, count: 1) == nil && g.lastStatus == .notReady)
        check(g.start() == .success && g.step == .ready && g.start() == .busy)
        check(g.indirect && g.deviceBits == 16 && g.tablePageBytes == 0x10000 && g.lineCapacity == 8192)
        check(rd[0x70] & 0xfff == 0x78d && rd[0x78] & 0xffff == 0x780 && rd[0] == 1)
        check(s[0x100] & 0xc000_0000_0000_0fff == 0xc000_0000_0000_0600)
        check(s.ops() == [9, 5, 0xd, 5] && s.commands[0][2] == 0x8000_0000_0004_0000)
        check(g.findRedistributor(affinity: 0x100) == 0x20000 && g.findRedistributor(affinity: 0x900) == nil)
        check(g.addRedistributor(offset: 0) == .busy && g.addRedistributor(offset: 0x20000) == .success)
        check(g.addRedistributor(offset: 0x40000) == .invalidArgument)

        s.commands = []
        let a = g.allocate(device: 8, count: 4)!
        check(a.firstLine == 8192 && a.count == 4)
        check(s.ops() == [8, 0xa, 0xa, 0xa, 0xa, 5, 0xc, 0xc, 0xc, 0xc, 5])
        let m = g.message(device: 8, index: 3)!
        check(m == MSIMessage(address: 0x0809_0040, data: 3) && g.message(device: 8, index: 4) == nil)
        s.raise(8, UInt64(m.data))
        check(s.delivered.count == 1 && s.delivered[0] == (8195, 0) && s.props[8195] == 0xa3)
        check(g.setMasked(line: 8195, true) == .success)
        s.raise(8, 3)
        check(s.delivered.count == 1)
        check(g.setMasked(line: 8195, false) == .success && g.trigger(line: 8195) == .success && s.delivered.count == 2)
        check(g.clear(line: 8195) == .success && s.delivered.isEmpty)
        check(g.configure(line: 8192, trigger: .edgeRising) == .success && g.configure(line: 8192, trigger: .levelHigh) == .unsupported)
        check(g.setMasked(line: 9000, true) == .invalidArgument && g.trigger(line: 3) == .invalidArgument)

        check(g.allocate(device: 8, count: 1) == nil && g.lastStatus == .busy)
        check(g.allocate(device: 0x10000, count: 1) == nil && g.lastStatus == .invalidArgument)
        check(g.allocate(device: 9, count: 0) == nil && g.allocate(device: 9, count: 1, collection: 2) == nil)
        // More commands than the queue holds.
        let b = g.allocate(device: 0x4000, count: 200, collection: 1, enabled: false)!
        check(b.firstLine == 8196 && g.retarget(device: 8, collection: 1) == .success)
        s.raise(8, 0); s.raise(0x4000, 199)
        check(s.delivered.count == 1 && s.delivered[0] == (8192, 1))

        let p = UnsafeMutablePointer<ITS>.allocate(capacity: 1)
        p.initialize(to: g)
        var disp = IRQDispatcher(chip: ITS.chip(p), actions: storage(4), lines: storage(4))
        check(disp.request(line: b.firstLine + 199, trigger: .edgeRising, owner: 1) { _, _ in 1 } == .success)
        s.raise(0x4000, 199)
        check(s.delivered.last! == (b.firstLine + 199, 1))
        g = p.pointee
        check(g.release(device: 8) == .success && g.release(device: 8) == .invalidArgument && g.allocation(device: 8) == nil)
        check(g.allocate(device: 9, count: 1)!.firstLine == 8192)
        check(rendered { g.describe(&$0) }.contains("devices=2"))
        check(g.stop() == .success && mem.live.isEmpty && rd[0] == 0 && s.devices.isEmpty)

        // Laptop-like: GICv4.1, physical targets, wide IDs, left enabled.
        let rd4 = SimRedistributors(base: 0x1708_0000, count: 3, v4: true)
        let t = SimITS(mem, rd4, typer: 0x120_000a_f3f3 & ~0x3e000 | 19 << 13 | 1 << 19 | 3,
                       basers: [0x0107_0000_0000_0000, 0x0401_0000_0000_0000, 0x0207_0000_0000_0000])
        t[0] = 1; rd4[0] = 1
        var h = its(t, gicd: nil)
        check(h.start() == .success && h.deviceBits == 20 && t[0x110] >> 63 == 1)
        check(h.findRedistributor(affinity: 0x200) == 0x80000 && h.addRedistributor(offset: 0x80000) == .success)
        check(t.commands[4][2] == 0x8000_0000_1710_0001)
        let c = h.allocate(device: 0xf0100, count: 32, collection: 1)!
        check(h.allocate(device: 0x460, count: 1) != nil)
        t.raise(0xf0100, 31)
        check(t.delivered[0] == (c.firstLine + 31, 2))
        rd4.sticky = true
        check(h.stop() == .busy && mem.live.count == 3, "tables still in use are kept")
    }

    static func gicITSErrors() {
        let mem = MockDMA()
        // Flat table, fixed 4 KiB pages, no shareability, hardware collections.
        let rd = SimRedistributors(); rd.shareable = false
        let s = SimITS(mem, rd, typer: 0x0201_ef71, basers: [0x0107_0000_0000_0000])
        s.shareable = false; s.canIndirect = false; s.fixedPage = 0
        var g = its(s, gicd: 0x037a_0008 | 9 << 11)
        check(g.start() == .success && !g.indirect && g.nonCoherent && g.tablePageBytes == 4096 && g.lineCapacity == 1024)
        check((s[0x100] >> 59) & 7 == 1 && (rd[0x70] >> 7) & 7 == 1 && s[0x100] & 0xff == 127)
        check(g.allocate(device: 0xffff, count: 512) != nil && g.allocate(device: 1, count: 513) == nil && g.lastStatus == .exhausted)
        check(g.addRedistributor(offset: 0x20000) == .success)
        s.stallOn = 0x0c
        check(g.setMasked(line: 8192, true) == .fault && g.wedged && g.step == .command && g.lastError & 1 == 1)
        check(g.allocate(device: 2, count: 1) == nil)
        check(g.stop() == .success && mem.live.isEmpty)

        var o = GICITSOptions(); o.deviceBits = 10; o.coherent = false
        let t = SimITS(mem, SimRedistributors())
        g = its(t, o)
        check(g.start(redistributor: nil) == .success && !g.indirect && g.collectionCount == 0)
        check(g.allocate(device: 1, count: 1) == nil && g.addRedistributor(offset: 0) == .success)
        t.hang = true
        check(g.allocate(device: 1, count: 1) == nil && g.lastStatus == .timedOut)
        check(g.stop() == .success && mem.live.count == 1)

        let fresh = MockDMA()
        let u = SimITS(fresh, SimRedistributors()); u[0] = 1; u.neverQuiet = true
        g = its(u)
        check(g.start() == .timedOut && g.step == .quiesce)
        g = its(SimITS(fresh, SimRedistributors(), typer: 0))
        check(g.start() == .unsupported)
        fresh.limit = 0x10000
        let w = SimITS(fresh, SimRedistributors())
        g = its(w)
        check(g.start() == .exhausted && fresh.live.isEmpty && w[0x100] >> 63 == 0)
        fresh.limit = .max
        let stuck = SimRedistributors(); stuck[0] = 1; stuck.sticky = true
        g = its(SimITS(fresh, stuck))
        check(g.start() == .busy && g.step == .redistributor && g.addRedistributor(offset: 0x20000) == .success)
        check(g.stop() == .busy && fresh.live.count == 2)

        var a = arena()
        check(ITS(regs: w, base: 0, redistributors: rd, redistributorBase: 0, memory: fresh, clock: MockClock(),
                  distributorType: 0x0078_0008, arena: &a) == nil)
        o.idBits = 12
        check(ITS(regs: w, base: 0, redistributors: rd, redistributorBase: 0, memory: fresh, clock: MockClock(), options: o, arena: &a) == nil)
    }

    static func streamDMA() {
        let mem = MockDMA()
        let s = SimV3(mem)
        let mmu = share(v3(s))
        let be = SimBackend()
        var a = arena()

        var iso = SMMUStreamDMA(driver: mmu, backend: be, stream: 0x10, coherent: false, arena: &a)!
        let b1 = roundTrip(&iso, 5000), b2 = roundTrip(&iso, 0x10000, align: 0x10000)
        check(b1.device == 0x1000_0000 && b1.length == 0x2000 && b2.device % 0x10000 == 0 && b2.device > b1.device + 0x2000)
        check(be.cleans >= 4 && be.invalidates >= 4)
        check(s.access(0x10, b1.device + 0x1000) == b1.physical + 0x1000)
        check(s.access(0x10, b1.device + 0x2000) == nil && s.access(0x10, b1.physical) == nil)
        let table = mmu.driver.pointee.table(domain: iso.domain!)!
        check(table.lookup(b1.device)!.attributes.memory == .uncached)
        release(&iso, b1)
        check(s.access(0x10, b1.device) == nil && be.mem.live.count == 1)
        let fb = iso.mapFixed(physical: 0xe000_0800, length: 0x1000, access: .read)!
        check(fb & 0xfff == 0x800 && s.access(0x10, fb) == 0xe000_0800)
        check(iso.unmapFixed(fb) == .success && s.access(0x10, fb) == nil)

        // An MSI from the same device travels through the SMMU.
        let rd = SimRedistributors()
        let t = SimITS(mem, rd)
        var g = its(t)
        check(g.start() == .success)
        let irq = g.allocate(device: 0x10, count: 2)!
        let m0 = iso.mapDoorbell(g.message(device: 0x10, index: 0)!)!, m1 = iso.mapDoorbell(g.message(device: 0x10, index: 1)!)!
        check(m0.address == m1.address && m0.address != g.doorbell && s.access(0x10, m1.address, write: true) == 0x0809_0040)
        check(mmu.driver.pointee.table(domain: iso.domain!)!.lookup(m0.address)!.attributes.memory == .device)
        t.raise(0x10, UInt64(m1.data))
        check(t.delivered[0].line == irq.firstLine + 1)
        let b3 = iso.allocate(bytes: 100)!
        check(mmu.driver.pointee.table(domain: iso.domain!)!.lookup(b3.device)!.attributes.memory == .uncached)
        check(!mmu.driver.pointee.table(domain: iso.domain!)!.lookup(b3.device)!.attributes.executable)
        check(iso.allowExecution() == .success)
        let code = iso.allocate(bytes: 4096)!
        check(mmu.driver.pointee.table(domain: iso.domain!)!.lookup(code.device)!.attributes.executable)
        release(&iso, code)
        release(&iso, b2); release(&iso, b3)
        check(iso.close() == .success && iso.allocate(bytes: 10) == nil && mmu.driver.pointee.route(stream: 0x10) == .block)

        var id = SMMUStreamDMA(driver: mmu, backend: be, requirements: DMARequirements(translation: .iommu, addressBits: 32, coherent: true, streamID: 0x20),
                               mode: .identity, arena: &a)!
        let cleans = be.cleans
        let i1 = roundTrip(&id, 4096), i2 = roundTrip(&id, 8192)
        check(i1.device == i1.physical && i2.device == i1.device + 4096 && be.lastLimit == 1 << 32 && be.cleans == cleans)
        check(s.access(0x20, i2.device + 8) == i2.physical + 8 && s.access(0x20, i2.device + 8192) == nil)
        check(mmu.driver.pointee.table(domain: id.domain!)!.lookup(i1.device)!.attributes.memory == .cached)
        check(id.mapFixed(physical: 0xe000_0000, length: 2 << 20) == 0xe000_0000 && id.mapFixed(physical: i1.physical, length: 4096) == nil)
        check(id.mapDoorbell(MSIMessage(address: 0x1705_0040, data: 1))!.address == 0x1705_0040)
        release(&id, i1); release(&id, i2)
        check(id.close() == .success)

        var by = SMMUStreamDMA(driver: mmu, backend: be, stream: 0x30, mode: .bypass, coherent: true, arena: &a)!
        let p = roundTrip(&by, 4096)
        check(p.device == p.physical && s.access(0x30, 0x1234) == 0x1234 && by.domain == nil)
        check(SMMUStreamDMA(driver: mmu, backend: be, stream: 0x30, coherent: true, arena: &a) == nil)
        release(&by, p)
        check(by.close() == .success && s.access(0x30, 0x1234) == nil)
        check(SMMUStreamDMA(driver: mmu, backend: be, requirements: DMARequirements(translation: .identity), arena: &a) == nil)
        var narrow = SMMUStreamDMA(driver: mmu, backend: be, requirements: DMARequirements(translation: .iommu, addressBits: 28, streamID: 0x40), arena: &a)!
        let n = narrow.allocate(bytes: 4096)!
        check(n.device < 1 << 28)
        release(&narrow, n)
        check(narrow.close() == .success)

        // IsolatedDMA used directly through DeviceDMA.
        let dom = DMAIsolationDomain(driver: mmu, stream: 0x50, byteBudget: 1 << 20, storage: storage(4))!
        var al = DeviceAddressAllocator(aperture: MMIORange(base: 0x10000, length: 0x10000), storage: storage(4))!
        check(al.reserve(0x14000, 0x1000) != nil && al.reserve(0x15000, 0x1000) == nil && al.reserve(0x13000, 0x1000) == nil)
        check(al.reserve(0x12000, 0x1000) != nil && al.reserve(0x20000, 0x1000) == nil && al.reserve(0x18001, 0x1000) == nil)
        check(al.free(0x14000) && al.free(0x12000))
        var raw = IsolatedDMA(backend: be, domain: dom, addresses: al, coherent: true)
        let r1 = roundTrip(&raw, 100, align: 0x4000)
        check(r1.device == 0x10000)
        release(&raw, r1)
        check(raw.lastRelease == .success)
        release(&raw, r1)
        check(raw.lastRelease == .invalidArgument)
        let r2 = raw.allocate(bytes: 4096)!
        check(raw.free(r2) == .success && raw.close() == .success)

        // The same builder over SMMUv2.
        let v = SimV2(mem)
        let m2 = share(v2(v))
        var two = SMMUStreamDMA(driver: m2, backend: be, stream: SMMUv2Stream.encode(id: 0x80, mask: 1),
                                coherent: true, arena: &a)!
        check(two.allowExecution() == .success)
        let q = roundTrip(&two, 4096)
        check(m2.driver.pointee.table(domain: two.domain!)!.lookup(q.device)!.attributes.executable)
        check(v.access(0x81, q.device) == q.physical)
        release(&two, q)
        check(two.close() == .success && be.mem.live.isEmpty)
    }
}
