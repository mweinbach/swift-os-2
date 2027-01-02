import SwiftOSDriverCore

typealias QEMUNetworkLink = InterfaceNetworkLink<NetworkLinkAdapter<VirtIONetworkMMIODevice>>

private nonisolated(unsafe) var activeVirtIONetworkAllocation:
    ClassifiedPageAllocationToken?
private nonisolated(unsafe) var activeVirtIONetworkService:
    PollingNetworkService<QEMUNetworkLink>?
private nonisolated(unsafe) var activeVirtIONetworkDNSService:
    PollingDNSService?
private nonisolated(unsafe) var activeVirtIONetworkConsole: EarlyConsole?
private nonisolated(unsafe) var activeVirtIONetworkConfigurationReported = false

private nonisolated(unsafe) var activeVirtIONetworkHandle = DeviceHandle.invalid

/// Brings up the optional QEMU VirtIO Ethernet device chosen by the driver
/// manager. Network presence is not part of the boot contract.
private func activateQEMUVirtIONetwork(
    console: EarlyConsole,
    platform: Platform,
    handle: DeviceHandle,
    transportIndex: Int
) -> ProbeResult {
    guard activeVirtIONetworkAllocation == nil,
          activeVirtIONetworkService == nil
    else {
        return .declined
    }
    guard let description = platform.networkDeviceCandidate(at: transportIndex),
          description.controller == .virtioMMIOCandidate,
          description.dma.addressing == .directSystemPhysical,
          description.dma.coherency == .hardwareCoherent
    else {
        return .declined
    }

    let requiredCapabilities = PhysicalMemoryCapabilities.cpuAccessible
        .union(.deviceAccessible)
        .union(.cacheCoherent)
    let allocationResult = KernelMemoryRuntime.allocateClassifiedPages(
        ClassifiedPageAllocationConstraints(
            pageCount: VirtIONetworkBootstrapMemory.pageCount,
            requiredCapabilities: requiredCapabilities,
            domainSelection: .preferred(
                KernelMemoryRuntime.defaultSystemMemoryDomain,
                fallback: .disallowed
            )
        )
    )
    guard case .allocated(let allocation) = allocationResult else {
        console.write("SWIFTOS:VIRTIO_NET_MEMORY_UNAVAILABLE\n")
        return .failed
    }
    guard let workspace = VirtIONetworkBootstrapMemory(
              allocation: allocation,
              deviceBaseAddress: allocation.range.baseAddress,
              deviceAddressWidth: .bits64,
              coherency: .hardwareCoherent
          ), var device = VirtIONetworkMMIODevice(
              resource: description.registers,
              storage: workspace.storage
          )
    else {
        _ = KernelMemoryRuntime.releaseClassifiedPages(allocation)
        console.write("SWIFTOS:VIRTIO_NET_MEMORY_INVALID\n")
        return .failed
    }

    let initialization = device.initialize()
    guard initialization == .ready else {
        switch initialization {
        case .invalidState, .invalidPollLimit, .wrongDevice, .legacyTransport:
            _ = KernelMemoryRuntime.releaseClassifiedPages(allocation)
        case .ready:
            break
        case .deviceResetFailed, .missingRequiredFeature,
             .featureNegotiationFailed, .queueUnavailable,
             .invalidDeviceConfiguration:
            // Initialization may already have published one queue address.
            // Keep the allocator capability alive so memory potentially
            // retained by the device is never returned to another owner.
            activeVirtIONetworkAllocation = allocation
        }
        console.write("SWIFTOS:VIRTIO_NET_INIT_FAILED\n")
        return activeVirtIONetworkAllocation == nil ? .failed : .quarantined
    }

    let frequency = AArch64.counterFrequency
    guard frequency > 0, frequency <= UInt64.max / 300 else {
        activeVirtIONetworkAllocation = allocation
        console.write("SWIFTOS:VIRTIO_NET_CLOCK_INVALID\n")
        return .quarantined
    }
    let startTicks = AArch64.counterValue
    let packedMAC = NetworkBootCoordinator.packedMACAddress(device.macAddress)
    guard var service = NetworkBootCoordinator.makeService(
              link: QEMUNetworkLink(NetworkLinkAdapter(link: device, medium: .virtual)),
              receiveScratchAddress: workspace.receiveScratchAddress,
              transmitScratchAddress: workspace.transmitScratchAddress,
              scratchByteCount: workspace.scratchByteCount,
              counterFrequency: frequency,
              startTicks: startTicks,
              transactionEntropy: KernelSecurityRuntime.random().map {
                  UInt32(truncatingIfNeeded: $0)
              }
          )
    else {
        activeVirtIONetworkAllocation = allocation
        console.write("SWIFTOS:VIRTIO_NET_SERVICE_INVALID\n")
        return .quarantined
    }

    // The bounded bootstrap poll obtains an initial lease. The retained
    // service then stays live through the monitor, accelerated desktop, or
    // CPU0's EL0 timer hook so ARP, ICMP, and later DHCP work keep progressing.
    console.write("SWIFTOS:VIRTIO_NET_BOOT_POLLING\n")
    console.write("SWIFTOS:VIRTIO_NET_READY\n")
    console.write("SWIFTOS:VIRTIO_NET_MAC=")
    console.writeHex(packedMAC)
    console.write("\n")

    var clock = AArch64NetworkBootClock()
    let outcome = NetworkBootCoordinator.poll(
        service: &service,
        startTicks: startTicks,
        deadlineDeltaTicks: frequency * 3,
        linkDownPolicy: .fault,
        clock: &clock
    )

    activeVirtIONetworkAllocation = allocation
    activeVirtIONetworkService = service
    activeVirtIONetworkDNSService = PollingDNSService.runtime(
        counterFrequency: frequency
    )
    activeVirtIONetworkConsole = console
    activeVirtIONetworkHandle = handle
    switch outcome {
    case .configured:
        activeVirtIONetworkConfigurationReported = true
        console.write("SWIFTOS:DHCP_BOUND\n")
        if let configuration = service.networkConfiguration {
            console.write("SWIFTOS:VIRTIO_NET_IPV4=")
            console.writeHex(UInt64(configuration.address.rawValue))
            console.write("\n")
        }
    case .timedOut:
        console.write("SWIFTOS:DHCP_TIMEOUT\n")
    case .fault(let fault):
        activeVirtIONetworkService = nil
        activeVirtIONetworkDNSService = nil
        writeVirtIONetworkFault(fault, console: console)
        console.write("SWIFTOS:VIRTIO_NET_FAULT\n")
        return .quarantined
    }
    KernelDriverRuntime.attachNetwork(
        handle, address: packedMAC, medium: .virtual,
        resolver: { bytes, count, now, out in
            deliverResolverResult(startQEMUVirtIONetworkDNS(
                hostname: UnsafeRawBufferPointer(start: bytes, count: count), nowTicks: now
            ), to: out)
        }
    )
    KernelDriverRuntime.installService(
        swiftOSServiceQEMUVirtIONetwork, owner: .network,
        in: ServiceContext.cooperative.union(.timerInterrupt).union(.background)
    )
    return .bound
}

