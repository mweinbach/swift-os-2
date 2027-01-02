/// How `AdrenoCommands` moves memory. `AdrenoGPU.selfTest` finds the
/// fastest one the running firmware carries out.
public enum AdrenoCopyMethod: UInt8 {
    /// One block copy packet per 64 KiB.
    case block
    /// Block copies of at most 64 bytes.
    case short
    /// One move packet per word.
    case words
    /// No copies. Fills carry every word inline.
    case inline

    public var label: StaticString {
        switch self {
        case .block: "block"
        case .short: "short"
        case .words: "words"
        case .inline: "inline"
        }
    }
    var next: AdrenoCopyMethod? { AdrenoCopyMethod(rawValue: rawValue + 1) }
}

/// Builds an indirect buffer of work the 8xx command processor performs
/// without shaders. Addresses are device addresses in the submitting
/// context. The first failure sticks in `ok` and later calls do nothing.
public struct AdrenoCommands {
    let storage: UnsafeMutableBufferPointer<UInt32>
    public private(set) var count = 0
    public private(set) var ok = true
    var pending = false
    public let method: AdrenoCopyMethod

    /// Ticks per second of the counter `timestamp` records.
    public static let ticksPerSecond: UInt64 = 19_200_000
    static let chunk = 0x1000
    static let seed = 64
    static let copyChunk = 0x4000

    public init(_ storage: UnsafeMutableBufferPointer<UInt32>, method: AdrenoCopyMethod = .block) {
        self.storage = storage
        self.method = method
        // Both threads see the buffer; only the render thread runs this work.
        packet(PM4.threadControl, 1)
        put(AdrenoX285.render)
    }

    public init?(_ memory: UnsafeMutableRawBufferPointer, method: AdrenoCopyMethod = .block) {
        guard let p = memory.baseAddress, Int(bitPattern: p) & 3 == 0, memory.count >= 8 else { return nil }
        self.init(UnsafeMutableBufferPointer(start: p.bindMemory(to: UInt32.self, capacity: memory.count / 4), count: memory.count / 4), method: method)
    }

    public var words: UnsafeBufferPointer<UInt32> { UnsafeBufferPointer(start: storage.baseAddress, count: count) }
    public var byteCount: UInt32 { UInt32(count * 4) }

    private mutating func room(_ n: Int) -> Bool {
        if ok && n <= storage.count - count && count + n < 0x10_0000 { return true }
        ok = false
        return false
    }
    private mutating func put(_ v: UInt32) { if ok { storage[count] = v; count += 1 } }
    private mutating func put(address a: UInt64) { put(UInt32(truncatingIfNeeded: a)); put(UInt32(truncatingIfNeeded: a >> 32)) }
    private mutating func packet(_ op: UInt8, _ n: Int) {
        guard room(n + 1), let h = PM4.commandHeader(op, count: UInt32(n)) else { ok = false; return }
        put(h)
    }
    private mutating func check(_ a: UInt64, _ words: Int) -> Bool {
        guard words > 0, words < 1 << 28, a & 3 == 0, a < 1 << 48 else { ok = false; return false }
        return ok
    }

    public mutating func write(_ address: UInt64, _ value: UInt32) {
        guard check(address, 1) else { return }
        packet(PM4.memoryWrite, 3)
        put(address: address); put(value)
        pending = true
    }

    public mutating func write(_ address: UInt64, _ values: UnsafeBufferPointer<UInt32>) {
        guard check(address, values.count) else { return }
        var done = 0
        while done < values.count && ok {
            let n = min(Self.chunk, values.count - done)
            packet(PM4.memoryWrite, n + 2)
            put(address: address + UInt64(done) * 4)
            var i = 0
            while i < n { put(values[done + i]); i += 1 }
            done += n
        }
        pending = true
    }

