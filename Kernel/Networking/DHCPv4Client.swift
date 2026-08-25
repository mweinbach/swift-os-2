/// Allocation-free DHCPv4 client state and wire handling.
///
/// The caller supplies a stable transaction identifier and a monotonic tick
/// source. Tick units are deliberately opaque: retry policy values and
/// `nowTicks` only need to use the same clock. The state machine owns no packet
/// storage and retains no borrowed buffer after a call returns.
enum DHCPv4MessageType: UInt8, Equatable {
    case discover = 1
    case offer = 2
    case request = 3
    case decline = 4
    case acknowledgement = 5
    case negativeAcknowledgement = 6
    case release = 7
    case inform = 8
}

enum DHCPv4ClientPhase: UInt8, Equatable {
    case stopped
    case selecting
    case requesting
    case bound
    case renewing
    case rebinding
}

enum DHCPv4ClientAction: UInt8, Equatable {
    case sendDiscover
    case sendRequest
    case sendRenewal
    case sendRebind
}

struct DHCPv4RetryPolicy: Equatable {
    let initialRetryTicks: UInt64
    let maximumRetryTicks: UInt64

    init(initialRetryTicks: UInt64, maximumRetryTicks: UInt64) {
        let initial = initialRetryTicks == 0 ? 1 : initialRetryTicks
        self.initialRetryTicks = NetworkMonotonicTick.clampedInterval(initial)
        self.maximumRetryTicks = NetworkMonotonicTick.clampedInterval(
            maximumRetryTicks < self.initialRetryTicks
                ? self.initialRetryTicks
                : maximumRetryTicks
        )
    }
}

struct DHCPv4Lease: Equatable {
    let address: IPv4Address
    let subnetMask: IPv4Address?
    let router: IPv4Address?
    let domainNameServer: IPv4Address?
    let serverIdentifier: IPv4Address
    let leaseDurationSeconds: UInt32?
    let renewalTimeSeconds: UInt32?
    let rebindingTimeSeconds: UInt32?
    let acquiredAtTicks: UInt64
}

struct DHCPv4Offer: Equatable {
    let address: IPv4Address
    let subnetMask: IPv4Address?
    let router: IPv4Address?
    let domainNameServer: IPv4Address?
    let serverIdentifier: IPv4Address
    let relayAgentAddress: IPv4Address?
    let leaseDurationSeconds: UInt32?
    let renewalTimeSeconds: UInt32?
    let rebindingTimeSeconds: UInt32?
}

enum DHCPv4ReceiveRejection: Equatable {
    case invalidBuffer
    case packetTooShort(required: Int, available: Int)
    case notBootReply(UInt8)
    case unsupportedHardware(type: UInt8, addressLength: UInt8)
    case transactionMismatch(UInt32)
    case clientHardwareAddressMismatch
    case invalidMagicCookie
    case malformedOptions
    case missingMessageType
    case unexpectedMessageType(DHCPv4MessageType)
    case invalidOfferedAddress
    case missingServerIdentifier
    case invalidServerIdentifier
    case serverIdentifierMismatch
    case invalidRelayAgent
    case relayAgentMismatch
    case serverSourceMismatch
    case invalidReplyDestination
    case invalidSubnetMask
    case invalidRouter
    case invalidLeaseDuration
    case invalidLeaseTimers
    case acknowledgedAddressMismatch
}

enum DHCPv4ReceiveResult: Equatable {
    case ignored
    case offered(DHCPv4Offer)
    case bound(DHCPv4Lease)
    case restartedAfterNegativeAcknowledgement
    case rejected(DHCPv4ReceiveRejection)
}

enum DHCPv4EncodeRejection: Equatable {
    case actionDoesNotMatchState
    case missingOffer
    case missingLease
    case outputBufferTooSmall(required: Int, available: Int)
    case invalidOutputBuffer
}

enum DHCPv4EncodeResult: Equatable {
    case encoded(byteCount: Int)
    case rejected(DHCPv4EncodeRejection)
}

private struct DHCPv4ParsedReply {
    let transactionIdentifier: UInt32
    let clientHardwareAddress: MACAddress
    let offeredAddress: IPv4Address
    let relayAgentAddress: IPv4Address
    let messageType: DHCPv4MessageType
    let subnetMask: IPv4Address?
    let router: IPv4Address?
    let domainNameServer: IPv4Address?
    let serverIdentifier: IPv4Address?
    let leaseDurationSeconds: UInt32?
    let renewalTimeSeconds: UInt32?
    let rebindingTimeSeconds: UInt32?
}

private enum DHCPv4ReplyDecodeResult {
    case decoded(DHCPv4ParsedReply)
    case rejected(DHCPv4ReceiveRejection)
}

