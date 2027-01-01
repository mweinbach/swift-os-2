import SwiftOSDriverCore

// Freestanding Linux helper for the live capture system. It reads GPIO line
// state, I2C devices, NVMe identity, coprocessor services, and SCMI
// capabilities that BusyBox has no tools for. It never requests a GPIO line
// or changes device state.
//
//   hwprobe gpio /dev/gpiochipN
//   hwprobe hid /dev/i2c-N ADDRESS REGISTER
//   hwprobe scan /dev/i2c-N
//   hwprobe nvme /dev/nvmeN [NAMESPACE]   raw identify data, identifiers erased
//   hwprobe qrtr                          services that coprocessors offer
//   hwprobe scmi RAW/message PROTOCOL MESSAGE [ARG [ARG]]  read-only query

@_silgen_name("helper_syscall")
private func syscall6(_ n: Int, _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ e: Int, _ f: Int) -> Int
private func syscall(_ n: Int, _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ e: Int) -> Int {
    syscall6(n, a, b, c, d, e, 0)
}
@_silgen_name("helper_memory") private func arena() -> UnsafeMutableRawPointer

private func addr(_ p: UnsafeRawPointer?) -> Int { Int(bitPattern: p) }
private func open(_ path: Int, _ flags: Int) -> Int { syscall(56, -100, path, flags, 0, 0) }
private func close(_ fd: Int) { _ = syscall(57, fd, 0, 0, 0, 0) }
private func ioctl(_ fd: Int, _ request: Int, _ arg: UnsafeMutableRawPointer) -> Int {
    syscall(29, fd, request, addr(arg), 0, 0)
}

private func cString(_ p: Int) -> UnsafeRawBufferPointer {
    let base = UnsafeRawPointer(bitPattern: p)!
    var n = 0
    while base.load(fromByteOffset: n, as: UInt8.self) != 0 { n += 1 }
    return UnsafeRawBufferPointer(start: base, count: n)
}

private func fixedString(_ p: UnsafeMutableRawPointer) -> UnsafeRawBufferPointer {
    var n = 0
    while n < 32 && p.load(fromByteOffset: n, as: UInt8.self) != 0 { n += 1 }
    return UnsafeRawBufferPointer(start: p, count: n)
}

private func number(_ s: UnsafeRawBufferPointer) -> Int? {
    var i = 0, base = 10, v = 0
    if s.count > 2 && s[0] == 48 && s[1] | 0x20 == 120 { base = 16; i = 2 }
    guard i < s.count, s.count - i <= 8 else { return nil }
    while i < s.count {
        let c = Int(s[i])
        let d = c >= 48 && c <= 57 ? c - 48 : (c | 0x20) >= 97 && (c | 0x20) <= 102 ? (c | 0x20) - 87 : 99
        guard d < base else { return nil }
        v = v * base + d
        i += 1
    }
    return v
}

private struct Output {
    var w: TextWriter
    mutating func flush() {
        let b = w.written
        var done = 0
        while done < b.count {
            let n = syscall(64, 1, addr(b.baseAddress) + done, b.count - done, 0, 0)
            if n <= 0 { break }
            done += n
        }
        w = TextWriter(storage: UnsafeMutableRawBufferPointer(start: arena() + 4096, count: 60000))
    }
    mutating func field(_ s: UnsafeRawBufferPointer) {
        w.byte(44)
        var i = 0
        while i < s.count {
            let c = s[i]
            w.byte(c < 0x20 || c >= 0x7f || c == 44 || c == 34 ? 0x5f : c)
            i += 1
        }
    }
}

private func zero(_ p: UnsafeMutableRawPointer, _ n: Int) {
    Bytes.wipe(UnsafeMutableRawBufferPointer(start: p, count: n))
}

