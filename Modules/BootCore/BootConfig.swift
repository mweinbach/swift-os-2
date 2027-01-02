import SwiftOSDriverCore

public typealias BootBytes = UnsafeRawBufferPointer

/// Helpers for the line-oriented text files the bootloader reads.
public enum BootText {
    public static var empty: BootBytes { BootBytes(start: nil, count: 0) }

    public static func sub(_ b: BootBytes, _ from: Int, _ to: Int) -> BootBytes {
        guard from >= 0, to > from, to <= b.count else { return empty }
        return BootBytes(rebasing: b[from..<to])
    }

    public static func digit(_ c: UInt8) -> UInt64? {
        if c >= 48 && c <= 57 { return UInt64(c - 48) }
        let l = c | 0x20
        return l >= 97 && l <= 102 ? UInt64(l - 87) : nil
    }

    /// Decimal, or hexadecimal with a `0x` prefix.
    public static func number(_ b: BootBytes) -> UInt64? {
        var i = 0
        var base: UInt64 = 10
        if b.count > 2 && b[0] == 48 && b[1] | 0x20 == 120 { base = 16; i = 2 }
        guard i < b.count else { return nil }
        var v: UInt64 = 0
        while i < b.count {
            guard let d = digit(b[i]), d < base else { return nil }
            let (m, o1) = v.multipliedReportingOverflow(by: base)
            let (s, o2) = m.addingReportingOverflow(d)
            guard !o1, !o2 else { return nil }
            v = s
            i += 1
        }
        return v
    }

    public static func trim(_ b: BootBytes) -> BootBytes {
        var s = 0, e = b.count
        while s < e && (b[s] == 32 || b[s] == 9) { s += 1 }
        while e > s && (b[e - 1] == 32 || b[e - 1] == 9 || b[e - 1] == 13 || b[e - 1] == 10) { e -= 1 }
        return sub(b, s, e)
    }

    /// Splits off the first space-separated word.
    public static func word(_ b: BootBytes) -> (head: BootBytes, rest: BootBytes) {
        let t = trim(b)
        var i = 0
        while i < t.count && t[i] != 32 && t[i] != 9 { i += 1 }
        return (sub(t, 0, i), trim(sub(t, i, t.count)))
    }

    /// Visits each non-empty line that is not a `#` comment.
    public static func forEachLine(_ text: BootBytes, _ body: (BootBytes, BootBytes) -> Void) {
        var start = 0
        while start < text.count {
            var end = start
            while end < text.count && text[end] != 10 { end += 1 }
            let line = trim(sub(text, start, end))
            start = end + 1
            if line.count == 0 || line[0] == 35 { continue }
            let (k, v) = word(line)
            body(k, v)
        }
    }

    /// First value for `key`, or nil when the key is absent.
    public static func value(_ text: BootBytes, _ key: StaticString) -> BootBytes? {
        var found: BootBytes?
        forEachLine(text) { k, v in if found == nil && Bytes.equal(k, key) { found = v } }
        return found
    }

    /// A plain file name inside one directory.
    public static func isFileName(_ b: BootBytes) -> Bool {
        guard b.count > 0, b.count <= 32, b[0] != 46 else { return false }
        var i = 0
        while i < b.count {
            let c = b[i], l = c | 0x20
            guard (c >= 48 && c <= 57) || (l >= 97 && l <= 122) || c == 46 || c == 95 || c == 45 else { return false }
            i += 1
        }
        return true
    }

    public static func isPrintable(_ b: BootBytes) -> Bool {
        var i = 0
        while i < b.count {
            if b[i] < 0x20 || b[i] >= 0x7f { return false }
            i += 1
        }
        return true
    }
}

/// Something the bootloader can start.
public enum BootTarget: UInt8, Equatable {
    case none
    case capture
    case link
    case probe
    case payload
    case slotA
    case slotB
    case setup
    case reboot
    case shutdown
    case exit
    /// The installed system on the partition named in `NEXT.CFG`.
    case disk

