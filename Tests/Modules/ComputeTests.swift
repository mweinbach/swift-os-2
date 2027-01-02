import SwiftOSDriverCore

// MARK: - Helpers

func list<T>(_ a: [T]) -> UnsafeBufferPointer<T> {
    let b = UnsafeMutableBufferPointer<T>.allocate(capacity: max(a.count, 1))
    _ = b.initialize(from: a)
    return UnsafeBufferPointer(start: b.baseAddress, count: a.count)
}

func table<T>(_ n: Int, _ fill: T) -> UnsafeMutableBufferPointer<T> {
    let b: UnsafeMutableBufferPointer<T> = storage(n)
    b.initialize(repeating: fill)
    return b
}

func filled(_ n: Int, _ v: UInt8, at physical: UInt64 = 0x8000_0000) -> DMABuffer {
    let d = dma(n, at: physical)
    d.cpu.initializeMemory(as: UInt8.self, repeating: v)
    return d
}

let caps = AcceleratorCapabilities(supportsInt8: true, supportsFloat16: true, supportsBFloat16: false,
                                   maximumBufferBytes: 1 << 16, queueCount: 4)

func shape(_ e: TensorElement, _ d: [UInt32]) -> TensorShape? { TensorShape(e, list(d)) }

// MARK: - Compute mocks

final class MockEngine: ComputeBackend {
    var info = ComputeEngineInfo(kind: .gpu, vendor: .qualcomm, model: 0x4407_0001, addressBits: 48,
                                 aperture: MMIORange(base: 0x10_0000, length: 0x10_0000),
                                 maximumQueues: 3, maximumContexts: 3, capabilities: caps)
    var log: [String] = []
    var powerStatus = DriverStatus.success, mapStatus = DriverStatus.success, unmapStatus = DriverStatus.success
    var submitStatus = DriverStatus.success, recoverStatus = DriverStatus.success
    var refuseContext = false
    var nextContext: UInt32 = 100
    var maps: [UInt32: [UInt64: UInt64]] = [:]
    var submitted: [ComputeSubmission] = []
    var done: [UInt16: UInt64] = [:]
    var fault = ComputeFault.none
    func powerUp() -> DriverStatus { log.append("up"); return powerStatus }
    func powerDown() -> DriverStatus { log.append("down"); return .success }
    func createContext() -> UInt32? { nextContext += refuseContext ? 0 : 1; return refuseContext ? nil : nextContext }
    func destroyContext(_ c: UInt32) { log.append("destroy \(c)") }
    func map(context: UInt32, address: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        if mapStatus == .success { maps[context, default: [:]][address] = physical }; return mapStatus
    }
    func unmap(context: UInt32, address: UInt64, length: UInt64) -> DriverStatus {
        if unmapStatus == .success { maps[context]?[address] = nil }; return unmapStatus
    }
    func submit(_ s: ComputeSubmission) -> DriverStatus { if submitStatus == .success { submitted.append(s) }; return submitStatus }
    func completed(queue: UInt16) -> UInt64 { done[queue] ?? 0 }
    func takeFault() -> ComputeFault { defer { fault = .none }; return fault }
    func recover() -> DriverStatus { log.append("recover"); return recoverStatus }
}

func makeDevice(_ e: MockEngine) -> ComputeDevice<MockEngine> {
    ComputeDevice(backend: e, contexts: storage(8), buffers: storage(8), queues: storage(8), hangTimeout: 1000)
}

struct MockNPU: NeuralEngine {
    var capabilities = caps
    var ins: [TensorShape] = []
    var outs: [TensorShape] = []
    var hideShapes = false
    mutating func load(graph: UnsafeRawBufferPointer) -> UInt32? { 1 }
    mutating func unload(_ graph: UInt32) {}
    func inputCount(_ graph: UInt32) -> Int { ins.count }
    func outputCount(_ graph: UInt32) -> Int { outs.count }
    func shape(_ graph: UInt32, output: Bool, index: Int) -> TensorShape? { hideShapes ? nil : (output ? outs : ins)[index] }
    mutating func execute(_ graph: UInt32, inputs: UnsafeBufferPointer<TensorBinding>,
                          outputs: UnsafeBufferPointer<TensorBinding>) -> UInt64? { 1 }
    mutating func isComplete(_ fence: UInt64) -> Bool { true }
    mutating func setPowerHint(_ hint: ComputePowerHint) -> DriverStatus { .success }
}

// MARK: - Firmware builder

struct Seg {
    var type = 1, flags = 5
    var at: UInt64 = 0
    var data: [UInt8] = []
    var mem: Int? = nil, offset: UInt64? = nil
}

let hashData: [UInt8] = [0xde, 0xad, 0xbe, 0xef, 1, 2, 3, 4]

/// Builds an ELF whose segments follow the header table, each padded to 16.
func elf(_ segs: [Seg], wide: Bool = false, machine: Int = 164, entry: UInt64 = 0x1234) -> [UInt8] {
    let head = wide ? 64 : 52, stride = wide ? 56 : 32
    var out = [UInt8](repeating: 0, count: head + stride * segs.count)
    out.replaceSubrange(0..<7, with: [0x7f, 0x45, 0x4c, 0x46, wide ? 2 : 1, 1, 1])
    putLE(&out, 16, 2, 2); putLE(&out, 18, machine, 2); putLE(&out, 20, 1)
    let w = wide ? 8 : 4
    out.replaceSubrange(24..<(24 + w), with: le(entry, w))
    putLE(&out, 24 + w, head, w)
    putLE(&out, wide ? 54 : 42, stride, 2); putLE(&out, wide ? 56 : 44, segs.count, 2)
    var body: [UInt8] = []
    for (i, s) in segs.enumerated() {
        while (out.count + body.count) % 16 != 0 { body.append(0) }
        let off = s.offset ?? UInt64(out.count + body.count)
        body += s.data
        let o = head + i * stride
        let mem = UInt64(s.mem ?? s.data.count), file = UInt64(s.data.count)
        let fields: [(Int, Int, UInt64)] = wide
            ? [(0, 4, UInt64(s.type)), (4, 4, UInt64(s.flags)), (8, 8, off), (16, 8, s.at ^ 0x4000_0000), (24, 8, s.at), (32, 8, file), (40, 8, mem)]
            : [(0, 4, UInt64(s.type)), (4, 4, off), (8, 4, s.at ^ 0x4000_0000), (12, 4, s.at), (16, 4, file), (20, 4, mem), (24, 4, UInt64(s.flags))]
        for (f, n, v) in fields { out.replaceSubrange((o + f)..<(o + f + n), with: le(v, n)) }
    }
    return out + body
}

/// Qualcomm-style image: header segment, payload, hash table last.
func mbn(_ segs: [Seg], wide: Bool = false) -> [UInt8] {
    let head = (wide ? 64 : 52) + (wide ? 56 : 32) * (segs.count + 2)
    var img = elf([Seg(type: 0, flags: 0x0700_0000, offset: 0)] + segs + [Seg(type: 0, flags: 0x0200_0000, data: hashData)], wide: wide)
    putLE(&img, wide ? 64 + 32 : 52 + 16, head)
    return img
}

func firmware(at: UInt64 = 0x8000_0000, relocatable: Bool = false) -> [UInt8] {
    let r = relocatable ? 0x0800_0000 : 0
    return mbn([Seg(flags: 5 | r, at: at, data: [1, 2, 3, 4]), Seg(flags: 6 | r, at: at + 0x1000, data: [9, 8], mem: 0x100)])
}

final class MockPlatform: RemoteProcessorPlatform {
    var log: [String] = [], fail: [String: DriverStatus] = [:]
    var signals: [RemoteSignal] = [.ready, .handover]
    var waited: UInt32 = 0, onStart: (() -> Void)?
    func step(_ s: String) -> DriverStatus { log.append(s); return fail[s] ?? .success }
    func acquireResources() -> DriverStatus { step("acquire") }
    func releaseResources() { log.append("release") }
    func prepare(image: FirmwareELF) -> DriverStatus { step("prepare") }
    func start() -> DriverStatus { onStart?(); return step("start") }
    func stop() -> DriverStatus { step("stop") }
    func requestStop() -> DriverStatus { step("request") }
    func waitSignal(milliseconds: UInt32) -> RemoteSignal? {
        waited = milliseconds; log.append("wait")
        return signals.isEmpty ? nil : signals.removeFirst()
    }
}

// MARK: - Camera mocks

/// 100 MHz, 2000 clocks per line (20 us), 1000 lines: 50 frames per second.
func sensorMode(_ w: UInt32 = 640, _ h: UInt32 = 480, frame: UInt32 = 1000) -> SensorMode {
    SensorMode(width: w, height: h, lineLength: 2000, frameLength: frame, pixelClock: 100_000_000, lanes: 2, bits: 10)
}

final class MockI2C: I2CController {
    var log: [[UInt8]] = [], addresses: Set<UInt16> = []
    var reply: [UInt8] = [0x12, 0x34, 0x56, 0x78], failAt = -1
    func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        addresses.insert(address); log.append(Array(write))
        if log.count - 1 == failAt { return .fault }
        read.copyBytes(from: reply.prefix(read.count))
        return .success
    }
}

