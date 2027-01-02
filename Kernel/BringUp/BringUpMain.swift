import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("arch_handoff_sync_tables") private func syncTables()
@_silgen_name("arch_handoff_trap") private func raiseFault()
@_silgen_name("arch_handoff_leave") private func leaveKernel(_ entry: UInt64, _ tree: UInt64)

private nonisolated(unsafe) var bringUpZero: UInt64 = 0
private nonisolated(unsafe) var bringUpData: UInt64 = 0x5357_4946_544f_5301

/// Early bring-up of a kernel that the SwiftOS bootloader started. It
/// reports what it found on the screen, on a PL011 when the device tree has
/// one, and in the log buffer, then hands control on.
struct BringUpState {
    var record = HandoffRecord()
    var plan = BringUpPlan(BootOptions(UnsafeRawBufferPointer(start: nil, count: 0)), canReturn: false)
    var log = TextWriter(storage: UnsafeMutableRawBufferPointer(start: nil, count: 0))
    var logStorage = UnsafeMutableRawBufferPointer(start: nil, count: 0)
    var screen: BringUpScreen?
    var serial: UInt64 = 0
    var psci = PSCIConduitKind.none
    var state: UInt64 = 0
    var flushed = 0
    var core = false
    var rolls = false
    var hushed = false
    var dropped = 0
}

extension BringUp {
    var core: BringUpCore? { shared.pointee.core ? BringUpCore(s: BringUpCore.storage) : nil }
}

/// Every access goes straight to shared storage, so that a fault in the
/// middle of `run` still finds the log and the screen.
struct BringUp {
    let shared: UnsafeMutablePointer<BringUpState>

    static var storage: UnsafeMutablePointer<BringUpState> {
        UnsafeMutablePointer(bitPattern: UInt(KernelLinkerLayout.pagingLayoutStorage.start))!
    }
    var record: HandoffRecord { get { shared.pointee.record } nonmutating set { shared.pointee.record = newValue } }
    var plan: BringUpPlan { get { shared.pointee.plan } nonmutating set { shared.pointee.plan = newValue } }
    var log: TextWriter { get { shared.pointee.log } nonmutating set { shared.pointee.log = newValue } }
    var logStorage: UnsafeMutableRawBufferPointer { get { shared.pointee.logStorage } nonmutating set { shared.pointee.logStorage = newValue } }
    var screen: BringUpScreen? { get { shared.pointee.screen } nonmutating set { shared.pointee.screen = newValue } }
    var serial: UInt64 { get { shared.pointee.serial } nonmutating set { shared.pointee.serial = newValue } }
    var psci: PSCIConduitKind { get { shared.pointee.psci } nonmutating set { shared.pointee.psci = newValue } }
    var state: UInt64 { get { shared.pointee.state } nonmutating set { shared.pointee.state = newValue } }
    var flushed: Int { get { shared.pointee.flushed } nonmutating set { shared.pointee.flushed = newValue } }

