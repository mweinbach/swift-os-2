import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("arch_handoff_switch") private func switchTables(_ root: UInt64)
@_silgen_name("arch_handoff_flush") private func flushCache(_ address: UInt64, _ length: UInt64)
@_silgen_name("arch_handoff_load") private func loadWord(_ address: UInt64) -> UInt64
@_silgen_name("arch_handoff_store") private func storeWord(_ address: UInt64, _ value: UInt64)
@_silgen_name("arch_handoff_icc_save") private func saveInterface(_ to: UInt64)
@_silgen_name("arch_handoff_icc_restore") private func restoreInterface(_ from: UInt64)
@_silgen_name("arch_handoff_signal") private func sendSignal(_ value: UInt64)
@_silgen_name("arch_handoff_vtimer") private func virtualTimer(_ deadline: UInt64, _ on: UInt64)
@_silgen_name("arch_handoff_timer_status") private func timerStatus(_ virtual: UInt64) -> UInt64
@_silgen_name("arch_handoff_run_user") private func runUser(_ entry: UInt64, _ stack: UInt64, _ argument: UInt64)
@_silgen_name("arch_handoff_cpu_off") private func cpuOff()
@_silgen_name("arch_handoff_secondary_address") private func secondaryEntry() -> UInt64

extension BringUpCore {
    static func isEdge(_ r: InterruptRoute) -> Bool {
        r.trigger == .edgeRising || r.trigger == .edgeFalling || r.trigger == .edgeBoth
    }

    // MARK: Timer

    func arm(_ c: UnsafeMutablePointer<BringUpCPU>, _ deadline: UInt64) {
        c.pointee.deadline = deadline
        if s.pointee.useVirtual { virtualTimer(deadline, 1) } else { AArch64.setPhysicalTimerDeadline(deadline) }
    }

    func disarm() {
        AArch64.disablePhysicalTimer()
        virtualTimer(0, 0)
    }

    func openInterface() -> Bool {
        guard AArch64.enableGICv3SystemRegisters() else { return false }
        AArch64.prepareGICv3Control()
        AArch64.setGICv3PriorityMask(0xf0)
        AArch64.setGICv3BinaryPoint(0)
        AArch64.setGICv3Group1Enabled(true)
        return true
    }

    /// Brings up the redistributor of the calling CPU.
    func openRedistributor(_ c: UnsafeMutablePointer<BringUpCPU>) -> Bool {
        let p = s.pointee.platform
        var r = BringUpRedistributor(BringUpRegisters(p.redistributors))
        guard r.find(CoreCPU.packed(c.pointee.info.affinity), stride: p.redistributorStride) else {
            c.pointee.problem = 1
            return false
        }
        let ok = r.takeOver()
        c.pointee.redistributor = r
        if !ok { c.pointee.problem = 2 }
        return ok
    }

    func tryTimer(virtual: Bool) -> Bool {
        let p = s.pointee.platform
        let route = virtual ? p.virtualTimer : p.physicalTimer
        guard route.domain == .system else { return false }
        let c = cpu(0)
        s.pointee.useVirtual = virtual
        s.pointee.timer = route.number
        c.pointee[.ticks] = 0
        guard c.pointee.redistributor.enable(route.number, edge: Self.isEdge(route)) else { return false }
        arm(c, AArch64.counterValue &+ s.pointee.period)
        AArch64.enableIRQs()
        if wait(ms: 1000, { c.pointee[.ticks] >= Self.wantedTicks }) { return true }
        AArch64.disableIRQs()
        let status = timerStatus(virtual ? 1 : 0), got = c.pointee[.ticks]
        disarm()
        c.pointee.redistributor.disable(route.number)
        host.emit { o in
            o.text("SWIFTOS:WARN timer irq="); o.decimal(UInt64(route.number))
            o.text(" ticks="); o.decimal(got); o.text(" ctl="); o.hex(status); o.byte(10)
        }
        return false
    }

    /// Raises a shared line in software and waits for it to arrive.
    func probe(_ id: UInt32) -> Bool {
        let affinity = cpu(0).pointee.info.affinity
        s.pointee.probe = id
        s.pointee.probed = false
        let ok = s.pointee.gic!.borrow(id, edge: true, affinity: affinity)
        if ok { s.pointee.gic!.raise(id) }
        let seen = ok && wait(ms: 500) { s.pointee.probed }
        s.pointee.gic!.giveBack(id)
        s.pointee.probe = 0
        return seen
    }

