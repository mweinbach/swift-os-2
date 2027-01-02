import Foundation
import SwiftOSDriverCore
import SwiftOSFirmware

// Offline inventory of ACPI tables saved by the UEFI probe, or of a DTB.

struct HostMemory: FirmwareMemory {
    var regions: [UInt64: UnsafeRawBufferPointer] = [:]
    func bytes(at address: UInt64, count: Int) -> UnsafeRawBufferPointer? {
        for (base, region) in regions where address >= base && address - base < UInt64(region.count) {
            return Bytes.slice(region, at: Int(address - base), length: count)
        }
        return nil
    }
}

func load(_ path: String) -> [UInt8] {
    guard let data = FileManager.default.contents(atPath: path) else {
        FileHandle.standardError.write(Data("cannot read \(path)\n".utf8))
        exit(1)
    }
    return [UInt8](data)
}

func keep(_ bytes: [UInt8]) -> UnsafeRawBufferPointer {
    let p = UnsafeMutableRawBufferPointer.allocate(byteCount: max(bytes.count, 1), alignment: 8)
    p.copyBytes(from: bytes)
    return UnsafeRawBufferPointer(start: p.baseAddress, count: bytes.count)
}

func seal(_ bytes: inout [UInt8], at offset: Int, range: Range<Int>) {
    bytes[offset] = 0
    bytes[offset] = 0 &- bytes[range].reduce(UInt8(0), &+)
}

func put(_ value: UInt64, _ width: Int, _ bytes: inout [UInt8], _ offset: Int) {
    for i in 0..<width { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> UInt64(i * 8)) }
}

var out = TextWriter(storage: .allocate(byteCount: 4 << 20, alignment: 8))
var args = Array(CommandLine.arguments.dropFirst())
let mode = args.first.map { $0.hasPrefix("--") } == true ? args.removeFirst() : ""
guard !args.isEmpty, ["", "--machine", "--order", "--resources"].contains(mode) else {
    FileHandle.standardError.write(Data("usage: swiftos-inventory [--machine|--order|--resources] FILE.dtb | DIR_WITH_AML_TABLES\n".utf8))
    exit(2)
}

var tables: [[UInt8]] = []
for arg in args {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: arg, isDirectory: &isDir) else { _ = load(arg); continue }
    if isDir.boolValue {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: arg)) ?? []
        for name in names.sorted() where name.uppercased().hasSuffix(".AML") || name.uppercased().hasSuffix(".DAT") {
            tables.append(load(arg + "/" + name))
        }
    } else {
        let blob = keep(load(arg))
        guard let tree = DeviceTreeInventory(blob) else {
            FileHandle.standardError.write(Data("\(arg) is not a valid device tree\n".utf8))
            exit(1)
        }
        if !mode.isEmpty {
            var arena = StorageArena(.allocate(byteCount: DeviceTreeMachine.suggestedBytes, alignment: 16))
            guard let (machine, _) = DeviceTreeMachine.discover(tree, arena: &arena) else { exit(1) }
            machine.write(to: &out)
            machine.graph.writeSummary(to: &out)
            if mode != "--machine" { machine.graph.writeOrder(to: &out, resources: mode == "--resources") }
            continue
        }
        InventoryReport.write(board: tree.board, family: tree.socFamily, to: &out)
        if !InventoryReport.write(tree: tree, to: &out) { exit(1) }
    }
}

if !tables.isEmpty {
    // Rebuild a synthetic XSDT around the loose tables.
    var memory = HostMemory()
    var dsdt: UInt64 = 0
    var placed: [(UInt64, [UInt8])] = []
    var next: UInt64 = 0x10_0000
    for t in tables where t.count >= 36 {
        let sig = String(decoding: t[0..<4], as: UTF8.self)
        if sig == "XSDT" || sig == "RSDT" || sig == "FACS" { continue }
        if sig == "DSDT" {
            dsdt = next
            memory.regions[next] = keep(t)
        } else {
            placed.append((next, t))
        }
        next += UInt64(t.count + 0x1000) & ~0xfff
    }
    var xsdt = [UInt8](repeating: 0, count: 36 + placed.count * 8)
    xsdt.replaceSubrange(0..<4, with: Array("XSDT".utf8))
    put(UInt64(xsdt.count), 4, &xsdt, 4)
    xsdt[8] = 1
    for (i, entry) in placed.enumerated() {
        var t = entry.1
        if i == 0 { xsdt.replaceSubrange(10..<24, with: t[10..<24]) }
        if Array(t[0..<4]) == Array("FACP".utf8), t.count >= 148, dsdt != 0, t.reduce(UInt8(0), &+) == 0 {
            put(dsdt, 8, &t, 140)
            seal(&t, at: 9, range: 0..<t.count)
        }
        memory.regions[entry.0] = keep(t)
        put(entry.0, 8, &xsdt, 36 + i * 8)
    }
    seal(&xsdt, at: 9, range: 0..<xsdt.count)
    memory.regions[0x1000] = keep(xsdt)
    var rsdp = [UInt8](repeating: 0, count: 36)
    rsdp.replaceSubrange(0..<8, with: Array("RSD PTR ".utf8))
    rsdp[15] = 2
    put(36, 4, &rsdp, 20)
    put(0x1000, 8, &rsdp, 24)
    seal(&rsdp, at: 8, range: 0..<20)
    seal(&rsdp, at: 32, range: 0..<36)
    guard let pointer = ACPIRootPointer(keep(rsdp)), let root = ACPIRoot(rsdp: pointer, memory: memory) else { exit(1) }
    let summary = ACPIPlatformSummary(root: root)
    InventoryReport.write(root: root, summary: summary, to: &out)
    let seen = UnsafeMutableBufferPointer<HardwareName>.allocate(capacity: 4096)
    var count = 0
    for t in tables where t.count >= 36 {
        let sig = String(decoding: t[0..<4], as: UTF8.self)
        if sig == "DSDT" || sig == "SSDT", let table = ACPITable(keep(t), verifyChecksum: false) {
            InventoryReport.writeAMLIdentifiers(table, seen: seen, seenCount: &count, to: &out)
        }
    }
}
FileHandle.standardOutput.write(Data(out.written))
