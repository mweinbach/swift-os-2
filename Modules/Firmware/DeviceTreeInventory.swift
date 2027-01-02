import SwiftOSDriverCore

public struct DeviceTreeNode {
    public var name: UnsafeRawBufferPointer
    /// NUL-separated compatible list, most specific first.
    public var compatible: UnsafeRawBufferPointer
    public var depth: Int
    /// First two `reg` entries translated to CPU physical addresses. Empty
    /// when the parent bus has no `ranges` translation.
    public var registers: MMIORange
    public var auxiliaryRegisters: MMIORange
    /// Raw first `reg` cell, meaningful for I2C, SPI, and CPU nodes.
    public var rawAddress: UInt64
    public var interrupt: InterruptRoute
    public var dma: DMARequirements
    public var requirements: DeviceRequirements
    public var enabled: Bool
    public var isCPU: Bool
    public var isMemory: Bool
    public var isReservedMemory: Bool
    public var noMap: Bool
    public var phandle: UInt32 = 0
    var properties = UnsafeRawBufferPointer(start: nil, count: 0)
    var strings = UnsafeRawBufferPointer(start: nil, count: 0)
    var interruptSpec = UnsafeRawBufferPointer(start: nil, count: 0)
    /// Bytes per GIC interrupt specifier, or zero for other controllers.
    var interruptStride = 0
    var interruptSkew = 0
    var rawRegisters = UnsafeRawBufferPointer(start: nil, count: 0)
    /// Nonzero only when `reg` entries are plain physical addresses.
    var flatCells = 0

    /// The raw value of any property of this node.
    public func property(_ name: StaticString) -> UnsafeRawBufferPointer? {
        var cursor = 0
        while let token = Bytes.be32(properties, cursor) {
            cursor += 4
            if token == 4 { continue }
            guard token == 3, let length = Bytes.be32(properties, cursor),
                  let nameOffset = Bytes.be32(properties, cursor + 4),
                  let value = Bytes.slice(properties, at: cursor + 8, length: Int(length)),
                  let key = DeviceTreeInventory.cString(strings, Int(nameOffset))
            else { return nil }
            if Bytes.equal(key, name) { return value }
            cursor += 8 + ((Int(length) + 3) & ~3)
        }
        return nil
    }

    public func cell(_ name: StaticString, _ index: Int = 0) -> UInt32? {
        guard let v = property(name) else { return nil }
        return Bytes.be32(v, index * 4)
    }

    /// A property holding one or two cells, such as `redistributor-stride`.
    public func number(_ name: StaticString) -> UInt64? {
        guard let v = property(name), v.count == 4 || v.count == 8 else { return nil }
        return DeviceTreeInventory.cells(v, 0, v.count / 4)
    }

    public func string(_ name: StaticString) -> UnsafeRawBufferPointer? {
        guard let v = property(name) else { return nil }
        return DeviceTreeInventory.cString(v, 0)
    }

    public func isCompatible(_ name: StaticString) -> Bool {
        var hit = false
        forEachCompatible { c in
            hit = Bytes.equal(c, name)
            return !hit
        }
        return hit
    }

    /// The interrupt at `index`. Only GIC interrupts resolve past the first.
    public func interrupt(at index: Int) -> InterruptRoute {
        if index == 0 { return interrupt }
        guard index > 0, interruptStride > 0, index < interruptSpec.count / interruptStride else {
            return InterruptRoute()
        }
        let o = index * interruptStride
        if interruptSkew > 0 && Bytes.be32(interruptSpec, o) != Bytes.be32(interruptSpec, 0) {
            return InterruptRoute()
        }
        return DeviceTreeInventory.gicRoute(interruptSpec, o + interruptSkew)
    }

    /// Every `reg` entry of a node whose addresses need no translation, as
    /// memory and reserved-memory nodes do. Others yield the first two.
    public func forEachRange(_ body: (MMIORange) -> Void) {
        let ac = flatCells >> 4, sc = flatCells & 0xf
        guard flatCells != 0 else {
            if registers.isValid { body(registers) }
            if auxiliaryRegisters.isValid { body(auxiliaryRegisters) }
            return
        }
        let step = (ac + sc) * 4
        var o = 0
        while o + step <= rawRegisters.count {
            let r = MMIORange(base: DeviceTreeInventory.cells(rawRegisters, o, ac) ?? 0,
                              length: DeviceTreeInventory.cells(rawRegisters, o + ac * 4, sc) ?? 0)
            if r.isValid { body(r) }
            o += step
        }
    }

