public struct StorageGeometry: Equatable {
    public let blockBytes: Int
    public let blocks: UInt64
    public let maxBlocks: Int
    public let readOnly: Bool
    public let removable: Bool

    public init?(blockBytes: Int, blocks: UInt64, maxBlocks: Int = 256, readOnly: Bool = false, removable: Bool = false) {
        guard blockBytes >= 512, blockBytes <= 65536, blockBytes & (blockBytes - 1) == 0, blocks > 0, maxBlocks > 0,
              blocks <= UInt64.max / UInt64(blockBytes) else { return nil }
        self.blockBytes = blockBytes; self.blocks = blocks; self.maxBlocks = maxBlocks
        self.readOnly = readOnly; self.removable = removable
    }

    public var bytes: UInt64 { blocks * UInt64(blockBytes) }

    public func check(_ lba: UInt64, bytes n: Int) -> DriverStatus {
        guard n > 0, n % blockBytes == 0 else { return .invalidArgument }
        let c = UInt64(n / blockBytes)
        return lba < blocks && c <= blocks - lba ? .success : .invalidArgument
    }
}

public struct StorageHealth: Equatable {
    public var milliC: Int32
    public var wearPercent: UInt8
    public var sparePercent: UInt8
    public var mediaErrors: UInt64
    public var critical: Bool
    public init(milliC: Int32, wearPercent: UInt8, sparePercent: UInt8, mediaErrors: UInt64, critical: Bool) {
        self.milliC = milliC; self.wearPercent = wearPercent; self.sparePercent = sparePercent
        self.mediaErrors = mediaErrors; self.critical = critical
    }
}

public protocol StorageDriver {
    var geometry: StorageGeometry { get }
    mutating func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus
    mutating func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus
    mutating func flush() -> DriverStatus
    mutating func discard(_ lba: UInt64, blocks: UInt64) -> DriverStatus
    mutating func health() -> StorageHealth?
}

public extension StorageDriver {
    mutating func discard(_ lba: UInt64, blocks: UInt64) -> DriverStatus { .unsupported }
    mutating func health() -> StorageHealth? { nil }
}

/// A window onto a device. Transfers are bounds-checked and split, and
/// writes are refused unless the window was opened writable.
public struct StorageWindow<D: StorageDriver>: StorageDriver {
    public private(set) var device: D
    public let geometry: StorageGeometry
    public let start: UInt64

    public init?(_ d: D, start: UInt64 = 0, blocks: UInt64? = nil, writable: Bool = false) {
        let g = d.geometry
        guard start < g.blocks else { return nil }
        let n = blocks ?? g.blocks - start
        guard n <= g.blocks - start, let w = StorageGeometry(blockBytes: g.blockBytes, blocks: n, maxBlocks: g.maxBlocks,
                                                             readOnly: g.readOnly || !writable, removable: g.removable) else { return nil }
        device = d; geometry = w; self.start = start
    }

    var chunk: Int { min(geometry.maxBlocks, Int.max / geometry.blockBytes) * geometry.blockBytes }

    public mutating func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var s = geometry.check(lba, bytes: out.count)
        var o = 0
        while s == .success && o < out.count {
            let n = min(chunk, out.count - o)
            s = device.read(start + lba + UInt64(o / geometry.blockBytes), into: Bytes.part(out, o, n))
            o += n
        }
        return s
    }

    public mutating func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        var s = geometry.check(lba, bytes: data.count)
        var o = 0
        while s == .success && o < data.count {
            let n = min(chunk, data.count - o)
            s = device.write(start + lba + UInt64(o / geometry.blockBytes), from: Bytes.part(data, o, n))
            o += n
        }
        return s
    }

    public mutating func flush() -> DriverStatus { geometry.readOnly ? .success : device.flush() }

    public mutating func discard(_ lba: UInt64, blocks: UInt64) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        guard blocks > 0, lba < geometry.blocks, blocks <= geometry.blocks - lba else { return .invalidArgument }
        return device.discard(start + lba, blocks: blocks)
    }

    public mutating func health() -> StorageHealth? { device.health() }
}

public struct StoragePartition {
    public var start: UInt64
    public var blocks: UInt64
    /// First eight bytes of the GPT type GUID, or the MBR type.
    public var type: UInt64
    public var name = HardwareName()
    public var isEFI: Bool { type == 0x11d2_f81f_c12a_7328 }
}

