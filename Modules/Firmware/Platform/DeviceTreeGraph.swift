import SwiftOSDriverCore

/// Builds a `DeviceGraph` from an indexed device tree. Each enabled node
/// with a recognized compatible becomes a device. Resources of unrecognized
/// descendants, such as the keys below `gpio-keys`, belong to their nearest
/// device ancestor.
public enum DeviceTreeGraph {
    public static func build(_ t: DeviceTreeIndex, into g: inout DeviceGraph) {
        var i = 1
        while i < t.count {
            let n = t[i]
            guard n.enabled else { i = Int(n.end); continue }
            let inherited = Int(t[Int(n.parent)].device)
            t.setDevice(i, inherited)
            if let list = t.property(i, "compatible") {
                var k = 0
                while let c = StringList.item(list, k) {
                    k += 1
                    let found = HardwareCatalog.classifyCompatible(c)
                    guard found.deviceClass != .unknown, let name = HardwareName(c) else { continue }
                    var d = DeviceDescriptor(identity: DeviceIdentity(bus: .deviceTree, name: name),
                                             deviceClass: found.deviceClass, vendor: found.vendor,
                                             requirements: found.requirements, location: UInt64(i))
                    d.registers = t.range(i) ?? MMIORange()
                    d.auxiliaryRegisters = t.range(i, 1) ?? MMIORange()
                    d.dma.coherent = n.coherent
                    d.dma.translation = d.registers.isValid ? .identity : .none
                    if t.has(i, "clocks") { d.requirements = d.requirements.union(.clocks) }
                    if t.has(i, "power-domains") { d.requirements = d.requirements.union(.powerDomain) }
                    if t.has(i, "firmware-name") { d.requirements = d.requirements.union(.firmware) }
                    if let dev = g.add(GraphDevice(d, nodeName: GraphText(t.name(i)), compatibles: GraphText(list),
                                                   source: UInt32(i), handle: n.phandle, parent: inherited)) {
                        t.setDevice(i, dev)
                    }
                    break
                }
            }
            i += 1
        }

        var dev = 0
        while dev < g.count {
            let root = Int(g[dev].source)
            collect(t, root, dev, own: true, &g)
            var c = root + 1
            while c < Int(t[root].end) {
                if !t[c].enabled || Int(t[c].device) != dev { c = Int(t[c].end); continue }
                collect(t, c, dev, own: false, &g)
                c += 1
            }
            let irq = g.interrupt(dev)
            let stream = g.resource(dev, .dmaStream)
            let supply = g.resource(dev, .regulator) != nil
            g.update(dev) { d in
                if let irq { d.descriptor.interrupt = irq }
                if let stream {
                    d.descriptor.dma.translation = .iommu
                    d.descriptor.dma.streamID = UInt32(truncatingIfNeeded: stream.value)
                }
                if supply { d.descriptor.requirements = d.descriptor.requirements.union(.regulators) }
            }
            dev += 1
        }
        g.resolve()
    }

