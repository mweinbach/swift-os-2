import SwiftOSDriverCore

// MARK: - Helpers and stand-ins

func fastClock() -> MockClock { let c = MockClock(); c.step = 20_000; return c }
func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
func put(_ a: inout [UInt8], _ o: Int, _ v: [UInt8]) { a.replaceSubrange(o..<(o + v.count), with: v) }
func text(_ n: HardwareName) -> String { String(decoding: (0..<Int(n.count)).map { n.byte(at: $0) }, as: UTF8.self) }
func pcm16(_ s: [Int16]) -> [UInt8] { s.flatMap { le(UInt64(UInt16(bitPattern: $0)), 2) } }
func samples16(_ b: [UInt8]) -> [Int16] { stride(from: 0, to: b.count, by: 2).map { Int16(truncatingIfNeeded: getLE(b, $0, 2)) } }

final class Engine: PCMEngine {
    var log: [String] = []
    var ring: DMABuffer?
    var period = 0, pos = 0
    var prepareStatus = DriverStatus.success, triggerStatus = DriverStatus.success
    func prepare(_ f: AudioFormat, capture: Bool, ring: DMABuffer, period: Int) -> DriverStatus {
        self.ring = ring; self.period = period; pos = 0; return prepareStatus
    }
    func trigger(_ run: Bool) -> DriverStatus { log.append(run ? "run" : "halt"); return triggerStatus }
    func position() -> Int { pos }
}

final class Codec: AudioCodec {
    var muted: [Bool] = []
    var gain: UInt8?
    var muteStatus = DriverStatus.success, gainStatus = DriverStatus.unsupported
    func configure(_ f: AudioFormat, capture: Bool) -> DriverStatus { .success }
    func setMuted(_ m: Bool, capture: Bool) -> DriverStatus { muted.append(m); return muteStatus }
    func setGain(percent: UInt8, capture: Bool) -> DriverStatus { gain = percent; return gainStatus }
    func endpoint(_ i: Int) -> AudioEndpoint? { i == 0 ? AudioEndpoint(.speaker, capture: false) : nil }
}

struct Light: BacklightDriver {
    var maximum: UInt32 = 1000
    var level: UInt32 = 0
    mutating func set(_ level: UInt32) -> DriverStatus { self.level = level; return .success }
}

final class Scanout: ScanoutEngine {
    var layerLimit = 2
    var enableStatus = DriverStatus.success, checkStatus = DriverStatus.success, commitStatus = DriverStatus.success
    var committed: [UInt64] = []
    var shown: UInt64 = 0
    func supports(_ f: SurfaceFormat) -> Bool { f != .rgb565 }
    func enable(_ t: VideoTiming) -> DriverStatus { enableStatus }
    func disable() -> DriverStatus { .success }
    func check(_ layers: UnsafeBufferPointer<ScanoutLayer>) -> DriverStatus { checkStatus }
    func commit(_ layers: UnsafeBufferPointer<ScanoutLayer>, fence: UInt64) -> DriverStatus {
        if commitStatus == .success { committed.append(fence) }
        return commitStatus
    }
    func presented() -> UInt64 { shown }
}

func withLayers<R>(_ l: [ScanoutLayer], _ body: (UnsafeBufferPointer<ScanoutLayer>) -> R) -> R { l.withUnsafeBufferPointer(body) }

func seal(_ e: inout [UInt8]) {
    for o in stride(from: 0, to: e.count, by: 128) {
        e[o + 127] = 0 &- e[o..<(o + 127)].reduce(0, &+)
    }
}

/// CEA-861 1920x1080 at 60 Hz, 527x296 mm, both syncs positive.
let cea1080 = hexBytes("023a 801871 382d40 582c45 00 0f2821 0000 1e")

func makeEDID(_ descriptors: [[UInt8]], extensions: [[UInt8]] = []) -> [UInt8] {
    var e = zeros(128)
    put(&e, 0, hexBytes("00ffffffffffff00 10ac 3412 00000000 011e 0104 b5 34 20"))
    for (i, d) in descriptors.enumerated() { put(&e, 54 + i * 18, d) }
    e[126] = UInt8(extensions.count)
    for x in extensions { e += x + zeros(128 - x.count) }
    seal(&e)
    return e
}

func displayDescriptor(_ tag: UInt8, _ body: [UInt8], flags: UInt8 = 0) -> [UInt8] {
    let d = [0, 0, 0, tag, flags] + body
    return d + [UInt8](repeating: 0x20, count: 18 - d.count)
}

func describe(_ e: [UInt8], room: Int = 16) -> DisplayDescription? {
    DisplayDescription(edid: keep(e), storage: storage(room))
}

/// DisplayID timing; every field but the clock is stored minus one.
func displayIDTiming(clock: Int, h: [Int], v: [Int], hPos: Bool, vPos: Bool) -> [UInt8] {
    func f(_ x: Int, _ flag: Bool = false) -> [UInt8] { le16((x - 1) | (flag ? 0x8000 : 0)) }
    return le(UInt64(clock - 1), 3) + [0x80] + f(h[0]) + f(h[1]) + f(h[2], hPos) + f(h[3])
        + f(v[0]) + f(v[1]) + f(v[2], vPos) + f(v[3])
}

/// Report descriptor of an ITE 048d:83db laptop keyboard.
let keyboardHID: [UInt8] = [
    0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x85, 0x32, 0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7, 0x15, 0x00,
    0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02, 0x95, 0x01, 0x75, 0x08, 0x81, 0x03, 0x95, 0x05,
    0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02, 0x95, 0x01, 0x75, 0x03, 0x91, 0x03,
    0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0xe7, 0x05, 0x07, 0x19, 0x00, 0x29, 0xe7, 0x81, 0x00,
    0xc0, 0x05, 0x0c, 0x09, 0x01, 0xa1, 0x01, 0x85, 0x33, 0x19, 0x00, 0x2a, 0x3c, 0x02, 0x15, 0x00,
    0x26, 0x3c, 0x02, 0x75, 0x10, 0x95, 0x01, 0x81, 0x00, 0xc0, 0x05, 0x01, 0x09, 0x0c, 0xa1, 0x01,
    0x85, 0x34, 0x15, 0x00, 0x25, 0x01, 0x09, 0xc6, 0x95, 0x01, 0x75, 0x01, 0x81, 0x06, 0x75, 0x07,
    0x81, 0x03, 0xc0, 0x06, 0x83, 0xff, 0x09, 0x80, 0xa1, 0x01, 0x85, 0x5a, 0x09, 0x01, 0x15, 0x00,
    0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x10, 0xb1, 0x00, 0xc0,
]

let mouseBody = hexBytes("0901 a100 0509 1901 2903 1500 2501 9503 7501 8102 9501 7505 8101"
    + "0501 0930 0931 0938 1581 257f 7508 9503 8106 050c 0a3802 9501 8106 c0")
let mouseHID = hexBytes("0501 0902 a101") + mouseBody + [0xc0]

let fingerHID = hexBytes("050d 0922 a102 1500 2501 7501 9501 0942 8102 7507 8103"
    + "7508 250f 0951 8102 0501 26ff0f 7510 0930 8102 0931 8102 c0")
let touchHID = hexBytes("0501 0902 a101 8501") + mouseBody + [0xc0]
    + hexBytes("050d 0905 a101 8502") + fingerHID + fingerHID + [0xc0]
    + hexBytes("050d 090e a101 8503 0952 1500 250a 7508 9501 b102 c0")

func layout(_ d: [UInt8], room: Int = 64) -> HIDLayout? { HIDLayout(keep(d), storage: storage(room)) }
func decoder(_ d: [UInt8]) -> HIDDecoder { var a = arena(16384); return HIDDecoder(layout: layout(d)!, arena: &a)! }
func feed(_ d: inout HIDDecoder, _ r: [UInt8]) -> [InputSignal]? {
    guard withBytes(r, { d.feed($0) }) else { return nil }
    var out: [InputSignal] = []
    while let s = d.next() { out.append(s) }
    return out
}

final class HIDBus: I2CController {
    // Descriptor, layout, input, output, command and data registers.
    var desc = [30, 0x100, touchHID.count, 0x21, 0x24, 16, 0x25, 8, 0x22, 0x23, 0x06cb, 0xcfd8, 1, 0, 0].flatMap(le16)
    var writes: [[UInt8]] = []
    var input: [[UInt8]] = []
    var status = DriverStatus.success
    func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard address == 0x2c else { return .fault }
        guard status == .success else { return status }
        let w = Array(write)
        if read.count == 0 { writes.append(w); return .success }
        var r: [UInt8]
        if w.isEmpty { r = input.isEmpty ? [0xff, 0xff] : input.removeFirst() }
        else if w == [0x20, 0] { r = desc }
        else if w == [0x21, 0] { r = touchHID }
        else { return .fault }
        read.copyBytes(from: (r + zeros(read.count)).prefix(read.count))
        return .success
    }
}

final class Pins: GPIOController {
    var lineCount: UInt32 = 4
    var high: [Bool?] = [false, false, false, false]
    var log: [String] = []
    var writeStatus = DriverStatus.success
    func configure(line: UInt32, direction: PinDirection, pull: PinPull) -> DriverStatus {
        log.append("\(line) \(direction)"); return .success
    }
    func read(line: UInt32) -> Bool? { line < 4 ? high[Int(line)] : nil }
    func write(line: UInt32, high h: Bool) -> DriverStatus {
        log.append("\(line) \(h ? "high" : "low")")
        if writeStatus == .success { high[Int(line)] = h }
        return writeStatus
    }
    func configureInterrupt(line: UInt32, trigger: InterruptTrigger, enabled: Bool) -> DriverStatus { .unsupported }
}

struct Sleeper: SuspendParticipant {
    var log: [String] = []
    var failSuspend = -1, failResume = -1
    mutating func suspend(_ d: Int) -> DriverStatus {
        if d == failSuspend { return .busy }
        log.append("s\(d)"); return .success
    }
    mutating func resume(_ d: Int) -> DriverStatus {
        log.append("r\(d)"); return d == failResume ? .timedOut : .success
    }
}

