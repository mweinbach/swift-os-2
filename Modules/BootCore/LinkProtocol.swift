import SwiftOSDriverCore

/// The SwiftOS link protocol, spoken over USB serial, TCP, and UEFI serial.
///
///     request   SWL1 <length> <command> [arguments]\n<length bytes>
///     reply     OK <length>\n<length bytes>
///               ERR <length>\n<message>
///
/// A line without the `SWL1` prefix is a typed command from a terminal. It
/// carries no payload and gets plain text back.
public enum LinkProtocol {
    public static var tcpPort: UInt16 { 0x5357 }
    public static var discoveryPort: UInt16 { 0x5358 }
    public static var fastbootPort: UInt16 { 5554 }
    public static var maximumLine: Int { 4096 }
    public static var maximumPayload: UInt64 { 1 << 30 }
    public static var discoveryQuery: StaticString { "SWL1?" }
    public static var discoveryReply: StaticString { "SWL1!" }
}

public struct LinkRequest {
    public var framed: Bool
    public var length: Int
    public var command: BootBytes
    public var arguments: BootBytes
    /// Command and arguments together.
    public var line: BootBytes

    public init?(_ raw: BootBytes) {
        let text = BootText.trim(raw)
        guard text.count > 0, text.count <= LinkProtocol.maximumLine, BootText.isPrintable(text) else { return nil }
        var rest = text
        framed = false
        length = 0
        let first = BootText.word(text)
        if Bytes.equal(first.head, "SWL1") {
            let second = BootText.word(first.rest)
            guard let n = BootText.number(second.head), n <= LinkProtocol.maximumPayload else { return nil }
            framed = true
            length = Int(n)
            rest = second.rest
        }
        let (c, a) = BootText.word(rest)
        guard c.count > 0 else { return nil }
        command = c
        arguments = a
        line = rest
    }

    public func `is`(_ name: StaticString) -> Bool { Bytes.equal(command, name) }

    /// Commands answered before the peer proves it holds the key.
    public var isPublic: Bool {
        length == 0 && (self.is("hello") || self.is("auth") || self.is("help") || self.is("ping"))
    }
}

public extension TextWriter {
    mutating func linkHeader(ok: Bool, length: Int) {
        text(ok ? "OK " : "ERR ")
        decimal(UInt64(length))
        byte(10)
    }
}

/// Accumulates one line from a byte stream.
public struct LinkLine {
    let storage: UnsafeMutableRawBufferPointer
    public private(set) var count = 0
    public private(set) var overflow = false

    public init(storage: UnsafeMutableRawBufferPointer) { self.storage = storage }

    public var bytes: BootBytes { BootBytes(start: storage.baseAddress, count: count) }

    /// Returns true when `b` completes a line.
    public mutating func push(_ b: UInt8) -> Bool {
        if b == 10 { return true }
        // Terminals end typed lines with a carriage return.
        if b == 13 { return count > 0 && !Bytes.hasPrefix(bytes, "SWL1") }
        if b == 8 || b == 127 {
            if count > 0 { count -= 1 }
            return false
        }
        if count < storage.count { storage[count] = b; count += 1 } else { overflow = true }
        return false
    }

    public mutating func reset() { count = 0; overflow = false }
}

/// Challenge-response proof that the peer holds the link key:
/// SHA-256 over the key followed by the challenge, in hexadecimal.
public enum LinkAuth {
    public static func verify(key: BootBytes, challenge: BootBytes, response: BootBytes,
                              scratch: UnsafeMutableRawBufferPointer) -> Bool {
        let n = key.count + challenge.count
        guard key.count >= 16, challenge.count >= 16, n <= scratch.count else { return false }
        Bytes.copy(key, into: scratch)
        Bytes.copy(challenge, into: scratch, at: key.count)
        let ok = BootDigest.matches(BootBytes(start: scratch.baseAddress, count: n), hex: response)
        Bytes.wipe(UnsafeMutableRawBufferPointer(rebasing: scratch[0..<n]))
        return ok
    }
}
