import SwiftOSDriverCore

typealias Bus = SPMIBus<Regs, MockClock>

/// Register window that traps on stray access without inflating the check count.
final class Regs: RegisterAccess {
    let apertureByteCount: UInt64
    var words: [UInt64: UInt32] = [:]
    var writes = 0
    var onRead: ((UInt64) -> UInt32?)?
    var onWrite: ((UInt64, UInt32) -> Void)?
    init(_ size: UInt64) { apertureByteCount = size }
    subscript(_ o: UInt64) -> UInt32 {
        get { words[o] ?? 0 }
        set { words[o] = newValue }
    }
    func read32(_ o: UInt64) -> UInt32 {
        precondition(o + 4 <= apertureByteCount && o % 4 == 0)
        return onRead?(o) ?? self[o]
    }
    func write32(_ v: UInt32, _ o: UInt64) {
        precondition(o + 4 <= apertureByteCount && o % 4 == 0)
        writes += 1
        words[o] = v
        onWrite?(o, v)
    }
    func barrier() {}
    func relax() {}
}

/// One 256-byte peripheral with the usual interrupt registers.
final class Periph {
    var r = [UInt8](repeating: 0, count: 256)
    var latched: UInt8 = 0
    var onRead: ((Int, Int) -> Void)?
    var onWrite: ((Int, Int) -> Void)?
    var log: [(Int, UInt8)] = []

    subscript(_ o: Int) -> UInt8 {
        get { r[o] }
        set { r[o] = newValue }
    }

    func put(_ o: Int, _ v: [UInt8]) { r.replaceSubrange(o..<(o + v.count), with: v) }

    func read(_ o: Int, _ n: Int) -> [UInt8] {
        onRead?(o, n)
        return Array(r[o..<(o + n)])
    }

    func write(_ o: Int, _ v: [UInt8]) {
        for (i, b) in v.enumerated() {
            log.append((o + i, b))
            switch o + i {
            case 0x14: latched &= ~b
            case 0x15: r[0x15] |= b
            case 0x16: r[0x15] &= ~b
            default: r[o + i] = b
            }
        }
        onWrite?(o, v.count)
    }

    /// Drives the live level of source `bit`.
    func drive(_ bit: Int, _ high: Bool) {
        let m = UInt8(1 << bit), was = r[0x10] & m != 0
        r[0x10] = high ? r[0x10] | m : r[0x10] & ~m
        let want = (high ? r[0x12] : r[0x13]) & m != 0
        if want && (r[0x11] & m == 0 || was != high) { latched |= m }
    }

    var pending: UInt8 { latched & r[0x15] }
}

/// Behavioral model of the arbiter. Offsets are written out independently
/// of the driver.
final class Arbiter {
    struct Channel { var id: Int; var owner: Int; var irq: Bool; var bus: Int }

    let gen: Int
    let ee: Int
    let core: Regs, chnls: Regs, obsrvr: Regs, map: Regs
    var cnfg: [Regs] = [], intr: [Regs] = [], owners: [Regs] = []
    var counts: [Int]
    var table: [Int: Channel] = [:]
    var periphs: [Int: Periph] = [:]
    var used: [Int]
    var transfers: [(write: Bool, channel: Int, offset: Int, count: Int)] = []
    var status: UInt32 = 1
    var failWrites = false
    var delay = 0
    var hideSummary = false
    var accOn: Set<Int> = [], acc: [Int: UInt32] = [:]
    var violations = 0

    init(_ gen: Int, buses: [Int] = [64], ee: Int = 0, version: UInt32? = nil) {
        self.gen = gen; self.ee = ee; counts = buses; used = buses.map { _ in 0 }
        switch gen {
        case 5: core = Regs(0x1100); chnls = Regs(0x2000000); obsrvr = Regs(0x100000)
        case 7: core = Regs(0x3000); chnls = Regs(0x400000); obsrvr = Regs(0x80000)
        default: core = Regs(0x3000); chnls = Regs(0x400000); obsrvr = Regs(0x400000)
        }
        map = gen == 8 ? Regs(0x8000) : core
        core[0] = version ?? UInt32(gen) << 28 | 2
        for (b, n) in buses.enumerated() {
            core[UInt64(4 + 4 * b)] = UInt32(n) | 0x1000_0000
            cnfg.append(Regs(gen == 5 ? 0x26000 : 0x4000))
            owners.append(gen == 8 ? Regs(0x8000) : cnfg[b])
            let s = Regs(gen == 5 ? 0xa0000 : 0x10000)
            s.onRead = { [unowned self] o in self.summary(b, o) }
            intr.append(s)
        }
        obsrvr.onWrite = { [unowned self] o, v in self.command(self.obsrvr, o, v, write: false) }
        chnls.onWrite = { [unowned self] o, v in self.command(self.chnls, o, v, write: true) }
        chnls.onRead = { [unowned self] o in
            let c = Int(o / self.stride), reg = o % self.stride
            self.refresh()
            switch reg {
            case 0x100: return self.accOn.contains(c) ? 1 : 0
            case 0x104: return self.acc[c] ?? 0
            case 8: return self.poll(self.chnls, o)
            default: return nil
            }
        }
        obsrvr.onRead = { [unowned self] o in o & 0x1f == 8 ? self.poll(self.obsrvr, o) : nil }
    }

