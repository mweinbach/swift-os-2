import SwiftOSDriverCore
import SwiftOSFirmware

typealias CorePCIePHY = PCIeQMPPHY<BringUpRegisters, CoreResources, BringUpDriverClock>
typealias CorePCIeRoot = PCIeQcomHost<BringUpRegisters, CoreResources, CorePCIePHY, BringUpDriverClock>
typealias CorePCIHost = PCIHost<CorePCIConfig>
typealias CoreNVMe = PCIeNVMe<BringUpRegisters, BringUpDriverClock, CoreDMA>

enum CorePCIConfig: PCIBusConfig {
    case ecam(PCIeECAM<BringUpRegisters>)
    case root(UnsafeMutablePointer<CorePCIeRoot>)

    func read32(bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) -> UInt32 {
        switch self {
        case .ecam(var e): return e.read32(bus: bus, device: device, function: function, offset: offset)
        case .root(let r): return r.pointee.read32(bus: bus, device: device, function: function, offset: offset)
        }
    }
    func write32(_ v: UInt32, bus: UInt8, device: UInt8, function: UInt8, offset: UInt16) {
        switch self {
        case .ecam(var e): e.write32(v, bus: bus, device: device, function: function, offset: offset)
        case .root(let r): r.pointee.write32(v, bus: bus, device: device, function: function, offset: offset)
        }
    }
}

struct BringUpPCI {
    var node: Int
    var host: CorePCIHost
    var root: UnsafeMutablePointer<CorePCIeRoot>?

    mutating func quiesce(_ i: Int) {
        if let d = host.device(i) { host.config.setBusMaster(d.location, false) }
    }
}

/// A PCI function with its registers mapped and its DMA set up.
struct BringUpPCIFunction {
    var bus: UnsafeMutablePointer<BringUpPCI>
    var index: Int
    var device: PCIeDevice
    var regs: BringUpRegisters
    var dma: CoreDMA
}

struct BringUpDisk {
    var bus: UnsafeMutablePointer<BringUpPCI>
    var index: Int
    var disk: CoreNVMe
}

/// ACPI tables in memory that firmware reserved for them.
struct BringUpFirmwareTables: FirmwareMemory {
    let map: EFIMemoryMap
    func bytes(at address: UInt64, count: Int) -> UnsafeRawBufferPointer? {
        guard count > 0, address < BringUpMap.limit, map.isReadableRAM(address: address, length: UInt64(count)),
              let me = BringUpDrivers.current else { return nil }
        let r = MMIORange(base: address, length: UInt64(count))
        return me.map(r, .memory) ? BringUp.view(r) : nil
    }
}

extension BringUpDrivers {
    func firmwareECAM(segment: UInt16) -> UInt64 {
        let rec = core.host.record
        guard rec.rsdp != 0, let map = EFIMemoryMap(bytes: BringUp.view(rec.memoryMap), descriptorSize: rec.descriptorSize) else { return 0 }
        let mem = BringUpFirmwareTables(map: map)
        guard let b = mem.bytes(at: rec.rsdp, count: 36), let p = ACPIRootPointer(b), let root = ACPIRoot(rsdp: p, memory: mem),
              let t = root.find("MCFG"), let mcfg = ACPIPCIConfigurationTable(t) else { return 0 }
        var i = 0
        while i < mcfg.count {
            if let w = mcfg.window(at: i), w.segment == segment, w.startBus == 0 { return w.base }
            i += 1
        }
        return 0
    }

    /// Whether firmware's memory map calls any part of `r` memory.
    func isRAM(_ r: MMIORange) -> Bool {
        let rec = core.host.record
        guard r.isValid else { return true }
        if r.overlaps(rec.arena) || r.overlaps(rec.image) { return true }
        guard let map = EFIMemoryMap(bytes: BringUp.view(rec.memoryMap), descriptorSize: rec.descriptorSize) else { return false }
        var i = 0
        while let g = map.region(at: i) {
            if g.rawType != 0 && g.rawType != 11 && g.rawType != 12 && g.range.overlaps(r) { return true }
            i += 1
        }
        return false
    }

    func idMap(_ n: Int, _ key: StaticString, _ mask: StaticString) -> PCIHostIDMap {
        guard let p = tree.property(n, key) else { return PCIHostIDMap() }
        let cells = tree.reference(n, key, 1).flatMap { tree.cell($0, "#iommu-cells") } ?? 1
        return PCIHostIDMap(p, mask: tree.cell(n, mask) ?? .max, cells: Int(min(cells, 2))) ?? PCIHostIDMap()
    }

