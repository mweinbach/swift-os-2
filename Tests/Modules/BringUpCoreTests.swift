import Foundation
import SwiftOSDriverCore
import SwiftOSFirmware

func cells(_ v: UInt32...) -> [UInt8] { v.flatMap(Tree.be) }
func cstr(_ s: String) -> [UInt8] { Array(s.utf8) + [0] }

/// Register file with set/clear pairs for enable and pending bits.
final class FakeBank {
    var words: [UInt64: UInt32] = [:]
    var pairs: [(set: UInt64, clear: UInt64, size: UInt64)] = []
    var writes = 0

    func read(_ o: UInt64) -> UInt32 {
        for p in pairs where o >= p.clear && o < p.clear + p.size { return words[o - p.clear + p.set] ?? 0 }
        return words[o] ?? 0
    }
    func write(_ v: UInt32, _ o: UInt64) {
        writes += 1
        for p in pairs {
            if o >= p.set && o < p.set + p.size { words[o] = (words[o] ?? 0) | v; return }
            if o >= p.clear && o < p.clear + p.size {
                let s = o - p.clear + p.set
                words[s] = (words[s] ?? 0) & ~v
                return
            }
        }
        words[o] = v
    }
}

struct FakeRegisters: RegisterAccess {
    let bank: FakeBank
    var apertureByteCount: UInt64
    func read32(_ o: UInt64) -> UInt32 { check(o < apertureByteCount && o % 4 == 0); return bank.read(o) }
    func write32(_ v: UInt32, _ o: UInt64) { check(o < apertureByteCount && o % 4 == 0); bank.write(v, o) }
    func barrier() {}
    func relax() {}
}

func descriptors(_ list: [(UInt32, UInt64, UInt64)]) -> EFIMemoryMap {
    var b: [UInt8] = []
    for (t, base, len) in list {
        var d = [UInt8](repeating: 0, count: 48)
        le(&d, 0, UInt64(t), 4); le(&d, 8, base); le(&d, 24, len >> 12); le(&d, 32, 0xf)
        b += d
    }
    return EFIMemoryMap(bytes: keep(b), descriptorSize: 48)!
}

func tables(_ n: Int) -> UnsafeMutablePointer<UInt64> {
    let raw = UnsafeMutableRawPointer.allocate(byteCount: 4096 * n, alignment: 4096)
    raw.initializeMemory(as: UInt8.self, repeating: 0, count: 4096 * n)
    return raw.bindMemory(to: UInt64.self, capacity: 512 * n)
}

enum CoreTests {
    static func run() {
        plan(); topology(); fallbackTopology(); memory(); laptopMemory(); mapping(); watchdog(); gic(); redistributor(); user()
    }

    static func plan() {
        func p(_ s: String) -> BringUpPlan { BringUpPlan(BootOptions(keep(s)), canReturn: true) }
        let d = p("")
        check(d.stage == .user && d.watchdog == 10 && d.hang == .none && !d.virtualTimer && d.cpuLimit == 0)
        let a = p("stage=irq watchdog=3 hang=bark timer=virt cpus=4")
        check(a.stage == .interrupts && a.watchdog == 3 && a.hang == .bark && a.virtualTimer && a.cpuLimit == 4 && !a.ignored)
        check(a.runs(.memory) && a.runs(.interrupts) && !a.runs(.smp))
        check(p("watchdog=off").watchdog == 0 && p("watchdog=500").watchdog == 30 && p("hang=bite").hang == .bite)
        check(p("stage=early").stage == .early && p("stage=smp").stage == .smp && p("stage=memory").stage == .memory)
        check(d.probe == .query && !d.listDevices)
        let e = p("stage=devices devices probe=read")
        check(e.stage == .devices && e.listDevices && e.probe == .read && !e.runs(.user) && !e.ignored)
        check(p("probe=none").probe == .none && p("probe=bridge").probe == .bridge)
        let s = p("start=input,usb stay=20")
        check(s.starts("input") && s.starts("usb") && !s.starts("us") && !s.starts("pcie") && s.stay == 20 && !s.ignored)
        check(p("start=all").starts("pcie") && !p("start=all").names("pcie") && !d.starts("input"))
        check(p("epoch=1798850000").epoch == 1_798_850_000 && d.epoch == 0)
        for bad in ["start", "stay=x", "epoch=x", "epoch", "probe=x", "stage=x", "watchdog=0", "hang", "timer=x", "cpus=0"] { check(p(bad).ignored, bad) }
    }

