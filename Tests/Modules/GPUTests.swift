import SwiftOSDriverCore

func w32(_ v: [UInt32]) -> [UInt8] { v.flatMap { le(UInt64($0), 4) } }
func w16(_ v: [Int]) -> [UInt8] { v.flatMap { le16($0) } }
/// Invariant checked on every simulated access, kept out of the check count.
func must(_ c: Bool, _ message: @autoclosure () -> String = "") { if !c { fatalError(message()) } }
func wide(_ lo: UInt32, _ hi: UInt32) -> UInt64 { UInt64(lo) | UInt64(hi) << 32 }

// MARK: - Fixtures

let cxLevels = [0, 16, 64, 128, 192, 256, 320, 384, 416, 448, 452, 0]
let gfxLevels = [0, 56, 64, 128, 192, 224, 256, 320, 384, 416, 448, 452, 456, 464, 0]

func bcm(_ unit: Int, _ width: Int, _ vcd: UInt8) -> [UInt8] { le32(unit) + le16(width) + [vcd, 0] }

func commandDB(skip: String = "") -> CommandDatabase {
    let tables: [(Int, [(String, Int, [UInt8])])] = [
        (3, [("cx.lvl", 0x30000, w16(cxLevels)), ("mx.lvl", 0x30010, w16(cxLevels)), ("gfx.lvl", 0x30050, w16(gfxLevels)),
             ("gmxc.lvl", 0x300d0, w16([0, 16] + gfxLevels.dropFirst()))]),
        (5, [("MC0", 0x50000, bcm(14_000_000, 48, 0)), ("SH0", 0x50004, bcm(14_200_000, 192, 1)),
             ("CN0", 0x50030, bcm(140_000, 4, 5)), ("ACV", 0x50068, bcm(1, 0, 13))]),
    ]
    var head = le32(1) + le32(0x0c03_30db), body: [UInt8] = []
    for (id, all) in tables {
        let entries = all.filter { $0.0 != skip }
        let start = body.count, data = start + entries.count * 24
        var aux: [UInt8] = []
        for (n, address, a) in entries {
            body += Array(n.utf8) + [UInt8](repeating: 0, count: 16 - n.utf8.count) + le32(address) + w16([a.count, aux.count])
            aux += a
        }
        body += aux
        head += w16([id, start, data, entries.count, 0x100]) + [UInt8](repeating: 0, count: 6)
    }
    return CommandDatabase(keep(head + [UInt8](repeating: 0, count: 144 - head.count) + body))!
}

func block(_ a: UInt32, _ data: [UInt32]) -> [UInt8] { w32([a, UInt32(data.count * 4), 0xdead_beef, 0xdead_beef] + data) }
func reserve(_ a: UInt32, _ n: UInt32, _ type: UInt32 = 1) -> [UInt8] { w32([a, 0, type, n]) }

func gmuImage(version: UInt32 = 0x5002_0026) -> [UInt8] {
    reserve(0, 0x210) + reserve(0x4000, 0x3000) + reserve(0x10_0000, 0x2000) + reserve(0x1000_4000, 0x2edc)
        + reserve(0x6000_0000, 0x1000, 7) + reserve(0x6000_1000, 0x3000, 7)
        + block(0, [0x1111_0000, 0x1111_0001]) + block(0x4000, [0x2222_0000, 0x2222_0001])
        + block(0x10_1000, [0x3333_0000]) + block(0x1000_7fdc, [7, version, 9])
}

/// Relocatable ELF32 with a header segment, one payload, and a hash table.
func zapImage() -> [UInt8] {
    let head = 52 + 3 * 32
    var out = [UInt8](repeating: 0, count: head)
    out.replaceSubrange(0..<7, with: [0x7f, 0x45, 0x4c, 0x46, 1, 1, 1])
    putLE(&out, 16, 2, 2); putLE(&out, 18, 164, 2); putLE(&out, 20, 1)
    putLE(&out, 28, 52); putLE(&out, 42, 32, 2); putLE(&out, 44, 3, 2)
    let segs: [[Int]] = [
        [0, 0, 0, 0, head, 0, 0x0700_0000, 0],
        [1, head, 0x5000, 0x5000, 8, 0x100, 0x0800_0007, 0x1000],
        [0, head + 8, 0, 0, 8, 8, 0x0200_0000, 0],
    ]
    for (i, s) in segs.enumerated() { for (k, v) in s.enumerated() { putLE(&out, 52 + i * 32 + k * 4, v) } }
    return out + [1, 2, 3, 4, 5, 6, 7, 8] + [0xde, 0xad, 0xbe, 0xef, 1, 2, 3, 4]
}

func firmwareSet() -> MockFirmware {
    MockFirmware([
        "qcom/gen80100_gmu.bin": gmuImage(),
        "qcom/gen80100_sqe.fw": w32([0xffff_ffff, 0xaaaa_0001, 0xaaaa_0002, 3, 4]),
        "qcom/gen80100_aqe.fw": w32([0xffff_ffff, 0xbbbb_0001, 0xbbbb_0002, 3, 4]),
        "qcom/glymur/gen80100_zap.mbn": zapImage(),
    ])
}

// MARK: - Simulated hardware

final class Power: DeviceResources {
    let inner = MockResources()
    var cx = false
    var clocks: Set<String> = []
    var cycles = 0
    var onChange: (() -> Void)?
    func setClock(named name: UnsafeRawBufferPointer, on: Bool) -> DriverStatus {
        let s = inner.setClock(named: name, on: on)
        if s == .success { if on { check(cx, "clock before power"); clocks.insert(string(name)) } else { clocks.remove(string(name)) } }
        return s
    }
    func setClockRate(_ name: StaticString, hertz: UInt64) -> UInt64? { inner.setClockRate(name, hertz: hertz) }
    func setReset(_ name: StaticString, asserted: Bool) -> DriverStatus { .unsupported }
    func setSupply(_ name: StaticString, on: Bool) -> DriverStatus { .unsupported }
    func setSupplyVoltage(_ name: StaticString, minimumMicrovolts: UInt32, maximumMicrovolts: UInt32) -> DriverStatus { .unsupported }
    func setPowerDomain(_ name: StaticString, on: Bool) -> DriverStatus {
        let s = inner.setPowerDomain(name, on: on)
        guard s == .success else { return s }
        if string(name) == "cx" {
            if cx && !on { check(clocks.isEmpty, "clocks left on"); cycles += 1; onChange?() }
            cx = on
        } else { check(!on, "host must not raise gx") }
        return s
    }
    func setPin(_ name: StaticString, active: Bool) -> DriverStatus { .unsupported }
    func pin(_ name: StaticString) -> Bool? { nil }
    func selectPins(_ state: StaticString) -> DriverStatus { .unsupported }
}

final class SMMU: AdrenoIOMMU {
    struct Map { var at: UInt64, phys: UInt64, len: UInt64, access: UInt8, priv: Bool }
    let power: Power
    var kind = IOMMUKind.armSMMUv2
    var pageSize: UInt64 = 4096
    var maps: [UInt32: [Map]] = [:]
    var streams: [UInt32: UInt32] = [:]
    var next: UInt32 = 10
    var bank: UInt32?
    var programmed = false
    var restores = 0
    var fault: AdrenoTranslationFault?
    var sharedBase: UInt64?
    var failAttach = false, failRestore = false, noHome = false
    var limit = 100

    init(_ p: Power) { power = p; p.onChange = { [unowned self] in self.programmed = false } }

    func live() { must(power.cx, "SMMU touched without power") }
    func root(_ d: UInt32) -> UInt64 { 0x1_0000_0000 + UInt64(d) * 0x1000 }
    func domain(root r: UInt64) -> UInt32? { maps.keys.first { root($0) == r } }

