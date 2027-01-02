/// Arguments of one call the DSP makes back to the host. The packed form
/// is, per buffer, a u32 length then the bytes on an 8-byte boundary when
/// nonempty; the request ends with one u32 length per output.
struct FastRPCReverseCall {
    static var limit: Int { 24 }
    var scalars: UInt32 = 0
    var request = Bytes.empty
    var reply = Bytes.emptyMutable
    var replyBytes = 0
    /// Offset and length per argument, inputs first.
    var table = UnsafeMutableBufferPointer<Int>(start: nil, count: 0)

    var method: Int { FastRPCWire.method(scalars) }
    var inputs: Int { FastRPCWire.inputs(scalars) }
    var outputs: Int { FastRPCWire.outputs(scalars) }

    /// Parses the request and sizes the reply. Returns a status.
    mutating func parse(_ sc: UInt32, _ b: UnsafeRawBufferPointer) -> Int32 {
        scalars = sc; request = b; replyBytes = 0
        let n = inputs + outputs
        guard FastRPCWire.handles(sc) == 0, n * 2 <= table.count else { return FastRPCError.badParameter }
        var o = 0
        for i in 0..<n {
            guard let raw = Bytes.le32(b, o), raw <= 0x7fff_0000 else { return FastRPCError.badParameter }
            let len = Int(raw)
            o += 4
            var at = o
            if i < inputs {
                if len > 0 { at = Bytes.alignUp(o, 8) }
                guard Bytes.fits(b.count, at: at, length: len) else { return FastRPCError.badParameter }
                o = at + len
            } else {
                at = replyBytes + 4
                if len > 0 { at = Bytes.alignUp(at, 8) }
                replyBytes = at + len
                guard replyBytes <= 0x7fff_0000 else { return FastRPCError.badSize }
            }
            table[i * 2] = at; table[i * 2 + 1] = len
        }
        return 0
    }

    mutating func bind(_ out: UnsafeMutableRawBufferPointer) {
        reply = out
        Bytes.zero(Bytes.part(out, 0, replyBytes))
        var o = 0
        for i in inputs..<(inputs + outputs) {
            Bytes.w32(UInt32(table[i * 2 + 1]), out, o)
            o = table[i * 2] + table[i * 2 + 1]
        }
    }

    func input(_ i: Int) -> UnsafeRawBufferPointer {
        i < inputs ? Bytes.part(request, table[i * 2], table[i * 2 + 1]) : Bytes.empty
    }
    func output(_ i: Int) -> UnsafeMutableRawBufferPointer {
        let k = inputs + i
        return i < outputs ? Bytes.part(reply, table[k * 2], table[k * 2 + 1]) : Bytes.emptyMutable
    }
    func u32(_ o: Int) -> UInt32 { Bytes.r32(input(0), o) }
    func int(_ o: Int) -> Int { Int(Int32(bitPattern: u32(o))) }
    func u64(_ o: Int) -> UInt64 { Bytes.r64(input(0), o) }
    func put(_ v: UInt32, _ o: Int = 0) { Bytes.w32(v, output(0), o) }
    func put64(_ v: UInt64, _ o: Int = 0) { Bytes.w64(v, output(0), o) }

    func shape(_ ins: Int, _ inBytes: Int, _ outs: Int, _ outBytes: Int) -> Bool {
        inputs == ins && outputs == outs && input(0).count >= inBytes && output(0).count >= outBytes
    }
    /// Input `i`, whose length is the word at `o` of the first input.
    func bytes(_ i: Int, _ o: Int) -> UnsafeRawBufferPointer? {
        let len = Int(u32(o)), b = input(i)
        return len <= b.count ? Bytes.part(b, 0, len) : nil
    }
    /// A NUL-terminated string argument, without the terminator.
    func string(_ i: Int, _ o: Int) -> UnsafeRawBufferPointer? {
        guard let b = bytes(i, o), b.count > 0, b[b.count - 1] == 0 else { return nil }
        return Bytes.text(b, 0, b.count)
    }
    func room(_ i: Int, _ o: Int) -> UnsafeMutableRawBufferPointer? {
        let len = Int(u32(o)), b = output(i)
        return len <= b.count ? Bytes.part(b, 0, len) : nil
    }
    /// Copies text with a terminator, truncating to fit.
    static func fill(_ out: UnsafeMutableRawBufferPointer, _ s: UnsafeRawBufferPointer) {
        guard out.count > 0 else { return }
        let n = min(s.count, out.count - 1)
        Bytes.copy(Bytes.part(s, 0, n), into: out)
        out[n] = 0
    }
}