private struct DHCPv4OptionFields {
    var messageType: DHCPv4MessageType?
    var subnetMask: IPv4Address?
    var router: IPv4Address?
    var domainNameServer: IPv4Address?
    var serverIdentifier: IPv4Address?
    var leaseDurationSeconds: UInt32?
    var renewalTimeSeconds: UInt32?
    var rebindingTimeSeconds: UInt32?
    var overloadSelector: UInt8?
}

private enum DHCPv4Wire {
    static let bootRequest: UInt8 = 1
    static let bootReply: UInt8 = 2
    static let ethernetHardwareType: UInt8 = 1
    static let ethernetHardwareAddressLength: UInt8 = 6
    static let fixedHeaderByteCount = 236
    static let serverNameOffset = 44
    static let serverNameByteCount = 64
    static let bootFileOffset = 108
    static let bootFileByteCount = 128
    static let optionsOffset = 240
    static let minimumReplyByteCount = optionsOffset
    /// RFC 2131 clients accept at least 576-byte IP datagrams. A 300-byte
    /// BOOTP/DHCP payload stays compatible with legacy relays while leaving
    /// ample room in a normal Ethernet MTU.
    static let clientPacketByteCount = 300
    static let magicCookie: UInt32 = 0x6382_5363

    static let optionPad: UInt8 = 0
    static let optionSubnetMask: UInt8 = 1
    static let optionRouter: UInt8 = 3
    static let optionDomainNameServer: UInt8 = 6
    static let optionRequestedAddress: UInt8 = 50
    static let optionLeaseTime: UInt8 = 51
    static let optionOverload: UInt8 = 52
    static let optionMessageType: UInt8 = 53
    static let optionServerIdentifier: UInt8 = 54
    static let optionParameterRequestList: UInt8 = 55
    static let optionMaximumMessageSize: UInt8 = 57
    static let optionRenewalTime: UInt8 = 58
    static let optionRebindingTime: UInt8 = 59
    static let optionClientIdentifier: UInt8 = 61
    static let optionEnd: UInt8 = 255

    static func decodeReply(
        _ input: UnsafeRawBufferPointer
    ) -> DHCPv4ReplyDecodeResult {
        guard NetworkWire.contains(input, offset: 0, count: input.count) else {
            return .rejected(.invalidBuffer)
        }
        guard input.count >= minimumReplyByteCount else {
            return .rejected(
                .packetTooShort(
                    required: minimumReplyByteCount,
                    available: input.count
                )
            )
        }
        guard input[0] == bootReply else {
            return .rejected(.notBootReply(input[0]))
        }
        guard input[1] == ethernetHardwareType,
              input[2] == ethernetHardwareAddressLength
        else {
            return .rejected(
                .unsupportedHardware(type: input[1], addressLength: input[2])
            )
        }
        guard let transactionIdentifier = NetworkWire.readUInt32BE(
                  input,
                  at: 4
              ),
              let offeredAddress = IPv4Address.decode(from: input, at: 16),
              let relayAgentAddress = IPv4Address.decode(from: input, at: 24),
              let clientHardwareAddress = MACAddress.decode(from: input, at: 28),
              let magicCookie = NetworkWire.readUInt32BE(input, at: 236)
        else {
            return .rejected(.invalidBuffer)
        }
        guard magicCookie == self.magicCookie else {
            return .rejected(.invalidMagicCookie)
        }

        var options = DHCPv4OptionFields()
        guard decodeOptions(
            input,
            offset: optionsOffset,
            byteCount: input.count - optionsOffset,
            allowsOverloadSelector: true,
            into: &options
        ) else {
            return .rejected(.malformedOptions)
        }
        if let overloadSelector = options.overloadSelector {
            if overloadSelector & 1 != 0,
               !decodeOptions(
                   input,
                   offset: bootFileOffset,
                   byteCount: bootFileByteCount,
                   allowsOverloadSelector: false,
                   into: &options
               )
            {
                return .rejected(.malformedOptions)
            }
            if overloadSelector & 2 != 0,
               !decodeOptions(
                   input,
                   offset: serverNameOffset,
                   byteCount: serverNameByteCount,
                   allowsOverloadSelector: false,
                   into: &options
               )
            {
                return .rejected(.malformedOptions)
            }
        }
        guard let messageType = options.messageType else {
            return .rejected(.missingMessageType)
        }
        return .decoded(
            DHCPv4ParsedReply(
                transactionIdentifier: transactionIdentifier,
                clientHardwareAddress: clientHardwareAddress,
                offeredAddress: offeredAddress,
                relayAgentAddress: relayAgentAddress,
                messageType: messageType,
                subnetMask: options.subnetMask,
                router: options.router,
                domainNameServer: options.domainNameServer,
                serverIdentifier: options.serverIdentifier,
                leaseDurationSeconds: options.leaseDurationSeconds,
                renewalTimeSeconds: options.renewalTimeSeconds,
                rebindingTimeSeconds: options.rebindingTimeSeconds
            )
        )
    }

