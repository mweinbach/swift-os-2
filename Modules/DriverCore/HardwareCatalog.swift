public struct HardwareClassification: Equatable {
    public var deviceClass: DeviceClass
    public var vendor: HardwareVendor
    public var requirements: DeviceRequirements

    public init(
        _ deviceClass: DeviceClass,
        _ vendor: HardwareVendor,
        _ requirements: DeviceRequirements = .none
    ) {
        self.deviceClass = deviceClass
        self.vendor = vendor
        self.requirements = requirements
    }
}

/// Maps firmware and bus identifiers to device classes. Classification only
/// describes hardware; it never implies that a driver exists.
///
/// Table rows are `pattern class [flags]`. A pattern may hold one `*`.
/// Flags: f firmware, s secure authentication, c clocks, p power domain,
/// r regulators, d remote processor.
public enum HardwareCatalog {
    static var deviceTreeTable: StaticString {
        """
        arm,gic-v3 irq
        arm,gic-v3-its irq
        arm,gic-400 irq
        arm,cortex-a15-gic irq
        arm,armv8-timer timer
        arm,armv7-timer-mem timer
        arm,pl011 serial
        arm,pl011-axi serial
        arm,sbsa-uart serial
        ns16550a serial
        arm,pl031 rtc
        arm,sbsa-gwdt watchdog
        arm,psci* firmware
        arm,scmi perf
        arm,scmi-smc perf
        arm,scmi-smc-param perf
        arm,smmu-v3 iommu
        arm,mmu-500 iommu
        arm,smmu-v2 iommu
        arm,mmu-401 iommu
        linaro,optee-tz secure-world
        tcg,tpm-tis-mmio tpm
        pci-host-ecam-generic pci-host
        pci-host-cam-generic pci-host
        generic-xhci usb-host
        snps,dwc3 usb-host
        snps,designware-i2c i2c
        snps,dw-apb-ssi spi
        simple-framebuffer display
        hid-over-i2c input
        gpio-keys input
        regulator-fixed regulator
        fixed-clock clock
        pwm-fan cooling
        qemu,fw-cfg-mmio firmware
        qcom,scm secure-world
        qcom,trng entropy
        qcom,qce crypto
        qcom,qfprom fuses
        qcom,smmu-500 iommu
        qcom,kpss-wdt watchdog
        qcom,geni-debug-uart serial c
        qcom,geni-uart serial c
        qcom,geni-i2c i2c c
        qcom,geni-spi spi c
        qcom,*-gcc clock
        qcom,*-dispcc clock c
        qcom,*-gpucc clock c
        qcom,*-rpmh-clk clock
        qcom,*-rpmhpd power-domain
        qcom,rpmh-rsc power-domain
        qcom,*-tlmm pinctrl
        qcom,pdc irq
        qcom,ipcc mailbox
        qcom,*-cpucp-mbox mailbox
        qcom,aoss-qmp mailbox
        qcom,*-spmi-pmic-arb spmi
        qcom,*-gpi-dma dma c
        qcom,bam-v1.7.0 dma c
        qcom,tsens-v2 thermal
        qcom,pcie-x1e80100 pci-host cpr
        qcom,glymur-pcie pci-host cpr
        qcom,snps-dwc3 usb-host cp
        qcom,sdhci-msm-v5 storage cpr
        qcom,ufshc storage cpr
        qcom,adreno gpu fcpr
        qcom,*-mdss display cp
        qcom,*-adsp-pas remoteproc fs
        qcom,*-gpdsp-pas dsp fs
        qcom,*-cdsp-pas npu fs
        qcom,*-soccp-pas remoteproc fs
        qcom,pmic-glink power-supply d
        qcom,*-sndcard audio d
        qcom,wcn7850-bt bluetooth fr
        pci17cb,1107 wifi fr
        nvidia,tegra186-bpmp remoteproc
        nvidia,tegra186-bpmp-thermal thermal d
        nvidia,tegra186-bpmp-i2c i2c d
        nvidia,tegra194-hsp mailbox
        nvidia,tegra194-tcu serial d
        nvidia,tegra20-rtc rtc
        nvidia,tegra234-pmc power-domain
        nvidia,tegra234-gpio gpio
        nvidia,tegra234-gpio-aon gpio
        nvidia,tegra234-gpcdma dma
        nvidia,smmu-500 iommu
        nvidia,tegra234-se-aes crypto
        nvidia,tegra234-se-hash crypto
        nvidia,tegra234-efuse fuses
        nvidia,tegra234-pcie pci-host cp
        nvidia,tegra234-xusb usb-host fcp
        nvidia,tegra186-sdhci storage c
        nvidia,tegra234-mgbe ethernet cp
        nvidia,tegra194-i2c i2c c
        nvidia,tegra234-hda audio cp
        nvidia,tegra234-host1x gpu cp
        brcm,bcm2711-rng200 entropy
        brcm,bcm2711-thermal thermal
        brcm,bcm2712-pm watchdog
        brcm,bcm2835-mbox mailbox
        brcm,bcm2835-usb usb-device
        brcm,bcm2712-sdhci storage
        brcm,bcm2712-pcie pci-host
        brcm,bcm2712-iommu iommu
        brcm,bcm2712-mip irq
        brcm,2712-v3d gpu
        brcm,bcm2712-hvs display
        brcm,brcmstb-gpio gpio
        brcm,bcm7445-gpio gpio
        brcm,brcmstb-i2c i2c
        brcm,brcmstb-reset reset
        raspberrypi,rp1-gem ethernet c
        raspberrypi,rp1-clocks clock
        raspberrypi,rp1-gpio gpio
        raspberrypi,rp1-cfe camera c
        apple,aic irq
        apple,aic2 irq
        apple,*-sart iommu
        apple,*-dart iommu
        apple,nvme-ans2 storage
        apple,wdt watchdog
        apple,asc-mailbox-v4 mailbox
        apple,pinctrl pinctrl
        apple,pcie pci-host
        lenovo,yoga-slim7x-gen11-ec ec
        qcom.tz.tpm tpm
        qcom,cmd-db firmware
        qcom,smem shared-memory
        qcom,smp2p mailbox
        qcom,tcsr-mutex hwlock
        qcom,*-tcsr clock
        qcom,*-camcc clock c
        qcom,*-videocc clock c
        qcom,*-evacc clock c
        qcom,*-gxclkctl clock c
        qcom,*-lpasscc clock c
        qcom,*-lpassaudiocc clock c
        qcom,*-clk-virt interconnect
        qcom,*-mc-virt interconnect
        qcom,*-cnoc-main interconnect
        qcom,*-cnoc-cfg interconnect
        qcom,*noc interconnect
        qcom,bcm-voter interconnect
        qcom,*-rpmh-regulators regulator
        qcom,wcn7850-pmu regulator
        qcom,*-phy phy c
        qcom,*-eusb2-repeater phy r
        qcom,geni-se-qup bridge c
        qcom,adreno-gmu perf fcp
        qcom,*-bwmon pmu
        arm,armv8-pmuv3 pmu
        qcom,*-llcc cache
        qcom,*-fastrpc rpc d
        qcom,fastrpc rpc d
        qcom,gpr rpc d
        qcom,q6apm audio d
        qcom,q6apm-dais audio d
        qcom,q6prm clock d
        qcom,q6prm-lpass-clocks clock d
        qcom,soundwire-v* audio c
        sdw* audio
        qcom,*-lpass-wsa-macro audio c
        qcom,*-lpass-va-macro audio c
        qcom,*-lpass-rx-macro audio c
        qcom,*-lpass-tx-macro audio c
        qcom,*-lpi-pinctrl pinctrl
        qcom,*-dpu display c
        qcom,*-dp display c
        qcom,*-edp display c
        qcom,*-dsi-ctrl display c
        samsung,atna* display r
        edp-panel display r
        qcom,spmi-pmic pmic
        qcom,spmi-temp-alarm thermal
        qcom,spmi-gpio gpio
        qcom,pmk8350-pwrkey input
        qcom,pmk8350-rtc rtc
        qcom,pm8941-rtc rtc
        qcom,pm8010-i2c pmic
        qcom,pm8008 pmic
        ovti,ov08x40 camera cr
        ovti,ov02c10 camera cr
        qcom,*-camss isp cp
        qcom,*-cci i2c c
        qcom,*-venus video fscp
        qcom,*-iris video fscp
        qcom,wcn6855-bt bluetooth fr
        qcom,wcn6750-bt bluetooth fr
        pciclass,0604 pci-bridge
        usb-c-connector usb-c
        gpio-leds led
        """
    }