    func createDomain() -> UInt32? {
        guard maps.count < limit else { return nil }
        next += 1; maps[next] = []; return next
    }
    func destroyDomain(_ d: UInt32) -> DriverStatus {
        live()
        check(bank != d || !programmed, "destroyed the live table")
        return maps.removeValue(forKey: d) == nil ? .invalidArgument : .success
    }
    func attach(stream: UInt32, to d: UInt32) -> DriverStatus {
        live()
        if failAttach { return .fault }
        if stream == 0 { check(streams.isEmpty, "GPU domain attaches first") }
        streams[stream] = d
        return .success
    }
    func detach(stream: UInt32) -> DriverStatus { streams.removeValue(forKey: stream) == nil ? .invalidArgument : .success }
    func add(_ d: UInt32, _ m: Map) -> DriverStatus {
        guard let list = maps[d] else { return .invalidArgument }
        if list.contains(where: { m.at < $0.at + $0.len && $0.at < m.at + m.len }) { return .invalidArgument }
        maps[d]!.append(m)
        return .success
    }
    func map(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        add(domain, Map(at: deviceAddress, phys: physicalAddress, len: length, access: access.bits, priv: false))
    }
    func mapPrivileged(domain: UInt32, deviceAddress: UInt64, physicalAddress: UInt64, length: UInt64, access: IOMMUAccess) -> DriverStatus {
        add(domain, Map(at: deviceAddress, phys: physicalAddress, len: length, access: access.bits, priv: true))
    }
    func unmap(domain: UInt32, deviceAddress: UInt64, length: UInt64) -> DriverStatus {
        guard let i = maps[domain]?.firstIndex(where: { $0.at == deviceAddress }) else { return .invalidArgument }
        maps[domain]!.remove(at: i)
        return .success
    }
    func invalidate(domain: UInt32) -> DriverStatus { live(); return maps[domain] == nil ? .invalidArgument : .success }
    func translation(domain d: UInt32) -> AdrenoTranslation? {
        if noHome && d == streams[0] { return nil }
        return maps[d] == nil ? nil : AdrenoTranslation(root: root(d), asid: UInt16(d))
    }
    func restore(domain d: UInt32) -> DriverStatus {
        live()
        if failRestore { return .fault }
        restores += 1; programmed = true; bank = d; fault = nil
        return .success
    }
    func takeFault(domain: UInt32) -> AdrenoTranslationFault? { defer { fault = nil }; return fault }

    func find(_ d: UInt32, _ a: UInt64) -> Map? {
        if let s = sharedBase, a >= s, a < s + 0x100_0000, let home = streams[0] {
            return maps[home]?.first { a >= $0.at && a < $0.at + $0.len }
        }
        return maps[d]?.first { a >= $0.at && a < $0.at + $0.len }
    }
}

final class Platform: AdrenoPlatform {
    var log: [String] = []
    var secure = DriverStatus.success, aperture = DriverStatus.success, zap = DriverStatus.success, aoss = DriverStatus.success
    var onZap: (() -> Void)?
    func initializeSecureRegisters(_ r: UInt32) -> DriverStatus { log.append("secure \(r)"); return secure }
    func openTranslationAperture(bank: UInt32) -> DriverStatus { log.append("aperture \(bank)"); return aperture }
    func startZapShader(_ image: FirmwareELF, region: DMABuffer, metadata: DMABuffer) -> DriverStatus {
        log.append("zap"); check(metadata.length >= 4096)
        if zap == .success { onZap?() }
        return zap
    }
    func sendAlwaysOn(_ text: StaticString) -> DriverStatus { log.append(string(text)); return aoss }
}

typealias GPU = AdrenoGPU<MockRegs, MockClock, Power, MockDMA, SMMU, Platform>

final class Machine {
    let gpu = MockRegs(0x6c000), gmu = MockRegs(0x32000), side = MockRegs(0x2000)
    let clock = MockClock(), power = Power(), mem = MockDMA(), platform = Platform()
    let smmu: SMMU
    var firmware = firmwareSet()
    var translate: ((Bool, UInt64, Bool, Bool) -> UInt64?)!

    // Management unit.
    var gmuRunning = false, hfiUp = false, started = false, held = false, gx = false, rscAsleep = false
    var messages: [[UInt32]] = []
    var boots = 0, wakes = 0, holds = 0
    var hfi: UInt64 = 0

    // Core.
    var piped: [UInt64: UInt32] = [:]
    var cpRunning = false, cpReady = false, secure = true, hypervisor = false, zapLoaded = false
    var rptr: UInt32 = 0, wptr: UInt32 = 0
    var halted = false
    var thread: UInt32 = 3
    var initPacket: [UInt32] = []
    var switches = 0, executed = 0
    var ticks: UInt64 = 0x1_0000_0000
    var fenceAddress: UInt64 = 0
    var interrupts = 0

    // Injected trouble.
    var noBoot = false, noHFI = false, noAck = false, noHandshake = false, noGate = false, stuckGX = false
    var reject: [UInt32: UInt32] = [:]
    var noise = false, garbage = false
    var paused = false, hang = false, stallInit = false, dropWrites = 0
    var breakOp: UInt32 = 0, breakAlso: UInt32 = 0

    init() {
        smmu = SMMU(power)
        translate = { [unowned self] isGPU, a, write, user in
            let s = self.smmu
            must(s.programmed, "translation before SMMU restore")
            guard let d = isGPU ? s.bank : s.streams[5], let m = s.find(d, a) else { return nil }
            if write && m.access & 2 == 0 || user && m.priv { return nil }
            return m.phys + (a - m.at)
        }
        self[0x1f7e8] = 3
        self[0x1f800] = 1
        for i in 0..<10 { self[0x1434a + UInt32(i) * 0xa8] = 1 }
        side[0x87 * 4] = 0xf
        gpu.onWrite = { [unowned self] o, v in self.wrote(UInt32(o / 4), v) }
        gmu.onWrite = { [unowned self] o, v in self.wrote(0x1b000 + UInt32(o / 4), v) }
        gpu.onRead = { [unowned self] o in self.read(UInt32(o / 4)) }
        gmu.onRead = { [unowned self] o in self.read(0x1b000 + UInt32(o / 4)) }
        platform.onZap = { [unowned self] in self.zapLoaded = true }
        clock.step = 2000
    }

    subscript(_ r: UInt32) -> UInt32 {
        get { r >= 0x1b000 ? gmu[UInt64(r - 0x1b000) * 4] : gpu[UInt64(r) * 4] }
        set { if r >= 0x1b000 { gmu[UInt64(r - 0x1b000) * 4] = newValue } else { gpu[UInt64(r) * 4] = newValue } }
    }
    func reg64(_ r: UInt32) -> UInt64 { wide(self[r], self[r + 1]) }
    var pipe: UInt32 { (self[0x81c] >> 12) & 0xf }
    func isPiped(_ r: UInt32) -> Bool { [0x84d, 0x84e, 0x8b3, 0x8b4, 0x8b7, 0x8b8].contains(r) || (0x8a0..<0x8b0).contains(r) || (0x8000..<0xae00).contains(r) }
    func piped(_ p: UInt32, _ r: UInt32) -> UInt32 { piped[UInt64(p) << 32 | UInt64(r)] ?? 0 }

    func access(_ r: UInt32) {
        must(power.cx && power.clocks.count == 6, "register \(String(r, radix: 16)) without power")
        let always = r >= 0x14000 || (0x3c00..<0x3d00).contains(r)
        must(always || gx, "core register \(String(r, radix: 16)) while off")
    }
    func read(_ r: UInt32) -> UInt32? {
        access(r)
        if r == 0x1f7e8 { return gx ? 0 : 3 }
        if isPiped(r) { return piped(pipe, r) }
        return nil
    }

    func wrote(_ r: UInt32, _ v: UInt32) {
        access(r)
        if isPiped(r) { must(pipe != 0 && pipe != 3); piped[UInt64(pipe) << 32 | UInt64(r)] = v; return }
        switch r {
        case 0x23b07:
            if v == 1 { check(gmuRunning == false || self[0x1f800] == 1); rscAsleep = true; self[0x14004] = 1 << 16 }
            if v == 2 { check(rscAsleep); rscAsleep = false; wakes += 1; self[0x23b08] = 2; self[0x14004] = 0 }
            if v == 0 { self[0x23b08] = 0 }
        case 0x23b04: self[0x23b05] &= ~v
        case 0x1f991: self[0x1f992] &= ~v
        case 0x23b14: self[0x23b13] &= ~v
        case 0x1f800:
            if v == 1 { gmuRunning = false; hfiUp = false; started = false; held = false; self[0x1f980] = 0 }
            else { boot() }
        case 0x1f986:
            check(gmuRunning)
            if !noHFI { hfiUp = true; self[0x1f980] = 1 }
        case 0x1f994:
            must(hfiUp)
            switch v {
            case 1: serve()
            case 1 << 30:
                check(started && !held)
                if !noHandshake { held = true; holds += 1; gx = true; self[0x1f992] |= 1 << 31 }
            case 1 << 31: check(held); held = false
            default: check(false, "unknown doorbell")
            }
        case 0x3c45: self[0x3c46] = v
        case 0xa: self[0xb] = v
        case 0x61: self[0x6a] &= ~v
        case 0x9c: if !noGate { self[0x9f] = 1 }
        case 0x815:
            if v == 1 {
                check(held && self[0x802] == 0x20c)
                check(k32(reg64(0x816)) == 0xaaaa_0001 && k32(reg64(0x818)) == 0xbbbb_0001, "microcode")
                cpRunning = true; cpReady = false; halted = false; self[0x12] = 0; secure = true; rptr = 0; wptr = 0; thread = 3
            } else { cpRunning = false }
        case 0x807:
            must(cpRunning)
            if dropWrites > 0 { dropWrites -= 1; self[0x23b13] = 1; return }
            self[0x23b13] = 0
            wptr = v
            run()
        case 0xf400:
            check(!hypervisor && cpReady && v == 0, "trust register")
            secure = false
        default: break
        }
    }

