// WCN7850 station driver: bring-up, teardown, and the public face.

public struct QCAWirelessOptions {
    /// Interrupt message to program. Nil adopts one already programmed, or
    /// aims the chip's messages at scratch memory.
    public var msi: QCAWirelessMSI?
    /// Board data variant, as in `qcom,calibration-variant`.
    public var variant = HardwareName()
    /// Replaces the address firmware reports when nonzero.
    public var address: UInt64 = 0
    /// Limit for each firmware exchange.
    public var timeout: UInt64 = 5_000_000
    /// Most memory firmware may request for itself.
    public var memoryBudget: UInt64 = 64 << 20
    public var allowHT = true
    /// Called with the raw value of each bring-up step as it begins.
    public var progress: (@convention(c) (UInt8) -> Void)?
    public init() {}
}

public enum QCAWirelessStep: UInt8 {
    case off, files, identify, reset, memory, boot, router, register, grant, capabilities, regulatory, board
    case companion, mission, transport, connect, services, initialize, ready, dataVersion, dataRings, radio
    case interface, running
}

public struct QCAWirelessDiagnostics {
    public var step = QCAWirelessStep.off
    public var status = DriverStatus.success
    /// Raw code behind the latest failure.
    public var code: UInt32 = 0
    public var bootStage: UInt8 = 0
    /// Link registers at the moment bring-up failed.
    public var link: MHISnapshot?
    public var image = QCAWirelessImageSource.none
    public var board = QCAWirelessBoardMatch.none
    public var regulatory = QCAWirelessBoardMatch.none
    public var info = QCAWirelessInfo()
    public var grantedBytes: UInt64 = 0
    public var country: UInt16 = 0
    public var channels = 0
    public var lastCommand: UInt32 = 0
    public var lastEvent: UInt32 = 0
    public var scanReason: UInt32 = 0
    public var managementSent = 0, managementReceived = 0, managementFailed = 0
    public var sent = 0, sendFailed = 0, received = 0, dropped = 0, replayed = 0, malformed = 0, overflowed = 0
    public init() {}
}

/// Driver for one WCN7850 (17cb:1107). The caller powers the module, trains
/// the PCI link, and enables the function. Copies share one instance.
public struct QCAWirelessDriver<R: RegisterAccess, P: PCIBusConfig, C: DriverClock, D: DeviceDMA, F: FirmwareStore>: WirelessLink {
    let core: UnsafeMutablePointer<QCAWirelessCore<R, P, C, D, F>>

    public static var storageNeeded: Int {
        MemoryLayout<QCAWirelessCore<R, P, C, D, F>>.stride + MemoryLayout<D>.stride + QCAWirelessRings.arenaBytes
    }
    /// Device memory needed beyond firmware images and firmware's own grants.
    public static var deviceMemoryNeeded: Int { QCAWirelessRings.controlBytes + QCAWirelessRings.dataBytes + QCAWirelessRings.bootBytes }

    public init?(bar: R, config: P, clock: C, dma: D, firmware: F, arena: inout StorageArena,
                 bus: UInt8 = 1, device: UInt8 = 0, function: UInt8 = 0, options: QCAWirelessOptions = QCAWirelessOptions()) {
        guard let d = arena.place(dma),
              let c = QCAWirelessCore(pci: QCAWirelessPCI(bar: bar, config: config, clock: clock, bus: bus, device: device, function: function),
                                      clock: clock, dma: d, store: firmware, options: options, arena: &arena),
              let p = arena.place(c) else { return nil }
        core = p
    }

    public var diagnostics: QCAWirelessDiagnostics { core.pointee.diag }
    public var isRunning: Bool { core.pointee.running && !core.pointee.dead }
    public var address: UInt64 { core.pointee.address }