    var stride: UInt64 { gen == 5 ? 0x10000 : gen == 7 ? 0x1000 : 0x200 }
    func observer(_ c: Int) -> UInt64 {
        switch gen {
        case 5: return UInt64(0x10000 * ee + 0x80 * c)
        case 7: return UInt64(0x8000 * ee + 0x20 * c)
        default: return UInt64(0x40000 * ee + 0x20 * c)
        }
    }
    func base(_ b: Int) -> Int { counts[..<b].reduce(0, +) }
    func key(_ b: Int, _ id: Int) -> Int { b << 16 | id }

    func windows(_ b: Int = 0) -> SPMIWindows<Regs> {
        SPMIWindows(core: core, channels: chnls, observer: obsrvr, channelMap: gen == 8 ? map : nil,
                    config: cnfg[b], interrupts: intr[b], owners: gen == 8 ? owners[b] : nil)
    }

    @discardableResult
    func add(_ sid: Int, _ pid: Int, bus: Int = 0, owner: Int? = nil, irq: Bool = true, at slot: Int? = nil) -> Periph {
        let local = slot ?? used[bus], c = base(bus) + local, id = sid << 8 | pid
        used[bus] = max(used[bus], local + 1)
        let ch = Channel(id: id, owner: owner ?? ee, irq: irq, bus: bus)
        table[c] = ch
        switch gen {
        case 5, 7: map[UInt64((gen == 5 ? 0x900 : 0x2000) + 4 * c)] = UInt32(id << 8) | (irq ? 1 << 24 : 0)
        default: map[UInt64(4 * c)] = UInt32(id) | (irq ? 1 << 31 : 0)
        }
        owners[bus][UInt64((gen == 5 ? 0x700 : 0) + 4 * local)] = UInt32(ch.owner) | 0x100
        if let p = periphs[key(bus, id)] { return p }
        let p = Periph()
        periphs[key(bus, id)] = p
        return p
    }

    func channel(_ sid: Int, _ pid: Int, bus: Int = 0) -> Int {
        table.filter { $0.value.id == sid << 8 | pid && $0.value.bus == bus }.keys.max()!
    }

    var waiting: [UInt64: (UInt32, Int)] = [:]
    func poll(_ w: Regs, _ o: UInt64) -> UInt32? {
        let k = o | (w === chnls ? 1 << 40 : 0)
        guard let (v, n) = waiting[k] else { return nil }
        if n > 0 { waiting[k] = (v, n - 1); return 0 }
        waiting[k] = nil; w[o] = v
        return v
    }

    func command(_ w: Regs, _ o: UInt64, _ v: UInt32, write: Bool) {
        let c: Int, reg: UInt64
        if write { c = Int(o / stride); reg = o % stride }
        else { c = Int((o - observer(0)) / (gen == 5 ? 0x80 : 0x20)); reg = (o - observer(0)) % (gen == 5 ? 0x80 : 0x20) }
        if write && reg >= 0x100 {
            if table[c]?.owner != ee { violations += 1 }
            switch reg {
            case 0x100: if v & 1 != 0 { accOn.insert(c) } else { accOn.remove(c) }
            case 0x108: acc[c] = (acc[c] ?? 0) & ~v
            default: violations += 1
            }
            return
        }
        guard reg == 0 else { if !write || (reg != 0x10 && reg != 0x14) { violations += 1 }; return }
        let op = v >> 27, off = Int((v >> 4) & 0xff), n = Int(v & 7) + 1
        guard op == (write ? 0 : 1), v & 0x07ff_f008 == 0, off + n <= 256, let ch = table[c],
              let p = periphs[key(ch.bus, ch.id)] else { violations += 1; w[o + 8] = 3; return }
        if write && ch.owner != ee { violations += 1; w[o + 8] = 5; return }
        transfers.append((write, c, off, n))
        let result = write && failWrites ? 3 : status
        if result == 1 {
            if write {
                let d = le32(Int(w[o + 0x10])) + le32(Int(w[o + 0x14]))
                p.write(off, Array(d[..<n]))
            } else {
                let d = p.read(off, n) + [UInt8](repeating: 0xee, count: 8)
                w[o + 0x18] = UInt32(getLE(d, 0)); w[o + 0x1c] = UInt32(getLE(d, 4))
            }
        }
        w[o + 8] = result
        if delay > 0 { waiting[(o + 8) | (write ? 1 << 40 : 0)] = (result, delay) }
        refresh()
    }

    func refresh() {
        for c in accOn {
            if let ch = table[c], ch.irq, let p = periphs[key(ch.bus, ch.id)] { acc[c] = (acc[c] ?? 0) | UInt32(p.pending) }
        }
    }

    func summary(_ b: Int, _ o: UInt64) -> UInt32 {
        refresh()
        let start = UInt64(ee * (gen == 5 ? 0x10000 : 0x1000))
        guard !hideSummary, o >= start, o < start + 0x1000 else { return 0 }
        let group = Int((o - start) / 4) + base(b) / 32
        var v: UInt32 = 0
        for c in accOn where c / 32 == group && table[c]?.bus == b && (acc[c] ?? 0) != 0 { v |= 1 << UInt32(c % 32) }
        return v
    }

    var writes: Int { transfers.filter { $0.write }.count }
    var touched: Int { core.writes + chnls.writes + obsrvr.writes + map.writes }

    func bus(_ b: Int = 0, readOnly: Bool = false, slots: Int = 32) -> Bus {
        var bus = Bus(windows(b), bus: b, ee: UInt8(ee), readOnly: readOnly, clock: MockClock())
        var a = arena(Bus.storageBytes(channels: counts[b], interruptPeripherals: slots))
        check(bus.start(arena: &a, interruptPeripherals: slots) == .success)
        return bus
    }
}

