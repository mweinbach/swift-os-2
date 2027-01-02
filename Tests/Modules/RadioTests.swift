import SwiftOSDriverCore

// MARK: - Helpers

func cat(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
func pattern(_ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) } }
func mac(_ a: UInt64) -> [UInt8] { be(a, 6) }
func bd(_ a: UInt64) -> [UInt8] { le(a, 6) }
func words(_ w: [Int]) -> [UInt8] { w.flatMap { le32($0) } }

func encoded(_ capacity: Int = 512, _ body: (UnsafeMutableRawBufferPointer) -> Int?) -> [UInt8]? {
    let b = bytes(capacity); return body(b).map { Array(b[0..<$0]) }
}

/// True when `body` holds for every strict prefix of `full`.
func everyPrefix(_ full: [UInt8], _ body: (UnsafeRawBufferPointer) -> Bool) -> Bool {
    let b = keep(full); return (0..<full.count).allSatisfy { body(UnsafeRawBufferPointer(rebasing: b[0..<$0])) }
}

/// Fixture invariants that do not count as checks.
func expect(_ ok: Bool, _ what: String = "") { if !ok { fatalError("fixture: \(what)") } }
func fastClock() -> MockClock { let c = MockClock(); c.step = 500_000; return c }

// MARK: - Wi-Fi fixtures

let ap: UInt64 = 0x0011_2233_4455
let sta: UInt64 = 0x0a0b_0c0d_0e0f

func ie(_ id: UInt8, _ d: [UInt8]) -> [UInt8] { [id, UInt8(d.count)] + d }
func suite(_ n: UInt8) -> [UInt8] { [0x00, 0x0f, 0xac, n] }

func rsn(_ akms: [UInt8], cipher: UInt8 = 4, group: UInt8 = 4, caps: Int? = 0) -> [UInt8] {
    cat([1, 0], suite(group), [1, 0], suite(cipher), [UInt8(akms.count), 0], akms.flatMap(suite), caps.map(le16) ?? [])
}

func header(_ control: Int, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, seq: Int = 0) -> [UInt8] {
    cat(le16(control), [0, 0], mac(a1), mac(a2), mac(a3), le16(seq << 4))
}

func beaconFrame(_ name: String = "home", bssid: UInt64 = ap, caps: Int = 0x0411, control: Int = 0x80,
                 _ elements: [[UInt8]] = []) -> [UInt8] {
    cat(header(control, 0xffff_ffff_ffff, bssid, bssid), zeros(8), le16(100), le16(caps), ie(0, Array(name.utf8)),
        elements.flatMap { $0 })
}

func beacon(_ name: String = "home", bssid: UInt64 = ap, mhz: UInt16 = 2437, dBm: Int8 = -50, akm: UInt8 = 2) -> WirelessBeacon {
    IEEE80211.beacon(keep(beaconFrame(name, bssid: bssid, [ie(48, rsn([akm]))])), mhz: mhz, dBm: dBm)!
}

func ssid(_ s: String) -> WirelessSSID { WirelessSSID(keep(s))! }

final class MockRadio: WirelessRadio {
    var log: [String] = []
    var events: [WirelessRadioEvent] = []
    var status = DriverStatus.success
    func note(_ s: String) -> DriverStatus { log.append(s); return status }
    func power(_ on: Bool) -> DriverStatus { note(on ? "on" : "off") }
    func setCountry(_ code: UInt16) -> DriverStatus { note("country \(code)") }
    func beginScan() -> DriverStatus { note("scan") }
    func beginJoin(_ n: WirelessNetwork, credential: UnsafeRawBufferPointer) -> DriverStatus { note("join \(string(credential))") }
    func leave() -> DriverStatus { note("leave") }
    func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: UnsafeRawBufferPointer) -> DriverStatus { note("key") }
    func nextEvent() -> WirelessRadioEvent { events.isEmpty ? .none : events.removeFirst() }
}

// MARK: - Bluetooth fixtures

let peer: UInt64 = 0x1122_3344_5566

final class MockUART: SerialPortDriver {
    var rx: [UInt8] = []
    var tx: [UInt8] = []
    var stall = 0
    func configure(baud: UInt32) -> DriverStatus { .success }
    func write(_ byte: UInt8) -> Bool { if stall > 0 { stall -= 1; return false }; tx.append(byte); return true }
    func read() -> UInt8? { rx.isEmpty ? nil : rx.removeFirst() }
}

func event(_ code: UInt8, _ p: [UInt8]) -> [UInt8] { [code, UInt8(p.count)] + p }
func complete(_ op: Int, _ r: [UInt8] = [0]) -> [UInt8] { event(0x0e, [1] + le16(op) + r) }
func status(_ op: Int, _ s: UInt8 = 0) -> [UInt8] { event(0x0f, [s, 1] + le16(op)) }
func ad(_ type: UInt8, _ d: [UInt8]) -> [UInt8] { [UInt8(d.count + 1), type] + d }
func report(_ a: UInt64, kind: UInt8 = 0, random: Bool = false, rssi: Int8 = -60, _ d: [UInt8] = []) -> [UInt8] {
    cat([kind, random ? 1 : 0], bd(a), [UInt8(d.count)], d, [UInt8(bitPattern: rssi)])
}
func adverts(_ r: [[UInt8]]) -> [UInt8] { event(0x3e, [2, UInt8(r.count)] + r.flatMap { $0 }) }
func leLink(_ h: Int, _ a: UInt64 = peer, status s: UInt8 = 0) -> [UInt8] {
    event(0x3e, cat([1, s], le16(h), [0, 0], bd(a), zeros(7)))
}
func classicLink(_ h: Int) -> [UInt8] { event(0x03, cat([0], le16(h), bd(peer), [1, 0])) }
func closed(_ h: Int) -> [UInt8] { event(0x05, cat([0], le16(h), [0x13])) }
func completed(_ h: Int, _ n: Int) -> [UInt8] { event(0x13, cat([1], le16(h), le16(n))) }

final class MockHCI: HCITransport {
    var sent: [(type: HCIPacketType, data: [UInt8])] = []
    var inbox: [(HCIPacketType, [UInt8])] = []
    var sendStatus = DriverStatus.success
    var features: UInt64 = 1 << 38
    var leBuffers: (Int, UInt8) = (27, 3)
    var custom: ((Int, [UInt8]) -> [[UInt8]]?)?

    var commands: [[UInt8]] { sent.filter { $0.type == .command }.map { $0.data } }
    var ops: [Int] { commands.map { getLE($0, 0, 2) } }
    var acl: [[UInt8]] { sent.filter { $0.type == .acl }.map { $0.data } }
    func push(_ e: [UInt8]...) { for x in e { inbox.append((.event, x)) } }

    func send(_ type: HCIPacketType, _ packet: UnsafeRawBufferPointer) -> DriverStatus {
        guard sendStatus == .success else { return sendStatus }
        let d = Array(packet)
        sent.append((type, d))
        guard type == .command else { return .success }
        let op = getLE(d, 0, 2)
        expect(Int(d[2]) == d.count - 3)
        for e in custom?(op, Array(d[3...])) ?? answer(op) { inbox.append((.event, e)) }
        return .success
    }

    func answer(_ op: Int) -> [[UInt8]] {
        switch op {
        case 0x1001: return [complete(op, hexBytes("00 0c 3412 0c 1d00 7856"))]
        case 0x1003: return [complete(op, [0] + le64(features))]
        case 0x1009: return [complete(op, [0] + bd(0xa0a1_a2a3_a4a5))]
        case 0x1005: return [complete(op, cat([0], le16(64), [60], le16(4), le16(8)))]
        case 0x2002: return [complete(op, cat([0], le16(leBuffers.0), [leBuffers.1]))]
        case 0x200d, 0x0406: return [status(op)]
        default: return [complete(op)]
        }
    }

    func receive(into out: UnsafeMutableRawBufferPointer) -> (type: HCIPacketType, length: Int)? {
        guard !inbox.isEmpty else { return nil }
        let (t, d) = inbox.removeFirst()
        out.copyBytes(from: d)
        return (t, d.count)
    }
}

typealias Host = BluetoothHost<MockHCI, MockClock>

func makeHost(peers: Int = 8, links: Int = 4, start: Bool = true, _ setup: (MockHCI) -> Void = { _ in }) -> (Host, MockHCI) {
    let t = MockHCI()
    setup(t)
    var a = arena()
    var h = Host(transport: t, clock: fastClock(), arena: &a, peers: peers, links: links)!
    if start { check(h.initialize() == .success) }
    return (h, t)
}

func pump(_ h: inout Host) { check(h.poll(into: bytes(1200)) == nil) }
func name(_ p: BluetoothPeer) -> String { p.withName { string($0) } }

func tlv(_ type: Int, _ body: [UInt8]) -> [UInt8] { le32(type | body.count << 8) + body }
func nvmTag(_ id: Int, _ d: [UInt8]) -> [UInt8] { cat(le16(id), le16(d.count), zeros(8), d) }
func patchImage(mode: UInt8, size: Int = 600) -> [UInt8] {
    var body = pattern(size - 4)
    body[10] = mode
    return tlv(1, body)
}

// MARK: - QRTR and QMI fixtures

let ctl = 0xffff_fffe

func qrtr(_ type: Int, _ src: (Int, Int), _ dst: (Int, Int), ack: Bool = false, _ p: [UInt8]) -> [UInt8] {
    cat(words([1, type, src.0, src.1, ack ? 1 : 0, p.count, dst.0, dst.1]), p, zeros((4 - p.count % 4) % 4))
}
func qrtrCtl(_ type: Int, _ a: [Int] = [], from node: Int = 7) -> [UInt8] {
    qrtr(type, (node, ctl), (1, ctl), words([type] + a + [Int](repeating: 0, count: 4 - a.count)))
}
func fields(_ m: [UInt8]) -> [Int] { stride(from: 0, to: m.count, by: 4).map { getLE(m, $0) } }

func qtlv(_ tag: UInt8, _ d: [UInt8]) -> [UInt8] { [tag] + le16(d.count) + d }
func qmi(_ type: UInt8, _ txn: Int, _ id: Int, _ tlvs: [[UInt8]] = []) -> [UInt8] {
    let body = tlvs.flatMap { $0 }
    return cat([type], le16(txn), le16(id), le16(body.count), body)
}
func ind(_ id: Int, _ tlvs: [[UInt8]] = []) -> [UInt8] { qmi(4, 0, id, tlvs) }
let qmiOK = qtlv(2, [0, 0, 0, 0])

/// Independent decoder for requests the driver sends.
func qmiFields(_ m: [UInt8]) -> [Int: [UInt8]] {
    check(m[0] == 0 && getLE(m, 5, 2) == m.count - 7)
    var out: [Int: [UInt8]] = [:], o = 7
    while o < m.count {
        let n = getLE(m, o + 1, 2)
        out[Int(m[o])] = Array(m[(o + 3)..<(o + 3 + n)])
        o += 3 + n
    }
    return out
}

func qmiReply(_ req: [UInt8], _ tlvs: [[UInt8]] = [qmiOK]) -> [UInt8] { qmi(2, getLE(req, 1, 2), getLE(req, 3, 2), tlvs) }