    static var acpiTable: StaticString {
        """
        PNP0C0A power-supply
        QEMU0002 firmware
        ACPI0003 power-supply
        PNP0C0B cooling
        PNP0C0C input
        PNP0C0D input
        PNP0C0E input
        PNP0C09 ec
        PNP0C50 input
        ACPI0C50 input
        PNP0A08 pci-host
        PNP0A03 pci-host
        PNP0D10 usb-host
        PNP0D15 usb-host
        PNP0D40 storage
        PNP0501 serial
        PNP0B00 rtc
        ACPI000E rtc
        MSFT0101 tpm
        ARMH0011 serial
        PNP0CA0 power-supply
        PNP0CA1 usb-host
        PNP0CA2 spmi
        PNP0CA3 power-supply
        PNP0D80 power-domain
        ACPI0011 input
        QCOM0F0A dma
        QCOM0F0B spmi
        QCOM0F0C gpio
        QCOM0F10 i2c
        QCOM0F16 serial
        QCOM0F1B remoteproc fs
        QCOM0F25 isp
        QCOM0F32 camera
        ACPI0015 usb4
        USBC000 usb-c
        QCOM0FC1 isp
        QCOM0FD7 isp
        QCOM0F33 isp
        QCOM0F06 camera
        QCOM0F99 camera
        QCOM0F26 camera
        OVTI08F4 camera
        OVTI02C1 camera
        QCOM0F36 gpu f
        QCOM1001 secure-world
        QCOM0F84 mailbox
        QCOM0F88 dma
        QCOM0F83 cache
        QCOM0F2B pmic
        QCOM103D crypto
        QCOM0F58 thermal
        QCOM0F59 thermal
        QCOM0FE7 thermal
        QCOM0F91 thermal
        QCOM0FB5 thermal
        QCOM0F6B bluetooth f
        QCOM0F85 entropy
        QCOM0F8B usb-host
        QCOM0F8C usb-host
        QCOM0FED usb-host
        QCOM0F8D security-proc fs
        QCOM0F8E power-supply d
        QCOM0FA6 npu fs
        QCOM0FCA cellular f
        QCOM1036 remoteproc fs
        QCOM1045 audio d
        QCOM1046 mailbox
        QCOM24A5 storage
        QCOM0220 i2c
        QCOM0411 i2c
        QCOM2066 bluetooth f
        QCOM6390 bluetooth f
        INTC105E pinctrl
        INTC105F pinctrl
        INTC1082 pinctrl
        INTC1083 pinctrl
        INTC1041 thermal
        INTC1042 thermal
        INTC1068 thermal
        INTC10A0 thermal
        INTC10D4 thermal
        INTC1070 input
        INTC1078 input
        INTC10CC input
        INT33A1 power-domain
        INT3432 i2c
        INT3434 serial
        INT3436 storage
        AMDI0010 i2c
        AMDI0019 i2c
        AMDI0510 i2c
        AMDI0020 serial
        AMDI0022 serial
        AMDI0030 gpio
        AMDI0031 gpio
        AMDI0040 storage
        AMDI0062 spi
        AMDI0009 power-domain
        AMDI000A power-domain
        AMDI0102 thermal
        AMDI0103 thermal
        NVDA0101 i2c
        NVDA0201 i2c
        NVDA0301 i2c
        NVDA2017 i2c
        NVDA0108 gpio
        NVDA0208 gpio
        NVDA0308 gpio
        NVDA0408 gpio
        NVDA0508 gpio
        NVDA0608 gpio
        NVDA200C iommu
        """
    }