    static func specifier(_ key: UnsafeRawBufferPointer) -> (GraphResourceKind, StaticString?, StaticString)? {
        func `is`(_ s: StaticString) -> Bool { Bytes.equal(key, s) }
        switch key[0] {
        case 0x63:
            if `is`("clocks") { return (.clock, "#clock-cells", "clock-names") }
            if `is`("cooling-device") { return (.cooling, "#cooling-cells", "") }
        case 0x64: if `is`("dmas") { return (.dmaChannel, "#dma-cells", "dma-names") }
        case 0x67: if `is`("gpios") || `is`("gpio") { return (.gpio, "#gpio-cells", "") }
        case 0x68: if `is`("hwlocks") { return (.hardwareLock, "#hwlock-cells", "") }
        case 0x69:
            if `is`("iommus") { return (.dmaStream, "#iommu-cells", "") }
            if `is`("interconnects") { return (.interconnect, "#interconnect-cells", "interconnect-names") }
        case 0x6d:
            if `is`("mboxes") { return (.mailbox, "#mbox-cells", "mbox-names") }
            if `is`("memory-region") { return (.memoryRegion, nil, "memory-region-names") }
        case 0x6e: if `is`("nvmem-cells") { return (.nonvolatileCell, nil, "nvmem-cell-names") }
        case 0x6f: if `is`("operating-points-v2") { return (.operatingPoints, nil, "") }
        case 0x70:
            if `is`("power-domains") { return (.powerDomain, "#power-domain-cells", "power-domain-names") }
            if `is`("phys") { return (.phy, "#phy-cells", "phy-names") }
            if `is`("pinctrl-0") { return (.pinState, nil, "") }
        case 0x71:
            if `is`("qcom,smem-states") { return (.mailbox, "#qcom,smem-state-cells", "qcom,smem-state-names") }
            if `is`("qcom,qmp") || `is`("qcom,gmu") { return (.mailbox, nil, "") }
        case 0x72:
            if `is`("resets") { return (.reset, "#reset-cells", "reset-names") }
            if `is`("remote-endpoint") { return (.link, nil, "") }
        case 0x73: if `is`("shmem") { return (.memoryRegion, nil, "") }
        case 0x74: if `is`("thermal-sensors") { return (.thermalSensor, "#thermal-sensor-cells", "") }
        default: break
        }
        if Bytes.hasSuffix(key, "-supply") { return (.regulator, nil, "") }
        if Bytes.hasSuffix(key, "-gpios") || Bytes.hasSuffix(key, "-gpio") { return (.gpio, "#gpio-cells", "") }
        return nil
    }

    static func interrupt(_ t: DeviceTreeIndex, _ i: DeviceTreeIndex.Interrupt, _ name: GraphText) -> GraphResource {
        let r = i.route
        if r.domain == .system {
            return GraphResource(.interrupt, name: name, value: UInt64(r.number), extra: UInt64(r.trigger.rawValue))
        }
        // Zero means a system interrupt, so an implicit controller without
        // a phandle takes the reserved handle and records its node instead.
        let implicit = r.controller == 0
        return .secondaryInterrupt(name: name, supplier: Int(t[i.owner].device),
                                   handle: implicit ? .max : r.controller, trigger: r.trigger,
                                   r.number, i.second, i.third, controllerSource: implicit ? UInt32(i.owner) : nil)
    }

    static func collect(_ t: DeviceTreeIndex, _ node: Int, _ dev: Int, own: Bool, _ g: inout DeviceGraph) {
        if own {
            let names = t.property(node, "reg-names") ?? Bytes.empty
            var k = 0
            while t.rawRange(node, k) != nil && k < 64 {
                if let r = t.range(node, k) {
                    g.add(GraphResource(.registers, name: GraphText(StringList.item(names, k) ?? Bytes.empty),
                                        value: r.base, extra: r.length), to: dev)
                }
                k += 1
            }
        }
        let irqNames = t.property(node, "interrupt-names") ?? Bytes.empty
        t.forEachResolvedInterrupt(node) { k, i in
            let name = GraphText(own ? (StringList.item(irqNames, k) ?? Bytes.empty) : t.name(node))
            g.add(interrupt(t, i, name), to: dev)
        }
        t.forEachProperty(node) { key, value in
            guard key.count > 0, value.count >= 4, value.count % 4 == 0, let (kind, cells, namesKey) = specifier(key)
            else { return true }
            let names = namesKey.utf8CodeUnitCount > 0 ? (t.property(node, namesKey) ?? Bytes.empty) : Bytes.empty
            t.forEachSpecifier(value, cells: cells) { k, owner, args in
                let slot = kind == .interconnect ? k / 2 : k
                var name = StringList.item(names, slot) ?? key
                if !own && kind == .gpio { name = t.name(node) }
                var r = GraphResource(kind, name: GraphText(name), supplier: Int(t[owner].device),
                                      supplierHandle: t[owner].phandle, value: UInt64(Bytes.r32be(args, 0)),
                                      extra: UInt64(Bytes.r32be(args, 4)), third: Bytes.r32be(args, 8))
                if kind == .memoryRegion {
                    let m = t.range(owner) ?? MMIORange()
                    r.value = m.base
                    r.extra = m.length
                }
                g.add(r, to: dev)
            }
            return true
        }
    }
}

