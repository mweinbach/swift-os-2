import SwiftOSBootCore
import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("probe_current_el") private func currentEL() -> UInt64
@_silgen_name("boot_flush") private func flushCaches(_ address: UInt64, _ length: UInt64)
@_silgen_name("boot_enter") private func enterPayload(_ entry: UInt64, _ x0: UInt64, _ x1: UInt64, _ keepMMU: UInt64)

extension EFISystem {
    /// Page-aligned memory. `at` requests an exact address.
    func pages(_ bytes: UInt64, at fixed: UInt64? = nil, code: Bool = false) -> UInt64? {
        var address = fixed ?? 0
        let count = (max(bytes, 1) + 4095) >> 12
        let status = withOut(&address) { service(2, Fn3.self)(fixed == nil ? 0 : 2, code ? 1 : 2, count, $0) }
        return status == EFI.success && address != 0 ? address : nil
    }

    func freePages(_ address: UInt64, _ bytes: UInt64) {
        if address != 0 { _ = service(3, Fn1.self)(address, (max(bytes, 1) + 4095) >> 12) }
    }

    func copy(_ to: UInt64, _ from: UInt64, _ n: UInt64) { if n > 0 { _ = service(41, Fn2.self)(to, from, n) } }
    func zero(_ to: UInt64, _ n: UInt64) { if n > 0 { _ = service(42, Fn2.self)(to, n, 0) } }

    func buffer(_ address: UInt64, _ n: Int) -> UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: UInt(address)), count: n)
    }

    func release(_ b: BootBytes) { if b.count > 0 { freePages(EFI.address(b.baseAddress), UInt64(b.count)) } }

    func installTable(_ guid: GUID, _ address: UInt64) -> Bool {
        var guid = guid
        return withOut(&guid) { service(21, Fn1.self)($0, address) } == EFI.success
    }

    /// Leaves boot services, keeping the final memory map in `buffer`.
    func exitBootServices(_ buffer: UnsafeMutableRawBufferPointer) -> (size: Int, stride: Int)? {
        var attempt = 0
        while attempt < 4 {
            var size = UInt64(buffer.count), key: UInt64 = 0, stride: UInt64 = 0, version: UInt64 = 0
            let base = EFI.address(buffer.baseAddress)
            let status = withOut(&size) { s in withOut(&key) { k in withOut(&stride) { d in
                withOut(&version) { v in service(4, Fn4.self)(s, base, k, d, v) }
            } } }
            guard status == EFI.success else { return nil }
            if service(26, Fn1.self)(image, key) == EFI.success { return (Int(size), Int(stride)) }
            attempt += 1
        }
        return nil
    }

    /// Asks firmware to open its setup screen on the next boot.
    func requestSetup() -> Bool {
        guard let supported = variable("OsIndicationsSupported", bytes: 8), supported & 1 != 0 else { return false }
        var value = (variable("OsIndications", bytes: 8) ?? 0) | 1
        var guid = GUID.global
        let status = withUTF16("OsIndications") { n in withOut(&guid) { g in
            withOut(&value) { v in EFI.function(runtime, 24 + 8 * 8, Fn4.self)(n, g, 7, 8, v) }
        } }
        return status == EFI.success
    }
}

extension EFIVolume {
    func size(_ path: BootBytes) -> Int? {
        guard let file = open(path, mode: Self.read) else { return nil }
        defer { Self.close(file) }
        return withUnsafeTemporaryAllocation(byteCount: 512, alignment: 8) { raw -> Int? in
            var guid = GUID.fileInfo
            var n: UInt64 = 512
            let a = EFI.address(raw.baseAddress)
            let status = withOut(&guid) { g in withOut(&n) { EFI.function(file, 64, Fn3.self)(file, g, $0, a) } }
            guard status == EFI.success, EFI.u64(a + 72) & 0x10 == 0, EFI.u64(a + 8) <= BootImage.maximumSize else { return nil }
            return Int(EFI.u64(a + 8))
        }
    }

