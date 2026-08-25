/// Allocation-free DNS-over-UDP query and response handling.
///
/// DNS messages are intentionally limited to the original 512-byte UDP
/// envelope: queries do not advertise EDNS, and truncated replies require a
/// future TCP-capable resolver. Borrowed packet and hostname buffers never
/// escape an encoder, decoder, or client call.
enum DNSProtocol {
    static let serverPort: UInt16 = 53
    static let headerByteCount = 12
    static let maximumDatagramByteCount = 512
    static let maximumLabelByteCount = 63
    static let maximumNameWireByteCount = 255
    static let maximumCompressionJumps = 16
    static let maximumCanonicalNameDepth = 8
    static let maximumResourceRecordCount = 64

    static let addressRecordType: UInt16 = 1
    static let canonicalNameRecordType: UInt16 = 5
    static let internetClass: UInt16 = 1
    static let recursionDesiredFlag: UInt16 = 0x0100
}

enum DNSHostnameRejection: Equatable {
    case invalidBuffer
    case emptyHostname
    case emptyLabel
    case labelTooLong(Int)
    case nameTooLong(Int)
    case invalidCharacter(UInt8)
    case invalidLabelBoundary
}

private struct DNSValidatedHostname {
    let wireByteCount: Int
    let fingerprint: UInt64
}

private enum DNSHostnameValidationResult {
    case valid(DNSValidatedHostname)
    case rejected(DNSHostnameRejection)
}

private enum DNSHostname {
    private static let fingerprintOffset: UInt64 = 14_695_981_039_346_656_037
    private static let fingerprintPrime: UInt64 = 1_099_511_628_211

    @inline(__always)
    static func lowercaseASCII(_ byte: UInt8) -> UInt8 {
        byte >= 65 && byte <= 90 ? byte + 32 : byte
    }

    @inline(__always)
    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122)
            || (byte >= 48 && byte <= 57)
    }

    static func validate(
        _ hostname: UnsafeRawBufferPointer
    ) -> DNSHostnameValidationResult {
        guard NetworkWire.contains(
                  hostname,
                  offset: 0,
                  count: hostname.count
              )
        else {
            return .rejected(.invalidBuffer)
        }
        guard hostname.count != 0 else {
            return .rejected(.emptyHostname)
        }
        // A 255-octet wire name has at most 253 presentation characters,
        // or 254 when its optional trailing root dot is included.
        guard hostname.count < DNSProtocol.maximumNameWireByteCount else {
            return .rejected(.nameTooLong(hostname.count))
        }

        var wireByteCount = 1
        var fingerprint = fingerprintOffset
        var labelByteCount = 0
        var index = 0

        while index < hostname.count {
            let byte = hostname[index]
            if byte == 46 {
                guard labelByteCount != 0 else {
                    return .rejected(.emptyLabel)
                }
                guard isAlphanumeric(hostname[index - 1]) else {
                    return .rejected(.invalidLabelBoundary)
                }
                guard wireByteCount
                    <= DNSProtocol.maximumNameWireByteCount
                        - 1 - labelByteCount
                else {
                    return .rejected(.nameTooLong(hostname.count))
                }
                wireByteCount += 1 + labelByteCount
                labelByteCount = 0

                if index + 1 < hostname.count {
                    fingerprint ^= UInt64(byte)
                    fingerprint &*= fingerprintPrime
                }
                index += 1
                continue
            }

            guard isAlphanumeric(byte) || byte == 45 else {
                return .rejected(.invalidCharacter(byte))
            }
            guard labelByteCount != 0 || isAlphanumeric(byte) else {
                return .rejected(.invalidLabelBoundary)
            }
            labelByteCount += 1
            guard labelByteCount <= DNSProtocol.maximumLabelByteCount else {
                return .rejected(.labelTooLong(labelByteCount))
            }
            fingerprint ^= UInt64(lowercaseASCII(byte))
            fingerprint &*= fingerprintPrime
            index += 1
        }

        if labelByteCount != 0 {
            guard isAlphanumeric(hostname[hostname.count - 1]) else {
                return .rejected(.invalidLabelBoundary)
            }
            guard wireByteCount
                <= DNSProtocol.maximumNameWireByteCount
                    - 1 - labelByteCount
            else {
                return .rejected(.nameTooLong(hostname.count))
            }
            wireByteCount += 1 + labelByteCount
        } else {
            // A root-only presentation name has no usable A-record hostname.
            guard wireByteCount != 1 else {
                return .rejected(.emptyHostname)
            }
        }

        return .valid(
            DNSValidatedHostname(
                wireByteCount: wireByteCount,
                fingerprint: fingerprint
            )
        )
    }

    static func validatesHostLabel(
        _ message: UnsafeRawBufferPointer,
        offset: Int,
        byteCount: Int
    ) -> Bool {
        guard byteCount != 0,
              NetworkWire.contains(message, offset: offset, count: byteCount),
              isAlphanumeric(message[offset]),
              isAlphanumeric(message[offset + byteCount - 1])
        else {
            return false
        }

        var index = 0
        while index < byteCount {
            let byte = message[offset + index]
            guard isAlphanumeric(byte) || byte == 45 else { return false }
            index += 1
        }
        return true
    }
}

