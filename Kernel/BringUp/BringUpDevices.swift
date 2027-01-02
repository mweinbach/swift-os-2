import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("arch_handoff_sync_tables") private func syncTables()
@_silgen_name("arch_handoff_flush") private func flushCache(_ address: UInt64, _ length: UInt64)
@_silgen_name("arch_handoff_load") private func loadWord(_ address: UInt64) -> UInt64
@_silgen_name("arch_handoff_store") private func storeWord(_ address: UInt64, _ value: UInt64)

struct BringUpClock: DriverClock {
    let ticksPerSecond = AArch64.counterFrequency
    func now() -> UInt64 { AArch64.counterValue }
    func relax() { AArch64.spinHint() }
}

/// Shared GIC lines behind the driver core's handler table.
struct BringUpIRQChip: IRQChip {
    var core: BringUpCore { BringUpCore(s: BringUpCore.storage) }

    func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus {
        let s = core.s
        guard line >= 32, line != s.pointee.bark, s.pointee.gic != nil else { return .invalidArgument }
        let edge = BringUpCore.isEdge(InterruptRoute(domain: .system, number: line, trigger: trigger))
        guard s.pointee.gic!.borrow(line, edge: edge, affinity: core.cpu(0).pointee.info.affinity) else {
            s.pointee.gic!.giveBack(line)
            return .unsupported
        }
        s.pointee.gic!.mask(line)
        return .success
    }

    func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        let s = core.s
        guard s.pointee.gic != nil else { return .notReady }
        if masked { s.pointee.gic!.mask(line) } else { s.pointee.gic!.unmask(line) }
        return .success
    }
}

struct BringUpDMA: DMABackend {
    var core: BringUpCore { BringUpCore(s: BringUpCore.storage) }

    func allocate(bytes: UInt64, alignment: UInt64, below limit: UInt64) -> DMABuffer? {
        guard let r = core.s.pointee.memory.allocate(bytes, alignment: max(alignment, 4096)) else { return nil }
        guard r.base + r.length <= limit else { core.s.pointee.memory.release(r); return nil }
        let w = BringUp.words(r.base)
        var i = 0
        while i < Int(r.length / 8) { w[i] = 0; i += 1 }
        return DMABuffer(cpu: BringUp.area(r), physical: r.base)
    }
    func free(_ b: DMABuffer) { core.s.pointee.memory.release(MMIORange(base: b.physical, length: b.length)) }
    func clean(_ b: DMABuffer) { flushCache(b.physical, b.length) }
    func invalidate(_ b: DMABuffer) { flushCache(b.physical, b.length) }
}

struct BringUpSecureCalls: SecureCallConduit {
    func call(_ f: inout SecureCallFrame) {
        // Some trusted applications take a noticeable fraction of a second.
        BringUpCore(s: BringUpCore.storage).service()
        AArch64Identification.monitorCall(&f)
    }
    func flush(_ m: UnsafeMutableRawBufferPointer) {
        if m.count > 0 { flushCache(UInt64(UInt(bitPattern: m.baseAddress)), UInt64(m.count)) }
    }
    func pause(milliseconds: UInt32) {
        var c = BringUpClock()
        c.delay(microseconds: UInt64(milliseconds) * 1000)
    }
}

struct BringUpDevices {
    var machine: Machine
    var tree: DeviceTreeIndex
    var arena: StorageArena
    var irq: IRQDispatcher<BringUpIRQChip>
}

typealias CoreMonitor = QualcommSecureMonitor<BringUpSecureCalls>

extension BringUpCore {
    func report(_ name: StaticString, _ body: (inout TextWriter) -> Void) {
        host.emit { w in w.text("SWIFTOS:"); w.text(name); body(&w); w.byte(10) }
    }

    /// Maps shared memory that firmware or another processor owns.
    func mapShared(_ r: MMIORange) -> UnsafeMutableRawBufferPointer? {
        guard r.isValid, r.length <= 16 << 20 else { return nil }
        if s.pointee.map.entry(for: r.base) == nil {
            guard s.pointee.map.map(r, .uncached) else { return nil }
            syncTables()
        }
        guard s.pointee.map.entry(for: r.base + r.length - 1) != nil else { return nil }
        return BringUp.area(r)
    }

