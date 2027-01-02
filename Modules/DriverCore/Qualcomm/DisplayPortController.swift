/// Transfer unit layout for one stream. With moderation, `upper` units of
/// `valid` symbols alternate with `lower` units one symbol shorter.
public struct DisplayPortTU: Equatable {
    public var size: UInt32 = 0, valid: UInt32 = 0, delay: UInt32 = 0
    public var upper: UInt32 = 0, lower: UInt32 = 0

    public var boundary: UInt32 { valid | delay << 16 }
    public var moderation: UInt32 { upper == 0 ? 0 : 1 | (valid - 1) << 1 | upper << 16 | lower << 20 }

    static func up(_ a: UInt64, _ b: UInt64) -> UInt64 { (a + b - 1) / b }

    /// Searches for the layout that overshoots the stream rate least while
    /// keeping the start delay inside horizontal blanking.
    public init?(_ t: VideoTiming, _ link: DisplayPortLink, bpp: UInt32) {
        guard t.isValid, t.pixelKHz <= 2_000_000, link.rate >= 100, link.rate <= 1000, link.lanes >= 1, link.lanes <= 4,
              bpp >= 6, bpp <= 48 else { return nil }
        let p = UInt64(t.pixelKHz), l = UInt64(link.rate) * 1000, n = UInt64(link.lanes), b = UInt64(bpp)
        let w = UInt64(t.width), blank = UInt64(t.hTotal) - w
        guard p * b <= l * 8 * n, blank > 4 else { return nil }
        let one: UInt64 = 1 << 20
        let exact = p * b * one / (l * 8 * n)
        let ratio = w % n == 0 ? exact : min(one, exact * 1001 / 1000)
        let bytes = w * b / 8
        let room = min(1023, min(blank - 4, w) * l / p)
        let margin = Self.up(4 * l, p)
        func lag(_ excess: UInt64) -> UInt64 { Self.up(Self.up(excess * 8, b) * l, p) }

        var best = UInt64.max, bestEven = false
        var size: UInt64 = 32
        while size <= 64 {
            let need = ratio * size, v = Self.up(need, one), over = v * one - exact * size
            let units = bytes / v
            let d = lag(Self.up(over * (units + 1), one)) + (size - v) + margin
            let err = (v * one - need) / size
            if d <= room && err < best {
                best = err; bestEven = units % n == 0
                self.size = UInt32(size); valid = UInt32(v); delay = UInt32(d)
            }
            size += 1
        }
        if best > 0 {
            size = 32
            while size <= 64 {
                let need = ratio * size, v = Self.up(need, one)
                var u: UInt64 = 1
                while v > 1 && u <= 15 {
                    var k: UInt64 = 1
                    while k <= 15 {
                        let group = u + k, sum = u * v + k * (v - 1)
                        defer { k += 1 }
                        guard sum * one >= need * group else { continue }
                        let perLane = bytes * group / sum / n
                        guard perLane > 0 else { continue }
                        let rest = perLane % group
                        let sent = perLane / group * sum + min(rest, u) * v + (rest > u ? (rest - u) * (v - 1) : 0)
                        guard sent * one >= need * perLane else { continue }
                        let err = (sent * one / perLane - need) / size
                        let even = bytes * group / sum % n == 0
                        guard err < best, even || !bestEven else { continue }
                        let excess = Self.up((sum * one - exact * size * group) * Self.up(bytes * group, sum) / group, one)
                            + Self.up((v * one - exact * size) * u * n, one)
                        let d = lag(excess) + (size - v + 1) + margin
                        guard d <= room else { continue }
                        best = err; bestEven = even
                        self.size = UInt32(size); valid = UInt32(v); delay = UInt32(d)
                        upper = UInt32(u); lower = UInt32(k)
                    }
                    u += 1
                }
                size += 1
            }
        }
        guard self.size > 0 else { return nil }
    }

