/// Hardware mutex shared with other processors. Writing an owner ID takes
/// the lock only when it is free.
public struct TCSRMutex<Regs: RegisterAccess> {
    public var regs: Regs
    let offset: UInt64
    let owner: UInt32

    public init?(regs: Regs, lock: UInt32, stride: UInt64 = 0x1000, owner: UInt32 = 1) {
        offset = UInt64(lock) * stride
        guard offset + 4 <= regs.apertureByteCount else { return nil }
        self.regs = regs; self.owner = owner
    }

    public mutating func tryLock() -> Bool {
        regs.write32(owner, offset)
        return regs.read32(offset) == owner
    }

    public mutating func unlock() { if regs.read32(offset) == owner { regs.write32(0, offset) } }
}

public struct SMEMPartition {
    public var host0: UInt16
    public var host1: UInt16
    public var offset: Int
    public var size: Int
    public var cacheLine: Int
}

public struct SMEMItem: Equatable {
    public var id: UInt16
    public var offset: Int
    public var size: Int
}

/// Qualcomm shared memory, partitioned layout (version 12).
public struct SMEM {
    public static var globalHost: UInt16 { 0xfffe }
    let memory: UnsafeMutableRawBufferPointer
    public let partitionCount: Int

    public init?(_ memory: UnsafeMutableRawBufferPointer) {
        guard memory.count >= 8192 else { return nil }
        let b = Bytes.frozen(memory)
        let toc = b.count - 4096
        guard Bytes.r32(b, toc) == Bytes.tag("$TOC"), Bytes.r32(b, toc + 4) == 1 else { return nil }
        let n = Int(Bytes.r32(b, toc + 8))
        guard n <= (4096 - 32) / 48 else { return nil }
        self.memory = memory
        partitionCount = n
    }

    var view: UnsafeRawBufferPointer { Bytes.frozen(memory) }

    /// Size of the table of contents at the end of the region. `init` and
    /// `claim` read nothing else, so the rest may stay unmapped until then.
    public static var tableBytes: Int { 4096 }

    /// Where partition `i` lies when it is shared with the application
    /// processors or is the global one. Others belong to other processors.
    public func claim(_ i: Int) -> SMEMPartition? {
        guard i >= 0, i < partitionCount else { return nil }
        let e = memory.count - 4096 + 32 + i * 48
        let p = SMEMPartition(host0: Bytes.r16(view, e + 12), host1: Bytes.r16(view, e + 14),
                              offset: Int(Bytes.r32(view, e)), size: Int(Bytes.r32(view, e + 4)),
                              cacheLine: Int(Bytes.r32(view, e + 16)))
        let mine = (p.host0 == 0 && p.host1 != 0xfffc) || (p.host1 == 0 && p.host0 != 0xfffc)
            || (p.host0 == Self.globalHost && p.host1 == Self.globalHost)
        guard mine, p.offset > 0, p.size >= 32, Bytes.fits(memory.count - 4096, at: p.offset, length: p.size) else { return nil }
        return p
    }

    /// The partition that `claim` describes, once its header checks out.
    public func partition(_ i: Int) -> SMEMPartition? {
        guard let p = claim(i), Bytes.r32(view, p.offset) == Bytes.tag("$PRT"), Int(Bytes.r32(view, p.offset + 8)) == p.size,
              Bytes.r16(view, p.offset + 4) == p.host0, Bytes.r16(view, p.offset + 6) == p.host1 else { return nil }
        return p
    }

    public func partition(with host: UInt16) -> SMEMPartition? {
        var i = 0
        while i < partitionCount {
            if let p = partition(i) {
                if host == Self.globalHost ? (p.host0 == host && p.host1 == host)
                    : ((p.host0 == 0 && p.host1 == host) || (p.host1 == 0 && p.host0 == host)) { return p }
            }
            i += 1
        }
        return nil
    }

    /// Visits items until `body` returns false. Returns false on corruption.
    @discardableResult
    public func forEachItem(_ p: SMEMPartition, _ body: (SMEMItem) -> Bool) -> Bool {
        let b = Bytes.part(view, p.offset, p.size)
        let low = Int(Bytes.r32(b, 12)), high = Int(Bytes.r32(b, 16))
        guard low >= 32, low <= high, high <= p.size else { return false }
        var o = 32
        while o + 16 <= low {
            guard Bytes.r16(b, o) == 0xa5a5 else { return false }
            let size = Int(Bytes.r32(b, o + 4)), pad = Int(Bytes.r16(b, o + 8))
            let data = o + 16 + Int(Bytes.r16(b, o + 10))
            guard pad <= size, data <= low, size <= low - data else { return false }
            if !body(SMEMItem(id: Bytes.r16(b, o + 2), offset: p.offset + data, size: size - pad)) { return true }
            o = data + size
        }
        guard o == low else { return false }
        guard high < p.size else { return true }
        guard p.cacheLine > 0, p.cacheLine <= 4096, p.cacheLine & (p.cacheLine - 1) == 0 else { return false }
        let head = Bytes.alignUp(16, p.cacheLine)
        o = p.size - head
        while o > high {
            guard Bytes.r16(b, o) == 0xa5a5 else { return false }
            let size = Int(Bytes.r32(b, o + 4)), pad = Int(Bytes.r16(b, o + 8))
            guard pad <= size, size <= o - high else { return false }
            if !body(SMEMItem(id: Bytes.r16(b, o + 2), offset: p.offset + o - size, size: size - pad)) { return true }
            o -= size + head
        }
        return true
    }

