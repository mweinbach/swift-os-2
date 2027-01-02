import SwiftOSDriverCore

/// Programs the driver uses for its own clears and transfers.
enum AdrenoInternal {
    enum Program: Int { case copyWords, copyBytes, fill, cover, clear, blit, blitInteger }
    static let count = 7
    static let group: UInt32 = 64

    // Transfer uniforms:
    //   0: source address, destination address (both word aligned)
    //   1: source offset, destination offset, source pitch, destination pitch
    //   2: bytes per row, rows, byte step per lane, row step
    //   3: fill pattern

    static func build(_ p: Program, _ a: inout IR3Assembler) {
        switch p {
        case .copyWords, .copyBytes, .fill: transfer(p, &a)
        case .cover:
            // One triangle over the whole viewport, from the vertex index in r0.x.
            a.binary(.and, 4, .r(0), .i(1))
            a.binary(.shr, 5, .r(0), .i(1))
            a.move(4, 4, from: .u32, to: .f32)
            a.move(5, 5, from: .u32, to: .f32)
            a.immediate(6, float: 4); a.immediate(7, float: -1)
            a.ternary(.madF, 8, 4, 6, 7)
            a.ternary(.madF, 9, 5, 6, 7)
            a.immediate(10, float: 0.5); a.immediate(11, float: 1)
        case .clear:
            a.uniform(0, index: 0, count: 4)
        case .blit, .blitInteger:
            // uv = pixel * scale + bias, with the pixel center in r0.xy.
            a.uniform(4, index: 0, count: 4)
            let k = IR3Source.r(12)
            a.immediate(12, float: 1.0 / 16)
            a.move(8, 0, from: .u32, to: .f32); a.move(9, 1, from: .u32, to: .f32)
            a.binary(.mulF, 8, .r(8), k); a.binary(.mulF, 9, .r(9), k)
            a.ternary(.madF, 8, 8, 4, 6); a.ternary(.madF, 9, 9, 5, 7)
            a.immediate(13, 0)
            a.texture(.sampleLod, 16, coordinate: 8, extra: 13, texture: 0, sampler: 1, type: p == .blit ? .f32 : .u32)
        }
    }

    static func pipeline(_ cover: AdrenoProgram, _ fragment: AdrenoProgram, blit: Bool) -> AdrenoPipeline {
        var g = AdrenoPipeline()
        g.vertex = cover; g.fragment = fragment
        g.vertexID = 0; g.position = 8
        g.color = blit ? 16 : 0
        if blit { g.coordinate = 0 }
        return g
    }

    private static func transfer(_ p: Program, _ a: inout IR3Assembler) {
        let src = 4, dst = 6, so = 8, dof = 9, sp = 10, dp = 11, len = 12, rows = 13, xstep = 14, ystep = 15
        let pat = 16
        a.uniform(4, index: 0, count: 4)
        a.uniform(8, index: 1, count: 4)
        a.uniform(12, index: 2, count: 4)
        if p == .fill { a.uniform(16, index: 3, count: 4) }
        let x0 = 20, y = 21, x = 22, s = 23, d = 24, t = 25, u = 26, v = 27, c = 28, end = 29, acc = 30, m = 31, q = 32, n = 33
        a.move(x0, IR3Assembler.shared)
        a.binary(.shl, x0, .r(x0), .i(6))
        a.binary(.addU, x0, .r(x0), .r(0))
        a.binary(.shl, x0, .r(x0), .i(2))
        a.move(y, IR3Assembler.shared + 1)
        a.immediate(n, 0xffff_fffc)
        let rowLoop = a.label(), colLoop = a.label(), nextRow = a.label(), done = a.label()
        a.bind(rowLoop)
        a.compare(.u32, .ge, IR3Assembler.predicate, .r(y), .r(rows))
        a.branch(done)
        a.multiply(s, y, sp, scratch: t); a.binary(.addU, s, .r(s), .r(so))
        a.multiply(d, y, dp, scratch: t); a.binary(.addU, d, .r(d), .r(dof))
        a.move(x, x0)
        if p == .copyBytes {
            a.binary(.addU, end, .r(d), .r(len))
            a.binary(.and, m, .r(d), .r(n))
            a.binary(.addU, x, .r(x), .r(m))
        } else { a.move(end, len) }
        a.bind(colLoop)
        a.compare(.u32, .ge, IR3Assembler.predicate, .r(x), .r(end))
        a.branch(nextRow)
        switch p {
        case .copyWords:
            a.binary(.addU, u, .r(s), .r(x))
            a.binary(.addU, v, .r(d), .r(x))
            a.load(acc, base: src, index: u)
            a.store(acc, base: dst, index: v)
        case .fill:
            a.binary(.addU, v, .r(d), .r(x))
            a.binary(.and, c, .r(x), .i(12))
            a.move(acc, pat)
            var i = 1
            while i < 4 { a.compare(.u32, .eq, u, .r(c), .i(i * 4)); a.select(acc, u, pat + i, acc); i += 1 }
            a.store(acc, base: dst, index: v)
        default:
            a.load(acc, base: dst, index: x)
            var b = 0
            while b < 4 {
                a.binary(.addU, q, .r(x), .i(b))
                a.compare(.u32, .ge, c, .r(q), .r(d))
                a.compare(.u32, .lt, t, .r(q), .r(end))
                a.binary(.and, c, .r(c), .r(t))
                a.binary(.subU, q, .r(q), .r(d))
                a.binary(.addU, q, .r(q), .r(s))
                a.select(q, c, q, s)
                a.binary(.and, u, .r(q), .r(n))
                a.load(u, base: src, index: u)
                a.binary(.and, q, .r(q), .i(3))
                a.binary(.shl, q, .r(q), .i(3))
                a.binary(.shr, u, .r(u), .r(q))
                a.binary(.and, u, .r(u), .i(255))
                a.immediate(m, ~(UInt32(255) << UInt32(b * 8)))
                if b > 0 { a.binary(.shl, u, .r(u), .i(b * 8)) }
                a.binary(.and, v, .r(acc), .r(m))
                a.binary(.or, v, .r(v), .r(u))
                a.select(acc, c, v, acc)
                b += 1
            }
            a.store(acc, base: dst, index: x)
        }
        a.binary(.addU, x, .r(x), .r(xstep))
        a.jump(colLoop)
        a.bind(nextRow)
        a.binary(.addU, y, .r(y), .r(ystep))
        a.jump(rowLoop)
        a.bind(done)
    }
}
