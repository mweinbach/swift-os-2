import SwiftOSDriverCore

public struct IndexedTreeNode {
    var name: UInt32 = 0
    var properties: UInt32 = 0
    public var parent: Int32 = -1
    /// Index one past the last descendant.
    public var end: Int32 = 0
    public var phandle: UInt32 = 0
    var interruptParent: UInt32 = 0
    /// Graph device that owns this node, or -1.
    public var device: Int32 = -1
    public var depth: UInt8 = 0
    var addressCells: UInt8 = 2
    var sizeCells: UInt8 = 1
    var flags: UInt8 = 0

    public var enabled: Bool { flags & 1 != 0 }
    public var coherent: Bool { flags & 2 != 0 }
    var isPCI: Bool { flags & 4 != 0 }
    var namesInterruptParent: Bool { flags & 8 != 0 }
    var isInterruptController: Bool { flags & 16 != 0 }
    var hasInterruptMap: Bool { flags & 32 != 0 }
}

public struct TreeHandle {
    var phandle: UInt32
    var node: Int32
}

/// A device tree parsed once into a table, with constant-time navigation
/// and logarithmic lookup by phandle.
public struct DeviceTreeIndex {
    public let tree: DeviceTreeInventory
    public private(set) var nodes: FixedList<IndexedTreeNode>
    private var handles: FixedList<TreeHandle>

    public static func nodeCount(_ tree: DeviceTreeInventory) -> Int {
        var cursor = 0, n = 0
        let s = tree.structure
        while let token = Bytes.be32(s, cursor) {
            cursor += 4
            switch token {
            case 1:
                guard let name = DeviceTreeInventory.cString(s, cursor) else { return n }
                cursor += (name.count + 4) & ~3
                n += 1
            case 2, 4: continue
            case 3:
                guard let len = Bytes.be32(s, cursor), len <= UInt32(s.count) else { return n }
                cursor += 8 + ((Int(len) + 3) & ~3)
            default: return n
            }
        }
        return n
    }

    public init?(_ tree: DeviceTreeInventory, arena: inout StorageArena) {
        let total = Self.nodeCount(tree)
        guard total > 0 else { return nil }
        self.tree = tree
        nodes = FixedList(arena.table(IndexedTreeNode.self, total))
        handles = FixedList(arena.table(TreeHandle.self, total))
        guard !arena.exhausted, parse() else { return nil }
    }

    private mutating func parse() -> Bool {
        let s = tree.structure
        var cursor = 0
        var current = -1
        while let token = Bytes.be32(s, cursor) {
            cursor += 4
            switch token {
            case 1:
                guard let name = DeviceTreeInventory.cString(s, cursor) else { return false }
                var n = IndexedTreeNode()
                n.name = UInt32(cursor)
                cursor += (name.count + 4) & ~3
                n.properties = UInt32(cursor)
                n.parent = Int32(current)
                if current >= 0 {
                    let p = nodes[current]
                    guard p.depth < 32 else { return false }
                    n.depth = p.depth + 1
                    n.interruptParent = p.interruptParent
                    n.flags = p.flags & 3
                } else {
                    guard nodes.count == 0 else { return false }
                    n.flags = 1
                }
                let index = nodes.count
                guard nodes.append(n) else { return false }
                current = index
                var node = n
                forEachProperty(index) { key, value in
                    let cell = Bytes.be32(value, 0)
                    guard key.count > 0 else { return true }
                    switch key[0] {
                    case 0x23: // #
                        if Bytes.equal(key, "#address-cells") { node.addressCells = UInt8(min(cell ?? 2, 8)) }
                        else if Bytes.equal(key, "#size-cells") { node.sizeCells = UInt8(min(cell ?? 1, 8)) }
                    case 0x70, 0x6c:
                        if Bytes.equal(key, "phandle") || Bytes.equal(key, "linux,phandle") { node.phandle = cell ?? 0 }
                    case 0x69:
                        if Bytes.equal(key, "interrupt-parent") { node.interruptParent = cell ?? 0; node.flags |= 8 }
                        else if Bytes.equal(key, "interrupt-controller") { node.flags |= 16 }
                        else if Bytes.equal(key, "interrupt-map") { node.flags |= 32 }
                    case 0x73:
                        if Bytes.equal(key, "status") {
                            let t = Bytes.text(value, 0, value.count)
                            if !(Bytes.equal(t, "okay") || Bytes.equal(t, "ok")) { node.flags &= ~1 }
                        }
                    case 0x64:
                        if Bytes.equal(key, "dma-coherent") { node.flags |= 2 }
                        else if Bytes.equal(key, "device_type") && Bytes.equal(Bytes.text(value, 0, value.count), "pci") {
                            node.flags |= 4
                        }
                    default: break
                    }
                    return true
                }
                nodes[index] = node
                if node.phandle != 0 { handles.append(TreeHandle(phandle: node.phandle, node: Int32(index))) }
            case 2:
                guard current >= 0 else { return false }
                nodes[current].end = Int32(nodes.count)
                current = Int(nodes[current].parent)
                if current < 0 { sortHandles(); return true }
            case 3:
                guard let len = Bytes.be32(s, cursor), Bytes.fits(s.count, at: cursor + 8, length: Int(len)) else { return false }
                cursor += 8 + ((Int(len) + 3) & ~3)
            case 4: continue
            default: return false
            }
        }
        return false
    }

