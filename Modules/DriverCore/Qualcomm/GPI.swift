/// One 16-byte transfer ring element.
public struct GPIElement: Equatable {
    public var w0: UInt32, w1: UInt32, w2: UInt32, w3: UInt32
    public static var chain: UInt32 { 1 }
    public static var blockEvent: UInt32 { 0x100 }
    public static var endEvent: UInt32 { 0x200 }
    public static var link: UInt32 { 0x800 }

    public init(_ w0: UInt32, _ w1: UInt32, _ w2: UInt32, type: UInt8, flags: UInt32) {
        self.w0 = w0; self.w1 = w1; self.w2 = w2; w3 = UInt32(type) << 16 | flags & 0xffff
    }
    public static func data(_ address: UInt64, _ n: Int, flags: UInt32 = 0x200) -> GPIElement {
        GPIElement(UInt32(truncatingIfNeeded: address), UInt32(truncatingIfNeeded: address >> 32), UInt32(truncatingIfNeeded: n) & 0xff_ffff,
                   type: 0x10, flags: flags)
    }
    public static func go(_ command: UInt32, receive n: Int, flags: UInt32) -> GPIElement {
        GPIElement(command, 0, UInt32(truncatingIfNeeded: n) & 0xff_ffff, type: 0x20, flags: flags)
    }
    public static func configure(_ w0: UInt32, _ w2: UInt32) -> GPIElement { GPIElement(w0, 0, w2, type: 0x22, flags: 1) }
}

public struct GPIEvent: Equatable {
    public enum Kind: UInt8 { case completion, immediate, notice, other }
    public var kind: Kind
    public var receive: Bool
    /// 2 ends a transfer, 4 ends a block, 16 is an error.
    public var code: UInt8
    public var length: Int
    /// Index of the element this event completes.
    public var index: Int
    public var status: UInt32
    /// Bytes carried inline by an immediate event.
    public var inline: UInt64
    public var failed: Bool { code == 16 }
}

public enum GPIStep: UInt8 { case idle, interrupts, eventRing, allocate, start, running, recover, release }

/// One instance of a Qualcomm GPI DMA engine: a transmit and a receive
/// channel bound to one serial engine, with a shared event ring. Polled.
public struct GPIEngine<R: RegisterAccess, D: DeviceDMA, C: DriverClock> {
    public static var memoryBytes: Int { 4096 }
    var regs: R
    public var dma: D
    public var clock: C
    let base: UInt64
    let binding: UInt32
    let memory: DMABuffer, events: DMABuffer, tx: DMABuffer, rx: DMABuffer
    var txRing: RingCursor, rxRing: RingCursor
    var next = 0
    public let instance: Int
    public private(set) var step = GPIStep.idle
    public private(set) var running = false
    /// Raw error log, or the channel state that ended a failed command.
    public private(set) var lastError: UInt32 = 0
    public private(set) var faulted = false
    public private(set) var strays: UInt32 = 0
    var owned: UInt8 = 0

    /// The first instance allowed by a `dma-channel-mask`.
    public static func firstInstance(mask: UInt32, skipping used: UInt32 = 0) -> Int? {
        let free = mask & ~used
        return free == 0 ? nil : free.trailingZeroBitCount
    }

    /// `engine` and `proto` come from the serial engine's `dmas` cells.
    /// `legacy` selects the older layout of sdm845-class controllers.
    /// Nothing is touched until `start()`.
    public init?(regs: R, dma: D, clock: C, instance: Int, engine: UInt8, proto: GENIProtocol, legacy: Bool = false) {
        let b = UInt64(legacy ? 0x20000 : 0x10000) + UInt64(max(instance, 0)) * 0x4000
        guard instance >= 0, instance < 32, engine < 8, regs.apertureByteCount >= b + 0x4000,
              let t = RingCursor(capacity: 64) else { return nil }
        var d = dma
        guard let m = d.allocate(bytes: 4096, alignment: 4096) else { return nil }
        // Each ring must be aligned to its own length.
        guard m.device & 0x7ff == 0, let e = m.slice(0, 2048), let o = m.slice(2048, 1024), let i = m.slice(3072, 1024) else {
            d.free(m); return nil
        }
        self.regs = regs; self.dma = d; self.clock = clock; self.instance = instance
        base = b; binding = UInt32(proto.rawValue) << 4 | UInt32(engine)
        memory = m; events = e; tx = o; rx = i; txRing = t; rxRing = t
    }

    mutating func rd(_ o: UInt64) -> UInt32 { regs.read32(base + o) }
    mutating func wr(_ v: UInt32, _ o: UInt64) { regs.write32(v, base + o) }
    mutating func state(_ ctx: UInt64) -> UInt32 { (rd(ctx) >> 20) & 0xf }

    /// Collects engine errors. True when one is pending.
    mutating func checkErrors() -> Bool {
        let g = rd(0x3100), e = rd(0x3118)
        if g != 0 {
            wr(g, 0x3110)
            if g & 1 != 0 { lastError = rd(0x3200); wr(0, 0x3200); faulted = true }
        }
        // General events are only recorded; a stalled transfer times out.
        if e != 0 { wr(e, 0x3128); if !faulted { lastError = e } }
        return faulted
    }

