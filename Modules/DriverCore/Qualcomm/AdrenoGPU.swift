/// How the GPU leaves the secure mode it starts in.
public enum AdrenoSecureExit {
    /// No hypervisor guards the GPU, as when firmware enters the kernel at
    /// EL2. The host clears the trust register itself.
    case direct
    /// A hypervisor guards the GPU. The signed zap shader is loaded into
    /// this reserved region and the command processor asks to leave.
    case zap(DMABuffer)

    /// Chooses from the exception level firmware handed over at.
    public static func choose(entryLevel: UInt8, zapRegion: DMABuffer?) -> AdrenoSecureExit? {
        if entryLevel >= 2 { return .direct }
        return zapRegion.map { .zap($0) }
    }
}

public struct AdrenoConfiguration {
    public var chipID: UInt32 = 0x4407_0001
    public var secureExit: AdrenoSecureExit
    public var zapPath: StaticString = "qcom/glymur/gen80100_zap.mbn"
    public var gpuStream: UInt32 = 0
    public var gpuSecondStream: UInt32? = 1
    public var gmuStream: UInt32 = 5
    /// Starting clock. The driver picks the highest level at or below it.
    public var kilohertz: UInt32 = 572_000
    public var maximumContexts = 16
    public var maximumQueues = 16
    public var maximumJobs = 128
    public var adaptiveClock = true
    public var currentLimits = true
    /// Back the whole 16 MiB management unit code window.
    public var fullGMUWindow = false
    /// Keep the always-on side powered across `powerDown`. Recovery still
    /// cycles it.
    public var holdPower = false
    /// Raise the completion interrupt. Error interrupts stay enabled either
    /// way, so leave the line masked at the interrupt controller when polling.
    public var completionInterrupt = false
    /// Clear performance counters when switching contexts.
    public var clearCounters = true
    public var timeoutMicroseconds: UInt64 = 1_000_000

    public init(secureExit: AdrenoSecureExit) { self.secureExit = secureExit }
}

public struct AdrenoSelfTestResult: Equatable {
    public var status: DriverStatus
    /// Stage reached: 1 setup, 2 execution, 3 write, 4 fill, 5 copy,
    /// 6 timestamp, 7 passed.
    public var stage: UInt8
    public var ticks: UInt64
    /// The copy method this run used.
    public var method = AdrenoCopyMethod.block
    /// Where a failed check looked and what it found.
    public var offset: UInt32 = 0
    public var value: UInt32 = 0
    /// The same for the first method that was given up on, if any.
    public var firstOffset: UInt32 = 0
    public var firstValue: UInt32 = 0
    public var firstStage: UInt8 = 0
}

/// Adreno X2-85 backend: one ring shared by every context and queue.
public struct AdrenoGPU<R: RegisterAccess, C: DriverClock, S: DeviceResources, D: DeviceDMA, M: AdrenoIOMMU, P: AdrenoPlatform>: ComputeBackend {
    typealias Reg = AdrenoReg
    typealias Unit = AdrenoGMU<R, C, D>

    struct Context {
        var id: UInt32
        var domain: UInt32
        var table: AdrenoTranslation?
    }
    struct Job {
        var sequence: UInt32
        var end: UInt32
        var context: UInt32
        var queue: Int
        var fence: UInt64
    }
    struct Timeline { var issued: UInt64 = 0; var completed: UInt64 = 0 }

    // Offsets in the status page.
    static var fenceAt: Int { 0x00 }
    static var binningFenceAt: Int { 0x08 }
    static var shadowAt: Int { 0x10 }
    static var binningShadowAt: Int { 0x18 }
    static var ringBytes: Int { 0x8000 }
    static var clocks: StaticString { "ahb gmu cxo memnoc hub rscc" }

    public static var gmuFirmware: StaticString { "qcom/gen80100_gmu.bin" }
    public static var sequencerFirmware: StaticString { "qcom/gen80100_sqe.fw" }
    public static var helperFirmware: StaticString { "qcom/gen80100_aqe.fw" }

    /// Arena bytes a configuration needs.
    public static func storageBytes(_ c: AdrenoConfiguration = AdrenoConfiguration(secureExit: .direct)) -> Int {
        func n(_ v: Int, _ limit: Int) -> Int { min(max(v, 0), limit) }
        return 4096 + n(c.maximumContexts, 1024) * 48 + n(c.maximumQueues, 1024) * 16 + n(c.maximumJobs, 4096) * 32
    }

    public private(set) var info: ComputeEngineInfo
    public let configuration: AdrenoConfiguration
    public var resources: S
    public var iommu: M
    public var platform: P
    var unit: Unit

    var gmuImage: UnsafeRawBufferPointer?
    var codeImage: UnsafeRawBufferPointer?
    var helperImage: UnsafeRawBufferPointer?
    var zapImage: UnsafeRawBufferPointer?

    var spans: FixedList<AddressSpan>
    var kernel: FixedList<AdrenoMapping>
    var contexts: FixedList<Context>
    var jobs: FixedQueue<Job>
    let timelines: UnsafeMutableBufferPointer<Timeline>

    var ringMemory = AdrenoMapping.none
    var statusMemory = AdrenoMapping.none
    var restoreMemory = AdrenoMapping.none
    var codeMemory = AdrenoMapping.none
    var helperMemory = AdrenoMapping.none
    var ring: PM4Ring?
    var testMemory: DMABuffer?
    /// The copy method the last self-test settled on.
    public private(set) var copyMethod = AdrenoCopyMethod.block
    static var testCommandBytes: Int { 32768 }

    var prepared = false
    var gpuDomain: UInt32?
    var gmuDomain: UInt32?
    var powered = false
    var secureReady = false
    var running = false
    var broken = false
    var fault = ComputeFault.none
    var faulted = false
    var sequence: UInt32 = 0
    var retired: UInt32 = 0
    var active: UInt32 = 0
    var serial: UInt32 = 0
    public private(set) var level = 1

    public var diagnostics: AdrenoDiagnostics { unit.bus.diag }
    public var votes: AdrenoVotes { unit.votes }
    public var isRunning: Bool { running }

