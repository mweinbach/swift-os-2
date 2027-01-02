import SwiftOSDriverCore

/// Extends the identity map that Handoff.S started: a 39-bit space with
/// 4 KiB pages, where table addresses equal their pointers.
struct BringUpMap {
    enum Kind {
        case device
        case uncached
        case memory
        case userCode
        case userData
        case userStack

        /// Access flag and execute permissions, with the MAIR index.
        var bits: UInt64 {
            let common: UInt64 = 0x0060_0000_0000_0400
            switch self {
            case .device: return common
            case .uncached: return common | 0x308
            case .memory: return common | 0x304
            // EL0 read-only and executable, never executable at EL1.
            case .userCode: return 0x0020_0000_0000_07c4
            case .userData: return common | 0x3c4
            case .userStack: return common | 0x344
            }
        }
    }

    static var page: UInt64 { 4096 }
    static var block: UInt64 { 2 << 20 }
    static var limit: UInt64 { 1 << 39 }
    static var addressMask: UInt64 { 0x0000_ffff_ffff_f000 }

    let root: UnsafeMutablePointer<UInt64>
    let level2: UnsafeMutablePointer<UInt64>
    let level2Count: Int
    let level3: UnsafeMutablePointer<UInt64>
    let level3Count: Int
    private(set) var used2 = 0
    private(set) var used3 = 0
    /// More tables for either level once a pool runs out.
    var spare: UnsafeMutablePointer<UInt64>?
    var spareCount = 0
    private(set) var usedSpare = 0

    /// Counts the second-level tables that the entry code already took.
    init(root: UnsafeMutablePointer<UInt64>, level2: UnsafeMutablePointer<UInt64>, level2Count: Int,
         level3: UnsafeMutablePointer<UInt64>, level3Count: Int) {
        self.root = root; self.level2 = level2; self.level2Count = level2Count
        self.level3 = level3; self.level3Count = level3Count
        var i = 0
        while i < 512 {
            if root[i] & 3 == 3 { used2 += 1 }
            i += 1
        }
    }

    static func address(_ p: UnsafeMutablePointer<UInt64>) -> UInt64 { UInt64(UInt(bitPattern: p)) }

    static func table(_ entry: UInt64) -> UnsafeMutablePointer<UInt64> {
        UnsafeMutablePointer<UInt64>(bitPattern: UInt(entry & addressMask))!
    }

    static func fresh(_ pool: UnsafeMutablePointer<UInt64>, _ index: Int) -> UInt64 {
        let t = pool + index * 512
        var i = 0
        while i < 512 { t[i] = 0; i += 1 }
        return address(t) | 3
    }

    mutating func extend(with tables: UnsafeMutablePointer<UInt64>, count: Int) {
        spare = tables; spareCount = count; usedSpare = 0
    }

    var tableCount: Int { used2 + used3 + usedSpare }

    private mutating func take(_ level: Int) -> UInt64 {
        if level == 2 && used2 < level2Count { used2 += 1; return Self.fresh(level2, used2 - 1) }
        if level == 3 && used3 < level3Count { used3 += 1; return Self.fresh(level3, used3 - 1) }
        usedSpare += 1
        return Self.fresh(spare!, usedSpare - 1)
    }

    var spareLeft: Int { spareCount - usedSpare }

    /// A zeroed table outside both pools, for building a second address space.
    mutating func spareTable() -> UnsafeMutablePointer<UInt64>? {
        guard spareLeft > 0 else { return nil }
        usedSpare += 1
        return Self.table(Self.fresh(spare!, usedSpare - 1))
    }

    func second(_ a: UInt64) -> UnsafeMutablePointer<UInt64>? {
        let e = root[Int(a >> 30)]
        return e & 3 == 3 ? Self.table(e) : nil
    }

    /// The descriptor that maps `a`, or nil.
    func entry(for a: UInt64) -> UInt64? {
        guard a < Self.limit else { return nil }
        let top = root[Int(a >> 30)]
        if top & 3 == 1 { return top }
        guard let t = second(a) else { return nil }
        let e = t[Int((a >> 21) & 511)]
        if e & 3 == 1 { return e }
        guard e & 3 == 3 else { return nil }
        let p = Self.table(e)[Int((a >> 12) & 511)]
        return p & 3 == 3 ? p : nil
    }

    /// Maps every page that `range` touches. Whole 2 MiB blocks get one
    /// descriptor, and so do whole gigabytes of RAM. Fails without changes
    /// when part of the range is mapped already or the tables run out.
    mutating func map(_ range: MMIORange, _ kind: Kind) -> Bool {
        guard range.isValid, range.base + range.length <= Self.limit else { return false }
        let start = range.base & ~(Self.page - 1)
        let end = (range.base + range.length + Self.page - 1) & ~(Self.page - 1)

        var need2 = 0, need3 = 0
        var lastGiB = UInt64.max
        var b = start & ~(Self.block - 1)
        while b < end {
            let whole = b >= start && b + Self.block <= end
            if root[Int(b >> 30)] & 3 == 1 { return false }
            if Self.gigabyte(b, start, end, kind) && root[Int(b >> 30)] == 0 { b += Self.giga; continue }
            if let t = second(b) {
                let e = t[Int((b >> 21) & 511)]
                if e & 3 == 1 { return false }
                if e & 3 == 3 {
                    var a = max(b, start)
                    while a < min(b + Self.block, end) {
                        if Self.table(e)[Int((a >> 12) & 511)] != 0 { return false }
                        a += Self.page
                    }
                } else if !whole { need3 += 1 }
            } else {
                if b >> 30 != lastGiB { need2 += 1; lastGiB = b >> 30 }
                if !whole { need3 += 1 }
            }
            b += Self.block
        }
        let over = max(0, need2 - (level2Count - used2)) + max(0, need3 - (level3Count - used3))
        guard over <= spareLeft else { return false }

        let bits = kind.bits
        b = start & ~(Self.block - 1)
        while b < end {
            let g = Int(b >> 30)
            if root[g] == 0 && Self.gigabyte(b, start, end, kind) {
                root[g] = b | bits | 1
                b += Self.giga
                continue
            }
            if root[g] & 3 != 3 { root[g] = take(2) }
            let t = Self.table(root[g])
            let i = Int((b >> 21) & 511)
            if b >= start && b + Self.block <= end && t[i] == 0 {
                t[i] = b | bits | 1
            } else {
                if t[i] == 0 { t[i] = take(3) }
                let pages = Self.table(t[i])
                var a = max(b, start)
                while a < min(b + Self.block, end) {
                    pages[Int((a >> 12) & 511)] = a | bits | 3
                    a += Self.page
                }
            }
            b += Self.block
        }
        return true
    }

