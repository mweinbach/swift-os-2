/// Result of one bounded, allocation-free echo-listener receive operation.
enum NetworkTCPResponderEvent: Equatable {
    case ignored
    case accepted
    case responseQueued
    case echoQueued(byteCount: Int)
    case peerClosing
    case closed
    case reset
    case rejected
}

/// A single on-link TCP echo connection. The responder owns all persistent
/// connection and retransmission state by value; receive scratch is copied into
/// the connection's inline retransmission storage before this call returns.
struct NetworkTCPResponder {
    static let defaultPort: UInt16 = 7

    let retryPolicy: TCPConnectionRetryPolicy
    let listenPort: UInt16
    var connection: TCPConnection

    private var configuredInterface: IPv4NetworkConfiguration?
    private var closeAfterEcho = false

    init(
        retryPolicy: TCPConnectionRetryPolicy,
        listenPort: UInt16 = defaultPort
    ) {
        self.retryPolicy = retryPolicy
        self.listenPort = listenPort == 0 ? Self.defaultPort : listenPort
        connection = TCPConnection(retryPolicy: retryPolicy)
    }

    /// Address changes, DHCP expiration, and completed connections discard
    /// old remote identity before a listener is armed for the current lease.
    mutating func synchronize(
        configuration: IPv4NetworkConfiguration?,
        nowTicks: UInt64
    ) {
        guard let configuration else {
            if configuredInterface != nil || connection.phase != .closed {
                connection = TCPConnection(retryPolicy: retryPolicy)
                configuredInterface = nil
                closeAfterEcho = false
            }
            return
        }
        guard configuredInterface != configuration
                || connection.phase == .closed
        else {
            return
        }

        connection = TCPConnection(retryPolicy: retryPolicy)
        configuredInterface = configuration
        closeAfterEcho = false
        _ = connection.listen(
            localAddress: configuration.address,
            localPort: listenPort,
            initialSequenceNumber: UInt32(truncatingIfNeeded: nowTicks)
        )
    }

    mutating func actionDue(nowTicks: UInt64) -> TCPConnectionAction? {
        connection.actionDue(nowTicks: nowTicks)
    }

    /// `applicationScratch` may be the service's TX scratch: application bytes
    /// enter fixed inline connection storage before that scratch is reused for
    /// Ethernet/IPv4/TCP framing.
    mutating func receive(
        _ inbound: IPv4InboundTCPSegment,
        nowTicks: UInt64,
        applicationScratch: UnsafeMutableRawBufferPointer
    ) -> NetworkTCPResponderEvent {
        guard let configuredInterface,
              inbound.destinationAddress == configuredInterface.address,
              inbound.segment.header.destinationPort == listenPort,
              configuredInterface.isUsableNeighbor(inbound.sourceAddress),
              inbound.segment.payload.count
                  <= TCPProtocol.maximumInlinePayloadByteCount
        else {
            return .ignored
        }

        let result = connection.receive(
            inbound.segment,
            sourceAddress: inbound.sourceAddress,
            destinationAddress: inbound.destinationAddress,
            nowTicks: nowTicks,
            inboundOutput: applicationScratch
        )
        switch result {
        case .ignored:
            if closeAfterEcho,
               case .queued = connection.close(nowTicks: nowTicks)
            {
                closeAfterEcho = false
                return .peerClosing
            }
            return .ignored
        case .acknowledgementQueued:
            return .responseQueued
        case .connected:
            return .accepted
        case .received(let byteCount):
            return enqueueEcho(
                byteCount: byteCount,
                applicationScratch: applicationScratch,
                nowTicks: nowTicks,
                closeAfterwards: false
            )
        case .receivedAndPeerClosed(let byteCount):
            return enqueueEcho(
                byteCount: byteCount,
                applicationScratch: applicationScratch,
                nowTicks: nowTicks,
                closeAfterwards: true
            )
        case .peerClosed:
            guard case .queued = connection.close(nowTicks: nowTicks) else {
                return .responseQueued
            }
            return .peerClosing
        case .closed:
            closeAfterEcho = false
            return .closed
        case .reset:
            closeAfterEcho = false
            return .reset
        case .rejected:
            return .rejected
        }
    }

    private mutating func enqueueEcho(
        byteCount: Int,
        applicationScratch: UnsafeMutableRawBufferPointer,
        nowTicks: UInt64,
        closeAfterwards: Bool
    ) -> NetworkTCPResponderEvent {
        let scratch = UnsafeRawBufferPointer(applicationScratch)
        guard let payload = NetworkWire.view(
            scratch,
            offset: 0,
            count: byteCount
        ) else {
            return .rejected
        }
        guard case .queued = connection.send(payload, nowTicks: nowTicks) else {
            return .rejected
        }
        closeAfterEcho = closeAfterwards
        return .echoQueued(byteCount: byteCount)
    }
}
