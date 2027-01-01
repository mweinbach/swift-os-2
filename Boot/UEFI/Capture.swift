import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("probe_register") private func probeRegister(_ index: UInt64) -> UInt64
@_silgen_name("probe_cache") private func probeCache(_ selector: UInt64) -> UInt64

extension TextWriter {
    mutating func field(_ key: StaticString, _ value: UInt64) {
        byte(32); text(key); byte(61); decimal(value)
    }

    mutating func hexField(_ key: StaticString, _ value: UInt64) {
        byte(32); text(key); byte(61); hex(value)
    }

    mutating func dump(_ bytes: UnsafeRawBufferPointer) {
        var i = 0
        while i < bytes.count {
            hexDigits(UInt64(bytes[i]), digits: 2)
            i += 1
        }
    }

    mutating func blob(_ key: StaticString, _ bytes: UnsafeRawBufferPointer) {
        byte(32); text(key); byte(61); dump(bytes)
    }

    /// Formats a GUID stored in memory at `address`.
    mutating func guid(_ address: UInt64) {
        hexDigits(UInt64(EFI.u32(address)), digits: 8); byte(45)
        hexDigits(UInt64(EFI.u16(address + 4)), digits: 4); byte(45)
        hexDigits(UInt64(EFI.u16(address + 6)), digits: 4); byte(45)
        dump(EFI.view(address + 8, 2)); byte(45)
        dump(EFI.view(address + 10, 6))
    }

    /// Appends UCS-2 text as printable ASCII, percent-encoding anything that
    /// could break the `key=value` framing.
    mutating func wide(_ address: UInt64, limit: Int = 256) {
        var i = 0
        while i < limit {
            let c = EFI.u16(address + UInt64(i * 2))
            if c == 0 { return }
            if c > 0x20 && c < 0x7f && c != 0x25 && c != 0x3d {
                byte(UInt8(c))
            } else if c < 0x80 {
                byte(37); hexDigits(UInt64(c), digits: 2)
            } else {
                text("%u"); hexDigits(UInt64(c), digits: 4)
            }
            i += 1
        }
    }
}

/// Extended, read-only hardware capture written to `CAPTURE.TXT`. Each line
/// is a record type followed by `key=value` fields. `tools/capture` decodes it.
struct Capture {
    let system: EFISystem
    let sink: CaptureSink
    var out: TextWriter
    let scratch: UnsafeMutableRawBufferPointer
    var copiedFiles = 0
    var copiedBytes: UInt64 = 0
    var listed = 0

    init?(system: EFISystem, sink: CaptureSink) {
        guard let storage = system.allocate(8 << 20), let scratch = system.allocate(1 << 20) else { return nil }
        self.system = system
        self.sink = sink
        self.scratch = scratch
        out = TextWriter(storage: storage)
        out.line("swiftos-capture version=1")
    }

    var scratchAddress: UInt64 { EFI.address(scratch.baseAddress) }

    func scratchView(_ count: Int, at offset: Int = 0) -> UnsafeRawBufferPointer {
        EFI.view(scratchAddress + UInt64(offset), count)
    }

    /// Saves what has been gathered so far and records the next stage, so a
    /// firmware hang leaves partial results and names the culprit.
    mutating func checkpoint(_ stage: StaticString) {
        _ = sink.save("CAPTURE.TXT", out.written)
        _ = sink.save("STATUS.TXT", Bytes.view(stage))
    }

    mutating func run(memoryMap: UnsafeRawBufferPointer, stride: Int, root: ACPIRoot<ProbeMemory>?,
                      copyFirmware: Bool) {
        out.text("memmap"); out.field("stride", UInt64(stride)); out.field("size", UInt64(memoryMap.count)); out.byte(10)
        if memoryMap.count > 0 { _ = sink.save("MEMMAP.BIN", memoryMap) }
        checkpoint("registers\n")
        captureRegisters()
        checkpoint("tables\n")
        captureTables()
        captureSMBIOS()
        if let root { captureACPI(root) }
        captureDisplay()
        captureTPM()
        checkpoint("pci\n")
        capturePCI()
        checkpoint("storage\n")
        connectStorage()
        captureStorage()
        checkpoint("variables\n")
        captureVariables()
        checkpoint("protocols\n")
        captureProtocols()
        checkpoint("usb\n")
        captureUSB()
        checkpoint("boot\n")
        captureBootEnvironment(ProbeMemory(map: EFIMemoryMap(bytes: memoryMap, descriptorSize: stride)))
        checkpoint("volumes\n")
        captureVolumes(copy: copyFirmware)
        if out.truncated { _ = sink.save("TRUNC.TXT", Bytes.view("CAPTURE.TXT is truncated\n")) }
        checkpoint("complete\n")
    }

