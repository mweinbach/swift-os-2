/// A GUID as a GPT stores it: two little-endian halves of its 16 bytes.
public struct StorageGUID: Equatable {
    public var low: UInt64 = 0
    public var high: UInt64 = 0

    public init() {}
    public init(low: UInt64, high: UInt64) { self.low = low; self.high = high }
    public init(_ b: UnsafeRawBufferPointer, at o: Int = 0) { low = Bytes.r64(b, o); high = Bytes.r64(b, o + 8) }

    public var isZero: Bool { low == 0 && high == 0 }

    /// Position in memory of the `i`th byte of the textual form.
    static func slot(_ i: Int) -> Int {
        switch i {
        case 0..<4: return 3 - i
        case 4, 5: return 9 - i
        case 6, 7: return 13 - i
        default: return i
        }
    }

    func byte(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: (i < 8 ? low : high) >> UInt64((i & 7) * 8)) }

    /// Parses the canonical 8-4-4-4-12 form. The nil GUID is refused.
    public init?(text t: UnsafeRawBufferPointer) {
        guard t.count == 36 else { return nil }
        var i = 0, n = 0
        while i < 36 {
            if i == 8 || i == 13 || i == 18 || i == 23 {
                guard t[i] == 45 else { return nil }
                i += 1; continue
            }
            guard let a = Self.nibble(t[i]), let b = Self.nibble(t[i + 1]) else { return nil }
            let k = Self.slot(n), v = UInt64(a << 4 | b) << UInt64((k & 7) * 8)
            if k < 8 { low |= v } else { high |= v }
            i += 2; n += 1
        }
        if isZero { return nil }
    }

    static func nibble(_ c: UInt8) -> UInt8? {
        if c >= 48 && c <= 57 { return c - 48 }
        let l = c | 0x20
        return l >= 97 && l <= 102 ? l - 87 : nil
    }

    public func write(_ w: inout TextWriter) {
        var i = 0
        while i < 16 {
            if i == 4 || i == 6 || i == 8 || i == 10 { w.byte(45) }
            w.hexDigits(UInt64(byte(Self.slot(i))), digits: 2)
            i += 1
        }
    }
}

/// A run of blocks on a device.
public struct StorageExtent: Equatable {
    public var start: UInt64 = 0
    public var blocks: UInt64 = 0
    public init() {}
    public init(start: UInt64, blocks: UInt64) { self.start = start; self.blocks = blocks }
    public var isEmpty: Bool { blocks == 0 }
    public func contains(_ lba: UInt64, _ n: UInt64) -> Bool {
        n > 0 && lba >= start && lba - start < blocks && n <= blocks - (lba - start)
    }
    public func overlaps(_ o: StorageExtent) -> Bool {
        !isEmpty && !o.isEmpty && start < o.start &+ o.blocks && o.start < start &+ blocks
    }
}

/// The only blocks a device may write. Empty refuses every write.
public struct StorageFence: Equatable {
    public private(set) var first = StorageExtent()
    public private(set) var second = StorageExtent()
    public init() {}
    init(_ a: StorageExtent, _ b: StorageExtent) { first = a; second = b }
    public var isEmpty: Bool { first.isEmpty && second.isEmpty }
    public func allows(_ lba: UInt64, _ n: UInt64) -> Bool { first.contains(lba, n) || second.contains(lba, n) }
}

public enum InstallProblem: UInt8 {
    case none, table, copies, overlap, missing, duplicate, kind, locked, size

    public var label: StaticString {
        switch self {
        case .none: return "ok"
        case .table: return "no-gpt"
        case .copies: return "gpt-copies-differ"
        case .overlap: return "overlap"
        case .missing: return "missing"
        case .duplicate: return "duplicate"
        case .kind: return "wrong-type"
        case .locked: return "locked"
        case .size: return "size"
        }
    }
}

/// Where an installed system lives on an internal disk. Only the data and
/// control partitions are ever written.
public struct InstallLayout {
    /// 6be30fe9-55da-4531-a429-82274fa59ba7
    public static var dataType: StorageGUID { StorageGUID(low: 0x4531_55da_6be3_0fe9, high: 0xa79b_a54f_2782_29a4) }
    /// 6e2edb02-323a-48e0-a89c-549ec03de0bb
    public static var controlType: StorageGUID { StorageGUID(low: 0x48e0_323a_6e2e_db02, high: 0xbbe0_3dc0_9e54_9ca8) }
    /// 0fdade21-1f75-45b1-9b85-5349b6e75472, kept for later and never written.
    public static var reserveType: StorageGUID { StorageGUID(low: 0x45b1_1f75_0fda_de21, high: 0x7254_e7b6_4953_859b) }
    static var efiType: StorageGUID { StorageGUID(low: 0x11d2_f81f_c12a_7328, high: 0x3bc9_3ec9_a000_4bba) }

