public enum MHIEnvironment: UInt32 { case primary = 0, secondary, runtime, crashDump, wireless, passThrough, emergency, programmer }

public struct MHIEvent: Equatable {
    public var pointer: UInt64
    public var type: UInt8
    public var code: UInt8
    public var channel: UInt8
    public var length: UInt16
    public init(_ b: UnsafeRawBufferPointer) {
        pointer = Bytes.r64(b, 0)
        let a = Bytes.r32(b, 8), c = Bytes.r32(b, 12)
        code = UInt8(a >> 24); length = UInt16(truncatingIfNeeded: a)
        type = UInt8(truncatingIfNeeded: c >> 16); channel = UInt8(c >> 24)
    }
}

public struct MHISnapshot {
    public var control: UInt32 = 0, status: UInt32 = 0, environment: UInt32 = 0
    public var primary: UInt32 = 0, secondary: UInt32 = 0, error: UInt32 = 0, debug: UInt32 = 0
    public var state: UInt8 = 0
    public var events: UInt32 = 0
    public init() {}

    public func describe(_ w: inout TextWriter) {
        w.text("mhi"); w.kv("ctrl", hex: UInt64(control)); w.kv("status", hex: UInt64(status))
        w.kv("ee", hex: UInt64(environment)); w.kv("bhi", hex: UInt64(primary)); w.kv("bhie", hex: UInt64(secondary))
        w.kv("err", hex: UInt64(error)); w.kv("dbg", hex: UInt64(debug))
        w.kv("state", Int(state)); w.kv("events", UInt64(events))
        w.byte(10)
    }
}

struct MHIRing {
    let memory: DMABuffer
    let context: UnsafeMutableRawBufferPointer
    let count: Int
    var read = 0
    var write = 0

    init(_ memory: DMABuffer, _ context: UnsafeMutableRawBufferPointer, _ a: UInt32, _ b: UInt32, _ c: UInt32) {
        self.memory = memory; self.context = context; count = memory.cpu.count / 16
        Bytes.w32(a, context, 0); Bytes.w32(b, context, 4); Bytes.w32(c, context, 8)
        Bytes.w64(memory.device, context, 12); Bytes.w64(memory.length, context, 20)
        Bytes.w64(memory.device, context, 28); Bytes.w64(memory.device, context, 36)
    }

    func address(_ i: Int) -> UInt64 { memory.device + UInt64(i * 16) }
    func index(_ a: UInt64) -> Int? {
        guard a >= memory.device, a - memory.device < memory.length, (a - memory.device) & 15 == 0 else { return nil }
        return Int(a - memory.device) / 16
    }
    var deviceRead: Int? {
        index(UInt64(Bytes.shared32(context, 28)) | UInt64(Bytes.shared32(context, 32)) << 32)
    }
    var full: Bool { (write + 1) % count == read }

    mutating func push(_ p: UInt64, _ a: UInt32, _ b: UInt32) -> Int {
        let i = write
        Bytes.w64(p, memory.cpu, i * 16); Bytes.w32(a, memory.cpu, i * 16 + 8); Bytes.w32(b, memory.cpu, i * 16 + 12)
        write = (write + 1) % count
        return i
    }
    mutating func rewind() {
        read = 0; write = 0
        Bytes.w64(memory.device, context, 28); Bytes.w64(memory.device, context, 36)
    }
    func publish() -> UInt64 {
        let a = address(write)
        Bytes.setShared32(UInt32(truncatingIfNeeded: a >> 32), context, 40)
        Bytes.setShared32(UInt32(truncatingIfNeeded: a), context, 36)
        return a
    }
}

