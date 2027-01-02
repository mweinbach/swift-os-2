import Foundation
import SwiftOSBootCore
import SwiftOSDriverCore
import SwiftOSFirmware

func keep(_ bytes: [UInt8]) -> UnsafeRawBufferPointer {
    let p = UnsafeMutableRawBufferPointer.allocate(byteCount: max(bytes.count, 1), alignment: 8)
    p.copyBytes(from: bytes)
    return UnsafeRawBufferPointer(start: p.baseAddress, count: bytes.count)
}
func keep(_ s: String) -> UnsafeRawBufferPointer { keep(Array(s.utf8)) }
func str(_ b: UnsafeRawBufferPointer) -> String { String(decoding: b, as: UTF8.self) }
func render(_ body: (inout TextWriter) -> Void) -> String {
    var buffer = [UInt8](repeating: 0, count: 8192)
    return buffer.withUnsafeMutableBytes { raw in
        var w = TextWriter(storage: raw)
        body(&w)
        return str(w.written)
    }
}
func le(_ b: inout [UInt8], _ o: Int, _ v: UInt64, _ n: Int = 8) {
    for i in 0..<n { b[o + i] = UInt8(truncatingIfNeeded: v >> UInt64(i * 8)) }
}
func hex(_ s: Substring) -> UInt64 { UInt64(s.hasPrefix("0x") ? s.dropFirst(2) : s, radix: 16)! }

struct Tree {
    var s: [UInt8] = []
    var names: [UInt8] = []
    static func be(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(24 - $0 * 8)) } }
    mutating func pad() { while s.count % 4 != 0 { s.append(0) } }
    mutating func begin(_ n: String) { s += Self.be(1) + Array(n.utf8) + [0]; pad() }
    mutating func end() { s += Self.be(2) }
    mutating func prop(_ n: String, _ v: [UInt8]) {
        s += Self.be(3) + Self.be(UInt32(v.count)) + Self.be(UInt32(names.count)) + v
        names += Array(n.utf8) + [0]
        pad()
    }
    func finish() -> [UInt8] {
        let st = s + Self.be(9)
        let total = 56 + st.count + names.count
        let h = [0xd00d_feed, total, 56, 56 + st.count, 40, 17, 16, 0, names.count, st.count].flatMap { Self.be(UInt32($0)) }
        return h + [UInt8](repeating: 0, count: 16) + st + names
    }
}

func fixture() -> (map: [UInt8], tree: [UInt8]) {
    let text = try! String(contentsOfFile: "Tests/Fixtures/yoga-slim-7x-gen11/platform.txt", encoding: .utf8)
    var map: [UInt8] = []
    var t = Tree()
    var open: [String] = []
    for line in text.split(separator: "\n") where !line.hasPrefix("#") {
        let f = line.split(separator: " ")
        if f[0] == "memmap" {
            var d = [UInt8](repeating: 0, count: 48)
            let r = f[2].split(separator: "+")
            le(&d, 0, UInt64(f[1])!, 4); le(&d, 8, hex(r[0])); le(&d, 24, hex(r[1]) >> 12); le(&d, 32, hex(f[3]))
            map += d
            continue
        }
        let path = String(f[1])
        while let last = open.last, !(last == "/" || path.hasPrefix(last + "/")) { t.end(); open.removeLast() }
        t.begin(path == "/" ? "" : String(path.split(separator: "/").last!))
        open.append(path)
        for item in f.dropFirst(2) {
            guard let eq = item.firstIndex(of: "=") else { t.prop(String(item), []); continue }
            let key = String(item[..<eq]), value = item[item.index(after: eq)...]
            let body = value.dropFirst(2)
            if value.hasPrefix("s:") {
                t.prop(key, body.split(separator: "|").flatMap { Array($0.replacingOccurrences(of: "~", with: " ").utf8) + [0] })
            } else {
                t.prop(key, body.split(separator: ",").flatMap { Tree.be(UInt32(hex($0))) })
            }
        }
    }
    for _ in open { t.end() }
    return (map, t.finish())
}

