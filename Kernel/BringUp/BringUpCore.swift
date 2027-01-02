import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("arch_handoff_sync_tables") private func syncTables()
@_silgen_name("arch_handoff_flush") private func flushCache(_ address: UInt64, _ length: UInt64)
@_silgen_name("arch_handoff_load") private func loadWord(_ address: UInt64) -> UInt64
@_silgen_name("arch_handoff_store") private func storeWord(_ address: UInt64, _ value: UInt64)

struct BringUpRegisters: RegisterAccess {
    var base: UInt64 = 0
    var apertureByteCount: UInt64 = 0

    init() {}
    init(_ r: MMIORange) { base = r.base; apertureByteCount = r.length }

    func read32(_ offset: UInt64) -> UInt32 {
        offset < apertureByteCount ? MMIO.load32(at: UInt(base + offset)) : 0
    }
    func write32(_ value: UInt32, _ offset: UInt64) {
        if offset < apertureByteCount { MMIO.store32(value, at: UInt(base + offset)) }
    }
    func barrier() { AArch64.synchronizeData() }
    func relax() { AArch64.spinHint() }
}

/// Registers saved by the exception veneer in Handoff.S.
struct BringUpFrame {
    let w: UnsafeMutablePointer<UInt64>
    var slot: UInt64 { w[0xf8 / 8] }
    var pc: UInt64 { w[0x100 / 8] }
    var status: UInt64 { w[0x108 / 8] }
    var esr: UInt64 { w[0x110 / 8] }
    var far: UInt64 { w[0x118 / 8] }
    var fromUser: Bool { slot >= 8 }
}

/// One CPU. Words that other CPUs read live in `shared`.
struct BringUpCPU {
    enum Word: UInt64 { case state, ticks, signals, stray, esr, pc, far }

    static var off: UInt64 { 0 }
    static var starting: UInt64 { 1 }
    static var online: UInt64 { 2 }
    static var failed: UInt64 { 3 }
    static var stopped: UInt64 { 4 }

    var info = CoreCPU()
    var shared: UInt64 = 0
    var launch: UInt64 = 0
    var midr: UInt64 = 0
    var mpidr: UInt64 = 0
    var entryLevel: UInt64 = 0
    var deadline: UInt64 = 0
    var problem: UInt64 = 0
    var startStatus: Int32 = 0
    var started = false
    var redistributor = BringUpRedistributor(BringUpRegisters())

    subscript(_ k: Word) -> UInt64 {
        get { loadWord(shared + k.rawValue * 8) }
        nonmutating set { storeWord(shared + k.rawValue * 8, newValue) }
    }
}

typealias CoreGIC = BringUpGIC<BringUpRegisters>
typealias CoreWatchdog = BringUpWatchdog<BringUpRegisters>

struct BringUpCoreState {
    var map: BringUpMap
    var memory: BringUpMemory
    var platform = CorePlatform()
    var cpus: UnsafeMutablePointer<BringUpCPU>
    var cpuCount = 0
    var gic: CoreGIC?
    var watchdog: CoreWatchdog?
    var interfaceUp = false
    var bark: UInt32 = 0
    var probe: UInt32 = 0
    var probed = false
    var timer: UInt32 = 0
    var useVirtual = false
    var period: UInt64 = 0
    var hertz: UInt64 = 0
    var inHandler = false
    var tornDown = false
    var stuck = false
    var user = BringUpUserThread(id: 1)
    var userRunning = false
    var userDeadline: UInt64 = 0
    var random = SecureRandomGenerator()
    var devices: UnsafeMutablePointer<BringUpDevices>?
    var drivers: UnsafeMutablePointer<BringUpDriverState>?
}

/// Memory, interrupts, other CPUs, and an EL0 thread for the bring-up path.
struct BringUpCore {
    static var capacity: Int { 32 }
    static var signal: UInt32 { 1 }
    static var wantedTicks: UInt64 { 10 }