    private static func decodeOptions(
        _ input: UnsafeRawBufferPointer,
        offset startOffset: Int,
        byteCount: Int,
        allowsOverloadSelector: Bool,
        into options: inout DHCPv4OptionFields
    ) -> Bool {
        guard NetworkWire.contains(input, offset: startOffset, count: byteCount)
        else {
            return false
        }
        var offset = startOffset
        let endOffset = startOffset + byteCount
        while offset < endOffset {
            let code = input[offset]
            offset += 1
            if code == optionPad { continue }
            if code == optionEnd { return true }

            guard offset < endOffset else { return false }
            let length = Int(input[offset])
            offset += 1
            guard length <= endOffset - offset,
                  NetworkWire.contains(input, offset: offset, count: length)
            else {
                return false
            }

            switch code {
            case optionOverload:
                guard allowsOverloadSelector,
                      length == 1,
                      options.overloadSelector == nil,
                      input[offset] >= 1,
                      input[offset] <= 3
                else {
                    return false
                }
                options.overloadSelector = input[offset]
            case optionMessageType:
                guard length == 1,
                      options.messageType == nil,
                      let decoded = DHCPv4MessageType(rawValue: input[offset])
                else {
                    return false
                }
                options.messageType = decoded
            case optionSubnetMask:
                guard length == 4,
                      options.subnetMask == nil,
                      let decoded = IPv4Address.decode(from: input, at: offset)
                else {
                    return false
                }
                options.subnetMask = decoded
            case optionRouter:
                guard length >= 4,
                      length & 3 == 0,
                      options.router == nil,
                      let decoded = IPv4Address.decode(from: input, at: offset)
                else {
                    return false
                }
                options.router = decoded
            case optionDomainNameServer:
                guard length >= 4,
                      length & 3 == 0,
                      options.domainNameServer == nil,
                      let decoded = IPv4Address.decode(from: input, at: offset)
                else {
                    return false
                }
                options.domainNameServer = decoded
            case optionServerIdentifier:
                guard length == 4,
                      options.serverIdentifier == nil,
                      let decoded = IPv4Address.decode(from: input, at: offset)
                else {
                    return false
                }
                options.serverIdentifier = decoded
            case optionLeaseTime:
                guard length == 4,
                      options.leaseDurationSeconds == nil,
                      let decoded = NetworkWire.readUInt32BE(input, at: offset)
                else {
                    return false
                }
                options.leaseDurationSeconds = decoded
            case optionRenewalTime:
                guard length == 4,
                      options.renewalTimeSeconds == nil,
                      let decoded = NetworkWire.readUInt32BE(input, at: offset)
                else {
                    return false
                }
                options.renewalTimeSeconds = decoded
            case optionRebindingTime:
                guard length == 4,
                      options.rebindingTimeSeconds == nil,
                      let decoded = NetworkWire.readUInt32BE(input, at: offset)
                else {
                    return false
                }
                options.rebindingTimeSeconds = decoded
            default:
                break
            }
            offset += length
        }
        return false
    }

    static func encodeClientPacket(
        action: DHCPv4ClientAction,
        transactionIdentifier: UInt32,
        hardwareAddress: MACAddress,
        offer: DHCPv4Offer?,
        lease: DHCPv4Lease?,
        into output: UnsafeMutableRawBufferPointer
    ) -> DHCPv4EncodeResult {
        let required = clientPacketByteCount
        guard output.count >= required else {
            return .rejected(
                .outputBufferTooSmall(
                    required: required,
                    available: output.count
                )
            )
        }
        guard NetworkWire.contains(output, offset: 0, count: required),
              NetworkWire.zero(output, offset: 0, count: required)
        else {
            return .rejected(.invalidOutputBuffer)
        }
        if action == .sendRequest && offer == nil {
            return .rejected(.missingOffer)
        }
        if (action == .sendRenewal || action == .sendRebind) && lease == nil {
            return .rejected(.missingLease)
        }

        output[0] = bootRequest
        output[1] = ethernetHardwareType
        output[2] = ethernetHardwareAddressLength
        guard NetworkWire.writeUInt32BE(
                  transactionIdentifier,
                  to: output,
                  at: 4
              ),
              NetworkWire.writeUInt16BE(
                  action == .sendRenewal ? 0 : 0x8000,
                  to: output,
                  at: 10
              ),
              hardwareAddress.encode(to: output, at: 28),
              NetworkWire.writeUInt32BE(magicCookie, to: output, at: 236)
        else {
            return .rejected(.invalidOutputBuffer)
        }
        if action == .sendRenewal || action == .sendRebind {
            guard let lease,
                  lease.address.encode(to: output, at: 12)
            else {
                return .rejected(.invalidOutputBuffer)
            }
        }

        var offset = optionsOffset
        guard writeOptionByte(
                  optionMessageType,
                  value: action == .sendDiscover
                      ? DHCPv4MessageType.discover.rawValue
                      : DHCPv4MessageType.request.rawValue,
                  to: output,
                  offset: &offset
              ),
              writeClientIdentifier(
                  hardwareAddress,
                  to: output,
                  offset: &offset
              )
        else {
            return .rejected(.invalidOutputBuffer)
        }

        if action == .sendRequest, let offer {
            guard writeOptionAddress(
                      optionRequestedAddress,
                      value: offer.address,
                      to: output,
                      offset: &offset
                  ),
                  writeOptionAddress(
                      optionServerIdentifier,
                      value: offer.serverIdentifier,
                      to: output,
                      offset: &offset
                  )
            else {
                return .rejected(.invalidOutputBuffer)
            }
        }

        guard writeMaximumMessageSize(to: output, offset: &offset),
              writeParameterRequestList(to: output, offset: &offset),
              offset < required
        else {
            return .rejected(.invalidOutputBuffer)
        }
        output[offset] = optionEnd
        return .encoded(byteCount: required)
    }