    /// M and N for the main stream attributes: pixel clock over link clock.
    public static func clockRatio(_ t: VideoTiming, _ link: DisplayPortLink) -> (m: UInt32, n: UInt32) {
        let l = UInt64(max(link.rate, 1)) * 1000
        var m = UInt64(t.pixelKHz), n = l, a = m, b = n
        while b != 0 { (a, b) = (b, a % b) }
        m /= a; n /= a
        if n < 0x8000 { let s = 0x8000 / n; m *= s; n *= s }
        if n > 0xff_ffff || m > 0xff_ffff { n = 0x8000; m = (UInt64(t.pixelKHz) * n + l / 2) / l }
        return (UInt32(m), UInt32(n))
    }
}

/// The transmit half the trainer drives.
struct DisplayPortTransmitter<R: RegisterAccess, P: DeviceResources, C: DriverClock>: DisplayPortSource {
    var link: R
    var phy: EDPPHY<R, P, C>
    var clock: C
    var raw: UInt32 = 0

    mutating func setPattern(_ p: UInt8) -> DriverStatus {
        link.write32(0, 4)
        guard p >= 1 && p <= 4 else { return .success }
        let bit: UInt32 = 1 << UInt32(p - 1)
        link.write32(bit, 4)
        var r = link, v: UInt32 = 0
        let ok = clock.wait(microseconds: 10_000) { v = r.read32(0x40); return v & (bit << 3) != 0 }
        link = r
        if !ok { raw = v }
        return ok ? .success : .timedOut
    }

    mutating func setDrive(swing: UInt8, emphasis: UInt8) -> DriverStatus { phy.drive(swing: swing, emphasis: emphasis) }
}

/// Qualcomm DisplayPort controller (qcom,glymur-dp) driving one eDP stream.
public struct DisplayPortController<R: RegisterAccess, P: DeviceResources, C: DriverClock>: DisplayPortAux {
    public enum State: UInt8 { case off, adopted, open, trained, streaming }

    var ahb: R, stream: R
    public var aux: DisplayPortAuxEngine<R, C>
    var tx: DisplayPortTransmitter<R, P, C>
    public var resources: P
    var clock: C
    public var limit: DisplayPortLink
    /// Link to try first when it carries the mode. `adopt` sets it to the
    /// one firmware trained.
    public var preferred: DisplayPortLink?
    public private(set) var state = State.off
    public private(set) var trace = EDPTrace()
    public private(set) var caps = DisplayPortCapabilities()
    public private(set) var link: DisplayPortLink?
    public private(set) var bpp: UInt32 = 24
    public private(set) var trainer = DisplayPortTrainer()
    public private(set) var tu: DisplayPortTU?
    public private(set) var revision: UInt32 = 0
    var linkClocks = false

    /// Windows in device tree order: ahb, aux, link, p0.
    public init?(ahb: R, aux: R, link: R, stream: R, phy: EDPPHY<R, P, C>, resources: P, clock: C,
                 limit: DisplayPortLink = DisplayPortLink(rate: 810, lanes: 4)) {
        guard let a = DisplayPortAuxEngine(ahb: ahb, aux: aux, clock: clock),
              link.apertureByteCount >= 0x100, stream.apertureByteCount >= 0x100 else { return nil }
        self.ahb = ahb; self.aux = a; self.stream = stream; self.resources = resources; self.clock = clock; self.limit = limit
        tx = DisplayPortTransmitter(link: link, phy: phy, clock: clock)
    }

    public var phy: EDPPHY<R, P, C> { tx.phy }

    public mutating func read(_ address: UInt32, into out: UnsafeMutableRawBufferPointer) -> DriverStatus { aux.read(address, into: out) }
    public mutating func write(_ address: UInt32, _ data: UnsafeRawBufferPointer) -> DriverStatus { aux.write(address, data) }
    public mutating func readEDID(into out: UnsafeMutableRawBufferPointer) -> Int? { aux.readEDID(into: out) }

    mutating func pulse(_ o: UInt64, _ v: UInt32) {
        ahb.write32(v, o); clock.delay(microseconds: 1000); ahb.write32(0, o)
    }

