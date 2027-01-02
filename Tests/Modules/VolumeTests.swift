import SwiftOSDriverCore

typealias Disk = VolumeRAMDisk
typealias FAT = VolumeFAT<Disk>

/// Records and limits traffic to a RAM disk.
final class Probe: StorageDriver {
    let ram: Disk
    var geometry: StorageGeometry { ram.geometry }
    var reads = 0, writes = 0, flushes = 0, largest = 0
    var written: [Range<UInt64>] = []
    var record = false
    var failAfter = Int.max
    var log: [(UInt64, [UInt8])]? = nil
    init(_ r: Disk) { ram = r }
    func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        reads += 1; largest = max(largest, out.count)
        return ram.read(lba, into: out)
    }
    func write(_ lba: UInt64, from d: UnsafeRawBufferPointer) -> DriverStatus {
        if writes >= failAfter { return .fault }
        writes += 1; largest = max(largest, d.count)
        if record { written.append(lba..<(lba + UInt64(d.count / 512))) }
        log?.append((lba, Array(d)))
        return ram.write(lba, from: d)
    }
    func flush() -> DriverStatus { flushes += 1; return .success }
}

func formatted(_ size: Int = 3 << 20, type: VolumeFATType? = nil, cluster: Int = 0) -> Disk {
    let d = Disk(bytes(size))!
    check(VolumeFormat.format(d, scratch: bytes(65536), type: type, clusterBytes: cluster) == .ok)
    return d
}

func rw(_ t: UInt64? = 1_700_000_000) -> VolumeFATOptions { var o = VolumeFATOptions(writable: true); o.time = t; return o }

func mount<D: StorageDriver>(_ d: D, _ o: VolumeFATOptions = rw(), memory: Int = 128 * 1024) -> VolumeFAT<D> {
    let r = VolumeFAT.mount(d, memory: bytes(memory), options: o)
    check(r.status == .ok, "mount: \(r.status)")
    return r.value!
}

func pattern(_ n: Int, _ seed: Int = 1) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: ($0 &* 31 &+ seed &* 7) ^ ($0 >> 8)) } }

func names<D>(_ v: VolumeFAT<D>, _ d: VolumeFATNode) -> [String] {
    var c = VolumeFATCursor(), out: [String] = []
    let b = bytes(768)
    while true {
        let r = v.next(in: d, &c, name: b)
        check(r.status == .ok)
        guard let e = r.value! else { return out }
        out.append(string(Bytes.frozen(b, e.nameLength)))
    }
}

func contents<D>(_ v: VolumeFAT<D>, _ n: VolumeFATNode) -> [UInt8] {
    var n = n
    let size = Int(v.stat(&n).value!.size), b = bytes(size)
    check(v.read(&n, at: 0, into: b).value == size)
    return array(b)
}

@discardableResult
func put<D>(_ v: VolumeFAT<D>, _ d: VolumeFATNode, _ name: String, _ data: [UInt8]) -> VolumeFATNode {
    let r = v.create(keep(name), in: d)
    check(r.status == .ok, "create \(name): \(r.status)")
    var n = r.value!
    check(v.write(&n, at: 0, from: keep(data)).value == data.count)
    return n
}

/// Raw access to an image for inspection and tampering.
struct Raw {
    let m: UnsafeMutableRawBufferPointer
    let l: VolumeFATLayout
    init(_ d: Disk) { m = d.memory; l = VolumeFATLayout.parse(Bytes.frozen(m, 512), deviceBytes: d.geometry.bytes).value! }
    var width: Int { l.type == .fat32 ? 4 : 2 }
    var fat0: Int { l.reserved * 512 }
    var data: Int { (l.reserved + l.fats * Int(l.fatSectors)) * 512 + l.rootEntries * 32 }
    func off(_ c: UInt32) -> Int { data + Int(c - 2) * l.clusterBytes }
    func fat(_ c: UInt32, _ copy: Int = 0) -> UInt32 {
        let o = fat0 + copy * Int(l.fatSectors) * 512 + Int(c) * width
        return width == 4 ? Bytes.r32(Bytes.frozen(m), o) : UInt32(Bytes.r16(Bytes.frozen(m), o))
    }
    func set(_ c: UInt32, _ v: UInt32, _ copy: Int? = nil) {
        for k in 0..<l.fats where copy == nil || copy == k {
            let o = fat0 + k * Int(l.fatSectors) * 512 + Int(c) * width
            if width == 4 { Bytes.w32(v, m, o) } else { Bytes.w16(UInt16(v), m, o) }
        }
    }
    var root: Int { l.type == .fat32 ? off(l.rootCluster) : (l.reserved + l.fats * Int(l.fatSectors)) * 512 }
    func find(_ short: String, in dir: Int? = nil) -> Int {
        var o = dir ?? root
        while m[o] != 0 {
            if string(Bytes.part(Bytes.frozen(m), o, 11)) == short { return o }
            o += 32
        }
        fatalError("no entry \(short)")
    }
    func chain(_ c: UInt32) -> [UInt32] {
        var out: [UInt32] = [], c = c
        let end: UInt32 = width == 4 ? 0x0fff_fff8 : 0xfff8
        while c >= 2 && c < end && out.count < 100000 { out.append(c); c = fat(c) }
        return out
    }
    var mirrored: Bool {
        let n = Int(l.fatSectors) * 512
        return Bytes.equal(Bytes.part(Bytes.frozen(m), fat0, n), Bytes.part(Bytes.frozen(m), fat0 + n, n))
    }
    var freeCount: Int { (2..<(l.clusters + 2)).filter { fat($0) == 0 }.count }
}

func snapshot(_ d: Disk) -> [UInt8] { array(d.memory) }

// MARK: - Basics

func testBasics() {
    let b = bytes(1024)
    func norm(_ p: String, _ base: String = "") -> String? {
        VolumePath.normalize(keep(p), base: keep(base), into: b).value.map { string(Bytes.frozen(b, $0)) }
    }
    check(norm("/") == "/")
    check(norm("//a/./b/../c/") == "/a/c")
    check(norm("/../..") == "/")
    check(norm("x/../y", "/usb/d") == "/usb/d/y")
    check(norm("/x", "/usb") == "/x")
    check(norm("") == nil)
    check(norm("a\u{1}b") == nil)
    check(norm(String(repeating: "a", count: 2000)) == nil)
    check(VolumePath.normalize(keep("/abcdef"), into: bytes(4)).status == .bufferTooSmall)

    let c = VolumeTime.civil(1_700_000_000)
    check(c.year == 2023 && c.month == 11 && c.day == 14 && c.hour == 22 && c.minute == 13 && c.second == 20)
    let leap = VolumeTime.civil(951_782_400)
    check(leap.year == 2000 && leap.month == 2 && leap.day == 29)

    let mem = bytes(8192 + 100)
    let r = Disk(mem)!
    check(r.geometry.blocks == 16)
    let copy = r
    check(r.write(3, from: keep(pattern(1024))) == .success)
    let o = bytes(1024)
    check(copy.read(3, into: o) == .success && array(o) == pattern(1024))
    check(r.read(15, into: o) == .invalidArgument)
    check(r.write(0, from: keep([1, 2, 3])) == .invalidArgument)
    check(Disk(mem, readOnly: true)!.write(0, from: keep(pattern(512))) == .denied)
    check(Disk(bytes(100)) == nil)

    let p = UnsafeMutablePointer<Disk>.allocate(capacity: 1)
    p.initialize(to: r)
    let ro = VolumeSharedDisk(p, start: 3, blocks: 4)!, wr = VolumeSharedDisk(p, start: 3, blocks: 4, writable: true)!
    check(ro.read(0, into: o) == .success && array(o) == pattern(1024))
    check(ro.write(0, from: keep(pattern(512))) == .denied)
    check(wr.write(1, from: keep(pattern(512, 9))) == .success)
    check(array(Bytes.part(mem, 2048, 512)) == pattern(512, 9))
    check(wr.read(3, into: o) == .invalidArgument)
    check(VolumeSharedDisk(p, start: 10, blocks: 7) == nil)
}