    /// Opens shared memory with only its table of contents and the
    /// partitions of the application processors mapped. The others belong
    /// to other processors, and a CPU may read any mapped page speculatively.
    func openSharedMemory(_ r: MMIORange) -> SMEM? {
        let table = UInt64(SMEM.tableBytes)
        guard r.isValid, r.length >= 2 * table, r.length <= 16 << 20 else { return nil }
        var changed = false
        defer { if changed { syncTables() } }
        func expose(_ offset: Int, _ length: Int) -> Bool {
            let part = MMIORange(base: r.base + UInt64(offset), length: UInt64(length))
            guard let added = s.pointee.map.mapMissing(part, .uncached) else { changed = true; return false }
            if added { changed = true }
            return true
        }
        guard expose(Int(r.length - table), Int(table)) else { return nil }
        if changed { syncTables(); changed = false }
        guard let smem = SMEM(BringUp.area(r)) else { return nil }
        var i = 0
        while i < smem.partitionCount {
            if let p = smem.claim(i), !expose(p.offset, p.size) { return nil }
            i += 1
        }
        return smem
    }

    func mapBlock(_ r: MMIORange) -> BringUpRegisters? {
        guard r.isValid else { return nil }
        if s.pointee.map.entry(for: r.base) != nil && s.pointee.map.entry(for: r.base + r.length - 1) != nil {
            return BringUpRegisters(r)
        }
        return mapDevice(r)
    }

    // MARK: Device stage

    func startDevices(_ tree: DeviceTreeInventory) {
        let plan = host.plan
        let f = AArch64Identification.features
        report("CPU_FEATURES") { w in
            w.kv("pa", Int(f.physicalAddressBits)); w.kv("asid", Int(f.asidBits))
            func say(_ bit: UInt32, _ name: StaticString) { if f.has(bit) { w.byte(32); w.text(name) } }
            say(CPUFeatures.atomics, "lse"); say(CPUFeatures.crc32, "crc32"); say(CPUFeatures.sve, "sve")
            say(CPUFeatures.sme, "sme"); say(CPUFeatures.dotProduct, "dot"); say(CPUFeatures.int8Matrix, "i8mm")
            say(CPUFeatures.bfloat16, "bf16"); say(CPUFeatures.float16, "fp16"); say(CPUFeatures.virtualizationHost, "vhe")
        }

        let began = AArch64.counterValue
        guard let block = s.pointee.memory.allocate(UInt64(DeviceTreeMachine.suggestedBytes)) else {
            host.say("SWIFTOS:WARN no memory for the device graph")
            return
        }
        var arena = StorageArena(BringUp.area(block))
        guard let (described, t) = DeviceTreeMachine.discover(tree, arena: &arena) else {
            host.say("SWIFTOS:WARN device tree could not be indexed")
            return
        }
        var m = described
        let took = (AArch64.counterValue &- began) * 1000 / s.pointee.hertz
        var i = 0
        while i < s.pointee.cpuCount {
            if cpu(i).pointee[.state] == BringUpCPU.online, let k = m.cpus.index(of: cpu(i).pointee.info.affinity) {
                m.cpus.setOnline(k, true)
            }
            i += 1
        }
        let irq = IRQDispatcher(chip: BringUpIRQChip(), actions: arena.table(IRQAction.self, 16),
                                lines: arena.table(IRQLineState.self, 8))
        let slot = arena.table(BringUpDevices.self, 1)
        guard let d = slot.baseAddress, !arena.exhausted else {
            host.say("SWIFTOS:WARN device graph too large")
            return
        }
        d.initialize(to: BringUpDevices(machine: m, tree: t, arena: arena, irq: irq))
        s.pointee.devices = d

        let found = m
        host.emit { found.write(to: &$0, prefix: "SWIFTOS:") }
        host.emit { found.graph.writeSummary(to: &$0, prefix: "SWIFTOS:") }
        if plan.listDevices { host.emit(quiet: true) { found.graph.writeOrder(to: &$0, prefix: "SWIFTOS:") } }
        report("DISCOVERED") { w in w.kv("nodes", t.count); w.kv("ms", took); w.kv("online", found.cpus.online.count) }
        service()

        checkDispatch(d)
        checkDMA()
        guard plan.probe != .none else { return }
        readResourceTable(found)
        readSharedMemory(found)
        service()
        readTemperatures(found, t)
        readSwitches(found)
        service()
        guard plan.probe != .read else { return }
        askPerformance(d)
        service()
        askSecureWorld(d, bridge: plan.probe == .bridge)
    }

