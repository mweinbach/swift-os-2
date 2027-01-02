public enum XHCIStep: UInt8 {
    case idle, probe, handoff, halt, reset, memory, scratchpad, rings, run, running
    case enableSlot, address, evaluate, configure, failed, stopped
}

/// xHCI host controller for devices on root ports. Ports count from 0.
/// Needs `memoryBytes` of device memory plus one page per scratchpad.
public struct XHCIController<R: RegisterAccess, C: DriverClock, M: DeviceDMA>: USBHostController {
    struct Ring {
        var base = 0, next = 0
        var cycle: UInt32 = 1
    }
    struct Device {
        var slot: UInt8 = 0, port: UInt8 = 0, speedID: UInt8 = 0
        var speed = USBSpeed.unknown
    }
    struct Pipe {
        var slot: UInt8 = 0, dci: UInt8 = 0
        var state: UInt8 = 0 // 0 idle, 1 running, 2 done, 3 cancelling.
        var halted = false
        var maxPacket: UInt16 = 0
        var ring = Ring()
        var first = 0, count = 0, length = 0
        var moved = -1
        var result = 0
        var cookie: UInt64 = 0
        var buffer = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    }

    static var maxDevices: Int { 8 }
    static var maxPipes: Int { 24 }
    static var ringTRBs: Int { 64 }
    static var eventTRBs: Int { 256 }
    // Layout of the main allocation.
    static var tableBase: Int { 0 }        // Device context pointers.
    static var erstBase: Int { 2048 }
    static var commandBase: Int { 3072 }
    static var eventBase: Int { 4096 }
    static var inputBase: Int { 8192 }
    static var bounceBase: Int { 12288 }
    static var contextBase: Int { 16384 }
    static var pipeBase: Int { 32768 }
    public static var memoryBytes: Int { 32768 + 24 * 1024 }
    public static var maxTransfer: Int { 1 << 20 }

    public var regs: R
    public var clock: C
    public var dma: M
    public var timeoutMicroseconds: UInt64 = 2_000_000
    /// Raise the interrupt line when events arrive. Polling works either way.
    public var interrupts = false
    public private(set) var step = XHCIStep.idle
    public private(set) var failedStep = XHCIStep.idle
    /// Completion code of the last failed command or transfer, or a
    /// register value when bring-up failed.
    public private(set) var lastError: UInt32 = 0
    public private(set) var version: UInt16 = 0
    public private(set) var portCount = 0
    public private(set) var contextBytes = 32
    public private(set) var scratchpads = 0
    public private(set) var tookOver = false
    public private(set) var transfers = 0, errors = 0

    var op: UInt64 = 0, runtime: UInt64 = 0, bells: UInt64 = 0
    var wide = false
    var slots = 0
    var mem = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var pad = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var commands = Ring()
    var eventNext = 0
    var eventCycle: UInt32 = 1
    var commandAt: UInt64 = 0
    var commandCode: UInt32 = 0
    var commandSlot: UInt8 = 0
    var running = false, dead = false
    var serial: UInt64 = 0
    var devices = [8 of Device](repeating: Device())
    var pipes = [24 of Pipe](repeating: Pipe())
    /// Per port: protocol major in bits 3:0, slot type in 12:8.
    var protocols = [64 of UInt16](repeating: 0)
    /// Speed for each protocol speed ID, USB 2 then USB 3.
    var speeds = [32 of UInt8](repeating: 0)
    var changed: UInt64 = 0

    public init(regs: R, clock: C, dma: M) { self.regs = regs; self.clock = clock; self.dma = dma }

    // MARK: Helpers

    func at(_ o: Int) -> UInt64 { mem.device + UInt64(o) }
    func r32(_ o: Int) -> UInt32 { Bytes.shared32(mem.cpu, o) }
    func w32(_ o: Int, _ v: UInt32) { Bytes.setShared32(v, mem.cpu, o) }
    func w64(_ o: Int, _ v: UInt64) { w32(o, UInt32(truncatingIfNeeded: v)); w32(o + 4, UInt32(truncatingIfNeeded: v >> 32)) }
    func part(_ o: Int, _ n: Int) -> DMABuffer { mem.slice(o, n) ?? mem }
    mutating func out(_ o: Int, _ n: Int) { dma.syncForDevice(part(o, n)) }
    mutating func pull(_ o: Int, _ n: Int) { dma.syncForCPU(part(o, n)) }

    mutating func wait(_ o: UInt64, _ mask: UInt32, _ want: UInt32, _ us: UInt64) -> Bool {
        var r = regs
        defer { regs = r }
        return clock.wait(microseconds: us) { let v = r.read32(o); return v != .max && v & mask == want }
    }

    mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus {
        failedStep = step; lastError = raw; step = .failed
        return s
    }

    // MARK: Bring-up

    public mutating func start() -> DriverStatus {
        if running { return .success }
        guard mem.cpu.count == 0 else { return .busy }
        step = .probe
        guard regs.apertureByteCount >= 0x1000 else { return fail(.invalidArgument) }
        let cap = regs.read32(0)
        op = UInt64(cap & 0xff); version = UInt16(cap >> 16)
        guard cap != .max, op >= 0x20, op & 3 == 0, version >= 0x90, version < 0x200 else { return fail(.unsupported, cap) }
        let hcs1 = regs.read32(4), hcs2 = regs.read32(8), hcc = regs.read32(0x10)
        bells = UInt64(regs.read32(0x14) & ~3); runtime = UInt64(regs.read32(0x18) & ~0x1f)
        portCount = Int(hcs1 >> 24); slots = min(Int(hcs1 & 0xff), 32)
        contextBytes = hcc & 4 != 0 ? 64 : 32
        wide = hcc & 1 != 0
        scratchpads = Int((hcs2 >> 21) & 0x1f) << 5 | Int(hcs2 >> 27)
        let size = regs.apertureByteCount
        guard portCount > 0, slots > 0, op + 0x400 + UInt64(portCount) * 16 <= size,
              runtime + 0x40 <= size, bells + UInt64(slots + 1) * 4 <= size else { return fail(.invalidArgument, hcs1) }

        step = .handoff
        capabilities(UInt64(hcc >> 16) * 4)

        step = .halt
        guard wait(op + 4, 1 << 11, 0, 5_000_000) else { return fail(.timedOut, regs.read32(op + 4)) }
        regs.write32(regs.read32(op) & ~(1 | 4 | 8 | 1 << 10), op)
        guard wait(op + 4, 1, 1, 1_000_000) else { return fail(.timedOut, regs.read32(op + 4)) }
        step = .reset
        regs.write32(2, op)
        clock.delay(microseconds: 1000) // Some controllers hang if read at once.
        guard wait(op, 2, 0, 5_000_000), wait(op + 4, 1 << 11, 0, 5_000_000) else { return fail(.timedOut, regs.read32(op + 4)) }

        step = .memory
        guard let m = dma.allocate(bytes: Self.memoryBytes, alignment: 4096) else { return fail(.exhausted) }
        mem = m
        guard m.cpu.count >= Self.memoryBytes, m.device & 0xfff == 0 else { release(); return fail(.invalidArgument) }
        guard wide || m.device + m.length <= 1 << 32 else { release(); return fail(.unsupported, UInt32(truncatingIfNeeded: m.device >> 32)) }
        Bytes.zero(mem.cpu)

        step = .scratchpad
        if scratchpads > 0 {
            let pages = regs.read32(op + 8) & 0xffff
            guard pages != 0 else { release(); return fail(.fault) }
            let page = 4096 << pages.trailingZeroBitCount
            let head = Bytes.alignUp(scratchpads * 8, page)
            guard scratchpads * page <= 16 << 20, let p = dma.allocate(bytes: head + scratchpads * page, alignment: page) else {
                release(); return fail(.exhausted, UInt32(scratchpads))
            }
            pad = p
            guard p.cpu.count >= head + scratchpads * page, wide || p.device + p.length <= 1 << 32 else {
                release(); return fail(.unsupported)
            }
            var i = 0
            while i < scratchpads { Bytes.w64(p.device + UInt64(head + i * page), p.cpu, i * 8); i += 1 }
            dma.syncForDevice(p)
            w64(Self.tableBase, p.device)
        }

        step = .rings
        commands = Ring(base: Self.commandBase)
        link(commands)
        eventNext = 0; eventCycle = 1; dead = false; changed = 0
        w64(Self.erstBase, at(Self.eventBase)); w32(Self.erstBase + 8, UInt32(Self.eventTRBs))
        dma.syncForDevice(mem)
        regs.modify32(op + 0x38, clear: 0xff, set: UInt32(slots))
        regs.write64(at(Self.tableBase), op + 0x30)
        regs.write64(at(Self.commandBase) | 1, op + 0x18)
        let ir = runtime + 0x20
        regs.modify32(ir + 8, clear: 0xffff, set: 1)
        regs.write64(at(Self.eventBase), ir + 0x18)
        regs.write64(at(Self.erstBase), ir + 0x10)
        regs.write32(interrupts ? 3 : 1, ir)

        step = .run
        regs.barrier()
        regs.write32(interrupts ? 5 : 1, op)
        guard wait(op + 4, 1, 0, 1_000_000) else { regs.write32(0, op); return fail(.timedOut, regs.read32(op + 4)) }
        running = true
        if command(23) != 1 { let e = lastError; _ = stop(); step = .run; return fail(.fault, e) }

        var p = 0, powered = false
        while p < portCount {
            let v = regs.read32(portReg(p))
            if v & 0x200 == 0 { regs.write32(neutral(v) | 0x200, portReg(p)); powered = true }
            p += 1
        }
        if powered { clock.delay(microseconds: 20_000) }
        step = .running
        return .success
    }

