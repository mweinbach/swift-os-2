/// Functional role of a hardware block. Generic subsystems select devices by
/// class and never by vendor.
public enum DeviceClass: UInt8, Equatable {
    case unknown = 0
    // Core platform
    case interruptController
    case timer
    case serial
    case watchdog
    case realTimeClock
    case firmwareInterface
    case mailbox
    // SoC resources
    case clockController
    case resetController
    case powerDomainController
    case regulator
    case pinController
    case gpioController
    case interconnect
    case dmaController
    case iommu
    // Buses
    case pciHost
    case pciBridge
    case usbHost
    case usbDevice
    case usb4Router
    case i2cController
    case spiController
    case spmiController
    // Peripherals
    case storage
    case ethernet
    case wireless
    case bluetooth
    case cellular
    case gpu
    case display
    case input
    case audio
    case camera
    case videoCodec
    // Compute offload
    case neuralAccelerator
    case remoteProcessor
    // Security
    case entropySource
    case cryptoEngine
    case trustedPlatformModule
    case secureWorld
    case securityProcessor
    case fuseController
    // Platform management
    case thermalSensor
    case cooling
    case powerSupply
    case embeddedController
    case performanceController
    // Added for complete laptop descriptions.
    case imageSignalProcessor
    case digitalSignalProcessor
    case phy
    case pmic
    case sharedMemory
    case hardwareLock
    case remoteCall
    case usbTypeC
    case systemCache
    case performanceMonitor
    case led
    case sensorHub
    case busBridge

    public var label: StaticString {
        switch self {
        case .unknown: return "unknown"
        case .interruptController: return "irq"
        case .timer: return "timer"
        case .serial: return "serial"
        case .watchdog: return "watchdog"
        case .realTimeClock: return "rtc"
        case .firmwareInterface: return "firmware"
        case .mailbox: return "mailbox"
        case .clockController: return "clock"
        case .resetController: return "reset"
        case .powerDomainController: return "power-domain"
        case .regulator: return "regulator"
        case .pinController: return "pinctrl"
        case .gpioController: return "gpio"
        case .interconnect: return "interconnect"
        case .dmaController: return "dma"
        case .iommu: return "iommu"
        case .pciHost: return "pci-host"
        case .pciBridge: return "pci-bridge"
        case .usbHost: return "usb-host"
        case .usbDevice: return "usb-device"
        case .usb4Router: return "usb4"
        case .i2cController: return "i2c"
        case .spiController: return "spi"
        case .spmiController: return "spmi"
        case .storage: return "storage"
        case .ethernet: return "ethernet"
        case .wireless: return "wifi"
        case .bluetooth: return "bluetooth"
        case .cellular: return "cellular"
        case .gpu: return "gpu"
        case .display: return "display"
        case .input: return "input"
        case .audio: return "audio"
        case .camera: return "camera"
        case .videoCodec: return "video"
        case .neuralAccelerator: return "npu"
        case .remoteProcessor: return "remoteproc"
        case .entropySource: return "entropy"
        case .cryptoEngine: return "crypto"
        case .trustedPlatformModule: return "tpm"
        case .secureWorld: return "secure-world"
        case .securityProcessor: return "security-proc"
        case .fuseController: return "fuses"
        case .thermalSensor: return "thermal"
        case .cooling: return "cooling"
        case .powerSupply: return "power-supply"
        case .embeddedController: return "ec"
        case .performanceController: return "perf"
        case .imageSignalProcessor: return "isp"
        case .digitalSignalProcessor: return "dsp"
        case .phy: return "phy"
        case .pmic: return "pmic"
        case .sharedMemory: return "shared-memory"
        case .hardwareLock: return "hwlock"
        case .remoteCall: return "rpc"
        case .usbTypeC: return "usb-c"
        case .systemCache: return "cache"
        case .performanceMonitor: return "pmu"
        case .led: return "led"
        case .sensorHub: return "sensors"
        case .busBridge: return "bridge"
        }
    }

    public var isSecurity: Bool {
        switch self {
        case .entropySource, .cryptoEngine, .trustedPlatformModule,
             .secureWorld, .securityProcessor, .fuseController, .iommu:
            return true
        default:
            return false
        }
    }

    public var isNetwork: Bool {
        self == .ethernet || self == .wireless || self == .cellular
    }
}

