/// Firmware images packed in a ustar archive, such as one passed as the
/// initial RAM disk. Images are used in place.
public struct FirmwareArchive: FirmwareStore, FirmwareProvider {
    public let bytes: UnsafeRawBufferPointer
    public private(set) var count = 0
    public private(set) var total = 0

    public init?(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
        guard bytes.count >= 512, Self.header(bytes, 0) != nil else { return nil }
        var n = 0, sum = 0
        guard walk({ _, body in n += 1; sum += body.count; return true }) else { return nil }
        count = n; total = sum
    }

    static func octal(_ b: UnsafeRawBufferPointer, _ o: Int, _ width: Int) -> Int? {
        var v = 0, i = o, digits = 0
        while i < o + width && b[i] == 32 { i += 1 }
        while i < o + width && b[i] >= 48 && b[i] <= 55 {
            v = v * 8 + Int(b[i] - 48); digits += 1; i += 1
            if v > 1 << 31 { return nil }
        }
        while i < o + width { if b[i] != 0 && b[i] != 32 { return nil }; i += 1 }
        return digits > 0 ? v : nil
    }

    static func header(_ b: UnsafeRawBufferPointer, _ o: Int) -> Int? {
        guard Bytes.fits(b.count, at: o, length: 512), Bytes.equal(Bytes.part(b, o + 257, 5), "ustar"),
              let want = octal(b, o + 148, 8), let size = octal(b, o + 124, 12) else { return nil }
        var sum = 0, i = 0
        while i < 512 { sum += i >= 148 && i < 156 ? 32 : Int(b[o + i]); i += 1 }
        guard sum == want, Bytes.fits(b.count, at: o + 512, length: size) else { return nil }
        return size
    }

    /// Visits regular files until `body` returns false. False on damage.
    @discardableResult
    func walk(_ body: ((UnsafeRawBufferPointer, UnsafeRawBufferPointer), UnsafeRawBufferPointer) -> Bool) -> Bool {
        var o = 0
        while Bytes.fits(bytes.count, at: o, length: 512) {
            if bytes[o] == 0 { return true }
            guard let size = Self.header(bytes, o) else { return false }
            let type = bytes[o + 156]
            if type == 0 || type == 48 {
                var name = Bytes.text(bytes, o, 100)
                let prefix = Bytes.text(bytes, o + 345, 155)
                if prefix.count == 0 && name.count > 2 && name[0] == 46 && name[1] == 47 { name = Bytes.rest(name, from: 2) }
                if !body((prefix, name), Bytes.part(bytes, o + 512, size)) { return true }
            }
            o += 512 + Bytes.alignUp(size, 512)
        }
        return true
    }

    public func image(_ path: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
        var found: UnsafeRawBufferPointer?
        walk { names, body in
            let (prefix, name) = names
            let hit = prefix.count == 0 ? Bytes.equal(name, path)
                : path.count == prefix.count + 1 + name.count && path[prefix.count] == 47
                    && Bytes.equal(Bytes.part(path, 0, prefix.count), prefix)
                    && Bytes.equal(Bytes.rest(path, from: prefix.count + 1), name)
            if hit { found = body }
            return !hit
        }
        return found
    }

    public func load(_ name: HardwareName, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        withUnsafeTemporaryAllocation(byteCount: HardwareName.capacity, alignment: 8) { t -> Int? in
            let n = Int(name.count)
            var i = 0
            while i < n { t[i] = name.byte(at: i); i += 1 }
            guard let img = image(Bytes.frozen(t, n)), Bytes.move(img, into: buffer) else { return nil }
            return img.count
        }
    }
}

/// Looks in one store, then another.
public struct FirmwareChain<A: FirmwareStore, B: FirmwareStore>: FirmwareStore {
    public var first: A
    public var second: B
    public init(_ first: A, _ second: B) { self.first = first; self.second = second }
    public func image(_ path: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? { first.image(path) ?? second.image(path) }
}
