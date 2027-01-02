public struct VolumeFileDiskOptions {
    public enum Scan: UInt8 {
        /// No cross-link check.
        case none
        /// Check the whole table and as many directories as the budget allows.
        case bounded
        /// As `bounded`, but fail with `.incomplete` when the budget runs out.
        case complete
    }
    public var writable = false
    public var scan = Scan.bounded
    /// Directories and directory slots the scan may visit beyond the root
    /// and the directories on the path to the file.
    public var maxDirectories = 2048
    public var maxEntries = 1 << 18
    /// Refuse a writable disk when the outer volume is marked dirty.
    public var refuseDirty = false
    public init(writable: Bool = false) { self.writable = writable }
}

public struct VolumeFileDiskReport {
    public enum Step: UInt8 { case arguments, lookup, chain, tables, scan, ready }
    public var step = Step.arguments
    public var error = VolumeError.ok
    /// Cluster at which validation stopped.
    public var cluster: UInt32 = 0
    public var clusters: UInt32 = 0
    public var extents = 0
    public var directories = 0
    public var entries = 0
    public var scanComplete = false
    public var outerDirty = false
    public init() {}

    public func describe(_ w: inout TextWriter) {
        w.text("container"); w.kv("step", Int(step.rawValue)); w.kv("status", error.label)
        w.kv("clusters", UInt64(clusters)); w.kv("extents", extents)
        w.kv("dirs", directories); w.kv("entries", entries); w.kv("complete", scanComplete ? 1 : 0)
        if cluster != 0 { w.kv("at", UInt64(cluster)) }
        if outerDirty { w.kv("dirty", 1) }
    }
}

struct VolumeExtent {
    var first: UInt32      // cluster
    var count: UInt32      // clusters
    var logical: UInt64    // first device block within the file
}

/// The device behind a container, reached directly or through a shared pointer.
enum VolumeSource<D: StorageDriver> {
    case direct(D)
    case shared(UnsafeMutablePointer<D>)

    var geometry: StorageGeometry {
        switch self { case .direct(let d): return d.geometry; case .shared(let p): return p.pointee.geometry }
    }
    mutating func read(_ lba: UInt64, into o: UnsafeMutableRawBufferPointer) -> DriverStatus {
        switch self {
        case .direct(var d): let r = d.read(lba, into: o); self = .direct(d); return r
        case .shared(let p): return p.pointee.read(lba, into: o)
        }
    }
    mutating func write(_ lba: UInt64, from o: UnsafeRawBufferPointer) -> DriverStatus {
        switch self {
        case .direct(var d): let r = d.write(lba, from: o); self = .direct(d); return r
        case .shared(let p): return p.pointee.write(lba, from: o)
        }
    }
    mutating func flush() -> DriverStatus {
        switch self {
        case .direct(var d): let r = d.flush(); self = .direct(d); return r
        case .shared(let p): return p.pointee.flush()
        }
    }
}

/// A block device over the clusters of one preallocated file. The extents
/// are fixed at open and no transfer leaves them.
public struct VolumeFileDisk<D: StorageDriver>: StorageDriver {
    struct State {
        var source: VolumeSource<D>
        var extents: UnsafeMutableBufferPointer<VolumeExtent>   // file order
        var sorted: UnsafeMutableBufferPointer<UInt32>          // indices by cluster
        var queue: UnsafeMutableBufferPointer<UInt32>
        var count = 0
        var perCluster: UInt64
        var dataStart: UInt64
        var chunk: Int
        var last = 0
        var report = VolumeFileDiskReport()
    }

    let state: UnsafeMutablePointer<State>
    public let geometry: StorageGeometry

    /// Memory for up to `extents` fragments, including scan workspace.
    public static func memoryBytes(extents: Int = 1024) -> Int { 4096 + max(extents, 1) * 28 }

    public var report: VolumeFileDiskReport { state.pointee.report }

