import SwiftOSDriverCore

/// Describes a whole machine from its device tree.
public enum DeviceTreeMachine {
    /// Memory that comfortably holds the description of a laptop.
    public static var suggestedBytes: Int { 2 << 20 }

    public static func discover(_ tree: DeviceTreeInventory, arena: inout StorageArena) -> (Machine, DeviceTreeIndex)? {
        guard let t = DeviceTreeIndex(tree, arena: &arena) else { return nil }
        var g = DeviceGraph(arena: &arena)
        DeviceTreeGraph.build(t, into: &g)
        var m = Machine(graph: g, arena: &arena)
        guard !arena.exhausted else { return nil }
        Builder(t: t).fill(&m, &arena)
        return arena.exhausted ? nil : (m, t)
    }

    /// Operating points of a node, from its `operating-points-v2` table.
    public static func operatingPoints(_ t: DeviceTreeIndex, _ node: Int, arena: inout StorageArena) -> OperatingPointTable {
        guard let table = t.reference(node, "operating-points-v2") else {
            return OperatingPointTable(storage: UnsafeMutableBufferPointer(start: nil, count: 0))
        }
        var n = 0
        t.forEachChild(table) { _ in n += 1 }
        var out = OperatingPointTable(storage: arena.table(OperatingPoint.self, min(n, 128)))
        let latency = (t.cell(table, "clock-latency-ns") ?? 0) / 1000
        t.forEachChild(table) { c in
            guard t[c].enabled, let hz = t.property(c, "opp-hz"), hz.count >= 8 else { return }
            out.insert(OperatingPoint(hertz: Bytes.be64(hz, 0) ?? 0, level: t.cell(c, "opp-level") ?? 0,
                                      power: t.cell(c, "opp-microwatt") ?? 0,
                                      latencyMicroseconds: t.cell(c, "clock-latency-ns").map { $0 / 1000 } ?? latency,
                                      peakKBps: t.cell(c, "opp-peak-kBps") ?? 0))
        }
        return out
    }

    struct Builder {
        let t: DeviceTreeIndex

        func text(_ n: Int, _ key: StaticString, _ i: Int = 0) -> GraphText { GraphText(t.string(n, key, i) ?? Bytes.empty) }
        func dev(_ n: Int?) -> Int32 { n.map { t[$0].device } ?? -1 }
        func node(_ m: Machine, _ d: Int) -> Int { Int(m.graph[d].source) }
        func kind(_ m: Machine, _ d: Int32) -> DeviceClass { d >= 0 ? m.graph[Int(d)].descriptor.deviceClass : .unknown }
        func mentions(_ b: UnsafeRawBufferPointer, _ s: StaticString) -> Bool { Bytes.containsIgnoringCase(b, s) }

        /// Entry `name` of a specifier list with a parallel name list.
        func named(_ n: Int, _ key: StaticString, _ names: StaticString, _ cells: StaticString, _ name: StaticString)
            -> (owner: Int, args: UnsafeRawBufferPointer)? {
            guard let list = t.property(n, key), let all = t.property(n, names), let want = StringList.index(of: name, in: all)
            else { return nil }
            var found: (owner: Int, args: UnsafeRawBufferPointer)?
            t.forEachSpecifier(list, cells: cells) { k, o, a in if k == want { found = (o, a) } }
            return found
        }

        func pin(_ n: Int, _ key: StaticString) -> MachinePin {
            guard let v = t.property(n, key) else { return MachinePin() }
            var p = MachinePin()
            t.forEachSpecifier(v, cells: "#gpio-cells") { k, o, a in
                if k == 0 && a.count >= 4 {
                    p = MachinePin(controller: Int(t[o].device), line: Bytes.r32be(a, 0), activeLow: Bytes.r32be(a, 4) & 1 != 0)
                }
            }
            return p
        }

        func bell(_ n: Int) -> UInt32 {
            guard let v = t.property(n, "mboxes") else { return 0 }
            var out: UInt32 = 0
            t.forEachSpecifier(v, cells: "#mbox-cells") { k, _, a in
                if k == 0 {
                    out = a.count >= 8 ? IPCCChannel.make(client: UInt16(truncatingIfNeeded: Bytes.r32be(a, 0)),
                                                                    signal: UInt16(truncatingIfNeeded: Bytes.r32be(a, 4)))
                                       : Bytes.r32be(a, 0)
                }
            }
            return out
        }

