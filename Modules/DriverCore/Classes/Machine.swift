// A description of one computer in the terms its users and higher layers
// care about: the keyboard, the lid, the left rear port, the NPU. Firmware
// discovery fills it in, and `BoardProfile` adds what firmware leaves out.

/// A GPIO line with its polarity. `controller` is a graph device.
public struct MachinePin: Equatable {
    public var controller: Int32 = -1
    public var line: UInt32 = 0
    public var activeLow = false
    public init() {}
    public init(controller: Int, line: UInt32, activeLow: Bool = false) {
        self.controller = Int32(controller); self.line = line; self.activeLow = activeLow
    }
    public var isPresent: Bool { controller >= 0 }
}

/// A device on an I2C bus.
public struct MachineI2C: Equatable {
    public var bus: Int32 = -1
    public var address: UInt16 = 0
    public var hertz: UInt32 = 0
    public init() {}
    public init(bus: Int, address: UInt16, hertz: UInt32 = 400_000) {
        self.bus = Int32(bus); self.address = address; self.hertz = hertz
    }
    public var isPresent: Bool { bus >= 0 }
}

public struct MachineInput {
    public var kind: InputKind
    public var device: Int32
    public var i2c = MachineI2C()
    /// Register that holds the HID descriptor.
    public var descriptor: UInt16 = 0
    public var interrupt = InterruptRoute()
    public var powerOnMilliseconds: UInt32 = 0
    public var wakes = false
    public init(_ kind: InputKind, device: Int) { self.kind = kind; self.device = Int32(device) }
}

public enum MachineSwitchKind: UInt8 {
    case lid, cameraPrivacy, tabletMode, headphone, microphone, radio, button
    public var label: StaticString {
        switch self {
        case .lid: return "lid"
        case .cameraPrivacy: return "camera-privacy"
        case .tabletMode: return "tablet"
        case .headphone: return "headphone"
        case .microphone: return "microphone"
        case .radio: return "radio"
        case .button: return "button"
        }
    }
}

/// A switch or button wired to a GPIO. An active lid switch means closed.
public struct MachineSwitch {
    public var kind: MachineSwitchKind
    public var pin: MachinePin
    public var code: UInt32
    public var wakes = false
    public init(_ kind: MachineSwitchKind, pin: MachinePin, code: UInt32 = 0) { self.kind = kind; self.pin = pin; self.code = code }
}

public enum PortLocation: UInt8 {
    case unknown, left, leftRear, leftFront, right, rightRear, rightFront, rear, front
    public var label: StaticString {
        switch self {
        case .unknown: return "unknown"
        case .left: return "left"
        case .leftRear: return "left-rear"
        case .leftFront: return "left-front"
        case .right: return "right"
        case .rightRear: return "right-rear"
        case .rightFront: return "right-front"
        case .rear: return "rear"
        case .front: return "front"
        }
    }
}

/// An external USB connector and the controllers behind it.
public struct MachinePort {
    /// Index on the Type-C controller.
    public var index: UInt8
    public var location = PortLocation.unknown
    public var connector: Int32 = -1
    public var usb: Int32 = -1
    public var display: Int32 = -1
    public var canHost = true
    public var canDevice = false
    public var canCharge = false
    public var canSupply = true
    public init(index: UInt8) { self.index = index }
}

public struct MachineRemote {
    public var role: RemoteProcessorRole
    public var device: Int32
    public var firmware = GraphText()
    public var treeFirmware = GraphText()
    public var memory = MMIORange()
    public var treeMemory = MMIORange()
    /// Identifier in shared memory.
    public var peer: UInt16 = 0
    /// Shared memory items and doorbells for state and messages.
    public var stateIn: UInt16 = 0
    public var stateOut: UInt16 = 0
    public var stateBell: UInt32 = 0
    public var messageBell: UInt32 = 0
    public var signals = QualcommRemoteSignals()
    public var watchdog = InterruptRoute()
    /// Firmware starts it before the kernel runs.
    public var prestarted = false
    /// Graph device for remote calls, and how many sessions it offers.
    public var calls: Int32 = -1
    public var callChannel = GraphText()
    public var sessions: UInt8 = 0
    public init(_ role: RemoteProcessorRole, device: Int) { self.role = role; self.device = Int32(device) }
}