private func gpio(_ path: Int, _ out: inout Output) -> Int {
    let fd = open(path, 0)
    guard fd >= 0 else { return 1 }
    defer { close(fd) }
    let mem = arena()
    zero(mem, 512)
    // GPIO_GET_CHIPINFO_IOCTL
    guard ioctl(fd, 0x8044_b401, mem) == 0 else { return 1 }
    let lines = min(Int(mem.load(fromByteOffset: 64, as: UInt32.self)), 4096)
    let info = mem + 128
    var i = 0
    while i < lines {
        zero(info, 256)
        info.storeBytes(of: UInt32(i), toByteOffset: 64, as: UInt32.self)
        // GPIO_V2_GET_LINEINFO_IOCTL
        if ioctl(fd, 0xc100_b405, info) == 0 {
            let f = mem.load(fromByteOffset: 128 + 72, as: UInt64.self)
            out.w.sanitized(cString(path))
            out.field(fixedString(mem + 32))
            out.w.byte(44); out.w.decimal(UInt64(i))
            out.field(fixedString(info))
            out.field(fixedString(info + 32))
            out.w.text(f & 1 != 0 ? ",used," : ",free,")
            out.w.text(f & 8 != 0 ? "out" : "in")
            out.w.text(f & 2 != 0 ? ",active-low," : ",active-high,")
            if f & 0x100 != 0 { out.w.text("up") }
            else if f & 0x200 != 0 { out.w.text("down") }
            else if f & 0x400 != 0 { out.w.text("none") }
            out.w.byte(44)
            if f & 0x30 == 0x30 { out.w.text("both") }
            else if f & 0x10 != 0 { out.w.text("rising") }
            else if f & 0x20 != 0 { out.w.text("falling") }
            out.w.byte(44)
            if f & 0x40 != 0 { out.w.text("open-drain") } else if f & 0x80 != 0 { out.w.text("open-source") }
            out.w.byte(10)
            if out.w.count > 50000 { out.flush() }
        }
        i += 1
    }
    return 0
}

/// One I2C_RDWR transaction: an optional write followed by a read.
private func transfer(_ fd: Int, _ address: Int, write: Int, read: Int) -> Bool {
    let mem = arena(), data = mem + 256
    zero(mem, 64)
    var count = 0
    func message(_ flags: UInt16, _ length: Int, _ buffer: UnsafeMutableRawPointer) {
        let m = mem + count * 16
        m.storeBytes(of: UInt16(address), as: UInt16.self)
        m.storeBytes(of: flags, toByteOffset: 2, as: UInt16.self)
        m.storeBytes(of: UInt16(length), toByteOffset: 4, as: UInt16.self)
        m.storeBytes(of: UInt64(addr(buffer)), toByteOffset: 8, as: UInt64.self)
        count += 1
    }
    if write > 0 { message(0, write, data) }
    message(1, read, data + 16)
    let request = mem + 64
    zero(request, 16)
    request.storeBytes(of: UInt64(addr(mem)), as: UInt64.self)
    request.storeBytes(of: UInt32(count), toByteOffset: 8, as: UInt32.self)
    return ioctl(fd, 0x0707, request) == count
}

private func hid(_ path: Int, _ address: Int, _ register: Int, _ out: inout Output) -> Int {
    guard address < 0x80, register <= 0xffff else { return 2 }
    let fd = open(path, 2)
    guard fd >= 0 else { return 1 }
    defer { close(fd) }
    let data = arena() + 256
    zero(data, 64)
    data.storeBytes(of: UInt8(register & 0xff), as: UInt8.self)
    data.storeBytes(of: UInt8(register >> 8), toByteOffset: 1, as: UInt8.self)
    guard transfer(fd, address, write: 2, read: 30) else { return 1 }
    let d = UnsafeRawBufferPointer(start: data + 16, count: 30)
    func u(_ o: Int) -> UInt64 { UInt64(Bytes.le16(d, o) ?? 0) }
    // A HID descriptor is 30 bytes long and has version 1.00.
    guard u(0) == 30, u(2) == 0x0100 else { return 1 }
    out.w.sanitized(cString(path))
    out.w.text(" address="); out.w.hex(UInt64(address))
    out.w.text(" register="); out.w.hex(UInt64(register))
    out.w.text(" id="); out.w.hexDigits(u(20), digits: 4); out.w.byte(58); out.w.hexDigits(u(22), digits: 4)
    out.w.text(" version="); out.w.hex(u(24))
    out.w.text(" report_length="); out.w.decimal(u(4))
    out.w.text(" raw=")
    var i = 0
    while i < 30 { out.w.hexDigits(UInt64(d[i]), digits: 2); i += 1 }
    out.w.byte(10)
    return 0
}

