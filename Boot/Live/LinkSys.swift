import SwiftOSBootCore
import SwiftOSDriverCore

// Thin wrappers over Linux AArch64 system calls for linkd.

@_silgen_name("link_syscall")
func sys(_ n: Int, _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ e: Int, _ f: Int) -> Int
@_silgen_name("link_read32") func read32(_ address: Int) -> UInt32
@_silgen_name("link_write32") func write32(_ address: Int, _ value: UInt32)

@discardableResult
func call(_ n: Int, _ a: Int = 0, _ b: Int = 0, _ c: Int = 0, _ d: Int = 0, _ e: Int = 0, _ f: Int = 0) -> Int {
    sys(n, a, b, c, d, e, f)
}

func addr(_ p: UnsafeRawPointer?) -> Int { Int(bitPattern: p) }
func ptr(_ a: Int) -> UnsafeMutableRawPointer { UnsafeMutableRawPointer(bitPattern: a)! }
func view(_ a: Int, _ n: Int) -> BootBytes { BootBytes(start: UnsafeRawPointer(bitPattern: a), count: max(n, 0)) }
func area(_ a: Int, _ n: Int) -> UnsafeMutableRawBufferPointer {
    UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: a), count: n)
}
func cstr(_ s: StaticString) -> Int { addr(s.utf8Start) }

func cString(_ p: Int) -> BootBytes {
    var n = 0
    while ptr(p).load(fromByteOffset: n, as: UInt8.self) != 0 { n += 1 }
    return view(p, n)
}

enum Sys {
    static var readOnly: Int { 0 }
    static var writeOnly: Int { 1 }
    static var readWrite: Int { 2 }
    static var create: Int { 0x40 }
    static var exclusive: Int { 0x80 }
    static var noTTY: Int { 0x100 }
    static var truncate: Int { 0x200 }
    static var append: Int { 0x400 }
    static var nonBlocking: Int { 0x800 }
    static var closeOnExec: Int { 0x80000 }
    static var synchronous: Int { 0x101000 }

    static func open(_ path: Int, _ flags: Int, _ mode: Int = 0o600) -> Int {
        call(56, -100, path, flags | closeOnExec, mode)
    }
    static func close(_ fd: Int) { if fd >= 0 { call(57, fd) } }
    static func unlink(_ path: Int) { call(35, -100, path, 0) }
    static func exists(_ path: Int) -> Bool { call(48, -100, path, 0) == 0 }
    static func exit(_ code: Int) -> Never {
        call(94, code)
        while true {}
    }
    static func fork() -> Int { call(220, 17, 0, 0, 0, 0) }
    static func pid() -> Int { call(172) }

    static func map(_ n: Int) -> Int {
        let a = call(222, 0, n, 3, 0x22, -1, 0)
        if a < 0 && a > -4096 { exit(70) }
        return a
    }

    static func read(_ fd: Int, _ to: Int, _ n: Int) -> Int {
        while true {
            let r = call(63, fd, to, n)
            if r != -4 { return r }
        }
    }

    @discardableResult
    static func write(_ fd: Int, _ from: Int, _ n: Int) -> Bool {
        var done = 0
        while done < n {
            let r = call(64, fd, from + done, n - done)
            if r == -4 { continue }
            if r <= 0 { return false }
            done += r
        }
        return true
    }

    @discardableResult
    static func write(_ fd: Int, _ b: BootBytes) -> Bool { write(fd, addr(b.baseAddress), b.count) }
    static func write(_ fd: Int, _ s: StaticString) { write(fd, Bytes.view(s)) }

    static func size(_ fd: Int) -> Int {
        let end = call(62, fd, 0, 2)
        call(62, fd, 0, 0)
        return max(end, 0)
    }

    static func sleep(ms: Int) {
        var t = (ms / 1000, (ms % 1000) * 1_000_000)
        _ = withUnsafeMutableBytes(of: &t) { call(101, addr($0.baseAddress), 0) }
    }

