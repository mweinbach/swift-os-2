public enum USBStorageStep: UInt8 { case idle, endpoints, inquiry, ready, capacity, protection, running, failed, closed }

/// Bulk-only USB mass storage. Call `start()` before use. Writes are
/// refused unless `writable` was requested and the medium allows them.
public struct USBMassStorage<H: USBHostController, C: DriverClock, M: DeviceDMA>: StorageDriver {
    enum Outcome { case passed(Int), failed, broken(DriverStatus) }

    static var dataBase: Int { 4096 }
    static var dataBytes: Int { 65536 }
    public static var memoryBytes: Int { 4096 + 65536 }

    public var host: H
    public var clock: C
    public var dma: M
    public let slot: UInt8
    public let interface: UInt8
    public let lun: UInt8
    public let writable: Bool
    public var timeoutMicroseconds: UInt64 = 10_000_000
    public private(set) var geometry = StorageGeometry(blockBytes: 512, blocks: 1, readOnly: true)!
    public private(set) var step = USBStorageStep.idle
    public private(set) var failedStep = USBStorageStep.idle
    public private(set) var model = HardwareName()
    public private(set) var writeProtected = false
    /// Sense key, additional code, and qualifier of the last failure.
    public private(set) var sense: UInt32 = 0
    public private(set) var lastCommand: UInt8 = 0
    public private(set) var lastError = 0
    public private(set) var resets = 0
    let input: USBEndpointDescriptor, output: USBEndpointDescriptor
    let mem: DMABuffer
    var tag: UInt32 = 0x5553_4200
    var removable = false
    var configured = false
    var stuck = false

    public init?(host: H, clock: C, dma: M, slot: UInt8, interface i: USBHostInterface, lun: UInt8 = 0, writable: Bool = false) {
        guard i.isStorage, lun < 16, let a = i.input, let b = i.output else { return nil }
        var m = dma
        guard let buf = m.allocate(bytes: Self.memoryBytes, alignment: 4096) else { return nil }
        guard buf.cpu.count >= Self.memoryBytes else { m.free(buf); return nil }
        self.host = host; self.clock = clock; self.dma = m; self.slot = slot; self.lun = lun; self.writable = writable
        interface = i.info.number; input = a; output = b; mem = buf
    }

    public init?(host: H, clock: C, dma: M, device: USBHostDevice, lun: UInt8 = 0, writable: Bool = false) {
        guard let i = device.find({ $0.isStorage }) else { return nil }
        self.init(host: host, clock: clock, dma: dma, slot: device.slot, interface: i, lun: lun, writable: writable)
    }

    // Command wrapper at 0, status wrapper at 64, replies at 512.
    func part(_ o: Int, _ n: Int) -> DMABuffer { mem.slice(o, n) ?? mem }
    var cdb: UnsafeMutableRawBufferPointer { Bytes.part(mem.cpu, 15, 16) }
    var reply: UnsafeRawBufferPointer { Bytes.part(Bytes.frozen(mem.cpu), 512, 512) }

    // MARK: Transport

    mutating func bulk(_ e: UInt8, _ b: DMABuffer) -> Int {
        var c = clock
        let r = host.exchange(slot: slot, endpoint: e, b, microseconds: timeoutMicroseconds, clock: &c)
        clock = c
        if r < 0 { lastError = r }
        if r == USBTransferError.stuck { stuck = true; step = .failed }
        return r
    }

    /// Bulk-only mass storage reset recovery.
    mutating func recover() -> Bool {
        guard !stuck else { return false }
        resets += 1
        guard host.request(slot: slot, USBSetup(0x21, 0xff, 0, UInt16(interface))) else { return false }
        let a = host.clearHalt(slot: slot, endpoint: input.address)
        let b = host.clearHalt(slot: slot, endpoint: output.address)
        return a == .success && b == .success
    }

