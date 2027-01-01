import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("probe_current_el") private func probeCurrentEL() -> UInt64
@_silgen_name("probe_counter_frequency") private func probeCounterFrequency() -> UInt64
@_silgen_name("probe_hcr") private func probeHCR() -> UInt64
@_silgen_name("probe_on_stack") private func probeOnStack(_ a: UInt64, _ b: UInt64, _ top: UInt64) -> UInt64

@_cdecl("efi_main")
func efiMain(_ image: UInt64, _ table: UInt64) -> UInt64 {
    guard let system = EFISystem(image: image, table: table) else { return 0x8000_0000_0000_0002 }
    // UEFI guarantees only 128 KiB of stack.
    let size = 1 << 20
    guard let stack = system.allocate(size) else { return 0x8000_0000_0000_0009 }
    let base = EFI.address(stack.baseAddress)
    let status = probeOnStack(image, table, (base + UInt64(size)) & ~15)
    system.free(base)
    return status
}

@_cdecl("probe_main")
func probeMain(_ image: UInt64, _ table: UInt64) -> UInt64 {
    guard let system = EFISystem(image: image, table: table),
          var probe = Probe(system: system)
    else { return 0x8000_0000_0000_0009 }
    probe.run()
    return EFI.success
}

/// Firmware memory restricted to RAM described by the UEFI memory map.
struct ProbeMemory: FirmwareMemory {
    let map: EFIMemoryMap?

    func bytes(at address: UInt64, count: Int) -> UnsafeRawBufferPointer? {
        guard address >= 0x1000, count > 0, let map else { return nil }
        let length = UInt64(count)
        guard map.isReadableRAM(address: address, length: length)
                || isCacheableReserved(map, address, length)
        else { return nil }
        return EFI.view(address, count)
    }

    /// Some firmware keeps ACPI tables in reserved memory. Accept it only
    /// when the whole range is inside one write-back cacheable region.
    private func isCacheableReserved(_ map: EFIMemoryMap, _ address: UInt64, _ length: UInt64) -> Bool {
        var index = 0
        while index < map.count {
            if let r = map.region(at: index), r.rawType == 0, r.attributes & 0x8 != 0,
               address >= r.range.base, address - r.range.base < r.range.length,
               length <= r.range.length - (address - r.range.base) {
                return true
            }
            index += 1
        }
        return false
    }
}

struct EFIPCIConfig: PCIConfigAccess {
    let io: UInt64
    mutating func read32(_ address: PCIAddress, _ offset: UInt16) -> UInt32 {
        var value: UInt32 = 0xffff_ffff
        // Width 2 is EfiPciIoWidthUint32.
        let status = withOut(&value) { EFI.function(io, 48, Fn4.self)(io, 2, UInt64(offset), 1, $0) }
        return status == EFI.success ? value : 0xffff_ffff
    }
}

struct EFIRandom: EntropySource {
    let rng: UInt64
    var kind: EntropySourceKind { .firmware }
    mutating func read(into buffer: UnsafeMutableRawBufferPointer) -> EntropyRead {
        let status = EFI.function(rng, 8, Fn3.self)(rng, 0, UInt64(buffer.count), EFI.address(buffer.baseAddress))
        return status == EFI.success ? .filled(byteCount: buffer.count) : .fault
    }
}

/// Read-only hardware inventory for UEFI machines. It writes only inside
/// `\SWIFTOS` on the volume it was loaded from, and only when that directory
/// already exists.
struct Probe {
    let system: EFISystem
    let volume: EFIVolume?
    var sink: CaptureSink?
    var saving: Bool { sink != nil }
    var rawMap = UnsafeRawBufferPointer(start: nil, count: 0)
    var mapStride = 0
    var identity: SMBIOSIdentity?
    let console: UnsafeMutableBufferPointer<UInt16>
    var out: TextWriter
    var memory: ProbeMemory
    var registry: DeviceRegistry
    var saved = 0
    var saveFailures = 0
    var shown = 0
    let report: UnsafeMutableRawBufferPointer
    let records: UnsafeMutableBufferPointer<DeviceRecord>
    let managed: Bool