final class MockSensor: ImageSensor {
    var order = BayerOrder.grbg, maxGain: UInt32 = 4096
    var modes = [sensorMode(1280, 960), sensorMode(320, 240), sensorMode(640, 480)]
    var configured: SensorMode?, streaming = false, exposures: [SensorExposure] = []
    var configureStatus = DriverStatus.success, streamStatus = DriverStatus.success
    func mode(_ i: Int) -> SensorMode? { i < modes.count ? modes[i] : nil }
    func configure(_ m: SensorMode) -> DriverStatus { configured = m; return configureStatus }
    func setStreaming(_ on: Bool) -> DriverStatus {
        if on && streamStatus != .success { return streamStatus }
        streaming = on; return .success
    }
    func setExposure(_ e: SensorExposure) -> DriverStatus { exposures.append(e); return .success }
}

final class MockISP: ImageSignalProcessor {
    var order: BayerOrder?, output: ImageLayout?, applied: [ISPSettings] = []
    var queued: [Int] = [], frames: [CapturedFrame] = []
    var on = false, failSlot = -1
    var stopStatus = DriverStatus.success
    func configure(input: SensorMode, order: BayerOrder, output: ImageLayout) -> DriverStatus {
        self.order = order; self.output = output; return .success
    }
    func apply(_ s: ISPSettings) -> DriverStatus { applied.append(s); return .success }
    func enqueue(slot: Int, _ b: DMABuffer) -> DriverStatus {
        if slot == failSlot { return .exhausted }
        queued.append(slot); return .success
    }
    func dequeue() -> CapturedFrame? { frames.isEmpty ? nil : frames.removeFirst() }
    func start() -> DriverStatus { on = true; return .success }
    func stop() -> DriverStatus {
        if stopStatus == .success { on = false; queued = []; frames = [] }; return stopStatus
    }
    func push(_ slot: Int, _ seq: UInt64, _ s: ImageStatistics = ImageStatistics(luma: 460)) {
        queued.removeAll { $0 == slot }
        frames.append(CapturedFrame(slot: slot, sequence: seq, timestamp: seq &* 10, statistics: s))
    }
}

// MARK: - Qualcomm mocks

final class MockDSP: MessageChannel {
    let packet: DMABuffer
    var sent: [[UInt8]] = [], inbox: [[UInt8]] = [], before: [[UInt8]] = []
    var seen: [UInt8] = [], status: Int32? = 0, sendStatus = DriverStatus.success
    var fill: (offset: Int, bytes: [UInt8])?
    init(_ p: DMABuffer) { packet = p }
    func send(_ m: UnsafeRawBufferPointer) -> DriverStatus {
        guard sendStatus == .success else { return sendStatus }
        let a = Array(m)
        sent.append(a); seen = array(packet.cpu)
        if let f = fill { for (i, b) in f.bytes.enumerated() { packet.cpu[f.offset + i] = b } }
        inbox += before
        if let s = status { inbox.append(Array(a[8..<16]) + le32(Int(UInt32(bitPattern: s)))) }
        return .success
    }
    func receive(into b: UnsafeMutableRawBufferPointer) -> Int? {
        guard !inbox.isEmpty else { return nil }
        let m = inbox.removeFirst(); b.copyBytes(from: m); return m.count
    }
}

/// SMEM with one private partition for `peer` and a global one holding a
/// single item.
func makeSMEM(peer: Int, globalItem: Int, globalSize: Int) -> SMEM {
    let m = bytes(0x4000)
    func put(_ o: Int, _ v: Int, _ n: Int = 4) { for (i, b) in le(UInt64(v), n).enumerated() { m[o + i] = b } }
    func tag(_ o: Int, _ s: String) { for (i, b) in s.utf8.enumerated() { m[o + i] = b } }
    let toc = 0x3000
    tag(toc, "$TOC"); put(toc + 4, 1); put(toc + 8, 2)
    for (i, (h0, h1)) in [(0, peer), (0xfffe, 0xfffe)].enumerated() {
        let o = 0x1000 * (i + 1), e = toc + 32 + i * 48
        put(e, o); put(e + 4, 0x1000); put(e + 12, h0, 2); put(e + 14, h1, 2); put(e + 16, 32)
        tag(o, "$PRT"); put(o + 4, h0, 2); put(o + 6, h1, 2); put(o + 8, 0x1000); put(o + 12, 32); put(o + 16, 0x1000)
    }
    put(0x2020, 0xa5a5, 2); put(0x2022, globalItem, 2); put(0x2024, globalSize); put(0x200c, 48 + globalSize)
    return SMEM(m)!
}

final class MockWorld: SecureCallConduit, QualcommRemoteHost {
    var calls: [String] = [], deny: Set<String> = [], flushed: [Int] = []
    var onCall: ((String) -> Void)?, onRing: (() -> Void)?
    var votes = false, voteStatus = DriverStatus.success, rings = 0, watchdog = false
    func call(_ f: inout SecureCallFrame) {
        let names: [UInt64: String] = [0x4200_0201: "init", 0x4200_0202: "mem", 0x4200_0205: "auth", 0x4200_0206: "off"]
        let name = names[f.x0] ?? "?", key = "\(name) \(f.x2)"
        var line = key
        if name == "init" || name == "mem" { line += " " + String(f.x3, radix: 16) }
        if name == "mem" { line += "+" + String(f.x4, radix: 16) }
        calls.append(line)
        f.x0 = 0; f.x1 = deny.contains(key) ? 1 : 0
        if f.x1 == 0 { onCall?(key) }
    }
    func flush(_ memory: UnsafeMutableRawBufferPointer) { flushed.append(memory.count) }
    func pause(milliseconds: UInt32) {}
    func holdVotes(_ on: Bool) -> DriverStatus {
        if on && voteStatus != .success { return voteStatus }
        votes = on; return .success
    }
    func ring() { rings += 1; onRing?() }
    func takeWatchdog() -> Bool { defer { watchdog = false }; return watchdog }
    var hidden: Set<UInt64> = [], hideStatus = DriverStatus.success
    func setCPUAccess(_ r: MMIORange, _ on: Bool) -> DriverStatus {
        if on { hidden.remove(r.base); return .success }
        if hideStatus == .success { hidden.insert(r.base) }
        return hideStatus
    }
}

typealias Boot = QualcommRemoteBoot<MockWorld, MockWorld, MockClock>

/// One coprocessor with its shared memory and secure world.
final class Rig {
    let world = MockWorld(), clock = MockClock()
    let smem = makeSMEM(peer: 2, globalItem: 423, globalSize: 64)
    let region = dma(0x4000, at: 0x9000_0000), meta = dma(0x1000, at: 0xa000_0000)
    let treeMem = dma(0x2000, at: 0x9100_0000), treeMeta = dma(0x1000, at: 0xa001_0000)
    let out: SMP2P
    var remote: SMP2P?, boot: Boot!
    init(tree: [UInt8]? = nil, signals: QualcommRemoteSignals = QualcommRemoteSignals()) {
        clock.step = 1000
        check(smem.allocate(429, host: 2, size: SMP2P.byteCount) == .success)
        out = SMP2P(create: smem.writableItem(429, host: 2)!, local: 0, remote: 2)!
        let t = tree.map { (image: FirmwareELF(keep($0))!, memory: treeMem, metadata: treeMeta) }
        boot = Boot(monitor: QualcommSecureMonitor(conduit: world), host: world, clock: clock,
                    ids: QualcommRemoteIDs(compatible: keep("qcom,glymur-adsp-pas"))!, signals: signals,
                    memory: smem, peer: 2, inbound: 443, outbound: out, region: region, metadata: meta, tree: t)
    }
    func appear(_ v: UInt32, version: UInt8 = 2) {
        if remote == nil {
            check(smem.allocate(443, host: 2, size: SMP2P.byteCount) == .success)
            remote = SMP2P(create: smem.writableItem(443, host: 2)!, local: 2, remote: 0, version: version)
            _ = remote!.add("slave-kernel")
        }
        remote!.update(0, mask: .max, value: v)
    }
    var stopBit: UInt32 { out.value(out.entry("master-kernel") ?? -1) }
}

@main
struct ComputeTests {
    static func main() {
        computeContexts(); computeSubmissions(); computeFaults(); tensors()
        elfParsing(); elfLoading(); remoteLifecycle(); imageFormats()
        sensorTiming(); sensorBus(); autoControl(); cameraPipeline()
        adreno(); pm4Ring(); gmu(); fastRPCWire()
        fastRPCSession(); remoteBoot(); remoteBootFailures()
        print("compute tests: \(checksRun) checks passed")
    }

    // MARK: Compute