    mutating func broken(_ r: Int) -> Outcome {
        if r == USBTransferError.gone { step = .failed; return .broken(.notReady) }
        let s: DriverStatus = r == USBTransferError.timedOut || r == USBTransferError.stuck ? .timedOut : .fault
        if !recover() && r == USBTransferError.timedOut { step = .failed }
        return .broken(s)
    }

    /// Starts a command block. Fill `cdb` afterwards.
    mutating func begin(_ op: UInt8) {
        Bytes.zero(Bytes.part(mem.cpu, 0, 32))
        mem.cpu[15] = op
    }

    mutating func run(_ cdbBytes: UInt8, _ length: Int = 0, at offset: Int = 512, toHost: Bool = true) -> Outcome {
        guard !stuck else { return .broken(.fault) }
        tag &+= 1
        lastCommand = mem.cpu[15]
        Bytes.w32(0x4342_5355, mem.cpu, 0); Bytes.w32(tag, mem.cpu, 4); Bytes.w32(UInt32(length), mem.cpu, 8)
        mem.cpu[12] = length > 0 && toHost ? 0x80 : 0
        mem.cpu[13] = lun; mem.cpu[14] = cdbBytes
        let cmd = part(0, 31)
        dma.syncForDevice(cmd)
        var r = bulk(output.address, cmd)
        guard r == 31 else { return broken(r) }

        var moved = 0
        if length > 0 {
            let d = part(offset, length), e = toHost ? input.address : output.address
            if toHost && length <= 512 { Bytes.zero(d.cpu) }
            dma.syncForDevice(d)
            r = bulk(e, d)
            if r == USBTransferError.stall {
                // The device ends the data stage early; status follows.
                guard host.clearHalt(slot: slot, endpoint: e) == .success else { return broken(r) }
            } else if r < 0 || r > length { return broken(r) }
            else { moved = r }
            if toHost { dma.syncForCPU(d) }
        }

        let st = part(64, 13)
        var tries = 0
        repeat {
            Bytes.zero(st.cpu)
            dma.syncForDevice(st)
            r = bulk(input.address, st)
            tries += 1
            if r == USBTransferError.stall && tries == 1 {
                guard host.clearHalt(slot: slot, endpoint: input.address) == .success else { return broken(r) }
                continue
            }
            if r == 0 && tries == 1 { continue } // Stray zero-length packet.
            break
        } while true
        guard r == 13 else { return broken(r) }
        dma.syncForCPU(st)
        let s = Bytes.frozen(st.cpu)
        guard Bytes.r32(s, 0) == 0x5342_5355, Bytes.r32(s, 4) == tag, s[12] <= 1 else {
            lastError = 0x100 + Int(s[12])
            return broken(0)
        }
        return s[12] == 0 ? .passed(moved) : .failed
    }

    mutating func readSense() {
        let op = lastCommand
        sense = 0
        begin(0x03); cdb[4] = 18
        if case .passed(let n) = run(6, 18, at: 1024) {
            let s = Bytes.part(Bytes.frozen(mem.cpu), 1024, 18)
            if s[0] & 0x7e == 0x70 && n >= 14 { sense = UInt32(s[2] & 0xf) << 16 | UInt32(s[12]) << 8 | UInt32(s[13]) }
            else if s[0] & 0x7e == 0x72 && n >= 4 { sense = UInt32(s[1] & 0xf) << 16 | UInt32(s[2]) << 8 | UInt32(s[3]) }
        }
        lastCommand = op
    }

