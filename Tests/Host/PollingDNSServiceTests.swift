@main
struct PollingDNSServiceTests {
    private static let localAddress = IPv4Address(192, 0, 2, 10)
    private static let serverAddress = IPv4Address(192, 0, 2, 53)
    private static let routerAddress = IPv4Address(192, 0, 2, 1)
    private static let localMAC = MACAddress(0x02, 0, 0, 0, 0, 0x10)
    private static let serverMAC = MACAddress(0x02, 0, 0, 0, 0, 0x53)

    static func main() {
        rejectsUnavailableConfigurationAndInvalidHostnames()
        remainsIdleUntilAnExplicitMonitorRequest()
        waitsForARPWithoutConsumingDNSAttempts()
        emitsAnExactBoundedUDPQueryFromOwnedHostname()
        consumesOnlyTheMatchingDNSResponse()
        retriesAfterMalformedResponsesAndTransportFailures()
        boundsRetriesAndReportsTimeoutOnce()
        stopsWhenTheNetworkOrResolverConfigurationChanges()
        wrapsEphemeralPortsAndTransactionIdentifiersSafely()
        routesExternalResolversThroughTheConfiguredGateway()
        supportsTheExactMaximumInlineQuery()
        print("Polling DNS service: 11 groups passed")
    }

    private static func rejectsUnavailableConfigurationAndInvalidHostnames() {
        var resolver = makeResolver()
        let hostname = Array("swiftos.test".utf8)
        let unavailable = hostname.withUnsafeBytes {
            resolver.start(hostname: $0, configuration: nil, nowTicks: 1)
        }
        expect(unavailable == .noNetworkConfiguration,
               "DNS transaction started without an IPv4 lease")

        let noServer = hostname.withUnsafeBytes {
            resolver.start(
                hostname: $0,
                configuration: configuration(server: nil),
                nowTicks: 1
            )
        }
        expect(noServer == .noDomainNameServer,
               "DNS transaction started without DHCP DNS option")

        let malformed = Array("-invalid.test".utf8).withUnsafeBytes {
            resolver.start(
                hostname: $0,
                configuration: configuration(),
                nowTicks: 1
            )
        }
        expect(
            malformed == .rejected(.invalidHostname(.invalidLabelBoundary)),
            "invalid monitor hostname started a resolver transaction"
        )

        let started = hostname.withUnsafeBytes {
            resolver.start(
                hostname: $0,
                configuration: configuration(),
                nowTicks: 1
            )
        }
        expect(
            started == .started(sourcePort: 49_152, transactionIdentifier: 0x5357),
            "rejected starts consumed the deterministic DNS endpoint identity"
        )
        let concurrent = Array("other.test".utf8).withUnsafeBytes {
            resolver.start(
                hostname: $0,
                configuration: configuration(),
                nowTicks: 2
            )
        }
        expect(concurrent == .busy,
               "a concurrent DNS request replaced the active transaction")
    }

    private static func remainsIdleUntilAnExplicitMonitorRequest() {
        withService(configuration()) { network in
            var resolver = makeResolver()
            expect(resolver.poll(using: &network, nowTicks: 10) == .idle,
                   "an automatic DNS request ran without a monitor command")
            expect(network.link.transmittedFrames.isEmpty,
                   "an idle resolver unexpectedly transmitted a frame")
        }
    }

    private static func waitsForARPWithoutConsumingDNSAttempts() {
        withService(configuration()) { network in
            var resolver = makeResolver()
            start(&resolver, configuration: network.networkConfiguration)

            expect(
                resolver.poll(using: &network, nowTicks: 10)
                    == .arpRequestSent(target: serverAddress),
                "DNS did not first resolve the configured server through ARP"
            )
            expect(resolver.client.attempts == 0,
                   "an ARP probe consumed a DNS retry attempt")
            expect(network.link.transmittedFrames.count == 1,
                   "ARP discovery transmitted an unexpected frame count")

            let awaiting = resolver.poll(using: &network, nowTicks: 11)
            guard case .awaitingARP(let target, let retryAtTicks) = awaiting,
                  target == serverAddress,
                  retryAtTicks == 20
            else {
                fail("DNS ARP wait did not preserve its bounded probe deadline")
            }
            expect(resolver.client.attempts == 0,
                   "awaiting a neighbor consumed a DNS retry attempt")
            expect(network.link.transmittedFrames.count == 1,
                   "ARP wait retransmitted a probe before its deadline")

            network.link.fixture.inboundFrame = makeARPReply(
                sourceAddress: serverAddress,
                sourceMAC: serverMAC,
                destinationAddress: localAddress,
                destinationMAC: localMAC
            )
            guard case .arpNeighborLearned(serverAddress)
                    = network.poll(nowTicks: 12)
            else {
                fail("configured DNS server did not enter the ARP cache")
            }
            guard case .sent = resolver.poll(using: &network, nowTicks: 12)
            else {
                fail("DNS query did not transmit after neighbor discovery")
            }
            expect(resolver.client.attempts == 1,
                   "accepted DNS UDP frame did not consume exactly one attempt")
        }
    }

