// Peripherals inside Qualcomm SPMI PMICs: identity, power key, real-time
// clock, temperature alarm, and scratch memory. `start` only reads.

/// Identity registers of a PMIC's primary slave address.
public struct PMICIdentity: Equatable {
    public var model: UInt8
    public var major: UInt8
    public var minor: UInt8

    public static func read<S: SPMIController>(_ bus: inout S, slave: UInt8) -> PMICIdentity? {
        guard let v = bus.spmiRead(slave, 0x102, count: 4), (v >> 16) & 0xff == 0x51 else { return nil }
        return PMICIdentity(model: UInt8(truncatingIfNeeded: v >> 24), major: UInt8(truncatingIfNeeded: v >> 8),
                            minor: UInt8(truncatingIfNeeded: v))
    }

    public var name: StaticString {
        switch model {
        case 0x2f: return "pmk8350"
        case 0x45: return "pm8550vs"
        case 0x46: return "pm8550ve"
        case 0x49: return "pm8550"
        case 0x4a: return "pmk8550"
        case 0x5c: return "pmk8850"
        case 0x5d: return "pmh0101"
        case 0x5f: return "smb2370"
        case 0x60: return "pmh0104"
        case 0x61: return "pmh0110"
        case 0x62: return "pmcx0102"
        default: return "unknown"
        }
    }
}

/// Register access and diagnostics shared by PMIC peripheral drivers.
public struct PMICBlock<S: SPMIController> {
    public var bus: S
    public let slave: UInt8
    public let base: UInt16
    public internal(set) var ready = false
    /// Outcome of the last operation.
    public internal(set) var status = DriverStatus.notReady
    /// Register of the last failure, and the unexpected value found there.
    public internal(set) var failedRegister: UInt16 = 0
    public internal(set) var failedValue: UInt32 = 0

    init(_ bus: S, _ slave: UInt8, _ base: UInt16) { self.bus = bus; self.slave = slave; self.base = base }

    @discardableResult
    mutating func note(_ s: DriverStatus, at offset: UInt16 = 0, _ value: UInt32 = 0) -> DriverStatus {
        status = s
        if s != .success { failedRegister = base &+ offset; failedValue = value }
        return s
    }

    mutating func begin() -> Bool {
        ready = false
        guard base & 0xff == 0 else { note(.invalidArgument, at: 0, UInt32(base)); return false }
        return true
    }

    mutating func finish() -> DriverStatus { ready = true; return note(.success) }

    mutating func get(_ o: UInt16, _ n: Int = 1) -> UInt64? {
        var v: UInt64 = 0
        let s = withUnsafeMutableBytes(of: &v) { bus.read(slave: slave, register: base &+ o, into: Bytes.part($0, 0, n)) }
        note(s, at: o)
        return s == .success ? UInt64(littleEndian: v) : nil
    }

    mutating func byte(_ o: UInt16) -> UInt8? { get(o).map { UInt8(truncatingIfNeeded: $0) } }

    @discardableResult
    mutating func put(_ o: UInt16, _ v: UInt64, _ n: Int = 1) -> DriverStatus {
        note(bus.spmiWrite(slave, base &+ o, v, count: n), at: o)
    }

    @discardableResult
    mutating func update(_ o: UInt16, _ mask: UInt8, _ v: UInt8) -> DriverStatus {
        guard let old = byte(o) else { return status }
        let new = (old & ~mask) | (v & mask)
        return new == old ? .success : put(o, UInt64(new))
    }

    public func describe(_ label: StaticString, to w: inout TextWriter) {
        w.text(label); w.kv("slave", Int(slave)); w.kv("at", hex: UInt64(base))
        w.kv("status", status.label)
        if status != .success { w.kv("reg", hex: UInt64(failedRegister)); w.kv("value", hex: UInt64(failedValue)) }
    }
}

// MARK: - Power key

public enum PMICKeyKind: UInt8, Equatable {
    case power, reset, legacyPower, legacyReset