    /// AUX-only access to a link firmware trained. Nothing on the main link
    /// is changed, and `close` leaves the hardware as found.
    public mutating func adopt() -> DriverStatus {
        guard state == .off else { return .busy }
        trace = EDPTrace(); trace.at("adopt-aux")
        guard trace.check(aux.adopt(), aux.lastError) else { return trace.status }
        revision = ahb.read32(0)
        trace.at("adopt-dpcd")
        var c = DisplayPortCapabilities()
        guard trace.check(DisplayPortCapabilities.read(&aux, into: &c), aux.lastError) else {
            aux.isOpen = false
            return trace.status
        }
        caps = c
        state = .adopted
        let code = aux.dpcdByte(0x100) ?? 0, lanes = (aux.dpcdByte(0x101) ?? 0) & 0x1f
        if lanes == 1 || lanes == 2 || lanes == 4 {
            if code != 0 { link = DisplayPortLink(rate: UInt32(code) * 27, lanes: lanes) }
            else if c.indexedRates, let i = aux.dpcdByte(0x115) {
                var k = 0
                while k < c.rateCount { if c.indices[k] == i & 7 { link = DisplayPortLink(rate: c.rates[k], lanes: lanes) }; k += 1 }
            }
        }
        if let l = link, l.lanes > 1 { preferred = l; tx.phy.adopt() }
        return .success
    }

    /// Brings up the controller, hot-plug detection, and AUX from cold.
    public mutating func open() -> DriverStatus {
        guard state == .off else { return .busy }
        trace = EDPTrace(); trace.at("dp-power")
        guard trace.check(resources.setPowerDomain("", on: true)),
              trace.check(resources.setClocks("core_iface core_aux", on: true)) else { return trace.status }
        revision = ahb.read32(0)
        pulse(0x10, 1)
        ahb.write32(0, 0x20); ahb.write32(0, 0x24)
        aux.open()
        pulse(0x14, 5)
        state = .open
        if tx.phy.powerUp() != .success { trace = tx.phy.trace; close(); return trace.status }
        trace.at("dp-open")
        return .success
    }

    /// Wakes the sink and reads its capabilities.
    public mutating func probe() -> DriverStatus {
        guard state == .open else { return .notReady }
        trace.at("dpcd")
        var c = DisplayPortCapabilities()
        guard trace.check(DisplayPortCapabilities.read(&aux, limit: limit, allowed: EDPPHY<R, P, C>.rates, into: &c), aux.lastError)
        else { return trace.status }
        caps = c
        if c.revision >= 0x11 {
            trace.at("sink-wake")
            guard trace.check(aux.dpcdModify(0x600, clear: 7, set: 1), aux.lastError) else { return trace.status }
            clock.delay(microseconds: 1000)
        }
        // Some Samsung OLED panels ignore backlight writes until the source
        // has identified itself.
        let oui = DisplayPortBytes(0xf0fd8c)
        var seen = DisplayPortBytes()
        if aux.dpcdRead(0x300, 3, &seen) != .success || seen.low != oui.low { _ = aux.dpcdWrite(0x300, 3, oui) }
        return .success
    }

    /// The deepest color up to `bpc` that fits `l`.
    static func depth(_ t: VideoTiming, _ l: DisplayPortLink, bpc: UInt8) -> UInt32? {
        var d: UInt32 = bpc >= 10 ? 30 : bpc >= 8 ? 24 : 18
        while d >= 18 {
            if l.carries(t, bpp: d) && DisplayPortTU(t, l, bpp: d) != nil { return d }
            d -= 6
        }
        return nil
    }

    public func supports(_ t: VideoTiming) -> Bool {
        t.isValid && t.pixelKHz / 2 <= 675_000 && t.hTotal <= 0xffff && t.vTotal <= 0xffff && t.hSync < 0x8000 && t.vSync < 0x8000
            && Self.depth(t, caps.limit, bpc: 6) != nil
    }