    static func topology() {
        let f = fixture()
        var blobs = [f.tree]
        if let full = FileManager.default.contents(atPath: ".build/live/cache/kernel-3/dtb/glymur-lenovo-yoga-slim7x.dtb") {
            blobs.append([UInt8](full))
        }
        for blob in blobs {
            let cpus = storage(32) as UnsafeMutableBufferPointer<CoreCPU>
            let p = CorePlatform(tree: DeviceTreeInventory(keep(blob)), boot: 0x8000_0000, cpus: cpus)
            check(p.cpuCount == 18 && p.clusters == 3 && p.droppedCPUs == 0)
            for i in 0..<18 {
                let c = cpus[i]
                check(c.affinity == UInt64(i / 6) << 16 | UInt64(i % 6) << 8)
                check(c.cluster == UInt32(i / 6) && c.startsWithPSCI)
                check(c.capacity == (i < 6 ? 764 : 1024))
            }
            check(p.distributor == MMIORange(base: 0x1700_0000, length: 0x10000))
            check(p.redistributors == MMIORange(base: 0x1708_0000, length: 0x48_0000))
            check(p.physicalTimer.number == 30 && p.virtualTimer.number == 27)
            check(p.watchdog == MMIORange(base: 0x1760_0000, length: 0x1000) && p.watchdogHertz == 32000)
            check(p.watchdogInterrupt.number == 32 && p.watchdogInterrupt.trigger == .edgeRising)
            check(p.extendedSPI >= 4096 && p.extendedSPICount > 0)
        }
        let few = storage(4) as UnsafeMutableBufferPointer<CoreCPU>
        let p = CorePlatform(tree: DeviceTreeInventory(keep(f.tree)), boot: 0x10100, cpus: few)
        check(p.cpuCount == 4 && p.droppedCPUs == 14 && few[0].affinity == 0x10100 && few[0].cluster == 1)
        check(few[1].affinity == 0)
        check(CoreCPU.packed(0x1_0002_0300) == 0x0102_0300)
    }

    static func fallbackTopology() {
        let cpus = storage(8) as UnsafeMutableBufferPointer<CoreCPU>
        let none = CorePlatform(tree: nil, boot: 0x100, cpus: cpus)
        check(none.cpuCount == 1 && cpus[0].affinity == 0x100 && cpus[0].capacity == 1024 && !none.distributor.isValid)

        var t = Tree()
        t.begin(""); t.prop("#address-cells", cells(2)); t.prop("#size-cells", cells(2)); t.prop("interrupt-parent", cells(1))
        t.begin("cpus"); t.prop("#address-cells", cells(1)); t.prop("#size-cells", cells(0))
        for a: UInt32 in [0, 1, 0x100, 0x101] {
            t.begin("cpu@\(a)"); t.prop("device_type", cstr("cpu")); t.prop("reg", cells(a))
            t.prop("enable-method", cstr(a == 0x101 ? "spin-table" : "psci")); t.end()
        }
        t.begin("cpu@off"); t.prop("device_type", cstr("cpu")); t.prop("reg", cells(9)); t.prop("status", cstr("disabled")); t.end()
        t.end()
        t.begin("intc"); t.prop("compatible", cstr("arm,gic-v3")); t.prop("#interrupt-cells", cells(3)); t.prop("phandle", cells(1))
        t.prop("reg", cells(0, 0x800_0000, 0, 0x10000, 0, 0x80a_0000, 0, 0x10_0000)); t.prop("redistributor-stride", cells(0, 0x40000)); t.end()
        t.begin("timer"); t.prop("compatible", cstr("arm,armv8-timer"))
        t.prop("interrupts-extended", cells(1, 1, 13, 4, 1, 1, 14, 4, 1, 1, 11, 4)); t.end()
        t.end()
        let p = CorePlatform(tree: DeviceTreeInventory(keep(t.finish())), boot: 0, cpus: cpus)
        check(p.cpuCount == 4 && p.clusters == 2 && cpus[2].cluster == 1 && cpus[1].cluster == 0)
        check(cpus[1].startsWithPSCI && !cpus[3].startsWithPSCI && cpus[3].capacity == 1024)
        check(p.redistributorStride == 0x40000 && p.physicalTimer.number == 30 && p.virtualTimer.number == 27)
        check(!p.watchdog.isValid)
    }

