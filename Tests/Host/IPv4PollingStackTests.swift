@main
struct IPv4PollingStackTests {
    private static let localMAC = MACAddress(0x02, 0, 0, 0, 0, 0x10)
    private static let peerMAC = MACAddress(0x02, 0, 0, 0, 0, 0x20)
    private static let routerMAC = MACAddress(0x02, 0, 0, 0, 0, 0x01)
    private static let timing = IPv4PollingStackTiming(
        arpEntryLifetimeTicks: 1_000,
        arpProbeIntervalTicks: 20,
        dhcpRetryPolicy: DHCPv4RetryPolicy(
            initialRetryTicks: 10,
            maximumRetryTicks: 40
        )
    )

    static func main() {
        drivesDHCPDiscoverOfferRequestAndAck()
        validatesDHCPRetryDeadlinesAndOptions()
        resolvesARPAndComposesUDPFrames()
        answersARPRequestsAndBoundsTheCache()
        preservesDeadlinesAndNeighborAgeAcrossCounterWrap()
        rejectsMalformedDHCPLeaseParameters()
        drivesDHCPRenewalRebindingAndExpiry()
        drivesDHCPMaintenancePacketsAndRevokesExpiredAddresses()
        preservesDHCPLeaseDeadlinesAcrossCounterWrap()
        rejectsSpoofedDHCPEnvelopesAndAcceptsRelays()
        rejectsForeignDHCPServersAndUnsolicitedARP()
        rejectsInvalidARPClaimsAndReplyEnvelopes()
        rejectsSpoofedIPv4LayerTwoAndSourceEnvelopes()
        routesPointToPointAndHostPrefixesWithoutBroadcast()
        rejectsBroadcastICMPEchoAmplification()
        answersICMPEchoRequests()
        sendsICMPEchoRequestsThroughTheRouter()
        deliversInboundUDPAndRejectsInvalidBounds()
        deliversInboundTCPAndRejectsInvalidEnvelopes()
        resolvesTCPARPAndCommitsOnlyAcceptedFrames()
        drivesBoundedOnLinkTCPEchoAndGracefulClose()
        print("IPv4 polling stack: 21 groups passed")
    }

    private static func drivesDHCPDiscoverOfferRequestAndAck() {
        let transaction: UInt32 = 0x1234_5678
        var stack = IPv4PollingStack(
            hardwareAddress: localMAC,
            dhcpTransactionIdentifier: transaction,
            timing: timing,
            startAtTicks: 100
        )
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)

        expectIdle(
            poll(
                &stack,
                link: &link,
                nowTicks: 99,
                receive: &receive,
                transmit: &transmit
            ),
            "DHCP fired before its initial deadline"
        )
        let discoverEvent = poll(
            &stack,
            link: &link,
            nowTicks: 100,
            receive: &receive,
            transmit: &transmit
        )
        guard case .dhcpDiscoverSent = discoverEvent else {
            fail("initial poll did not send DHCPDISCOVER")
        }
        expectDHCPFrame(
            link.transmittedFrame,
            messageType: .discover,
            transactionIdentifier: transaction,
            requestedAddress: nil,
            serverIdentifier: nil
        )
        expect(
            stack.dhcpClient.nextRetryDeadlineTicks == 110,
            "discover retry deadline was not armed"
        )