public enum PartitionTable {
    static func crc(_ b: UnsafeRawBufferPointer, _ seed: UInt32, skip: Range<Int> = 0..<0) -> UInt32 {
        var c = seed, i = 0
        while i < b.count {
            c ^= skip.contains(i) ? 0 : UInt32(b[i])
            var k = 0
            while k < 8 { c = c & 1 != 0 ? (c >> 1) ^ 0xedb8_8320 : c >> 1; k += 1 }
            i += 1
        }
        return c
    }

    /// Reads a GPT, falling back to the backup copy and then to an MBR.
    public static func read<D: StorageDriver>(_ d: inout D, scratch: UnsafeMutableRawBufferPointer,
                                              into out: inout FixedList<StoragePartition>) -> DriverStatus {
        let g = d.geometry, bs = g.blockBytes
        guard scratch.count >= bs * 2 else { return .invalidArgument }
        let head = Bytes.part(scratch, 0, bs), body = Bytes.part(scratch, bs, bs)
        out.removeAll()
        var s = d.read(0, into: head)
        guard s == .success else { return s }
        let m = Bytes.frozen(head)
        var protective = false
        if Bytes.r16(m, 510) == 0xaa55 {
            var i = 0
            while i < 4 {
                let o = 446 + i * 16, t = m[o + 4]
                let a = UInt64(Bytes.r32(m, o + 8)), n = UInt64(Bytes.r32(m, o + 12))
                if t == 0xee { protective = true }
                else if t != 0 && n > 0 && a > 0 && a + n <= g.blocks { out.append(StoragePartition(start: a, blocks: n, type: UInt64(t))) }
                i += 1
            }
        }
        guard protective else { return .success }
        out.removeAll()
        s = gpt(&d, 1, head, body, &out)
        if s != .success { out.removeAll(); s = gpt(&d, g.blocks - 1, head, body, &out) }
        if s != .success { out.removeAll() }
        return s
    }

    static func gpt<D: StorageDriver>(_ d: inout D, _ at: UInt64, _ head: UnsafeMutableRawBufferPointer,
                                      _ body: UnsafeMutableRawBufferPointer, _ out: inout FixedList<StoragePartition>) -> DriverStatus {
        let g = d.geometry
        let s = d.read(at, into: head)
        guard s == .success else { return s }
        let h = Bytes.frozen(head)
        let len = Int(Bytes.r32(h, 12))
        guard Bytes.r64(h, 0) == 0x5452_4150_2049_4645, len >= 92, len <= h.count, Bytes.r64(h, 24) == at,
              ~crc(Bytes.part(h, 0, len), 0xffff_ffff, skip: 16..<20) == Bytes.r32(h, 16) else { return .fault }
        let first = Bytes.r64(h, 40), last = Bytes.r64(h, 48), table = Bytes.r64(h, 72)
        let count = Int(Bytes.r32(h, 80)), size = Int(Bytes.r32(h, 84))
        guard first <= last, last < g.blocks, size >= 128, size <= g.blockBytes, g.blockBytes % size == 0,
              count <= 1024, table > 0, table < g.blocks else { return .fault }
        var c: UInt32 = 0xffff_ffff, i = 0
        while i < count {
            let r = d.read(table + UInt64(i * size / g.blockBytes), into: body)
            guard r == .success else { return r }
            let b = Bytes.frozen(body)
            var o = 0
            while o < b.count && i < count {
                let e = Bytes.part(b, o, size)
                c = crc(e, c)
                let t = Bytes.r64(e, 0), a = Bytes.r64(e, 32), z = Bytes.r64(e, 40)
                if t != 0 || Bytes.r64(e, 8) != 0 {
                    guard a >= first, z >= a, z <= last else { return .fault }
                    var p = StoragePartition(start: a, blocks: z - a + 1, type: t)
                    var k = 56
                    while k < 128 && Bytes.r16(e, k) != 0 {
                        let ch = Bytes.r16(e, k)
                        p.name.append(ch > 0x20 && ch < 0x7f ? UInt8(ch) : 0x5f); k += 2
                    }
                    if !out.append(p) { return .exhausted }
                }
                o += size; i += 1
            }
        }
        return ~c == Bytes.r32(h, 88) ? .success : .fault
    }
}

// MARK: - NVMe

