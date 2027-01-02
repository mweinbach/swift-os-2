/// Steps of bring-up and operation, for diagnostics.
public enum AdrenoStep: UInt8 {
    case idle, firmware, memory, power, clocks, secureInit, translation, rscWake, gmuLoad, gmuBoot, hfiStart
    case perfTable, bandwidthTable, adaptiveClock, currentLimit, mitigation, coreStart, start, vote
    case handshake, coreInit, aperture, sequencerInit, zap, leaveSecure, restoreList, running
    case slumber, recovery, submit, selfTest

    public var label: StaticString {
        switch self {
        case .idle: return "idle"
        case .firmware: return "firmware"
        case .memory: return "memory"
        case .power: return "power"
        case .clocks: return "clocks"
        case .secureInit: return "secure-init"
        case .translation: return "translation"
        case .rscWake: return "rsc-wake"
        case .gmuLoad: return "gmu-load"
        case .gmuBoot: return "gmu-boot"
        case .hfiStart: return "hfi-start"
        case .perfTable: return "perf-table"
        case .bandwidthTable: return "bw-table"
        case .adaptiveClock: return "acd"
        case .currentLimit: return "clx"
        case .mitigation: return "limits"
        case .coreStart: return "core-start"
        case .start: return "start"
        case .vote: return "vote"
        case .handshake: return "oob"
        case .coreInit: return "gpu-init"
        case .aperture: return "smmu-aperture"
        case .sequencerInit: return "cp-init"
        case .zap: return "zap"
        case .leaveSecure: return "leave-secure"
        case .restoreList: return "restore-list"
        case .running: return "running"
        case .slumber: return "slumber"
        case .recovery: return "recovery"
        case .submit: return "submit"
        case .selfTest: return "self-test"
        }
    }
}

public struct AdrenoDiagnostics {
    /// Last step entered.
    public var step = AdrenoStep.idle
    /// Step that failed most recently, its status, and a raw code: a
    /// register value, firmware error, or message identifier.
    public var failedStep = AdrenoStep.idle
    public var status = DriverStatus.success
    public var code: UInt32 = 0
    public var gmuVersion: UInt32 = 0
    /// Last unsolicited error the management unit reported.
    public var gmuError: UInt32 = 0
    public var slices: UInt32 = 0
    public var fuses: UInt32 = 0
    public var speedFuse: UInt32 = 0
    public var adaptiveClock = false
    public var zapLoaded = false
    public var apertureOpen = false
    public var gatingFailed = false
    public var forcedOff = 0
    public var recoveries = 0
    /// Register snapshot from the last fault.
    public var irq: UInt32 = 0, gpuStatus: UInt32 = 0, cpGlobal: UInt32 = 0, cpHard: UInt32 = 0, cpSoft: UInt32 = 0
    public var readPointer: UInt32 = 0, writePointer: UInt32 = 0, scratch: UInt32 = 0, translationStatus: UInt32 = 0
    public var selfTestStage: UInt8 = 0

    public init() {}

    mutating func fail(_ s: DriverStatus, _ c: UInt32 = 0) -> DriverStatus {
        failedStep = step; status = s; code = c
        return s
    }

    public func describe(_ w: inout TextWriter) {
        w.text("adreno")
        w.kv("step", step.label); w.kv("failed", failedStep.label)
        w.kv("status", UInt64(status.rawValue)); w.kv("code", hex: UInt64(code))
        w.kv("gmu", hex: UInt64(gmuVersion)); w.kv("gmuerr", hex: UInt64(gmuError))
        w.kv("slices", hex: UInt64(slices)); w.kv("fuses", hex: UInt64(fuses)); w.kv("bin", UInt64(speedFuse))
        w.kv("acd", adaptiveClock ? 1 : 0); w.kv("zap", zapLoaded ? 1 : 0); w.kv("aperture", apertureOpen ? 1 : 0)
        w.kv("irq", hex: UInt64(irq)); w.kv("rbbm", hex: UInt64(gpuStatus)); w.kv("cp", hex: UInt64(cpGlobal))
        w.kv("cphw", hex: UInt64(cpHard)); w.kv("cpsw", hex: UInt64(cpSoft))
        w.kv("rptr", UInt64(readPointer)); w.kv("wptr", UInt64(writePointer)); w.kv("seq", UInt64(scratch))
        w.kv("fsr", hex: UInt64(translationStatus)); w.kv("recoveries", recoveries)
        w.kv("forced", forcedOff); w.kv("selftest", UInt64(selfTestStage))
    }
}