/// Copies a monitor-owned hostname into the persistent QEMU resolver. The
/// network frame is emitted only by CPU0's existing cooperative service pass.
private func startQEMUVirtIONetworkDNS(
    hostname: UnsafeRawBufferPointer,
    nowTicks: UInt64
) -> PollingDNSStartResult {
    guard var resolver = activeVirtIONetworkDNSService else {
        return .noNetworkConfiguration
    }
    let result = resolver.start(
        hostname: hostname,
        configuration: activeVirtIONetworkService?.networkConfiguration,
        nowTicks: nowTicks
    )
    activeVirtIONetworkDNSService = resolver
    return result
}

/// CPU0 exclusively owns the VirtIO network ring in every runtime mode.
/// Monitor work and the EL0 timer callback each perform one bounded packet
/// poll; secondary CPUs never mutate the retained DMA queues.
private func swiftOSServiceQEMUVirtIONetwork() {
    guard AArch64.logicalProcessorID == 0,
          var service = activeVirtIONetworkService
    else {
        return
    }

    let nowTicks = AArch64.counterValue
    var event = service.poll(nowTicks: nowTicks)
    var consumedByDNS = false
    if var resolver = activeVirtIONetworkDNSService {
        let outcome = resolver.receive(
            event,
            configuration: service.networkConfiguration,
            nowTicks: nowTicks
        )
        activeVirtIONetworkDNSService = resolver
        switch outcome {
        case .ignored:
            break
        case .resolved(let resolution):
            consumedByDNS = true
            if let console = activeVirtIONetworkConsole {
                console.write("SWIFTOS:DNS_RESOLVED=")
                console.writeHex(UInt64(resolution.address.rawValue))
                console.write("\n")
            }
        case .rejected:
            consumedByDNS = true
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_RESPONSE_REJECTED\n")
        case .timedOut:
            consumedByDNS = true
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_TIMEOUT\n")
        case .networkUnavailable:
            consumedByDNS = true
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_NETWORK_UNAVAILABLE\n")
        }
    }
    if !consumedByDNS,
       case .fault(let failure) = NetworkDatagramResponder.respond(
           to: event,
           using: &service,
           nowTicks: nowTicks
       ) {
        event = .transmitFailed(failure)
    }

    let hasIdleNetworkSlot: Bool
    switch event {
    case .idle, .packetIgnored, .arpNeighborLearned:
        hasIdleNetworkSlot = true
    default:
        hasIdleNetworkSlot = false
    }
    if hasIdleNetworkSlot,
       var resolver = activeVirtIONetworkDNSService {
        let outcome = resolver.poll(using: &service, nowTicks: nowTicks)
        activeVirtIONetworkDNSService = resolver
        switch outcome {
        case .idle, .sent, .arpRequestSent, .awaitingARP:
            break
        case .timedOut:
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_TIMEOUT\n")
        case .networkUnavailable:
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_NETWORK_UNAVAILABLE\n")
        case .noRoute:
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_NO_ROUTE\n")
        case .queryRejected:
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_QUERY_INVALID\n")
        case .transmitFailed(let failure):
            activeVirtIONetworkConsole?.write("SWIFTOS:DNS_TRANSMIT_FAILED\n")
            event = .transmitFailed(failure)
        }
    }
    if let fault = NetworkBootCoordinator.pollingFault(
        for: event,
        linkDownPolicy: .recoverable
    ) {
        activeVirtIONetworkService = nil
        activeVirtIONetworkDNSService = nil
        if let console = activeVirtIONetworkConsole {
            writeVirtIONetworkFault(fault, console: console)
            console.write("SWIFTOS:VIRTIO_NET_FAULT\n")
        }
        KernelDriverRuntime.removeService(owner: .network)
        KernelDriverRuntime.reportFault(activeVirtIONetworkHandle, quarantine: true)
        return
    }

    activeVirtIONetworkService = service
    if !activeVirtIONetworkConfigurationReported,
       let configuration = service.networkConfiguration,
       let console = activeVirtIONetworkConsole {
        activeVirtIONetworkConfigurationReported = true
        console.write("SWIFTOS:DHCP_BOUND\n")
        console.write("SWIFTOS:VIRTIO_NET_IPV4=")
        console.writeHex(UInt64(configuration.address.rawValue))
        console.write("\n")
    }
}

