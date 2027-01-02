import SwiftOSDriverCore

final class Log {
    var events: [String] = []
    var probe: [UInt64: ProbeResult] = [:]
    var fallback = ProbeResult.bound
    var suspendStatus = DriverStatus.success
    var resumeStatus = DriverStatus.success
    var removeStatus = DriverStatus.success
    let tag: String
    init(_ tag: String) { self.tag = tag }
    var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    static func from(_ c: UnsafeMutableRawPointer?) -> Log {
        Unmanaged<Log>.fromOpaque(c!).takeUnretainedValue()
    }
}

nonisolated(unsafe) var timeline: [String] = []
nonisolated(unsafe) var served: [Int] = []

func hooks(_ log: Log, power: Bool = true) -> DriverHooks {
    DriverHooks(
        probe: { c, h in
            let log = Log.from(c)
            timeline.append("probe " + log.tag)
            return (log.probe[h] ?? log.fallback).rawValue
        },
        remove: { c, _ in
            let log = Log.from(c)
            timeline.append("remove " + log.tag)
            return UInt32(log.removeStatus.rawValue)
        },
        suspend: power ? { c, _ in
            let log = Log.from(c)
            timeline.append("suspend " + log.tag)
            return UInt32(log.suspendStatus.rawValue)
        } : nil,
        resume: power ? { c, _ in
            let log = Log.from(c)
            timeline.append("resume " + log.tag)
            return UInt32(log.resumeStatus.rawValue)
        } : nil,
        context: log.context
    )
}

func makeManager(_ capacity: Int = 16) -> DriverManager {
    let registry = UnsafeMutablePointer<DeviceRegistry>.allocate(capacity: 1)
    registry.initialize(to: DeviceRegistry(storage: storage(capacity)))
    timeline = []
    return DriverManager(registry: registry, driverStorage: storage(16))
}

func device(_ name: StaticString, _ c: DeviceClass, at base: UInt64 = 0) -> DeviceDescriptor {
    DeviceDescriptor(
        identity: .named(.deviceTree, name), deviceClass: c,
        registers: base == 0 ? MMIORange() : MMIORange(base: base, length: 0x1000)
    )
}

@main
struct DriverCoreTests {
    static func main() {
        primitives()
        registry()
        binding()
        powerManagement()
        services()
        networking()
        entropy()
        tpm()
        isolation()
        secureWorld()
        firmwareLoading()
        socServices()
        catalog()
        profiles()
        print("driver core tests: \(checksRun) checks passed")
    }

    static func primitives() {
        let name = HardwareName(literal: "qcom,glymur-gcc")
        check(name.matches("qcom,glymur-gcc") && name.hasPrefix("qcom,") && !name.matches("qcom"))
        check(withBytes(String(repeating: "a", count: 49)) { HardwareName($0) } == nil)
        check(withBytes(String(repeating: "a", count: 48)) { HardwareName($0) }?.count == 48)
        check(withBytes("bad name") { HardwareName($0) } == nil)
        check(!HardwareName().matches(""))

        var buffer = [UInt8](repeating: 0, count: 8)
        withMutableBytes(&buffer) {
            check(Bytes.putBE(0x0102_0304, width: 4, into: $0, at: 0))
            check(Bytes.putLE(0x0506, width: 2, into: $0, at: 4))
            check(!Bytes.putLE(0, width: 8, into: $0, at: 1))
            check(!Bytes.putLE(0, width: 1, into: $0, at: -1))
        }
        check(buffer == [1, 2, 3, 4, 6, 5, 0, 0])
        withBytes(buffer) {
            check(Bytes.be32($0, 0) == 0x0102_0304 && Bytes.le16($0, 4) == 0x0506)
            check(Bytes.le64($0, 1) == nil && Bytes.u8($0, Int.max) == nil)
        }

        var text = [UInt8](repeating: 0, count: 32)
        let (out, truncated) = withMutableBytes(&text) { raw -> (String, Bool) in
            var w = TextWriter(storage: raw)
            w.decimal(0); w.byte(32); w.decimal(UInt64.max); w.hex(0xbeef)
            let s = String(decoding: w.written, as: UTF8.self)
            w.text("overflowing text")
            return (s, w.truncated)
        }
        check(out == "0 184467440737095516150xbeef" && truncated)
        withMutableBytes(&text) { raw in
            var w = TextWriter(storage: raw)
            withBytes([0x41, 0x0a, 0x1b]) { w.sanitized($0) }
            check(Array(w.written) == Array("A??".utf8))
        }

        struct Clock: DriverClock {
            var t: UInt64 = 0
            var ticksPerSecond: UInt64 { 1_000_000 }
            mutating func now() -> UInt64 { t }
            mutating func relax() { t += 10 }
        }
        var clock = Clock()
        check(!clock.wait(microseconds: 100) { false } && clock.t == 100)
        var polls = 0
        check(clock.wait(microseconds: 100) { polls += 1; return polls == 3 })
    }

