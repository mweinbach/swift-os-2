import SwiftOSDriverCore

extension SPIRVContext {
    // MARK: Interface

    mutating func pin(_ n: Int) -> Int {
        let r = allocate(n)
        a.reserve(r, n)
        return r
    }

    mutating func variable(_ v: Int, space: UInt8, at r: Int) {
        ids[v].kind = SPIRVKind.pointer
        ids[v].space = space
        ids[v].base = Int32(r)
        ids[v].root = Int32(v)
        ids[v].index = -1
    }

    func isGlobal(_ v: Int, _ storage: UInt8) -> Bool {
        ids[v].op == 59 && Int(ids[v].at) < bodyStart && word(Int(ids[v].at) + 3) == UInt32(storage)
    }

    mutating func interface() {
        if info.stage == .compute { _ = pin(4) }
        if info.stage == .fragment { fragmentInputs() }
        var v = 1
        while v < bound && ok {
            defer { v += 1 }
            guard ids[v].op == 59 && Int(ids[v].at) < bodyStart else { continue }
            let t = typeOf(v), storage = word(Int(ids[v].at) + 3)
            let used = ids[v].uses > 0
            switch storage {
            case 0:
                guard used else { continue }
                guard ids[t].op == 25 || ids[t].op == 26 || ids[t].op == 27 else { fail(.unsupported); return }
                if ids[t].op != 26 {
                    let image = Int(ids[ids[t].op == 27 ? elem(t) : t].at)
                    // Only plain 2D sampled images.
                    guard word(image + 3) == 1, word(image + 5) == 0, word(image + 6) == 0, word(image + 7) != 2 else {
                        fail(.unsupported); return
                    }
                }
                guard checkBinding(v) else { return }
                variable(v, space: SPIRVSpace.image, at: 0)
            case 1:
                guard used else { continue }
                if info.stage != .fragment { input(v, t) }
            case 2, 12:
                guard used else { continue }
                guard checkBinding(v) else { return }
                guard let k = resources.buffer(set: Int(ids[v].set), binding: Int(ids[v].binding)) else { fail(.tooManyBindings); return }
                if storage == 12 || ids[t].flags & SPIRVFlag.bufferBlock != 0 { resources.buffers[k].writable = true }
                variable(v, space: SPIRVSpace.buffer, at: 0)
                ids[v].slot = Int32(k)
                let r = pin(2)
                bases[k] = UInt8(r)
                a.uniform(r, index: ShaderABI.bufferVector + k, count: 2)
            case 3:
                output(v, t)
            case 6:
                guard used else { continue }
                let r = pin(size(t))
                variable(v, space: SPIRVSpace.registers, at: r)
                initialize(v, r)
            case 9:
                guard used else { continue }
                variable(v, space: SPIRVSpace.push, at: 0)
                resources.pushBytes = max(resources.pushBytes, min(byteSize(t, 0), ShaderABI.pushBytes))
            default:
                if used { fail(.unsupported) }
            }
        }
        if info.stage == .vertex {
            if info.position == 0xfc { fail(.interface) }
            if linked {
                var l = 0
                while l < 8 { if linkage.slot(l) >= 0 && !info.outputs[l].isUsed { fail(.interface) }; l += 1 }
            }
        }
        if info.stage == .fragment && !info.outputs[0].isUsed {
            info.outputs[0].register = UInt8(pin(4))
            info.outputs[0].components = 4
        }
        releaseTemps()
    }

    mutating func checkBinding(_ v: Int) -> Bool {
        guard ids[v].set >= 0 && ids[v].set < 4 && ids[v].binding >= 0 && ids[v].binding < 32 else { fail(.tooManyBindings); return false }
        return true
    }

    mutating func initialize(_ v: Int, _ r: Int) {
        let at = Int(ids[v].at)
        if word(at) >> 16 > 4 {
            let c = Int(word(at + 4))
            if c < bound { copy(c, to: r) }
        }
    }

    mutating func port(_ v: Int, _ t: Int) -> (Int, ShaderPort)? {
        let l = Int(ids[v].location) - 1
        let k = ids[t].op
        guard l >= 0 && l < 8, k == 21 || k == 22 || k == 23 else { fail(.interface); return nil }
        var p = ShaderPort()
        p.components = UInt8(size(t))
        p.type = machineType(t)
        p.flat = ids[v].flags & SPIRVFlag.flat != 0 || p.type != .f32
        return (l, p)
    }