    static func memory() {
        var m = BringUpMemory(storage: storage(8))
        func r(_ a: UInt64, _ n: UInt64) -> MMIORange { MMIORange(base: a * 4096, length: n * 4096) }
        m.add(r(10, 10)); m.add(r(30, 10)); m.add(r(20, 10))
        check(m.count == 1 && m.runs[0] == r(10, 30))
        m.add(MMIORange(base: 100 * 4096 + 1, length: 3 * 4096))
        check(m.runs[1] == r(101, 2))
        m.exclude(MMIORange(base: 15 * 4096 + 100, length: 10))
        check(m.count == 3 && m.runs[0] == r(10, 5) && m.runs[1] == r(16, 24))
        m.exclude(r(5, 6)); m.exclude(r(39, 5)); m.exclude(r(100, 10))
        check(m.count == 2 && m.runs[0] == r(11, 4) && m.runs[1] == r(16, 23))
        check(m.allocate(4096) == r(11, 1))
        check(m.allocate(4097, alignment: 8 * 4096) == r(16, 2))
        check(m.allocate(4096, alignment: 32 * 4096) == r(32, 1))
        check(m.count == 3 && m.contains(r(18, 14)) && !m.contains(r(32, 1)))
        check(m.allocate(1 << 30) == nil && m.allocate(0) == nil && m.allocate(4096, alignment: 3 * 4096) == nil)
        check(!m.release(r(12, 1)) && !m.release(MMIORange(base: 1, length: 4096)))
        check(m.release(r(11, 1)) && m.release(r(16, 2)) && m.release(r(32, 1)))
        check(m.count == 2 && m.free == 27 * 4096 && m.largest == r(16, 23))

        check(m.takeDetached(4096) == nil)
        m.detach(4 * 4096); m.detach(4096)
        check(m.detached == r(11, 4) && m.count == 1 && m.largest == r(16, 23))
        check(m.takeDetached(100) == r(11, 1) && m.takeDetached(4 * 4096) == nil && m.takeDetached(0) == nil)
        check(m.takeDetached(3 * 4096) == r(12, 3) && m.takeDetached(4096) == nil)

        var small = BringUpMemory(storage: storage(1))
        small.add(r(1, 10))
        check(!small.add(r(50, 1)) && small.dropped == 4096)
        check(small.allocate(4096, alignment: 4 * 4096) == nil)
        small.exclude(r(5, 1))
        check(small.runs[0] == r(1, 4) && small.dropped == 6 * 4096)

        // Reserved memory with three ranges, and a header reservation.
        var t = Tree()
        t.begin(""); t.prop("#address-cells", cells(1)); t.prop("#size-cells", cells(1))
        t.begin("reserved-memory"); t.prop("#address-cells", cells(1)); t.prop("#size-cells", cells(1)); t.prop("ranges", [])
        t.begin("a"); t.prop("reg", cells(0x100_0000, 0x1000, 0x110_0000, 0x1000, 0x120_0000, 0x1000)); t.prop("no-map", []); t.end()
        t.end(); t.end()
        var blob = t.finish()
        let at = blob.count
        blob += cells(0, 0x130_0000, 0, 0x2000, 0, 0, 0, 0)
        blob.replaceSubrange(4..<8, with: cells(UInt32(blob.count)))
        blob.replaceSubrange(16..<20, with: cells(UInt32(at)))
        let map = descriptors([(7, 0, 0x400_0000), (7, 0x400_0000, 0x100_0000), (4, 0x500_0000, 0x1000),
                               (2, 0x600_0000, 0x1000), (0, 0x200_0000, 0x1000), (7, 1 << 39, 0x1000)])
        var rec = HandoffRecord()
        rec.arena = MMIORange(base: 0x300_0000, length: 0x20_0000)
        rec.nextEntry = 0x400_0000; rec.nextTree = 0x480_0000
        var a = BringUpMemory(storage: storage(32))
        a.adopt(map, record: rec, tree: DeviceTreeInventory(keep(blob)))
        for gone: UInt64 in [0, 0x100_0000, 0x110_0000, 0x120_0000, 0x130_1000, 0x200_0000, 0x310_0000, 0x400_0000, 0x480_0000, 0x500_0000] {
            check(!a.contains(MMIORange(base: gone, length: 4096)), String(gone, radix: 16))
        }
        check(a.contains(MMIORange(base: 0x1000, length: 4096)) && a.contains(MMIORange(base: 0x4ff_f000, length: 4096)))
        check(a.total == 0x500_0000 - 0x20_0000 - 9 * 4096)
    }

