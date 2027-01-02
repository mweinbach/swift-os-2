/// What the device tree says about one Qualcomm root complex.
public struct PCIeQcomSetup {
    /// Physical addresses of the "dbi", "atu", and "config" blocks.
    public var dbi: UInt64
    public var atu: UInt64
    public var config: MMIORange
    public var windows: PCIHostWindows
    /// `dma-ranges`, when present.
    public var dmaWindows = PCIHostWindows()
    public var lanes = 0
    /// Highest generation to train at, or 0 for the hardware limit.
    public var maxSpeed = 0
    public var lastBus: UInt8 = 255
    public var segment: UInt16 = 0
    public var iommuMap = PCIHostIDMap()
    public var msiMap = PCIHostIDMap()
    /// Load the requester-to-stream table even for a linear map.
    public var forceStreamTable = false
    /// Raw `eq-presets-8gts`, `-16gts`, and `-32gts` properties.
    public var presets8 = Bytes.empty, presets16 = Bytes.empty, presets32 = Bytes.empty
    public var linkTimeout: UInt64 = 1_000_000
    public var resetHold: UInt64 = 100_000
    /// Unmask link-down and MSI events on the "global" interrupt.
    public var globalInterrupt = false
    /// ECAM address firmware uses for this controller, as MCFG gives it.
    /// Adoption then goes through it and leaves the ATU unexamined.
    public var firmwareECAM: UInt64 = 0
    /// Powers the endpoint while PERST# is held, such as a Wi-Fi module.
    /// Returns a raw `DriverStatus`.
    public var endpointPower: (@convention(c) (UnsafeMutableRawPointer?, Bool) -> UInt8)?
    public var endpointContext: UnsafeMutableRawPointer?
    func powerEndpoint(_ on: Bool) -> DriverStatus {
        guard let p = endpointPower else { return .success }
        return DriverStatus(rawValue: p(endpointContext, on)) ?? .fault
    }

    public init(dbi: UInt64, atu: UInt64, config: MMIORange, windows: PCIHostWindows, lanes: Int = 0) {
        self.dbi = dbi; self.atu = atu; self.config = config; self.windows = windows; self.lanes = lanes
    }
}

/// Qualcomm PCIe root complex ("qcom,glymur-pcie", "qcom,pcie-x1e80100").
/// It is itself the configuration access for a `PCIHost`.
public struct PCIeQcomHost<R: RegisterAccess, S: DeviceResources, P: PHYDriver, C: DriverClock>: PCIBusConfig {
    public enum Step: UInt8 {
        case off, hold, domain, supply, clocks, reset, parf, phy, endpoint, core, release
        case streams, translation, train, settle, up, inspect, relocate, lost
    }

    enum Access { case none, window, ecam }

    public var parf: R
    public private(set) var dbi: R
    public private(set) var atu: PCIeATU<R>
    public private(set) var config: R
    public var resources: S
    public var port: S?
    public var phy: P
    public var clock: C
    public var setup: PCIeQcomSetup

    public private(set) var step = Step.off
    public private(set) var status = DriverStatus.success
    /// Raw register value behind the latest failure.
    public private(set) var lastError: UInt32 = 0
    public private(set) var failedResource = HardwareName()
    public private(set) var version: UInt32 = 0
    public private(set) var adopted = false
    /// Where the DBI and ATU blocks answer now.
    public private(set) var liveDBI: UInt64 = 0
    public private(set) var liveATU: UInt64 = 0
    /// Windows usable for BAR assignment.
    public private(set) var windows = PCIHostWindows()

    let home: (dbi: R, atu: R, config: R)
    var held = BitSet64()
    var pin: UInt8 = 0
    var phyOn = false, endpointOn = false
    var cap: UInt64 = 0
    var access = Access.none
    var region = 0
    var window = MMIORange()
    var ecamLast: UInt8 = 255

    public static func supports(_ compatible: UnsafeRawBufferPointer) -> Bool {
        Bytes.equal(compatible, "qcom,glymur-pcie") || Bytes.equal(compatible, "qcom,pcie-x1e80100")
    }

