// Shared vocabulary of the file system layer.

public enum VolumeError: UInt8, Equatable {
    case ok
    case notFound, exists, notEmpty, readOnly, noSpace
    case notDirectory, isDirectory
    /// A name the volume cannot store.
    case invalidName
    case nameTooLong, invalidPath, invalidArgument, invalidOffset
    /// Past the largest file the volume supports.
    case tooLarge
    case corrupt, io, unsupported
    /// The device holds no recognizable FAT volume.
    case unrecognized
    /// The volume was not cleanly unmounted.
    case dirty
    /// The FAT copies disagree.
    case inconsistent
    case crossLinked
    /// More extents than the table holds.
    case fragmented
    /// A bounded scan ran out of budget.
    case incomplete
    case busy, badHandle, tooManyHandles, bufferTooSmall
    case crossDevice
    /// A directory would move into itself.
    case cycle
    case denied, noMemory, notMounted

    init(_ s: DriverStatus) {
        switch s {
        case .success: self = .ok
        case .denied: self = .readOnly
        case .unsupported: self = .unsupported
        default: self = .io
        }
    }

    public var label: StaticString {
        switch self {
        case .ok: return "ok"
        case .notFound: return "not-found"
        case .exists: return "exists"
        case .notEmpty: return "not-empty"
        case .readOnly: return "read-only"
        case .noSpace: return "no-space"
        case .notDirectory: return "not-directory"
        case .isDirectory: return "is-directory"
        case .invalidName: return "invalid-name"
        case .nameTooLong: return "name-too-long"
        case .invalidPath: return "invalid-path"
        case .invalidArgument: return "invalid-argument"
        case .invalidOffset: return "invalid-offset"
        case .tooLarge: return "too-large"
        case .corrupt: return "corrupt"
        case .io: return "io-error"
        case .unsupported: return "unsupported"
        case .unrecognized: return "unrecognized"
        case .dirty: return "dirty"
        case .inconsistent: return "inconsistent"
        case .crossLinked: return "cross-linked"
        case .fragmented: return "fragmented"
        case .incomplete: return "incomplete"
        case .busy: return "busy"
        case .badHandle: return "bad-handle"
        case .tooManyHandles: return "too-many-handles"
        case .bufferTooSmall: return "buffer-too-small"
        case .crossDevice: return "cross-device"
        case .cycle: return "cycle"
        case .denied: return "denied"
        case .noMemory: return "no-memory"
        case .notMounted: return "not-mounted"
        }
    }
}

public enum VolumeResult<T> {
    case success(T)
    case failure(VolumeError)

    public var value: T? {
        if case .success(let v) = self { return v }
        return nil
    }

    public var status: VolumeError {
        if case .failure(let e) = self { return e }
        return .ok
    }
}

/// Raw values match the main kernel's node kinds.
public enum VolumeKind: UInt8, Equatable { case file = 1, directory = 2 }

public struct VolumeStat: Equatable {
    /// Nonzero and unique within one volume while the node keeps its name.
    public var id: UInt64 = 1
    /// Nonzero mount number inside a namespace, 0 outside one.
    public var mount: UInt32 = 0
    public var kind = VolumeKind.directory
    public var size: UInt64 = 0
    /// Seconds since 1970, 0 when unknown.
    public var created: UInt64 = 0
    public var modified: UInt64 = 0
    public var writable = false
    public var hidden = false
    public init() {}
    public var isDirectory: Bool { kind == .directory }
}

public struct VolumeSpace: Equatable {
    public var total: UInt64 = 0
    public var free: UInt64 = 0
    /// Allocation unit.
    public var unit: UInt32 = 0
    public var writable = false
    public init() {}
}

/// One entry returned by a directory listing. The name is in the caller's buffer.
public struct VolumeEntry {
    public var stat: VolumeStat
    public var nameLength: Int
}

/// Supplies seconds since 1970 for timestamps.
public typealias VolumeClock = @convention(c) () -> UInt64

public enum VolumeLimits {
    /// Longest name in UTF-8: 255 UTF-16 units of up to three bytes.
    public static var nameBytes: Int { 768 }
    public static var pathBytes: Int { 1024 }
}

// MARK: - Paths and text