/// Memory services the reverse calls need from the driver.
protocol FastRPCReverseMemory {
    /// Shares `contents` with the DSP and returns its descriptor.
    mutating func shareFile(_ contents: UnsafeRawBufferPointer) -> UInt32?
    mutating func dropFile(_ fd: UInt32) -> Int32
    mutating func growHeap(flags: UInt32, bytes: UInt64) -> (status: Int32, host: UInt64, remote: UInt64)
    mutating func shrinkHeap(_ remote: UInt64) -> Int32
}

/// Read-only file service for the DSP's loader. Files live in one flat
/// directory, `/dsp`, backed by `<directory>/<name>` in the firmware store.
struct FastRPCFiles<Store: FirmwareStore> {
    struct Open { var fd: UInt32; var data: UnsafeRawBufferPointer; var at: Int; var eof: Bool }

    static var root: StaticString { "/dsp" }
    static var noEntry: Int32 { 2 }
    static var badFile: Int32 { 9 }
    static var denied: Int32 { 13 }
    static var invalid: Int32 { 22 }
    static var tooMany: Int32 { 24 }
    static var readOnly: Int32 { 30 }

    let store: Store
    let directory: UnsafeRawBufferPointer
    var open: FixedList<Open>
    var serial: UInt32 = 100
    var listing = false
    let log: UnsafeMutableRawBufferPointer
    var logged = 0
    let missing: UnsafeMutableRawBufferPointer
    var missingBytes = 0

    init(store: Store, directory: UnsafeRawBufferPointer, arena: inout StorageArena) {
        self.store = store; self.directory = directory
        open = FixedList(arena.table(Open.self, 16))
        log = arena.bytes(1024); missing = arena.bytes(128)
    }

    static func isRoot(_ p: UnsafeRawBufferPointer) -> Bool {
        Bytes.equal(p, root) || Bytes.equal(p, "/dsp/") || Bytes.equal(p, "/dsp/cdsp") || Bytes.equal(p, "/dsp/cdsp/")
            || Bytes.equal(p, "/dsp/adsp") || Bytes.equal(p, "/dsp/adsp/") || Bytes.equal(p, ".")
    }

    /// The file name inside the served directory, or nil for any path
    /// that leaves it.
    static func leaf(_ path: UnsafeRawBufferPointer, searched: Bool) -> UnsafeRawBufferPointer? {
        var p = path
        if Bytes.hasPrefix(p, "file://") { p = Bytes.rest(p, from: 7) }
        if Bytes.hasPrefix(p, "/dsp/") { p = Bytes.rest(p, from: 5) }
        else if Bytes.hasPrefix(p, "/") {
            // A loader searching its path may still ask for a bare name
            // with one leading slash, as in file:///name.
            p = Bytes.rest(p, from: 1)
            if !searched && !Bytes.hasPrefix(path, "file:///") { return nil }
        }
        if Bytes.hasPrefix(p, "./") { p = Bytes.rest(p, from: 2) }
        if Bytes.hasPrefix(p, "cdsp/") || Bytes.hasPrefix(p, "adsp/") { p = Bytes.rest(p, from: 5) }
        guard p.count > 0, p.count <= 96, !Bytes.equal(p, "."), !Bytes.equal(p, "..") else { return nil }
        for i in 0..<p.count where p[i] == 47 || p[i] == 92 || p[i] < 32 { return nil }
        return p
    }

    func lookup(_ name: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
        guard directory.count + name.count < 256 else { return nil }
        return withUnsafeTemporaryAllocation(byteCount: 256, alignment: 8) { b -> UnsafeRawBufferPointer? in
            var w = ByteWriter(b)
            w.raw(directory)
            if directory.count > 0 && directory[directory.count - 1] != 47 { w.u8(47) }
            w.raw(name)
            guard let d = store.image(w.written), d.count <= 0x7fff_0000 else { return nil }
            return d
        }
    }

    mutating func find(_ path: UnsafeRawBufferPointer, searched: Bool) -> UnsafeRawBufferPointer? {
        if let n = Self.leaf(path, searched: searched), let d = lookup(n) { return d }
        missingBytes = min(path.count, missing.count)
        Bytes.copy(Bytes.part(path, 0, missingBytes), into: missing)
        return nil
    }