func makeClient(mtu: Int = 8192) -> (QMIClient<MockChannel, MockClock>, MockChannel) {
    let c = MockChannel()
    c.reply = { [qmiReply($0)] }
    var a = arena()
    return (QMIClient(channel: c, clock: fastClock(), arena: &a, mtu: mtu)!, c)
}

func blob(_ id: Int, _ d: [UInt8]) -> [UInt8] { cat(le32(id), le32(d.count), d, zeros((4 - d.count % 4) % 4)) }
func container(_ magic: String, _ items: [[UInt8]]) -> [UInt8] {
    let m = Array(magic.utf8) + [0]
    return m + zeros((4 - m.count % 4) % 4) + items.flatMap { $0 }
}
func wtlv(_ tag: Int, _ d: [UInt8]) -> [UInt8] { le16(d.count) + le16(tag) + d }

// MARK: - MHI fixture

/// Device side of an MHI link. It finds rings only through the context
/// addresses the host programmed.
final class MockMHI {
    let regs = MockRegs(0x2000)
    let memory = dma(16384, at: 0x1_8000_0000)
    let slots = dma(32 * 1024, at: 0x1_9000_0000)
    let window = MMIORange(base: 0x1_8000_0000, length: 0x4000_0000)
    let bhi: UInt64 = 0x100, bhie: UInt64 = 0x224, chBell: UInt64 = 0x300, evBell: UInt64 = 0x700
    var primaryStatus: UInt32 = 2 << 30, secondaryStatus: UInt32 = 2 << 30
    var commandCode = 1
    var autoComplete = true
    var announceRuntime = true
    var commands: [(type: Int, channel: Int)] = []
    var received: [[UInt8]] = []
    var pending: [(UInt64, Int)] = []

    init() {
        regs[0x08] = 0x0100_0000; regs[0x18] = UInt32(chBell); regs[0x20] = UInt32(evBell)
        regs[0x28] = UInt32(bhi); regs[0x2c] = UInt32(bhie)
        regs[bhi + 0x40] = 0xcafe_f00d
        regs.onWrite = { [unowned self] o, v in self.wrote(o, v) }
    }

    func host() -> MHIHost<MockRegs, MockClock> { MHIHost(regs: regs, clock: fastClock(), memory: memory, slots: slots)! }
    func reg64(_ o: UInt64) -> UInt64 { UInt64(regs[o]) | UInt64(regs[o + 4]) << 32 }
    func at(_ a: UInt64) -> UnsafeMutableRawBufferPointer {
        let b = a >= slots.device ? slots : memory
        expect(a >= b.device && a < b.device + b.length, "stray address \(a)")
        return UnsafeMutableRawBufferPointer(rebasing: b.cpu[Int(a - b.device)...])
    }
    func r64(_ a: UInt64) -> UInt64 { Bytes.r64(Bytes.frozen(at(a)), 0) }
    func r32(_ a: UInt64) -> Int { Int(Bytes.r32(Bytes.frozen(at(a)), 0)) }
    func advance(_ ctx: UInt64, _ p: UInt64) -> UInt64 {
        let base = r64(ctx + 12)
        return p + 16 >= base + r64(ctx + 20) ? base : p + 16
    }
    func channel(_ c: Int) -> UInt64 { reg64(0x58) + UInt64(c * 44) }

    func post(_ type: Int, code: Int, channel ch: Int = 0, pointer: UInt64 = 0, length: Int = 0, ring: Int = 0) {
        let ctx = reg64(0x60) + UInt64(ring * 44), p = r64(ctx + 28)
        expect(p != r64(ctx + 36), "event ring full")
        at(p).copyBytes(from: cat(le64(pointer), le32(code << 24 | length), le32(ch << 24 | type << 16)))
        Bytes.w64(advance(ctx, p), at(ctx + 28), 0)
    }

    /// Takes the next transfer the host offered on a context.
    func take(_ ctx: UInt64) -> (entry: UInt64, buffer: UInt64, length: Int, flags: Int)? {
        let p = r64(ctx + 28)
        guard p != r64(ctx + 36) else { return nil }
        Bytes.w64(advance(ctx, p), at(ctx + 28), 0)
        return (p, r64(p), r32(p + 8) & 0xffff, r32(p + 12))
    }

    @discardableResult
    func deliver(_ m: [UInt8]) -> Bool {
        guard let t = take(channel(21)) else { return false }
        expect(m.count <= t.length)
        at(t.buffer).copyBytes(from: m)
        post(0x22, code: 2, channel: 21, pointer: t.entry, length: m.count, ring: 1)
        return true
    }

    func finishSends() {
        for (e, n) in pending { post(0x22, code: 2, channel: 20, pointer: e, length: n, ring: 1) }
        pending = []
    }

    func wrote(_ o: UInt64, _ v: UInt32) {
        switch o {
        case bhi + 0x18:
            regs[bhi + 0x2c] = primaryStatus | v
            if primaryStatus == 2 << 30 { regs[0x48] = 0x101 }
        case bhie + 0x3c:
            regs[bhie + 0x44] = secondaryStatus | (v & 0x3fff_ffff)
            if secondaryStatus == 2 << 30 && announceRuntime { post(0x40, code: 2) }
        case 0x38:
            if v & 2 != 0 { regs[0x38] = 0; regs[0x48] = 0; regs[bhie + 0x44] = 0 }
            else if (v >> 8) & 0xff == 2 { post(0x20, code: 2); post(0x40, code: 1) }
        case 0x70:
            while let t = take(reg64(0x68)) {
                commands.append(((t.flags >> 16) & 0xff, t.flags >> 24))
                post(0x21, code: commandCode, pointer: t.entry)
            }
        case chBell + 20 * 8:
            while let t = take(channel(20)) {
                expect((t.flags >> 16) & 0xff == 2 && t.flags & 0x200 != 0)
                received.append(Array(at(t.buffer)[0..<t.length]))
                pending.append((t.entry, t.length))
            }
            if autoComplete { finishSends() }
        default: break
        }
    }
}

// MARK: - Tests

@main
struct RadioTests {
    static func main() {
        addressesAndChannels(); frames(); beacons(); scanCache(); probe(); station(); hciFraming()
        bluetoothPeers(); bluetoothHost(); bluetoothData(); qcaBluetooth(); inBandSleep(); qrtrPackets()
        qrtrLink(); qmiMessages(); qmiClient(); qcaFiles(); qcaLoader(); htcAndWMI()
        mhiSetup(); mhiTraffic(); mhiFailures(); mhiRecovery(); qrtrDepartures()
        print("radio tests: \(checksRun) checks passed")
    }

    static func addressesAndChannels() {
        check(LinkAddress.read(keep(hexBytes("ff 001122334455")), 1) == ap)
        check(encoded { var w = ByteWriter($0); LinkAddress.write(ap, &w); return w.result } == hexBytes("001122334455"))
        check(LinkAddress.isUnicast(ap) && ![0, 0x0100_5e00_0001, 0xffff_ffff_ffff, 1 << 48].contains(where: LinkAddress.isUnicast))
        for seed: UInt64 in [0, 1, .max] {
            let a = LinkAddress.local(seed: seed)
            check(LinkAddress.isUnicast(a) && a >> 40 & 2 != 0 && a == LinkAddress.local(seed: seed) && a != LinkAddress.local(seed: 2))
        }
        let known: [(WirelessBand, UInt8, UInt16)] = [
            (.ghz2, 1, 2412), (.ghz2, 13, 2472), (.ghz2, 14, 2484), (.ghz5, 36, 5180), (.ghz5, 165, 5825),
            (.ghz6, 1, 5955), (.ghz6, 2, 5935), (.ghz6, 37, 6135), (.ghz6, 233, 7115),
        ]
        for (b, c, f) in known {
            check(WirelessChannel.band(f) == b && WirelessChannel.number(f) == c && WirelessChannel.frequency(b, c) == f)
        }
        for f: UInt16 in [0, 2400, 2500, 5900, 5940, 5950, 7120, .max] {
            check(WirelessChannel.band(f) == nil && WirelessChannel.number(f) == nil)
        }
        for (b, c): (WirelessBand, UInt8) in [(.ghz2, 0), (.ghz2, 15), (.ghz5, 6), (.ghz6, 0), (.ghz6, 234)] {
            check(WirelessChannel.frequency(b, c) == nil)
        }
        for b in [WirelessBand.ghz2, .ghz5, .ghz6] {
            check((0...255).allSatisfy { c in WirelessChannel.frequency(b, UInt8(c)).map { WirelessChannel.number($0) == UInt8(c) } ?? true })
        }
        let rule = RegulatoryRule(5170, 5250, width: 80, dBm: 23)
        check(rule.covers(5180) && rule.covers(5240) && rule.covers(5210, width: 80))
        check(!rule.covers(5175) && !rule.covers(5245) && !rule.covers(5210, width: 160) && !rule.covers(5))
        check(RegulatoryDomain.world(2412)?.passive == false && RegulatoryDomain.world(2472)?.passive == true)
        check(RegulatoryDomain.world(5180)?.radar == false && RegulatoryDomain.world(5260)?.radar == true)
        check(RegulatoryDomain.world(2484) == nil && RegulatoryDomain.world(5955) == nil)
        check((2400...7200).allSatisfy { f in RegulatoryDomain.world(UInt16(f))?.covers(UInt16(f)) ?? true })
    }

    static func frames() {
        let h = IEEE80211Header(keep(header(0x4288, ap, sta, 0x0200_0000_0001, seq: 0x123) + [0, 0]))!
        check(h.type == 2 && h.subtype == 8 && h.isQoS && h.fromDS && !h.toDS && h.isProtected)
        check(h.address1 == ap && h.address2 == sta && h.address3 == 0x0200_0000_0001 && h.sequence >> 4 == 0x123 && h.length == 26)
        let lengths: [(Int, Int)] = [(0x80, 24), (0x8080, 28), (0x0208, 24), (0x0308, 30), (0x0388, 32), (0x8288, 30), (0x8388, 36)]
        for (c, n) in lengths {
            let f = header(c, ap, sta, ap) + zeros(n - 24)
            check(IEEE80211Header(keep(f))?.length == n)
            check(everyPrefix(f) { IEEE80211Header($0) == nil })
        }
        check(IEEE80211Header(keep(header(0x81, ap, sta, ap))) == nil) // protocol version 1
        check(IEEE80211Header(keep(header(0xd4, ap, sta, ap))) == nil) // control frame
        var seen: [Int] = []
        check(IEEE80211.elements(keep([1, 2, 9, 9, 5, 0])) { id, d in seen += [Int(id), d.count] } && seen == [1, 2, 5, 0])
        check(!IEEE80211.elements(keep([1])) { _, _ in } && !IEEE80211.elements(keep([1, 3, 0, 0])) { _, _ in })
        let remote: UInt64 = 0x0200_0000_00aa
        let snap = hexBytes("aaaa03000000 0800")
        let down = cat(header(0x0288, sta, ap, remote), [0, 0], snap, [1, 2, 3])
        check(encoded { IEEE80211.toEthernet(keep(down), into: $0) } == cat(mac(sta), mac(remote), [8, 0, 1, 2, 3]))
        check(everyPrefix(Array(down[0..<34])) { f in encoded { IEEE80211.toEthernet(f, into: $0) } == nil })
        let refused: [[UInt8]] = [
            cat(header(0x0288, sta, ap, remote), [0x80, 0], snap), // A-MSDU
            cat(header(0x0108, sta, ap, remote), snap), cat(header(0x0308, sta, ap, remote), zeros(6), snap),
            cat(header(0x0248, sta, ap, remote), snap), // null data
            cat(header(0x0208, sta, ap, remote), hexBytes("aaaa030000f8 80f3")),
        ]
        for f in refused { check(encoded { IEEE80211.toEthernet(keep(f), into: $0) } == nil) }
        let eth = cat(mac(remote), mac(sta), [0x08, 0x06, 9])
        let up = encoded { IEEE80211.fromEthernet(keep(eth), bssid: ap, sequence: 0x21, protect: true, into: $0) }
        check(up == cat(header(0x4188, ap, sta, remote, seq: 0x21), [0, 0], hexBytes("aaaa03000000 0806 09")))
        check(encoded { IEEE80211.fromEthernet(keep(eth), bssid: ap, sequence: 0, protect: false, into: $0) }?[1] == 0x01)
        check(encoded { IEEE80211.fromEthernet(keep(zeros(13)), bssid: ap, sequence: 0, protect: false, into: $0) } == nil)
    }