    // MARK: Processor

    /// Must match the order in Entry.S.
    static var registerNames: StaticString {
        "midr_el1 mpidr_el1 revidr_el1 ctr_el0 dczid_el0 clidr_el1 aidr_el1 cntfrq_el0 id_aa64pfr0_el1 id_aa64pfr1_el1 id_aa64pfr2_el1 id_aa64zfr0_el1 id_aa64smfr0_el1 id_aa64fpfr0_el1 id_aa64dfr0_el1 id_aa64dfr1_el1 id_aa64dfr2_el1 id_aa64isar0_el1 id_aa64isar1_el1 id_aa64isar2_el1 id_aa64isar3_el1 id_aa64mmfr0_el1 id_aa64mmfr1_el1 id_aa64mmfr2_el1 id_aa64mmfr3_el1 id_aa64mmfr4_el1 sctlr_elx ttbr0_elx tcr_elx mair_elx"
    }

    mutating func captureRegisters() {
        let names = Bytes.view(Self.registerNames)
        var index: UInt64 = 0
        var start = 0
        while start < names.count {
            var end = start
            while end < names.count && names[end] != 32 { end += 1 }
            out.text("reg name=")
            out.raw(UnsafeRawBufferPointer(rebasing: names[start..<end]))
            out.hexField("value", probeRegister(index))
            out.byte(10)
            index += 1
            start = end + 1
        }
        let clidr = probeRegister(5)
        var level: UInt64 = 0
        while level < 7 {
            let type = (clidr >> (level * 3)) & 7
            if type == 0 { break }
            if type >= 2 && type <= 4 { captureCache(level, instruction: false) }
            if type == 1 || type == 3 { captureCache(level, instruction: true) }
            level += 1
        }
    }

    mutating func captureCache(_ level: UInt64, instruction: Bool) {
        out.text("cache")
        out.field("level", level + 1)
        out.text(instruction ? " type=instruction" : " type=data")
        out.hexField("ccsidr", probeCache(level << 1 | (instruction ? 1 : 0)))
        out.byte(10)
    }

    // MARK: Firmware tables

    mutating func captureTables() {
        let count = min(EFI.u64(system.table + 104), 256)
        let entries = EFI.u64(system.table + 112)
        var i: UInt64 = 0
        while i < count {
            out.text("config guid=")
            out.guid(entries + i * 24)
            out.hexField("address", EFI.u64(entries + i * 24 + 16))
            out.byte(10)
            i += 1
        }

        if let esrt = system.configurationTable(.esrt), esrt != 0, EFI.u64(esrt + 8) == 1 {
            let n = min(UInt64(EFI.u32(esrt)), 128)
            i = 0
            while i < n {
                let e = esrt + 16 + i * 40
                out.text("esrt guid="); out.guid(e)
                out.field("type", UInt64(EFI.u32(e + 16)))
                out.hexField("version", UInt64(EFI.u32(e + 20)))
                out.hexField("lowest", UInt64(EFI.u32(e + 24)))
                out.hexField("flags", UInt64(EFI.u32(e + 28)))
                out.byte(10)
                i += 1
            }
        }

        if let tree = system.configurationTable(.deviceTree), tree != 0,
           let size = DeviceTreeInventory.declaredSize(EFI.view(tree, 40)) {
            _ = sink.save("FIRMWARE.DTB", EFI.view(tree, size))
        }
    }

    mutating func captureSMBIOS() {
        guard let address = system.configurationTable(.smbios3) ?? system.configurationTable(.smbios),
              address != 0, let entry = SMBIOSEntryPoint(EFI.view(address, 32)),
              let copy = system.allocate(entry.tableLength + 8)
        else { return }
        defer { system.free(EFI.address(copy.baseAddress)) }
        let used = SMBIOSRedactor.copy(EFI.view(entry.tableAddress, entry.tableLength), into: copy)
        _ = sink.save("SMBIOS.BIN", EFI.view(EFI.address(copy.baseAddress), used))
    }

    mutating func captureACPI(_ root: ACPIRoot<ProbeMemory>) {
        if let rsdp = system.configurationTable(.acpi20) ?? system.configurationTable(.acpi10) {
            out.text("rsdp"); out.hexField("address", rsdp); out.byte(10)
        }
        _ = sink.save("ROOT.AML", root.table.bytes)
        var i = 0
        while i < root.count {
            out.text("acpi")
            out.field("index", UInt64(i))
            out.hexField("address", root.address(at: i))
            if let t = root.table(at: i, verifyChecksum: false) {
                out.text(" sig=")
                var k = 0
                while k < 4 {
                    let c = t.bytes[k]
                    out.byte(c > 0x20 && c < 0x7f && c != 0x3d ? c : 0x5f)
                    k += 1
                }
                out.field("size", UInt64(t.bytes.count))
                out.field("checksum_ok", root.table(at: i) != nil ? 1 : 0)
                if t.is("FACP") { captureFACS(t, root.memory) }
            } else {
                out.text(" sig=unreadable")
            }
            out.byte(10)
            i += 1
        }
    }

