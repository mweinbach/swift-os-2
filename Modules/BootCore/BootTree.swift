import SwiftOSDriverCore

/// Rewrites a flattened device tree so that a kernel entered without UEFI
/// finds its command line, initrd, and RAM. Everything else is copied as is.
public struct BootTreeFixups {
    public var bootargs = BootText.empty
    public var initrd: UInt64 = 0
    public var initrdSize: UInt64 = 0
    /// RAM ranges. When given, they replace the tree's `/memory` nodes.
    public var memory = UnsafeBufferPointer<MMIORange>(start: nil, count: 0)

    public init() {}

    static var addedNames: StaticString {
        "bootargs\0linux,initrd-start\0linux,initrd-end\0device_type\0reg\0"
    }

    /// Upper bound on the size of the rewritten tree.
    public func capacity(for tree: BootBytes) -> Int {
        tree.count + bootargs.count + memory.count * 16 + 1024
    }

    struct Out {
        let b: UnsafeMutableRawBufferPointer
        var n = 0
        var full = false
        mutating func word(_ v: UInt32) {
            if !Bytes.putBE(UInt64(v), width: 4, into: b, at: n) { full = true }
            n += 4
        }
        mutating func bytes(_ s: BootBytes) {
            if s.count > 0 && !Bytes.copy(s, into: b, at: n) { full = true }
            n += s.count
        }
        mutating func pad() { while n & 3 != 0 { if n < b.count { b[n] = 0 } else { full = true }; n += 1 } }
        mutating func begin(_ name: StaticString) { word(1); bytes(Bytes.view(name)); n += 1; pad() }
        mutating func prop(_ name: Int, _ size: Int) { word(3); word(UInt32(size)); word(UInt32(name)) }
        mutating func quad(_ v: UInt64) { word(UInt32(truncatingIfNeeded: v >> 32)); word(UInt32(truncatingIfNeeded: v)) }
    }

    static func cString(_ b: BootBytes, _ o: Int) -> BootBytes? {
        guard o >= 0, o < b.count else { return nil }
        var e = o
        while e < b.count && b[e] != 0 { e += 1 }
        return e < b.count ? BootBytes(rebasing: b[o..<e]) : nil
    }

    static func isMemory(_ name: BootBytes) -> Bool {
        Bytes.equal(name, "memory") || Bytes.hasPrefix(name, "memory@")
    }

    /// Returns the size written to `out`.
    public func apply(to tree: BootBytes, into out: UnsafeMutableRawBufferPointer) -> Int? {
        func h(_ o: Int) -> Int { Int(Bytes.be32(tree, o) ?? 0) }
        guard tree.count >= 40, h(0) == 0xd00d_feed, h(4) <= tree.count, h(20) >= 17,
              let whole = Bytes.slice(tree, at: 0, length: h(4)),
              let st = Bytes.slice(whole, at: h(8), length: h(36)),
              let names = Bytes.slice(whole, at: h(12), length: h(32))
        else { return nil }
        Bytes.wipe(out)
        var w = Out(b: out, n: 40)

        // Reservation map.
        var r = h(16)
        while true {
            guard let e = Bytes.slice(whole, at: r, length: 16) else { return nil }
            w.bytes(e); r += 16
            if Bytes.be64(e, 0) == 0 && Bytes.be64(e, 8) == 0 { break }
        }
        let structStart = w.n
        let base = names.count
        let nArgs = base, nStart = base + 9, nEnd = base + 28, nType = base + 45, nReg = base + 57

        func chosenProps(_ w: inout Out) {
            if bootargs.count > 0 { w.prop(nArgs, bootargs.count + 1); w.bytes(bootargs); w.n += 1; w.pad() }
            if initrdSize > 0 {
                w.prop(nStart, 8); w.quad(initrd)
                w.prop(nEnd, 8); w.quad(initrd + initrdSize)
            }
        }

        var o = 0, depth = 0, skipping = 0
        var inChosen = false, sawChosen = false, done = false
        var addressCells = 2, sizeCells = 1
        while !done {
            guard let tok = Bytes.be32(st, o) else { return nil }
            let start = o
            o += 4
            switch tok {
            case 1:
                guard let name = Self.cString(st, o) else { return nil }
                o = (o + name.count + 4) & ~3
                depth += 1
                if skipping > 0 { skipping += 1; continue }
                if depth == 2 && memory.count > 0 && Self.isMemory(name) { skipping = 1; continue }
                w.bytes(BootBytes(rebasing: st[start..<min(o, st.count)]))
                if depth == 2 && Bytes.equal(name, "chosen") { inChosen = true; sawChosen = true; chosenProps(&w) }
            case 2:
                if skipping > 0 { skipping -= 1; depth -= 1; continue }
                if depth == 2 { inChosen = false }
                if depth == 1 {
                    if !sawChosen { w.begin("chosen"); chosenProps(&w); w.word(2) }
                    if memory.count > 0 {
                        guard addressCells >= 1, addressCells <= 2, sizeCells >= 1, sizeCells <= 2 else { return nil }
                        w.begin("memory@0")
                        w.prop(nType, 7); w.bytes(Bytes.view("memory")); w.n += 1; w.pad()
                        w.prop(nReg, memory.count * (addressCells + sizeCells) * 4)
                        var i = 0
                        while i < memory.count {
                            let m = memory[i]
                            if addressCells == 2 { w.quad(m.base) } else { w.word(UInt32(truncatingIfNeeded: m.base)) }
                            if sizeCells == 2 { w.quad(m.length) } else { w.word(UInt32(truncatingIfNeeded: m.length)) }
                            i += 1
                        }
                        w.word(2)
                    }
                }
                depth -= 1
                guard depth >= 0 else { return nil }
                w.word(2)
            case 3:
                guard let len = Bytes.be32(st, o), let no = Bytes.be32(st, o + 4),
                      let value = Bytes.slice(st, at: o + 8, length: Int(len)),
                      let name = Self.cString(names, Int(no))
                else { return nil }
                o = (o + 8 + Int(len) + 3) & ~3
                guard o <= st.count else { return nil }
                if skipping > 0 { continue }
                if depth == 1 && len == 4 {
                    if Bytes.equal(name, "#address-cells") { addressCells = Int(Bytes.be32(value, 0) ?? 2) }
                    if Bytes.equal(name, "#size-cells") { sizeCells = Int(Bytes.be32(value, 0) ?? 1) }
                }
                if inChosen && depth == 2 {
                    if bootargs.count > 0 && Bytes.equal(name, "bootargs") { continue }
                    if initrdSize > 0 && (Bytes.equal(name, "linux,initrd-start") || Bytes.equal(name, "linux,initrd-end")) { continue }
                }
                w.bytes(BootBytes(rebasing: st[start..<o]))
            case 4:
                break
            case 9:
                guard depth == 0 else { return nil }
                w.word(9); done = true
            default:
                return nil
            }
        }
        let structSize = w.n - structStart, namesStart = w.n
        w.bytes(names); w.bytes(Bytes.view(Self.addedNames))
        let namesSize = w.n - namesStart
        w.pad()
        guard !w.full else { return nil }
        func put(_ o: Int, _ v: Int) { Bytes.putBE(UInt64(v), width: 4, into: out, at: o) }
        put(0, 0xd00d_feed); put(4, w.n); put(8, structStart); put(12, namesStart); put(16, 40)
        put(20, 17); put(24, 16); put(28, h(28)); put(32, namesSize); put(36, structSize)
        return w.n
    }
}
