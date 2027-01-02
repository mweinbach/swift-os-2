public enum VolumeFATType: UInt8 { case fat12 = 12, fat16 = 16, fat32 = 32 }

public struct VolumeFATOptions {
    public var writable = false
    /// Mount writable even when the volume is marked dirty.
    public var allowDirty = false
    /// Mount writable even when FAT copies differ. The first copy wins and
    /// is copied over the others.
    public var allowInconsistent = false
    /// Flush the device between dependent metadata writes.
    public var barriers = true
    /// Seconds since 1970 for timestamps. Without either clock, new
    /// timestamps read 1980-01-01.
    public var time: UInt64?
    public var clock: VolumeClock?

    public init(writable: Bool = false) { self.writable = writable }
}

/// Layout read from a boot sector. Positions are in FAT sectors.
public struct VolumeFATLayout: Equatable {
    public var type = VolumeFATType.fat32
    public var sectorBytes = 512
    public var clusterSectors = 1
    public var reserved = 32
    public var fats = 2
    public var fatSectors: UInt64 = 0
    public var totalSectors: UInt64 = 0
    public var rootEntries = 0
    public var clusters: UInt32 = 0
    public var rootCluster: UInt32 = 2
    public var activeFAT = 0
    public var mirrored = true
    public var infoSector = 0
    public var backupSector = 0
    public var serial: UInt32 = 0
    public var media: UInt8 = 0xf8

    public init() {}
    public var clusterBytes: Int { sectorBytes * clusterSectors }
    var rootStart: UInt64 { UInt64(reserved) + UInt64(fats) * fatSectors }
    var rootSectors: UInt64 { UInt64((rootEntries * 32 + sectorBytes - 1) / sectorBytes) }
    var dataStart: UInt64 { rootStart + rootSectors }
    var stateOffset: Int { type == .fat32 ? 65 : 37 }
    var mask: UInt32 { type == .fat32 ? 0x0fff_ffff : type == .fat16 ? 0xffff : 0xfff }
    var endMark: UInt32 { mask }
    var endFloor: UInt32 { mask - 7 }
    var cleanBit: UInt32 { type == .fat32 ? 0x0800_0000 : 0x8000 }
    var okBit: UInt32 { type == .fat32 ? 0x0400_0000 : 0x4000 }

    func valid(_ c: UInt32) -> Bool { c >= 2 && c - 2 < clusters }
    func sector(_ c: UInt32) -> UInt64 { dataStart + UInt64(c - 2) * UInt64(clusterSectors) }
    func fatStart(_ i: Int) -> UInt64 { UInt64(reserved) + UInt64(i) * fatSectors }

    /// Parses the first 512 bytes of a boot sector.
    public static func parse(_ b: UnsafeRawBufferPointer, deviceBytes: UInt64) -> VolumeResult<VolumeFATLayout> {
        guard b.count >= 512, Bytes.r16(b, 510) == 0xaa55, b[0] == 0xeb || b[0] == 0xe9 || b[0] == 0x69 else {
            return .failure(.unrecognized)
        }
        var l = VolumeFATLayout()
        l.sectorBytes = Int(Bytes.r16(b, 11)); l.clusterSectors = Int(b[13])
        l.reserved = Int(Bytes.r16(b, 14)); l.fats = Int(b[16]); l.rootEntries = Int(Bytes.r16(b, 17))
        l.media = b[21]
        let small = UInt64(Bytes.r16(b, 19)), fat16 = UInt64(Bytes.r16(b, 22))
        l.totalSectors = small != 0 ? small : UInt64(Bytes.r32(b, 32))
        guard l.sectorBytes >= 512, l.sectorBytes <= 4096, l.sectorBytes & (l.sectorBytes - 1) == 0,
              l.clusterSectors > 0, l.clusterSectors & (l.clusterSectors - 1) == 0,
              l.reserved > 0, l.fats > 0, l.fats <= 4, l.media >= 0xf0 || l.media == 0 else { return .failure(.unrecognized) }
        let is32 = fat16 == 0
        l.fatSectors = is32 ? UInt64(Bytes.r32(b, 36)) : fat16
        guard l.fatSectors > 0, (l.rootEntries == 0) == is32 else { return .failure(.unrecognized) }
        guard l.totalSectors > l.dataStart, l.totalSectors * UInt64(l.sectorBytes) <= deviceBytes else {
            return .failure(.corrupt)
        }
        var count = (l.totalSectors - l.dataStart) / UInt64(l.clusterSectors)
        let fatBytes = l.fatSectors * UInt64(l.sectorBytes)
        let room: UInt64
        if is32 {
            guard Bytes.r16(b, 42) == 0 else { return .failure(.unsupported) }
            l.type = .fat32; room = fatBytes / 4
            let flags = Bytes.r16(b, 40)
            if flags & 0x80 != 0 { l.mirrored = false; l.activeFAT = Int(flags & 0xf) }
            guard l.activeFAT < l.fats else { return .failure(.corrupt) }
            l.rootCluster = Bytes.r32(b, 44) & 0x0fff_ffff
            let info = Int(Bytes.r16(b, 48)), back = Int(Bytes.r16(b, 50))
            l.infoSector = info > 0 && info < l.reserved ? info : 0
            l.backupSector = back > 0 && back < l.reserved && back != l.infoSector ? back : 0
            l.serial = Bytes.r32(b, 67)
        } else {
            l.type = count < 4085 ? .fat12 : .fat16
            room = l.type == .fat12 ? fatBytes * 2 / 3 : fatBytes / 2
            l.rootCluster = 0
            l.serial = Bytes.r32(b, 39)
            guard count < 65525 else { return .failure(.corrupt) }
        }
        guard room > 2 else { return .failure(.corrupt) }
        count = min(count, room - 2, 0x0fff_fff5)
        guard count > 0 else { return .failure(.corrupt) }
        l.clusters = UInt32(count)
        if is32 && !l.valid(l.rootCluster) { return .failure(.corrupt) }
        return .success(l)
    }
}

