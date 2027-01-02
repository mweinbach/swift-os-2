// A device graph with variable-length resource lists and supplier edges.
// `DeviceDescriptor` stays the compact summary; drivers that need every
// register range, interrupt, or supplier look the device up here.

public enum GraphResourceKind: UInt8, Equatable {
    case registers
    case interrupt
    case dmaStream
    /// Reserved memory assigned to the device, such as a firmware carve-out.
    case memoryRegion
    case clock
    case reset
    case powerDomain
    case regulator
    case gpio
    case mailbox
    case interconnect
    case phy
    case dmaChannel
    case nonvolatileCell
    case pinState
    case operatingPoints
    case thermalSensor
    case cooling
    case hardwareLock
    case link

    public var label: StaticString {
        switch self {
        case .registers: return "reg"
        case .interrupt: return "irq"
        case .dmaStream: return "iommu"
        case .memoryRegion: return "memory"
        case .clock: return "clock"
        case .reset: return "reset"
        case .powerDomain: return "power"
        case .regulator: return "supply"
        case .gpio: return "gpio"
        case .mailbox: return "mbox"
        case .interconnect: return "icc"
        case .phy: return "phy"
        case .dmaChannel: return "dma"
        case .nonvolatileCell: return "nvmem"
        case .pinState: return "pins"
        case .operatingPoints: return "opp"
        case .thermalSensor: return "sensor"
        case .cooling: return "cooling"
        case .hardwareLock: return "hwlock"
        case .link: return "link"
        }
    }

    /// Whether the supplier must be up before the consumer can start.
    public var ordersStartup: Bool {
        switch self {
        case .registers, .link, .cooling, .thermalSensor, .operatingPoints, .memoryRegion: return false
        default: return true
        }
    }
}

/// Borrowed firmware text. It lives as long as the description it came from.
public struct GraphText {
    public var bytes: UnsafeRawBufferPointer
    public init(_ bytes: UnsafeRawBufferPointer = Bytes.empty) { self.bytes = bytes }
    public init(_ text: StaticString) { bytes = Bytes.view(text) }
    public var isEmpty: Bool { bytes.count == 0 }
    public func matches(_ text: StaticString) -> Bool { Bytes.equal(bytes, text) }
    public var name: HardwareName { HardwareName(bytes) ?? HardwareName() }
}

public struct GraphResource {
    public var kind: GraphResourceKind
    public var name: GraphText
    /// Graph index of the supplying device, or -1.
    public var supplier: Int32
    /// Firmware handle of the exact supplying node, which may sit below the
    /// supplying device (one regulator inside a PMIC, for example).
    public var supplierHandle: UInt32
    /// Register or memory base, interrupt number, or first specifier cell.
    /// A secondary interrupt keeps its third cell in the upper half.
    public var value: UInt64
    /// Length, interrupt trigger, or second specifier cell. An interrupt
    /// with a zero `supplierHandle` is a system interrupt. The upper half
    /// of a secondary interrupt holds its controller's `source` plus one.
    public var extra: UInt64
    /// Third specifier cell, or the second cell of a secondary interrupt.
    public var third: UInt32

    public init(
        _ kind: GraphResourceKind, name: GraphText = GraphText(), supplier: Int = -1,
        supplierHandle: UInt32 = 0, value: UInt64 = 0, extra: UInt64 = 0, third: UInt32 = 0
    ) {
        self.kind = kind
        self.name = name
        self.supplier = Int32(supplier)
        self.supplierHandle = supplierHandle
        self.value = value
        self.extra = extra
        self.third = third
    }

    /// A secondary interrupt that keeps up to three specifier cells ahead
    /// of its trigger. `controllerSource` tells apart controllers that
    /// share a supplying device and have no handle.
    public static func secondaryInterrupt(
        name: GraphText = GraphText(), supplier: Int = -1, handle: UInt32, trigger: InterruptTrigger,
        _ first: UInt32, _ second: UInt32 = 0, _ third: UInt32 = 0, controllerSource: UInt32? = nil
    ) -> GraphResource {
        let source = controllerSource.map { UInt64($0 &+ 1) } ?? 0
        return GraphResource(.interrupt, name: name, supplier: supplier, supplierHandle: handle,
                             value: UInt64(first) | UInt64(third) << 32,
                             extra: UInt64(trigger.rawValue) | source << 32, third: second)
    }

    /// Specifier cell `index` (0...2) of a secondary interrupt.
    public func interruptCell(_ index: Int) -> UInt32 {
        switch index {
        case 0: return UInt32(truncatingIfNeeded: value)
        case 1: return third
        case 2: return UInt32(truncatingIfNeeded: value >> 32)
        default: return 0
        }
    }