    func startInterrupts() {
        let p = s.pointee.platform
        guard let d = mapDevice(p.distributor), mapDevice(p.redistributors) != nil,
              let gic = CoreGIC(distributor: d, saved: Self.at(0xf000, UInt32.self),
                                borrowed: Self.at(0xf400, GICBorrowedLine.self))
        else { fail("SWIFTOS:PANIC:GIC") }
        s.pointee.gic = gic
        guard s.pointee.gic!.takeOver() else { fail("SWIFTOS:PANIC:GIC_CONTROL") }
        let c = cpu(0)
        guard openRedistributor(c) else { fail("SWIFTOS:PANIC:GIC_REDISTRIBUTOR") }
        guard AArch64.enableGICv3SystemRegisters() else { fail("SWIFTOS:PANIC:GIC_INTERFACE") }
        saveInterface(Self.interface)
        s.pointee.interfaceUp = true
        _ = openInterface()
        let masked = UInt64(s.pointee.gic!.maskedCount)
        let frame = p.redistributors.base + c.pointee.redistributor.base
        host.emit { o in
            o.text("SWIFTOS:GIC_OK iidr="); o.hex(UInt64(gic.identity))
            o.text(" ctlr="); o.hex(UInt64(gic.savedControl))
            o.text(" spi="); o.decimal(UInt64(gic.sharedCount) - 32)
            o.text(" espi="); o.decimal(UInt64(gic.extendedCount))
            o.text(" masked="); o.decimal(masked)
            o.text(" r="); o.hex(frame); o.byte(10)
        }

        let start = AArch64.counterValue
        let first = host.plan.virtualTimer || p.physicalTimer.domain != .system
        guard tryTimer(virtual: first) || (!host.plan.virtualTimer && !first && tryTimer(virtual: true)) else {
            fail("SWIFTOS:PANIC:TIMER")
        }
        let took = (AArch64.counterValue &- start) * 1000 / s.pointee.hertz
        let id = UInt64(s.pointee.timer), virt = s.pointee.useVirtual
        host.emit { o in
            o.text(virt ? "SWIFTOS:TIMER_OK virt irq=" : "SWIFTOS:TIMER_OK phys irq="); o.decimal(id)
            o.text(" ticks="); o.decimal(Self.wantedTicks); o.text(" ms="); o.decimal(took); o.byte(10)
        }

        _ = c.pointee.redistributor.enable(Self.signal)
        sendSignal(gicSignal(Self.signal, to: c.pointee.info.affinity))
        guard wait(ms: 500, { c.pointee[.signals] > 0 }) else { fail("SWIFTOS:PANIC:SGI") }

        // The highest standard line is the least likely to be wired.
        var spi = min(gic.sharedCount, 1020) - 1
        if spi == p.watchdogInterrupt.number { spi -= 1 }
        guard probe(spi) else { fail("SWIFTOS:PANIC:SPI") }
        var espi: UInt32 = 0
        if gic.extendedCount > 0 {
            espi = gic.supports(p.extendedSPI) ? p.extendedSPI : 4096 + gic.extendedCount - 1
            guard probe(espi) else { fail("SWIFTOS:PANIC:ESPI") }
        }
        let line = UInt64(spi), extended = UInt64(espi)
        host.emit { o in
            o.text("SWIFTOS:IRQ_OK sgi="); o.decimal(UInt64(Self.signal))
            o.text(" spi="); o.decimal(line)
            if extended != 0 { o.text(" espi="); o.decimal(extended) }
            o.byte(10)
        }

        let w = p.watchdogInterrupt
        if s.pointee.watchdog != nil && w.domain == .system {
            s.pointee.bark = w.number
            if !s.pointee.gic!.borrow(w.number, edge: Self.isEdge(w), affinity: c.pointee.info.affinity) {
                s.pointee.gic!.giveBack(w.number)
                s.pointee.bark = 0
                host.say("SWIFTOS:WARN watchdog interrupt unavailable")
            }
        }
    }

    // MARK: Exceptions

    /// Returns 0 to resume, 1 for a fatal fault, 2 to end the EL0 run.
    func exception(_ f: BringUpFrame) -> UInt64 {
        let index = Int(AArch64.logicalProcessorID)
        let c = cpu(index)
        let kind = f.slot & 3
        if index != 0 {
            if kind == 1 { interrupt(c, f, primary: false); return 0 }
            c.pointee[.esr] = f.esr | (f.slot << 56)
            c.pointee[.pc] = f.pc
            c.pointee[.far] = f.far
            stopSelf(c, BringUpCPU.failed)
        }
        if s.pointee.inHandler { return 1 }
        s.pointee.inHandler = true
        defer { s.pointee.inHandler = false }

        if kind == 1 {
            interrupt(c, f, primary: true)
            guard f.fromUser else { return 0 }
            s.pointee.user.ticks += 1
            if AArch64.counterValue > s.pointee.userDeadline && !s.pointee.user.finished {
                s.pointee.user.timedOut = true
                return 2
            }
            return s.pointee.user.finished ? 2 : 0
        }
        guard f.fromUser && s.pointee.userRunning else { return 1 }
        if kind == 0 && (f.esr >> 26) & 0x3f == 0x15 {
            f.w[0] = s.pointee.user.call(f.w[8], f.w[0], f.w[1], f.w[2])
            return s.pointee.user.finished ? 2 : 0
        }
        s.pointee.user.faulted = true
        s.pointee.user.faultESR = f.esr
        s.pointee.user.faultPC = f.pc
        s.pointee.user.faultAddress = f.far
        return 2
    }

