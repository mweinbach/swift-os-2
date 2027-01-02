import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("arch_handoff_load") private func loadWord(_ address: UInt64) -> UInt64
@_silgen_name("arch_handoff_store") private func storeWord(_ address: UInt64, _ value: UInt64)

/// What one coprocessor boot borrows from the platform.
struct CoreBootLink: HexagonBootLink {
    var bell: IPCC<BringUpRegisters>
    var lock: TCSRMutex<BringUpRegisters>
    let alwaysOn: UnsafeMutablePointer<CoreAOSS>?
    let power: UnsafeMutablePointer<CoreRPMh>
    let path: GlymurBusPath
    let unit: CoreIOMMU?
    let stream: UInt32
    /// Further streams of the same coprocessor.
    var extra = InlineArray<3, UInt32>(repeating: 0)
    var extras = 0
    /// Count of watchdog interrupts.
    let watchdog: UInt64
    var domain: UInt32?
    var owned: FixedList<DMABuffer>

    mutating func ring(_ c: UInt32) { _ = bell.send(channel: c, message: 0) }
    func tellAlwaysOn(_ t: UnsafeRawBufferPointer) -> DriverStatus { alwaysOn?.pointee.send(t) ?? .notReady }
    mutating func breakLock(owner: UInt32) { _ = lock.breakLock(heldBy: owner) }

    func voteBandwidth(_ on: Bool) -> DriverStatus {
        guard on else { _ = power.pointee.release(path); _ = power.pointee.release(.crypto); return .success }
        let s = power.pointee.hold(path)
        guard s == .success else { return s }
        // The secure world checks images with the crypto engine.
        _ = power.pointee.hold(.crypto)
        return .success
    }

    func takeWatchdog() -> Bool {
        guard watchdog != 0, loadWord(watchdog) != 0 else { return false }
        storeWord(watchdog, 0)
        return true
    }

    mutating func setAddressSpace(_ on: Bool) -> DriverStatus {
        guard let unit else { return .unsupported }
        if on {
            if domain != nil { return .success }
            guard let d = unit.createDomain() else { return .exhausted }
            let s = unit.attach(stream: stream, to: d)
            guard s == .success else { _ = unit.destroyDomain(d); return s }
            var i = 0
            while i < extras {
                let r = unit.attach(stream: extra[i], to: d)
                if r != .success {
                    while i > 0 { i -= 1; _ = unit.detach(stream: extra[i]) }
                    _ = unit.detach(stream: stream); _ = unit.destroyDomain(d)
                    return r
                }
                i += 1
            }
            domain = d
            return .success
        }
        guard let d = domain else { return .success }
        var k = 0
        while k < extras {
            let r = unit.detach(stream: extra[k])
            guard r == .success else { return r }
            k += 1
        }
        let s = unit.detach(stream: stream)
        guard s == .success else { return s }
        _ = unit.destroyDomain(d)
        domain = nil
        var i = 0
        while let b = owned.at(i) { BringUpDMA().free(b); i += 1 }
        owned.removeAll()
        return .success
    }

    func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        mapMemory(device: device, physical: physical, length: length, access: access, flags: 0)
    }

    func mapMemory(device: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess, flags: UInt32) -> DriverStatus {
        guard let unit, let d = domain else { return .notReady }
        // The coprocessor runs its code through this mapping.
        let kind: IOPageTableMemory = flags & 16 != 0 ? .device : flags & 4 != 0 ? .cached : .uncached
        let a = IOPageTableAttributes(access, memory: kind, executable: flags & 8 == 0, privileged: flags & 32 != 0)
        let s = unit.map(domain: d, deviceAddress: device, physicalAddress: physical, length: length, attributes: a)
        return s == .success ? unit.invalidate(domain: d) : s
    }

    func unmapMemory(device: UInt64, length: UInt64) {
        if let unit, let d = domain { _ = unit.unmap(domain: d, deviceAddress: device, length: length) }
    }

    func setCPUAccess(_ region: MMIORange, _ on: Bool) -> DriverStatus {
        guard let k = BringUpDrivers.current else { return .notReady }
        return (on ? k.map(region, .uncached) : k.unmap(region)) ? .success : .fault
    }

    mutating func carveout(_ length: UInt64) -> UInt64? {
        guard length <= 256 << 20, !owned.isFull,
              let b = BringUpDMA().allocate(bytes: length, alignment: 4096, below: .max) else { return nil }
        BringUpDMA().clean(b)
        owned.append(b)
        return b.physical
    }
}