    // MARK: Management unit model

    func g(_ a: UInt64) -> UInt64 {
        guard let p = translate(false, a, false, false) else { fatalError("GMU fault at \(String(a, radix: 16))") }
        return p
    }
    func g32(_ a: UInt64) -> UInt32 { mem.r32(g(a)) }
    func gset(_ a: UInt64, _ v: UInt32) { mem.w32(g(a), v) }

    func boot() {
        check(!rscAsleep, "boot with sleeping sequencer")
        check(self[0x1f801] == 2 && self[0x1f82d] == 0x4052 && self[0x1f9ca] == 0x0801_0100 && self[0x1f984] == 1)
        check(self[0x23b11] == 0x80c8_08c0 && self[0x3c00] == 0x2002_3000 && self[0x3c03] == 0x7_1e20 && self[0x1f50b] == 0x33)
        check(self[0x1f400] == 1 && self[0x1f401] == 1 && self[0x1f40f] == 1 && self[0x1f7ec] == 1 && self[0x1f7ed] == 1)
        check(self[0x1b401] == 0x1111_0001 && self[0x1d3f7] == 7)
        check(g32(0x4004) == 0x2222_0001 && g32(0x10_1000) == 0x3333_0000 && g32(0x10_0000) == 0)
        gset(0x10_0000, 0x55)
        for a: UInt64 in [0x6000_0000, 0x6000_3ffc, 0x6040_0000, 0x6040_6ffc] { gset(a, 1) }
        let log = UInt64(self[0x1f9c8] & ~0xfff)
        check(self[0x1f9c8] & 0xff == 3 && log >= 0x6000_0000 && log < 0x8000_0000)
        gset(log + 0x3ffc, 1)
        hfi = UInt64(self[0x1f985])
        check((0..<6).map { g32(hfi + $0 * 4) } == [0, 168, 6, 12, 3, 3])
        for q: UInt64 in 0..<3 {
            let h = (0..<12).map { g32(hfi + 24 + q * 48 + $0 * 4) }
            check(h == [1, UInt32(hfi) + 4096 * UInt32(q + 1), 0xa00 | UInt32(q), 1024, 0, 0, 1, 1, 1, 0, 0, 0])
        }
        boots += 1
        messages = []
        guard !noBoot else { return }
        gmuRunning = true
        self[0x1f81c] = self[0x1d3f8] <= 0x2001_0004 ? 0xbabe_face : 0x100
    }

    func field(_ q: UInt64, _ f: UInt64) -> UInt64 { hfi + 24 + q * 48 + f * 4 }

    func post(_ id: UInt32, _ body: [UInt32]) {
        let base = UInt64(g32(field(1, 1)))
        var w = g32(field(1, 11))
        let m = [id | UInt32(body.count + 1) << 8 | 1 << 16] + body
        for i in 0..<((m.count + 3) & ~3) {
            gset(base + UInt64(w) * 4, i < m.count ? m[i] : 0xfafa_fafa)
            w = (w + 1) % 1024
        }
        gset(field(1, 11), w)
        self[0x1f992] |= 1
    }

    func serve() {
        let base = UInt64(g32(field(0, 1)))
        var r = g32(field(0, 10))
        let w = g32(field(0, 11))
        must(r != w && w % 4 == 0)
        let h = g32(base + UInt64(r) * 4)
        let n = Int((h >> 8) & 0xff)
        var m: [UInt32] = []
        for i in 0..<((n + 3) & ~3) {
            let v = g32(base + UInt64(r) * 4)
            if i < n { m.append(v) } else { must(v == 0xfafa_fafa) }
            r = (r + 1) % 1024
        }
        must(r == w)
        gset(field(0, 10), r)
        messages.append(m)
        if noAck { return }
        if garbage { gset(UInt64(g32(field(1, 1))), 0); gset(field(1, 11), 4); return }
        if noise { post(100, [0x77, 0, 0]); post(126, [h ^ (1 << 25), 9]) }
        let id = h & 0xff
        let err = reject[id] ?? 0
        if err == 0 {
            switch id {
            case 15: check(m[2] == 1 ? m.count == 7 + Int(m[3]) * 3 + Int(m[5 + Int(m[3]) * 3]) * 2 : m.count == 37)
            case 3: check(m.count == 160)
            case 7: check(m.count == 37)
            case 8: check(m.count == 14)
            case 11: check(m.count == 4 && m[1] != 9, "IFPC stays off")
            case 14: check(m.count == 2)
            case 10: check(m.count == 1); started = true
            case 30: must(started && m.count == 4 && m[1] == 1 && m[2] > 0 && m[3] > 0)
            case 33:
                check(m.count == 3 && !held)
                if !stuckGX { gx = false; cpRunning = false }
            default: check(false, "unknown message \(id)")
            }
        }
        post(126, [h, err])
    }

    var ids: [UInt32] { messages.map { $0[0] & 0xff } }
    func message(_ id: UInt32) -> [UInt32] { messages.last { $0[0] & 0xff == id }! }

    // MARK: Command processor model

    struct Fault: Error {}

    func k32(_ a: UInt64) -> UInt32 {
        guard let p = translate(true, a, false, false) else { fatalError("kernel fetch fault at \(String(a, radix: 16))") }
        return mem.r32(p)
    }
    func kset(_ a: UInt64, _ v: UInt32) {
        guard let p = translate(true, a, true, false) else { fatalError("kernel write fault at \(String(a, radix: 16))") }
        mem.w32(p, v)
    }
    func user(_ a: UInt64, _ write: Bool) throws -> UInt64 {
        if let p = translate(true, a, write, true) { return p }
        smmu.fault = AdrenoTranslationFault(address: a, root: smmu.root(smmu.bank ?? 0), status: 0x402)
        throw Fault()
    }

    func run() {
        let ring = reg64(0x800)
        if stallInit && !cpReady { return }
        while rptr != wptr && !halted {
            if paused && cpReady && !secure { return }
            let p = PM4.decode(k32(ring + UInt64(rptr) * 4))!
            let b = (0..<p.count).map { k32(ring + UInt64((Int(rptr) + 1 + $0) % 8192) * 4) }
            if p.target == 0x3f && !p.isRegister && hang { self[0x6a] |= 1 << 23; self[0x12] = 0x800000; return }
            do {
                if p.isRegister { self[p.target] = b[0] } else { try exec(p.target, b, user: false) }
            } catch { halted = true; return }
            rptr = (rptr + 1 + UInt32(p.count)) % 8192
            self[0x806] = rptr
            kset(reg64(0x804), rptr)
            kset(reg64(0x808), rptr)
        }
    }