    static func laptopMemory() {
        let f = fixture()
        let map = EFIMemoryMap(bytes: keep(f.map), descriptorSize: 48)!
        let tree = DeviceTreeInventory(keep(f.tree))!
        let rec = decode { _ in }!
        var m = BringUpMemory(storage: storage(4096))
        m.adopt(map, record: rec, tree: tree)
        check(m.total > 30 << 30 && m.count < 400 && m.dropped == 0)
        let runs = Array(m.runs.prefix(m.count))
        for (i, r) in runs.enumerated() {
            if i > 0 { check(runs[i - 1].base + runs[i - 1].length < r.base) }
            check(!r.overlaps(rec.arena) && !r.overlaps(rec.framebuffer!.range))
            for k in 0..<map.count {
                let e = map.region(at: k)!
                check(e.rawType == 7 || !e.range.overlaps(r))
            }
        }
        tree.forEachNode { n in
            if n.isReservedMemory { check(!runs.contains { $0.overlaps(n.registers) }) }
        }

        // The whole of RAM fits in the tables the kernel sets aside.
        let pool = tables(1 + 32 + 96 + 128)
        var space = BringUpMap(root: pool, level2: pool + 512, level2Count: 32, level3: pool + 512 * 33, level3Count: 96)
        space.extend(with: pool + 512 * 129, count: 128)
        check(space.map(rec.arena, .uncached) && space.map(rec.framebuffer!.range, .uncached))
        for r in runs { check(space.map(r, .memory)) }
        for r in runs { check(space.entry(for: r.base) != nil && space.entry(for: r.base + r.length - 1) != nil) }
        tree.forEachNode { n in
            if n.isReservedMemory && n.noMap && !n.registers.overlaps(rec.framebuffer!.range) {
                check(space.entry(for: n.registers.base) == nil, str(n.name))
            }
        }
        check(space.entry(for: 0xc_0000_0000) == (0xc_0000_0000 | BringUpMap.Kind.memory.bits | 1))
        check(!space.map(MMIORange(base: 0xc_0000_0000, length: 4096), .device))
    }

    static func mapping() {
        let pool = tables(16)
        var m = BringUpMap(root: pool, level2: pool + 512, level2Count: 1, level3: pool + 1024, level3Count: 1)
        m.extend(with: pool + 1536, count: 13)
        check(m.map(MMIORange(base: 0x8000_0000, length: 0x80_0000), .memory))
        check(m.map(MMIORange(base: 0x1_0000_0000, length: 4096), .device) && m.usedSpare == 1)
        check(m.map(MMIORange(base: 0x1_4000_0000, length: 4096), .device) && m.usedSpare == 3)

        var u = m.fork()!
        let code = MMIORange(base: 0x801f_f000, length: 0x2000)
        check(u.protect(code, .userCode))
        check(u.protect(MMIORange(base: 0x8040_0000, length: 4096), nil))
        check(u.protect(MMIORange(base: 0x8040_1000, length: 0xf000), .userStack))
        check(u.entry(for: 0x8020_0000) == (0x8020_0000 | BringUpMap.Kind.userCode.bits | 3))
        check(u.entry(for: 0x8040_0000) == nil)
        check(u.entry(for: 0x8040_1000)! & 0xc0 == 0x40)
        check(u.entry(for: 0x8000_0000) == (0x8000_0000 | BringUpMap.Kind.memory.bits | 3))
        check(u.entry(for: 0x8060_0000) == m.entry(for: 0x8060_0000))
        // The live tables are untouched.
        check(m.entry(for: 0x8020_0000) == (0x8020_0000 | BringUpMap.Kind.memory.bits | 1))
        check(m.entry(for: 0x8040_0000) != nil)
        check(!u.protect(MMIORange(base: 0x9000_0000, length: 4096), .userData))
        // EL0 never gets write and execute together, and EL1 never runs EL0 pages.
        for k in [BringUpMap.Kind.userCode, .userData, .userStack] {
            check(k.bits & (1 << 53) != 0)
            check(k.bits & 0x80 != 0 || k.bits & (1 << 54) != 0)
        }
        check(BringUpMap.Kind.memory.bits & 0xc0 == 0)

        let q = tables(8)
        var n = BringUpMap(root: q, level2: q + 512, level2Count: 2, level3: q + 1536, level3Count: 5)
        let image = MMIORange(base: 0x89e0_0000, length: 0x48_0000), next = MMIORange(base: 0x8a28_0000, length: 0x1000)
        check(n.map(image, .uncached) && n.map(next, .uncached))
        check(!n.unmap(MMIORange(base: 0x89e0_0000, length: 0x20_1000)) && n.entry(for: 0x89e0_0000) != nil)
        check(n.unmap(image) && n.entry(for: 0x89e0_0000) == nil && n.entry(for: 0x8a27_f000) == nil)
        check(n.entry(for: 0x8a28_0000) != nil && n.unmap(image))
        check(n.map(image, .uncached) && n.entry(for: 0x8a27_f000) != nil)

        check(n.mapMissing(MMIORange(base: 0xffe0_1000, length: 0x2000), .uncached) == true)
        check(n.mapMissing(MMIORange(base: 0xffe0_1800, length: 0x100), .uncached) == false)
        check(n.mapMissing(MMIORange(base: 0xffe0_2000, length: 0x2000), .device) == true)
        check(n.entry(for: 0xffe0_2000).map { $0 & 0x1c } == 8 && n.entry(for: 0xffe0_3000).map { $0 & 0x1c } == 0)
        check(n.entry(for: 0xffe0_0000) == nil && n.entry(for: 0xffe0_4000) == nil)
        check(n.mapMissing(MMIORange(), .uncached) == nil)
    }