public struct NVMeCommand {
    public var opcode: UInt8
    public var namespace: UInt32
    public var prp1: UInt64 = 0, prp2: UInt64 = 0
    public var cdw10: UInt32 = 0, cdw11: UInt32 = 0, cdw12: UInt32 = 0

    public init(_ op: UInt8, _ ns: UInt32 = 0) { opcode = op; namespace = ns }

    public static func identify(_ cns: UInt32, ns: UInt32 = 0, _ page: UInt64) -> NVMeCommand {
        var c = NVMeCommand(6, ns); c.prp1 = page; c.cdw10 = cns; return c
    }

    public static func io(write: Bool, ns: UInt32, lba: UInt64, blocks: Int) -> NVMeCommand? {
        guard blocks > 0, blocks <= 65536 else { return nil }
        var c = NVMeCommand(write ? 1 : 2, ns)
        c.cdw10 = UInt32(truncatingIfNeeded: lba); c.cdw11 = UInt32(lba >> 32); c.cdw12 = UInt32(blocks - 1)
        return c
    }

    /// An impossible `entries` encodes a one-entry queue, which the
    /// controller refuses.
    public static func createQueue(_ id: UInt16, entries: Int, completion: Bool, _ page: UInt64) -> NVMeCommand {
        var c = NVMeCommand(completion ? 5 : 1)
        let n = entries >= 1 && entries <= 65536 ? entries : 1
        c.prp1 = page; c.cdw10 = UInt32(n - 1) << 16 | UInt32(id)
        c.cdw11 = completion ? 1 : UInt32(id) << 16 | 1
        return c
    }

    /// Points the command at contiguous memory. `list` is one 4 KiB page
    /// used when more than two pages are involved.
    public mutating func attach(_ b: DMABuffer, bytes: Int, list: DMABuffer) -> Bool {
        guard bytes > 0, bytes <= b.cpu.count, b.device & 3 == 0, UInt64(bytes) <= UInt64.max - b.device else { return false }
        prp1 = b.device; prp2 = 0
        let first = 4096 - Int(b.device & 0xfff)
        guard bytes > first else { return true }
        let next = b.device + UInt64(first)
        let pages = (bytes - first - 1) / 4096 + 1
        if pages == 1 { prp2 = next; return true }
        guard pages <= 512, list.cpu.count >= 4096, list.device & 0xfff == 0 else { return false }
        var i = 0
        while i < pages { Bytes.w64(next + UInt64(i * 4096), list.cpu, i * 8); i += 1 }
        prp2 = list.device
        return true
    }

    public func encode(id: UInt16, into o: UnsafeMutableRawBufferPointer) {
        Bytes.wipe(Bytes.part(o, 0, 64))
        Bytes.w32(UInt32(opcode) | UInt32(id) << 16, o, 0); Bytes.w32(namespace, o, 4)
        Bytes.w64(prp1, o, 24); Bytes.w64(prp2, o, 32)
        Bytes.w32(cdw10, o, 40); Bytes.w32(cdw11, o, 44); Bytes.w32(cdw12, o, 48)
    }
}

public struct NVMeQueue {
    public let id: UInt16
    public let entries: Int
    let sq: DMABuffer, cq: DMABuffer
    let bell: UInt64, step: UInt64
    var tail = 0, head = 0, phase: UInt16 = 1, serial: UInt16 = 0

    public init?(id: UInt16, entries: Int, sq: DMABuffer, cq: DMABuffer, stride: UInt64) {
        guard entries >= 2, entries <= 4096, sq.cpu.count >= entries * 64, cq.cpu.count >= entries * 16,
              (sq.device | cq.device) & 0xfff == 0, stride <= 4 << 15 else { return nil }
        self.id = id; self.entries = entries; self.sq = sq; self.cq = cq
        step = stride; bell = 0x1000 + UInt64(id) * 2 * stride
        Bytes.wipe(cq.cpu)
    }

    mutating func enqueue(_ c: NVMeCommand) -> UInt16 {
        serial &+= 1
        c.encode(id: serial, into: Bytes.part(sq.cpu, tail * 64, 64))
        tail = (tail + 1) % entries
        return serial
    }

    public mutating func submit<R: RegisterAccess>(_ c: NVMeCommand, _ r: inout R) -> UInt16 {
        let id = enqueue(c)
        r.barrier(); r.write32(UInt32(tail), bell)
        return id
    }

