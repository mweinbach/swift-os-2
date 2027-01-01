import SwiftOSBootCore
import SwiftOSDriverCore

// linkd serves the SwiftOS link protocol inside the live Linux system.
// It owns framing, authentication, DHCP, discovery, register access, and
// kexec. Every other command runs `/etc/link.sh COMMAND ARGUMENTS AFTER`
// with the payload on stdin and the reply on stdout. A command that must
// act after its reply is sent writes an action name to the AFTER file.
//
//   linkd net INTERFACE A.B.C.D     TCP, discovery, DHCP, and fastboot
//   linkd tty DEVICE                one serial port
//   linkd peek ADDRESS [COUNT]      print 32-bit registers
//   linkd poke ADDRESS VALUE        write one 32-bit register
//   linkd dump ADDRESS LENGTH       copy physical memory to stdout
//   linkd kexec IMAGE INITRD|- ARGS load a kernel
//   linkd jump                      start the loaded kernel

// Layout of the working memory.
let memSize = 0x80000
struct Mem {
    let base: Int
    var line: Int { base }                 // 8 KiB
    var key: Int { base + 0x2000 }
    var challenge: Int { base + 0x2400 }
    var scratch: Int { base + 0x2800 }
    var strings: Int { base + 0x4000 }     // 16 KiB
    var argv: Int { base + 0x8000 }
    var sock: Int { base + 0x9000 }
    var input: Int { base + 0xa000 }       // 8 KiB
    var out: Int { base + 0x10000 }        // 64 KiB
    var buffer: Int { base + 0x20000 }     // 64 KiB
    var big: Int { base + 0x30000 }        // 320 KiB
}

func writer(_ m: Mem) -> TextWriter { TextWriter(storage: area(m.out, 65536)) }

// ------------------------------------------------------------ registers

/// Maps physical memory and calls `body` with the mapped address.
func withPhysical(_ address: UInt64, _ length: UInt64, write: Bool, _ body: (Int) -> Void) -> Bool {
    guard length > 0, address < 1 << 52, length <= 1 << 32 else { return false }
    let fd = Sys.open(cstr("/dev/mem"), (write ? Sys.readWrite : Sys.readOnly) | Sys.synchronous)
    guard fd >= 0 else { return false }
    defer { Sys.close(fd) }
    let page = address & ~0xfff, skew = address - page
    let span = Int((skew + length + 0xfff) & ~0xfff)
    let a = call(222, 0, span, write ? 3 : 1, 1, fd, Int(page))
    guard a > 0 || a < -4096 else { return false }
    body(a + Int(skew))
    call(215, a, span)
    return true
}

/// Runs `body` in a child so that a bus fault only fails the request.
func guarded(_ body: () -> Bool) -> Bool {
    let pid = Sys.fork()
    if pid == 0 { Sys.exit(body() ? 0 : 1) }
    return pid > 0 && Sys.wait(pid) == 0
}

func peek(_ m: Mem, _ address: UInt64, _ count: UInt64, _ fd: Int) -> Bool {
    guard address & 3 == 0, count > 0, count <= 16384 else { return false }
    return guarded {
        withPhysical(address, count * 4, write: false) { a in
            var w = writer(m)
            var i = 0
            while i < Int(count) {
                w.hex(address + UInt64(i * 4), digits: 8); w.byte(32)
                w.hex(UInt64(read32(a + i * 4)), digits: 8); w.byte(10)
                if w.count > 60000 { Sys.write(fd, w.written); w = writer(m) }
                i += 1
            }
            Sys.write(fd, w.written)
        }
    }
}

func poke(_ address: UInt64, _ value: UInt64) -> Bool {
    guard address & 3 == 0, value <= 0xffff_ffff else { return false }
    return guarded { withPhysical(address, 4, write: true) { write32($0, UInt32(value)) } }
}

