// Shared descriptor rings of the WCN7850 and the copy engines built on them.

/// One ring shared with the chip. Positions are entry indices here and
/// 32-bit word offsets on the wire.
struct QCAWirelessRing {
    var memory = DMABuffer(cpu: Bytes.emptyMutable, physical: 0)
    var count = 0
    var entry = 0
    /// Next entry the host produces or consumes.
    var host = 0
    /// Last position the device reported.
    var device = 0
    var id: UInt32 = 0
    var base: UInt64 = 0
    /// Register holding the head pointer, or zero for a firmware-run ring.
    var pointer: UInt64 = 0
    var bell: UInt64 = 0
    var source = true
    var live = false

    var words: UInt32 { UInt32(host * entry / 4) }
    var hasRoom: Bool { live && (host + 1) % count != device }
    var hasData: Bool { live && host != device }

    func slot(_ i: Int) -> DMABuffer { memory.slice(i * entry, entry) ?? memory }
    var current: DMABuffer { slot(host) }

    mutating func advance() { host = (host + 1) % count }

    /// False when the device reports a position outside the ring.
    mutating func observe(_ raw: UInt32) -> Bool {
        let w = Int(raw), e = entry / 4
        guard e > 0, w % e == 0, w / e < count else { return false }
        device = w / e
        return true
    }
}

enum QCAWirelessRings {
    // Copy engines: 0 setup, 1 data control in, 2 control in, 3 control
    // out, 4 data control out.
    static var setup: Int { 0 }
    static var dataIn: Int { 1 }
    static var dataInStatus: Int { 2 }
    static var controlIn: Int { 3 }
    static var controlInStatus: Int { 4 }
    static var controlOut: Int { 5 }
    static var dataOut: Int { 6 }
    static var idle: Int { 7 }
    static var release: Int { 8 }
    static var transmit: Int { 9 }
    static var transmitted: Int { 10 }
    static var reinject: Int { 11 }
    static var receiveErrors: Int { 12 }
    static var exceptions: Int { 13 }
    static var reorderCommand: Int { 14 }
    static var reorderStatus: Int { 15 }
    static var receive: Int { 16 }
    static var receiveRings: Int { 4 }
    static var hardware: Int { 20 }
    static var refill: Int { 20 }
    static var mac0: Int { 21 }
    static var dmaErrors: Int { 23 }
    static var monitor0: Int { 24 }
    static var total: Int { 26 }

    static var receiveBuffers: Int { 512 }
    static var transmitBuffers: Int { 64 }
    static var linkDescriptors: Int { 8192 }
    static var managementBuffers: Int { 8 }
    static var monitorBuffers: Int { 8 }
    static var bufferBytes: Int { 2048 }
    static var queueStride: Int { 2048 }
    static var engineSlots: Int { 32 }

    /// id, register base, head pointer register, entry bytes, entries, source.
    static let table: [156 of UInt32] = [
        64, 0x1b8_0000, 0x1b8_0400, 16, 16, 1,
        82, 0x1b8_3000, 0x1b8_3400, 8, 32, 1,
        101, 0x1b8_3058, 0x1b8_3408, 16, 32, 0,
        83, 0x1b8_5000, 0x1b8_5400, 8, 32, 1,
        102, 0x1b8_5058, 0x1b8_5408, 16, 32, 0,
        67, 0x1b8_6000, 0x1b8_6400, 16, 32, 1,
        68, 0x1b8_8000, 0x1b8_8400, 16, 32, 1,
        120, 0xa3_4d3c, 0xa3_70b8, 8, 8192, 1,
        121, 0xa3_437c, 0xa3_7010, 32, 64, 1,
        24, 0xa4_4900, 0xa4_6000, 32, 128, 1,
        128, 0xa3_4e08, 0xa3_70c8, 32, 128, 0,
        16, 0xa3_8304, 0xa3_b028, 32, 32, 1,
        131, 0xa3_4f70, 0xa3_70e0, 32, 256, 0,
        0, 0xa3_88a4, 0xa3_b088, 32, 128, 0,
        20, 0xa3_828c, 0xa3_b020, 48, 128, 1,
        21, 0xa3_8a84, 0xa3_b0a8, 112, 128, 0,
        1, 0xa3_84e4, 0xa3_b048, 32, 256, 0,
        2, 0xa3_855c, 0xa3_b050, 32, 256, 0,
        3, 0xa3_85d4, 0xa3_b058, 32, 256, 0,
        4, 0xa3_864c, 0xa3_b060, 32, 256, 0,
        160, 0, 0, 8, 1024, 1,
        161, 0, 0, 8, 1024, 1,
        162, 0, 0, 8, 1024, 1,
        186, 0, 0, 32, 256, 0,
        187, 0, 0, 8, 64, 1,
        188, 0, 0, 8, 64, 1,
    ]