    mutating func release() {
        if pad.cpu.count > 0 { dma.free(pad); pad = DMABuffer(cpu: Bytes.emptyMutable, physical: 0) }
        if mem.cpu.count > 0 { dma.free(mem); mem = DMABuffer(cpu: Bytes.emptyMutable, physical: 0) }
    }

    /// Halts the controller. Memory is kept if it will not halt.
    public mutating func stop() -> DriverStatus {
        guard running else { return .success }
        running = false
        regs.write32(0, op)
        var i = 0
        while i < Self.maxPipes { pipes[i] = Pipe(); i += 1 }
        i = 0
        while i < Self.maxDevices { devices[i] = Device(); i += 1 }
        guard wait(op + 4, 1, 1, 1_000_000) else { step = .halt; return fail(.timedOut, regs.read32(op + 4)) }
        release()
        step = .stopped
        return .success
    }

    mutating func capabilities(_ start: UInt64) {
        var i = 0
        while i < 2 {
            speeds[i * 16 + 1] = USBSpeed.full.rawValue; speeds[i * 16 + 2] = USBSpeed.low.rawValue
            speeds[i * 16 + 3] = USBSpeed.high.rawValue; speeds[i * 16 + 4] = USBSpeed.superSpeed.rawValue
            speeds[i * 16 + 5] = USBSpeed.superSpeedPlus.rawValue
            i += 1
        }
        var o = start, n = 0
        while o != 0 && o + 16 <= regs.apertureByteCount && n < 64 {
            n += 1
            let v = regs.read32(o)
            if v == .max { return }
            if v & 0xff == 1 {
                if v & (1 << 16) != 0 {
                    tookOver = true
                    regs.write32(v | 1 << 24, o)
                    if !wait(o, 1 << 16, 0, 1_000_000) { regs.write32((v | 1 << 24) & ~(1 << 16), o) }
                } else { regs.write32(v | 1 << 24, o) }
                // Disable firmware SMIs and acknowledge pending ones.
                regs.write32(regs.read32(o + 4) & 0x000e_1fee | 0xe000_0000, o + 4)
            } else if v & 0xff == 2 {
                let major = v >> 24, info = regs.read32(o + 8), type = regs.read32(o + 12) & 0x1f
                let first = Int(info & 0xff), count = Int((info >> 8) & 0xff)
                var p = first
                while p >= 1 && p < first + count && p <= 64 { protocols[p - 1] = UInt16(min(major, 15) | type << 8); p += 1 }
                var k = 0
                while k < Int(info >> 28) && o + 20 + UInt64(k * 4) <= regs.apertureByteCount {
                    let psi = regs.read32(o + 16 + UInt64(k * 4))
                    var kbps = UInt64(psi >> 16)
                    switch (psi >> 4) & 3 {
                    case 0: kbps /= 1000
                    case 2: kbps *= 1000
                    case 3: kbps *= 1_000_000
                    default: break
                    }
                    let s: USBSpeed = major >= 3 ? (kbps > 5_000_000 ? .superSpeedPlus : .superSpeed)
                        : kbps >= 400_000 ? .high : kbps >= 10_000 ? .full : .low
                    speeds[(major >= 3 ? 16 : 0) + Int(psi & 0xf)] = s.rawValue
                    k += 1
                }
            }
            let next = UInt64((v >> 8) & 0xff)
            if next == 0 { return }
            o += next * 4
        }
    }

    // MARK: Rings and events

    func link(_ r: Ring) {
        let l = r.base + (Self.ringTRBs - 1) * 16
        w64(l, at(r.base)); w32(l + 8, 0); w32(l + 12, 6 << 10 | 2)
    }