    private static func writeOptionByte(
        _ code: UInt8,
        value: UInt8,
        to output: UnsafeMutableRawBufferPointer,
        offset: inout Int
    ) -> Bool {
        guard NetworkWire.contains(output, offset: offset, count: 3) else {
            return false
        }
        output[offset] = code
        output[offset + 1] = 1
        output[offset + 2] = value
        offset += 3
        return true
    }

    private static func writeOptionAddress(
        _ code: UInt8,
        value: IPv4Address,
        to output: UnsafeMutableRawBufferPointer,
        offset: inout Int
    ) -> Bool {
        guard NetworkWire.contains(output, offset: offset, count: 6) else {
            return false
        }
        output[offset] = code
        output[offset + 1] = 4
        guard value.encode(to: output, at: offset + 2) else { return false }
        offset += 6
        return true
    }

    private static func writeClientIdentifier(
        _ hardwareAddress: MACAddress,
        to output: UnsafeMutableRawBufferPointer,
        offset: inout Int
    ) -> Bool {
        guard NetworkWire.contains(output, offset: offset, count: 9) else {
            return false
        }
        output[offset] = optionClientIdentifier
        output[offset + 1] = 7
        output[offset + 2] = ethernetHardwareType
        guard hardwareAddress.encode(to: output, at: offset + 3) else {
            return false
        }
        offset += 9
        return true
    }

    private static func writeMaximumMessageSize(
        to output: UnsafeMutableRawBufferPointer,
        offset: inout Int
    ) -> Bool {
        guard NetworkWire.contains(output, offset: offset, count: 4) else {
            return false
        }
        output[offset] = optionMaximumMessageSize
        output[offset + 1] = 2
        guard NetworkWire.writeUInt16BE(576, to: output, at: offset + 2) else {
            return false
        }
        offset += 4
        return true
    }

    private static func writeParameterRequestList(
        to output: UnsafeMutableRawBufferPointer,
        offset: inout Int
    ) -> Bool {
        guard NetworkWire.contains(output, offset: offset, count: 9) else {
            return false
        }
        output[offset] = optionParameterRequestList
        output[offset + 1] = 7
        output[offset + 2] = optionSubnetMask
        output[offset + 3] = optionRouter
        output[offset + 4] = optionDomainNameServer
        output[offset + 5] = optionLeaseTime
        output[offset + 6] = optionServerIdentifier
        output[offset + 7] = optionRenewalTime
        output[offset + 8] = optionRebindingTime
        offset += 9
        return true
    }
}

struct DHCPv4Client {
    let hardwareAddress: MACAddress
    let transactionIdentifier: UInt32
    let retryPolicy: DHCPv4RetryPolicy
    let counterFrequency: UInt64

    private(set) var phase: DHCPv4ClientPhase = .stopped
    private(set) var nextRetryDeadlineTicks: UInt64 = 0
    private(set) var retryAttempt: UInt8 = 0
    private(set) var selectedOffer: DHCPv4Offer?
    private(set) var lease: DHCPv4Lease?
    private(set) var renewalDeadlineTicks: UInt64?
    private(set) var rebindingDeadlineTicks: UInt64?
    private(set) var leaseExpirationDeadlineTicks: UInt64?

