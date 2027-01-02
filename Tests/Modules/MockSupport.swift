import SwiftOSDriverCore

// Shared stand-ins for hardware in the driver host tests.

func bytes(_ n: Int, alignment: Int = 16) -> UnsafeMutableRawBufferPointer {
    let b = UnsafeMutableRawBufferPointer.allocate(byteCount: max(n, 1), alignment: alignment)
    b.initializeMemory(as: UInt8.self, repeating: 0)
    return UnsafeMutableRawBufferPointer(start: b.baseAddress, count: n)
}

func keep(_ a: [UInt8]) -> UnsafeRawBufferPointer {
    let b = bytes(a.count)
    b.copyBytes(from: a)
    return UnsafeRawBufferPointer(b)
}

func keep(_ s: String) -> UnsafeRawBufferPointer { keep(Array(s.utf8)) }
func array(_ b: UnsafeRawBufferPointer) -> [UInt8] { Array(b) }
func array(_ b: UnsafeMutableRawBufferPointer) -> [UInt8] { Array(b) }
func string(_ b: UnsafeRawBufferPointer) -> String { String(decoding: b, as: UTF8.self) }
func arena(_ n: Int = 1 << 20) -> StorageArena { StorageArena(bytes(n)) }
func dma(_ n: Int, at physical: UInt64 = 0x8000_0000) -> DMABuffer { DMABuffer(cpu: bytes(n, alignment: 4096), physical: physical) }

func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> UInt64($0 * 8)) } }
func be(_ v: UInt64, _ n: Int) -> [UInt8] { le(v, n).reversed() }
func le16(_ v: Int) -> [UInt8] { le(UInt64(v), 2) }
func le32(_ v: Int) -> [UInt8] { le(UInt64(v), 4) }
func le64(_ v: UInt64) -> [UInt8] { le(v, 8) }
func be16(_ v: Int) -> [UInt8] { be(UInt64(v), 2) }
func be32(_ v: Int) -> [UInt8] { be(UInt64(v), 4) }
func getLE(_ a: [UInt8], _ o: Int, _ n: Int = 4) -> Int { (0..<n).reduce(0) { $0 | Int(a[o + $1]) << ($1 * 8) } }
func getBE(_ a: [UInt8], _ o: Int, _ n: Int = 4) -> Int { (0..<n).reduce(0) { $0 << 8 | Int(a[o + $1]) } }
func putLE(_ a: inout [UInt8], _ o: Int, _ v: Int, _ n: Int = 4) { a.replaceSubrange(o..<(o + n), with: le(UInt64(v), n)) }

func rendered(_ body: (inout TextWriter) -> Void) -> String {
    var w = TextWriter(storage: bytes(65536))
    body(&w)
    return string(w.written)
}

/// One tick per microsecond. Time advances on every look.
final class MockClock: DriverClock {
    var t: UInt64 = 0
    var step: UInt64 = 100
    var onTick: (() -> Void)?
    var ticksPerSecond: UInt64 { 1_000_000 }
    func now() -> UInt64 { t += step; onTick?(); return t }
    func relax() {}
}

final class MockRegs: RegisterAccess {
    var apertureByteCount: UInt64
    var words: [UInt64: UInt32] = [:]
    var writes: [(UInt64, UInt32)] = []
    var onRead: ((UInt64) -> UInt32?)?
    var onWrite: ((UInt64, UInt32) -> Void)?
    init(_ size: UInt64 = 0x10000) { apertureByteCount = size }
    subscript(_ o: UInt64) -> UInt32 {
        get { words[o] ?? 0 }
        set { words[o] = newValue }
    }
    func read32(_ o: UInt64) -> UInt32 {
        check(o + 4 <= apertureByteCount && o % 4 == 0, "read at \(o)")
        return onRead?(o) ?? self[o]
    }
    func write32(_ v: UInt32, _ o: UInt64) {
        check(o + 4 <= apertureByteCount && o % 4 == 0, "write at \(o)")
        writes.append((o, v))
        words[o] = v
        onWrite?(o, v)
    }
    func barrier() {}
    func relax() {}
}

final class MockChannel: MessageChannel {
    var sent: [[UInt8]] = []
    var inbox: [[UInt8]] = []
    var reply: (([UInt8]) -> [[UInt8]])?
    func send(_ m: UnsafeRawBufferPointer) -> DriverStatus {
        let a = Array(m)
        sent.append(a)
        if let reply { inbox += reply(a) }
        return .success
    }
    func receive(into b: UnsafeMutableRawBufferPointer) -> Int? {
        guard !inbox.isEmpty else { return nil }
        let m = inbox.removeFirst()
        check(m.count <= b.count)
        b.copyBytes(from: m)
        return m.count
    }
}

func string(_ s: StaticString) -> String { string(Bytes.view(s)) }