    public init?(compatible c: UnsafeRawBufferPointer) {
        if Bytes.equal(c, "qcom,pmk8350-pwrkey") { self = .power }
        else if Bytes.equal(c, "qcom,pmk8350-resin") { self = .reset }
        else if Bytes.equal(c, "qcom,pm8941-pwrkey") { self = .legacyPower }
        else if Bytes.equal(c, "qcom,pm8941-resin") { self = .legacyReset }
        else { return nil }
    }

    var legacy: Bool { self == .legacyPower || self == .legacyReset }
    /// Bit in the status register, which is also the interrupt source.
    public var source: UInt8 {
        switch self {
        case .power: return 7
        case .reset: return 6
        case .legacyPower: return 0
        case .legacyReset: return 1
        }
    }
}

public enum PMICKeyEvent: UInt8, Equatable {
    case none, pressed, released
    /// The key went down and up again between two looks.
    case tapped
}

/// Power or reset key on the PMIC power-on block.
public struct PMICPowerKey<S: SPMIController> {
    public private(set) var block: PMICBlock<S>
    public let kind: PMICKeyKind
    /// `linux,code`; 116 is the power key.
    public let code: UInt32
    let sequencer: UInt16?
    public private(set) var subtype: UInt8 = 0
    public private(set) var isPressed = false
    /// Hardware debounce time, also used to ignore bounce after release.
    public var debounceMicroseconds: UInt64 = 0
    private var quietUntil: UInt64 = 0
    private var pressedAt: UInt64 = 0
    /// How long the last completed press lasted.
    public private(set) var heldMicroseconds: UInt64 = 0

    /// `base` is the first `reg` of the parent `pon` node and `sequencer`
    /// the second (`pbs`), when present.
    public init(_ bus: S, slave: UInt8, base: UInt16, sequencer: UInt16? = nil,
                kind: PMICKeyKind = .power, code: UInt32 = 116) {
        block = PMICBlock(bus, slave, base)
        self.sequencer = sequencer; self.kind = kind; self.code = code
    }

    public var interrupt: SPMIInterrupt? {
        SPMIInterrupt(slave: UInt32(block.slave), peripheral: UInt32(block.base >> 8), source: UInt32(kind.source))
    }

    private var debounceMask: UInt8 { subtype >= 4 ? 0xf : 0x7 }

    public mutating func start() -> DriverStatus {
        guard block.begin() else { return block.status }
        guard let t = block.byte(0x05) else { return block.status }
        subtype = t
        guard kind.legacy ? (1...5).contains(t) : t == 9 else { return block.note(.unsupported, at: 0x05, UInt32(t)) }
        debounceMicroseconds = 0
        let control: UInt16? = kind.legacy ? block.base : sequencer
        // The sequencer block may be hidden; debounce is then left to hardware.
        if let control, control & 0xff == 0, let v = block.bus.spmiByte(block.slave, control + 0x71) {
            debounceMicroseconds = 2_000_000 >> UInt64(debounceMask - (v & debounceMask))
        }
        guard let now = sample() else { return block.status }
        isPressed = now
        quietUntil = 0
        return block.finish()
    }

    public mutating func sample() -> Bool? { block.byte(0x10).map { $0 & (1 << kind.source) != 0 } }

    /// Programs debounce and pull-up on first and second generation blocks.
    public mutating func configure(debounceMicroseconds us: UInt32 = 15625, pullUp: Bool) -> DriverStatus {
        guard block.ready else { return .notReady }
        guard kind.legacy else { return block.note(.unsupported) }
        let shift: UInt64 = subtype >= 4 ? 14 : 6
        guard us > 0, us <= 2_000_000 else { return block.note(.invalidArgument) }
        let steps = (UInt64(us) << shift) / 1_000_000
        guard steps > 0 else { return block.note(.invalidArgument) }
        let v = UInt8(min(63 - steps.leadingZeroBitCount, Int(debounceMask)))
        var s = block.update(0x71, debounceMask, v)
        let pull: UInt8 = kind == .legacyPower ? 2 : 1
        if s == .success { s = block.update(0x70, pull, pullUp ? pull : 0) }
        if s == .success { debounceMicroseconds = 2_000_000 >> UInt64(debounceMask - v) }
        return s
    }

