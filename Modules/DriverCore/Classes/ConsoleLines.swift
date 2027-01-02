/// Longer console lines, optionally followed by raw bytes:
/// `+LENGTH COMMAND\n` announces LENGTH bytes after the newline.
public struct ConsoleLines {
    public enum Event { case none, line, rejected }

    let lines: UnsafeMutableRawBufferPointer
    let data: UnsafeMutableRawBufferPointer
    var count = 0, start = 0, length = 0
    var wanted = 0, got = 0
    var overflow = false, collecting = false

    public init(lines: UnsafeMutableRawBufferPointer, data: UnsafeMutableRawBufferPointer) {
        self.lines = lines; self.data = data
    }

    public var text: UnsafeRawBufferPointer { Bytes.part(Bytes.frozen(lines), start, length) }
    public var payload: UnsafeRawBufferPointer { Bytes.frozen(data, got) }
    /// Raw bytes still expected.
    public var missing: Int { collecting ? wanted - got : 0 }

    /// The first word of the line and what follows it.
    public var word: UnsafeRawBufferPointer { Bytes.part(text, 0, split) }
    public var rest: UnsafeRawBufferPointer {
        let t = text
        var i = split
        while i < t.count && t[i] == 32 { i += 1 }
        return Bytes.rest(t, from: i)
    }
    var split: Int {
        let t = text
        var i = 0
        while i < t.count && t[i] != 32 { i += 1 }
        return i
    }

    /// Drops a command whose data stopped arriving.
    public mutating func abandon() { collecting = false; wanted = 0; got = 0; count = 0; overflow = false }

    /// Consumes bytes up to the end of one command.
    public mutating func feed(_ b: UnsafeRawBufferPointer) -> (used: Int, event: Event) {
        var i = 0
        while i < b.count {
            if collecting {
                let n = min(b.count - i, wanted - got)
                _ = Bytes.move(Bytes.part(b, i, n), into: data, at: got)
                got += n; i += n
                if got == wanted { collecting = false; return (i, .line) }
                continue
            }
            let c = b[i]
            i += 1
            if c != 10 && c != 13 {
                if count < lines.count { lines[count] = c; count += 1 } else { overflow = true }
                continue
            }
            let n = count, long = overflow
            count = 0; overflow = false
            if long { return (i, .rejected) }
            if n == 0 { continue }
            start = 0; length = n; wanted = 0; got = 0
            guard lines[0] == 43 else { return (i, .line) }
            var k = 1, size = 0
            while k < n && lines[k] >= 48 && lines[k] <= 57 && size <= data.count {
                size = size * 10 + Int(lines[k] - 48); k += 1
            }
            guard size <= data.count, k > 1, k + 1 < n, lines[k] == 32 else { return (i, .rejected) }
            start = k + 1; length = n - start; wanted = size
            if size == 0 { return (i, .line) }
            collecting = true
        }
        return (i, .none)
    }
}
