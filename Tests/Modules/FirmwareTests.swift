import SwiftOSDriverCore
import SwiftOSFirmware

struct Blob {
    var b: [UInt8]
    init(_ n: Int) { b = [UInt8](repeating: 0, count: n) }
    init(_ sig: String, _ n: Int, rev: UInt8 = 5) {
        self.init(n)
        put(0, Array(sig.utf8)); le(4, UInt64(n), 4); b[8] = rev
        put(10, Array("QCOM  ".utf8)); put(16, Array("QCOMEDK2".utf8))
    }
    mutating func put(_ o: Int, _ v: [UInt8]) { b.replaceSubrange(o..<o + v.count, with: v) }
    mutating func le(_ o: Int, _ v: UInt64, _ n: Int) {
        for i in 0..<n { b[o + i] = UInt8(truncatingIfNeeded: v >> UInt64(i * 8)) }
    }
    mutating func sum(_ at: Int = 9, _ range: Range<Int>? = nil) {
        b[at] = 0
        let s = b[range ?? 0..<b.count].reduce(UInt8(0), &+)
        b[at] = 0 &- s
    }
    var sealed: [UInt8] { var c = self; c.sum(); return c.b }
}

func keep(_ bytes: [UInt8]) -> UnsafeRawBufferPointer {
    let p = UnsafeMutableRawBufferPointer.allocate(byteCount: max(bytes.count, 1), alignment: 8)
    p.copyBytes(from: bytes)
    return UnsafeRawBufferPointer(start: p.baseAddress, count: bytes.count)
}

func table(_ bytes: [UInt8]) -> ACPITable { ACPITable(keep(bytes))! }

struct FakeMemory: FirmwareMemory {
    var regions: [UInt64: UnsafeRawBufferPointer] = [:]
    func bytes(at address: UInt64, count: Int) -> UnsafeRawBufferPointer? {
        for (base, r) in regions where address >= base && address - base <= UInt64(r.count) {
            let o = Int(address - base)
            if count <= r.count - o { return UnsafeRawBufferPointer(rebasing: r[o..<o + count]) }
        }
        return nil
    }
}

func render(_ body: (inout TextWriter) -> Void) -> String {
    var buffer = [UInt8](repeating: 0, count: 65536)
    return buffer.withUnsafeMutableBytes { raw in
        var w = TextWriter(storage: raw)
        body(&w)
        check(!w.truncated)
        return String(decoding: w.written, as: UTF8.self)
    }
}

struct FDTBuilder {
    var s: [UInt8] = []
    var strings: [UInt8] = []
    static func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)] }
    mutating func pad() { while s.count % 4 != 0 { s.append(0) } }
    mutating func begin(_ n: String) { s += Self.be(1) + Array(n.utf8) + [0]; pad() }
    mutating func end() { s += Self.be(2) }
    mutating func prop(_ n: String, _ v: [UInt8]) {
        let o = UInt32(strings.count)
        strings += Array(n.utf8) + [0]
        s += Self.be(3) + Self.be(UInt32(v.count)) + Self.be(o) + v
        pad()
    }
    mutating func str(_ n: String, _ v: String...) { prop(n, v.flatMap { Array($0.utf8) + [0] }) }
    mutating func cells(_ n: String, _ v: UInt32...) { prop(n, v.flatMap(Self.be)) }
    func finish() -> [UInt8] {
        let st = s + Self.be(9)
        let total = 56 + st.count + strings.count
        var h: [UInt8] = []
        for v in [0xd00d_feed, UInt32(total), 56, UInt32(56 + st.count), 40, 17, 16, 0, UInt32(strings.count), UInt32(st.count)] {
            h += Self.be(v)
        }
        return h + [UInt8](repeating: 0, count: 16) + st + strings
    }
}

@main
struct FirmwareTests {
    static func main() {
        acpi()
        malformed()
        smbios()
        efi()
        pci()
        deviceTree()
        print("firmware tests: \(checksRun) checks passed")
    }