    static func registry() {
        var r = DeviceRegistry(storage: storage(3))
        let a = r.register(device("a", .storage, at: 0x1000))!
        check(r.register(device("b", .storage, at: 0x1800)) == nil, "overlap")
        check(r.register(device("a", .storage, at: 0x1000)) == nil, "duplicate")
        var child = device("c", .input)
        child.parent = a
        let c = r.register(child)!
        check(r.unregister(a) == .busy)
        check(r.unregister(c) == .success)
        check(r.record(c) == nil)
        let d = r.register(device("d", .input))!
        check(d != c && r.record(c) == nil, "stale handle")
        check(r.find(.input) == d && r.find(.input, ordinal: 1) == nil)
        check(r.register(device("e", .gpu)) != nil)
        check(r.register(device("f", .gpu)) == nil && r.rejectedCount == 3)
        check(!r.reportFault(a, quarantine: false))
    }

    static func binding() {
        var m = makeManager()
        let r = m.registry
        let net = r.pointee.register(device("vendor,nic", .ethernet, at: 0x1000))!
        let clk = r.pointee.register(device("vendor,clk", .clockController, at: 0x2000))!
        let orphan = r.pointee.register(device("other", .camera, at: 0x3000))!
        let nic = Log("nic"), generic = Log("generic"), clock = Log("clk")
        m.add(DriverDescriptor(name: "generic", match: .deviceClass(.ethernet), priority: 100, hooks: hooks(generic)))
        m.add(DriverDescriptor(
            name: "nic", match: .named(.deviceTree, "vendor,nic"),
            dependencies: DeviceClassSet(.clockController), hooks: hooks(nic)
        ))
        m.add(DriverDescriptor(name: "clk", match: .namePrefix(.deviceTree, HardwareName(literal: "vendor,c")), hooks: hooks(clock)))
        let report = m.bindAll()
        check(timeline == ["probe clk", "probe nic"], "\(timeline)")
        check(report.bound == 2 && report.unbound == 1)
        check(r.pointee.state(net) == .bound && r.pointee.state(clk) == .bound)
        check(r.pointee.state(orphan) == .discovered)
        check(Bytes.equal(Bytes.view(m.driverName(at: r.pointee.record(net)!.driverIndex)!), "nic"))

        // Declining falls through to the generic driver.
        check(m.unbind(net) == .success && r.pointee.state(net) == .declined)
        check(r.pointee.unregister(net) == .success)
        let again = r.pointee.register(device("vendor,nic", .ethernet, at: 0x1000))!
        nic.probe[again.rawValue] = .declined
        m.bindAll()
        check(timeline.last == "probe generic" && r.pointee.state(again) == .bound)

        // A failed removal quarantines permanently.
        generic.removeStatus = .timedOut
        check(m.unbind(again) == .timedOut)
        check(r.pointee.state(again) == .quarantined && r.pointee.unregister(again) == .denied)

        // Missing dependency, unmet requirement, instance limit, async probe.
        var n = makeManager()
        let s = n.registry
        let waiting = s.pointee.register(device("w", .audio))!
        var needsFirmware = device("fw", .gpu)
        needsFirmware.requirements = .firmware
        let fw = s.pointee.register(needsFirmware)!
        let one = s.pointee.register(device("one", .storage))!
        let two = s.pointee.register(device("two", .storage))!
        let later = s.pointee.register(device("later", .input))!
        let l1 = Log("w"), l2 = Log("fw"), l3 = Log("s"), l4 = Log("later")
        l4.fallback = .pending
        n.add(DriverDescriptor(name: "w", match: .deviceClass(.audio), dependencies: DeviceClassSet(.iommu), hooks: hooks(l1)))
        n.add(DriverDescriptor(name: "fw", match: .deviceClass(.gpu), hooks: hooks(l2)))
        n.add(DriverDescriptor(name: "s", match: .deviceClass(.storage), maximumInstances: 1, hooks: hooks(l3)))
        n.add(DriverDescriptor(name: "later", match: .deviceClass(.input), hooks: hooks(l4)))
        let second = n.bindAll()
        check(second.deferred == 2 && second.bound == 1 && second.unbound == 2)
        check(s.pointee.state(waiting) == .deferred && s.pointee.state(fw) == .discovered)
        check(s.pointee.state(one) == .bound && s.pointee.state(two) == .discovered)
        check(!s.pointee.completeDeferredProbe(waiting))
        check(s.pointee.unregister(later) == .busy)
        check(s.pointee.completeDeferredProbe(later) && s.pointee.state(later) == .bound)
        check(s.pointee.reportFault(later, quarantine: false) && s.pointee.state(later) == .failed)
        n.bindAll()
        check(timeline.filter { $0 == "probe later" }.count == 1)
        check(s.pointee.unregister(waiting) == .success)

        var o = makeManager()
        o.registry.pointee.register(device("net", .ethernet))
        o.registry.pointee.register(device("rng", .entropySource))
        let on = Log("net"), orng = Log("rng")
        o.add(DriverDescriptor(name: "net", match: .deviceClass(.ethernet), stage: .network, hooks: hooks(on)))
        o.add(DriverDescriptor(name: "rng", match: .deviceClass(.entropySource), stage: .security, hooks: hooks(orng)))
        o.bindAll()
        check(timeline == ["probe rng", "probe net"], "stage order")

        check(DriverMatch.classCode(.pci, value: 0x010802, mask: 0xffffff)
            .specificity(for: DeviceDescriptor(identity: .pci(vendor: 1, device: 2, classCode: 0x010802))) == 2)
    }