    public mutating func complete<R: RegisterAccess>(_ r: inout R) -> (id: UInt16, status: UInt16, result: UInt32)? {
        let o = head * 16
        let w = Bytes.shared32(cq.cpu, o + 12)
        guard UInt16(w >> 16) & 1 == phase else { return nil }
        let res = Bytes.shared32(cq.cpu, o)
        head = (head + 1) % entries
        if head == 0 { phase ^= 1 }
        r.write32(UInt32(head), bell + step)
        return (UInt16(truncatingIfNeeded: w), UInt16(w >> 17), res)
    }
}

public struct PCIeNVMeOptions {
    /// Namespace to open, or 0 for the first active one.
    public var namespace: UInt32 = 0
    public var writable = false
    /// Negotiate the queue count before creating queues.
    public var requestQueues = true
    /// Raise this MSI or MSI-X vector on completion.
    public var interruptVector: UInt16?
    public var timeout: UInt64 = 10_000_000
    public var bounceBytes = 128 * 1024
    public init(writable: Bool = false) { self.writable = writable }
}

/// How far NVMe bring-up got and why it stopped.
public struct PCIeNVMeReport {
    public enum Step: UInt8 {
        case attach, arguments, capabilities, disable, enable, identify, namespace, format, queues, ready
    }
    public var step = Step.attach
    public var status = DriverStatus.success
    /// Controller status, completion status, or the offending field.
    public var raw: UInt32 = 0
    /// True when the controller may still be writing to its memory.
    public var memoryBusy = false
    public init() {}

    mutating func fail(_ s: DriverStatus, _ r: UInt32 = 0) -> DriverStatus { status = s; raw = r; return s }
}

protocol PCIeCacheSync {
    mutating func toDevice(_ b: DMABuffer)
    mutating func toCPU(_ b: DMABuffer)
}

struct PCIeCoherent: PCIeCacheSync {
    func toDevice(_ b: DMABuffer) {}
    func toCPU(_ b: DMABuffer) {}
}

struct PCIeDMASync<D: DeviceDMA>: PCIeCacheSync {
    var dma: D
    mutating func toDevice(_ b: DMABuffer) { dma.syncForDevice(b) }
    mutating func toCPU(_ b: DMABuffer) { dma.syncForCPU(b) }
}

/// Synchronous NVMe access through one admin and one I/O queue. Memory
/// must be coherent. Writes stay disabled unless `writable` is set.
public struct NVMeDisk<R: RegisterAccess, C: DriverClock>: StorageDriver {
    var regs: R
    var clock: C
    var admin: NVMeQueue, io: NVMeQueue
    let bounce: DMABuffer, list: DMABuffer
    var ns: UInt32
    var timeout: UInt64 = 5_000_000
    var readyWait: UInt64 = 500_000
    var result: UInt32 = 0
    public private(set) var geometry: StorageGeometry
    public private(set) var model = HardwareName()
    public private(set) var dead = false
    /// Completion status of the last failed command, or controller status
    /// after a timeout.
    public private(set) var lastError: UInt32 = 0
    public private(set) var version: UInt32 = 0
    /// Host memory the controller would like, in 4 KiB pages.
    public private(set) var hostMemoryPages: UInt32 = 0
    public var namespace: UInt32 { ns }
    /// When set, only these blocks accept writes.
    public private(set) var fence = StorageFence()
    var writeProtected = true

    /// `memory` needs 20 KiB: one page for each of the four queues and one
    /// for the page list.
    public init?(regs: R, clock: C, memory: DMABuffer, bounce: DMABuffer, namespace: UInt32 = 1, writable: Bool = false) {
        var o = PCIeNVMeOptions(writable: writable)
        o.namespace = namespace; o.requestQueues = false; o.timeout = 5_000_000
        var report = PCIeNVMeReport(), sync = PCIeCoherent()
        guard namespace != 0,
              let d = Self.open(regs, clock, memory, bounce, o, &report, &sync) else { return nil }
        self = d
    }

    init(_ r: R, _ c: C, _ a: NVMeQueue, _ i: NVMeQueue, _ b: DMABuffer, _ l: DMABuffer, _ g: StorageGeometry) {
        regs = r; clock = c; admin = a; io = i; bounce = b; list = l; ns = 0; geometry = g
    }

    /// Clears CC.EN and waits for the controller to stop.
    static func halt(_ r: inout R, _ k: inout C, _ wait: UInt64) -> Bool {
        r.modify32(0x14, clear: 0xc001)
        return k.wait(microseconds: wait) { r.read32(0x1c) & 1 == 0 }
    }