    /// Reports a change since the last call. Pass `interrupted` when the
    /// key's interrupt fired, so a press too short to observe still counts.
    public mutating func poll(now: UInt64, interrupted: Bool = false) -> PMICKeyEvent {
        guard block.ready, now >= quietUntil, let down = sample() else { return .none }
        switch (isPressed, down) {
        case (false, true):
            isPressed = true; pressedAt = now
            return .pressed
        case (true, false):
            isPressed = false
            heldMicroseconds = now >= pressedAt ? now - pressedAt : 0
            quietUntil = now &+ debounceMicroseconds
            return .released
        case (false, false) where interrupted:
            heldMicroseconds = 0
            quietUntil = now &+ debounceMicroseconds
            return .tapped
        default:
            return .none
        }
    }
}

// MARK: - Real-time clock

public enum PMICClockMode: UInt8, Equatable {
    /// `write` is refused.
    case readOnly
    /// `write` adjusts the offset and leaves the counter alone.
    case offset
    /// `write` reprograms the counter (`allow-set-time`).
    case counter
}

/// 32-bit seconds counter. Most boards keep it free-running and store the
/// difference to Unix time elsewhere.
public struct PMICClock<S: SPMIController>: RealTimeClockDriver {
    public private(set) var block: PMICBlock<S>
    public let mode: PMICClockMode
    let alarmBase: UInt16?
    /// Added to the counter modulo 2^32.
    public private(set) var offset: UInt32
    /// The offset changed and has not been stored.
    public var offsetDirty = false
    public private(set) var running = false

    /// Pass `alarm: nil` for `qcom,no-alarm`.
    public init(_ bus: S, slave: UInt8, base: UInt16, alarm: UInt16? = nil,
                mode: PMICClockMode = .readOnly, offset: UInt32 = 0) {
        block = PMICBlock(bus, slave, base)
        alarmBase = alarm; self.mode = mode; self.offset = offset
    }

    /// Offset from the four-byte `offset` nvmem cell.
    public static func offset(cell: UnsafeRawBufferPointer) -> UInt32? {
        cell.count == 4 ? Bytes.le32(cell, 0) : nil
    }

    /// Offset from the 12-byte UEFI variable `RTCInfo`
    /// (882f8c2b-9646-435f-8de5-f208ff80c1bd), which counts from the GPS epoch.
    public static func offset(uefi info: UnsafeRawBufferPointer) -> UInt32? {
        info.count == 12 ? Bytes.r32(info, 0) &+ 315_964_800 : nil
    }

    public func storeOffset(cell: UnsafeMutableRawBufferPointer) -> Bool {
        cell.count == 4 && Bytes.putLE(UInt64(offset), width: 4, into: cell, at: 0)
    }

    /// Updates the offset inside an existing `RTCInfo` value.
    public func storeOffset(uefi info: UnsafeMutableRawBufferPointer) -> Bool {
        info.count == 12 && Bytes.putLE(UInt64(offset &- 315_964_800), width: 4, into: info, at: 0)
    }

    public mutating func setOffset(_ value: UInt32) { offset = value }

    public mutating func start() -> DriverStatus {
        guard block.begin() else { return block.status }
        if let a = alarmBase, a & 0xff != 0 { return block.note(.invalidArgument, at: 0, UInt32(a)) }
        guard let c = block.byte(0x46) else { return block.status }
        running = c & 0x80 != 0
        return block.finish()
    }