final class RAMDisk: StorageDriver {
    let geometry: StorageGeometry
    var data: [UInt8]
    var ops: [(lba: UInt64, bytes: Int)] = []
    var flushes = 0
    var failAt: UInt64?
    init(blocks: Int = 128, blockBytes: Int = 512, maxBlocks: Int = 256, readOnly: Bool = false) {
        geometry = StorageGeometry(blockBytes: blockBytes, blocks: UInt64(blocks), maxBlocks: maxBlocks, readOnly: readOnly)!
        data = zeros(blocks * blockBytes)
    }
    func span(_ lba: UInt64, _ n: Int) -> Range<Int>? {
        guard geometry.check(lba, bytes: n) == .success, n / geometry.blockBytes <= geometry.maxBlocks else { return nil }
        ops.append((lba, n))
        let o = Int(lba) * geometry.blockBytes
        return o..<(o + n)
    }
    func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard lba != failAt, let s = span(lba, out.count) else { return .fault }
        out.copyBytes(from: data[s]); return .success
    }
    func write(_ lba: UInt64, from d: UnsafeRawBufferPointer) -> DriverStatus {
        guard lba != failAt, let s = span(lba, d.count) else { return .fault }
        data.replaceSubrange(s, with: d); return .success
    }
    func flush() -> DriverStatus { flushes += 1; return .success }
}

struct BasicDisk: StorageDriver {
    var geometry = StorageGeometry(blockBytes: 512, blocks: 8)!
    mutating func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus { .success }
    mutating func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus { .success }
    mutating func flush() -> DriverStatus { .success }
}

let crcTable: [UInt32] = (0..<256).map { i in (0..<8).reduce(UInt32(i)) { c, _ in c & 1 != 0 ? 0xedb8_8320 ^ (c >> 1) : c >> 1 } }
func crc32(_ b: [UInt8]) -> Int { Int(~b.reduce(UInt32.max) { crcTable[Int(($0 ^ UInt32($1)) & 0xff)] ^ ($0 >> 8) }) }

func mbr(_ d: RAMDisk, _ i: Int, type: UInt8, _ start: Int, _ n: Int) {
    put(&d.data, 510, [0x55, 0xaa])
    put(&d.data, 446 + i * 16 + 4, [type, 0, 0, 0] + le32(start) + le32(n))
}

let efiGUID = hexBytes("28732ac1 1ff8 d211 ba4b 00a0c93ec93b")
let dataGUID = hexBytes("a2a0d0eb e5b9 3344 87c0 68b6b72699c7")

func gptEntry(_ guid: [UInt8], _ first: UInt64, _ last: UInt64, _ name: String) -> [UInt8] {
    let e = guid + [UInt8](repeating: 7, count: 16) + le64(first) + le64(last) + le64(0) + name.utf16.flatMap { le16(Int($0)) }
    return e + zeros(128 - e.count)
}

func gptHeader(_ d: RAMDisk, at: Int, other: Int, table: Int, entries: [UInt8], count: Int = 128) {
    let bs = d.geometry.blockBytes, n = Int(d.geometry.blocks)
    var h = Array("EFI PART".utf8) + le32(0x10000) + le32(92) + zeros(8) + le64(UInt64(at)) + le64(UInt64(other))
    h += le64(UInt64(2 + 16384 / bs)) + le64(UInt64(n - 2 - 16384 / bs)) + zeros(16) + le64(UInt64(table))
    h += le32(count) + le32(128) + le32(crc32(entries))
    putLE(&h, 16, crc32(h))
    put(&d.data, at * bs, h)
    put(&d.data, table * bs, entries)
}

func gptDisk(blockBytes bs: Int = 512, _ parts: [[UInt8]]) -> RAMDisk {
    let d = RAMDisk(blocks: 256, blockBytes: bs)
    mbr(d, 0, type: 0xee, 1, 255)
    var e = zeros(128 * 128)
    for (i, p) in parts.enumerated() { put(&e, i * 128 * 3, p) }
    gptHeader(d, at: 1, other: 255, table: 2, entries: e)
    gptHeader(d, at: 255, other: 1, table: 255 - e.count / bs, entries: e)
    return d
}

func partitions(_ d: RAMDisk, room: Int = 16) -> (DriverStatus, [StoragePartition]) {
    var disk = d, list = FixedList<StoragePartition>(storage(room))
    let s = PartitionTable.read(&disk, scratch: bytes(d.geometry.blockBytes * 2), into: &list)
    return (s, (0..<list.count).map { list[$0] })
}

/// Like `MockRegs`, without counting every register access as a check.
final class Regs: RegisterAccess {
    var apertureByteCount: UInt64
    var words: [UInt64: UInt32] = [:]
    var onWrite: ((UInt64, UInt32) -> Void)?
    init(_ size: UInt64 = 0x10000) { apertureByteCount = size }
    subscript(_ o: UInt64) -> UInt32 { get { words[o] ?? 0 } set { words[o] = newValue } }
    func wide(_ o: UInt64) -> UInt64 { UInt64(self[o]) | UInt64(self[o + 4]) << 32 }
    func read32(_ o: UInt64) -> UInt32 { precondition(o % 4 == 0 && o + 4 <= apertureByteCount); return self[o] }
    func write32(_ v: UInt32, _ o: UInt64) {
        precondition(o % 4 == 0 && o + 4 <= apertureByteCount, "write outside aperture")
        words[o] = v; onWrite?(o, v)
    }
    func barrier() {}
    func relax() {}
}

/// A small NVMe controller with one namespace.
final class NVMeModel {
    let regs = Regs(0x2000)
    let memory = dma(20480, at: 0x1_8000_0000)
    let bounce = dma(65536, at: 0x9000_0000)
    var disk = zeros(512 * 1024)
    var mdts: UInt8 = 0, shift: UInt8 = 9, metadata: UInt8 = 0
    var status: UInt32 = 0, mute = false, wrongID = false, fatal = false
    var log: [(op: Int, ns: Int)] = []
    struct Queue { var sq: UInt64 = 0, cq: UInt64 = 0, depth = 0, tail = 0, head = 0, phase: UInt32 = 1 }
    var queues = [Queue(), Queue()]

    init() {
        regs[0] = 0x0100_0007 // eight entries, 500 ms timeout
        regs[4] = 0x21 // NVM command set, 8-byte doorbell stride
        regs[0x14] = 1; regs[0x1c] = 1
        regs.onWrite = { [unowned self] in self.wrote($0, $1) }
    }

    func open(writable: Bool = false) -> NVMeDisk<Regs, MockClock>? {
        NVMeDisk(regs: regs, clock: fastClock(), memory: memory, bounce: bounce, writable: writable)
    }

    func at(_ a: UInt64, _ n: Int) -> UnsafeMutableRawBufferPointer {
        for b in [memory, bounce] where a >= b.device && a + UInt64(n) <= b.device + b.length {
            return UnsafeMutableRawBufferPointer(rebasing: b.cpu[Int(a - b.device)..<(Int(a - b.device) + n)])
        }
        fatalError("DMA outside memory at \(a)")
    }
    func get(_ a: UInt64, _ n: Int) -> [UInt8] { Array(at(a, n)) }
    func addr(_ c: [UInt8], _ o: Int) -> UInt64 { UInt64(getLE(c, o, 8)) }

    func payload(_ c: [UInt8], _ n: Int) -> [UnsafeMutableRawBufferPointer] {
        let p1 = addr(c, 24), p2 = addr(c, 32)
        let first = min(n, 4096 - Int(p1 & 0xfff))
        var out = [at(p1, first)], left = n - first, i = 0
        let pages = (left + 4095) / 4096
        while left > 0 {
            let k = min(left, 4096)
            out.append(at(pages == 1 ? p2 : addr(get(p2 + UInt64(i * 8), 8), 0), k))
            left -= k; i += 1
        }
        return out
    }

    func wrote(_ o: UInt64, _ v: UInt32) {
        if o == 0x14 {
            if v & 1 == 0 { regs[0x1c] = 0; return }
            if v & 0xc000 == 0x4000 { regs[0x1c] = 9; return }
            precondition(v == 0x0046_0001, "CC")
            let aqa = Int(regs[0x24])
            precondition(aqa & 0xfff == aqa >> 16 && regs.wide(0x28) & 0xfff == 0 && regs.wide(0x30) & 0xfff == 0)
            queues = [Queue(sq: regs.wide(0x28), cq: regs.wide(0x30), depth: (aqa & 0xfff) + 1), Queue()]
            regs[0x1c] = fatal ? 2 : 1
        } else if o >= 0x1000 {
            let bell = Int((o - 0x1000) / 8), q = bell / 2
            if bell % 2 == 1 { return }
            while queues[q].tail != Int(v) {
                let c = get(queues[q].sq + UInt64(queues[q].tail * 64), 64)
                queues[q].tail = (queues[q].tail + 1) % queues[q].depth
                execute(q, c)
            }
        }
    }

    func execute(_ q: Int, _ c: [UInt8]) {
        let op = Int(c[0]), c10 = getLE(c, 40), c11 = getLE(c, 44), c12 = getLE(c, 48)
        log.append((op, getLE(c, 4)))
        if mute { return }
        var st = status
        func store(_ b: [UInt8]) {
            var o = 0
            for p in payload(c, b.count) { p.copyBytes(from: b[o..<(o + p.count)]); o += p.count }
        }
        switch (q, op) {
        case (0, 6) where c10 == 1:
            var id = zeros(4096)
            put(&id, 24, Array("MOCK SSD 9000".utf8) + [UInt8](repeating: 0x20, count: 27))
            id[77] = mdts; store(id)
        case (0, 6) where c10 == 0:
            var id = zeros(4096)
            put(&id, 0, le64(UInt64(disk.count >> Int(shift))))
            id[26] = 1; put(&id, 128, [0, 0, 12, 0, metadata, 0, shift, 0]); store(id)
        case (0, 5):
            precondition(c10 & 0xffff == 1 && c11 & 1 == 1 && addr(c, 24) & 0xfff == 0)
            queues[1].cq = addr(c, 24)
        case (0, 1):
            precondition(c10 & 0xffff == 1 && c11 == 0x1_0001 && queues[1].cq != 0 && addr(c, 24) & 0xfff == 0)
            queues[1].sq = addr(c, 24); queues[1].depth = (c10 >> 16) + 1
        case (0, 2) where c10 == 127 << 16 | 2:
            var l = zeros(512)
            put(&l, 0, [4] + le16(313) + [90, 10, 7]); put(&l, 160, le64(3)); store(l)
        case (1, 0): break
        case (1, 1), (1, 2):
            let o = (c10 | c11 << 32) << Int(shift), n = (c12 + 1) << Int(shift)
            if op == 2 { store(Array(disk[o..<(o + n)])) }
            else if st == 0 { put(&disk, o, payload(c, n).flatMap { Array($0) }) }
        default: st = 1
        }
        let e = zeros(12) + le32((getLE(c, 2, 2) + (wrongID ? 1 : 0)) | Int(queues[q].phase | st << 1) << 16)
        at(queues[q].cq + UInt64(queues[q].head * 16), 16).copyBytes(from: e)
        queues[q].head = (queues[q].head + 1) % queues[q].depth
        if queues[q].head == 0 { queues[q].phase ^= 1 }
    }
}