/// Register access over the GPU, management unit, and side windows.
struct AdrenoBus<R: RegisterAccess, C: DriverClock> {
    var gpu: R, gmu: R, side: R
    var clock: C
    var diag = AdrenoDiagnostics()
    var selected: UInt32 = 0xffff_ffff

    mutating func read(_ r: UInt32) -> UInt32 {
        r >= AdrenoReg.gmuBase ? gmu.read32(UInt64(r - AdrenoReg.gmuBase) * 4) : gpu.read32(UInt64(r) * 4)
    }
    mutating func write(_ r: UInt32, _ v: UInt32) {
        if r >= AdrenoReg.gmuBase { gmu.write32(v, UInt64(r - AdrenoReg.gmuBase) * 4) } else { gpu.write32(v, UInt64(r) * 4) }
    }
    mutating func write64(_ r: UInt32, _ v: UInt64) {
        write(r, UInt32(truncatingIfNeeded: v)); write(r + 1, UInt32(truncatingIfNeeded: v >> 32))
    }
    mutating func sideRead(_ r: UInt32) -> UInt32 { side.read32(UInt64(r) * 4) }
    mutating func sideWrite(_ r: UInt32, _ v: UInt32) { side.write32(v, UInt64(r) * 4) }
    mutating func barrier() { gpu.barrier(); gmu.barrier() }

    mutating func select(_ pipe: UInt32, slice: UInt32 = 0) {
        let v = pipe << 12 | slice << 16
        if v != selected { write(AdrenoReg.aperture, v); selected = v }
    }
    mutating func write(_ r: UInt32, _ v: UInt32, pipe: UInt32) { select(pipe); write(r, v) }

    mutating func wait(_ r: UInt32, mask: UInt32, _ want: UInt32, _ us: UInt64 = 10_000) -> Bool {
        var me = self
        let ok = clock.wait(microseconds: us) { me.read(r) & mask == want }
        gpu = me.gpu; gmu = me.gmu
        return ok
    }

    /// A wait whose expiry fails the current step.
    mutating func expect(_ r: UInt32, mask: UInt32, _ want: UInt32, _ us: UInt64 = 10_000) -> DriverStatus {
        if wait(r, mask: mask, want, us) { return .success }
        let v = read(r)
        return diag.fail(.timedOut, v)
    }

    mutating func fail(_ s: DriverStatus, _ c: UInt32 = 0) -> DriverStatus { diag.fail(s, c) }

    var coreOn: Bool { mutating get { read(AdrenoReg.powerStatus) & 3 == 0 } }

    mutating func haltBus(core: Bool) {
        if core {
            write(AdrenoReg.coreHalt, 1)
            _ = wait(AdrenoReg.coreHaltAck, mask: 1, 1, 100_000)
        }
        write(AdrenoReg.busHalt, 1)
        _ = wait(AdrenoReg.busHaltAck, mask: 1, 1, 100_000)
        write(AdrenoReg.busHalt, 2)
        _ = wait(AdrenoReg.busHaltAck, mask: 2, 2, 100_000)
        write(AdrenoReg.busHalt, 0)
    }
}

/// Bounded wait for loops that mutate their owner in place.
struct AdrenoDeadline {
    let start: UInt64
    let budget: UInt64
    var expired = false

