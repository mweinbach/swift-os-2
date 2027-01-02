import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreAOSS = AOSSMailbox<BringUpRegisters, IPCC<BringUpRegisters>, BringUpDriverClock>
typealias CoreGPUSMMU = AdrenoSMMU<BringUpRegisters, CoreTables, BringUpDriverClock>

/// The always-on mailbox, shared by every driver that talks to it.
struct CoreAlwaysOn: AdrenoAlwaysOn {
    var box: UnsafeMutablePointer<CoreAOSS>?
    func send(_ text: StaticString) -> DriverStatus { box?.pointee.send(text) ?? .unsupported }
}

typealias CoreGPUPlatform = AdrenoSecurePlatform<BringUpSecureCalls, CoreAlwaysOn>
typealias CoreGPU = AdrenoGPU<BringUpRegisters, BringUpDriverClock, CoreResources, BringUpDeviceDMA, CoreGPUSMMU, CoreGPUPlatform>

struct BringUpGPU {
    var gpu: CoreGPU
    var smmu: UnsafeMutablePointer<CoreSMMUv2>
    var power: CoreResources
}

extension BringUpDrivers {
    func commandTable() -> CommandDatabase? {
        let r = machine.fabric.resourceTable
        guard r.isValid, let m = memory(r) else { return nil }
        return CommandDatabase(Bytes.frozen(m))
    }

    func secureMonitor() -> CoreMonitor? {
        let m = machine
        guard core.host.psci == .smc, m.secureWorld >= 0, m.graph[Int(m.secureWorld)].isCompatible("qcom,scm") else { return nil }
        return CoreMonitor(conduit: BringUpSecureCalls())
    }

    func alwaysOn() -> UnsafeMutablePointer<CoreAOSS>? {
        if let a = d.pointee.shared.alwaysOn { return a }
        let t = tree
        guard let n = t.find("qcom,aoss-qmp"), let regs = registers(n), let b = t.reference(n, "mboxes"),
              let bell = registers(b), let client = t.cell(n, "mboxes", 1), let signal = t.cell(n, "mboxes", 2) else { return nil }
        let ch = IPCC<BringUpRegisters>.channel(client: UInt16(truncatingIfNeeded: client), signal: UInt16(truncatingIfNeeded: signal))
        guard var box = CoreAOSS(regs: regs, bell: IPCC(regs: bell), bellChannel: ch, clock: clock) else {
            failed("AOSS", "probe", .unsupported); return nil
        }
        let s = box.open()
        guard s == .success, let a = place(box) else { failed("AOSS", "open", s); return nil }
        d.pointee.shared.alwaysOn = a
        _ = keep("aoss", a, stop: { $0.assumingMemoryBound(to: CoreAOSS.self).pointee.close(); return true })
        return a
    }

    func reserved(_ prefix: StaticString) -> MMIORange? {
        let t = tree
        guard let r = t.child(0, "reserved-memory") else { return nil }
        var found: MMIORange?
        t.forEachChild(r) { c in if found == nil && Bytes.hasPrefix(t.name(c), prefix) { found = t.range(c) } }
        return found
    }

