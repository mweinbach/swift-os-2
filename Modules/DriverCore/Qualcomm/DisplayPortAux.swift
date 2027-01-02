/// The AUX channel and hot-plug detector of a Qualcomm DisplayPort controller.
public struct DisplayPortAuxEngine<R: RegisterAccess, C: DriverClock>: DisplayPortAux {
    var ahb: R, aux: R
    var clock: C
    public internal(set) var isOpen = false
    /// Raw interrupt status of the last failed transaction.
    public private(set) var lastError: UInt32 = 0
    public private(set) var retries: UInt32 = 0

    // Done, bad address, timeout, NACK, short count, I2C NACK, I2C defer, PHY error.
    static var events: UInt32 { 0x0824_9248 }

    public init?(ahb: R, aux: R, clock: C) {
        guard ahb.apertureByteCount >= 0x28, aux.apertureByteCount >= 0xc0 else { return nil }
        self.ahb = ahb; self.aux = aux; self.clock = clock
    }

    mutating func open() {
        aux.write32(0xffff, 0x3c); aux.write32(0xffff, 0x40)
        aux.modify32(0x30, set: 1)
        aux.modify32(0x18, set: 0x1_0000)
        aux.write32(1, 0)
        isOpen = true
    }

    mutating func close() {
        aux.write32(0, 0)
        aux.modify32(0x18, clear: 0x1_0000)
        aux.modify32(0x30, clear: 1)
        isOpen = false
    }

    /// Uses the channel firmware left enabled, without resetting anything.
    public mutating func adopt() -> DriverStatus {
        let v = ahb.read32(0)
        guard v != 0 && v != 0xffff_ffff else { lastError = v; return .notReady }
        let c = aux.read32(0x30)
        guard c & 3 == 1 else { lastError = c; return .notReady }
        isOpen = true
        return .success
    }

    public mutating func isConnected() -> Bool { isOpen && aux.read32(4) & 0x4000_0000 != 0 }

    public mutating func waitForConnection(microseconds: UInt64) -> Bool {
        guard isOpen else { return false }
        var a = aux
        let ok = clock.wait(microseconds: microseconds) { a.read32(4) & 0x4000_0000 != 0 }
        aux = a
        return ok
    }

    /// Consumes latched hot-plug events: 1 plug, 2 attention, 4 replug, 8 unplug.
    public mutating func takeEvents() -> UInt32 {
        guard isOpen else { return 0 }
        let e = aux.read32(4) & 0xf
        if e != 0 { aux.write32(e, 8) }
        return e
    }

    mutating func push(_ b: UInt8, first: Bool = false) { aux.write32(UInt32(b) << 8 | (first ? 0x8000_0000 : 0), 0x34) }

    mutating func clearErrors() {
        _ = aux.read32(0xbc)
        aux.write32(0x1f, 0x4c); aux.write32(0x9f, 0x4c); aux.write32(0, 0x4c)
    }

    /// One transaction. `flags` is zero for native DPCD or the I2C control bits.
    mutating func once(_ address: UInt32, _ n: Int, flags: UInt32, out: UnsafeRawBufferPointer?, into: UnsafeMutableRawBufferPointer?) -> DriverStatus {
        push(UInt8(address >> 16 & 0xf) | (into != nil ? 0x10 : 0), first: true)
        push(UInt8(truncatingIfNeeded: address >> 8)); push(UInt8(truncatingIfNeeded: address)); push(UInt8(n - 1))
        if let out { var i = 0; while i < n { push(out[i]); i += 1 } }
        aux.write32(0, 0x38)
        clearErrors()
        let saved = ahb.read32(0x20) & 0x2492_4924, ev = Self.events
        ahb.write32(ev << 1 | ev << 2 | saved, 0x20)
        aux.write32(flags | 0x200, 0x38)
        var a = ahb, seen: UInt32 = 0
        let done = clock.wait(microseconds: 50_000) { seen = a.read32(0x20) & ev; return seen != 0 }
        a.write32(seen << 1 | saved, 0x20)
        ahb = a
        guard done else {
            lastError = 0
            aux.modify32(0x30, set: 2); clock.delay(microseconds: 1000); aux.modify32(0x30, clear: 2)
            return .timedOut
        }
        if seen & ~UInt32(8 | 0x8000) != 0 {
            lastError = seen
            if seen & 0x0800_0000 != 0 { clearErrors(); return .fault }
            if seen & 0x200 != 0 { return .timedOut }
            if seen & 0x20_0000 != 0 && seen & 8 == 0 { return .busy }
            return .denied
        }
        if let into {
            aux.modify32(0x38, clear: 0x200)
            aux.write32(0x8000_0001, 0x34)
            _ = aux.read32(0x34)
            var i = 0
            while i < n {
                let d = aux.read32(0x34)
                guard Int(d >> 16 & 0xff) == i else { lastError = d; return .fault }
                into[i] = UInt8(truncatingIfNeeded: d >> 8)
                i += 1
            }
        }
        return .success
    }

