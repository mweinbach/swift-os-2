import SwiftOSDriverCore

func crc(_ b: [UInt8]) -> Int { Int(Bytes.crc32(keep(b))) }
func raw(_ g: StorageGUID) -> [UInt8] { le64(g.low) + le64(g.high) }
func guid(_ s: String) -> StorageGUID { StorageGUID(text: keep(s))! }
func text(_ g: StorageGUID) -> String { rendered { g.write(&$0) } }

let root = guid("11111111-2222-3333-4444-555555555555")
let ctl = guid("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
let efi = guid("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
let basic = guid("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")

typealias Part = (type: StorageGUID, id: StorageGUID, first: Int, last: Int, flags: UInt64)

func table(_ parts: [Part]) -> [UInt8] {
    var t = [UInt8](repeating: 0, count: 16384)
    for (i, p) in parts.enumerated() {
        let e = raw(p.type) + raw(p.id) + le64(UInt64(p.first)) + le64(UInt64(p.last)) + le64(p.flags)
        t.replaceSubrange(i * 128..<(i * 128 + e.count), with: e)
    }
    return t
}

func header(at: Int, other: Int, tableAt: Int, n: Int, bs: Int, _ t: [UInt8]) -> [UInt8] {
    let span = 16384 / bs
    var h = Array("EFI PART".utf8) + le32(0x10000) + le32(92) + [UInt8](repeating: 0, count: 8)
    h += le64(UInt64(at)) + le64(UInt64(other)) + le64(UInt64(2 + span)) + le64(UInt64(n - 2 - span))
    h += [UInt8](repeating: 9, count: 16) + le64(UInt64(tableAt)) + le32(128) + le32(128) + le32(crc(t))
    putLE(&h, 16, crc(h))
    return h
}

func disk(_ parts: [Part], backup: [Part]? = nil, bs: Int = 512) -> VolumeRAMDisk {
    let d = VolumeRAMDisk(bytes(8 << 20), blockBytes: bs)!
    let n = Int(d.geometry.blocks), span = 16384 / bs
    func put(_ lba: Int, _ b: [UInt8]) { _ = Bytes.move(keep(b), into: d.memory, at: lba * bs) }
    d.memory[450] = 0xee; d.memory[510] = 0x55; d.memory[511] = 0xaa
    let a = table(parts), b = table(backup ?? parts)
    put(1, header(at: 1, other: n - 1, tableAt: 2, n: n, bs: bs, a)); put(2, a)
    put(n - 1, header(at: n - 1, other: 1, tableAt: n - 1 - span, n: n, bs: bs, b)); put(n - 1 - span, b)
    return d
}

func find(_ d: VolumeRAMDisk, _ r: StorageGUID = root, _ c: StorageGUID = ctl) -> (InstallLayout?, InstallProblem) {
    var d = d, p = InstallProblem.none
    let l = InstallLayout.find(&d, root: r, control: c, scratch: bytes(InstallLayout.scratchBytes(blockBytes: d.geometry.blockBytes)), problem: &p)
    return (l, p)
}

func good(_ bs: Int = 512) -> [Part] {
    let k = 4096 / bs
    return [(efi, StorageGUID(low: 1, high: 1), 64 * k, 128 * k - 1, 0),
            (InstallLayout.controlType, ctl, 128 * k, 192 * k - 1, 0),
            (InstallLayout.dataType, root, 192 * k, 1536 * k - 1, 0),
            (InstallLayout.reserveType, StorageGUID(low: 2, high: 2), 1536 * k, 2000 * k - 1, 0)]
}

func testGUID() {
    let s = "6be30fe9-55da-4531-a429-82274fa59ba7"
    check(guid(s) == InstallLayout.dataType && text(InstallLayout.dataType) == s)
    check(raw(InstallLayout.dataType) == hexBytes("e90fe36bda553145a42982274fa59ba7"))
    check(text(InstallLayout.controlType) == "6e2edb02-323a-48e0-a89c-549ec03de0bb")
    check(text(InstallLayout.reserveType) == "0fdade21-1f75-45b1-9b85-5349b6e75472")
    check(guid("C12A7328-F81F-11D2-BA4B-00A0C93EC93B") == efi && efi.low == 0x11d2_f81f_c12a_7328)
    for bad in ["", "6be30fe9", s + "0", "6be30fe9x55da-4531-a429-82274fa59ba7", "gbe30fe9-55da-4531-a429-82274fa59ba7",
                "00000000-0000-0000-0000-000000000000"] {
        check(StorageGUID(text: keep(bad)) == nil, bad)
    }
}

func testLayout() {
    for bs in [512, 4096] {
        let (l, p) = find(disk(good(bs), bs: bs))
        check(p == .none && l != nil)
        let k = UInt64(4096 / bs), x = l!
        check(x.data == StorageExtent(start: 192 * k, blocks: 1344 * k) && x.control == StorageExtent(start: 128 * k, blocks: 64 * k))
        check(x.system.start == 64 * k && x.reserve.start == 1536 * k && x.root == root)
        let f = x.fence
        check(f.allows(x.data.start, x.data.blocks) && f.allows(x.control.start, 1))
        check(!f.allows(0, 1) && !f.allows(x.system.start, 1) && !f.allows(x.reserve.start, 1))
        check(!f.allows(x.control.start, x.control.blocks + 1), "no write spans both")
        check(!f.allows(x.data.start + x.data.blocks - 1, 2) && !f.allows(x.data.start, 0) && !f.allows(.max, 1))
    }
    check(InstallLayout().fence.isEmpty && !StorageFence().allows(0, 1))

    func problem(_ edit: (inout [Part]) -> Void) -> InstallProblem { var p = good(); edit(&p); return find(disk(p)).1 }
    check(problem { $0[2].type = basic } == .kind)
    check(problem { $0[1].type = InstallLayout.dataType } == .kind)
    check(problem { $0[2].id = StorageGUID(low: 5, high: 5) } == .missing)
    check(problem { $0[3].id = root } == .duplicate)
    check(problem { $0[2].flags = 1 } == .locked)
    check(problem { $0[2].flags = 1 << 60 } == .locked)
    check(problem { $0[3].first = $0[2].last } == .overlap)
    check(problem { $0[0].last = $0[1].first } == .overlap)
    check(problem { $0[2].last = $0[2].first + 100 } == .size)
    check(problem { $0[1].last = $0[1].first + 3 } == .size)
    check(problem { $0[3].last = 1 << 20 } == .table)
    check(problem { $0[3].last = $0[3].first - 1 } == .table)

    let d = disk(good())
    check(find(d, ctl, root).1 == .kind && find(d, root, root).0 == nil && find(d, StorageGUID(), ctl).0 == nil)
    var other = good(); other[3].last -= 1
    check(find(disk(good(), backup: other)).1 == .copies)
    d.memory[(16384 - 1) * 512 + 20] ^= 1
    check(find(d).1 == .copies)
    d.memory[(16384 - 1) * 512 + 20] ^= 1
    d.memory[2 * 512 + 300] ^= 1
    check(find(d).0 == nil)
    d.memory[2 * 512 + 300] ^= 1
    d.memory[466] = 0x0c
    check(find(d).1 == .table, "hybrid tables are refused")
    d.memory[466] = 0
    check(find(d).1 == .none)
    d.memory[512 + 30] ^= 1
    check(find(d).1 == .table)
}

func testRecord() {
    var r = InstallRecord(root: root)
    r.sequence = 3; r.boot = 2; r.state = .up; r.epoch = 1_798_850_000; r.counter = 17000
    let b = bytes(512)
    check(r.encode(into: b) && InstallRecord(Bytes.frozen(b)) == r)
    let body = "SWCTRL1\nseq 3\nroot 11111111-2222-3333-4444-555555555555\nboot 2\nstate up\nepoch 1798850000\nrtc 17000\n"
    let c = String(crc(Array(body.utf8)), radix: 16)
    check(string(Bytes.frozen(b, body.count + 13)) == body + "crc " + String(repeating: "0", count: 8 - c.count) + c + "\n")
    b[20] ^= 1
    check(InstallRecord(Bytes.frozen(b)) == nil && InstallRecord(keep([UInt8](repeating: 0, count: 512))) == nil)
    check(InstallRecord(keep(body)) == nil)

    for bs in [512, 4096] {
        var d = VolumeRAMDisk(bytes(16384), blockBytes: bs)!
        let s = bytes(bs)
        check(InstallRecord.read(&d, root: root, scratch: s) == nil)
        var w = InstallRecord(root: root)
        check(w.store(&d, scratch: s) == .success && w.sequence == 1)
        w.boot = 1; w.state = .up
        check(w.store(&d, scratch: s) == .success && InstallRecord.read(&d, root: root, scratch: s) == w)
        check(InstallRecord.read(&d, root: ctl, scratch: s) == nil)
        d.memory[12] ^= 0xff
        check(InstallRecord.read(&d, root: root, scratch: s)?.sequence == 1, "falls back to the older copy")
    }
    var ro = VolumeRAMDisk(bytes(16384), readOnly: true)!
    var w = InstallRecord(root: root)
    check(w.store(&ro, scratch: bytes(512)) == .denied && w.sequence == 0)

    check(r.time(counter: 17100) == 1_798_850_100)
    check(r.time(counter: 5) == 1_798_850_000 && r.time(counter: 0) == 1_798_850_000)
    check(InstallRecord().time(counter: 100) == 0)
}

func testShell() {
    var l = ShellLine(memory: bytes(ShellLine.memoryBytes))!
    func type(_ s: String) { for c in s.utf8 { check(l.feed(.character, c) == .added(c)) } }
    check(l.feed(.backspace) == .none && l.feed(.up) == .none && l.feed(.left) == .none)
    type("  ls /data ")
    check(l.feed(.enter) == .submit && string(l.submitted) == "ls /data" && l.count == 0)
    type("pwd"); _ = l.feed(.enter)
    type("pwd"); _ = l.feed(.enter)
    check(l.feed(.up) == .replaced(0) && string(l.text) == "pwd")
    check(l.feed(.up) == .replaced(3) && string(l.text) == "ls /data" && l.feed(.up) == .none)
    check(l.feed(.down) == .replaced(8) && l.feed(.down) == .replaced(3) && l.count == 0)
    type("cat one two  ")
    check(l.feed(.character, 23) == .erased(5) && string(l.text) == "cat one ")
    check(l.feed(.backspace) == .erased(1) && l.feed(.escape) == .erased(7) && l.feed(.character, 3) == .none)
    check(l.feed(.character, 12) == .clearScreen && l.feed(.character, 1) == .none)
    for _ in 0..<ShellLine.width { _ = l.feed(.character, 97) }
    check(l.feed(.character, 97) == .none)
    _ = l.feed(.enter)
    for i in 0..<40 { type("c\(i)"); _ = l.feed(.enter) }
    for _ in 0..<ShellLine.depth { _ = l.feed(.up) }
    check(string(l.text) == "c8" && l.feed(.up) == .none)

    let t = keep("a\nb\nc\n")
    check(string(Bytes.rest(t, from: ShellLine.tail(t, lines: 2))) == "b\nc\n" && ShellLine.tail(t, lines: 9) == 0)
    check(rendered { VolumeTime.write(1_798_848_000, to: &$0) } == "2027-01-02 00:00:00 UTC")

    var w = TextWriter(storage: bytes(200))
    for i in 0..<20 { w.text("line "); w.decimal(UInt64(i + 10)); w.byte(10) }
    let before = w.count
    let cut = w.compact(head: 10, tail: 20, marker: "...\n")
    check(cut == before - w.count && string(w.written) == "line 10\nline 11\n...\nline 28\nline 29\n")
    check(w.compact(head: 100, tail: 100, marker: "x") == 0)
}

func testStore() {
    let d = VolumeRAMDisk(bytes(4 << 20))!
    check(VolumeFormat.format(d, scratch: bytes(65536)) == .ok)
    let ns = VolumeNamespace<VolumeRAMDisk>(memory: bytes(VolumeNamespace<VolumeRAMDisk>.memoryBytes()))!
    check(ns.mount("data", device: d, memory: bytes(128 << 10), options: VolumeFATOptions(writable: true)) == .ok)
    var c = VolumeConsole(ns, memory: bytes(VolumeConsole<VolumeRAMDisk>.memoryBytes))!
    let o = bytes(4096)
    check(c.run("cd /data", into: o).status == .ok && string(c.directory) == "/data")
    check(c.run("store note hello there  world", into: o).status == .ok)
    check(c.run("store", into: o).status == .invalidArgument)
    let n = ns.readFile("/data/note", into: o).value!
    check(string(Bytes.frozen(o, n)) == "hello there  world\n")

    let p = UnsafeMutablePointer<VolumeRAMDisk>.allocate(capacity: 1)
    p.initialize(to: d)
    let e = VolumeEitherDisk<VolumeRAMDisk, VolumeSharedDisk<VolumeRAMDisk>>.first(p)
    check(VolumeTime.parse(keep("2027-01-02 00:00")) == 1798848000 && VolumeTime.parse(keep("2027-01-02T00:00:05")) == 1798848005)
    check(VolumeTime.parse(keep("1798848000")) == 1798848000)
    for bad in ["", "12", "2027-02-30 00:00", "2027-01-02 24:00", "1999-01-01 00:00", "2027/01/02 00:00"] {
        check(VolumeTime.parse(keep(bad)) == nil, bad)
    }
    check(e.geometry == d.geometry && e.read(0, into: Bytes.part(o, 0, 512)) == .success && o[510] == 0x55)
}

@main
struct InstallTests {
    static func main() {
        testGUID(); testLayout(); testRecord(); testShell(); testStore()
        print("install tests: \(checksRun) checks passed")
    }
}