typealias CoreBoot = QualcommRemoteBoot<BringUpSecureCalls, HexagonBootHost<CoreResources, CoreBootLink>, BringUpDriverClock>
typealias CoreRouter = QRTRLink<CoreChannel>

/// A channel whose waits also answer the coprocessor's service lookups.
struct CoreDSPChannel: MessageChannel {
    var inner: CoreChannel
    let dsp: UnsafeMutablePointer<BringUpDSP>
    mutating func send(_ m: UnsafeRawBufferPointer) -> DriverStatus { inner.send(m) }
    mutating func receive(into b: UnsafeMutableRawBufferPointer) -> Int? {
        dsp.pointee.mapper?.poll()
        return inner.receive(into: b)
    }
}

struct BringUpDSP {
    var cpu: RemoteProcessor<CoreBoot>
    var link: CoreLink
    var router: UnsafeMutablePointer<CoreRouter>?
    var mapper: HexagonDomainMapper<CoreChannel>?
    var control: HexagonSubsystemControl<CoreChannel, BringUpDriverClock>?
    var line: UInt32 = 0
    var next: UInt64 = 0

    var running: Bool { cpu.state == .running }

    mutating func serve() {
        link.poll()
        guard let router else { return }
        router.pointee.pump()
        mapper?.poll()
    }
}

typealias CoreRPC = FastRPCDriver<CoreDSPChannel, BringUpDriverClock, CoreDMA, BringUpFirmware>
typealias CoreNeural = HexagonNeuralEngine<CoreRPC, NeuralBufferTable>

struct BringUpNeural {
    var dsp: UnsafeMutablePointer<BringUpDSP>
    var engine: CoreNeural
    let session: UInt32
}