    func exec(_ op: UInt32, _ b: [UInt32], user u: Bool) throws {
        func rd(_ a: UInt64) throws -> UInt32 { u ? mem.r32(try user(a, false)) : k32(a) }
        func wr(_ a: UInt64, _ v: UInt32) throws { if u { mem.w32(try user(a, true), v) } else { kset(a, v) } }
        if op == 0x17 { if b[0] & 3 != 0 { thread = b[0] & 3 }; return }
        if u {
            must(thread == 1, "user work runs on the render thread")
            if op == breakOp || op == breakAlso { return }
        }
        switch op {
        case 0x48:
            check(!u && b.count == 7 && b[0] == 0x14b && b[1] == 3 && b[2] == 0x2000_0000 && b[3] == 2 && b[6] == 1 << 31)
            initPacket = b; cpReady = true
        case 0x66:
            check(!u && hypervisor && zapLoaded && b == [0]); secure = false
        case 0x12, 0x13, 0x10, 0x26: must(b.isEmpty)
        case 0x73:
            must(b.count == 5 && b[0] == 1 << 30)
            try wr(wide(b[1], b[2]), try rd(wide(b[3], b[4])))
        case 0x1f: must(b == [0xf])
        case 0x65: must(b == [0x101] || b == [0x100])
        case 0x3c: must(b == [3, 0x19f, 0, 1, 1, 0] && self[0x449] == 1 && self[0x5e8] == 1)
        case 0x53:
            must(!u && thread == 1 && b.count == 4 && b[2] == 0 && b[3] == 0)
            let d = smmu.domain(root: wide(b[0], b[1] & 0xffff))!
            must(b[1] >> 16 == d)
            smmu.bank = d; switches += 1
        case 0x14:
            must(b[0] == 0 && Int32(bitPattern: k32(wide(b[1], b[2])) &- b[3]) >= 0, "wait on a future fence")
        case 0x46:
            if b[0] & (1 << 27) != 0 {
                must(b.count == 4 && b[0] & 0xff == 0x31)
                kset(wide(b[1], b[2]), b[3])
                if thread == 1 { fenceAddress = wide(b[1], b[2]) }
                if b[0] >> 31 == 1 { interrupts += 1; self[0x6a] |= 1 << 20 }
            } else { must(b.count == 1 && [0x18, 0x19, 0x26, 0x33].contains(b[0])) }
        case 0x3d:
            for i in 2..<b.count { try wr(wide(b[0], b[1]) + UInt64(i - 2) * 4, b[i]) }
        case 0x75:
            must(b.count == 5)
            let s = wide(b[1], b[2]), d = wide(b[3], b[4]), n = UInt64(b[0]) * 4
            must(s + n <= d || d + n <= s)
            for i in stride(from: UInt64(0), to: n, by: 4) { try wr(d + i, try rd(s + i)) }
        case 0x3e:
            must(b[0] == 0x4008_08e7)
            ticks += 50
            try wr(wide(b[1], b[2]), UInt32(truncatingIfNeeded: ticks)); try wr(wide(b[1], b[2]) + 4, UInt32(ticks >> 32))
        case 0x3f:
            must(!u && cpReady && !secure && thread == 3)
            let a = wide(b[0], b[1])
            var words: [UInt32] = []
            for i in 0..<b[2] { words.append(mem.r32(try user(a + UInt64(i) * 4, false))) }
            var i = 0
            while i < words.count {
                guard let p = PM4.decode(words[i]), !p.isRegister, i + p.count < words.count else {
                    self[0x6a] |= 1 << 9; self[0x8b5] = 1 << 16; piped[1 << 32 | 0x8b7] = 0x100
                    throw Fault()
                }
                try exec(p.target, Array(words[(i + 1)..<(i + 1 + p.count)]), user: true)
                i += 1 + p.count
            }
            must(thread == 3)
            executed += 1
        default: must(false, "unknown packet \(op)")
        }
    }

    // MARK: Driver construction

    func make(_ c: AdrenoConfiguration = AdrenoConfiguration(secureExit: .direct), votes: AdrenoVotes? = nil, storage: Int? = nil) -> GPU? {
        var a = arena(storage ?? GPU.storageBytes(c))
        return GPU(gpu: gpu, gmu: gmu, side: side, resources: power, dma: mem, iommu: smmu, platform: platform, clock: clock,
                   firmware: firmware, votes: votes ?? AdrenoVotes(rails: AdrenoRails(commandDB())!)!, configuration: c, arena: &a)
    }

    func up(_ c: AdrenoConfiguration = AdrenoConfiguration(secureExit: .direct)) -> GPU {
        var g = make(c)!
        let s = g.powerUp()
        check(s == .success, rendered { g.diagnostics.describe(&$0) })
        return g
    }

    func client(_ g: inout GPU, _ value: UInt32 = 0x1234) -> Client {
        let c = Client(id: g.createContext()!, cmd: mem.allocate(bytes: 4096, alignment: 4096)!, data: mem.allocate(bytes: 4096, alignment: 4096)!)
        check(g.map(context: c.id, address: c.cmdAt, physical: c.cmd.physical, length: 4096, access: .read) == .success)
        check(g.map(context: c.id, address: c.dataAt, physical: c.data.physical, length: 4096, access: .readWrite) == .success)
        c.build { $0.write(c.dataAt, value) }
        return c
    }
}

final class Client {
    let id: UInt32, cmd: DMABuffer, data: DMABuffer
    let cmdAt: UInt64 = 0x1_0000_0000, dataAt: UInt64 = 0x1_0001_0000
    var length: UInt32 = 0
    init(id: UInt32, cmd: DMABuffer, data: DMABuffer) { self.id = id; self.cmd = cmd; self.data = data }
    func build(_ f: (inout AdrenoCommands) -> Void) {
        var b = AdrenoCommands(cmd.cpu)!
        f(&b)
        length = b.finish()!
    }
    func sub(_ fence: UInt64, queue: UInt16 = 0) -> ComputeSubmission {
        ComputeSubmission(context: id, queue: queue, commands: cmdAt, length: length, fence: fence)
    }
    func word(_ i: Int = 0) -> UInt32 { Bytes.r32(Bytes.frozen(data.cpu), i * 4) }
}

// MARK: - Tests

func testVotes() {
    let rails = AdrenoRails(commandDB())!
    check(AdrenoRails(commandDB(skip: "ACV")) == nil && AdrenoRails(commandDB(skip: "gfx.lvl")) == nil)
    let v = AdrenoVotes(rails: rails)!
    check(v.gpuCount == 13 && v.gmuCount == 5 && v.bandwidthCount == 6)
    check(v.bandwidthAddresses == AdrenoBandwidthRow(0x50004, 0x50000, 0x50068) && v.configAddress == 0x50030)
    check(v.gpuLevel(0) == AdrenoGPULevel(kilohertz: 0, vote: 0, dependency: 0xffff_ffff, bandwidth: 0))
    // 310 MHz: gfx corner 1, gmxc corner 2, mx corner 2.
    check(v.gpuLevel(1) == AdrenoGPULevel(kilohertz: 310_000, vote: 0x0038_0201, dependency: 0x0fff_c2ff, bandwidth: 1))
    // 1850 MHz is above the mx table, which clamps to its last corner.
    check(v.gpuLevel(12) == AdrenoGPULevel(kilohertz: 1_850_000, vote: 0x01c8_0d0c, dependency: 0x0fff_caff, bandwidth: 5, adaptiveClock: 0x8828_5ffd))
    check(v.gmuLevel(1) == AdrenoGMULevel(kilohertz: 575_000, vote: 0x0040_0202))
    check(v.bandwidthRow(0) == AdrenoBandwidthRow(0x4000_0000, 0x4000_0000, 0x4000_0000))
    // 2136719 * 192 / 16 * 1000 / 14.2e6 = 1805; * 48 / 4 * 1000 / 14e6 = 1831.
    check(v.bandwidthRow(1) == AdrenoBandwidthRow(0x6000_0000 | 1805 << 14 | 1805, 0x6000_0000 | 1831 << 14 | 1831, 0x6000_0000))
    check(v.bandwidthRow(4)!.c == 0x6000_0004 && v.bandwidthRow(5)!.a == 0x6000_0000 | 15716 << 14 | 15716)
    check(v.gpuLevel(13) == nil && v.gmuLevel(-1) == nil && v.bandwidthRow(6) == nil)
    check(v.level(atMost: 0) == 1 && v.level(atMost: 600_000) == 3 && v.level(atMost: .max) == 12)
    check(AdrenoVotes(rails: rails, speedFuse: 284)!.gpuCount == 10 && AdrenoVotes(rails: rails, speedFuse: 357)!.gpuCount == 12)

    var r2 = AdrenoRails(commandDB(skip: "gmxc.lvl"))!
    check(AdrenoVotes(rails: r2)!.gpuLevel(1)!.vote == 0x0038_0201)
    r2.gbx = RPMhResource(name: keep("gbx.lvl"), address: 0x30080, auxiliary: keep(w16([0, 64, 512])))
    check(AdrenoVotes(rails: r2)!.gpuLevel(1)!.dependency == 0x0c1f_c2ff)

    func custom(_ g: [AdrenoOperatingPoint], _ m: [AdrenoOperatingPoint] = [AdrenoOperatingPoint(kilohertz: 500_000, level: 64)]) -> AdrenoVotes? {
        g.withUnsafeBufferPointer { gp in m.withUnsafeBufferPointer { AdrenoVotes(rails: rails, gpu: gp, gmu: $0) } }
    }
    let p1 = AdrenoOperatingPoint(kilohertz: 100, level: 60, kilobytesPerSecond: 5000)
    let p2 = AdrenoOperatingPoint(kilohertz: 200, level: 128, kilobytesPerSecond: 1000)
    let c = custom([p1, p2])!
    check(c.gpuLevel(1)!.bandwidth == 2 && c.gpuLevel(2)!.bandwidth == 1 && c.gpuLevel(1)!.vote >> 16 == 64)
    check(custom([]) == nil && custom([p2, p1]) == nil && custom([p1], []) == nil)
    check(custom([AdrenoOperatingPoint(kilohertz: 100, level: 900, kilobytesPerSecond: 1)]) == nil)
    check(custom([AdrenoOperatingPoint(kilohertz: 100, level: 64)]) == nil)
    check(custom((1...16).map { AdrenoOperatingPoint(kilohertz: $0, level: 64, kilobytesPerSecond: 1) }) == nil)
    var bad = rails
    bad.mc0.auxiliary = keep([1, 2])
    check(AdrenoVotes(rails: bad) == nil)
    bad = rails; bad.gfx.auxiliary = keep([UInt8]())
    check(AdrenoVotes(rails: bad) == nil)

    func raw(_ g: [AdrenoGPULevel], _ m: [AdrenoGMULevel], _ b: [AdrenoBandwidthRow]) -> AdrenoVotes? {
        g.withUnsafeBufferPointer { gp in m.withUnsafeBufferPointer { mp in b.withUnsafeBufferPointer {
            AdrenoVotes(gpu: gp, gmu: mp, bandwidth: $0, addresses: AdrenoBandwidthRow(1, 2, 3), configAddress: 4)
        } } }
    }
    let g = [AdrenoGPULevel(kilohertz: 0, vote: 0, dependency: 0, bandwidth: 0), AdrenoGPULevel(kilohertz: 9, vote: 5, dependency: 6, bandwidth: 1)]
    let m = [AdrenoGMULevel(kilohertz: 0, vote: 0), AdrenoGMULevel(kilohertz: 8, vote: 7)]
    let b = [AdrenoBandwidthRow(0, 0, 0x4000_0000), AdrenoBandwidthRow(1, 2, 0x6000_0000)]
    check(raw(g, m, b) != nil && raw([g[1], g[1]], m, b) == nil && raw(g, m, [b[0]]) == nil && raw(g, m, [AdrenoBandwidthRow(0, 0, 0), b[1]]) == nil)
    let mach = Machine()
    var dd = mach.make(votes: raw(g, m, b)!)!
    check(dd.powerUp() == .success)
    check(Array(mach.messages[0].dropFirst()) == [0, 1, 2, 3, 0, 0, 0, 5, 6, 9, 2, 2, 0, 0, 7, 8])
    check(mach.message(3)[5] == 4 && !dd.diagnostics.adaptiveClock)
}