    /// Queues one TRB. `hold` leaves it invalid until `publish`.
    func push(_ r: inout Ring, _ param: UInt64, _ status: UInt32, _ ctl: UInt32, hold: Bool = false) {
        let t = r.base + r.next * 16
        w64(t, param); w32(t + 8, status)
        w32(t + 12, ctl | (hold ? r.cycle ^ 1 : r.cycle))
        r.next += 1
        if r.next == Self.ringTRBs - 1 {
            w32(t + 28, 6 << 10 | 2 | (ctl & 0x10) | r.cycle)
            r.next = 0; r.cycle ^= 1
        }
    }

    func publish(_ base: Int, _ i: Int) { w32(base + i * 16 + 12, r32(base + i * 16 + 12) ^ 1) }

    /// Consumes waiting events.
    public mutating func poll() {
        guard running else { return }
        var n = 0
        while n < Self.eventTRBs {
            let e = Self.eventBase + eventNext * 16
            pull(e & ~63, 64)
            let ctl = r32(e + 12)
            guard ctl & 1 == eventCycle else { break }
            regs.barrier()
            let param = UInt64(r32(e)) | UInt64(r32(e + 4)) << 32, status = r32(e + 8)
            eventNext += 1
            if eventNext == Self.eventTRBs { eventNext = 0; eventCycle ^= 1 }
            n += 1
            let slot = UInt8(ctl >> 24), code = status >> 24
            switch (ctl >> 10) & 0x3f {
            case 32: completed(slot, UInt8((ctl >> 16) & 0x1f), param, code, Int(status & 0xff_ffff))
            case 33:
                if param & ~0xf == commandAt && commandAt != 0 { commandCode = code | 0x100; commandSlot = slot }
            case 34:
                let p = Int((param >> 24) & 0xff) - 1
                if p >= 0 && p < 64 { changed |= 1 << UInt64(p) }
            case 37: lastError = code; errors += 1
            default: break
            }
        }
        if n > 0 {
            if interrupts { regs.write32(8, op + 4); regs.write32(3, runtime + 0x20) }
            regs.write64(at(Self.eventBase + eventNext * 16) | 8, runtime + 0x38)
        }
    }

    mutating func completed(_ slot: UInt8, _ dci: UInt8, _ trb: UInt64, _ code: UInt32, _ left: Int) {
        guard let i = pipe(slot, dci), pipes[i].state == 1 else { return }
        if code >= 26 && code <= 28 { return } // Stopped by a command.
        var p = pipes[i]
        let base = at(p.ring.base)
        guard trb >= base, trb < base + 1024 else { return }
        let idx = Int((trb - base) / 16), span = Self.ringTRBs - 1
        let k = (idx - p.first + span) % span
        guard k < p.count else { return }
        // The setup stage's eight bytes are not payload.
        var before = 0, j = dci == 1 ? 1 : 0
        while j < k { before += Int(r32(p.ring.base + (p.first + j) % span * 16 + 8) & 0x1ffff); j += 1 }
        let here = Int(r32(p.ring.base + idx * 16 + 8) & 0x1ffff)
        let moved = before + max(0, here - left)
        if code == 1 || code == 13 {
            if dci == 1 {
                // The data stage may report a short packet ahead of status.
                if k < p.count - 1 { p.moved = min(moved, p.length); pipes[i] = p; return }
                p.result = p.moved >= 0 ? p.moved : p.length
            } else { p.result = min(moved, p.length) }
            transfers += 1
        } else {
            lastError = code; errors += 1
            p.result = code == 6 ? USBTransferError.stall : -100 - Int(code)
            p.halted = true
        }
        if dci & 1 != 0 && dci != 1 && p.buffer.cpu.count > 0 { dma.syncForCPU(p.buffer) }
        p.state = 2
        pipes[i] = p
    }

    /// Runs a command and returns its completion code, 0 on timeout.
    mutating func command(_ type: UInt32, _ param: UInt64 = 0, slot: UInt8 = 0, dci: UInt8 = 0, extra: UInt32 = 0) -> UInt32 {
        guard running, !dead else { return 0 }
        commandAt = at(commands.base + commands.next * 16); commandCode = 0
        var r = commands
        push(&r, param, 0, type << 10 | UInt32(dci) << 16 | UInt32(slot) << 24 | extra)
        commands = r
        out(Self.commandBase, 1024)
        regs.barrier()
        regs.write32(0, bells)
        var c = clock
        let ok = c.wait(microseconds: timeoutMicroseconds) { poll(); return commandCode != 0 }
        clock = c; commandAt = 0
        guard ok else {
            // A stuck command ring cannot be trusted again.
            dead = true; lastError = 0xdead_0000 | type; errors += 1
            return 0
        }
        let code = commandCode & 0xff
        if code != 1 { lastError = code; errors += 1 }
        return code
    }

