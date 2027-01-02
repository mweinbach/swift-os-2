import SwiftOSDriverCore

// MARK: - Helpers

func cat(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
func pattern(_ n: Int, _ seed: Int = 3) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ seed) } }
func mac(_ a: UInt64) -> [UInt8] { be(a, 6) }
func words(_ w: [Int]) -> [UInt8] { w.flatMap { le32($0) } }
func text(_ s: String) -> [UInt8] { Array(s.utf8) }
func padded(_ a: [UInt8]) -> [UInt8] { a + zeros((4 - a.count % 4) % 4) }
func expect(_ ok: Bool, _ what: String = "") { if !ok { fatalError("fixture: \(what)") } }

/// A zeroed record with 32-bit fields at the given offsets.
func record(_ n: Int, _ f: [Int: Int] = [:]) -> [UInt8] {
    var r = zeros(n)
    for (o, v) in f { putLE(&r, o, v) }
    return r
}
func record(_ n: Int, mac a: UInt64, at o: Int, _ f: [Int: Int] = [:]) -> [UInt8] {
    var r = record(n, f)
    r.replaceSubrange(o..<(o + 6), with: mac(a))
    return r
}

let ap: UInt64 = 0x0011_2233_4455
let sta: UInt64 = 0x0a0b_0c0d_0e0f
let far: UInt64 = 0x0200_0000_0099
let everyone: UInt64 = 0xffff_ffff_ffff
let home = "ath12k/WCN7850/hw2.0/"

// MARK: - Frames

func ie(_ id: UInt8, _ d: [UInt8]) -> [UInt8] { [id, UInt8(d.count)] + d }
func header(_ control: Int, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, seq: Int = 0) -> [UInt8] {
    cat(le16(control), [0, 0], mac(a1), mac(a2), mac(a3), le16(seq << 4))
}
let rates = ie(1, [0x82, 0x84, 0x8b, 0x96, 12, 24, 48, 108])
let htCaps = ie(45, cat(le16(0x01ef), [0x17, 0xff, 0xff], zeros(21)))
let wmm = ie(221, cat(hexBytes("0050f202 0101 80 00"), zeros(16)))
let rsn = ie(48, hexBytes("0100 000fac04 0100 000fac04 0100 000fac02 8000"))
let snap = hexBytes("aaaa03000000")

func beacon(_ extra: [[UInt8]] = [rates, ie(5, [0, 3, 0, 0]), rsn, htCaps, wmm]) -> [UInt8] {
    cat(header(0x80, everyone, ap, ap), zeros(8), le16(100), le16(0x0431), ie(0, text("home")), extra.flatMap { $0 })
}
func assocResponse(_ extra: [[UInt8]] = [rates, htCaps, wmm]) -> [UInt8] {
    cat(header(0x10, sta, ap, ap), le16(0x0431), le16(0), le16(0xc005), extra.flatMap { $0 })
}
func network(_ mhz: UInt16 = 2437, _ bssid: UInt64 = ap) -> WirelessNetwork {
    WirelessNetwork(ssid: WirelessSSID(keep("home"))!, bssid: bssid, frequencyMHz: mhz, signalDBm: -50, security: .wpa2Personal)
}
func association(_ secure: Bool = true) -> WirelessAssociation {
    WirelessAssociation(bssid: ap, frequencyMHz: 2437, associationID: 0xc005, beaconInterval: 100, capabilities: 0x0431,
                        dtimPeriod: 3, protected: secure, managementProtection: secure)
}
func ethernet(_ type: Int = 0x0800, to: UInt64 = far, from: UInt64 = sta, _ body: [UInt8] = pattern(40)) -> [UInt8] {
    cat(mac(to), mac(from), be16(type), body)
}

// MARK: - Firmware files

func blob(_ id: Int, _ d: [UInt8]) -> [UInt8] { cat(le32(id), le32(d.count), padded(d)) }
func container(_ magic: String, _ items: [[UInt8]]) -> [UInt8] { padded(text(magic) + [0]) + items.flatMap { $0 } }
func boardEntry(_ id: Int, _ name: String, _ d: [UInt8]) -> [UInt8] { blob(id, blob(0, text(name)) + blob(1, d)) }
let exactName = "bus=pci,vendor=17cb,device=1107,subsystem-vendor=17aa,subsystem-device=e0e9,qmi-chip-id=2,qmi-board-id=255"

/// An ARM ELF32 with (kind, offset, size) segments.
func elf(_ size: Int = 8192, _ segments: [(Int, Int, Int)] = [(7, 0, 148), (2, 4096, 256), (3, 4352, 1024), (0, 6144, 2048)]) -> [UInt8] {
    var f = pattern(size)
    f.replaceSubrange(0..<52, with: zeros(52))
    f.replaceSubrange(0..<6, with: [0x7f, 0x45, 0x4c, 0x46, 1, 1])
    putLE(&f, 18, 40, 2); putLE(&f, 28, 52); putLE(&f, 42, 32, 2); putLE(&f, 44, segments.count, 2)
    for (i, s) in segments.enumerated() {
        let h = 52 + i * 32
        f.replaceSubrange(h..<(h + 32), with: words([1, s.1, 0, 0, s.2, s.2, s.0 << 24 | 5, 4096]))
    }
    return f
}

let boardData = pattern(7000, 9)
let boards = container("QCA-ATH12K-BOARD", [
    boardEntry(0, "bus=pci,qmi-chip-id=2,qmi-board-id=255", [1, 2, 3]),
    boardEntry(0, exactName, boardData),
    boardEntry(0, exactName + ",variant=LE_X13S", [4, 5]),
    boardEntry(1, "bus=pci", [7, 7, 7, 7]),
])
func firmwareFiles() -> MockFirmware {
    MockFirmware([home + "amss.bin": elf(), home + "m3.bin": pattern(3000, 5), home + "board-2.bin": boards])
}

// MARK: - Wire formats

let ctl = 0xffff_fffe
func qrtr(_ type: Int, _ src: (Int, Int), _ dst: (Int, Int), _ p: [UInt8]) -> [UInt8] {
    cat(words([1, type, src.0, src.1, 0, p.count, dst.0, dst.1]), padded(p))
}
func qrtrCtl(_ type: Int, _ a: [Int] = []) -> [UInt8] {
    qrtr(type, (7, ctl), (1, ctl), words([type] + a + [Int](repeating: 0, count: 4 - a.count)))
}
func qtlv(_ tag: UInt8, _ d: [UInt8]) -> [UInt8] { [tag] + le16(d.count) + d }
func qmi(_ type: UInt8, _ txn: Int, _ id: Int, _ tlvs: [[UInt8]] = []) -> [UInt8] {
    let body = tlvs.flatMap { $0 }
    return cat([type], le16(txn), le16(id), le16(body.count), body)
}
func ind(_ id: Int, _ tlvs: [[UInt8]] = []) -> [UInt8] { qmi(4, 0, id, tlvs) }
func qmiFields(_ m: [UInt8]) -> [Int: [UInt8]] {
    var out: [Int: [UInt8]] = [:], o = 7
    while o + 3 <= m.count {
        let n = getLE(m, o + 1, 2)
        out[Int(m[o])] = Array(m[(o + 3)..<(o + 3 + n)])
        o += 3 + n
    }
    return out
}
func wtlv(_ tag: Int, _ d: [UInt8]) -> [UInt8] { le16(d.count) + le16(tag) + d }
func wmi(_ id: Int, _ tlvs: [[UInt8]]) -> [UInt8] { le32(id) + tlvs.flatMap { $0 } }
func records(_ m: [UInt8], from start: Int = 4) -> [(tag: Int, body: [UInt8])] {
    var out: [(Int, [UInt8])] = [], o = start
    while o + 4 <= m.count {
        let n = getLE(m, o, 2)
        expect(o + 4 + n <= m.count && n % 4 == 0, "record length")
        out.append((getLE(m, o + 2, 2), Array(m[(o + 4)..<(o + 4 + n)])))
        o += 4 + n
    }
    expect(o == m.count, "trailing bytes")
    return out
}

// MARK: - Simulated chip

final class SimConfig: PCIBusConfig {
    var words: [UInt16: UInt32] = [0: 0x1107_17cb, 4: 0x0010_0000, 0x2c: 0xe0e9_17aa, 0x34: 0x50,
                                   0x50: 0x0088_7005, 0x70: 0x0002_0010, 0x80: 0x0043]
    func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32 {
        bus == 1 && device == 0 && function == 0 ? words[offset] ?? 0 : 0xffff_ffff
    }
    func write32(_ value: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) {
        expect(bus == 1 && device == 0 && function == 0)
        words[offset] = value
    }
}

/// Device side of one shared ring. Positions are in 32-bit words.
final class SimRing {
    let mem: MockDMA
    let base: UInt64, size: Int, entry: Int, pointer: UInt64
    var hostPointer: UInt64 = 0
    var host = 0, device = 0
    init(_ mem: MockDMA, _ base: UInt64, _ size: Int, _ entry: Int, _ pointer: UInt64) {
        self.mem = mem; self.base = base; self.size = size; self.entry = entry; self.pointer = pointer
    }
    var hostNow: Int { hostPointer != 0 ? Int(mem.r32(hostPointer)) : host }
    var available: Int { (hostNow - device + size) % size / entry }
    func step() { device = (device + entry) % size; mem.w32(pointer, UInt32(device)) }
    func take() -> [UInt8]? {
        guard hostNow != device else { return nil }
        defer { step() }
        return mem.read(base + UInt64(device * 4), entry * 4)
    }
    func put(_ d: [UInt8]) {
        expect((device + entry) % size != hostNow, "ring full")
        mem.write(base + UInt64(device * 4), d + zeros(entry * 4 - d.count))
        step()
    }
}

