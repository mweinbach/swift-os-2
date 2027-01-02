import SwiftOSDriverCore
import SwiftOSFirmware

/// The command prompt on the built-in screen and keyboard.
struct BringUpShell {
    var line: ShellLine
    var lines: ConsoleLines
    var output: UnsafeMutableRawBufferPointer
    var files: CoreFileConsole?
}

extension BringUpDrivers {
    func startShell() {
        guard let l = ShellLine(memory: bytes(ShellLine.memoryBytes)) else { return }
        var sh = BringUpShell(line: l, lines: ConsoleLines(lines: bytes(512), data: Bytes.emptyMutable), output: bytes(64 << 10))
        guard sh.output.count > 0 else { return }
        if let f = d.pointee.shared.files, var c = CoreFileConsole(f.pointee.ns, memory: bytes(CoreFileConsole.memoryBytes)) {
            if f.pointee.data { _ = c.run("cd /data", into: sh.output) }
            sh.files = c
        }
        d.pointee.shared.shell = place(sh)
    }

    /// Log text written since `mark`, a value of `logged`.
    func since(_ mark: Int) -> UnsafeRawBufferPointer {
        let log = core.host.log.written
        return Bytes.rest(log, from: max(0, log.count - (core.host.logged - mark)))
    }

    func onScreen(_ body: (inout BringUpScreen) -> Void) {
        guard var s = core.host.screen else { return }
        body(&s)
        core.host.screen = s
    }

    func greet() {
        guard let sh = d.pointee.shared.shell else { return }
        core.host.hushed = true
        var w = TextWriter(storage: sh.pointee.output)
        describeSystem(&w)
        let text = w.written
        onScreen { s in
            s.clear()
            s.write("SwiftOS is running. Type help for commands.\n\n", s.accent)
            s.write(text)
            s.newline()
        }
        prompt(sh)
    }

    func prompt(_ sh: UnsafeMutablePointer<BringUpShell>) {
        let dir = sh.pointee.files?.directory ?? Bytes.empty
        let typed = sh.pointee.line.text
        onScreen { s in
            s.write(dir, s.accent); s.write("> ", s.accent)
            s.write(typed)
            s.cursor(true)
        }
    }

    func shellKey(_ sh: UnsafeMutablePointer<BringUpShell>, _ k: InputKeystroke) {
        let e = sh.pointee.line.feed(k.key, k.character)
        guard e != .none else { return }
        onScreen { $0.cursor(false) }
        switch e {
        case .none: break
        case .added(var c):
            onScreen { s in withUnsafeBytes(of: &c) { s.write($0) }; s.cursor(true) }
        case .erased(let n):
            onScreen { s in s.erase(n); s.cursor(true) }
        case .replaced(let n):
            let t = sh.pointee.line.text
            onScreen { s in s.erase(n); s.write(t); s.cursor(true) }
        case .clearScreen:
            onScreen { $0.clear() }
            prompt(sh)
        case .submit:
            onScreen { $0.newline() }
            runShell(sh, sh.pointee.line.submitted)
            if !d.pointee.finished { prompt(sh) }
        }
    }

    func show(_ text: UnsafeRawBufferPointer) {
        guard text.count > 0 else { return }
        onScreen { s in
            var i = 0, start = 0
            // File contents may hold bytes the font cannot draw.
            while i < text.count {
                let c = text[i]
                if (c < 32 && c != 10) || c > 126 {
                    s.write(Bytes.part(text, start, i - start))
                    if c == 9 { s.write("  ") } else if c != 13 { s.write(".") }
                    start = i + 1
                }
                i += 1
            }
            s.write(Bytes.rest(text, from: start))
            if text[text.count - 1] != 10 { s.newline() }
        }
    }

