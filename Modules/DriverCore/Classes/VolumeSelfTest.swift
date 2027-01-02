public struct VolumeSelfTestResult {
    public enum Step: UInt8 {
        case space, mkdir, create, write, read, stat, truncate, rename, list, sync, remove, reclaim, passed
        public var label: StaticString {
            switch self {
            case .space: return "space"
            case .mkdir: return "mkdir"
            case .create: return "create"
            case .write: return "write"
            case .read: return "read"
            case .stat: return "stat"
            case .truncate: return "truncate"
            case .rename: return "rename"
            case .list: return "list"
            case .sync: return "sync"
            case .remove: return "remove"
            case .reclaim: return "reclaim"
            case .passed: return "passed"
            }
        }
    }
    /// The step that failed, or `.passed`.
    public var step = Step.space
    /// `.corrupt` means the data or listing read back was wrong.
    public var error = VolumeError.ok
    public var bytes = 0
    public var passed: Bool { step == .passed }

    public func describe(_ w: inout TextWriter) {
        w.text("selftest"); w.kv("step", step.label); w.kv("status", error.label); w.kv("bytes", bytes)
    }
}

public enum VolumeSelfTest {
    static func pattern(_ i: Int) -> UInt8 {
        let x = UInt32(truncatingIfNeeded: i) &* 2_654_435_761
        return UInt8(truncatingIfNeeded: x >> 13 ^ x >> 24)
    }

    /// Exercises a writable directory inside a new subdirectory, which is
    /// removed afterwards. Existing files are never touched.
    public static func run<D: StorageDriver>(_ ns: VolumeNamespace<D>, in directory: UnsafeRawBufferPointer) -> VolumeSelfTestResult {
        var r = VolumeSelfTestResult()
        r.error = steps(ns, directory, &r)
        return r
    }

    public static func run<D: StorageDriver>(_ ns: VolumeNamespace<D>, in directory: StaticString) -> VolumeSelfTestResult {
        run(ns, in: Bytes.view(directory))
    }

    static func steps<D>(_ ns: VolumeNamespace<D>, _ directory: UnsafeRawBufferPointer,
                         _ r: inout VolumeSelfTestResult) -> VolumeError {
        let before: VolumeSpace
        switch ns.space(directory) { case .success(let s): before = s; case .failure(let e): return e }
        guard before.writable else { return .readOnly }
        // Several clusters, in pieces that straddle their boundaries.
        let total = min(max(Int(before.unit) * 5, 20000), 400_000) + 123
        guard before.free >= UInt64(total) + UInt64(before.unit) * 4 else { return .noSpace }

        let names = ns.core.pointee.pathC, spare = ns.core.pointee.pathD, buf = ns.core.pointee.io
        let base: Int
        switch VolumePath.normalize(directory, into: names) {
        case .success(let n): base = n == 1 ? 0 : n
        case .failure(let e): return e
        }
        guard base < 960 else { return .nameTooLong }
        let dirName = Bytes.view("/vfstest0")
        Bytes.copy(dirName, into: names, at: base)
        let dirLength = base + dirName.count
        let dir = Bytes.frozen(names, dirLength)
        func at(_ leaf: StaticString) -> UnsafeRawBufferPointer {
            let l = Bytes.view(leaf)
            names[dirLength] = 47
            Bytes.copy(l, into: names, at: dirLength + 1)
            return Bytes.frozen(names, dirLength + 1 + l.count)
        }

        let held = occupied(ns, directory)
        r.step = .mkdir
        var e = VolumeError.exists, k: UInt8 = 0
        while e == .exists && k < 10 { names[dirLength - 1] = 48 + k; e = ns.mkdir(dir); k += 1 }
        guard e == .ok else { return e }

        let first: StaticString = "Pattern one.bin", second: StaticString = "renamed pattern.bin"
        e = body(ns, at(first), buf, total, &r)
        if e == .ok {
            r.step = .rename
            let f = at(first)
            Bytes.copy(f, into: spare)
            let src = Bytes.frozen(spare, f.count)
            e = ns.rename(src, to: at(second))
            if e == .ok && ns.stat(src).status != .notFound { e = .corrupt }
        }
        if e == .ok {
            r.step = .list
            var seen = 0, good = false
            let size = UInt64(total - 100)
            e = ns.list(dir) { n, s in
                seen += 1
                good = Bytes.equal(n, second) && s.size == size && !s.isDirectory
                return true
            }
            if e == .ok && (seen != 1 || !good) { e = .corrupt }
        }
        if e == .ok { r.step = .sync; e = ns.sync() }
        if e == .ok { r.step = .read; e = verify(ns, at(second), buf, total - 100) }
        if e != .ok {
            _ = ns.remove(at(first)); _ = ns.remove(at(second)); _ = ns.remove(dir); _ = ns.sync()
            return e
        }
        r.step = .remove
        guard ns.remove(dir) == .notEmpty else { return .corrupt }
        e = ns.remove(at(second))
        if e == .ok { e = ns.remove(dir) }
        if e == .ok { e = ns.sync() }
        guard e == .ok else { return e }
        r.step = .reclaim
        switch ns.space(directory) {
        case .failure(let e): return e
        case .success(let s):
            // The parent directory keeps any cluster it gained.
            let grown = occupied(ns, directory) &- held
            guard s.free &+ grown &* UInt64(s.unit) == before.free else { return .corrupt }
        }
        r.step = .passed
        return .ok
    }