    func describe(_ r: CorePCIeRoot, at: UInt64) {
        block { w in r.write(&w) }
        if r.status != .success {
            report("PCIE") { w in
                w.kv("at", hex: at); w.kv("dbi", hex: r.liveDBI); w.kv("atu", hex: r.liveATU)
                w.kv("phy", Int(r.phy.step.rawValue)); w.kv("phy-status", r.phy.status.label)
                w.kv("phy-err", hex: UInt64(r.phy.lastError))
                if !r.phy.failedResource.isEmpty { w.text(" res="); w.name(r.phy.failedResource) }
                describeRadioPower(&w)
            }
        }
    }

    /// Opens a PCI host bridge. A Qualcomm controller is adopted when
    /// firmware left its link up; `cold` allows training one from reset.
    func pci(_ n: Int, cold: Bool = false,
             power: (@convention(c) (UnsafeMutableRawPointer?, Bool) -> UInt8)? = nil,
             context: UnsafeMutableRawPointer? = nil) -> UnsafeMutablePointer<BringUpPCI>? {
        var i = 0
        while let b = d.pointee.shared.pci.at(i) { if b.pointee.node == n { return b }; i += 1 }
        let t = tree
        guard let ranges = t.property(n, "ranges"), let windows = PCIHostWindows(ranges: ranges) else {
            failed("PCIE", "ranges", .unsupported); return nil
        }
        let storage = table(PCIeDevice.self, 32)
        let last = UInt8(truncatingIfNeeded: min(t.cell(n, "bus-range", 1) ?? 255, 255))
        let segment = UInt16(truncatingIfNeeded: t.cell(n, "linux,pci-domain") ?? 0)
        let iommuMap = idMap(n, "iommu-map", "iommu-map-mask"), msiMap = idMap(n, "msi-map", "msi-map-mask")
        var made: BringUpPCI
        if t.isCompatible(n, "pci-host-ecam-generic") {
            let first = UInt8(truncatingIfNeeded: min(t.cell(n, "bus-range") ?? 0, 255))
            guard let r = registers(n), let e = PCIeECAM(r, firstBus: first, lastBus: last) else { failed("PCIE", "ecam"); return nil }
            var o = PCIHostOptions(.assign)
            o.firstBus = first; o.lastBus = e.lastBus; o.segment = segment
            var h = CorePCIHost(config: .ecam(e), windows: windows, options: o, storage: storage)
            h.iommuMap = iommuMap; h.msiMap = msiMap
            made = BringUpPCI(node: n, host: h)
        } else {
            guard let c = t.string(n, "compatible"), CorePCIeRoot.supports(c),
                  let parf = registers(n, named: "parf"), let dbi = registers(n, named: "dbi"),
                  let atu = registers(n, named: "atu"), let cfg = registers(n, named: "config") else {
                failed("PCIE", "layout", .unsupported); return nil
            }
            var port: Int?
            t.forEachChild(n) { k in if port == nil && t.isCompatible(k, "pciclass,0604") { port = k } }
            guard let phyNode = port.flatMap({ t.reference($0, "phys") }) ?? t.reference(n, "phys"),
                  let pc = t.string(phyNode, "compatible"), let pr = registers(phyNode),
                  let phy = CorePCIePHY(compatible: pc, regs: pr, resources: resources(phyNode), clock: clock) else {
                failed("PCIE", "phy", .unsupported); return nil
            }
            var s = PCIeQcomSetup(dbi: dbi.base, atu: atu.base, config: MMIORange(base: cfg.base, length: cfg.apertureByteCount),
                                  windows: windows, lanes: Int(t.cell(n, "num-lanes") ?? 0))
            if let dr = t.property(n, "dma-ranges"), let w = PCIHostWindows(ranges: dr) { s.dmaWindows = w }
            s.maxSpeed = Int(min(t.cell(n, "max-link-speed") ?? 0, 6))
            s.lastBus = max(last, 1); s.segment = segment
            s.iommuMap = iommuMap; s.msiMap = msiMap
            s.presets8 = t.property(n, "eq-presets-8gts") ?? Bytes.empty
            s.presets16 = t.property(n, "eq-presets-16gts") ?? Bytes.empty
            s.presets32 = t.property(n, "eq-presets-32gts") ?? Bytes.empty
            s.firmwareECAM = firmwareECAM(segment: segment)
            s.endpointPower = power; s.endpointContext = context
            guard let rc = CorePCIeRoot(parf: parf, dbi: dbi, atu: atu, config: cfg, resources: resources(n),
                                        port: port.map { resources($0) }, phy: phy, clock: clock, setup: s),
                  let root = place(rc) else { failed("PCIE", "setup", .invalidArgument); return nil }
            var st = DriverStatus.notReady
            let running = isRunning(n, clock: "cfg")
            if running {
                vote(n)
                st = root.pointee.adopt(map: { barRegisters($0) })
            } else if !cold { report("PCIE") { w in w.kv("at", hex: parf.base); w.text(" off") }; return nil }
            if st == .notReady && (!running || root.pointee.step == .inspect) && cold {
                vote(n)
                requireReset()
                assignClocks(n); assignClocks(phyNode)
                st = root.pointee.start()
            }
            describe(root.pointee, at: parf.base)
            guard st == .success else { return nil }
            var h = CorePCIHost(config: .root(root), windows: root.pointee.windows, options: root.pointee.hostOptions(), storage: storage)
            h.iommuMap = iommuMap; h.msiMap = msiMap
            made = BringUpPCI(node: n, host: h, root: root)
        }
        var c = clock
        let st = made.host.enumerate(clock: &c)
        let h = made.host
        report("PCIE") { w in
            w.kv("segment", Int(segment)); w.kv("devices", h.count); w.kv("status", st.label)
            if h.adopted { w.text(" adopted") }
            if h.unplaced > 0 { w.kv("unplaced", h.unplaced) }
        }
        i = 0
        while let dev = h.device(i) {
            let l = dev.isBridge ? nil : made.host.link(i)
            report("PCI") { w in
                w.byte(32); dev.location.write(&w); w.byte(32)
                w.hexDigits(UInt64(dev.vendor), digits: 4); w.byte(58); w.hexDigits(UInt64(dev.device), digits: 4)
                w.kv("class", hex: UInt64(dev.classCode))
                if let b = dev.firstMemory { w.text(" bar="); w.hex(b.cpu); w.byte(43); w.hex(b.bound) }
                if let l { w.kv("gen", Int(l.speed)); w.kv("lanes", Int(l.width)) }
            }
            i += 1
        }
        guard st == .success || st == .exhausted, let b = place(made), d.pointee.shared.pci.append(b) else {
            _ = made.root?.pointee.stop(); return nil
        }
        _ = keep("pcie", b, stop: { c in
            c.assumingMemoryBound(to: BringUpPCI.self).pointee.root.map { $0.pointee.stop() == .success } ?? true
        })
        return b
    }