    /// `port` holds the resources of the root port child node, where newer
    /// trees put "reset" and "wake". Without it "perst" is used.
    public init?(parf: R, dbi: R, atu: R, config: R, resources: S, port: S? = nil, phy: P, clock: C, setup: PCIeQcomSetup) {
        guard parf.apertureByteCount >= 0x2c04, dbi.apertureByteCount >= 0xb90, atu.apertureByteCount >= 0x200,
              config.apertureByteCount >= 0x1000, setup.config.isValid, setup.config.length >= 0x1000,
              setup.lastBus >= 1, setup.maxSpeed >= 0, setup.maxSpeed <= 6,
              setup.lanes == 0 || (setup.lanes > 0 && setup.lanes <= 16 && setup.lanes & (setup.lanes - 1) == 0) else { return nil }
        self.parf = parf; self.dbi = dbi; self.atu = PCIeATU(atu); self.config = config
        home = (dbi, atu, config)
        self.resources = resources; self.port = port; self.phy = phy; self.clock = clock; self.setup = setup
    }

    // MARK: Resources

    // 0 domain, 1-2 supplies, 3-6 slot supplies, 7-13 clocks.
    static func name(_ i: Int) -> StaticString {
        switch i {
        case 0: return ""
        case 1: return "vdda"
        case 2: return "vddpe-3v3"
        case 3: return "vpcie3v3"
        case 4: return "vpcie3v3aux"
        case 5: return "vpcie12v"
        case 6: return "vpcie1v8"
        case 7: return "aux"
        case 8: return "cfg"
        case 9: return "bus_master"
        case 10: return "bus_slave"
        case 11: return "slave_q2a"
        case 12: return "noc_aggr"
        default: return "cnoc_sf_axi"
        }
    }

    mutating func toggle(_ i: Int, _ on: Bool) -> DriverStatus {
        let n = Self.name(i)
        if i == 0 { return resources.setPowerDomain(n, on: on) }
        if i >= 7 { return resources.setClock(n, on: on) }
        if i >= 3 {
            guard port != nil else { return .unsupported }
            return port!.setSupply(n, on: on)
        }
        return resources.setSupply(n, on: on)
    }

    mutating func take(_ range: ClosedRange<Int>) -> DriverStatus {
        var i = range.lowerBound
        while i <= range.upperBound {
            if !held.contains(i) {
                let s = toggle(i, true)
                if s == .success { held.insert(i) }
                else if s != .unsupported || (i >= 7 && i <= 10) { failedResource = HardwareName(literal: Self.name(i)); return s }
            }
            i += 1
        }
        return .success
    }

    mutating func note(_ s: DriverStatus, _ n: StaticString) -> DriverStatus {
        if s == .unsupported { return .success }
        if s != .success { failedResource = HardwareName(literal: n) }
        return s
    }

    mutating func setReset(_ on: Bool) -> DriverStatus {
        switch pin {
        case 1: return resources.setPin("perst", active: on)
        case 2: return port!.setPin("reset", active: on)
        default: return .success
        }
    }

    mutating func holdReset() -> DriverStatus {
        pin = 0
        var s = resources.setPin("perst", active: true)
        if s == .success { pin = 1 }
        else if s != .unsupported { failedResource = HardwareName(literal: "perst"); return s }
        else if port != nil {
            s = port!.setPin("reset", active: true)
            if s == .success { pin = 2 }
            else if s != .unsupported { failedResource = HardwareName(literal: "reset"); return s }
        }
        clock.delay(microseconds: 1000)
        return .success
    }

    /// Whether the endpoint is asserting WAKE#.
    public mutating func wakeRequested() -> Bool? {
        if port != nil, let w = port!.pin("wake") { return w }
        return resources.pin("wake")
    }

    mutating func drop() -> DriverStatus {
        var worst = DriverStatus.success
        func keep(_ s: DriverStatus) { if s != .success && s != .unsupported && worst == .success { worst = s } }
        if step == .train || step == .settle || step == .up || step == .lost { parf.modify32(0x1b0, clear: 0x100) }
        access = .none
        keep(setReset(true))
        if endpointOn { keep(setup.powerEndpoint(false)); endpointOn = false }
        if phyOn { keep(phy.powerOff()); phyOn = false }
        if held.contains(8) { parf.modify32(0x40, set: 1) }
        var i = 13
        while i >= 0 {
            if held.contains(i) { keep(toggle(i, false)); held.remove(i) }
            i -= 1
        }
        return worst
    }

    mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus {
        status = s; lastError = raw
        _ = drop()
        return s
    }

    // MARK: Cold start

    /// Powers the controller and trains the link from reset.
    public mutating func start() -> DriverStatus {
        guard step != .up else { return .success }
        status = .success; lastError = 0; failedResource = HardwareName(); adopted = false
        dbi = home.dbi; atu = PCIeATU(home.atu); config = home.config
        liveDBI = setup.dbi; liveATU = setup.atu

        step = .hold
        var s = note(resources.selectPins("default"), "default")
        if s == .success && port != nil { s = note(port!.selectPins("default"), "default") }
        if s == .success { s = holdReset() }
        guard s == .success else { return fail(s) }
        step = .domain
        s = take(0...0)
        guard s == .success else { return fail(s) }
        step = .supply
        s = take(1...2)
        guard s == .success else { return fail(s) }
        step = .clocks
        _ = resources.setClockRate("aux", hertz: 19_200_000)
        s = take(7...13)
        guard s == .success else { return fail(s) }

        step = .reset
        s = resources.setReset("pci", asserted: true)
        if s != .success { failedResource = HardwareName(literal: "pci"); return fail(s) }
        s = note(resources.setReset("link_down", asserted: true), "link_down")
        guard s == .success else { return fail(s) }
        clock.delay(microseconds: 1000)
        s = resources.setReset("pci", asserted: false)
        if s != .success { failedResource = HardwareName(literal: "pci"); return fail(s) }
        s = note(resources.setReset("link_down", asserted: false), "link_down")
        guard s == .success else { return fail(s) }
        clock.delay(microseconds: 1000)

        step = .parf
        parf.write32(4, 0x1000)                       // root complex
        parf.modify32(0x40, clear: 1)                 // PHY out of test power-down
        parf.write64(setup.dbi, 0x350)
        parf.write64(setup.atu, 0x634)
        parf.write64(0x8000_0000 << 32, 0x358)        // slave address space
        parf.modify32(0x00, clear: 1 << 29 | 1 << 26)
        parf.modify32(0x174, set: 0x10)               // bypass MHI clock gating
        parf.modify32(0x20, clear: 0x20)              // allow L1
        parf.modify32(0x1a8, set: 1 << 31)
        let type = parf.read32(0x1000)
        guard type == 4 else { return fail(.fault, type) }

        step = .phy
        s = phy.setMode(0, flipped: false)
        if s == .success { s = phy.powerOn() }
        guard s == .success else { return fail(s) }
        phyOn = true

        step = .endpoint
        s = take(3...6)
        guard s == .success else { return fail(s) }
        if setup.endpointPower != nil {
            s = setup.powerEndpoint(true)
            guard s == .success else { return fail(s) }
            endpointOn = true
        }

        step = .core
        s = findCore()
        guard s == .success else { return fail(s, lastError) }
        parf.write64(setup.dbi, 0x380)
        parf.write64(0, 0x360); parf.write64(UInt64.max, 0x368)
        parf.write64(0, 0x370); parf.write64(UInt64.max, 0x378)

        step = .release
        clock.delay(microseconds: setup.resetHold)
        s = setReset(false)
        guard s == .success else { return fail(s) }
        clock.delay(microseconds: 1000)

        step = .streams
        if setup.forceStreamTable || !PCIeStreamTable.isLinear(setup.iommuMap) {
            s = PCIeStreamTable.load(setup.iommuMap, &parf)
            guard s == .success else { return fail(s) }
        }

        step = .translation
        s = configureCore()
        guard s == .success else { return fail(s, lastError) }

        step = .train
        parf.write32(0xffff_ffff, 0x228)
        parf.write32(setup.globalInterrupt ? 0x7f80_0002 : 0, 0x22c)
        parf.modify32(0x1b0, set: 0x100)
        var r = dbi
        let link = cap + 0x10
        var ok = clock.wait(microseconds: setup.linkTimeout) { r.read32(link) & (0x2000 << 16) != 0 }
        if ok {
            // Let the climb from 2.5 GT/s finish.
            clock.delay(microseconds: 2000)
            ok = clock.wait(microseconds: setup.linkTimeout) { r.read32(link) & (0x2800 << 16) == 0x2000 << 16 }
        }
        dbi = r
        guard ok else { return fail(.timedOut, parf.read32(0x1b0)) }

        step = .settle
        clock.delay(microseconds: 100_000)
        parf.write32(0xffff_ffff, 0x228)
        access = .window; region = 0; window = setup.config
        step = .up
        return .success
    }

