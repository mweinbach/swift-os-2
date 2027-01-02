import SwiftOSDriverCore
import SwiftOSFirmware

typealias CoreBacking = VolumeEitherDisk<CoreUSBDisk, CoreNVMe>
typealias CoreVolumeDisk = VolumeDisk<CoreBacking>
typealias CoreVolume = VolumeFAT<CoreVolumeDisk>
typealias CoreFiles = VolumeNamespace<CoreVolumeDisk>
typealias CoreFileConsole = VolumeConsole<CoreVolumeDisk>
typealias CoreFileFirmware = VolumeFirmware<CoreVolumeDisk>

/// The files `start=fs` makes reachable:
///
///     /boot   the archive passed as the initial RAM disk, read-only
///     /tmp    a scratch volume in memory
///     /usb    the first FAT volume on a USB drive, read-only
///     /data   the volume inside SWIFTOS/DATA.IMG on that drive, writable,
///             or the data partition of an installed system
///     /system the EFI system partition of an installed system, read-only
struct BringUpFiles {
    var ns: CoreFiles
    var console: CoreFileConsole
    var arena: StorageArena
    var disk: UnsafeMutablePointer<CoreUSBDisk>?
    var spare: UnsafeMutablePointer<CoreUSBDisk>?
    var parts: UnsafeMutableBufferPointer<StoragePartition>
    var bus: UnsafeMutablePointer<BringUpUSBBus>?
    var usbMemory: UnsafeMutableRawBufferPointer
    var dataMemory: UnsafeMutableRawBufferPointer
    var mapMemory: UnsafeMutableRawBufferPointer
    var scratch: UnsafeMutableRawBufferPointer
    var output: UnsafeMutableRawBufferPointer
    var lines: ConsoleLines
    var backing: UnsafeMutablePointer<CoreBacking>?
    var internalDisk = false
    var data = false
    var dataWritable = false
    /// Seconds since 1970 at counter zero, or 0 when unknown.
    var epoch: UInt64 = 0
}

extension BringUpDrivers {
    var wantsFiles: Bool { core.host.plan.starts("fs") || core.host.plan.installed }

    func bulk(_ n: Int) -> UnsafeMutableRawBufferPointer {
        guard n > 0, let r = core.s.pointee.memory.allocate(UInt64(n)) else { return Bytes.emptyMutable }
        return BringUp.area(r)
    }

    func fileOptions(writable: Bool) -> VolumeFATOptions {
        var o = VolumeFATOptions(writable: writable)
        o.clock = { BringUpDrivers.current?.wallClock() ?? 0 }
        return o
    }

    func wallClock() -> UInt64 {
        guard let f = d.pointee.shared.files, f.pointee.epoch != 0 else { return 0 }
        return f.pointee.epoch + now() / 1_000_000
    }

    func startFiles() -> Bool {
        var a = StorageArena(bulk(4 << 20))
        let archive = d.pointee.firmware.archive
        let index = archive.map { VolumeArchive.memoryBytes(for: $0) + 64 } ?? 0
        let cache = 256 << 10
        guard let ns = CoreFiles(memory: a.bytes(CoreFiles.memoryBytes() + index)),
              let console = CoreFileConsole(ns, memory: a.bytes(CoreFileConsole.memoryBytes)) else {
            return failed("FS", "memory", .exhausted)
        }
        let lines = ConsoleLines(lines: a.bytes(2048), data: a.bytes(1 << 20))
        var s = BringUpFiles(ns: ns, console: console, arena: a,
                             parts: a.table(StoragePartition.self, 16), usbMemory: a.bytes(cache), dataMemory: a.bytes(cache),
                             mapMemory: a.bytes(128 << 10), scratch: a.bytes(64 << 10), output: a.bytes(256 << 10),
                             lines: lines)
        let tmpMemory = a.bytes(cache)
        guard !a.exhausted else { return failed("FS", "memory", .exhausted) }
        let given = core.host.plan.epoch, up = now() / 1_000_000
        if given > up { s.epoch = given - up }
        s.arena = a
        guard let f = a.place(s) else { return failed("FS", "memory", .exhausted) }
        f.pointee.arena = a
        d.pointee.shared.files = f

        var ok = true
        if let archive {
            let e = ns.mount("boot", archive: archive)
            report("FS") { w in w.text(" /boot archive"); w.kv("files", archive.count); w.kv("status", e.label) }
            if e != .ok { ok = false }
        }

        var ram = bulk(32 << 20)
        if ram.count == 0 { ram = bulk(8 << 20) }
        var o = fileOptions(writable: true)
        o.barriers = false
        if let disk = VolumeRAMDisk(ram) {
            var e = VolumeFormat.format(disk, scratch: s.scratch, label: "SCRATCH")
            if e == .ok { e = ns.mount("tmp", device: CoreVolumeDisk(disk), memory: tmpMemory, options: o) }
            if e == .ok { describeMount(f, "/tmp"); if !testFiles(ns, "/tmp") { ok = false } }
            else { report("FS") { w in w.text(" /tmp"); w.kv("status", e.label) }; ok = false }
        } else { report("FS") { $0.text(" /tmp status=no-memory") }; ok = false }

        if core.host.plan.installed && !mountInstallation(f) { ok = false }
        if let (bus, disk) = d.pointee.shared.usbDisk {
            d.pointee.shared.usbDisk = nil
            mountDrive(f, bus, disk)
        }
        if f.pointee.dataWritable {
            if testFiles(ns, "/data") { countBoot(f) } else { ok = false; f.pointee.dataWritable = false }
        }
        startFileFirmware(f)
        if let script = archive?.image("swiftos/fs") { runScript(f, script) }
        _ = keep("fs", f, stop: { BringUpDrivers.current?.stopFiles($0.assumingMemoryBound(to: BringUpFiles.self)) ?? true })
        return ok
    }