    static func computeContexts() {
        let e = MockEngine(); var d = makeDevice(e)
        check(!d.powered && d.poll(now: 0) == .none && d.backend.info.kind == .gpu)
        e.powerStatus = .fault
        check(d.open(owner: 7, budget: 0x4000) == nil && !d.powered)
        e.powerStatus = .success; e.refuseContext = true; e.log = []
        check(d.open(owner: 7, budget: 0x4000) == nil && !d.powered && e.log == ["up", "down"])
        e.refuseContext = false; e.log = []
        let a = d.open(owner: 7, budget: 0x4000)!, b = d.open(owner: 8, budget: 1 << 30)!
        check(a != b && d.powered && e.log == ["up"])
        check(d.context(a)!.owner == 7 && d.context(a)!.backendID == 101 && d.context(99) == nil)
        let c = d.open(owner: 9, budget: 0)!
        check(d.open(owner: 9, budget: 0) == nil, "backend context limit")
        check(d.close(c) == .success && d.close(c) == .invalidArgument && d.powered)
        // Alignment, budget, and mapping failures.
        for (at, n) in [(0, 0), (0x100, 0x1000), (0, 0x1800), (0, 0x5000)] as [(UInt64, UInt64)] {
            check(d.attach(context: a, physical: at, length: n) == nil)
        }
        e.mapStatus = .exhausted
        check(d.attach(context: a, physical: 0x8000_0000, length: 0x1000) == nil && d.context(a)!.used == 0)
        e.mapStatus = .success
        let x = d.attach(context: a, physical: 0x8000_0000, length: 0x3000)!
        let y = d.attach(context: a, physical: 0x9000_0000, length: 0x1000, access: .read)!
        check(x.address == 0x10_0000 && y.address >= x.address + x.length && y.access == .read)
        check(e.maps[101]?[x.address] == 0x8000_0000 && d.context(a)!.used == 0x4000)
        check(d.buffer(x.id, context: a) == x && d.buffer(x.id, context: b) == nil && d.detach(x.id, context: b) == .invalidArgument)
        check(d.detach(x.id, context: a) == .success && d.context(a)!.used == 0x1000 && e.maps[101]?[x.address] == nil)
        let z = d.attach(context: a, physical: 0x8000_0000, length: 0x1000)!
        check(z.address > y.address && z.id != x.id, "addresses are not reused")
        // The aperture bounds a context regardless of budget.
        check(d.attach(context: b, physical: 0, length: 0x10_1000) == nil)
        let big = d.attach(context: b, physical: 0, length: 0x10_0000)!
        check(big.address == 0x10_0000 && d.attach(context: b, physical: 0, length: 0x1000) == nil)
        e.unmapStatus = .fault
        check(d.detach(z.id, context: a) == .fault && d.context(a)!.lost && d.buffer(z.id, context: a) != nil)
        check(d.openQueue(context: a) == nil && d.attach(context: a, physical: 0, length: 0x1000) == nil)
        e.log = []
        check(d.close(a) == .success && d.buffers.count == 1 && e.log == ["destroy 101"])
        check(d.close(b) == .success && !d.powered && d.buffers.count == 0 && e.log.suffix(2) == ["destroy 102", "down"])
    }

    static func computeSubmissions() {
        let e = MockEngine(); var d = makeDevice(e)
        let a = d.open(owner: 1, budget: 1 << 20)!, b = d.open(owner: 2, budget: 1 << 20)!
        let q = d.openQueue(context: a)!, q2 = d.openQueue(context: a)!, qb = d.openQueue(context: b)!
        check(d.openQueue(context: a) == nil && d.openQueue(context: 99) == nil)
        func map(_ c: UInt32, _ n: UInt64 = 0x1000, _ acc: IOMMUAccess = .readWrite) -> ComputeBuffer {
            d.attach(context: c, physical: 0, length: n, access: acc)!
        }
        let cmd = map(a, 0x2000, .read), data = map(a), wo = map(a, 0x1000, .write), other = map(b)
        func run(_ queue: UInt16, _ c: UInt32? = nil, off: UInt64 = 0, len: UInt32 = 64, _ t: [UInt32] = []) -> UInt64? {
            d.submit(context: a, queue: queue, commands: c ?? cmd.id, offset: off, length: len, touched: list(t), now: 100)
        }
        check(run(qb) == nil && run(50) == nil && run(q, other.id) == nil && run(q, wo.id) == nil)
        check(run(q, len: 0) == nil && run(q, off: 0x2000, len: 1) == nil && run(q, off: 0x1ff0, len: 0x11) == nil)
        check(run(q, off: .max, len: 1) == nil && run(q, nil, [data.id, other.id]) == nil)
        e.submitStatus = .busy
        check(run(q, nil, [data.id]) == nil && d.buffer(data.id, context: a)!.busyFence == 0 && e.submitted.isEmpty)
        e.submitStatus = .success
        check(run(q, off: 0x1fc0, len: 0x40, [data.id]) == 1)
        let s = e.submitted[0]
        check(s.context == 101 && s.queue == q && s.commands == cmd.address + 0x1fc0 && s.length == 0x40 && s.fence == 1)
        check(d.detach(data.id, context: a) == .busy && d.detach(cmd.id, context: a) == .busy && d.close(a) == .busy)
        check(run(q2, nil, [data.id]) == nil && run(q2, data.id) == nil, "busy on another queue")
        check(run(q, nil, [data.id, data.id]) == 2)
        e.done[q] = 9
        check(d.poll(now: 200) == .none && !d.isComplete(queue: q, fence: 1), "a fence never issued is ignored")
        e.done[q] = 1
        check(d.poll(now: 200) == .none && d.isComplete(queue: q, fence: 1) && !d.isComplete(queue: q, fence: 2))
        check(!d.isComplete(queue: 50, fence: 0) && d.detach(data.id, context: a) == .busy)
        e.done[q] = 2
        check(d.poll(now: 300) == .none && run(q2, nil, [data.id]) == 1)
        d.maximumInFlight = 2; check(run(q2) == 2 && run(q2) == nil)
        e.done[q2] = 2
        check(d.poll(now: 400) == .none && d.detach(data.id, context: a) == .success && d.close(a) == .success)
        // A reused queue continues its timeline.
        let again = d.openQueue(context: b)!
        check(again == q && d.submit(context: b, queue: again, commands: other.id, offset: 0, length: 4, now: 500) == 3)
        check(d.poll(now: 600) == .none && !d.isComplete(queue: again, fence: 3))
    }

    static func computeFaults() {
        let e = MockEngine(); var d = makeDevice(e)
        func client() -> (UInt32, UInt16, UInt32) {
            let c = d.open(owner: 1, budget: 1 << 20)!
            return (c, d.openQueue(context: c)!, d.attach(context: c, physical: 0, length: 0x1000)!.id)
        }
        func run(_ c: (UInt32, UInt16, UInt32), _ now: UInt64) -> UInt64? {
            d.submit(context: c.0, queue: c.1, commands: c.2, offset: 0, length: 16, now: now)
        }
        let a = client(), b = client(), c = client()
        check(run(a, 10_000) == 1 && run(a, 10_500) == 2 && d.poll(now: 11_000) == .none)
        e.done[a.1] = 1
        check(d.poll(now: 11_500) == .none && d.poll(now: 12_500) == .none, "progress restarts the timer")
        check(run(b, 12_400) == 1)
        let hang = ComputeFault.hang(queue: a.1, fence: 2)
        check(d.poll(now: 12_501) == hang && d.lastFault == hang && d.recoveries == 1 && e.log.last == "recover")
        check(d.context(a.0)!.lost && d.context(b.0)!.lost && !d.context(c.0)!.lost)
        check(run(a, 13_000) == nil && d.isComplete(queue: a.1, fence: 2))
        check(d.detach(a.2, context: a.0) == .success && d.close(a.0) == .success && d.close(b.0) == .success)
        let f = client()
        let pf = ComputeFault.pageFault(context: d.context(f.0)!.backendID, address: 0xdead_0000)
        e.fault = pf
        check(d.poll(now: 13_000) == pf && d.context(f.0)!.lost && !d.context(c.0)!.lost)
        e.fault = .hardware(code: 5)
        check(d.poll(now: 13_100) == .hardware(code: 5) && !d.context(c.0)!.lost && run(c, 13_200) == 1)
        e.done[c.1] = 1; e.fault = .hardware(code: 6); e.recoverStatus = .fault
        check(d.poll(now: 13_300) == .hardware(code: 6) && d.context(c.0)!.lost && d.recoveries == 4)
        check(d.failed && d.open(owner: 5, budget: 0x1000) == nil, "no new contexts after a failed recovery")
        e.fault = .hardware(code: 7); e.recoverStatus = .success
        check(d.poll(now: 13_400) == .none && d.recoveries == 4 && d.lastFault == .hardware(code: 6))
        check(d.close(c.0) == .success && d.close(f.0) == .success && !d.powered)
        e.log = []
        check(d.open(owner: 5, budget: 0x1000) == nil && e.log.isEmpty && !d.powered)
    }