    mutating func findCore() -> DriverStatus {
        let id = dbi.read32(0)
        guard id != 0, id != 0xffff_ffff else { lastError = id; return .fault }
        version = dbi.read32(0x8f8)
        var c = PCIeRootConfig(dbi: dbi)
        let found = c.capability(.express, PCIeLocation())
        dbi = c.dbi
        guard let f = found, f <= 0xc0 else { lastError = dbi.read32(0x34); return .fault }
        cap = UInt64(f)
        let viewport = dbi.read32(0x900)
        guard viewport == 0xffff_ffff else { lastError = viewport; return .unsupported }
        return .success
    }

    mutating func configureCore() -> DriverStatus {
        dbi.modify32(0x8bc, set: 1)
        defer { dbi.modify32(0x8bc, clear: 1) }
        let linkCap = dbi.read32(cap + 0xc)
        var speed = Int(linkCap & 0xf)
        if setup.maxSpeed > 0 && setup.maxSpeed < speed {
            speed = setup.maxSpeed
            dbi.write32((dbi.read32(cap + 0x30) & 0xfff0) | UInt32(speed), cap + 0x30)
            dbi.modify32(cap + 0xc, clear: 0xf, set: UInt32(speed))
        }
        let lanes = setup.lanes > 0 ? setup.lanes : Int((linkCap >> 4) & 0x3f)
        guard lanes > 0, lanes <= 16, lanes & (lanes - 1) == 0 else { lastError = linkCap; return .invalidArgument }
        // These ports do not support L0s or hot-plug completion notices.
        dbi.modify32(cap + 0xc, clear: 0x400 | 0x3f0, set: UInt32(lanes) << 4)
        dbi.modify32(cap + 0x14, clear: 1, set: 1 << 18)
        dbi.modify32(0x710, clear: 0x80 | 0x3f << 16, set: 0x20 | UInt32(lanes * 2 - 1) << 16)
        dbi.modify32(0x80c, clear: 0x1f00, set: 0x100 | 1 << 17)

        dbi.write32(0, 0x10); dbi.write32(0, 0x14)
        dbi.modify32(0x3c, clear: 0xff00, set: 0x100)
        dbi.modify32(0x18, clear: 0xffffff, set: UInt32(setup.lastBus) << 16 | 0x100)
        dbi.modify32(0x08, clear: 0xffff_0000, set: 0x0604_0000)
        dbi.write32(0x107, 0x04)

        var g = 3
        while g <= min(speed, 5) {
            dbi.modify32(0x890, clear: 1 | 3 << 24, set: UInt32(g - 3) << 24)
            dbi.modify32(0x8ac, clear: 0x3ffff, set: 0x155a1)
            dbi.modify32(0x8a8, clear: 0x01ff_ff1f)
            g += 1
        }
        if speed == 4 {
            dbi.modify32(0xb80, clear: 0x3f7f_3f3f, set: 0x2478_3210)
            dbi.modify32(0xb84, clear: 0x1f << 16 | 1 << 25, set: 0x1d00_3f3f | UInt32(lanes) << 16)
        }
        if speed >= 3 { presets(.secondary, 0xc, setup.presets8, lanes, wide: true) }
        if speed >= 4 { presets(.gen4, 0x20, setup.presets16, lanes, wide: false) }
        if speed >= 5 { presets(.gen5, 0x20, setup.presets32, lanes, wide: false) }

        var s = atu.detect()
        guard s == .success else { lastError = 0; return s }
        windows = PCIHostWindows()
        var next = 1, i = 0
        while i < setup.windows.count {
            let w = setup.windows[i]
            i += 1
            // Identity-mapped memory passes straight through.
            if w.kind == .memory && w.isIdentity { windows.add(w); continue }
            if let n = atu.map(w, from: next) { next = n; windows.add(w) }
            else if w.kind == .memory { lastError = UInt32(truncatingIfNeeded: w.cpu); s = .exhausted; return s }
        }
        next = 0; i = 0
        while i < setup.dmaWindows.count {
            let w = setup.dmaWindows[i]
            i += 1
            if w.kind != .memory || w.isIdentity { continue }
            guard let n = atu.map(w, from: next, inbound: true) else { lastError = UInt32(truncatingIfNeeded: w.cpu); return .exhausted }
            next = n
        }
        return .success
    }

