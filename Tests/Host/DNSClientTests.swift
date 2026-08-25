@main
struct DNSClientTests {
    private static let serverAddress = IPv4Address(192, 0, 2, 53)
    private static let otherServerAddress = IPv4Address(192, 0, 2, 99)
    private static let clientPort: UInt16 = 49_152
    private static let transactionIdentifier: UInt16 = 0xbabe
    private static let hostname = "swiftos.test"

    private struct Record {
        let name: [UInt8]
        let type: UInt16
        let recordClass: UInt16
        let ttl: UInt32
        let data: [UInt8]

        init(
            name: [UInt8] = [0xc0, 0x0c],
            type: UInt16 = DNSProtocol.addressRecordType,
            recordClass: UInt16 = DNSProtocol.internetClass,
            ttl: UInt32 = 300,
            data: [UInt8] = [203, 0, 113, 7]
        ) {
            self.name = name
            self.type = type
            self.recordClass = recordClass
            self.ttl = ttl
            self.data = data
        }
    }

    static func main() {
        encodesCanonicalARecordQueries()
        rejectsInvalidPresentationHostnames()
        enforcesExactLabelAndWireNameBoundaries()
        validatesResponseSourceAndTransactionIdentity()
        validatesResponseFlagsAndQuestionIdentity()
        resolvesCompressedAddressAnswersCaseInsensitively()
        followsCompressedOutOfOrderCanonicalNames()
        boundsCanonicalChainsAndRejectsConflictingRecords()
        rejectsHostileCompressionPointersAndExpandedNames()
        enforcesStrictResourceSectionAndRecordBounds()
        ignoresAuthorityAndAdditionalAddressInjection()
        retriesAcrossMonotonicCounterWrapAndTimesOut()
        bindsClientQueriesAndResponsesToOneTransaction()
        ownsHostnameAcrossAsynchronousPollingTurns()
        normalizesRetryPoliciesAndRejectsInvalidClientEndpoints()
        print("DNS client: 15 groups passed")
    }

    private static func encodesCanonicalARecordQueries() {
        var output = [UInt8](repeating: 0xcc, count: 64)
        let name = Array("SwiftOS.test.".utf8)
        let result = output.withUnsafeMutableBytes { destination in
            name.withUnsafeBytes {
                DNSQueryEncoder.encode(
                    hostname: $0,
                    transactionIdentifier: transactionIdentifier,
                    into: destination
                )
            }
        }
        let expected: [UInt8] = [
            0xba, 0xbe, 0x01, 0x00,
            0x00, 0x01, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            7, 83, 119, 105, 102, 116, 79, 83,
            4, 116, 101, 115, 116,
            0,
            0, 1, 0, 1,
        ]
        expect(result == .encoded(byteCount: expected.count),
               "A-record query length changed")
        expect(Array(output.prefix(expected.count)) == expected,
               "A/IN query wire image changed")
        expect(output[expected.count] == 0xcc,
               "query encoder wrote outside its declared message")

        var shortOutput = [UInt8](repeating: 0xaa, count: expected.count - 1)
        let rejected = shortOutput.withUnsafeMutableBytes { destination in
            name.withUnsafeBytes {
                DNSQueryEncoder.encode(
                    hostname: $0,
                    transactionIdentifier: transactionIdentifier,
                    into: destination
                )
            }
        }
        expect(
            rejected == .rejected(
                .outputBufferTooSmall(
                    required: expected.count,
                    available: expected.count - 1
                )
            ),
            "undersized query output was not rejected before mutation"
        )
        expect(shortOutput.allSatisfy { $0 == 0xaa },
               "undersized query buffer was partially modified")
    }

    private static func rejectsInvalidPresentationHostnames() {
        expectHostnameRejection([], .emptyHostname)
        expectHostnameRejection(Array(".".utf8), .emptyLabel)
        expectHostnameRejection(Array(".test".utf8), .emptyLabel)
        expectHostnameRejection(Array("swiftos..test".utf8), .emptyLabel)
        expectHostnameRejection(Array("swiftos.test..".utf8), .emptyLabel)
        expectHostnameRejection(Array("-swiftos.test".utf8),
                                .invalidLabelBoundary)
        expectHostnameRejection(Array("swiftos-.test".utf8),
                                .invalidLabelBoundary)
        expectHostnameRejection(Array("swiftos.te-st-".utf8),
                                .invalidLabelBoundary)
        expectHostnameRejection(Array("swift_os.test".utf8),
                                .invalidCharacter(95))
        expectHostnameRejection(Array("swift os.test".utf8),
                                .invalidCharacter(32))
        expectHostnameRejection([0x73, 0xff], .invalidCharacter(0xff))

        var output = [UInt8](repeating: 0, count: 128)
        let validName = Array("9-SwiftOS.a-b9.".utf8)
        let encoded = output.withUnsafeMutableBytes { destination in
            validName.withUnsafeBytes {
                DNSQueryEncoder.encode(
                    hostname: $0,
                    transactionIdentifier: 1,
                    into: destination
                )
            }
        }
        guard case .encoded = encoded else {
            fail("valid numeric, mixed-case, hyphenated hostname was rejected")
        }
    }