    /// Delivers one interrupt through the handler table.
    func checkDispatch(_ d: UnsafeMutablePointer<BringUpDevices>) {
        guard let gic = s.pointee.gic else { return }
        var line = min(gic.sharedCount, 1020) - 1
        if line == s.pointee.platform.watchdogInterrupt.number { line -= 1 }
        guard let counter = d.pointee.arena.bytes(8).baseAddress else { return }
        counter.storeBytes(of: UInt64(0), as: UInt64.self)
        let handler: IRQHandler = { context, _ in
            let a = UInt64(UInt(bitPattern: context))
            storeWord(a, loadWord(a) + 1)
            return 1
        }
        AArch64.disableIRQs()
        let status = d.pointee.irq.request(line: line, trigger: .edgeRising, owner: 1, context: counter, handler: handler)
        AArch64.enableIRQs()
        guard status == .success else { host.say("SWIFTOS:WARN interrupt handler refused"); return }
        s.pointee.gic!.raise(line)
        let a = UInt64(UInt(bitPattern: counter))
        let seen = wait(ms: 500) { loadWord(a) > 0 }
        AArch64.disableIRQs()
        _ = d.pointee.irq.release(line: line, owner: 1)
        s.pointee.gic!.giveBack(line)
        AArch64.enableIRQs()
        let n = UInt64(line)
        report(seen ? "DISPATCH_OK" : "WARN dispatch") { $0.kv("irq", n) }
    }

    func checkDMA() {
        let need = DMARequirements(translation: .identity, addressBits: 32, coherent: false)
        guard var dma = DirectDMA(backend: BringUpDMA(), requirements: need), let b = dma.allocate(bytes: 8192) else {
            host.say("SWIFTOS:DMA=none below 4 GiB")
            return
        }
        Bytes.w32(0x5a5a_a5a5, b.cpu, 0)
        dma.syncForDevice(b, .toDevice)
        dma.free(b)
        report("DMA_OK") { $0.kv("at", hex: b.device) }
    }

    // MARK: Read-only probes

    func readResourceTable(_ m: Machine) {
        guard m.fabric.resourceTable.isValid else { return }
        guard let mem = mapShared(m.fabric.resourceTable), let db = CommandDatabase(Bytes.frozen(mem)) else {
            host.say("SWIFTOS:CMDDB=unreadable")
            return
        }
        var named = 0, total = 0, i = 0
        while i < m.supplies.count {
            let s = m.supplies[i]
            if !s.group.isEmpty {
                total += 1
                if db.regulator(pmic: s.group.bytes, node: s.node.bytes) != nil { named += 1 }
            }
            i += 1
        }
        report("CMDDB") { w in
            w.kv("version", hex: UInt64(db.version)); w.kv("resources", db.count())
            w.kv("levels", db.count(.level)); w.kv("regulators", db.count(.regulator)); w.kv("bandwidth", db.count(.bandwidth))
            w.kv("supplies", named); w.kv("of", total)
        }
        if let cx = db.find("cx.lvl") {
            report("CMDDB cx.lvl") { w in
                w.kv("at", hex: UInt64(cx.address)); w.text(" corners=")
                var k = 0
                while k < cx.cornerCount { if k > 0 { w.byte(44) }; w.decimal(UInt64(Bytes.r16(cx.auxiliary, k * 2))); k += 1 }
            }
        }
    }