    static func beacons() {
        func sec(_ r: [UInt8]) -> WirelessSecurity { IEEE80211.security(rsn: keep(r)).0 }
        check(sec(rsn([2])) == .wpa2Personal && sec(rsn([6])) == .wpa2Personal)
        check(sec(rsn([8])) == .wpa3Personal && sec(rsn([24], cipher: 9, group: 9)) == .wpa3Personal)
        check(sec(rsn([2, 8])) == .wpa3Personal && sec(rsn([8, 2])) == .wpa3Personal)
        check(sec(rsn([1])) == .enterprise && sec(rsn([12], cipher: 9, group: 9)) == .enterprise)
        check(sec(rsn([18])) == .enhancedOpen && sec(rsn([2], caps: nil)) == .wpa2Personal)
        for r in [rsn([2], cipher: 2), rsn([2], group: 1), rsn([99]), rsn([]), [2] + rsn([2]).dropFirst()] { check(sec(r) == .legacy) }
        var vendor = rsn([2]); vendor[14] = 0x50
        check(sec(vendor) == .legacy)
        check(everyPrefix(rsn([2], caps: nil)) { IEEE80211.security(rsn: $0).0 == .legacy })
        check(IEEE80211.security(rsn: keep(rsn([8], caps: 0xc0))).protected)
        check(!IEEE80211.security(rsn: keep(rsn([8], caps: 0x40))).protected)
        func parse(_ f: [UInt8], _ mhz: UInt16 = 2437) -> WirelessBeacon? { IEEE80211.beacon(keep(f), mhz: mhz, dBm: -61) }
        let full = beaconFrame("cafe", [ie(3, [11]), ie(7, Array("US ".utf8)), ie(48, rsn([8], caps: 0xc0)),
                                        ie(255, [108, 0]), ie(255, [35, 0]), ie(191, zeros(12))])
        let b = parse(full)!
        check(b.network == WirelessNetwork(ssid: ssid("cafe"), bssid: ap, frequencyMHz: 2462, signalDBm: -61, security: .wpa3Personal))
        check(b.interval == 100 && b.country == 0x5553 && b.managementProtection && b.generation == 7)
        check(parse(beaconFrame())?.generation == 4 && parse(beaconFrame("x", [ie(191, [0])]))?.generation == 5)
        check(parse(beaconFrame("x", [ie(255, []), ie(3, []), ie(7, [65])]))?.country == 0)
        check(parse(beaconFrame(caps: 0x0401))?.network.security == .open)
        check(parse(beaconFrame(caps: 0x0411))?.network.security == .legacy)
        check(parse(beaconFrame(control: 0x50)) != nil && parse(beaconFrame(control: 0x40)) == nil)
        check(parse(beaconFrame(bssid: 0xffff_ffff_ffff)) == nil && parse(beaconFrame(), 1000) == nil)
        check(parse(beaconFrame() + [48, 20, 1]) == nil)
        check(everyPrefix(Array(full[0..<36])) { IEEE80211.beacon($0, mhz: 2437, dBm: -50) == nil })
        check(parse(beaconFrame(caps: 1), 5955)?.network.security == .legacy)
        check(beacon(mhz: 5955, akm: 2).network.security == .legacy && beacon(mhz: 5955, akm: 8).network.security == .wpa3Personal)
        check(parse(beaconFrame("x", [ie(3, [5])]), 5955)?.network.frequencyMHz == 5955)
    }

    static func scanCache() {
        var c = WirelessScanCache(storage: storage(3))
        c.add(beacon(bssid: ap, dBm: -50))
        c.add(beacon("", bssid: ap, dBm: -45))
        check(c.count == 1 && c[0].network.ssid == ssid("home") && c[0].network.signalDBm == -45)
        c.add(beacon(bssid: ap + 1, mhz: 5180, dBm: -52))
        c.add(beacon(bssid: ap + 2, dBm: -80))
        check(c.best(ssid("home"), security: .wpa2Personal)?.bssid == ap + 1) // 5 GHz bonus
        check(c.best(ssid("home"), security: .wpa3Personal) == nil && c.best(ssid("other"), security: .wpa2Personal) == nil)
        c.add(beacon(bssid: ap + 3, dBm: -85))
        check(c.count == 3 && c[2].network.bssid == ap + 2)
        c.add(beacon(bssid: ap + 3, dBm: -30))
        check(c.count == 3 && c[2].network.bssid == ap + 3 && c.best(ssid("home"), security: .wpa2Personal)?.bssid == ap + 3)
        c.clear(); check(c.count == 0)
        c.add(beacon(bssid: ap, mhz: 5180, dBm: -50, akm: 8)); c.add(beacon(bssid: ap + 1, mhz: 5955, dBm: -51, akm: 8))
        check(c.best(ssid("home"), security: .wpa3Personal)?.bssid == ap + 1)
        var none = WirelessScanCache(storage: storage(0))
        none.add(beacon())
        check(none.count == 0)
    }

    static func probe() {
        let c = WirelessCredential(keep("home\r\ncorrect horse\n"))!
        check(c.ssid == ssid("home") && string(c.secret) == "correct horse")
        let free = WirelessCredential(keep("home"))!
        check(free.secret.count == 0)
        check(WirelessCredential(keep("\nsecret")) == nil && WirelessCredential(keep("")) == nil)
        check(WirelessCredential(keep("home\n" + String(repeating: "x", count: 65))) == nil)
        var seen = WirelessScanCache(storage: storage(4))
        check(c.choose(seen) == nil)
        seen.add(beacon(bssid: ap, dBm: -40))
        check(c.choose(seen)?.bssid == ap && free.choose(seen) == nil)
        seen.add(beacon(bssid: ap + 1, dBm: -70, akm: 8))
        check(c.choose(seen)?.bssid == ap + 1)
        seen.add(IEEE80211.beacon(keep(beaconFrame("home", bssid: ap + 2, caps: 0x0401)), mhz: 2437, dBm: -60)!)
        check(free.choose(seen)?.bssid == ap + 2)
        check(rendered { $0.text(WirelessSecurity.wpa3Personal.label) } == "wpa3")

        check(DHCPProbe.discover(from: sta, id: 7, into: bytes(100)) == nil)
        let out = bytes(400)
        check(DHCPProbe.discover(from: sta, id: 0x1234_5678, into: out) == 342)
        var f = Array(array(out)[0..<342])
        check(getBE(f, 0, 6) == 0xffff_ffff_ffff && getBE(f, 6, 6) == Int(sta) && getBE(f, 12, 2) == 0x0800)
        check(getBE(f, 16, 2) == 328 && getBE(f, 38, 2) == 308 && getBE(f, 34, 4) == 68 << 16 | 67)
        var sum = stride(from: 14, to: 34, by: 2).reduce(0) { $0 + getBE(f, $1, 2) }
        while sum > 0xffff { sum = (sum & 0xffff) + (sum >> 16) }
        check(sum == 0xffff)
        check(f[42] == 1 && getBE(f, 46, 4) == 0x1234_5678 && Array(f[282..<285]) == [53, 1, 1])
        func offer(_ f: [UInt8], id: UInt32 = 0x1234_5678) -> DHCPProbe.Offer? { DHCPProbe.offer(keep(f), to: sta, id: id) }
        check(offer(f) == nil)
        f.replaceSubrange(26..<30, with: [10, 0, 0, 9]); f.replaceSubrange(34..<38, with: [0, 67, 0, 68])
        f[42] = 2; f.replaceSubrange(58..<62, with: [10, 0, 0, 20]); f[284] = 2
        check(offer(f)?.address == 0x0a00_0014 && offer(f)?.server == 0x0a00_0009)
        f.replaceSubrange(285..<293, with: [0, 54, 4, 10, 0, 0, 1, 255])
        check(offer(f)?.server == 0x0a00_0001 && offer(f, id: 1) == nil)
        check(DHCPProbe.offer(keep(f), to: ap, id: 0x1234_5678) == nil)
        check(everyPrefix(Array(f[0..<285])) { DHCPProbe.offer($0, to: sta, id: 0x1234_5678) == nil })
        var bad = f; bad[287] = 200
        check(offer(bad) == nil)
        bad = f; bad[284] = 5
        check(offer(bad) == nil)
        check(rendered { DHCPProbe.write(0xc0a8_010a, &$0) } == "192.168.1.10")
    }

    static func station() {
        let r = MockRadio(), clock = MockClock(), pass = keep("correct horse")
        var s = WirelessStation(radio: r, clock: clock, storage: storage(4))
        let net = beacon().network
        func deliver(_ e: WirelessRadioEvent...) { r.events += e; s.poll() }
        check(s.state == .off && s.startScan() == .notReady && s.associate(with: net, credential: pass) == .notReady)
        check(s.setRegulatoryDomain(0x5553) == .notReady && s.disassociate() == .notReady)
        r.status = .fault; check(s.setRadioEnabled(true) == .fault && s.state == .off)
        r.status = .success; r.log = []
        check(s.setRadioEnabled(true) == .success && s.setRadioEnabled(true) == .success && r.log == ["on"])
        check(s.setRegulatoryDomain(0x5553) == .success && s.setRegulatoryDomain(0x3030) == .success)
        check(s.setRegulatoryDomain(0x7573) == .invalidArgument && s.setRegulatoryDomain(0x5531) == .invalidArgument)
        deliver(.found(beacon())); check(s.cache.count == 0)
        check(s.startScan() == .success && s.state == .scanning && s.startScan() == .busy)
        check(s.associate(with: net, credential: pass) == .busy)
        deliver(.found(beacon()), .scanDone)
        check(s.state == .idle && s.scanResult(at: 0) == net && s.scanResult(at: 1) == nil)
        var open = net; open.security = .open
        check(s.associate(with: net, credential: keep("short")) == .invalidArgument)
        check(s.associate(with: open, credential: keep([])) == .denied)
        check(s.associate(with: net, credential: pass) == .success && s.state == .associating && r.log.last == "join correct horse")
        deliver(.joined); check(s.state == .associated && s.current == net)
        // Scanning and losing the link while associated.
        check(s.startScan() == .success && s.cache.count == 0)
        deliver(.scanDone); check(s.state == .associated)
        deliver(.left(reason: 3)); check(s.state == .idle && s.current == nil && s.lastReason == 3)
        s.allowOpen = true
        check(s.associate(with: open, credential: keep([])) == .success)
        deliver(.joined)
        check(s.startScan() == .success && s.disassociate() == .success && s.state == .scanning)
        deliver(.scanDone); check(s.state == .idle)
        // Timeouts and faults.
        check(s.associate(with: net, credential: pass) == .success)
        clock.t += 10_000_000; s.poll(); check(s.state == .associating)
        clock.t += 6_000_000; s.poll(); check(s.state == .idle && s.current == nil && r.log.last == "leave")
        check(s.associate(with: net, credential: pass) == .success)
        deliver(.joined); check(s.startScan() == .success)
        clock.t += 16_000_000; s.poll(); check(s.state == .associated)
        check(s.disassociate() == .success && s.state == .idle)
        deliver(.failed); check(s.state == .faulted && s.startScan() == .busy)
        check(s.setRadioEnabled(true) == .success && s.state == .idle)
        check(s.setRadioEnabled(false) == .success && s.state == .off)
    }