    /// `gpu` and `side` are the "kgsl_3d0_reg_memory" and "cx_mem" windows
    /// of the GPU node, `gmu` the window of the GMU node, and `resources`
    /// the GMU node's clocks and power domains. `dma` must hand out memory
    /// whose `physical` address the SMMU can map.
    public init?<F: FirmwareStore>(gpu: R, gmu: R, side: R, resources: S, dma: D, iommu: M, platform: P, clock: C,
                                   firmware: F, votes: AdrenoVotes, configuration c: AdrenoConfiguration,
                                   arena: inout StorageArena) {
        guard c.chipID == AdrenoX285.chipID, gpu.apertureByteCount >= 0x6c000, gmu.apertureByteCount >= 0x32000,
              side.apertureByteCount >= 0x2000, votes.isValid, iommu.pageSize == 4096,
              iommu.addressBits >= 34, iommu.addressBits <= 48,
              (1...1024).contains(c.maximumContexts), (1...1024).contains(c.maximumQueues), (1...4096).contains(c.maximumJobs) else { return nil }
        let base: UInt64 = 1 << 32
        let shared = iommu.sharedBase ?? 0x0100_0000
        guard shared & 0xfff == 0, shared < 1 << 62, shared >= 0x0800_0000 || shared <= 0x0300_0000,
              shared + 0x100_0000 <= base || shared >= 1 << UInt64(iommu.addressBits) else { return nil }
        let message = arena.table(UInt32.self, 256), reply = arena.table(UInt32.self, 256)
        let regions = arena.table(AdrenoMapping.self, 16)
        spans = FixedList(arena.table(AddressSpan.self, 16))
        kernel = FixedList(arena.table(AdrenoMapping.self, 8))
        contexts = FixedList(arena.table(Context.self, c.maximumContexts))
        jobs = FixedQueue(arena.table(Job.self, c.maximumJobs))
        timelines = arena.table(Timeline.self, c.maximumQueues + 1)
        guard !arena.exhausted, message.count == 256 else { return nil }
        message.initialize(repeating: 0); reply.initialize(repeating: 0)
        timelines.initialize(repeating: Timeline())

        configuration = c
        self.resources = resources; self.iommu = iommu; self.platform = platform
        unit = Unit(bus: AdrenoBus(gpu: gpu, gmu: gmu, side: side, clock: clock), dma: dma, votes: votes,
                    regions: FixedList(regions), message: message, reply: reply)
        unit.limits = c.currentLimits
        gmuImage = firmware.image(Self.gmuFirmware)
        codeImage = firmware.image(Self.sequencerFirmware)
        helperImage = firmware.image(Self.helperFirmware)
        if case .zap = c.secureExit { zapImage = firmware.image(c.zapPath) }
        level = votes.level(atMost: c.kilohertz)
        let q = UInt16(c.maximumQueues)
        info = ComputeEngineInfo(kind: .gpu, vendor: .qualcomm, model: UInt64(c.chipID), addressBits: iommu.addressBits,
                                 aperture: MMIORange(base: base, length: (1 << UInt64(iommu.addressBits)) - base),
                                 maximumQueues: q, maximumContexts: UInt16(c.maximumContexts), localMemoryBytes: AdrenoX285.tileBytes,
                                 capabilities: AcceleratorCapabilities(supportsInt8: true, supportsFloat16: true, supportsBFloat16: false,
                                                                       maximumBufferBytes: 1 << 30, queueCount: q))
    }

    // MARK: Memory

    private mutating func allocate(_ bytes: Int, at address: UInt64, writable: Bool = true, privileged: Bool = true) -> AdrenoMapping? {
        let n = Bytes.alignUp(bytes, 4096)
        guard let b = unit.dma.allocate(bytes: n, alignment: 4096) else { return nil }
        guard b.cpu.count >= n, b.physical & 0xfff == 0, Int(bitPattern: b.cpu.baseAddress) & 7 == 0 else {
            unit.dma.free(b); return nil
        }
        return AdrenoMapping(buffer: b, address: address, bytes: n, writable: writable, privileged: privileged)
    }

    private mutating func bind(_ m: AdrenoMapping, _ domain: UInt32) -> DriverStatus {
        let access: IOMMUAccess = m.writable ? .readWrite : .read
        return m.privileged
            ? iommu.mapPrivileged(domain: domain, deviceAddress: m.address, physicalAddress: m.buffer.physical, length: UInt64(m.bytes), access: access)
            : iommu.map(domain: domain, deviceAddress: m.address, physicalAddress: m.buffer.physical, length: UInt64(m.bytes), access: access)
    }

    private mutating func kernelBuffer(_ bytes: Int, _ next: inout UInt64, code: UnsafeRawBufferPointer? = nil,
                                       readOnly: Bool = false) -> AdrenoMapping? {
        guard let m = allocate(bytes, at: next, writable: code == nil && !readOnly, privileged: code == nil) else { return nil }
        if let code { _ = Bytes.move(Bytes.rest(code, from: 4), into: m.view) }
        unit.dma.syncForDevice(m.buffer)
        kernel.append(m)
        next += UInt64(m.bytes) + 4096
        return m
    }

    private static func validCode(_ b: UnsafeRawBufferPointer?) -> Bool {
        guard let b else { return false }
        return b.count >= 16 && b.count % 4 == 0 && b.count <= 1 << 20
    }

    private mutating func prepare() -> DriverStatus {
        unit.bus.diag.step = .firmware
        guard let g = gmuImage else { return unit.bus.fail(.notReady, 1) }
        guard Self.validCode(codeImage), let code = codeImage else { return unit.bus.fail(codeImage == nil ? .notReady : .invalidArgument, 2) }
        guard Self.validCode(helperImage), let helper = helperImage else { return unit.bus.fail(helperImage == nil ? .notReady : .invalidArgument, 3) }
        if case .zap(let region) = configuration.secureExit {
            guard let z = zapImage else { return unit.bus.fail(.notReady, 4) }
            guard let elf = FirmwareELF(z), elf.fits(MMIORange(base: region.physical, length: region.length)) else {
                return unit.bus.fail(.invalidArgument, 4)
            }
        }
        if let bad = Unit.plan(g, fullWindow: configuration.fullGMUWindow, into: &spans) { return unit.bus.fail(.invalidArgument, bad) }
        unit.image = g

        unit.bus.diag.step = .memory
        guard build(code, helper) else { release(); return unit.bus.fail(.exhausted) }
        prepared = true
        return .success
    }