extension BringUpDrivers {
    /// Boots a coprocessor once and connects its message links.
    func dsp(_ role: RemoteProcessorRole) -> UnsafeMutablePointer<BringUpDSP>? {
        let compute = role == .compute
        if let k = compute ? d.pointee.shared.compute : d.pointee.shared.audio { return k.pointee.running ? k : nil }
        let t = tree, name = role.label
        guard var r = machine.remote(role), let n = node(r.device), let c = t.string(n, "compatible"),
              let profile = HexagonBootProfile(compatible: c), var mon = secureMonitor() else {
            failed("DSP", "find", .unsupported) { $0.kv("role", name) }; return nil
        }
        // Reference images are tried only when asked for.
        if wants("reffw") { r.firmware = GraphText(); r.treeFirmware = GraphText() }
        guard let image = HexagonBootImage(store: firmware, remote: r, profile: profile) else {
            let want = r.firmware.isEmpty ? Bytes.view(profile.firmware) : r.firmware.bytes
            failed("DSP", "firmware", .notReady) { w in w.kv("role", name); w.kv("need", bytes: want) }
            return nil
        }
        guard let power = rpmh(), let res = resources(n).live, var link = coprocessor(r) else {
            failed("DSP", "platform", .unsupported) { $0.kv("role", name) }; return nil
        }
        guard !isRAM(r.memory), !r.treeMemory.isValid || !isRAM(r.treeMemory), let mem = memory(r.memory) else {
            failed("DSP", "region", .denied) { w in w.kv("role", name); w.kv("at", hex: r.memory.base) }; return nil
        }
        let region = DMABuffer(cpu: mem, physical: r.memory.base)
        var treeRegion: DMABuffer?
        if r.treeMemory.isValid {
            guard let m = memory(r.treeMemory) else { failed("DSP", "region"); return nil }
            treeRegion = DMABuffer(cpu: m, physical: r.treeMemory.base)
        }
        let direct = core.host.record.exceptionLevel >= 2
        mark("DSP", "bridges")
        var unit: CoreIOMMU?, stream: UInt32 = 0
        if direct {
            let s = mon.enableSharedBridges()
            if s != .success { failed("DSP", "bridges", s) }
            if let owner = t.reference(n, "iommus"), let id = t.cell(n, "iommus", 1) {
                mark("DSP", "iommu")
                unit = iommu(owner)
                stream = SMMUv2Stream.encode(id: id, mask: t.cell(n, "iommus", 2) ?? 0)
            }
        }
        guard let meta = core.s.pointee.memory.takeDetached(UInt64(CoreBoot.metadataBytes)),
              let scratch = BringUpDMA().allocate(bytes: UInt64(HexagonBootOptions.roomyTableBytes), alignment: 4096, below: .max)
        else { failed("DSP", "memory", .exhausted); return nil }
        BringUpDMA().clean(scratch)

        var dog: UInt64 = 0, line: UInt32 = 0
        if r.watchdog.domain == .system, let w = bytes(8).baseAddress {
            let handler: IRQHandler = { c, _ in let a = UInt64(UInt(bitPattern: c)); storeWord(a, loadWord(a) + 1); return 1 }
            AArch64.disableIRQs()
            let s = d.pointee.devices.pointee.irq.request(line: r.watchdog.number, trigger: .edgeRising, owner: 2, context: w, handler: handler)
            AArch64.enableIRQs()
            if s == .success { dog = UInt64(UInt(bitPattern: w)); line = r.watchdog.number }
        }

        // Until the coprocessor votes for itself its rails run at the top.
        mark("DSP", "rails", UInt64(line))
        var i = 0
        while i < profile.domainCount { _ = res.setPerformanceLevel(profile.domain(i), level: 0xffff); i += 1 }
        var boot = CoreBootLink(bell: link.bell, lock: link.lock, alwaysOn: alwaysOn(), power: power,
                                path: compute ? .compute : .audio, unit: unit, stream: stream, watchdog: dog,
                                owned: FixedList(table(DMABuffer.self, 32)))
        while unit != nil, boot.extras < 3, let owner = t.reference(n, "iommus"),
              t.reference(n, "iommus", (boot.extras + 1) * 3) == owner, let id = t.cell(n, "iommus", (boot.extras + 1) * 3 + 1) {
            boot.extra[boot.extras] = SMMUv2Stream.encode(id: id, mask: t.cell(n, "iommus", (boot.extras + 1) * 3 + 2) ?? 0)
            boot.extras += 1
        }
        let host = HexagonBootHost(resources: CoreResources.tree(res), link: boot, profile: profile, bell: r.stateBell)
        mark("DSP", "setup")
        var lock = link.lock
        guard wait(ms: 1000, { lock.tryLock() }) else { failed("DSP", "lock", .timedOut); return nil }
        var made = CoreBoot(remote: r, profile: profile, image: image, monitor: mon, host: host, clock: clock,
                            memory: link.memory, region: region, treeMemory: treeRegion, scratch: scratch, direct: direct,
                            metadata: DMABuffer(cpu: BringUp.area(meta), physical: meta.base))
        AArch64.synchronizeData()
        lock.unlock()
        made?.options.mapStorage = table(UInt64.self, 2048)
        if d.pointee.tracing {
            made?.options.progress = { s, v in
                guard let k = BringUpDrivers.current else { return }
                if let step = HexagonBootStep(rawValue: s) { k.mark("DSP", step.label, v) }
                else if k.wants("dspmaps") { k.mark("DSP", "map", v) }
            }
        }
        guard let made else { failed("DSP", "setup", .invalidArgument) { $0.kv("role", name) }; return nil }
        mark("DSP", "prepare")
        var s = withArena { link.prepare(arena: &$0) }
        guard s == .success else { failed("GLINK", link.step.label, s); return nil }
        link.timeoutMicroseconds = 5_000_000
        var cpu = RemoteProcessor(platform: made, role: role, memory: region)
        cpu.recoveryLimit = 0
        guard let k = place(BringUpDSP(cpu: cpu, link: link, line: line)) else { return nil }
        if compute { d.pointee.shared.compute = k } else { d.pointee.shared.audio = k }
        _ = keep("dsp", k, poll: { BringUpDrivers.current?.pollDSP($0.assumingMemoryBound(to: BringUpDSP.self)) },
                 stop: { BringUpDrivers.current?.stopDSP($0.assumingMemoryBound(to: BringUpDSP.self)) ?? false })

        let began = now()
        s = k.pointee.cpu.boot(image.firmware)
        let took = (now() - began) / 1000
        describe(k, s, took)
        guard s == .success else { _ = stopDSP(k); return nil }

        mark("DSP", "connect")
        s = k.pointee.link.connect()
        guard s == .success else {
            let l = k.pointee.link
            failed("GLINK", l.step.label, s) { describe(l, &$0) }
            _ = stopDSP(k)
            return nil
        }
        if let ch = k.pointee.link.open(CoreRouter.channelName, storage: bytes(16 * 4096), slots: 16),
           let q = withArena({ CoreRouter(link: ch, arena: &$0) }), let router = place(q) {
            k.pointee.router = router
            k.pointee.mapper = withArena { HexagonDomainMapper(link: router, arena: &$0) }
            k.pointee.control = withArena { HexagonSubsystemControl(link: router, clock: clock, profile: profile, arena: &$0) }
            _ = k.pointee.mapper?.start()
            _ = router.pointee.start()
        } else { failed("QRTR", "open", .timedOut) { $0.kv("role", name) } }
        _ = wait(ms: 500) { k.pointee.serve(); return false }
        listChannels(k.pointee.link)
        if let q = k.pointee.router?.pointee {
            let lookups = k.pointee.mapper?.lookups ?? 0
            report("QRTR") { w in
                w.kv("role", name); w.kv("peer", hex: UInt64(q.peer)); w.kv("lookups", lookups); w.text(" services=")
                var j = 0, first = true
                while let v = q.services.at(j) {
                    j += 1
                    if v.local { continue }
                    if !first { w.byte(44) }
                    first = false
                    w.hex(UInt64(v.service)); w.byte(47); w.decimal(UInt64(v.instance >> 8))
                }
            }
        }
        return k
    }