/// A file or directory on a FAT volume, with a remembered chain position.
public struct VolumeFATNode {
    public internal(set) var cluster: UInt32 = 0
    public internal(set) var size: UInt32 = 0
    public internal(set) var attributes: UInt8 = 0x10
    public internal(set) var created: UInt64 = 0
    public internal(set) var modified: UInt64 = 0
    /// Directory holding the entry, and the entry's index there.
    var parent: UInt32 = 0
    var index: UInt32 = 0
    var slots: UInt8 = 0
    var isRoot = true
    /// Byte offset of the short entry on the volume.
    var at: UInt64 = 0
    var short = VolumeShortName()
    var hintIndex: UInt32 = 0
    var hintCluster: UInt32 = 0
    var hintEpoch: UInt32 = 0

    public init() {}
    public var isDirectory: Bool { attributes & 0x10 != 0 }
    public var id: UInt64 { isRoot ? 1 : at / 32 + 2 }
}

/// Position in a directory listing. `cookie` alone is enough to resume.
public struct VolumeFATCursor {
    public var cookie: UInt64 = 0
    var dir: UInt32 = 0
    var cluster: UInt32 = 0
    var epoch: UInt32 = 0
    var done = false
    public init(cookie: UInt64 = 0) { self.cookie = cookie }
}

struct VolumeCacheLine {
    var start: UInt64 = .max
    var count: UInt32 = 0
    var dirty: UInt32 = 0
    var table = false
    var used: UInt64 = 0
}

/// Mutable state of one mounted FAT volume.
struct VolumeFATCore<D: StorageDriver> {
    var dev: D
    var l: VolumeFATLayout
    var per: UInt64            // device blocks per sector
    var maxSectors: Int
    var writable: Bool
    var barriers: Bool
    var time: UInt64?
    var clock: VolumeClock?

    var err = VolumeError.ok
    var lastIO = DriverStatus.success
    var faulted = false
    var wasDirty = false
    var foundDirty = false
    var marked = false
    var mismatched = false

    var free: UInt32 = 0
    var freeKnown = false
    var hint: UInt32 = 2
    var infoValid = false
    var infoStale = false
    var backupValid = false
    var epoch: UInt32 = 1
    var label = VolumeShortName()

    var lines: UnsafeMutableBufferPointer<VolumeCacheLine>
    var cache: UnsafeMutableRawBufferPointer
    var lineSectors: Int
    var tick: UInt64 = 0
    var last = 0
    var bulk: UnsafeMutableRawBufferPointer
    var bounce: UnsafeMutableRawBufferPointer
    var template: UnsafeMutableRawBufferPointer
    var bounced: UInt64 = .max
    var want: UnsafeMutableBufferPointer<UInt16>
    var long: UnsafeMutableBufferPointer<UInt16>
    var alias: UnsafeMutableBufferPointer<UInt16>
    var longCount = 0
    var aliasCount = 0
    var tableReads: UInt64 = 0

    // MARK: Errors

    @discardableResult
    mutating func fail(_ e: VolumeError) -> Bool { if err == .ok { err = e }; return false }
    mutating func begin() { err = .ok }
    var ok: Bool { err == .ok }

    func result<T>(_ v: T) -> VolumeResult<T> { err == .ok ? .success(v) : .failure(err) }

    // MARK: Raw I/O in sectors