    init(
        hardwareAddress: MACAddress,
        transactionIdentifier: UInt32,
        retryPolicy: DHCPv4RetryPolicy,
        counterFrequency: UInt64 = 1
    ) {
        self.hardwareAddress = hardwareAddress
        self.transactionIdentifier = transactionIdentifier
        self.retryPolicy = retryPolicy
        self.counterFrequency = counterFrequency == 0 ? 1 : counterFrequency
    }

    mutating func start(nowTicks: UInt64) {
        phase = .selecting
        selectedOffer = nil
        lease = nil
        clearLeaseDeadlines()
        retryAttempt = 0
        nextRetryDeadlineTicks = nowTicks
    }

    mutating func stop() {
        phase = .stopped
        selectedOffer = nil
        lease = nil
        clearLeaseDeadlines()
        retryAttempt = 0
        nextRetryDeadlineTicks = 0
    }

    mutating func actionDue(nowTicks: UInt64) -> DHCPv4ClientAction? {
        advanceLeaseState(nowTicks: nowTicks)
        guard NetworkMonotonicTick.hasReached(
            nextRetryDeadlineTicks,
            nowTicks: nowTicks
        ) else { return nil }
        switch phase {
        case .selecting:
            return .sendDiscover
        case .requesting:
            return .sendRequest
        case .renewing:
            return .sendRenewal
        case .rebinding:
            return .sendRebind
        case .stopped, .bound:
            return nil
        }
    }

    func encode(
        action: DHCPv4ClientAction,
        into output: UnsafeMutableRawBufferPointer
    ) -> DHCPv4EncodeResult {
        switch (phase, action) {
        case (.selecting, .sendDiscover):
            break
        case (.requesting, .sendRequest):
            guard selectedOffer != nil else {
                return .rejected(.missingOffer)
            }
        case (.renewing, .sendRenewal), (.rebinding, .sendRebind):
            guard lease != nil else {
                return .rejected(.missingLease)
            }
        default:
            return .rejected(.actionDoesNotMatchState)
        }
        return DHCPv4Wire.encodeClientPacket(
            action: action,
            transactionIdentifier: transactionIdentifier,
            hardwareAddress: hardwareAddress,
            offer: selectedOffer,
            lease: lease,
            into: output
        )
    }

    /// Advances exponential retry state only after a link accepted the frame.
    /// A transient device failure therefore remains immediately retryable.
    mutating func noteTransmitted(
        action: DHCPv4ClientAction,
        nowTicks: UInt64
    ) {
        guard (phase == .selecting && action == .sendDiscover)
                || (phase == .requesting && action == .sendRequest)
                || (phase == .renewing && action == .sendRenewal)
                || (phase == .rebinding && action == .sendRebind)
        else {
            return
        }
        let interval = retryInterval(attempt: retryAttempt)
        nextRetryDeadlineTicks = NetworkMonotonicTick.deadline(
            after: interval,
            startingAt: nowTicks
        )
        if retryAttempt != UInt8.max { retryAttempt &+= 1 }
    }

    mutating func deferAction(until deadlineTicks: UInt64) {
        guard phase == .renewing || phase == .rebinding else { return }
        nextRetryDeadlineTicks = deadlineTicks
    }

    mutating func retryLeaseActionImmediately(nowTicks: UInt64) {
        guard phase == .renewing || phase == .rebinding else { return }
        nextRetryDeadlineTicks = nowTicks
    }