func handoff() -> BootHandoff {
    var h = BootHandoff()
    h.arena = 0x9a00_0000; h.arenaSize = 0x100_0000
    h.imageBase = h.arena; h.imageSize = 0x40_0000
    h.cmdline = h.arena + 0x40_1000; h.cmdlineSize = 20
    h.memoryMap = h.arena + 0x40_2000; h.memoryMapSize = 48 * 304; h.descriptorSize = 48
    h.deviceTree = h.arena + 0x44_2000
    h.exceptionLevel = 2; h.psci = 1
    h.gicDistributor = 0x1700_0000; h.gicRedistributor = 0x1708_0000
    h.framebuffer = 0xf9a2_0000; h.framebufferSize = 0x8c_a000
    h.width = 1920; h.height = 1200; h.stride = 1920; h.format = 1
    h.nextEntry = 0x9400_0000; h.nextTree = 0xd000_0000
    h.log = h.arena + 0x80_0084; h.logSize = 0x10000
    h.screen = h.arena + 0x81_0108; h.screenSize = 0x10_0000
    return h
}

func encode(_ h: BootHandoff) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: BootHandoff.size)
    withMutableBytes(&b) { check(h.write(into: $0)) }
    return b
}

func decode(_ change: (inout BootHandoff) -> Void) -> HandoffRecord? {
    var h = handoff()
    change(&h)
    return HandoffRecord(keep(encode(h)))
}

@main
struct BringUpTests {
    static func main() {
        record()
        plan()
        image()
        archive()
        laptop()
        mapping()
        screen()
        CoreTests.run()
        print("bring-up tests: \(checksRun) checks passed")
    }

    static func record() {
        check(BootHandoff.magic == HandoffRecord.magic && BootHandoff.size == HandoffRecord.size)
        let h = handoff()
        let r = decode { _ in }!
        check(r.arena == MMIORange(base: h.arena, length: h.arenaSize))
        check(r.image == MMIORange(base: h.imageBase, length: h.imageSize))
        check(r.memoryMap.base == h.memoryMap && r.descriptorSize == 48)
        check(r.commandLine == MMIORange(base: h.cmdline, length: 20) && r.deviceTree == h.deviceTree)
        check(r.exceptionLevel == 2 && r.psci == .smc && r.gicDistributor == h.gicDistributor)
        check(r.gicRedistributor == h.gicRedistributor && !r.mmuWasOn)
        check(r.nextEntry == h.nextEntry && r.nextTree == h.nextTree)
        check(r.log == MMIORange(base: h.log, length: h.logSize))
        check(r.screen == MMIORange(base: h.screen, length: h.screenSize))
        check(r.framebuffer?.width == 1920 && r.framebuffer?.format == .bgrx8888)

        check(decode { $0.arena += 4096 } == nil)
        check(decode { $0.arenaSize = 2 << 30 } == nil)
        check(decode { $0.memoryMap = 0x8000_0000 } == nil)
        check(decode { $0.descriptorSize = 8 } == nil)
        check(decode { $0.log = h.arena + h.arenaSize - 8 } == nil)
        check(decode { $0.deviceTree = 0x8000_0000 } == nil)
        check(decode { $0.exceptionLevel = 3 } == nil)
        check(decode { $0.psci = 7 } == nil)
        check(decode { $0.nextEntry = h.arena } == nil)
        check(decode { $0.nextTree = 0 } == nil)
        check(decode { $0.cmdlineSize = 1 << 20 } == nil)
        // A bad framebuffer only costs the screen.
        check(decode { $0.framebufferSize = 16 }.map { $0.framebuffer == nil } == true)
        check(decode { $0.framebuffer = h.arena }.map { $0.framebuffer == nil } == true)
        check(decode { $0.format = 2 }.map { $0.framebuffer == nil } == true)

        var old = encode(h)
        le(&old, 8, 0xd0)
        let base = HandoffRecord(keep(Array(old.prefix(0xd0))))
        check(base != nil && base?.arena.isValid == false && base?.nextEntry == 0)
        old[0] ^= 1
        check(HandoffRecord(keep(old)) == nil)
        check(HandoffRecord(keep(Array(encode(h).prefix(0x80)))) == nil)
    }