    static func watchdog() {
        let b = FakeBank()
        b.words = [0x10: 0x2ffff, 0x14: 0x77fff, 0xc: 500 << 1]
        let r = FakeRegisters(bank: b, apertureByteCount: 0x1000)
        check(BringUpWatchdog(registers: r, hertz: 0) == nil)
        var w = BringUpWatchdog(registers: r, hertz: 32000)!
        check(w.maximumTimeoutSeconds == 32 && !w.wasEnabled() && w.counter() == 500)
        check(w.service() == .notReady)
        check(w.arm(bark: 10, bite: 40) == .invalidArgument && w.arm(bark: 5, bite: 4) == .invalidArgument)
        check(b.writes == 0)
        check(w.arm(bark: 10, bite: 20) == .success)
        check(b.read(0x8) == 1 && b.read(0x10) == 320000 && b.read(0x14) == 640000)
        b.words[4] = 0
        check(w.service() == .success && b.read(4) == 1)
        check(w.stop() == .success && b.read(8) == 0 && b.read(0x10) == 0x2ffff && b.read(0x14) == 0x77fff)
        check(w.start(timeoutSeconds: 3) == .success && b.read(0x14) == 96000)
    }

    static func gic() {
        let l = GICSharedLine(40)!
        check(l.enable == 0x104 && l.bit == 0x100 && l.priority == 0x428 && l.config == 0xc08 && l.edge == 2 << 16 && l.route == 0x6140)
        let e = GICSharedLine(4096 + 92)!
        check(e.group == 0x1008 && e.enable == 0x1208 && e.disable == 0x1408 && e.pend == 0x1608 && e.unpend == 0x1808)
        check(e.deactivate == 0x1c08 && e.bit == 1 << 28 && e.priority == 0x205c && e.config == 0x3014)
        check(e.edge == 2 << 24 && e.route == 0x8000 + 92 * 8)
        check(GICSharedLine(31) == nil && GICSharedLine(1020) == nil && GICSharedLine(5120) == nil)

        let b = FakeBank()
        b.pairs = [(0x100, 0x180, 0x80), (0x200, 0x280, 0x80), (0x300, 0x380, 0x80),
                   (0x1200, 0x1400, 0x80), (0x1600, 0x1800, 0x80), (0x1a00, 0x1c00, 0x80)]
        // Values read from the laptop's distributor.
        b.words = [0: 0x10, 4: 0xf87f_051e, 8: 0x0402_143b, 0xffe8: 0x4b, 0x104: 0x6, 0x1204: 1, 0x205c: 0x1122_3344, 0x82e0: 0x500]
        let before = b.words
        let r = FakeRegisters(bank: b, apertureByteCount: 0x10000)
        typealias G = BringUpGIC<FakeRegisters>
        var g = G(distributor: r, saved: .allocate(capacity: G.savedWords), borrowed: .allocate(capacity: G.borrowLimit))!
        check(g.sharedCount == 992 && g.extendedCount == 1024 && !g.securityDisabled)
        check(g.supports(991) && !g.supports(992) && g.supports(5119) && !g.supports(5120) && !g.supports(30))
        check(!g.borrow(40, edge: false, affinity: 0))
        check(g.takeOver() && g.maskedCount == 3)
        check(b.read(0) == 0x12 && b.read(0x104) == 0 && b.read(0x1204) == 0)
        check(g.borrow(4188, edge: true, affinity: 0x2_0001_0200))
        check(b.read(0x1208) == 1 << 28 && b.read(0x1008) == 1 << 28 && b.read(0x205c) == 0x1122_33a0)
        check(b.read(0x3014) == 2 << 24 && b.read(0x82e0) == 0x1_0200 && b.read(0x82e4) == 2)
        check(g.borrow(4189, edge: false, affinity: 0))
        g.raise(4188)
        check(b.read(0x1608) == 1 << 28)
        g.giveBack(4188)
        check(b.read(0x1208) == 1 << 29 && b.read(0x1008) == 1 << 29 && b.read(0x205c) == 0x1122_a044)
        check(g.restore())
        for (k, v) in b.words { check(v == (before[k] ?? 0), String(k, radix: 16)) }
        check(G.isSpurious(1023) && !G.isSpurious(4096) && G.isValid(4096) && !G.isValid(1021))

        b.words[0xffe8] = 0x2b
        check(G(distributor: r, saved: .allocate(capacity: 64), borrowed: .allocate(capacity: 8)) == nil)
    }

