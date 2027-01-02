import SwiftOSDriverCore

/// Core platform facts gathered from static ACPI tables.
public struct ACPIPlatformSummary {
    public var processorCount = 0
    public var efficiencyClasses: UInt64 = 0
    public var gicDistributor: UInt64 = 0
    public var gicVersion: UInt8 = 0
    public var gicRedistributor = MMIORange()
    public var itsCount = 0
    public var ioAPICCount = 0
    public var psci = PSCIConduitKind.none
    public var hardwareReduced = false
    public var dsdtAddress: UInt64 = 0
    public var timer: ACPITimerTable?
    public var pciSegmentCount = 0
    public var iommuCount = 0
    public var iommuKind: IOMMUKind?
    public var tpm: ACPITPM2Table?
    public var serial: FirmwareSerialPort?
    public var debugSerial: FirmwareSerialPort?
    public var malformedTables = 0
    public var vendor = HardwareVendor.unknown
    public var family = SoCFamily.unknown

    public init<M: FirmwareMemory>(root: ACPIRoot<M>) {
        vendor = Self.vendor(root.table)
        if let fadt = root.find("FACP") {
            if vendor == .unknown { vendor = Self.vendor(fadt) }
            // Qualcomm firmware commonly stores the SoC number here.
            if vendor == .qualcomm && fadt.oemRevision == 0x8380 { family = .snapdragonX1 }
        }
        if let fadt = root.find("FACP").flatMap({ ACPIFixedDescription($0) }) {
            psci = fadt.psci
            hardwareReduced = fadt.hardwareReduced
            dsdtAddress = fadt.dsdtAddress
        }
        if let madt = root.find("APIC").flatMap({ ACPIInterruptTable($0) }) {
            var frameLow = UInt64.max
            var frameHigh: UInt64 = 0
            let ok = madt.forEach { entry in
                switch entry {
                case .localAPIC(_, let enabled):
                    if enabled { processorCount += 1 }
                case .ioAPIC:
                    ioAPICCount += 1
                case let .gicCPU(_, _, redistributor, efficiency, enabled):
                    guard enabled else { return }
                    processorCount += 1
                    efficiencyClasses |= UInt64(1) << UInt64(efficiency & 63)
                    if redistributor != 0 && redistributor <= UInt64.max - 0x20000 {
                        frameLow = min(frameLow, redistributor)
                        frameHigh = max(frameHigh, redistributor + 0x20000)
                    }
                case let .gicDistributor(address, version):
                    gicDistributor = address
                    gicVersion = version
                case .gicRedistributor(let range):
                    gicRedistributor = range
                case .gicITS:
                    itsCount += 1
                case .gicMSIFrame, .other:
                    break
                }
            }
            if !ok { malformedTables += 1 }
            // Without a GICR entry, span the per-CPU frames from GICC entries.
            if gicRedistributor.length == 0 && frameHigh > frameLow {
                gicRedistributor = MMIORange(base: frameLow, length: frameHigh - frameLow)
            }
        }
        timer = root.find("GTDT").flatMap { ACPITimerTable($0) }
        if let mcfg = root.find("MCFG").flatMap({ ACPIPCIConfigurationTable($0) }) {
            pciSegmentCount = mcfg.count
        }
        var index = 0
        while index < root.count {
            defer { index += 1 }
            guard let table = root.table(at: index) else {
                malformedTables += 1
                continue
            }
            if table.is("IORT") || table.is("DMAR") || table.is("IVRS") {
                let ok = ACPIIOMMUTables.forEach(in: table) { iommu in
                    iommuCount += 1
                    if iommuKind == nil { iommuKind = iommu.kind }
                }
                if !ok { malformedTables += 1 }
            }
        }
        tpm = root.find("TPM2").flatMap { ACPITPM2Table($0) }
        serial = root.find("SPCR").flatMap { FirmwareSerialPort(spcr: $0) }
        debugSerial = root.find("DBG2").flatMap { FirmwareSerialPort(dbg2: $0) }

        if vendor == .unknown && (serial ?? debugSerial)?.kind == .qualcommGENI { vendor = .qualcomm }
        if family == .unknown {
            switch vendor {
            case .qualcomm: family = .qualcommGeneric
            case .qemu: family = .qemuVirt
            case .nvidia: family = .nvidiaGeneric
            default: break
            }
        }
    }

