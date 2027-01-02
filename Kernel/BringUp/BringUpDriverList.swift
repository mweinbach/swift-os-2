import SwiftOSDriverCore
import SwiftOSFirmware

/// Platform services that several drivers share.
struct BringUpShared {
    var hub: UnsafeMutablePointer<CoreHub>?
    var hubTried = false
    var faults = 0
    var clockFaults = 0
    var readsFailed = false
    var system: UnsafeMutablePointer<CoreLink>?
    var ports: UnsafeMutablePointer<BringUpPorts>?
    var pmic: UnsafeMutablePointer<BringUpPMIC>?
    var iommus: UnsafeMutablePointer<BringUpIOMMUs>?
    var buses = FixedList<CoreI2C>(UnsafeMutableBufferPointer(start: nil, count: 0))
    var radioPower: UnsafeMutablePointer<CoreRadioPower>?
    var typing: UnsafeMutablePointer<BringUpConsoleInput>?
    var pci = FixedList<UnsafeMutablePointer<BringUpPCI>>(UnsafeMutableBufferPointer(start: nil, count: 0))
    var console: UnsafeMutablePointer<BringUpConsole>?
    var compute: UnsafeMutablePointer<BringUpDSP>?
    var audio: UnsafeMutablePointer<BringUpDSP>?
    var network: UnsafeMutablePointer<BringUpNetwork<CoreMLME>>?
    var files: UnsafeMutablePointer<BringUpFiles>?
    var usbDisk: (UnsafeMutablePointer<BringUpUSBBus>, UnsafeMutablePointer<CoreUSBDisk>)?
    var alwaysOn: UnsafeMutablePointer<CoreAOSS>?
    var installation: UnsafeMutablePointer<BringUpSystem>?
    var shell: UnsafeMutablePointer<BringUpShell>?
    var display: UnsafeMutablePointer<BringUpDisplay>?
    var vulkan: UnsafeMutablePointer<BringUpVulkan>?
}

extension BringUpDrivers {
    /// Suppliers come before the drivers that use them.
    func startAll() {
        d.pointee.shared.buses = FixedList(table(CoreI2C.self, 8))
        d.pointee.shared.pci = FixedList(table(UnsafeMutablePointer<BringUpPCI>.self, 8))
        driver("clocks", explicit: true) { surveyClocks() }
        driver("smmu") { inspectIOMMUs() }
        driver("battery") { startBattery() }
        let plan = core.host.plan
        driver("link") { startLink() || (plan.resident && awaitLink()) }
        driver("pmic") { startPMIC() }
        driver("display", also: wants("gpu") && !wants("modeset") && core.host.record.framebuffer != nil) { startDisplay(cold: false) }
        driver("modeset", explicit: true) { startDisplay(cold: true) }
        // With files, input waits so that its firmware can come from the drive.
        let late = wantsFiles
        if !late { startPeripherals() }
        driver("disk", also: plan.installed) { openInstallation() }
        driver("pcie") { startPCI() }
        driver("usb", also: wants("fs")) { startUSB() }
        driver("fs", also: plan.installed, budget: 60) { startFiles() }
        if late { startPeripherals() }
        driver("wifi", budget: 120) { startWireless() }
        driver("gpu", budget: 60) { startGPU() }
        driver("bt", budget: 60) { startBluetooth() }
        driver("camera", budget: 60) { startCamera() }
        driver("audio", budget: 90) { startAudio() }
        driver("npu", budget: 90) { startNeural() }
    }

    func startPeripherals() {
        driver("input") { startInput() }
        driver("ec") { startEC() }
    }
}