struct Received {
    var frame: [UInt8]
    var format = 1
    var pad = 0
    var control: Int? = nil
    var to: UInt64 = sta
    var from: UInt64 = ap
    var pn = 0
    var tid = 0
    var key = 0
    var peer = 5
    var flags = 0
    var status = 1 << 31
    var msdu = 3
    var length: Int? = nil
}

/// A WCN7850 seen through BAR0. It learns every ring from the registers,
/// doorbell map, and messages the driver supplies.
final class SimChip: RegisterAccess {
    let mem = MockDMA()
    let config = SimConfig()
    var apertureByteCount: UInt64 { 0x20_0000 }
    var regs: [UInt64: UInt32] = [:]
    var window: UInt64 = 0
    var resets = 0

    // Knobs.
    var bootStatus: UInt32 = 2 << 30
    var offerService = true
    var refuse: Set<Int> = []
    var grants: [(Int, Int)] = [(0x2_0000, 1), (0x1000, 2)]
    var silent = false
    var refuseConnect = false
    var readyStatus = 0
    var dataVersion = 3 << 16 | 1 << 8
    var services = [77, 220, 281, 289]
    var radios = [(mode: 1, bands: 3)]
    var announceRules = true
    var rulesStatus = 0
    var holdScan = false
    var holdCredits = false
    var startStatus = 0
    var keyStatus = 0
    var mapPeers = true
    var mapKind = 30
    var holdTransmit = false
    var holdReorder = false
    var holdManagement = false

    // Observations.
    var image: [UInt8] = []
    var primary = 0
    var requests: [Int] = []
    var granted: [UInt8] = []
    var downloads: [Int: [UInt8]] = [:]
    var companion: [UInt8] = []
    var shadows: [UInt64] = []
    var mode = -1
    var client = 0
    var commands: [[UInt8]] = []
    var dataCommands: [[UInt8]] = []
    var rings: [UInt64: SimRing] = [:]
    var firmwareRings: [Int: SimRing] = [:]
    var management: [[UInt8]] = []
    var sent: [(desc: [UInt8], frame: [UInt8])] = []
    var held: [[UInt8]] = []
    var reorder: [[UInt8]] = []
    var returned: [[UInt8]] = []
    var scanID = 0

    let bhi: UInt64 = 0x100, bhie: UInt64 = 0x224, chBell: UInt64 = 0x300, evBell: UInt64 = 0x700

    init() { regs[0x1b0_0000] = 0x200; coldStart() }

    func coldStart() {
        let version = regs[0x1b0_0000]
        regs = [0x08: 0x0100_0000, 0x18: UInt32(chBell), 0x20: UInt32(evBell), 0x28: UInt32(bhi), 0x2c: UInt32(bhie),
                bhi + 0x40: 0x1234_5678]
        regs[0x1b0_0000] = version
        rings = [:]; firmwareRings = [:]; shadows = []; held = []; mode = -1; window = 0
    }

    func chip(_ o: UInt64) -> UInt64 { o < 0x8_0000 ? o : window << 19 | (o & 0x7_ffff) }
    func read32(_ o: UInt64) -> UInt32 { regs[chip(o)] ?? 0 }
    func write32(_ v: UInt32, _ o: UInt64) {
        if o == 0x310c { expect(v & 0x4000_0000 != 0); window = UInt64(v & 0x3f) }
        let a = chip(o)
        regs[a] = v
        wrote(a, v)
    }
    func barrier() {}
    func relax() {}
    func reg(_ o: UInt64) -> Int { Int(regs[o] ?? 0) }
    func reg64(_ o: UInt64) -> UInt64 { UInt64(reg(o)) | UInt64(reg(o + 4)) << 32 }

    func wrote(_ o: UInt64, _ v: UInt32) {
        switch o {
        case 0x3008: if v & 1 != 0 { resets += 1; coldStart() }
        case bhi + 0x18:
            primary = reg(bhi + 0x10)
            regs[bhi + 0x2c] = bootStatus | v
            if bootStatus >> 30 == 2 { regs[0x38] = 0; regs[0x48] = 0x101 } else { regs[bhi + 0x30] = 0xef0e_0003 }
        case bhie + 0x3c:
            let t = mem.read(reg64(bhie + 0x2c), reg(bhie + 0x34))
            image = stride(from: 0, to: t.count, by: 16).flatMap { mem.read(UInt64(getLE(t, $0, 8)), getLE(t, $0 + 8, 8)) }
            regs[bhie + 0x44] = 2 << 30 | (v & 0x3fff_ffff)
            post(0x40, code: 4)
        case 0x38:
            if v & 2 != 0 { regs[0x38] = 2; regs[0x48] = 0 } // the boot ROM leaves the request pending
            else if (v >> 8) & 0xff == 2 { post(0x20, code: 2); post(0x40, code: 1) }
        case 0x70:
            while let t = take(reg64(0x68)) { post(0x21, code: 1, pointer: t.entry) }
        case chBell + 20 * 8:
            while let t = take(reg64(0x58) + 20 * 44) {
                let m = mem.read(t.buffer, t.length)
                post(0x22, code: 2, channel: 20, pointer: t.entry, length: t.length, ring: 1)
                route(m)
            }
        case 0x8fc..<(0x8fc + 80):
            let i = Int(o - 0x8fc) / 4
            expect(i < shadows.count, "doorbell before configuration")
            rang(shadows[i], Int(v))
        default: break
        }
    }

    // MHI
    func advance(_ ctx: UInt64, _ p: UInt64) -> UInt64 {
        let base = mem.r64(ctx + 12)
        return p + 16 >= base + mem.r64(ctx + 20) ? base : p + 16
    }
    func post(_ type: Int, code: Int, channel: Int = 0, pointer: UInt64 = 0, length: Int = 0, ring: Int = 0) {
        let ctx = reg64(0x60) + UInt64(ring * 44), p = mem.r64(ctx + 28)
        expect(p != mem.r64(ctx + 36), "event ring full")
        mem.write(p, cat(le64(pointer), le32(code << 24 | length), le32(channel << 24 | type << 16)))
        mem.w64(ctx + 28, advance(ctx, p))
    }
    func take(_ ctx: UInt64) -> (entry: UInt64, buffer: UInt64, length: Int)? {
        let p = mem.r64(ctx + 28)
        guard p != mem.r64(ctx + 36) else { return nil }
        mem.w64(ctx + 28, advance(ctx, p))
        return (p, mem.r64(p), Int(mem.r32(p + 8)) & 0xffff)
    }
    @discardableResult
    func deliver(_ m: [UInt8]) -> Bool {
        guard let t = take(reg64(0x58) + 21 * 44) else { return false }
        mem.write(t.buffer, m)
        post(0x22, code: 2, channel: 21, pointer: t.entry, length: m.count, ring: 1)
        return true
    }

    // QMI
    func toHost(_ m: [UInt8]) { expect(deliver(qrtr(1, (7, 60), (1, client), m))) }
    func route(_ m: [UInt8]) {
        let body = Array(m[32..<(32 + getLE(m, 20))])
        if getLE(m, 4) == 2 {
            deliver(qrtrCtl(2))
            if offerService { deliver(qrtrCtl(4, [0x45, 0x101, 7, 60])) }
            return
        }
        guard getLE(m, 4) == 1 else { return }
        client = getLE(m, 12)
        if getLE(m, 16) != 0 { deliver(qrtr(7, (7, 60), (1, client), words([7, 7, 60, 0, 0]))) }
        let id = getLE(body, 3, 2), f = qmiFields(body)
        requests.append(id)
        func reply(_ extra: [[UInt8]] = []) { toHost(qmi(2, getLE(body, 1, 2), id, [qtlv(2, [0, 0, 0, 0])] + extra)) }
        if refuse.contains(id) { toHost(qmi(2, getLE(body, 1, 2), id, [qtlv(2, [1, 0, 0x5a, 0])])); return }
        switch id {
        case 0x34:
            reply()
            toHost(ind(0x35, [qtlv(1, [UInt8(grants.count)] + grants.flatMap { cat(le32($0.0), le32($0.1), [0]) })]))
        case 0x36: granted = f[1]!; reply(); toHost(ind(0x37))
        case 0x24: reply([qtlv(0x10, words([2, 0xb])), qtlv(0x11, le32(255)), qtlv(0x14, text("SIM.1"))])
        case 0x25: downloads[Int(f[0x15]![0]), default: []] += f[0x13]![2...]; reply()
        case 0x3c:
            companion = mem.read(UInt64(getLE(f[1]!, 0, 8)), getLE(f[2]!, 0))
            reply(); toHost(ind(0x38))
        case 0x23:
            let s = f[0x17]!
            shadows = (0..<Int(s[0])).map { UInt64(getLE(s, 1 + $0 * 4)) }
            expect(f[0x11]![0] == 9 && f[0x12]![0] == 14)
            reply()
        case 0x22: mode = getLE(f[1]!, 0); reply()
        default: reply()
        }
    }