    static func madt() -> [UInt8] {
        var t = Blob("APIC", 44 + 80 * 3 + 24 + 16 + 20)
        var o = 44
        for i in 0..<3 {
            t.b[o] = 0x0b; t.b[o + 1] = 80
            t.le(o + 8, UInt64(i), 4); t.le(o + 12, i == 2 ? 0 : 1, 4)
            t.le(o + 68, UInt64(i) << 8, 8); t.b[o + 76] = UInt8(i)
            o += 80
        }
        t.b[o] = 0x0c; t.b[o + 1] = 24; t.le(o + 8, 0x1700_0000, 8); t.b[o + 20] = 3; o += 24
        t.b[o] = 0x0e; t.b[o + 1] = 16; t.le(o + 4, 0x1708_0000, 8); t.le(o + 12, 0x48_0000, 4); o += 16
        t.b[o] = 0x0f; t.b[o + 1] = 20; t.le(o + 8, 0x1704_0000, 8)
        return t.sealed
    }

    static func aml() -> [UInt8] {
        func hid(_ k: String, _ v: String) -> [UInt8] { [0x08] + Array(k.utf8) + [0x0d] + Array(v.utf8) + [0] }
        var body = hid("_HID", "QCOM0F10") + hid("_HID", "QCOM0F10") + hid("_CID", "PNP0C50")
        body += [0x08] + Array("_HID".utf8) + [0x0c, 0x41, 0xd0, 0x0c, 0x0a]
        let pkg = [0x02, 0x0c, 0x41, 0xd0, 0x0c, 0x50] + [0x0d] + Array("MSFT0101".utf8) + [0]
        body += [0x08] + Array("_CID".utf8) + [0x12, UInt8(pkg.count + 1)] + pkg
        body += hid("_HID", "QTEC0001") + hid("_CID", "PNP0C50")
        body += [0x08] + Array("_HID".utf8) + [0x0d, 0x41]
        var t = Blob("DSDT", 36 + body.count, rev: 2)
        t.put(36, body)
        return t.sealed
    }