    mutating func load(_ s: UInt64, _ out: UnsafeMutableRawBufferPointer) -> Bool {
        var o = 0
        while o < out.count {
            let n = min(maxSectors * l.sectorBytes, out.count - o)
            let r = dev.read((s + UInt64(o / l.sectorBytes)) * per, into: Bytes.part(out, o, n))
            if r != .success { lastIO = r; return fail(.io) }
            o += n
        }
        return true
    }

    mutating func store(_ s: UInt64, _ data: UnsafeRawBufferPointer) -> Bool {
        guard writable else { return fail(.readOnly) }
        guard !faulted else { return fail(.io) }
        var o = 0
        while o < data.count {
            let n = min(maxSectors * l.sectorBytes, data.count - o)
            let r = dev.write((s + UInt64(o / l.sectorBytes)) * per, from: Bytes.part(data, o, n))
            if r != .success { lastIO = r; faulted = true; return fail(.io) }
            o += n
        }
        return true
    }

    mutating func flushDevice() -> Bool {
        let r = dev.flush()
        if r != .success && r != .unsupported { lastIO = r; faulted = true; return fail(.io) }
        return true
    }

    // MARK: Metadata cache

    var lineBytes: Int { lineSectors * l.sectorBytes }
    func lineMemory(_ i: Int) -> UnsafeMutableRawBufferPointer { Bytes.part(cache, i * lineBytes, lineBytes) }

    /// The cache line covering `s`, kept inside one region of the volume.
    func span(_ s: UInt64) -> (start: UInt64, count: Int, table: Bool) {
        var lo: UInt64 = 0, hi = UInt64(l.reserved), table = false
        if s >= l.dataStart { lo = l.dataStart; hi = l.totalSectors }
        else if s >= l.rootStart { lo = l.rootStart; hi = l.dataStart }
        else if s >= hi {
            lo = hi + (s - hi) / l.fatSectors * l.fatSectors; hi = lo + l.fatSectors; table = true
        }
        let n = UInt64(lineSectors), start = lo + (s - lo) / n * n
        return (start, Int(min(n, hi - start)), table)
    }

    mutating func writeBack(_ i: Int) -> Bool {
        var bits = lines[i].dirty
        guard bits != 0 else { return true }
        let line = lines[i], ss = l.sectorBytes
        // Only changed sectors go back: a line may also hold file data
        // that was written around the cache.
        while bits != 0 {
            let a = bits.trailingZeroBitCount, n = (~(bits >> UInt32(a))).trailingZeroBitCount
            let data = Bytes.part(Bytes.frozen(lineMemory(i)), a * ss, n * ss), at = line.start + UInt64(a)
            guard store(at, data) else { return false }
            if line.table && l.mirrored {
                let rel = at - l.fatStart(l.activeFAT)
                var k = 0
                while k < l.fats {
                    if k != l.activeFAT && !store(l.fatStart(k) + rel, data) { return false }
                    k += 1
                }
            }
            bits = a + n >= 32 ? 0 : bits & ~((UInt32(1) << UInt32(a + n)) - 1)
        }
        lines[i].dirty = 0
        return true
    }

    /// Returns the cached bytes of sector `s`. The view lasts until the
    /// next cache access.
    mutating func cached(_ s: UInt64, dirty: Bool = false) -> UnsafeMutableRawBufferPointer? {
        guard s < l.totalSectors else { fail(.corrupt); return nil }
        tick &+= 1
        var i = last
        if !(lines[i].start <= s && s - lines[i].start < UInt64(lines[i].count)) {
            var victim = 0, k = 0
            i = -1
            while k < lines.count {
                if lines[k].start <= s && s - lines[k].start < UInt64(lines[k].count) { i = k; break }
                if lines[k].used < lines[victim].used { victim = k }
                k += 1
            }
            if i < 0 {
                i = victim
                guard writeBack(i) else { return nil }
                let sp = span(s)
                lines[i] = VolumeCacheLine()
                guard load(sp.start, Bytes.part(lineMemory(i), 0, sp.count * l.sectorBytes)) else { return nil }
                if sp.table { tableReads &+= 1 }
                lines[i].start = sp.start; lines[i].count = UInt32(sp.count); lines[i].table = sp.table
            }
            last = i
        }
        lines[i].used = tick
        let k = Int(s - lines[i].start)
        if dirty { lines[i].dirty |= 1 << UInt32(k) }
        return Bytes.part(lineMemory(i), k * l.sectorBytes, l.sectorBytes)
    }

    mutating func commitCache() -> Bool {
        var i = 0
        while i < lines.count { if !writeBack(i) { return false }; i += 1 }
        return true
    }

    /// Makes everything written so far durable before what follows.
    mutating func barrier() -> Bool {
        guard commitCache() else { return false }
        return barriers ? flushDevice() : true
    }