func testFormat() {
    func lay(_ mib: UInt64, _ bs: Int = 512, _ t: VolumeFATType? = nil) -> VolumeFATLayout? {
        VolumeFormat.layout(for: StorageGeometry(blockBytes: bs, blocks: (mib << 20) / UInt64(bs))!, type: t)
    }
    check(lay(40)!.type == .fat32 && lay(40)!.clusters >= 65525)
    check(lay(8)!.type == .fat16)
    check(lay(1) == nil)
    check(lay(8, 512, .fat32) == nil)
    check(lay(3, 512, .fat12) == nil)
    check(VolumeFormat.layout(for: StorageGeometry(blockBytes: 512, blocks: UInt64(VolumeFormat.minimumBytes / 512))!) != nil)
    for mib: UInt64 in [3, 16, 33, 34, 64, 100, 200, 300, 4000, 10000, 20000, 120000, 1 << 20] {
        let l = lay(mib)!
        check(l.type == .fat32 ? l.clusters >= 65525 : l.clusters >= 4085 && l.clusters < 65525)
        check(UInt64(l.clusters + 2) * (l.type == .fat32 ? 4 : 2) <= l.fatSectors * 512)
        check(UInt64(l.reserved) + 2 * l.fatSectors + UInt64(l.rootEntries / 16) + UInt64(l.clusters) * UInt64(l.clusterSectors) <= l.totalSectors)
    }
    check(lay(4096, 4096)!.type == .fat32)
    check(lay(100)!.clusterBytes == 1024 && lay(1024)!.clusterBytes == 4096 && lay(120000)!.clusterBytes == 32768)

    let d = formatted()
    let b = array(Bytes.part(d.memory, 0, 512))
    check(b[510] == 0x55 && b[511] == 0xaa && getLE(b, 11, 2) == 512 && b[16] == 2)
    check(String(decoding: b[43..<54], as: UTF8.self) == "SWIFTOS    ")
    check(String(decoding: b[54..<62], as: UTF8.self) == "FAT16   ")
    let raw = Raw(d)
    check(raw.fat(0) == 0xfff8 && raw.fat(1) == 0xffff && raw.mirrored)
    let v = mount(d)
    let lb = bytes(16)
    check(string(Bytes.frozen(lb, v.label(into: lb))) == "SWIFTOS")
    check(names(v, v.root).isEmpty)
    check(VolumeFormat.format(Disk(d.memory, readOnly: true)!, scratch: bytes(8192)) == .readOnly)
}

// MARK: - FAT

func testNames(_ d: Disk) {
    let v = mount(d), raw = Raw(d)
    let list = ["README.TXT", "lower.txt", "Mixed Case Name.text", "exactly13char", "Ünïcödé.txt", "файл.bin",
                "emoji😀.dat", ".profile", "a+b", String(repeating: "n", count: 255), String(repeating: "ж", count: 255)]
    for (i, n) in list.enumerated() { put(v, v.root, n, [UInt8(i)]) }
    check(names(v, v.root) == list)
    for (i, n) in list.enumerated() { check(contents(v, v.lookup(keep(n)).value!) == [UInt8(i)]) }
    check(v.lookup("readme.txt").status == .ok)
    check(v.lookup("MIXED CASE NAME.TEXT").status == .ok)
    check(v.lookup(keep("ÜNÏCÖDÉ.TXT")).status == .ok)
    check(v.lookup(keep("ФАЙЛ.BIN")).status == .ok)
    check(v.lookup("MIXEDC~1.TEX").status == .ok)
    check(v.create("mixed case name.text", in: v.root).status == .exists)

    // Known encoding of a long name entry.
    let e = raw.find("LOWER   TXT")
    check(raw.m[e - 32] == 0x41 && raw.m[e - 21] == 0x0f && raw.m[e - 31] == 0x6c)
    var sum: UInt8 = 0
    for ch in "LOWER   TXT".utf8 { sum = ((sum & 1) << 7) &+ (sum >> 1) &+ ch }
    check(raw.m[e - 19] == sum)
    check(raw.m[raw.find("README  TXT") - 21] != 0x0f)
    // A name filling its last slot exactly has no terminator.
    let x = raw.find("EXACTL~1   ")
    check(raw.m[x - 2] == UInt8(ascii: "r"))

    for bad in ["", ".", "..", "a/b", "a:b", "q?", "trail.", "trail ", "tab\t"] {
        check(v.create(keep(bad), in: v.root).status == .invalidName, bad)
    }
    check(v.create(keep([0xc3, 0x28]), in: v.root).status == .invalidName)
    check(v.create(keep([0xc0, 0xaf]), in: v.root).status == .invalidName)
    check(v.create(keep(String(repeating: "n", count: 256)), in: v.root).status == .nameTooLong)

    // Many colliding aliases, across the 64-wide search window.
    let dir = v.create("aliases", in: v.root, directory: true).value!
    for i in 0..<70 { check(v.create(keep("collision\(i).dat"), in: dir).status == .ok) }
    check(v.lookup("aliases/COLLIS~1.DAT").status == .ok && v.lookup("aliases/COLLI~70.DAT").status == .ok)

    // NT lowercase flags.
    raw.m[raw.find("README  TXT") + 12] = 0x18
    // A broken checksum falls back to the short name.
    raw.m[e - 19] ^= 0xff
    check(v.sync() == .ok)
    let w = mount(d, VolumeFATOptions())
    let shown = names(w, w.root)
    check(shown[0] == "readme.txt" && shown[1] == "LOWER.TXT")
}

