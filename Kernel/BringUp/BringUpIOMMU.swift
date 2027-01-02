import SwiftOSDriverCore
import SwiftOSFirmware

extension BringUpRegisters: SMMUWideAccess {
    func load64(_ offset: UInt64) -> UInt64 {
        offset & 7 == 0 && apertureByteCount >= 8 && offset <= apertureByteCount - 8 ? MMIO.load64(at: UInt(base + offset)) : 0
    }
    func store64(_ value: UInt64, _ offset: UInt64) {
        if offset & 7 == 0 && apertureByteCount >= 8 && offset <= apertureByteCount - 8 { MMIO.store64(value, at: UInt(base + offset)) }
    }
}

typealias CoreTables = IOPageTableBackend<BringUpDMA>
typealias CoreSMMUv2 = SMMUv2<BringUpRegisters, CoreTables, BringUpDriverClock>
typealias CoreSMMUv3 = SMMUv3<BringUpRegisters, CoreTables, BringUpDriverClock>
typealias CoreStreamDMA = SMMUStreamDMA<BringUpDMA, CoreIOMMU>

/// Either generation of SMMU, shared by the streams behind it.
enum CoreIOMMU: SMMUDriver {
    case v2(UnsafeMutablePointer<CoreSMMUv2>)
    case v3(UnsafeMutablePointer<CoreSMMUv3>)

    private func on<R>(_ body: (inout SharedIOMMU<CoreSMMUv2>) -> R, _ other: (inout SharedIOMMU<CoreSMMUv3>) -> R) -> R {
        switch self {
        case .v2(let p): var s = SharedIOMMU(p); return body(&s)
        case .v3(let p): var s = SharedIOMMU(p); return other(&s)
        }
    }

    var kind: IOMMUKind { on({ $0.kind }, { $0.kind }) }
    var pageSize: UInt64 { 4096 }
    var inputBits: Int { on({ $0.inputBits }, { $0.inputBits }) }
    var outputBits: Int { on({ $0.outputBits }, { $0.outputBits }) }
    func createDomain() -> UInt32? { on({ $0.createDomain() }, { $0.createDomain() }) }
    func destroyDomain(_ d: UInt32) -> DriverStatus { on({ $0.destroyDomain(d) }, { $0.destroyDomain(d) }) }
    func attach(stream: UInt32, to d: UInt32) -> DriverStatus {
        on({ $0.attach(stream: stream, to: d) }, { $0.attach(stream: stream, to: d) })
    }
    func detach(stream: UInt32) -> DriverStatus { on({ $0.detach(stream: stream) }, { $0.detach(stream: stream) }) }
    func bypass(stream: UInt32) -> DriverStatus { on({ $0.bypass(stream: stream) }, { $0.bypass(stream: stream) }) }
    func map(domain: UInt32, deviceAddress a: UInt64, physicalAddress p: UInt64, length n: UInt64, access: IOMMUAccess) -> DriverStatus {
        on({ $0.map(domain: domain, deviceAddress: a, physicalAddress: p, length: n, access: access) },
           { $0.map(domain: domain, deviceAddress: a, physicalAddress: p, length: n, access: access) })
    }
    func map(domain: UInt32, deviceAddress a: UInt64, physicalAddress p: UInt64, length n: UInt64,
             attributes: IOPageTableAttributes) -> DriverStatus {
        on({ $0.map(domain: domain, deviceAddress: a, physicalAddress: p, length: n, attributes: attributes) },
           { $0.map(domain: domain, deviceAddress: a, physicalAddress: p, length: n, attributes: attributes) })
    }
    func unmap(domain: UInt32, deviceAddress a: UInt64, length n: UInt64) -> DriverStatus {
        on({ $0.unmap(domain: domain, deviceAddress: a, length: n) }, { $0.unmap(domain: domain, deviceAddress: a, length: n) })
    }
    func invalidate(domain: UInt32) -> DriverStatus { on({ $0.invalidate(domain: domain) }, { $0.invalidate(domain: domain) }) }
    func setMemory(domain: UInt32, _ m: IOPageTableMemory) -> DriverStatus {
        on({ $0.setMemory(domain: domain, m) }, { $0.setMemory(domain: domain, m) })
    }
    func allowExecution(domain: UInt32) -> DriverStatus {
        on({ $0.allowExecution(domain: domain) }, { $0.allowExecution(domain: domain) })
    }
    func translate(domain: UInt32, _ a: UInt64) -> UInt64? {
        on({ $0.translate(domain: domain, a) }, { $0.translate(domain: domain, a) })
    }
    func poll() -> Int { on({ $0.poll() }, { $0.poll() }) }
    func nextFault() -> SMMUFault? { on({ $0.nextFault() }, { $0.nextFault() }) }