    mutating func input(_ v: Int, _ t: Int) {
        let builtin = Int(ids[v].builtin) - 1
        if builtin < 0 {
            guard info.stage == .vertex else { fail(.interface); return }
            guard let (l, q) = port(v, t) else { return }; var p = q
            let r = pin(4)
            p.register = UInt8(r)
            info.inputs[l] = p
            variable(v, space: SPIRVSpace.registers, at: r)
            ids[v].flags |= SPIRVFlag.immutable
            return
        }
        let r: Int
        switch (info.stage, builtin) {
        case (.vertex, 42), (.vertex, 5):
            r = pin(1); info.vertexIndex = UInt8(r)
        case (.vertex, 43), (.vertex, 6):
            r = pin(1); info.instanceIndex = UInt8(r)
        case (.compute, 24):
            r = pin(3); a.uniform(r, index: ShaderABI.groupsVector, count: 3)
        case (.compute, 26):
            r = pin(3); copy(IR3Assembler.shared, to: r, 3)
        case (.compute, 27):
            r = 0
        case (.compute, 28):
            r = pin(3)
            var c = 0
            while c < 3 {
                let n = localSize(c)
                if n == 1 { a.move(r + c, IR3Assembler.shared + c) } else {
                    a.move(r + c, IR3Assembler.shared + c)
                    scale(r + c, r + c, n)
                    a.binary(.addU, r + c, .r(r + c), .r(c))
                }
                c += 1
            }
        case (.compute, 29):
            r = pin(1)
            scale(r, 2, localSize(1))
            a.binary(.addU, r, .r(r), .r(1))
            scale(r, r, localSize(0))
            a.binary(.addU, r, .r(r), .r(0))
        default: fail(.interface); return
        }
        variable(v, space: SPIRVSpace.registers, at: r)
        ids[v].flags |= SPIRVFlag.immutable
    }

    func localSize(_ c: Int) -> Int { Int(c == 0 ? info.localSize.0 : c == 1 ? info.localSize.1 : info.localSize.2) }

    /// d = s * k for a small constant factor.
    mutating func scale(_ d: Int, _ s: Int, _ k: Int) {
        if k == 1 { a.move(d, s) }
        else if k == 0 { a.immediate(d, 0) }
        else if k > 0 && k & (k - 1) == 0 { a.binary(.shl, d, .r(s), .i(k.trailingZeroBitCount)) }
        else { a.multiply(d, s, materialize(UInt32(truncatingIfNeeded: k)), scratch: temp()) }
    }

    mutating func fragmentInputs() {
        var smooth = false, flatLinear = false
        var v = 1
        while v < bound {
            if isGlobal(v, 1) && ids[v].uses > 0 && ids[v].builtin == 0 {
                guard let (l, p) = port(v, typeOf(v)) else { return }
                info.inputs[l] = p
                if !p.flat { if ids[v].flags & SPIRVFlag.linear != 0 { flatLinear = true } else { smooth = true } }
            }
            v += 1
        }
        linkage = ShaderLinkage(info)
        if smooth { info.perspective = UInt8(pin(2)) }
        if flatLinear { info.linear = UInt8(pin(2)) }
        v = 1
        while v < bound && ok {
            defer { v += 1 }
            guard isGlobal(v, 1) && ids[v].uses > 0 else { continue }
            let t = typeOf(v), builtin = Int(ids[v].builtin) - 1
            let r: Int
            if builtin < 0 {
                let l = Int(ids[v].location) - 1, n = size(t)
                r = pin(n)
                info.inputs[l].register = UInt8(r)
                let b = Int(ids[v].flags & SPIRVFlag.linear != 0 ? info.linear : info.perspective)
                var c = 0
                while c < n { a.input(r + c, slot: linkage.slot(l) * 4 + c, barycentric: b, flat: info.inputs[l].flat); c += 1 }
            } else if builtin == 15 {
                r = pin(4)
                info.coordinate = UInt8(r)
                let k = float(1.0 / 16)
                a.move(r, r, from: .u32, to: .f32)
                a.move(r + 1, r + 1, from: .u32, to: .f32)
                a.binary(.mulF, r, .r(r), k)
                a.binary(.mulF, r + 1, .r(r + 1), k)
            } else { fail(.interface); return }
            variable(v, space: SPIRVSpace.registers, at: r)
            ids[v].flags |= SPIRVFlag.immutable
        }
    }