public enum VolumePath {
    /// Writes the canonical absolute form of `path` into `out`. Relative
    /// paths start at `base`, which must already be canonical. `..` at the
    /// root stays at the root.
    public static func normalize(_ path: UnsafeRawBufferPointer, base: UnsafeRawBufferPointer = Bytes.empty,
                                 into out: UnsafeMutableRawBufferPointer) -> VolumeResult<Int> {
        guard path.count > 0 else { return .failure(.invalidPath) }
        guard path.count <= VolumeLimits.pathBytes else { return .failure(.nameTooLong) }
        guard out.count >= 1 else { return .failure(.bufferTooSmall) }
        var n = 0
        if path[0] != 47 && base.count > 1 {
            guard Bytes.copy(base, into: out) else { return .failure(.bufferTooSmall) }
            n = base.count
        }
        var i = 0
        while i < path.count {
            if path[i] == 47 { i += 1; continue }
            var j = i
            while j < path.count && path[j] != 47 {
                if path[j] < 0x20 || path[j] == 0x7f { return .failure(.invalidPath) }
                j += 1
            }
            let c = Bytes.part(path, i, j - i)
            i = j
            if c.count == 1 && c[0] == 46 { continue }
            if c.count == 2 && c[0] == 46 && c[1] == 46 {
                while n > 0 && out[n - 1] != 47 { n -= 1 }
                if n > 0 { n -= 1 }
                continue
            }
            guard c.count <= VolumeLimits.nameBytes else { return .failure(.nameTooLong) }
            guard n + 1 + c.count <= min(out.count, VolumeLimits.pathBytes) else {
                return .failure(out.count < VolumeLimits.pathBytes ? .bufferTooSmall : .nameTooLong)
            }
            out[n] = 47
            Bytes.copy(c, into: out, at: n + 1)
            n += 1 + c.count
        }
        if n == 0 { out[0] = 47; n = 1 }
        return .success(n)
    }

    /// Splits off the next component at `i`, skipping slashes.
    static func next(_ p: UnsafeRawBufferPointer, _ i: inout Int) -> UnsafeRawBufferPointer {
        while i < p.count && p[i] == 47 { i += 1 }
        let s = i
        while i < p.count && p[i] != 47 { i += 1 }
        return Bytes.part(p, s, i - s)
    }

    /// Offset of the last component of a canonical path.
    static func leaf(_ p: UnsafeRawBufferPointer) -> Int {
        var i = p.count
        while i > 0 && p[i - 1] != 47 { i -= 1 }
        return i
    }
}

enum VolumeText {
    /// Decodes one scalar. Nil on malformed, overlong, or surrogate input.
    static func scalar(_ b: UnsafeRawBufferPointer, _ i: inout Int) -> UInt32? {
        guard i < b.count else { return nil }
        let c = UInt32(b[i])
        if c < 0x80 { i += 1; return c }
        var n = 0, v: UInt32 = 0, least: UInt32 = 0
        if c & 0xe0 == 0xc0 { n = 1; v = c & 0x1f; least = 0x80 }
        else if c & 0xf0 == 0xe0 { n = 2; v = c & 0x0f; least = 0x800 }
        else if c & 0xf8 == 0xf0 { n = 3; v = c & 0x07; least = 0x10000 }
        else { return nil }
        guard b.count - i > n else { return nil }
        var k = 1
        while k <= n {
            let d = UInt32(b[i + k])
            guard d & 0xc0 == 0x80 else { return nil }
            v = v << 6 | d & 0x3f; k += 1
        }
        guard v >= least, v <= 0x10ffff, v < 0xd800 || v > 0xdfff else { return nil }
        i += n + 1
        return v
    }

    static func valid(_ b: UnsafeRawBufferPointer) -> Bool {
        var i = 0
        while i < b.count { if scalar(b, &i) == nil { return false } }
        return true
    }

    /// Appends one scalar as UTF-8 and returns the new length, or -1.
    static func put(_ v: UInt32, _ o: UnsafeMutableRawBufferPointer, _ at: Int) -> Int {
        let n = v < 0x80 ? 1 : v < 0x800 ? 2 : v < 0x10000 ? 3 : 4
        guard at >= 0, at + n <= o.count else { return -1 }
        func b(_ x: UInt32) -> UInt8 { UInt8(truncatingIfNeeded: x) }
        switch n {
        case 1: o[at] = b(v)
        case 2: o[at] = b(0xc0 | v >> 6); o[at + 1] = b(0x80 | v & 0x3f)
        case 3: o[at] = b(0xe0 | v >> 12); o[at + 1] = b(0x80 | v >> 6 & 0x3f); o[at + 2] = b(0x80 | v & 0x3f)
        default:
            o[at] = b(0xf0 | v >> 18); o[at + 1] = b(0x80 | v >> 12 & 0x3f)
            o[at + 2] = b(0x80 | v >> 6 & 0x3f); o[at + 3] = b(0x80 | v & 0x3f)
        }
        return at + n
    }

