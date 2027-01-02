/// A read-only tree over a ustar archive. Directories that only appear
/// inside member paths are synthesized. Names are case-sensitive.
public struct VolumeArchive {
    struct Node {
        var name: Int32 = 0, nameLength: Int32 = 0
        var body: Int = 0, size: Int = 0
        var modified: UInt64 = 0
        var parent: Int32 = 0, child: Int32 = -1, lastChild: Int32 = -1, next: Int32 = -1
        var directory = true
    }

    public let bytes: UnsafeRawBufferPointer
    let nodes: UnsafeMutableBufferPointer<Node>
    public private(set) var count = 1
    public private(set) var total: UInt64 = 0

    /// Calls `body` for each member with its header offset, size, and kind.
    static func members(_ b: UnsafeRawBufferPointer, _ body: (Int, Int, Bool) -> Bool) {
        var o = 0
        while Bytes.fits(b.count, at: o, length: 512), b[o] != 0, let size = FirmwareArchive.header(b, o) {
            let t = b[o + 156]
            if t == 0 || t == 48 || t == 53 { if !body(o, size, t == 53) { return } }
            o += 512 + Bytes.alignUp(size, 512)
        }
    }

    /// Visits path components as (offset, length). False on an unusable path.
    @discardableResult
    static func components(_ b: UnsafeRawBufferPointer, _ o: Int, _ body: (Int, Int) -> Bool) -> Bool {
        // GNU headers reuse the prefix field.
        let posix = b[o + 262] == 0
        var part = posix ? 0 : 1
        while part < 2 {
            let f = part == 0 ? Bytes.text(b, o + 345, 155) : Bytes.text(b, o, 100)
            let base = o + (part == 0 ? 345 : 0)
            var i = 0
            while true {
                let c = VolumePath.next(f, &i)
                if c.count == 0 { break }
                if c.count == 1 && c[0] == 46 { continue }
                if c.count == 2 && c[0] == 46 && c[1] == 46 { return false }
                if !body(base + i - c.count, c.count) { return false }
            }
            part += 1
        }
        return true
    }

    /// Upper bound on the memory the index needs.
    public static func memoryBytes(for archive: FirmwareArchive) -> Int {
        var n = 1
        members(archive.bytes) { o, _, _ in components(archive.bytes, o) { _, _ in n += 1; return true }; return true }
        return n * MemoryLayout<Node>.stride + 32
    }

    /// Builds the index. Members with `..` in their path, and later
    /// duplicates of a name, are left out.
    public init?(_ archive: FirmwareArchive, memory: UnsafeMutableRawBufferPointer) {
        bytes = archive.bytes
        var carve = VolumeCarve(memory)
        let cap = min(1 << 24, carve.left / MemoryLayout<Node>.stride)
        nodes = carve.table(Node.self, cap)
        guard cap >= 1, !carve.failed, bytes.count < Int(Int32.max) else { return nil }
        nodes[0] = Node()
        var full = false, used = 1, sum: UInt64 = 0
        let b = bytes, t = nodes
        Self.members(b) { o, size, isDir in
            var depth = 0
            guard Self.components(b, o, { _, _ in depth += 1; return true }), depth > 0 else { return true }
            let mtime = UInt64(FirmwareArchive.octal(b, o + 136, 12) ?? 0)
            var at = 0, level = 0
            Self.components(b, o) { off, len in
                level += 1
                let leaf = level == depth, dir = !leaf || isDir
                let name = Bytes.part(b, off, len)
                var k = Int(t[at].child)
                while k >= 0 {
                    if Bytes.equal(Bytes.part(b, Int(t[k].name), Int(t[k].nameLength)), name) { break }
                    k = Int(t[k].next)
                }
                if k >= 0 {
                    guard dir && t[k].directory else { return false }
                    if leaf { t[k].modified = mtime }
                    at = k
                    return true
                }
                guard used < cap else { full = true; return false }
                var n = Node()
                n.name = Int32(off); n.nameLength = Int32(len); n.parent = Int32(at); n.directory = dir
                if leaf { n.modified = mtime }
                if !dir { n.body = o + 512; n.size = size; sum += UInt64(size) }
                t[used] = n
                if t[at].lastChild >= 0 { t[Int(t[at].lastChild)].next = Int32(used) } else { t[at].child = Int32(used) }
                t[at].lastChild = Int32(used)
                at = used; used += 1
                return true
            }
            return !full
        }
        guard !full else { return nil }
        count = used; total = sum
    }