    static func hciFraming() {
        check(BluetoothAddress.read(keep(hexBytes("665544332211")), 0) == peer)
        check(encoded { var w = ByteWriter($0); BluetoothAddress.write(peer, &w); return w.result } == hexBytes("665544332211"))
        check(encoded { HCI.command(HCI.reset, keep([]), into: $0) } == [0x03, 0x0c, 0x00])
        check(encoded { HCI.command(1, keep(zeros(256)), into: $0) } == nil && encoded(2) { HCI.command(1, keep([]), into: $0) } == nil)
        let cases: [(HCIPacketType, [UInt8], Int)] = [(.command, [3, 0x0c, 5], 8), (.acl, [1, 0x20, 0x02, 0x01], 0x106),
                                                       (.sco, [1, 0, 48], 51), (.event, [0x0e, 4], 6), (.iso, [1, 0x20, 0x10, 0xc1], 0x114)]
        for (t, h, n) in cases {
            check(HCI.length(t, keep(h)) == n)
            check(everyPrefix(h) { HCI.length(t, $0) == nil })
        }
        let u = MockUART(), out = bytes(300)
        check(H4Transport(port: u, buffer: bytes(100)) == nil)
        var t = H4Transport(port: u, buffer: bytes(300))!
        u.stall = 3
        check(t.send(.command, keep([3, 0x0c, 0])) == .success && u.tx == [1, 3, 0x0c, 0])
        t.spinLimit = 5; u.stall = 100
        check(t.send(.command, keep([3, 0x0c, 0])) == .timedOut)
        let e = complete(0x0c03)
        u.rx = [0x77, 0xfd, 4] + e[0..<3]
        check(t.receive(into: out) == nil && t.discarded == 1 && t.takeSignal() == 0xfd && t.takeSignal() == 0)
        let acl = [1, 0x20, 2, 0, 0xfe, 0x04] as [UInt8]
        u.rx = Array(e[3...]) + [2] + acl
        let a = t.receive(into: out)
        check(a?.type == .event && Array(out[0..<a!.length]) == e)
        let b = t.receive(into: out)
        check(b?.type == .acl && Array(out[0..<b!.length]) == acl && t.signal == 0)
        u.rx = [2, 1, 0, 0xff, 0x0f] + [4] + e
        check(t.receive(into: out)?.type == .event && t.discarded == 2)
        u.rx = [4] + e + [4, 0x10, 1, 0]
        check(t.receive(into: bytes(4)).map { $0.length } == 3 && t.discarded == 3)
    }

    static func bluetoothPeers() {
        var i = BluetoothControllerInfo()
        check(i.supportsClassic && !i.supportsLE)
        i.features = 0x60 << 32; check(!i.supportsClassic && i.supportsLE)
        var p = BluetoothPeer(address: peer, random: false, lowEnergy: true, connectable: true, rssi: -40)
        p.parse(keep(cat(ad(1, [6]), ad(8, Array("Ke".utf8)), ad(0x19, [0xc1, 0x03]))))
        check(name(p) == "Ke" && p.appearance == 0x03c1)
        p.parse(keep(ad(9, Array("Keyboard".utf8)) + ad(8, Array("K".utf8))))
        check(name(p) == "Keyboard")
        p.parse(keep(ad(9, [UInt8](repeating: 65, count: 40))))
        check(p.nameLength == 32 && name(p).count == 32)
        var q = BluetoothPeer(address: peer, random: false, lowEnergy: false, connectable: false, rssi: -90)
        check(p == q); q.random = true; check(p != q)
        q.parse(keep([0, 3, 9, 65, 66])); q.parse(keep([1, 0x19, 2, 0x19, 7]))
        check(everyPrefix(ad(9, Array("abc".utf8))) { q.parse($0); return q.nameLength == 0 } && q.appearance == 0)
    }

    static func bluetoothHost() {
        var small = arena(100)
        check(Host(transport: MockHCI(), clock: MockClock(), arena: &small) == nil)
        var (h, t) = makeHost(peers: 2, links: 2, start: false)
        let target = BluetoothPeer(address: peer, random: true, lowEnergy: true, connectable: true, rssi: -50)
        check(h.discover(true) == .notReady && h.connect(target) == .notReady)
        check(h.initialize() == .success && h.ready)
        check(t.ops == [0x0c03, 0x1001, 0x1003, 0x1009, 0x1005, 0x0c01, 0x2002, 0x2001])
        check(h.info.hciVersion == 12 && h.info.manufacturer == 29 && h.info.address == 0xa0a1_a2a3_a4a5)
        check(h.info.aclBytes == 64 && h.info.aclCredits == 4 && h.info.leBytes == 27 && h.info.leCredits == 3)
        check(h.credits == 4 && h.leCredits == 3)
        // Command plumbing.
        let out = bytes(8)
        t.custom = { op, _ in [[0x0e, 9, 1], complete(0x1234), complete(op, [0, 7, 8])] }
        t.inbox.append((.acl, [1, 0, 0, 0]))
        let (s1, n1) = h.command(0xfc01, into: out)
        check(s1 == .success && n1 == 3 && Array(out[0..<3]) == [0, 7, 8])
        t.custom = { op, _ in [complete(op, [0x0c])] }; check(h.command(0xfc01).0 == .denied && h.lastError == 0x0c)
        t.custom = { op, _ in [status(op, 0x02)] }; check(h.command(0xfc01).0 == .denied && h.lastError == 0x02)
        t.custom = { _, _ in [] }; check(h.command(0xfc01).0 == .timedOut)
        t.custom = nil
        check(h.send(0xfc01, keep(zeros(256))) == .invalidArgument && h.command(0xfc01) { $0.zeros(300) } == .invalidArgument)
        t.sendStatus = .fault; check(h.command(0xfc01).0 == .fault); t.sendStatus = .success
        // Discovery.
        t.sent = []; check(h.discover(true) == .success && h.discovering)
        check(t.commands[0].count == 10 && t.ops == [0x200b, 0x200c] && t.commands[0][3] == 1 && t.commands[1][3] == 1)
        t.push(adverts([report(peer, random: true, rssi: -70, ad(0x19, [0x41, 0x09])), report(peer + 1, kind: 3, rssi: -80)]))
        t.push(adverts([report(peer, kind: 4, random: true, rssi: -65, ad(9, Array("Tag".utf8))), report(peer, random: true, rssi: -66)]))
        pump(&h)
        check(h.peers.count == 2 && !h.peers[1].connectable)
        let p = h.peers[0]
        check(p.address == peer && p.random && p.lowEnergy && p.connectable && p.rssi == -66 && name(p) == "Tag" && p.appearance == 0x0941)
        t.push(adverts([report(peer + 2, rssi: -90), report(peer + 3, rssi: -40)])); pump(&h)
        check(h.peers.count == 2 && h.peers[1].address == peer + 3)
        // Connecting stops discovery.
        t.sent = []; check(h.connect(target) == .success && !h.discovering && t.ops == [0x200c, 0x200d])
        let c = Array(t.commands[1][3...])
        check(c.count == 25 && c[4] == 0 && c[5] == 1 && Array(c[6..<12]) == bd(peer) && c[12] == 0)
        var classic = target; classic.lowEnergy = false
        check(h.connect(classic) == .unsupported)
        t.push(leLink(0x40, status: 0x3e), leLink(0x41), classicLink(0x0b), event(0x08, [0, 0x41, 0, 1])); pump(&h)
        check(h.links.count == 2 && h.links[0].handle == 0x41 && h.links[0].peer == peer && h.links[0].lowEnergy && h.links[0].encrypted)
        check(!h.links[1].lowEnergy && !h.links[1].encrypted && h.connect(target) == .exhausted)
        check(h.disconnect(0x99) == .invalidArgument && h.disconnect(0x41) == .success && t.commands.last == [6, 4, 3, 0x41, 0, 0x13])
        t.push(event(0x05, [2, 0x41, 0, 0]), closed(0x0b)); pump(&h); check(h.links.count == 1 && h.links[0].handle == 0x41)
        // Classic inquiry results.
        check(h.discover(true) == .success && h.peers.count == 0)
        let inq = cat(bd(0x0a0b_0c0d_0e0f), [1, 0, 0x0c, 0x02, 0x5a, 0x34, 0x12, 0xc4])
        t.push(event(0x2f, cat([1], inq, ad(9, Array("Phone".utf8)), zeros(233))))
        t.push(event(0x22, cat([2], inq, bd(peer + 9), [1, 0, 4, 4, 0x24, 0, 0, 0xd0])), event(1, [0])); pump(&h)
        check(!h.discovering && h.peers.count == 2 && name(h.peers[0]) == "Phone" && h.peers[0].classOfDevice == 0x5a020c)
        check(h.peers[0].rssi == -60 && !h.peers[0].lowEnergy && h.peers[1].address == peer + 9 && h.peers[1].rssi == -48)
        // Truncated events are ignored.
        let samples = [leLink(5), classicLink(6), closed(0x41), completed(0x41, 1), event(0x08, [0, 0x41, 0, 0]),
                       adverts([report(peer + 20, ad(9, [65]))]), event(0x22, [1] + inq)]
        for e in samples {
            for n in 0..<(e.count - 2) { t.push(event(e[0], Array(e[2..<(2 + n)]))) }
            t.push(Array(e.dropLast())); pump(&h)
        }
        t.push(event(0x3e, [2, 5] + report(peer + 21)), event(0x13, [200]), event(0x22, [9])); pump(&h)
        check(h.links.count == 1 && h.links[0].encrypted)
        check(h.discover(true) == .success)
        t.push(event(0x10, [1])); pump(&h)
        check(!h.ready && h.initialize() == .success && h.links.count == 0 && !h.discovering)
        var (old, ot) = makeHost { $0.features = 0 }
        check(old.discover(true) == .unsupported && !ot.ops.contains(0x2002))
        let (leOnly, lt) = makeHost { $0.features = 0x60 << 32 }
        check(!lt.ops.contains(0x1005) && leOnly.credits == 0 && leOnly.leCredits == 3)
        var (bad, _) = makeHost(start: false) { $0.custom = { op, _ in op == 0x1009 ? [complete(op, [0, 1, 2])] : nil } }
        check(bad.initialize() == .fault && !bad.ready)
    }

