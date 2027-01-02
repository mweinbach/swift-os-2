import SwiftOSDriverCore
import SwiftOSFirmware

extension GUID {
    static var usbHost: GUID { GUID(0x3e745226, 0x9818, 0x45b6, 0xa2ac_d7cd_0e8b_a2bc) }
    static var usbFunction: GUID { GUID(0x32d2963a, 0xfe5d, 0x4f30, 0xb633_6e5d_c558_03cc) }
    static var qcomUSBConfig: GUID { GUID(0xe722b03f, 0xb250, 0x42ce, 0x8ebd_5bd5_1812_d037) }
    static var simpleNetwork: GUID { GUID(0xa19832b9, 0xac25, 0x11d3, 0x9a2d_0090_273f_c14d) }
    static var componentName2: GUID { GUID(0x6a7a5cff, 0xe8d9, 0x4f70, 0xbada_75ab_3025_ce14) }
    static var componentName: GUID { GUID(0x107a772c, 0xd5e1, 0x11d4, 0x9a46_0090_273f_c14d) }
    static var runtimeProperties: GUID { GUID(0xeb66918a, 0x7eef, 0x402a, 0x842e_931d_21c3_8ae9) }
    static var memoryAttributes: GUID { GUID(0xdcfa911d, 0x26eb, 0x469f, 0xa220_38b7_dc46_1220) }
    static var debugPort: GUID { GUID(0xeba4e8d2, 0x3858, 0x41ec, 0xa281_2647_ba96_60d0) }
}

/// Facts a custom bootloader or USB link needs. All of it is read through
/// firmware interfaces.
extension Capture {
    mutating func captureBootEnvironment(_ map: ProbeMemory) {
        out.text("bootenv")
        out.hexField("system_table", system.table)
        out.hexField("firmware_revision", UInt64(EFI.u32(system.table + 32)))
        out.hexField("runtime_revision", UInt64(EFI.u32(system.runtime + 8)))
        if let image = system.handleProtocol(system.image, .loadedImage) {
            out.hexField("image_base", EFI.u64(image + 64))
            out.hexField("image_size", EFI.u64(image + 72))
        }
        if let rt = system.configurationTable(.runtimeProperties), rt != 0, EFI.u16(rt + 2) >= 8 {
            out.hexField("runtime_services", UInt64(EFI.u32(rt + 4)))
        }
        out.field("usbfn", count(.usbFunction))
        out.field("usbhost", count(.usbHost))
        out.field("qcom_usbconfig", count(.qcomUSBConfig))
        out.field("serial", count(.serialIO))
        out.field("debugport", count(.debugPort))
        out.field("network", count(.simpleNetwork))
        writePath(system.bootDevice)
        out.byte(10)

        if let t = system.configurationTable(.memoryAttributes), t != 0, map.bytes(at: t, count: 16) != nil {
            let n = UInt64(EFI.u32(t + 4)), stride = UInt64(EFI.u32(t + 8))
            if stride >= 40 && stride <= 256 && n > 0 && n <= 4096, let body = map.bytes(at: t, count: Int(16 + n * stride)) {
                _ = sink.save("MEMATTR.BIN", body)
            }
        }

        system.forEachHandle(.usbHost) { handle in
            guard let hc = system.handleProtocol(handle, .usbHost) else { return }
            clear(16)
            let a = scratchAddress
            out.text("usbhost")
            if EFI.function(hc, 0, Fn3.self)(hc, a, a + 1, a + 2) == EFI.success {
                let ports = min(scratch[1], 32)
                out.field("speed", UInt64(scratch[0])); out.field("ports", UInt64(ports))
                out.field("addr64", UInt64(scratch[2]))
                out.text(" status=")
                var i: UInt8 = 0
                while i < ports {
                    var s: UInt32 = 0
                    _ = withOut(&s) { EFI.function(hc, 80, Fn2.self)(hc, UInt64(i), $0) } // GetRootHubPortStatus
                    if i > 0 { out.byte(44) }
                    out.hexDigits(UInt64(s & 0xffff), digits: 4)
                    i += 1
                }
            }
            writePath(handle)
            out.byte(10)
        }
        system.forEachHandle(.usbFunction) { handle in
            guard let f = system.handleProtocol(handle, .usbFunction) else { return }
            out.text("usbfn"); out.hexField("revision", UInt64(EFI.u32(f)))
            writePath(handle); out.byte(10)
        }
        system.forEachHandle(.qcomUSBConfig) { handle in
            out.text("usbconfig"); writePath(handle); out.byte(10)
        }
        system.forEachHandle(.serialIO) { handle in
            guard let s = system.handleProtocol(handle, .serialIO) else { return }
            out.text("serial"); out.hexField("revision", UInt64(EFI.u32(s)))
            let mode = EFI.u64(s + 56)
            if mode != 0 && map.bytes(at: mode, count: 40) != nil {
                out.field("baud", EFI.u64(mode + 8)); out.field("bits", UInt64(EFI.u32(mode + 20)))
            }
            writePath(handle); out.byte(10)
        }
        system.forEachHandle(.simpleNetwork) { handle in
            out.text("net"); writePath(handle); out.byte(10)
        }
        captureImages(map)
    }