    func name(_ i: Int) -> UnsafeRawBufferPointer { Bytes.part(bytes, Int(nodes[i].name), Int(nodes[i].nameLength)) }

    func child(_ dir: Int, _ n: UnsafeRawBufferPointer) -> VolumeResult<Int> {
        guard nodes[dir].directory else { return .failure(.notDirectory) }
        var k = Int(nodes[dir].child)
        while k >= 0 {
            if Bytes.equal(name(k), n) { return .success(k) }
            k = Int(nodes[k].next)
        }
        return .failure(.notFound)
    }

    func resolve(_ path: UnsafeRawBufferPointer) -> VolumeResult<Int> {
        var at = 0, i = 0
        while true {
            let c = VolumePath.next(path, &i)
            if c.count == 0 { return .success(at) }
            switch child(at, c) {
            case .success(let k): at = k
            case .failure(let e): return .failure(e)
            }
        }
    }

    func stat(_ i: Int) -> VolumeStat {
        var s = VolumeStat()
        let n = nodes[i]
        s.id = UInt64(i) + 1; s.kind = n.directory ? .directory : .file
        s.size = UInt64(n.size); s.created = n.modified; s.modified = n.modified
        return s
    }

    func contents(_ i: Int) -> UnsafeRawBufferPointer { Bytes.part(bytes, nodes[i].body, nodes[i].size) }

    /// Cookie 0 starts; otherwise it is the next node plus one, or `.max` at the end.
    func next(_ dir: Int, _ cookie: inout UInt64, _ out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> {
        guard nodes[dir].directory else { return .failure(.notDirectory) }
        if cookie == .max { return .success(nil) }
        let k: Int
        if cookie == 0 { k = Int(nodes[dir].child) } else {
            guard cookie <= UInt64(count), Int(nodes[Int(cookie) - 1].parent) == dir else { return .failure(.invalidArgument) }
            k = Int(cookie) - 1
        }
        if k < 0 { cookie = .max; return .success(nil) }
        let n = name(k)
        guard Bytes.copy(n, into: out) else { return .failure(.bufferTooSmall) }
        cookie = nodes[k].next < 0 ? .max : UInt64(nodes[k].next) + 1
        return .success(VolumeEntry(stat: stat(k), nameLength: n.count))
    }

    func read(_ i: Int, _ offset: UInt64, _ out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        guard !nodes[i].directory else { return .failure(.isDirectory) }
        let c = contents(i)
        guard offset < UInt64(c.count) else { return .success(0) }
        let n = min(out.count, c.count - Int(offset))
        _ = Bytes.move(Bytes.part(c, Int(offset), n), into: out)
        return .success(n)
    }

    public func stat(_ path: UnsafeRawBufferPointer) -> VolumeResult<VolumeStat> {
        switch resolve(path) {
        case .success(let i): return .success(stat(i))
        case .failure(let e): return .failure(e)
        }
    }

    /// The file's bytes in place.
    public func contents(_ path: UnsafeRawBufferPointer) -> VolumeResult<UnsafeRawBufferPointer> {
        switch resolve(path) {
        case .success(let i): return nodes[i].directory ? .failure(.isDirectory) : .success(contents(i))
        case .failure(let e): return .failure(e)
        }
    }

    public func next(in path: UnsafeRawBufferPointer, cookie: inout UInt64,
                     name out: UnsafeMutableRawBufferPointer) -> VolumeResult<VolumeEntry?> {
        switch resolve(path) {
        case .success(let i): return next(i, &cookie, out)
        case .failure(let e): return .failure(e)
        }
    }
}