    /// Loads a whole file into page-aligned memory.
    func load(_ path: BootBytes, _ system: EFISystem, limit: Int = Int(BootImage.maximumSize)) -> BootBytes? {
        guard let n = size(path), n > 0, n <= limit, let base = system.pages(UInt64(n)) else { return nil }
        var done = 0
        if let file = open(path, mode: Self.read) {
            while done < n {
                var chunk = UInt64(min(n - done, 4 << 20))
                let status = withOut(&chunk) { EFI.function(file, 32, Fn2.self)(file, $0, base + UInt64(done)) }
                if status != EFI.success || chunk == 0 { break }
                done += Int(chunk)
            }
            Self.close(file)
        }
        guard done == n else { system.freePages(base, UInt64(n)); return nil }
        return EFI.view(base, n)
    }

    /// Overwrites a file from its start without deleting it first.
    func overwrite(_ path: BootBytes, _ data: BootBytes) -> Bool {
        guard let file = open(path, mode: Self.create) else { return false }
        defer { Self.close(file) }
        var n = UInt64(data.count)
        let status = withOut(&n) { EFI.function(file, 40, Fn2.self)(file, $0, EFI.address(data.baseAddress)) }
        return status == EFI.success && n == UInt64(data.count) && EFI.function(file, 80, Fn0.self)(file) == EFI.success
    }
}

/// Everything needed to start one payload.
struct Payload {
    var image = BootText.empty
    var initrd = BootText.empty
    var tree = BootText.empty
    var config = BootSlotConfig()
    var slot = BootTarget.none
}

/// Live Linux, loaded ahead so that a kernel can pass its log back.
struct ReturnKernel {
    var entry: UInt64 = 0
    var initrd = BootText.empty
    var tree = BootText.empty
    var cmdline = BootText.empty
}

/// Boot menu and loader, active when `\SWIFTOS\BOOT\MENU.CFG` exists.
struct BootLoader {
    static var menuPath: StaticString { "\\SWIFTOS\\BOOT\\MENU.CFG" }
    static var statePath: StaticString { "\\SWIFTOS\\BOOT\\STATE.CFG" }
    static var stateSize: Int { 128 }

    let probe: Probe
    let system: EFISystem
    let volume: EFIVolume
    let family: SoCFamily
    let menu: BootMenuConfig
    var state: BootState
    let hasLive: Bool
    let scratch: UnsafeMutableRawBufferPointer
    let pathBuffer: UnsafeMutableRawBufferPointer
    let labelA: UnsafeMutableRawBufferPointer
    let labelB: UnsafeMutableRawBufferPointer
    var labelACount = 0, labelBCount = 0
    var hasA = false, hasB = false
    var link = SerialLink()
    var testFailed = false
    var installed = InstalledSystem()

    init?(probe: Probe, volume: EFIVolume, family: SoCFamily) {
        let system = probe.system
        guard let scratch = system.allocate(16384), let path = system.allocate(64),
              let a = system.allocate(64), let b = system.allocate(64),
              let size = volume.read(Self.menuPath, into: scratch)
        else { return nil }
        self.probe = probe; self.system = system; self.volume = volume; self.family = family
        self.scratch = scratch; pathBuffer = path; labelA = a; labelB = b
        menu = BootMenuConfig(BootBytes(start: scratch.baseAddress, count: size))
        state = BootState()
        hasLive = volume.exists(Probe.liveConfigPath)
        if let n = volume.read(Self.statePath, into: scratch) {
            state = BootState(BootBytes(start: scratch.baseAddress, count: n))
        }
        scanSlots()
    }

    // MARK: Files

    func path(_ slot: BootTarget, _ name: BootBytes) -> BootBytes {
        var w = TextWriter(storage: pathBuffer)
        w.text(slot == .slotA ? "\\SWIFTOS\\BOOT\\A\\" : "\\SWIFTOS\\BOOT\\B\\")
        w.raw(name)
        return w.written
    }

    func path(_ slot: BootTarget, _ name: StaticString) -> BootBytes { path(slot, Bytes.view(name)) }

    mutating func scanSlots() {
        hasA = scan(.slotA, labelA, &labelACount)
        hasB = scan(.slotB, labelB, &labelBCount)
    }