    /// Starts a stopped counter.
    public mutating func enable() -> DriverStatus {
        guard block.ready else { return .notReady }
        guard mode != .readOnly else { return block.note(.denied) }
        let s = block.update(0x46, 0x80, 0x80)
        if s == .success { running = true }
        return s
    }

    public mutating func counter() -> UInt32? {
        guard block.ready, let v = block.get(0x48, 4), let low = block.byte(0x48) else { return nil }
        // The bytes are not latched together, so a carry spoils the read.
        if low < UInt8(truncatingIfNeeded: v) { return block.get(0x48, 4).map { UInt32(truncatingIfNeeded: $0) } }
        return UInt32(truncatingIfNeeded: v)
    }

    public mutating func read() -> UInt64? {
        guard running else { block.note(.notReady, at: 0x46); return nil }
        return counter().map { UInt64($0 &+ offset) }
    }

    public mutating func write(seconds: UInt64) -> DriverStatus {
        guard block.ready else { return .notReady }
        guard mode != .readOnly else { return block.note(.denied) }
        guard seconds <= UInt64(UInt32.max) else { return block.note(.invalidArgument) }
        let target = UInt32(seconds)
        if mode == .offset {
            guard running, let raw = counter() else { return block.note(.notReady, at: 0x46) }
            let next = target &- raw
            if next != offset { offset = next; offsetDirty = true }
            return .success
        }
        var armed = false
        if let a = alarmBase {
            guard let c = block.byte((a &- block.base) &+ 0x46) else { return block.status }
            armed = c & 0x80 != 0
            if armed, block.put((a &- block.base) &+ 0x46, UInt64(c & 0x7f)) != .success { return block.status }
        }
        var s = block.update(0x46, 0x80, 0)
        if s == .success {
            // Clearing the low byte first keeps it from carrying mid-update.
            let raw = UInt64(target &- offset)
            s = block.put(0x40, 0)
            if s == .success { s = block.put(0x41, raw >> 8, 3) }
            if s == .success { s = block.put(0x40, raw & 0xff) }
            let resumed = block.update(0x46, 0x80, 0x80)
            running = resumed == .success
            if s == .success { s = resumed }
        }
        if armed, let a = alarmBase {
            let r = block.update((a &- block.base) &+ 0x46, 0x80, 0x80)
            if s == .success { s = r }
        }
        return s
    }

    public mutating func alarm() -> (seconds: UInt64, enabled: Bool)? {
        guard block.ready, let a = alarmBase, let v = block.get((a &- block.base) &+ 0x40, 4),
              let c = block.byte((a &- block.base) &+ 0x46) else { return nil }
        return (UInt64(UInt32(truncatingIfNeeded: v) &+ offset), c & 0x80 != 0)
    }

    /// Arms the alarm, or disarms it with nil.
    public mutating func setAlarm(_ seconds: UInt64?) -> DriverStatus {
        guard block.ready else { return .notReady }
        guard let a = alarmBase else { return block.note(.unsupported) }
        guard mode != .readOnly else { return block.note(.denied) }
        if let seconds, seconds > UInt64(UInt32.max) { return block.note(.invalidArgument) }
        let o = a &- block.base
        var s = block.update(o &+ 0x46, 0x80, 0)
        guard s == .success, let seconds else { return s }
        s = block.put(o &+ 0x40, UInt64(UInt32(seconds) &- offset), 4)
        return s == .success ? block.update(o &+ 0x46, 0x80, 0x80) : s
    }
}

// MARK: - Temperature alarm

public enum PMICThermalKind: UInt8, Equatable { case gen1, gen2, gen2v1, gen2v2, lite }

/// Over-temperature comparator. It reports which of up to three thresholds
/// the die has crossed, so readings are coarse.
public struct PMICThermalAlarm<S: SPMIController>: ThermalSensor {
    public private(set) var block: PMICBlock<S>
    public private(set) var kind = PMICThermalKind.gen1
    public private(set) var revision: UInt16 = 0
    public private(set) var stage = 0
    private var t1: Int32 = 0, t2: Int32 = 0, t3: Int32 = 0
    private var estimate: Int32 = 37000

