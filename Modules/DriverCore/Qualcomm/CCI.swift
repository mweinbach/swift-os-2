public enum CCIStep: UInt8 { case off, power, clock, reset, ready, write, read, recover }

/// One of the two I2C masters in a Qualcomm camera control interface
/// ("qcom,msm8996-cci"). Transfers are polled and limited to 11 written and
/// 12 read bytes. A write followed by a read ends the write with a stop
/// condition, which register-addressed sensors accept.
public struct CCIMaster<R: RegisterAccess, Res: DeviceResources, C: DriverClock>: I2CController {
    public static var maxWrite: Int { 11 }
    public static var maxRead: Int { 12 }

    var regs: R
    public var resources: Res
    var clock: C
    let master: UInt32
    let hertz: UInt32
    var timing = 0
    var powered = false
    public private(set) var ready = false
    public private(set) var step = CCIStep.off
    public private(set) var status = DriverStatus.success
    /// Interrupt status or unexpected count behind the last failure.
    public private(set) var lastError: UInt32 = 0
    public private(set) var nacked = false
    public private(set) var version: UInt32 = 0

    /// `master` is the `reg` of the i2c-bus child; `hertz` its clock-frequency.
    public init?(regs: R, resources: Res, clock: C, master: Int = 0, hertz: UInt32 = 400_000) {
        guard regs.apertureByteCount >= 0xc10, master == 0 || master == 1,
              hertz == 100_000 || hertz == 400_000 || hertz == 1_000_000 else { return nil }
        self.regs = regs; self.resources = resources; self.clock = clock
        self.master = UInt32(master); self.hertz = hertz
    }

    var base: UInt64 { 0x100 + UInt64(master) * 0x100 }
    var readDone: UInt32 { 1 << (master * 12) }
    var reportDone: UInt32 { 0x10 << (master * 12) }
    var errors: UInt32 { master == 0 ? 0x1800_0ee6 : 0x60ee_6000 }
    var nacks: UInt32 { 0x1800_0000 << (master * 2) }
    static var events: UInt32 { 0x7fff_7ff7 }

    mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus { status = s; lastError = raw; return s }

    public mutating func start() -> DriverStatus {
        guard !ready else { return .success }
        if powered { stop() }
        step = .power
        var s = resources.setPowerDomain("", on: true)
        guard s == .success else { return fail(s) }
        powered = true
        s = resources.selectPins("default")
        if s != .success && s != .unsupported { release(); return fail(s) }
        step = .clock
        let mode = hertz == 100_000 ? 0 : hertz == 400_000 ? 1 : 2
        var rate = resources.setClockRate("cci", hertz: 37_500_000) ?? 37_500_000
        if rate != 37_500_000 && mode < 2 { rate = resources.setClockRate("cci", hertz: 19_200_000) ?? rate }
        switch rate {
        case 37_500_000: timing = mode * 5
        case 19_200_000 where mode < 2: timing = 15 + mode * 5
        default: release(); return fail(.unsupported, UInt32(truncatingIfNeeded: rate))
        }
        s = resources.setClock("ahb", on: true)
        if s != .success { release(); return fail(s) }
        s = resources.setClock("cci", on: true)
        if s != .success { _ = resources.setClock("ahb", on: false); release(); return fail(s) }
        version = regs.read32(0)
        step = .reset
        s = reset(0x0f73_f3f7)
        if s != .success { stop(); return s }
        ready = true; step = .ready; status = .success
        return .success
    }

    mutating func release() {
        _ = resources.selectPins("sleep")
        _ = resources.setPowerDomain("", on: false)
        powered = false
    }

    public mutating func stop() {
        guard powered else { return }
        if step != .power && step != .clock {
            regs.write32(0, 0xc04)
            _ = resources.setClock("cci", on: false)
            _ = resources.setClock("ahb", on: false)
        }
        release()
        ready = false
        if status == .success { step = .off }
    }

    mutating func clear(_ bits: UInt32) { regs.write32(bits, 0xc08); regs.write32(1, 0xc00) }

    /// Waits for any of `bits` and acknowledges what arrived.
    mutating func wait(_ bits: UInt32) -> UInt32 {
        var r = regs, seen: UInt32 = 0
        _ = clock.wait(microseconds: 100_000) { seen = r.read32(0xc0c) & bits; return seen != 0 }
        regs = r
        if seen != 0 { clear(seen) }
        return seen
    }

