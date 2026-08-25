@main
struct TCPCodecTests {
    private static let localAddress = IPv4Address(192, 0, 2, 10)
    private static let remoteAddress = IPv4Address(198, 51, 100, 20)
    private static let attackerAddress = IPv4Address(203, 0, 113, 30)
    private static let localPort: UInt16 = 7
    private static let remotePort: UInt16 = 40_007
    private static let retryPolicy = TCPConnectionRetryPolicy(
        initialRetryTicks: 10,
        maximumRetryTicks: 40,
        maximumRetries: 3,
        timeWaitTicks: 30
    )

    static func main() {
        validatesReferenceWireLayoutAndChecksum()
        roundTripsOddPayloadAndIPv4Composition()
        rejectsInvalidHeadersFlagsPortsAndChecksums()
        validatesOptionGrammarAndNegotiation()
        comparesSequencesAcrossRollover()
        completesActiveOpenAndOwnsRetransmissionBytes()
        completesPassiveOpenPinsFourTupleAndEchoes()
        acknowledgesOrderedDuplicateAndOverlappingData()
        handlesPartialAcknowledgementsAndPeerWindows()
        preservesQueuedTransmissionDuringInboundDelivery()
        enforcesReceiveWindowAndPostFinishOrdering()
        completesActiveAndSimultaneousClose()
        completesPassiveCloseAndValidatesResets()
        boundsRetriesAcrossCounterRollover()
        validatesApplicationBoundsAndStateTransitions()
        print("TCP codec and bounded transport: 15 groups passed")
    }

    private static func validatesReferenceWireLayoutAndChecksum() {
        let header = TCPHeader(
            sourcePort: 0x1234,
            destinationPort: 0x0050,
            sequenceNumber: 0x0102_0304,
            acknowledgementNumber: 0,
            flags: .syn,
            windowSize: 0x4000,
            options: TCPOptions(maximumSegmentSize: 512)
        )
        let bytes = makeSegment(
            header: header,
            sourceAddress: localAddress,
            destinationAddress: remoteAddress
        )
        expect(bytes.count == 24, "SYN MSS header length")
        expect(
            Array(bytes[0..<16]) == [
                0x12, 0x34, 0x00, 0x50,
                0x01, 0x02, 0x03, 0x04,
                0x00, 0x00, 0x00, 0x00,
                0x60, 0x02, 0x40, 0x00,
            ],
            "TCP fixed header layout"
        )
        expect(Array(bytes[18..<24]) == [0, 0, 2, 4, 2, 0], "MSS layout")
        let expectedChecksum = independentTCPChecksum(
            sourceAddress: localAddress,
            destinationAddress: remoteAddress,
            segment: bytes,
            zeroChecksumField: true
        )
        let wireChecksum = UInt16(bytes[16]) << 8 | UInt16(bytes[17])
        expect(wireChecksum == expectedChecksum, "TCP pseudo-header checksum")
        expect(
            independentTCPChecksum(
                sourceAddress: localAddress,
                destinationAddress: remoteAddress,
                segment: bytes,
                zeroChecksumField: false
            ) == 0,
            "independent TCP checksum did not verify"
        )
        bytes.withUnsafeBytes { input in
            guard case .decoded(let segment) = TCPDecoder.decode(
                input,
                sourceAddress: localAddress,
                destinationAddress: remoteAddress
            ) else {
                fail("reference TCP SYN rejected")
            }
            expect(segment.header == header, "reference TCP header round trip")
            expect(segment.headerByteCount == 24, "decoded MSS header length")
            expect(segment.payload.count == 0, "SYN acquired a payload")
        }
    }

    private static func roundTripsOddPayloadAndIPv4Composition() {
        let payload: [UInt8] = [0x10, 0x20, 0x30, 0x40, 0x50]
        let header = TCPHeader(
            sourcePort: localPort,
            destinationPort: remotePort,
            sequenceNumber: 0xffff_fffe,
            acknowledgementNumber: 0x1020_3040,
            flags: .acknowledgement | .push,
            windowSize: 511
        )
        let segmentBytes = makeSegment(
            header: header,
            sourceAddress: localAddress,
            destinationAddress: remoteAddress,
            payload: payload
        )
        expect(segmentBytes.count == 25, "odd TCP payload wire length")
        expect(
            independentTCPChecksum(
                sourceAddress: localAddress,
                destinationAddress: remoteAddress,
                segment: segmentBytes,
                zeroChecksumField: false
            ) == 0,
            "odd TCP payload checksum"
        )

        var packet = [UInt8](repeating: 0, count: 20 + segmentBytes.count)
        let ipv4Header = IPv4Header(
            differentiatedServicesAndECN: 0,
            identification: 0x2345,
            dontFragment: true,
            timeToLive: 64,
            protocolNumber: IPv4Protocol.tcp,
            source: localAddress,
            destination: remoteAddress
        )
        let encoded = packet.withUnsafeMutableBytes { output in
            IPv4HeaderEncoder.encode(
                ipv4Header,
                payloadByteCount: segmentBytes.count,
                into: output
            )
        }
        expect(
            encoded == .encoded(
                headerByteCount: 20,
                totalByteCount: packet.count
            ),
            "IPv4/TCP packet composition"
        )
        packet.replaceSubrange(20..<packet.count, with: segmentBytes)
        packet += [0, 0, 0]
        packet.withUnsafeBytes { packetBytes in
            guard case .decoded(let ipv4) = IPv4Decoder.decode(packetBytes),
                  case .decoded(let tcp) = TCPDecoder.decode(
                      ipv4.payload,
                      sourceAddress: ipv4.header.source,
                      destinationAddress: ipv4.header.destination
                  )
            else {
                fail("composed padded IPv4/TCP packet rejected")
            }
            expect(tcp.header == header, "composed TCP header changed")
            expect(tcp.payload.count == payload.count, "TCP payload length")
            expect(tcp.payload[0] == 0x10 && tcp.payload[4] == 0x50,
                   "TCP payload bytes")
        }
    }