    /// FACS has no standard header checksum.
    mutating func captureFACS(_ fadt: ACPITable, _ memory: ProbeMemory) {
        var address = Bytes.le64(fadt.bytes, 132) ?? 0
        if address == 0 { address = UInt64(Bytes.le32(fadt.bytes, 36) ?? 0) }
        guard address != 0, let head = memory.bytes(at: address, count: 8), Bytes.hasPrefix(head, "FACS"),
              let length = Bytes.le32(head, 4), length >= 64, length <= 4096,
              let body = memory.bytes(at: address, count: Int(length))
        else { return }
        _ = sink.save("FACS.BIN", body)
    }

    // MARK: Display and TPM

    mutating func captureDisplay() {
        var index: UInt64 = 0
        system.forEachHandle(.graphics) { handle in
            guard let gop = system.handleProtocol(handle, .graphics) else { return }
            let mode = EFI.u64(gop + 24)
            guard mode != 0 else { return }
            let modes = UInt64(EFI.u32(mode))
            out.text("gop")
            out.field("index", index)
            out.field("current", UInt64(EFI.u32(mode + 4)))
            out.field("modes", modes)
            out.hexField("base", EFI.u64(mode + 24))
            out.hexField("size", EFI.u64(mode + 32))
            writePath(handle)
            out.byte(10)
            var m: UInt64 = 0
            while m < min(modes, 256) {
                var size: UInt64 = 0, info: UInt64 = 0
                let status = withOut(&size) { s in withOut(&info) { EFI.function(gop, 0, Fn3.self)(gop, m, s, $0) } }
                if status == EFI.success && info != 0 {
                    if size >= 36 {
                        out.text("mode")
                        out.field("gop", index); out.field("index", m)
                        out.field("width", UInt64(EFI.u32(info + 4)))
                        out.field("height", UInt64(EFI.u32(info + 8)))
                        out.field("format", UInt64(EFI.u32(info + 12)))
                        out.field("stride", UInt64(EFI.u32(info + 32)))
                        out.byte(10)
                    }
                    system.free(info)
                }
                m += 1
            }
            index += 1
        }
        captureEDID(.edidDiscovered, "discovered")
        captureEDID(.edidActive, "active")
    }

    mutating func captureEDID(_ guid: GUID, _ kind: StaticString) {
        system.forEachHandle(guid) { handle in
            guard let p = system.handleProtocol(handle, guid) else { return }
            let size = Int(EFI.u32(p)), data = EFI.u64(p + 8)
            guard size >= 128, size <= 32768, data != 0 else { return }
            out.text("edid kind="); out.text(kind)
            out.blob("data", EFI.view(data, size))
            out.byte(10)
        }
    }

    mutating func captureTPM() {
        guard let tcg = system.locateProtocol(.tcg2) else { return }
        clear(64)
        scratch[0] = 64
        guard EFI.function(tcg, 0, Fn1.self)(tcg, scratchAddress) == EFI.success else { return }
        let b = scratchView(64)
        // EDK2 uses a naturally aligned layout (28 or 36 bytes); the TCG
        // specification packs the same fields (22 or 30 bytes).
        let aligned = b[0] == 28 || b[0] == 36
        let o = aligned ? 8 : 5
        let cmd = o + (aligned ? 10 : 9), maker = o + (aligned ? 16 : 13)
        out.text("tpm")
        out.field("present", UInt64(b[o + 8]))
        out.hexField("hashes", UInt64(Bytes.le32(b, o) ?? 0))
        out.hexField("logs", UInt64(Bytes.le32(b, o + 4) ?? 0))
        out.field("max_command", UInt64(Bytes.le16(b, cmd) ?? 0))
        out.hexField("manufacturer", UInt64(Bytes.be32(b, maker) ?? 0))
        if Int(b[0]) >= maker + 12 {
            out.field("banks", UInt64(Bytes.le32(b, maker + 4) ?? 0))
            out.hexField("active_banks", UInt64(Bytes.le32(b, maker + 8) ?? 0))
        }
        out.byte(10)
    }

    func clear(_ count: Int) {
        var i = 0
        while i < count { scratch[i] = 0; i += 1 }
    }