public struct MachineCompute {
    public var kind: ComputeEngineKind
    public var device: Int32
    public var model: UInt64 = 0
    /// Power management coprocessor, or -1.
    public var manager: Int32 = -1
    /// Index into `Machine.remotes` when it runs as a coprocessor.
    public var remote: Int32 = -1
    public var points: OperatingPointTable
    public init(_ kind: ComputeEngineKind, device: Int, points: OperatingPointTable) {
        self.kind = kind; self.device = Int32(device); self.points = points
    }
}

public struct MachineRadio {
    public var device: Int32 = -1
    /// PCIe host or serial port it hangs off.
    public var bus: Int32 = -1
    public var enable = MachinePin()
    /// PCI vendor in the high half and device in the low half.
    public var pciID: UInt32 = 0
    public var baud: UInt32 = 0
    public var address: UInt64 = 0
    public init() {}
    public var isPresent: Bool { device >= 0 }
}

public struct MachineDisplay {
    public var controller: Int32 = -1
    public var output: Int32 = -1
    public var panel: Int32 = -1
    public var backlight: Int32 = -1
    public var enable = MachinePin()
    public var externalOutputs: UInt8 = 0
    public init() {}
}

public struct MachineCamera {
    public var sensor: Int32 = -1
    public var processor: Int32 = -1
    public var i2c = MachineI2C()
    public var infrared = false
    public var light = MachinePin()
    public init() {}
}

public struct MachineStorage {
    public var device: Int32
    /// True when `device` is a PCIe host with a drive behind it.
    public var behindPCI = false
    public var lanes: UInt8 = 0
    public var reset = MachinePin()
    public init(device: Int) { self.device = Int32(device) }
}

public struct MachineThermalZone {
    public var name: GraphText
    public var sensor: Int32
    public var index: UInt32
    /// Trip points in millidegrees Celsius, zero when absent.
    public var active: Int32 = 0
    public var passive: Int32 = 0
    public var critical: Int32 = 0
    public var hysteresis: Int32 = 0
    /// Graph device to slow down, or -1.
    public var cooled: Int32 = -1
    public var cooledCore: Int32 = -1

    public init(name: GraphText, sensor: Int, index: UInt32) {
        self.name = name; self.sensor = Int32(sensor); self.index = index
    }

    /// A governor for this zone. Missing lower trips are placed below the
    /// critical one, so throttling always starts before shutdown.
    public func governor(levels: UInt32 = 8) -> ThermalGovernor? {
        guard critical > 0, critical < 250_000 else { return nil }
        let p = passive > 0 && passive < critical ? passive : critical - 15_000
        let a = active > 0 && active < p ? active : p - 20_000
        return ThermalGovernor(activeMilliC: a, passiveMilliC: p, criticalMilliC: critical,
                               hysteresisMilliC: min(max(hysteresis, 0), 20_000), levels: levels)
    }
}

public struct MachineSupply {
    public var name: GraphText
    /// Name inside the controller, and the controller's own identifier.
    public var node: GraphText
    public var group = GraphText()
    public var handle: UInt32
    public var device: Int32
    public var limits: RegulatorLimits
    public var enable = MachinePin()
    public var bootOn = false
    public init(name: GraphText, node: GraphText, handle: UInt32, device: Int, limits: RegulatorLimits) {
        self.name = name; self.node = node; self.handle = handle; self.device = Int32(device); self.limits = limits
    }
}

/// Shared blocks that the rest of the SoC depends on.
public struct MachineFabric {
    public var pins: Int32 = -1
    public var pinCount: UInt32 = 0
    /// Big-endian (first, count) pairs that must never be touched.
    public var reservedPins = GraphText()
    public var sharedMemory = MMIORange()
    public var sharedLock = MMIORange()
    public var sharedLockIndex: UInt32 = 0
    public var resourceTable = MMIORange()
    public var resourceController = MMIORange()
    public var resourceOffset: UInt32 = 0
    public var doorbells = MMIORange()
    public var wakeController: Int32 = -1
    public var performanceMemory = MMIORange()
    public var performanceBell = MMIORange()
    public var performanceChannel: UInt32 = 0
    public init() {}
}