    init<C: DriverClock>(_ clock: inout C, _ us: UInt64) {
        let rate = min(clock.ticksPerSecond, 1 << 40), t = min(us, 60_000_000)
        budget = (t / 1_000_000) * rate + (t % 1_000_000) * rate / 1_000_000
        start = clock.now()
    }

    /// Call after each failed attempt. False ends the wait.
    mutating func again<C: DriverClock>(_ clock: inout C) -> Bool {
        if expired { return false }
        if clock.now() &- start >= budget { expired = true } else { clock.relax() }
        return true
    }
}

/// A device buffer mapped at a chosen address.
struct AdrenoMapping {
    var buffer: DMABuffer
    var address: UInt64
    var bytes: Int
    var writable = true
    var privileged = false

    var view: UnsafeMutableRawBufferPointer { Bytes.part(buffer.cpu, 0, bytes) }
    var words: UnsafeMutableBufferPointer<UInt32> {
        UnsafeMutableBufferPointer(start: buffer.cpu.baseAddress?.bindMemory(to: UInt32.self, capacity: bytes / 4), count: bytes / 4)
    }
    static var none: AdrenoMapping { AdrenoMapping(buffer: DMABuffer(cpu: Bytes.emptyMutable, physical: 0), address: 0, bytes: 0) }
    func covers(_ a: UInt64, _ n: UInt64) -> Bool { a >= address && n <= UInt64(bytes) && a - address <= UInt64(bytes) - n }
}

/// Graphics management unit: firmware, message queues, and power control.
struct AdrenoGMU<R: RegisterAccess, C: DriverClock, D: DeviceDMA> {
    typealias Reg = AdrenoReg
    static var codeWindow: UInt64 { 0x4000 }
    static var codeEnd: UInt64 { 0x100_0000 }
    static var dataMemory: UInt64 { 0x1000_4000 }
    static var sharedWindow: UInt64 { 0x6000_0000 }
    static var debugWindow: UInt64 { 0x6040_0000 }
    static var queueWords: Int { 1024 }

    var bus: AdrenoBus<R, C>
    var dma: D
    var votes: AdrenoVotes
    var image = Bytes.empty
    var regions: FixedList<AdrenoMapping>
    var log = AdrenoMapping.none
    var hfi = AdrenoMapping.none
    var tx: HFIQueue?
    var rx: HFIQueue?
    let message: UnsafeMutableBufferPointer<UInt32>
    let reply: UnsafeMutableBufferPointer<UInt32>
    var count = 0
    var adaptiveClock = false
    var limits = true
    var booted = false
    var asleep = false

    // MARK: Layout

    /// Collects the page spans the image needs outside on-chip memory.
    /// Returns nil on success, otherwise the offending address.
    static func plan(_ image: UnsafeRawBufferPointer, fullWindow: Bool, into spans: inout FixedList<AddressSpan>) -> UInt32? {
        var bad: UInt32?
        var reserved = false, code = false
        var list = spans
        list.removeAll()
        // Inserts a page-rounded span, merging it with any it touches.
        func add(_ a: UInt64, _ n: UInt64) {
            var lo = a & ~0xfff, hi = (a + n + 0xfff) & ~0xfff
            var i = 0
            while i < list.count && list[i].base + list[i].length < lo { i += 1 }
            while i < list.count && list[i].base <= hi {
                lo = min(lo, list[i].base); hi = max(hi, list[i].base + list[i].length)
                list.remove(at: i)
            }
            guard list.append(AddressSpan(base: lo, length: hi - lo)) else { bad = UInt32(truncatingIfNeeded: a); return }
            var k = list.count - 1
            while k > i { list.storage.swapAt(k, k - 1); k -= 1 }
        }
        func inTCM(_ a: UInt64, _ n: UInt64) -> Bool {
            a + n <= 0x4000 || (a >= dataMemory && a + n <= dataMemory + 0x4000)
        }
        func inWindow(_ a: UInt64, _ n: UInt64) -> Bool {
            (a >= codeWindow && a + n <= codeEnd) || (a >= sharedWindow && a + n <= sharedWindow + 0x10_0000)
        }
        add(sharedWindow, 0x4000)
        let ok = GMUFirmware.forEach(image) { b in
            let a = UInt64(b.address)
            let n = UInt64(b.reservation ?? UInt32(truncatingIfNeeded: b.data.count))
            guard n > 0, bad == nil else { return }
            if b.data.count > 0 {
                if a & 3 != 0 { bad = b.address; return }
                if a < 0x4000 { code = true }
            } else if a >= codeWindow && a < codeEnd { reserved = true }
            if inTCM(a, n) { return }
            guard inWindow(a, n) else { bad = b.address; return }
            add(a, n)
        }
        guard ok else { return 0xffff_ffff }
        if let bad { return bad }
        guard code else { return 0 }
        // Without declared needs the whole code window is backed.
        if fullWindow || !reserved { add(codeWindow, codeEnd - codeWindow) }
        spans = list
        return bad
    }