    mutating func output(_ v: Int, _ t: Int) {
        let builtin = Int(ids[v].builtin) - 1
        if ids[t].op == 30 {
            // gl_PerVertex: position, point size, then distances nobody reads.
            guard info.stage == .vertex, member(t, 0).builtin == 0 else { fail(.interface); return }
            let r = pin(max(size(t), 5))
            info.position = UInt8(r)
            if Int(ids[t].count) > 1 && member(t, 1).builtin == 1 && writesMember(v, 1) { info.pointSize = UInt8(r + 4) }
            if writesMember(v, 2) || writesMember(v, 3) { fail(.interface); return }
            variable(v, space: SPIRVSpace.registers, at: r)
            return
        }
        if builtin >= 0 {
            guard info.stage == .vertex else { fail(.interface); return }
            switch builtin {
            case 0: let r = pin(4); info.position = UInt8(r); variable(v, space: SPIRVSpace.registers, at: r)
            case 1: let r = pin(1); info.pointSize = UInt8(r); variable(v, space: SPIRVSpace.registers, at: r)
            default: fail(.interface)
            }
            return
        }
        guard let (l, q) = port(v, t) else { return }; var p = q
        if info.stage == .fragment && l != 0 { fail(.interface); return }
        let r = pin(4)
        p.register = UInt8(r)
        info.outputs[l] = p
        variable(v, space: SPIRVSpace.registers, at: r)
        if info.stage == .fragment && p.components < 4 {
            var c = Int(p.components)
            while c < 4 { a.immediate(r + c, c < 3 ? 0 : p.type == .f32 ? Float(1).bitPattern : 1); c += 1 }
        }
    }

    func writesMember(_ v: Int, _ m: Int) -> Bool {
        var p = bodyStart
        while p < length {
            let h = word(p), o = h & 0xffff, n = Int(h >> 16)
            if n == 0 { return false }
            if (o == 65 || o == 66) && n > 4 && Int(word(p + 3)) == v {
                let i = Int(word(p + 4))
                if i < bound && Int(constant(i)) == m { return true }
            }
            if o == 62 && Int(word(p + 1)) == v { return true }
            p += n
        }
        return false
    }

    // MARK: Functions

    func next(_ p: Int) -> Int { p + max(Int(word(p) >> 16), 1) }
    func opAt(_ p: Int) -> Int { Int(word(p) & 0xffff) }

    mutating func function(_ f: Int) {
        guard ids[f].op == 54, depth < 8 else { fail(.unsupported); return }
        let start = Int(ids[f].at)
        var p = next(start)
        while ok && seek(p) && op != 56 {
            if op == 248 { ids[id(1)].label = Int32(a.label()) }
            if op == 245 { _ = define() }
            p += len
        }
        let savedEnd = functionEnd, savedBlock = block, savedStart = functionStart
        functionEnd = p; functionStart = start
        p = next(start)
        while ok && p < functionEnd && seek(p) {
            let here = p, n = len
            if op != 55 { instruction() }
            releaseTemps()
            releaseDead()
            p = here + n
        }
        // Whatever the callee still holds dies with it.
        var i = 0
        while i < live.count {
            let v = Int(live[i]), at = Int(ids[v].at)
            if at > start && at < p {
                release(v)
                live.swapRemove(i)
            } else { i += 1 }
        }
        functionEnd = savedEnd
        functionStart = savedStart
        block = savedBlock
    }

    mutating func call() {
        let here = pc, f = id(3), t = id(1), r = id(2)
        guard ids[f].op == 54 else { fail(.malformed); return }
        var p = next(Int(ids[f].at)), i = 4
        while opAt(p) == 55 {
            let param = Int(word(p + 2)), arg = id(i)
            guard param < bound, i < len else { fail(.malformed); return }
            let at = ids[param].at, uses = ids[param].uses
            ids[param] = ids[arg]
            ids[param].op = 55
            ids[param].at = at
            ids[param].uses = uses
            if ids[param].kind == SPIRVKind.value { ids[param].kind = SPIRVKind.alias }
            p = next(p); i += 1
        }
        let saved = (exitLabel, result, resultCount)
        let n = size(t)
        let out = allocate(n)
        exitLabel = a.label(); result = out; resultCount = n
        depth += 1
        function(f)
        depth -= 1
        a.bind(exitLabel)
        (exitLabel, result, resultCount) = saved
        _ = seek(here)
        own(r, type: t, at: out, count: n)
    }

