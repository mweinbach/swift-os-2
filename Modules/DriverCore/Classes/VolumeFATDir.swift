/// Walks the 32-byte slots of one directory.
struct VolumeDirWalk {
    var dir: UInt32
    var index: UInt32 = 0
    var cluster: UInt32
    init(_ dir: UInt32) { self.dir = dir; cluster = dir }
}

extension VolumeFATCore {
    static var maxSlots: UInt32 { 65536 }
    var slotsPerCluster: UInt32 { UInt32(l.clusterBytes / 32) }

    var rootNode: VolumeFATNode {
        var n = VolumeFATNode()
        n.cluster = l.rootCluster
        return n
    }

    func node(from e: UnsafeRawBufferPointer) -> VolumeFATNode {
        var n = VolumeFATNode()
        n.isRoot = false
        n.short = VolumeShortName(e)
        n.attributes = e[11]
        n.cluster = UInt32(Bytes.r16(e, 26))
        if l.type == .fat32 { n.cluster |= UInt32(Bytes.r16(e, 20) & 0x0fff) << 16 }
        n.size = n.isDirectory ? 0 : Bytes.r32(e, 28)
        n.modified = VolumeTime.decode(date: Bytes.r16(e, 24), time: Bytes.r16(e, 22))
        n.created = VolumeTime.decode(date: Bytes.r16(e, 16), time: Bytes.r16(e, 14))
        if n.created == 0 { n.created = n.modified }
        return n
    }

    func setCluster(_ c: UInt32, _ e: UnsafeMutableRawBufferPointer) {
        Bytes.w16(UInt16(truncatingIfNeeded: c), e, 26)
        if l.type == .fat32 { Bytes.w16(UInt16(truncatingIfNeeded: c >> 16), e, 20) }
    }

    func stat(_ n: VolumeFATNode) -> VolumeStat {
        var s = VolumeStat()
        s.id = n.id; s.kind = n.isDirectory ? .directory : .file; s.size = UInt64(n.size)
        s.created = n.created; s.modified = n.modified
        s.writable = writable && !faulted && (n.isDirectory || n.attributes & 1 == 0)
        s.hidden = n.attributes & 2 != 0
        return s
    }

    // MARK: Slot access

    /// Positions a walk at `index`. False past the end of the directory.
    mutating func walk(_ dir: UInt32, to index: UInt32) -> VolumeDirWalk? {
        var w = VolumeDirWalk(dir)
        if dir == 0 {
            guard l.type != .fat32 else { fail(.corrupt); return nil }
            guard index < UInt32(l.rootEntries) else { return nil }
            w.index = index
            return w
        }
        guard l.valid(dir) else { fail(.corrupt); return nil }
        guard index < Self.maxSlots else { return nil }
        var hops = index / slotsPerCluster
        guard hops < l.clusters else { return nil }
        while hops > 0 {
            w.cluster = next(w.cluster)
            if w.cluster == 0 { return nil }
            hops -= 1
        }
        w.index = index
        return w
    }

    func slotAddress(_ w: VolumeDirWalk) -> UInt64 {
        if w.dir == 0 { return l.rootStart * UInt64(l.sectorBytes) + UInt64(w.index) * 32 }
        return l.sector(w.cluster) * UInt64(l.sectorBytes) + UInt64(w.index % slotsPerCluster) * 32
    }

    mutating func slot(_ at: UInt64, dirty: Bool = false) -> UnsafeMutableRawBufferPointer? {
        let ss = UInt64(l.sectorBytes)
        guard let m = cached(at / ss, dirty: dirty) else { return nil }
        return Bytes.part(m, Int(at % ss), 32)
    }

    /// Advances one slot. False at the end of the allocated directory.
    mutating func advance(_ w: inout VolumeDirWalk) -> Bool {
        let i = w.index + 1
        if w.dir == 0 {
            guard i < UInt32(l.rootEntries) else { return false }
        } else if i % slotsPerCluster == 0 {
            guard i < Self.maxSlots else { return false }
            let c = next(w.cluster)
            if c == 0 { return false }
            w.cluster = c
        }
        w.index = i
        return true
    }