    private mutating func build(_ code: UnsafeRawBufferPointer, _ helper: UnsafeRawBufferPointer) -> Bool {
        var i = 0
        while i < spans.count {
            guard let m = allocate(Int(spans[i].length), at: spans[i].base) else { return false }
            unit.regions.append(m)
            i += 1
        }
        guard let debug = allocate(0x7000, at: Unit.debugWindow) else { return false }
        unit.regions.append(debug)
        guard let log = allocate(0x4000, at: 0x6100_0000, privileged: false) else { return false }
        unit.log = log
        guard let hfi = allocate(0x4000, at: 0x6100_8000, privileged: false) else { return false }
        unit.hfi = hfi
        guard unit.attach(log: log, hfi: hfi) else { return false }

        var next = iommu.sharedBase ?? 0x0100_0000
        guard let r = kernelBuffer(Self.ringBytes, &next, readOnly: true), let s = kernelBuffer(4096, &next), let l = kernelBuffer(8192, &next),
              let c = kernelBuffer(code.count - 4, &next, code: code), let h = kernelBuffer(helper.count - 4, &next, code: helper) else { return false }
        ringMemory = r; statusMemory = s; restoreMemory = l; codeMemory = c; helperMemory = h
        ring = PM4Ring(words: r.words)
        return ring != nil
    }

    private mutating func release() {
        var i = 0
        while i < unit.regions.count { unit.dma.free(unit.regions[i].buffer); i += 1 }
        i = 0
        while i < kernel.count { unit.dma.free(kernel[i].buffer); i += 1 }
        if unit.log.bytes > 0 { unit.dma.free(unit.log.buffer) }
        if unit.hfi.bytes > 0 { unit.dma.free(unit.hfi.buffer) }
        if let t = testMemory { unit.dma.free(t); testMemory = nil }
        unit.regions.removeAll(); kernel.removeAll()
        unit.log = .none; unit.hfi = .none; unit.tx = nil; unit.rx = nil
        ring = nil
    }

    // MARK: Power

    private mutating func powerOn() -> DriverStatus {
        guard !powered else { return .success }
        unit.bus.diag.step = .power
        var s = resources.setPowerDomain("cx", on: true)
        guard s == .success else { return unit.bus.fail(s) }
        unit.bus.diag.step = .clocks
        // An unknown rate is tolerated; inherited clocks cannot report one.
        _ = resources.setClockRate("gmu", hertz: UInt64(unit.votes.gmu[1].kilohertz) * 1000)
        _ = resources.setClockRate("hub", hertz: 200_000_000)
        s = resources.setClocks(Self.clocks, on: true)
        guard s == .success else {
            powerOff(force: true)
            return unit.bus.fail(s)
        }
        powered = true
        return .success
    }

    private mutating func powerOff(force: Bool = false) {
        guard powered || force else { return }
        _ = resources.setClock("rscc", on: false); _ = resources.setClock("hub", on: false)
        _ = resources.setClock("memnoc", on: false); _ = resources.setClock("cxo", on: false)
        _ = resources.setClock("gmu", on: false); _ = resources.setClock("ahb", on: false)
        _ = resources.setPowerDomain("cx", on: false)
        powered = false
    }

    private mutating func idlePower() { if !configuration.holdPower && iommu.survivesPowerLoss { powerOff() } }

    private mutating func attachTranslation() -> DriverStatus {
        if gpuDomain == nil {
            // The GPU domain goes first so that it lands in bank 0.
            guard let d = iommu.createDomain() else { return unit.bus.fail(.exhausted, 1) }
            var s = iommu.attach(stream: configuration.gpuStream, to: d)
            if s == .success, let second = configuration.gpuSecondStream { s = iommu.attach(stream: second, to: d) }
            var i = 0
            while s == .success && i < kernel.count { s = bind(kernel[i], d); i += 1 }
            if s == .success { s = iommu.invalidate(domain: d) }
            guard s == .success else {
                _ = iommu.detach(stream: configuration.gpuStream)
                if let second = configuration.gpuSecondStream { _ = iommu.detach(stream: second) }
                _ = iommu.destroyDomain(d)
                return unit.bus.fail(s, 1)
            }
            gpuDomain = d
        }
        if gmuDomain == nil {
            guard let d = iommu.createDomain() else { return unit.bus.fail(.exhausted, 2) }
            var s = iommu.attach(stream: configuration.gmuStream, to: d)
            var i = 0
            while s == .success && i < unit.regions.count { s = bind(unit.regions[i], d); i += 1 }
            if s == .success { s = bind(unit.log, d) }
            if s == .success { s = bind(unit.hfi, d) }
            if s == .success { s = iommu.invalidate(domain: d) }
            guard s == .success else {
                _ = iommu.detach(stream: configuration.gmuStream)
                _ = iommu.destroyDomain(d)
                return unit.bus.fail(s, 2)
            }
            gmuDomain = d
        }
        guard let d = gpuDomain else { return unit.bus.fail(.fault) }
        let s = iommu.restore(domain: d)
        return s == .success ? s : unit.bus.fail(s, 3)
    }

    private mutating func secureSetup() -> DriverStatus {
        guard !secureReady else { return .success }
        // Always-on features, current limiting, and thermal sensing.
        let s = platform.initializeSecureRegisters(configuration.currentLimits ? 0xd : 0x9)
        switch s {
        case .success: break
        case .unsupported: unit.bus.sideWrite(Reg.fuses, 7)
        default: return unit.bus.fail(s)
        }
        unit.bus.diag.fuses = unit.bus.sideRead(Reg.fuses)
        let fuse = unit.bus.sideRead(Reg.speedFuse) & 0x1ff
        unit.bus.diag.speedFuse = fuse
        if unit.votes.trimToFuse {
            unit.votes.limit(speedFuse: fuse)
            level = min(level, unit.votes.gpuCount - 1)
        }
        var wanted = false
        var i = 1
        while i < unit.votes.gpuCount { if unit.votes.gpu[i].adaptiveClock != 0 { wanted = true }; i += 1 }
        wanted = wanted && configuration.adaptiveClock
        let a = platform.sendAlwaysOn(wanted ? "{class: gpu, res: acd, val: 1}" : "{class: gpu, res: acd, val: 0}")
        if wanted && a != .success && a != .unsupported { return unit.bus.fail(a, 0xacd) }
        unit.adaptiveClock = wanted && a == .success
        unit.bus.diag.adaptiveClock = unit.adaptiveClock
        secureReady = true
        return .success
    }

    public mutating func powerUp() -> DriverStatus {
        if running { return .success }
        guard !broken else { return .fault }
        if !prepared {
            let s = prepare()
            guard s == .success else { return s }
        }
        let s = start()
        if s != .success { idlePower() }
        return s
    }