/// Facts about a known board that its firmware description omits.
public struct BoardProfile {
    public var board: KnownBoard
    public var tpm = TPMInterface.unknown
    /// Base address of the PCIe host that carries the internal drive.
    public var storageHost: UInt64 = 0
    public var embeddedControllerBus: UInt64 = 0
    public var embeddedControllerAddress: UInt16 = 0
    public var embeddedControllerPin: UInt32?
    public var cameras: UInt8 = 0
    public var infraredCameras: UInt8 = 0
    public var hasBattery = false
    public var firmwareDirectory: StaticString = ""

    public init(_ board: KnownBoard) {
        self.board = board
        switch board {
        case .lenovoYogaSlim7xGen11:
            tpm = .trustedApplication
            storageHost = 0x1b4_0000
            embeddedControllerBus = 0xa8_4000
            embeddedControllerAddress = 0x70
            embeddedControllerPin = 66
            cameras = 1; infraredCameras = 1
            hasBattery = true
            firmwareDirectory = "qcom/glymur/LENOVO/83QR/"
        case .lenovoYogaSlim7xGen9, .asusZenbookA16:
            hasBattery = true
        case .unknown: break
        }
    }

    public func location(usb base: UInt64) -> PortLocation {
        guard board == .lenovoYogaSlim7xGen11 else { return .unknown }
        switch base {
        case 0xa60_0000: return .leftRear
        case 0xa80_0000: return .leftFront
        case 0xa00_0000: return .right
        default: return .unknown
        }
    }
}

public struct Machine {
    public var model = GraphText()
    public var soc = SoCProfile(family: .unknown)
    public var profile = BoardProfile(.unknown)
    public var graph: DeviceGraph
    public var fabric = MachineFabric()
    public var cpus: CPUTopology
    public var idleStates: FixedList<CPUIdleState>
    public var tpm = TPMInterface.unknown
    public var tpmDevice: Int32 = -1
    public var secureWorld: Int32 = -1
    public var inputs: FixedList<MachineInput>
    public var switches: FixedList<MachineSwitch>
    public var powerButton: Int32 = -1
    public var ports: FixedList<MachinePort>
    public var remotes: FixedList<MachineRemote>
    public var compute: FixedList<MachineCompute>
    public var wireless = MachineRadio()
    public var bluetooth = MachineRadio()
    public var display = MachineDisplay()
    public var cameras: FixedList<MachineCamera>
    public var audio: FixedList<AudioEndpoint>
    public var soundCard: Int32 = -1
    public var storage: FixedList<MachineStorage>
    public var battery: Int32 = -1
    public var embeddedController = MachineI2C()
    public var embeddedControllerPin = MachinePin()
    public var clock: Int32 = -1
    public var zones: FixedList<MachineThermalZone>
    public var supplies: FixedList<MachineSupply>
    public var overflowed = false

    public init(graph: DeviceGraph, arena: inout StorageArena) {
        self.graph = graph
        cpus = CPUTopology(storage: arena.table(CPUCore.self, 64))
        idleStates = FixedList(arena.table(CPUIdleState.self, 8))
        inputs = FixedList(arena.table(MachineInput.self, 16))
        switches = FixedList(arena.table(MachineSwitch.self, 16))
        ports = FixedList(arena.table(MachinePort.self, 16))
        remotes = FixedList(arena.table(MachineRemote.self, 8))
        compute = FixedList(arena.table(MachineCompute.self, 8))
        cameras = FixedList(arena.table(MachineCamera.self, 8))
        audio = FixedList(arena.table(AudioEndpoint.self, 16))
        storage = FixedList(arena.table(MachineStorage.self, 8))
        zones = FixedList(arena.table(MachineThermalZone.self, 192))
        supplies = FixedList(arena.table(MachineSupply.self, 128))
        overflowed = arena.exhausted
    }