let usbDevice = hexBytes("1201 0002 00 00 00 40 0912 0100 0001 01 02 03 01")
let usbConfig = hexBytes("0902 2000 01 01 00 80 32 0904 00 00 02 08 06 50 00 0705 81 02 0002 00 0705 02 02 0012 00")

final class UCSI: UCSITransport {
    var box: [UInt8]
    var commands: [UInt64] = []
    var sizes = Set<Int>()
    var cci = 0, changed = 0, fail = 0, mute = false
    var ports = [zeros(19), zeros(19)]
    init(version: Int = 0x120) { box = le16(version) + zeros(526) }
    func read(into out: UnsafeMutableRawBufferPointer) -> Int? {
        putLE(&box, 4, cci | changed << 1)
        out.copyBytes(from: box); return box.count
    }
    func write(_ m: UnsafeRawBufferPointer) -> DriverStatus {
        let c = UInt64(getLE(Array(m), 8, 8)), op = Int(c & 0xff)
        commands.append(c); sizes.insert(m.count)
        if mute { cci = 0; return .success }
        var reply: [UInt8] = []
        switch op {
        case 1: cci = 1 << 27; return .success
        case 4:
            if c & 1 << 16 != 0 { changed = 0 }
            cci = 1 << 29; return .success
        case 6: reply = zeros(4) + [2] + zeros(11)
        case 0x12: reply = ports[Int((c >> 16) & 0x7f) - 1]
        default: break
        }
        put(&box, 16, reply)
        cci = 1 << 31 | fail | reply.count << 8
        return .success
    }
}

@main
struct PeripheralTests {
    static func main() {
        audio(); stream(); surfaces(); edid(); displayPort()
        scanout(); hidLayout(); hidDecoding(); hidOverI2C(); switches()
        battery(); power(); storageWindows(); partitionTables(); nvmeCommands()
        nvmeDisk(); nvmeFence(); usbDescriptors(); gadget(); ucsi(); dwc3()
        print("peripheral tests: \(checksRun) checks passed")
    }

    // MARK: Audio

    static let stereo = AudioFormat(sampleRate: 48000, channels: 2, bitsPerSample: 16)!
    static let mono8k = AudioFormat(sampleRate: 8000, channels: 1, bitsPerSample: 16)!

    static func audio() {
        let wide = AudioFormat(sampleRate: 44100, channels: 2, bitsPerSample: 24)!
        check(stereo.frameBytes == 4 && wide.frameBytes == 8)
        check(stereo.frames(milliseconds: 10) == 480 && wide.frames(milliseconds: 10) == 441)

        var ends = [AudioEndpoint(.display, capture: false), AudioEndpoint(.speaker, capture: false),
                    AudioEndpoint(.microphone, capture: true, channels: 1),
                    AudioEndpoint(.headphone, capture: false, connected: false)]
        func pick(_ capture: Bool) -> Int? { ends.withUnsafeBufferPointer { AudioEndpoint.preferred($0, capture: capture) } }
        check(pick(false) == 1 && pick(true) == 2)
        ends[3].connected = true
        check(pick(false) == 3)
        ends[2].connected = false
        check(pick(true) == nil)

        check(AudioGain.q15(percent: 0) == 0 && AudioGain.q15(percent: 100) == 32768 && AudioGain.q15(percent: 200) == 32768)
        check(AudioGain.q15(percent: 75) == 8192 && AudioGain.q15(percent: 50) == 2048, "12 dB per quarter")
        check((1...100).allSatisfy { AudioGain.q15(percent: $0) > AudioGain.q15(percent: $0 - 1) })
        var s = pcm16([1000, -1000, 32767, -32768]) + [0x55]
        withMutableBytes(&s) { AudioGain.apply(16384, to: $0, stereo) }
        check(samples16(Array(s[..<8])) == [500, -500, 16383, -16384] && s[8] == 0x55)
        var w = le(UInt64(UInt32(bitPattern: -400_000)), 4) + le32(400_000)
        withMutableBytes(&w) { AudioGain.apply(8192, to: $0, wide) }
        check(Int32(truncatingIfNeeded: getLE(w, 0)) == -100_000 && getLE(w, 4) == 100_000)
        withMutableBytes(&w) { AudioGain.apply(99999, to: $0, wide) }
        check(getLE(w, 4) == 100_000, "gain never amplifies")

        let b = dma(16)
        check(PCMRing(b, format: stereo, periodFrames: 0, capture: false) == nil)
        check(PCMRing(b, format: stereo, periodFrames: 4, capture: false) == nil, "one period")
        check(PCMRing(dma(20), format: stereo, periodFrames: 2, capture: false) == nil)
        b.cpu[3] = 9
        var r = PCMRing(b, format: stereo, periodFrames: 2, capture: false)!
        check(r.period == 8 && r.size == 16 && b.cpu[3] == 0)
        let a = pcm16([100, 200, 300, 400, 500, 600])
        check(r.write(keep(a + [1]), stereo) == 12 && r.filled == 12, "whole frames only")
        check(r.read(into: bytes(4)) == 0)
        r.advance(to: 8); r.advance(to: 16); r.advance(to: -1)
        check(r.hardware == 8 && r.filled == 4)
        check(r.write(keep(a + a), gain: 16384, stereo) == 12 && r.filled == 16)
        check(samples16(array(b.cpu)) == [150, 200, 250, 300, 500, 600, 50, 100], "wraps with gain")
        r.advance(to: 4)
        check(r.hardware == 20 && r.filled == 4 && r.glitches == 0)
        r.advance(to: 12)
        check(r.glitches == 1 && r.filled == 0 && array(b.cpu) == zeros(16), "underrun silences")

        var c = PCMRing(b, format: stereo, periodFrames: 2, capture: true)!
        b.cpu.copyBytes(from: (0..<16).map { UInt8($0) })
        let out = bytes(32)
        check(c.write(keep(a), stereo) == 0 && c.read(into: out) == 0)
        c.advance(to: 12)
        check(c.read(into: out) == 12 && out[11] == 11)
        c.advance(to: 4)
        check(c.read(into: out) == 8 && Array(out[..<8]) == [12, 13, 14, 15, 0, 1, 2, 3])
        c.advance(to: 0); c.advance(to: 8)
        check(c.glitches == 1 && c.filled == 16)
        check(c.read(into: out) == 16 && out[0] == 8, "overrun keeps the newest")
    }

    static func stream() {
        let e = Engine(), c = Codec()
        var s = PCMStream(engine: e, codec: c, buffer: dma(1000))
        let tone = keep(pcm16([Int16](repeating: 1000, count: 80)))
        check(s.start() == .notReady && s.write(tone) == 0 && s.stop() == .success)
        check(s.configure(stereo, capture: false) == .exhausted)
        e.prepareStatus = .fault
        check(s.configure(mono8k, capture: false) == .fault && s.ring == nil)
        e.prepareStatus = .success
        check(s.configure(mono8k, capture: false) == .success)
        check(e.period == 160 && e.ring?.length == 960, "10 ms periods")
        check(s.write(tone) == 160)
        c.muteStatus = .fault
        check(s.start() == .fault && !s.running && e.log == ["run", "halt"])
        c.muteStatus = .success; e.triggerStatus = .busy
        check(s.start() == .busy && !s.running)
        e.triggerStatus = .success
        check(s.start() == .success && s.start() == .success && s.running && c.muted.last == false)
        check(e.log == ["run", "halt", "run", "run"])
        check(s.configure(mono8k, capture: false) == .busy)
        e.pos = 80
        check(s.setVolume(percent: 75) == .success && s.write(tone) == 160)
        check(s.ring?.filled == 240 && samples16(array(e.ring!.cpu))[80] == 250, "software gain")
        c.gainStatus = .success
        check(s.setVolume(percent: 150) == .success && c.gain == 100)
        _ = s.setVolume(percent: 75); _ = s.write(tone)
        check(samples16(array(e.ring!.cpu))[160] == 1000, "hardware gain")
        e.triggerStatus = .fault
        check(s.stop() == .fault && s.running)
        e.triggerStatus = .success
        check(s.stop() == .success && !s.running && c.muted.last == true && s.ring?.hardware == 0)

        check(s.configure(mono8k, capture: true) == .success)
        c.gainStatus = .unsupported
        _ = s.setVolume(percent: 75)
        check(s.start() == .success)
        e.ring!.cpu.copyBytes(from: tone)
        e.pos = 100
        let out = bytes(200)
        check(s.read(into: out) == 100 && samples16(array(out))[49] == 250 && out[100] == 0)
    }

    // MARK: Display

    static let hd = VideoTiming(pixelKHz: 148_500, width: 1920, height: 1080, h: (88, 44, 148), v: (4, 5, 36))

