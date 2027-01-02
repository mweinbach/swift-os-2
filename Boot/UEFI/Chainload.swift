import SwiftOSDriverCore
import SwiftOSFirmware

typealias Fn5 = @convention(c) (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) -> UInt64

extension EFI {
    static func store32(_ a: UInt64, _ v: UInt32) {
        UnsafeMutableRawPointer(bitPattern: UInt(a))!.storeBytes(of: v, as: UInt32.self)
    }
    static func store64(_ a: UInt64, _ v: UInt64) {
        UnsafeMutableRawPointer(bitPattern: UInt(a))!.storeBytes(of: v, as: UInt64.self)
    }
}

/// Settings from `\SWIFTOS\LIVE\BOOT.CFG`, one directive per line:
///
///     cmdline <kernel arguments>
///     force <file>                              always use this tree
///     match <file>|<soc>|<vendor>|<model>       soc `*` matches any
///     acpi                                      boot without a tree if none matches
///     fallback                                  the same, except on Qualcomm SoCs
///     nowait                                    skip the countdown
struct LiveConfig {
    static var none: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: nil, count: 0) }

    var cmdline = none
    var tree = none
    var forced = false
    var allowACPI = false
    var wait = true

    init(_ text: UnsafeRawBufferPointer, family: SoCFamily, identity: SMBIOSIdentity?) {
        let label = Bytes.view(SoCProfile(family: family).label)
        var start = 0
        while start < text.count {
            var end = start
            while end < text.count && text[end] != 10 { end += 1 }
            var stop = end
            if stop > start && text[stop - 1] == 13 { stop -= 1 }
            let line = UnsafeRawBufferPointer(rebasing: text[start..<stop])
            start = end + 1
            if let v = Self.value(line, "cmdline ") { cmdline = v }
            else if let v = Self.value(line, "force ") { tree = v; forced = true }
            else if Bytes.equal(line, "acpi") { allowACPI = true }
            else if Bytes.equal(line, "fallback") {
                // Linux on Snapdragon laptops needs a board device tree.
                allowACPI = !Bytes.hasPrefix(label, "snapdragon") && family != .qualcommGeneric
            }
            else if Bytes.equal(line, "nowait") { wait = false }
            else if let v = Self.value(line, "match "), tree.count == 0, let identity {
                let file = Self.field(v, 0), soc = Self.field(v, 1)
                let vendor = Self.field(v, 2), model = Self.field(v, 3)
                guard file.count > 0, model.count > 0 else { continue }
                guard Bytes.equal(soc, "*") || Bytes.equal(soc, label) else { continue }
                guard vendor.count == 0 || Self.contains(identity.manufacturer, vendor) else { continue }
                if Self.contains(identity.product, model) || Self.contains(identity.version, model)
                    || Self.contains(identity.family, model) {
                    tree = file
                }
            }
        }
    }

    static func value(_ line: UnsafeRawBufferPointer, _ key: StaticString) -> UnsafeRawBufferPointer? {
        guard Bytes.hasPrefix(line, key) else { return nil }
        return UnsafeRawBufferPointer(rebasing: line[key.utf8CodeUnitCount..<line.count])
    }

    static func field(_ line: UnsafeRawBufferPointer, _ wanted: Int) -> UnsafeRawBufferPointer {
        var index = 0, start = 0, i = 0
        while i <= line.count {
            if i == line.count || line[i] == 124 {
                if index == wanted { return UnsafeRawBufferPointer(rebasing: line[start..<i]) }
                index += 1
                start = i + 1
            }
            i += 1
        }
        return none
    }

    static func contains(_ haystack: UnsafeRawBufferPointer, _ needle: UnsafeRawBufferPointer) -> Bool {
        func fold(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b + 32 : b }
        guard needle.count > 0, needle.count <= haystack.count else { return false }
        var s = 0
        while s <= haystack.count - needle.count {
            var i = 0
            while i < needle.count && fold(haystack[s + i]) == fold(needle[i]) { i += 1 }
            if i == needle.count { return true }
            s += 1
        }
        return false
    }
}

extension Probe {
    static var liveConfigPath: StaticString { "\\SWIFTOS\\LIVE\\BOOT.CFG" }

    func say(_ bytes: UnsafeRawBufferPointer) { system.print(bytes, scratch: console) }