func get<S: SPMIController>(_ b: inout S, _ sid: UInt8, _ r: UInt16, _ n: Int) -> (DriverStatus, [UInt8]) {
    var d = [UInt8](repeating: 0, count: n)
    let s = withMutableBytes(&d) { b.read(slave: sid, register: r, into: $0) }
    return (s, d)
}

func put<S: SPMIController>(_ b: inout S, _ sid: UInt8, _ r: UInt16, _ d: [UInt8]) -> DriverStatus {
    withBytes(d) { b.write(slave: sid, register: r, from: $0) }
}

let onIRQ: IRQHandler = { ctx, line in
    ctx!.assumingMemoryBound(to: UInt32.self).pointee = line
    return 1
}

@main
struct SPMITests {
    static func main() {
        encodings()
        for gen in [5, 7, 8] { transfers(gen); interrupts(gen) }
        startup()
        ownership()
        errors()
        identity()
        pins()
        legacyPins()
        keys()
        clocks()
        thermal()
        scratch()
        print("spmi tests: \(checksRun) checks passed")
    }

    static func encodings() {
        check(SPMILayout(version: 0x8000_0002) == .v8 && SPMILayout(version: 0x8005_0000) == .v8p5)
        check(SPMILayout(version: 0x5001_0000) == .v5 && SPMILayout(version: 0x7000_0000) == .v7)
        check(SPMILayout(version: 0x3000_0000) == .unknown && SPMILayout(version: .max) == .unknown)
        check(SPMILayout.command(write: false, register: 0x6148, count: 4) == 0x0800_0483)
        check(SPMILayout.command(write: true, register: 0x8844, count: 8) == 0x0000_0447)

        let i = SPMIInterrupt(slave: 5, peripheral: 0x8d, source: 7)!
        check(i.line == 0x058d07 && SPMIInterrupt(line: 0x058d07) == i)
        check(SPMIInterrupt(line: 0x058d08) == nil && SPMIInterrupt(line: 0x200000) == nil)
        check(SPMIInterrupt(slave: 0, peripheral: 256, source: 0) == nil)
        let r = GraphResource.secondaryInterrupt(handle: .max, trigger: .edgeBoth, 0, 0x13, 7, controllerSource: 9)
        check(SPMIInterrupt(r)?.line == 0x001307 && r.route.trigger == .edgeBoth)
        check(SPMIInterrupt(GraphResource(.interrupt, value: 3)) == nil)
    }

    static func transfers(_ gen: Int) {
        let hw = Arbiter(gen, buses: gen == 5 ? [100] : [100, 80], ee: 2)
        let b = gen == 5 ? 0 : 1
        if b == 1 { hw.add(3, 0x20, bus: 0)[0x40] = 0x55 }
        let p = hw.add(3, 0x20, bus: b, at: 70), q = hw.add(3, 0x21, bus: b, at: 3)
        for i in 0x40..<256 { p[i] = UInt8(i ^ 0x5a); q[i] = UInt8(i) }
        var bus = hw.bus(b)
        check(hw.touched == 0 && bus.isReady && bus.step == .ready && bus.firstChannel == (b == 0 ? 0 : 100))
        check(bus.channels.count == 2 && bus.channel(slave: 3, peripheral: 0x20)?.channel == UInt16(hw.base(b) + 70))

        let (s, d) = get(&bus, 3, 0x2041, 19)
        check(s == .success && d == Array(p.r[0x41..<0x54]) && hw.transfers.map { $0.count } == [8, 8, 3])
        hw.transfers = []
        let (s2, d2) = get(&bus, 3, 0x20fd, 6)
        check(s2 == .success && d2 == Array(p.r[0xfd...]) + [0, 0, 0])
        check(hw.transfers.map { $0.count } == [3, 3] && hw.transfers[1].offset == 0)

        hw.delay = 3
        let payload = (0..<13).map { UInt8(0xa0 + $0) }
        check(put(&bus, 3, 0x2180, payload) == .success && Array(q.r[0x80..<0x8d]) == payload && q[0x8d] == 0x8d)
        check(bus.spmiRead(3, 0x2180, count: 4) == 0xa3a2_a1a0 && bus.transfers == 8)
        check(hw.violations == 0)
        if b == 1 {
            var other = hw.bus(0)
            check(other.spmiRead(3, 0x2040) == 0x55 && other.spmiRead(3, 0x2140) == nil)
        }
    }