    mutating func writePath(_ handle: EFIHandle) {
        guard let path = system.handleProtocol(handle, .devicePath) else { return }
        writePath(at: path, limit: 1024)
    }

    mutating func writePath(at path: UInt64, limit: UInt64) {
        out.text(" path=")
        var length: UInt64 = 0
        while length + 4 <= limit {
            let node = path + length
            let size = Int(EFI.u16(node + 2))
            let type = EFI.u8(node), sub = EFI.u8(node + 1)
            if size < 4 || length + UInt64(size) > limit || (type == 0x7f && sub == 0xff) { break }
            // Blank device-unique identifiers: MAC, NVMe EUI-64, partition GUID.
            var hideFrom = 0, hideTo = 0
            if type == 3 && sub == 11 { hideFrom = 4; hideTo = 36 }
            if type == 3 && sub == 23 { hideFrom = 8; hideTo = 16 }
            if type == 4 && sub == 1 { hideFrom = 24; hideTo = 40 }
            let bytes = EFI.view(node, size)
            var i = 0
            while i < size {
                out.hexDigits(i >= hideFrom && i < hideTo ? 0 : UInt64(bytes[i]), digits: 2)
                i += 1
            }
            length += UInt64(size)
        }
    }

    // MARK: Buses and storage

    mutating func capturePCI() {
        system.forEachHandle(.pciIO) { handle in
            guard let io = system.handleProtocol(handle, .pciIO) else { return }
            var seg: UInt64 = 0, bus: UInt64 = 0, dev: UInt64 = 0, fn: UInt64 = 0
            let status = withOut(&seg) { s in withOut(&bus) { b in withOut(&dev) { d in
                withOut(&fn) { f in EFI.function(io, 112, Fn4.self)(io, s, b, d, f) }
            } } }
            guard status == EFI.success else { return }
            let read = EFI.function(io, 48, Fn4.self)
            var size = 4096
            if read(io, 2, 0, 1024, scratchAddress) != EFI.success {
                size = 256
                guard read(io, 2, 0, 64, scratchAddress) == EFI.success else { return }
            }
            out.text("pci")
            out.field("seg", seg); out.field("bus", bus); out.field("dev", dev); out.field("fn", fn)
            out.blob("config", scratchView(size))
            out.byte(10)

            let bars: UInt64 = EFI.u8(scratchAddress + 0x0e) & 0x7f == 1 ? 2 : 6
            var bar: UInt64 = 0
            while bar < bars {
                var resources: UInt64 = 0
                if withOut(&resources, { EFI.function(io, 128, Fn3.self)(io, bar, 0, $0) }) == EFI.success,
                   resources != 0 {
                    // ACPI QWORD address space descriptor.
                    if EFI.u8(resources) == 0x8a && EFI.u64(resources + 38) != 0 {
                        out.text("bar")
                        out.field("seg", seg); out.field("bus", bus); out.field("dev", dev); out.field("fn", fn)
                        out.field("index", bar)
                        out.field("type", UInt64(EFI.u8(resources + 3)))
                        out.hexField("base", EFI.u64(resources + 14))
                        out.hexField("size", EFI.u64(resources + 38))
                        out.hexField("translation", EFI.u64(resources + 30))
                        out.byte(10)
                    }
                    system.free(resources)
                }
                bar += 1
            }
        }
    }

    mutating func captureStorage() {
        system.forEachHandle(.blockIO) { handle in
            guard let io = system.handleProtocol(handle, .blockIO) else { return }
            let media = EFI.u64(io + 8)
            guard media != 0 else { return }
            out.text("block")
            out.field("removable", UInt64(EFI.u8(media + 4)))
            out.field("present", UInt64(EFI.u8(media + 5)))
            out.field("partition", UInt64(EFI.u8(media + 6)))
            out.field("readonly", UInt64(EFI.u8(media + 7)))
            out.field("block_size", UInt64(EFI.u32(media + 12)))
            out.field("last_block", EFI.u64(media + 24))
            out.field("boot", handle == system.bootDevice ? 1 : 0)
            writePath(handle)
            out.byte(10)
        }
    }

    /// Issues a standard GET_DESCRIPTOR request and returns the byte count.
    func usbDescriptor(_ io: UInt64, type: UInt8, value: UInt16, index: UInt16, length: Int, at offset: Int) -> Int {
        var request: UInt64 = UInt64(type) | 6 << 8 | UInt64(value) << 16 | UInt64(index) << 32 | UInt64(length) << 48
        var result: UInt32 = 0
        let status = withOut(&request) { r in withOut(&result) {
            EFI.function(io, 0, Fn6.self)(io, r, 0, 1000, scratchAddress + UInt64(offset), UInt64(length), $0)
        } }
        return status == EFI.success ? length : 0
    }

