@main
struct PollingNetworkServiceTests {
    static func main() {
        ownsLinkAndDrivesBoundedDHCPWork()
        rejectsUnsafeScratchLayouts()
        ownsBoundedTCPListenerOnlyAfterAddressConfiguration()
        echoesOnlyBoundedOnLinkUDPRequests()
        print("Polling network service: 4 groups passed")
    }

    private static func ownsLinkAndDrivesBoundedDHCPWork() {
        var receive = [UInt8](repeating: 0, count: 2_048)
        var transmit = [UInt8](repeating: 0, count: 2_048)
        receive.withUnsafeMutableBytes { receiveBytes in
            transmit.withUnsafeMutableBytes { transmitBytes in
                guard let receiveBase = receiveBytes.baseAddress,
                      let transmitBase = transmitBytes.baseAddress,
                      var service = PollingNetworkService(
                          link: TestLink(),
                          receiveScratchAddress: UInt64(
                              UInt(bitPattern: receiveBase)
                          ),
                          transmitScratchAddress: UInt64(
                              UInt(bitPattern: transmitBase)
                          ),
                          scratchByteCount: 2_048,
                          dhcpTransactionIdentifier: 0x1234_5678,
                          timing: IPv4PollingStackTiming(
                              arpEntryLifetimeTicks: 1_000,
                              arpProbeIntervalTicks: 10,
                              dhcpRetryPolicy: DHCPv4RetryPolicy(
                                  initialRetryTicks: 10,
                                  maximumRetryTicks: 40
                              )
                          ),
                          startAtTicks: 100
                      )
                else { fail("valid polling service was rejected") }

                guard case .dhcpDiscoverSent = service.poll(nowTicks: 100)
                else { fail("service did not drive DHCP deadline") }
                expect(
                    service.link.transmittedFrame.count
                        == EthernetIIProtocol.headerByteCount
                            + IPv4Protocol.headerByteCount
                            + UDPProtocol.headerByteCount
                            + 300,
                    "service transmitted an unexpected DHCP frame size"
                )
                expect(
                    service.networkConfiguration == nil,
                    "service configured an address without a lease"
                )
            }
        }
    }

    private static func rejectsUnsafeScratchLayouts() {
        var bytes = [UInt8](repeating: 0, count: 4_096)
        bytes.withUnsafeMutableBytes { storage in
            guard let base = storage.baseAddress else {
                fail("test storage has no base")
            }
            let address = UInt64(UInt(bitPattern: base))
            let timing = IPv4PollingStackTiming(
                arpEntryLifetimeTicks: 1,
                arpProbeIntervalTicks: 1,
                dhcpRetryPolicy: DHCPv4RetryPolicy(
                    initialRetryTicks: 1,
                    maximumRetryTicks: 1
                )
            )
            expect(
                PollingNetworkService(
                    link: TestLink(),
                    receiveScratchAddress: address,
                    transmitScratchAddress: address + 1_024,
                    scratchByteCount: 1_024,
                    dhcpTransactionIdentifier: 1,
                    timing: timing,
                    startAtTicks: 0
                ) == nil,
                "undersized and overlapping scratch was accepted"
            )
            expect(
                PollingNetworkService(
                    link: TestLink(),
                    receiveScratchAddress: address,
                    transmitScratchAddress: address + 2_048,
                    scratchByteCount: 2_048,
                    dhcpTransactionIdentifier: 1,
                    timing: timing,
                    startAtTicks: 0
                ) != nil,
                "disjoint scratch was rejected"
            )
        }
    }

