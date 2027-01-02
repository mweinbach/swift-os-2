// Qualcomm SPMI PMIC arbiter, layouts v5, v7, and v8. Firmware assigns each
// 256-byte peripheral one or more channels. Any channel can be read through
// the observer window; only the owning execution environment may write.

public enum SPMILayout: UInt8, Equatable {
    case unknown, v5, v7, v8, v8p5

    public init(version v: UInt32) {
        switch v {
        case 0x5000_0000..<0x7000_0000: self = .v5
        case 0x7000_0000..<0x8000_0000: self = .v7
        case 0x8000_0000..<0x8005_0000: self = .v8
        case 0x8005_0000..<0x9000_0000: self = .v8p5
        default: self = .unknown
        }
    }

    var isV8: Bool { self == .v8 || self == .v8p5 }
    public var maximumBuses: Int { self == .v5 ? 1 : self == .v7 ? 2 : self == .unknown ? 0 : 4 }
    var maximumChannels: Int { self == .v5 ? 512 : self == .v7 ? 1024 : 8192 }
    var countMask: UInt32 { isV8 ? 0x1fff : 0x7ff }
    var slaveLimit: Int { isV8 ? 32 : 16 }
    var mapBase: UInt64 { self == .v5 ? 0x900 : self == .v7 ? 0x2000 : 0 }
    var ownerBase: UInt64 { self == .v5 ? 0x700 : 0 }
    var summaryStride: UInt64 { self == .v5 ? 0x10000 : 0x1000 }

    func observer(_ channel: Int, ee: Int) -> UInt64 {
        let c = UInt64(channel), e = UInt64(ee)
        switch self {
        case .v5: return 0x10000 * e + 0x80 * c
        case .v7: return 0x8000 * e + 0x20 * c
        default: return 0x40000 * e + 0x20 * c
        }
    }

    func writer(_ channel: Int) -> UInt64 {
        UInt64(channel) * (self == .v5 ? 0x10000 : self == .v7 ? 0x1000 : 0x200)
    }

    func decodeMap(_ v: UInt32) -> (id: UInt16, receives: Bool) {
        isV8 ? (UInt16(v & 0x1fff), v & 0x8000_0000 != 0) : (UInt16((v >> 8) & 0xfff), v & 0x0100_0000 != 0)
    }

    /// Command word for an extended long transfer of 1...8 bytes.
    public static func command(write: Bool, register: UInt16, count: Int) -> UInt32 {
        (write ? 0 : 1 << 27) | UInt32(register & 0xff) << 4 | UInt32(truncatingIfNeeded: (count - 1) & 7)
    }

    func outcome(_ status: UInt32) -> DriverStatus {
        let denied: UInt32 = self == .v8p5 ? 0x20 : 0x04
        let dropped: UInt32 = self == .v8p5 ? 0x40 : 0x08
        if status & (denied - 2) != 0 { return .fault }
        if status & denied != 0 { return .denied }
        if status & dropped != 0 { return .busy }
        return .success
    }
}

/// Register windows of one bus. `core`, `chnls`, `obsrvr`, and `chnl_map`
/// are shared by every bus of an arbiter; the rest belong to one bus.
public struct SPMIWindows<R: RegisterAccess> {
    public var core: R
    public var channels: R
    public var observer: R
    /// `chnl_map`, v8 only.
    public var channelMap: R?
    /// `cnfg`, which holds ownership on v5 and v7.
    public var config: R?
    /// `intr`, the summary of pending channels.
    public var interrupts: R?
    /// `chnl_owner`, v8 only.
    public var owners: R?

    public init(core: R, channels: R, observer: R, channelMap: R? = nil,
                config: R? = nil, interrupts: R? = nil, owners: R? = nil) {
        self.core = core; self.channels = channels; self.observer = observer; self.channelMap = channelMap
        self.config = config; self.interrupts = interrupts; self.owners = owners
    }
}

/// The channel chosen for one peripheral.
public struct SPMIChannel: Equatable {
    /// Slave in bits 12:8, peripheral in bits 7:0.
    public var id: UInt16
    public var channel: UInt16
    public var owner: UInt8
    /// Execution environment that receives interrupts, or 0xff.
    public var interruptOwner: UInt8

    public var slave: UInt8 { UInt8(truncatingIfNeeded: id >> 8) }
    public var peripheral: UInt8 { UInt8(truncatingIfNeeded: id) }
}

public enum SPMIStep: UInt8, Equatable {
    case idle, version, windows, geometry, storage, mapping, ready
}

struct SPMIBusState {
    var readOnly: Bool
    var armed: FixedList<SPMIArmedPeripheral>
    var cursor = 0
    var lastStatus: UInt32 = 0
    var lastResult = DriverStatus.success
    var lastAddress: UInt32 = 0
    var transfers: UInt32 = 0
    var failures: UInt32 = 0
    var stray: UInt32 = 0
}