    /// The preferred link, or else the slowest at full lane count, that
    /// carries `t` at `bpc`, giving up color depth only when no link carries it.
    func choose(_ t: VideoTiming, bpc: UInt8) -> (DisplayPortLink, UInt32)? {
        var d: UInt8 = min(max(bpc, 6), 10) & ~1
        if let l = preferred, l.lanes > 1, l.lanes <= caps.maxLanes, caps.index(of: l.rate) != nil,
           Self.depth(t, l, bpc: d) == UInt32(d) * 3 { return (l, UInt32(d) * 3) }
        while d >= 6 {
            var i = 0
            while i < caps.rateCount {
                let l = DisplayPortLink(rate: caps.rates[i], lanes: caps.maxLanes)
                if Self.depth(t, l, bpc: d) == UInt32(d) * 3 { return (l, UInt32(d) * 3) }
                i += 1
            }
            d -= 2
        }
        return nil
    }

    func config(_ l: DisplayPortLink) -> UInt32 {
        0x4007 | UInt32(l.lanes - 1) << 4 | (caps.enhancedFraming ? 0x40 : 0) | (bpp / 6 - 3) << 8 | (caps.alternateScrambler ? 0x400 : 0)
    }

    mutating func stopLink() {
        if linkClocks {
            tx.link.modify32(0, clear: 1)
            _ = resources.setClocks("ctrl_link_iface ctrl_link", on: false)
            linkClocks = false
        }
        tx.phy.stop()
        link = nil
    }

    /// Trains a link able to carry `t`, falling back as needed.
    public mutating func train(_ t: VideoTiming, bpc: UInt8 = 8) -> DriverStatus {
        guard state == .open, caps.rateCount > 0 else { return .notReady }
        trace.at("link-choose")
        guard supports(t), let (first, d) = choose(t, bpc: bpc) else { return trace.fail(.unsupported, t.pixelKHz) }
        var l = first
        bpp = d
        var tries = 0
        while tries < 8 {
            tries += 1
            if tx.phy.start(l, spread: caps.downspread) != .success { trace = tx.phy.trace; stopLink(); return trace.status }
            trace.at("link-clocks")
            _ = resources.setClockRate("ctrl_link", hertz: UInt64(l.rate) * 1_000_000)
            guard trace.check(resources.setClocks("ctrl_link ctrl_link_iface", on: true)) else { stopLink(); return trace.status }
            linkClocks = true
            let m = tx.link.read32(0) & ~UInt32(3)
            tx.link.write32(m, 0); tx.link.write32(m | 2, 0); tx.link.write32(m, 0); tx.link.write32(m | 0x0200_0001, 0)
            tx.link.write32(config(l), 8)
            trace.at("link-train")
            let r = trainer.train(l, caps, aux: &aux, source: &tx, clock: &clock)
            if r == .trained { link = l; state = .trained; return .success }
            stopLink()
            let raw = UInt32(truncatingIfNeeded: trainer.status.raw)
            if r == .error { return trace.fail(trainer.error, tx.raw != 0 ? tx.raw : aux.lastError) }
            trace.at(r == .recoveryFailed ? "link-recovery" : "link-equalize")
            var next = DisplayPortTrainer.fallback(l, caps, after: r, status: trainer.status)
            var found: UInt32?
            var hops = 0
            while let x = next, hops < 12 {
                found = Self.depth(t, x, bpc: UInt8(d / 3))
                if found != nil { break }
                // Too little bandwidth: give up lanes to regain rate.
                next = x.lanes > 1 ? DisplayPortLink(rate: caps.limit.rate, lanes: x.lanes / 2) : nil
                hops += 1
            }
            guard let x = next, x.lanes > 1, let f = found else { return trace.fail(.fault, raw) }
            l = x; bpp = f
            clock.delay(microseconds: 20_000)
        }
        return trace.fail(.fault, UInt32(truncatingIfNeeded: trainer.status.raw))
    }

