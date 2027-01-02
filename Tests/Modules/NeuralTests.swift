import Foundation
import SwiftOSDriverCore

// MARK: - Helpers

func list<T>(_ a: [T]) -> UnsafeBufferPointer<T> {
    let b = UnsafeMutableBufferPointer<T>.allocate(capacity: max(a.count, 1))
    _ = b.initialize(from: a)
    return UnsafeBufferPointer(start: b.baseAddress, count: a.count)
}
func box<T>(_ v: T) -> UnsafeMutablePointer<T> { let p = UnsafeMutablePointer<T>.allocate(capacity: 1); p.initialize(to: v); return p }
func w32(_ v: Int) -> [UInt8] { le(UInt64(truncatingIfNeeded: v), 4) }
func words(_ v: Int...) -> [UInt8] { v.flatMap(w32) }
func i8s(_ v: [Int]) -> [UInt8] { v.map { UInt8(truncatingIfNeeded: $0) } }
func i32s(_ v: [Int]) -> [UInt8] { v.flatMap(w32) }
func ints(_ a: [UInt8], _ e: TensorElement) -> [Int] {
    e == .int8 ? a.map { Int(Int8(bitPattern: $0)) }
        : stride(from: 0, to: a.count, by: 4).map { Int(Int32(truncatingIfNeeded: getLE(a, $0))) }
}
func cstr(_ s: String) -> [UInt8] { Array(s.utf8) + [0] }
func text(_ a: [UInt8]) -> String { String(decoding: a.prefix { $0 != 0 }, as: UTF8.self) }
func remote(_ c: Int32) -> Int32 { FastRPCError.remote(c) }
func shape(_ e: TensorElement, _ d: [UInt32]) -> TensorShape { TensorShape(e, list(d))! }
func arg(_ a: [UInt8]) -> RemoteCallArgument {
    let b = bytes(a.count); b.copyBytes(from: a)
    return RemoteCallArgument(DMABuffer(cpu: b, physical: 0), writable: false)
}
func outArg(_ n: Int) -> RemoteCallArgument { RemoteCallArgument(DMABuffer(cpu: bytes(n), physical: 0), writable: true) }

nonisolated(unsafe) var seed: UInt64 = 0x9e37_79b9
func rnd(_ n: Int) -> Int {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return Int(seed >> 33) % n
}

func graph(_ tensors: Int, _ ops: Int, _ body: (inout NeuralGraphBuilder) -> Void) -> [UInt8]? {
    let b = bytes(1 << 18)
    defer { b.deallocate() }
    var g = NeuralGraphBuilder(into: b, tensors: tensors, operations: ops)!
    body(&g)
    return g.finish().map { Array(b[0..<$0]) }
}
func seal(_ g: inout [UInt8]) { putLE(&g, 24, Int(Array(g[32...]).withUnsafeBytes { Bytes.crc32($0) })) }

/// Two-layer classifier using every operation.
func classifier() -> [UInt8] {
    graph(14, 9) { g in
        let x = g.tensor(.input, .int8, 3, 6)
        let p = g.tensor(.output, .int8, 3, 4), best = g.tensor(.output, .int32, 3)
        let raw = g.tensor(.output, .int32, 3, 4), q = g.tensor(.output, .int32, 3, 4)
        let w1 = g.tensor(.constant, .int8, 8, 6, data: keep(i8s((0..<48).map { $0 * 37 % 61 - 30 })))
        let b1 = g.tensor(.constant, .int32, 8, data: keep(i32s((0..<8).map { $0 * 50 - 200 })))
        let h = g.tensor(.scratch, .int32, 3, 8), hq = g.tensor(.scratch, .int8, 3, 8), hr = g.tensor(.scratch, .int8, 3, 8)
        let w2 = g.tensor(.constant, .int8, 8, 4, data: keep(i8s((0..<32).map { $0 * 29 % 41 - 20 })))
        let b2 = g.tensor(.constant, .int32, 4, data: keep(i32s([10, -20, 30, 0])))
        let z = g.tensor(.scratch, .int32, 3, 4), zq = g.tensor(.scratch, .int8, 3, 4)
        g.matmul(h, x, w1, bias: b1, transposed: true)
        g.requantize(hq, h, multiplier: 1 << 20, shift: 24, zeroPoint: -3)
        g.relu(hr, hq, limit: 100)
        g.matmul(z, hr, w2)
        g.add(raw, z, b2)
        g.requantize(zq, raw, multiplier: 3, shift: 6)
        g.softmax(p, zq, scale: 9000)
        g.argmax(best, p)
        g.copy(q, raw)
    }!
}
let sample = i8s((0..<18).map { $0 * 53 % 200 - 100 })

// MARK: - Host build of the DSP module

typealias Invoke = @convention(c) (UInt64, UInt32, UnsafeMutableRawPointer?) -> Int32
typealias Control = @convention(c) (Int32, Int32) -> Int32

func findTools() -> String {
    let fm = FileManager.default
    var roots = [ProcessInfo.processInfo.environment["SWIFTOS_HEXAGON_DIR"] ?? ""]
    for start in [fm.currentDirectoryPath, #filePath, CommandLine.arguments[0]] {
        var u = URL(fileURLWithPath: start).standardizedFileURL
        while u.path != "/" { roots.append(u.appendingPathComponent("tools/hexagon").path); u.deleteLastPathComponent() }
    }
    guard let r = roots.first(where: { !$0.isEmpty && fm.fileExists(atPath: $0 + "/build.sh") }) else {
        fatalError("tools/hexagon not found; set SWIFTOS_HEXAGON_DIR")
    }
    return r
}

func run(_ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
    return p.terminationStatus == 0
}

final class Module {
    let dir = findTools()
    let tmp = NSTemporaryDirectory() + "neural-tests-\(getpid())"
    let invoke: Invoke
    let control: Control
    var image: [UInt8]
    init() {
        try! FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        let lib = tmp + "/host.so"
        check(run([dir + "/build.sh", "--host", lib]), "host build of the module")
        image = Array(try! Data(contentsOf: URL(fileURLWithPath: lib)))
        let h = dlopen(lib, RTLD_NOW)!
        invoke = unsafeBitCast(dlsym(h, "swiftos_neural_skel_handle_invoke")!, to: Invoke.self)
        control = unsafeBitCast(dlsym(h, "host_power_control")!, to: Control.self)
    }
    func call(_ h: UInt64, _ sc: UInt32, _ a: [UnsafeMutableRawBufferPointer]) -> Int32 {
        var t = a.flatMap { (b: UnsafeMutableRawBufferPointer) -> [UInt64] in [UInt64(UInt(bitPattern: b.count > 0 ? b.baseAddress : nil)), UInt64(b.count)] } + [0, 0]
        return t.withUnsafeMutableBytes { invoke(h, sc, $0.baseAddress) }
    }
    func open() -> UInt64? {
        var uri = cstr("x"), n: UInt32 = 2
        var t = [UInt64](repeating: 0, count: 6)
        let r = withUnsafeMutableBytes(of: &n) { nb in
            uri.withUnsafeMutableBytes { ub -> Int32 in
                t[0] = UInt64(UInt(bitPattern: nb.baseAddress)); t[1] = 4
                t[2] = UInt64(UInt(bitPattern: ub.baseAddress)); t[3] = 2
                return t.withUnsafeMutableBytes { invoke(0, 0x0002_0001, $0.baseAddress) }
            }
        }
        return r == 0 ? t[4] : nil
    }
    func close(_ h: UInt64) -> Int32 {
        var t: [UInt64] = [h, 0]
        return t.withUnsafeMutableBytes { invoke(0, 0x0100_0010, $0.baseAddress) }
    }
    @discardableResult func power(_ op: Int32, _ v: Int32 = 0) -> Int { Int(control(op, v)) }
}

let module = Module()

func mut(_ a: [UInt8]) -> UnsafeMutableRawBufferPointer { let b = bytes(a.count); b.copyBytes(from: a); return b }

func moduleCheck(_ h: UInt64, _ g: [UInt8]) -> (Int, Int) {
    let i = mut(g), o = bytes(8)
    defer { i.deallocate(); o.deallocate() }
    check(module.call(h, 0x0301_0100, [i, o]) == 0)
    let r = array(o)
    return (getLE(r, 0), getLE(r, 4))
}

/// Runs a graph through both executors and returns the shared outputs.
func both(_ g: [UInt8], _ inputs: [[UInt8]], line: UInt = #line) -> [[UInt8]] {
    let gb = keep(g), gr = NeuralGraph(gb)!
    let a = bytes(gr.arenaBytes)
    for (i, d) in inputs.enumerated() { Bytes.part(a, gr.tensor(i).offset, d.count).copyBytes(from: d) }
    let m = mut(array(a))
    check(NeuralExecutor.run(gr, arena: a) == .success, line: line)
    let h = module.open()!
    let r = module.call(h, 0x0402_0200, [mut(g), Bytes.part(m, 0, gr.inputBytes), Bytes.part(m, gr.inputEnd, gr.outputBytes),
                                         Bytes.part(m, gr.outputEnd, gr.scratchBytes)])
    check(r == 0 && module.close(h) == 0, line: line)
    check(array(a) == array(m), "module and reference disagree", line: line)
    return (0..<gr.outputs).map { let t = gr.io(output: true, $0)!; return array(Bytes.part(a, t.offset, t.bytes)) }
}

/// Wire invariants the simulated DSP enforces on every message.
func expect(_ ok: Bool, _ message: String = "", line: UInt = #line) {
    if !ok { fatalError("DSP protocol violation at line \(line): \(message)") }
}

// MARK: - Simulated DSP

struct Call {
    var client: Int, thread: Int, ctx: UInt64, handle: Int, sc: Int
    var packet: UInt64, size: Int
    var args: [UnsafeMutableRawBufferPointer]
    var addresses: [UInt64]
    var method: Int { sc >> 24 & 31 }
    var key: String { "\(handle).\(method)" }
    func b(_ i: Int) -> [UInt8] { array(args[i]) }
    func r(_ i: Int, _ o: Int, _ n: Int = 4) -> Int { getLE(b(i), o, n) }
    func put(_ i: Int, _ d: [UInt8]) { expect(d.count <= args[i].count); args[i].copyBytes(from: d) }
}

struct Reverse {
    var handle: Int, sc: Int, body: [UInt8], outs: [Int]
    var done: (Int32, [[UInt8]]) -> Void
}

func pack(_ bufs: [[UInt8]]) -> [UInt8] {
    var o: [UInt8] = []
    for b in bufs {
        o += w32(b.count)
        if !b.isEmpty { while o.count % 8 != 0 { o.append(0) }; o += b }
    }
    return o
}

final class DSP: MessageChannel {
    enum Mode { case v1, v2, early, hint, poll, silent }
    let mem: MockDMA
    let stream: UInt64 = 3
    var inbox: [[UInt8]] = []
    var calls: [Call] = []
    var fail: [String: Int32] = [:]
    var mode = Mode.v1
    var busy = 0, sendStatus = DriverStatus.success
    var caps = [1, 0, 4, 0x80_0000, 1, 0x81, 1, 1, 0, 1]
    var legacy = false, builtIn = false
    var client = 0, attrs = 0, shell: [UInt8] = [], procBytes = 0
    var latency = 0, polling = false, notified = false
    var maps: [Int: (addr: UInt64, len: Int, flags: Int, fd: Int)] = [:]
    var nextMap = 0x4000_0000
    var listener: Call?, queue: [Reverse] = [], active: Reverse?, ctx = 100
    var listenerSeen: [(Int, Int32)] = []
    var handles: [Int: UInt64] = [:]
    var loaded: [UInt8] = []
    var useFD = false
    var tamper: ((Call) -> Int32?)?
    var hook: ((Call) -> Bool)?

    init(_ m: MockDMA) { mem = m }

    func addr(_ a: UInt64) -> UInt64 { expect(a >> 56 == stream, "stream id"); return a & 0xff_ffff_ffff_ffff }

    func reply(_ c: Call, _ s: Int32, kind: Int? = nil) {
        var m = le64(c.ctx) + w32(Int(s))
        if let kind { m += words(kind, 50, 2) }
        inbox.append(m)
    }

    func receive(into b: UnsafeMutableRawBufferPointer) -> Int? {
        guard !inbox.isEmpty else { return nil }
        let m = inbox.removeFirst(); b.copyBytes(from: m); return m.count
    }

    func send(_ msg: UnsafeRawBufferPointer) -> DriverStatus {
        if sendStatus != .success { return sendStatus }
        if busy > 0 { busy -= 1; return .busy }
        let m = array(msg)
        expect(m.count == 40)
        let ctx = UInt64(getLE(m, 8, 8)), sc = getLE(m, 20)
        let packet = addr(UInt64(getLE(m, 24, 8))), size = getLE(m, 32, 8)
        expect(packet % 4096 == 0 && size % 4096 == 0 && ctx & 0xf0 == 0)
        _ = mem.at(packet, size)
        let n = (sc >> 16 & 0xff) + (sc >> 8 & 0xff)
        var c = Call(client: getLE(m, 0), thread: getLE(m, 4), ctx: ctx, handle: getLE(m, 16), sc: sc,
                     packet: packet, size: size, args: [], addresses: [])
        for i in 0..<n {
            let pv = mem.r64(packet + UInt64(i * 16)), len = Int(mem.r64(packet + UInt64(i * 16 + 8)))
            let num = Int(mem.r32(packet + UInt64(n * 16 + i * 8))), idx = Int(mem.r32(packet + UInt64(n * 16 + i * 8 + 4)))
            if len == 0 { expect(num == 0); c.args.append(Bytes.emptyMutable); c.addresses.append(0); continue }
            expect(num == 1)
            let page = addr(mem.r64(packet + UInt64(n * 24 + idx * 16))), span = mem.r64(packet + UInt64(n * 24 + idx * 16 + 8))
            let a = page + (pv & 0xfff)
            expect(page % 4096 == 0 && (pv & 0xfff) + UInt64(len) <= span)
            c.args.append(mem.at(a, len)); c.addresses.append(a)
        }
        calls.append(c)
        expect((ctx & 0xf == 0) == (c.handle == 2))
        expect((c.client == 0) == (c.handle == 1 || c.handle == 2))
        if let f = fail[c.key] { reply(c, f); return .success }
        if hook?(c) == true { return .success }
        handle(c)
        return .success
    }

