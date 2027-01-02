import SwiftOSDriverCore

/// A secure world with one loaded TPM application.
final class FakeSecureWorld: SecureCallConduit {
    let memory = dma(3 * 4096, at: 0x9000_0000)
    let window = dma(0x3000, at: 0x81d1_0000)
    var backend: UInt64 = 0x6654_504d
    var loaded = true
    var reported: UInt64 = 0x81d1_0000
    var versionStatus: UInt32 = 0
    var outcome: UInt64 = 0
    var stall = false
    var fault = false
    var replyLength: Int?
    var calls: [SecureCallFrame] = []
    var commands: [UInt32] = []
    var bridgeResult: (Int32, UInt64) = (0, 0)

    init(overlap: Bool = false) {
        let w = window.cpu
        Bytes.w32(0x1000, w, 0x18); Bytes.w64(window.physical + 0x80, w, 0x1c)
        Bytes.w32(0x1000, w, 0x24); Bytes.w64(window.physical + (overlap ? 0x80 : 0x1080), w, 0x28)
    }

    func at(_ a: UInt64, _ n: UInt64) -> UnsafeMutableRawBufferPointer {
        check(a >= memory.physical && a + n <= memory.physical + memory.length)
        return Bytes.part(memory.cpu, Int(a - memory.physical), Int(n))
    }

    func flush(_ m: UnsafeMutableRawBufferPointer) {}
    func pause(milliseconds: UInt32) {}

    func call(_ f: inout SecureCallFrame) {
        calls.append(f)
        let r = f
        f = SecureCallFrame()
        switch r.x0 {
        case 0xc200_2001: f.x1 = 0xdead_0000_0000 | backend
        case 0x4200_0603: check(r.x1 == 1 && r.x2 == 10); f.x1 = 0x140_2000
        case 0x4200_0c1e:
            f.x0 = UInt64(bitPattern: Int64(bridgeResult.0)); f.x1 = bridgeResult.1; f.x2 = 77
        case 0x7200_0103:
            check(r.x1 == 0x22 && string(Bytes.frozen(at(r.x2, r.x3))) == "qcom.tz.tpm")
            if loaded { f.x2 = 0xee01; f.x3 = 9 } else { f.x1 = 0xffff_ffff }
        case 0x7000_0001:
            check(r.x1 == 0x885 && r.x2 == 9)
            let x = Bytes.frozen(at(r.x5, 16))
            let q = Bytes.frozen(at(r.x3, r.x4)), o = at(Bytes.r64(x, 0), Bytes.r64(x, 8))
            let code = Bytes.r32(q, 0)
            commands.append(code)
            switch code {
            case 0x1000: check(q.count == 4 && o.count == 12); Bytes.w32(versionStatus, o, 0); Bytes.w32(0x10000, o, 8)
            case 0x4012: Bytes.w64(reported, o, 4)
            case 0x4014: check(q.count == 0x408 && o.count == 0x404)
            case 0x4008:
                check(q.count == 0x408 && o.count == 0x404 && Bytes.r32(q, 4) == 0x400)
                if outcome != 0 { f.x1 = outcome; return }
                execute()
            default: check(false, "unknown command")
            }
        default: f.x0 = UInt64.max
        }
    }

    func execute() {
        let w = Bytes.frozen(window.cpu)
        check(Bytes.r32(w, 0x0c) == 1 && Bytes.r32(w, 0x04) == 0)
        if stall { return }
        let c = array(Bytes.part(w, Int(Bytes.r64(w, 0x1c) - window.physical), 64))
        var body: [UInt8] = []
        switch getBE(c, 6) {
        case 0x17b: let n = getBE(c, 10, 2); body = be16(n) + [UInt8](repeating: 0x5a, count: n)
        case 0x17a: body = [0] + be32(6) + be32(1) + be32(getBE(c, 14)) + be32(0x5143_4f4d)
        default: check(false)
        }
        let out = be16(0x8001) + be32(replyLength ?? 10 + body.count) + be32(0) + body
        Bytes.part(window.cpu, Int(Bytes.r64(w, 0x28) - window.physical), out.count).copyBytes(from: out)
        Bytes.w32(0, window.cpu, 0x0c)
        if fault { Bytes.w32(1, window.cpu, 0x04) }
    }

    func transport() -> QSEECOMTPMTransport<FakeSecureWorld> {
        QSEECOMTPMTransport(client: QSEECOMClient(monitor: QualcommSecureMonitor(conduit: self), memory: memory)!)
    }
}

@main
struct SecureAppTests {
    static func main() {
        queries()
        locate()
        layout()
        exchange(overlap: false)
        exchange(overlap: true)
        failures()
        print("secure app tests: \(checksRun) checks passed")
    }

