import SwiftOSFirmware
import SwiftOSBootCore
import SwiftOSDriverCore

/// A disk read through firmware. The loader never writes raw blocks.
struct EFIDisk: StorageDriver {
    let io: UInt64
    let media: UInt64
    let bounce: UnsafeMutableRawBufferPointer
    let geometry: StorageGeometry

    init?(_ system: EFISystem, _ handle: EFIHandle) {
        guard let io = system.handleProtocol(handle, .blockIO) else { return nil }
        let m = EFI.u64(io + 8)
        guard m != 0, EFI.u8(m + 5) != 0, EFI.u8(m + 6) == 0, EFI.u32(m + 16) <= 4096 else { return nil }
        let bs = Int(EFI.u32(m + 12)), last = EFI.u64(m + 24)
        guard bs <= 4096, last < 1 << 48,
              let g = StorageGeometry(blockBytes: bs, blocks: last + 1, maxBlocks: 8, readOnly: true),
              let page = system.pages(UInt64(bs * 8))
        else { return nil }
        self.io = io; media = UInt64(EFI.u32(m)); geometry = g
        bounce = system.buffer(page, bs * 8)
    }

    func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        let s = geometry.check(lba, bytes: out.count)
        guard s == .success else { return s }
        guard out.count <= bounce.count else { return .invalidArgument }
        let r = EFI.function(io, 24, Fn4.self)(io, media, lba, UInt64(out.count), EFI.address(bounce.baseAddress))
        guard r == EFI.success else { return .fault }
        Bytes.copy(Bytes.frozen(bounce, out.count), into: out)
        return .success
    }
    func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus { .denied }
    func flush() -> DriverStatus { .success }
}

extension EFISystem {
    /// Firmware that boots quickly may leave internal disks unconnected.
    /// Asks firmware to attach its own drivers to storage controllers.
    func connectStorage() {
        let connect = service(30, Fn3.self)
        forEachHandle(.pciIO) { handle in
            guard let io = handleProtocol(handle, .pciIO) else { return }
            var config = EFIPCIConfig(io: io)
            if config.read32(PCIAddress(segment: 0, bus: 0, device: 0, function: 0), 0x08) >> 24 == 0x01 {
                _ = connect(handle, 0, 0, 1)
            }
        }
        forEachHandle(.blockIO) { handle in
            guard let io = handleProtocol(handle, .blockIO) else { return }
            let media = EFI.u64(io + 8)
            if media != 0 && EFI.u8(media + 4) == 0 && EFI.u8(media + 6) == 0 { _ = connect(handle, 0, 0, 1) }
        }
    }

    /// A handle's device path without its end node.
    func devicePath(_ handle: EFIHandle) -> BootBytes {
        guard handle != 0, let base = handleProtocol(handle, .devicePath) else { return BootText.empty }
        var n = 0
        while n < 2048 {
            let node = base + UInt64(n), size = Int(EFI.u16(node + 2))
            if size < 4 { return BootText.empty }
            if EFI.u8(node) == 0x7f { return EFI.u8(node + 1) == 0xff ? EFI.view(base, n) : BootText.empty }
            n += size
        }
        return BootText.empty
    }
}

/// What the loader knows about the installation it lives in.
struct InstalledSystem {
    var found = false
    var problem = InstallProblem.none
    var record: InstallRecord?
    var guardian = BootGuard()
    var boot: UInt64 = 0
}

extension BootLoader {
    static var guardPath: StaticString { "\\SWIFTOS\\BOOT\\GUARD.CFG" }
    static var nextPath: StaticString { "\\SWIFTOS\\BOOT\\NEXT.CFG" }

    var fallback: BootTarget { menu.installed ? .link : .capture }

    func readInstallation() -> InstalledSystem {
        var s = InstalledSystem()
        if let n = volume.read(Self.guardPath, into: scratch) {
            s.guardian = BootGuard(Bytes.frozen(scratch, n))
        } else if volume.exists(Self.guardPath) {
            s.guardian = BootGuard(BootText.empty)
        }
        s.problem = .table
        let path = system.devicePath(system.bootDevice)
        guard let at = BootPath.hardDrive(path), at > 0 else { return s }
        let parent = Bytes.part(path, 0, at)
        var disk: EFIDisk?
        system.forEachHandle(.blockIO) { h in
            if disk == nil && Bytes.equal(system.devicePath(h), parent) { disk = EFIDisk(system, h) }
        }
        guard var d = disk else { return s }
        let bs = d.geometry.blockBytes
        guard let layout = InstallLayout.find(&d, root: menu.root, control: menu.control,
                                              scratch: Bytes.part(scratch, 0, bs * 3), problem: &s.problem),
              var control = StorageWindow(d, start: layout.control.start, blocks: layout.control.blocks)
        else { return s }
        // The loader must be running from this disk's own system partition.
        guard layout.system.start == Bytes.r64(path, at + 8), layout.system.blocks == Bytes.r64(path, at + 16) else {
            s.problem = .missing
            return s
        }
        s.found = true
        s.record = InstallRecord.read(&control, root: menu.root, scratch: Bytes.part(scratch, 0, bs))
        return s
    }