    static func surfaces() {
        check(SurfaceFormat.xrgb8888.fourCC == 0x3432_5258 && SurfaceFormat.rgb565.fourCC == 0x3631_4752)
        check(SurfaceFormat.argb8888.fourCC == 0x3432_5241 && SurfaceFormat.xrgb2101010.fourCC == 0x3033_5258)
        check(SurfaceFormat.rgb565.bytes == 2 && SurfaceFormat.argb8888.bytes == 4)
        check(SurfaceFormat.argb8888.hasAlpha && !SurfaceFormat.xrgb8888.hasAlpha)

        let r = SurfaceRect(10, 20, 30, 40)
        check(r.fits(40, 60) && !r.fits(39, 60) && !r.fits(40, 59))
        check(!SurfaceRect(-1, 0, 5, 5).fits(100, 100) && !SurfaceRect(0, 0, 0, 5).fits(100, 100))
        check(!SurfaceRect(.max, 0, .max, 5).fits(.max - 10, 100))
        check(r.union(SurfaceRect(0, 30, 20, 50)) == SurfaceRect(0, 20, 40, 60))
        check(r.union(SurfaceRect(500, 500, 0, 0)) == r && SurfaceRect(0, 0, -1, 3).union(r) == r)
        check(SurfaceRect(.min, 0, 1, 1).union(SurfaceRect(.max, 0, .max, 1)).width == .max)

        check(hd.hTotal == 2200 && hd.vTotal == 1125 && hd.milliHertz == 60000)
        check(hd.mode == DisplayOutputMode(width: 1920, height: 1080, refreshMilliHertz: 60000))
        check(hd.kilobitsPerSecond() == 3_564_000 && hd.kilobitsPerSecond(bpp: 30) == 4_455_000)
        var bad = hd; bad.hSync = 0
        check(!bad.isValid && bad.milliHertz == 0)

        var l = Light()
        check(l.set(percent: 50) == .success && l.level == 250)
        _ = l.set(percent: 1); check(l.level == 1, "never dark above zero")
        _ = l.set(percent: 250); check(l.level == 1000)
        _ = l.set(percent: 0); check(l.level == 0)
    }

    static func edid() {
        let name = displayDescriptor(0xfc, Array("PANEL 7\n".utf8))
        let range = displayDescriptor(0xfd, [48, 105, 30, 160, 60], flags: 2)
        // 1280x720 at 60 Hz with negative syncs.
        let cea720 = hexBytes("011d 007251 d01e20 6e2855 00 0f2821 0000 18")
        let cta = hexBytes("0203 0d 71 43 900401 e406 050174") + cea720 + cea1080
        let base = makeEDID([cea1080, name, range, cea1080], extensions: [cta])
        let d = describe(base)!
        check(d.vendor == 0x10ac && d.product == 0x1234 && d.bitsPerColor == 10)
        check(d.widthMM == 527 && d.heightMM == 296 && text(d.name) == "PANEL_7")
        check(d.minHertz == 48 && d.maxHertz == 360 && d.hasAudio && d.hasHDR)
        check(d.preferred == hd && d.timings.count == 2, "duplicates dropped")
        let t = d.timings[1]
        check(t.width == 1280 && t.height == 720 && t.milliHertz == 60000 && !t.hPositive && !t.vPositive)
        check(t.hFront == 110 && t.hSync == 40 && t.hBack == 220 && t.vBack == 20)
        check(describe(base, room: 1)?.timings.count == 1 && describe(base, room: 0)?.preferred == nil)

        // High bits of every field: 3840x2160, blanking 560x300, offsets 300/260 and 20/18.
        let big = le16(50000) + [0x00, 0x30, 0xf2, 0x70, 0x2c, 0x81, 44, 4, 0x42, 0x55, 0, 0, 0, 0, 0, 0x1a]
        let g = describe(makeEDID([big]))!
        check(g.widthMM == 520 && g.heightMM == 320, "falls back to centimeters")
        var want = VideoTiming(pixelKHz: 500_000, width: 3840, height: 2160, h: (300, 260, 0), v: (20, 18, 262))
        want.vPositive = false
        check(g.preferred == want)

        let qhd = displayIDTiming(clock: 24150, h: [2560, 160, 48, 32], v: [1440, 41, 3, 5], hPos: true, vPos: false)
        let uhd = displayIDTiming(clock: 533_250, h: [3840, 160, 48, 32], v: [2160, 62, 3, 5], hPos: false, vPos: true)
        let blocks: [UInt8] = [0x7f, 0, 2, 1, 2, 0x03, 1, 20] + qhd + [0x22, 0, 20] + uhd
        let x = describe(makeEDID([], extensions: [[0x70, 0x20, UInt8(blocks.count), 0, 0] + blocks]))!
        check(x.timings.count == 2 && x.timings[1].pixelKHz == 533_250 && x.timings[1].milliHertz == 59996)
        check(!x.timings[1].hPositive && x.timings[1].vPositive)
        want = VideoTiming(pixelKHz: 241_500, width: 2560, height: 1440, h: (48, 32, 80), v: (3, 5, 33))
        want.vPositive = false
        check(x.preferred == want)

        var old = base; old[19] = 3; seal(&old)
        check(describe(old)?.bitsPerColor == 8)

        for n in [0, 8, 127] { check(describe(Array(base[..<n])) == nil) }
        for (o, v) in [(0, 1), (18, 2)] as [(Int, UInt8)] { var e = base; e[o] = v; seal(&e); check(describe(e) == nil) }
        var e = base; e[10] ^= 1
        check(describe(e) == nil, "checksum")
        e = base; e[200] ^= 1
        check(describe(e)?.hasAudio == false && describe(e)?.timings.count == 1, "bad extension skipped")
        check(describe(Array(base[..<200]))?.timings.count == 1, "missing extension")

        var interlaced = cea1080; interlaced[17] |= 0x80
        var short = cea1080; short[3] = 10; short[4] = 0x70
        check(describe(makeEDID([interlaced, short]))?.preferred == nil)
        let narrow = displayIDTiming(clock: 100, h: [100, 10, 8, 8], v: [100, 10, 1, 1], hPos: true, vPos: true)
        for ext in [[0x70, 0x12, 23, 0, 0, 3, 0, 20] + narrow, [0x70, 0x12, 255, 0, 0, 3, 0, 255] + qhd,
                    [0x70, 0x12, 10, 0, 0, 3, 0, 20] + qhd, [2, 3, 200, 0], [2, 3, 8, 0, 0xff, 6], [2, 3, 127, 0, 0xe0]] {
            let m = describe(makeEDID([], extensions: [ext]))
            check(m != nil && m!.preferred == nil && !m!.hasHDR)
        }
    }

    static func displayPort() {
        let l = DisplayPortLink(dpcd: keep([0x14, 0x1e, 0x84]))!
        check(l == DisplayPortLink(rate: 810, lanes: 4) && l.capacity == 25_920_000)
        for b in [[0x14, 0x1e], [0x09, 0x0a, 4], [0x12, 0, 4], [0x12, 0x0a, 3]] as [[UInt8]] {
            check(DisplayPortLink(dpcd: keep(b)) == nil)
        }
        check(DisplayPortLink(rate: 162, lanes: 4).carries(hd) && !DisplayPortLink(rate: 270, lanes: 1).carries(hd))
        check(DisplayPortLink.choose(hd, limit: l) == DisplayPortLink(rate: 162, lanes: 4))
        check(DisplayPortLink.choose(hd, limit: DisplayPortLink(rate: 540, lanes: 2)) == DisplayPortLink(rate: 270, lanes: 2))
        check(DisplayPortLink.choose(hd, bpp: 30, limit: DisplayPortLink(rate: 270, lanes: 2)) == nil)
    }

    static func scanout() {
        let b = dma(8 * 4 * 6)
        check(ScanoutSurface(b, .xrgb8888, 8, 6, stride: 28) == nil && ScanoutSurface(b, .xrgb8888, 8, 7, stride: 32) == nil)
        check(ScanoutSurface(b, .xrgb8888, 0, 6, stride: 32) == nil && ScanoutSurface(b, .xrgb8888, 8, 6, stride: .max) == nil)
        let s = ScanoutSurface(b, .xrgb8888, 8, 6, stride: 32)!
        let l = ScanoutLayer(s)
        check(l.source == SurfaceRect(0, 0, 8, 6) && l.target == l.source && l.opacity == 255)

        let e = Scanout()
        var p = ScanoutPipeline(engine: e)
        func present(_ ls: [ScanoutLayer]) -> DriverStatus { withLayers(ls) { p.present($0) } }
        check(present([l]) == .notReady)
        var bad = hd; bad.pixelKHz = 0
        check(p.enable(bad) == .invalidArgument)
        e.enableStatus = .fault
        check(p.enable(hd) == .fault && p.timing == nil)
        e.enableStatus = .success
        check(p.enable(hd) == .success && p.timing == hd)
        check(present([l, l, l]) == .exhausted)
        check(present([ScanoutLayer(s, source: SurfaceRect(1, 0, 8, 6))]) == .invalidArgument)
        check(present([ScanoutLayer(s, target: SurfaceRect(1915, 0, 8, 6))]) == .invalidArgument)
        check(present([ScanoutLayer(ScanoutSurface(b, .rgb565, 8, 6, stride: 16)!)]) == .unsupported)
        e.checkStatus = .exhausted
        check(present([l]) == .exhausted)
        e.checkStatus = .success; e.commitStatus = .fault
        check(present([l]) == .fault && p.fences.pending == 0)
        e.commitStatus = .success
        check(present([l]) == .success && e.committed == [1])
        check(present([l]) == .busy && !p.poll())
        e.shown = 1
        check(present([l]) == .success && e.committed == [1, 2])
        check(p.disable() == .success && p.timing == nil && p.poll())

        let fb = dma(40 * 6, at: 0x9000_0000)
        var f = FirmwareFramebuffer(ScanoutSurface(fb, .xrgb8888, 8, 6, stride: 40)!, light: Light())
        let mode = DisplayOutputMode(width: 8, height: 6, refreshMilliHertz: 60000)
        check(f.outputCount == 1 && f.isConnected(output: 0) && !f.isConnected(output: 1))
        check(f.mode(output: 0, index: 0) == mode && f.mode(output: 0, index: 1) == nil)
        check(f.setMode(output: 0, mode) == .success && f.setMode(output: 0, hd.mode) == .unsupported)
        check(f.setBacklight(output: 0, percent: 100) == .success && f.light.level == 1000)
        check(f.setBacklight(output: 1, percent: 100) == .invalidArgument)
        check(f.enable(hd) == .unsupported && f.disable() == .unsupported && f.layerLimit == 1)
        var q = ScanoutPipeline(engine: f)
        check(q.enable(VideoTiming(pixelKHz: 1000, width: 8, height: 6, h: (1, 1, 1), v: (1, 1, 1))) == .success)
        for i in 0..<b.cpu.count { b.cpu[i] = UInt8(i + 1) }
        var dim = l; dim.opacity = 100
        check(withLayers([dim]) { q.present($0) } == .unsupported)
        check(withLayers([ScanoutLayer(s, target: SurfaceRect(0, 0, 4, 3))]) { q.present($0) } == .unsupported)
        check(withLayers([ScanoutLayer(s, source: SurfaceRect(2, 1, 3, 2))]) { q.present($0) } == .success && q.poll())
        var expect = zeros(240)
        for y in 1..<3 { for i in 8..<20 { expect[y * 40 + i] = UInt8(y * 32 + i + 1) } }
        check(array(fb.cpu) == expect, "copies only the damaged rows")
    }