    func barRegisters(_ r: MMIORange) -> BringUpRegisters? { isRAM(r) ? nil : registers(r) }

    /// Prepares one function for a driver. DMA is confined before bus
    /// mastering is turned on.
    func pciFunction(_ b: UnsafeMutablePointer<BringUpPCI>, _ i: Int, budget: UInt64 = 128 << 20,
                     mappings: Int = 512, limit: UInt64 = 16 << 20) -> BringUpPCIFunction? {
        var c = clock
        var s = b.pointee.host.powerUp(i, clock: &c)
        guard s == .success, var dev = b.pointee.host.device(i) else { failed("PCIE", "power", s); return nil }
        if let bar = dev.firstMemory, bar.size == 0 {
            _ = b.pointee.host.measureDevice(i)
            dev = b.pointee.host.device(i) ?? dev
        }
        guard let bar = dev.firstMemory, let regs = barRegisters(MMIORange(base: bar.cpu, length: min(bar.bound, limit))) else {
            failed("PCIE", "bar", .notReady); return nil
        }
        b.pointee.quiesce(i)
        let rid = (b.pointee.host.requester(i) ?? dev.location).requester
        let mem = dma(pci: b.pointee.node, requester: rid, windows: b.pointee.host.windows, budget: budget, mappings: mappings)
        guard mem.isUsable else { return nil }
        s = b.pointee.host.enable(i)
        guard s == .success else { failed("PCIE", "enable", s); return nil }
        return BringUpPCIFunction(bus: b, index: i, device: dev, regs: regs, dma: mem)
    }