    /// Channel 2 stands for the event ring.
    mutating func command(_ op: UInt32, _ ch: Int, expect: UInt32?) -> DriverStatus {
        let ev = ch == 2
        let ctx: UInt64 = ev ? 0x1000 : UInt64(ch) * 0x80
        let src: UInt64 = ev ? 0x3094 : 0x3090, clr: UInt64 = ev ? 0x30a4 : 0x30a0
        let bit: UInt32 = ev ? 1 : 1 << UInt32(ch)
        let before = state(ctx)
        wr(bit, clr)
        wr(op << 24 | (ev ? 0 : UInt32(ch)), ev ? 0x3010 : 0x3008)
        var me = self, c = clock, now = before, done = false
        _ = c.wait(microseconds: 250_000) {
            let irq = me.rd(src) & bit
            if irq != 0 { me.wr(irq, clr) }
            now = me.state(ctx)
            done = irq != 0 && now != 4
            return done || me.checkErrors()
        }
        self = me; clock = c
        // A transition whose completion was never signalled still counts.
        guard done || (now != before && now == (expect ?? 0)) else {
            if faulted { return .fault }
            lastError = now
            return .timedOut
        }
        if let expect, now != expect { if !faulted { lastError = now }; return .fault }
        return .success
    }

    mutating func program(_ ctx: UInt64, _ bell: UInt64, _ ring: DMABuffer, _ cfg: UInt32) {
        wr(cfg, ctx); wr(UInt32(ring.length), ctx + 4)
        regs.write64(ring.device, base + ctx + 8)
        wr(UInt32(truncatingIfNeeded: ring.device >> 32), bell + 4)
    }

    mutating func program(_ ch: Int) {
        let ctx = UInt64(ch) * 0x80
        program(ctx, 0x2000 + UInt64(ch) * 8, ch == 0 ? tx : rx, 16 << 24 | (ch == 0 ? 8 : 0) | 2)
        wr(UInt32(1 - ch) << 16 | binding, ctx + 0x60)
        wr(0, ctx + 0x64); wr(0, ctx + 0x68); wr(0, ctx + 0x6c); wr(1, ctx + 0x5c)
        if ch == 0 { txRing = RingCursor(capacity: 64) ?? txRing }
        else { rxRing = RingCursor(capacity: 64) ?? rxRing }
    }

    mutating func ringEvents() {
        wr(UInt32(truncatingIfNeeded: events.device) &+ UInt32((next + 127) % 128 * 16), 0x2100)
    }

    mutating func launch() -> DriverStatus {
        step = .start
        regs.barrier()
        var s = command(1, 0, expect: 2)
        if s == .success { s = command(1, 1, expect: 2) }
        if s == .success { step = .running; running = true }
        return s
    }

    /// With `reclaim`, channels that earlier firmware left allocated on
    /// this instance are torn down first.
    public mutating func start(reclaim: Bool = false) -> DriverStatus {
        guard !running else { return .success }
        guard owned == 0 else { return .busy }
        step = .interrupts
        faulted = false; lastError = 0
        let left: UInt8 = (state(0) != 0 ? 1 : 0) | (state(0x80) != 0 ? 2 : 0) | (state(0x1000) != 0 ? 4 : 0)
        // An instance left in use by earlier firmware cannot be shared.
        guard left == 0 || reclaim else { lastError = rd(0x1000); return .busy }
        wr(0x4f, 0x3088); wr(1, 0x30b8); wr(3, 0x3098); wr(1, 0x309c); wr(0xf, 0x3108); wr(0xf, 0x3120)
        wr(0, 0x3188); wr(0, 0x318c); wr(0, 0x3400); wr(0, 0x3404); wr(1, 0x3180); wr(0, 0x3200)
        if left != 0 {
            owned = left
            let s = release()
            guard s == .success else { owned = 0; return s }
            return start()
        }
        Bytes.zero(memory.cpu); dma.syncForDevice(memory)
        step = .eventRing
        var s = command(0, 2, expect: 1)
        if s == .success {
            owned = 4
            program(0x1000, 0x2100, events, 0x1001_0002)
            wr(0, 0x1020); wr(0, 0x1028); wr(0, 0x102c); wr(0, 0x1030); wr(0, 0x1034)
            next = 0
            regs.barrier()
            ringEvents()
            step = .allocate
            var ch = 0
            while s == .success && ch < 2 {
                s = command(0, ch, expect: 1)
                if s == .success { owned |= 1 << UInt8(ch); program(ch) }
                ch += 1
            }
            if s == .success { s = launch() }
        }
        if s != .success {
            let at = step, err = lastError
            _ = release()
            step = at; lastError = err
        }
        return s
    }

    mutating func halt() {
        running = false
        var ch = 0
        while ch < 2 {
            if owned & (1 << UInt8(ch)) != 0 && state(UInt64(ch) * 0x80) == 2 { _ = command(2, ch, expect: 3) }
            ch += 1
        }
    }

