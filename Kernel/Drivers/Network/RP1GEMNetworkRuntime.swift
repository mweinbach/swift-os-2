private typealias RP1GEMBootPreparation = RP1GEMBoardPreparation<
    RP1GEMBoardMMIOAccess
>
private typealias RP1GEMBootBoard = RP1GEMBoardControl<
    RP1GEMBootPreparation,
    RP1GEMConfigurationMMIORegisterAccess
>
private typealias RP1GEMBootLink = CadenceGEMNetworkDevice<
    RP1GEMMMIORegisterAccess,
    RP1GEMSoftwareManagedDMAAccess,
    RP1GEMBootBoard
>

private enum RP1GEMNetworkBootPolicy {
    static let boardPreparationMaximumPollCount: UInt64 = 100_000_000
    /// At roughly two Clause 22 transactions per autonegotiation poll, this
    /// remains long enough for link training while independently bounding a
    /// stopped or unexpectedly fast architectural counter.
    static let deviceMaximumPollCount: UInt64 = 200_000
    static let hardwareWaitSeconds: UInt64 = 12
    /// RP1's 200-MHz SYS clock divided by 96 remains below Clause 22's
    /// 2.5-MHz MDC ceiling.
    static let mdcClockDividerEncoding: UInt8 = 5
    static let bootstrapDeadlineSeconds: UInt64 = 12
}

/// Owns the concrete Pi network link while exposing only board-neutral boot
/// and cooperative-service entry points to `KernelMain`.
enum RP1GEMNetworkRuntime {
    private nonisolated(unsafe) static var activeService:
        PollingNetworkService<RP1GEMBootLink>?
    private nonisolated(unsafe) static var dnsService: PollingDNSService?
    private nonisolated(unsafe) static var faulted = false
    private nonisolated(unsafe) static var console: EarlyConsole?
    private nonisolated(unsafe) static var reportedConfiguration = false
    private nonisolated(unsafe) static var bootstrapObservation:
        RP1GEMNetworkBootstrapPolicy?
    private nonisolated(unsafe) static var pendingPlatform: Platform?
    private nonisolated(unsafe) static var deferredActivation:
        PlatformDeferredActivationGate?
    private nonisolated(unsafe) static var deferredActivationReady = false

    static var hasDeferredBootstrap: Bool {
        deferredActivation != nil || deferredActivationReady
    }

    static var hasCooperativeWork: Bool {
        activeService != nil || deferredActivation != nil
            || deferredActivationReady
    }

    /// Starts an explicitly requested asynchronous lookup only when this
    /// board's live DHCP/static configuration includes a resolver address.
    static func startDNS(
        hostname: UnsafeRawBufferPointer,
        nowTicks: UInt64
    ) -> PollingDNSStartResult {
        guard var resolver = dnsService else {
            return .noNetworkConfiguration
        }
        let result = resolver.start(
            hostname: hostname,
            configuration: activeService?.networkConfiguration,
            nowTicks: nowTicks
        )
        dnsService = resolver
        return result
    }

    /// Records physical-network work for the cooperative monitor loop. No RP1
    /// MMIO is touched here, so HDMI presentation, USB gadget initialization,
    /// and the serial READY marker all precede potentially blocking PHY work.
    static func scheduleActivation(
        console: EarlyConsole,
        platform: Platform
    ) {
        guard case .raspberryPi5 = platform.kind,
              activeService == nil,
              pendingPlatform == nil,
              deferredActivation == nil,
              !deferredActivationReady,
              !faulted
        else {
            return
        }
        let frequency = AArch64.counterFrequency
        guard let gate = PlatformLocalObservationPolicy.makeGate(
                  counterFrequency: frequency
              )
        else {
            console.write("SWIFTOS:RP1_NET_DEFER_INVALID\n")
            return
        }

        self.console = console
        pendingPlatform = platform
        deferredActivation = gate
        console.write("SWIFTOS:RP1_NET_DEFERRED\n")
    }

