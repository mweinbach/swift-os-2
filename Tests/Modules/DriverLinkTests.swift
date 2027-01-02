import SwiftOSDriverCore

func tarEntry(_ name: String, _ body: [UInt8], prefix: String = "", type: UInt8 = 48) -> [UInt8] {
    var h = [UInt8](repeating: 0, count: 512)
    func put(_ s: String, _ o: Int) { h.replaceSubrange(o..<(o + s.utf8.count), with: Array(s.utf8)) }
    func octal(_ v: Int, _ w: Int) -> String { let s = String(v, radix: 8); return String(repeating: "0", count: w - s.count) + s }
    put(name, 0); put(octal(0o644, 7), 100); put(octal(body.count, 11), 124)
    h[156] = type
    put("ustar", 257); put("00", 263); put(prefix, 345)
    put("        ", 148)
    put(octal(h.reduce(0) { $0 + Int($1) }, 6), 148)
    h[154] = 0
    return h + body + [UInt8](repeating: 0, count: (512 - body.count % 512) % 512)
}

final class Bell: MailboxController {
    var rung: [UInt32] = []
    func send(channel: UInt32, message: UInt64) -> DriverStatus { rung.append(channel); return .success }
    func receive(channel: UInt32) -> UInt64? { nil }
}

typealias Link = CoprocessorLink<MockRegs, Bell, MockClock>

func sharedMemory() -> SMEM {
    let m = bytes(0x20000), toc = 0x1f000
    Bytes.w32(Bytes.tag("$TOC"), m, toc); Bytes.w32(1, m, toc + 4); Bytes.w32(1, m, toc + 8)
    Bytes.w32(0x1000, m, toc + 32); Bytes.w32(0x10000, m, toc + 36); Bytes.w16(19, m, toc + 46); Bytes.w32(64, m, toc + 48)
    Bytes.w32(Bytes.tag("$PRT"), m, 0x1000); Bytes.w16(19, m, 0x1006)
    Bytes.w32(0x10000, m, 0x1008); Bytes.w32(32, m, 0x100c); Bytes.w32(0x10000, m, 0x1010)
    return SMEM(m)!
}

func makeLink(_ m: SMEM, _ c: MockClock = MockClock(), _ r: MockRegs = MockRegs()) -> Link {
    var x = MachineRemote(.systemControl, device: 0)
    x.peer = 19; x.stateIn = 617; x.stateOut = 616; x.stateBell = 0x2e0002; x.messageBell = 0x2e0000
    c.step = 1000
    var l = Link(remote: x, memory: m, lock: TCSRMutex(regs: r, lock: 3)!, bell: Bell(), clock: c)
    l.timeoutMicroseconds = 200_000
    return l
}

func publish(_ m: SMEM, _ v: UInt32) -> SMP2P {
    check(m.allocate(617, host: 19, size: 340) == .success)
    let s = SMP2P(create: m.writableItem(617, host: 19)!, local: 19, remote: 0)!
    s.update(s.add("slave-kernel")!, mask: ~0, value: v)
    return s
}

@main struct DriverLinkTests {
    static func archive() {
        let long = String(repeating: "d", count: 60)
        let img = tarEntry("qcom/", [], type: 53) + tarEntry("qcom/a.bin", [1, 2, 3]) + tarEntry("./b.bin", [UInt8](repeating: 9, count: 700))
            + tarEntry("c.bin", [7], prefix: long) + [UInt8](repeating: 0, count: 1024)
        let a = FirmwareArchive(keep(img))!
        check(a.count == 3 && a.total == 704)
        check(array(a.image("qcom/a.bin")!) == [1, 2, 3] && a.image("b.bin")?.count == 700)
        check(array(a.image(keep(long + "/c.bin"))!) == [7])
        check(a.image("qcom/") == nil && a.image("c.bin") == nil && a.image("qcom/a") == nil)
        let out = bytes(8)
        check(a.load(HardwareName(literal: "qcom/a.bin"), into: out) == 3 && out[2] == 3)
        check(a.load(HardwareName(literal: "b.bin"), into: out) == nil)
        let chain = FirmwareChain(a, MockFirmware(["z": [5]]))
        check(array(chain.image("z")!) == [5] && chain.image("qcom/a.bin") != nil)

        var bad = img
        bad[600] ^= 1
        check(FirmwareArchive(keep(bad)) == nil)
        check(FirmwareArchive(keep(Array(img[0..<2600]))) == nil)
        check(FirmwareArchive(keep([UInt8](repeating: 0, count: 2048))) == nil && FirmwareArchive(keep([1])) == nil)
    }

    static func resources() {
        var b = BumpDMA(dma(1000))
        let x = b.allocate(bytes: 100, alignment: 64)!, y = b.allocate(bytes: 100, alignment: 256)!
        check(x.device == 0x8000_0000 && y.device == 0x8000_0100 && b.allocate(bytes: 700) == nil)
        let r = MockResources()
        var rr = r
        check(rr.setClocks("a  b\nc", on: true) == .success && r.log == ["clock a on", "clock b on", "clock c on"])
        r.failing = ["b"]
        check(rr.setClocks("b d", on: true) == .fault && !r.has("clock d on"))
        let regs = MockRegs(0x100)
        var w = RegisterWindow(regs, base: 0x40, length: 0x20)!
        w.write32(5, 4); w.write32(6, 0x20)
        check(regs[0x44] == 5 && regs[0x60] == 0 && w.read32(4) == 5 && RegisterWindow(regs, base: 0xf0, length: 0x20) == nil)
    }