/// One SPMI bus behind the arbiter. After `start`, copies share their
/// tables and diagnostics, so each peripheral driver may hold its own copy.
public struct SPMIBus<R: RegisterAccess, C: DriverClock>: SPMIController {
    var w: SPMIWindows<R>
    var clock: C
    public let index: Int
    public let ee: UInt8
    let initiallyReadOnly: Bool
    public private(set) var version: UInt32 = 0
    public private(set) var layout = SPMILayout.unknown
    public private(set) var step = SPMIStep.idle
    /// Raw value behind a failed `start`.
    public private(set) var startError: UInt32 = 0
    public private(set) var firstChannel = 0
    public private(set) var channelCount = 0
    public private(set) var channels = FixedList<SPMIChannel>(UnsafeMutableBufferPointer(start: nil, count: 0))
    var state: UnsafeMutablePointer<SPMIBusState>?
    public var timeoutMicroseconds: UInt64 = 2000

    /// `ee` is `qcom,ee`. A read-only bus refuses every write and every
    /// change to interrupt routing.
    public init(_ windows: SPMIWindows<R>, bus: Int = 0, ee: UInt8 = 0, readOnly: Bool, clock: C) {
        w = windows; index = bus; self.ee = ee; initiallyReadOnly = readOnly; self.clock = clock
    }

    /// Arena bytes `start` needs for a bus with `channels` channels.
    public static func storageBytes(channels: Int, interruptPeripherals: Int = 32) -> Int {
        256 + channels * MemoryLayout<SPMIChannel>.stride
            + interruptPeripherals * MemoryLayout<SPMIArmedPeripheral>.stride
    }

    public var isReady: Bool { state != nil }

    public var readOnly: Bool {
        get { state?.pointee.readOnly ?? initiallyReadOnly }
        nonmutating set { state?.pointee.readOnly = newValue }
    }

    /// Raw channel status of the last failed transfer. For a write refused
    /// on ownership this is the owning environment.
    public var lastStatus: UInt32 { state?.pointee.lastStatus ?? 0 }
    public var lastResult: DriverStatus { state?.pointee.lastResult ?? .notReady }
    /// Slave << 16 | register of the last failure.
    public var lastAddress: UInt32 { state?.pointee.lastAddress ?? 0 }
    public var transfers: UInt32 { state?.pointee.transfers ?? 0 }
    public var failures: UInt32 { state?.pointee.failures ?? 0 }

    private mutating func fail(_ s: DriverStatus, _ raw: UInt32 = 0) -> DriverStatus { startError = raw; return s }

    private static func holds(_ r: R?, _ offset: UInt64, _ length: UInt64) -> Bool {
        guard let r else { return false }
        return offset <= r.apertureByteCount && length <= r.apertureByteCount - offset
    }

    /// Identifies the layout and reads the channel map. Writes nothing.
    public mutating func start(arena: inout StorageArena, interruptPeripherals: Int = 32) -> DriverStatus {
        guard state == nil else { return .success }
        step = .version
        guard Self.holds(w.core, 0, 8) else { return fail(.invalidArgument) }
        version = w.core.read32(0)
        layout = SPMILayout(version: version)
        guard layout != .unknown else { return fail(.unsupported, version) }

        step = .windows
        guard ee <= 5 else { return fail(.invalidArgument, UInt32(ee)) }
        guard index >= 0, index < layout.maximumBuses else { return fail(.invalidArgument, UInt32(truncatingIfNeeded: index)) }
        guard var map = layout.isV8 ? w.channelMap : w.core else { return fail(.invalidArgument, 1) }
        guard var owners = layout.isV8 ? w.owners : w.config else { return fail(.invalidArgument, 2) }
        guard Self.holds(w.core, 4, UInt64(index + 1) * 4) else { return fail(.invalidArgument, 3) }

        step = .geometry
        firstChannel = 0; channelCount = 0
        var b = 0
        while b <= index {
            firstChannel += channelCount
            channelCount = Int(w.core.read32(4 + UInt64(b) * 4) & layout.countMask)
            b += 1
        }
        guard channelCount > 0 else { return fail(.unsupported) }
        let end = firstChannel + channelCount
        guard end <= layout.maximumChannels else { return fail(.fault, UInt32(end)) }
        let table = UInt64(channelCount) * 4
        guard Self.holds(map, layout.mapBase + UInt64(firstChannel) * 4, table) else { return fail(.invalidArgument, 4) }
        guard Self.holds(owners, layout.ownerBase, table) else { return fail(.invalidArgument, 5) }
        guard Self.holds(w.observer, layout.observer(end - 1, ee: Int(ee)), 0x20) else { return fail(.invalidArgument, 6) }
        guard Self.holds(w.channels, layout.writer(end - 1), 0x10c) else { return fail(.invalidArgument, 7) }
        if let summary = w.interrupts,
           !Self.holds(summary, summaryOffset(end - 1), 4) { return fail(.invalidArgument, 8) }

        step = .storage
        let slots = max(0, min(interruptPeripherals, 1024))
        channels = FixedList(arena.table(SPMIChannel.self, channelCount))
        let armed = FixedList(arena.table(SPMIArmedPeripheral.self, slots))
        guard channels.capacity == channelCount, armed.capacity == slots,
              let shared = arena.place(SPMIBusState(readOnly: initiallyReadOnly, armed: armed))
        else { return fail(.exhausted) }

        step = .mapping
        var c = firstChannel
        while c < end {
            let v = map.read32(layout.mapBase + UInt64(c) * 4)
            if v != 0 {
                let (id, receives) = layout.decodeMap(v)
                let owner = UInt8(owners.read32(layout.ownerBase + UInt64(c - firstChannel) * 4) & 7)
                channels.append(SPMIChannel(id: id, channel: UInt16(c), owner: owner, interruptOwner: receives ? owner : 0xff))
            }
            c += 1
        }
        fold()
        guard channels.count > 0 else { return fail(.fault) }
        state = shared
        step = .ready
        return .success
    }