    private static func emitsAnExactBoundedUDPQueryFromOwnedHostname() {
        withLearnedServer { network in
            var resolver = makeResolver()
            var callerHostname = Array("SwIfToS.TeSt.".utf8)
            let started = callerHostname.withUnsafeBytes {
                resolver.start(
                    hostname: $0,
                    configuration: network.networkConfiguration,
                    nowTicks: 10
                )
            }
            expect(started == .started(sourcePort: 49_152,
                                        transactionIdentifier: 0x5357),
                   "DNS service selected an unexpected first endpoint")
            var index = 0
            while index < callerHostname.count {
                callerHostname[index] = 120
                index += 1
            }

            guard case .sent(let frameByteCount)
                    = resolver.poll(using: &network, nowTicks: 11),
                  let frame = network.link.transmittedFrames.last,
                  frameByteCount == frame.count
            else {
                fail("owned asynchronous DNS hostname did not transmit")
            }

            frame.withUnsafeBytes { frameBytes in
                guard case .decoded(let ethernet)
                        = EthernetIIFrameDecoder.decode(frameBytes),
                      ethernet.source == localMAC,
                      ethernet.destination == serverMAC,
                      case .decoded(let packet)
                        = IPv4Decoder.decode(ethernet.payload),
                      packet.header.source == localAddress,
                      packet.header.destination == serverAddress,
                      case .decoded(let datagram) = UDPDecoder.decode(
                          packet.payload,
                          sourceAddress: localAddress,
                          destinationAddress: serverAddress
                      ),
                      datagram.sourcePort == 49_152,
                      datagram.destinationPort == 53,
                      datagram.checksumDisposition == .verified,
                      datagram.payload.count == 30,
                      datagram.payload[0] == 0x53,
                      datagram.payload[1] == 0x57,
                      datagram.payload[2] == 0x01,
                      datagram.payload[3] == 0x00,
                      datagram.payload[12] == 7,
                      datagram.payload[13] == 83,
                      datagram.payload[14] == 119,
                      datagram.payload[26] == 0,
                      datagram.payload[27] == 1,
                      datagram.payload[28] == 0,
                      datagram.payload[29] == 1
                else {
                    fail("DNS UDP/IP envelope or exact A/IN query changed")
                }
            }
            expect(resolver.poll(using: &network, nowTicks: 12) == .idle,
                   "DNS retransmitted before its first retry deadline")
        }
    }