    func handle(_ c: Call) {
        switch (c.handle, c.method) {
        case (2, 0):
            expect(c.r(0, 0) == 255 && c.args[1].count == 1020)
            c.put(1, i32s(caps)); reply(c, 0)
        case (1, 6), (1, 7):
            expect(c.sc & 0xffffff == 0x040000 && c.args[0].count == 24 && c.r(0, 12) == 1)
            client = c.r(0, 0); attrs = c.r(0, 16); shell = c.b(2); procBytes = c.r(3, 8, 8)
            expect(c.r(0, 4) == c.args[1].count && c.r(0, 8) == shell.count && (c.method == 7) == (attrs != 0))
            _ = mem.at(addr(UInt64(c.r(3, 0, 8))), procBytes)
            reply(c, shell.isEmpty && !builtIn ? remote(1) : 0)
        case (1, 1):
            expect(c.r(0, 0) == client)
            for h in handles.values { _ = module.close(h) }
            handles = [:]; maps = [:]; listener = nil; queue = []; active = nil; client = 0; polling = false
            reply(c, 0)
        case (1, 4), (1, 10):
            let old = c.method == 4
            expect(c.r(0, 0) == client && c.args[0].count == (old ? 24 : 32) && c.r(0, old ? 16 : 24) == 16)
            let a = addr(UInt64(c.r(1, 0, 8))), len = c.r(1, 8, 8), flags = c.r(0, old ? 4 : 12)
            _ = mem.at(a, len)
            nextMap += 0x100_0000
            maps[nextMap] = (a, len, flags, old ? -1 : c.r(0, 4))
            c.put(old ? 2 : 3, le64(UInt64(nextMap))); reply(c, 0)
        case (1, 5), (1, 11):
            let v = c.r(0, 8, 8)
            guard let m = maps[v], m.len == c.r(0, 16, 8), c.method == 5 || m.fd == c.r(0, 4) else { reply(c, remote(0x48)); return }
            maps[v] = nil; reply(c, 0)
        case (7, _), (8, _), (4, _):
            if legacy { reply(c, remote(0x200)); return }
            service(c, c.handle, c.method)
        case (3, _): service(c, 7, c.method + 2)
        case (0, _): service(c, 8, c.method + 2)
        case (90, _): service(c, 4, c.method + 2)
        case (99, _): finish(c, echo(c))
        default:
            guard let h = handles[c.handle] else { reply(c, remote(0x2c)); return }
            finish(c, tamper?(c) ?? module.call(h, UInt32(c.sc), c.args))
        }
    }

    func echo(_ c: Call) -> Int32 {
        if c.method == 9 { return remote(0xe) }
        c.put(1, c.b(0).map { ~$0 })
        return 0
    }

    func finish(_ c: Call, _ s: Int32) {
        let poll = c.packet + UInt64(c.args.count * 40 + 384)
        if polling && s == 0 { mem.w32(poll, 0xdecaf); return }
        switch mode {
        case .v1, .poll: reply(c, s)
        case .v2: reply(c, s, kind: 0)
        case .early: reply(c, s, kind: 1); mem.w32(poll, 0xabbc_cdde)
        case .hint: reply(c, 0, kind: 2); reply(c, s, kind: 3)
        case .silent: break
        }
    }

    func service(_ c: Call, _ h: Int, _ m: Int) {
        switch (h, m) {
        case (7, 5): expect(c.sc & 0xffffff == 0); reply(c, 0)
        case (7, 6):
            expect(c.sc & 0xffffff == 0x020200 && c.r(0, 8) == c.args[1].count && c.r(0, 12) == c.args[3].count)
            let status = Int32(truncatingIfNeeded: c.r(0, 4))
            listenerSeen.append((c.r(0, 0), status))
            listener = c
            if let a = active {
                expect(c.r(0, 0) == ctx)
                active = nil
                var outs: [[UInt8]] = []
                if status == 0 {
                    let b = c.b(1); var o = 0
                    for n in a.outs {
                        expect(getLE(b, o) == n); o += 4
                        if n > 0 { o = (o + 7) & ~7 }
                        outs.append(Array(b[o..<(o + n)])); o += n
                    }
                    expect(o == b.count)
                } else { expect(c.args[1].count == 0) }
                a.done(status, outs)
            }
            pump()
        case (7, 7):
            let a = active!, off = c.r(0, 4)
            expect(c.r(0, 0) == ctx && c.r(0, 8) == c.args[2].count)
            c.put(1, w32(a.body.count)); c.put(2, Array(a.body[off...])); reply(c, 0)
        case (8, 2):
            expect(c.sc & 0xffffff == 0x020200 && c.r(0, 0) == c.args[1].count && c.r(0, 4) == c.args[3].count)
            let name = text(c.b(1))
            if name == "echo" { c.put(2, words(99, 0)); reply(c, 0); return }
            if name == "adsp_current_process" { c.put(2, words(90, 0)); reply(c, 0); return }
            load(c, name)
        case (8, 3):
            expect(c.sc & 0xffffff == 0x010200)
            if let h = handles.removeValue(forKey: c.r(0, 0)) { expect(module.close(h) == 0) }
            c.put(1, w32(0)); reply(c, 0)
        case (4, 6): latency = c.r(0, 0); reply(c, 0)
        case (4, 9): polling = c.r(0, 0) == 1; reply(c, 0)
        case (4, 10): notified = true; reply(c, 0)
        default: fatalError("unexpected call \(c.key)")
        }
    }

    func breakListener(_ e: Int32) { reply(listener!, e); listener = nil }

    func pump() {
        guard let c = listener, active == nil, !queue.isEmpty else { return }
        listener = nil
        let a = queue.removeFirst()
        active = a; ctx += 1
        c.put(2, words(ctx, a.handle, a.sc, a.body.count))
        c.put(3, Array(a.body.prefix(c.args[3].count)))
        reply(c, 0)
    }

    func ask(_ h: Int, _ m: Int, _ ins: [[UInt8]], _ outs: [Int] = [], _ done: @escaping (Int32, [[UInt8]]) -> Void) {
        raw(h, (min(m, 31) << 24) | ins.count << 16 | outs.count << 8, pack(ins) + i32s(outs), outs, done)
    }
    func raw(_ h: Int, _ sc: Int, _ body: [UInt8], _ outs: [Int] = [], _ done: @escaping (Int32, [[UInt8]]) -> Void) {
        queue.append(Reverse(handle: h, sc: sc, body: body, outs: outs, done: done)); pump()
    }
    /// A call whose first input is `lead` followed by the lengths of `strs`.
    func ask(_ h: Int, _ m: Int, lead: [Int] = [], _ strs: [String], tail: [Int] = [], _ outs: [Int] = [],
             _ done: @escaping (Int32, [[UInt8]]) -> Void) {
        ask(h, m, [i32s(lead + strs.map { $0.utf8.count + 1 } + tail)] + strs.map(cstr), outs, done)
    }

    func load(_ c: Call, _ uri: String) {
        func refuse(_ why: String) { c.put(2, words(0, 0x2c)); c.put(3, cstr(why)); reply(c, 0) }
        guard uri.hasPrefix("file:///"), let q = uri.firstIndex(of: "?") else { refuse("bad uri"); return }
        let file = String(uri[uri.index(uri.startIndex, offsetBy: 8)..<q])
        func opened(_ d: [UInt8]) {
            loaded = d
            guard let h = module.open() else { refuse("busy"); return }
            handles[200 + handles.count] = h
            c.put(2, words(199 + handles.count, 0)); reply(c, 0)
        }
        ask(0, 0, ["apps_std"], tail: [64], [8, 64]) { s, o in
            expect(s == 0 && getLE(o[0], 4) == 0)
            let std = getLE(o[0], 0)
            if self.useFD {
                self.ask(std, 36, lead: [36], ["ADSP_LIBRARY_PATH", ";", file, "r"], [8]) { s, o in
                    guard s == 0 else { refuse("missing"); return }
                    let fd = getLE(o[0], 0), len = getLE(o[0], 4)
                    let m = self.maps.values.first { $0.fd == fd }!
                    expect(m.flags == 2)
                    let d = self.mem.read(m.addr, len)
                    self.ask(std, 35, [words(35, fd)]) { s, _ in expect(s == 0); opened(d) }
                }
                return
            }
            self.ask(std, 19, ["ADSP_LIBRARY_PATH", ";", file, "r"], [4]) { s, o in
                guard s == 0 else { refuse("cannot find \(file)"); return }
                let fd = getLE(o[0], 0)
                self.ask(std, 10, [w32(fd)], [8]) { s, o in
                    let len = getLE(o[0], 0, 8)
                    self.ask(std, 4, [words(fd, len)], [8, len]) { s, o in
                        expect(s == 0 && getLE(o[0], 0) == len)
                        let d = o[1]
                        self.ask(std, 3, [w32(fd)]) { s, _ in expect(s == 0); opened(d) }
                    }
                }
            }
        }
    }
}

typealias Driver = FastRPCDriver<DSP, MockClock, MockDMA, MockFirmware>

func fakeShell() -> [UInt8] {
    var s = [UInt8](repeating: 0x5a, count: 5000)
    s.replaceSubrange(0..<4, with: [0x7f, 0x45, 0x4c, 0x46]); putLE(&s, 18, 164, 2)
    return s
}

final class Rig {
    let mem = MockDMA(at: 0x1_0000_0000), clock = MockClock(), store = MockFirmware()
    let dsp: DSP
    var d: Driver!
    var session: UInt32 = 0
    init(_ edit: (inout FastRPCConfig) -> Void = { _ in }) {
        dsp = DSP(mem); clock.step = 20_000
        store.files["qcom/glymur/cdsp/fastrpc_shell_unsigned_3"] = keep(fakeShell())
        store.files["qcom/glymur/cdsp/libswiftos_neural_skel.so"] = keep(module.image)
        store.files["qcom/glymur/cdsp/notes.txt"] = keep("one\ntwo\n")
        var c = FastRPCConfig(); edit(&c)
        var a = arena(Driver.arenaBytes)
        d = Driver(channel: dsp, clock: clock, dma: mem, store: store, stream: 3, config: c, arena: &a)!
    }
    func open() { session = d.openSession()!; check(d.isOpen && d.step == .ready) }
    func close() { d.closeSession(session); check(!d.isOpen && dsp.client == 0); d.reset(); check(mem.live.isEmpty) }
    func load(_ n: String) -> UInt32? { d.openModule(session: session, name: keep(n)) }
    func call(_ m: UInt32, _ method: UInt8, _ a: [RemoteCallArgument]) -> Int32? {
        d.invoke(session: session, module: m, method: method, arguments: list(a))
    }
    func echo(_ m: UInt32, _ n: Int = 64) -> Int32? {
        let src = (0..<n).map { UInt8(truncatingIfNeeded: $0 * 7) }, o = outArg(n)
        let r = call(m, 2, [arg(src), o])
        if r == 0 { check(array(o.buffer.cpu) == src.map { ~$0 }) }
        return r
    }
    /// One reverse call served while the host is idle.
    func ask(_ h: Int, _ m: Int, _ ins: [[UInt8]], _ outs: [Int] = []) -> (Int32, [[UInt8]]) {
        var r: (Int32, [[UInt8]])?
        dsp.ask(h, m, ins, outs) { r = ($0, $1) }
        for _ in 0..<4 where r == nil { d.poll() }
        return r!
    }
    func ask(_ h: Int, _ m: Int, lead: [Int] = [], _ s: [String], tail: [Int] = [], _ outs: [Int] = []) -> (Int32, [[UInt8]]) {
        ask(h, m, [i32s(lead + s.map { $0.utf8.count + 1 } + tail)] + s.map(cstr), outs)
    }
    func raw(_ h: Int, _ sc: Int, _ body: [UInt8]) -> Int32 {
        var r: Int32?
        dsp.raw(h, sc, body) { s, _ in r = s }
        d.poll()
        return r!
    }
    func fopen(_ p: String, _ mode: String = "r") -> (Int32, Int) {
        let r = ask(1, 0, [p, mode], [4]); return (r.0, r.0 == 0 ? getLE(r.1[0], 0) : 0)
    }
}

// MARK: - Boot fixtures

func mbn(at: UInt64, mem size: Int = 0x1800, relocatable: Bool = false) -> [UInt8] {
    var o = [UInt8](repeating: 0, count: 52 + 96)
    o.replaceSubrange(0..<7, with: [0x7f, 0x45, 0x4c, 0x46, 1, 1, 1])
    putLE(&o, 16, 2, 2); putLE(&o, 18, 164, 2); putLE(&o, 28, 52); putLE(&o, 42, 32, 2); putLE(&o, 44, 3, 2)
    let segs = [[0, 0, 0, 0, 148, 0, 0x0700_0000, 0],
                [1, 148, 0, Int(at), 8, size, relocatable ? 0x0800_0005 : 5, 4096],
                [0, 156, 0, 0, 8, 0, 0x0200_0000, 0]]
    for (i, s) in segs.enumerated() { for (k, v) in s.enumerated() { putLE(&o, 52 + i * 32 + k * 4, v) } }
    return o + [1, 2, 3, 4, 5, 6, 7, 8] + [UInt8](repeating: 0xaa, count: 8)
}

func makeSMEM(peer: Int) -> SMEM {
    let m = bytes(0x3000)
    func put(_ o: Int, _ v: Int, _ n: Int = 4) { for (i, b) in le(UInt64(v), n).enumerated() { m[o + i] = b } }
    func tag(_ o: Int, _ s: String) { for (i, b) in s.utf8.enumerated() { m[o + i] = b } }
    tag(0x2000, "$TOC"); put(0x2004, 1); put(0x2008, 1)
    put(0x2020, 0x1000); put(0x2024, 0x1000); put(0x202c, 0, 2); put(0x202e, peer, 2); put(0x2030, 32)
    tag(0x1000, "$PRT"); put(0x1004, 0, 2); put(0x1006, peer, 2); put(0x1008, 0x1000); put(0x100c, 32); put(0x1010, 0x1000)
    return SMEM(m)!
}

func resourceTable(_ e: [(type: Int, da: Int, pa: Int, len: Int, flags: Int)]) -> [UInt8] {
    var t = words(1, e.count, 0, 0)
    for i in e.indices { t += w32(16 + e.count * 4 + i * 56) }
    for r in e { t += words(r.type, r.da, r.pa, r.len, r.flags, 0) + [UInt8](repeating: 0, count: 32) }
    return t
}

