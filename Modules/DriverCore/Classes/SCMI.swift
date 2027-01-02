/// Arm SCMI (DEN0056) client over a shared-memory channel. Completion is
/// polled, so a lost reply interrupt does not stall the caller.
public struct SCMIChannel<Memory: RegisterAccess, Bell: MailboxController, Clock: DriverClock> {
    public var memory: Memory
    public var bell: Bell
    public var clock: Clock
    public let doorbell: UInt32
    public var timeoutMicroseconds: UInt64 = 100_000
    public private(set) var lastStatus: Int32 = 0
    private var token: UInt32 = 0

    public init?(memory: Memory, bell: Bell, doorbell: UInt32, clock: Clock) {
        guard memory.apertureByteCount >= 0x40 else { return nil }
        self.memory = memory; self.bell = bell; self.doorbell = doorbell; self.clock = clock
    }

    public var payloadWords: Int { Int(min(memory.apertureByteCount, 4096) - 0x1c) / 4 }

    static func status(_ s: Int32) -> DriverStatus {
        switch s {
        case 0: return .success
        case -1, -4: return .unsupported
        case -2, -5: return .invalidArgument
        case -3: return .denied
        case -6: return .busy
        default: return .fault
        }
    }

    /// The channel status once firmware lets go, or nil on timeout.
    private mutating func waitFree() -> UInt32? {
        var m = memory
        let ok = clock.wait(microseconds: timeoutMicroseconds) { m.read32(0x04) & 3 != 0 }
        memory = m
        return ok ? memory.read32(0x04) : nil
    }

    /// Sends a command and copies the reply words. Returns the word count.
    public mutating func transfer(_ proto: UInt8, _ message: UInt8, _ args: (UInt32, UInt32, UInt32) = (0, 0, 0),
                                  count: Int = 0, reply: UnsafeMutableBufferPointer<UInt32>) -> (DriverStatus, Int) {
        guard count >= 0, count <= 3 else { return (.invalidArgument, 0) }
        // A stale error bit on a free channel is the caller's to clear.
        guard let before = waitFree(), before & 2 == 0 || before == 3 else { return (.busy, 0) }
        token = (token + 1) & 0x3ff
        let header = UInt32(message) | UInt32(proto) << 10 | token << 18
        memory.write32(0, 0x04)
        memory.write32(0, 0x10)
        memory.write32(UInt32(4 + count * 4), 0x14)
        memory.write32(header, 0x18)
        if count > 0 { memory.write32(args.0, 0x1c) }
        if count > 1 { memory.write32(args.1, 0x20) }
        if count > 2 { memory.write32(args.2, 0x24) }
        memory.barrier()
        let rung = bell.send(channel: doorbell, message: 0)
        guard rung == .success else { memory.write32(1, 0x04); return (rung, 0) }
        guard let after = waitFree() else { return (.timedOut, 0) }
        guard after & 2 == 0 else { return (.fault, 0) }
        let length = Int(memory.read32(0x14))
        guard memory.read32(0x18) & 0x0fff_ffff == header, length >= 8, length <= 4 + payloadWords * 4 else {
            return (.fault, 0)
        }
        lastStatus = Int32(bitPattern: memory.read32(0x1c))
        guard lastStatus == 0 else { return (Self.status(lastStatus), 0) }
        let words = (length - 8) / 4
        var i = 0
        while i < min(words, reply.count) { reply[i] = memory.read32(UInt64(0x20 + i * 4)); i += 1 }
        return (.success, i)
    }

    public mutating func query(_ proto: UInt8, _ message: UInt8, _ a: UInt32? = nil) -> UInt32? {
        var w: UInt32 = 0
        return withUnsafeMutablePointer(to: &w) { p -> UInt32? in
            let (s, n) = transfer(proto, message, (a ?? 0, 0, 0), count: a == nil ? 0 : 1,
                                  reply: UnsafeMutableBufferPointer(start: p, count: 1))
            return s == .success && n == 1 ? p.pointee : nil
        }
    }

    public mutating func version(_ proto: UInt8) -> UInt32? { query(proto, 0) }

    public mutating func vendor() -> HardwareName? {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 4) { w -> HardwareName? in
            let (s, n) = transfer(0x10, 3, reply: w)
            guard s == .success, n > 0 else { return nil }
            return HardwareName(Bytes.text(UnsafeRawBufferPointer(w), 0, n * 4))
        }
    }

    public mutating func supports(_ proto: UInt8) -> Bool {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 32) { w -> Bool in
            var skip: UInt32 = 0
            while skip < 256 {
                let (s, n) = transfer(0x10, 6, (skip, 0, 0), count: 1, reply: w)
                guard s == .success, n >= 1 else { return false }
                let found = Int(w[0])
                guard found > 0, found <= (n - 1) * 4 else { return false }
                let b = UnsafeRawBufferPointer(w)
                var i = 0
                while i < found { if b[4 + i] == proto { return true }; i += 1 }
                skip += UInt32(found)
            }
            return false
        }
    }
}

public struct SCMIFastChannel: Equatable {
    public var address: UInt64
    public var size: UInt32
    public var doorbell: UInt64
    public var doorbellSet: UInt64
    public var doorbellMask: UInt64
    public var hasDoorbell: Bool
}

public struct SCMIPerformanceDomain {
    public var id: UInt32
    public var attributes: UInt32
    public var sustainedKHz: UInt32
    public var sustainedLevel: UInt32
    public var first: Int
    public var count: Int
    public var canSetLimits: Bool { attributes & (1 << 31) != 0 }
    public var canSetLevel: Bool { attributes & (1 << 30) != 0 }
    public var usesIndex: Bool { attributes & (1 << 25) != 0 }
}