    static func spec(_ i: Int) -> QCAWirelessRing {
        var r = QCAWirelessRing()
        let o = i * 6
        r.id = table[o]; r.base = UInt64(table[o + 1]); r.pointer = UInt64(table[o + 2])
        r.entry = Int(table[o + 3]); r.count = Int(table[o + 4]); r.source = table[o + 5] != 0
        if r.pointer != 0 { r.bell = 0x8fc + UInt64(i * 4) }
        return r
    }

    static func bytes(_ i: Int) -> Int { Bytes.alignUp(Int(table[i * 6 + 3] * table[i * 6 + 4]), 128) }

    /// Doorbell registers firmware mirrors into the always-on window.
    static func shadow(_ i: Int) -> UInt32 { table[i * 6 + 2] + (table[i * 6 + 5] != 0 ? 0 : 4) }

    static var ringBytes: Int {
        var n = 0, i = 0
        while i < total { n += bytes(i); i += 1 }
        return n
    }
    // Two pages of pointers and one for discarded interrupt messages.
    static var controlBytes: Int {
        12288 + ringBytes + (16 + 32 * 3) * bufferBytes + 32 * 256 + managementBuffers * bufferBytes + 17 * queueStride
    }
    static var dataBytes: Int { (receiveBuffers + transmitBuffers + 2 * monitorBuffers) * bufferBytes + linkDescriptors * 128 }

    static func address(_ a: UInt64, manager: UInt32, cookie: Int, _ b: UnsafeMutableRawBufferPointer) {
        Bytes.w32(UInt32(truncatingIfNeeded: a), b, 0)
        Bytes.w32(UInt32(truncatingIfNeeded: a >> 32) & 0xff | manager << 8 | UInt32(truncatingIfNeeded: cookie) << 12, b, 4)
    }
    static func cookie(_ b: UnsafeRawBufferPointer, _ o: Int = 0) -> Int { Int(Bytes.r32(b, o + 4) >> 12) }
}

extension QCAWirelessCore {
    mutating func read(_ o: UInt64) -> UInt32 { pci.regs.read32(o) }
    mutating func write(_ v: UInt32, _ o: UInt64) { pci.regs.write32(v, o) }

    func devicePointer(_ i: Int) -> UInt64 { devicePointers.device + UInt64(i * 4) }
    func hostPointer(_ i: Int) -> UInt64 { hostPointers.device + UInt64(i * 4) }

    mutating func observe(_ i: Int) {
        guard rings[i].live else { return }
        let raw = Bytes.shared32(devicePointers.cpu, i * 4)
        if !rings[i].observe(raw) { fail(.fault, 0x5200_0000 | UInt32(i)) }
    }

    mutating func observeAll() {
        dma.pointee.syncForCPU(devicePointers)
        var i = 0
        while i < QCAWirelessRings.total { if i != QCAWirelessRings.idle { observe(i) }; i += 1 }
    }

    mutating func publish(_ i: Int) {
        let r = rings[i]
        if r.bell != 0 {
            pci.regs.barrier()
            write(r.words, r.bell)
        } else {
            Bytes.setShared32(r.words, hostPointers.cpu, i * 4)
            dma.pointee.syncForDevice(hostPointers)
        }
    }

    /// Claims the next free entry of a source ring, zeroed.
    mutating func produce(_ i: Int) -> DMABuffer? {
        if !rings[i].hasRoom { dma.pointee.syncForCPU(devicePointers); observe(i) }
        guard rings[i].hasRoom else { return nil }
        let s = rings[i].current
        Bytes.zero(s.cpu)
        rings[i].advance()
        return s
    }

    mutating func consume(_ i: Int) -> DMABuffer? {
        guard rings[i].hasData else { return nil }
        let s = rings[i].current
        dma.pointee.syncForCPU(s)
        rings[i].advance()
        return s
    }