    private static func consumesOnlyTheMatchingDNSResponse() {
        withLearnedServer { network in
            var resolver = makeResolver()
            start(&resolver, configuration: network.networkConfiguration)
            guard case .sent = resolver.poll(using: &network, nowTicks: 10)
            else { fail("DNS query did not transmit") }
            let response = makeResponse(transactionIdentifier: 0x5357)

            response.withUnsafeBytes { payload in
                let wrongAddress = IPv4InboundUDPDatagram(
                    sourceAddress: IPv4Address(192, 0, 2, 54),
                    destinationAddress: localAddress,
                    sourcePort: 53,
                    destinationPort: 49_152,
                    payload: payload
                )
                expect(
                    resolver.receive(
                        .udpDatagram(wrongAddress),
                        configuration: network.networkConfiguration,
                        nowTicks: 11
                    ) == .ignored,
                    "foreign DNS source address consumed another UDP application"
                )

                let wrongPort = IPv4InboundUDPDatagram(
                    sourceAddress: serverAddress,
                    destinationAddress: localAddress,
                    sourcePort: 54,
                    destinationPort: 49_152,
                    payload: payload
                )
                expect(
                    resolver.receive(
                        .udpDatagram(wrongPort),
                        configuration: network.networkConfiguration,
                        nowTicks: 11
                    ) == .ignored,
                    "foreign DNS server port consumed an unrelated UDP packet"
                )

                let wrongDestination = IPv4InboundUDPDatagram(
                    sourceAddress: serverAddress,
                    destinationAddress: localAddress,
                    sourcePort: 53,
                    destinationPort: 49_153,
                    payload: payload
                )
                expect(
                    resolver.receive(
                        .udpDatagram(wrongDestination),
                        configuration: network.networkConfiguration,
                        nowTicks: 11
                    ) == .ignored,
                    "foreign local DNS destination port was consumed"
                )

                let matching = IPv4InboundUDPDatagram(
                    sourceAddress: serverAddress,
                    destinationAddress: localAddress,
                    sourcePort: 53,
                    destinationPort: 49_152,
                    payload: payload
                )
                let expected = DNSResolution(
                    address: IPv4Address(203, 0, 113, 9),
                    timeToLiveSeconds: 60,
                    canonicalNameDepth: 0
                )
                expect(
                    resolver.receive(
                        .udpDatagram(matching),
                        configuration: network.networkConfiguration,
                        nowTicks: 12
                    ) == .resolved(expected),
                    "exact configured DNS response did not resolve"
                )
                expect(resolver.resolution == expected && resolver.phase == .resolved,
                       "resolved asynchronous DNS state was not retained")
                expect(
                    resolver.receive(
                        .udpDatagram(matching),
                        configuration: network.networkConfiguration,
                        nowTicks: 13
                    ) == .ignored,
                    "completed DNS transaction consumed a replayed response"
                )
            }
        }
    }

    private static func retriesAfterMalformedResponsesAndTransportFailures() {
        withLearnedServer { network in
            var resolver = makeResolver()
            start(&resolver, configuration: network.networkConfiguration)
            network.link.fixture.nextTransmitResult = .timedOut
            expect(
                resolver.poll(using: &network, nowTicks: 10)
                    == .transmitFailed(.timedOut),
                "DNS link transmission failure was not propagated"
            )
            expect(resolver.client.attempts == 0,
                   "failed UDP transmission consumed a DNS retry")
            guard case .sent = resolver.poll(using: &network, nowTicks: 10)
            else {
                fail("DNS query was not immediately retryable after link failure")
            }

            var malformed = makeResponse(transactionIdentifier: 0x5357)
            malformed[1] ^= 1
            malformed.withUnsafeBytes { payload in
                let datagram = IPv4InboundUDPDatagram(
                    sourceAddress: serverAddress,
                    destinationAddress: localAddress,
                    sourcePort: 53,
                    destinationPort: 49_152,
                    payload: payload
                )
                expect(
                    resolver.receive(
                        .udpDatagram(datagram),
                        configuration: network.networkConfiguration,
                        nowTicks: 11
                    ) == .rejected(.transactionMismatch(0x5356)),
                    "matching-source malformed DNS response was not rejected"
                )
            }
            expect(resolver.phase == .querying,
                   "rejected spoofed DNS payload ended the live transaction")
            guard case .sent = resolver.poll(using: &network, nowTicks: 15)
            else { fail("DNS did not retransmit after a malformed reply") }
            expect(resolver.client.attempts == 2,
                   "successful retransmission accounting changed")
        }
    }

    private static func boundsRetriesAndReportsTimeoutOnce() {
        withLearnedServer { network in
            var resolver = PollingDNSService(
                retryPolicy: DNSRetryPolicy(
                    initialRetryTicks: 3,
                    maximumRetryTicks: 6,
                    queryTimeoutTicks: 20,
                    maximumAttempts: 2
                )
            )
            start(&resolver,
                  configuration: network.networkConfiguration,
                  nowTicks: 10)
            guard case .sent = resolver.poll(using: &network, nowTicks: 10),
                  resolver.poll(using: &network, nowTicks: 12) == .idle,
                  case .sent = resolver.poll(using: &network, nowTicks: 13),
                  resolver.poll(using: &network, nowTicks: 18) == .idle
            else {
                fail("DNS exponential retry windows changed")
            }
            expect(resolver.poll(using: &network, nowTicks: 19) == .timedOut,
                   "bounded DNS retries did not produce terminal timeout")
            expect(resolver.poll(using: &network, nowTicks: 20) == .idle,
                   "terminal DNS timeout was emitted repeatedly")
        }
    }

