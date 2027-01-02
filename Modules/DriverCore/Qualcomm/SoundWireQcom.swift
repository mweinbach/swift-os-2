/// Fixed frame layout of each controller port, in the encoding the device
/// tree uses: intervals and word lengths are stored minus one and 0xff
/// marks an unused field.
public struct SoundWireQcomLayout {
    public static var maxPorts: Int { 24 }
    public private(set) var count = 0
    var interval = [24 of UInt16](repeating: 0)
    var off1 = [24 of UInt8](repeating: 0xff)
    var off2 = [24 of UInt8](repeating: 0xff)
    var pack = [24 of UInt8](repeating: 0xff)
    var word = [24 of UInt8](repeating: 0xff)
    var hStart = [24 of UInt8](repeating: 0xff)
    var hStop = [24 of UInt8](repeating: 0xff)
    var lane = [24 of UInt8](repeating: 0xff)
    var group = [24 of UInt8](repeating: 0xff)

    /// Raw `qcom,ports-*` properties. `intervals` is the big-endian 16-bit
    /// `qcom,ports-sinterval`, or the byte form when `narrowIntervals`.
    public init?(intervals: UnsafeRawBufferPointer, narrowIntervals: Bool = false,
                 offset1: UnsafeRawBufferPointer, offset2: UnsafeRawBufferPointer,
                 packMode: UnsafeRawBufferPointer = Bytes.empty, wordLength: UnsafeRawBufferPointer = Bytes.empty,
                 hStart hs: UnsafeRawBufferPointer = Bytes.empty, hStop he: UnsafeRawBufferPointer = Bytes.empty,
                 laneControl: UnsafeRawBufferPointer = Bytes.empty, groupCount: UnsafeRawBufferPointer = Bytes.empty) {
        let n = offset1.count
        guard n > 0, n <= 24, offset2.count == n, intervals.count == n * (narrowIntervals ? 1 : 2) else { return nil }
        func fits(_ b: UnsafeRawBufferPointer) -> Bool { b.count == 0 || b.count == n }
        guard fits(packMode), fits(wordLength), fits(hs), fits(he), fits(laneControl), fits(groupCount) else { return nil }
        func at(_ b: UnsafeRawBufferPointer, _ i: Int) -> UInt8 { b.count == 0 ? 0xff : b[i] }
        var i = 0
        while i < n {
            interval[i] = narrowIntervals ? UInt16(intervals[i]) : Bytes.r16be(intervals, i * 2)
            off1[i] = offset1[i]; off2[i] = offset2[i]
            pack[i] = at(packMode, i); word[i] = at(wordLength, i)
            hStart[i] = at(hs, i); hStop[i] = at(he, i)
            lane[i] = at(laneControl, i); group[i] = at(groupCount, i)
            i += 1
        }
        count = n
    }

    /// Layout of both speaker buses on Glymur.
    public static var glymurSpeakers: SoundWireQcomLayout {
        let si: [17 of UInt16] = [7, 0x1f, 0x3f, 7, 0x1f, 0x3f, 0xc8, 0xff, 0xff, 0xff, 0xff, 0xf, 0xf, 0x31f, 0x31f, 0xf, 0xf]
        let o1: [17 of UInt8] = [1, 3, 5, 2, 4, 0x15, 0, 0xff, 0xff, 0xff, 0xff, 6, 0xd, 0, 0x19, 6, 6]
        let o2: [17 of UInt8] = [0xff, 7, 0x1f, 0xff, 7, 0x1f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]
        let pk: [17 of UInt8] = [0, 1, 1, 0, 1, 1, 0, 0, 0, 0, 0, 1, 1, 0, 0, 1, 1]
        var l = SoundWireQcomLayout()
        l.count = 17
        var i = 0
        while i < 17 {
            l.interval[i] = si[i]; l.off1[i] = o1[i]; l.off2[i] = o2[i]; l.pack[i] = pk[i]
            if i == 6 { l.word[i] = 8; l.hStart[i] = 8; l.hStop[i] = 8 }
            if i == 13 || i == 14 { l.word[i] = 0x18; l.hStart[i] = 0xf; l.hStop[i] = 0xf }
            i += 1
        }
        return l
    }

    init() {}

    public func transport(port: UInt8) -> SoundWireTransport? {
        guard port >= 1, Int(port) <= count else { return nil }
        let i = Int(port) - 1
        guard off1[i] != 0xff else { return nil }
        func opt(_ v: UInt8) -> UInt8? { v == 0xff ? nil : v }
        let window = hStart[i] != 0xff && hStop[i] != 0xff
        return SoundWireTransport(interval: Int(interval[i]) + 1, offset1: off1[i], offset2: opt(off2[i]),
                                  bitsPerSample: word[i] == 0xff ? 1 : word[i] &+ 1,
                                  blockPacking: opt(pack[i]), groupCount: opt(group[i]),
                                  hStart: window ? hStart[i] : nil, hStop: window ? hStop[i] : nil, lane: opt(lane[i]))
    }
}

