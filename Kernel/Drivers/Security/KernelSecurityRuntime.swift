import SwiftOSDriverCore

struct KernelMMIORegisters: RegisterAccess {
    let base: UInt
    let apertureByteCount: UInt64

    init?(_ range: MMIORange) {
        guard range.isValid, range.base & 3 == 0 else { return nil }
        base = UInt(range.base)
        apertureByteCount = range.length
    }

    mutating func read32(_ offset: UInt64) -> UInt32 {
        offset <= apertureByteCount - 4 ? MMIO.load32(at: base + UInt(offset)) : 0
    }

    mutating func write32(_ value: UInt32, _ offset: UInt64) {
        if offset <= apertureByteCount - 4 { MMIO.store32(value, at: base + UInt(offset)) }
    }

    mutating func barrier() { AArch64.synchronizeData() }
    mutating func relax() { AArch64.spinHint() }
}

/// Owns the kernel's random generator. Only CPU0 uses it, during boot and
/// from the monitor.
enum KernelSecurityRuntime {
    private nonisolated(unsafe) static var generator = SecureRandomGenerator()
    private nonisolated(unsafe) static var virtioSource: VirtIOEntropyDevice<KernelMMIORegisters>?
    private nonisolated(unsafe) static var firmwareSource: SMCCCTRNG<AArch64SMCCCConduit>?
    private(set) nonisolated(unsafe) static var features = ProcessorSecurityFeatures()

    static var isSeeded: Bool { generator.isSeeded }
    static var sourceCount: Int { generator.sourceCount }

    /// Registers entropy sources that need no bus enumeration.
    static func discover(platform: Platform, into registry: inout DeviceRegistry) {
        features = AArch64Identification.securityFeatures
        var personalization = AArch64.counterValue
        withUnsafeBytes(of: &personalization) { generator.stir($0) }

        if features.contains(.randomNumber) {
            registry.register(DeviceDescriptor(
                identity: .named(.architectural, "arm,feat-rng"),
                deviceClass: .entropySource, vendor: .arm
            ))
        }
        if platform.policy.probesFirmwareEntropy, let conduit = platform.firmwareCallConduit,
           let source = SMCCCTRNG(conduit: AArch64SMCCCConduit(useHypervisorCall: conduit == .hypervisorCall)) {
            firmwareSource = source
            registry.register(DeviceDescriptor(
                identity: .named(.firmwareCall, "arm,smccc-trng"),
                deviceClass: .entropySource, vendor: .arm
            ))
        }
    }

    static func installDrivers(into manager: inout DriverManager) {
        manager.add(DriverDescriptor(
            name: "feat-rng", match: .named(.architectural, "arm,feat-rng"), stage: .security,
            hooks: DriverHooks(probe: { _, _ in
                guard var source = AArch64RandomSource() else { return ProbeResult.declined.rawValue }
                return (KernelSecurityRuntime.seed(&source) ? ProbeResult.bound : .failed).rawValue
            })
        ))
        manager.add(DriverDescriptor(
            name: "smccc-trng", match: .named(.firmwareCall, "arm,smccc-trng"), stage: .security,
            hooks: DriverHooks(probe: { _, _ in
                guard var source = KernelSecurityRuntime.firmwareSource else { return ProbeResult.declined.rawValue }
                return (KernelSecurityRuntime.seed(&source) ? ProbeResult.bound : .failed).rawValue
            })
        ))
        manager.add(DriverDescriptor(
            name: "virtio-rng", match: .virtio(4), stage: .security, maximumInstances: 1,
            hooks: DriverHooks(probe: { _, handle in
                KernelSecurityRuntime.probeVirtIO(DeviceHandle(rawValue: handle)).rawValue
            })
        ))
    }

    private static func seed<S: EntropySource>(_ source: inout S) -> Bool {
        var scratch: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
        var health = EntropyHealthMonitor()
        var local = generator
        let status = withUnsafeMutableBytes(of: &scratch) {
            local.seed(from: &source, health: &health, scratch: $0)
        }
        generator = local
        return status == .success
    }

    private static func probeVirtIO(_ handle: DeviceHandle) -> ProbeResult {
        guard let descriptor = KernelDriverRuntime.descriptor(handle),
              descriptor.dma.translation == .identity, descriptor.dma.coherent,
              let registers = KernelMMIORegisters(descriptor.registers)
        else { return .declined }
        let result = KernelMemoryRuntime.allocateClassifiedPages(ClassifiedPageAllocationConstraints(
            pageCount: 1,
            requiredCapabilities: PhysicalMemoryCapabilities.cpuAccessible
                .union(.deviceAccessible).union(.cacheCoherent),
            domainSelection: .preferred(KernelMemoryRuntime.defaultSystemMemoryDomain, fallback: .disallowed)
        ))
        guard case .allocated(let allocation) = result else { return .failed }
        let address = allocation.range.baseAddress
        let page = UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: UInt(address)), count: 4096)
        guard var device = VirtIOEntropyDevice(registers: registers, storage: page, deviceAddress: address) else {
            _ = KernelMemoryRuntime.releaseClassifiedPages(allocation)
            return .failed
        }
        switch device.start() {
        case .ready: break
        case .unsupported:
            _ = KernelMemoryRuntime.releaseClassifiedPages(allocation)
            return .failed
        case .quarantined:
            return .quarantined
        }
        guard seed(&device) else {
            guard device.stop() else { return .quarantined }
            _ = KernelMemoryRuntime.releaseClassifiedPages(allocation)
            return .failed
        }
        virtioSource = device
        return .bound
    }

    /// Returns nil when no trusted entropy source seeded the generator.
    static func random() -> UInt64? {
        guard AArch64.logicalProcessorID == 0 else { return nil }
        if generator.needsReseed { reseed() }
        return generator.nextUInt64()
    }

    private static func reseed() {
        if var source = AArch64RandomSource() { _ = seed(&source) }
        if var source = firmwareSource { _ = seed(&source) }
        if var source = virtioSource {
            _ = seed(&source)
            virtioSource = source
        }
    }

    static func report(to console: EarlyConsole) {
        if generator.isSeeded {
            console.write("SWIFTOS:ENTROPY_READY=")
            console.writeHex(UInt64(generator.sourceCount))
            console.write("\n")
        } else {
            console.write("SWIFTOS:ENTROPY_UNAVAILABLE\n")
        }
    }
}