    public private(set) var root = StorageGUID()
    public private(set) var data = StorageExtent()
    public private(set) var control = StorageExtent()
    /// The EFI system partition, when the disk has exactly one.
    public private(set) var system = StorageExtent()
    public private(set) var reserve = StorageExtent()

    public init() {}

    public var fence: StorageFence { StorageFence(data, control) }

    public static func scratchBytes(blockBytes: Int) -> Int { blockBytes * 3 }

    struct Header {
        var first: UInt64 = 0, last: UInt64 = 0, table: UInt64 = 0
        var disk = StorageGUID()
        var count = 0, size = 0
        var crc: UInt32 = 0
        var span: UInt64 = 0
    }

    static func header<D: StorageDriver>(_ d: inout D, _ at: UInt64, _ other: UInt64,
                                         _ buf: UnsafeMutableRawBufferPointer) -> Header? {
        let g = d.geometry
        guard d.read(at, into: buf) == .success else { return nil }
        let h = Bytes.frozen(buf), len = Int(Bytes.r32(h, 12))
        guard Bytes.r64(h, 0) == 0x5452_4150_2049_4645, Bytes.r32(h, 8) == 0x10000, len >= 92, len <= h.count,
              ~PartitionTable.crc(Bytes.part(h, 0, len), 0xffff_ffff, skip: 16..<20) == Bytes.r32(h, 16),
              Bytes.r64(h, 24) == at, Bytes.r64(h, 32) == other else { return nil }
        var r = Header()
        r.first = Bytes.r64(h, 40); r.last = Bytes.r64(h, 48); r.disk = StorageGUID(h, at: 56)
        r.table = Bytes.r64(h, 72); r.count = Int(Bytes.r32(h, 80)); r.size = Int(Bytes.r32(h, 84)); r.crc = Bytes.r32(h, 88)
        guard r.first > 1, r.first <= r.last, r.last < g.blocks - 1, r.size >= 128, r.size <= g.blockBytes,
              g.blockBytes % r.size == 0, r.count > 0, r.count <= 1024, r.table > 1, r.table < g.blocks - 1 else { return nil }
        r.span = UInt64((r.count * r.size + g.blockBytes - 1) / g.blockBytes)
        // Each table sits between its header and the usable area.
        if at == 1 { guard r.table + r.span <= r.first else { return nil } }
        else { guard r.table > r.last, r.table + r.span <= at else { return nil } }
        return r
    }