    static func powerManagement() {
        var m = makeManager()
        let r = m.registry
        let bus = r.pointee.register(device("bus", .i2cController))!
        var child = device("child", .input)
        child.parent = bus
        let kid = r.pointee.register(child)!
        let b = Log("bus"), c = Log("child")
        m.add(DriverDescriptor(name: "child", match: .deviceClass(.input), hooks: hooks(c)))
        m.add(DriverDescriptor(name: "bus", match: .deviceClass(.i2cController), hooks: hooks(b)))
        m.bindAll()
        check(m.unbind(bus) == .busy)
        timeline = []
        check(m.suspendAll() == .success && r.pointee.state(kid) == .suspended)
        check(m.resumeAll() == .success)
        check(timeline == ["suspend child", "suspend bus", "resume bus", "resume child"], "\(timeline)")

        timeline = []
        b.suspendStatus = .busy
        check(m.suspendAll() == .busy)
        check(timeline == ["suspend child", "suspend bus", "resume child"])
        check(r.pointee.state(kid) == .bound)

        b.suspendStatus = .success
        c.resumeStatus = .fault
        check(m.suspendAll() == .success)
        check(m.resumeAll() == .fault)
        check(r.pointee.state(bus) == .bound && r.pointee.state(kid) == .quarantined)

        var n = makeManager()
        n.registry.pointee.register(device("x", .gpioController))
        let x = Log("x")
        n.add(DriverDescriptor(name: "x", match: .deviceClass(.gpioController), hooks: hooks(x, power: false)))
        n.bindAll()
        check(n.suspendAll() == .unsupported)
    }

    static func services() {
        var t = ServiceHookTable()
        check(!t.hasWork(in: .cooperative))
        check(t.install({ served.append(1) }, owner: 1, in: .cooperative))
        check(t.install({ served.append(2) }, owner: 2, in: ServiceContext.cooperative.union(.timerInterrupt)))
        check(t.run(.cooperative) == 2 && t.run(.timerInterrupt) == 1 && served == [1, 2, 2])
        check(t.remove(owner: 2) && !t.remove(owner: 2) && !t.hasWork(in: .timerInterrupt))
        for i in 2...8 { check(t.install({}, owner: UInt16(i), in: .cooperative)) }
        check(!t.install({}, owner: 9, in: .cooperative))
        check(t.install({}, owner: 3, in: .timerInterrupt), "replace when full")
    }

    struct FakeNIC: NetworkInterfaceDriver {
        var hardwareAddress: UInt64 = 0x5254_0012_3456
        var capabilities = NetworkCapabilities(medium: .ethernet, offloads: .transmitChecksum, maximumMTU: 9000)
        var carrier = CarrierStatus(state: .up, megabitsPerSecond: 1000)
        var mtu: UInt16 = 1500
        var incoming: [FrameReceive] = []
        mutating func setMTU(_ mtu: UInt16) -> DriverStatus { self.mtu = mtu; return .success }
        mutating func setEnabledOffloads(_ o: NetworkOffloads) -> DriverStatus { .success }
        mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> FrameReceive {
            incoming.isEmpty ? .empty : incoming.removeFirst()
        }
        mutating func transmit(_ frame: UnsafeRawBufferPointer) -> DriverStatus { .success }
    }