        func i2c(_ m: Machine, _ n: Int) -> MachineI2C {
            guard let p = t.parent(n), kind(m, dev(p)) == .i2cController, let a = t.cell(n, "reg"), a < 0x400 else { return MachineI2C() }
            return MachineI2C(bus: Int(dev(p)), address: UInt16(a), hertz: t.cell(p, "clock-frequency") ?? 100_000)
        }

        func memory(_ n: Int, _ i: Int) -> MMIORange { t.reference(n, "memory-region", i).flatMap { t.range($0) } ?? MMIORange() }

        /// Devices at the far end of this device's graph links.
        func forEachPeer(_ m: Machine, _ d: Int, _ body: (Int) -> Void) {
            var i = 0
            while let r = m.graph.resource(d, .link, i) {
                if r.supplier >= 0 && Int(r.supplier) != d { body(Int(r.supplier)) }
                i += 1
            }
        }

        func fill(_ m: inout Machine, _ arena: inout StorageArena) {
            m.model = text(0, "model")
            var family = SoCFamily.unknown, board = KnownBoard.unknown, k = 0
            while let c = t.string(0, "compatible", k) {
                if board == .unknown { board = KnownBoard(compatible: c) }
                let f = SoCProfile.family(compatible: c)
                if family == .unknown || ((family == .qualcommGeneric || family == .nvidiaGeneric) && f != .unknown) { family = f }
                k += 1
            }
            m.soc = SoCProfile(family: family)
            m.profile = BoardProfile(board)
            m.tpm = m.profile.tpm

            cpus(&m, &arena)
            fabric(&m)
            var d = 0
            while d < m.graph.count { device(&m, d, &arena); d += 1 }
            // The output that drives the internal panel is not external.
            let out = m.display.output
            if kind(m, out) == .display && m.display.externalOutputs > 0 && isOutput(node(m, Int(out))) {
                m.display.externalOutputs -= 1
            }
            d = 0
            while d < m.graph.count {
                if kind(m, Int32(d)) == .usbTypeC { port(&m, d) }
                d += 1
            }
            if m.ports.count == 0 {
                var u = m.graph.find(.usbHost)
                while let x = u {
                    var p = MachinePort(index: UInt8(truncatingIfNeeded: m.ports.count))
                    p.usb = Int32(x)
                    p.canDevice = t.has(node(m, x), "usb-role-switch")
                    p.location = m.profile.location(usb: m.registers(p.usb).base)
                    m.append(p)
                    u = m.graph.find(.usbHost, after: x)
                }
            }
            cameras(&m)
            zones(&m)
            supplies(&m)
            extras(&m)
        }

        // MARK: Processors

        func cpus(_ m: inout Machine, _ arena: inout StorageArena) {
            guard let root = t.child(0, "cpus") else { return }
            let found = arena.table(CoreCPU.self, 64)
            var first: UInt64?
            t.forEachChild(root) { c in
                if first == nil && t[c].enabled && text(c, "device_type").matches("cpu") { first = t.number(c, "reg") }
            }
            guard let first else { return }
            let core = CorePlatform(tree: t.tree, boot: first, cpus: found)
            if core.droppedCPUs > 0 { m.overflowed = true }
            var i = 0
            while i < core.cpuCount {
                let c = found[i]
                var domain = UInt16(truncatingIfNeeded: c.cluster)
                var located = t.node(phandle: c.phandle)
                // A CPU that nothing refers to has no phandle.
                if located == nil {
                    t.forEachChild(root) { n in
                        if located == nil && t[n].enabled && text(n, "device_type").matches("cpu"),
                           let r = t.number(n, "reg"), r & CoreCPU.affinityMask == c.affinity { located = n }
                    }
                }
                if let n = located {
                    if let perf = named(n, "power-domains", "power-domain-names", "#power-domain-cells", "perf") {
                        domain = UInt16(truncatingIfNeeded: Bytes.r32be(perf.args, 0))
                    } else if let clk = t.property(n, "clocks"), clk.count >= 8 {
                        domain = UInt16(truncatingIfNeeded: Bytes.r32be(clk, 4))
                    }
                    if m.idleStates.count == 0 { idle(&m, n) }
                }
                m.cpus.add(CPUCore(affinity: c.affinity, cluster: UInt8(truncatingIfNeeded: c.cluster),
                                   capacity: UInt16(truncatingIfNeeded: c.capacity), performanceDomain: domain))
                i += 1
            }
        }

