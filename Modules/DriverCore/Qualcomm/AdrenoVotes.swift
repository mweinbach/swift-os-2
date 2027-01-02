/// One operating point as firmware describes it.
public struct AdrenoOperatingPoint: Equatable {
    public var kilohertz: UInt32
    public var level: UInt16
    public var kilobytesPerSecond: UInt32
    /// Adaptive clock distribution data, or 0 for none.
    public var adaptiveClock: UInt32

    public init(kilohertz: UInt32, level: UInt16, kilobytesPerSecond: UInt32 = 0, adaptiveClock: UInt32 = 0) {
        self.kilohertz = kilohertz; self.level = level
        self.kilobytesPerSecond = kilobytesPerSecond; self.adaptiveClock = adaptiveClock
    }
}

/// RPMh resources the management unit votes on.
public struct AdrenoRails {
    public var gfx: RPMhResource
    /// Secondary rail for the GPU; `mx` stands in when absent.
    public var gmxc: RPMhResource?
    public var gbx: RPMhResource?
    public var cx: RPMhResource
    public var mx: RPMhResource
    public var sh0: RPMhResource
    public var mc0: RPMhResource
    public var acv: RPMhResource
    public var cn0: RPMhResource

    public init(gfx: RPMhResource, gmxc: RPMhResource? = nil, gbx: RPMhResource? = nil, cx: RPMhResource, mx: RPMhResource,
                sh0: RPMhResource, mc0: RPMhResource, acv: RPMhResource, cn0: RPMhResource) {
        self.gfx = gfx; self.gmxc = gmxc; self.gbx = gbx; self.cx = cx; self.mx = mx
        self.sh0 = sh0; self.mc0 = mc0; self.acv = acv; self.cn0 = cn0
    }

    public init?(_ db: CommandDatabase) {
        guard let gfx = db.find("gfx.lvl"), let cx = db.find("cx.lvl"), let mx = db.find("mx.lvl"),
              let sh0 = db.find("SH0"), let mc0 = db.find("MC0"), let acv = db.find("ACV"), let cn0 = db.find("CN0") else { return nil }
        self.init(gfx: gfx, gmxc: db.find("gmxc.lvl"), gbx: db.find("gbx.lvl"), cx: cx, mx: mx, sh0: sh0, mc0: mc0, acv: acv, cn0: cn0)
    }
}

/// A GPU level in the encoding the management unit takes.
public struct AdrenoGPULevel: Equatable {
    public var kilohertz: UInt32
    public var vote: UInt32
    public var dependency: UInt32
    public var bandwidth: UInt8
    public var adaptiveClock: UInt32

    public init(kilohertz: UInt32, vote: UInt32, dependency: UInt32, bandwidth: UInt8, adaptiveClock: UInt32 = 0) {
        self.kilohertz = kilohertz; self.vote = vote; self.dependency = dependency
        self.bandwidth = bandwidth; self.adaptiveClock = adaptiveClock
    }
}

public struct AdrenoGMULevel: Equatable {
    public var kilohertz: UInt32
    public var vote: UInt32
    public init(kilohertz: UInt32, vote: UInt32) { self.kilohertz = kilohertz; self.vote = vote }
}

/// Three RPMh command words, one per bandwidth resource.
public struct AdrenoBandwidthRow: Equatable {
    public var a: UInt32, b: UInt32, c: UInt32
    public init(_ a: UInt32, _ b: UInt32, _ c: UInt32) { self.a = a; self.b = b; self.c = c }
    func word(_ i: Int) -> UInt32 { i == 0 ? a : i == 1 ? b : c }
}

/// Encoded performance and bandwidth tables. Entry 0 of each is "off".
public struct AdrenoVotes {
    public static let maximumLevels = 16
    public static let maximumGMULevels = 6

    var gpu = [16 of AdrenoGPULevel](repeating: AdrenoGPULevel(kilohertz: 0, vote: 0, dependency: 0, bandwidth: 0))
    var gmu = [6 of AdrenoGMULevel](repeating: AdrenoGMULevel(kilohertz: 0, vote: 0))
    var rows = [16 of AdrenoBandwidthRow](repeating: AdrenoBandwidthRow(0, 0, 0))
    public private(set) var gpuCount = 0
    public private(set) var gmuCount = 0
    public private(set) var bandwidthCount = 0
    public let bandwidthAddresses: AdrenoBandwidthRow
    public let configAddress: UInt32
    var trimToFuse = false

    public func gpuLevel(_ i: Int) -> AdrenoGPULevel? { i >= 0 && i < gpuCount ? gpu[i] : nil }
    public func gmuLevel(_ i: Int) -> AdrenoGMULevel? { i >= 0 && i < gmuCount ? gmu[i] : nil }
    public func bandwidthRow(_ i: Int) -> AdrenoBandwidthRow? { i >= 0 && i < bandwidthCount ? rows[i] : nil }

    private init(addresses: AdrenoBandwidthRow, config: UInt32) {
        bandwidthAddresses = addresses
        configAddress = config
    }