    static func open<S: PCIeCacheSync>(_ regs: R, _ clock: C, _ memory: DMABuffer, _ bounce: DMABuffer,
                                       _ o: PCIeNVMeOptions, _ rep: inout PCIeNVMeReport, _ sync: inout S) -> NVMeDisk? {
        var r = regs, k = clock
        rep = PCIeNVMeReport(); rep.step = .arguments
        guard r.apertureByteCount >= 0x2000, memory.cpu.count >= 20480, bounce.cpu.count >= 4096,
              memory.length <= UInt64.max - memory.device, memory.length <= UInt64.max - memory.physical,
              bounce.length <= UInt64.max - bounce.device, bounce.length <= UInt64.max - bounce.physical,
              bounce.device & 0xfff == 0,
              let a = memory.slice(0, 4096), let b = memory.slice(4096, 4096), let c = memory.slice(8192, 1024),
              let d = memory.slice(16384, 1024), let l = memory.slice(12288, 4096),
              let g0 = StorageGeometry(blockBytes: 512, blocks: 1) else { _ = rep.fail(.invalidArgument); return nil }
        rep.step = .capabilities
        let cap = r.read64(0)
        let nvm = cap & (1 << 37) != 0
        guard cap != UInt64.max, nvm || cap & (1 << 43) != 0, (cap >> 48) & 0xf == 0 else {
            _ = rep.fail(.unsupported, UInt32(cap >> 32)); return nil
        }
        let stride = UInt64(4) << ((cap >> 32) & 0xf)
        var wait = ((cap >> 24) & 0xff) * 500_000 + 500_000
        let vs = r.read32(8)
        if vs >= 0x20000 && cap & (1 << 59) != 0 {
            let t = UInt64(r.read32(0x68) & 0xffff)
            if t > 0 { wait = min(t, 240) * 500_000 + 500_000 }
        }
        let depth = min(64, Int(cap & 0xffff) + 1)
        guard 0x1000 + 3 * stride + 4 <= r.apertureByteCount,
              let aq = NVMeQueue(id: 0, entries: depth, sq: a, cq: d, stride: stride),
              let iq = NVMeQueue(id: 1, entries: depth, sq: b, cq: c, stride: stride) else {
            _ = rep.fail(.unsupported, UInt32(truncatingIfNeeded: cap)); return nil
        }
        rep.step = .disable
        // EN must not drop while the controller is still coming up.
        if r.read32(0x14) & 1 != 0 { _ = k.wait(microseconds: wait) { r.read32(0x1c) & 3 != 0 } }
        guard halt(&r, &k, wait) else { _ = rep.fail(.timedOut, r.read32(0x1c)); return nil }
        sync.toDevice(memory)
        rep.step = .enable
        r.write32(UInt32(depth - 1) << 16 | UInt32(depth - 1), 0x24)
        r.write64(a.device, 0x28); r.write64(d.device, 0x30)
        r.barrier()
        r.write32(nvm ? 0x0046_0001 : 0x0046_0061, 0x14)
        var st: UInt32 = 0
        let up = k.wait(microseconds: wait) { st = r.read32(0x1c); return st & 3 != 0 }
        guard up, st & 2 == 0 else {
            _ = rep.fail(up ? .fault : .timedOut, st)
            rep.memoryBusy = !halt(&r, &k, wait)
            return nil
        }
        var disk = NVMeDisk(r, k, aq, iq, bounce, l, g0)
        disk.timeout = o.timeout; disk.readyWait = wait; disk.version = vs
        if disk.bringUp(o, depth, &rep, &sync) == .success { rep.step = .ready; return disk }
        rep.memoryBusy = !halt(&disk.regs, &disk.clock, wait)
        return nil
    }

    mutating func step<S: PCIeCacheSync>(_ c: NVMeCommand, _ rep: inout PCIeNVMeReport, _ sync: inout S) -> DriverStatus {
        let s = run(c, admin: true, &sync)
        return s == .success ? s : rep.fail(s, lastError)
    }

