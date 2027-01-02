extension VolumeFATCore {
    enum Transfer {
        case read(UnsafeMutableRawBufferPointer)
        case write(UnsafeRawBufferPointer)
        case zero
    }

    func clustersFor(_ bytes: UInt64) -> UInt32 {
        let cb = UInt64(l.clusterBytes)
        return UInt32((bytes + cb - 1) / cb)
    }

    /// Moves `count` bytes between the chain and memory, joining runs of
    /// consecutive clusters. Bytes at or past `fresh` are in clusters whose
    /// old contents do not matter.
    mutating func transfer(_ n: inout VolumeFATNode, _ offset: UInt64, _ count: Int, _ mode: Transfer,
                           fresh: UInt64 = .max) -> Bool {
        guard count > 0 else { return true }
        let cb = l.clusterBytes, ss = l.sectorBytes
        var index = UInt32(offset / UInt64(cb)), within = Int(offset % UInt64(cb)), done = 0
        var c = seek(&n, index)
        guard c != 0 else { return false }
        let limit: Int
        if case .zero = mode { Bytes.zero(bulk); limit = bulk.count } else { limit = maxSectors * ss }
        if case .read = mode {} else { bounced = .max }
        while done < count {
            let s = l.sector(c) + UInt64(within / ss), lead = within % ss, left = count - done
            var moved = 0
            if lead == 0 && left >= ss {
                let cap = min(left, limit) / ss * ss
                var run = cb - within, tail = c
                while run < cap {
                    let nx = next(tail)
                    if !ok { return false }
                    if nx != tail + 1 { break }
                    tail = nx; run += cb
                }
                moved = min(run, cap)
                switch mode {
                case .read(let o): if !load(s, Bytes.part(o, done, moved)) { return false }
                case .write(let d): if !store(s, Bytes.part(d, done, moved)) { return false }
                case .zero: if !store(s, Bytes.frozen(bulk, moved)) { return false }
                }
            } else {
                moved = min(ss - lead, left)
                let base = offset + UInt64(done) - UInt64(lead)
                switch mode {
                case .read(let o):
                    if bounced != s {
                        bounced = .max
                        guard load(s, bounce) else { return false }
                        bounced = s
                    }
                    _ = Bytes.move(Bytes.part(Bytes.frozen(bounce), lead, moved), into: o, at: done)
                case .write(let d):
                    guard fill(s, base, fresh) else { return false }
                    _ = Bytes.move(Bytes.part(d, done, moved), into: bounce, at: lead)
                    guard store(s, Bytes.frozen(bounce)) else { return false }
                case .zero:
                    guard fill(s, base, fresh) else { return false }
                    Bytes.zero(Bytes.part(bounce, lead, moved))
                    guard store(s, Bytes.frozen(bounce)) else { return false }
                }
            }
            done += moved
            let pos = within + moved, adv = (pos - 1) / cb
            c += UInt32(adv); index += UInt32(adv); within = pos - adv * cb
            n.hintIndex = index; n.hintCluster = c; n.hintEpoch = epoch
            if within == cb && done < count {
                c = next(c); index += 1; within = 0
                if c == 0 { return fail(.corrupt) }
            }
        }
        return true
    }

    mutating func fill(_ s: UInt64, _ base: UInt64, _ fresh: UInt64) -> Bool {
        if base >= fresh { Bytes.zero(bounce); return true }
        return load(s, bounce)
    }

    mutating func read(_ n: inout VolumeFATNode, _ offset: UInt64, _ out: UnsafeMutableRawBufferPointer) -> Int {
        err = .ok
        guard !n.isDirectory else { fail(.isDirectory); return 0 }
        guard refresh(&n), offset < UInt64(n.size) else { return 0 }
        let count = Int(min(UInt64(out.count), UInt64(n.size) - offset))
        return transfer(&n, offset, count, .read(out)) ? count : 0
    }

    mutating func writableFile(_ n: inout VolumeFATNode) -> Bool {
        err = .ok
        guard writable else { return fail(.readOnly) }
        guard !faulted else { return fail(.io) }
        guard !n.isDirectory else { return fail(.isDirectory) }
        guard refresh(&n) else { return false }
        guard n.attributes & 1 == 0 else { return fail(.denied) }
        return true
    }

    /// Ensures the chain holds `need` clusters. Returns the byte offset
    /// from which clusters are newly allocated.
    mutating func grow(_ n: inout VolumeFATNode, to need: UInt32) -> UInt64 {
        let have = clustersFor(UInt64(n.size))
        guard need > have else { return .max }
        var tail: UInt32 = 0, length: UInt32 = 0
        if n.cluster != 0 {
            if have > 0 { tail = seek(&n, have - 1); length = have } else { tail = n.cluster; length = 1 }
            guard ok else { return .max }
            // A crash can leave clusters past the end; reuse them.
            while length < need {
                let c = next(tail)
                guard ok else { return .max }
                if c == 0 { break }
                tail = c; length += 1
            }
        }
        guard need > length else { return .max }
        guard need - length <= free else { fail(.noSpace); return .max }
        guard mutate() else { return .max }
        let head = allocate(need - length).head
        guard head != 0 else { return .max }
        if tail != 0 {
            guard barrier() else { return .max }
            setEntry(tail, head)
        } else { n.cluster = head; n.hintEpoch = 0 }
        return UInt64(length) * UInt64(l.clusterBytes)
    }

    mutating func write(_ n: inout VolumeFATNode, _ offset: UInt64, _ data: UnsafeRawBufferPointer) -> Int {
        guard writableFile(&n) else { return 0 }
        guard data.count > 0 else { return 0 }
        guard offset <= 0xffff_ffff, UInt64(data.count) <= 0xffff_ffff - offset else { fail(.tooLarge); return 0 }
        let end = offset + UInt64(data.count), old = UInt64(n.size)
        let fresh = grow(&n, to: clustersFor(end))
        guard ok, mutate() else { _ = finish(); return 0 }
        defer { _ = finish() }
        if offset > old && !transfer(&n, old, Int(offset - old), .zero, fresh: fresh) { return 0 }
        guard transfer(&n, offset, data.count, .write(data), fresh: fresh) else { return 0 }
        if end > old { n.size = UInt32(end) }
        return update(&n, ordered: end > old) ? data.count : 0
    }

    mutating func truncate(_ n: inout VolumeFATNode, _ size: UInt64) -> VolumeError {
        guard writableFile(&n) else { return err }
        guard size <= 0xffff_ffff else { return .tooLarge }
        let old = UInt64(n.size)
        if size > old {
            let fresh = grow(&n, to: clustersFor(size))
            guard ok, mutate() else { return finish() }
            if transfer(&n, old, Int(size - old), .zero, fresh: fresh) { n.size = UInt32(size); _ = update(&n) }
            return finish()
        }
        let keep = clustersFor(size)
        var tail: UInt32 = 0, rest = n.cluster
        if keep > 0 {
            tail = seek(&n, keep - 1)
            guard ok else { return err }
            rest = next(tail)
            guard ok else { return err }
        }
        if size == old && rest == 0 { return .ok }
        _ = chainLength(rest)
        guard ok else { return err }
        guard mutate() else { return err }
        n.size = UInt32(size)
        if keep == 0 { n.cluster = 0; n.hintEpoch = 0 }
        // Shrink the entry before giving the clusters back.
        if update(&n) && rest != 0 && barrier() {
            if keep > 0 { setEntry(tail, l.endMark); _ = barrier() }
            if ok { release(rest) }
        }
        return finish()
    }
}