    static func link() {
        var a = arena()
        var l = makeLink(sharedMemory())
        check(l.attach(arena: &a) == .notReady && l.step == .state)
        for (v, want) in [(UInt32(3), DriverStatus.fault), (8 | 2, .notReady), (0, .notReady)] {
            let m = sharedMemory()
            _ = publish(m, v)
            var x = makeLink(m)
            check(x.attach(arena: &a) == want)
        }
        let held = MockRegs()
        held.onRead = { _ in 2 }
        let hm = sharedMemory()
        _ = publish(hm, 6)
        var x = makeLink(hm, MockClock(), held)
        check(x.attach(arena: &a) == .exhausted && x.step == .stateItem)

        let silent = sharedMemory()
        _ = publish(silent, 6)
        var q = makeLink(silent)
        check(q.attach(arena: &a) == .timedOut && q.step == .receive)

        let m = sharedMemory(), c = MockClock()
        _ = publish(m, 6)
        var peer: GLINK<Bell>?
        var id: UInt16?
        var pa = arena()
        let buf = bytes(2048)
        c.onTick = {
            if peer == nil, let d = m.writableItem(478, host: 19), let rx = m.item(479, host: 19) {
                check(m.allocate(480, host: 19, size: 16384) == .success)
                peer = GLINK(descriptor: d, transmit: m.writableItem(480, host: 19)!, receive: rx, bell: Bell(),
                             bellChannel: 0, arena: &pa, peerSide: true)
                _ = peer!.start()
            }
            guard peer != nil else { return }
            peer!.poll()
            if peer!.negotiated && id == nil { id = peer!.open("PMIC_RTR_SOCCP_APPS", storage: bytes(8192)) }
            if let id, peer!.receive(id, into: buf) != nil {
                var reply = Array(Bytes.frozen(buf, 12)) + [UInt8](repeating: 0, count: 28)
                putLE(&reply, 12, 2); putLE(&reply, 16, 40000); putLE(&reply, 24, 12000); putLE(&reply, 28, 1)
                check(peer!.send(id, keep(reply)) == .success)
            }
        }
        var k = makeLink(m, c)
        check(k.attach(arena: &a) == .success && k.step == .ready && !k.reused)
        check(k.bell.rung.first == 0x2e0002 && k.bell.rung.contains(0x2e0000))
        check(k.lock.regs[0x3000] == 0 && SMP2P(existing: m.writableItem(616, host: 19)!)?.entry("master-kernel") == 0)
        let ch = k.open("PMIC_RTR_SOCCP_APPS", storage: bytes(16384))!
        var names: [String] = []
        k.forEachChannel { n in names.append(rendered { $0.name(n) }) }
        check(names == ["PMIC_RTR_SOCCP_APPS"])
        var p = PMICGlink(channel: ch, clock: c, scratch: bytes(2048))!
        let r = p.reading()!
        check(r.charging && r.external && r.remaining == 40000 && r.millivolts == 12000)
        check(k.open("nobody", storage: bytes(4096)) == nil)
        k.close()
        check(k.positions.0 == k.positions.1)
        c.onTick = nil
        var again = makeLink(m)
        check(again.prepare(arena: &a) == .success && again.reused)
    }

    static func console() {
        var c = ConsoleSession()
        func send(_ s: String) -> [ConsoleCommand] { s.utf8.map { c.feed($0) }.filter { $0 != .none } }
        check(send("hello\r\nlog\nstatus\ndone\nreset\noff\nfollow\n\nlogs\n") == [.hello, .log, .status, .done, .reset, .off, .follow, .unknown])
        check(send("log" + String(repeating: "x", count: 100) + "\nlog\n") == [.unknown, .log])
        check(rendered { ConsoleSession.header(42, &$0) } == "SWK1 42\n")

        var l = ConsoleLines(lines: bytes(100), data: bytes(16))
        func feed(_ s: String) -> [String] {
            var out: [String] = []
            withBytes(s) { all in
                var o = 0
                while o < all.count {
                    let (n, e) = l.feed(Bytes.rest(all, from: o))
                    o += n
                    func str(_ b: UnsafeRawBufferPointer) -> String { String(decoding: b, as: UTF8.self) }
                    if e == .line { out.append(str(l.word) + "|" + str(l.rest) + "|" + str(l.payload)) }
                    if e == .rejected { out.append("!") }
                }
            }
            return out
        }
        check(feed("ls  /usb\r\n\ndf\n") == ["ls|/usb|", "df||"])
        check(feed("+5 put /a\nab") == [] && l.missing == 3)
        check(feed("\ncd+0 x\n") == ["put|/a|ab\ncd", "x||"])
        check(feed("+17 x\n+ x\n+3\n" + String(repeating: "y", count: 101) + "\nok\n") == ["!", "!", "!", "!", "ok||"])
        check(feed("+9 x\n1") == [] && l.missing == 8)
        l.abandon()
        check(l.missing == 0 && feed("ok\n") == ["ok||"])
    }

    static func main() {
        console()
        archive(); resources(); link()
        print("driver link tests: \(checksRun) checks passed")
    }
}