    private mutating func start() -> DriverStatus {
        var s = powerOn()
        guard s == .success else { return s }
        unit.bus.diag.step = .secureInit
        s = secureSetup()
        guard s == .success else { return s }
        unit.bus.diag.step = .translation
        s = attachTranslation()
        guard s == .success else { return s }
        let slices = unit.bus.sideRead(Reg.slices) & 0xf
        unit.bus.diag.slices = slices
        if slices != 0 { info.localMemoryBytes = AdrenoX285.tileBytes / 4 * UInt64(slices.nonzeroBitCount) }

        s = unit.boot()
        if s == .success {
            unit.bus.diag.step = .vote
            s = unit.vote(level)
        }
        if s == .success {
            unit.bus.diag.step = .handshake
            s = unit.hold()
            if s == .success {
                s = initializeCore()
                unit.release()
            }
        }
        guard s == .success else {
            if unit.booted { unit.forceOff() }
            dropCore()
            return s
        }
        active = 0
        fault = .none
        faulted = false
        running = true
        unit.bus.diag.step = .running
        return .success
    }

    /// The management unit owns the core rail; the host forces it off only
    /// when it stayed on.
    private mutating func dropCore() {
        if unit.bus.coreOn { _ = resources.setPowerDomain("gx", on: false) }
    }

    private mutating func stop(forced: Bool) {
        if forced {
            if unit.bus.coreOn { unit.bus.write(Reg.sequencer, 3) }
            unit.forceOff()
        } else { unit.slumber() }
        dropCore()
        running = false
    }

    public mutating func powerDown() -> DriverStatus {
        if running {
            retire()
            guard jobs.count == 0 || faulted else { return .busy }
            stop(forced: faulted)
            abandon()
            fault = .none; faulted = false
        }
        idlePower()
        return .success
    }

    /// Selects the highest operating point at or below `kilohertz`.
    public mutating func setFrequency(kilohertz: UInt32) -> DriverStatus {
        let l = unit.votes.level(atMost: kilohertz)
        if running && l != level {
            guard !faulted else { return .fault }
            unit.bus.diag.step = .vote
            let s = unit.vote(l)
            guard s == .success else { return s }
            unit.bus.diag.step = .running
        }
        level = l
        return .success
    }

    public var kilohertz: UInt32 { unit.votes.gpu[level].kilohertz }

    // MARK: Core setup

    private mutating func apply(_ key: UInt32, _ value: UInt32, pipe: UInt32) {
        if key >> 24 & (1 << pipe) != 0 { unit.bus.write(key & 0xff_ffff, value, pipe: pipe) }
    }

    private mutating func initializeCore() -> DriverStatus {
        unit.bus.diag.step = .coreInit
        guard unit.bus.coreOn else { let v = unit.bus.read(Reg.powerStatus); return unit.bus.fail(.fault, v) }
        unit.bus.selected = .max
        unit.bus.select(0)
        unit.bus.write(Reg.busHalt, 0); _ = unit.bus.read(Reg.busHalt)
        unit.bus.write(Reg.coreHalt, 0); _ = unit.bus.read(Reg.coreHalt)
        unit.bus.write(Reg.trustedControl, 0)
        unit.bus.write64(Reg.trustedBase, 0)
        unit.bus.write(Reg.trustedSize, 0)
        unit.bus.write(Reg.busyMasked, .max)

        // Addressing is always 64-bit on this family. Place the on-chip
        // tile window and the cache's trap address outside mapped memory.
        unit.bus.write64(0xf08, 64 << 20)
        unit.bus.write64(0xae10, 64 << 20)
        let trap: UInt64 = 0x1ff_ffff_f000
        unit.bus.write64(0xe08, trap); unit.bus.write64(0xe06, trap)
        unit.bus.write64(0xf06, trap); unit.bus.write64(0xf04, trap)

        unit.bus.write(Reg.counterControl, 1)
        unit.bus.write(Reg.sliceCounterControl, 1)
        unit.bus.write(Reg.busySelect1, 4)
        unit.bus.write(Reg.cpCounterSelect, 1)

        var i = 0
        while i < 10 {
            let k = AdrenoX285.compression[i], v = AdrenoX285.compression[i + 1]
            apply(k, v, pipe: AdrenoX285.binning); apply(k, v, pipe: AdrenoX285.render); apply(k, v, pipe: 0)
            i += 2
        }
        unit.bus.select(0)
        i = 0
        while i < 20 { unit.bus.write(Reg.bicubic + UInt32(i), AdrenoX285.bicubic[i]); i += 1 }
        unit.bus.write(Reg.cachePrefetch, 0x81)

        var pipe: UInt32 = 0
        while pipe < 8 {
            if pipe != AdrenoX285.skippedPipe {
                i = 0
                while i < 78 { apply(AdrenoX285.nonContext[i], AdrenoX285.nonContext[i + 1], pipe: pipe); i += 2 }
            }
            pipe += 1
        }
        unit.bus.select(0)

        unit.bus.write(Reg.hangControl, 0x40cf_ffff)
        unit.bus.write(Reg.sliceHangControl, 1 << 30)
        unit.bus.write(Reg.busyMask, 0xff00_0000)
        let sel = unit.bus.read(Reg.busySelect0)
        unit.bus.write(Reg.busySelect0, sel & ~0xff | 0x20)
        unit.bus.write(Reg.busyCounter, 1)

        protect()
        unit.bus.write(Reg.tileSave, 1, pipe: AdrenoX285.render)
        pipe = 1
        while pipe < 8 {
            if pipe != AdrenoX285.skippedPipe {
                unit.bus.write(Reg.privilege, pipe == AdrenoX285.render ? 0x6f : 0x0f, pipe: pipe)
                unit.bus.write(Reg.cpSoftMask, 0x07e8_3f7f)
                unit.bus.write(Reg.cpHardMask, 0x77f)
            }
            pipe += 1
        }
        unit.bus.select(0)
        unit.bus.write(Reg.cpGlobalMask, 0x7f_007f)
        unit.bus.write(Reg.irqClear, .max)
        unit.bus.write(Reg.irqMask, AdrenoX285.irqMask)

        unit.bus.diag.step = .aperture
        let a = platform.openTranslationAperture(bank: iommu.contextBank)
        unit.bus.diag.apertureOpen = a == .success
        // Without the aperture a table switch would fault later.
        if a != .success && a != .unsupported && iommu.sharedBase == nil { return unit.bus.fail(a) }

        unit.bus.diag.step = .sequencerInit
        ring?.reset()
        Bytes.zero(statusMemory.view)
        retired = sequence
        Bytes.setShared32(sequence, statusMemory.buffer.cpu, Self.fenceAt)
        Bytes.setShared32(sequence, statusMemory.buffer.cpu, Self.binningFenceAt)
        unit.dma.syncForDevice(statusMemory.buffer)
        unit.bus.write64(Reg.sequencerCode, codeMemory.address)
        unit.bus.write64(Reg.helperCode, helperMemory.address)
        unit.bus.write64(Reg.ringBase, ringMemory.address)
        // 32 KiB ring in 32-byte fetch blocks.
        unit.bus.write(Reg.ringControl, 0x20c)
        unit.bus.write64(Reg.readShadow, status(Self.shadowAt))
        unit.bus.write64(Reg.binningShadow, status(Self.binningShadowAt))
        unit.bus.write(Reg.sequencer, 1)

        guard var e = emitter() else { return unit.bus.fail(.notReady) }
        e.emit(PM4.threadControl, UInt32(1 << 27))
        e.emit(PM4.meInit, (UInt32(0x14b), UInt32(3), UInt32(0x2000_0000), UInt32(2),
                            AdrenoEmitter.lo(restoreMemory.address), AdrenoEmitter.hi(restoreMemory.address), UInt32(1 << 31)))
        var s = runNow(e)
        guard s == .success else { return s }

        s = leaveSecure()
        guard s == .success else { return s }

        unit.bus.diag.step = .restoreList
        unit.bus.write(Reg.tileLimit, UInt32(AdrenoX285.tileBytes / 4096) << 16, pipe: AdrenoX285.render)
        unit.bus.select(0)
        recordRestoreList()
        enableGating()
        return .success
    }