    /// Drops lines that may hold a stale copy of cluster `c`.
    mutating func forget(_ c: UInt32) {
        let s = l.sector(c), e = s + UInt64(l.clusterSectors)
        var i = 0
        while i < lines.count {
            if lines[i].start != .max && lines[i].start < e && s < lines[i].start + UInt64(lines[i].count) {
                if lines[i].dirty != 0 { _ = writeBack(i) }
                lines[i] = VolumeCacheLine()
            }
            i += 1
        }
    }

    // MARK: Allocation table

    mutating func entry(_ c: UInt32, copy: Int = -1) -> UInt32 {
        let base = l.fatStart(copy < 0 ? l.activeFAT : copy), ss = UInt64(l.sectorBytes)
        switch l.type {
        case .fat32:
            let o = UInt64(c) * 4
            guard let m = cached(base + o / ss) else { return 0 }
            return Bytes.r32(Bytes.frozen(m), Int(o % ss)) & 0x0fff_ffff
        case .fat16:
            let o = UInt64(c) * 2
            guard let m = cached(base + o / ss) else { return 0 }
            return UInt32(Bytes.r16(Bytes.frozen(m), Int(o % ss)))
        case .fat12:
            let o = UInt64(c) + UInt64(c) / 2
            guard let m = cached(base + o / ss) else { return 0 }
            let lo = UInt32(m[Int(o % ss)])
            guard let m2 = cached(base + (o + 1) / ss) else { return 0 }
            let v = lo | UInt32(m2[Int((o + 1) % ss)]) << 8
            return c & 1 == 0 ? v & 0xfff : v >> 4
        }
    }

    mutating func setEntry(_ c: UInt32, _ v: UInt32) {
        let base = l.fatStart(l.activeFAT), ss = UInt64(l.sectorBytes)
        if l.type == .fat32 {
            let o = UInt64(c) * 4
            guard let m = cached(base + o / ss, dirty: true) else { return }
            let at = Int(o % ss)
            // The top four bits are reserved and must be preserved.
            Bytes.w32(Bytes.r32(Bytes.frozen(m), at) & 0xf000_0000 | v & 0x0fff_ffff, m, at)
        } else if l.type == .fat16 {
            let o = UInt64(c) * 2
            guard let m = cached(base + o / ss, dirty: true) else { return }
            Bytes.w16(UInt16(truncatingIfNeeded: v), m, Int(o % ss))
        } else { fail(.readOnly) }
    }

    /// Following cluster, 0 at the end of the chain. Sets `err` when broken.
    mutating func next(_ c: UInt32) -> UInt32 {
        let v = entry(c)
        if !ok || v >= l.endFloor { return 0 }
        guard l.valid(v), v != c else { fail(.corrupt); return 0 }
        return v
    }

    /// Cluster `index` of a chain, resuming from the node's hint.
    mutating func seek(_ n: inout VolumeFATNode, _ index: UInt32) -> UInt32 {
        guard l.valid(n.cluster), index < l.clusters else { fail(.corrupt); return 0 }
        var c = n.cluster, i: UInt32 = 0
        if n.hintEpoch == epoch && n.hintIndex <= index && l.valid(n.hintCluster) { c = n.hintCluster; i = n.hintIndex }
        while i < index {
            c = next(c)
            if c == 0 { fail(.corrupt); return 0 }
            i += 1
        }
        n.hintIndex = i; n.hintCluster = c; n.hintEpoch = epoch
        return c
    }

    /// Builds a detached chain of `count` clusters.
    mutating func allocate(_ count: UInt32) -> (head: UInt32, tail: UInt32) {
        guard count > 0 else { return (0, 0) }
        guard count <= free else { fail(.noSpace); return (0, 0) }
        var head: UInt32 = 0, tail: UInt32 = 0, got: UInt32 = 0, seen: UInt32 = 0
        var c = l.valid(hint) ? hint : 2
        while got < count && seen < l.clusters {
            let v = entry(c)
            if !ok { break }
            if v == 0 {
                setEntry(c, l.endMark)
                if tail != 0 { setEntry(tail, c) } else { head = c }
                tail = c; got += 1; free -= 1
            }
            seen += 1
            c = c - 1 < l.clusters ? c + 1 : 2
        }
        hint = c; infoStale = true
        if got < count {
            if ok { free = 0; release(head); fail(.noSpace) }
            return (0, 0)
        }
        return (head, tail)
    }

    /// `directory` drops cached copies of the freed clusters.
    mutating func release(_ head: UInt32, directory: Bool = false) {
        guard head != 0 else { return }
        epoch &+= 1
        var c = head, n: UInt32 = 0
        while c != 0 && ok {
            guard l.valid(c), n < l.clusters else { fail(.corrupt); return }
            let v = entry(c)
            if !ok { return }
            if v == 0 { fail(.corrupt); return }
            setEntry(c, 0)
            if directory { forget(c) }
            free += 1; n += 1
            if v >= l.endFloor { break }
            guard l.valid(v) else { fail(.corrupt); return }
            c = v
        }
        if head < hint { hint = head }
        infoStale = true
    }

