/// One mounted file system.
public enum VolumeBackend<D: StorageDriver> {
    case fat(VolumeFAT<D>)
    case archive(VolumeArchive)
}

public struct VolumeHandle: Equatable {
    public let raw: UInt64
    public init(raw: UInt64) { self.raw = raw }
}

public struct VolumeOpen: Equatable {
    public var bits: UInt8
    public init(_ bits: UInt8) { self.bits = bits }
    public static var read: VolumeOpen { VolumeOpen(1) }
    public static var write: VolumeOpen { VolumeOpen(2) }
    public static var readWrite: VolumeOpen { VolumeOpen(3) }
    public static var create: VolumeOpen { VolumeOpen(4) }
    /// With `create`, fail if the file exists.
    public static var exclusive: VolumeOpen { VolumeOpen(8) }
    public static var truncate: VolumeOpen { VolumeOpen(16) }
    public static var append: VolumeOpen { VolumeOpen(32) }
    public static func | (a: VolumeOpen, b: VolumeOpen) -> VolumeOpen { VolumeOpen(a.bits | b.bits) }
    func has(_ o: VolumeOpen) -> Bool { bits & o.bits != 0 }
}

public enum VolumeWhence: UInt8 { case start, current, end }

/// Position in a listing. Start with a fresh value.
public struct VolumeCursor {
    var fat = VolumeFATCursor()
    var cookie: UInt64 = 0
    var done = false
    public init() {}
    /// An opaque position that can be stored and resumed later.
    public var position: UInt64 { done ? .max : max(cookie, fat.cookie) }
    public init(position: UInt64) {
        if position == .max { done = true } else { cookie = position; fat = VolumeFATCursor(cookie: position) }
    }
}

struct VolumeNode {
    var mount = -1          // -1 is the namespace root
    var fat = VolumeFATNode()
    var index = 0
    var directory = true
}

struct VolumeMount<D: StorageDriver> {
    var backend: VolumeBackend<D>?
    var name = HardwareName()
    var writable = false
    var serial: UInt32 = 0
}

struct VolumeOpenFile {
    var node = VolumeNode()
    var offset: UInt64 = 0
    var cursor = VolumeCursor()
    var mode = VolumeOpen(0)
    var generation: UInt64 = 1
    var open = false
}

/// Several volumes mounted at top-level names such as `/usb` and `/data`.
/// Copies share one state. Relative paths start at `/`.
public struct VolumeNamespace<D: StorageDriver> {
    let core: UnsafeMutablePointer<VolumeNamespaceCore<D>>

    /// Memory for the tables. Extra memory can hold archive indexes.
    public static func memoryBytes(mounts: Int = 8, handles: Int = 16) -> Int {
        12288 + mounts * (MemoryLayout<VolumeMount<D>>.stride + 16) + handles * (MemoryLayout<VolumeOpenFile>.stride + 16)
    }

    public init?(memory: UnsafeMutableRawBufferPointer, mounts: Int = 8, handles: Int = 16) {
        guard mounts > 0, mounts <= 64, handles > 0, handles <= 4096 else { return nil }
        var carve = VolumeCarve(memory)
        let home = carve.table(VolumeNamespaceCore<D>.self, 1)
        let m = carve.table(VolumeMount<D>.self, mounts), h = carve.table(VolumeOpenFile.self, handles)
        let a = carve.bytes(VolumeLimits.pathBytes), b = carve.bytes(VolumeLimits.pathBytes)
        let c = carve.bytes(VolumeLimits.pathBytes), d = carve.bytes(VolumeLimits.pathBytes), n = carve.bytes(VolumeLimits.nameBytes)
        let io = carve.bytes(4096)
        guard !carve.failed, let p = home.baseAddress else { return nil }
        var i = 0
        while i < mounts { (m.baseAddress! + i).initialize(to: VolumeMount()); i += 1 }
        i = 0
        while i < handles { (h.baseAddress! + i).initialize(to: VolumeOpenFile()); i += 1 }
        p.initialize(to: VolumeNamespaceCore(mounts: m, files: h, pathA: a, pathB: b, pathC: c, pathD: d, nameBuffer: n, io: io, spare: carve))
        core = p
    }