    static func startup() {
        func attempt(_ hw: Arbiter, _ w: SPMIWindows<Regs>? = nil, bus: Int = 0, ee: UInt8 = 0, bytes: Int = 4096) -> (DriverStatus, Bus) {
            var b = Bus(w ?? hw.windows(), bus: bus, ee: ee, readOnly: true, clock: MockClock())
            var a = arena(bytes)
            let s = b.start(arena: &a)
            return (s, b)
        }
        let hw = Arbiter(8, buses: [32, 32])
        var idle = Bus(hw.windows(), readOnly: true, clock: MockClock())
        check(idle.readOnly && idle.spmiRead(0, 0x100) == nil && idle.lastResult == .notReady)
        check(idle.configure(line: 0x100, trigger: .edgeBoth) == .notReady && idle.nextPending() == nil)
        check(attempt(hw).0 == .fault && attempt(hw).1.step == .mapping)
        hw.add(0, 1)
        check(attempt(hw).0 == .success)
        check(attempt(hw, bus: 4).0 == .invalidArgument && attempt(hw, bus: -1).0 == .invalidArgument)
        check(attempt(hw, bus: 2).0 == .unsupported && attempt(hw, ee: 6).0 == .invalidArgument)
        check(attempt(hw, bytes: 64).0 == .exhausted)
        var w = hw.windows(); w.channelMap = nil
        check(attempt(hw, w).0 == .invalidArgument && attempt(hw, w).1.startError == 1)
        w = hw.windows(); w.owners = nil
        check(attempt(hw, w).0 == .invalidArgument)
        w = hw.windows(); w.observer = Regs(0x100)
        check(attempt(hw, w).1.startError == 6)
        w = hw.windows(); w.channels = Regs(0x100)
        check(attempt(hw, w).1.startError == 7)
        w = hw.windows(); w.core = Regs(4)
        check(attempt(hw, w).0 == .invalidArgument)
        let old = attempt(Arbiter(5, version: 0x3000_0000))
        check(old.0 == .unsupported && old.1.startError == 0x3000_0000)
        check(rendered { old.1.describe(to: &$0) }.contains("error=0x30000000"))
        check(attempt(Arbiter(5, buses: [600])).0 == .fault)
        check(attempt(Arbiter(7, buses: [1000, 100]), bus: 1).0 == .fault)
        check(attempt(Arbiter(5), bus: 1).0 == .invalidArgument)
        check(hw.touched == 0)
    }

    static func ownership() {
        let hw = Arbiter(8)
        let mine = hw.add(1, 0x10), theirs = hw.add(1, 0x11, owner: 3)
        theirs[0x40] = 9
        // A shared peripheral: another environment first, then ours.
        let shared = hw.add(1, 0x12, owner: 3, irq: false)
        hw.add(1, 0x12)
        let ours = hw.channel(1, 0x12)
        // Ours first, but a later channel takes the interrupts.
        hw.add(1, 0x13)
        let kept = hw.channel(1, 0x13)
        hw.add(1, 0x13, owner: 4)
        hw.add(1, 0x14, irq: false)
        var bus = hw.bus()
        check(bus.owns(slave: 1, register: 0x1040) && !bus.owns(slave: 1, register: 0x1140))
        check(bus.spmiRead(1, 0x1140) == 9)
        check(put(&bus, 1, 0x1140, [1]) == .denied && theirs[0x40] == 9)
        check(bus.lastStatus == 3 && bus.lastAddress == 0x11140 && bus.lastResult == .denied)
        // A write that would run into a foreign peripheral changes nothing.
        check(put(&bus, 1, 0x10fe, [1, 2, 3, 4]) == .denied && mine.log.isEmpty && hw.writes == 0)
        check(put(&bus, 1, 0x1240, [7]) == .success && shared[0x40] == 7 && hw.transfers.last?.channel == ours)
        check(bus.channel(slave: 1, peripheral: 0x13)?.channel == UInt16(kept))
        check(bus.channel(slave: 1, peripheral: 0x13)?.interruptOwner == 4)
        for line: UInt32 in [0x011100, 0x011300, 0x011400] {
            check(bus.configure(line: line, trigger: .edgeRising) == .denied && bus.setMasked(line: line, false) == .denied)
        }
        check(hw.violations == 0)
        check(rendered { bus.describe(to: &$0) }.contains("owned=4"))

        hw.chnls.writes = 0
        var ro = hw.bus(readOnly: true)
        var copy = ro
        check(ro.spmiRead(1, 0x1240) == 7 && put(&ro, 1, 0x1040, [1]) == .denied)
        check(ro.configure(line: 0x011000, trigger: .edgeBoth) == .denied && ro.setMasked(line: 0x011000, false) == .denied)
        hw.accOn.insert(0)
        check(ro.quiesceInterrupts() == 0 && ro.nextPending() == nil && hw.chnls.writes == 0)
        ro.readOnly = false
        check(put(&copy, 1, 0x1040, [1]) == .success && mine[0x40] == 1)
    }

    static func errors() {
        let hw = Arbiter(7)
        hw.add(0, 0xff)
        var bus = hw.bus()
        check(get(&bus, 0, 0x1000, 1).0 == .unsupported && get(&bus, 0, 0xfefe, 4).0 == .unsupported)
        check(get(&bus, 0, 0xffff, 2).0 == .invalidArgument && get(&bus, 16, 0xff00, 1).0 == .invalidArgument)
        check(bus.spmiRead(0, 0xff00, count: 9) == nil && bus.spmiWrite(0, 0xff00, 1, count: 0) == .invalidArgument)
        check(get(&bus, 0, 0xffff, 1).0 == .success)
        for (raw, want) in [(UInt32(3), DriverStatus.fault), (5, .denied), (9, .busy), (0, .timedOut)] {
            hw.status = raw
            check(get(&bus, 0, 0xff40, 1).0 == want && bus.lastStatus == raw)
            check(put(&bus, 0, 0xff40, [1]) == want)
        }
        check(bus.failures == 12 && rendered { bus.describe(to: &$0) }.contains("failures=12"))

        let new = Arbiter(8, version: 0x8005_0000)
        new.add(20, 1)
        var b = new.bus()
        check(b.layout == .v8p5 && get(&b, 20, 0x100, 1).0 == .success)
        for (raw, want) in [(UInt32(5), DriverStatus.fault), (0x11, .fault), (0x21, .denied), (0x41, .busy)] {
            new.status = raw
            check(get(&b, 20, 0x100, 1).0 == want)
        }
    }