    static func pointer(_ a: UInt64) -> UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: UInt(a)) }
    static func view(_ r: MMIORange) -> UnsafeRawBufferPointer {
        r.isValid ? UnsafeRawBufferPointer(start: pointer(r.base), count: Int(r.length))
                  : UnsafeRawBufferPointer(start: nil, count: 0)
    }
    static func area(_ r: MMIORange) -> UnsafeMutableRawBufferPointer {
        r.isValid ? UnsafeMutableRawBufferPointer(start: pointer(r.base), count: Int(r.length))
                  : UnsafeMutableRawBufferPointer(start: nil, count: 0)
    }
    static func words(_ a: UInt64) -> UnsafeMutablePointer<UInt64> { UnsafeMutablePointer(bitPattern: UInt(a))! }

    func saved(_ offset: Int) -> UInt64 { Self.words(state)[offset / 8] }

    func say(_ text: StaticString) { emit { $0.line(text) } }

    /// `quiet` keeps detail off the screen.
    func emit(quiet: Bool = false, _ body: (inout TextWriter) -> Void) {
        var w = log
        if shared.pointee.rolls && w.capacity - w.count < 64 << 10 {
            let n = w.compact(head: 64 << 10, tail: w.capacity / 2, marker: "SWIFTOS:LOG older lines dropped\n")
            flushed -= min(n, flushed)
            shared.pointee.dropped += n
        }
        body(&w)
        log = w
        flush(quiet: quiet)
    }

    /// Moves the log of a long run into a larger buffer that drops old lines.
    func rollLog(into b: UnsafeMutableRawBufferPointer) {
        guard b.count >= 256 << 10 else { return }
        var w = TextWriter(storage: UnsafeMutableRawBufferPointer(rebasing: b[0..<(b.count - 1024)]))
        w.raw(log.written)
        logStorage = b; log = w
        shared.pointee.rolls = true
    }

    /// Keeps ordinary log lines off the screen while the shell owns it.
    var hushed: Bool { get { shared.pointee.hushed } nonmutating set { shared.pointee.hushed = newValue } }
    /// Bytes ever logged, including those dropped since.
    var logged: Int { shared.pointee.dropped + log.count }

    func flush(quiet: Bool = false) {
        guard log.count > flushed else { return }
        let fresh = UnsafeRawBufferPointer(rebasing: log.written[flushed..<log.count])
        flushed = log.count
        if serial != 0 {
            let uart = PL011(baseAddress: UInt(serial))
            var i = 0
            while i < fresh.count {
                if fresh[i] == 10 { uart.write(byte: 13) }
                if !uart.write(byte: fresh[i]) { serial = 0; break }
                i += 1
            }
        }
        let bad = Bytes.hasPrefix(fresh, "SWIFTOS:FAULT") || Bytes.hasPrefix(fresh, "SWIFTOS:PANIC")
        if bad { hushed = false }
        if !quiet, !hushed, let s = screen {
            var s = s
            s.write(fresh, bad ? s.color(0xff6060) : nil)
            screen = s
        }
        AArch64.synchronizeData()
    }

    func run(at address: UInt64, state: UInt64, root: UInt64) {
        self.state = state
        let raw = UnsafeRawBufferPointer(start: Self.pointer(address), count: HandoffRecord.size)
        psci = PSCIConduitKind(rawValue: UInt8(truncatingIfNeeded: saved(0x58))) ?? .none
        guard let r = HandoffRecord(raw), r.arena.isValid, !r.mmuWasOn else {
            // Still try to report the rejection through the next kernel.
            func f(_ o: Int) -> UInt64 { Bytes.le64(raw, o) ?? 0 }
            let arena = MMIORange(base: saved(0x60), length: saved(0x68))
            let buffer = MMIORange(base: f(0xf0), length: f(0xf8))
            if buffer.isValid && HandoffRecord.contains(arena, buffer) && f(0xe0) != 0 && f(0xe8) != 0 {
                var w = TextWriter(storage: Self.area(buffer))
                w.line("SWIFTOS:PANIC:HANDOFF")
                leaveKernel(f(0xe0), f(0xe8))
            }
            leave(.reset)
        }
        record = r
        psci = r.psci
        plan = BringUpPlan(BootOptions(Self.view(r.commandLine)), canReturn: r.nextEntry != 0)

        let fallback = KernelLinkerLayout.debugLogStorage
        logStorage = Self.area(r.log.isValid ? r.log : MMIORange(base: fallback.start, length: fallback.length))
        // The tail stays free for a fault report.
        let reserve = min(1024, logStorage.count / 2)
        log = TextWriter(storage: UnsafeMutableRawBufferPointer(rebasing: logStorage[0..<(logStorage.count - reserve)]))

        let l2 = KernelLinkerLayout.finalLevel2Tables, l3 = KernelLinkerLayout.finalLevel3Tables
        var map = BringUpMap(root: Self.words(root), level2: Self.words(l2.start), level2Count: Int(l2.length / 4096),
                             level3: Self.words(l3.start), level3Count: Int(l3.length / 4096))

        var tree: DeviceTreeInventory?
        if r.deviceTree != 0,
           let n = DeviceTreeInventory.declaredSize(Self.view(MMIORange(base: r.deviceTree, length: 40))) {
            let blob = MMIORange(base: r.deviceTree, length: UInt64(n))
            if HandoffRecord.contains(r.arena, blob) { tree = DeviceTreeInventory(Self.view(blob)) }
        }
        let memory = EFIMemoryMap(bytes: Self.view(r.memoryMap), descriptorSize: r.descriptorSize)
        let platform = BringUpPlatform(record: r, memoryMap: memory, tree: tree, treeGiven: r.deviceTree != 0)
        psci = platform.psci
        Self.words(state)[0x58 / 8] = UInt64(psci.rawValue)

        if platform.serial.length >= 0x30,
           map.map(MMIORange(base: platform.serial.base, length: 0x30), .device) {
            syncTables()
            serial = platform.serial.base
        }
        var screenFailed = false
        if let fb = r.framebuffer {
            if map.map(fb.range, .uncached) {
                syncTables()
                var s = BringUpScreen(fb, pixels: UnsafeMutablePointer(bitPattern: UInt(fb.range.base))!)
                s?.clear()
                screen = s
            }
            screenFailed = screen == nil
        }

        say("SWIFTOS:BOOT")
        if plan.token.count > 0 { let token = plan.token
            emit { w in w.text("SWIFTOS:ID="); w.sanitized(token); w.byte(10) } }
        guard AArch64.currentExceptionLevel == 1 else { panic("SWIFTOS:PANIC:BAD_EL") }
        let hcr = saved(0x08), cptr = saved(0x10), cnthctl = saved(0x18), mdcr = saved(0x50)
        emit { w in
            w.text("SWIFTOS:EL1 entered=EL"); w.decimal(r.exceptionLevel)
            if r.exceptionLevel == 2 {
                w.text(" hcr="); w.hex(hcr); w.text(" cptr="); w.hex(cptr)
                w.text(" cnthctl="); w.hex(cnthctl); w.text(" mdcr="); w.hex(mdcr)
            }
            w.byte(10)
        }
        guard bringUpZero == 0 else { panic("SWIFTOS:PANIC:BSS") }
        bringUpZero = 1
        say("SWIFTOS:BSS_OK")
        guard bringUpData == 0x5357_4946_544f_5301 else { panic("SWIFTOS:PANIC:DATA") }
        bringUpData &+= 1
        say("SWIFTOS:DATA_OK")
        guard AArch64.systemControl & 0x1005 == 0x1005 else { panic("SWIFTOS:PANIC:MMU_CACHE") }

        let image = KernelLinkerLayout.kernelImage
        emit { w in
            w.text("SWIFTOS:IMAGE="); w.span(MMIORange(base: image.start, length: image.length))
            w.text(" arena="); w.span(r.arena)
            w.text(" mapped="); w.decimal(UInt64(map.used2 + map.used3)); w.line(" tables")
            w.text("SWIFTOS:DTB="); w.hex(r.deviceTree); w.byte(10)
            if r.commandLine.isValid { w.text("SWIFTOS:ARGS="); w.sanitized(Self.view(r.commandLine)); w.byte(10) }
        }
        if plan.ignored { say("SWIFTOS:WARN ignored a command line option") }

        let hz = AArch64.counterFrequency
        emit { w in
            w.text("SWIFTOS:CPU midr="); w.hex(AArch64Identification.midr)
            w.text(" mpidr="); w.hex(AArch64.multiprocessorAffinity)
            w.text(" counter="); w.decimal(hz); w.line("Hz")
            w.text("SWIFTOS:"); InventoryReport.write(features: AArch64Identification.securityFeatures, to: &w)
        }
        emit { platform.write(to: &$0) }
        emit { w in
            w.text("SWIFTOS:DISPLAY=")
            if let fb = r.framebuffer {
                w.decimal(UInt64(fb.width)); w.byte(120); w.decimal(UInt64(fb.height))
                w.text(fb.format == .bgrx8888 ? " bgrx " : " rgbx "); w.span(fb.range)
                if screenFailed { w.text(" unusable") }
                w.byte(10)
            } else { w.line("none") }
        }
        if platform.tree == .valid { say("SWIFTOS:FDT_OK") }

        if psci != .none {
            var conduit = AArch64SMCCCConduit(useHypervisorCall: psci == .hvc)
            let v = conduit.call(0x8400_0000, 0, 0, 0).x0
            emit { w in
                w.text("SWIFTOS:PSCI="); w.decimal((v >> 16) & 0xffff); w.byte(46); w.decimal(v & 0xffff); w.byte(10)
            }
        }

        if plan.fault {
            say("SWIFTOS:FAULT_TEST")
            raiseFault()
        }

        if plan.runs(.memory) {
            let c = BringUpCore.create(map)
            shared.pointee.core = true
            c.run(tree: platform.tree == .valid ? tree : nil, memory: memory)
        }

        say("SWIFTOS:BRINGUP_OK")
        finish()
    }

    func panic(_ text: StaticString) -> Never {
        AArch64.disableIRQs()
        openReserve()
        say(text)
        finish()
    }

    /// Reopens the writer over the whole buffer to use the reserve.
    func openReserve() {
        let used = log.count
        var w = TextWriter(storage: logStorage)
        var i = 0
        while i < used { w.byte(logStorage[i]); i += 1 }
        log = w
    }

    func barked(pc: UInt64, lr: UInt64) -> Never {
        openReserve()
        let image = KernelLinkerLayout.kernelImage.start
        emit { w in
            w.text("SWIFTOS:FAULT watchdog pc="); w.hex(pc); w.text(" image+"); w.hex(pc &- image)
            w.text(" lr="); w.hex(lr); w.text(" image+"); w.hex(lr &- image); w.byte(10)
        }
        finish()
    }

    func fault(esr: UInt64, elr: UInt64, far: UInt64, vector: UInt64, lr: UInt64) -> Never {
        openReserve()
        let image = KernelLinkerLayout.kernelImage.start
        emit { w in
            w.text("SWIFTOS:FAULT vector="); w.decimal(vector)
            w.text(" ec="); w.hex((esr >> 26) & 0x3f)
            w.text(" esr="); w.hex(esr); w.text(" far="); w.hex(far); w.byte(10)
            w.text("SWIFTOS:FAULT pc="); w.hex(elr); w.text(" image+"); w.hex(elr &- image)
            w.text(" lr="); w.hex(lr); w.text(" image+"); w.hex(lr &- image); w.byte(10)
        }
        finish()
    }

    func finish() -> Never {
        AArch64.disableIRQs()
        var p = plan
        if let c = core {
            c.service()
            c.rescueDrivers()
            if (!c.tearDown() || c.driversAbandoned) && p.exit == .link { p.exit = .reset }
            c.stopWatchdog()
        }
        hushed = false
        let chosen = p
        emit { w in
            w.text("SWIFTOS:EXIT=")
            if let h = chosen.hold { w.text(chosen.exitName); w.text(" after "); w.decimal(h); w.line("s") }
            else { w.line("never") }
        }
        if let s = screen, record.screen.isValid { _ = s.snapshot(into: Self.area(record.screen)) }
        AArch64.synchronizeData()
        guard let hold = p.hold else { park() }
        let hz = AArch64.counterFrequency
        let start = AArch64.counterValue
        while AArch64.counterValue &- start < hold &* hz { AArch64.spinHint() }
        leave(p.exit)
    }

    func leave(_ exit: BringUpExit) -> Never {
        if exit == .link && record.nextEntry != 0 { leaveKernel(record.nextEntry, record.nextTree) }
        if psci != .none {
            var conduit = AArch64SMCCCConduit(useHypervisorCall: psci == .hvc)
            _ = conduit.call(exit == .off ? 0x8400_0008 : 0x8400_0009, 0, 0, 0)
        }
        park()
    }

    func park() -> Never {
        while true { AArch64.waitForEvent() }
    }
}

@_cdecl("swiftos_handoff_main")
func swiftOSHandoffMain(_ record: UInt64, _ state: UInt64, _ root: UInt64) {
    BringUp.storage.initialize(to: BringUpState())
    BringUp(shared: BringUp.storage).run(at: record, state: state, root: root)
}

@_cdecl("swiftos_handoff_fault")
func swiftOSHandoffFault(_ esr: UInt64, _ elr: UInt64, _ far: UInt64, _ vector: UInt64, _ lr: UInt64) {
    BringUp(shared: BringUp.storage).fault(esr: esr, elr: elr, far: far, vector: vector, lr: lr)
}

@_cdecl("swiftos_handoff_exception")
func swiftOSHandoffException(_ frame: UInt64) -> UInt64 {
    guard let c = BringUp(shared: BringUp.storage).core else { return 1 }
    return c.exception(BringUpFrame(w: BringUp.words(frame)))
}

@_cdecl("swiftos_handoff_secondary")
func swiftOSHandoffSecondary(_ index: UInt64, _ level: UInt64) {
    BringUpCore(s: BringUpCore.storage).secondary(Int(index), level: level)
}