enum DNSQueryEncodeRejection: Equatable {
    case invalidHostname(DNSHostnameRejection)
    case outputBufferTooSmall(required: Int, available: Int)
    case invalidOutputBuffer
    case clientNotQuerying
    case hostnameDoesNotMatchActiveQuery
}

enum DNSQueryEncodeResult: Equatable {
    case encoded(byteCount: Int)
    case rejected(DNSQueryEncodeRejection)
}

enum DNSQueryEncoder {
    static func encode(
        hostname: UnsafeRawBufferPointer,
        transactionIdentifier: UInt16,
        into output: UnsafeMutableRawBufferPointer
    ) -> DNSQueryEncodeResult {
        let validatedHostname: DNSValidatedHostname
        switch DNSHostname.validate(hostname) {
        case .valid(let validated):
            validatedHostname = validated
        case .rejected(let rejection):
            return .rejected(.invalidHostname(rejection))
        }

        let required = DNSProtocol.headerByteCount
            + validatedHostname.wireByteCount + 4
        guard output.count >= required else {
            return .rejected(
                .outputBufferTooSmall(
                    required: required,
                    available: output.count
                )
            )
        }
        guard NetworkWire.contains(output, offset: 0, count: required),
              NetworkWire.zero(
                  output,
                  offset: 0,
                  count: DNSProtocol.headerByteCount
              ),
              NetworkWire.writeUInt16BE(
                  transactionIdentifier,
                  to: output,
                  at: 0
              ),
              NetworkWire.writeUInt16BE(
                  DNSProtocol.recursionDesiredFlag,
                  to: output,
                  at: 2
              ),
              NetworkWire.writeUInt16BE(1, to: output, at: 4)
        else {
            return .rejected(.invalidOutputBuffer)
        }

        var sourceIndex = 0
        var destinationIndex = DNSProtocol.headerByteCount
        while sourceIndex < hostname.count {
            let labelStart = sourceIndex
            while sourceIndex < hostname.count,
                  hostname[sourceIndex] != 46 {
                sourceIndex += 1
            }
            let labelByteCount = sourceIndex - labelStart
            if labelByteCount == 0 {
                break
            }
            output[destinationIndex] = UInt8(labelByteCount)
            destinationIndex += 1

            var labelIndex = 0
            while labelIndex < labelByteCount {
                output[destinationIndex + labelIndex] =
                    hostname[labelStart + labelIndex]
                labelIndex += 1
            }
            destinationIndex += labelByteCount
            if sourceIndex < hostname.count {
                sourceIndex += 1
            }
        }

        output[destinationIndex] = 0
        destinationIndex += 1
        guard NetworkWire.writeUInt16BE(
                  DNSProtocol.addressRecordType,
                  to: output,
                  at: destinationIndex
              ),
              NetworkWire.writeUInt16BE(
                  DNSProtocol.internetClass,
                  to: output,
                  at: destinationIndex + 2
              )
        else {
            return .rejected(.invalidOutputBuffer)
        }
        return .encoded(byteCount: required)
    }
}

struct DNSResolution: Equatable {
    let address: IPv4Address
    let timeToLiveSeconds: UInt32
    let canonicalNameDepth: Int
}

enum DNSResponseRejection: Equatable {
    case invalidBuffer
    case packetTooShort(required: Int, available: Int)
    case packetTooLarge(maximum: Int, available: Int)
    case unexpectedSourceAddress(IPv4Address)
    case unexpectedSourcePort(UInt16)
    case unexpectedDestinationPort(UInt16)
    case transactionMismatch(UInt16)
    case notResponse
    case unsupportedOperation(UInt8)
    case truncatedResponse
    case reservedFlagSet
    case invalidQuestionCount(UInt16)
    case tooManyResourceRecords(Int)
    case invalidExpectedHostname(DNSHostnameRejection)
    case malformedName
    case invalidLabelEncoding(UInt8)
    case invalidCompressionPointer(Int)
    case compressionPointerLoop
    case compressionDepthExceeded
    case nameTooLong
    case invalidHostnameLabel
    case questionNameMismatch
    case questionTypeMismatch(UInt16)
    case questionClassMismatch(UInt16)
    case responseError(UInt8)
    case malformedResourceRecord
    case invalidAddressRecordLength(Int)
    case malformedCanonicalName
    case trailingBytes(Int)
    case conflictingCanonicalNames
    case conflictingAddressAndCanonicalName
    case canonicalNameLoop
    case canonicalNameDepthExceeded
    case noMatchingAddress
}

enum DNSResponseDecodeResult: Equatable {
    case resolved(DNSResolution)
    case rejected(DNSResponseRejection)
}

private enum DNSNameReadResult {
    case label(offset: Int, byteCount: Int)
    case end
    case rejected(DNSResponseRejection)
}

private struct DNSNameReader {
    private let message: UnsafeRawBufferPointer
    private let initialLimit: Int
    private var offset: Int
    private var hasJumped = false
    private var jumpCount = 0
    private var expandedByteCount = 0
    private var hasEnded = false

    private(set) var nextOffset: Int?