private func scan(_ path: Int, _ out: inout Output) -> Int {
    let fd = open(path, 2)
    guard fd >= 0 else { return 1 }
    defer { close(fd) }
    var address = 0x08
    while address < 0x78 {
        if transfer(fd, address, write: 0, read: 1) {
            out.w.sanitized(cString(path)); out.w.byte(32); out.w.hex(UInt64(address)); out.w.byte(10)
        }
        address += 1
    }
    return 0
}

/// Scratch space past the output buffer.
private func scratch() -> UnsafeMutableRawPointer { arena() + 65536 }
private func word(_ p: UnsafeMutableRawPointer, _ o: Int) -> UInt32 { p.load(fromByteOffset: o, as: UInt32.self) }
private func put(_ p: UnsafeMutableRawPointer, _ o: Int, _ v: UInt32) { p.storeBytes(of: v, toByteOffset: o, as: UInt32.self) }

private func emit(_ p: UnsafeMutableRawPointer, _ n: Int) {
    _ = syscall(64, 1, addr(p), n, 0, 0)
}

/// Waits up to `ms` milliseconds for input.
private func readable(_ fd: Int, _ ms: Int) -> Bool {
    let p = arena() + 2048
    zero(p, 32)
    put(p, 0, UInt32(fd)); put(p, 4, 1)
    p.storeBytes(of: ms / 1000, toByteOffset: 16, as: Int.self)
    p.storeBytes(of: (ms % 1000) * 1_000_000, toByteOffset: 24, as: Int.self)
    return syscall(73, addr(p), 1, addr(p + 16), 0, 8) > 0
}

/// NVMe Identify for the controller (namespace 0) or one namespace.
private func nvme(_ path: Int, _ namespace: Int) -> Int {
    let fd = open(path, 0)
    guard fd >= 0 else { return 1 }
    defer { close(fd) }
    let cmd = arena(), data = scratch()
    zero(cmd, 72); zero(data, 4096)
    cmd.storeBytes(of: 0x06, as: UInt8.self)
    put(cmd, 4, UInt32(namespace))
    cmd.storeBytes(of: UInt64(addr(data)), toByteOffset: 24, as: UInt64.self)
    put(cmd, 36, 4096)
    put(cmd, 40, namespace == 0 ? 1 : 0)
    put(cmd, 64, 5000)
    // NVME_IOCTL_ADMIN_CMD
    guard ioctl(fd, 0xc048_4e41, cmd) == 0 else { return 1 }
    if namespace == 0 {
        zero(data + 4, 20)      // serial number
        zero(data + 112, 16)    // FRU GUID
        zero(data + 768, 256)   // subsystem NQN
    } else {
        zero(data + 104, 24)    // NGUID and EUI-64
    }
    emit(data, 4096)
    return 0
}

/// Lists the services registered with the QRTR name service.
private func qrtr(_ out: inout Output) -> Int {
    let fd = syscall(198, 42, 2, 0, 0, 0)
    guard fd >= 0 else { return 1 }
    defer { close(fd) }
    let sa = arena(), len = sa + 32, pkt = sa + 64
    zero(sa, 256)
    put(len, 0, 12)
    guard syscall(204, fd, addr(sa), addr(len), 0, 0) == 0 else { return 1 }
    put(sa, 8, 0xffff_fffe)
    put(pkt, 0, 10) // NEW_LOOKUP for every service
    guard syscall6(206, fd, addr(pkt), 20, 0, addr(sa), 12) == 20 else { return 1 }
    var seen = 0
    while seen < 1024 && readable(fd, 2000) {
        let n = syscall(207, fd, addr(pkt), 64, 0, 0)
        if n < 20 { break }
        guard word(pkt, 0) == 4 else { continue }
        let service = word(pkt, 4), instance = word(pkt, 8), node = word(pkt, 12), port = word(pkt, 16)
        if service == 0 && instance == 0 && node == 0 && port == 0 { return 0 }
        out.w.text("service="); out.w.decimal(UInt64(service))
        out.w.text(" version="); out.w.decimal(UInt64(instance & 0xff))
        out.w.text(" instance="); out.w.decimal(UInt64(instance >> 8))
        out.w.text(" node="); out.w.decimal(UInt64(node))
        out.w.text(" port="); out.w.decimal(UInt64(port))
        out.w.byte(10)
        seen += 1
    }
    return seen > 0 ? 0 : 1
}