    func scan(_ slot: BootTarget, _ label: UnsafeMutableRawBufferPointer, _ count: inout Int) -> Bool {
        count = 0
        guard let n = volume.read(path(slot, "SLOT.CFG"), into: scratch),
              let c = BootSlotConfig(BootBytes(start: scratch.baseAddress, count: n))
        else { return false }
        var w = TextWriter(storage: label)
        w.sanitized(c.label.count > 0 ? c.label : c.image.name)
        count = w.count
        return true
    }

    func has(_ t: BootTarget) -> Bool {
        switch t {
        case .slotA: return hasA
        case .slotB: return hasB
        case .capture: return hasLive && !menu.installed
        case .probe: return !menu.installed
        case .link: return hasLive
        case .disk: return !menu.installed && volume.exists(Self.nextPath)
        case .payload: return state.active.isSlot && has(state.active)
        case .none: return false
        default: return true
        }
    }

    @discardableResult
    func persist() -> Bool {
        var w = TextWriter(storage: scratch)
        state.write(to: &w)
        // Fixed length, so an in-place overwrite leaves nothing stale.
        while w.count < Self.stateSize - 1 { w.byte(32) }
        w.byte(10)
        return volume.overwrite(Bytes.view(Self.statePath), w.written)
    }

    func note(_ body: (inout TextWriter) -> Void) {
        var w = TextWriter(storage: UnsafeMutableRawBufferPointer(rebasing: scratch[12288..<16384]))
        body(&w)
        probe.say(w.written)
    }

    // MARK: Menu

    mutating func run(_ owner: inout Probe) {
        let toLink = judgeLastBoot()
        let before = state
        var choice = state.choose(preferred: menu.preferred, hasLive: hasLive, hasA: hasA, hasB: hasB, fallback: fallback)
        if menu.installed {
            if toLink && !choice.immediate { choice.target = .link; choice.immediate = true }
            if !has(choice.target) && choice.target != .none { choice.target = hasLive ? .link : .none }
        }
        var immediate = choice.immediate
        if state != before && !persist() {
            probe.say("Could not save boot state; ignoring the one-time request.\n")
            immediate = false
            state.trial = .none
        }
        let failed = state.failed
        if failed.isSlot && before.trial == failed {
            note { $0.text("Slot "); $0.text(failed.name); $0.line(" was not confirmed after its trial boot.") }
        }
        var target = choice.target
        if target == .disk && !has(.disk) { target = hasLive ? .link : .probe }
        if !immediate && choice.immediate { target = hasLive ? fallback : menu.installed ? .none : .probe }
        if menu.serial { link.open(system, volume) }

        var first = true
        while true {
            if !(first && immediate) {
                target = choose(default: target, seconds: first ? menu.timeoutSeconds : nil)
            }
            first = false
            if start(target, &owner) { link.close(system); return }
            if (testFailed || (menu.installed && target.isSlot)) && hasLive && !volume.exists("\\SWIFTOS\\AUTOEXIT") {
                // Someone is waiting on the link for this test run.
                testFailed = false
                _ = start(.link, &owner)
            }
            if target == .disk { target = hasLive ? .link : .probe }
            if !has(target) || target.isSlot { target = hasLive ? fallback : menu.installed ? .none : .probe }
            if volume.exists("\\SWIFTOS\\AUTOEXIT") {
                probe.say("SWIFTOS:UEFI_PROBE_DONE\n")
                system.reset(shutdown: true)
                return
            }
        }
    }

    static func key(_ t: BootTarget) -> UInt8 {
        switch t {
        case .capture: return 99
        case .link: return 108
        case .probe: return 112
        case .slotA: return 97
        case .slotB: return 98
        case .setup: return 102
        case .reboot: return 114
        case .shutdown: return 115
        case .exit: return 120
        case .disk: return 100
        default: return 0
        }
    }

    static func target(for key: UInt16) -> BootTarget {
        switch key | 0x20 {
        case 99: return .capture
        case 108: return .link
        case 112: return .probe
        case 97: return .slotA
        case 98: return .slotB
        case 102: return .setup
        case 114: return .reboot
        case 115: return .shutdown
        case 120: return .exit
        case 100: return .disk
        default: return .none
        }
    }