    mutating func attach(log l: AdrenoMapping, hfi h: AdrenoMapping) -> Bool {
        let w = h.words
        guard w.count >= 4096 else { return false }
        log = l; hfi = h
        tx = HFIQueue(words: UnsafeMutableBufferPointer(rebasing: w[1024..<2048]))
        rx = HFIQueue(words: UnsafeMutableBufferPointer(rebasing: w[2048..<3072]))
        return tx != nil && rx != nil
    }

    // MARK: Message queues

    func header(_ q: Int, _ field: Int) -> Int { 24 + q * 48 + field * 4 }
    func field(_ q: Int, _ f: Int) -> UInt32 { Bytes.shared32(hfi.buffer.cpu, header(q, f)) }
    func setField(_ q: Int, _ f: Int, _ v: UInt32) { Bytes.setShared32(v, hfi.buffer.cpu, header(q, f)) }
    mutating func syncHeader(toDevice: Bool) {
        guard let h = hfi.buffer.slice(0, 4096) else { return }
        if toDevice { dma.syncForDevice(h) } else { dma.syncForCPU(h) }
    }

    mutating func resetQueues() {
        let m = hfi.buffer.cpu
        Bytes.zero(m)
        let table: [6 of UInt32] = [0, 168, 6, 12, 3, 3]
        var i = 0
        while i < 6 { Bytes.w32(table[i], m, i * 4); i += 1 }
        var q = 0
        while q < 3 {
            let h: [12 of UInt32] = [1, UInt32(truncatingIfNeeded: hfi.address) + UInt32(4096 * (q + 1)), 10 << 8 | UInt32(q),
                                     UInt32(Self.queueWords), 0, 0, 1, 1, 1, 0, 0, 0]
            i = 0
            while i < 12 { setField(q, i, h[i]); i += 1 }
            q += 1
        }
        tx?.reset(); rx?.reset()
        dma.syncForDevice(hfi.buffer)
    }

    mutating func begin() { count = 0; message.update(repeating: 0) }
    mutating func put(_ v: UInt32) { if count < message.count { message[count] = v }; count += 1 }

    mutating func request(_ id: UInt8) -> DriverStatus { send(id, count) }

    mutating func request(_ id: UInt8, _ a: UInt32, _ b: UInt32, _ c: UInt32) -> DriverStatus {
        begin(); put(a); put(b); put(c)
        return request(id)
    }