    mutating func receive(
        _ input: UnsafeRawBufferPointer,
        nowTicks: UInt64,
        sourceAddress: IPv4Address? = nil,
        destinationAddress: IPv4Address? = nil
    ) -> DHCPv4ReceiveResult {
        let parsed: DHCPv4ParsedReply
        switch DHCPv4Wire.decodeReply(input) {
        case .decoded(let packet):
            parsed = packet
        case .rejected(let rejection):
            return .rejected(rejection)
        }

        guard parsed.transactionIdentifier == transactionIdentifier else {
            return .rejected(
                .transactionMismatch(parsed.transactionIdentifier)
            )
        }
        guard parsed.clientHardwareAddress == hardwareAddress else {
            return .rejected(.clientHardwareAddressMismatch)
        }

        switch parsed.messageType {
        case .offer:
            guard phase == .selecting else { return .ignored }
            guard !parsed.offeredAddress.isUnspecified,
                  !parsed.offeredAddress.isLimitedBroadcast,
                  !parsed.offeredAddress.isMulticast
            else {
                return .rejected(.invalidOfferedAddress)
            }
            guard let serverIdentifier = parsed.serverIdentifier else {
                return .rejected(.missingServerIdentifier)
            }
            guard isUsableUnicast(serverIdentifier) else {
                return .rejected(.invalidServerIdentifier)
            }
            if let rejection = validateLeaseParameters(
                address: parsed.offeredAddress,
                subnetMask: parsed.subnetMask,
                router: parsed.router,
                leaseDurationSeconds: parsed.leaseDurationSeconds,
                renewalTimeSeconds: parsed.renewalTimeSeconds,
                rebindingTimeSeconds: parsed.rebindingTimeSeconds
            ) {
                return .rejected(rejection)
            }
            let relayAgentAddress: IPv4Address?
            if parsed.relayAgentAddress.isUnspecified {
                relayAgentAddress = nil
            } else {
                guard isUsableUnicast(parsed.relayAgentAddress) else {
                    return .rejected(.invalidRelayAgent)
                }
                relayAgentAddress = parsed.relayAgentAddress
            }
            if let rejection = validateReplyEnvelope(
                parsed,
                serverIdentifier: serverIdentifier,
                expectedRelayAgentAddress: relayAgentAddress,
                expectedDestination: parsed.offeredAddress,
                sourceAddress: sourceAddress,
                destinationAddress: destinationAddress
            ) {
                return .rejected(rejection)
            }
            let offer = DHCPv4Offer(
                address: parsed.offeredAddress,
                subnetMask: parsed.subnetMask,
                router: parsed.router,
                domainNameServer: parsed.domainNameServer,
                serverIdentifier: serverIdentifier,
                relayAgentAddress: relayAgentAddress,
                leaseDurationSeconds: parsed.leaseDurationSeconds,
                renewalTimeSeconds: parsed.renewalTimeSeconds,
                rebindingTimeSeconds: parsed.rebindingTimeSeconds
            )
            selectedOffer = offer
            phase = .requesting
            retryAttempt = 0
            nextRetryDeadlineTicks = nowTicks
            return .offered(offer)

        case .acknowledgement:
            guard (phase == .requesting
                || phase == .renewing
                || phase == .rebinding),
                  let offer = selectedOffer
            else {
                return .ignored
            }
            guard let responseServer = parsed.serverIdentifier else {
                return .rejected(.missingServerIdentifier)
            }
            guard isUsableUnicast(responseServer) else {
                return .rejected(.invalidServerIdentifier)
            }
            if phase != .rebinding, responseServer != offer.serverIdentifier {
                return .rejected(.serverIdentifierMismatch)
            }
            guard parsed.offeredAddress == offer.address else {
                return .rejected(.acknowledgedAddressMismatch)
            }
            let responseRelayAgentAddress: IPv4Address?
            if phase == .rebinding {
                if parsed.relayAgentAddress.isUnspecified {
                    responseRelayAgentAddress = nil
                } else {
                    guard isUsableUnicast(parsed.relayAgentAddress) else {
                        return .rejected(.invalidRelayAgent)
                    }
                    responseRelayAgentAddress = parsed.relayAgentAddress
                }
            } else {
                responseRelayAgentAddress = offer.relayAgentAddress
            }
            if let rejection = validateReplyEnvelope(
                parsed,
                serverIdentifier: responseServer,
                expectedRelayAgentAddress: responseRelayAgentAddress,
                expectedDestination: offer.address,
                sourceAddress: sourceAddress,
                destinationAddress: destinationAddress
            ) {
                return .rejected(rejection)
            }
            let subnetMask = parsed.subnetMask ?? offer.subnetMask
            let router = parsed.router ?? offer.router
            let leaseDurationSeconds = parsed.leaseDurationSeconds
                ?? offer.leaseDurationSeconds
            let renewalTimeSeconds = parsed.renewalTimeSeconds
                ?? offer.renewalTimeSeconds
            let rebindingTimeSeconds = parsed.rebindingTimeSeconds
                ?? offer.rebindingTimeSeconds
            if let rejection = validateLeaseParameters(
                address: parsed.offeredAddress,
                subnetMask: subnetMask,
                router: router,
                leaseDurationSeconds: leaseDurationSeconds,
                renewalTimeSeconds: renewalTimeSeconds,
                rebindingTimeSeconds: rebindingTimeSeconds
            ) {
                return .rejected(rejection)
            }
            let boundLease = DHCPv4Lease(
                address: parsed.offeredAddress,
                subnetMask: subnetMask,
                router: router,
                domainNameServer:
                    parsed.domainNameServer ?? offer.domainNameServer,
                serverIdentifier: responseServer,
                leaseDurationSeconds: leaseDurationSeconds,
                renewalTimeSeconds: renewalTimeSeconds,
                rebindingTimeSeconds: rebindingTimeSeconds,
                acquiredAtTicks: nowTicks
            )
            lease = boundLease
            selectedOffer = DHCPv4Offer(
                address: boundLease.address,
                subnetMask: boundLease.subnetMask,
                router: boundLease.router,
                domainNameServer: boundLease.domainNameServer,
                serverIdentifier: responseServer,
                relayAgentAddress: responseRelayAgentAddress,
                leaseDurationSeconds: boundLease.leaseDurationSeconds,
                renewalTimeSeconds: boundLease.renewalTimeSeconds,
                rebindingTimeSeconds: boundLease.rebindingTimeSeconds
            )
            phase = .bound
            retryAttempt = 0
            scheduleLeaseDeadlines(for: boundLease)
            return .bound(boundLease)

        case .negativeAcknowledgement:
            guard (phase == .requesting
                || phase == .renewing
                || phase == .rebinding),
                  let offer = selectedOffer
            else {
                return .ignored
            }
            guard let responseServer = parsed.serverIdentifier else {
                return .rejected(.missingServerIdentifier)
            }
            guard isUsableUnicast(responseServer) else {
                return .rejected(.invalidServerIdentifier)
            }
            guard phase == .rebinding
                    || responseServer == offer.serverIdentifier
            else {
                return .rejected(.serverIdentifierMismatch)
            }
            let responseRelayAgentAddress: IPv4Address?
            if phase == .rebinding {
                if parsed.relayAgentAddress.isUnspecified {
                    responseRelayAgentAddress = nil
                } else {
                    guard isUsableUnicast(parsed.relayAgentAddress) else {
                        return .rejected(.invalidRelayAgent)
                    }
                    responseRelayAgentAddress = parsed.relayAgentAddress
                }
            } else {
                responseRelayAgentAddress = offer.relayAgentAddress
            }
            if let rejection = validateReplyEnvelope(
                parsed,
                serverIdentifier: responseServer,
                expectedRelayAgentAddress: responseRelayAgentAddress,
                expectedDestination: offer.address,
                sourceAddress: sourceAddress,
                destinationAddress: destinationAddress
            ) {
                return .rejected(rejection)
            }
            start(nowTicks: nowTicks)
            return .restartedAfterNegativeAcknowledgement

        default:
            return .rejected(.unexpectedMessageType(parsed.messageType))
        }
    }