    /// Upper-case form for case-insensitive comparison. Covers Latin,
    /// Greek, Cyrillic, Armenian, and full-width Latin.
    static func fold(_ c: UInt16) -> UInt16 {
        if c < 0x80 { return c >= 97 && c <= 122 ? c - 32 : c }
        switch c {
        case 0xb5: return 0x39c
        case 0xe0...0xfe: return c == 0xf7 ? c : c - 32
        case 0xff: return 0x178
        case 0x131: return 0x49
        case 0x17f: return 0x53
        case 0x100...0x137, 0x14a...0x177: return c & ~1
        case 0x139...0x148, 0x179...0x17e: return c & 1 == 0 ? c - 1 : c
        case 0x3c2: return 0x3a3
        case 0x3b1...0x3cb: return c - 32
        case 0x3ac: return 0x386
        case 0x3ad...0x3af: return c - 37
        case 0x3cc: return 0x38c
        case 0x3cd, 0x3ce: return c - 63
        case 0x430...0x44f: return c - 32
        case 0x450...0x45f: return c - 80
        case 0x460...0x481, 0x48a...0x4bf, 0x4d0...0x52f, 0x1e00...0x1e95, 0x1ea0...0x1eff: return c & ~1
        case 0x4c1...0x4ce: return c & 1 == 0 ? c - 1 : c
        case 0x561...0x586: return c - 48
        case 0xff41...0xff5a: return c - 32
        default: return c
        }
    }

    static func upper(_ c: UInt8) -> UInt8 { c >= 97 && c <= 122 ? c - 32 : c }
    static func lower(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c + 32 : c }
}

/// Calendar conversion for FAT timestamps, in UTC.
public enum VolumeTime {
    /// Days since 1970-01-01.
    static func days(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = y / 400, yoe = y - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
    }

    public static func civil(_ t: UInt64) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        let secs = Int(min(t, 253_402_300_799))
        let z = secs / 86400 + 719468, r = secs % 86400
        let era = z / 146097, doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1, m = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d, r / 3600, r / 60 % 60, r % 60)
    }

    /// FAT date in the high half and time in the low half, clamped to 1980...2107.
    static func encode(_ t: UInt64) -> UInt32 {
        let c = civil(min(max(t, 315_532_800), 4_354_819_198))
        let date = (c.year - 1980) << 9 | c.month << 5 | c.day
        let time = c.hour << 11 | c.minute << 5 | c.second / 2
        return UInt32(date) << 16 | UInt32(time)
    }

    static func decode(date: UInt16, time: UInt16) -> UInt64 {
        let y = 1980 + Int(date >> 9), m = Int(date >> 5 & 15), d = Int(date & 31)
        let h = Int(time >> 11), mi = Int(time >> 5 & 63), s = Int(time & 31) * 2
        guard m >= 1, m <= 12, d >= 1, h < 24, mi < 60, s < 60 else { return 0 }
        return UInt64(days(y, m, d) * 86400 + h * 3600 + mi * 60 + s)
    }
}

/// Carves aligned pieces from caller memory.
struct VolumeCarve {
    let block: UnsafeMutableRawBufferPointer
    var used = 0
    var failed = false
    init(_ b: UnsafeMutableRawBufferPointer) { block = b }
    var left: Int { max(0, block.count - used - 16) }

    mutating func bytes(_ n: Int) -> UnsafeMutableRawBufferPointer {
        let base = Int(bitPattern: block.baseAddress)
        let at = Bytes.alignUp(base + used, 16) - base
        guard !failed, n >= 0, Bytes.fits(block.count, at: at, length: n) else { failed = true; return Bytes.emptyMutable }
        used = at + n
        let o = Bytes.part(block, at, n)
        Bytes.zero(o)
        return o
    }

    mutating func table<T>(_: T.Type, _ n: Int) -> UnsafeMutableBufferPointer<T> {
        let raw = bytes(MemoryLayout<T>.stride * n)
        guard !failed, let p = raw.baseAddress else { return UnsafeMutableBufferPointer(start: nil, count: 0) }
        return UnsafeMutableBufferPointer(start: p.bindMemory(to: T.self, capacity: n), count: n)
    }

    mutating func place<T>(_ v: T) -> UnsafeMutablePointer<T>? {
        guard let p = table(T.self, 1).baseAddress else { return nil }
        p.initialize(to: v)
        return p
    }
}
