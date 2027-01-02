import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("arch_handoff_sync_tables") private func syncTables()
@_silgen_name("arch_handoff_flush") private func flushCache(_ address: UInt64, _ length: UInt64)

typealias DriverHook = @convention(c) (UnsafeMutableRawPointer) -> Void
typealias DriverStop = @convention(c) (UnsafeMutableRawPointer) -> Bool

/// A started driver. `stop` returns false when the hardware cannot be
/// handed to the next kernel safely.
struct RunningDriver {
    var name: StaticString
    var context: UnsafeMutableRawPointer
    var poll: DriverHook
    var stop: DriverStop
}

/// Time for drivers. Waits keep the watchdog fed until the budget for the
/// current step runs out, so a driver that never returns still trips it.
struct BringUpDriverClock: DriverClock {
    let ticksPerSecond = AArch64.counterFrequency
    func now() -> UInt64 { AArch64.counterValue }
    func relax() {
        if let me = BringUpDrivers.current { me.feed(); me.pumpConsole() }
        AArch64.spinHint()
    }
}

/// Firmware from the archive passed as the initial RAM disk, then from
/// directories on the USB drive.
struct BringUpFirmware: FirmwareStore {
    var archive: FirmwareArchive?
    var saved: CoreFileFirmware?
    var drive: CoreFileFirmware?
    func image(_ path: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
        archive?.image(path) ?? saved?.image(path) ?? drive?.image(path)
    }
}

struct BringUpRandom: RandomSource {
    func fill(_ output: UnsafeMutableRawBufferPointer) -> DriverStatus {
        BringUpCore.storage.pointee.random.fill(output)
    }
}

/// Identity-mapped device memory.
struct BringUpDeviceDMA: DeviceDMA {
    var limit: UInt64 = 1 << 32
    var coherent = false

    func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        guard bytes > 0, alignment > 0, alignment & (alignment - 1) == 0,
              let b = BringUpDMA().allocate(bytes: UInt64(bytes), alignment: UInt64(alignment), below: limit) else { return nil }
        syncForDevice(b)
        return b
    }
    func free(_ b: DMABuffer) {
        BringUpDMA().free(DMABuffer(cpu: UnsafeMutableRawBufferPointer(start: b.cpu.baseAddress,
                                                                       count: Bytes.alignUp(b.cpu.count, 4096)),
                                    physical: b.physical))
    }
    func syncForDevice(_ b: DMABuffer) {
        if coherent { AArch64.synchronizeData() } else { flushCache(b.physical, b.length) }
    }
    func syncForCPU(_ b: DMABuffer) { syncForDevice(b) }
}

/// State shared by the drivers that `start=` selects.
struct BringUpDriverState {
    var devices: UnsafeMutablePointer<BringUpDevices>
    var arena: StorageArena
    var firmware: BringUpFirmware
    var running: FixedList<RunningDriver>
    var started = 0
    var failed = 0
    var recognized = 0
    var lastFed: UInt64 = 0
    var budgetEnd: UInt64 = 0
    /// Set while hardware is in a state only a reset undoes.
    var touched = false
    var needsReset = false
    var finished = false
    var rescuing = false
    var rescued = false
    var tracing = false
    var shared = BringUpShared()
    var linkWatch = BringUpLinkWatch()
}

struct BringUpDrivers {
    let d: UnsafeMutablePointer<BringUpDriverState>

    static var current: BringUpDrivers? { BringUpCore.storage.pointee.drivers.map { BringUpDrivers(d: $0) } }

    var core: BringUpCore { BringUpCore(s: BringUpCore.storage) }
    var machine: Machine { d.pointee.devices.pointee.machine }
    var tree: DeviceTreeIndex { d.pointee.devices.pointee.tree }
    var firmware: BringUpFirmware { d.pointee.firmware }
    var clock: BringUpDriverClock { BringUpDriverClock() }

    // MARK: Services

    func bytes(_ n: Int, alignment: Int = 16) -> UnsafeMutableRawBufferPointer {
        d.pointee.arena.bytes(n, alignment: alignment)
    }
    func table<T>(_ t: T.Type, _ n: Int) -> UnsafeMutableBufferPointer<T> { d.pointee.arena.table(t, n) }
    func place<T>(_ v: T) -> UnsafeMutablePointer<T>? { d.pointee.arena.place(v) }
    func withArena<R>(_ body: (inout StorageArena) -> R) -> R {
        var a = d.pointee.arena
        let r = body(&a)
        d.pointee.arena = a
        return r
    }

    func feed() {
        let now = AArch64.counterValue
        guard now < d.pointee.budgetEnd, now &- d.pointee.lastFed > core.s.pointee.hertz else { return }
        d.pointee.lastFed = now
        core.service()
    }