    static func bluetoothData() {
        var (h, t) = makeHost()
        let payload = pattern(60)
        check(h.sendL2CAP(0x40, channel: 4, keep(payload)) == .notReady)
        t.push(leLink(0x40), classicLink(0x0b)); pump(&h)
        check(h.sendL2CAP(0x40, channel: 4, keep(payload)) == .success && h.leCredits == 0 && h.credits == 4)
        check(t.acl.map { getLE($0, 0, 2) } == [0x0040, 0x1040, 0x1040] && t.acl.map { getLE($0, 2, 2) } == [27, 27, 10])
        var r = L2CAPReassembler(buffer: bytes(128))
        for (i, f) in t.acl.enumerated() {
            let got = r.push(keep(Array(f[4...])), first: i == 0)
            if i < 2 { check(got == nil) } else { check(got?.channel == 4 && array(got!.payload) == payload) }
        }
        check(h.sendL2CAP(0x40, channel: 4, keep([1])) == .busy)
        t.push(completed(0x40, 2)); pump(&h); check(h.leCredits == 2)
        t.push(completed(0x40, 50)); pump(&h); check(h.leCredits == 3)
        t.sent = []; check(h.sendL2CAP(0x0b, channel: 0x40, keep(pattern(100))) == .success && h.credits == 2)
        check(t.acl.map { getLE($0, 0, 2) } == [0x200b, 0x100b])
        check(h.sendL2CAP(0x0b, channel: 0x40, keep(zeros(70000))) == .invalidArgument)
        t.sendStatus = .fault; check(h.sendL2CAP(0x0b, channel: 0x40, keep([1])) == .fault && h.credits == 2); t.sendStatus = .success
        // Receive path.
        let out = bytes(16)
        t.inbox += [(.acl, [0x77, 0x20, 1, 0, 9]), (.acl, [0x40, 0x20, 5, 0, 9]), (.sco, [0x40, 0, 1, 9]),
                    (.acl, cat([0x40, 0x20, 20, 0], zeros(20))), (.acl, [0x40, 0x20, 2, 0, 7, 8]), (.acl, [0x40, 0x10, 1, 0, 9])]
        let a = h.poll(into: out), b = h.poll(into: out)
        check(a?.handle == 0x40 && a?.first == true && a?.length == 2 && b?.first == false && b?.length == 1 && out[0] == 9)
        // Data that arrives during a command waits for the next poll.
        t.inbox += [(.acl, [0x40, 0x20, 2, 0, 7, 8]), (.acl, [0x40, 0x10, 1, 0, 6])]
        check(h.command(0x1009).0 == .success)
        check(h.poll(into: out)?.length == 2 && out[0] == 7 && h.poll(into: out)?.length == 1 && out[0] == 6)
        for _ in 0..<5 { t.inbox.append((.acl, cat([0x40, 0x20, 0xe8, 3], zeros(1000)))) }
        check(h.command(0x1009).0 == .success && h.dropped == 1)
        for _ in 0..<4 { check(h.poll(into: bytes(1000))?.length == 1000) }
        pump(&h)
        // Closing a link returns its outstanding credits.
        check(h.sendL2CAP(0x40, channel: 4, keep(payload)) == .success && h.leCredits == 0)
        t.push(completed(0x40, 1), closed(0x40), closed(0x0b)); pump(&h); check(h.leCredits == 3 && h.credits == 4)
        var (shared, st) = makeHost { $0.leBuffers = (0, 0) }
        st.push(leLink(0x40)); pump(&shared)
        check(shared.sendL2CAP(0x40, channel: 4, keep(payload)) == .success && shared.credits == 3 && st.acl.count == 1)
        st.push(completed(0x40, 1)); pump(&shared); check(shared.credits == 4)
        let frame: [UInt8] = [2, 0, 5, 0, 0xaa, 0xbb]
        check(r.push(keep(frame), first: false) == nil)
        check(r.push(keep(Array(frame[0..<2])), first: true) == nil)
        check(r.push(keep(Array(frame[2...])), first: false)?.channel == 5)
        check(r.push(keep(frame + [0]), first: true) == nil && r.push(keep(frame), first: false) == nil)
        check(r.push(keep([0xff, 0, 5, 0]), first: true) == nil && r.push(keep(zeros(200)), first: false) == nil)
    }

    static func qcaBluetooth() {
        check(QCABluetooth.baudCode(115_200) == 0 && QCABluetooth.baudCode(3_200_000) == 17 && QCABluetooth.baudCode(1234) == nil)
        var (h, t) = makeHost(start: false)
        var version = cat([0, 0x19, 12], le32(0x13), le16(0x1234), le16(0x0201), le32(0x400c_0200))
        var ack: [UInt8] = [0, 0x1e]
        var acked = 0
        t.custom = { op, p in
            guard op == 0xfc00 else { return op == 0xfc48 ? [] : nil }
            switch p[0] {
            case 0x19: return [complete(op, version)]
            case 0x23: return [complete(op, [0, 0x23, 2, 0x01, 0x0a])]
            default: acked += 1; return [complete(op, ack)]
            }
        }
        let v = QCABluetooth.version(&h)
        check(v?.product == 0x13 && v?.patch == 0x1234 && v?.rom == 0x0201 && v?.soc == 0x400c_0200 && v?.romCode == 0x21)
        check(QCABluetooth.boardID(&h) == 0x010a)
        let good = version
        version[1] = 0x20; check(QCABluetooth.version(&h) == nil)
        version = Array(good[0..<11]) + zeros(4); check(QCABluetooth.version(&h) == nil)
        t.sent = []; check(QCABluetooth.requestBaud(&h, 3_000_000) == .success && t.commands == [[0x48, 0xfc, 1, 14]])
        check(QCABluetooth.requestBaud(&h, 9601) == .unsupported && t.sent.count == 1)
        let fast = patchImage(mode: 3), slow = patchImage(mode: 0)
        check(QCABluetooth.skipsAcks(keep(fast)) == true && QCABluetooth.skipsAcks(keep(slow)) == false)
        check(QCABluetooth.skipsAcks(keep(tlv(2, zeros(20)))) == false && QCABluetooth.skipsAcks(keep(tlv(9, zeros(20)))) == nil)
        let elf = hexBytes("7f454c46") + zeros(60)
        check(QCABluetooth.skipsAcks(keep(elf)) == true && QCABluetooth.skipsAcks(keep(Array(elf[0..<40]))) == nil)
        check(everyPrefix(patchImage(mode: 3, size: 40)) { QCABluetooth.skipsAcks($0) == nil })
        // Acknowledged download, exactly two segments.
        let exact = tlv(2, pattern(482))
        t.sent = []; acked = 0
        check(QCABluetooth.download(&h, keep(exact)) == .success && acked == 2 && t.commands.count == 2)
        check(t.commands.allSatisfy { $0[3] == 0x1e && $0[4] == 243 } && t.commands.flatMap { $0[5...] } == exact)
        // Fast download waits only for the last segment.
        t.sent = []
        let responder = t.custom!
        var count = 0
        t.custom = { op, p in count += 1; return count < 3 ? [] : responder(op, p) }
        check(QCABluetooth.download(&h, keep(fast)) == .success && count == 3 && t.commands.flatMap { $0[5...] } == fast)
        t.custom = responder
        ack = [0, 0x19]; check(QCABluetooth.download(&h, keep(slow)) == .fault)
        ack = [1, 0x1e]; check(QCABluetooth.download(&h, keep(slow)) == .denied)
        let body = cat(nvmTag(2, zeros(6)), nvmTag(99, [1, 2]), nvmTag(17, [0x01, 0x00, 0x55]), nvmTag(27, [0x10]))
        for wrap in [false, true] {
            var img = wrap ? tlv(4, tlv(2, body)) : tlv(2, body)
            let o = wrap ? 8 : 4
            check(withMutableBytes(&img) { QCABluetooth.prepareConfig($0, baud: 3_200_000, inBandSleep: true, address: peer) } == .success)
            let want = cat(nvmTag(2, bd(peer)), nvmTag(99, [1, 2]), nvmTag(17, [0x81, 17, 0x55]), nvmTag(27, [0x11]))
            check(Array(img[o...]) == want)
            check(withMutableBytes(&img) { QCABluetooth.prepareConfig($0, baud: 115_200, inBandSleep: false) } == .success)
            check(Array(img[o...]) == cat(nvmTag(2, bd(peer)), nvmTag(99, [1, 2]), nvmTag(17, [0x01, 0, 0x55]), nvmTag(27, [0x11])))
        }
        func prep(_ img: [UInt8], _ baud: UInt32 = 115_200) -> DriverStatus {
            var i = img
            return withMutableBytes(&i) { QCABluetooth.prepareConfig($0, baud: baud, inBandSleep: true) }
        }
        check(prep(tlv(2, body), 1) == .unsupported && prep(fast) == .invalidArgument)
        for bad in [nvmTag(2, zeros(5)), nvmTag(17, zeros(2)), nvmTag(27, []), Array(nvmTag(17, zeros(3)).dropLast())] {
            check(prep(tlv(2, bad)) == .invalidArgument)
        }
        check(everyPrefix(tlv(2, body)) { prep(array($0)) == .invalidArgument })
        t.sent = []; check(QCABluetooth.finish(&h) == .success && h.ready && t.commands[0] == [0x17, 0xfc, 2, 0x14, 0] && t.ops[1] == 0x0c03)
        check(QCABluetooth.shutdown(&h) == .success && t.ops.last == 0xfc08)
        t.custom = { op, _ in [complete(op, [1])] }; t.sent = []
        check(QCABluetooth.finish(&h) == .denied && t.sent.count == 1)
    }

    static func inBandSleep() {
        var s = QCAInBandSleep()
        check(!s.awake && s.idle() == nil && s.beforeSending() == 0xfd)
        check(s.received(0xfd) == 0xfc && s.received(0xfe) == nil && !s.awake)
        check(s.received(0xfc) == nil && s.awake && s.beforeSending() == nil)
        check(s.idle() == 0xfe && !s.awake && s.beforeSending() == QCAInBandSleep.wake)
    }

    static func qrtrPackets() {
        let a = QRTRAddress(1, 0x4000), b = QRTRAddress(7, 0x22)
        let wire = qrtr(1, (1, 0x4000), (7, 0x22), ack: true, [1, 2, 3, 4, 5])
        check(encoded { QRTRPacket.encode(type: 1, from: a, to: b, ack: true, keep([1, 2, 3, 4, 5]), into: $0) } == wire)
        check(encoded { QRTRPacket.encode(type: 1, from: a, to: b, keep([]), into: $0) } == nil)
        let p = QRTRPacket(keep(wire))!
        check(p.type == 1 && p.source == a && p.destination == b && p.wantsAck && array(p.payload) == [1, 2, 3, 4, 5])
        check(everyPrefix(wire) { QRTRPacket($0) == nil })
        var bad = wire; putLE(&bad, 4, 0x100); check(QRTRPacket(keep(bad)) == nil)
        bad = wire; putLE(&bad, 20, 0xffff_ffff); check(QRTRPacket(keep(bad)) == nil)
        check(QRTRPacket(keep(qrtr(2, (7, ctl), (1, 0xffff), [2, 0, 0, 0])))?.destination.port == QRTRAddress.control)
        let v2 = cat([3, 1, 1, 4], le32(3), le16(7), le16(0x22), le16(1), le16(0xfffe), zeros(4), [9, 8, 7, 0])
        let q = QRTRPacket(keep(v2))!
        check(q.source == QRTRAddress(7, 0x22) && q.destination == QRTRAddress(1, QRTRAddress.control) && q.wantsAck)
        check(array(q.payload) == [9, 8, 7])
        check(everyPrefix(v2) { QRTRPacket($0) == nil })
        check(QRTRService(service: 0x45, version: 1, instance: 2, address: a).instance == 0x201)
    }