    // MARK: Mounts

    /// Mounts at `/name`. The mount is writable only if asked and the
    /// volume allows it.
    public func mount(_ name: UnsafeRawBufferPointer, _ backend: VolumeBackend<D>, writable: Bool = false) -> VolumeError {
        core.pointee.mount(name, backend, writable)
    }
    public func mount(_ name: StaticString, _ v: VolumeFAT<D>, writable: Bool = false) -> VolumeError {
        mount(Bytes.view(name), .fat(v), writable: writable)
    }
    public func mount(_ name: StaticString, _ v: VolumeArchive) -> VolumeError { mount(Bytes.view(name), .archive(v)) }

    /// Mounts the FAT volume on `device`, opening it with `memory`.
    @discardableResult
    public func mount(_ name: StaticString, device: D, memory: UnsafeMutableRawBufferPointer,
                      options: VolumeFATOptions = VolumeFATOptions()) -> VolumeError {
        switch VolumeFAT.mount(device, memory: memory, options: options) {
        case .success(let v): return mount(Bytes.view(name), .fat(v), writable: options.writable)
        case .failure(let e): return e
        }
    }

    /// Mounts an archive, indexing it in the namespace's spare memory.
    public func mount(_ name: StaticString, archive: FirmwareArchive) -> VolumeError {
        let need = VolumeArchive.memoryBytes(for: archive)
        guard core.pointee.spare.left >= need else { return .noMemory }
        var spare = core.pointee.spare
        guard let v = VolumeArchive(archive, memory: spare.bytes(need)) else { return .corrupt }
        let e = mount(Bytes.view(name), .archive(v))
        if e == .ok { core.pointee.spare = spare }
        return e
    }

    /// Syncs and detaches. Fails with `.busy` while handles are open
    /// unless `force`, which invalidates them.
    public func unmount(_ name: UnsafeRawBufferPointer, force: Bool = false) -> VolumeError { core.pointee.unmount(name, force) }
    public func unmount(_ name: StaticString, force: Bool = false) -> VolumeError { unmount(Bytes.view(name), force: force) }

    public func backend(_ name: UnsafeRawBufferPointer) -> VolumeBackend<D>? {
        let i = core.pointee.find(name)
        return i < 0 ? nil : core.pointee.mounts[i].backend
    }

    public func sync() -> VolumeError { core.pointee.syncAll() }

    /// Sets the timestamp for later changes on every FAT volume.
    public func setTime(_ t: UInt64?) { core.pointee.setTime(t) }

    // MARK: Paths

    public func stat(_ path: UnsafeRawBufferPointer) -> VolumeResult<VolumeStat> { core.pointee.stat(path) }
    public func stat(_ path: StaticString) -> VolumeResult<VolumeStat> { stat(Bytes.view(path)) }