    func describeMount(_ f: UnsafeMutablePointer<BringUpFiles>, _ path: StaticString) {
        guard case .fat(let v)? = f.pointee.ns.backend(Bytes.view(path)) else { return }
        report("FS") { w in w.byte(32); w.text(path); w.byte(32); v.describe(&w) }
    }

    func testFiles(_ ns: CoreFiles, _ path: StaticString) -> Bool {
        let began = now()
        let r = VolumeSelfTest.run(ns, in: path)
        let took = (now() - began) / 1000
        report("FSTEST") { w in w.byte(32); w.text(path); w.byte(32); r.describe(&w); w.kv("ms", took) }
        return r.passed
    }

    // MARK: USB drive

    /// Takes over a started USB disk. False leaves it with the caller.
    func adoptDisk(_ b: UnsafeMutablePointer<BringUpUSBBus>, _ disk: CoreUSBDisk) -> Bool {
        guard wantsFiles else { return false }
        if let f = d.pointee.shared.files {
            guard f.pointee.disk == nil else { return false }
            let held: UnsafeMutablePointer<CoreUSBDisk>
            if let old = f.pointee.spare { old.pointee = disk; held = old; f.pointee.spare = nil }
            else if let p = f.pointee.arena.place(disk) { held = p } else { return false }
            allow(seconds: 60)
            mountDrive(f, b, held)
            if f.pointee.disk != nil { startFileFirmware(f) }
            return true
        }
        guard d.pointee.shared.usbDisk == nil, let p = place(disk) else { return false }
        d.pointee.shared.usbDisk = (b, p)
        return true
    }

    func mountDrive(_ f: UnsafeMutablePointer<BringUpFiles>, _ b: UnsafeMutablePointer<BringUpUSBBus>,
                    _ disk: UnsafeMutablePointer<CoreUSBDisk>) {
        let ns = f.pointee.ns
        var parts = FixedList(f.pointee.parts)
        _ = PartitionTable.read(&disk.pointee, scratch: f.pointee.scratch, into: &parts)
        if let b = f.pointee.backing { b.pointee = .first(disk) } else { f.pointee.backing = f.pointee.arena.place(CoreBacking.first(disk)) }
        guard let backing = f.pointee.backing else { disk.pointee.close(); f.pointee.spare = disk; return }
        var found: CoreVolume?, i = 0
        while found == nil, let p = parts.at(i) {
            i += 1
            if let w = CoreVolumeDisk(shared: backing, start: p.start, blocks: p.blocks) {
                found = CoreVolume.mount(w, memory: f.pointee.usbMemory).value
            }
        }
        if found == nil && parts.count == 0, let w = CoreVolumeDisk(shared: backing) {
            found = CoreVolume.mount(w, memory: f.pointee.usbMemory).value
        }
        guard let v = found, ns.mount("usb", v) == .ok else {
            report("FS") { $0.text(" /usb status=unrecognized") }
            disk.pointee.close()
            f.pointee.spare = disk
            return
        }
        f.pointee.disk = disk; f.pointee.bus = b
        describeMount(f, "/usb")
        // An installed system keeps its own /data whatever is plugged in.
        if core.host.plan.installed { return }
        mountData(f, v, writable: !disk.pointee.geometry.readOnly && !wants("fsro"))
    }

