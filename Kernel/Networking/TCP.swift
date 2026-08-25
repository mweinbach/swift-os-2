/// Allocation-free TCP/IPv4 wire primitives and a bounded, single-connection
/// transport. Packet views never outlive the call that supplied them; queued
/// retransmission bytes are held inline inside the connection itself.
enum TCPProtocol {
    static let minimumHeaderByteCount = 20
    static let maximumHeaderByteCount = 60
    static let maximumSegmentByteCount = IPv4Protocol.maximumPayloadByteCount
    static let maximumPayloadByteCount = maximumSegmentByteCount
        - minimumHeaderByteCount
    static let maximumInlinePayloadByteCount = 512

    static let optionEnd: UInt8 = 0
    static let optionNoOperation: UInt8 = 1
    static let optionMaximumSegmentSize: UInt8 = 2
    static let optionWindowScale: UInt8 = 3
    static let optionSelectiveAcknowledgementPermitted: UInt8 = 4
    static let optionSelectiveAcknowledgement: UInt8 = 5
    static let optionTimestamp: UInt8 = 8
}

struct TCPFlags: RawRepresentable, Equatable {
    let rawValue: UInt8

    static let fin = TCPFlags(rawValue: 0x01)
    static let syn = TCPFlags(rawValue: 0x02)
    static let reset = TCPFlags(rawValue: 0x04)
    static let push = TCPFlags(rawValue: 0x08)
    static let acknowledgement = TCPFlags(rawValue: 0x10)
    static let supportedMask: UInt8 = 0x1f

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    @inline(__always)
    func contains(_ other: TCPFlags) -> Bool {
        rawValue & other.rawValue == other.rawValue
    }

    @inline(__always)
    static func | (left: TCPFlags, right: TCPFlags) -> TCPFlags {
        TCPFlags(rawValue: left.rawValue | right.rawValue)
    }
}

/// Unknown well-formed options are ignored on reception. MSS is the only
/// negotiation this minimal transport advertises or uses.
struct TCPOptions: Equatable {
    let maximumSegmentSize: UInt16?

    init(maximumSegmentSize: UInt16? = nil) {
        self.maximumSegmentSize = maximumSegmentSize
    }
}

struct TCPHeader: Equatable {
    let sourcePort: UInt16
    let destinationPort: UInt16
    let sequenceNumber: UInt32
    let acknowledgementNumber: UInt32
    let flags: TCPFlags
    let windowSize: UInt16
    let options: TCPOptions

    init(
        sourcePort: UInt16,
        destinationPort: UInt16,
        sequenceNumber: UInt32,
        acknowledgementNumber: UInt32,
        flags: TCPFlags,
        windowSize: UInt16,
        options: TCPOptions = TCPOptions()
    ) {
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.sequenceNumber = sequenceNumber
        self.acknowledgementNumber = acknowledgementNumber
        self.flags = flags
        self.windowSize = windowSize
        self.options = options
    }
}

struct TCPSegment {
    let header: TCPHeader
    let payload: UnsafeRawBufferPointer
    let headerByteCount: Int
    let wireByteCount: Int
}

enum TCPEncodeRejection: Equatable {
    case invalidPayloadBuffer
    case invalidSourcePort(UInt16)
    case invalidDestinationPort(UInt16)
    case invalidFlags(UInt8)
    case unexpectedAcknowledgementNumber(UInt32)
    case invalidMaximumSegmentSize(UInt16)
    case optionsRequireSynchronization
    case payloadTooLarge(requested: Int, maximum: Int)
    case outputBufferTooSmall(required: Int, available: Int)
    case invalidOutputBuffer
}

enum TCPEncodeResult: Equatable {
    case encoded(byteCount: Int, checksum: UInt16)
    case rejected(TCPEncodeRejection)
}

private enum TCPFlagValidation {
    static func accepts(_ flags: TCPFlags, payloadByteCount: Int) -> Bool {
        guard flags.rawValue != 0,
              flags.rawValue & ~TCPFlags.supportedMask == 0
        else {
            return false
        }
        let synchronization = flags.contains(.syn)
        let finish = flags.contains(.fin)
        let reset = flags.contains(.reset)
        let push = flags.contains(.push)
        let acknowledgement = flags.contains(.acknowledgement)

        guard !(synchronization && (finish || reset || push)),
              !(reset && (finish || push)),
              !finish || acknowledgement,
              !push || acknowledgement,
              !push || payloadByteCount > 0,
              !(synchronization && payloadByteCount > 0),
              !(reset && payloadByteCount > 0)
        else {
            return false
        }
        return true
    }
}