        func idle(_ m: inout Machine, _ cpu: Int) {
            var out = m.idleStates, full = false
            func take(_ n: Int, _ key: StaticString) {
                var k = 0
                while let s = t.reference(n, key, k) {
                    k += 1
                    guard t[s].enabled, let p = t.cell(s, "arm,psci-suspend-param") else { continue }
                    if !out.append(CPUIdleState(parameter: p, entryMicroseconds: t.cell(s, "entry-latency-us") ?? 0,
                                                exitMicroseconds: t.cell(s, "exit-latency-us") ?? 0,
                                                residencyMicroseconds: t.cell(s, "min-residency-us") ?? 0,
                                                stopsLocalTimer: t.has(s, "local-timer-stop"))) { full = true }
                }
            }
            take(cpu, "cpu-idle-states")
            // Otherwise states hang off the chain of PSCI power domains.
            var domain = named(cpu, "power-domains", "power-domain-names", "#power-domain-cells", "psci")?.owner
            if domain == nil, let d = t.reference(cpu, "power-domains"), let p = t.parent(d), Bytes.equal(t.name(p), "psci") { domain = d }
            var hops = 0
            while let d = domain, hops < 6 {
                take(d, "domain-idle-states")
                domain = t.reference(d, "power-domains")
                hops += 1
            }
            m.idleStates = out
            if full { m.overflowed = true }
        }

        // MARK: Shared blocks

        func fabric(_ m: inout Machine) {
            var f = MachineFabric()
            var d = m.graph.find(.pinController)
            while let x = d, f.pins < 0 {
                let n = node(m, x)
                if t.has(n, "gpio-controller") && !m.graph[x].mentions("lpi-pinctrl") {
                    f.pins = Int32(x)
                    f.pinCount = t.cell(n, "gpio-ranges", 3) ?? t.cell(n, "ngpios") ?? 0
                    f.reservedPins = GraphText(t.property(n, "gpio-reserved-ranges") ?? Bytes.empty)
                }
                d = m.graph.find(.pinController, after: x)
            }
            if let n = t.find("qcom,smem") {
                f.sharedMemory = t.range(n) ?? memory(n, 0)
                if let l = t.reference(n, "hwlocks") {
                    f.sharedLock = t.range(l) ?? MMIORange()
                    f.sharedLockIndex = t.cell(n, "hwlocks", 1) ?? 0
                }
            }
            if let n = t.find("qcom,cmd-db") { f.resourceTable = t.range(n) ?? MMIORange() }
            if let n = t.find("qcom,ipcc") { f.doorbells = t.range(n) ?? MMIORange() }
            if let n = t.find("qcom,rpmh-rsc") {
                let id = Int(min(t.cell(n, "qcom,drv-id") ?? 0, 15))
                f.resourceController = t.range(n, id) ?? MMIORange()
                f.resourceOffset = t.cell(n, "qcom,tcs-offset") ?? 0
            }
            f.wakeController = dev(t.find("qcom,pdc"))
            if let n = t.find("arm,scmi") {
                f.performanceMemory = t.reference(n, "shmem").flatMap { t.range($0) } ?? MMIORange()
                if let b = named(n, "mboxes", "mbox-names", "#mbox-cells", "tx") {
                    // The CPUCP mailbox lists its receive block first.
                    f.performanceBell = t.range(b.owner, t.isCompatible(b.owner, "qcom,x1e80100-cpucp-mbox") ? 1 : 0) ?? MMIORange()
                    f.performanceChannel = Bytes.r32be(b.args, 0)
                }
            }
            m.fabric = f
        }

        // MARK: Devices