    public init(_ name: BootBytes) {
        if Bytes.equal(name, "capture") { self = .capture }
        else if Bytes.equal(name, "link") { self = .link }
        else if Bytes.equal(name, "probe") { self = .probe }
        else if Bytes.equal(name, "payload") { self = .payload }
        else if Bytes.equal(name, "a") { self = .slotA }
        else if Bytes.equal(name, "b") { self = .slotB }
        else if Bytes.equal(name, "setup") { self = .setup }
        else if Bytes.equal(name, "reboot") { self = .reboot }
        else if Bytes.equal(name, "shutdown") { self = .shutdown }
        else if Bytes.equal(name, "exit") { self = .exit }
        else if Bytes.equal(name, "disk") { self = .disk }
        else { self = .none }
    }

    public var name: StaticString {
        switch self {
        case .none: return "none"
        case .capture: return "capture"
        case .link: return "link"
        case .probe: return "probe"
        case .payload: return "payload"
        case .slotA: return "a"
        case .slotB: return "b"
        case .setup: return "setup"
        case .reboot: return "reboot"
        case .shutdown: return "shutdown"
        case .exit: return "exit"
        case .disk: return "disk"
        }
    }

    public var isSlot: Bool { self == .slotA || self == .slotB }
    public var otherSlot: BootTarget { self == .slotA ? .slotB : .slotA }
    public var needsLive: Bool { self == .capture || self == .link }
}

/// `\SWIFTOS\BOOT\MENU.CFG`:
///
///     default capture|link|probe|payload|a|b|disk
///     timeout <seconds>
///     serial                  serve the link protocol on UEFI serial ports
///     installed               this loader lives on the machine's own disk
///     root <guid>             unique GUID of the data partition
///     control <guid>          unique GUID of the control partition
public struct BootMenuConfig {
    public var preferred = BootTarget.capture
    public var timeoutSeconds: UInt64 = 8
    public var serial = false
    public var installed = false
    public var root = StorageGUID()
    public var control = StorageGUID()

    public init(_ text: BootBytes) {
        var preferred = self.preferred, timeout = timeoutSeconds, serial = false
        var installed = false, root = StorageGUID(), control = StorageGUID()
        BootText.forEachLine(text) { k, v in
            if Bytes.equal(k, "installed") { installed = true }
            else if Bytes.equal(k, "root") { root = StorageGUID(text: v) ?? StorageGUID() }
            else if Bytes.equal(k, "control") { control = StorageGUID(text: v) ?? StorageGUID() }
            else if Bytes.equal(k, "default") {
                let t = BootTarget(v)
                if t != .none { preferred = t }
            } else if Bytes.equal(k, "timeout"), let n = BootText.number(v) {
                timeout = min(n, 600)
            } else if Bytes.equal(k, "serial") {
                serial = true
            }
        }
        self.preferred = preferred
        timeoutSeconds = timeout
        self.serial = serial
        self.installed = installed; self.root = root; self.control = control
    }
}

/// Persistent boot state in `\SWIFTOS\BOOT\STATE.CFG`.
///
///     active a|b|none     the confirmed slot
///     once <target>       started on the next boot only
///     trial a|b|none      the slot most recently started on trial
///     failed a|b|none     a slot that did not come back
public struct BootState: Equatable {
    public var active = BootTarget.none
    public var once = BootTarget.none
    public var trial = BootTarget.none
    public var failed = BootTarget.none

    public init() {}

    public init(_ text: BootBytes) {
        func slot(_ k: StaticString) -> BootTarget {
            let t = BootTarget(BootText.value(text, k) ?? BootText.empty)
            return t.isSlot ? t : .none
        }
        active = slot("active")
        trial = slot("trial")
        failed = slot("failed")
        once = BootTarget(BootText.value(text, "once") ?? BootText.empty)
    }

    public func write(to w: inout TextWriter) {
        w.text("active "); w.line(active.name)
        w.text("once "); w.line(once.name)
        w.text("trial "); w.line(trial.name)
        w.text("failed "); w.line(failed.name)
    }

    public struct Choice: Equatable {
        public var target: BootTarget
        /// True when the choice came from a one-shot request.
        public var immediate: Bool
    }