    /// Position of a secondary interrupt's controller in the source description.
    public var controllerSource: UInt32? {
        let s = UInt32(truncatingIfNeeded: extra >> 32)
        return kind == .interrupt && s != 0 ? s - 1 : nil
    }

    public var range: MMIORange { MMIORange(base: value, length: extra) }
    public var route: InterruptRoute {
        InterruptRoute(
            domain: supplierHandle == 0 ? .system : .secondary,
            number: UInt32(truncatingIfNeeded: value),
            trigger: InterruptTrigger(rawValue: UInt8(truncatingIfNeeded: extra)) ?? .unspecified,
            controller: supplierHandle
        )
    }
}

public struct GraphDevice {
    public var descriptor: DeviceDescriptor
    public var nodeName: GraphText
    /// NUL-separated compatible strings, most specific first.
    public var compatibles: GraphText
    /// Opaque position in the source description.
    public var source: UInt32
    public var handle: UInt32
    public var parent: Int32
    public var firstResource: Int32 = 0
    public var resourceCount: Int32 = 0
    public var depth: UInt16 = 0
    public var pendingSuppliers: UInt16 = 0
    public var placed = false

    public init(
        _ descriptor: DeviceDescriptor, nodeName: GraphText = GraphText(),
        compatibles: GraphText = GraphText(), source: UInt32 = 0, handle: UInt32 = 0, parent: Int = -1
    ) {
        self.descriptor = descriptor
        self.nodeName = nodeName
        self.compatibles = compatibles
        self.source = source
        self.handle = handle
        self.parent = Int32(parent)
    }

    public func isCompatible(_ text: StaticString) -> Bool {
        var i = 0
        while let c = StringList.item(compatibles.bytes, i) {
            if Bytes.equal(c, text) { return true }
            i += 1
        }
        return descriptor.identity.name.matches(text)
    }

    public func mentions(_ text: StaticString) -> Bool {
        Bytes.containsIgnoringCase(compatibles.bytes, text) || Bytes.containsIgnoringCase(nodeName.bytes, text)
    }
}

/// NUL-separated string lists as found in device tree properties.
public enum StringList {
    public static func item(_ list: UnsafeRawBufferPointer, _ index: Int) -> UnsafeRawBufferPointer? {
        guard index >= 0 else { return nil }
        var start = 0, n = 0, i = 0
        while i <= list.count {
            if i == list.count || list[i] == 0 {
                if i == list.count && start == i { return nil }
                if n == index { return Bytes.part(list, start, i - start) }
                n += 1
                start = i + 1
            }
            i += 1
        }
        return nil
    }

    public static func index(of text: StaticString, in list: UnsafeRawBufferPointer) -> Int? {
        var i = 0
        while let s = item(list, i) {
            if Bytes.equal(s, text) { return i }
            i += 1
        }
        return nil
    }
}

public struct GraphEdge {
    public var supplier: Int32
    public var consumer: Int32
    /// Added through `depend`, so `resolve` keeps it.
    var explicit = false
}

public struct DeviceGraph {
    public private(set) var devices: FixedList<GraphDevice>
    public private(set) var resources: FixedList<GraphResource>
    public private(set) var edges: FixedList<GraphEdge>
    public private(set) var order: FixedList<Int32>
    /// Anything dropped for lack of storage.
    public private(set) var overflowed = false
    /// Devices placed by breaking a dependency cycle.
    public private(set) var brokenCycles = 0

    public init(arena: inout StorageArena, devices: Int = 512, resources: Int = 4096, edges: Int = 2048) {
        self.devices = FixedList(arena.table(GraphDevice.self, devices))
        self.resources = FixedList(arena.table(GraphResource.self, resources))
        self.edges = FixedList(arena.table(GraphEdge.self, edges))
        order = FixedList(arena.table(Int32.self, devices))
        if arena.exhausted { overflowed = true }
    }

    public var count: Int { devices.count }
    public subscript(_ i: Int) -> GraphDevice { devices[i] }

    public mutating func add(_ device: GraphDevice) -> Int? {
        var d = device
        d.firstResource = Int32(resources.count)
        guard devices.append(d) else { overflowed = true; return nil }
        return devices.count - 1
    }

    /// Resources for one device must be added together, before any other
    /// device receives resources.
    @discardableResult
    public mutating func add(_ resource: GraphResource, to device: Int) -> Bool {
        guard device >= 0, device < devices.count else { return false }
        if devices[device].resourceCount == 0 { devices[device].firstResource = Int32(resources.count) }
        guard Int(devices[device].firstResource + devices[device].resourceCount) == resources.count else { return false }
        guard resources.append(resource) else { overflowed = true; return false }
        devices[device].resourceCount += 1
        return true
    }