    mutating func bringUp<S: PCIeCacheSync>(_ o: PCIeNVMeOptions, _ depth: Int, _ rep: inout PCIeNVMeReport,
                                            _ sync: inout S) -> DriverStatus {
        let page = Bytes.frozen(bounce.cpu, 4096)
        rep.step = .identify
        var s = step(.identify(1, bounce.device), &rep, &sync)
        guard s == .success else { return s }
        var i = 24, end = 64
        while end > 24 && page[end - 1] == 0x20 { end -= 1 }
        while i < end { model.append(page[i] > 0x20 && page[i] < 0x7f ? page[i] : 0x5f); i += 1 }
        let limit = page[77] == 0 || page[77] > 8 ? bounce.cpu.count : min(bounce.cpu.count, 4096 << Int(page[77]))
        hostMemoryPages = Bytes.r32(page, 272)

        rep.step = .namespace
        ns = o.namespace
        if ns == 0 {
            ns = 1
            if version >= 0x10100 {
                s = run(.identify(2, bounce.device), admin: true, &sync)
                if dead { return rep.fail(s, lastError) }
                if s == .success {
                    ns = Bytes.r32(page, 0)
                    guard ns != 0 else { return rep.fail(.notReady) }
                }
            }
        }
        s = step(.identify(0, ns: ns, bounce.device), &rep, &sync)
        guard s == .success else { return s }
        rep.step = .format
        var index = Int(page[26] & 0xf)
        if page[25] >= 16 { index |= Int((page[26] >> 5) & 3) << 4 }
        let fmt = Bytes.r32(page, 128 + index * 4)
        let shift = Int((fmt >> 16) & 0xff)
        guard fmt & 0xffff == 0, page[29] & 7 == 0, shift >= 9, shift <= 16,
              let g = StorageGeometry(blockBytes: 1 << shift, blocks: Bytes.r64(page, 0),
                                      maxBlocks: min(min(limit, 1 << 20) >> shift, 65536),
                                      readOnly: !o.writable || page[99] & 1 != 0) else { return rep.fail(.unsupported, fmt) }
        geometry = g
        writeProtected = page[99] & 1 != 0

        rep.step = .queues
        if o.requestQueues {
            var f = NVMeCommand(9); f.cdw10 = 7
            s = run(f, admin: true, &sync)
            if dead { return rep.fail(s, lastError) }
        }
        var cq = NVMeCommand.createQueue(1, entries: depth, completion: true, io.cq.device)
        if let v = o.interruptVector { cq.cdw11 |= 2 | UInt32(v) << 16 }
        s = step(cq, &rep, &sync)
        guard s == .success else { return s }
        return step(.createQueue(1, entries: depth, completion: false, io.sq.device), &rep, &sync)
    }

    mutating func run(_ c: NVMeCommand, admin useAdmin: Bool = false) -> DriverStatus {
        var sync = PCIeCoherent()
        return run(c, admin: useAdmin, &sync)
    }

    mutating func run<S: PCIeCacheSync>(_ c: NVMeCommand, admin useAdmin: Bool = false, _ sync: inout S,
                                        bytes: Int = 4096) -> DriverStatus {
        guard !dead else { return .fault }
        var q = useAdmin ? admin : io, r = regs, y = sync
        let data = c.prp1 != 0 ? bounce.slice(0, min(bytes, bounce.cpu.count)) : nil
        if let data { y.toDevice(data) }
        if c.prp2 == list.device { y.toDevice(list) }
        let slot = q.tail
        let id = q.enqueue(c)
        if let e = q.sq.slice(slot * 64, 64) { y.toDevice(e) }
        r.barrier(); r.write32(UInt32(q.tail), q.bell)
        var got: (id: UInt16, status: UInt16, result: UInt32)?
        var spins = 0, fatal = false
        _ = clock.wait(microseconds: timeout) {
            if let e = q.cq.slice(q.head * 16, 16) { y.toCPU(e) }
            got = q.complete(&r)
            if got != nil { return true }
            spins += 1
            if spins & 0xff == 0 { let st = r.read32(0x1c); fatal = st & 2 != 0 }
            return fatal
        }
        if got != nil, let data { y.toCPU(data) }
        sync = y
        regs = r
        if useAdmin { admin = q } else { io = q }
        // A late completion could still write the bounce buffer.
        guard let got, got.id == id else {
            lastError = regs.read32(0x1c); dead = true
            return fatal ? .fault : .timedOut
        }
        result = got.result
        if got.status != 0 { lastError = UInt32(got.status); return .fault }
        return .success
    }