/// Records resource requests as "clock core on", "pin perst 1", and so on.
final class MockResources: DeviceResources {
    var log: [String] = []
    var pins: [String: Bool] = [:]
    var rates: [String: UInt64] = [:]
    var failing: Set<String> = []
    private func note(_ kind: String, _ name: String, _ value: String) -> DriverStatus {
        log.append("\(kind) \(name) \(value)")
        return failing.contains(name) ? .fault : .success
    }
    func has(_ entry: String) -> Bool { log.contains(entry) }
    func setClock(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus { note("clock", string(name), on ? "on" : "off") }
    func setClockRate(_ name: StaticString, hertz: UInt64) -> UInt64? {
        guard note("rate", string(name), "\(hertz)") == .success else { return nil }
        rates[string(name)] = hertz
        return hertz
    }
    func setReset(_ name: StaticString, asserted: Bool) -> DriverStatus { note("reset", string(name), asserted ? "1" : "0") }
    func setSupply(_ name: StaticString, on: Bool) -> DriverStatus { note("supply", string(name), on ? "on" : "off") }
    func setSupplyVoltage(_ name: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus {
        note("volts", string(name), "\(minimumMicrovolts)")
    }
    func setPowerDomain(_ name: StaticString, on: Bool) -> DriverStatus { note("domain", string(name), on ? "on" : "off") }
    func setPin(_ name: StaticString, active: Bool) -> DriverStatus {
        let s = note("pin", string(name), active ? "1" : "0")
        if s == .success { pins[string(name)] = active }
        return s
    }
    func pin(_ name: StaticString) -> Bool? { pins[string(name)] }
    func selectPins(_ state: StaticString) -> DriverStatus { note("pins", string(state), "on") }
}

/// Device memory that a simulated device can look up by address.
final class MockDMA: DeviceDMA {
    var next: UInt64
    var live: [UInt64: DMABuffer] = [:]
    var limit = Int.max
    var used = 0
    init(at base: UInt64 = 0x8000_0000) { next = base }
    func allocate(bytes n: Int, alignment: Int) -> DMABuffer? {
        guard n > 0, used + n <= limit else { return nil }
        let a = UInt64(max(alignment, 64))
        next = (next + a - 1) & ~(a - 1)
        let b = DMABuffer(cpu: bytes(n, alignment: 4096), physical: next)
        live[next] = b
        next += (UInt64(n) + 4095) & ~4095
        used += n
        return b
    }
    func free(_ b: DMABuffer) {
        check(live.removeValue(forKey: b.device) != nil, "double free")
        used -= b.cpu.count
    }
    func syncForDevice(_ b: DMABuffer) {}
    func syncForCPU(_ b: DMABuffer) {}
    func at(_ address: UInt64, _ n: Int) -> UnsafeMutableRawBufferPointer {
        for (base, b) in live where address >= base && address + UInt64(n) <= base + b.length {
            return Bytes.part(b.cpu, Int(address - base), n)
        }
        fatalError("device access outside live memory at \(String(address, radix: 16))")
    }
    func r32(_ a: UInt64) -> UInt32 { Bytes.r32(Bytes.frozen(at(a, 4)), 0) }
    func r64(_ a: UInt64) -> UInt64 { Bytes.r64(Bytes.frozen(at(a, 8)), 0) }
    func w32(_ a: UInt64, _ v: UInt32) { Bytes.w32(v, at(a, 4), 0) }
    func w64(_ a: UInt64, _ v: UInt64) { Bytes.w64(v, at(a, 8), 0) }
    func read(_ a: UInt64, _ n: Int) -> [UInt8] { Array(at(a, n)) }
    func write(_ a: UInt64, _ d: [UInt8]) { if !d.isEmpty { at(a, d.count).copyBytes(from: d) } }
}

final class MockIOMMU: IOMMUDriver {
    var kind = IOMMUKind.armSMMUv2
    var pageSize: UInt64 = 4096
    var domains: Set<UInt32> = []
    var streams: [UInt32: UInt32] = [:]
    var maps: [UInt32: [(UInt64, UInt64, UInt64)]] = [:]
    var nextID: UInt32 = 1
    func createDomain() -> UInt32? { nextID += 1; domains.insert(nextID); return nextID }
    func destroyDomain(_ d: UInt32) -> DriverStatus {
        guard domains.remove(d) != nil else { return .invalidArgument }
        maps[d] = nil
        return .success
    }
    func attach(stream: UInt32, to d: UInt32) -> DriverStatus {
        guard domains.contains(d) else { return .invalidArgument }
        streams[stream] = d
        return .success
    }
    func detach(stream: UInt32) -> DriverStatus { streams.removeValue(forKey: stream) == nil ? .invalidArgument : .success }
    func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        guard domains.contains(domain) else { return .invalidArgument }
        maps[domain, default: []].append((deviceAddress, physicalAddress, length))
        return .success
    }
    func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus {
        guard let i = maps[domain]?.firstIndex(where: { $0.0 == deviceAddress }) else { return .invalidArgument }
        maps[domain]!.remove(at: i)
        return .success
    }
    func invalidate(domain: UInt32) -> DriverStatus { .success }
    func translate(_ d: UInt32, _ a: UInt64) -> UInt64? {
        maps[d]?.first { a >= $0.0 && a < $0.0 + $0.2 }.map { $0.1 + (a - $0.0) }
    }
}

final class MockFirmware: FirmwareStore {
    var files: [String: UnsafeRawBufferPointer] = [:]
    var asked: [String] = []
    init(_ f: [String: [UInt8]] = [:]) { for (k, v) in f { files[k] = keep(v) } }
    func image(_ path: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
        asked.append(string(path))
        return files[string(path)]
    }
}

final class MockRandom: RandomSource {
    var state: UInt64
    var queued: [[UInt8]] = []
    var fail = false
    init(_ seed: UInt64 = 0x1234_5678) { state = seed }
    func fill(_ out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        if fail { return .notReady }
        if !queued.isEmpty {
            let q = queued.removeFirst()
            check(q.count == out.count, "random length \(out.count)")
            out.copyBytes(from: q)
            return .success
        }
        for i in 0..<out.count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            out[i] = UInt8(truncatingIfNeeded: state >> 56)
        }
        return .success
    }
}