/// Polled host for the Modem Host Interface used by PCIe Wi-Fi and modems.
/// It carries one bidirectional control channel pair. Buffers must be
/// coherent with the device unless `sync` is set.
public struct MHIHost<Regs: RegisterAccess, Clock: DriverClock>: MessageChannel {
    public var regs: Regs
    public var clock: Clock
    public var timeout: UInt64 = 10_000_000
    public private(set) var state: UInt8 = 0
    public private(set) var environment = MHIEnvironment.primary
    public private(set) var failed = false
    /// Last boot stage reached: 1 primary, 2 ready, 3 secondary loader,
    /// 4 secondary image, 5 runtime, 6 channels.
    public private(set) var stage: UInt8 = 0
    /// Raw status, event code, or boot error behind the latest failure.
    public private(set) var lastError: UInt32 = 0
    /// Cache maintenance for non-coherent memory. True flushes toward the
    /// device, false invalidates for the CPU.
    public var sync: ((UnsafeMutableRawPointer?, DMABuffer, Bool) -> Void)?
    public var syncContext: UnsafeMutableRawPointer?
    public let slotBytes: Int
    let bhi: UInt64, bhie: UInt64
    let memory: DMABuffer
    let slots: DMABuffer
    let up: UInt8, down: UInt8
    var channelBell: UInt64 = 0, eventBell: UInt64 = 0
    var control: MHIRing, data: MHIRing, commands: MHIRing, out: MHIRing, into: MHIRing
    var done: UInt8 = 0
    var taken = 0
    var opened = false
    var seen: UInt32 = 0

    /// `memory` holds contexts and rings (at least 16 KiB). `slots` holds 32
    /// equal transfer buffers.
    public static var memoryBytes: Int { 16384 }

    public init?(regs: Regs, clock: Clock, memory: DMABuffer, slots: DMABuffer, up: UInt8 = 20, down: UInt8 = 21) {
        var r = regs
        let span = r.apertureByteCount
        guard span >= 0x1000, memory.cpu.count >= Self.memoryBytes, memory.device & 0xfff == 0,
              up < 127, down < 127, up != down, slots.cpu.count >= 32 * 512 else { return nil }
        let ver = r.read32(8)
        bhi = UInt64(r.read32(0x28)); bhie = UInt64(r.read32(0x2c))
        guard ver != 0xffff_ffff, ver != 0, bhi >= 0x100, bhi <= span - 0x100, bhie <= span - 0x100 else { return nil }
        self.regs = r; self.clock = clock; self.memory = memory; self.slots = slots; self.up = up; self.down = down
        slotBytes = min(slots.cpu.count / 32, 0xfff0) & ~63
        Bytes.wipe(memory.cpu)
        let m = memory.cpu
        func ring(_ o: Int, _ n: Int) -> DMABuffer { memory.slice(o, n * 16)! }
        // Each ring is aligned to its own length.
        data = MHIRing(ring(8192, 256), Bytes.part(m, 6188, 44), 1 << 16, 1, 2)
        commands = MHIRing(ring(12288, 128), Bytes.part(m, 6400, 44), 0, 0, 0)
        control = MHIRing(ring(14336, 32), Bytes.part(m, 6144, 44), 0, 1, 1)
        out = MHIRing(ring(14848, 16), Bytes.part(m, Int(up) * 44, 44), 0x200, 1, 1)
        into = MHIRing(ring(15104, 16), Bytes.part(m, Int(down) * 44, 44), 0x200, 2, 1)
    }

    static var lengths: Int { 15360 }

    func flush(_ b: DMABuffer) { sync?(syncContext, b, true) }
    func refresh(_ b: DMABuffer) { sync?(syncContext, b, false) }

    mutating func bell(_ o: UInt64, _ v: UInt64) {
        flush(memory)
        regs.barrier()
        regs.write32(UInt32(truncatingIfNeeded: v >> 32), o + 4)
        regs.write32(UInt32(truncatingIfNeeded: v), o)
    }

    mutating func until(_ f: (inout MHIHost) -> Bool) -> Bool {
        var me = self, c = clock
        let ok = c.wait(microseconds: timeout) { f(&me) }
        self = me; clock = c
        return ok
    }

    public mutating func readEnvironment() -> MHIEnvironment? { MHIEnvironment(rawValue: regs.read32(bhi + 0x28)) }
    public mutating func serial() -> UInt32 { regs.read32(bhi + 0x40) }
    public mutating func bootError() -> UInt32 { regs.read32(bhi + 0x30) }

    /// Live link registers, kept for diagnosis before the chip is reset.
    public mutating func snapshot() -> MHISnapshot {
        var s = MHISnapshot()
        s.control = regs.read32(0x38); s.status = regs.read32(0x48)
        s.environment = regs.read32(bhi + 0x28); s.primary = regs.read32(bhi + 0x2c)
        s.error = regs.read32(bhi + 0x30); s.debug = regs.read32(bhi + 0x34)
        if bhie >= 0x100 { s.secondary = regs.read32(bhie + 0x44) }
        s.state = state; s.events = seen
        return s
    }

