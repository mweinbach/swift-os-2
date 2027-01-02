/// What the DSP reports about itself.
public struct FastRPCCapabilities: Equatable {
    public var reported = false
    public var unsignedProcesses = false
    public var hvx64: UInt32 = 0, hvx128: UInt32 = 0
    public var vtcmPageBytes: UInt32 = 0, vtcmPages: UInt32 = 0
    /// Architecture, such as 0x81 for v81.
    public var architecture: UInt32 = 0
    public var hmxDepth: UInt32 = 0, hmxSpatial: UInt32 = 0
    public var asynchronous = false, notifications = false
    public init() {}
}

public enum FastRPCStep: UInt8 {
    case idle, capabilities, shell, memory, create, listener, ready, open, invoke, map, close, lost
}

public struct FastRPCConfig {
    /// Create a process that may load unsigned modules.
    public var unsigned = true
    /// With no shell file, ask the DSP to use one built into its firmware.
    public var allowBuiltInShell = false
    /// Initial process memory; zero picks the usual size for the shell.
    public var processBytes = 0
    /// Most memory the DSP may request for its heap.
    public var heapLimit = 64 << 20
    /// Largest single reverse reply or temporary copy buffer.
    public var transferLimit = 16 << 20
    public var timeoutMicroseconds: UInt64 = 10_000_000
    public var processName: StaticString = "swiftos"
    public init() {}
}

/// Memory the DSP can reach, as `FastRPCDriver.map` returns it.
public struct FastRPCMapping {
    public var id: UInt32
    public var buffer: DMABuffer
    /// Address inside the DSP process; zero for delayed mappings.
    public var remote: UInt64
}

public enum FastRPCMapKind: UInt32 {
    /// Mapped now; the DSP gets a fixed address.
    case fixed = 0
    /// Known to the DSP by descriptor.
    case descriptor = 2
    /// Known by descriptor and mapped on first use.
    case delayed = 3
}

