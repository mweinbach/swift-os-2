public struct VolumeReply {
    public var status = VolumeError.ok
    /// Bytes placed in the output buffer.
    public var count = 0
    /// The output is file content rather than text.
    public var binary = false
    /// `cat` output was cut to fit the buffer.
    public var truncated = false
    public init() {}
}

/// Text commands over a namespace, for a serial console.
///
///     ls [PATH [FROM]]        stat PATH          cat PATH
///     read PATH OFFSET LEN    sum PATH           df [PATH]
///     write PATH OFFSET LEN [CRC]                put PATH LEN [CRC]
///     append PATH LEN [CRC]   mkdir PATH         rm PATH
///     mv FROM TO              truncate PATH LEN  sync
///     cd PATH                 pwd                help
///     store PATH TEXT         (saves TEXT as one line)
///
/// A command is one line ending in "\n". `write`, `put`, and `append` are
/// followed at once by exactly LEN raw bytes. CRC, when given, is the
/// CRC-32 of those bytes in hex. Numbers are decimal or 0x hex. Paths
/// with spaces go in double quotes.
///
/// The reply is the bytes left in the output buffer; the transport
/// delimits it, as the kernel console does with "SWK1 LENGTH\n". Failure
/// gives the line "error NAME". Changes answer "ok" or "ok COUNT". `read`
/// and `cat` answer with the file's raw bytes. `read` refuses a LEN that
/// does not fit the buffer. `ls` ends with "more FROM" when entries remain.
///
/// With `statusLines` set, every successful reply starts with the line
/// "ok LENGTH", where LENGTH counts the bytes after that line, so a host
/// can always tell data from an error.
public struct VolumeConsole<D: StorageDriver> {
    public let ns: VolumeNamespace<D>
    public var statusLines = false
    /// Sync the namespace after each command that changes it.
    public var autoSync = true
    let cwd: UnsafeMutableRawBufferPointer
    let args: UnsafeMutableRawBufferPointer
    let scratch: UnsafeMutableRawBufferPointer
    var cwdLength = 1

    public static var memoryBytes: Int { 16 * 1024 }

    public init?(_ ns: VolumeNamespace<D>, memory: UnsafeMutableRawBufferPointer) {
        guard memory.count >= Self.memoryBytes else { return nil }
        self.ns = ns
        cwd = Bytes.part(memory, 0, 1024)
        args = Bytes.part(memory, 1024, 4096)
        scratch = Bytes.part(memory, 5120, memory.count - 5120)
        cwd[0] = 47
    }

    public var directory: UnsafeRawBufferPointer { Bytes.frozen(cwd, cwdLength) }

    // MARK: Parsing

    struct Words {
        var line: UnsafeRawBufferPointer
        var at = 0
        var bad = false
        init(_ l: UnsafeRawBufferPointer) { line = l }

        mutating func next() -> UnsafeRawBufferPointer? {
            while at < line.count && (line[at] == 32 || line[at] == 9) { at += 1 }
            guard at < line.count else { return nil }
            if line[at] == 34 {
                let s = at + 1
                var e = s
                while e < line.count && line[e] != 34 { e += 1 }
                guard e < line.count else { bad = true; at = e; return nil }
                at = e + 1
                return Bytes.part(line, s, e - s)
            }
            let s = at
            while at < line.count && line[at] != 32 && line[at] != 9 { at += 1 }
            return Bytes.part(line, s, at - s)
        }
    }