    /// Looks in the private partition for `host`, then the global one.
    public func find(_ id: UInt16, host: UInt16 = 0xfffe) -> SMEMItem? {
        var found: SMEMItem?
        if let p = partition(with: host) { forEachItem(p) { if $0.id == id { found = $0 }; return found == nil } }
        if found == nil, host != Self.globalHost, let p = partition(with: Self.globalHost) {
            forEachItem(p) { if $0.id == id { found = $0 }; return found == nil }
        }
        return found
    }

    public func item(_ id: UInt16, host: UInt16 = 0xfffe) -> UnsafeRawBufferPointer? {
        find(id, host: host).map { Bytes.part(view, $0.offset, $0.size) }
    }

    public func writableItem(_ id: UInt16, host: UInt16) -> UnsafeMutableRawBufferPointer? {
        find(id, host: host).map { Bytes.part(memory, $0.offset, $0.size) }
    }

    /// Adds an item to a private partition. The caller holds the mutex.
    public func allocate(_ id: UInt16, host: UInt16, size: Int) -> DriverStatus {
        guard size > 0, size < memory.count, host != Self.globalHost, let p = partition(with: host) else { return .invalidArgument }
        var exists = false
        guard forEachItem(p, { if $0.id == id { exists = true }; return !exists }) else { return .fault }
        guard !exists else { return .busy }
        let b = Bytes.part(memory, p.offset, p.size)
        let low = Int(Bytes.r32(Bytes.frozen(b), 12)), high = Int(Bytes.r32(Bytes.frozen(b), 16))
        let padded = Bytes.alignUp(size, 8)
        guard 16 + padded <= high - low else { return .exhausted }
        Bytes.wipe(Bytes.part(b, low, 16 + padded))
        Bytes.w16(0xa5a5, b, low); Bytes.w16(id, b, low + 2); Bytes.w32(UInt32(padded), b, low + 4)
        Bytes.w16(UInt16(padded - size), b, low + 8)
        Bytes.setShared32(UInt32(low + 16 + padded), b, 12)
        return .success
    }

    /// Firmware version strings recorded by each image.
    public func forEachImageVersion(_ body: (Int, UnsafeRawBufferPointer) -> Void) {
        func table(_ id: UInt16, _ base: Int) {
            guard let t = item(id) else { return }
            var i = 0
            while i < 32 && (i + 1) * 128 <= t.count {
                let s = Bytes.text(t, i * 128, 75)
                if s.count > 0 { body(base + i, s) }
                i += 1
            }
        }
        table(469, 0)
        table(667, 32)
    }
}

public struct QualcommSoCInfo {
    public var format: UInt32
    public var id: UInt32
    public var version: UInt32
    public var buildID: UnsafeRawBufferPointer
    public var rawID: UInt32 = 0
    public var platform: UInt32 = 0
    public var family: UInt32 = 0
    public var chip: UnsafeRawBufferPointer = Bytes.empty
    public var clusters: UInt32 = 0

    public init?(_ b: UnsafeRawBufferPointer) {
        guard b.count >= 44 else { return nil }
        format = Bytes.r32(b, 0); id = Bytes.r32(b, 4); version = Bytes.r32(b, 8)
        buildID = Bytes.text(b, 12, 32)
        if format >= 2 { rawID = Bytes.r32(b, 44) }
        if format >= 3 { platform = Bytes.r32(b, 52) }
        if format >= 12 { family = Bytes.r32(b, 108) }
        if format >= 13 { chip = Bytes.text(b, 124, 32) }
        if format >= 14 { clusters = Bytes.r32(b, 156) }
    }
}

/// Doorbell identifiers of the inter-processor communication controller.
public enum IPCCChannel {
    public static func make(client: UInt16, signal: UInt16) -> UInt32 { UInt32(client) << 16 | UInt32(signal) }
}

/// Inter-processor doorbells. A channel is `(client << 16) | signal`.
public struct IPCC<Regs: RegisterAccess>: MailboxController, CascadedIRQChip {
    public var regs: Regs
    public init(regs: Regs) {
        self.regs = regs
        self.regs.modify32(0x08, clear: 1) // acknowledge explicitly
    }
    public static func channel(client: UInt16, signal: UInt16) -> UInt32 { UInt32(client) << 16 | UInt32(signal) }