    static func now() -> Int {
        var t = (0, 0)
        _ = withUnsafeMutableBytes(of: &t) { call(113, 1, addr($0.baseAddress)) }
        return t.0
    }

    /// Waits for the child and returns its exit status, or 128 + signal.
    static func wait(_ pid: Int) -> Int {
        var status: Int32 = 0
        while true {
            let r = withUnsafeMutableBytes(of: &status) { call(260, pid, addr($0.baseAddress), 0, 0) }
            if r == -4 { continue }
            if r < 0 { return 127 }
            return status & 0x7f != 0 ? 128 + Int(status & 0x7f) : Int((status >> 8) & 0xff)
        }
    }

    static func reap() { while call(260, -1, 0, 1, 0) > 0 {} }

    static func ignore(_ signal: Int) {
        var action = (1, 0, 0, 0)
        _ = withUnsafeMutableBytes(of: &action) { call(134, signal, addr($0.baseAddress), 0, 8) }
    }

    static func restore(_ signal: Int) {
        var action = (0, 0, 0, 0)
        _ = withUnsafeMutableBytes(of: &action) { call(134, signal, addr($0.baseAddress), 0, 8) }
    }

    /// An unnamed scratch file.
    static func scratch() -> Int {
        let fd = open(cstr("/run/link"), readWrite | 0x404000) // O_TMPFILE
        if fd >= 0 { return fd }
        return withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { raw -> Int in
            var w = TextWriter(storage: raw)
            w.text("/run/link/.tmp"); w.decimal(UInt64(pid())); w.byte(0)
            let f = open(addr(raw.baseAddress), readWrite | create | truncate)
            unlink(addr(raw.baseAddress))
            return f
        }
    }

    /// Reads up to `limit` bytes of a file into `to`. Returns -1 if absent.
    static func slurp(_ path: Int, _ to: Int, _ limit: Int) -> Int {
        let fd = open(path, readOnly)
        guard fd >= 0 else { return -1 }
        defer { close(fd) }
        var done = 0
        while done < limit {
            let r = read(fd, to + done, limit - done)
            if r <= 0 { break }
            done += r
        }
        return done
    }

    static func put(_ path: Int, _ b: BootBytes) {
        let fd = open(path, writeOnly | create | truncate)
        write(fd, b)
        close(fd)
    }

    /// Copies `n` bytes between descriptors.
    static func pump(_ from: Int, _ to: Int, _ n: Int, _ buffer: Int) -> Bool {
        var left = n
        while left > 0 {
            let r = read(from, buffer, min(left, 65536))
            if r <= 0 || !write(to, buffer, r) { return false }
            left -= r
        }
        return true
    }

    /// Waits until one descriptor is readable. `ms` < 0 waits forever.
    static func readable(_ fd: Int, ms: Int) -> Bool {
        var p = fd | 1 << 32 // struct pollfd: descriptor, then POLLIN.
        var t = (max(ms, 0) / 1000, (max(ms, 0) % 1000) * 1_000_000)
        while true {
            let r = withUnsafeMutableBytes(of: &p) { pp in
                withUnsafeMutableBytes(of: &t) { tt in
                    call(73, addr(pp.baseAddress), 1, ms < 0 ? 0 : addr(tt.baseAddress), 0, 8)
                }
            }
            if r == -4 { continue }
            return r > 0
        }
    }
}

/// Builds NUL-terminated strings in a fixed buffer.
struct Strings {
    let base: Int
    let limit: Int
    var used = 0

    mutating func add(_ parts: (inout TextWriter) -> Void) -> Int {
        let start = base + used
        var w = TextWriter(storage: area(start, max(limit - used - 1, 0)))
        parts(&w)
        ptr(start + w.count).storeBytes(of: 0, as: UInt8.self)
        used += w.count + 1
        return start
    }
    mutating func add(_ b: BootBytes) -> Int { add { $0.raw(b) } }
    mutating func reset() { used = 0 }
}