    public static func classify(_ identity: DeviceIdentity) -> HardwareClassification {
        switch identity.bus {
        case .pci:
            return classifyPCI(vendor: identity.vendorID, device: identity.deviceID, classCode: identity.classCode)
        case .virtio:
            return HardwareClassification(classifyVirtIO(identity.deviceID), .virtio)
        case .usb:
            return classifyUSB(vendor: identity.vendorID, classCode: identity.classCode)
        case .deviceTree, .acpi, .i2c, .spi, .architectural, .firmwareCall, .bootFirmware, .remoteChannel, .trustedService:
            var storage = NameScratch()
            return withUnsafeMutableBytes(of: &storage) { bytes in
                let length = Int(identity.name.count)
                var index = 0
                while index < length {
                    bytes[index] = identity.name.byte(at: index)
                    index += 1
                }
                let name = UnsafeRawBufferPointer(start: bytes.baseAddress, count: length)
                return identity.bus == .acpi ? classifyACPI(name) : classifyCompatible(name)
            }
        }
    }

    private struct NameScratch {
        var a: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0)
    }

    /// Fills class, vendor, and requirements from the catalog.
    public static func classified(_ descriptor: DeviceDescriptor) -> DeviceDescriptor {
        let found = classify(descriptor.identity)
        var result = descriptor
        if result.deviceClass == .unknown { result.deviceClass = found.deviceClass }
        if result.vendor == .unknown { result.vendor = found.vendor }
        result.requirements = result.requirements.union(found.requirements)
        return result
    }

    public static func classifyCompatible(_ name: UnsafeRawBufferPointer) -> HardwareClassification {
        var vendor = HardwareVendor(compatible: name)
        guard let row = lookup(name, in: Bytes.view(deviceTreeTable)) else {
            return HardwareClassification(.unknown, vendor)
        }
        if vendor == .unknown {
            vendor = Bytes.hasPrefix(name, "pci17cb,") ? .qualcomm : .standard
        }
        return HardwareClassification(row.0, vendor, row.1)
    }

    public static func classifyACPI(_ name: UnsafeRawBufferPointer) -> HardwareClassification {
        let vendor: HardwareVendor = Bytes.hasPrefix(name, "QEMU") ? .qemu : HardwareVendor(acpiID: name)
        guard let row = lookup(name, in: Bytes.view(acpiTable)) else {
            return HardwareClassification(.unknown, vendor)
        }
        return HardwareClassification(row.0, vendor, row.1)
    }

    /// Visits every exact Device Tree compatible in the catalog.
    public static func forEachExactCompatible(_ body: (UnsafeRawBufferPointer, DeviceClass) -> Void) {
        forEachRow(Bytes.view(deviceTreeTable)) { pattern, deviceClass, _ in
            var index = 0
            while index < pattern.count {
                if pattern[index] == 0x2a { return true }
                index += 1
            }
            body(pattern, deviceClass)
            return true
        }
    }

    public static func classifyVirtIO(_ device: UInt16) -> DeviceClass {
        switch device {
        case 1: return .ethernet
        case 2, 8: return .storage
        case 3: return .serial
        case 4: return .entropySource
        case 16: return .gpu
        case 18: return .input
        case 20: return .cryptoEngine
        case 23: return .iommu
        case 25: return .audio
        case 41: return .gpioController
        default: return .unknown
        }
    }

    public static func classifyPCI(vendor: UInt16, device: UInt16, classCode: UInt32) -> HardwareClassification {
        let maker = HardwareVendor(pciVendorID: vendor)
        switch (vendor, device) {
        case (0x17cb, 0x1101), (0x17cb, 0x1103), (0x17cb, 0x1104), (0x17cb, 0x1107):
            return HardwareClassification(.wireless, maker, .firmware)
        case (0x8086, 0x7d1d), (0x8086, 0xad1d), (0x8086, 0x643e), (0x8086, 0xb03e),
             (0x1022, 0x1502), (0x1022, 0x17f0):
            return HardwareClassification(.neuralAccelerator, maker, .firmware)
        case (0x8086, 0x7e70), (0x8086, 0xa870), (0x8086, 0xe370), (0x8086, 0xe470),
             (0x1022, 0x1486), (0x1022, 0x15c7), (0x1022, 0x1649), (0x1022, 0x17e0):
            return HardwareClassification(.securityProcessor, maker)
        case (0x14c3, 0x7925), (0x10ec, 0x8922):
            return HardwareClassification(.wireless, maker, .firmware)
        default:
            break
        }
        if vendor == 0x1af4 {
            // Transitional IDs 0x1000-0x103f; modern IDs are 0x1040 + type.
            switch device {
            case 0x1000: return HardwareClassification(.ethernet, .virtio)
            case 0x1001: return HardwareClassification(.storage, .virtio)
            case 0x1003: return HardwareClassification(.serial, .virtio)
            case 0x1005: return HardwareClassification(.entropySource, .virtio)
            case 0x1040...0x107f:
                return HardwareClassification(classifyVirtIO(device - 0x1040), .virtio)
            default: break
            }
        }

        let base = (classCode >> 16) & 0xff
        let sub = (classCode >> 8) & 0xff
        let interface = classCode & 0xff
        let gpuFirmware: DeviceRequirements =
            (maker == .nvidia || maker == .amd || maker == .intel || maker == .qualcomm) ? .firmware : .none
        switch (base, sub) {
        case (0x01, _): return HardwareClassification(.storage, maker)
        case (0x02, 0x00): return HardwareClassification(.ethernet, maker)
        case (0x02, 0x80): return HardwareClassification(.wireless, maker, .firmware)
        case (0x03, _): return HardwareClassification(.gpu, maker, gpuFirmware)
        case (0x04, 0x01), (0x04, 0x03): return HardwareClassification(.audio, maker)
        case (0x04, 0x00): return HardwareClassification(.videoCodec, maker)
        case (0x06, 0x00): return HardwareClassification(.pciHost, maker)
        case (0x06, 0x04): return HardwareClassification(.pciBridge, maker)
        case (0x07, 0x00): return HardwareClassification(.serial, maker)
        case (0x08, 0x06): return HardwareClassification(.iommu, maker)
        case (0x0c, 0x03):
            return HardwareClassification(interface == 0x40 ? .usb4Router : .usbHost, maker)
        case (0x0c, 0x05): return HardwareClassification(.i2cController, maker)
        case (0x0d, 0x11): return HardwareClassification(.bluetooth, maker)
        case (0x0d, 0x20), (0x0d, 0x21): return HardwareClassification(.wireless, maker, .firmware)
        case (0x10, _): return HardwareClassification(.cryptoEngine, maker)
        case (0x12, _): return HardwareClassification(.neuralAccelerator, maker, .firmware)
        default: return HardwareClassification(.unknown, maker)
        }
    }

    public static func classifyUSB(vendor: UInt16, classCode: UInt32) -> HardwareClassification {
        let maker: HardwareVendor
        switch vendor {
        case 0x8087: maker = .intel
        case 0x0cf3: maker = .qualcomm
        case 0x0bda: maker = .realtek
        case 0x0e8d: maker = .mediatek
        case 0x05ac: maker = .apple
        case 0x0955: maker = .nvidia
        case 0x0a5c: maker = .broadcom
        default: maker = .unknown
        }
        switch ((classCode >> 16) & 0xff, (classCode >> 8) & 0xff) {
        case (0x01, _): return HardwareClassification(.audio, maker)
        case (0x02, 0x06), (0x02, 0x0d): return HardwareClassification(.ethernet, maker)
        case (0x02, 0x02): return HardwareClassification(.serial, maker)
        case (0x03, _): return HardwareClassification(.input, maker)
        case (0x08, _): return HardwareClassification(.storage, maker)
        case (0x0e, _): return HardwareClassification(.camera, maker)
        case (0xe0, 0x01): return HardwareClassification(.bluetooth, maker, .firmware)
        default: return HardwareClassification(.unknown, maker)
        }
    }

    // MARK: Table parsing

    static func deviceClass(named label: UnsafeRawBufferPointer) -> DeviceClass? {
        var raw: UInt8 = 1
        while let candidate = DeviceClass(rawValue: raw) {
            if Bytes.equal(label, candidate.label) { return candidate }
            raw += 1
        }
        return nil
    }

    static func requirements(_ flags: UnsafeRawBufferPointer) -> DeviceRequirements {
        var result = DeviceRequirements.none
        var index = 0
        while index < flags.count {
            switch flags[index] {
            case 0x66: result = result.union(.firmware)
            case 0x73: result = result.union(.secureAuthentication)
            case 0x63: result = result.union(.clocks)
            case 0x70: result = result.union(.powerDomain)
            case 0x72: result = result.union(.regulators)
            case 0x64: result = result.union(.remoteProcessor)
            default: break
            }
            index += 1
        }
        return result
    }

    static func patternMatches(_ pattern: UnsafeRawBufferPointer, _ name: UnsafeRawBufferPointer) -> Bool {
        var star = 0
        while star < pattern.count && pattern[star] != 0x2a { star += 1 }
        if star == pattern.count { return Bytes.equal(pattern, name) }
        let suffix = pattern.count - star - 1
        guard name.count >= star + suffix else { return false }
        var index = 0
        while index < star {
            if pattern[index] != name[index] { return false }
            index += 1
        }
        index = 0
        while index < suffix {
            if pattern[star + 1 + index] != name[name.count - suffix + index] { return false }
            index += 1
        }
        return true
    }

    private static func lookup(
        _ name: UnsafeRawBufferPointer,
        in table: UnsafeRawBufferPointer
    ) -> (DeviceClass, DeviceRequirements)? {
        guard name.count > 0 else { return nil }
        var found: (DeviceClass, DeviceRequirements)?
        walk(table) { pattern, label, flags in
            guard patternMatches(pattern, name) else { return true }
            if let deviceClass = deviceClass(named: label) {
                found = (deviceClass, requirements(flags))
            }
            return false
        }
        return found
    }

    static func forEachRow(
        _ table: UnsafeRawBufferPointer,
        _ body: (UnsafeRawBufferPointer, DeviceClass, DeviceRequirements) -> Bool
    ) {
        walk(table) { pattern, label, flags in
            body(pattern, deviceClass(named: label) ?? .unknown, requirements(flags))
        }
    }

    /// Returns the number of rows whose class label does not resolve.
    public static func invalidRowCount() -> Int {
        var invalid = 0
        forEachRow(Bytes.view(deviceTreeTable)) { _, c, _ in
            if c == .unknown { invalid += 1 }
            return true
        }
        forEachRow(Bytes.view(acpiTable)) { _, c, _ in
            if c == .unknown { invalid += 1 }
            return true
        }
        return invalid
    }

    private static func walk(
        _ table: UnsafeRawBufferPointer,
        _ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer, UnsafeRawBufferPointer) -> Bool
    ) {
        var cursor = 0
        func token() -> UnsafeRawBufferPointer {
            let start = cursor
            while cursor < table.count && table[cursor] != 0x20 && table[cursor] != 0x0a {
                cursor += 1
            }
            let result = UnsafeRawBufferPointer(rebasing: table[start..<cursor])
            if cursor < table.count && table[cursor] == 0x20 { cursor += 1 }
            return result
        }
        while cursor < table.count {
            let pattern = token()
            let label = token()
            let flags = token()
            if cursor < table.count && table[cursor] == 0x0a { cursor += 1 }
            if pattern.count > 0 && !body(pattern, label, flags) { return }
        }
    }
}