    // MARK: Ports

    func portReg(_ p: Int) -> UInt64 { op + 0x400 + UInt64(p) * 16 }
    /// Drops bits that act when written as one.
    func neutral(_ v: UInt32) -> UInt32 { v & 0x4e00_ffe9 }
    func valid(_ p: Int) -> Bool { running && p >= 0 && p < portCount }
    func isUSB3(_ p: Int) -> Bool { p < 64 && protocols[p] & 0xf >= 3 }
    public func isSuperSpeedPort(_ port: Int) -> Bool { valid(port) && isUSB3(port) }

    func speed(_ p: Int, _ v: UInt32) -> USBSpeed {
        USBSpeed(rawValue: speeds[(isUSB3(p) ? 16 : 0) + Int((v >> 10) & 0xf)]) ?? .unknown
    }

    public mutating func isConnected(_ port: Int) -> Bool { valid(port) && regs.read32(portReg(port)) & 1 != 0 }

    /// Speed of the attached device. A USB 2 port reports `.unknown` until
    /// it has been reset.
    public mutating func portSpeed(_ port: Int) -> USBSpeed {
        guard valid(port) else { return .unknown }
        let v = regs.read32(portReg(port))
        return v & 1 != 0 && v != .max ? speed(port, v) : .unknown
    }

    /// The next port whose connection changed since the last call.
    public mutating func changedPort() -> Int? {
        guard running else { return nil }
        poll()
        var p = 0
        while p < portCount {
            let v = regs.read32(portReg(p))
            let seen = p < 64 && changed & (1 << UInt64(p)) != 0
            if p < 64 { changed &= ~(1 << UInt64(p)) }
            if v != .max && v & (1 << 17) != 0 {
                regs.write32(neutral(v) | (v & 0x00fe_0000), portReg(p))
                return p
            }
            if seen && v & 1 == 0 { return p }
            p += 1
        }
        return nil
    }

    public mutating func resetPort(_ port: Int) -> DriverStatus {
        guard running else { return .notReady }
        guard port >= 0, port < portCount else { return .invalidArgument }
        let o = portReg(port)
        var v = regs.read32(o)
        let pls = (v >> 5) & 0xf
        let usb3 = isUSB3(port) || ((v >> 10) & 0xf >= 4 && (port >= 64 || protocols[port] == 0))
        let stuck = usb3 && (pls == 6 || pls == 10 || v & (1 << 24) != 0)
        guard v & 1 != 0 || stuck else { return .notReady }
        regs.write32(neutral(v) | (v & 0x00fe_0000), o)
        if usb3 && !stuck {
            // SuperSpeed links train by themselves.
            if wait(o, 2, 2, 200_000) { return .success }
            v = regs.read32(o)
        }
        regs.write32(neutral(v) | (stuck ? 1 << 31 : 1 << 4), o)
        guard wait(o, 1 << 21, 1 << 21, 800_000) else { lastError = regs.read32(o); return .timedOut }
        v = regs.read32(o)
        regs.write32(neutral(v) | (v & 0x00fe_0000), o)
        guard v & 3 == 3 else { lastError = v; return .fault }
        clock.delay(microseconds: 20_000) // Reset recovery.
        return .success
    }

    // MARK: Devices

    func device(_ slot: UInt8) -> Int? {
        guard slot != 0 else { return nil }
        var i = 0
        while i < Self.maxDevices { if devices[i].slot == slot { return i }; i += 1 }
        return nil
    }

    func pipe(_ slot: UInt8, _ dci: UInt8) -> Int? {
        guard slot != 0 else { return nil }
        var i = 0
        while i < Self.maxPipes { if pipes[i].slot == slot && pipes[i].dci == dci { return i }; i += 1 }
        return nil
    }

    func freePipe() -> Int? {
        var i = 0
        while i < Self.maxPipes { if pipes[i].slot == 0 { return i }; i += 1 }
        return nil
    }

    func dci(_ a: UInt8) -> UInt8? {
        guard a & 0x70 == 0, a & 0xf != 0 else { return nil }
        return (a & 0xf) << 1 | a >> 7
    }

    func context(_ d: Int) -> Int { Self.contextBase + d * 2048 }
    func input(_ i: Int) -> Int { Self.inputBase + (i + 1) * contextBytes }