    // MARK: Reading entries

    /// Finds the next entry at or after the walk position. On success the
    /// walk rests on the short entry, `long` holds the long name (possibly
    /// empty) and `alias` the short one.
    mutating func nextEntry(_ w: inout VolumeDirWalk, _ live: inout Bool, names: Bool = true) -> VolumeFATNode? {
        var expect = 0, count = 0, length = 0, sum: UInt8 = 0
        while live {
            let at = slotAddress(w)
            guard let m = slot(at) else { live = false; return nil }
            let e = Bytes.frozen(m)
            if e[0] == 0 { live = false; return nil }
            let attr = e[11]
            if e[0] == 0xe5 {
                expect = 0
            } else if attr & 0x3f == 0x0f {
                if names {
                    let seq = Int(e[0] & 0x3f)
                    if e[0] & 0x40 != 0 {
                        expect = seq <= 20 ? seq : 0; count = seq; length = seq * 13; sum = e[13]
                    }
                    if expect > 0 && seq == expect && e[13] == sum && e[0] & 0x80 == 0 {
                        var k = 0
                        while k < 13 {
                            let ch = Bytes.r16(e, VolumeFATName.slotOffset(k)), i = (seq - 1) * 13 + k
                            long[i] = ch
                            if ch == 0 && i < length { length = i }
                            k += 1
                        }
                        expect = seq == 1 ? -1 : seq - 1
                    } else { expect = 0 }
                }
            } else if attr & 0x08 == 0 && !(w.dir != l.rootCluster && e[0] == 46 && w.index < 2) {
                var n = node(from: e)
                n.parent = w.dir; n.index = w.index; n.at = at
                if names {
                    longCount = 0
                    if expect == -1 && n.short.checksum == sum {
                        n.slots = UInt8(count)
                        if VolumeFATName.presentable(long, length) { longCount = length }
                    }
                    aliasCount = n.short.render(e[12], alias)
                    if aliasCount == 0 { alias[0] = 95; aliasCount = 1 }
                }
                return n
            } else { expect = 0 }
            live = advance(&w)
        }
        return nil
    }

    /// Looks up the name in `want`.
    mutating func find(_ dir: UInt32, _ n: Int) -> VolumeFATNode? {
        guard var w = walk(dir, to: 0) else { return nil }
        var live = true
        while let f = nextEntry(&w, &live) {
            if (longCount > 0 && VolumeFATName.same(want, n, long, longCount))
                || VolumeFATName.same(want, n, alias, aliasCount) { return f }
            live = advance(&w)
        }
        return nil
    }

    mutating func decode(_ name: UnsafeRawBufferPointer) -> Int {
        switch VolumeFATName.decode(name, want) {
        case .success(let n): return n
        case .failure(let e): fail(e); return 0
        }
    }

    mutating func child(_ dir: VolumeFATNode, _ name: UnsafeRawBufferPointer) -> VolumeFATNode {
        guard dir.isDirectory else { fail(.notDirectory); return dir }
        let n = decode(name)
        guard n > 0 else { return dir }
        guard let f = find(dir.cluster, n) else { fail(.notFound); return dir }
        return checked(f)
    }

    mutating func checked(_ f: VolumeFATNode) -> VolumeFATNode {
        if f.isDirectory ? !l.valid(f.cluster) || f.cluster == l.rootCluster
            : (f.cluster != 0 && !l.valid(f.cluster)) || (f.cluster == 0 && f.size > 0) { fail(.corrupt) }
        return f
    }

    mutating func resolve(_ path: UnsafeRawBufferPointer) -> VolumeFATNode {
        var cur = rootNode, i = 0
        while ok {
            let c = VolumePath.next(path, &i)
            if c.count == 0 { break }
            cur = child(cur, c)
        }
        return cur
    }