    /// Opens `path` inside `volume` and uses the device under it. For a
    /// writable disk that device must accept writes while `volume` itself
    /// is mounted read-only, so nothing can move or free the file.
    public static func open(_ volume: VolumeFAT<D>, path: UnsafeRawBufferPointer, memory: UnsafeMutableRawBufferPointer,
                            options: VolumeFileDiskOptions = VolumeFileDiskOptions(),
                            report: inout VolumeFileDiskReport) -> VolumeFileDisk? {
        let d = volume.core.pointee.dev
        return open(volume, path, .direct(d), 0, d.geometry, memory, options, &report)
    }

    public static func open(_ volume: VolumeFAT<D>, path: StaticString, memory: UnsafeMutableRawBufferPointer,
                            options: VolumeFileDiskOptions = VolumeFileDiskOptions(),
                            report: inout VolumeFileDiskReport) -> VolumeFileDisk? {
        open(volume, path: Bytes.view(path), memory: memory, options: options, report: &report)
    }

    static func open<V: StorageDriver>(_ volume: VolumeFAT<V>, _ path: UnsafeRawBufferPointer, _ source: VolumeSource<D>,
                                       _ base: UInt64, _ g: StorageGeometry, _ memory: UnsafeMutableRawBufferPointer,
                                       _ options: VolumeFileDiskOptions, _ report: inout VolumeFileDiskReport) -> VolumeFileDisk? {
        report = VolumeFileDiskReport()
        let l = volume.layout
        guard l.type != .fat12, l.mirrored || l.fats == 1 else { report.error = .unsupported; return nil }
        if options.writable && (g.readOnly || volume.core.pointee.writable) { report.error = .denied; return nil }
        report.outerDirty = volume.wasDirty
        if options.writable && options.refuseDirty && report.outerDirty { report.error = .dirty; return nil }

        var carve = VolumeCarve(memory)
        let home = carve.table(State.self, 1)
        let queue = carve.table(UInt32.self, min(4096, max(64, memory.count / 16)))
        let cap = min(8192, max(0, carve.left - 64) / (MemoryLayout<VolumeExtent>.stride + 4))
        let ext = carve.table(VolumeExtent.self, cap), sorted = carve.table(UInt32.self, cap)
        guard cap > 0, !carve.failed, let p = home.baseAddress else { report.error = .noMemory; return nil }
        let per = UInt64(l.sectorBytes / g.blockBytes)
        p.initialize(to: State(source: source, extents: ext, sorted: sorted, queue: queue,
                               perCluster: UInt64(l.clusterSectors) * per, dataStart: base + l.dataStart * per,
                               chunk: min(g.maxBlocks, (1 << 20) / g.blockBytes) * g.blockBytes))
        report.step = .lookup
        var size: UInt64 = 0
        var e = volume.core.pointee.mapFile(path, &p.pointee, options, &report, &size)
        let fg = StorageGeometry(blockBytes: g.blockBytes, blocks: size / UInt64(g.blockBytes), maxBlocks: g.maxBlocks,
                                 readOnly: !options.writable, removable: g.removable)
        if e == .ok && fg == nil { e = .invalidArgument }
        report.error = e
        p.pointee.report = report
        guard e == .ok, let fg else { return nil }
        return VolumeFileDisk(state: p, geometry: fg)
    }