    /// Sends one message and waits for its acknowledgement.
    mutating func send(_ id: UInt8, _ n: Int) -> DriverStatus {
        guard n <= message.count else { return bus.fail(.exhausted, UInt32(id)) }
        guard var out = tx, rx != nil else { return bus.fail(.notReady) }
        syncHeader(toDevice: false)
        let consumed = field(0, 10)
        guard out.retire(readIndex: Int(consumed)) else { return bus.fail(.fault, consumed) }
        guard let seq = out.send(id: id, UnsafeBufferPointer(rebasing: message[0..<n])) else { return bus.fail(.busy, UInt32(id)) }
        tx = out
        if let q = hfi.buffer.slice(4096, 4096) { dma.syncForDevice(q) }
        bus.barrier()
        setField(0, 11, UInt32(out.cursor.head))
        syncHeader(toDevice: true)
        bus.barrier()
        bus.write(Reg.toGMU, 1)

        var limit = AdrenoDeadline(&bus.clock, 1_000_000)
        repeat {
            if let r = collect(seq) { return r }
        } while limit.again(&bus.clock)
        return bus.fail(.timedOut, UInt32(id))
    }

    /// Reads pending replies. Nil while the awaited one is still missing.
    private mutating func collect(_ seq: UInt32) -> DriverStatus? {
        let irq = bus.read(Reg.toHost)
        if irq & (1 << 23) != 0 || bus.read(Reg.aoStatus) & 1 != 0 { return bus.fail(.fault, irq | 0x8000_0000) }
        if irq & 1 != 0 { bus.write(Reg.toHostClear, 1) }
        syncHeader(toDevice: false)
        var seen = 0
        while seen < 64, var inbox = rx {
            seen += 1
            let w = field(1, 11)
            if Int(w) == inbox.cursor.tail {
                if field(1, 8) == 0 { setField(1, 8, 1); syncHeader(toDevice: true) }
                return nil
            }
            if let q = hfi.buffer.slice(8192, 4096) { dma.syncForCPU(q) }
            guard let got = inbox.receive(writeIndex: Int(w), into: reply) else { return bus.fail(.fault, w) }
            rx = inbox
            setField(1, 10, UInt32(inbox.cursor.tail))
            syncHeader(toDevice: true)
            if reply[0] & 0xff == 100 {
                bus.diag.gmuError = got > 1 ? reply[1] : 0xffff_ffff
                continue
            }
            guard got >= 3, reply[1] >> 20 == seq else { continue }
            return reply[2] != 0 ? bus.fail(.denied, reply[2]) : .success
        }
        return nil
    }

    // MARK: Boot

    mutating func load() {
        var i = 0
        while i < regions.count { Bytes.zero(regions[i].view); i += 1 }
        var b = bus
        let list = regions
        _ = GMUFirmware.forEach(image) { blk in
            let a = UInt64(blk.address), n = blk.data.count
            guard n > 0 else { return }
            var target: UInt32?
            if a < 0x4000 { target = Reg.codeMemory + blk.address / 4 }
            else if a >= Self.dataMemory && a < Self.dataMemory + 0x4000 { target = Reg.dataMemory + (blk.address - 0x1000_4000) / 4 }
            if let t = target {
                var o = 0
                while o < n { b.write(t + UInt32(o / 4), Bytes.r32(blk.data, o)); o += 4 }
            } else if let k = list.firstIndex({ $0.covers(a, UInt64(n)) }) {
                _ = Bytes.move(blk.data, into: list[k].view, at: Int(a - list[k].address))
            }
        }
        bus = b
        i = 0
        while i < regions.count { dma.syncForDevice(regions[i].buffer); i += 1 }
    }