    /// Sorts by peripheral and keeps one channel for each.
    private mutating func fold() {
        let t = channels.storage, n = channels.count
        func key(_ e: SPMIChannel) -> UInt32 { UInt32(e.id) << 16 | UInt32(e.channel) }
        var gap = n / 2
        while gap > 0 {
            var i = gap
            while i < n {
                let e = t[i]
                var k = i
                while k >= gap && key(t[k - gap]) > key(e) { t[k] = t[k - gap]; k -= gap }
                t[k] = e
                i += 1
            }
            gap /= 2
        }
        var out = 0, i = 0
        while i < n {
            var chosen = t[i]
            var receiver = i
            i += 1
            while i < n && t[i].id == chosen.id {
                if t[i].owner == ee { chosen = t[i] }
                // The highest flagged channel receives the interrupts.
                if t[i].interruptOwner != 0xff { receiver = i }
                i += 1
            }
            let r = t[receiver]
            chosen.interruptOwner = r.interruptOwner
            if r.interruptOwner == ee && r.channel != chosen.channel { chosen.interruptOwner = 0xff }
            t[out] = chosen
            out += 1
        }
        channels.removeAll()
        i = 0
        while i < out { channels.append(t[i]); i += 1 }
    }

    public func channel(slave: UInt8, peripheral: UInt8) -> SPMIChannel? {
        guard state != nil, Int(slave) < layout.slaveLimit else { return nil }
        let id = UInt16(slave) << 8 | UInt16(peripheral)
        var lo = 0, hi = channels.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let e = channels[mid]
            if e.id == id { return e }
            if e.id < id { lo = mid + 1 } else { hi = mid }
        }
        return nil
    }

    public func owns(slave: UInt8, register: UInt16) -> Bool {
        channel(slave: slave, peripheral: UInt8(register >> 8))?.owner == ee
    }

    func record(_ s: DriverStatus, _ slave: UInt8, _ register: UInt16, raw: UInt32 = 0) -> DriverStatus {
        if let state {
            state.pointee.lastResult = s
            state.pointee.lastStatus = raw
            state.pointee.lastAddress = UInt32(slave) << 16 | UInt32(register)
            state.pointee.failures &+= 1
        }
        return s
    }

    /// Checks the whole range first, so a refused write changes nothing.
    private func admit(_ slave: UInt8, _ register: UInt16, _ count: Int, write: Bool) -> DriverStatus {
        guard let state else { return .notReady }
        guard count > 0, count <= 0x10000 - Int(register), Int(slave) < layout.slaveLimit else {
            return record(.invalidArgument, slave, register)
        }
        if write && state.pointee.readOnly { return record(.denied, slave, register) }
        var p = Int(register >> 8)
        let last = (Int(register) + count - 1) >> 8
        while p <= last {
            let at = p == Int(register >> 8) ? register : UInt16(p << 8)
            guard let e = channel(slave: slave, peripheral: UInt8(p)) else { return record(.unsupported, slave, at) }
            if write && e.owner != ee { return record(.denied, slave, at, raw: UInt32(e.owner)) }
            p += 1
        }
        return .success
    }

    private mutating func complete(_ regs: inout R, _ at: UInt64, _ slave: UInt8, _ register: UInt16) -> DriverStatus {
        var raw = regs.read32(at + 8)
        if raw & 1 == 0 {
            _ = clock.wait(microseconds: timeoutMicroseconds) {
                raw = regs.read32(at + 8)
                return raw & 1 != 0
            }
        }
        if let state { state.pointee.transfers &+= 1 }
        guard raw & 1 != 0 else { return record(.timedOut, slave, register, raw: raw) }
        let s = layout.outcome(raw)
        return s == .success ? s : record(s, slave, register, raw: raw)
    }

    private static func chunk(_ register: Int, _ left: Int) -> Int { min(8, left, 0x100 - (register & 0xff)) }

    public mutating func read(slave: UInt8, register: UInt16, into buffer: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var s = admit(slave, register, buffer.count, write: false)
        var done = 0
        while s == .success && done < buffer.count {
            let r = Int(register) + done, n = Self.chunk(r, buffer.count - done)
            guard let e = channel(slave: slave, peripheral: UInt8(r >> 8)) else { return .fault }
            let at = layout.observer(Int(e.channel), ee: Int(ee))
            var regs = w.observer
            regs.write32(SPMILayout.command(write: false, register: UInt16(r), count: n), at)
            s = complete(&regs, at, slave, UInt16(r))
            if s == .success {
                var word: UInt32 = 0, i = 0
                while i < n {
                    if i & 3 == 0 { word = regs.read32(at + 0x18 + UInt64(i)) }
                    buffer[done + i] = UInt8(truncatingIfNeeded: word >> UInt32((i & 3) * 8))
                    i += 1
                }
            }
            w.observer = regs
            done += n
        }
        return s
    }

    public mutating func write(slave: UInt8, register: UInt16, from buffer: UnsafeRawBufferPointer) -> DriverStatus {
        var s = admit(slave, register, buffer.count, write: true)
        var done = 0
        while s == .success && done < buffer.count {
            let r = Int(register) + done, n = Self.chunk(r, buffer.count - done)
            guard let e = channel(slave: slave, peripheral: UInt8(r >> 8)) else { return .fault }
            let at = layout.writer(Int(e.channel))
            var regs = w.channels
            var i = 0
            while i < n {
                var word: UInt32 = 0, k = 0
                while k < 4 && i + k < n { word |= UInt32(buffer[done + i + k]) << UInt32(k * 8); k += 1 }
                regs.write32(word, at + 0x10 + UInt64(i))
                i += 4
            }
            regs.barrier()
            regs.write32(SPMILayout.command(write: true, register: UInt16(r), count: n), at)
            s = complete(&regs, at, slave, UInt16(r))
            w.channels = regs
            done += n
        }
        return s
    }

    public func describe(to out: inout TextWriter) {
        out.text("SPMI"); out.kv("bus", index); out.kv("version", hex: UInt64(version))
        out.kv("step", Int(step.rawValue))
        if state == nil { out.kv("error", hex: UInt64(startError)); return }
        var owned = 0, i = 0
        while i < channels.count { if channels[i].owner == ee { owned += 1 }; i += 1 }
        out.kv("first", firstChannel); out.kv("channels", channelCount)
        out.kv("peripherals", channels.count); out.kv("owned", owned)
        if readOnly { out.text(" read-only") }
        out.kv("transfers", UInt64(transfers)); out.kv("failures", UInt64(failures))
        if failures > 0 {
            out.kv("last", lastResult.label); out.kv("at", hex: UInt64(lastAddress))
            out.kv("status", hex: UInt64(lastStatus))
        }
    }
}