    static func qrtrLink() {
        typealias Link = QRTRLink<MockChannel>
        var a = arena()
        let c = MockChannel(), out = bytes(256)
        check(Link(link: c, arena: &a, mtu: 64) == nil)
        var l = Link(link: c, arena: &a, mtu: 256, services: 4)!
        let early = l.bind(to: QRTRAddress(7, 50))!
        check(early == 0x4000 && l.send(early, keep([1])) == .notReady && l.send(0x4001, keep([1])) == .invalidArgument)
        let mine = l.publish(0x40, version: 1, instance: 2)!
        check(l.start() == .success && l.start() == .success && c.sent == [qrtr(2, (1, ctl), (0xffff_ffff, ctl), words([2, 0, 0, 0, 0]))])
        c.sent = []
        c.inbox = [[1, 2, 3], qrtrCtl(2, from: 1), qrtrCtl(2), qrtrCtl(4, [0x45, 0x101, 7, 60]), qrtrCtl(4, [0x45, 0x101, 7, 60]),
                   qrtrCtl(4, [0x45, 0x201, 7, 61]), qrtrCtl(4, [9, 1, 1, 5]), qrtr(4, (7, ctl), (1, ctl), words([4, 9]))]
        l.pump()
        check(l.heard && l.peer == 7 && l.services.count == 3)
        check(c.sent == [qrtr(4, (1, ctl), (7, ctl), words([4, 0x40, 0x201, 1, Int(mine)]))])
        check(l.find(0x45)?.address == QRTRAddress(7, 60) && l.find(0x45, instance: 2)?.address.port == 61)
        check(l.find(0x45, instance: 3) == nil && l.find(0x40) == nil && l.find(9) == nil)
        c.inbox = [qrtrCtl(5, [0x45, 0x101, 7, 60]), qrtrCtl(5, [0x40, 0x201, 1, Int(mine)])]; l.pump()
        check(l.find(0x45)?.address.port == 61 && l.services.count == 2)
        // Data, acknowledgements, and holding for another port.
        let id = l.bind(to: QRTRAddress(7, 61))!
        c.sent = []
        c.inbox = [qrtr(1, (7, 99), (1, Int(id)), [6, 6, 6, 6]), qrtr(1, (7, 61), (1, 0x5000), [6, 6, 6, 6]),
                   qrtr(1, (7, 61), (1, Int(id)), ack: true, [1, 2, 3])]
        check(l.receive(early, into: out) == nil)
        check(c.sent == [qrtr(7, (1, Int(id)), (7, 61), words([7, 1, Int(id), 0, 0]))])
        check(l.receive(id, into: out) == 3 && Array(out[0..<3]) == [1, 2, 3] && l.receive(id, into: out) == nil)
        c.inbox = [qrtr(1, (7, 61), (1, Int(id)), zeros(8))]; check(l.receive(id, into: bytes(4)) == nil)
        // Flow control.
        c.sent = []
        for _ in 0..<10 { check(l.send(id, keep([1, 2, 3, 4])) == .success) }
        check(c.sent[0] == qrtr(1, (1, Int(id)), (7, 61), [1, 2, 3, 4]))
        check(c.sent.map { getLE($0, 16) } == [0, 0, 0, 0, 1, 0, 0, 0, 0, 0])
        check(l.send(id, keep([1])) == .busy)
        c.inbox = [qrtr(7, (7, 61), (1, Int(id)), words([7, 7, 61, 0, 0]))]; check(l.send(id, keep([1])) == .success)
        // A hosted service answers its latest caller.
        c.inbox = [qrtr(1, (7, 0x4100), (1, Int(mine)), [5])]
        check(l.receive(mine, into: out) == 1 && l.send(mine, keep([6])) == .success)
        check(fields(c.sent.last!)[6...7] == [7, 0x4100])
        c.sent = []
        let second = l.publish(0x41, version: 1, instance: 0)!
        check(c.sent.count == 1 && getLE(c.sent[0], 4) == 4)
        c.sent = []; l.unbind(second); l.unbind(second); l.unbind(3)
        check(c.sent.map { fields($0)[8...] }.map(Array.init) == [[5, 0x41, 1, 1, Int(second)], [6, 1, Int(second), 0, 0]])
        c.inbox = [qrtr(1, (7, 61), (1, Int(id)), [1])]
        l.pump(); l.unbind(id)
        let again = l.bind(to: QRTRAddress(7, 61))!
        check(again == id && l.receive(again, into: out) == nil)
        c.inbox = [qrtrCtl(3)]; l.pump(); check(!l.heard && l.find(0x45) == nil && l.services.count == 1)
        c.inbox = (0..<6).map { qrtrCtl(4, [100 + $0, 1, 7, 200 + $0]) }; l.pump()
        check(l.services.count == 4 && l.publish(1, version: 1, instance: 0) == nil)
        check((0..<70).filter { _ in l.bind(to: QRTRAddress(7, 1)) != nil }.count == 61) // 64 ports, 3 in use
    }

    static func qmiMessages() {
        let b = bytes(64)
        var w = QMIBuilder(b, transaction: 0x0102, id: 0x0304)
        w.field(0x10, 0xaabbccdd); w.field(0x11, keep([9])); w.begin(0x12); w.put(5, 1); w.raw(keep([6, 7])); w.end()
        let m = array(w.finish()!)
        check(m == hexBytes("00 0201 0403 1100 10 0400 ddccbbaa 11 0100 09 12 0300 050607"))
        let q = QMIMessage(keep(m))!
        check(q.type == QMIMessage.request && q.transaction == 0x0102 && q.id == 0x0304)
        check(q.value(0x10, 4) == 0xaabbccdd && q.value(0x10, 2) == nil && q.field(0x13) == nil && array(q.field(0x12)!) == [5, 6, 7])
        check(q.error == 1)
        check(everyPrefix(m) { QMIMessage($0) == nil })
        check((1..<(m.count - 7)).allSatisfy { n in
            var cut = Array(m[0..<(7 + n)]); putLE(&cut, 5, n, 2)
            return (QMIMessage(keep(cut)) != nil) == (n == 7 || n == 11)
        })
        var r = QMIBuilder(b, type: QMIMessage.response, transaction: 1, id: 2)
        r.success(); check(QMIMessage(r.finish()!)?.error == nil)
        check(QMIMessage(keep(qmi(2, 1, 2, [qtlv(2, [1, 0, 0x30, 0])])))?.error == 0x30)
        check((0..<14).allSatisfy { var s = QMIBuilder(bytes($0), transaction: 1, id: 2); s.field(1, 0); return s.finish() == nil })
        var huge = QMIBuilder(bytes(70000), transaction: 1, id: 2)
        huge.field(1, keep(zeros(40000))); huge.field(3, keep(zeros(26000))); check(huge.finish() == nil)
    }

    static func qmiClient() {
        var a = arena()
        check(QMIClient(channel: MockChannel(), clock: MockClock(), arena: &a, mtu: 32) == nil)
        var (q, c) = makeClient(mtu: 128)
        c.reply = { req in
            let t = getLE(req, 1, 2)
            return [ind(0x50), [1, 2], qmi(2, t + 1, 0x20, [qmiOK]), qmi(2, t, 0x21, [qmiOK]), ind(0x51),
                    qmiReply(req, [qmiOK, qtlv(0x10, le32(77))])]
        }
        check(q.call(0x20) { $0.field(1, 3) }?.value(0x10, 4) == 77 && q.lastError == 0)
        check(qmiFields(c.sent[0]) == [1: le32(3)])
        check(q.nextIndication()?.id == 0x50 && q.nextIndication()?.id == 0x51 && q.nextIndication() == nil)
        c.reply = { [qmiReply($0, [qtlv(2, [1, 0, 0x5a, 0])])] }
        check(q.call(0x20) == nil && q.lastError == 0x5a && getLE(c.sent[1], 1, 2) != getLE(c.sent[0], 1, 2))
        c.reply = nil; check(q.call(0x20) == nil && q.lastError == 0xffff)
        check(q.call(0x20) { $0.field(1, keep(zeros(200))) } == nil && c.sent.count == 3)
        c.inbox = [qmi(2, 1, 1, [qmiOK]), ind(0x60), ind(0x61, [qtlv(1, [4])])]
        check(q.waitFor(0x61)?.value(1, 1) == 4 && q.waitFor(0x62) == nil)
        // An overfull queue drops the excess.
        c.reply = { req in (0..<8).map { ind(0x100 + $0, [qtlv(1, zeros(10))]) } + [qmiReply(req)] }
        check(q.call(0x20) != nil)
        var ids: [Int] = []
        while let m = q.nextIndication() { ids.append(Int(m.id)) }
        check(!ids.isEmpty && ids.count < 8 && ids == Array(0x100..<(0x100 + ids.count)))
        var (big, bc) = makeClient(mtu: 70000)
        bc.inbox = [ind(1, [qtlv(1, zeros(40000)), qtlv(3, zeros(25529))]), ind(2)]
        check(bc.inbox[0].count == 65542 && big.nextIndication()?.id == 2)
    }

    static func qcaFiles() {
        let fw = container("QCOM-ATH12K-FW", [blob(0, [1, 2, 3, 4, 5]), blob(2, [10, 11, 12]), blob(3, [20, 21, 22, 23])])
        check(array(QCAWirelessFiles.firmware(keep(fw), 2)!) == [10, 11, 12])
        check(array(QCAWirelessFiles.firmware(keep(fw), 3)!) == [20, 21, 22, 23] && QCAWirelessFiles.firmware(keep(fw), 7) == nil)
        check(everyPrefix(fw) { QCAWirelessFiles.firmware($0, 3) == nil })
        check(!QCAWirelessFiles.elements(keep(le32(1) + le32(0xffff_ffff))) { _, _ in true })
        func entry(_ id: Int, _ names: [String], _ d: UInt8) -> [UInt8] {
            blob(id, names.flatMap { blob(0, Array($0.utf8)) } + blob(1, [d]))
        }
        let board = container("QCA-ATH12K-BOARD", [entry(0, ["one", "uno"], 1), entry(0, ["two"], 2), entry(1, ["one"], 3)])
        func find(_ n: String, _ reg: Bool = false) -> [UInt8]? { QCAWirelessFiles.board(keep(board), name: keep(n), regulatory: reg).map(array) }
        check(find("one") == [1] && find("uno") == [1] && find("two") == [2] && find("one", true) == [3])
        check(find("two", true) == nil && find("on") == nil && QCAWirelessFiles.board(keep(fw), name: keep("one")) == nil)
        check(everyPrefix(board) { QCAWirelessFiles.board($0, name: keep("one"), regulatory: true) == nil })
        let full = rendered { QCAWirelessFiles.boardName(vendor: 0x17cb, device: 0x1107, subVendor: 0x0a, subDevice: 0xbeef, chip: 2, board: 255, &$0) }
        check(full == "bus=pci,vendor=17cb,device=1107,subsystem-vendor=000a,subsystem-device=beef,qmi-chip-id=2,qmi-board-id=255")
        check(rendered { QCAWirelessFiles.fallbackName(chip: 1, board: 16, &$0) } == "bus=pci,qmi-chip-id=1,qmi-board-id=16")
    }