    func allow(seconds: UInt64) {
        core.service()
        d.pointee.lastFed = AArch64.counterValue
        d.pointee.budgetEnd = AArch64.counterValue &+ core.s.pointee.hertz * seconds
    }

    func delay(ms: UInt64) { var c = clock; c.delay(microseconds: ms * 1000) }
    func wait(ms: UInt64, _ done: () -> Bool) -> Bool { var c = clock; return c.wait(microseconds: ms * 1000, until: done) }

    func report(_ name: StaticString, _ body: (inout TextWriter) -> Void) { core.report(name, body) }

    /// A log line whose tag the driver writes itself.
    func line(quiet: Bool = false, _ body: (inout TextWriter) -> Void) {
        core.host.emit(quiet: quiet) { w in w.text("SWIFTOS:"); body(&w); w.byte(10) }
    }

    func now() -> UInt64 { AArch64.counterValue / (core.s.pointee.hertz / 1_000_000) }

    /// Whether the command line names this option explicitly.
    func wants(_ name: StaticString) -> Bool { core.host.plan.names(name) }

    /// Logs a step and sends it off before the step runs, when tracing.
    func mark(_ name: StaticString, _ step: StaticString, _ detail: UInt64 = 0) {
        guard d.pointee.tracing else { return }
        report(name) { w in w.kv("at", step); if detail != 0 { w.kv("v", hex: detail) } }
        pushTrace()
    }

    /// Marks hardware as changed in a way only a reset undoes.
    func requireReset() { d.pointee.needsReset = true }

    /// Logs why a driver did not start and returns false.
    @discardableResult
    func failed(_ name: StaticString, _ step: StaticString, _ status: DriverStatus = .fault,
                _ more: (inout TextWriter) -> Void = { _ in }) -> Bool {
        report(name) { w in w.text("=failed"); w.kv("step", step); w.kv("status", status.label); more(&w) }
        return false
    }

    func keep<T>(_ name: StaticString, _ context: UnsafeMutablePointer<T>, poll: DriverHook = { _ in },
                 stop: DriverStop = { _ in true }) -> Bool {
        d.pointee.running.append(RunningDriver(name: name, context: UnsafeMutableRawPointer(context), poll: poll, stop: stop))
    }

    /// The device tree node of a graph device.
    func node(_ device: Int32) -> Int? {
        guard device >= 0, let g = machine.graph.devices.at(Int(device)), Int(g.source) < tree.count else { return nil }
        return Int(g.source)
    }

    /// Maps the pages of `r` that are not mapped yet.
    func map(_ r: MMIORange, _ kind: BringUpMap.Kind = .device) -> Bool {
        guard r.isValid, r.base + r.length <= BringUpMap.limit else { return false }
        let m = core.s
        var a = r.base & ~4095
        let end = (r.base + r.length + 4095) & ~4095
        var changed = false, ok = true
        while a < end {
            if m.pointee.map.entry(for: a) != nil { a += 4096; continue }
            var e = a + 4096
            while e < end && m.pointee.map.entry(for: e) == nil { e += 4096 }
            guard m.pointee.map.map(MMIORange(base: a, length: e - a), kind) else { ok = false; break }
            changed = true
            a = e
        }
        if changed { syncTables() }
        return ok
    }

    func registers(_ r: MMIORange?) -> BringUpRegisters? {
        guard let r, map(r) else { return nil }
        return BringUpRegisters(r)
    }
    func registers(_ node: Int, _ index: Int = 0) -> BringUpRegisters? { registers(tree.range(node, index)) }
    func registers(_ node: Int, named name: StaticString) -> BringUpRegisters? {
        guard let names = tree.property(node, "reg-names"), let i = StringList.index(of: name, in: names) else { return nil }
        return registers(node, i)
    }
    func memory(_ r: MMIORange) -> UnsafeMutableRawBufferPointer? { map(r, .uncached) ? BringUp.area(r) : nil }

    /// Takes `r` out of every CPU's address space.
    func unmap(_ r: MMIORange) -> Bool {
        AArch64.synchronizeData()
        guard core.s.pointee.map.unmap(r) else { return false }
        syncTables()
        return true
    }

    // MARK: Lifecycle

    /// Runs `start` when the command line asks for this driver.
    func driver(_ name: StaticString, explicit: Bool = false, also: Bool = false, budget: UInt64 = 30, _ start: () -> Bool) {
        let plan = core.host.plan
        guard also || (explicit ? plan.names(name) : plan.starts(name)) else { return }
        d.pointee.recognized += 1
        allow(seconds: budget)
        let began = AArch64.counterValue
        report("DRIVER") { w in w.text(" "); w.text(name); w.text(" starting") }
        pushTrace()
        let ok = start()
        let took = (AArch64.counterValue &- began) * 1000 / core.s.pointee.hertz
        if ok { d.pointee.started += 1 } else { d.pointee.failed += 1 }
        reportFaults()
        report("DRIVER") { w in w.text(" "); w.text(name); w.text(ok ? " up" : " down"); w.kv("ms", took) }
        if d.pointee.arena.exhausted { core.host.say("SWIFTOS:WARN driver memory exhausted") }
    }