    mutating func transfer<S: PCIeCacheSync>(_ write: Bool, _ lba: UInt64, _ n: Int, _ sync: inout S) -> DriverStatus {
        let s = geometry.check(lba, bytes: n)
        guard s == .success else { return s }
        if write && !permits(lba, n) { return .denied }
        guard var c = NVMeCommand.io(write: write, ns: ns, lba: lba, blocks: n / geometry.blockBytes),
              n / geometry.blockBytes <= geometry.maxBlocks, c.attach(bounce, bytes: n, list: list) else { return .invalidArgument }
        return run(c, &sync, bytes: n)
    }

    mutating func read<S: PCIeCacheSync>(_ lba: UInt64, _ out: UnsafeMutableRawBufferPointer, _ sync: inout S) -> DriverStatus {
        let s = transfer(false, lba, out.count, &sync)
        if s == .success { _ = Bytes.move(Bytes.frozen(bounce.cpu, out.count), into: out) }
        return s
    }

    func permits(_ lba: UInt64, _ n: Int) -> Bool {
        !geometry.readOnly && (fence.isEmpty || fence.allows(lba, UInt64(max(n, 0) / geometry.blockBytes)))
    }

    /// Enables writes inside `layout`'s data and control partitions on a
    /// disk opened read-only. This works once.
    public mutating func allowWrites(_ layout: InstallLayout) -> DriverStatus {
        let f = layout.fence, g = geometry
        guard !dead else { return .fault }
        guard g.readOnly, fence.isEmpty, !writeProtected else { return .denied }
        guard !f.first.isEmpty, !f.second.isEmpty, f.first.start < g.blocks, f.first.blocks <= g.blocks - f.first.start,
              f.second.start < g.blocks, f.second.blocks <= g.blocks - f.second.start,
              let w = StorageGeometry(blockBytes: g.blockBytes, blocks: g.blocks, maxBlocks: g.maxBlocks) else {
            return .invalidArgument
        }
        fence = f; geometry = w
        return .success
    }

    mutating func write<S: PCIeCacheSync>(_ lba: UInt64, _ data: UnsafeRawBufferPointer, _ sync: inout S) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        guard !dead, data.count <= bounce.cpu.count else { return dead ? .fault : .invalidArgument }
        _ = Bytes.move(data, into: bounce.cpu)
        return transfer(true, lba, data.count, &sync)
    }

    mutating func flush<S: PCIeCacheSync>(_ sync: inout S) -> DriverStatus {
        geometry.readOnly ? .success : run(NVMeCommand(0, ns), &sync)
    }

    mutating func health<S: PCIeCacheSync>(_ sync: inout S) -> StorageHealth? {
        var c = NVMeCommand(2, 0xffff_ffff)
        c.prp1 = bounce.device; c.cdw10 = 127 << 16 | 2
        guard run(c, admin: true, &sync, bytes: 512) == .success else { return nil }
        let p = Bytes.frozen(bounce.cpu, 512)
        return StorageHealth(milliC: Int32(Bytes.r16(p, 1)) * 1000 - 273_150, wearPercent: p[5], sparePercent: p[3],
                             mediaErrors: Bytes.r64(p, 160), critical: p[0] != 0)
    }

    public mutating func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var s = PCIeCoherent(); return read(lba, out, &s)
    }

    public mutating func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        var s = PCIeCoherent(); return write(lba, data, &s)
    }

    public mutating func flush() -> DriverStatus { var s = PCIeCoherent(); return flush(&s) }

    public mutating func health() -> StorageHealth? { var s = PCIeCoherent(); return health(&s) }

    public mutating func shutdown() {
        guard !dead else { return }
        regs.modify32(0x14, clear: 0xc000, set: 0x4000)
        var r = regs
        _ = clock.wait(microseconds: 5_000_000) { r.read32(0x1c) & 0xc == 8 }
        regs = r; dead = true
    }
}

/// An NVMe disk that owns memory from a `DeviceDMA` and splits transfers
/// of any length. Read-only unless `options.writable` is set.
public struct PCIeNVMe<R: RegisterAccess, C: DriverClock, D: DeviceDMA>: StorageDriver {
    public static var queueBytes: Int { 20480 }

    var disk: NVMeDisk<R, C>
    var sync: PCIeDMASync<D>
    let memory: DMABuffer
    var closed = false

