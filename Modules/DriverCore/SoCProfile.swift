public enum CPUArchitecture: UInt8, Equatable {
    case aarch64
    case x86_64
}

public enum FirmwareDescription: UInt8, Equatable {
    case deviceTree
    case acpi
    /// Firmware publishes ACPI, but full peripheral support needs a
    /// board-specific Device Tree supplied by the loader.
    case acpiWithBoardDeviceTree
}

public enum SoCFamily: UInt8, Equatable {
    case unknown
    case qemuVirt
    case bcm2712
    case snapdragonX1
    case snapdragonX2Glymur
    case snapdragonX2Mahua
    case snapdragonX2Kalambo
    case qualcommGeneric
    case nvidiaTegra234
    case nvidiaGeneric
    case intelGeneric
    case amdGeneric
    case appleSilicon
}

/// What a platform is expected to provide. This guides bring-up policy and
/// reporting; concrete resources still come from firmware discovery.
public struct SoCProfile: Equatable {
    public var family: SoCFamily
    public var vendor: HardwareVendor
    public var architecture: CPUArchitecture
    public var firmware: FirmwareDescription
    public var iommu: IOMMUKind?
    public var secureWorld: SecureWorldKind?
    /// Firmware owns carve-outs that fault when mapped or touched.
    public var hasProtectedCarveouts: Bool
    /// Coprocessor firmware is signed per board and must come from the vendor.
    public var requiresBoardFirmware: Bool

    public init(family: SoCFamily) {
        self.family = family
        architecture = .aarch64
        firmware = .deviceTree
        iommu = nil
        secureWorld = nil
        hasProtectedCarveouts = false
        requiresBoardFirmware = false
        switch family {
        case .unknown:
            vendor = .unknown
        case .qemuVirt:
            vendor = .qemu
        case .bcm2712:
            vendor = .broadcom
            iommu = .vendorSpecific
        case .snapdragonX1, .snapdragonX2Glymur, .snapdragonX2Mahua,
             .snapdragonX2Kalambo, .qualcommGeneric:
            vendor = .qualcomm
            firmware = family == .qualcommGeneric ? .deviceTree : .acpiWithBoardDeviceTree
            iommu = .armSMMUv2
            secureWorld = .qualcommSCM
            hasProtectedCarveouts = true
            requiresBoardFirmware = true
        case .nvidiaTegra234, .nvidiaGeneric:
            vendor = .nvidia
            firmware = family == .nvidiaTegra234 ? .deviceTree : .acpi
            iommu = family == .nvidiaTegra234 ? .armSMMUv2 : .armSMMUv3
            requiresBoardFirmware = family == .nvidiaTegra234
        case .intelGeneric:
            vendor = .intel
            architecture = .x86_64
            firmware = .acpi
            iommu = .intelVTd
            secureWorld = .intelManagementEngine
        case .amdGeneric:
            vendor = .amd
            architecture = .x86_64
            firmware = .acpi
            iommu = .amdVi
            secureWorld = .amdSecureProcessor
        case .appleSilicon:
            vendor = .apple
            iommu = .appleDART
            secureWorld = .appleSecureEnclave
            hasProtectedCarveouts = true
            requiresBoardFirmware = true
        }
    }

    public var label: StaticString {
        switch family {
        case .unknown: return "unknown"
        case .qemuVirt: return "qemu-virt"
        case .bcm2712: return "bcm2712"
        case .snapdragonX1: return "snapdragon-x1"
        case .snapdragonX2Glymur: return "snapdragon-x2-glymur"
        case .snapdragonX2Mahua: return "snapdragon-x2-mahua"
        case .snapdragonX2Kalambo: return "snapdragon-x2-kalambo"
        case .qualcommGeneric: return "qualcomm"
        case .nvidiaTegra234: return "tegra234"
        case .nvidiaGeneric: return "nvidia"
        case .intelGeneric: return "intel"
        case .amdGeneric: return "amd"
        case .appleSilicon: return "apple-silicon"
        }
    }

    /// Identifies a family from one root Device Tree compatible.
    public static func family(compatible: UnsafeRawBufferPointer) -> SoCFamily {
        if Bytes.equal(compatible, "linux,dummy-virt") { return .qemuVirt }
        if Bytes.equal(compatible, "brcm,bcm2712") { return .bcm2712 }
        if Bytes.equal(compatible, "qcom,glymur") { return .snapdragonX2Glymur }
        if Bytes.equal(compatible, "qcom,mahua") { return .snapdragonX2Mahua }
        if Bytes.equal(compatible, "qcom,kalambo") { return .snapdragonX2Kalambo }
        if Bytes.hasPrefix(compatible, "qcom,x1e") || Bytes.hasPrefix(compatible, "qcom,x1p")
            || Bytes.hasPrefix(compatible, "qcom,x126") {
            return .snapdragonX1
        }
        if Bytes.hasPrefix(compatible, "qcom,") { return .qualcommGeneric }
        if Bytes.equal(compatible, "nvidia,tegra234") { return .nvidiaTegra234 }
        if Bytes.hasPrefix(compatible, "nvidia,") { return .nvidiaGeneric }
        if Bytes.hasPrefix(compatible, "apple,") { return .appleSilicon }
        return .unknown
    }

