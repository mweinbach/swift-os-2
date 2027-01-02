public struct USBFATEntry {
    public var cluster: UInt32
    public var size: UInt32
    public var attributes: UInt8
    /// The short name, or the long name when it fits.
    public var name = HardwareName()
    public var isDirectory: Bool { attributes & 0x10 != 0 }
}

/// Read-only FAT32 volume on any block device.
public struct USBFATReader<D: StorageDriver> {
    public var device: D
    public let sectorBytes: Int
    public let clusterSectors: Int
    public let clusters: UInt32
    public let root: UInt32
    let fatStart: UInt64, dataStart: UInt64
    let block: UnsafeMutableRawBufferPointer
    let names: UnsafeMutableRawBufferPointer
    var cached: UInt64 = .max
    public private(set) var status = DriverStatus.success

    /// Scratch needed for a device with this block size.
    public static func scratchBytes(blockBytes: Int) -> Int { blockBytes + 512 }

    /// Mounts the volume that begins at block 0 of `device`.
    public init?(device: D, scratch: UnsafeMutableRawBufferPointer) {
        var d = device
        let bs = d.geometry.blockBytes
        guard bs <= 4096, scratch.count >= bs + 512 else { return nil }
        let blk = Bytes.part(scratch, 0, bs)
        guard d.read(0, into: blk) == .success else { return nil }
        let b = Bytes.frozen(blk)
        let ss = Int(Bytes.r16(b, 11)), spc = Int(b[13]), reserved = UInt64(Bytes.r16(b, 14)), fats = UInt64(b[16])
        let fat = UInt64(Bytes.r32(b, 36)), total = UInt64(Bytes.r32(b, 32)), root = Bytes.r32(b, 44) & 0x0fff_ffff
        guard Bytes.r16(b, 510) == 0xaa55, ss >= 512, ss <= bs, ss & (ss - 1) == 0, spc > 0, spc & (spc - 1) == 0,
              reserved > 0, fats > 0, fats <= 4, Bytes.r16(b, 17) == 0, Bytes.r16(b, 22) == 0, fat > 0 else { return nil }
        let start = reserved + fats * fat
        guard total > start, total * UInt64(ss) <= d.geometry.bytes else { return nil }
        let count = min((total - start) / UInt64(spc), fat * UInt64(ss) / 4 > 2 ? fat * UInt64(ss) / 4 - 2 : 0, 0x0fff_fff5)
        guard count > 0, root >= 2, UInt64(root) < count + 2 else { return nil }
        let flags = Bytes.r16(b, 40), active = flags & 0x80 != 0 ? UInt64(flags & 0xf) : 0
        guard active < fats else { return nil }
        self.device = d; sectorBytes = ss; clusterSectors = spc; clusters = UInt32(count); self.root = root
        fatStart = reserved + active * fat; dataStart = start
        block = blk; names = Bytes.part(scratch, bs, 512); cached = 0
    }

    public var rootDirectory: USBFATEntry { USBFATEntry(cluster: root, size: 0, attributes: 0x10) }

    func valid(_ c: UInt32) -> Bool { c >= 2 && c - 2 < clusters }
    func sector(_ c: UInt32) -> UInt64 { dataStart + UInt64(c - 2) * UInt64(clusterSectors) }

    /// Loads the sector and returns its offset inside `block`.
    mutating func load(_ s: UInt64) -> Int? {
        let per = UInt64(block.count / sectorBytes), lba = s / per
        if lba != cached {
            cached = .max
            status = device.read(lba, into: block)
            guard status == .success else { return nil }
            cached = lba
        }
        return Int(s % per) * sectorBytes
    }

    /// Next cluster in a chain, 0 at its end, nil when broken.
    mutating func next(_ c: UInt32) -> UInt32? {
        let o = UInt64(c) * 4
        guard let base = load(fatStart + o / UInt64(sectorBytes)) else { return nil }
        let v = Bytes.r32(Bytes.frozen(block), base + Int(o % UInt64(sectorBytes))) & 0x0fff_ffff
        if v >= 0x0fff_fff8 { return 0 }
        guard valid(v) else { status = .fault; return nil }
        return v
    }

    static func matches(_ want: UnsafeRawBufferPointer, _ have: UnsafeRawBufferPointer) -> Bool {
        guard want.count == have.count else { return false }
        var i = 0
        while i < want.count { if Bytes.fold(want[i]) != Bytes.fold(have[i]) { return false }; i += 1 }
        return true
    }