    public func input(_ k: InputKind) -> MachineInput? { inputs.firstIndex { $0.kind == k }.map { inputs[$0] } }
    public func sensorSwitch(_ k: MachineSwitchKind) -> MachineSwitch? { switches.firstIndex { $0.kind == k }.map { switches[$0] } }
    public func port(_ l: PortLocation) -> MachinePort? { ports.firstIndex { $0.location == l }.map { ports[$0] } }
    public func remote(_ r: RemoteProcessorRole) -> MachineRemote? { remotes.firstIndex { $0.role == r }.map { remotes[$0] } }
    public func engine(_ k: ComputeEngineKind) -> MachineCompute? { compute.firstIndex { $0.kind == k }.map { compute[$0] } }
    public func supply(handle: UInt32) -> MachineSupply? {
        handle == 0 ? nil : supplies.firstIndex { $0.handle == handle }.map { supplies[$0] }
    }

    /// The supply behind a named input of a device, such as `vdd-supply`.
    public func supply(of device: Int, _ name: StaticString) -> MachineSupply? {
        graph.resource(device, .regulator, named: name).flatMap { supply(handle: $0.supplierHandle) }
    }

    public func registers(_ device: Int32) -> MMIORange {
        device >= 0 && Int(device) < graph.count ? graph[Int(device)].descriptor.registers : MMIORange()
    }

    public var clusterCount: Int {
        var seen = BitSet64(), i = 0
        while i < cpus.count { seen.insert(Int(cpus[i].cluster)); i += 1 }
        return seen.count
    }