    init?(system: EFISystem) {
        guard let report = system.allocate(512 << 10),
              let console = system.allocate(UInt16.self, count: 512),
              let records = system.allocate(DeviceRecord.self, count: 256),
              let mapBuffer = system.allocate(128 << 10)
        else { return nil }
        self.system = system
        self.console = console
        self.report = report
        self.records = records
        out = TextWriter(storage: report)
        registry = DeviceRegistry(storage: records)
        volume = EFIVolume(system: system)
        managed = volume?.exists(BootLoader.menuPath) == true
        if let volume, !managed, volume.exists("\\SWIFTOS") { sink = CaptureSink(volume: volume) } else { sink = nil }
        memory = ProbeMemory(map: nil)
        if let (size, stride) = system.memoryMap(into: mapBuffer) {
            rawMap = UnsafeRawBufferPointer(start: mapBuffer.baseAddress, count: size)
            mapStride = stride
            memory = ProbeMemory(map: EFIMemoryMap(
                bytes: UnsafeRawBufferPointer(start: mapBuffer.baseAddress, count: size),
                descriptorSize: stride
            ))
        }
    }

    mutating func flush() {
        let all = out.written
        if all.count > shown {
            system.print(UnsafeRawBufferPointer(rebasing: all[shown..<all.count]), scratch: console)
            shown = all.count
        }
    }

    func say(_ text: StaticString) { system.print(Bytes.view(text), scratch: console) }

    mutating func run() {
        system.disableWatchdog()
        system.clearScreen()
        if managed, let volume {
            if wasChainloaded() {
                sink = CaptureSink(volume: volume)
            } else {
                var board = KnownBoard.unknown
                var family = SoCFamily.unknown
                reportSMBIOS(&board, &family)
                if let root = acpiRoot() {
                    let s = ACPIPlatformSummary(root: root)
                    if family == .unknown || (family == .qualcommGeneric && s.vendor == .qualcomm) { family = s.family }
                }
                out = TextWriter(storage: report)
                guard var loader = BootLoader(probe: self, volume: volume, family: family) else { return }
                loader.run(&self)
                return
            }
        }
        let detected = capture()
        if saving { bootLive(family: detected, identity: identity) }
        finish()
    }

    /// Runs one capture from the boot menu.
    mutating func captureOnce() {
        guard let volume else { return }
        out = TextWriter(storage: report)
        registry = DeviceRegistry(storage: records)
        shown = 0; saved = 0; saveFailures = 0
        sink = CaptureSink(volume: volume)
        _ = capture()
    }

    mutating func capture() -> SoCFamily {
        out.line("SWIFTOS:UEFI_PROBE")
        reportFirmware()
        reportProcessor()
        flush()

        var board = KnownBoard.unknown
        var family = SoCFamily.unknown
        reportSMBIOS(&board, &family)
        let root = acpiRoot()
        var summary: ACPIPlatformSummary?
        if let root {
            let s = ACPIPlatformSummary(root: root)
            summary = s
            if family == .unknown || (family == .qualcommGeneric && s.vendor == .qualcomm) {
                family = s.family
            }
        }
        let detected = family
        let tree = loadDeviceTree()
        var mismatch = false
        if let tree {
            let described = tree.socFamily
            if family == .unknown || family == .qualcommGeneric || family == .nvidiaGeneric {
                if described != .unknown { family = described }
            } else if described != .unknown && described != family {
                mismatch = true
            }
            if board == .unknown { board = tree.board }
        }
        InventoryReport.write(board: board, family: family, to: &out)
        if mismatch { out.field("dt.soc_mismatch", "yes") }
        reportMemory()
        reportDisplay()
        reportSecurity()
        flush()

        if let root, let summary {
            InventoryReport.write(root: root, summary: summary, to: &out)
            InventoryReport.register(root: root, summary: summary, into: &registry)
            flush()
        } else {
            out.field("acpi", "unavailable")
            if let address = system.configurationTable(.acpi20) ?? system.configurationTable(.acpi10) {
                out.field("acpi.rsdp", hex: address)
            }
            flush()
        }

        // When saving, the detailed inventory goes only to the report file
        // so the summary stays readable on screen.
        reportPCI()
        if let root, let summary { reportACPIDetails(root, summary) }
        reportMemoryMap()
        if let tree { InventoryReport.write(tree: tree, to: &out) }
        if out.truncated { say("warning: report truncated\n") }
        if let sink {
            save("REPORT.TXT", out.written)
            if volume?.exists("\\SWIFTOS\\BASIC") != true, var capture = Capture(system: system, sink: sink) {
                say("capturing hardware details...\n")
                capture.run(memoryMap: rawMap, stride: mapStride, root: root,
                            copyFirmware: volume?.exists("\\SWIFTOS\\NOFW") != true)
                say("capture finished\n")
            }
            var line = LineBuffer()
            withUnsafeMutableBytes(of: &line) { raw in
                var w = TextWriter(storage: raw)
                w.text("saved "); w.decimal(UInt64(saved)); w.text(" files to \\SWIFTOS\\")
                CaptureSink.writeRun(sink.run, to: &w)
                if saveFailures > 0 { w.text(", failed "); w.decimal(UInt64(saveFailures)) }
                w.byte(10)
                system.print(w.written, scratch: console)
            }
        } else {
            flush()
            say("report not saved: no writable \\SWIFTOS directory on the boot volume\n")
        }
        return detected
    }