    private static func rejectsInvalidHeadersFlagsPortsAndChecksums() {
        let validHeader = TCPHeader(
            sourcePort: localPort,
            destinationPort: remotePort,
            sequenceNumber: 20,
            acknowledgementNumber: 30,
            flags: .acknowledgement,
            windowSize: 64
        )
        let valid = makeSegment(
            header: validHeader,
            sourceAddress: localAddress,
            destinationAddress: remoteAddress
        )

        assertDecodeRejection(
            Array(valid.prefix(19)),
            expected: .insufficientBytes(required: 20, available: 19)
        )
        var zeroSource = valid
        zeroSource[0] = 0
        zeroSource[1] = 0
        assertDecodeRejection(zeroSource, expected: .invalidSourcePort(0))

        var zeroDestination = valid
        zeroDestination[2] = 0
        zeroDestination[3] = 0
        assertDecodeRejection(
            zeroDestination,
            expected: .invalidDestinationPort(0)
        )

        var shortHeader = valid
        shortHeader[12] = 0x40
        assertDecodeRejection(shortHeader, expected: .invalidHeaderWordCount(4))

        var truncatedHeader = valid
        truncatedHeader[12] = 0x60
        assertDecodeRejection(
            truncatedHeader,
            expected: .truncatedHeader(declared: 24, available: 20)
        )

        var reservedBits = valid
        reservedBits[12] |= 0x08
        assertDecodeRejection(reservedBits, expected: .reservedHeaderBits(8))

        var unsupportedFlags = valid
        unsupportedFlags[13] |= 0x20
        assertDecodeRejection(unsupportedFlags, expected: .invalidFlags(0x30))

        var forbiddenCombination = valid
        forbiddenCombination[13] = TCPFlags.syn.rawValue | TCPFlags.fin.rawValue
        assertDecodeRejection(forbiddenCombination, expected: .invalidFlags(3))

        var acknowledgementWithoutFlag = valid
        acknowledgementWithoutFlag[13] = TCPFlags.syn.rawValue
        assertDecodeRejection(
            acknowledgementWithoutFlag,
            expected: .unexpectedAcknowledgementNumber(30)
        )

        var urgentPointer = valid
        urgentPointer[19] = 1
        assertDecodeRejection(
            urgentPointer,
            expected: .unsupportedUrgentPointer(1)
        )

        var corruptChecksum = valid
        corruptChecksum[16] ^= 0x01
        assertDecodeRejection(corruptChecksum, expected: .invalidChecksum)
        valid.withUnsafeBytes { input in
            guard case .rejected(.invalidChecksum) = TCPDecoder.decode(
                input,
                sourceAddress: attackerAddress,
                destinationAddress: remoteAddress
            ) else {
                fail("TCP checksum accepted a substituted IPv4 source")
            }
        }

        let huge = [UInt8](
            repeating: 0,
            count: TCPProtocol.maximumSegmentByteCount + 1
        )
        assertDecodeRejection(
            huge,
            expected: .segmentTooLarge(
                requested: TCPProtocol.maximumSegmentByteCount + 1,
                maximum: TCPProtocol.maximumSegmentByteCount
            )
        )
    }