    func startPCI() -> Bool {
        let t = tree, m = machine
        var up = 0, n = 0
        while n < t.count {
            let i = n
            n += 1
            guard t[i].enabled, let c = t.string(i, "compatible") else { continue }
            let generic = Bytes.equal(c, "pci-host-ecam-generic")
            guard generic || CorePCIeRoot.supports(c) else { continue }
            // Firmware shuts every link down. The radio's link is trained
            // here; others, which may lead to storage, only with `nvme`.
            if !generic && node(m.wireless.bus) == i {
                if wirelessBus() != nil { up += 1 }
                continue
            }
            guard let b = pci(i, cold: wants("nvme")) else { continue }
            up += 1
            // A real internal drive is opened only on explicit request.
            if (generic || wants("nvme")) && !core.host.plan.installed, let k = b.pointee.host.find(classCode: 0x010802) {
                if !generic { requireReset() }
                if !openNVMe(b, k) && generic { return false }
            }
        }
        return up > 0
    }

    func openNVMe(_ b: UnsafeMutablePointer<BringUpPCI>, _ i: Int) -> Bool {
        guard let kept = attachNVMe(b, i) else { return false }
        inspectDisk(&kept.pointee.disk)
        return true
    }

    /// Opens an NVMe drive read-only and keeps it until drivers stop.
    func attachNVMe(_ b: UnsafeMutablePointer<BringUpPCI>, _ i: Int) -> UnsafeMutablePointer<BringUpDisk>? {
        guard let dev = b.pointee.host.device(i) else { return nil }
        b.pointee.quiesce(i)
        var mem = dma(pci: b.pointee.node, requester: (b.pointee.host.requester(i) ?? dev.location).requester,
                      windows: b.pointee.host.windows)
        guard mem.isUsable else { return nil }
        var r = PCIeNVMeReport()
        guard let disk = CoreNVMe.attach(&b.pointee.host, i, clock: clock, dma: &mem, report: &r, map: { barRegisters($0) }) else {
            if r.memoryBusy { requireReset() }
            let x = r
            failed("NVME", "attach", x.status) { $0.kv("at", Int(x.step.rawValue)); $0.kv("raw", hex: UInt64(x.raw)) }
            return nil
        }
        guard let kept = place(BringUpDisk(bus: b, index: i, disk: disk)) else { return nil }
        report("NVME") { w in
            w.text(" model="); w.name(disk.model); w.kv("version", hex: UInt64(disk.version))
            w.kv("block", disk.geometry.blockBytes); w.kv("blocks", disk.geometry.blocks)
        }
        let ok = keep("nvme", kept, stop: { c in
            let k = c.assumingMemoryBound(to: BringUpDisk.self)
            let s = k.pointee.disk.close()
            k.pointee.bus.pointee.quiesce(k.pointee.index)
            return s == .success
        })
        return ok ? kept : nil
    }

    /// Reads the partition table and the top directory of the first FAT volume.
    func inspectDisk<D: StorageDriver>(_ disk: inout D) {
        let bs = disk.geometry.blockBytes
        let scratch = bytes(max(bs * 2, 4096) + 512)
        guard scratch.count > 0 else { return }
        var parts = FixedList(table(StoragePartition.self, 16))
        let s = PartitionTable.read(&disk, scratch: scratch, into: &parts)
        report("DISK") { w in w.kv("partitions", parts.count); w.kv("status", s.label) }
        var listed = false, i = 0
        while let p = parts.at(i) {
            i += 1
            report("PART") { w in
                w.kv("start", p.start); w.kv("blocks", p.blocks); w.kv("type", hex: p.type)
                if !p.name.isEmpty { w.text(" name="); w.name(p.name) }
            }
            if !listed, let win = StorageWindow(disk, start: p.start, blocks: p.blocks) { listed = listVolume(win, scratch) }
        }
        if !listed { _ = listVolume(disk, scratch) }
    }

    func listVolume<D: StorageDriver>(_ v: D, _ scratch: UnsafeMutableRawBufferPointer) -> Bool {
        guard var fat = USBFATReader(device: v, scratch: scratch) else { return false }
        var names = TextWriter(storage: bytes(400)), n = 0
        let root = fat.rootDirectory
        let s = fat.list(root) { e in
            n += 1
            if n <= 12 { names.byte(32); names.name(e.name); if e.isDirectory { names.byte(47) } }
        }
        let text = names.written, count = n
        report("FAT") { w in w.kv("entries", count); w.kv("status", s.label); w.raw(text) }
        return true
    }
}
