import SwiftOSBootCore
import SwiftOSDriverCore
import SwiftOSFirmware

@_silgen_name("probe_counter") private func counter() -> UInt64
@_silgen_name("probe_counter_frequency") private func frequency() -> UInt64

extension GUID {
    static var serialIO: GUID { GUID(0xbb25cf6f, 0xf1d4, 0x11d2, 0x9a0c_0090_273f_c1fd) }
}

/// Serves the link protocol on a UEFI serial port while the boot menu waits.
/// Enabled by `serial` in MENU.CFG. Firmware's console driver is detached
/// from that port so it does not consume the traffic.
struct SerialLink {
    var io: UInt64 = 0
    var handle: EFIHandle = 0
    var memory: UInt64 = 0
    var key = BootText.empty
    var line = LinkLine(storage: UnsafeMutableRawBufferPointer(start: nil, count: 0))
    var authenticated = false
    var failures = 0
    var staged = Payload()

    var isOpen: Bool { io != 0 }

    func area(_ offset: Int, _ n: Int) -> UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: UInt(memory) + UInt(offset)), count: n)
    }
    var challenge: BootBytes { EFI.view(memory + 0x5000, 32) }
    var output: UnsafeMutableRawBufferPointer { area(0x10000, 0x70000) }

    mutating func open(_ system: EFISystem, _ volume: EFIVolume) {
        guard let k = volume.load(Bytes.view("\\SWIFTOS\\BOOT\\LINK.KEY"), system, limit: 256),
              BootText.trim(k).count >= 16, let m = system.pages(0x80000) else { return }
        var found: EFIHandle = 0
        system.forEachHandle(.serialIO) { if found == 0 { found = $0 } }
        guard found != 0 else { return }
        guard let port = system.handleProtocol(found, .serialIO) else { return }
        io = port; handle = found; memory = m; key = BootText.trim(k)
        line = LinkLine(storage: area(0, LinkProtocol.maximumLine))
        // 115200 8N1 with a 1 ms read timeout. Changing the speed can
        // reinstall the port's device path, which reattaches the console
        // driver, so that driver is detached afterwards.
        let set = EFI.function(io, 16, Fn6.self)
        if set(io, 115200, 16, 1000, 1, 8, 1) != EFI.success { _ = set(io, 115200, 0, 1000, 0, 8, 1) }
        _ = system.service(31, Fn2.self)(found, 0, 0) // DisconnectController
        newChallenge(system)
    }

    func close(_ system: EFISystem) {
        if handle != 0 { _ = system.service(30, Fn3.self)(handle, 0, 0, 1) }
    }

    func newChallenge(_ system: EFISystem) {
        let seed = area(0x6000, 64)
        Bytes.wipe(seed)
        if let rng = system.locateProtocol(.rng) {
            var source = EFIRandom(rng: rng)
            _ = source.read(into: UnsafeMutableRawBufferPointer(rebasing: seed[0..<32]))
        }
        Bytes.putLE(counter(), width: 8, into: seed, at: 32)
        Bytes.copy(BootBytes(rebasing: key[0..<min(key.count, 24)]), into: seed, at: 40)
        var w = TextWriter(storage: area(0x5000, 64))
        BootDigest.write(BootBytes(seed), to: &w)
        Bytes.wipe(seed)
    }

    func send(_ b: BootBytes) {
        var done = 0, stalls = 0
        while done < b.count && stalls < 200 {
            var n = UInt64(min(b.count - done, 4096))
            _ = withOut(&n) { EFI.function(io, 40, Fn2.self)(io, $0, EFI.address(b.baseAddress) + UInt64(done)) }
            done += Int(n)
            stalls = n == 0 ? stalls + 1 : 0
        }
    }

    func receive(_ to: UInt64, _ count: Int) -> Int {
        var n = UInt64(count)
        _ = withOut(&n) { EFI.function(io, 48, Fn2.self)(io, $0, to) }
        return Int(min(n, UInt64(count)))
    }

    func receiveAll(_ to: UInt64, _ count: Int) -> Bool {
        // Timed with the counter, because drivers round the read timeout.
        let patience = 10 * max(frequency(), 1000)
        var done = 0, deadline = counter() &+ patience
        while done < count {
            let n = receive(to + UInt64(done), min(count - done, 256))
            if n > 0 {
                done += n
                deadline = counter() &+ patience
            } else if counter() >= deadline {
                return false
            }
        }
        return true
    }

    func reply(_ framed: Bool, _ ok: Bool, _ body: BootBytes) {
        var w = TextWriter(storage: area(0x7000, 64))
        if framed { w.linkHeader(ok: ok, length: body.count) } else if !ok { w.text("error: ") }
        send(w.written)
        send(body)
        if !framed && (body.count == 0 || body[body.count - 1] != 10) { send(Bytes.view("\r\n")) }
    }
}

