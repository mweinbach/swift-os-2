import SwiftOSDriverCore

// Freestanding Linux helper for the live capture system. It reads GPIO line
// state and I2C devices that BusyBox has no tools for. It never requests a
// GPIO line or changes device state.
//
//   hwprobe gpio /dev/gpiochipN
//   hwprobe hid /dev/i2c-N ADDRESS REGISTER
//   hwprobe scan /dev/i2c-N

@_silgen_name("helper_syscall")
private func syscall(_ n: Int, _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ e: Int) -> Int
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

@_cdecl("helper_main")
func helperMain(_ stack: UnsafePointer<Int>) -> Int {
    var out = Output(w: TextWriter(storage: UnsafeMutableRawBufferPointer(start: arena() + 4096, count: 60000)))
    let argc = stack[0]
    guard argc >= 3 else { return 2 }
    let command = cString(stack[2])
    let status: Int
    if Bytes.equal(command, "gpio") {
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