    func mountData(_ f: UnsafeMutablePointer<BringUpFiles>, _ outer: CoreVolume, writable: Bool) {
        let ns = f.pointee.ns, path: StaticString = "SWIFTOS/DATA.IMG"
        var o = VolumeFileDiskOptions(writable: writable)
        // Writes need proof that no other file owns these clusters. Many
        // drives keep a stale dirty mark, so that alone does not refuse them.
        o.scan = writable ? .complete : .none
        var rep = VolumeFileDiskReport()
        let began = now()
        var c = CoreVolumeDisk.container(in: outer, path: path, memory: f.pointee.mapMemory, options: o, report: &rep)
        if rep.error == .notFound { report("FS") { $0.text(" /data absent") }; return }
        let took = (now() - began) / 1000, r = rep
        report("FS") { w in w.byte(32); r.describe(&w); w.kv("ms", took) }
        var rw = writable
        if c == nil && rep.error == .incomplete {
            rw = false
            o = VolumeFileDiskOptions(); o.scan = .none
            c = CoreVolumeDisk.container(in: outer, path: path, memory: f.pointee.mapMemory, options: o, report: &rep)
        }
        guard let c else { return }
        var e = ns.mount("data", device: c, memory: f.pointee.dataMemory, options: fileOptions(writable: rw))
        if rw && (e == .dirty || e == .inconsistent || e == .unsupported) {
            let why = e
            report("FS") { w in w.text(" /data"); w.kv("refused", why.label) }
            rw = false
            e = ns.mount("data", device: c, memory: f.pointee.dataMemory)
        }
        guard e == .ok else { let why = e; report("FS") { w in w.text(" /data"); w.kv("status", why.label) }; return }
        f.pointee.data = true; f.pointee.dataWritable = rw
        describeMount(f, "/data")
    }

    /// Lets go of the drive. `lost` means it is already gone.
    func dropDrive(_ f: UnsafeMutablePointer<BringUpFiles>, lost: Bool) {
        guard let disk = f.pointee.disk else { return }
        let ns = f.pointee.ns
        if lost { disk.pointee.close() }
        var e = VolumeError.ok
        let own = core.host.plan.installed
        if f.pointee.data && !own { e = ns.unmount("data", force: true) }
        _ = ns.unmount("usb", force: true)
        disk.pointee.close()
        f.pointee.disk = nil; f.pointee.bus = nil; f.pointee.spare = disk
        if own {
            d.pointee.firmware.drive = nil
            if lost { report("FS") { $0.text(" /usb gone") } }
            return
        }
        f.pointee.data = false; f.pointee.dataWritable = false
        d.pointee.firmware.saved = nil; d.pointee.firmware.drive = nil
        if lost { report("FS") { $0.text(" /usb gone") } }
        else if e != .ok { let why = e; report("FS") { w in w.text(" /data"); w.kv("unmount", why.label) } }
    }

    func releaseDisk(_ b: UnsafeMutablePointer<BringUpUSBBus>, slot: UInt8? = nil) {
        guard let f = d.pointee.shared.files, f.pointee.bus == b, let disk = f.pointee.disk else { return }
        if let slot { if disk.pointee.slot == slot { dropDrive(f, lost: true) } } else { dropDrive(f, lost: false) }
    }

    // MARK: Uses

    func countBoot(_ f: UnsafeMutablePointer<BringUpFiles>) {
        let ns = f.pointee.ns, buf = Bytes.part(f.pointee.scratch, 0, 32)
        var n: UInt64 = 0
        switch ns.readFile("/data/boots", into: buf) {
        case .success(let k):
            var i = 0
            while i < k && i < 15 && buf[i] >= 48 && buf[i] <= 57 { n = n * 10 + UInt64(buf[i] - 48); i += 1 }
        case .failure(.notFound): break
        case .failure(let e): report("FS") { w in w.text(" /data/boots"); w.kv("status", e.label) }; return
        }
        n += 1
        var w = TextWriter(storage: buf)
        w.decimal(n); w.byte(10)
        var e = ns.writeFile("/data/boots", w.written)
        if e == .ok { e = ns.sync() }
        let count = n, status = e
        report("FS") { w in w.kv("boot", count); if status != .ok { w.kv("status", status.label) } }
    }

    /// A small file's contents, kept for the rest of the run.
    func savedFile(_ path: StaticString, limit: Int) -> UnsafeRawBufferPointer? {
        guard let f = d.pointee.shared.files, let s = f.pointee.ns.stat(path).value, !s.isDirectory,
              s.size > 0, s.size <= UInt64(limit) else { return nil }
        let buf = f.pointee.arena.bytes(Int(s.size))
        guard let n = f.pointee.ns.readFile(path, into: buf).value else { return nil }
        return Bytes.frozen(buf, n)
    }