    func runShell(_ sh: UnsafeMutablePointer<BringUpShell>, _ text: UnsafeRawBufferPointer) {
        guard text.count > 0 else { return }
        sh.pointee.lines.abandon()
        guard text[0] != 43 else { show(Bytes.view("unknown command; type help\n")); return }
        _ = sh.pointee.lines.feed(text)
        guard sh.pointee.lines.feed(Bytes.view("\n")).event == .line else { return }
        let l = sh.pointee.lines, out = sh.pointee.output
        allow(seconds: 60)
        var w = TextWriter(storage: out)
        func cmd(_ s: StaticString) -> Bool { Bytes.equal(l.word, s) }
        if cmd("help") {
            w.line("info                 what is running")
            w.line("disk                 internal storage")
            w.line("battery              charge and power")
            w.line("date [Y-M-D H:M]     show or set the clock (UTC)")
            w.line("log [N]              last N lines of the kernel log")
            w.line("net | ping A.B.C.D | dns NAME")
            w.line("ls [PATH] | cd PATH | pwd | cat PATH | stat PATH | df | sum PATH")
            w.line("store PATH TEXT      save one line of text in a file")
            w.line("mkdir PATH | rm PATH | mv FROM TO | sync")
            w.line("gpu [test | demo]    GPU checks and a Vulkan demo")
            w.line("clear                clear the screen (or Ctrl-L)")
            w.line("reboot | poweroff")
            w.line("link                 restart into the USB development link")
            show(w.written)
        } else if cmd("clear") {
            onScreen { $0.clear() }
        } else if cmd("log") {
            let rows = core.host.screen?.rows ?? 30
            let n = Int(min(InstallRecord.number(l.rest) ?? UInt64(max(rows - 4, 4)), 2000))
            let log = core.host.log.written
            show(Bytes.rest(log, from: ShellLine.tail(log, lines: max(n, 1))))
        } else if cmd("status") {
            describeSystem(&w); show(w.written)
        } else if cmd("reboot") {
            show(Bytes.view("Restarting...\n")); _ = depart(.reset)
        } else if cmd("poweroff") || cmd("shutdown") {
            show(Bytes.view("Shutting down...\n")); _ = depart(.off)
        } else {
            let mark = core.host.logged
            if networkCommand(l) || gpuCommand(l) { show(since(mark)) }
            else if let n = systemCommand(l, into: out, remote: false) { show(Bytes.frozen(out, n)) }
            else if sh.pointee.files != nil && isFileCommand(l.word) {
                let r = sh.pointee.files!.run(l.text, into: Bytes.part(out, 0, 16 << 10))
                show(Bytes.frozen(out, r.count))
                if r.truncated { show(Bytes.view("(cut short)\n")) }
            } else { show(Bytes.view("unknown command; type help\n")) }
        }
    }

    func isFileCommand(_ word: UnsafeRawBufferPointer) -> Bool {
        let known = Bytes.view("ls stat cat read sum df mkdir rm mv truncate sync cd pwd store ")
        var i = 0, s = 0
        while i < known.count {
            if known[i] == 32 { if Bytes.equal(word, Bytes.part(known, s, i - s)) { return true }; s = i + 1 }
            i += 1
        }
        return false
    }

    // MARK: Commands shared with the USB console

    func systemCommand(_ l: ConsoleLines, into out: UnsafeMutableRawBufferPointer, remote: Bool) -> Int? {
        var w = TextWriter(storage: out)
        func cmd(_ s: StaticString) -> Bool { Bytes.equal(l.word, s) }
        if cmd("info") { describeSystem(&w) }
        else if cmd("disk") { describeDisk(&w) }
        else if cmd("battery") {
            if let p = d.pointee.shared.ports, let i = p.pointee.ucsi.transport.info(), let r = p.pointee.ucsi.transport.reading() {
                w.text("battery"); describeBattery(i, r, &w); w.byte(10)
            } else { w.line("no battery") }
        } else if cmd("date") {
            if l.rest.count > 0 {
                guard let t = VolumeTime.parse(l.rest), setClock(t) else {
                    w.line("usage: date 2027-01-01 12:00 (UTC)"); return w.count
                }
                if let s = d.pointee.shared.installation, s.pointee.record.boot == core.host.plan.boot {
                    record(s, s.pointee.record.state)
                }
            }
            let t = wallClock()
            if t == 0 { w.line("clock not set") } else { VolumeTime.write(t, to: &w); w.byte(10) }
        } else if cmd("link") {
            if depart(.reset, link: true) { w.line(remote ? "ok" : "Restarting into the USB link...") }
            else { w.line("error: cannot ask for the link") }
        } else if cmd("type") && remote {
            // Feeds the local shell as if the text had been typed.
            guard let sh = d.pointee.shared.shell else { w.line("error: no shell"); return w.count }
            var i = 0
            while i < l.rest.count {
                shellKey(sh, .synthetic(.character, l.rest[i]))
                i += 1
            }
            shellKey(sh, .synthetic(.enter))
            w.line("ok")
        } else if cmd("screen") && remote {
            if Bytes.equal(l.rest, "gpu") {
                guard let n = frameSnapshot(into: out), n > 0 else { w.line("error: no GPU frame; run gpu demo"); return w.count }
                return n
            }
            guard let s = core.host.screen else { w.line("error: no screen"); return w.count }
            return s.snapshot(into: out)
        } else { return nil }
        return w.count
    }

