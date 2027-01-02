public enum USBGlueStep: UInt8 {
    case off, domain, reset, clocks, identify, pipeClock, phy, role, core, ready, failed
}

/// Qualcomm wrapper around a DWC3 core (qcom,snps-dwc3). `regs` covers the
/// whole node, including the QSCRATCH block at 0xf8800.
public struct USBQualcommGlue<R: RegisterAccess, P: DeviceResources, C: DriverClock, X: PHYDriver>: USBRoleSwitch {
    static var scratch: UInt64 { 0xf8800 }
    public var core: DWC3Global<R, C>
    public var resources: P
    public var phy: X
    /// Space-separated clock names from the device tree.
    public var clocks: StaticString = "cfg_noc core iface sleep mock_utmi noc_aggr_north noc_aggr_south"
    public var coreHertz: UInt64 = 200_000_000
    /// Clock the core's PIPE side from UTMI. Required without a USB3 PHY.
    public var utmiOnly: Bool
    /// True while the running core is clocked from UTMI.
    public private(set) var highSpeedOnly = true
    /// Leave a controller that firmware set up untouched by the block reset.
    public var keepFirmwareState = false
    public private(set) var role = USBRole.none
    public private(set) var step = USBGlueStep.off
    public private(set) var failedStep = USBGlueStep.off
    public private(set) var lastError: UInt32 = 0
    public private(set) var lastStatus = DriverStatus.success
    var powered = false

    public init(regs: R, resources: P, clock: C, phy: X, utmiOnly: Bool = true) {
        core = DWC3Global(regs: regs, clock: clock); self.resources = resources; self.phy = phy; self.utmiOnly = utmiOnly
    }

    mutating func bits(_ o: UInt64, clear: UInt32 = 0, set: UInt32 = 0) {
        core.regs.modify32(Self.scratch + o, clear: clear, set: set)
        _ = core.regs.read32(Self.scratch + o)
    }

    mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus {
        failedStep = step; lastStatus = s; lastError = raw; step = .failed
        return s
    }

    func check(_ s: DriverStatus) -> DriverStatus { s == .unsupported ? .success : s }

    /// Tells the core that VBUS is present. The board does not wire it.
    public mutating func setVBUS(_ present: Bool) {
        guard powered else { return }
        if present { bits(0x30, set: 1 << 24); bits(0x10, set: 1 << 20 | 1 << 28) }
        else { bits(0x30, clear: 1 << 24); bits(0x10, clear: 1 << 20 | 1 << 28) }
    }

    public mutating func powerOn() -> DriverStatus {
        if powered { return .success }
        step = .domain
        guard core.regs.apertureByteCount >= Self.scratch + 0x400 else { return fail(.invalidArgument) }
        var s = check(resources.setPowerDomain("", on: true))
        guard s == .success else { return fail(s) }
        step = .reset
        if !keepFirmwareState {
            var c = core.clock
            s = check(resources.pulseReset("", microseconds: 20, clock: &c))
            core.clock = c
            guard s == .success else { _ = resources.setPowerDomain("", on: false); return fail(s) }
        }
        step = .clocks
        _ = resources.setClockRate("mock_utmi", hertz: 19_200_000)
        _ = resources.setClockRate("core", hertz: coreHertz)
        s = resources.setClocks(clocks, on: true)
        guard s == .success else {
            _ = resources.setClocks(clocks, on: false); _ = resources.setPowerDomain("", on: false)
            return fail(s)
        }
        powered = true
        step = .identify
        s = core.identify()
        guard s == .success else { let f = fail(s, core.id); unclock(); return f }

        step = .pipeClock
        highSpeedOnly = utmiOnly
        selectPipeClock()
        bits(0x58, set: 0x30) // Acknowledges stale L2 events.

        step = .phy
        s = phy.powerOn()
        guard s == .success else { let f = fail(s); unclock(); return f }
        if !highSpeedOnly && !phy.carriesSuperSpeed {
            highSpeedOnly = true
            selectPipeClock()
        }
        step = .role
        return .success
    }

    mutating func selectPipeClock() {
        let cfg = core.regs.read32(Self.scratch + 0x08)
        if highSpeedOnly || cfg & 9 != 0 {
            bits(0x08, set: 1 << 8)
            core.clock.delay(microseconds: 100)
            if highSpeedOnly { bits(0x08, set: 9) } else { bits(0x08, clear: 9) }
            core.clock.delay(microseconds: 100)
            bits(0x08, clear: 1 << 8)
        }
    }

    mutating func unclock() {
        _ = resources.setClocks(clocks, on: false)
        _ = resources.setPowerDomain("", on: false)
        powered = false
    }