    func describe(_ w: inout TextWriter) {
        switch self {
        case .v2(let p): p.pointee.describe(&w)
        case .v3(let p): p.pointee.describe(&w)
        }
    }

    func stop() -> Bool {
        switch self {
        case .v2(let p): return p.pointee.stop() == .success
        case .v3(let p): return p.pointee.stop(passTraffic: true) == .success
        }
    }
}

/// Memory for one device. Copies share the same address space.
enum CoreDMA: DeviceDMA {
    case direct(BringUpDeviceDMA)
    case stream(UnsafeMutablePointer<CoreStreamDMA>)
    /// The device sits behind an SMMU that could not be set up for it.
    case none

    var isUsable: Bool { if case .none = self { return false }; return true }

    func allocate(bytes: Int, alignment: Int) -> DMABuffer? {
        switch self {
        case .direct(let d): return d.allocate(bytes: bytes, alignment: alignment)
        case .stream(let s): return s.pointee.allocate(bytes: bytes, alignment: alignment)
        case .none: return nil
        }
    }
    func free(_ b: DMABuffer) {
        switch self {
        case .direct(let d): d.free(b)
        case .stream(let s): s.pointee.free(b)
        case .none: break
        }
    }
    func syncForDevice(_ b: DMABuffer) {
        AArch64.synchronizeData()
        switch self {
        case .direct(let d): d.syncForDevice(b)
        case .stream(let s): s.pointee.syncForDevice(b)
        case .none: break
        }
    }
    func syncForCPU(_ b: DMABuffer) {
        AArch64.synchronizeData()
        switch self {
        case .direct(let d): d.syncForCPU(b)
        case .stream(let s): s.pointee.syncForCPU(b)
        case .none: break
        }
    }

    /// Lets a coprocessor run code from buffers allocated from now on.
    func allowExecution() -> DriverStatus {
        if case .stream(let s) = self { return s.pointee.allowExecution() }
        return .success
    }

    /// Exposes memory the caller owns.
    func mapFixed(_ r: MMIORange, at fixed: UInt64? = nil, access: IOMMUAccess = .readWrite) -> UInt64? {
        switch self {
        case .direct: return fixed == nil || fixed == r.base ? r.base : nil
        case .stream(let s): return s.pointee.mapFixed(physical: r.base, length: r.length, at: fixed, access: access)
        case .none: return nil
        }
    }
}

struct BringUpIOMMU {
    var node: Int
    var unit: CoreIOMMU
}

struct BringUpStream {
    var node: Int
    var stream: UInt32
    var unit: CoreIOMMU
    var dma: UnsafeMutablePointer<CoreStreamDMA>
    var extra = InlineArray<3, UInt32>(repeating: 0)
    var extras = 0

    func close() -> Bool {
        var ok = true, i = 0
        while i < extras { if unit.detach(stream: extra[i]) != .success { ok = false }; i += 1 }
        return dma.pointee.close() == .success && ok
    }
}

struct BringUpIOMMUs {
    var units: FixedList<BringUpIOMMU>
    var streams: FixedList<BringUpStream>
    var reported = 0
    var next: UInt64 = 0

    mutating func collect() {
        var i = 0
        while i < units.count {
            let u = units[i].unit
            _ = u.poll()
            while let f = u.nextFault() {
                if reported < 16 { BringUpDrivers.current?.block { f.describe(&$0) } }
                reported += 1
            }
            i += 1
        }
    }
}

extension BringUpDrivers {
    /// Log lines that carry their own line ends.
    func block(quiet: Bool = false, _ body: (inout TextWriter) -> Void) {
        core.host.emit(quiet: quiet) { w in w.text("SWIFTOS:"); body(&w) }
    }

    func iommus() -> UnsafeMutablePointer<BringUpIOMMUs>? {
        if let m = d.pointee.shared.iommus { return m }
        guard let m = place(BringUpIOMMUs(units: FixedList(table(BringUpIOMMU.self, 4)),
                                          streams: FixedList(table(BringUpStream.self, 24)))) else { return nil }
        d.pointee.shared.iommus = m
        _ = keep("smmu", m, poll: { c in
            let m = c.assumingMemoryBound(to: BringUpIOMMUs.self)
            guard let me = BringUpDrivers.current else { return }
            let now = me.now()
            guard now >= m.pointee.next else { return }
            m.pointee.next = now + 50_000
            m.pointee.collect()
        }, stop: { c in
            let m = c.assumingMemoryBound(to: BringUpIOMMUs.self)
            m.pointee.collect()
            var ok = true, i = 0
            while let s = m.pointee.streams.at(i) { if !s.close() { ok = false }; i += 1 }
            i = 0
            while let u = m.pointee.units.at(i) { if !u.unit.stop() { ok = false }; i += 1 }
            return ok
        })
        return m
    }