    private func retryInterval(attempt: UInt8) -> UInt64 {
        var interval = retryPolicy.initialRetryTicks
        var remainingDoublings = attempt
        while remainingDoublings > 0,
              interval < retryPolicy.maximumRetryTicks
        {
            if interval > retryPolicy.maximumRetryTicks / 2 {
                interval = retryPolicy.maximumRetryTicks
            } else {
                interval *= 2
            }
            remainingDoublings &-= 1
        }
        return interval > retryPolicy.maximumRetryTicks
            ? retryPolicy.maximumRetryTicks
            : interval
    }

    private mutating func advanceLeaseState(nowTicks: UInt64) {
        guard phase == .bound || phase == .renewing || phase == .rebinding,
              lease != nil,
              let expirationDeadline = leaseExpirationDeadlineTicks
        else {
            return
        }
        if NetworkMonotonicTick.hasReached(
            expirationDeadline,
            nowTicks: nowTicks
        ) {
            start(nowTicks: nowTicks)
            return
        }
        if let rebindingDeadline = rebindingDeadlineTicks,
           NetworkMonotonicTick.hasReached(
               rebindingDeadline,
               nowTicks: nowTicks
           ),
           phase != .rebinding
        {
            phase = .rebinding
            retryAttempt = 0
            nextRetryDeadlineTicks = nowTicks
            return
        }
        if phase == .bound,
           let renewalDeadline = renewalDeadlineTicks,
           NetworkMonotonicTick.hasReached(renewalDeadline, nowTicks: nowTicks)
        {
            phase = .renewing
            retryAttempt = 0
            nextRetryDeadlineTicks = nowTicks
        }
    }

    private mutating func clearLeaseDeadlines() {
        renewalDeadlineTicks = nil
        rebindingDeadlineTicks = nil
        leaseExpirationDeadlineTicks = nil
    }

