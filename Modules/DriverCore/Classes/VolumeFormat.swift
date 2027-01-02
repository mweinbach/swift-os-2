/// Creates empty FAT volumes.
public enum VolumeFormat {
    /// Smallest device `format` accepts with 512-byte blocks (FAT16).
    public static var minimumBytes: Int { 2560 * 1024 }

    static func plan(_ type: VolumeFATType, _ ss: Int, _ total: UInt64, _ spc: Int) -> VolumeFATLayout? {
        var l = VolumeFATLayout()
        l.type = type; l.sectorBytes = ss; l.clusterSectors = spc; l.totalSectors = total; l.fats = 2
        let width: UInt64 = type == .fat32 ? 4 : 2
        if type == .fat32 { l.reserved = 32; l.infoSector = 1; l.backupSector = 6; l.rootCluster = 2 }
        else { l.reserved = 1; l.rootEntries = 512; l.rootCluster = 0 }
        let fixed = UInt64(l.reserved) + l.rootSectors
        guard total > fixed + 8 else { return nil }
        var fat: UInt64 = 1, count: UInt64 = 0
        var i = 0
        while i < 64 {
            guard total > fixed + 2 * fat else { return nil }
            count = (total - fixed - 2 * fat) / UInt64(spc)
            let need = ((count + 2) * width + UInt64(ss) - 1) / UInt64(ss)
            if need <= fat { break }
            fat = need; i += 1
        }
        if type == .fat32 {
            guard count >= 65525, count <= 0x0fff_fff5 else { return nil }
            // Start the data area on a cluster boundary.
            let pad = (UInt64(spc) - (fixed + 2 * fat) % UInt64(spc)) % UInt64(spc)
            let padded = (total - fixed - pad - 2 * fat) / UInt64(spc)
            if padded >= 65525 { l.reserved += Int(pad); count = padded }
        } else {
            guard count >= 4085, count < 65525 else { return nil }
        }
        l.fatSectors = fat; l.clusters = UInt32(count)
        return l
    }

    /// Chooses a layout. `type` nil picks FAT32 when the device is large
    /// enough (about 33 MiB) and FAT16 below that. `clusterBytes` 0 is automatic.
    public static func layout(for g: StorageGeometry, type: VolumeFATType? = nil, clusterBytes: Int = 0) -> VolumeFATLayout? {
        let ss = g.blockBytes
        guard ss <= 4096, type != .fat12 else { return nil }
        let total = min(g.blocks, 0xffff_ffff)
        if clusterBytes != 0 {
            guard clusterBytes >= ss, clusterBytes <= 65536, clusterBytes & (clusterBytes - 1) == 0 else { return nil }
            if type != .fat16, let l = plan(.fat32, ss, total, clusterBytes / ss) { return l }
            return type != .fat32 ? plan(.fat16, ss, total, clusterBytes / ss) : nil
        }
        let mib = (total * UInt64(ss)) >> 20
        if type != .fat16 {
            var cb = mib < 64 ? 512 : mib < 128 ? 1024 : mib < 256 ? 2048 : mib <= 8192 ? 4096
                : mib <= 16384 ? 8192 : mib <= 32768 ? 16384 : 32768
            cb = max(cb, ss)
            while cb >= ss {
                if let l = plan(.fat32, ss, total, cb / ss) { return l }
                cb /= 2
            }
            if type == .fat32 { return nil }
        }
        var cb = ss
        while cb <= 32768 {
            // Prefer clusters that keep the table near 32K entries or fewer.
            if let l = plan(.fat16, ss, total, cb / ss), l.clusters <= 32768 || cb == 32768 { return l }
            cb *= 2
        }
        return nil
    }