    mutating func forget() {
        opened = false; failed = false; state = 0
        environment = .primary; eventBell = 0; taken = 0; stage = 0; lastError = 0; seen = 0
        Bytes.w32(0x200, out.context, 0); Bytes.w32(0x200, into.context, 0)
        control.rewind(); data.rewind(); commands.rewind(); out.rewind(); into.rewind()
    }

    public mutating func reset() -> DriverStatus {
        regs.write32(2, 0x38)
        forget()
        guard until({ $0.regs.read32(0x38) & 2 == 0 }) else { return .timedOut }
        regs.write32(0, bhi + 0x20)
        return .success
    }

    /// Readies a device that sits in its boot ROM, possibly with a reset
    /// request still pending. The boot ROM leaves that request for the
    /// loader it receives, so only a device in its error state is waited on.
    public mutating func prepare() -> DriverStatus {
        forget()
        regs.write32(0, bhi + 0x20)
        let e = regs.read32(bhi + 0x28)
        guard e == MHIEnvironment.primary.rawValue else { lastError = e; return .notReady }
        guard (regs.read32(0x48) >> 8) & 0xff == 0xff else { return .success }
        regs.modify32(0x38, set: 2)
        guard until({ $0.regs.read32(0x38) & 2 == 0 }) else { lastError = regs.read32(0x48); return .timedOut }
        regs.write32(0, bhi + 0x20)
        return .success
    }

    mutating func loaded(_ o: UInt64) -> DriverStatus {
        var s: UInt32 = 0
        guard until({ s = $0.regs.read32(o) >> 30; return s != 0 }) else { lastError = bootError(); return .timedOut }
        if s != 2 { lastError = bootError() }
        return s == 2 ? .success : .fault
    }

    /// Hands the first-stage loader to the boot ROM.
    public mutating func loadPrimary(_ image: DMABuffer) -> DriverStatus {
        guard image.length > 0, image.length <= 0xffff_ffff else { return .invalidArgument }
        regs.write32(0, bhi + 0x20)
        regs.write32(0, bhi + 0x2c)
        bell(bhi + 8, image.device)
        regs.write32(UInt32(image.length), bhi + 0x10)
        flush(image)
        regs.write32(UInt32(truncatingIfNeeded: clock.now()) & 0x3fff_fffe | 1, bhi + 0x18)
        return loaded(bhi + 0x2c)
    }

    /// Describes `image` as fixed-size segments in `table`.
    public static func segmentTable(_ image: DMABuffer, segment: Int = 512 << 10, into table: DMABuffer) -> DMABuffer? {
        guard segment > 0, image.cpu.count > 0 else { return nil }
        let n = (image.cpu.count + segment - 1) / segment
        guard let t = table.slice(0, n * 16) else { return nil }
        var i = 0
        while i < n {
            Bytes.w64(image.device + UInt64(i * segment), t.cpu, i * 16)
            Bytes.w64(UInt64(min(segment, image.cpu.count - i * segment)), t.cpu, i * 16 + 8)
            i += 1
        }
        return t
    }

    public mutating func loadSecondary(table: DMABuffer) -> DriverStatus {
        guard bhie >= 0x100, table.length > 0, table.length % 16 == 0 else { return .invalidArgument }
        let mask: UInt32 = 0x3fff_ffff
        var stale = regs.read32(bhie + 0x44)
        var seq = UInt32(truncatingIfNeeded: clock.now()) & 0x3fff_fffe | 1
        if seq == stale & mask { seq = (seq &+ 2) & mask | 1 }
        if stale >> 30 != 0 { regs.write32(0, bhie + 0x44); stale = regs.read32(bhie + 0x44) }
        flush(table)
        bell(bhie + 0x2c, table.device)
        regs.write32(UInt32(table.length), bhie + 0x34)
        regs.modify32(bhie + 0x3c, clear: mask, set: seq)
        var s: UInt32 = 0
        let finished = until {
            s = $0.regs.read32($0.bhie + 0x44)
            if s >> 30 == 0 {
                stale = 0
                if $0.eventBell != 0 { $0.poll() }
                return $0.failed
            }
            // A completion tagged with another sequence belongs to an
            // earlier load. Some loaders leave the tag zero.
            let tag = s & mask
            if tag == seq { return true }
            return tag == 0 && s != stale
        }
        if finished && s >> 30 == 2 && !failed { return .success }
        lastError = finished ? s : bootError()
        return finished ? .fault : .timedOut
    }