    static func vendor(_ table: ACPITable) -> HardwareVendor {
        if Bytes.equal(table.creatorID, "QCOM") || Bytes.equal(table.oemTableID, "QCOMEDK2") {
            return .qualcomm
        }
        let oem = table.oemID
        if Bytes.hasPrefix(oem, "QCOM") { return .qualcomm }
        if Bytes.hasPrefix(oem, "INTEL") { return .intel }
        if Bytes.hasPrefix(oem, "AMD") { return .amd }
        if Bytes.hasPrefix(oem, "NVIDIA") { return .nvidia }
        if Bytes.hasPrefix(oem, "BOCHS") { return .qemu }
        if Bytes.hasPrefix(oem, "APPLE") || Bytes.hasPrefix(oem, "Apple") { return .apple }
        return .unknown
    }
}

public extension IOMMUKind {
    var label: StaticString {
        switch self {
        case .armSMMUv2: return "smmu-v2"
        case .armSMMUv3: return "smmu-v3"
        case .intelVTd: return "vt-d"
        case .amdVi: return "amd-vi"
        case .appleDART: return "dart"
        case .virtio: return "virtio-iommu"
        case .vendorSpecific: return "vendor"
        }
    }
}

public extension TextWriter {
    mutating func field(_ key: StaticString, _ value: StaticString) {
        text(key); text(": "); line(value)
    }
    mutating func field(_ key: StaticString, decimal value: UInt64) {
        text(key); text(": "); decimal(value); byte(10)
    }
    mutating func field(_ key: StaticString, hex value: UInt64) {
        text(key); text(": "); hex(value); byte(10)
    }
    mutating func field(_ key: StaticString, bytes value: UnsafeRawBufferPointer) {
        text(key); text(": "); sanitized(value); byte(10)
    }
    mutating func range(_ range: MMIORange) {
        hex(range.base); text("+"); hex(range.length)
    }
}

/// Renders firmware discovery as `key: value` lines.
public enum InventoryReport {
    public static func write(_ d: DeviceDescriptor, to out: inout TextWriter) {
        out.text("device ")
        out.text(d.identity.bus.label)
        out.byte(32)
        switch d.identity.bus {
        case .pci, .usb:
            out.hexDigits(UInt64(d.identity.vendorID), digits: 4)
            out.byte(58)
            out.hexDigits(UInt64(d.identity.deviceID), digits: 4)
            out.text(" class=")
            out.hexDigits(UInt64(d.identity.classCode), digits: 6)
            out.text(" at=")
            out.hex(d.location)
        case .virtio:
            out.decimal(UInt64(d.identity.deviceID))
        default:
            out.name(d.identity.name)
        }
        out.byte(32)
        out.text(d.deviceClass.label)
        out.byte(32)
        out.text(d.vendor.label)
        if d.registers.isValid {
            out.text(" mmio=")
            out.range(d.registers)
        }
        if d.interrupt.domain != .none {
            out.text(d.interrupt.domain == .system ? " irq=" : " irq2=")
            out.decimal(UInt64(d.interrupt.number))
        }
        if d.dma.translation == .iommu {
            out.text(" sid=")
            out.hex(UInt64(d.dma.streamID))
        }
        if d.requirements.contains(.firmware) { out.text(" needs-firmware") }
        out.byte(10)
    }

    public static func write(identity: SMBIOSIdentity, to out: inout TextWriter) {
        out.field("bios.vendor", bytes: identity.biosVendor)
        out.field("bios.version", bytes: identity.biosVersion)
        out.field("system.manufacturer", bytes: identity.manufacturer)
        out.field("system.product", bytes: identity.product)
        out.field("system.version", bytes: identity.version)
        out.field("system.sku", bytes: identity.sku)
        out.field("system.family", bytes: identity.family)
        out.field("system.board", bytes: identity.boardProduct)
        out.field("cpu.manufacturer", bytes: identity.processorManufacturer)
        out.field("cpu.version", bytes: identity.processorVersion)
    }

