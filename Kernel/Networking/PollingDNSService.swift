/// Result of admitting one explicit DNS request onto the configured network.
enum PollingDNSStartResult: Equatable {
    case started(sourcePort: UInt16, transactionIdentifier: UInt16)
    case busy
    case noNetworkConfiguration
    case noDomainNameServer
    case rejected(DNSClientStartRejection)
}

enum PollingDNSReceiveResult: Equatable {
    case ignored
    case resolved(DNSResolution)
    case rejected(DNSResponseRejection)
    case timedOut
    case networkUnavailable
}

enum PollingDNSSendResult: Equatable {
    case idle
    case sent(frameByteCount: Int)
    case arpRequestSent(target: IPv4Address)
    case awaitingARP(target: IPv4Address, retryAtTicks: UInt64)
    case timedOut
    case networkUnavailable
    case noRoute(destination: IPv4Address)
    case queryRejected(DNSQueryEncodeRejection)
    case transmitFailed(NetworkLinkTransmitResult)
}

/// The largest uncompressed DNS A query is a 12-byte header, a 255-byte
/// domain name, and four question bytes. Thirty-four words provide 272 inline
/// bytes without borrowing network scratch or allocating guest heap memory.
private struct PollingDNSQueryScratch {
    private var words: (
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
        UInt64, UInt64
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0
    )

    mutating func send<Link: NetworkLink>(
        client: inout DNSClient,
        using network: inout PollingNetworkService<Link>,
        nowTicks: UInt64
    ) -> PollingDNSSendResult {
        withUnsafeMutableBytes(of: &words) { storage in
            let byteCount: Int
            switch client.encodeQuery(into: storage) {
            case .encoded(let encodedByteCount):
                byteCount = encodedByteCount
            case .rejected(let rejection):
                return .queryRejected(rejection)
            }
            guard byteCount <= storage.count,
                  let baseAddress = storage.baseAddress
            else {
                return .queryRejected(.invalidOutputBuffer)
            }

            let query = UnsafeRawBufferPointer(
                start: baseAddress,
                count: byteCount
            )
            switch network.sendUDP(
                destinationAddress: client.serverAddress,
                sourcePort: client.sourcePort,
                destinationPort: DNSProtocol.serverPort,
                payload: query,
                nowTicks: nowTicks
            ) {
            case .sent(let frameByteCount):
                client.noteTransmitted(nowTicks: nowTicks)
                return .sent(frameByteCount: frameByteCount)
            case .arpRequestSent(let target):
                return .arpRequestSent(target: target)
            case .awaitingARP(let target, let retryAtTicks):
                return .awaitingARP(
                    target: target,
                    retryAtTicks: retryAtTicks
                )
            case .noNetworkConfiguration:
                return .networkUnavailable
            case .noRoute(let destination):
                return .noRoute(destination: destination)
            case .transmitFailed(let failure):
                return .transmitFailed(failure)
            case .transmitScratchTooSmall, .payloadTooLarge:
                return .transmitFailed(.invalidFrame)
            case .linkIdentityMismatch:
                return .transmitFailed(.deviceFault)
            }
        }
    }
}

/// One asynchronous, explicitly requested DNS transaction above the existing
/// polling IPv4 service. The resolver owns both hostname and query storage,
/// retains no RX view, and consumes only packets matching its exact endpoint.
struct PollingDNSService {
    static let minimumEphemeralPort: UInt16 = 49_152

    private(set) var client: DNSClient
    private var queryScratch = PollingDNSQueryScratch()
    private var nextSourcePort: UInt16
    private var nextTransactionIdentifier: UInt16
    private var localAddress: IPv4Address = .unspecified

    init(
        retryPolicy: DNSRetryPolicy,
        initialSourcePort: UInt16 = PollingDNSService.minimumEphemeralPort,
        initialTransactionIdentifier: UInt16 = 0x5357
    ) {
        client = DNSClient(retryPolicy: retryPolicy)
        nextSourcePort = initialSourcePort < Self.minimumEphemeralPort
            ? Self.minimumEphemeralPort : initialSourcePort
        nextTransactionIdentifier = initialTransactionIdentifier
    }

