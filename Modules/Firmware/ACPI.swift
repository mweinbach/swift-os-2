import SwiftOSDriverCore

/// Resolves physical addresses found inside firmware tables.
public protocol FirmwareMemory {
    func bytes(at address: UInt64, count: Int) -> UnsafeRawBufferPointer?
}

public enum ACPISignature {
    public static func make(_ text: StaticString) -> UInt32 {
        Bytes.le32(Bytes.view(text), 0) ?? 0
    }
}

public struct ACPIRootPointer {
    public let revision: UInt8
    public let rootTableAddress: UInt64
    public let usesExtendedEntries: Bool

    public init?(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count >= 20, Bytes.hasPrefix(bytes, "RSD PTR "),
              ACPITable.checksum(bytes, length: 20)
        else { return nil }
        revision = bytes[15]
        if revision >= 2 {
            guard let length = Bytes.le32(bytes, 20), length >= 36, Int(length) <= bytes.count,
                  ACPITable.checksum(bytes, length: Int(length)),
                  let xsdt = Bytes.le64(bytes, 24)
            else { return nil }
            if xsdt != 0 {
                rootTableAddress = xsdt
                usesExtendedEntries = true
                return
            }
        }
        let rsdt = UInt64(Bytes.le32(bytes, 16) ?? 0)
        guard rsdt != 0 else { return nil }
        rootTableAddress = rsdt
        usesExtendedEntries = false
    }
}

/// A validated ACPI system description table.
public struct ACPITable {
    public static var headerSize: Int { 36 }
    public static var maximumSize: Int { 16 << 20 }

    public let bytes: UnsafeRawBufferPointer
    public let address: UInt64

    public init?(_ bytes: UnsafeRawBufferPointer, address: UInt64 = 0, verifyChecksum: Bool = true) {
        guard let length = Self.declaredLength(bytes), Int(length) <= bytes.count,
              let body = Bytes.slice(bytes, at: 0, length: Int(length))
        else { return nil }
        if verifyChecksum && !Self.checksum(body, length: body.count) { return nil }
        self.bytes = body
        self.address = address
    }

    public static func declaredLength(_ header: UnsafeRawBufferPointer) -> Int? {
        guard let length = Bytes.le32(header, 4), Int(length) >= headerSize,
              Int(length) <= maximumSize
        else { return nil }
        return Int(length)
    }

    public static func load<M: FirmwareMemory>(
        at address: UInt64, from memory: M, verifyChecksum: Bool = true
    ) -> ACPITable? {
        guard address != 0, let header = memory.bytes(at: address, count: headerSize),
              let length = declaredLength(header),
              let body = memory.bytes(at: address, count: length)
        else { return nil }
        return ACPITable(body, address: address, verifyChecksum: verifyChecksum)
    }

    static func checksum(_ bytes: UnsafeRawBufferPointer, length: Int) -> Bool {
        guard length <= bytes.count else { return false }
        var sum: UInt8 = 0
        var index = 0
        while index < length {
            sum &+= bytes[index]
            index += 1
        }
        return sum == 0
    }

    public var signature: UInt32 { Bytes.le32(bytes, 0) ?? 0 }
    public var signatureBytes: UnsafeRawBufferPointer { field(0, 4) }
    public var revision: UInt8 { bytes[8] }
    public var oemID: UnsafeRawBufferPointer { field(10, 6) }
    public var oemTableID: UnsafeRawBufferPointer { field(16, 8) }
    public var oemRevision: UInt32 { u32(24) }
    public var creatorID: UnsafeRawBufferPointer { field(28, 4) }

    public func `is`(_ text: StaticString) -> Bool { signature == ACPISignature.make(text) }

    func field(_ offset: Int, _ length: Int) -> UnsafeRawBufferPointer {
        Bytes.slice(bytes, at: offset, length: length) ?? UnsafeRawBufferPointer(start: nil, count: 0)
    }
    func u8(_ o: Int) -> UInt8 { Bytes.u8(bytes, o) ?? 0 }
    func u16(_ o: Int) -> UInt16 { Bytes.le16(bytes, o) ?? 0 }
    func u32(_ o: Int) -> UInt32 { Bytes.le32(bytes, o) ?? 0 }
    func u64(_ o: Int) -> UInt64 { Bytes.le64(bytes, o) ?? 0 }
}