    func size(_ bytes: UInt64, _ w: inout TextWriter) {
        if bytes >= 10 << 30 { w.decimal(bytes >> 30); w.text(" GiB") }
        else if bytes >= 1 << 30 { w.decimal(bytes >> 30); w.byte(46); w.decimal((bytes & ((1 << 30) - 1)) * 10 >> 30); w.text(" GiB") }
        else { w.decimal(bytes >> 20); w.text(" MiB") }
    }

    func describeSystem(_ w: inout TextWriter) {
        let plan = core.host.plan, up = now() / 1_000_000
        w.text("system   ")
        if plan.installed { w.text("installed, boot "); w.decimal(plan.boot) } else { w.text("temporary") }
        if plan.trial { w.text(" (trial)") }
        if let s = d.pointee.shared.installation { w.text(", "); w.text(s.pointee.healthy ? "healthy" : "unhealthy") }
        w.text(", up "); w.decimal(up / 3600); w.text("h "); w.decimal(up / 60 % 60); w.text("m "); w.decimal(up % 60); w.line("s")
        if plan.token.count > 0 { w.text("build    "); w.sanitized(plan.token); w.byte(10) }
        w.text("memory   "); size(core.s.pointee.memory.free, &w); w.text(" free, "); w.decimal(UInt64(core.s.pointee.cpuCount)); w.line(" CPUs")
        let t = wallClock()
        if t != 0 { w.text("time     "); VolumeTime.write(t, to: &w); w.byte(10) }
        w.text("storage  ")
        if let f = d.pointee.shared.files, f.pointee.data, let sp = f.pointee.ns.space("/data").value {
            w.text("/data "); size(sp.free, &w); w.text(" free of "); size(sp.total, &w)
            w.line(sp.writable ? "" : " (read-only)")
        } else { w.line("no /data") }
        w.text("network  ")
        if let n = d.pointee.shared.network, !n.pointee.down, let c = n.pointee.configuration {
            DHCPProbe.write(c.address.rawValue, &w); w.byte(10)
        } else { w.line("offline") }
        if let v = d.pointee.shared.vulkan {
            w.text("gpu      Adreno X2-85, Vulkan checks "); w.decimal(UInt64(v.pointee.passed)); w.byte(47)
            w.decimal(UInt64(v.pointee.ran)); w.line(" passed")
        }
        if let p = d.pointee.shared.ports, let i = p.pointee.ucsi.transport.info(), let r = p.pointee.ucsi.transport.reading() {
            w.text("battery  ")
            if let pc = r.percent(i) { w.decimal(UInt64(pc)); w.text("% ") }
            w.line(r.charging ? "charging" : r.external ? "on external power" : "discharging")
        }
        w.text("usb      ")
        if let c = d.pointee.shared.console, c.pointee.gadget.isConfigured { w.line("development console connected") }
        else { w.line("no development console") }
        w.text("drivers  "); w.decimal(UInt64(d.pointee.started)); w.text(" up, "); w.decimal(UInt64(d.pointee.failed)); w.line(" down")
    }

    func describeDisk(_ w: inout TextWriter) {
        guard let s = d.pointee.shared.installation else { w.line("no installed disk"); return }
        let k = s.pointee.drive, l = s.pointee.layout, g = k.pointee.disk.geometry, bs = UInt64(g.blockBytes)
        w.text("disk     "); w.name(k.pointee.disk.model); w.text(", "); size(g.bytes, &w); w.byte(10)
        if let h = k.pointee.disk.health() {
            w.text("health   "); w.signed(Int64(h.milliC / 1000)); w.text("C, wear "); w.decimal(UInt64(h.wearPercent))
            w.text("%, media errors "); w.decimal(h.mediaErrors); w.line(h.critical ? ", CRITICAL" : "")
        }
        func part(_ name: StaticString, _ x: StorageExtent, _ note: StaticString) {
            guard !x.isEmpty else { return }
            w.text(name); size(x.blocks * bs, &w); w.text(" at block "); w.decimal(x.start); w.line(note)
        }
        part("system   ", l.system, " (read-only)")
        part("control  ", l.control, "")
        part("data     ", l.data, s.pointee.writable ? "" : " (read-only)")
        part("reserve  ", l.reserve, " (unused)")
        w.text("root     "); l.root.write(&w); w.byte(10)
        let r = s.pointee.record
        w.text("record   boot "); w.decimal(r.boot); w.byte(32); w.text(r.state.label)
        w.text(", sequence "); w.decimal(r.sequence); w.byte(10)
        if s.pointee.recovered { w.line("note     /data was not shut down cleanly and has been recovered") }
    }
}
