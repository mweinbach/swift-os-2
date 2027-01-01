import SwiftOSDriverCore

/// An uncompressed cpio archive appended to an initramfs. It carries two
/// zero-filled files that a kernel fills before starting Linux, which then
/// finds them in its root directory.
public enum BootReturnArchive {
    public static var logName: StaticString { "swiftos-kernel.log" }
    public static var screenName: StaticString { "swiftos-screen.pgm" }
    public static var logSize: Int { 64 << 10 }
    public static var screenSize: Int { 1 << 20 }

    static func padded(_ n: Int) -> Int { (n + 3) & ~3 }
    static func headerSize(_ name: StaticString) -> Int { padded(110 + name.utf8CodeUnitCount + 1) }

    /// Offsets of the two files' contents from the start of the archive.
    public static var logOffset: Int { headerSize(logName) }
    public static var screenOffset: Int { logOffset + padded(logSize) + headerSize(screenName) }
    public static var size: Int { (screenOffset + padded(screenSize) + headerSize("TRAILER!!!") + 511) & ~511 }

    /// Where the archive starts when appended to an initramfs of `length`.
    public static func start(after length: Int) -> Int { padded(length) }

    static func field(_ v: Int, _ index: Int, _ out: UnsafeMutableRawBufferPointer, _ at: Int) {
        var i = 0
        while i < 8 {
            let d = UInt8((v >> ((7 - i) * 4)) & 0xf)
            out[at + 6 + index * 8 + i] = d < 10 ? 48 + d : 55 + d
            i += 1
        }
    }

    static func entry(_ name: StaticString, _ inode: Int, _ mode: Int, _ length: Int,
                      _ out: UnsafeMutableRawBufferPointer, _ at: Int) {
        Bytes.copy(Bytes.view("070701"), into: out, at: at)
        var i = 0
        while i < 13 { field(0, i, out, at); i += 1 }
        field(inode, 0, out, at)
        field(mode, 1, out, at)
        field(1, 4, out, at)
        field(length, 6, out, at)
        field(name.utf8CodeUnitCount + 1, 11, out, at)
        Bytes.copy(Bytes.view(name), into: out, at: at + 110)
    }

    /// `out` must already be zeroed and hold `size` bytes.
    @discardableResult
    public static func write(into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count >= size else { return false }
        entry(logName, 0x7f00_0001, 0o100644, logSize, out, 0)
        entry(screenName, 0x7f00_0002, 0o100644, screenSize, out, logOffset + padded(logSize))
        entry("TRAILER!!!", 0, 0, 0, out, screenOffset + padded(screenSize))
        return true
    }
}