    // MARK: Input

    static func hidLayout() {
        let k = layout(keyboardHID)!
        check(k.kind == .keyboard && k.numbered && !k.truncated && k.fields.count == 17)
        check(k.bytes(0x32) == 8 && k.bytes(0x32, .output) == 1 && k.bytes(0x33) == 2 && k.bytes(0x5a, .feature) == 16)
        check(k.bytes(0x5a) == 0)
        let keys = k.fields[k.find(0x7_0000)!]
        check(keys.array && keys.usageMax == 0x7_00e7 && keys.bit == 16 && keys.size == 8 && keys.count == 6)
        check(keys.maximum == 0xe7 && keys.page == 7, "one-byte maximum is unsigned")
        let led = k.fields[k.find(0x8_0002, .output)!]
        check(led.bit == 1 && led.size == 1 && !led.array && k.find(0x8_0002) == nil)
        check(k.find(0x7_00e0, after: k.find(0x7_00e0)!) == nil)
        check(k.fields[k.find(0x1_00c6)!].relative)

        let m = layout(mouseHID)!
        check(m.kind == .mouse && !m.numbered && m.bytes(0) == 5)
        let y = m.fields[m.find(0x1_0031)!]
        check(y.bit == 16 && y.minimum == -127 && y.maximum == 127 && y.relative)
        check(m.find(0xc_0238) != nil)
        check(y.value(keep([0, 0, 0xfb])) == -5 && y.value(keep([0, 0])) == nil && y.value(keep(zeros(5)), 1) == nil)

        // Push and pop, a long item, an extended usage, and an unaligned 12-bit field.
        let odd = layout(hexBytes("050d 0904 a101 fe0200 aabb 7503 9501 8101 a4 050c 0901 7508 8102 b4"
            + "15f0 257f 750c 0b30000100 8102 c0"))!
        check(odd.kind == .touchscreen && odd.fields.count == 2 && odd.fields[0].usage == 0xc_0001)
        let f = odd.fields[1]
        check(f.usage == 0x1_0030 && f.bit == 11 && f.minimum == -16)
        let r = bytes(3); r[1] = 0x07; r[2] = 0x80
        check(f.store(-3, r) && f.value(UnsafeRawBufferPointer(r)) == -3 && array(r) == [0, 0xef, 0xff])
        check(!f.store(1, bytes(2)))

        let t = layout(touchHID)!
        check(t.kind == .touchpad, "touchpad wins over its mouse emulation")
        let a = t.find(0xd_0042)!, b = t.find(0xd_0042, after: a)!
        check(t.fields[a].group != t.fields[b].group && t.fields[b].bit == 48)
        check(layout(hexBytes("050d 0902 a101 c0"))?.kind == .pen && layout(hexBytes("050c 0901 a101 c0"))?.kind == .consumer)
        check(layout(mouseHID, room: 2).map { $0.truncated && $0.fields.count == 2 } == true)

        for n in 5..<mouseHID.count { check(layout(Array(mouseHID[..<n])) == nil) }
        for bad in ["c0", "8500", "860001", "b4", "a4a4", "fe", "fe0500aa", "76010195018102", "750897ffff00008102",
                    "7520 960010 8102"] {
            check(layout(hexBytes(bad)) == nil, bad)
        }
        check(layout((1...65).flatMap { [0x85, UInt8($0), 0x81, 0x01] }) == nil, "too many reports")
    }

    static func hidDecoding() {
        var k = decoder(keyboardHID)
        func keys(_ mods: UInt8, _ ks: UInt8...) -> [InputSignal]? { feed(&k, [0x32, mods, 0] + ks + zeros(6 - ks.count)) }
        check(keys(2, 4, 5) == [.key(usage: 0x7_00e1, down: true), .key(usage: 0x7_0004, down: true),
                                .key(usage: 0x7_0005, down: true), .sync])
        check(keys(2, 5, 4) == [.sync], "slot order is irrelevant")
        check(feed(&k, [0x33, 0xe9, 0]) == [.key(usage: 0xc_00e9, down: true), .sync])
        check(keys(0, 5, 6) == [.key(usage: 0x7_00e1, down: false), .key(usage: 0x7_0004, down: false),
                                .key(usage: 0x7_0006, down: true), .sync])
        check(keys(1, 1, 1, 1, 1, 1, 1) == [.key(usage: 0x7_00e0, down: true), .sync], "rollover")
        check(keys(1, 6) == [.key(usage: 0x7_0005, down: false), .sync], "keys survive rollover")
        check(feed(&k, [0x33, 0, 0]) == [.key(usage: 0xc_00e9, down: false), .sync])
        check(keys(1, 0xf0) == [.key(usage: 0x7_0006, down: false), .sync], "out-of-range key ignored")
        check(feed(&k, []) == nil && feed(&k, [0x32]) == nil && feed(&k, [0x32] + zeros(129)) == nil)
        check(feed(&k, [0x32, 0]) == [.key(usage: 0x7_00e0, down: false), .sync], "short report")

        var m = decoder(mouseHID)
        check(feed(&m, [1, 5, 0xfd, 0, 0]) == [.key(usage: 0x9_0001, down: true), .motion(dx: 5, dy: -3), .sync])
        check(feed(&m, [1, 0, 0, 0xff, 2]) == [.scroll(dx: 2, dy: -1), .sync])
        check(feed(&m, [0, 0, 0, 0, 0]) == [.key(usage: 0x9_0001, down: false), .sync])

        var t = decoder(touchHID)
        let two: [UInt8] = [2, 1, 3] + le16(1000) + le16(2000) + [0, 4] + le16(10) + le16(20)
        check(feed(&t, two) == [.contact(id: 3, x: 1000, y: 2000, down: true), .contact(id: 4, x: 10, y: 20, down: false), .sync])
        for id in 10..<17 { check(feed(&t, [UInt8(id), 0]) == [.sync]) }
        check(feed(&t, [30, 0]) == nil && feed(&t, two)?.count == 3, "eight report ids")

        // Full 32-bit logical range must not overflow.
        var w = decoder(hexBytes("050c 0901 a101 1700000080 27ffffff7f 1900 2affff 7520 9501 8100 c0"))
        check(feed(&w, le32(5)) == [.sync])

        var small = arena(64)
        check(HIDDecoder(layout: layout(mouseHID)!, arena: &small) == nil)
    }

    static func hidOverI2C() {
        let bus = HIDBus()
        func open() -> HIDOverI2C<HIDBus, MockClock>? { HIDOverI2C(bus: bus, clock: fastClock(), address: 0x2c, descriptor: 0x20) }
        for (o, v) in [(0, 31), (2, 0x200), (4, 0), (4, 9000), (10, 2)] {
            let good = bus.desc; putLE(&bus.desc, o, v, 2)
            check(open() == nil); bus.desc = good
        }
        var h = open()!
        check(h.vendor == 0x06cb && h.product == 0xcfd8 && h.layoutBytes == touchHID.count && h.inputBytes == 16)

        let buf = bytes(256)
        check(h.start(bytes(8)) == .invalidArgument && bus.writes.isEmpty)
        check(h.start(buf) == .timedOut)
        bus.writes = []; bus.input = [[3, 0, 9], [0, 0]]
        check(h.start(buf) == .success && bus.writes == [[0x22, 0, 0, 8], [0x22, 0, 0, 1]])
        check(h.setPower(false) == .success && bus.writes.last == [0x22, 0, 1, 8])

        check(h.readLayout(into: bytes(10)) == nil)
        check(h.readLayout(into: buf) == touchHID.count && Array(buf[..<touchHID.count]) == touchHID)
        bus.input = [[5, 0, 2, 7, 8], [17, 0], [2, 0]]
        check(h.receive(into: buf) == 3 && Array(buf[2..<5]) == [2, 7, 8])
        check(h.receive(into: buf) == nil && h.receive(into: buf) == nil && h.receive(into: bytes(4)) == nil)

        check(h.enableMultitouch(layout(touchHID)!) == .success)
        check(bus.writes.last == [0x22, 0, 0x33, 3, 0x23, 0, 4, 0, 3, 3])
        check(h.enableMultitouch(layout(mouseHID)!) == .unsupported)
        check(h.setFeature(0x20, keep([0xaa, 0xbb])) == .success)
        check(bus.writes.last == [0x22, 0, 0x3f, 3, 0x20, 0x23, 0, 5, 0, 0x20, 0xaa, 0xbb])
        check(h.setFeature(0, keep([1])) == .success && bus.writes.last == [0x22, 0, 0x30, 3, 0x23, 0, 3, 0, 1])
        check(h.setFeature(1, keep([])) == .invalidArgument && h.setFeature(1, keep(zeros(201))) == .invalidArgument)
        check(h.output(keep([0x32, 2])) == .success && bus.writes.last == [0x25, 0, 4, 0, 0x32, 2])
        check(h.output(keep(zeros(7))) == .invalidArgument)
        bus.status = .fault
        check(h.start(buf) == .fault && h.readLayout(into: buf) == nil && h.receive(into: buf) == nil && open() == nil)
    }

    static func switches() {
        let p = Pins()
        check(GPIOSwitch(gpio: p, line: 9, activeLow: true, settle: 10) == nil)
        var s = GPIOSwitch(gpio: p, line: 1, activeLow: true, settle: 10)!
        check(s.active && s.poll(now: 100) == nil)
        p.high[1] = true
        check(s.poll(now: 100) == nil && s.poll(now: 105) == nil)
        p.high[1] = false
        check(s.poll(now: 106) == nil, "bounce")
        p.high[1] = true
        check(s.poll(now: 108) == nil && s.poll(now: 117) == nil && s.active)
        check(s.poll(now: 118) == false && !s.active && s.poll(now: 200) == nil)
        p.high[1] = nil
        check(s.poll(now: 300) == nil && !s.active)
    }