/// A set of device classes, used to express driver dependencies.
public struct DeviceClassSet: Equatable {
    public private(set) var bits: UInt64

    public init(bits: UInt64 = 0) { self.bits = bits }

    public init(_ deviceClass: DeviceClass) {
        bits = UInt64(1) << UInt64(deviceClass.rawValue)
    }

    public static var empty: DeviceClassSet { DeviceClassSet() }

    public func union(_ deviceClass: DeviceClass) -> DeviceClassSet {
        DeviceClassSet(bits: bits | DeviceClassSet(deviceClass).bits)
    }

    public func contains(_ deviceClass: DeviceClass) -> Bool {
        bits & DeviceClassSet(deviceClass).bits != 0
    }

    public var isEmpty: Bool { bits == 0 }
}

public enum HardwareVendor: UInt8, Equatable {
    case unknown = 0
    case standard
    case arm
    case qualcomm
    case intel
    case amd
    case nvidia
    case broadcom
    case raspberryPi
    case apple
    case microsoft
    case ampere
    case mediatek
    case realtek
    case lenovo
    case virtio
    case qemu

    public var label: StaticString {
        switch self {
        case .unknown: return "unknown"
        case .standard: return "standard"
        case .arm: return "arm"
        case .qualcomm: return "qualcomm"
        case .intel: return "intel"
        case .amd: return "amd"
        case .nvidia: return "nvidia"
        case .broadcom: return "broadcom"
        case .raspberryPi: return "raspberrypi"
        case .apple: return "apple"
        case .microsoft: return "microsoft"
        case .ampere: return "ampere"
        case .mediatek: return "mediatek"
        case .realtek: return "realtek"
        case .lenovo: return "lenovo"
        case .virtio: return "virtio"
        case .qemu: return "qemu"
        }
    }

    public init(pciVendorID: UInt16) {
        switch pciVendorID {
        case 0x8086: self = .intel
        case 0x1022, 0x1002: self = .amd
        case 0x10de: self = .nvidia
        case 0x17cb, 0x168c: self = .qualcomm
        case 0x14e4: self = .broadcom
        case 0x1de4: self = .raspberryPi
        case 0x106b: self = .apple
        case 0x1414: self = .microsoft
        case 0x1def: self = .ampere
        case 0x14c3: self = .mediatek
        case 0x10ec: self = .realtek
        case 0x17aa: self = .lenovo
        case 0x1af4: self = .virtio
        case 0x1b36, 0x1234: self = .qemu
        default: self = .unknown
        }
    }

    /// Vendor prefix of a Device Tree compatible string.
    public init(compatible: UnsafeRawBufferPointer) {
        if Bytes.hasPrefix(compatible, "qcom,") { self = .qualcomm }
        else if Bytes.hasPrefix(compatible, "arm,") { self = .arm }
        else if Bytes.hasPrefix(compatible, "nvidia,") { self = .nvidia }
        else if Bytes.hasPrefix(compatible, "brcm,") { self = .broadcom }
        else if Bytes.hasPrefix(compatible, "raspberrypi,") { self = .raspberryPi }
        else if Bytes.hasPrefix(compatible, "apple,") { self = .apple }
        else if Bytes.hasPrefix(compatible, "intel,") { self = .intel }
        else if Bytes.hasPrefix(compatible, "amd,") { self = .amd }
        else if Bytes.hasPrefix(compatible, "mediatek,") { self = .mediatek }
        else if Bytes.hasPrefix(compatible, "lenovo,") { self = .lenovo }
        else if Bytes.hasPrefix(compatible, "qemu,") { self = .qemu }
        else if Bytes.hasPrefix(compatible, "virtio,") { self = .virtio }
        else if Bytes.hasPrefix(compatible, "ampere,") { self = .ampere }
        else { self = .unknown }
    }