        func device(_ m: inout Machine, _ d: Int, _ arena: inout StorageArena) {
            let g = m.graph[d], n = node(m, d), id = Int32(d)
            switch g.descriptor.deviceClass {
            case .trustedPlatformModule:
                m.tpmDevice = id
                m.tpm = g.isCompatible("tcg,tpm-tis-mmio") ? .fifo : .trustedApplication
            case .secureWorld: if m.secureWorld < 0 { m.secureWorld = id }
            case .realTimeClock: if m.clock < 0 { m.clock = id }
            case .powerSupply: if m.battery < 0 { m.battery = id }
            case .embeddedController: m.embeddedController = i2c(m, n)
            case .gpu:
                var c = MachineCompute(.gpu, device: d, points: DeviceTreeMachine.operatingPoints(t, n, arena: &arena))
                c.model = UInt64(AdrenoIdentity(compatible: text(n, "compatible").bytes)?.chipID ?? 0)
                c.manager = dev(t.reference(n, "qcom,gmu"))
                m.append(c)
            case .remoteProcessor, .neuralAccelerator, .digitalSignalProcessor:
                remote(&m, d, n)
            case .wireless:
                guard !m.wireless.isPresent else { return }
                m.wireless.device = id
                var p = g.parent
                while p >= 0 && kind(m, p) == .pciBridge { p = m.graph[Int(p)].parent }
                m.wireless.bus = p
                var k = 0
                while m.wireless.pciID == 0, let c = t.string(n, "compatible", k) { m.wireless.pciID = pciID(c); k += 1 }
                m.wireless.enable = sharedEnable(n, "wlan-enable-gpios")
                m.wireless.address = LinkAddress.read(t.property(n, "local-mac-address") ?? Bytes.empty, 0)
            case .bluetooth:
                guard !m.bluetooth.isPresent else { return }
                m.bluetooth.device = id
                m.bluetooth.bus = g.parent
                m.bluetooth.baud = t.cell(n, "max-speed") ?? 115_200
                m.bluetooth.enable = sharedEnable(n, "bt-enable-gpios")
                m.bluetooth.address = BluetoothAddress.read(t.property(n, "local-bd-address") ?? Bytes.empty, 0)
            case .input: input(&m, d, n)
            case .display: display(&m, d, n)
            case .audio: if g.parent < 0 && (t.has(n, "audio-routing") || g.mentions("sndcard") || g.mentions("sound-card")) { audio(&m, d, n) }
            case .storage:
                var s = MachineStorage(device: d)
                s.lanes = UInt8(truncatingIfNeeded: t.cell(n, "bus-width") ?? 0)
                m.append(s)
            case .pciHost:
                if m.profile.storageHost != 0 && g.descriptor.registers.base == m.profile.storageHost {
                    var s = MachineStorage(device: d)
                    s.behindPCI = true
                    s.lanes = UInt8(truncatingIfNeeded: t.cell(n, "num-lanes") ?? 0)
                    s.reset = pin(n, "perst-gpios")
                    t.forEachChild(n) { c in if !s.reset.isPresent { s.reset = pin(c, "reset-gpios") } }
                    m.append(s)
                }
            default: break
            }
        }

        func pciID(_ c: UnsafeRawBufferPointer) -> UInt32 {
            guard Bytes.hasPrefix(c, "pci") else { return 0 }
            var v: UInt32 = 0, i = 3, digits = 0
            while i < c.count {
                let ch = c[i]
                i += 1
                if ch == 0x2c { v <<= 16; digits = 0; continue }
                let x: UInt8
                switch ch {
                case 48...57: x = ch - 48
                case 97...102: x = ch - 87
                default: return 0
                }
                digits += 1
                guard digits <= 4 else { return 0 }
                v = (v & 0xffff_0000) | ((v << 4 | UInt32(x)) & 0xffff)
            }
            return v
        }

        /// An enable line on the device itself or on the power unit that
        /// supplies it.
        func sharedEnable(_ n: Int, _ key: StaticString) -> MachinePin {
            var p = pin(n, key)
            if p.isPresent { return p }
            p = pin(n, "enable-gpios")
            if p.isPresent { return p }
            t.forEachProperty(n) { k, v in
                guard Bytes.hasSuffix(k, "-supply"), var s = t.node(phandle: Bytes.r32be(v, 0)) else { return true }
                var hops = 0
                while hops < 3 {
                    p = pin(s, key)
                    if p.isPresent { return false }
                    guard let up = t.parent(s), up > 0 else { break }
                    s = up; hops += 1
                }
                return true
            }
            return p
        }

