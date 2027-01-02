/// Instruction set and system features decoded from AArch64 ID registers.
public struct CPUFeatures: Equatable {
    public var bits: UInt32 = 0
    public var physicalAddressBits: UInt8 = 32
    public var asidBits: UInt8 = 8
    public var security = ProcessorSecurityFeatures()

    public static let atomics: UInt32 = 1 << 0
    public static let crc32: UInt32 = 1 << 1
    public static let sve: UInt32 = 1 << 2
    public static let sme: UInt32 = 1 << 3
    public static let dotProduct: UInt32 = 1 << 4
    public static let int8Matrix: UInt32 = 1 << 5
    public static let bfloat16: UInt32 = 1 << 6
    public static let float16: UInt32 = 1 << 7
    public static let granule4K: UInt32 = 1 << 8
    public static let granule16K: UInt32 = 1 << 9
    public static let granule64K: UInt32 = 1 << 10
    public static let virtualizationHost: UInt32 = 1 << 11
    public static let gicSystemRegisters: UInt32 = 1 << 12
    public static let activityMonitors: UInt32 = 1 << 13
    public static let waitWithTimeout: UInt32 = 1 << 14

    public init() {}

    public func has(_ f: UInt32) -> Bool { bits & f == f }

    public init(isar0: UInt64, isar1: UInt64, isar2: UInt64, pfr0: UInt64, pfr1: UInt64, mmfr0: UInt64, mmfr1: UInt64) {
        func f(_ v: UInt64, _ s: UInt64) -> UInt64 { (v >> s) & 0xf }
        var b: UInt32 = 0
        func add(_ bit: UInt32, _ on: Bool) { if on { b |= bit } }
        add(Self.atomics, f(isar0, 20) >= 2)
        add(Self.crc32, f(isar0, 16) >= 1)
        add(Self.dotProduct, f(isar0, 44) >= 1)
        add(Self.int8Matrix, f(isar1, 52) >= 1)
        add(Self.bfloat16, f(isar1, 44) >= 1)
        add(Self.waitWithTimeout, f(isar2, 0) >= 2)
        add(Self.sve, f(pfr0, 32) >= 1)
        add(Self.sme, f(pfr1, 24) >= 1)
        add(Self.float16, f(pfr0, 16) == 1)
        add(Self.gicSystemRegisters, f(pfr0, 24) >= 1 && f(pfr0, 24) < 15)
        add(Self.activityMonitors, f(pfr0, 44) >= 1)
        add(Self.granule4K, f(mmfr0, 28) <= 1)
        add(Self.granule16K, f(mmfr0, 20) == 1 || f(mmfr0, 20) == 2)
        add(Self.granule64K, f(mmfr0, 24) == 0)
        add(Self.virtualizationHost, f(mmfr1, 8) >= 1)
        bits = b
        switch f(mmfr0, 0) {
        case 1: physicalAddressBits = 36
        case 2: physicalAddressBits = 40
        case 3: physicalAddressBits = 42
        case 4: physicalAddressBits = 44
        case 5: physicalAddressBits = 48
        case 6: physicalAddressBits = 52
        case 7: physicalAddressBits = 56
        default: physicalAddressBits = 32
        }
        asidBits = f(mmfr0, 4) == 2 ? 16 : 8
        security = ProcessorSecurityFeatures(isar0: isar0, isar1: isar1, isar2: isar2, pfr0: pfr0, pfr1: pfr1, mmfr1: mmfr1)
    }
}

public struct CPUCacheGeometry: Equatable {
    public var lineBytes: UInt32
    public var ways: UInt32
    public var sets: UInt32
    public var bytes: UInt64 { UInt64(lineBytes) * UInt64(ways) * UInt64(sets) }