    /// Starts the live Linux collector if the drive carries one. Returns
    /// only when Linux was skipped or failed to start.
    func liveConfig(family: SoCFamily, identity: SMBIOSIdentity?) -> LiveConfig? {
        guard let volume, volume.exists(Self.liveConfigPath),
              let configBuffer = system.allocate(64 << 10),
              let size = volume.read(Self.liveConfigPath, into: configBuffer)
        else { return nil }
        return LiveConfig(UnsafeRawBufferPointer(start: configBuffer.baseAddress, count: size),
                          family: family, identity: identity)
    }

    /// `link` starts the USB link instead of a capture. `chosen` means the
    /// boot menu already asked, so the countdown is skipped.
    func bootLive(family: SoCFamily, identity: SMBIOSIdentity?, link: Bool = false, chosen: Bool = false) {
        guard sink != nil || link, !wasChainloaded(),
              let config = liveConfig(family: family, identity: identity),
              let lineBuffer = system.allocate(2048)
        else { return }
        var log = TextWriter(storage: lineBuffer)
        var tree = config.tree

        if tree.count == 0 && !config.allowACPI {
            say("\nNo device tree matches this machine, so live capture was skipped.\n")
            say("Prepare the drive again with --board or --dtb to choose one.\n")
            _ = sink?.save("LIVE.TXT", Bytes.view("skipped: no matching device tree\n"))
            return
        }

        say(link ? "\nStarting the USB link" : "\nStarting live Linux capture")
        if tree.count > 0 { say(" with "); say(tree) } else { say(" using firmware tables") }
        say(".\n")
        if config.wait && !chosen {
            say("Enter: start now   A: start without a device tree   S: skip\n")
            while system.readKey() != nil {}
            var waited = 0
            waiting: while waited < 250 {
                if let key = system.readKey() {
                    switch key | 0x20 {
                    case 0x73:
                        _ = sink?.save("LIVE.TXT", Bytes.view("skipped by user\n"))
                        return
                    case 0x61:
                        tree = LiveConfig.none
                        break waiting
                    case 0x2d: break waiting // Carriage return.
                    default: break
                    }
                }
                system.stall(microseconds: 20_000)
                waited += 1
            }
        }

        var installed: UInt64 = 0
        if tree.count > 0 {
            guard let address = loadTree(tree) else {
                say("Could not load the device tree.\n")
                _ = sink?.save("LIVE.TXT", Bytes.view("failed: device tree unreadable\n"))
                return
            }
            var guid = GUID.deviceTree
            let status = withOut(&guid) { system.service(21, Fn1.self)($0, address) }
            guard status == EFI.success else {
                say("Firmware refused the device tree.\n")
                _ = sink?.save("LIVE.TXT", Bytes.view("failed: device tree refused\n"))
                return
            }
            installed = address
        }

        log.text("started tree="); log.raw(tree); log.byte(10)
        _ = sink?.save("LIVE.TXT", log.written)

        log = TextWriter(storage: lineBuffer)
        log.text("initrd=\\SWIFTOS\\LIVE\\INITRD.IMG swiftos.run=")
        if let sink { CaptureSink.writeRun(sink.run, to: &log) } else { log.text("none") }
        if link { log.text(" swiftos.mode=link") }
        log.byte(32)
        log.raw(config.cmdline)
        let status = startImage("\\SWIFTOS\\LIVE\\VMLINUZ.EFI", options: log.written)

        if installed != 0 {
            var guid = GUID.deviceTree
            _ = withOut(&guid) { system.service(21, Fn1.self)($0, 0) }
        }
        log = TextWriter(storage: lineBuffer)
        log.text("failed: kernel returned "); log.hex(status); log.byte(10)
        _ = sink?.save("LIVE.TXT", log.written)
        say(log.written)
    }

    /// Load options that mark a hand-over to an installed loader.
    static var handover: StaticString { "swiftos-disk" }