/// Locates SPMI buses and PMIC peripherals, whose bus-local addresses the
/// device graph does not carry.
public enum SPMIDiscovery {
    public struct Bus {
        /// Tree nodes of the arbiter and of this bus; equal on single-bus parts.
        public var arbiter: Int
        public var node: Int
        public var index: Int
        public var ee: UInt8
        public var core = MMIORange(), channels = MMIORange(), observer = MMIORange(), channelMap = MMIORange()
        public var config = MMIORange(), interrupts = MMIORange(), owners = MMIORange()
        /// The `periph_irq` line, often behind the wake-up controller.
        public var interrupt = InterruptRoute()

        /// Opens the register windows through `map`.
        public func windows<R: RegisterAccess>(_ map: (MMIORange) -> R?) -> SPMIWindows<R>? {
            func open(_ r: MMIORange) -> R? { r.isValid ? map(r) : nil }
            guard let c = open(core), let w = open(channels), let o = open(observer) else { return nil }
            return SPMIWindows(core: c, channels: w, observer: o, channelMap: open(channelMap),
                               config: open(config), interrupts: open(interrupts), owners: open(owners))
        }
    }

    public enum Kind: UInt8, Equatable { case other, pins, key, clock, thermal, scratch }

    public struct Peripheral {
        public var node: Int
        /// Tree node of the bus, matching `Bus.node`.
        public var bus: Int
        public var slave: UInt8
        /// First two `reg` cells, taken from the parent for keys under `pon`.
        public var base: UInt16
        public var second: UInt16?
        public var kind = Kind.other
        public var interrupt: SPMIInterrupt?
        public var trigger = InterruptTrigger.unspecified
    }

    static func named(_ t: DeviceTreeIndex, _ node: Int, _ name: StaticString) -> MMIORange {
        guard let names = t.property(node, "reg-names"), let i = StringList.index(of: name, in: names) else {
            return MMIORange()
        }
        return t.range(node, i) ?? MMIORange()
    }

    static func isArbiter(_ t: DeviceTreeIndex, _ n: Int) -> Bool {
        t.isCompatible(n, "qcom,glymur-spmi-pmic-arb") || t.isCompatible(n, "qcom,x1e80100-spmi-pmic-arb")
            || t.isCompatible(n, "qcom,spmi-pmic-arb")
    }

    static func isBus(_ t: DeviceTreeIndex, _ n: Int) -> Bool {
        if t.isCompatible(n, "qcom,spmi-pmic-arb") { return true }
        guard let p = t.parent(n) else { return false }
        return Bytes.equal(t.baseName(n), "spmi") && isArbiter(t, p) && !t.isCompatible(p, "qcom,spmi-pmic-arb")
    }

    static func bus(_ t: DeviceTreeIndex, _ arbiter: Int, _ node: Int, _ index: Int) -> Bus {
        var b = Bus(arbiter: arbiter, node: node, index: index, ee: UInt8(min(t.cell(arbiter, "qcom,ee") ?? 0, 255)))
        b.core = named(t, arbiter, "core"); b.channels = named(t, arbiter, "chnls")
        b.observer = named(t, arbiter, "obsrvr"); b.channelMap = named(t, arbiter, "chnl_map")
        b.config = named(t, node, "cnfg"); b.interrupts = named(t, node, "intr"); b.owners = named(t, node, "chnl_owner")
        let want = t.property(node, "interrupt-names").flatMap { StringList.index(of: "periph_irq", in: $0) } ?? 0
        t.forEachResolvedInterrupt(node) { k, i in if k == want { b.interrupt = i.route } }
        return b
    }

    /// Buses are numbered in tree order, as the hardware expects.
    public static func forEachBus(_ t: DeviceTreeIndex, _ body: (Bus) -> Void) {
        var n = 1
        while n < t.count {
            guard t[n].enabled else { n = Int(t[n].end); continue }
            guard t.has(n, "qcom,ee") || t.has(n, "reg-names"), isArbiter(t, n) else { n += 1; continue }
            if t.isCompatible(n, "qcom,spmi-pmic-arb") {
                body(bus(t, n, n, 0))
            } else {
                var index = 0
                t.forEachChild(n) { child in
                    guard t[child].enabled, Bytes.equal(t.baseName(child), "spmi") else { return }
                    body(bus(t, n, child, index))
                    index += 1
                }
            }
            n = Int(t[n].end)
        }
    }