    /// Decodes CCSIDR_EL1. `wide` selects the FEAT_CCIDX layout.
    public init(ccsidr v: UInt64, wide: Bool) {
        lineBytes = 16 << UInt32(v & 7)
        if wide {
            ways = UInt32((v >> 3) & 0x1f_ffff) + 1
            sets = UInt32((v >> 32) & 0xff_ffff) + 1
        } else {
            ways = UInt32((v >> 3) & 0x3ff) + 1
            sets = UInt32((v >> 13) & 0x7fff) + 1
        }
    }
}

public enum CPUCoreKind: UInt8 { case efficiency, performance }

public struct CPUCore: Equatable {
    public var affinity: UInt64
    public var cluster: UInt8
    /// Relative throughput, 1024 for the fastest core.
    public var capacity: UInt16
    public var performanceDomain: UInt16
    public var online: Bool
    /// Recent utilization on the same 0-1024 scale as `capacity`.
    public var load: UInt16 = 0

    public init(affinity: UInt64, cluster: UInt8, capacity: UInt16 = 1024, performanceDomain: UInt16 = 0, online: Bool = false) {
        self.affinity = affinity; self.cluster = cluster; self.capacity = capacity
        self.performanceDomain = performanceDomain; self.online = online
    }
}

public enum CPUPlacement: UInt8 { case any, preferEfficiency, preferPerformance }

/// Topology and placement for up to 64 cores.
public struct CPUTopology {
    public private(set) var cores: FixedList<CPUCore>
    public init(storage: UnsafeMutableBufferPointer<CPUCore>) {
        cores = FixedList(UnsafeMutableBufferPointer(rebasing: storage[0..<min(storage.count, 64)]))
    }

    public var count: Int { cores.count }
    @discardableResult public mutating func add(_ c: CPUCore) -> Bool {
        index(of: c.affinity) == nil && cores.append(c)
    }
    public func index(of affinity: UInt64) -> Int? { cores.firstIndex { $0.affinity == affinity } }
    public subscript(_ i: Int) -> CPUCore { cores[i] }

    public var online: BitSet64 { mask { $0.online } }
    public func cluster(_ c: UInt8) -> BitSet64 { mask { $0.cluster == c } }
    public func domain(_ d: UInt16) -> BitSet64 { mask { $0.performanceDomain == d } }

    private func mask(_ p: (CPUCore) -> Bool) -> BitSet64 {
        var s = BitSet64()
        var i = 0
        while i < count { if p(cores[i]) { s.insert(i) }; i += 1 }
        return s
    }

    public var peakCapacity: UInt16 {
        var m: UInt16 = 0, i = 0
        while i < count { m = max(m, cores[i].capacity); i += 1 }
        return m
    }

    public func kind(_ i: Int) -> CPUCoreKind { cores[i].capacity < peakCapacity ? .efficiency : .performance }

    public mutating func setOnline(_ i: Int, _ on: Bool) { if i >= 0 && i < count { cores[i].online = on } }
    public mutating func setLoad(_ i: Int, _ load: UInt16) { if i >= 0 && i < count { cores[i].load = min(load, 1024) } }

    /// Chooses a core for work needing `demand`. Among cores that fit, the
    /// one with the most spare capacity wins; ties stay on `previous`.
    public func place(demand: UInt16, _ policy: CPUPlacement = .any, allowed: BitSet64 = BitSet64(UInt64.max),
                      previous: Int? = nil) -> Int? {
        let peak = peakCapacity
        var best: Int? = nil
        var bestScore = Int.min
        var i = 0
        while i < count {
            let c = cores[i]
            if c.online && allowed.contains(i) {
                let spare = Int(c.capacity) - Int(c.load)
                let fast = c.capacity == peak
                var score = spare
                if spare >= Int(demand) { score += 100_000 }
                switch policy {
                case .any: break
                case .preferEfficiency: if !fast { score += 10_000 }
                case .preferPerformance: if fast { score += 10_000 }
                }
                if previous == i { score += 64 }
                if score > bestScore { bestScore = score; best = i }
            }
            i += 1
        }
        return best
    }
}