public struct ACPIRoot<M: FirmwareMemory> {
    public let table: ACPITable
    public let memory: M
    private let entrySize: Int

    public init?(rsdp: ACPIRootPointer, memory: M) {
        guard let table = ACPITable.load(at: rsdp.rootTableAddress, from: memory),
              table.is(rsdp.usesExtendedEntries ? "XSDT" : "RSDT")
        else { return nil }
        self.table = table
        self.memory = memory
        entrySize = rsdp.usesExtendedEntries ? 8 : 4
    }

    public var count: Int { min((table.bytes.count - ACPITable.headerSize) / entrySize, 256) }

    public func address(at index: Int) -> UInt64 {
        guard index >= 0, index < count else { return 0 }
        let offset = ACPITable.headerSize + index * entrySize
        return entrySize == 8 ? table.u64(offset) : UInt64(table.u32(offset))
    }

    public func table(at index: Int, verifyChecksum: Bool = true) -> ACPITable? {
        ACPITable.load(at: address(at: index), from: memory, verifyChecksum: verifyChecksum)
    }

    public func find(_ signature: StaticString) -> ACPITable? {
        let wanted = ACPISignature.make(signature)
        var index = 0
        while index < count {
            if let header = memory.bytes(at: address(at: index), count: ACPITable.headerSize),
               Bytes.le32(header, 0) == wanted {
                return table(at: index)
            }
            index += 1
        }
        return nil
    }
}

// MARK: - FADT

public enum PSCIConduitKind: UInt8 { case none, smc, hvc }

public struct ACPIFixedDescription {
    public let dsdtAddress: UInt64
    public let psci: PSCIConduitKind
    public let hardwareReduced: Bool

    public init?(_ table: ACPITable) {
        guard table.is("FACP"), table.bytes.count >= 116 else { return nil }
        let extended = table.u64(140)
        dsdtAddress = extended != 0 ? extended : UInt64(table.u32(40))
        hardwareReduced = table.u32(112) & (1 << 20) != 0
        let armFlags = table.revision >= 5 ? table.u16(129) : 0
        if armFlags & 1 == 0 { psci = .none }
        else { psci = armFlags & 2 != 0 ? .hvc : .smc }
    }
}

// MARK: - MADT

public enum ACPIInterruptEntry: Equatable {
    case localAPIC(id: UInt32, enabled: Bool)
    case ioAPIC(address: UInt64, gsiBase: UInt32)
    case gicCPU(mpidr: UInt64, uid: UInt32, redistributor: UInt64, efficiencyClass: UInt8, enabled: Bool)
    case gicDistributor(address: UInt64, version: UInt8)
    case gicRedistributor(MMIORange)
    case gicITS(id: UInt32, address: UInt64)
    case gicMSIFrame(address: UInt64)
    case other(type: UInt8)
}

public struct ACPIInterruptTable {
    let table: ACPITable

    public init?(_ table: ACPITable) {
        guard table.is("APIC"), table.bytes.count >= 44 else { return nil }
        self.table = table
    }