    func describe(_ k: UnsafeMutablePointer<BringUpDSP>, _ s: DriverStatus, _ ms: UInt64, resources: Bool = true) {
        let c = k.pointee.cpu, b = c.platform
        let why = s == .success ? nil : b.crashReason()
        report("DSP") { w in
            w.kv("role", c.role.label); w.kv("status", s.label); w.kv("step", b.step.label); w.kv("ms", ms)
            w.kv("maps", b.mappedCount); w.kv("table", hex: b.tableDetail)
            if let v = b.state() { w.kv("state", hex: UInt64(v)) }
            if b.host.failed.utf8CodeUnitCount > 0 { w.kv("res", b.host.failed) }
            if b.monitor.lastStatus != 0 { w.text(" scm="); w.signed(Int64(b.monitor.lastStatus)) }
            if let l = c.lastSignal { w.kv("signal", Int(l.rawValue)) }
            if let why { w.kv("reason", bytes: Bytes.part(why, 0, min(why.count, 200))) }
        }
        var shown = resources ? 0 : 300
        b.forEachResource { type, da, pa, len, flags, name in
            shown += 1
            // The whole table would fill the log.
            guard shown <= (s != .success ? 300 : 8) else { return }
            line(quiet: true) { w in
                w.text("DSPRES"); w.kv("type", Int(type)); w.kv("da", hex: UInt64(da)); w.kv("pa", hex: UInt64(pa))
                w.kv("len", hex: UInt64(len)); w.kv("flags", hex: UInt64(flags)); w.kv("name", bytes: name)
            }
        }
        d.pointee.shared.iommus?.pointee.collect()
    }