    // Rings
    static let bases: [UInt64: UInt64] = [
        0x1b8_0400: 0x1b8_0000, 0x1b8_3400: 0x1b8_3000, 0x1b8_3408: 0x1b8_3058, 0x1b8_5400: 0x1b8_5000,
        0x1b8_5408: 0x1b8_5058, 0x1b8_6400: 0x1b8_6000, 0x1b8_8400: 0x1b8_8000,
        0xa3_70b8: 0xa3_4d3c, 0xa3_7010: 0xa3_437c, 0xa4_6000: 0xa4_4900, 0xa3_70c8: 0xa3_4e08,
        0xa3_b028: 0xa3_8304, 0xa3_70e0: 0xa3_4f70, 0xa3_b088: 0xa3_88a4, 0xa3_b020: 0xa3_828c, 0xa3_b0a8: 0xa3_8a84,
        0xa3_b048: 0xa3_84e4, 0xa3_b050: 0xa3_855c, 0xa3_b058: 0xa3_85d4, 0xa3_b060: 0xa3_864c,
    ]
    func ring(_ hp: UInt64) -> SimRing {
        if let r = rings[hp] { return r }
        let b = SimChip.bases[hp]!
        let misc = reg(b + 0x10)
        expect(misc & 0x40 != 0, "ring \(String(hp, radix: 16)) disabled")
        let source = misc & 2 != 0
        let r = SimRing(mem, UInt64(reg(b)), reg(b + 4) >> 8, reg(b + 8) & 0xff, UInt64(reg(b + (source ? 0x1c : 0x14))))
        rings[hp] = r
        return r
    }

    func rang(_ bell: UInt64, _ v: Int) {
        let hp = SimChip.bases[bell] != nil ? bell : bell - 4
        let r = ring(hp)
        expect(v < r.size && v % r.entry == 0)
        r.host = v
        switch hp {
        case 0x1b8_5400:
            if !greeted && !silent { greeted = true; transport(0, hexBytes("0100 0200 7008 08 00")) }
        case 0x1b8_0400, 0x1b8_6400, 0x1b8_8400:
            while let d = r.take() {
                let f = mem.read(UInt64(getLE(d, 0)), getLE(d, 4) >> 16)
                let body = Array(f[8..<(8 + getLE(f, 2, 2))])
                expect(getLE(d, 8) == Int(f[0]))
                switch hp {
                case 0x1b8_0400: expect(f[0] == 0); setup(body)
                case 0x1b8_6400:
                    expect(f[0] == 2 && f[1] == 1)
                    if !holdCredits { transport(2, [], credit: (f.count + 2159) / 2160) }
                    control(body)
                default: expect(f[0] == 1 && f[1] == 0); dataControl(body)
                }
            }
        case 0xa4_6000:
            while let d = r.take() {
                sent.append((d, mem.read(UInt64(getLE(d, 0)), getLE(d, 16) & 0xffff)))
                if holdTransmit { held.append(d) } else { complete(d) }
            }
        case 0xa3_b020:
            while let d = r.take() {
                reorder.append(d)
                if !holdReorder && getLE(d, 8) & 0x1_0000 != 0 { ring(0xa3_b0a8).put(words([0, 0, getLE(d, 8) & 0xffff])) }
            }
        case 0xa3_7010:
            while let d = r.take() { returned.append(d) }
        default: break
        }
    }
    var greeted = false

    func complete(_ d: [UInt8], _ info: Int = 0) { ring(0xa3_70c8).put(Array(d[0..<8]) + le32(info)) }

    func transport(_ end: UInt8, _ p: [UInt8], credit: Int = 0) {
        let data = end == 1
        let bufs = ring(data ? 0x1b8_3400 : 0x1b8_5400), status = ring(data ? 0x1b8_3408 : 0x1b8_5408)
        let trailer: [UInt8] = credit > 0 ? [1, 4, 0, 0, end, UInt8(credit), 0, 0] : []
        let f = cat([end, credit > 0 ? 2 : 0], le16(p.count + trailer.count), [UInt8(trailer.count), 0, 0, 0], p, trailer)
        let b = bufs.take()!
        mem.write(UInt64(getLE(b, 0, 8)), f)
        status.put(le32(f.count << 16))
    }
    func event(_ id: Int, _ tlvs: [UInt8]...) { transport(2, wmi(id, tlvs)) }
    func htt(_ w: [Int]) { transport(1, words(w)) }

    func setup(_ m: [UInt8]) {
        if getLE(m, 0, 2) == 2 {
            let s = getLE(m, 2, 2)
            expect(getLE(m, 4, 2) == (s == 0x300 ? 8 : 0x200))
            transport(0, cat(le16(3), le16(s), [refuseConnect ? 1 : 0, s == 0x300 ? 1 : 2], le16(2048)))
            return
        }
        expect(getLE(m, 0) == 5)
        var low = [Int](repeating: 0, count: 32), high = [Int](repeating: 0, count: 14)
        for s in services {
            if s < 128 { low[s / 4] |= 1 << (s % 4) } else { high[(s - 128) / 32] |= 1 << (s % 32) }
        }
        event(1, wtlv(32, record(128, [36: 2, 40: 0x1, 56: 30])), wtlv(16, words(low)))
        event(3, wtlv(559, words([256] + high[0..<4])), wtlv(16, words(Array(high[4...]))))
        if services.contains(77) {
            let caps = radios.flatMap { wtlv(528, record(200, [0: $0.mode, 16: $0.bands, 28: 0x3003, 48: 3, 52: 3, 60: 0x3003, 80: 3, 84: 3])) }
            let limits = record(40, [24: 2402, 28: 2482, 32: 5170, 36: 5835])
            event(0x4009, wtlv(428, zeros(20)), wtlv(18, caps), wtlv(18, wtlv(531, limits)))
        }
        if services.contains(220) { event(0x4022, wtlv(820, record(40, [28: 1]))) }
    }

    func rules(_ country: String, status: Int = 0) {
        func rule(_ lo: Int, _ hi: Int, _ dBm: Int, _ flags: Int) -> [UInt8] { wtlv(608, words([lo | hi << 16, 80 | dBm << 16, flags, 0])) }
        var h = record(120, [0: status, 48: 1, 52: 3])
        h.replaceSubrange(8..<10, with: text(country))
        event(0x3a003, wtlv(938, h), wtlv(18, cat(rule(2402, 2472, 20, 0), rule(5170, 5250, 23, 0),
                                                  rule(5250, 5330, 23, 8), rule(5735, 5835, 30, 1))))
    }

    func receiveManagement(_ f: [UInt8], mhz: Int = 2437, channel: Int = 0, status: Int = 0, length: Int? = nil) {
        event(0x7001, wtlv(44, record(68, [0: channel, 4: 45, 16: length ?? f.count, 20: status, 64: mhz])), wtlv(17, padded(f)))
    }

    func control(_ m: [UInt8]) {
        commands.append(m)
        let r = records(m), b = r[0].body
        switch getLE(m, 0) {
        case 1:
            event(2, wtlv(35, record(36, mac: sta, at: 24, [32: readyStatus])))
            if announceRules && services.contains(281) { rules("US") }
        case 0x405d: event(0x4038, wtlv(1403, words([0, 0])))
        case 0x3a001: rules(String(decoding: b[4..<6], as: UTF8.self), status: rulesStatus)
        case 0x3001:
            scanID = getLE(b, 0)
            event(0x3001, wtlv(36, words([1, 0, 0, 1, scanID, 0])))
            receiveManagement(beacon())
            if !holdScan { event(0x3001, wtlv(36, words([2, 0, 0, 1, scanID, 0]))) }
        case 0x3002: event(0x3001, wtlv(36, words([2, 1, 0, 1, getLE(b, 4), 0])))
        case 0x6001:
            guard mapPeers else { return }
            let a = Array(b[4..<10])
            htt([3 | 1 << 16, getLE(mac(sta), 0), getLE(mac(sta), 4, 2)])
            let tail = mapKind == 43 ? [0x123 | 0x2a << 16] : [0x2a, 0]
            transport(1, cat(le32(mapKind | 5 << 16), a, le16(mapKind == 43 ? 0 : 0x123), words(tail)))
        case 0x6002:
            htt([31 | 5 << 16, 0, 0, 0])
            event(0x6007, wtlv(451, zeros(12)))
        case 0x6013:
            let q = UInt64(getLE(b, 16, 8))
            expect(mem.r32(q) == 0xddbe_ef84 && Int(mem.r32(q + 4)) == getLE(b, 12), "queue descriptor")
        case 0x5003: event(0x5001, wtlv(40, words([0, 0, 0, startStatus])))
        case 0x5006: event(0x5002, wtlv(41, le32(0)))
        case 0x5002: event(0x5006, wtlv(452, le32(0)))
        case 0x6005: event(0x6006, wtlv(434, zeros(12)))
        case 0x5009: event(0x5003, wtlv(42, record(24, [20: keyStatus])))
        case 0x7008:
            let n = getLE(b, 20)
            let f = mem.read(UInt64(getLE(b, 12, 8)), n)
            expect(Array(r[1].body[0..<getLE(b, 24)]) == Array(f[0..<min(n, 64)]))
            management.append(f)
            if !holdManagement { event(0x7006, wtlv(423, words([getLE(b, 4), 0, 0, 0]))) }
        default: break
        }
    }