    static func qcaLoader() {
        typealias Loader = QCAWirelessLoader<MockChannel, MockClock>
        check(Loader.service == 0x45)
        let (q, c) = makeClient()
        var l = Loader(q)
        var extra: [Int: [[UInt8]]] = [:]
        c.reply = { req in
            let id = getLE(req, 3, 2)
            switch id {
            case 0x34: return [ind(0x35, [qtlv(1, cat([2], le32(0x1000), le32(1), [1], zeros(13), le32(0x2000), le32(4), [0]))]), qmiReply(req)]
            case 0x36: return [qmiReply(req), ind(0x37)]
            case 0x3c: return [qmiReply(req), ind(0x38)]
            default: return [qmiReply(req, [qmiOK] + (extra[id] ?? []))]
            }
        }
        func last() -> (Int, [Int: [UInt8]]) { (getLE(c.sent.last!, 3, 2), qmiFields(c.sent.last!)) }
        check(l.register() == .success && c.sent.map { getLE($0, 3, 2) } == [0x20, 0x34])
        let reg = qmiFields(c.sent[0])
        check(reg[0x10] == [1] && reg[0x15] == Array("LENK".utf8) && reg[0x16] == [1] && reg[0x17] == [1] && last().1[0x10] == le32(1))
        var asked: [[UInt32]] = []
        check(l.provideMemory { n, k in asked.append([n, k]); return 0x1_0000_0000 + UInt64(k) << 16 } == .success)
        check(asked == [[0x1000, 1], [0x2000, 4]] && last().0 == 0x36)
        check(last().1[1] == cat([2], le64(0x1_0001_0000), le32(0x1000), le32(1), [0], le64(0x1_0004_0000), le32(0x2000), le32(4), [0]))
        extra[0x24] = [qtlv(0x10, le32(2) + le32(0xb)), qtlv(0x11, le32(0x1c)), qtlv(0x12, le32(0x4017_0200)),
                       qtlv(0x13, le32(0x1100_abcd) + [3, 65, 66, 67]), qtlv(0x14, Array("QC_IMAGE 1".utf8)), qtlv(0x15, [2])]
        check(l.identify() == .success)
        let i: QCAWirelessInfo = l.info
        check(i.chip == 2 && i.family == 0xb && i.board == 0x1c && i.soc == 0x4017_0200 && i.firmware == 0x1100_abcd && i.radios == 2)
        check(i.build.matches("QC_IMAGE_1"))
        let file = hexBytes("7f454c46") + pattern(7000)
        c.sent = []; check(l.download(keep(file)) == .success && c.sent.count == 2)
        let s0 = qmiFields(c.sent[0]), s1 = qmiFields(c.sent[1])
        check(s0[1] == [1] && s0[0x10] == le32(0x1c) && s0[0x11] == le32(7004) && s0[0x12] == le32(0) && s0[0x14] == [0] && s0[0x15] == [1])
        check(s1[0x11] == le32(860) && s1[0x12] == le32(1) && s1[0x14] == [1] && Array(s1[0x13]![0..<2]) == le16(860))
        check(Array(s0[0x13]![2...]) + Array(s1[0x13]![2...]) == file)
        check(l.download(keep([1, 2, 3]), kind: 4) == .success && last().1[0x15] == [4])
        check(l.download(keep([])) == .invalidArgument)
        check(l.finish(companion: dma(4096, at: 0x2_0000_1000)) == .success && last().0 == 0x3c)
        check(last().1 == [1: le64(0x2_0000_1000), 2: le32(4096)])
        func configure(_ e: [QCACopyEngine], _ r: [QCAServiceRoute], _ s: [UInt32]) -> DriverStatus {
            e.withUnsafeBufferPointer { e in r.withUnsafeBufferPointer { r in s.withUnsafeBufferPointer { l.configure(e, r, shadows: $0) } } }
        }
        let eng = QCACopyEngine(0, 2, 16, 2048, 0), route = QCAServiceRoute(0x100, 2, 3)
        check(configure([eng], [route], [0x3c0]) == .success && last().0 == 0x23)
        check(last().1 == [0x10: Array("WIN".utf8), 0x11: [1] + words([0, 2, 16, 2048, 0]), 0x12: [1] + words([0x100, 2, 3]), 0x17: [1] + le32(0x3c0)])
        check(configure([eng], [route], []) == .success && last().1[0x17] == nil)
        check(configure(.init(repeating: eng, count: 13), [], []) == .invalidArgument)
        check(configure([], .init(repeating: route, count: 25), []) == .invalidArgument)
        check(l.setRunning(true) == .success && last().0 == 0x22 && last().1[1] == le32(0))
        check(l.setRunning(false) == .success && last().1[1] == le32(4))
        extra[0x24] = [qtlv(0x13, [1])]
        check(l.identify() == .success && l.info.board == 0xff && l.info.firmware == 0)
        // Failures.
        func memory(_ d: [UInt8]?, _ grant: UInt64? = 0x1000) -> DriverStatus {
            c.inbox = [ind(0x35, d.map { [qtlv(1, $0)] } ?? [])]
            return l.provideMemory { _, _ in grant }
        }
        let seg = cat([1], le32(4096), le32(1), [0])
        check(memory(nil) == .fault && memory([]) == .fault && memory([53]) == .fault)
        check(everyPrefix(seg) { memory(array($0)) == .fault } && memory(seg, nil) == .exhausted)
        l.memoryBudget = 4095; check(memory(seg) == .exhausted && l.provideMemory { _, _ in 0 } == .timedOut)
        c.reply = { [qmiReply($0, [qtlv(2, [1, 0, 3, 0])])] }
        check(l.register() == .fault && l.identify() == .fault && l.download(keep([1])) == .fault)
        c.reply = { [qmiReply($0)] }; check(l.finish(companion: dma(64)) == .timedOut)
        c.reply = nil; check(l.setRunning(true) == .timedOut)
    }

    static func htcAndWMI() {
        let f = encoded { HTCFrame.encode(2, sequence: 9, credit: true, keep([1, 2, 3, 4]), into: $0) }!
        check(f == hexBytes("02 01 0400 00 09 0000 01020304"))
        let g = HTCFrame(keep(f))!
        check(g.endpoint == 2 && array(g.payload) == [1, 2, 3, 4] && g.trailer.count == 0)
        check(everyPrefix(f) { HTCFrame($0) == nil })
        func credits(_ trailer: [UInt8]) -> [[UInt8]] {
            let h = HTCFrame(keep(cat([1, 2], le16(4 + trailer.count), [UInt8(trailer.count), 0, 0, 0], [9, 9, 9, 9], trailer)))!
            check(array(h.payload) == [9, 9, 9, 9])
            var out: [[UInt8]] = []
            h.forEachCredit { out.append([$0, $1]) }
            return out
        }
        check(credits(hexBytes("00 04 0000 00000000 01 080000 02 03 0000 04 05 0000")) == [[2, 3], [4, 5]])
        check(credits(hexBytes("01 080000 02 03 0000")) == [] && credits([1, 4]) == [])
        check(HTCFrame(keep(hexBytes("01 02 0400 08 00 0000 00000000"))) == nil)
        let ready = HTCFrame.ready(keep(hexBytes("0100 0200 0007 08 00")))
        check(ready?.credits == 2 && ready?.size == 0x700 && ready?.endpoints == 8)
        check(HTCFrame.ready(keep(hexBytes("0100 0200 0000 08 00"))) == nil && HTCFrame.ready(keep(zeros(7))) == nil)
        check(encoded { HTCFrame.connect(HTCFrame.controlService, credits: 2, into: $0) } == hexBytes("0200 0001 0002 0000"))
        check(encoded { HTCFrame.connect(HTCFrame.dataService, credits: nil, into: $0) } == hexBytes("0200 0003 0800 0000"))
        let conn = HTCFrame.connected(keep(hexBytes("0300 0001 00 02 0008")))
        check(conn?.service == 0x100 && conn?.endpoint == 2 && conn?.limit == 0x800)
        check(HTCFrame.connected(keep(hexBytes("0300 0001 01 02 0008"))) == nil && HTCFrame.connected(keep([3, 0])) == nil)
        check(encoded { HTCFrame.complete(into: $0) } == [5] + zeros(11))
        check(WMIMessage.header(35, 0x24) == 0x0023_0024 && WMIMessage(keep([1, 0, 0])) == nil)
        let body = cat(zeros(24), mac(ap), [0, 0], le32(0))
        let msg = WMIMessage(keep(le32(0x0100_0002) + wtlv(17, zeros(4)) + wtlv(35, body)))!
        check(msg.id == WMIMessage.ready && msg.address == ap && msg.field(99) == nil && msg.received == nil)
        var failed = body; failed[32] = 1
        check(WMIMessage(keep(le32(2) + wtlv(35, failed)))?.address == nil)
        check(everyPrefix(le32(2) + wtlv(35, body)) { WMIMessage($0)?.address == nil })
        func rx(len: Int = 5, mhz: Int = 5180, snr: Int = 40, id: Int = 0x7001) -> WMIMessage {
            var h = zeros(68)
            putLE(&h, 4, snr); putLE(&h, 16, len); putLE(&h, 64, mhz)
            return WMIMessage(keep(le32(id) + wtlv(44, h) + wtlv(17, [1, 2, 3, 4, 5, 0, 0, 0])))!
        }
        let got = rx().received
        check(got?.mhz == 5180 && got?.dBm == -55 && array(got!.frame) == [1, 2, 3, 4, 5])
        for m in [rx(len: 0), rx(len: 9), rx(mhz: 0x10000 + 5180), rx(mhz: 100), rx(id: 0x3001)] { check(m.received == nil) }
    }