    func interrupt(_ c: UnsafeMutablePointer<BringUpCPU>, _ f: BringUpFrame, primary: Bool) {
        let token = AArch64.acknowledgeGICv3Group1()
        let id = UInt32(truncatingIfNeeded: token & 0xff_ffff)
        if CoreGIC.isSpurious(id) { return }
        if id == s.pointee.timer {
            c.pointee[.ticks] = c.pointee[.ticks] + 1
            let now = AArch64.counterValue
            var next = c.pointee.deadline &+ s.pointee.period
            if next <= now { next = now &+ s.pointee.period }
            arm(c, next)
        } else if id == Self.signal {
            c.pointee[.signals] = c.pointee[.signals] + 1
        } else if primary && id == s.pointee.probe && id != 0 {
            s.pointee.probed = true
            s.pointee.gic!.mask(id)
        } else if primary && id == s.pointee.bark && id != 0 {
            AArch64.endGICv3Group1(token)
            AArch64.synchronizeData()
            s.pointee.inHandler = false
            host.barked(pc: f.pc, lr: f.w[30])
        } else if primary, id >= 32, let d = s.pointee.devices, d.pointee.irq.state(id) != nil {
            d.pointee.irq.dispatch(id)
        } else {
            c.pointee[.stray] = c.pointee[.stray] + 1
            if id < 32 { c.pointee.redistributor.disable(id) }
            else if primary { s.pointee.gic!.mask(id) }
        }
        AArch64.endGICv3Group1(token)
        AArch64.synchronizeData()
    }

    // MARK: Other CPUs

    func psci(_ function: UInt64, _ a: UInt64 = 0, _ b: UInt64 = 0, _ c: UInt64 = 0) -> Int32 {
        var conduit = AArch64SMCCCConduit(useHypervisorCall: host.psci == .hvc)
        return conduit.call(function, a, b, c).status
    }

    func launchFailed(_ c: UnsafeMutablePointer<BringUpCPU>) -> Bool {
        flushCache(c.pointee.launch, 64)
        return BringUp.words(c.pointee.launch)[2] != 0
    }