    init(
        message: UnsafeRawBufferPointer,
        offset: Int,
        initialLimit: Int
    ) {
        self.message = message
        self.offset = offset
        self.initialLimit = initialLimit
    }

    mutating func next() -> DNSNameReadResult {
        guard !hasEnded else { return .end }

        while true {
            let limit = hasJumped ? message.count : initialLimit
            guard offset >= DNSProtocol.headerByteCount,
                  offset < limit,
                  NetworkWire.contains(message, offset: offset, count: 1)
            else {
                return .rejected(.malformedName)
            }

            let marker = message[offset]
            if marker == 0 {
                guard expandedByteCount
                    < DNSProtocol.maximumNameWireByteCount
                else {
                    return .rejected(.nameTooLong)
                }
                expandedByteCount += 1
                if !hasJumped {
                    nextOffset = offset + 1
                }
                hasEnded = true
                return .end
            }

            let encoding = marker & 0xc0
            if encoding == 0xc0 {
                guard offset + 1 < limit,
                      let pointer = NetworkWire.readUInt16BE(
                          message,
                          at: offset
                      )
                else {
                    return .rejected(.invalidCompressionPointer(offset))
                }
                let destination = Int(pointer & 0x3fff)
                if destination == offset {
                    return .rejected(.compressionPointerLoop)
                }
                // RFC 1035 pointers refer only to a prior occurrence. This
                // prevents forward-reference cycles without a visited bitmap.
                guard destination >= DNSProtocol.headerByteCount,
                      destination < offset,
                      destination < message.count
                else {
                    return .rejected(.invalidCompressionPointer(destination))
                }
                guard jumpCount < DNSProtocol.maximumCompressionJumps else {
                    return .rejected(.compressionDepthExceeded)
                }
                jumpCount += 1
                if !hasJumped {
                    nextOffset = offset + 2
                    hasJumped = true
                }
                offset = destination
                continue
            }

            guard encoding == 0 else {
                return .rejected(.invalidLabelEncoding(marker))
            }
            let labelByteCount = Int(marker)
            guard labelByteCount <= DNSProtocol.maximumLabelByteCount,
                  offset <= limit - 1,
                  labelByteCount <= limit - offset - 1,
                  NetworkWire.contains(
                      message,
                      offset: offset + 1,
                      count: labelByteCount
                  )
            else {
                return .rejected(.malformedName)
            }
            guard expandedByteCount
                <= DNSProtocol.maximumNameWireByteCount
                    - 2 - labelByteCount
            else {
                return .rejected(.nameTooLong)
            }

            expandedByteCount += 1 + labelByteCount
            let labelOffset = offset + 1
            offset = labelOffset + labelByteCount
            return .label(offset: labelOffset, byteCount: labelByteCount)
        }
    }
}

private enum DNSNameValidationResult {
    case valid(nextOffset: Int)
    case rejected(DNSResponseRejection)
}

private enum DNSNameComparisonResult {
    case equal(nextOffset: Int)
    case different
    case rejected(DNSResponseRejection)
}

private enum DNSNameCodec {
    static func validate(
        _ message: UnsafeRawBufferPointer,
        at offset: Int,
        initialLimit: Int,
        requireHostname: Bool
    ) -> DNSNameValidationResult {
        var reader = DNSNameReader(
            message: message,
            offset: offset,
            initialLimit: initialLimit
        )
        var sawLabel = false

        while true {
            switch reader.next() {
            case .label(let labelOffset, let labelByteCount):
                if requireHostname,
                   !DNSHostname.validatesHostLabel(
                       message,
                       offset: labelOffset,
                       byteCount: labelByteCount
                   ) {
                    return .rejected(.invalidHostnameLabel)
                }
                sawLabel = true
            case .end:
                guard !requireHostname || sawLabel,
                      let nextOffset = reader.nextOffset
                else {
                    return .rejected(.invalidHostnameLabel)
                }
                return .valid(nextOffset: nextOffset)
            case .rejected(let rejection):
                return .rejected(rejection)
            }
        }
    }

    static func compare(
        _ message: UnsafeRawBufferPointer,
        nameAt offset: Int,
        to hostname: UnsafeRawBufferPointer
    ) -> DNSNameComparisonResult {
        var reader = DNSNameReader(
            message: message,
            offset: offset,
            initialLimit: message.count
        )
        var hostnameOffset = 0

        while true {
            switch reader.next() {
            case .label(let labelOffset, let labelByteCount):
                let hostnameLabelStart = hostnameOffset
                while hostnameOffset < hostname.count,
                      hostname[hostnameOffset] != 46 {
                    hostnameOffset += 1
                }
                guard hostnameOffset - hostnameLabelStart == labelByteCount
                else {
                    return .different
                }

                var index = 0
                while index < labelByteCount {
                    guard DNSHostname.lowercaseASCII(
                        message[labelOffset + index]
                    ) == DNSHostname.lowercaseASCII(
                        hostname[hostnameLabelStart + index]
                    ) else {
                        return .different
                    }
                    index += 1
                }
                if hostnameOffset < hostname.count {
                    hostnameOffset += 1
                }
            case .end:
                guard hostnameOffset == hostname.count,
                      let nextOffset = reader.nextOffset
                else {
                    return .different
                }
                return .equal(nextOffset: nextOffset)
            case .rejected(let rejection):
                return .rejected(rejection)
            }
        }
    }