    public init(_ bus: S, slave: UInt8, base: UInt16) { block = PMICBlock(bus, slave, base) }

    public var zoneCount: Int { 1 }

    /// Threshold of stage 1...3 in millidegrees, zero when absent.
    public func threshold(_ stage: Int) -> Int32 {
        switch stage {
        case 1: return t1
        case 2: return t2
        case 3: return t3
        default: return 0
        }
    }

    public mutating func start() -> DriverStatus {
        guard block.begin() else { return block.status }
        guard let id = block.get(0, 6) else { return block.status }
        let type = UInt8(truncatingIfNeeded: id >> 32), sub = UInt8(truncatingIfNeeded: id >> 40)
        revision = UInt16(truncatingIfNeeded: id)
        guard type == 0x09 else { return block.note(.unsupported, at: 4, UInt32(type)) }
        switch sub {
        case 0x08: kind = .gen1
        case 0x09: kind = revision >> 8 == 0 ? .gen2 : revision >> 8 == 1 ? .gen2v1 : .gen2v2
        case 0xc0: kind = .lite
        default: return block.note(.unsupported, at: 5, UInt32(sub))
        }
        guard loadThresholds() == .success, let now = readStage() else { return block.status }
        stage = now
        estimate = now == 0 ? 37000 : threshold(now)
        return block.finish()
    }

    private mutating func loadThresholds() -> DriverStatus {
        switch kind {
        case .gen2v2:
            guard let v = block.get(0x47, 3) else { return block.status }
            func dac(_ i: UInt64) -> Int32 { 80000 + Int32((v >> (i * 8)) & 0xff) * 625 }
            t1 = dac(0); t2 = dac(1); t3 = dac(2)
        case .lite:
            guard let v = block.get(0x50, 2) else { return block.status }
            t1 = 115_000 + Int32((v >> 2) & 3) * 10000
            t2 = 0
            switch (v >> 10) & 3 {
            case 0: t3 = 135_000
            case 1: t3 = 145_000
            case 2: t3 = 160_000
            default: t3 = 175_000
            }
        default:
            guard let v = block.byte(0x40) else { return block.status }
            let shift = Int32(v & 3) * 5000 - (kind == .gen2v1 ? 15000 : 0)
            t1 = 105_000 + shift; t2 = 125_000 + shift
            t3 = 145_000 + shift + (kind == .gen2v1 ? 10000 : 0)
        }
        return .success
    }

    private mutating func readStage() -> Int? {
        switch kind {
        case .gen1: return block.byte(0x08).map { Int($0 & 3) }
        case .lite: return block.byte(0x10).map { Int($0 & 1) }
        default: return block.byte(0x08).map { min(3, (Int(($0 >> 4) & 7) + 1) / 2) }
        }
    }

    /// Keeps the comparator running.
    public mutating func enable() -> DriverStatus {
        block.ready ? block.put(0x46, 0x80) : .notReady
    }

    /// Moves one threshold on comparators with independent stages.
    public mutating func setThreshold(_ stage: Int, _ millidegrees: Int32) -> DriverStatus {
        guard block.ready else { return .notReady }
        guard kind == .gen2v2 else { return block.note(.unsupported) }
        guard (1...3).contains(stage), millidegrees >= 80000,
              millidegrees <= (stage == 1 ? 119_375 : 159_375) else { return block.note(.invalidArgument) }
        let s = block.put(0x46 + UInt16(stage), UInt64((millidegrees - 80000) / 625))
        return s == .success ? loadThresholds() : s
    }

    public mutating func temperature(zone: Int) -> Int32? {
        guard zone == 0, block.ready, let now = readStage() else { return nil }
        // Place the estimate just past the threshold that was crossed.
        if now > stage { estimate = threshold(now) + 2000 }
        else if now < stage { estimate = threshold(now + 1) - 2000 }
        stage = now
        return estimate
    }
}

