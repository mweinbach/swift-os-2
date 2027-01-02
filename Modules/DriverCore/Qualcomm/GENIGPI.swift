/// GENI I2C driven through a GPI DMA instance, for engines whose FIFO is
/// disabled. Call `start()` before the first transfer.
public struct GENIGPII2C<R: RegisterAccess, D: DeviceDMA, C: DriverClock>: I2CController {
    var regs: R
    public var gpi: GPIEngine<R, D, C>
    var payload: D
    let shared: Bool
    let memory: DMABuffer, out: DMABuffer, into: DMABuffer
    let timing: GENI.I2CTiming
    let slot: UInt8
    let hertz: UInt32
    var stuck = false
    public private(set) var fault = GENII2CFault.none
    /// Engine status bits at the last failure.
    public private(set) var lastStatus: UInt32 = 0

    /// The longest message in either direction.
    public var capacity: Int { out.cpu.count }

    /// `engine` is the second cell of the serial engine's `dmas`. Rings come
    /// from `dma`, which belongs to the GPI controller. Messages travel
    /// through the serial wrapper's own stream, so `payload` should come
    /// from there when the two are translated separately.
    public init?(regs: R, gpi: R, dma: D, payload: D? = nil, clock: C, instance: Int, engine: UInt8,
                 clocks: GENIClockTable = GENIClockTable(fixed: 19_200_000), hertz: UInt32 = 400_000, capacity: Int = 2048) {
        var r = regs
        guard r.apertureByteCount >= 0x1000, GENI.loaded(&r) == GENIProtocol.i2c.rawValue, capacity > 0, capacity <= 65536,
              let c = GENI.i2cSource(clocks), let t = GENI.I2CTiming(c.sourceHertz, hertz),
              var g = GPIEngine(regs: gpi, dma: dma, clock: clock, instance: instance, engine: engine, proto: .i2c) else { return nil }
        let half = Bytes.alignUp(capacity, 64)
        var p = payload ?? g.dma
        guard let m = p.allocate(bytes: half * 2, alignment: 4096) else { _ = g.destroy(); return nil }
        guard let o = m.slice(0, half), let i = m.slice(half, half) else { p.free(m); _ = g.destroy(); return nil }
        GENI.prepareGPI(&r)
        t.apply(&r, slot: c.slot)
        r.barrier()
        self.regs = r; self.gpi = g; self.payload = p; shared = payload == nil
        memory = m; out = o; into = i; timing = t; slot = c.slot; self.hertz = hertz
    }

    public mutating func start(reclaim: Bool = false) -> DriverStatus {
        stuck = false
        return gpi.start(reclaim: reclaim)
    }

    public mutating func stop() -> DriverStatus { gpi.release() }

    /// Frees all memory. The value must not be used afterwards.
    public mutating func destroy() -> DriverStatus {
        let s = gpi.destroy()
        guard s == .success else { return s }
        if shared { gpi.dma.free(memory) } else { payload.free(memory) }
        return s
    }

    mutating func recover() {
        stuck = gpi.recover() != .success
        GENI.clearStatus(&regs)
        timing.apply(&regs, slot: slot)
    }

    mutating func message(_ address: UInt32, _ n: Int, reading: Bool, hold: Bool, configure: Bool) -> DriverStatus {
        if configure { _ = gpi.push(.configure(timing.low | timing.high << 8 | timing.cycle << 16 | 3 << 24, timing.divider)) }
        let target = address << 8 | (hold ? 1 << 26 : 0)
        var want: Int?
        if reading {
            want = gpi.push(.data(into.device, n), receive: true)
            _ = gpi.push(.go(2 | target, receive: n, flags: GPIElement.blockEvent | GPIElement.link))
            payload.syncForDevice(into)
            gpi.kick(receive: true)
        } else {
            _ = gpi.push(.go(1 | target, receive: 0, flags: GPIElement.chain))
            want = gpi.push(.data(out.device, n))
        }
        gpi.kick()

        var g = gpi, c = gpi.clock
        var st: UInt32 = 0, failed = false, done: GPIEvent?
        let ok = c.wait(microseconds: GENI.i2cTimeout(n, hertz)) {
            while let e = g.poll() {
                switch e.kind {
                case .notice:
                    if e.status & GENI.i2cErrors != 0 { st |= e.status; failed = true }
                case .completion, .immediate:
                    // Completion status carries the bus errors four bits lower.
                    st |= (e.status & 0x340) << 4
                    if e.failed || st != 0 { failed = true }
                    if e.receive == reading && e.index == want { done = e }
                case .other: break
                }
                if failed || done != nil { return true }
            }
            return g.faulted
        }
        g.clock = c; gpi = g
        if ok && !failed, let e = done {
            if !reading { return .success }
            guard e.length >= n else { fault = .short; lastStatus = UInt32(e.length); return .fault }
            if e.kind == .immediate {
                var k = 0
                while k < n { into.cpu[k] = UInt8(truncatingIfNeeded: e.inline >> UInt64(k * 8)); k += 1 }
            } else { payload.syncForCPU(into) }
            return .success
        }
        st |= regs.read32(0x610) & GENI.i2cErrors
        lastStatus = st
        if st != 0 { fault = GENI.i2cFault(st, moved: regs.read32(0x910), reading: reading) }
        else { fault = ok ? .command : .timeout }
        recover()
        if fault == .timeout { return .timedOut }
        return fault == .arbitrationLost ? .busy : .fault
    }

    public mutating func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard address < 128 else { return .invalidArgument }
        fault = .none
        // There is no address-only command through DMA.
        guard write.count > 0 || read.count > 0 else { return .unsupported }
        guard write.count <= capacity, read.count <= capacity else { return .exhausted }
        if stuck { recover() }
        guard !stuck, gpi.running else { return .notReady }
        let a = UInt32(address)
        if write.count > 0 {
            Bytes.copy(write, into: out.cpu)
            payload.syncForDevice(out)
            let s = message(a, write.count, reading: false, hold: read.count > 0, configure: true)
            if s != .success || read.count == 0 { return s }
        }
        let s = message(a, read.count, reading: true, hold: false, configure: write.count == 0)
        if s == .success { Bytes.copy(Bytes.frozen(into.cpu, read.count), into: read) }
        return s
    }
}