    /// Visits each enabled PMIC on a bus with its slave address.
    public static func forEachPMIC(_ t: DeviceTreeIndex, _ b: Bus, _ body: (Int, UInt8) -> Void) {
        t.forEachChild(b.node) { c in
            if t[c].enabled, let sid = t.cell(c, "reg"), sid < 32 { body(c, UInt8(sid)) }
        }
    }

    static func kind(_ t: DeviceTreeIndex, _ n: Int) -> Kind {
        if t.isCompatible(n, "qcom,spmi-gpio") { return .pins }
        if t.isCompatible(n, "qcom,spmi-temp-alarm") { return .thermal }
        if t.isCompatible(n, "qcom,spmi-sdam") { return .scratch }
        if t.isCompatible(n, "qcom,pmk8350-rtc") || t.isCompatible(n, "qcom,pm8941-rtc") { return .clock }
        return keyKind(t, n) != nil ? .key : .other
    }

    static func keyKind(_ t: DeviceTreeIndex, _ n: Int) -> PMICKeyKind? {
        guard let list = t.property(n, "compatible") else { return nil }
        var k = 0
        while let c = StringList.item(list, k) {
            if let kind = PMICKeyKind(compatible: c) { return kind }
            k += 1
        }
        return nil
    }

    static func register(_ t: DeviceTreeIndex, _ n: Int, _ name: StaticString, _ fallback: Int) -> UInt16? {
        let i = t.property(n, "reg-names").flatMap { StringList.index(of: name, in: $0) } ?? fallback
        guard let c = t.cell(n, "reg", i), c <= 0xff00, c & 0xff == 0 else { return nil }
        return UInt16(c)
    }

    /// Describes the peripheral at `node`, or the one containing it.
    public static func peripheral(_ t: DeviceTreeIndex, _ node: Int) -> Peripheral? {
        guard node > 0, node < t.count else { return nil }
        var h = node
        while let pmic = t.parent(h), let bus = t.parent(pmic) {
            if isBus(t, bus) {
                guard let sid = t.cell(pmic, "reg"), sid < 32 else { return nil }
                let k = kind(t, node)
                guard let base = register(t, h, k == .clock ? "rtc" : "hlos", 0) else { return nil }
                var p = Peripheral(node: node, bus: bus, slave: UInt8(sid), base: base,
                                   second: register(t, h, k == .clock ? "alarm" : "pbs", 1), kind: k)
                t.forEachResolvedInterrupt(node) { i, r in
                    guard i == 0, r.owner == bus else { return }
                    p.interrupt = SPMIInterrupt(slave: r.route.number, peripheral: r.second, source: r.third)
                    p.trigger = r.route.trigger
                }
                return p
            }
            h = pmic
        }
        return nil
    }

    /// Visits every enabled peripheral of a bus, including keys under `pon`.
    public static func forEachPeripheral(_ t: DeviceTreeIndex, _ b: Bus, _ body: (Peripheral) -> Void) {
        forEachPMIC(t, b) { pmic, _ in
            t.forEachChild(pmic) { c in
                guard t[c].enabled, let p = peripheral(t, c) else { return }
                body(p)
                t.forEachChild(c) { k in
                    if t[k].enabled, t.has(k, "compatible"), let q = peripheral(t, k) { body(q) }
                }
            }
        }
    }

    /// The SPMI source behind a graph interrupt, following PMIC GPIO
    /// controllers to their bus. `bus` is the tree node of the bus.
    public static func interrupt(_ t: DeviceTreeIndex, _ r: GraphResource) -> (bus: Int, source: SPMIInterrupt)? {
        guard r.kind == .interrupt, r.supplierHandle != 0,
              let owner = r.controllerSource.map({ Int($0) }) ?? t.node(phandle: r.supplierHandle),
              owner < t.count else { return nil }
        if t.isCompatible(owner, "qcom,spmi-gpio") {
            let pin = r.interruptCell(0)
            guard pin >= 1, pin <= 64, let p = peripheral(t, owner),
                  let s = SPMIInterrupt(slave: UInt32(p.slave), peripheral: UInt32(p.base >> 8) + pin - 1, source: 0)
            else { return nil }
            return (p.bus, s)
        }
        guard isBus(t, owner), let s = SPMIInterrupt(r) else { return nil }
        return (owner, s)
    }