    static func tensors() {
        let t = shape(.float16, [1, 3, 224, 224])!
        check(t.rank == 4 && t.dim(1) == 3 && t.dim(3) == 224 && t.byteCount == 301_056)
        check(shape(.int4, [3])!.byteCount == 2 && shape(.int32, [2, 2])!.byteCount == 16)
        check(shape(.uint8, [1, 2, 3, 4, 5])!.dim(4) == 5 && TensorElement.bfloat16.bits == 16)
        check(t == shape(.float16, [1, 3, 224, 224]) && t != shape(.float16, [1, 3, 224, 224, 1]))
        check(shape(.int8, []) == nil && shape(.int8, [1, 1, 1, 1, 1, 1]) == nil && shape(.int8, [4, 0]) == nil)
        check(shape(.int8, [1 << 24, 1 << 24]) == nil && shape(.int8, [.max, .max, .max]) == nil)
        check(caps.supports(.int8) && caps.supports(.float16) && !caps.supports(.bfloat16) && !caps.supports(.float32))
        var d = makeDevice(MockEngine())
        let c = d.open(owner: 1, budget: 1 << 20)!
        let buf = d.attach(context: c, physical: 0, length: 0x1000, access: .read)!
        let k = shape(.int8, [1024])!
        func fits(_ off: UInt64, _ id: UInt32? = nil, w: Bool = false) -> Bool {
            TensorBinding(shape: k, buffer: id ?? buf.id, offset: off).fits(buf, writable: w)
        }
        check(fits(3072) && !fits(3073) && !fits(.max) && !fits(0, w: true) && !fits(0, buf.id + 1))
        func bind(_ s: [TensorShape]) -> UnsafeBufferPointer<TensorBinding> { list(s.map { TensorBinding(shape: $0, buffer: 1) }) }
        func validate(_ n: MockNPU, _ i: [TensorShape]? = nil, _ o: [TensorShape]? = nil) -> DriverStatus {
            NeuralValidation.check(n, graph: 1, inputs: bind(i ?? n.ins), outputs: bind(o ?? n.outs))
        }
        let h = shape(.float16, [8])!
        var n = MockNPU(ins: [k, h], outs: [h])
        check(validate(n) == .success)
        check(validate(n, [k]) == .invalidArgument && validate(n, [h, k]) == .invalidArgument)
        check(validate(n, nil, []) == .invalidArgument && validate(n, nil, [k]) == .invalidArgument)
        n.hideShapes = true; check(validate(n) == .invalidArgument)
        check(validate(MockNPU(ins: [k], outs: [shape(.float32, [8])!])) == .unsupported)
        check(validate(MockNPU(ins: [t], outs: [h])) == .exhausted)
    }

    // MARK: Firmware

    static func elfParsing() {
        for wide in [false, true] {
            let base: UInt64 = wide ? 0x1_8000_0000 : 0x8000_0000
            let img = elf([Seg(type: 0, flags: 0x0700_0000), Seg(flags: 0x0800_0005, at: base + 0x3000, data: [1, 2, 3], mem: 0x1001),
                           Seg(at: base + 0x1000, data: [4, 5]), Seg(type: 1, flags: 0x0220_0000, at: 0x100, data: [7]),
                           Seg(at: 0x200), Seg(type: 4, at: 0x300, data: [1])], wide: wide, machine: 243, entry: base + 0x1010)
            let f = FirmwareELF(keep(img))!
            check(f.is64 == wide && f.machine == 243 && f.entry == base + 0x1010 && f.segmentCount == 6)
            check(f.span == MMIORange(base: base + 0x1000, length: 0x4000) && f.relocatable)
            let s = f.segment(1)
            check(s.type == 1 && s.address == base + 0x3000 && s.fileBytes == 3 && s.memoryBytes == 0x1001)
            check(s.isLoadable && s.isRelocatable && !s.isHashTable && array(f.contents(s)!) == [1, 2, 3])
            check(f.segment(3).isHashTable && !f.segment(3).isLoadable && !f.segment(4).isLoadable && !f.segment(5).isLoadable)
            let tableEnd = wide ? 64 + 6 * 56 : 52 + 6 * 32
            check((0..<tableEnd).allSatisfy { FirmwareELF(keep(Array(img[..<$0]))) == nil })
            let cut = FirmwareELF(keep(Array(img[..<tableEnd])))!
            check(cut.contents(cut.segment(1)) == nil && !cut.fits(MMIORange(base: 0, length: 1 << 20)))
            func patched(_ o: Int, _ v: UInt64, _ n: Int) -> FirmwareELF? {
                var m = img
                m.replaceSubrange(o..<(o + n), with: le(v, n))
                return FirmwareELF(keep(m))
            }
            let w = wide ? 8 : 4, ph = wide ? 64 + 56 : 52 + 32
            check(patched(0, 0x7e, 1) == nil && patched(4, 3, 1) == nil && patched(5, 2, 1) == nil)
            check(patched(24 + w, .max, w) == nil && patched(24 + w, UInt64(img.count - 8), w) == nil)
            check(patched(wide ? 54 : 42, 40, 2) == nil)
            check(patched(wide ? 56 : 44, 0, 2) == nil && patched(wide ? 56 : 44, 257, 2) == nil)
            check(patched(ph + (wide ? 32 : 16), 0x1002, w) == nil, "file larger than memory")
            let far = patched(ph + (wide ? 8 : 4), .max, w)!
            check(far.contents(far.segment(1)) == nil)
            if wide {
                check(patched(ph + 24, .max - 0x10, 8) == nil && patched(ph + 24, .max - 0x1800, 8) == nil)
            } else {
                check(patched(ph + 12, 0xffff_e000, 4)!.span.length == 0x7fff_f000)
            }
        }
        check(FirmwareELF(keep(elf([Seg(type: 4, data: [1])]))) == nil && FirmwareELF(keep([])) == nil)
    }

    static func elfLoading() {
        let f = FirmwareELF(keep(firmware()))!
        check(!f.relocatable && f.span == MMIORange(base: 0x8000_0000, length: 0x2000))
        check(f.fits(MMIORange(base: 0x8000_0000, length: 0x1100)) && f.fits(MMIORange(base: 0x7fff_0000, length: 0x20000)))
        check(!f.fits(MMIORange(base: 0x8000_0000, length: 0x10ff)) && !f.fits(MMIORange(base: 0x8000_1000, length: 0x10000)))
        let t = filled(0x3000, 0xee, at: 0x7fff_f000)
        check(f.load(into: t) == .success); let m = array(t.cpu)
        check(m[0xfff] == 0xee && Array(m[0x1000..<0x1005]) == [1, 2, 3, 4, 0xee])
        check(Array(m[0x2000..<0x2002]) == [9, 8] && m[0x2002..<0x2100].allSatisfy { $0 == 0 } && m[0x2100] == 0xee)
        let wrong = filled(0x2000, 0xee, at: 0x9000_0000)
        check(f.load(into: wrong) == .invalidArgument && wrong.cpu[0] == 0xee)
        let r = FirmwareELF(keep(firmware(at: 0x1000, relocatable: true)))!
        check(r.load(into: wrong) == .success && wrong.cpu[0] == 1 && wrong.cpu[0x1000] == 9 && wrong.cpu[0x1002] == 0)
        let bss = FirmwareELF(keep(elf([Seg(at: 0x9000_0000, mem: 16, offset: 0xffff_0000)])))!
        check(bss.load(into: wrong) == .success && wrong.cpu[0] == 0 && wrong.cpu[15] == 0)
        for wide in [false, true] {
            let img = mbn([Seg(at: 0x1000, data: [1, 2, 3, 4])], wide: wide)
            let head = wide ? 64 + 3 * 56 : 52 + 3 * 32
            let want = Array(img[..<head]) + hashData
            let out = bytes(want.count)
            check(FirmwareELF(keep(img))!.writeMetadata(into: out) == want.count && array(out) == want)
            check(FirmwareELF(keep(img))!.writeMetadata(into: bytes(want.count - 1)) == nil)
            // A split image ships headers and hash table alone.
            let packed = FirmwareELF(keep(want))!, out2 = bytes(512)
            check(packed.writeMetadata(into: out2) == want.count && Array(array(out2)[..<want.count]) == want)
            check(!packed.fits(MMIORange(base: 0x1000, length: 0x1000)))
            check(FirmwareELF(keep(Array(img.dropLast())))!.writeMetadata(into: out2) == nil)
        }
        check(bss.writeMetadata(into: bytes(512)) == nil)
        check(FirmwareELF(keep(elf([Seg(type: 0), Seg(data: [1])])))!.writeMetadata(into: bytes(512)) == nil)
    }

    static func remoteLifecycle() {
        check("\(RemoteProcessorRole.audio.label) \(RemoteProcessorRole.systemControl.label)" == "adsp soccp")
        let p = MockPlatform(), fw = keep(firmware()), mem = dma(0x2000)
        var r = RemoteProcessor(platform: p, role: .compute, memory: mem)
        r.timeoutMilliseconds = 250
        check(r.state == .offline && r.shutdown() == .notReady && !r.handle(.fatal))
        check(r.boot(keep([1, 2, 3])) == .invalidArgument && r.boot(keep(firmware(at: 0x1000))) == .invalidArgument)
        p.fail = ["acquire": .exhausted]
        check(r.boot(fw) == .exhausted && r.state == .offline && p.log == ["acquire"])
        for (step, log) in [("prepare", ["acquire", "prepare", "release"]), ("start", ["acquire", "prepare", "start", "release"])] {
            p.fail = [step: .denied]; p.log = []
            check(r.boot(fw) == .denied && r.state == .offline && p.log == log)
        }
        p.fail = [:]
        for (sig, want) in [([RemoteSignal.ready], DriverStatus.timedOut), ([.ready, .fatal], .fault), ([.watchdog], .fault),
                            (Array(repeating: .ready, count: 20), .timedOut)] {
            p.signals = sig; p.log = []
            check(r.boot(fw) == want && r.state == .offline && p.log.suffix(2) == ["stop", "release"])
        }
        mem.cpu[0] = 0; var loaded = false
        p.onStart = { loaded = mem.cpu[0] == 1 }
        p.signals = [.handover, .stopAcknowledged, .ready]; p.log = []
        check(r.boot(fw) == .success && r.state == .running && loaded && p.waited == 250)
        check(p.log == ["acquire", "prepare", "start", "wait", "wait", "wait", "release"])
        check(r.boot(fw) == .busy && r.attach() == .busy && !r.handle(.ready) && !r.handle(.handover) && r.crashes == 0)
        r.recoveryLimit = 1; check(r.handle(.fatal) && r.state == .offline && r.crashes == 1)
        p.signals = [.ready, .handover]
        check(r.boot(fw) == .success && !r.handle(.watchdog) && r.state == .offline && r.crashes == 2)
        p.signals = [.ready, .handover, .stopAcknowledged]
        check(r.boot(fw) == .success); p.log = []
        check(r.shutdown() == .success && r.state == .offline && p.log == ["request", "wait", "stop"])
        p.signals = [.ready, .handover]; check(r.boot(fw) == .success)
        p.fail = ["request": .unsupported, "stop": .fault]; p.log = []
        check(r.shutdown() == .fault && r.state == .crashed && p.log == ["request", "stop"] && r.boot(fw) == .busy)
        let a = MockPlatform(); var pre = RemoteProcessor(platform: a, role: .systemControl, memory: mem)
        a.fail = ["acquire": .busy]
        check(pre.attach() == .busy && !pre.attached)
        a.fail = [:]
        check(pre.attach() == .success && pre.attached && pre.shutdown() == .denied && pre.state == .running)
        check(!pre.handle(.fatal) && pre.state == .crashed && !a.log.contains("stop"))
    }