    /// Tables the caller encoded itself.
    public init?(gpu g: UnsafeBufferPointer<AdrenoGPULevel>, gmu m: UnsafeBufferPointer<AdrenoGMULevel>,
                 bandwidth b: UnsafeBufferPointer<AdrenoBandwidthRow>, addresses: AdrenoBandwidthRow, configAddress: UInt32) {
        guard g.count <= Self.maximumLevels, m.count <= Self.maximumGMULevels, b.count <= Self.maximumLevels else { return nil }
        self.init(addresses: addresses, config: configAddress)
        var i = 0
        while i < g.count { gpu[i] = g[i]; i += 1 }
        i = 0
        while i < m.count { gmu[i] = m[i]; i += 1 }
        i = 0
        while i < b.count { rows[i] = b[i]; i += 1 }
        gpuCount = g.count; gmuCount = m.count; bandwidthCount = b.count
        guard isValid else { return nil }
    }

    var isValid: Bool {
        guard gpuCount >= 2, gmuCount >= 2, bandwidthCount >= 2, gpu[0].kilohertz == 0, gmu[0].kilohertz == 0,
              bandwidthAddresses.a != 0, bandwidthAddresses.b != 0, bandwidthAddresses.c != 0, configAddress != 0,
              // The last command of every row must commit the batch.
              rows[0].c & 0x4000_0000 != 0 else { return false }
        var i = 1
        while i < gpuCount {
            guard gpu[i].kilohertz > gpu[i - 1].kilohertz, gpu[i].bandwidth > 0, Int(gpu[i].bandwidth) < bandwidthCount else { return false }
            i += 1
        }
        i = 1
        while i < gmuCount {
            guard gmu[i].kilohertz > gmu[i - 1].kilohertz else { return false }
            i += 1
        }
        return true
    }

    /// Encodes the X2-85 operating points. Without a fuse every point is
    /// kept, and the driver trims them to the bin it reads at power-up.
    public init?(rails: AdrenoRails, speedFuse: UInt32? = nil) {
        self.init(addresses: AdrenoBandwidthRow(rails.sh0.address, rails.mc0.address, rails.acv.address), config: rails.cn0.address)
        trimToFuse = speedFuse == nil
        let built = withUnsafeTemporaryAllocation(of: AdrenoOperatingPoint.self, capacity: 16) { t -> Bool in
            let mask = speedFuse.map { AdrenoX285.speedBin($0) } ?? 1
            var n = 0, i = 0
            while i < 60 {
                if AdrenoX285.points[i + 3] & mask == mask {
                    t.initializeElement(at: n, to: AdrenoOperatingPoint(kilohertz: AdrenoX285.points[i], level: UInt16(AdrenoX285.points[i + 1]),
                                                                        kilobytesPerSecond: AdrenoX285.points[i + 2], adaptiveClock: AdrenoX285.points[i + 4]))
                    n += 1
                }
                i += 5
            }
            i = 0
            while i < 4 {
                t.initializeElement(at: 12 + i, to: AdrenoOperatingPoint(kilohertz: AdrenoX285.gmuPoints[i * 2], level: UInt16(AdrenoX285.gmuPoints[i * 2 + 1])))
                i += 1
            }
            return build(rails, UnsafeBufferPointer(rebasing: t[0..<n]), UnsafeBufferPointer(rebasing: t[12..<16]))
        }
        guard built else { return nil }
    }

    /// Encodes caller-supplied operating points, slowest first, without an
    /// "off" entry.
    public init?(rails: AdrenoRails, gpu g: UnsafeBufferPointer<AdrenoOperatingPoint>, gmu m: UnsafeBufferPointer<AdrenoOperatingPoint>) {
        self.init(addresses: AdrenoBandwidthRow(rails.sh0.address, rails.mc0.address, rails.acv.address), config: rails.cn0.address)
        guard build(rails, g, m) else { return nil }
    }

    // MARK: Encoding

    static func usable(_ r: RPMhResource) -> Bool { r.cornerCount > 0 && r.cornerCount <= 64 }
    static func corner(_ r: RPMhResource, _ i: UInt32) -> UInt16 { Bytes.r16(r.auxiliary, Int(i) * 2) }
    static func clamped(_ r: RPMhResource, _ level: UInt16) -> UInt32 { r.corner(atLeast: level) ?? UInt32(max(r.cornerCount - 1, 0)) }

    /// Level in the top half, then the secondary and primary corner indices.
    public static func railVote(level: UInt16, primary: RPMhResource, secondary: RPMhResource) -> UInt32? {
        guard usable(primary), usable(secondary), let p = primary.corner(atLeast: level) else { return nil }
        let actual = corner(primary, p)
        return UInt32(actual) << 16 | clamped(secondary, actual) << 8 | p
    }