    static func compare(
        _ message: UnsafeRawBufferPointer,
        firstNameAt firstOffset: Int,
        secondNameAt secondOffset: Int
    ) -> DNSNameComparisonResult {
        var first = DNSNameReader(
            message: message,
            offset: firstOffset,
            initialLimit: message.count
        )
        var second = DNSNameReader(
            message: message,
            offset: secondOffset,
            initialLimit: message.count
        )

        while true {
            let firstLabel = first.next()
            let secondLabel = second.next()
            switch (firstLabel, secondLabel) {
            case (.end, .end):
                guard let nextOffset = first.nextOffset else {
                    return .rejected(.malformedName)
                }
                return .equal(nextOffset: nextOffset)
            case (
                .label(let firstLabelOffset, let firstLabelByteCount),
                .label(let secondLabelOffset, let secondLabelByteCount)
            ):
                guard firstLabelByteCount == secondLabelByteCount else {
                    return .different
                }
                var index = 0
                while index < firstLabelByteCount {
                    guard DNSHostname.lowercaseASCII(
                        message[firstLabelOffset + index]
                    ) == DNSHostname.lowercaseASCII(
                        message[secondLabelOffset + index]
                    ) else {
                        return .different
                    }
                    index += 1
                }
            case (.rejected(let rejection), _):
                return .rejected(rejection)
            case (_, .rejected(let rejection)):
                return .rejected(rejection)
            default:
                return .different
            }
        }
    }
}

private struct DNSResourceRecord {
    let nameOffset: Int
    let type: UInt16
    let recordClass: UInt16
    let timeToLiveSeconds: UInt32
    let dataOffset: Int
    let dataByteCount: Int
    let nextOffset: Int
}

private enum DNSResourceRecordResult {
    case decoded(DNSResourceRecord)
    case rejected(DNSResponseRejection)
}

enum DNSResponseDecoder {
    static func decode(
        _ input: UnsafeRawBufferPointer,
        sourceAddress: IPv4Address,
        sourcePort: UInt16,
        destinationPort: UInt16,
        expectedServerAddress: IPv4Address,
        expectedDestinationPort: UInt16,
        expectedTransactionIdentifier: UInt16,
        expectedHostname: UnsafeRawBufferPointer
    ) -> DNSResponseDecodeResult {
        guard sourceAddress == expectedServerAddress else {
            return .rejected(.unexpectedSourceAddress(sourceAddress))
        }
        guard sourcePort == DNSProtocol.serverPort else {
            return .rejected(.unexpectedSourcePort(sourcePort))
        }
        guard destinationPort == expectedDestinationPort else {
            return .rejected(.unexpectedDestinationPort(destinationPort))
        }
        guard NetworkWire.contains(input, offset: 0, count: input.count) else {
            return .rejected(.invalidBuffer)
        }
        guard input.count >= DNSProtocol.headerByteCount else {
            return .rejected(
                .packetTooShort(
                    required: DNSProtocol.headerByteCount,
                    available: input.count
                )
            )
        }
        guard input.count <= DNSProtocol.maximumDatagramByteCount else {
            return .rejected(
                .packetTooLarge(
                    maximum: DNSProtocol.maximumDatagramByteCount,
                    available: input.count
                )
            )
        }

        switch DNSHostname.validate(expectedHostname) {
        case .valid:
            break
        case .rejected(let rejection):
            return .rejected(.invalidExpectedHostname(rejection))
        }

        guard let transactionIdentifier = NetworkWire.readUInt16BE(
                  input,
                  at: 0
              ),
              let flags = NetworkWire.readUInt16BE(input, at: 2),
              let questionCount = NetworkWire.readUInt16BE(input, at: 4),
              let answerCount = NetworkWire.readUInt16BE(input, at: 6),
              let authorityCount = NetworkWire.readUInt16BE(input, at: 8),
              let additionalCount = NetworkWire.readUInt16BE(input, at: 10)
        else {
            return .rejected(.invalidBuffer)
        }
        guard transactionIdentifier == expectedTransactionIdentifier else {
            return .rejected(.transactionMismatch(transactionIdentifier))
        }
        guard flags & 0x8000 != 0 else { return .rejected(.notResponse) }
        let operation = UInt8((flags >> 11) & 0x0f)
        guard operation == 0 else {
            return .rejected(.unsupportedOperation(operation))
        }
        guard flags & 0x0200 == 0 else {
            return .rejected(.truncatedResponse)
        }
        guard flags & 0x0040 == 0 else {
            return .rejected(.reservedFlagSet)
        }
        guard questionCount == 1 else {
            return .rejected(.invalidQuestionCount(questionCount))
        }

        let totalRecordCount = Int(answerCount)
            + Int(authorityCount) + Int(additionalCount)
        guard totalRecordCount <= DNSProtocol.maximumResourceRecordCount
        else {
            return .rejected(.tooManyResourceRecords(totalRecordCount))
        }

        let questionNameOffset = DNSProtocol.headerByteCount
        let questionEnd: Int
        switch DNSNameCodec.compare(
            input,
            nameAt: questionNameOffset,
            to: expectedHostname
        ) {
        case .equal(let nextOffset):
            questionEnd = nextOffset
        case .different:
            return .rejected(.questionNameMismatch)
        case .rejected(let rejection):
            return .rejected(rejection)
        }

        guard let questionType = NetworkWire.readUInt16BE(
                  input,
                  at: questionEnd
              ),
              let questionClass = NetworkWire.readUInt16BE(
                  input,
                  at: questionEnd + 2
              )
        else {
            return .rejected(.malformedResourceRecord)
        }
        guard questionType == DNSProtocol.addressRecordType else {
            return .rejected(.questionTypeMismatch(questionType))
        }
        guard questionClass == DNSProtocol.internetClass else {
            return .rejected(.questionClassMismatch(questionClass))
        }

        let responseCode = UInt8(flags & 0x000f)
        guard responseCode == 0 else {
            return .rejected(.responseError(responseCode))
        }

        let answersOffset = questionEnd + 4
        var cursor = answersOffset
        var recordIndex = 0
        while recordIndex < totalRecordCount {
            let record: DNSResourceRecord
            switch decodeRecord(input, at: cursor) {
            case .decoded(let decoded):
                record = decoded
            case .rejected(let rejection):
                return .rejected(rejection)
            }

            if record.type == DNSProtocol.addressRecordType,
               record.recordClass == DNSProtocol.internetClass,
               record.dataByteCount != 4 {
                return .rejected(
                    .invalidAddressRecordLength(record.dataByteCount)
                )
            }
            if record.type == DNSProtocol.canonicalNameRecordType,
               record.recordClass == DNSProtocol.internetClass {
                switch DNSNameCodec.validate(
                    input,
                    at: record.dataOffset,
                    initialLimit: record.nextOffset,
                    requireHostname: true
                ) {
                case .valid(let nameEnd):
                    guard nameEnd == record.nextOffset else {
                        return .rejected(.malformedCanonicalName)
                    }
                case .rejected(let rejection):
                    return .rejected(rejection)
                }
            }

            cursor = record.nextOffset
            recordIndex += 1
        }
        guard cursor == input.count else {
            return .rejected(.trailingBytes(input.count - cursor))
        }

        return resolveAddress(
            input,
            questionNameOffset: questionNameOffset,
            answersOffset: answersOffset,
            answerCount: Int(answerCount)
        )
    }