func dump(_ m: Mem, _ address: UInt64, _ length: UInt64, _ fd: Int) -> Bool {
    guard address & 3 == 0, length & 3 == 0, length > 0, length <= 64 << 20 else { return false }
    return guarded {
        withPhysical(address, length, write: false) { a in
            var done = 0
            while done < Int(length) {
                let n = min(Int(length) - done, 65536)
                var i = 0
                while i < n {
                    ptr(m.buffer + i).storeBytes(of: read32(a + done + i), as: UInt32.self)
                    i += 4
                }
                if !Sys.write(fd, m.buffer, n) { return }
                done += n
            }
        }
    }
}

// ---------------------------------------------------------------- kexec

func kexec(_ image: Int, _ initrd: Int, _ args: Int) -> Int {
    let k = Sys.open(image, Sys.readOnly)
    guard k >= 0 else { return 1 }
    var i = -1, flags = 4 // KEXEC_FILE_NO_INITRAMFS
    if !Bytes.equal(cString(initrd), "-") {
        i = Sys.open(initrd, Sys.readOnly)
        guard i >= 0 else { return 1 }
        flags = 0
    }
    let r = call(294, k, i, cString(args).count + 1, args, flags)
    if r < 0 {
        var w = TextWriter(storage: area(Sys.map(4096), 64))
        w.text("kexec_file_load failed with errno "); w.decimal(UInt64(-r)); w.byte(10)
        Sys.write(2, w.written)
        return 1
    }
    return 0
}

// --------------------------------------------------------------- policy

/// Runs the policy script. Returns its exit status.
func policy(_ m: Mem, _ command: BootBytes, _ args: BootBytes, input: Int, output: Int, after: BootBytes) -> Int {
    var s = Strings(base: m.strings, limit: 0x4000)
    let v = UnsafeMutablePointer<Int>(bitPattern: m.argv)!
    v[0] = cstr("sh")
    v[1] = cstr("/etc/link.sh")
    v[2] = s.add(command)
    v[3] = s.add(args)
    v[4] = s.add(after)
    v[5] = 0
    v[8] = cstr("PATH=/bin:/sbin")
    v[9] = cstr("HOME=/tmp")
    v[10] = 0
    let pid = Sys.fork()
    if pid == 0 {
        Sys.restore(13)
        let null = Sys.open(cstr("/dev/null"), Sys.readWrite)
        call(24, input >= 0 ? input : null, 0, 0)
        call(24, output >= 0 ? output : null, 1, 0)
        call(24, output >= 0 ? output : null, 2, 0)
        call(221, cstr("/bin/sh"), m.argv, m.argv + 64)
        Sys.exit(127)
    }
    return pid > 0 ? Sys.wait(pid) : 127
}

// ----------------------------------------------------------- connection

struct Session {
    let m: Mem
    let fd: Int
    let serial: Bool
    var keyCount = 0
    var authenticated = false
    var failures = 0
    var have = 0, at = 0
    var line: LinkLine

    init(_ m: Mem, _ fd: Int, serial: Bool) {
        self.m = m; self.fd = fd; self.serial = serial
        line = LinkLine(storage: area(m.line, LinkProtocol.maximumLine + 64))
        let n = Sys.slurp(cstr("/run/link/key"), m.key, 256)
        let k = BootText.trim(view(m.key, n))
        keyCount = k.count
        if k.count > 0 { Bytes.copy(k, into: area(m.key, 256)) }
        newChallenge()
    }

    func newChallenge() {
        call(278, m.scratch, 16, 0)
        var w = TextWriter(storage: area(m.challenge, 64))
        var i = 0
        while i < 16 { w.hexDigits(UInt64(view(m.scratch, 16)[i]), digits: 2); i += 1 }
    }

    mutating func check(_ response: BootBytes) -> Bool {
        let good = failures < 8 && LinkAuth.verify(key: view(m.key, keyCount), challenge: view(m.challenge, 32),
                                                   response: response, scratch: area(m.scratch, 1024))
        newChallenge()
        authenticated = good
        if good {
            Sys.put(cstr("/run/link/seen"), Bytes.view("1\n"))
        } else {
            failures += 1
            Sys.sleep(ms: 500)
        }
        return good
    }