    static func networking() {
        var nic = FakeNIC()
        nic.incoming = [.frame(byteCount: 60), .frame(byteCount: 5), .frame(byteCount: 5000), .fault]
        var m = ManagedNetworkInterface(driver: nic)
        var buffer = [UInt8](repeating: 0, count: 2048)
        withMutableBytes(&buffer) { b in
            check(m.receive(into: b) == .frame(byteCount: 60))
            check(m.receive(into: b) == .malformed)
            check(m.receive(into: b) == .malformed)
            check(m.receive(into: b) == .fault)
            check(m.receive(into: b) == .empty)
        }
        check(m.statistics.receivedBytes == 60 && m.statistics.receiveErrors == 3)
        check(withBytes([UInt8](repeating: 0, count: 100)) { m.transmit($0) } == .success)
        check(withBytes([UInt8](repeating: 0, count: 1600)) { m.transmit($0) } == .invalidArgument)
        check(m.setMTU(9001) == .invalidArgument && m.setMTU(9000) == .success && m.mtu == 9000)
        check(m.setEnabledOffloads(.tcpSegmentation) == .unsupported)
        check(m.setEnabledOffloads(.transmitChecksum) == .success && m.enabledOffloads == .transmitChecksum)
        m.filter = FrameFilter(hook: { _, _, _, direction in direction == 1 ? 1 : 0 })
        check(withBytes([UInt8](repeating: 0, count: 100)) { m.transmit($0) } == .denied)
        check(m.statistics.transmittedFrames == 1 && m.statistics.droppedFrames == 1)
        m.setAdministrativelyUp(false)
        check(m.carrier.state == .down)
        check(withBytes([UInt8](repeating: 0, count: 100)) { m.transmit($0) } == .notReady)

        var table = NetworkInterfaceTable(storage: storage(3))
        let wifi = DeviceHandle(rawValue: 1), eth = DeviceHandle(rawValue: 2)
        check(table.attach(.init(device: wifi, hardwareAddress: 0x0200_0000_0001, medium: .wifi, carrier: .up)) == .success)
        check(table.attach(.init(device: eth, hardwareAddress: 0x0200_0000_0002, medium: .ethernet, carrier: .down)) == .success)
        check(table.attach(.init(device: eth, hardwareAddress: 0x0200_0000_0002, medium: .ethernet, carrier: .up)) == .busy)
        check(table.attach(.init(device: DeviceHandle(rawValue: 3), hardwareAddress: 0x0100_0000_0002, medium: .ethernet, carrier: .up)) == .invalidArgument)
        check(table.defaultRoute?.device == wifi)
        check(table.updateCarrier(eth, .up) == .success && table.defaultRoute?.device == eth)
        check(table.detach(eth) == .success && table.defaultRoute?.device == wifi && table.count == 1)

        func join(_ s: WirelessSecurity, _ c: String, open: Bool = false) -> DriverStatus {
            withBytes(c) { WirelessJoinPolicy.validate(security: s, credential: $0, allowOpen: open) }
        }
        check(join(.wpa2Personal, "short") == .invalidArgument)
        check(join(.wpa2Personal, "longenough") == .success)
        check(join(.wpa2Personal, String(repeating: "a", count: 64)) == .success)
        check(join(.wpa2Personal, String(repeating: "z", count: 64)) == .invalidArgument)
        check(join(.legacy, "12345") == .denied && join(.open, "") == .denied && join(.open, "", open: true) == .success)
        let ssid = withBytes("home") { WirelessSSID($0) }!
        check(ssid.withBytes { Array($0) } == Array("home".utf8))
        check(withBytes([UInt8](repeating: 1, count: 33)) { WirelessSSID($0) } == nil)
    }

    struct FakeEntropy: EntropySource {
        var state: UInt32 = 0x1234_5678
        var stuck = false
        var chunk = 7
        var kind: EntropySourceKind { .hardware }
        mutating func read(into buffer: UnsafeMutableRawBufferPointer) -> EntropyRead {
            let n = min(chunk, buffer.count)
            for i in 0..<n {
                state = state &* 1_664_525 &+ 1_013_904_223
                buffer[i] = stuck ? 0xaa : UInt8(truncatingIfNeeded: state >> 24)
            }
            return .filled(byteCount: n)
        }
    }

    final class Calls { var log: [[UInt64]] = [] }
    struct FakeConduit: FirmwareCallConduitDriver {
        let calls = Calls()
        let handler: ([UInt64]) -> FirmwareCallResult
        mutating func call(_ f: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64) -> FirmwareCallResult {
            call(f, a, b, c, 0)
        }
        mutating func call(_ f: UInt64, _ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> FirmwareCallResult {
            calls.log.append([f, a, b, c, d])
            return handler([f, a, b, c, d])
        }
    }

    static func entropy() {
        // RFC 8439 section 2.3.2.
        let key: ChaCha20.Key = (0x03020100, 0x07060504, 0x0b0a0908, 0x0f0e0d0c,
                                 0x13121110, 0x17161514, 0x1b1a1918, 0x1f1e1d1c)
        let block = ChaCha20.block(key: key, counter: 1, nonce: (0x09000000, 0x4a000000, 0))
        check(Swift.withUnsafeBytes(of: block) { Array($0) } == hexBytes(
            "10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e"
            + "d2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e"))

        var g = SecureRandomGenerator()
        var health = EntropyHealthMonitor()
        var scratch = [UInt8](repeating: 0xff, count: 64)
        check(g.nextUInt64() == nil)
        withBytes("weak") { g.stir($0) }
        check(!g.isSeeded)

        var bad = FakeEntropy(stuck: true)
        var badHealth = EntropyHealthMonitor()
        check(withMutableBytes(&scratch) { g.seed(from: &bad, health: &badHealth, scratch: $0) } == .fault)
        check(!badHealth.healthy && !g.isSeeded && scratch.allSatisfy { $0 == 0 })
        var good = FakeEntropy()
        check(withMutableBytes(&scratch) { g.seed(from: &good, health: &badHealth, scratch: $0) } == .fault, "sticky")

        var empty = FakeEntropy(chunk: 0)
        check(withMutableBytes(&scratch) { g.seed(from: &empty, health: &health, scratch: $0) } == .timedOut)

        check(withMutableBytes(&scratch) { g.seed(from: &good, health: &health, scratch: $0, byteCount: 16) } == .success)
        check(!g.isSeeded, "128 bits is not enough")
        check(withMutableBytes(&scratch) { g.seed(from: &good, health: &health, scratch: $0) } == .success)
        check(g.isSeeded && g.sourceCount == 2)
        var a = [UInt8](repeating: 0, count: 200), b = a
        check(withMutableBytes(&a) { g.fill($0) } == .success)
        check(withMutableBytes(&b) { g.fill($0) } == .success)
        check(a != b && Set(a).count > 100)
        var big = [UInt8](repeating: 0, count: SecureRandomGenerator.reseedInterval)
        check(withMutableBytes(&big) { g.fill($0) } == .success)
        check(g.needsReseed && g.nextUInt64() == nil)

        var biased = EntropyHealthMonitor()
        let pattern: [UInt8] = (0..<512).map { (i: Int) -> UInt8 in i % 4 == 0 ? 9 : UInt8(i % 200 + 10) }
        check(!withBytes(pattern) { biased.observe($0) })

        let conduit = FakeConduit { args in
            switch args[0] {
            case 0x8400_0050: return FirmwareCallResult(0x10000)
            case 0x8400_0051: return FirmwareCallResult(args[1] == 0xc400_0053 ? 0 : UInt64.max)
            case 0xc400_0053: return FirmwareCallResult(0, 0x1111, 0x2222, 0x0807_0605_0403_0201)
            default: return FirmwareCallResult(UInt64.max)
            }
        }
        var trng = SMCCCTRNG(conduit: conduit)!
        var out = [UInt8](repeating: 0, count: 26)
        check(withMutableBytes(&out) { trng.read(into: $0) } == .filled(byteCount: 26))
        check(out[0] == 1 && out[7] == 8 && out[8] == 0x22 && out[16] == 0x11 && out[25] == 2)
        check(conduit.calls.log[2][1] == 192 && conduit.calls.log[3][1] == 16)
        check(SMCCCTRNG(conduit: FakeConduit { _ in FirmwareCallResult(0xffff_ffff) }) == nil)
    }

