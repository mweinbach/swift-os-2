// Building blocks shared by protocol codecs and driver queues.

public extension Bytes {
    static var empty: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: nil, count: 0) }
    static var emptyMutable: UnsafeMutableRawBufferPointer { UnsafeMutableRawBufferPointer(start: nil, count: 0) }

    /// Reads that yield zero outside the buffer. For fields of a record
    /// whose length was checked once up front.
    static func r8(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt8 { u8(b, o) ?? 0 }
    static func r16(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt16 { le16(b, o) ?? 0 }
    static func r32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 { le32(b, o) ?? 0 }
    static func r64(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt64 { le64(b, o) ?? 0 }
    static func r16be(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt16 { be16(b, o) ?? 0 }
    static func r32be(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 { be32(b, o) ?? 0 }

    static func w16(_ v: UInt16, _ b: UnsafeMutableRawBufferPointer, _ o: Int) { putLE(UInt64(v), width: 2, into: b, at: o) }
    static func w32(_ v: UInt32, _ b: UnsafeMutableRawBufferPointer, _ o: Int) { putLE(UInt64(v), width: 4, into: b, at: o) }
    static func w64(_ v: UInt64, _ b: UnsafeMutableRawBufferPointer, _ o: Int) { putLE(v, width: 8, into: b, at: o) }

    static func part(_ b: UnsafeRawBufferPointer, _ o: Int, _ n: Int) -> UnsafeRawBufferPointer {
        slice(b, at: o, length: n) ?? empty
    }

    static func part(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ n: Int) -> UnsafeMutableRawBufferPointer {
        fits(b.count, at: o, length: n) ? UnsafeMutableRawBufferPointer(rebasing: b[o..<(o + n)]) : emptyMutable
    }

    static func rest(_ b: UnsafeRawBufferPointer, from o: Int) -> UnsafeRawBufferPointer {
        o >= 0 && o <= b.count ? UnsafeRawBufferPointer(rebasing: b[o..<b.count]) : empty
    }

    static func frozen(_ b: UnsafeMutableRawBufferPointer, _ n: Int? = nil) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: b.baseAddress, count: max(0, min(n ?? b.count, b.count)))
    }

    /// Text in a fixed-width field that ends at the first NUL or the field end.
    static func text(_ b: UnsafeRawBufferPointer, _ o: Int, _ width: Int) -> UnsafeRawBufferPointer {
        let field = part(b, o, width)
        var n = 0
        while n < field.count && field[n] != 0 { n += 1 }
        return UnsafeRawBufferPointer(start: field.baseAddress, count: n)
    }

    static func hasSuffix(_ b: UnsafeRawBufferPointer, _ suffix: StaticString) -> Bool {
        let s = view(suffix)
        return b.count >= s.count && equal(part(b, b.count - s.count, s.count), s)
    }

    /// Rounds up to a power-of-two boundary. Nil on overflow.
    static func alignUp(_ v: UInt64, _ alignment: UInt64) -> UInt64? {
        guard alignment > 0, alignment & (alignment - 1) == 0, v <= UInt64.max - (alignment - 1) else { return nil }
        return (v + alignment - 1) & ~(alignment - 1)
    }

    static func alignUp(_ v: Int, _ alignment: Int) -> Int { (v + alignment - 1) & ~(alignment - 1) }

    /// Four ASCII characters as a little-endian magic number.
    static func tag(_ t: StaticString) -> UInt32 { r32(view(t), 0) }

    static func crc32(_ b: UnsafeRawBufferPointer) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        var i = 0
        while i < b.count {
            crc ^= UInt32(b[i])
            var k = 0
            while k < 8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1; k += 1 }
            i += 1
        }
        return ~crc
    }
}

/// Sequential reader. Reading past the end yields zeros and clears `ok`, so
/// a parser checks once at the end.
public struct ByteReader {
    public let bytes: UnsafeRawBufferPointer
    public private(set) var offset = 0
    public private(set) var ok = true
    public let bigEndian: Bool