    static func queries() {
        let w = FakeSecureWorld()
        var m = QualcommSecureMonitor(conduit: w)
        check(m.tpmBackend() == .firmware && m.qseecomVersion() == 0x140_2000)
        w.backend = 0x7354_504d
        check(m.tpmBackend() == .secureProcessor)
        w.backend = 1
        check(m.tpmBackend() == nil && m.tpmBackendCode() == 1)

        let r = MMIORange(base: 0x81d1_0000, length: 0x3000)
        check(m.shareFirmwareWindow(r) == 77)
        let c = w.calls.last!
        check(c.x1 == 4 && c.x2 == 0x81d1_0000 && c.x3 == 0x81d1_0006 && c.x4 == 0x301a && c.x5 == 0)
        w.bridgeResult = (0, 4); check(m.shareFirmwareWindow(r) == 0)
        w.bridgeResult = (-4, 0); check(m.shareFirmwareWindow(r) == 0)
        w.bridgeResult = (0, 9); check(m.shareFirmwareWindow(r) == nil)
        check(m.shareFirmwareWindow(MMIORange(base: 0x100, length: 0x1000)) == nil)

        check(QSEECOMClient(monitor: m, memory: dma(8192)) == nil)
        check(QSEECOMClient(monitor: m, memory: dma(3 * 4096, at: 0x8010)) == nil)
        var client = QSEECOMClient(monitor: m, memory: w.memory)!
        check(client.find("") == nil)
        check(client.send(9, 0x1000, requestBytes: 5000) == nil && client.send(9, 0x1000, replyBytes: 0) == nil)
    }

    static func locate() {
        var w = FakeSecureWorld()
        w.backend = 0x6454_504d
        var t = w.transport()
        check(t.locate() == .unsupported && w.calls.count == 1)
        w = FakeSecureWorld(); w.loaded = false; t = w.transport()
        check(t.locate() == .unsupported && t.client.lastResult == 0xffff_ffff)
        w = FakeSecureWorld(); w.versionStatus = 3; t = w.transport()
        check(t.locate() == .fault)
        for bad: UInt64 in [0, 0x81d1_0040, 0xffff_ffff_ffff_f000] {
            w = FakeSecureWorld(); w.reported = bad; t = w.transport()
            check(t.locate() == .fault && t.app == nil)
            check(t.attach(w.window.cpu) == .invalidArgument)
        }
        w = FakeSecureWorld(); t = w.transport()
        check(t.locate() == .success && t.app == 9 && t.version == 0x10000)
        check(t.window == MMIORange(base: 0x81d1_0000, length: 0x3000))
        check(t.attach(bytes(0x1000)) == .invalidArgument)
        check(t.attach(w.window.cpu) == .success && t.isAttached && !w.commands.contains(0x4014))
        check(t.attach(w.window.cpu, announce: true) == .success && w.commands.last == 0x4014)
    }

    static func layout() {
        let base: UInt64 = 0x81d1_0000
        let cases: [(UInt64, UInt32)] = [(base - 0x1000, 0x100), (base + 0x10, 0x100), (base + 0x3000, 0x100),
                                         (base + 0x2800, 0x1000), (base + 0x80, 4), (base + 0x80, 0xffff_ffff),
                                         (UInt64.max, 0x100)]
        for field in [0x18, 0x24] {
            for (a, n) in cases {
                let w = FakeSecureWorld()
                var t = w.transport()
                check(t.locate() == .success)
                Bytes.w32(n, w.window.cpu, field); Bytes.w64(a, w.window.cpu, field + 4)
                check(t.attach(w.window.cpu) == .fault && !t.isAttached)
            }
        }
    }

    static let random = keep(hexBytes("8001 0000000c 0000017b 0008"))

    static func exchange(overlap: Bool) {
        let w = FakeSecureWorld(overlap: overlap)
        var t = w.transport()
        let out = bytes(256)
        check(t.transact(command: random, response: out) == nil)
        check(t.locate() == .success && t.attach(w.window.cpu) == .success)
        var tpm = TPM2Client(transport: GuardedTPMTransport(t), scratch: bytes(1024))!
        check(tpm.property(.manufacturer) == 0x5143_4f4d)
        check(tpm.getRandom(into: Bytes.part(out, 0, 16)) == .success(byteCount: 16) && out[15] == 0x5a)
        let before = w.commands.count
        check(tpm.startup() == .transportFailure && w.commands.count == before)
        check(t.transact(command: random, response: out) == 20)
        // Nothing of the reply stays behind in shared memory.
        check(array(w.window.cpu)[0x80...].allSatisfy { $0 == 0 })
        t.detach()
        check(t.transact(command: random, response: out) == nil)
    }

    static func failures() {
        let w = FakeSecureWorld()
        var t = w.transport()
        let out = bytes(256)
        check(t.locate() == .success && t.attach(w.window.cpu) == .success)
        let before = w.commands.count
        check(t.transact(command: keep(hexBytes("0010 0000000c 0000017b 0008")), response: out) == nil)
        check(t.transact(command: keep(hexBytes("8001 0000000d 0000017b 0008")), response: out) == nil)
        check(t.transact(command: keep(hexBytes("8001 0000")), response: out) == nil)
        check(w.commands.count == before)
        w.outcome = 1
        check(t.transact(command: random, response: out) == nil && t.lastStatus == .notReady)
        w.outcome = 0xffff_ffff
        check(t.transact(command: random, response: out) == nil && t.lastStatus == .fault)
        w.outcome = 0
        w.stall = true
        check(t.transact(command: random, response: out) == nil)
        w.stall = false
        w.fault = true
        check(t.transact(command: random, response: out) == nil && t.lastControl == 1)
        w.fault = false
        for n in [0, 9, 0x1001, 300] {
            w.replyLength = n
            check(t.transact(command: random, response: out) == nil)
        }
        w.replyLength = nil
        check(t.transact(command: random, response: out) == 20 && t.lastStatus == .success)
    }
}