public enum SoundWireQcomStep: UInt8 { case idle, pins, clock, version, link, running }

/// Qualcomm SoundWire master, versions 2.0 and 3.1, using the command FIFO
/// of execution environment 1.
public struct SoundWireQcom<R: RegisterAccess, K: DriverClock, P: DeviceResources>: SoundWireController {
    public var registers: R
    public var clock: K
    public var resources: P
    public let layout: SoundWireQcomLayout
    public let frame = SoundWireFrame(rows: 50, columns: 16)!
    public var bitRate: UInt32 { 9_600_000 }
    public var enumeratesInHardware: Bool { true }
    public private(set) var step = SoundWireQcomStep.idle
    public private(set) var version: UInt32 = 0
    public private(set) var controllerID: UInt32 = 0
    public private(set) var ports = 0
    /// Raw status behind the last failure.
    public private(set) var lastError: UInt32 = 0
    public private(set) var errors: UInt32 = 0
    var portBase: UInt64 = 0x1224
    var depth: UInt32 = 1
    var writeID: UInt32 = 0
    var readID: UInt32 = 0
    var clocked = false

    static var window: UInt64 { 0x5000 }
    static var errorBits: UInt32 { 0x1bf8 }
    static var doneBit: UInt32 { 0x400 }

    public init?(registers: R, clock: K, resources: P, layout: SoundWireQcomLayout = .glymurSpeakers) {
        guard registers.apertureByteCount >= 0x5100 else { return nil }
        self.registers = registers; self.clock = clock; self.resources = resources; self.layout = layout
    }

    mutating func waitFor(_ o: UInt64, _ us: UInt64, _ ok: (UInt32) -> Bool) -> UInt32? {
        var r = registers, v: UInt32 = 0
        let hit = clock.wait(microseconds: us) { v = r.read32(o); return ok(v) }
        registers = r
        if !hit { lastError = v; return nil }
        return v
    }

    public mutating func start() -> DriverStatus {
        step = .pins
        var s = resources.selectPins("default")
        guard s == .success || s == .unsupported else { return s }
        step = .clock
        if !clocked {
            s = resources.setClock("iface", on: true)
            guard s == .success else { return s }
            clocked = true
        }
        step = .version
        version = registers.read32(0)
        if version >> 24 == 2 { portBase = 0x1124 } else if version >> 24 == 3 { portBase = 0x1224 } else {
            lastError = version; stop(); return .unsupported
        }
        controllerID = registers.read32(0x104)
        if registers.read32(4) & 1 != 0 {
            registers.write32(1, 8)
            clock.delay(microseconds: 100)
        }
        step = .link
        registers.write32(UInt32(frame.code), 0x101c)
        registers.write32(1, 0x500)
        registers.modify32(0x1048, clear: 0x3e_0000, set: 0x3e_0000)
        registers.write32(1, 0x18)
        registers.write32(1, Self.window + 0x60)
        // Seven retries, and an ignored command does not stall the FIFO.
        registers.write32(0x8000_0007, 0x314)
        registers.write32(1, 4)
        registers.write32(2, 4)
        registers.write32(0xffff_ffff, Self.window + 8)
        registers.write32(0x1ffff, Self.window + 4)
        registers.write32(3, 4)
        guard waitFor(Self.window + 0x64, 60_000, { $0 & 1 != 0 }) != nil else { stop(); return .timedOut }
        let p = registers.read32(0x100)
        ports = min(Int(p & 0x1f) + Int((p >> 5) & 0x1f), SoundWireQcomLayout.maxPorts)
        let d = version >> 24 == 3 ? (p >> 10) & 0xff : (p >> 10) & 0x1f
        // The occupancy counter is five bits wide.
        depth = max(1, min(d, 31))
        step = .running
        return .success
    }

    public mutating func stop() {
        guard clocked else { return }
        if step == .link || step == .running {
            registers.write32(0, Self.window + 4)
            registers.write32(0, 4)
        }
        _ = resources.setClock("iface", on: false)
        clocked = false
        if step == .running { step = .idle }
    }

    // MARK: Commands

    func command(_ n: UInt8, _ r: UInt16, _ id: UInt32, _ v: UInt8) -> UInt32 {
        UInt32(v) << 24 | UInt32(n & 0xf) << 20 | id << 16 | UInt32(r)
    }

    mutating func room(_ limit: UInt32) -> Bool {
        waitFor(Self.window + 0x50, 20_000, { ($0 >> 8) & 0x1f < limit }) != nil
    }

    /// Takes FIFO and command errors off the status register.
    mutating func commandFailed() -> Bool {
        let e = registers.read32(Self.window) & 0x8_00f0
        guard e != 0 else { return false }
        registers.write32(e, Self.window + 8)
        errors |= e; lastError = e
        if e & 0xc0 != 0 { registers.write32(1, 0x308) }
        // Peripherals ignore writes to some fixed registers; that is recorded only.
        return e & 0xf0 != 0
    }