func testBringUp() {
    let m = Machine()
    m.noise = true
    var g = m.up()
    check(g.isRunning && g.diagnostics.step == .running && g.diagnostics.gmuVersion == 0x5002_0026 && g.diagnostics.gmuError == 0x77)
    check(m.power.inner.log.first == "domain cx on" && m.power.clocks == ["ahb", "gmu", "cxo", "memnoc", "hub", "rscc"])
    check(m.power.inner.rates["gmu"] == 575_000_000 && m.power.inner.rates["hub"] == 200_000_000)
    check(m.smmu.streams[0] == m.smmu.streams[1] && m.smmu.streams[5] != m.smmu.streams[0])
    check(m.smmu.find(m.smmu.streams[5]!, 0x4000)!.priv && !m.smmu.find(m.smmu.streams[5]!, m.hfi)!.priv)
    check(m.smmu.find(m.smmu.streams[5]!, 0x8000) == nil, "only declared memory is backed")

    check(m.ids == [15, 3, 11, 7, 11, 8, 11, 15, 14, 10, 30])
    let perf = m.messages[0]
    check(Array(perf[1...10]) == [0, 1, 13, 3, 0, 0xffff_ffff, 0, 0x0038_0201, 0x0fff_c2ff, 310_000])
    check(Array(perf[44...49]) == [5, 2, 0, 0, 0x0040_0202, 575_000])
    let bw = m.message(3)
    check(Array(bw[1...6]) == [6, 1, 3, 1, 7, 0x50030] && bw[12] == 0x4000_0000 && bw[18] == 0x6000_0001)
    check(Array(bw[24...26]) == [0x50004, 0x50000, 0x50068] && bw[32] == 0x4000_0000 && bw[40 + 3 * 8 + 2] == 0x6000_0004)
    let acd = m.message(7)
    check(Array(acd[1...5]) == [1, 0x1ff8, 1, 10, 0xe02d_5ffd])
    check(m.messages.filter { $0[0] & 0xff == 11 }.map { $0[1] } == [12, 21, 32])
    check(m.message(8)[1] == 0x2_0001 && Array(m.messages[7][1...6]) == [0, 10, 4, 8, 0, 1])
    check(Array(m.message(30)[1...]) == [1, 3, 3] && g.kilohertz == 572_000)
    check(m.platform.log == ["secure 13", "{class: gpu, res: acd, val: 1}", "aperture 0"])

    check(m.holds == 1 && !m.held && !m.secure && m.pipe == 0)
    check(m[0x814] == 0x101 && m.piped(1, 0x8702) == 0x800 && m.piped(2, 0x8702) == 0x800 && m.piped(2, 0x8f01) == 0)
    check(m[0x2f] == 0x40cf_ffff && m[0x62] == 0x33d2_83c2 && m[0x8b6] == 0x7f_007f && m.reg64(0xf08) == 64 << 20)
    check(m.reg64(0xe08) == 0x1ff_ffff_f000 && m.piped(1, 0x8e09) == 5376 << 16)
    check(m.piped(1, 0x84e) == 0xffff_000b && m.piped(2, 0x84e) == 0xffff_000b && m[0x850] == 0x0e6c_0008 && m[0x88f] == 0x67880)
    check(m.piped(2, 0x8af) == 0x8002_7c06 && m.piped(1, 0x84d) == 0x6f && m.piped(7, 0x84d) == 0x0f && m.piped(3, 0x84d) == 0)
    check(m[0x9a] == 0 && m[0x23b0a] == 0x11_0111 && !g.diagnostics.gatingFailed)

    let list = wide(m.initPacket[4], m.initPacket[5])
    let lens = m.k32(list + 12)
    check(lens & 0xffff == 84 | 48 << 8 && lens >> 16 > 60 && 16 + (84 + 48) * 8 + Int(lens >> 16) * 12 <= 8192)
    check(m.k32(list + 16) == 0x440 && m.k32(list + 20) == 1 && m.k32(list + 16 + 20 * 8) == 0x850)
    let dyn = list + 16 + 132 * 8
    check(m.k32(dyn) == 0x1000 && m.k32(dyn + 4) == 0x8600 && m.k32(dyn + 8) == 0x20_0000)

    check(g.setFrequency(kilohertz: 1_000_000) == .success && g.level == 6 && Array(m.message(30)[1...]) == [1, 6, 4])
    // Enough traffic to wrap both queues.
    var ok = true
    for i in 0..<300 { ok = ok && g.setFrequency(kilohertz: i % 2 == 0 ? 310_000 : 410_000) == .success }
    check(ok)
    check(g.powerUp() == .success && m.boots == 1)

    let used = m.mem.used
    check(g.powerDown() == .success && !g.isRunning && m.ids.last == 33 && m.rscAsleep && !m.power.cx && m[0x1f800] == 1)
    check(!m.power.inner.has("domain gx off") && g.diagnostics.forcedOff == 0)
    check(g.powerUp() == .success && m.wakes == 1 && m.boots == 2 && m.mem.used == used && m.message(30)[2] == 2)
    check(m.platform.log.filter { $0.hasPrefix("secure") }.count == 1)
    check(rendered { g.diagnostics.describe(&$0) }.contains("step=running"))
}

func testVariants() {
    var m = Machine()
    m.side[0x405 * 4] = 284
    m.side[0x87 * 4] = 0x6
    m.platform.secure = .unsupported; m.platform.aoss = .unsupported; m.platform.aperture = .unsupported
    m.noGate = true
    m.firmware.files["qcom/gen80100_gmu.bin"] = keep(gmuImage(version: 0x2001_0000))
    var c = AdrenoConfiguration(secureExit: .direct)
    c.kilohertz = 2_000_000; c.currentLimits = false; c.holdPower = true
    var g = m.up(c)
    check(g.votes.gpuCount == 10 && g.kilohertz == 1_350_000 && g.info.localMemoryBytes == 21 << 19)
    check(m.side[0x400 * 4] == 7 && m.platform.log[0] == "secure 9" && !g.diagnostics.adaptiveClock && g.diagnostics.gatingFailed)
    check(m.ids == [15, 3, 14, 10, 30])
    check(g.powerDown() == .success && m.power.cx)

    // An image without reservations gets the whole window.
    m = Machine()
    m.firmware.files["qcom/gen80100_gmu.bin"] = keep(block(0, [0x1111_0000, 0x1111_0001]) + block(0x4000, [0, 0x2222_0001])
        + block(0x10_1000, [0x3333_0000]) + block(0x1000_7fdc, [7, 0x5000_0000]))
    g = m.up()
    check(m.smmu.find(m.smmu.streams[5]!, 0xff_fffc) != nil)

    // A refused slumber falls back to forcing the unit off.
    m.reject[33] = 5
    check(g.powerDown() == .success && g.diagnostics.forcedOff == 1 && m.power.inner.has("domain gx off"))
    check(g.diagnostics.failedStep == .slumber && g.diagnostics.code == 5)
}