    static func writable(_ mode: UnsafeRawBufferPointer) -> Bool {
        for i in 0..<mode.count where mode[i] == 119 || mode[i] == 97 || mode[i] == 43 { return true }
        return false
    }

    mutating func openFile(_ path: UnsafeRawBufferPointer, _ mode: UnsafeRawBufferPointer, searched: Bool,
                           _ c: FastRPCReverseCall) -> Int32 {
        if Self.writable(mode) { return Self.readOnly }
        guard let d = find(path, searched: searched) else { return Self.noEntry }
        guard !open.isFull else { return Self.tooMany }
        serial = serial >= 0x7fff_0000 ? 101 : serial + 1
        open.append(Open(fd: serial, data: d, at: 0, eof: false))
        c.put(serial)
        return 0
    }

    mutating func note(_ s: UnsafeRawBufferPointer) {
        let n = min(s.count, log.count - 1)
        if logged + n + 1 > log.count { logged = 0 }
        Bytes.copy(Bytes.part(s, 0, n), into: log, at: logged)
        logged += n
        if n > 0 && s[n - 1] != 10 { log[logged] = 10; logged += 1 }
    }

    static func isPathVariable(_ n: UnsafeRawBufferPointer) -> Bool {
        Bytes.equal(n, "ADSP_LIBRARY_PATH") || Bytes.equal(n, "DSP_LIBRARY_PATH") || Bytes.equal(n, "CDSP_LIBRARY_PATH")
    }