    /// Consumes any one-shot request and picks what to start. The caller
    /// must persist the updated state before starting the target, so a
    /// payload that hangs is not started again.
    public mutating func choose(preferred: BootTarget, hasLive: Bool, hasA: Bool, hasB: Bool,
                                fallback: BootTarget = .capture) -> Choice {
        func present(_ t: BootTarget) -> Bool {
            switch t {
            case .slotA: return hasA
            case .slotB: return hasB
            case .capture, .link: return hasLive
            case .none, .payload: return false
            default: return true
            }
        }
        // A trial that was never confirmed did not prove itself.
        if trial.isSlot && trial != active { failed = trial }
        trial = .none
        if active.isSlot && !present(active) { active = .none }

        var wanted = once
        once = .none
        if wanted == .payload { wanted = active }
        if present(wanted) {
            if wanted.isSlot && wanted != active {
                trial = wanted
                if failed == wanted { failed = .none }
            }
            return Choice(target: wanted, immediate: true)
        }
        var target = preferred == .payload ? active : preferred
        if !present(target) { target = hasLive ? fallback : .probe }
        return Choice(target: target, immediate: false)
    }

    /// Marks a slot good. Returns false if it is not installed.
    public mutating func confirm(_ slot: BootTarget) -> Bool {
        guard slot.isSlot else { return false }
        active = slot
        if trial == slot { trial = .none }
        if failed == slot { failed = .none }
        return true
    }
}

public struct BootFile {
    public var name = BootText.empty
    public var digest = BootText.empty
    public var isPresent: Bool { name.count > 0 }
    public init() {}
}

public enum BootTreePolicy: UInt8 { case auto, none }

/// `\SWIFTOS\BOOT\<A|B>\SLOT.CFG`:
///
///     name <label>
///     image <file> <sha256>
///     initrd <file> <sha256>
///     dtb <file> <sha256>
///     args <command line>
///     tree auto|none          use the detected board tree when no dtb is given
///     load <address>          physical address for a raw image
///     entry <offset>          entry offset inside a raw image
///     mmu on|off              leave firmware's MMU setup on for raw entry
///     return link|reset       let a SwiftOS kernel hand its log to the USB link
public struct BootSlotConfig {
    public var label = BootText.empty
    public var image = BootFile()
    public var initrd = BootFile()
    public var dtb = BootFile()
    public var args = BootText.empty
    public var tree = BootTreePolicy.none
    public var load: UInt64?
    public var entry: UInt64 = 0
    public var keepMMU = false
    public var returnToLink = false

    public init() {}

    /// Rejects unknown keys and malformed values, so a typo cannot silently
    /// change how a payload is started.
    public init?(_ text: BootBytes) {
        var c = BootSlotConfig()
        var ok = true
        func file(_ v: BootBytes) -> BootFile {
            var f = BootFile()
            let (n, d) = BootText.word(v)
            if BootText.isFileName(n) && d.count == 64 { f.name = n; f.digest = d } else { ok = false }
            return f
        }
        BootText.forEachLine(text) { k, v in
            if Bytes.equal(k, "name") { c.label = BootText.sub(v, 0, min(v.count, 48)) }
            else if Bytes.equal(k, "image") { c.image = file(v) }
            else if Bytes.equal(k, "initrd") { c.initrd = file(v) }
            else if Bytes.equal(k, "dtb") { c.dtb = file(v) }
            else if Bytes.equal(k, "args") {
                if v.count <= 1536 && BootText.isPrintable(v) { c.args = v } else { ok = false }
            }
            else if Bytes.equal(k, "tree") {
                if Bytes.equal(v, "auto") { c.tree = .auto } else if Bytes.equal(v, "none") { c.tree = .none } else { ok = false }
            }
            else if Bytes.equal(k, "load") { c.load = BootText.number(v); if c.load == nil { ok = false } }
            else if Bytes.equal(k, "entry") { if let n = BootText.number(v) { c.entry = n } else { ok = false } }
            else if Bytes.equal(k, "mmu") {
                if Bytes.equal(v, "on") { c.keepMMU = true } else if Bytes.equal(v, "off") { c.keepMMU = false } else { ok = false }
            }
            else if Bytes.equal(k, "return") {
                if Bytes.equal(v, "link") { c.returnToLink = true } else if Bytes.equal(v, "reset") { c.returnToLink = false } else { ok = false }
            }
            else { ok = false }
        }
        guard ok, c.image.isPresent else { return nil }
        self = c
    }
}