    func describe(_ t: BootTarget, _ w: inout TextWriter) {
        switch t {
        case .capture: w.text("Capture hardware data")
        case .link: w.text("USB link")
        case .probe: w.text("Firmware capture only")
        case .slotA, .slotB:
            w.text(t == .slotA ? "Slot A: " : "Slot B: ")
            w.raw(t == .slotA ? BootBytes(start: labelA.baseAddress, count: labelACount)
                              : BootBytes(start: labelB.baseAddress, count: labelBCount))
            if state.active == t { w.text(" (confirmed)") }
            if state.failed == t { w.text(" (last trial not confirmed)") }
        case .setup: w.text("Firmware setup")
        case .reboot: w.text("Restart")
        case .shutdown: w.text("Shut down")
        case .exit: w.text("Exit to firmware")
        case .disk: w.text("Installed system")
        default: w.text(t.name)
        }
    }

    func entry(_ t: BootTarget, _ preferred: BootTarget, _ w: inout TextWriter) {
        guard has(t) else { return }
        w.text(t == preferred ? " * [" : "   ["); w.byte(Self.key(t) & ~0x20); w.text("] ")
        describe(t, &w)
        w.byte(10)
    }

    mutating func choose(default preferred: BootTarget, seconds: UInt64?) -> BootTarget {
        if seconds == 0 && !link.isOpen && preferred != .none { return preferred }
        let seconds = preferred == .none ? nil : seconds
        let canSetup = (system.variable("OsIndicationsSupported", bytes: 8) ?? 0) & 1 != 0
        note { w in
            w.line("\nSWIFTOS:BOOT_MENU")
            entry(.capture, preferred, &w); entry(.link, preferred, &w); entry(.probe, preferred, &w)
            entry(.slotA, preferred, &w); entry(.slotB, preferred, &w); entry(.disk, preferred, &w)
            if canSetup { entry(.setup, preferred, &w) }
            entry(.reboot, preferred, &w); entry(.shutdown, preferred, &w); entry(.exit, preferred, &w)
            if let seconds { w.text("Starting the marked entry in "); w.decimal(seconds); w.line(" s. Press a letter, or Enter.") }
            if link.isOpen { w.line("Listening for the link protocol on the serial port.") }
        }
        while system.readKey() != nil {}
        var remaining: Int?
        if let seconds { remaining = Int(seconds) * 100 }
        while true {
            if let k = system.readKey() {
                if k == 13 { return preferred }
                let t = Self.target(for: k)
                if t != .none && has(t) { return t }
                if remaining != nil { remaining = nil; probe.say("Countdown stopped.\n") }
            }
            if link.isOpen {
                let t = serveLink(&remaining)
                if t != .none { return t }
            }
            if let r = remaining {
                if r <= 0 { return preferred }
                remaining = r - 1
            }
            if !link.isOpen { system.stall(microseconds: 10_000) }
        }
    }

    /// Returns true when the loader should return to firmware.
    mutating func start(_ requested: BootTarget, _ owner: inout Probe) -> Bool {
        let t = requested == .payload ? state.active : requested
        switch t {
        case .capture:
            owner.captureOnce()
            owner.bootLive(family: family, identity: owner.identity, chosen: true)
            owner.sink = nil
        case .probe:
            owner.captureOnce()
            owner.sink = nil
        case .link:
            owner.bootLive(family: family, identity: owner.identity, link: true, chosen: true)
        case .slotA, .slotB:
            bootSlot(t)
        case .setup:
            if system.requestSetup() { system.reset(shutdown: false) } else { probe.say("Firmware offers no setup shortcut.\n") }
        case .reboot: system.reset(shutdown: false)
        case .shutdown: system.reset(shutdown: true)
        case .exit: return true
        case .disk: if has(.disk) { startNext() }
        default: probe.say("Nothing to start.\n")
        }
        return false
    }

    // MARK: Slots

    func verified(_ slot: BootTarget, _ file: BootFile) -> BootBytes? {
        guard let data = volume.load(path(slot, file.name), system) else {
            note { $0.text("Cannot read "); $0.raw(file.name); $0.byte(10) }
            return nil
        }
        guard BootDigest.matches(data, hex: file.digest) else {
            note { $0.raw(file.name); $0.line(" does not match its recorded SHA-256; refusing to start it.") }
            system.release(data)
            return nil
        }
        return data
    }