    static func interrupts(_ gen: Int) {
        let hw = Arbiter(gen, buses: gen == 5 ? [200] : [150, 100], ee: 1)
        let b = gen == 5 ? 0 : 1
        let p = hw.add(2, 0x13, bus: b, at: 90), q = hw.add(2, 0x30, bus: b, at: 5)
        p[0x15] = 0x80; p.latched = 0x80; p[0x11] = 0x01
        var bus = hw.bus(b, slots: 2)
        let seen = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        seen.initialize(to: 0)
        var d = IRQDispatcher(chip: bus, actions: storage(4), lines: storage(4))
        let key: UInt32 = 0x021307, other: UInt32 = 0x023000
        check(d.request(line: key, trigger: .edgeBoth, owner: 1, context: seen, handler: onIRQ) == .success)
        check(p[0x11] == 0x81 && p[0x12] == 0x80 && p[0x13] == 0x80 && p[0x15] == 0x80)
        check(CascadedIRQ.drain(&d) == 0 && seen.pointee == 0)
        p.drive(7, true)
        check(bus.level(line: key) == true)
        check(CascadedIRQ.drain(&d) == 1 && seen.pointee == key && p.latched == 0)
        check(d.request(line: other, trigger: .edgeFalling, owner: 1, context: seen, handler: onIRQ) == .success)
        check(q[0x11] == 1 && q[0x12] == 0 && q[0x13] == 1)
        q.drive(0, true)
        check(CascadedIRQ.drain(&d) == 0)
        q.drive(0, false); p.drive(7, false)
        hw.hideSummary = true
        check(CascadedIRQ.drain(&d) == 2)
        hw.hideSummary = false

        check(d.setMasked(line: key, true) == .success && p[0x15] == 0 && !hw.accOn.contains(hw.channel(2, 0x13, bus: b)))
        p.drive(7, true)
        check(CascadedIRQ.drain(&d) == 0 && d.setMasked(line: key, false) == .success && CascadedIRQ.drain(&d) == 0)

        hw.acc[hw.channel(2, 0x30, bus: b)] = 0x10
        check(bus.nextPending() == nil && bus.strayInterrupts == 1)

        hw.add(2, 0x40, bus: b)
        check(bus.configure(line: 0x024000, trigger: .levelHigh) == .unsupported)
        check(bus.configure(line: 0x021301, trigger: .levelHigh) == .success && p[0x11] == 0x81 && p[0x12] == 0x82)
        check(bus.configure(line: 0x021301, trigger: .levelLow) == .success && p[0x12] == 0x80 && p[0x13] == 0x82)
        check(bus.configure(line: 0x021308, trigger: .levelLow) == .invalidArgument)

        // A source that cannot be acknowledged is shut off.
        p.drive(7, false)
        hw.failWrites = true
        check(bus.nextPending() == nil && !hw.accOn.contains(hw.channel(2, 0x13, bus: b)))
        hw.failWrites = false
        check(d.release(line: other, owner: 1) == .success && hw.accOn.isEmpty)
        hw.accOn.insert(hw.channel(2, 0x30, bus: b))
        check(bus.quiesceInterrupts() == 1 && hw.accOn.isEmpty && hw.violations == 0)
    }

    static func identity() {
        let hw = Arbiter(8)
        hw.add(0, 1).put(0, [0, 0, 1, 2, 0x51, 0x5c])
        hw.add(1, 1).put(0, [0, 0, 1, 2, 0x10, 0x5c])
        var bus = hw.bus(readOnly: true)
        let id = PMICIdentity.read(&bus, slave: 0)!
        check(id.major == 2 && id.minor == 1 && string(id.name) == "pmk8850")
        check(PMICIdentity.read(&bus, slave: 1) == nil && PMICIdentity.read(&bus, slave: 2) == nil)
    }

    static func gpio(_ hw: Arbiter, _ sid: Int, _ first: Int, _ n: Int, sub: UInt8 = 0x11) -> [Periph] {
        (0..<n).map { i in
            let p = hw.add(sid, first + i)
            p.put(4, [0x10, sub])
            p.put(0x40, [0, 0, 4, 0, 0, 1, 0x80])
            return p
        }
    }

    static func config(_ props: [(String, [UInt8])]) -> PMICPinConfig? {
        var c = PMICPinConfig()
        for (k, v) in props where !c.take(keep(k), keep(v)) { return nil }
        return c
    }