    // MARK: Power

    static func battery() {
        var i = BatteryInfo()
        var r = BatteryReading()
        r.remaining = 30_000; r.rate = 12_000; r.millivolts = 12_000; r.discharging = true
        check(i.healthPercent == 0 && r.percent(i) == nil && !r.status(i).batteryPresent)
        i.designCapacity = 60_000; i.fullCapacity = 48_000
        check(i.healthPercent == 80 && r.percent(i) == 62 && r.minutesLeft(i) == 150)
        check(r.status(i) == PowerSupplyStatus(externalPowerPresent: false, batteryPresent: true, charging: false,
                                               chargePercent: 62, millivolts: 12_000, milliamps: -1000))
        r.discharging = false; r.charging = true; r.external = true
        check(r.minutesLeft(i) == 90 && r.status(i).milliamps == 1000)
        i.inMilliampHours = true
        check(r.status(i).milliamps == 12_000)
        i.inMilliampHours = false; r.millivolts = 0
        check(r.status(i).milliamps == 0)
        r.remaining = 50_000
        check(r.percent(i) == 100 && r.minutesLeft(i) == 0)
        r.charging = false
        check(r.minutesLeft(i) == nil)
        r.discharging = true; r.rate = 1
        check(r.minutesLeft(i) == 100_000)
        r.rate = 0
        check(r.minutesLeft(i) == nil)

        i.fullCapacity = 100
        i.designCapacity = 50
        check(i.healthPercent == 100)
        var p = BatteryPolicy()
        func at(_ pct: UInt32, critical: Bool = false, ac: Bool = false) -> BatteryAdvice {
            var r = BatteryReading()
            r.remaining = pct; r.critical = critical; r.external = ac; r.discharging = !ac
            return p.update(r, i)
        }
        check([50, 20, 10, 5, 2].map { at($0) } == [.normal, .save, .warn, .hibernate, .shutdown])
        check(at(4) == .shutdown && at(5) == .hibernate, "hysteresis")
        check(at(21) == .save && at(22) == .save && at(23) == .normal)
        check(at(21) == .normal && at(60, critical: true) == .hibernate && at(1, critical: true) == .shutdown)
        check(p.update(BatteryReading(), BatteryInfo()) == .shutdown, "unknown charge keeps advice")
        check(at(1, ac: true) == .normal && p.advice == .normal)
        var low = BatteryReading(); low.critical = true
        check(p.update(low, BatteryInfo()) == .hibernate && at(1, ac: true) == .normal)
    }

    static func power() {
        var rp = RuntimePower(idleDelay: 100)
        var ons = 0, offs = 0
        func on() -> DriverStatus { ons += 1; return .success }
        func off() -> DriverStatus { offs += 1; return .success }
        check(rp.get { .fault } == .fault && !rp.powered && rp.users == 0)
        check(rp.get(on) == .success && rp.get(on) == .success && ons == 1 && rp.users == 2)
        rp.put(now: 10)
        check(!rp.poll(now: 1000, off))
        rp.put(now: 50); rp.put(now: 60)
        check(rp.idleSince == 50 && !rp.poll(now: 149, off))
        check(!rp.poll(now: 150) { .busy } && rp.powered && rp.idleSince == 150, "retries later")
        check(!rp.poll(now: 200, off) && rp.poll(now: 250, off) && !rp.powered && offs == 1)
        check(!rp.poll(now: 900, off) && rp.get(on) == .success && ons == 2)

        var a = arena(16384)
        var g = DeviceGraph(arena: &a, devices: 4, resources: 4, edges: 4)
        for n in ["disk", "bus", "clock"] as [StaticString] { _ = g.add(GraphDevice(DeviceDescriptor(identity: .named(.deviceTree, n)))) }
        g.add(GraphResource(.clock, supplier: 1), to: 0)
        g.add(GraphResource(.clock, supplier: 2), to: 1)
        g.resolve()
        var s = Sleeper()
        check(SystemSuspend.suspend(g, &s) == .success && s.log == ["s0", "s1", "s2"])
        s.log = []
        check(SystemSuspend.resume(g, &s) == .success && s.log == ["r2", "r1", "r0"])
        s = Sleeper(failSuspend: 2)
        check(SystemSuspend.suspend(g, &s) == .busy && s.log == ["s0", "s1", "r1", "r0"])
        s = Sleeper(failSuspend: 1, failResume: 0)
        check(SystemSuspend.suspend(g, &s) == .fault)
        s = Sleeper(failResume: 2)
        check(SystemSuspend.resume(g, &s) == .timedOut && s.log.count == 3)

        let l = RegulatorLimits(minimum: 1000, maximum: 2000)
        check(l.choose(500, 1500) == 1000 && l.choose(1200, 3000) == 1200)
        check(l.choose(100, 900) == nil && l.choose(2100, 3000) == nil)
        let p = Pins()
        var reg = FixedRegulator(gpio: p, line: 2, activeHigh: false, microvolts: 1_800_000, alwaysOn: false)
        check(reg.setEnabled(regulator: 0, true) == .success && p.log == ["2 low", "2 output"])
        check(reg.setEnabled(regulator: 0, false) == .success && p.high[2] == true)
        check(reg.setVoltage(regulator: 0, minimumMicrovolts: 1_700_000, maximumMicrovolts: 1_900_000) == .success)
        check(reg.setVoltage(regulator: 0, minimumMicrovolts: 3_000_000, maximumMicrovolts: 3_300_000) == .invalidArgument)
        check(reg.voltage(regulator: 0) == 1_800_000)
        p.writeStatus = .fault; p.log = []
        check(reg.setEnabled(regulator: 0, true) == .fault && p.log == ["2 low"])
        var fixed = FixedRegulator(gpio: p, line: 3, activeHigh: true, microvolts: 1000, alwaysOn: true)
        check(fixed.setEnabled(regulator: 0, false) == .denied && p.log.count == 1)
    }

    // MARK: Storage

    static func storageWindows() {
        check(StorageGeometry(blockBytes: 1000, blocks: 1) == nil && StorageGeometry(blockBytes: 256, blocks: 1) == nil)
        check(StorageGeometry(blockBytes: 512, blocks: 0) == nil && StorageGeometry(blockBytes: 512, blocks: .max) == nil)
        let g = StorageGeometry(blockBytes: 4096, blocks: 10)!
        check(g.bytes == 40960 && g.check(9, bytes: 4096) == .success)
        check(g.check(9, bytes: 8192) == .invalidArgument && g.check(10, bytes: 4096) == .invalidArgument)
        check(g.check(.max, bytes: 4096) == .invalidArgument && g.check(0, bytes: 100) == .invalidArgument)

        let d = RAMDisk(blocks: 32, maxBlocks: 4)
        check(StorageWindow(d, start: 32) == nil && StorageWindow(d, start: 8, blocks: 25) == nil)
        check(StorageWindow(d, start: 8, blocks: 0) == nil)
        var ro = StorageWindow(d, start: 8)!
        check(ro.geometry.blocks == 24 && ro.geometry.readOnly)
        check(ro.write(0, from: keep(zeros(512))) == .denied && ro.discard(0, blocks: 1) == .denied)
        check(ro.flush() == .success && d.flushes == 0 && d.ops.isEmpty)
        check(StorageWindow(RAMDisk(readOnly: true), writable: true)?.geometry.readOnly == true)

        var w = StorageWindow(d, start: 8, blocks: 16, writable: true)!
        let data = (0..<(10 * 512)).map { UInt8(truncatingIfNeeded: $0 / 512 + 1) }
        check(w.write(2, from: keep(data)) == .success)
        check(d.ops.map { $0.lba } == [10, 14, 18] && d.ops.map { $0.bytes } == [2048, 2048, 1024])
        check(d.data[10 * 512] == 1 && d.data[20 * 512 - 1] == 10 && d.data[20 * 512] == 0)
        let out = bytes(data.count)
        check(w.read(2, into: out) == .success && array(out) == data)
        d.ops = []
        check(w.read(7, into: out) == .invalidArgument && w.write(7, from: keep(data)) == .invalidArgument && d.ops.isEmpty)
        d.failAt = 14
        check(w.read(2, into: out) == .fault && d.ops.count == 1, "stops at the first error")
        check(w.flush() == .success && d.flushes == 1)
        check(w.discard(15, blocks: 2) == .invalidArgument && w.discard(0, blocks: 0) == .invalidArgument)
        var basic = StorageWindow(BasicDisk(), writable: true)!
        check(basic.discard(0, blocks: 1) == .unsupported && basic.health() == nil)
    }

    static func partitionTables() {
        check(crc32(Array("123456789".utf8)) == 0xcbf4_3926)
        let d = RAMDisk()
        var (s, p) = partitions(d)
        check(s == .success && p.isEmpty)
        mbr(d, 0, type: 0x0c, 8, 32); mbr(d, 2, type: 0xda, 40, 88); mbr(d, 3, type: 0x83, 100, 100)
        (s, p) = partitions(d)
        check(s == .success && p.count == 2 && p[0].start == 8 && p[0].blocks == 32 && p[0].type == 0x0c)
        check(p[1].type == 0xda && p[1].blocks == 88 && !p[1].isEFI)
        var disk = d, list = FixedList<StoragePartition>(storage(4))
        check(PartitionTable.read(&disk, scratch: bytes(512), into: &list) == .invalidArgument)
        d.failAt = 0
        check(partitions(d).0 == .fault)

        let parts = [gptEntry(efiGUID, 40, 99, "EFI system"), gptEntry(dataGUID, 100, 200, "data")]
        for bs in [512, 4096] {
            let g = gptDisk(blockBytes: bs, parts)
            (s, p) = partitions(g)
            check(s == .success && p.count == 2 && p[0].isEFI && !p[1].isEFI)
            check(p[0].start == 40 && p[0].blocks == 60 && text(p[0].name) == "EFI_system")
            check(p[1].start == 100 && p[1].blocks == 101 && text(p[1].name) == "data")
        }
        let g = gptDisk(parts)
        (s, p) = partitions(g, room: 1)
        check(s == .exhausted && p.isEmpty)
        g.data[1024 + 60] ^= 1
        (s, p) = partitions(g)
        check(s == .success && p.count == 2, "backup after a bad table")
        g.data[1024 + 60] ^= 1; g.data[512 + 30] ^= 1
        check(partitions(g).1.count == 2, "backup after a bad header")
        g.data[255 * 512 + 30] ^= 1
        (s, p) = partitions(g)
        check(s == .fault && p.isEmpty)
        (s, p) = partitions(gptDisk([parts[0], gptEntry(dataGUID, 100, 250, "x")]))
        check(s == .fault && p.isEmpty, "entry outside usable space")
        check(partitions(gptDisk([gptEntry(dataGUID, 100, 90, "x")])).0 == .fault)
        let h = gptDisk(parts)
        gptHeader(h, at: 1, other: 255, table: 2, entries: zeros(16384), count: 5000)
        gptHeader(h, at: 255, other: 1, table: 255, entries: [], count: 128)
        check(partitions(h).0 == .fault)
    }