    mutating func captureUSB() {
        system.forEachHandle(.usbIO) { handle in
            guard let io = system.handleProtocol(handle, .usbIO) else { return }
            clear(64)
            guard EFI.function(io, 48, Fn1.self)(io, scratchAddress) == EFI.success,
                  EFI.function(io, 56, Fn1.self)(io, scratchAddress + 32) == EFI.success,
                  EFI.function(io, 64, Fn1.self)(io, scratchAddress + 48) == EFI.success
            else { return }
            let total = min(Int(Bytes.le16(scratchView(64), 34) ?? 0), 4096)
            let configIndex = scratch[37]
            let interfaceClass = scratch[53], interface = scratch[50]
            out.text("usb")
            out.blob("device", scratchView(18))
            out.blob("interface", scratchView(9, at: 48))
            writePath(handle)

            // Descriptor requests are read-only. Serial number strings are
            // never requested.
            let product = scratch[15]
            var config = 0
            var i: UInt8 = 0
            while i < min(scratch[17], 4) && total >= 9 {
                config = usbDescriptor(io, type: 0x80, value: 0x0200 | UInt16(i), index: 0, length: total, at: 64)
                if config > 0 && scratch[64 + 5] == configIndex { break }
                config = 0
                i += 1
            }
            if config > 0 { out.blob("config", scratchView(config, at: 64)) }
            // Some host stacks reject short transfers, so ask for the length first.
            let request = 0x0300 | UInt16(product)
            if product != 0, usbDescriptor(io, type: 0x80, value: request, index: 0x0409, length: 2, at: 8192) > 0 {
                let n = Int(scratch[8192])
                if n > 2, usbDescriptor(io, type: 0x80, value: request, index: 0x0409, length: n, at: 8192) > 0,
                   scratch[8193] == 3 {
                    scratch[8192 + n] = 0; scratch[8193 + n] = 0
                    out.text(" product="); out.wide(scratchAddress + 8194, limit: (n - 2) / 2)
                }
            }
            if interfaceClass == 3, let length = hidReportLength(scratchView(config, at: 64), interface) {
                let n = usbDescriptor(io, type: 0x81, value: 0x2200, index: UInt16(interface), length: length, at: 16384)
                if n > 0 { out.blob("hid", scratchView(n, at: 16384)) }
            }
            out.byte(10)
        }
    }

    func hidReportLength(_ config: UnsafeRawBufferPointer, _ interface: UInt8) -> Int? {
        var o = 0
        var inside = false
        while o + 2 <= config.count {
            let n = Int(config[o])
            guard n >= 2, o + n <= config.count else { return nil }
            if config[o + 1] == 4 && n >= 9 { inside = config[o + 2] == interface }
            if inside && config[o + 1] == 0x21 && n >= 9 && config[o + 6] == 0x22 {
                let length = Int(Bytes.le16(config, o + 7) ?? 0)
                return length > 0 && length <= 8192 ? length : nil
            }
            o += n
        }
        return nil
    }

    // MARK: UEFI environment

    static var readableVariables: StaticString {
        " BootOrder BootCurrent BootNext Timeout OsIndications OsIndicationsSupported SecureBoot SetupMode AuditMode DeployedMode VendorKeys PlatformLang "
    }

    /// Lists variable names and sizes. Contents are saved only for a short
    /// allowlist of boot-state variables.
    mutating func captureVariables() {
        let name = scratchAddress, guid = scratchAddress + 4096, value = scratchAddress + 8192
        clear(8192)
        let next = EFI.function(system.runtime, 24 + 7 * 8, Fn2.self)
        let get = EFI.function(system.runtime, 24 + 6 * 8, Fn4.self)
        var count = 0
        while count < 4096 {
            var size: UInt64 = 2048
            guard withOut(&size, { next($0, name, guid) }) == EFI.success else { break }
            count += 1
            var length: UInt64 = 65536, attributes: UInt32 = 0
            let status = withOut(&attributes) { a in withOut(&length) { get(name, guid, a, $0, value) } }
            out.text("var guid="); out.guid(guid)
            out.text(" name="); out.wide(name, limit: 1023)
            out.field("size", length)
            out.hexField("attr", UInt64(attributes))
            if status == EFI.success && GUID.global.matches(guid) && length <= 1024 && isReadable(name) {
                out.blob("value", EFI.view(value, Int(length)))
            }
            out.byte(10)
            if status == EFI.success && GUID.global.matches(guid) { captureBootEntry(name, value, Int(length)) }
        }
    }