    /// Identifies a family from an SMBIOS processor version string carrying a
    /// part number such as `X2E88100` or `X2E-88-100`.
    public static func family(processorName: UnsafeRawBufferPointer) -> SoCFamily {
        if let sku = snapdragonSKU(processorName) {
            switch sku {
            case (2, 0x65, 96), (2, 0x65, 94), (2, 0x65, 90), (2, 0x65, 88):
                return .snapdragonX2Glymur
            case (2, 0x65, 80):
                return .snapdragonX2Mahua
            case (2, 0x70, 42):
                return .snapdragonX2Kalambo
            case (1, _, _):
                return .snapdragonX1
            default:
                return .qualcommGeneric
            }
        }
        if Bytes.containsIgnoringCase(processorName, "snapdragon")
            || Bytes.containsIgnoringCase(processorName, "qualcomm") {
            return .qualcommGeneric
        }
        if Bytes.containsIgnoringCase(processorName, "intel") { return .intelGeneric }
        if Bytes.containsIgnoringCase(processorName, "amd ") { return .amdGeneric }
        if Bytes.containsIgnoringCase(processorName, "nvidia") { return .nvidiaGeneric }
        if Bytes.containsIgnoringCase(processorName, "apple") { return .appleSilicon }
        return .unknown
    }

    /// Parses `X<gen>[E|P]-?<nn>`.
    static func snapdragonSKU(_ text: UnsafeRawBufferPointer) -> (Int, UInt8, Int)? {
        func digit(_ i: Int) -> Int? {
            guard i < text.count, text[i] >= 48, text[i] <= 57 else { return nil }
            return Int(text[i] - 48)
        }
        var i = 0
        while i + 4 < text.count {
            defer { i += 1 }
            guard Bytes.fold(text[i]) == 0x78, i == 0 || text[i - 1] == 0x20 || text[i - 1] == 0x2d,
                  let generation = digit(i + 1)
            else { continue }
            var tier = Bytes.fold(text[i + 2])
            var j = i + 3
            if tier == 0x2d && generation == 1 {
                tier = 0
                j = i + 2
            } else if tier != 0x65 && tier != 0x70 {
                continue
            }
            if text[j] == 0x2d { j += 1 }
            guard let tens = digit(j), let ones = digit(j + 1) else { continue }
            return (generation, tier, tens * 10 + ones)
        }
        return nil
    }
}

/// Decoded AArch64 MIDR_EL1.
public struct ProcessorIdentity: Equatable {
    public var implementer: UInt8
    public var part: UInt16
    public var variant: UInt8
    public var revision: UInt8

    public init(midr: UInt64) {
        implementer = UInt8(truncatingIfNeeded: midr >> 24)
        variant = UInt8((midr >> 20) & 0xf)
        part = UInt16((midr >> 4) & 0xfff)
        revision = UInt8(midr & 0xf)
    }

    public var vendor: HardwareVendor {
        switch implementer {
        case 0x41: return .arm
        case 0x42: return .broadcom
        case 0x4e: return .nvidia
        case 0x51: return .qualcomm
        case 0x61: return .apple
        case 0x6d: return .microsoft
        case 0xc0: return .ampere
        default: return .unknown
        }
    }
}

/// A specific machine recognized from firmware identity.
public enum KnownBoard: UInt8, Equatable {
    case unknown
    case lenovoYogaSlim7xGen11
    case lenovoYogaSlim7xGen9
    case asusZenbookA16

    public var label: StaticString {
        switch self {
        case .unknown: return "unknown"
        case .lenovoYogaSlim7xGen11: return "lenovo-yoga-slim-7x-gen11"
        case .lenovoYogaSlim7xGen9: return "lenovo-yoga-slim-7x-gen9"
        case .asusZenbookA16: return "asus-zenbook-a16"
        }
    }

    public init(compatible: UnsafeRawBufferPointer) {
        if Bytes.equal(compatible, "lenovo,yoga-slim7x-gen11") { self = .lenovoYogaSlim7xGen11 }
        else if Bytes.equal(compatible, "lenovo,yoga-slim7x") { self = .lenovoYogaSlim7xGen9 }
        else if Bytes.equal(compatible, "asus,zenbook-a16-ux3607oa") { self = .asusZenbookA16 }
        else { self = .unknown }
    }

    /// Lenovo stores the machine type in the product name and the marketing
    /// model in the version or family string.
    public init(
        manufacturer: UnsafeRawBufferPointer,
        product: UnsafeRawBufferPointer,
        version: UnsafeRawBufferPointer,
        family: UnsafeRawBufferPointer
    ) {
        func mentions(_ text: StaticString) -> Bool {
            Bytes.containsIgnoringCase(product, text) || Bytes.containsIgnoringCase(version, text)
                || Bytes.containsIgnoringCase(family, text)
        }
        if Bytes.containsIgnoringCase(manufacturer, "lenovo") {
            if mentions("14Q8Y11") || Bytes.hasPrefix(product, "83QR") { self = .lenovoYogaSlim7xGen11 }
            else if mentions("14Q8X9") { self = .lenovoYogaSlim7xGen9 }
            else { self = .unknown }
        } else if Bytes.containsIgnoringCase(manufacturer, "asus") && mentions("UX3607OA") {
            self = .asusZenbookA16
        } else {
            self = .unknown
        }
    }

    /// Device Tree compatible for this board and SoC pairing. One Lenovo
    /// machine type ships with several SoCs, so the board alone is not enough.
    public func deviceTreeCompatible(for family: SoCFamily) -> StaticString? {
        switch (self, family) {
        case (.lenovoYogaSlim7xGen11, .snapdragonX2Glymur): return "lenovo,yoga-slim7x-gen11"
        case (.lenovoYogaSlim7xGen9, .snapdragonX1): return "lenovo,yoga-slim7x"
        case (.asusZenbookA16, .snapdragonX2Glymur): return "asus,zenbook-a16-ux3607oa"
        default: return nil
        }
    }
}