    func startFileFirmware(_ f: UnsafeMutablePointer<BringUpFiles>) {
        let ns = f.pointee.ns
        func store(_ dir: StaticString) -> CoreFileFirmware? {
            guard ns.stat(dir).value?.isDirectory == true else { return nil }
            let s = CoreFileFirmware(ns, directory: dir, cache: bulk(96 << 20))
            report("FS") { w in w.kv("firmware", dir); if s == nil { w.text(" status=no-memory") } }
            return s
        }
        if d.pointee.firmware.saved == nil { d.pointee.firmware.saved = store("/data/firmware") }
        d.pointee.firmware.drive = store("/usb/SWIFTOS/FIRMWARE")
    }

    /// Runs the commands in a script and logs what they answer.
    func runScript(_ f: UnsafeMutablePointer<BringUpFiles>, _ script: UnsafeRawBufferPointer) {
        var o = 0, ran = 0, bad = 0
        f.pointee.lines.abandon()
        while o < script.count {
            let (used, e) = f.pointee.lines.feed(Bytes.rest(script, from: o))
            o += used
            if e == .rejected { bad += 1 }
            guard e == .line else { continue }
            let l = f.pointee.lines
            if l.text[0] == 35 { continue }
            f.pointee.console.statusLines = false
            let out = f.pointee.output
            let r = f.pointee.console.run(l.text, payload: l.payload, into: out)
            ran += 1
            if r.status != .ok { bad += 1 }
            report("FSCMD") { w in w.byte(32); w.sanitized(l.text) }
            let text = Bytes.frozen(out, min(r.count, 4096))
            var i = 0
            while i < text.count {
                var j = i
                while j < text.count && text[j] != 10 { j += 1 }
                let row = Bytes.part(text, i, min(j - i, 400))
                report("FSOUT") { w in w.byte(32); w.sanitized(row) }
                i = j + 1
            }
        }
        if f.pointee.lines.missing > 0 { bad += 1; f.pointee.lines.abandon() }
        let a = ran, b = bad
        report("FSSCRIPT") { w in w.kv("ran", a); w.kv("failed", b) }
    }

    func saveLog(_ f: UnsafeMutablePointer<BringUpFiles>) {
        let ns = f.pointee.ns
        var e = ns.writeFile("/data/boot.log", core.host.log.written)
        if e == .ok { e = ns.sync() }
        if e != .ok { let why = e; report("FS") { w in w.text(" /data/boot.log"); w.kv("status", why.label) } }
    }

    func stopFiles(_ f: UnsafeMutablePointer<BringUpFiles>) -> Bool {
        let ns = f.pointee.ns
        if let s = d.pointee.firmware.saved, s.loaded > 0 { report("FS") { w in w.kv("firmware-loaded", s.loaded); w.kv("bytes", s.usedBytes) } }
        if let s = d.pointee.firmware.drive, s.loaded > 0 { report("FS") { w in w.kv("firmware-loaded", s.loaded); w.kv("bytes", s.usedBytes) } }
        if f.pointee.dataWritable {
            saveLog(f)
        }
        dropDrive(f, lost: false)
        if f.pointee.internalDisk {
            let e = ns.unmount("data", force: true)
            if e != .ok { report("FS") { w in w.text(" /data"); w.kv("unmount", e.label) } }
            _ = ns.unmount("system", force: true)
            f.pointee.data = false; f.pointee.dataWritable = false; f.pointee.internalDisk = false
            d.pointee.firmware.saved = nil
        }
        _ = ns.unmount("tmp", force: true)
        _ = ns.unmount("boot", force: true)
        return true
    }

    // MARK: Console

    /// `fs COMMAND` answers in plain text. `fsx COMMAND` puts a status line
    /// first, for programs. Bare file commands work too.
    func fileCommand(_ l: ConsoleLines, into out: UnsafeMutableRawBufferPointer) -> Int? {
        let word = l.word
        var text = l.text, framed = false
        if Bytes.equal(word, "fs") || Bytes.equal(word, "fsx") {
            framed = word.count == 3
            text = l.rest.count > 0 ? l.rest : Bytes.view("help")
        } else {
            let known = Bytes.view("ls stat cat read sum df write put append mkdir rm mv truncate sync cd pwd store ")
            var hit = false, i = 0, s = 0
            while i < known.count {
                if known[i] == 32 { if Bytes.equal(word, Bytes.part(known, s, i - s)) { hit = true }; s = i + 1 }
                i += 1
            }
            guard hit else { return nil }
        }
        guard let f = d.pointee.shared.files else {
            var w = TextWriter(storage: out)
            w.line(framed ? "error not-mounted" : "error: start the kernel with start=fs")
            return w.count
        }
        f.pointee.console.statusLines = framed
        return f.pointee.console.run(text, payload: l.payload, into: out).count
    }
}