    private static func validatesOptionGrammarAndNegotiation() {
        let syn = TCPHeader(
            sourcePort: localPort,
            destinationPort: remotePort,
            sequenceNumber: 9,
            acknowledgementNumber: 0,
            flags: .syn,
            windowSize: 512
        )
        let base = makeSegment(
            header: syn,
            sourceAddress: localAddress,
            destinationAddress: remoteAddress
        )
        let commonOptions: [UInt8] = [
            2, 4, 0x05, 0xb4,
            1, 3, 3, 7,
            4, 2,
            8, 10, 0, 0, 0, 1, 0, 0, 0, 0,
        ]
        let common = replacingOptions(in: base, with: commonOptions)
        common.withUnsafeBytes { input in
            guard case .decoded(let segment) = TCPDecoder.decode(
                input,
                sourceAddress: localAddress,
                destinationAddress: remoteAddress
            ) else {
                fail("normal MSS/WS/SACK/timestamp SYN options rejected")
            }
            expect(segment.headerByteCount == 40, "common option header width")
            expect(segment.header.options.maximumSegmentSize == 1460,
                   "peer MSS option lost")
        }

        let unknown = replacingOptions(in: base, with: [30, 3, 0xaa, 0])
        expectDecodes(unknown, "well-formed unknown TCP option rejected")

        let malformedVectors: [[UInt8]] = [
            [2, 1, 0, 0],
            [2, 5, 0, 1],
            [2, 4, 0, 0],
            [2, 4, 2, 0, 2, 4, 2, 0],
            [3, 3, 15, 0],
            [3, 3, 1, 3, 3, 1, 0, 0],
            [4, 3, 0, 0],
            [8, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
            [0, 0, 1, 0],
        ]
        for options in malformedVectors {
            let packet = replacingOptions(in: base, with: options)
            assertDecodeRejection(packet, expected: .malformedOptions)
        }

        let acknowledgementHeader = TCPHeader(
            sourcePort: localPort,
            destinationPort: remotePort,
            sequenceNumber: 9,
            acknowledgementNumber: 10,
            flags: .acknowledgement,
            windowSize: 512
        )
        let acknowledgement = makeSegment(
            header: acknowledgementHeader,
            sourceAddress: localAddress,
            destinationAddress: remoteAddress
        )
        let invalidLateMSS = replacingOptions(
            in: acknowledgement,
            with: [2, 4, 2, 0]
        )
        assertDecodeRejection(invalidLateMSS, expected: .malformedOptions)

        let invalidSACK = replacingOptions(
            in: acknowledgement,
            with: [5, 4, 0, 0]
        )
        assertDecodeRejection(invalidSACK, expected: .malformedOptions)
    }

    private static func comparesSequencesAcrossRollover() {
        expect(TCPSequence.precedes(UInt32.max, 0), "MAX did not precede zero")
        expect(TCPSequence.precedes(0xffff_fffe, 2), "wrapped serial ordering")
        expect(!TCPSequence.precedes(2, 0xffff_fffe), "reverse wrapped order")
        expect(!TCPSequence.precedes(7, 7), "equal sequence ordered strictly")
        expect(TCPSequence.precedesOrEquals(7, 7), "equal serial comparison")
        expect(!TCPSequence.precedes(0, 0x8000_0000),
               "ambiguous TCP half-range gained an ordering")
        expect(
            TCPSequence.isWithinHalfOpenRange(
                1,
                lowerBound: 0xffff_fffe,
                upperBound: 3
            ),
            "wrapped half-open TCP range"
        )
        expect(
            !TCPSequence.isWithinHalfOpenRange(
                3,
                lowerBound: 0xffff_fffe,
                upperBound: 3
            ),
            "half-open TCP range included upper bound"
        )
    }

    private static func completesActiveOpenAndOwnsRetransmissionBytes() {
        var connection = makeConnection()
        expect(
            connection.connect(
                localAddress: localAddress,
                localPort: localPort,
                remoteAddress: remoteAddress,
                remotePort: remotePort,
                initialSequenceNumber: UInt32.max,
                nowTicks: 100
            ) == .started,
            "active TCP open rejected"
        )
        expect(connection.phase == .synSent, "active-open phase")
        let synAction = takeAction(&connection, nowTicks: 100)
        expect(synAction.header.flags == .syn, "active SYN flags")
        expect(synAction.header.sequenceNumber == UInt32.max,
               "active SYN initial sequence")
        expect(synAction.header.options.maximumSegmentSize == 512,
               "active SYN did not advertise bounded MSS")
        expect(connection.sendNext == 0, "SYN sequence did not wrap")
        connection.noteTransmitted(action: synAction, nowTicks: 100)

        let synAcknowledgement = inboundHeader(
            sequenceNumber: 0xffff_fffe,
            acknowledgementNumber: 0,
            flags: .syn | .acknowledgement,
            windowSize: 256,
            options: TCPOptions(maximumSegmentSize: 128)
        )
        var receive = [UInt8](repeating: 0, count: 64)
        let result = deliver(
            &connection,
            header: synAcknowledgement,
            receive: &receive,
            nowTicks: 101
        )
        expect(result == .connected, "active SYN/ACK did not connect")
        expect(connection.phase == .established, "active established phase")
        expect(connection.receiveNext == UInt32.max, "peer SYN wrap")
        expect(connection.peerMaximumSegmentSize == 128, "peer MSS negotiation")
        let finalAcknowledgement = takeAction(&connection, nowTicks: 101)
        expect(finalAcknowledgement.header.flags == .acknowledgement,
               "active handshake final ACK flags")
        expect(finalAcknowledgement.header.acknowledgementNumber == UInt32.max,
               "active handshake final ACK number")
        connection.noteTransmitted(action: finalAcknowledgement, nowTicks: 101)

        var mutableApplicationBytes: [UInt8] = [1, 2, 3, 4, 5]
        let queued = mutableApplicationBytes.withUnsafeBytes {
            connection.send($0, nowTicks: 102)
        }
        expect(queued == .queued(byteCount: 5), "active application send")
        mutableApplicationBytes = [9, 9, 9, 9, 9]
        let firstData = takeAction(&connection, nowTicks: 102)
        expect(firstData.header.sequenceNumber == 0,
               "wrapped outbound data sequence")
        expect(firstData.header.acknowledgementNumber == UInt32.max,
               "outbound data ACK")
        expect(actionPayload(&connection, action: firstData) == [1, 2, 3, 4, 5],
               "transport retained caller payload instead of owning a copy")
        connection.noteTransmitted(action: firstData, nowTicks: 102)
        expect(connection.actionDue(nowTicks: 111) == nil,
               "data retransmitted before deadline")
        let retry = takeAction(&connection, nowTicks: 112)
        expect(retry.isRetransmission, "due data was not marked retransmission")
        expect(actionPayload(&connection, action: retry) == [1, 2, 3, 4, 5],
               "retransmission bytes were not owned inline")
        connection.noteTransmitted(action: retry, nowTicks: 112)
    }

    private static func completesPassiveOpenPinsFourTupleAndEchoes() {
        var connection = makeConnection()
        expect(
            connection.listen(
                localAddress: localAddress,
                localPort: localPort,
                initialSequenceNumber: 900
            ) == .started,
            "passive TCP listen rejected"
        )
        expect(connection.phase == .listen, "passive listen phase")
        var receive = [UInt8](repeating: 0, count: 512)
        let syn = inboundHeader(
            sequenceNumber: 100,
            acknowledgementNumber: 0,
            flags: .syn,
            windowSize: 512,
            options: TCPOptions(maximumSegmentSize: 256)
        )
        expect(
            deliver(&connection, header: syn, receive: &receive, nowTicks: 1)
                == .acknowledgementQueued,
            "passive SYN did not queue SYN/ACK"
        )
        expect(connection.phase == .synReceived, "passive SYN phase")
        expect(connection.remoteAddress == remoteAddress,
               "passive remote address was not pinned")
        expect(connection.remotePort == remotePort,
               "passive remote port was not pinned")
        let synAcknowledgement = takeAction(&connection, nowTicks: 1)
        expect(synAcknowledgement.header.flags == .syn | .acknowledgement,
               "passive SYN/ACK flags")
        expect(synAcknowledgement.header.sequenceNumber == 900,
               "passive initial sequence")
        expect(synAcknowledgement.header.acknowledgementNumber == 101,
               "passive SYN cumulative ACK")
        connection.noteTransmitted(action: synAcknowledgement, nowTicks: 1)

        let attackerAcknowledgement = inboundHeader(
            sequenceNumber: 101,
            acknowledgementNumber: 901,
            flags: .acknowledgement,
            windowSize: 512
        )
        expect(
            deliver(
                &connection,
                header: attackerAcknowledgement,
                sourceAddress: attackerAddress,
                receive: &receive,
                nowTicks: 2
            ) == .ignored,
            "spoofed IPv4 source completed passive handshake"
        )
        expect(connection.phase == .synReceived,
               "spoofed source changed passive handshake phase")

        let wrongPort = TCPHeader(
            sourcePort: remotePort &+ 1,
            destinationPort: localPort,
            sequenceNumber: 101,
            acknowledgementNumber: 901,
            flags: .acknowledgement,
            windowSize: 512
        )
        expect(
            deliver(&connection, header: wrongPort, receive: &receive, nowTicks: 2)
                == .ignored,
            "spoofed source port completed passive handshake"
        )
        expect(
            deliver(
                &connection,
                header: attackerAcknowledgement,
                receive: &receive,
                nowTicks: 3
            ) == .connected,
            "passive handshake final ACK rejected"
        )

        let request: [UInt8] = [0x53, 0x77, 0x69, 0x66, 0x74]
        let data = inboundHeader(
            sequenceNumber: 101,
            acknowledgementNumber: 901,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        expect(
            deliver(
                &connection,
                header: data,
                payload: request,
                receive: &receive,
                nowTicks: 4
            ) == .received(byteCount: request.count),
            "passive ordered request was not delivered"
        )
        expect(Array(receive.prefix(request.count)) == request,
               "passive inbound bytes were not copied")
        let echo = request.withUnsafeBytes { connection.send($0, nowTicks: 4) }
        expect(echo == .queued(byteCount: request.count),
               "bounded TCP echo could not replace its pending pure ACK")
        let response = takeAction(&connection, nowTicks: 4)
        expect(response.header.flags == .acknowledgement | .push,
               "echo failed to coalesce cumulative ACK")
        expect(response.header.acknowledgementNumber == 106,
               "echo cumulative ACK did not consume request")
        expect(actionPayload(&connection, action: response) == request,
               "echo response did not own application bytes")
    }

    private static func acknowledgesOrderedDuplicateAndOverlappingData() {
        var connection = establishedPassiveConnection(
            localSequence: 9,
            remoteSequence: UInt32.max - 2
        )
        var receive = [UInt8](repeating: 0, count: 64)

        let ordered = inboundHeader(
            sequenceNumber: UInt32.max - 1,
            acknowledgementNumber: 10,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        expect(
            deliver(
                &connection,
                header: ordered,
                payload: [1, 2, 3, 4],
                receive: &receive,
                nowTicks: 10
            ) == .received(byteCount: 4),
            "ordered wrapped payload rejected"
        )
        expect(connection.receiveNext == 2, "ordered receive sequence wrap")
        acknowledgePendingAction(&connection, nowTicks: 10)

        expect(
            deliver(
                &connection,
                header: ordered,
                payload: [1, 2, 3, 4],
                receive: &receive,
                nowTicks: 11
            ) == .acknowledgementQueued,
            "complete duplicate was not cumulatively acknowledged"
        )
        expect(connection.receiveNext == 2, "duplicate advanced receive sequence")
        acknowledgePendingAction(&connection, nowTicks: 11)

        let overlap = inboundHeader(
            sequenceNumber: 0,
            acknowledgementNumber: 10,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        expect(
            deliver(
                &connection,
                header: overlap,
                payload: [3, 4, 5, 6],
                receive: &receive,
                nowTicks: 12
            ) == .received(byteCount: 2),
            "overlapping retransmission did not trim duplicate prefix"
        )
        expect(receive[0] == 5 && receive[1] == 6,
               "overlap exposed already delivered bytes")
        expect(connection.receiveNext == 4, "overlap cumulative receive number")
        acknowledgePendingAction(&connection, nowTicks: 12)

        let future = inboundHeader(
            sequenceNumber: 8,
            acknowledgementNumber: 10,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        expect(
            deliver(
                &connection,
                header: future,
                payload: [9],
                receive: &receive,
                nowTicks: 13
            ) == .acknowledgementQueued,
            "future out-of-order data was not challenged with cumulative ACK"
        )
        expect(connection.receiveNext == 4, "future data advanced receive number")
        let challenge = takeAction(&connection, nowTicks: 13)
        expect(challenge.header.acknowledgementNumber == 4,
               "future-data challenge ACK moved receive sequence")
    }

    private static func handlesPartialAcknowledgementsAndPeerWindows() {
        var connection = establishedPassiveConnection(
            localSequence: UInt32.max - 1,
            remoteSequence: 40,
            peerMSS: 8,
            peerWindow: 8
        )
        let payload: [UInt8] = [10, 11, 12, 13, 14, 15]
        expect(
            payload.withUnsafeBytes { connection.send($0, nowTicks: 20) }
                == .queued(byteCount: 6),
            "bounded outbound payload rejected"
        )
        let original = takeAction(&connection, nowTicks: 20)
        expect(original.header.sequenceNumber == UInt32.max,
               "wrapped first outbound sequence")
        connection.noteTransmitted(action: original, nowTicks: 20)

        var receive = [UInt8](repeating: 0, count: 32)
        let partial = inboundHeader(
            sequenceNumber: 41,
            acknowledgementNumber: 2,
            flags: .acknowledgement,
            windowSize: 4
        )
        expect(
            deliver(&connection, header: partial, receive: &receive, nowTicks: 22)
                == .ignored,
            "partial cumulative ACK acquired a receive event"
        )
        expect(connection.sendUnacknowledged == 2,
               "partial wrapped ACK did not advance send-unacknowledged")
        let retransmit = takeAction(&connection, nowTicks: 32)
        expect(retransmit.header.sequenceNumber == 2,
               "partial ACK did not shift retransmit sequence")
        expect(actionPayload(&connection, action: retransmit) == [13, 14, 15],
               "partial ACK retransmitted acknowledged bytes")
        connection.noteTransmitted(action: retransmit, nowTicks: 32)

        let complete = inboundHeader(
            sequenceNumber: 41,
            acknowledgementNumber: 5,
            flags: .acknowledgement,
            windowSize: 2
        )
        _ = deliver(&connection, header: complete, receive: &receive, nowTicks: 33)
        expect(connection.sendUnacknowledged == 5, "final cumulative ACK")

        let excessiveWindow: [UInt8] = [1, 2, 3]
        expect(
            excessiveWindow.withUnsafeBytes { connection.send($0, nowTicks: 34) }
                == .rejected(
                    .peerWindowTooSmall(requested: 3, available: 2)
                ),
            "outbound payload ignored the current peer receive window"
        )

        let excessiveMSS = [UInt8](repeating: 0, count: 9)
        expect(
            excessiveMSS.withUnsafeBytes { connection.send($0, nowTicks: 34) }
                == .rejected(.payloadTooLarge(requested: 9, maximum: 8)),
            "outbound payload ignored negotiated peer MSS"
        )
    }

    private static func preservesQueuedTransmissionDuringInboundDelivery() {
        var connection = establishedPassiveConnection(
            localSequence: 40,
            remoteSequence: 50
        )
        let outbound: [UInt8] = [0xa1, 0xa2]
        expect(
            outbound.withUnsafeBytes { connection.send($0, nowTicks: 30) }
                == .queued(byteCount: outbound.count),
            "unsent outbound segment was not queued"
        )

        let inbound = inboundHeader(
            sequenceNumber: 51,
            acknowledgementNumber: 41,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        var receive = [UInt8](repeating: 0, count: 16)
        expect(
            deliver(
                &connection,
                header: inbound,
                payload: [0xb1, 0xb2, 0xb3],
                receive: &receive,
                nowTicks: 31
            ) == .received(byteCount: 3),
            "inbound data during queued outbound send was rejected"
        )
        let pending = takeAction(&connection, nowTicks: 31)
        expect(pending.header.flags == .acknowledgement | .push,
               "inbound ACK replaced an unsent sequenced outbound segment")
        expect(pending.header.sequenceNumber == 41,
               "queued outbound sequence changed during inbound delivery")
        expect(pending.header.acknowledgementNumber == 54,
               "queued outbound segment did not piggyback latest inbound ACK")
        expect(actionPayload(&connection, action: pending) == outbound,
               "queued outbound payload was lost to an inbound ACK")
        connection.noteTransmitted(action: pending, nowTicks: 31)
    }

    private static func enforcesReceiveWindowAndPostFinishOrdering() {
        var connection = establishedPassiveConnection(
            localSequence: 60,
            remoteSequence: 70,
            receiveWindow: 8
        )
        expect(connection.receiveWindowSize == 8,
               "configured bounded receive window changed")
        var receive = [UInt8](repeating: 0, count: 32)
        let exceedsWindow = inboundHeader(
            sequenceNumber: 71,
            acknowledgementNumber: 61,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        expect(
            deliver(
                &connection,
                header: exceedsWindow,
                payload: [1, 2, 3, 4, 5, 6, 7, 8, 9],
                receive: &receive,
                nowTicks: 35
            ) == .acknowledgementQueued,
            "peer segment exceeded the advertised bounded receive window"
        )
        expect(connection.receiveNext == 71,
               "oversized segment advanced the receive sequence")
        acknowledgePendingAction(&connection, nowTicks: 35)

        let finish = inboundHeader(
            sequenceNumber: 71,
            acknowledgementNumber: 61,
            flags: .fin | .acknowledgement,
            windowSize: 512
        )
        expect(
            deliver(&connection, header: finish, receive: &receive, nowTicks: 36)
                == .peerClosed,
            "receive-window fixture FIN was rejected"
        )
        acknowledgePendingAction(&connection, nowTicks: 36)
        let afterFinish = inboundHeader(
            sequenceNumber: 72,
            acknowledgementNumber: 61,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        expect(
            deliver(
                &connection,
                header: afterFinish,
                payload: [1],
                receive: &receive,
                nowTicks: 37
            ) == .acknowledgementQueued,
            "peer delivered additional application data after its FIN"
        )
        expect(connection.receiveNext == 72,
               "post-FIN data advanced the closed receive sequence")

        let clamped = TCPConnection(
            retryPolicy: retryPolicy,
            receiveWindowSize: UInt16.max
        )
        expect(clamped.receiveWindowSize == 512,
               "receive window exceeded fixed inline transport capacity")
    }

    private static func completesActiveAndSimultaneousClose() {
        var connection = establishedPassiveConnection(
            localSequence: 90,
            remoteSequence: 190
        )
        var receive = [UInt8](repeating: 0, count: 16)
        expect(connection.close(nowTicks: 50) == .queued(byteCount: 0),
               "active FIN could not be queued")
        expect(connection.phase == .finWait1, "active FIN phase")
        let fin = takeAction(&connection, nowTicks: 50)
        expect(fin.header.flags == .fin | .acknowledgement, "active FIN flags")
        expect(fin.header.sequenceNumber == 91, "active FIN sequence")
        connection.noteTransmitted(action: fin, nowTicks: 50)

        let acknowledgeFIN = inboundHeader(
            sequenceNumber: 191,
            acknowledgementNumber: 92,
            flags: .acknowledgement,
            windowSize: 512
        )
        _ = deliver(
            &connection,
            header: acknowledgeFIN,
            receive: &receive,
            nowTicks: 51
        )
        expect(connection.phase == .finWait2, "active FIN was not acknowledged")

        let peerFIN = inboundHeader(
            sequenceNumber: 191,
            acknowledgementNumber: 92,
            flags: .fin | .acknowledgement,
            windowSize: 512
        )
        expect(
            deliver(&connection, header: peerFIN, receive: &receive, nowTicks: 52)
                == .peerClosed,
            "peer FIN did not complete active close"
        )
        expect(connection.phase == .timeWait, "active close did not enter TIME_WAIT")
        let finalACK = takeAction(&connection, nowTicks: 52)
        expect(finalACK.header.acknowledgementNumber == 192,
               "active close did not acknowledge peer FIN")
        connection.noteTransmitted(action: finalACK, nowTicks: 52)
        expect(connection.actionDue(nowTicks: 81) == nil,
               "TIME_WAIT emitted unexpected work")
        expect(connection.phase == .timeWait, "TIME_WAIT ended prematurely")
        expect(connection.actionDue(nowTicks: 82) == nil,
               "expired TIME_WAIT emitted unexpected work")
        expect(connection.phase == .closed, "TIME_WAIT did not close")

        var simultaneous = establishedPassiveConnection(
            localSequence: 300,
            remoteSequence: 400
        )
        _ = simultaneous.close(nowTicks: 60)
        let simultaneousFIN = takeAction(&simultaneous, nowTicks: 60)
        simultaneous.noteTransmitted(action: simultaneousFIN, nowTicks: 60)
        let crossingFIN = inboundHeader(
            sequenceNumber: 401,
            acknowledgementNumber: 301,
            flags: .fin | .acknowledgement,
            windowSize: 512
        )
        expect(
            deliver(
                &simultaneous,
                header: crossingFIN,
                receive: &receive,
                nowTicks: 61
            ) == .peerClosed,
            "crossing FIN was rejected"
        )
        expect(simultaneous.phase == .closing, "crossing FIN skipped CLOSING")
        acknowledgePendingAction(&simultaneous, nowTicks: 61)
        let crossingACK = inboundHeader(
            sequenceNumber: 402,
            acknowledgementNumber: 302,
            flags: .acknowledgement,
            windowSize: 512
        )
        _ = deliver(
            &simultaneous,
            header: crossingACK,
            receive: &receive,
            nowTicks: 62
        )
        expect(simultaneous.phase == .timeWait,
               "simultaneous close did not enter TIME_WAIT")
    }

    private static func completesPassiveCloseAndValidatesResets() {
        var connection = establishedPassiveConnection(
            localSequence: 800,
            remoteSequence: 900
        )
        var receive = [UInt8](repeating: 0, count: 16)
        let peerFIN = inboundHeader(
            sequenceNumber: 901,
            acknowledgementNumber: 801,
            flags: .fin | .acknowledgement,
            windowSize: 512
        )
        expect(
            deliver(&connection, header: peerFIN, receive: &receive, nowTicks: 70)
                == .peerClosed,
            "passive peer FIN rejected"
        )
        expect(connection.phase == .closeWait, "passive FIN did not enter CLOSE_WAIT")
        expect(connection.close(nowTicks: 70) == .queued(byteCount: 0),
               "passive FIN/ACK could not replace queued pure ACK")
        expect(connection.phase == .lastAcknowledgement,
               "passive close did not enter LAST_ACK")
        let response = takeAction(&connection, nowTicks: 70)
        expect(response.header.flags == .fin | .acknowledgement,
               "passive close response flags")
        expect(response.header.acknowledgementNumber == 902,
               "passive close did not cumulatively ACK peer FIN")
        connection.noteTransmitted(action: response, nowTicks: 70)
        let finalACK = inboundHeader(
            sequenceNumber: 902,
            acknowledgementNumber: 802,
            flags: .acknowledgement,
            windowSize: 512
        )
        expect(
            deliver(&connection, header: finalACK, receive: &receive, nowTicks: 71)
                == .closed,
            "passive final ACK did not close connection"
        )
        expect(connection.phase == .closed, "passive final closed phase")

        var resettable = establishedPassiveConnection(
            localSequence: 10,
            remoteSequence: 20
        )
        let spoofedReset = inboundHeader(
            sequenceNumber: 25,
            acknowledgementNumber: 11,
            flags: .reset | .acknowledgement,
            windowSize: 0
        )
        expect(
            deliver(
                &resettable,
                header: spoofedReset,
                receive: &receive,
                nowTicks: 80
            ) == .acknowledgementQueued,
            "off-path sequence reset was not challenged"
        )
        expect(resettable.phase == .established,
               "off-path sequence reset destroyed connection")
        acknowledgePendingAction(&resettable, nowTicks: 80)
        let validReset = inboundHeader(
            sequenceNumber: 21,
            acknowledgementNumber: 11,
            flags: .reset | .acknowledgement,
            windowSize: 0
        )
        expect(
            deliver(
                &resettable,
                header: validReset,
                receive: &receive,
                nowTicks: 81
            ) == .reset,
            "in-window reset was not accepted"
        )
        expect(resettable.failure == .connectionReset,
               "reset reason was not retained")
    }

    private static func boundsRetriesAcrossCounterRollover() {
        var connection = makeConnection()
        let start = UInt64.max - 5
        expect(
            connection.connect(
                localAddress: localAddress,
                localPort: localPort,
                remoteAddress: remoteAddress,
                remotePort: remotePort,
                initialSequenceNumber: 1,
                nowTicks: start
            ) == .started,
            "rollover connection rejected"
        )
        let initial = takeAction(&connection, nowTicks: start)
        expect(connection.actionDue(nowTicks: start) == initial,
               "unsent action vanished after transient transmit failure")
        connection.noteTransmitted(action: initial, nowTicks: start)
        expect(connection.actionDue(nowTicks: 3) == nil,
               "wrapped retry fired before tick deadline")

        let first = takeAction(&connection, nowTicks: 4)
        expect(first.isRetransmission, "first wrapped retry flag")
        connection.noteTransmitted(action: first, nowTicks: 4)
        expect(connection.actionDue(nowTicks: 23) == nil,
               "first exponential retry interval")
        let second = takeAction(&connection, nowTicks: 24)
        connection.noteTransmitted(action: second, nowTicks: 24)
        expect(connection.actionDue(nowTicks: 63) == nil,
               "second exponential retry interval")
        let third = takeAction(&connection, nowTicks: 64)
        connection.noteTransmitted(action: third, nowTicks: 64)
        expect(connection.actionDue(nowTicks: 103) == nil,
               "maximum retry cap interval")
        expect(connection.actionDue(nowTicks: 104) == nil,
               "exhausted retries emitted a fourth SYN")
        expect(connection.phase == .closed,
               "exhausted retry policy did not terminate connection")
        expect(connection.failure == .retransmissionLimitExceeded,
               "retry exhaustion reason was lost")
    }

    private static func validatesApplicationBoundsAndStateTransitions() {
        var connection = makeConnection()
        expect(
            connection.listen(
                localAddress: .unspecified,
                localPort: localPort,
                initialSequenceNumber: 0
            ) == .rejected(.invalidLocalAddress),
            "unspecified listener address accepted"
        )
        expect(
            connection.listen(
                localAddress: localAddress,
                localPort: 0,
                initialSequenceNumber: 0
            ) == .rejected(.invalidLocalPort(0)),
            "zero listener port accepted"
        )
        let tinyPayload: [UInt8] = [1]
        expect(
            tinyPayload.withUnsafeBytes { connection.send($0, nowTicks: 0) }
                == .rejected(.invalidState(.closed)),
            "closed TCP connection accepted application bytes"
        )

        connection = establishedPassiveConnection(
            localSequence: 40,
            remoteSequence: 50
        )
        let empty: [UInt8] = []
        expect(
            empty.withUnsafeBytes { connection.send($0, nowTicks: 1) }
                == .rejected(.emptyPayload),
            "empty application payload queued"
        )
        let huge = [UInt8](repeating: 1, count: 513)
        expect(
            huge.withUnsafeBytes { connection.send($0, nowTicks: 1) }
                == .rejected(.payloadTooLarge(requested: 513, maximum: 512)),
            "application payload exceeded fixed inline retransmission capacity"
        )

        let incoming = inboundHeader(
            sequenceNumber: 51,
            acknowledgementNumber: 41,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        var shortOutput = [UInt8](repeating: 0, count: 2)
        expect(
            deliver(
                &connection,
                header: incoming,
                payload: [1, 2, 3],
                receive: &shortOutput,
                nowTicks: 2
            ) == .rejected(
                .outputBufferTooSmall(required: 3, available: 2)
            ),
            "undersized application receive buffer accepted"
        )
        expect(connection.receiveNext == 51,
               "rejected inbound bytes advanced cumulative ACK")
        acknowledgePendingAction(&connection, nowTicks: 2)

        expect(
            tinyPayload.withUnsafeBytes { connection.send($0, nowTicks: 3) }
                == .queued(byteCount: 1),
            "first outstanding application send rejected"
        )
        expect(
            tinyPayload.withUnsafeBytes { connection.send($0, nowTicks: 3) }
                == .rejected(.outstandingTransmission),
            "second outstanding application segment exceeded fixed capacity"
        )
        expect(connection.close(nowTicks: 3) == .rejected(.outstandingTransmission),
               "FIN bypassed outstanding application data")

        let tinyWire = [UInt8](repeating: 0, count: 19)
        let current = takeAction(&connection, nowTicks: 3)
        var mutableTinyWire = tinyWire
        let wireResult = mutableTinyWire.withUnsafeMutableBytes {
            connection.encode(action: current, into: $0)
        }
        expect(
            wireResult == .rejected(
                .outputBufferTooSmall(required: 21, available: 19)
            ),
            "TCP encoder accepted undersized wire buffer"
        )
    }

    private static func makeConnection() -> TCPConnection {
        TCPConnection(retryPolicy: retryPolicy)
    }

    private static func establishedPassiveConnection(
        localSequence: UInt32,
        remoteSequence: UInt32,
        peerMSS: UInt16 = 512,
        peerWindow: UInt16 = 512,
        receiveWindow: UInt16 = 512
    ) -> TCPConnection {
        var connection = TCPConnection(
            retryPolicy: retryPolicy,
            receiveWindowSize: receiveWindow
        )
        expect(
            connection.listen(
                localAddress: localAddress,
                localPort: localPort,
                initialSequenceNumber: localSequence
            ) == .started,
            "passive test fixture listen failed"
        )
        var receive = [UInt8](repeating: 0, count: 512)
        let syn = inboundHeader(
            sequenceNumber: remoteSequence,
            acknowledgementNumber: 0,
            flags: .syn,
            windowSize: peerWindow,
            options: TCPOptions(maximumSegmentSize: peerMSS)
        )
        expect(
            deliver(&connection, header: syn, receive: &receive, nowTicks: 1)
                == .acknowledgementQueued,
            "passive test fixture SYN failed"
        )
        let synAcknowledgement = takeAction(&connection, nowTicks: 1)
        connection.noteTransmitted(action: synAcknowledgement, nowTicks: 1)
        let acknowledgement = inboundHeader(
            sequenceNumber: remoteSequence &+ 1,
            acknowledgementNumber: localSequence &+ 1,
            flags: .acknowledgement,
            windowSize: peerWindow
        )
        expect(
            deliver(
                &connection,
                header: acknowledgement,
                receive: &receive,
                nowTicks: 2
            ) == .connected,
            "passive test fixture final ACK failed"
        )
        return connection
    }

    private static func inboundHeader(
        sequenceNumber: UInt32,
        acknowledgementNumber: UInt32,
        flags: TCPFlags,
        windowSize: UInt16,
        options: TCPOptions = TCPOptions()
    ) -> TCPHeader {
        TCPHeader(
            sourcePort: remotePort,
            destinationPort: localPort,
            sequenceNumber: sequenceNumber,
            acknowledgementNumber: acknowledgementNumber,
            flags: flags,
            windowSize: windowSize,
            options: options
        )
    }

    private static func deliver(
        _ connection: inout TCPConnection,
        header: TCPHeader,
        sourceAddress: IPv4Address = remoteAddress,
        payload: [UInt8] = [],
        receive: inout [UInt8],
        nowTicks: UInt64
    ) -> TCPConnectionReceiveResult {
        let bytes = makeSegment(
            header: header,
            sourceAddress: sourceAddress,
            destinationAddress: localAddress,
            payload: payload
        )
        return bytes.withUnsafeBytes { packet in
            guard case .decoded(let decoded) = TCPDecoder.decode(
                packet,
                sourceAddress: sourceAddress,
                destinationAddress: localAddress
            ) else {
                fail("inbound TCP test fixture failed wire decoding")
            }
            return receive.withUnsafeMutableBytes { destination in
                connection.receive(
                    decoded,
                    sourceAddress: sourceAddress,
                    destinationAddress: localAddress,
                    nowTicks: nowTicks,
                    inboundOutput: destination
                )
            }
        }
    }

    private static func takeAction(
        _ connection: inout TCPConnection,
        nowTicks: UInt64
    ) -> TCPConnectionAction {
        guard let action = connection.actionDue(nowTicks: nowTicks) else {
            fail("expected TCP connection action was not due")
        }
        return action
    }

    private static func acknowledgePendingAction(
        _ connection: inout TCPConnection,
        nowTicks: UInt64
    ) {
        let action = takeAction(&connection, nowTicks: nowTicks)
        connection.noteTransmitted(action: action, nowTicks: nowTicks)
    }

    private static func actionPayload(
        _ connection: inout TCPConnection,
        action: TCPConnectionAction
    ) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 600)
        let encoded = output.withUnsafeMutableBytes {
            connection.encode(action: action, into: $0)
        }
        guard case .encoded(let byteCount, _) = encoded else {
            fail("TCP connection action failed wire encoding")
        }
        return output.withUnsafeBytes { wire in
            guard let packet = NetworkWire.view(wire, offset: 0, count: byteCount),
                  case .decoded(let segment) = TCPDecoder.decode(
                      packet,
                      sourceAddress: action.sourceAddress,
                      destinationAddress: action.destinationAddress
                  )
            else {
                fail("encoded TCP connection action failed decoding")
            }
            var result: [UInt8] = []
            var index = 0
            while index < segment.payload.count {
                result.append(segment.payload[index])
                index += 1
            }
            return result
        }
    }

    private static func makeSegment(
        header: TCPHeader,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        payload: [UInt8] = []
    ) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 60 + payload.count)
        let result = output.withUnsafeMutableBytes { destination in
            payload.withUnsafeBytes { source in
                TCPEncoder.encode(
                    header,
                    sourceAddress: sourceAddress,
                    destinationAddress: destinationAddress,
                    payload: source,
                    into: destination
                )
            }
        }
        guard case .encoded(let byteCount, _) = result else {
            fail("TCP test fixture segment could not be encoded")
        }
        return Array(output.prefix(byteCount))
    }

    private static func replacingOptions(
        in original: [UInt8],
        with options: [UInt8]
    ) -> [UInt8] {
        guard options.count % 4 == 0, options.count <= 40 else {
            fail("TCP test option fixture was not 32-bit aligned")
        }
        let originalHeaderByteCount = Int(original[12] >> 4) * 4
        var result = Array(original.prefix(20))
        result += options
        result += original[originalHeaderByteCount..<original.count]
        result[12] = UInt8((20 + options.count) / 4) << 4
        refreshTCPChecksum(
            &result,
            sourceAddress: localAddress,
            destinationAddress: remoteAddress
        )
        return result
    }

    private static func refreshTCPChecksum(
        _ bytes: inout [UInt8],
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address
    ) {
        bytes[16] = 0
        bytes[17] = 0
        let checksum = independentTCPChecksum(
            sourceAddress: sourceAddress,
            destinationAddress: destinationAddress,
            segment: bytes,
            zeroChecksumField: false
        )
        bytes[16] = UInt8(truncatingIfNeeded: checksum >> 8)
        bytes[17] = UInt8(truncatingIfNeeded: checksum)
    }

    private static func independentTCPChecksum(
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        segment: [UInt8],
        zeroChecksumField: Bool
    ) -> UInt16 {
        var pseudoHeader: [UInt8] = [
            sourceAddress.octet0,
            sourceAddress.octet1,
            sourceAddress.octet2,
            sourceAddress.octet3,
            destinationAddress.octet0,
            destinationAddress.octet1,
            destinationAddress.octet2,
            destinationAddress.octet3,
            0,
            IPv4Protocol.tcp,
            UInt8(truncatingIfNeeded: segment.count >> 8),
            UInt8(truncatingIfNeeded: segment.count),
        ]
        pseudoHeader += segment
        if zeroChecksumField {
            pseudoHeader[12 + 16] = 0
            pseudoHeader[12 + 17] = 0
        }
        if pseudoHeader.count & 1 != 0 {
            pseudoHeader.append(0)
        }
        var sum: UInt32 = 0
        var index = 0
        while index < pseudoHeader.count {
            sum += UInt32(pseudoHeader[index]) << 8
                | UInt32(pseudoHeader[index + 1])
            sum = (sum & 0xffff) + (sum >> 16)
            index += 2
        }
        return ~UInt16(truncatingIfNeeded: sum)
    }

    private static func expectDecodes(_ bytes: [UInt8], _ message: String) {
        bytes.withUnsafeBytes { input in
            guard case .decoded = TCPDecoder.decode(
                input,
                sourceAddress: localAddress,
                destinationAddress: remoteAddress
            ) else {
                fail(message)
            }
        }
    }

    private static func assertDecodeRejection(
        _ bytes: [UInt8],
        expected: TCPDecodeRejection
    ) {
        bytes.withUnsafeBytes { input in
            guard case .rejected(let actual) = TCPDecoder.decode(
                input,
                sourceAddress: localAddress,
                destinationAddress: remoteAddress
            ) else {
                fail("expected malformed TCP segment was accepted")
            }
            expect(actual == expected, "TCP rejection reason changed")
        }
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
