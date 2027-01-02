import SwiftOSDriverCore

/// Register offsets for one shared interrupt in a GICv3 distributor.
struct GICSharedLine {
    var group: UInt64
    var enable: UInt64
    var disable: UInt64
    var pend: UInt64
    var unpend: UInt64
    var deactivate: UInt64
    var bit: UInt32
    var priority: UInt64
    var priorityShift: UInt32
    var config: UInt64
    var edge: UInt32
    var route: UInt64

    init?(_ id: UInt32) {
        let n: UInt64, word: UInt64, base: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
        if id >= 32 && id < 1020 {
            n = UInt64(id)
            base = (0x80, 0x100, 0x180, 0x200, 0x280, 0x380, 0x400, 0xc00, 0x6000)
        } else if id >= 4096 && id < 5120 {
            n = UInt64(id - 4096)
            base = (0x1000, 0x1200, 0x1400, 0x1600, 0x1800, 0x1c00, 0x2000, 0x3000, 0x8000)
        } else { return nil }
        word = (n / 32) * 4
        group = base.0 + word; enable = base.1 + word; disable = base.2 + word
        pend = base.3 + word; unpend = base.4 + word; deactivate = base.5 + word
        bit = 1 << UInt32(n % 32)
        priority = base.6 + (n & ~3)
        priorityShift = UInt32(n % 4) * 8
        config = base.7 + (n / 16) * 4
        edge = 2 << UInt32((n % 16) * 2)
        route = base.8 + n * 8
    }
}

/// What firmware had configured for a line this kernel borrowed.
struct GICBorrowedLine {
    var id: UInt32 = 0
    var group: UInt32 = 0
    var config: UInt32 = 0
    var priority: UInt32 = 0
    var routeLow: UInt32 = 0
    var routeHigh: UInt32 = 0
}

/// GICv3 distributor with standard and extended SPIs. It masks what
/// firmware left enabled and puts everything back in `restore`.
struct BringUpGIC<Registers: RegisterAccess> {
    static var priority: UInt32 { 0xa0 }
    static var savedWords: Int { 64 }
    static var borrowLimit: Int { 8 }

    var d: Registers
    let typer: UInt32
    let identity: UInt32
    let savedControl: UInt32
    let sharedCount: UInt32
    let extendedCount: UInt32
    let saved: UnsafeMutablePointer<UInt32>
    let borrowed: UnsafeMutablePointer<GICBorrowedLine>
    private(set) var borrowedCount = 0
    private(set) var maskedCount = 0
    private(set) var active = false

    /// `saved` holds `savedWords` words and `borrowed` holds `borrowLimit`.
    init?(distributor: Registers, saved: UnsafeMutablePointer<UInt32>,
          borrowed: UnsafeMutablePointer<GICBorrowedLine>) {
        guard distributor.apertureByteCount >= 0x10000 else { return nil }
        d = distributor
        self.saved = saved
        self.borrowed = borrowed
        typer = d.read32(0x4)
        identity = d.read32(0x8)
        savedControl = d.read32(0x0)
        // GICD_PIDR2 names the architecture revision.
        let revision = (d.read32(0xffe8) >> 4) & 0xf
        guard revision == 3 || revision == 4 else { return nil }
        sharedCount = min((typer & 0x1f) + 1, 32) * 32
        extendedCount = typer & 0x100 != 0 ? ((typer >> 27) + 1) * 32 : 0
    }

    var securityDisabled: Bool { savedControl & 0x40 != 0 }

    static func isValid(_ id: UInt32) -> Bool { id < 1020 || (id >= 1056 && id < 1120) || (id >= 4096 && id < 5120) }
    static func isSpurious(_ id: UInt32) -> Bool { id >= 1020 && id < 1024 }

    func supports(_ id: UInt32) -> Bool {
        (id >= 32 && id < min(sharedCount, 1020)) || (id >= 4096 && id - 4096 < extendedCount)
    }

    /// Affinity routing and non-secure group 1, in either security layout.
    var runningControl: UInt32 { (savedControl & 0x40) | 0x10 | 0x02 }

    mutating func settle() -> Bool {
        var spins = 0
        while d.read32(0) & 0x8000_0000 != 0 {
            spins += 1
            if spins > 2_000_000 { return false }
            d.relax()
        }
        return true
    }