    private static func decodeRecord(
        _ input: UnsafeRawBufferPointer,
        at offset: Int
    ) -> DNSResourceRecordResult {
        let recordHeaderOffset: Int
        switch DNSNameCodec.validate(
            input,
            at: offset,
            initialLimit: input.count,
            requireHostname: false
        ) {
        case .valid(let nameEnd):
            recordHeaderOffset = nameEnd
        case .rejected(let rejection):
            return .rejected(rejection)
        }

        guard NetworkWire.contains(
                  input,
                  offset: recordHeaderOffset,
                  count: 10
              ),
              let type = NetworkWire.readUInt16BE(
                  input,
                  at: recordHeaderOffset
              ),
              let recordClass = NetworkWire.readUInt16BE(
                  input,
                  at: recordHeaderOffset + 2
              ),
              let timeToLiveSeconds = NetworkWire.readUInt32BE(
                  input,
                  at: recordHeaderOffset + 4
              ),
              let dataByteCount = NetworkWire.readUInt16BE(
                  input,
                  at: recordHeaderOffset + 8
              )
        else {
            return .rejected(.malformedResourceRecord)
        }
        let dataOffset = recordHeaderOffset + 10
        guard NetworkWire.contains(
                  input,
                  offset: dataOffset,
                  count: Int(dataByteCount)
              )
        else {
            return .rejected(.malformedResourceRecord)
        }

        return .decoded(
            DNSResourceRecord(
                nameOffset: offset,
                type: type,
                recordClass: recordClass,
                timeToLiveSeconds: timeToLiveSeconds,
                dataOffset: dataOffset,
                dataByteCount: Int(dataByteCount),
                nextOffset: dataOffset + Int(dataByteCount)
            )
        )
    }