    mutating func boot() -> DriverStatus {
        bus.diag.step = .rscWake
        bus.write(Reg.aoClear, .max)
        bus.write(Reg.aoMask, .max)
        bus.write(Reg.toHostMask, .max)
        bus.write(Reg.fabricNext, 1)
        bus.write(Reg.fabricNow, 1)
        // This generation's sequencer is programmed by firmware; the host
        // only wakes it after an earlier sleep.
        if asleep {
            bus.write(Reg.rscRequest, 2)
            var s = bus.expect(Reg.rscAck, mask: 2, 2)
            if s == .success { s = bus.expect(Reg.rscBusy, mask: .max, 0) }
            bus.write(Reg.rscRequest, 0)
            guard s == .success else { return s }
            asleep = false
        }

        bus.diag.step = .gmuLoad
        bus.write(Reg.gmuReset, 1)
        load()
        resetQueues()
        Bytes.zero(log.view)
        dma.syncForDevice(log.buffer)
        let version = bus.read(Reg.firmwareVersion)
        bus.diag.gmuVersion = version

        bus.diag.step = .gmuBoot
        bus.write(Reg.gmuResult, 0)
        bus.write(Reg.gmuBoot, 2)
        bus.write(Reg.hfiTable, UInt32(truncatingIfNeeded: hfi.address))
        bus.write(Reg.hfiInfo, 1)
        bus.write(Reg.fenceRange, 0x80c8_08c0)
        bus.write(Reg.gmuConfig, 0x4052)
        bus.write(Reg.gmuChip, AdrenoX285.gmuChipID)
        bus.write(Reg.gmuLog, UInt32(truncatingIfNeeded: log.address) | UInt32(log.bytes / 4096 - 1))
        var i: UInt32 = 0
        while i < 4 { bus.write(Reg.busSide + i, 0x7_1e20); i += 1 }
        bus.write(Reg.busConfig, 0x2002_3000)
        bus.write(Reg.busPriority, 0x33)
        bus.write(Reg.systemBus, 1)
        bus.write(Reg.codeCache, 1)
        bus.write(Reg.dataCache, 1)
        bus.write(Reg.gmuResponse, 0)
        bus.barrier()
        bus.write(Reg.gmuReset, 0)
        booted = true
        let old = version <= 0x2001_0004
        var s = bus.expect(Reg.gmuResult, mask: old ? .max : 0x1ff, old ? 0xbabe_face : 0x100, 100_000)
        guard s == .success else { return s }

        bus.diag.step = .hfiStart
        bus.write(Reg.toHostClear, .max)
        bus.write(Reg.hfiStart, 1)
        s = bus.expect(Reg.hfiStatus, mask: 1, 1)
        guard s == .success else { return s }
        bus.barrier()
        return configure()
    }

    mutating func configure() -> DriverStatus {
        bus.diag.step = .perfTable
        begin(); put(0); put(1); put(UInt32(votes.gpuCount)); put(3)
        var i = 0
        while i < votes.gpuCount {
            let l = votes.gpu[i]
            put(l.vote); put(l.dependency); put(l.kilohertz)
            i += 1
        }
        put(UInt32(votes.gmuCount)); put(2)
        i = 0
        while i < votes.gmuCount { put(votes.gmu[i].vote); put(votes.gmu[i].kilohertz); i += 1 }
        var s = request(15)
        guard s == .success else { return s }

        bus.diag.step = .bandwidthTable
        begin()
        var commits: UInt32 = 0
        i = 0
        while i < 3 {
            if votes.rows[0].word(i) & 0x4000_0000 != 0 { commits |= 1 << UInt32(i) }
            message[23 + i] = votes.bandwidthAddresses.word(i)
            var r = 0
            while r < votes.bandwidthCount { message[31 + r * 8 + i] = votes.rows[r].word(i); r += 1 }
            i += 1
        }
        put(UInt32(votes.bandwidthCount)); put(1); put(3); put(1); put(commits)
        message[5] = votes.configAddress
        message[11] = 0x4000_0000
        message[17] = 0x6000_0001
        s = send(3, 159)
        guard s == .success else { return s }

        if adaptiveClock {
            bus.diag.step = .adaptiveClock
            s = request(11, 12, 1, 0)
            guard s == .success else { return s }
            begin(); put(1); put(0); put(1); put(0)
            var mask: UInt32 = 0
            i = 1
            while i < votes.gpuCount {
                if votes.gpu[i].adaptiveClock != 0 { mask |= 1 << UInt32(i); put(votes.gpu[i].adaptiveClock) }
                i += 1
            }
            message[1] = mask
            message[3] = UInt32(mask.nonzeroBitCount)
            s = send(7, 36)
            guard s == .success else { return s }
        }

        if limits {
            bus.diag.step = .currentLimit
            s = request(11, 21, 1, 0)
            guard s == .success else { return s }
            begin()
            i = 0
            while i < 13 { put(AdrenoX285.currentLimit[i]); i += 1 }
            s = request(8)
            guard s == .success else { return s }
            bus.diag.step = .mitigation
            s = request(11, 32, 1, 0)
            guard s == .success else { return s }
            begin()
            i = 0
            while i < 36 { put(AdrenoX285.mitigation[i]); i += 1 }
            s = request(15)
            guard s == .success else { return s }
        }

        bus.diag.step = .coreStart
        begin(); put(0)
        s = request(14)
        guard s == .success else { return s }
        bus.diag.step = .start
        return send(10, 0)
    }