    /// Finds the installation named by the unique GUIDs of its data and
    /// control partitions. Both copies of the GPT must be intact and agree,
    /// and no partitions may overlap.
    public static func find<D: StorageDriver>(_ d: inout D, root: StorageGUID, control: StorageGUID,
                                              scratch: UnsafeMutableRawBufferPointer,
                                              problem: inout InstallProblem) -> InstallLayout? {
        problem = .table
        let g = d.geometry, bs = g.blockBytes
        guard !root.isZero, !control.isZero, root != control, g.blocks > 64, scratch.count >= bs * 3 else { return nil }
        let head = Bytes.part(scratch, 0, bs), a = Bytes.part(scratch, bs, bs), b = Bytes.part(scratch, bs * 2, bs)
        guard d.read(0, into: head) == .success, Bytes.r16(Bytes.frozen(head), 510) == 0xaa55 else { return nil }
        var protective = 0, i = 0
        while i < 4 {
            let t = head[446 + i * 16 + 4]
            if t == 0xee { protective += 1 } else if t != 0 { return nil }
            i += 1
        }
        guard protective == 1, let p = header(&d, 1, g.blocks - 1, head) else { return nil }
        problem = .copies
        guard let q = header(&d, g.blocks - 1, 1, head), p.first == q.first, p.last == q.last, p.disk == q.disk,
              p.count == q.count, p.size == q.size, p.crc == q.crc else { return nil }

        var out = InstallLayout()
        out.root = root
        var found = InstallProblem.none, systems = 0, crc: UInt32 = 0xffff_ffff
        var block: UInt64 = 0, n = 0
        while n < p.count {
            guard d.read(p.table + block, into: a) == .success, d.read(q.table + block, into: b) == .success else {
                problem = .table; return nil
            }
            var o = 0
            while o < bs && n < p.count {
                let e = Bytes.part(Bytes.frozen(a), o, p.size)
                guard Bytes.equal(e, Bytes.part(Bytes.frozen(b), o, p.size)) else { return nil }
                crc = PartitionTable.crc(e, crc)
                o += p.size; n += 1
                let type = StorageGUID(e), id = StorageGUID(e, at: 16)
                if type.isZero { continue }
                let lo = Bytes.r64(e, 32), hi = Bytes.r64(e, 40), flags = Bytes.r64(e, 48)
                guard lo >= p.first, hi >= lo, hi <= p.last else { problem = .table; return nil }
                let x = StorageExtent(start: lo, blocks: hi - lo + 1)
                // Required, or marked read-only by its type's convention.
                let locked = flags & 1 != 0 || flags & (1 << 60) != 0
                if id == root || id == control {
                    let isData = id == root
                    if !(isData ? out.data : out.control).isEmpty { found = .duplicate }
                    else if type != (isData ? dataType : controlType) { found = .kind }
                    else if locked { found = .locked }
                    if isData { out.data = x } else { out.control = x }
                } else if type == efiType { out.system = x; systems += 1 }
                else if type == reserveType && out.reserve.isEmpty { out.reserve = x }
            }
            block += 1
        }
        guard ~crc == p.crc else { problem = .table; return nil }
        if found == .none && (out.data.isEmpty || out.control.isEmpty) { found = .missing }
        guard found == .none else { problem = found; return nil }
        if systems != 1 { out.system = StorageExtent() }

        // Nothing else may claim any of these blocks.
        var seen = 0
        block = 0; n = 0
        while n < p.count {
            guard d.read(p.table + block, into: a) == .success else { problem = .table; return nil }
            var o = 0
            while o < bs && n < p.count {
                let e = Bytes.part(Bytes.frozen(a), o, p.size)
                o += p.size; n += 1
                if StorageGUID(e).isZero { continue }
                let lo = Bytes.r64(e, 32), hi = Bytes.r64(e, 40)
                guard hi >= lo else { problem = .table; return nil }
                let x = StorageExtent(start: lo, blocks: hi - lo + 1)
                if x.overlaps(out.data) { seen += 1 }
                if x.overlaps(out.control) { seen += 1 }
            }
            block += 1
        }
        guard seen == 2 else { problem = .overlap; return nil }
        let unit = UInt64(bs)
        guard bs <= 4096, out.control.blocks * unit >= UInt64(InstallRecord.areaBytes),
              out.data.blocks * unit >= UInt64(VolumeFormat.minimumBytes) else { problem = .size; return nil }
        problem = .none
        return out
    }
}

/// What the kernel last reported about a boot, kept in the control
/// partition. Two text copies 4 KiB apart take turns:
///
///     SWCTRL1
///     seq 12
///     root <guid of the data partition>
///     boot 7
///     state new|up|link|failed
///     epoch <seconds since 1970>
///     rtc <hardware counter at that time>
///     crc <crc32 of everything above, eight hex digits>
public struct InstallRecord: Equatable {
    public enum State: UInt8 {
        case new, up, link, failed
        public var label: StaticString {
            switch self {
            case .new: return "new"
            case .up: return "up"
            case .link: return "link"
            case .failed: return "failed"
            }
        }
    }

    public static var bytes: Int { 512 }
    public static var spacing: Int { 4096 }
    public static var areaBytes: Int { 8192 }

    public var sequence: UInt64 = 0
    public var root = StorageGUID()
    public var boot: UInt64 = 0
    public var state = State.new
    /// Wall-clock seconds when the record was written, 0 when unknown.
    public var epoch: UInt64 = 0
    /// The machine's free-running seconds counter at `epoch`, 0 when unknown.
    public var counter: UInt64 = 0

    public init(root: StorageGUID = StorageGUID()) { self.root = root }

    public static func number(_ t: UnsafeRawBufferPointer) -> UInt64? {
        guard t.count > 0, t.count <= 15 else { return nil }
        var v: UInt64 = 0, i = 0
        while i < t.count {
            guard t[i] >= 48, t[i] <= 57 else { return nil }
            v = v * 10 + UInt64(t[i] - 48); i += 1
        }
        return v
    }