    public func power(_ on: Bool) -> DriverStatus { on ? core.pointee.powerOn() : core.pointee.powerOff() }
    public func setCountry(_ code: UInt16) -> DriverStatus { core.pointee.setCountry(code) }
    public func beginScan() -> DriverStatus { core.pointee.beginScan() }
    public func prepareJoin(_ network: WirelessNetwork, beacon: UnsafeRawBufferPointer) -> DriverStatus {
        core.pointee.prepareJoin(network, beacon)
    }
    public func sendManagement(_ frame: UnsafeRawBufferPointer) -> DriverStatus { core.pointee.sendManagement(frame) }
    public func associated(_ a: WirelessAssociation, response: UnsafeRawBufferPointer) -> DriverStatus {
        core.pointee.associated(a, response)
    }
    public func installKey(index: UInt8, cipher: WirelessCipher, pairwise: Bool, key: UnsafeRawBufferPointer,
                           receiveCounter: UInt64) -> DriverStatus {
        core.pointee.installKey(index, cipher, pairwise, key, receiveCounter)
    }
    public func authorize() -> DriverStatus { core.pointee.authorize() }
    public func sendData(_ ethernet: UnsafeRawBufferPointer) -> DriverStatus { core.pointee.sendData(ethernet) }
    public func leave() -> DriverStatus { core.pointee.leave() }
    public func nextEvent(into buffer: UnsafeMutableRawBufferPointer) -> WirelessLinkEvent { core.pointee.nextEvent(buffer) }
    /// Services the chip without taking an event.
    public func poll() { core.pointee.service() }

    public func describe(_ w: inout TextWriter) {
        let d = core.pointee.diag
        w.text("wcn7850"); w.kv("step", Int(d.step.rawValue)); w.kv("status", d.status.label)
        w.kv("code", hex: UInt64(d.code)); w.kv("boot", Int(d.bootStage))
        w.kv("image", Int(d.image.rawValue)); w.kv("board", Int(d.board.rawValue))
        w.kv("chip", UInt64(d.info.chip)); w.kv("bid", UInt64(d.info.board)); w.text(" build="); w.name(d.info.build)
        w.kv("granted", d.grantedBytes); w.kv("channels", d.channels)
        w.kv("cmd", hex: UInt64(d.lastCommand)); w.kv("ev", hex: UInt64(d.lastEvent))
        w.kv("mtx", d.managementSent); w.kv("mrx", d.managementReceived); w.kv("mfail", d.managementFailed)
        w.kv("tx", d.sent); w.kv("txfail", d.sendFailed); w.kv("rx", d.received); w.kv("drop", d.dropped)
        w.kv("replay", d.replayed); w.kv("bad", d.malformed); w.kv("over", d.overflowed)
        w.byte(10)
        d.link?.describe(&w)
    }

    /// How the channel list came about.
    public func describeChannels(_ w: inout TextWriter) {
        let r = core.pointee.radio, c = core.pointee.diag.country
        var low = 0, i = 0
        while let ch = core.pointee.channels.at(i) { if ch.isLow { low += 1 }; i += 1 }
        w.text("wcn7850-channels country=")
        if c == 0 { w.text("none") } else { var v = c.bigEndian; withUnsafeBytes(of: &v) { w.sanitized($0) } }
        w.kv("low", low); w.kv("high", i - low); w.kv("bands", UInt64(r.bands)); w.kv("offered", hex: r.offered)
        w.text(" limits="); w.decimal(UInt64(r.lowLimit)); w.byte(45); w.decimal(UInt64(r.lowTop))
        w.byte(44); w.decimal(UInt64(r.highLimit)); w.byte(45); w.decimal(UInt64(r.highTop))
        w.text(" rules="); w.decimal(UInt64(r.lowRules)); w.byte(44); w.decimal(UInt64(r.highRules))
        w.kv("other", UInt64(r.otherRules))
        w.byte(10)
    }
}

struct QCAWirelessCore<R: RegisterAccess, P: PCIBusConfig, C: DriverClock, D: DeviceDMA, F: FirmwareStore> {
    typealias Boot = MHIHost<R, C>
    typealias Router = QRTRLink<Boot>
    typealias Loader = QCAWirelessLoader<HostedChannel<Router>, C>
    typealias L = QCAWirelessRings

    var pci: QCAWirelessPCI<R, P, C>
    var clock: C
    let dma: UnsafeMutablePointer<D>
    let store: F
    let options: QCAWirelessOptions
    var diag = QCAWirelessDiagnostics()