    // MARK: Control flow

    func target(_ l: Int) -> Int { Int(ids[l].label) }

    func hasPhis(_ l: Int) -> Bool {
        var p = next(Int(ids[l].at))
        while opAt(p) == 8 || opAt(p) == 317 { p = next(p) }
        return opAt(p) == 245
    }

    /// Copies the values the phis of `l` expect from the current block.
    mutating func phis(_ l: Int) {
        var p = next(Int(ids[l].at))
        while opAt(p) == 8 || opAt(p) == 317 { p = next(p) }
        let first = p
        // Stage through temporaries when one phi reads another of the block.
        var tangled = false
        while opAt(p) == 245 {
            let s = phiSource(p)
            var q = first
            while opAt(q) == 245 { if Int(word(q + 2)) == s || (ids[s].kind == SPIRVKind.alias && overlaps(s, Int(word(q + 2)))) { tangled = true }; q = next(q) }
            p = next(p)
        }
        let end = p
        var staged = 0, total = 0
        if tangled {
            p = first
            while p < end { total += count(Int(word(p + 2))); p = next(p) }
            staged = temp(total)
            var o = staged
            p = first
            while p < end { let s = phiSource(p); copy(s, to: o); o += count(Int(word(p + 2))); p = next(p) }
        }
        p = first
        var o = staged
        while p < end {
            let r = Int(word(p + 2))
            if tangled { copy(o, to: Int(ids[r].base), count(r)); o += count(r) }
            else { copy(phiSource(p), to: Int(ids[r].base)) }
            p = next(p)
        }
    }

    func overlaps(_ x: Int, _ y: Int) -> Bool {
        Int(ids[x].base) < Int(ids[y].base) + count(y) && Int(ids[y].base) < Int(ids[x].base) + count(x)
    }

    func phiSource(_ p: Int) -> Int {
        let n = Int(word(p) >> 16)
        var i = 3
        while i + 1 < n {
            if Int(word(p + i + 1)) == block { let s = Int(word(p + i)); return s < bound ? s : 0 }
            i += 2
        }
        return 0
    }

    func fallsThrough(_ l: Int) -> Bool { Int(ids[l].at) == pc + len }

    mutating func go(_ l: Int) {
        guard ids[l].op == 248 else { fail(.malformed); return }
        phis(l)
        if !fallsThrough(l) { a.jump(target(l)) }
    }

    mutating func test(_ r: Int) { a.compare(.u32, .ne, IR3Assembler.predicate, .r(r), .i(0)) }

    /// Branches to `l` on the predicate, running its phi copies aside.
    mutating func goIf(_ l: Int, inverted: Bool = false) {
        guard ids[l].op == 248 else { fail(.malformed); return }
        if !hasPhis(l) { a.branch(target(l), inverted: inverted); return }
        let skip = a.label()
        a.branch(skip, inverted: !inverted)
        phis(l)
        a.jump(target(l))
        a.bind(skip)
    }

    mutating func leave() {
        if pc + len != functionEnd { a.jump(exitLabel) }
    }

    mutating func flow() {
        switch op {
        case 248:
            block = id(1)
            a.bind(target(block))
        case 245, 246, 247: break
        case 249: go(id(1))
        case 250:
            let c = id(1), yes = id(2), no = id(3)
            if isConstant(c) { go(constant(c) != 0 ? yes : no); return }
            if yes == no { fused = 0; go(yes); return }
            if fused != c { test(reg(c)) }
            fused = 0
            if fallsThrough(yes) { goIf(no, inverted: true); go(yes) }
            else { goIf(yes); go(no) }
        case 251:
            let s = reg(id(1))
            var i = 3
            while i + 1 < len {
                let k = imm(Int(Int32(bitPattern: lit(i))))
                compare(.u32, .eq, IR3Assembler.predicate, .r(s), k)
                goIf(id(i + 1))
                i += 2
            }
            go(id(2))
        case 252, 4416:
            guard info.stage == .fragment else { fail(.unsupported); return }
            let one = materialize(1)
            test(one)
            a.kill()
            if depth > 0 { a.jump(programEnd) } else { leave() }
        case 253: leave()
        case 254: copy(id(1), to: result, count: resultCount); leave()
        case 255: leave()
        default: fail(.unsupported)
        }
    }
}