    /// Starts the SMMU at `node`, keeping what firmware set up on an SMMUv2.
    func iommu(_ node: Int) -> CoreIOMMU? {
        guard let m = iommus() else { return nil }
        if let i = m.pointee.units.firstIndex({ $0.node == node }) { return m.pointee.units[i].unit }
        let t = tree
        guard let regs = registers(node) else { failed("SMMU", "map"); return nil }
        let coherent = t[node].coherent, tables = CoreTables(BringUpDMA(), coherent: coherent)
        let unit: CoreIOMMU, s: DriverStatus
        if t.isCompatible(node, "arm,smmu-v3") {
            var o = SMMUv3Options(coherent: coherent)
            o.handoff = .resetPassing
            guard let v = withArena({ CoreSMMUv3(regs: regs, memory: tables, clock: clock, options: o, arena: &$0) }),
                  let p = place(v) else { failed("SMMU", "probe", .unsupported); return nil }
            // Whatever firmware routed through this unit is cut off.
            if p.pointee.inspect().enabled { requireReset() }
            s = p.pointee.start()
            unit = .v3(p)
        } else {
            guard let c = t.property(node, "compatible"), let variant = SMMUv2Variant(compatible: c) else {
                failed("SMMU", "kind", .unsupported); return nil
            }
            var o = SMMUv2Options(coherentWalk: coherent)
            o.maxTables = 4096
            guard let v = withArena({ CoreSMMUv2(regs: regs, memory: tables, clock: clock, variant: variant, options: o, arena: &$0) }),
                  let p = place(v) else { failed("SMMU", "probe", .unsupported); return nil }
            s = p.pointee.start()
            unit = .v2(p)
        }
        block { unit.describe(&$0) }
        guard s == .success, m.pointee.units.append(BringUpIOMMU(node: node, unit: unit)) else { return nil }
        return unit
    }

    /// DMA for one stream. `extra` lists further streams of the same device.
    func streamDMA(_ node: Int, _ stream: UInt32, coherent: Bool, mode: SMMUStreamMode = .isolated,
                   aperture: MMIORange? = nil, budget: UInt64 = 128 << 20, mappings: Int = 512,
                   extra: (Int) -> UInt32? = { _ in nil }) -> CoreDMA {
        guard let unit = iommu(node), let m = iommus() else { return .none }
        if let i = m.pointee.streams.firstIndex({ $0.node == node && $0.stream == stream }) {
            return .stream(m.pointee.streams[i].dma)
        }
        guard !m.pointee.streams.isFull else { return .none }
        var k = 0
        while let sid = k == 0 ? stream : extra(k) {
            k += 1
            guard case .v2(let p) = unit, let old = p.pointee.mapping(stream: sid), old.inherited else { continue }
            // Firmware's route for this device gives way to ours.
            requireReset()
            let r = p.pointee.reclaim(stream: sid)
            report("SMMU") { w in w.kv("reclaimed", hex: UInt64(old.stream)); w.kv("status", r.label) }
        }
        let chosen: SMMUStreamMode = wants("bypass") ? .bypass : mode
        guard let made = withArena({ CoreStreamDMA(driver: unit, backend: BringUpDMA(), stream: stream, mode: chosen,
                                                   coherent: coherent, aperture: aperture, budget: budget,
                                                   mappings: mappings, arena: &$0) }),
              let p = place(made) else {
            failed("SMMU", "attach") { $0.kv("sid", hex: UInt64(stream)) }
            block { unit.describe(&$0) }
            return .none
        }
        var entry = BringUpStream(node: node, stream: stream, unit: unit, dma: p)
        k = 1
        while let sid = extra(k) {
            k += 1
            let r = entry.extras == 3 ? .exhausted
                : p.pointee.domain.map { unit.attach(stream: sid, to: $0) } ?? unit.bypass(stream: sid)
            if r != .success {
                _ = entry.close()
                failed("SMMU", "attach", r) { $0.kv("sid", hex: UInt64(sid)) }
                return .none
            }
            entry.extra[entry.extras] = sid; entry.extras += 1
        }
        m.pointee.streams.append(entry)
        report("SMMU") { w in
            w.kv("sid", hex: UInt64(stream)); if k > 1 { w.kv("streams", k) }
            w.text(chosen == .isolated ? " isolated" : chosen == .identity ? " identity" : " bypass")
            if coherent { w.text(" coherent") }
        }
        return .stream(p)
    }