    /// Re-reads size and position from disk so that separate copies of a
    /// node agree.
    mutating func refresh(_ n: inout VolumeFATNode) -> Bool {
        if n.isRoot { return true }
        guard let m = slot(n.at) else { return false }
        let f = node(from: Bytes.frozen(m))
        guard m[0] != 0xe5, m[0] != 0, f.short == n.short, f.isDirectory == n.isDirectory else { return fail(.notFound) }
        if f.cluster != n.cluster { n.hintEpoch = 0 }
        n.cluster = f.cluster; n.size = f.size; n.attributes = f.attributes
        n.created = f.created; n.modified = f.modified
        _ = checked(n)
        return ok
    }

    mutating func list(_ dir: VolumeFATNode, _ cur: inout VolumeFATCursor, _ out: UnsafeMutableRawBufferPointer) -> VolumeEntry? {
        guard dir.isDirectory else { fail(.notDirectory); return nil }
        if cur.done { return nil }
        guard cur.cookie < UInt64(Self.maxSlots) else { cur.done = true; return nil }
        let index = UInt32(cur.cookie)
        var w: VolumeDirWalk
        if cur.epoch == epoch && cur.dir == dir.cluster && dir.cluster != 0 && l.valid(cur.cluster) {
            w = VolumeDirWalk(dir.cluster); w.index = index; w.cluster = cur.cluster
        } else {
            guard let x = walk(dir.cluster, to: index) else { cur.done = ok; return nil }
            w = x
        }
        var live = true
        guard let f = nextEntry(&w, &live) else { cur.done = ok; return nil }
        let len = longCount > 0 ? VolumeFATName.encode(long, longCount, out) : VolumeFATName.encode(alias, aliasCount, out)
        guard len >= 0 else { fail(.bufferTooSmall); return nil }
        if advance(&w) {
            cur.cookie = UInt64(w.index); cur.dir = w.dir; cur.cluster = w.cluster; cur.epoch = epoch
        } else {
            guard ok else { return nil }
            cur.cookie = UInt64(w.index) + 1; cur.done = true
        }
        return VolumeEntry(stat: stat(f), nameLength: len)
    }

    // MARK: Changing entries

    /// Writes back pending table changes, then the entry.
    mutating func update(_ n: inout VolumeFATNode, ordered: Bool = true) -> Bool {
        guard ordered ? barrier() : commitCache() else { return false }
        guard let e = slot(n.at, dirty: true) else { return false }
        let t = now()
        setCluster(n.cluster, e)
        Bytes.w32(n.size, e, 28)
        Bytes.w16(UInt16(truncatingIfNeeded: t), e, 22); Bytes.w16(UInt16(t >> 16), e, 24); Bytes.w16(UInt16(t >> 16), e, 18)
        e[11] |= 0x20
        n.attributes = e[11]
        n.modified = VolumeTime.decode(date: UInt16(t >> 16), time: UInt16(truncatingIfNeeded: t))
        return commitCache()
    }

    mutating func touch(_ dir: VolumeFATNode) {
        guard !dir.isRoot, ok, let e = slot(dir.at, dirty: true) else { return }
        let t = now()
        Bytes.w16(UInt16(truncatingIfNeeded: t), e, 22); Bytes.w16(UInt16(t >> 16), e, 24)
    }

    mutating func zero(_ c: UInt32, clusters: Int = 1) -> Bool {
        forget(c)
        Bytes.zero(bulk)
        var s = l.sector(c), left = clusters * l.clusterSectors
        while left > 0 {
            let n = min(left, bulk.count / l.sectorBytes)
            guard store(s, Bytes.frozen(bulk, n * l.sectorBytes)) else { return false }
            s += UInt64(n); left -= n
        }
        return true
    }