    final class TPMLog { var commands: [[UInt8]] = [] }
    struct FakeTPM: TPMTransport {
        let log = TPMLog()
        var reply: ([UInt8]) -> [UInt8]
        var interface: TPMInterface { .commandResponseBuffer }
        mutating func transact(command: UnsafeRawBufferPointer, response: UnsafeMutableRawBufferPointer) -> Int? {
            let c = Array(command)
            log.commands.append(c)
            let r = reply(c)
            for (i, v) in r.enumerated() { response[i] = v }
            return r.count
        }
    }

    static func tpmReply(tag: UInt8 = 1, code: UInt32 = 0, _ body: [UInt8] = []) -> [UInt8] {
        let n = 10 + body.count
        return [0x80, tag, 0, 0, UInt8(n >> 8), UInt8(n & 0xff),
                UInt8(code >> 24), UInt8((code >> 16) & 0xff), UInt8((code >> 8) & 0xff), UInt8(code & 0xff)] + body
    }

    static func tpm() {
        let scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: 512, alignment: 8)
        var out = [UInt8](repeating: 0, count: 32)
        let digest = [UInt8](repeating: 0x5a, count: 32)

        let rng = FakeTPM { _ in tpmReply([0, 4, 1, 2, 3, 4]) }
        var client = TPM2Client(transport: rng, scratch: scratch)!
        check(withMutableBytes(&out) { client.getRandom(into: $0) } == .success(byteCount: 4))
        check(rng.log.commands[0] == hexBytes("8001 0000000c 0000017b 0020"))
        check(Array(out[0..<4]) == [1, 2, 3, 4])

        let pcr = FakeTPM { _ in
            tpmReply(hexBytes("00000001 00000001 000b 03 000400 00000001 0020") + digest)
        }
        client = TPM2Client(transport: pcr, scratch: scratch)!
        check(withMutableBytes(&out) { client.readPCR(10, into: $0) } == .success(byteCount: 32) && out == digest)
        check(pcr.log.commands[0] == hexBytes("8001 00000014 0000017e 00000001 000b 03 000400"))
        check(withMutableBytes(&out) { client.readPCR(11, into: $0) } == .malformedResponse)
        check(withMutableBytes(&out) { client.readPCR(24, into: $0) } == .invalidArgument)

        let ext = FakeTPM { _ in tpmReply(tag: 2, hexBytes("00000000 0000 01 0000")) }
        client = TPM2Client(transport: ext, scratch: scratch)!
        check(withBytes(digest) { client.extendPCR(8, sha256: $0) } == .success(byteCount: 0))
        check(ext.log.commands[0] == hexBytes("8002 00000041 00000182 00000008 00000009 40000009 0000 00 0000 00000001 000b") + digest)

        client = TPM2Client(transport: FakeTPM { _ in tpmReply(code: 0x101) }, scratch: scratch)!
        check(withMutableBytes(&out) { client.getRandom(into: $0) } == .rejected(code: 0x101))
        client = TPM2Client(transport: FakeTPM { _ in tpmReply([0, 40] + [UInt8](repeating: 0, count: 40)) }, scratch: scratch)!
        check(withMutableBytes(&out) { client.getRandom(into: $0) } == .malformedResponse)
    }

