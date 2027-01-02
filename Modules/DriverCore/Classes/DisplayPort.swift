/// Up to 16 bytes of DPCD data, the most one AUX transaction carries.
struct DisplayPortBytes {
    var low: UInt64 = 0, high: UInt64 = 0
    init(_ low: UInt64 = 0) { self.low = low }
    subscript(_ i: Int) -> UInt8 {
        get {
            guard i >= 0 && i < 16 else { return 0 }
            return UInt8(truncatingIfNeeded: (i < 8 ? low : high) >> UInt64((i & 7) * 8))
        }
        set {
            guard i >= 0 && i < 16 else { return }
            let s = UInt64((i & 7) * 8), v = UInt64(newValue) << s, m = ~(UInt64(0xff) << s)
            if i < 8 { low = low & m | v } else { high = high & m | v }
        }
    }
}

extension DisplayPortAux {
    mutating func dpcdRead(_ address: UInt32, _ n: Int, _ out: inout DisplayPortBytes) -> DriverStatus {
        guard n > 0 && n <= 16 else { return .invalidArgument }
        var me = self
        var status = DriverStatus.fault
        withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { b in
            Bytes.zero(b)
            status = me.read(address, into: Bytes.part(b, 0, n))
            var i = 0
            while i < 16 { out[i] = b[i]; i += 1 }
        }
        self = me
        return status
    }

    mutating func dpcdWrite(_ address: UInt32, _ n: Int, _ data: DisplayPortBytes) -> DriverStatus {
        guard n > 0 && n <= 16 else { return .invalidArgument }
        var me = self
        var status = DriverStatus.fault
        withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { b in
            var i = 0
            while i < n { b[i] = data[i]; i += 1 }
            status = me.write(address, Bytes.frozen(b, n))
        }
        self = me
        return status
    }

    public mutating func dpcdByte(_ address: UInt32) -> UInt8? {
        var d = DisplayPortBytes()
        return dpcdRead(address, 1, &d) == .success ? d[0] : nil
    }

    @discardableResult
    public mutating func dpcdSet(_ address: UInt32, _ v: UInt8) -> DriverStatus { dpcdWrite(address, 1, DisplayPortBytes(UInt64(v))) }

    mutating func dpcdModify(_ address: UInt32, clear: UInt8, set: UInt8) -> DriverStatus {
        var d = DisplayPortBytes()
        let s = dpcdRead(address, 1, &d)
        return s == .success ? dpcdSet(address, d[0] & ~clear | set) : s
    }
}

/// What a sink advertises in its DPCD.
public struct DisplayPortCapabilities {
    public var revision: UInt8 = 0
    /// eDP revision code, 3 meaning 1.4. Nil when the sink has no eDP block.
    public var edpRevision: UInt8?
    public var maxLanes: UInt8 = 0
    public var enhancedFraming = false
    public var downspread = false
    public var alternateScrambler = false
    public var displayControl = false
    /// Best equalization pattern, 2 to 4.
    public var pattern: UInt8 = 2
    public var recoveryDelay: UInt64 = 100
    public var equalizationDelay: UInt64 = 400
    /// Usable rates in ascending order, in units of 10 Mbit/s.
    var rates: [8 of UInt32] = .init(repeating: 0)
    var indices: [8 of UInt8] = .init(repeating: 0)
    public internal(set) var rateCount = 0
    /// Rates are selected by table index (DPCD 0x115) instead of code.
    public var indexedRates = false

    public init() {}
    public func rate(_ i: Int) -> UInt32? { i >= 0 && i < rateCount ? rates[i] : nil }
    public var limit: DisplayPortLink { DisplayPortLink(rate: rateCount > 0 ? rates[rateCount - 1] : 0, lanes: maxLanes) }

    static func standard(_ i: Int) -> UInt32 { i == 0 ? 162 : i == 1 ? 270 : i == 2 ? 540 : 810 }

    mutating func add(_ r: UInt32, _ index: UInt8) {
        guard rateCount < 8 else { return }
        rates[rateCount] = r; indices[rateCount] = index; rateCount += 1
    }

    func index(of r: UInt32) -> Int? {
        var i = 0
        while i < rateCount { if rates[i] == r { return i }; i += 1 }
        return nil
    }