    /// Erases the file system on `device` and writes an empty one.
    /// `scratch` needs at least 8 KiB.
    @discardableResult
    public static func format<D: StorageDriver>(_ device: D, scratch: UnsafeMutableRawBufferPointer,
                                                label: StaticString = "SWIFTOS", type: VolumeFATType? = nil,
                                                clusterBytes: Int = 0, serial: UInt32 = 0x5357_4654) -> VolumeError {
        var d = device
        let g = d.geometry
        guard !g.readOnly else { return .readOnly }
        guard scratch.count >= 8192 else { return .noMemory }
        guard var l = layout(for: g, type: type, clusterBytes: clusterBytes) else { return .invalidArgument }
        l.serial = serial
        let ss = l.sectorBytes, is32 = l.type == .fat32
        let buf = Bytes.part(scratch, 0, min(scratch.count, g.maxBlocks * ss, 65536) / ss * ss)
        let one = Bytes.part(buf, 0, ss)

        func put(_ s: UInt64, _ b: UnsafeMutableRawBufferPointer) -> Bool { d.write(s, from: Bytes.frozen(b)) == .success }

        var name = VolumeShortName()
        let text = Bytes.view(label)
        var i = 0
        while i < min(text.count, 11) {
            let c = VolumeText.upper(text[i])
            name[i] = c == 32 || VolumeFATName.shortLegal(UInt16(c)) ? c : 95
            i += 1
        }
        let named = name[0] != 32

        // Clear metadata first; the boot sector goes last.
        Bytes.zero(buf)
        let end = l.dataStart + (is32 ? UInt64(l.clusterSectors) : 0)
        var s: UInt64 = 0
        while s < end {
            let n = Int(min(UInt64(buf.count / ss), end - s))
            guard put(s, Bytes.part(buf, 0, n * ss)) else { return .io }
            s += UInt64(n)
        }

        var k = 0
        while k < l.fats {
            Bytes.zero(one)
            if is32 {
                Bytes.w32(0x0fff_fff8, one, 0); Bytes.w32(0x0fff_ffff, one, 4); Bytes.w32(0x0fff_ffff, one, 8)
            } else { Bytes.w32(0xffff_fff8, one, 0) }
            guard put(l.fatStart(k), one) else { return .io }
            k += 1
        }
        if named {
            Bytes.zero(one)
            name.store(one); one[11] = 0x08
            Bytes.w16(0x21, one, 24)
            guard put(is32 ? l.dataStart : l.rootStart, one) else { return .io }
        }
        if is32 {
            Bytes.zero(one)
            Bytes.w32(0x4161_5252, one, 0); Bytes.w32(0x6141_7272, one, 484)
            Bytes.w32(l.clusters - 1, one, 488); Bytes.w32(3, one, 492); Bytes.w32(0xaa55_0000, one, 508)
            guard put(1, one), put(7, one) else { return .io }
            Bytes.zero(one); Bytes.w16(0xaa55, one, 510)
            guard put(2, one), put(8, one) else { return .io }
        }

        Bytes.zero(one)
        one[0] = 0xeb; one[1] = is32 ? 0x58 : 0x3c; one[2] = 0x90
        Bytes.copy(Bytes.view("MSWIN4.1"), into: one, at: 3)
        Bytes.w16(UInt16(ss), one, 11); one[13] = UInt8(l.clusterSectors)
        Bytes.w16(UInt16(l.reserved), one, 14); one[16] = UInt8(l.fats)
        Bytes.w16(UInt16(l.rootEntries), one, 17)
        if !is32 && l.totalSectors < 65536 { Bytes.w16(UInt16(l.totalSectors), one, 19) }
        else { Bytes.w32(UInt32(l.totalSectors), one, 32) }
        one[21] = 0xf8
        Bytes.w16(63, one, 24); Bytes.w16(255, one, 26)
        let x = is32 ? 64 : 36
        if is32 {
            Bytes.w32(UInt32(l.fatSectors), one, 36); Bytes.w32(2, one, 44)
            Bytes.w16(1, one, 48); Bytes.w16(6, one, 50)
        } else { Bytes.w16(UInt16(l.fatSectors), one, 22) }
        one[x] = 0x80; one[x + 2] = 0x29
        Bytes.w32(serial, one, x + 3)
        if named { name.store(Bytes.part(one, x + 7, 11)) } else { Bytes.copy(Bytes.view("NO NAME    "), into: one, at: x + 7) }
        Bytes.copy(Bytes.view(is32 ? ("FAT32   " as StaticString) : "FAT16   "), into: one, at: x + 18)
        one[x + 26] = 0xeb; one[x + 27] = 0xfe
        Bytes.w16(0xaa55, one, 510)
        if is32 && !put(6, one) { return .io }
        guard put(0, one) else { return .io }
        let f = d.flush()
        return f == .success || f == .unsupported ? .ok : .io
    }
}