    func startCPUs() {
        let p = s.pointee.platform
        var n = s.pointee.cpuCount
        if host.plan.cpuLimit > 0 { n = min(n, host.plan.cpuLimit) }
        var online = 1
        if n > 1 && host.psci != .none {
            remember(0xe8, 1)
            flushCache(host.state, 0x100)
            var i = 1
            while i < n {
                let c = cpu(i)
                i += 1
                guard c.pointee.info.startsWithPSCI else { c.pointee.problem = 5; continue }
                let line = BringUp.words(c.pointee.launch)
                line[0] = Self.stackTop(i - 1)
                line[1] = UInt64(i - 1)
                flushCache(c.pointee.launch, 64)
                c.pointee[.state] = BringUpCPU.starting
                let status = psci(0xc400_0003, c.pointee.info.affinity, secondaryEntry(), c.pointee.launch)
                c.pointee.startStatus = status
                guard status == 0 else { c.pointee[.state] = BringUpCPU.off; continue }
                c.pointee.started = true
                var polls = 0
                _ = wait(ms: 2000) {
                    if c.pointee[.state] != BringUpCPU.starting { return true }
                    polls += 1
                    return polls & 0xfff == 0 && launchFailed(c)
                }
                if c.pointee[.state] == BringUpCPU.online {
                    online += 1
                    sendSignal(gicSignal(Self.signal, to: c.pointee.info.affinity))
                }
                service()
            }
            _ = wait(ms: 2000) {
                var k = 1
                while k < n {
                    let c = cpu(k).pointee
                    if c[.state] == BringUpCPU.online && (c[.ticks] < Self.wantedTicks || c[.signals] == 0) { return false }
                    k += 1
                }
                return true
            }
        }

        var good = 0
        var i = 0
        while i < n {
            let c = cpu(i).pointee
            let state = c[.state], ticks = c[.ticks], signals = c[.signals]
            let ok = state == BringUpCPU.online && ticks >= Self.wantedTicks && signals > 0
            if ok { good += 1 }
            let early = c.started && state == BringUpCPU.starting && launchFailed(cpu(i))
            let line = BringUp.words(c.launch)
            let index = UInt64(i)
            host.emit(quiet: ok) { o in
                o.text("SWIFTOS:CPU"); o.decimal(index)
                o.text(" mpidr="); o.hex(c.info.affinity)
                o.text(" cluster="); o.decimal(UInt64(c.info.cluster))
                o.text(" cap="); o.decimal(UInt64(c.info.capacity))
                if c.midr != 0 {
                    o.text(" midr="); o.hex(c.midr)
                    o.text(" el="); o.decimal(c.entryLevel)
                }
                o.text(" ticks="); o.decimal(ticks); o.text(" ipi="); o.decimal(signals)
                if c[.stray] > 0 { o.text(" stray="); o.decimal(c[.stray]) }
                if !ok {
                    o.text(" FAILED state="); o.decimal(state)
                    o.text(" psci="); o.hex(UInt64(UInt32(bitPattern: c.startStatus)))
                    o.text(" why="); o.decimal(c.problem)
                    o.text(" esr="); o.hex(early ? line[3] : c[.esr])
                    o.text(" pc="); o.hex(early ? line[4] : c[.pc])
                    o.text(" far="); o.hex(c[.far])
                }
                o.byte(10)
            }
            i += 1
        }
        summarize(n)
        let up = UInt64(online), passed = UInt64(good), wanted = UInt64(n)
        host.emit { o in
            o.text(passed == wanted ? "SWIFTOS:SMP_OK cpus=" : "SWIFTOS:SMP cpus="); o.decimal(passed)
            o.byte(47); o.decimal(wanted)
            o.text(" online="); o.decimal(up)
            o.text(" clusters="); o.decimal(UInt64(p.clusters))
            if p.droppedCPUs > 0 { o.text(" dropped="); o.decimal(UInt64(p.droppedCPUs)) }
            o.byte(10)
        }
        if good != n { fail("SWIFTOS:PANIC:SMP") }
    }

    /// One line per cluster.
    func summarize(_ n: Int) {
        var i = 0
        while i < n {
            let first = cpu(i).pointee
            var k = 0, seen = false
            while k < i { if cpu(k).pointee.info.cluster == first.info.cluster { seen = true }; k += 1 }
            i += 1
            if seen { continue }
            var members: UInt64 = 0, up: UInt64 = 0, least = UInt64.max
            k = 0
            while k < n {
                let c = cpu(k).pointee
                if c.info.cluster == first.info.cluster {
                    members += 1
                    if c[.state] == BringUpCPU.online { up += 1 }
                    least = min(least, c[.ticks])
                }
                k += 1
            }
            let m = members, u = up, l = least
            host.emit { o in
                o.text("SWIFTOS:CLUSTER"); o.decimal(UInt64(first.info.cluster))
                o.text(" cpus="); o.decimal(u); o.byte(47); o.decimal(m)
                o.text(" cap="); o.decimal(UInt64(first.info.capacity))
                o.text(" midr="); o.hex(first.midr)
                o.text(" ticks>="); o.decimal(l); o.byte(10)
            }
        }
    }

    func secondary(_ index: Int, level: UInt64) -> Never {
        let c = cpu(index)
        c.pointee.midr = AArch64Identification.midr
        c.pointee.mpidr = AArch64.multiprocessorAffinity
        c.pointee.entryLevel = level
        if c.pointee.mpidr & CoreCPU.affinityMask != c.pointee.info.affinity {
            c.pointee.problem = 3
            stopSelf(c, BringUpCPU.failed)
        }
        guard openRedistributor(c) else { stopSelf(c, BringUpCPU.failed) }
        let p = s.pointee.platform
        let route = s.pointee.useVirtual ? p.virtualTimer : p.physicalTimer
        guard openInterface(), c.pointee.redistributor.enable(Self.signal),
              c.pointee.redistributor.enable(route.number, edge: Self.isEdge(route))
        else {
            c.pointee.problem = 4
            stopSelf(c, BringUpCPU.failed)
        }
        arm(c, AArch64.counterValue &+ s.pointee.period)
        c.pointee[.state] = BringUpCPU.online
        AArch64.enableIRQs()
        // The periodic tick bounds each wait.
        while loadWord(Self.control) == 0 { AArch64.waitForInterrupt() }
        stopSelf(c, BringUpCPU.stopped)
    }