    // MARK: Volume state

    func rawEntry(_ b: UnsafeRawBufferPointer, _ i: Int) -> UInt32 {
        l.type == .fat32 ? Bytes.r32(b, i * 4) & 0x0fff_ffff : UInt32(Bytes.r16(b, i * 2))
    }

    /// Walks the whole table in large reads. `visit` sees each entry of
    /// the active copy. With `compare`, other copies must agree.
    /// Only entries whose value lies in `low..<high` are visited.
    mutating func scanTable(compare: Bool, low: UInt32 = 0, high: UInt32 = .max,
                            _ visit: (UInt32, UInt32) -> Bool) -> Bool {
        guard commitCache() else { return false }
        let width = l.type == .fat32 ? 4 : 2
        let others = compare && l.mirrored && l.fats > 1
        let half = others ? bulk.count / 2 / l.sectorBytes : bulk.count / l.sectorBytes
        let perSector = l.sectorBytes / width
        let total = UInt64(l.clusters) + 2
        let used = (total + UInt64(perSector) - 1) / UInt64(perSector)
        let ignore = ~(l.cleanBit | l.okBit)
        var s: UInt64 = 0
        while s < used {
            let n = Int(min(UInt64(half), used - s)), bytes = n * l.sectorBytes
            let a = Bytes.part(bulk, 0, bytes)
            guard load(l.fatStart(l.activeFAT) + s, a) else { return false }
            let first = s * UInt64(perSector), m = Int(min(UInt64(bytes / width), total - first))
            let av = Bytes.frozen(a)
            if others {
                var k = 0
                while k < l.fats {
                    if k != l.activeFAT {
                        let b = Bytes.part(bulk, bytes, bytes)
                        guard load(l.fatStart(k) + s, b) else { return false }
                        let bv = Bytes.frozen(b)
                        if !VolumeFATCore.equal(av, bv, m * width) {
                            var i = 0
                            while i < m {
                                var x = rawEntry(av, i), y = rawEntry(bv, i)
                                if first + UInt64(i) == 1 { x &= ignore; y &= ignore }
                                if x != y { mismatched = true; return fail(.inconsistent) }
                                i += 1
                            }
                        }
                    }
                    k += 1
                }
            }
            var i = 0
            let base = UInt32(first), wide = width == 4, span = high - low
            while i < m {
                let v = wide ? av.loadUnaligned(fromByteOffset: i &* 4, as: UInt32.self) & 0x0fff_ffff
                             : UInt32(av.loadUnaligned(fromByteOffset: i &* 2, as: UInt16.self))
                if v &- low < span && !visit(base &+ UInt32(truncatingIfNeeded: i), v) { return false }
                i &+= 1
            }
            s += UInt64(n)
        }
        return true
    }

    static func equal(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer, _ n: Int) -> Bool {
        var i = 0
        while i + 8 <= n {
            if a.loadUnaligned(fromByteOffset: i, as: UInt64.self) != b.loadUnaligned(fromByteOffset: i, as: UInt64.self) { return false }
            i += 8
        }
        while i < n { if a[i] != b[i] { return false }; i += 1 }
        return true
    }

    mutating func countFree(compare: Bool) -> Bool {
        var n: UInt32 = 0, firstFree: UInt32 = 0
        if l.type == .fat12 {
            var c: UInt32 = 2
            while c - 2 < l.clusters { if entry(c) == 0 { n += 1 }; if !ok { return false }; c += 1 }
        } else {
            guard scanTable(compare: compare, high: 1, { c, _ in
                if c >= 2 { n += 1; if firstFree == 0 { firstFree = c } }
                return true
            }) else { return false }
        }
        if n != free { infoStale = true }
        free = n; freeKnown = true
        if firstFree != 0 { hint = firstFree }
        return true
    }

    mutating func mirrorTable() -> Bool {
        var s: UInt64 = 0
        while s < l.fatSectors {
            let n = Int(min(UInt64(bulk.count / l.sectorBytes), l.fatSectors - s))
            let b = Bytes.part(bulk, 0, n * l.sectorBytes)
            guard load(l.fatStart(0) + s, b) else { return false }
            var k = 1
            while k < l.fats { if !store(l.fatStart(k) + s, Bytes.frozen(b)) { return false }; k += 1 }
            s += UInt64(n)
        }
        return true
    }