    mutating func bootSlot(_ slot: BootTarget) {
        guard let text = volume.load(path(slot, "SLOT.CFG"), system, limit: 16384) else { return }
        defer { system.release(text) }
        guard let config = BootSlotConfig(text) else { probe.say("SLOT.CFG is invalid.\n"); return }
        let me = self
        testFailed = config.returnToLink
        note { $0.text("Loading "); me.describe(slot, &$0); $0.line("...") }
        var p = Payload()
        p.config = config
        p.slot = slot
        defer { system.release(p.image); system.release(p.initrd); system.release(p.tree) }
        guard let image = verified(slot, config.image) else { markFailed(slot); return }
        p.image = image
        if config.initrd.isPresent {
            guard let d = verified(slot, config.initrd) else { markFailed(slot); return }
            p.initrd = d
        }
        if config.dtb.isPresent {
            guard let d = verified(slot, config.dtb) else { markFailed(slot); return }
            p.tree = d
        }
        // A slot on trial in an installed system always comes back to the
        // link, where someone decides whether to keep it.
        let trial = menu.installed && hasLive && state.trial == slot
        if trial { testFailed = true }
        guard armGuard(slot, test: config.returnToLink || trial) else { markFailed(slot); return }
        if !launch(p) { markFailed(slot) }
        disarmGuard()
    }

    mutating func markFailed(_ slot: BootTarget) {
        state.failed = slot
        if state.trial == slot { state.trial = .none }
        persist()
    }

    // MARK: Launch

    func detectedTree() -> BootBytes {
        guard let c = probe.liveConfig(family: family, identity: probe.identity), c.tree.count > 0,
              let a = probe.loadTree(c.tree), let n = DeviceTreeInventory.declaredSize(EFI.view(a, 40))
        else { return BootText.empty }
        return EFI.view(a, n)
    }

    /// Starts a payload. Returns false if it could not be started.
    func launch(_ p: Payload) -> Bool {
        guard let image = BootImage(p.image, load: p.config.load, entryOffset: p.config.entry) else {
            probe.say("This is not a usable AArch64 EFI, ELF, Linux, SwiftOS, or raw image.\n")
            return false
        }
        var tree = p.tree
        if tree.count > 0 && DeviceTreeInventory(tree) == nil { probe.say("The device tree is invalid.\n"); return false }
        if tree.count == 0 && p.config.tree == .auto { tree = detectedTree() }
        note { $0.text("SWIFTOS:BOOT "); $0.line(image.kind.label) }
        return image.kind == .efi ? launchEFI(p, tree) : launchNative(p, image, tree)
    }