    static func nvmeCommands() {
        let out = bytes(64)
        out.initializeMemory(as: UInt8.self, repeating: 0xff)
        NVMeCommand.identify(1, 0x1_2345_6000).encode(id: 0xbeef, into: out)
        check(array(out) == hexBytes("0600efbe") + zeros(20) + le64(0x1_2345_6000) + zeros(8) + le32(1) + zeros(20))
        let c = NVMeCommand.io(write: false, ns: 3, lba: 0x1_0000_0002, blocks: 8)!
        c.encode(id: 1, into: out)
        let e = array(out)
        check(e[0] == 2 && getLE(e, 4) == 3 && getLE(e, 40, 8) == 0x1_0000_0002 && getLE(e, 48) == 7)
        check(NVMeCommand.io(write: true, ns: 1, lba: 0, blocks: 65536).map { $0.opcode == 1 && $0.cdw12 == 0xffff } == true)
        check(NVMeCommand.io(write: true, ns: 1, lba: 0, blocks: 0) == nil)
        let cq = NVMeCommand.createQueue(2, entries: 64, completion: true, 0x5000)
        let sq = NVMeCommand.createQueue(2, entries: 64, completion: false, 0x6000)
        check(cq.opcode == 5 && cq.cdw10 == 0x3f_0002 && cq.cdw11 == 1 && cq.prp1 == 0x5000)
        check(sq.opcode == 1 && sq.cdw10 == 0x3f_0002 && sq.cdw11 == 0x2_0001)

        var a = c
        let buf = dma(32768, at: 0x10_0800), list = dma(4096, at: 0x20_0000)
        check(a.attach(buf, bytes: 2048, list: list) && a.prp1 == 0x10_0800 && a.prp2 == 0)
        check(a.attach(buf, bytes: 6144, list: list) && a.prp2 == 0x10_1000)
        check(a.attach(buf, bytes: 6148, list: list) && a.prp2 == 0x20_0000)
        check(Array(list.cpu[..<24]) == le64(0x10_1000) + le64(0x10_2000) + le64(0))
        check(!a.attach(buf, bytes: 0, list: list) && !a.attach(buf, bytes: 40000, list: list))
        check(!a.attach(buf, bytes: 9000, list: dma(512)) && !a.attach(dma(4096, at: 2), bytes: 4, list: list))

        var regs = Regs()
        let sub = dma(4096, at: 0x1000), comp = dma(4096, at: 0x2000)
        check(NVMeQueue(id: 1, entries: 1, sq: sub, cq: comp, stride: 4) == nil)
        check(NVMeQueue(id: 1, entries: 65, sq: sub, cq: comp, stride: 4) == nil)
        check(NVMeQueue(id: 1, entries: 4, sq: dma(4096, at: 0x1800), cq: comp, stride: 4) == nil)
        var q = NVMeQueue(id: 1, entries: 2, sq: sub, cq: comp, stride: 8)!
        check(q.complete(&regs) == nil)
        for n in 0..<5 {
            let id = q.submit(c, &regs)
            check(regs[0x1010] == UInt32((n + 1) % 2) && getLE(array(sub.cpu), (n % 2) * 64 + 2, 2) == Int(id))
            let phase: UInt32 = n / 2 % 2 == 0 ? 1 : 0
            Bytes.w32(77, comp.cpu, (n % 2) * 16)
            Bytes.w32(UInt32(id) | (phase | 0x281 << 1) << 16, comp.cpu, (n % 2) * 16 + 12)
            let done = q.complete(&regs)
            check(done?.id == id && done?.status == 0x281 && done?.result == 77 && regs[0x1018] == UInt32((n + 1) % 2))
            check(q.complete(&regs) == nil)
        }
    }

    static func nvmeFence() {
        let d = RAMDisk(blocks: 8192)
        mbr(d, 0, type: 0xee, 1, 8191)
        func raw(_ g: StorageGUID) -> [UInt8] { le64(g.low) + le64(g.high) }
        let root = StorageGUID(low: 11, high: 12), ctl = StorageGUID(low: 13, high: 14)
        var e = zeros(16384)
        func entry(_ i: Int, _ t: [UInt8], _ id: StorageGUID, _ a: UInt64, _ b: UInt64) {
            put(&e, i * 128, t + raw(id) + le64(a) + le64(b))
        }
        entry(0, efiGUID, StorageGUID(low: 1, high: 1), 64, 127)
        entry(1, raw(InstallLayout.controlType), ctl, 128, 255)
        entry(2, raw(InstallLayout.dataType), root, 256, 7000)
        gptHeader(d, at: 1, other: 8191, table: 2, entries: e)
        gptHeader(d, at: 8191, other: 1, table: 8159, entries: e)
        let m = NVMeModel()
        m.disk = d.data
        var disk = m.open()!
        var why = InstallProblem.none
        let l = InstallLayout.find(&disk, root: root, control: ctl, scratch: bytes(1536), problem: &why)!
        let one = keep([UInt8](repeating: 0x5a, count: 512)), two = keep([UInt8](repeating: 0x5a, count: 1024))
        check(disk.write(300, from: one) == .denied && disk.allowWrites(InstallLayout()) == .invalidArgument)
        check(disk.allowWrites(l) == .success && !disk.geometry.readOnly && disk.allowWrites(l) == .denied)
        let before = m.log.count
        for lba: UInt64 in [0, 1, 2, 64, 127, 7001, 8159, 8191] { check(disk.write(lba, from: one) == .denied) }
        check(disk.write(255, from: two) == .denied && disk.write(7000, from: two) == .denied)
        check(m.log.count == before, "refused writes never reach the device")
        check(disk.write(128, from: one) == .success && disk.write(7000, from: one) == .success && disk.flush() == .success)
        check(m.disk[128 * 512] == 0x5a && m.disk[7000 * 512] == 0x5a && m.disk[7001 * 512] == 0)
        var open = m.open(writable: true)!
        check(open.allowWrites(l) == .denied)
    }

    static func nvmeDisk() {
        let m = NVMeModel()
        m.disk[512 * 3] = 0xab
        var d = m.open()!
        check(text(d.model) == "MOCK_SSD_9000" && d.geometry.blockBytes == 512 && d.geometry.blocks == 1024)
        check(d.geometry.maxBlocks == 128 && d.geometry.readOnly)
        check(m.log.map { $0.op } == [6, 6, 5, 1] && m.log[1].ns == 1)
        let out = bytes(512)
        for _ in 0..<20 { check(d.read(3, into: out) == .success && out[0] == 0xab) }
        check(m.regs[0x1018] == 4, "completion doorbell follows")
        check(d.write(0, from: keep(zeros(512))) == .denied && d.flush() == .success && m.log.count == 24)
        check(d.read(1024, into: out) == .invalidArgument)
        check(d.health() == StorageHealth(milliC: 39_850, wearPercent: 7, sparePercent: 90, mediaErrors: 3, critical: true))
        m.status = 2
        check(d.read(0, into: out) == .fault && !d.dead && d.health() == nil)
        m.status = 0; m.mute = true
        check(d.read(0, into: out) == .timedOut && d.dead)
        let sent = m.log.count
        check(d.read(0, into: out) == .fault && m.log.count == sent)

        let n = NVMeModel()
        n.mdts = 2; n.shift = 12
        var w = n.open(writable: true)!
        check(w.geometry.blockBytes == 4096 && w.geometry.maxBlocks == 4)
        let data = (0..<16384).map { UInt8(truncatingIfNeeded: $0 / 4096 * 50 + $0 % 7) }
        check(w.write(5, from: keep(data)) == .success && Array(n.disk[20480..<36864]) == data)
        let back = bytes(16384)
        check(w.read(5, into: back) == .success && array(back) == data)
        check(w.read(0, into: bytes(20480)) == .invalidArgument && w.write(0, from: keep(zeros(70000))) == .invalidArgument)
        check(w.flush() == .success && n.log.last?.op == 0 && n.log.last?.ns == 1)
        w.shutdown()
        check(n.regs[0x14] & 0xc000 == 0x4000 && w.dead && w.write(0, from: keep(zeros(4096))) == .fault)

        let breaks: [(NVMeModel) -> Void] = [
            { $0.regs[4] = 0 }, { $0.regs[4] |= 1 << 16 }, { $0.regs[0] = .max; $0.regs[4] = .max },
            { $0.regs[0] = 0 }, { $0.fatal = true }, { $0.metadata = 8 }, { $0.shift = 8 },
            { $0.status = 1 }, { $0.wrongID = true }, { $0.regs.apertureByteCount = 0x1000 },
        ]
        for b in breaks { let x = NVMeModel(); b(x); check(x.open() == nil) }
        let x = NVMeModel()
        check(NVMeDisk(regs: x.regs, clock: fastClock(), memory: dma(16384), bounce: x.bounce) == nil)
    }

    // MARK: USB