    func clearInput(add: UInt32, drop: UInt32 = 0) {
        Bytes.zero(Bytes.part(mem.cpu, Self.inputBase, 4096))
        w32(Self.inputBase, drop); w32(Self.inputBase + 4, add)
    }

    mutating func newPipe(_ i: Int, _ slot: UInt8, _ dci: UInt8, _ maxPacket: UInt16) {
        var p = Pipe()
        p.slot = slot; p.dci = dci; p.maxPacket = maxPacket
        p.ring = Ring(base: Self.pipeBase + i * 1024)
        Bytes.zero(Bytes.part(mem.cpu, p.ring.base, 1024))
        link(p.ring)
        out(p.ring.base, 1024)
        pipes[i] = p
    }

    func endpointContext(_ i: Int, type: UInt32, interval: UInt32, average: UInt32, esit: UInt32) {
        let p = pipes[i], c = input(Int(p.dci))
        w32(c, interval << 16)
        w32(c + 4, 3 << 1 | type << 3 | UInt32(p.maxPacket) << 16)
        w64(c + 8, at(p.ring.base) | 1)
        w32(c + 16, average | esit << 16)
    }

    mutating func note(_ s: XHCIStep, _ code: UInt32) { failedStep = s; if code != 0 { lastError = code } }

    public mutating func attach(port: Int) -> UInt8? {
        guard valid(port), !dead else { return nil }
        let v = regs.read32(portReg(port))
        guard v & 3 == 3 else { return nil }
        let sp = speed(port, v)
        guard sp != .unknown else { return nil }
        var d = -1, i = 0
        while i < Self.maxDevices {
            if devices[i].slot != 0 && Int(devices[i].port) == port { return nil }
            if devices[i].slot == 0 && d < 0 { d = i }
            i += 1
        }
        guard d >= 0, let e = freePipe() else { note(.enableSlot, 9); return nil }
        let type = port < 64 ? UInt32(protocols[port] >> 8) : 0
        var code = command(9, extra: type << 16)
        guard code == 1 else { note(.enableSlot, code); return nil }
        let slot = commandSlot
        guard slot != 0, Int(slot) <= slots, device(slot) == nil else { note(.enableSlot, 0xff); return nil }
        let id = UInt8((v >> 10) & 0xf)
        devices[d] = Device(slot: slot, port: UInt8(port), speedID: id, speed: sp)
        let ctx = context(d)
        Bytes.zero(Bytes.part(mem.cpu, ctx, 2048))
        out(ctx, 2048)
        w64(Self.tableBase + Int(slot) * 8, at(ctx))
        out(Self.tableBase, 512)

        let mps: UInt16 = sp == .low || sp == .full ? 8 : sp == .high ? 64 : 512
        newPipe(e, slot, 1, mps)
        clearInput(add: 3)
        w32(input(0), UInt32(id) << 20 | 1 << 27)
        w32(input(0) + 4, UInt32(port + 1) << 16)
        endpointContext(e, type: 4, interval: 0, average: 8, esit: 0)
        out(Self.inputBase, 4096)
        code = command(11, at(Self.inputBase), slot: slot)
        guard code == 1 else { note(.address, code); detach(slot: slot); return nil }
        clock.delay(microseconds: 10_000)

        if sp == .full {
            // Only full-speed devices choose their control packet size.
            let b = part(Self.bounceBase + 2048, 8).cpu
            guard control(slot: slot, USBSetup(0x80, 6, 0x100, 0, 8), b) == 8 else { note(.evaluate, 0); detach(slot: slot); return nil }
            let m = UInt16(b[7])
            guard m == 8 || m == 16 || m == 32 || m == 64 else { note(.evaluate, UInt32(m)); detach(slot: slot); return nil }
            if m != 8 {
                clearInput(add: 2)
                endpointContext(e, type: 4, interval: 0, average: 8, esit: 0)
                w32(input(1) + 4, 3 << 1 | 4 << 3 | UInt32(m) << 16)
                out(Self.inputBase, 4096)
                code = command(13, at(Self.inputBase), slot: slot)
                guard code == 1 else { note(.evaluate, code); detach(slot: slot); return nil }
                pipes[e].maxPacket = m
            }
        }
        return slot
    }

    public func deviceSpeed(slot: UInt8) -> USBSpeed { device(slot).map { devices[$0].speed } ?? .unknown }

    public mutating func detach(slot: UInt8) {
        guard let d = device(slot) else { return }
        let code = command(10, slot: slot)
        // Without confirmation the controller may still use this memory.
        guard code == 1 || code == 11 else { return }
        w64(Self.tableBase + Int(slot) * 8, 0)
        out(Self.tableBase, 512)
        var i = 0
        while i < Self.maxPipes { if pipes[i].slot == slot { pipes[i] = Pipe() }; i += 1 }
        devices[d] = Device()
    }