    mutating func patchState(_ s: UInt64, dirty: Bool) -> Bool {
        bounced = .max
        guard load(s, bounce) else { return false }
        let o = l.stateOffset, v = dirty ? bounce[o] | 1 : bounce[o] & ~1
        if v == bounce[o] { return true }
        bounce[o] = v
        return store(s, Bytes.frozen(bounce))
    }

    /// Records the dirty state in the table and in both boot sectors.
    mutating func mark(dirty: Bool) -> Bool {
        guard commitCache() else { return false }
        var v = entry(1)
        guard ok else { return false }
        v = dirty ? v & ~l.cleanBit : v | l.cleanBit | l.okBit
        setEntry(1, v)
        guard commitCache(), patchState(0, dirty: dirty) else { return false }
        if backupValid && !patchState(UInt64(l.backupSector), dirty: dirty) { return false }
        marked = dirty
        return true
    }

    static func isInfo(_ b: UnsafeRawBufferPointer) -> Bool {
        Bytes.r32(b, 0) == 0x4161_5252 && Bytes.r32(b, 484) == 0x6141_7272 && Bytes.r32(b, 508) == 0xaa55_0000
    }

    mutating func writeInfo(_ s: Int) -> Bool {
        bounced = .max
        guard load(UInt64(s), bounce) else { return false }
        guard Self.isInfo(Bytes.frozen(bounce)) else { return true }
        Bytes.w32(free, bounce, 488); Bytes.w32(hint, bounce, 492)
        return store(UInt64(s), Bytes.frozen(bounce))
    }

    /// Gate for every mutation. Marks the volume dirty on first use.
    mutating func mutate() -> Bool {
        err = .ok
        guard writable else { return fail(.readOnly) }
        guard !faulted else { return fail(.io) }
        if !marked {
            guard mark(dirty: true), barrier() else { faulted = true; return false }
        }
        return true
    }

    /// Ends a mutation. Damage or I/O failure part way leaves the volume
    /// marked dirty and stops further writes.
    mutating func finish() -> VolumeError {
        if ok { _ = commitCache() }
        if err == .io || err == .corrupt { faulted = true }
        return err
    }

    mutating func sync() -> VolumeError {
        err = .ok
        guard writable else { return .ok }
        guard !faulted else { return .io }
        guard commitCache() else { return err }
        if infoValid && infoStale && freeKnown {
            guard writeInfo(l.infoSector) else { return err }
            let b = l.backupSector + l.infoSector
            if backupValid && b < l.reserved && !writeInfo(b) { return err }
            infoStale = false
        }
        guard flushDevice() else { return err }
        if marked || wasDirty {
            guard mark(dirty: false), flushDevice() else { return err }
            wasDirty = false
        }
        return .ok
    }

    func now() -> UInt32 {
        if let c = clock { return VolumeTime.encode(c()) }
        return VolumeTime.encode(time ?? 0)
    }
}

/// A FAT volume on a block device. FAT32 and FAT16 are writable, FAT12 is
/// read-only. Copies of this value share one mounted state.
public struct VolumeFAT<D: StorageDriver> {
    let core: UnsafeMutablePointer<VolumeFATCore<D>>

    /// Least memory `mount` accepts. More becomes cache; 128 KiB is ample.
    public static var minimumMemory: Int { 24 * 1024 }
    public static var recommendedMemory: Int { 128 * 1024 }