    /// True when another copy of the probe started this one.
    func wasChainloaded() -> Bool {
        guard let image = system.handleProtocol(system.image, .loadedImage) else { return false }
        let given = Int(EFI.u32(image + 48)), text = EFI.u64(image + 56), pass = Bytes.view(Self.handover)
        if text != 0 && given == (pass.count + 1) * 2 {
            var i = 0
            while i < pass.count && EFI.u16(text + UInt64(i * 2)) == UInt16(pass[i]) { i += 1 }
            if i == pass.count { return false }
        }
        // The boot menu may start another copy of this program from a slot.
        let parent = EFI.u64(image + 8)
        if parent != 0, let outer = system.handleProtocol(parent, .loadedImage) {
            let a = EFI.u64(image + 64), b = EFI.u64(outer + 64), n = EFI.u64(image + 72)
            if a != 0, b != 0, a != b, n > 0x2000, n == EFI.u64(outer + 72),
               Bytes.equal(EFI.view(a + 0x1000, 256), EFI.view(b + 0x1000, 256)) { return true }
        }
        let size = Int(EFI.u32(image + 48)), options = EFI.u64(image + 56)
        let marker = Bytes.view("initrd=\\SWIFTOS")
        guard options != 0, size >= marker.count * 2 else { return false }
        var i = 0
        while i < marker.count {
            if EFI.u16(options + UInt64(i * 2)) != UInt16(marker[i]) { return false }
            i += 1
        }
        return true
    }

    func loadTree(_ name: UnsafeRawBufferPointer) -> UInt64? {
        guard let volume, name.count <= 32, let buffer = system.allocate(4 << 20) else { return nil }
        var path = LineBuffer()
        let size = withUnsafeMutableBytes(of: &path) { raw -> Int? in
            var w = TextWriter(storage: raw)
            w.text("\\SWIFTOS\\LIVE\\"); w.raw(name)
            return volume.read(w.written, into: buffer)
        }
        let address = EFI.address(buffer.baseAddress)
        guard let size, DeviceTreeInventory(EFI.view(address, size)) != nil else {
            system.free(address)
            return nil
        }
        return address
    }

    /// Loads an EFI image from the boot volume by device path, so that the
    /// image can find files on the same volume.
    func startImage(_ file: StaticString, options: UnsafeRawBufferPointer) -> EFIStatus {
        startImage(Bytes.view(file), options: options)
    }

    /// With `source`, firmware runs those bytes and uses `name` only to
    /// tell the image which volume it came from.
    func startImage(_ name: UnsafeRawBufferPointer, options: UnsafeRawBufferPointer,
                    source: UnsafeRawBufferPointer = LiveConfig.none, device: EFIHandle = 0) -> EFIStatus {
        let notFound: EFIStatus = 0x8000_0000_0000_000e
        guard let base = system.handleProtocol(device != 0 ? device : system.bootDevice, .devicePath) else { return notFound }
        var length = 0
        while length < 2048 {
            let node = base + UInt64(length)
            let size = Int(EFI.u16(node + 2))
            if size < 4 { return notFound }
            if EFI.u8(node) == 0x7f && EFI.u8(node + 1) == 0xff { break }
            length += size
        }
        let nodeSize = 4 + (name.count + 1) * 2
        guard let path = system.allocate(length + nodeSize + 4),
              let wide = system.allocate((options.count + 1) * 2)
        else { return 0x8000_0000_0000_0009 }
        Bytes.copy(EFI.view(base, length), into: path)
        path[length] = 4; path[length + 1] = 4
        Bytes.putLE(UInt64(nodeSize), width: 2, into: path, at: length + 2)
        var i = 0
        while i < name.count { path[length + 4 + i * 2] = name[i]; i += 1 }
        path[length + nodeSize] = 0x7f; path[length + nodeSize + 1] = 0xff; path[length + nodeSize + 2] = 4
        i = 0
        while i < options.count { wide[i * 2] = options[i]; i += 1 }

        var handle: UInt64 = 0
        let loaded = withOut(&handle) {
            system.service(22, Fn5.self)(0, system.image, EFI.address(path.baseAddress),
                                         EFI.address(source.baseAddress), UInt64(source.count), $0)
        }
        guard loaded == EFI.success, let image = system.handleProtocol(handle, .loadedImage) else {
            return loaded == EFI.success ? notFound : loaded
        }
        if options.count > 0 || source.count == 0 {
            EFI.store32(image + 48, UInt32((options.count + 1) * 2))
            EFI.store64(image + 56, EFI.address(wide.baseAddress))
        }
        return system.service(23, Fn2.self)(handle, 0, 0)
    }
}