    public static func write(board: KnownBoard, family: SoCFamily, to out: inout TextWriter) {
        let profile = SoCProfile(family: family)
        out.field("board", board.label)
        out.field("soc", profile.label)
        if let compatible = board.deviceTreeCompatible(for: family) {
            out.field("soc.devicetree", compatible)
        } else if profile.firmware == .acpiWithBoardDeviceTree {
            out.field("soc.devicetree", "unmatched")
        }
    }

    public static func write(features: ProcessorSecurityFeatures, to out: inout TextWriter) {
        out.text("cpu.security:")
        func add(_ f: ProcessorSecurityFeatures, _ name: StaticString) {
            if features.contains(f) { out.byte(32); out.text(name) }
        }
        add(.randomNumber, "rng"); add(.aes, "aes"); add(.sha2, "sha2"); add(.sha3, "sha3")
        add(.pointerAuthentication, "pauth"); add(.branchTargetIdentification, "bti")
        add(.memoryTagging, "mte"); add(.privilegedAccessNever, "pan")
        add(.speculativeStoreBypassSafe, "ssbs"); add(.dataIndependentTiming, "dit")
        if features.bits == 0 { out.text(" none") }
        out.byte(10)
    }

    public static func write<M: FirmwareMemory>(
        root: ACPIRoot<M>, summary s: ACPIPlatformSummary, to out: inout TextWriter
    ) {
        out.field("acpi.oem", bytes: root.table.oemID)
        out.field("acpi.oem_table", bytes: root.table.oemTableID)
        out.text("acpi.tables:")
        var index = 0
        while index < root.count {
            out.byte(32)
            if let table = root.table(at: index, verifyChecksum: false) {
                out.sanitized(table.signatureBytes)
            } else {
                out.text("????")
            }
            index += 1
        }
        out.byte(10)
        out.field("acpi.malformed", decimal: UInt64(s.malformedTables))
        out.field("acpi.cpus", decimal: UInt64(s.processorCount))
        out.field("acpi.cpu_classes", decimal: UInt64(s.efficiencyClasses.nonzeroBitCount))
        switch s.psci {
        case .none: out.field("acpi.psci", "none")
        case .smc: out.field("acpi.psci", "smc")
        case .hvc: out.field("acpi.psci", "hvc")
        }
        if s.gicDistributor != 0 {
            out.field("acpi.gic_version", decimal: UInt64(s.gicVersion))
            out.field("acpi.gicd", hex: s.gicDistributor)
            out.text("acpi.gicr: "); out.range(s.gicRedistributor); out.byte(10)
            out.field("acpi.its", decimal: UInt64(s.itsCount))
        }
        if s.ioAPICCount > 0 { out.field("acpi.ioapic", decimal: UInt64(s.ioAPICCount)) }
        if let timer = s.timer {
            out.field("acpi.timer_irq", decimal: UInt64(timer.nonSecureEL1.number))
            out.field("acpi.vtimer_irq", decimal: UInt64(timer.virtualEL1.number))
            out.field("acpi.watchdogs", decimal: UInt64(timer.watchdogCount))
        }
        out.field("acpi.pci_segments", decimal: UInt64(s.pciSegmentCount))
        out.field("acpi.iommus", decimal: UInt64(s.iommuCount))
        if let kind = s.iommuKind { out.field("acpi.iommu_kind", kind.label) }
        if let tpm = s.tpm {
            out.field("acpi.tpm_start_method", decimal: UInt64(tpm.startMethod))
        } else {
            out.field("acpi.tpm_start_method", "none")
        }
        if let port = s.serial ?? s.debugSerial {
            out.text("acpi.serial: "); out.text(port.kind.label)
            out.text(" type="); out.hex(UInt64(port.interfaceType))
            out.byte(32); out.hex(port.address); out.byte(10)
        }
    }