    /// Fills the input buffer. Returns false on end of stream or timeout.
    mutating func fill(ms: Int) -> Bool {
        guard Sys.readable(fd, ms: ms) else { return false }
        let r = Sys.read(fd, m.input, 8192)
        guard r > 0 else { return false }
        have = r; at = 0
        return true
    }

    mutating func byte(ms: Int) -> UInt8? {
        if at == have && !fill(ms: ms) { return nil }
        at += 1
        return ptr(m.input + at - 1).load(as: UInt8.self)
    }

    /// Moves `n` input bytes to `to`, or drops them when `to` is negative.
    mutating func receive(_ n: Int, _ to: Int) -> Bool {
        var left = n
        while left > 0 {
            if at == have && !fill(ms: 30000) { return false }
            let k = min(left, have - at)
            if to >= 0 && !Sys.write(to, m.input + at, k) { return false }
            at += k; left -= k
        }
        return true
    }

    mutating func receive(_ n: Int, into a: Int) -> Bool {
        var i = 0
        while i < n {
            guard let b = byte(ms: 30000) else { return false }
            ptr(a + i).storeBytes(of: b, as: UInt8.self)
            i += 1
        }
        return true
    }

    func reply(_ framed: Bool, _ ok: Bool, _ body: BootBytes) {
        var w = TextWriter(storage: area(m.scratch, 64))
        if framed { w.linkHeader(ok: ok, length: body.count) } else if !ok { w.text("error: ") }
        Sys.write(fd, w.written)
        Sys.write(fd, body)
        if !framed {
            if body.count == 0 || body[body.count - 1] != 10 { Sys.write(fd, "\n") }
            Sys.write(fd, "swiftos> ")
        }
    }

    func reply(_ framed: Bool, _ ok: Bool, _ text: StaticString) { reply(framed, ok, Bytes.view(text)) }

    func reply(_ framed: Bool, _ ok: Bool, file: Int) {
        let n = Sys.size(file)
        var w = TextWriter(storage: area(m.scratch, 64))
        if framed { w.linkHeader(ok: ok, length: n) } else if !ok { w.text("error: ") }
        Sys.write(fd, w.written)
        _ = Sys.pump(file, fd, n, m.buffer)
        if !framed {
            var last: UInt8 = 0
            if n > 0 { _ = withUnsafeMutableBytes(of: &last) { call(67, file, addr($0.baseAddress), 1, n - 1) } }
            if last != 10 { Sys.write(fd, "\n") }
            Sys.write(fd, "swiftos> ")
        }
    }

    func afterPath() -> BootBytes {
        var w = TextWriter(storage: area(m.scratch + 0x1000, 64))
        w.text("/run/link/after."); w.decimal(UInt64(Sys.pid())); w.byte(0)
        return BootText.sub(w.written, 0, w.count - 1)
    }

    func runAfter() {
        let p = addr(afterPath().baseAddress)
        let n = Sys.slurp(p, m.scratch + 0x1100, 255)
        guard n >= 0 else { return }
        Sys.unlink(p)
        Sys.sleep(ms: 300)
        _ = policy(m, Bytes.view("after"), BootText.trim(view(m.scratch + 0x1100, n)), input: -1, output: -1,
                   after: BootText.empty)
    }