    private static func stopsWhenTheNetworkOrResolverConfigurationChanges() {
        withLearnedServer { network in
            var resolver = makeResolver()
            start(&resolver, configuration: network.networkConfiguration)
            network.configureStatically(configuration(server: nil))
            expect(
                resolver.poll(using: &network, nowTicks: 10)
                    == .networkUnavailable,
                "DNS request survived removal of its configured resolver"
            )
            expect(resolver.phase == .idle,
                   "DNS transaction retained authority after resolver removal")
        }

        withLearnedServer { network in
            var resolver = makeResolver()
            start(&resolver, configuration: network.networkConfiguration)
            let response = makeResponse(transactionIdentifier: 0x5357)
            response.withUnsafeBytes { payload in
                let wrongLocalAddress = IPv4InboundUDPDatagram(
                    sourceAddress: serverAddress,
                    destinationAddress: IPv4Address(192, 0, 2, 11),
                    sourcePort: 53,
                    destinationPort: 49_152,
                    payload: payload
                )
                expect(
                    resolver.receive(
                        .udpDatagram(wrongLocalAddress),
                        configuration: network.networkConfiguration,
                        nowTicks: 11
                    ) == .networkUnavailable,
                    "DNS response for a different leased address was accepted"
                )
            }
            expect(resolver.phase == .idle,
                   "DNS transaction survived a destination-address change")
        }
    }

    private static func wrapsEphemeralPortsAndTransactionIdentifiersSafely() {
        var resolver = PollingDNSService(
            retryPolicy: DNSRetryPolicy(
                initialRetryTicks: 1,
                maximumRetryTicks: 2,
                queryTimeoutTicks: 5,
                maximumAttempts: 1
            ),
            initialSourcePort: UInt16.max,
            initialTransactionIdentifier: UInt16.max
        )
        let hostname = Array("swiftos.test".utf8)
        let first = hostname.withUnsafeBytes {
            resolver.start(
                hostname: $0,
                configuration: configuration(),
                nowTicks: 1
            )
        }
        expect(first == .started(sourcePort: UInt16.max,
                                 transactionIdentifier: UInt16.max),
               "maximum ephemeral DNS identity was not used")
        resolver.stop()
        let second = hostname.withUnsafeBytes {
            resolver.start(
                hostname: $0,
                configuration: configuration(),
                nowTicks: 2
            )
        }
        expect(second == .started(sourcePort: 49_152,
                                  transactionIdentifier: 0),
               "DNS source port or transaction identifier did not wrap safely")
    }

    private static func routesExternalResolversThroughTheConfiguredGateway() {
        let externalDNS = IPv4Address(203, 0, 113, 53)
        let routedConfiguration = configuration(
            server: externalDNS,
            router: routerAddress
        )
        withService(routedConfiguration) { network in
            var resolver = makeResolver()
            start(&resolver, configuration: network.networkConfiguration)
            expect(
                resolver.poll(using: &network, nowTicks: 10)
                    == .arpRequestSent(target: routerAddress),
                "off-link DNS server was ARP-probed instead of its gateway"
            )
            expect(resolver.client.attempts == 0,
                   "gateway discovery consumed a DNS retry")
        }

        let unreachable = configuration(server: externalDNS, router: nil)
        withService(unreachable) { network in
            var resolver = makeResolver()
            start(&resolver, configuration: network.networkConfiguration)
            expect(
                resolver.poll(using: &network, nowTicks: 10)
                    == .noRoute(destination: externalDNS),
                "DNS off-link route failure was not reported"
            )
            expect(resolver.phase == .idle,
                   "DNS retained a transaction with no reachable resolver")
        }
    }