    func dataControl(_ m: [UInt8]) {
        dataCommands.append(m)
        let w = getLE(m, 0)
        switch w & 0xff {
        case 0: htt([dataVersion])
        case 11:
            expect(m.count == 52)
            let source = w >> 24 != 0, info = getLE(m, 12)
            let hp = UInt64(getLE(m, 16, 8)), tp = UInt64(getLE(m, 24, 8))
            let r = SimRing(mem, UInt64(getLE(m, 4, 8)), info & 0xffff, (info >> 16) & 0xff, source ? tp : hp)
            r.hostPointer = source ? hp : tp
            firmwareRings[w >> 8] = r
        case 12: expect(m.count == 68)
        default: expect(false, "unknown data command")
        }
    }

    var ids: [Int] { commands.map { getLE($0, 0) } }
    func last(_ id: Int) -> [(tag: Int, body: [UInt8])] { records(commands.last { getLE($0, 0) == id }!) }
    func params(_ id: Int, at o: Int = 4) -> [Int: Int] {
        var out: [Int: Int] = [:]
        for m in commands where getLE(m, 0) == id { out[getLE(m, 8 + o)] = getLE(m, 12 + o) }
        return out
    }
    var refill: SimRing { firmwareRings[0x2_0500]! }

    func fill(_ x: Received) -> [UInt8] {
        let d = refill.take()!
        expect((getLE(d, 4) >> 8) & 0xf == 6)
        let fc = x.control ?? (x.format < 2 ? getLE(x.frame, 0, 2) : 0x0208)
        var b = zeros(400)
        putLE(&b, 50, x.pad << 10, 2)
        putLE(&b, 80, x.length ?? x.frame.count)
        putLE(&b, 84, x.format << 8)
        putLE(&b, 128, x.flags | (x.to >> 40 & 1 != 0 ? 4 : 0))
        putLE(&b, 132, x.status)
        putLE(&b, 144, 0xc2 << 1)
        putLE(&b, 164, x.pn, 8)
        putLE(&b, 180, (x.pn > 0 ? 6 : 7) << 2 | x.tid << 15)
        putLE(&b, 194, x.peer, 2)
        putLE(&b, 196, 0x20f)
        putLE(&b, 200, x.key)
        putLE(&b, 208, fc, 2)
        b.replaceSubrange(212..<224, with: mac(x.to) + mac(x.from))
        b += zeros(x.pad) + x.frame
        mem.write(UInt64(getLE(d, 0)), Array(b.prefix(2048)))
        return d
    }
    func receive(_ x: Received, ring k: Int = 0, info: Int = 2) {
        ring(0xa3_b048 + UInt64(k * 8)).put(fill(x) + words([1 | x.tid << 28, x.peer, x.msdu, 0, 0, info]))
    }
    func receiveAside(_ x: Received, info: Int = 2) {
        ring(0xa3_70e0).put(fill(x) + words([info, 1, x.peer, x.msdu, 0, 0]))
    }
}

func inbound(to: UInt64 = sta, from: UInt64 = ap, secure: Bool = false, _ type: Int = 0x0800, _ body: [UInt8] = pattern(40)) -> [UInt8] {
    cat(header(secure ? 0x4208 : 0x0208, to, from, far), snap, be16(type), body)
}

// MARK: - Harness

typealias Driver = QCAWirelessDriver<SimChip, SimConfig, MockClock, MockDMA, MockFirmware>

final class Rig {
    let chip: SimChip
    let clock = MockClock()
    let driver: Driver
    let out = bytes(2560)

    init(_ files: MockFirmware = firmwareFiles(), _ options: QCAWirelessOptions = QCAWirelessOptions(),
         _ setup: (SimChip) -> Void = { _ in }) {
        chip = SimChip()
        setup(chip)
        clock.step = 5000
        var o = options
        o.timeout = 400_000
        var a = arena(Driver.storageNeeded)
        driver = Driver(bar: chip, config: chip.config, clock: clock, dma: chip.mem, firmware: files, arena: &a, options: o)!
    }
    static func up(_ setup: (SimChip) -> Void = { _ in }) -> Rig {
        let r = Rig(firmwareFiles(), QCAWirelessOptions(), setup)
        let s = r.driver.power(true)
        check(s == .success, rendered { r.driver.describe(&$0) })
        return r
    }
    var d: QCAWirelessDiagnostics { driver.diagnostics }

    func next() -> (WirelessLinkEvent, [UInt8]) {
        let e = driver.nextEvent(into: out)
        switch e {
        case .management(let n, _, _), .data(let n, _): return (e, Array(out[0..<n]))
        default: return (e, [])
        }
    }
    func event() -> WirelessLinkEvent { next().0 }
    func join(_ b: [UInt8] = beacon(), _ mhz: UInt16 = 2437) -> DriverStatus { driver.prepareJoin(network(mhz), beacon: keep(b)) }
    func associate(_ secure: Bool = true, _ r: [UInt8] = assocResponse()) -> DriverStatus {
        driver.associated(association(secure), response: keep(r))
    }
    func key(_ i: UInt8 = 0, _ c: WirelessCipher = .ccmp128, pairwise: Bool = true, n: Int = 16, counter: UInt64 = 0) -> DriverStatus {
        driver.installKey(index: i, cipher: c, pairwise: pairwise, key: keep(pattern(n)), receiveCounter: counter)
    }
    func send(_ e: [UInt8]) -> DriverStatus { driver.sendData(keep(e)) }
    func manage(_ f: [UInt8]) -> DriverStatus { driver.sendManagement(keep(f)) }
    func connect(secure: Bool = true) {
        check(join() == .success && associate(secure) == .success)
        if secure { check(key() == .success && key(1, pairwise: false, counter: 100) == .success) }
        check(driver.authorize() == .success)
    }
}

// MARK: - Tests

@main
struct WiFiTests {
    static func main() {
        powerSequencing(); pciGlue(); firmwareSelection(); memoryGrants()
        bringUp(); bringUpFailures(); scanning(); joining(); managementFrames(); keys()
        transmit(); receive(); replay(); recycling(); leaving(); malformed()
        print("wifi tests: \(checksRun) checks passed")
    }

    static func powerSequencing() {
        let res = MockResources(), clock = MockClock()
        clock.step = 5000
        var p = WCNPowerSequencer(resources: res, clock: clock)
        check(p.set(.wifi, on: true) == .success && p.isOn(.wifi) && !p.isOn(.bluetooth) && p.step == .on)
        check(res.log == ["pins default on", "pin wlan-enable 0", "pin bt-enable 0", "supply vdd on", "supply vddio on",
                          "supply vddio1p2 on", "supply vddaon on", "supply vdddig on", "supply vddrfa1p2 on",
                          "supply vddrfa1p8 on", "clock  on", "pin wlan-enable 1"], "\(res.log)")
        check(clock.t >= 150_000)
        res.log = []
        check(p.set(.wifi, on: true) == .success && res.log.isEmpty)
        check(p.set(.bluetooth, on: true) == .success && res.log == ["pin bt-enable 1"])
        res.log = []
        check(p.set(.wifi, on: false) == .success && res.log == ["pin wlan-enable 0"] && p.isOn(.bluetooth))
        res.log = []
        check(p.set(.bluetooth, on: false) == .success)
        check(res.log.prefix(3) == ["pin bt-enable 0", "clock  off", "supply vddrfa1p8 off"] && res.log.last == "supply vdd off")
        res.log = []; res.failing = ["vdddig"]
        check(p.set(.wifi, on: true) == .fault && p.step == .supply && p.failedSupply == 4 && !p.isOn(.wifi))
        check(res.log.suffix(4) == ["supply vddaon off", "supply vddio1p2 off", "supply vddio off", "supply vdd off"])
        res.failing = ["wlan-enable"]
        check(p.set(.wifi, on: true) == .fault && p.step == .enable && res.log.last == "supply vdd off")
        res.failing = []
        var a = arena()
        let shared = a.place(p)!
        var w = WCNFunctionResources(shared, .wifi), b = WCNFunctionResources(shared, .bluetooth)
        check(w.setSupply("vddwlcx", on: true) == .success && shared.pointee.isOn(.wifi))
        check(w.setSupply("vddpcie0p9", on: true) == .success && w.setSupply("vddwlcx", on: false) == .success)
        check(shared.pointee.isOn(.wifi) && w.setSupply("bogus", on: true) == .unsupported)
        check(b.setSupply("vddpcie1p8", on: true) == .unsupported && b.setSupply("vddrfa0p8", on: true) == .success)
        check(w.setSupply("vddpcie0p9", on: false) == .success && !shared.pointee.isOn(.wifi) && shared.pointee.isOn(.bluetooth))
    }