    // MARK: Camera

    static func imageFormats() {
        check(ImageFormat.bayer(.rggb, bits: 10).rowBytes(100) == 200 && ImageFormat.rgbx8888.rowBytes(100) == 400)
        check(ImageFormat.packedBayer(.rggb, bits: 10).rowBytes(100) == 125 && ImageFormat.yuyv.rowBytes(100) == 200)
        check(ImageFormat.packedBayer(.bggr, bits: 12).rowBytes(100) == 150 && ImageFormat.gray8.rowBytes(100) == 100)
        check([8, 10, 12, 14].map { ImageFormat.packedBayer(.gbrg, bits: $0).csiType } == [0x2a, 0x2b, 0x2c, 0x2d])
        check(ImageFormat.yuyv.csiType == 0x1e && ImageFormat.nv12.csiType == nil && ImageFormat.bayer(.rggb, bits: 9).csiType == nil)
        check(!ImageFormat.packedBayer(.rggb, bits: 16).isValid && !ImageFormat.bayer(.rggb, bits: 7).isValid)
        let l = ImageLayout(.nv12, 100, 50)!
        check(l.stride == 128 && l.planeBytes == 6400 && l.bytes == 9600 && l.format.planes == 2)
        check(ImageLayout(.yuyv, 100, 50, alignment: 1)!.bytes == 10_000)
        for (w, h, a) in [(0, 50, 64), (101, 50, 64), (100, 51, 64), (16386, 50, 64), (100, 50, 0), (100, 50, 48), (100, 50, 8192)] {
            check(ImageLayout(.nv12, UInt32(w), UInt32(h), alignment: UInt32(a)) == nil)
        }
        check(ImageLayout(.packedBayer(.rggb, bits: 9), 100, 50) == nil)
        func unpack(_ b: [UInt8], _ bits: UInt8, _ n: Int, room: Int = 16) -> [UInt16]? {
            let o = table(room, UInt16(0))
            return BayerUnpack.row(keep(b), bits: bits, pixels: n, into: o) ? Array(o[0..<n]) : nil
        }
        let raw10: [UInt8] = [0xff, 0x80, 0x00, 0xa9, 0x93]
        check(unpack([1, 200], 8, 2) == [1, 200])
        check(unpack(raw10 + raw10, 10, 8) == [0x3ff, 0x200, 0x001, 0x2a6, 0x3ff, 0x200, 0x001, 0x2a6])
        check(unpack([0xab, 0x12, 0x3c], 12, 2) == [0xabc, 0x123])
        check(unpack([0xff, 0x00, 0x55, 0xaa, 0x81, 0x50, 0xa9], 14, 4) == [0x3fc1, 0x0002, 0x1555, 0x2aaa])
        check(unpack(Array(raw10.dropLast()), 10, 4) == nil && unpack(raw10, 10, 2) == nil && unpack(raw10, 16, 2) == nil)
        check(unpack(raw10, 10, 4, room: 3) == nil && unpack(raw10, 10, -4) == nil && unpack(raw10, 8, .max) == nil)
    }

    static func sensorTiming() {
        let m = sensorMode()
        check(m.isValid && m.milliFPS == 50_000 && m.laneBitsPerSecond == 500_000_000 && m.maxExposure == 992)
        check(m.lines(microseconds: 10_000) == 500 && m.microseconds(lines: 500) == 10_000)
        let edits: [(inout SensorMode) -> Void] = [{ $0.width = 0 }, { $0.lineLength = 100 }, { $0.frameLength = 100 },
            { $0.exposureMargin = 1000 }, { $0.pixelClock = 0 }, { $0.pixelClock = .max }, { $0.lanes = 0 }, { $0.lanes = 5 },
            { $0.frameLength = .max }, { $0.lineLength = .max }]
        for edit in edits {
            var bad = m
            edit(&bad)
            check(!bad.isValid && bad.milliFPS == 0 && bad.maxExposure == 0 && bad.lines(microseconds: 100) == 0)
        }
        let edge = SensorMode(width: 2, height: 2, lineLength: (1 << 20) - 1, frameLength: (1 << 20) - 1,
                              pixelClock: (1 << 40) - 1, lanes: 1, bits: 255)
        check(edge.isValid && edge.microseconds(lines: edge.lines(microseconds: .max)) <= 10_000_000)
    }

    static func sensorBus() {
        let i2c = MockI2C(); var bus = SensorBus(bus: i2c, address: 0x36)
        check(bus.read(0x300a) == 0x12 && i2c.log == [[0x30, 0x0a]] && i2c.addresses == [0x36])
        check(bus.read(0x300a, width: 2) == 0x1234 && bus.read(0x300a, width: 4) == 0x1234_5678)
        i2c.log = []
        check(bus.read(0, width: 0) == nil && bus.read(0, width: 5) == nil)
        check(bus.write(SensorRegister(0x0100, 1, 3)) == .invalidArgument && i2c.log.isEmpty)
        check(bus.write(SensorRegister(0x0100, 1)) == .success && bus.write(SensorRegister(0x0202, 0x03e8, 2)) == .success)
        check(i2c.log == [[0x01, 0x00, 0x01], [0x02, 0x02, 0x03, 0xe8]])
        let regs = list([SensorRegister(1, 2), SensorRegister(3, 4), SensorRegister(5, 6)])
        i2c.log = []
        check(bus.write(regs) == .success && i2c.log.count == 3)
        i2c.log = []; i2c.failAt = 1
        check(bus.write(regs) == .fault && i2c.log.count == 2)
        i2c.failAt = 2; check(bus.read(0x300a) == nil)
    }

    static func autoControl() {
        var wb = WhiteBalance()
        wb.adapt(ImageStatistics(luma: 400)); wb.adapt(ImageStatistics(luma: 10, red: 5, green: 10, blue: 8))
        check(wb == WhiteBalance())
        let warm = ImageStatistics(luma: 400, red: 800, green: 400, blue: 200)
        wb.adapt(warm)
        check(wb.red < 1024 && wb.red > 512 && wb.blue > 1024 && wb.blue < 2048 && wb.green == 1024)
        for _ in 0..<100 { wb.adapt(warm) }
        check(wb.red >= 512 && wb.red < 520 && wb.blue <= 4096 && wb.blue > 4090)
        check(AutoExposure(mode: sensorMode(), maxGain: 255) == nil && AutoExposure(mode: sensorMode(frame: 10), maxGain: 512) == nil)
        var ae = AutoExposure(mode: sensorMode(), maxGain: 2048)!
        check(ae.current == SensorExposure(lines: 496, gain: 256))
        check(ae.update(ImageStatistics(luma: 460)) == nil && ae.update(ImageStatistics(luma: 470)) == nil)
        let up = ae.update(ImageStatistics(luma: 100))!
        check(up.lines > 496 && up.lines <= 992 && up.gain == 256 && up == ae.current)
        for _ in 0..<50 { _ = ae.update(ImageStatistics(luma: 0)) }
        check(ae.current == SensorExposure(lines: 992, gain: 2048) && ae.update(ImageStatistics(luma: 0)) == nil)
        let down = ae.update(ImageStatistics(luma: 1023))!
        check(down.gain < 2048 && down.lines == 992, "gain comes down first")
        for _ in 0..<100 { _ = ae.update(ImageStatistics(luma: .max)) }
        check(ae.current == SensorExposure(lines: 1, gain: 256))
        // Closed loop against a scene whose brightness follows exposure.
        func settle(_ ae: inout AutoExposure, light: Double) -> Double {
            var luma = 0.0
            for _ in 0..<200 {
                luma = min(1023, light * Double(ae.current.lines) * Double(ae.current.gain) / 256)
                _ = ae.update(ImageStatistics(luma: UInt16(luma)))
            }
            return luma
        }
        for light in [0.1, 1.0, 5.0] {
            var loop = AutoExposure(mode: sensorMode(), maxGain: 4096)!
            check(abs(settle(&loop, light: light) - 460) < 40)
        }
        var mains = AutoExposure(mode: sensorMode(frame: 4000), maxGain: 4096)!
        mains.flickerHertz = 100
        check(abs(settle(&mains, light: 0.35) - 460) < 40 && mains.current.lines >= 500 && mains.current.lines % 500 == 0)
    }