    private mutating func protect() {
        unit.bus.write(Reg.protectControl, 0xffff_000b, pipe: AdrenoX285.render)
        unit.bus.write(Reg.protectControl, 0xffff_000b, pipe: AdrenoX285.binning)
        unit.bus.select(0)
        var i = 0
        while i < 64 { unit.bus.write(Reg.protectGlobal + UInt32(i), AdrenoX285.protection[i]); i += 1 }
        var pipe = AdrenoX285.render
        while pipe <= AdrenoX285.binning {
            i = 64
            while i < 66 { unit.bus.write(Reg.protectPipe + UInt32(i - 64), AdrenoX285.protection[i], pipe: pipe); i += 1 }
            // The last slot covers everything above its base.
            unit.bus.write(Reg.protectPipe + 15, AdrenoX285.protection[65], pipe: pipe)
            pipe += 1
        }
        unit.bus.select(0)
    }

    private mutating func leaveSecure() -> DriverStatus {
        switch configuration.secureExit {
        case .direct:
            unit.bus.diag.step = .leaveSecure
            unit.bus.write(Reg.trustControl, 0)
            return .success
        case .zap(let region):
            if !unit.bus.diag.zapLoaded {
                unit.bus.diag.step = .zap
                guard let z = zapImage, let elf = FirmwareELF(z) else { return unit.bus.fail(.invalidArgument) }
                let n = Bytes.alignUp(min(z.count, 1 << 20), 4096)
                guard let meta = unit.dma.allocate(bytes: n, alignment: 4096) else { return unit.bus.fail(.exhausted) }
                let s = platform.startZapShader(elf, region: region, metadata: meta)
                // A busy secure world may still be reading the metadata.
                if s != .busy { unit.dma.free(meta) }
                guard s == .success else { return unit.bus.fail(s) }
                unit.bus.diag.zapLoaded = true
            }
            unit.bus.diag.step = .leaveSecure
            guard var e = emitter() else { return unit.bus.fail(.notReady) }
            e.emit(PM4.setSecureMode, UInt32(0))
            return runNow(e)
        }
    }

    /// Snapshot of programmed registers the command processor can replay.
    private mutating func recordRestoreList() {
        let m = restoreMemory.view
        Bytes.zero(m)
        var o = 16
        func put(_ v: UInt32) { Bytes.w32(v, m, o); o += 4 }
        var i = 0
        while i < 84 {
            let r = i < 20 ? AdrenoX285.restoreCollapse[i] : Reg.protectGlobal + UInt32(i - 20)
            put(r); put(unit.bus.read(r))
            i += 1
        }
        i = 0
        while i < 48 {
            let r = i < 28 ? AdrenoX285.restoreSwitch[i] : Reg.bicubic + UInt32(i - 28)
            put(r); put(unit.bus.read(r))
            i += 1
        }
        let slice = UInt32(min(unit.bus.diag.slices.trailingZeroBitCount, 3))
        var n: UInt32 = 0
        var pipe: UInt32 = 1
        while pipe < 8 {
            i = 0
            while i < 45 {
                let split = AdrenoX285.restorePipedSplit
                let k: UInt32 = i < split ? AdrenoX285.restorePiped[i]
                    : i < split + 16 ? 0x600_0000 | (Reg.protectPipe + UInt32(i - split)) : AdrenoX285.restorePiped[i - 16]
                if k >> 24 & (1 << pipe) != 0 {
                    unit.bus.select(pipe, slice: slice)
                    put(pipe << 12); put(k & 0xff_ffff); put(unit.bus.read(k & 0xff_ffff))
                    n += 1
                }
                i += 1
            }
            pipe += 1
        }
        unit.bus.select(0)
        Bytes.w32(84 | 48 << 8 | n << 16, m, 12)
        unit.dma.syncForDevice(restoreMemory.buffer)
    }

    private mutating func enableGating() {
        unit.bus.write(Reg.gateSetup, 0x702)
        unit.bus.write(Reg.gmuGate, 0)
        unit.bus.write(Reg.gmuGate + 1, 0x11_0111)
        unit.bus.write(Reg.gmuGate + 2, 0x5_5555)
        unit.bus.write(Reg.gateGlobal, 1)
        unit.bus.write(Reg.gateLoad, 1)
        unit.bus.write(Reg.gateTrigger, 1)
        // Gating only saves power, so a failure is recorded and ignored.
        if unit.bus.wait(Reg.gateStatus, mask: 1, 1, 1000) { unit.bus.write(Reg.gateGlobal, 0) }
        else { unit.bus.diag.gatingFailed = true }
    }

    // MARK: Ring

    private func status(_ o: Int) -> UInt64 { statusMemory.address + UInt64(o) }
    private func emitter() -> AdrenoEmitter? { ring.map { AdrenoEmitter(ring: $0) } }

    private mutating func kick(_ e: AdrenoEmitter) -> DriverStatus {
        guard e.ok else { return .busy }
        var r = e.ring
        let w = r.commit()
        ring = r
        unit.dma.syncForDevice(ringMemory.buffer)
        unit.bus.barrier()
        unit.bus.write(Reg.writePointer, w)
        unit.bus.barrier()
        // The bus fence drops writes that arrive while the core is gated.
        var tries = 0
        while unit.bus.read(Reg.fenceStatus) & 1 != 0 {
            tries += 1
            guard tries < 100 else { return .fault }
            unit.bus.clock.delay(microseconds: 10)
            unit.bus.write(Reg.writePointer, w)
            unit.bus.barrier()
        }
        return .success
    }