    public var geometry: StorageGeometry { disk.geometry }
    public var model: HardwareName { disk.model }
    public var namespace: UInt32 { disk.ns }
    public var version: UInt32 { disk.version }
    public var lastError: UInt32 { disk.lastError }
    public var isAlive: Bool { !disk.dead }
    public var dma: D { sync.dma }

    public static func open(regs: R, clock: C, dma: inout D, options: PCIeNVMeOptions = PCIeNVMeOptions(),
                            report: inout PCIeNVMeReport) -> PCIeNVMe? {
        report = PCIeNVMeReport(); report.step = .arguments
        guard options.bounceBytes >= 4096, options.timeout > 0 else { _ = report.fail(.invalidArgument); return nil }
        let n = min(options.bounceBytes, 1 << 20) & ~4095
        guard let m = dma.allocate(bytes: queueBytes, alignment: 4096) else { _ = report.fail(.exhausted); return nil }
        guard let b = dma.allocate(bytes: n, alignment: 4096) else { dma.free(m); _ = report.fail(.exhausted); return nil }
        var s = PCIeDMASync(dma: dma)
        guard let d = NVMeDisk<R, C>.open(regs, clock, m, b, options, &report, &s) else {
            if !report.memoryBusy { s.dma.free(b); s.dma.free(m) }
            dma = s.dma
            return nil
        }
        dma = s.dma
        return PCIeNVMe(disk: d, sync: s, memory: m)
    }

    /// Enables the NVMe function at `index` and opens it. `map` gives
    /// access to its register BAR.
    public static func attach<B: PCIBusConfig>(_ host: inout PCIHost<B>, _ index: Int, clock: C, dma: inout D,
                                               options: PCIeNVMeOptions = PCIeNVMeOptions(),
                                               report: inout PCIeNVMeReport, map: (MMIORange) -> R?) -> PCIeNVMe? {
        report = PCIeNVMeReport()
        guard let dev = host.device(index), dev.classCode == 0x010802 else { _ = report.fail(.invalidArgument); return nil }
        var k = clock
        var s = host.powerUp(index, clock: &k)
        guard s == .success else { _ = report.fail(s); return nil }
        var bar = dev.bar(0)
        if bar.assigned && bar.size == 0 && bar.bound < 0x2000 {
            _ = host.measureDevice(index)
            bar = host.device(index)?.bar(0) ?? bar
        }
        guard bar.assigned, bar.kind == .memory, bar.bound >= 0x2000 else {
            _ = report.fail(.notReady, UInt32(truncatingIfNeeded: bar.bound)); return nil
        }
        s = host.enable(index)
        guard s == .success else { _ = report.fail(s); return nil }
        guard let regs = map(MMIORange(base: bar.cpu, length: min(bar.bound, 1 << 20))) else { _ = report.fail(.exhausted); return nil }
        let d = open(regs: regs, clock: k, dma: &dma, options: options, report: &report)
        if d == nil { host.config.setBusMaster(dev.location, false) }
        return d
    }

    var chunk: Int { geometry.maxBlocks * geometry.blockBytes }

    public mutating func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var s = geometry.check(lba, bytes: out.count), o = 0
        while s == .success && o < out.count {
            let n = min(chunk, out.count - o)
            s = disk.read(lba + UInt64(o / geometry.blockBytes), Bytes.part(out, o, n), &sync)
            o += n
        }
        return s
    }

    public mutating func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        var s = geometry.check(lba, bytes: data.count), o = 0
        if s == .success && !disk.permits(lba, data.count) { return .denied }
        while s == .success && o < data.count {
            let n = min(chunk, data.count - o)
            s = disk.write(lba + UInt64(o / geometry.blockBytes), Bytes.part(data, o, n), &sync)
            o += n
        }
        return s
    }

    public var fence: StorageFence { disk.fence }
    public mutating func allowWrites(_ layout: InstallLayout) -> DriverStatus { disk.allowWrites(layout) }

    public mutating func flush() -> DriverStatus { disk.flush(&sync) }
    public mutating func health() -> StorageHealth? { disk.health(&sync) }

    /// Stops the controller and returns its memory. Memory stays allocated
    /// if the controller does not stop.
    @discardableResult
    public mutating func close() -> DriverStatus {
        guard !closed else { return .success }
        disk.shutdown()
        guard NVMeDisk<R, C>.halt(&disk.regs, &disk.clock, disk.readyWait) else { return .timedOut }
        sync.dma.free(disk.bounce); sync.dma.free(memory)
        closed = true
        return .success
    }
}