    static func cameraPipeline() {
        let s = MockSensor(), isp = MockISP()
        let pool = (0..<3).map { filled(8192, UInt8(0x40 + $0), at: 0x8000_0000 + UInt64($0) * 0x2000) }
        for n in [1, 65] { check(CameraPipeline(sensor: s, isp: isp, buffers: list(Array(repeating: pool[0], count: n))) == nil) }
        var cam = CameraPipeline(sensor: s, isp: isp, buffers: list(pool))!
        check(cam.start() == .notReady && cam.stop() == .success && cam.acquire() == nil)
        func configure(_ w: UInt32 = 64, _ h: UInt32 = 48, _ fps: UInt16 = 30) -> DriverStatus {
            cam.configure(width: w, height: h, framesPerSecond: fps)
        }
        check(configure(63) == .invalidArgument && configure(640, 480) == .exhausted && configure(64, 48, 60) == .unsupported)
        s.configureStatus = .fault
        check(configure() == .fault && cam.layout == nil && cam.start() == .notReady)
        s.configureStatus = .success
        s.modes.insert(sensorMode(100, 100, frame: 10), at: 0)
        check(configure(64, 48, 50) == .success)
        check(s.configured == sensorMode(320, 240) && isp.order == .grbg && isp.output == cam.layout)
        check(s.exposures.count == 1 && isp.applied == [ISPSettings()])
        isp.failSlot = 2
        check(cam.start() == .exhausted && !cam.running && isp.queued.isEmpty)
        isp.failSlot = -1; s.streamStatus = .timedOut
        check(cam.start() == .timedOut && !isp.on && !cam.running)
        s.streamStatus = .success
        check(cam.start() == .success && cam.start() == .success && cam.running && s.streaming && isp.queued == [0, 1, 2])
        check(configure() == .busy && cam.acquire() == nil)
        isp.push(1, 10); let (f, b) = cam.acquire()!
        check(f.slot == 1 && f.sequence == 10 && f.timestamp == 100 && b.physical == pool[1].physical)
        for bad in [1, 3, -1] { isp.push(bad, 11); check(cam.acquire() == nil) }
        check(cam.dropped == 3 && cam.release(0) == .invalidArgument && cam.release(99) == .invalidArgument)
        check(cam.release(1) == .success && isp.queued.contains(1) && cam.release(1) == .invalidArgument)
        isp.push(0, 14, ImageStatistics(luma: 100, red: 200, green: 400, blue: 400))
        check(cam.acquire() != nil && cam.dropped == 6)
        check(s.exposures.count == 2 && s.exposures[1].lines > s.exposures[0].lines)
        check(cam.settings.balance.red > 1024 && isp.applied.last == cam.settings)
        cam.autoControl = false
        isp.push(2, 15, ImageStatistics(luma: 100, red: 200, green: 400, blue: 400))
        let out = bytes(5000)
        check(cam.dequeueFrame(into: bytes(4607)) == nil && isp.frames.count == 1)
        check(cam.dequeueFrame(into: out) == 4608 && out[0] == 0x42 && out[4607] == 0x42 && out[4608] == 0)
        check(s.exposures.count == 2 && isp.queued.contains(2))
        isp.push(1, .max); isp.push(2, 3)
        check(cam.acquire() != nil && cam.acquire() != nil && cam.dropped == 1006)
        isp.stopStatus = .fault; cam.setShutter(closed: true); isp.push(1, 4)
        check(cam.acquire() == nil && cam.start() == .denied && !s.streaming)
        isp.stopStatus = .success; cam.setShutter(closed: true)
        check(!cam.running && cam.shutterClosed && cam.start() == .denied && cam.release(0) == .invalidArgument)
        cam.setShutter(closed: false); check(!cam.running && cam.start() == .success && isp.queued == [0, 1, 2])
        isp.push(0, 5000); check(cam.acquire() != nil && cam.dropped == 1006, "a restart begins a new sequence")
        check(cam.stop() == .success && !cam.running && !isp.on && !s.streaming)
    }

    // MARK: Adreno

    static func adreno() {
        func id(_ s: String) -> AdrenoIdentity? { AdrenoIdentity(compatible: keep(s)) }
        check(id("qcom,adreno-44070001") == AdrenoIdentity(chipID: 0x4407_0001))
        check(id("qcom,adreno-43050C01")?.chipID == 0x4305_0c01 && id("qcom,adreno-43050c01")?.generation == 7)
        check(id("qcom,adreno-44070001")?.generation == 8 && id("qcom,adreno-06090000")?.generation == 6)
        check(id("qcom,adreno-07000200")?.generation == 6 && id("qcom,adreno-07000400")?.generation == 6)
        check(AdrenoIdentity(chipID: 0x4407_0001).revision8 == 2 && AdrenoIdentity(chipID: 0x4405_0001).revision8 == 1)
        check(AdrenoIdentity(chipID: 0x4305_0c01).revision8 == 0)
        for bad in ["", "qcom,adreno", "qcom,adreno-", "qcom,adreno-gmu", "qcom,adreno-4407000", "qcom,adreno-440700011",
                    "qcom,adreno-4407000g", "acme,adreno-44070001"] { check(id(bad) == nil) }
        check(PM4.commandHeader(PM4.waitForIdle, count: 0) == 0x7026_8000 && PM4.commandHeader(PM4.nop, count: 1) == 0x7010_0001)
        check(PM4.commandHeader(PM4.indirectBuffer, count: 3) == 0x70bf_8003 && PM4.commandHeader(PM4.meInit, count: 8) == 0x70c8_0008)
        check(PM4.registerHeader(0x500, count: 1) == 0x4805_0001 && PM4.registerHeader(0x883, count: 2) == 0x4808_8302)
        check(PM4.commandHeader(0x80, count: 0) == nil && PM4.commandHeader(0x10, count: 0x4000) == nil)
        check(PM4.registerHeader(0, count: 0) == nil && PM4.registerHeader(0, count: 0x80) == nil && PM4.registerHeader(0x40000, count: 1) == nil)
        let r = PM4.decode(0x4808_8302)!, c = PM4.decode(0x70bf_8003)!
        check(r.isRegister && r.target == 0x883 && r.count == 2 && !c.isRegister && c.target == 0x3f && c.count == 3)
        check((0..<32).allSatisfy { PM4.decode(0x4808_8302 ^ (1 << $0)) == nil && PM4.decode(0x70bf_8003 ^ (1 << $0)) == nil })
        let stream: [UInt32] = [0x7026_8000, 0x70bf_8003, 0x1000, 0, 16]
        check(PM4.validate(list(stream), allowRegisters: false) && PM4.validate(list([])))
        check(!PM4.validate(list(Array(stream.dropLast()))) && !PM4.validate(list(stream + [0])))
        check(PM4.validate(list([0x4805_0001, 7])) && !PM4.validate(list([0x4805_0001, 7]), allowRegisters: false))
    }

    static func pm4Ring() {
        check(PM4Ring(words: table(32, 0)) == nil && PM4Ring(words: table(100, 0)) == nil)
        let w = table(64, UInt32(0)); var ring = PM4Ring(words: w)!
        check(ring.indirect(0x1_2345_6000, words: 16) && ring.writeMemory(0x2_0000_1000, 0x55) && ring.waitIdle())
        check(ring.writePointer == 0 && ring.commit() == 9 && ring.writePointer == 9)
        check(Array(w[0..<9]) == [0x70bf_8003, 0x2345_6000, 1, 16, 0x703d_8003, 0x1000, 2, 0x55, 0x7026_8000])
        check(PM4.validate(UnsafeBufferPointer(rebasing: w[0..<9])))
        check(!ring.indirect(0x1002, words: 4) && !ring.indirect(0x1000, words: 0) && !ring.indirect(0x1000, words: 0x10_0000))
        check(!ring.writeMemory(3, 0) && !ring.emit(0x80, list([1])))
        check(ring.waitIdle() && !ring.retire(readPointer: 10), "staged words cannot retire")
        check(ring.retire(readPointer: 4)); ring.discard()
        check(ring.commit() == 9 && ring.cursor.used == 5)
        check(ring.emit(PM4.nop, list([1, 2])) && ring.retire(readPointer: 9) && ring.commit() == 12 && ring.cursor.used == 3)
        // 60 words free: fill to the brim, wrapping past the end.
        check(!ring.emit(PM4.nop, list(Array(repeating: 7, count: 60))))
        check(ring.emit(PM4.nop, list(Array(repeating: 7, count: 59))) && !ring.waitIdle())
        check(ring.commit() == 8 && w[63] == 7 && w[7] == 7 && w[8] == 0x7026_8000)
        check(ring.retire(readPointer: 8) && ring.cursor.used == 0 && ring.waitIdle())
    }