final class World: SecureCallConduit, MailboxController, InterconnectController {
    var log: [String] = [], deny: Set<String> = []
    var bridges: [UInt64: UInt64] = [:], serial: UInt64 = 0x100
    var table: [UInt8] = [], tableError: (UInt64, UInt64, UInt64)?
    var scratch = dma(0xd000, at: 0xa000_0000)
    var onAuth: (() -> Void)?, onRing: ((UInt32) -> Void)?
    var votes: [UInt32: UInt32] = [:], failVote: UInt32?

    func call(_ f: inout SecureCallFrame) {
        var key = "?"
        var out = SecureCallFrame()
        switch f.x0 {
        case 0x4200_0201: key = "init \(f.x2)"
        case 0x4200_0202: key = "mem \(f.x2)"
        case 0x4200_0205: key = "auth \(f.x2)"
        case 0x4200_0206: key = "off \(f.x2)"
        case 0x4200_0c1e:
            key = "share " + String(f.x2 & ~0xfff, radix: 16)
            serial += 1; out.x2 = serial
            if !deny.contains(key) { bridges[serial] = f.x2 & ~0xfff }
        case 0x4200_0c1d:
            key = "unshare " + String(bridges.removeValue(forKey: f.x2)!, radix: 16)
        case 0x4200_0221:
            key = "table \(f.x2)"
            let s = Bytes.frozen(scratch.cpu), o = Int(f.x5 - scratch.physical)
            let dst = Bytes.r64(s, o), room = Bytes.r64(s, o + 8)
            expect(f.x1 == 0x845 && f.x4 == 16 && bridges.values.contains(f.x5))
            expect(array(Bytes.part(s, Int(f.x3 - scratch.physical), 16)).allSatisfy { $0 == 0 } && room == 0x4000)
            if let e = tableError { out.x0 = e.0; out.x2 = e.1; out.x3 = e.2 } else {
                Bytes.part(scratch.cpu, Int(dst - scratch.physical), table.count).copyBytes(from: table)
                out.x3 = UInt64(table.count)
            }
        default: fatalError("unexpected secure call")
        }
        log.append(key)
        if deny.contains(key) { out.x1 = 1 }
        f = out
        if key == "auth 18" && out.x1 == 0 { onAuth?() }
    }
    func flush(_ memory: UnsafeMutableRawBufferPointer) {}
    func pause(milliseconds: UInt32) {}
    func send(channel: UInt32, message: UInt64) -> DriverStatus { onRing?(channel); return .success }
    func receive(channel: UInt32) -> UInt64? { nil }
    func vote(path: UInt32, averageKBps: UInt32, peakKBps: UInt32) -> DriverStatus {
        if failVote == path && peakKBps > 0 { return .fault }
        votes[path] = peakKBps; return .success
    }
}

typealias Link = HexagonPlatformLink<MockRegs, World, MockClock, World, MockIOMMU>
typealias Host = HexagonBootHost<MockResources, Link>
typealias Boot = QualcommRemoteBoot<World, Host, MockClock>

final class BootRig {
    let w = World(), clock = MockClock(), res = MockResources(), iommu = MockIOMMU()
    let qmp = MockRegs(0x400), locks = MockRegs(0x10000), dog = box(false)
    let smem = makeSMEM(peer: 5)
    let region = dma(0x4000, at: 0x8d90_0000), treeMem = dma(0x2000, at: 0x9190_0000)
    let profile = HexagonBootProfile(compatible: keep("qcom,glymur-cdsp-pas"))!
    var remote = MachineRemote(.compute, device: 0)
    var store = MockFirmware()
    var peer: SMP2P?
    var bootWord: UInt32? = 6
    var told: [String] = []

    init() {
        clock.step = 100_000
        remote.peer = 5; remote.stateIn = 94; remote.stateOut = 432; remote.stateBell = 6
        remote.memory = MMIORange(base: 0x8d90_0000, length: 0x4000)
        remote.treeMemory = MMIORange(base: 0x9190_0000, length: 0x2000)
        remote.firmware = GraphText("fw/cdsp.mbn"); remote.treeFirmware = GraphText("fw/cdsp_dtbs.elf")
        store.files["fw/cdsp.mbn"] = keep(mbn(at: 0x8d90_0000))
        store.files["fw/cdsp_dtbs.elf"] = keep(mbn(at: 0x9190_0000))
        qmp[0] = 0x4d41_494c; qmp[4] = 1; qmp[0x34] = 0x100; qmp[0x38] = 0x200
        w.onAuth = { [unowned self] in
            guard let v = bootWord else { return }
            // A restarted peer flips the restart flag.
            if peer != nil { smem.writableItem(94, host: 5)![16] ^= 1 }
            appear(v)
        }
        w.onRing = { [unowned self] c in
            if c == 0 && qmp[0x200] == 64 {
                let s = text((0..<16).flatMap { le32(Int(qmp[0x204 + UInt64($0) * 4])) })
                told.append(s); w.log.append(s.hasSuffix("on}") ? "loaded" : "unloaded"); qmp[0x200] = 0
            }
            if c == 6 && stopBit == 1 { appear(0xe) }
        }
    }
    func appear(_ v: UInt32) {
        if peer == nil {
            check(smem.allocate(94, host: 5, size: SMP2P.byteCount) == .success)
            peer = SMP2P(create: smem.writableItem(94, host: 5)!, local: 5, remote: 0)
            _ = peer!.add("slave-kernel")
        }
        peer!.update(0, mask: .max, value: v)
    }
    var stopBit: UInt32 {
        guard let o = smem.writableItem(432, host: 5).flatMap({ SMP2P(existing: $0) }) else { return 0 }
        return o.value(o.entry("master-kernel") ?? -1)
    }
    func host() -> Host {
        let box = box(AOSSMailbox(regs: qmp, bell: w, bellChannel: 0, clock: clock)!)
        let l = Link(bell: w, alwaysOn: box, bus: w, path: 1, securePath: 2,
                     space: HexagonAddressSpace(iommu: iommu, stream: 0x2400, mask: 0x400),
                     lock: TCSRMutex(regs: locks, lock: 3), watchdog: dog)
        return Host(resources: res, link: l, profile: profile, bell: remote.stateBell)
    }
    func boot(direct: Bool = false, pool: MMIORange = MMIORange()) -> RemoteProcessor<Boot> {
        let img = HexagonBootImage(store: store, remote: remote, profile: profile)!
        let b = Boot(remote: remote, profile: profile, image: img, monitor: QualcommSecureMonitor(conduit: w), host: host(),
                     clock: clock, memory: smem, region: region, treeMemory: treeMem, scratch: w.scratch, direct: direct, pool: pool)!
        return RemoteProcessor(platform: b, role: .compute, memory: region)
    }
    var firmware: UnsafeRawBufferPointer { store.files["fw/cdsp.mbn"]! }
    var clean: Bool { w.bridges.isEmpty && iommu.domains.isEmpty && iommu.streams.isEmpty && w.votes.values.allSatisfy { $0 == 0 } }
}

// MARK: - QRTR fixtures

func qrtr(_ type: Int, from: Int, to: Int, _ body: [UInt8]) -> [UInt8] {
    words(1, type, 10, from, 0, body.count, 1, to) + body + [UInt8](repeating: 0, count: (4 - body.count % 4) % 4)
}
func ctl(_ type: Int, _ a: Int = 0, _ b: Int = 0, _ c: Int = 0, _ d: Int = 0) -> [UInt8] {
    qrtr(type, from: 0xffff_fffe, to: 0xffff_fffe, words(type, a, b, c, d))
}
func tlv(_ t: UInt8, _ v: [UInt8]) -> [UInt8] { [t] + le16(v.count) + v }
func qmi(_ type: UInt8, _ txn: Int, _ id: Int, _ body: [UInt8] = []) -> [UInt8] { [type] + le16(txn) + le16(id) + le16(body.count) + body }
func payload(_ p: [UInt8]) -> [UInt8] { Array(p[32..<(32 + getLE(p, 20))]) }

/// Buffers and bindings for every input and output of a graph.
struct IO {
    var table: NeuralBufferTable
    var ins: [TensorBinding] = [], outs: [TensorBinding] = []
    var outMem: [UnsafeMutableRawBufferPointer] = []
    init(_ g: [UInt8], _ inputs: [[UInt8]]) {
        var a = arena(4096)
        table = NeuralBufferTable(arena: &a)
        let gr = NeuralGraph(keep(g))!
        for i in 0..<gr.inputs { ins.append(TensorBinding(shape: gr.tensor(i).shape!, buffer: table.register(mut(inputs[i]))!)) }
        for i in 0..<gr.outputs {
            let t = gr.io(output: true, i)!, m = bytes(t.bytes + 8)
            outMem.append(Bytes.part(m, 8, t.bytes))
            outs.append(TensorBinding(shape: t.shape!, buffer: table.register(m)!, offset: 8))
        }
    }
    var results: [[UInt8]] { outMem.map { array($0) } }
    func run<E: NeuralEngine>(_ e: inout E, _ id: UInt32) -> UInt64? { e.execute(id, inputs: list(ins), outputs: list(outs)) }
}

typealias Reference = NeuralReferenceEngine<NeuralBufferTable>
func reference(_ t: NeuralBufferTable, storage: Int = 1 << 16, work: Int = 1 << 16, graphs: Int = 8) -> Reference {
    var a = arena(1 << 14)
    return Reference(buffers: t, storage: bytes(storage), workspace: bytes(work), tables: &a, graphs: graphs)!
}

/// One operation from inputs to a single output.
func unary(_ e: TensorElement, _ dims: [UInt32], _ x: [Int], out: TensorElement? = nil, _ od: [UInt32]? = nil,
           line: UInt = #line, _ op: (inout NeuralGraphBuilder) -> Void) -> [Int] {
    let oe = out ?? e
    let g = graph(2, 1) { g in
        g.tensor(.input, e, list(dims)); g.tensor(.output, oe, list(od ?? dims)); op(&g)
    }!
    return ints(both(g, [e == .int8 ? i8s(x) : i32s(x)], line: line)[0], oe)
}

typealias Engine = HexagonNeuralEngine<Driver, NeuralBufferTable>
func makeEngine(_ r: Rig, _ t: NeuralBufferTable, storage: DMABuffer = dma(1 << 16, at: 0), work: DMABuffer = dma(1 << 16, at: 0), session: UInt32? = nil) -> Engine {
    var a = arena(1 << 14)
    return Engine(calls: r.d, buffers: t, storage: storage, workspace: work, tables: &a, session: session)!
}
func notice(_ client: Int, _ state: Int) -> [UInt8] { le64(0xabcd_abcd) + words(4, client, state) }

@main
struct NeuralTests {
    static func selfCheck() {
        var a = arena()
        let c = NeuralCheck(arena: &a)!
        var e = NeuralReferenceEngine(buffers: c.buffers, storage: bytes(NeuralCheck.bytes), workspace: bytes(NeuralCheck.bytes), tables: &a)!
        check(c.run(&e) == .success)
        check(c.run(&e) == .success)
    }

    static func main() {
        format(); validation(); operations(); referenceEngine(); selfCheck(); moduleABI(); hexagonImage()
        wire(); driverLifecycle(); driverFailures(); invocation(); mapping(); files(); reverseMemory()
        engine(); engineFailures()
        profiles(); boot(); bootFixes(); directBoot(); mapper(); control()
        try? FileManager.default.removeItem(atPath: module.tmp)
        print("neural tests: \(checksRun) checks passed")
    }

    // MARK: Graphs

    static func format() {
        let g = graph(3, 1) { g in
            g.tensor(.input, .int8, 3); g.tensor(.output, .int8, 3)
            g.tensor(.constant, .int8, 3, data: keep([1, 2, 3])); g.add(1, 0, 2)
        }!
        check(Array(g[0..<24]) == Array("SWNG".utf8) + hexBytes("0100 2000 b0000000 0300 0100 10000000 20000000"))
        check(Array(g[64..<88]) == hexBytes("01 01 01 00 03000000 00000000 00000000 00000000 10000000"))
        check(Array(g[128..<140]) == hexBytes("02 00 0100 0000 0200 ffff 0000") && Array(g[160..<164]) == [1, 2, 3, 0])
        let gr = NeuralGraph(keep(g))!
        check(gr.inputs == 1 && gr.outputs == 1 && gr.inputBytes == 16 && gr.outputBytes == 16 && gr.scratchBytes == 0)
        check(gr.io(output: true, 0)!.shape == shape(.int8, [3]) && gr.io(output: true, 1) == nil && gr.io(output: false, -1) == nil)
        check(gr.tensor(9).count == 1 && gr.operation(-1).opcode == 0)
        check(both(g, [[10, 20, 127]]) == [[11, 22, 127]])
        // No inputs at all.
        let c = graph(2, 1) { g in g.tensor(.output, .int32, 2); g.tensor(.constant, .int32, 2, data: keep(i32s([7, -7]))); g.copy(0, 1) }!
        check(ints(both(c, [])[0], .int32) == [7, -7])

        check(NeuralGraphBuilder(into: bytes(64), tensors: 2, operations: 1) == nil)
        check(NeuralGraphBuilder(into: bytes(9999), tensors: 129, operations: 1) == nil)
        check(graph(2, 1) { $0.tensor(.input, .float16, 2) } == nil)
        check(graph(2, 1) { $0.tensor(.constant, .int8, 2, data: keep([1])) } == nil)
        check(graph(2, 1) { g in g.tensor(.input, .int8, 2); g.tensor(.output, .int8, 2); g.copy(1, -1) } == nil)
        check(graph(2, 1) { g in g.tensor(.input, .int8, 2); g.tensor(.output, .int8, 2) } == nil)
        check(graph(2, 1) { g in g.tensor(.input, .int8, 0); g.tensor(.output, .int8, 2); g.copy(1, 0) } == nil)
    }