// MARK: - Scratch memory

/// A field inside scratch memory, from a cell's `reg` and optional `bits`.
public struct PMICCell: Equatable {
    public var offset: Int
    public var length: Int
    public var bitOffset: Int
    /// Zero selects whole bytes.
    public var bitCount: Int

    public init(offset: Int, length: Int, bitOffset: Int = 0, bitCount: Int = 0) {
        self.offset = offset; self.length = length; self.bitOffset = bitOffset; self.bitCount = bitCount
    }
}

/// Shared scratch memory (SDAM). Offsets are relative to the peripheral
/// and start at 0x40.
public struct PMICScratch<S: SPMIController> {
    public private(set) var block: PMICBlock<S>
    public let writable: Bool
    public private(set) var size = 0

    public init(_ bus: S, slave: UInt8, base: UInt16, writable: Bool = false) {
        block = PMICBlock(bus, slave, base); self.writable = writable
    }

    public mutating func start() -> DriverStatus {
        guard block.begin() else { return block.status }
        guard let v = block.byte(0x44) else { return block.status }
        size = Int(v) * 32
        guard size > 0, size <= 0xc0 else { size = 0; return block.note(.fault, at: 0x44, UInt32(v)) }
        return block.finish()
    }

    private mutating func check(_ offset: Int, _ n: Int) -> DriverStatus {
        guard block.ready else { return .notReady }
        guard n > 0, offset >= 0x40, Bytes.fits(0x40 + size, at: offset, length: n) else {
            return block.note(.invalidArgument, at: 0, UInt32(truncatingIfNeeded: offset))
        }
        return .success
    }

    public mutating func read(at offset: Int, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard check(offset, out.count) == .success else { return block.ready ? .invalidArgument : .notReady }
        let o = UInt16(offset)
        return block.note(block.bus.read(slave: block.slave, register: block.base + o, into: out), at: o)
    }

    public mutating func write(at offset: Int, from data: UnsafeRawBufferPointer) -> DriverStatus {
        guard check(offset, data.count) == .success else { return block.ready ? .invalidArgument : .notReady }
        let o = UInt16(offset)
        // The layout identity and the size byte are fixed.
        guard writable, offset > 0x41, offset > 0x44 || offset + data.count <= 0x44 else {
            return block.note(.denied, at: o)
        }
        return block.note(block.bus.write(slave: block.slave, register: block.base + o, from: data), at: o)
    }

    private mutating func mask(_ c: PMICCell) -> UInt64? {
        guard check(c.offset, c.length) == .success else { return nil }
        let width = c.length * 8
        guard c.length <= 8, c.bitOffset >= 0, c.bitCount >= 0, c.bitOffset < 8,
              c.bitCount <= width - c.bitOffset, c.bitCount > 0 || c.bitOffset == 0 else {
            block.note(.invalidArgument, at: UInt16(c.offset)); return nil
        }
        let bits = c.bitCount == 0 ? width : c.bitCount
        return bits == 64 ? .max : (UInt64(1) << UInt64(bits)) - 1
    }

    public mutating func value(_ c: PMICCell) -> UInt64? {
        guard let m = mask(c), let v = block.get(UInt16(c.offset), c.length) else { return nil }
        return (v >> UInt64(c.bitOffset)) & m
    }

    public mutating func setValue(_ v: UInt64, _ c: PMICCell) -> DriverStatus {
        guard let m = mask(c) else { return block.ready ? .invalidArgument : .notReady }
        guard v & ~m == 0 else { return block.note(.invalidArgument, at: UInt16(c.offset)) }
        guard let old = block.get(UInt16(c.offset), c.length) else { return block.status }
        let shift = UInt64(c.bitOffset)
        var new = ((old & ~(m << shift)) | v << shift).littleEndian
        return withUnsafeBytes(of: &new) { write(at: c.offset, from: Bytes.part($0, 0, c.length)) }
    }
}