    func channel(_ k: UnsafeMutablePointer<BringUpDSP>, _ name: StaticString, slots: Int, size: Int) -> CoreDSPChannel? {
        let store = bytes(slots * size)
        guard let h = k.pointee.link.host, let id = h.pointee.open(name, storage: store, slots: slots) else { return nil }
        guard wait(ms: 5000, { k.pointee.serve(); return h.pointee.isOpen(id) || h.pointee.faulted }), h.pointee.isOpen(id) else {
            _ = h.pointee.close(id)
            return nil
        }
        return CoreDSPChannel(inner: CoreChannel(host: h, id: id), dsp: k)
    }

    func pollDSP(_ k: UnsafeMutablePointer<BringUpDSP>) {
        let t = now()
        guard t >= k.pointee.next, k.pointee.running else { return }
        k.pointee.next = t + 2000
        k.pointee.serve()
        _ = k.pointee.cpu.poll()
        if !k.pointee.running { describe(k, .fault, 0, resources: false) }
    }

    func stopDSP(_ k: UnsafeMutablePointer<BringUpDSP>) -> Bool {
        if k.pointee.running {
            if let m = k.pointee.mapper, m.failures > 0 {
                let f = m.lastFailure
                report("DSP") { w in w.kv("failed", bytes: f.domain); w.kv("reason", bytes: f.reason) }
            }
            if k.pointee.control?.shutdown() == .success {
                _ = wait(ms: 3000) { k.pointee.serve(); return k.pointee.cpu.platform.shutdownAcknowledged }
            }
            k.pointee.cpu.timeoutMilliseconds = 2000
            _ = k.pointee.cpu.shutdown()
        }
        if k.pointee.cpu.state == .crashed { _ = k.pointee.cpu.clear() }
        let l = k.pointee.line
        if l != 0 {
            AArch64.disableIRQs()
            _ = d.pointee.devices.pointee.irq.release(line: l, owner: 2)
            core.s.pointee.gic!.giveBack(l)
            AArch64.enableIRQs()
            k.pointee.line = 0
        }
        return k.pointee.cpu.state == .offline
    }

    func describe(_ r: CoreRPC) {
        let c = r.capabilities
        report("FASTRPC") { w in
            w.kv("step", Int(r.step.rawValue)); w.kv("status", r.lastStatus.label)
            if r.lastCode != 0 { w.kv("code", hex: UInt64(UInt32(bitPattern: r.lastCode))) }
            if c.reported {
                w.kv("arch", hex: UInt64(c.architecture)); w.kv("hvx", Int(c.hvx128)); w.kv("hmx", Int(c.hmxDepth))
                w.kv("vtcm-kib", UInt64(c.vtcmPageBytes) * UInt64(c.vtcmPages) / 1024)
                w.kv("unsigned", c.unsignedProcesses ? 1 : 0)
            }
            if r.reverseCalls > 0 {
                w.kv("calls", r.reverseCalls); w.kv("last", hex: UInt64(r.lastReverse.handle) << 32 | UInt64(r.lastReverse.scalars))
                if r.lastReverse.status != 0 { w.kv("rev", hex: UInt64(UInt32(bitPattern: r.lastReverse.status))) }
            }
            if r.processState != 0 { w.kv("state", Int(r.processState)) }
            if r.strayReplies > 0 {
                w.kv("stray", r.strayReplies); w.kv("ctx", hex: r.lastStray.context); w.kv("st", hex: r.lastStray.status)
                w.kv("len", r.lastStray.bytes)
            }
            if r.log.count > 0 { w.kv("log", bytes: Bytes.part(r.log, 0, min(r.log.count, 200))) }
            if r.missingFile.count > 0 { w.kv("missing", bytes: r.missingFile) }
            if r.loadMessage.count > 0 { w.kv("error", bytes: Bytes.part(r.loadMessage, 0, min(r.loadMessage.count, 160))) }
        }
    }