        func remote(_ m: inout Machine, _ d: Int, _ n: Int) {
            var known: RemoteProcessorRole?, k = 0
            while known == nil, let c = t.string(n, "compatible", k) {
                if let ids = QualcommRemoteIDs(compatible: c) { known = ids.role }
                else if Bytes.hasSuffix(c, "-gpdsp-pas") { known = .generalPurpose }
                k += 1
            }
            let role: RemoteProcessorRole
            if let known { role = known }
            else if kind(m, Int32(d)) == .neuralAccelerator {
                m.append(MachineCompute(.npu, device: d, points: OperatingPointTable(storage: UnsafeMutableBufferPointer(start: nil, count: 0))))
                return
            } else { return }
            var r = MachineRemote(role, device: d)
            r.firmware = text(n, "firmware-name")
            r.treeFirmware = text(n, "firmware-name", 1)
            r.memory = memory(n, 0)
            r.treeMemory = memory(n, 1)
            r.prestarted = role == .systemControl && r.firmware.isEmpty
            r.watchdog = m.graph.interrupt(d, named: "wdog") ?? InterruptRoute()
            func bit(_ name: StaticString, _ fallback: UInt8) -> UInt8 {
                guard let i = m.graph.interrupt(d, named: name), i.domain == .secondary, i.number < 32 else { return fallback }
                return UInt8(i.number)
            }
            r.signals.fatal = bit("fatal", 0); r.signals.ready = bit("ready", 1)
            r.signals.handover = bit("handover", 2); r.signals.stopAcknowledged = bit("stop-ack", 3)
            if let s = named(n, "qcom,smem-states", "qcom,smem-state-names", "#qcom,smem-state-cells", "stop") {
                r.signals.stop = UInt8(Bytes.r32be(s.args, 0) & 31)
                if let link = t.parent(s.owner) {
                    r.stateIn = UInt16(truncatingIfNeeded: t.cell(link, "qcom,smem", 0) ?? 0)
                    r.stateOut = UInt16(truncatingIfNeeded: t.cell(link, "qcom,smem", 1) ?? 0)
                    r.stateBell = bell(link)
                    r.peer = UInt16(truncatingIfNeeded: t.cell(link, "qcom,remote-pid") ?? 0)
                }
            }
            if let e = t.child(n, "glink-edge") {
                r.peer = UInt16(truncatingIfNeeded: t.cell(e, "qcom,remote-pid") ?? UInt32(r.peer))
                r.messageBell = bell(e)
                if let f = t.child(e, "fastrpc"), t[f].enabled {
                    r.calls = dev(f)
                    r.callChannel = text(f, "qcom,glink-channels")
                    t.forEachChild(f) { c in if t[c].enabled && r.sessions < 255 { r.sessions += 1 } }
                }
            }
            let index = m.remotes.count
            m.append(r)
            if role != .systemControl && index < m.remotes.count {
                var c = MachineCompute(role == .compute ? .npu : .dsp, device: d,
                                       points: OperatingPointTable(storage: UnsafeMutableBufferPointer(start: nil, count: 0)))
                c.remote = Int32(index)
                m.append(c)
            }
        }

        func input(_ m: inout Machine, _ d: Int, _ n: Int) {
            if t.isCompatible(n, "gpio-keys") {
                t.forEachChild(n) { c in
                    let p = pin(c, "gpios")
                    guard t[c].enabled, p.isPresent else { return }
                    let code = t.cell(c, "linux,code") ?? t.cell(c, "linux,input-value") ?? 0
                    var k = MachineSwitchKind.button
                    if t.cell(c, "linux,input-type") == 5 {
                        switch code {
                        case 0: k = .lid
                        case 1: k = .tabletMode
                        case 2: k = .headphone
                        case 3: k = .radio
                        case 4: k = .microphone
                        case 9: k = .cameraPrivacy
                        default: return
                        }
                    }
                    var s = MachineSwitch(k, pin: p, code: code)
                    s.wakes = t.has(c, "wakeup-source")
                    m.append(s)
                }
                return
            }
            if t.cell(n, "linux,code") == 116 { m.powerButton = Int32(d); return }
            let name = t.baseName(n)
            let k: InputKind = mentions(name, "keyboard") || mentions(name, "kbd") ? .keyboard
                : mentions(name, "touchpad") || mentions(name, "trackpad") ? .touchpad
                : mentions(name, "touchscreen") ? .touchscreen : .unknown
            var i = MachineInput(k, device: d)
            i.i2c = i2c(m, n)
            i.descriptor = UInt16(truncatingIfNeeded: t.cell(n, "hid-descr-addr") ?? 0)
            i.interrupt = m.graph[d].descriptor.interrupt
            i.powerOnMilliseconds = t.cell(n, "post-power-on-delay-ms") ?? 0
            i.wakes = t.has(n, "wakeup-source")
            m.append(i)
        }

        func isOutput(_ n: Int) -> Bool {
            let name = t.baseName(n)
            return mentions(name, "displayport") || mentions(name, "dsi") || mentions(name, "hdmi") || Bytes.equal(name, "edp")
        }