    public func forEachCompatible(_ body: (UnsafeRawBufferPointer) -> Bool) {
        var start = 0
        while start < compatible.count {
            var end = start
            while end < compatible.count && compatible[end] != 0 { end += 1 }
            if end > start, let item = Bytes.slice(compatible, at: start, length: end - start) {
                if !body(item) { return }
            }
            start = end + 1
        }
    }

    /// Builds a descriptor from the most specific recognized compatible.
    public func descriptor(location: UInt64) -> DeviceDescriptor? {
        var result: DeviceDescriptor?
        forEachCompatible { item in
            let found = HardwareCatalog.classifyCompatible(item)
            guard found.deviceClass != .unknown, let name = HardwareName(item) else { return true }
            result = DeviceDescriptor(
                identity: DeviceIdentity(bus: .deviceTree, name: name),
                deviceClass: found.deviceClass,
                vendor: found.vendor,
                requirements: found.requirements.union(requirements),
                registers: registers,
                auxiliaryRegisters: auxiliaryRegisters,
                interrupt: interrupt,
                dma: dma,
                location: location
            )
            return false
        }
        return result
    }
}

struct DeviceTreeLevel {
    // Kept compact so the whole stack fits in a stack temporary.
    var addressCells: Int { Int(packedCells & 0xff) }
    var sizeCells: Int { Int(packedCells >> 8 & 0xff) }
    var childAddressCells: Int {
        get { Int(packedCells >> 16 & 0xff) }
        set { packedCells = packedCells & ~0xff_0000 | UInt32(newValue & 0xff) << 16 }
    }
    var childSizeCells: Int {
        get { Int(packedCells >> 24) }
        set { packedCells = packedCells & 0xff_ffff | UInt32(newValue & 0xff) << 24 }
    }
    var packedCells: UInt32 = 0x0102_0102
    var interruptParent: UInt32 = 0
    /// Controller that children without `interrupt-parent` use implicitly,
    /// packed like `Controller.packed` with bit 9 set. Zero when none.
    var implicitController: UInt32 = 0
    var ranges = UnsafeRawBufferPointer(start: nil, count: 0)
    var hasRanges = false
    var enabled = true
    var coherent = false
    var reserved = false
    var isPCI = false
}

/// Allocation-free reader for flattened device trees, sized for large SoC trees.
public struct DeviceTreeInventory {
    public static var maximumDepth: Int { 16 }

    let structure: UnsafeRawBufferPointer
    let strings: UnsafeRawBufferPointer
    let reservations: UnsafeRawBufferPointer
    public let totalSize: Int

    public static func declaredSize(_ header: UnsafeRawBufferPointer) -> Int? {
        guard Bytes.be32(header, 0) == 0xd00d_feed, let size = Bytes.be32(header, 4),
              size >= 40, size <= 8 << 20
        else { return nil }
        return Int(size)
    }

    public init?(_ blob: UnsafeRawBufferPointer) {
        guard let size = Self.declaredSize(blob), size <= blob.count,
              let version = Bytes.be32(blob, 20), version >= 16,
              let structOffset = Bytes.be32(blob, 8), let stringsOffset = Bytes.be32(blob, 12),
              let stringsSize = Bytes.be32(blob, 32), let structSize = Bytes.be32(blob, 36),
              let whole = Bytes.slice(blob, at: 0, length: size),
              let structure = Bytes.slice(whole, at: Int(structOffset), length: Int(structSize)),
              let strings = Bytes.slice(whole, at: Int(stringsOffset), length: Int(stringsSize))
        else { return nil }
        self.structure = structure
        self.strings = strings
        let reserved = Int(Bytes.be32(blob, 16) ?? 0)
        reservations = reserved >= 40 && reserved < size
            ? UnsafeRawBufferPointer(rebasing: whole[reserved..<size])
            : UnsafeRawBufferPointer(start: nil, count: 0)
        totalSize = size
    }