    /// Vendor prefix of an ACPI `_HID`.
    public init(acpiID: UnsafeRawBufferPointer) {
        if Bytes.hasPrefix(acpiID, "QCOM") { self = .qualcomm }
        else if Bytes.hasPrefix(acpiID, "INT") { self = .intel }
        else if Bytes.hasPrefix(acpiID, "AMD") { self = .amd }
        else if Bytes.hasPrefix(acpiID, "NVDA") { self = .nvidia }
        else if Bytes.hasPrefix(acpiID, "ARMH") { self = .arm }
        else if Bytes.hasPrefix(acpiID, "MSFT") { self = .microsoft }
        else if Bytes.hasPrefix(acpiID, "PNP") || Bytes.hasPrefix(acpiID, "ACPI") {
            self = .standard
        }
        else if Bytes.hasPrefix(acpiID, "LEN") || Bytes.hasPrefix(acpiID, "LNV") {
            self = .lenovo
        }
        else if Bytes.hasPrefix(acpiID, "BCM") { self = .broadcom }
        else if Bytes.hasPrefix(acpiID, "AMPC") { self = .ampere }
        else if Bytes.equal(acpiID, "LNRO0005") { self = .virtio }
        else { self = .unknown }
    }
}

/// How a device was discovered and how its identity is encoded.
public enum DeviceBus: UInt8, Equatable {
    case deviceTree = 1
    case acpi
    case pci
    case virtio
    case usb
    case i2c
    case spi
    /// A CPU feature such as FEAT_RNG or an architectural timer.
    case architectural
    /// A service reached through a firmware call such as PSCI or SMCCC.
    case firmwareCall
    /// A resource handed over by boot firmware, such as a UEFI framebuffer.
    case bootFirmware
    /// A channel to a coprocessor, such as GLINK or rpmsg.
    case remoteChannel
    /// A service inside a trusted execution environment.
    case trustedService

    public var label: StaticString {
        switch self {
        case .deviceTree: return "dt"
        case .acpi: return "acpi"
        case .pci: return "pci"
        case .virtio: return "virtio"
        case .usb: return "usb"
        case .i2c: return "i2c"
        case .spi: return "spi"
        case .architectural: return "cpu"
        case .firmwareCall: return "fwcall"
        case .bootFirmware: return "boot"
        case .remoteChannel: return "rpmsg"
        case .trustedService: return "tee"
        }
    }
}

/// Bus-neutral identity. Named buses use `name`; numbered buses use
/// `vendorID`, `deviceID`, and a 24-bit `classCode`.
public struct DeviceIdentity: Equatable {
    public var bus: DeviceBus
    public var name: HardwareName
    public var vendorID: UInt16
    public var deviceID: UInt16
    /// PCI class/subclass/interface, or USB class/subclass/protocol.
    public var classCode: UInt32

    public init(
        bus: DeviceBus,
        name: HardwareName = HardwareName(),
        vendorID: UInt16 = 0,
        deviceID: UInt16 = 0,
        classCode: UInt32 = 0
    ) {
        self.bus = bus
        self.name = name
        self.vendorID = vendorID
        self.deviceID = deviceID
        self.classCode = classCode
    }

    public static func named(_ bus: DeviceBus, _ name: StaticString) -> DeviceIdentity {
        DeviceIdentity(bus: bus, name: HardwareName(literal: name))
    }

    public static func pci(vendor: UInt16, device: UInt16, classCode: UInt32) -> DeviceIdentity {
        DeviceIdentity(bus: .pci, vendorID: vendor, deviceID: device, classCode: classCode)
    }

    public static func virtio(_ device: UInt16) -> DeviceIdentity {
        DeviceIdentity(bus: .virtio, vendorID: 0x1af4, deviceID: device)
    }
}

public struct MMIORange: Equatable {
    public var base: UInt64
    public var length: UInt64

    public init(base: UInt64 = 0, length: UInt64 = 0) {
        self.base = base
        self.length = length
    }

    public var isValid: Bool {
        length > 0 && length <= UInt64.max - base
    }

    public func overlaps(_ other: MMIORange) -> Bool {
        guard isValid, other.isValid else { return false }
        return base < other.base + other.length && other.base < base + length
    }
}

public enum InterruptTrigger: UInt8, Equatable {
    case unspecified
    case edgeRising
    case edgeFalling
    case edgeBoth
    case levelHigh
    case levelLow
}

public enum InterruptDomain: UInt8, Equatable {
    case none
    /// Architectural GIC INTID or x86 global system interrupt.
    case system
    /// Message-signaled interrupt owned by the parent bus.
    case message
    /// Line on a GPIO or secondary controller named by `controller`.
    case secondary
}