    private mutating func scheduleLeaseDeadlines(for lease: DHCPv4Lease) {
        clearLeaseDeadlines()
        nextRetryDeadlineTicks = UInt64.max
        guard let leaseDurationSeconds = lease.leaseDurationSeconds,
              leaseDurationSeconds != UInt32.max
        else {
            return
        }
        let leaseTicks = ticks(for: leaseDurationSeconds)
        guard leaseTicks > 0 else { return }

        var renewalTicks = lease.renewalTimeSeconds.map(ticks(for:))
            ?? leaseTicks / 2
        if renewalTicks == 0 { renewalTicks = 1 }
        if renewalTicks >= leaseTicks {
            renewalTicks = leaseTicks > 1 ? leaseTicks - 1 : leaseTicks
        }

        var rebindingTicks: UInt64
        if let rebindingTimeSeconds = lease.rebindingTimeSeconds {
            rebindingTicks = ticks(for: rebindingTimeSeconds)
        } else {
            rebindingTicks = leaseTicks / 8 * 7
                + leaseTicks % 8 * 7 / 8
        }
        if rebindingTicks <= renewalTicks {
            rebindingTicks = renewalTicks < leaseTicks - 1
                ? renewalTicks + 1
                : leaseTicks
        } else if rebindingTicks >= leaseTicks {
            rebindingTicks = leaseTicks
        }

        renewalDeadlineTicks = NetworkMonotonicTick.deadline(
            after: renewalTicks,
            startingAt: lease.acquiredAtTicks
        )
        rebindingDeadlineTicks = NetworkMonotonicTick.deadline(
            after: rebindingTicks,
            startingAt: lease.acquiredAtTicks
        )
        leaseExpirationDeadlineTicks = NetworkMonotonicTick.deadline(
            after: leaseTicks,
            startingAt: lease.acquiredAtTicks
        )
        if let renewalDeadlineTicks {
            nextRetryDeadlineTicks = renewalDeadlineTicks
        }
    }

    private func ticks(for seconds: UInt32) -> UInt64 {
        let duration = UInt64(seconds)
        let maximum = NetworkMonotonicTick.maximumInterval
        guard duration <= maximum / counterFrequency else { return maximum }
        return duration * counterFrequency
    }

    private func validateReplyEnvelope(
        _ parsed: DHCPv4ParsedReply,
        serverIdentifier: IPv4Address,
        expectedRelayAgentAddress: IPv4Address?,
        expectedDestination: IPv4Address,
        sourceAddress: IPv4Address?,
        destinationAddress: IPv4Address?
    ) -> DHCPv4ReceiveRejection? {
        let actualRelayAgentAddress = parsed.relayAgentAddress.isUnspecified
            ? nil
            : parsed.relayAgentAddress
        guard actualRelayAgentAddress == expectedRelayAgentAddress else {
            return .relayAgentMismatch
        }
        if let sourceAddress,
           sourceAddress != (expectedRelayAgentAddress ?? serverIdentifier)
        {
            return .serverSourceMismatch
        }
        if let destinationAddress,
           !destinationAddress.isLimitedBroadcast,
           destinationAddress != expectedDestination
        {
            return .invalidReplyDestination
        }
        return nil
    }

    private func validateLeaseParameters(
        address: IPv4Address,
        subnetMask: IPv4Address?,
        router: IPv4Address?,
        leaseDurationSeconds: UInt32?,
        renewalTimeSeconds: UInt32?,
        rebindingTimeSeconds: UInt32?
    ) -> DHCPv4ReceiveRejection? {
        if let leaseDurationSeconds, leaseDurationSeconds == 0 {
            return .invalidLeaseDuration
        }
        if renewalTimeSeconds != nil || rebindingTimeSeconds != nil {
            guard let leaseDurationSeconds else { return .invalidLeaseTimers }
            if let renewalTimeSeconds,
               renewalTimeSeconds == 0
                    || renewalTimeSeconds >= leaseDurationSeconds
            {
                return .invalidLeaseTimers
            }
            if let rebindingTimeSeconds,
               rebindingTimeSeconds == 0
                    || rebindingTimeSeconds >= leaseDurationSeconds
            {
                return .invalidLeaseTimers
            }
            if let renewalTimeSeconds,
               let rebindingTimeSeconds,
               renewalTimeSeconds >= rebindingTimeSeconds
            {
                return .invalidLeaseTimers
            }
        }

        if let subnetMask {
            let hostMask = ~subnetMask.rawValue
            guard !subnetMask.isUnspecified,
                  hostMask & (hostMask &+ 1) == 0
            else {
                return .invalidSubnetMask
            }
            if hostMask > 1 {
                let hostIdentifier = address.rawValue & hostMask
                guard hostIdentifier != 0, hostIdentifier != hostMask else {
                    return .invalidOfferedAddress
                }
            }
        }

        if let router {
            guard isUsableUnicast(router), router != address else {
                return .invalidRouter
            }
            if let subnetMask {
                guard router.rawValue & subnetMask.rawValue
                        == address.rawValue & subnetMask.rawValue
                else {
                    return .invalidRouter
                }
                let hostMask = ~subnetMask.rawValue
                if hostMask > 1 {
                    let hostIdentifier = router.rawValue & hostMask
                    guard hostIdentifier != 0, hostIdentifier != hostMask else {
                        return .invalidRouter
                    }
                }
            }
        }
        return nil
    }

    private func isUsableUnicast(_ address: IPv4Address) -> Bool {
        !address.isUnspecified
            && !address.isLimitedBroadcast
            && !address.isMulticast
    }
}