func testData(_ d: Disk) {
    let v = mount(d), raw = Raw(d)
    let cb = v.layout.clusterBytes
    let start = v.space().value!.free
    var f = v.create("data.bin", in: v.root).value!
    check(f.size == 0 && f.cluster == 0)
    check(v.read(&f, at: 0, into: bytes(10)).value == 0)

    var model = pattern(cb * 6 + 77)
    check(v.write(&f, at: 0, from: keep(model)).value == model.count)
    check(contents(v, f) == model)
    // Overwrite across a boundary.
    let patch = pattern(300, 5)
    check(v.write(&f, at: UInt64(cb - 100), from: keep(patch)).value == 300)
    model.replaceSubrange((cb - 100)..<(cb + 200), with: patch)
    // Gap.
    let gapAt = model.count + cb * 2 + 13
    check(v.write(&f, at: UInt64(gapAt), from: keep(patch)).value == 300)
    model += [UInt8](repeating: 0, count: gapAt - model.count) + patch
    check(contents(v, f) == model)
    // Unaligned read.
    let o = bytes(1000)
    check(v.read(&f, at: 333, into: o).value == 1000 && array(o) == Array(model[333..<1333]))
    check(v.read(&f, at: UInt64(model.count - 10), into: o).value == 10)
    check(v.read(&f, at: 1 << 40, into: o).value == 0)

    // A second handle sees the change.
    var g = v.lookup("data.bin").value!
    check(v.truncate(&f, to: 700) == .ok)
    check(contents(v, g) == Array(model[0..<700]))
    check(raw.chain(f.cluster).count == (700 + cb - 1) / cb)
    check(v.truncate(&g, to: UInt64(cb * 3)) == .ok)
    check(contents(v, f) == Array(model[0..<700]) + [UInt8](repeating: 0, count: cb * 3 - 700))
    check(v.truncate(&f, to: 0) == .ok && f.cluster == 0)
    check(v.space().value!.free == start)
    check(v.write(&f, at: 0xffff_fff0, from: keep(patch)).status == .tooLarge)
    check(v.truncate(&f, to: 1 << 32) == .tooLarge)

    // Fragmented file.
    var a = v.create("A", in: v.root).value!, b = v.create("B", in: v.root).value!
    var am: [UInt8] = []
    for i in 0..<8 {
        let chunk = pattern(cb, i)
        _ = v.write(&a, at: UInt64(i * cb), from: keep(chunk)); am += chunk
        _ = v.write(&b, at: UInt64(i * cb), from: keep(pattern(cb, 100)))
    }
    check(contents(v, a) == am)

    // Out of space changes nothing.
    let before = v.space().value!.free
    check(v.truncate(&f, to: before + UInt64(cb)) == .noSpace)
    check(v.space().value!.free == before && f.size == 0)

    // Timestamps.
    check(v.stat(&a).value!.modified == 1_700_000_000)
    v.setTime(1_800_000_000)
    _ = v.write(&a, at: 0, from: keep([1]))
    let s = v.stat(&a).value!
    check(s.modified == 1_800_000_000 && s.created == 1_700_000_000)

    check(v.unlink(keep("A"), in: v.root) == .ok && v.unlink(keep("B"), in: v.root) == .ok)
    check(v.read(&a, at: 0, into: o).status == .notFound)
    check(v.space().value!.free == start)
    check(v.sync() == .ok && raw.mirrored)
}

func testTree(_ d: Disk) {
    let v = mount(d), raw = Raw(d)
    let start = v.space().value!.free
    let a = v.create("alpha", in: v.root, directory: true).value!
    let b = v.create("beta", in: a, directory: true).value!
    let c = v.create("GAMMA", in: v.root, directory: true).value!
    check(raw.m[raw.off(a.cluster)] == 46 && raw.m[raw.off(a.cluster) + 33] == 46)
    check(getLE(array(Bytes.part(raw.m, raw.off(a.cluster) + 32, 32)), 26, 2) == 0)
    check(v.lookup("/alpha/beta").value!.isDirectory)
    put(v, b, "one.txt", [1]); put(v, c, "two.txt", [2, 2])
    check(v.lookup("alpha/beta/one.txt/x").status == .notDirectory)
    check(v.lookup("alpha/none").status == .notFound)
    check(v.rmdir(keep("alpha"), in: v.root) == .notEmpty)
    check(v.unlink(keep("alpha"), in: v.root) == .isDirectory)
    check(v.rmdir(keep("one.txt"), in: b) == .notDirectory)

    check(v.rename(keep("alpha"), in: v.root, to: keep("x"), in: b) == .cycle)
    check(v.rename(keep("alpha"), in: v.root, to: keep("x"), in: a) == .cycle)
    check(v.rename(keep("one.txt"), in: b, to: keep("GAMMA"), in: v.root) == .isDirectory)
    check(v.rename(keep("alpha"), in: v.root, to: keep("GAMMA"), in: v.root) == .exists)
    check(v.rename(keep("alpha"), in: v.root, to: keep("two.txt"), in: c) == .notDirectory)

    // Move a directory, then check its parent link.
    check(v.rename(keep("beta"), in: a, to: keep("moved dir"), in: c) == .ok)
    check(v.lookup("GAMMA/moved dir/one.txt").status == .ok)
    check(getLE(array(Bytes.part(raw.m, raw.off(b.cluster) + 32, 32)), 26, 2) == Int(c.cluster & 0xffff))
    check(v.rename(keep("GAMMA"), in: v.root, to: keep("x"), in: b) == .cycle)
    // Replace.
    check(v.rename(keep("one.txt"), in: b, to: keep("TWO.TXT"), in: c) == .ok)
    check(contents(v, v.lookup("GAMMA/two.txt").value!) == [1])
    check(names(v, b).isEmpty)
    // Case only, and no-op.
    check(v.rename(keep("two.txt"), in: c, to: keep("Two.TXT"), in: c) == .ok)
    check(v.rename(keep("Two.TXT"), in: c, to: keep("Two.TXT"), in: c) == .ok)
    check(names(v, c).contains("Two.TXT"))

    // Grow a directory and reuse holes.
    for i in 0..<60 { check(v.create(keep("file number \(i)"), in: a).status == .ok) }
    let grown = raw.chain(a.cluster).count
    check(grown > 1)
    for i in 0..<60 where i % 2 == 0 { check(v.unlink(keep("file number \(i)"), in: a) == .ok) }
    for i in 0..<10 { check(v.create(keep("again \(i)"), in: a).status == .ok) }
    check(raw.chain(a.cluster).count == grown)
    check(names(v, a).count == 40)

    // Resume from a bare cookie.
    var cur = VolumeFATCursor()
    let nb = bytes(768)
    _ = v.next(in: a, &cur, name: nb)
    var resumed = VolumeFATCursor(cookie: cur.cookie)
    let e1 = v.next(in: a, &cur, name: nb).value!!, e2 = v.next(in: a, &resumed, name: nb).value!!
    check(e1.stat.id == e2.stat.id)
    var small = VolumeFATCursor()
    check(v.next(in: a, &small, name: bytes(3)).status == .bufferTooSmall && small.cookie == 0)

    for n in names(v, a) { check(v.unlink(keep(n), in: a) == .ok) }
    check(v.rmdir(keep("alpha"), in: v.root) == .ok)
    check(v.remove(keep("moved dir"), in: c) == .ok && v.remove(keep("two.txt"), in: c) == .ok)
    check(v.remove(keep("gamma"), in: v.root) == .ok)
    check(v.space().value!.free == start)
    check(v.sync() == .ok && raw.mirrored)
}

func testPerformance() {
    let p = Probe(formatted())
    let v = mount(p)
    var f = put(v, v.root, "big", pattern(512 * 400))
    p.largest = 0; p.reads = 0
    let o = bytes(512 * 400)
    f = v.lookup("big").value!
    check(v.read(&f, at: 0, into: o).value == 512 * 400)
    check(p.largest >= 65536 && p.reads < 12, "reads \(p.reads) largest \(p.largest)")
    // Sequential small reads stay linear.
    f = v.lookup("big").value!
    p.reads = 0
    let s = bytes(512)
    for i in 0..<400 { check(v.read(&f, at: UInt64(i * 512), into: s).value == 512) }
    check(p.reads <= 410)
}