public struct InterruptRoute: Equatable {
    public var domain: InterruptDomain
    public var trigger: InterruptTrigger
    public var number: UInt32
    public var controller: UInt32

    public init(
        domain: InterruptDomain = .none,
        number: UInt32 = 0,
        trigger: InterruptTrigger = .unspecified,
        controller: UInt32 = 0
    ) {
        self.domain = domain
        self.number = number
        self.trigger = trigger
        self.controller = controller
    }
}

public enum DMATranslation: UInt8, Equatable {
    /// The device performs no DMA.
    case none
    case identity
    case busWindow
    case iommu
}

public struct DMARequirements: Equatable {
    public var translation: DMATranslation
    public var addressBits: UInt8
    public var coherent: Bool
    /// IOMMU stream or requester identifier when `translation == .iommu`.
    public var streamID: UInt32

    public init(
        translation: DMATranslation = .none,
        addressBits: UInt8 = 64,
        coherent: Bool = true,
        streamID: UInt32 = 0
    ) {
        self.translation = translation
        self.addressBits = addressBits
        self.coherent = coherent
        self.streamID = streamID
    }
}

/// Services a device needs from the platform before or while it is driven.
public struct DeviceRequirements: Equatable {
    public var bits: UInt16

    public init(bits: UInt16 = 0) { self.bits = bits }

    public static var none: DeviceRequirements { DeviceRequirements() }
    /// A vendor firmware image must be supplied.
    public static var firmware: DeviceRequirements { DeviceRequirements(bits: 1 << 0) }
    /// The secure world must authenticate and start that image.
    public static var secureAuthentication: DeviceRequirements { DeviceRequirements(bits: 1 << 1) }
    public static var clocks: DeviceRequirements { DeviceRequirements(bits: 1 << 2) }
    public static var powerDomain: DeviceRequirements { DeviceRequirements(bits: 1 << 3) }
    public static var regulators: DeviceRequirements { DeviceRequirements(bits: 1 << 4) }
    public static var remoteProcessor: DeviceRequirements { DeviceRequirements(bits: 1 << 5) }

    public func union(_ other: DeviceRequirements) -> DeviceRequirements {
        DeviceRequirements(bits: bits | other.bits)
    }

    public func contains(_ other: DeviceRequirements) -> Bool {
        bits & other.bits == other.bits
    }
}

/// Generation-tagged reference to a registry slot.
public struct DeviceHandle: Equatable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    init(slot: Int, generation: UInt32) {
        rawValue = UInt64(generation) << 32 | UInt64(slot + 1)
    }

    public static var invalid: DeviceHandle { DeviceHandle(rawValue: 0) }
    public var isValid: Bool { rawValue & 0xffff_ffff != 0 }
    var slot: Int { Int(rawValue & 0xffff_ffff) - 1 }
    var generation: UInt32 { UInt32(truncatingIfNeeded: rawValue >> 32) }
}

/// Everything discovery knows about one device before a driver binds it.
public struct DeviceDescriptor: Equatable {
    public var identity: DeviceIdentity
    public var deviceClass: DeviceClass
    public var vendor: HardwareVendor
    public var requirements: DeviceRequirements
    public var registers: MMIORange
    public var auxiliaryRegisters: MMIORange
    public var interrupt: InterruptRoute
    public var dma: DMARequirements
    public var parent: DeviceHandle
    /// Bus address: packed PCI segment/bus/device/function, I2C address, or
    /// the ordinal of this device within its discovery source.
    public var location: UInt64

    public init(
        identity: DeviceIdentity,
        deviceClass: DeviceClass = .unknown,
        vendor: HardwareVendor = .unknown,
        requirements: DeviceRequirements = .none,
        registers: MMIORange = MMIORange(),
        auxiliaryRegisters: MMIORange = MMIORange(),
        interrupt: InterruptRoute = InterruptRoute(),
        dma: DMARequirements = DMARequirements(),
        parent: DeviceHandle = .invalid,
        location: UInt64 = 0
    ) {
        self.identity = identity
        self.deviceClass = deviceClass
        self.vendor = vendor
        self.requirements = requirements
        self.registers = registers
        self.auxiliaryRegisters = auxiliaryRegisters
        self.interrupt = interrupt
        self.dma = dma
        self.parent = parent
        self.location = location
    }
}