/// SCMI performance protocol behind `PerformanceController`. Levels are
/// positions in ascending order.
public struct SCMIPerformance<M: RegisterAccess, B: MailboxController, C: DriverClock>: PerformanceController {
    public var channel: SCMIChannel<M, B, C>
    public private(set) var domains: FixedList<SCMIPerformanceDomain>
    public private(set) var points: FixedList<OperatingPoint>
    public private(set) var version: UInt32 = 0

    public init(channel: SCMIChannel<M, B, C>, domains: UnsafeMutableBufferPointer<SCMIPerformanceDomain>,
                points: UnsafeMutableBufferPointer<OperatingPoint>) {
        self.channel = channel
        self.domains = FixedList(domains)
        self.points = FixedList(points)
    }

    public mutating func discover() -> DriverStatus {
        domains.removeAll(); points.removeAll()
        let s = read()
        if s != .success { domains.removeAll(); points.removeAll() }
        return s
    }

    private mutating func read() -> DriverStatus {
        guard let attr = channel.query(0x13, 1) else { return .unsupported }
        // Some firmware refuses the version query; 3.x is the safe reading.
        version = channel.version(0x13) ?? 0x30000
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { w -> DriverStatus in
            var id: UInt32 = 0
            while id < attr & 0xffff && !domains.isFull {
                let (s, n) = channel.transfer(0x13, 3, (id, 0, 0), count: 1, reply: w)
                guard s == .success, n >= 4 else { return s == .success ? .fault : s }
                var d = SCMIPerformanceDomain(id: id, attributes: w[0], sustainedKHz: w[2], sustainedLevel: w[3],
                                              first: points.count, count: 0)
                let stride = version >= 0x40000 ? 5 : 3
                var index: UInt32 = 0
                while index < 256 {
                    let (s2, n2) = channel.transfer(0x13, 4, (id, index, 0), count: 2, reply: w)
                    guard s2 == .success, n2 >= 1 else { return s2 == .success ? .fault : s2 }
                    let got = Int(w[0] & 0xfff), left = w[0] >> 16
                    guard got > 0, 1 + got * stride <= n2 else { return .fault }
                    var k = 0
                    while k < got {
                        let o = 1 + k * stride
                        var khz = UInt64(w[o])
                        var level = w[o]
                        if stride == 5 && d.usesIndex { level = w[o + 4] }
                        // A zero indicative frequency means none is reported.
                        if stride == 5 && w[o + 3] != 0 {
                            khz = UInt64(w[o + 3])
                        } else if d.sustainedLevel != 0 {
                            khz = UInt64(w[o]) * UInt64(d.sustainedKHz) / UInt64(d.sustainedLevel)
                        }
                        let p = OperatingPoint(hertz: khz * 1000, level: level, power: w[o + 1], latencyMicroseconds: w[o + 2] & 0xffff)
                        guard points.append(p) else { return .exhausted }
                        var j = points.count - 1
                        while j > d.first && points[j - 1].hertz > p.hertz { points[j] = points[j - 1]; j -= 1 }
                        points[j] = p
                        k += 1
                    }
                    index += UInt32(got)
                    if left == 0 { break }
                }
                d.count = points.count - d.first
                domains.append(d)
                id += 1
            }
            return .success
        }
    }

    private func point(_ d: UInt32, _ l: UInt32) -> OperatingPoint? {
        guard let dom = domains.at(Int(d)), Int(l) < dom.count else { return nil }
        return points[dom.first + Int(l)]
    }

    public mutating func levelCount(domain: UInt32) -> UInt32 { UInt32(domains.at(Int(domain))?.count ?? 0) }
    public mutating func frequency(domain: UInt32, level: UInt32) -> UInt64? { point(domain, level)?.hertz }

    public mutating func setLevel(domain: UInt32, level: UInt32) -> DriverStatus {
        guard let p = point(domain, level) else { return .invalidArgument }
        guard domains[Int(domain)].canSetLevel else { return .denied }
        return channel.transfer(0x13, 7, (domain, p.level, 0), count: 2,
                                reply: UnsafeMutableBufferPointer(start: nil, count: 0)).0
    }

    public mutating func setLimits(domain: UInt32, minimum: UInt32, maximum: UInt32) -> DriverStatus {
        guard minimum <= maximum, let lo = point(domain, minimum), let hi = point(domain, maximum) else { return .invalidArgument }
        guard domains[Int(domain)].canSetLimits else { return .denied }
        return channel.transfer(0x13, 5, (domain, hi.level, lo.level), count: 3,
                                reply: UnsafeMutableBufferPointer(start: nil, count: 0)).0
    }

    public mutating func currentLevel(domain: UInt32) -> UInt32? {
        guard let d = domains.at(Int(domain)), let v = channel.query(0x13, 8, domain) else { return nil }
        var i = 0
        while i < d.count { if points[d.first + i].level == v { return UInt32(i) }; i += 1 }
        return nil
    }

    /// Register-based shortcut for a message, such as 7 to set a level.
    public mutating func fastChannel(domain: UInt32, message: UInt32) -> SCMIFastChannel? {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 16) { w -> SCMIFastChannel? in
            let (s, n) = channel.transfer(0x13, 0xb, (domain, message, 0), count: 2, reply: w)
            guard s == .success, n >= 5, w[0] & 1 == 0 || n >= 11 else { return nil }
            func pair(_ i: Int) -> UInt64 { n > i + 1 ? UInt64(w[i]) | UInt64(w[i + 1]) << 32 : 0 }
            let f = SCMIFastChannel(address: pair(2), size: w[4], doorbell: pair(5), doorbellSet: pair(7),
                                    doorbellMask: pair(9), hasDoorbell: w[0] & 1 != 0)
            return f.address != 0 && (f.size == 4 || f.size == 8) ? f : nil
        }
    }
}