    /// Command word for one bandwidth resource.
    public static func bandwidthVote(_ r: RPMhResource, kilobytesPerSecond bw: UInt32, busWidth: UInt32, commit: Bool) -> UInt32? {
        let unit = UInt64(Bytes.r32(r.auxiliary, 0)), width = UInt64(Bytes.r16(r.auxiliary, 4))
        guard r.auxiliary.count >= 8, unit > 0, width > 0, busWidth > 0 else { return nil }
        guard bw > 0 else { return RPMhCommand.bandwidth(0, average: 0, peak: 0, commit: commit).data }
        let v = UInt32(min(max(UInt64(bw) * width / UInt64(busWidth) * 1000 / unit, 1), 0x3fff))
        return RPMhCommand.bandwidth(0, average: v, peak: v, commit: commit).data
    }

    private static func row(_ r: AdrenoRails, _ bw: UInt32) -> AdrenoBandwidthRow? {
        guard r.acv.auxiliary.count >= 8 else { return nil }
        let d0 = Bytes.r8(r.sh0.auxiliary, 6), d1 = Bytes.r8(r.mc0.auxiliary, 6), d2 = Bytes.r8(r.acv.auxiliary, 6)
        guard let a = bandwidthVote(r.sh0, kilobytesPerSecond: bw, busWidth: 16, commit: d0 != d1),
              let b = bandwidthVote(r.mc0, kilobytesPerSecond: bw, busWidth: 4, commit: d1 != d2) else { return nil }
        // The third resource is a mode switch that is valid even at zero.
        let c: UInt32 = bw == 0 ? 0x4000_0000 : 0x6000_0000 | (bw >= 16_500_000 ? 4 : 0)
        return AdrenoBandwidthRow(a, b, c)
    }

    private mutating func build(_ r: AdrenoRails, _ g: UnsafeBufferPointer<AdrenoOperatingPoint>,
                                _ m: UnsafeBufferPointer<AdrenoOperatingPoint>) -> Bool {
        guard g.count > 0, g.count < Self.maximumLevels, m.count > 0, m.count < Self.maximumGMULevels,
              Self.usable(r.gfx), Self.usable(r.cx), Self.usable(r.mx) else { return false }
        var second = r.mx
        if let x = r.gmxc, Self.usable(x) { second = x }
        guard let g0 = Self.railVote(level: 0, primary: r.gfx, secondary: second),
              let m0 = Self.railVote(level: 0, primary: r.cx, secondary: r.mx), let off = Self.row(r, 0) else { return false }
        gpu[0] = AdrenoGPULevel(kilohertz: 0, vote: g0, dependency: 0xffff_ffff, bandwidth: 0)
        gmu[0] = AdrenoGMULevel(kilohertz: 0, vote: m0)
        rows[0] = off

        // Distinct bandwidths in ascending order.
        var order = [16 of UInt32](repeating: 0)
        var n = 1, i = 0
        while i < g.count {
            let bw = g[i].kilobytesPerSecond
            guard bw > 0 else { return false }
            var k = 1
            while k < n && order[k] < bw { k += 1 }
            if k == n || order[k] != bw {
                var j = n
                while j > k { order[j] = order[j - 1]; j -= 1 }
                order[k] = bw
                n += 1
            }
            i += 1
        }
        i = 1
        while i < n {
            guard let row = Self.row(r, order[i]) else { return false }
            rows[i] = row
            i += 1
        }

        i = 0
        while i < g.count {
            let p = g[i]
            guard let v = Self.railVote(level: p.level, primary: r.gfx, secondary: second) else { return false }
            var dep: UInt32 = 0x3fff << 14 | Self.clamped(r.mx, p.level) << 8 | 0xff
            if let bx = r.gbx, Self.usable(bx) {
                dep = dep & ~(0x3f << 20) | Self.clamped(bx, UInt16(v >> 16)) << 20
            }
            var k = 1
            while order[k] != p.kilobytesPerSecond { k += 1 }
            gpu[i + 1] = AdrenoGPULevel(kilohertz: p.kilohertz, vote: v, dependency: dep, bandwidth: UInt8(k), adaptiveClock: p.adaptiveClock)
            i += 1
        }
        i = 0
        while i < m.count {
            guard let v = Self.railVote(level: m[i].level, primary: r.cx, secondary: r.mx) else { return false }
            gmu[i + 1] = AdrenoGMULevel(kilohertz: m[i].kilohertz, vote: v)
            i += 1
        }
        gpuCount = g.count + 1; gmuCount = m.count + 1; bandwidthCount = n
        return isValid
    }

    /// Highest level at or below `kilohertz`, never below the slowest.
    public func level(atMost kilohertz: UInt32) -> Int {
        var i = 1
        while i + 1 < gpuCount && gpu[i + 1].kilohertz <= kilohertz { i += 1 }
        return i
    }

    /// Drops levels above the speed bin the fuse names.
    mutating func limit(speedFuse fuse: UInt32) {
        let mask = AdrenoX285.speedBin(fuse)
        var i = 0
        while i < 60 {
            if AdrenoX285.points[i + 3] & mask == 0 {
                let cap = AdrenoX285.points[i]
                while gpuCount > 2 && gpu[gpuCount - 1].kilohertz >= cap { gpuCount -= 1 }
                return
            }
            i += 5
        }
    }
}