    // The main kernel's software framebuffer is idle on this path.
    static var base: UInt64 { AArch64.framebufferAddress }
    static var control: UInt64 { base + 0x3000 }          // stop flag, then saved interface
    static var interface: UInt64 { base + 0x3040 }
    static var sharedWords: UInt64 { base + 0xc000 }
    static var launchLines: UInt64 { base + 0xd000 }
    static var stackSize: UInt64 { 0x8000 }
    static func stackTop(_ i: Int) -> UInt64 { base + 0xa_0000 + UInt64(i + 1) * stackSize }

    let s: UnsafeMutablePointer<BringUpCoreState>
    var host: BringUp { BringUp(shared: BringUp.storage) }

    static var storage: UnsafeMutablePointer<BringUpCoreState> {
        UnsafeMutablePointer(bitPattern: UInt(base))!
    }
    static func at<T>(_ offset: UInt64, _: T.Type) -> UnsafeMutablePointer<T> {
        UnsafeMutablePointer(bitPattern: UInt(base + offset))!
    }

    static func create(_ map: BringUpMap) -> BringUpCore {
        var m = map
        // Each region below must fit the space reserved for it.
        precondition(MemoryLayout<BringUpCoreState>.size <= 0x3000
            && MemoryLayout<BringUpCPU>.stride * capacity <= 0x8000
            && MemoryLayout<CoreCPU>.stride * capacity <= 0x1000)
        m.extend(with: at(0x2_0000, UInt64.self), count: 128)
        let runs = UnsafeMutableBufferPointer(start: at(0x1_0000, MMIORange.self), count: 4096)
        BringUp.words(control)[0] = 0
        storage.initialize(to: BringUpCoreState(map: m, memory: BringUpMemory(storage: runs),
                                                cpus: at(0x4000, BringUpCPU.self)))
        return BringUpCore(s: storage)
    }

    func cpu(_ i: Int) -> UnsafeMutablePointer<BringUpCPU> { s.pointee.cpus + i }

    func remember(_ offset: Int, _ value: UInt64) {
        let a = host.state + UInt64(offset)
        BringUp.words(a)[0] = value
        // The escape path and new CPUs read this with caches off.
        flushCache(a, 8)
    }

    func mapDevice(_ r: MMIORange) -> BringUpRegisters? {
        guard s.pointee.map.map(r, .device) else { return nil }
        syncTables()
        return BringUpRegisters(r)
    }

    func ticks(ms: UInt64) -> UInt64 { s.pointee.hertz / 1000 * ms }

    func wait(ms: UInt64, _ done: () -> Bool) -> Bool {
        let end = AArch64.counterValue &+ ticks(ms: ms)
        while !done() {
            if AArch64.counterValue > end { return done() }
            AArch64.spinHint()
        }
        return true
    }

    func service() { _ = s.pointee.watchdog?.service() }

    func fail(_ text: StaticString) -> Never { host.panic(text) }

    // MARK: Stages

    func run(tree: DeviceTreeInventory?, memory: EFIMemoryMap?) {
        let plan = host.plan
        s.pointee.hertz = AArch64.counterFrequency
        guard s.pointee.hertz >= 1000 else { fail("SWIFTOS:PANIC:COUNTER") }
        s.pointee.period = s.pointee.hertz / 500

        let found = UnsafeMutableBufferPointer(start: Self.at(0xe000, CoreCPU.self), count: Self.capacity)
        let p = CorePlatform(tree: tree, boot: AArch64.multiprocessorAffinity, cpus: found)
        s.pointee.platform = p
        s.pointee.cpuCount = p.cpuCount
        var i = 0
        while i < p.cpuCount {
            var c = BringUpCPU()
            c.info = found[i]
            c.shared = Self.sharedWords + UInt64(i) * 64
            c.launch = Self.launchLines + UInt64(i) * 64
            var k = 0
            while k < 8 { BringUp.words(c.shared)[k] = 0; BringUp.words(c.launch)[k] = 0; k += 1 }
            cpu(i).initialize(to: c)
            i += 1
        }
        cpu(0).pointee.midr = AArch64Identification.midr
        cpu(0).pointee.mpidr = AArch64.multiprocessorAffinity
        cpu(0).pointee.entryLevel = host.record.exceptionLevel
        cpu(0).pointee[.state] = BringUpCPU.online

        startWatchdog()
        seedEntropy()
        startMemory(tree: tree, memory: memory)
        service()
        if plan.runs(.interrupts) { startStages(tree: tree) }
        if plan.hang != .none { hang(plan.hang) }
    }