    /// Binds RP1 GEM to the same polling IPv4 service used by QEMU. Every
    /// address comes from linker ownership plus the live boot FDT.
    private static func activate(console: EarlyConsole, platform: Platform) {
        guard activeService == nil, !faulted else { return }
        guard let description = platform.networkDeviceCandidate(at: 0),
              description.controller == .rp1GEM,
              description.dma.addressing == .translatedByParentBus,
              description.dma.coherency == .softwareManaged,
              case .rp1GEM(let boardResources)? = description.boardResources,
              boardResources.gemRegisters == description.registers
        else {
            console.write("SWIFTOS:RP1_NET_UNAVAILABLE\n")
            return
        }

        let workspaceRegion = KernelLinkerLayout.rp1GEMWorkspace
        guard workspaceRegion.length
                == RP1GEMBootstrapMemory.workspaceByteCount,
              let workspaceMapping = platform.networkDMAMapping(
                  forCandidateAt: 0,
                  cpuPhysicalAddress: workspaceRegion.start,
                  byteCount: workspaceRegion.length,
                  deviceAddressWidth: .bits32
              ), workspaceMapping.cpuPhysicalAddress == workspaceRegion.start,
              workspaceMapping.byteCount == workspaceRegion.length,
              workspaceMapping.deviceAddressWidth == .bits32,
              workspaceMapping.coherency == .softwareManaged,
              let workspace = RP1GEMBootstrapMemory(
                  cpuBaseAddress: workspaceRegion.start,
                  byteCount: workspaceRegion.length,
                  deviceBaseAddress: workspaceMapping.deviceAddress,
                  deviceAddressWidth: .bits32
              )
        else {
            console.write("SWIFTOS:RP1_NET_DMA_INVALID\n")
            return
        }

        guard let registers = RP1GEMMMIORegisterAccess(
                  resource: description.registers
              ), let statusRegisters = RP1GEMConfigurationMMIORegisterAccess(
                  resource: boardResources.ethernetConfigurationRegisters
              )
        else {
            console.write("SWIFTOS:RP1_NET_MMIO_INVALID\n")
            return
        }

        console.write("SWIFTOS:RP1_NET_PREPARING\n")
        var preparation = RP1GEMBootPreparation(
            resources: boardResources,
            access: RP1GEMBoardMMIOAccess()
        )
        let preparationResult = preparation.prepareRP1Ethernet(
            maximumPollCount:
                RP1GEMNetworkBootPolicy.boardPreparationMaximumPollCount
        )
        writeClockEnableDiagnostics(
            preparation.clockDiagnostics,
            console: console
        )
        switch preparationResult {
        case .ready:
            break
        case .timedOut:
            writeBoardPreparationDiagnostic(
                preparation.lastDiagnostic,
                console: console
            )
            console.write("SWIFTOS:RP1_NET_BOARD_TIMEOUT\n")
            return
        case .failed:
            writeBoardPreparationDiagnostic(
                preparation.lastDiagnostic,
                console: console
            )
            console.write("SWIFTOS:RP1_NET_BOARD_FAILED\n")
            return
        }

        let frequency = AArch64.counterFrequency
        guard frequency > 0,
              frequency <= UInt64.max / 300,
              RP1GEMNetworkBootPolicy.hardwareWaitSeconds
                <= UInt64.max / frequency,
              RP1GEMNetworkBootPolicy.bootstrapDeadlineSeconds
                <= UInt64.max / frequency
        else {
            console.write("SWIFTOS:RP1_NET_CLOCK_INVALID\n")
            return
        }

        let axiPipeline: CadenceGEMAXIPipelineConfiguration?
        if let requestedPipeline = boardResources.axiPipeline {
            guard let configuredPipeline = CadenceGEMAXIPipelineConfiguration(
                maximumOutstandingWrites:
                    requestedPipeline.maximumOutstandingWrites,
                maximumOutstandingReads:
                    requestedPipeline.maximumOutstandingReads,
                useWriteResponseFill:
                    requestedPipeline.useWriteResponseFill
            ) else {
                console.write("SWIFTOS:RP1_NET_AXI_INVALID\n")
                return
            }
            axiPipeline = configuredPipeline
        } else {
            axiPipeline = nil
        }

        guard let macAddress = CadenceGEMMACAddressSelector.select(
                  firmwareAddress: boardResources.localMACAddress,
                  registers: registers
              ), let phyAddress = UInt8(
                  exactly: boardResources.phy.clause22Address
              ), let configuration = CadenceGEMDeviceConfiguration(
                  macAddress: macAddress,
                  phyAddress: phyAddress,
                  mdcClockDividerEncoding:
                    RP1GEMNetworkBootPolicy.mdcClockDividerEncoding,
                  maximumPollCount:
                    RP1GEMNetworkBootPolicy.deviceMaximumPollCount,
                  maximumWaitTicks: frequency
                    * RP1GEMNetworkBootPolicy.hardwareWaitSeconds,
                  axiPipeline: axiPipeline
              )
        else {
            console.write("SWIFTOS:RP1_NET_IDENTITY_INVALID\n")
            return
        }

        let board = RP1GEMBootBoard(
            preparation: preparation,
            statusRegisters: statusRegisters
        )
        var device = RP1GEMBootLink(
            registers: registers,
            dma: RP1GEMSoftwareManagedDMAAccess(),
            board: board,
            storage: workspace.storage,
            configuration: configuration
        )
        console.write("SWIFTOS:RP1_NET_AUTONEGOTIATING\n")
        let initialization = device.initialize()
        guard initialization == .ready else {
            writeInitializationFailure(initialization, console: console)
            return
        }

        let startTicks = AArch64.counterValue
        guard let service = NetworkBootCoordinator.makeService(
                  link: device,
                  receiveScratchAddress: workspace.receiveScratchAddress,
                  transmitScratchAddress: workspace.transmitScratchAddress,
                  scratchByteCount: RP1GEMBootstrapMemory.scratchByteCount,
                  counterFrequency: frequency,
                  startTicks: startTicks
              ), let bootstrapObservation = RP1GEMNetworkBootstrapPolicy(
                  startedAtTicks: startTicks,
                  timeoutTicks: frequency
                      * RP1GEMNetworkBootPolicy.bootstrapDeadlineSeconds
              )
        else {
            console.write("SWIFTOS:RP1_NET_SERVICE_INVALID\n")
            return
        }

        console.write("SWIFTOS:RP1_NET_READY\n")
        console.write("SWIFTOS:RP1_NET_MAC=")
        console.writeHex(
            NetworkBootCoordinator.packedMACAddress(macAddress)
        )
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_BOOT_POLLING\n")
        // USB and SD share this CPU. Retain DHCP immediately and let its
        // existing bounded cooperative service advance one poll per pass;
        // missing network replies must not create a second twelve-second
        // blackout after PHY training has already occupied the boot CPU.
        Self.bootstrapObservation = bootstrapObservation
        retain(service, console: console, reported: false)
    }