    private static func enforcesExactLabelAndWireNameBoundaries() {
        let sixtyThree = String(repeating: "a", count: 63)
        let sixtyFour = String(repeating: "a", count: 64)
        expectHostnameRejection(Array(sixtyFour.utf8), .labelTooLong(64))

        let maximumName = sixtyThree + "." + sixtyThree
            + "." + sixtyThree + "." + String(repeating: "z", count: 61)
        expect(maximumName.utf8.count == 253,
               "maximum hostname presentation fixture changed")

        var output = [UInt8](repeating: 0, count: 271)
        let maximumResult = output.withUnsafeMutableBytes { destination in
            Array(maximumName.utf8).withUnsafeBytes {
                DNSQueryEncoder.encode(
                    hostname: $0,
                    transactionIdentifier: 7,
                    into: destination
                )
            }
        }
        expect(maximumResult == .encoded(byteCount: 271),
               "exact 255-octet wire hostname was rejected")

        let rootedName = maximumName + "."
        let rootedResult = output.withUnsafeMutableBytes { destination in
            Array(rootedName.utf8).withUnsafeBytes {
                DNSQueryEncoder.encode(
                    hostname: $0,
                    transactionIdentifier: 7,
                    into: destination
                )
            }
        }
        expect(rootedResult == .encoded(byteCount: 271),
               "optional root dot changed the exact name boundary")

        let tooLong = maximumName + "z"
        expectHostnameRejection(
            Array(tooLong.utf8),
            .nameTooLong(tooLong.utf8.count)
        )
        expectHostnameRejection(
            Array((rootedName + ".").utf8),
            .nameTooLong(rootedName.utf8.count + 1)
        )
    }

    private static func validatesResponseSourceAndTransactionIdentity() {
        let response = makeResponse(answers: [Record()])
        expect(
            decode(response, sourceAddress: otherServerAddress)
                == .rejected(.unexpectedSourceAddress(otherServerAddress)),
            "foreign DNS server address was accepted"
        )
        expect(
            decode(response, sourcePort: 54)
                == .rejected(.unexpectedSourcePort(54)),
            "foreign DNS server port was accepted"
        )
        expect(
            decode(response, destinationPort: clientPort + 1)
                == .rejected(.unexpectedDestinationPort(clientPort + 1)),
            "DNS response for a different local UDP port was accepted"
        )

        var mismatchedTransaction = response
        mismatchedTransaction[1] ^= 1
        expect(
            decode(mismatchedTransaction)
                == .rejected(.transactionMismatch(0xbabf)),
            "DNS response transaction mismatch was accepted"
        )
        expect(
            decode([0, 1])
                == .rejected(.packetTooShort(required: 12, available: 2)),
            "undersized DNS header was accepted"
        )
        expect(
            decode([UInt8](repeating: 0, count: 513))
                == .rejected(.packetTooLarge(maximum: 512, available: 513)),
            "non-EDNS DNS datagram exceeded the bounded UDP envelope"
        )
    }