    static func pins() {
        for (m, n) in [("pmk8850", 8), ("pmh0101", 18), ("pmh0104", 8), ("pmh0110", 14), ("pmcx0102", 14), ("pmxr2230", 12), ("pm2250", 10)] {
            check(PMICPins<Bus>.lineCount(compatible: keep("qcom,\(m)-gpio")) == UInt32(n), m)
        }
        check(PMICPinConfig.lineCount(compatible: keep("qcom,spmi-gpio")) == nil)
        check(PMICPinConfig.lineCount(compatible: keep("qcom,pm-gpio")) == nil)
        check(PMICPinConfig.line(named: keep("gpio14")) == 14 && PMICPinConfig.line(named: keep("gpio0")) == nil)
        check(PMICPinConfig.line(named: keep("gpiox")) == nil && PMICPinConfig.line(named: keep("")) == nil)
        check(PMICPinConfig.function(named: keep("func2")) == 3 && PMICPinConfig.function(named: keep("dtest4")) == 9)
        check(config([("power-source", be32(8))]) == nil && config([("qcom,drive-strength", [1])]) == nil)

        let hw = Arbiter(8)
        let g = gpio(hw, 5, 0x88, 14)
        var pins = PMICPins(hw.bus(), slave: 5, base: 0x8800, lines: 14)
        check(pins.read(line: 1) == nil && pins.start() == .success && hw.writes == 0)
        check(pins.lineCount == 14 && pins.read(line: 0) == nil && pins.read(line: 15) == nil)
        check(pins.write(line: 0, high: true) == .invalidArgument && pins.write(line: .max, high: true) == .invalidArgument)

        // The enable pin of the board's 3.3 V rail.
        let rail = config([("function", Array("normal".utf8) + [0]), ("bias-disable", []), ("input-disable", []),
                           ("output-enable", []), ("drive-push-pull", []), ("power-source", be32(1)),
                           ("qcom,drive-strength", be32(3)), ("phandle", be32(9))])!
        check(pins.apply(rail, line: 6) == .success)
        check(Array(g[5].r[0x40...0x46]) == [1, 1, 5, 0, 0, 1, 0x80])
        var supply = FixedRegulator(gpio: pins, line: 14, activeHigh: true, microvolts: 3_300_000, alwaysOn: false)
        check(supply.setEnabled(regulator: 0, true) == .success)
        check(g[13][0x44] == 0x80 && g[13][0x40] == 1 && g[13][0x42] == 5 && pins.read(line: 14) == true)
        check(g[13].log.map { $0.0 } == [0x44, 0x42, 0x40])
        check(supply.setEnabled(regulator: 0, false) == .success && pins.read(line: 14) == false)

        g[0].drive(0, true)
        check(pins.read(line: 1) == true && pins.state(line: 1)?.pull == 4)
        check(pins.configure(line: 1, direction: .input, pull: .up) == .success && g[0][0x42] == 0)
        g[0][0x42] = 1
        check(pins.configure(line: 1, direction: .input, pull: .up) == .success && g[0][0x42] == 1)
        check(pins.selectFunction(line: 2, function: 3) == .success && g[1][0x44] == 3)
        check(pins.configure(line: 2, direction: .output, pull: .down) == .success && g[1][0x44] == 3)
        check(pins.selectFunction(line: 2, function: 10) == .invalidArgument)
        check(pins.apply(config([("drive-open-drain", []), ("qcom,drive-strength", be32(1))])!, line: 3) == .success)
        check(g[2][0x45] == 0x13 && pins.configure(line: 3, direction: .output, pull: .up) == .success && g[2][0x40] == 2)
        check(pins.apply(config([("power-source", be32(2))])!, line: 4) == .invalidArgument && g[3].log.isEmpty)
        check(pins.apply(config([("bias-high-impedance", [])])!, line: 4) == .success && g[3][0x46] == 0)
        check(pins.read(line: 4) == nil && pins.block.status == .notReady)
        check(pins.apply(config([("qcom,analog-pass", [])])!, line: 4) == .success && g[3][0x40] == 3 && g[3][0x46] == 0x80)
        check(pins.apply(PMICPinConfig(), line: 4) == .success && g[3][0x40] == 3)

        var bus = pins.block.bus
        check(pins.configureInterrupt(line: 1, trigger: .edgeBoth, enabled: true) == .success)
        g[0].drive(0, false)
        check(bus.nextPending() == 0x058800 && pins.interrupt(line: 1)?.line == 0x058800)
        check(pins.configureInterrupt(line: 1, trigger: .edgeBoth, enabled: false) == .success && g[0][0x15] == 0)
        check(pins.interrupt(line: 0) == nil && hw.violations == 0)

        var ro = PMICPins(hw.bus(readOnly: true), slave: 5, base: 0x8800, lines: 14)
        check(ro.start() == .success && ro.state(line: 6)?.source == 1)
        check(ro.write(line: 6, high: true) == .denied && ro.block.failedRegister == 0x8d44)
        check(rendered { ro.block.describe("pins", to: &$0) }.contains("slave=5"))

        g[7][5] = 0x77
        check(pins.start() == .unsupported && pins.block.failedValue == 0x7710 && pins.read(line: 1) == nil)
        var none = PMICPins(hw.bus(), slave: 6, base: 0x8800, lines: 4)
        check(none.start() == .unsupported)
        var over = PMICPins(hw.bus(), slave: 5, base: 0xff00, lines: 4)
        check(over.start() == .invalidArgument)
    }

    static func legacyPins() {
        let hw = Arbiter(5)
        let g = gpio(hw, 0, 0xc0, 3, sub: 0x09)
        g[2][5] = 0x0d
        var pins = PMICPins(SPMIPolledHost(hw.bus()), slave: 0, base: 0xc000, lines: 4)
        check(pins.start() == .success && pins.read(line: 4) == nil)
        check(pins.apply(config([("output-high", []), ("function", Array("dtest1".utf8)), ("power-source", be32(7))])!, line: 1) == .success)
        check(g[0][0x40] == 0x29 && g[0][0x41] == 7)
        let s = pins.state(line: 1)!
        check(s.mode == .both && s.high && s.function == 6)
        check(pins.selectFunction(line: 1, function: 4) == .unsupported)
        check(pins.apply(config([("drive-open-drain", [])])!, line: 3) == .unsupported)
        check(pins.configureInterrupt(line: 1, trigger: .edgeBoth, enabled: true) == .unsupported)
        g[1][0x40] = 0x50
        check(pins.state(line: 2) == nil && pins.block.status == .fault)
    }