    /// Chooses a unique short name for `want`. Returns the number of long
    /// name slots needed, or -1.
    mutating func chooseShort(_ dir: UInt32, _ n: Int, ignoring: UInt64) -> (VolumeShortName, Int) {
        let (basis, exact, lossy) = VolumeFATName.basis(want, n)
        let slots = (n + 12) / 13
        var window = 1
        while window < 1_000_000 {
            var taken = BitSet64(), clash = false
            guard var w = walk(dir, to: 0) else { return (basis, -1) }
            var live = true
            while live {
                let at = slotAddress(w)
                guard let m = slot(at) else { return (basis, -1) }
                if m[0] == 0 { break }
                if m[0] != 0xe5 && m[11] & 0x3f != 0x0f && at != ignoring {
                    let s = VolumeShortName(Bytes.frozen(m))
                    if s == basis { clash = true }
                    let t = VolumeFATName.tail(of: s, basis: basis)
                    if t >= window && t < window + 64 { taken.insert(t - window) }
                }
                live = advance(&w)
            }
            guard ok else { return (basis, -1) }
            if !lossy && !clash { return (basis, exact ? 0 : slots) }
            if let i = taken.claim() { return (VolumeFATName.tailed(basis, window + i), slots) }
            window += 64
        }
        fail(.exists)
        return (basis, -1)
    }

    /// Finds `count` consecutive free slots, growing the directory if needed.
    mutating func reserve(_ dir: UInt32, _ count: Int) -> VolumeDirWalk? {
        guard var w = walk(dir, to: 0) else { return nil }
        var start = w, run = 0, ended = false
        while true {
            if !ended {
                guard let m = slot(slotAddress(w)) else { return nil }
                if m[0] == 0 { ended = true }
                if ended || m[0] == 0xe5 { if run == 0 { start = w }; run += 1 } else { run = 0 }
            } else { if run == 0 { start = w }; run += 1 }
            if run == count { return start }
            if advance(&w) { continue }
            guard ok else { return nil }
            guard dir != 0, w.index + 1 < Self.maxSlots else { fail(.noSpace); return nil }
            let c = allocate(1).head
            guard c != 0, zero(c), barrier() else { return nil }
            setEntry(w.cluster, c)
            guard barrier() else { return nil }
            w.index += 1; w.cluster = c
            ended = true
        }
    }

    /// Stores `want` with the prepared short entry `template`.
    mutating func insert(_ dir: UInt32, _ n: Int, _ short: VolumeShortName, _ slots: Int,
                         at start: VolumeDirWalk, _ template: UnsafeRawBufferPointer) -> VolumeFATNode {
        var w = start, seq = slots
        let sum = short.checksum
        while seq > 0 {
            guard let e = slot(slotAddress(w), dirty: true) else { return rootNode }
            Bytes.zero(e)
            e[0] = UInt8(seq) | (seq == slots ? 0x40 : 0); e[11] = 0x0f; e[13] = sum
            var k = 0
            while k < 13 {
                let i = (seq - 1) * 13 + k
                Bytes.w16(i < n ? want[i] : i == n ? 0 : 0xffff, e, VolumeFATName.slotOffset(k))
                k += 1
            }
            guard advance(&w) else { fail(.corrupt); return rootNode }
            seq -= 1
        }
        // Long name slots land first, so a crash orphans only those.
        if slots > 0 && slotAddress(w) / UInt64(l.sectorBytes) != slotAddress(start) / UInt64(l.sectorBytes) {
            guard commitCache() else { return rootNode }
        }
        let at = slotAddress(w)
        guard let e = slot(at, dirty: true) else { return rootNode }
        Bytes.copy(template, into: e)
        short.store(e)
        e[12] = 0
        var f = node(from: Bytes.frozen(e))
        f.parent = dir; f.index = w.index; f.at = at; f.slots = UInt8(slots)
        _ = commitCache()
        return f
    }