private func writeVirtIONetworkFault(
    _ fault: NetworkPollingFault,
    console: EarlyConsole
) {
    switch fault {
    case .device:
        console.write("SWIFTOS:VIRTIO_NET_DEVICE_FAULT\n")
    case .identity:
        console.write("SWIFTOS:VIRTIO_NET_IDENTITY_FAULT\n")
    case .scratch:
        console.write("SWIFTOS:VIRTIO_NET_SCRATCH_FAULT\n")
    case .transmitLinkDown:
        console.write("SWIFTOS:VIRTIO_NET_TX_LINK_DOWN\n")
    case .invalidTransmitFrame:
        console.write("SWIFTOS:VIRTIO_NET_TX_FRAME_INVALID\n")
    case .transmitTimeout:
        console.write("SWIFTOS:VIRTIO_NET_TX_TIMEOUT\n")
    case .transmitDevice:
        console.write("SWIFTOS:VIRTIO_NET_TX_DEVICE_FAULT\n")
    }
}

enum QEMUVirtIONetworkRuntime {
    static func attach(
        console: EarlyConsole,
        platform: Platform,
        handle: DeviceHandle,
        transportIndex: Int
    ) -> ProbeResult {
        activateQEMUVirtIONetwork(
            console: console, platform: platform,
            handle: handle, transportIndex: transportIndex
        )
    }

    static var statistics: NetworkStatistics? {
        activeVirtIONetworkService?.link.statistics
    }
}