    func isReadable(_ name: UInt64) -> Bool {
        let list = Bytes.view(Self.readableVariables)
        var start = 1
        while start < list.count {
            var end = start
            while list[end] != 32 { end += 1 }
            var i = 0
            while start + i < end && EFI.u16(name + UInt64(i * 2)) == UInt16(list[start + i]) { i += 1 }
            if start + i == end && EFI.u16(name + UInt64(i * 2)) == 0 { return true }
            start = end + 1
        }
        return false
    }

    mutating func captureProtocols() {
        let capacity = 2048
        var used = 0
        system.forEachHandle { handle in
            var list: UInt64 = 0, count: UInt64 = 0
            let status = withOut(&list) { l in withOut(&count) { system.service(35, Fn2.self)(handle, l, $0) } }
            guard status == EFI.success, list != 0 else { return }
            var i: UInt64 = 0
            while i < min(count, 256) {
                let g = EFI.u64(list + i * 8)
                let low = EFI.u64(g), high = EFI.u64(g + 8)
                var k = 0
                while k < used && !(EFI.u64(slot(k)) == low && EFI.u64(slot(k) + 8) == high) { k += 1 }
                if k == used && used < capacity {
                    Bytes.putLE(low, width: 8, into: scratch, at: k * 24)
                    Bytes.putLE(high, width: 8, into: scratch, at: k * 24 + 8)
                    Bytes.putLE(0, width: 8, into: scratch, at: k * 24 + 16)
                    used += 1
                }
                if k < used { Bytes.putLE(EFI.u64(slot(k) + 16) + 1, width: 8, into: scratch, at: k * 24 + 16) }
                i += 1
            }
            system.free(list)
        }
        var k = 0
        while k < used {
            out.text("protocol guid="); out.guid(slot(k))
            out.field("count", EFI.u64(slot(k) + 16))
            out.byte(10)
            k += 1
        }
    }

    func slot(_ k: Int) -> UInt64 { scratchAddress + UInt64(k * 24) }

    // MARK: Firmware files on internal volumes

    /// Walks FAT volumes on fixed disks read-only and copies firmware images.
    /// Removable volumes other than the boot volume are left alone.
    /// Firmware that boots quickly may leave internal disks unconnected.
    /// Asks firmware to attach its own drivers to storage controllers.
    func connectStorage() {
        let connect = system.service(30, Fn3.self)
        system.forEachHandle(.pciIO) { handle in
            guard let io = system.handleProtocol(handle, .pciIO) else { return }
            var config = EFIPCIConfig(io: io)
            if config.read32(PCIAddress(segment: 0, bus: 0, device: 0, function: 0), 0x08) >> 24 == 0x01 {
                _ = connect(handle, 0, 0, 1)
            }
        }
        system.forEachHandle(.blockIO) { handle in
            guard let io = system.handleProtocol(handle, .blockIO) else { return }
            let media = EFI.u64(io + 8)
            if media != 0 && EFI.u8(media + 4) == 0 && EFI.u8(media + 6) == 0 { _ = connect(handle, 0, 0, 1) }
        }
    }

    mutating func captureVolumes(copy: Bool) {
        var index: UInt64 = 0
        system.forEachHandle(.fileSystem) { handle in
            guard handle != system.bootDevice else { return }
            defer { index += 1 }
            var fixed = false
            if let io = system.handleProtocol(handle, .blockIO), EFI.u64(io + 8) != 0 {
                fixed = EFI.u8(EFI.u64(io + 8) + 4) == 0
            }
            out.text("volume"); out.field("index", index); out.field("scanned", fixed ? 1 : 0)
            writePath(handle)
            out.byte(10)
            guard fixed, let root = openVolumeRoot(system, handle) else { return }
            let before = listed
            walk(root, volume: index, depth: 0, pathLength: 0, copy: copy)
            EFIVolume.close(root)
            out.text("volume-end"); out.field("index", index); out.field("entries", UInt64(listed - before))
            out.byte(10)
        }
    }

    // Scratch layout while walking: 4 KiB entry buffer per depth, then the
    // path being built, then a copy buffer.
    static var pathBase: Int { 32768 }
    static var pathLimit: Int { 1024 }
    static var copyBase: Int { 65536 }