// MARK: - Operating points and frequency policy

public struct OperatingPoint: Equatable {
    public var hertz: UInt64
    /// Value the controller expects for this point.
    public var level: UInt32
    public var power: UInt32
    public var latencyMicroseconds: UInt32
    public var peakKBps: UInt32

    public init(hertz: UInt64, level: UInt32 = 0, power: UInt32 = 0, latencyMicroseconds: UInt32 = 0, peakKBps: UInt32 = 0) {
        self.hertz = hertz; self.level = level; self.power = power
        self.latencyMicroseconds = latencyMicroseconds; self.peakKBps = peakKBps
    }
}

/// Operating points kept in ascending frequency order.
public struct OperatingPointTable {
    public private(set) var points: FixedList<OperatingPoint>
    public init(storage: UnsafeMutableBufferPointer<OperatingPoint>) { points = FixedList(storage) }
    public var count: Int { points.count }
    public subscript(_ i: Int) -> OperatingPoint { points[i] }

    @discardableResult
    public mutating func insert(_ p: OperatingPoint) -> Bool {
        guard p.hertz > 0, points.firstIndex({ $0.hertz == p.hertz }) == nil, points.append(p) else { return false }
        var i = points.count - 1
        while i > 0 && points[i - 1].hertz > p.hertz { points[i] = points[i - 1]; i -= 1 }
        points[i] = p
        return true
    }

    /// Lowest point at or above `hertz`, or the highest point.
    public func ceiling(_ hertz: UInt64) -> Int? {
        guard count > 0 else { return nil }
        return points.firstIndex { $0.hertz >= hertz } ?? count - 1
    }

    /// Highest point at or below `hertz`, or the lowest point.
    public func floor(_ hertz: UInt64) -> Int? {
        guard count > 0 else { return nil }
        var i = count - 1
        while i > 0 && points[i].hertz > hertz { i -= 1 }
        return i
    }
}

public enum FrequencyPolicy: UInt8 { case onDemand, performance, powerSave }

/// Picks an operating point from utilization, inside user and thermal limits.
public struct FrequencyGovernor {
    public var policy: FrequencyPolicy
    public let table: OperatingPointTable
    public private(set) var current: Int
    public private(set) var minimum = 0
    public private(set) var maximum: Int
    public private(set) var thermalCap: Int
    /// Samples a lower point must be wanted before stepping down.
    public var holdSamples = 4
    private var lowerFor = 0

    public init?(table: OperatingPointTable, policy: FrequencyPolicy = .onDemand) {
        guard table.count > 0 else { return nil }
        self.table = table
        self.policy = policy
        maximum = table.count - 1
        thermalCap = table.count - 1
        current = table.count - 1
    }

    public mutating func setLimits(minimum lo: Int, maximum hi: Int) -> DriverStatus {
        guard lo >= 0, hi < table.count, lo <= hi else { return .invalidArgument }
        minimum = lo; maximum = hi
        return .success
    }

    /// `level` of `levels` from a `ThermalGovernor`. Zero removes the cap.
    public mutating func throttle(level: UInt32, of levels: UInt32) {
        guard levels > 0 else { return }
        let top = table.count - 1
        thermalCap = top - (top * Int(min(level, levels)) + Int(levels) - 1) / Int(levels)
    }

    /// `utilization` is the busy share at the current point, 0-1024.
    /// Returns the point to apply. The thermal cap overrides the minimum.
    public mutating func update(utilization: UInt32) -> Int {
        var want: Int
        switch policy {
        case .performance: want = maximum
        case .powerSave: want = minimum
        case .onDemand:
            let u = UInt64(min(utilization, 1024))
            // Keep 25 percent headroom.
            let target = table[current].hertz / 1024 * u * 5 / 4
            want = u >= 900 ? maximum : (table.ceiling(target) ?? 0)
        }
        want = min(max(want, minimum), maximum)
        want = min(want, thermalCap)
        if want < current && current <= min(maximum, thermalCap) && policy == .onDemand {
            lowerFor += 1
            if lowerFor < holdSamples { return current }
        }
        lowerFor = 0
        current = want
        return current
    }
}