    mutating func reset(_ mask: UInt32) -> DriverStatus {
        // Status only latches for unmasked events.
        regs.write32(Self.events, 0xc04)
        clear(0xffff_ffff)
        regs.write32(mask, 0x4)
        guard wait(1 << 24) != 0 else { return fail(.timedOut, regs.read32(0xc0c)) }
        regs.write32(Self.events, 0xc04)
        var i = 0
        while i < 5 { regs.write32(CCITiming.timings[timing + i], base + UInt64(i * 4)); i += 1 }
        return .success
    }

    mutating func recover(_ s: DriverStatus, _ raw: UInt32) -> DriverStatus {
        regs.write32(1 << master, 0x34)
        _ = wait(1 << (25 + master))
        let r = reset(master == 0 ? 0x3f1 : 0x3f001)
        if r != .success { ready = false; step = .recover; return fail(.fault, raw) }
        return fail(s, raw)
    }

    func queue(_ q: UInt32) -> UInt64 { 0x300 + UInt64(master) * 0x200 + UInt64(q) * 0x100 }

    mutating func open(_ q: UInt32, _ address: UInt16) -> DriverStatus {
        let left = regs.read32(queue(q) + 4)
        if left != 0 {
            let s = recover(.fault, left)
            if !ready { return s }
        }
        clear(readDone | reportDone | errors)
        regs.write32(1 | UInt32(address) << 4, queue(q) + 0x10)
        return .success
    }

    mutating func run(_ q: UInt32, done: UInt32) -> DriverStatus {
        let n = regs.read32(queue(q) + 4)
        regs.write32(n, queue(q))
        regs.write32(1 << (master * 2 + q), 0x8)
        let seen = wait(done | errors)
        if seen == 0 { return recover(.timedOut, regs.read32(queue(q) + 8)) }
        if seen & errors != 0 { nacked = seen & nacks != 0; return recover(.fault, seen) }
        return .success
    }

    public mutating func transfer(address: UInt16, write: UnsafeRawBufferPointer, read: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard ready else { return .notReady }
        guard address < 0x80, write.count + read.count > 0 else { return .invalidArgument }
        guard write.count <= Self.maxWrite, read.count <= Self.maxRead else { return .unsupported }
        nacked = false
        if write.count > 0 {
            step = .write
            var s = open(0, address)
            guard s == .success else { return s }
            var word = 9 | UInt32(write.count) << 4, i = 1
            while i <= write.count {
                word |= UInt32(write[i - 1]) << UInt32(i % 4 * 8)
                if i % 4 == 3 { regs.write32(word, queue(0) + 0x10); word = 0 }
                i += 1
            }
            if i % 4 != 0 { regs.write32(word, queue(0) + 0x10) }
            regs.write32(0x108, queue(0) + 0x10)
            s = run(0, done: reportDone)
            guard s == .success else { return s }
        }
        if read.count > 0 {
            step = .read
            var s = open(1, address)
            guard s == .success else { return s }
            regs.write32(10 | UInt32(read.count) << 4, queue(1) + 0x10)
            s = run(1, done: readDone)
            guard s == .success else { return s }
            // The first byte in the buffer is the echoed address.
            let level = regs.read32(base + 0x1c)
            guard Int(level) == read.count / 4 + 1 else { return recover(.fault, level) }
            var i = 0, word = regs.read32(base + 0x18)
            while i < read.count {
                let k = (i + 1) % 4
                if k == 0 { word = regs.read32(base + 0x18) }
                read[i] = UInt8(truncatingIfNeeded: word >> UInt32(k * 8))
                i += 1
            }
        }
        step = .ready; status = .success
        return .success
    }

    public func describe(_ w: inout TextWriter) {
        w.text("cci"); w.kv("master", UInt64(master)); w.kv("step", UInt64(step.rawValue)); w.kv("status", status.label)
        w.kv("version", hex: UInt64(version)); w.kv("error", hex: UInt64(lastError))
        if nacked { w.text(" nack") }
    }
}

// SCL high/low, stop/start setup, data/start hold, bus free, misc.
enum CCITiming {
    static let timings: [25 of UInt32] = [
        201 << 16 | 174, 204 << 16 | 231, 22 << 16 | 162, 227, 0x163,
        38 << 16 | 56, 40 << 16 | 40, 22 << 16 | 35, 62, 0x163,
        16 << 16 | 22, 17 << 16 | 18, 16 << 16 | 15, 24, 0x133,
        78 << 16 | 114, 28 << 16 | 28, 10 << 16 | 77, 118, 0x161,
        20 << 16 | 28, 21 << 16 | 21, 13 << 16 | 18, 32, 0x163,
    ]
}