    public mutating func configure(slot: UInt8, _ ep: USBEndpointDescriptor) -> DriverStatus {
        guard let d = device(slot) else { return .notReady }
        guard let n = dci(ep.address), ep.maxPacket > 0, ep.maxPacket <= 1024 else { return .invalidArgument }
        guard ep.transferType >= 2 else { return .unsupported }
        guard pipe(slot, n) == nil else { return .busy }
        guard let i = freePipe() else { return .exhausted }
        let sp = devices[d].speed
        var interval: UInt32 = 0
        if ep.transferType == 3 {
            if sp == .low || sp == .full {
                let frames = Int(max(ep.interval, 1)) * 8
                interval = UInt32(min(10, max(3, 63 - frames.leadingZeroBitCount)))
            } else { interval = UInt32(min(16, max(1, ep.interval)) - 1) }
        }
        newPipe(i, slot, n, ep.maxPacket)
        let ctx = context(d)
        pull(ctx, 64)
        clearInput(add: 1 | 1 << UInt32(n))
        let last = max(r32(ctx) >> 27, UInt32(n))
        w32(input(0), r32(ctx) & 0x07ff_ffff | last << 27)
        w32(input(0) + 4, r32(ctx + 4)); w32(input(0) + 8, r32(ctx + 8))
        let periodic = ep.transferType == 3
        endpointContext(i, type: UInt32(ep.transferType) + (ep.isIn ? 4 : 0), interval: interval,
                        average: periodic ? UInt32(ep.maxPacket) : 3072, esit: periodic ? UInt32(ep.maxPacket) : 0)
        out(Self.inputBase, 4096)
        let code = command(12, at(Self.inputBase), slot: slot)
        guard code == 1 else {
            note(.configure, code)
            if code != 0 { pipes[i] = Pipe() }
            return code == 0 ? .timedOut : code == 7 || code == 8 ? .exhausted : .fault
        }
        return .success
    }

    // MARK: Transfers

    mutating func ring(_ i: Int) {
        out(pipes[i].ring.base, 1024)
        regs.barrier()
        regs.write32(UInt32(pipes[i].dci), bells + UInt64(pipes[i].slot) * 4)
    }

    /// Brings a halted or running endpoint back to an empty, stopped ring.
    mutating func recover(_ i: Int) -> Bool {
        let p = pipes[i]
        var code: UInt32 = 19
        if p.halted { code = command(14, slot: p.slot, dci: p.dci) }
        if code == 19 { code = command(15, slot: p.slot, dci: p.dci) }
        if code == 19 && !p.halted { code = command(14, slot: p.slot, dci: p.dci) }
        guard code == 1 || code == 19 else { return false }
        let target = at(p.ring.base + p.ring.next * 16) | UInt64(p.ring.cycle)
        code = command(16, target, slot: p.slot, dci: p.dci)
        guard code == 1 else { return false }
        pipes[i].halted = false
        return true
    }

    public mutating func control(slot: UInt8, _ s: USBSetup, _ data: UnsafeMutableRawBufferPointer) -> Int? {
        let n = Int(s.length)
        guard running, !dead, n <= data.count, n <= 2048, let i = pipe(slot, 1) else { return nil }
        if pipes[i].halted && !recover(i) { return nil }
        let b = part(Self.bounceBase, 2048)
        if n > 0 {
            if !s.toHost { _ = Bytes.move(Bytes.part(Bytes.frozen(data), 0, n), into: b.cpu) }
            dma.syncForDevice(b)
        }
        var p = pipes[i]
        p.first = p.ring.next; p.count = n > 0 ? 3 : 2; p.length = n; p.moved = -1; p.state = 1
        let word = UInt64(s.requestType) | UInt64(s.request) << 8 | UInt64(s.value) << 16 | UInt64(s.index) << 32 | UInt64(s.length) << 48
        let kind: UInt32 = version >= 0x100 && n > 0 ? (s.toHost ? 3 : 2) << 16 : 0
        push(&p.ring, word, 8, 2 << 10 | 0x40 | kind, hold: true)
        if n > 0 { push(&p.ring, b.device, UInt32(n), 3 << 10 | (s.toHost ? 1 << 16 | 4 : 0)) }
        push(&p.ring, 0, 0, 4 << 10 | 0x20 | (n > 0 && s.toHost ? 0 : 1 << 16))
        publish(p.ring.base, p.first)
        pipes[i] = p
        ring(i)
        var c = clock
        let ok = c.wait(microseconds: timeoutMicroseconds) { poll(); return pipes[i].state == 2 }
        clock = c
        let result = pipes[i].result
        pipes[i].state = 0
        guard ok else { lastError = 0xc0de; errors += 1; _ = recover(i); return nil }
        guard result >= 0 else { _ = recover(i); return nil }
        if n > 0 && s.toHost {
            dma.syncForCPU(b)
            _ = Bytes.move(Bytes.frozen(b.cpu, result), into: data)
        }
        return result
    }

