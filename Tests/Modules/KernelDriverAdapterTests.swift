import SwiftOSDriverCore

final class FakeVirtIO {
    var regs: [UInt64: UInt32] = [0x00: 0x7472_6976, 0x04: 2, 0x08: 4, 0x34: 8]
    var featuresHigh: UInt32 = 1
    var page: UnsafeMutableRawBufferPointer
    var deviceBase: UInt64 = 0x1_4000_0000
    var respond = true
    var overfill = false
    var partial = false
    var stuckReset = false
    var used: UInt16 = 0
    var seed: UInt8 = 0

    init() { page = .allocate(byteCount: 4096, alignment: 4096) }

    func address(_ r: UInt64) -> Int {
        Int((UInt64(regs[r] ?? 0) | UInt64(regs[r + 4] ?? 0) << 32) - deviceBase)
    }

    func notify() {
        guard respond else { return }
        let view = UnsafeRawBufferPointer(page)
        let desc = address(0x80), avail = address(0x90), done = address(0xa0)
        check(Bytes.le16(view, avail + 2) == used &+ 1)
        let buffer = Int(Bytes.le64(view, desc)! - deviceBase)
        var length = Int(Bytes.le32(view, desc + 8)!)
        check(Bytes.le16(view, desc + 12) == 2)
        if partial { length = min(length, 5) }
        for i in 0..<length { seed &+= 37; page[buffer + i] = seed }
        let element = done + 4 + Int(used % 2) * 8
        Bytes.putLE(0, width: 4, into: page, at: element)
        Bytes.putLE(UInt64(overfill ? length + 1 : length), width: 4, into: page, at: element + 4)
        used &+= 1
        Bytes.putLE(UInt64(used), width: 2, into: page, at: done + 2)
    }
}

struct FakeRegisters: RegisterAccess {
    let d: FakeVirtIO
    var apertureByteCount: UInt64 { 0x200 }
    mutating func read32(_ o: UInt64) -> UInt32 {
        if o == 0x10 { return d.regs[0x14] == 1 ? d.featuresHigh : 0 }
        if o == 0x70 && d.stuckReset { return 1 }
        return d.regs[o] ?? 0
    }
    mutating func write32(_ v: UInt32, _ o: UInt64) {
        d.regs[o] = v
        if o == 0x70 && v == 0 { d.regs[0x44] = 0; d.used = 0 }
        if o == 0x50 { d.notify() }
    }
    mutating func barrier() {}
    mutating func relax() {}
}

func makeDevice(_ d: FakeVirtIO) -> VirtIOEntropyDevice<FakeRegisters> {
    VirtIOEntropyDevice(registers: FakeRegisters(d: d), storage: d.page, deviceAddress: d.deviceBase, pollLimit: 10)!
}

struct FakeLink: NetworkLink {
    var macAddress = MACAddress(0x52, 0x54, 0, 0x12, 0x34, 0x56)
    var mtu: UInt16 = 1500
    var linkState = NetworkLinkState.up
    var rx: [NetworkLinkReceiveResult] = []
    var tx = NetworkLinkTransmitResult.sent
    mutating func pollReceive(into output: UnsafeMutableRawBufferPointer) -> NetworkLinkReceiveResult {
        rx.isEmpty ? .noPacket : rx.removeFirst()
    }
    mutating func transmit(_ frame: UnsafeRawBufferPointer) -> NetworkLinkTransmitResult { tx }
}

@main
struct KernelDriverAdapterTests {
    static func main() {
        var out = [UInt8](repeating: 0, count: 300)

        let d = FakeVirtIO()
        var dev = makeDevice(d)
        check(withMutableBytes(&out) { dev.read(into: $0) } == .unavailable)
        check(dev.start() == .ready && d.regs[0x70] == 0xf)
        for _ in 0..<5 {
            check(withMutableBytes(&out) { dev.read(into: $0) } == .filled(byteCount: 256))
        }
        check(out[0] != 0 && d.page[0x100] == 0, "staging buffer wiped")
        d.partial = true
        var g = SecureRandomGenerator(), h = EntropyHealthMonitor()
        check(withMutableBytes(&out) { g.seed(from: &dev, health: &h, scratch: $0) } == .success)
        check(dev.stop() && d.regs[0x70] == 0)

        let wrong = FakeVirtIO(); wrong.regs[0x08] = 2
        var w = makeDevice(wrong)
        check(w.start() == .unsupported && wrong.regs[0x70] == nil)
        let legacy = FakeVirtIO(); legacy.featuresHigh = 0
        var l = makeDevice(legacy)
        check(l.start() == .unsupported && legacy.regs[0x80] == nil)

        let slow = FakeVirtIO(); slow.respond = false
        var s = makeDevice(slow)
        check(s.start() == .ready)
        check(withMutableBytes(&out) { s.read(into: $0) } == .fault)
        check(withMutableBytes(&out) { s.read(into: $0) } == .unavailable)
        slow.stuckReset = true
        check(!s.stop())

        let over = FakeVirtIO(); over.overfill = true
        var o = makeDevice(over)
        check(o.start() == .ready)
        check(withMutableBytes(&out) { o.read(into: $0) } == .fault)

        var fake = FakeLink()
        let results: [NetworkLinkReceiveResult] = [
            .received(byteCount: 64), .noPacket, .malformedFrame,
            .outputTooSmall(requiredByteCount: 900), .deviceFault,
        ]
        fake.rx = results
        var link = InterfaceNetworkLink(NetworkLinkAdapter(link: fake, medium: .virtual))
        check(link.macAddress == fake.macAddress && link.mtu == 1500 && link.linkState == .up)
        for r in results { check(withMutableBytes(&out) { link.pollReceive(into: $0) } == r) }
        for t in [NetworkLinkTransmitResult.sent, .linkDown, .invalidFrame, .timedOut, .deviceFault] {
            fake.tx = t
            var one = InterfaceNetworkLink(NetworkLinkAdapter(link: fake, medium: .ethernet))
            check(withBytes(out) { one.transmit($0) } == t)
        }
        check(link.statistics.receivedFrames == 1 && link.statistics.receiveErrors == 3)
        print("kernel driver adapter tests: \(checksRun) checks passed")
    }
}