    static func pciGlue() {
        let c = SimChip(), k = MockClock()
        k.step = 5000
        var p = QCAWirelessPCI(bar: c, config: c.config, clock: k)
        check(p.identify() == .success && p.subVendor == 0x17aa && p.subDevice == 0xe0e9 && p.version == 0x200)
        check(c.config.words[4] == 6 && p.hasMSI)
        p.regs.write32(77, 0xa3_8000)
        check(c.regs[0xa3_8000] == 77 && c.regs[0x310c] == 0x4000_0014 && p.regs.read32(0xa3_8000) == 77)
        check(p.regs.read32(0x1e0_e108) == 0x0100_0000 && p.regs.read32(0x200_0000) == 0xffff_ffff)
        check(p.reset(cold: true) == .success && c.resets == 1 && c.regs[0x310c] == 0x4000_003f)
        p.holdLink(); check(c.config.words[0x80] == 0x40)
        check(p.enableMSI(nil) == .notReady && p.enableMSI(QCAWirelessMSI(address: 2, data: 0)) == .invalidArgument)
        let m = QCAWirelessMSI(address: 0x1_0800_0040, data: 0x20, vectors: 16)
        check(p.enableMSI(m) == .success && p.msi == m)
        check(c.config.words[0x54] == 0x0800_0040 && c.config.words[0x58] == 1 && c.config.words[0x5c] == 0x20)
        check(c.config.words[0x50]! >> 16 == 0xc9)
        check(m.engine(0) == 0x23 && m.ring(9) == 0x29 && QCAWirelessMSI(address: 0, data: 7).ring(3) == 7)
        check(p.enableMSI(nil) == .success && p.msi == m)
        p.shutdown()
        check(c.config.words[0x80] == 0x43 && c.config.words[0x50]! & 0x1_0000 == 0)
        c.regs[0x1b0_0000] = 0x100; check(p.identify() == .unsupported && p.lastError == 0x100)
        c.regs[0x1b0_0000] = 0xffff_ffff; check(p.identify() == .fault)
        c.config.words[0] = 0x1103_17cb; check(p.identify() == .unsupported)
        var q = QCAWirelessPCI(bar: c, config: c.config, clock: k, bus: 2)
        check(q.identify() == .notReady)
    }

    static func firmwareSelection() {
        typealias F = QCAWirelessFiles
        check(F.isCombinedImage(keep(elf())))
        let good = elf()
        check((0..<200).allSatisfy { !F.isCombinedImage(keep(Array(good[0..<$0]))) })
        for (o, v) in [(0, 0), (4, 2), (18, 3), (42, 56), (44, 0), (31, 0x7f), (52 + 32 + 27, 0), (52 + 64 + 27, 0), (52 + 96 + 27, 7)] {
            var bad = good; bad[o] = UInt8(v)
            check(!F.isCombinedImage(keep(bad)), "offset \(o)")
        }
        check(!F.isCombinedImage(keep(elf(600 << 10, [(2, 4096, 256), (3, 512 << 10, 1024), (0, 8192, 100)]))))
        let f = firmwareFiles()
        check(F.images(f)?.source == .split && F.images(MockFirmware()) == nil)
        f.files[home + "firmware-2.bin"] = keep(container("QCOM-ATH12K-FW", [blob(2, good), blob(3, [1, 2, 3, 4])]))
        check(F.images(f)?.source == .container && F.images(f)?.companion.count == 4)
        f.files[home + "firmware-2.bin"] = keep(container("QCOM-ATH12K-FW", [blob(2, [1, 2, 3]), blob(3, [1])]))
        check(F.images(f)?.source == .split)
        check(F.images(MockFirmware(["amssall_hmt.bin": good, home + "m3.bin": [1]]))?.source == .captured)
        check(F.images(MockFirmware(["amssall_hmt.bin": good])) == nil)

        var info = QCAWirelessDiagnostics().info; info.chip = 2
        func pick(_ s: MockFirmware, _ sub: UInt16 = 0x17aa, _ v: String = "", reg: Bool = false) -> QCAWirelessBoardMatch? {
            F.select(s, subVendor: sub, subDevice: 0xe0e9, info: info, variant: HardwareName(keep(v))!, regulatory: reg)?.match
        }
        check(pick(f) == .exact && pick(f, 0x17aa, "LE_X13S") == .variant && pick(f, 0x17aa, "other") == .exact)
        check(pick(f, 0x105b) == .generic && pick(f, reg: true) == .generic)
        let plain = MockFirmware([home + "board.bin": [1, 2]])
        check(pick(plain) == .file && pick(plain, reg: true) == nil)
        info.chip = 9
        check(pick(f) == nil)
    }

    static func memoryGrants() {
        let c = MockChannel(), k = MockClock()
        k.step = 500_000
        var a = arena()
        var l = QCAWirelessLoader(QMIClient(channel: c, clock: k, arena: &a)!)
        func ask(_ g: [(Int, Int)]) -> [UInt8] { ind(0x35, [qtlv(1, [UInt8(g.count)] + g.flatMap { cat(le32($0.0), le32($0.1), [0]) })]) }
        func reply(_ r: [UInt8], _ res: [UInt8] = [0, 0, 0, 0]) -> [UInt8] { qmi(2, getLE(r, 1, 2), getLE(r, 3, 2), [qtlv(2, res)]) }
        c.reply = { r in
            qmiFields(r)[1] == [0] ? [reply(r, [1, 0, 0, 0]), ask([(0x4_0000, 1), (0x4_0000, 1)])] : [reply(r), ind(0x37)]
        }
        // A refused large chunk is asked for again in pieces.
        c.inbox = [ask([(0x10_0000, 1)])]
        var seen: [Int] = []
        check(l.provideChunks { i, n, _ in seen.append(i); return n > 0x8_0000 ? nil : 0x1000 * UInt64(i + 1) } == .success)
        check(seen == [0, 0, 1] && qmiFields(c.sent[1])[1]!.count == 35)
        c.inbox = [ask([(0x1000, 2), (0x2000, 4)])]
        check(l.provideChunks { _, _, _ in 0x8000 } == .success)
        check(qmiFields(c.sent.last!)[1] == cat([2], le64(0), le32(0), le32(2), [0], le64(0x8000), le32(0x2000), le32(4), [0]))
        c.inbox = [ask([(0x1000, 1)])]; check(l.provideChunks { _, _, _ in UInt64?.none } == .exhausted)
        c.inbox = [ind(0x35, [qtlv(1, [1, 0, 0])])]; check(l.provideChunks { _, _, _ in 0 } == .fault)
        c.inbox = [ask([(0x10_0000, 1)])]
        c.reply = { [reply($0), ask([(0x10_0000, 1)])] }
        check(l.provideChunks { _, _, _ in UInt64?.none } == .exhausted)
        c.inbox = []; c.reply = { [reply($0, [1, 0, 0x5e, 0])] }
        l.probe()
        check(getLE(c.sent.last!, 3, 2) == 0x57 && l.client.timeout == 10_000_000)
    }

    static func bringUp() {
        let r = Rig()
        check(!r.driver.isRunning && r.driver.beginScan() == .notReady && r.event() == .none)
        check(r.driver.power(true) == .success, rendered { r.driver.describe(&$0) })
        let c = r.chip
        check(r.driver.isRunning && r.d.step == .running && r.d.bootStage == 6 && r.driver.address == sta)
        check(r.d.image == .split && r.d.board == .exact && r.d.regulatory == .generic && r.d.info.chip == 2)
        check(c.image == elf() && c.primary == 8192 && c.companion == pattern(3000, 5) && c.mode == 0)
        check(c.requests == [0x57, 0x20, 0x34, 0x36, 0x24, 0x25, 0x25, 0x25, 0x3c, 0x2f, 0x23, 0x22])
        check(c.downloads[0] == boardData && c.downloads[4] == [7, 7, 7, 7] && r.d.grantedBytes == 0x2_0000)
        check(c.mem.used - 0x2_0000 - (512 << 10) - 3000 == Driver.deviceMemoryNeeded)
        check(Set(c.shadows.map { SimChip.bases[$0] != nil ? $0 : $0 - 4 }) == Set(SimChip.bases.keys))
        // Hardware setup.
        check(c.reg(0xa3_8000) & 0xc == 0xc && c.reg(0xa3_800c) == 0x4321_4321 && c.reg(0xa4_408c) == 0x4a02)
        check(c.reg(0xa3_8b08) == 100_000 && c.reg(0xa3_4d3c + 0x10) == 0x43)
        let idle = c.mem.read(UInt64(c.reg(0xa3_4d3c)), 16)
        check(getLE(idle, 4) == 0x100 && getLE(idle, 8) == getLE(idle, 0) + 128 && getLE(idle, 12) == 0x8100)
        check(c.reg(0xa3_84e4 + 0x48) != 0) // interrupt messages land in scratch memory
        // Control setup.
        let start = c.last(1)
        check(start.map(\.tag) == [74, 75, 18] && start[1].body.count == 288)
        check(getLE(start[1].body, 28) == 3 && getLE(start[1].body, 268) == 0x40210 && getLE(start[1].body, 272) == 0x10)
        check(c.dataCommands[0] == hexBytes("00000000 05040200"))
        check(Set(c.firmwareRings.keys) == [0x2_0500, 0x1_0001, 0x1_0002, 0x0_0701, 0x1_0101, 0x1_0102])
        check(c.dataCommands.suffix(2).map { getLE($0, 0) } == [0x1400_010c, 0x1400_020c])
        check(getLE(c.dataCommands.last!, 4) == 2048 && getLE(c.dataCommands.last!, 28) == 400 | 272 << 16)
        check(c.refill.available == 512 && c.firmwareRings[0x1_0102]!.available == 8)
        check(c.params(0x4003)[1] == 3 && c.params(0x4003)[2] == 3)
        // 11 low channels and 8 high ones; the disabled range is left out.
        check(r.d.country == 0x5553 && r.d.channels == 19)
        let list = records(c.last(0x3003)[1].body, from: 0)
        check(list.count == 19 && getLE(list[0].body, 0) == 2412 && getLE(list[0].body, 16) == 40 << 8 | 40 << 16)
        check(getLE(list[15].body, 0) == 5260 && getLE(list[15].body, 12) & 0x480 == 0x480)
        let create = c.last(0x5001)
        check(getLE(create[0].body, 4) == 2 && Array(create[0].body[12..<18]) == mac(sta))
        check(records(create[1].body, from: 0).map(\.body) == [words([0, 2, 2]), words([1, 2, 2])])
        check(c.params(0x5008)[48] == 1 && c.params(0x5008)[91] == 1)
        check(rendered { r.driver.describe(&$0) }.hasPrefix("wcn7850") && rendered { r.driver.describe(&$0) }.hasSuffix("\n"))
        // Unsolicited indications do not clog the link.
        check((0..<40).allSatisfy { _ in defer { r.driver.poll() }; return c.deliver(qrtr(1, (7, 60), (1, c.client), ind(0x99))) })
        // Power cycling reuses memory.
        let used = c.mem.used
        check(r.driver.power(true) == .success && c.resets == 1)
        check(r.driver.power(false) == .success && !r.driver.isRunning && r.d.step == .off && c.ids.last == 0x5002)
        c.greeted = false
        check(r.driver.power(true) == .success && c.mem.used == used && c.resets == 3)

        // Older firmware without extended capabilities or rules.
        var o = QCAWirelessOptions(); o.address = far
        let old = Rig(firmwareFiles(), o) { $0.services = []; $0.refuse = [0x57] }
        check(old.driver.power(true) == .success && old.driver.address == far && old.d.channels == 38 && old.d.country == 0)
        // Radios of the preferred mode share the bands between them.
        let split = Rig.up { $0.radios = [(0, 2), (5, 1), (5, 2), (3, 2), (3, 2)] }
        check(split.d.channels == 19 && rendered { split.driver.describeChannels(&$0) }.hasPrefix("wcn7850-channels country=US low=11 high=8 bands=3"))
        let newer = Rig.up { $0.services += [365, 421, 520] }
        check(newer.chip.ids.contains(0x405d) && getLE(newer.chip.last(1)[1].body, 268) == 0x44_0220)
        var small = arena(4096)
        check(Driver(bar: c, config: c.config, clock: r.clock, dma: c.mem, firmware: MockFirmware(), arena: &small) == nil)
    }

