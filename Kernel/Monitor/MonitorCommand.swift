enum MonitorCommand: UInt8, Equatable {
    case empty
    case help
    case uname
    case status
    case clear
    case about
    case uptime
    case dns
    case devices
    case unknown

    static func parse(_ bytes: UnsafeBufferPointer<UInt8>) -> MonitorCommand {
        if bytes.isEmpty { return .empty }
        if equals(bytes, "HELP") { return .help }
        if equals(bytes, "UNAME") { return .uname }
        if equals(bytes, "STATUS") { return .status }
        if equals(bytes, "CLEAR") { return .clear }
        if equals(bytes, "ABOUT") { return .about }
        if equals(bytes, "UPTIME") { return .uptime }
        if equals(bytes, "DEVICES") { return .devices }
        if dnsHostnameRange(bytes) != nil { return .dns }
        return .unknown
    }

    /// Returns scalar bounds only; the command buffer is consumed immediately
    /// by the resolver, which copies its hostname into owned inline storage.
    static func dnsHostnameRange(
        _ bytes: UnsafeBufferPointer<UInt8>
    ) -> (offset: Int, byteCount: Int)? {
        guard bytes.count > 4,
              uppercase(bytes[0]) == 68,
              uppercase(bytes[1]) == 78,
              uppercase(bytes[2]) == 83,
              bytes[3] == 32
        else {
            return nil
        }

        var offset = 4
        while offset < bytes.count, bytes[offset] == 32 {
            offset += 1
        }
        guard offset < bytes.count else { return nil }

        var index = offset
        while index < bytes.count {
            guard bytes[index] != 32 else { return nil }
            index += 1
        }
        return (offset: offset, byteCount: bytes.count - offset)
    }

    @inline(__always)
    private static func uppercase(_ byte: UInt8) -> UInt8 {
        byte >= 97 && byte <= 122 ? byte - 32 : byte
    }

    private static func equals(
        _ bytes: UnsafeBufferPointer<UInt8>,
        _ expected: StaticString
    ) -> Bool {
        expected.withUTF8Buffer { expectedBytes in
            guard bytes.count == expectedBytes.count else {
                return false
            }
            var index = 0
            while index < bytes.count {
                let byte = uppercase(bytes[index])
                if byte != expectedBytes[index] {
                    return false
                }
                index += 1
            }
            return true
        }
    }
}