    /// Runs kernel commands and waits for the GPU to go idle.
    private mutating func runNow(_ e: AdrenoEmitter) -> DriverStatus {
        let s = kick(e)
        guard s == .success, let w = ring?.writePointer else { return unit.bus.fail(s) }
        var limit = AdrenoDeadline(&unit.bus.clock, configuration.timeoutMicroseconds)
        var idle = false
        repeat {
            unit.dma.syncForCPU(statusMemory.buffer)
            if Bytes.shared32(statusMemory.buffer.cpu, Self.shadowAt) == w {
                idle = unit.bus.read(Reg.busy) & (1 << 23) == 0 && unit.bus.read(Reg.status) & ~1 == 0
            } else { idle = unit.bus.read(Reg.irqStatus) & AdrenoX285.irqCommand != 0 }
        } while !idle && limit.again(&unit.bus.clock)
        let irq = unit.bus.read(Reg.irqStatus)
        guard idle, irq & (AdrenoX285.irqCommand | AdrenoX285.irqHang) == 0 else {
            snapshot(irq)
            return unit.bus.fail(idle ? .fault : .timedOut, irq != 0 ? irq : unit.bus.diag.gpuStatus)
        }
        _ = ring?.retire(readPointer: w)
        return .success
    }

    private static func switchTable(_ e: inout AdrenoEmitter, _ t: AdrenoTranslation, bank: UInt32, after fence: UInt64,
                                    _ sequence: UInt32, clear: Bool) {
        e.waitFor(fence, sequence)
        e.thread(3, sync: true)
        e.emit(PM4.resetContextState, UInt32(0xf))
        e.thread(3, sync: true)
        e.event(PM4.eventFlushDepthReject)
        e.thread(1, sync: true)
        if clear {
            e.register(Reg.counterClear, 1)
            e.register(Reg.sliceCounterClear, 1)
        }
        e.emit(PM4.tableUpdate, (AdrenoEmitter.lo(t.root), AdrenoEmitter.hi(t.root) & 0xffff | UInt32(t.asid) << 16, UInt32(0), bank))
        e.thread(1, sync: true)
        e.event(PM4.eventInvalidate)
        if clear {
            e.emit(PM4.waitRegisterMemory, (UInt32(3), Reg.counterCleared, UInt32(0), UInt32(1), UInt32(1), UInt32(0)))
        }
    }

    // MARK: Contexts

    private func find(_ id: UInt32) -> Int? { contexts.firstIndex { $0.id == id } }

    public mutating func createContext() -> UInt32? {
        guard running, !contexts.isFull, let parent = gpuDomain, let d = iommu.createContextDomain(parent: parent) else { return nil }
        let t = iommu.translation(domain: d)
        var ok = t.map { $0.root < 1 << 48 && $0.root & 0x3f == 0 } ?? (iommu.sharedBase != nil)
        if ok && iommu.sharedBase == nil {
            var i = 0
            while ok && i < kernel.count { ok = bind(kernel[i], d) == .success; i += 1 }
            if ok { ok = iommu.invalidate(domain: d) == .success }
        }
        guard ok else { _ = iommu.destroyDomain(d); return nil }
        serial &+= 1
        if serial == 0 { serial = 1 }
        contexts.append(Context(id: serial, domain: d, table: t))
        return serial
    }

    /// The SMMU shares the power domain, so touching it while the GPU is
    /// off needs that domain up.
    private mutating func wakeTranslation() -> Bool {
        guard !powered else { return false }
        guard powerOn() == .success else { return false }
        if let d = gpuDomain { _ = iommu.restore(domain: d) }
        return true
    }

    private mutating func drain() -> Bool {
        var limit = AdrenoDeadline(&unit.bus.clock, configuration.timeoutMicroseconds)
        repeat {
            retire()
            if jobs.count == 0 || faulted { return !faulted }
        } while limit.again(&unit.bus.clock)
        return false
    }

    public mutating func destroyContext(_ id: UInt32) {
        guard let i = find(id) else { return }
        let c = contexts[i]
        contexts.swapRemove(i)
        var busy = active == id
        var k = 0
        while k < jobs.count { if jobs.peek(k)?.context == id { busy = true }; k += 1 }
        if running && busy {
            // The bank must stop pointing at the table before it is freed.
            // If that cannot be arranged the table is leaked.
            guard drain(), let d = gpuDomain else { active = 0; return }
            if active == id && c.table != nil {
                var s = DriverStatus.success
                if let home = iommu.translation(domain: d), var e = emitter() {
                    unit.bus.diag.step = .submit
                    e.thread(1, sync: true)
                    Self.switchTable(&e, home, bank: iommu.contextBank, after: status(Self.fenceAt), sequence, clear: configuration.clearCounters)
                    s = runNow(e)
                    if s == .success { unit.bus.diag.step = .running } else { raise(.hardware(code: 0x2000_0000)) }
                } else { s = iommu.restore(domain: d) }
                active = 0
                guard s == .success else { return }
            }
            active = 0
        }
        let woke = wakeTranslation()
        if powered { _ = iommu.destroyDomain(c.domain) }
        if woke { idlePower() }
    }

    public mutating func map(context: UInt32, address: UInt64, physical: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        guard let i = find(context) else { return .invalidArgument }
        let ap = info.aperture
        guard length > 0, (address | physical | length) & 0xfff == 0, address >= ap.base, length <= ap.length,
              address - ap.base <= ap.length - length, access.bits & 3 != 0 else { return .invalidArgument }
        let woke = wakeTranslation()
        guard powered else { return .notReady }
        let d = contexts[i].domain
        var s = iommu.map(domain: d, deviceAddress: address, physicalAddress: physical, length: length, access: access)
        if s == .success {
            s = iommu.invalidate(domain: d)
            if s != .success { _ = iommu.unmap(domain: d, deviceAddress: address, length: length) }
        }
        if woke { idlePower() }
        return s
    }