    static func validation() {
        let base = classifier(), h = module.open()!
        func verdict(_ g: [UInt8]) -> (Int, Int) {
            let r = g.withUnsafeBytes { NeuralGraph.check($0) }, m = moduleCheck(h, g)
            check(Int(r.error.rawValue) == m.0 && r.index == m.1, "validators disagree: \(r) vs \(m)")
            return m
        }
        func t(_ i: Int) -> Int { 32 + i * 32 }
        func o(_ i: Int) -> Int { 32 + (14 + i) * 32 }
        func bad(_ e: NeuralGraphError, _ i: Int, _ at: Int, _ v: Int, _ n: Int = 1, reseal: Bool = true, line: UInt = #line) {
            var g = base
            g.replaceSubrange(at..<(at + n), with: le(UInt64(truncatingIfNeeded: v), n))
            if reseal { seal(&g) }
            let r = verdict(g)
            check(r.0 == Int(e.rawValue) && r.1 == i, "\(r)", line: line)
        }
        check(verdict(base) == (0, 0))
        check(verdict([]) == (1, 0) && verdict(Array(base[..<31])) == (1, 0) && verdict(Array(base.dropLast())) == (3, 0))
        bad(.header, 0, 0, 0); bad(.version, 0, 4, 2); bad(.header, 0, 6, 64); bad(.header, 0, 28, 1)
        bad(.size, 0, 12, 0); bad(.size, 0, 12, 200); bad(.size, 0, 14, 0); bad(.size, 0, 16, 0x7fff_ffff, 4)
        bad(.size, 0, 20, 0xffff_ffff, 4); bad(.size, 0, 16, 16, 4)
        bad(.checksum, 0, base.count - 1, 9, reseal: false)
        bad(.tensor, 0, t(0), 2); bad(.tensor, 0, t(0) + 1, 5); bad(.tensor, 1, t(1) + 2, 4); bad(.tensor, 2, t(2) + 3, 1)
        bad(.tensor, 0, t(0) + 4, 0, 4); bad(.tensor, 0, t(0) + 12, 1, 4); bad(.tensor, 0, t(0) + 24, 1)
        bad(.tensor, 0, t(0) + 4, 0xffff_ffff, 4)
        bad(.layout, 1, t(1) + 20, 0, 4); bad(.layout, 2, t(2) + 2, 0); bad(.layout, 5, t(5) + 20, 16, 4)
        bad(.layout, 0, 20, getLE(base, 20) + 16, 4)
        bad(.opcode, 0, o(0), 0); bad(.opcode, 3, o(3), 8)
        bad(.parameter, 0, o(0) + 1, 2); bad(.parameter, 1, o(1) + 1, 1); bad(.parameter, 0, o(0) + 10, 1)
        bad(.parameter, 0, o(0) + 12, 1); bad(.parameter, 2, o(2) + 12, 128, 4); bad(.parameter, 2, o(2) + 12, -1, 4)
        bad(.parameter, 1, o(1) + 12, 0, 4); bad(.parameter, 1, o(1) + 16, 63, 4); bad(.parameter, 1, o(1) + 28, 128, 4)
        bad(.parameter, 1, o(1) + 24, -129, 4)
        bad(.operand, 0, o(0) + 2, 14, 2); bad(.operand, 0, o(0) + 6, 0xffff, 2); bad(.operand, 1, o(1) + 6, 0, 2)
        bad(.operand, 4, o(4) + 8, 0, 2); bad(.operand, 0, o(0) + 2, 0, 2); bad(.operand, 0, o(0) + 2, 5, 2)
        bad(.flow, 0, o(0) + 4, 8, 2); bad(.flow, 8, o(8) + 2, 3, 2)
        bad(.shape, 0, o(0) + 1, 0); bad(.shape, 0, o(0) + 8, 5, 2); bad(.shape, 1, o(1) + 4, 0, 2)
        bad(.shape, 4, o(4) + 6, 6, 2); bad(.shape, 7, o(7) + 4, 5, 2); bad(.shape, 8, o(8) + 4, 1, 2)
        bad(.parameter, 6, o(6) + 12, 0, 4); bad(.parameter, 6, o(6) + 12, (1 << 24) + 1, 4)
        // An output nothing writes.
        var g = base; putLE(&g, o(8) + 2, 12, 2); putLE(&g, o(8) + 4, 3, 2); seal(&g)
        check(verdict(g) == (11, 8))
        // Random damage must be judged alike.
        for _ in 0..<600 {
            var g = base
            let at = 32 + rnd(o(9) - 32)
            g[at] = rnd(3) == 0 ? UInt8(rnd(256)) : UInt8(rnd(16))
            seal(&g); _ = verdict(g)
        }
        _ = module.close(h)

        func ok(_ body: (inout NeuralGraphBuilder) -> Void, _ n: Int = 2, _ ops: Int = 1) -> Bool { graph(n, ops, body) != nil }
        check(!ok({ g in g.tensor(.input, .int8, 2); g.tensor(.output, .int8, 2); g.tensor(.output, .int8, 2); g.copy(1, 0) }, 3))
        check(!ok({ g in g.tensor(.input, .int8, 70000); g.tensor(.output, .int8, 70000); g.softmax(1, 0, scale: 1) }))
        check(!ok({ g in g.tensor(.input, .int8, 4); g.tensor(.output, .int8, 1); g.argmax(1, 0) }))
        check(ok({ g in g.tensor(.input, .int8, 4); g.tensor(.output, .int32, 1); g.argmax(1, 0) }))
        check(!ok({ g in g.tensor(.input, .int8, 1 << 20, 128); g.tensor(.output, .int8, 1 << 20, 128); g.copy(1, 0) }))
        check(!ok({ g in
            g.tensor(.input, .int8, 4096, 4096); g.tensor(.output, .int32, 4096, 4096); g.matmul(1, 0, 0)
        }), "work limit")
        check(!ok({ g in
            for _ in 0..<17 { g.tensor(.input, .int8, 1) }
            g.tensor(.output, .int8, 1); g.copy(17, 0)
        }, 18))
        // Tensors past the 64th.
        let long = graph(100, 99) { g in
            g.tensor(.input, .int32, 2); g.tensor(.output, .int32, 2)
            for _ in 2..<100 { g.tensor(.scratch, .int32, 2) }
            g.add(2, 0, 0)
            for i in 3..<100 { g.add(i, i - 1, 0) }
            g.add(1, 99, 0)
        }!
        check(ints(both(long, [i32s([1, -2])])[0], .int32) == [100, -200])
    }

    static func operations() {
        let big = Int(Int32.max), small = Int(Int32.min)
        func mm(_ e: TensorElement, _ a: [Int], _ m: UInt32, _ k: UInt32, _ b: [Int], _ n: UInt32, bias: [Int]? = nil, t: Bool = false) -> [Int] {
            let g = graph(bias == nil ? 3 : 4, 1) { g in
                g.tensor(.input, e, m, k); g.tensor(.output, .int32, m, n)
                g.tensor(.constant, e, t ? n : k, t ? k : n, data: keep(e == .int8 ? i8s(b) : i32s(b)))
                if let bias { g.tensor(.constant, .int32, n, data: keep(i32s(bias))) }
                g.matmul(1, 0, 2, bias: bias == nil ? 0xffff : 3, transposed: t)
            }!
            return ints(both(g, [e == .int8 ? i8s(a) : i32s(a)])[0], .int32)
        }
        check(mm(.int8, [1, 2, 3, 4, 5, 6], 2, 3, [7, 8, 9, 10, 11, 12], 2) == [58, 64, 139, 154])
        check(mm(.int8, [1, 2, 3, 4, 5, 6], 2, 3, [7, 9, 11, 8, 10, 12], 2, bias: [1, -1], t: true) == [59, 63, 140, 153])
        check(mm(.int8, [-128, -128], 1, 2, [-128, -128], 1) == [32768])
        check(mm(.int32, [big, big, big], 1, 3, [big, big, big], 1) == [big])
        check(mm(.int32, [small, small, small, small], 1, 4, [big, big, big, big], 1, bias: [small]) == [small])
        check(mm(.int32, [small, small], 1, 2, [small, small], 1) == [big])

        func add(_ e: TensorElement, _ a: [Int], _ b: [Int]) -> [Int] {
            let g = graph(3, 1) { g in
                g.tensor(.input, e, 2, 3); g.tensor(.input, e, list(b.count == 3 ? [3] : [2, 3]))
                g.tensor(.output, e, 2, 3); g.add(2, 0, 1)
            }!
            return ints(both(g, e == .int8 ? [i8s(a), i8s(b)] : [i32s(a), i32s(b)])[0], e)
        }
        check(add(.int8, [100, -100, 0, 1, 2, 3], [50, -50, 1]) == [127, -128, 1, 51, -48, 4])
        check(add(.int32, [big, small, 0, 1, 2, 3], [1, -1, 0, 1, 1, 1]) == [big, small, 0, 2, 3, 4])
        check(unary(.int8, [4], [-5, 0, 5, 50]) { $0.relu(1, 0) } == [0, 0, 5, 50])
        check(unary(.int32, [2, 2], [-5, 0, 5, 50]) { $0.relu(1, 0, limit: 6) } == [0, 0, 5, 6])
        check(unary(.int32, [6], [0, 1, 2, 3, -1, -3], out: .int8) { $0.requantize(1, 0, multiplier: 1, shift: 1) } == [0, 1, 1, 2, 0, -1])
        check(unary(.int32, [3], [1000, -1000, 10], out: .int8) { $0.requantize(1, 0, multiplier: 3, shift: 0, zeroPoint: 5, low: -20, high: 100) } == [100, -20, 35])
        check(unary(.int32, [2], [big, small]) { $0.requantize(1, 0, multiplier: .max, shift: 62, low: .min, high: .max) } == [1, -1])
        check(unary(.int32, [2], [big, small]) { $0.requantize(1, 0, multiplier: .max, shift: 0, zeroPoint: .max, low: .min, high: .max) } == [big, small])
        check(unary(.int8, [2, 3], [1, 9, 9, -3, -4, -2], out: .int32, [2]) { $0.argmax(1, 0) } == [1, 2])
        check(unary(.int32, [3], [small, -7, -9], out: .int32, [1]) { $0.argmax(1, 0) } == [1])
        check(unary(.int8, [1, 2, 1, 2], [1, -2, 3, -4]) { $0.copy(1, 0) } == [1, -2, 3, -4])

        // Scale 65536 makes each input step a factor of two.
        check(unary(.int32, [3], [5, 4, 3]) { $0.softmax(1, 0, scale: 65536) } == [37449, 18725, 9362])
        check(unary(.int8, [2, 2], [0, 0, -128, 127]) { $0.softmax(1, 0, scale: 65536) } == [64, 64, 0, 127])
        check(unary(.int32, [2], [small, big]) { $0.softmax(1, 0, scale: 1 << 24) } == [0, 65536])
        let x = (0..<40).map { _ in rnd(2000) - 1000 }
        let s = unary(.int32, [40], x) { $0.softmax(1, 0, scale: 189) }
        let ex = x.map { exp2(Double($0 - x.max()!) * 189 / 65536) }, sum = ex.reduce(0, +)
        for i in 0..<40 { check(abs(Double(s[i]) - ex[i] / sum * 65536) < 40) }

        for _ in 0..<12 {
            let m = rnd(5) + 1, k = rnd(20) + 1, n = rnd(9) + 1, wide = rnd(2) == 0
            let lim = wide ? 1 << 30 : 128
            let a = (0..<(m * k)).map { _ in rnd(2 * lim) - lim }, b = (0..<(k * n)).map { _ in rnd(2 * lim) - lim }
            let t = rnd(2) == 0
            let r = mm(wide ? .int32 : .int8, a, UInt32(m), UInt32(k), b, UInt32(n), bias: (0..<n).map { $0 - 3 }, t: t)
            if !wide {
                for i in 0..<m { for j in 0..<n {
                    var acc = j - 3
                    for q in 0..<k { acc += a[i * k + q] * b[t ? j * k + q : q * n + j] }
                    check(r[i * n + j] == acc)
                } }
            }
            let v = (0..<32).map { _ in rnd(1 << 31) - (1 << 30) }
            _ = unary(.int32, [4, 8], v, out: .int8) { $0.requantize(1, 0, multiplier: Int32(rnd(1 << 30) + 1), shift: Int32(40 + rnd(20)), zeroPoint: 3) }
            _ = unary(.int32, [4, 8], v) { $0.softmax(1, 0, scale: Int32(rnd(100) + 1)) }
            _ = unary(.int8, [2, 16], v.map { $0 & 0xff - 128 }) { $0.softmax(1, 0, scale: Int32(rnd(20000) + 1)) }
        }
    }

    static func referenceEngine() {
        let g = classifier(), io = IO(g, [sample])
        var e = reference(io.table)
        check(e.capabilities.supportsInt8 && !e.capabilities.supportsFloat16)
        check(e.load(graph: keep([1, 2, 3])) == nil && e.lastStatus == .invalidArgument && e.lastError.error == .header)
        let src = mut(g), a = e.load(graph: Bytes.frozen(src))!, b = e.load(graph: keep(g))!
        Bytes.zero(src)
        check(a != b && e.inputCount(a) == 1 && e.outputCount(a) == 4 && e.inputCount(77) == 0)
        check(e.shape(a, output: true, index: 1) == shape(.int32, [3]) && e.shape(a, output: false, index: 1) == nil)
        check(NeuralValidation.check(e, graph: a, inputs: list(io.ins), outputs: list(io.outs)) == .success)
        let f = io.run(&e, a)!
        check(e.isComplete(f) && !e.isComplete(f + 1) && io.results == both(g, [sample]))
        e.unload(a); e.unload(a)
        check(io.run(&e, a) == nil && e.lastStatus == .invalidArgument)
        io.outMem.forEach { Bytes.zero($0) }
        check(io.run(&e, b) == f + 1 && io.results == both(g, [sample]))
        check(e.setPowerHint(.burst) == .success && e.powerHint == .burst)

        func fails(_ edit: (inout IO) -> Void, line: UInt = #line) {
            var c = io; edit(&c)
            check(io.table.memory(io.ins[0].buffer) != nil && c.run(&e, b) == nil, line: line)
        }
        fails { $0.ins = [] }
        fails { $0.outs.removeLast() }
        fails { $0.ins[0].buffer = 999 }
        fails { $0.ins[0].offset = 1 }
        fails { $0.ins[0].offset = .max }
        fails { $0.ins[0].shape = shape(.int8, [18]) }
        fails { $0.outs[0].offset = 9 }
        fails { $0.outs[3].buffer = $0.outs[2].buffer; $0.outs[3].offset = 4 }
        var t = io.table
        t.unregister(io.ins[0].buffer)
        check(t.memory(io.ins[0].buffer) == nil && t.register(Bytes.emptyMutable) == nil)

        var tight = reference(io.table, storage: g.count + 8, graphs: 4)
        let one = tight.load(graph: keep(g))!
        check(tight.load(graph: keep(g)) == nil && tight.lastStatus == .exhausted)
        tight.unload(one); check(tight.load(graph: keep(g)) != nil)
        var few = reference(io.table, graphs: 1)
        check(few.load(graph: keep(g)) != nil && few.load(graph: keep(g)) == nil)
        var cramped = reference(io.table, work: 32)
        check(cramped.load(graph: keep(g)) == nil && cramped.lastStatus == .exhausted)
        var none = arena(8)
        check(Reference(buffers: io.table, storage: bytes(64), workspace: bytes(64), tables: &none) == nil)
    }