func testFailures() {
    func fails(_ step: AdrenoStep, _ status: DriverStatus, _ setup: (Machine) -> Void, line: UInt = #line) {
        let m = Machine()
        setup(m)
        var g = m.make()!
        let s = g.powerUp()
        check(s == status && g.diagnostics.failedStep == step && g.diagnostics.status == status,
              rendered { g.diagnostics.describe(&$0) }, line: line)
        check(!g.isRunning && !m.power.cx && !m.gmuRunning && !m.held && g.createContext() == nil, line: line)
    }
    fails(.firmware, .notReady) { $0.firmware.files["qcom/gen80100_gmu.bin"] = nil }
    fails(.firmware, .notReady) { $0.firmware.files["qcom/gen80100_sqe.fw"] = nil }
    fails(.firmware, .invalidArgument) { $0.firmware.files["qcom/gen80100_aqe.fw"] = keep([1, 2, 3]) }
    let code = block(0, [1])
    for bad in [[UInt8](repeating: 0, count: 8), code + [0, 0], w32([0, 0x100, 0, 0]), w32([0xffff_fffc, 8, 0, 0, 1, 2]),
                reserve(0xffff_f000, 0x2000) + code, block(0x4000, [1]), code + block(0x2000_0000, [1]), code + block(0x3ffc, [1, 2]),
                code + block(0x4002, [1]), code + (0..<20).flatMap { reserve(0x10_0000 + UInt32($0) * 0x2000, 0x1000) }] {
        fails(.firmware, .invalidArgument) { $0.firmware.files["qcom/gen80100_gmu.bin"] = keep(bad) }
    }
    fails(.memory, .exhausted) { $0.mem.limit = 0x10000 }
    fails(.power, .fault) { $0.power.inner.failing = ["cx"] }
    fails(.clocks, .fault) { $0.power.inner.failing = ["hub"] }
    fails(.secureInit, .denied) { $0.platform.secure = .denied }
    fails(.secureInit, .timedOut) { $0.platform.aoss = .timedOut }
    fails(.translation, .fault) { $0.smmu.failAttach = true }
    fails(.translation, .exhausted) { $0.smmu.limit = 1 }
    fails(.translation, .fault) { $0.smmu.failRestore = true }
    fails(.gmuBoot, .timedOut) { $0.noBoot = true }
    fails(.hfiStart, .timedOut) { $0.noHFI = true }
    fails(.perfTable, .timedOut) { $0.noAck = true }
    fails(.perfTable, .fault) { $0.garbage = true }
    for (id, step): (UInt32, AdrenoStep) in [(15, .perfTable), (3, .bandwidthTable), (7, .adaptiveClock), (8, .currentLimit),
                                             (14, .coreStart), (10, .start), (30, .vote)] {
        fails(step, .denied) { $0.reject[id] = 3 }
    }
    fails(.handshake, .timedOut) { $0.noHandshake = true }
    fails(.aperture, .fault) { $0.platform.aperture = .fault }
    fails(.sequencerInit, .timedOut) { $0.stallInit = true }

    // A failed attempt can be retried.
    let m = Machine()
    m.mem.limit = 0x10000
    var g = m.make()!
    check(g.powerUp() == .exhausted && m.mem.used == 0)
    m.mem.limit = .max
    m.reject[10] = 1
    check(g.powerUp() == .denied && g.diagnostics.code == 1)
    m.reject = [:]
    check(g.powerUp() == .success && m.wakes == 1)

    var c = AdrenoConfiguration(secureExit: .direct)
    c.chipID = 0x4405_0001
    check(Machine().make(c) == nil && Machine().make(storage: 1024) == nil)
    c = AdrenoConfiguration(secureExit: .direct); c.maximumJobs = 0
    check(Machine().make(c) == nil)
    c.maximumJobs = 4096; c.maximumContexts = 1024; c.maximumQueues = 1024
    check(Machine().make(c) != nil)
}

func testZap() {
    let region = dma(0x2000, at: 0x919f_e000)
    guard case .direct = AdrenoSecureExit.choose(entryLevel: 2, zapRegion: region)!,
          case .zap = AdrenoSecureExit.choose(entryLevel: 1, zapRegion: region)! else { fatalError("choice") }
    check(AdrenoSecureExit.choose(entryLevel: 1, zapRegion: nil) == nil)

    let m = Machine()
    m.hypervisor = true
    var g = m.up(AdrenoConfiguration(secureExit: .zap(region)))
    check(g.diagnostics.zapLoaded && !m.secure && !m.gpu.writes.contains { $0.0 == 0xf400 * 4 })
    check(g.powerDown() == .success && g.powerUp() == .success && !m.secure)
    check(m.platform.log.filter { $0 == "zap" }.count == 1)

    let f = Machine()
    f.hypervisor = true; f.platform.zap = .denied
    var h = f.make(AdrenoConfiguration(secureExit: .zap(region)))!
    check(h.powerUp() == .denied && h.diagnostics.failedStep == .zap && !h.diagnostics.zapLoaded)
    f.firmware.files["qcom/glymur/gen80100_zap.mbn"] = nil
    h = f.make(AdrenoConfiguration(secureExit: .zap(region)))!
    check(h.powerUp() == .notReady && h.diagnostics.code == 4)
    h = Machine().make(AdrenoConfiguration(secureExit: .zap(dma(0x80))))!
    check(h.powerUp() == .invalidArgument)
}

final class Conduit: SecureCallConduit {
    var calls: [SecureCallFrame] = []
    var result: UInt64 = 0
    var available = true
    func call(_ f: inout SecureCallFrame) {
        calls.append(f)
        f = f.x0 == 0x4200_0601 ? SecureCallFrame(0, available ? 1 : 0) : SecureCallFrame(result, f.x0 & 0xff00 == 0x200 ? 0 : 0x55)
    }
    func flush(_ memory: UnsafeMutableRawBufferPointer) {}
    func pause(milliseconds: UInt32) {}
}

final class Mailbox: AdrenoAlwaysOn {
    var sent: [String] = []
    func send(_ text: StaticString) -> DriverStatus { sent.append(string(text)); return .success }
}

func testSecurePlatform() {
    let c = Conduit(), box = Mailbox()
    var p = AdrenoSecurePlatform(monitor: QualcommSecureMonitor(conduit: c), alwaysOn: box)
    check(p.initializeSecureRegisters(0xd) == .success && c.calls[0] == SecureCallFrame(0x4200_2801, 1, 0xd))
    check(p.openTranslationAperture(bank: 0) == .success && c.calls[1].x2 == 0x0200_0c1b)
    check(c.calls[2] == SecureCallFrame(0x4200_0c1b, 4, 0xffff_0000, 0xffff_ffff, 0xffff_ffff, 0xffff_ffff))
    check(p.sendAlwaysOn("hi") == .success && box.sent == ["hi"])

    c.calls = []
    let elf = FirmwareELF(keep(zapImage()))!, region = dma(0x2000, at: 0x919f_e000), meta = dma(0x1000, at: 0x8000_0000)
    check(p.startZapShader(elf, region: region, metadata: meta) == .success)
    check(c.calls == [SecureCallFrame(0x4200_0201, 0x82, 13, 0x8000_0000), SecureCallFrame(0x4200_0202, 3, 13, 0x919f_e000, 0x1000),
                      SecureCallFrame(0x4200_0205, 1, 13)])
    check(array(region.cpu).prefix(4) == [1, 2, 3, 4] && meta.cpu[1] == 0x45)
    check(p.startZapShader(elf, region: dma(0x80), metadata: meta) == .invalidArgument)

    c.available = false
    check(p.openTranslationAperture(bank: 0) == .unsupported)
    c.result = UInt64.max
    check(p.initializeSecureRegisters(0xd) == .unsupported)
    var q = AdrenoSecurePlatform(monitor: QualcommSecureMonitor(conduit: c))
    check(q.sendAlwaysOn("x") == .unsupported)
}