    static func redistributor() {
        let b = FakeBank()
        for i: UInt64 in 0..<3 {
            let o = i * 0x40000
            b.words[o + 8] = 0x0d00_00e7 & ~0x10 | (i == 2 ? 0x10 : 0)
            b.words[o + 0xc] = UInt32(i) << 8
            b.words[o + 0x14] = 2
            b.words[o + 0x10100] = 0xffff
            b.pairs += [(o + 0x10100, o + 0x10180, 4), (o + 0x10200, o + 0x10280, 4), (o + 0x10300, o + 0x10380, 4)]
        }
        var r = BringUpRedistributor(FakeRegisters(bank: b, apertureByteCount: 0xc0000))
        check(!r.find(0x300, stride: 0))
        check(r.find(0x100, stride: 0) && r.base == 0x40000)
        check(r.takeOver() && b.read(0x40014) == 0 && b.read(0x50100) == 0)
        check(r.enable(30) && r.enable(1) && !r.enable(32))
        check(b.read(0x50100) == 0x4000_0002 && b.read(0x50080) == 0x4000_0002 && b.read(0x5041c) == 0xa0_0000)
        r.disable(1)
        check(b.read(0x50100) == 0x4000_0000)
        r.restore()
        check(b.read(0x50100) == 0xffff && b.read(0x50080) == 0 && b.read(0x40014) == 2)
        check(gicSignal(1, to: 0x2_0500) == 0x2_0105_0001)
        check(gicSignal(3, to: 0x1_0000_0012) == 0x1_1000_0300_0004)
    }

    static func user() {
        var sum: UInt64 = 1 ^ 0x5357_4946_544f_5300
        var n: UInt64 = 0
        func next() -> UInt64 {
            for _ in 0..<262144 { n += 1; sum = (sum &* 6_364_136_223_846_793_005) &+ n &+ 1_442_695_040_888_963_407 }
            return sum
        }
        var u = BringUpUserThread(id: 1)
        check(u.call(2, 0, 0, 0) == 0)
        for i in 1...3 { check(u.call(1, 1, UInt64(i), next()) == 0) }
        check(!u.finished)
        u.ticks = 5
        check(u.passed)
        var bad = BringUpUserThread(id: 1)
        check(bad.call(1, 1, 1, 0) == .max && bad.finished && !bad.passed)
        var other = BringUpUserThread(id: 1)
        check(other.call(32, 0, 0, 0) == .max && other.rejected)
    }
}