    /// Mounts the volume that starts at block 0 of `device`. Nothing is
    /// written until the first change.
    public static func mount(_ device: D, memory: UnsafeMutableRawBufferPointer,
                             options: VolumeFATOptions = VolumeFATOptions()) -> VolumeResult<VolumeFAT> {
        var d = device
        let g = d.geometry
        guard g.blockBytes <= 4096 else { return .failure(.unsupported) }
        guard memory.count >= minimumMemory else { return .failure(.noMemory) }
        var carve = VolumeCarve(memory)
        let home = carve.table(VolumeFATCore<D>.self, 1)
        let want = carve.table(UInt16.self, 264), long = carve.table(UInt16.self, 264), alias = carve.table(UInt16.self, 16)
        let template = carve.bytes(32)
        let probe = carve.bytes(4096)
        guard !carve.failed, let home = home.baseAddress else { return .failure(.noMemory) }
        let r = d.read(0, into: Bytes.part(probe, 0, g.blockBytes))
        guard r == .success else { return .failure(.io) }
        let l: VolumeFATLayout
        switch VolumeFATLayout.parse(Bytes.frozen(probe, 512), deviceBytes: g.bytes) {
        case .success(let v): l = v
        case .failure(let e): return .failure(e)
        }
        guard l.sectorBytes >= g.blockBytes else { return .failure(.unsupported) }
        if options.writable {
            guard !g.readOnly else { return .failure(.readOnly) }
            guard l.type != .fat12 else { return .failure(.unsupported) }
        }
        let state = probe[l.stateOffset]
        let per = l.sectorBytes / g.blockBytes
        let bounce = Bytes.part(probe, 0, l.sectorBytes)

        let room = carve.left
        let bulkBytes = max(8192, min(65536, room / 3 / 4096 * 4096))
        let bulk = carve.bytes(bulkBytes)
        let lineSectors = room >= 48 * 1024 ? max(1, 4096 / l.sectorBytes) : 1
        let lineBytes = lineSectors * l.sectorBytes
        let count = min(64, (carve.left - 64) / (lineBytes + MemoryLayout<VolumeCacheLine>.stride))
        guard count >= 2 else { return .failure(.noMemory) }
        let lines = carve.table(VolumeCacheLine.self, count)
        let cache = carve.bytes(count * lineBytes)
        guard !carve.failed else { return .failure(.noMemory) }
        var i = 0
        while i < count { lines[i] = VolumeCacheLine(); i += 1 }

        home.initialize(to: VolumeFATCore(
            dev: d, l: l, per: UInt64(per), maxSectors: max(1, min(g.maxBlocks / per, (1 << 20) / l.sectorBytes)),
            writable: options.writable, barriers: options.barriers, time: options.time, clock: options.clock,
            lines: lines, cache: cache, lineSectors: lineSectors, bulk: bulk, bounce: bounce, template: template,
            want: want, long: long, alias: alias))
        let e = home.pointee.open(options, state: state)
        return e == .ok ? .success(VolumeFAT(core: home)) : .failure(e)
    }

    public var layout: VolumeFATLayout { core.pointee.l }
    public var isWritable: Bool { core.pointee.writable && !core.pointee.faulted }
    /// The volume carried the dirty mark when mounted.
    public var wasDirty: Bool { core.pointee.foundDirty }
    /// A failed change stopped further writes.
    public var isFaulted: Bool { core.pointee.faulted }
    public var lastDeviceStatus: DriverStatus { core.pointee.lastIO }
    public var root: VolumeFATNode { core.pointee.rootNode }

    /// Sets the time stamped on later changes, in seconds since 1970.
    public func setTime(_ t: UInt64?) { core.pointee.time = t }
    public func setClock(_ c: VolumeClock?) { core.pointee.clock = c }

    /// Copies the volume label. Returns its length.
    public func label(into out: UnsafeMutableRawBufferPointer) -> Int {
        let s = core.pointee.label
        var n = 11
        while n > 0 && s[n - 1] == 32 { n -= 1 }
        n = min(n, out.count)
        var i = 0
        while i < n { out[i] = s[i]; i += 1 }
        return n
    }

    // MARK: Lookup

    /// Resolves a slash-separated path from the root.
    public func lookup(_ path: UnsafeRawBufferPointer) -> VolumeResult<VolumeFATNode> {
        core.pointee.begin()
        let v = core.pointee.resolve(path)
        return core.pointee.result(v)
    }
    public func lookup(_ path: StaticString) -> VolumeResult<VolumeFATNode> { lookup(Bytes.view(path)) }

    public func lookup(_ name: UnsafeRawBufferPointer, in dir: VolumeFATNode) -> VolumeResult<VolumeFATNode> {
        core.pointee.begin()
        let v = core.pointee.child(dir, name)
        return core.pointee.result(v)
    }

    public func stat(_ node: inout VolumeFATNode) -> VolumeResult<VolumeStat> {
        core.pointee.begin()
        _ = core.pointee.refresh(&node)
        let v = core.pointee.stat(node)
        return core.pointee.result(v)
    }