    /// DMA for a platform device, through the SMMU its `iommus` names.
    func dma(_ node: Int, mode: SMMUStreamMode = .isolated, aperture: MMIORange? = nil,
             budget: UInt64 = 128 << 20, mappings: Int = 512) -> CoreDMA {
        let t = tree, coherent = t[node].coherent
        guard let list = t.property(node, "iommus") else { return .direct(BringUpDeviceDMA(coherent: coherent)) }
        guard let owner = t.reference(node, "iommus"), let cells = t.cell(owner, "#iommu-cells"), cells == 1 || cells == 2 else {
            failed("SMMU", "iommus", .unsupported); return .none
        }
        let stride = Int(cells) + 1
        func sid(_ i: Int) -> UInt32? {
            guard t.reference(node, "iommus", i * stride) == owner, let id = Bytes.be32(list, (i * stride + 1) * 4) else { return nil }
            return cells == 2 ? SMMUv2Stream.encode(id: id, mask: Bytes.be32(list, (i * stride + 2) * 4) ?? 0) : id
        }
        guard let first = sid(0) else { return .none }
        return streamDMA(owner, first, coherent: coherent, mode: mode, aperture: aperture, budget: budget,
                         mappings: mappings, extra: sid)
    }

    /// DMA for a PCI function below `host`.
    func dma(pci host: Int, requester: UInt16, windows: PCIHostWindows, budget: UInt64 = 128 << 20,
             mappings: Int = 512) -> CoreDMA {
        let t = tree, coherent = t[host].coherent
        guard let map = t.property(host, "iommu-map") else { return .direct(BringUpDeviceDMA(coherent: coherent)) }
        guard let e = SMMUMap.lookup(map, rid: UInt32(requester), mask: t.cell(host, "iommu-map-mask") ?? .max),
              let owner = t.node(phandle: e.controller) else { failed("SMMU", "iommu-map", .unsupported); return .none }
        var aperture: MMIORange?
        if let unit = iommu(owner), unit.inputBits >= 32 {
            aperture = windows.dmaAperture(within: CoreStreamDMA.defaultAperture, need: budget)
        }
        return streamDMA(owner, e.id, coherent: coherent, aperture: aperture, budget: budget, mappings: mappings)
    }

    /// Reports what firmware left in each SMMU without changing it.
    func inspectIOMMUs() -> Bool {
        let t = tree
        var seen = 0, n = 0
        while n < t.count {
            let i = n
            n += 1
            guard t[i].enabled, t.has(i, "#iommu-cells"), let c = t.property(i, "compatible") else { continue }
            let v3 = t.isCompatible(i, "arm,smmu-v3"), variant = SMMUv2Variant(compatible: c)
            // The GPU's SMMU is unreachable until the GPU is powered.
            guard v3 || (variant != nil && variant != .adreno), let regs = registers(i) else { continue }
            seen += 1
            if v3 {
                let ctl = regs.read32(0x20), gbpa = regs.read32(0x44), cfg = regs.read32(0x88), base = regs.load64(0x80)
                let id0 = regs.read32(0), id1 = regs.read32(4), err = regs.read32(0x60) ^ regs.read32(0x64)
                report("SMMU") { w in
                    w.kv("at", hex: regs.base); w.kv("cr0", hex: UInt64(ctl)); w.kv("gbpa", hex: UInt64(gbpa))
                    w.kv("idr0", hex: UInt64(id0)); w.kv("idr1", hex: UInt64(id1))
                    w.kv("table", hex: base); w.kv("cfg", hex: UInt64(cfg)); w.kv("err", hex: UInt64(err))
                }
            } else if var v = SMMUv2Inspector(regs: regs) {
                report("SMMU") { w in
                    w.kv("at", hex: regs.base); w.kv("idr0", hex: UInt64(v.info.id0)); w.kv("idr1", hex: UInt64(v.info.id1))
                    w.kv("idr2", hex: UInt64(v.info.id2)); w.kv("gfsr", hex: UInt64(regs.read32(0x48)))
                }
                block(quiet: true) { v.describe(&$0) }
            } else {
                failed("SMMU", "probe", .unsupported) { $0.kv("at", hex: regs.base); $0.kv("idr0", hex: UInt64(regs.read32(0x20))) }
            }
        }
        return seen > 0
    }
}