    static func runtime(counterFrequency: UInt64) -> PollingDNSService? {
        guard counterFrequency > 0,
              counterFrequency <= NetworkMonotonicTick.maximumInterval / 8
        else {
            return nil
        }
        return PollingDNSService(
            retryPolicy: DNSRetryPolicy(
                initialRetryTicks: counterFrequency / 2,
                maximumRetryTicks: counterFrequency * 2,
                queryTimeoutTicks: counterFrequency * 8,
                maximumAttempts: 4
            )
        )
    }

    var phase: DNSClientPhase { client.phase }
    var resolution: DNSResolution? { client.resolution }

    @discardableResult
    mutating func start(
        hostname: UnsafeRawBufferPointer,
        configuration: IPv4NetworkConfiguration?,
        nowTicks: UInt64
    ) -> PollingDNSStartResult {
        guard client.phase != .querying else { return .busy }
        guard let configuration else { return .noNetworkConfiguration }
        guard let serverAddress = configuration.domainNameServer else {
            return .noDomainNameServer
        }

        let sourcePort = nextSourcePort
        let transactionIdentifier = nextTransactionIdentifier
        switch client.start(
            hostname: hostname,
            serverAddress: serverAddress,
            sourcePort: sourcePort,
            transactionIdentifier: transactionIdentifier,
            nowTicks: nowTicks
        ) {
        case .started:
            localAddress = configuration.address
            nextSourcePort = sourcePort == UInt16.max
                ? Self.minimumEphemeralPort : sourcePort + 1
            nextTransactionIdentifier &+= 1
            return .started(
                sourcePort: sourcePort,
                transactionIdentifier: transactionIdentifier
            )
        case .rejected(let rejection):
            return .rejected(rejection)
        }
    }

    /// Classifies the borrowed inbound event synchronously. Unrelated UDP
    /// remains available to its normal application responder.
    mutating func receive(
        _ event: IPv4PollingStackEvent,
        configuration: IPv4NetworkConfiguration?,
        nowTicks: UInt64
    ) -> PollingDNSReceiveResult {
        guard client.phase == .querying,
              case .udpDatagram(let datagram) = event,
              datagram.sourceAddress == client.serverAddress,
              datagram.sourcePort == DNSProtocol.serverPort,
              datagram.destinationPort == client.sourcePort
        else {
            return .ignored
        }
        guard isCurrent(configuration),
              datagram.destinationAddress == localAddress
        else {
            client.stop()
            return .networkUnavailable
        }

        switch client.receive(
            datagram.payload,
            sourceAddress: datagram.sourceAddress,
            sourcePort: datagram.sourcePort,
            destinationPort: datagram.destinationPort,
            nowTicks: nowTicks
        ) {
        case .ignored:
            return .ignored
        case .resolved(let resolution):
            return .resolved(resolution)
        case .rejected(let rejection):
            return .rejected(rejection)
        case .timedOut:
            return .timedOut
        }
    }

    /// Attempts at most one query. ARP probes do not consume DNS retries;
    /// only an accepted UDP frame advances the client's exponential backoff.
    mutating func poll<Link: NetworkLink>(
        using network: inout PollingNetworkService<Link>,
        nowTicks: UInt64
    ) -> PollingDNSSendResult {
        guard client.phase == .querying else { return .idle }
        guard isCurrent(network.networkConfiguration) else {
            client.stop()
            return .networkUnavailable
        }

        switch client.actionDue(nowTicks: nowTicks) {
        case nil:
            return .idle
        case .timedOut?:
            return .timedOut
        case .sendQuery?:
            break
        }

        let result = queryScratch.send(
            client: &client,
            using: &network,
            nowTicks: nowTicks
        )
        switch result {
        case .networkUnavailable, .noRoute, .queryRejected:
            client.stop()
        case .idle, .sent, .arpRequestSent, .awaitingARP,
             .timedOut, .transmitFailed:
            break
        }
        return result
    }

    mutating func stop() {
        client.stop()
        localAddress = .unspecified
    }

    private func isCurrent(_ configuration: IPv4NetworkConfiguration?) -> Bool {
        guard let configuration else { return false }
        return configuration.address == localAddress
            && configuration.domainNameServer == client.serverAddress
    }
}
