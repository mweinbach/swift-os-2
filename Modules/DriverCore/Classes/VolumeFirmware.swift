/// Loads firmware on demand from a directory in a namespace. Each image
/// is read once into the cache and stays there, as `FirmwareStore`
/// promises. Images in an archive are used in place.
public struct VolumeFirmware<D: StorageDriver>: FirmwareStore, FirmwareProvider {
    struct State {
        var ns: VolumeNamespace<D>
        var cache: UnsafeMutableRawBufferPointer
        var path: UnsafeMutableRawBufferPointer
        var base: Int
        var head = 0
        var last = -1
        var loaded = 0
        var error = VolumeError.ok
    }
    // Record: next-older link, name length, data length, data offset; then the name.
    static var recordBytes: Int { 32 }

    let state: UnsafeMutablePointer<State>

    /// `directory` is an absolute path such as "/usb/firmware".
    public init?(_ ns: VolumeNamespace<D>, directory: UnsafeRawBufferPointer, cache: UnsafeMutableRawBufferPointer) {
        var carve = VolumeCarve(cache)
        let home = carve.table(State.self, 1)
        let path = carve.bytes(VolumeLimits.pathBytes)
        let rest = carve.bytes(carve.left)
        guard !carve.failed, let p = home.baseAddress, directory.count > 0, directory[0] == 47,
              let n = VolumePath.normalize(directory, into: path).value else { return nil }
        p.initialize(to: State(ns: ns, cache: rest, path: path, base: n == 1 ? 0 : n))
        state = p
    }

    public init?(_ ns: VolumeNamespace<D>, directory: StaticString, cache: UnsafeMutableRawBufferPointer) {
        self.init(ns, directory: Bytes.view(directory), cache: cache)
    }

    public var loaded: Int { state.pointee.loaded }
    public var usedBytes: Int { state.pointee.head }
    public var freeBytes: Int { state.pointee.cache.count - state.pointee.head }
    /// Why the latest lookup failed, or `.ok`.
    public var lastError: VolumeError { state.pointee.error }

    /// Builds the full path in scratch. Names may not climb out.
    func full(_ name: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
        let s = state.pointee
        guard name.count > 0, name[0] != 47, s.base + 1 + name.count <= s.path.count else { return nil }
        var i = 0
        while true {
            let c = VolumePath.next(name, &i)
            if c.count == 0 { break }
            if Bytes.equal(c, "..") { return nil }
        }
        s.path[s.base] = 47
        Bytes.copy(name, into: s.path, at: s.base + 1)
        return Bytes.frozen(s.path, s.base + 1 + name.count)
    }

    func miss(_ e: VolumeError) -> UnsafeRawBufferPointer? { state.pointee.error = e; return nil }

    public func image(_ name: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
        let s = state.pointee, c = Bytes.frozen(s.cache)
        var r = s.last
        while r >= 0 {
            if Bytes.equal(Bytes.part(c, r + Self.recordBytes, Int(Bytes.r64(c, r + 8))), name) {
                state.pointee.error = .ok
                return Bytes.part(c, Int(Bytes.r64(c, r + 24)), Int(Bytes.r64(c, r + 16)))
            }
            r = Int(Bytes.r64(c, r)) - 1
        }
        guard let path = full(name) else { return miss(.invalidPath) }
        let node: VolumeNode
        switch s.ns.core.pointee.resolve(path) {
        case .success(let n): node = n
        case .failure(let e): return miss(e)
        }
        guard !node.directory else { return miss(.isDirectory) }
        if case .archive(let a)? = s.ns.core.pointee.mounts[node.mount].backend {
            state.pointee.error = .ok
            return a.contents(node.index)
        }
        let size = Int(node.fat.size)
        let at = s.head, data = Bytes.alignUp(at + Self.recordBytes + name.count, 64)
        guard data <= s.cache.count, size <= s.cache.count - data else { return miss(.noMemory) }
        let out = Bytes.part(s.cache, data, size)
        switch s.ns.readFile(path, into: out) {
        case .failure(let e): return miss(e)
        case .success(let n): guard n == size else { return miss(.io) }
        }
        Bytes.w64(UInt64(s.last + 1), s.cache, at); Bytes.w64(UInt64(name.count), s.cache, at + 8)
        Bytes.w64(UInt64(size), s.cache, at + 16); Bytes.w64(UInt64(data), s.cache, at + 24)
        Bytes.copy(name, into: s.cache, at: at + Self.recordBytes)
        state.pointee.head = min(s.cache.count, Bytes.alignUp(data + size, 16))
        state.pointee.last = at
        state.pointee.loaded += 1
        state.pointee.error = .ok
        return Bytes.frozen(out)
    }

    /// Copies straight into `buffer` without using the cache.
    public func load(_ name: HardwareName, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        let ns = state.pointee.ns
        let r: VolumeResult<Int> = withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { t in
            var i = 0
            while i < Int(name.count) { t[i] = name.byte(at: i); i += 1 }
            guard let path = full(Bytes.frozen(t, i)) else { return .failure(.invalidPath) }
            return ns.readFile(path, into: buffer)
        }
        state.pointee.error = r.status
        return r.value
    }
}