    // Memory kept across power cycles, since some allocators never reuse it.
    var control = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var dataMemory = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var bootMemory = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var companion = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var devicePointers = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var hostPointers = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var engineMemory = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var managementMemory = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var queueMemory = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var interrupt = QCAWirelessMSI(address: 0, data: 0)
    let rings: UnsafeMutableBufferPointer<QCAWirelessRing>
    let segments: UnsafeMutableBufferPointer<DMABuffer>
    let grants: UnsafeMutableBufferPointer<DMABuffer>

    let router: UnsafeMutablePointer<Router>
    let routerMemory: UnsafeMutableRawBufferPointer
    var loader: Loader?
    var routed = false
    var touched = false
    var running = false
    var dead = false
    var reported = false
    var address: UInt64 = 0
    var wantedCountry: UInt16 = 0

    // Transport.
    var dataTaken = 0, controlTaken = 0
    var credits = 0, creditSize = 0, creditLimit = 0
    var controlEnd: UInt8 = 0, dataEnd: UInt8 = 0
    var controlLimit = 0
    var setupSeq: UInt8 = 0, controlSeq: UInt8 = 0, dataSeq: UInt8 = 0
    var reply: UInt64 = 0
    var replied = false
    var command: QCAWirelessCommand
    let scratch: UnsafeMutableRawBufferPointer

    // Firmware capabilities and pending completions.
    let services: UnsafeMutableBufferPointer<UInt32>
    var radio = QCAWirelessRadio()
    var seen = BitSet64()
    var result: UInt32 = 0
    let results: UnsafeMutableBufferPointer<UInt32>
    var dataVersion: UInt32 = 0
    var channels: FixedList<QCAWirelessChannel>
    var channelsStale = false
    var scanning = false
    var scanEnd: UInt64 = 0
    var scanID: UInt32 = 0
    var events: FixedQueue<QCAWirelessEvent>
    let eventMemory: UnsafeMutableRawBufferPointer
    var eventHead = 0, eventUsed = 0

    // Connection.
    var link = QCAWirelessConnection()
    var managementBusy = BitSet64()
    var managementRound: UInt32 = 0
    var transmitBusy = BitSet64()
    let posted: UnsafeMutableBufferPointer<UInt8>
    /// Receive counters: 17 unicast, 17 for each of four group keys, and
    /// one for management frames.
    let counters: UnsafeMutableBufferPointer<UInt64>
    var reorderPending = 0
    var reorderNumber: UInt32 = 0
    var scattered = BitSet64()
    var nextRing = 0

    init?(pci: QCAWirelessPCI<R, P, C>, clock: C, dma: UnsafeMutablePointer<D>, store: F,
          options: QCAWirelessOptions, arena: inout StorageArena) {
        self.pci = pci; self.clock = clock; self.dma = dma; self.store = store
        var o = options
        o.timeout = min(max(o.timeout, 1000), 60_000_000)
        self.options = o
        rings = arena.table(QCAWirelessRing.self, L.total)
        segments = arena.table(DMABuffer.self, 64)
        grants = arena.table(DMABuffer.self, 52)
        guard let r = arena.table(Router.self, 1).baseAddress else { return nil }
        router = r
        routerMemory = arena.bytes(L.routerBytes)
        command = QCAWirelessCommand(arena.bytes(2048))
        scratch = arena.bytes(256)
        services = arena.table(UInt32.self, 20)
        channels = FixedList(arena.table(QCAWirelessChannel.self, 48))
        events = FixedQueue(arena.table(QCAWirelessEvent.self, 128))
        eventMemory = arena.bytes(L.eventBytes)
        posted = arena.table(UInt8.self, L.receiveBuffers)
        counters = arena.table(UInt64.self, 86)
        results = arena.table(UInt32.self, 32)
        guard !arena.exhausted else { return nil }
        var i = 0
        while i < L.total { rings[i] = L.spec(i); i += 1 }
        address = options.address
    }

    // MARK: Helpers

    mutating func until(_ limit: UInt64? = nil, _ f: (inout Self) -> Bool) -> Bool {
        var me = self, c = clock
        let ok = c.wait(microseconds: limit ?? options.timeout) { f(&me) }
        self = me; clock = c
        return ok
    }