    /// Maps the pages of `range` that have no mapping and leaves the others
    /// alone. Returns whether it added any, or nil when mapping failed.
    mutating func mapMissing(_ range: MMIORange, _ kind: Kind) -> Bool? {
        guard range.isValid, range.base + range.length <= Self.limit else { return nil }
        var a = range.base & ~(Self.page - 1)
        let end = (range.base + range.length + Self.page - 1) & ~(Self.page - 1)
        var changed = false
        while a < end {
            if entry(for: a) != nil { a += Self.page; continue }
            var e = a + Self.page
            while e < end && entry(for: e) == nil { e += Self.page }
            guard map(MMIORange(base: a, length: e - a), kind) else { return nil }
            changed = true
            a = e
        }
        return changed
    }

    /// Removes every mapping inside `range`. Fails without changes when a
    /// block descriptor reaches outside it. The caller flushes the TLBs.
    func unmap(_ range: MMIORange) -> Bool {
        guard range.isValid, range.base + range.length <= Self.limit else { return false }
        let start = range.base & ~(Self.page - 1)
        let end = (range.base + range.length + Self.page - 1) & ~(Self.page - 1)
        var pass = 0
        while pass < 2 {
            var b = start & ~(Self.block - 1)
            while b < end {
                if root[Int(b >> 30)] & 3 == 1 { return false }
                if let t = second(b) {
                    let i = Int((b >> 21) & 511), e = t[i]
                    if e & 3 == 1 {
                        guard b >= start && b + Self.block <= end else { return false }
                        if pass == 1 { t[i] = 0 }
                    } else if e & 3 == 3 && pass == 1 {
                        let pages = Self.table(e)
                        var a = max(b, start)
                        while a < min(b + Self.block, end) { pages[Int((a >> 12) & 511)] = 0; a += Self.page }
                    }
                }
                b += Self.block
            }
            pass += 1
        }
        return true
    }

    static var giga: UInt64 { 1 << 30 }

    static func gigabyte(_ b: UInt64, _ start: UInt64, _ end: UInt64, _ kind: Kind) -> Bool {
        kind == .memory && b & (giga - 1) == 0 && b >= start && b + giga <= end
    }

    /// Copies the root so that permissions inside mapped blocks can change
    /// without editing live descriptors. Other tables stay shared.
    mutating func fork() -> BringUpMap? {
        guard let copy = spareTable() else { return nil }
        var i = 0
        while i < 512 { copy[i] = root[i]; i += 1 }
        var m = BringUpMap(root: copy, level2: level2, level2Count: 0, level3: level3, level3Count: 0)
        m.used2 = 0; m.used3 = 0
        if let s = spare { m.extend(with: s + usedSpare * 512, count: spareLeft) }
        usedSpare = spareCount
        return m
    }

    /// Changes the permissions of pages inside mapped 2 MiB blocks of a
    /// forked map. A nil kind unmaps them.
    mutating func protect(_ range: MMIORange, _ kind: Kind?) -> Bool {
        guard range.isValid, range.base + range.length <= Self.limit else { return false }
        let start = range.base & ~(Self.page - 1)
        let end = (range.base + range.length + Self.page - 1) & ~(Self.page - 1)
        var b = start & ~(Self.block - 1)
        while b < end {
            let g = Int(b >> 30)
            guard var t = second(b) else { return false }
            if !owns(t) {
                guard let copy = spareTable() else { return false }
                var i = 0
                while i < 512 { copy[i] = t[i]; i += 1 }
                root[g] = Self.address(copy) | 3
                t = copy
            }
            let i = Int((b >> 21) & 511)
            let e = t[i]
            if e & 3 == 1 {
                guard let pages = spareTable() else { return false }
                let attrs = e & ~Self.addressMask
                var k = 0
                while k < 512 { pages[k] = (b + UInt64(k) * Self.page) | attrs | 3; k += 1 }
                t[i] = Self.address(pages) | 3
            } else if e & 3 != 3 || !owns(Self.table(e)) {
                return false
            }
            let pages = Self.table(t[i])
            var a = max(b, start)
            while a < min(b + Self.block, end) {
                let k = Int((a >> 12) & 511)
                if let kind { pages[k] = a | kind.bits | 3 } else { pages[k] = 0 }
                a += Self.page
            }
            b += Self.block
        }
        return true
    }

    private func owns(_ t: UnsafeMutablePointer<UInt64>) -> Bool {
        guard let s = spare else { return false }
        return t >= s && t < s + usedSpare * 512
    }
}