    static func keys() {
        let hw = Arbiter(8)
        let hlos = hw.add(0, 0x13), pbs = hw.add(0, 0x08, owner: 2), old = hw.add(1, 8)
        hlos[5] = 9; pbs[0x71] = 8
        var bus = hw.bus()
        var key = PMICPowerKey(bus, slave: 0, base: 0x1300, sequencer: 0x800)
        check(key.poll(now: 0) == .none && key.start() == .success && hw.writes == 0)
        check(key.debounceMicroseconds == 15625 && key.code == 116 && key.interrupt?.line == 0x1307)
        check(key.configure(pullUp: true) == .unsupported)
        check(bus.configure(line: 0x1307, trigger: .edgeBoth) == .success && bus.setMasked(line: 0x1307, false) == .success)
        hlos.drive(7, true)
        check(key.poll(now: 1000, interrupted: bus.nextPending() == 0x1307) == .pressed && key.isPressed)
        check(key.poll(now: 2000) == .none)
        hlos.drive(7, false)
        check(key.poll(now: 101_000, interrupted: bus.nextPending() != nil) == .released && key.heldMicroseconds == 100_000)
        check(key.poll(now: 105_000, interrupted: true) == .none)
        check(key.poll(now: 200_000, interrupted: true) == .tapped)
        var reset = PMICPowerKey(bus, slave: 0, base: 0x1300, sequencer: 0x900, kind: .reset)
        hlos.drive(6, true)
        check(reset.start() == .success && reset.isPressed && reset.debounceMicroseconds == 0)

        old[5] = 1
        var legacy = PMICPowerKey(bus, slave: 1, base: 0x800, kind: PMICKeyKind(compatible: keep("qcom,pm8941-pwrkey"))!)
        check(legacy.start() == .success && legacy.debounceMicroseconds == 15625)
        check(legacy.configure(debounceMicroseconds: 32000, pullUp: true) == .success)
        check(old[0x71] == 1 && old[0x70] == 2 && legacy.debounceMicroseconds == 31250)
        check(legacy.configure(debounceMicroseconds: 0, pullUp: true) == .invalidArgument)
        old[5] = 4
        check(legacy.start() == .success && legacy.configure(pullUp: false) == .success && old[0x71] == 8 && old[0x70] == 0)
        var wrong = PMICPowerKey(bus, slave: 1, base: 0x800)
        check(wrong.start() == .unsupported && wrong.block.failedValue == 4)
        check(PMICKeyKind(compatible: keep("gpio-keys")) == nil)
    }

    static func rtc(_ hw: Arbiter, _ t: Int) -> Periph {
        let p = hw.add(0, 0x61)
        p[0x46] = 0x80
        p.put(0x48, le32(t))
        p.onWrite = { [unowned p] o, _ in
            if (0x40..<0x44).contains(o) {
                check(p[0x46] & 0x80 == 0)
                p.put(0x48, Array(p.r[0x40..<0x44]))
            }
        }
        return p
    }

    static func clocks() {
        typealias Clock = PMICClock<Bus>
        let hw = Arbiter(8)
        let p = rtc(hw, 23_020_421), a = hw.add(0, 0x62)
        let bus = hw.bus()
        var ro = Clock(bus, slave: 0, base: 0x6100)
        check(ro.read() == nil && ro.start() == .success && ro.read() == 23_020_421)
        check(ro.write(seconds: 5) == .denied && ro.enable() == .denied && ro.setAlarm(5) == .unsupported)
        ro.setOffset(100)
        check(ro.read() == 23_020_521 && hw.writes == 0)

        // A carry between the bulk read and the recheck forces a second read.
        p.put(0x48, le32(0x1ff))
        var reads = 0
        p.onRead = { o, _ in
            if o == 0x48 { reads += 1; if reads == 2 { p.put(0x48, le32(0x200)) } }
        }
        check(ro.counter() == 0x200 && reads == 3)
        p.onRead = nil

        var c = Clock(bus, slave: 0, base: 0x6100, alarm: 0x6200, mode: .offset, offset: Clock.offset(cell: keep(le32(1000)))!)
        check(c.start() == .success && c.read() == 1512)
        check(c.write(seconds: 1_800_000_000) == .success && c.offsetDirty && c.offset == 1_800_000_000 - 512)
        check(c.read() == 1_800_000_000 && hw.writes == 0)
        check(c.write(seconds: 1 << 32) == .invalidArgument)
        var cell = [UInt8](repeating: 0, count: 4)
        check(withMutableBytes(&cell) { c.storeOffset(cell: $0) } && getLE(cell, 0) == 1_800_000_000 - 512)
        var info = [UInt8](repeating: 0x5a, count: 12)
        check(withMutableBytes(&info) { c.storeOffset(uefi: $0) } && info[4] == 0x5a)
        check(getLE(info, 0) == 1_800_000_000 - 512 - 315_964_800 && Clock.offset(uefi: keep(info)) == c.offset)
        check(Clock.offset(uefi: keep(cell)) == nil && Clock.offset(cell: keep(info)) == nil)
        check(c.write(seconds: 100) == .success && c.read() == 100)

        check(c.setAlarm(4000) == .success && a[0x46] == 0x80 && getLE(a.r, 0x40) == 4412)
        check(c.alarm()?.seconds == 4000 && c.alarm()?.enabled == true)
        check(c.setAlarm(nil) == .success && c.alarm()?.enabled == false)

        a[0x46] = 0x80
        p.log = []
        var direct = Clock(bus, slave: 0, base: 0x6100, alarm: 0x6200, mode: .counter)
        check(direct.start() == .success && direct.write(seconds: 0x1234_5678) == .success)
        check(direct.read() == 0x1234_5678 && p[0x46] == 0x80 && a[0x46] == 0x80 && hw.violations == 0)
        check(p.log.first?.0 == 0x46 && p.log[1] == (0x40, 0) && p.log.last! == (0x46, 0x80))

        p[0x46] = 0
        check(direct.start() == .success && direct.read() == nil && direct.counter() == 0x1234_5678)
        check(direct.enable() == .success && direct.read() == 0x1234_5678)
        var bad = Clock(bus, slave: 0, base: 0x6101)
        check(bad.start() == .invalidArgument)
    }