    /// Registers core devices described by static ACPI tables.
    public static func register<M: FirmwareMemory>(
        root: ACPIRoot<M>, summary s: ACPIPlatformSummary, into registry: inout DeviceRegistry
    ) {
        if s.gicDistributor != 0 {
            registry.register(DeviceDescriptor(
                identity: .named(.acpi, s.gicVersion >= 3 ? "acpi-gic-v3" : "acpi-gic-v2"),
                deviceClass: .interruptController, vendor: .arm,
                registers: MMIORange(base: s.gicDistributor, length: 0x10000),
                auxiliaryRegisters: s.gicRedistributor
            ))
        }
        if let timer = s.timer {
            registry.register(DeviceDescriptor(
                identity: .named(.acpi, "acpi-gtdt"), deviceClass: .timer, vendor: .arm,
                interrupt: timer.nonSecureEL1
            ))
            if timer.firstWatchdog.isValid {
                registry.register(DeviceDescriptor(
                    identity: .named(.acpi, "acpi-sbsa-gwdt"), deviceClass: .watchdog, vendor: .arm,
                    registers: timer.firstWatchdog
                ))
            }
        }
        if let tpm = s.tpm {
            registry.register(DeviceDescriptor(
                identity: .named(.acpi, "acpi-tpm2"), deviceClass: .trustedPlatformModule,
                vendor: .standard, location: tpm.controlArea
            ))
        }
        var index = 0
        while index < root.count {
            if let table = root.table(at: index) {
                ACPIIOMMUTables.forEach(in: table) { iommu in
                    registry.register(DeviceDescriptor(
                        identity: .named(.acpi, iommu.kind.label), deviceClass: .iommu,
                        registers: iommu.registers,
                        dma: DMARequirements(coherent: iommu.coherent)
                    ))
                }
                if let mcfg = ACPIPCIConfigurationTable(table) {
                    var w = 0
                    while w < mcfg.count {
                        if let window = mcfg.window(at: w) {
                            let buses = UInt64(window.endBus - window.startBus) + 1
                            registry.register(DeviceDescriptor(
                                identity: .named(.acpi, "acpi-mcfg"), deviceClass: .pciHost,
                                vendor: .standard,
                                registers: MMIORange(
                                    base: window.base + UInt64(window.startBus) << 20,
                                    length: buses << 20
                                ),
                                location: UInt64(window.segment)
                            ))
                        }
                        w += 1
                    }
                }
            }
            index += 1
        }
    }

    /// Lists distinct `_HID` values. `seen` bounds the number reported.
    public static func writeAMLIdentifiers(
        _ table: ACPITable, seen: UnsafeMutableBufferPointer<HardwareName>,
        seenCount: inout Int, to out: inout TextWriter
    ) {
        var count = seenCount
        AMLIdentifierScanner.scanDevices(table) { name, found in
            guard count < seen.count else { return }
            var index = 0
            while index < count {
                if seen[index] == name { return }
                index += 1
            }
            seen[count] = name
            count += 1
            write(DeviceDescriptor(
                identity: DeviceIdentity(bus: .acpi, name: name),
                deviceClass: found.deviceClass, vendor: found.vendor,
                requirements: found.requirements
            ), to: &out)
        }
        seenCount = count
    }

    @discardableResult
    public static func write(tree: DeviceTreeInventory, to out: inout TextWriter) -> Bool {
        if let model = tree.rootProperty("model") {
            let trimmed = model.count > 0 && model[model.count - 1] == 0
                ? UnsafeRawBufferPointer(rebasing: model[0..<(model.count - 1)]) : model
            out.field("dt.model", bytes: trimmed)
        }
        out.field("dt.soc", SoCProfile(family: tree.socFamily).label)
        var cpus: UInt64 = 0
        var reserved: UInt64 = 0
        var noMap: UInt64 = 0
        let ok = tree.forEachNode { node in
            if node.isReservedMemory {
                reserved += 1
                if node.noMap { noMap += 1 }
            } else if node.enabled && node.isCPU {
                cpus += 1
            }
        }
        out.field("dt.cpus", decimal: cpus)
        out.field("dt.reserved_regions", decimal: reserved)
        out.field("dt.no_map_regions", decimal: noMap)
        var ordinal: UInt64 = 0
        tree.forEachNode { node in
            ordinal += 1
            guard node.enabled, !node.isCPU, !node.isReservedMemory,
                  let d = node.descriptor(location: ordinal),
                  !d.identity.name.matches("fixed-clock"),
                  !d.identity.name.matches("regulator-fixed")
            else { return }
            write(d, to: &out)
        }
        if !ok { out.line("dt.error: malformed") }
        return ok
    }
}