    /// Starts sending video. The display engine's timing must be programmed.
    public mutating func startStream(_ t: VideoTiming) -> DriverStatus {
        guard state == .trained, let l = link else { return .notReady }
        trace.at("stream-tu")
        guard supports(t), let u = DisplayPortTU(t, l, bpp: bpp) else { return trace.fail(.unsupported, t.pixelKHz) }
        tu = u
        trace.at("stream-clock")
        // Two pixels per clock on the bus from the display engine.
        let hz = UInt64(t.pixelKHz) * 500
        guard resources.setClockRate("stream_pixel", hertz: hz) != nil else { return trace.fail(.unsupported, UInt32(hz)) }
        guard trace.check(resources.setClock("stream_pixel", on: true)) else { return trace.status }
        tx.link.write32(0xe4, 0x38)
        tx.link.modify32(0, set: revision >= 0x1002_0000 ? 0x0180_0000 : 0x0080_0000)
        tx.link.write32(config(l), 8)
        tx.link.write32(1 | (bpp / 6 - 3) << 5, 0x2c)
        tx.link.write32(t.vTotal << 16 | t.hTotal, 0x1c)
        tx.link.write32((UInt32(t.vSync) + UInt32(t.vBack)) << 16 | (UInt32(t.hSync) + UInt32(t.hBack)), 0x20)
        tx.link.write32(UInt32(t.vSync) << 16 | UInt32(t.hSync) | (t.vPositive ? 0 : 0x8000_0000) | (t.hPositive ? 0 : 0x8000), 0x24)
        tx.link.write32(UInt32(t.height) << 16 | UInt32(t.width), 0x28)
        stream.modify32(0x14, set: 0x10)
        stream.write32(0, 0x88)
        let (m, n) = DisplayPortTU.clockRatio(t, l)
        tx.link.write32(m, 0x10); tx.link.write32(n, 0x18)
        stream.write32(0, 0x7c)
        tx.link.write32(u.boundary, 0x30); tx.link.write32(u.size - 1, 0x4c); tx.link.write32(u.moderation, 0x34)
        trace.at("stream-ready")
        ahb.write32(2 | 4, 0x24)
        tx.link.write32(0x80, 4)
        var a = ahb, r = tx.link, seen: UInt32 = 0, ready: UInt32 = 0
        let ok = clock.wait(microseconds: 500_000) {
            seen = a.read32(0x24) & 1; ready = r.read32(0x40)
            return seen != 0 || ready & 1 != 0
        }
        ahb = a; tx.link = r
        ahb.write32(2, 0x24)
        guard ok else {
            tx.link.write32(0, 4)
            _ = resources.setClock("stream_pixel", on: false)
            return trace.fail(.timedOut, ready)
        }
        tx.phy.videoStarted()
        state = .streaming
        trace.at("streaming")
        return .success
    }

    /// Replaces video with idle patterns. Call before stopping the display engine.
    public mutating func idleStream() {
        guard state == .streaming, tx.link.read32(4) & 0x80 != 0 else { return }
        ahb.write32(0x10 | 0x20, 0x24)
        tx.link.write32(0x100, 4)
        var a = ahb
        _ = clock.wait(microseconds: 30_000) { a.read32(0x24) & 8 != 0 }
        ahb = a
        ahb.write32(0x10, 0x24)
    }

    /// Stops the stream and link, leaving AUX usable.
    public mutating func stop() {
        guard state == .trained || state == .streaming else { return }
        if state == .streaming {
            idleStream()
            _ = resources.setClock("stream_pixel", on: false)
        }
        if caps.revision >= 0x11 { _ = aux.dpcdModify(0x600, clear: 7, set: 2) }
        stopLink()
        state = .open
    }

    public mutating func close() {
        stop()
        if state == .open {
            pulse(0x14, 5)
            tx.phy.powerDown()
            aux.close()
            pulse(0x10, 1)
            ahb.write32(0, 0x20); ahb.write32(0, 0x24)
            _ = resources.setClocks("core_aux core_iface", on: false)
            _ = resources.setPowerDomain("", on: false)
        }
        aux.isOpen = false
        link = nil
        state = .off
    }

    /// Whether the sink still reports a trained link.
    public mutating func linkHealthy() -> Bool {
        guard let l = link else { return false }
        var d = DisplayPortBytes()
        return aux.dpcdRead(0x202, 6, &d) == .success && DisplayPortLinkStatus(raw: d.low).equalized(l.lanes)
    }
}