    func startGPU() -> Bool {
        let t = tree
        guard let n = t.find("qcom,adreno-44070001"), let g = t.reference(n, "qcom,gmu"), let u = t.reference(n, "iommus"),
              let gpu = registers(n, named: "kgsl_3d0_reg_memory"), let side = registers(n, named: "cx_mem"),
              let gmu = registers(g), let mregs = registers(u), let mon = secureMonitor() else {
            return failed("GPU", "find", .unsupported)
        }
        guard firmware.image(CoreGPU.gmuFirmware) != nil else { return failed("GPU", "firmware", .notReady) }
        guard let db = commandTable(), let rails = AdrenoRails(db), let votes = AdrenoVotes(rails: rails) else {
            return failed("GPU", "votes", .unsupported)
        }
        let level = UInt8(truncatingIfNeeded: core.host.record.exceptionLevel)
        var zap: DMABuffer?
        if level < 2, let r = reserved("gpu-microcode"), let m = memory(r) { zap = DMABuffer(cpu: m, physical: r.base) }
        guard let exit = AdrenoSecureExit.choose(entryLevel: level, zapRegion: zap) else { return failed("GPU", "zap", .unsupported) }

        vote(n)
        requireReset()
        // The SMMU holds the GPU's power domain up for as long as it runs.
        var power = resources(u)
        var s = CoreSMMUv2.powerOn(&power, variant: .adreno)
        guard s == .success else { return failed("GPU", "smmu-power", s) }
        var o = SMMUv2Options(mode: .reset, coherentWalk: t[u].coherent)
        o.maxDomains = 4
        let tables = CoreTables(BringUpDMA(), coherent: t[u].coherent)
        guard let made = withArena({ CoreSMMUv2(regs: mregs, memory: tables, clock: clock, variant: .adreno, options: o, arena: &$0) }),
              let smmu = place(made) else {
            CoreSMMUv2.powerOff(&power, variant: .adreno)
            return failed("GPU", "smmu", .unsupported)
        }
        s = smmu.pointee.start()
        block { smmu.pointee.describe(&$0) }
        guard s == .success else { CoreSMMUv2.powerOff(&power, variant: .adreno); return false }

        var c = AdrenoConfiguration(secureExit: exit)
        c.gpuStream = t.cell(n, "iommus", 1) ?? 0
        c.gpuSecondStream = t.cell(n, "iommus", 4)
        c.gmuStream = t.cell(g, "iommus", 1) ?? 5
        let mmu = CoreGPUSMMU(smmu, shared: wants("gpushared"), enforcePrivilege: !wants("gpunopriv"))
        let platform = CoreGPUPlatform(monitor: mon, alwaysOn: CoreAlwaysOn(box: wants("noacd") ? nil : alwaysOn()))
        let res = resources(g), fw = firmware
        guard let drv = withArena({ CoreGPU(gpu: gpu, gmu: gmu, side: side, resources: res,
                                            dma: BringUpDeviceDMA(limit: 1 << 40), iommu: mmu, platform: platform,
                                            clock: clock, firmware: fw, votes: votes, configuration: c, arena: &$0) }),
              let k = place(BringUpGPU(gpu: drv, smmu: smmu, power: power)) else {
            _ = smmu.pointee.stop(); CoreSMMUv2.powerOff(&power, variant: .adreno)
            return failed("GPU", "setup", .invalidArgument)
        }
        let r = k.pointee.gpu.selfTest()
        let diag = k.pointee.gpu.diagnostics, khz = k.pointee.gpu.kilohertz, levels = k.pointee.gpu.votes.gpuCount
        line { diag.describe(&$0) }
        if let f = k.pointee.gpu.iommu.lastFault { block { f.describe(&$0) } }
        report("GPU") { w in
            w.kv("selftest", r.status.label); w.kv("stage", Int(r.stage)); w.kv("ticks", r.ticks)
            w.kv("mhz", Int(khz / 1000)); w.kv("levels", levels)
            w.kv("copy", r.method.label)
            if r.status != .success { w.kv("at", hex: UInt64(r.offset)); w.kv("got", hex: UInt64(r.value)) }
            if r.firstStage != 0 {
                w.kv("first", Int(r.firstStage)); w.kv("first-at", hex: UInt64(r.firstOffset)); w.kv("first-got", hex: UInt64(r.firstValue))
            }
        }
        if r.status == .success && !wants("novulkan") {
            let ok = startVulkan(k)
            if d.pointee.shared.vulkan != nil { return ok }
            _ = stopGPU(k)
            return false
        }
        let ok = stopGPU(k)
        if !ok { report("GPU") { $0.text(" left running") } }
        return r.status == .success
    }

    func stopGPU(_ k: UnsafeMutablePointer<BringUpGPU>) -> Bool {
        guard k.pointee.gpu.powerDown() == .success, k.pointee.smmu.pointee.stop() == .success else { return false }
        CoreSMMUv2.powerOff(&k.pointee.power, variant: .adreno)
        return true
    }
}