    public init(_ bytes: UnsafeRawBufferPointer, bigEndian: Bool = false, at offset: Int = 0) {
        self.bytes = bytes
        self.bigEndian = bigEndian
        if offset >= 0 && offset <= bytes.count { self.offset = offset } else { ok = false }
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func take(_ n: Int) -> UnsafeRawBufferPointer {
        guard ok, let s = Bytes.slice(bytes, at: offset, length: n) else { ok = false; return Bytes.empty }
        offset += n
        return s
    }

    public mutating func skip(_ n: Int) { _ = take(n) }
    public mutating func fail() { ok = false }

    public mutating func value(_ width: Int) -> UInt64 {
        let s = take(min(max(width, 1), 8))
        var v: UInt64 = 0
        var i = 0
        while i < s.count {
            let shift = UInt64((bigEndian ? s.count - 1 - i : i) * 8)
            v |= UInt64(s[i]) << shift
            i += 1
        }
        return v
    }

    public mutating func u8() -> UInt8 { UInt8(truncatingIfNeeded: value(1)) }
    public mutating func u16() -> UInt16 { UInt16(truncatingIfNeeded: value(2)) }
    public mutating func u32() -> UInt32 { UInt32(truncatingIfNeeded: value(4)) }
    public mutating func u64() -> UInt64 { value(8) }
}

/// Sequential writer with the same sticky failure as `ByteReader`.
public struct ByteWriter {
    public let storage: UnsafeMutableRawBufferPointer
    public private(set) var count = 0
    public private(set) var ok = true
    public let bigEndian: Bool

    public init(_ storage: UnsafeMutableRawBufferPointer, bigEndian: Bool = false) {
        self.storage = storage
        self.bigEndian = bigEndian
    }

    public var written: UnsafeRawBufferPointer { Bytes.frozen(storage, count) }
    /// The length written, or nil when anything did not fit.
    public var result: Int? { ok ? count : nil }

    public mutating func put(_ v: UInt64, _ width: Int) {
        guard ok else { return }
        ok = bigEndian ? Bytes.putBE(v, width: width, into: storage, at: count)
                       : Bytes.putLE(v, width: width, into: storage, at: count)
        if ok { count += width }
    }

    public mutating func u8(_ v: UInt8) { put(UInt64(v), 1) }
    public mutating func u16(_ v: UInt16) { put(UInt64(v), 2) }
    public mutating func u32(_ v: UInt32) { put(UInt64(v), 4) }
    public mutating func u64(_ v: UInt64) { put(v, 8) }

    public mutating func raw(_ b: UnsafeRawBufferPointer) {
        guard ok else { return }
        ok = Bytes.copy(b, into: storage, at: count)
        if ok { count += b.count }
    }

    public mutating func zeros(_ n: Int) {
        guard ok, Bytes.fits(storage.count, at: count, length: n) else { ok = false; return }
        Bytes.wipe(Bytes.part(storage, count, n))
        count += n
    }

    public mutating func align(_ a: Int) { zeros(Bytes.alignUp(count, a) - count) }

    public func patch(_ v: UInt64, _ width: Int, at o: Int) {
        if bigEndian { Bytes.putBE(v, width: width, into: storage, at: o) }
        else { Bytes.putLE(v, width: width, into: storage, at: o) }
    }
}

/// A growable list in caller-owned storage. Copies share the storage, so
/// one owner must hold it.
public struct FixedList<Element> {
    public let storage: UnsafeMutableBufferPointer<Element>
    public private(set) var count = 0

    public init(_ storage: UnsafeMutableBufferPointer<Element>) { self.storage = storage }

    public var capacity: Int { storage.count }
    public var isFull: Bool { count >= storage.count }
    public subscript(_ i: Int) -> Element {
        get { storage[i] }
        nonmutating set { storage[i] = newValue }
    }

    public func at(_ i: Int) -> Element? { i >= 0 && i < count ? storage[i] : nil }

    @discardableResult
    public mutating func append(_ e: Element) -> Bool {
        guard count < storage.count else { return false }
        storage.baseAddress!.advanced(by: count).initialize(to: e)
        count += 1
        return true
    }

    /// Removes by moving the last element into the hole.
    public mutating func swapRemove(_ i: Int) {
        guard i >= 0 && i < count else { return }
        storage[i] = storage[count - 1]
        count -= 1
    }

    public mutating func remove(at i: Int) {
        guard i >= 0 && i < count else { return }
        var k = i
        while k + 1 < count { storage[k] = storage[k + 1]; k += 1 }
        count -= 1
    }

    public mutating func removeAll() { count = 0 }