    /// Visits entries until `visit` returns true. `visit` gets the entry,
    /// its short name, and its long name (empty when absent).
    mutating func walk(_ dir: UInt32, _ visit: (USBFATEntry, UnsafeRawBufferPointer, UnsafeRawBufferPointer) -> Bool) -> Bool {
        var c = dir == 0 ? root : dir, hops: UInt32 = 0
        guard valid(c) else { status = .fault; return false }
        let long = Bytes.part(names, 0, 260), short = Bytes.part(names, 300, 12)
        var expect = 0, longLen = 0, sum: UInt8 = 0
        status = .success
        while c != 0 {
            hops += 1
            guard hops <= min(clusters, 65536) else { status = .fault; return false }
            var s = 0
            while s < clusterSectors {
                guard let base = load(sector(c) + UInt64(s)) else { return false }
                var o = base
                while o < base + sectorBytes {
                    let e = Bytes.part(Bytes.frozen(block), o, 32)
                    o += 32
                    if e[0] == 0 { return false }
                    if e[0] == 0xe5 { expect = 0; longLen = 0; continue }
                    let attr = e[11]
                    if attr & 0x3f == 0x0f {
                        let seq = Int(e[0] & 0x1f)
                        if e[0] & 0x40 != 0 {
                            expect = seq; sum = e[13]; longLen = seq * 13
                            if seq == 0 || seq > 20 { expect = 0; longLen = 0 }
                        }
                        guard expect > 0, seq == expect, e[13] == sum else { expect = 0; longLen = 0; continue }
                        var k = 0
                        while k < 13 {
                            let at = k < 5 ? 1 + k * 2 : k < 11 ? 14 + (k - 5) * 2 : 28 + (k - 11) * 2
                            let ch = Bytes.r16(e, at), i = (seq - 1) * 13 + k
                            if ch == 0 || ch == 0xffff { longLen = min(longLen, i) }
                            long[i] = ch < 0x80 ? UInt8(ch) : 0x3f
                            k += 1
                        }
                        expect = seq == 1 ? -1 : seq - 1
                        continue
                    }
                    var check: UInt8 = 0, k = 0
                    while k < 11 { check = (check >> 1 | check << 7) &+ e[k]; k += 1 }
                    let ln = expect == -1 && check == sum ? longLen : 0
                    expect = 0; longLen = 0
                    if attr & 0x08 != 0 { continue }
                    var n = 0, end = 8
                    while end > 0 && e[end - 1] == 0x20 { end -= 1 }
                    k = 0
                    while k < end { short[n] = k == 0 && e[0] == 5 ? 0xe5 : e[k]; n += 1; k += 1 }
                    end = 11
                    while end > 8 && e[end - 1] == 0x20 { end -= 1 }
                    if end > 8 { short[n] = 0x2e; n += 1 }
                    k = 8
                    while k < end { short[n] = e[k]; n += 1; k += 1 }
                    var f = USBFATEntry(cluster: (UInt32(Bytes.r16(e, 20)) << 16 | UInt32(Bytes.r16(e, 26))) & 0x0fff_ffff,
                                        size: Bytes.r32(e, 28), attributes: attr)
                    let sn = Bytes.frozen(short, n), lname = Bytes.frozen(long, ln)
                    let shown = ln > 0 && ln <= HardwareName.capacity ? lname : sn
                    k = 0
                    while k < shown.count { f.name.append(shown[k] > 0x20 && shown[k] < 0x7f ? shown[k] : 0x5f); k += 1 }
                    if visit(f, sn, lname) { return true }
                }
                s += 1
            }
            guard let nx = next(c) else { return false }
            c = nx
        }
        return false
    }

    public mutating func list(_ dir: USBFATEntry, _ visit: (USBFATEntry) -> Void) -> DriverStatus {
        guard dir.isDirectory else { return .invalidArgument }
        _ = walk(dir.cluster) { f, _, _ in visit(f); return false }
        return status
    }

    public mutating func find(_ path: StaticString) -> USBFATEntry? { find(Bytes.view(path)) }

    /// Looks up a slash-separated path from the root, ignoring case.
    public mutating func find(_ path: UnsafeRawBufferPointer) -> USBFATEntry? {
        var cur = rootDirectory, i = 0
        status = .success
        while i < path.count {
            if path[i] == 0x2f { i += 1; continue }
            var j = i
            while j < path.count && path[j] != 0x2f { j += 1 }
            guard cur.isDirectory else { return nil }
            let want = Bytes.part(path, i, j - i)
            var hit: USBFATEntry?
            _ = walk(cur.cluster) { f, s, l in
                if Self.matches(want, s) || (l.count > 0 && Self.matches(want, l)) { hit = f; return true }
                return false
            }
            guard let hit else { return nil }
            cur = hit; i = j
        }
        return cur
    }

    /// Reads up to `out.count` bytes from `offset`. Returns the count, or
    /// nil with `status` set.
    public mutating func read(_ f: USBFATEntry, at offset: UInt32 = 0, into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard !f.isDirectory else { status = .invalidArgument; return nil }
        status = .success
        guard offset < f.size, out.count > 0 else { return 0 }
        let want = min(out.count, Int(f.size - offset)), cb = clusterSectors * sectorBytes
        var c = f.cluster, skip = Int(offset) / cb, within = Int(offset) % cb, done = 0
        guard valid(c) else { status = .fault; return nil }
        while skip > 0 {
            guard let n = next(c) else { return nil }
            guard n != 0 else { status = .fault; return nil }
            c = n; skip -= 1
        }
        let per = block.count / sectorBytes
        while done < want {
            let s = sector(c) + UInt64(within / sectorBytes), lead = within % sectorBytes
            if lead == 0 && s % UInt64(per) == 0 && want - done >= block.count && (cb - within) >= block.count {
                // Whole blocks of consecutive clusters go straight to the caller.
                let limit = min((want - done) / block.count, device.geometry.maxBlocks, 256) * block.count
                var run = cb - within, tail = c
                while run < limit, let n = next(tail), n == tail + 1 { tail = n; run += cb }
                status = .success
                let m = min(run, limit) / block.count * block.count
                status = device.read(s / UInt64(per), into: Bytes.part(out, done, m))
                guard status == .success else { return nil }
                done += m
                let pos = within + m, adv = (pos - 1) / cb
                c += UInt32(adv); within = pos - adv * cb
            } else {
                guard let base = load(s) else { return nil }
                let n = min(sectorBytes - lead, want - done)
                _ = Bytes.move(Bytes.part(Bytes.frozen(block), base + lead, n), into: out, at: done)
                done += n; within += n
            }
            if within == cb && done < want {
                guard let n = next(c) else { return nil }
                guard n != 0 else { status = .fault; return nil }
                c = n; within = 0
            }
        }
        return done
    }
}