    static func acpi() {
        var fadt = Blob("FACP", 276, rev: 6)
        fadt.le(24, 0x8380, 4)
        fadt.le(112, 1 << 20, 4); fadt.le(129, 1, 2); fadt.le(140, 0x9000, 8)
        var gtdt = Blob("GTDT", 104 + 28, rev: 3)
        gtdt.le(56, 30, 4); gtdt.le(60, 6, 4); gtdt.le(64, 27, 4)
        gtdt.le(88, 1, 4); gtdt.le(92, 104, 4)
        gtdt.b[104] = 1; gtdt.le(106, 28, 2); gtdt.le(116, 0x2000_0000, 8)
        var mcfg = Blob("MCFG", 60, rev: 1)
        mcfg.le(44, 0x40_0000_0000, 8); mcfg.le(52, 4, 2); mcfg.b[55] = 1
        var iort = Blob("IORT", 48 + 60 + 68)
        iort.le(36, 2, 4); iort.le(40, 48, 4)
        iort.b[48] = 3; iort.le(49, 60, 2); iort.le(64, 0x1500_0000, 8); iort.le(72, 0x10_0000, 8)
        iort.b[108] = 4; iort.le(109, 68, 2); iort.le(124, 0x1600_0000, 8); iort.le(132, 1, 4)
        var tpm = Blob("TPM2", 76, rev: 4)
        tpm.le(40, 0x8000_0000, 8); tpm.le(48, 11, 4); tpm.le(60, 0x8200_1234, 4)
        var dbg2 = Blob("DBG2", 44 + 22 + 12 + 4, rev: 0)
        dbg2.le(36, 44, 4); dbg2.le(40, 1, 4)
        dbg2.le(45, 38, 2); dbg2.b[47] = 1; dbg2.le(56, 0x8000, 2); dbg2.le(58, 0x13, 2)
        dbg2.le(62, 22, 2); dbg2.le(70, 0x00a9_c000, 8)

        var mem = FakeMemory()
        let tables = [fadt.sealed, madt(), gtdt.sealed, mcfg.sealed, iort.sealed, tpm.sealed, dbg2.sealed]
        var xsdt = Blob("XSDT", 36 + 8 * tables.count, rev: 1)
        for (i, t) in tables.enumerated() {
            let a = UInt64(0x10000 + i * 0x1000)
            mem.regions[a] = keep(t)
            xsdt.le(36 + i * 8, a, 8)
        }
        mem.regions[0x2000] = keep(xsdt.sealed)
        var rsdp = Blob(36)
        rsdp.put(0, Array("RSD PTR ".utf8)); rsdp.b[15] = 2; rsdp.le(20, 36, 4); rsdp.le(24, 0x2000, 8)
        rsdp.sum(8, 0..<20); rsdp.sum(32)

        let root = ACPIRoot(rsdp: ACPIRootPointer(keep(rsdp.b))!, memory: mem)!
        check(root.count == 7 && root.find("SSDT") == nil)
        let s = ACPIPlatformSummary(root: root)
        check(s.vendor == .qualcomm && s.family == .snapdragonX1 && s.malformedTables == 0)
        check(s.processorCount == 2 && s.efficiencyClasses == 3)
        check(s.gicDistributor == 0x1700_0000 && s.gicVersion == 3 && s.itsCount == 1)
        check(s.gicRedistributor == MMIORange(base: 0x1708_0000, length: 0x48_0000))
        check(s.psci == .smc && s.hardwareReduced && s.dsdtAddress == 0x9000)
        check(s.timer?.nonSecureEL1 == InterruptRoute(domain: .system, number: 30, trigger: .levelLow))
        check(s.timer?.alwaysOn == true && s.timer?.firstWatchdog.base == 0x2000_0000)
        check(s.pciSegmentCount == 1 && s.iommuCount == 2 && s.iommuKind == .armSMMUv2)
        check(s.tpm?.interface == .firmwareSMC && s.tpm?.smcFunction == 0x8200_1234)
        check(s.debugSerial?.kind == .qualcommGENI && s.debugSerial?.address == 0xa9_c000)

        let text = render { InventoryReport.write(root: root, summary: s, to: &$0) }
        check(text.contains("acpi.tables: FACP APIC GTDT MCFG IORT TPM2 DBG2\n"), text)
        check(text.contains("acpi.cpus: 2\n") && text.contains("acpi.serial: qcom-geni type=0x13 0xa9c000\n"), text)

        var registry = DeviceRegistry(storage: storage(16))
        InventoryReport.register(root: root, summary: s, into: &registry)
        check(registry.count == 7 && registry.rejectedCount == 0, "\(registry.count)")

        var ids: [String] = []
        AMLIdentifierScanner.scan(table(aml())) { n, c in
            ids.append((c ? "c:" : "h:") + String(decoding: (0..<Int(n.count)).map { n.byte(at: $0) }, as: UTF8.self))
        }
        check(ids == ["h:QCOM0F10", "h:QCOM0F10", "c:PNP0C50", "h:PNP0C0A", "c:PNP0C50", "c:MSFT0101", "h:QTEC0001", "c:PNP0C50"], "\(ids)")
        var seen = 0
        let listed = render { InventoryReport.writeAMLIdentifiers(table(aml()), seen: storage(8), seenCount: &seen, to: &$0) }
        check(listed == "device acpi QCOM0F10 i2c qualcomm\ndevice acpi PNP0C0A power-supply standard\ndevice acpi QTEC0001 input standard\n", listed)

        // x86 tables.
        var x86 = Blob("APIC", 44 + 8 + 12 + 16)
        x86.b[45] = 8; x86.le(48, 1, 4)
        x86.b[52] = 1; x86.b[53] = 12; x86.le(56, 0xfec0_0000, 4)
        x86.b[64] = 9; x86.b[65] = 16; x86.le(68, 300, 4); x86.le(72, 1, 4)
        var entries: [ACPIInterruptEntry] = []
        check(ACPIInterruptTable(table(x86.sealed))!.forEach { entries.append($0) })
        check(entries == [.localAPIC(id: 0, enabled: true), .ioAPIC(address: 0xfec0_0000, gsiBase: 0), .localAPIC(id: 300, enabled: true)])

        var dmar = Blob("DMAR", 64, rev: 1)
        dmar.le(50, 16, 2); dmar.le(56, 0xfed9_0000, 8)
        var ivrs = Blob("IVRS", 48 + 24 + 40, rev: 2)
        ivrs.b[48] = 0x10; ivrs.le(50, 24, 2); ivrs.le(56, 0xfd20_0000, 8)
        ivrs.b[72] = 0x11; ivrs.le(74, 40, 2); ivrs.le(80, 0xfd20_0000, 8)
        var kinds: [IOMMUKind] = []
        check(ACPIIOMMUTables.forEach(in: table(dmar.sealed)) { kinds.append($0.kind) })
        check(ACPIIOMMUTables.forEach(in: table(ivrs.sealed)) { kinds.append($0.kind) })
        check(kinds == [.intelVTd, .amdVi])

        var spcr = Blob("SPCR", 80, rev: 2)
        spcr.b[36] = 3; spcr.le(44, 0x0900_0000, 8); spcr.le(54, 33, 4)
        let port = FirmwareSerialPort(spcr: table(spcr.sealed))
        check(port?.kind == .pl011 && port?.interrupt == 33 && port?.memoryMapped == true)
    }