    static var empty: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: nil, count: 0) }

    static func cString(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UnsafeRawBufferPointer? {
        guard offset >= 0, offset < bytes.count else { return nil }
        var end = offset
        while end < bytes.count && bytes[end] != 0 { end += 1 }
        guard end < bytes.count else { return nil }
        return Bytes.slice(bytes, at: offset, length: end - offset)
    }

    static func cells(_ bytes: UnsafeRawBufferPointer, _ offset: Int, _ count: Int) -> UInt64? {
        guard count >= 0, count <= 4, Bytes.fits(bytes.count, at: offset, length: count * 4) else { return nil }
        var value: UInt64 = 0
        var index = 0
        while index < count {
            value = value << 32 | UInt64(Bytes.be32(bytes, offset + index * 4) ?? 0)
            index += 1
        }
        return value
    }

    /// Visits the entries of the header's memory reservation block.
    public func forEachReservation(_ body: (MMIORange) -> Void) {
        var o = 0
        while let base = Bytes.be64(reservations, o), let length = Bytes.be64(reservations, o + 8),
              base != 0 || length != 0 {
            let r = MMIORange(base: base, length: length)
            if r.isValid { body(r) }
            o += 16
        }
    }

    /// Reads a property of the root node.
    public func rootProperty(_ name: StaticString) -> UnsafeRawBufferPointer? {
        var result: UnsafeRawBufferPointer?
        withUnsafeTemporaryAllocation(of: DeviceTreeLevel.self, capacity: Self.maximumDepth) { levels in
            var none = Controllers(items: UnsafeMutableBufferPointer(start: nil, count: 0))
            _ = walk(levels, rootOnly: name, found: &result, controllers: &none, collect: false) { _ in }
        }
        return result
    }

    /// Reads a property of a node directly below the root.
    public func topLevelProperty(_ node: StaticString, _ name: StaticString) -> UnsafeRawBufferPointer? {
        var cursor = 0, depth = 0
        var inside = false
        while let token = Bytes.be32(structure, cursor) {
            cursor += 4
            switch token {
            case 1:
                guard let n = Self.cString(structure, cursor) else { return nil }
                cursor += (n.count + 4) & ~3
                depth += 1
                if depth == 2 { inside = Bytes.equal(n, node) }
            case 2:
                if depth == 2 { if inside { return nil }; inside = false }
                depth -= 1
                if depth <= 0 { return nil }
            case 3:
                guard let length = Bytes.be32(structure, cursor),
                      let nameOffset = Bytes.be32(structure, cursor + 4),
                      let value = Bytes.slice(structure, at: cursor + 8, length: Int(length)),
                      let key = Self.cString(strings, Int(nameOffset))
                else { return nil }
                cursor += 8 + ((Int(length) + 3) & ~3)
                if inside && depth == 2 && Bytes.equal(key, name) { return value }
            case 4:
                continue
            default:
                return nil
            }
        }
        return nil
    }

    public var socFamily: SoCFamily {
        var family = SoCFamily.unknown
        forEachRootCompatible { item in
            let candidate = SoCProfile.family(compatible: item)
            if family == .unknown || family == .qualcommGeneric || family == .nvidiaGeneric {
                if candidate != .unknown { family = candidate }
            }
        }
        return family
    }

    public var board: KnownBoard {
        var board = KnownBoard.unknown
        forEachRootCompatible { item in
            if board == .unknown { board = KnownBoard(compatible: item) }
        }
        return board
    }

    func forEachRootCompatible(_ body: (UnsafeRawBufferPointer) -> Void) {
        guard let list = rootProperty("compatible") else { return }
        var start = 0
        while start < list.count, let item = Self.cString(list, start) {
            body(item)
            start += item.count + 1
        }
    }

    /// Visits every node below the root in tree order. Returns false if the
    /// tree is malformed or deeper than supported.
    @discardableResult
    public func forEachNode(_ body: (DeviceTreeNode) -> Void) -> Bool {
        var unused: UnsafeRawBufferPointer?
        return withUnsafeTemporaryAllocation(of: DeviceTreeLevel.self, capacity: Self.maximumDepth) { levels in
            // Stays under 1 KiB so the compiler keeps it on the stack.
            withUnsafeTemporaryAllocation(of: Controller.self, capacity: 64) { controllers in
                var table = Controllers(items: controllers)
                guard walk(levels, rootOnly: nil, found: &unused, controllers: &table, collect: true, { _ in }) else {
                    return false
                }
                return walk(levels, rootOnly: nil, found: &unused, controllers: &table, collect: false, body)
            }
        }
    }

    struct Pending {
        var node: DeviceTreeNode
        var reg = DeviceTreeInventory.empty
        var interrupts = DeviceTreeInventory.empty
        var interruptsExtended = DeviceTreeInventory.empty
        var open = false
        var phandle: UInt32 = 0
        var interruptCells = 0
        var isController = false
    }

    struct Controller {
        var phandle: UInt32
        var packed: UInt32

        init(phandle: UInt32, cells: Int, isGIC: Bool) {
            self.phandle = phandle
            packed = UInt32(truncatingIfNeeded: cells) | (isGIC ? 0x100 : 0)
        }

        init(phandle: UInt32, implicit: UInt32) {
            self.phandle = phandle
            packed = implicit
        }

        var cells: Int { Int(packed & 0xff) }
        var isGIC: Bool { packed & 0x100 != 0 }
    }

    struct Controllers {
        let items: UnsafeMutableBufferPointer<Controller>
        var count = 0

        func find(_ phandle: UInt32) -> Controller? {
            guard phandle != 0 else { return nil }
            var i = 0
            while i < count {
                if items[i].phandle == phandle { return items[i] }
                i += 1
            }
            return nil
        }
    }

    private func walk(
        _ levels: UnsafeMutableBufferPointer<DeviceTreeLevel>,
        rootOnly: StaticString?,
        found: inout UnsafeRawBufferPointer?,
        controllers: inout Controllers,
        collect: Bool,
        _ body: (DeviceTreeNode) -> Void
    ) -> Bool {
        var cursor = 0
        var depth = -1
        var pending = Pending(node: Self.blankNode())

        func flush() {
            guard pending.open else { return }
            pending.open = false
            guard rootOnly == nil else { return }
            func gic() -> Bool {
                var found = false
                pending.node.forEachCompatible { c in
                    found = Bytes.equal(c, "arm,gic-v3") || Bytes.equal(c, "arm,gic-400")
                        || Bytes.equal(c, "arm,cortex-a15-gic") || Bytes.equal(c, "arm,gic-v2")
                    return !found
                }
                return found
            }
            if collect {
                if depth > 0, pending.phandle != 0, pending.interruptCells > 0, controllers.count < controllers.items.count {
                    controllers.items[controllers.count] = Controller(
                        phandle: pending.phandle, cells: pending.interruptCells, isGIC: gic()
                    )
                    controllers.count += 1
                }
                return
            }
            // This node's own interrupts still go upstream.
            let level = levels[depth]
            if pending.isController {
                levels[depth].interruptParent = pending.phandle
                levels[depth].implicitController = Controller(
                    phandle: pending.phandle, cells: pending.interruptCells, isGIC: gic()
                ).packed | 0x200
            }
            guard depth > 0 else { return }
            var node = pending.node
            let parent = levels[depth - 1]
            node.depth = depth
            node.enabled = level.enabled
            node.isReservedMemory = parent.reserved
            node.rawAddress = Self.cells(pending.reg, 0, min(level.addressCells, 4)) ?? 0
            if level.addressCells <= 2 && level.sizeCells >= 1 && level.sizeCells <= 2 {
                node.registers = translate(pending.reg, 0, depth, levels)
                node.auxiliaryRegisters = translate(pending.reg, 1, depth, levels)
            }
            let upstream = level.implicitController != 0
                ? Controller(phandle: level.interruptParent, implicit: level.implicitController)
                : controllers.find(level.interruptParent)
            node.interrupt = route(pending, parent: upstream, controllers)
            node.phandle = pending.phandle
            node.strings = strings
            node.rawRegisters = pending.reg
            if level.addressCells <= 2 && level.sizeCells >= 1 && level.sizeCells <= 2,
               depth == 1 || (depth == 2 && parent.hasRanges && parent.ranges.count == 0 && !parent.isPCI) {
                node.flatCells = level.addressCells << 4 | level.sizeCells
            }
            if node.interrupt.domain == .system {
                if pending.interrupts.count > 0 {
                    node.interruptSpec = pending.interrupts
                    node.interruptStride = (upstream?.cells ?? 0) * 4
                } else if let owner = Bytes.be32(pending.interruptsExtended, 0),
                          let c = controllers.find(owner) {
                    node.interruptSpec = pending.interruptsExtended
                    node.interruptStride = (c.cells + 1) * 4
                    node.interruptSkew = 4
                }
            }
            if node.dma.translation != .iommu {
                node.dma.translation = node.registers.isValid ? .identity : .none
            }
            node.dma.coherent = level.coherent
            body(node)
        }

        while let token = Bytes.be32(structure, cursor) {
            cursor += 4
            switch token {
            case 1:
                flush()
                if rootOnly != nil && depth >= 0 { return true }
                guard let name = Self.cString(structure, cursor) else { return false }
                cursor += (name.count + 4) & ~3
                depth += 1
                guard depth < levels.count else { return false }
                var level = DeviceTreeLevel()
                if depth > 0 {
                    let parent = levels[depth - 1]
                    level.packedCells = level.packedCells & 0xffff_0000 | parent.packedCells >> 16
                    level.interruptParent = parent.interruptParent
                    level.implicitController = parent.implicitController
                    level.enabled = parent.enabled
                    level.coherent = parent.coherent
                }
                level.reserved = depth == 1 && Bytes.equal(name, "reserved-memory")
                levels[depth] = level
                pending = Pending(node: Self.blankNode())
                pending.node.name = name
                pending.node.properties = UnsafeRawBufferPointer(rebasing: structure[min(cursor, structure.count)...])
                pending.open = true
            case 2:
                flush()
                guard depth >= 0 else { return false }
                depth -= 1
                if depth < 0 { return true }
            case 3:
                guard depth >= 0, let length = Bytes.be32(structure, cursor),
                      let nameOffset = Bytes.be32(structure, cursor + 4),
                      let value = Bytes.slice(structure, at: cursor + 8, length: Int(length)),
                      let key = Self.cString(strings, Int(nameOffset))
                else { return false }
                cursor += 8 + ((Int(length) + 3) & ~3)
                if let rootOnly {
                    if Bytes.equal(key, rootOnly) {
                        found = value
                        return true
                    }
                    continue
                }
                apply(key, value, &levels[depth], &pending)
            case 4:
                continue
            case 9:
                return depth < 0
            default:
                return false
            }
        }
        return false
    }

    static func blankNode() -> DeviceTreeNode {
        DeviceTreeNode(
            name: empty, compatible: empty, depth: 0,
            registers: MMIORange(), auxiliaryRegisters: MMIORange(), rawAddress: 0,
            interrupt: InterruptRoute(), dma: DMARequirements(), requirements: .none,
            enabled: true, isCPU: false, isMemory: false, isReservedMemory: false, noMap: false
        )
    }

    private func apply(
        _ key: UnsafeRawBufferPointer, _ value: UnsafeRawBufferPointer,
        _ level: inout DeviceTreeLevel, _ pending: inout Pending
    ) {
        func `is`(_ text: StaticString) -> Bool { Bytes.equal(key, text) }
        let cell = Bytes.be32(value, 0)
        let text = Self.cString(value, 0) ?? Self.empty
        if `is`("compatible") { pending.node.compatible = value }
        else if `is`("reg") { pending.reg = value }
        else if `is`("#address-cells") { level.childAddressCells = Int(min(cell ?? 2, 8)) }
        else if `is`("#size-cells") { level.childSizeCells = Int(min(cell ?? 1, 8)) }
        else if `is`("interrupt-parent") { level.interruptParent = cell ?? 0; level.implicitController = 0 }
        else if `is`("interrupt-controller") { pending.isController = true }
        else if `is`("#interrupt-cells") { pending.interruptCells = Int(min(cell ?? 0, 8)) }
        else if `is`("phandle") || `is`("linux,phandle") { pending.phandle = cell ?? 0 }
        else if `is`("ranges") { level.ranges = value; level.hasRanges = true }
        else if `is`("status") {
            if !(Bytes.equal(text, "okay") || Bytes.equal(text, "ok")) { level.enabled = false }
        }
        else if `is`("device_type") {
            pending.node.isCPU = Bytes.equal(text, "cpu")
            pending.node.isMemory = Bytes.equal(text, "memory")
            level.isPCI = Bytes.equal(text, "pci")
        }
        else if `is`("interrupts") { pending.interrupts = value }
        else if `is`("interrupts-extended") { pending.interruptsExtended = value }
        else if `is`("dma-coherent") { level.coherent = true }
        else if `is`("no-map") { pending.node.noMap = true }
        else if `is`("iommus") {
            pending.node.dma.translation = .iommu
            pending.node.dma.streamID = Bytes.be32(value, 4) ?? 0
        }
        else if `is`("clocks") { pending.node.requirements = pending.node.requirements.union(.clocks) }
        else if `is`("power-domains") { pending.node.requirements = pending.node.requirements.union(.powerDomain) }
        else if `is`("firmware-name") { pending.node.requirements = pending.node.requirements.union(.firmware) }
    }

    private func route(_ pending: Pending, parent: Controller?, _ controllers: Controllers) -> InterruptRoute {
        var spec = pending.interrupts
        var owner = parent
        if spec.count == 0, let phandle = Bytes.be32(pending.interruptsExtended, 0) {
            owner = controllers.find(phandle)
            spec = UnsafeRawBufferPointer(rebasing: pending.interruptsExtended[4...])
        }
        guard let controller = owner, controller.cells > 0,
              spec.count >= controller.cells * 4,
              let first = Bytes.be32(spec, 0)
        else { return InterruptRoute() }
        if controller.isGIC && controller.cells >= 3 { return Self.gicRoute(spec, 0) }
        return InterruptRoute(
            domain: .secondary, number: first,
            trigger: controller.cells >= 2 ? Self.trigger((Bytes.be32(spec, (controller.cells - 1) * 4) ?? 0) & 0xf) : .unspecified,
            controller: controller.phandle
        )
    }

    static func gicRoute(_ spec: UnsafeRawBufferPointer, _ o: Int) -> InterruptRoute {
        guard let first = Bytes.be32(spec, o), let number = Bytes.be32(spec, o + 4),
              let flags = Bytes.be32(spec, o + 8)
        else { return InterruptRoute() }
        let id: UInt32
        switch first {
        case 0 where number < 988: id = number + 32
        case 1 where number < 16: id = number + 16
        case 2 where number < 1024: id = number + 4096 // extended SPI
        case 3 where number < 64: id = number + 1056   // extended PPI
        default: return InterruptRoute()
        }
        return InterruptRoute(domain: .system, number: id, trigger: trigger(flags & 0xf))
    }

    static func trigger(_ flags: UInt32) -> InterruptTrigger {
        switch flags {
        case 1: return .edgeRising
        case 2: return .edgeFalling
        case 3: return .edgeBoth
        case 4: return .levelHigh
        case 8: return .levelLow
        default: return .unspecified
        }
    }

    private func translate(
        _ reg: UnsafeRawBufferPointer, _ index: Int, _ depth: Int,
        _ levels: UnsafeMutableBufferPointer<DeviceTreeLevel>
    ) -> MMIORange {
        let ac = levels[depth].addressCells
        let sc = levels[depth].sizeCells
        let offset = index * (ac + sc) * 4
        guard var address = Self.cells(reg, offset, ac),
              let length = Self.cells(reg, offset + ac * 4, sc), length > 0
        else { return MMIORange() }
        var level = depth - 1
        while level > 0 {
            let bus = levels[level]
            guard bus.hasRanges, !bus.isPCI, bus.addressCells <= 2, bus.childAddressCells <= 2 else {
                return MMIORange()
            }
            if bus.ranges.count > 0 {
                let childBytes = bus.childAddressCells * 4
                let parentBytes = bus.addressCells * 4
                let entry = childBytes + parentBytes + bus.childSizeCells * 4
                guard entry > 0, bus.childSizeCells <= 2 else { return MMIORange() }
                var cursor = 0
                var mapped = false
                while cursor + entry <= bus.ranges.count {
                    let child = Self.cells(bus.ranges, cursor, bus.childAddressCells) ?? 0
                    let parent = Self.cells(bus.ranges, cursor + childBytes, bus.addressCells) ?? 0
                    let size = Self.cells(bus.ranges, cursor + childBytes + parentBytes, bus.childSizeCells) ?? 0
                    if address >= child, address - child < size, length <= size - (address - child) {
                        let sum = parent.addingReportingOverflow(address - child)
                        guard !sum.overflow else { return MMIORange() }
                        address = sum.partialValue
                        mapped = true
                        break
                    }
                    cursor += entry
                }
                guard mapped else { return MMIORange() }
            }
            level -= 1
        }
        let range = MMIORange(base: address, length: length)
        return range.isValid ? range : MMIORange()
    }
}