    private static func supportsTheExactMaximumInlineQuery() {
        withLearnedServer { network in
            var resolver = makeResolver()
            let label = String(repeating: "a", count: 63)
            let hostname = label + "." + label + "." + label
                + "." + String(repeating: "z", count: 61)
            let started = Array(hostname.utf8).withUnsafeBytes {
                resolver.start(
                    hostname: $0,
                    configuration: network.networkConfiguration,
                    nowTicks: 10
                )
            }
            guard case .started = started,
                  case .sent = resolver.poll(using: &network, nowTicks: 10),
                  let frame = network.link.transmittedFrames.last
            else {
                fail("maximum 255-byte wire hostname exceeded inline DNS scratch")
            }
            frame.withUnsafeBytes { bytes in
                guard case .decoded(let ethernet)
                        = EthernetIIFrameDecoder.decode(bytes),
                      case .decoded(let packet)
                        = IPv4Decoder.decode(ethernet.payload),
                      case .decoded(let datagram) = UDPDecoder.decode(
                          packet.payload,
                          sourceAddress: localAddress,
                          destinationAddress: serverAddress
                      ),
                      datagram.payload.count == 271
                else {
                    fail("maximum DNS query changed its exact 271-byte payload")
                }
            }
        }
    }

    private static func makeResolver() -> PollingDNSService {
        PollingDNSService(
            retryPolicy: DNSRetryPolicy(
                initialRetryTicks: 5,
                maximumRetryTicks: 20,
                queryTimeoutTicks: 40,
                maximumAttempts: 3
            )
        )
    }

    private static func start(
        _ resolver: inout PollingDNSService,
        configuration: IPv4NetworkConfiguration?,
        nowTicks: UInt64 = 10
    ) {
        let result = Array("swiftos.test".utf8).withUnsafeBytes {
            resolver.start(
                hostname: $0,
                configuration: configuration,
                nowTicks: nowTicks
            )
        }
        guard case .started = result else {
            fail("DNS test transaction could not start")
        }
    }

    private static func configuration(
        server: IPv4Address? = PollingDNSServiceTests.serverAddress,
        router: IPv4Address? = nil
    ) -> IPv4NetworkConfiguration {
        IPv4NetworkConfiguration(
            address: localAddress,
            subnetMask: IPv4Address(255, 255, 255, 0),
            defaultRouter: router,
            domainNameServer: server
        )
    }

    private static func withLearnedServer(
        _ body: (inout PollingNetworkService<TestLink>) -> Void
    ) {
        withService(configuration()) { network in
            network.link.fixture.inboundFrame = makeARPRequest(
                sourceAddress: serverAddress,
                sourceMAC: serverMAC,
                targetAddress: localAddress
            )
            guard case .arpReplySent(serverAddress)
                    = network.poll(nowTicks: 1)
            else {
                fail("DNS server ARP fixture did not learn its neighbor")
            }
            network.link.fixture.transmittedFrames.removeAll()
            body(&network)
        }
    }

    private static func withService(
        _ configuration: IPv4NetworkConfiguration,
        _ body: (inout PollingNetworkService<TestLink>) -> Void
    ) {
        var receive = [UInt8](repeating: 0, count: 2_048)
        var transmit = [UInt8](repeating: 0, count: 2_048)
        receive.withUnsafeMutableBytes { receiveBytes in
            transmit.withUnsafeMutableBytes { transmitBytes in
                guard let receiveBase = receiveBytes.baseAddress,
                      let transmitBase = transmitBytes.baseAddress,
                      var network = PollingNetworkService(
                          link: TestLink(),
                          receiveScratchAddress: UInt64(
                              UInt(bitPattern: receiveBase)
                          ),
                          transmitScratchAddress: UInt64(
                              UInt(bitPattern: transmitBase)
                          ),
                          scratchByteCount: 2_048,
                          dhcpTransactionIdentifier: 1,
                          timing: IPv4PollingStackTiming(
                              arpEntryLifetimeTicks: 1_000,
                              arpProbeIntervalTicks: 10,
                              dhcpRetryPolicy: DHCPv4RetryPolicy(
                                  initialRetryTicks: 10,
                                  maximumRetryTicks: 40
                              ),
                              counterFrequency: 100
                          ),
                          startAtTicks: 0
                      )
                else {
                    fail("DNS test polling network could not be constructed")
                }
                network.configureStatically(configuration)
                body(&network)
            }
        }
    }

    private static func makeARPRequest(
        sourceAddress: IPv4Address,
        sourceMAC: MACAddress,
        targetAddress: IPv4Address
    ) -> [UInt8] {
        makeARPFrame(
            operation: .request,
            sourceAddress: sourceAddress,
            sourceMAC: sourceMAC,
            targetAddress: targetAddress,
            targetMAC: .zero,
            ethernetDestination: .broadcast
        )
    }