    private func bank(_ i: Int) -> (enable: UInt64, disable: UInt64)? {
        if i >= 1 && i < Int(sharedCount / 32) { return (0x100 + UInt64(i) * 4, 0x180 + UInt64(i) * 4) }
        if i >= 32 && i - 32 < Int(extendedCount / 32) {
            return (0x1200 + UInt64(i - 32) * 4, 0x1400 + UInt64(i - 32) * 4)
        }
        return nil
    }

    mutating func takeOver() -> Bool {
        d.write32(savedControl & 0x70, 0)
        guard settle() else { return false }
        maskedCount = 0
        var i = 0
        while i < Self.savedWords {
            saved[i] = 0
            if let b = bank(i) {
                saved[i] = d.read32(b.enable)
                maskedCount += saved[i].nonzeroBitCount
                if saved[i] != 0 { d.write32(saved[i], b.disable) }
            }
            i += 1
        }
        active = true
        guard settle() else { return false }
        d.write32(runningControl, 0)
        return settle()
    }

    /// Routes a shared line to the CPU with `affinity` and enables it.
    mutating func borrow(_ id: UInt32, edge: Bool, affinity: UInt64) -> Bool {
        guard active, supports(id), borrowedCount < Self.borrowLimit, let l = GICSharedLine(id) else { return false }
        var s = GICBorrowedLine(id: id)
        s.group = d.read32(l.group)
        s.config = d.read32(l.config)
        s.priority = d.read32(l.priority)
        s.routeLow = d.read32(l.route)
        s.routeHigh = d.read32(l.route + 4)
        borrowed[borrowedCount] = s
        borrowedCount += 1
        d.write32(l.bit, l.disable)
        guard settle() else { return false }
        d.write32(l.bit, l.unpend)
        d.write32(l.bit, l.deactivate)
        d.write32(s.group | l.bit, l.group)
        d.write32(edge ? s.config | l.edge : s.config & ~l.edge, l.config)
        d.write32((s.priority & ~(0xff << l.priorityShift)) | Self.priority << l.priorityShift, l.priority)
        d.write32(UInt32(truncatingIfNeeded: affinity & 0xff_ffff), l.route)
        d.write32(UInt32(truncatingIfNeeded: (affinity >> 32) & 0xff), l.route + 4)
        d.write32(l.bit, l.enable)
        d.barrier()
        return d.read32(l.enable) & l.bit != 0
    }

    mutating func raise(_ id: UInt32) {
        if let l = GICSharedLine(id) { d.write32(l.bit, l.pend); d.barrier() }
    }

    mutating func unmask(_ id: UInt32) {
        if let l = GICSharedLine(id) { d.write32(l.bit, l.enable); d.barrier() }
    }

    mutating func mask(_ id: UInt32) {
        if let l = GICSharedLine(id) { d.write32(l.bit, l.disable); _ = settle() }
    }

    mutating func giveBack(_ id: UInt32) {
        var i = 0
        while i < borrowedCount {
            if borrowed[i].id == id, let l = GICSharedLine(id) {
                let s = borrowed[i]
                d.write32(l.bit, l.disable)
                _ = settle()
                d.write32(l.bit, l.unpend)
                d.write32(l.bit, l.deactivate)
                d.write32((d.read32(l.group) & ~l.bit) | (s.group & l.bit), l.group)
                d.write32((d.read32(l.config) & ~l.edge) | (s.config & l.edge), l.config)
                let m: UInt32 = 0xff << l.priorityShift
                d.write32((d.read32(l.priority) & ~m) | (s.priority & m), l.priority)
                d.write32(s.routeLow, l.route)
                d.write32(s.routeHigh, l.route + 4)
                borrowedCount -= 1
                borrowed[i] = borrowed[borrowedCount]
                return
            }
            i += 1
        }
    }

    mutating func restore() -> Bool {
        guard active else { return true }
        while borrowedCount > 0 { giveBack(borrowed[borrowedCount - 1].id) }
        d.write32(runningControl & 0x70, 0)
        var ok = settle()
        var i = 0
        while i < Self.savedWords {
            if saved[i] != 0, let b = bank(i) { d.write32(saved[i], b.enable) }
            i += 1
        }
        d.write32(savedControl & 0x7fff_ffff, 0)
        ok = settle() && ok
        active = false
        return ok
    }
}

