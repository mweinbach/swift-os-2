/// An 11-byte 8.3 name as stored in a directory entry.
struct VolumeShortName: Equatable {
    var a: UInt64 = 0x2020_2020_2020_2020
    var b: UInt32 = 0x0020_2020

    init() {}
    init(_ e: UnsafeRawBufferPointer) { a = Bytes.r64(e, 0); b = Bytes.r32(e, 8) & 0xff_ffff }

    subscript(_ i: Int) -> UInt8 {
        get { i < 8 ? UInt8(truncatingIfNeeded: a >> UInt64(i * 8)) : UInt8(truncatingIfNeeded: b >> UInt32((i - 8) * 8)) }
        set {
            if i < 8 { let s = UInt64(i * 8); a = a & ~(0xff << s) | UInt64(newValue) << s }
            else { let s = UInt32((i - 8) * 8); b = b & ~(0xff << s) | UInt32(newValue) << s }
        }
    }

    func store(_ e: UnsafeMutableRawBufferPointer) {
        var i = 0
        while i < 11 { e[i] = self[i]; i += 1 }
    }

    var checksum: UInt8 {
        var c: UInt8 = 0, i = 0
        while i < 11 { c = (c >> 1 | c << 7) &+ self[i]; i += 1 }
        return c
    }

    var baseLength: Int { var n = 8; while n > 0 && self[n - 1] == 32 { n -= 1 }; return n }
    var extLength: Int { var n = 3; while n > 0 && self[7 + n] == 32 { n -= 1 }; return n }
    var isDots: Bool { self[0] == 46 }

    /// Renders the name with the NT lowercase flags applied. Bytes outside
    /// ASCII belong to an unknown code page and show as '_'.
    func render(_ flags: UInt8, _ out: UnsafeMutableBufferPointer<UInt16>) -> Int {
        func ch(_ i: Int, _ low: Bool) -> UInt16 {
            let c = self[i]
            if c >= 0x80 || c < 0x20 || (i == 0 && c == 5) { return 95 }
            return UInt16(low ? VolumeText.lower(c) : c)
        }
        var n = 0, i = 0
        let bl = baseLength, el = extLength
        while i < bl { out[n] = ch(i, flags & 0x08 != 0); n += 1; i += 1 }
        if el > 0 { out[n] = 46; n += 1 }
        i = 0
        while i < el { out[n] = ch(8 + i, flags & 0x10 != 0); n += 1; i += 1 }
        return n
    }
}

enum VolumeFATName {
    static var maxUnits: Int { 255 }

    static func slotOffset(_ k: Int) -> Int { k < 5 ? 1 + k * 2 : k < 11 ? 14 + (k - 5) * 2 : 28 + (k - 11) * 2 }

    /// UTF-8 to UTF-16. Returns the unit count or an error.
    static func decode(_ s: UnsafeRawBufferPointer, _ out: UnsafeMutableBufferPointer<UInt16>) -> VolumeResult<Int> {
        guard s.count > 0 else { return .failure(.invalidName) }
        var i = 0, n = 0
        while i < s.count {
            guard let v = VolumeText.scalar(s, &i) else { return .failure(.invalidName) }
            if v < 0x20 || v == 47 || v == 0x7f { return .failure(.invalidName) }
            if v >= 0x10000 {
                guard n + 2 <= maxUnits else { return .failure(.nameTooLong) }
                let w = v - 0x10000
                out[n] = UInt16(0xd800 | w >> 10); out[n + 1] = UInt16(0xdc00 | w & 0x3ff); n += 2
            } else {
                guard n < maxUnits else { return .failure(.nameTooLong) }
                out[n] = UInt16(v); n += 1
            }
        }
        return .success(n)
    }

    static func encode(_ u: UnsafeMutableBufferPointer<UInt16>, _ n: Int, _ out: UnsafeMutableRawBufferPointer) -> Int {
        var i = 0, o = 0
        while i < n && o >= 0 {
            var v = UInt32(u[i]); i += 1
            if v >= 0xd800 && v < 0xdc00 && i < n { v = 0x10000 + ((v - 0xd800) << 10 | UInt32(u[i] - 0xdc00)); i += 1 }
            o = VolumeText.put(v, out, o)
        }
        return o
    }

