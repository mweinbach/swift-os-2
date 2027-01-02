public enum RPMhResourceKind: UInt8 { case level = 3, regulator = 4, bandwidth = 5, other = 0 }

public struct RPMhResource {
    public var name: UnsafeRawBufferPointer
    public var address: UInt32
    public var auxiliary: UnsafeRawBufferPointer
    /// Class from the table the entry came from. Some entries have no address.
    public var kind: RPMhResourceKind

    public init(name: UnsafeRawBufferPointer, address: UInt32, auxiliary: UnsafeRawBufferPointer,
                kind: RPMhResourceKind? = nil) {
        self.name = name; self.address = address; self.auxiliary = auxiliary
        self.kind = kind ?? RPMhResourceKind(rawValue: UInt8((address >> 16) & 0xf)) ?? .other
    }

    /// Number of voltage corners in a level resource. The list ends at the
    /// first zero after the start.
    public var cornerCount: Int {
        var n = 0
        while (n + 1) * 2 <= auxiliary.count {
            if n > 0 && Bytes.r16(auxiliary, n * 2) == 0 { break }
            n += 1
        }
        return n
    }

    /// Lowest corner index that satisfies `level`.
    public func corner(atLeast level: UInt16) -> UInt32? {
        let n = cornerCount
        var i = 0
        while i < n { if Bytes.r16(auxiliary, i * 2) >= level { return UInt32(i) }; i += 1 }
        return nil
    }
}

/// The RPMh command database that firmware leaves in reserved memory.
public struct CommandDatabase {
    let bytes: UnsafeRawBufferPointer
    public let version: UInt32

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 144, Bytes.r32(b, 4) == 0x0c03_30db else { return nil }
        bytes = b
        version = Bytes.r32(b, 0)
    }

    /// Stops early when `body` returns false.
    public func forEach(_ body: (RPMhResource) -> Bool) {
        var h = 0
        while h < 8 {
            let o = 8 + h * 16
            let table = Bytes.r16(bytes, o)
            if table == 0 { return }
            let kind = RPMhResourceKind(rawValue: UInt8(truncatingIfNeeded: min(table, 255))) ?? .other
            let entries = 144 + Int(Bytes.r16(bytes, o + 2))
            let data = 144 + Int(Bytes.r16(bytes, o + 4))
            let count = Int(Bytes.r16(bytes, o + 6))
            h += 1
            guard Bytes.fits(bytes.count, at: entries, length: count * 24) else { continue }
            var i = 0
            while i < count {
                let e = entries + i * 24
                let r = RPMhResource(name: Bytes.text(bytes, e, 8), address: Bytes.r32(bytes, e + 16),
                                     auxiliary: Bytes.part(bytes, data + Int(Bytes.r16(bytes, e + 22)), Int(Bytes.r16(bytes, e + 20))), kind: kind)
                if !body(r) { return }
                i += 1
            }
        }
    }

    public func find(_ name: StaticString) -> RPMhResource? {
        var found: RPMhResource?
        forEach { r in
            if Bytes.equal(r.name, name) { found = r; return false }
            return true
        }
        return found
    }

    public func count(_ kind: RPMhResourceKind? = nil) -> Int {
        var n = 0
        forEach { r in if kind == nil || r.kind == kind { n += 1 }; return true }
        return n
    }
}

public struct RPMhCommand: Equatable {
    public var address: UInt32
    public var data: UInt32
    public init(_ address: UInt32, _ data: UInt32) { self.address = address; self.data = data }

    public static func voltage(_ r: UInt32, millivolts: UInt32) -> RPMhCommand { RPMhCommand(r, millivolts) }
    public static func enable(_ r: UInt32, _ on: Bool) -> RPMhCommand { RPMhCommand(r + 4, on ? 1 : 0) }
    public static func mode(_ r: UInt32, _ mode: UInt32) -> RPMhCommand { RPMhCommand(r + 8, mode) }

    /// Bandwidth vote in the units of the resource.
    public static func bandwidth(_ r: UInt32, average: UInt32, peak: UInt32, commit: Bool = true) -> RPMhCommand {
        let x = min(average, 0x3fff), y = min(peak, 0x3fff)
        var d = x << 14 | y
        if x != 0 || y != 0 { d |= 1 << 29 }
        if commit { d |= 1 << 30 }
        return RPMhCommand(r, d)
    }
}

public protocol RPMhTransport {
    mutating func submit(_ commands: UnsafeBufferPointer<RPMhCommand>) -> DriverStatus
    /// The current value of one resource register, or nil when unknown.
    mutating func read(_ address: UInt32) -> UInt32?
}