    static func malformed() {
        var bad = madt()
        bad[50] ^= 1
        check(ACPITable(keep(bad)) == nil)
        check(ACPITable(keep(Array(madt().prefix(100)))) == nil)
        check(ACPIRootPointer(keep([UInt8](repeating: 0, count: 36))) == nil)

        var zero = Blob("APIC", 48)
        zero.b[44] = 0x0b
        check(!ACPIInterruptTable(table(zero.sealed))!.forEach { _ in })
        var iort = Blob("IORT", 64)
        iort.le(36, 5, 4); iort.le(40, 48, 4)
        check(!ACPIIOMMUTables.forEach(in: table(iort.sealed)) { _ in })
        var mcfg = Blob("MCFG", 60)
        mcfg.le(44, 0x1000_0000, 8); mcfg.b[54] = 9; mcfg.b[55] = 3
        check(ACPIPCIConfigurationTable(table(mcfg.sealed))!.window(at: 0) == nil)

        // Every truncation and a spread of corruptions must be survivable.
        var seed: UInt32 = 1
        for (sig, base) in [("APIC", madt()), ("DSDT", aml()), ("GTDT", Blob("GTDT", 140).sealed),
                            ("IORT", Blob("IORT", 140).sealed), ("DBG2", Blob("DBG2", 140).sealed),
                            ("DMAR", Blob("DMAR", 140).sealed), ("IVRS", Blob("IVRS", 140).sealed)] {
            for round in 0..<200 {
                var t = Blob(sig, max(36, round < 100 ? 36 + (base.count - 36) * round / 100 : base.count))
                t.put(36, Array(base[36..<t.b.count]))
                if round >= 100 {
                    for _ in 0..<12 {
                        seed = seed &* 1_103_515_245 &+ 12345
                        let i = 36 + Int(seed >> 8) % (t.b.count - 36)
                        t.b[i] = UInt8(truncatingIfNeeded: seed >> 20)
                    }
                }
                let tb = table(t.sealed)
                ACPIInterruptTable(tb)?.forEach { _ in }
                _ = ACPITimerTable(tb)
                ACPIIOMMUTables.forEach(in: tb) { _ in }
                _ = FirmwareSerialPort(dbg2: tb)
                AMLIdentifierScanner.scan(tb) { _, _ in }
            }
        }
    }

