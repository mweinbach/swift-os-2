public struct AdrenoIdentity: Equatable {
    public var chipID: UInt32

    public init(chipID: UInt32) { self.chipID = chipID }

    /// Parses `qcom,adreno-XXXXXXXX`.
    public init?(compatible: UnsafeRawBufferPointer) {
        let prefix = Bytes.view("qcom,adreno-")
        guard Bytes.hasPrefix(compatible, "qcom,adreno-"), compatible.count == prefix.count + 8 else { return nil }
        var v: UInt32 = 0
        var i = prefix.count
        while i < compatible.count {
            let c = compatible[i]
            let d: UInt8
            switch c {
            case 48...57: d = c - 48
            case 97...102: d = c - 87
            case 65...70: d = c - 55
            default: return nil
            }
            v = v << 4 | UInt32(d)
            i += 1
        }
        chipID = v
    }

    public var generation: UInt8 {
        let core = UInt8(chipID >> 24)
        switch core {
        case 0x43: return 7
        case 0x44: return 8
        // Adreno 702 and 704 are numbered 7xx but are 6xx designs.
        case 0x07 where chipID >> 16 == 0x0700: return 6
        default: return core
        }
    }

    /// Revision within the 8xx family, or 0 for other families.
    public var revision8: UInt8 {
        guard generation == 8 else { return 0 }
        return chipID == 0x4405_0001 || chipID == 0x4401_0000 ? 1 : 2
    }
}

/// Command processor packets used by Adreno 5xx and later.
public enum PM4 {
    public static let nop: UInt8 = 0x10
    public static let waitMemoryWrites: UInt8 = 0x12
    public static let waitForIdle: UInt8 = 0x26
    public static let waitRegisterMemory: UInt8 = 0x3c
    public static let memoryWrite: UInt8 = 0x3d
    public static let indirectBuffer: UInt8 = 0x3f
    public static let eventWrite: UInt8 = 0x46
    public static let meInit: UInt8 = 0x48
    public static let waitForEngine: UInt8 = 0x13
    public static let registerToMemory: UInt8 = 0x3e
    public static let tableUpdate: UInt8 = 0x53
    public static let setMarker: UInt8 = 0x65
    public static let setSecureMode: UInt8 = 0x66
    public static let memoryMove: UInt8 = 0x73
    public static let memoryCopy: UInt8 = 0x75
    // 7xx and later.
    public static let waitTimestamp: UInt8 = 0x14
    public static let threadControl: UInt8 = 0x17
    public static let resetContextState: UInt8 = 0x1f

    /// Events for `event7`. 6xx numbers them differently: 0x31 invalidates
    /// there and cleans on 7xx and later.
    public static let eventInvalidateDepth: UInt8 = 0x18
    public static let eventInvalidateColor: UInt8 = 0x19
    public static let eventFlushDepthReject: UInt8 = 0x26
    public static let eventClean: UInt8 = 0x31
    public static let eventFlush: UInt8 = 0x32
    public static let eventInvalidate: UInt8 = 0x33

    /// First word of an event packet on 7xx and later. Writing the payload
    /// that follows the address needs `write`.
    public static func event7(_ event: UInt8, write: Bool = false, interrupt: Bool = false) -> UInt32 {
        UInt32(event) | (write ? 1 << 27 : 0) | (interrupt ? 1 << 31 : 0)
    }

    /// First word of a register-to-memory packet.
    public static func registerRead(_ register: UInt32, words: UInt32, wide: Bool) -> UInt32? {
        guard register < 0x40000, words > 0, words < 0x1000 else { return nil }
        return register | words << 18 | (wide ? 1 << 30 : 0)
    }

    static func parity(_ v: UInt32) -> UInt32 { v.nonzeroBitCount & 1 == 0 ? 1 : 0 }

    public static func registerHeader(_ register: UInt32, count: UInt32) -> UInt32? {
        guard count > 0, count < 0x80, register < 0x40000 else { return nil }
        return 0x4000_0000 | count | parity(count) << 7 | register << 8 | parity(register) << 27
    }