func testSubmission() {
    let m = Machine()
    var cfg = AdrenoConfiguration(secureExit: .direct)
    cfg.maximumJobs = 4; cfg.maximumContexts = 3; cfg.completionInterrupt = true
    var g = m.make(cfg)!
    check(g.createContext() == nil && g.recover() == .notReady)
    check(g.submit(ComputeSubmission(context: 1, queue: 0, commands: 1 << 32, length: 4, fence: 1)) == .notReady)
    check(g.powerUp() == .success)
    let a = m.client(&g, 0xa), b = m.client(&g, 0xb)

    check(g.submit(a.sub(1)) == .success && g.completed(queue: 0) == 1 && a.word() == 0xa && b.word() == 0)
    check(g.submit(a.sub(2)) == .success && m.switches == 1)
    check(g.submit(b.sub(10, queue: 1)) == .success && m.switches == 2 && b.word() == 0xb && a.word() == 0xa)
    check(g.poll() == .none && g.completed(queue: 1) == 10 && g.completed(queue: 0) == 2 && m.interrupts == 3 && m[0x82c] == 3)

    var s = a.sub(3)
    check(g.submit(a.sub(2)) == .invalidArgument && g.submit(a.sub(3, queue: 16)) == .invalidArgument)
    s.length = 0; check(g.submit(s) == .invalidArgument)
    s.length = 6; check(g.submit(s) == .invalidArgument)
    s.length = 4 << 20; check(g.submit(s) == .invalidArgument)
    s = a.sub(3); s.commands = 0x100_0000; check(g.submit(s) == .invalidArgument)
    s.commands = (1 << 40) - 4; check(g.submit(s) == .invalidArgument)
    s.commands = .max - 3; check(g.submit(s) == .invalidArgument)
    s = a.sub(3); s.context = 99; check(g.submit(s) == .invalidArgument)
    check(g.map(context: a.id, address: 0x100_0000, physical: 0, length: 4096, access: .read) == .invalidArgument)
    check(g.map(context: a.id, address: 1 << 40, physical: 0, length: 4096, access: .read) == .invalidArgument)
    check(g.map(context: a.id, address: 1 << 33, physical: 0, length: .max & ~0xfff, access: .read) == .invalidArgument)
    check(g.map(context: a.id, address: 1 << 33 | 4, physical: 0, length: 4096, access: .read) == .invalidArgument)
    check(g.unmap(context: a.id, address: 0x100_0000, length: 4096) == .invalidArgument)

    // Back pressure.
    m.paused = true
    for i in 3..<7 { check(g.submit(a.sub(UInt64(i))) == .success) }
    check(g.submit(a.sub(7)) == .busy && g.completed(queue: 0) == 2 && g.powerDown() == .busy)
    m.paused = false; m.run()
    check(g.completed(queue: 0) == 6)

    // Wrap the ring many times, switching tables each time.
    var ok = true
    for i in 0..<400 { ok = ok && g.submit((i % 2 == 0 ? b : a).sub(UInt64(100 + i))) == .success }
    check(ok)
    check(g.completed(queue: 0) == 499 && m.executed == 407)

    m.dropWrites = 3
    check(g.submit(a.sub(500)) == .success && g.completed(queue: 0) == 500)

    // Destroying the active context moves the SMMU off its table.
    let c = g.createContext()!
    check(g.createContext() == nil)
    g.destroyContext(c)
    let before = m.smmu.maps.count
    m.paused = true
    check(g.submit(a.sub(501)) == .success)
    m.clock.onTick = { m.paused = false; m.run() }
    g.destroyContext(a.id)
    m.clock.onTick = nil
    check(m.smmu.maps.count == before - 1 && m.smmu.bank == m.smmu.streams[0] && g.completed(queue: 0) == 501)
    check(g.submit(a.sub(502)) == .invalidArgument)
    g.destroyContext(a.id)

    // Mappings and contexts outlive a power cycle.
    check(g.powerDown() == .success)
    check(g.map(context: b.id, address: 1 << 33, physical: b.data.physical, length: 4096, access: .read) == .success && !m.power.cx)
    check(g.unmap(context: b.id, address: 1 << 33, length: 4096) == .success && !m.power.cx)
    check(g.powerUp() == .success)
    b.build { $0.write(b.dataAt, 0xbb) }
    check(g.submit(b.sub(502)) == .success && b.word() == 0xbb)
    check(g.powerDown() == .success)
    g.destroyContext(b.id)
    check(m.smmu.maps.count == 2 && !m.power.cx)
}

func testSplitTables() {
    let m = Machine()
    m.smmu.sharedBase = 0x1_0000_0100_0000
    m.smmu.noHome = true
    var cfg = AdrenoConfiguration(secureExit: .direct)
    cfg.clearCounters = false
    var g = m.up(cfg)
    check(m.reg64(0x800) == 0x1_0000_0100_0000)
    let a = m.client(&g)
    check(g.submit(a.sub(1)) == .success && a.word() == 0x1234 && m.smmu.maps[m.smmu.bank!]!.count == 2 && m[0x449] == 0)
    g.destroyContext(a.id)
    check(m.smmu.bank == m.smmu.streams[0] && m.smmu.maps.count == 2)
}

func testFaults() {
    let m = Machine()
    var g = m.up()
    let a = m.client(&g), b = m.client(&g, 7)
    check(g.submit(a.sub(5)) == .success)

    m.hang = true
    check(g.submit(a.sub(6)) == .success && g.submit(b.sub(3, queue: 2)) == .success)
    check(g.poll() == .hang(queue: 0, fence: 6) && g.takeFault() == .hang(queue: 0, fence: 6) && g.takeFault() == .none)
    check(g.diagnostics.irq == 1 << 23 && g.diagnostics.gpuStatus == 0x800000 && g.diagnostics.scratch == 1)
    check(g.submit(a.sub(7)) == .fault && g.setFrequency(kilohertz: 310_000) == .fault && g.completed(queue: 0) == 5)
    m.hang = false
    let cycles = m.power.cycles
    check(g.recover() == .success && m.power.cycles == cycles + 1 && g.diagnostics.recoveries == 1)
    check(g.completed(queue: 0) == 6 && g.completed(queue: 2) == 3 && g.takeFault() == .none)
    check(g.submit(a.sub(6)) == .invalidArgument)
    check(g.submit(b.sub(4, queue: 2)) == .success && g.completed(queue: 2) == 4 && b.word() == 7 && m[0x82c] == 4)

    // Page fault, attributed to the table that was live.
    b.build { $0.write(0x5_0000_0000, 1) }
    check(g.submit(b.sub(5, queue: 2)) == .success && g.submit(a.sub(7)) == .success)
    check(g.takeFault() == .pageFault(context: b.id, address: 0x5_0000_0000) && g.diagnostics.translationStatus == 0x402)
    check(g.recover() == .success && g.completed(queue: 0) == 7)
    b.build { $0.write(b.cmdAt, 1) }
    check(g.submit(b.sub(8)) == .success && g.takeFault() == .pageFault(context: b.id, address: b.cmdAt))
    check(g.recover() == .success)

    Bytes.w32(0xdead_beef, b.cmd.cpu, 0)
    check(g.submit(b.sub(9)) == .success && g.takeFault() == .hardware(code: 0x200))
    check(g.diagnostics.cpGlobal == 0x10000 && g.diagnostics.cpSoft == 0x100 && m.pipe == 0)
    check(g.recover() == .success)

    m[0x6a] = 1 << 24
    check(g.takeFault() == .none && m[0x6a] == 0)
    m[0x6a] = 1 << 29; m[0x71] = 4
    check(g.takeFault() == .hardware(code: 1 << 29) && g.recover() == .success)
    m[0x23b05] = 1
    check(g.takeFault() == .hardware(code: 0x8000_0001) && g.recover() == .success)
    m[0x1f992] = 1 << 23
    check(g.takeFault() == .hardware(code: 0x4080_0000) && g.recover() == .success)
    m.dropWrites = 1000
    check(g.submit(a.sub(10)) == .fault && g.takeFault() == .hardware(code: 0x1000_0001))
    m.dropWrites = 0
    check(g.recover() == .success)
    m.paused = true
    check(g.submit(a.sub(10)) == .success)
    m.kset(m.fenceAddress, 0x9999)
    check(g.takeFault() == .hardware(code: 0x3000_0000))
    m.paused = false
    // Powering down while faulted drops the work.
    check(g.powerDown() == .success && g.completed(queue: 0) == 10 && g.powerUp() == .success)

    // A context that cannot be drained keeps its table.
    m.paused = true
    check(g.submit(a.sub(11)) == .success)
    g.destroyContext(a.id)
    check(m.smmu.maps.count == 4)
    m.paused = false

    m.noBoot = true
    check(g.recover() == .timedOut && !g.isRunning && g.completed(queue: 0) == 11)
    m.noBoot = false
    check(g.powerUp() == .fault && g.createContext() == nil && g.powerDown() == .success)
}