    /// Maps a block of the file to the device and the run left in its extent.
    func locate(_ lba: UInt64) -> (UInt64, UInt64)? {
        let s = state.pointee
        var i = s.last
        func holds(_ k: Int) -> Bool {
            let e = s.extents[k]
            return lba >= e.logical && lba - e.logical < UInt64(e.count) * s.perCluster
        }
        if !holds(i) {
            var lo = 0, hi = s.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if s.extents[mid].logical <= lba { lo = mid } else { hi = mid - 1 }
            }
            guard holds(lo) else { return nil }
            i = lo; state.pointee.last = i
        }
        let e = s.extents[i], off = lba - e.logical
        return (s.dataStart + UInt64(e.first - 2) * s.perCluster + off, UInt64(e.count) * s.perCluster - off)
    }

    public func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var r = geometry.check(lba, bytes: out.count), o = 0
        let bs = geometry.blockBytes
        while r == .success && o < out.count {
            guard let (at, run) = locate(lba + UInt64(o / bs)) else { return .fault }
            let n = Int(min(UInt64(min(out.count - o, state.pointee.chunk)), run * UInt64(bs)))
            r = state.pointee.source.read(at, into: Bytes.part(out, o, n))
            o += n
        }
        return r
    }

    public func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        var r = geometry.check(lba, bytes: data.count), o = 0
        let bs = geometry.blockBytes
        while r == .success && o < data.count {
            guard let (at, run) = locate(lba + UInt64(o / bs)) else { return .fault }
            let n = Int(min(UInt64(min(data.count - o, state.pointee.chunk)), run * UInt64(bs)))
            r = state.pointee.source.write(at, from: Bytes.part(data, o, n))
            o += n
        }
        return r
    }

    public func flush() -> DriverStatus { geometry.readOnly ? .success : state.pointee.source.flush() }
}

extension VolumeFileDisk.State {
    func owns(_ c: UInt32) -> Bool {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2, e = extents[Int(sorted[mid])]
            if c < e.first { hi = mid } else if c - e.first >= e.count { lo = mid + 1 } else { return true }
        }
        return false
    }

    /// Records one more cluster of the chain.
    mutating func add(_ c: UInt32, _ logical: UInt64) -> VolumeError {
        if count > 0 {
            let e = extents[count - 1]
            if c == e.first + e.count {
                if owns(c) { return .corrupt }
                extents[count - 1].count += 1
                return .ok
            }
        }
        if owns(c) { return .corrupt }
        guard count < extents.count else { return .fragmented }
        extents[count] = VolumeExtent(first: c, count: 1, logical: logical * perCluster)
        var i = count
        while i > 0 && extents[Int(sorted[i - 1])].first > c { sorted[i] = sorted[i - 1]; i -= 1 }
        sorted[i] = UInt32(count)
        count += 1
        return .ok
    }
}

extension VolumeDisk {
    /// Opens the container file `path` inside `volume`, which must be
    /// mounted read-only on a shared window. The window may itself be
    /// read-only; writes reach the shared device only inside the file.
    public static func container(in volume: VolumeFAT<VolumeDisk<D>>, path: UnsafeRawBufferPointer,
                                 memory: UnsafeMutableRawBufferPointer,
                                 options: VolumeFileDiskOptions = VolumeFileDiskOptions(writable: true),
                                 report: inout VolumeFileDiskReport) -> VolumeDisk? {
        guard case .shared(let w) = volume.core.pointee.dev.backing,
              let g = StorageGeometry(blockBytes: w.geometry.blockBytes, blocks: w.geometry.blocks,
                                      maxBlocks: w.geometry.maxBlocks, readOnly: w.device.pointee.geometry.readOnly,
                                      removable: w.geometry.removable) else {
            report = VolumeFileDiskReport(); report.error = .unsupported; return nil
        }
        guard let f = VolumeFileDisk<D>.open(volume, path, .shared(w.device), w.start, g, memory, options, &report) else { return nil }
        return VolumeDisk(f)
    }

    public static func container(in volume: VolumeFAT<VolumeDisk<D>>, path: StaticString,
                                 memory: UnsafeMutableRawBufferPointer,
                                 options: VolumeFileDiskOptions = VolumeFileDiskOptions(writable: true),
                                 report: inout VolumeFileDiskReport) -> VolumeDisk? {
        container(in: volume, path: Bytes.view(path), memory: memory, options: options, report: &report)
    }
}