    static func gmu() {
        func block(_ a: Int, _ size: Int, _ type: Int, _ v: Int, _ d: [UInt8] = []) -> [UInt8] {
            le32(a) + le32(size) + le32(type) + le32(v) + d
        }
        func parse(_ b: [UInt8]) -> (Bool, [GMUFirmware.Block]) {
            var got: [GMUFirmware.Block] = []
            let ok = GMUFirmware.forEach(keep(b)) { got.append($0) }
            return (ok, got)
        }
        let img = block(0x6000_0000, 0, 1, 0x10000) + block(0x4000, 8, 0xefbe_adde, 0xefbe_adde, [1, 2, 3, 4, 5, 6, 7, 8])
        let (ok, got) = parse(img)
        check(ok && got.count == 2 && got[0].address == 0x6000_0000 && got[0].type == 1 && got[0].value == 0x10000)
        check(got[0].data.count == 0 && got[1].address == 0x4000 && array(got[1].data) == [1, 2, 3, 4, 5, 6, 7, 8])
        check((0..<img.count).allSatisfy { $0 == 16 || !parse(Array(img[..<$0])).0 })
        check(!parse(block(0, 3, 0, 0, [1, 2, 3])).0 && !parse(block(0, 0xffff_fffc, 0, 0)).0)
        check(!parse(block(0xffff_fffc, 8, 0, 0, [UInt8](repeating: 0, count: 8))).0)
        check(HFIQueue.header(id: 0x1e, words: 5, type: 1, sequence: 0xabc) == 0xabc1_051e)
        check(HFIQueue(words: table(8, 0)) == nil && HFIQueue(words: table(18, 0)) == nil)
        let w = table(16, UInt32(0)), out = table(16, UInt32(0))
        var tx = HFIQueue(words: w)!, rx = HFIQueue(words: w)!
        check(rx.receive(writeIndex: 0, into: out) == nil)
        check(tx.send(id: 4, list([10, 11])) == 1 && Array(w[0..<4]) == [0x0010_0304, 10, 11, 0xfafa_fafa])
        check(tx.send(id: 5, list([1, 2, 3, 4])) == 2 && tx.cursor.head == 12)
        check(tx.send(id: 6, list([])) == nil, "queue full")
        check(rx.receive(writeIndex: 12, into: table(2, 0)) == nil && rx.cursor.tail == 0)
        check(rx.receive(writeIndex: 12, into: out) == 3 && Array(out[0..<3]) == [0x0010_0304, 10, 11])
        check(rx.receive(writeIndex: 12, into: out) == 5 && out[4] == 4 && rx.receive(writeIndex: 12, into: out) == nil)
        check(!tx.retire(readIndex: 13) && tx.retire(readIndex: rx.cursor.tail))
        check(tx.send(id: 7, list([20, 21, 22, 23])) == 3 && tx.cursor.head == 4, "wraps around")
        check(w[12] == 0x0030_0507 && w[0] == 23 && w[1] == 0xfafa_fafa)
        check(rx.receive(writeIndex: 4, into: out) == 5 && Array(out[0..<5]) == [0x0030_0507, 20, 21, 22, 23])
        var roomy = HFIQueue(words: table(1024, 0))!
        check(roomy.send(id: 1, list(Array(repeating: 0, count: 255))) == nil)
        check(roomy.send(id: 1, list(Array(repeating: 0, count: 254))) == 1)
        var bad = HFIQueue(words: w)!
        check(bad.receive(writeIndex: -1, into: out) == nil && bad.receive(writeIndex: 16, into: out) == nil)
        w[0] = 0x0000_0005; check(bad.receive(writeIndex: 4, into: out) == nil)
        w[0] = HFIQueue.header(id: 5, words: 8, sequence: 1)
        check(bad.receive(writeIndex: 4, into: out) == nil && bad.cursor.tail == 0)
    }

    // MARK: FastRPC

    static func fastRPCWire() {
        func ids(_ s: String) -> QualcommRemoteIDs? { QualcommRemoteIDs(compatible: keep(s)) }
        let a = ids("qcom,glymur-adsp-pas")!, c = ids("qcom,x1e80100-cdsp-pas")!, s = ids("qcom,kaanapali-soccp-pas")!
        check(a.role == .audio && a.image == 1 && a.deviceTree == 0x24 && a.crashItem == 423)
        check(c.role == .compute && c.image == 18 && c.deviceTree == 0x25 && c.crashItem == 601)
        check(s.role == .systemControl && s.image == 51 && s.deviceTree == 0x41 && s.crashItem == 656)
        for bad in ["", "qcom,", "-adsp-pas", "acme,x-adsp-pas", "qcom,x-adsp", "qcom,x-wpss-pas", "qcom,x-pas"] {
            check(ids(bad) == nil)
        }
        check(FastRPCWire.scalars(method: 3, inputs: 2, outputs: 1) == 0x0302_0100)
        check(FastRPCWire.scalars(method: 32, inputs: 0, outputs: 0) == nil && FastRPCWire.scalars(method: 0, inputs: 256, outputs: 0) == nil)
        check(FastRPCWire.scalars(method: 0, inputs: 0, outputs: -1) == nil)
        let ctx = FastRPCWire.context(slot: 1, sequence: 2, domain: 3)
        check(ctx & 0xf == 3 && ctx != FastRPCWire.context(slot: 1, sequence: 3, domain: 3))
        let out = bytes(40)
        check(FastRPCWire.encode(client: 1, thread: 2, context: 0x3_0000_0004, handle: 5, scalars: 6,
                                 address: 0x7_0000_8000, size: 0x1000, into: out))
        let want = "01000000 02000000 04000000 03000000 05000000 06000000 00800000 07000000 00100000 00000000"
        check(array(out) == hexBytes(want) && FastRPCWire.messageBytes == 40)
        check(!FastRPCWire.encode(client: 1, thread: 2, context: 3, handle: 5, scalars: 6, address: 7, size: 8, into: bytes(39)))
        let reply = le64(0x1122_3344_5566) + le32(0xffff_fffe)
        let r = FastRPCWire.decodeReply(keep(reply))!
        check(r.context == 0x1122_3344_5566 && r.status == -2)
        check((0..<12).allSatisfy { FastRPCWire.decodeReply(keep(Array(reply[..<$0]))) == nil })
    }

    static func fastRPCSession() {
        let packet = DMABuffer(cpu: filled(0x4000, 0xcc).cpu, physical: 0x8000_0000, device: 0x2000_0000)
        let dsp = MockDSP(packet), clock = MockClock(); clock.step = 10_000
        typealias Session = FastRPCSession<MockDSP, MockClock>
        func make(_ p: DMABuffer, _ shift: UInt64 = 32) -> Session? {
            Session(channel: dsp, clock: clock, packet: p, stream: 3, streamShift: shift, client: 77, domain: 3)
        }
        check(make(packet, 31) == nil && make(packet, 57) == nil && make(dma(0x1000, at: 1 << 32)) == nil)
        check(make(dma(0x1000, at: 0x100)) == nil && make(dma(0x800)) == nil && make(dma(0x1800)) == nil)
        var s = make(packet)!
        check(s.attach() == .success)
        var m = dsp.sent[0]
        check(m.count == 40 && getLE(m, 0) == 0 && getLE(m, 4) == 77 && getLE(m, 16) == 1 && getLE(m, 20) == 0x0001_0000)
        check(getLE(m, 24, 8) == 0x3_2000_0000 && getLE(m, 32, 8) == 0x1000 && m[8] == 3)
        let first = getLE(dsp.seen, 0, 8) - 0x2000_0000
        check(getLE(dsp.seen, 8, 8) == 4 && getLE(dsp.seen, first) == 77)
        dsp.status = 14; check(s.attach() == .denied); dsp.status = 0
        func arg(_ n: Int, _ v: UInt8, out: Bool = false) -> RemoteCallArgument {
            RemoteCallArgument(filled(n, v, at: 0), writable: out)
        }
        let empty = RemoteCallArgument(DMABuffer(cpu: Bytes.emptyMutable, physical: 0), writable: false)
        let i0 = arg(100, 0xa1), i2 = arg(4000, 0xa2), o3 = arg(50, 0xbb, out: true)
        let args = list([i0, empty, i2, o3])
        // Metadata is 548 bytes; payloads start at 640 on 128-byte steps.
        let at0 = 640, at2 = 768, at3 = 4864
        dsp.fill = (at3, [5, 6, 7])
        dsp.before = [[1, 2, 3], le64(0xdead) + le32(99)]
        check(s.call(handle: 0x55, method: 4, args) == 0)
        m = dsp.sent[2]; let p = dsp.seen
        check(getLE(m, 0) == 77 && getLE(m, 16) == 0x55 && getLE(m, 20) == 0x0403_0100 && getLE(m, 32, 8) == 0x2000)
        let v = 0x2000_0000, pg = 0x3_2000_0000
        check((0..<8).map { getLE(p, $0 * 8, 8) } == [v + at0, 100, 0, 0, v + at2, 4000, v + at3, 50])
        check((0..<8).map { getLE(p, 64 + $0 * 4) } == [1, 0, 0, 1, 1, 2, 1, 3])
        // The third argument crosses a page boundary.
        check((0..<8).map { getLE(p, 96 + $0 * 8, 8) } == [pg, 0x1000, 0, 0, pg, 0x2000, pg + 0x1000, 0x1000])
        check(p[at0] == 0xa1 && p[at0 + 99] == 0xa1 && p[at2 + 3999] == 0xa2 && p[at3..<(at3 + 50)].allSatisfy { $0 == 0 })
        check(Array(array(o3.buffer.cpu)[..<4]) == [5, 6, 7, 0] && i0.buffer.cpu[0] == 0xa1)
        dsp.before = []
        let count = dsp.sent.count
        check(s.call(handle: 1, method: 0, list([o3, i0])) == nil && s.call(handle: 1, method: 32, args) == nil)
        check(s.call(handle: 1, method: 0, list([arg(0x4000, 1)])) == nil)
        let many = Array(repeating: empty, count: 200) + Array(repeating: arg(0, 0, out: true), count: 250)
        check(s.call(handle: 1, method: 0, list(many)) == nil, "metadata exceeds the packet")
        dsp.sendStatus = .busy
        check(s.call(handle: 1, method: 0, args) == nil && !s.wedged && dsp.sent.count == count)
        dsp.sendStatus = .success
        o3.buffer.cpu[0] = 0xbb; dsp.status = -5
        check(s.call(handle: 1, method: 0, args) == -5 && o3.buffer.cpu[0] == 0xbb && !s.wedged)
        dsp.status = 0; dsp.fill = nil
        check(s.call(handle: 1, method: 0, list([])) == 0 && getLE(dsp.sent.last!, 32, 8) == 0x1000)
        dsp.status = nil; let t0 = clock.t
        check(s.call(handle: 1, method: 0, args) == nil && s.wedged && clock.t - t0 >= 5_000_000)
        let after = dsp.sent.count; dsp.status = 0
        check(s.call(handle: 1, method: 0, args) == nil && s.attach() != .success && dsp.sent.count == after)
    }