    /// Returns false when the entry list is malformed.
    @discardableResult
    public func forEach(_ body: (ACPIInterruptEntry) -> Void) -> Bool {
        var offset = 44
        let end = table.bytes.count
        while offset < end {
            guard end - offset >= 2 else { return false }
            let type = table.u8(offset)
            let length = Int(table.u8(offset + 1))
            guard length >= 2, length <= end - offset else { return false }
            func need(_ n: Int) -> Bool { length >= n }
            switch type {
            case 0:
                guard need(8) else { return false }
                body(.localAPIC(id: UInt32(table.u8(offset + 3)), enabled: table.u32(offset + 4) & 3 != 0))
            case 1:
                guard need(12) else { return false }
                body(.ioAPIC(address: UInt64(table.u32(offset + 4)), gsiBase: table.u32(offset + 8)))
            case 9:
                guard need(16) else { return false }
                body(.localAPIC(id: table.u32(offset + 4), enabled: table.u32(offset + 8) & 3 != 0))
            case 0x0b:
                guard need(76) else { return false }
                let flags = table.u32(offset + 12)
                body(.gicCPU(
                    mpidr: table.u64(offset + 68) & 0xff_00ff_ffff,
                    uid: table.u32(offset + 8),
                    redistributor: table.u64(offset + 60),
                    efficiencyClass: need(80) ? table.u8(offset + 76) : 0,
                    enabled: flags & 0x9 != 0
                ))
            case 0x0c:
                guard need(24) else { return false }
                body(.gicDistributor(address: table.u64(offset + 8), version: table.u8(offset + 20)))
            case 0x0d:
                guard need(24) else { return false }
                body(.gicMSIFrame(address: table.u64(offset + 8)))
            case 0x0e:
                guard need(16) else { return false }
                body(.gicRedistributor(MMIORange(base: table.u64(offset + 4), length: UInt64(table.u32(offset + 12)))))
            case 0x0f:
                guard need(20) else { return false }
                body(.gicITS(id: table.u32(offset + 4), address: table.u64(offset + 8)))
            default:
                body(.other(type: type))
            }
            offset += length
        }
        return true
    }
}

// MARK: - GTDT

public struct ACPITimerTable {
    public let secureEL1: InterruptRoute
    public let nonSecureEL1: InterruptRoute
    public let virtualEL1: InterruptRoute
    public let el2: InterruptRoute
    public let alwaysOn: Bool
    public let watchdogCount: Int
    public let firstWatchdog: MMIORange

    static func route(_ gsi: UInt32, _ flags: UInt32) -> InterruptRoute {
        guard gsi != 0 else { return InterruptRoute() }
        let trigger: InterruptTrigger
        switch flags & 3 {
        case 0: trigger = .levelHigh
        case 1: trigger = .edgeRising
        case 2: trigger = .levelLow
        default: trigger = .edgeFalling
        }
        return InterruptRoute(domain: .system, number: gsi, trigger: trigger)
    }

    public init?(_ table: ACPITable) {
        guard table.is("GTDT"), table.bytes.count >= 80 else { return nil }
        secureEL1 = Self.route(table.u32(48), table.u32(52))
        nonSecureEL1 = Self.route(table.u32(56), table.u32(60))
        virtualEL1 = Self.route(table.u32(64), table.u32(68))
        el2 = Self.route(table.u32(72), table.u32(76))
        alwaysOn = table.u32(60) & 4 != 0

        var watchdogs = 0
        var first = MMIORange()
        if table.bytes.count >= 96 {
            let count = Int(min(table.u32(88), 64))
            var offset = Int(table.u32(92))
            var index = 0
            while index < count, offset >= 96, Bytes.fits(table.bytes.count, at: offset, length: 4) {
                let length = Int(table.u16(offset + 2))
                guard length >= 4, Bytes.fits(table.bytes.count, at: offset, length: length) else { break }
                if table.u8(offset) == 1 && length >= 28 {
                    if watchdogs == 0 {
                        first = MMIORange(base: table.u64(offset + 12), length: 0x1000)
                    }
                    watchdogs += 1
                }
                offset += length
                index += 1
            }
        }
        watchdogCount = watchdogs
        firstWatchdog = first
    }
}

// MARK: - MCFG

public struct PCISegmentWindow: Equatable {
    /// Address of bus 0 in this window, as MCFG defines it.
    public var base: UInt64
    public var segment: UInt16
    public var startBus: UInt8
    public var endBus: UInt8

    public init(base: UInt64, segment: UInt16, startBus: UInt8, endBus: UInt8) {
        self.base = base
        self.segment = segment
        self.startBus = startBus
        self.endBus = endBus
    }
}

public struct ACPIPCIConfigurationTable {
    let table: ACPITable

    public init?(_ table: ACPITable) {
        guard table.is("MCFG"), table.bytes.count >= 44 else { return nil }
        self.table = table
    }

    public var count: Int { (table.bytes.count - 44) / 16 }