func testState(_ d: Disk) {
    let raw = Raw(d)
    let stateAt = raw.l.type == .fat32 ? 65 : 37
    let clean: UInt32 = raw.l.type == .fat32 ? 0x0800_0000 : 0x8000
    let orig = snapshot(d)
    var v = mount(d)
    check(v.sync() == .ok && snapshot(d) == orig)   // untouched until changed
    put(v, v.root, "F", pattern(5000))
    check(raw.m[stateAt] & 1 == 1 && raw.fat(1) & clean == 0 && raw.fat(1, 1) & clean == 0)
    if raw.l.type == .fat32 { check(raw.m[6 * 512 + 65] & 1 == 1) }

    // As after a crash.
    check(FAT.mount(d, memory: bytes(65536), options: rw()).status == .dirty)
    let ro = mount(d, VolumeFATOptions())
    check(ro.wasDirty && !ro.isWritable)
    check(ro.create("x", in: ro.root).status == .readOnly)
    check(ro.remove(keep("F"), in: ro.root) == .readOnly)

    check(v.sync() == .ok)
    check(raw.m[stateAt] & 1 == 0 && raw.fat(1) & clean != 0)
    if raw.l.type == .fat32 {
        check(raw.m[6 * 512 + 65] & 1 == 0)
        check(Int(Bytes.r32(Bytes.frozen(raw.m), 512 + 488)) == raw.freeCount)
        check(Bytes.r32(Bytes.frozen(raw.m), 7 * 512 + 488) == Bytes.r32(Bytes.frozen(raw.m), 512 + 488))
    }
    raw.m[stateAt] = 1
    check(FAT.mount(d, memory: bytes(65536), options: rw()).status == .dirty)
    var force = rw(); force.allowDirty = true
    v = mount(d, force)
    check(v.unmount() == .ok && raw.m[stateAt] == 0 && !v.isWritable)

    raw.set(1000, 1001, 1)
    check(FAT.mount(d, memory: bytes(65536), options: rw()).status == .inconsistent)
    force.allowInconsistent = true
    v = mount(d, force)
    check(v.sync() == .ok && raw.mirrored && raw.fat(1000, 1) == 0)
    check(FAT.mount(Disk(d.memory, readOnly: true)!, memory: bytes(65536), options: rw()).status == .readOnly)
    check(FAT.mount(d, memory: bytes(1000)).status == .noMemory)
    // The smallest memory works too.
    v = mount(d, memory: FAT.minimumMemory)
    put(v, v.root, "small memory file", pattern(20000))
    check(contents(v, v.lookup("small memory file").value!) == pattern(20000))
    check(v.sync() == .ok)
}

/// Replays a log of writes and checks every prefix for cross-links and
/// for entries that point at free clusters.
func testCrashOrder() {
    let d = formatted()
    let setup = mount(d)
    let dir = setup.create("DIR", in: setup.root, directory: true).value!
    put(setup, setup.root, "victim.txt", pattern(3000))
    put(setup, dir, "target.txt", pattern(2000))
    put(setup, setup.root, "shrink.txt", pattern(9000))
    check(setup.sync() == .ok)
    let base = snapshot(d)

    let p = Probe(d)
    p.log = []
    let v = mount(p)
    let dd = v.lookup("DIR").value!
    var f = put(v, v.root, "fresh file.bin", pattern(4000))
    _ = v.write(&f, at: 4000, from: keep(pattern(4000)))
    var s = v.lookup("shrink.txt").value!
    check(v.truncate(&s, to: 1000) == .ok)
    check(v.rename(keep("victim.txt"), in: v.root, to: keep("target.txt"), in: dd) == .ok)
    check(v.rename(keep("fresh file.bin"), in: v.root, to: keep("moved.bin"), in: dd) == .ok)
    let n = v.create("NEWDIR", in: dd, directory: true).value!
    put(v, n, "inner", pattern(100))
    check(v.unlink(keep("shrink.txt"), in: v.root) == .ok)
    check(v.sync() == .ok)

    let img = Disk(bytes(base.count))!
    img.memory.copyBytes(from: base)
    let raw = Raw(img)
    func audit() {
        var owned = Set<UInt32>()
        func walk(_ start: Int, _ limit: Int) {
            var o = start
            while o < start + limit && raw.m[o] != 0 {
                defer { o += 32 }
                if raw.m[o] == 0xe5 || raw.m[o] == 46 || raw.m[o + 11] & 0x08 != 0 { continue }
                let c = UInt32(Bytes.r16(Bytes.frozen(raw.m), o + 26))
                let size = Int(Bytes.r32(Bytes.frozen(raw.m), o + 28))
                let ch = raw.chain(c)
                for k in ch { check(raw.fat(k) != 0, "points at free cluster"); check(owned.insert(k).inserted, "cross-link") }
                if raw.m[o + 11] & 0x10 != 0 { for k in ch { walk(raw.off(k), 512) } }
                else { check(ch.count * 512 >= size, "short chain") }
            }
        }
        walk(raw.root, 512 * 32)
    }
    for (lba, data) in p.log! {
        _ = img.write(lba, from: keep(data))
        audit()
    }
}

func testFaults() {
    let p = Probe(formatted())
    let v = mount(p)
    var f = put(v, v.root, "F", pattern(2000))
    p.failAfter = p.writes + 2
    check(v.write(&f, at: 2000, from: keep(pattern(5000))).status == .io)
    check(v.isFaulted && v.lastDeviceStatus == .fault)
    p.failAfter = .max
    check(v.create("G", in: v.root).status == .io)
    check(v.sync() == .io)
    check(mount(p.ram, VolumeFATOptions()).wasDirty)
}