enum TCPEncoder {
    static func encode(
        _ header: TCPHeader,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        payload: UnsafeRawBufferPointer,
        into output: UnsafeMutableRawBufferPointer
    ) -> TCPEncodeResult {
        guard NetworkWire.contains(payload, offset: 0, count: payload.count)
        else {
            return .rejected(.invalidPayloadBuffer)
        }
        guard header.sourcePort != 0 else {
            return .rejected(.invalidSourcePort(header.sourcePort))
        }
        guard header.destinationPort != 0 else {
            return .rejected(.invalidDestinationPort(header.destinationPort))
        }
        guard TCPFlagValidation.accepts(
            header.flags,
            payloadByteCount: payload.count
        ) else {
            return .rejected(.invalidFlags(header.flags.rawValue))
        }
        guard header.flags.contains(.acknowledgement)
                || header.acknowledgementNumber == 0
        else {
            return .rejected(
                .unexpectedAcknowledgementNumber(header.acknowledgementNumber)
            )
        }

        var optionByteCount = 0
        if let maximumSegmentSize = header.options.maximumSegmentSize {
            guard header.flags.contains(.syn) else {
                return .rejected(.optionsRequireSynchronization)
            }
            guard maximumSegmentSize != 0 else {
                return .rejected(
                    .invalidMaximumSegmentSize(maximumSegmentSize)
                )
            }
            optionByteCount = 4
        }
        let headerByteCount = TCPProtocol.minimumHeaderByteCount
            + optionByteCount
        let maximumPayloadByteCount = TCPProtocol.maximumSegmentByteCount
            - headerByteCount
        guard payload.count <= maximumPayloadByteCount else {
            return .rejected(
                .payloadTooLarge(
                    requested: payload.count,
                    maximum: maximumPayloadByteCount
                )
            )
        }
        let segmentByteCount = headerByteCount + payload.count
        guard output.count >= segmentByteCount else {
            return .rejected(
                .outputBufferTooSmall(
                    required: segmentByteCount,
                    available: output.count
                )
            )
        }
        guard NetworkWire.contains(output, offset: 0, count: segmentByteCount)
        else {
            return .rejected(.invalidOutputBuffer)
        }

        guard NetworkWire.writeUInt16BE(header.sourcePort, to: output, at: 0),
              NetworkWire.writeUInt16BE(
                  header.destinationPort,
                  to: output,
                  at: 2
              ),
              NetworkWire.writeUInt32BE(
                  header.sequenceNumber,
                  to: output,
                  at: 4
              ),
              NetworkWire.writeUInt32BE(
                  header.acknowledgementNumber,
                  to: output,
                  at: 8
              ),
              NetworkWire.writeUInt16BE(header.windowSize, to: output, at: 14),
              NetworkWire.writeUInt16BE(0, to: output, at: 16),
              NetworkWire.writeUInt16BE(0, to: output, at: 18)
        else {
            return .rejected(.invalidOutputBuffer)
        }
        output[12] = UInt8(headerByteCount / 4) << 4
        output[13] = header.flags.rawValue

        if let maximumSegmentSize = header.options.maximumSegmentSize {
            output[20] = TCPProtocol.optionMaximumSegmentSize
            output[21] = 4
            guard NetworkWire.writeUInt16BE(
                maximumSegmentSize,
                to: output,
                at: 22
            ) else {
                return .rejected(.invalidOutputBuffer)
            }
        }
        guard NetworkWire.copy(payload, into: output, at: headerByteCount)
        else {
            return .rejected(.invalidOutputBuffer)
        }

        let segment = UnsafeRawBufferPointer(
            start: output.baseAddress,
            count: segmentByteCount
        )
        guard let checksum = TCPIPv4Checksum.compute(
                  sourceAddress: sourceAddress,
                  destinationAddress: destinationAddress,
                  segment: segment
              ),
              NetworkWire.writeUInt16BE(checksum, to: output, at: 16)
        else {
            return .rejected(.invalidOutputBuffer)
        }
        return .encoded(byteCount: segmentByteCount, checksum: checksum)
    }
}

enum TCPDecodeRejection: Equatable {
    case invalidInputBuffer
    case insufficientBytes(required: Int, available: Int)
    case segmentTooLarge(requested: Int, maximum: Int)
    case invalidSourcePort(UInt16)
    case invalidDestinationPort(UInt16)
    case invalidHeaderWordCount(UInt8)
    case truncatedHeader(declared: Int, available: Int)
    case reservedHeaderBits(UInt8)
    case invalidFlags(UInt8)
    case unexpectedAcknowledgementNumber(UInt32)
    case unsupportedUrgentPointer(UInt16)
    case malformedOptions
    case invalidChecksum
}

enum TCPDecodeResult {
    case decoded(TCPSegment)
    case rejected(TCPDecodeRejection)
}

enum TCPDecoder {
    /// `input` is exactly the IPv4 payload; Ethernet padding must have been
    /// removed by the IPv4 length decoder before entering this routine.
    static func decode(
        _ input: UnsafeRawBufferPointer,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address
    ) -> TCPDecodeResult {
        guard NetworkWire.contains(input, offset: 0, count: input.count) else {
            return .rejected(.invalidInputBuffer)
        }
        guard input.count >= TCPProtocol.minimumHeaderByteCount else {
            return .rejected(
                .insufficientBytes(
                    required: TCPProtocol.minimumHeaderByteCount,
                    available: input.count
                )
            )
        }
        guard input.count <= TCPProtocol.maximumSegmentByteCount else {
            return .rejected(
                .segmentTooLarge(
                    requested: input.count,
                    maximum: TCPProtocol.maximumSegmentByteCount
                )
            )
        }
        guard let sourcePort = NetworkWire.readUInt16BE(input, at: 0),
              let destinationPort = NetworkWire.readUInt16BE(input, at: 2),
              let sequenceNumber = NetworkWire.readUInt32BE(input, at: 4),
              let acknowledgementNumber = NetworkWire.readUInt32BE(
                  input,
                  at: 8
              ),
              let windowSize = NetworkWire.readUInt16BE(input, at: 14),
              let urgentPointer = NetworkWire.readUInt16BE(input, at: 18)
        else {
            return .rejected(.invalidInputBuffer)
        }
        guard sourcePort != 0 else {
            return .rejected(.invalidSourcePort(sourcePort))
        }
        guard destinationPort != 0 else {
            return .rejected(.invalidDestinationPort(destinationPort))
        }

        let headerWordCount = input[12] >> 4
        guard headerWordCount >= 5 else {
            return .rejected(.invalidHeaderWordCount(headerWordCount))
        }
        let headerByteCount = Int(headerWordCount) * 4
        guard headerByteCount <= input.count else {
            return .rejected(
                .truncatedHeader(
                    declared: headerByteCount,
                    available: input.count
                )
            )
        }
        let reservedBits = input[12] & 0x0f
        guard reservedBits == 0 else {
            return .rejected(.reservedHeaderBits(reservedBits))
        }

        let payloadByteCount = input.count - headerByteCount
        let flags = TCPFlags(rawValue: input[13])
        guard TCPFlagValidation.accepts(
            flags,
            payloadByteCount: payloadByteCount
        ) else {
            return .rejected(.invalidFlags(flags.rawValue))
        }
        guard flags.contains(.acknowledgement)
                || acknowledgementNumber == 0
        else {
            return .rejected(
                .unexpectedAcknowledgementNumber(acknowledgementNumber)
            )
        }
        guard urgentPointer == 0 else {
            return .rejected(.unsupportedUrgentPointer(urgentPointer))
        }
        guard let options = decodeOptions(
            input,
            headerByteCount: headerByteCount,
            flags: flags
        ) else {
            return .rejected(.malformedOptions)
        }
        guard TCPIPv4Checksum.verifies(
            sourceAddress: sourceAddress,
            destinationAddress: destinationAddress,
            segment: input
        ) else {
            return .rejected(.invalidChecksum)
        }
        guard let payload = NetworkWire.view(
            input,
            offset: headerByteCount,
            count: payloadByteCount
        ) else {
            return .rejected(.invalidInputBuffer)
        }

        return .decoded(
            TCPSegment(
                header: TCPHeader(
                    sourcePort: sourcePort,
                    destinationPort: destinationPort,
                    sequenceNumber: sequenceNumber,
                    acknowledgementNumber: acknowledgementNumber,
                    flags: flags,
                    windowSize: windowSize,
                    options: options
                ),
                payload: payload,
                headerByteCount: headerByteCount,
                wireByteCount: input.count
            )
        )
    }