    func readSharedMemory(_ m: Machine) {
        guard m.fabric.sharedMemory.isValid else { return }
        guard let smem = openSharedMemory(m.fabric.sharedMemory) else {
            host.say("SWIFTOS:SMEM=unreadable")
            return
        }
        var mine = 0, items = 0, bad = 0, i = 0
        while i < smem.partitionCount {
            if let p = smem.partition(i) {
                mine += 1
                if !smem.forEachItem(p, { _ in items += 1; return true }) { bad += 1 }
            }
            i += 1
        }
        report("SMEM") { w in
            w.kv("partitions", smem.partitionCount); w.kv("ours", mine); w.kv("items", items)
            if bad > 0 { w.kv("damaged", bad) }
        }
        if let b = smem.item(137), let info = QualcommSoCInfo(b) {
            report("SOC") { w in
                w.kv("id", Int(info.id)); w.text(" rev="); w.decimal(UInt64(info.version >> 16)); w.byte(46)
                w.decimal(UInt64(info.version & 0xffff)); w.kv("family", hex: UInt64(info.family))
                w.kv("platform", Int(info.platform)); w.kv("clusters", Int(info.clusters))
                if info.chip.count > 0 { w.kv("chip", bytes: info.chip) }
            }
        }
        i = 0
        while i < m.remotes.count {
            let r = m.remotes[i]
            i += 1
            guard r.prestarted, r.stateIn != 0, let item = smem.writableItem(r.stateIn, host: r.peer),
                  let link = SMP2P(existing: item) else { continue }
            let state = link.entry("slave-kernel").map { link.value($0) }
            report("REMOTE") { w in
                w.kv("role", r.role.label); w.kv("smp2p", Int(link.version)); w.kv("entries", link.entryCount)
                if let state {
                    w.kv("state", hex: UInt64(state))
                    if let sig = r.signals.next(state, seen: 0) { w.text(sig == .fatal ? " fatal" : sig == .ready ? " ready" : "") }
                }
            }
        }
    }

    func readTemperatures(_ m: Machine, _ t: DeviceTreeIndex) {
        var zones = 0, blocks = 0, hot: Int32 = Int32.min, cold: Int32 = Int32.max, hottest = -1
        var worst = ThermalAction.cool(level: 0)
        var d = m.graph.find(compatible: "qcom,tsens-v2")
        while let x = d {
            d = m.graph.find(compatible: "qcom,tsens-v2", after: x)
            let g = m.graph[x]
            guard let n = t.cell(Int(g.source), "#qcom,sensors"), let r = mapBlock(g.descriptor.registers),
                  var sensor = TSENS(regs: r, sensors: Int(n)) else { continue }
            blocks += 1
            var i = 0
            while i < m.zones.count {
                let z = m.zones[i]
                i += 1
                guard Int(z.sensor) == x, let v = sensor.temperature(zone: Int(z.index)) else { continue }
                zones += 1
                if v > hot { hot = v; hottest = i - 1 }
                cold = min(cold, v)
                if var gov = z.governor() {
                    switch (worst, gov.update(v)) {
                    case (.shutdown, _): break
                    case (_, .shutdown): worst = .shutdown
                    case (.throttle(let a), .throttle(let b)): worst = .throttle(level: max(a, b))
                    case (_, .throttle(let b)): worst = .throttle(level: b)
                    default: break
                    }
                }
            }
        }
        guard blocks > 0 else { return }
        report("THERMAL") { w in
            w.kv("blocks", blocks); w.kv("zones", zones)
            guard hottest >= 0 else { return }
            w.text(" min="); w.signed(Int64(cold / 1000)); w.text("C max="); w.signed(Int64(hot / 1000)); w.text("C")
            w.kv("at", bytes: m.zones[hottest].name.bytes)
            switch worst {
            case .cool: w.kv("state", "ok")
            case .throttle(let l): w.kv("throttle", Int(l))
            case .shutdown: w.kv("state", "critical")
            }
        }
    }

    func readSwitches(_ m: Machine) {
        let f = m.fabric
        guard f.pins >= 0, m.switches.count > 0, m.graph[Int(f.pins)].mentions("tlmm"), f.pinCount > 0,
              let r = mapBlock(MMIORange(base: m.registers(f.pins).base, length: UInt64(f.pinCount) * 0x1000)),
              let pins = TLMM(regs: r, lines: f.pinCount, reserved: f.reservedPins.bytes) else { return }
        report("SWITCH") { w in
            var i = 0
            while i < m.switches.count {
                let s = m.switches[i]
                i += 1
                guard s.pin.controller == f.pins,
                      let g = GPIOSwitch(gpio: pins, line: s.pin.line, activeLow: s.pin.activeLow, settle: 0) else { continue }
                if s.kind == .lid { w.kv("lid", g.active ? "closed" : "open") }
                else { w.kv(s.kind.label, g.active ? "on" : "off") }
            }
        }
    }