    mutating func walk(_ directory: UInt64, volume: UInt64, depth: Int, pathLength: Int, copy: Bool) {
        let entry = scratchAddress + UInt64(depth * 4096)
        while listed < 4000 {
            var size: UInt64 = 4096
            guard withOut(&size, { EFI.function(directory, 32, Fn2.self)(directory, $0, entry) }) == EFI.success,
                  size > 80
            else { return }
            let name = entry + 80
            let fileSize = EFI.u64(entry + 8)
            let isDirectory = EFI.u64(entry + 72) & 0x10 != 0
            if EFI.u16(name) == 46 {
                let second = EFI.u16(name + 2)
                if second == 0 || (second == 46 && EFI.u16(name + 4) == 0) { continue }
            }
            var length = pathLength
            appendPath(&length, 47)
            var chars = 0
            while chars < 255 && EFI.u16(name + UInt64(chars * 2)) != 0 {
                let c = EFI.u16(name + UInt64(chars * 2))
                appendPath(&length, c > 0x20 && c < 0x7f && c != 0x3d ? UInt8(c) : 0x5f)
                chars += 1
            }
            listed += 1

            var child: UInt64 = 0
            let firmware = !isDirectory && isFirmware(length)
            if (isDirectory && depth < 7) || (firmware && copy) {
                // Mode 1 is read-only.
                if withOut(&child, { EFI.function(directory, 8, Fn4.self)(directory, $0, name, 1, 0) }) != EFI.success {
                    child = 0
                }
            }
            if isDirectory {
                if child != 0 {
                    walk(child, volume: volume, depth: depth + 1, pathLength: length, copy: copy)
                    EFIVolume.close(child)
                }
                continue
            }
            // Names outside \EFI are recorded only for firmware images.
            let path = scratchView(length, at: Self.pathBase)
            guard firmware || Bytes.hasPrefix(path, "/efi/") else { continue }
            out.text("file"); out.field("volume", volume); out.field("size", fileSize)
            out.text(" path=")
            out.raw(path)
            if firmware {
                out.text(" firmware=1")
                if child != 0 {
                    copyFile(child, size: fileSize)
                    EFIVolume.close(child)
                }
            }
            out.byte(10)
        }
    }

    func appendPath(_ length: inout Int, _ c: UInt8) {
        guard length < Self.pathLimit else { return }
        scratch[Self.pathBase + length] = c >= 65 && c <= 90 ? c + 32 : c
        length += 1
    }

    func isFirmware(_ length: Int) -> Bool {
        let path = scratchView(length, at: Self.pathBase)
        var dot = length - 1
        while dot > 0 && path[dot] != 46 && path[dot] != 47 { dot -= 1 }
        guard path[dot] == 46 else { return false }
        let ext = UnsafeRawBufferPointer(rebasing: path[(dot + 1)..<length])
        if ext.count == 3 && ext[0] == 98 && ext[1] >= 48 && ext[1] <= 57 && ext[2] >= 48 && ext[2] <= 57 {
            return true // Split Qualcomm image segment.
        }
        if Bytes.equal(ext, "bin") || Bytes.equal(ext, "cap") || Bytes.equal(ext, "elf") {
            // Generic extensions count only in boot and firmware folders.
            guard Bytes.hasPrefix(path, "/efi/") || Bytes.hasPrefix(path, "/firmware/")
                    || Bytes.hasPrefix(path, "/image/") || Bytes.hasPrefix(path, "/lib/firmware/")
            else { return false }
        }
        return Bytes.equal(ext, "mbn") || Bytes.equal(ext, "mdt") || Bytes.equal(ext, "elf")
            || Bytes.equal(ext, "dtb") || Bytes.equal(ext, "dtbo") || Bytes.equal(ext, "fw")
            || Bytes.equal(ext, "jsn") || Bytes.equal(ext, "aml") || Bytes.equal(ext, "bin")
            || Bytes.equal(ext, "fv") || Bytes.equal(ext, "cap")
    }

    mutating func copyFile(_ source: UInt64, size: UInt64) {
        guard size > 0, size <= 128 << 20, copiedFiles < 512, copiedBytes + size <= 768 << 20 else {
            out.text(" skipped=limit")
            return
        }
        var name: (UInt64, UInt64) = (0, 0)
        let ok = withUnsafeMutableBytes(of: &name) { raw -> Bool in
            var w = TextWriter(storage: raw)
            w.text("FW"); w.decimal(UInt64(copiedFiles)); w.text(".BIN")
            guard let target = sink.create(w.written) else { return false }
            var remaining = size
            let chunk = UInt64(scratch.count - Self.copyBase)
            var good = true
            while remaining > 0 && good {
                var n = min(remaining, chunk)
                let buffer = scratchAddress + UInt64(Self.copyBase)
                good = withOut(&n, { EFI.function(source, 32, Fn2.self)(source, $0, buffer) }) == EFI.success && n > 0
                if good {
                    var m = n
                    good = withOut(&m, { EFI.function(target, 40, Fn2.self)(target, $0, buffer) }) == EFI.success && m == n
                    remaining -= min(n, remaining)
                }
            }
            if good {
                EFIVolume.close(target)
                out.text(" saved="); out.raw(w.written)
            } else {
                _ = EFI.function(target, 24, Fn0.self)(target)
            }
            return good
        }
        if ok {
            copiedFiles += 1
            copiedBytes += size
        } else {
            out.text(" skipped=error")
        }
    }
}

