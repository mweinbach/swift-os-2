@main
struct MonitorCommandTests {
    static func main() {
        expect(parse("") == .empty, "empty command")
        expect(parse("help") == .help, "lowercase help")
        expect(parse("UNAME") == .uname, "uppercase uname")
        expect(parse("StAtUs") == .status, "mixed-case status")
        expect(parse("clear") == .clear, "clear")
        expect(parse("about") == .about, "about")
        expect(parse("uptime") == .uptime, "uptime")
        expect(parse("devices") == .devices, "devices")
        expect(parse("DNS swiftos.test") == .dns, "uppercase DNS command")
        expect(parse("dNs SwIfToS.TeSt.") == .dns,
               "case-insensitive DNS command preserved hostname bytes")
        expect(parse("dns   swiftos.test") == .dns,
               "DNS command rejected repeated argument separators")
        expect(parse("dns") == .unknown, "DNS command without hostname")
        expect(parse("dns ") == .unknown, "DNS command with empty hostname")
        expect(parse("dns swiftos.test ") == .unknown,
               "DNS command accepted trailing hostname whitespace")
        expect(parse("dns one.test two.test") == .unknown,
               "DNS command accepted multiple hostnames")
        expect(parse("dnsx swiftos.test") == .unknown,
               "DNS prefix matched a different monitor command")
        expectDNSArgument("dNs   SwIfToS.TeSt.", "SwIfToS.TeSt.")
        expect(parse("help ") == .unknown, "trailing bytes")
        expect(parse("nope") == .unknown, "unknown")
        print("monitor command host tests: 19 passed")
    }

    private static func parse(_ command: String) -> MonitorCommand {
        let bytes = Array(command.utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            MonitorCommand.parse(buffer)
        }
    }

    private static func expectDNSArgument(_ command: String, _ expected: String) {
        let bytes = Array(command.utf8)
        let argument = bytes.withUnsafeBufferPointer { buffer -> [UInt8]? in
            guard let range = MonitorCommand.dnsHostnameRange(buffer) else {
                return nil
            }
            return Array(bytes[range.offset..<range.offset + range.byteCount])
        }
        expect(argument == Array(expected.utf8),
               "DNS argument range did not preserve exact hostname bytes")
    }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fatalError(message)
    }
}