    private static func decodeOptions(
        _ input: UnsafeRawBufferPointer,
        headerByteCount: Int,
        flags: TCPFlags
    ) -> TCPOptions? {
        var maximumSegmentSize: UInt16?
        var sawWindowScale = false
        var sawSelectiveAcknowledgementPermitted = false
        var sawTimestamp = false
        var offset = TCPProtocol.minimumHeaderByteCount

        while offset < headerByteCount {
            let kind = input[offset]
            if kind == TCPProtocol.optionEnd {
                offset += 1
                while offset < headerByteCount {
                    guard input[offset] == 0 else { return nil }
                    offset += 1
                }
                break
            }
            if kind == TCPProtocol.optionNoOperation {
                offset += 1
                continue
            }
            guard headerByteCount - offset >= 2 else { return nil }
            let length = Int(input[offset + 1])
            guard length >= 2, length <= headerByteCount - offset else {
                return nil
            }

            switch kind {
            case TCPProtocol.optionMaximumSegmentSize:
                guard length == 4,
                      flags.contains(.syn),
                      maximumSegmentSize == nil,
                      let value = NetworkWire.readUInt16BE(
                          input,
                          at: offset + 2
                      ),
                      value != 0
                else {
                    return nil
                }
                maximumSegmentSize = value
            case TCPProtocol.optionWindowScale:
                guard length == 3,
                      flags.contains(.syn),
                      !sawWindowScale,
                      input[offset + 2] <= 14
                else {
                    return nil
                }
                sawWindowScale = true
            case TCPProtocol.optionSelectiveAcknowledgementPermitted:
                guard length == 2,
                      flags.contains(.syn),
                      !sawSelectiveAcknowledgementPermitted
                else {
                    return nil
                }
                sawSelectiveAcknowledgementPermitted = true
            case TCPProtocol.optionSelectiveAcknowledgement:
                guard flags.contains(.acknowledgement),
                      !flags.contains(.syn),
                      length >= 10,
                      (length - 2) % 8 == 0
                else {
                    return nil
                }
            case TCPProtocol.optionTimestamp:
                guard length == 10, !sawTimestamp else { return nil }
                sawTimestamp = true
            default:
                break
            }
            offset += length
        }
        return TCPOptions(maximumSegmentSize: maximumSegmentSize)
    }
}

enum TCPIPv4Checksum {
    static func compute(
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        segment: UnsafeRawBufferPointer
    ) -> UInt16? {
        guard segment.count >= TCPProtocol.minimumHeaderByteCount,
              segment.count <= TCPProtocol.maximumSegmentByteCount,
              NetworkWire.contains(segment, offset: 0, count: segment.count)
        else {
            return nil
        }
        var accumulator = InternetChecksumAccumulator()
        accumulator.updateUInt32BE(sourceAddress.rawValue)
        accumulator.updateUInt32BE(destinationAddress.rawValue)
        accumulator.update(byte: 0)
        accumulator.update(byte: IPv4Protocol.tcp)
        accumulator.updateUInt16BE(UInt16(segment.count))
        guard accumulator.update(segment) else { return nil }
        return accumulator.value
    }

    static func verifies(
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        segment: UnsafeRawBufferPointer
    ) -> Bool {
        compute(
            sourceAddress: sourceAddress,
            destinationAddress: destinationAddress,
            segment: segment
        ) == 0
    }
}

/// TCP serial arithmetic has an intentionally undefined ordering at exactly
/// half the 32-bit space. This transport never opens a window that large.
enum TCPSequence {
    private static let halfRange: UInt32 = 0x8000_0000

    @inline(__always)
    static func precedes(_ first: UInt32, _ second: UInt32) -> Bool {
        let distance = second &- first
        return distance != 0 && distance < halfRange
    }

    @inline(__always)
    static func precedesOrEquals(_ first: UInt32, _ second: UInt32) -> Bool {
        first == second || precedes(first, second)
    }

    @inline(__always)
    static func isWithinHalfOpenRange(
        _ sequence: UInt32,
        lowerBound: UInt32,
        upperBound: UInt32
    ) -> Bool {
        precedesOrEquals(lowerBound, sequence)
            && precedes(sequence, upperBound)
    }
}

enum TCPConnectionPhase: UInt8, Equatable {
    case closed
    case listen
    case synSent
    case synReceived
    case established
    case finWait1
    case finWait2
    case closeWait
    case closing
    case lastAcknowledgement
    case timeWait
}