        func display(_ m: inout Machine, _ d: Int, _ n: Int) {
            let g = m.graph[d], name = t.baseName(n)
            if Bytes.equal(name, "panel") {
                m.display.panel = Int32(d)
                m.display.enable = pin(n, "enable-gpios")
                m.display.backlight = dev(t.reference(n, "backlight"))
                var out = g.parent
                forEachPeer(m, d) { if out < 0 || kind(m, out) != .display { out = Int32($0) } }
                m.display.output = out
            } else if isOutput(n) {
                m.display.externalOutputs &+= 1
            } else if mentions(name, "display-controller") || mentions(name, "mdp") || g.isCompatible("simple-framebuffer")
                        || g.isCompatible("brcm,bcm2712-hvs") {
                if m.display.controller < 0 { m.display.controller = Int32(d) }
            }
        }

        func audio(_ m: inout Machine, _ d: Int, _ n: Int) {
            m.soundCard = Int32(d)
            var speakers = 0, mics = 0, phones = false, headset = false
            let routes = t.property(n, "audio-routing") ?? Bytes.empty
            var k = 0
            while let a = StringList.item(routes, k), let b = StringList.item(routes, k + 1) {
                k += 2
                if mentions(a, "woofer") || mentions(a, "tweeter") || mentions(a, "spkr") || mentions(a, "speaker") { speakers += 1 }
                if mentions(a, "dmic") || mentions(a, "amic") || mentions(b, "int mic") {
                    // One microphone may be routed to several bias supplies.
                    let side = mentions(a, "dmic") || mentions(a, "amic") ? 0 : 1
                    var j = side, again = false
                    while j < k - 2 && !again { again = Bytes.equal(StringList.item(routes, j) ?? Bytes.empty, side == 0 ? a : b); j += 2 }
                    if !again { mics += 1 }
                }
                if mentions(a, "headphone") { phones = true }
                if mentions(b, "headset mic") { headset = true }
            }
            if speakers > 0 { m.append(AudioEndpoint(.speaker, capture: false, channels: UInt8(min(speakers, 8)))) }
            if mics > 0 { m.append(AudioEndpoint(.microphone, capture: true, channels: UInt8(min(mics, 8)))) }
            if phones { m.append(AudioEndpoint(headset ? .headset : .headphone, capture: false, connected: false)) }
            if headset { m.append(AudioEndpoint(.headset, capture: true, channels: 1, connected: false)) }
        }

        func port(_ m: inout Machine, _ d: Int) {
            let n = node(m, d)
            var p = MachinePort(index: UInt8(truncatingIfNeeded: t.cell(n, "reg") ?? UInt32(m.ports.count)))
            p.connector = Int32(d)
            let data = text(n, "data-role"), power = text(n, "power-role")
            p.canHost = !data.matches("device")
            p.canDevice = data.matches("dual") || data.matches("device")
            p.canCharge = power.matches("dual") || power.matches("sink")
            p.canSupply = power.matches("dual") || power.matches("source")
            var usb: Int32 = -1, dp: Int32 = -1
            let view = m
            func visit(_ x: Int) {
                switch kind(view, Int32(x)) {
                case .usbHost, .usbDevice: if usb < 0 { usb = Int32(x) }
                case .display: if dp < 0 { dp = Int32(x) }
                default: break
                }
            }
            forEachPeer(view, d) { x in
                visit(x)
                // A shared PHY sits between the connector and its controllers.
                if kind(view, Int32(x)) == .phy { forEachPeer(view, x) { visit($0) } }
            }
            p.usb = usb; p.display = dp
            p.location = m.profile.location(usb: m.registers(usb).base)
            if dp >= 0 { m.append(AudioEndpoint(.display, capture: false, connected: false)) }
            m.append(p)
        }

        func cameras(_ m: inout Machine) {
            let isp = Int32(m.graph.find(.imageSignalProcessor) ?? -1)
            var light = MachinePin()
            var led = m.graph.find(.led)
            while let l = led {
                t.forEachChild(node(m, l)) { c in
                    if mentions(t.name(c), "privacy") || mentions(t.name(c), "camera") { light = pin(c, "gpios") }
                }
                led = m.graph.find(.led, after: l)
            }
            var d = m.graph.find(.camera)
            while let x = d {
                var c = MachineCamera()
                c.sensor = Int32(x); c.processor = isp; c.i2c = i2c(m, node(m, x)); c.light = light
                m.append(c)
                d = m.graph.find(.camera, after: x)
            }
            guard m.cameras.count == 0 else { return }
            var i = 0
            let total = Int(m.profile.cameras) + Int(m.profile.infraredCameras)
            while i < total {
                var c = MachineCamera()
                c.processor = isp; c.light = light; c.infrared = i >= Int(m.profile.cameras)
                m.append(c)
                i += 1
            }
        }