func testMalformed() {
    check(FAT.mount(Disk(bytes(1 << 20))!, memory: bytes(65536)).status == .unrecognized)
    let d = formatted()
    let good = array(Bytes.part(d.memory, 0, 512))
    func broken(_ f: (UnsafeMutableRawBufferPointer) -> Void) -> VolumeError {
        d.memory.copyBytes(from: good); f(d.memory)
        return FAT.mount(d, memory: bytes(65536)).status
    }
    check(broken { $0[13] = 3 } == .unrecognized)
    check(broken { $0[13] = 0 } == .unrecognized)
    check(broken { $0[16] = 0 } == .unrecognized)
    check(broken { Bytes.w16(100, $0, 11) } == .unrecognized)
    check(broken { Bytes.w16(0, $0, 19); Bytes.w32(0x7fff_ffff, $0, 32) } == .corrupt)
    check(broken { Bytes.w16(60000, $0, 22) } == .corrupt)
    d.memory.copyBytes(from: good)

    let v = mount(d), raw = Raw(d)
    let f = put(v, v.root, "LOOP", pattern(4096))
    let dir = v.create("D", in: v.root, directory: true).value!
    for i in 0..<20 { _ = v.create(keep("E\(i)"), in: dir) }
    check(v.sync() == .ok)
    // Loop in a file chain and an inflated size.
    raw.set(f.cluster + 3, f.cluster)
    Bytes.w32(0x7fff_0000, raw.m, raw.find("LOOP       ") + 28)
    // Loop in a directory chain with every slot used.
    let dc = raw.chain(dir.cluster)
    raw.set(dc.last!, dc[0])
    for c in dc { for k in 0..<16 where raw.m[raw.off(c) + k * 32] == 0 { raw.m[raw.off(c) + k * 32] = 0xe5 } }
    let w = mount(d, VolumeFATOptions())
    var n = w.lookup("LOOP").value!
    _ = w.read(&n, at: 0x7000_0000, into: bytes(10))
    check(w.lookup("D/missing").status == .notFound)
    let x = mount(d)
    check(x.unlink(keep("LOOP"), in: x.root) == .corrupt)

    // Chain into a free cluster, and an out-of-range start.
    raw.set(f.cluster + 1, 0)
    let y = mount(d, VolumeFATOptions())
    n = y.lookup("LOOP").value!
    check(y.read(&n, at: 0, into: bytes(4096)).status == .corrupt)
    Bytes.w16(0xfff0, raw.m, raw.find("LOOP       ") + 26)
    check(mount(d, VolumeFATOptions()).lookup("LOOP").status == .corrupt)

    // Random damage must never trap.
    var seed: UInt32 = 12345
    func rnd() -> Int { seed = seed &* 1_664_525 &+ 1_013_904_223; return Int(seed >> 8) }
    let e = formatted()
    let z = mount(e), er = Raw(e)
    let sub = z.create("some directory", in: z.root, directory: true).value!
    for i in 0..<12 { put(z, i % 2 == 0 ? z.root : sub, "file \(i).bin", pattern(1500, i)) }
    check(z.sync() == .ok)
    let clean = snapshot(e)
    let mem = bytes(65536), nb = bytes(768), buf = bytes(8192)
    for round in 0..<40 {
        e.memory.copyBytes(from: clean)
        for _ in 0..<30 {
            switch rnd() % 4 {
            case 0: er.set(UInt32(2 + rnd() % 60), UInt32(rnd() % 80))
            case 1: e.memory[er.root + rnd() % 600] = UInt8(truncatingIfNeeded: rnd())
            case 2: e.memory[er.off(sub.cluster) + rnd() % 512] = UInt8(truncatingIfNeeded: rnd())
            default: if round % 5 == 0 { e.memory[11 + rnd() % 50] = UInt8(truncatingIfNeeded: rnd()) }
            }
        }
        guard let m = FAT.mount(e, memory: mem, options: rw()).value else { continue }
        var stack = [(m.root, 0)]
        var budget = 200
        while let (dir, depth) = stack.popLast(), budget > 0 {
            var c = VolumeFATCursor()
            while budget > 0, case .success(let ent?) = m.next(in: dir, &c, name: nb) {
                budget -= 1
                let name = keep(array(Bytes.frozen(nb, ent.nameLength)))
                guard var k = m.lookup(name, in: dir).value else { continue }
                if k.isDirectory { if depth < 3 { stack.append((k, depth + 1)) } }
                else {
                    _ = m.read(&k, at: 0, into: buf)
                    if rnd() % 3 == 0 { _ = m.truncate(&k, to: 100) }
                    if rnd() % 3 == 0 { _ = m.write(&k, at: 3000, from: Bytes.frozen(buf, 600)) }
                    if rnd() % 4 == 0 { _ = m.remove(name, in: dir) }
                }
            }
        }
        _ = m.sync()
    }
}

func testFAT12() {
    // 1.44 MB floppy layout.
    let m = bytes(2880 * 512)
    m[0] = 0xeb; m[1] = 0x3c; m[2] = 0x90
    Bytes.w16(512, m, 11); m[13] = 1; Bytes.w16(1, m, 14); m[16] = 2; Bytes.w16(224, m, 17)
    Bytes.w16(2880, m, 19); m[21] = 0xf0; Bytes.w16(9, m, 22); Bytes.w16(0xaa55, m, 510)
    func set(_ c: Int, _ v: Int) {
        let o = 512 + c * 3 / 2
        var w = Int(Bytes.r16(Bytes.frozen(m), o))
        w = c & 1 == 0 ? (w & 0xf000) | v : (w & 0xf) | v << 4
        Bytes.w16(UInt16(w), m, o)
    }
    set(0, 0xff0); set(1, 0xfff)
    // 341 straddles a sector boundary.
    set(341, 342); set(342, 5); set(5, 0xfff)
    let root = 19 * 512, data = 33 * 512
    Bytes.copy(Bytes.view("HELLO   TXT"), into: m, at: root)
    m[root + 11] = 0x20; Bytes.w16(341, m, root + 26); Bytes.w32(1500, m, root + 28)
    let body = pattern(1536)
    for (i, c) in [341, 342, 5].enumerated() { Bytes.copy(keep(Array(body[(i * 512)..<(i * 512 + 512)])), into: m, at: data + (c - 2) * 512) }
    let d = Disk(m)!
    let v = mount(d, VolumeFATOptions())
    check(v.layout.type == .fat12)
    check(contents(v, v.lookup("hello.txt").value!) == Array(body[0..<1500]))
    check(v.space().value!.free == UInt64(2847 - 3) * 512)
    check(FAT.mount(d, memory: bytes(65536), options: rw()).status == .unsupported)
}

func testFullRoot() {
    let v = mount(formatted())
    var i = 0
    while v.create(keep("F\(i)"), in: v.root).status == .ok { i += 1 }
    check(i == 511)
    check(v.create("X", in: v.root).status == .noSpace)
    check(v.unlink(keep("F7"), in: v.root) == .ok && v.create("X", in: v.root).status == .ok)
}

func testLargeSectors() {
    let d = Disk(bytes(24 << 20), blockBytes: 4096)!
    check(VolumeFormat.format(d, scratch: bytes(65536)) == .ok)
    let v = mount(d)
    check(v.layout.sectorBytes == 4096)
    put(v, v.root, "wide sectors.bin", pattern(50000))
    check(v.sync() == .ok)
    let w = mount(d, VolumeFATOptions(), memory: FAT.minimumMemory)
    check(contents(w, w.lookup("wide sectors.bin").value!) == pattern(50000))
}

// MARK: - Container

func containerImage() -> (Disk, [UInt32]) {
    let d = formatted(4 << 20)
    let v = mount(d), raw = Raw(d)
    let s = v.create("SWIFTOS", in: v.root, directory: true).value!
    let other = v.create("EFI", in: v.root, directory: true).value!
    put(v, other, "boot.efi", pattern(5000))
    // Fragment the container.
    var f = v.create("DATA.IMG", in: s).value!
    var g = v.create("spacer", in: s).value!
    for i in 0..<4 {
        _ = v.write(&f, at: UInt64(i * 65536), from: keep(pattern(65536, i)))
        _ = v.write(&g, at: UInt64(i * 4096), from: keep(pattern(4096)))
    }
    check(v.sync() == .ok)
    return (d, raw.chain(f.cluster))
}

func openBox<D>(_ v: VolumeFAT<D>, _ o: VolumeFileDiskOptions = VolumeFileDiskOptions(writable: true),
                _ path: String = "SWIFTOS/DATA.IMG") -> (VolumeFileDisk<D>?, VolumeFileDiskReport) {
    var r = VolumeFileDiskReport()
    let f = VolumeFileDisk.open(v, path: keep(path), memory: bytes(VolumeFileDisk<D>.memoryBytes()), options: o, report: &r)
    return (f, r)
}

