import SwiftOSDriverCore
import SwiftOSFirmware

/// Physical page allocator over a sorted list of free runs in caller storage.
struct BringUpMemory {
    static var page: UInt64 { 4096 }

    let runs: UnsafeMutableBufferPointer<MMIORange>
    private(set) var count = 0
    /// Bytes adopted before any allocation.
    private(set) var total: UInt64 = 0
    /// Bytes dropped because the list was full.
    private(set) var dropped: UInt64 = 0

    init(storage: UnsafeMutableBufferPointer<MMIORange>) { runs = storage }

    var free: UInt64 {
        var sum: UInt64 = 0
        var i = 0
        while i < count { sum += runs[i].length; i += 1 }
        return sum
    }

    var largest: MMIORange {
        var best = MMIORange()
        var i = 0
        while i < count { if runs[i].length > best.length { best = runs[i] }; i += 1 }
        return best
    }

    private mutating func insert(_ r: MMIORange, at i: Int) -> Bool {
        guard count < runs.count else { dropped += r.length; return false }
        var k = count
        while k > i { runs[k] = runs[k - 1]; k -= 1 }
        runs[i] = r
        count += 1
        return true
    }

    private mutating func remove(_ i: Int) {
        var k = i
        while k + 1 < count { runs[k] = runs[k + 1]; k += 1 }
        count -= 1
    }

    /// Adds the whole pages inside `r`, merging with neighbors.
    @discardableResult
    mutating func add(_ r: MMIORange) -> Bool {
        guard r.isValid, r.base < UInt64.max - Self.page else { return false }
        var start = (r.base + Self.page - 1) & ~(Self.page - 1)
        var end = (r.base + r.length) & ~(Self.page - 1)
        guard start < end else { return false }
        var i = 0
        while i < count && runs[i].base + runs[i].length < start { i += 1 }
        while i < count && runs[i].base <= end {
            start = min(start, runs[i].base)
            end = max(end, runs[i].base + runs[i].length)
            remove(i)
        }
        return insert(MMIORange(base: start, length: end - start), at: i)
    }

    /// Removes every page that `r` touches.
    mutating func exclude(_ r: MMIORange) {
        guard r.isValid else { return }
        let start = r.base & ~(Self.page - 1)
        let stop = r.base + r.length
        let end = stop > UInt64.max - Self.page ? UInt64.max : (stop + Self.page - 1) & ~(Self.page - 1)
        var i = 0
        while i < count {
            let a = runs[i].base, b = a + runs[i].length
            if b <= start || a >= end { i += 1; continue }
            if a < start {
                runs[i].length = start - a
                i += 1
                if b > end { _ = insert(MMIORange(base: end, length: b - end), at: i) }
            } else if b > end {
                runs[i] = MMIORange(base: end, length: b - end)
                i += 1
            } else {
                remove(i)
            }
        }
    }

    /// Adopts conventional memory from the UEFI map and removes everything
    /// that firmware, the device tree, or the loader claims. Loader and boot
    /// services memory stays untouched, since the kernel that follows may
    /// live there and firmware devices may still use it.
    mutating func adopt(_ map: EFIMemoryMap, record: HandoffRecord, tree: DeviceTreeInventory?) {
        var i = 0
        while i < map.count {
            if let r = map.region(at: i), Self.adoptable(r), r.range.base < HandoffRecord.addressLimit {
                let end = min(r.range.base + r.range.length, HandoffRecord.addressLimit)
                add(MMIORange(base: r.range.base, length: end - r.range.base))
            }
            i += 1
        }
        i = 0
        while i < map.count {
            if let r = map.region(at: i), !Self.adoptable(r) { exclude(r.range) }
            i += 1
        }
        if let tree {
            var m = self
            tree.forEachReservation { m.exclude($0) }
            tree.forEachNode { node in
                if node.isReservedMemory { node.forEachRange { m.exclude($0) } }
            }
            self = m
        }
        exclude(record.arena)
        exclude(record.image)
        if let fb = record.framebuffer { exclude(fb.range) }
        if record.nextEntry != 0 {
            exclude(MMIORange(base: record.nextEntry, length: Self.page))
            exclude(MMIORange(base: record.nextTree, length: Self.page))
        }
        // Keep address zero unmapped.
        exclude(MMIORange(base: 0, length: Self.page))
        total = free
    }

    static func adoptable(_ r: EFIMemoryRegion) -> Bool { r.kind == .usable && r.rawType == 7 }

    func contains(_ r: MMIORange) -> Bool {
        var i = 0
        while i < count {
            if HandoffRecord.contains(runs[i], r) { return true }
            i += 1
        }
        return false
    }

    /// Takes `bytes` rounded up to whole pages from the lowest run that fits.
    mutating func allocate(_ bytes: UInt64, alignment: UInt64 = 4096) -> MMIORange? {
        guard bytes > 0, bytes <= HandoffRecord.addressLimit, alignment >= Self.page,
              alignment & (alignment - 1) == 0
        else { return nil }
        let length = (bytes + Self.page - 1) & ~(Self.page - 1)
        var i = 0
        while i < count {
            let a = runs[i].base, b = a + runs[i].length
            let start = (a + alignment - 1) & ~(alignment - 1)
            if start >= a && start < b && length <= b - start {
                let r = MMIORange(base: start, length: length)
                // Splitting needs a spare slot.
                if start > a && start + length < b && count == runs.count { i += 1; continue }
                exclude(r)
                return r
            }
            i += 1
        }
        return nil
    }

    /// RAM set aside before the rest was mapped. Its pages stay unmapped
    /// until a driver fills them, so they can leave the address space again
    /// without splitting a block that is in use.
    private(set) var detached = MMIORange()
    private(set) var detachedUsed: UInt64 = 0

    /// Sets aside `bytes` from the lowest run that has them. Call before
    /// mapping the free runs.
    mutating func detach(_ bytes: UInt64) {
        guard !detached.isValid, let r = allocate(bytes) else { return }
        detached = r
    }

    /// Takes pages of the detached RAM for the rest of the boot.
    mutating func takeDetached(_ bytes: UInt64) -> MMIORange? {
        guard bytes > 0, bytes <= detached.length - detachedUsed else { return nil }
        let r = MMIORange(base: detached.base + detachedUsed, length: (bytes + Self.page - 1) & ~(Self.page - 1))
        detachedUsed += r.length
        return r
    }

    /// Returns pages from `allocate`. Refuses pages that are free already.
    @discardableResult
    mutating func release(_ r: MMIORange) -> Bool {
        guard r.isValid, r.base & (Self.page - 1) == 0, r.length & (Self.page - 1) == 0 else { return false }
        var i = 0
        while i < count { if runs[i].overlaps(r) { return false }; i += 1 }
        return add(r)
    }
}