func testDevice() {
    let m = Machine()
    var d = ComputeDevice(backend: m.make()!, contexts: storage(4), buffers: storage(8), queues: storage(4), hangTimeout: 100)
    let c = d.open(owner: 1, budget: 1 << 20)!, idle = d.open(owner: 2, budget: 1 << 20)!
    let q = d.openQueue(context: c)!
    let cmd = m.mem.allocate(bytes: 4096, alignment: 4096)!, data = m.mem.allocate(bytes: 4096, alignment: 4096)!
    let cb = d.attach(context: c, physical: cmd.physical, length: 4096)!, db = d.attach(context: c, physical: data.physical, length: 4096)!
    var b = AdrenoCommands(cmd.cpu)!
    b.fill(db.address, 0xabcd, words: 1024)
    let n = b.finish()!
    let f = d.submit(context: c, queue: q, commands: cb.id, offset: 0, length: n, now: 0)!
    check(d.poll(now: 1) == .none && d.isComplete(queue: q, fence: f) && m.mem.r32(data.physical + 4092) == 0xabcd)

    m.paused = true
    let f2 = d.submit(context: c, queue: q, commands: cb.id, offset: 0, length: n, now: 10)!
    check(d.poll(now: 500) == .hang(queue: q, fence: f2) && d.context(c)!.lost && !d.context(idle)!.lost && d.recoveries == 1)
    check(d.close(c) == .success)
    m.paused = false
    let c3 = d.open(owner: 3, budget: 1 << 20)!, q3 = d.openQueue(context: c3)!
    let cb3 = d.attach(context: c3, physical: cmd.physical, length: 4096)!
    _ = d.attach(context: c3, physical: data.physical, length: 4096)!
    let f3 = d.submit(context: c3, queue: q3, commands: cb3.id, offset: 0, length: n, now: 600)!
    check(f3 > f2 && d.poll(now: 601) == .none && d.isComplete(queue: q3, fence: f3))

    m.paused = true; m.noBoot = true
    _ = d.submit(context: c3, queue: q3, commands: cb3.id, offset: 0, length: n, now: 700)!
    _ = d.poll(now: 2000)
    check(d.failed && d.open(owner: 4, budget: 4096) == nil)
    check(d.close(c3) == .success && d.close(idle) == .success && !m.power.cx)
}

func testCommands() {
    func build(_ n: Int = 4096, _ f: (inout AdrenoCommands) -> Void) -> [UInt32]? {
        var b = AdrenoCommands(storage(n) as UnsafeMutableBufferPointer<UInt32>)
        f(&b)
        return b.finish() == nil ? nil : Array(b.words)
    }
    // Known encodings with odd parity.
    check(build { $0.write(0x1_2345_6780, 0xfeed) }! == [0x7097_0001, 1, 0x703d_8003, 0x2345_6780, 1, 0xfeed, 0x7092_8000, 0x7097_0001, 3])
    check(Array(build { $0.copy(from: 0x1000, to: 0x2_0000_2000, words: 16) }![6..<12]) == [0x7075_8005, 16, 0x1000, 0, 0x2000, 2])
    var plain = AdrenoCommands(storage(64) as UnsafeMutableBufferPointer<UInt32>, method: .inline)
    plain.fill(0x1000, 7, words: 8)
    check(plain.ok && plain.count == 13)
    plain.copy(from: 0x1000, to: 0x2000, words: 4)
    check(!plain.ok)
    check(Array(build { $0.timestamp(0x1008) }![2..<7]) == [0x7013_8000, 0x703e_8003, 0x4008_08e7, 0x1008, 0])
    check(PM4.event7(PM4.eventClean, write: true, interrupt: true) == 0x8800_0031 && PM4.registerRead(0x40000, words: 1, wide: false) == nil)

    let big = build { $0.fill(0x10_0000, 1, words: 1 << 20) }!
    check(big.withUnsafeBufferPointer { PM4.validate($0, allowRegisters: false) })
    let vals = [UInt32](repeating: 9, count: 5000)
    check(build(8192) { b in vals.withUnsafeBufferPointer { b.write(0x1000, $0) } }!.count == 5000 + 6 + 5)

    check(build { $0.write(0x1002, 1) } == nil && build { $0.fill(0x1000, 1, words: 0) } == nil)
    check(build { $0.fill(0x1000, 1, words: -5) } == nil && build { $0.write(1 << 48, 1) } == nil)
    check(build { $0.copy(from: 0x1000, to: 0x1004, words: 8) } == nil && build { $0.timestamp(0x1004) } == nil)
    check(build(16) { $0.fill(0x1000, 1, words: 100) } == nil && build(1) { _ in } == nil)
    check(AdrenoCommands(bytes(4)) == nil)

    let r: UnsafeMutableBufferPointer<UInt32> = storage(64)
    var ring = PM4Ring(words: r)!
    check(ring.writeRegister(0x82c, 5) && ring.space == 61 && ring.commit() == 2 && PM4.decode(r[0])!.target == 0x82c)
    ring.reset()
    check(ring.writePointer == 0 && ring.space == 63)
}

func testSelfTest() {
    let m = Machine()
    var g = m.make()!
    let r = g.selfTest()
    check(r.status == .success && r.stage == 7 && r.ticks == 50 && m.executed == 2 && !g.isRunning && m.smmu.maps.count == 2)
    check(g.diagnostics.selfTestStage == 7)
    let used = m.mem.used
    check(g.powerUp() == .success && g.selfTest().status == .success && g.isRunning && m.mem.used == used)
    check(g.completed(queue: 0) == 0 && g.completed(queue: 15) == 0)

    for (op, stage): (UInt32, UInt8) in [(0x3d, 3), (0x3e, 6)] {
        m.breakOp = op
        let f = g.selfTest()
        check(f.status == .fault && f.stage == stage)
    }
    m.breakOp = 0
    m.paused = true
    var f = g.selfTest()
    check(f.status == .timedOut && f.stage == 2 && g.diagnostics.failedStep == .selfTest && g.diagnostics.recoveries == 1)
    m.paused = false; m.hang = true
    f = g.selfTest()
    check(f.status == .fault && f.stage == 2 && g.isRunning && m.smmu.maps.count == 2)
    m.hang = false
    check(g.selfTest().status == .success)

    // Firmware that drops block copies falls back to slower ones.
    m.breakOp = 0x75
    f = g.selfTest()
    check(f.status == .success && f.method == .words && g.copyMethod == .words && f.firstStage == 4 && f.firstOffset == 0x200 && f.firstValue == 0)
    m.breakAlso = 0x73
    f = g.selfTest()
    check(f.status == .success && f.method == .inline && f.firstStage == 5 && f.firstOffset == 0x1000)

    let dead = Machine()
    dead.noBoot = true
    var d = dead.make()!
    f = d.selfTest()
    check(f.status == .timedOut && f.stage == 1)
}

func testSharedIOMMU() {
    let m = Machine(), io = MockIOMMU()
    m.translate = { isGPU, a, _, _ in io.streams[isGPU ? 0 : 5].flatMap { io.translate($0, a) } }
    typealias Plain = AdrenoGPU<MockRegs, MockClock, Power, MockDMA, AdrenoSharedIOMMU<MockIOMMU>, AdrenoNoPlatform>
    var a = arena(Plain.storageBytes())
    var g = Plain(gpu: m.gpu, gmu: m.gmu, side: m.side, resources: m.power, dma: m.mem, iommu: AdrenoSharedIOMMU(io),
                  platform: AdrenoNoPlatform(), clock: m.clock, firmware: m.firmware,
                  votes: AdrenoVotes(rails: AdrenoRails(commandDB())!)!, configuration: AdrenoConfiguration(secureExit: .direct), arena: &a)!
    check(g.selfTest().status == .success && g.selfTest().status == .success && m.power.cycles == 0)
    check(io.maps[io.streams[0]!]!.count == 5 && m.side[0x1000] == 7)
    check(g.powerUp() == .success)
    let c = g.createContext()!
    check(g.createContext() == nil)
    check(g.map(context: c, address: 1 << 32, physical: 0x8000_0000, length: 4096, access: .read) == .success)
    check(g.unmap(context: c, address: 1 << 32, length: 4096) == .success)
    g.destroyContext(c)
    check(g.recover() == .success && g.createContext() != nil)
}

@main struct GPUTests {
    static func main() {
        testVotes(); testBringUp(); testVariants(); testFailures(); testZap(); testSecurePlatform()
        testSubmission(); testSplitTables(); testFaults(); testDevice(); testCommands(); testSelfTest(); testSharedIOMMU()
        print("gpu tests: \(checksRun) checks passed")
    }
}