// A raw discriminant prevents Swift from synthesizing the implicit Hashable
// witness used for uninhabited-payload enums. That witness seeds Hasher with
// arc4random_buf, which does not exist in the freestanding guest.
enum TCPConnectionFailure: UInt8, Equatable {
    case retransmissionLimitExceeded
    case connectionReset
}

struct TCPConnectionRetryPolicy: Equatable {
    let initialRetryTicks: UInt64
    let maximumRetryTicks: UInt64
    let maximumRetries: UInt8
    let timeWaitTicks: UInt64

    init(
        initialRetryTicks: UInt64,
        maximumRetryTicks: UInt64,
        maximumRetries: UInt8,
        timeWaitTicks: UInt64
    ) {
        let initial = initialRetryTicks == 0 ? 1 : initialRetryTicks
        self.initialRetryTicks = NetworkMonotonicTick.clampedInterval(initial)
        self.maximumRetryTicks = NetworkMonotonicTick.clampedInterval(
            maximumRetryTicks < self.initialRetryTicks
                ? self.initialRetryTicks
                : maximumRetryTicks
        )
        self.maximumRetries = maximumRetries
        self.timeWaitTicks = NetworkMonotonicTick.clampedInterval(
            timeWaitTicks == 0 ? 1 : timeWaitTicks
        )
    }
}

/// All action fields are owned values. In particular, no receive scratch or
/// caller-supplied application payload pointer is retained in this object.
struct TCPConnectionAction: Equatable {
    let sourceAddress: IPv4Address
    let destinationAddress: IPv4Address
    let header: TCPHeader
    let payloadByteCount: Int
    let isRetransmission: Bool
}

enum TCPConnectionStartRejection: Equatable {
    case connectionBusy(TCPConnectionPhase)
    case invalidLocalAddress
    case invalidRemoteAddress
    case invalidLocalPort(UInt16)
    case invalidRemotePort(UInt16)
}

enum TCPConnectionStartResult: Equatable {
    case started
    case rejected(TCPConnectionStartRejection)
}

enum TCPConnectionSendRejection: Equatable {
    case invalidState(TCPConnectionPhase)
    case invalidPayloadBuffer
    case emptyPayload
    case payloadTooLarge(requested: Int, maximum: Int)
    case outstandingTransmission
    case peerWindowTooSmall(requested: Int, available: Int)
}

enum TCPConnectionSendResult: Equatable {
    case queued(byteCount: Int)
    case rejected(TCPConnectionSendRejection)
}

enum TCPConnectionReceiveRejection: Equatable {
    case invalidOutputBuffer
    case outputBufferTooSmall(required: Int, available: Int)
}

enum TCPConnectionReceiveResult: Equatable {
    case ignored
    case acknowledgementQueued
    case connected
    case received(byteCount: Int)
    case receivedAndPeerClosed(byteCount: Int)
    case peerClosed
    case closed
    case reset
    case rejected(TCPConnectionReceiveRejection)
}

private struct TCPInlinePayloadStorage {
    // UInt64 words keep exactly 512 bytes inline without a heap allocation.
    private var words: (
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0
    )

    mutating func replace(with payload: UnsafeRawBufferPointer) -> Bool {
        guard payload.count <= TCPProtocol.maximumInlinePayloadByteCount,
              NetworkWire.contains(payload, offset: 0, count: payload.count)
        else {
            return false
        }
        return withUnsafeMutableBytes(of: &words) { storage in
            NetworkWire.copy(payload, into: storage, at: 0)
        }
    }

    mutating func discardPrefix(_ count: Int, totalByteCount: Int) -> Bool {
        guard count >= 0,
              count <= totalByteCount,
              totalByteCount <= TCPProtocol.maximumInlinePayloadByteCount
        else {
            return false
        }
        return withUnsafeMutableBytes(of: &words) { storage in
            var index = 0
            while index < totalByteCount - count {
                storage[index] = storage[index + count]
                index += 1
            }
            return true
        }
    }

    mutating func encode(
        action: TCPConnectionAction,
        into output: UnsafeMutableRawBufferPointer
    ) -> TCPEncodeResult {
        withUnsafeBytes(of: &words) { storage in
            guard let payload = NetworkWire.view(
                storage,
                offset: 0,
                count: action.payloadByteCount
            ) else {
                return .rejected(.invalidPayloadBuffer)
            }
            return TCPEncoder.encode(
                action.header,
                sourceAddress: action.sourceAddress,
                destinationAddress: action.destinationAddress,
                payload: payload,
                into: output
            )
        }
    }
}

private struct TCPOutstandingSegment {
    var header: TCPHeader
    var payloadByteCount: Int
    var wasTransmitted: Bool
    var retransmissionCount: UInt8
    var nextRetryDeadlineTicks: UInt64

    var sequenceSpaceByteCount: UInt32 {
        UInt32(payloadByteCount)
            &+ (header.flags.contains(.syn) ? 1 : 0)
            &+ (header.flags.contains(.fin) ? 1 : 0)
    }
}

/// One send segment can be outstanding at a time. This deliberately omits
/// congestion control, selective retransmission, and out-of-order buffering;
/// it does provide valid sequence/ACK behavior and bounded loss recovery.
struct TCPConnection {
    let retryPolicy: TCPConnectionRetryPolicy
    let receiveWindowSize: UInt16

    private(set) var phase: TCPConnectionPhase = .closed
    private(set) var failure: TCPConnectionFailure?
    private(set) var localAddress: IPv4Address = .unspecified
    private(set) var localPort: UInt16 = 0
    private(set) var remoteAddress: IPv4Address = .unspecified
    private(set) var remotePort: UInt16 = 0
    private(set) var sendUnacknowledged: UInt32 = 0
    private(set) var sendNext: UInt32 = 0
    private(set) var receiveNext: UInt32 = 0
    private(set) var peerWindowSize: UInt16 = 0
    private(set) var peerMaximumSegmentSize: UInt16 = 536