    mutating func deadline(_ microseconds: UInt64) -> UInt64 {
        clock.now() &+ microseconds &* clock.ticksPerSecond / 1_000_000
    }
    mutating func passed(_ t: UInt64) -> Bool { Int64(bitPattern: clock.now() &- t) >= 0 }

    mutating func fail(_ s: DriverStatus, _ code: UInt32) {
        guard !dead else { return }
        dead = true; diag.status = s; diag.code = code
    }

    mutating func allocate(_ n: Int, _ alignment: Int = 4096) -> DMABuffer? {
        guard let b = dma.pointee.allocate(bytes: n, alignment: alignment) else { return nil }
        guard b.cpu.count >= n, b.device < 1 << 32, b.length <= (1 << 32) - b.device else {
            dma.pointee.free(b); diag.code = UInt32(truncatingIfNeeded: b.device >> 16); return nil
        }
        Bytes.zero(b.cpu)
        dma.pointee.syncForDevice(b)
        return b
    }

    mutating func reserve() -> DriverStatus {
        if control.cpu.count == 0 {
            guard let b = allocate(L.controlBytes) else { return .exhausted }
            control = b
            devicePointers = b.slice(0, 4096)!
            hostPointers = b.slice(4096, 4096)!
            var o = 12288, i = 0
            while i < L.total {
                rings[i].memory = b.slice(o, rings[i].count * rings[i].entry)!
                o += L.bytes(i); i += 1
            }
            func take(_ n: Int) -> DMABuffer { defer { o += n }; return b.slice(o, n)! }
            engineMemory = take(112 * 2048 + 32 * 256)
            managementMemory = take(L.managementBuffers * 2048)
            queueMemory = take(17 * L.queueStride)
        }
        if dataMemory.cpu.count == 0 {
            guard let b = allocate(L.dataBytes) else { return .exhausted }
            dataMemory = b
        }
        if bootMemory.cpu.count == 0 {
            guard let b = allocate(L.bootBytes) else { return .exhausted }
            bootMemory = b
        }
        return .success
    }

    // MARK: Power

    mutating func powerOn() -> DriverStatus {
        if running && !dead { return .success }
        if touched { _ = powerOff() }
        diag = QCAWirelessDiagnostics()
        dead = false; reported = false
        let s = bringUp()
        guard s == .success else {
            if !dead { diag.status = s }
            if routed { diag.link = router.pointee.link.snapshot() }
            let kept = diag
            shutdown()
            diag = kept
            return s
        }
        diag.step = .running
        running = true
        return .success
    }

    mutating func powerOff() -> DriverStatus {
        if running && !dead {
            _ = leave()
            _ = simple(0x5002, 87)
            _ = waitFor(.deleted, 1_000_000)
        }
        shutdown()
        diag.step = .off
        return .success
    }

    mutating func shutdown() {
        if running && !dead, var l = loader {
            l.client.timeout = 1_000_000
            _ = l.setRunning(false)
            loader = l
        }
        if touched { pci.shutdown() }
        touched = false; running = false; routed = false; loader = nil
        var i = 0
        while i < L.total { rings[i].live = false; i += 1 }
        forget()
        scanning = false; events.removeAll(); eventHead = 0; eventUsed = 0
        managementBusy = BitSet64(); transmitBusy = BitSet64(); scattered = BitSet64()
        Bytes.zero(UnsafeMutableRawBufferPointer(posted))
        if engineMemory.cpu.count > 0 { Bytes.zero(engineMemory.cpu) }
    }

    mutating func enter(_ step: QCAWirelessStep) {
        diag.step = step
        if !dead { diag.code = 0 }
        options.progress?(step.rawValue)
    }

    mutating func check(_ s: DriverStatus) -> Bool {
        if s != .success && diag.code == 0 { diag.code = pci.lastError }
        return s == .success
    }