    /// Deletes the short entry first, then its long name slots.
    mutating func erase(_ n: VolumeFATNode) -> Bool {
        guard let e = slot(n.at, dirty: true) else { return false }
        e[0] = 0xe5
        guard commitCache() else { return false }
        guard n.slots > 0 else { return true }
        guard var w = walk(n.parent, to: n.index - UInt32(n.slots)) else { return fail(.corrupt) }
        var k = 0
        while k < Int(n.slots) {
            guard let m = slot(slotAddress(w), dirty: true) else { return false }
            m[0] = 0xe5
            _ = advance(&w); k += 1
        }
        return commitCache()
    }

    func dotEntry(_ e: UnsafeMutableRawBufferPointer, _ dots: Int, _ c: UInt32, _ t: UInt32) {
        Bytes.zero(e)
        var s = VolumeShortName()
        s[0] = 46
        if dots == 2 { s[1] = 46 }
        s.store(e)
        e[11] = 0x10
        stamp(e, t)
        setCluster(c, e)
    }

    func stamp(_ e: UnsafeMutableRawBufferPointer, _ t: UInt32) {
        let d = UInt16(t >> 16), h = UInt16(truncatingIfNeeded: t)
        Bytes.w16(h, e, 14); Bytes.w16(d, e, 16); Bytes.w16(d, e, 18); Bytes.w16(h, e, 22); Bytes.w16(d, e, 24)
    }

    mutating func create(_ dir: VolumeFATNode, _ name: UnsafeRawBufferPointer, directory: Bool) -> VolumeFATNode {
        err = .ok
        guard writable else { fail(.readOnly); return dir }
        guard dir.isDirectory else { fail(.notDirectory); return dir }
        let n = decode(name)
        guard n > 0 else { return dir }
        guard VolumeFATName.creatable(want, n) else { fail(.invalidName); return dir }
        if find(dir.cluster, n) != nil { fail(.exists); return dir }
        guard ok else { return dir }
        if directory && free == 0 { fail(.noSpace); return dir }
        guard mutate() else { return dir }
        defer { _ = finish() }
        let (short, slots) = chooseShort(dir.cluster, n, ignoring: 0)
        guard slots >= 0, let start = reserve(dir.cluster, slots + 1) else { return dir }
        let t = now()
        var c: UInt32 = 0
        if directory {
            c = allocate(1).head
            guard c != 0, zero(c), let m = cached(l.sector(c), dirty: true) else { return dir }
            dotEntry(Bytes.part(m, 0, 32), 1, c, t)
            dotEntry(Bytes.part(m, 32, 32), 2, dir.isRoot ? 0 : dir.cluster, t)
            guard barrier() else { return dir }
        }
        Bytes.zero(template)
        template[11] = directory ? 0x10 : 0x20
        stamp(template, t); setCluster(c, template)
        let f = insert(dir.cluster, n, short, slots, at: start, Bytes.frozen(template))
        touch(dir)
        return f
    }

    mutating func isEmpty(_ dir: UInt32) -> Bool {
        guard var w = walk(dir, to: 0) else { return false }
        var live = true
        return nextEntry(&w, &live, names: false) == nil && ok
    }

    /// Checks that a chain is sound before anything is unlinked.
    mutating func chainLength(_ head: UInt32, limit: UInt32 = .max) -> UInt32 {
        var c = head, n: UInt32 = 0
        let cap = min(limit, l.clusters)
        while c != 0 {
            guard l.valid(c), n < cap else { fail(.corrupt); return n }
            n += 1
            c = next(c)
            if !ok { return n }
        }
        return n
    }

    mutating func remove(_ dir: VolumeFATNode, _ name: UnsafeRawBufferPointer, kind: VolumeKind?) -> VolumeError {
        err = .ok
        guard writable else { return .readOnly }
        let f = child(dir, name)
        guard ok else { return err }
        if kind == .file && f.isDirectory { return .isDirectory }
        if kind == .directory && !f.isDirectory { return .notDirectory }
        if f.isDirectory {
            guard isEmpty(f.cluster) else { return ok ? .notEmpty : err }
        } else if f.attributes & 1 != 0 { return .denied }
        _ = chainLength(f.cluster)
        guard ok else { return err }
        guard mutate() else { return err }
        if erase(f) {
            touch(dir)
            if f.cluster != 0 && barrier() { release(f.cluster, directory: f.isDirectory) }
        }
        return finish()
    }