    // MARK: Queries

    func askPerformance(_ d: UnsafeMutablePointer<BringUpDevices>) {
        let f = d.pointee.machine.fabric
        guard f.performanceMemory.isValid, f.performanceBell.isValid,
              d.pointee.machine.graph.find(compatible: "qcom,x1e80100-cpucp-mbox") != nil else { return }
        guard mapShared(f.performanceMemory) != nil, let bell = mapBlock(f.performanceBell),
              let ch = SCMIChannel(memory: BringUpRegisters(f.performanceMemory), bell: CPUCPMailbox(regs: bell),
                                   doorbell: f.performanceChannel, clock: BringUpClock()) else {
            host.say("SWIFTOS:SCMI=unmapped")
            return
        }
        var perf = SCMIPerformance(channel: ch, domains: d.pointee.arena.table(SCMIPerformanceDomain.self, 8),
                                   points: d.pointee.arena.table(OperatingPoint.self, 256))
        let vendor = perf.channel.vendor()
        let base = perf.channel.version(0x10)
        let status = perf.discover()
        let last = perf.channel.lastStatus, version = perf.version, count = perf.domains.count
        report("SCMI") { w in
            if let vendor { w.text(" vendor="); w.name(vendor) }
            if let base { w.kv("base", hex: UInt64(base)) }
            w.kv("perf", status.label)
            if status == .success { w.kv("version", hex: UInt64(version)); w.kv("domains", count) }
            else { w.text(" status="); w.signed(Int64(last)) }
        }
        var i: UInt32 = 0
        while Int(i) < count {
            let n = perf.levelCount(domain: i)
            let lo = perf.frequency(domain: i, level: 0) ?? 0, hi = perf.frequency(domain: i, level: n &- 1) ?? 0
            let now = perf.currentLevel(domain: i).flatMap { perf.frequency(domain: i, level: $0) }
            let id = i
            report("SCMI_DOMAIN") { w in
                w.kv("id", Int(id)); w.kv("levels", Int(n)); w.kv("min-mhz", lo / 1_000_000); w.kv("max-mhz", hi / 1_000_000)
                if let now { w.kv("now-mhz", now / 1_000_000) }
            }
            i += 1
        }
    }

    func askSecureWorld(_ d: UnsafeMutablePointer<BringUpDevices>, bridge: Bool) {
        let m = d.pointee.machine
        guard host.psci == .smc, m.secureWorld >= 0, m.graph[Int(m.secureWorld)].isCompatible("qcom,scm") else { return }
        var mon = CoreMonitor(conduit: BringUpSecureCalls())
        mon.busyRetries = 3
        let boot = mon.isAvailable(service: 2, command: 1)
        let status = mon.lastStatus
        guard status == 0 else { report("SCM=unavailable") { w in w.text(" status="); w.signed(Int64(status)) }; return }
        var adsp = false, cdsp = false
        var i = 0
        while i < m.remotes.count {
            let g = m.graph[Int(m.remotes[i].device)]
            if let c = StringList.item(g.compatibles.bytes, 0), let ids = QualcommRemoteIDs(compatible: c) {
                if ids.role == .audio { adsp = mon.supportsPeripheral(ids.image) }
                if ids.role == .compute { cdsp = mon.supportsPeripheral(ids.image) }
            }
            i += 1
        }
        let tee = QTEEClient<BringUpSecureCalls>.isPresent(&mon)
        report("SCM") { w in
            w.kv("pas", boot ? 1 : 0); w.kv("adsp", adsp ? 1 : 0); w.kv("cdsp", cdsp ? 1 : 0); w.kv("qtee", tee ? 1 : 0)
        }
        guard m.tpm == .trustedApplication else { return }
        if !askFirmwareTPM(d, mon, bridge: bridge) && tee { askTPM(d, mon, bridge: bridge) }
    }