    mutating func serve() {
        while true {
            guard let b = byte(ms: serial || authenticated ? -1 : 60000) else { return }
            let typed = serial && (line.count > 0 ? view(m.line, 1)[0] != 83 : b != 83)
            if typed {
                if b == 8 || b == 127 { if line.count > 0 { Sys.write(fd, "\u{8} \u{8}") } }
                else if b >= 0x20 && b < 0x7f { ptr(m.scratch).storeBytes(of: b, as: UInt8.self); Sys.write(fd, m.scratch, 1) }
            }
            let empty = line.count == 0
            if b == 13 && empty && serial { Sys.write(fd, "\r\nswiftos> "); continue }
            guard line.push(b) else { continue }
            defer { line.reset() }
            if typed { Sys.write(fd, "\r\n") }
            if BootText.trim(line.bytes).count == 0 { continue }
            guard !line.overflow, let r = LinkRequest(line.bytes) else {
                if !serial { reply(true, false, "malformed request"); return }
                reply(false, false, "malformed request")
                continue
            }
            if !handle(r) { return }
        }
    }

    /// Returns false when the connection should close.
    mutating func handle(_ r: LinkRequest) -> Bool {
        if r.is("hello") {
            // A new client on a serial port starts over.
            authenticated = false
            newChallenge()
            var w = writer(m)
            w.text("swiftos-link 1 linux "); w.raw(view(m.challenge, 32)); w.byte(10)
            reply(r.framed, true, w.written)
            return true
        }
        if r.is("ping") { reply(r.framed, true, "pong\n"); return true }
        if r.is("auth") {
            if check(r.arguments) { reply(r.framed, true, "authenticated\n") } else { reply(r.framed, false, "wrong key") }
            return serial || failures < 8
        }
        if !authenticated && !r.isPublic {
            if r.length > 0 {
                if !serial { reply(r.framed, false, "authenticate first"); return false }
                if !receive(r.length, -1) { return false }
            }
            reply(r.framed, false, "authenticate first")
            return true
        }
        if authenticated { Sys.put(cstr("/run/link/seen"), Bytes.view("1\n")) }

        let input = r.length > 0 ? Sys.scratch() : -1
        let output = Sys.scratch()
        defer { Sys.close(input); Sys.close(output) }
        guard output >= 0, r.length == 0 || input >= 0 else { reply(r.framed, false, "no scratch space"); return false }
        if r.length > 0 {
            guard receive(r.length, input) else { return false }
            call(62, input, 0, 0)
        }

        let (a1, rest) = BootText.word(r.arguments)
        let a2 = BootText.word(rest).head
        let n1 = BootText.number(a1), n2 = a2.count == 0 ? 1 : BootText.number(a2)
        if r.is("peek") || r.is("regs") {
            guard let n1, let n2 else { reply(r.framed, false, "usage: peek ADDRESS [COUNT]"); return true }
            if peek(m, n1, n2, output) { reply(r.framed, true, file: output) }
            else { reply(r.framed, false, "cannot read registers there") }
            return true
        }
        if r.is("read") {
            guard let n1, let n2, a2.count > 0 else { reply(r.framed, false, "usage: read ADDRESS LENGTH"); return true }
            if dump(m, n1, n2, output) { reply(r.framed, true, file: output) }
            else { reply(r.framed, false, "cannot read that range (aligned, up to 64 MiB, outside kernel RAM)") }
            return true
        }
        if r.is("poke") {
            guard let n1, let n2, a2.count > 0 else { reply(r.framed, false, "usage: poke ADDRESS VALUE"); return true }
            guard Sys.exists(cstr("/run/link/poke")) else {
                reply(r.framed, false, "register writes are off; add 'poke on' to SWIFTOS/BOOT/LINK.CFG"); return true
            }
            if poke(n1, n2) { reply(r.framed, true, "written\n") } else { reply(r.framed, false, "cannot write there") }
            return true
        }
        if r.is("after") || Bytes.hasPrefix(r.command, "_") { reply(r.framed, false, "unknown command"); return true }

        let status = policy(m, r.command, r.arguments, input: input, output: output, after: afterPath())
        reply(r.framed, status == 0, file: output)
        runAfter()
        return true
    }

    // MARK: Fastboot over TCP