    private var initialSequenceNumber: UInt32 = 0
    private var pendingAction: TCPConnectionAction?
    private var outstandingSegment: TCPOutstandingSegment?
    private var outboundStorage = TCPInlinePayloadStorage()
    private var timeWaitDeadlineTicks: UInt64 = 0

    init(
        retryPolicy: TCPConnectionRetryPolicy,
        receiveWindowSize: UInt16 = UInt16(
            TCPProtocol.maximumInlinePayloadByteCount
        )
    ) {
        self.retryPolicy = retryPolicy
        let maximumWindow = UInt16(TCPProtocol.maximumInlinePayloadByteCount)
        self.receiveWindowSize = receiveWindowSize == 0
            ? maximumWindow
            : min(receiveWindowSize, maximumWindow)
    }

    @discardableResult
    mutating func listen(
        localAddress: IPv4Address,
        localPort: UInt16,
        initialSequenceNumber: UInt32
    ) -> TCPConnectionStartResult {
        guard phase == .closed else {
            return .rejected(.connectionBusy(phase))
        }
        guard Self.isUsableUnicast(localAddress) else {
            return .rejected(.invalidLocalAddress)
        }
        guard localPort != 0 else {
            return .rejected(.invalidLocalPort(localPort))
        }
        clearConnectionState()
        self.localAddress = localAddress
        self.localPort = localPort
        self.initialSequenceNumber = initialSequenceNumber
        phase = .listen
        return .started
    }

    @discardableResult
    mutating func connect(
        localAddress: IPv4Address,
        localPort: UInt16,
        remoteAddress: IPv4Address,
        remotePort: UInt16,
        initialSequenceNumber: UInt32,
        nowTicks: UInt64
    ) -> TCPConnectionStartResult {
        guard phase == .closed else {
            return .rejected(.connectionBusy(phase))
        }
        guard Self.isUsableUnicast(localAddress) else {
            return .rejected(.invalidLocalAddress)
        }
        guard Self.isUsableUnicast(remoteAddress), remoteAddress != localAddress
        else {
            return .rejected(.invalidRemoteAddress)
        }
        guard localPort != 0 else {
            return .rejected(.invalidLocalPort(localPort))
        }
        guard remotePort != 0 else {
            return .rejected(.invalidRemotePort(remotePort))
        }
        clearConnectionState()
        self.localAddress = localAddress
        self.localPort = localPort
        self.remoteAddress = remoteAddress
        self.remotePort = remotePort
        self.initialSequenceNumber = initialSequenceNumber
        sendUnacknowledged = initialSequenceNumber
        sendNext = initialSequenceNumber &+ 1
        phase = .synSent
        queueOutstanding(
            flags: .syn,
            sequenceNumber: initialSequenceNumber,
            payloadByteCount: 0,
            nowTicks: nowTicks
        )
        return .started
    }

    /// Returns immediately queued work before considering a due retry.
    /// Retry accounting advances only after `noteTransmitted` confirms that
    /// the link actually accepted the resulting frame.
    mutating func actionDue(nowTicks: UInt64) -> TCPConnectionAction? {
        if let pendingAction {
            return pendingAction
        }
        if phase == .timeWait,
           NetworkMonotonicTick.hasReached(
               timeWaitDeadlineTicks,
               nowTicks: nowTicks
           )
        {
            phase = .closed
            outstandingSegment = nil
            return nil
        }
        guard let outstandingSegment,
              outstandingSegment.wasTransmitted,
              NetworkMonotonicTick.hasReached(
                  outstandingSegment.nextRetryDeadlineTicks,
                  nowTicks: nowTicks
              )
        else {
            return nil
        }
        guard outstandingSegment.retransmissionCount
                < retryPolicy.maximumRetries
        else {
            terminate(with: .retransmissionLimitExceeded)
            return nil
        }
        return makeAction(
            header: outstandingSegment.header,
            payloadByteCount: outstandingSegment.payloadByteCount,
            isRetransmission: true
        )
    }

    mutating func encode(
        action: TCPConnectionAction,
        into output: UnsafeMutableRawBufferPointer
    ) -> TCPEncodeResult {
        guard action.sourceAddress == localAddress,
              action.destinationAddress == remoteAddress,
              action.header.sourcePort == localPort,
              action.header.destinationPort == remotePort,
              action.payloadByteCount >= 0,
              action.payloadByteCount
                  <= TCPProtocol.maximumInlinePayloadByteCount
        else {
            return .rejected(.invalidPayloadBuffer)
        }
        return outboundStorage.encode(action: action, into: output)
    }

    mutating func noteTransmitted(
        action: TCPConnectionAction,
        nowTicks: UInt64
    ) {
        if pendingAction == action {
            pendingAction = nil
        }
        guard var outstanding = outstandingSegment,
              outstanding.header.sequenceNumber
                  == action.header.sequenceNumber,
              outstanding.header.flags == action.header.flags,
              outstanding.payloadByteCount == action.payloadByteCount
        else {
            return
        }
        if action.isRetransmission,
           outstanding.retransmissionCount != UInt8.max
        {
            outstanding.retransmissionCount &+= 1
        }
        outstanding.wasTransmitted = true
        outstanding.nextRetryDeadlineTicks = NetworkMonotonicTick.deadline(
            after: retryInterval(attempt: outstanding.retransmissionCount),
            startingAt: nowTicks
        )
        outstandingSegment = outstanding
    }