    /// Fills `out` with the record and zero padding.
    public func encode(into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count >= Self.bytes else { return false }
        Bytes.zero(out)
        var w = TextWriter(storage: Bytes.part(out, 0, Self.bytes))
        func field(_ k: StaticString, _ v: UInt64) { w.text(k); w.byte(32); w.decimal(v); w.byte(10) }
        w.line("SWCTRL1")
        field("seq", sequence)
        w.text("root "); root.write(&w); w.byte(10)
        field("boot", boot)
        w.text("state "); w.line(state.label)
        field("epoch", epoch)
        field("rtc", counter)
        let c = Bytes.crc32(w.written)
        w.text("crc "); w.hexDigits(UInt64(c), digits: 8); w.byte(10)
        return !w.truncated
    }

    public init?(_ raw: UnsafeRawBufferPointer) {
        let b = Bytes.part(raw, 0, min(raw.count, Self.bytes))
        guard Bytes.hasPrefix(b, "SWCTRL1\n") else { return nil }
        var i = 8, seen = 0
        while i < b.count {
            let start = i
            while i < b.count && b[i] != 10 && b[i] != 0 { i += 1 }
            guard i < b.count, b[i] == 10 else { return nil }
            let line = Bytes.part(b, start, i - start)
            i += 1
            var k = 0
            while k < line.count && line[k] != 32 { k += 1 }
            guard k > 0, k < line.count else { return nil }
            let key = Bytes.part(line, 0, k), v = Bytes.rest(line, from: k + 1)
            if Bytes.equal(key, "crc") {
                guard v.count == 8, seen & 0xf == 0xf else { return nil }
                var c: UInt32 = 0, j = 0
                while j < 8 { guard let n = StorageGUID.nibble(v[j]) else { return nil }; c = c << 4 | UInt32(n); j += 1 }
                guard c == Bytes.crc32(Bytes.part(b, 0, start)) else { return nil }
                return
            }
            if Bytes.equal(key, "seq") { guard let n = Self.number(v) else { return nil }; sequence = n; seen |= 1 }
            else if Bytes.equal(key, "root") { guard let g = StorageGUID(text: v) else { return nil }; root = g; seen |= 2 }
            else if Bytes.equal(key, "boot") { guard let n = Self.number(v) else { return nil }; boot = n; seen |= 4 }
            else if Bytes.equal(key, "state") {
                if Bytes.equal(v, "new") { state = .new } else if Bytes.equal(v, "up") { state = .up }
                else if Bytes.equal(v, "link") { state = .link } else if Bytes.equal(v, "failed") { state = .failed }
                else { return nil }
                seen |= 8
            }
            else if Bytes.equal(key, "epoch") { guard let n = Self.number(v) else { return nil }; epoch = n }
            else if Bytes.equal(key, "rtc") { guard let n = Self.number(v) else { return nil }; counter = n }
        }
        return nil
    }

    static func block(_ copy: Int, _ bs: Int) -> UInt64 { UInt64(copy * spacing / bs) }

    /// The newest intact copy that belongs to `root`. `scratch` needs one block.
    public static func read<D: StorageDriver>(_ d: inout D, root: StorageGUID,
                                              scratch: UnsafeMutableRawBufferPointer) -> InstallRecord? {
        let bs = d.geometry.blockBytes
        guard scratch.count >= bs, bs <= spacing else { return nil }
        let one = Bytes.part(scratch, 0, bs)
        var best: InstallRecord?, k = 0
        while k < 2 {
            if d.read(block(k, bs), into: one) == .success, let r = InstallRecord(Bytes.frozen(one)), r.root == root,
               best == nil || r.sequence > best!.sequence { best = r }
            k += 1
        }
        return best
    }

    /// Stores this record over the older copy and reads it back.
    public mutating func store<D: StorageDriver>(_ d: inout D, scratch: UnsafeMutableRawBufferPointer) -> DriverStatus {
        let bs = d.geometry.blockBytes
        guard scratch.count >= bs, bs <= Self.spacing else { return .invalidArgument }
        let one = Bytes.part(scratch, 0, bs)
        var next = self
        next.sequence += 1
        guard next.encode(into: one) else { return .invalidArgument }
        let at = Self.block(Int(next.sequence & 1), bs)
        var s = d.write(at, from: Bytes.frozen(one))
        if s == .success { s = d.flush() }
        if s == .success { s = d.read(at, into: one) }
        guard s == .success else { return s }
        guard InstallRecord(Bytes.frozen(one)) == next else { return .fault }
        self = next
        return .success
    }

    /// The time now, carried forward by the hardware counter. Without a
    /// usable counter this is the time last recorded, so clocks never run
    /// backwards.
    public func time(counter now: UInt64) -> UInt64 {
        guard epoch != 0 else { return 0 }
        guard counter != 0, now >= counter, now - counter < 10 * 365 * 86400 else { return epoch }
        return epoch + (now - counter)
    }
}