    func frame(_ kind: StaticString, _ body: BootBytes) {
        var w = TextWriter(storage: area(m.out + 0x8000, 512))
        w.text("........"); w.text(kind); w.raw(BootText.sub(body, 0, min(body.count, 252)))
        Bytes.putBE(UInt64(w.count - 8), width: 8, into: area(m.out + 0x8000, 8), at: 0)
        Sys.write(fd, w.written)
    }

    mutating func serveFastboot() {
        guard receive(4, into: m.line), Bytes.equal(view(m.line, 4), "FB01") else { return }
        Sys.write(fd, "FB01")
        var pending = 0
        while true {
            guard receive(8, into: m.line) else { return }
            let n = Int(min(Bytes.be64(view(m.line, 8), 0) ?? 0, 1 << 40))
            guard n > 0 else { return }
            if pending > 0 {
                guard n <= pending, receive(n, downloadFD) else { return }
                pending -= n
                if pending == 0 {
                    call(62, downloadFD, 0, 0)
                    let out = Sys.scratch()
                    let status = policy(m, Bytes.view("_fb-download"), BootText.empty, input: downloadFD, output: out,
                                        after: afterPath())
                    Sys.close(downloadFD); downloadFD = -1
                    finishFastboot(status, out, info: true)
                    Sys.close(out)
                }
                continue
            }
            guard n <= 4096, receive(n, into: m.line) else { return }
            let c = view(m.line, n)
            guard BootText.isPrintable(c) else { frame("FAIL", Bytes.view("bad command")); continue }

            if Bytes.equal(c, "getvar:challenge") { frame("OKAY", view(m.challenge, 32)); continue }
            if Bytes.hasPrefix(c, "oem auth ") {
                if check(BootText.sub(c, 9, n)) { frame("OKAY", BootText.empty) } else { frame("FAIL", Bytes.view("wrong key")) }
                continue
            }
            if !authenticated && !Sys.exists(cstr("/run/link/fastboot")) {
                if Bytes.equal(c, "getvar:version") { frame("OKAY", Bytes.view("0.4")); continue }
                frame("FAIL", Bytes.view("locked: run 'swiftos_link.py fastboot on' or add 'fastboot on' to LINK.CFG"))
                continue
            }
            Sys.put(cstr("/run/link/seen"), Bytes.view("1\n"))
            if Bytes.hasPrefix(c, "download:") {
                var size = 0
                var i = 9
                var ok = n > 9 && n <= 17
                while ok && i < n {
                    if let d = BootText.digit(c[i]) { size = size << 4 | Int(d) } else { ok = false }
                    i += 1
                }
                guard ok, size > 0, size <= 512 << 20 else { frame("FAIL", Bytes.view("bad size")); continue }
                downloadFD = Sys.scratch()
                guard downloadFD >= 0 else { frame("FAIL", Bytes.view("no scratch space")); continue }
                pending = size
                var w = writer(m)
                w.hexDigits(UInt64(size), digits: 8)
                frame("DATA", w.written)
                continue
            }
            let out = Sys.scratch()
            let status = policy(m, Bytes.view("_fb"), c, input: -1, output: out, after: afterPath())
            finishFastboot(status, out, info: !Bytes.hasPrefix(c, "getvar:") || Bytes.equal(c, "getvar:all"))
            Sys.close(out)
            runAfter()
        }
    }

    var downloadFD = -1

    /// The last output line is the result; earlier lines are information.
    func finishFastboot(_ status: Int, _ out: Int, info: Bool) {
        let n = min(Sys.size(out), 65536)
        let got = max(Sys.read(out, m.big, n), 0)
        let text = BootText.trim(view(m.big, got))
        var start = 0, last = 0
        while start < text.count {
            var end = start
            while end < text.count && text[end] != 10 { end += 1 }
            if end >= text.count { last = start; break }
            frame("INFO", BootText.sub(text, start, end))
            start = end + 1
        }
        let tail = BootText.sub(text, last, text.count)
        if status != 0 { frame("FAIL", tail) }
        else if info { if tail.count > 0 { frame("INFO", tail) }; frame("OKAY", BootText.empty) }
        else { frame("OKAY", tail) }
    }
}

