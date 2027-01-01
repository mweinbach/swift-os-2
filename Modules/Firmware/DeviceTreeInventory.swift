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
    /// Inferred from the property shape; see `DeviceTreeInventory`.
    public var interrupt: InterruptRoute
    public var dma: DMARequirements
    public var requirements: DeviceRequirements
    public var enabled: Bool
    public var isCPU: Bool
    public var isMemory: Bool
    public var isReservedMemory: Bool
    public var noMap: Bool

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
    var addressCells = 2
    var sizeCells = 1
    var childAddressCells = 2
    var childSizeCells = 1
    var ranges = UnsafeRawBufferPointer(start: nil, count: 0)
    var hasRanges = false
    var enabled = true
    var coherent = false
    var reserved = false
    var isPCI = false
}

/// Single-pass reader for flattened device trees, sized for large SoC trees.
public struct DeviceTreeInventory {
    public static var maximumDepth: Int { 16 }

    let structure: UnsafeRawBufferPointer
    let strings: UnsafeRawBufferPointer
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

    /// Reads a property of the root node.
    public func rootProperty(_ name: StaticString) -> UnsafeRawBufferPointer? {
        var result: UnsafeRawBufferPointer?
        withUnsafeTemporaryAllocation(of: DeviceTreeLevel.self, capacity: Self.maximumDepth) { levels in
            _ = walk(levels, rootOnly: name, found: &result) { _ in }
        }
        return result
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
            walk(levels, rootOnly: nil, found: &unused, body)
        }
    }

    struct Pending {
        var node: DeviceTreeNode
        var reg = DeviceTreeInventory.empty
        var interrupts = DeviceTreeInventory.empty
        var interruptsExtended = DeviceTreeInventory.empty
        var open = false
    }

    private func walk(
        _ levels: UnsafeMutableBufferPointer<DeviceTreeLevel>,
        rootOnly: StaticString?,
        found: inout UnsafeRawBufferPointer?,
        _ body: (DeviceTreeNode) -> Void
    ) -> Bool {
        var cursor = 0
        var depth = -1
        var pending = Pending(node: Self.blankNode())

        func flush() {
            guard pending.open else { return }
            pending.open = false
            guard depth > 0, rootOnly == nil else { return }
            var node = pending.node
            let level = levels[depth]
            let parent = levels[depth - 1]
            node.depth = depth
            node.enabled = level.enabled
            node.isReservedMemory = parent.reserved
            node.rawAddress = Self.cells(pending.reg, 0, min(level.addressCells, 4)) ?? 0
            if level.addressCells <= 2 && level.sizeCells >= 1 && level.sizeCells <= 2 {
                node.registers = translate(pending.reg, 0, depth, levels)
                node.auxiliaryRegisters = translate(pending.reg, 1, depth, levels)
            }
            node.interrupt = route(pending)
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
                    level.addressCells = parent.childAddressCells
                    level.sizeCells = parent.childSizeCells
                    level.enabled = parent.enabled
                    level.coherent = parent.coherent
                }
                level.reserved = depth == 1 && Bytes.equal(name, "reserved-memory")
                levels[depth] = level
                pending = Pending(node: Self.blankNode())
                pending.node.name = name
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

    /// This walker does not resolve `interrupt-parent`. It infers the GIC
    /// three-cell layout from the property shape, which suits inventory.
    /// Drivers that enable interrupts must resolve the route exactly.
    private func route(_ pending: Pending) -> InterruptRoute {
        let spec = pending.interrupts
        if spec.count == 0, pending.interruptsExtended.count >= 8 {
            return InterruptRoute(
                domain: .secondary,
                number: Bytes.be32(pending.interruptsExtended, 4) ?? 0,
                controller: Bytes.be32(pending.interruptsExtended, 0) ?? 0
            )
        }
        guard spec.count >= 4 else { return InterruptRoute() }
        let width = spec.count % 12 == 0 ? 3 : (spec.count == 8 ? 2 : 1)
        let first = Bytes.be32(spec, 0) ?? 0
        if width == 3, let number = Bytes.be32(spec, 4), let flags = Bytes.be32(spec, 8),
           first <= 1, number < 988 {
            return InterruptRoute(
                domain: .system,
                number: number + (first == 0 ? 32 : 16),
                trigger: Self.trigger(flags & 0xf)
            )
        }
        return InterruptRoute(
            domain: .secondary, number: first,
            trigger: width == 2 ? Self.trigger((Bytes.be32(spec, 4) ?? 0) & 0xf) : .unspecified
        )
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