    public mutating func unmap(context: UInt32, address: UInt64, length: UInt64) -> DriverStatus {
        guard let i = find(context) else { return .invalidArgument }
        let ap = info.aperture
        guard length > 0, address >= ap.base, length <= ap.length, address - ap.base <= ap.length - length else { return .invalidArgument }
        let woke = wakeTranslation()
        guard powered else { return .notReady }
        let d = contexts[i].domain
        var s = iommu.unmap(domain: d, deviceAddress: address, length: length)
        if s == .success { s = iommu.invalidate(domain: d) }
        if woke { idlePower() }
        return s
    }

    // MARK: Submission

    public mutating func submit(_ s: ComputeSubmission) -> DriverStatus {
        enqueue(s, internalUse: false)
    }

    private mutating func enqueue(_ s: ComputeSubmission, internalUse: Bool) -> DriverStatus {
        guard running else { return .notReady }
        guard !faulted else { return .fault }
        let q = Int(s.queue), ap = info.aperture, n = UInt64(s.length)
        guard let i = find(s.context), q < timelines.count - (internalUse ? 0 : 1), n > 0, n & 3 == 0, s.commands & 3 == 0, n / 4 < 0x10_0000,
              s.commands >= ap.base, n <= ap.length, s.commands - ap.base <= ap.length - n,
              s.fence > timelines[q].issued else { return .invalidArgument }
        retire()
        guard !faulted else { return .fault }
        guard !jobs.isFull, var e = emitter(), e.ring.space >= 128 else { return .busy }
        let c = contexts[i]
        let seq = sequence &+ 1

        e.thread(1, sync: true)
        if active != c.id, let t = c.table { Self.switchTable(&e, t, bank: iommu.contextBank, after: status(Self.fenceAt), sequence, clear: configuration.clearCounters) }
        e.thread(3)
        // Keeps power collapse out of the submission.
        e.emit(PM4.setMarker, UInt32(0x101))
        e.indirect(s.commands, s.length / 4)
        e.register(Reg.scratch, seq)
        e.thread(1)
        e.event(PM4.eventInvalidateDepth)
        e.event(PM4.eventInvalidateColor)
        // The render thread's fence waits for the binning thread to finish.
        e.thread(2)
        e.signal(status(Self.binningFenceAt), seq, interrupt: false)
        e.thread(1)
        e.waitFor(status(Self.binningFenceAt), seq)
        e.signal(status(Self.fenceAt), seq, interrupt: configuration.completionInterrupt)
        e.thread(3)
        e.emit(PM4.setMarker, UInt32(0x100))

        let r = kick(e)
        if r == .fault {
            unit.bus.diag.step = .submit
            let v = unit.bus.read(Reg.fenceStatus)
            _ = unit.bus.fail(.fault, v)
            raise(.hardware(code: 0x1000_0000 | v))
        }
        guard r == .success, let end = ring?.writePointer else { return r }
        sequence = seq
        active = c.id
        timelines[q].issued = s.fence
        _ = jobs.push(Job(sequence: seq, end: end, context: c.id, queue: q, fence: s.fence))
        return .success
    }

    private mutating func retire() {
        guard running, jobs.count > 0 else { return }
        unit.dma.syncForCPU(statusMemory.buffer)
        let seen = Bytes.shared32(statusMemory.buffer.cpu, Self.fenceAt)
        let moved = seen &- retired
        guard moved > 0 else { return }
        guard moved <= sequence &- retired else {
            unit.bus.diag.step = .submit
            _ = unit.bus.fail(.fault, seen)
            raise(.hardware(code: 0x3000_0000))
            return
        }
        while let j = jobs.peek(), j.sequence &- retired <= moved {
            _ = jobs.pop()
            timelines[j.queue].completed = j.fence
            _ = ring?.retire(readPointer: j.end)
        }
        retired = seen
    }

    private mutating func abandon() {
        jobs.removeAll()
        var i = 0
        while i < timelines.count { timelines[i].completed = timelines[i].issued; i += 1 }
        retired = sequence
    }

    public mutating func completed(queue: UInt16) -> UInt64 {
        retire()
        return Int(queue) < timelines.count - 1 ? timelines[Int(queue)].completed : 0
    }

    /// Collects completions and checks for faults. Returns the fault that
    /// `takeFault` will hand out.
    @discardableResult
    public mutating func poll() -> ComputeFault {
        guard running else { return fault }
        retire()
        if !faulted { inspect() }
        return fault
    }

    public mutating func takeFault() -> ComputeFault {
        let f = poll()
        fault = .none
        return f
    }

    // MARK: Faults

    private mutating func raise(_ f: ComputeFault) {
        guard !faulted else { return }
        fault = f
        faulted = true
    }

    private mutating func snapshot(_ irq: UInt32) {
        unit.bus.diag.irq = irq
        unit.bus.diag.gpuStatus = unit.bus.read(Reg.status)
        unit.bus.diag.readPointer = unit.bus.read(Reg.readPointer)
        unit.bus.diag.writePointer = unit.bus.read(Reg.writePointer)
        unit.bus.diag.scratch = unit.bus.read(Reg.scratch)
        let g = unit.bus.read(Reg.cpGlobal)
        unit.bus.diag.cpGlobal = g
        unit.bus.diag.cpHard = 0; unit.bus.diag.cpSoft = 0
        let pipes = (g | g >> 16) & 0x7f
        if pipes != 0 {
            unit.bus.select(UInt32(pipes.trailingZeroBitCount) + 1, slice: UInt32(min(unit.bus.diag.slices.trailingZeroBitCount, 3)))
            unit.bus.diag.cpHard = unit.bus.read(Reg.cpHard)
            unit.bus.diag.cpSoft = unit.bus.read(Reg.cpSoft)
            unit.bus.select(0)
        }
    }

    private mutating func inspect() {
        let g = unit.fault()
        if g != 0 {
            unit.bus.diag.step = .submit
            _ = unit.bus.fail(.fault, g)
            raise(.hardware(code: g))
            return
        }
        if let d = gpuDomain, let f = iommu.takeFault(domain: d) {
            unit.bus.diag.translationStatus = f.status
            var who = jobs.peek()?.context ?? active
            if f.root != 0, let i = contexts.firstIndex({ $0.table?.root == f.root & 0xffff_ffff_ffff }) { who = contexts[i].id }
            raise(.pageFault(context: who, address: f.address))
            return
        }
        guard unit.bus.coreOn else { raise(.hardware(code: 0x4000_0000)); return }
        let irq = unit.bus.read(Reg.irqStatus)
        guard irq != 0 else { return }
        unit.bus.write(Reg.irqClear, irq)
        var fatal = irq & (AdrenoX285.irqCommand | AdrenoX285.irqHang)
        if irq & AdrenoX285.irqFuse != 0 {
            let v = unit.bus.read(Reg.fuseStatus)
            unit.bus.write(Reg.fuseMask, 0)
            if v & 6 != 0 { fatal |= AdrenoX285.irqFuse }
        }
        guard fatal != 0 else { return }
        snapshot(irq)
        unit.bus.write(Reg.irqMask, 0)
        unit.bus.diag.step = .submit
        _ = unit.bus.fail(.fault, irq)
        if fatal == AdrenoX285.irqHang, let j = jobs.peek(), j.queue < timelines.count - 1 { raise(.hang(queue: UInt16(j.queue), fence: j.fence)) }
        else { raise(.hardware(code: irq)) }
    }