/// Copies the SMBIOS structures useful for bring-up with serial numbers,
/// asset tags, and UUIDs removed. OEM-specific structures are dropped.
enum SMBIOSRedactor {
    static func copy(_ table: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer) -> Int {
        var offset = 0, used = 0
        while Bytes.fits(table.count, at: offset, length: 4) {
            let type = table[offset], length = Int(table[offset + 1])
            guard length >= 4, Bytes.fits(table.count, at: offset, length: length) else { break }
            var end = offset + length
            while end + 1 < table.count && !(table[end] == 0 && table[end + 1] == 0) { end += 1 }
            guard end + 1 < table.count else { break }
            let total = end + 2 - offset
            if keeps(type), let whole = Bytes.slice(table, at: offset, length: total),
               Bytes.copy(whole, into: out, at: used) {
                let s = UnsafeMutableRawBufferPointer(rebasing: out[used..<(used + total)])
                switch type {
                case 1: blank(s, 7); zero(s, 8, 16)
                case 2, 3: blank(s, 7); blank(s, 8)
                case 4: blank(s, 0x20); blank(s, 0x21)
                case 17: blank(s, 0x18); blank(s, 0x19)
                case 22: blank(s, 7); zero(s, 0x10, 2)
                case 39: blank(s, 7); blank(s, 8)
                default: break
                }
                used += total
            }
            if type == 127 { break }
            offset += total
        }
        return used
    }

    static func keeps(_ type: UInt8) -> Bool {
        switch type {
        case 0...4, 7...9, 16, 17, 19, 22, 26...28, 39, 41, 43...45, 127: return true
        default: return false
        }
    }

    static func zero(_ s: UnsafeMutableRawBufferPointer, _ offset: Int, _ count: Int) {
        guard offset + count <= Int(s[1]) else { return }
        var i = 0
        while i < count { s[offset + i] = 0; i += 1 }
    }

    static func blank(_ s: UnsafeMutableRawBufferPointer, _ field: Int) {
        let length = Int(s[1])
        guard field < length else { return }
        var wanted = Int(s[field])
        guard wanted > 0 else { return }
        var i = length
        while i < s.count && s[i] != 0 {
            wanted -= 1
            while i < s.count && s[i] != 0 {
                if wanted == 0 { s[i] = 0x78 }
                i += 1
            }
            if wanted == 0 { return }
            i += 1
        }
    }
}

/// Files inside this boot's capture directory on the boot volume.
struct CaptureSink {
    let volume: EFIVolume
    let run: Int

    /// Creates the first unused `\SWIFTOS\RUNnnn` directory.
    init?(volume: EFIVolume) {
        self.volume = volume
        var n = 1
        while n < 1000 {
            let candidate = n
            let free = Self.withPath(candidate, UnsafeRawBufferPointer(start: nil, count: 0)) { path -> Bool? in
                if volume.exists(path) { return false }
                return volume.makeDirectory(path) ? true : nil
            }
            guard let free else { return nil }
            if free { run = n; return }
            n += 1
        }
        return nil
    }

    static func writeRun(_ run: Int, to w: inout TextWriter) {
        w.text("RUN")
        w.byte(48 + UInt8(run / 100 % 10)); w.byte(48 + UInt8(run / 10 % 10)); w.byte(48 + UInt8(run % 10))
    }

    static func withPath<R>(_ run: Int, _ name: UnsafeRawBufferPointer, _ body: (UnsafeRawBufferPointer) -> R) -> R {
        var storage = Probe.LineBuffer()
        return withUnsafeMutableBytes(of: &storage) { raw in
            var w = TextWriter(storage: raw)
            w.text("\\SWIFTOS\\")
            writeRun(run, to: &w)
            if name.count > 0 { w.byte(92); w.raw(name) }
            return body(w.written)
        }
    }

    func save(_ name: StaticString, _ data: UnsafeRawBufferPointer) -> Bool { save(Bytes.view(name), data) }

    func save(_ name: UnsafeRawBufferPointer, _ data: UnsafeRawBufferPointer) -> Bool {
        Self.withPath(run, name) { volume.write($0, data) }
    }

    func create(_ name: UnsafeRawBufferPointer) -> UInt64? {
        Self.withPath(run, name) { volume.open($0, mode: EFIVolume.create) }
    }
}