    private static func ownsBoundedTCPListenerOnlyAfterAddressConfiguration() {
        let address = IPv4Address(192, 0, 2, 10)
        var receive = [UInt8](repeating: 0, count: 2_048)
        var transmit = [UInt8](repeating: 0, count: 2_048)
        receive.withUnsafeMutableBytes { receiveBytes in
            transmit.withUnsafeMutableBytes { transmitBytes in
                guard let receiveBase = receiveBytes.baseAddress,
                      let transmitBase = transmitBytes.baseAddress,
                      var service = PollingNetworkService(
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
                else { fail("TCP polling service was rejected") }

                expect(
                    service.tcpResponder.connection.phase == .closed,
                    "TCP listener opened before the interface had an address"
                )
                service.configureStatically(
                    IPv4NetworkConfiguration(
                        address: address,
                        subnetMask: IPv4Address(255, 255, 255, 0),
                        defaultRouter: nil,
                        domainNameServer: nil
                    )
                )
                guard case .idle = service.poll(nowTicks: 1) else {
                    fail("idle TCP listener performed unexpected network work")
                }
                expect(
                    service.tcpResponder.connection.phase == .listen,
                    "configured interface did not own its TCP listener"
                )
                expect(
                    service.tcpResponder.connection.localAddress == address
                        && service.tcpResponder.connection.localPort == 7,
                    "TCP listener was not pinned to the configured endpoint"
                )
                expect(
                    service.tcpResponder.retryPolicy.initialRetryTicks == 25
                        && service.tcpResponder.retryPolicy.maximumRetries == 4,
                    "TCP retry policy escaped its real-counter bounds"
                )
            }
        }
    }

    private static func echoesOnlyBoundedOnLinkUDPRequests() {
        let localAddress = IPv4Address(192, 0, 2, 10)
        let peerAddress = IPv4Address(192, 0, 2, 20)
        let peerMAC = MACAddress(0x02, 0, 0, 0, 0, 2)
        let localMAC = MACAddress(0x02, 0, 0, 0, 0, 1)
        let request = makeARPRequest(
            sourceAddress: peerAddress,
            sourceHardwareAddress: peerMAC,
            targetAddress: localAddress
        )
        var receive = [UInt8](repeating: 0, count: 2_048)
        var transmit = [UInt8](repeating: 0, count: 2_048)
        receive.withUnsafeMutableBytes { receiveBytes in
            transmit.withUnsafeMutableBytes { transmitBytes in
                guard let receiveBase = receiveBytes.baseAddress,
                      let transmitBase = transmitBytes.baseAddress,
                      var service = PollingNetworkService(
                          link: TestLink(inboundFrame: request),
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
                              )
                          ),
                          startAtTicks: 0
                      )
                else { fail("UDP diagnostic service was rejected") }

                service.configureStatically(
                    IPv4NetworkConfiguration(
                        address: localAddress,
                        subnetMask: IPv4Address(255, 255, 255, 0),
                        defaultRouter: nil,
                        domainNameServer: nil
                    )
                )
                guard case .arpReplySent(peerAddress)
                        = service.poll(nowTicks: 1)
                else { fail("UDP diagnostic peer was not learned through ARP") }

                let payload: [UInt8] = [0x53, 0x57, 0x4f, 0x53]
                payload.withUnsafeBytes { bytes in
                    let valid = IPv4InboundUDPDatagram(
                        sourceAddress: peerAddress,
                        destinationAddress: localAddress,
                        sourcePort: 40_001,
                        destinationPort: NetworkDatagramResponder.echoPort,
                        payload: bytes
                    )
                    guard case .replied = NetworkDatagramResponder.respond(
                        to: .udpDatagram(valid),
                        using: &service,
                        nowTicks: 2
                    )
                    else { fail("valid local UDP echo request was dropped") }

                    let emitted = service.link.transmittedFrame
                    emitted.withUnsafeBytes { frameBytes in
                        guard case .decoded(let frame)
                                = EthernetIIFrameDecoder.decode(frameBytes),
                              frame.source == localMAC,
                              frame.destination == peerMAC,
                              case .decoded(let packet)
                                = IPv4Decoder.decode(frame.payload),
                              packet.header.source == localAddress,
                              packet.header.destination == peerAddress,
                              case .decoded(let datagram) = UDPDecoder.decode(
                                  packet.payload,
                                  sourceAddress: localAddress,
                                  destinationAddress: peerAddress
                              ),
                              datagram.sourcePort
                                == NetworkDatagramResponder.echoPort,
                              datagram.destinationPort == 40_001,
                              datagram.checksumDisposition == .verified,
                              Array(datagram.payload) == payload
                        else { fail("UDP echo changed its envelope or payload") }
                    }

                    let invalid: [IPv4InboundUDPDatagram] = [
                        IPv4InboundUDPDatagram(
                            sourceAddress: peerAddress,
                            destinationAddress: localAddress,
                            sourcePort: 0,
                            destinationPort: 7,
                            payload: bytes
                        ),
                        IPv4InboundUDPDatagram(
                            sourceAddress: IPv4Address(198, 51, 100, 2),
                            destinationAddress: localAddress,
                            sourcePort: 40_001,
                            destinationPort: 7,
                            payload: bytes
                        ),
                        IPv4InboundUDPDatagram(
                            sourceAddress: peerAddress,
                            destinationAddress: IPv4Address(
                                255, 255, 255, 255
                            ),
                            sourcePort: 40_001,
                            destinationPort: 7,
                            payload: bytes
                        ),
                        IPv4InboundUDPDatagram(
                            sourceAddress: peerAddress,
                            destinationAddress: localAddress,
                            sourcePort: 40_001,
                            destinationPort: 8,
                            payload: bytes
                        ),
                    ]
                    for candidate in invalid {
                        expect(
                            NetworkDatagramResponder.respond(
                                to: .udpDatagram(candidate),
                                using: &service,
                                nowTicks: 3
                            ) == .ignored,
                            "unsafe or unrelated UDP request was reflected"
                        )
                        expect(
                            service.link.transmittedFrame == emitted,
                            "rejected UDP request emitted a network frame"
                        )
                    }
                }

                let oversized = [UInt8](
                    repeating: 0,
                    count: NetworkDatagramResponder.maximumEchoPayloadByteCount
                        + 1
                )
                oversized.withUnsafeBytes { bytes in
                    let invalid = IPv4InboundUDPDatagram(
                        sourceAddress: peerAddress,
                        destinationAddress: localAddress,
                        sourcePort: 40_001,
                        destinationPort: NetworkDatagramResponder.echoPort,
                        payload: bytes
                    )
                    expect(
                        NetworkDatagramResponder.respond(
                            to: .udpDatagram(invalid),
                            using: &service,
                            nowTicks: 4
                        ) == .ignored,
                        "oversized UDP request bypassed the reflection bound"
                    )
                }
            }
        }
    }

    private static func makeARPRequest(
        sourceAddress: IPv4Address,
        sourceHardwareAddress: MACAddress,
        targetAddress: IPv4Address
    ) -> [UInt8] {
        var packet = [UInt8](
            repeating: 0,
            count: ARPEthernetIPv4Protocol.packetByteCount
        )
        packet.withUnsafeMutableBytes { bytes in
            guard case .encoded = ARPEthernetIPv4Encoder.encode(
                ARPEthernetIPv4Packet(
                    operation: .request,
                    senderHardwareAddress: sourceHardwareAddress,
                    senderProtocolAddress: sourceAddress,
                    targetHardwareAddress: .zero,
                    targetProtocolAddress: targetAddress
                ),
                into: bytes
            ) else { fail("ARP diagnostic packet was rejected") }
        }

        var frame = [UInt8](
            repeating: 0,
            count: EthernetIIProtocol.minimumFrameByteCountWithoutFCS
        )
        packet.withUnsafeBytes { payload in
            frame.withUnsafeMutableBytes { output in
                guard case .encoded = EthernetIIFrameEncoder.encode(
                    destination: .broadcast,
                    source: sourceHardwareAddress,
                    etherType: .arp,
                    payload: payload,
                    into: output
                ) else { fail("ARP diagnostic frame was rejected") }
            }
        }
        return frame
    }

    private struct TestLink: NetworkLink {
        let macAddress = MACAddress(0x02, 0, 0, 0, 0, 1)
        let mtu: UInt16 = 1_500
        var linkState: NetworkLinkState { .up }
        var inboundFrame: [UInt8] = []
        private(set) var transmittedFrame: [UInt8] = []

        mutating func pollReceive(
            into output: UnsafeMutableRawBufferPointer
        ) -> NetworkLinkReceiveResult {
            guard !inboundFrame.isEmpty else { return .noPacket }
            guard output.count >= inboundFrame.count else {
                return .outputTooSmall(requiredByteCount: inboundFrame.count)
            }
            let count = inboundFrame.count
            var index = 0
            while index < count {
                output[index] = inboundFrame[index]
                index += 1
            }
            inboundFrame.removeAll(keepingCapacity: true)
            return .received(byteCount: count)
        }

        mutating func transmit(
            _ frame: UnsafeRawBufferPointer
        ) -> NetworkLinkTransmitResult {
            transmittedFrame = Array(frame)
            return .sent
        }
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: StaticString
    ) {
        if !condition() { fail(message) }
    }

    private static func fail(_ message: StaticString) -> Never {
        print("FAIL:", message)
        fatalError()
    }
}
