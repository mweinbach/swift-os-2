/// Bounded RFC 862 UDP echo endpoint used to exercise the production data
/// plane. Only an exact unicast request from a usable on-link neighbor can be
/// reflected, so broadcast, routed, and oversized traffic never turns the
/// kernel into an amplification service.
enum NetworkDatagramResponder {
    static let echoPort: UInt16 = 7
    static let maximumEchoPayloadByteCount = 512

    enum Outcome: Equatable {
        case ignored
        case awaitingNeighbor
        case replied(frameByteCount: Int)
        case fault(NetworkLinkTransmitResult)
    }

    static func respond<Link: NetworkLink>(
        to event: IPv4PollingStackEvent,
        using service: inout PollingNetworkService<Link>,
        nowTicks: UInt64
    ) -> Outcome {
        guard case .udpDatagram(let datagram) = event,
              let configuration = service.networkConfiguration,
              datagram.destinationPort == echoPort,
              datagram.sourcePort != 0,
              datagram.destinationAddress == configuration.address,
              configuration.isUsableNeighbor(datagram.sourceAddress),
              datagram.payload.count <= maximumEchoPayloadByteCount,
              NetworkWire.contains(
                  datagram.payload,
                  offset: 0,
                  count: datagram.payload.count
              )
        else {
            return .ignored
        }

        switch service.sendUDP(
            destinationAddress: datagram.sourceAddress,
            sourcePort: echoPort,
            destinationPort: datagram.sourcePort,
            payload: datagram.payload,
            nowTicks: nowTicks
        ) {
        case .sent(let frameByteCount):
            return .replied(frameByteCount: frameByteCount)
        case .arpRequestSent, .awaitingARP:
            return .awaitingNeighbor
        case .transmitFailed(let failure):
            return .fault(failure)
        case .transmitScratchTooSmall:
            return .fault(.invalidFrame)
        case .linkIdentityMismatch:
            return .fault(.deviceFault)
        case .noNetworkConfiguration, .noRoute, .payloadTooLarge:
            return .ignored
        }
    }
}
