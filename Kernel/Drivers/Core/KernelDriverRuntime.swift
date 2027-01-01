import SwiftOSDriverCore
import SwiftOSFirmware

enum KernelServiceOwner: UInt16 {
    case input = 1
    case network
    case board
}

/// Starts a DNS lookup for the hostname bytes and stores a
/// `PollingDNSStartResult` through the last argument.
typealias KernelResolverHook = @convention(c) (UnsafeRawPointer, Int, UInt64, UnsafeMutableRawPointer) -> Void

func deliverResolverResult(_ result: PollingDNSStartResult, to out: UnsafeMutableRawPointer) {
    out.storeBytes(of: result, as: PollingDNSStartResult.self)
}

/// Kernel-owned instance of the driver core. CPU0 builds it during boot and
/// remains its only mutator.
enum KernelDriverRuntime {
    private static let deviceCapacity = 96
    private static let driverCapacity = 24

    private nonisolated(unsafe) static var registryPointer: UnsafeMutablePointer<DeviceRegistry>?
    private nonisolated(unsafe) static var manager: DriverManager?
    private nonisolated(unsafe) static var interfaces: NetworkInterfaceTable?
    private nonisolated(unsafe) static var services = ServiceHookTable()
    private nonisolated(unsafe) static var resolver: KernelResolverHook?
    private nonisolated(unsafe) static var bootPlatform: Platform?
    private nonisolated(unsafe) static var bootConsole: EarlyConsole?
    private nonisolated(unsafe) static var deferredNetwork = DeviceHandle.invalid
    private nonisolated(unsafe) static var deferredStorage = DeviceHandle.invalid

    // MARK: Setup

    private static func allocate<T>(_ count: Int) -> UnsafeMutableBufferPointer<T>? {
        let bytes = UInt64(MemoryLayout<T>.stride * count)
        let pages = (bytes + 4095) / 4096
        guard case .allocated(let range) = KernelMemoryRuntime.allocatePages(pageCount: pages),
              let base = UnsafeMutableRawPointer(bitPattern: UInt(range.baseAddress))
        else { return nil }
        return UnsafeMutableBufferPointer(start: base.bindMemory(to: T.self, capacity: count), count: count)
    }

    /// Enumerates hardware and binds every available driver.
    static func start(console: EarlyConsole, platform: Platform) {
        guard bootPlatform == nil else { return }
        bootPlatform = platform
        bootConsole = console
        if platform.policy.defersDriverActivation {
            // Board services must work even if the registry cannot be allocated.
            resolver = { bytes, count, now, out in
                deliverResolverResult(RP1GEMNetworkRuntime.startDNS(
                    hostname: UnsafeRawBufferPointer(start: bytes, count: count), nowTicks: now
                ), to: out)
            }
        }
        let header: UnsafeMutableBufferPointer<DeviceRegistry>? = allocate(1)
        let deviceStorage: UnsafeMutableBufferPointer<DeviceRecord>? = allocate(deviceCapacity)
        let driverStorage: UnsafeMutableBufferPointer<DriverDescriptor>? = allocate(driverCapacity)
        let linkStorage: UnsafeMutableBufferPointer<NetworkInterfaceEntry>? = allocate(8)
        guard let header, let devices = deviceStorage,
              let drivers = driverStorage, let links = linkStorage,
              let registry = header.baseAddress
        else {
            console.write("SWIFTOS:DRIVERS_UNAVAILABLE\n")
            return
        }
        registry.initialize(to: DeviceRegistry(storage: devices))
        registryPointer = registry
        interfaces = NetworkInterfaceTable(storage: links)

        enumerateCore(platform, into: &registry.pointee)
        KernelSecurityRuntime.discover(platform: platform, into: &registry.pointee)
        var table = DriverManager(registry: registry, driverStorage: drivers)
        installCoreDrivers(into: &table)
        KernelSecurityRuntime.installDrivers(into: &table)

        switch platform.kind {
        case .qemuVirt:
            enumerateVirtIO(platform, into: &registry.pointee)
            installVirtIODrivers(into: &table)
        case .raspberryPi5:
            enumerateRaspberryPi(platform, into: &registry.pointee)
            installRaspberryPiDrivers(into: &table)
        }

        let report = table.bindAll()
        manager = table
        if QEMUVirtIOInputRuntime.finishActivation(console: console) {
            installService(swiftOSServiceQEMUVirtIOInput, owner: .input, in: .cooperative)
        }
        KernelSecurityRuntime.report(to: console)
        console.write("SWIFTOS:DRIVERS_BOUND=")
        console.writeHex(UInt64(report.bound))
        console.write("\n")
    }