    /// Runs the prepared command, retrying through unit attention and
    /// transport errors. Returns bytes moved or a failure.
    mutating func execute(_ n: UInt8, _ length: Int = 0, at offset: Int = 512, toHost: Bool = true) -> (DriverStatus, Int) {
        let lo = Bytes.r64(Bytes.frozen(cdb), 0), hi = Bytes.r64(Bytes.frozen(cdb), 8)
        var tries = 0, s = DriverStatus.fault
        while tries < 3 {
            tries += 1
            Bytes.w64(lo, cdb, 0); Bytes.w64(hi, cdb, 8)
            switch run(n, length, at: offset, toHost: toHost) {
            case .passed(let m): return (.success, m)
            case .broken(let e):
                s = e
                if stuck || step == .failed { return (e, 0) }
            case .failed:
                readSense()
                s = .fault
                switch sense >> 16 {
                case 6, 0xb, 0: continue
                case 2: if (sense >> 8) & 0xff == 4 { clock.delay(microseconds: 200_000); continue }; return (.notReady, 0)
                case 5: return (.unsupported, 0)
                case 7: return (.denied, 0)
                default: return (.fault, 0)
                }
            }
        }
        return (s, 0)
    }

    // MARK: Bring-up

    mutating func fail(_ s: DriverStatus) -> DriverStatus { failedStep = step; step = .failed; return s }

    /// Highest logical unit number. Devices with one unit may stall.
    public mutating func lastUnit() -> UInt8 {
        let b = Bytes.part(mem.cpu, 128, 1)
        b[0] = 0
        guard host.control(slot: slot, USBSetup(0xa1, 0xfe, 0, UInt16(interface), 1), b) == 1, b[0] < 16 else { return 0 }
        return b[0]
    }

    public mutating func start() -> DriverStatus {
        if step == .running { return .success }
        guard step != .closed, !stuck else { return .notReady }
        step = .endpoints
        if !configured {
            var s = host.configure(slot: slot, input)
            // Another unit of the same device may have configured them.
            if s == .busy && lun > 0 { s = .success }
            guard s == .success else { return fail(s) }
            s = host.configure(slot: slot, output)
            if s == .busy && lun > 0 { s = .success }
            guard s == .success else { return fail(s) }
            configured = true
        }
        // Some devices expect this query before their first command.
        _ = lastUnit()

        step = .inquiry
        begin(0x12); cdb[4] = 36
        var (s, n) = execute(6, 36)
        guard s == .success else { step = .inquiry; return fail(s) }
        guard n >= 5 else { return fail(.fault) }
        guard reply[0] & 0xe0 == 0 else { return fail(.notReady) }
        let kind = reply[0] & 0x1f
        guard kind == 0 || kind == 7 || kind == 0xe else { lastError = 0x200 + Int(kind); return fail(.unsupported) }
        removable = reply[1] & 0x80 != 0
        model = HardwareName()
        var i = 8, end = min(n, 32)
        while end > 8 && (reply[end - 1] == 0x20 || reply[end - 1] == 0) { end -= 1 }
        while i < end { model.append(reply[i] > 0x20 && reply[i] < 0x7f ? reply[i] : 0x5f); i += 1 }

        step = .ready
        var tries = 0, ready = false
        while !ready {
            begin(0x00)
            switch run(6) {
            case .passed: ready = true
            case .broken(let e):
                if stuck || step == .failed { failedStep = .ready; return e }
                if tries > 2 { return fail(e) }
            case .failed:
                readSense()
                let key = sense >> 16, code = (sense >> 8) & 0xff
                if key == 2 && code == 0x3a { return fail(.notReady) }
                if key == 2 && code == 4 && sense & 0xff == 2 { begin(0x1b); cdb[4] = 1; _ = execute(6) }
                else if key != 6 { clock.delay(microseconds: 250_000) }
                if tries > 20 { return fail(.notReady) }
            }
            tries += 1
        }

        step = .capacity
        begin(0x25)
        (s, n) = execute(10, 8)
        guard s == .success else { step = .capacity; return fail(s) }
        guard n == 8 else { return fail(.fault) }
        var last = UInt64(Bytes.r32be(reply, 0)), size = Int(Bytes.r32be(reply, 4))
        if last == 0xffff_ffff {
            begin(0x9e); cdb[1] = 0x10; cdb[13] = 32
            (s, n) = execute(16, 32)
            guard s == .success else { step = .capacity; return fail(s) }
            guard n >= 12 else { return fail(.fault) }
            last = Bytes.be64(reply, 0) ?? .max; size = Int(Bytes.r32be(reply, 8))
        }
        guard last < .max, size >= 512, size <= Self.dataBytes else { return fail(.unsupported) }

        writeProtected = false
        if writable {
            step = .protection
            begin(0x1a); cdb[1] = 8; cdb[2] = 0x3f; cdb[4] = 192
            (s, n) = execute(6, 192)
            if s == .success && n >= 4 { writeProtected = reply[2] & 0x80 != 0 }
            else if s != .unsupported && s != .success && s != .fault { return fail(s) }
            if step == .failed { failedStep = .protection; return s == .success ? .fault : s }
        }
        guard let g = StorageGeometry(blockBytes: size, blocks: last + 1, maxBlocks: Self.dataBytes / size,
                                      readOnly: !writable || writeProtected, removable: removable) else {
            step = .capacity; return fail(.unsupported)
        }
        geometry = g; step = .running
        return .success
    }