    private static func validatesResponseFlagsAndQuestionIdentity() {
        let response = makeResponse(answers: [Record()])

        var queryInsteadOfResponse = response
        queryInsteadOfResponse[2] &= 0x7f
        expect(decode(queryInsteadOfResponse) == .rejected(.notResponse),
               "DNS query was accepted as a response")

        var unsupportedOperation = response
        unsupportedOperation[2] |= 0x08
        expect(decode(unsupportedOperation) == .rejected(.unsupportedOperation(1)),
               "non-query DNS opcode was accepted")

        var truncated = response
        truncated[2] |= 0x02
        expect(decode(truncated) == .rejected(.truncatedResponse),
               "truncated DNS response was accepted without TCP support")

        var reserved = response
        reserved[3] |= 0x40
        expect(decode(reserved) == .rejected(.reservedFlagSet),
               "DNS reserved flag bit was accepted")

        var missingQuestion = response
        missingQuestion[5] = 0
        expect(decode(missingQuestion) == .rejected(.invalidQuestionCount(0)),
               "response without the echoed question was accepted")

        var multipleQuestions = response
        multipleQuestions[5] = 2
        expect(decode(multipleQuestions) == .rejected(.invalidQuestionCount(2)),
               "response with multiple questions was accepted")

        var wrongQuestion = response
        wrongQuestion[13] = 120
        expect(decode(wrongQuestion) == .rejected(.questionNameMismatch),
               "different echoed DNS hostname was accepted")

        let questionTypeOffset = 12 + wireName(hostname).count
        var wrongType = response
        wrongType[questionTypeOffset + 1] = 28
        expect(decode(wrongType) == .rejected(.questionTypeMismatch(28)),
               "AAAA response was accepted for an A query")

        var wrongClass = response
        wrongClass[questionTypeOffset + 3] = 3
        expect(decode(wrongClass) == .rejected(.questionClassMismatch(3)),
               "non-IN question class was accepted")

        let nonexistent = makeResponse(flags: 0x8183)
        expect(decode(nonexistent) == .rejected(.responseError(3)),
               "NXDOMAIN was not surfaced explicitly")
        let refused = makeResponse(flags: 0x8185)
        expect(decode(refused) == .rejected(.responseError(5)),
               "REFUSED was not surfaced explicitly")
    }

    private static func resolvesCompressedAddressAnswersCaseInsensitively() {
        let address = IPv4Address(203, 0, 113, 44)
        let response = makeResponse(
            questionName: "SWIFTOS.TeSt",
            answers: [
                Record(
                    name: wireName("unrelated.test"),
                    ttl: 1,
                    data: [198, 51, 100, 99]
                ),
                Record(ttl: 0x0123_4567, data: [203, 0, 113, 44]),
                Record(ttl: 12, data: [203, 0, 113, 45]),
            ]
        )
        expect(
            decode(response) == .resolved(
                DNSResolution(
                    address: address,
                    timeToLiveSeconds: 0x0123_4567,
                    canonicalNameDepth: 0
                )
            ),
            "case-insensitive compressed first A answer or TTL changed"
        )
    }

    private static func followsCompressedOutOfOrderCanonicalNames() {
        let aliasName = "edge.swiftos.test"
        let compressedAlias: [UInt8] = [4, 101, 100, 103, 101, 0xc0, 0x0c]
        let response = makeResponse(
            answers: [
                Record(
                    name: wireName("EDGE.SWIFTOS.TEST"),
                    ttl: 180,
                    data: [198, 51, 100, 19]
                ),
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    ttl: 40,
                    data: compressedAlias
                ),
            ]
        )
        expect(
            decode(response) == .resolved(
                DNSResolution(
                    address: IPv4Address(198, 51, 100, 19),
                    timeToLiveSeconds: 40,
                    canonicalNameDepth: 1
                )
            ),
            "compressed, out-of-order, case-folded CNAME/A chain failed"
        )

