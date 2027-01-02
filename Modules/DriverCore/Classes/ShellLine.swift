/// Either of two kinds of device behind one type, so that one namespace
/// can hold volumes from both.
public enum VolumeEitherDisk<A: StorageDriver, B: StorageDriver>: StorageDriver {
    case first(UnsafeMutablePointer<A>)
    case second(UnsafeMutablePointer<B>)

    public var geometry: StorageGeometry {
        switch self {
        case .first(let d): return d.pointee.geometry
        case .second(let d): return d.pointee.geometry
        }
    }
    public func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        switch self {
        case .first(let d): return d.pointee.read(lba, into: out)
        case .second(let d): return d.pointee.read(lba, into: out)
        }
    }
    public func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        switch self {
        case .first(let d): return d.pointee.write(lba, from: data)
        case .second(let d): return d.pointee.write(lba, from: data)
        }
    }
    public func flush() -> DriverStatus {
        switch self {
        case .first(let d): return d.pointee.flush()
        case .second(let d): return d.pointee.flush()
        }
    }
    public func health() -> StorageHealth? {
        switch self {
        case .first(let d): return d.pointee.health()
        case .second(let d): return d.pointee.health()
        }
    }
}

/// Edits one typed command line and remembers earlier ones.
public struct ShellLine {
    public enum Event: Equatable {
        case none
        /// One character was added at the end.
        case added(UInt8)
        /// This many characters were removed from the end.
        case erased(Int)
        /// `erased` characters were replaced by the whole line.
        case replaced(Int)
        case submit
        case clearScreen
    }

    let line: UnsafeMutableRawBufferPointer
    let done: UnsafeMutableRawBufferPointer
    let past: UnsafeMutableRawBufferPointer
    let lengths: UnsafeMutableBufferPointer<Int>
    public private(set) var count = 0
    var doneCount = 0
    var stored = 0, newest = 0
    /// How far back the shown line is; 0 is the line being typed.
    var back = 0

    public static var width: Int { 240 }
    public static var depth: Int { 32 }
    public static var memoryBytes: Int { width * (depth + 2) + depth * 8 + 64 }

    public init?(memory: UnsafeMutableRawBufferPointer) {
        var a = StorageArena(memory)
        line = a.bytes(Self.width); done = a.bytes(Self.width); past = a.bytes(Self.width * Self.depth)
        lengths = a.table(Int.self, Self.depth)
        guard !a.exhausted else { return nil }
        var i = 0
        while i < Self.depth { lengths[i] = 0; i += 1 }
    }

    public var text: UnsafeRawBufferPointer { Bytes.frozen(line, count) }
    /// The line last submitted.
    public var submitted: UnsafeRawBufferPointer { Bytes.frozen(done, doneCount) }

    func slot(_ n: Int) -> Int { (newest - (n - 1) + Self.depth) % Self.depth }
    func entry(_ n: Int) -> UnsafeRawBufferPointer { Bytes.part(Bytes.frozen(past), slot(n) * Self.width, lengths[slot(n)]) }

    mutating func show(_ n: Int) -> Event {
        let old = count
        back = n
        let e = n == 0 ? Bytes.empty : entry(n)
        Bytes.copy(e, into: line); count = e.count
        return .replaced(old)
    }

    public mutating func feed(_ key: InputKey, _ c: UInt8 = 0) -> Event {
        switch key {
        case .enter:
            var s = 0, e = count
            while s < e && line[s] == 32 { s += 1 }
            while e > s && line[e - 1] == 32 { e -= 1 }
            let t = Bytes.part(Bytes.frozen(line), s, e - s)
            Bytes.copy(t, into: done); doneCount = t.count
            if t.count > 0 && (stored == 0 || !Bytes.equal(entry(1), t)) {
                newest = (newest + 1) % Self.depth
                Bytes.copy(t, into: past, at: newest * Self.width)
                lengths[newest] = t.count
                stored = min(stored + 1, Self.depth)
            }
            count = 0; back = 0
            return .submit
        case .backspace:
            guard count > 0 else { return .none }
            count -= 1
            return .erased(1)
        case .escape: return erase(count)
        case .up: return back < stored ? show(back + 1) : .none
        case .down: return back > 0 ? show(back - 1) : .none
        case .character:
            switch c {
            case 3: return erase(count)
            case 21: return erase(count)
            case 12: return .clearScreen
            case 8, 127: return feed(.backspace)
            case 23:
                var n = count
                while n > 0 && line[n - 1] == 32 { n -= 1 }
                while n > 0 && line[n - 1] != 32 { n -= 1 }
                return erase(count - n)
            case 32..<127:
                guard count < Self.width else { return .none }
                line[count] = c; count += 1
                return .added(c)
            default: return .none
            }
        default: return .none
        }
    }

    mutating func erase(_ n: Int) -> Event {
        guard n > 0 else { return .none }
        count -= n
        return .erased(n)
    }

    /// Offset where the last `lines` lines of `text` begin.
    public static func tail(_ text: UnsafeRawBufferPointer, lines: Int) -> Int {
        var i = text.count, seen = 0
        if i > 0 && text[i - 1] == 10 { i -= 1 }
        while i > 0 {
            if text[i - 1] == 10 { seen += 1; if seen >= lines { return i } }
            i -= 1
        }
        return 0
    }
}

public extension VolumeTime {
    /// Writes `2027-01-01 20:19:00 UTC`.
    static func write(_ t: UInt64, to w: inout TextWriter) {
        let c = civil(t)
        func two(_ v: Int, _ sep: UInt8) { w.byte(sep); w.byte(UInt8(48 + v / 10)); w.byte(UInt8(48 + v % 10)) }
        w.decimal(UInt64(c.year)); two(c.month, 45); two(c.day, 45)
        two(c.hour, 32); two(c.minute, 58); two(c.second, 58); w.text(" UTC")
    }
}

public extension VolumeTime {
    /// Parses seconds since 1970 or `2027-01-01 20:19[:00]`, in UTC.
    static func parse(_ t: UnsafeRawBufferPointer) -> UInt64? {
        if let n = InstallRecord.number(t) { return n >= 946_684_800 && n < 4_102_444_800 ? n : nil }
        guard t.count == 16 || t.count == 19, t[4] == 45, t[7] == 45, t[10] == 32 || t[10] == 84, t[13] == 58 else { return nil }
        func f(_ o: Int, _ n: Int = 2) -> Int? { InstallRecord.number(Bytes.part(t, o, n)).map { Int($0) } }
        guard let y = f(0, 4), let m = f(5), let d = f(8), let h = f(11), let mi = f(14) else { return nil }
        var s = 0
        if t.count == 19 { guard t[16] == 58, let v = f(17) else { return nil }; s = v }
        guard y >= 2000, y < 2100, m >= 1, m <= 12, d >= 1, d <= 31, h < 24, mi < 60, s < 60 else { return nil }
        let v = UInt64(days(y, m, d) * 86400 + h * 3600 + mi * 60 + s)
        return civil(v).day == d ? v : nil
    }
}

public extension InputKeystroke {
    /// A keystroke that did not come from a keyboard.
    static func synthetic(_ key: InputKey, _ c: UInt8 = 0) -> InputKeystroke {
        InputKeystroke(key: key, character: c, usage: 0, modifiers: InputModifiers(), repeated: false)
    }
}