    @discardableResult
    mutating func send(
        _ payload: UnsafeRawBufferPointer,
        nowTicks: UInt64
    ) -> TCPConnectionSendResult {
        guard phase == .established || phase == .closeWait else {
            return .rejected(.invalidState(phase))
        }
        guard NetworkWire.contains(payload, offset: 0, count: payload.count)
        else {
            return .rejected(.invalidPayloadBuffer)
        }
        guard payload.count != 0 else {
            return .rejected(.emptyPayload)
        }
        let maximumPayloadByteCount = min(
            TCPProtocol.maximumInlinePayloadByteCount,
            Int(peerMaximumSegmentSize)
        )
        guard payload.count <= maximumPayloadByteCount else {
            return .rejected(
                .payloadTooLarge(
                    requested: payload.count,
                    maximum: maximumPayloadByteCount
                )
            )
        }
        guard outstandingSegment == nil else {
            return .rejected(.outstandingTransmission)
        }
        guard payload.count <= Int(peerWindowSize) else {
            return .rejected(
                .peerWindowTooSmall(
                    requested: payload.count,
                    available: Int(peerWindowSize)
                )
            )
        }
        guard outboundStorage.replace(with: payload) else {
            return .rejected(.invalidPayloadBuffer)
        }
        let sequenceNumber = sendNext
        sendNext &+= UInt32(payload.count)
        queueOutstanding(
            flags: .acknowledgement | .push,
            sequenceNumber: sequenceNumber,
            payloadByteCount: payload.count,
            nowTicks: nowTicks
        )
        return .queued(byteCount: payload.count)
    }

    @discardableResult
    mutating func close(nowTicks: UInt64) -> TCPConnectionSendResult {
        guard phase == .established || phase == .closeWait else {
            return .rejected(.invalidState(phase))
        }
        guard outstandingSegment == nil else {
            return .rejected(.outstandingTransmission)
        }
        let nextPhase: TCPConnectionPhase = phase == .established
            ? .finWait1
            : .lastAcknowledgement
        let sequenceNumber = sendNext
        sendNext &+= 1
        phase = nextPhase
        queueOutstanding(
            flags: .acknowledgement | .fin,
            sequenceNumber: sequenceNumber,
            payloadByteCount: 0,
            nowTicks: nowTicks
        )
        return .queued(byteCount: 0)
    }

    /// Copies only newly ordered data into caller-owned storage. A duplicate or
    /// out-of-order segment elicits the current cumulative ACK without moving
    /// the receive sequence or retaining the borrowed input payload.
    mutating func receive(
        _ segment: TCPSegment,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        nowTicks: UInt64,
        inboundOutput: UnsafeMutableRawBufferPointer
    ) -> TCPConnectionReceiveResult {
        guard NetworkWire.contains(
            inboundOutput,
            offset: 0,
            count: inboundOutput.count
        ) else {
            return .rejected(.invalidOutputBuffer)
        }
        guard phase != .closed,
              destinationAddress == localAddress,
              segment.header.destinationPort == localPort,
              Self.isUsableUnicast(sourceAddress),
              sourceAddress != localAddress
        else {
            return .ignored
        }

        if phase == .listen {
            return receiveWhileListening(
                segment,
                sourceAddress: sourceAddress,
                nowTicks: nowTicks
            )
        }
        guard sourceAddress == remoteAddress,
              segment.header.sourcePort == remotePort
        else {
            return .ignored
        }
        if phase == .synSent {
            return receiveWhileConnecting(segment, nowTicks: nowTicks)
        }
        if segment.header.flags.contains(.reset) {
            guard segment.header.sequenceNumber == receiveNext else {
                queueAcknowledgement()
                return .acknowledgementQueued
            }
            terminate(with: .connectionReset)
            return .reset
        }
        if phase == .synReceived {
            return receiveWhileSynchronizing(
                segment,
                nowTicks: nowTicks,
                inboundOutput: inboundOutput
            )
        }
        return receiveEstablishedSegment(
            segment,
            nowTicks: nowTicks,
            inboundOutput: inboundOutput,
            newlyConnected: false
        )
    }

    private mutating func receiveWhileListening(
        _ segment: TCPSegment,
        sourceAddress: IPv4Address,
        nowTicks: UInt64
    ) -> TCPConnectionReceiveResult {
        guard segment.header.flags == .syn,
              segment.header.sourcePort != 0,
              segment.payload.count == 0
        else {
            return .ignored
        }
        remoteAddress = sourceAddress
        remotePort = segment.header.sourcePort
        peerWindowSize = segment.header.windowSize
        peerMaximumSegmentSize = segment.header.options.maximumSegmentSize
            ?? 536
        receiveNext = segment.header.sequenceNumber &+ 1
        sendUnacknowledged = initialSequenceNumber
        sendNext = initialSequenceNumber &+ 1
        phase = .synReceived
        queueOutstanding(
            flags: .syn | .acknowledgement,
            sequenceNumber: initialSequenceNumber,
            payloadByteCount: 0,
            nowTicks: nowTicks
        )
        return .acknowledgementQueued
    }

    private mutating func receiveWhileConnecting(
        _ segment: TCPSegment,
        nowTicks: UInt64
    ) -> TCPConnectionReceiveResult {
        let flags = segment.header.flags
        if flags.contains(.reset) {
            guard flags.contains(.acknowledgement),
                  segment.header.acknowledgementNumber == sendNext
            else {
                return .ignored
            }
            terminate(with: .connectionReset)
            return .reset
        }
        guard flags.contains(.syn), segment.payload.count == 0 else {
            return .ignored
        }
        if flags.contains(.acknowledgement) {
            guard segment.header.acknowledgementNumber == sendNext else {
                return .ignored
            }
        }
        peerWindowSize = segment.header.windowSize
        peerMaximumSegmentSize = segment.header.options.maximumSegmentSize
            ?? 536
        receiveNext = segment.header.sequenceNumber &+ 1

        if flags.contains(.acknowledgement) {
            sendUnacknowledged = sendNext
            outstandingSegment = nil
            phase = .established
            queueAcknowledgement()
            return .connected
        }

        // Simultaneous active opens reuse the original SYN sequence number.
        phase = .synReceived
        queueOutstanding(
            flags: .syn | .acknowledgement,
            sequenceNumber: initialSequenceNumber,
            payloadByteCount: 0,
            nowTicks: nowTicks
        )
        return .acknowledgementQueued
    }