    static func plan() {
        func p(_ s: String, _ back: Bool = true) -> BringUpPlan { BringUpPlan(BootOptions(keep(s)), canReturn: back) }
        let d = p("")
        check(d.hold == 10 && d.exit == .link && !d.fault && !d.ignored && d.token.count == 0)
        check(p("", false).exit == .reset)
        let a = p("  id=abc hold=3 exit=off fault ")
        check(str(a.token) == "abc" && a.hold == 3 && a.exit == .off && a.fault && !a.ignored)
        check(p("hold=forever").hold == nil)
        check(p("hold=999999").hold == 86400)
        check(p("hold=x").ignored && p("hold=x").hold == 10)
        check(p("exit=link", false).ignored && p("exit=link", false).exit == .reset)
        check(p("exit=reset").exit == .reset && !p("exit=auto").ignored)
        check(!p("faulty holding=2").fault && p("faulty holding=2").hold == 10)
        check(p("hold=1 hold=2").hold == 2)
    }

    static func image() {
        var b = [UInt8](repeating: 0, count: 0x108)
        le(&b, 8, BootImage.swiftosMagic); le(&b, 0x10, 0x4007_f000); le(&b, 0x18, 0x20_0000)
        le(&b, 0x20, 0x100); le(&b, 0x28, 2)
        le(&b, 0x44, 0x4008_0000); le(&b, 0x80, 0x4008_1234)
        le(&b, 0x100, 0x44, 4); le(&b, 0x104, 0x80, 4)
        let i = BootImage(keep(b))!
        check(i.kind == .swiftos && i.relocatable && i.span == 0x20_0000 && i.entry == 0)
        var copied = 0
        i.forEachSegment { copied += $0.fileSize; check($0.memorySize == 0x20_0000) }
        check(copied == 0x100)
        var copy = Array(b.prefix(0x100))
        withMutableBytes(&copy) { i.relocate($0, to: 0x9_0000_0000) }
        check(Bytes.le64(keep(copy), 0x44) == 0x9_0000_1000 && Bytes.le64(keep(copy), 0x80) == 0x9_0000_2234)

        check(BootImage(keep(b), load: 0x9400_0000)?.relocatable == false)
        check(BootImage(keep(b), load: 0x9400_1000) == nil)
        for (o, v, n) in [(0x18, UInt64(0x1000), 8), (0x18, 1 << 30, 8), (0x28, 3, 8), (0x100, 0xfc, 4), (0x100, 8, 4), (0x20, 0x200, 8)] {
            var c = b
            le(&c, o, v, n)
            check(BootImage(keep(c)) == nil, "accepted \(v) at \(o)")
        }

        var linux = [UInt8](repeating: 0, count: 128)
        linux[0] = 0x4d; linux[1] = 0x5a
        le(&linux, 16, 4096); le(&linux, 0x38, 0x644d_5241, 4)
        check(BootImage.kind(of: keep(linux)) == .efi)
        check(BootImage(linux: keep(linux))?.span == 4096)
        check(BootImage(linux: keep(b)) == nil)

        let cfg = "image IMAGE.BIN " + String(repeating: "0", count: 64) + "\n"
        check(BootSlotConfig(keep(cfg + "return link\n"))?.returnToLink == true)
        check(BootSlotConfig(keep(cfg + "return reset\n"))?.returnToLink == false)
        check(BootSlotConfig(keep(cfg + "return maybe\n")) == nil)
    }

    static func archive() {
        var b = [UInt8](repeating: 0, count: BootReturnArchive.size)
        withMutableBytes(&b) { check(BootReturnArchive.write(into: $0)) }
        check(b.count % 512 == 0 && BootReturnArchive.start(after: 5) == 8)
        var o = 0
        var seen: [(String, Int, Int)] = []
        while true {
            func field(_ i: Int) -> Int { Int(String(decoding: b[(o + 6 + i * 8)..<(o + 14 + i * 8)], as: UTF8.self), radix: 16)! }
            check(String(decoding: b[o..<o + 6], as: UTF8.self) == "070701")
            let size = field(6), n = field(11)
            let name = String(decoding: b[(o + 110)..<(o + 109 + n)], as: UTF8.self)
            let data = (o + 110 + n + 3) & ~3
            if name == "TRAILER!!!" { break }
            check(field(1) == 0o100644)
            seen.append((name, data, size))
            o = (data + size + 3) & ~3
        }
        check(seen.count == 2)
        check(seen[0] == ("swiftos-kernel.log", BootReturnArchive.logOffset, 65536))
        check(seen[1] == ("swiftos-screen.pgm", BootReturnArchive.screenOffset, 1 << 20))
        // Tests/Smoke/return_kernel.S relies on these offsets.
        check(seen[0].1 == 132 && seen[1].1 == 132 + 65536 + 132)
    }