    final class MMUState { var live = 0; var attached = false; var failInvalidate = false; var failAttach = false }
    struct FakeIOMMU: IOMMUDriver {
        let s = MMUState()
        var kind: IOMMUKind { .armSMMUv3 }
        var pageSize: UInt64 { 4096 }
        mutating func createDomain() -> UInt32? { s.live += 1; return 7 }
        mutating func destroyDomain(_ d: UInt32) -> DriverStatus { s.live -= 1; return .success }
        mutating func attach(stream: UInt32, to d: UInt32) -> DriverStatus {
            if s.failAttach { return .busy }
            s.attached = true; return .success
        }
        mutating func detach(stream: UInt32) -> DriverStatus { s.attached = false; return .success }
        mutating func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus { .success }
        mutating func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus { .success }
        mutating func invalidate(domain: UInt32) -> DriverStatus { s.failInvalidate ? .timedOut : .success }
    }

    static func isolation() {
        let mmu = FakeIOMMU()
        var d = DMAIsolationDomain(driver: mmu, stream: 1, byteBudget: 0x4000, storage: storage(4))!
        check(d.map(deviceAddress: 0x10000, physicalAddress: 0x8000_0000, length: 0x2000, access: .readWrite) == .success)
        check(d.map(deviceAddress: 0x11000, physicalAddress: 0x8000_0000, length: 0x1000, access: .read) == .busy)
        check(d.map(deviceAddress: 0x20001, physicalAddress: 0x8000_0000, length: 0x1000, access: .read) == .invalidArgument)
        check(d.map(deviceAddress: 0x20000, physicalAddress: 0x8000_0000, length: 0x3000, access: .read) == .exhausted)
        check(d.map(deviceAddress: 0x20000, physicalAddress: 0x8000_0000, length: 0x1000, access: IOMMUAccess(bits: 4)) == .invalidArgument)
        check(d.unmap(deviceAddress: 0x10000) == .success && d.mappedBytes == 0)
        check(d.close() == .success && mmu.s.live == 0 && !mmu.s.attached)
        check(d.map(deviceAddress: 0x10000, physicalAddress: 0, length: 0x1000, access: .read) == .denied)

        var e = DMAIsolationDomain(driver: mmu, stream: 1, byteBudget: 0x4000, storage: storage(4))!
        check(e.map(deviceAddress: 0x10000, physicalAddress: 0x8000_0000, length: 0x1000, access: .read) == .success)
        mmu.s.failInvalidate = true
        check(e.unmap(deviceAddress: 0x10000) == .fault && e.poisoned && e.mappedBytes == 0x1000)
        check(e.close() == .denied && mmu.s.live == 1)

        let refusing = FakeIOMMU()
        refusing.s.failAttach = true
        check(DMAIsolationDomain(driver: refusing, stream: 1, byteBudget: 4096, storage: storage(1)) == nil)
        check(refusing.s.live == 0)

        let direct = DMARequirements(translation: .identity)
        check(DMAAdmissionPolicy.isolateExternal.admits(direct, external: false))
        check(!DMAAdmissionPolicy.isolateExternal.admits(direct, external: true))
        check(!DMAAdmissionPolicy.requireIsolation.admits(direct, external: false))
        check(DMAAdmissionPolicy.requireIsolation.admits(DMARequirements(translation: .iommu), external: true))
    }

    static func secureWorld() {
        var interrupted = false
        let conduit = FakeConduit { a in
            switch a[0] {
            case 0x4200_0601: return FirmwareCallResult(0, a[2] == 0x0200_0205 ? 1 : 0)
            case 0x4200_0205:
                if !interrupted { interrupted = true; return FirmwareCallResult(1) }
                return FirmwareCallResult(0)
            case 1: return FirmwareCallResult(0)
            case 0x4200_0206: return FirmwareCallResult(0, 0xffc0_0002)
            default: return FirmwareCallResult(0)
            }
        }
        var scm = QualcommSCM(conduit: conduit)
        check(scm.isServiceAvailable(0x0205) && !scm.isServiceAvailable(0x0201))
        check(scm.authenticateAndStart(peripheral: 1, image: MMIORange(base: 0x9000_0000, length: 0x10_0000)) == .success)
        check(conduit.calls.log[2] == [0x4200_0202, 3, 1, 0x9000_0000, 0x10_0000])
        check(conduit.calls.log[4][0] == 1)
        check(scm.stop(peripheral: 1) == .denied)

        let f = ProcessorSecurityFeatures(isar0: 1 << 60 | 2 << 4 | 2 << 12, isar1: 1 << 4, isar2: 0, pfr0: 0, pfr1: 1, mmfr1: 1 << 20)
        check(f.contains(.randomNumber) && f.contains(.aes) && f.contains(.pointerAuthentication))
        check(f.contains(.branchTargetIdentification) && !f.contains(.memoryTagging))
        check(!BootTrustReport().isVerifiedBoot)
        check(!BootTrustReport(secureBoot: .enabled).isVerifiedBoot)
        check(BootTrustReport(secureBoot: .enabled, setupMode: .disabled).isVerifiedBoot)
    }