// -------------------------------------------------------------- network

func parseIPv4(_ b: BootBytes) -> UInt32? {
    var v: UInt32 = 0, parts = 0, start = 0, i = 0
    while i <= b.count {
        if i == b.count || b[i] == 46 {
            guard let n = BootText.number(BootText.sub(b, start, i)), n < 256 else { return nil }
            v = v << 8 | UInt32(n); parts += 1; start = i + 1
        }
        i += 1
    }
    return parts == 4 ? v : nil
}

func option(_ fd: Int, _ level: Int, _ name: Int, _ value: Int32) {
    var v = value
    _ = withUnsafeMutableBytes(of: &v) { call(208, fd, level, name, addr($0.baseAddress), 4) }
}

/// A socket bound to one interface. `v6` sockets accept IPv4 as well.
func listener(_ m: Mem, _ device: Int, port: UInt16, stream: Bool, v6: Bool) -> Int {
    let fd = call(198, v6 ? 10 : 2, (stream ? 1 : 2) | Sys.closeOnExec, 0)
    guard fd >= 0 else { return -1 }
    option(fd, 1, 2, 1) // SO_REUSEADDR
    call(208, fd, 1, 25, device, cString(device).count + 1) // SO_BINDTODEVICE
    if v6 { option(fd, 41, 26, 0) } // IPV6_V6ONLY off
    let s = area(m.sock, 32)
    Bytes.wipe(s)
    s[0] = v6 ? 10 : 2
    Bytes.putBE(UInt64(port), width: 2, into: s, at: 2)
    guard call(200, fd, m.sock, v6 ? 28 : 16) == 0, !stream || call(201, fd, 8) == 0 else { Sys.close(fd); return -1 }
    return fd
}

func serveNetwork(_ m: Mem, _ device: Int, _ address: UInt32) -> Int {
    let tcp = listener(m, device, port: LinkProtocol.tcpPort, stream: true, v6: true)
    let udp = listener(m, device, port: LinkProtocol.discoveryPort, stream: false, v6: true)
    let dhcp = listener(m, device, port: 67, stream: false, v6: false)
    let fb = listener(m, device, port: LinkProtocol.fastbootPort, stream: true, v6: true)
    guard tcp >= 0 else { Sys.write(2, "linkd: cannot listen\n"); return 1 }
    option(dhcp, 1, 6, 1) // SO_BROADCAST
    let polls = UnsafeMutablePointer<UInt64>(bitPattern: m.sock + 0x100)!
    func slot(_ i: Int, _ fd: Int) { polls[i] = UInt64(UInt32(truncatingIfNeeded: fd)) | 1 << 32 }
    func ready(_ i: Int) -> Bool { polls[i] >> 48 != 0 }
    while true {
        Sys.reap()
        slot(0, tcp); slot(1, fb); slot(2, udp); slot(3, dhcp)
        var t = (5, 0)
        let r = withUnsafeMutableBytes(of: &t) { call(73, addr(polls), 4, addr($0.baseAddress), 0, 8) }
        if r <= 0 { continue }
        var i = 0
        while i < 2 {
            if ready(i) {
                let c = call(242, i == 0 ? tcp : fb, 0, 0, Sys.closeOnExec)
                if c >= 0 {
                    let pid = Sys.fork()
                    if pid == 0 {
                        Sys.close(tcp); Sys.close(fb); Sys.close(udp); Sys.close(dhcp)
                        option(c, 1, 9, 1) // SO_KEEPALIVE
                        option(c, 6, 4, 20); option(c, 6, 5, 5); option(c, 6, 6, 4)
                        var s = Session(m, c, serial: false)
                        if i == 0 { s.serve() } else { s.serveFastboot() }
                        Sys.exit(0)
                    }
                    Sys.close(c)
                }
            }
            i += 1
        }
        if ready(2) {
            var len: Int32 = 64
            let n = withUnsafeMutableBytes(of: &len) { call(207, udp, m.buffer, 512, 0, m.sock + 0x200, addr($0.baseAddress)) }
            if n > 0 && Bytes.hasPrefix(view(m.buffer, n), LinkProtocol.discoveryQuery) {
                var w = writer(m)
                w.text(LinkProtocol.discoveryReply); w.text(" swiftos-link 1 linux "); w.decimal(UInt64(LinkProtocol.tcpPort))
                let k = Sys.slurp(cstr("/run/link/name"), m.scratch, 64)
                if k > 0 { w.byte(32); w.sanitized(BootText.trim(view(m.scratch, k))) }
                w.byte(10)
                call(206, udp, m.out, w.count, 0, m.sock + 0x200, Int(len))
            }
        }
        if ready(3) {
            let n = call(207, dhcp, m.buffer, 1500, 0, 0, 0)
            if n > 0 {
                let k = LinkDHCP.reply(to: view(m.buffer, n), server: address, into: area(m.out, 1024))
                if k > 0 {
                    let s = area(m.sock, 32)
                    Bytes.wipe(s)
                    s[0] = 2
                    Bytes.putBE(68, width: 2, into: s, at: 2)
                    Bytes.putBE(0xffff_ffff, width: 4, into: s, at: 4)
                    call(206, dhcp, m.out, k, 0, m.sock, 16)
                }
            }
        }
    }
}