    private static func resolveAddress(
        _ input: UnsafeRawBufferPointer,
        questionNameOffset: Int,
        answersOffset: Int,
        answerCount: Int
    ) -> DNSResponseDecodeResult {
        var soughtNameOffset = questionNameOffset
        var minimumCanonicalTTL = UInt32.max
        var canonicalNameDepth = 0

        while true {
            var cursor = answersOffset
            var answerIndex = 0
            var selectedAddress: IPv4Address?
            var selectedAddressTTL: UInt32 = 0
            var canonicalNameOffset: Int?
            var canonicalNameTTL: UInt32 = 0

            while answerIndex < answerCount {
                let record: DNSResourceRecord
                switch decodeRecord(input, at: cursor) {
                case .decoded(let decoded):
                    record = decoded
                case .rejected(let rejection):
                    return .rejected(rejection)
                }
                cursor = record.nextOffset
                answerIndex += 1

                guard record.recordClass == DNSProtocol.internetClass else {
                    continue
                }
                switch DNSNameCodec.compare(
                    input,
                    firstNameAt: record.nameOffset,
                    secondNameAt: soughtNameOffset
                ) {
                case .different:
                    continue
                case .rejected(let rejection):
                    return .rejected(rejection)
                case .equal:
                    break
                }

                if record.type == DNSProtocol.addressRecordType {
                    guard canonicalNameOffset == nil else {
                        return .rejected(.conflictingAddressAndCanonicalName)
                    }
                    if selectedAddress == nil {
                        guard let address = IPv4Address.decode(
                            from: input,
                            at: record.dataOffset
                        ) else {
                            return .rejected(.malformedResourceRecord)
                        }
                        selectedAddress = address
                        selectedAddressTTL = record.timeToLiveSeconds
                    }
                } else if record.type == DNSProtocol.canonicalNameRecordType {
                    guard selectedAddress == nil else {
                        return .rejected(.conflictingAddressAndCanonicalName)
                    }
                    if let previousCanonicalNameOffset = canonicalNameOffset {
                        switch DNSNameCodec.compare(
                            input,
                            firstNameAt: previousCanonicalNameOffset,
                            secondNameAt: record.dataOffset
                        ) {
                        case .equal:
                            if record.timeToLiveSeconds < canonicalNameTTL {
                                canonicalNameTTL = record.timeToLiveSeconds
                            }
                        case .different:
                            return .rejected(.conflictingCanonicalNames)
                        case .rejected(let rejection):
                            return .rejected(rejection)
                        }
                    } else {
                        canonicalNameOffset = record.dataOffset
                        canonicalNameTTL = record.timeToLiveSeconds
                    }
                }
            }

            if let address = selectedAddress {
                let effectiveTTL = selectedAddressTTL < minimumCanonicalTTL
                    ? selectedAddressTTL : minimumCanonicalTTL
                return .resolved(
                    DNSResolution(
                        address: address,
                        timeToLiveSeconds: effectiveTTL,
                        canonicalNameDepth: canonicalNameDepth
                    )
                )
            }
            guard let nextCanonicalNameOffset = canonicalNameOffset else {
                return .rejected(.noMatchingAddress)
            }
            guard canonicalNameDepth < DNSProtocol.maximumCanonicalNameDepth
            else {
                return .rejected(.canonicalNameDepthExceeded)
            }

            switch DNSNameCodec.compare(
                input,
                firstNameAt: nextCanonicalNameOffset,
                secondNameAt: soughtNameOffset
            ) {
            case .equal:
                return .rejected(.canonicalNameLoop)
            case .rejected(let rejection):
                return .rejected(rejection)
            case .different:
                break
            }
            switch DNSNameCodec.compare(
                input,
                firstNameAt: nextCanonicalNameOffset,
                secondNameAt: questionNameOffset
            ) {
            case .equal:
                return .rejected(.canonicalNameLoop)
            case .rejected(let rejection):
                return .rejected(rejection)
            case .different:
                break
            }

            if canonicalNameTTL < minimumCanonicalTTL {
                minimumCanonicalTTL = canonicalNameTTL
            }
            soughtNameOffset = nextCanonicalNameOffset
            canonicalNameDepth += 1
        }
    }
}

enum DNSClientPhase: UInt8, Equatable {
    case idle
    case querying
    case resolved
    case timedOut
}

enum DNSClientAction: UInt8, Equatable {
    case sendQuery
    case timedOut
}

struct DNSRetryPolicy: Equatable {
    let initialRetryTicks: UInt64
    let maximumRetryTicks: UInt64
    let queryTimeoutTicks: UInt64
    let maximumAttempts: UInt8

    init(
        initialRetryTicks: UInt64,
        maximumRetryTicks: UInt64,
        queryTimeoutTicks: UInt64,
        maximumAttempts: UInt8
    ) {
        let initial = NetworkMonotonicTick.clampedInterval(
            initialRetryTicks == 0 ? 1 : initialRetryTicks
        )
        self.initialRetryTicks = initial
        self.maximumRetryTicks = NetworkMonotonicTick.clampedInterval(
            maximumRetryTicks < initial ? initial : maximumRetryTicks
        )
        self.queryTimeoutTicks = NetworkMonotonicTick.clampedInterval(
            queryTimeoutTicks == 0 ? 1 : queryTimeoutTicks
        )
        self.maximumAttempts = maximumAttempts == 0 ? 1 : maximumAttempts
    }
}

enum DNSClientStartRejection: Equatable {
    case invalidHostname(DNSHostnameRejection)
    case invalidServerAddress(IPv4Address)
    case invalidSourcePort(UInt16)
}

enum DNSClientStartResult: Equatable {
    case started
    case rejected(DNSClientStartRejection)
}

enum DNSClientReceiveResult: Equatable {
    case ignored
    case resolved(DNSResolution)
    case rejected(DNSResponseRejection)
    case timedOut
}