    /// Whether firmware reserved `r` and nothing here uses it.
    func isFirmwareWindow(_ r: MMIORange) -> Bool {
        let rec = host.record
        guard let map = EFIMemoryMap(bytes: BringUp.view(rec.memoryMap), descriptorSize: rec.descriptorSize) else { return false }
        var a = r.base
        while a < r.base + r.length { if s.pointee.map.entry(for: a) != nil { return false }; a += 4096 }
        var i = 0
        while i < map.count {
            if let g = map.region(at: i), g.rawType == 0, HandoffRecord.contains(g.range, r) { return true }
            i += 1
        }
        return false
    }

    /// Tries the TPM application that retail firmware loads. False when
    /// this machine has none.
    func askFirmwareTPM(_ d: UnsafeMutablePointer<BringUpDevices>, _ monitor: CoreMonitor, bridge: Bool) -> Bool {
        var mon = monitor
        let version = mon.qseecomVersion() ?? 0
        let code = mon.tpmBackendCode() ?? 0
        let backendKind = QualcommTPMBackend(rawValue: code)
        report("QSEECOM") { w in
            w.kv("version", hex: UInt64(version))
            if let backendKind { w.kv("tpm", backendKind.label) } else { w.kv("tpm", hex: UInt64(code)) }
        }
        guard backendKind == .firmware else { return false }
        let backend = BringUpDMA()
        guard let mem = backend.allocate(bytes: UInt64(QSEECOMClient<BringUpSecureCalls>.memoryBytes),
                                         alignment: 4096, below: UInt64.max) else { return true }
        backend.clean(mem)
        var shared: UInt64?, window: UInt64 = 0
        if bridge {
            let st = mon.enableSharedBridges()
            if st == .success { shared = mon.createSharedBridge(MMIORange(base: mem.physical, length: mem.length)) }
            let made = shared != nil, last = mon.lastStatus
            report("SCM_BRIDGE") { w in w.kv("enable", st.label); w.kv("created", made ? 1 : 0); w.text(" status="); w.signed(Int64(last)) }
        }
        defer {
            var keep = false
            if window != 0 && mon.deleteSharedBridge(window) != .success { host.say("SWIFTOS:WARN TPM window stays shared") }
            if let shared, mon.deleteSharedBridge(shared) != .success { keep = true }
            if !keep { backend.free(mem) }
        }
        guard let client = QSEECOMClient(monitor: mon, memory: mem) else { return true }
        var t = QSEECOMTPMTransport(client: client)
        func failed(_ step: StaticString, _ st: DriverStatus, _ t: QSEECOMTPMTransport<BringUpSecureCalls>) {
            report("TPM=unavailable") { w in
                w.kv(step, st.label); w.text(" status="); w.signed(Int64(t.client.monitor.lastStatus))
                w.kv("result", hex: UInt64(t.client.lastResult)); w.kv("type", hex: t.client.lastType)
                if t.window.isValid { w.kv("at", hex: t.window.base) }
            }
        }
        let found = t.locate()
        guard found == .success else { failed("open", found, t); return true }
        guard isFirmwareWindow(t.window), let area = mapShared(t.window) else { failed("map", .denied, t); return true }
        if bridge {
            guard let h = mon.shareFirmwareWindow(t.window) else { failed("share", .denied, t); return true }
            window = h
        }
        let attached = t.attach(area)
        guard attached == .success else { failed("attach", attached, t); return true }
        let tv = t.version, at = t.window.base
        guard var tpm = TPM2Client(transport: GuardedTPMTransport(t), scratch: d.pointee.arena.bytes(8192)) else { return true }
        if !reportTPM(&tpm, d, kind: "firmware", version: tv, at: at) {
            let inner = tpm.transport.inner
            failed("call", inner.lastStatus, inner)
        }
        return true
    }