    /// Waits for the device to accept contexts and brings the link up.
    public mutating func activate(window: MMIORange) -> DriverStatus {
        guard window.isValid else { return .invalidArgument }
        guard until({ $0.regs.read32(0x38) & 2 == 0 && $0.regs.read32(0x48) & 1 != 0 }) else {
            lastError = regs.read32(0x48); return .timedOut
        }
        channelBell = UInt64(regs.read32(0x18)); eventBell = UInt64(regs.read32(0x20))
        let span = regs.apertureByteCount
        guard channelBell <= span - 1024, eventBell <= span - 16 else { return .fault }
        let limit = window.base + (window.length - 1)
        bell(0x58, memory.device); bell(0x60, memory.device + 6144); bell(0x68, memory.device + 6400)
        bell(0x80, window.base); bell(0x88, limit); bell(0x98, window.base); bell(0xa0, limit)
        regs.modify32(0x10, clear: 0xffff_0000, set: 2 << 16)
        control.write = control.count - 1; data.write = data.count - 1
        bell(eventBell, control.publish()); bell(eventBell + 8, data.publish())
        regs.modify32(0x38, clear: 0xff00, set: 2 << 8)
        guard until({ $0.poll(); return $0.state == 2 || $0.state == 3 || $0.failed }) else {
            lastError = regs.read32(0x48); return .timedOut
        }
        if failed { return .fault }
        return wake()
    }

    /// Holds the device in its active state so that its registers answer.
    public mutating func wake() -> DriverStatus {
        guard eventBell != 0 else { return .notReady }
        bell(channelBell + 127 * 8, 1)
        guard until({ $0.poll(); return $0.state == 2 || $0.failed }) else { return .timedOut }
        return failed ? .fault : .success
    }

    public mutating func waitFor(_ e: MHIEnvironment) -> DriverStatus {
        guard until({ $0.poll(); return $0.environment == e || $0.failed }) else {
            lastError = regs.read32(bhi + 0x28); return .timedOut
        }
        return failed ? .fault : .success
    }

    /// Two-stage boot as used by Wi-Fi chips. `image` holds the whole file.
    public mutating func boot(_ image: DMABuffer, table: DMABuffer, window: MMIORange) -> DriverStatus {
        guard let first = image.slice(0, min(image.cpu.count, 512 << 10)) else { return .invalidArgument }
        var rest = image
        if image.cpu.count > 512 << 10, Bytes.r32(Bytes.frozen(image.cpu), 512 << 10) == 0x464c_457f {
            rest = image.slice(512 << 10, image.cpu.count - (512 << 10))!
        }
        guard let t = Self.segmentTable(rest, into: table) else { return .exhausted }
        flush(image)
        stage = 1
        let s = loadPrimary(first)
        return s == .success ? bootSecondary(table: t, window: window) : s
    }

    mutating func bootSecondary(table t: DMABuffer, window: MMIORange) -> DriverStatus {
        stage = 2
        var s = activate(window: window)
        if s == .success { stage = 3; s = waitFor(.secondary) }
        if s == .success { stage = 4; s = loadSecondary(table: t) }
        if s == .success {
            stage = 5
            if !until({ $0.poll(); return $0.environment == .runtime || $0.environment == .wireless || $0.failed }) {
                lastError = regs.read32(bhi + 0x28); s = .timedOut
            } else if failed { s = .fault }
        }
        if s == .success {
            stage = 6
            s = wake()
            if s == .success { bell(eventBell, control.publish()); bell(eventBell + 8, data.publish()); s = open() }
        }
        return s
    }

    /// The same boot from segments the caller placed separately.
    public mutating func boot(primary: DMABuffer, segments t: DMABuffer, window: MMIORange) -> DriverStatus {
        stage = 1
        let s = loadPrimary(primary)
        return s == .success ? bootSecondary(table: t, window: window) : s
    }

    mutating func command(_ type: UInt32, _ ch: UInt8) -> DriverStatus {
        done = 0
        _ = commands.push(0, 0, UInt32(ch) << 24 | type << 16)
        bell(0x70, commands.publish())
        guard until({ $0.poll(); return $0.done != 0 || $0.failed }) else { return .timedOut }
        if done != 1 { lastError = UInt32(done) }
        return done == 1 && !failed ? .success : .fault
    }