    static func smbiosStruct(_ type: UInt8, _ len: Int, _ fields: [(Int, String)]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: len)
        b[0] = type; b[1] = UInt8(len)
        for (i, f) in fields.enumerated() {
            b[f.0] = UInt8(i + 1)
            b += Array(f.1.utf8) + [0]
        }
        if fields.isEmpty { b.append(0) }
        return b + [0]
    }

    static func smbios() {
        let t = smbiosStruct(0, 0x18, [(4, "LENOVO"), (5, "TCCN34WW")])
            + smbiosStruct(1, 0x1b, [(4, "LENOVO"), (5, "83QR"), (6, "Yoga Slim 7 14Q8Y11"), (7, "SERIAL123"), (0x1a, "Yoga Slim 7 14Q8Y11")])
            + smbiosStruct(4, 0x30, [(7, "Qualcomm"), (0x10, "Snapdragon(R) X2 Elite - X2E88100")])
            + smbiosStruct(127, 4, [])
        var ep = Blob(24)
        ep.put(0, Array("_SM3_".utf8)); ep.b[6] = 24; ep.le(12, UInt64(t.count), 4); ep.le(16, 0x1000, 8); ep.sum(5)
        check(SMBIOSEntryPoint(keep(ep.b))?.tableLength == t.count)
        let id = SMBIOSIdentity(table: keep(t))
        check(id.board == .lenovoYogaSlim7xGen11 && id.socFamily == .snapdragonX2Glymur)
        let text = render {
            InventoryReport.write(identity: id, to: &$0)
            InventoryReport.write(board: id.board, family: id.socFamily, to: &$0)
        }
        check(text.contains("bios.version: TCCN34WW\n") && !text.contains("SERIAL123"))
        check(text.contains("soc.devicetree: lenovo,yoga-slim7x-gen11\n"))
        for n in 0..<t.count { _ = SMBIOSIdentity(table: keep(Array(t.prefix(n)))) }
    }

    static func efi() {
        let regions: [(UInt64, UInt64, UInt64, UInt64)] = [
            (0, 0x8000_0000, 0x100, 0), (7, 0x8010_0000, 0x1000, 0), (4, 0x8110_0000, 0x10, 0),
            (9, 0x8111_0000, 0x10, 0), (6, 0x8112_0000, 0x10, 1 << 63), (11, 0x1000_0000, 0x10, 1 << 63),
            (7, 0x9000_0000, 0x10, 0x40000),
        ]
        var m = Blob(48 * regions.count)
        for (i, r) in regions.enumerated() {
            m.le(i * 48, r.0, 4); m.le(i * 48 + 8, r.1, 8); m.le(i * 48 + 24, r.2, 8); m.le(i * 48 + 32, r.3, 8)
        }
        let map = EFIMemoryMap(bytes: keep(m.b), descriptorSize: 48)!
        check(map.totalBytes(.usable) == 0x1010 * 4096)
        check(map.region(at: 6)?.kind == .reserved && map.region(at: 5)?.kind == .mmio)
        check(map.isReadableRAM(address: 0x8110_f000, length: 0x2000))
        check(!map.isReadableRAM(address: 0x800f_f000, length: 0x2000))
        check(!map.isReadableRAM(address: 0x1000_0000, length: 4))
        check(map.findPlacement(length: 0x40_0000, alignment: 0x20_0000) == 0x8020_0000)
        check(map.findPlacement(length: 0x1000_0000, alignment: 0x1000) == nil)
        check(EFIMemoryMap(bytes: keep(m.b), descriptorSize: 32) == nil)

        let fb = BootFramebuffer(base: 0xe000_0000, size: 0x200_0000, width: 2880, height: 1800, strideInPixels: 2880, pixelFormat: 1)
        check(fb?.format == .bgrx8888 && fb?.range.length == 2880 * 1800 * 4)
        check(BootFramebuffer(base: 0xe000_0000, size: 0x1000, width: 2880, height: 1800, strideInPixels: 2880, pixelFormat: 1) == nil)
        check(BootFramebuffer(base: 0xe000_0000, size: 0x200_0000, width: 800, height: 600, strideInPixels: 800, pixelFormat: 3) == nil)
    }

    struct FakePCI: PCIConfigAccess {
        var space: [UInt16: [UInt16: UInt32]]
        mutating func read32(_ a: PCIAddress, _ o: UInt16) -> UInt32 {
            guard let f = space[a.requesterID] else { return 0xffff_ffff }
            return f[o] ?? 0
        }
    }

    static func pci() {
        var cfg = FakePCI(space: [
            0x0000: [0: 0x0111_17cb, 8: 0x0604_0000, 0x0c: 0x0081_0000, 0x18: 0x0001_0100],
            0x0001: [0: 0x2222_17cb, 8: 0x0880_0000],
            0x0100: [0: 0x1107_17cb, 8: 0x0280_0001, 0x10: 0x0040_0004, 0x14: 0x6],
            // A bridge pointing back at its own bus must not loop.
            0x0008: [0: 0x3333_17cb, 8: 0x0604_0000, 0x0c: 0x0001_0000, 0x18: 0],
        ])
        let w = PCISegmentWindow(base: 0x4000_0000, segment: 0, startBus: 0, endBus: 15)
        var found: [PCIFunction] = []
        check(PCIEnumerator.enumerate(w, access: &cfg) { found.append($0) } == 4)
        let wifi = found.last!
        check(wifi.address.bus == 1 && wifi.parentBus == 0 && wifi.firstMemoryBAR == 0x6_0040_0000)
        check(wifi.descriptor.deviceClass == .wireless && wifi.revision == 1)
        check(wifi.address.ecamAddress(in: w) == 0x4010_0000)
        check(PCIEnumerator.enumerate(w, access: &cfg, limit: 2) { _ in } == 2)
    }

    static func deviceTree() {
        var f = FDTBuilder()
        f.begin("")
        f.str("model", "Test Board")
        f.str("compatible", "lenovo,yoga-slim7x-gen11", "qcom,glymur")
        f.cells("#address-cells", 2); f.cells("#size-cells", 2); f.cells("interrupt-parent", 1)
        f.begin("cpus"); f.cells("#address-cells", 2); f.cells("#size-cells", 0)
        for i: UInt32 in 0..<3 { f.begin("cpu@\(i)"); f.str("device_type", "cpu"); f.cells("reg", 0, i << 8); f.end() }
        f.end()
        f.begin("reserved-memory"); f.cells("#address-cells", 2); f.cells("#size-cells", 2); f.prop("ranges", [])
        f.begin("tz@8a000000"); f.cells("reg", 0, 0x8a00_0000, 0, 0x10_0000); f.prop("no-map", []); f.end()
        f.end()
        f.begin("soc@0"); f.str("compatible", "simple-bus"); f.cells("#address-cells", 2); f.cells("#size-cells", 2)
        f.cells("ranges", 0, 0, 0x10, 0, 0, 0x4000_0000)
        f.begin("rng@10c3000"); f.str("compatible", "qcom,glymur-trng", "qcom,trng")
        f.cells("reg", 0, 0x010c_3000, 0, 0x1000); f.cells("interrupts", 0, 100, 4); f.end()
        f.begin("usb@a600000"); f.str("compatible", "qcom,glymur-dwc3", "qcom,snps-dwc3")
        f.cells("reg", 0, 0x0a60_0000, 0, 0xfc100); f.cells("iommus", 5, 0x40); f.prop("dma-coherent", [])
        f.cells("interrupts-extended", 1, 2, 7, 4); f.end()
        f.begin("mmc@8804000"); f.str("compatible", "qcom,sdhci-msm-v5"); f.str("status", "disabled"); f.end()
        f.begin("i2c@a80000"); f.str("compatible", "qcom,geni-i2c"); f.cells("reg", 0, 0xa8_0000, 0, 0x4000)
        f.cells("#address-cells", 1); f.cells("#size-cells", 0)
        f.begin("keyboard@3a"); f.str("compatible", "hid-over-i2c"); f.cells("reg", 0x3a)
        f.cells("interrupts-extended", 2, 67, 8); f.end()
        f.end()
        f.begin("intc"); f.str("compatible", "arm,gic-v3"); f.cells("#interrupt-cells", 3); f.cells("phandle", 1); f.end()
        f.begin("tlmm"); f.str("compatible", "qcom,glymur-tlmm"); f.cells("#interrupt-cells", 2); f.cells("phandle", 2); f.end()
        f.end()
        f.end()
        let blob = f.finish()
        let tree = DeviceTreeInventory(keep(blob))!
        check(tree.socFamily == .snapdragonX2Glymur && tree.board == .lenovoYogaSlim7xGen11)
        var nodes: [String: DeviceTreeNode] = [:]
        check(tree.forEachNode { nodes[String(decoding: $0.name, as: UTF8.self)] = $0 })
        check(nodes["rng@10c3000"]?.registers == MMIORange(base: 0x10_010c_3000, length: 0x1000))
        check(nodes["rng@10c3000"]?.interrupt.number == 132)
        check(nodes["usb@a600000"]?.interrupt.number == 4103)
        check(nodes["keyboard@3a"]?.interrupt == InterruptRoute(domain: .secondary, number: 67, trigger: .levelLow, controller: 2))
        check(nodes["usb@a600000"]?.dma == DMARequirements(translation: .iommu, coherent: true, streamID: 0x40))
        check(nodes["mmc@8804000"]?.enabled == false)
        check(nodes["keyboard@3a"]?.rawAddress == 0x3a && nodes["keyboard@3a"]?.registers.isValid == false)
        check(nodes["cpu@2"]?.rawAddress == 0x200)
        let text = render { InventoryReport.write(tree: tree, to: &$0) }
        check(text.contains("dt.model: Test Board\n") && text.contains("dt.cpus: 3\n") && text.contains("dt.no_map_regions: 1\n"), text)
        check(text.contains("device dt qcom,trng entropy qualcomm mmio=0x10010c3000+0x1000 irq=132\n"), text)
        check(!text.contains("sdhci"))

        check(DeviceTreeInventory(keep(Array(blob.prefix(100)))) == nil)
        for i in stride(from: 56, to: blob.count, by: 3) {
            var c = blob
            c[i] ^= 0xff
            DeviceTreeInventory(keep(c))?.forEachNode { _ in }
        }
    }
}