func testContainer() {
    let (d, chain) = containerImage()
    let raw = Raw(d)
    let p = Probe(d)
    let v = mount(p, VolumeFATOptions())
    let (box, rep) = openBox(v)
    check(rep.error == .ok && rep.step == .ready && rep.scanComplete && rep.extents == 4, "\(rep.error)")
    let b = box!
    check(b.geometry.blocks == 512)
    let o = bytes(262144)
    check(b.read(0, into: o) == .success)
    check(array(o) == (0..<4).flatMap { pattern(65536, $0) })
    let before = snapshot(d)
    p.record = true
    let fill = pattern(262144, 77)
    check(b.write(0, from: keep(fill)) == .success)
    check(b.write(511, from: keep(pattern(1024))) == .invalidArgument)
    check(b.write(512, from: keep(pattern(512))) == .invalidArgument)
    check(b.write(.max, from: keep(pattern(512))) == .invalidArgument)
    let allowed = Set(chain.map { UInt64(raw.off($0) / 512) })
    for r in p.written { for lba in r { check(allowed.contains(lba)) } }
    let after = snapshot(d)
    for s in 0..<(before.count / 512) where !allowed.contains(UInt64(s)) {
        if before[(s * 512)..<(s * 512 + 512)] != after[(s * 512)..<(s * 512 + 512)] { check(false, "stray write") }
    }
    check(contents(v, v.lookup("SWIFTOS/DATA.IMG").value!) == fill)

    check(openBox(v, VolumeFileDiskOptions()).0!.write(0, from: keep(pattern(512))) == .denied)
    check(openBox(v, VolumeFileDiskOptions(), "SWIFTOS").1.error == .isDirectory)
    check(openBox(v, VolumeFileDiskOptions(), "nope").1.error == .notFound)
    check(openBox(mount(d)).1.error == .denied)

    var strict = VolumeFileDiskOptions(writable: true)
    strict.maxDirectories = 0
    check(openBox(v, strict).1.scanComplete == false && openBox(v, strict).0 != nil)
    strict.scan = .complete
    check(openBox(v, strict).1.error == .incomplete)

    let pristine = snapshot(d)
    func tamper(_ f: () -> Void) -> VolumeError {
        d.memory.copyBytes(from: pristine); f()
        return openBox(mount(d, VolumeFATOptions())).1.error
    }
    let efi = v.lookup("EFI").value!.cluster, boot = v.lookup("EFI/boot.efi").value!.cluster
    let sys = v.lookup("SWIFTOS").value!.cluster
    let entry = raw.find("DATA    IMG", in: raw.off(sys))
    check(tamper { Bytes.w32(262144 + 512, raw.m, entry + 28) } == .corrupt)   // too short
    check(tamper { Bytes.w32(262144 - 512, raw.m, entry + 28) } == .corrupt)   // too long
    check(tamper { raw.set(chain[300], chain[10]) } == .corrupt)               // loop
    check(tamper { raw.set(chain[200], 0) } == .corrupt)
    check(tamper { raw.set(chain[200], 0xfff7) } == .corrupt)
    check(tamper { raw.set(chain[200], 5, 1) } == .inconsistent)
    check(tamper { raw.set(raw.chain(boot).last!, chain[100]) } == .crossLinked)
    check(tamper { raw.set(raw.chain(boot).last!, chain[0]) } == .crossLinked)
    check(tamper { Bytes.w16(UInt16(chain[50]), raw.m, raw.off(efi) + 64 + 32 + 26) } == .crossLinked)
    check(tamper { raw.m[entry + 11] |= 1 } == .denied)
    check(tamper { raw.m[37] = 1 } == .ok)
}

func testComposite() {
    // A 3 MiB container inside an 8 MiB outer volume behind an offset.
    let whole = Disk(bytes((8 << 20) + 64 * 512))!
    let ptr = UnsafeMutablePointer<Disk>.allocate(capacity: 1)
    ptr.initialize(to: whole)
    typealias C = VolumeDisk<Disk>
    let part = C(shared: ptr, start: 64, writable: true)!
    check(VolumeFormat.format(part, scratch: bytes(65536)) == .ok)
    let setup = mount(part)
    let s = setup.create("SWIFTOS", in: setup.root, directory: true).value!
    var f = setup.create("DATA.IMG", in: s).value!
    check(setup.truncate(&f, to: 3 << 20) == .ok && setup.sync() == .ok)

    let outer = mount(C(shared: ptr, start: 64)!, VolumeFATOptions())
    var rep = VolumeFileDiskReport()
    let box = C.container(in: outer, path: "SWIFTOS/DATA.IMG", memory: bytes(32768), report: &rep)!
    check(VolumeFormat.format(box, scratch: bytes(65536)) == .ok)
    let ns = VolumeNamespace<C>(memory: bytes(VolumeNamespace<C>.memoryBytes()))!
    check(ns.mount("usb", outer) == .ok)
    check(ns.mount("data", device: box, memory: bytes(65536), options: rw()) == .ok)
    check(ns.mount("tmp", device: C(formatted()), memory: bytes(65536), options: rw()) == .ok)
    check(VolumeSelfTest.run(ns, in: "/data").passed)
    check(VolumeSelfTest.run(ns, in: "/tmp").passed)
    check(VolumeSelfTest.run(ns, in: "/usb").error == .readOnly)
    check(ns.writeFile("/data/keep", keep("persist")) == .ok && ns.unmount("data") == .ok)
    let again = mount(C.container(in: outer, path: "SWIFTOS/DATA.IMG", memory: bytes(32768), report: &rep)!)
    check(contents(again, again.lookup("keep").value!) == Array("persist".utf8))
}

// MARK: - Archive and namespace

func tarHeader(_ name: String, _ size: Int, type: UInt8 = 48, prefix: String = "", mtime: Int = 1_600_000_000) -> [UInt8] {
    var h = [UInt8](repeating: 0, count: 512)
    func s(_ t: String, _ o: Int) { for (i, c) in t.utf8.enumerated() { h[o + i] = c } }
    func oct(_ v: Int, _ o: Int, _ w: Int) { let t = String(v, radix: 8); s(String(repeating: "0", count: w - 1 - t.count) + t, o) }
    s(name, 0); oct(0o644, 100, 8); oct(size, 124, 12); oct(mtime, 136, 12)
    h[156] = type; s("ustar", 257); s("00", 263); s(prefix, 345)
    for i in 148..<156 { h[i] = 32 }
    let sum = h.reduce(0) { $0 + Int($1) }
    oct(sum, 148, 7); h[155] = 32
    return h
}

func tar(_ files: [(String, [UInt8])]) -> [UInt8] {
    var out: [UInt8] = []
    for (n, d) in files {
        out += tarHeader(n, d.count, type: n.hasSuffix("/") ? 53 : 48)
        out += d + [UInt8](repeating: 0, count: (512 - d.count % 512) % 512)
    }
    return out + [UInt8](repeating: 0, count: 1024)
}

let sampleTar = tar([("qcom/a.bin", pattern(700)), ("top.txt", Array("abc".utf8)), ("./qcom/sub/b.bin", [9, 8]),
                     ("empty/", []), ("../evil", [1]), ("qcom/a.bin", [0])])

func ls<D>(_ ns: VolumeNamespace<D>, _ p: String) -> [String] {
    var out: [String] = []
    check(ns.list(keep(p)) { n, _ in out.append(string(n)); return true } == .ok)
    return out
}