    static func bringUpFailures() {
        func fails(_ s: DriverStatus, _ step: QCAWirelessStep, _ files: MockFirmware = firmwareFiles(), line: UInt = #line,
                   _ setup: (SimChip) -> Void = { _ in }) -> Rig {
            let r = Rig(files, QCAWirelessOptions(), setup)
            let got = r.driver.power(true)
            check(got == s && r.d.step == step && r.d.status == s && !r.driver.isRunning,
                  rendered { r.driver.describe(&$0) }, line: line)
            return r
        }
        check(fails(.notReady, .files, MockFirmware()).chip.resets == 0)
        _ = fails(.unsupported, .identify) { $0.config.words[0] = 0x1234 }
        _ = fails(.exhausted, .memory) { $0.mem.limit = 100_000 }
        _ = fails(.exhausted, .memory) { $0.mem.next = 0x1_0000_0000 }
        let b = fails(.fault, .boot) { $0.bootStatus = 3 << 30 }
        check(b.d.bootStage == 1 && b.d.code == 0xef0e_0003 && b.chip.resets == 2)
        check(b.d.link?.error == 0xef0e_0003 && rendered { b.driver.describe(&$0) }.contains("\nmhi ctrl=0x2"))
        _ = fails(.timedOut, .router) { $0.offerService = false }
        check(fails(.fault, .register) { $0.refuse = [0x34] }.d.code == 0x5a)
        _ = fails(.exhausted, .grant) { $0.grants = [(0x1000_0000, 1)] }
        _ = fails(.fault, .capabilities) { $0.refuse = [0x24] }
        _ = fails(.notReady, .board, MockFirmware([home + "amss.bin": elf(), home + "m3.bin": [1]]))
        _ = fails(.fault, .companion) { $0.refuse = [0x3c] }
        _ = fails(.fault, .mission) { $0.refuse = [0x23] }
        _ = fails(.timedOut, .transport) { $0.silent = true }
        _ = fails(.fault, .connect) { $0.refuseConnect = true }
        check(fails(.fault, .ready) { $0.readyStatus = 5 }.d.code == 5)
        _ = fails(.unsupported, .dataVersion) { $0.dataVersion = 2 << 16 }
        // A failed attempt can be retried.
        b.chip.bootStatus = 2 << 30
        check(b.driver.power(true) == .success && b.d.code == 0)
    }

    static func scanning() {
        let r = Rig.up(), c = r.chip
        check(r.driver.setCountry(0x7573) == .invalidArgument)
        check(r.driver.setCountry(0x5553) == .success && !c.ids.contains(0x3a001))
        check(r.driver.setCountry(0x4445) == .success && r.d.country == 0x4445 && c.ids.last == 0x3003)
        check(c.last(0x3a001)[0].body == words([0, 0x4544]))
        c.rulesStatus = 3
        check(r.driver.setCountry(0x5a5a) == .unsupported && r.d.country == 0x4445)

        check(r.driver.beginScan() == .success && r.driver.beginScan() == .busy)
        let s = c.last(0x3001)
        check(s.map(\.tag) == [77, 16, 19, 19, 17] && s[0].body.count == 156 && getLE(s[0].body, 64) == 19)
        check(getLE(s[1].body, 0) == 2412 && getLE(s[1].body, 72) == 5320 && Array(s[3].body[0..<6]) == mac(everyone))
        let (e, f) = r.next()
        check(e == .management(length: beacon().count, frequencyMHz: 2437, signalDBm: -50) && f == beacon())
        check(r.event() == .scanDone && r.event() == .none)

        // A scan firmware never finishes.
        c.holdScan = true
        check(r.driver.beginScan() == .success)
        _ = r.next()
        r.clock.t += 12_000_000
        check(r.event() == .scanDone && c.ids.last == 0x3002 && r.d.scanReason == 0xffff)
        // Joining interrupts a scan.
        check(r.driver.beginScan() == .success)
        _ = r.next()
        check(r.join() == .success && r.event() == .scanDone && c.ids.contains(0x3002))
        check(r.driver.beginScan() == .busy && r.driver.leave() == .success)
        // Rules that change on their own reach firmware at the next poll.
        c.rules("FR"); r.driver.poll()
        check(r.d.country == 0x4652 && c.ids.last == 0x3003)
    }

    static func joining() {
        let r = Rig.up(), c = r.chip
        check(r.associate() == .notReady && r.manage(beacon()) == .notReady && r.key() == .notReady)
        check(r.driver.authorize() == .notReady && r.send(ethernet()) == .notReady && r.driver.leave() == .success)
        check(r.driver.prepareJoin(network(2437, everyone), beacon: keep(beacon())) == .invalidArgument)
        check(r.join(assocResponse()) == .invalidArgument && r.join(beacon(), 5745) == .unsupported)

        c.commands = []
        check(r.join() == .success && r.join() == .busy)
        check(c.ids == [0x6001, 0x6004] + [Int](repeating: 0x6013, count: 17) + [0x5003])
        check(c.last(0x6001).map(\.tag) == [97, 18] && c.params(0x6004, at: 12) == [19: 3])
        let q = c.last(0x6013)[0].body
        check(getLE(q, 12) == 16 && getLE(q, 24) == 16 && getLE(q, 28) == 1 && getLE(q, 32) == 1)
        let queue = UInt64(getLE(q, 16, 8))
        check(c.mem.r32(queue + 8) == 0x800_0103 && c.mem.r32(queue - 2048 + 8) == 0x800_0803 && c.mem.r32(queue - 2048 + 128) == 0xadbe_ef94)
        let start = c.last(0x5003)
        check(start.map(\.tag) == [88, 80, 18] && getLE(start[0].body, 8) == 100 && getLE(start[0].body, 12) == 3)
        check(getLE(start[0].body, 72) == 2 && getLE(start[1].body, 0) == 2437 && getLE(start[1].body, 12) == 31)

        check(r.associate(true, beacon()) == .invalidArgument)
        var other = association(); other.bssid = far
        check(r.driver.associated(other, response: keep(assocResponse())) == .invalidArgument)
        c.commands = []
        check(r.associate() == .success && r.associate() == .busy)
        check(Array(c.ids.prefix(3)) == [0x6005, 0x6004, 0x5005])
        let a = c.last(0x6005), p = a[0].body
        check(a.count == 13 && a[0].tag == 101 && p.count == 244 && a[3].tag == 102)
        check(Array(p[0..<6]) == mac(ap) && getLE(p, 12) == 1 && getLE(p, 16) == 5 && getLE(p, 24) == 0x431)
        check(getLE(p, 20) == 0x821_1006 && getLE(p, 32) == 0x2d && getLE(p, 36) == 65535 && getLE(p, 40) == 4)
        check(getLE(p, 44) == 0xd && getLE(p, 48) == 2 && getLE(p, 56) == 5 && getLE(p, 68) == 8 && getLE(p, 72) == 16)
        check(a[1].body == [0x82, 0x84, 0x8b, 0x96, 12, 24, 48, 108] && a[2].body == Array(0..<16))
        check(c.last(0x5005)[0].body == record(32, mac: ap, at: 8, [4: 5]))
        check(c.params(0x5008) == [71: 3, 3: 100, 13: 3, 7: 2, 8: 2])
        check(r.driver.leave() == .success)

        // A legacy open network at 5 GHz, with the newer mapping message.
        c.mapKind = 43
        let legacy = [ie(1, [0x8c, 0x98, 0xb0, 108])]
        check(r.join(beacon(legacy), 5180) == .success && getLE(c.last(0x5003)[1].body, 12) == 24)
        check(r.associate(false, assocResponse(legacy)) == .success)
        let l = c.last(0x6005)
        check(getLE(l[0].body, 20) == 1 && getLE(l[0].body, 56) == 0 && getLE(l[0].body, 48) == 1 && l[2].body.isEmpty)
        check(r.driver.authorize() == .success && r.send(ethernet()) == .success && getLE(c.sent[0].desc, 24) == 0xa0_0123)
        check(r.driver.leave() == .success)

        // Failures unwind.
        c.startStatus = 4
        check(r.join() == .fault && r.d.code == 4 && c.ids.last == 0x6002)
        c.startStatus = 0; c.mapPeers = false
        check(r.join() == .timedOut && c.ids.last == 0x6002)
        c.mapPeers = true
        check(r.join() == .success)
    }