    static func trim(_ l: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer {
        var n = l.count
        while n > 0 && (l[n - 1] == 10 || l[n - 1] == 13 || l[n - 1] == 32) { n -= 1 }
        return Bytes.part(l, 0, n)
    }

    static func number(_ t: UnsafeRawBufferPointer?, hexOnly: Bool = false) -> UInt64? {
        guard let t, t.count > 0 else { return nil }
        var i = 0, base: UInt64 = hexOnly ? 16 : 10, v: UInt64 = 0
        if t.count > 2 && t[0] == 48 && (t[1] == 120 || t[1] == 88) { i = 2; base = 16 }
        while i < t.count {
            let c = VolumeText.lower(t[i])
            let d: UInt64
            if c >= 48 && c <= 57 { d = UInt64(c - 48) } else if base == 16 && c >= 97 && c <= 102 { d = UInt64(c - 87) } else { return nil }
            let (m, o1) = v.multipliedReportingOverflow(by: base)
            let (s, o2) = m.addingReportingOverflow(d)
            guard !o1, !o2 else { return nil }
            v = s; i += 1
        }
        return v
    }

    /// Raw bytes that must follow this command line, 0 for most commands.
    public static func payloadLength(_ line: UnsafeRawBufferPointer) -> Int {
        var w = Words(trim(line))
        guard let cmd = w.next(), w.next() != nil else { return 0 }
        if Bytes.equal(cmd, "write") { guard w.next() != nil else { return 0 } }
        else if !Bytes.equal(cmd, "put") && !Bytes.equal(cmd, "append") { return 0 }
        guard let n = number(w.next()), n <= 1 << 30 else { return 0 }
        return Int(n)
    }

    func path(_ t: UnsafeRawBufferPointer?, _ slot: Int = 0) -> VolumeResult<UnsafeRawBufferPointer> {
        let base = Bytes.frozen(cwd, cwdLength)
        let out = Bytes.part(args, slot * 1024, 1024)
        switch VolumePath.normalize(t ?? base, base: base, into: out) {
        case .success(let n): return .success(Bytes.frozen(out, n))
        case .failure(let e): return .failure(e)
        }
    }

    // MARK: Running

    /// Runs one command. `payload` holds the bytes that followed the line.
    /// When a writing command omits LEN, the whole payload is used.
    public mutating func run(_ line: UnsafeRawBufferPointer, payload: UnsafeRawBufferPointer = Bytes.empty,
                             into out: UnsafeMutableRawBufferPointer) -> VolumeReply {
        var reply = VolumeReply()
        // Leave room for the longest status line, then close the gap.
        let room = statusLines ? 24 : 0
        guard out.count >= 64 else { reply.status = .bufferTooSmall; return reply }
        let body = Bytes.part(out, room, out.count - room)
        var w = TextWriter(storage: body)
        let e = execute(Self.trim(line), payload, body, &w, &reply)
        if e != .ok {
            reply = VolumeReply(); reply.status = e
            var f = TextWriter(storage: out)
            f.text("error "); f.line(e.label)
            reply.count = f.count
            return reply
        }
        if !reply.binary { reply.count = w.count; reply.truncated = w.truncated }
        if statusLines {
            var h = TextWriter(storage: Bytes.part(scratch, 0, 32))
            h.text("ok "); h.decimal(UInt64(reply.count)); h.byte(10)
            _ = Bytes.move(Bytes.frozen(body, reply.count), into: out, at: h.count)
            Bytes.copy(h.written, into: out)
            reply.count += h.count
        }
        return reply
    }

    /// Runs the command `input` has assembled.
    public mutating func run(_ input: VolumeConsoleInput<D>, into out: UnsafeMutableRawBufferPointer) -> VolumeReply {
        guard input.rejected else { return run(input.line, payload: input.payload, into: out) }
        var w = TextWriter(storage: out), r = VolumeReply()
        w.line("error too-large")
        r.status = .tooLarge; r.count = w.count
        return r
    }

    public mutating func run(_ line: StaticString, payload: UnsafeRawBufferPointer = Bytes.empty,
                             into out: UnsafeMutableRawBufferPointer) -> VolumeReply {
        run(Bytes.view(line), payload: payload, into: out)
    }

    mutating func changed(_ e: VolumeError, _ w: inout TextWriter, _ n: Int? = nil) -> VolumeError {
        guard e == .ok else { return e }
        if autoSync { let s = ns.sync(); if s != .ok { return s } }
        w.text("ok")
        if let n { w.byte(32); w.decimal(UInt64(n)) }
        w.byte(10)
        return .ok
    }

    mutating func execute(_ line: UnsafeRawBufferPointer, _ payload: UnsafeRawBufferPointer,
                          _ body: UnsafeMutableRawBufferPointer, _ w: inout TextWriter, _ reply: inout VolumeReply) -> VolumeError {
        var words = Words(line)
        guard let cmd = words.next() else { return words.bad ? .invalidArgument : .ok }
        if Bytes.equal(cmd, "store") {
            guard let a = words.next() else { return .invalidArgument }
            var i = words.at
            while i < line.count && line[i] == 32 { i += 1 }
            let t = Bytes.rest(line, from: i)
            guard t.count < scratch.count else { return .tooLarge }
            switch path(a) {
            case .failure(let e): return e
            case .success(let p):
                Bytes.copy(t, into: scratch); scratch[t.count] = 10
                return changed(ns.writeFile(p, Bytes.frozen(scratch, t.count + 1)), &w, t.count + 1)
            }
        }
        let a = words.next(), b = words.next(), c = words.next(), d = words.next()
        guard words.next() == nil, !words.bad else { return .invalidArgument }
        func cmdIs(_ s: StaticString) -> Bool { Bytes.equal(cmd, s) }

        if cmdIs("help") {
            w.line("ls [PATH [FROM]] | stat PATH | cat PATH | read PATH OFFSET LEN | sum PATH | df [PATH]")
            w.line("write PATH OFFSET LEN [CRC] | put PATH LEN [CRC] | append PATH LEN [CRC]  (LEN raw bytes follow)")
            w.line("mkdir PATH | rm PATH | mv FROM TO | truncate PATH LEN | sync | cd PATH | pwd")
            w.line("store PATH TEXT")
            return .ok
        }
        if cmdIs("pwd") { w.raw(Bytes.frozen(cwd, cwdLength)); w.byte(10); return .ok }
        if cmdIs("sync") { let e = ns.sync(); if e == .ok { w.line("ok") }; return e }
        if cmdIs("df") && a == nil {
            var cur = VolumeCursor()
            let name = Bytes.part(scratch, 0, 64)
            name[0] = 47
            while case .success(let e?) = ns.next(in: Bytes.view("/"), &cur, name: Bytes.part(name, 1, 63)) {
                let p = Bytes.frozen(name, e.nameLength + 1), r = space(p, &w)
                if r != .ok { w.raw(p); w.text(" error "); w.line(r.label) }
            }
            return .ok
        }

        let p: UnsafeRawBufferPointer
        switch path(a) { case .success(let x): p = x; case .failure(let e): return e }

        if cmdIs("ls") {
            var from: UInt64 = 0
            if b != nil { guard let f = Self.number(b) else { return .invalidArgument }; from = f }
            return list(p, from, body.count, &w)
        }
        if cmdIs("cd") {
            switch ns.stat(p) {
            case .failure(let e): return e
            case .success(let s):
                guard s.isDirectory else { return .notDirectory }
                Bytes.copy(p, into: cwd); cwdLength = p.count
                w.line("ok"); return .ok
            }
        }
        guard a != nil else { return .invalidArgument }

        if cmdIs("df") { return space(p, &w) }
        if cmdIs("stat") {
            switch ns.stat(p) {
            case .failure(let e): return e
            case .success(let s):
                w.text(s.isDirectory ? "kind=dir" : "kind=file")
                w.kv("size", s.size); w.kv("id", s.id); w.kv("mount", UInt64(s.mount))
                w.text(s.writable ? " mode=rw" : " mode=ro")
                if s.created != 0 { w.text(" created="); Self.time(s.created, &w) }
                if s.modified != 0 { w.text(" modified="); Self.time(s.modified, &w) }
                w.byte(10); return .ok
            }
        }
        if cmdIs("cat") || cmdIs("read") {
            let whole = cmdIs("cat")
            var off: UInt64 = 0, len = body.count
            if !whole {
                guard let o = Self.number(b), let n = Self.number(c) else { return .invalidArgument }
                guard n <= UInt64(body.count) else { return .bufferTooSmall }
                off = o; len = Int(n)
            }
            switch ns.open(p) {
            case .failure(let e): return e
            case .success(let h):
                defer { _ = ns.close(h) }
                switch ns.read(h, at: off, into: Bytes.part(body, 0, len)) {
                case .failure(let e): return e
                case .success(let n):
                    reply.binary = true; reply.count = n
                    if whole, let s = ns.stat(h).value { reply.truncated = s.size > UInt64(n) }
                    return .ok
                }
            }
        }
        if cmdIs("sum") { return sum(p, &w) }
        if cmdIs("mkdir") { return changed(ns.mkdir(p), &w) }
        if cmdIs("rm") { return changed(ns.remove(p), &w) }
        if cmdIs("mv") {
            guard let b else { return .invalidArgument }
            switch path(b, 1) {
            case .failure(let e): return e
            case .success(let q): return changed(ns.rename(p, to: q), &w)
            }
        }
        if cmdIs("truncate") {
            guard let n = Self.number(b) else { return .invalidArgument }
            return changed(ns.truncate(p, to: n), &w)
        }
        let isWrite = cmdIs("write")
        if isWrite || cmdIs("put") || cmdIs("append") {
            let lenWord = isWrite ? c : b, crcWord = isWrite ? d : c
            if let lenWord {
                guard let n = Self.number(lenWord), n == UInt64(payload.count) else { return .invalidArgument }
            }
            if let crcWord {
                guard let crc = Self.number(crcWord, hexOnly: true) else { return .invalidArgument }
                guard crc == UInt64(Bytes.crc32(payload)) else { return .corrupt }
            }
            if isWrite {
                guard let o = Self.number(b) else { return .invalidArgument }
                switch ns.open(p, .write | .create) {
                case .failure(let e): return e
                case .success(let h):
                    let r = ns.write(h, at: o, from: payload)
                    _ = ns.close(h)
                    return changed(r.status, &w, payload.count)
                }
            }
            return changed(cmdIs("put") ? ns.writeFile(p, payload) : ns.appendFile(p, payload), &w, payload.count)
        }
        return .unsupported
    }

    func list(_ p: UnsafeRawBufferPointer, _ from: UInt64, _ room: Int, _ w: inout TextWriter) -> VolumeError {
        var cur = VolumeCursor(position: from)
        let name = Bytes.part(scratch, 0, 768)
        while true {
            let here = cur.position
            switch ns.next(in: p, &cur, name: name) {
            case .failure(let e): return e
            case .success(nil): return .ok
            case .success(let e?):
                if w.count + e.nameLength + 64 > room {
                    guard w.count > 0 else { return .bufferTooSmall }
                    w.text("more "); w.decimal(here); w.byte(10)
                    return .ok
                }
                w.byte(e.stat.isDirectory ? 100 : 45); w.byte(32)
                w.decimal(e.stat.size); w.byte(32)
                Self.clean(Bytes.frozen(name, e.nameLength), &w); w.byte(10)
            }
        }
    }

    /// Keeps UTF-8 but hides control bytes.
    static func clean(_ t: UnsafeRawBufferPointer, _ w: inout TextWriter) {
        var i = 0
        while i < t.count { w.byte(t[i] < 0x20 || t[i] == 0x7f ? 63 : t[i]); i += 1 }
    }

    func space(_ p: UnsafeRawBufferPointer, _ w: inout TextWriter) -> VolumeError {
        switch ns.space(p) {
        case .failure(let e): return e
        case .success(let s):
            w.raw(p); w.kv("total", s.total); w.kv("free", s.free); w.kv("unit", UInt64(s.unit))
            w.line(s.writable ? " mode=rw" : " mode=ro")
            return .ok
        }
    }

    func sum(_ p: UnsafeRawBufferPointer, _ w: inout TextWriter) -> VolumeError {
        switch ns.open(p) {
        case .failure(let e): return e
        case .success(let h):
            defer { _ = ns.close(h) }
            var hash = CryptoHasher(.sha256), total: UInt64 = 0
            while true {
                switch ns.read(h, into: scratch) {
                case .failure(let e): return e
                case .success(let n):
                    if n == 0 {
                        hash.finish(Bytes.part(scratch, 0, 32))
                        w.dump(Bytes.frozen(scratch, 32)); w.byte(32); w.decimal(total); w.byte(10)
                        return .ok
                    }
                    hash.update(Bytes.frozen(scratch, n)); total += UInt64(n)
                }
            }
        }
    }

    static func time(_ t: UInt64, _ w: inout TextWriter) {
        let c = VolumeTime.civil(t)
        func two(_ v: Int, _ sep: UInt8) { w.byte(sep); w.byte(UInt8(48 + v / 10)); w.byte(UInt8(48 + v % 10)) }
        w.decimal(UInt64(c.year)); two(c.month, 45); two(c.day, 45)
        two(c.hour, 84); two(c.minute, 58); two(c.second, 58)
    }
}

/// Assembles console input from a byte stream: a line, then the raw
/// payload that line announces.
public struct VolumeConsoleInput<D: StorageDriver> {
    let lineBuffer: UnsafeMutableRawBufferPointer
    let payloadBuffer: UnsafeMutableRawBufferPointer
    var lineCount = 0, payloadCount = 0, expected = 0
    var overflow = false, ready = false, skipLF = false