    private mutating func receiveWhileSynchronizing(
        _ segment: TCPSegment,
        nowTicks: UInt64,
        inboundOutput: UnsafeMutableRawBufferPointer
    ) -> TCPConnectionReceiveResult {
        if segment.header.flags == .syn,
           segment.header.sequenceNumber &+ 1 == receiveNext,
           let outstandingSegment
        {
            pendingAction = makeAction(
                header: outstandingSegment.header,
                payloadByteCount: 0,
                isRetransmission: outstandingSegment.wasTransmitted
            )
            return .acknowledgementQueued
        }
        guard segment.header.flags.contains(.acknowledgement),
              !segment.header.flags.contains(.syn),
              segment.header.sequenceNumber == receiveNext,
              segment.header.acknowledgementNumber == sendNext
        else {
            return .ignored
        }
        sendUnacknowledged = sendNext
        outstandingSegment = nil
        pendingAction = nil
        phase = .established
        peerWindowSize = segment.header.windowSize

        if segment.payload.count == 0,
           !segment.header.flags.contains(.fin)
        {
            return .connected
        }
        return receiveEstablishedSegment(
            segment,
            nowTicks: nowTicks,
            inboundOutput: inboundOutput,
            newlyConnected: true
        )
    }

    private mutating func receiveEstablishedSegment(
        _ segment: TCPSegment,
        nowTicks: UInt64,
        inboundOutput: UnsafeMutableRawBufferPointer,
        newlyConnected: Bool
    ) -> TCPConnectionReceiveResult {
        let flags = segment.header.flags
        guard !flags.contains(.syn), flags.contains(.acknowledgement) else {
            queueAcknowledgement()
            return .acknowledgementQueued
        }
        guard TCPSequence.precedesOrEquals(
            segment.header.acknowledgementNumber,
            sendNext
        ) else {
            queueAcknowledgement()
            return .acknowledgementQueued
        }
        if let outstandingSegment,
           !outstandingSegment.wasTransmitted,
           TCPSequence.precedes(
               sendUnacknowledged,
               segment.header.acknowledgementNumber
           )
        {
            queueAcknowledgement()
            return .acknowledgementQueued
        }

        let segmentSequence = segment.header.sequenceNumber
        var duplicatePrefix = 0
        if segmentSequence != receiveNext {
            if TCPSequence.precedes(segmentSequence, receiveNext) {
                let distance = receiveNext &- segmentSequence
                guard distance <= UInt32(segment.payload.count) else {
                    queueAcknowledgement()
                    return .acknowledgementQueued
                }
                duplicatePrefix = Int(distance)
            } else {
                queueAcknowledgement()
                return .acknowledgementQueued
            }
        }
        let newPayloadByteCount = segment.payload.count - duplicatePrefix
        let remoteSendHalfClosed = phase == .closeWait
            || phase == .closing
            || phase == .lastAcknowledgement
            || phase == .timeWait
        guard !remoteSendHalfClosed || newPayloadByteCount == 0 else {
            queueAcknowledgement()
            return .acknowledgementQueued
        }
        let newSequenceSpace = newPayloadByteCount
            + (flags.contains(.fin) ? 1 : 0)
        guard newSequenceSpace <= Int(receiveWindowSize) else {
            queueAcknowledgement()
            return .acknowledgementQueued
        }
        guard newPayloadByteCount <= inboundOutput.count else {
            queueAcknowledgement()
            return .rejected(
                .outputBufferTooSmall(
                    required: newPayloadByteCount,
                    available: inboundOutput.count
                )
            )
        }

        peerWindowSize = segment.header.windowSize
        if TCPSequence.precedes(
            sendUnacknowledged,
            segment.header.acknowledgementNumber
        ) {
            acknowledge(
                segment.header.acknowledgementNumber,
                nowTicks: nowTicks
            )
        }

        if newPayloadByteCount != 0 {
            guard let newPayload = NetworkWire.view(
                      segment.payload,
                      offset: duplicatePrefix,
                      count: newPayloadByteCount
                  ),
                  NetworkWire.copy(newPayload, into: inboundOutput, at: 0)
            else {
                return .rejected(.invalidOutputBuffer)
            }
            receiveNext &+= UInt32(newPayloadByteCount)
        }

        let containsNewFinish = flags.contains(.fin)
            && segmentSequence &+ UInt32(segment.payload.count) == receiveNext
        if containsNewFinish {
            receiveNext &+= 1
            switch phase {
            case .established:
                phase = .closeWait
            case .finWait1:
                if outstandingSegment == nil {
                    enterTimeWait(nowTicks: nowTicks)
                } else {
                    phase = .closing
                }
            case .finWait2:
                enterTimeWait(nowTicks: nowTicks)
            case .timeWait:
                enterTimeWait(nowTicks: nowTicks)
            default:
                break
            }
            queueAcknowledgement()
            return newPayloadByteCount == 0
                ? .peerClosed
                : .receivedAndPeerClosed(byteCount: newPayloadByteCount)
        }

        switch phase {
        case .finWait1:
            if outstandingSegment == nil { phase = .finWait2 }
        case .closing:
            if outstandingSegment == nil {
                enterTimeWait(nowTicks: nowTicks)
            }
        case .lastAcknowledgement:
            if outstandingSegment == nil {
                phase = .closed
                pendingAction = nil
                return .closed
            }
        default:
            break
        }

        if newPayloadByteCount != 0 || duplicatePrefix != 0 {
            queueAcknowledgement()
            return newPayloadByteCount == 0
                ? .acknowledgementQueued
                : .received(byteCount: newPayloadByteCount)
        }
        return newlyConnected ? .connected : .ignored
    }