func slurp<D>(_ ns: VolumeNamespace<D>, _ p: String) -> [UInt8] {
    let b = bytes(1 << 20)
    let r = ns.readFile(keep(p), into: b)
    check(r.status == .ok, "\(p): \(r.status)")
    return array(Bytes.frozen(b, r.value!))
}

func testArchive() {
    let fa = FirmwareArchive(keep(sampleTar + []))!
    let a = VolumeArchive(fa, memory: bytes(VolumeArchive.memoryBytes(for: fa)))!
    check(a.stat(keep("qcom/sub")).value!.isDirectory)
    check(a.stat(keep("qcom/a.bin")).value!.size == 700)
    check(a.stat(keep("qcom/a.bin")).value!.modified == 1_600_000_000)
    check(array(a.contents(keep("qcom/sub/b.bin")).value!) == [9, 8])
    check(a.stat(keep("evil")).status == .notFound)
    check(a.stat(keep("QCOM")).status == .notFound)
    check(a.stat(keep("top.txt/x")).status == .notDirectory)
    check(VolumeArchive(fa, memory: bytes(100)) == nil)

    let long = tarHeader("leaf.bin", 3, prefix: "deep/er") + [1, 2, 3] + [UInt8](repeating: 0, count: 509 + 1024)
    let fb = FirmwareArchive(keep(long))!
    let b = VolumeArchive(fb, memory: bytes(VolumeArchive.memoryBytes(for: fb)))!
    check(array(b.contents(keep("deep/er/leaf.bin")).value!) == [1, 2, 3])
}

func makeNS() -> VolumeNamespace<Disk> {
    let fa = FirmwareArchive(keep(sampleTar))!
    let ns = VolumeNamespace<Disk>(memory: bytes(VolumeNamespace<Disk>.memoryBytes(mounts: 4, handles: 4)
        + VolumeArchive.memoryBytes(for: fa)), mounts: 4, handles: 4)!
    check(ns.mount("data", mount(formatted()), writable: true) == .ok)
    check(ns.mount("boot", archive: fa) == .ok)
    return ns
}

func testNamespace() {
    let ns = makeNS()
    check(ls(ns, "/") == ["data", "boot"])
    check(ls(ns, "/boot") == ["qcom", "top.txt", "empty"])
    check(ls(ns, "/boot/qcom/") == ["a.bin", "sub"])
    check(ns.stat("/").value!.isDirectory && ns.stat("/data").value!.writable && !ns.stat("/boot").value!.writable)
    check(ns.stat("/none/x").status == .notFound)
    check(slurp(ns, "/data/../boot/./top.txt") == Array("abc".utf8))

    check(ns.mkdir("/data/dir") == .ok && ns.mkdir("/data/dir") == .exists)
    check(ns.mkdir("/boot/x") == .readOnly && ns.mkdir("/new") == .notFound && ns.mkdir("/") == .denied)
    check(ns.remove("/data") == .denied)
    check(ns.writeFile("/boot/new", keep("x")) == .readOnly)
    check(ns.open("/boot/top.txt", .write).status == .readOnly)

    let h = ns.open("/data/dir/f", .readWrite | .create | .exclusive).value!
    check(ns.open("/data/dir/f", .write | .create | .exclusive).status == .exists)
    check(ns.open("/data/dir/f", .create).status == .invalidArgument)
    check(ns.write(h, from: keep("hello world")).value == 11)
    check(ns.seek(h, -5, from: .end).value == 6)
    let b = bytes(64)
    check(ns.read(h, into: b).value == 5 && string(Bytes.frozen(b, 5)) == "world")
    check(ns.seek(h, -100, from: .current).status == .invalidOffset)
    check(ns.write(h, at: 0, from: keep("J")).value == 1)
    check(ns.read(h, at: 0, into: b).value == 11 && string(Bytes.frozen(b, 11)) == "Jello world")
    check(ns.remove("/data/dir/f") == .busy && ns.unmount("data") == .busy)
    check(ns.rename("/data/dir/f", to: "/data/g") == .ok)
    check(ns.truncate(h, to: 5) == .ok && ns.stat(h).value!.size == 5)
    check(ns.sync(h) == .ok && ns.close(h) == .ok)
    check(ns.close(h) == .badHandle && ns.read(h, into: b).status == .badHandle)
    let h2 = ns.open("/data/g").value!
    check(h2 != h && ns.stat(h).status == .badHandle)
    check(ns.write(h2, from: keep("x")).status == .denied)
    check(ns.stat(VolumeHandle(raw: 0)).status == .badHandle && ns.stat(VolumeHandle(raw: .max)).status == .badHandle)
    let more = (0..<3).map { _ in ns.open("/data/g").value! }
    check(ns.open("/data/g").status == .tooManyHandles)
    for x in more + [h2] { check(ns.close(x) == .ok) }

    check(ns.appendFile(keep("/data/g"), keep("!")) == .ok && slurp(ns, "/data/g") == Array("Jello!".utf8))
    check(ns.writeFile("/data/g", keep("hi")) == .ok && slurp(ns, "/data/g") == Array("hi".utf8))
    check(ns.readFile("/data/g", into: bytes(1)).status == .bufferTooSmall)
    check(ns.readFile("/data/dir", into: b).status == .isDirectory)
    check(ns.writeFile("/data/huge", Bytes.frozen(bytes(4 << 20))) == .noSpace)
    check(ns.stat("/data/huge").status == .notFound)
    check(ns.rename("/data/g", to: "/boot/g") == .crossDevice)

    let dh = ns.open("/data").value!
    check(ns.next(dh, name: b).value!!.nameLength == 3)
    check(ns.next(dh, name: b).value!!.nameLength == 1)
    check(ns.next(dh, name: b).value! == nil)
    check(ns.close(dh) == .ok)

    // A writable volume mounted read-only.
    let extra = mount(formatted())
    check(ns.mount("ro", extra) == .ok && ns.mount("ro", extra) == .exists && ns.mount("again", extra) == .busy)
    check(ns.mkdir("/ro/x") == .readOnly && !ns.space("/ro").value!.writable)
    check(ns.rename("/data/g", to: "/ro/g") == .crossDevice)
    check(ns.mount("four", mount(formatted()), writable: true) == .ok)
    check(ns.rename("/data/g", to: "/four/g") == .crossDevice)
    check(ns.mount("five", mount(formatted())) == .noSpace)
    check(ns.mount("a/b", extra) == .invalidName)

    let t = VolumeSelfTest.run(ns, in: "/data/dir")
    check(t.passed, rendered { t.describe(&$0) })
    check(ls(ns, "/data/dir").isEmpty)
    // A full directory grows to hold the test and keeps that cluster.
    for i in 0..<14 { check(ns.writeFile(keep("/data/dir/F\(i)"), Bytes.empty) == .ok) }
    let full = ns.space("/data").value!.free
    let t2 = VolumeSelfTest.run(ns, in: "/data/dir")
    check(t2.passed && ns.space("/data").value!.free == full - 512, rendered { t2.describe(&$0) })
    for i in 0..<14 { check(ns.remove(keep("/data/dir/F\(i)")) == .ok) }
    check(ns.remove("/data/g") == .ok && ns.remove("/data/dir") == .ok)

    let stale = ns.open("/boot/top.txt").value!
    check(ns.unmount("boot", force: true) == .ok && ns.stat(stale).status == .badHandle)
    check(ns.unmount("boot") == .notMounted)
    check(ns.sync() == .ok && ns.unmount("/data") == .ok)
}