/// Exactly 256 inline bytes hold the presentation hostname between polling
/// turns. Scoped views are consumed synchronously and never retained.
private struct DNSHostnameStorage {
    private var words: (
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0
    )
    private var byteCount: UInt16 = 0

    mutating func replace(with hostname: UnsafeRawBufferPointer) -> Bool {
        guard hostname.count < DNSProtocol.maximumNameWireByteCount,
              NetworkWire.contains(hostname, offset: 0, count: hostname.count)
        else {
            return false
        }
        let copied = withUnsafeMutableBytes(of: &words) { storage in
            NetworkWire.copy(hostname, into: storage, at: 0)
        }
        guard copied else { return false }
        byteCount = UInt16(hostname.count)
        return true
    }

    mutating func encodeQuery(
        transactionIdentifier: UInt16,
        into output: UnsafeMutableRawBufferPointer
    ) -> DNSQueryEncodeResult {
        let storedByteCount = Int(byteCount)
        return withUnsafeBytes(of: &words) { storage in
            guard let hostname = NetworkWire.view(
                storage,
                offset: 0,
                count: storedByteCount
            ) else {
                return .rejected(.invalidHostname(.invalidBuffer))
            }
            return DNSQueryEncoder.encode(
                hostname: hostname,
                transactionIdentifier: transactionIdentifier,
                into: output
            )
        }
    }

    mutating func decodeResponse(
        _ input: UnsafeRawBufferPointer,
        sourceAddress: IPv4Address,
        sourcePort: UInt16,
        destinationPort: UInt16,
        expectedServerAddress: IPv4Address,
        expectedDestinationPort: UInt16,
        expectedTransactionIdentifier: UInt16
    ) -> DNSResponseDecodeResult {
        let storedByteCount = Int(byteCount)
        return withUnsafeBytes(of: &words) { storage in
            guard let hostname = NetworkWire.view(
                storage,
                offset: 0,
                count: storedByteCount
            ) else {
                return .rejected(.invalidExpectedHostname(.invalidBuffer))
            }
            return DNSResponseDecoder.decode(
                input,
                sourceAddress: sourceAddress,
                sourcePort: sourcePort,
                destinationPort: destinationPort,
                expectedServerAddress: expectedServerAddress,
                expectedDestinationPort: expectedDestinationPort,
                expectedTransactionIdentifier: expectedTransactionIdentifier,
                expectedHostname: hostname
            )
        }
    }

    mutating func clear() {
        byteCount = 0
    }
}

/// One bounded DNS transaction owns its hostname inline, so asynchronous
/// polling never depends on the lifetime of the caller's original buffer.
/// Compatibility overloads additionally bind caller-provided hostname spans
/// to the original case-insensitive scalar fingerprint.
struct DNSClient {
    let retryPolicy: DNSRetryPolicy

    private(set) var phase: DNSClientPhase = .idle
    private(set) var serverAddress: IPv4Address = .unspecified
    private(set) var sourcePort: UInt16 = 0
    private(set) var transactionIdentifier: UInt16 = 0
    private(set) var attempts: UInt8 = 0
    private(set) var resolution: DNSResolution?

    private var hostnameFingerprint: UInt64 = 0
    private var hostnameWireByteCount: Int = 0
    private var nextActionDeadline: UInt64 = 0
    private var queryDeadline: UInt64 = 0
    private var retryInterval: UInt64 = 0
    private var hostnameStorage = DNSHostnameStorage()

    init(retryPolicy: DNSRetryPolicy) {
        self.retryPolicy = retryPolicy
    }

    @discardableResult
    mutating func start(
        hostname: UnsafeRawBufferPointer,
        serverAddress: IPv4Address,
        sourcePort: UInt16,
        transactionIdentifier: UInt16,
        nowTicks: UInt64
    ) -> DNSClientStartResult {
        let validatedHostname: DNSValidatedHostname
        switch DNSHostname.validate(hostname) {
        case .valid(let validated):
            validatedHostname = validated
        case .rejected(let rejection):
            return .rejected(.invalidHostname(rejection))
        }
        guard !serverAddress.isUnspecified,
              !serverAddress.isLimitedBroadcast,
              !serverAddress.isMulticast
        else {
            return .rejected(.invalidServerAddress(serverAddress))
        }
        guard sourcePort != 0 else {
            return .rejected(.invalidSourcePort(sourcePort))
        }
        guard hostnameStorage.replace(with: hostname) else {
            return .rejected(.invalidHostname(.invalidBuffer))
        }

        self.serverAddress = serverAddress
        self.sourcePort = sourcePort
        self.transactionIdentifier = transactionIdentifier
        hostnameFingerprint = validatedHostname.fingerprint
        hostnameWireByteCount = validatedHostname.wireByteCount
        attempts = 0
        resolution = nil
        retryInterval = retryPolicy.initialRetryTicks
        nextActionDeadline = nowTicks
        queryDeadline = NetworkMonotonicTick.deadline(
            after: retryPolicy.queryTimeoutTicks,
            startingAt: nowTicks
        )
        phase = .querying
        return .started
    }

