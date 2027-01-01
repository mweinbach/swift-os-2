import SwiftOSDriverCore

/// Extends the identity map that Handoff.S started: a 39-bit space with
/// 4 KiB pages, where table addresses equal their pointers.
struct BringUpMap {
    enum Kind {
        case device
        case uncached

        /// Access flag and execute-never, with the MAIR index.
        var bits: UInt64 {
            let common: UInt64 = 0x0060_0000_0000_0400
            switch self {
            case .device: return common
            case .uncached: return common | 0x308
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

    func second(_ a: UInt64) -> UnsafeMutablePointer<UInt64>? {
        let e = root[Int(a >> 30)]
        return e & 3 == 3 ? Self.table(e) : nil
    }

    /// The descriptor that maps `a`, or nil.
    func entry(for a: UInt64) -> UInt64? {
        guard a < Self.limit, let t = second(a) else { return nil }
        let e = t[Int((a >> 21) & 511)]
        if e & 3 == 1 { return e }
        guard e & 3 == 3 else { return nil }
        let p = Self.table(e)[Int((a >> 12) & 511)]
        return p & 3 == 3 ? p : nil
    }

    /// Maps every page that `range` touches. Whole 2 MiB blocks get one
    /// descriptor. Fails without changes when part of the range is mapped
    /// already or the tables run out.
    mutating func map(_ range: MMIORange, _ kind: Kind) -> Bool {
        guard range.isValid, range.base + range.length <= Self.limit else { return false }
        let start = range.base & ~(Self.page - 1)
        let end = (range.base + range.length + Self.page - 1) & ~(Self.page - 1)

        var need2 = 0, need3 = 0
        var lastGiB = UInt64.max
        var b = start & ~(Self.block - 1)
        while b < end {
            let whole = b >= start && b + Self.block <= end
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
        guard need2 <= level2Count - used2, need3 <= level3Count - used3 else { return false }

        let bits = kind.bits
        b = start & ~(Self.block - 1)
        while b < end {
            let g = Int(b >> 30)
            if root[g] & 3 != 3 { root[g] = Self.fresh(level2, used2); used2 += 1 }
            let t = Self.table(root[g])
            let i = Int((b >> 21) & 511)
            if b >= start && b + Self.block <= end && t[i] == 0 {
                t[i] = b | bits | 1
            } else {
                if t[i] == 0 { t[i] = Self.fresh(level3, used3); used3 += 1 }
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
}