    struct FakeHash: CryptoEngine {
        func supports(_ a: CryptoAlgorithm) -> Bool { a == .sha256 }
        mutating func digest(_ a: CryptoAlgorithm, key: CryptoKey, input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer) -> DriverStatus {
            for i in 0..<32 { output[i] = input[i % input.count] }
            return .success
        }
        mutating func cipher(_ a: CryptoAlgorithm, encrypt: Bool, key: CryptoKey, nonce: UnsafeRawBufferPointer, associatedData: UnsafeRawBufferPointer, input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer, tag: UnsafeMutableRawBufferPointer) -> DriverStatus { .unsupported }
    }
    struct FakeProvider: FirmwareProvider {
        var image: [UInt8]?
        mutating func load(_ name: HardwareName, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
            guard let image else { return nil }
            for (i, v) in image.enumerated() { buffer[i] = v }
            return image.count
        }
    }

    static func firmwareLoading() {
        let name = HardwareName(literal: "qcom/fw.mbn")
        var v = withBytes([UInt8](repeating: 7, count: 32)) { PinnedDigestVerifier(name: name, sha256: $0, engine: FakeHash()) }!
        var buffer = [UInt8](repeating: 0, count: 16)
        var good = FakeProvider(image: [7, 7, 7])
        check(withMutableBytes(&buffer) { VerifiedFirmwareLoader.load(name, from: &good, verifier: &v, into: $0) } == (.success, 3))
        var bad = FakeProvider(image: [8, 8])
        check(withMutableBytes(&buffer) { VerifiedFirmwareLoader.load(name, from: &bad, verifier: &v, into: $0) }.status == .denied)
        check(buffer.allSatisfy { $0 == 0 })
        var none = FakeProvider(image: nil)
        check(withMutableBytes(&buffer) { VerifiedFirmwareLoader.load(name, from: &none, verifier: &v, into: $0) }.status == .notReady)
        for path in ["../x", "/etc/x", "a/../b", "a//b", "a/", "c:x", "a\\b"] {
            check(!VerifiedFirmwareLoader.isSafeName(withBytes(path) { HardwareName($0) }!), path)
        }
    }

    struct Steps: ResourceStepExecutor {
        var log: [String] = []
        var failAt: ResourceStep?
        mutating func apply(_ s: ResourceStep) -> DriverStatus {
            if s == failAt { return .timedOut }
            log.append("+\(s)"); return .success
        }
        mutating func revert(_ s: ResourceStep) -> DriverStatus { log.append("-\(s)"); return .success }
    }