extension VolumeFATCore {
    mutating func mapFile<E>(_ path: UnsafeRawBufferPointer, _ s: inout VolumeFileDisk<E>.State,
                             _ o: VolumeFileDiskOptions, _ rep: inout VolumeFileDiskReport, _ size: inout UInt64) -> VolumeError {
        err = .ok
        var near = InlineArray<32, UInt32>(repeating: 0), depth = 1
        near[0] = l.rootCluster
        var cur = rootNode, i = 0
        while true {
            let c = VolumePath.next(path, &i)
            if c.count == 0 { break }
            if !cur.isRoot && cur.isDirectory {
                guard depth < 32 else { return .nameTooLong }
                near[depth] = cur.cluster; depth += 1
            }
            cur = child(cur, c)
            guard ok else { return err }
        }
        guard !cur.isDirectory else { return .isDirectory }
        if o.writable && cur.attributes & 1 != 0 { return .denied }
        let file = cur
        size = UInt64(file.size)
        let need = clustersFor(size)
        guard need > 0 else { return .invalidArgument }

        rep.step = .chain
        var c = file.cluster, n: UInt32 = 0
        while true {
            rep.cluster = c
            guard l.valid(c), n < need else { return .corrupt }
            let e = s.add(c, UInt64(n))
            rep.extents = s.count
            guard e == .ok else { return e }
            n += 1; rep.clusters = n
            let v = entry(c)
            var k = 0
            while k < l.fats {
                if k != l.activeFAT && entry(c, copy: k) != v && ok { rep.step = .tables; return .inconsistent }
                k += 1
            }
            guard ok else { return err }
            if v >= l.endFloor { break }
            c = v
        }
        guard n == need else { return .corrupt }
        rep.cluster = 0
        guard o.scan != .none else { rep.step = .ready; return .ok }

        // Any other chain that runs into this one does so through a table
        // entry outside it, which one pass over the table finds. After
        // that, only the first cluster of each other file needs a look.
        rep.step = .scan
        let map = s
        var hit: UInt32 = 0
        let lo = s.extents[Int(s.sorted[0])].first, top = s.extents[Int(s.sorted[s.count - 1])]
        let hi = top.first + top.count
        let scanned = scanTable(compare: false, low: lo, high: hi) { at, v in
            if at >= 2 && map.owns(v) && (v == file.cluster || !map.owns(at)) { hit = at; return false }
            return true
        }
        if hit != 0 { rep.cluster = hit; return .crossLinked }
        guard scanned else { return err }
        if map.owns(l.rootCluster) { rep.cluster = l.rootCluster; return .crossLinked }

        let queue = s.queue
        var head = 0, pending = 0, visited = 0, complete = true
        var dirs = o.maxDirectories, slots = o.maxEntries
        while visited < depth || pending > 0 {
            let required = visited < depth
            let dir: UInt32
            if required { dir = near[visited]; visited += 1 } else {
                if dirs <= 0 || slots <= 0 { complete = false; break }
                dirs -= 1
                dir = queue[head]; head = (head + 1) % queue.count; pending -= 1
            }
            rep.directories += 1
            guard var w = walk(dir, to: 0) else { return err }
            var live = true
            while let f = nextEntry(&w, &live, names: false) {
                rep.entries += 1
                if !required { slots -= 1 }
                if f.cluster != 0 && f.at != file.at {
                    if map.owns(f.cluster) { rep.cluster = f.cluster; return .crossLinked }
                    if f.isDirectory && l.valid(f.cluster) && f.cluster != l.rootCluster {
                        var seen = false, k = 1
                        while k < depth { if near[k] == f.cluster { seen = true }; k += 1 }
                        if !seen {
                            if pending < queue.count { queue[(head + pending) % queue.count] = f.cluster; pending += 1 }
                            else { complete = false }
                        }
                    }
                }
                if !required && slots <= 0 { complete = false; break }
                live = advance(&w)
            }
            if !ok {
                // Damage elsewhere on the volume only limits the scan.
                if required || err != .corrupt { return err }
                err = .ok; complete = false
            }
        }
        rep.scanComplete = complete
        if !complete && o.scan == .complete { return .incomplete }
        rep.step = .ready
        return .ok
    }
}