/// A FastRPC user process on one DSP, with the reverse channel its loader
/// uses to read modules. One instance serves one context bank.
public struct FastRPCDriver<Channel: MessageChannel, Clock: DriverClock, DMA: DeviceDMA, Store: FirmwareStore>:
    RemoteCallDriver, FastRPCReverseMemory {
    enum Owner: UInt8 { case caller, shared, heap, file }
    struct Region { var map: FastRPCMapping; var kind: UInt32; var owner: Owner; var legacy: Bool; var mapped: Bool }

    public var channel: Channel
    public var clock: Clock
    public var dma: DMA
    public let platform: FastRPCPlatform
    public let stream: UInt32
    public var config: FastRPCConfig
    public private(set) var capabilities = FastRPCCapabilities()
    public private(set) var step = FastRPCStep.idle
    public private(set) var lastStatus = DriverStatus.success
    /// Raw status of the last failed call.
    public private(set) var lastCode: Int32 = 0
    /// Last process state the DSP announced.
    public private(set) var processState: UInt32 = 0
    public private(set) var reverseCalls = 0
    public private(set) var lastReverse: (handle: UInt32, scalars: UInt32, status: Int32) = (0, 0, 0)
    public private(set) var signals = 0
    public private(set) var strayReplies = 0
    /// The first words and length of the latest stray reply.
    public private(set) var lastStray: (context: UInt64, status: UInt64, bytes: Int) = (0, 0, 0)

    let tag: UInt64
    var client: UInt32
    var pd: UInt8 = 0
    var sequence: UInt32 = 0
    var lanes: UnsafeMutableBufferPointer<FastRPCLane>
    var scratch: UnsafeMutableRawBufferPointer
    var args: UnsafeMutableBufferPointer<RemoteCallArgument>
    var regions: FixedList<Region>
    var modules: FixedList<UInt32>
    var files: FastRPCFiles<Store>
    var reverse = FastRPCReverseCall()
    var request = FastRPCDriver.none, reply = FastRPCDriver.none
    var process: DMABuffer?, shellImage: DMABuffer?
    var session: UInt32 = 0, serial: UInt32 = 0, regionSerial: UInt32 = 200
    var lost = false
    var heapBytes = 0
    var legacyControl = false, legacyListener = false, polling = false
    var legacyProcess: UInt32 = 0
    var listening = false, retried = false
    var reverseContext: UInt32 = 0, reverseStatus: Int32 = -1, reverseBytes = 0
    var loadError: UnsafeMutableRawBufferPointer

    static var none: DMABuffer { DMABuffer(cpu: Bytes.emptyMutable, physical: 0) }
    static var forward: Int { 0 }
    static var listener: Int { 1 }
    static var nested: Int { 2 }
    static var reserve: Int { 96 }

    /// Host memory `arena` must provide.
    public static var arenaBytes: Int { 16 << 10 }

    /// `stream` is the `reg` of a `qcom,fastrpc-compute-cb` child, and `dma`
    /// must allocate inside that bank's address space. Modules and the
    /// shell come from `<directory>/<file>` in `store`.
    public init?(channel: Channel, clock: Clock, dma: DMA, store: Store, stream: UInt32,
                 platform: FastRPCPlatform = FastRPCPlatform(), directory: StaticString = "qcom/glymur/cdsp",
                 config: FastRPCConfig = FastRPCConfig(), arena: inout StorageArena) {
        guard stream > 0, let t = platform.address(0, length: 0, stream: stream),
              config.transferLimit >= 1 << 16, config.transferLimit <= 1 << 30,
              config.processBytes >= 0, config.processBytes <= 256 << 20 else { return nil }
        self.channel = channel; self.clock = clock; self.dma = dma
        self.platform = platform; self.stream = stream; self.config = config
        tag = t; client = stream
        lanes = arena.table(FastRPCLane.self, 3)
        scratch = arena.bytes(3 * 2048)
        args = arena.table(RemoteCallArgument.self, 12)
        regions = FixedList(arena.table(Region.self, 48))
        modules = FixedList(arena.table(UInt32.self, 16))
        files = FastRPCFiles(store: store, directory: Bytes.view(directory), arena: &arena)
        reverse.table = arena.table(Int.self, FastRPCReverseCall.limit * 2)
        loadError = arena.bytes(256)
        guard !arena.exhausted else { return nil }
        for i in 0..<3 { lanes[i] = FastRPCLane(packet: Self.none, tag: t, slot: UInt8(i + 1), reserve: Self.reserve) }
    }

    public var isOpen: Bool { session != 0 && !lost }
    /// The loader's message from the last failed module open.
    public var loadMessage: UnsafeRawBufferPointer { Bytes.text(Bytes.frozen(loadError), 0, loadError.count) }
    /// Text the DSP printed.
    public var log: UnsafeRawBufferPointer { Bytes.frozen(files.log, files.logged) }
    /// The last file the DSP asked for and did not get.
    public var missingFile: UnsafeRawBufferPointer { Bytes.frozen(files.missing, files.missingBytes) }

    mutating func fail(_ s: DriverStatus, _ code: Int32 = 0) -> DriverStatus {
        lastStatus = s; lastCode = code
        return s
    }

    // MARK: Transport

    mutating func allocate(_ n: Int) -> DMABuffer? {
        guard n > 0, n <= 1 << 30, let b = dma.allocate(bytes: Bytes.alignUp(n, 4096), alignment: 4096) else { return nil }
        guard b.device & 0xfff == 0, b.cpu.count >= n, platform.address(b.device, length: b.length, stream: stream) != nil else {
            dma.free(b); return nil
        }
        return b
    }

    mutating func prepareLanes() -> Bool {
        for i in 0..<3 where lanes[i].packet.cpu.count == 0 {
            guard let b = allocate(i == Self.forward ? 64 << 10 : 4096) else { return false }
            lanes[i].packet = b
        }
        return true
    }

    func ticks(_ us: UInt64) -> UInt64 {
        let r = clock.ticksPerSecond
        return us / 1_000_000 * r + us % 1_000_000 * r / 1_000_000
    }

    /// Builds arguments for lane `l` in its scratch area.
    func area(_ l: Int, _ o: Int, _ n: Int) -> UnsafeMutableRawBufferPointer { Bytes.part(scratch, l * 2048 + o, n) }
    func fresh(_ l: Int) -> UnsafeMutableRawBufferPointer { let a = area(l, 0, 2048); Bytes.zero(a); return a }
    func arg(_ l: Int, _ i: Int, _ b: UnsafeMutableRawBufferPointer, out: Bool = false) {
        args[l * 4 + i] = RemoteCallArgument(DMABuffer(cpu: b, physical: 0), writable: out)
    }
    func list(_ l: Int, _ n: Int) -> UnsafeBufferPointer<RemoteCallArgument> {
        UnsafeBufferPointer(start: args.baseAddress! + l * 4, count: n)
    }

    mutating func send(_ l: Int, handle: UInt32, method: UInt8, kernel: Bool,
                       _ a: UnsafeBufferPointer<RemoteCallArgument>, direct: UInt64 = 0) -> DriverStatus {
        guard !lost else { return .fault }
        guard !lanes[l].busy else { return .busy }
        let (sc, packed) = lanes[l].pack(method: method, a, direct: direct)
        guard let sc else { return packed }
        sequence &+= 1
        // Keep clear of the notification marker.
        if sequence == UInt32(FastRPCWire.notificationContext >> 16) { sequence += 1 }
        lanes[l].context = FastRPCWire.context(slot: lanes[l].slot, sequence: sequence, domain: pd)
        lanes[l].polled = polling && pd == 1 && handle > 20
        for i in 0..<a.count where FastRPCLane.isDirect(direct, i) && a[i].buffer.cpu.count > 0 { dma.syncForDevice(a[i].buffer) }
        dma.syncForDevice(lanes[l].span)
        let thread = client << 4 | UInt32(l)
        var msg: [5 of UInt64] = [0, 0, 0, 0, 0]
        let lane = lanes[l], id = kernel ? 0 : client
        return withUnsafeMutableBytes(of: &msg) { m -> DriverStatus in
            _ = FastRPCWire.encode(client: id, thread: thread, context: lane.context, handle: handle, scalars: sc,
                                   address: lane.base, size: UInt64(lane.used), into: m)
            let start = clock.now(), budget = ticks(min(config.timeoutMicroseconds, 1_000_000))
            while true {
                let s = channel.send(Bytes.frozen(m))
                if s == .success { lanes[l].busy = true; return .success }
                guard s == .busy else { return s }
                if clock.now() &- start >= budget { return .busy }
                // Reading lets the link return credit.
                drain()
                clock.relax()
            }
        }
    }

    mutating func drain() {
        var buf: [8 of UInt64] = [0, 0, 0, 0, 0, 0, 0, 0]
        withUnsafeMutableBytes(of: &buf) { m in
            for _ in 0..<32 {
                guard let n = channel.receive(into: m) else { break }
                let before = strayReplies
                defer {
                    if strayReplies != before { lastStray = (Bytes.r64(Bytes.frozen(m), 0), Bytes.r64(Bytes.frozen(m), 8), n) }
                }
                guard let r = FastRPCMessage(Bytes.frozen(m, n)) else { strayReplies += 1; continue }
                switch r {
                case let .reply(ctx, status, kind, _):
                    var taken = false
                    for i in 0..<3 where !taken { taken = lanes[i].accept(ctx, status, kind) }
                    if !taken { strayReplies += 1 }
                case let .process(c, state):
                    guard c == client else { break }
                    processState = state
                    if state != 0 && step != .close && pd == 1 { lost = true }
                case let .signal(c, _):
                    if c == client { signals += 1 }
                }
            }
        }
        for i in 0..<3 where lanes[i].watchesPoll {
            if let w = lanes[i].packet.slice(lanes[i].pollOffset, 4) { dma.syncForCPU(w) }
            lanes[i].checkPoll()
        }
    }

    mutating func finish(_ l: Int, _ a: UnsafeBufferPointer<RemoteCallArgument>) -> Int32? {
        let r = lanes[l].result
        lanes[l].busy = false
        guard r == 0 else { return r }
        dma.syncForCPU(lanes[l].span)
        for i in lanes[l].inputs..<a.count where FastRPCLane.isDirect(lanes[l].direct, i) && a[i].buffer.cpu.count > 0 {
            dma.syncForCPU(a[i].buffer)
        }
        lanes[l].unpack(a)
        return r
    }

    mutating func call(_ l: Int, _ handle: UInt32, _ method: UInt8, kernel: Bool = false,
                       _ a: UnsafeBufferPointer<RemoteCallArgument>, direct: UInt64 = 0) -> Int32? {
        let s = send(l, handle: handle, method: method, kernel: kernel, a, direct: direct)
        guard s == .success else { _ = fail(s); return nil }
        let start = clock.now(), budget = ticks(config.timeoutMicroseconds)
        while true {
            drain()
            if lanes[l].result != nil {
                let r = finish(l, a)
                if let r, r != 0 { _ = fail(FastRPCError.status(r), r) } else { _ = fail(.success) }
                return r
            }
            if lost { _ = fail(.fault, Int32(bitPattern: processState)); return nil }
            if l == Self.forward { serveListener() }
            if lanes[l].result == nil && clock.now() &- start >= budget {
                // The DSP may still own the buffers.
                lost = true
                _ = fail(.timedOut)
                return nil
            }
            clock.relax()
        }
    }

    mutating func call(_ l: Int, _ handle: UInt32, _ method: UInt8, kernel: Bool = false, count: Int) -> Int32? {
        call(l, handle, method, kernel: kernel, list(l, count))
    }

    // MARK: Lifecycle

    /// Asks the DSP what it supports. `openSession` does this itself.
    @discardableResult
    public mutating func queryCapabilities() -> DriverStatus {
        guard session == 0, !lost else { return fail(.busy) }
        step = .capabilities
        guard prepareLanes() else { return fail(.exhausted) }
        let a = fresh(0)
        Bytes.w32(255, a, 0)
        arg(0, 0, Bytes.part(a, 0, 4)); arg(0, 1, Bytes.part(a, 16, 255 * 4), out: true)
        pd = 0
        guard let r = call(0, FastRPCWire.utilitiesHandle, 0, kernel: true, count: 2) else { return lastStatus }
        if FastRPCError.code(r) == FastRPCError.unsupported { capabilities = FastRPCCapabilities(); return fail(.unsupported, r) }
        guard r == 0 else { return lastStatus }
        func v(_ i: Int) -> UInt32 { Bytes.r32(Bytes.frozen(a), 12 + i * 4) }
        var c = FastRPCCapabilities()
        c.reported = true; c.unsignedProcesses = v(1) != 0
        c.hvx64 = v(2); c.hvx128 = v(3); c.vtcmPageBytes = v(4); c.vtcmPages = v(5)
        c.architecture = v(6); c.hmxDepth = v(7); c.hmxSpatial = v(8)
        c.asynchronous = v(9) != 0; c.notifications = v(10) != 0
        capabilities = c
        return .success
    }

    func findShell() -> UnsafeRawBufferPointer? {
        withUnsafeTemporaryAllocation(byteCount: 32, alignment: 8) { b -> UnsafeRawBufferPointer? in
            var w = ByteWriter(b)
            w.raw(Bytes.view(config.unsigned ? "fastrpc_shell_unsigned" : "fastrpc_shell"))
            let plain = w.count
            w.u8(95); w.u8(48 + platform.domain.rawValue)
            return files.lookup(w.written) ?? files.lookup(Bytes.frozen(b, plain))
        }
    }

    /// Creates the DSP process and starts serving its loader.
    public mutating func start() -> DriverStatus {
        guard session == 0, !lost else { return fail(.busy) }
        guard !config.unsigned || platform.domain.allowsUnsigned else { return fail(.unsupported) }
        if !capabilities.reported {
            let s = queryCapabilities()
            guard s == .success || s == .unsupported else { return s }
        }
        if config.unsigned && capabilities.reported && !capabilities.unsignedProcesses { return fail(.unsupported) }

        step = .shell
        var attrs: UInt32 = config.unsigned ? 0x8 : 0
        let shell: UnsafeRawBufferPointer
        if let s = findShell() { shell = s }
        else if config.allowBuiltInShell { shell = Bytes.empty; attrs |= 0x20 }
        else { return fail(.notReady) }
        guard shell.count <= 5 << 20 else { return fail(.invalidArgument) }
        if shell.count > 0 {
            guard Bytes.r32(shell, 0) == 0x464c_457f, Bytes.r16(shell, 18) == 164 else { return fail(.invalidArgument) }
        }

        step = .memory
        let size = config.processBytes > 0 ? config.processBytes : Bytes.alignUp(max(shell.count > 0 ? 2 << 20 : 5 << 20, shell.count * 4), 1 << 20)
        guard let mem = allocate(size) else { return fail(.exhausted) }
        process = mem
        dma.syncForDevice(mem)
        guard let image = shell.count > 0 ? allocate(shell.count) : Self.none else { release(); return fail(.exhausted) }
        _ = Bytes.move(shell, into: image.cpu)

        step = .create
        let a = fresh(0)
        let name = Bytes.part(Bytes.view(config.processName), 0, min(config.processName.utf8CodeUnitCount, 63))
        Bytes.copy(name, into: a, at: 64)
        Bytes.w32(client, a, 0); Bytes.w32(UInt32(name.count + 1), a, 4); Bytes.w32(UInt32(shell.count), a, 8)
        Bytes.w32(1, a, 12); Bytes.w32(attrs, a, 16)
        Bytes.w64(mem.device | tag, a, 32); Bytes.w64(mem.length, a, 40)
        arg(0, 0, Bytes.part(a, 0, 24)); arg(0, 1, Bytes.part(a, 64, name.count + 1))
        args[2] = RemoteCallArgument(image.slice(0, shell.count) ?? Self.none, writable: false)
        arg(0, 3, Bytes.part(a, 32, 16))
        pd = 1; processState = 0
        let r = call(0, FastRPCWire.initHandle, attrs != 0 ? 7 : 6, kernel: true, list(0, 4), direct: 0b0100)
        if image.cpu.count > 0 { if lost { shellImage = image } else { dma.free(image) } }
        guard r == 0 else {
            let s = lastStatus
            if !lost { release() }
            return s
        }
        serial &+= 1
        if serial == 0 { serial = 1 }
        session = serial

        step = .listener
        let s = startListener()
        guard s == .success else {
            let code = lastCode
            closeSession(session)
            step = .listener
            return fail(s, code)
        }
        if capabilities.notifications { _ = processCall(10, nil) }
        guard !lost else { return lastStatus }
        step = .ready
        return fail(.success)
    }

    public mutating func openSession() -> UInt32? { start() == .success ? session : nil }

    func valid(_ s: UInt32) -> Bool { s != 0 && s == session && !lost }

    public mutating func closeSession(_ s: UInt32) {
        guard s != 0, s == session else { return }
        if lost { step = .lost; session = 0; return }
        step = .close
        listening = false
        let a = fresh(0)
        Bytes.w32(client, a, 0)
        arg(0, 0, Bytes.part(a, 0, 4))
        let r = call(0, FastRPCWire.initHandle, 1, kernel: true, count: 1)
        session = 0
        // Memory the DSP may still use stays allocated.
        guard r == 0 else { lost = true; step = .lost; return }
        release()
        step = .idle
    }

    /// Frees everything after the DSP itself has been stopped.
    public mutating func reset() {
        release()
        for i in 0..<3 where lanes[i].packet.cpu.count > 0 {
            dma.free(lanes[i].packet); lanes[i].packet = Self.none
        }
        session = 0; lost = false; capabilities = FastRPCCapabilities(); processState = 0
        step = .idle
        _ = fail(.success)
    }

    mutating func release() {
        for i in 0..<regions.count where regions[i].owner != .caller { dma.free(regions[i].map.buffer) }
        regions.removeAll(); modules.removeAll(); files.open.removeAll(); files.listing = false
        if let p = process { dma.free(p) }
        if let i = shellImage { dma.free(i) }
        process = nil; shellImage = nil
        if request.cpu.count > 0 { dma.free(request) }
        if reply.cpu.count > 0 { dma.free(reply) }
        request = Self.none; reply = Self.none
        for i in 0..<3 { lanes[i].busy = false; lanes[i].result = nil }
        pd = 0; heapBytes = 0; listening = false; polling = false
        legacyControl = false; legacyListener = false; legacyProcess = 0
    }

    // MARK: Modules

    public mutating func openModule(session s: UInt32, name: UnsafeRawBufferPointer) -> UInt32? {
        guard valid(s) else { _ = fail(.notReady); return nil }
        guard name.count > 0, name.count < 1024 else { _ = fail(.invalidArgument); return nil }
        guard !modules.isFull else { _ = fail(.exhausted); return nil }
        step = .open
        Bytes.zero(loadError)
        guard openAny(name) == 0 else { return nil }
        let a = Bytes.frozen(area(0, 0, 2048))
        let handle = Bytes.r32(a, 16), code = Int32(bitPattern: Bytes.r32(a, 20))
        guard code == 0 else {
            Bytes.copy(Bytes.text(a, 1280, 255), into: loadError)
            _ = fail(.notReady, code)
            return nil
        }
        modules.append(handle)
        step = .ready
        return handle
    }

    mutating func openAny(_ name: UnsafeRawBufferPointer) -> Int32? {
        let r = openCall(name)
        guard let v = r, v != 0, !legacyControl else { return r }
        legacyControl = true
        return openCall(name)
    }

    mutating func openCall(_ name: UnsafeRawBufferPointer) -> Int32? {
        let a = fresh(0)
        Bytes.w32(UInt32(name.count + 1), a, 0); Bytes.w32(255, a, 4)
        Bytes.copy(name, into: a, at: 128)
        arg(0, 0, Bytes.part(a, 0, 8)); arg(0, 1, Bytes.part(a, 128, name.count + 1))
        arg(0, 2, Bytes.part(a, 16, 8), out: true); arg(0, 3, Bytes.part(a, 1280, 255), out: true)
        return call(0, legacyControl ? 0 : 8, legacyControl ? 0 : 2, count: 4)
    }

    @discardableResult
    public mutating func closeModule(session s: UInt32, module: UInt32) -> DriverStatus {
        guard valid(s) else { return fail(.notReady) }
        guard let i = modules.firstIndex({ $0 == module }) else { return fail(.invalidArgument) }
        let a = fresh(0)
        Bytes.w32(module, a, 0); Bytes.w32(255, a, 4)
        arg(0, 0, Bytes.part(a, 0, 8)); arg(0, 1, Bytes.part(a, 16, 4), out: true); arg(0, 2, Bytes.part(a, 1280, 255), out: true)
        guard call(0, legacyControl ? 0 : 8, legacyControl ? 1 : 3, count: 3) == 0 else { return lastStatus }
        modules.swapRemove(i)
        let code = Int32(bitPattern: Bytes.r32(Bytes.frozen(a), 16))
        return code == 0 ? .success : fail(.fault, code)
    }

    public mutating func invoke(session s: UInt32, module: UInt32, method: UInt8,
                                arguments: UnsafeBufferPointer<RemoteCallArgument>) -> Int32? {
        guard valid(s) else { _ = fail(.notReady); return nil }
        guard modules.firstIndex({ $0 == module }) != nil else { _ = fail(.invalidArgument); return nil }
        step = .invoke
        var direct: UInt64 = 0
        for i in 0..<min(arguments.count, 64) where isShared(arguments[i].buffer) { direct |= 1 << UInt64(i) }
        let need = FastRPCLane.needed(arguments, direct: direct, reserve: Self.reserve)
        var saved: DMABuffer?
        if need > lanes[0].packet.cpu.count {
            guard need <= config.transferLimit, let big = allocate(need) else { _ = fail(.exhausted); return nil }
            saved = lanes[0].packet
            lanes[0].packet = big
        }
        let r = call(0, module, method, arguments, direct: direct)
        if let saved, !lost { dma.free(lanes[0].packet); lanes[0].packet = saved }
        else if let saved { dma.free(saved) }
        if r == 0 { step = .ready }
        return r
    }

    func isShared(_ b: DMABuffer) -> Bool {
        guard b.cpu.count > 0 else { return false }
        for i in 0..<regions.count {
            let m = regions[i].map.buffer
            guard regions[i].owner == .caller || regions[i].owner == .shared,
                  b.device >= m.device, b.device - m.device < m.length, b.length <= m.length - (b.device - m.device) else { continue }
            if UInt(bitPattern: b.cpu.baseAddress) == UInt(bitPattern: m.cpu.baseAddress) + UInt(b.device - m.device) { return true }
        }
        return false
    }

    // MARK: Tuning

    /// Calls the process control interface, which older firmware exposes
    /// only as a module opened by name.
    mutating func processCall(_ method: UInt8, _ first: UInt32?, _ second: UInt32? = nil) -> Int32? {
        func fill(_ d: Self) -> Int {
            let a = d.fresh(0)
            guard let first else { return 0 }
            Bytes.w32(first, a, 0)
            if let second { Bytes.w32(second, a, 4) }
            d.arg(0, 0, Bytes.part(a, 0, second == nil ? 4 : 8))
            return 1
        }
        if legacyProcess == 0 {
            let r = call(0, 4, method, count: fill(self))
            guard let v = r, v != 0, legacyListener || legacyControl else { return r }
            let code = lastCode, status = lastStatus
            guard openAny(Bytes.view("adsp_current_process")) == 0 else { _ = fail(status, code); return r }
            let a = Bytes.frozen(area(0, 0, 64))
            guard Bytes.r32(a, 20) == 0, Bytes.r32(a, 16) != 0 else { _ = fail(status, code); return r }
            legacyProcess = Bytes.r32(a, 16)
        }
        return call(0, legacyProcess, method - 2, count: fill(self))
    }

    /// Asks the DSP to keep call latency under `microseconds`; 10000 or
    /// more turns the request off.
    @discardableResult
    public mutating func setLatency(_ microseconds: UInt32) -> DriverStatus {
        guard isOpen else { return fail(.notReady) }
        _ = processCall(6, min(max(microseconds, 1), 10000))
        return lastStatus
    }

    /// Lets the DSP complete short calls through shared memory.
    @discardableResult
    public mutating func setPollMode(_ on: Bool) -> DriverStatus {
        guard isOpen else { return fail(.notReady) }
        guard platform.pollMode else { return fail(.unsupported) }
        if processCall(9, on ? 1 : 0, 10000) == 0 { polling = on }
        return lastStatus
    }

    // MARK: Memory

    mutating func nextRegion() -> UInt32 { regionSerial += 1; return regionSerial }

    /// Allocates memory that calls pass to the DSP without copying.
    public mutating func allocateShared(bytes: Int) -> FastRPCMapping? {
        guard isOpen else { _ = fail(.notReady); return nil }
        guard !regions.isFull, let b = allocate(bytes) else { _ = fail(.exhausted); return nil }
        let m = FastRPCMapping(id: nextRegion(), buffer: b, remote: 0)
        regions.append(Region(map: m, kind: 0, owner: .shared, legacy: false, mapped: false))
        return m
    }

    /// Maps page-aligned memory from this driver's address space into the
    /// DSP process.
    public mutating func map(_ b: DMABuffer, kind: FastRPCMapKind = .fixed) -> FastRPCMapping? {
        guard isOpen else { _ = fail(.notReady); return nil }
        guard b.cpu.count > 0, b.device & 0xfff == 0, b.cpu.count % 4096 == 0, b.cpu.count <= 1 << 30,
              platform.address(b.device, length: b.length, stream: stream) != nil else { _ = fail(.invalidArgument); return nil }
        step = .map
        let m = attach(0, b, kind.rawValue, .caller, legacy: false)
        if m != nil { step = .ready }
        return m
    }

    /// Allocates memory and maps it into the DSP process.
    public mutating func mapShared(bytes: Int, kind: FastRPCMapKind = .fixed) -> FastRPCMapping? {
        guard isOpen else { _ = fail(.notReady); return nil }
        guard !regions.isFull, let b = allocate(bytes) else { _ = fail(.exhausted); return nil }
        step = .map
        let m = attach(0, b, kind.rawValue, .shared, legacy: false)
        if m != nil { step = .ready }
        return m
    }

    mutating func attach(_ l: Int, _ b: DMABuffer, _ kind: UInt32, _ owner: Owner, legacy: Bool) -> FastRPCMapping? {
        guard !regions.isFull else {
            if owner != .caller { dma.free(b) }
            _ = fail(.exhausted); return nil
        }
        let id = nextRegion()
        dma.syncForDevice(b)
        let a = fresh(l)
        let host: UInt64 = legacy && owner == .heap ? 0 : b.device
        Bytes.w32(client, a, 0)
        Bytes.w64(b.device | tag, a, 64); Bytes.w64(b.length, a, 72)
        arg(l, 1, Bytes.part(a, 64, 16))
        let r: Int32?
        if legacy {
            Bytes.w32(kind, a, 4); Bytes.w64(host, a, 8); Bytes.w32(16, a, 16)
            arg(l, 0, Bytes.part(a, 0, 24)); arg(l, 2, Bytes.part(a, 96, 8), out: true)
            r = call(l, FastRPCWire.initHandle, 4, kernel: true, count: 3)
        } else {
            Bytes.w32(id, a, 4); Bytes.w32(kind, a, 12); Bytes.w64(host, a, 16); Bytes.w32(16, a, 24)
            arg(l, 0, Bytes.part(a, 0, 32)); arg(l, 2, Bytes.emptyMutable); arg(l, 3, Bytes.part(a, 96, 8), out: true)
            r = call(l, FastRPCWire.initHandle, 10, kernel: true, count: 4)
        }
        guard r == 0 else {
            if owner != .caller && !lost { dma.free(b) }
            return nil
        }
        let m = FastRPCMapping(id: id, buffer: b, remote: Bytes.r64(Bytes.frozen(a), 96))
        regions.append(Region(map: m, kind: kind, owner: owner, legacy: legacy, mapped: true))
        return m
    }

    mutating func detach(_ l: Int, _ i: Int) -> DriverStatus {
        let g = regions[i]
        if g.mapped {
            let a = fresh(l)
            Bytes.w32(client, a, 0)
            if !g.legacy { Bytes.w32(g.map.id, a, 4) }
            Bytes.w64(g.map.remote, a, 8); Bytes.w64(g.map.buffer.length, a, 16)
            arg(l, 0, Bytes.part(a, 0, 24))
            guard call(l, FastRPCWire.initHandle, g.legacy ? 5 : 11, kernel: true, count: 1) == 0 else { return lastStatus }
        }
        if g.owner != .caller { dma.free(g.map.buffer) }
        if g.owner == .heap || g.owner == .file { heapBytes -= g.map.buffer.cpu.count }
        regions.swapRemove(i)
        return fail(.success)
    }

    /// Undoes `map`, `mapShared`, or `allocateShared`.
    @discardableResult
    public mutating func unmap(_ id: UInt32) -> DriverStatus {
        guard isOpen else { return fail(.notReady) }
        guard let i = regions.firstIndex({ $0.map.id == id && ($0.owner == .caller || $0.owner == .shared) }) else {
            return fail(.invalidArgument)
        }
        return detach(0, i)
    }

    // MARK: Reverse channel

    var listenerHandle: UInt32 { legacyListener ? 3 : 7 }
    func listenerMethod(_ m: UInt8) -> UInt8 { legacyListener ? m - 2 : m }

    mutating func startListener() -> DriverStatus {
        guard let q = allocate(16 << 10) else { return fail(.exhausted) }
        request = q
        guard let p = allocate(64 << 10) else { return fail(.exhausted) }
        reply = p
        var r = call(0, 7, 5, count: 0)
        if r == FastRPCError.remote(FastRPCError.transport) || r == FastRPCError.remote(FastRPCError.noSuchModule)
            || r == FastRPCError.remote(FastRPCError.unsupported) {
            legacyListener = true
            r = call(0, 3, 3, count: 0)
        }
        guard r == 0 else { return lastStatus }
        reverseContext = 0; reverseStatus = -1; reverseBytes = 0; retried = false
        listening = true
        let s = postListener()
        if s != .success { listening = false }
        return fail(s)
    }

    func listenerArgs() -> UnsafeBufferPointer<RemoteCallArgument> {
        let a = area(1, 0, 64)
        arg(1, 0, Bytes.part(a, 0, 16))
        args[5] = RemoteCallArgument(reply.slice(0, reverseBytes) ?? Self.none, writable: false)
        arg(1, 2, Bytes.part(a, 32, 16), out: true)
        args[7] = RemoteCallArgument(request, writable: true)
        return list(1, 4)
    }

    mutating func postListener() -> DriverStatus {
        let a = area(1, 0, 64)
        Bytes.zero(a)
        if reverseStatus != 0 { reverseBytes = 0 }
        Bytes.w32(reverseContext, a, 0); Bytes.w32(UInt32(bitPattern: reverseStatus), a, 4)
        Bytes.w32(UInt32(reverseBytes), a, 8); Bytes.w32(UInt32(request.cpu.count), a, 12)
        return send(1, handle: listenerHandle, method: listenerMethod(6), kernel: false, listenerArgs(), direct: 0b1010)
    }

    /// Answers calls the DSP made while no forward call was running.
    public mutating func poll() {
        guard isOpen else { return }
        drain()
        serveListener()
    }

    mutating func serveListener() {
        guard listening, lanes[1].busy, lanes[1].result != nil, let r = finish(1, listenerArgs()) else { return }
        if r != 0 {
            if r == FastRPCError.interrupted { reverseContext = 0; reverseStatus = -1 }
            else if r == FastRPCError.remote(FastRPCError.badState) || retried {
                listening = false; lastReverse = (listenerHandle, 0, r); return
            } else { retried = true; reverseStatus = r }
        } else {
            retried = false
            let a = Bytes.frozen(area(1, 32, 16))
            reverseContext = Bytes.r32(a, 0)
            let handle = Bytes.r32(a, 4), sc = Bytes.r32(a, 8), need = Int(Bytes.r32(a, 12))
            reverseStatus = serve(handle, sc, need)
            reverseCalls += 1
            lastReverse = (handle, sc, reverseStatus)
        }
        guard !lost else { return }
        if postListener() != .success { listening = false }
    }

    mutating func grow(_ b: inout DMABuffer, _ n: Int, keep: Int) -> Bool {
        if n <= b.cpu.count { return true }
        guard n <= config.transferLimit, let bigger = allocate(Bytes.alignUp(n, 64 << 10)) else { return false }
        _ = Bytes.move(Bytes.frozen(b.cpu, keep), into: bigger.cpu)
        dma.free(b)
        b = bigger
        return true
    }

    mutating func serve(_ handle: UInt32, _ sc: UInt32, _ need: Int) -> Int32 {
        reverseBytes = 0
        if need > request.cpu.count {
            let have = request.cpu.count
            var q = request
            guard grow(&q, need, keep: have) else { return FastRPCError.badSize }
            request = q
            let a = fresh(2)
            let rest = q.slice(have, q.cpu.count - have)!
            Bytes.w32(reverseContext, a, 0); Bytes.w32(UInt32(have), a, 4); Bytes.w32(UInt32(rest.cpu.count), a, 8)
            arg(2, 0, Bytes.part(a, 0, 12)); arg(2, 1, Bytes.part(a, 32, 4), out: true)
            args[10] = RemoteCallArgument(rest, writable: true)
            guard let r = call(2, listenerHandle, listenerMethod(7), list(2, 3), direct: 0b100) else { return FastRPCError.transport }
            guard r == 0 else { return r }
        }
        var c = reverse
        var s = c.parse(sc, Bytes.frozen(request.cpu, need))
        guard s == 0 else { return s }
        var p = reply
        guard grow(&p, c.replyBytes, keep: 0) else { return FastRPCError.noSharedMemory }
        reply = p
        c.bind(reply.cpu)
        switch handle {
        case 0: s = control(c)
        case 1:
            var f = files
            s = f.serve(c, &self)
            files = f
        case 2: s = memoryCall(c)
        case 3:
            if c.method == 0, c.shape(2, 4, 0, 0), let t = c.bytes(1, 0) { files.note(Bytes.text(t, 0, t.count)) }
            else { s = FastRPCError.unsupported }
        default: s = FastRPCError.noSuchModule
        }
        if s == 0 { reverseBytes = c.replyBytes }
        return s
    }

    func control(_ c: FastRPCReverseCall) -> Int32 {
        switch c.method {
        case 0:
            guard c.shape(2, 8, 2, 8), let n = c.string(1, 0), let e = c.room(1, 4) else { return FastRPCError.badParameter }
            let h: UInt32 = Bytes.equal(n, "apps_std") ? 1 : Bytes.equal(n, "apps_mem") ? 2 : Bytes.equal(n, "adspmsgd_apps") ? 3 : 0
            if h == 0 {
                c.put(UInt32(FastRPCError.badHandle), 4)
                FastRPCReverseCall.fill(e, Bytes.view("no such module"))
            } else { c.put(h) }
            return 0
        case 1:
            guard c.shape(1, 8, 2, 4) else { return FastRPCError.badParameter }
            return (1...3).contains(c.u32(0)) ? 0 : FastRPCError.noSuchModule
        default: return FastRPCError.unsupported
        }
    }

    mutating func memoryCall(_ c: FastRPCReverseCall) -> Int32 {
        switch c.method {
        case 0, 2:
            let wide = c.method == 2
            guard wide ? c.shape(1, 32, 1, 16) : c.shape(1, 20, 1, 8) else { return FastRPCError.badParameter }
            let len = wide ? c.u64(24) : UInt64(c.u32(16))
            let r = growHeap(flags: c.u32(8), bytes: len)
            guard r.status == 0 else { return r.status }
            if wide { c.put64(r.host); c.put64(r.remote, 8) } else {
                c.put(UInt32(truncatingIfNeeded: r.host)); c.put(UInt32(truncatingIfNeeded: r.remote), 4)
            }
            return 0
        case 1, 3:
            let wide = c.method == 3
            guard c.shape(1, wide ? 16 : 8, 0, 0) else { return FastRPCError.badParameter }
            return shrinkHeap(wide ? c.u64(0) : UInt64(c.u32(0)))
        default: return FastRPCError.unsupported
        }
    }

    mutating func heapBuffer(_ n: UInt64) -> DMABuffer? {
        guard n > 0, n <= UInt64(max(0, config.heapLimit - heapBytes)), !regions.isFull,
              let b = allocate(Int(n)) else { return nil }
        return b
    }

    mutating func shareFile(_ contents: UnsafeRawBufferPointer) -> UInt32? {
        guard let b = heapBuffer(UInt64(contents.count)) else { return nil }
        _ = Bytes.move(contents, into: b.cpu)
        guard let m = attach(2, b, FastRPCMapKind.descriptor.rawValue, .file, legacy: false) else { return nil }
        heapBytes += b.cpu.count
        return m.id
    }

    mutating func dropFile(_ fd: UInt32) -> Int32 {
        guard let i = regions.firstIndex({ $0.owner == .file && $0.map.id == fd }) else { return FastRPCError.badDescriptor }
        return detach(2, i) == .success ? 0 : FastRPCError.failed
    }

    mutating func growHeap(flags: UInt32, bytes n: UInt64) -> (status: Int32, host: UInt64, remote: UInt64) {
        guard n > 0, n <= 0x7fff_ffff else { return (FastRPCError.badParameter, 0, 0) }
        // Static-domain heaps need secure-world assignment.
        guard flags != 4, flags != 8 else { return (FastRPCError.unsupported, 0, 0) }
        guard let b = heapBuffer(n) else { return (FastRPCError.noSharedMemory, 0, 0) }
        let byDescriptor = flags == 0x10000
        guard let m = attach(2, b, byDescriptor ? FastRPCMapKind.delayed.rawValue : flags, .heap, legacy: !byDescriptor) else {
            return (FastRPCError.failed, 0, 0)
        }
        heapBytes += b.cpu.count
        return (0, byDescriptor ? b.device : 0, byDescriptor ? UInt64(m.id) : m.remote)
    }

    mutating func shrinkHeap(_ remote: UInt64) -> Int32 {
        guard let i = regions.firstIndex({ $0.owner == .heap && ($0.legacy ? $0.map.remote : UInt64($0.map.id)) == remote }) else {
            return FastRPCError.noSuchMapping
        }
        return detach(2, i) == .success ? 0 : FastRPCError.failed
    }
}