    func askTPM(_ d: UnsafeMutablePointer<BringUpDevices>, _ monitor: CoreMonitor, bridge: Bool) {
        var mon = monitor
        let backend = BringUpDMA()
        guard let mem = backend.allocate(bytes: 16384, alignment: 4096, below: UInt64.max),
              let req = mem.slice(0, 12288), let cb = mem.slice(12288, 4096) else { return }
        backend.clean(mem)
        var first: UInt64?, second: UInt64?
        if bridge {
            let s = mon.enableSharedBridges()
            if s == .success {
                first = mon.createSharedBridge(MMIORange(base: req.physical, length: req.length))
                second = mon.createSharedBridge(MMIORange(base: cb.physical, length: cb.length))
            }
            let made = first != nil && second != nil, st = mon.lastStatus
            report("SCM_BRIDGE") { w in w.kv("enable", s.label); w.kv("created", made ? 1 : 0); w.text(" status="); w.signed(Int64(st)) }
        }
        defer {
            var keep = false
            if let first, mon.deleteSharedBridge(first) != .success { keep = true }
            if let second, mon.deleteSharedBridge(second) != .success { keep = true }
            if !keep { backend.free(mem) }
        }
        guard var client = QTEEClient(monitor: mon, request: req, callback: cb) else { return }
        let v = client.version()
        let st = client.monitor.lastStatus, res = client.lastResult, type = client.lastType, calls = client.callbacks
        report("QTEE") { w in
            if let v {
                w.text(" version="); w.decimal(UInt64((v >> 22) & 0xff)); w.byte(46)
                w.decimal(UInt64((v >> 12) & 0xff)); w.byte(46); w.decimal(UInt64(v & 0xfff))
            } else {
                w.text(" status="); w.signed(Int64(st)); w.kv("type", type); w.text(" result="); w.signed(Int64(res))
            }
            if calls > 0 { w.kv("callbacks", calls) }
        }
        guard v != nil || st == 0 else { return }
        service()

        var t = QTEETPMTransport(invoker: client)
        let opened = t.open()
        guard opened == .success else {
            let st = t.invoker.monitor.lastStatus, res = t.invoker.lastResult
            report("TPM=unavailable") { w in
                w.kv("open", opened.label); w.text(" status="); w.signed(Int64(st)); w.text(" result="); w.signed(Int64(res))
            }
            return
        }
        let kind: StaticString = t.kind == .firmware ? "firmware" : "discrete", tv = t.version
        guard var tpm = TPM2Client(transport: GuardedTPMTransport(t), scratch: d.pointee.arena.bytes(8192)) else {
            t.close(); return
        }
        _ = reportTPM(&tpm, d, kind: kind, version: tv, at: 0)
        var inner = tpm.transport.inner
        inner.close()
    }

    /// Callers pass a guarded transport, so only read-only commands reach
    /// the TPM and measurements other systems rely on stay as they were.
    func reportTPM<T: TPMTransport>(_ tpm: inout TPM2Client<GuardedTPMTransport<T>>, _ d: UnsafeMutablePointer<BringUpDevices>,
                                    kind: StaticString, version tv: UInt32, at: UInt64) -> Bool {
        let id = tpm.identity()
        guard id != nil else { host.say("SWIFTOS:TPM=silent"); return false }
        let clock = tpm.readClock()
        let out = d.pointee.arena.bytes(64)
        let random = tpm.getRandom(into: Bytes.part(out, 0, 16))
        let pcr = tpm.readPCR(0, into: Bytes.part(out, 32, 32))
        report("TPM_OK") { w in
            w.kv("kind", kind); w.kv("service", hex: UInt64(tv))
            if at != 0 { w.kv("at", hex: at) }
            if let id {
                w.text(" vendor=")
                var k = 3
                while k >= 0 {
                    let c = UInt8(truncatingIfNeeded: id.manufacturer >> UInt32(k * 8))
                    if c > 32 && c < 127 { w.byte(c) }
                    k -= 1
                }
                w.kv("rev", Int(id.revision)); w.kv("fw", hex: id.firmware); w.kv("pcrs", Int(id.pcrCount))
                w.kv("owner", id.ownerSet ? 1 : 0)
            }
            if let clock { w.kv("resets", Int(clock.resetCount)) }
            if case .success(let n) = random { w.kv("random", n) }
            if case .success = pcr { w.text(" pcr0="); w.dump(Bytes.part(Bytes.frozen(out), 32, 8)) }
        }
        Bytes.wipe(out)
        return true
    }
}