// MARK: - Idle

public struct CPUIdleState: Equatable {
    /// Parameter for PSCI CPU_SUSPEND.
    public var parameter: UInt32
    public var entryMicroseconds: UInt32
    public var exitMicroseconds: UInt32
    public var residencyMicroseconds: UInt32
    public var stopsLocalTimer: Bool

    public init(parameter: UInt32, entryMicroseconds: UInt32, exitMicroseconds: UInt32,
                residencyMicroseconds: UInt32, stopsLocalTimer: Bool = false) {
        self.parameter = parameter; self.entryMicroseconds = entryMicroseconds
        self.exitMicroseconds = exitMicroseconds; self.residencyMicroseconds = residencyMicroseconds
        self.stopsLocalTimer = stopsLocalTimer
    }
}

public enum CPUIdleGovernor {
    /// Deepest state worth entering. Nil means plain WFI.
    public static func choose(_ states: UnsafeBufferPointer<CPUIdleState>, expectedMicroseconds: UInt64,
                              latencyLimit: UInt32 = UInt32.max, hasBroadcastTimer: Bool) -> Int? {
        var best: Int? = nil
        var i = 0
        while i < states.count {
            let s = states[i]
            let cost = UInt64(s.entryMicroseconds) + UInt64(s.exitMicroseconds)
            if s.exitMicroseconds <= latencyLimit, expectedMicroseconds >= max(UInt64(s.residencyMicroseconds), cost),
               !s.stopsLocalTimer || hasBroadcastTimer {
                if best == nil || s.residencyMicroseconds >= states[best!].residencyMicroseconds { best = i }
            }
            i += 1
        }
        return best
    }
}

// MARK: - PSCI core control

public struct PSCICoreControl<Conduit: FirmwareCallConduitDriver> {
    public var conduit: Conduit
    public init(conduit: Conduit) { self.conduit = conduit }

    public static func status(_ r: FirmwareCallResult) -> DriverStatus {
        switch r.status {
        case 0: return .success
        case -1: return .unsupported
        case -2, -9: return .invalidArgument
        case -3: return .denied
        case -4, -5: return .busy
        default: return .fault
        }
    }

    public mutating func version() -> (major: UInt16, minor: UInt16) {
        let v = conduit.call(0x8400_0000, 0, 0, 0).x0
        return (UInt16(truncatingIfNeeded: v >> 16), UInt16(truncatingIfNeeded: v))
    }

    public mutating func supports(_ function: UInt32) -> Bool {
        conduit.call(0x8400_000a, UInt64(function), 0, 0).status >= 0
    }

    public mutating func start(_ affinity: UInt64, entry: UInt64, context: UInt64) -> DriverStatus {
        Self.status(conduit.call(0xc400_0003, affinity, entry, context))
    }

    public mutating func isOn(_ affinity: UInt64) -> Bool? {
        switch conduit.call(0xc400_0004, affinity, 0, 0).status {
        case 0: return true
        case 1, 2: return false
        default: return nil
        }
    }

    public mutating func suspend(_ state: CPUIdleState, resume: UInt64, context: UInt64) -> DriverStatus {
        Self.status(conduit.call(0xc400_0001, UInt64(state.parameter), resume, context))
    }

    public mutating func useOSInitiatedMode() -> DriverStatus {
        Self.status(conduit.call(0x8400_000f, 1, 0, 0))
    }

    public mutating func systemSuspend(resume: UInt64, context: UInt64) -> DriverStatus {
        Self.status(conduit.call(0xc400_000e, resume, context, 0))
    }
}