    func stopSelf(_ c: UnsafeMutablePointer<BringUpCPU>, _ state: UInt64) -> Never {
        AArch64.disableIRQs()
        disarm()
        if c.pointee.redistributor.active {
            AArch64.setGICv3Group1Enabled(false)
            c.pointee.redistributor.restore()
        }
        c.pointee[.state] = state
        cpuOff()
        while true { AArch64.waitForEvent() }
    }

    // MARK: EL0

    static func range(_ r: LinkerRegion) -> MMIORange { MMIORange(base: r.start, length: r.length) }

    func startUser() {
        let code = Self.range(KernelLinkerLayout.userText)
        let data = Self.range(KernelLinkerLayout.userReadOnlyData)
        let area = Self.range(KernelLinkerLayout.userStack0)
        let guardPage = MMIORange(base: area.base, length: 4096)
        let stack = MMIORange(base: area.base + 4096, length: area.length - 4096)
        let entry = KernelLinkerLayout.userEntryPhysicalAddress
        guard var space = s.pointee.map.fork(), space.protect(code, .userCode),
              !data.isValid || space.protect(data, .userData),
              space.protect(guardPage, nil), space.protect(stack, .userStack)
        else { fail("SWIFTOS:PANIC:USER_MAP") }
        let w = BringUp.words(stack.base)
        var i = 0
        while i < Int(stack.length / 8) { w[i] = 0; i += 1 }

        let kernel = BringUpMap.address(s.pointee.map.root)
        s.pointee.user = BringUpUserThread(id: 1)
        s.pointee.userDeadline = AArch64.counterValue &+ ticks(ms: 5000)
        AArch64.disableIRQs()
        switchTables(BringUpMap.address(space.root))
        s.pointee.userRunning = true
        runUser(entry, stack.base + stack.length, 1)
        s.pointee.userRunning = false
        switchTables(kernel)
        AArch64.enableIRQs()

        let u = s.pointee.user
        host.emit { o in
            o.text(u.passed ? "SWIFTOS:EL0_OK entry=" : "SWIFTOS:EL0 entry="); o.hex(entry)
            o.text(" calls="); o.decimal(u.calls); o.text(" reports="); o.decimal(u.reports)
            o.text(" ticks="); o.decimal(u.ticks)
            if u.rejected { o.text(" rejected") }
            if u.timedOut { o.text(" timeout") }
            if u.faulted {
                o.text(" esr="); o.hex(u.faultESR); o.text(" pc="); o.hex(u.faultPC)
                o.text(" far="); o.hex(u.faultAddress)
            }
            o.byte(10)
        }
        if !u.passed { fail("SWIFTOS:PANIC:EL0") }
    }

    // MARK: Teardown

    /// Stops the other CPUs and puts the GIC back. False when a CPU is
    /// still running and only a reset is safe.
    func tearDown() -> Bool {
        AArch64.disableIRQs()
        if s.pointee.tornDown { return !s.pointee.stuck }
        s.pointee.tornDown = true
        disarm()
        storeWord(Self.control, 1)
        var stopped: UInt64 = 0, stuck: UInt64 = 0
        var i = 1
        while i < s.pointee.cpuCount && host.saved(0xe8) != 0 {
            let c = cpu(i)
            i += 1
            guard c.pointee.started else { continue }
            let a = c.pointee.info.affinity
            // AFFINITY_INFO reports 1 once the CPU is off.
            if wait(ms: 1000, { psci(0xc400_0004, a) == 1 }) { stopped += 1 } else { stuck += 1 }
        }
        s.pointee.stuck = stuck > 0
        if stuck == 0 { remember(0xe8, 0) }
        if s.pointee.interfaceUp {
            restoreInterface(Self.interface)
            s.pointee.interfaceUp = false
        }
        var restored = true
        cpu(0).pointee.redistributor.restore()
        if s.pointee.gic != nil { restored = s.pointee.gic!.restore() }
        s.pointee.random = SecureRandomGenerator()
        if s.pointee.gic != nil {
            let n = stopped, left = stuck, ok = restored
            host.emit { o in
                o.text("SWIFTOS:QUIESCED stopped="); o.decimal(n)
                if left > 0 { o.text(" stuck="); o.decimal(left) }
                o.line(ok ? " gic=restored" : " gic=timeout")
            }
        }
        if !driversQuiesced { host.say("SWIFTOS:RESET_NEEDED drivers changed hardware state") }
        return stuck == 0
    }

    func stopWatchdog() {
        if s.pointee.watchdog != nil {
            _ = s.pointee.watchdog!.stop()
            remember(0xe0, 0)
        }
    }
}