    func startStages(tree: DeviceTreeInventory?) {
        let plan = host.plan, p = s.pointee.platform
        guard p.distributor.isValid, p.redistributors.isValid,
              p.physicalTimer.domain == .system || p.virtualTimer.domain == .system
        else {
            host.say("SWIFTOS:IRQ=skipped (needs a GICv3 and timer in the device tree)")
            return
        }
        startInterrupts()
        service()
        guard plan.runs(.smp) else { return }
        startCPUs()
        service()
        guard plan.runs(.devices) else { return }
        // Runs before the EL0 address space takes the spare page tables.
        if let tree { startDevices(tree) }
        if let d = s.pointee.devices { startDrivers(d) }
        service()
        guard plan.runs(.user) else { return }
        startUser()
        service()
    }

    // MARK: Watchdog

    func startWatchdog() {
        let p = s.pointee.platform, plan = host.plan
        guard plan.watchdog > 0 else { host.say("SWIFTOS:WATCHDOG=off"); return }
        guard p.watchdog.isValid else { host.say("SWIFTOS:WATCHDOG=none"); return }
        guard let r = mapDevice(p.watchdog), var w = CoreWatchdog(registers: r, hertz: p.watchdogHertz) else {
            host.say("SWIFTOS:WARN watchdog unusable")
            return
        }
        let limit = UInt64(w.maximumTimeoutSeconds)
        let bark = min(plan.watchdog, limit - 1)
        let bite = min(bark + max(bark, 5), limit)
        let inherited = w.wasEnabled()
        remember(0xe0, p.watchdog.base + CoreWatchdog.enableRegister)
        guard w.arm(bark: bark, bite: bite) == .success else {
            _ = w.stop()
            remember(0xe0, 0)
            host.say("SWIFTOS:WARN watchdog did not start")
            return
        }
        s.pointee.watchdog = w
        let before = w.counter()
        _ = wait(ms: 20) { false }
        let moved = UInt64(w.counter() &- before) * 50
        host.emit { o in
            o.text("SWIFTOS:WATCHDOG="); o.hex(p.watchdog.base)
            o.text(" bark="); o.decimal(bark); o.text("s bite="); o.decimal(bite)
            o.text("s irq="); o.decimal(UInt64(p.watchdogInterrupt.number))
            o.text(" clock="); o.decimal(p.watchdogHertz); o.text("Hz measured="); o.decimal(moved); o.text("Hz")
            if inherited { o.text(" inherited") }
            o.byte(10)
        }
    }

    func hang(_ kind: BringUpHang) -> Never {
        guard s.pointee.watchdog != nil else { fail("SWIFTOS:PANIC:NO_WATCHDOG") }
        if kind == .bark && s.pointee.bark == 0 { fail("SWIFTOS:PANIC:NO_BARK") }
        host.say(kind == .bark ? "SWIFTOS:HANG_TEST bark" : "SWIFTOS:HANG_TEST bite")
        service()
        if kind == .bite { AArch64.disableIRQs() }
        // Outlasts the bite, so returning means the watchdog failed.
        _ = wait(ms: 60_000) { false }
        fail("SWIFTOS:PANIC:WATCHDOG_SILENT")
    }

    // MARK: Entropy