    public func window(at index: Int) -> PCISegmentWindow? {
        guard index >= 0, index < count else { return nil }
        let offset = 44 + index * 16
        let window = PCISegmentWindow(
            base: table.u64(offset), segment: table.u16(offset + 8),
            startBus: table.u8(offset + 10), endBus: table.u8(offset + 11)
        )
        guard window.base != 0, window.base & 0xf_ffff == 0, window.endBus >= window.startBus,
              window.base <= UInt64.max - (256 << 20)
        else { return nil }
        return window
    }
}

// MARK: - IOMMU tables

public struct IOMMUDescription: Equatable {
    public var kind: IOMMUKind
    public var registers: MMIORange
    public var coherent: Bool
}

public enum ACPIIOMMUTables {
    /// Visits IOMMU instances in IORT, DMAR, or IVRS. Returns false for a
    /// malformed or unrelated table.
    @discardableResult
    public static func forEach(in table: ACPITable, _ body: (IOMMUDescription) -> Void) -> Bool {
        let end = table.bytes.count
        if table.is("IORT") {
            guard end >= 48 else { return false }
            let count = Int(min(table.u32(36), 1024))
            var offset = Int(table.u32(40))
            var index = 0
            while index < count {
                guard offset >= 48, Bytes.fits(end, at: offset, length: 16) else { return false }
                let length = Int(table.u16(offset + 1))
                guard length >= 16, Bytes.fits(end, at: offset, length: length) else { return false }
                switch table.u8(offset) {
                case 3:
                    guard length >= 60 else { return false }
                    body(IOMMUDescription(
                        kind: .armSMMUv2,
                        registers: MMIORange(base: table.u64(offset + 16), length: table.u64(offset + 24)),
                        coherent: table.u32(offset + 36) & 2 != 0
                    ))
                case 4:
                    guard length >= 68 else { return false }
                    // SMMUv3 spans at least two 64 KiB pages.
                    body(IOMMUDescription(
                        kind: .armSMMUv3,
                        registers: MMIORange(base: table.u64(offset + 16), length: 0x20000),
                        coherent: table.u32(offset + 24) & 1 != 0
                    ))
                default: break
                }
                offset += length
                index += 1
            }
            return true
        }
        if table.is("DMAR") {
            guard end >= 48 else { return false }
            var offset = 48
            while offset < end {
                guard end - offset >= 4 else { return false }
                let length = Int(table.u16(offset + 2))
                guard length >= 4, length <= end - offset else { return false }
                if table.u16(offset) == 0 {
                    guard length >= 16 else { return false }
                    let pages = UInt64(1) << UInt64(table.u8(offset + 5) & 0xf)
                    body(IOMMUDescription(
                        kind: .intelVTd,
                        registers: MMIORange(base: table.u64(offset + 8), length: pages * 4096),
                        coherent: true
                    ))
                }
                offset += length
            }
            return true
        }
        if table.is("IVRS") {
            guard end >= 48 else { return false }
            // One IOMMU may be described by several IVHD types; keep the
            // newest type present.
            var preferred: UInt8 = 0
            var pass = 0
            while pass < 2 {
                var offset = 48
                while offset < end {
                    guard end - offset >= 4 else { return false }
                    let type = table.u8(offset)
                    let length = Int(table.u16(offset + 2))
                    guard length >= 4, length <= end - offset else { return false }
                    if type == 0x10 || type == 0x11 || type == 0x40 {
                        guard length >= 24 else { return false }
                        if pass == 0 { preferred = max(preferred, type) }
                        else if type == preferred {
                            body(IOMMUDescription(
                                kind: .amdVi,
                                registers: MMIORange(base: table.u64(offset + 8), length: 0x4000),
                                coherent: true
                            ))
                        }
                    }
                    offset += length
                }
                pass += 1
            }
            return true
        }
        return false
    }
}

// MARK: - TPM2, SPCR, DBG2

public struct ACPITPM2Table {
    public let interface: TPMInterface
    public let startMethod: UInt32
    public let controlArea: UInt64
    public let smcFunction: UInt32

