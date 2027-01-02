public enum ConsoleCommand: UInt8 {
    case none, hello, log, status, done, reset, off, follow, unknown
}

/// Line commands from a development computer attached to the kernel's
/// serial console. Replies that carry data are framed as
/// `SWK1 LENGTH\n` followed by that many bytes.
public struct ConsoleSession {
    var line = InlineArray<64, UInt8>(repeating: 0)
    var count = 0
    var overflow = false

    public init() {}

    /// Feeds one byte. Returns a command at the end of a line.
    public mutating func feed(_ b: UInt8) -> ConsoleCommand {
        if b != 10 && b != 13 {
            if count < 64 { line[count] = b; count += 1 } else { overflow = true }
            return .none
        }
        defer { count = 0; overflow = false }
        if overflow { return .unknown }
        if count == 0 { return .none }
        if matches("hello") { return .hello }
        if matches("log") { return .log }
        if matches("status") { return .status }
        if matches("done") { return .done }
        if matches("reset") { return .reset }
        if matches("off") { return .off }
        if matches("follow") { return .follow }
        return .unknown
    }

    private func matches(_ s: StaticString) -> Bool {
        let t = Bytes.view(s)
        guard t.count == count else { return false }
        var i = 0
        while i < count { if line[i] != t[i] { return false }; i += 1 }
        return true
    }

    public static func header(_ length: Int, _ w: inout TextWriter) {
        w.text("SWK1 "); w.decimal(UInt64(max(length, 0))); w.byte(10)
    }
}