    // MARK: Remote boot

    static func remoteBoot() {
        let sig = QualcommRemoteSignals()
        check(sig.next(0, seen: 0) == nil && sig.next(0xf, seen: 0) == .fatal && sig.next(0xe, seen: 0) == .ready)
        check(sig.next(0xe, seen: 2) == .handover && sig.next(0xe, seen: 6) == .stopAcknowledged && sig.next(0xe, seen: 0xe) == nil)
        var custom = QualcommRemoteSignals()
        custom.fatal = 8; custom.ready = 9; custom.handover = 10; custom.stopAcknowledged = 11; custom.stop = 4
        check(custom.next(0x100, seen: 0) == .fatal && custom.next(0xf, seen: 0) == nil)
        let rig = Rig(tree: firmware(at: 0x5000, relocatable: true), signals: custom), w = rig.world
        check(rig.boot.state() == nil && rig.boot.crashReason() == nil)
        rig.smem.writableItem(423, host: 2)!.copyBytes(from: Array("err fatal".utf8))
        check(string(rig.boot.crashReason()!) == "err fatal")
        var r = RemoteProcessor(platform: rig.boot!, role: .audio, memory: rig.region)
        var voted = false, loaded = false
        w.onCall = { c in
            if c == "auth 1" { voted = w.votes; loaded = rig.region.cpu[0] == 1 && rig.treeMem.cpu[0] == 1; rig.appear(0x600) }
        }
        w.onRing = { if rig.stopBit == 0x10 { rig.appear(0xe00) } }
        w.watchdog = true
        let img = firmware(at: 0x1000, relocatable: true)
        check(r.boot(keep(img)) == .success && r.state == .running && voted && loaded && !w.votes)
        check(w.calls == ["init 36 a0010000", "mem 36 91000000+2000", "init 1 a0000000", "mem 1 90000000+2000", "auth 36", "auth 1"])
        check(w.flushed == [0x1000, 0x2000, 0x1000, 0x4000] && Array(array(rig.meta.cpu)[..<188]) == Array(img[..<180]) + hashData)
        check(r.platform.state() == 0x600 && r.platform.waitSignal(milliseconds: 10) == nil)
        w.calls = []
        check(r.shutdown() == .success && r.state == .offline && w.calls == ["off 1", "off 36"] && rig.stopBit == 0 && w.rings == 2)
        // A crash while running, then a second boot.
        check(r.boot(keep(img)) == .success); rig.appear(0x700)
        check(r.platform.waitSignal(milliseconds: 10) == .fatal && r.handle(.fatal) && r.state == .offline)
        check(r.boot(keep(img)) == .success); w.watchdog = true
        check(r.platform.waitSignal(milliseconds: 10) == .watchdog && r.platform.waitSignal(milliseconds: 10) == nil)

        // The CPUs lose each metadata buffer and image region before the
        // secure world takes it.
        let g = Rig(tree: firmware(at: 0x5000, relocatable: true)), v = g.world
        g.boot.options.treeFirst = true
        var seen: [Set<UInt64>] = []
        v.onCall = { c in
            if c.hasPrefix("init") || c.hasPrefix("auth") { seen.append(v.hidden) }
            if c == "auth 1" { g.appear(6) }
        }
        var p = RemoteProcessor(platform: g.boot!, role: .audio, memory: g.region)
        let tm: UInt64 = 0xa001_0000, im: UInt64 = 0xa000_0000, tr: UInt64 = 0x9100_0000, ir: UInt64 = 0x9000_0000
        check(p.boot(keep(img)) == .success && seen == [[tm], [tm, tr], [tm, tr, im], [tm, tr, im, ir]])
        check(p.shutdown() == .success && v.hidden.count == 4)
        v.hideStatus = .fault; v.calls = []
        check(p.boot(keep(img)) == .fault && !v.hidden.contains(tm) && !v.calls.contains { $0.hasPrefix("init") })
        // The same holds for an image region.
        v.hideStatus = .success
        v.onCall = { c in if c.hasPrefix("init") { v.hideStatus = .fault } }
        check(p.boot(keep(img)) == .fault && v.hidden.contains(tm) && !v.hidden.contains(tr)
              && !v.calls.contains { $0.hasPrefix("auth") })
    }

    static func remoteBootFailures() {
        let fixed = FirmwareELF(keep(firmware(at: 0x9000_0000)))!, tree = firmware(at: 0x9100_0000)
        var rig = Rig(), w = rig.world
        w.voteStatus = .busy
        check(rig.boot.acquireResources() == .busy)
        w.voteStatus = .success
        check(rig.boot.acquireResources() == .success && w.votes && rig.out.entryCount == 1)
        rig.boot.releaseResources(); check(!w.votes)
        check(rig.boot.prepare(image: FirmwareELF(keep(elf([Seg(at: 0x9000_0000, data: [1])])))!) == .invalidArgument && w.calls.isEmpty)
        check(rig.boot.prepare(image: fixed) == .success && w.calls == ["init 1 a0000000"], "fixed images skip memory setup")
        // The peer appears late, speaks an older version, and flags a restart.
        check(rig.boot.waitSignal(milliseconds: 20) == nil && w.rings == 0)
        var ticks = 0; let late = rig
        rig.clock.onTick = { ticks += 1; if ticks == 3 { late.appear(2, version: 1) } }
        check(rig.boot.waitSignal(milliseconds: 100) == .ready && rig.out.version == 1 && w.rings == 1)
        rig.clock.onTick = nil; rig.smem.writableItem(443, host: 2)![16] = 1
        check(rig.boot.waitSignal(milliseconds: 20) == nil && w.rings == 2)
        rig.appear(8)
        check(rig.boot.requestStop() == .success && rig.stopBit == 1 && w.rings == 3)
        check(rig.boot.waitSignal(milliseconds: 20) == nil, "a stale acknowledgment is ignored")
        rig.appear(0); check(rig.boot.waitSignal(milliseconds: 20) == nil); rig.appear(8)
        check(rig.boot.waitSignal(milliseconds: 20) == .stopAcknowledged)
        check(rig.boot.stop() == .success && rig.stopBit == 0 && w.calls.count == 1)
        let full = Rig()
        full.smem.writableItem(429, host: 2)![14] = 16
        check(full.boot.acquireResources() == .exhausted && !full.world.votes)
        func attempt(_ deny: String, tree t: [UInt8]? = tree) -> (DriverStatus, [String]) {
            let g = Rig(tree: t)
            g.world.deny = [deny]
            var s = g.boot.prepare(image: fixed)
            if s == .success { s = g.boot.start() }
            return (s, g.world.calls.map { $0.split(separator: " ").prefix(2).joined(separator: " ") })
        }
        check(attempt("init 36") == (.denied, ["init 36"]))
        check(attempt("auth 36") == (.denied, ["init 36", "init 1", "auth 36"]))
        check(attempt("auth 1") == (.denied, ["init 36", "init 1", "auth 36", "auth 1", "off 36"]))
        let huge = mbn([Seg(flags: 0x0800_0005, at: 0, data: [1], mem: 0x3000)])
        check(attempt("", tree: huge) == (.invalidArgument, []), "an oversized tree never reaches the secure world")
        rig = Rig(tree: tree); w = rig.world
        check(rig.boot.prepare(image: fixed) == .success && rig.boot.start() == .success)
        w.calls = []; w.deny = ["off 1"]
        check(rig.boot.stop() == .denied && w.calls == ["off 1", "off 36"])
        w.calls = []; w.deny = []
        check(rig.boot.stop() == .success && w.calls == ["off 1"])
    }
}