    /// Parent of a subdirectory, from its `..` entry.
    mutating func parentOf(_ dir: UInt32) -> UInt32 {
        guard let m = cached(l.sector(dir)) else { return 0 }
        let e = Bytes.part(Bytes.frozen(m), 32, 32)
        guard e[0] == 46, e[1] == 46, e[11] & 0x10 != 0 else { fail(.corrupt); return 0 }
        let c = node(from: e).cluster
        if c == 0 { return l.rootCluster }
        guard l.valid(c) else { fail(.corrupt); return 0 }
        return c
    }

    mutating func rename(_ from: VolumeFATNode, _ old: UnsafeRawBufferPointer,
                         _ to: VolumeFATNode, _ new: UnsafeRawBufferPointer) -> VolumeError {
        err = .ok
        guard writable else { return .readOnly }
        guard to.isDirectory else { return .notDirectory }
        let src = child(from, old)
        guard ok else { return err }
        let n = decode(new)
        guard n > 0 else { return err }
        guard VolumeFATName.creatable(want, n) else { return .invalidName }
        let moving = from.cluster != to.cluster
        if src.isDirectory && moving {
            var c = to.cluster, depth = 0
            while c != l.rootCluster {
                if c == src.cluster { return .cycle }
                depth += 1
                guard depth < 4096 else { return .corrupt }
                c = parentOf(c)
                guard ok else { return err }
            }
            _ = parentOf(src.cluster)
            guard ok else { return err }
        }
        var target = find(to.cluster, n)
        guard ok else { return err }
        if let t = target {
            _ = checked(t)
            guard ok else { return err }
            if t.at == src.at {
                // Same entry: only a change of case or alias remains.
                let shown = longCount > 0 ? long : alias, len = longCount > 0 ? longCount : aliasCount
                var same = len == n, i = 0
                while same && i < n { same = shown[i] == want[i]; i += 1 }
                if same { return .ok }
                target = nil
            } else {
                if t.isDirectory { return src.isDirectory ? .exists : .isDirectory }
                if src.isDirectory { return .notDirectory }
                if t.attributes & 1 != 0 { return .denied }
                if t.cluster != 0 && t.cluster == src.cluster { return .crossLinked }
                _ = chainLength(t.cluster)
                guard ok else { return err }
            }
        }
        guard mutate() else { return err }
        relink(src, n, from, to, target)
        return finish()
    }

    mutating func relink(_ src: VolumeFATNode, _ n: Int, _ from: VolumeFATNode, _ to: VolumeFATNode, _ target: VolumeFATNode?) {
        let e = template
        guard let m = slot(src.at) else { return }
        Bytes.copy(Bytes.frozen(m), into: e)
        if let t = target {
            // Unlink first and swap the target in one write: a crash can
            // leak clusters but never shares them.
            guard erase(src), barrier(), let d = slot(t.at, dirty: true) else { return }
            Bytes.copy(Bytes.part(Bytes.frozen(e), 13, 19), into: d, at: 13)
            d[11] = e[11]
            touch(from); touch(to)
            if t.cluster != 0 && barrier() { release(t.cluster) }
            return
        }
        let (short, slots) = chooseShort(to.cluster, n, ignoring: src.at)
        guard slots >= 0 else { return }
        // Reserve before unlinking so a full directory changes nothing.
        guard let start = reserve(to.cluster, slots + 1), erase(src), barrier() else { return }
        _ = insert(to.cluster, n, short, slots, at: start, Bytes.frozen(e))
        guard ok else { return }
        if src.isDirectory && from.cluster != to.cluster {
            guard let d = cached(l.sector(src.cluster), dirty: true) else { return }
            setCluster(to.isRoot ? 0 : to.cluster, Bytes.part(d, 32, 32))
        }
        touch(from); touch(to)
    }
}