    /// Drops everything queued and restarts both channels.
    public mutating func recover() -> DriverStatus {
        guard owned == 7 else { return .notReady }
        step = .recover
        faulted = false
        halt()
        var s = DriverStatus.success, ch = 0
        while s == .success && ch < 2 {
            s = command(9, ch, expect: 1)
            if s == .success { program(ch) }
            ch += 1
        }
        guard s == .success else { return s }
        guard let end = produced() else { return .fault }
        next = end
        ringEvents(); wr(1, 0x30c0)
        _ = checkErrors(); faulted = false
        return launch()
    }

    /// Returns the instance to the engine. The ring memory stays allocated.
    public mutating func release() -> DriverStatus {
        step = .release
        faulted = false
        halt()
        var s = DriverStatus.success, ch = 0
        while ch < 2 {
            if owned & (1 << UInt8(ch)) != 0 {
                var k = command(9, ch, expect: 1)
                if k == .success { k = command(10, ch, expect: nil) }
                if k == .success { owned &= ~(1 << UInt8(ch)) } else { s = k }
            }
            ch += 1
        }
        if s == .success && owned == 4 {
            s = command(10, 2, expect: nil)
            if s == .success { owned = 0 }
        }
        guard s == .success else { return s }
        wr(0, 0x3088); wr(0, 0x30b8); wr(0, 0x3098); wr(0, 0x309c); wr(0, 0x3108); wr(0, 0x3120); wr(0, 0x3180)
        step = .idle
        return s
    }

    /// Frees ring memory once the engine has let go of it. The value must
    /// not be used afterwards.
    public mutating func destroy() -> DriverStatus {
        let s = owned == 0 ? .success : release()
        if s == .success { dma.free(memory) }
        return s
    }

    public func free(receive: Bool) -> Int { receive ? rxRing.free : txRing.free }

    /// Queues an element and returns its index. `kick` starts it.
    public mutating func push(_ e: GPIElement, receive: Bool = false) -> Int? {
        guard running, let i = receive ? rxRing.produce() : txRing.produce() else { return nil }
        let b = receive ? rx.cpu : tx.cpu
        Bytes.setShared32(e.w0, b, i * 16); Bytes.setShared32(e.w1, b, i * 16 + 4)
        Bytes.setShared32(e.w2, b, i * 16 + 8); Bytes.setShared32(e.w3, b, i * 16 + 12)
        return i
    }

    public mutating func kick(receive: Bool = false) {
        let ring = receive ? rx : tx
        dma.syncForDevice(ring)
        regs.barrier()
        wr(UInt32(truncatingIfNeeded: ring.device) &+ UInt32((receive ? rxRing.head : txRing.head) * 16), receive ? 0x2008 : 0x2000)
    }

    func slot(_ low: UInt32, _ ring: DMABuffer) -> Int? {
        let o = low &- UInt32(truncatingIfNeeded: ring.device)
        return UInt64(o) < ring.length && o & 15 == 0 ? Int(o / 16) : nil
    }

    mutating func produced() -> Int? {
        let p = rd(0x1010)
        guard let i = slot(p, events) else { lastError = p; faulted = true; return nil }
        return i
    }

    /// The next event, or nil. Check `faulted` afterwards.
    public mutating func poll() -> GPIEvent? {
        guard running, !checkErrors(), let end = produced(), end != next else { return nil }
        dma.syncForCPU(events)
        let b = events.cpu, o = next * 16
        let w0 = Bytes.shared32(b, o), w1 = Bytes.shared32(b, o + 4), w2 = Bytes.shared32(b, o + 8), w3 = Bytes.shared32(b, o + 12)
        next = (next + 1) % 128
        ringEvents(); wr(1, 0x30c0)
        let ch = w3 >> 24, type = (w3 >> 16) & 0xff
        var e = GPIEvent(kind: .other, receive: ch == 1, code: UInt8(w2 >> 24), length: Int(w2 & 0xff_ffff), index: -1,
                         status: w3 & 0xffff, inline: 0)
        switch type {
        case 0x31: e.kind = .notice; e.status = w0; e.code = 0; return e
        case 0x22: e.kind = .completion; e.index = slot(w0, ch == 1 ? rx : tx) ?? -1
        case 0x30:
            e.kind = .immediate; e.index = Int((w2 >> 8) & 0xffff); e.length = Int(w2 & 0xf)
            e.inline = UInt64(w0) | UInt64(w1) << 32
            if e.length > 8 { e.index = -1 }
        default: return e
        }
        var ring = ch == 1 ? rxRing : txRing
        guard ch < 2, e.index >= 0, e.index < 64 else { lastError = w3; faulted = true; return nil }
        let moved = (e.index - ring.tail + 64) % 64 + 1
        // A second report for an element already retired is dropped.
        guard ring.consume(moved) != nil else {
            strays &+= 1; e.index = -1
            if !e.failed { e.kind = .other }
            return e
        }
        if ch == 1 { rxRing = ring } else { txRing = ring }
        return e
    }
}
