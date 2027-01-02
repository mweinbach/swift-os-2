import SwiftOSDriverCore

/// `\SWIFTOS\BOOT\GUARD.CFG` on an installed system. The loader arms it
/// before starting a kernel and reads the kernel's `InstallRecord` on the
/// next boot.
///
///     boot 7
///     armed 1
///     slot a
///     test 0|1                the boot was a test that always ends in the link
///     last ok|link|failed|none
public struct BootGuard: Equatable {
    public enum Verdict: UInt8 {
        case none, ok, link, failed
        public var label: StaticString {
            switch self {
            case .none: return "none"
            case .ok: return "ok"
            case .link: return "link"
            case .failed: return "failed"
            }
        }
        /// Whether the next stop is the USB link.
        public var wantsLink: Bool { self == .link || self == .failed }
    }

    public static var size: Int { 128 }
    static var limit: UInt64 { 999_999_999 }

    public var boot: UInt64 = 0
    public var armed = false
    public var test = false
    public var slot = BootTarget.none
    public var last = Verdict.none

    public init() {}

    /// An unreadable guard counts as a boot that failed.
    public init(_ text: BootBytes) {
        func v(_ k: StaticString) -> BootBytes { BootText.value(text, k) ?? BootText.empty }
        guard let n = InstallRecord.number(v("boot")), n <= Self.limit else { armed = true; return }
        boot = n
        armed = !Bytes.equal(v("armed"), "0")
        test = Bytes.equal(v("test"), "1")
        let s = BootTarget(v("slot"))
        slot = s.isSlot ? s : .none
        let l = v("last")
        last = Bytes.equal(l, "ok") ? .ok : Bytes.equal(l, "link") ? .link : Bytes.equal(l, "failed") ? .failed : .none
    }

    /// Writes the fixed-size form.
    public func write(to w: inout TextWriter) {
        w.text("boot "); w.decimal(boot); w.byte(10)
        w.line(armed ? "armed 1" : "armed 0")
        w.text("slot "); w.line(slot.name)
        w.line(test ? "test 1" : "test 0")
        w.text("last "); w.line(last.label)
        while w.count < Self.size - 1 { w.byte(32) }
        w.byte(10)
    }

    /// Judges the boot that was armed and disarms.
    public mutating func judge(_ r: InstallRecord?) -> Verdict {
        guard armed else { return .none }
        armed = false
        var v = Verdict.failed
        if let r, boot != 0, r.boot == boot {
            if r.state == .up { v = .ok } else if r.state == .link { v = .link }
        }
        if test && v == .ok { v = .link }
        test = false
        last = v
        return v
    }

    /// Numbers the boot about to start, past any number the record holds.
    public mutating func arm(_ s: BootTarget, test t: Bool = false, after r: InstallRecord?) -> UInt64 {
        let seen = min(r?.boot ?? 0, Self.limit)
        boot = max(boot, seen) + 1
        if boot > Self.limit { boot = 1 }
        armed = true; slot = s; test = t
        return boot
    }

    /// The command line for a kernel on an installed system. The loader's
    /// values come last so that they win.
    public static func arguments(_ given: BootBytes, root: StorageGUID, control: StorageGUID, boot: UInt64,
                                 trial: Bool = false, to w: inout TextWriter) {
        w.raw(given)
        if given.count > 0 { w.byte(32) }
        w.text("root="); root.write(&w)
        w.text(" control="); control.write(&w)
        w.text(" boot="); w.decimal(boot)
        if trial { w.text(" trial") }
    }
}

/// Finds the GPT partition that a UEFI device path names.
public enum BootPath {
    /// Offset of the hard drive node, or nil.
    public static func hardDrive(_ path: BootBytes) -> Int? {
        var o = 0
        while o + 4 <= path.count {
            let t = path[o], s = path[o + 1], n = Int(Bytes.r16(path, o + 2))
            guard n >= 4, o + n <= path.count, t != 0x7f else { return nil }
            if t == 4 && s == 1 && n == 42 { return o }
            o += n
        }
        return nil
    }

    /// Length of a device path without its end node.
    public static func length(_ path: BootBytes) -> Int? {
        var o = 0
        while o + 4 <= path.count {
            let n = Int(Bytes.r16(path, o + 2))
            guard n >= 4, o + n <= path.count else { return nil }
            if path[o] == 0x7f { return path[o + 1] == 0xff ? o : nil }
            o += n
        }
        return nil
    }

    public static func partition(_ path: BootBytes) -> StorageGUID? {
        guard let o = hardDrive(path), path[o + 40] == 2, path[o + 41] == 2 else { return nil }
        let g = StorageGUID(path, at: o + 24)
        return g.isZero ? nil : g
    }
}