    mutating func bringUp() -> DriverStatus {
        enter(.files)
        guard let images = QCAWirelessFiles.images(store) else { return .notReady }
        diag.image = images.source
        enter(.identify)
        var s = pci.identify()
        guard check(s) else { return s }
        enter(.reset)
        touched = true
        s = pci.reset(cold: true)
        guard check(s) else { return s }
        pci.holdLink()
        enter(.memory)
        s = reserve()
        guard s == .success else { return s }
        s = pci.enableMSI(options.msi)
        if s == .invalidArgument { return s }
        if s != .success {
            // Firmware expects interrupt messages to be on even when the
            // host polls, so they are aimed at a scratch page.
            interrupt = QCAWirelessMSI(address: control.device + 8192, data: 0)
            s = pci.enableMSI(interrupt)
        }
        if s == .success, let m = pci.msi { interrupt = m }

        enter(.boot)
        s = boot(images.main)
        guard s == .success else { return s }
        s = load(images.companion)
        guard s == .success else { return s }
        return startControl()
    }

    mutating func boot(_ image: UnsafeRawBufferPointer) -> DriverStatus {
        let size = 512 << 10, n = (image.count + size - 1) / size
        guard n <= segments.count, let table = bootMemory.slice(16384, n * 16) else { return .invalidArgument }
        let skip = image.count > size && Bytes.r32(image, size) == 0x464c_457f ? 1 : 0
        var i = 0
        while i < n {
            if segments[i].cpu.count == 0 {
                guard let b = allocate(size) else { return .exhausted }
                segments[i] = b
            }
            let part = Bytes.part(image, i * size, min(size, image.count - i * size))
            _ = Bytes.move(part, into: segments[i].cpu)
            dma.pointee.syncForDevice(segments[i])
            if i >= skip {
                Bytes.w64(segments[i].device, table.cpu, (i - skip) * 16)
                Bytes.w64(UInt64(part.count), table.cpu, (i - skip) * 16 + 8)
            }
            i += 1
        }
        guard let memory = bootMemory.slice(0, 16384), let slots = bootMemory.slice(20480, 32 * 8192),
              var host = Boot(regs: pci.regs.bar, clock: clock, memory: memory, slots: slots),
              let first = segments[0].slice(0, min(size, image.count)),
              let rest = table.slice(0, (n - skip) * 16) else { diag.code = pci.regs.bar.read32(8); return .fault }
        host.timeout = max(options.timeout, min(options.timeout * 4, 20_000_000))
        host.syncContext = UnsafeMutableRawPointer(dma)
        host.sync = { ctx, b, out in
            guard let d = ctx?.assumingMemoryBound(to: D.self) else { return }
            if out { d.pointee.syncForDevice(b) } else { d.pointee.syncForCPU(b) }
        }
        var s = host.prepare()
        if s == .success { s = host.boot(primary: first, segments: rest, window: MMIORange(base: 0, length: 1 << 36)) }
        diag.bootStage = host.stage
        guard s == .success else { diag.code = host.lastError; diag.link = host.snapshot(); return s }
        if address == 0 { address = LinkAddress.local(seed: UInt64(host.serial())) }

        enter(.router)
        var arena = StorageArena(routerMemory)
        guard let r = Router(link: host, arena: &arena, mtu: 8192, services: 16) else { return .exhausted }
        router.initialize(to: r)
        routed = true
        s = router.pointee.start()
        guard s == .success else { return s }
        let rt = router
        var found: QRTRService?
        _ = until { _ in
            rt.pointee.pump()
            found = rt.pointee.find(Loader.service, instance: 1) ?? rt.pointee.find(Loader.service)
            return found != nil || rt.pointee.link.failed
        }
        guard let svc = found, let id = router.pointee.bind(to: svc.address),
              let client = QMIClient(channel: HostedChannel(host: router, id: id), clock: clock, arena: &arena) else {
            diag.code = router.pointee.link.lastError
            return router.pointee.link.failed ? .fault : .timedOut
        }
        var l = Loader(client)
        l.client.timeout = max(options.timeout, min(options.timeout * 2, 10_000_000))
        l.memoryBudget = options.memoryBudget
        loader = l
        return .success
    }

    mutating func qmi(_ step: QCAWirelessStep, _ body: (inout Loader) -> DriverStatus) -> DriverStatus {
        guard var l = loader else { return .notReady }
        enter(step)
        let s = body(&l)
        loader = l
        diag.info = l.info
        if s != .success && diag.code == 0 { diag.code = UInt32(l.client.rawError != 0 ? l.client.rawError : l.client.lastError) }
        return s
    }