    func count(_ guid: GUID) -> UInt64 {
        var n: UInt64 = 0
        system.forEachHandle(guid) { _ in n += 1 }
        return n
    }

    /// Lists the firmware drivers in memory by their firmware-volume GUID.
    mutating func captureImages(_ map: ProbeMemory) {
        var n = 0
        system.forEachHandle(.loadedImage) { handle in
            guard n < 1024, let image = system.handleProtocol(handle, .loadedImage) else { return }
            n += 1
            let base = EFI.u64(image + 64), size = EFI.u64(image + 72), file = EFI.u64(image + 32)
            out.text("image")
            out.hexField("base", base); out.hexField("size", size)
            out.field("code_type", UInt64(EFI.u32(image + 80)))
            if file != 0 && EFI.u8(file) == 4 && EFI.u8(file + 1) == 6 && EFI.u16(file + 2) == 20 {
                out.text(" guid="); out.guid(file + 4)
            }
            driverName(handle)
            if size >= 512 && size <= 64 << 20, let bytes = map.bytes(at: base, count: Int(size)) {
                debugName(bytes)
            }
            out.byte(10)
        }
    }

    mutating func driverName(_ handle: EFIHandle) {
        guard let c = system.handleProtocol(handle, .componentName2) ?? system.handleProtocol(handle, .componentName)
        else { return }
        let languages = EFI.u64(c + 16)
        guard languages != 0 else { return }
        // Use the first language the driver lists.
        var n = 0
        while n < 15 && EFI.u8(languages + UInt64(n)) != 0 && EFI.u8(languages + UInt64(n)) != 59 {
            scratch[n] = EFI.u8(languages + UInt64(n)); n += 1
        }
        scratch[n] = 0
        var name: UInt64 = 0
        let a = scratchAddress
        if withOut(&name, { EFI.function(c, 0, Fn2.self)(c, a, $0) }) == EFI.success && name != 0 {
            out.text(" driver="); out.wide(name, limit: 96)
        }
    }

    /// The module name from the CodeView record of a loaded PE image.
    mutating func debugName(_ b: UnsafeRawBufferPointer) {
        func u32(_ o: Int) -> Int { Int(Bytes.le32(b, o) ?? 0) }
        guard Bytes.le16(b, 0) == 0x5a4d else { return }
        let pe = u32(0x3c)
        guard u32(pe) == 0x4550, Bytes.le16(b, pe + 24) == 0x20b, u32(pe + 24 + 108) > 6 else { return }
        let dir = u32(pe + 24 + 112 + 48), len = u32(pe + 24 + 112 + 52)
        guard dir > 0, len >= 28, Bytes.fits(b.count, at: dir, length: 28), u32(dir + 12) == 2 else { return }
        let cv = u32(dir + 20), cvLen = min(u32(dir + 16), 512)
        guard cv > 0, cvLen > 24, Bytes.fits(b.count, at: cv, length: cvLen) else { return }
        let skip = u32(cv) == 0x5344_5352 ? 24 : u32(cv) == 0x3031_424e ? 16 : 0
        guard skip > 0 else { return }
        var end = cv + skip
        while end < cv + cvLen && b[end] != 0 { end += 1 }
        var start = end
        while start > cv + skip && b[start - 1] != 92 && b[start - 1] != 47 { start -= 1 }
        guard end > start else { return }
        out.text(" module=")
        var i = start
        while i < end {
            let c = b[i]
            out.byte(c > 0x20 && c < 0x7f && c != 61 && c != 37 ? c : 95)
            i += 1
        }
    }

    /// Records the description and device path of a Boot#### entry. The
    /// optional data that follows can hold private settings and is dropped.
    mutating func captureBootEntry(_ name: UInt64, _ value: UInt64, _ length: Int) {
        guard length > 8, EFI.u16(name) == 66, EFI.u16(name + 2) == 111, EFI.u16(name + 4) == 111,
              EFI.u16(name + 6) == 116, EFI.u16(name + 16) == 0 else { return }
        var i: UInt64 = 4
        while i < 8 {
            let c = EFI.u16(name + i * 2)
            guard (c >= 48 && c <= 57) || (c >= 65 && c <= 70) else { return }
            i += 1
        }
        let pathLength = Int(EFI.u16(value + 4))
        var o = 6
        while o + 1 < length && EFI.u16(value + UInt64(o)) != 0 { o += 2 }
        guard o + 2 + pathLength <= length else { return }
        out.text("bootentry name="); out.wide(name, limit: 8)
        out.hexField("attr", UInt64(EFI.u32(value)))
        out.text(" desc="); out.wide(value + 6, limit: min((o - 6) / 2, 128))
        writePath(at: value + UInt64(o + 2), limit: UInt64(min(pathLength, 1024)))
        out.byte(10)
    }
}