    static func mhiSetup() {
        typealias M = MHIHost<MockRegs, MockClock>
        let e = MHIEvent(keep(cat(le64(0x1_2345_6780), le32(0x0200_0140), le32(0x1522_0000))))
        check(e.pointer == 0x1_2345_6780 && e.type == 0x22 && e.code == 2 && e.channel == 0x15 && e.length == 0x140)
        check(MHIEvent(keep([])).type == 0 && MHIEnvironment(rawValue: 2) == .runtime && MHIEnvironment(rawValue: 8) == nil)
        let d = MockMHI(), k = fastClock()
        func make(_ r: MockRegs? = nil, mem: DMABuffer? = nil, slots: DMABuffer? = nil, up: UInt8 = 20) -> Bool {
            M(regs: r ?? d.regs, clock: k, memory: mem ?? d.memory, slots: slots ?? d.slots, up: up) != nil
        }
        check(make() && !make(MockRegs(0x800)) && !make(mem: dma(8192)) && !make(mem: dma(16384, at: 0x8000_0800)))
        check(!make(slots: dma(4096)) && !make(up: 21) && !make(up: 127))
        for (o, v): (UInt64, UInt32) in [(0x08, 0xffff_ffff), (0x08, 0), (0x28, 0x80), (0x28, 0x1ff0), (0x2c, 0x2000)] {
            let old = d.regs[o]; d.regs[o] = v
            check(!make())
            d.regs[o] = old
        }
        var h = d.host()
        d.regs[d.bhi + 0x28] = 3; d.regs[d.bhi + 0x30] = 0xef0e_0003
        check(h.slotBytes == 1024 && h.serial() == 0xcafe_f00d && h.readEnvironment() == .crashDump && h.bootError() == 0xef0e_0003)
        d.regs[d.bhi + 0x28] = 99; check(h.readEnvironment() == nil)
        let img = dma(2500, at: 0x3_0000_0000), table = dma(64)
        let t = M.segmentTable(img, segment: 1024, into: table)!
        check(array(t.cpu) == cat(le64(0x3_0000_0000), le64(1024), le64(0x3_0000_0400), le64(1024), le64(0x3_0000_0800), le64(452)))
        check(M.segmentTable(img, segment: 256, into: table) == nil && M.segmentTable(img, segment: 0, into: table) == nil)
        check(h.loadPrimary(dma(0)) == .invalidArgument && h.loadSecondary(table: dma(20)) == .invalidArgument)
        check(h.activate(window: MMIORange()) == .invalidArgument && h.activate(window: d.window) == .timedOut)
        check(h.boot(dma(3 << 20), table: table, window: d.window) == .exhausted)
        d.primaryStatus = 3 << 30; check(h.loadPrimary(img) == .fault)
        d.primaryStatus = 0; check(h.loadPrimary(img) == .timedOut)
        d.primaryStatus = 2 << 30
        check(h.loadPrimary(img) == .success && d.reg64(d.bhi + 8) == img.device && d.regs[d.bhi + 0x10] == 2500)
        d.regs[0x18] = 0x1f00; check(h.activate(window: d.window) == .fault)
        d.secondaryStatus = 3 << 30; check(h.loadSecondary(table: t) == .fault)
    }

    static func mhiTraffic() {
        let d = MockMHI()
        var h = d.host()
        let out = bytes(2048)
        check(h.send(keep([1])) == .notReady && h.receive(into: out) == nil)
        let img = dma(600 << 10, at: 0x1_a000_0000), table = dma(4096, at: 0x1_b000_0000)
        UnsafeMutableRawBufferPointer(rebasing: img.cpu[(512 << 10)...]).copyBytes(from: hexBytes("7f454c46"))
        check(h.boot(img, table: table, window: d.window) == .success && h.state == 2 && h.environment == .runtime)
        check(d.reg64(d.bhi + 8) == img.device && d.regs[d.bhi + 0x10] == 512 << 10)
        check(d.reg64(d.bhie + 0x2c) == table.device && d.regs[d.bhie + 0x34] == 16)
        check(array(table.cpu)[0..<16] == (le64(img.device + (512 << 10)) + le64(88 << 10))[...])
        check(d.reg64(0x80) == d.window.base && d.reg64(0x88) == d.window.base + d.window.length - 1 && d.regs[0x10] >> 16 == 2)
        check(d.commands.map { [$0.type, $0.channel] } == [[0x12, 20], [0x12, 21]])
        check(d.r32(d.channel(20)) & 0xff == 1 && d.r32(d.channel(20) + 4) == 1 && d.r32(d.channel(21) + 4) == 2)
        check(h.send(keep([])) == .invalidArgument && h.send(keep(zeros(1025))) == .invalidArgument)
        // Enough traffic to wrap every ring.
        check((0..<300).allSatisfy { i in
            let m = [UInt8(i & 0xff), UInt8(i >> 8), 0x55]
            return h.send(keep(m)) == .success && d.received.last == m
                && d.deliver(m + [1]) && h.receive(into: out) == 4 && Array(out[0..<4]) == m + [1]
        })
        for _ in 0..<70 { d.post(0x20, code: 2); h.poll() }
        check(!h.failed && h.receive(into: out) == nil)
        d.autoComplete = false
        check((0..<15).allSatisfy { _ in h.send(keep([7])) == .success } && h.send(keep([7])) == .busy)
        d.finishSends(); check(h.send(keep([8])) == .success)
        d.finishSends(); d.autoComplete = true
        var queued = 0
        while d.deliver([UInt8(queued), 0]) { queued += 1 }
        check(queued == 15 && h.receive(into: bytes(1)) == nil && d.deliver([99, 0])) // oversized is dropped
        check((1..<15).allSatisfy { h.receive(into: out) == 2 && out[0] == UInt8($0) })
        check(h.receive(into: out) == 2 && out[0] == 99)
        // A reset starts over cleanly.
        d.deliver([5, 5]); h.poll()
        check(h.reset() == .success && h.state == 0 && h.send(keep([1])) == .notReady)
        check(h.waitFor(.runtime) == .timedOut)
        d.commands = []
        let plain = dma(4096, at: 0x1_a000_0000)
        check(h.boot(plain, table: table, window: d.window) == .success && !h.failed && d.commands.count == 2)
        check(Array(table.cpu[0..<16]) == le64(plain.device) + le64(4096))
        check(h.receive(into: out) == nil && d.deliver([4, 2]) && h.receive(into: out) == 2 && out[0] == 4)
    }

    static func mhiFailures() {
        func booted(_ d: MockMHI) -> MHIHost<MockRegs, MockClock> {
            var h = d.host()
            check(h.boot(dma(4096, at: 0x1_a000_0000), table: dma(64), window: d.window) == .success)
            return h
        }
        let faults: [(MockMHI) -> Void] = [
            { $0.regs[0x48] = 4 }, { $0.regs[0x48] = 0xffff_ffff },
            { $0.post(0x20, code: 0xff) }, { $0.post(0x40, code: 3) },
            { $0.post(0x22, code: 3, channel: 21, pointer: $0.r64($0.channel(21) + 28)) },
            { $0.post(0x22, code: 2, channel: 21, pointer: $0.r64($0.channel(21) + 28) + 16) },
            { $0.post(0x22, code: 2, channel: 21, pointer: $0.r64($0.channel(21) + 28), length: 2000) },
            { $0.post(0x22, code: 2, channel: 20, pointer: 0x1234) },
            { Bytes.w64(0x40, $0.at($0.reg64(0x60) + 28), 0) },
        ]
        for f in faults {
            let d = MockMHI()
            var h = booted(d)
            f(d)
            check(h.send(keep([1])) == .notReady && h.failed && d.received.isEmpty && h.waitFor(.runtime) == .fault)
        }
        let d = MockMHI()
        d.commandCode = 0x10
        var h = d.host()
        check(h.boot(dma(4096, at: 0x1_a000_0000), table: dma(64), window: d.window) == .fault && h.send(keep([1])) == .notReady)
        let e = MockMHI()
        e.announceRuntime = false
        var g = e.host()
        check(g.boot(dma(4096, at: 0x1_a000_0000), table: dma(64), window: e.window) == .timedOut && g.environment == .secondary)
        e.regs.onWrite = nil; check(g.reset() == .timedOut)
        // A pending reset request in the boot ROM is left for the loader.
        e.regs[e.bhi + 0x28] = 0; e.regs[0x48] = 0
        check(g.prepare() == .success && g.snapshot().control == 2 && g.stage == 0)
        e.regs[0x48] = 0xff00; check(g.prepare() == .timedOut && g.lastError == 0xff00)
        e.regs[e.bhi + 0x28] = 3; check(g.prepare() == .notReady && g.lastError == 3)
    }

    static func mhiRecovery() {
        let d = MockMHI()
        var h = d.host()
        let img = dma(4096, at: 0x1_a000_0000), table = dma(64)
        let t = MHIHost<MockRegs, MockClock>.segmentTable(img, into: table)!
        // A completion left by an earlier load is not taken for this one.
        let normal = d.regs.onWrite!
        d.regs.onWrite = { o, v in if o != d.bhie + 0x3c && o != d.bhie + 0x44 { normal(o, v) } else if o == d.bhie + 0x44 { d.regs[o] = 2 << 30 | 0x1234_5670 } }
        d.regs[d.bhie + 0x44] = 2 << 30 | 0x1234_5670
        check(h.loadSecondary(table: t) == .timedOut)
        d.regs.onWrite = { o, v in if o == d.bhie + 0x3c { d.regs[d.bhie + 0x44] = 2 << 30 } else { normal(o, v) } }
        check(h.loadSecondary(table: t) == .success)
        d.regs.onWrite = normal
        d.secondaryStatus = 3 << 30
        check(h.loadSecondary(table: t) == .fault && h.lastError >> 30 == 3)
        d.secondaryStatus = 2 << 30
        check(h.wake() == .notReady && h.reset() == .success && h.lastError == 0)
        let counts = UnsafeMutablePointer<Int>.allocate(capacity: 2)
        counts.initialize(repeating: 0, count: 2)
        h.syncContext = UnsafeMutableRawPointer(counts)
        h.sync = { c, _, out in c!.assumingMemoryBound(to: Int.self)[out ? 0 : 1] += 1 }
        check(h.boot(primary: img, segments: t, window: d.window) == .success && h.stage == 6)
        check(counts[0] > 0 && counts[1] > 0)
        for ctx in [d.channel(20), d.channel(21), d.reg64(0x60), d.reg64(0x60) + 44, d.reg64(0x68)] {
            check(d.r64(ctx + 12) % d.r64(ctx + 20) == 0)
        }
        d.post(0x22, code: 6, channel: 21); h.poll()
        check(!h.failed)
        d.post(0x20, code: 3); h.poll()
        check(h.state == 4 && (d.regs[0x38] >> 8) & 0xff == 4)
        d.post(0x20, code: 2); check(h.wake() == .success)
        d.post(0x40, code: 3); h.poll()
        check(h.failed && h.lastError == 0x4003)
        let e = MockMHI()
        e.announceRuntime = false
        var g = e.host()
        check(g.boot(img, table: table, window: e.window) == .timedOut && g.stage == 5)
    }

    static func qrtrDepartures() {
        var a = arena()
        let c = MockChannel(), out = bytes(64)
        var l = QRTRLink(link: c, arena: &a, mtu: 256, services: 4)!
        check(l.start() == .success)
        c.inbox = [qrtrCtl(2), qrtrCtl(4, [0x45, 1, 7, 60])]; l.pump()
        let id = l.bind(to: QRTRAddress(7, 60))!
        func exhaust() -> Bool {
            for _ in 0..<10 { _ = l.send(id, keep([1])) }
            return l.send(id, keep([1])) == .busy
        }
        check(exhaust())
        c.inbox = [qrtrCtl(6, [7, 61])]; check(l.send(id, keep([1])) == .busy)
        c.inbox = [qrtrCtl(6, [7, 60])]; check(l.send(id, keep([1])) == .success)
        check(exhaust())
        c.inbox = [qrtrCtl(5, [0x45, 1, 7, 60])]; check(l.send(id, keep([1])) == .success)
        check(exhaust())
        c.inbox = [qrtrCtl(3), qrtrCtl(2)]; check(l.send(id, keep([1])) == .success)
        let mine = l.publish(0x40, version: 1, instance: 0)!
        c.inbox = [qrtr(1, (7, 0x4100), (1, Int(mine)), [5])]
        check(l.receive(mine, into: out) == 1)
        for _ in 0..<10 { _ = l.send(mine, keep([1])) }
        check(l.send(mine, keep([1])) == .busy)
        c.inbox = [qrtr(1, (7, 0x4200), (1, Int(mine)), [5])]
        check(l.receive(mine, into: out) == 1 && l.send(mine, keep([1])) == .success)
    }
}
