// Peripheral interrupts delivered through the SPMI arbiter. Each peripheral
// has eight sources; the arbiter gathers them onto one line per bus.

/// One interrupt source of an SPMI peripheral. As a line number it reads
/// 0xSSPPII: slave, peripheral, source.
public struct SPMIInterrupt: Equatable {
    public let slave: UInt8
    public let peripheral: UInt8
    public let source: UInt8

    public init?(slave: UInt32, peripheral: UInt32, source: UInt32) {
        guard slave < 32, peripheral < 256, source < 8 else { return nil }
        self.slave = UInt8(slave); self.peripheral = UInt8(peripheral); self.source = UInt8(source)
    }

    public init?(line: UInt32) {
        self.init(slave: line >> 16, peripheral: (line >> 8) & 0xff, source: line & 0xff)
    }

    /// Decodes a four-cell `<slave peripheral source trigger>` resource.
    public init?(_ r: GraphResource) {
        guard r.kind == .interrupt, r.supplierHandle != 0 else { return nil }
        self.init(slave: r.interruptCell(0), peripheral: r.interruptCell(1), source: r.interruptCell(2))
    }

    public var line: UInt32 { UInt32(slave) << 16 | UInt32(peripheral) << 8 | UInt32(source) }
    var base: UInt16 { UInt16(peripheral) << 8 }
    var bit: UInt8 { 1 << source }
}

/// A bus whose peripheral interrupts can be routed.
public protocol SPMIHost: SPMIController, CascadedIRQChip {}

/// Lets drivers that want an `SPMIHost` run over a bus without interrupts.
public struct SPMIPolledHost<S: SPMIController>: SPMIHost {
    public var bus: S
    public init(_ bus: S) { self.bus = bus }
    public mutating func read(slave: UInt8, register: UInt16, into buffer: UnsafeMutableRawBufferPointer) -> DriverStatus {
        bus.read(slave: slave, register: register, into: buffer)
    }
    public mutating func write(slave: UInt8, register: UInt16, from buffer: UnsafeRawBufferPointer) -> DriverStatus {
        bus.write(slave: slave, register: register, from: buffer)
    }
    public func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus { .unsupported }
    public func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus { .unsupported }
    public func nextPending() -> UInt32? { nil }
}

struct SPMIArmedPeripheral {
    var id: UInt16
    var channel: UInt16
    var enabled: UInt8 = 0
}

extension SPMIBus: SPMIHost {
    func summaryOffset(_ channel: Int) -> UInt64 {
        layout.summaryStride * UInt64(ee) + UInt64((channel >> 5) - (firstChannel >> 5)) * 4
    }

    /// Interrupts dropped because nobody had enabled them.
    public var strayInterrupts: UInt32 { state?.pointee.stray ?? 0 }

    private func routable(_ irq: SPMIInterrupt) -> (SPMIChannel?, DriverStatus) {
        guard let state else { return (nil, .notReady) }
        guard let e = channel(slave: irq.slave, peripheral: irq.peripheral) else {
            return (nil, record(.unsupported, irq.slave, irq.base))
        }
        guard !state.pointee.readOnly, e.owner == ee, e.interruptOwner == ee else {
            return (nil, record(.denied, irq.slave, irq.base, raw: UInt32(e.interruptOwner)))
        }
        return (e, .success)
    }

    private func slot(_ e: SPMIChannel) -> Int? {
        guard let state else { return nil }
        if let i = state.pointee.armed.firstIndex({ $0.id == e.id }) { return i }
        let fresh = SPMIArmedPeripheral(id: e.id, channel: e.channel)
        if state.pointee.armed.append(fresh) { return state.pointee.armed.count - 1 }
        // Reuse a slot that was configured but never enabled.
        guard let i = state.pointee.armed.firstIndex({ $0.enabled == 0 }) else { return nil }
        state.pointee.armed[i] = fresh
        return i
    }

    /// Sets the trigger. A source seen for the first time starts masked.
    public mutating func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus {
        guard let irq = SPMIInterrupt(line: line) else { return .invalidArgument }
        let (found, status) = routable(irq)
        guard let e = found, let state else { return status }
        let bit = UInt64(irq.bit)
        // Bytes: edge select, rising or high, falling or low.
        var mode: UInt64
        switch trigger {
        case .unspecified: mode = 0
        case .edgeRising: mode = bit | bit << 8
        case .edgeFalling: mode = bit | bit << 16
        case .edgeBoth: mode = bit | bit << 8 | bit << 16
        case .levelHigh: mode = bit << 8
        case .levelLow: mode = bit << 16
        }
        let fresh = state.pointee.armed.firstIndex { $0.id == e.id }.map { state.pointee.armed[$0].enabled & irq.bit == 0 } ?? true
        guard slot(e) != nil else { return .exhausted }
        if fresh {
            var s = spmiWrite(irq.slave, irq.base + 0x16, bit)
            if s == .success { s = spmiWrite(irq.slave, irq.base + 0x14, bit) }
            guard s == .success else { return s }
        }
        if trigger == .unspecified { return .success }
        guard let old = spmiRead(irq.slave, irq.base + 0x11, count: 3) else { return .fault }
        mode |= old & ~(bit | bit << 8 | bit << 16)
        return spmiWrite(irq.slave, irq.base + 0x11, mode, count: 3)
    }