    mutating func serve<M: FastRPCReverseMemory>(_ c: FastRPCReverseCall, _ memory: inout M) -> Int32 {
        let bad = FastRPCError.badParameter
        var m = c.method
        if m == 31 {
            guard c.input(0).count >= 4 else { return bad }
            m = Int(c.u32(0))
            guard m >= 31 else { return FastRPCError.unsupported }
        }
        let root = Bytes.view(Self.root)

        // Calls on an open file.
        switch m {
        case 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 20, 23:
            guard c.inputs >= 1, c.input(0).count >= 4 else { return bad }
            let fd = c.u32(0)
            guard let i = open.firstIndex({ $0.fd == fd }) else { return Self.badFile }
            var f = open[i]
            defer { if m != 3 { open[i] = f } }
            let left = max(0, f.data.count - f.at)
            switch m {
            case 2, 23: return c.shape(1, 4, 0, 0) ? 0 : bad
            case 3:
                guard c.shape(1, 4, 0, 0) else { m = 0; return bad }
                open.swapRemove(i)
            case 4:
                guard c.shape(1, 8, 2, 8), let out = c.room(1, 4) else { return bad }
                let n = min(left, out.count)
                _ = Bytes.move(Bytes.part(f.data, min(f.at, f.data.count), n), into: out)
                f.at += n
                c.put(UInt32(n)); c.put(n < out.count ? 1 : 0, 4)
                f.eof = false
            case 6:
                guard c.shape(1, 8, 2, 4), let out = c.room(1, 4) else { return bad }
                for k in 0..<min(8, out.count) { out[k] = UInt8(truncatingIfNeeded: f.at >> (k * 8)) }
                c.put(8)
            case 7:
                guard c.shape(2, 8, 0, 0), let p = c.bytes(1, 4) else { return bad }
                guard p.count == 8 else { return Self.badFile }
                guard Bytes.r64(p, 0) <= 0x7fff_ffff else { return Self.invalid }
                f.at = Int(Bytes.r64(p, 0)); f.eof = false
            case 8:
                guard c.shape(1, 4, 1, 4) else { return bad }
                c.put(UInt32(f.at))
            case 9:
                guard c.shape(1, 12, 0, 0) else { return bad }
                let base: Int
                switch c.u32(8) {
                case 0: base = 0
                case 1: base = f.at
                case 2: base = f.data.count
                default: return Self.invalid
                }
                let to = base + c.int(4)
                guard to >= 0, to <= 0x7fff_ffff else { return Self.invalid }
                f.at = to; f.eof = false
            case 10:
                guard c.shape(1, 4, 1, 8) else { return bad }
                c.put64(UInt64(f.data.count))
            case 11:
                guard c.shape(1, 4, 0, 0) else { return bad }
                f.at = 0; f.eof = false
            case 12:
                guard c.shape(1, 4, 1, 4) else { return bad }
                c.put(f.eof ? 1 : 0)
            case 13:
                guard c.shape(1, 4, 1, 4) else { return bad }
                c.put(0)
            case 14:
                guard c.shape(1, 4, 0, 0) else { return bad }
                f.eof = false
            default:
                guard c.shape(1, 8, 2, 4), let out = c.room(1, 4) else { return bad }
                guard out.count > 0 else { return Self.invalid }
                if left == 0 { f.eof = true; c.put(1); break }
                var n = 0
                while n < left && n < out.count - 1 {
                    out[n] = f.data[f.at + n]; n += 1
                    if out[n - 1] == 10 { break }
                }
                out[n] = 0
                f.at += n
            }
            return 0
        default: break
        }

        switch m {
        case 0:
            guard c.shape(3, 8, 1, 4), let p = c.string(1, 0), let mode = c.string(2, 4) else { return bad }
            return openFile(p, mode, searched: false, c)
        case 19:
            guard c.shape(5, 16, 1, 4), let p = c.string(3, 8), let mode = c.string(4, 12) else { return bad }
            return openFile(p, mode, searched: true, c)
        case 15:
            guard c.shape(2, 4, 0, 0), let s = c.string(1, 0) else { return bad }
            note(s)
        case 16:
            guard c.shape(2, 8, 2, 4), let n = c.string(1, 0), let out = c.room(1, 4) else { return bad }
            guard Self.isPathVariable(n) else { return -1 }
            c.put(UInt32(root.count + 1))
            FastRPCReverseCall.fill(out, root)
        case 21:
            guard c.inputs == 4, c.input(0).count >= 12, c.outputs >= 1, c.output(0).count >= 6 else { return bad }
            let n = Int(c.u32(8))
            guard n == c.outputs - 1, c.input(3).count >= n * 4 else { return bad }
            c.put(1); Bytes.w16(UInt16(root.count + 1), c.output(0), 4)
            if n > 0 { FastRPCReverseCall.fill(c.output(1), root) }
        case 22:
            guard c.shape(2, 4, 1, 1), let p = c.string(1, 0) else { return bad }
            let hit = Self.isRoot(p) || Self.leaf(p, searched: false).flatMap { lookup($0) } != nil
            c.output(0)[0] = hit ? 1 : 0
        case 26:
            guard c.shape(2, 4, 1, 8), let p = c.string(1, 0) else { return bad }
            guard Self.isRoot(p) else { return Self.noEntry }
            listing = true; c.put64(1)
        case 27:
            guard c.shape(1, 8, 0, 0) else { return bad }
            guard listing, c.u64(0) == 1 else { return Self.invalid }
            listing = false
        case 28:
            // The store cannot enumerate, so the directory lists as empty.
            guard c.shape(1, 8, 1, 264) else { return bad }
            guard listing, c.u64(0) == 1 else { return Self.invalid }
            c.put(1, 260)
        case 31:
            guard c.shape(2, 8, 1, 96), let p = c.string(1, 4) else { return bad }
            if Self.isRoot(p) { c.put(0o40555, 24); c.put(2, 28); break }
            guard let d = find(p, searched: true) else { return Self.noEntry }
            c.put64(1, 8); c.put64(UInt64(Bytes.crc32(p)), 16)
            c.put(0o100444, 24); c.put(1, 28); c.put64(UInt64(d.count), 40)
        case 34, 36:
            let k = m == 34 ? 1 : 3
            guard c.shape(k + 2, 4 + (k + 1) * 4, 1, 8), let p = c.string(k, k * 4), let mode = c.string(k + 1, k * 4 + 4) else { return bad }
            if Self.writable(mode) { return Self.readOnly }
            guard let d = find(p, searched: m == 36) else { return Self.noEntry }
            guard d.count > 0 else { return Self.invalid }
            guard let fd = memory.shareFile(d) else { return FastRPCError.noSharedMemory }
            c.put(fd); c.put(UInt32(d.count), 4)
        case 35:
            guard c.shape(1, 8, 0, 0) else { return bad }
            return memory.dropFile(c.u32(4))
        case 1, 5, 24, 29, 30, 32, 33: return Self.readOnly
        case 17, 18: return Self.denied
        default: return FastRPCError.unsupported
        }
        return 0
    }
}