    /// Restarts the GPU. Work in flight is dropped and its fences count as
    /// complete, so numbering only moves forward. Contexts and mappings stay.
    public mutating func recover() -> DriverStatus {
        guard running else { return .notReady }
        retire()
        abandon()
        unit.bus.diag.recoveries += 1
        unit.bus.diag.step = .recovery
        stop(forced: true)
        // This family has no usable soft reset; the whole block is cycled.
        if iommu.survivesPowerLoss { powerOff() }
        fault = .none
        faulted = false
        let s = start()
        if s != .success {
            broken = true
            idlePower()
        }
        return s
    }

    // MARK: Self-test

    /// Runs writes, a fill, a copy, and timestamps in a private context and
    /// checks the results. Powers the GPU up for the test if needed.
    public mutating func selfTest() -> AdrenoSelfTestResult {
        let wasRunning = running
        var out = AdrenoSelfTestResult(status: wasRunning ? .success : powerUp(), stage: 1, ticks: 0)
        if out.status == .success {
            if let c = createContext() {
                out = selfTest(in: c)
                destroyContext(c)
            } else { out.status = .exhausted }
            if !wasRunning { _ = powerDown() }
        }
        unit.bus.diag.selfTestStage = out.stage
        return out
    }

    private mutating func selfTest(in c: UInt32) -> AdrenoSelfTestResult {
        var out = AdrenoSelfTestResult(status: .exhausted, stage: 1, ticks: 0)
        // Kept for later runs, since some allocators never reuse memory.
        let room = Self.testCommandBytes
        if testMemory == nil { testMemory = unit.dma.allocate(bytes: room + 8192, alignment: 4096) }
        guard let t = testMemory, let cmd = t.slice(0, room), let data = t.slice(room, 8192) else { return out }
        let cmdAt = info.aperture.base, dataAt = cmdAt + 0x10000
        out.status = map(context: c, address: cmdAt, physical: cmd.physical, length: UInt64(room), access: .read)
        if out.status == .success { out.status = map(context: c, address: dataAt, physical: data.physical, length: 8192, access: .readWrite) }
        var round: UInt32 = 0
        var first: AdrenoSelfTestResult?
        while round < 2 && out.status == .success {
            out = exercise(c, cmd, cmdAt, data, dataAt, round)
            // Stop the engine before its buffers go away.
            if out.stage == 2 && (out.status == .timedOut || out.status == .fault) { _ = recover() }
            if out.status == .fault && (out.stage == 4 || out.stage == 5), let slower = copyMethod.next {
                if first == nil { first = out }
                copyMethod = slower
                out.status = .success
                round = 0
                continue
            }
            round += 1
        }
        if let f = first { out.firstOffset = f.offset; out.firstValue = f.value; out.firstStage = f.stage }
        destroyContext(c)
        return out
    }

    private mutating func exercise(_ c: UInt32, _ cmd: DMABuffer, _ cmdAt: UInt64, _ data: DMABuffer, _ dataAt: UInt64,
                                   _ round: UInt32) -> AdrenoSelfTestResult {
        let method = copyMethod
        func result(_ s: DriverStatus, _ stage: UInt8, _ t: UInt64 = 0) -> AdrenoSelfTestResult {
            AdrenoSelfTestResult(status: s, stage: stage, ticks: t, method: method)
        }
        let m = data.cpu
        Bytes.zero(m)
        unit.dma.syncForDevice(data)
        let mark: UInt32 = 0x5a17_0000 | round, pattern: UInt32 = 0xc0de_1234 ^ round
        guard var b = AdrenoCommands(cmd.cpu, method: method) else { return result(.invalidArgument, 1) }
        b.timestamp(dataAt + 0x10)
        b.write(dataAt, mark)
        b.fill(dataAt + 0x100, pattern, words: 700)
        if method != .inline { b.copy(from: dataAt + 0x100, to: dataAt + 0x1000, words: 700) }
        b.timestamp(dataAt + 0x18)
        guard let n = b.finish() else { return result(.exhausted, 1) }
        unit.dma.syncForDevice(cmd)
        let q = timelines.count - 1
        let fence = timelines[q].issued + 1
        let s = enqueue(ComputeSubmission(context: c, queue: UInt16(q), commands: cmdAt, length: n, fence: fence), internalUse: true)
        guard s == .success else { return result(s, 2) }

        var limit = AdrenoDeadline(&unit.bus.clock, configuration.timeoutMicroseconds)
        repeat {
            poll()
            if faulted || timelines[q].completed >= fence { break }
        } while limit.again(&unit.bus.clock)
        if faulted { return result(.fault, 2) }
        guard timelines[q].completed >= fence else {
            unit.bus.diag.step = .selfTest
            let irq = unit.bus.read(Reg.irqStatus)
            snapshot(irq)
            _ = unit.bus.fail(.timedOut, unit.bus.diag.gpuStatus)
            return result(.timedOut, 2)
        }
        unit.dma.syncForCPU(data)
        let v = Bytes.frozen(m)
        // `count` words of `want` followed by one untouched word.
        func verify(_ at: Int, _ count: Int, _ want: UInt32, _ stage: UInt8) -> AdrenoSelfTestResult? {
            var i = 0
            while i <= count {
                let o = at + i * 4, got = Bytes.r32(v, o)
                if got != (i < count ? want : 0) {
                    var r = result(.fault, stage)
                    r.offset = UInt32(o); r.value = got
                    return r
                }
                i += 1
            }
            return nil
        }
        if let r = verify(0, 1, mark, 3) { return r }
        if let r = verify(0x100, 700, pattern, 4) { return r }
        if method != .inline, let r = verify(0x1000, 700, pattern, 5) { return r }
        let t0 = Bytes.r64(v, 0x10), t1 = Bytes.r64(v, 0x18)
        guard t0 != 0, t1 >= t0 else { return result(.fault, 6) }
        return result(.success, 7, t1 - t0)
    }
}