    public func firstIndex(_ match: (Element) -> Bool) -> Int? {
        var i = 0
        while i < count { if match(storage[i]) { return i }; i += 1 }
        return nil
    }
}

/// First-in first-out queue in caller-owned storage.
public struct FixedQueue<Element> {
    private let storage: UnsafeMutableBufferPointer<Element>
    private var head = 0
    public private(set) var count = 0

    public init(_ storage: UnsafeMutableBufferPointer<Element>) { self.storage = storage }

    public var capacity: Int { storage.count }
    public var isFull: Bool { count >= storage.count }

    public mutating func push(_ e: Element) -> Bool {
        guard count < storage.count else { return false }
        storage.baseAddress!.advanced(by: (head + count) % storage.count).initialize(to: e)
        count += 1
        return true
    }

    public func peek(_ i: Int = 0) -> Element? {
        i >= 0 && i < count ? storage[(head + i) % storage.count] : nil
    }

    public mutating func pop() -> Element? {
        guard count > 0 else { return nil }
        let e = storage[head]
        head = (head + 1) % storage.count
        count -= 1
        return e
    }

    public mutating func removeAll() { head = 0; count = 0 }
}

/// Carves typed tables out of one block of memory.
public struct StorageArena {
    private let block: UnsafeMutableRawBufferPointer
    public private(set) var used = 0
    public private(set) var exhausted = false

    public init(_ block: UnsafeMutableRawBufferPointer) { self.block = block }

    public mutating func bytes(_ n: Int, alignment: Int = 16) -> UnsafeMutableRawBufferPointer {
        let base = Int(bitPattern: block.baseAddress)
        let start = Bytes.alignUp(base + used, alignment) - base
        guard n >= 0, Bytes.fits(block.count, at: start, length: n) else { exhausted = true; return Bytes.emptyMutable }
        used = start + n
        let out = Bytes.part(block, start, n)
        Bytes.wipe(out)
        return out
    }

    /// Storage for trivially copyable elements. Empty when the block is full.
    public mutating func table<T>(_: T.Type, _ n: Int) -> UnsafeMutableBufferPointer<T> {
        let stride = MemoryLayout<T>.stride
        let raw = bytes(stride * n, alignment: max(16, MemoryLayout<T>.alignment))
        guard raw.count == stride * n, let p = raw.baseAddress else {
            return UnsafeMutableBufferPointer(start: nil, count: 0)
        }
        return UnsafeMutableBufferPointer(start: p.bindMemory(to: T.self, capacity: n), count: n)
    }
}

/// Producer and consumer positions of a hardware ring. One slot stays free
/// so that equal positions always mean empty.
public struct RingCursor: Equatable {
    public let capacity: Int
    public private(set) var head = 0
    public private(set) var tail = 0

    public init?(capacity: Int) {
        guard capacity >= 2 else { return nil }
        self.capacity = capacity
    }

    public var used: Int { head >= tail ? head - tail : capacity - tail + head }
    public var free: Int { capacity - 1 - used }

    /// Claims `n` slots and returns the first.
    public mutating func produce(_ n: Int = 1) -> Int? {
        guard n > 0, n <= free else { return nil }
        let at = head
        head = (head + n) % capacity
        return at
    }

    public mutating func consume(_ n: Int = 1) -> Int? {
        guard n > 0, n <= used else { return nil }
        let at = tail
        tail = (tail + n) % capacity
        return at
    }

    /// Adopts a position read from hardware. A position that would move
    /// backwards or past the other side is refused.
    public mutating func observeTail(_ t: Int) -> Bool {
        guard t >= 0, t < capacity else { return false }
        let moved = t >= tail ? t - tail : capacity - tail + t
        guard moved <= used else { return false }
        tail = t
        return true
    }

    public mutating func observeHead(_ h: Int) -> Bool {
        guard h >= 0, h < capacity else { return false }
        let moved = h >= head ? h - head : capacity - head + h
        guard moved <= free else { return false }
        head = h
        return true
    }
}

/// Monotonic completion timeline for one queue. Fences complete in order.
public struct FenceTimeline: Equatable {
    public private(set) var issued: UInt64 = 0
    public private(set) var completed: UInt64 = 0

    public init() {}

    public var pending: UInt64 { issued - completed }
    public mutating func issue() -> UInt64 { issued += 1; return issued }
    public func isComplete(_ fence: UInt64) -> Bool { fence <= completed }

    /// Records progress. Values never issued or already passed are refused.
    @discardableResult
    public mutating func signal(_ fence: UInt64) -> Bool {
        guard fence > completed, fence <= issued else { return false }
        completed = fence
        return true
    }