    func saveGuard() -> Bool {
        var w = TextWriter(storage: Bytes.part(scratch, 0, 512))
        installed.guardian.write(to: &w)
        guard volume.overwrite(Bytes.view(Self.guardPath), w.written) else { return false }
        let back = Bytes.part(scratch, 512, 512)
        guard let n = volume.read(Bytes.view(Self.guardPath), into: back) else { return false }
        return Bytes.equal(Bytes.frozen(back, n), w.written)
    }

    /// Judges the previous boot. Returns true when the link should start.
    mutating func judgeLastBoot() -> Bool {
        guard menu.installed else { return false }
        installed = readInstallation()
        let s = installed
        note { w in
            w.text("SWIFTOS:INSTALLED layout="); w.text(s.problem.label)
            w.text(" boot="); w.decimal(s.record?.boot ?? 0)
            w.text(" state="); w.line(s.record?.state.label ?? "none")
        }
        var toLink = !s.found
        if s.guardian.armed {
            let v = installed.guardian.judge(s.record)
            if !saveGuard() { probe.say("Could not save the boot guard.\n"); toLink = true }
            note { w in
                w.text("SWIFTOS:GUARD boot="); w.decimal(s.guardian.boot)
                w.text(" slot="); w.text(s.guardian.slot.name)
                w.text(" result="); w.line(v.label)
            }
            if v == .failed { probe.say("The last start of SwiftOS did not finish, so the USB link starts instead.\n") }
            if v.wantsLink { toLink = true }
        }
        return toLink && hasLive
    }

    /// Records that a kernel is about to start.
    mutating func armGuard(_ slot: BootTarget, test: Bool) -> Bool {
        guard menu.installed else { return true }
        guard installed.found else {
            probe.say("This installation's partitions were not found intact; not starting SwiftOS.\n")
            return false
        }
        installed.boot = installed.guardian.arm(slot, test: test, after: installed.record)
        guard saveGuard() else {
            installed.boot = 0
            probe.say("Could not save the boot guard; not starting SwiftOS.\n")
            return false
        }
        return true
    }

    mutating func disarmGuard() {
        guard menu.installed, installed.guardian.armed else { return }
        installed.guardian.armed = false
        installed.guardian.test = false
        installed.boot = 0
        _ = saveGuard()
    }

    /// The command line handed to a SwiftOS kernel.
    func kernelArguments(_ p: Payload) -> BootBytes {
        guard menu.installed, installed.boot != 0, p.slot.isSlot, let b = system.allocate(2048) else { return p.config.args }
        var w = TextWriter(storage: b)
        BootGuard.arguments(p.config.args, root: menu.root, control: menu.control, boot: installed.boot,
                            trial: installed.guardian.test, to: &w)
        return w.written
    }

    /// Hands over to the installed loader on the partition `NEXT.CFG` names.
    func startNext() {
        guard let n = volume.read(Self.nextPath, into: scratch),
              let g = StorageGUID(text: BootText.trim(Bytes.frozen(scratch, n)))
        else { probe.say("NEXT.CFG names no partition.\n"); return }
        func find() -> EFIHandle {
            var hit: EFIHandle = 0, count = 0
            system.forEachHandle(.fileSystem) { h in
                if h != system.bootDevice && BootPath.partition(system.devicePath(h)) == g { hit = h; count += 1 }
            }
            return count == 1 ? hit : 0
        }
        var h = find()
        if h == 0 { system.connectStorage(); h = find() }
        guard h != 0, let root = openVolumeRoot(system, h) else {
            probe.say("The installed system's partition was not found.\n")
            return
        }
        let other = EFIVolume(root: root)
        let ok = other.read(Self.menuPath, into: scratch).map { BootMenuConfig(Bytes.frozen(scratch, $0)).installed } ?? false
        EFIVolume.close(root)
        guard ok else { probe.say("That partition holds no installed SwiftOS.\n"); return }
        probe.say("SWIFTOS:BOOT_DISK\n")
        let status = probe.startImage(Bytes.view("\\EFI\\BOOT\\BOOTAA64.EFI"), options: Bytes.view(Probe.handover), device: h)
        note { $0.text("The installed loader returned "); $0.hex(status); $0.byte(10) }
    }
}