    public mutating func powerOff() -> DriverStatus {
        guard powered else { return .success }
        _ = setRole(.none)
        let s = phy.powerOff()
        unclock()
        step = .off
        return s
    }

    /// Powers up as needed and puts the core in `role`. For `.host` the
    /// xHCI registers at offset 0 are ready afterwards.
    public mutating func setRole(_ next: USBRole) -> DriverStatus {
        if next == .none {
            if powered && role != .none {
                if role == .device { setVBUS(false) }
                _ = core.select(role) // Stops whatever is running.
            }
            role = .none
            return .success
        }
        if next == role { return .success }
        var s = powerOn()
        guard s == .success else { return s }
        if role != .none { _ = setRole(.none) }
        step = .role
        s = check(phy.setMode(UInt32(next.rawValue), flipped: false))
        guard s == .success else { return fail(s) }
        if next == .device { setVBUS(true) }
        step = .core
        s = core.select(next)
        guard s == .success else { setVBUS(false); return fail(s, core.regs.read32(0xc110)) }
        // The core keeps the frame timing its hardware was built with.
        core.configure(DWC3Options(highSpeedOnly: highSpeedOnly), role: next)
        role = next; step = .ready
        return .success
    }

    public mutating func describe(_ w: inout TextWriter) {
        w.text("usb-glue"); w.kv("step", Int(step.rawValue)); w.kv("role", Int(role.rawValue))
        if powered && !highSpeedOnly { w.text(" superspeed") }
        if failedStep != .off { w.kv("failed", Int(failedStep.rawValue)); w.kv("status", lastStatus.label); w.kv("err", hex: UInt64(lastError)) }
        if powered {
            w.kv("cfg", hex: UInt64(core.regs.read32(Self.scratch + 0x08)))
            w.kv("hs", hex: UInt64(core.regs.read32(Self.scratch + 0x10)))
            w.kv("ss", hex: UInt64(core.regs.read32(Self.scratch + 0x30)))
        }
        w.byte(10)
    }
}

/// A DWC3 device controller behind Qualcomm glue. Connecting powers the
/// clocks, PHY, and repeater first.
public struct USBQualcommDevice<R: RegisterAccess, P: DeviceResources, C: DriverClock, X: PHYDriver, M: DeviceDMA>: USBDeviceController {
    public var glue: USBQualcommGlue<R, P, C, X>
    public var device: DWC3DeviceController<R, C, M>

    public init(regs: R, resources: P, clock: C, phy: X, dma: M, utmiOnly: Bool = true) {
        glue = USBQualcommGlue(regs: regs, resources: resources, clock: clock, phy: phy, utmiOnly: utmiOnly)
        device = DWC3DeviceController(regs: regs, clock: clock, dma: dma,
                                      options: DWC3Options(highSpeedOnly: utmiOnly))
    }

    public mutating func connect() -> DriverStatus {
        let s = glue.setRole(.device)
        guard s == .success else { return s }
        device.options.highSpeedOnly = glue.highSpeedOnly
        return device.connect()
    }
    public mutating func disconnect() -> DriverStatus { device.disconnect() }
    public mutating func shutdown() -> DriverStatus {
        let s = device.shutdown()
        let g = glue.powerOff()
        return s == .success ? g : s
    }
    public mutating func setAddress(_ a: UInt8) -> DriverStatus { device.setAddress(a) }
    public mutating func enable(_ e: USBEndpointDescriptor) -> DriverStatus { device.enable(e) }
    public mutating func queue(endpoint: UInt8, _ b: DMABuffer) -> DriverStatus { device.queue(endpoint: endpoint, b) }
    public mutating func stall(endpoint: UInt8) -> DriverStatus { device.stall(endpoint: endpoint) }
    public mutating func nextEvent() -> USBDeviceEvent { device.nextEvent() }
    public var speed: USBSpeed { device.speed }
    public mutating func disable(endpoint: UInt8) -> DriverStatus { device.disable(endpoint: endpoint) }
    public mutating func clearStall(endpoint: UInt8) -> DriverStatus { device.clearStall(endpoint: endpoint) }
    public mutating func controlReply(_ d: UnsafeRawBufferPointer) -> DriverStatus { device.controlReply(d) }
    public mutating func controlReceive() -> DriverStatus { device.controlReceive() }
    public var controlData: UnsafeRawBufferPointer { device.controlData }
    public mutating func controlAcknowledge() -> DriverStatus { device.controlAcknowledge() }
    public mutating func describe(_ w: inout TextWriter) { glue.describe(&w); device.describe(&w) }
}