    private func sortHandles() {
        // Shell sort: no recursion and no extra memory.
        var gap = handles.count / 2
        while gap > 0 {
            var i = gap
            while i < handles.count {
                let h = handles[i]
                var k = i
                while k >= gap && handles[k - gap].phandle > h.phandle { handles[k] = handles[k - gap]; k -= gap }
                handles[k] = h
                i += 1
            }
            gap /= 2
        }
    }

    public var count: Int { nodes.count }
    public subscript(_ i: Int) -> IndexedTreeNode { nodes[i] }
    func setDevice(_ node: Int, _ device: Int) { nodes[node].device = Int32(device) }

    public func node(phandle: UInt32) -> Int? {
        guard phandle != 0 else { return nil }
        var lo = 0, hi = handles.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let h = handles[mid]
            if h.phandle == phandle { return Int(h.node) }
            if h.phandle < phandle { lo = mid + 1 } else { hi = mid }
        }
        return nil
    }

    public func name(_ i: Int) -> UnsafeRawBufferPointer {
        DeviceTreeInventory.cString(tree.structure, Int(nodes[i].name)) ?? Bytes.empty
    }

    /// The name without its `@unit` suffix.
    public func baseName(_ i: Int) -> UnsafeRawBufferPointer {
        let n = name(i)
        var k = 0
        while k < n.count && n[k] != 0x40 { k += 1 }
        return Bytes.part(n, 0, k)
    }

    public func parent(_ i: Int) -> Int? { nodes[i].parent >= 0 ? Int(nodes[i].parent) : nil }

    public func forEachChild(_ i: Int, _ body: (Int) -> Void) {
        var c = i + 1
        while c < Int(nodes[i].end) { body(c); c = Int(nodes[c].end) }
    }

    public func child(_ i: Int, _ wanted: StaticString) -> Int? {
        var c = i + 1
        while c < Int(nodes[i].end) {
            if Bytes.equal(name(c), wanted) || Bytes.equal(baseName(c), wanted) { return c }
            c = Int(nodes[c].end)
        }
        return nil
    }

    public func forEachProperty(_ i: Int, _ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) -> Bool) {
        let s = tree.structure
        var cursor = Int(nodes[i].properties)
        while let token = Bytes.be32(s, cursor) {
            cursor += 4
            if token == 4 { continue }
            guard token == 3, let len = Bytes.be32(s, cursor), let off = Bytes.be32(s, cursor + 4),
                  let value = Bytes.slice(s, at: cursor + 8, length: Int(len)),
                  let key = DeviceTreeInventory.cString(tree.strings, Int(off)) else { return }
            if !body(key, value) { return }
            cursor += 8 + ((Int(len) + 3) & ~3)
        }
    }

    public func property(_ i: Int, _ key: StaticString) -> UnsafeRawBufferPointer? {
        var found: UnsafeRawBufferPointer?
        let want = Bytes.view(key)
        forEachProperty(i) { k, v in
            if k.count == want.count && Bytes.equal(k, want) { found = v; return false }
            return true
        }
        return found
    }

    public func has(_ i: Int, _ key: StaticString) -> Bool { property(i, key) != nil }
    public func cell(_ i: Int, _ key: StaticString, _ index: Int = 0) -> UInt32? {
        property(i, key).flatMap { Bytes.be32($0, index * 4) }
    }
    public func number(_ i: Int, _ key: StaticString) -> UInt64? {
        guard let v = property(i, key), v.count == 4 || v.count == 8 else { return nil }
        return DeviceTreeInventory.cells(v, 0, v.count / 4)
    }
    public func string(_ i: Int, _ key: StaticString, _ index: Int = 0) -> UnsafeRawBufferPointer? {
        property(i, key).flatMap { StringList.item($0, index) }
    }
    public func reference(_ i: Int, _ key: StaticString, _ index: Int = 0) -> Int? {
        cell(i, key, index).flatMap { node(phandle: $0) }
    }

    public func isCompatible(_ i: Int, _ c: StaticString) -> Bool {
        guard let list = property(i, "compatible") else { return false }
        return StringList.index(of: c, in: list) != nil
    }

    public func find(_ compatible: StaticString, after: Int = -1) -> Int? {
        var i = after + 1
        while i < nodes.count {
            if nodes[i].enabled && isCompatible(i, compatible) { return i }
            i += 1
        }
        return nil
    }

    /// Raw `reg` entry without translation.
    public func rawRange(_ i: Int, _ index: Int = 0) -> MMIORange? {
        guard let p = parent(i), let reg = property(i, "reg") else { return nil }
        let ac = Int(nodes[p].addressCells), sc = Int(nodes[p].sizeCells)
        let o = index * (ac + sc) * 4
        guard ac > 0, ac <= 4, sc <= 4, let a = DeviceTreeInventory.cells(reg, o, ac),
              let l = DeviceTreeInventory.cells(reg, o + ac * 4, sc) else { return nil }
        return MMIORange(base: a, length: l)
    }

    /// `reg` entry translated to a CPU physical address.
    public func range(_ i: Int, _ index: Int = 0) -> MMIORange? {
        guard var bus = parent(i), nodes[bus].addressCells <= 2, nodes[bus].sizeCells >= 1, nodes[bus].sizeCells <= 2,
              let r = rawRange(i, index), r.length > 0 else { return nil }
        var address = r.base
        while bus > 0 {
            guard !nodes[bus].isPCI, let up = parent(bus), let ranges = property(bus, "ranges") else { return nil }
            let cc = Int(nodes[bus].addressCells), pc = Int(nodes[up].addressCells), sc = Int(nodes[bus].sizeCells)
            guard cc <= 2, pc <= 2, sc <= 2 else { return nil }
            if ranges.count > 0 {
                let step = (cc + pc + sc) * 4
                guard step > 0 else { return nil }
                var o = 0
                var mapped = false
                while o + step <= ranges.count {
                    let c = DeviceTreeInventory.cells(ranges, o, cc) ?? 0
                    let p = DeviceTreeInventory.cells(ranges, o + cc * 4, pc) ?? 0
                    let n = DeviceTreeInventory.cells(ranges, o + (cc + pc) * 4, sc) ?? 0
                    if address >= c, address - c < n, r.length <= n - (address - c), p <= UInt64.max - (address - c) {
                        address = p + (address - c)
                        mapped = true
                        break
                    }
                    o += step
                }
                guard mapped else { return nil }
            }
            bus = up
        }
        let out = MMIORange(base: address, length: r.length)
        return out.isValid ? out : nil
    }

    func isGIC(_ i: Int) -> Bool {
        isCompatible(i, "arm,gic-v3") || isCompatible(i, "arm,gic-400")
            || isCompatible(i, "arm,cortex-a15-gic") || isCompatible(i, "arm,gic-v2")
    }

    /// The controller for plain `interrupts`: the nearest `interrupt-parent`,
    /// unless an ancestor on the way is itself an interrupt controller or
    /// translates interrupts with an `interrupt-map`.
    func interruptOwner(_ i: Int) -> Int? {
        var n = i
        while !nodes[n].namesInterruptParent, let p = parent(n) {
            if nodes[p].isInterruptController || nodes[p].hasInterruptMap { return p }
            n = p
        }
        return node(phandle: nodes[i].interruptParent)
    }

    /// An interrupt resolved to its final controller.
    public struct Interrupt {
        public var route: InterruptRoute
        public var owner: Int
        /// Second and third cells of a secondary specifier that has them
        /// ahead of the trigger cell.
        public var second: UInt32 = 0
        public var third: UInt32 = 0
    }

    /// Address and interrupt cells of one `interrupt-map` lookup.
    struct InterruptKey {
        var cells = (UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0))
        var addressCount = 0
        var count = 0
        static var limit: Int { 8 }

        subscript(_ k: Int) -> UInt32 {
            get { withUnsafeBytes(of: cells) { k >= 0 && k < 8 ? $0.load(fromByteOffset: k * 4, as: UInt32.self) : 0 } }
            set { withUnsafeMutableBytes(of: &cells) { if k >= 0 && k < 8 { $0.storeBytes(of: newValue, toByteOffset: k * 4, as: UInt32.self) } } }
        }
    }

    func interruptCells(_ i: Int) -> Int { Int(min(cell(i, "#interrupt-cells") ?? 0, 8)) }

    func decodeInterrupt(_ owner: Int, _ spec: UnsafeRawBufferPointer, _ o: Int, _ cells: Int) -> Interrupt? {
        if isGIC(owner) && cells >= 3 {
            let r = DeviceTreeInventory.gicRoute(spec, o)
            return r.domain != .none ? Interrupt(route: r, owner: owner) : nil
        }
        guard cells >= 1 else { return nil }
        let flags = cells >= 2 ? Bytes.r32be(spec, o + (cells - 1) * 4) : 0
        return Interrupt(route: InterruptRoute(domain: .secondary, number: Bytes.r32be(spec, o),
                                               trigger: DeviceTreeInventory.trigger(flags & 0xf),
                                               controller: nodes[owner].phandle),
                         owner: owner, second: cells >= 3 ? Bytes.r32be(spec, o + 4) : 0,
                         third: cells >= 4 ? Bytes.r32be(spec, o + 8) : 0)
    }

    /// Address cells in front of a child's specifier. Trees that omit the
    /// count on the mapping node rely on an ancestor's.
    func mapAddressCells(_ i: Int) -> Int {
        var n: Int? = i
        while let k = n {
            if let c = cell(k, "#address-cells") { return Int(min(c, 9)) }
            n = parent(k)
        }
        return 2
    }

    /// Walks `interrupt-map` entries from `owner` to a controller.
    func translateInterrupt(_ owner: Int, _ key: InterruptKey) -> Interrupt? {
        var at = owner, key = key, hops = 0
        while hops < 8 {
            hops += 1
            guard nodes[at].hasInterruptMap, let map = property(at, "interrupt-map") else {
                // Some trees name a target without `interrupt-controller`.
                let width = key.count - key.addressCount
                var spec = (UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0))
                return withUnsafeMutableBytes(of: &spec) { b in
                    var k = 0
                    while k < width { Bytes.putBE(UInt64(key[key.addressCount + k]), width: 4, into: b, at: k * 4); k += 1 }
                    return decodeInterrupt(at, UnsafeRawBufferPointer(b), 0, width)
                }
            }
            let mask = property(at, "interrupt-map-mask")
            if let mask, mask.count < key.count * 4 { return nil }
            var o = 0
            var next: Int?
            while Bytes.fits(map.count, at: o, length: (key.count + 1) * 4) {
                var hit = true, k = 0
                while k < key.count {
                    let m = mask.map { Bytes.r32be($0, k * 4) } ?? .max
                    if (Bytes.r32be(map, o + k * 4) ^ key[k]) & m != 0 { hit = false; break }
                    k += 1
                }
                o += key.count * 4
                guard let target = node(phandle: Bytes.r32be(map, o)),
                      let width = cell(target, "#interrupt-cells") else { return nil }
                let address = cell(target, "#address-cells") ?? 0
                guard address <= 8, width <= 8, Int(address + width) <= InterruptKey.limit else { return nil }
                let total = Int(address + width)
                o += 4
                guard Bytes.fits(map.count, at: o, length: total * 4) else { return nil }
                if hit && nodes[target].enabled {
                    if target == at { return decodeInterrupt(at, map, o + Int(address) * 4, Int(width)) }
                    key.addressCount = Int(address)
                    key.count = total
                    k = 0
                    while k < total { key[k] = Bytes.r32be(map, o + k * 4); k += 1 }
                    next = target
                    break
                }
                o += total * 4
            }
            guard let next else { return nil }
            at = next
        }
        return nil
    }

    func resolveInterrupt(_ owner: Int, _ spec: UnsafeRawBufferPointer, _ o: Int, _ cells: Int,
                          address: UnsafeRawBufferPointer) -> Interrupt? {
        guard nodes[owner].hasInterruptMap else { return decodeInterrupt(owner, spec, o, cells) }
        var key = InterruptKey()
        key.addressCount = mapAddressCells(owner)
        key.count = key.addressCount + cells
        guard key.count <= InterruptKey.limit else { return nil }
        var k = 0
        while k < key.count {
            key[k] = k < key.addressCount ? Bytes.r32be(address, k * 4) : Bytes.r32be(spec, o + (k - key.addressCount) * 4)
            k += 1
        }
        return translateInterrupt(owner, key)
    }

    /// Translates a specifier through the `interrupt-map` of `nexus` or of
    /// its nearest mapping ancestor. `address` and `specifier` hold
    /// big-endian cells.
    public func mapInterrupt(_ nexus: Int, address: UnsafeRawBufferPointer, specifier: UnsafeRawBufferPointer) -> Interrupt? {
        guard nexus >= 0, nexus < nodes.count, let at = mappingNode(nexus) else { return nil }
        let cells = interruptCells(at)
        guard cells > 0, specifier.count >= cells * 4 else { return nil }
        return resolveInterrupt(at, specifier, 0, cells, address: address)
    }

    func mappingNode(_ i: Int) -> Int? {
        var n: Int? = i
        while let k = n {
            if nodes[k].hasInterruptMap { return k }
            n = parent(k)
        }
        return nil
    }

    /// Route of legacy PCI interrupt `pin` (1...4 for INTA...INTD) of the
    /// function `requester` (bus, device, function) below `host`.
    public func pciInterrupt(_ host: Int, requester: UInt16, pin: UInt8) -> Interrupt? {
        guard host >= 0, host < nodes.count, pin >= 1, pin <= 4, let at = mappingNode(host),
              mapAddressCells(at) == 3, interruptCells(at) == 1 else { return nil }
        var key = InterruptKey()
        key.addressCount = 3
        key.count = 4
        key[0] = UInt32(requester) << 8
        key[3] = UInt32(pin)
        return translateInterrupt(at, key)
    }

    /// Visits each interrupt with the controller node and the second cell
    /// of a three-cell secondary specifier.
    public func forEachInterrupt(_ i: Int, _ body: (Int, InterruptRoute, Int, UInt32) -> Void) {
        forEachResolvedInterrupt(i) { k, r in body(k, r.route, r.owner, r.second) }
    }

    /// Visits each interrupt after `interrupt-map` translation, keeping
    /// every cell of a four-cell secondary specifier.
    public func forEachResolvedInterrupt(_ i: Int, _ body: (Int, Interrupt) -> Void) {
        var index = 0
        var address: UnsafeRawBufferPointer?
        func emit(_ owner: Int, _ spec: UnsafeRawBufferPointer, _ o: Int, _ cells: Int) {
            if nodes[owner].hasInterruptMap && address == nil { address = property(i, "reg") ?? Bytes.empty }
            if let r = resolveInterrupt(owner, spec, o, cells, address: address ?? Bytes.empty) { body(index, r) }
            index += 1
        }
        if let spec = property(i, "interrupts-extended") {
            var o = 0
            while let h = Bytes.be32(spec, o), let owner = node(phandle: h) {
                let cells = interruptCells(owner)
                guard Bytes.fits(spec.count, at: o + 4, length: cells * 4) else { return }
                emit(owner, spec, o + 4, cells)
                o += 4 + cells * 4
            }
        } else if let spec = property(i, "interrupts"), let owner = interruptOwner(i) {
            let cells = interruptCells(owner)
            guard cells > 0 else { return }
            var o = 0
            while o + cells * 4 <= spec.count { emit(owner, spec, o, cells); o += cells * 4 }
        }
    }

    /// Visits entries of a `<&supplier args...>` list.
    public func forEachSpecifier(_ list: UnsafeRawBufferPointer, cells: StaticString?,
                                 _ body: (Int, Int, UnsafeRawBufferPointer) -> Void) {
        var o = 0, index = 0
        while let h = Bytes.be32(list, o) {
            o += 4
            if h == 0 { index += 1; continue }
            guard let owner = node(phandle: h) else { return }
            let n = cells.map { Int(min(cell(owner, $0) ?? 0, 8)) } ?? 0
            guard let args = Bytes.slice(list, at: o, length: n * 4) else { return }
            body(index, owner, args)
            o += n * 4
            index += 1
        }
    }
}