        let offeredAddress = IPv4Address(192, 168, 50, 22)
        let serverAddress = IPv4Address(192, 168, 50, 1)
        let offerPayload = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: serverAddress,
            subnetMask: IPv4Address(255, 255, 255, 0),
            router: serverAddress,
            domainNameServer: IPv4Address(1, 1, 1, 1),
            leaseDurationSeconds: 3_600
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: serverAddress,
            destinationAddress: .limitedBroadcast,
            sourcePort: 67,
            destinationPort: 68,
            payload: offerPayload
        )
        let offerEvent = poll(
            &stack,
            link: &link,
            nowTicks: 105,
            receive: &receive,
            transmit: &transmit
        )
        guard case .dhcpRequestSent = offerEvent else {
            fail("DHCPOFFER did not trigger DHCPREQUEST")
        }
        expect(stack.dhcpClient.phase == .requesting, "DHCP phase after offer")
        expectDHCPFrame(
            link.transmittedFrame,
            messageType: .request,
            transactionIdentifier: transaction,
            requestedAddress: offeredAddress,
            serverIdentifier: serverAddress
        )

        let acknowledgementPayload = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: serverAddress,
            subnetMask: IPv4Address(255, 255, 255, 0),
            router: serverAddress,
            domainNameServer: IPv4Address(1, 1, 1, 1),
            leaseDurationSeconds: 7_200
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: serverAddress,
            destinationAddress: offeredAddress,
            sourcePort: 67,
            destinationPort: 68,
            payload: acknowledgementPayload
        )
        let acknowledgementEvent = poll(
            &stack,
            link: &link,
            nowTicks: 106,
            receive: &receive,
            transmit: &transmit
        )
        guard case .dhcpConfigured(let lease) = acknowledgementEvent else {
            fail("DHCPACK did not bind the interface")
        }
        expect(lease.address == offeredAddress, "bound address changed")
        expect(lease.leaseDurationSeconds == 7_200, "ACK lease was not used")
        expect(stack.dhcpClient.phase == .bound, "DHCP phase after ACK")
        expect(
            stack.networkConfiguration == IPv4NetworkConfiguration(
                address: offeredAddress,
                subnetMask: IPv4Address(255, 255, 255, 0),
                defaultRouter: serverAddress,
                domainNameServer: IPv4Address(1, 1, 1, 1)
            ),
            "lease did not become the active network configuration"
        )
    }

    private static func validatesDHCPRetryDeadlinesAndOptions() {
        var client = DHCPv4Client(
            hardwareAddress: localMAC,
            transactionIdentifier: 7,
            retryPolicy: DHCPv4RetryPolicy(
                initialRetryTicks: 10,
                maximumRetryTicks: 40
            )
        )
        client.start(nowTicks: 1_000)
        expect(client.actionDue(nowTicks: 999) == nil, "early DHCP action")
        expect(
            client.actionDue(nowTicks: 1_000) == .sendDiscover,
            "discover was not due"
        )
        client.noteTransmitted(action: .sendDiscover, nowTicks: 1_000)
        expect(client.nextRetryDeadlineTicks == 1_010, "first retry")
        client.noteTransmitted(action: .sendDiscover, nowTicks: 1_010)
        expect(client.nextRetryDeadlineTicks == 1_030, "second retry")
        client.noteTransmitted(action: .sendDiscover, nowTicks: 1_030)
        expect(client.nextRetryDeadlineTicks == 1_070, "capped retry")
        client.noteTransmitted(action: .sendDiscover, nowTicks: 1_070)
        expect(client.nextRetryDeadlineTicks == 1_110, "retry cap changed")

        var encoded = [UInt8](repeating: 0xaa, count: 300)
        let encodedResult = encoded.withUnsafeMutableBytes {
            client.encode(action: .sendDiscover, into: $0)
        }
        expect(
            encodedResult == .encoded(byteCount: 300),
            "standalone discover encoding failed"
        )
        expect(encoded[0] == 1 && encoded[1] == 1 && encoded[2] == 6,
               "BOOTP hardware header")
        expect(encoded[10] == 0x80 && encoded[11] == 0,
               "DHCP broadcast flag")
        expect(
            readOption(53, from: encoded)?.first ==
                DHCPv4MessageType.discover.rawValue,
            "discover message type option"
        )
        expect(readOption(61, from: encoded)?.count == 7,
               "client identifier option")
        expect(readOption(55, from: encoded)?.count == 7,
               "parameter request list")

        var malformedReply = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: 7,
            clientHardwareAddress: localMAC,
            offeredAddress: IPv4Address(10, 0, 0, 9),
            serverIdentifier: IPv4Address(10, 0, 0, 1)
        )
        malformedReply.removeLast(malformedReply.count - 242)
        malformedReply[240] = 53
        malformedReply[241] = 8
        let malformedResult = malformedReply.withUnsafeBytes {
            client.receive($0, nowTicks: 2_000)
        }
        expect(
            malformedResult == .rejected(.malformedOptions),
            "truncated DHCP option was accepted"
        )

        let wrongTransaction = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: 8,
            clientHardwareAddress: localMAC,
            offeredAddress: IPv4Address(10, 0, 0, 9),
            serverIdentifier: IPv4Address(10, 0, 0, 1)
        )
        let wrongTransactionResult = wrongTransaction.withUnsafeBytes {
            client.receive($0, nowTicks: 2_000)
        }
        expect(
            wrongTransactionResult == .rejected(.transactionMismatch(8)),
            "foreign DHCP transaction was accepted"
        )
    }

    private static func resolvesARPAndComposesUDPFrames() {
        let localAddress = IPv4Address(10, 0, 0, 10)
        let peerAddress = IPv4Address(10, 0, 0, 20)
        var stack = staticallyConfiguredStack(
            address: localAddress,
            router: IPv4Address(10, 0, 0, 1)
        )
        var link = FakeNetworkLink(macAddress: localMAC)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        let payload: [UInt8] = [0xde, 0xad, 0xbe, 0xef]

        let firstResult = sendUDP(
            &stack,
            link: &link,
            destinationAddress: peerAddress,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: payload,
            nowTicks: 50,
            transmit: &transmit
        )
        expect(
            firstResult == .arpRequestSent(target: peerAddress),
            "unresolved peer did not trigger ARP"
        )
        expectARPFrame(
            link.transmittedFrame,
            operation: .request,
            senderHardwareAddress: localMAC,
            senderProtocolAddress: localAddress,
            targetHardwareAddress: .zero,
            targetProtocolAddress: peerAddress,
            ethernetDestination: .broadcast
        )

        let throttled = sendUDP(
            &stack,
            link: &link,
            destinationAddress: peerAddress,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: payload,
            nowTicks: 60,
            transmit: &transmit
        )
        expect(
            throttled == .awaitingARP(target: peerAddress, retryAtTicks: 70),
            "ARP retry was not throttled"
        )

        link.inboundFrame = makeARPFrame(
            operation: .reply,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: peerAddress,
            targetHardwareAddress: localMAC,
            targetProtocolAddress: localAddress,
            ethernetDestination: localMAC
        )
        var receive = [UInt8](repeating: 0, count: 1_514)
        let learnedEvent = poll(
            &stack,
            link: &link,
            nowTicks: 61,
            receive: &receive,
            transmit: &transmit
        )
        guard case .arpNeighborLearned(let learnedAddress) = learnedEvent,
              learnedAddress == peerAddress
        else {
            fail("ARP reply did not populate the neighbor cache")
        }

        let sentResult = sendUDP(
            &stack,
            link: &link,
            destinationAddress: peerAddress,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: payload,
            nowTicks: 62,
            transmit: &transmit
        )
        guard case .sent = sentResult else {
            fail("resolved UDP datagram was not transmitted")
        }
        expectUDPFrame(
            link.transmittedFrame,
            sourceHardwareAddress: localMAC,
            destinationHardwareAddress: peerMAC,
            sourceAddress: localAddress,
            destinationAddress: peerAddress,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: payload
        )

        let internetAddress = IPv4Address(1, 1, 1, 1)
        let routedResult = sendUDP(
            &stack,
            link: &link,
            destinationAddress: internetAddress,
            sourcePort: 4_000,
            destinationPort: 53,
            payload: payload,
            nowTicks: 63,
            transmit: &transmit
        )
        expect(
            routedResult == .arpRequestSent(target: IPv4Address(10, 0, 0, 1)),
            "off-subnet traffic did not resolve the router"
        )
    }

    private static func answersARPRequestsAndBoundsTheCache() {
        let localAddress = IPv4Address(10, 1, 0, 10)
        let peerAddress = IPv4Address(10, 1, 0, 20)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        link.inboundFrame = makeARPFrame(
            operation: .request,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: peerAddress,
            targetHardwareAddress: .zero,
            targetProtocolAddress: localAddress,
            ethernetDestination: .broadcast
        )
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        let event = poll(
            &stack,
            link: &link,
            nowTicks: 10,
            receive: &receive,
            transmit: &transmit
        )
        guard case .arpReplySent(let destination) = event,
              destination == peerAddress
        else {
            fail("ARP request did not receive a reply")
        }
        expectARPFrame(
            link.transmittedFrame,
            operation: .reply,
            senderHardwareAddress: localMAC,
            senderProtocolAddress: localAddress,
            targetHardwareAddress: peerMAC,
            targetProtocolAddress: peerAddress,
            ethernetDestination: peerMAC
        )

        var cache = BoundedARPNeighborCache()
        var index = 0
        while index < BoundedARPNeighborCache.capacity {
            cache.insert(
                protocolAddress: IPv4Address(10, 2, 0, UInt8(index + 1)),
                hardwareAddress: MACAddress(
                    0x02,
                    0,
                    0,
                    0,
                    1,
                    UInt8(index + 1)
                ),
                nowTicks: UInt64(index)
            )
            index += 1
        }
        expect(cache.count == 8, "ARP cache did not fill all bounded slots")
        let evictedAddress = IPv4Address(10, 2, 0, 1)
        cache.insert(
            protocolAddress: IPv4Address(10, 2, 0, 99),
            hardwareAddress: MACAddress(0x02, 0, 0, 0, 1, 99),
            nowTicks: 99
        )
        expect(cache.count == 8, "ARP cache exceeded its capacity")
        expect(
            cache.hardwareAddress(
                for: evictedAddress,
                nowTicks: 100,
                lifetimeTicks: 1_000
            ) == nil,
            "ARP cache did not evict its oldest entry"
        )
        let expiringAddress = IPv4Address(10, 2, 0, 2)
        expect(
            cache.hardwareAddress(
                for: expiringAddress,
                nowTicks: 1_001,
                lifetimeTicks: 1_000
            ) == nil,
            "stale ARP entry did not expire"
        )
    }

    private static func preservesDeadlinesAndNeighborAgeAcrossCounterWrap() {
        let startedAt = UInt64.max - 4
        var client = DHCPv4Client(
            hardwareAddress: localMAC,
            transactionIdentifier: 19,
            retryPolicy: timing.dhcpRetryPolicy
        )
        client.start(nowTicks: startedAt)
        expect(
            client.actionDue(nowTicks: startedAt &- 1) == nil,
            "DHCP fired before its initial wrapping deadline"
        )
        expect(
            client.actionDue(nowTicks: startedAt) == .sendDiscover,
            "DHCP did not start near counter rollover"
        )
        client.noteTransmitted(action: .sendDiscover, nowTicks: startedAt)
        expect(client.nextRetryDeadlineTicks == 5, "DHCP deadline did not wrap")
        expect(
            client.actionDue(nowTicks: UInt64.max) == nil,
            "DHCP fired before counter rollover"
        )
        expect(
            client.actionDue(nowTicks: 4) == nil,
            "DHCP fired before its post-rollover deadline"
        )
        expect(
            client.actionDue(nowTicks: 5) == .sendDiscover,
            "DHCP stalled after counter rollover"
        )

        let expiringAddress = IPv4Address(10, 2, 0, 42)
        var expiring = BoundedARPNeighborCache()
        expiring.insert(
            protocolAddress: expiringAddress,
            hardwareAddress: peerMAC,
            nowTicks: UInt64.max - 5
        )
        expect(
            expiring.hardwareAddress(
                for: expiringAddress,
                nowTicks: 3,
                lifetimeTicks: 10
            ) == peerMAC,
            "ARP entry expired before its wrapping lifetime"
        )
        expect(
            expiring.hardwareAddress(
                for: expiringAddress,
                nowTicks: 4,
                lifetimeTicks: 10
            ) == nil,
            "ARP entry never expired after counter rollover"
        )

        var cache = BoundedARPNeighborCache()
        var index = 0
        while index < BoundedARPNeighborCache.capacity {
            cache.insert(
                protocolAddress: IPv4Address(10, 3, 0, UInt8(index + 1)),
                hardwareAddress: MACAddress(0x02, 0, 0, 0, 2, UInt8(index + 1)),
                nowTicks: (UInt64.max - 3) &+ UInt64(index)
            )
            index += 1
        }
        cache.insert(
            protocolAddress: IPv4Address(10, 3, 0, 99),
            hardwareAddress: MACAddress(0x02, 0, 0, 0, 2, 99),
            nowTicks: 4
        )
        expect(
            cache.hardwareAddress(
                for: IPv4Address(10, 3, 0, 1),
                nowTicks: 4,
                lifetimeTicks: 1_000
            ) == nil,
            "ARP eviction selected the numerically lowest wrapped tick"
        )
        expect(
            cache.hardwareAddress(
                for: IPv4Address(10, 3, 0, 5),
                nowTicks: 4,
                lifetimeTicks: 1_000
            ) != nil,
            "ARP eviction discarded a newer post-rollover entry"
        )

        let peerAddress = IPv4Address(10, 4, 0, 20)
        var stack = staticallyConfiguredStack(address: IPv4Address(10, 4, 0, 10))
        var link = FakeNetworkLink(macAddress: localMAC)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        let initialProbe = sendUDP(
            &stack,
            link: &link,
            destinationAddress: peerAddress,
            sourcePort: 1,
            destinationPort: 2,
            payload: [1],
            nowTicks: startedAt,
            transmit: &transmit
        )
        expect(initialProbe == .arpRequestSent(target: peerAddress),
               "ARP probe did not start near counter rollover")
        expect(
            sendUDP(
                &stack,
                link: &link,
                destinationAddress: peerAddress,
                sourcePort: 1,
                destinationPort: 2,
                payload: [1],
                nowTicks: 14,
                transmit: &transmit
            ) == .awaitingARP(target: peerAddress, retryAtTicks: 15),
            "ARP probe deadline was not preserved across counter rollover"
        )
        expect(
            sendUDP(
                &stack,
                link: &link,
                destinationAddress: peerAddress,
                sourcePort: 1,
                destinationPort: 2,
                payload: [1],
                nowTicks: 15,
                transmit: &transmit
            ) == .arpRequestSent(target: peerAddress),
            "ARP probe stalled after its wrapping deadline"
        )
    }

    private static func rejectsMalformedDHCPLeaseParameters() {
        let transaction: UInt32 = 0x1ea5_e001
        let server = IPv4Address(10, 12, 0, 1)
        let ordinaryAddress = IPv4Address(10, 12, 0, 22)
        let ordinaryMask = IPv4Address(255, 255, 255, 0)
        var client = DHCPv4Client(
            hardwareAddress: localMAC,
            transactionIdentifier: transaction,
            retryPolicy: timing.dhcpRetryPolicy
        )
        client.start(nowTicks: 0)

        let noncontiguousMaskOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: ordinaryAddress,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 0, 255, 0)
        )
        let noncontiguousMaskResult = noncontiguousMaskOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 1)
        }
        guard case .rejected(.invalidSubnetMask) = noncontiguousMaskResult else {
            fail("DHCP offer accepted a noncontiguous subnet mask")
        }
        expect(client.phase == .selecting,
               "invalid DHCP mask changed the discovery phase")

        let zeroMaskOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: ordinaryAddress,
            serverIdentifier: server,
            subnetMask: .unspecified
        )
        let zeroMaskResult = zeroMaskOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 2)
        }
        guard case .rejected(.invalidSubnetMask) = zeroMaskResult else {
            fail("DHCP offer accepted an unspecified subnet mask")
        }

        let subnetNetworkOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: IPv4Address(10, 12, 0, 0),
            serverIdentifier: server,
            subnetMask: ordinaryMask
        )
        let subnetNetworkResult = subnetNetworkOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 3)
        }
        expect(subnetNetworkResult == .rejected(.invalidOfferedAddress),
               "DHCP offer assigned the subnet network address")

        let subnetBroadcastOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: IPv4Address(10, 12, 0, 255),
            serverIdentifier: server,
            subnetMask: ordinaryMask
        )
        let subnetBroadcastResult = subnetBroadcastOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 4)
        }
        expect(subnetBroadcastResult == .rejected(.invalidOfferedAddress),
               "DHCP offer assigned the subnet broadcast address")

        let zeroLeaseOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: ordinaryAddress,
            serverIdentifier: server,
            subnetMask: ordinaryMask,
            leaseDurationSeconds: 0
        )
        let zeroLeaseResult = zeroLeaseOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 5)
        }
        guard case .rejected(.invalidLeaseDuration) = zeroLeaseResult else {
            fail("DHCP offer accepted an immediately expired zero-second lease")
        }

        let offLinkRouterOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: ordinaryAddress,
            serverIdentifier: server,
            subnetMask: ordinaryMask,
            router: IPv4Address(203, 0, 113, 1)
        )
        let offLinkRouterResult = offLinkRouterOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 6)
        }
        guard case .rejected(.invalidRouter) = offLinkRouterResult else {
            fail("DHCP offer accepted an off-link default router")
        }

        let pointToPointAddress = IPv4Address(10, 12, 0, 0)
        let pointToPointOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: pointToPointAddress,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 255, 254),
            router: server,
            leaseDurationSeconds: 60
        )
        let pointToPointResult = pointToPointOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 7)
        }
        guard case .offered = pointToPointResult else {
            fail("DHCP rejected a valid /31 endpoint and on-link router")
        }

        let invalidAcknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: pointToPointAddress,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 0, 255)
        )
        let invalidAcknowledgementResult = invalidAcknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 8)
        }
        guard case .rejected(.invalidSubnetMask) = invalidAcknowledgementResult
        else {
            fail("DHCP ACK replaced the selected offer with an invalid mask")
        }
        expect(client.phase == .requesting,
               "malformed DHCP ACK changed the requesting phase")

        let expiredAcknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: pointToPointAddress,
            serverIdentifier: server,
            leaseDurationSeconds: 0
        )
        let expiredAcknowledgementResult = expiredAcknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 9)
        }
        guard case .rejected(.invalidLeaseDuration) = expiredAcknowledgementResult
        else {
            fail("DHCP ACK replaced a valid offer with a zero-second lease")
        }
        expect(client.phase == .requesting,
               "zero-duration DHCP ACK bound the interface")

        let validAcknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: pointToPointAddress,
            serverIdentifier: server,
            leaseDurationSeconds: 120
        )
        let validAcknowledgementResult = validAcknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 10)
        }
        guard case .bound(let lease) = validAcknowledgementResult,
              lease.address == pointToPointAddress,
              lease.leaseDurationSeconds == 120
        else {
            fail("valid /31 DHCP acknowledgement was rejected")
        }
    }

    private static func drivesDHCPRenewalRebindingAndExpiry() {
        let transaction: UInt32 = 0x1ea5_e002
        let address = IPv4Address(10, 13, 0, 22)
        let server = IPv4Address(10, 13, 0, 1)
        var client = DHCPv4Client(
            hardwareAddress: localMAC,
            transactionIdentifier: transaction,
            retryPolicy: timing.dhcpRetryPolicy
        )
        client.start(nowTicks: 0)
        let offer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: address,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 255, 0),
            leaseDurationSeconds: 8,
            renewalTimeSeconds: 2,
            rebindingTimeSeconds: 6
        )
        let offerResult = offer.withUnsafeBytes {
            client.receive($0, nowTicks: 0)
        }
        guard case .offered = offerResult else {
            fail("DHCP lifecycle regression could not select its finite lease")
        }
        let acknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: address,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 255, 0),
            leaseDurationSeconds: 8,
            renewalTimeSeconds: 2,
            rebindingTimeSeconds: 6
        )
        let acknowledgementResult = acknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 0)
        }
        guard case .bound = acknowledgementResult else {
            fail("DHCP lifecycle regression could not bind its finite lease")
        }
        expect(client.actionDue(nowTicks: 1) == nil,
               "finite DHCP lease renewed before its configured T1")
        expect(client.actionDue(nowTicks: 2) == .sendRenewal,
               "finite DHCP lease never entered renewal at configured T1")
        expect(client.phase == .renewing,
               "finite DHCP lease did not enter the renewing phase")
        expect(client.renewalDeadlineTicks == 2,
               "DHCP option 58 did not select the renewal deadline")
        expect(client.rebindingDeadlineTicks == 6,
               "DHCP option 59 did not select the rebinding deadline")
        expect(client.leaseExpirationDeadlineTicks == 8,
               "DHCP finite lease expiration deadline changed")

        var encoded = [UInt8](repeating: 0, count: 300)
        let renewalResult = encoded.withUnsafeMutableBytes {
            client.encode(action: .sendRenewal, into: $0)
        }
        expect(renewalResult == .encoded(byteCount: 300),
               "DHCP renewal request could not be encoded")
        expect(encoded[10] == 0 && encoded[11] == 0,
               "unicast DHCP renewal retained the broadcast flag")
        encoded.withUnsafeBytes {
            expect(IPv4Address.decode(from: $0, at: 12) == address,
                   "DHCP renewal did not populate ciaddr")
        }
        expect(readOption(50, from: encoded) == nil,
               "DHCP renewal retained the selecting requested-address option")
        expect(readOption(54, from: encoded) == nil,
               "DHCP renewal retained the selecting server-id option")
        client.noteTransmitted(action: .sendRenewal, nowTicks: 2)
        expect(client.actionDue(nowTicks: 5) == nil,
               "DHCP renewal retried before its bounded retry interval")
        expect(client.actionDue(nowTicks: 6) == .sendRebind,
               "DHCP renewal did not transition to rebind at configured T2")
        expect(client.phase == .rebinding,
               "finite DHCP lease did not enter the rebinding phase")
        let rebindingResult = encoded.withUnsafeMutableBytes {
            client.encode(action: .sendRebind, into: $0)
        }
        expect(rebindingResult == .encoded(byteCount: 300),
               "DHCP rebinding request could not be encoded")
        expect(encoded[10] == 0x80 && encoded[11] == 0,
               "broadcast DHCP rebinding cleared its broadcast flag")
        expect(readOption(50, from: encoded) == nil,
               "DHCP rebinding retained the requested-address option")
        expect(readOption(54, from: encoded) == nil,
               "DHCP rebinding retained the selected-server option")

        let replacementServer = IPv4Address(10, 13, 0, 2)
        let replacementAcknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: address,
            serverIdentifier: replacementServer,
            subnetMask: IPv4Address(255, 255, 255, 0),
            leaseDurationSeconds: 12,
            renewalTimeSeconds: 3,
            rebindingTimeSeconds: 9
        )
        let replacementResult = replacementAcknowledgement.withUnsafeBytes {
            client.receive(
                $0,
                nowTicks: 6,
                sourceAddress: replacementServer,
                destinationAddress: address
            )
        }
        guard case .bound(let replacementLease) = replacementResult,
              replacementLease.serverIdentifier == replacementServer
        else {
            fail("DHCP rebinding rejected a valid replacement server")
        }
        expect(client.phase == .bound,
               "DHCP rebinding acknowledgement did not restore bound state")
        expect(client.renewalDeadlineTicks == 9,
               "replacement DHCP ACK did not restart T1 from receipt time")
        expect(client.leaseExpirationDeadlineTicks == 18,
               "replacement DHCP ACK did not restart lease expiry")
        expect(client.actionDue(nowTicks: 9) == .sendRenewal,
               "replacement DHCP lease did not begin renewal")

        let foreignNegativeAcknowledgement = makeDHCPReply(
            messageType: .negativeAcknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: .unspecified,
            serverIdentifier: server
        )
        let foreignNegativeResult = foreignNegativeAcknowledgement.withUnsafeBytes {
            client.receive(
                $0,
                nowTicks: 10,
                sourceAddress: server,
                destinationAddress: .limitedBroadcast
            )
        }
        expect(foreignNegativeResult == .rejected(.serverIdentifierMismatch),
               "a foreign DHCPNAK revoked an actively renewing lease")
        expect(client.lease != nil,
               "a foreign DHCPNAK cleared the active renewing lease")

        let selectedNegativeAcknowledgement = makeDHCPReply(
            messageType: .negativeAcknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: .unspecified,
            serverIdentifier: replacementServer
        )
        let selectedNegativeResult = selectedNegativeAcknowledgement.withUnsafeBytes {
            client.receive(
                $0,
                nowTicks: 11,
                sourceAddress: replacementServer,
                destinationAddress: .limitedBroadcast
            )
        }
        expect(selectedNegativeResult == .restartedAfterNegativeAcknowledgement,
               "the selected renewal server could not revoke its lease")
        expect(client.lease == nil && client.phase == .selecting,
               "a valid DHCPNAK retained the revoked lease")
        expect(client.actionDue(nowTicks: 11) == .sendDiscover,
               "a valid DHCPNAK did not restart discovery immediately")
    }

    private static func drivesDHCPMaintenancePacketsAndRevokesExpiredAddresses() {
        let transaction: UInt32 = 0x1ea5_e003
        let address = IPv4Address(10, 14, 0, 22)
        let server = IPv4Address(10, 14, 0, 1)
        let lifecycleTiming = IPv4PollingStackTiming(
            arpEntryLifetimeTicks: 1_000,
            arpProbeIntervalTicks: 2,
            dhcpRetryPolicy: DHCPv4RetryPolicy(
                initialRetryTicks: 4,
                maximumRetryTicks: 8
            ),
            counterFrequency: 10
        )
        var stack = IPv4PollingStack(
            hardwareAddress: localMAC,
            dhcpTransactionIdentifier: transaction,
            timing: lifecycleTiming
        )
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        guard case .dhcpDiscoverSent = poll(
            &stack,
            link: &link,
            nowTicks: 0,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP stack lifecycle did not start discovery")
        }

        let offer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: address,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 255, 0),
            leaseDurationSeconds: 2
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: server,
            destinationAddress: .limitedBroadcast,
            sourcePort: 67,
            destinationPort: 68,
            payload: offer
        )
        guard case .dhcpRequestSent = poll(
            &stack,
            link: &link,
            nowTicks: 1,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP stack lifecycle did not request its finite lease")
        }
        let acknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: address,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 255, 0),
            leaseDurationSeconds: 2
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: server,
            destinationAddress: address,
            sourcePort: 67,
            destinationPort: 68,
            payload: acknowledgement
        )
        guard case .dhcpConfigured = poll(
            &stack,
            link: &link,
            nowTicks: 2,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP stack lifecycle did not bind its finite lease")
        }
        expect(stack.dhcpClient.renewalDeadlineTicks == 12,
               "two-second lease did not schedule T1 at exactly one second")
        expect(stack.dhcpClient.rebindingDeadlineTicks == 19,
               "two-second lease did not schedule subsecond 87.5 percent T2")

        link.inboundFrame = makeARPFrame(
            operation: .request,
            senderHardwareAddress: routerMAC,
            senderProtocolAddress: server,
            targetHardwareAddress: .zero,
            targetProtocolAddress: address,
            ethernetDestination: .broadcast
        )
        guard case .arpReplySent = poll(
            &stack,
            link: &link,
            nowTicks: 3,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP stack lifecycle could not cache its unicast server")
        }
        expectIdle(
            poll(
                &stack,
                link: &link,
                nowTicks: 11,
                receive: &receive,
                transmit: &transmit
            ),
            "finite DHCP stack lease renewed before T1"
        )
        guard case .dhcpRenewalSent = poll(
            &stack,
            link: &link,
            nowTicks: 12,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("finite DHCP stack lease did not transmit a renewal")
        }
        expectDHCPMaintenanceFrame(
            link.transmittedFrame,
            transactionIdentifier: transaction,
            leasedAddress: address,
            destinationAddress: server,
            destinationHardwareAddress: routerMAC,
            broadcast: false
        )

        guard case .dhcpRebindSent = poll(
            &stack,
            link: &link,
            nowTicks: 19,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("unanswered DHCP renewal did not broadcast at T2")
        }
        expectDHCPMaintenanceFrame(
            link.transmittedFrame,
            transactionIdentifier: transaction,
            leasedAddress: address,
            destinationAddress: .limitedBroadcast,
            destinationHardwareAddress: .broadcast,
            broadcast: true
        )
        guard case .sent = sendUDP(
            &stack,
            link: &link,
            destinationAddress: .limitedBroadcast,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: [1],
            nowTicks: 21,
            transmit: &transmit
        ) else {
            fail("DHCP rebinding revoked a still-valid lease before expiration")
        }
        guard case .dhcpDiscoverSent = poll(
            &stack,
            link: &link,
            nowTicks: 22,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("expired DHCP lease did not immediately restart discovery")
        }
        expect(stack.networkConfiguration == nil && stack.dhcpClient.lease == nil,
               "expired DHCP lease retained the interface IPv4 address")
        expect(stack.neighbors.count == 0,
               "expired DHCP lease retained stale ARP neighbors")
        expectDHCPFrame(
            link.transmittedFrame,
            messageType: .discover,
            transactionIdentifier: transaction,
            requestedAddress: nil,
            serverIdentifier: nil
        )

        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: server,
            destinationAddress: .limitedBroadcast,
            sourcePort: 67,
            destinationPort: 68,
            payload: offer
        )
        guard case .dhcpRequestSent = poll(
            &stack,
            link: &link,
            nowTicks: 23,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("post-expiration DHCP discovery did not accept a fresh offer")
        }
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: server,
            destinationAddress: address,
            sourcePort: 67,
            destinationPort: 68,
            payload: acknowledgement
        )
        guard case .dhcpConfigured = poll(
            &stack,
            link: &link,
            nowTicks: 24,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("post-expiration DHCP acknowledgement did not rebind")
        }
        link.inboundFrame = makeARPFrame(
            operation: .request,
            senderHardwareAddress: routerMAC,
            senderProtocolAddress: server,
            targetHardwareAddress: .zero,
            targetProtocolAddress: address,
            ethernetDestination: .broadcast
        )
        guard case .arpReplySent = poll(
            &stack,
            link: &link,
            nowTicks: 25,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("renewal NAK regression could not cache the selected server")
        }
        guard case .dhcpRenewalSent = poll(
            &stack,
            link: &link,
            nowTicks: 34,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("renewal NAK regression did not enter active renewal")
        }
        let negativeAcknowledgement = makeDHCPReply(
            messageType: .negativeAcknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: .unspecified,
            serverIdentifier: server
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: server,
            destinationAddress: .limitedBroadcast,
            sourcePort: 67,
            destinationPort: 68,
            payload: negativeAcknowledgement
        )
        guard case .dhcpDiscoverSent = poll(
            &stack,
            link: &link,
            nowTicks: 35,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("valid renewal DHCPNAK did not restart discovery")
        }
        expect(stack.networkConfiguration == nil && stack.dhcpClient.lease == nil,
               "valid renewal DHCPNAK retained the revoked interface address")
        expect(stack.neighbors.count == 0,
               "valid renewal DHCPNAK retained stale ARP neighbors")
    }

    private static func preservesDHCPLeaseDeadlinesAcrossCounterWrap() {
        let startTicks = UInt64.max - 5
        let transaction: UInt32 = 0x1ea5_e004
        let address = IPv4Address(10, 15, 0, 22)
        let server = IPv4Address(10, 15, 0, 1)
        var client = DHCPv4Client(
            hardwareAddress: localMAC,
            transactionIdentifier: transaction,
            retryPolicy: timing.dhcpRetryPolicy,
            counterFrequency: 10
        )
        client.start(nowTicks: startTicks)
        let offer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: address,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 255, 0),
            leaseDurationSeconds: 2
        )
        let offerResult = offer.withUnsafeBytes {
            client.receive($0, nowTicks: startTicks)
        }
        guard case .offered = offerResult else {
            fail("wrapping DHCP lifecycle could not select its lease")
        }
        let acknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: address,
            serverIdentifier: server,
            subnetMask: IPv4Address(255, 255, 255, 0),
            leaseDurationSeconds: 2
        )
        let acknowledgementResult = acknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: startTicks)
        }
        guard case .bound = acknowledgementResult else {
            fail("wrapping DHCP lifecycle could not bind its lease")
        }
        expect(client.renewalDeadlineTicks == 4,
               "DHCP T1 did not wrap with the monotonic counter")
        expect(client.rebindingDeadlineTicks == 11,
               "DHCP T2 did not wrap with the monotonic counter")
        expect(client.leaseExpirationDeadlineTicks == 14,
               "DHCP expiration did not wrap with the monotonic counter")
        expect(client.actionDue(nowTicks: UInt64.max) == nil,
               "DHCP renewal fired before counter rollover")
        expect(client.actionDue(nowTicks: 4) == .sendRenewal,
               "DHCP renewal stalled after counter rollover")
        client.noteTransmitted(action: .sendRenewal, nowTicks: 4)
        expect(client.actionDue(nowTicks: 11) == .sendRebind,
               "DHCP rebinding stalled after counter rollover")
        expect(client.lease != nil,
               "DHCP wrapping rebind discarded its still-valid lease")
        expect(client.actionDue(nowTicks: 14) == .sendDiscover,
               "DHCP wrapping expiration did not restart discovery")
        expect(client.lease == nil && client.phase == .selecting,
               "DHCP wrapping expiration retained the expired lease")
    }

    private static func rejectsSpoofedDHCPEnvelopesAndAcceptsRelays() {
        let transaction: UInt32 = 0x4850_4350
        let offeredAddress = IPv4Address(10, 9, 0, 42)
        let server = IPv4Address(10, 20, 0, 2)
        let relay = IPv4Address(10, 9, 0, 1)
        let attacker = IPv4Address(10, 9, 0, 99)
        var stack = IPv4PollingStack(
            hardwareAddress: localMAC,
            dhcpTransactionIdentifier: transaction,
            timing: timing
        )
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)

        guard case .dhcpDiscoverSent = poll(
            &stack,
            link: &link,
            nowTicks: 0,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP envelope regression did not start its discovery")
        }

        let directOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: server
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: attacker,
            destinationAddress: .limitedBroadcast,
            sourcePort: 67,
            destinationPort: 68,
            payload: directOffer
        )
        guard case .dhcpRejected(.serverSourceMismatch) = poll(
            &stack,
            link: &link,
            nowTicks: 1,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP offer trusted a server identifier from another IP source")
        }
        expect(stack.dhcpClient.phase == .selecting,
               "spoofed DHCP offer changed the discovery phase")

        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: server,
            destinationAddress: IPv4Address(10, 9, 0, 88),
            sourcePort: 67,
            destinationPort: 68,
            payload: directOffer
        )
        guard case .dhcpRejected(.invalidReplyDestination) = poll(
            &stack,
            link: &link,
            nowTicks: 2,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP offer addressed to another IPv4 host was accepted")
        }
        expect(stack.dhcpClient.phase == .selecting,
               "foreign-destination offer changed the discovery phase")

        let relayedOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: server,
            relayAgentAddress: relay
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: relay,
            destinationAddress: .limitedBroadcast,
            sourcePort: 67,
            destinationPort: 68,
            payload: relayedOffer
        )
        guard case .dhcpRequestSent = poll(
            &stack,
            link: &link,
            nowTicks: 3,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("a DHCP relay matching giaddr could not forward an offer")
        }

        let directAcknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: server,
            relayAgentAddress: relay
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: attacker,
            destinationAddress: offeredAddress,
            sourcePort: 67,
            destinationPort: 68,
            payload: directAcknowledgement
        )
        guard case .dhcpRejected(.serverSourceMismatch) = poll(
            &stack,
            link: &link,
            nowTicks: 4,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("DHCP ACK trusted the selected server ID from a spoofed IP")
        }
        expect(stack.dhcpClient.phase == .requesting,
               "spoofed DHCP acknowledgement bound the interface")

        let relayedAcknowledgement = makeDHCPReply(
            messageType: .acknowledgement,
            transactionIdentifier: transaction,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: server,
            relayAgentAddress: relay
        )
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: routerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: relay,
            destinationAddress: offeredAddress,
            sourcePort: 67,
            destinationPort: 68,
            payload: relayedAcknowledgement
        )
        guard case .dhcpConfigured(let lease) = poll(
            &stack,
            link: &link,
            nowTicks: 5,
            receive: &receive,
            transmit: &transmit
        ), lease.address == offeredAddress else {
            fail("a DHCP relay matching giaddr could not forward an ACK")
        }
    }

    private static func rejectsForeignDHCPServersAndUnsolicitedARP() {
        let offeredAddress = IPv4Address(10, 5, 0, 22)
        let server = IPv4Address(10, 5, 0, 1)
        let foreignServer = IPv4Address(10, 5, 0, 2)
        var client = DHCPv4Client(
            hardwareAddress: localMAC,
            transactionIdentifier: 23,
            retryPolicy: timing.dhcpRetryPolicy
        )
        client.start(nowTicks: 0)

        let invalidServerOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: 23,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: .unspecified
        )
        let invalidServerResult = invalidServerOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 1)
        }
        expect(
            invalidServerResult == .rejected(.invalidServerIdentifier),
            "DHCP accepted an unspecified server identifier"
        )
        expect(client.phase == .selecting, "invalid offer changed DHCP phase")

        let validOffer = makeDHCPReply(
            messageType: .offer,
            transactionIdentifier: 23,
            clientHardwareAddress: localMAC,
            offeredAddress: offeredAddress,
            serverIdentifier: server
        )
        let offerResult = validOffer.withUnsafeBytes {
            client.receive($0, nowTicks: 2)
        }
        guard case .offered = offerResult else {
            fail("valid DHCP offer was rejected")
        }

        let foreignNegativeAcknowledgement = makeDHCPReply(
            messageType: .negativeAcknowledgement,
            transactionIdentifier: 23,
            clientHardwareAddress: localMAC,
            offeredAddress: .unspecified,
            serverIdentifier: foreignServer
        )
        let foreignResult = foreignNegativeAcknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 3)
        }
        expect(
            foreignResult == .rejected(.serverIdentifierMismatch),
            "foreign DHCPNAK reset the selected transaction"
        )
        expect(client.phase == .requesting,
               "foreign DHCPNAK changed the selected transaction")

        let anonymousNegativeAcknowledgement = makeDHCPReply(
            messageType: .negativeAcknowledgement,
            transactionIdentifier: 23,
            clientHardwareAddress: localMAC,
            offeredAddress: .unspecified,
            serverIdentifier: nil
        )
        let anonymousResult = anonymousNegativeAcknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 4)
        }
        expect(
            anonymousResult == .rejected(.missingServerIdentifier),
            "anonymous DHCPNAK reset the selected transaction"
        )
        expect(client.phase == .requesting,
               "anonymous DHCPNAK changed the selected transaction")

        let selectedNegativeAcknowledgement = makeDHCPReply(
            messageType: .negativeAcknowledgement,
            transactionIdentifier: 23,
            clientHardwareAddress: localMAC,
            offeredAddress: .unspecified,
            serverIdentifier: server
        )
        let selectedResult = selectedNegativeAcknowledgement.withUnsafeBytes {
            client.receive($0, nowTicks: 5)
        }
        expect(
            selectedResult == .restartedAfterNegativeAcknowledgement,
            "selected DHCP server could not restart its transaction"
        )

        let localAddress = IPv4Address(10, 6, 0, 10)
        let claimedAddress = IPv4Address(10, 6, 0, 1)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        link.inboundFrame = makeARPFrame(
            operation: .request,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: claimedAddress,
            targetHardwareAddress: .zero,
            targetProtocolAddress: IPv4Address(10, 6, 0, 99),
            ethernetDestination: .broadcast
        )
        let foreignARPRequest = poll(
            &stack,
            link: &link,
            nowTicks: 10,
            receive: &receive,
            transmit: &transmit
        )
        guard case .packetIgnored = foreignARPRequest else {
            fail("ARP request for another host poisoned the neighbor cache")
        }
        expect(stack.neighbors.count == 0,
               "foreign ARP request populated the neighbor cache")

        link.inboundFrame = makeARPFrame(
            operation: .reply,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: claimedAddress,
            targetHardwareAddress: localMAC,
            targetProtocolAddress: localAddress,
            ethernetDestination: localMAC
        )
        let unsolicitedReply = poll(
            &stack,
            link: &link,
            nowTicks: 11,
            receive: &receive,
            transmit: &transmit
        )
        guard case .packetIgnored = unsolicitedReply else {
            fail("unsolicited ARP reply poisoned the neighbor cache")
        }
        expect(stack.neighbors.count == 0,
               "unsolicited ARP reply populated the neighbor cache")
    }

    private static func rejectsInvalidARPClaimsAndReplyEnvelopes() {
        let localAddress = IPv4Address(10, 7, 0, 10)
        let peerAddress = IPv4Address(10, 7, 0, 20)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)

        link.inboundFrame = makeARPFrame(
            operation: .request,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: localAddress,
            targetHardwareAddress: .zero,
            targetProtocolAddress: localAddress,
            ethernetDestination: .broadcast
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 1,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("ARP request claiming the local IPv4 address was trusted")
        }
        expect(stack.neighbors.count == 0,
               "local-address ARP conflict poisoned the neighbor cache")

        link.inboundFrame = makeARPFrame(
            operation: .request,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: IPv4Address(203, 0, 113, 7),
            targetHardwareAddress: .zero,
            targetProtocolAddress: localAddress,
            ethernetDestination: .broadcast
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 2,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("off-subnet ARP sender was trusted as a local neighbor")
        }
        expect(stack.neighbors.count == 0,
               "off-subnet ARP claim poisoned the neighbor cache")

        link.inboundFrame = makeARPFrame(
            operation: .request,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: peerAddress,
            targetHardwareAddress: routerMAC,
            targetProtocolAddress: localAddress,
            ethernetDestination: .broadcast
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 3,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("ARP request addressed to another target MAC was trusted")
        }
        expect(stack.neighbors.count == 0,
               "foreign-target ARP request poisoned the neighbor cache")

        expect(
            sendUDP(
                &stack,
                link: &link,
                destinationAddress: peerAddress,
                sourcePort: 1_000,
                destinationPort: 2_000,
                payload: [1],
                nowTicks: 4,
                transmit: &transmit
            ) == .arpRequestSent(target: peerAddress),
            "ARP reply-envelope regression could not arm its probe"
        )
        link.inboundFrame = makeARPFrame(
            operation: .reply,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: peerAddress,
            targetHardwareAddress: localMAC,
            targetProtocolAddress: localAddress,
            ethernetDestination: .broadcast
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 5,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("broadcast ARP reply satisfied a unicast neighbor probe")
        }
        expect(stack.neighbors.count == 0,
               "broadcast ARP reply poisoned the neighbor cache")

        link.inboundFrame = makeARPFrame(
            operation: .reply,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: peerAddress,
            targetHardwareAddress: localMAC,
            targetProtocolAddress: localAddress,
            ethernetDestination: localMAC
        )
        guard case .arpNeighborLearned(let learnedAddress) = poll(
            &stack,
            link: &link,
            nowTicks: 6,
            receive: &receive,
            transmit: &transmit
        ), learnedAddress == peerAddress else {
            fail("valid unicast ARP reply was rejected after envelope checks")
        }
    }

    private static func rejectsSpoofedIPv4LayerTwoAndSourceEnvelopes() {
        let localAddress = IPv4Address(192, 0, 2, 10)
        let peerAddress = IPv4Address(192, 0, 2, 20)
        let multicastAddress = IPv4Address(224, 0, 0, 1)
        let multicastMAC = MACAddress(1, 0, 0x5e, 0, 0, 1)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        let invalidFrames: [([UInt8], String)] = [
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: .broadcast,
                    sourceAddress: peerAddress,
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [1]
                ),
                "unicast IPv4 destination arrived in an Ethernet broadcast"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: multicastMAC,
                    sourceAddress: peerAddress,
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [2]
                ),
                "unicast IPv4 destination arrived in an Ethernet multicast"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: peerAddress,
                    destinationAddress: .limitedBroadcast,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [3]
                ),
                "IPv4 limited broadcast arrived in an Ethernet unicast"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: peerAddress,
                    destinationAddress: IPv4Address(192, 0, 2, 255),
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [4]
                ),
                "IPv4 directed broadcast arrived in an Ethernet unicast"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: multicastMAC,
                    sourceAddress: peerAddress,
                    destinationAddress: multicastAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [5]
                ),
                "unjoined IPv4 multicast group was delivered by default"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: .unspecified,
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [6]
                ),
                "IPv4 packet with an unspecified source was delivered"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: localAddress,
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [7]
                ),
                "IPv4 packet spoofing the interface source was delivered"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: multicastAddress,
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [8]
                ),
                "IPv4 packet with a multicast source was delivered"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: .limitedBroadcast,
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [9]
                ),
                "IPv4 packet with a limited-broadcast source was delivered"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: IPv4Address(192, 0, 2, 255),
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [10]
                ),
                "IPv4 packet with a subnet-broadcast source was delivered"
            ),
            (
                makeUDPFrame(
                    sourceHardwareAddress: peerMAC,
                    destinationHardwareAddress: localMAC,
                    sourceAddress: IPv4Address(192, 0, 2, 0),
                    destinationAddress: localAddress,
                    sourcePort: 4_000,
                    destinationPort: 5_000,
                    payload: [11]
                ),
                "IPv4 packet with a subnet-network source was delivered"
            ),
        ]
        var nowTicks: UInt64 = 0
        for (frame, reason) in invalidFrames {
            link.inboundFrame = frame
            guard case .packetIgnored = poll(
                &stack,
                link: &link,
                nowTicks: nowTicks,
                receive: &receive,
                transmit: &transmit
            ) else {
                fail(reason)
            }
            nowTicks += 1
        }
        expect(link.transmittedFrame.isEmpty,
               "invalid IPv4 source or link envelope triggered a response")

        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: peerAddress,
            destinationAddress: .limitedBroadcast,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: [12]
        )
        guard case .udpDatagram(let validBroadcast) = poll(
            &stack,
            link: &link,
            nowTicks: nowTicks,
            receive: &receive,
            transmit: &transmit
        ), validBroadcast.destinationAddress == .limitedBroadcast else {
            fail("valid IPv4/Ethernet broadcast correspondence was rejected")
        }
    }

    private static func routesPointToPointAndHostPrefixesWithoutBroadcast() {
        let pointToPointAddress = IPv4Address(192, 0, 2, 0)
        let pointToPointPeer = IPv4Address(192, 0, 2, 1)
        var pointToPoint = staticallyConfiguredStack(
            address: pointToPointAddress,
            subnetMask: IPv4Address(255, 255, 255, 254)
        )
        var link = FakeNetworkLink(macAddress: localMAC)
        var transmit = [UInt8](repeating: 0, count: 1_514)

        expect(
            sendUDP(
                &pointToPoint,
                link: &link,
                destinationAddress: pointToPointPeer,
                sourcePort: 4_000,
                destinationPort: 5_000,
                payload: [1],
                nowTicks: 1,
                transmit: &transmit
            ) == .arpRequestSent(target: pointToPointPeer),
            "the other /31 endpoint was transmitted as a subnet broadcast"
        )

        let hostAddress = IPv4Address(192, 0, 2, 9)
        var hostPrefix = staticallyConfiguredStack(
            address: hostAddress,
            subnetMask: IPv4Address(255, 255, 255, 255)
        )
        guard case .sent = sendUDP(
            &hostPrefix,
            link: &link,
            destinationAddress: hostAddress,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: [2],
            nowTicks: 2,
            transmit: &transmit
        ) else {
            fail("the /32 host could not send to its own address")
        }
        expectUDPFrame(
            link.transmittedFrame,
            sourceHardwareAddress: localMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: hostAddress,
            destinationAddress: hostAddress,
            sourcePort: 4_000,
            destinationPort: 5_000,
            payload: [2]
        )

        let subnetAddress = IPv4Address(198, 51, 100, 10)
        var ordinarySubnet = staticallyConfiguredStack(address: subnetAddress)
        let networkAddress = IPv4Address(198, 51, 100, 0)
        expect(
            sendUDP(
                &ordinarySubnet,
                link: &link,
                destinationAddress: networkAddress,
                sourcePort: 4_000,
                destinationPort: 5_000,
                payload: [3],
                nowTicks: 3,
                transmit: &transmit
            ) == .noRoute(destination: networkAddress),
            "the reserved /24 network address triggered neighbor resolution"
        )

        let remoteAddress = IPv4Address(203, 0, 113, 8)
        var invalidGateway = staticallyConfiguredStack(
            address: subnetAddress,
            router: IPv4Address(203, 0, 113, 1)
        )
        expect(
            sendUDP(
                &invalidGateway,
                link: &link,
                destinationAddress: remoteAddress,
                sourcePort: 4_000,
                destinationPort: 5_000,
                payload: [4],
                nowTicks: 4,
                transmit: &transmit
            ) == .noRoute(destination: remoteAddress),
            "an off-link default router triggered an impossible ARP probe"
        )
    }

    private static func rejectsBroadcastICMPEchoAmplification() {
        let localAddress = IPv4Address(172, 20, 0, 10)
        let peerAddress = IPv4Address(172, 20, 0, 20)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)

        link.inboundFrame = makeICMPEchoFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: peerAddress,
            destinationAddress: localAddress,
            type: .request,
            identifier: 1,
            sequenceNumber: 1,
            payload: [1]
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 1,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("broadcast-layer ICMP echo request triggered an amplified reply")
        }
        expect(link.transmittedFrame.isEmpty,
               "broadcast-layer ICMP echo request emitted a reply")

        link.inboundFrame = makeICMPEchoFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: MACAddress(1, 0, 0x5e, 0, 0, 1),
            sourceAddress: peerAddress,
            destinationAddress: localAddress,
            type: .request,
            identifier: 1,
            sequenceNumber: 2,
            payload: [2]
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 2,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("multicast-layer ICMP echo request triggered an amplified reply")
        }
        expect(link.transmittedFrame.isEmpty,
               "multicast-layer ICMP echo request emitted a reply")
    }

    private static func answersICMPEchoRequests() {
        let localAddress = IPv4Address(172, 16, 0, 10)
        let peerAddress = IPv4Address(172, 16, 0, 20)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        let echoPayload: [UInt8] = [1, 3, 3, 7, 0, 0xff]
        link.inboundFrame = makeICMPEchoFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: peerAddress,
            destinationAddress: localAddress,
            type: .request,
            identifier: 0xabcd,
            sequenceNumber: 9,
            payload: echoPayload
        )
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        let event = poll(
            &stack,
            link: &link,
            nowTicks: 10,
            receive: &receive,
            transmit: &transmit
        )
        guard case .icmpEchoReplySent(let destination) = event,
              destination == peerAddress
        else {
            fail("ICMP echo request did not receive a reply")
        }
        expectICMPEchoFrame(
            link.transmittedFrame,
            sourceHardwareAddress: localMAC,
            destinationHardwareAddress: peerMAC,
            sourceAddress: localAddress,
            destinationAddress: peerAddress,
            type: .reply,
            identifier: 0xabcd,
            sequenceNumber: 9,
            payload: echoPayload
        )
    }

    private static func sendsICMPEchoRequestsThroughTheRouter() {
        let localAddress = IPv4Address(172, 16, 0, 10)
        let router = IPv4Address(172, 16, 0, 1)
        let remote = IPv4Address(198, 51, 100, 7)
        var stack = staticallyConfiguredStack(
            address: localAddress,
            router: router
        )
        var link = FakeNetworkLink(macAddress: localMAC)
        let echoPayload: [UInt8] = [5, 4, 3, 2, 1]
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        func send(_ to: IPv4Address, _ payload: [UInt8]) -> IPv4UDPSendResult {
            transmit.withUnsafeMutableBytes { transmitBytes in
                payload.withUnsafeBytes { payloadBytes in
                    stack.sendEcho(
                        link: &link,
                        destinationAddress: to,
                        identifier: 0x1234,
                        sequenceNumber: 3,
                        payload: payloadBytes,
                        nowTicks: 10,
                        transmitScratch: transmitBytes
                    )
                }
            }
        }
        expect(send(.limitedBroadcast, echoPayload)
                == .noRoute(destination: .limitedBroadcast),
               "broadcast echo request was accepted")
        expect(send(remote, [UInt8](repeating: 0, count: 1_473))
                == .payloadTooLarge(requested: 1_473, maximum: 1_472),
               "oversized echo request was accepted")
        expect(send(remote, echoPayload) == .arpRequestSent(target: router),
               "echo request did not resolve the router")
        guard case .awaitingARP = send(remote, echoPayload) else {
            fail("echo request repeated its ARP probe")
        }
        link.inboundFrame = makeARPFrame(
            operation: .reply,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: router,
            targetHardwareAddress: localMAC,
            targetProtocolAddress: localAddress,
            ethernetDestination: localMAC
        )
        guard case .arpNeighborLearned = poll(
            &stack, link: &link, nowTicks: 10,
            receive: &receive, transmit: &transmit
        ) else {
            fail("router ARP reply was not learned")
        }
        guard case .sent = send(remote, echoPayload) else {
            fail("echo request was not sent")
        }
        expectICMPEchoFrame(
            link.transmittedFrame,
            sourceHardwareAddress: localMAC,
            destinationHardwareAddress: peerMAC,
            sourceAddress: localAddress,
            destinationAddress: remote,
            type: .request,
            identifier: 0x1234,
            sequenceNumber: 3,
            payload: echoPayload
        )
        link.inboundFrame = makeICMPEchoFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: remote,
            destinationAddress: localAddress,
            type: .reply,
            identifier: 0x1234,
            sequenceNumber: 3,
            payload: echoPayload
        )
        guard case .icmpEchoReplyReceived(let source, 0x1234, 3) = poll(
            &stack, link: &link, nowTicks: 11,
            receive: &receive, transmit: &transmit
        ), source == remote else {
            fail("echo reply was not delivered")
        }
    }

    private static func deliversInboundUDPAndRejectsInvalidBounds() {
        let localAddress = IPv4Address(192, 0, 2, 10)
        let peerAddress = IPv4Address(192, 0, 2, 20)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        let payload: [UInt8] = [9, 8, 7, 6]
        link.inboundFrame = makeUDPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: peerAddress,
            destinationAddress: localAddress,
            sourcePort: 4_444,
            destinationPort: 5_555,
            payload: payload
        )
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        let event = poll(
            &stack,
            link: &link,
            nowTicks: 0,
            receive: &receive,
            transmit: &transmit
        )
        guard case .udpDatagram(let datagram) = event else {
            fail("inbound UDP datagram was not delivered")
        }
        expect(datagram.sourceAddress == peerAddress, "inbound UDP source")
        expect(datagram.destinationAddress == localAddress,
               "inbound UDP destination")
        expect(datagram.sourcePort == 4_444 && datagram.destinationPort == 5_555,
               "inbound UDP ports")
        expect(bytesEqual(datagram.payload, payload), "inbound UDP payload")

        var dhcpStack = IPv4PollingStack(
            hardwareAddress: localMAC,
            dhcpTransactionIdentifier: 1,
            timing: timing
        )
        var smallTransmit = [UInt8](repeating: 0, count: 341)
        var emptyLink = FakeNetworkLink(macAddress: localMAC)
        let smallEvent = poll(
            &dhcpStack,
            link: &emptyLink,
            nowTicks: 0,
            receive: &receive,
            transmit: &smallTransmit
        )
        guard case .transmitScratchTooSmall(let required) = smallEvent,
              required == 342
        else {
            fail("undersized DHCP transmit scratch was not rejected exactly")
        }

        let largePayload = [UInt8](repeating: 0, count: 1_473)
        let largeResult = sendUDP(
            &stack,
            link: &link,
            destinationAddress: .limitedBroadcast,
            sourcePort: 1,
            destinationPort: 2,
            payload: largePayload,
            nowTicks: 1,
            transmit: &transmit
        )
        expect(
            largeResult == .payloadTooLarge(requested: 1_473, maximum: 1_472),
            "MTU overflow was not rejected before encoding"
        )

        var mismatchedLink = FakeNetworkLink(macAddress: peerMAC)
        let mismatchEvent = poll(
            &stack,
            link: &mismatchedLink,
            nowTicks: 1,
            receive: &receive,
            transmit: &transmit
        )
        guard case .linkIdentityMismatch = mismatchEvent else {
            fail("stack accepted a different link identity")
        }
    }

    private static func deliversInboundTCPAndRejectsInvalidEnvelopes() {
        let localAddress = IPv4Address(192, 0, 2, 10)
        let peerAddress = IPv4Address(192, 0, 2, 20)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        let header = TCPHeader(
            sourcePort: 40_007,
            destinationPort: 7,
            sequenceNumber: UInt32.max,
            acknowledgementNumber: 0,
            flags: .syn,
            windowSize: 512,
            options: TCPOptions(maximumSegmentSize: 512)
        )
        link.inboundFrame = makeTCPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: peerAddress,
            destinationAddress: localAddress,
            header: header,
            payload: []
        )
        let event = poll(
            &stack,
            link: &link,
            nowTicks: 1,
            receive: &receive,
            transmit: &transmit
        )
        guard case .tcpSegment(let inbound) = event else {
            fail("valid inbound TCP SYN was not delivered")
        }
        expect(inbound.sourceAddress == peerAddress, "inbound TCP source")
        expect(inbound.destinationAddress == localAddress,
               "inbound TCP destination")
        expect(inbound.segment.header == header, "inbound TCP header")
        expect(inbound.segment.payload.count == 0, "inbound SYN payload")

        var corrupted = makeTCPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: peerAddress,
            destinationAddress: localAddress,
            header: header,
            payload: []
        )
        corrupted[14 + 20 + 16] ^= 1
        link.inboundFrame = corrupted
        guard case .malformedProtocolPacket = poll(
            &stack,
            link: &link,
            nowTicks: 2,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("inbound TCP packet bypassed mandatory pseudo-header checksum")
        }

        link.inboundFrame = makeTCPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: .broadcast,
            sourceAddress: peerAddress,
            destinationAddress: .limitedBroadcast,
            header: header,
            payload: []
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 3,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("broadcast TCP segment was delivered to a unicast listener")
        }

        link.inboundFrame = makeTCPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: peerAddress,
            destinationAddress: IPv4Address(192, 0, 2, 99),
            header: header,
            payload: []
        )
        guard case .packetIgnored = poll(
            &stack,
            link: &link,
            nowTicks: 4,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("TCP segment addressed to another IPv4 host was delivered")
        }
    }

    private static func resolvesTCPARPAndCommitsOnlyAcceptedFrames() {
        let localAddress = IPv4Address(10, 30, 0, 10)
        let peerAddress = IPv4Address(10, 30, 0, 20)
        var stack = staticallyConfiguredStack(address: localAddress)
        var link = FakeNetworkLink(macAddress: localMAC)
        var receive = [UInt8](repeating: 0, count: 1_514)
        var transmit = [UInt8](repeating: 0, count: 1_514)
        var connection = TCPConnection(
            retryPolicy: TCPConnectionRetryPolicy(
                initialRetryTicks: 10,
                maximumRetryTicks: 40,
                maximumRetries: 3,
                timeWaitTicks: 20
            )
        )
        expect(
            connection.connect(
                localAddress: localAddress,
                localPort: 40_007,
                remoteAddress: peerAddress,
                remotePort: 7,
                initialSequenceNumber: 90,
                nowTicks: 50
            ) == .started,
            "stack TCP active open fixture rejected"
        )
        guard let action = connection.actionDue(nowTicks: 50) else {
            fail("stack TCP active SYN was not due")
        }
        let initialResolution = sendTCP(
            &stack,
            link: &link,
            action: action,
            connection: &connection,
            nowTicks: 50,
            transmit: &transmit
        )
        expect(initialResolution == .arpRequestSent(target: peerAddress),
               "unresolved TCP peer did not trigger ARP")
        expect(connection.actionDue(nowTicks: 50) == action,
               "TCP action was committed before the ARP-resolved frame existed")
        expectARPFrame(
            link.transmittedFrame,
            operation: .request,
            senderHardwareAddress: localMAC,
            senderProtocolAddress: localAddress,
            targetHardwareAddress: .zero,
            targetProtocolAddress: peerAddress,
            ethernetDestination: .broadcast
        )
        expect(
            sendTCP(
                &stack,
                link: &link,
                action: action,
                connection: &connection,
                nowTicks: 60,
                transmit: &transmit
            ) == .awaitingARP(target: peerAddress, retryAtTicks: 70),
            "TCP ARP request was not throttled"
        )

        link.inboundFrame = makeARPFrame(
            operation: .reply,
            senderHardwareAddress: peerMAC,
            senderProtocolAddress: peerAddress,
            targetHardwareAddress: localMAC,
            targetProtocolAddress: localAddress,
            ethernetDestination: localMAC
        )
        guard case .arpNeighborLearned = poll(
            &stack,
            link: &link,
            nowTicks: 61,
            receive: &receive,
            transmit: &transmit
        ) else {
            fail("TCP ARP reply did not resolve its peer")
        }

        var shortTransmit = [UInt8](repeating: 0, count: 59)
        expect(
            sendTCP(
                &stack,
                link: &link,
                action: action,
                connection: &connection,
                nowTicks: 62,
                transmit: &shortTransmit
            ) == .transmitScratchTooSmall(required: 60),
            "TCP SYN accepted undersized minimum Ethernet scratch"
        )
        expect(connection.actionDue(nowTicks: 62) == action,
               "undersized TCP scratch consumed the pending SYN")

        link.transmitResult = .timedOut
        expect(
            sendTCP(
                &stack,
                link: &link,
                action: action,
                connection: &connection,
                nowTicks: 63,
                transmit: &transmit
            ) == .transmitFailed(.timedOut),
            "failed TCP link submission was not surfaced"
        )
        expect(connection.actionDue(nowTicks: 63) == action,
               "failed TCP link submission advanced retry state")

        link.transmitResult = .sent
        let sent = sendTCP(
            &stack,
            link: &link,
            action: action,
            connection: &connection,
            nowTicks: 64,
            transmit: &transmit
        )
        guard case .sent(let byteCount) = sent, byteCount == 60 else {
            fail("resolved TCP SYN did not produce padded Ethernet frame")
        }
        expect(connection.actionDue(nowTicks: 64) == nil,
               "successful TCP send did not commit its connection action")
        expect(connection.actionDue(nowTicks: 74)?.isRetransmission == true,
               "successful TCP send did not arm its retransmission deadline")
        expectTCPFrame(
            link.transmittedFrame,
            sourceHardwareAddress: localMAC,
            destinationHardwareAddress: peerMAC,
            sourceAddress: localAddress,
            destinationAddress: peerAddress,
            expectedHeader: action.header,
            payload: []
        )
    }

    private static func drivesBoundedOnLinkTCPEchoAndGracefulClose() {
        let localAddress = IPv4Address(10, 40, 0, 10)
        let peerAddress = IPv4Address(10, 40, 0, 20)
        let remotePort: UInt16 = 40_007
        let policy = TCPConnectionRetryPolicy(
            initialRetryTicks: 10,
            maximumRetryTicks: 40,
            maximumRetries: 3,
            timeWaitTicks: 20
        )
        let configuration = IPv4NetworkConfiguration(
            address: localAddress,
            subnetMask: IPv4Address(255, 255, 255, 0),
            defaultRouter: nil,
            domainNameServer: nil
        )
        var responder = NetworkTCPResponder(retryPolicy: policy)
        responder.synchronize(configuration: configuration, nowTicks: 100)
        expect(responder.connection.phase == .listen,
               "TCP responder did not arm a listener for its interface")

        var application = [UInt8](repeating: 0, count: 512)
        let synHeader = TCPHeader(
            sourcePort: remotePort,
            destinationPort: 7,
            sequenceNumber: 700,
            acknowledgementNumber: 0,
            flags: .syn,
            windowSize: 512,
            options: TCPOptions(maximumSegmentSize: 512)
        )
        expect(
            deliverResponderSegment(
                &responder,
                sourceAddress: peerAddress,
                destinationAddress: localAddress,
                header: synHeader,
                payload: [],
                application: &application,
                nowTicks: 101
            ) == .responseQueued,
            "TCP responder did not queue SYN/ACK"
        )
        guard let synAcknowledgement = responder.actionDue(nowTicks: 101) else {
            fail("TCP responder SYN/ACK disappeared")
        }
        expect(synAcknowledgement.header.flags == .syn | .acknowledgement,
               "TCP responder SYN/ACK flags")
        expect(synAcknowledgement.header.acknowledgementNumber == 701,
               "TCP responder SYN/ACK cumulative sequence")
        responder.connection.noteTransmitted(
            action: synAcknowledgement,
            nowTicks: 101
        )
        let acknowledgment = TCPHeader(
            sourcePort: remotePort,
            destinationPort: 7,
            sequenceNumber: 701,
            acknowledgementNumber: 101,
            flags: .acknowledgement,
            windowSize: 512
        )
        expect(
            deliverResponderSegment(
                &responder,
                sourceAddress: peerAddress,
                destinationAddress: localAddress,
                header: acknowledgment,
                payload: [],
                application: &application,
                nowTicks: 102
            ) == .accepted,
            "TCP responder did not complete its passive handshake"
        )

        let request: [UInt8] = [1, 2, 3, 4, 5]
        let dataHeader = TCPHeader(
            sourcePort: remotePort,
            destinationPort: 7,
            sequenceNumber: 701,
            acknowledgementNumber: 101,
            flags: .acknowledgement | .push,
            windowSize: 512
        )
        expect(
            deliverResponderSegment(
                &responder,
                sourceAddress: peerAddress,
                destinationAddress: localAddress,
                header: dataHeader,
                payload: request,
                application: &application,
                nowTicks: 103
            ) == .echoQueued(byteCount: request.count),
            "TCP responder did not queue bounded application echo"
        )
        guard let echo = responder.actionDue(nowTicks: 103) else {
            fail("TCP responder echo action disappeared")
        }
        expect(echo.header.flags == .acknowledgement | .push,
               "TCP responder failed to piggyback its cumulative ACK")
        expect(echo.header.acknowledgementNumber == 706,
               "TCP responder echo ACK did not consume request")
        responder.connection.noteTransmitted(action: echo, nowTicks: 103)

        let finishHeader = TCPHeader(
            sourcePort: remotePort,
            destinationPort: 7,
            sequenceNumber: 706,
            acknowledgementNumber: 106,
            flags: .fin | .acknowledgement,
            windowSize: 512
        )
        expect(
            deliverResponderSegment(
                &responder,
                sourceAddress: peerAddress,
                destinationAddress: localAddress,
                header: finishHeader,
                payload: [],
                application: &application,
                nowTicks: 104
            ) == .peerClosing,
            "TCP responder did not coalesce a graceful FIN/ACK"
        )
        guard let finish = responder.actionDue(nowTicks: 104) else {
            fail("TCP responder FIN/ACK disappeared")
        }
        expect(finish.header.flags == .fin | .acknowledgement,
               "TCP responder graceful-close flags")
        expect(finish.header.acknowledgementNumber == 707,
               "TCP responder FIN acknowledgement")
        responder.connection.noteTransmitted(action: finish, nowTicks: 104)
        let finalAcknowledgement = TCPHeader(
            sourcePort: remotePort,
            destinationPort: 7,
            sequenceNumber: 707,
            acknowledgementNumber: 107,
            flags: .acknowledgement,
            windowSize: 512
        )
        expect(
            deliverResponderSegment(
                &responder,
                sourceAddress: peerAddress,
                destinationAddress: localAddress,
                header: finalAcknowledgement,
                payload: [],
                application: &application,
                nowTicks: 105
            ) == .closed,
            "TCP responder final ACK did not release its one connection"
        )
        responder.synchronize(configuration: configuration, nowTicks: 106)
        expect(responder.connection.phase == .listen,
               "TCP responder did not rearm after completed close")

        expect(
            deliverResponderSegment(
                &responder,
                sourceAddress: IPv4Address(10, 41, 0, 20),
                destinationAddress: localAddress,
                header: synHeader,
                payload: [],
                application: &application,
                nowTicks: 107
            ) == .ignored,
            "TCP responder accepted an off-link remote identity"
        )
        responder.synchronize(configuration: nil, nowTicks: 108)
        expect(responder.connection.phase == .closed,
               "TCP responder retained listener after DHCP address revocation")
    }

    private static func staticallyConfiguredStack(
        address: IPv4Address,
        router: IPv4Address? = nil,
        subnetMask: IPv4Address = IPv4Address(255, 255, 255, 0)
    ) -> IPv4PollingStack {
        var stack = IPv4PollingStack(
            hardwareAddress: localMAC,
            dhcpTransactionIdentifier: 0x0102_0304,
            timing: timing
        )
        stack.configureStatically(
            IPv4NetworkConfiguration(
                address: address,
                subnetMask: subnetMask,
                defaultRouter: router,
                domainNameServer: nil
            )
        )
        return stack
    }

    private static func poll(
        _ stack: inout IPv4PollingStack,
        link: inout FakeNetworkLink,
        nowTicks: UInt64,
        receive: inout [UInt8],
        transmit: inout [UInt8]
    ) -> IPv4PollingStackEvent {
        receive.withUnsafeMutableBytes { receiveBytes in
            transmit.withUnsafeMutableBytes { transmitBytes in
                stack.poll(
                    link: &link,
                    nowTicks: nowTicks,
                    receiveScratch: receiveBytes,
                    transmitScratch: transmitBytes
                )
            }
        }
    }

    private static func sendUDP(
        _ stack: inout IPv4PollingStack,
        link: inout FakeNetworkLink,
        destinationAddress: IPv4Address,
        sourcePort: UInt16,
        destinationPort: UInt16,
        payload: [UInt8],
        nowTicks: UInt64,
        transmit: inout [UInt8]
    ) -> IPv4UDPSendResult {
        transmit.withUnsafeMutableBytes { transmitBytes in
            payload.withUnsafeBytes { payloadBytes in
                stack.sendUDP(
                    link: &link,
                    destinationAddress: destinationAddress,
                    sourcePort: sourcePort,
                    destinationPort: destinationPort,
                    payload: payloadBytes,
                    nowTicks: nowTicks,
                    transmitScratch: transmitBytes
                )
            }
        }
    }

    private static func sendTCP(
        _ stack: inout IPv4PollingStack,
        link: inout FakeNetworkLink,
        action: TCPConnectionAction,
        connection: inout TCPConnection,
        nowTicks: UInt64,
        transmit: inout [UInt8]
    ) -> IPv4TCPSendResult {
        transmit.withUnsafeMutableBytes { output in
            stack.sendTCP(
                link: &link,
                action: action,
                connection: &connection,
                nowTicks: nowTicks,
                transmitScratch: output
            )
        }
    }

    private static func deliverResponderSegment(
        _ responder: inout NetworkTCPResponder,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        header: TCPHeader,
        payload: [UInt8],
        application: inout [UInt8],
        nowTicks: UInt64
    ) -> NetworkTCPResponderEvent {
        let frameBytes = makeTCPFrame(
            sourceHardwareAddress: peerMAC,
            destinationHardwareAddress: localMAC,
            sourceAddress: sourceAddress,
            destinationAddress: destinationAddress,
            header: header,
            payload: payload
        )
        return frameBytes.withUnsafeBytes { bytes in
            guard case .decoded(let frame) = EthernetIIFrameDecoder.decode(bytes),
                  case .decoded(let packet) = IPv4Decoder.decode(frame.payload),
                  case .decoded(let segment) = TCPDecoder.decode(
                      packet.payload,
                      sourceAddress: packet.header.source,
                      destinationAddress: packet.header.destination
                  )
            else {
                fail("TCP responder fixture failed wire decoding")
            }
            return application.withUnsafeMutableBytes { scratch in
                responder.receive(
                    IPv4InboundTCPSegment(
                        sourceAddress: sourceAddress,
                        destinationAddress: destinationAddress,
                        segment: segment
                    ),
                    nowTicks: nowTicks,
                    applicationScratch: scratch
                )
            }
        }
    }

    private static func makeDHCPReply(
        messageType: DHCPv4MessageType,
        transactionIdentifier: UInt32,
        clientHardwareAddress: MACAddress,
        offeredAddress: IPv4Address,
        serverIdentifier: IPv4Address?,
        subnetMask: IPv4Address? = nil,
        router: IPv4Address? = nil,
        domainNameServer: IPv4Address? = nil,
        leaseDurationSeconds: UInt32? = nil,
        relayAgentAddress: IPv4Address? = nil,
        renewalTimeSeconds: UInt32? = nil,
        rebindingTimeSeconds: UInt32? = nil
    ) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: 300)
        result[0] = 2
        result[1] = 1
        result[2] = 6
        withMutableBytes(&result) { output in
            expect(
                NetworkWire.writeUInt32BE(
                    transactionIdentifier,
                    to: output,
                    at: 4
                ),
                "DHCP reply transaction write"
            )
            expect(offeredAddress.encode(to: output, at: 16), "DHCP yiaddr")
            if let serverIdentifier {
                expect(serverIdentifier.encode(to: output, at: 20), "DHCP siaddr")
            }
            if let relayAgentAddress {
                expect(relayAgentAddress.encode(to: output, at: 24), "DHCP giaddr")
            }
            expect(clientHardwareAddress.encode(to: output, at: 28),
                   "DHCP chaddr")
            expect(NetworkWire.writeUInt32BE(0x6382_5363, to: output, at: 236),
                   "DHCP cookie")
        }
        var offset = 240
        appendOption(53, bytes: [messageType.rawValue], to: &result, at: &offset)
        if let serverIdentifier {
            appendAddressOption(54, serverIdentifier, to: &result, at: &offset)
        }
        if let subnetMask {
            appendAddressOption(1, subnetMask, to: &result, at: &offset)
        }
        if let router {
            appendAddressOption(3, router, to: &result, at: &offset)
        }
        if let domainNameServer {
            appendAddressOption(6, domainNameServer, to: &result, at: &offset)
        }
        if let leaseDurationSeconds {
            let bytes = [
                UInt8(truncatingIfNeeded: leaseDurationSeconds >> 24),
                UInt8(truncatingIfNeeded: leaseDurationSeconds >> 16),
                UInt8(truncatingIfNeeded: leaseDurationSeconds >> 8),
                UInt8(truncatingIfNeeded: leaseDurationSeconds),
            ]
            appendOption(51, bytes: bytes, to: &result, at: &offset)
        }
        if let renewalTimeSeconds {
            let bytes = [
                UInt8(truncatingIfNeeded: renewalTimeSeconds >> 24),
                UInt8(truncatingIfNeeded: renewalTimeSeconds >> 16),
                UInt8(truncatingIfNeeded: renewalTimeSeconds >> 8),
                UInt8(truncatingIfNeeded: renewalTimeSeconds),
            ]
            appendOption(58, bytes: bytes, to: &result, at: &offset)
        }
        if let rebindingTimeSeconds {
            let bytes = [
                UInt8(truncatingIfNeeded: rebindingTimeSeconds >> 24),
                UInt8(truncatingIfNeeded: rebindingTimeSeconds >> 16),
                UInt8(truncatingIfNeeded: rebindingTimeSeconds >> 8),
                UInt8(truncatingIfNeeded: rebindingTimeSeconds),
            ]
            appendOption(59, bytes: bytes, to: &result, at: &offset)
        }
        result[offset] = 255
        return result
    }

    private static func makeUDPFrame(
        sourceHardwareAddress: MACAddress,
        destinationHardwareAddress: MACAddress,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        sourcePort: UInt16,
        destinationPort: UInt16,
        payload: [UInt8]
    ) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 1_514)
        let udpByteCount = 8 + payload.count
        let ipByteCount = 20 + udpByteCount
        var frameByteCount = 0
        output.withUnsafeMutableBytes { bytes in
            guard let udpOutput = mutableView(bytes, offset: 34, count: udpByteCount),
                  let ipHeader = mutableView(bytes, offset: 14, count: 20)
            else {
                fail("UDP frame scratch slicing")
            }
            let udpResult = payload.withUnsafeBytes {
                UDPEncoder.encode(
                    sourceAddress: sourceAddress,
                    destinationAddress: destinationAddress,
                    sourcePort: sourcePort,
                    destinationPort: destinationPort,
                    payload: $0,
                    includeChecksum: true,
                    into: udpOutput
                )
            }
            guard case .encoded = udpResult else { fail("test UDP encode") }
            guard case .encoded = IPv4HeaderEncoder.encode(
                IPv4Header(
                    differentiatedServicesAndECN: 0,
                    identification: 1,
                    dontFragment: true,
                    timeToLive: 64,
                    protocolNumber: IPv4Protocol.udp,
                    source: sourceAddress,
                    destination: destinationAddress
                ),
                payloadByteCount: udpByteCount,
                into: ipHeader
            ) else {
                fail("test IPv4 encode")
            }
            guard let ipPacket = rawView(bytes, offset: 14, count: ipByteCount)
            else {
                fail("test IPv4 packet view")
            }
            guard case .encoded(let count) = EthernetIIFrameEncoder.encode(
                destination: destinationHardwareAddress,
                source: sourceHardwareAddress,
                etherType: .ipv4,
                payload: ipPacket,
                into: bytes
            ) else {
                fail("test Ethernet encode")
            }
            frameByteCount = count
        }
        return Array(output[0..<frameByteCount])
    }

    private static func makeTCPFrame(
        sourceHardwareAddress: MACAddress,
        destinationHardwareAddress: MACAddress,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        header: TCPHeader,
        payload: [UInt8]
    ) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 1_514)
        let tcpHeaderByteCount = 20
            + (header.options.maximumSegmentSize == nil ? 0 : 4)
        let tcpByteCount = tcpHeaderByteCount + payload.count
        let ipByteCount = 20 + tcpByteCount
        var frameByteCount = 0
        output.withUnsafeMutableBytes { bytes in
            guard let tcpOutput = mutableView(bytes, offset: 34, count: tcpByteCount),
                  let ipHeader = mutableView(bytes, offset: 14, count: 20)
            else {
                fail("TCP frame scratch slicing")
            }
            let encoded = payload.withUnsafeBytes {
                TCPEncoder.encode(
                    header,
                    sourceAddress: sourceAddress,
                    destinationAddress: destinationAddress,
                    payload: $0,
                    into: tcpOutput
                )
            }
            guard case .encoded = encoded else {
                fail("TCP frame fixture segment encoding failed")
            }
            guard case .encoded = IPv4HeaderEncoder.encode(
                IPv4Header(
                    differentiatedServicesAndECN: 0,
                    identification: 1,
                    dontFragment: true,
                    timeToLive: 64,
                    protocolNumber: IPv4Protocol.tcp,
                    source: sourceAddress,
                    destination: destinationAddress
                ),
                payloadByteCount: tcpByteCount,
                into: ipHeader
            ) else {
                fail("TCP frame fixture IPv4 encoding failed")
            }
            guard let ipPacket = rawView(bytes, offset: 14, count: ipByteCount),
                  case .encoded(let count) = EthernetIIFrameEncoder.encode(
                      destination: destinationHardwareAddress,
                      source: sourceHardwareAddress,
                      etherType: .ipv4,
                      payload: ipPacket,
                      into: bytes
                  )
            else {
                fail("TCP frame fixture Ethernet encoding failed")
            }
            frameByteCount = count
        }
        return Array(output[0..<frameByteCount])
    }

    private static func makeARPFrame(
        operation: ARPOperation,
        senderHardwareAddress: MACAddress,
        senderProtocolAddress: IPv4Address,
        targetHardwareAddress: MACAddress,
        targetProtocolAddress: IPv4Address,
        ethernetDestination: MACAddress
    ) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 60)
        var frameByteCount = 0
        output.withUnsafeMutableBytes { bytes in
            guard let arpOutput = mutableView(bytes, offset: 14, count: 28)
            else {
                fail("ARP frame scratch slicing")
            }
            guard case .encoded = ARPEthernetIPv4Encoder.encode(
                ARPEthernetIPv4Packet(
                    operation: operation,
                    senderHardwareAddress: senderHardwareAddress,
                    senderProtocolAddress: senderProtocolAddress,
                    targetHardwareAddress: targetHardwareAddress,
                    targetProtocolAddress: targetProtocolAddress
                ),
                into: arpOutput
            ) else {
                fail("test ARP encode")
            }
            guard let arpPacket = rawView(bytes, offset: 14, count: 28) else {
                fail("test ARP packet view")
            }
            guard case .encoded(let count) = EthernetIIFrameEncoder.encode(
                destination: ethernetDestination,
                source: senderHardwareAddress,
                etherType: .arp,
                payload: arpPacket,
                into: bytes
            ) else {
                fail("test ARP Ethernet encode")
            }
            frameByteCount = count
        }
        return Array(output[0..<frameByteCount])
    }

    private static func makeICMPEchoFrame(
        sourceHardwareAddress: MACAddress,
        destinationHardwareAddress: MACAddress,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        type: ICMPEchoType,
        identifier: UInt16,
        sequenceNumber: UInt16,
        payload: [UInt8]
    ) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 1_514)
        let icmpByteCount = 8 + payload.count
        let ipByteCount = 20 + icmpByteCount
        var frameByteCount = 0
        output.withUnsafeMutableBytes { bytes in
            guard let icmpOutput = mutableView(
                      bytes,
                      offset: 34,
                      count: icmpByteCount
                  ),
                  let ipHeader = mutableView(bytes, offset: 14, count: 20)
            else {
                fail("ICMP frame scratch slicing")
            }
            let icmpResult = payload.withUnsafeBytes {
                ICMPEchoEncoder.encode(
                    type: type,
                    identifier: identifier,
                    sequenceNumber: sequenceNumber,
                    payload: $0,
                    into: icmpOutput
                )
            }
            guard case .encoded = icmpResult else { fail("test ICMP encode") }
            guard case .encoded = IPv4HeaderEncoder.encode(
                IPv4Header(
                    differentiatedServicesAndECN: 0,
                    identification: 1,
                    dontFragment: true,
                    timeToLive: 64,
                    protocolNumber: IPv4Protocol.icmp,
                    source: sourceAddress,
                    destination: destinationAddress
                ),
                payloadByteCount: icmpByteCount,
                into: ipHeader
            ) else {
                fail("test ICMP IPv4 encode")
            }
            guard let ipPacket = rawView(bytes, offset: 14, count: ipByteCount)
            else {
                fail("test ICMP IPv4 view")
            }
            guard case .encoded(let count) = EthernetIIFrameEncoder.encode(
                destination: destinationHardwareAddress,
                source: sourceHardwareAddress,
                etherType: .ipv4,
                payload: ipPacket,
                into: bytes
            ) else {
                fail("test ICMP Ethernet encode")
            }
            frameByteCount = count
        }
        return Array(output[0..<frameByteCount])
    }

    private static func expectDHCPMaintenanceFrame(
        _ frameBytes: [UInt8],
        transactionIdentifier: UInt32,
        leasedAddress: IPv4Address,
        destinationAddress: IPv4Address,
        destinationHardwareAddress: MACAddress,
        broadcast: Bool
    ) {
        frameBytes.withUnsafeBytes { bytes in
            guard case .decoded(let frame) = EthernetIIFrameDecoder.decode(bytes),
                  frame.destination == destinationHardwareAddress,
                  frame.source == localMAC,
                  case .decoded(let packet) = IPv4Decoder.decode(frame.payload),
                  packet.header.source == leasedAddress,
                  packet.header.destination == destinationAddress,
                  case .decoded(let datagram) = UDPDecoder.decode(
                      packet.payload,
                      sourceAddress: packet.header.source,
                      destinationAddress: packet.header.destination
                  ),
                  datagram.sourcePort == 68,
                  datagram.destinationPort == 67,
                  NetworkWire.readUInt32BE(datagram.payload, at: 4)
                      == transactionIdentifier,
                  IPv4Address.decode(from: datagram.payload, at: 12)
                      == leasedAddress,
                  NetworkWire.readUInt16BE(datagram.payload, at: 10)
                      == (broadcast ? 0x8000 : 0),
                  optionByte(53, in: datagram.payload)
                      == DHCPv4MessageType.request.rawValue,
                  optionAddress(50, in: datagram.payload) == nil,
                  optionAddress(54, in: datagram.payload) == nil
            else {
                fail("DHCP lease-maintenance packet used an invalid envelope")
            }
        }
    }

    private static func expectDHCPFrame(
        _ frameBytes: [UInt8],
        messageType: DHCPv4MessageType,
        transactionIdentifier: UInt32,
        requestedAddress: IPv4Address?,
        serverIdentifier: IPv4Address?
    ) {
        frameBytes.withUnsafeBytes { bytes in
            guard case .decoded(let frame) = EthernetIIFrameDecoder.decode(bytes),
                  frame.destination == .broadcast,
                  frame.source == localMAC,
                  frame.etherType == .ipv4,
                  case .decoded(let packet) = IPv4Decoder.decode(frame.payload),
                  packet.header.source == .unspecified,
                  packet.header.destination == .limitedBroadcast,
                  case .decoded(let datagram) = UDPDecoder.decode(
                      packet.payload,
                      sourceAddress: packet.header.source,
                      destinationAddress: packet.header.destination
                  ),
                  datagram.sourcePort == 68,
                  datagram.destinationPort == 67,
                  let xid = NetworkWire.readUInt32BE(datagram.payload, at: 4),
                  xid == transactionIdentifier
            else {
                fail("invalid DHCP Ethernet/IPv4/UDP envelope")
            }
            expect(
                optionByte(53, in: datagram.payload) == messageType.rawValue,
                "DHCP message type changed"
            )
            expect(
                optionAddress(50, in: datagram.payload) == requestedAddress,
                "DHCP requested address option changed"
            )
            expect(
                optionAddress(54, in: datagram.payload) == serverIdentifier,
                "DHCP server identifier option changed"
            )
        }
    }

    private static func expectUDPFrame(
        _ frameBytes: [UInt8],
        sourceHardwareAddress: MACAddress,
        destinationHardwareAddress: MACAddress,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        sourcePort: UInt16,
        destinationPort: UInt16,
        payload: [UInt8]
    ) {
        frameBytes.withUnsafeBytes { bytes in
            guard case .decoded(let frame) = EthernetIIFrameDecoder.decode(bytes),
                  frame.source == sourceHardwareAddress,
                  frame.destination == destinationHardwareAddress,
                  case .decoded(let packet) = IPv4Decoder.decode(frame.payload),
                  packet.header.source == sourceAddress,
                  packet.header.destination == destinationAddress,
                  case .decoded(let datagram) = UDPDecoder.decode(
                      packet.payload,
                      sourceAddress: sourceAddress,
                      destinationAddress: destinationAddress
                  )
            else {
                fail("invalid UDP frame envelope")
            }
            expect(datagram.sourcePort == sourcePort, "UDP source port")
            expect(datagram.destinationPort == destinationPort,
                   "UDP destination port")
            expect(bytesEqual(datagram.payload, payload), "UDP payload")
            expect(datagram.checksumDisposition == .verified, "UDP checksum")
        }
    }

    private static func expectARPFrame(
        _ frameBytes: [UInt8],
        operation: ARPOperation,
        senderHardwareAddress: MACAddress,
        senderProtocolAddress: IPv4Address,
        targetHardwareAddress: MACAddress,
        targetProtocolAddress: IPv4Address,
        ethernetDestination: MACAddress
    ) {
        frameBytes.withUnsafeBytes { bytes in
            guard case .decoded(let frame) = EthernetIIFrameDecoder.decode(bytes),
                  frame.destination == ethernetDestination,
                  frame.source == senderHardwareAddress,
                  frame.etherType == .arp,
                  case .decoded(let packet) =
                      ARPEthernetIPv4Decoder.decode(frame.payload)
            else {
                fail("invalid ARP frame envelope")
            }
            expect(packet.operation == operation, "ARP operation")
            expect(packet.senderHardwareAddress == senderHardwareAddress,
                   "ARP sender hardware address")
            expect(packet.senderProtocolAddress == senderProtocolAddress,
                   "ARP sender protocol address")
            expect(packet.targetHardwareAddress == targetHardwareAddress,
                   "ARP target hardware address")
            expect(packet.targetProtocolAddress == targetProtocolAddress,
                   "ARP target protocol address")
        }
    }

    private static func expectICMPEchoFrame(
        _ frameBytes: [UInt8],
        sourceHardwareAddress: MACAddress,
        destinationHardwareAddress: MACAddress,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        type: ICMPEchoType,
        identifier: UInt16,
        sequenceNumber: UInt16,
        payload: [UInt8]
    ) {
        frameBytes.withUnsafeBytes { bytes in
            guard case .decoded(let frame) = EthernetIIFrameDecoder.decode(bytes),
                  frame.source == sourceHardwareAddress,
                  frame.destination == destinationHardwareAddress,
                  case .decoded(let packet) = IPv4Decoder.decode(frame.payload),
                  packet.header.source == sourceAddress,
                  packet.header.destination == destinationAddress,
                  case .decoded(let echo) = ICMPEchoDecoder.decode(packet.payload)
            else {
                fail("invalid ICMP echo frame envelope")
            }
            expect(echo.type == type, "ICMP echo type")
            expect(echo.identifier == identifier, "ICMP echo identifier")
            expect(echo.sequenceNumber == sequenceNumber, "ICMP echo sequence")
            expect(bytesEqual(echo.payload, payload), "ICMP echo payload")
        }
    }

    private static func expectTCPFrame(
        _ frameBytes: [UInt8],
        sourceHardwareAddress: MACAddress,
        destinationHardwareAddress: MACAddress,
        sourceAddress: IPv4Address,
        destinationAddress: IPv4Address,
        expectedHeader: TCPHeader,
        payload: [UInt8]
    ) {
        frameBytes.withUnsafeBytes { bytes in
            guard case .decoded(let frame) = EthernetIIFrameDecoder.decode(bytes),
                  frame.source == sourceHardwareAddress,
                  frame.destination == destinationHardwareAddress,
                  case .decoded(let packet) = IPv4Decoder.decode(frame.payload),
                  packet.header.protocolNumber == IPv4Protocol.tcp,
                  packet.header.source == sourceAddress,
                  packet.header.destination == destinationAddress,
                  case .decoded(let segment) = TCPDecoder.decode(
                      packet.payload,
                      sourceAddress: sourceAddress,
                      destinationAddress: destinationAddress
                  )
            else {
                fail("invalid TCP frame Ethernet/IPv4/pseudo-checksum envelope")
            }
            expect(segment.header == expectedHeader,
                   "outbound TCP frame semantic header")
            expect(bytesEqual(segment.payload, payload),
                   "outbound TCP frame payload")
        }
    }

    private static func appendAddressOption(
        _ code: UInt8,
        _ address: IPv4Address,
        to output: inout [UInt8],
        at offset: inout Int
    ) {
        appendOption(
            code,
            bytes: [address.octet0, address.octet1, address.octet2, address.octet3],
            to: &output,
            at: &offset
        )
    }

    private static func appendOption(
        _ code: UInt8,
        bytes: [UInt8],
        to output: inout [UInt8],
        at offset: inout Int
    ) {
        expect(offset + 2 + bytes.count < output.count, "test DHCP options fit")
        output[offset] = code
        output[offset + 1] = UInt8(bytes.count)
        var index = 0
        while index < bytes.count {
            output[offset + 2 + index] = bytes[index]
            index += 1
        }
        offset += 2 + bytes.count
    }

    private static func readOption(
        _ wantedCode: UInt8,
        from packet: [UInt8]
    ) -> [UInt8]? {
        var result: [UInt8]?
        packet.withUnsafeBytes { bytes in
            if let option = optionView(wantedCode, in: bytes) {
                result = Array(option)
            }
        }
        return result
    }

    private static func optionByte(
        _ wantedCode: UInt8,
        in packet: UnsafeRawBufferPointer
    ) -> UInt8? {
        guard let option = optionView(wantedCode, in: packet), option.count == 1
        else {
            return nil
        }
        return option[0]
    }

    private static func optionAddress(
        _ wantedCode: UInt8,
        in packet: UnsafeRawBufferPointer
    ) -> IPv4Address? {
        guard let option = optionView(wantedCode, in: packet), option.count == 4
        else {
            return nil
        }
        return IPv4Address.decode(from: option, at: 0)
    }

    private static func optionView(
        _ wantedCode: UInt8,
        in packet: UnsafeRawBufferPointer
    ) -> UnsafeRawBufferPointer? {
        var offset = 240
        while offset < packet.count {
            let code = packet[offset]
            offset += 1
            if code == 0 { continue }
            if code == 255 { return nil }
            guard offset < packet.count else { return nil }
            let length = Int(packet[offset])
            offset += 1
            guard let value = NetworkWire.view(
                      packet,
                      offset: offset,
                      count: length
                  )
            else {
                return nil
            }
            if code == wantedCode { return value }
            offset += length
        }
        return nil
    }

    private static func bytesEqual(
        _ borrowed: UnsafeRawBufferPointer,
        _ expected: [UInt8]
    ) -> Bool {
        guard borrowed.count == expected.count else { return false }
        var index = 0
        while index < expected.count {
            if borrowed[index] != expected[index] { return false }
            index += 1
        }
        return true
    }

    private static func mutableView(
        _ bytes: UnsafeMutableRawBufferPointer,
        offset: Int,
        count: Int
    ) -> UnsafeMutableRawBufferPointer? {
        guard NetworkWire.contains(bytes, offset: offset, count: count),
              let base = bytes.baseAddress
        else {
            return nil
        }
        return UnsafeMutableRawBufferPointer(
            start: base.advanced(by: offset),
            count: count
        )
    }

    private static func rawView(
        _ bytes: UnsafeMutableRawBufferPointer,
        offset: Int,
        count: Int
    ) -> UnsafeRawBufferPointer? {
        guard NetworkWire.contains(bytes, offset: offset, count: count),
              let base = bytes.baseAddress
        else {
            return nil
        }
        return UnsafeRawBufferPointer(
            start: base.advanced(by: offset),
            count: count
        )
    }

    private static func withMutableBytes(
        _ bytes: inout [UInt8],
        _ body: (UnsafeMutableRawBufferPointer) -> Void
    ) {
        bytes.withUnsafeMutableBytes(body)
    }

    private static func expectIdle(
        _ event: IPv4PollingStackEvent,
        _ message: String
    ) {
        guard case .idle = event else { fail(message) }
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

private struct FakeNetworkLink: NetworkLink {
    let macAddress: MACAddress
    var mtu: UInt16 = 1_500
    var linkState: NetworkLinkState = .up
    var inboundFrame: [UInt8]?
    var transmittedFrame: [UInt8] = []
    var transmitResult: NetworkLinkTransmitResult = .sent

    mutating func pollReceive(
        into output: UnsafeMutableRawBufferPointer
    ) -> NetworkLinkReceiveResult {
        guard let frame = inboundFrame else { return .noPacket }
        guard output.count >= frame.count else {
            return .outputTooSmall(requiredByteCount: frame.count)
        }
        var index = 0
        while index < frame.count {
            output[index] = frame[index]
            index += 1
        }
        inboundFrame = nil
        return .received(byteCount: frame.count)
    }

    mutating func transmit(
        _ frame: UnsafeRawBufferPointer
    ) -> NetworkLinkTransmitResult {
        transmittedFrame = Array(frame)
        return transmitResult
    }
}