    public mutating func update(_ device: Int, _ change: (inout GraphDevice) -> Void) {
        guard device >= 0, device < devices.count else { return }
        change(&devices.storage[device])
    }

    public func resource(_ device: Int, at i: Int) -> GraphResource? {
        guard let d = devices.at(device), i >= 0, i < Int(d.resourceCount) else { return nil }
        return resources.at(Int(d.firstResource) + i)
    }

    public func resourceCount(_ device: Int, _ kind: GraphResourceKind) -> Int {
        var n = 0, i = 0
        while let r = resource(device, at: i) { if r.kind == kind { n += 1 }; i += 1 }
        return n
    }

    public func resource(_ device: Int, _ kind: GraphResourceKind, _ index: Int = 0) -> GraphResource? {
        var n = 0, i = 0
        while let r = resource(device, at: i) {
            if r.kind == kind {
                if n == index { return r }
                n += 1
            }
            i += 1
        }
        return nil
    }

    public func resource(_ device: Int, _ kind: GraphResourceKind, named name: StaticString) -> GraphResource? {
        var i = 0
        while let r = resource(device, at: i) {
            if r.kind == kind && r.name.matches(name) { return r }
            i += 1
        }
        return nil
    }

    public func registers(_ device: Int, _ index: Int = 0) -> MMIORange? { resource(device, .registers, index)?.range }
    public func registers(_ device: Int, named name: StaticString) -> MMIORange? {
        resource(device, .registers, named: name)?.range
    }
    public func interrupt(_ device: Int, _ index: Int = 0) -> InterruptRoute? { resource(device, .interrupt, index)?.route }
    public func interrupt(_ device: Int, named name: StaticString) -> InterruptRoute? {
        resource(device, .interrupt, named: name)?.route
    }

    public func find(_ deviceClass: DeviceClass, after: Int = -1) -> Int? {
        var i = after + 1
        while i < devices.count {
            if devices[i].descriptor.deviceClass == deviceClass { return i }
            i += 1
        }
        return nil
    }

    public func find(compatible: StaticString, after: Int = -1) -> Int? {
        var i = after + 1
        while i < devices.count {
            if devices[i].isCompatible(compatible) { return i }
            i += 1
        }
        return nil
    }

    public func find(mentioning text: StaticString, after: Int = -1) -> Int? {
        var i = after + 1
        while i < devices.count {
            if devices[i].mentions(text) { return i }
            i += 1
        }
        return nil
    }

    public func count(_ deviceClass: DeviceClass) -> Int {
        var n = 0, i = 0
        while i < devices.count { if devices[i].descriptor.deviceClass == deviceClass { n += 1 }; i += 1 }
        return n
    }

    /// Adds an ordering constraint that survives later calls to `resolve`.
    public mutating func depend(_ consumer: Int, on supplier: Int) { link(consumer, supplier, explicit: true) }

    private mutating func link(_ consumer: Int, _ supplier: Int, explicit: Bool) {
        guard consumer != supplier, consumer >= 0, supplier >= 0,
              consumer < devices.count, supplier < devices.count else { return }
        var i = edges.count - 1
        while i >= 0 {
            if edges[i].consumer == Int32(consumer) && edges[i].supplier == Int32(supplier) {
                if explicit { edges[i].explicit = true }
                return
            }
            i -= 1
        }
        if !edges.append(GraphEdge(supplier: Int32(supplier), consumer: Int32(consumer), explicit: explicit)) {
            overflowed = true
        }
    }

    /// Derives edges from parents and resources, then computes a startup
    /// order in which suppliers precede consumers. Ties keep discovery order.
    public mutating func resolve() {
        var kept = 0, k = 0
        while k < edges.count {
            if edges[k].explicit { edges[kept] = edges[k]; kept += 1 }
            k += 1
        }
        while edges.count > kept { edges.remove(at: edges.count - 1) }
        order.removeAll()
        brokenCycles = 0
        var d = 0
        while d < devices.count {
            link(d, Int(devices[d].parent), explicit: false)
            var i = 0
            while let r = resource(d, at: i) {
                if r.kind.ordersStartup { link(d, Int(r.supplier), explicit: false) }
                i += 1
            }
            devices[d].pendingSuppliers = 0
            devices[d].depth = 0
            devices[d].placed = false
            d += 1
        }
        var e = 0
        while e < edges.count { devices[Int(edges[e].consumer)].pendingSuppliers += 1; e += 1 }

        while order.count < devices.count {
            var next = -1
            d = 0
            while d < devices.count {
                if !devices[d].placed && devices[d].pendingSuppliers == 0 { next = d; break }
                d += 1
            }
            if next < 0 {
                next = cycleVictim()
                brokenCycles += 1
            }
            devices[next].placed = true
            order.append(Int32(next))
            e = 0
            while e < edges.count {
                if Int(edges[e].supplier) == next {
                    let c = Int(edges[e].consumer)
                    if devices[c].pendingSuppliers > 0 { devices[c].pendingSuppliers -= 1 }
                    if !devices[c].placed && devices[c].depth <= devices[next].depth {
                        devices[c].depth = devices[next].depth &+ 1
                    }
                }
                e += 1
            }
        }
    }