extension BootLoader {
    /// Handles pending serial input. Returns a target to start, or `.none`.
    mutating func serveLink(_ remaining: inout Int?) -> BootTarget {
        // Replaces the menu's 10 ms pause. A UART FIFO holds only a few
        // bytes, so the port is watched throughout and while a line arrives.
        var budget = 8192
        let ms = max(frequency() / 1000, 1)
        var deadline = counter() &+ 10 * ms
        while budget > 0 {
            budget -= 1
            guard link.receive(link.memory + 0x4000, 1) == 1 else {
                if counter() >= deadline { return .none }
                continue
            }
            deadline = counter() &+ 50 * ms
            let b = EFI.u8(link.memory + 0x4000)
            guard link.line.push(b) else { continue }
            defer { link.line.reset() }
            guard !link.line.overflow, let r = LinkRequest(link.line.bytes) else { continue }
            remaining = nil
            let t = handle(r)
            if t != .none { return t }
        }
        return .none
    }

    mutating func handle(_ r: LinkRequest) -> BootTarget {
        let l = link
        var w = TextWriter(storage: l.output)
        func ok() -> BootTarget { l.reply(r.framed, true, w.written); return .none }
        func fail(_ m: StaticString) -> BootTarget { l.reply(r.framed, false, Bytes.view(m)); return .none }

        if !r.isPublic && !l.authenticated {
            // Drain any payload so the stream stays in step.
            if r.length > 0 && r.length <= 1 << 20 { _ = l.receiveAll(l.memory + 0x10000, min(r.length, 0x70000)) }
            return fail("authenticate first")
        }
        if r.length > 0 && !r.is("put") { return fail("unexpected payload") }

        if r.is("hello") {
            w.text("swiftos-link 1 uefi "); w.raw(l.challenge); w.byte(10)
            return ok()
        }
        if r.is("ping") { w.line("pong"); return ok() }
        if r.is("help") {
            w.line("hello | auth RESPONSE | info | status | memmap | put image|initrd|dtb SHA256 | run [ARGS] | config TEXT")
            w.line("flash [a|b] | boot TARGET | once TARGET | confirm a|b | read ADDRESS LENGTH | reboot | poweroff")
            return ok()
        }
        if r.is("auth") {
            let good = l.failures < 8 && LinkAuth.verify(key: l.key, challenge: l.challenge, response: r.arguments,
                                                          scratch: l.area(0x6000, 1024))
            link.newChallenge(system)
            link.authenticated = good
            if !good { link.failures += 1; return fail("wrong key") }
            w.line("authenticated")
            return ok()
        }
        if r.is("info") || r.is("status") {
            w.line("stage: uefi")
            state.write(to: &w)
            w.text("default "); w.line(menu.preferred.name)
            w.text("live "); w.line(hasLive ? "yes" : "no")
            if hasA { w.text("a "); w.raw(BootBytes(start: labelA.baseAddress, count: labelACount)); w.byte(10) }
            if hasB { w.text("b "); w.raw(BootBytes(start: labelB.baseAddress, count: labelBCount)); w.byte(10) }
            return ok()
        }
        if r.is("memmap") {
            var i = 0
            while let m = probe.memory.map, let g = m.region(at: i) {
                w.decimal(UInt64(g.rawType)); w.byte(32); w.hex(g.range.base); w.byte(32)
                w.hex(g.range.length); w.byte(32); w.hex(g.attributes); w.byte(10)
                i += 1
            }
            return ok()
        }
        if r.is("read") {
            let (a, n) = BootText.word(r.arguments)
            guard let address = BootText.number(a), let count = BootText.number(n), count > 0, count <= 16 << 20,
                  let bytes = probe.memory.bytes(at: address, count: Int(count))
            else { return fail("not readable RAM, or longer than 16 MiB") }
            l.reply(r.framed, true, bytes)
            return .none
        }
        if r.is("put") {
            let (what, digest) = BootText.word(r.arguments)
            let kind = Bytes.equal(what, "image") ? 0 : Bytes.equal(what, "initrd") ? 1 : Bytes.equal(what, "dtb") ? 2 : 3
            guard kind < 3, r.length > 0, r.length <= 256 << 20, let a = system.pages(UInt64(r.length)) else {
                return fail("usage: put image|initrd|dtb SHA256 with a payload")
            }
            let data = EFI.view(a, r.length)
            guard l.receiveAll(a, r.length) else { system.release(data); return fail("transfer timed out") }
            guard BootDigest.matches(data, hex: digest) else { system.release(data); return fail("SHA-256 mismatch") }
            switch kind {
            case 0:
                system.release(link.staged.image); system.release(link.staged.initrd); system.release(link.staged.tree)
                link.staged = Payload(); link.staged.image = data
            case 1: system.release(link.staged.initrd); link.staged.initrd = data
            default: system.release(link.staged.tree); link.staged.tree = data
            }
            w.text("received "); w.decimal(UInt64(r.length)); w.byte(10)
            return ok()
        }
        if r.is("config") {
            // Semicolons separate SLOT.CFG lines.
            guard l.staged.image.count > 0, r.arguments.count < 3000 else { return fail("stage an image first") }
            var c = TextWriter(storage: l.area(0x8000, 4096))
            c.line("image IMAGE.BIN 0000000000000000000000000000000000000000000000000000000000000000")
            var i = 0
            while i < r.arguments.count { c.byte(r.arguments[i] == 59 ? 10 : r.arguments[i]); i += 1 }
            c.byte(10)
            guard let parsed = BootSlotConfig(c.written), !parsed.initrd.isPresent, !parsed.dtb.isPresent,
                  Bytes.equal(parsed.image.name, "IMAGE.BIN") else { return fail("invalid settings") }
            link.staged.config = parsed
            w.line("configured")
            return ok()
        }
        if r.is("run") {
            guard l.staged.image.count > 0 else { return fail("stage an image first") }
            var p = l.staged
            if r.arguments.count > 0 {
                guard r.arguments.count <= 1536 else { return fail("arguments too long") }
                p.config.args = r.arguments
            }
            guard BootImage(p.image, load: p.config.load, entryOffset: p.config.entry) != nil else {
                return fail("unsupported image")
            }
            w.line("starting")
            _ = ok()
            _ = launch(p)
            return .none
        }
        if r.is("flash") {
            guard l.staged.image.count > 0 else { return fail("stage an image first") }
            let slot = r.arguments.count == 0 ? state.active.otherSlot : BootTarget(r.arguments)
            guard slot.isSlot else { return fail("usage: flash [a|b]") }
            guard slot != state.active else { return fail("that slot is confirmed; flash the other one") }
            guard install(l.staged, slot) else { return fail("could not write the slot") }
            scanSlots()
            if state.failed == slot { state.failed = .none; persist() }
            w.text("installed in slot "); w.line(slot.name)
            return ok()
        }
        if r.is("boot") || r.is("once") {
            let t = BootTarget(r.arguments)
            guard has(t) else { return fail("that target is not available") }
            if r.is("once") {
                state.once = t
                guard persist() else { return fail("could not save boot state") }
                w.line("saved")
                return ok()
            }
            w.line("starting")
            _ = ok()
            return t
        }
        if r.is("confirm") {
            let t = BootTarget(r.arguments)
            guard t.isSlot, has(t), state.confirm(t), persist() else { return fail("no such slot") }
            w.line("confirmed")
            return ok()
        }
        if r.is("reboot") { w.line("restarting"); _ = ok(); return .reboot }
        if r.is("poweroff") { w.line("powering off"); _ = ok(); return .shutdown }
        return fail("unknown command")
    }