/// The redistributor of one CPU. `r` spans the whole redistributor region.
struct BringUpRedistributor<Registers: RegisterAccess> {
    var r: Registers
    var base: UInt64 = 0
    var savedWaker: UInt32 = 0
    var savedGroup: UInt32 = 0
    var savedEnabled: UInt32 = 0
    var savedConfig: UInt32 = 0
    var used: UInt32 = 0
    var active = false

    init(_ r: Registers) { self.r = r }

    /// Finds the frame whose affinity matches `packed`.
    mutating func find(_ packed: UInt32, stride: UInt64) -> Bool {
        var o: UInt64 = 0
        while o + 0x20000 <= r.apertureByteCount {
            let low = r.read32(o + 0x8)
            if r.read32(o + 0xc) == packed { base = o; return true }
            if low & 0x10 != 0 { return false }
            o += stride >= 0x20000 ? stride : (low & 2 != 0 ? 0x40000 : 0x20000)
        }
        return false
    }

    private mutating func wait(_ offset: UInt64, _ mask: UInt32) -> Bool {
        var spins = 0
        while r.read32(base + offset) & mask != 0 {
            spins += 1
            if spins > 2_000_000 { return false }
            r.relax()
        }
        return true
    }

    var sgi: UInt64 { base + 0x10000 }

    mutating func takeOver() -> Bool {
        savedWaker = r.read32(base + 0x14)
        if savedWaker & 2 != 0 { r.write32(savedWaker & ~2, base + 0x14) }
        guard wait(0x14, 4) else { return false }
        savedGroup = r.read32(sgi + 0x80)
        savedEnabled = r.read32(sgi + 0x100)
        savedConfig = r.read32(sgi + 0xc04)
        r.write32(0xffff_ffff, sgi + 0x180)
        used = 0
        active = true
        return wait(0, 8)
    }

    mutating func enable(_ id: UInt32, edge: Bool = false) -> Bool {
        guard active, id < 32 else { return false }
        let bit: UInt32 = 1 << id
        used |= bit
        r.write32(bit, sgi + 0x280)
        r.write32(bit, sgi + 0x380)
        r.write32(r.read32(sgi + 0x80) | bit, sgi + 0x80)
        if id >= 16 {
            let e: UInt32 = 2 << ((id - 16) * 2)
            let c = r.read32(sgi + 0xc04)
            r.write32(edge ? c | e : c & ~e, sgi + 0xc04)
        }
        let p = sgi + 0x400 + UInt64(id & ~3)
        let shift = (id % 4) * 8
        r.write32((r.read32(p) & ~(0xff << shift)) | 0xa0 << shift, p)
        r.write32(bit, sgi + 0x100)
        r.barrier()
        return r.read32(sgi + 0x100) & bit != 0
    }

    mutating func disable(_ id: UInt32) {
        guard active, id < 32 else { return }
        r.write32(1 << id, sgi + 0x180)
        _ = wait(0, 8)
    }

    mutating func restore() {
        guard active else { return }
        r.write32(0xffff_ffff, sgi + 0x180)
        _ = wait(0, 8)
        r.write32(used, sgi + 0x280)
        r.write32(used, sgi + 0x380)
        r.write32(savedGroup, sgi + 0x80)
        r.write32(savedConfig, sgi + 0xc04)
        r.write32(savedEnabled, sgi + 0x100)
        if savedWaker & 2 != 0 { r.write32(savedWaker, base + 0x14) }
        r.barrier()
        active = false
    }
}

/// Value for ICC_SGI1R_EL1 that sends `id` to one CPU.
func gicSignal(_ id: UInt32, to affinity: UInt64) -> UInt64 {
    let a0 = affinity & 0xff
    return (affinity >> 32 & 0xff) << 48 | (a0 >> 4) << 44 | (affinity >> 16 & 0xff) << 32
        | UInt64(id & 0xf) << 24 | (affinity >> 8 & 0xff) << 16 | 1 << (a0 & 0xf)
}
