import SwiftOSBootCore
import SwiftOSDriverCore

func keep(_ bytes: [UInt8]) -> BootBytes {
    let p = UnsafeMutableRawBufferPointer.allocate(byteCount: max(bytes.count, 1), alignment: 8)
    p.copyBytes(from: bytes)
    return BootBytes(start: p.baseAddress, count: bytes.count)
}
func keep(_ s: String) -> BootBytes { keep(Array(s.utf8)) }
func str(_ b: BootBytes) -> String { String(decoding: b, as: UTF8.self) }
func render(_ body: (inout TextWriter) -> Void) -> String {
    var buffer = [UInt8](repeating: 0, count: 4096)
    return buffer.withUnsafeMutableBytes { raw in
        var w = TextWriter(storage: raw)
        body(&w)
        return str(w.written)
    }
}
func le(_ b: inout [UInt8], _ o: Int, _ v: UInt64, _ n: Int) {
    for i in 0..<n { b[o + i] = UInt8(truncatingIfNeeded: v >> UInt64(i * 8)) }
}

@main
struct BootCoreTests {
    static func main() {
        digest()
        state()
        guardian()
        slot()
        images()
        link()
        tree()
        dhcp()
        print("boot core tests: \(checksRun) checks passed")
    }

    static func digest() {
        let cases: [([UInt8], String)] = [
            ([], "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            (Array("abc".utf8), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ([UInt8](repeating: 97, count: 55), "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"),
            ([UInt8](repeating: 97, count: 56), "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"),
            ([UInt8](repeating: 97, count: 64), "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"),
            ([UInt8](repeating: 97, count: 1000), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3"),
        ]
        for (data, hex) in cases {
            check(render { BootDigest.write(keep(data), to: &$0) } == hex)
            check(BootDigest.matches(keep(data), hex: keep(hex.uppercased())))
            check(!BootDigest.matches(keep(data + [1]), hex: keep(hex)))
        }
        check(!BootDigest.matches(keep("abc"), hex: keep("zz")))
    }

    static func state() {
        var s = BootState()
        var c = s.choose(preferred: .payload, hasLive: true, hasA: false, hasB: false)
        check(c.target == .capture && !c.immediate)
        c = s.choose(preferred: .link, hasLive: false, hasA: false, hasB: false)
        check(c.target == .probe)

        // A trial runs once. If nobody confirms it, the next boot falls back.
        s.once = .slotA
        c = s.choose(preferred: .payload, hasLive: true, hasA: true, hasB: false)
        check(c.target == .slotA && c.immediate && s.once == .none && s.trial == .slotA)
        var again = BootState(keep(render { s.write(to: &$0) }))
        check(again == s)
        c = again.choose(preferred: .payload, hasLive: true, hasA: true, hasB: false)
        check(c.target == .capture && again.failed == .slotA && again.trial == .none)

        check(s.confirm(.slotA) && !s.confirm(.link))
        c = s.choose(preferred: .payload, hasLive: true, hasA: true, hasB: true)
        check(c.target == .slotA && !c.immediate && s.failed == .none)
        s.once = .slotB
        c = s.choose(preferred: .payload, hasLive: true, hasA: true, hasB: true)
        check(c.target == .slotB)
        c = s.choose(preferred: .payload, hasLive: true, hasA: true, hasB: true)
        check(c.target == .slotA && s.failed == .slotB)

        s.once = .link
        c = s.choose(preferred: .payload, hasLive: false, hasA: false, hasB: false)
        check(c.target == .probe && s.active == .none)

        let m = BootMenuConfig(keep("# menu\r\ndefault link\r\ntimeout 3\nserial\n"))
        check(m.preferred == .link && m.timeoutSeconds == 3 && m.serial)
        check(BootMenuConfig(keep("default bogus\ntimeout x")).preferred == .capture)
    }

    static func guardian() {
        let a = "7d81cdb0-168d-46c6-8a6e-f4c6e737cd6a", b = "11111111-2222-3333-4444-555555555555"
        let m = BootMenuConfig(keep("default payload\ninstalled\nroot \(a)\ncontrol \(b)\n"))
        check(m.installed && !m.root.isZero && !m.control.isZero && m.root != m.control)
        check(!BootMenuConfig(keep("default disk")).installed && BootMenuConfig(keep("default disk")).preferred == .disk)
        var s = BootState()
        check(s.choose(preferred: .payload, hasLive: true, hasA: false, hasB: false, fallback: .link).target == .link)
        s.once = .disk
        let c = s.choose(preferred: .link, hasLive: true, hasA: false, hasB: false)
        check(c.target == .disk && c.immediate && s.once == .none)

        var g = BootGuard()
        check(g.judge(nil) == .none)
        var r = InstallRecord(root: m.root)
        r.boot = 40; r.state = .up
        check(g.arm(.slotB, after: r) == 41 && g.armed)
        let text = render { g.write(to: &$0) }
        check(text.utf8.count == BootGuard.size && BootGuard(keep(text)) == g)
        var stale = g
        check(stale.judge(r) == .failed && !stale.armed && stale.last == .failed && stale.judge(r) == .none)
        var lost = g
        check(lost.judge(nil) == .failed)
        r.boot = 41
        var good = g
        check(good.judge(r) == .ok && !BootGuard.Verdict.ok.wantsLink)
        var t = g
        _ = t.arm(.slotA, test: true, after: r)
        check(BootGuard(keep(render { t.write(to: &$0) })) == t)
        r.boot = 42
        check(t.judge(r) == .link && !t.test)
        r.boot = 41; r.state = .link
        var asked = g
        check(asked.judge(r) == .link)
        r.state = .failed
        check(g.judge(r) == .failed)
        var broken = BootGuard(keep("garbage"))
        check(broken.judge(r) == .failed)
        check(render { BootGuard.arguments(keep("stay=forever"), root: m.root, control: m.control, boot: 5, to: &$0) }
              == "stay=forever root=\(a) control=\(b) boot=5")
        check(render { BootGuard.arguments(keep(""), root: m.root, control: m.control, boot: 6, trial: true, to: &$0) }
              == "root=\(a) control=\(b) boot=6 trial")

        var hd = [UInt8](repeating: 0, count: 42)
        hd[0] = 4; hd[1] = 1; hd[2] = 42; hd[40] = 2; hd[41] = 2
        le(&hd, 24, m.root.low, 8); le(&hd, 32, m.root.high, 8)
        let end: [UInt8] = [0x7f, 0xff, 4, 0], pci: [UInt8] = [1, 1, 6, 0, 0, 0]
        check(BootPath.hardDrive(keep(pci + hd + end)) == 6 && BootPath.length(keep(pci + hd + end)) == 48)
        check(BootPath.partition(keep(pci + hd)) == m.root && BootPath.partition(keep(pci + end)) == nil)
        check(BootPath.length(keep([1, 1, 0, 0])) == nil)
    }

    static func slot() {
        let h = String(repeating: "a", count: 64)
        let c = BootSlotConfig(keep("name my loader\nimage PAYLOAD.BIN \(h)\nargs console=tty0 quiet\ntree auto\nload 0x80000000\nentry 16\nmmu on\n"))
        check(c != nil)
        check(str(c!.label) == "my loader" && str(c!.image.name) == "PAYLOAD.BIN" && str(c!.args) == "console=tty0 quiet")
        check(c!.tree == .auto && c!.load == 0x8000_0000 && c!.entry == 16 && c!.keepMMU && !c!.dtb.isPresent)
        for bad in ["", "image X.EFI", "image ..\\X \(h)", "image X \(h)\nwhat 1", "image X \(h)\nload zz", "image X \(h)\nmmu maybe"] {
            check(BootSlotConfig(keep(bad)) == nil, bad)
        }
        check(BootText.number(keep("0x10000000000000000")) == nil && BootText.number(keep("12a")) == nil)
    }

    static func images() {
        var pe = [UInt8](repeating: 0, count: 512)
        pe[0] = 0x4d; pe[1] = 0x5a; le(&pe, 0x3c, 0x80, 4); le(&pe, 0x80, 0x4550, 4)
        le(&pe, 0x84, 0xaa64, 2); le(&pe, 0x98, 0x20b, 2); le(&pe, 0x38, 0x644d_5241, 4)
        check(BootImage(keep(pe))?.kind == .efi)
        le(&pe, 0x84, 0x8664, 2)
        check(BootImage(keep(pe)) == nil)

        var elf = [UInt8](repeating: 0, count: 512)
        le(&elf, 0, 0x464c_457f, 4); elf[4] = 2; elf[5] = 1
        le(&elf, 16, 2, 2); le(&elf, 18, 183, 2); le(&elf, 24, 0x4008_0010, 8); le(&elf, 32, 64, 8)
        le(&elf, 54, 56, 2); le(&elf, 56, 2, 2)
        for (i, seg) in [(0x4008_0000, 64, 64), (0x4009_0000, 32, 4096)].enumerated() {
            let h = 64 + i * 56
            le(&elf, h, 1, 4); le(&elf, h + 8, 256, 8); le(&elf, h + 24, UInt64(seg.0), 8)
            le(&elf, h + 32, UInt64(seg.1), 8); le(&elf, h + 40, UInt64(seg.2), 8)
        }
        let e = BootImage(keep(elf))
        check(e?.kind == .elf && e?.base == 0x4008_0000 && e?.span == 0x11000 && e?.entry == 0x4008_0010)
        var n = 0
        e?.forEachSegment { _ in n += 1 }
        check(n == 2)
        var bad = elf
        le(&bad, 64 + 32, 4096, 8)
        check(BootImage(keep(bad)) == nil)
        bad = elf
        le(&bad, 24, 0x1000, 8)
        check(BootImage(keep(bad)) == nil)

        var img = [UInt8](repeating: 0, count: 256)
        le(&img, 8, 0x80000, 8); le(&img, 16, 0x100000, 8); le(&img, 0x38, 0x644d_5241, 4)
        let l = BootImage(keep(img))
        check(l?.kind == .linux && l?.relocatable == true && l?.base == 0x80000 && l?.span == 0x100000)

        let r = BootImage(keep([UInt8](repeating: 1, count: 64)), load: 0x9000_0000, entryOffset: 8)
        check(r?.kind == .raw && r?.entry == 0x9000_0008 && r?.relocatable == false)
        check(BootImage(keep([1, 2, 3, 4]), entryOffset: 4) == nil)

        var h = BootHandoff()
        h.flags = 1
        var out = [UInt8](repeating: 0xff, count: BootHandoff.size)
        check(withMutableBytes(&out) { h.write(into: $0) })
        check(String(decoding: out[0..<8], as: UTF8.self) == "SWBOOT01" && out[0xc8] == 1)
    }

    static func be(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - $0 * 8)) } }
    static func padded(_ b: [UInt8]) -> [UInt8] { b + [UInt8](repeating: 0, count: (4 - b.count % 4) % 4) }
    static func node(_ n: String, _ body: [UInt8]) -> [UInt8] { be(1) + padded(Array(n.utf8) + [0]) + body + be(2) }

    static func find(_ hay: [UInt8], _ needle: [UInt8]) -> Int {
        var n = 0
        for i in 0...(hay.count - needle.count) where Array(hay[i..<i + needle.count]) == needle { n += 1 }
        return n
    }

    static func tree() {
        let names = Array("#size-cells\0bootargs\0stdout-path\0reg\0".utf8)
        func prop(_ o: Int, _ v: [UInt8]) -> [UInt8] { be(3) + be(v.count) + be(o) + padded(v) }
        for existing in [true, false] {
            var body = prop(0, be(2)) + node("memory@80000000", prop(33, be(0) + be(0) + be(0) + be(0)))
            if existing { body += node("chosen", prop(12, Array("old\0".utf8)) + prop(21, Array("uart0\0".utf8))) }
            body += node("soc", node("memory", [])) + be(4)
            let st = node("", body) + be(9)
            let total = 56 + st.count + names.count
            let blob = [0xd00d_feed, total, 56, 56 + st.count, 40, 17, 16, 0, names.count, st.count].flatMap(be)
                + [UInt8](repeating: 0, count: 16) + st + names
            var f = BootTreeFixups()
            f.bootargs = keep("console=tty0")
            f.initrd = 0x1_0000_0000; f.initrdSize = 0x100
            let ranges: UnsafeMutableBufferPointer<MMIORange> = storage(1)
            ranges[0] = MMIORange(base: 0x8000_0000, length: 0x4000_0000)
            f.memory = UnsafeBufferPointer(ranges)
            var out = [UInt8](repeating: 0, count: f.capacity(for: keep(blob)))
            let n = withMutableBytes(&out) { f.apply(to: keep(blob), into: $0) }
            check(n != nil)
            let r = Array(out[0..<n!])
            check(Array(r[4..<8]) == be(n!))
            check(find(r, Array("console=tty0".utf8)) == 1 && find(r, Array("old\0".utf8)) == 0)
            check(find(r, Array("chosen".utf8)) == 1 && find(r, Array("memory@8".utf8)) == 0)
            check(find(r, be(1) + be(0x100)) == 1 && find(r, be(0x8000_0000) + be(0) + be(0x4000_0000)) == 1)
            check(find(r, Array("uart0".utf8)) == (existing ? 1 : 0))
            var small = [UInt8](repeating: 0, count: 80)
            check(withMutableBytes(&small) { f.apply(to: keep(blob), into: $0) } == nil)
            check(withMutableBytes(&out) { f.apply(to: keep(Array(blob[0..<60])), into: $0) } == nil)
        }
    }

    static func dhcp() {
        var q = [UInt8](repeating: 0, count: 240)
        q[0] = 1; q[1] = 1; q[2] = 6; q[4] = 0xab; q[33] = 5
        q.replaceSubrange(236..<240, with: [0x63, 0x82, 0x53, 0x63])
        var out = [UInt8](repeating: 0, count: 600)
        func ask(_ opts: [UInt8]) -> Int {
            withMutableBytes(&out) { LinkDHCP.reply(to: keep(q + opts), server: 0x0a35_3701, into: $0) }
        }
        check(ask([53, 1, 1, 255]) == 300 && out[0] == 2 && out[4] == 0xab && out[242] == 2)
        check(Array(out[16..<20]) == [10, 53, 55, 21])
        check(ask([53, 1, 3, 50, 4, 10, 53, 55, 21, 255]) == 300 && out[242] == 5)
        check(ask([53, 1, 3, 50, 4, 192, 168, 1, 9, 255]) == 300 && out[242] == 6)
        check(ask([53, 1, 3, 54, 4, 1, 2, 3, 4, 255]) == 0 && ask([53, 9, 1]) == 0 && ask([53, 1, 7]) == 0)
    }

    static func link() {
        let r = LinkRequest(keep("SWL1 12 put a/b c\r"))
        check(r?.framed == true && r?.length == 12 && r?.is("put") == true && str(r!.arguments) == "a/b c")
        let t = LinkRequest(keep("  help"))
        check(t?.framed == false && t?.isPublic == true)
        check(LinkRequest(keep("SWL1 4 help"))?.isPublic == false)
        check(LinkRequest(keep("get x"))?.isPublic == false)
        for bad in ["", "SWL1", "SWL1 x get", "SWL1 99999999999 get", "SWL1 0", "a\u{1b}b"] {
            check(LinkRequest(keep(bad)) == nil, bad)
        }
        check(render { $0.linkHeader(ok: false, length: 7) } == "ERR 7\n")

        var buf = [UInt8](repeating: 0, count: 4)
        withMutableBytes(&buf) { raw in
            var line = LinkLine(storage: raw)
            for b in "abx\u{8}c".utf8 { check(!line.push(b)) }
            check(line.push(10) && str(line.bytes) == "abc")
            _ = line.push(100); _ = line.push(101)
            check(line.overflow)
        }
        var scratch = [UInt8](repeating: 0, count: 128)
        let good = keep("ba4f290c4e996ff09f764b7a316e184a85e2ac6766183b66102d1dea7cd3c15d")
        withMutableBytes(&scratch) { raw in
            check(LinkAuth.verify(key: keep("0123456789abcdef"), challenge: keep("fedcba9876543210"), response: good, scratch: raw))
            check(!LinkAuth.verify(key: keep("0123456789abcdeX"), challenge: keep("fedcba9876543210"), response: good, scratch: raw))
            check(!LinkAuth.verify(key: keep(""), challenge: keep("fedcba9876543210"), response: good, scratch: raw))
        }
    }
}