func testSelfTestFailure() {
    let p = Probe(formatted())
    let ns = VolumeNamespace<Probe>(memory: bytes(VolumeNamespace<Probe>.memoryBytes()))!
    check(ns.mount("d", mount(p), writable: true) == .ok)
    p.failAfter = p.writes + 30
    let r = VolumeSelfTest.run(ns, in: "/d")
    check(!r.passed && r.error == .io && r.step == .write, rendered { r.describe(&$0) })
}

func testFirmware() {
    let ns = makeNS()
    check(ns.mkdir("/data/fw") == .ok && ns.mkdir("/data/fw/qcom") == .ok)
    check(ns.writeFile("/data/fw/qcom/x.fw", keep(pattern(5000))) == .ok)
    check(ns.writeFile("/data/fw/y.fw", keep(pattern(9000))) == .ok)
    check(ns.writeFile("/data/secret", keep("s")) == .ok)
    let fw = VolumeFirmware(ns, directory: "/data/fw", cache: bytes(12000))!
    let x = fw.image("qcom/x.fw")!
    check(array(x) == pattern(5000) && fw.loaded == 1)
    check(ns.remove("/data/fw/qcom/x.fw") == .ok)
    let copy = fw
    check(copy.image("qcom/x.fw")!.baseAddress == x.baseAddress && fw.loaded == 1)
    check(fw.image("y.fw") == nil && fw.lastError == .noMemory)
    check(fw.image("missing") == nil && fw.lastError == .notFound)
    check(fw.image("../secret") == nil && fw.lastError == .invalidPath)
    check(fw.image("/data/secret") == nil)
    check(fw.image("qcom") == nil && fw.lastError == .isDirectory)
    let b = bytes(10000)
    check(fw.load(HardwareName(literal: "y.fw"), into: b) == 9000)
    let chain = FirmwareChain(fw, VolumeFirmware(ns, directory: "/boot", cache: bytes(4096))!)
    check(array(chain.image("qcom/a.bin")!) == pattern(700))
}

func testConsole() {
    let ns = makeNS()
    var sh = VolumeConsole(ns, memory: bytes(VolumeConsole<Disk>.memoryBytes))!
    let out = bytes(4096)
    func run(_ c: String, _ payload: [UInt8] = []) -> String {
        let r = sh.run(keep(c), payload: keep(payload), into: out)
        return string(Bytes.frozen(out, r.count))
    }
    check(run("ls") == "d 0 data\nd 0 boot\n")
    check(run("sum /boot/top.txt\n") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad 3\n")
    check(run("cat /boot/top.txt") == "abc")
    check(run("read /boot/top.txt 1 10") == "bc")
    check(run("read /boot/top.txt 0 99999") == "error buffer-too-small\n")
    check(run("mkdir /data/d") == "ok\n" && run("cd /data/d") == "ok\n" && run("pwd") == "/data/d\n")
    check(run("put \"my file\" 3", Array("abc".utf8)) == "ok 3\n")
    check(run("append \"my file\" 2", Array("de".utf8)) == "ok 2\n")
    check(run("write \"my file\" 1 1", [0x5a]) == "ok 1\n")
    check(run("cat \"my file\"") == "aZcde")
    check(run("put c 9 cbf43926", Array("123456789".utf8)) == "ok 9\n")
    check(run("put c 9 cbf43927", Array("123456789".utf8)) == "error corrupt\n")
    check(run("put c 5", [1]) == "error invalid-argument\n")
    check(run("truncate c 0x4") == "ok\n" && run("cat c") == "1234")
    check(run("mv c ../e") == "ok\n" && run("ls") == "- 5 my file\n")
    check(run("stat /data/e").hasPrefix("kind=file size=4 "))
    check(run("stat /data/e").contains("modified=2023-11-14T22:13:20"))
    check(run("df /data").hasPrefix("/data total=") && run("df").contains("/boot total=705 free=0"))
    check(run("rm /data/e") == "ok\n" && run("rm /data/e") == "error not-found\n")
    check(run("sync") == "ok\n" && run("bogus x") == "error unsupported\n" && run("help").hasPrefix("ls"))
    check(run("read x -1 2") == "error invalid-argument\n" && run("truncate c 99999999999999999999") == "error invalid-argument\n")
    check(run("cat \"open") == "error invalid-argument\n")

    // Paging.
    for i in 0..<20 { _ = ns.writeFile(keep("/data/d/entry\(i)"), keep("z")) }
    var seen = 0, cmd = "ls"
    let small = bytes(200)
    while true {
        let r = sh.run(keep(cmd), into: small)
        let lines = string(Bytes.frozen(small, r.count)).split(separator: "\n")
        seen += lines.filter { $0.hasPrefix("-") }.count
        guard let last = lines.last, last.hasPrefix("more ") else { break }
        cmd = "ls . " + last.dropFirst(5)
    }
    check(seen == 21)

    // Stream framing with binary content.
    var input = VolumeConsoleInput<Disk>(memory: bytes(4096))!
    let bin: [UInt8] = [0, 10, 13, 255, 10]
    let stream = Array("put /data/bin 5\n".utf8) + bin + Array("read /data/bin 0 5\r\npwd\r\n".utf8)
    var replies: [[UInt8]] = []
    for ch in stream where input.feed(ch) {
        let r = sh.run(input, into: out)
        replies.append(array(Bytes.frozen(out, r.count)))
    }
    check(replies == [Array("ok 5\n".utf8), bin, Array("/data/d\n".utf8)])
    var got = false
    for ch in Array("put /data/q 5000\n".utf8) + [UInt8](repeating: 65, count: 5000) { got = input.feed(ch) }
    check(got && sh.run(input, into: out).status == .tooLarge)

    sh.statusLines = true
    check(run("cat /boot/top.txt") == "ok 3\nabc" && run("cat /nope") == "error not-found\n")
}

@main struct VolumeTests {
    static func main() {
        testBasics(); testFormat()
        testNames(formatted()); testData(formatted()); testTree(formatted())
        testPerformance(); testState(formatted()); testCrashOrder(); testFaults()
        testMalformed(); testFAT12(); testFullRoot(); testLargeSectors()
        testContainer(); testComposite()
        testArchive(); testNamespace(); testSelfTestFailure(); testFirmware(); testConsole()

        let big = formatted(34 << 20, type: .fat32)
        check(Raw(big).l.type == .fat32)
        func reset() { check(VolumeFormat.format(big, scratch: bytes(65536)) == .ok) }
        testState(big); reset(); testData(big); reset(); testNames(big); reset()
        let other = big
        testTree(other)
        // The older reader agrees with what was written.
        var old = USBFATReader(device: other, scratch: bytes(1024))!
        let v = mount(other)
        put(v, v.root, "Interop Check.bin", pattern(3000))
        check(v.sync() == .ok)
        let e = old.find("interop check.bin")!
        let o = bytes(3000)
        check(old.read(e, into: o) == 3000 && array(o) == pattern(3000))
        print("volume tests: \(checksRun) checks passed")
    }
}