    private func blocker(_ d: Int) -> Int {
        var e = 0
        while e < edges.count {
            if Int(edges[e].consumer) == d && !devices[Int(edges[e].supplier)].placed { return Int(edges[e].supplier) }
            e += 1
        }
        return d
    }

    /// The earliest member of a dependency cycle whose parent is placed.
    /// Devices that merely wait on the cycle keep waiting.
    private func cycleVictim() -> Int {
        var d = devices.firstIndex { !$0.placed } ?? 0
        // Every unplaced device has an unplaced supplier, so this many
        // steps upstream end inside a cycle.
        var i = 0
        while i < devices.count { d = blocker(d); i += 1 }
        let start = d
        var best = -1, any = d
        repeat {
            let p = Int(devices[d].parent)
            if (p < 0 || p >= devices.count || devices[p].placed) && (best < 0 || d < best) { best = d }
            any = min(any, d)
            d = blocker(d)
        } while d != start
        return best >= 0 ? best : any
    }

    public func startupDevice(_ position: Int) -> Int? { order.at(position).map { Int($0) } }

    /// Number of devices `device` needs, directly or indirectly.
    public func transitiveSuppliers(of device: Int, scratch: UnsafeMutableBufferPointer<UInt8>) -> Int {
        guard device >= 0, device < devices.count, scratch.count >= devices.count else { return 0 }
        var i = 0
        while i < devices.count { scratch[i] = 0; i += 1 }
        scratch[device] = 1
        var found = 0
        var changed = true
        while changed {
            changed = false
            var e = 0
            while e < edges.count {
                let s = Int(edges[e].supplier), c = Int(edges[e].consumer)
                if scratch[c] != 0 && scratch[s] == 0 { scratch[s] = 1; found += 1; changed = true }
                e += 1
            }
        }
        return found
    }
}

public extension DeviceGraph {
    func writeSummary(to w: inout TextWriter, prefix: StaticString = "") {
        w.text(prefix); w.text("GRAPH")
        w.kv("devices", devices.count); w.kv("resources", resources.count)
        w.kv("edges", edges.count); w.kv("cycles", brokenCycles)
        if overflowed { w.text(" overflow") }
        w.byte(10)
    }

    /// One line per device in startup order.
    func writeOrder(to w: inout TextWriter, prefix: StaticString = "", resources detailed: Bool = false) {
        var p = 0
        while let d = startupDevice(p) {
            let g = devices[d]
            w.text(prefix); w.text("DEVICE "); w.decimal(UInt64(p))
            w.kv("class", g.descriptor.deviceClass.label)
            w.byte(32); w.name(g.descriptor.identity.name)
            if !g.nodeName.isEmpty { w.kv("node", bytes: g.nodeName.bytes) }
            if g.descriptor.registers.isValid { w.kv("at", hex: g.descriptor.registers.base) }
            if g.descriptor.interrupt.domain != .none { w.kv("irq", Int(g.descriptor.interrupt.number)) }
            w.kv("depth", Int(g.depth)); w.byte(10)
            var i = 0
            while detailed, let r = resource(d, at: i) {
                w.text(prefix); w.text("  "); w.text(r.kind.label)
                if !r.name.isEmpty { w.byte(32); w.sanitized(r.name.bytes) }
                if r.kind == .interrupt {
                    w.byte(32); w.hex(UInt64(r.interruptCell(0))); w.byte(32); w.hex(r.extra & 0xffff_ffff)
                    if r.third != 0 || r.interruptCell(2) != 0 {
                        w.text(" cells "); w.hex(UInt64(r.third)); w.byte(32); w.hex(UInt64(r.interruptCell(2)))
                    }
                } else {
                    w.byte(32); w.hex(r.value); w.byte(32); w.hex(r.extra)
                }
                if let s = devices.at(Int(r.supplier)) { w.text(" <- "); w.name(s.descriptor.identity.name) }
                w.byte(10); i += 1
            }
            p += 1
        }
    }
}