    mutating func vote(_ level: Int) -> DriverStatus {
        guard level > 0, level < votes.gpuCount else { return .invalidArgument }
        return request(30, 1, UInt32(level), UInt32(votes.gpu[level].bandwidth))
    }

    // MARK: Out-of-band handshake

    /// Holds the GPU core powered while the host touches its registers.
    mutating func hold() -> DriverStatus {
        bus.write(Reg.toGMU, 1 << 30)
        let s = bus.expect(Reg.toHost, mask: 1 << 31, 1 << 31)
        bus.write(Reg.toHostClear, 1 << 31)
        return s
    }

    mutating func release() { bus.write(Reg.toGMU, 1 << 31) }

    /// Nonzero when the management unit has crashed.
    mutating func fault() -> UInt32 {
        let ao = bus.read(Reg.aoStatus), host = bus.read(Reg.toHost)
        if ao != 0 { bus.write(Reg.aoClear, ao) }
        if ao & 1 != 0 { return 0x8000_0000 | ao }
        if host & (1 << 23) != 0 { bus.write(Reg.toHostClear, 1 << 23); return 0x4000_0000 | host }
        return 0
    }

    // MARK: Shutdown

    mutating func sleepSequencer() {
        guard booted else { return }
        booted = false
        bus.write(Reg.rscRequest, 1)
        _ = bus.wait(Reg.rscStatus, mask: 1 << 16, 1 << 16)
        bus.write(Reg.rscRequest, 0)
        asleep = true
    }

    mutating func slumber() {
        bus.diag.step = .slumber
        guard bus.expect(Reg.powerState, mask: .max, 0, 1_000_000) == .success else { forceOff(); return }
        bus.haltBus(core: false)
        bus.write(Reg.busyCounter, 0)
        begin(); put(0); put(0)
        let s = request(33)
        bus.write(Reg.fenceControl, 0)
        bus.write(Reg.fabricNext, 1)
        guard s == .success else { forceOff(); return }
        _ = bus.expect(Reg.busy, mask: 1 << 30, 0, 100_000)
        bus.write(Reg.gmuReset, 1)
        sleepSequencer()
    }

    mutating func forceOff() {
        bus.diag.forcedOff += 1
        bus.write(Reg.keepAlive, 0)
        bus.write(Reg.fabricNext, 1)
        var i: UInt32 = 0
        while i < 10 {
            // One stuck command set is enough to give up waiting.
            if !bus.wait(Reg.rscCommands + i * 0xa8, mask: 1, 1) { break }
            i += 1
        }
        bus.write(Reg.fenceClear, 7)
        bus.write(Reg.fenceControl, 0)
        bus.barrier()
        bus.write(Reg.gmuReset, 1)
        let on = bus.coreOn
        bus.haltBus(core: on)
        sleepSequencer()
    }
}