    // MARK: StorageDriver

    mutating func io(_ write: Bool, _ lba: UInt64, _ n: Int) -> DriverStatus {
        let count = UInt64(n / geometry.blockBytes)
        if lba + count > 0xffff_ffff {
            begin(write ? 0x8a : 0x88)
            Bytes.putBE(lba, width: 8, into: cdb, at: 2); Bytes.putBE(count, width: 4, into: cdb, at: 10)
        } else {
            begin(write ? 0x2a : 0x28)
            Bytes.putBE(lba, width: 4, into: cdb, at: 2); Bytes.putBE(count, width: 2, into: cdb, at: 7)
        }
        let (s, m) = execute(lba + count > 0xffff_ffff ? 16 : 10, n, at: Self.dataBase, toHost: !write)
        return s == .success && m != n ? .fault : s
    }

    var chunk: Int { geometry.maxBlocks * geometry.blockBytes }

    public mutating func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard step == .running else { return .notReady }
        var s = geometry.check(lba, bytes: out.count), o = 0
        while s == .success && o < out.count {
            let n = min(chunk, out.count - o)
            s = io(false, lba + UInt64(o / geometry.blockBytes), n)
            if s == .success { _ = Bytes.move(Bytes.part(Bytes.frozen(mem.cpu), Self.dataBase, n), into: out, at: o) }
            o += n
        }
        return s
    }

    public mutating func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        guard step == .running else { return .notReady }
        guard !geometry.readOnly else { return .denied }
        var s = geometry.check(lba, bytes: data.count), o = 0
        while s == .success && o < data.count {
            let n = min(chunk, data.count - o)
            _ = Bytes.move(Bytes.part(data, o, n), into: mem.cpu, at: Self.dataBase)
            s = io(true, lba + UInt64(o / geometry.blockBytes), n)
            o += n
        }
        return s
    }

    public mutating func flush() -> DriverStatus {
        guard step == .running else { return .notReady }
        if geometry.readOnly { return .success }
        begin(0x35)
        let (s, _) = execute(10)
        // Many flash drives have no cache to synchronize.
        return s == .unsupported ? .success : s
    }

    public mutating func close() {
        guard step != .closed else { return }
        step = .closed
        if !stuck { dma.free(mem) }
    }

    public func describe(_ w: inout TextWriter) {
        w.text("usb-storage"); w.kv("step", Int(step.rawValue))
        if failedStep != .idle { w.kv("failed", Int(failedStep.rawValue)) }
        if !model.isEmpty { w.text(" model="); w.name(model) }
        if step == .running {
            w.kv("block", geometry.blockBytes); w.kv("blocks", geometry.blocks); w.kv("ro", geometry.readOnly ? 1 : 0)
        }
        w.kv("cmd", hex: UInt64(lastCommand))
        if sense != 0 { w.kv("sense", hex: UInt64(sense)) }
        if lastError != 0 { w.text(" err="); w.signed(Int64(lastError)) }
        if resets > 0 { w.kv("resets", resets) }
        w.byte(10)
    }
}