    /// Writes a staged payload into a slot. SLOT.CFG goes last, so an
    /// interrupted write leaves an empty slot.
    func install(_ p: Payload, _ slot: BootTarget) -> Bool {
        var dir = TextWriter(storage: pathBuffer)
        dir.text(slot == .slotA ? "\\SWIFTOS\\BOOT\\A" : "\\SWIFTOS\\BOOT\\B")
        guard volume.makeDirectory(dir.written) else { return false }
        if let old = volume.open(path(slot, "SLOT.CFG"), mode: EFIVolume.write) { _ = EFI.function(old, 24, Fn0.self)(old) }
        var c = TextWriter(storage: link.area(0x9000, 4096))
        func add(_ key: StaticString, _ name: StaticString, _ data: BootBytes) -> Bool {
            if data.count == 0 { return true }
            guard volume.write(path(slot, name), data) else { return false }
            c.text(key); c.byte(32); c.text(name); c.byte(32); BootDigest.write(data, to: &c); c.byte(10)
            return true
        }
        let cfg = p.config
        if cfg.label.count > 0 { c.text("name "); c.raw(cfg.label); c.byte(10) }
        guard add("image", "IMAGE.BIN", p.image), add("initrd", "INITRD.IMG", p.initrd), add("dtb", "BOARD.DTB", p.tree)
        else { return false }
        if cfg.args.count > 0 { c.text("args "); c.raw(cfg.args); c.byte(10) }
        if cfg.tree == .auto { c.line("tree auto") }
        if let a = cfg.load { c.text("load "); c.hex(a); c.byte(10) }
        if cfg.entry != 0 { c.text("entry "); c.hex(cfg.entry); c.byte(10) }
        if cfg.keepMMU { c.line("mmu on") }
        if cfg.returnToLink { c.line("return link") }
        return !c.truncated && volume.write(path(slot, "SLOT.CFG"), c.written)
    }
}