    func seed<S: EntropySource>(_ source: inout S) -> Bool {
        var health = EntropyHealthMonitor()
        let scratch = UnsafeMutableRawBufferPointer(start: BringUp.pointer(Self.base + 0x3800), count: 512)
        return s.pointee.random.seed(from: &source, health: &health, scratch: scratch, byteCount: 512) == .success
    }

    func seedEntropy() {
        var name: StaticString = "none"
        if var r = AArch64RandomSource(), seed(&r) {
            name = "rndr"
        } else if host.psci != .none,
                  var t = SMCCCTRNG(conduit: AArch64SMCCCConduit(useHypervisorCall: host.psci == .hvc)), seed(&t) {
            name = "smccc"
        }
        guard s.pointee.random.isSeeded else { host.say("SWIFTOS:ENTROPY=none"); return }
        guard let a = s.pointee.random.nextUInt64(), let b = s.pointee.random.nextUInt64(), a != b else {
            fail("SWIFTOS:PANIC:ENTROPY")
        }
        let bits = UInt64(s.pointee.random.creditedBits)
        let label = name
        host.emit { o in o.text("SWIFTOS:ENTROPY="); o.text(label); o.text(" bits="); o.decimal(bits); o.byte(10) }
    }

    // MARK: Memory

    func startMemory(tree: DeviceTreeInventory?, memory: EFIMemoryMap?) {
        guard let memory else { host.say("SWIFTOS:RAM=none"); return }
        s.pointee.memory.adopt(memory, record: host.record, tree: tree)
        // Metadata for the coprocessors that drivers may start.
        if host.plan.drivers.count > 0 || host.plan.installed { s.pointee.memory.detach(256 << 10) }
        var unmapped: UInt64 = 0
        var i = 0
        while i < s.pointee.memory.count {
            let r = s.pointee.memory.runs[i]
            if s.pointee.map.map(r, .memory) { i += 1 }
            else { unmapped += r.length; s.pointee.memory.exclude(r) }
        }
        syncTables()
        let total = s.pointee.memory.free, runs = s.pointee.memory.count
        let largest = s.pointee.memory.largest, tables = s.pointee.map.tableCount
        let lost = unmapped + s.pointee.memory.dropped
        host.emit { o in
            o.text("SWIFTOS:RAM free="); o.decimal(total >> 20); o.text("MiB runs="); o.decimal(UInt64(runs))
            o.text(" largest="); o.span(largest); o.text(" tables="); o.decimal(UInt64(tables))
            if lost > 0 { o.text(" lost="); o.hex(lost) }
            o.byte(10)
        }
        guard total > 0 else { fail("SWIFTOS:PANIC:NO_RAM") }

        // Touch the lowest and highest free pages, then give them back.
        let top = s.pointee.memory.runs[runs - 1]
        let high = MMIORange(base: top.base + top.length - 4096, length: 4096)
        s.pointee.memory.exclude(high)
        guard let low = s.pointee.memory.allocate(8192) else { fail("SWIFTOS:PANIC:RAM_ALLOC") }
        check(low)
        check(high)
        guard s.pointee.memory.release(low), s.pointee.memory.release(high),
              s.pointee.memory.free == total, s.pointee.memory.count == runs
        else { fail("SWIFTOS:PANIC:RAM_FREE") }
        host.emit { o in o.text("SWIFTOS:RAM_OK low="); o.hex(low.base); o.text(" high="); o.hex(high.base); o.byte(10) }
    }

    func check(_ r: MMIORange) {
        let w = BringUp.words(r.base)
        let n = Int(r.length / 8)
        var i = 0
        while i < n { w[i] = (r.base + UInt64(i) * 8) ^ 0x5a5a_a5a5_5a5a_a5a5; i += 1 }
        flushCache(r.base, r.length)
        i = 0
        while i < n {
            if w[i] != (r.base + UInt64(i) * 8) ^ 0x5a5a_a5a5_5a5a_a5a5 { fail("SWIFTOS:PANIC:RAM_CHECK") }
            i += 1
        }
        flushCache(r.base, r.length)
    }
}