    /// Progress from a 32-bit hardware counter that wraps.
    @discardableResult
    public mutating func signal(wrapping value: UInt32) -> Bool {
        let delta = UInt64(value &- UInt32(truncatingIfNeeded: completed))
        return delta > 0 && delta <= pending && signal(completed + delta)
    }

    /// Abandons outstanding work, as after a reset.
    public mutating func abandon() { completed = issued }
}

/// A set of up to 64 small identifiers, such as CPUs or buffers.
public struct BitSet64: Equatable {
    public var bits: UInt64
    public init(_ bits: UInt64 = 0) { self.bits = bits }
    public var count: Int { bits.nonzeroBitCount }
    public var isEmpty: Bool { bits == 0 }
    public func contains(_ i: Int) -> Bool { i >= 0 && i < 64 && bits & (1 << UInt64(i)) != 0 }
    public mutating func insert(_ i: Int) { if i >= 0 && i < 64 { bits |= 1 << UInt64(i) } }
    public mutating func remove(_ i: Int) { if i >= 0 && i < 64 { bits &= ~(1 << UInt64(i)) } }
    public var first: Int? { bits == 0 ? nil : bits.trailingZeroBitCount }
    /// Claims the lowest free identifier below `limit`.
    public mutating func claim(below limit: Int = 64) -> Int? {
        let i = (~bits).trailingZeroBitCount
        guard i < min(limit, 64) else { return nil }
        insert(i)
        return i
    }
}

public extension RegisterAccess {
    mutating func modify32(_ offset: UInt64, clear: UInt32 = 0, set: UInt32 = 0) {
        let v = read32(offset)
        write32((v & ~clear) | set, offset)
    }

    mutating func read64(_ offset: UInt64) -> UInt64 {
        let low = UInt64(read32(offset))
        return low | UInt64(read32(offset + 4)) << 32
    }

    mutating func write64(_ value: UInt64, _ offset: UInt64) {
        write32(UInt32(truncatingIfNeeded: value), offset)
        write32(UInt32(truncatingIfNeeded: value >> 32), offset + 4)
    }

    /// Bounded poll on a register. Returns the last value read on success.
    mutating func poll32(_ offset: UInt64, mask: UInt32, equals expected: UInt32, attempts: Int = 100_000) -> UInt32? {
        var i = 0
        while i < attempts {
            let v = read32(offset)
            if v & mask == expected { return v }
            relax()
            i += 1
        }
        return nil
    }
}

public extension DriverClock {
    mutating func delay(microseconds: UInt64) { _ = wait(microseconds: microseconds) { false } }
}

public extension DriverStatus {
    var label: StaticString {
        switch self {
        case .success: return "ok"
        case .unsupported: return "unsupported"
        case .invalidArgument: return "invalid"
        case .notReady: return "not-ready"
        case .busy: return "busy"
        case .timedOut: return "timeout"
        case .denied: return "denied"
        case .exhausted: return "exhausted"
        case .fault: return "fault"
        }
    }
}

public extension TextWriter {
    mutating func kv(_ key: StaticString, _ v: UInt64) { byte(32); text(key); byte(61); decimal(v) }
    mutating func kv(_ key: StaticString, _ v: Int) { kv(key, UInt64(max(v, 0))) }
    mutating func kv(_ key: StaticString, hex v: UInt64) { byte(32); text(key); byte(61); hex(v) }
    mutating func kv(_ key: StaticString, _ v: StaticString) { byte(32); text(key); byte(61); text(v) }
    mutating func kv(_ key: StaticString, bytes v: UnsafeRawBufferPointer) { byte(32); text(key); byte(61); sanitized(v) }
    mutating func signed(_ v: Int64) {
        if v < 0 { byte(45) }
        decimal(v.magnitude)
    }
    mutating func dump(_ b: UnsafeRawBufferPointer) {
        var i = 0
        while i < b.count { hexDigits(UInt64(b[i]), digits: 2); i += 1 }
    }
}

/// A point-to-point message channel to firmware or a coprocessor.
public protocol MessageChannel {
    mutating func send(_ message: UnsafeRawBufferPointer) -> DriverStatus
    /// The length of the next message, or nil when none is waiting.
    mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int?
}

public extension Bytes {
    /// Single-access 32-bit reads and writes for words shared with another
    /// processor, where a byte-wise access could tear.
    static func shared32(_ b: UnsafeMutableRawBufferPointer, _ o: Int) -> UInt32 {
        guard fits(b.count, at: o, length: 4), let p = b.baseAddress else { return 0 }
        guard Int(bitPattern: p) &+ o & 3 == 0 else { return r32(frozen(b), o) }
        return UInt32(littleEndian: p.load(fromByteOffset: o, as: UInt32.self))
    }