    struct LineBuffer {
        var a: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
    }

    func finish() {
        if wasChainloaded() { return }
        if volume?.exists("\\SWIFTOS\\AUTOEXIT") == true {
            say("SWIFTOS:UEFI_PROBE_DONE\n")
            system.reset(shutdown: true)
            return
        }
        if volume?.exists("\\SWIFTOS\\POWEROFF") == true {
            say("SWIFTOS:UEFI_PROBE_DONE\nPowering off in 10 seconds.\n")
            system.stall(microseconds: 10_000_000)
            system.reset(shutdown: true)
            return
        }
        say("SWIFTOS:UEFI_PROBE_DONE\nPress R to restart, S to shut down, or any other key to exit.\n")
        while system.readKey() != nil {}
        while true {
            if let key = system.readKey() {
                switch key | 0x20 {
                case 0x72: system.reset(shutdown: false)
                case 0x73: system.reset(shutdown: true)
                default: break
                }
                return
            }
            system.stall(microseconds: 20_000)
        }
    }

    // MARK: Output files

    mutating func save(_ name: StaticString, _ data: UnsafeRawBufferPointer) {
        save(Bytes.view(name), data)
    }

    mutating func save(_ name: UnsafeRawBufferPointer, _ data: UnsafeRawBufferPointer) {
        guard let sink else { return }
        if sink.save(name, data) { saved += 1 } else { saveFailures += 1 }
    }