    /// Next entry of `dir`, or nil at the end. `out` receives the UTF-8 name.
    public func next(in dir: VolumeFATNode, _ cursor: inout VolumeFATCursor,
                     name out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> {
        core.pointee.begin()
        let v = core.pointee.list(dir, &cursor, out)
        return core.pointee.result(v)
    }

    // MARK: Data

    public func read(_ node: inout VolumeFATNode, at offset: UInt64, into out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        let v = core.pointee.read(&node, offset, out)
        return core.pointee.result(v)
    }

    /// Writes all of `data` or fails. A gap past the end reads as zeros.
    public func write(_ node: inout VolumeFATNode, at offset: UInt64, from data: UnsafeRawBufferPointer) -> VolumeResult<Int> {
        let v = core.pointee.write(&node, offset, data)
        return core.pointee.result(v)
    }

    public func truncate(_ node: inout VolumeFATNode, to size: UInt64) -> VolumeError { core.pointee.truncate(&node, size) }

    // MARK: Namespace changes

    public func create(_ name: UnsafeRawBufferPointer, in dir: VolumeFATNode, directory: Bool = false) -> VolumeResult<VolumeFATNode> {
        let v = core.pointee.create(dir, name, directory: directory)
        return core.pointee.result(v)
    }
    public func create(_ name: StaticString, in dir: VolumeFATNode, directory: Bool = false) -> VolumeResult<VolumeFATNode> {
        create(Bytes.view(name), in: dir, directory: directory)
    }

    public func unlink(_ name: UnsafeRawBufferPointer, in dir: VolumeFATNode) -> VolumeError { core.pointee.remove(dir, name, kind: .file) }
    public func rmdir(_ name: UnsafeRawBufferPointer, in dir: VolumeFATNode) -> VolumeError { core.pointee.remove(dir, name, kind: .directory) }
    /// Removes a file or an empty directory.
    public func remove(_ name: UnsafeRawBufferPointer, in dir: VolumeFATNode) -> VolumeError { core.pointee.remove(dir, name, kind: nil) }

    public func rename(_ name: UnsafeRawBufferPointer, in dir: VolumeFATNode,
                       to newName: UnsafeRawBufferPointer, in newDir: VolumeFATNode) -> VolumeError {
        core.pointee.rename(dir, name, newDir, newName)
    }

    // MARK: Volume

    public func space() -> VolumeResult<VolumeSpace> { core.pointee.space() }

    /// Writes everything out and marks the volume clean.
    public func sync() -> VolumeError { core.pointee.sync() }

    /// Syncs and refuses further changes through any copy.
    public func unmount() -> VolumeError {
        let e = core.pointee.sync()
        core.pointee.writable = false
        return e
    }

    public func describe(_ w: inout TextWriter) {
        let c = core.pointee
        w.text("fat"); w.decimal(UInt64(c.l.type.rawValue))
        w.kv("cluster", c.l.clusterBytes); w.kv("clusters", UInt64(c.l.clusters))
        if c.freeKnown { w.kv("free", UInt64(c.free)) }
        w.kv("rw", isWritable ? 1 : 0)
        if c.foundDirty { w.kv("dirty", 1) }
        if c.faulted { w.kv("faulted", 1) }
        if c.lastIO != .success { w.kv("io", c.lastIO.label) }
    }
}

extension VolumeFATCore {
    mutating func open(_ o: VolumeFATOptions, state: UInt8) -> VolumeError {
        let one = entry(1)
        guard ok else { return err }
        wasDirty = state & 1 != 0
        if l.type != .fat12 && (one & l.cleanBit == 0 || one & l.okBit == 0) { wasDirty = true }
        foundDirty = wasDirty
        if l.type == .fat32 {
            if l.infoSector > 0 {
                guard load(UInt64(l.infoSector), bounce) else { return err }
                let b = Bytes.frozen(bounce)
                if Self.isInfo(b) {
                    infoValid = true
                    let f = Bytes.r32(b, 488), h = Bytes.r32(b, 492)
                    if f <= l.clusters { free = f; freeKnown = !writable } else { infoStale = true }
                    if l.valid(h) { hint = h }
                }
            }
            if l.backupSector > 0 {
                guard load(UInt64(l.backupSector), bounce) else { return err }
                if case .success(let b) = VolumeFATLayout.parse(Bytes.frozen(bounce), deviceBytes: dev.geometry.bytes) {
                    backupValid = b == l
                }
            }
        }
        if l.type == .fat32 {
            let r = entry(l.rootCluster)
            guard ok else { return err }
            if r == 0 { return .corrupt }
        }
        findLabel()
        guard ok else { return err }
        guard writable else { return .ok }
        if wasDirty && !o.allowDirty { return .dirty }
        if !countFree(compare: true) {
            guard err == .inconsistent, o.allowInconsistent else { return err }
            err = .ok
            guard countFree(compare: false), mark(dirty: true), mirrorTable(), flushDevice() else { return err }
        }
        return .ok
    }

    mutating func findLabel() {
        guard var w = walk(l.rootCluster, to: 0) else { return }
        while true {
            guard let m = slot(slotAddress(w)), m[0] != 0 else { return }
            if m[0] != 0xe5 && m[11] & 0x3f != 0x0f && m[11] & 0x18 == 0x08 { label = VolumeShortName(Bytes.frozen(m)); return }
            if !advance(&w) { return }
        }
    }

    mutating func space() -> VolumeResult<VolumeSpace> {
        err = .ok
        if !freeKnown && !countFree(compare: false) { return .failure(err) }
        var s = VolumeSpace()
        s.unit = UInt32(l.clusterBytes)
        s.total = UInt64(l.clusters) * UInt64(l.clusterBytes)
        s.free = UInt64(free) * UInt64(l.clusterBytes)
        s.writable = writable && !faulted
        return .success(s)
    }
}