    static func setShared32(_ v: UInt32, _ b: UnsafeMutableRawBufferPointer, _ o: Int) {
        guard fits(b.count, at: o, length: 4), let p = b.baseAddress else { return }
        guard Int(bitPattern: p) &+ o & 3 == 0 else { w32(v, b, o); return }
        p.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt32.self)
    }

    /// Copies `n` bytes out of a wrapping byte ring.
    static func ringRead(_ ring: UnsafeRawBufferPointer, at start: Int, into out: UnsafeMutableRawBufferPointer, _ n: Int) {
        guard ring.count > 0, n >= 0, n <= out.count, n <= ring.count, start >= 0 else { return }
        let s = start % ring.count, first = min(n, ring.count - s)
        copy(part(ring, s, first), into: out)
        copy(part(ring, 0, n - first), into: out, at: first)
    }

    static func ringWrite(_ data: UnsafeRawBufferPointer, into ring: UnsafeMutableRawBufferPointer, at start: Int) {
        guard ring.count > 0, data.count <= ring.count, start >= 0 else { return }
        let s = start % ring.count, first = min(data.count, ring.count - s)
        copy(part(data, 0, first), into: ring, at: s)
        copy(rest(data, from: first), into: ring)
    }
}

/// A link that carries several numbered channels.
public protocol MessageChannelHost {
    mutating func send(_ channel: UInt16, _ message: UnsafeRawBufferPointer) -> DriverStatus
    mutating func receive(_ channel: UInt16, into buffer: UnsafeMutableRawBufferPointer) -> Int?
}

/// One channel of a host that lives at a stable address, so several
/// channels can share the same link state.
public struct HostedChannel<Host: MessageChannelHost>: MessageChannel {
    public let host: UnsafeMutablePointer<Host>
    public let id: UInt16
    public init(host: UnsafeMutablePointer<Host>, id: UInt16) { self.host = host; self.id = id }
    public mutating func send(_ message: UnsafeRawBufferPointer) -> DriverStatus { host.pointee.send(id, message) }
    public mutating func receive(into buffer: UnsafeMutableRawBufferPointer) -> Int? { host.pointee.receive(id, into: buffer) }
}

public extension MessageChannel {
    /// Sends a request, retrying while the link is busy, and waits for the
    /// first reply `accept` claims. Other messages go to `other`.
    mutating func transact<Clock: DriverClock>(
        _ request: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer, clock: inout Clock,
        microseconds: UInt64 = 1_000_000, other: (UnsafeRawBufferPointer) -> Void = { _ in },
        accept: (UnsafeRawBufferPointer) -> Bool
    ) -> Int? {
        var me = self
        defer { self = me }
        var sent = DriverStatus.busy
        // A drained message would overwrite a request kept in `out`.
        let r = UInt(bitPattern: request.baseAddress), o = UInt(bitPattern: out.baseAddress)
        let shared = request.count > 0 && out.count > 0
            && r < o &+ UInt(out.count) && o < r &+ UInt(request.count)
        let keep = shared && request.count <= 1024
        withUnsafeTemporaryAllocation(byteCount: keep ? 1024 : 0, alignment: 8) { saved in
            if keep { Bytes.copy(request, into: saved) }
            let pending = keep ? Bytes.frozen(saved, request.count) : request
            _ = clock.wait(microseconds: microseconds) {
                sent = me.send(pending)
                if sent == .busy {
                    // Draining lets the link hand out credit.
                    if !shared || keep, let n = me.receive(into: out) { other(Bytes.frozen(out, n)) }
                    return false
                }
                return true
            }
        }
        guard sent == .success else { return nil }
        var got: Int?
        _ = clock.wait(microseconds: microseconds) {
            guard let n = me.receive(into: out), n <= out.count else { return false }
            if accept(Bytes.frozen(out, n)) { got = n; return true }
            other(Bytes.frozen(out, n))
            return false
        }
        return got
    }
}