        let doubleAlias = makeResponse(
            answers: [
                Record(
                    name: wireName("final.swiftos.test"),
                    ttl: 17,
                    data: [192, 0, 2, 17]
                ),
                Record(
                    name: wireName(aliasName),
                    type: DNSProtocol.canonicalNameRecordType,
                    ttl: 80,
                    data: wireName("final.swiftos.test")
                ),
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    ttl: 90,
                    data: wireName(aliasName)
                ),
            ]
        )
        expect(
            decode(doubleAlias) == .resolved(
                DNSResolution(
                    address: IPv4Address(192, 0, 2, 17),
                    timeToLiveSeconds: 17,
                    canonicalNameDepth: 2
                )
            ),
            "multi-hop CNAME minimum effective TTL changed"
        )
    }

    private static func boundsCanonicalChainsAndRejectsConflictingRecords() {
        let selfLoop = makeResponse(
            answers: [
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: [0xc0, 0x0c]
                ),
            ]
        )
        expect(decode(selfLoop) == .rejected(.canonicalNameLoop),
               "self-referential CNAME was accepted")

        let rootLoop = makeResponse(
            answers: [
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: wireName("edge.swiftos.test")
                ),
                Record(
                    name: wireName("edge.swiftos.test"),
                    type: DNSProtocol.canonicalNameRecordType,
                    data: [0xc0, 0x0c]
                ),
            ]
        )
        expect(decode(rootLoop) == .rejected(.canonicalNameLoop),
               "CNAME cycle back to the original hostname was accepted")

        var excessiveAnswers: [Record] = []
        var index = 0
        while index <= DNSProtocol.maximumCanonicalNameDepth {
            let owner = index == 0
                ? [0xc0, 0x0c]
                : wireName("n" + String(index) + ".test")
            let target = wireName("n" + String(index + 1) + ".test")
            excessiveAnswers.append(
                Record(
                    name: owner,
                    type: DNSProtocol.canonicalNameRecordType,
                    data: target
                )
            )
            index += 1
        }
        expect(
            decode(makeResponse(answers: excessiveAnswers))
                == .rejected(.canonicalNameDepthExceeded),
            "unbounded CNAME chain exceeded the fixed resolver budget"
        )

        let conflictingAliases = makeResponse(
            answers: [
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: wireName("one.test")
                ),
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: wireName("two.test")
                ),
            ]
        )
        expect(decode(conflictingAliases) == .rejected(.conflictingCanonicalNames),
               "two different CNAME targets for one owner were accepted")

        let aliasAndAddress = makeResponse(
            answers: [
                Record(),
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: wireName("one.test")
                ),
            ]
        )
        expect(
            decode(aliasAndAddress) == .rejected(.conflictingAddressAndCanonicalName),
            "simultaneous A and CNAME records for one owner were accepted"
        )
    }

    private static func rejectsHostileCompressionPointersAndExpandedNames() {
        let answerOffset = 12 + wireName(hostname).count + 4

        let selfPointer = makeResponse(
            answers: [Record(name: pointer(answerOffset))]
        )
        expect(decode(selfPointer) == .rejected(.compressionPointerLoop),
               "self-referential DNS compression pointer was accepted")

        let forwardPointer = makeResponse(
            answers: [Record(name: pointer(answerOffset + 2))]
        )
        expect(
            decode(forwardPointer)
                == .rejected(.invalidCompressionPointer(answerOffset + 2)),
            "forward DNS compression pointer was accepted"
        )

        let headerPointer = makeResponse(answers: [Record(name: [0xc0, 0x00])])
        expect(
            decode(headerPointer) == .rejected(.invalidCompressionPointer(0)),
            "DNS compression pointer into header metadata was accepted"
        )

        let outsidePointer = makeResponse(answers: [Record(name: [0xff, 0xff])])
        expect(
            decode(outsidePointer)
                == .rejected(.invalidCompressionPointer(16_383)),
            "DNS compression pointer outside the datagram was accepted"
        )

        let reservedLabel = makeResponse(answers: [Record(name: [0x40, 0])])
        expect(decode(reservedLabel) == .rejected(.invalidLabelEncoding(0x40)),
               "reserved DNS label encoding was accepted")

        var excessiveJumps = makeResponse(
            answers: [
                Record(type: 16, data: [UInt8](repeating: 0, count: 34)),
                Record(name: [0xc0, 0x00]),
            ]
        )
        let firstRecordDataOffset = answerOffset + 2 + 10
        var index = 0
        while index < 17 {
            let currentOffset = firstRecordDataOffset + index * 2
            let target = index == 0 ? 12 : currentOffset - 2
            let compressed = pointer(target)
            excessiveJumps[currentOffset] = compressed[0]
            excessiveJumps[currentOffset + 1] = compressed[1]
            index += 1
        }
        let secondRecordOffset = firstRecordDataOffset + 34
        let lastPointer = pointer(firstRecordDataOffset + 32)
        excessiveJumps[secondRecordOffset] = lastPointer[0]
        excessiveJumps[secondRecordOffset + 1] = lastPointer[1]
        expect(decode(excessiveJumps) == .rejected(.compressionDepthExceeded),
               "DNS compression pointer chain exceeded its fixed jump budget")

        let sixtyThree = String(repeating: "a", count: 63)
        let maximumName = sixtyThree + "." + sixtyThree + "."
            + sixtyThree + "." + String(repeating: "z", count: 61)
        let overexpanded = makeResponse(
            questionName: maximumName,
            answers: [Record(name: [1, 120, 0xc0, 0x0c])]
        )
        expect(
            decode(overexpanded, expectedHostname: maximumName)
                == .rejected(.nameTooLong),
            "compressed DNS name expanded beyond the exact 255-octet limit"
        )
    }

    private static func enforcesStrictResourceSectionAndRecordBounds() {
        let response = makeResponse(answers: [Record()])
        let answerOffset = 12 + wireName(hostname).count + 4
        let recordLengthOffset = answerOffset + 2 + 8

        var invalidAddressLength = response
        invalidAddressLength[recordLengthOffset + 1] = 3
        invalidAddressLength.removeLast()
        expect(
            decode(invalidAddressLength)
                == .rejected(.invalidAddressRecordLength(3)),
            "non-four-octet IPv4 A-record data was accepted"
        )

        var truncatedRecord = response
        truncatedRecord[recordLengthOffset + 1] = 5
        expect(decode(truncatedRecord) == .rejected(.malformedResourceRecord),
               "A-record RDLENGTH exceeded the DNS datagram")

        var missingRecordHeader = response
        missingRecordHeader.removeLast(10)
        expect(
            decode(missingRecordHeader) == .rejected(.malformedResourceRecord),
            "truncated resource-record fixed header was accepted"
        )

        let truncatedCanonicalPointer = makeResponse(
            answers: [
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: [0xc0]
                ),
            ]
        )
        let canonicalDataOffset = answerOffset + 2 + 10
        expect(
            decode(truncatedCanonicalPointer)
                == .rejected(.invalidCompressionPointer(canonicalDataOffset)),
            "CNAME compression pointer crossed its RDLENGTH boundary"
        )

        let trailingCanonicalBytes = makeResponse(
            answers: [
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: wireName("alias.test") + [0]
                ),
            ]
        )
        expect(
            decode(trailingCanonicalBytes) == .rejected(.malformedCanonicalName),
            "CNAME RDATA accepted bytes beyond its encoded domain name"
        )

        let invalidCanonicalHost = makeResponse(
            answers: [
                Record(
                    type: DNSProtocol.canonicalNameRecordType,
                    data: [2, 95, 97, 0]
                ),
            ]
        )
        expect(decode(invalidCanonicalHost) == .rejected(.invalidHostnameLabel),
               "non-hostname CNAME label was accepted")

        var surplus = response
        surplus.append(0)
        expect(decode(surplus) == .rejected(.trailingBytes(1)),
               "undeclared bytes after all DNS sections were accepted")

        var tooManyRecords = response
        tooManyRecords[6] = 0
        tooManyRecords[7] = 65
        expect(
            decode(tooManyRecords) == .rejected(.tooManyResourceRecords(65)),
            "attacker-controlled DNS section counts bypassed the fixed budget"
        )
    }

    private static func ignoresAuthorityAndAdditionalAddressInjection() {
        let additionalOnly = makeResponse(additionals: [Record()])
        expect(decode(additionalOnly) == .rejected(.noMatchingAddress),
               "additional-section A record poisoned the answer")

        let authorityOnly = makeResponse(authorities: [Record()])
        expect(decode(authorityOnly) == .rejected(.noMatchingAddress),
               "authority-section A record poisoned the answer")

        let mixedSections = makeResponse(
            answers: [Record(ttl: 90, data: [203, 0, 113, 21])],
            authorities: [Record(data: [203, 0, 113, 22])],
            additionals: [Record(data: [203, 0, 113, 23])]
        )
        expect(
            decode(mixedSections) == .resolved(
                DNSResolution(
                    address: IPv4Address(203, 0, 113, 21),
                    timeToLiveSeconds: 90,
                    canonicalNameDepth: 0
                )
            ),
            "authority or additional records overrode the real answer"
        )

        let wrongClass = makeResponse(
            answers: [Record(recordClass: 3)]
        )
        expect(decode(wrongClass) == .rejected(.noMatchingAddress),
               "non-IN A answer matched the internet-class query")
    }

    private static func retriesAcrossMonotonicCounterWrapAndTimesOut() {
        var client = DNSClient(
            retryPolicy: DNSRetryPolicy(
                initialRetryTicks: 5,
                maximumRetryTicks: 20,
                queryTimeoutTicks: 40,
                maximumAttempts: 3
            )
        )
        let start = UInt64.max - 3
        let started = Array(hostname.utf8).withUnsafeBytes {
            client.start(
                hostname: $0,
                serverAddress: serverAddress,
                sourcePort: clientPort,
                transactionIdentifier: transactionIdentifier,
                nowTicks: start
            )
        }
        expect(started == .started, "DNS client did not start")
        expect(client.phase == .querying, "DNS client entered the wrong phase")
        expect(client.actionDue(nowTicks: start) == .sendQuery,
               "initial DNS query was not immediately due")
        expect(client.attempts == 0,
               "unsent DNS query consumed a transmission attempt")
        expect(client.actionDue(nowTicks: start) == .sendQuery,
               "ARP or transient link failure hid the pending DNS query")
        client.noteTransmitted(nowTicks: start)
        expect(client.attempts == 1, "first DNS send was not accounted")
        expect(client.actionDue(nowTicks: UInt64.max) == nil,
               "DNS retry fired before the wrapped deadline")
        expect(client.actionDue(nowTicks: 1) == .sendQuery,
               "first wrapped DNS retry was not due")
        expect(client.actionDue(nowTicks: 1) == .sendQuery,
               "pending retransmission was not immediately retryable")
        client.noteTransmitted(nowTicks: 1)
        expect(client.attempts == 2, "second DNS send was not accounted")
        expect(client.actionDue(nowTicks: 10) == nil,
               "exponential DNS retry fired one tick too early")
        expect(client.actionDue(nowTicks: 11) == .sendQuery,
               "second exponential DNS retry was not due")
        client.noteTransmitted(nowTicks: 11)
        expect(client.attempts == 3, "third DNS send was not accounted")
        expect(client.actionDue(nowTicks: 30) == nil,
               "DNS query exhausted attempts before its last reply window")
        expect(client.actionDue(nowTicks: 31) == .timedOut,
               "DNS query did not time out after the final retry window")
        expect(client.phase == .timedOut, "DNS timeout phase changed")
        expect(client.actionDue(nowTicks: 32) == nil,
               "DNS timeout was emitted more than once")
    }

    private static func bindsClientQueriesAndResponsesToOneTransaction() {
        var client = DNSClient(
            retryPolicy: DNSRetryPolicy(
                initialRetryTicks: 5,
                maximumRetryTicks: 20,
                queryTimeoutTicks: 30,
                maximumAttempts: 3
            )
        )
        let name = Array(hostname.utf8)
        name.withUnsafeBytes {
            expect(
                client.start(
                    hostname: $0,
                    serverAddress: serverAddress,
                    sourcePort: clientPort,
                    transactionIdentifier: transactionIdentifier,
                    nowTicks: 100
                ) == .started,
                "DNS client transaction did not start"
            )
        }

        var output = [UInt8](repeating: 0, count: 64)
        let query = output.withUnsafeMutableBytes { destination in
            Array("SWIFTOS.TEST.".utf8).withUnsafeBytes {
                client.encodeQuery(hostname: $0, into: destination)
            }
        }
        guard case .encoded(let queryByteCount) = query else {
            fail("case-insensitive equivalent active query was rejected")
        }
        expect(queryByteCount == 30, "client-owned DNS query length changed")

        let wrongQuery = output.withUnsafeMutableBytes { destination in
            Array("different.test".utf8).withUnsafeBytes {
                client.encodeQuery(hostname: $0, into: destination)
            }
        }
        expect(wrongQuery == .rejected(.hostnameDoesNotMatchActiveQuery),
               "active client encoded a different borrowed hostname")

        let response = makeResponse(
            answers: [Record(ttl: 75, data: [198, 51, 100, 75])]
        )
        let spoofed = response.withUnsafeBytes { packet in
            name.withUnsafeBytes {
                client.receive(
                    packet,
                    sourceAddress: otherServerAddress,
                    sourcePort: 53,
                    destinationPort: clientPort,
                    expectedHostname: $0,
                    nowTicks: 102
                )
            }
        }
        expect(spoofed == .rejected(.unexpectedSourceAddress(otherServerAddress)),
               "client accepted a DNS reply from an unconfigured resolver")
        expect(client.phase == .querying,
               "rejected spoofed reply ended the active DNS transaction")

        let resolved = response.withUnsafeBytes { packet in
            name.withUnsafeBytes {
                client.receive(
                    packet,
                    sourceAddress: serverAddress,
                    sourcePort: 53,
                    destinationPort: clientPort,
                    expectedHostname: $0,
                    nowTicks: 103
                )
            }
        }
        let expected = DNSResolution(
            address: IPv4Address(198, 51, 100, 75),
            timeToLiveSeconds: 75,
            canonicalNameDepth: 0
        )
        expect(resolved == .resolved(expected),
               "validated DNS response did not resolve the active transaction")
        expect(client.phase == .resolved && client.resolution == expected,
               "resolved DNS client did not persist scalar result state")
        expect(client.actionDue(nowTicks: 105) == nil,
               "resolved DNS transaction continued retransmitting")

        let ignored = response.withUnsafeBytes { packet in
            name.withUnsafeBytes {
                client.receive(
                    packet,
                    sourceAddress: serverAddress,
                    sourcePort: 53,
                    destinationPort: clientPort,
                    expectedHostname: $0,
                    nowTicks: 104
                )
            }
        }
        expect(ignored == .ignored, "resolved DNS transaction accepted replay")
        client.stop()
        expect(client.phase == .idle && client.resolution == nil,
               "DNS client stop did not clear transaction result state")
    }

    private static func ownsHostnameAcrossAsynchronousPollingTurns() {
        var client = DNSClient(
            retryPolicy: DNSRetryPolicy(
                initialRetryTicks: 4,
                maximumRetryTicks: 16,
                queryTimeoutTicks: 25,
                maximumAttempts: 3
            )
        )
        var ephemeralHostname = Array("SwIfToS.TeSt.".utf8)
        let started = ephemeralHostname.withUnsafeBytes {
            client.start(
                hostname: $0,
                serverAddress: serverAddress,
                sourcePort: clientPort,
                transactionIdentifier: transactionIdentifier,
                nowTicks: 40
            )
        }
        expect(started == .started,
               "DNS client rejected an asynchronously owned mixed-case name")

        // The caller's original command buffer is overwritten before the next
        // poll, exactly as an asynchronous monitor command line would be.
        var index = 0
        while index < ephemeralHostname.count {
            ephemeralHostname[index] = 120
            index += 1
        }

        expect(client.actionDue(nowTicks: 40) == .sendQuery,
               "owned DNS hostname did not survive until the next poll")
        var output = [UInt8](repeating: 0, count: 64)
        let encoded = output.withUnsafeMutableBytes {
            client.encodeQuery(into: $0)
        }
        guard case .encoded(let byteCount) = encoded else {
            fail("owned DNS hostname could not encode after caller mutation")
        }
        expect(byteCount == 30,
               "owned, rooted DNS hostname changed its presentation length")
        expect(output[13] == 83 && output[14] == 119,
               "DNS client retained the caller pointer instead of inline bytes")
        client.noteTransmitted(nowTicks: 40)

        let response = makeResponse(
            questionName: "swiftos.test",
            answers: [Record(ttl: 31, data: [203, 0, 113, 31])]
        )
        let resolved = response.withUnsafeBytes {
            client.receive(
                $0,
                sourceAddress: serverAddress,
                sourcePort: DNSProtocol.serverPort,
                destinationPort: clientPort,
                nowTicks: 41
            )
        }
        expect(
            resolved == .resolved(
                DNSResolution(
                    address: IPv4Address(203, 0, 113, 31),
                    timeToLiveSeconds: 31,
                    canonicalNameDepth: 0
                )
            ),
            "owned DNS hostname did not validate an asynchronous response"
        )

        let inactiveEncode = output.withUnsafeMutableBytes {
            client.encodeQuery(into: $0)
        }
        expect(inactiveEncode == .rejected(.clientNotQuerying),
               "resolved client continued encoding owned DNS queries")
    }

    private static func normalizesRetryPoliciesAndRejectsInvalidClientEndpoints() {
        let policy = DNSRetryPolicy(
            initialRetryTicks: 0,
            maximumRetryTicks: 0,
            queryTimeoutTicks: 0,
            maximumAttempts: 0
        )
        expect(policy.initialRetryTicks == 1, "zero DNS retry interval remained zero")
        expect(policy.maximumRetryTicks == 1, "maximum DNS retry fell below initial")
        expect(policy.queryTimeoutTicks == 1, "zero DNS timeout remained zero")
        expect(policy.maximumAttempts == 1, "zero DNS attempts prevented all sends")

        var client = DNSClient(retryPolicy: policy)
        let name = Array(hostname.utf8)
        let invalidServers: [IPv4Address] = [
            .unspecified,
            .limitedBroadcast,
            IPv4Address(224, 0, 0, 53),
        ]
        for invalidServer in invalidServers {
            let rejected = name.withUnsafeBytes {
                client.start(
                    hostname: $0,
                    serverAddress: invalidServer,
                    sourcePort: clientPort,
                    transactionIdentifier: 1,
                    nowTicks: 0
                )
            }
            expect(rejected == .rejected(.invalidServerAddress(invalidServer)),
                   "non-unicast DNS resolver endpoint was accepted")
        }

        let invalidPort = name.withUnsafeBytes {
            client.start(
                hostname: $0,
                serverAddress: serverAddress,
                sourcePort: 0,
                transactionIdentifier: 1,
                nowTicks: 0
            )
        }
        expect(invalidPort == .rejected(.invalidSourcePort(0)),
               "zero DNS client UDP source port was accepted")

        let invalidHostname = Array("-invalid.test".utf8).withUnsafeBytes {
            client.start(
                hostname: $0,
                serverAddress: serverAddress,
                sourcePort: clientPort,
                transactionIdentifier: 1,
                nowTicks: 0
            )
        }
        expect(
            invalidHostname == .rejected(
                .invalidHostname(.invalidLabelBoundary)
            ),
            "DNS client started with an invalid presentation hostname"
        )

        name.withUnsafeBytes {
            expect(
                client.start(
                    hostname: $0,
                    serverAddress: serverAddress,
                    sourcePort: clientPort,
                    transactionIdentifier: transactionIdentifier,
                    nowTicks: 10
                ) == .started,
                "normalized one-attempt DNS client did not start"
            )
        }
        let response = makeResponse(answers: [Record()])
        let expired = response.withUnsafeBytes { packet in
            name.withUnsafeBytes {
                client.receive(
                    packet,
                    sourceAddress: serverAddress,
                    sourcePort: 53,
                    destinationPort: clientPort,
                    expectedHostname: $0,
                    nowTicks: 11
                )
            }
        }
        expect(expired == .timedOut && client.phase == .timedOut,
               "late DNS response revived an expired transaction")
    }

    private static func decode(
        _ response: [UInt8],
        sourceAddress: IPv4Address = DNSClientTests.serverAddress,
        sourcePort: UInt16 = DNSProtocol.serverPort,
        destinationPort: UInt16 = DNSClientTests.clientPort,
        expectedHostname: String = DNSClientTests.hostname
    ) -> DNSResponseDecodeResult {
        response.withUnsafeBytes { packet in
            Array(expectedHostname.utf8).withUnsafeBytes { name in
                DNSResponseDecoder.decode(
                    packet,
                    sourceAddress: sourceAddress,
                    sourcePort: sourcePort,
                    destinationPort: destinationPort,
                    expectedServerAddress: serverAddress,
                    expectedDestinationPort: clientPort,
                    expectedTransactionIdentifier: transactionIdentifier,
                    expectedHostname: name
                )
            }
        }
    }

    private static func makeResponse(
        questionName: String = DNSClientTests.hostname,
        flags: UInt16 = 0x8180,
        answers: [Record] = [],
        authorities: [Record] = [],
        additionals: [Record] = []
    ) -> [UInt8] {
        var result: [UInt8] = []
        appendUInt16(transactionIdentifier, to: &result)
        appendUInt16(flags, to: &result)
        appendUInt16(1, to: &result)
        appendUInt16(UInt16(answers.count), to: &result)
        appendUInt16(UInt16(authorities.count), to: &result)
        appendUInt16(UInt16(additionals.count), to: &result)
        result.append(contentsOf: wireName(questionName))
        appendUInt16(DNSProtocol.addressRecordType, to: &result)
        appendUInt16(DNSProtocol.internetClass, to: &result)
        for record in answers {
            appendRecord(record, to: &result)
        }
        for record in authorities {
            appendRecord(record, to: &result)
        }
        for record in additionals {
            appendRecord(record, to: &result)
        }
        return result
    }

    private static func appendRecord(_ record: Record, to bytes: inout [UInt8]) {
        bytes.append(contentsOf: record.name)
        appendUInt16(record.type, to: &bytes)
        appendUInt16(record.recordClass, to: &bytes)
        bytes.append(UInt8(truncatingIfNeeded: record.ttl >> 24))
        bytes.append(UInt8(truncatingIfNeeded: record.ttl >> 16))
        bytes.append(UInt8(truncatingIfNeeded: record.ttl >> 8))
        bytes.append(UInt8(truncatingIfNeeded: record.ttl))
        appendUInt16(UInt16(record.data.count), to: &bytes)
        bytes.append(contentsOf: record.data)
    }

    private static func appendUInt16(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    private static func pointer(_ destination: Int) -> [UInt8] {
        precondition(destination >= 0 && destination < 0x4000)
        return [
            0xc0 | UInt8(truncatingIfNeeded: destination >> 8),
            UInt8(truncatingIfNeeded: destination),
        ]
    }

    private static func wireName(_ presentation: String) -> [UInt8] {
        let bytes = Array(presentation.utf8)
        var result: [UInt8] = []
        var offset = 0
        while offset < bytes.count {
            let labelStart = offset
            while offset < bytes.count, bytes[offset] != 46 {
                offset += 1
            }
            let labelByteCount = offset - labelStart
            if labelByteCount == 0 {
                break
            }
            result.append(UInt8(labelByteCount))
            result.append(contentsOf: bytes[labelStart..<offset])
            if offset < bytes.count {
                offset += 1
            }
        }
        result.append(0)
        return result
    }

    private static func expectHostnameRejection(
        _ hostname: [UInt8],
        _ expected: DNSHostnameRejection
    ) {
        var output = [UInt8](repeating: 0xa5, count: 512)
        let result = output.withUnsafeMutableBytes { destination in
            hostname.withUnsafeBytes {
                DNSQueryEncoder.encode(
                    hostname: $0,
                    transactionIdentifier: 1,
                    into: destination
                )
            }
        }
        expect(
            result == .rejected(.invalidHostname(expected)),
            "invalid hostname was not rejected with its exact syntax error"
        )
        expect(output.allSatisfy { $0 == 0xa5 },
               "invalid hostname partially mutated the DNS query buffer")
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        if !condition() {
            fail(message)
        }
    }

    private static func fail(_ message: String) -> Never {
        fatalError(message)
    }
}