    func slot(_ i: Int) -> DMABuffer { slots.slice(i * slotBytes, slotBytes)! }

    public mutating func open() -> DriverStatus {
        Bytes.w32(0x201, out.context, 0); Bytes.w32(0x201, into.context, 0)
        var s = command(0x12, up)
        if s == .success { s = command(0x12, down) }
        guard s == .success else { return s }
        while !into.full { _ = into.push(slot(16 + into.write).device, UInt32(slotBytes), 2 << 16 | 0x600) }
        bell(channelBell + UInt64(down) * 8, into.publish())
        opened = true
        return .success
    }

    public mutating func poll() {
        let st = regs.read32(0x48)
        if st == 0xffff_ffff || st & 4 != 0 { if !failed { lastError = st }; failed = true; return }
        guard eventBell != 0 else { return }
        refresh(memory)
        var r = control
        drain(&r, eventBell); control = r
        r = data
        drain(&r, eventBell + 8); data = r
    }

    mutating func drain(_ r: inout MHIRing, _ b: UInt64) {
        guard let end = r.deviceRead else { failed = true; return }
        guard end != r.read else { return }
        while r.read != end {
            handle(MHIEvent(Bytes.part(Bytes.frozen(r.memory.cpu), r.read * 16, 16)))
            r.read = (r.read + 1) % r.count
            r.write = (r.write + 1) % r.count
        }
        bell(b, r.publish())
    }

    mutating func handle(_ e: MHIEvent) {
        seen &+= 1
        switch e.type {
        case 0x20:
            state = e.code
            if e.code == 0xff { failed = true; lastError = 0x20ff }
            // The host never idles, so answer a sleep request by cycling
            // through M2 and waking the device again.
            if e.code == 3 && eventBell != 0 {
                regs.modify32(0x38, clear: 0xff00, set: 4 << 8)
                state = 4
                bell(channelBell + 127 * 8, 1)
            }
        case 0x21:
            done = e.code == 0 ? 0xff : e.code
            if let i = commands.index(e.pointer) { commands.read = (i + 1) % commands.count }
        case 0x40:
            if let v = MHIEnvironment(rawValue: UInt32(e.code)) { environment = v }
            if e.code == 3 { failed = true; lastError = 0x4003 }
        case 0x22:
            if e.code == 5 || e.code == 6 {
                if e.channel == up && out.read != out.write { bell(channelBell + UInt64(up) * 8, out.publish()) }
                if e.channel == down && into.read != into.write { bell(channelBell + UInt64(down) * 8, into.publish()) }
                return
            }
            guard e.code == 2 || e.code == 4 else { failed = true; lastError = 0x2200 | UInt32(e.code); return }
            if e.channel == up, let i = out.index(e.pointer) { out.read = (i + 1) % out.count }
            else if e.channel == down, let i = into.index(e.pointer), i == into.read, Int(e.length) <= slotBytes {
                Bytes.w16(e.length, memory.cpu, Self.lengths + i * 2)
                into.read = (i + 1) % into.count
            } else { failed = true }
        default: break
        }
    }

    public mutating func send(_ message: UnsafeRawBufferPointer) -> DriverStatus {
        guard opened, !failed else { return .notReady }
        guard message.count > 0, message.count <= slotBytes else { return .invalidArgument }
        poll()
        guard !failed else { return .notReady }
        guard !out.full else { return .busy }
        let s = slot(out.write)
        _ = Bytes.move(message, into: s.cpu)
        flush(s)
        _ = out.push(s.device, UInt32(message.count), 2 << 16 | 0x600)
        bell(channelBell + UInt64(up) * 8, out.publish())
        return .success
    }

    public mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        guard opened else { return nil }
        poll()
        guard taken != into.read else { return nil }
        let i = taken
        let n = Int(Bytes.r16(Bytes.frozen(memory.cpu), Self.lengths + i * 2))
        refresh(slot(16 + i))
        let ok = Bytes.move(Bytes.part(Bytes.frozen(slot(16 + i).cpu), 0, n), into: buffer)
        taken = (i + 1) % into.count
        _ = into.push(slot(16 + into.write).device, UInt32(slotBytes), 2 << 16 | 0x600)
        bell(channelBell + UInt64(down) * 8, into.publish())
        return ok ? n : nil
    }
}