    static func moduleABI() {
        let hs = (0..<4).map { _ in module.open()! }
        check(Set(hs).count == 4 && module.open() == nil)
        let h = hs[0], info = bytes(32)
        check(module.call(h, 0x0200_0100, [info]) == 0)
        check(array(info) == Array("SWNA".utf8) + words(1, 1, 128, 128, 1, 0, 0))
        check(module.call(h + 1, 0x0200_0100, [info]) == remote(0x2c))
        check(module.call(h, 0x0200_0100, [bytes(8)]) == remote(0x4d))
        check(module.call(h, 0x0900_0000, []) == remote(0x14) && module.call(h, 0x0201_0000, [info]) == remote(0x14))
        check(module.invoke(h, 0x0200_0100, nil) == remote(0xe))
        let g = mut(classifier())
        check(module.call(h, 0x0402_0200, [bytes(64), bytes(32), bytes(32), bytes(32)]) == remote(0xe))
        check(module.call(h, 0x0402_0200, [g, bytes(16), bytes(16), bytes(16)]) == remote(0x4d))
        check(module.call(h, 0x0501_0100, [mut(w32(4)), bytes(4)]) == remote(0xe))
        for h in hs { check(module.close(h) == 0) }
        check(module.close(h) == remote(0x2c))
    }