    func launchEFI(_ p: Payload, _ tree: BootBytes) -> Bool {
        guard let buffer = system.allocate(4096) else { return false }
        var args = TextWriter(storage: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<2048]))
        var name = TextWriter(storage: UnsafeMutableRawBufferPointer(rebasing: buffer[2048..<2112]))
        name.raw(p.slot.isSlot ? path(p.slot, p.config.image.name) : Bytes.view("\\SWIFTOS\\BOOT\\STAGED.EFI"))
        if p.initrd.count > 0 && p.slot.isSlot {
            args.text("initrd="); args.raw(path(p.slot, p.config.initrd.name)); args.byte(32)
        }
        args.raw(p.config.args)
        let previous = system.configurationTable(.deviceTree)
        if tree.count > 0 && !system.installTable(.deviceTree, EFI.address(tree.baseAddress)) {
            probe.say("Firmware refused the device tree.\n")
            return false
        }
        let status = probe.startImage(name.written, options: args.written, source: p.image)
        if tree.count > 0 { _ = system.installTable(.deviceTree, previous ?? 0) }
        note { $0.text("Payload returned "); $0.hex(status); $0.byte(10) }
        return status == EFI.success
    }

    /// Merged RAM ranges for a kernel that reads them from the device tree.
    func ramRanges(_ map: EFIMemoryMap, _ out: UnsafeMutableBufferPointer<MMIORange>) -> Int {
        var n = 0
        var i = 0
        while i < map.count && n < out.count {
            if let r = map.region(at: i), r.kind == .usable || r.kind == .loader || r.kind == .acpiReclaimable {
                // Insertion sort; firmware maps are usually ordered already.
                var k = n
                while k > 0 && out[k - 1].base > r.range.base { out[k] = out[k - 1]; k -= 1 }
                out[k] = r.range
                n += 1
            }
            i += 1
        }
        guard n > 0 else { return 0 }
        var m = 0
        i = 1
        while i < n {
            let end = out[m].base + out[m].length
            if out[i].base <= end { out[m].length = max(end, out[i].base + out[i].length) - out[m].base }
            else { m += 1; out[m] = out[i] }
            i += 1
        }
        return m + 1
    }

    func place(_ image: BootImage, _ mapBuffer: UnsafeMutableRawBufferPointer) -> UInt64? {
        if !image.relocatable {
            let low = image.base & ~0xfff
            guard system.pages(image.base - low + image.span, at: low, code: true) != nil else { return nil }
            return image.base
        }
        guard let (size, stride) = system.memoryMap(into: mapBuffer),
              let map = EFIMemoryMap(bytes: BootBytes(start: mapBuffer.baseAddress, count: size), descriptorSize: stride),
              let spot = map.findPlacement(length: image.base + image.span, alignment: 2 << 20),
              system.pages(image.base + image.span, at: spot, code: true) != nil
        else { return nil }
        return spot + image.base
    }

    func firmwareTree() -> BootBytes {
        guard let a = system.configurationTable(.deviceTree), a != 0,
              let n = DeviceTreeInventory.declaredSize(EFI.view(a, 40))
        else { return BootText.empty }
        return EFI.view(a, n)
    }

    /// Writes a device tree for a kernel entered without UEFI.
    func fixedTree(_ tree: BootBytes, _ fix: BootTreeFixups, at given: UInt64 = 0) -> (address: UInt64, size: Int)? {
        let room = fix.capacity(for: tree)
        guard let a = given != 0 ? given : system.pages(UInt64(room)),
              let n = fix.apply(to: tree, into: system.buffer(a, room))
        else { return nil }
        flushCaches(a, UInt64(n))
        return (a, n)
    }

    func withRAM(_ fix: inout BootTreeFixups, _ mapBuffer: UnsafeMutableRawBufferPointer,
                 _ ranges: UnsafeMutableBufferPointer<MMIORange>) {
        if let (size, stride) = system.memoryMap(into: mapBuffer),
           let map = EFIMemoryMap(bytes: BootBytes(start: mapBuffer.baseAddress, count: size), descriptorSize: stride) {
            fix.memory = UnsafeBufferPointer(start: ranges.baseAddress, count: ramRanges(map, ranges))
        }
    }

    /// Loads the live Linux kernel that a SwiftOS kernel may jump to.
    func loadReturn(_ fallback: BootBytes, _ mapBuffer: UnsafeMutableRawBufferPointer) -> ReturnKernel? {
        guard let config = probe.liveConfig(family: family, identity: probe.identity) else {
            probe.say("This drive has no live system to return to.\n")
            return nil
        }
        var r = ReturnKernel()
        if config.tree.count > 0 {
            guard let a = probe.loadTree(config.tree), let n = DeviceTreeInventory.declaredSize(EFI.view(a, 40)) else {
                probe.say("Could not load the live system's device tree.\n")
                return nil
            }
            r.tree = EFI.view(a, n)
        } else if config.allowACPI {
            r.tree = firmwareTree()
            if r.tree.count == 0 { r.tree = fallback }
        }
        guard r.tree.count > 0 else { probe.say("Returning to the USB link needs a device tree.\n"); return nil }
        var file = Bytes.view("\\SWIFTOS\\LIVE\\RETURN.IMG")
        if !volume.exists(file) { file = Bytes.view("\\SWIFTOS\\LIVE\\VMLINUZ.EFI") }
        guard let kernel = volume.load(file, system) else { probe.say("Cannot read the live kernel.\n"); return nil }
        defer { system.release(kernel) }
        guard Bytes.le32(kernel, 0x38) == 0x644d_5241, let image = BootImage(linux: kernel),
              let entry = place(image, mapBuffer)
        else {
            probe.say("SWIFTOS/LIVE/RETURN.IMG is missing or does not fit in memory.\n")
            return nil
        }
        guard let initrd = volume.load(Bytes.view("\\SWIFTOS\\LIVE\\INITRD.IMG"), system, limit: 256 << 20),
              let line = system.allocate(2048)
        else { probe.say("Cannot read the live initramfs.\n"); return nil }
        system.zero(entry, image.span)
        system.copy(entry, EFI.address(kernel.baseAddress), UInt64(kernel.count))
        flushCaches(entry, image.span)
        var w = TextWriter(storage: line)
        w.text("swiftos.run=none swiftos.mode=link swiftos.returned=1 ")
        w.raw(config.cmdline)
        w.text(" panic=10")
        r.entry = entry; r.initrd = initrd; r.cmdline = w.written
        return r
    }

    func launchNative(_ p: Payload, _ image: BootImage, _ given: BootBytes) -> Bool {
        guard var mapBuffer = system.allocate(256 << 10),
              let ranges = system.allocate(MMIORange.self, count: 2048),
              var record = system.pages(8192)
        else { return false }
        var tree = given
        if tree.count == 0 { tree = firmwareTree() }
        if image.kind == .linux && tree.count == 0 {
            probe.say("A Linux image started without UEFI needs a device tree (dtb or tree auto).\n")
            return false
        }
        var h = BootHandoff()
        var next: ReturnKernel?
        let args = image.kind == .swiftos ? kernelArguments(p) : p.config.args
        var treeRoom: UInt64 = 0
        var initrd = EFI.address(p.initrd.baseAddress)
        var nextInitrd: UInt64 = 0, nextInitrdSize = 0
        let base: UInt64
        if image.kind == .swiftos {
            if p.config.keepMMU { probe.say("A SwiftOS kernel starts with the MMU off.\n"); return false }
            if p.config.returnToLink {
                guard let r = loadReturn(tree, mapBuffer) else { return false }
                next = r
            }
            // Everything the kernel reads sits in whole 2 MiB blocks right
            // behind it, so its first mapping covers nothing else.
            func room(_ n: Int) -> UInt64 { (UInt64(n) + 4095) & ~4095 }
            let treeBytes = room(BootTreeFixups().capacity(for: tree) + args.count)
            let tail = BootReturnArchive.start(after: next?.initrd.count ?? 0)
            nextInitrdSize = next == nil ? 0 : tail + BootReturnArchive.size
            let total = image.span + 8192 + room(mapBuffer.count) + treeBytes + room(p.initrd.count) + room(nextInitrdSize)
            let arena = (total + (2 << 20) - 1) & ~UInt64((2 << 20) - 1)
            var spot = image.base
            if image.relocatable {
                guard let (size, stride) = system.memoryMap(into: mapBuffer),
                      let map = EFIMemoryMap(bytes: BootBytes(start: mapBuffer.baseAddress, count: size), descriptorSize: stride),
                      let found = map.findPlacement(length: arena, alignment: 2 << 20, below: 1 << 39)
                else { probe.say("No free memory for this image.\n"); return false }
                spot = found
            }
            guard system.pages(arena, at: spot, code: true) != nil else {
                note { $0.text("No free memory for this image at "); $0.hex(spot); $0.byte(10) }
                return false
            }
            base = spot
            system.zero(base, arena)
            h.arena = base; h.arenaSize = arena
            record = base + image.span
            mapBuffer = system.buffer(record + 8192, mapBuffer.count)
            treeRoom = record + 8192 + room(mapBuffer.count)
            let initrdRoom = treeRoom + treeBytes
            system.copy(initrdRoom, initrd, UInt64(p.initrd.count))
            initrd = initrdRoom
            if let next {
                nextInitrd = initrdRoom + room(p.initrd.count)
                system.copy(nextInitrd, EFI.address(next.initrd.baseAddress), UInt64(next.initrd.count))
                let archive = nextInitrd + UInt64(tail)
                BootReturnArchive.write(into: system.buffer(archive, BootReturnArchive.size))
                h.log = archive + UInt64(BootReturnArchive.logOffset); h.logSize = UInt64(BootReturnArchive.logSize)
                h.screen = archive + UInt64(BootReturnArchive.screenOffset); h.screenSize = UInt64(BootReturnArchive.screenSize)
            }
        } else {
            if p.config.returnToLink { probe.say("Only a SwiftOS kernel can return to the USB link.\n"); return false }
            guard let b = place(image, mapBuffer) else {
                note { $0.text("No free memory for this image"); if !image.relocatable { $0.text(" at "); $0.hex(image.base) }; $0.byte(10) }
                return false
            }
            base = b
            system.zero(base, image.span)
        }
        let source = EFI.address(p.image.baseAddress)
        image.forEachSegment { s in
            system.copy(base + (s.address - image.base), source + UInt64(s.fileOffset), UInt64(s.fileSize))
        }
        image.relocate(system.buffer(base, Int(image.span)), to: base)

        h.imageBase = base; h.imageSize = image.span
        h.exceptionLevel = currentEL()
        h.systemTable = system.table
        h.flags = p.config.keepMMU ? 1 : 0
        h.rsdp = system.configurationTable(.acpi20) ?? system.configurationTable(.acpi10) ?? 0
        h.smbios = system.configurationTable(.smbios3) ?? system.configurationTable(.smbios) ?? 0
        if let root = probe.acpiRoot() {
            let s = ACPIPlatformSummary(root: root)
            h.psci = UInt64(s.psci.rawValue)
            h.gicDistributor = s.gicDistributor
            h.gicRedistributor = s.gicRedistributor.base
        }
        if let gop = system.handleProtocol(EFI.u64(system.table + 56), .graphics) ?? system.locateProtocol(.graphics) {
            let mode = EFI.u64(gop + 24)
            let info = mode != 0 ? EFI.u64(mode + 8) : 0
            if info != 0 && EFI.u32(info + 12) <= 1 {
                h.framebuffer = EFI.u64(mode + 24); h.framebufferSize = EFI.u64(mode + 32)
                h.width = UInt64(EFI.u32(info + 4)); h.height = UInt64(EFI.u32(info + 8))
                h.format = UInt64(EFI.u32(info + 12)); h.stride = UInt64(EFI.u32(info + 32))
            }
        }
        if p.initrd.count > 0 {
            h.initrd = initrd; h.initrdSize = UInt64(p.initrd.count)
            flushCaches(h.initrd, h.initrdSize)
        }
        system.zero(record, 8192)
        h.cmdline = record + 4096; h.cmdlineSize = UInt64(args.count)
        system.copy(h.cmdline, EFI.address(args.baseAddress), h.cmdlineSize)

        if tree.count > 0 {
            var fix = BootTreeFixups()
            fix.bootargs = args
            fix.initrd = h.initrd; fix.initrdSize = h.initrdSize
            if image.kind == .linux { withRAM(&fix, mapBuffer, ranges) }
            guard let t = fixedTree(tree, fix, at: treeRoom) else { probe.say("Could not prepare the device tree.\n"); return false }
            h.deviceTree = t.address
        }
        if let next {
            var fix = BootTreeFixups()
            fix.bootargs = next.cmdline
            fix.initrd = nextInitrd; fix.initrdSize = UInt64(nextInitrdSize)
            withRAM(&fix, mapBuffer, ranges)
            guard let t = fixedTree(next.tree, fix) else { probe.say("Could not prepare the live device tree.\n"); return false }
            h.nextEntry = next.entry; h.nextTree = t.address
        }
        flushCaches(base, image.span)
        let entry = base + (image.entry - image.base)
        note { $0.text("Entering payload at "); $0.hex(entry); $0.byte(10) }

        guard let (size, stride) = system.exitBootServices(mapBuffer) else {
            // Firmware may be partly shut down, so restarting is the only safe exit.
            system.reset(shutdown: false)
            return false
        }
        h.memoryMap = EFI.address(mapBuffer.baseAddress)
        h.memoryMapSize = UInt64(size); h.descriptorSize = UInt64(stride)
        h.write(into: UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: UInt(record)), count: 4096))
        flushCaches(h.memoryMap, h.memoryMapSize)
        flushCaches(record, 8192)
        if h.arenaSize > 0 { flushCaches(h.arena, h.arenaSize) }
        // Linux requires x1 to be zero.
        enterPayload(entry, h.deviceTree, image.kind == .linux ? 0 : record, h.flags)
        return false
    }
}