    /// Next entry of a directory, or nil at the end.
    public func next(in path: UnsafeRawBufferPointer, _ cursor: inout VolumeCursor,
                     name out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> {
        core.pointee.list(path, &cursor, out)
    }

    /// Calls `body` for each entry until it returns false. `body` must not
    /// start another listing.
    @discardableResult
    public func list(_ path: UnsafeRawBufferPointer, _ body: (UnsafeRawBufferPointer, VolumeStat) -> Bool) -> VolumeError {
        let r = core.pointee.open(path, .read, anyKind: true)
        guard case .success(let h) = r else { return r.status }
        defer { _ = core.pointee.close(h) }
        let buf = core.pointee.nameBuffer
        while true {
            switch core.pointee.list(h, buf) {
            case .failure(let e): return e
            case .success(nil): return .ok
            case .success(let e?): if !body(Bytes.frozen(buf, e.nameLength), e.stat) { return .ok }
            }
        }
    }
    @discardableResult
    public func list(_ path: StaticString, _ body: (UnsafeRawBufferPointer, VolumeStat) -> Bool) -> VolumeError {
        list(Bytes.view(path), body)
    }

    public func mkdir(_ path: UnsafeRawBufferPointer) -> VolumeError { core.pointee.mkdir(path) }
    public func mkdir(_ path: StaticString) -> VolumeError { mkdir(Bytes.view(path)) }
    /// Removes a file or an empty directory.
    public func remove(_ path: UnsafeRawBufferPointer) -> VolumeError { core.pointee.remove(path) }
    public func remove(_ path: StaticString) -> VolumeError { remove(Bytes.view(path)) }
    public func rename(_ from: UnsafeRawBufferPointer, to: UnsafeRawBufferPointer) -> VolumeError { core.pointee.rename(from, to) }
    public func rename(_ from: StaticString, to: StaticString) -> VolumeError { rename(Bytes.view(from), to: Bytes.view(to)) }
    public func truncate(_ path: UnsafeRawBufferPointer, to size: UInt64) -> VolumeError { core.pointee.truncate(path, size) }
    public func truncate(_ path: StaticString, to size: UInt64) -> VolumeError { truncate(Bytes.view(path), to: size) }
    public func space(_ path: UnsafeRawBufferPointer) -> VolumeResult<VolumeSpace> { core.pointee.space(path) }
    public func space(_ path: StaticString) -> VolumeResult<VolumeSpace> { space(Bytes.view(path)) }

    // MARK: Handles

    /// Directories open for reading too; list them with `next(_:)`.
    public func open(_ path: UnsafeRawBufferPointer, _ mode: VolumeOpen = .read) -> VolumeResult<VolumeHandle> {
        core.pointee.open(path, mode, anyKind: true)
    }
    public func open(_ path: StaticString, _ mode: VolumeOpen = .read) -> VolumeResult<VolumeHandle> { open(Bytes.view(path), mode) }
    public func close(_ h: VolumeHandle) -> VolumeError { core.pointee.close(h) }
    public func read(_ h: VolumeHandle, into out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> { core.pointee.read(h, nil, out) }
    public func read(_ h: VolumeHandle, at offset: UInt64, into out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        core.pointee.read(h, offset, out)
    }
    public func write(_ h: VolumeHandle, from data: UnsafeRawBufferPointer) -> VolumeResult<Int> { core.pointee.write(h, nil, data) }
    public func write(_ h: VolumeHandle, at offset: UInt64, from data: UnsafeRawBufferPointer) -> VolumeResult<Int> {
        core.pointee.write(h, offset, data)
    }
    @discardableResult
    public func seek(_ h: VolumeHandle, _ offset: Int64, from whence: VolumeWhence = .start) -> VolumeResult<UInt64> {
        core.pointee.seek(h, offset, whence)
    }
    public func truncate(_ h: VolumeHandle, to size: UInt64) -> VolumeError { core.pointee.truncate(h, size) }
    public func stat(_ h: VolumeHandle) -> VolumeResult<VolumeStat> { core.pointee.stat(h) }
    public func next(_ h: VolumeHandle, name out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> { core.pointee.list(h, out) }
    public func sync(_ h: VolumeHandle) -> VolumeError { core.pointee.sync(h) }

    // MARK: Whole files

    /// Reads a whole file. `.bufferTooSmall` when it does not fit.
    public func readFile(_ path: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        core.pointee.readFile(path, out)
    }
    public func readFile(_ path: StaticString, into out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        readFile(Bytes.view(path), into: out)
    }
    /// Creates or replaces a file's contents.
    public func writeFile(_ path: UnsafeRawBufferPointer, _ data: UnsafeRawBufferPointer) -> VolumeError {
        core.pointee.writeFile(path, data, append: false)
    }
    public func writeFile(_ path: StaticString, _ data: UnsafeRawBufferPointer) -> VolumeError { writeFile(Bytes.view(path), data) }
    public func appendFile(_ path: UnsafeRawBufferPointer, _ data: UnsafeRawBufferPointer) -> VolumeError {
        core.pointee.writeFile(path, data, append: true)
    }
    public func appendFile(_ path: StaticString, _ data: UnsafeRawBufferPointer) -> VolumeError { appendFile(Bytes.view(path), data) }
}

struct VolumeNamespaceCore<D: StorageDriver> {
    let mounts: UnsafeMutableBufferPointer<VolumeMount<D>>
    let files: UnsafeMutableBufferPointer<VolumeOpenFile>
    let pathA, pathB, pathC, pathD, nameBuffer, io: UnsafeMutableRawBufferPointer
    var spare: VolumeCarve
    var serial: UInt32 = 0

    // MARK: Mounts

    func find(_ name: UnsafeRawBufferPointer) -> Int {
        var n = name
        if n.count > 0 && n[0] == 47 { n = Bytes.rest(n, from: 1) }
        var i = 0
        while i < mounts.count {
            if mounts[i].backend != nil && mounts[i].name.matches(n) { return i }
            i += 1
        }
        return -1
    }

    mutating func mount(_ name: UnsafeRawBufferPointer, _ b: VolumeBackend<D>, _ writable: Bool) -> VolumeError {
        var n = name
        if n.count > 0 && n[0] == 47 { n = Bytes.rest(n, from: 1) }
        guard n.count > 0, let hn = HardwareName(n), !Bytes.equal(n, "."), !Bytes.equal(n, "..") else { return .invalidName }
        var i = 0
        while i < n.count { if n[i] == 47 { return .invalidName }; i += 1 }
        guard find(n) < 0 else { return .exists }
        var rw = false
        if case .fat(let v) = b {
            if writable && !v.isWritable { return .readOnly }
            rw = writable
            i = 0
            while i < mounts.count {
                if case .fat(let o)? = mounts[i].backend, o.core == v.core { return .busy }
                i += 1
            }
        } else if writable { return .readOnly }
        i = 0
        while i < mounts.count && mounts[i].backend != nil { i += 1 }
        guard i < mounts.count else { return .noSpace }
        serial &+= 1
        if serial == 0 { serial = 1 }
        mounts[i] = VolumeMount(backend: b, name: hn, writable: rw, serial: serial)
        return .ok
    }

    func isOpen(_ m: Int, _ id: UInt64?) -> Bool {
        var i = 0
        while i < files.count {
            if files[i].open && files[i].node.mount == m && (id == nil || files[i].node.fat.id == id) { return true }
            i += 1
        }
        return false
    }

    mutating func release(_ i: Int) {
        files[i].open = false
        files[i].generation = (files[i].generation + 1) & 0xffff_ffff_ffff
        if files[i].generation == 0 { files[i].generation = 1 }
    }

    mutating func unmount(_ name: UnsafeRawBufferPointer, _ force: Bool) -> VolumeError {
        let m = find(name)
        guard m >= 0 else { return .notMounted }
        if isOpen(m, nil) {
            guard force else { return .busy }
            var i = 0
            while i < files.count { if files[i].open && files[i].node.mount == m { release(i) }; i += 1 }
        }
        let e = syncMount(m)
        if e != .ok && !force { return e }
        mounts[m] = VolumeMount()
        return e
    }

    func syncMount(_ m: Int) -> VolumeError {
        if mounts[m].writable, case .fat(let v)? = mounts[m].backend { return v.sync() }
        return .ok
    }

    func syncAll() -> VolumeError {
        var r = VolumeError.ok, i = 0
        while i < mounts.count { let e = syncMount(i); if r == .ok { r = e }; i += 1 }
        return r
    }

    func setTime(_ t: UInt64?) {
        var i = 0
        while i < mounts.count { if case .fat(let v)? = mounts[i].backend { v.setTime(t) }; i += 1 }
    }

    // MARK: Resolution

    func canonical(_ path: UnsafeRawBufferPointer, _ buf: UnsafeMutableRawBufferPointer) -> VolumeResult<UnsafeRawBufferPointer> {
        switch VolumePath.normalize(path, into: buf) {
        case .success(let n): return .success(Bytes.frozen(buf, n))
        case .failure(let e): return .failure(e)
        }
    }

    func top(_ m: Int) -> VolumeNode {
        var n = VolumeNode()
        n.mount = m
        if case .fat(let v)? = mounts[m].backend { n.fat = v.root }
        return n
    }

    /// Resolves a canonical path.
    func walk(_ p: UnsafeRawBufferPointer) -> VolumeResult<VolumeNode> {
        var i = 0
        let first = VolumePath.next(p, &i)
        if first.count == 0 { return .success(VolumeNode()) }
        let m = find(first)
        guard m >= 0, let b = mounts[m].backend else { return .failure(.notFound) }
        var n = top(m)
        let rest = Bytes.rest(p, from: i)
        switch b {
        case .fat(let v):
            switch v.lookup(rest) {
            case .success(let f): n.fat = f; n.directory = f.isDirectory
            case .failure(let e): return .failure(e)
            }
        case .archive(let a):
            switch a.resolve(rest) {
            case .success(let k): n.index = k; n.directory = a.nodes[k].directory
            case .failure(let e): return .failure(e)
            }
        }
        return .success(n)
    }

    func resolve(_ path: UnsafeRawBufferPointer) -> VolumeResult<VolumeNode> {
        switch canonical(path, pathA) {
        case .success(let p): return walk(p)
        case .failure(let e): return .failure(e)
        }
    }

    struct Target {
        var volume: VolumeFAT<D>
        var mount: Int
        var dir: VolumeFATNode
        var leaf: UnsafeRawBufferPointer
    }

    /// The parent directory and final name of a path about to change.
    func target(_ path: UnsafeRawBufferPointer, _ buf: UnsafeMutableRawBufferPointer) -> VolumeResult<Target> {
        let p: UnsafeRawBufferPointer
        switch canonical(path, buf) {
        case .success(let c): p = c
        case .failure(let e): return .failure(e)
        }
        var i = 0
        let first = VolumePath.next(p, &i)
        if first.count == 0 { return .failure(.denied) }
        let m = find(first)
        guard m >= 0 else { return .failure(.notFound) }
        guard mounts[m].writable, case .fat(let v)? = mounts[m].backend else { return .failure(.readOnly) }
        let cut = VolumePath.leaf(p)
        guard cut > 1 else { return .failure(.denied) }
        switch v.lookup(Bytes.part(p, i, cut - i)) {
        case .failure(let e): return .failure(e)
        case .success(let d):
            guard d.isDirectory else { return .failure(.notDirectory) }
            return .success(Target(volume: v, mount: m, dir: d, leaf: Bytes.rest(p, from: cut)))
        }
    }

    // MARK: Metadata

    func describe(_ n: inout VolumeNode) -> VolumeResult<VolumeStat> {
        guard n.mount >= 0, let b = mounts[n.mount].backend else { return .success(VolumeStat()) }
        var s: VolumeStat
        switch b {
        case .fat(let v):
            switch v.stat(&n.fat) {
            case .success(let x): s = x
            case .failure(let e): return .failure(e)
            }
        case .archive(let a): s = a.stat(n.index)
        }
        s.mount = mounts[n.mount].serial
        if !mounts[n.mount].writable { s.writable = false }
        return .success(s)
    }

    func stat(_ path: UnsafeRawBufferPointer) -> VolumeResult<VolumeStat> {
        switch resolve(path) {
        case .success(var n): return describe(&n)
        case .failure(let e): return .failure(e)
        }
    }

    func entry(_ n: VolumeNode, _ c: inout VolumeCursor, _ out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> {
        guard n.directory else { return .failure(.notDirectory) }
        if c.done { return .success(nil) }
        var r: VolumeResult<VolumeEntry?>
        if n.mount < 0 {
            var i = Int(min(c.cookie, UInt64(mounts.count)))
            while i < mounts.count && mounts[i].backend == nil { i += 1 }
            guard i < mounts.count else { c.done = true; return .success(nil) }
            let name = mounts[i].name, len = Int(name.count)
            guard len <= out.count else { return .failure(.bufferTooSmall) }
            var k = 0
            while k < len { out[k] = name.byte(at: k); k += 1 }
            var t = top(i)
            c.cookie = UInt64(i + 1)
            return .success(VolumeEntry(stat: describe(&t).value ?? VolumeStat(), nameLength: len))
        }
        guard let b = mounts[n.mount].backend else { return .failure(.notMounted) }
        switch b {
        case .fat(let v): r = v.next(in: n.fat, &c.fat, name: out)
        case .archive(let a): r = a.next(n.index, &c.cookie, out)
        }
        switch r {
        case .success(nil): c.done = true
        case .success(var e?):
            e.stat.mount = mounts[n.mount].serial
            if !mounts[n.mount].writable { e.stat.writable = false }
            r = .success(e)
        case .failure: break
        }
        return r
    }

    func list(_ path: UnsafeRawBufferPointer, _ c: inout VolumeCursor, _ out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> {
        switch resolve(path) {
        case .success(let n): return entry(n, &c, out)
        case .failure(let e): return .failure(e)
        }
    }

    func space(_ path: UnsafeRawBufferPointer) -> VolumeResult<VolumeSpace> {
        let n: VolumeNode
        switch resolve(path) {
        case .success(let x): n = x
        case .failure(let e): return .failure(e)
        }
        guard n.mount >= 0, let b = mounts[n.mount].backend else { return .failure(.invalidArgument) }
        switch b {
        case .fat(let v):
            switch v.space() {
            case .success(var s): s.writable = s.writable && mounts[n.mount].writable; return .success(s)
            case .failure(let e): return .failure(e)
            }
        case .archive(let a):
            var s = VolumeSpace(); s.total = a.total; s.unit = 512
            return .success(s)
        }
    }

    // MARK: Changes

    func mkdir(_ path: UnsafeRawBufferPointer) -> VolumeError {
        switch target(path, pathA) {
        case .success(let t): return t.volume.create(t.leaf, in: t.dir, directory: true).status
        case .failure(let e): return e
        }
    }

    func remove(_ path: UnsafeRawBufferPointer) -> VolumeError {
        switch target(path, pathA) {
        case .failure(let e): return e
        case .success(let t):
            switch t.volume.lookup(t.leaf, in: t.dir) {
            case .failure(let e): return e
            case .success(let f):
                if isOpen(t.mount, f.id) { return .busy }
                return t.volume.remove(t.leaf, in: t.dir)
            }
        }
    }

    func rename(_ from: UnsafeRawBufferPointer, _ to: UnsafeRawBufferPointer) -> VolumeError {
        let a: Target, b: Target
        switch target(from, pathA) { case .success(let t): a = t; case .failure(let e): return e }
        switch target(to, pathB) {
        case .success(let t): b = t
        case .failure(let e):
            if e == .readOnly, let other = otherMount(to), other != a.mount { return .crossDevice }
            return e
        }
        guard a.mount == b.mount else { return .crossDevice }
        let src: VolumeFATNode
        switch a.volume.lookup(a.leaf, in: a.dir) { case .success(let f): src = f; case .failure(let e): return e }
        if let dst = b.volume.lookup(b.leaf, in: b.dir).value, dst.id != src.id, isOpen(b.mount, dst.id) { return .busy }
        let e = a.volume.rename(a.leaf, in: a.dir, to: b.leaf, in: b.dir)
        guard e == .ok, isOpen(a.mount, src.id), let moved = b.volume.lookup(b.leaf, in: b.dir).value else { return e }
        var i = 0
        while i < files.count {
            if files[i].open && files[i].node.mount == a.mount && files[i].node.fat.id == src.id { files[i].node.fat = moved }
            i += 1
        }
        return .ok
    }

    func otherMount(_ path: UnsafeRawBufferPointer) -> Int? {
        guard let p = canonical(path, pathB).value else { return nil }
        var i = 0
        let m = find(VolumePath.next(p, &i))
        return m < 0 ? nil : m
    }

    mutating func truncate(_ path: UnsafeRawBufferPointer, _ size: UInt64) -> VolumeError {
        switch open(path, .write, anyKind: false) {
        case .failure(let e): return e
        case .success(let h):
            let e = truncate(h, size)
            _ = close(h)
            return e
        }
    }

    // MARK: Handles

    func slot(_ h: VolumeHandle) -> Int? {
        let i = Int(h.raw & 0xffff) - 1
        guard i >= 0, i < files.count, files[i].open, files[i].generation == h.raw >> 16 else { return nil }
        return i
    }

    func open(_ path: UnsafeRawBufferPointer, _ mode: VolumeOpen, anyKind: Bool) -> VolumeResult<VolumeHandle> {
        let writes = mode.has(.write)
        guard mode.bits & ~63 == 0, mode.bits & 3 != 0, writes || mode.bits & 60 == 0 else { return .failure(.invalidArgument) }
        var i = 0
        while i < files.count && files[i].open { i += 1 }
        guard i < files.count else { return .failure(.tooManyHandles) }
        let p: UnsafeRawBufferPointer
        switch canonical(path, pathA) { case .success(let c): p = c; case .failure(let e): return .failure(e) }
        var n: VolumeNode
        var fresh = false
        switch walk(p) {
        case .success(let x):
            n = x
            if mode.has(.create) && mode.has(.exclusive) { return .failure(.exists) }
        case .failure(let e):
            guard e == .notFound, mode.has(.create) else { return .failure(e) }
            switch target(p, pathB) {
            case .failure(let e): return .failure(e)
            case .success(let t):
                switch t.volume.create(t.leaf, in: t.dir) {
                case .failure(let e): return .failure(e)
                case .success(let f): n = VolumeNode(mount: t.mount, fat: f, index: 0, directory: false); fresh = true
                }
            }
        }
        if n.directory && (writes || !anyKind) { return .failure(.isDirectory) }
        if writes {
            guard mounts[n.mount].writable, case .fat(let v)? = mounts[n.mount].backend else { return .failure(.readOnly) }
            if n.fat.attributes & 1 != 0 { return .failure(.denied) }
            if mode.has(.truncate) && !fresh {
                let e = v.truncate(&n.fat, to: 0)
                if e != .ok { return .failure(e) }
            }
        }
        var f = VolumeOpenFile()
        f.generation = files[i].generation; f.node = n; f.mode = mode; f.open = true
        files[i] = f
        return .success(VolumeHandle(raw: f.generation << 16 | UInt64(i + 1)))
    }

    mutating func close(_ h: VolumeHandle) -> VolumeError {
        guard let i = slot(h) else { return .badHandle }
        release(i)
        return .ok
    }

    func read(_ h: VolumeHandle, _ at: UInt64?, _ out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        guard let i = slot(h) else { return .failure(.badHandle) }
        guard files[i].mode.has(.read) else { return .failure(.denied) }
        guard !files[i].node.directory else { return .failure(.isDirectory) }
        let off = at ?? files[i].offset
        let r: VolumeResult<Int>
        switch mounts[files[i].node.mount].backend {
        case .fat(let v)?: r = v.read(&files[i].node.fat, at: off, into: out)
        case .archive(let a)?: r = a.read(files[i].node.index, off, out)
        case nil: return .failure(.notMounted)
        }
        if at == nil, let n = r.value { files[i].offset = off + UInt64(n) }
        return r
    }

    func write(_ h: VolumeHandle, _ at: UInt64?, _ data: UnsafeRawBufferPointer) -> VolumeResult<Int> {
        guard let i = slot(h) else { return .failure(.badHandle) }
        guard files[i].mode.has(.write), case .fat(let v)? = mounts[files[i].node.mount].backend else { return .failure(.denied) }
        var off = at ?? files[i].offset
        if at == nil && files[i].mode.has(.append) {
            switch v.stat(&files[i].node.fat) {
            case .success(let s): off = s.size
            case .failure(let e): return .failure(e)
            }
        }
        let r = v.write(&files[i].node.fat, at: off, from: data)
        if at == nil, let n = r.value { files[i].offset = off + UInt64(n) }
        return r
    }

    func seek(_ h: VolumeHandle, _ delta: Int64, _ whence: VolumeWhence) -> VolumeResult<UInt64> {
        guard let i = slot(h) else { return .failure(.badHandle) }
        guard !files[i].node.directory else { return .failure(.isDirectory) }
        var base: UInt64 = 0
        switch whence {
        case .start: break
        case .current: base = files[i].offset
        case .end:
            switch describe(&files[i].node) {
            case .success(let s): base = s.size
            case .failure(let e): return .failure(e)
            }
        }
        let (r, over) = Int64(base).addingReportingOverflow(delta)
        guard !over, r >= 0, r <= 1 << 48 else { return .failure(.invalidOffset) }
        files[i].offset = UInt64(r)
        return .success(UInt64(r))
    }

    func truncate(_ h: VolumeHandle, _ size: UInt64) -> VolumeError {
        guard let i = slot(h) else { return .badHandle }
        guard files[i].mode.has(.write), case .fat(let v)? = mounts[files[i].node.mount].backend else { return .denied }
        return v.truncate(&files[i].node.fat, to: size)
    }

    func stat(_ h: VolumeHandle) -> VolumeResult<VolumeStat> {
        guard let i = slot(h) else { return .failure(.badHandle) }
        return describe(&files[i].node)
    }

    func list(_ h: VolumeHandle, _ out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> {
        guard let i = slot(h) else { return .failure(.badHandle) }
        return entry(files[i].node, &files[i].cursor, out)
    }

    func sync(_ h: VolumeHandle) -> VolumeError {
        guard let i = slot(h) else { return .badHandle }
        let m = files[i].node.mount
        return m < 0 ? .ok : syncMount(m)
    }

    // MARK: Whole files

    mutating func readFile(_ path: UnsafeRawBufferPointer, _ out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        switch open(path, .read, anyKind: false) {
        case .failure(let e): return .failure(e)
        case .success(let h):
            defer { _ = close(h) }
            switch stat(h) {
            case .failure(let e): return .failure(e)
            case .success(let s):
                guard s.size <= UInt64(out.count) else { return .failure(.bufferTooSmall) }
                return read(h, 0, Bytes.part(out, 0, Int(s.size)))
            }
        }
    }

    mutating func writeFile(_ path: UnsafeRawBufferPointer, _ data: UnsafeRawBufferPointer, append: Bool) -> VolumeError {
        let existed = resolve(path).status != .notFound
        switch open(path, .write | .create | (append ? .append : VolumeOpen(0)), anyKind: false) {
        case .failure(let e): return e
        case .success(let h):
            // Overwriting before trimming means a lack of space leaves the old file alone.
            var e = write(h, nil, data).status
            if e == .ok && !append { e = truncate(h, UInt64(data.count)) }
            _ = close(h)
            if e != .ok && !existed { _ = remove(path) }
            return e
        }
    }
}