    static func laptop() {
        let f = fixture()
        let map = EFIMemoryMap(bytes: keep(f.map), descriptorSize: 48)!
        check(map.count == 304)
        check(map.findPlacement(length: 64 << 20, alignment: 2 << 20) == 0x9400_0000)

        func inspect(_ blob: [UInt8]) -> BringUpPlatform {
            let tree = DeviceTreeInventory(keep(blob))!
            var r = decode { _ in }!
            r.psci = .none; r.gicDistributor = 0; r.gicRedistributor = 0
            let p = BringUpPlatform(record: r, memoryMap: map, tree: tree, treeGiven: true)
            check(p.tree == .valid && p.board == .lenovoYogaSlim7xGen11 && p.family == .snapdragonX2Glymur)
            check(str(p.model) == "Lenovo Yoga Slim 7x Gen 11")
            check(p.cpus == 18 && p.noMapRegions == 22 && !p.arenaOverlapsNoMap)
            check(p.psci == .smc && p.gicDistributor == 0x1700_0000)
            check(p.gicRedistributor == MMIORange(base: 0x1708_0000, length: 0x48_0000))
            check(!p.serial.isValid)
            // Firmware keeps usable RAM clear of every no-map region.
            tree.forEachNode { n in
                guard n.isReservedMemory && n.noMap else { return }
                for i in 0..<map.count {
                    let m = map.region(at: i)!
                    check(!(m.kind == .usable && m.range.overlaps(n.registers)), str(n.name))
                }
            }
            r.arena = MMIORange(base: 0x8a00_0000, length: 0x20_0000)
            check(BringUpPlatform(record: r, memoryMap: map, tree: tree, treeGiven: true).arenaOverlapsNoMap)
            return p
        }
        let p = inspect(f.tree)
        let text = render { p.write(to: &$0) }
        check(text.contains("SWIFTOS:MEMORY regions=304 usable=32363MiB reserved=288MiB runtime=26MiB"), text)
        check(text.contains("SWIFTOS:GIC d=0x17000000 r=0x17080000+0x480000 psci=smc\n"), text)
        check(text.contains("SWIFTOS:BOARD=lenovo-yoga-slim-7x-gen11 soc=snapdragon-x2-glymur\n"), text)

        // The whole tree, when the live system has been downloaded here.
        if let full = FileManager.default.contents(atPath: ".build/live/cache/kernel-3/dtb/glymur-lenovo-yoga-slim7x.dtb") {
            let q = inspect([UInt8](full))
            check(q.noMapBytes == p.noMapBytes && q.devices > 200)
        }

        let r = decode { _ in }!
        let bare = BringUpPlatform(record: r, memoryMap: nil, tree: nil, treeGiven: false)
        check(bare.tree == .absent && bare.psci == .smc && bare.gicDistributor == 0x1700_0000)
        check(render { bare.write(to: &$0) }.contains("r=0x17080000 psci=smc"))
        check(BringUpPlatform(record: r, memoryMap: nil, tree: nil, treeGiven: true).tree == .malformed)

        var t = Tree()
        t.begin(""); t.prop("#address-cells", Tree.be(2)); t.prop("#size-cells", Tree.be(2))
        t.begin("pl011@9000000"); t.prop("compatible", Array("arm,pl011\0arm,primecell\0".utf8))
        t.prop("reg", [0, 0x900_0000, 0, 0x1000].flatMap(Tree.be)); t.end()
        t.begin("psci"); t.prop("compatible", Array("arm,psci-0.2\0".utf8)); t.prop("method", Array("hvc\0".utf8)); t.end()
        t.end()
        let v = BringUpPlatform(record: r, memoryMap: nil, tree: DeviceTreeInventory(keep(t.finish())), treeGiven: true)
        check(v.serial == MMIORange(base: 0x900_0000, length: 0x1000) && v.psci == .hvc)
    }