        func zones(_ m: inout Machine) {
            guard let root = t.child(0, "thermal-zones") else { return }
            var out = m
            t.forEachChild(root) { z in
                guard t[z].enabled, let list = t.property(z, "thermal-sensors") else { return }
                var zone: MachineThermalZone?
                t.forEachSpecifier(list, cells: "#thermal-sensor-cells") { k, o, a in
                    if k == 0 && t[o].enabled && t[o].device >= 0 {
                        zone = MachineThermalZone(name: GraphText(t.name(z)), sensor: Int(t[o].device), index: Bytes.r32be(a, 0))
                    }
                }
                guard var zone else { return }
                if let trips = t.child(z, "trips") {
                    t.forEachChild(trips) { c in
                        guard let raw = t.cell(c, "temperature") else { return }
                        let v = Int32(bitPattern: raw), type = text(c, "type")
                        func lower(_ old: Int32) -> Int32 { old == 0 ? v : min(old, v) }
                        if type.matches("critical") { zone.critical = lower(zone.critical) }
                        else if type.matches("passive") || type.matches("hot") { zone.passive = lower(zone.passive) }
                        else if type.matches("active") { zone.active = lower(zone.active) }
                        zone.hysteresis = max(zone.hysteresis, Int32(bitPattern: t.cell(c, "hysteresis") ?? 0))
                    }
                }
                if let maps = t.child(z, "cooling-maps") {
                    t.forEachChild(maps) { c in
                        guard zone.cooled < 0, zone.cooledCore < 0, let o = t.reference(c, "cooling-device") else { return }
                        if text(o, "device_type").matches("cpu") {
                            if let a = t.number(o, "reg"), let i = out.cpus.index(of: a & CoreCPU.affinityMask) { zone.cooledCore = Int32(i) }
                        } else { zone.cooled = dev(o) }
                    }
                }
                out.append(zone)
            }
            m = out
        }

        func supplies(_ m: inout Machine) {
            var n = 1
            while n < t.count {
                defer { n += 1 }
                guard t[n].enabled, t[n].device >= 0, let name = t.property(n, "regulator-name") else { continue }
                let lo = t.cell(n, "regulator-min-microvolt") ?? 0
                let hi = t.cell(n, "regulator-max-microvolt") ?? (lo > 0 ? lo : UInt32.max)
                var s = MachineSupply(name: GraphText(StringList.item(name, 0) ?? Bytes.empty), node: GraphText(t.name(n)),
                                      handle: t[n].phandle, device: Int(t[n].device),
                                      limits: RegulatorLimits(minimum: lo, maximum: hi, alwaysOn: t.has(n, "regulator-always-on")))
                s.bootOn = t.has(n, "regulator-boot-on")
                if let p = t.parent(n) { s.group = text(p, "qcom,pmic-id") }
                s.enable = pin(n, "gpios")
                if !s.enable.isPresent {
                    s.enable = pin(n, "gpio")
                    // The older property states polarity separately.
                    if t.isCompatible(n, "regulator-fixed") { s.enable.activeLow = !t.has(n, "enable-active-high") }
                }
                m.append(s)
            }
        }

        func extras(_ m: inout Machine) {
            let p = m.profile
            guard !m.embeddedController.isPresent, p.embeddedControllerBus != 0 else { return }
            var d = m.graph.find(.i2cController)
            while let x = d {
                if m.graph[x].descriptor.registers.base == p.embeddedControllerBus {
                    m.embeddedController = MachineI2C(bus: x, address: p.embeddedControllerAddress,
                                                      hertz: t.cell(node(m, x), "clock-frequency") ?? 100_000)
                    if let l = p.embeddedControllerPin, m.fabric.pins >= 0 {
                        m.embeddedControllerPin = MachinePin(controller: Int(m.fabric.pins), line: l)
                    }
                    return
                }
                d = m.graph.find(.i2cController, after: x)
            }
        }
    }
}