    /// Writes a short summary, one line per area that is present.
    public func write(to w: inout TextWriter, prefix: StaticString = "") {
        func head(_ w: inout TextWriter, _ s: StaticString) { w.text(prefix); w.text("MACHINE "); w.text(s) }
        head(&w, "cpu")
        w.kv("cores", cpus.count); w.kv("clusters", clusterCount); w.kv("idle", idleStates.count)
        var domains = BitSet64(), i = 0
        while i < cpus.count { domains.insert(Int(cpus[i].performanceDomain)); i += 1 }
        w.kv("domains", domains.count); w.byte(10)

        head(&w, "security")
        switch tpm {
        case .unknown: w.kv("tpm", "none")
        case .fifo: w.kv("tpm", "fifo")
        case .commandResponseBuffer: w.kv("tpm", "crb")
        case .firmwareSMC: w.kv("tpm", "smc")
        case .acpiStart: w.kv("tpm", "acpi")
        case .pluton: w.kv("tpm", "pluton")
        case .trustedApplication: w.kv("tpm", "trusted-app")
        }
        w.kv("secure-world", secureWorld >= 0 ? 1 : 0); w.kv("iommu", graph.count(.iommu)); w.byte(10)

        i = 0
        while i < compute.count {
            let c = compute[i]
            head(&w, c.kind == .gpu ? "gpu" : c.kind == .npu ? "npu" : "dsp")
            w.kv("at", hex: registers(c.device).base)
            if c.model != 0 { w.kv("model", hex: c.model) }
            if c.points.count > 0 {
                w.kv("points", c.points.count)
                w.kv("min-mhz", c.points[0].hertz / 1_000_000); w.kv("max-mhz", c.points[c.points.count - 1].hertz / 1_000_000)
            }
            if let r = remotes.at(Int(c.remote)) { w.kv("sessions", Int(r.sessions)) }
            w.byte(10); i += 1
        }
        i = 0
        while i < remotes.count {
            let r = remotes[i]
            head(&w, "remote")
            w.kv("role", r.role.label); w.kv("peer", Int(r.peer)); w.kv("memory", hex: r.memory.base)
            if r.prestarted { w.text(" prestarted") }
            if !r.firmware.isEmpty { w.kv("firmware", bytes: r.firmware.bytes) }
            w.byte(10); i += 1
        }
        if wireless.isPresent || bluetooth.isPresent {
            head(&w, "radio")
            if wireless.isPresent {
                w.kv("wifi", hex: UInt64(wireless.pciID)); w.kv("wifi-bus", hex: registers(wireless.bus).base)
                if wireless.enable.isPresent { w.kv("wifi-pin", Int(wireless.enable.line)) }
            }
            if bluetooth.isPresent {
                w.kv("bt-bus", hex: registers(bluetooth.bus).base); w.kv("baud", Int(bluetooth.baud))
                if bluetooth.enable.isPresent { w.kv("bt-pin", Int(bluetooth.enable.line)) }
            }
            w.byte(10)
        }
        if display.controller >= 0 || display.panel >= 0 {
            head(&w, "display")
            w.kv("controller", hex: registers(display.controller).base)
            w.kv("output", hex: registers(display.output).base)
            if let panel = graph.devices.at(Int(display.panel)) { w.kv("panel", bytes: StringList.item(panel.compatibles.bytes, 0) ?? Bytes.empty) }
            w.kv("external", Int(display.externalOutputs)); w.byte(10)
        }
        if cameras.count > 0 {
            head(&w, "camera")
            var ir = 0
            i = 0
            while i < cameras.count { if cameras[i].infrared { ir += 1 }; i += 1 }
            w.kv("count", cameras.count); w.kv("infrared", ir)
            w.kv("isp", cameras[0].processor >= 0 ? 1 : 0)
            if cameras[0].light.isPresent { w.kv("light-pin", Int(cameras[0].light.line)) }
            w.byte(10)
        }
        if audio.count > 0 {
            head(&w, "audio")
            i = 0
            while i < audio.count {
                let a = audio[i]
                switch a.kind {
                case .speaker: w.kv("speaker", Int(a.channels))
                case .microphone: w.kv("microphone", Int(a.channels))
                case .headphone: w.kv("headphone", Int(a.channels))
                case .headset: w.kv("headset", Int(a.channels))
                case .display: w.kv("display", Int(a.channels))
                case .line: w.kv("line", Int(a.channels))
                }
                i += 1
            }
            w.byte(10)
        }
        i = 0
        while i < inputs.count {
            let d = inputs[i]
            head(&w, "input")
            switch d.kind {
            case .keyboard: w.kv("kind", "keyboard")
            case .touchpad: w.kv("kind", "touchpad")
            case .touchscreen: w.kv("kind", "touchscreen")
            case .mouse: w.kv("kind", "mouse")
            case .pen: w.kv("kind", "pen")
            default: w.kv("kind", "other")
            }
            w.kv("bus", hex: registers(d.i2c.bus).base); w.kv("addr", hex: UInt64(d.i2c.address))
            w.kv("irq", Int(d.interrupt.number)); w.byte(10); i += 1
        }
        if switches.count > 0 {
            head(&w, "switch")
            i = 0
            while i < switches.count { w.kv(switches[i].kind.label, Int(switches[i].pin.line)); i += 1 }
            w.byte(10)
        }
        i = 0
        while i < ports.count {
            let p = ports[i]
            head(&w, "port")
            w.kv("index", Int(p.index)); w.kv("at", p.location.label); w.kv("usb", hex: registers(p.usb).base)
            if p.display >= 0 { w.kv("dp", hex: registers(p.display).base) }
            if p.canDevice { w.text(" dual-role") }
            w.byte(10); i += 1
        }
        i = 0
        while i < storage.count {
            head(&w, "storage")
            w.kv(storage[i].behindPCI ? "pcie" : "at", hex: registers(storage[i].device).base)
            if storage[i].lanes > 0 { w.kv("lanes", Int(storage[i].lanes)) }
            w.byte(10); i += 1
        }
        head(&w, "platform")
        w.kv("battery", battery >= 0 ? 1 : 0); w.kv("rtc", clock >= 0 ? 1 : 0)
        if embeddedController.isPresent { w.kv("ec", hex: UInt64(embeddedController.address)) }
        w.kv("zones", zones.count); w.kv("supplies", supplies.count)
        if overflowed { w.text(" overflow") }
        w.byte(10)
    }
}