    static func usbDescriptors() {
        let wire = hexBytes("80 06 0001 0904 1200")
        let s = USBSetup(keep(wire))!
        check(s == USBSetup(0x80, 6, 0x100, 0x409, 18) && s.toHost && !USBSetup(0, 5).toHost)
        let out = bytes(8)
        check(s.encode(into: out) && array(out) == wire && !s.encode(into: bytes(7)))
        check(USBSetup(keep(Array(wire[..<7]))) == nil)

        let d = USBDeviceDescriptor(keep(usbDevice))!
        check(d.usbVersion == 0x200 && d.maxPacket0 == 64 && d.vendor == 0x1209 && d.product == 1)
        check(d.release == 0x100 && d.configurations == 1 && d.deviceClass == 0)
        check(USBDeviceDescriptor(keep(Array(usbDevice[..<17]))) == nil && USBDeviceDescriptor(keep(usbConfig)) == nil)

        var ifs: [USBInterfaceDescriptor] = [], eps: [USBEndpointDescriptor] = []
        func walk(_ b: [UInt8]) -> Bool { USBDescriptors.walk(keep(b), interface: { ifs.append($0) }, endpoint: { eps.append($0) }) }
        check(walk(usbConfig + [0xff]) && ifs.count == 1 && eps.count == 2)
        check(ifs[0].number == 0 && ifs[0].endpoints == 2 && ifs[0].classCode == 0x080650)
        check(eps[0].isIn && !eps[1].isIn && eps[0].transferType == 2 && eps[1].maxPacket == 512)
        func patched(_ o: Int, _ v: UInt8) -> [UInt8] { var c = usbConfig; c[o] = v; return c }
        for bad in [[], Array(usbConfig[..<31]), usbDevice, patched(2, 8), patched(0, 8), patched(9, 0), patched(9, 8),
                    patched(18, 6), patched(25, 8), patched(2, 26)] {
            check(!walk(bad))
        }
        check(walk([9, 2, 12, 0, 1, 1, 0, 0x80, 50, 3, 0x24, 0]), "class descriptors are skipped")

        let classes: [(UInt32, DeviceClass)] = [(0x010100, .audio), (0x020201, .serial), (0x020600, .ethernet),
            (0x030101, .input), (0x080650, .storage), (0x090000, .busBridge), (0x0e0100, .camera),
            (0xe00101, .bluetooth), (0xe00103, .wireless), (0xff0000, .unknown)]
        for (c, k) in classes { check(USBDescriptors.classify(c) == k) }
    }

    static func gadget() {
        check(USBGadget(device: keep(usbConfig), configuration: keep(usbConfig), product: "x") == nil)
        check(USBGadget(device: keep(usbDevice), configuration: keep(usbDevice), product: "x") == nil)
        var g = USBGadget(device: keep(usbDevice), configuration: keep(usbConfig + zeros(8)), product: "SwOS")!
        let out = bytes(64)
        func ask(_ t: UInt8, _ r: UInt8, _ v: UInt16 = 0, _ n: UInt16 = 0) -> USBControlReply { g.handle(USBSetup(t, r, v, 0, n), into: out) }
        check(ask(0x80, 6, 0x100, 8) == .data(8) && Array(out[..<8]) == Array(usbDevice[..<8]))
        check(ask(0x80, 6, 0x200, 255) == .data(32) && Array(out[..<32]) == usbConfig)
        check(ask(0x80, 6, 0x300, 255) == .data(4) && Array(out[..<4]) == [4, 3, 9, 4])
        check(ask(0x80, 6, 0x302, 255) == .data(10) && Array(out[..<10]) == [10, 3, 83, 0, 119, 0, 79, 0, 83, 0])
        check(ask(0x80, 6, 0x304, 255) == .stall && ask(0x80, 6, 0x600, 10) == .stall)
        check(g.handle(USBSetup(0x80, 6, 0x100, 0, 18), into: bytes(8)) == .stall)
        check(ask(0, 5, 42) == .acknowledge && g.address == 42 && ask(0, 5, 128) == .stall)
        check(ask(0x80, 8, 0, 1) == .data(1) && out[0] == 0)
        check(ask(0, 9, 2) == .stall && ask(0, 9, 1) == .acknowledge && g.configured)
        check(ask(0x80, 8, 0, 1) == .data(1) && out[0] == 1)
        check(ask(0x81, 10, 0, 1) == .data(1) && out[0] == 0 && ask(1, 11, 0) == .acknowledge && ask(1, 11, 1) == .stall)
        out[0] = 9
        check(ask(0x80, 0, 0, 2) == .data(2) && out[0] == 0 && ask(2, 1) == .acknowledge)
        check(ask(0x21, 9, 1) == .stall && ask(0xc0, 1) == .stall && ask(0, 7) == .stall)
        g.reset()
        check(g.address == 0 && !g.configured)
    }

    static func ucsi() {
        // PD, connected, consumer, USB + alt mode, partner is a DFP, 3 A.
        let charger = le32(3 << 16 | 1 << 19 | 1 << 21 | 1 << 22 | 1 << 29) + le32(1 << 28 | 300 << 10 | 300) + zeros(11)
        // Default USB power, sourcing, USB4, partner is a UFP, flipped.
        var stick = le32(1 << 16 | 1 << 19 | 1 << 20 | 1 << 23 | 2 << 29) + le32(100 << 10) + zeros(11)
        stick[10] = 0x40
        func decode(_ b: [UInt8], _ v: UInt16 = 0x200) -> TypeCPortStatus? { UCSIController<UCSI, MockClock>.decode(keep(b), version: v) }
        var want = TypeCPortStatus()
        want.connected = true; want.powerDelivery = true; want.alternateMode = true; want.dataRole = .device; want.milliamps = 3000
        check(decode(charger) == want)
        let s = decode(stick)!
        check(s.sourcing && s.usb4 && !s.powerDelivery && s.dataRole == .host && s.milliamps == 0 && s.flipped)
        check(decode(stick, 0x120)?.flipped == false && decode(zeros(9)) == TypeCPortStatus() && decode(zeros(8)) == nil)

        check(UCSIController(transport: UCSI(), clock: fastClock(), scratch: bytes(48)) == nil)
        func make(_ t: UCSI) -> UCSIController<UCSI, MockClock> { UCSIController(transport: t, clock: fastClock(), scratch: bytes(528))! }
        let t = UCSI()
        t.ports = [charger, stick]
        var u = make(t)
        check(u.status(port: 0) == nil)
        check(u.start() == .success && u.version == 0x120 && u.portCount == 2 && t.sizes == [48])
        check(t.commands == [1, 0xdbe7_0005, 0x2_0004, 6, 0x2_0004])
        check(u.status(port: 0) == want && t.commands[5] == 0x1_0012)
        check(u.status(port: 2) == nil && u.status(port: -1) == nil)
        t.commands = []
        check(u.requestDataRole(port: 1, .host) == .success && u.requestPowerRole(port: 0, source: false) == .success)
        check(t.commands == [0x282_0009, 0x2_0004, 0x301_000b, 0x2_0004])
        check(u.requestDataRole(port: 0, .none) == .invalidArgument && u.requestPowerRole(port: 5, source: true) == .invalidArgument)
        check(u.changedPort() == nil)
        t.changed = 2; t.commands = []
        check(u.changedPort() == 1 && t.commands == [0x2_0012, 0x2_0004, 0x1_0004] && u.changedPort() == nil)
        t.fail = 1 << 25
        check(u.requestDataRole(port: 0, .device) == .unsupported && t.commands.last == 0x2_0004)
        t.fail = 1 << 30
        check(u.requestPowerRole(port: 0, source: true) == .fault && u.status(port: 0) == nil)
        t.fail = 0; t.mute = true
        check(u.requestPowerRole(port: 0, source: true) == .timedOut && u.start() == .timedOut)

        let t2 = UCSI(version: 0x210)
        t2.ports[1] = stick
        var u2 = make(t2)
        check(u2.start() == .success && t2.sizes == [528] && u2.status(port: 1) == s)
        var u0 = make(UCSI(version: 0))
        check(u0.start() == .unsupported)
    }

    static func dwc3() {
        let r = Regs()
        check(DWC3Core(regs: r) == nil && DWC3Core(regs: Regs(0x1000)) == nil)
        r[0xc120] = 0x5533_330a; r[0xc110] = 0x30c1_2004
        var c = DWC3Core(regs: r)!
        check(c.role == .device && c.setRole(.host) == .success && r[0xc110] == 0x30c1_1004 && c.role == .host)
        check(c.setRole(.device) == .success && c.role == .device && c.setRole(.none) == .unsupported)
        r[0xc110] = 0x3000
        check(c.role == .none)

        r[0xc700] = 0x3fc
        c.setAddress(0x15)
        check(r[0xc700] == 0x15 << 3 | 4)
        let speeds: [USBSpeed] = [.high, .full, .unknown, .full, .superSpeed, .superSpeedPlus]
        for (i, s) in speeds.enumerated() { r[0xc70c] = UInt32(i); check(c.deviceSpeed() == s) }

        r[0xc40c] = 12
        c.setEventBuffer(dma(4096, at: 0x8_1234_0000))
        check(r.wide(0xc400) == 0x8_1234_0000 && r[0xc408] == 4096)

        check(c.setRunning(true) == .success && r[0xc704] == 1 << 31)
        check(c.setRunning(false) == .timedOut && r[0xc704] == 0)
        var status: UInt32 = 0
        r.onWrite = { [unowned r] o, v in
            if o == 0xc704 { r[o] = v & ~(1 << 30); r[0xc70c] = v >> 31 == 1 ? 0 : 1 << 22 }
            if o == 0xc82c { r[o] = v & ~(1 << 10) | status << 12 }
        }
        check(c.resetDevice() == .success && c.setRunning(true) == .success && c.setRunning(false) == .success)
        check(c.command(endpoint: 2, 6, 0xa, 0xb, 0xc) == .success)
        check(r[0xc828] == 0xa && r[0xc824] == 0xb && r[0xc820] == 0xc && r[0xc82c] == 6)
        status = 1
        check(c.command(endpoint: 2, 6) == .fault && c.command(endpoint: 3, 6) == .timedOut)
        check(c.command(endpoint: 32, 6) == .invalidArgument)
        r.onWrite = { [unowned r] o, _ in if o == 0xc110 { r[o] = 0x1000 } }
        check(c.setRole(.device) == .fault)

        let trb = bytes(16)
        DWC3Core<Regs>.trb(trb, address: 0x1_0000_2000, length: 512, type: 2)
        check(array(trb) == le64(0x1_0000_2000) + le32(512) + le32(0xc23))
    }
}