    mutating func actionDue(nowTicks: UInt64) -> DNSClientAction? {
        guard phase == .querying else { return nil }

        if NetworkMonotonicTick.hasReached(queryDeadline, nowTicks: nowTicks) {
            phase = .timedOut
            return .timedOut
        }
        guard NetworkMonotonicTick.hasReached(
            nextActionDeadline,
            nowTicks: nowTicks
        ) else {
            return nil
        }
        guard attempts < retryPolicy.maximumAttempts else {
            phase = .timedOut
            return .timedOut
        }

        return .sendQuery
    }

    /// Advances retry accounting only after the UDP frame was accepted by the
    /// link. ARP discovery and transient transmission failures therefore do
    /// not consume a DNS attempt or suppress immediately retryable work.
    mutating func noteTransmitted(nowTicks: UInt64) {
        guard phase == .querying,
              attempts < retryPolicy.maximumAttempts,
              !NetworkMonotonicTick.hasReached(
                  queryDeadline,
                  nowTicks: nowTicks
              )
        else {
            return
        }
        attempts += 1
        nextActionDeadline = NetworkMonotonicTick.deadline(
            after: retryInterval,
            startingAt: nowTicks
        )
        if retryInterval >= retryPolicy.maximumRetryTicks / 2 {
            retryInterval = retryPolicy.maximumRetryTicks
        } else {
            retryInterval *= 2
        }
    }

    /// Encodes the hostname owned at `start`; safe after the original caller
    /// buffer has been mutated, recycled, or released.
    mutating func encodeQuery(
        into output: UnsafeMutableRawBufferPointer
    ) -> DNSQueryEncodeResult {
        guard phase == .querying else {
            return .rejected(.clientNotQuerying)
        }
        return hostnameStorage.encodeQuery(
            transactionIdentifier: transactionIdentifier,
            into: output
        )
    }

    func encodeQuery(
        hostname: UnsafeRawBufferPointer,
        into output: UnsafeMutableRawBufferPointer
    ) -> DNSQueryEncodeResult {
        guard phase == .querying else {
            return .rejected(.clientNotQuerying)
        }
        switch DNSHostname.validate(hostname) {
        case .valid(let validated):
            guard validated.fingerprint == hostnameFingerprint,
                  validated.wireByteCount == hostnameWireByteCount
            else {
                return .rejected(.hostnameDoesNotMatchActiveQuery)
            }
        case .rejected(let rejection):
            return .rejected(.invalidHostname(rejection))
        }

        return DNSQueryEncoder.encode(
            hostname: hostname,
            transactionIdentifier: transactionIdentifier,
            into: output
        )
    }

    /// Validates a UDP payload against the endpoint, transaction, and
    /// hostname owned by this client rather than a borrowed external name.
    mutating func receive(
        _ input: UnsafeRawBufferPointer,
        sourceAddress: IPv4Address,
        sourcePort: UInt16,
        destinationPort: UInt16,
        nowTicks: UInt64
    ) -> DNSClientReceiveResult {
        guard phase == .querying else { return .ignored }
        if NetworkMonotonicTick.hasReached(queryDeadline, nowTicks: nowTicks) {
            phase = .timedOut
            return .timedOut
        }

        let result = hostnameStorage.decodeResponse(
            input,
            sourceAddress: sourceAddress,
            sourcePort: sourcePort,
            destinationPort: destinationPort,
            expectedServerAddress: serverAddress,
            expectedDestinationPort: self.sourcePort,
            expectedTransactionIdentifier: transactionIdentifier
        )
        return finishReceiving(result)
    }

    mutating func receive(
        _ input: UnsafeRawBufferPointer,
        sourceAddress: IPv4Address,
        sourcePort: UInt16,
        destinationPort: UInt16,
        expectedHostname: UnsafeRawBufferPointer,
        nowTicks: UInt64
    ) -> DNSClientReceiveResult {
        guard phase == .querying else { return .ignored }
        if NetworkMonotonicTick.hasReached(queryDeadline, nowTicks: nowTicks) {
            phase = .timedOut
            return .timedOut
        }

        switch DNSHostname.validate(expectedHostname) {
        case .valid(let validated):
            guard validated.fingerprint == hostnameFingerprint,
                  validated.wireByteCount == hostnameWireByteCount
            else {
                return .rejected(.questionNameMismatch)
            }
        case .rejected(let rejection):
            return .rejected(.invalidExpectedHostname(rejection))
        }

        let result = DNSResponseDecoder.decode(
            input,
            sourceAddress: sourceAddress,
            sourcePort: sourcePort,
            destinationPort: destinationPort,
            expectedServerAddress: serverAddress,
            expectedDestinationPort: self.sourcePort,
            expectedTransactionIdentifier: transactionIdentifier,
            expectedHostname: expectedHostname
        )
        return finishReceiving(result)
    }

    private mutating func finishReceiving(
        _ result: DNSResponseDecodeResult
    ) -> DNSClientReceiveResult {
        switch result {
        case .resolved(let resolution):
            self.resolution = resolution
            phase = .resolved
            return .resolved(resolution)
        case .rejected(let rejection):
            return .rejected(rejection)
        }
    }

    mutating func stop() {
        phase = .idle
        attempts = 0
        resolution = nil
        hostnameStorage.clear()
    }
}