    mutating func enableRing(_ i: Int) {
        var r = rings[i]
        r.host = 0; r.device = 0; r.live = true
        rings[i] = r
        Bytes.zero(r.memory.cpu)
        dma.pointee.syncForDevice(r.memory)
        guard r.pointer != 0 else { return }
        let b = r.base, e = UInt32(r.entry / 4)
        let isEngine = i <= QCAWirelessRings.dataOut
        let isIdle = i == QCAWirelessRings.idle
        var batch: UInt32 = 1, timer: UInt32 = 256, low: UInt32 = 0
        if isEngine {
            if r.entry == 8 { batch = 0; timer = 1024; low = UInt32(r.count - 3) }
            else if r.source { timer = 0 } else { timer = 4096 }
        }
        if i == QCAWirelessRings.dataOut { batch = 0; timer = 0 }
        else if !isIdle {
            let m = interrupt
            write(UInt32(truncatingIfNeeded: m.address), b + 0x48)
            write(UInt32(truncatingIfNeeded: m.address >> 32) & 0xff | 0x100, b + 0x4c)
            write(isEngine ? m.engine(i) : m.ring(i), b + 0x50)
        }
        write(UInt32(truncatingIfNeeded: r.memory.device), b)
        write(UInt32(r.count) * e << 8, b + 4)
        write(e | (r.source ? 0 : r.id << 8), b + 8)
        let p = UInt32(truncatingIfNeeded: devicePointer(i))
        if r.source {
            write(timer << 16 | batch * e, b + 0x30)
            write(low * e, b + 0x34)
            if !isIdle { write(p, b + 0x1c); write(0, b + 0x20) }
        } else {
            write((timer >> 3) << 16 | batch * e, b + 0x24)
            write(p, b + 0x14); write(0, b + 0x18)
        }
        write(0, r.pointer); write(0, r.pointer + 4)
        Bytes.setShared32(0, devicePointers.cpu, i * 4)
        write(isIdle ? 0x43 : r.source ? 0x42 : 0x40, b + 0x10)
        if isEngine && r.entry == 8 { pci.regs.modify32(b + 0xb0, clear: 0xffff, set: 2048) }
    }

    // MARK: Copy engines

    func engineBuffer(_ ring: Int, _ i: Int) -> DMABuffer {
        var o = 0, size = 2048
        switch ring {
        case QCAWirelessRings.setup: o = 0
        case QCAWirelessRings.dataIn: o = 16 * 2048
        case QCAWirelessRings.controlIn: o = 48 * 2048
        case QCAWirelessRings.controlOut: o = 80 * 2048
        default: o = 112 * 2048; size = 256
        }
        return engineMemory.slice(o + i * size, size) ?? engineMemory
    }

    mutating func startEngines() {
        var i = 0
        while i <= QCAWirelessRings.dataOut { enableRing(i); i += 1 }
    }

    mutating func postEngineBuffers() {
        postEngine(QCAWirelessRings.dataIn); postEngine(QCAWirelessRings.controlIn)
    }

    /// Buffers circulate in order, so the k-th completion belongs to the
    /// k-th buffer posted.
    mutating func postEngine(_ ring: Int) {
        var k = 0
        while k < QCAWirelessRings.engineSlots - 2 {
            if let s = produce(ring) {
                Bytes.w64(engineBuffer(ring, k).device, s.cpu, 0)
                dma.pointee.syncForDevice(s)
            }
            k += 1
        }
        publish(ring)
    }

    mutating func sendEngine(_ ring: Int, endpoint: UInt8, sequence: UInt8, credit: Bool,
                             _ payload: UnsafeRawBufferPointer) -> DriverStatus {
        let buf = engineBuffer(ring, rings[ring].host)
        guard payload.count + 8 <= buf.cpu.count else { return .invalidArgument }
        guard let s = produce(ring) else { return .busy }
        let n = HTCFrame.encode(endpoint, sequence: sequence, credit: credit, payload, into: buf.cpu) ?? 0
        if let used = buf.slice(0, n) { dma.pointee.syncForDevice(used) }
        Bytes.w32(UInt32(truncatingIfNeeded: buf.device), s.cpu, 0)
        Bytes.w32(UInt32(n) << 16, s.cpu, 4)
        Bytes.w32(UInt32(endpoint), s.cpu, 8)
        dma.pointee.syncForDevice(s)
        publish(ring)
        return .success
    }

    mutating func drainEngine(_ ring: Int) {
        var taken = 0
        while taken < QCAWirelessRings.engineSlots, let s = consume(ring + 1) {
            taken += 1
            let n = Int(Bytes.r32(Bytes.frozen(s.cpu), 0) >> 16)
            Bytes.w32(0, s.cpu, 0)
            dma.pointee.syncForDevice(s)
            let k = ring == QCAWirelessRings.dataIn ? dataTaken : controlTaken
            let buf = engineBuffer(ring, k)
            if ring == QCAWirelessRings.dataIn { dataTaken = (k + 1) % 30 } else { controlTaken = (k + 1) % 30 }
            if n >= 8 && n <= buf.cpu.count, let used = buf.slice(0, n) {
                dma.pointee.syncForCPU(used)
                receiveTransport(Bytes.frozen(buf.cpu, n))
            } else { diag.malformed &+= 1 }
            if let d = produce(ring) {
                Bytes.w64(buf.device, d.cpu, 0)
                dma.pointee.syncForDevice(d)
            }
        }
        if taken > 0 { publish(ring + 1); publish(ring) }
    }
}