    public mutating func write(device n: UInt8, register r: UInt16, _ v: UInt8) -> DriverStatus {
        guard step == .running else { return .notReady }
        guard n <= 11 || n == 15 else { return .invalidArgument }
        guard room(depth) else { return .timedOut }
        _ = commandFailed()
        if n == 15 {
            registers.write32(Self.doneBit, Self.window + 8)
            registers.write32(command(n, r, 15, v), Self.window + 0x20)
            guard waitFor(Self.window, 100_000, { $0 & 0x400 != 0 }) != nil else { _ = commandFailed(); return .timedOut }
            registers.write32(Self.doneBit, Self.window + 8)
            return .success
        }
        writeID = (writeID + 1) % 15
        registers.write32(command(n, r, writeID, v), Self.window + 0x20)
        // Writes have no completion, so drain the FIFO to catch errors here.
        guard room(1) else { return .timedOut }
        return commandFailed() ? .fault : .success
    }

    public mutating func read(device n: UInt8, register r: UInt16) -> UInt8? {
        guard step == .running, n <= 11 else { return nil }
        readID = (readID + 1) % 15
        var attempt = 0
        while attempt < 3 {
            attempt += 1
            guard room(1) else { return nil }
            _ = commandFailed()
            registers.write32(command(n, r, readID, 1), Self.window + 0x24)
            guard waitFor(Self.window + 0x50, 20_000, { ($0 >> 16) & 0x1f != 0 }) != nil else {
                _ = commandFailed()
                registers.write32(1, 0x308)
                return nil
            }
            let v = registers.read32(Self.window + 0x40)
            if (v >> 8) & 0xf == readID { return UInt8(truncatingIfNeeded: v) }
            lastError = v
            registers.write32(1, 0x308)
            clock.delay(microseconds: 500)
        }
        return nil
    }

    // MARK: Bus state

    public mutating func presence(_ n: UInt8) -> SoundWirePresence {
        guard step == .running, n <= 11 else { return .absent }
        return SoundWirePresence(rawValue: UInt8((registers.read32(0x1090) >> (UInt32(n) * 2)) & 3)) ?? .absent
    }

    public mutating func hardwareID(_ n: UInt8) -> SoundWireID? {
        guard step == .running, n >= 1, n <= 11 else { return nil }
        let o = 0x530 + UInt64(n) * 8
        let hi = UInt64(registers.read32(o).byteSwapped)
        let lo = UInt64(UInt16(truncatingIfNeeded: registers.read32(o + 4)).byteSwapped)
        return SoundWireID(hi << 16 | lo)
    }

    public mutating func activeBank() -> UInt8 { step == .running ? UInt8(registers.read32(0x104c) & 1) : 0 }

    public mutating func service() -> UInt32 {
        guard step == .running else { return 0 }
        let v = registers.read32(Self.window) & ~Self.doneBit
        guard v != 0 else { return 0 }
        registers.write32(v, Self.window + 8)
        errors |= v & Self.errorBits
        if v & 0xc0 != 0 { registers.write32(1, 0x308) }
        return v
    }

    // MARK: Ports

    public func transport(port: UInt8) -> SoundWireTransport? { layout.transport(port: port) }

    public mutating func setFrame(_ f: SoundWireFrame, bank: UInt8) -> DriverStatus {
        guard step == .running else { return .notReady }
        guard bank < 2 else { return .invalidArgument }
        registers.modify32(0x101c + 0x40 * UInt64(bank), clear: 0xff, set: UInt32(f.code))
        return .success
    }

    public mutating func configure(port: UInt8, bank: UInt8, _ t: SoundWireTransport, channels: UInt8) -> DriverStatus {
        guard step == .running else { return .notReady }
        guard port >= 1, Int(port) <= ports, bank < 2, t.isValid else { return .invalidArgument }
        let base = portBase + 0x100 * UInt64(port - 1), b = base + 0x40 * UInt64(bank)
        let si = UInt32(t.interval - 1)
        registers.write32(UInt32(t.bitsPerSample - 1), base + 8)
        if si > 0xff || registers.read32(b + 0x18) != 0 { registers.write32(si >> 8, b + 0x18) }
        if let l = t.lane { registers.write32(UInt32(l), b + 4) }
        if let g = t.groupCount { registers.write32(UInt32(g), b + 0xc) }
        registers.write32(UInt32(t.hStop ?? 15) << 4 | UInt32(t.hStart ?? 0), b + 0x10)
        if let p = t.blockPacking { registers.write32(UInt32(p), b + 0x14) }
        registers.write32(UInt32(channels) << 24 | UInt32(t.offset2 ?? 0) << 16 | UInt32(t.offset1) << 8 | (si & 0xff), b)
        return .success
    }
}