    public init?(_ table: ACPITable) {
        guard table.is("TPM2"), table.bytes.count >= 52 else { return nil }
        controlArea = table.u64(40)
        startMethod = table.u32(48)
        switch startMethod {
        case 2: interface = .acpiStart
        case 6: interface = .fifo
        case 7, 8: interface = .commandResponseBuffer
        case 13: interface = .pluton
        case 11: interface = .firmwareSMC
        default: interface = .unknown
        }
        // SMC start parameters: interrupt(4), flags(2), reserved(2), function(4).
        smcFunction = startMethod == 11 ? table.u32(60) : 0
    }
}

public enum FirmwareSerialKind: UInt8 {
    case unknown
    case ns16550
    case pl011
    case sbsa
    case qualcommGENI
    case nvidia16550
    case bcm2835

    public init(interfaceType: UInt16) {
        switch interfaceType {
        case 0x00, 0x01, 0x12: self = .ns16550
        case 0x03: self = .pl011
        case 0x0d, 0x0e: self = .sbsa
        case 0x10: self = .bcm2835
        case 0x11, 0x13: self = .qualcommGENI
        case 0x05: self = .nvidia16550
        default: self = .unknown
        }
    }

    public var label: StaticString {
        switch self {
        case .unknown: return "unknown"
        case .ns16550: return "ns16550"
        case .pl011: return "pl011"
        case .sbsa: return "sbsa"
        case .qualcommGENI: return "qcom-geni"
        case .nvidia16550: return "nvidia-16550"
        case .bcm2835: return "bcm2835"
        }
    }
}

public struct FirmwareSerialPort {
    public var kind: FirmwareSerialKind
    public var interfaceType: UInt16
    public var address: UInt64
    public var memoryMapped: Bool
    public var interrupt: UInt32

    public init?(spcr table: ACPITable) {
        guard table.is("SPCR"), table.bytes.count >= 80 else { return nil }
        interfaceType = UInt16(table.u8(36))
        kind = FirmwareSerialKind(interfaceType: interfaceType)
        memoryMapped = table.u8(40) == 0
        address = table.u64(44)
        interrupt = table.u32(54)
        guard address != 0 else { return nil }
    }

    /// First serial device in a DBG2 table.
    public init?(dbg2 table: ACPITable) {
        guard table.is("DBG2"), table.bytes.count >= 44 else { return nil }
        var offset = Int(table.u32(36))
        var remaining = Int(min(table.u32(40), 32))
        while remaining > 0, offset >= 44, Bytes.fits(table.bytes.count, at: offset, length: 22) {
            let length = Int(table.u16(offset + 1))
            guard length >= 22, Bytes.fits(table.bytes.count, at: offset, length: length) else { return nil }
            let registers = Int(table.u16(offset + 18))
            if table.u16(offset + 12) == 0x8000, table.u8(offset + 3) > 0, registers + 12 <= length {
                let address = table.u64(offset + registers + 4)
                if address != 0 {
                    interfaceType = table.u16(offset + 14)
                    kind = FirmwareSerialKind(interfaceType: interfaceType)
                    memoryMapped = table.u8(offset + registers) == 0
                    self.address = address
                    interrupt = 0
                    return
                }
            }
            offset += length
            remaining -= 1
        }
        return nil
    }
}

// MARK: - AML identifier scan

/// Collects `_HID` and `_CID` constants from AML without interpreting it.
/// This is an inventory aid: identifiers inside methods or disabled devices
/// are reported too, and computed identifiers are missed.
public enum AMLIdentifierScanner {
    public static func scan(_ table: ACPITable, _ body: (HardwareName, _ isCompatible: Bool) -> Void) {
        walk(table) { name, compatible, _ in body(name, compatible) }
    }

    /// Visits each `_HID`, classified by itself or by a `_CID` declared
    /// immediately after it.
    public static func scanDevices(_ table: ACPITable, _ body: (HardwareName, HardwareClassification) -> Void) {
        let bytes = table.bytes
        walk(table) { name, compatible, next in
            guard !compatible, !name.isEmpty else { return }
            var found = HardwareCatalog.classify(DeviceIdentity(bus: .acpi, name: name))
            if found.deviceClass == .unknown, kind(bytes, next) == 0x43 {
                _ = values(bytes, next + 5) { cid in
                    guard found.deviceClass == .unknown else { return }
                    let fallback = HardwareCatalog.classify(DeviceIdentity(bus: .acpi, name: cid))
                    if fallback.deviceClass != .unknown {
                        found.deviceClass = fallback.deviceClass
                        found.requirements = fallback.requirements
                        if found.vendor == .unknown { found.vendor = fallback.vendor }
                    }
                }
            }
            body(name, found)
        }
    }