public extension RPMhTransport {
    mutating func read(_ address: UInt32) -> UInt32? { nil }
}

/// An RPMh transport at a stable address, shared by several controllers.
public struct ClockSharedTransport<T: RPMhTransport>: RPMhTransport {
    public let transport: UnsafeMutablePointer<T>
    public init(_ transport: UnsafeMutablePointer<T>) { self.transport = transport }
    public func submit(_ commands: UnsafeBufferPointer<RPMhCommand>) -> DriverStatus { transport.pointee.submit(commands) }
    public func read(_ address: UInt32) -> UInt32? { transport.pointee.read(address) }
}

/// Synchronous submission through one active command set.
public struct RPMhController<Regs: RegisterAccess, Clock: DriverClock>: RPMhTransport {
    public var regs: Regs
    public var clock: Clock
    public let major: UInt32
    public let minor: UInt32
    public let commandsPerSet: Int
    let base: UInt64
    var set: UInt32
    let v3: Bool
    /// A second active set that takes over if a read is never answered.
    public var spareSet: UInt32?
    public private(set) var readsFailed = false

    public init?(regs: Regs, clock: Clock, setOffset: UInt64, activeSet: UInt32 = 0) {
        var r = regs
        guard activeSet < 16, setOffset < 1 << 32, r.apertureByteCount >= setOffset + UInt64(activeSet + 1) * 672 else { return nil }
        let id = r.read32(0)
        major = (id >> 16) & 0xff
        minor = (id >> 8) & 0xff
        guard major >= 2, major < 16 else { return nil }
        v3 = major >= 3
        commandsPerSet = Int(min((r.read32(0x0c) >> 27) & 0x1f, 16))
        guard commandsPerSet > 0 else { return nil }
        self.regs = r; self.clock = clock
        base = setOffset; set = activeSet
    }

    private var tcs: UInt64 { base + UInt64(set) * 672 }
    private var control: UInt64 { tcs + (v3 ? 0x24 : 0x14) }
    private var status: UInt64 { tcs + (v3 ? 0x28 : 0x18) }
    private var enable: UInt64 { tcs + (v3 ? 0x2c : 0x1c) }
    private func cmd(_ i: Int) -> UInt64 { tcs + (v3 ? 0x34 + UInt64(i) * 24 : 0x30 + UInt64(i) * 20) }

    private mutating func writeSync(_ v: UInt32, _ o: UInt64) -> Bool {
        regs.write32(v, o)
        return regs.poll32(o, mask: UInt32.max, equals: v, attempts: 10_000) != nil
    }

    private mutating func disarm() -> Bool {
        let c = regs.read32(control) & ~(1 << 24)
        return writeSync(c, control) && writeSync(c & ~(1 << 16), control)
    }

    /// Number of command sets hardware gives driver `driver`.
    public mutating func setCount(driver: UInt32) -> UInt32 { driver < 4 ? (regs.read32(0x0c) >> (driver * 6)) & 0x3f : 0 }

    public mutating func submit(_ commands: UnsafeBufferPointer<RPMhCommand>) -> DriverStatus {
        var ignored: UInt32 = 0
        return transfer(commands, reading: false, &ignored)
    }

    public mutating func read(_ address: UInt32) -> UInt32? {
        guard !readsFailed else { return nil }
        var c = RPMhCommand(address, 0), v: UInt32 = 0
        let s = withUnsafePointer(to: &c) { transfer(UnsafeBufferPointer(start: $0, count: 1), reading: true, &v) }
        if s == .success { return v }
        if s == .timedOut {
            readsFailed = true
            if let spare = spareSet, spare < 16, regs.apertureByteCount >= base + UInt64(spare + 1) * 672 { set = spare }
        }
        return nil
    }