    mutating func transfer(_ address: UInt32, _ n: Int, flags: UInt32 = 0, out: UnsafeRawBufferPointer? = nil,
                           into: UnsafeMutableRawBufferPointer? = nil) -> DriverStatus {
        guard isOpen else { return .notReady }
        var s = DriverStatus.fault, tries = 0, defers = 0
        while tries < 5 && defers < 16 {
            s = once(address, n, flags: flags, out: out, into: into)
            if s == .success { return s }
            retries &+= 1
            if s == .busy { defers += 1 } else { tries += 1 }
            clock.delay(microseconds: 500)
        }
        return s
    }

    public mutating func read(_ address: UInt32, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard out.count > 0, address < 0x10_0000, out.count <= 0x10_0000 - Int(address) else { return .invalidArgument }
        var o = 0
        while o < out.count {
            let n = min(16, out.count - o)
            let s = transfer(address + UInt32(o), n, into: Bytes.part(out, o, n))
            if s != .success { return s }
            o += n
        }
        return .success
    }

    public mutating func write(_ address: UInt32, _ data: UnsafeRawBufferPointer) -> DriverStatus {
        guard data.count > 0, address < 0x10_0000, data.count <= 0x10_0000 - Int(address) else { return .invalidArgument }
        var o = 0
        while o < data.count {
            let n = min(16, data.count - o)
            let s = transfer(address + UInt32(o), n, out: Bytes.part(data, o, n))
            if s != .success { return s }
            o += n
        }
        return .success
    }

    mutating func i2cHold(_ device: UInt32, _ v: UInt8) -> DriverStatus {
        var b = v
        return withUnsafeBytes(of: &b) { transfer(device, 1, flags: 0xd00, out: $0) }
    }

    /// Reads from an I2C device register.
    /// Each chunk restates its offset because the controller ends every read.
    public mutating func readI2C(_ device: UInt8, offset: UInt8, segment: UInt8 = 0, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        guard device < 0x80, out.count > 0, Int(offset) + out.count <= 256 else { return .invalidArgument }
        var o = 0
        while o < out.count {
            let n = min(16, out.count - o)
            var s = DriverStatus.fault, tries = 0
            while tries < 8 && s != .success {
                tries += 1
                s = segment != 0 ? i2cHold(0x30, segment) : .success
                if s == .success { s = i2cHold(UInt32(device), offset &+ UInt8(o)) }
                if s == .success { s = once(UInt32(device), n, flags: 0x500, out: nil, into: Bytes.part(out, o, n)) }
                if s == .notReady { return s }
                if s != .success { retries &+= 1; clock.delay(microseconds: 500) }
            }
            if s != .success { return s }
            o += n
        }
        return .success
    }

    /// Reads the base block and as many extensions as fit. A damaged
    /// extension ends the read but keeps the blocks before it.
    public mutating func readEDID(into out: UnsafeMutableRawBufferPointer) -> Int? {
        guard out.count >= 128 else { return nil }
        var k = 0, total = 1
        while k < total && (k + 1) * 128 <= out.count && k < 8 {
            let block = Bytes.part(out, k * 128, 128)
            var good = false, tries = 0
            while !good && tries < 2 {
                tries += 1
                guard readI2C(0x50, offset: UInt8(k & 1) << 7, segment: UInt8(k >> 1), into: block) == .success else { break }
                good = DisplayDescription.intact(Bytes.frozen(block))
            }
            guard good else { return k == 0 ? nil : k * 128 }
            if k == 0 { total = 1 + Int(block[126]) }
            k += 1
        }
        return k * 128
    }
}