    /// Pin count of a GPIO node.
    public static func pinCount(_ t: DeviceTreeIndex, _ node: Int) -> UInt32? {
        guard node > 0, node < t.count else { return nil }
        if let list = t.property(node, "compatible") {
            var k = 0
            while let c = StringList.item(list, k) {
                if let n = PMICPinConfig.lineCount(compatible: c) { return n }
                k += 1
            }
        }
        guard let n = t.cell(node, "gpio-ranges", 3), n > 0, n <= 64 else { return nil }
        return n
    }

    public static func pins<S: SPMIHost>(_ t: DeviceTreeIndex, _ p: Peripheral, _ bus: S) -> PMICPins<S>? {
        guard p.kind == .pins, let n = pinCount(t, p.node) else { return nil }
        return PMICPins(bus, slave: p.slave, base: p.base, lines: n)
    }

    public static func key<S: SPMIController>(_ t: DeviceTreeIndex, _ p: Peripheral, _ bus: S) -> PMICPowerKey<S>? {
        guard p.kind == .key, let k = keyKind(t, p.node) else { return nil }
        return PMICPowerKey(bus, slave: p.slave, base: p.base, sequencer: p.second, kind: k,
                            code: t.cell(p.node, "linux,code") ?? 116)
    }

    /// The clock stays read-only unless `writable`, in which case the tree
    /// decides between reprogramming the counter and keeping an offset.
    public static func clock<S: SPMIController>(
        _ t: DeviceTreeIndex, _ p: Peripheral, _ bus: S, writable: Bool = false, offset: UInt32 = 0
    ) -> PMICClock<S>? {
        guard p.kind == .clock else { return nil }
        let alarm = t.has(p.node, "qcom,no-alarm") || p.base > 0xfe00 ? nil : p.second ?? p.base + 0x100
        var mode = PMICClockMode.readOnly
        if writable {
            if t.has(p.node, "allow-set-time") { mode = .counter }
            else if t.has(p.node, "qcom,uefi-rtc-info") || cell(t, of: p.node, named: "offset") != nil { mode = .offset }
        }
        return PMICClock(bus, slave: p.slave, base: p.base, alarm: alarm, mode: mode, offset: offset)
    }

    /// Visits each pin configured by a pin state node and its children.
    /// Returns false when a property is malformed.
    @discardableResult
    public static func forEachPinConfig(_ t: DeviceTreeIndex, _ state: Int, _ body: (UInt32, PMICPinConfig) -> Void) -> Bool {
        guard state > 0, state < t.count else { return false }
        var ok = true
        var n = state
        while n < Int(t[state].end) {
            defer { n += 1 }
            guard let pins = t.property(n, "pins") else { continue }
            var c = PMICPinConfig()
            t.forEachProperty(n) { k, v in
                if !c.take(k, v) { ok = false }
                return ok
            }
            guard ok else { return false }
            var i = 0
            while let name = StringList.item(pins, i) {
                if let line = PMICPinConfig.line(named: name) { body(line, c) } else { ok = false }
                i += 1
            }
        }
        return ok
    }

    /// A scratch memory cell, such as one named by `nvmem-cells`.
    public static func cell(_ t: DeviceTreeIndex, _ node: Int) -> PMICCell? {
        guard node > 0, node < t.count, let r = t.rawRange(node), r.base < 0x100, r.length > 0, r.length <= 0x100
        else { return nil }
        var c = PMICCell(offset: Int(r.base), length: Int(r.length))
        if let bits = t.property(node, "bits") {
            guard bits.count == 8, Bytes.r32be(bits, 0) < 8, Bytes.r32be(bits, 4) > 0, Bytes.r32be(bits, 4) <= 64
            else { return nil }
            c.bitOffset = Int(Bytes.r32be(bits, 0)); c.bitCount = Int(Bytes.r32be(bits, 4))
        }
        return c
    }

    /// The cell a consumer names in `nvmem-cell-names`.
    public static func cell(_ t: DeviceTreeIndex, of node: Int, named name: StaticString) -> Int? {
        guard node > 0, node < t.count, let names = t.property(node, "nvmem-cell-names"),
              let i = StringList.index(of: name, in: names) else { return nil }
        return t.reference(node, "nvmem-cells", i)
    }
}