    /// `memory` holds a 1 KiB line; the rest bounds one payload.
    public init?(memory: UnsafeMutableRawBufferPointer) {
        guard memory.count > 2048 else { return nil }
        lineBuffer = Bytes.part(memory, 0, 1024)
        payloadBuffer = Bytes.part(memory, 1024, memory.count - 1024)
    }

    public var maxPayload: Int { payloadBuffer.count }
    public var line: UnsafeRawBufferPointer { Bytes.frozen(lineBuffer, lineCount) }
    public var payload: UnsafeRawBufferPointer { Bytes.frozen(payloadBuffer, payloadCount) }
    /// The finished command was too long to hold and must not run.
    public var rejected: Bool { overflow }

    /// Takes one byte. True when a whole command is ready in `line` and
    /// `payload`; both stay valid until the next byte.
    public mutating func feed(_ b: UInt8) -> Bool {
        if ready { ready = false; overflow = false; lineCount = 0; payloadCount = 0; expected = 0 }
        if expected > 0 {
            if payloadCount < payloadBuffer.count { payloadBuffer[payloadCount] = b }
            payloadCount += 1
            if payloadCount == expected { ready = true; if overflow { payloadCount = 0 } }
            return ready
        }
        let skip = skipLF && b == 10
        skipLF = false
        if skip { return false }
        if b == 10 || b == 13 {
            if lineCount == 0 && !overflow { return false }
            expected = overflow ? 0 : VolumeConsole<D>.payloadLength(line)
            if expected > payloadBuffer.count { overflow = true }
            if expected == 0 { skipLF = b == 13; ready = true }
            return ready
        }
        if lineCount < lineBuffer.count { lineBuffer[lineCount] = b; lineCount += 1 } else { overflow = true }
        return false
    }

    /// Drops a partial command, as after a disconnect.
    public mutating func reset() { lineCount = 0; payloadCount = 0; expected = 0; overflow = false; ready = false; skipLF = false }
}