    /// Reads the receiver capabilities, keeping only rates within `limit`
    /// whose bit in `allowed` (162, 270, 540, 810 from bit 0) is set.
    public static func read<A: DisplayPortAux>(_ aux: inout A, limit: DisplayPortLink = DisplayPortLink(rate: 810, lanes: 4),
                                               allowed: UInt8 = 0xf, into c: inout DisplayPortCapabilities) -> DriverStatus {
        c = DisplayPortCapabilities()
        var d = DisplayPortBytes()
        var s = aux.dpcdRead(0, 15, &d)
        guard s == .success else { return s }
        guard d[0] >= 0x10 && d[0] < 0x30 else { return .fault }
        if d[14] & 0x80 != 0 {
            var x = DisplayPortBytes()
            if aux.dpcdRead(0x2200, 15, &x) == .success && x[0] >= d[0] && x[0] < 0x30 { d = x }
        }
        c.revision = d[0]
        let lanes = d[2] & 0x1f
        guard lanes == 1 || lanes == 2 || lanes == 4, limit.lanes >= 1 else { return .fault }
        c.maxLanes = min(lanes, limit.lanes >= 4 ? 4 : limit.lanes >= 2 ? 2 : 1)
        c.enhancedFraming = d[2] & 0x80 != 0
        c.downspread = d[3] & 1 != 0
        c.alternateScrambler = d[13] & 1 != 0
        c.displayControl = d[13] & 8 != 0
        c.pattern = d[0] >= 0x14 && d[3] & 0x80 != 0 ? 4 : d[0] >= 0x12 && d[2] & 0x40 != 0 ? 3 : 2
        let interval = UInt64(min(d[14] & 0x7f, 4)) * 4000
        if interval > 0 {
            c.equalizationDelay = interval
            if d[0] < 0x14 { c.recoveryDelay = interval }
        }
        func usable(_ r: UInt32) -> Bool {
            var i = 0
            while i < 4 { if standard(i) == r { return r <= limit.rate && allowed & (1 << UInt8(i)) != 0 }; i += 1 }
            return false
        }
        if d[13] != 0, let e = aux.dpcdByte(0x700) {
            c.edpRevision = e
            var t = DisplayPortBytes()
            if e >= 3 && aux.dpcdRead(0x10, 16, &t) == .success {
                // Entries are in units of 200 kbit/s.
                var i = 0
                while i < 8 {
                    let raw = UInt32(t[i * 2]) | UInt32(t[i * 2 + 1]) << 8
                    if raw == 0 { break }
                    let r = raw / 50
                    if raw % 50 == 0 && usable(r) && r > c.limit.rate { c.add(r, UInt8(i)) }
                    i += 1
                }
                // The two selection methods exclude each other. A sink that
                // already holds a rate code stays with codes.
                if c.rateCount > 0 {
                    if (aux.dpcdByte(0x100) ?? 0) == 0 || d[1] == 0 { c.indexedRates = true } else { c.rateCount = 0 }
                }
            }
        }
        if !c.indexedRates {
            let top = UInt32(d[1]) * 27
            var i = 0
            while i < 4 {
                let r = standard(i)
                if r <= top && usable(r) { c.add(r, UInt8(r / 27)) }
                i += 1
            }
        }
        s = c.rateCount > 0 ? .success : .unsupported
        return s
    }
}

/// Lane status and adjustment requests from DPCD 0x202.
public struct DisplayPortLinkStatus: Equatable {
    public var raw: UInt64 = 0
    public init(raw: UInt64 = 0) { self.raw = raw }
    func lane(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: raw >> UInt64(i * 4)) & 0xf }
    public func recovered(_ lanes: UInt8) -> Bool {
        var i = 0
        while i < Int(min(lanes, 4)) { if lane(i) & 1 == 0 { return false }; i += 1 }
        return lanes > 0
    }
    public func equalized(_ lanes: UInt8) -> Bool {
        guard lanes > 0, raw >> 16 & 1 != 0 else { return false }
        var i = 0
        while i < Int(min(lanes, 4)) { if lane(i) & 7 != 7 { return false }; i += 1 }
        return true
    }
    /// The strongest swing and pre-emphasis any lane asks for.
    public func request(_ lanes: UInt8) -> (swing: UInt8, emphasis: UInt8) {
        var v: UInt8 = 0, p: UInt8 = 0, i = 0
        while i < Int(min(lanes, 4)) {
            let a = UInt8(truncatingIfNeeded: raw >> UInt64(32 + i * 4))
            v = max(v, a & 3); p = max(p, a >> 2 & 3)
            i += 1
        }
        return (v, min(p, 3 - v))
    }
}

/// The transmit side a link trainer drives.
public protocol DisplayPortSource {
    /// 0 stops training; 1 to 4 select a training pattern.
    mutating func setPattern(_ p: UInt8) -> DriverStatus
    mutating func setDrive(swing: UInt8, emphasis: UInt8) -> DriverStatus
}

public enum DisplayPortTraining: UInt8 {
    case trained, recoveryFailed, equalizationFailed, error
}

/// One pass of 8b/10b link training at a fixed rate and lane count.
public struct DisplayPortTrainer {
    public private(set) var swing: UInt8 = 0
    public private(set) var emphasis: UInt8 = 0
    public private(set) var status = DisplayPortLinkStatus()
    public private(set) var error = DriverStatus.success
    public init() {}