    static func thermal() {
        let hw = Arbiter(8)
        func alarm(_ pid: Int, _ sub: UInt8, _ major: UInt8 = 0) -> Periph {
            let p = hw.add(1, pid); p.put(0, [0, major, 0, 0, 9, sub]); return p
        }
        let g1 = alarm(0x0a, 8), g2 = alarm(0x0b, 9, 1), g3 = alarm(0x0c, 9, 2), lite = alarm(0x0d, 0xc0), odd = alarm(0x0e, 0x55)
        g1[0x40] = 1; g2[0x40] = 3
        g3.put(0x47, [40, 72, 104])
        lite.put(0x50, [4, 8])
        let bus = hw.bus()
        func open(_ pid: UInt16) -> PMICThermalAlarm<Bus> {
            var t = PMICThermalAlarm(bus, slave: 1, base: pid << 8)
            check(t.start() == .success)
            return t
        }
        func limits(_ t: PMICThermalAlarm<Bus>) -> [Int32] { (1...3).map { t.threshold($0) } }
        var t1 = open(0x0a), t2 = open(0x0b), t3 = open(0x0c), t4 = open(0x0d)
        check(hw.writes == 0 && t1.zoneCount == 1 && t1.temperature(zone: 0) == 37000 && t1.temperature(zone: 1) == nil)
        check(limits(t1) == [110_000, 130_000, 150_000] && limits(t2) == [105_000, 125_000, 155_000])
        check(limits(t3) == [105_000, 125_000, 145_000] && limits(t4) == [125_000, 0, 160_000])
        g1[8] = 2
        check(t1.temperature(zone: 0) == 132_000 && t1.stage == 2)
        g1[8] = 0
        check(t1.temperature(zone: 0) == 108_000)
        for (state, stage) in [(1, 1), (2, 1), (3, 2), (4, 2), (5, 3), (7, 3)] {
            g2[8] = UInt8(state << 4)
            check(t2.temperature(zone: 0) != nil && t2.stage == stage)
        }
        lite[0x10] = 1
        check(t4.temperature(zone: 0) == 127_000)
        check(t3.setThreshold(1, 100_000) == .success && g3[0x47] == 32 && t3.threshold(1) == 100_000)
        check(t3.setThreshold(1, 120_000) == .invalidArgument && t3.setThreshold(4, 100_000) == .invalidArgument)
        check(t1.setThreshold(1, 100_000) == .unsupported && t1.enable() == .success && g1[0x46] == 0x80)
        var bad = PMICThermalAlarm(bus, slave: 1, base: 0xe00)
        check(bad.start() == .unsupported && bad.temperature(zone: 0) == nil)
        odd[4] = 0x10
        check(bad.start() == .unsupported && bad.block.failedRegister == 0xe04)
    }

    static func scratch() {
        let hw = Arbiter(8)
        let p = hw.add(0, 0x71)
        p[0x44] = 4; p[0x48] = 0b0000_0101
        p.put(0xbc, le32(0xdead_beef))
        let bus = hw.bus()
        let reason = PMICCell(offset: 0x48, length: 1, bitOffset: 1, bitCount: 7)
        var ro = PMICScratch(bus, slave: 0, base: 0x7100)
        var out = [UInt8](repeating: 0, count: 128)
        check(withMutableBytes(&out) { ro.read(at: 0x40, into: $0) } == .notReady)
        check(ro.start() == .success && ro.size == 128)
        check(withMutableBytes(&out) { ro.read(at: 0x40, into: $0) } == .success && out == Array(p.r[0x40..<0xc0]))
        check(withMutableBytes(&out) { ro.read(at: 0x41, into: $0) } == .invalidArgument)
        check(ro.value(reason) == 2 && ro.value(PMICCell(offset: 0xbc, length: 4)) == 0xdead_beef)
        check(ro.setValue(1, reason) == .denied && hw.writes == 0)
        for c in [PMICCell(offset: 0x3f, length: 1), PMICCell(offset: 0x50, length: 9), PMICCell(offset: .max, length: 1),
                  PMICCell(offset: 0x50, length: .max), PMICCell(offset: 0x50, length: 1, bitOffset: 4, bitCount: 5),
                  PMICCell(offset: 0x50, length: 1, bitOffset: -1, bitCount: 1)] {
            check(ro.value(c) == nil)
        }
        var rw = PMICScratch(bus, slave: 0, base: 0x7100, writable: true)
        check(rw.start() == .success && rw.setValue(5, reason) == .success && p[0x48] == 0b1011)
        check(rw.setValue(128, reason) == .invalidArgument)
        check(rw.setValue(0, PMICCell(offset: 0x44, length: 1)) == .denied && rw.setValue(0, PMICCell(offset: 0x40, length: 1)) == .denied)
        let wide = PMICCell(offset: 0x60, length: 8)
        check(rw.setValue(.max, wide) == .success && rw.value(wide) == .max)
        p[0x44] = 7
        check(rw.start() == .fault && rw.size == 0)
    }
}