    mutating func presets(_ c: PCIeExtendedCapability, _ offset: UInt64, _ p: UnsafeRawBufferPointer, _ lanes: Int, wide: Bool) {
        let size = wide ? 2 : 1
        guard p.count >= lanes * size else { return }
        var r = PCIeRootConfig(dbi: dbi)
        guard let at = r.extendedCapability(c, PCIeLocation()) else { return }
        let base = UInt64(at) + offset
        guard base + UInt64(lanes * size) <= dbi.apertureByteCount & ~3 else { return }
        var o = 0
        while o < lanes * size {
            var w = dbi.read32(base + UInt64(o))
            var k = 0
            while k < 4 && o + k < lanes * size {
                let v = wide ? UInt32(Bytes.r16be(p, o + k)) : UInt32(p[o + k])
                let m: UInt32 = wide ? 0xffff : 0xff
                w = w & ~(m << UInt32(k * 8)) | v << UInt32(k * 8)
                k += size
            }
            dbi.write32(w, base + UInt64(o))
            o += 4
        }
    }

    // MARK: Adoption

    /// Takes over a link firmware left running. Firmware may have moved
    /// the DBI and ATU blocks; `map` must then provide access to them.
    /// With `InheritedResources` the caller vouches that PARF is clocked.
    public mutating func adopt(map: (MMIORange) -> R? = { _ in nil }) -> DriverStatus {
        guard step != .up else { return .success }
        status = .success; lastError = 0; failedResource = HardwareName()
        func refuse(_ me: inout Self, _ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus {
            me.status = s; me.lastError = raw; me.access = .none
            var i = 13
            while i >= 0 { if me.held.contains(i) { _ = me.toggle(i, false); me.held.remove(i) }; i -= 1 }
            return s
        }
        step = .domain
        var s = take(0...13)
        guard s == .success else { return refuse(&self, s) }

        step = .inspect
        let ltssm = parf.read32(0x1b0), type = parf.read32(0x1000)
        guard type == 4, ltssm & 0x100 != 0 || (0x11...0x14).contains(ltssm & 0x3f) else { return refuse(&self, .notReady, ltssm) }
        guard parf.read32(0) & (1 << 26) == 0 else { return refuse(&self, .notReady, parf.read32(0)) }
        liveDBI = parf.read64(0x350); liveATU = parf.read64(0x634)
        if setup.firmwareECAM != 0 { liveDBI = setup.firmwareECAM }
        if liveDBI == 0 { liveDBI = setup.dbi }
        if liveATU == 0 { liveATU = liveDBI &+ (setup.atu &- setup.dbi) }

        step = .relocate
        dbi = home.dbi; atu = PCIeATU(home.atu); config = home.config
        if liveDBI != setup.dbi {
            guard let m = map(MMIORange(base: liveDBI, length: 0x1000)), m.apertureByteCount >= 0x904 else { return refuse(&self, .notReady) }
            dbi = m
        }
        var haveATU = setup.firmwareECAM == 0
        if haveATU && liveATU != setup.atu {
            if let m = map(MMIORange(base: liveATU, length: home.atu.apertureByteCount)), m.apertureByteCount >= 0x200 { atu = PCIeATU(m) }
            else { haveATU = false }
        }

        step = .inspect
        s = findCore()
        guard s == .success else { return refuse(&self, s, lastError) }
        guard linkUp() else { return refuse(&self, .notReady, dbi.read32(cap + 0x10)) }

        step = .translation
        if haveATU { atu.inspect() }
        let buses = dbi.read32(0x18)
        let second = UInt64((buses >> 8) & 0xff), last = UInt64((buses >> 16) & 0xff)
        guard second > 0, last >= second else { return refuse(&self, .notReady, buses) }
        windows = PCIHostWindows()
        var found: PCIeATU<R>.Region?
        var i = 0
        while i < atu.outbound {
            if let r = atu.region(i) {
                if r.kind == 4 && found == nil { found = r }
                if r.kind == 0 && r.base != r.target { windows.add(PCIHostWindow(.memory, bus: r.target, cpu: r.base, length: r.length, wide: true)) }
                if r.kind == 2 { windows.add(PCIHostWindow(.io, bus: r.target, cpu: r.base, length: r.length)) }
            }
            i += 1
        }
        // Without recorded windows, adopted BARs are taken as identity mapped.
        if windows.count > 0 {
            i = 0
            while i < setup.windows.count {
                let w = setup.windows[i]
                if w.kind == .memory && w.isIdentity { windows.add(w) }
                i += 1
            }
        }

        if let r = found, !r.shifted {
            guard r.length >= 0x1000 else { return refuse(&self, .fault, UInt32(truncatingIfNeeded: r.length)) }
            let w = MMIORange(base: r.base, length: min(r.length, 0x1000))
            if r.base != setup.config.base {
                guard let m = map(w), m.apertureByteCount >= 0x1000 else { return refuse(&self, .notReady) }
                config = m
            }
            access = .window; region = r.index; window = MMIORange(base: r.base, length: r.length)
        } else {
            // Either a shifted region or the wrapper's own ECAM decoder.
            var base = setup.firmwareECAM != 0 ? setup.firmwareECAM : parf.read64(0x380)
            ecamLast = 255
            if let r = found {
                base = r.base &- (second << 20)
                // Deeper buses need a second shifted region right behind.
                ecamLast = UInt8(min(255, second + max(r.length >> 20, 1) - 1))
                i = 0
                while i < atu.outbound {
                    if let n = atu.region(i), n.kind == 5, n.shifted, n.base == base &+ ((second + 1) << 20) {
                        ecamLast = UInt8(min(255, second + (n.length >> 20)))
                    }
                    i += 1
                }
            } else if base == 0 || base != liveDBI {
                return refuse(&self, haveATU ? .unsupported : .notReady, UInt32(truncatingIfNeeded: base))
            }
            let span = MMIORange(base: base, length: (min(last, UInt64(ecamLast)) + 1) << 20)
            guard span.isValid, let m = map(span), m.apertureByteCount >= (second + 1) << 20 else { return refuse(&self, .notReady) }
            config = m; access = .ecam
        }
        adopted = true; step = .up
        return .success
    }

    /// Adopts a running link, or trains one when firmware left none. A
    /// running link that cannot be reached is left alone.
    public mutating func open(map: (MMIORange) -> R? = { _ in nil }) -> DriverStatus {
        let s = adopt(map: map)
        return s == .notReady && step == .inspect ? start() : s
    }

    public mutating func stop() -> DriverStatus {
        guard step == .up || step == .lost else { return .success }
        if adopted {
            // Leave firmware's state as found.
            var i = 13
            while i >= 0 { if held.contains(i) { _ = toggle(i, false); held.remove(i) }; i -= 1 }
            access = .none; step = .off; adopted = false
            return .success
        }
        let s = drop()
        step = .off; status = s
        return s
    }

    // MARK: Running

    public mutating func ltssm() -> UInt8 { UInt8(parf.read32(0x1b0) & 0x3f) }

    mutating func linkUp() -> Bool {
        let v = dbi.read32(cap + 0x10)
        return v != 0xffff_ffff && v & (0x2000 << 16) != 0
    }

    public mutating func link() -> PCIeLink? {
        guard step == .up || step == .lost else { return nil }
        return link(PCIeLocation())
    }

    /// Notices a lost link. Returns true while the link is usable.
    @discardableResult
    public mutating func poll() -> Bool {
        guard step == .up else { return false }
        let events = parf.read32(0x224)
        if events != 0 && events != 0xffff_ffff { parf.write32(events, 0x228) }
        // Firmware may have left a stale event latched.
        if (events & 2 != 0 && !adopted) || !linkUp() {
            lastError = parf.read32(0x1b0)
            // Keep later accesses to dead BARs off the bus.
            if !adopted { parf.modify32(0, set: 1 << 26); _ = parf.read32(0) }
            step = .lost; status = .fault
            return false
        }
        return true
    }

    /// Sets up the built-in MSI receiver on this controller.
    public mutating func msiReceiver(target t: UInt64? = nil, groups: Int = 8) -> PCIeMSIReceiver<R>? {
        guard step == .up else { return nil }
        let a = t ?? setup.config.base
        return PCIeMSIReceiver(dbi: dbi, target: a, groups: groups)
    }

    /// Options for enumerating behind this controller.
    public func hostOptions() -> PCIHostOptions {
        var o = PCIHostOptions(adopted ? .adopt : .assign)
        o.lastBus = setup.lastBus; o.skipRootBARs = true; o.segment = setup.segment
        return o
    }

    public func makeHost(storage: UnsafeMutableBufferPointer<PCIeDevice>) -> PCIHost<Self> {
        var h = PCIHost(config: self, windows: windows, options: hostOptions(), storage: storage)
        h.iommuMap = setup.iommuMap; h.msiMap = setup.msiMap
        return h
    }

    // MARK: PCIBusConfig

    mutating func route(_ bus: UInt8, _ dev: UInt8, _ fn: UInt8, _ o: UInt16) -> UInt64? {
        guard step == .up, dev < 32, fn < 8, o < 4096, linkUp() else { return nil }
        let buses = dbi.read32(0x18)
        let second = UInt8(truncatingIfNeeded: buses >> 8), last = UInt8(truncatingIfNeeded: buses >> 16)
        guard bus >= second, bus <= last, bus != second || dev == 0 else { return nil }
        let rid = UInt32(bus) << 8 | UInt32(dev) << 3 | UInt32(fn)
        let off = UInt64(o & 0xffc)
        switch access {
        case .none: return nil
        case .ecam:
            guard bus <= ecamLast else { return nil }
            let a = UInt64(rid) << 12 | off
            return a + 4 <= config.apertureByteCount ? a : nil
        case .window:
            let kind: PCIeATU<R>.Kind = bus == second ? .config0 : .config1
            let want = UInt64(rid) << 16
            // Copies of this value share the region, so ask the hardware.
            let now = atu.region(region)
            if now?.kind != kind.rawValue || now?.target != want {
                guard atu.program(region, kind, base: window.base, target: want, length: window.length) == .success else { return nil }
            }
            return off
        }
    }

    public mutating func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32 {
        if bus == 0 {
            guard step == .up || step == .lost, device == 0, function == 0, UInt64(offset) + 4 <= dbi.apertureByteCount else { return 0xffff_ffff }
            return dbi.read32(UInt64(offset & 0xffc))
        }
        guard let a = route(bus, device, function, offset) else { return 0xffff_ffff }
        return config.read32(a)
    }

    public mutating func write32(_ v: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) {
        if bus == 0 {
            if step == .up && device == 0 && function == 0 && UInt64(offset) + 4 <= dbi.apertureByteCount { dbi.write32(v, UInt64(offset & 0xffc)) }
            return
        }
        if let a = route(bus, device, function, offset) { config.write32(v, a) }
    }

    public func write(_ w: inout TextWriter) {
        w.text("pcie"); w.kv("step", UInt64(step.rawValue)); w.kv("status", status.label)
        w.kv("err", hex: UInt64(lastError)); w.kv("core", hex: UInt64(version))
        if !failedResource.isEmpty { w.text(" res="); w.name(failedResource) }
        if adopted { w.kv("dbi", hex: liveDBI) }
        w.byte(10)
    }
}