    public static func commandHeader(_ op: UInt8, count: UInt32) -> UInt32? {
        guard op < 0x80, count < 0x4000 else { return nil }
        return 0x7000_0000 | count | parity(count) << 15 | UInt32(op) << 16 | parity(UInt32(op)) << 23
    }

    public struct Packet: Equatable {
        public var isRegister: Bool
        public var target: UInt32
        public var count: Int
    }

    public static func decode(_ h: UInt32) -> Packet? {
        switch h >> 28 {
        case 4:
            let count = h & 0x7f, reg = (h >> 8) & 0x3ffff
            return registerHeader(reg, count: count) == h ? Packet(isRegister: true, target: reg, count: Int(count)) : nil
        case 7:
            let count = h & 0x3fff, op = (h >> 16) & 0x7f
            return commandHeader(UInt8(op), count: count) == h ? Packet(isRegister: false, target: op, count: Int(count)) : nil
        default: return nil
        }
    }

    /// True when the stream is a whole number of well-formed packets.
    public static func validate(_ words: UnsafeBufferPointer<UInt32>, allowRegisters: Bool = true) -> Bool {
        var i = 0
        while i < words.count {
            guard let p = decode(words[i]), allowRegisters || !p.isRegister, p.count <= words.count - i - 1 else { return false }
            i += 1 + p.count
        }
        return true
    }
}

/// Kernel command ring. Writes are staged and become visible together.
public struct PM4Ring {
    let words: UnsafeMutableBufferPointer<UInt32>
    public private(set) var cursor: RingCursor
    private var staged: RingCursor

    public init?(words: UnsafeMutableBufferPointer<UInt32>) {
        guard words.count >= 64, words.count & (words.count - 1) == 0, let c = RingCursor(capacity: words.count) else { return nil }
        self.words = words
        cursor = c
        staged = c
    }

    public var writePointer: UInt32 { UInt32(cursor.head) }

    private mutating func put(_ w: UInt32) { if let i = staged.produce() { words[i] = w } }

    public mutating func emit(_ op: UInt8, _ body: UnsafeBufferPointer<UInt32>) -> Bool {
        guard body.count < 0x4000, let h = PM4.commandHeader(op, count: UInt32(body.count)), staged.free > body.count else { return false }
        put(h)
        var i = 0
        while i < body.count { put(body[i]); i += 1 }
        return true
    }

    private mutating func emit3(_ op: UInt8, _ a: UInt32, _ b: UInt32, _ c: UInt32) -> Bool {
        var t = (a, b, c)
        return withUnsafeBytes(of: &t) { emit(op, $0.bindMemory(to: UInt32.self)) }
    }

    public mutating func indirect(_ address: UInt64, words n: UInt32) -> Bool {
        guard n > 0, n < 0x10_0000, address & 3 == 0 else { return false }
        return emit3(PM4.indirectBuffer, UInt32(truncatingIfNeeded: address), UInt32(address >> 32), n)
    }

    public mutating func writeMemory(_ address: UInt64, _ value: UInt32) -> Bool {
        guard address & 3 == 0 else { return false }
        return emit3(PM4.memoryWrite, UInt32(truncatingIfNeeded: address), UInt32(address >> 32), value)
    }

    public mutating func writeRegister(_ register: UInt32, _ value: UInt32) -> Bool {
        guard let h = PM4.registerHeader(register, count: 1), staged.free >= 2 else { return false }
        put(h); put(value)
        return true
    }

    /// Words that can still be staged.
    public var space: Int { staged.free }

    /// Forgets all contents, for an engine that restarts at index 0.
    public mutating func reset() {
        if let c = RingCursor(capacity: words.count) { cursor = c; staged = c }
    }

    public mutating func waitIdle() -> Bool { emit(PM4.waitForIdle, UnsafeBufferPointer(start: nil, count: 0)) }