    /// Runs the check graph on the CPU, or on the compute DSP.
    func startNeural() -> Bool {
        guard let check = withArena({ NeuralCheck(arena: &$0) }) else { return failed("NPU", "graph", .invalidArgument) }
        let store = bytes(NeuralCheck.bytes), work = bytes(NeuralCheck.bytes)
        guard var ref = withArena({ NeuralReferenceEngine(buffers: check.buffers, storage: store, workspace: work, tables: &$0) })
        else { return false }
        var began = now()
        let cpu = check.run(&ref), cpuTime = now() - began
        report("NPU") { w in w.kv("cpu", cpu.label); w.kv("us", cpuTime) }
        guard cpu == .success else { return false }
        if wants("npucpu") { return true }

        let t = tree
        guard let r = machine.remote(.compute), let n = node(r.calls), let c = t.property(n, "compatible"),
              let label = t.string(n, "label"), let platform = FastRPCPlatform(compatible: c, label: label) else {
            return failed("NPU", "find", .unsupported)
        }
        var bank: Int?
        t.forEachChild(n) { b in if bank == nil && t.isCompatible(b, "qcom,fastrpc-compute-cb") && t[b].enabled { bank = b } }
        guard let bank, let stream = t.cell(bank, "reg") else { return failed("NPU", "bank", .unsupported) }
        guard let k = dsp(.compute) else { return false }
        guard let ch = channel(k, FastRPCWire.channelName, slots: 16, size: 256) else { return failed("NPU", "channel", .timedOut) }
        let mem = dma(bank)
        guard mem.isUsable else { return false }
        // The DSP runs the process out of this memory.
        let exec = mem.allowExecution()
        guard exec == .success else { return failed("NPU", "execute", exec) }
        var cfg = FastRPCConfig()
        cfg.allowBuiltInShell = wants("builtinshell")
        let fw = firmware
        guard var rpc = withArena({ CoreRPC(channel: ch, clock: clock, dma: mem, store: fw, stream: stream, platform: platform,
                                            config: cfg, arena: &$0) }) else { return failed("NPU", "rpc", .invalidArgument) }
        guard let session = rpc.openSession() else {
            describe(rpc)
            _ = k.pointee.cpu.poll()
            describe(k, k.pointee.running ? .success : .fault, 0, resources: false)
            return false
        }
        describe(rpc)
        guard let a = rpc.allocateShared(bytes: 4096), let b = rpc.allocateShared(bytes: 4096),
              let e = withArena({ CoreNeural(calls: rpc, buffers: check.buffers, storage: a.buffer, workspace: b.buffer,
                                             tables: &$0, session: session) }),
              let engine = place(BringUpNeural(dsp: k, engine: e, session: session)) else {
            describe(rpc); rpc.closeSession(session); return failed("NPU", "memory", .exhausted)
        }
        _ = keep("npu", engine, poll: { c in
            let e = c.assumingMemoryBound(to: BringUpNeural.self)
            if e.pointee.dsp.pointee.running { e.pointee.engine.calls.poll() }
        }, stop: { c in
            let e = c.assumingMemoryBound(to: BringUpNeural.self)
            if e.pointee.dsp.pointee.running {
                e.pointee.engine.stop()
                e.pointee.engine.calls.closeSession(e.pointee.session)
            }
            return true
        })
        var s = engine.pointee.engine.start()
        if s == .success {
            _ = engine.pointee.engine.setPowerHint(.burst)
            began = now()
            s = check.run(&engine.pointee.engine)
        }
        let took = now() - began, x = engine.pointee.engine
        report("NPU") { w in
            w.kv("dsp", s.label); w.kv("us", took); w.kv("step", Int(x.step.rawValue)); w.kv("status", x.lastStatus.label)
            if x.lastCode != 0 { w.kv("code", hex: UInt64(UInt32(bitPattern: x.lastCode))) }
        }
        if s != .success { describe(x.calls) }
        return s == .success
    }
}