/// Read-only SCMI queries. Base: version, attributes, vendor, protocols.
/// Performance: version, attributes, domains, levels, current limits and
/// level, fast channels, and names. Nothing that sets a value is allowed.
private func scmiQuery(_ proto: Int, _ msg: Int) -> Bool {
    switch proto {
    case 0x10: return msg <= 1 || (msg >= 3 && msg <= 6)
    case 0x13: return msg <= 4 || msg == 6 || msg == 8 || msg == 11 || msg == 12
    default: return false
    }
}

private func scmi(_ path: Int, _ proto: Int, _ msg: Int, _ stack: UnsafePointer<Int>, _ argc: Int, _ out: inout Output) -> Int {
    guard scmiQuery(proto, msg), argc <= 7 else { return 2 }
    let m = scratch()
    zero(m, 1024)
    put(m, 0, UInt32(msg) | UInt32(proto) << 10 | 0x55 << 18)
    var i = 6
    while i <= argc {
        guard let v = number(cString(stack[i])) else { return 2 }
        put(m, (i - 5) * 4, UInt32(truncatingIfNeeded: v))
        i += 1
    }
    let fd = open(path, 2)
    guard fd >= 0 else { return 1 }
    defer { close(fd) }
    let size = (argc - 4) * 4
    guard syscall(64, fd, addr(m), size, 0, 0) == size, readable(fd, 2000) else { return 1 }
    let n = syscall(63, fd, addr(m), 1024, 0, 0)
    guard n >= 8 else { return 1 }
    out.w.text("protocol="); out.w.hex(UInt64(proto))
    out.w.text(" message="); out.w.hex(UInt64(msg))
    i = 6
    if argc >= 6 { out.w.text(" args=") }
    while i <= argc {
        if i > 6 { out.w.byte(44) }
        out.w.raw(cString(stack[i]))
        i += 1
    }
    out.w.text(" status="); out.w.hex(UInt64(word(m, 4)))
    out.w.text(" data=")
    i = 8
    while i + 4 <= n {
        if i > 8 { out.w.byte(44) }
        out.w.hexDigits(UInt64(word(m, i)), digits: 8)
        i += 4
    }
    out.w.byte(10)
    return 0
}

@_cdecl("helper_main")
func helperMain(_ stack: UnsafePointer<Int>) -> Int {
    var out = Output(w: TextWriter(storage: UnsafeMutableRawBufferPointer(start: arena() + 4096, count: 60000)))
    let argc = stack[0]
    guard argc >= 2 else { return 2 }
    let command = cString(stack[2])
    let status: Int
    if Bytes.equal(command, "qrtr") {
        status = qrtr(&out)
    } else if argc < 3 {
        return 2
    } else if Bytes.equal(command, "nvme") {
        guard let ns = argc > 3 ? number(cString(stack[4])) : 0 else { return 2 }
        status = nvme(stack[3], ns)
    } else if Bytes.equal(command, "scmi"), argc >= 5,
              let p = number(cString(stack[4])), let m = number(cString(stack[5])) {
        status = scmi(stack[3], p, m, stack, argc, &out)
    } else if Bytes.equal(command, "gpio") {
        status = gpio(stack[3], &out)
    } else if Bytes.equal(command, "scan") {
        status = scan(stack[3], &out)
    } else if Bytes.equal(command, "hid"), argc == 5,
              let a = number(cString(stack[4])), let r = number(cString(stack[5])) {
        status = hid(stack[3], a, r, &out)
    } else {
        return 2
    }
    out.flush()
    return status
}