    private static func kind(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt8? {
        guard offset + 6 < bytes.count, bytes[offset] == 0x08, bytes[offset + 1] == 0x5f,
              bytes[offset + 3] == 0x49, bytes[offset + 4] == 0x44
        else { return nil }
        let k = bytes[offset + 2]
        return k == 0x48 || k == 0x43 ? k : nil
    }

    private static func walk(_ table: ACPITable, _ body: (HardwareName, Bool, Int) -> Void) {
        let bytes = table.bytes
        var offset = ACPITable.headerSize
        while offset + 6 < bytes.count {
            defer { offset += 1 }
            guard let k = kind(bytes, offset) else { continue }
            let end = values(bytes, offset + 5) { _ in }
            _ = values(bytes, offset + 5) { body($0, k == 0x43, end) }
        }
    }

    /// Returns the offset after the value.
    private static func values(_ bytes: UnsafeRawBufferPointer, _ value: Int, _ body: (HardwareName) -> Void) -> Int {
        if bytes[value] == 0x12 {
            // Package of identifiers.
            guard let (length, used) = packageLength(bytes, value + 1),
                  length > used, Bytes.fits(bytes.count, at: value + 1, length: length)
            else { return value }
            let end = value + 1 + length
            var cursor = value + 1 + used + 1
            while cursor < end, let (name, next) = constant(bytes, cursor, end) {
                body(name)
                cursor = next
            }
            return end
        }
        guard let (name, next) = constant(bytes, value, bytes.count) else { return value }
        body(name)
        return next
    }

    static func packageLength(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> (Int, Int)? {
        guard let lead = Bytes.u8(bytes, offset) else { return nil }
        let extra = Int(lead >> 6)
        if extra == 0 { return (Int(lead & 0x3f), 1) }
        var length = Int(lead & 0x0f)
        var index = 0
        while index < extra {
            guard let b = Bytes.u8(bytes, offset + 1 + index) else { return nil }
            length |= Int(b) << (4 + 8 * index)
            index += 1
        }
        return (length, extra + 1)
    }

    static func constant(_ bytes: UnsafeRawBufferPointer, _ offset: Int, _ end: Int) -> (HardwareName, Int)? {
        guard offset < end else { return nil }
        switch bytes[offset] {
        case 0x0d:
            var cursor = offset + 1
            while cursor < end && bytes[cursor] != 0 {
                guard cursor - offset <= HardwareName.capacity else { return nil }
                cursor += 1
            }
            guard cursor < end, cursor > offset + 1,
                  let text = Bytes.slice(bytes, at: offset + 1, length: cursor - offset - 1),
                  let name = HardwareName(text)
            else { return nil }
            return (name, cursor + 1)
        case 0x0c:
            guard end - offset >= 5, let raw = Bytes.be32(bytes, offset + 1) else { return nil }
            return (eisaID(raw), offset + 5)
        default:
            return nil
        }
    }

    /// Decodes a compressed EISA identifier given in big-endian order.
    public static func eisaID(_ value: UInt32) -> HardwareName {
        var out: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &out) { b in
            b[0] = 0x40 + UInt8((value >> 26) & 0x1f)
            b[1] = 0x40 + UInt8((value >> 21) & 0x1f)
            b[2] = 0x40 + UInt8((value >> 16) & 0x1f)
            var index = 0
            while index < 4 {
                let nibble = UInt8((value >> UInt64(12 - index * 4)) & 0xf)
                b[3 + index] = nibble < 10 ? 48 + nibble : 55 + nibble
                index += 1
            }
            return HardwareName(UnsafeRawBufferPointer(start: b.baseAddress, count: 7)) ?? HardwareName()
        }
    }
}