public extension SPMIController {
    /// Up to eight bytes as a little-endian value.
    mutating func spmiRead(_ slave: UInt8, _ register: UInt16, count: Int = 1) -> UInt64? {
        guard count >= 1, count <= 8 else { return nil }
        var v: UInt64 = 0
        let s = withUnsafeMutableBytes(of: &v) { read(slave: slave, register: register, into: Bytes.part($0, 0, count)) }
        return s == .success ? UInt64(littleEndian: v) : nil
    }

    mutating func spmiWrite(_ slave: UInt8, _ register: UInt16, _ value: UInt64, count: Int = 1) -> DriverStatus {
        guard count >= 1, count <= 8 else { return .invalidArgument }
        var v = value.littleEndian
        return withUnsafeBytes(of: &v) { write(slave: slave, register: register, from: Bytes.part($0, 0, count)) }
    }

    mutating func spmiByte(_ slave: UInt8, _ register: UInt16) -> UInt8? {
        spmiRead(slave, register).map { UInt8(truncatingIfNeeded: $0) }
    }

    /// Replaces the bits in `mask`, writing only when they change.
    mutating func spmiUpdate(_ slave: UInt8, _ register: UInt16, mask: UInt8, _ value: UInt8) -> DriverStatus {
        guard let old = spmiByte(slave, register) else { return .fault }
        let new = (old & ~mask) | (value & mask)
        return new == old ? .success : spmiWrite(slave, register, UInt64(new))
    }
}