    private mutating func transfer(_ commands: UnsafeBufferPointer<RPMhCommand>, reading: Bool, _ out: inout UInt32) -> DriverStatus {
        guard commands.count > 0, commands.count <= commandsPerSet else { return .invalidArgument }
        guard regs.read32(status) != 0, regs.read32(enable) == 0 else { return .busy }
        let bit: UInt32 = 1 << set
        let saved = regs.read32(base)
        regs.write32(saved | bit, base)
        regs.write32(bit, base + 8)
        var i = 0
        let id: UInt32 = !reading ? 8 | 1 << 8 | 1 << 16 : (major > 4 || (major == 4 && minor >= 5) ? 4 : 8) | 1 << 8
        while i < commands.count {
            regs.write32(id, cmd(i))
            regs.write32(commands[i].address, cmd(i) + 4)
            if !reading { regs.write32(commands[i].data, cmd(i) + 8) }
            i += 1
        }
        regs.write32((1 << UInt32(commands.count)) - 1, enable)
        guard disarm(), writeSync(1 << 16, control) else { regs.write32(0, enable); regs.write32(saved, base); return .fault }
        regs.write32(1 << 16 | 1 << 24, control)
        var r = regs
        let b = base
        let ok = clock.wait(microseconds: reading ? 20_000 : 100_000) { r.read32(b + 4) & bit != 0 }
        regs = r
        // A set still in flight is left alone.
        guard ok else { return .timedOut }
        if reading { out = regs.read32(cmd(0) + 16) }
        _ = disarm()
        regs.write32(0, enable)
        regs.write32(bit, base + 8)
        regs.write32(saved, base)
        return .success
    }
}

public struct VoteEntry {
    public var resource: UInt32
    public var client: UInt16
    public var value: UInt32
}

/// Combines votes from several clients on one resource. The highest vote
/// wins, and a floor keeps resources firmware left on from dropping.
public struct VoteAggregator {
    public private(set) var votes: FixedList<VoteEntry>
    public init(storage: UnsafeMutableBufferPointer<VoteEntry>) { votes = FixedList(storage) }

    public func combined(_ resource: UInt32, sum: Bool = false) -> UInt32 {
        var out: UInt32 = 0
        var i = 0
        while i < votes.count {
            if votes[i].resource == resource {
                if sum { let (s, o) = out.addingReportingOverflow(votes[i].value); out = o ? UInt32.max : s }
                else { out = max(out, votes[i].value) }
            }
            i += 1
        }
        return out
    }

    /// Records a vote and returns the new combined value.
    public mutating func vote(_ resource: UInt32, client: UInt16, _ value: UInt32, sum: Bool = false) -> UInt32? {
        if let i = votes.firstIndex({ $0.resource == resource && $0.client == client }) {
            if value == 0 { votes.swapRemove(i) } else { votes[i].value = value }
        } else if value != 0 {
            guard votes.append(VoteEntry(resource: resource, client: client, value: value)) else { return nil }
        }
        return combined(resource, sum: sum)
    }
}

public struct RPMhDomain {
    public var address: UInt32
    public var corners: UnsafeRawBufferPointer
    public var cornerCount: Int
    /// Corner the domain never drops below.
    public var floor: UInt32
    public var current: UInt32

    public init(_ r: RPMhResource, floor: UInt32) {
        address = r.address; corners = r.auxiliary; cornerCount = r.cornerCount
        self.floor = min(floor, UInt32(max(r.cornerCount - 1, 0)))
        current = self.floor
    }
}

/// RPMh level resources as power domains. Domain IDs index the table.
public struct RPMhPowerDomains<T: RPMhTransport>: PowerDomainController {
    public var transport: T
    public let domains: UnsafeMutableBufferPointer<RPMhDomain>
    public init(transport: T, domains: UnsafeMutableBufferPointer<RPMhDomain>) { self.transport = transport; self.domains = domains }

    private mutating func apply(_ i: Int, _ corner: UInt32) -> DriverStatus {
        let c = max(corner, domains[i].floor)
        if c == domains[i].current { return .success }
        var cmd = RPMhCommand(domains[i].address, c)
        let s = withUnsafePointer(to: &cmd) { transport.submit(UnsafeBufferPointer(start: $0, count: 1)) }
        if s == .success { domains[i].current = c }
        return s
    }

    public mutating func setPowered(domain: UInt32, _ powered: Bool) -> DriverStatus {
        let i = Int(domain)
        guard i < domains.count, domains[i].address != 0, domains[i].cornerCount > 1 else { return .invalidArgument }
        if powered && domains[i].current > 0 { return .success }
        return apply(i, powered ? 1 : 0)
    }

    public mutating func isPowered(domain: UInt32) -> Bool? {
        Int(domain) < domains.count ? domains[Int(domain)].current > 0 : nil
    }

    public mutating func setPerformanceLevel(domain: UInt32, level: UInt32) -> DriverStatus {
        let i = Int(domain)
        guard i < domains.count, domains[i].address != 0, level <= 0xffff else { return .invalidArgument }
        let r = RPMhResource(name: Bytes.empty, address: domains[i].address, auxiliary: domains[i].corners)
        guard let c = r.corner(atLeast: UInt16(level)) else { return .invalidArgument }
        return apply(i, c)
    }
}