    static func forbidden(_ c: UInt16) -> Bool {
        switch c {
        case 0..<0x20, 34, 42, 47, 58, 60, 62, 63, 92, 124, 0x7f: return true
        default: return false
        }
    }

    /// Whether a stored long name is safe to present.
    static func presentable(_ u: UnsafeMutableBufferPointer<UInt16>, _ n: Int) -> Bool {
        guard n > 0, n <= maxUnits else { return false }
        if u[0] == 46 && (n == 1 || (n == 2 && u[1] == 46)) { return false }
        var i = 0
        while i < n {
            let c = u[i]
            if forbidden(c) { return false }
            if c >= 0xd800 && c < 0xdc00 {
                guard i + 1 < n, u[i + 1] >= 0xdc00, u[i + 1] < 0xe000 else { return false }
                i += 1
            } else if c >= 0xdc00 && c < 0xe000 { return false }
            i += 1
        }
        return true
    }

    /// Whether a new entry may carry this name.
    static func creatable(_ u: UnsafeMutableBufferPointer<UInt16>, _ n: Int) -> Bool {
        presentable(u, n) && u[n - 1] != 46 && u[n - 1] != 32
    }

    static func same(_ a: UnsafeMutableBufferPointer<UInt16>, _ an: Int, _ b: UnsafeMutableBufferPointer<UInt16>, _ bn: Int) -> Bool {
        guard an == bn else { return false }
        var i = 0
        while i < an {
            if a[i] != b[i] && VolumeText.fold(a[i]) != VolumeText.fold(b[i]) { return false }
            i += 1
        }
        return true
    }

    static func shortLegal(_ c: UInt16) -> Bool {
        if (c >= 65 && c <= 90) || (c >= 48 && c <= 57) { return true }
        switch c {
        case 33, 35, 36, 37, 38, 39, 40, 41, 45, 64, 94, 95, 96, 123, 125, 126: return true
        default: return false
        }
    }

    /// The basis of a short name. `exact` means the name is that short
    /// name already; `lossy` means a numeric tail is required.
    static func basis(_ u: UnsafeMutableBufferPointer<UInt16>, _ n: Int) -> (name: VolumeShortName, exact: Bool, lossy: Bool) {
        var s = VolumeShortName(), exact = true, lossy = false
        var start = 0
        while start < n && (u[start] == 46 || u[start] == 32) { start += 1; lossy = true }
        var dot = n, i = n - 1
        while i > start { if u[i] == 46 { dot = i; break }; i -= 1 }
        func take(_ from: Int, _ to: Int, _ at: Int, _ room: Int) {
            var k = from, m = 0
            while k < to {
                let c = u[k]; k += 1
                if c == 32 || c == 46 { lossy = true; continue }
                if m == room { lossy = true; return }
                var f = VolumeText.fold(c)
                if f != c { exact = false }
                if !shortLegal(f) {
                    f = 95; lossy = true
                    if c >= 0xd800 && c < 0xdc00 { k += 1 }
                }
                s[at + m] = UInt8(f); m += 1
            }
        }
        take(start, dot, 0, 8)
        if dot < n { take(dot + 1, n, 8, 3) }
        if s[0] == 32 { s[0] = 95; lossy = true }
        return (s, exact && !lossy, lossy)
    }

    static func digits(_ v: Int) -> Int { var d = 1, x = v; while x >= 10 { x /= 10; d += 1 }; return d }

    static func tailed(_ basis: VolumeShortName, _ tail: Int) -> VolumeShortName {
        var s = basis
        let d = digits(tail), keep = min(basis.baseLength, 7 - d)
        var i = keep
        while i < 8 { s[i] = 32; i += 1 }
        s[keep] = 126
        var x = tail
        i = keep + d
        while i > keep { s[i] = UInt8(48 + x % 10); x /= 10; i -= 1 }
        return s
    }

    /// The tail of `s` when it is `basis` with that tail, else 0.
    static func tail(of s: VolumeShortName, basis: VolumeShortName) -> Int {
        guard s.b == basis.b else { return 0 }
        let end = s.baseLength
        var i = end, v = 0, scale = 1
        while i > 0 && s[i - 1] >= 48 && s[i - 1] <= 57 { i -= 1; v += Int(s[i] - 48) * scale; scale *= 10 }
        guard v > 0, i > 0, i < end, s[i - 1] == 126 else { return 0 }
        return tailed(basis, v) == s ? v : 0
    }
}