    /// Checks the ELF shape the DSP loader expects, where a cross compiler exists.
    static func hexagonImage() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: "/opt/homebrew/opt/llvm/bin/clang"), fm.fileExists(atPath: "/opt/homebrew/opt/lld/bin/ld.lld") else { return }
        let out = module.tmp + "/libswiftos_neural_skel.so"
        check(run([module.dir + "/build.sh", out]))
        let b = Array(try! Data(contentsOf: URL(fileURLWithPath: out)))
        check(b[4] == 1 && getLE(b, 16, 2) == 3 && getLE(b, 18, 2) == 164)
        var loads: [(Int, Int, Int)] = [], dyn = 0
        for i in 0..<getLE(b, 44, 2) {
            let o = getLE(b, 28) + i * 32
            if getLE(b, o) == 1 {
                loads.append((getLE(b, o + 8), getLE(b, o + 4), getLE(b, o + 16)))
                check(getLE(b, o + 8) % 4096 == 0 && getLE(b, o + 24) & 3 != 3)
            }
            if getLE(b, o) == 2 { dyn = getLE(b, o + 4) }
        }
        check(loads.first?.0 == 0 && dyn > 0)
        var tags: [Int: Int] = [:]
        while getLE(b, dyn) != 0 { tags[getLE(b, dyn)] = getLE(b, dyn + 4); dyn += 8 }
        check(tags[4] != nil && tags[1] == nil && tags[14] != nil, "SysV hash and no dependencies")
        let strs = String(decoding: b[tags[5]!..<(tags[5]! + tags[10]!)], as: UTF8.self)
        for s in ["swiftos_neural_skel_handle_invoke", "_qaic_version", "HAP_power_set"] { check(strs.contains(s)) }
    }

    // MARK: FastRPC

    static func wire() {
        check(FastRPCWire.context(slot: 0x12, sequence: 0x3456, domain: 1) == 0x3456_1201)
        check(FastRPCWire.sameCall(0x3456_1201, 0x3456_1200) && !FastRPCWire.sameCall(0x3456_1201, 0x3457_1201))
        check(FastRPCWire.metadataBytes(2) == 80 + 388 && FastRPCWire.handles(0x0100_0021) == 3)
        check(remote(0x14) == Int32(bitPattern: 0x8000_0414) && FastRPCError.code(remote(0x14)) == 0x14 && FastRPCError.code(7) == 7)
        check(FastRPCError.status(nil) == .timedOut && FastRPCError.status(remote(2)) == .exhausted && FastRPCError.status(99) == .fault)
        check(FastRPCError.status(remote(0xd)) == .notReady && FastRPCError.status(0x14) == .unsupported)
        func m(_ b: [UInt8]) -> FastRPCMessage? { FastRPCMessage(keep(b)) }
        let c = le64(0x1_0101)
        check(m(c + w32(-1)) == .reply(context: 0x1_0101, status: -1, kind: .complete, hintMicroseconds: 0))
        check(m(c + words(5, 0)) == .reply(context: 0x1_0101, status: 5, kind: .complete, hintMicroseconds: 0))
        check(m(c + words(5, 1, 300, 2)) == .reply(context: 0x1_0101, status: 5, kind: .early, hintMicroseconds: 300))
        check(m(c + words(0, 2, 9, 2)) == .reply(context: 0x1_0101, status: 0, kind: .hint, hintMicroseconds: 9))
        check(m(c + words(0, 0, 0, 3)) == nil && m(c + words(0, 9, 0, 2)) == nil && m(c + words(0, 0x100, 0, 2)) == nil)
        check(m(notice(7, 3)) == .process(client: 7, state: 3))
        check(m(le64(0xabcd_abcd) + words(1, 7, 3)) == nil && m(le64(0xabcd_abcd) + w32(4)) == nil)
        check(m(words(9, 7)) == .signal(client: 7, id: 9) && m([1, 2, 3]) == nil && m([]) == nil)

        let p = FastRPCPlatform(compatible: keep(cstr("acme,x") + cstr("qcom,kaanapali-fastrpc") + cstr("qcom,fastrpc")), label: keep("cdsp"))!
        check(p == FastRPCPlatform() && p.streamShift == 56 && p.addressBits == 34 && p.pollMode)
        check(p.address(0x1_2345_6000, length: 0x1000, stream: 3) == 0x0300_0001_2345_6000)
        check(p.address(1 << 34, length: 0, stream: 3) == nil && p.address((1 << 34) - 4096, length: 8192, stream: 3) == nil)
        check(p.address(0, length: 0, stream: 256) == nil)
        let old = FastRPCPlatform(compatible: keep("qcom,fastrpc"), label: keep("adsp"))!
        check(old.address(0x1000, length: 1, stream: 5) == 0x5_0000_1000 && !old.domain.allowsUnsigned && !old.pollMode)
        check(FastRPCPlatform(compatible: keep("acme,rpc"), label: keep("cdsp")) == nil)
        check(FastRPCPlatform(compatible: keep("qcom,fastrpc"), label: keep("x")) == nil)
        check(FastRPCPlatform(domain: .audio).addressBits == 32 && string(FastRPCDomain.compute.name) == "cdsp")

        // The single-call session reports why no status came back.
        let ch = MockChannel(), clock = MockClock(); clock.step = 100_000
        var s = FastRPCSession(channel: ch, clock: clock, packet: dma(0x1000), stream: 1, client: 5)!
        check(s.call(handle: 1, method: 40, list([])) == nil && s.failure == .invalidArgument)
        check(s.call(handle: 1, method: 1, list([arg([UInt8](repeating: 0, count: 5000))])) == nil && s.failure == .exhausted)
        ch.reply = { [Array($0[8..<16]) + words(3, 0, 0, 2)] }
        check(s.call(handle: 1, method: 1, list([])) == 3 && s.failure == .success)
        ch.reply = { _ in [notice(5, 3)] }
        check(s.attach() == .fault && s.wedged)
    }

    static func driverLifecycle() {
        let r = Rig()
        var a = arena(1024)
        check(Driver(channel: r.dsp, clock: r.clock, dma: r.mem, store: r.store, stream: 3, arena: &a) == nil)
        a = arena()
        check(Driver(channel: r.dsp, clock: r.clock, dma: r.mem, store: r.store, stream: 0, arena: &a) == nil)
        check(r.d.setLatency(10) == .notReady && r.load("echo") == nil && r.d.lastStatus == .notReady)
        r.dsp.busy = 2
        r.open()
        let c = r.d.capabilities
        check(c.reported && c.unsignedProcesses && c.hvx128 == 4 && c.vtcmPageBytes == 0x80_0000 && c.architecture == 0x81)
        check(c.hmxDepth == 1 && c.notifications && !c.asynchronous && r.dsp.notified)
        check(r.dsp.calls.map(\.key) == ["2.0", "1.7", "7.5", "7.6", "4.10"])
        check(r.dsp.attrs == 8 && r.dsp.shell == fakeShell() && r.dsp.procBytes == 2 << 20)
        check(text(r.dsp.calls[1].b(1)) == "swiftos" && r.dsp.listenerSeen[0] == (0, -1))
        check(r.dsp.calls[2].thread != r.dsp.calls[3].thread)
        check(r.d.openSession() == nil && r.d.lastStatus == .busy && r.d.queryCapabilities() == .busy)
        check(r.d.openModule(session: r.session + 1, name: keep("echo")) == nil && r.load("") == nil)
        let m = r.load("echo")!
        check(m == 99 && r.echo(m) == 0 && r.d.step == .ready)
        check(r.call(m, 9, [arg([1]), outArg(1)]) == remote(0xe) && r.d.lastStatus == .invalidArgument && r.d.lastCode == remote(0xe))
        check(r.call(55, 2, []) == nil && r.d.lastStatus == .invalidArgument)
        check(r.load("file:///nope.so?x") == nil && r.d.lastCode == 0x2c && r.d.step == .open)
        check(string(r.d.loadMessage) == "cannot find nope.so" && string(r.d.missingFile) == "nope.so")
        check(r.d.reverseCalls == 2 && r.d.lastReverse.handle == 1 && r.d.lastReverse.status == 2)
        check(r.d.closeModule(session: r.session, module: m) == .success && r.d.closeModule(session: r.session, module: m) == .invalidArgument)
        let first = r.session
        r.d.closeSession(first)
        check(r.d.step == .idle && r.mem.live.count == 3)
        r.open(); check(r.session != first && r.call(m, 2, []) == nil)
        r.close()

        // Older firmware with the first generation of interfaces.
        let o = Rig { $0.unsigned = false; $0.processBytes = 3 << 20 }
        o.store.files["qcom/glymur/cdsp/fastrpc_shell"] = keep(fakeShell())
        o.dsp.legacy = true
        o.open()
        check(o.dsp.attrs == 0 && o.dsp.procBytes == 3 << 20 && o.dsp.calls[1].key == "1.6" && o.dsp.notified)
        check(o.dsp.calls.map(\.key).suffix(5) == ["3.4", "4.10", "8.2", "0.0", "90.8"])
        let om = o.load("echo")!
        check(o.echo(om) == 0 && o.d.setLatency(50_000) == .success && o.dsp.latency == 10000)
        check(o.d.closeModule(session: o.session, module: om) == .success && o.dsp.calls.last!.key == "0.1")
        o.close()

        let b = Rig { $0.allowBuiltInShell = true }
        b.store.files = [:]; b.dsp.builtIn = true; b.dsp.fail["2.0"] = remote(0x14)
        b.open()
        check(!b.d.capabilities.reported && b.dsp.attrs == 0x28 && b.dsp.shell.isEmpty && b.dsp.procBytes == 5 << 20)
        b.close()
    }

    static func driverFailures() {
        func attempt(_ s: DriverStatus, _ step: FastRPCStep, line: UInt = #line, _ setup: (Rig) -> Void) {
            let r = Rig(); setup(r)
            let got = r.d.start()
            check(got == s && r.d.step == step && !r.d.isOpen, "\(got) \(r.d.step)", line: line)
            r.d.reset(); check(r.mem.live.isEmpty, line: line)
        }
        let lanes = 72 << 10, proc = lanes + (2 << 20)
        attempt(.exhausted, .capabilities) { $0.mem.limit = 1000 }
        attempt(.fault, .capabilities) { $0.dsp.fail["2.0"] = 1 }
        attempt(.unsupported, .capabilities) { $0.dsp.caps[0] = 0 }
        attempt(.fault, .capabilities) { $0.dsp.sendStatus = .fault }
        attempt(.busy, .capabilities) { $0.dsp.busy = 1000 }
        attempt(.notReady, .shell) { $0.store.files = [:] }
        attempt(.invalidArgument, .shell) { $0.store.files["qcom/glymur/cdsp/fastrpc_shell_unsigned_3"] = keep("junk") }
        attempt(.exhausted, .memory) { $0.mem.limit = 1 << 20 }
        attempt(.exhausted, .memory) { $0.mem.limit = proc }
        attempt(.fault, .create) { $0.dsp.fail["1.7"] = remote(1) }
        attempt(.timedOut, .create) { $0.dsp.hook = { $0.key == "1.7" } }
        attempt(.fault, .listener) { $0.dsp.fail["7.5"] = remote(1) }
        attempt(.exhausted, .listener) { $0.mem.limit = proc + (32 << 10) }
        attempt(.timedOut, .listener) { $0.dsp.hook = { $0.key == "4.10" } }

        var a = arena()
        let r = Rig()
        var audio = Driver(channel: r.dsp, clock: r.clock, dma: r.mem, store: r.store, stream: 3, platform: FastRPCPlatform(domain: .audio), arena: &a)!
        check(audio.start() == .unsupported && r.dsp.calls.isEmpty)
        let high = MockDMA(at: 1 << 34)
        var far = Driver(channel: DSP(high), clock: r.clock, dma: high, store: r.store, stream: 3, arena: &a)!
        check(far.start() == .exhausted && high.live.isEmpty)

        // A failed release keeps memory until the DSP is reset.
        r.open(); r.dsp.fail["1.1"] = 1
        r.d.closeSession(r.session)
        check(r.d.step == .lost && r.mem.live.count > 3 && r.d.start() == .busy)
        r.d.reset(); check(r.mem.live.isEmpty && r.d.step == .idle)
        r.dsp.fail = [:]
        r.open(); r.close()
    }

    static func invocation() {
        let r = Rig { $0.transferLimit = 1 << 20 }
        r.open()
        let m = r.load("echo")!
        for mode in [DSP.Mode.v1, .v2, .early, .hint] {
            r.dsp.mode = mode
            check(r.echo(m) == 0 && r.call(m, 9, []) == remote(0xe))
        }
        r.dsp.mode = .v1
        check(r.d.setPollMode(true) == .success && r.dsp.polling && r.echo(m) == 0 && r.call(m, 9, []) == remote(0xe))
        check(r.d.setPollMode(false) == .success && !r.dsp.polling)
        r.dsp.fail["4.6"] = remote(0x14)
        check(r.d.setLatency(100) == .unsupported)
        r.dsp.fail = [:]

        let before = r.mem.used
        check(r.echo(m, 300_000) == 0 && r.mem.used == before)
        check(r.echo(m, 600_000) == nil && r.d.lastStatus == .exhausted)
        check(r.call(m, 2, [outArg(4), arg([1])]) == nil && r.d.lastStatus == .invalidArgument)
        check(r.echo(m, 0) == 0)

        // Shared memory goes through in place, even from an offset.
        let s = r.d.allocateShared(bytes: 8192)!
        let i = s.buffer.slice(100, 2000)!, o = s.buffer.slice(5000, 2000)!
        i.cpu[0] = 0x0f; i.cpu[1999] = 0x33
        check(r.call(m, 2, [RemoteCallArgument(i, writable: false), RemoteCallArgument(o, writable: true)]) == 0)
        check(r.dsp.calls.last!.addresses == [i.device, o.device] && o.cpu[0] == 0xf0 && o.cpu[1999] == 0xcc)
        // Same device address over other host memory is copied.
        let fake = DMABuffer(cpu: bytes(16), physical: s.buffer.device)
        check(r.call(m, 2, [RemoteCallArgument(fake, writable: false), outArg(16)]) == 0 && r.dsp.calls.last!.addresses[0] != fake.device)

        r.dsp.inbox += [le64(0x7777_0101) + w32(0), [1, 2, 3], words(1, r.dsp.client), words(1, 99), notice(99, 3), notice(r.dsp.client, 0)]
        check(r.echo(m) == 0 && r.d.strayReplies == 2 && r.d.signals == 1 && r.d.isOpen)

        // A crash ends the call and keeps the buffers.
        r.dsp.hook = { c in r.dsp.inbox.append(notice(r.dsp.client, 3)); return c.handle == 99 }
        check(r.echo(m, 200_000) == nil && r.d.lastStatus == .fault && r.d.processState == 3 && !r.d.isOpen)
        check(r.mem.used > before && r.echo(m) == nil && r.d.lastStatus == .notReady)
        r.d.closeSession(r.session); check(r.d.step == .lost)
        r.d.reset(); check(r.mem.live.isEmpty)

        r.dsp.hook = nil
        r.open()
        let n = r.load("echo")!
        r.dsp.mode = .silent
        check(r.echo(n) == nil && r.d.lastStatus == .timedOut && r.d.step == .invoke)
        r.d.reset(); check(r.mem.live.isEmpty)
    }

    static func mapping() {
        let r = Rig()
        check(r.d.allocateShared(bytes: 4096) == nil && r.d.map(dma(4096)) == nil && r.d.unmap(1) == .notReady)
        r.open()
        let base = r.mem.used
        let b = r.mem.allocate(bytes: 8192, alignment: 4096)!
        check(r.d.map(b.slice(8, 4096)!) == nil && r.d.map(b.slice(0, 100)!) == nil && r.d.map(dma(4096, at: 1 << 35)) == nil)
        let m = r.d.map(b, kind: .descriptor)!
        let seen = r.dsp.maps[Int(m.remote)]!
        check(seen.addr == b.device && seen.len == 8192 && seen.flags == 2 && seen.fd == Int(m.id))
        check(r.dsp.calls.last!.r(0, 16, 8) == Int(b.device))
        r.dsp.fail["1.11"] = remote(1)
        check(r.d.unmap(m.id) == .fault)
        r.dsp.fail = [:]
        check(r.d.unmap(m.id) == .success && r.dsp.maps.isEmpty && r.mem.live[b.device] != nil && r.d.unmap(m.id) == .invalidArgument)

        let s = r.d.mapShared(bytes: 5000)!
        check(s.buffer.cpu.count == 8192 && r.dsp.maps[Int(s.remote)]!.flags == 0 && r.d.unmap(s.id) == .success)
        r.dsp.fail["1.10"] = remote(2)
        check(r.d.mapShared(bytes: 4096) == nil && r.d.lastStatus == .exhausted && r.mem.used == base + 8192)
        r.dsp.fail = [:]
        let ids = (0..<48).map { _ in r.d.allocateShared(bytes: 1)!.id }
        check(r.d.allocateShared(bytes: 1) == nil && r.d.map(b) == nil && r.d.lastStatus == .exhausted)
        check(r.d.unmap(ids[3]) == .success)
        // Closing frees what the driver allocated and leaves the rest.
        check(r.d.map(b) != nil)
        r.d.closeSession(r.session)
        check(r.mem.used == (72 << 10) + 8192)
        r.mem.free(b); r.d.reset()
    }

    static func files() {
        let r = Rig()
        r.open()
        func f(_ m: Int, _ w: [Int], _ outs: [Int] = []) -> (Int32, [[UInt8]]) { r.ask(1, m, [i32s(w)], outs) }
        func v(_ m: Int, _ w: [Int], _ outs: [Int] = [4]) -> Int { let x = f(m, w, outs); check(x.0 == 0); return getLE(x.1[0], 0) }

        var x = r.ask(0, 0, ["apps_mem"], tail: [32], [8, 32])
        check(x.0 == 0 && x.1[0] == words(2, 0))
        x = r.ask(0, 0, ["apps_remotectl"], tail: [32], [8, 32])
        check(x.0 == 0 && x.1[0] == words(0, 0x2c) && text(x.1[1]) == "no such module")
        check(r.ask(0, 1, [words(2, 8)], [4, 8]).0 == 0 && r.ask(0, 1, [words(9, 8)], [4, 8]).0 == 0x3e && r.ask(0, 5, []).0 == 0x14)
        check(r.ask(42, 0, []).0 == 0x3e)
        check(r.ask(3, 0, ["hello"]).0 == 0 && r.ask(1, 15, ["world\n"]).0 == 0 && string(r.d.log) == "hello\nworld\n")
        check(r.ask(3, 0, [String(repeating: "x", count: 2000)]).0 == 0 && r.d.log.count == 1024)

        for p in ["notes.txt", "/dsp/notes.txt", "/dsp/cdsp/notes.txt", "file:///notes.txt", "./notes.txt"] {
            let o = r.fopen(p, "rb"); check(o.0 == 0 && f(3, [o.1]).0 == 0)
        }
        for p in ["/notes.txt", "/etc/passwd", "../notes.txt", "/dsp/../notes.txt", "a/notes.txt", "..", ""] { check(r.fopen(p).0 == 2, p) }
        check(r.fopen("notes.txt", "w").0 == 30 && r.fopen("notes.txt", "r+").0 == 30 && f(3, [5]).0 == 9)

        let fd = r.fopen("notes.txt").1
        check(v(10, [fd], [8]) == 8)
        x = f(4, [fd, 3], [8, 3]); check(x.1 == [words(3, 0), Array("one".utf8)])
        check(v(8, [fd]) == 3)
        x = f(6, [fd, 8], [4, 8]); check(x.1 == [w32(8), le64(3)])
        check(f(9, [fd, -2, 2]).0 == 0 && v(8, [fd]) == 6)
        check(f(9, [fd, -1, 1]).0 == 0 && v(8, [fd]) == 5)
        check(f(9, [fd, -9, 0]).0 == 22 && f(9, [fd, 0, 7]).0 == 22)
        check(r.ask(1, 7, [words(fd, 8), le64(4)]).0 == 0 && v(8, [fd]) == 4)
        check(r.ask(1, 7, [words(fd, 4), w32(4)]).0 == 9 && r.ask(1, 7, [words(fd, 8), le64(1 << 40)]).0 == 22)
        x = f(4, [fd, 10], [8, 10]); check(x.1[0] == words(4, 1) && Array(x.1[1][..<4]) == Array("two\n".utf8))
        check(v(20, [fd, 16], [4, 16]) == 1 && v(12, [fd]) == 1 && v(13, [fd]) == 0)
        check(f(14, [fd]).0 == 0 && v(12, [fd]) == 0 && f(11, [fd]).0 == 0)
        x = f(20, [fd, 16], [4, 16]); check(text(x.1[1]) == "one\n" && getLE(x.1[0], 0) == 0)
        x = f(20, [fd, 3], [4, 3]); check(text(x.1[1]) == "tw")
        check(f(2, [fd]).0 == 0 && f(23, [fd]).0 == 0 && f(9, [fd, 100, 0]).0 == 0 && v(4, [fd, 4], [8, 4]) == 0)
        check(f(3, [fd], [4]).0 == 0xe && f(8, [fd]).0 == 0xe && f(3, [fd]).0 == 0)

        x = r.ask(1, 16, ["ADSP_LIBRARY_PATH"], tail: [32], [4, 32])
        check(x.0 == 0 && getLE(x.1[0], 0) == 5 && text(x.1[1]) == "/dsp")
        check(r.ask(1, 16, ["HOME"], tail: [32], [4, 32]).0 == -1)
        x = r.ask(1, 21, [words(2, 2, 1), cstr("E"), cstr(";"), w32(16)], [6, 16])
        check(x.0 == 0 && x.1[0] == w32(1) + le16(5) && text(x.1[1]) == "/dsp")
        check(r.ask(1, 22, ["notes.txt"], [1]).1 == [[1]] && r.ask(1, 22, ["nope"], [1]).1 == [[0]])
        check(r.ask(1, 26, ["/dsp"], [8]).1 == [le64(1)] && r.ask(1, 26, ["/tmp"], [8]).0 == 2)
        check(getLE(f(28, [1, 0], [264]).1[0], 260) == 1 && f(27, [1, 0]).0 == 0 && f(27, [1, 0]).0 == 22)
        x = r.ask(1, 31, lead: [31], ["notes.txt"], [96])
        check(x.0 == 0 && getLE(x.1[0], 24) == 0o100444 && getLE(x.1[0], 40, 8) == 8)
        check(getLE(r.ask(1, 31, lead: [31], ["/dsp"], [96]).1[0], 24) == 0o40555)
        check(f(5, [1]).0 == 30 && f(32, [32]).0 == 30 && f(17, [1]).0 == 13 && f(25, [1]).0 == 0x14 && f(31, [3]).0 == 0x14)

        let all = (0..<16).map { _ in r.fopen("notes.txt").1 }
        check(r.fopen("notes.txt").0 == 24)
        for h in all { check(f(3, [h]).0 == 0) }

        // Malformed requests.
        check(r.raw(1, 0x0001_0000, [1, 2]) == 0xe && r.raw(1, 0x0001_0000, w32(100) + w32(0)) == 0xe)
        check(r.raw(1, 0x0000_0100, w32(-1)) == 0xe && r.raw(1, 0x0000_0010, []) == 0xe && r.raw(1, 0x0020_0000, []) == 0xe)
        check(r.raw(1, 0x0000_0200, words(0x7fff_0000, 0x7fff_0000)) == 0x4d)
        check(r.ask(1, 0, [words(50, 2), cstr("a"), cstr("r")], [4]).0 == 0xe)
        check(r.ask(1, 0, [words(1, 2), [65], cstr("r")], [4]).0 == 0xe)
        check(r.ask(1, 8, [w32(1)], [20 << 20]).0 == 0x68)

        // Requests and replies larger than the starting buffers.
        check(r.ask(1, 15, [String(repeating: "y", count: 40000)]).0 == 0 && r.dsp.calls.contains { $0.key == "7.7" })
        let big = r.fopen("fastrpc_shell_unsigned_3").1
        check(v(4, [big, 200_000], [8, 200_000]) == 5000)
        r.dsp.fail["7.7"] = 5
        check(r.ask(1, 15, [String(repeating: "y", count: 100_000)]).0 == 5)
        r.dsp.fail = [:]
        check(r.raw(1, 0x0f02_0000, [UInt8](repeating: 0, count: 17 << 20)) == 0x4d)

        // Listener errors.
        r.dsp.breakListener(46); r.d.poll()
        check(r.dsp.listenerSeen.last! == (0, -1) && r.fopen("notes.txt").0 == 0)
        r.dsp.breakListener(7); r.d.poll()
        check(r.dsp.listenerSeen.last!.1 == 7 && r.fopen("notes.txt").0 == 0)
        r.dsp.breakListener(remote(0xd))
        r.d.poll(); check(r.dsp.listener == nil && r.d.lastReverse.status == remote(0xd))
        r.close()
    }

    static func reverseMemory() {
        let r = Rig { $0.heapLimit = 1 << 20 }
        r.open()
        let base = r.mem.used
        func grow(_ flags: Int, _ n: UInt64) -> (Int32, [[UInt8]]) { r.ask(2, 2, [words(0, 0, flags, 0) + le64(0) + le64(n)], [16]) }
        func shrink(_ a: Int) -> Int32 { r.ask(2, 3, [le64(UInt64(a)) + le64(0)]).0 }

        var x = r.ask(2, 0, [words(0, 0, 0, 0, 10000)], [8])
        check(x.0 == 0 && getLE(x.1[0], 0) == 0)
        let a = getLE(x.1[0], 4)
        check(r.dsp.maps[a]!.len == 12288 && r.dsp.calls.contains { $0.key == "1.4" && $0.r(0, 8, 8) == 0 })
        check(r.d.unmap(UInt32(a)) == .invalidArgument)
        check(r.ask(2, 1, [words(a, 12288)]).0 == 0 && r.mem.used == base && shrink(a) == 0x48)

        x = grow(0x10000, 8192)
        let fd = getLE(x.1[0], 8, 8), m = r.dsp.maps.values.first { $0.fd == fd }!
        check(m.flags == 3 && UInt64(getLE(x.1[0], 0, 8)) == m.addr)
        check(r.d.unmap(UInt32(fd)) == .invalidArgument && r.ask(1, 35, [words(35, fd)]).0 == 0x4f)
        check(grow(0, 1 << 20).0 == 0x68 && grow(4, 4096).0 == 0x14 && grow(0, 0).0 == 0xe && grow(0, 1 << 40).0 == 0xe)
        r.dsp.fail["1.11"] = 1
        check(shrink(fd) == 1 && r.mem.used == base + 8192)
        r.dsp.fail = ["1.4": 1]
        check(grow(0, 4096).0 == 1 && r.mem.used == base + 8192)
        r.dsp.fail = [:]
        check(shrink(fd) == 0 && r.mem.used == base)
        check(r.ask(2, 2, [w32(0)], [16]).0 == 0xe && r.ask(2, 9, []).0 == 0x14)

        x = r.ask(1, 34, lead: [34], ["notes.txt", "r"], [8])
        let file = getLE(x.1[0], 0)
        check(getLE(x.1[0], 4) == 8 && r.mem.read(r.dsp.maps.values.first!.addr, 4) == Array("one\n".utf8))
        check(shrink(file) == 0x48 && r.ask(1, 35, [words(35, file)]).0 == 0 && r.mem.used == base)
        check(r.ask(1, 34, lead: [34], ["notes.txt", "w"], [8]).0 == 30 && r.ask(1, 34, lead: [34], ["zz", "r"], [8]).0 == 2)
        r.store.files["qcom/glymur/cdsp/empty"] = keep([UInt8]())
        check(r.ask(1, 34, lead: [34], ["empty", "r"], [8]).0 == 22)
        check(grow(0, 4096).0 == 0)
        r.close()
    }

    // MARK: Engine

    static func engine() {
        let g = classifier(), io = IO(g, [sample]), want = both(g, [sample])
        let r = Rig()
        var e = makeEngine(r, io.table)
        check(e.capabilities.supportsInt8 && !e.isRunning)
        check(e.load(graph: keep([1, 2])) == nil && e.lastError.error == .header && r.dsp.calls.isEmpty)
        let id = e.load(graph: keep(g))!
        check(e.isRunning && e.step == .ready && e.features == 1 && r.dsp.loaded == module.image)
        check(e.inputCount(id) == 1 && e.outputCount(id) == 4 && e.shape(id, output: false, index: 0) == shape(.int8, [3, 6]))
        let f = io.run(&e, id)!
        check(e.isComplete(f) && io.results == want)
        var bad = io; bad.ins = []
        check(bad.run(&e, id) == nil && e.lastStatus == .invalidArgument)

        // A graph with empty input and scratch regions.
        let c = graph(2, 1) { g in g.tensor(.output, .int32, 2); g.tensor(.constant, .int32, 2, data: keep(i32s([7, -7]))); g.copy(0, 1) }!
        let cio = IO(c, [])
        e.buffers = cio.table
        let cid = e.load(graph: keep(c))!
        check(cio.run(&e, cid) != nil && ints(cio.results[0], .int32) == [7, -7])
        e.unload(cid); check(cio.run(&e, cid) == nil)
        e.buffers = io.table

        let calls = module.power(1), gone = module.power(2)
        for (h, corner, lat) in [(ComputePowerHint.burst, 255, 100), (.efficient, 2, 10000), (.sustained, 6, 100), (.balanced, 4, 1000)] {
            check(e.setPowerHint(h) == .success && e.powerHint == h && module.power(0, 0) == 12 && module.power(0, 20) == corner)
            check(r.dsp.latency == lat && module.power(0, 40) == corner)
        }
        check(module.power(1) == calls + 5)
        module.power(3, 1)
        check(e.setPowerHint(.burst) == .success && module.power(0, 0) == 7 && module.power(0, 20) == 255)
        module.power(4, 9)
        check(e.setPowerHint(.efficient) == .fault && e.lastCode == 9 && e.powerHint == .burst && e.step == .power)
        module.power(3, 0); module.power(4, 0)

        // Graphs survive a restart of the session.
        e.stop()
        check(!e.isRunning && r.dsp.client == 0 && module.power(2) == gone + 1)
        io.outMem.forEach { Bytes.zero($0) }
        check(io.run(&e, id) != nil && io.results == want)
        e.stop(); e.calls.reset(); check(r.mem.live.isEmpty)

        // Shared storage and the descriptor-based loader.
        let s = Rig(); s.dsp.useFD = true
        s.open()
        let st = s.d.allocateShared(bytes: 1 << 16)!, wk = s.d.allocateShared(bytes: 1 << 16)!
        var z = makeEngine(s, io.table, storage: st.buffer, work: wk.buffer, session: s.session)
        let zid = z.load(graph: keep(g))!
        io.outMem.forEach { Bytes.zero($0) }
        check(io.run(&z, zid) != nil && io.results == want && s.dsp.loaded == module.image)
        let seen = s.dsp.calls.last!.addresses
        check(seen[0] == st.buffer.device && seen[1] == wk.buffer.device && seen[3] > seen[2])
        z.stop()
        check(s.dsp.client != 0 && s.dsp.handles.isEmpty && io.run(&z, zid) != nil)
        z.calls.closeSession(s.session); z.calls.reset(); check(s.mem.live.isEmpty)
    }

    static func engineFailures() {
        let g = classifier(), io = IO(g, [sample])
        func fresh() -> (Rig, Engine) { let r = Rig(); return (r, makeEngine(r, io.table)) }
        func refused(_ r: Rig, _ e: inout Engine, _ s: DriverStatus, _ at: HexagonNeuralStep, line: UInt = #line) {
            check(e.load(graph: keep(g)) == nil && e.lastStatus == s && e.step == at && !e.isRunning, "\(e.lastStatus) \(e.step)", line: line)
            check(r.dsp.client == 0, line: line)
            e.calls.reset(); check(r.mem.live.isEmpty, line: line)
        }
        var (r, e) = fresh()
        r.store.files = [:]; refused(r, &e, .notReady, .session)
        (r, e) = fresh(); r.store.files["qcom/glymur/cdsp/libswiftos_neural_skel.so"] = nil; refused(r, &e, .notReady, .module)
        (r, e) = fresh(); r.dsp.fail["200.2"] = remote(0x14); refused(r, &e, .unsupported, .handshake)
        (r, e) = fresh(); r.dsp.tamper = { $0.put(0, words(0x414e_5753, 2, 1, 128, 128)); return 0 }; refused(r, &e, .unsupported, .handshake)
        (r, e) = fresh(); r.dsp.tamper = { $0.put(0, words(0x414e_5753, 1, 1, 8, 128)); return 0 }; refused(r, &e, .unsupported, .handshake)

        (r, e) = fresh()
        r.dsp.tamper = { c in guard c.method == 3 else { return nil }; c.put(1, words(9, 4)); return 0 }
        check(e.load(graph: keep(g)) == nil && e.lastError == (.shape, 4) && e.step == .check)
        r.dsp.fail["200.3"] = remote(2)
        check(e.load(graph: keep(g)) == nil && e.lastStatus == .exhausted && e.lastCode == remote(2))
        r.dsp.fail = [:]; r.dsp.tamper = nil
        let id = e.load(graph: keep(g))!
        io.outMem.forEach { Bytes.zero($0) }
        let blank = io.results
        r.dsp.fail["200.4"] = remote(1)
        check(io.run(&e, id) == nil && e.lastStatus == .fault && e.step == .run && io.results == blank)
        r.dsp.fail["200.5"] = remote(1)
        check(e.setPowerHint(.burst) == .fault && e.powerHint == .balanced)
        r.dsp.fail = [:]; r.dsp.mode = .silent
        check(io.run(&e, id) == nil && e.lastStatus == .timedOut)
        e.stop(); e.calls.reset(); r.dsp.mode = .v1
        check(io.run(&e, id) != nil)
        e.stop(); e.calls.reset()

        // Without the power service only the latency target applies.
        (r, e) = fresh()
        r.dsp.tamper = { c in guard c.method == 2 else { return nil }; c.put(0, words(0x414e_5753, 1, 1, 128, 128, 0)); return 0 }
        check(e.setPowerHint(.burst) == .success && r.dsp.latency == 100 && !r.dsp.calls.contains { $0.key == "200.5" })
        r.dsp.fail["4.6"] = remote(0x14)
        check(e.setPowerHint(.efficient) == .unsupported && e.powerHint == .burst)
        e.stop(); e.calls.reset()

        var small = makeEngine(r, io.table, work: dma(32, at: 0))
        check(small.load(graph: keep(g)) == nil && small.lastStatus == .exhausted && !small.isRunning)
        var none = arena(16)
        check(Engine(calls: r.d, buffers: io.table, storage: dma(64), workspace: dma(64), tables: &none) == nil)
    }

    // MARK: Boot

    static func profiles() {
        func p(_ n: String) -> HexagonBootProfile { HexagonBootProfile(compatible: keep("qcom,glymur-\(n)-pas"))! }
        func domains(_ p: HexagonBootProfile) -> [String] { (0..<p.domainCount).map { string(p.domain($0)) } }
        let a = p("adsp"), c = p("cdsp"), s = p("soccp")
        check(a.ids.image == 1 && a.ids.deviceTree == 0x24 && a.ids.crashItem == 423 && a.controlInstance == 0x14 && domains(a) == ["lcx", "lmx"])
        check(c.ids.image == 18 && c.ids.deviceTree == 0x25 && c.ids.crashItem == 601 && c.controlInstance == 0x17 && domains(c) == ["cx", "mxc", "nsp"])
        check(s.ids.image == 51 && s.ids.deviceTree == 0x41 && s.controlInstance == 0 && !s.reportsLoad && domains(s) == ["cx", "mx"])
        check(string(a.loadMessage(false, into: bytes(64))) == "{class: image, res: load_state, name: adsp, val: off}")
        check(HexagonBootProfile(compatible: keep("qcom,glymur-wpss-pas")) == nil)
        check(Boot.scratchBytes(direct: false) == 0x8000 && Boot.scratchBytes(direct: true) == 0xd000)

        let r = BootRig()
        func image() -> HexagonBootImage? { HexagonBootImage(store: r.store, remote: r.remote, profile: c) }
        r.store.files["qcom/glymur/cdsp.mbn"] = r.firmware
        r.store.files["qcom/glymur/cdsp_dtb.mbn"] = r.store.files["fw/cdsp_dtbs.elf"]
        r.store.files["fw/cdsp_dtbs.elf"] = nil
        check(image() == nil)
        r.store.files["fw/cdsp.mbn"] = nil
        check(image() == nil, "a named image has no fallback")
        r.remote.firmware = GraphText(); r.remote.treeFirmware = GraphText()
        check(image()!.tree != nil)
        r.remote.treeMemory = MMIORange(); check(image()!.tree == nil)
        r.remote.prestarted = true; check(image()!.firmware.count == 0)
        let img = image()!
        func make(_ scratch: DMABuffer, _ meta: DMABuffer? = nil) -> Boot? {
            Boot(remote: r.remote, profile: c, image: img, monitor: QualcommSecureMonitor(conduit: r.w), host: r.host(),
                 clock: r.clock, memory: r.smem, region: r.region, treeMemory: nil, scratch: scratch, direct: true, metadata: meta)
        }
        check(make(dma(0x8000)) == nil && make(r.w.scratch) != nil)
        let table = dma(0x5000, at: 0xb000_0000), apart = make(table, dma(0x8000, at: 0xc000_0000))
        check(apart?.options.resourceTable?.physical == 0xb000_0000)
        check(apart?.options.resourceTable?.length == 0x5000 && make(table, dma(0x4000)) == nil && make(dma(0x4000), dma(0x8000)) == nil)
        r.remote.stateOut = 0; check(make(r.w.scratch) == nil)

        check(HexagonAddressSpace(iommu: r.iommu, stream: 0, mask: 0x1f) == nil)
        var sp = HexagonAddressSpace(iommu: r.iommu, stream: 0x2401, mask: 0x440)!
        check(sp.map(device: 0, physical: 0, length: 4096, access: .readWrite) == .notReady && sp.open() == .success)
        check(Set(r.iommu.streams.keys) == [0x2001, 0x2041, 0x2401, 0x2441])
        sp.close(); check(r.clean)
    }

    static func boot() {
        let r = BootRig()
        var p = r.boot()
        check(p.boot(r.firmware) == .success && p.state == .running && p.platform.step == .running)
        check(r.w.log == ["init 37", "loaded", "auth 37", "init 18", "auth 18"])
        check(r.told == ["{class: image, res: load_state, name: cdsp, val: on}"])
        check(r.res.log == ["domain cx on", "domain mxc on", "domain nsp on", "clock xo on",
                            "clock xo off", "domain nsp off", "domain mxc off", "domain cx off"])
        check(r.clean && r.region.cpu[7] == 8 && r.treeMem.cpu[0] == 1)
        check(!p.poll())
        r.locks[0x3000] = 6
        check(p.shutdown() == .success && p.lastSignal == .stopAcknowledged && r.stopBit == 0 && r.locks[0x3000] == 0)
        check(r.w.log.suffix(3) == ["off 18", "off 37", "unloaded"] && p.platform.step == .stopped)

        // Crash, recovery, and the reason left behind.
        check(p.boot(r.firmware) == .success && p.platform.crashReason() == nil)
        check(r.smem.allocate(601, host: 5, size: 16) == .success)
        r.smem.writableItem(601, host: 5)!.copyBytes(from: cstr("oops"))
        r.appear(7)
        check(p.poll() && p.state == .offline && p.lastSignal == .fatal && string(p.platform.crashReason()!) == "oops")
        check(p.boot(r.firmware) == .success)
        r.dog.pointee = true
        check(p.poll() && p.lastSignal == .watchdog && p.crashes == 2)

        // After an orderly shutdown over QRTR no stop request is needed.
        check(p.boot(r.firmware) == .success && !p.platform.shutdownAcknowledged)
        r.appear(0x86)
        check(p.platform.shutdownAcknowledged && p.shutdown() == .success && r.peer!.value(0) == 0x86)

        // Failures leave nothing behind.
        for (k, at) in [("init 37", HexagonBootStep.treeMetadata), ("auth 37", .treeStart), ("init 18", .metadata), ("auth 18", .start)] {
            r.w.deny = [k]
            check(p.boot(r.firmware) == .denied && p.state == .offline && p.platform.step == at && r.clean)
            check(r.res.log.last!.hasSuffix("off") && r.told.count % 2 == 0)
        }
        r.w.deny = []
        r.res.failing = ["mxc"]
        check(p.boot(r.firmware) == .fault && string(p.platform.host.failed) == "mxc" && r.res.log.last == "domain cx off" && r.clean)
        r.res.failing = ["xo"]; check(p.boot(r.firmware) == .fault && string(p.platform.host.failed) == "xo" && r.clean)
        r.res.failing = []
        r.w.failVote = 2; check(p.boot(r.firmware) == .fault && string(p.platform.host.failed) == "interconnect" && r.clean)
        r.w.failVote = nil
        r.bootWord = 1; check(p.boot(r.firmware) == .fault && p.lastSignal == .fatal)
        r.bootWord = 2; check(p.boot(r.firmware) == .timedOut && p.state == .offline)
        let ring = r.w.onRing; r.w.onRing = nil
        check(p.boot(r.firmware) == .timedOut && p.platform.step == .loadState && string(p.platform.host.failed) == "qmp")
        r.w.onRing = ring

        // The original order, and a relocatable image.
        let o = BootRig()
        o.store.files["fw/cdsp.mbn"] = keep(mbn(at: 0x1000, relocatable: true))
        var q = o.boot(); q.platform.options.treeFirst = false
        check(q.boot(o.firmware) == .success && o.w.log == ["init 37", "loaded", "init 18", "mem 18", "auth 37", "auth 18"])
        q.platform.host.watchdogFired = true
        check(q.poll() && q.lastSignal == .watchdog)
    }

    static func bootFixes() {
        // Signals left by an earlier run are ignored.
        let r = BootRig()
        r.appear(1); r.bootWord = nil
        var p = r.boot()
        check(p.boot(r.firmware) == .timedOut && p.lastSignal == nil)
        r.appear(6); check(p.boot(r.firmware) == .timedOut)
        // A restart flag makes the same word fresh.
        let item = r.smem.writableItem(94, host: 5)!
        r.w.onAuth = { item[16] ^= 1 }
        check(p.boot(r.firmware) == .success)
        check(p.shutdown() == .success)
        item[16] ^= 1; r.w.onAuth = nil
        check(p.boot(r.firmware) == .timedOut, "a flag raised before boot proves nothing")
        // A stale acknowledgment does not end a stop.
        r.w.onAuth = { item[16] ^= 1; r.appear(0xe) }
        check(p.boot(r.firmware) == .success)
        r.w.onRing = { c in if c == 0 { r.qmp[0x200] = 0 } }
        check(p.shutdown() == .success && p.lastSignal == nil)

        // Attaching holds no votes and cannot stop the processor.
        let a = BootRig()
        var q = a.boot()
        check(q.attach() == .notReady && q.platform.step == .adopting)
        a.appear(4); check(q.attach() == .notReady)
        a.appear(3); check(q.attach() == .fault)
        a.appear(6)
        check(q.attach() == .success && q.attached && a.res.log.isEmpty && a.clean && !q.poll())
        check(q.shutdown() == .denied)
        a.appear(7)
        check(!q.poll() && q.state == .crashed && q.clear() == .denied && a.w.log.isEmpty)

        // A tree that will not stop blocks another boot until it does.
        let c = BootRig()
        var t = c.boot()
        c.w.deny = ["auth 18", "off 37"]
        check(t.boot(c.firmware) == .denied && t.state == .crashed && t.platform.holdsImage)
        check(t.boot(c.firmware) == .busy && t.clear() == .denied && c.told.count == 1)
        c.w.deny = []
        check(t.clear() == .success && t.state == .offline && c.told.count == 2 && t.clear() == .notReady)
        check(t.boot(c.firmware) == .success)
        c.w.deny = ["off 18"]
        check(t.shutdown() == .denied && t.state == .crashed)
        c.w.deny = []
        check(t.clear() == .success && c.w.log.suffix(2) == ["off 18", "unloaded"])
    }

    static func directBoot() {
        let r = BootRig()
        r.w.table = resourceTable([(1, 0x1000_0000, 0x2000_0000, 0x2000, 1), (0, 0x3000_0000, 0, 0x1000, 0), (128, 0, 0, 0, 0)])
        var p = r.boot(direct: true, pool: MMIORange(base: 0xc000_0000, length: 0x2000))
        r.w.deny = ["unshare a0000000"]
        check(p.boot(r.firmware) == .success && r.w.bridges.isEmpty && p.platform.mappedCount == 4)
        check(Array(r.w.log.prefix(10)) == ["share a0008000", "table 18", "share a0004000", "init 37", "loaded",
                                            "share 91900000", "auth 37", "unshare 91900000", "share a0000000", "init 18"])
        let d = r.iommu.streams[0x2400]!
        check(r.iommu.streams[0x2000] == d && r.iommu.translate(d, 0x1000_1000) == 0x2000_1000 && r.iommu.translate(d, 0x3000_0000) == 0xc000_0000)
        check(r.iommu.translate(d, 0x8d90_0000) == 0x8d90_0000 && r.iommu.translate(d, 0x9190_0000) == 0x9190_0000)
        check(p.shutdown() == .success && r.clean)

        func fails(_ s: DriverStatus, _ at: HexagonBootStep, line: UInt = #line) {
            let got = p.boot(r.firmware)
            check(got == s && p.platform.step == at && r.clean && p.state == .offline, "\(got) \(p.platform.step)", line: line)
        }
        for (k, at) in [("share a0008000", HexagonBootStep.resourceTable), ("share a0004000", .treeMetadata), ("share 91900000", .treeStart),
                        ("auth 37", .treeStart), ("share a0000000", .metadata), ("share 8d900000", .start), ("auth 18", .start)] {
            r.w.deny = [k]; fails(.denied, at)
        }
        r.w.deny = []
        r.w.tableError = (UInt64(bitPattern: -2), 20, 0x9000); fails(.exhausted, .resourceTable)
        check(p.platform.tableDetail == 0x9000)
        r.w.tableError = (UInt64.max, 0, 0); fails(.unsupported, .resourceTable)
        r.w.tableError = (0, 0, 0x8000); fails(.fault, .resourceTable)
        r.w.tableError = nil
        let good = (type: 1, da: 0x1000_0000, pa: 0x2000_0000, len: 0x1000, flags: 3)
        func table(_ s: DriverStatus, _ t: [UInt8], line: UInt = #line) { r.w.table = t; fails(s, .resources, line: line) }
        table(.fault, [1, 2, 3])
        table(.fault, words(1, 1000, 0, 0))
        table(.fault, words(1, 1, 0, 0, 4))
        table(.fault, words(1, 1, 0, 0, 20, 1, 0))
        var t = resourceTable([good]); putLE(&t, 40, 1); table(.fault, t)
        table(.unsupported, resourceTable([good, (1, 0xffff_ffff, 0, 0x1000, 0)]))
        table(.unsupported, resourceTable([(1, 0x1000, 0x1000, 0, 0)]))
        table(.unsupported, resourceTable([(1, 0x1000, 0x1008, 0x1000, 0)]))
        table(.exhausted, resourceTable([(0, 0x1000, 0, 0x2000, 0), (0, 0x8000, 0, 0x1000, 0)]))
        table(.exhausted, resourceTable((0..<33).map { (1, 0x1000 * ($0 + 1), 0x1000, 0x1000, 0) }))
        var store = arena()
        p.platform.options.mapStorage = store.table(UInt64.self, 400)
        r.w.table = resourceTable((0..<200).map { (1, 0x1000 * ($0 + 1), 0x1000, 0x1000, 0x13) })
        check(p.boot(r.firmware) == .success && p.platform.mappedCount == 202 && p.shutdown() == .success && r.clean)
        r.w.table = []
        check(p.boot(r.firmware) == .success && p.platform.mappedCount == 2 && p.shutdown() == .success && r.clean)
        p.platform.host.link.space = nil
        fails(.unsupported, .addressSpace)
    }

    // MARK: QRTR services

    static func mapper() {
        typealias M = HexagonDomainMapper<MockChannel>
        let ch = MockChannel(); var a = arena()
        let link = box(QRTRLink(link: ch, arena: &a)!)
        var small = arena(M.arenaBytes), tiny = arena(100)
        check(M(link: link, soc: keep("acme,soc"), arena: &small) == nil && M(link: link, arena: &tiny) == nil)
        var m = M(link: link, arena: &small)!
        check(m.poll() == 0 && m.start() == .success && m.start() == .success)
        let port = Int(m.port!)
        ch.inbox = [ctl(2)]; m.poll(); m.poll()
        check(payload(ch.sent.last!) == words(4, 0x40, 0x101, 1, port))

        func send(_ body: [UInt8], from: Int = 50) { ch.inbox.append(qrtr(1, from: from, to: port, body)) }
        func ask(_ id: Int, _ body: [UInt8]) -> [UInt8] {
            ch.sent = []
            send(qmi(0, 0x55, id, body))
            check(m.poll() == 1 && getLE(ch.sent[0], 28) == 50)
            ch.inbox.append(qrtr(7, from: 50, to: port, words(7, 10, 50, 0, 0))); link.pointee.pump()
            let r = payload(ch.sent[0])
            check(Array(r[..<5]) == [2] + le16(0x55) + le16(id))
            return Array(r[7...])
        }
        func s(_ t: String) -> [UInt8] { Array(t.utf8) }
        func entry(_ n: String, _ i: Int) -> [UInt8] { [UInt8(n.utf8.count)] + s(n) + w32(i) + [0] + w32(0) }
        let ok = tlv(2, w32(0))
        func head(_ n: Int) -> [UInt8] { ok + tlv(0x10, le16(n)) + tlv(0x11, le16(1)) }
        func error(_ e: Int) -> [UInt8] { tlv(2, le16(1) + le16(e)) }

        check(ask(0x21, tlv(1, s("avs/audio"))) == head(1) + tlv(0x12, [1] + entry("msm/adsp/audio_pd", 74)))
        check(ask(0x21, tlv(1, s("tms/servreg")) + tlv(0x10, w32(2))) == head(4) + tlv(0x12, [2] + entry("msm/adsp/sensor_pd", 74) + entry("msm/cdsp/root_pd", 76)))
        check(ask(0x21, tlv(1, s("tms/servreg")) + tlv(0x10, w32(-1))) == head(4) + tlv(0x12, [0]))
        check(ask(0x21, tlv(1, s("gps/x"))) == head(0) && m.misses == 1 && m.lookups == 4)
        check(ask(0x21, []) == error(1) && ask(0x21, tlv(1, [UInt8](repeating: 65, count: 65))) == error(1))
        check(ask(0x21, tlv(1, s("a")) + tlv(0x10, [1])) == error(1) && ask(0x30, []) == error(94))
        check(ask(0x24, tlv(1, s("msm/cdsp/root_pd")) + tlv(2, s("boom"))) == ok && m.failures == 1)
        check(string(m.lastFailure.domain) == "msm/cdsp/root_pd" && string(m.lastFailure.reason) == "boom")
        check(ask(0x24, tlv(1, s("x"))) == error(1))
        send([1, 2]); send(qmi(2, 1, 0x21)); send([UInt8](repeating: 0, count: 600))
        check(m.poll() == 0 && m.rejected == 7)

        let long: StaticString = "0123456789012345678901234567890123456789012345678901234567890123"
        check(m.add(HexagonDomain(long, instance: 1)) && !m.add(HexagonDomain(long, instance: 2)))
        check(!m.add(HexagonDomain("", instance: 1)))
        let more: [StaticString] = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"]
        check(more.filter { m.add(HexagonDomain($0, instance: 9)) }.count == 11)
        check(ask(0x21, tlv(1, s("tms/servreg"))).prefix(12) == head(16).prefix(12))

        // A reply held back by flow control still reaches its caller.
        ch.sent = []
        for i in 0..<11 { send(qmi(0, i, 0x30), from: 110) }
        check(m.poll() == 8 && m.poll() == 2 && m.lastStatus == .busy && m.poll() == 0)
        ch.inbox.append(qrtr(7, from: 110, to: port, words(7, 10, 110, 0, 0)))
        check(m.poll() == 1 && getLE(ch.sent.last!, 28) == 110 && m.lastStatus == .success)
        m.stop(); check(m.port == nil && getLE(ch.sent[ch.sent.count - 2], 4) == 5)

        var x = M(link: link, soc: keep("qcom,x1e80100"), arena: &a)!
        check(!x.add(HexagonDomain("msm/adsp/charger_pd", instance: 74)))
        var full = QRTRLink(link: MockChannel(), arena: &a, services: 1)!
        _ = full.publish(1, version: 1, instance: 1)
        var y = M(link: box(full), arena: &a)!
        check(y.start() == .exhausted)
    }

    static func control() {
        typealias C = HexagonSubsystemControl<MockChannel, MockClock>
        let ch = MockChannel(), clock = MockClock(); clock.step = 200_000
        var a = arena(), tiny = arena(100)
        let link = box(QRTRLink(link: ch, arena: &a)!)
        let cdsp = HexagonBootProfile(compatible: keep("qcom,glymur-cdsp-pas"))!
        let soccp = HexagonBootProfile(compatible: keep("qcom,glymur-soccp-pas"))!
        check(C(link: link, clock: clock, profile: soccp, arena: &a) == nil && C(link: link, clock: clock, profile: cdsp, arena: &tiny) == nil)
        var c = C(link: link, clock: clock, profile: cdsp, arena: &a)!
        check(c.shutdown() == .notReady)
        var seen: [[UInt8]] = [], result: [UInt8]? = w32(0)
        ch.reply = { p in
            guard getLE(p, 4) == 1 else { return [] }
            let q = payload(p); seen.append(q)
            guard let result else { return [] }
            return [qrtr(1, from: getLE(p, 28), to: getLE(p, 12), qmi(2, getLE(q, 1, 2), getLE(q, 3, 2), tlv(2, result)))]
        }
        ch.inbox = [ctl(2), ctl(4, 0x2b, 0x1402, 10, 20), ctl(4, 0x2b, 0x1701, 10, 30)]
        check(c.shutdown() == .success && seen == [qmi(0, 1, 0x21)])
        check(c.notify(.audio, .beforeShutdown) == .unsupported)
        ch.inbox = [ctl(5, 0x2b, 0x1701, 10, 30), ctl(4, 0x2b, 0x1702, 10, 31)]
        check(c.notify(.audio, .beforeShutdown) == .success)
        check(seen[1] == qmi(0, 1, 0x23, tlv(1, [4] + Array("adsp".utf8)) + tlv(2, w32(2)) + tlv(0x10, w32(0))))
        result = le16(1) + le16(0x30)
        check(c.shutdown() == .denied && c.lastError == 0x30)
        result = nil
        check(c.shutdown() == .timedOut)
    }
}