public extension Machine {
    mutating func append(_ e: MachineInput) { if !inputs.append(e) { overflowed = true } }
    mutating func append(_ e: MachineSwitch) { if !switches.append(e) { overflowed = true } }
    mutating func append(_ e: MachinePort) { if !ports.append(e) { overflowed = true } }
    mutating func append(_ e: MachineRemote) { if !remotes.append(e) { overflowed = true } }
    mutating func append(_ e: MachineCompute) { if !compute.append(e) { overflowed = true } }
    mutating func append(_ e: MachineCamera) { if !cameras.append(e) { overflowed = true } }
    mutating func append(_ e: AudioEndpoint) { if !audio.append(e) { overflowed = true } }
    mutating func append(_ e: MachineStorage) { if !storage.append(e) { overflowed = true } }
    mutating func append(_ e: MachineThermalZone) { if !zones.append(e) { overflowed = true } }
    mutating func append(_ e: MachineSupply) { if !supplies.append(e) { overflowed = true } }
}

// MARK: - Whole-machine policy

public enum MachineEvent: Equatable {
    case lid(closed: Bool)
    case cameraPrivacy(on: Bool)
    case powerButton
    case externalDisplay(attached: Bool)
    case battery(BatteryReading)
    case thermal(ThermalAction)
    case camera(streaming: Bool)
}

/// What the rest of the system should do in response.
public enum MachineAction: Equatable {
    case none, suspend, hibernate, powerOff, wake
    case internalDisplay(on: Bool)
    case cameraAllowed(Bool)
    case cameraLight(on: Bool)
    case performance(FrequencyPolicy)
    case throttle(level: UInt32)
    case lowBattery
}

/// Turns lid, switch, battery, and heat events into actions for a laptop.
public struct MachinePolicy {
    public var battery = BatteryPolicy()
    public var info = BatteryInfo()
    public var suspendOnLid = true
    public private(set) var lidClosed = false
    public private(set) var privacy = false
    public private(set) var docked = false
    public private(set) var asleep = false
    public private(set) var streaming = false
    public private(set) var actions: FixedQueue<MachineAction>

    public init(storage: UnsafeMutableBufferPointer<MachineAction>) { actions = FixedQueue(storage) }

    public var cameraAllowed: Bool { !privacy && !lidClosed && !asleep }
    public var cameraLight: Bool { streaming && cameraAllowed }

    public mutating func next() -> MachineAction { actions.pop() ?? .none }

    mutating func emit(_ a: MachineAction) {
        // A power-off must get through even when nobody drained the queue.
        if !actions.push(a) && a == .powerOff { actions.removeAll(); _ = actions.push(a) }
    }

    /// Sleeps only if the request reached the queue.
    mutating func sleep() {
        if actions.push(.suspend) { asleep = true }
    }

    public mutating func handle(_ e: MachineEvent) {
        let allowed = cameraAllowed, light = cameraLight
        switch e {
        case .lid(let closed):
            guard closed != lidClosed else { return }
            lidClosed = closed
            if closed {
                if suspendOnLid && !docked { sleep() } else { emit(.internalDisplay(on: false)) }
            } else {
                if asleep { if actions.push(.wake) { asleep = false } }
                emit(.internalDisplay(on: true))
            }
        case .cameraPrivacy(let on): privacy = on
        case .powerButton:
            if asleep { if actions.push(.wake) { asleep = false } } else { sleep() }
        case .externalDisplay(let on):
            docked = on
            if !on && lidClosed && suspendOnLid && !asleep { sleep() }
        case .battery(let r):
            let before = battery.advice
            let now = battery.update(r, info)
            if now != before {
                if (before == .normal) != (now == .normal) { emit(.performance(now == .normal ? .onDemand : .powerSave)) }
                switch now {
                case .warn: emit(.lowBattery)
                case .hibernate: emit(.hibernate)
                case .shutdown: emit(.powerOff)
                default: break
                }
            }
        case .thermal(let t):
            switch t {
            case .shutdown: emit(.powerOff)
            case .throttle(let l): emit(.throttle(level: l))
            case .cool: emit(.throttle(level: 0))
            }
        case .camera(let on): streaming = on
        }
        if allowed != cameraAllowed { emit(.cameraAllowed(cameraAllowed)) }
        if light != cameraLight { emit(.cameraLight(on: cameraLight)) }
    }
}