    static func managementFrames() {
        let r = Rig.up(), c = r.chip
        check(r.join() == .success)
        let auth = cat(header(0xb0, ap, sta, ap), [0, 0, 1, 0, 0, 0])
        check(r.manage(auth) == .success && c.management == [auth] && r.d.managementSent == 1)
        check(r.manage([1, 2, 3]) == .invalidArgument && r.manage(inbound()) == .invalidArgument)
        check(r.manage(auth + zeros(2000)) == .invalidArgument)

        // The driver adds its own capabilities to association requests.
        let head = cat(header(0x00, ap, sta, ap), le16(0x431), le16(5), ie(0, text("home")), rates, rsn)
        let ext = ie(127, [0, 0, 8, 0])
        check(r.manage(head + ext) == .success)
        let mine = ie(45, cat(le16(0x002d), [3, 0xff, 0xff], zeros(10), [1], zeros(10)))
        check(c.management[1] == cat(head, mine, ext, hexBytes("dd07 0050f202 000100")))
        check(r.manage(head) == .success && c.management[2] == cat(head, mine, hexBytes("dd07 0050f202 000100")))

        // Buffers are bounded while completions are outstanding.
        r.driver.poll()
        c.holdManagement = true
        check((0..<8).allSatisfy { _ in r.manage(auth) == .success } && r.manage(auth) == .busy)
        c.event(0x7006, wtlv(423, words([3, 1, 0, 0])))
        check(r.manage(auth) == .success && r.d.managementFailed == 1)
        for i in 0..<8 { c.event(0x7006, wtlv(423, words([i, 0, 0, 0]))) }
        c.holdManagement = false

        // Reception, including frames that wrap the queue.
        let reply = cat(header(0xb0, sta, ap, ap), [0, 0, 2, 0, 0, 0])
        c.receiveManagement(reply, mhz: 0, channel: 36)
        check(r.next() == (.management(length: 30, frequencyMHz: 5180, signalDBm: -50), reply))
        c.receiveManagement(reply, status: 1); c.receiveManagement(inbound())
        check(r.event() == .none && r.d.dropped == 1)
        check((0..<60).allSatisfy { i in
            let f = reply + pattern(1500 + i, i)
            c.receiveManagement(f)
            return r.next().1 == f
        })
        c.receiveManagement(reply)
        check(r.driver.nextEvent(into: bytes(10)) == .none && r.d.dropped == 2)
        for _ in 0..<130 { c.receiveManagement(reply); r.driver.poll() }
        check(r.d.overflowed == 6)
        var n = 0
        while r.event() != .none { n += 1 }
        check(n == 124)

        // Protected management frames.
        let deauth = cat(header(0x40c0, ap, sta, ap), [3, 0])
        check(r.manage(deauth) == .notReady)
        check(r.associate() == .success && getLE(c.last(0x6005)[0].body, 28) == 5 && r.key() == .success)
        check(r.manage(deauth) == .success)
        check(c.management.last == cat(header(0x40c0, ap, sta, ap), hexBytes("0100 0020 00000000"), [3, 0], zeros(8)))
        let back = cat(header(0x40c0, sta, ap, ap), hexBytes("0500 0020 00000000"), [7, 0], zeros(8))
        c.receiveManagement(back); c.receiveManagement(back)
        check(r.next().1 == cat(header(0x40c0, sta, ap, ap), [7, 0]) && r.event() == .none && r.d.replayed == 1)
    }

    static func keys() {
        let r = Rig.up(), c = r.chip
        check(r.join() == .success && r.associate() == .success)
        check(r.key(1, pairwise: false) == .notReady && r.key(n: 15) == .invalidArgument && r.key(4) == .invalidArgument)
        check(r.key(0, .gcmp256) == .invalidArgument && r.key(counter: 1 << 48) == .invalidArgument)
        check(r.key(4, .bipCMAC128) == .invalidArgument && r.key(1, .bipCMAC128, pairwise: false) == .invalidArgument)
        c.keyStatus = 2
        check(r.key() == .fault && r.d.code == 2)
        c.keyStatus = 0
        check(r.key() == .success)
        var k = c.last(0x5009)
        check(k[0].tag == 96 && k[0].body == record(100, mac: ap, at: 4, [20: 4, 80: 16]) && k[1].body == pattern(16))
        check(c.reorder.count == 17 && getLE(c.reorder[0], 0) == 0x153 << 1 | 36 << 10)
        check(getLE(c.reorder[0], 16) == 0x6288_0000 && getLE(c.reorder[0], 20) == 0x800_0000 && getLE(c.reorder[0], 24) == 0x401)
        check(r.key(2, .gcmp256, pairwise: false, n: 32, counter: 0x1234_5678_9abc) == .success)
        k = c.last(0x5009)
        check(k[0].body == record(100, mac: ap, at: 4, [12: 2, 16: 1, 20: 9, 24: 0x5678_9abc, 28: 0x1234, 80: 32]))
        check(r.key(5, .bipCMAC128, pairwise: false) == .success && getLE(c.last(0x5009)[0].body, 20) == 7)
        // Software replay checks cover a silent reorder engine.
        c.holdReorder = true
        check(r.key(0, .gcmp128) == .success && r.d.code == 0x5200_1153)
        c.holdReorder = false
        check(r.driver.authorize() == .success && c.params(0x6004, at: 12)[3] == 1)
    }

    static func transmit() {
        let r = Rig.up(), c = r.chip
        check(r.join() == .success && r.associate() == .success)
        check(r.send(ethernet()) == .denied && r.send(zeros(13)) == .invalidArgument && r.send(zeros(1700)) == .invalidArgument)
        check(r.send(ethernet(0x888e)) == .success)
        check(c.sent[0].frame == cat(header(0x0108, ap, sta, far), snap, be16(0x888e), pattern(40)))
        let d = c.sent[0].desc
        check(getLE(d, 4) == 0x500 && Array(d[8...]) == words([0, 1 << 16, 72, 1, 0xa0_0123, 0]))
        check(r.key() == .success && r.driver.authorize() == .success)
        check(r.send(ethernet(0x80f3, to: everyone)) == .success)
        check(c.sent[1].frame == cat(header(0x4108, ap, sta, everyone, seq: 1), hexBytes("aaaa030000f8 80f3"), pattern(40)))
        check(r.send(ethernet(3, [1, 2, 3, 0, 0])) == .success && Array(c.sent[2].frame[24...]) == [1, 2, 3])

        c.holdTransmit = true
        check((0..<64).allSatisfy { _ in r.send(ethernet()) == .success } && r.send(ethernet()) == .busy)
        c.complete(c.held[0], 3 | 5 << 13) // a notification, not a completion
        check(r.send(ethernet()) == .busy)
        c.complete(c.held[0], 1 << 13); c.complete(c.held[0])
        check(r.send(ethernet()) == .success && r.d.sendFailed == 1 && r.d.malformed == 1)
        for h in c.held.dropFirst() { c.complete(h, 3) }
        c.holdTransmit = false
        // Enough traffic to wrap the rings.
        check((0..<300).allSatisfy { i in r.send(ethernet(0x0800, pattern(100, i))) == .success })
        check(r.d.sent == 368 && Array(c.sent.last!.frame[32...]) == pattern(100, 299))
    }