func serveTTY(_ m: Mem, _ device: Int) -> Int {
    let fd = Sys.open(device, Sys.readWrite | Sys.noTTY)
    guard fd >= 0 else { return 1 }
    let t = UnsafeMutablePointer<UInt32>(bitPattern: m.sock)!
    if call(29, fd, 0x5401, m.sock) == 0 {
        t[0] = 0; t[1] = 0; t[3] = 0
        t[2] = (t[2] & ~0x130) | 0x8b0 // 8 bits, receiver on, ignore modem lines.
        let cc = area(m.sock + 17, 19)
        cc[5] = 0; cc[6] = 1
        call(29, fd, 0x5402, m.sock)
    }
    var s = Session(m, fd, serial: true)
    s.serve()
    return 0
}

@_cdecl("link_main")
func linkMain(_ stack: UnsafePointer<Int>) -> Int {
    let argc = stack[0]
    func arg(_ i: Int) -> Int { stack[1 + i] }
    func text(_ i: Int) -> BootBytes { i < argc ? cString(arg(i)) : BootText.empty }
    func number(_ i: Int) -> UInt64? { BootText.number(text(i)) }
    guard argc >= 2 else { return 2 }
    let m = Mem(base: Sys.map(memSize))
    let cmd = text(1)
    if Bytes.equal(cmd, "net"), argc == 4, let a = parseIPv4(text(3)) {
        Sys.ignore(13)
        return serveNetwork(m, arg(2), a)
    }
    if Bytes.equal(cmd, "tty"), argc == 3 {
        Sys.ignore(13)
        return serveTTY(m, arg(2))
    }
    if Bytes.equal(cmd, "peek"), let a = number(2) { return peek(m, a, number(3) ?? 1, 1) ? 0 : 1 }
    if Bytes.equal(cmd, "poke"), let a = number(2), let v = number(3) { return poke(a, v) ? 0 : 1 }
    if Bytes.equal(cmd, "dump"), let a = number(2), let n = number(3) { return dump(m, a, n, 1) ? 0 : 1 }
    if Bytes.equal(cmd, "kexec"), argc == 5 { return kexec(arg(2), arg(3), arg(4)) }
    if Bytes.equal(cmd, "jump") {
        call(81)
        call(142, 0xfee1_dead, 672274793, 0x4558_4543, 0)
        return 1
    }
    Sys.write(2, "usage: linkd net IF ADDR | tty DEV | peek A [N] | poke A V | dump A N | kexec IMG INITRD ARGS | jump\n")
    return 2
}