    private mutating func acknowledge(
        _ acknowledgementNumber: UInt32,
        nowTicks: UInt64
    ) {
        sendUnacknowledged = acknowledgementNumber
        guard var outstanding = outstandingSegment else { return }
        let sequenceStart = outstanding.header.sequenceNumber
        let acknowledgedByteCount = acknowledgementNumber &- sequenceStart
        let sequenceByteCount = outstanding.sequenceSpaceByteCount
        guard acknowledgedByteCount <= sequenceByteCount else { return }

        if acknowledgedByteCount == sequenceByteCount {
            outstandingSegment = nil
            if let pendingAction,
               pendingAction.header.sequenceNumber == sequenceStart,
               pendingAction.header.flags == outstanding.header.flags
            {
                self.pendingAction = nil
            }
            return
        }
        guard outstanding.payloadByteCount != 0,
              acknowledgedByteCount <= UInt32(outstanding.payloadByteCount),
              outboundStorage.discardPrefix(
                  Int(acknowledgedByteCount),
                  totalByteCount: outstanding.payloadByteCount
              )
        else {
            return
        }
        outstanding.payloadByteCount -= Int(acknowledgedByteCount)
        outstanding.header = makeHeader(
            flags: outstanding.header.flags,
            sequenceNumber: acknowledgementNumber
        )
        outstanding.retransmissionCount = 0
        outstanding.nextRetryDeadlineTicks = NetworkMonotonicTick.deadline(
            after: retryPolicy.initialRetryTicks,
            startingAt: nowTicks
        )
        outstandingSegment = outstanding
        if let pendingAction,
           pendingAction.header.sequenceNumber == sequenceStart
        {
            self.pendingAction = nil
        }
    }

    private mutating func queueOutstanding(
        flags: TCPFlags,
        sequenceNumber: UInt32,
        payloadByteCount: Int,
        nowTicks: UInt64
    ) {
        let header = makeHeader(flags: flags, sequenceNumber: sequenceNumber)
        outstandingSegment = TCPOutstandingSegment(
            header: header,
            payloadByteCount: payloadByteCount,
            wasTransmitted: false,
            retransmissionCount: 0,
            nextRetryDeadlineTicks: nowTicks
        )
        pendingAction = makeAction(
            header: header,
            payloadByteCount: payloadByteCount,
            isRetransmission: false
        )
    }

    private mutating func queueAcknowledgement() {
        if let outstandingSegment, !outstandingSegment.wasTransmitted {
            // Never replace the only queued SYN/FIN/data action with a pure
            // ACK. Refresh its cumulative acknowledgement instead; otherwise
            // an inbound packet between queueing and link submission could
            // strand an untransmitted segment with no future retry deadline.
            pendingAction = makeAction(
                header: outstandingSegment.header,
                payloadByteCount: outstandingSegment.payloadByteCount,
                isRetransmission: false
            )
            return
        }
        pendingAction = makeAction(
            header: makeHeader(
                flags: .acknowledgement,
                sequenceNumber: sendNext
            ),
            payloadByteCount: 0,
            isRetransmission: false
        )
    }

    private func makeHeader(
        flags: TCPFlags,
        sequenceNumber: UInt32
    ) -> TCPHeader {
        TCPHeader(
            sourcePort: localPort,
            destinationPort: remotePort,
            sequenceNumber: sequenceNumber,
            acknowledgementNumber: flags.contains(.acknowledgement)
                ? receiveNext
                : 0,
            flags: flags,
            windowSize: receiveWindowSize,
            options: flags.contains(.syn)
                ? TCPOptions(
                    maximumSegmentSize: UInt16(
                        TCPProtocol.maximumInlinePayloadByteCount
                    )
                )
                : TCPOptions()
        )
    }

    private func makeAction(
        header: TCPHeader,
        payloadByteCount: Int,
        isRetransmission: Bool
    ) -> TCPConnectionAction {
        let refreshedHeader = TCPHeader(
            sourcePort: header.sourcePort,
            destinationPort: header.destinationPort,
            sequenceNumber: header.sequenceNumber,
            acknowledgementNumber: header.flags.contains(.acknowledgement)
                ? receiveNext
                : 0,
            flags: header.flags,
            windowSize: receiveWindowSize,
            options: header.options
        )
        return TCPConnectionAction(
            sourceAddress: localAddress,
            destinationAddress: remoteAddress,
            header: refreshedHeader,
            payloadByteCount: payloadByteCount,
            isRetransmission: isRetransmission
        )
    }

    private mutating func enterTimeWait(nowTicks: UInt64) {
        phase = .timeWait
        outstandingSegment = nil
        timeWaitDeadlineTicks = NetworkMonotonicTick.deadline(
            after: retryPolicy.timeWaitTicks,
            startingAt: nowTicks
        )
    }

    private mutating func terminate(with failure: TCPConnectionFailure) {
        self.failure = failure
        phase = .closed
        outstandingSegment = nil
        pendingAction = nil
    }

    private mutating func clearConnectionState() {
        failure = nil
        remoteAddress = .unspecified
        remotePort = 0
        sendUnacknowledged = 0
        sendNext = 0
        receiveNext = 0
        peerWindowSize = 0
        peerMaximumSegmentSize = 536
        pendingAction = nil
        outstandingSegment = nil
        timeWaitDeadlineTicks = 0
    }

    private func retryInterval(attempt: UInt8) -> UInt64 {
        var interval = retryPolicy.initialRetryTicks
        var remaining = attempt
        while remaining != 0, interval < retryPolicy.maximumRetryTicks {
            if interval > retryPolicy.maximumRetryTicks / 2 {
                return retryPolicy.maximumRetryTicks
            }
            interval *= 2
            remaining &-= 1
        }
        return interval
    }

    private static func isUsableUnicast(_ address: IPv4Address) -> Bool {
        !address.isUnspecified
            && !address.isLimitedBroadcast
            && !address.isMulticast
    }
}
