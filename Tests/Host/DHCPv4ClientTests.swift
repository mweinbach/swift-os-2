@main
struct DHCPv4ClientTests {
    private static let clientMAC = MACAddress(2, 0, 0, 0, 0, 0x10)
    private static let transaction: UInt32 = 0x0bad_1ea5
    private static let offeredAddress = IPv4Address(10, 16, 0, 22)
    private static let serverAddress = IPv4Address(10, 16, 0, 1)
    private static let subnetMask = IPv4Address(255, 255, 255, 0)

    static func main() {
        decodesFileOverloadedOptionsAndTimers()
        decodesServerNameOverloadedOptions()
        combinesMainFileAndServerNameOptions()
        rejectsInvalidAndRepeatedOverloadSelectors()
        rejectsMalformedAndUnterminatedOverloadedFields()
        rejectsDuplicateSemanticOptionsAcrossFields()
        print("DHCPv4 client option overload: 6 groups passed")
    }

    private static func decodesFileOverloadedOptionsAndTimers() {
        var client = makeClient()
        let fileOptions = messageTypeOption(.offer)
            + addressOption(54, serverAddress)
            + addressOption(1, subnetMask)
            + uint32Option(51, 120)
            + uint32Option(58, 30)
            + uint32Option(59, 90)
            + [255]
        let offer = makeReply(
            mainOptions: [52, 1, 1, 255],
            fileOptions: fileOptions
        )
        let offerResult = offer.withUnsafeBytes {
            client.receive($0, nowTicks: 10)
        }
        guard case .offered(let selectedOffer) = offerResult,
              selectedOffer.address == offeredAddress,
              selectedOffer.serverIdentifier == serverAddress,
              selectedOffer.subnetMask == subnetMask,
              selectedOffer.leaseDurationSeconds == 120,
              selectedOffer.renewalTimeSeconds == 30,
              selectedOffer.rebindingTimeSeconds == 90
        else {
            fail("valid BOOTP file-field DHCP options were not decoded")
        }

        let acknowledgementOptions = messageTypeOption(.acknowledgement)
            + addressOption(54, serverAddress)
            + uint32Option(51, 240)
            + uint32Option(58, 60)
            + uint32Option(59, 180)
            + [255]
        let acknowledgement = makeReply(
            mainOptions: [52, 1, 1, 255],
            fileOptions: acknowledgementOptions
        )
        let acknowledgementResult = acknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 11)
        }
        guard case .bound(let lease) = acknowledgementResult,
              lease.serverIdentifier == serverAddress,
              lease.subnetMask == subnetMask,
              lease.leaseDurationSeconds == 240,
              lease.renewalTimeSeconds == 60,
              lease.rebindingTimeSeconds == 180
        else {
            fail("valid file-overloaded DHCP ACK did not bind its lease")
        }
    }

    private static func decodesServerNameOverloadedOptions() {
        var client = makeClient()
        let serverNameOptions = messageTypeOption(.offer)
            + addressOption(54, serverAddress)
            + addressOption(1, subnetMask)
            + [255]
        let packet = makeReply(
            mainOptions: [52, 1, 2, 255],
            fileOptions: [53, 1, 99],
            serverNameOptions: serverNameOptions
        )
        let result = packet.withUnsafeBytes {
            client.receive($0, nowTicks: 1)
        }
        guard case .offered(let offer) = result,
              offer.serverIdentifier == serverAddress,
              offer.subnetMask == subnetMask
        else {
            fail("valid BOOTP server-name DHCP options were not decoded")
        }
    }

    private static func combinesMainFileAndServerNameOptions() {
        var client = makeClient()
        let mainOptions = [UInt8](arrayLiteral: 52, 1, 3)
            + messageTypeOption(.offer)
            + [255]
        let fileOptions = addressOption(54, serverAddress)
            + uint32Option(51, 120)
            + [255]
        let serverNameOptions = addressOption(1, subnetMask)
            + addressOption(3, serverAddress)
            + uint32Option(58, 30)
            + uint32Option(59, 90)
            + [255]
        let packet = makeReply(
            mainOptions: mainOptions,
            fileOptions: fileOptions,
            serverNameOptions: serverNameOptions
        )
        let result = packet.withUnsafeBytes {
            client.receive($0, nowTicks: 2)
        }
        guard case .offered(let offer) = result,
              offer.serverIdentifier == serverAddress,
              offer.subnetMask == subnetMask,
              offer.router == serverAddress,
              offer.leaseDurationSeconds == 120,
              offer.renewalTimeSeconds == 30,
              offer.rebindingTimeSeconds == 90
        else {
            fail("DHCP options were not combined across all three option areas")
        }
    }

    private static func rejectsInvalidAndRepeatedOverloadSelectors() {
        let validSuffix = messageTypeOption(.offer)
            + addressOption(54, serverAddress)
            + [255]
        let invalidPackets: [([UInt8], [UInt8], [UInt8], String)] = [
            (
                [52, 1, 0] + validSuffix,
                [],
                [],
                "zero-valued DHCP option-overload selector was accepted"
            ),
            (
                [52, 1, 4] + validSuffix,
                [],
                [],
                "out-of-range DHCP option-overload selector was accepted"
            ),
            (
                [52, 2, 1, 2] + validSuffix,
                [],
                [],
                "multi-byte DHCP option-overload selector was accepted"
            ),
            (
                [52, 1, 1, 52, 1, 1, 255],
                validSuffix,
                [],
                "duplicate DHCP option-overload selectors were accepted"
            ),
            (
                [52, 1, 1, 255],
                [52, 1, 2] + validSuffix,
                [],
                "recursive file-field DHCP option overload was accepted"
            ),
            (
                [52, 1, 2, 255],
                [],
                [52, 1, 1] + validSuffix,
                "recursive server-name DHCP option overload was accepted"
            ),
        ]
        for (main, file, serverName, message) in invalidPackets {
            expectMalformed(
                makeReply(
                    mainOptions: main,
                    fileOptions: file,
                    serverNameOptions: serverName
                ),
                message
            )
        }
    }

    private static func rejectsMalformedAndUnterminatedOverloadedFields() {
        let validMain = [UInt8](arrayLiteral: 52, 1, 1, 255)
        let truncatedFile = [UInt8](repeating: 0, count: 127) + [53]
        expectMalformed(
            makeReply(mainOptions: validMain, fileOptions: truncatedFile),
            "truncated option at the file-field boundary was accepted"
        )

        let overrunFile = [UInt8](repeating: 0, count: 126) + [53, 4]
        expectMalformed(
            makeReply(mainOptions: validMain, fileOptions: overrunFile),
            "DHCP option crossed the file-field boundary into the cookie"
        )

        expectMalformed(
            makeReply(mainOptions: validMain, fileOptions: []),
            "unterminated overloaded DHCP file field was accepted"
        )

        let unterminatedServerName = [UInt8](repeating: 0, count: 64)
        expectMalformed(
            makeReply(
                mainOptions: [52, 1, 2, 255],
                serverNameOptions: unterminatedServerName
            ),
            "unterminated overloaded DHCP server-name field was accepted"
        )

        expectMalformed(
            makeReply(
                mainOptions: [52, 1, 1],
                fileOptions: messageTypeOption(.offer)
                    + addressOption(54, serverAddress)
                    + [255]
            ),
            "missing main DHCP option terminator was accepted"
        )
    }

    private static func rejectsDuplicateSemanticOptionsAcrossFields() {
        let main = [UInt8](arrayLiteral: 52, 1, 3)
            + messageTypeOption(.offer)
            + [255]
        let duplicateMessageType = messageTypeOption(.offer)
            + addressOption(54, serverAddress)
            + [255]
        expectMalformed(
            makeReply(
                mainOptions: main,
                fileOptions: duplicateMessageType,
                serverNameOptions: [255]
            ),
            "duplicate DHCP message types across overloaded areas were accepted"
        )

        let duplicatedServer = addressOption(54, serverAddress) + [255]
        expectMalformed(
            makeReply(
                mainOptions: main,
                fileOptions: duplicatedServer,
                serverNameOptions: duplicatedServer
            ),
            "duplicate DHCP server identifiers across option areas were accepted"
        )

        let duplicatedTimer = uint32Option(58, 30)
            + addressOption(54, serverAddress)
            + uint32Option(51, 120)
            + [255]
        expectMalformed(
            makeReply(
                mainOptions: main,
                fileOptions: duplicatedTimer,
                serverNameOptions: uint32Option(58, 31) + [255]
            ),
            "duplicate DHCP renewal timers across option areas were accepted"
        )
    }

    private static func makeClient() -> DHCPv4Client {
        var client = DHCPv4Client(
            hardwareAddress: clientMAC,
            transactionIdentifier: transaction,
            retryPolicy: DHCPv4RetryPolicy(
                initialRetryTicks: 10,
                maximumRetryTicks: 40
            )
        )
        client.start(nowTicks: 0)
        return client
    }

    private static func makeReply(
        mainOptions: [UInt8],
        fileOptions: [UInt8] = [],
        serverNameOptions: [UInt8] = []
    ) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 300)
        packet[0] = 2
        packet[1] = 1
        packet[2] = 6
        packet.withUnsafeMutableBytes { output in
            expect(NetworkWire.writeUInt32BE(transaction, to: output, at: 4),
                   "test DHCP transaction write")
            expect(offeredAddress.encode(to: output, at: 16),
                   "test DHCP yiaddr write")
            expect(serverAddress.encode(to: output, at: 20),
                   "test DHCP siaddr write")
            expect(clientMAC.encode(to: output, at: 28),
                   "test DHCP client hardware write")
            expect(NetworkWire.writeUInt32BE(0x6382_5363, to: output, at: 236),
                   "test DHCP cookie write")
        }
        copy(mainOptions, into: &packet, offset: 240, maximum: 60)
        copy(fileOptions, into: &packet, offset: 108, maximum: 128)
        copy(serverNameOptions, into: &packet, offset: 44, maximum: 64)
        return packet
    }

    private static func messageTypeOption(_ type: DHCPv4MessageType) -> [UInt8] {
        [53, 1, type.rawValue]
    }

    private static func addressOption(
        _ code: UInt8,
        _ address: IPv4Address
    ) -> [UInt8] {
        [code, 4, address.octet0, address.octet1, address.octet2, address.octet3]
    }

    private static func uint32Option(_ code: UInt8, _ value: UInt32) -> [UInt8] {
        [
            code,
            4,
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value),
        ]
    }

    private static func copy(
        _ source: [UInt8],
        into destination: inout [UInt8],
        offset: Int,
        maximum: Int
    ) {
        expect(source.count <= maximum, "test DHCP options exceeded their field")
        var index = 0
        while index < source.count {
            destination[offset + index] = source[index]
            index += 1
        }
    }

    private static func expectMalformed(_ packet: [UInt8], _ message: String) {
        var client = makeClient()
        let result = packet.withUnsafeBytes {
            client.receive($0, nowTicks: 1)
        }
        expect(result == .rejected(.malformedOptions), message)
        expect(client.phase == .selecting,
               "malformed DHCP option overload changed the client state")
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        if !condition() { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        fatalError(message)
    }
}