    mutating func load(_ image: UnsafeRawBufferPointer) -> DriverStatus {
        var s = qmi(.register) { $0.probe(); return $0.register() }
        guard s == .success else { return s }
        var me = self
        s = qmi(.grant) { l in
            l.provideChunks { i, size, kind in
                guard i < me.grants.count else { return nil }
                if me.grants[i].cpu.count < Int(size) {
                    if me.grants[i].cpu.count > 0 { me.dma.pointee.free(me.grants[i]) }
                    me.grants[i] = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
                    guard let b = me.allocate(Int(size), 65536) else { me.diag.code = kind; return nil }
                    me.grants[i] = b
                }
                me.diag.grantedBytes += UInt64(size)
                return me.grants[i].device
            }
        }
        diag.grantedBytes = me.diag.grantedBytes
        if s != .success && me.diag.code != 0 { diag.code = me.diag.code }
        if s == .success { s = qmi(.capabilities) { $0.identify() } }
        guard s == .success else { return s }
        let v = pci.subVendor, d = pci.subDevice, info = diag.info
        if let r = QCAWirelessFiles.select(store, subVendor: v, subDevice: d, info: info, variant: options.variant, regulatory: true) {
            diag.regulatory = r.match
            s = qmi(.regulatory) { $0.download(r.data, kind: 4) }
            guard s == .success else { return s }
        }
        enter(.board)
        guard let b = QCAWirelessFiles.select(store, subVendor: v, subDevice: d, info: info, variant: options.variant) else { return .notReady }
        diag.board = b.match
        s = qmi(.board) { $0.download(b.data) }
        guard s == .success else { return s }

        enter(.companion)
        if companion.cpu.count < image.count {
            guard let m = allocate(image.count) else { return .exhausted }
            companion = m
        }
        guard let m = companion.slice(0, image.count) else { return .exhausted }
        _ = Bytes.move(image, into: m.cpu)
        dma.pointee.syncForDevice(m)
        s = qmi(.companion) { $0.finish(companion: m) }
        guard s == .success else { return s }
        let t = scratch.bindMemory(to: UInt32.self)
        var i = 0
        while i < L.hardware { t[i] = L.shadow(i); i += 1 }
        return qmi(.mission) { $0.start(shadows: UnsafeBufferPointer(rebasing: t[0..<L.hardware])) }
    }

    // MARK: Events

    mutating func service() {
        guard running, !dead else { return }
        pump()
        if router.pointee.link.failed { fail(.fault, router.pointee.link.lastError); return }
        // Unsolicited indications would otherwise fill the link.
        var k = 0
        while k < 16, loader?.client.nextIndication() != nil { k += 1 }
        router.pointee.pump()
        if router.pointee.link.failed { fail(.fault, router.pointee.link.lastError); return }
        if scanning && passed(scanEnd) { stopScan(); diag.scanReason = 0xffff; emit(.scanDone) }
        if channelsStale { _ = sendChannels() }
    }

    mutating func pump() {
        guard !dead else { return }
        observeAll()
        guard !dead else { return }
        drainEngine(L.dataIn)
        drainEngine(L.controlIn)
        reclaim()
    }

    mutating func emit(_ e: WirelessLinkEvent) {
        if !events.push(QCAWirelessEvent(event: e)) { diag.overflowed &+= 1 }
    }

    mutating func nextEvent(_ out: UnsafeMutableRawBufferPointer) -> WirelessLinkEvent {
        service()
        if dead { return reportFailure() }
        guard running else { return .none }
        while let e = events.pop() {
            guard case .management(let n, _, _) = e.event else { return e.event }
            let fits = n <= out.count
            if fits { Bytes.ringRead(Bytes.frozen(eventMemory), at: eventHead, into: out, n) }
            eventHead = (eventHead + n) % eventMemory.count
            eventUsed -= n
            if fits { return e.event }
            diag.dropped &+= 1
        }
        let e = receiveData(out)
        return dead ? reportFailure() : e
    }

    mutating func reportFailure() -> WirelessLinkEvent {
        if reported || !running { return .none }
        reported = true
        return .failed
    }
}