    struct FakeI2C: I2CController {
        var registers: [UInt8: UInt8] = [:]
        mutating func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
            guard address == 0x50 else { return .notReady }
            if write.count == 2 { registers[write[0]] = write[1] }
            if read.count == 1 { read[0] = registers[write[0]] ?? 0 }
            return .success
        }
    }

    static func socServices() {
        let counter = SharedResourceCounter(storage: storage(2))
        var on = 0, off = 0
        check(counter.acquire(0) { .fault } == .fault && counter.users(0) == 0)
        for _ in 0..<2 { check(counter.acquire(0) { on += 1; return .success } == .success) }
        for _ in 0..<2 { check(counter.release(0) { off += 1; return .success } == .success) }
        check(on == 1 && off == 1 && counter.release(0) { .success } == .invalidArgument)

        let steps: [ResourceStep] = [.regulator(1), .powerDomain(2), .clock(3)]
        var exec = Steps(failAt: .clock(3))
        check(steps.withUnsafeBufferPointer { ResourceSequence.bringUp($0, using: &exec) } == .timedOut)
        check(exec.log == ["+regulator(1)", "+powerDomain(2)", "-powerDomain(2)", "-regulator(1)"])

        var i2c = FakeI2C()
        check(i2c.writeRegister(address: 0x50, register: 3, value: 9) == .success)
        check(i2c.readRegister(address: 0x50, register: 3) == 9 && i2c.readRegister(address: 1, register: 3) == nil)

        var t = ThermalGovernor(activeMilliC: 50_000, passiveMilliC: 90_000, criticalMilliC: 105_000, hysteresisMilliC: 5_000, levels: 4)!
        check(t.update(40_000) == .cool(level: 0))
        check(t.update(70_000) == .cool(level: 3))
        check(t.update(67_000) == .cool(level: 3), "hysteresis")
        check(t.update(60_000) == .cool(level: 2))
        check(t.update(95_000) == .throttle(level: 4))
        check(t.update(105_000) == .shutdown)
        check(t.update(nil) == .throttle(level: 4) && t.update(nil) == .throttle(level: 4) && t.update(nil) == .shutdown)
        check(ThermalGovernor(activeMilliC: 9, passiveMilliC: 5, criticalMilliC: 10, hysteresisMilliC: 0, levels: 1) == nil)

        let conduit = FakeConduit { _ in FirmwareCallResult(0) }
        var psci = PSCIPowerController(conduit: conduit)
        check(psci.restart() == .fault && conduit.calls.log[0][0] == 0x8400_0009)
    }

    static func catalog() {
        check(HardwareCatalog.invalidRowCount() == 0)
        func dt(_ s: String) -> HardwareClassification { withBytes(s) { HardwareCatalog.classifyCompatible($0) } }
        func acpi(_ s: String) -> HardwareClassification { withBytes(s) { HardwareCatalog.classifyACPI($0) } }
        check(dt("qcom,glymur-gcc") == .init(.clockController, .qualcomm))
        check(dt("qcom,x1e80100-gcc").deviceClass == .clockController)
        let dsp = dt("qcom,glymur-adsp-pas")
        check(dsp.deviceClass == .remoteProcessor && dsp.requirements.contains(.secureAuthentication))
        check(dt("qcom,scm").deviceClass == .secureWorld)
        check(dt("qcom,glymur-pcie") == dt("qcom,pcie-x1e80100"))
        check(dt("qcom,glymur-qmp-usb3-dp-phy").deviceClass == .phy && dt("ovti,ov08x40").deviceClass == .camera)
        check(acpi("OVTI02C1").deviceClass == .camera && dt("qcom,glymur-lpasscc").deviceClass == .clockController)
        check(dt("nvidia,tegra234-se-aes") == .init(.cryptoEngine, .nvidia))
        check(dt("qcom,mystery") == .init(.unknown, .qualcomm))
        check(acpi("MSFT0101").deviceClass == .trustedPlatformModule)
        check(acpi("AMDI0010") == .init(.i2cController, .amd))
        check(acpi("INTC1083") == .init(.pinController, .intel))
        check(acpi("NVDA0108") == .init(.gpioController, .nvidia))
        check(acpi("QCOM0FFF") == .init(.unknown, .qualcomm))

        func pci(_ v: UInt16, _ d: UInt16, _ c: UInt32) -> HardwareClassification {
            HardwareCatalog.classify(.pci(vendor: v, device: d, classCode: c))
        }
        check(pci(0x144d, 0xa80a, 0x010802).deviceClass == .storage)
        check(pci(0x17cb, 0x1107, 0x028000) == .init(.wireless, .qualcomm, .firmware))
        check(pci(0x8086, 0x643e, 0x120000).deviceClass == .neuralAccelerator)
        check(pci(0x1022, 0x17f0, 0x118000).deviceClass == .neuralAccelerator)
        check(pci(0x1022, 0x15c7, 0x108000).deviceClass == .securityProcessor)
        check(pci(0x8086, 0xa870, 0x078000).deviceClass == .securityProcessor)
        check(pci(0x10de, 0x2684, 0x030000) == .init(.gpu, .nvidia, .firmware))
        check(pci(0x8086, 0x1234, 0x0c0340).deviceClass == .usb4Router)
        check(pci(0x1af4, 0x1044, 0x00ff00).deviceClass == .entropySource)
        check(HardwareCatalog.classify(.named(.acpi, "PNP0C0A")).deviceClass == .powerSupply)
        check(HardwareCatalog.classifyUSB(vendor: 0x8087, classCode: 0xe00101) == .init(.bluetooth, .intel, .firmware))
        var exact = 0
        HardwareCatalog.forEachExactCompatible { _, _ in exact += 1 }
        check(exact > 50)
    }

    static func profiles() {
        func fam(_ s: String) -> SoCFamily { withBytes(s) { SoCProfile.family(compatible: $0) } }
        func cpu(_ s: String) -> SoCFamily { withBytes(s) { SoCProfile.family(processorName: $0) } }
        check(fam("qcom,glymur") == .snapdragonX2Glymur && fam("qcom,x1e80100") == .snapdragonX1)
        check(cpu("Snapdragon(R) X2 Elite Extreme - X2E96100 - Qualcomm Oryon(TM) CPU") == .snapdragonX2Glymur)
        check(cpu("Snapdragon X2 Elite X2E-88-100") == .snapdragonX2Glymur)
        check(cpu("Snapdragon X2 Elite X2E80100") == .snapdragonX2Mahua)
        check(cpu("Snapdragon X2 Plus X2P42100") == .snapdragonX2Kalambo)
        check(cpu("Snapdragon(R) X Elite - X1E78100") == .snapdragonX1)
        check(cpu("Snapdragon X - X1-26-100") == .snapdragonX1)
        check(cpu("Snapdragon X2") == .qualcommGeneric)
        check(cpu("Intel(R) Core(TM) Ultra 7") == .intelGeneric && cpu("AMD Ryzen AI 9") == .amdGeneric)
        check(SoCProfile(family: .intelGeneric).architecture == .x86_64)
        check(SoCProfile(family: .snapdragonX2Glymur).hasProtectedCarveouts)

        let id = ProcessorIdentity(midr: 0x512f_0011)
        check(id.vendor == .qualcomm && id.part == 1 && id.variant == 2 && id.revision == 1)

        let board = withBytes("LENOVO") { m in withBytes("83QR") { p in withBytes("Yoga Slim 7 14Q8Y11") { v in
            KnownBoard(manufacturer: m, product: p, version: v, family: v)
        } } }
        check(board == .lenovoYogaSlim7xGen11)
        check(board.deviceTreeCompatible(for: .snapdragonX2Glymur) != nil)
        check(board.deviceTreeCompatible(for: .snapdragonX2Kalambo) == nil)
    }
}