    public mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        guard let irq = SPMIInterrupt(line: line) else { return .invalidArgument }
        let (found, status) = routable(irq)
        guard let e = found, let state else { return status }
        let bit = UInt64(irq.bit)
        let at = layout.writer(Int(e.channel))
        if masked {
            let s = spmiWrite(irq.slave, irq.base + 0x16, bit)
            guard s == .success else { return s }
            if let i = state.pointee.armed.firstIndex({ $0.id == e.id }) {
                state.pointee.armed[i].enabled &= ~irq.bit
                if state.pointee.armed[i].enabled == 0 {
                    w.channels.write32(0, at + 0x100)
                    state.pointee.armed.swapRemove(i)
                }
            }
            return .success
        }
        guard let i = slot(e) else { return .exhausted }
        guard let on = spmiByte(irq.slave, irq.base + 0x15) else { return .fault }
        w.channels.write32(1, at + 0x100)
        if on & irq.bit == 0 {
            // Dropping the stale latch first avoids a false interrupt.
            w.channels.write32(UInt32(irq.bit), at + 0x108)
            let s = spmiWrite(irq.slave, irq.base + 0x14, bit | bit << 8, count: 2)
            guard s == .success else { return s }
        }
        state.pointee.armed[i].enabled |= irq.bit
        return .success
    }

    /// Live level of a source, whether or not it is enabled.
    public mutating func level(line: UInt32) -> Bool? {
        guard let irq = SPMIInterrupt(line: line), let v = spmiByte(irq.slave, irq.base + 0x10) else { return nil }
        return v & irq.bit != 0
    }

    public mutating func nextPending() -> UInt32? {
        guard let state, !state.pointee.readOnly else { return nil }
        let n = state.pointee.armed.count
        guard n > 0 else { return nil }
        if w.interrupts != nil, let line = scan(state, n, summarized: true) { return line }
        // Some arbiters raise the bus line with an empty summary.
        return scan(state, n, summarized: false)
    }

    private mutating func scan(_ state: UnsafeMutablePointer<SPMIBusState>, _ n: Int, summarized: Bool) -> UInt32? {
        var k = 0
        while k < n {
            let i = (state.pointee.cursor + k) % n
            k += 1
            let a = state.pointee.armed[i]
            guard a.enabled != 0 else { continue }
            let c = Int(a.channel)
            if summarized, var summary = w.interrupts {
                let bits = summary.read32(summaryOffset(c))
                w.interrupts = summary
                if bits & (1 << UInt32(c & 31)) == 0 { continue }
            }
            let at = layout.writer(c)
            let pending = w.channels.read32(at + 0x104)
            guard pending != 0 else { continue }
            let stray = pending & ~UInt32(a.enabled)
            if stray != 0 {
                w.channels.write32(stray, at + 0x108)
                state.pointee.stray &+= 1
            }
            let live = UInt8(truncatingIfNeeded: pending) & a.enabled
            guard live != 0 else { continue }
            let source = UInt32(live.trailingZeroBitCount), bit = UInt32(1) << source
            w.channels.write32(bit, at + 0x108)
            state.pointee.cursor = (i + 1) % n
            let slave = UInt8(a.id >> 8)
            if spmiWrite(slave, (a.id & 0xff) << 8 | 0x14, UInt64(bit)) != .success {
                // An unacknowledged source would hold the bus line up.
                w.channels.write32(0, at + 0x100)
                state.pointee.armed[i].enabled = 0
                continue
            }
            return UInt32(a.id) << 8 | source
        }
        return nil
    }

    /// Stops delivery from every channel this environment receives, such as
    /// ones firmware left enabled. Returns how many were on.
    @discardableResult
    public mutating func quiesceInterrupts() -> Int {
        guard let state, !state.pointee.readOnly else { return 0 }
        var stopped = 0, i = 0
        while i < channels.count {
            let e = channels[i]
            i += 1
            guard e.owner == ee, e.interruptOwner == ee else { continue }
            let at = layout.writer(Int(e.channel))
            if w.channels.read32(at + 0x100) & 1 != 0 {
                w.channels.write32(0, at + 0x100)
                w.channels.write32(0xff, at + 0x108)
                stopped += 1
            }
        }
        state.pointee.armed.removeAll()
        return stopped
    }
}