    func poll() {
        var i = 0
        while i < d.pointee.running.count {
            let r = d.pointee.running[i]
            r.poll(r.context)
            i += 1
        }
    }

    func serve(seconds asked: UInt64) {
        if core.host.plan.installed || core.host.plan.resident { settle() }
        if core.host.plan.resident { reside(); return }
        // The console alone is worth waiting for.
        let seconds = asked == 0 && d.pointee.shared.console != nil ? 20 : asked
        d.pointee.shared.console?.pointee.ready = true
        guard seconds > 0, d.pointee.running.count > 0 else { return }
        report("SERVING") { $0.kv("seconds", seconds) }
        let end = AArch64.counterValue &+ core.s.pointee.hertz * seconds
        d.pointee.finished = false
        pushTrace()
        while AArch64.counterValue < end && !d.pointee.finished {
            allow(seconds: 20)
            poll()
            AArch64.spinHint()
        }
    }

    func stopAll() {
        var i = d.pointee.running.count
        var late: RunningDriver?
        while i > 0 {
            i -= 1
            let r = d.pointee.running[i]
            if d.pointee.shared.console?.pointee.late == true && r.context == UnsafeMutableRawPointer(d.pointee.shared.console) {
                late = r; continue
            }
            allow(seconds: 15)
            if !r.stop(r.context) {
                d.pointee.needsReset = true
                report("DRIVER") { w in w.text(" "); w.text(r.name); w.text(" left running") }
            }
        }
        if let r = late { allow(seconds: 15); if !r.stop(r.context) { d.pointee.needsReset = true } }
        d.pointee.running.removeAll()
        d.pointee.touched = false
    }
}

extension BringUpCore {
    func startDrivers(_ devices: UnsafeMutablePointer<BringUpDevices>) {
        let plan = host.plan
        guard plan.drivers.count > 0 || plan.installed else { return }
        if plan.resident && !host.record.log.isValid, let b = s.pointee.memory.allocate(1 << 20) {
            host.rollLog(into: BringUp.area(b))
        }
        guard let block = s.pointee.memory.allocate(32 << 20) else {
            host.say("SWIFTOS:WARN no memory for drivers")
            return
        }
        var arena = StorageArena(BringUp.area(block))
        var firmware = BringUpFirmware()
        let rd = host.record.initrd
        if rd.isValid && HandoffRecord.contains(host.record.arena, rd) {
            firmware.archive = FirmwareArchive(BringUp.view(rd))
            let f = firmware.archive
            report(f == nil ? "FIRMWARE=unreadable" : "FIRMWARE") { w in
                if let f { w.kv("files", f.count); w.kv("bytes", f.total) }
            }
        }
        let running = FixedList(arena.table(RunningDriver.self, 64))
        guard let state = arena.place(BringUpDriverState(devices: devices, arena: arena, firmware: firmware, running: running))
        else { return }
        state.pointee.arena = arena
        s.pointee.drivers = state
        let drivers = BringUpDrivers(d: state)
        state.pointee.touched = true
        state.pointee.tracing = plan.names("trace")
        drivers.startAll()
        drivers.serve(seconds: plan.stay)
        drivers.conclude()
        drivers.stopAll()
        let up = state.pointee.started, down = state.pointee.failed
        report("DRIVERS") { w in
            w.kv("up", up); w.kv("down", down)
        }
        service()
    }

    /// Lets the console hand out the log of a run that faulted.
    func rescueDrivers() {
        guard let d = s.pointee.drivers, d.pointee.touched, !d.pointee.rescuing else { return }
        d.pointee.rescuing = true
        let drivers = BringUpDrivers(d: d)
        drivers.crashed()
        drivers.rescueConsole()
    }

    /// Whether a run cut short with drivers active should reset at once. The
    /// next kernel may hang on what they left running, so it is worth trying
    /// only to save a log nobody has read.
    var driversAbandoned: Bool {
        guard let d = s.pointee.drivers, d.pointee.touched else { return false }
        return d.pointee.rescued || d.pointee.needsReset
    }

    /// False when drivers left hardware that the next kernel should not inherit.
    var driversQuiesced: Bool {
        guard let d = s.pointee.drivers else { return true }
        return !d.pointee.touched && !d.pointee.needsReset
    }
}