    static func serviceOnce() {
        if deferredActivationReady {
            deferredActivationReady = false
            activatePendingPlatform()
            return
        }
        if var gate = deferredActivation {
            guard gate.poll(nowTicks: AArch64.counterValue) else {
                deferredActivation = gate
                return
            }
            deferredActivation = nil
            activatePendingPlatform()
            return
        }

        guard var service = activeService else { return }
        let nowTicks = AArch64.counterValue
        var event = service.poll(nowTicks: nowTicks)
        var consumedByDNS = false
        if var resolver = dnsService {
            let outcome = resolver.receive(
                event,
                configuration: service.networkConfiguration,
                nowTicks: nowTicks
            )
            dnsService = resolver
            switch outcome {
            case .ignored:
                break
            case .resolved(let resolution):
                consumedByDNS = true
                if let console {
                    console.write("SWIFTOS:DNS_RESOLVED=")
                    console.writeHex(UInt64(resolution.address.rawValue))
                    console.write("\n")
                }
            case .rejected:
                consumedByDNS = true
                console?.write("SWIFTOS:DNS_RESPONSE_REJECTED\n")
            case .timedOut:
                consumedByDNS = true
                console?.write("SWIFTOS:DNS_TIMEOUT\n")
            case .networkUnavailable:
                consumedByDNS = true
                console?.write("SWIFTOS:DNS_NETWORK_UNAVAILABLE\n")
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
           var resolver = dnsService {
            let outcome = resolver.poll(using: &service, nowTicks: nowTicks)
            dnsService = resolver
            switch outcome {
            case .idle, .sent, .arpRequestSent, .awaitingARP:
                break
            case .timedOut:
                console?.write("SWIFTOS:DNS_TIMEOUT\n")
            case .networkUnavailable:
                console?.write("SWIFTOS:DNS_NETWORK_UNAVAILABLE\n")
            case .noRoute:
                console?.write("SWIFTOS:DNS_NO_ROUTE\n")
            case .queryRejected:
                console?.write("SWIFTOS:DNS_QUERY_INVALID\n")
            case .transmitFailed(let failure):
                console?.write("SWIFTOS:DNS_TRANSMIT_FAILED\n")
                event = .transmitFailed(failure)
            }
        }
        if let pollingFault = NetworkBootCoordinator.pollingFault(
            for: event,
            linkDownPolicy: .recoverable
        ) {
            activeService = nil
            dnsService = nil
            bootstrapObservation = nil
            faulted = true
            if let console {
                writePollingFault(pollingFault, console: console)
            }
            return
        }

        activeService = service
        if var observation = bootstrapObservation {
            switch observation.observe(
                nowTicks: nowTicks,
                isConfigured: service.networkConfiguration != nil
            ) {
            case .waiting:
                bootstrapObservation = observation
            case .configured, .inactive:
                bootstrapObservation = nil
            case .timedOut:
                bootstrapObservation = nil
                console?.write("SWIFTOS:DHCP_TIMEOUT\n")
            }
        }
        if !reportedConfiguration,
           let network = service.networkConfiguration,
           let console {
            reportedConfiguration = true
            console.write("SWIFTOS:DHCP_BOUND\n")
            writeAddress(network.address, console: console)
        }
    }

    /// Advances only the shared local-observation deadline. The composite Pi
    /// scheduler uses this while storage performs its own pre-network stages;
    /// reaching the deadline records readiness but never starts PHY polling in
    /// the same pass.
    static func advanceDeferredGateWithoutStarting() {
        guard !deferredActivationReady,
              var gate = deferredActivation
        else { return }
        if gate.poll(nowTicks: AArch64.counterValue) {
            deferredActivation = nil
            deferredActivationReady = true
        } else {
            deferredActivation = gate
        }
    }

    static func armDeferredBootstrapObservation() {
        guard !deferredActivationReady,
              var gate = deferredActivation
        else { return }
        gate.arm(nowTicks: AArch64.counterValue)
        deferredActivation = gate
    }

    private static func activatePendingPlatform() {
        guard let platform = pendingPlatform,
              let console = self.console
        else {
            pendingPlatform = nil
            faulted = true
            return
        }
        pendingPlatform = nil
        console.write("SWIFTOS:RP1_NET_STARTING\n")
        activate(console: console, platform: platform)
    }

    private static func retain(
        _ service: PollingNetworkService<RP1GEMBootLink>,
        console: EarlyConsole,
        reported: Bool
    ) {
        activeService = service
        dnsService = PollingDNSService.runtime(
            counterFrequency: AArch64.counterFrequency
        )
        self.console = console
        reportedConfiguration = reported
    }

    private static func writeAddress(
        _ address: IPv4Address,
        console: EarlyConsole
    ) {
        console.write("SWIFTOS:RP1_NET_IPV4=")
        console.writeHex(UInt64(address.rawValue))
        console.write("\n")
    }

    private static func writeBoardPreparationDiagnostic(
        _ diagnostic: RP1GEMBoardPreparationDiagnostic?,
        console: EarlyConsole
    ) {
        guard let diagnostic else { return }
        console.write("SWIFTOS:RP1_NET_BOARD_STAGE=")
        console.writeHex(UInt64(diagnostic.stage.rawValue))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_BOARD_REGISTER=")
        console.writeHex(diagnostic.registerAddress)
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_BOARD_EXPECTED=")
        console.writeHex(diagnostic.expectedValue)
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_BOARD_OBSERVED=")
        console.writeHex(diagnostic.observedValue)
        console.write("\n")
    }

    private static func writeClockEnableDiagnostics(
        _ diagnostics: RP1GEMClockEnableDiagnostics,
        console: EarlyConsole
    ) {
        if let snapshot = diagnostics.system?.system {
            writeSystemClockSnapshot(snapshot, console: console)
        }
        writeClockEnableDiagnostic(diagnostics.system, console: console)
        writeClockEnableDiagnostic(diagnostics.ethernet, console: console)
        writeClockEnableDiagnostic(diagnostics.timestamp, console: console)
    }

    private static func writeClockEnableDiagnostic(
        _ diagnostic: RP1GEMClockEnableDiagnostic?,
        console: EarlyConsole
    ) {
        guard let diagnostic else { return }
        console.write("SWIFTOS:RP1_NET_CLOCK_STAGE=")
        console.writeHex(UInt64(diagnostic.stage.rawValue))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_METHOD=")
        console.writeHex(UInt64(diagnostic.method.rawValue))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_RESULT=")
        console.writeHex(UInt64(diagnostic.result.rawValue))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_INITIAL=")
        console.writeHex(UInt64(diagnostic.initialControl))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_ALIAS_INITIAL=")
        console.writeHex(UInt64(diagnostic.initialSetAlias))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_ALIAS_DRAIN=")
        console.writeHex(UInt64(diagnostic.atomicDrain))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_FINAL=")
        console.writeHex(UInt64(diagnostic.finalControl))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_POLLS=")
        console.writeHex(diagnostic.pollCount)
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_ELAPSED_TICKS=")
        console.writeHex(diagnostic.elapsedTicks)
        console.write("\n")
    }

    private static func writeSystemClockSnapshot(
        _ snapshot: RP1GEMSystemClockSnapshot,
        console: EarlyConsole
    ) {
        console.write("SWIFTOS:RP1_NET_CLOCK_SYS_CTRL=")
        console.writeHex(UInt64(snapshot.control))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_SYS_DIV_INT=")
        console.writeHex(UInt64(snapshot.dividerInteger))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_SYS_SEL=")
        console.writeHex(UInt64(snapshot.selection))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_PLL_SYS_CS=")
        console.writeHex(UInt64(snapshot.pllControlStatus))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_PLL_SYS_PWR=")
        console.writeHex(UInt64(snapshot.pllPower))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_PLL_SYS_PRIM=")
        console.writeHex(UInt64(snapshot.pllPrimary))
        console.write("\n")
        console.write("SWIFTOS:RP1_NET_CLOCK_PLL_SYS_SEC=")
        console.writeHex(UInt64(snapshot.pllSecondary))
        console.write("\n")
    }

    private static func writeInitializationFailure(
        _ result: CadenceGEMInitializationResult,
        console: EarlyConsole
    ) {
        switch result {
        case .ready:
            return
        case .invalidState:
            console.write("SWIFTOS:RP1_NET_INIT_STATE_INVALID\n")
        case .boardPreparationTimedOut:
            console.write("SWIFTOS:RP1_NET_INIT_BOARD_TIMEOUT\n")
        case .boardPreparationFailed:
            console.write("SWIFTOS:RP1_NET_INIT_BOARD_FAILED\n")
        case .dmaCacheMaintenanceFailed:
            console.write("SWIFTOS:RP1_NET_INIT_DMA_FAILED\n")
        case .mdioTimedOut:
            console.write("SWIFTOS:RP1_NET_INIT_MDIO_TIMEOUT\n")
        case .phyNotFound(let identifier1, let identifier2):
            console.write("SWIFTOS:RP1_NET_INIT_PHY_NOT_FOUND=")
            console.writeHex(UInt64(identifier1))
            console.write(":")
            console.writeHex(UInt64(identifier2))
            console.write("\n")
        case .phyAutonegotiationTimedOut:
            console.write("SWIFTOS:RP1_NET_INIT_AUTONEG_TIMEOUT\n")
        case .linkModeUnavailable:
            console.write("SWIFTOS:RP1_NET_INIT_LINK_MODE_INVALID\n")
        }
    }

    private static func writePollingFault(
        _ pollingFault: NetworkPollingFault,
        console: EarlyConsole
    ) {
        switch pollingFault {
        case .device:
            console.write("SWIFTOS:RP1_NET_DEVICE_FAULT\n")
        case .identity:
            console.write("SWIFTOS:RP1_NET_IDENTITY_FAULT\n")
        case .scratch:
            console.write("SWIFTOS:RP1_NET_SCRATCH_FAULT\n")
        case .transmitLinkDown:
            console.write("SWIFTOS:RP1_NET_TX_LINK_DOWN\n")
        case .invalidTransmitFrame:
            console.write("SWIFTOS:RP1_NET_TX_FRAME_INVALID\n")
        case .transmitTimeout:
            console.write("SWIFTOS:RP1_NET_TX_TIMEOUT\n")
        case .transmitDevice:
            console.write("SWIFTOS:RP1_NET_TX_DEVICE_FAULT\n")
        }
    }
}