    public mutating func send(channel: UInt32, message: UInt64) -> DriverStatus {
        regs.barrier()
        regs.write32(channel, 0x0c)
        return .success
    }
    public mutating func receive(channel: UInt32) -> UInt64? { nextPending().map { UInt64($0) } }
    public mutating func configure(line: UInt32, trigger: InterruptTrigger) -> DriverStatus { .success }
    public mutating func setMasked(line: UInt32, _ masked: Bool) -> DriverStatus {
        regs.write32(line, masked ? 0x18 : 0x14)
        return .success
    }
    public mutating func nextPending() -> UInt32? {
        let v = regs.read32(0x10)
        guard v != UInt32.max else { return nil }
        regs.write32(v, 0x1c)
        return v
    }
}

/// Doorbell to the CPU control processor, used by SCMI.
public struct CPUCPMailbox<Regs: RegisterAccess>: MailboxController {
    public var regs: Regs
    public init(regs: Regs) { self.regs = regs }
    public mutating func send(channel: UInt32, message: UInt64) -> DriverStatus {
        let o = 0x104 + UInt64(channel) * 8
        guard o + 4 <= regs.apertureByteCount else { return .invalidArgument }
        regs.write32(UInt32(truncatingIfNeeded: message), o)
        return .success
    }
    public mutating func receive(channel: UInt32) -> UInt64? { nil }
}

/// Named 32-bit state words shared point to point.
public struct SMP2P {
    public static var byteCount: Int { 340 }
    let item: UnsafeMutableRawBufferPointer

    public init?(existing item: UnsafeMutableRawBufferPointer) {
        guard item.count >= 340, Bytes.r32(Bytes.frozen(item), 0) == 0x504d_5324 else { return nil }
        self.item = item
    }

    public init?(create item: UnsafeMutableRawBufferPointer, local: UInt16, remote: UInt16, version: UInt8 = 2) {
        guard item.count >= 340, version >= 1, version <= 2 else { return nil }
        Bytes.wipe(Bytes.part(item, 0, 340))
        Bytes.w32(0x504d_5324, item, 0)
        Bytes.w16(local, item, 8); Bytes.w16(remote, item, 10); Bytes.w16(16, item, 12)
        Bytes.setShared32(UInt32(version) | 1 << 8, item, 4)
        self.item = item
    }

    var view: UnsafeRawBufferPointer { Bytes.frozen(item) }
    public var version: UInt8 { view[4] }
    public var entryCount: Int { min(Int(Bytes.r16(view, 14)), 16) }

    public func entry(_ name: StaticString) -> Int? {
        var i = 0
        while i < entryCount { if Bytes.equal(Bytes.text(view, 20 + i * 20, 16), name) { return i }; i += 1 }
        return nil
    }

    public func add(_ name: StaticString) -> Int? {
        if let i = entry(name) { return i }
        let n = Bytes.view(name), i = entryCount
        guard i < 16, n.count < 16 else { return nil }
        Bytes.wipe(Bytes.part(item, 20 + i * 20, 20))
        Bytes.copy(n, into: item, at: 20 + i * 20)
        Bytes.w16(UInt16(i + 1), item, 14)
        return i
    }

    public func value(_ i: Int) -> UInt32 { i >= 0 && i < entryCount ? Bytes.shared32(item, 36 + i * 20) : 0 }
    /// Returns true when the word changed and the peer should be notified.
    @discardableResult
    public func update(_ i: Int, mask: UInt32, value v: UInt32) -> Bool {
        guard i >= 0, i < entryCount else { return false }
        let old = value(i), new = (old & ~mask) | (v & mask)
        guard new != old else { return false }
        Bytes.setShared32(new, item, 36 + i * 20)
        return true
    }

    /// Agrees on a version with the peer. True once both sides match.
    public func negotiate(with remote: SMP2P) -> Bool {
        let mine = Bytes.shared32(item, 4), theirs = Bytes.shared32(remote.item, 4)
        let a = mine & 0xff, b = theirs & 0xff
        if a == b && a != 0 { Bytes.setShared32(mine & theirs, item, 4); return true }
        if b != 0 && b < a { Bytes.setShared32((mine & ~0xff) | b, item, 4) }
        return false
    }

    /// Acknowledges a remote restart. True when one happened.
    public func acknowledgeRestart(from remote: SMP2P) -> Bool {
        guard Bytes.r32(view, 4) & 0x100 != 0, Bytes.r32(remote.view, 4) & 0x100 != 0 else { return false }
        let done = Bytes.r32(remote.view, 16) & 1, flags = Bytes.r32(view, 16)
        guard done != (flags >> 1) & 1 else { return false }
        Bytes.setShared32((flags & ~2) | done << 1, item, 16)
        return true
    }
}