    /// Publishes staged packets and returns the new write pointer.
    public mutating func commit() -> UInt32 { cursor = staged; return writePointer }
    public mutating func discard() { staged = cursor }

    public mutating func retire(readPointer: UInt32) -> Bool {
        guard cursor.observeTail(Int(readPointer)) else { return false }
        _ = staged.observeTail(Int(readPointer))
        return true
    }
}

/// Block container for Adreno graphics management unit firmware.
public enum GMUFirmware {
    public struct Block {
        public var address: UInt32
        public var type: UInt32
        public var value: UInt32
        public var data: UnsafeRawBufferPointer

        /// Bytes of backing memory an empty block asks for at `address`.
        public var reservation: UInt32? { data.count == 0 && (type == 1 || type == 7) && value > 0 ? value : nil }
        /// Reserved memory whose contents must survive power collapse.
        public var persistent: Bool { reservation != nil && type == 7 }
    }

    public static func forEach(_ image: UnsafeRawBufferPointer, _ body: (Block) -> Void) -> Bool {
        guard image.count >= 16 else { return false }
        var o = 0
        while o < image.count {
            guard Bytes.fits(image.count, at: o, length: 16) else { return false }
            let size = Int(Bytes.r32(image, o + 4))
            let addr = Bytes.r32(image, o)
            guard size % 4 == 0, let d = Bytes.slice(image, at: o + 16, length: size),
                  UInt64(addr) + UInt64(size) <= 1 << 32 else { return false }
            let block = Block(address: addr, type: Bytes.r32(image, o + 8), value: Bytes.r32(image, o + 12), data: d)
            if let r = block.reservation, UInt64(addr) + UInt64(r) > 1 << 32 { return false }
            body(block)
            o += 16 + size
        }
        return true
    }
}

/// Host firmware interface queue shared with the management unit.
public struct HFIQueue {
    let words: UnsafeMutableBufferPointer<UInt32>
    public private(set) var cursor: RingCursor
    var sequence: UInt32 = 0

    public init?(words: UnsafeMutableBufferPointer<UInt32>) {
        guard words.count >= 16, words.count % 4 == 0, let c = RingCursor(capacity: words.count) else { return nil }
        self.words = words
        cursor = c
    }

    public static func header(id: UInt8, words: Int, type: UInt8 = 0, sequence: UInt32) -> UInt32 {
        (sequence & 0xfff) << 20 | UInt32(type & 0xf) << 16 | UInt32(words & 0xff) << 8 | UInt32(id)
    }

    /// Queues a message padded to four words. Returns its sequence number.
    public mutating func send(id: UInt8, _ body: UnsafeBufferPointer<UInt32>) -> UInt32? {
        let n = body.count + 1
        let padded = Bytes.alignUp(n, 4)
        guard n <= 255, let at = cursor.produce(padded) else { return nil }
        sequence = (sequence + 1) % 0xfff
        var i = 0
        while i < padded {
            words[(at + i) % words.count] = i == 0 ? Self.header(id: id, words: n, sequence: sequence)
                : i < n ? body[i - 1] : 0xfafa_fafa
            i += 1
        }
        return sequence
    }

    /// Restarts at index 0. Sequence numbers carry on.
    public mutating func reset() { if let c = RingCursor(capacity: words.count) { cursor = c } }

    /// Frees the space a consumer has read up to `readIndex`.
    public mutating func retire(readIndex: Int) -> Bool { cursor.observeTail(readIndex) }

    /// Reads one message, header included.
    public mutating func receive(writeIndex: Int, into out: UnsafeMutableBufferPointer<UInt32>) -> Int? {
        guard cursor.observeHead(writeIndex), cursor.used > 0 else { return nil }
        let n = Int((words[cursor.tail] >> 8) & 0xff)
        let padded = Bytes.alignUp(n, 4)
        guard n > 0, n <= out.count, let at = cursor.consume(padded) else { return nil }
        var i = 0
        while i < n { out[i] = words[(at + i) % words.count]; i += 1 }
        return n
    }
}