    /// Fills `words` words. A short inline run seeds the start and copies
    /// double it, so the command size grows with the logarithm of the fill.
    public mutating func fill(_ address: UInt64, _ value: UInt32, words: Int) {
        guard check(address, words) else { return }
        let inline = method == .words || method == .inline ? words : min(words, Self.seed)
        var done = 0
        while done < inline && ok {
            let n = min(Self.chunk, inline - done)
            packet(PM4.memoryWrite, n + 2)
            put(address: address + UInt64(done) * 4)
            var i = 0
            while i < n { put(value); i += 1 }
            done += n
        }
        pending = true
        while done < words && ok {
            let n = min(done, words - done)
            copy(from: address, to: address + UInt64(done) * 4, words: n)
            done += n
        }
    }

    /// Copies non-overlapping ranges.
    public mutating func copy(from source: UInt64, to destination: UInt64, words: Int) {
        guard check(source, words), check(destination, words) else { return }
        let n = UInt64(words) * 4
        guard source + n <= destination || destination + n <= source, method != .inline else { ok = false; return }
        // The copy reads ahead of earlier writes and through the GPU cache.
        barrier()
        packet(PM4.eventWrite, 1)
        put(PM4.event7(PM4.eventInvalidate))
        packet(PM4.waitForIdle, 0)
        packet(PM4.waitForEngine, 0)
        var done = 0
        while done < words && ok {
            let s = source + UInt64(done) * 4, t = destination + UInt64(done) * 4
            if method == .words {
                packet(PM4.memoryMove, 5)
                put(1 << 30); put(address: t); put(address: s)
                done += 1
                continue
            }
            let k = min(method == .short ? 16 : Self.copyChunk, words - done)
            packet(PM4.memoryCopy, 5)
            put(UInt32(k)); put(address: s); put(address: t)
            done += k
        }
        packet(PM4.waitForIdle, 0)
        pending = true
    }

    /// Stores the 64-bit always-on counter once earlier work has landed.
    public mutating func timestamp(_ address: UInt64) {
        guard check(address, 2), address & 7 == 0, let r = PM4.registerRead(AdrenoReg.alwaysOn, words: 2, wide: true) else {
            ok = false; return
        }
        barrier()
        packet(PM4.waitForEngine, 0)
        packet(PM4.registerToMemory, 3)
        put(r); put(address: address)
        pending = true
    }

    /// Waits until earlier writes reach memory.
    public mutating func barrier() {
        guard pending else { return }
        packet(PM4.waitMemoryWrites, 0)
        pending = false
    }

    /// Closes the buffer and returns its length in bytes.
    public mutating func finish() -> UInt32? {
        barrier()
        packet(PM4.threadControl, 1)
        put(3)
        return ok ? byteCount : nil
    }
}

/// Staging helper for the kernel ring. Failure is sticky.
struct AdrenoEmitter {
    var ring: PM4Ring
    var ok = true

    static func lo(_ a: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: a) }
    static func hi(_ a: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: a >> 32) }

    mutating func emit<T>(_ op: UInt8, _ body: T) {
        var t = body
        let r = withUnsafeBytes(of: &t) { ring.emit(op, $0.bindMemory(to: UInt32.self)) }
        ok = ok && r
    }
    mutating func register(_ r: UInt32, _ v: UInt32) { let k = ring.writeRegister(r, v); ok = ok && k }
    mutating func thread(_ t: UInt32, sync: Bool = false) { emit(PM4.threadControl, t | (sync ? 1 << 31 : 0)) }
    mutating func event(_ e: UInt8) { emit(PM4.eventWrite, PM4.event7(e)) }
    mutating func signal(_ a: UInt64, _ v: UInt32, interrupt: Bool) {
        emit(PM4.eventWrite, (PM4.event7(PM4.eventClean, write: true, interrupt: interrupt), Self.lo(a), Self.hi(a), v))
    }
    mutating func waitFor(_ a: UInt64, _ v: UInt32) { emit(PM4.waitTimestamp, (UInt32(0), Self.lo(a), Self.hi(a), v)) }
    mutating func indirect(_ a: UInt64, _ n: UInt32) { let k = ring.indirect(a, words: n); ok = ok && k }
}
