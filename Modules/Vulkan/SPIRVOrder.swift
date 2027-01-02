import SwiftOSDriverCore

/// Lays out the blocks of each function in reverse postorder, so that the
/// only branches that go backwards close a loop. Compilers may place a
/// loop's exit ahead of its body; liveness over linear ranges relies on
/// every other edge running forwards.
enum SPIRVOrder {
    struct Block {
        var start: Int32 = 0
        var end: Int32 = 0
        var last: Int32 = 0
        var merge: Int32 = 0
        var next: Int32 = 0
        var seen = false
    }

    static func bytes(_ module: UnsafeRawBufferPointer, bound: Int, blocks: Int) -> Int {
        module.count + bound * 4 + blocks * (MemoryLayout<Block>.stride + 8) + 64
    }

    /// Number of blocks, or nil when the instruction stream is broken.
    static func blocks(_ m: UnsafeRawBufferPointer) -> Int? {
        var p = 20, n = 0
        while p < m.count {
            let h = Bytes.r32(m, p), len = Int(h >> 16) * 4
            guard len > 0, p + len <= m.count else { return nil }
            if h & 0xffff == 248 { n += 1 }
            p += len
        }
        return n
    }

    /// A reordered copy of `m`, or `m` itself when it cannot be reordered.
    static func layout(_ m: UnsafeRawBufferPointer, bound: Int, arena: inout StorageArena) -> UnsafeRawBufferPointer {
        guard let total = blocks(m), total > 1 else { return m }
        let out = arena.bytes(m.count)
        let index = arena.table(Int32.self, bound)
        let table = arena.table(Block.self, total)
        let stack = arena.table(Int32.self, total)
        let order = arena.table(Int32.self, total)
        guard !arena.exhausted else { return m }
        _ = Bytes.move(m, into: out)

        func word(_ i: Int) -> Int { Int(Bytes.r32(m, i * 4)) }
        func op(_ i: Int) -> Int { word(i) & 0xffff }
        func len(_ i: Int) -> Int { word(i) >> 16 }
        func find(_ id: Int) -> Int { id < bound ? Int(index[id]) - 1 : -1 }
        let length = m.count / 4

        /// Successor `k` of a block, the merge target first so that it
        /// lands after everything else the block leads to.
        func successor(_ b: Block, _ k: Int) -> Int? {
            if k == 0 { return Int(b.merge) }
            let t = Int(b.last), n = len(t)
            switch op(t) {
            case 249: return k == 1 && n > 1 ? word(t + 1) : nil
            case 250:
                guard k <= 2, n > 3 else { return nil }
                let x = word(t + 2), y = word(t + 3)
                let later = find(x) > find(y) ? x : y, earlier = later == x ? y : x
                return k == 1 ? later : earlier
            case 251:
                guard n > 2 else { return nil }
                if k == 1 { return word(t + 2) }
                let i = 4 + (k - 2) * 2
                return i < n ? word(t + i) : nil
            default: return nil
            }
        }

        var p = 5
        while p < length {
            guard op(p) == 54 else { p += len(p); continue }
            p += len(p)
            while p < length && op(p) != 248 && op(p) != 56 { p += len(p) }
            let first = p
            var count = 0
            while p < length && op(p) != 56 {
                if op(p) == 248 {
                    guard len(p) > 1, word(p + 1) < bound, index[word(p + 1)] == 0 else { return m }
                    if count > 0 { table[count - 1].end = Int32(p) }
                    table[count] = Block(start: Int32(p))
                    count += 1
                    index[word(p + 1)] = Int32(count)
                }
                if op(p) == 246 && len(p) > 1 { table[count - 1].merge = Int32(truncatingIfNeeded: word(p + 1)) }
                table[count - 1].last = Int32(p)
                p += len(p)
            }
            guard p < length else { return m }
            guard count > 0 else { continue }
            table[count - 1].end = Int32(p)

            var depth = 1, done = 0
            stack[0] = 0; table[0].seen = true
            while depth > 0 {
                let b = Int(stack[depth - 1])
                if let s = successor(table[b], Int(table[b].next)) {
                    table[b].next += 1
                    let c = find(s)
                    if c >= 0 && !table[c].seen {
                        table[c].seen = true
                        stack[depth] = Int32(c); depth += 1
                    }
                } else {
                    order[done] = Int32(b); done += 1
                    depth -= 1
                }
            }

            var at = first
            func emit(_ b: Int) {
                let s = Int(table[b].start), n = Int(table[b].end) - s
                _ = Bytes.move(Bytes.part(m, s * 4, n * 4), into: out, at: at * 4)
                at += n
            }
            var i = done - 1
            while i >= 0 { emit(Int(order[i])); i -= 1 }
            i = 0
            while i < count {
                if !table[i].seen { emit(i) }
                index[word(Int(table[i].start) + 1)] = 0
                i += 1
            }
        }
        return Bytes.frozen(out)
    }
}