    static func descriptor(_ handle: DeviceHandle) -> DeviceDescriptor? {
        registryPointer?.pointee.descriptor(handle)
    }

    // MARK: Enumeration

    private static func range(_ r: DeviceResource) -> MMIORange {
        MMIORange(base: r.baseAddress, length: r.length)
    }

    private static func resource(_ d: DeviceDescriptor) -> DeviceResource {
        DeviceResource(baseAddress: d.registers.base, length: d.registers.length)
    }

    private static func trigger(_ t: PlatformInterruptTrigger) -> InterruptTrigger {
        switch t {
        case .edgeRising: return .edgeRising
        case .edgeFalling: return .edgeFalling
        case .levelHigh: return .levelHigh
        case .levelLow: return .levelLow
        }
    }

    private static func route(_ i: PlatformGICInterrupt?) -> InterruptRoute {
        guard let i, let id = i.architecturalInterruptID else { return InterruptRoute() }
        return InterruptRoute(domain: .system, number: id, trigger: trigger(i.trigger))
    }

    private static func enumerateCore(_ platform: Platform, into registry: inout DeviceRegistry) {
        registry.register(HardwareCatalog.classified(DeviceDescriptor(
            identity: .named(.deviceTree, "arm,pl011"), registers: range(platform.serial)
        )))
        switch platform.interruptController {
        case let .gicV3(distributor, redistributor):
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .named(.deviceTree, "arm,gic-v3"),
                registers: range(distributor), auxiliaryRegisters: range(redistributor)
            )))
        case let .gicV2(distributor, cpu):
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .named(.deviceTree, platform.kind == .raspberryPi5 ? "arm,gic-400" : "arm,cortex-a15-gic"),
                registers: range(distributor), auxiliaryRegisters: range(cpu)
            )))
        }
        registry.register(HardwareCatalog.classified(DeviceDescriptor(
            identity: .named(.deviceTree, "arm,armv8-timer"),
            interrupt: route(platform.nonSecurePhysicalTimerInterrupt)
        )))
        if platform.firmwareCallConduit != nil {
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .named(.deviceTree, "arm,psci-0.2")
            )))
        }
        if let firmware = platform.firmwareConfiguration {
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .named(.deviceTree, "qemu,fw-cfg-mmio"), registers: range(firmware)
            )))
        }
    }

    /// One read-only pass over every VirtIO transport. Empty and legacy
    /// transports are ignored.
    private static func enumerateVirtIO(_ platform: Platform, into registry: inout DeviceRegistry) {
        var index = 0
        while index < 64, let transportResource = platform.virtioTransport(at: index) {
            defer { index += 1 }
            guard let transport = VirtIOMMIOTransport(resource: transportResource),
                  transport.hasVirtIOMagic
            else { continue }
            let identity = transport.identity
            guard identity.version == VirtIOMMIOTransport.modernVersion,
                  identity.deviceID != 0, identity.deviceID <= UInt32(UInt16.max)
            else { continue }
            let interrupt = platform.deviceTree.gicInterrupt(
                compatibleWith: "virtio,mmio", nodeIndex: index, interruptIndex: 0
            )
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .virtio(UInt16(identity.deviceID)),
                registers: range(transportResource),
                interrupt: route(interrupt),
                dma: DMARequirements(
                    translation: .identity,
                    coherent: platform.virtioTransportIsDMACoherent(at: index)
                ),
                location: UInt64(index)
            )))
        }
    }

    private static func enumerateRaspberryPi(_ platform: Platform, into registry: inout DeviceRegistry) {
        if let storage = platform.systemStorageDevice {
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .named(.deviceTree, "brcm,bcm2712-sdhci"),
                registers: range(storage.hostRegisters),
                auxiliaryRegisters: range(storage.configurationRegisters),
                interrupt: route(storage.interrupt),
                dma: DMARequirements(translation: .identity, coherent: false)
            )))
        }
        if let network = platform.networkDeviceCandidate(at: 0), network.controller == .rp1GEM {
            var interrupt = InterruptRoute()
            if case let .rp1MSIX(vector, t) = network.interrupt {
                interrupt = InterruptRoute(domain: .message, number: vector, trigger: trigger(t))
            }
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .named(.deviceTree, "raspberrypi,rp1-gem"),
                registers: range(network.registers), interrupt: interrupt,
                dma: DMARequirements(translation: .busWindow, addressBits: 32, coherent: false)
            )))
        }
        if case .bcm2712PM(let registers)? = platform.systemWatchdog {
            registry.register(HardwareCatalog.classified(DeviceDescriptor(
                identity: .named(.deviceTree, "brcm,bcm2712-pm"), registers: range(registers)
            )))
        }
        // Remaining blocks are inventoried from the tree without touching them.
        let blob = UnsafeRawBufferPointer(
            start: UnsafeRawPointer(bitPattern: UInt(platform.deviceTreeAddress)),
            count: Int(platform.deviceTreeSize)
        )
        guard let tree = DeviceTreeInventory(blob) else { return }
        var ordinal: UInt64 = 1
        tree.forEachNode { node in
            ordinal += 1
            guard node.enabled, !node.isCPU, !node.isReservedMemory,
                  let found = node.descriptor(location: ordinal)
            else { return }
            switch found.deviceClass {
            case .serial, .interruptController, .timer, .firmwareInterface,
                 .storage, .ethernet, .watchdog, .regulator:
                return
            default:
                if found.registers.isValid || found.deviceClass == .thermalSensor {
                    registry.register(found)
                }
            }
        }
    }

    // MARK: Drivers

    private static func withBoot(
        _ raw: UInt64,
        _ body: (EarlyConsole, Platform, DeviceHandle, DeviceDescriptor) -> ProbeResult
    ) -> UInt32 {
        let handle = DeviceHandle(rawValue: raw)
        guard let console = bootConsole, let platform = bootPlatform,
              let d = descriptor(handle)
        else { return ProbeResult.failed.rawValue }
        guard platform.policy.dmaAdmission.admits(d.dma, external: false) else {
            return ProbeResult.declined.rawValue
        }
        return body(console, platform, handle, d).rawValue
    }

    /// These devices were brought up by early boot before the registry
    /// existed; binding records that ownership.
    private static func installCoreDrivers(into table: inout DriverManager) {
        let adopted = DriverHooks(probe: { _, _ in ProbeResult.bound.rawValue })
        table.add(DriverDescriptor(name: "pl011", match: .named(.deviceTree, "arm,pl011"), stage: .core, hooks: adopted))
        table.add(DriverDescriptor(
            name: "gic", match: .named(.deviceTree, "arm,gic-v3"),
            alternateMatch: .named(.deviceTree, "arm,gic-400"), stage: .core, hooks: adopted
        ))
        table.add(DriverDescriptor(name: "gic", match: .named(.deviceTree, "arm,cortex-a15-gic"), stage: .core, hooks: adopted))
        table.add(DriverDescriptor(name: "arch-timer", match: .named(.deviceTree, "arm,armv8-timer"), stage: .core, hooks: adopted))
        table.add(DriverDescriptor(name: "psci", match: .named(.deviceTree, "arm,psci-0.2"), stage: .core, hooks: adopted))
        table.add(DriverDescriptor(name: "fw-cfg", match: .named(.deviceTree, "qemu,fw-cfg-mmio"), stage: .core, hooks: adopted))
    }

    private static func installVirtIODrivers(into table: inout DriverManager) {
        table.add(DriverDescriptor(
            name: "virtio-blk", match: .virtio(2), stage: .storage, maximumInstances: 1,
            hooks: DriverHooks(probe: { _, raw in
                KernelDriverRuntime.withBoot(raw) { console, _, _, d in
                    guard d.dma.coherent else { return .declined }
                    QEMUSwiftFSRuntime.activate(console: console, resource: KernelDriverRuntime.resource(d))
                    if QEMUSwiftFSRuntime.hasActiveDevice { return .bound }
                    return QEMUSwiftFSRuntime.holdsQuarantinedMemory ? .quarantined : .failed
                }
            })
        ))
        table.add(DriverDescriptor(
            name: "virtio-net", match: .virtio(1), stage: .network, maximumInstances: 1,
            hooks: DriverHooks(probe: { _, raw in
                KernelDriverRuntime.withBoot(raw) { console, platform, handle, d in
                    QEMUVirtIONetworkRuntime.attach(
                        console: console, platform: platform,
                        handle: handle, transportIndex: Int(d.location)
                    )
                }
            })
        ))
        table.add(DriverDescriptor(
            name: "virtio-input", match: .virtio(18),
            hooks: DriverHooks(probe: { _, raw in
                KernelDriverRuntime.withBoot(raw) { console, platform, _, d in
                    switch QEMUVirtIOInputRuntime.attach(
                        resource: KernelDriverRuntime.resource(d), coherent: d.dma.coherent,
                        console: console, platform: platform
                    ) {
                    case .attached: return .bound
                    case .skipped: return .declined
                    case .failed: return .failed
                    case .quarantined: return .quarantined
                    }
                }
            })
        ))
    }

    /// Pi storage and Ethernet keep their own ordering policy, which puts
    /// boot-journal recovery first. The registry tracks their progress.
    private static func installRaspberryPiDrivers(into table: inout DriverManager) {
        table.add(DriverDescriptor(
            name: "bcm2712-sdhci", match: .named(.deviceTree, "brcm,bcm2712-sdhci"), stage: .storage,
            hooks: DriverHooks(probe: { _, raw in
                KernelDriverRuntime.deferredStorage = DeviceHandle(rawValue: raw)
                return ProbeResult.pending.rawValue
            })
        ))
        table.add(DriverDescriptor(
            name: "rp1-gem", match: .named(.deviceTree, "raspberrypi,rp1-gem"), stage: .network,
            supportedRequirements: .clocks,
            hooks: DriverHooks(probe: { _, raw in
                KernelDriverRuntime.deferredNetwork = DeviceHandle(rawValue: raw)
                return ProbeResult.pending.rawValue
            })
        ))
        table.add(DriverDescriptor(
            name: "bcm2712-wdt", match: .named(.deviceTree, "brcm,bcm2712-pm"), stage: .core,
            hooks: DriverHooks(probe: { _, _ in
                (RaspberryPi5WatchdogRuntime.isActive ? ProbeResult.bound : .declined).rawValue
            })
        ))
    }

    private static func refreshDeferred() {
        guard let registry = registryPointer else { return }
        if deferredStorage.isValid {
            if RaspberryPi5StorageRuntime.mountedProvider != nil
                || (RaspberryPi5StorageRuntime.hasCooperativeWork
                    && RaspberryPi5StorageRuntime.signedVolumeBootstrapResolved) {
                registry.pointee.completeDeferredProbe(deferredStorage)
            } else if !RaspberryPi5StorageRuntime.hasCooperativeWork {
                registry.pointee.reportFault(deferredStorage, quarantine: false)
            }
        }
        if deferredNetwork.isValid {
            let working = RP1GEMNetworkRuntime.hasCooperativeWork
            if working && !RP1GEMNetworkRuntime.hasDeferredBootstrap {
                registry.pointee.completeDeferredProbe(deferredNetwork)
            } else if !working {
                registry.pointee.reportFault(deferredNetwork, quarantine: false)
            }
        }
    }

    /// Records the display backend selected after driver binding.
    static func adoptDisplay(_ kind: DisplayBackendKind) {
        guard let registry = registryPointer else { return }
        switch kind {
        case .virtIOGPU:
            guard var table = manager else { return }
            table.add(DriverDescriptor(
                name: "virtio-gpu", match: .virtio(16), maximumInstances: 1,
                hooks: DriverHooks(probe: { _, _ in ProbeResult.bound.rawValue })
            ))
            table.bindAll()
            manager = table
        case .firmwareRAMFramebuffer, .platformFramebuffer:
            registry.pointee.register(DeviceDescriptor(
                identity: .named(.bootFirmware, "framebuffer"),
                deviceClass: .display, vendor: .standard
            ))
            guard var table = manager else { return }
            table.add(DriverDescriptor(
                name: "framebuffer", match: .named(.bootFirmware, "framebuffer"),
                hooks: DriverHooks(probe: { _, _ in ProbeResult.bound.rawValue })
            ))
            table.bindAll()
            manager = table
        case .memorySurface:
            break
        }
    }

    // MARK: Services

    static func installService(_ hook: ServiceHook, owner: KernelServiceOwner, in context: ServiceContext) {
        services.install(hook, owner: owner.rawValue, in: context)
    }

    static func removeService(owner: KernelServiceOwner) {
        services.remove(owner: owner.rawValue)
    }

    static func runInterruptServices() { runServices(.timerInterrupt) }
    static func runBackgroundServices() { runServices(.background) }

    fileprivate static func runServices(_ context: ServiceContext) {
        guard AArch64.logicalProcessorID == 0 else { return }
        var slot = 0
        while slot < ServiceHookTable.capacity {
            services.hook(atSlot: slot, in: context)?()
            slot += 1
        }
    }

    static var cooperativeHook: KernelMonitorServiceHook? {
        if let platform = bootPlatform, platform.policy.defersDriverActivation {
            if let hook = RaspberryPi5CooperativeRuntime.cooperativeServiceHook(for: platform.kind) {
                installService(hook, owner: .board, in: .cooperative)
            } else {
                removeService(owner: .board)
            }
        }
        return services.hasWork(in: .cooperative) ? swiftOSServiceDrivers : nil
    }

    static func attachNetwork(
        _ handle: DeviceHandle, address: UInt64, medium: NetworkMedium,
        resolver hook: KernelResolverHook
    ) {
        _ = interfaces?.attach(NetworkInterfaceEntry(
            device: handle, hardwareAddress: address, medium: medium, carrier: .up
        ))
        resolver = hook
    }

    static func reportFault(_ handle: DeviceHandle, quarantine: Bool) {
        registryPointer?.pointee.reportFault(handle, quarantine: quarantine)
        _ = interfaces?.updateCarrier(handle, .faulted)
    }

    static func startDNS(hostname: UnsafeRawBufferPointer, nowTicks: UInt64) -> PollingDNSStartResult {
        var result = PollingDNSStartResult.noNetworkConfiguration
        guard let resolver, let bytes = hostname.baseAddress else { return result }
        withUnsafeMutableBytes(of: &result) {
            resolver(bytes, hostname.count, nowTicks, $0.baseAddress!)
        }
        return result
    }

    // MARK: Reporting

    private nonisolated(unsafe) static var reportStorage = UnsafeMutableRawBufferPointer(start: nil, count: 0)

    /// The returned text stays valid until the next call.
    static func describe() -> UnsafeRawBufferPointer {
        if reportStorage.count == 0 {
            let page: UnsafeMutableBufferPointer<UInt8>? = allocate(8192)
            guard let page else { return Bytes.view("NO DEVICE REGISTRY\n") }
            reportStorage = UnsafeMutableRawBufferPointer(page)
        }
        var writer = TextWriter(storage: reportStorage)
        describe(to: &writer)
        return writer.written
    }

    private static func describe(to out: inout TextWriter) {
        guard let registry = registryPointer else {
            out.line("NO DEVICE REGISTRY")
            return
        }
        refreshDeferred()
        if let platform = bootPlatform {
            out.text("SOC: ")
            out.line(SoCProfile(family: platform.policy.family).label)
        }
        var slot = 0
        while slot < registry.pointee.capacity {
            defer { slot += 1 }
            guard let handle = registry.pointee.handle(atSlot: slot),
                  let record = registry.pointee.record(handle)
            else { continue }
            let d = record.descriptor
            out.text(d.deviceClass.label)
            out.text(" ")
            out.text(d.identity.bus.label)
            out.text("/")
            if d.identity.bus == .virtio { out.decimal(UInt64(d.identity.deviceID)) }
            else { out.name(d.identity.name) }
            if d.registers.isValid {
                out.text(" ")
                out.hex(d.registers.base)
            }
            out.text(" ")
            out.text(record.state.label)
            if let name = manager?.driverName(at: record.driverIndex) {
                out.text(" ")
                out.text(name)
            }
            out.byte(10)
        }
        out.text("ENTROPY SOURCES: ")
        out.decimal(UInt64(KernelSecurityRuntime.sourceCount))
        out.byte(10)
        InventoryReport.write(features: KernelSecurityRuntime.features, to: &out)
        if let stats = QEMUVirtIONetworkRuntime.statistics {
            out.text("NET RX: ")
            out.decimal(stats.receivedFrames)
            out.text(" TX: ")
            out.decimal(stats.transmittedFrames)
            out.text(" ERR: ")
            out.decimal(stats.receiveErrors + stats.transmitErrors)
            out.byte(10)
        }
    }
}

private func swiftOSServiceDrivers() {
    KernelDriverRuntime.runServices(.cooperative)
}