    mutating func saveTable(_ table: ACPITable, index: Int) {
        guard saving else { return }
        // MSDM and SLIC carry product keys.
        if table.is("MSDM") || table.is("SLIC") { return }
        var line = LineBuffer()
        withUnsafeMutableBytes(of: &line) { raw in
            var w = TextWriter(storage: raw)
            var i = 0
            while i < 4 {
                let c = table.signatureBytes[i]
                let safe = (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
                w.byte(safe ? c : 0x5f)
                i += 1
            }
            w.byte(0x5f)
            w.decimal(UInt64(index))
            w.text(".AML")
            save(w.written, table.bytes)
        }
    }

    // MARK: Sections

    mutating func reportFirmware() {
        out.text("uefi.vendor: ")
        let vendor = EFI.u64(system.table + 24)
        var i: UInt64 = 0
        while vendor != 0 && i < 64 {
            let c = EFI.u16(vendor + i * 2)
            if c == 0 { break }
            out.byte(c >= 0x20 && c < 0x7f ? UInt8(c) : 0x3f)
            i += 1
        }
        out.byte(10)
        out.field("uefi.revision", hex: UInt64(system.revision))
        if let current = system.variable("BootCurrent", bytes: 2) {
            out.field("uefi.boot_current", hex: current)
        }
    }

    mutating func reportProcessor() {
        let el = probeCurrentEL()
        out.field("cpu.el", decimal: el)
        if el == 2 { out.field("cpu.hcr_el2", hex: probeHCR()) }
        let midr = AArch64Identification.midr
        out.field("cpu.midr", hex: midr)
        out.field("cpu.implementer", ProcessorIdentity(midr: midr).vendor.label)
        out.field("cpu.mpidr", hex: AArch64Identification.mpidr)
        out.field("cpu.counter_hz", decimal: probeCounterFrequency())
        InventoryReport.write(features: AArch64Identification.securityFeatures, to: &out)
    }

    mutating func reportSMBIOS(_ board: inout KnownBoard, _ family: inout SoCFamily) {
        guard let address = system.configurationTable(.smbios3) ?? system.configurationTable(.smbios),
              address != 0,
              let entry = SMBIOSEntryPoint(EFI.view(address, 32))
        else {
            out.field("smbios", "unavailable")
            return
        }
        // Some firmware keeps SMBIOS in reserved memory, so this read relies
        // on the checksummed entry point.
        let identity = SMBIOSIdentity(table: EFI.view(entry.tableAddress, entry.tableLength))
        InventoryReport.write(identity: identity, to: &out)
        self.identity = identity
        board = identity.board
        family = identity.socFamily
    }

    func acpiRoot() -> ACPIRoot<ProbeMemory>? {
        guard let address = system.configurationTable(.acpi20) ?? system.configurationTable(.acpi10),
              let head = memory.bytes(at: address, count: 20)
        else { return nil }
        let bytes = head[15] >= 2 ? (memory.bytes(at: address, count: 36) ?? head) : head
        guard let rsdp = ACPIRootPointer(bytes) else { return nil }
        return ACPIRoot(rsdp: rsdp, memory: memory)
    }

    /// Prefers `\SWIFTOS\BOARD.DTB` from the boot volume over a tree
    /// installed by firmware.
    mutating func loadDeviceTree() -> DeviceTreeInventory? {
        if let volume, volume.exists("\\SWIFTOS\\BOARD.DTB") {
            if let buffer = system.allocate(4 << 20),
               let size = volume.read("\\SWIFTOS\\BOARD.DTB", into: buffer),
               let tree = DeviceTreeInventory(UnsafeRawBufferPointer(start: buffer.baseAddress, count: size)) {
                out.field("dt.source", "file")
                return tree
            }
            out.field("dt.file", "invalid")
        }
        if let address = system.configurationTable(.deviceTree), address != 0,
           let size = DeviceTreeInventory.declaredSize(EFI.view(address, 40)),
           let tree = DeviceTreeInventory(EFI.view(address, size)) {
            out.field("dt.source", "firmware")
            return tree
        }
        out.field("dt.source", "none")
        return nil
    }

    mutating func reportMemory() {
        guard let map = memory.map else {
            out.field("memory", "unavailable")
            return
        }
        out.field("memory.regions", decimal: UInt64(map.count))
        out.field("memory.usable_mib", decimal: map.totalBytes(.usable) >> 20)
        out.field("memory.reserved_mib", decimal: map.totalBytes(.reserved) >> 20)
        out.field("memory.runtime_mib", decimal: map.totalBytes(.runtime) >> 20)
        if let spot = map.findPlacement(length: 64 << 20, alignment: 2 << 20) {
            out.field("memory.kernel_slot", hex: spot)
        } else {
            out.field("memory.kernel_slot", "none")
        }
    }

    mutating func reportDisplay() {
        guard let gop = system.handleProtocol(EFI.u64(system.table + 56), .graphics)
                ?? system.locateProtocol(.graphics)
        else {
            out.field("display", "none")
            return
        }
        let mode = EFI.u64(gop + 24)
        guard mode != 0 else { return }
        let info = EFI.u64(mode + 8)
        guard info != 0 else { return }
        let width = EFI.u32(info + 4), height = EFI.u32(info + 8)
        let format = EFI.u32(info + 12), stride = EFI.u32(info + 32)
        let base = EFI.u64(mode + 24), size = EFI.u64(mode + 32)
        out.text("display: ")
        out.decimal(UInt64(width)); out.text("x"); out.decimal(UInt64(height))
        out.text(" stride="); out.decimal(UInt64(stride))
        if let fb = BootFramebuffer(base: base, size: size, width: width, height: height,
                                    strideInPixels: stride, pixelFormat: format) {
            out.text(fb.format == .bgrx8888 ? " bgrx " : " rgbx ")
            out.range(fb.range)
        } else {
            out.text(" no-linear-framebuffer format=")
            out.decimal(UInt64(format))
        }
        out.byte(10)
    }

    func trust(_ name: StaticString) -> TrustState {
        guard let value = system.variable(name) else { return .unknown }
        return value == 1 ? .enabled : .disabled
    }

    func label(_ state: TrustState) -> StaticString {
        switch state {
        case .enabled: return "enabled"
        case .disabled: return "disabled"
        case .unknown: return "unknown"
        }
    }

    mutating func reportSecurity() {
        let report = BootTrustReport(secureBoot: trust("SecureBoot"), setupMode: trust("SetupMode"))
        out.field("security.secure_boot", label(report.secureBoot))
        out.field("security.setup_mode", label(report.setupMode))
        out.field("security.tcg2", system.locateProtocol(.tcg2) != nil ? "present" : "absent")

        var generator = SecureRandomGenerator()
        var scratch = LineBuffer()
        withUnsafeMutableBytes(of: &scratch) { raw in
            if let rng = system.locateProtocol(.rng) {
                var source = EFIRandom(rng: rng)
                var health = EntropyHealthMonitor()
                _ = generator.seed(from: &source, health: &health, scratch: raw)
            }
            if var source = AArch64RandomSource() {
                var health = EntropyHealthMonitor()
                _ = generator.seed(from: &source, health: &health, scratch: raw)
            }
        }
        out.field("security.entropy_sources", decimal: UInt64(generator.sourceCount))
    }

    /// Uses firmware's PCI I/O protocol, so no ECAM window is touched
    /// directly.
    mutating func reportPCI() {
        var count: UInt64 = 0
        system.forEachHandle(.pciIO) { handle in
            guard let io = system.handleProtocol(handle, .pciIO) else { return }
            var seg: UInt64 = 0, bus: UInt64 = 0, dev: UInt64 = 0, fn: UInt64 = 0
            let status = withOut(&seg) { s in withOut(&bus) { b in withOut(&dev) { d in
                withOut(&fn) { f in EFI.function(io, 112, Fn4.self)(io, s, b, d, f) }
            } } }
            guard status == EFI.success else { return }
            let address = PCIAddress(
                segment: UInt16(truncatingIfNeeded: seg), bus: UInt8(truncatingIfNeeded: bus),
                device: UInt8(truncatingIfNeeded: dev), function: UInt8(truncatingIfNeeded: fn)
            )
            var config = EFIPCIConfig(io: io)
            guard let function = PCIEnumerator.inspect(address, access: &config) else { return }
            count += 1
            let descriptor = function.descriptor
            registry.register(descriptor)
            InventoryReport.write(descriptor, to: &out)
        }
        out.field("pci.functions", decimal: count)
    }

    mutating func reportACPIDetails(_ root: ACPIRoot<ProbeMemory>, _ summary: ACPIPlatformSummary) {
        guard let seen = system.allocate(HardwareName.self, count: 512) else { return }
        var seenCount = 0
        if let dsdt = ACPITable.load(at: summary.dsdtAddress, from: memory, verifyChecksum: false) {
            save("DSDT.AML", dsdt.bytes)
            InventoryReport.writeAMLIdentifiers(dsdt, seen: seen, seenCount: &seenCount, to: &out)
        }
        var index = 0
        while index < root.count {
            if let table = root.table(at: index, verifyChecksum: false) {
                saveTable(table, index: index)
                if table.is("SSDT") {
                    InventoryReport.writeAMLIdentifiers(table, seen: seen, seenCount: &seenCount, to: &out)
                }
            }
            index += 1
        }
        out.field("devices.registered", decimal: UInt64(registry.count))
    }

    mutating func reportMemoryMap() {
        if let map = memory.map {
            var index = 0
            while index < map.count {
                if let r = map.region(at: index) {
                    out.text("memmap "); out.decimal(UInt64(r.rawType)); out.byte(32)
                    out.range(r.range); out.byte(32); out.hex(r.attributes); out.byte(10)
                }
                index += 1
            }
        }
    }
}