    public mutating func transfer(slot: UInt8, endpoint: UInt8, _ buffer: DMABuffer) -> UInt64? {
        let n = buffer.cpu.count
        guard running, !dead, n <= Self.maxTransfer, let c = dci(endpoint), let i = pipe(slot, c), pipes[i].state == 0 else { return nil }
        guard wide || buffer.device &+ UInt64(n) <= 1 << 32 else { return nil }
        if pipes[i].halted && !recover(i) { return nil }
        var p = pipes[i]
        let mps = Int(p.maxPacket), packets = (n + mps - 1) / mps
        let isIn = c & 1 != 0
        p.first = p.ring.next; p.count = 0; p.length = n; p.moved = -1; p.state = 1; p.buffer = buffer
        serial += 1
        p.cookie = serial << 8 | UInt64(i)
        var done = 0
        repeat {
            let a = buffer.device &+ UInt64(done)
            // No TRB may cross a 64 KiB boundary.
            let k = min(n - done, 0x10000 - Int(a & 0xffff))
            let last = done + k == n
            var td: UInt32 = 0
            if !last { td = UInt32(min(31, version >= 0x100 ? packets - (done + k) / mps : (n - done - k) >> 10)) }
            push(&p.ring, a, UInt32(k) | td << 17, 1 << 10 | (isIn ? 4 : 0) | (last ? 0x20 : 0x10), hold: p.count == 0)
            p.count += 1; done += k
        } while done < n
        publish(p.ring.base, p.first)
        pipes[i] = p
        if n > 0 { dma.syncForDevice(buffer) }
        ring(i)
        return p.cookie
    }

    func find(_ cookie: UInt64) -> Int? {
        let i = Int(cookie & 0xff)
        return i < Self.maxPipes && pipes[i].slot != 0 && pipes[i].cookie == cookie && pipes[i].state != 0 ? i : nil
    }

    public mutating func completion(_ cookie: UInt64) -> Int? {
        poll()
        guard let i = find(cookie) else { return USBTransferError.gone }
        guard pipes[i].state == 2 else { return nil }
        let r = pipes[i].result
        pipes[i].state = 0; pipes[i].cookie = 0
        pipes[i].buffer = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
        if r < 0 { _ = recover(i) }
        return r
    }

    public mutating func cancel(_ cookie: UInt64) -> DriverStatus {
        poll()
        guard let i = find(cookie) else { return .invalidArgument }
        if pipes[i].state == 1 || pipes[i].halted {
            pipes[i].state = 3
            guard recover(i) else { return .fault }
        }
        pipes[i].state = 0; pipes[i].cookie = 0
        pipes[i].buffer = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
        return .success
    }

    public mutating func clearHalt(slot: UInt8, endpoint: UInt8) -> DriverStatus {
        guard let c = dci(endpoint), let i = pipe(slot, c) else { return .notReady }
        if pipes[i].halted && !recover(i) { return .fault }
        return control(slot: slot, USBSetup(0x02, 1, 0, UInt16(endpoint), 0), Bytes.emptyMutable) != nil ? .success : .fault
    }

    public mutating func describe(_ w: inout TextWriter) {
        w.text("xhci"); w.kv("step", Int(step.rawValue)); w.kv("ver", hex: UInt64(version))
        w.kv("ports", portCount); w.kv("ctx", contextBytes); w.kv("pads", scratchpads)
        if tookOver { w.kv("takeover", 1) }
        if failedStep != .idle { w.kv("failed", Int(failedStep.rawValue)) }
        if lastError != 0 { w.kv("err", hex: UInt64(lastError)) }
        if running {
            w.kv("sts", hex: UInt64(regs.read32(op + 4)))
            var p = 0
            while p < min(portCount, 8) { w.kv("port", hex: UInt64(regs.read32(portReg(p)))); p += 1 }
        }
        w.kv("xfers", transfers); w.kv("errors", errors)
        w.byte(10)
    }
}