    private static func makeARPReply(
        sourceAddress: IPv4Address,
        sourceMAC: MACAddress,
        destinationAddress: IPv4Address,
        destinationMAC: MACAddress
    ) -> [UInt8] {
        makeARPFrame(
            operation: .reply,
            sourceAddress: sourceAddress,
            sourceMAC: sourceMAC,
            targetAddress: destinationAddress,
            targetMAC: destinationMAC,
            ethernetDestination: destinationMAC
        )
    }

    private static func makeARPFrame(
        operation: ARPOperation,
        sourceAddress: IPv4Address,
        sourceMAC: MACAddress,
        targetAddress: IPv4Address,
        targetMAC: MACAddress,
        ethernetDestination: MACAddress
    ) -> [UInt8] {
        let packet = ARPEthernetIPv4Packet(
            operation: operation,
            senderHardwareAddress: sourceMAC,
            senderProtocolAddress: sourceAddress,
            targetHardwareAddress: targetMAC,
            targetProtocolAddress: targetAddress
        )
        var arp = [UInt8](repeating: 0, count: 28)
        arp.withUnsafeMutableBytes { output in
            guard case .encoded = ARPEthernetIPv4Encoder.encode(
                packet,
                into: output
            ) else {
                fail("DNS ARP fixture could not encode its payload")
            }
        }
        var frame = [UInt8](repeating: 0, count: 60)
        frame.withUnsafeMutableBytes { output in
            arp.withUnsafeBytes { payload in
                guard case .encoded = EthernetIIFrameEncoder.encode(
                    destination: ethernetDestination,
                    source: sourceMAC,
                    etherType: .arp,
                    payload: payload,
                    into: output
                ) else {
                    fail("DNS ARP fixture could not encode its frame")
                }
            }
        }
        return frame
    }

    private static func makeResponse(transactionIdentifier: UInt16) -> [UInt8] {
        let hostname = Array("swiftos.test".utf8)
        var query = [UInt8](repeating: 0, count: 30)
        let encoded = query.withUnsafeMutableBytes { output in
            hostname.withUnsafeBytes {
                DNSQueryEncoder.encode(
                    hostname: $0,
                    transactionIdentifier: transactionIdentifier,
                    into: output
                )
            }
        }
        guard encoded == .encoded(byteCount: 30) else {
            fail("DNS response fixture could not encode its question")
        }
        query[2] = 0x81
        query[3] = 0x80
        query[7] = 1
        query.append(contentsOf: [
            0xc0, 0x0c,
            0, 1,
            0, 1,
            0, 0, 0, 60,
            0, 4,
            203, 0, 113, 9,
        ])
        return query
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

    private final class TestLinkFixture {
        var inboundFrame: [UInt8]?
        var transmittedFrames: [[UInt8]] = []
        var nextTransmitResult: NetworkLinkTransmitResult?
    }

    private struct TestLink: NetworkLink {
        var macAddress = PollingDNSServiceTests.localMAC
        var mtu: UInt16 = 1_500
        var linkState: NetworkLinkState = .up
        let fixture = TestLinkFixture()

        var transmittedFrames: [[UInt8]] {
            fixture.transmittedFrames
        }

        mutating func pollReceive(
            into output: UnsafeMutableRawBufferPointer
        ) -> NetworkLinkReceiveResult {
            guard let frame = fixture.inboundFrame else { return .noPacket }
            fixture.inboundFrame = nil
            guard output.count >= frame.count else {
                return .outputTooSmall(requiredByteCount: frame.count)
            }
            let copied = frame.withUnsafeBytes {
                NetworkWire.copy($0, into: output, at: 0)
            }
            guard copied else { return .deviceFault }
            return .received(byteCount: frame.count)
        }

        mutating func transmit(
            _ frame: UnsafeRawBufferPointer
        ) -> NetworkLinkTransmitResult {
            if let nextTransmitResult = fixture.nextTransmitResult {
                fixture.nextTransmitResult = nil
                return nextTransmitResult
            }
            fixture.transmittedFrames.append(Array(frame))
            return .sent
        }
    }
}