    static func mapping() {
        let raw = UnsafeMutableRawPointer.allocate(byteCount: 4096 * 16, alignment: 4096)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: 4096 * 16)
        let root = raw.bindMemory(to: UInt64.self, capacity: 512 * 16)
        var m = BringUpMap(root: root, level2: root + 512, level2Count: 3, level3: root + 512 * 4, level3Count: 4)

        let fb = MMIORange(base: 0xf9a2_0000, length: 0x8c_a000)
        check(m.map(fb, .uncached))
        check(m.used2 == 1 && m.used3 == 2)
        check(m.entry(for: fb.base - 1) == nil && m.entry(for: fb.base + fb.length) == nil)
        check(m.entry(for: fb.base) == (fb.base | BringUpMap.Kind.uncached.bits | 3))
        check(m.entry(for: 0xf9c0_1000) == (0xf9c0_0000 | BringUpMap.Kind.uncached.bits | 1))
        check(m.entry(for: fb.base + fb.length - 4)! & BringUpMap.addressMask == fb.base + fb.length - 4096)

        check(!m.map(MMIORange(base: 0xf9c0_0000, length: 4096), .device))
        check(!m.map(fb, .device))
        // Neighbors share a table.
        check(m.map(MMIORange(base: 0xf9a0_0000, length: 0x30), .device) && m.used3 == 2)
        check(m.entry(for: 0xf9a0_0000)! & 0x1c == 0)
        // Across a 1 GiB boundary.
        check(m.map(MMIORange(base: 0x3ff0_0000, length: 0x40_0000), .uncached) && m.used2 == 3 && m.used3 == 4)
        check(m.entry(for: 0x402f_f000) != nil)
        check(!m.map(MMIORange(base: 0x1_0000_0000, length: 0x20_0000), .device))
        check(m.entry(for: 0x1_0000_0000) == nil)
        check(!m.map(MMIORange(base: 1 << 39, length: 4096), .device))
        check(!m.map(MMIORange(), .device))
    }

    static func screen() {
        let fb = BootFramebuffer(base: 0xf9a2_0000, size: 0x8c_a000, width: 1920, height: 1200, strideInPixels: 1920, pixelFormat: 1)!
        let px = UnsafeMutablePointer<UInt32>.allocate(capacity: 1920 * 1200)
        var s = BringUpScreen(fb, pixels: px)!
        s.clear()
        check(s.scale == 3 && s.columns >= 100 && s.rows >= 30)
        check(px[0] == s.background)
        s.write(keep("SWIFTOS:BOOT\nA=1+(2)\n"))
        check(s.row == 2 && s.column == 0)
        check((0..<(s.cellHeight * 1920)).contains { px[s.top * 1920 + $0] == s.ink })
        for c in Array("=+(),:;/%#[]<>_".utf8) { check(BringUpScreen.glyph(c) != BitmapFont.glyph(for: 1)) }

        var out = [UInt8](repeating: 0, count: 1 << 20)
        let n = withMutableBytes(&out) { s.snapshot(into: $0) }
        let head = Array("P5\n640 400\n255\n".utf8)
        check(Array(out.prefix(head.count)) == head && n == head.count + 640 * 400)
        check(out[head.count..<n].contains { $0 > 200 })
        var small = [UInt8](repeating: 0, count: 50000)
        check(withMutableBytes(&small) { s.snapshot(into: $0) } <= 50000)

        for _ in 0..<s.rows { s.write(keep("line\n")) }
        check(s.row == 2)
        s.write(keep(String(repeating: "x", count: s.columns + 1)))
        check(s.row == 3 && s.column == 1)

        let rgb = BootFramebuffer(base: 0x1000, size: 800 * 600 * 4, width: 800, height: 600, strideInPixels: 800, pixelFormat: 0)!
        check(BringUpScreen(rgb, pixels: px)!.color(0x112233) == 0x332211)
        let tiny = BootFramebuffer(base: 0x1000, size: 64 * 64 * 4, width: 64, height: 64, strideInPixels: 64, pixelFormat: 1)!
        check(BringUpScreen(tiny, pixels: px) == nil)
    }
}