    mutating func ok(_ s: DriverStatus) -> Bool {
        if s != .success { error = s }
        return s == .success
    }

    mutating func drive<A: DisplayPortAux, S: DisplayPortSource>(_ aux: inout A, _ src: inout S, _ lanes: UInt8) -> Bool {
        var v = swing | emphasis << 3
        if swing == 3 { v |= 4 }
        if emphasis == 3 - swing { v |= 0x20 }
        var d = DisplayPortBytes()
        var i = 0
        while i < 4 { d[i] = v; i += 1 }
        return ok(src.setDrive(swing: swing, emphasis: emphasis)) && ok(aux.dpcdWrite(0x103, Int(lanes), d))
    }

    mutating func sample<A: DisplayPortAux>(_ aux: inout A) -> Bool {
        var d = DisplayPortBytes()
        guard ok(aux.dpcdRead(0x202, 6, &d)) else { return false }
        status = DisplayPortLinkStatus(raw: d.low)
        return true
    }

    /// Trains the link. The training pattern is cleared on both ends before
    /// returning, whatever the outcome.
    public mutating func train<A: DisplayPortAux, S: DisplayPortSource, C: DriverClock>(
        _ link: DisplayPortLink, _ caps: DisplayPortCapabilities, aux: inout A, source: inout S, clock: inout C) -> DisplayPortTraining {
        self = DisplayPortTrainer()
        guard let i = caps.index(of: link.rate), link.lanes == 1 || link.lanes == 2 || link.lanes == 4 else {
            error = .invalidArgument
            return .error
        }
        let r = run(link, caps, caps.indices[i], &aux, &source, &clock)
        _ = aux.dpcdSet(0x102, 0)
        _ = source.setPattern(0)
        clock.delay(microseconds: caps.equalizationDelay)
        return r
    }

    mutating func run<A: DisplayPortAux, S: DisplayPortSource, C: DriverClock>(
        _ link: DisplayPortLink, _ caps: DisplayPortCapabilities, _ code: UInt8,
        _ aux: inout A, _ src: inout S, _ clock: inout C) -> DisplayPortTraining {
        let n = link.lanes
        guard ok(aux.dpcdSet(0x101, n | (caps.enhancedFraming ? 0x80 : 0))),
              ok(aux.dpcdSet(caps.indexedRates ? 0x115 : 0x100, code)),
              ok(aux.dpcdWrite(0x107, 2, DisplayPortBytes(0x100 | (caps.downspread ? 0x10 : 0)))) else { return .error }
        if caps.alternateScrambler && !ok(aux.dpcdSet(0x10a, 1)) { return .error }

        guard ok(src.setPattern(1)), ok(aux.dpcdSet(0x102, 0x21)), drive(&aux, &src, n) else { return .error }
        var same = 0, total = 0
        while true {
            clock.delay(microseconds: caps.recoveryDelay)
            guard sample(&aux) else { return .error }
            if status.recovered(n) { break }
            total += 1
            if swing == 3 || total > 16 { return .recoveryFailed }
            let want = status.request(n)
            same = want.swing == swing ? same + 1 : 0
            if same >= 5 { return .recoveryFailed }
            (swing, emphasis) = want
            guard drive(&aux, &src, n) else { return .error }
        }

        let p = min(max(caps.pattern, 2), 4)
        guard ok(src.setPattern(p)), ok(aux.dpcdSet(0x102, p == 4 ? 7 : p | 0x20)) else { return .error }
        total = 0
        while true {
            clock.delay(microseconds: caps.equalizationDelay)
            guard sample(&aux) else { return .error }
            if status.equalized(n) { return .trained }
            total += 1
            if !status.recovered(n) || total >= 5 { return .equalizationFailed }
            (swing, emphasis) = status.request(n)
            guard drive(&aux, &src, n) else { return .error }
        }
    }

    /// The next configuration to try after a failure: a lower rate first,
    /// then fewer lanes starting again from the fastest rate.
    public static func fallback(_ link: DisplayPortLink, _ caps: DisplayPortCapabilities, after r: DisplayPortTraining,
                                status: DisplayPortLinkStatus) -> DisplayPortLink? {
        guard let i = caps.index(of: link.rate), r == .recoveryFailed || r == .equalizationFailed else { return nil }
        let slower = i > 0 ? DisplayPortLink(rate: caps.rates[i - 1], lanes: link.lanes) : nil
        let narrower = link.lanes > 1 ? DisplayPortLink(rate: caps.limit.rate, lanes: link.lanes / 2) : nil
        if r == .equalizationFailed && status.recovered(link.lanes) { return narrower ?? slower }
        return slower ?? narrower
    }
}