    static func receive() {
        let r = Rig.up(), c = r.chip
        c.receive(Received(frame: inbound()))
        check(r.event() == .none && r.d.dropped == 1)
        check(r.join() == .success && r.associate(false) == .success)
        let want = ethernet(to: sta, from: far)
        let ok = WirelessLinkEvent.data(length: 54, decrypted: false)
        c.receive(Received(frame: inbound()))
        check(r.next() == (ok, want))
        c.receive(Received(frame: inbound(), pad: 2), ring: 3)
        check(r.next() == (ok, want))
        c.receive(Received(frame: want, format: 2))
        check(r.next() == (ok, want))
        c.receive(Received(frame: cat(mac(sta), mac(far), be16(48), snap, be16(0x800), pattern(40)), format: 3))
        check(r.next() == (ok, want))
        c.receive(Received(frame: cat(header(0x0288, sta, ap, far), [0, 0], snap, be16(0x800), pattern(40), zeros(4)), format: 0))
        check(r.next() == (ok, want))
        c.receive(Received(frame: cat(header(0x0208, sta, ap, far), [0xf0, 0xf0, 3])))
        check(r.next().1 == ethernet(3, to: sta, from: far, [0xf0, 0xf0, 3]))
        // Group traffic arrives without a queue.
        c.receiveAside(Received(frame: inbound(to: everyone), to: everyone, peer: 0))
        check(r.next() == (ok, ethernet(to: everyone, from: far)))
        // Rings take turns.
        c.receive(Received(frame: inbound(0x800, [1]))); c.receive(Received(frame: inbound(0x800, [2])))
        c.receive(Received(frame: inbound(0x800, [3])), ring: 1)
        let order = (0..<3).map { _ in r.next().1.last! }
        check(Set(order) == [1, 2, 3] && order.firstIndex(of: 1)! < order.firstIndex(of: 2)! && order != [1, 2, 3])

        let before = r.d.dropped
        c.receive(Received(frame: inbound(), flags: 1 << 31))
        c.receive(Received(frame: inbound(from: far)))
        c.receive(Received(frame: inbound(), peer: 9))
        c.receive(Received(frame: inbound(secure: true)))
        c.receive(Received(frame: cat(header(0x0108, ap, sta, far), snap, zeros(10))))
        c.receive(Received(frame: inbound()), info: 0)
        c.receiveAside(Received(frame: inbound()), info: 1 | 3 << 19)
        c.receiveAside(Received(frame: inbound()), info: 2 | 11 << 26)
        c.receive(Received(frame: inbound(), msdu: 5)); c.receive(Received(frame: inbound(), msdu: 2))
        check(r.event() == .none && r.d.dropped == before + 9 && r.d.replayed == 1)
        c.receive(Received(frame: inbound(), status: 0))
        c.receive(Received(frame: inbound(), length: 1700))
        c.ring(0xa3_b048).put(words([0x1000, 0x7ff << 12]))
        check(r.event() == .none && r.d.malformed == 3)
        c.receive(Received(frame: inbound()))
        check(r.driver.nextEvent(into: bytes(20)) == .none)
        // More frames than there are buffers proves they return.
        check((0..<700).allSatisfy { i in
            c.receive(Received(frame: inbound(0x800, [UInt8(i & 0xff)])), ring: i % 4)
            return r.next().1.last == UInt8(i & 0xff)
        })
        check(c.refill.available == 512)
    }

    static func replay() {
        let r = Rig.up(), c = r.chip
        check(r.join() == .success && r.associate() == .success)
        c.receive(Received(frame: inbound(0x888e)))
        check(r.event() == .data(length: 54, decrypted: false))
        check(r.key() == .success && r.key(1, pairwise: false, counter: 100) == .success)
        let ok = WirelessLinkEvent.data(length: 54, decrypted: true)
        func uni(_ pn: Int, tid: Int = 0, msdu: Int = 3) -> WirelessLinkEvent {
            c.receive(Received(frame: inbound(secure: true), control: 0x4288, pn: pn, tid: tid, msdu: msdu)); return r.event()
        }
        func grp(_ pn: Int, key: Int = 1) -> WirelessLinkEvent {
            c.receiveAside(Received(frame: inbound(to: everyone, secure: true), to: everyone, pn: pn, key: key)); return r.event()
        }
        check(uni(1) == ok && uni(1) == .none && uni(2) == ok && uni(1) == .none && r.d.replayed == 2)
        check(uni(1, tid: 6) == ok && uni(1 << 40) == ok)
        // Subframes of one aggregate share a counter.
        check(uni(5, tid: 1, msdu: 1) == ok && uni(5, tid: 1, msdu: 0) == ok && uni(5, tid: 1, msdu: 2) == ok)
        check(uni(5, tid: 1, msdu: 1) == .none)
        check(grp(100) == .none && grp(101) == ok && grp(101) == .none)
        check(r.key(2, pairwise: false) == .success && grp(1, key: 2) == ok && grp(102) == ok)
        c.receive(Received(frame: cat(header(0x4288, sta, ap, far), [0, 0], zeros(8), snap, be16(0x800), pattern(40), zeros(12)),
                           format: 0, pn: 1 << 41))
        check(r.next() == (ok, ethernet(to: sta, from: far)))
        c.receive(Received(frame: inbound(secure: true), pn: 1 << 42, status: 1 << 31 | 1 << 10))
        check(r.event() == .none)
    }

    static func recycling() {
        let r = Rig.up(), c = r.chip
        r.connect()
        let link = c.mem.read(UInt64(c.reg(0xa3_4d3c)), 8)
        let at = UInt64(getLE(link, 0))
        c.mem.write(at + 32, c.fill(Received(frame: inbound())) + zeros(8) + c.fill(Received(frame: inbound())))
        check(c.refill.available == 510)
        c.ring(0xa3_b088).put(link + words([2, 5, 0, 0, 0, 1]))
        r.driver.poll()
        check(c.refill.available == 512 && r.d.dropped == 2 && c.returned.count == 1)
        check(Array(c.returned[0][0..<12]) == link + le32(0x44))
        c.mem.write(at + 32, c.fill(Received(frame: inbound())) + zeros(24))
        c.firmwareRings[0x701]!.put(link + words([1]))
        c.ring(0xa3_b088).put(c.fill(Received(frame: inbound())) + words([1, 5, 3, 0, 0, 0]))
        c.ring(0xa3_b088).put(words([0x1000, 0, 1, 5, 0, 0, 0, 1]))
        r.driver.poll()
        check(c.refill.available == 512 && r.d.dropped == 4 && c.returned.count == 2 && r.d.malformed == 1)
    }

    static func leaving() {
        let r = Rig.up(), c = r.chip
        r.connect()
        c.event(0xb001, wtlv(48, words([0, 2, 0])))
        c.event(0x6001, wtlv(43, record(12, mac: ap, at: 0, [8: 2])))
        check(r.event() == .beaconLoss && r.event() == .none)
        c.receive(Received(frame: inbound(secure: true), pn: 1))
        c.commands = []; c.reorder = []
        check(r.driver.leave() == .success && c.ids == [0x5007, 0x5006, 0x6002])
        check(c.reorder.count == 34 && getLE(c.reorder[0], 16) == 0x200)
        check(getLE(c.reorder[17], 0) >> 1 & 0x1ff == 0x11b && getLE(c.reorder[17], 16) == 0x8100 && getLE(c.reorder[33], 16) == 0x100)
        check(r.event() == .none && c.refill.available == 512 && r.send(ethernet()) == .notReady)
        // The next connection starts clean.
        r.connect(secure: false)
        c.receive(Received(frame: inbound()))
        check(r.event() == .data(length: 54, decrypted: false))
        c.event(0x6001, wtlv(43, record(12, mac: ap, at: 0, [8: 2])))
        check(r.event() == .beaconLoss)
        check(r.driver.power(false) == .success && c.ids.suffix(4) == [0x5007, 0x5006, 0x6002, 0x5002])
    }

    static func malformed() {
        let r = Rig.up(), c = r.chip
        r.connect()
        for id in [1, 2, 0x4038, 0x3a003, 0x3001, 0x7001, 0x7006, 0x5001, 0x5003, 0x6001, 0xb001] { c.event(id, wtlv(17, [])) }
        c.receiveManagement(beacon(), length: 5000)
        c.transport(2, [1, 2]); c.transport(1, [1]); c.transport(1, le32(30))
        c.event(0x7777, wtlv(1, zeros(4))); c.htt([0x55])
        r.driver.poll()
        check(r.d.malformed == 15 && r.driver.isRunning)
        // Rules with absurd contents fall back to the world domain.
        c.event(0x3a003, wtlv(938, record(56, [48: 0xffff_ffff, 52: 0xffff_ffff])), wtlv(18, wtlv(608, zeros(4))))
        r.driver.poll()
        check(r.d.channels == 38)

        // A ring pointer outside its ring is fatal and reported once.
        c.mem.w32(c.ring(0xa3_b048).pointer, 3)
        check(r.event() == .failed && r.event() == .none && !r.driver.isRunning && r.d.status == .fault)
        check(r.driver.beginScan() == .notReady && r.send(ethernet()) == .notReady)
        c.greeted = false
        check(r.driver.power(true) == .success && r.driver.isRunning)
        // Firmware that stops returning credit.
        c.holdCredits = true
        check(r.driver.beginScan() == .success)
        check(r.event() == .management(length: beacon().count, frequencyMHz: 2437, signalDBm: -50) && r.event() == .scanDone)
        c.holdScan = true
        check(r.driver.beginScan() == .success)
        r.clock.t += 12_000_000
        r.driver.poll()
        check(r.event() == .failed && r.d.status == .timedOut)
        c.greeted = false; c.holdCredits = false
        check(r.driver.power(true) == .success)
        c.post(0x40, code: 3)
        check(r.event() == .failed && r.d.code == 0x4003)
        check(r.driver.power(false) == .success && r.event() == .none)
    }
}