    /// Clusters the directory itself occupies.
    static func occupied<D>(_ ns: VolumeNamespace<D>, _ directory: UnsafeRawBufferPointer) -> UInt64 {
        let core = ns.core
        guard let n = core.pointee.resolve(directory).value, n.mount >= 0,
              case .fat(let v)? = core.pointee.mounts[n.mount].backend else { return 0 }
        v.core.pointee.begin()
        return UInt64(v.core.pointee.chainLength(n.fat.cluster, limit: 65536))
    }

    static func body<D>(_ ns: VolumeNamespace<D>, _ file: UnsafeRawBufferPointer, _ buf: UnsafeMutableRawBufferPointer,
                        _ total: Int, _ r: inout VolumeSelfTestResult) -> VolumeError {
        r.step = .create
        let h: VolumeHandle
        switch ns.open(file, .readWrite | .create | .exclusive) {
        case .success(let x): h = x
        case .failure(let e): return e
        }
        defer { _ = ns.close(h) }
        r.step = .write
        var o = 0
        while o < total {
            let n = min(3000, total - o)
            var i = 0
            while i < n { buf[i] = pattern(o + i); i += 1 }
            let w = ns.write(h, from: Bytes.frozen(buf, n))
            guard w.status == .ok else { return w.status }
            o += n; r.bytes = o
        }
        r.step = .read
        let e = verify(ns, file, buf, total)
        guard e == .ok else { return e }
        r.step = .stat
        switch ns.stat(file) {
        case .failure(let e): return e
        case .success(let s): guard s.size == UInt64(total), s.kind == .file else { return .corrupt }
        }
        r.step = .truncate
        return ns.truncate(h, to: UInt64(total - 100))
    }

    static func verify<D>(_ ns: VolumeNamespace<D>, _ file: UnsafeRawBufferPointer,
                          _ buf: UnsafeMutableRawBufferPointer, _ total: Int) -> VolumeError {
        switch ns.open(file) {
        case .failure(let e): return e
        case .success(let h):
            defer { _ = ns.close(h) }
            var o = 0
            while true {
                switch ns.read(h, into: Bytes.part(buf, 0, 1777)) {
                case .failure(let e): return e
                case .success(let n):
                    if n == 0 { return o == total ? .ok : .corrupt }
                    var i = 0
                    while i < n { if buf[i] != pattern(o + i) { return .corrupt }; i += 1 }
                    o += n
                }
            }
        }
    }
}
