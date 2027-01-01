import SwiftOSDriverCore

public enum BootImageKind: UInt8 {
    /// PE32+ EFI application, started through firmware.
    case efi
    /// AArch64 ELF executable placed at its physical addresses.
    case elf
    /// Arm64 Linux `Image` header.
    case linux
    /// Relocatable SwiftOS kernel with a table of address fixups.
    case swiftos
    /// Headerless code placed at an address the slot names.
    case raw

    public var label: StaticString {
        switch self {
        case .efi: return "efi"
        case .elf: return "elf"
        case .linux: return "linux"
        case .swiftos: return "swiftos"
        case .raw: return "raw"
        }
    }
}

public struct BootSegment {
    public var fileOffset: Int
    public var fileSize: Int
    public var address: UInt64
    public var memorySize: UInt64
}

/// Where a payload goes in memory and where execution starts.
public struct BootImage {
    public static var maximumSize: UInt64 { 1 << 30 }
    /// "SWKERN01" at offset 8. The header continues with the link address,
    /// the memory span, and the offset and count of 32-bit fixup offsets.
    /// Each fixup names a 64-bit word that holds a link-time address.
    public static var swiftosMagic: UInt64 { 0x3130_4e52_454b_5753 }
    static var block: UInt64 { 2 << 20 }

    public let kind: BootImageKind
    public let bytes: BootBytes
    /// Lowest address the image occupies. For `.linux` and unplaced `.raw`
    /// images this is an offset from a base the loader chooses.
    public let base: UInt64
    public let span: UInt64
    public let entry: UInt64
    public let relocatable: Bool
    private var linked: UInt64 = 0
    private var content = 0
    private var table = 0
    private var stride = 0
    private var count = 0

    public static func kind(of b: BootBytes) -> BootImageKind {
        if Bytes.le32(b, 0) == 0x464c_457f { return .elf }
        if Bytes.le16(b, 0) == 0x5a4d { return .efi }
        if Bytes.le32(b, 0x38) == 0x644d_5241 { return .linux }
        if Bytes.le64(b, 8) == swiftosMagic { return .swiftos }
        return .raw
    }

    /// Reads an Arm64 Linux header even when the image also has an EFI stub.
    public init?(linux b: BootBytes) {
        guard Bytes.le32(b, 0x38) == 0x644d_5241 else { return nil }
        self.init(b, as: .linux)
    }

    public init?(_ b: BootBytes, load: UInt64? = nil, entryOffset: UInt64 = 0) {
        self.init(b, as: Self.kind(of: b), load: load, entryOffset: entryOffset)
    }

    init?(_ b: BootBytes, as kind: BootImageKind, load: UInt64? = nil, entryOffset: UInt64 = 0) {
        guard b.count > 0, UInt64(b.count) <= Self.maximumSize else { return nil }
        bytes = b
        self.kind = kind
        func u16(_ o: Int) -> UInt64 { UInt64(Bytes.le16(b, o) ?? 0) }
        func u32(_ o: Int) -> UInt64 { UInt64(Bytes.le32(b, o) ?? 0) }
        func u64(_ o: Int) -> UInt64 { Bytes.le64(b, o) ?? 0 }
        switch kind {
        case .efi:
            let pe = Int(u32(0x3c))
            guard b.count >= 0x40, pe >= 0x40, Bytes.fits(b.count, at: pe, length: 24 + 112),
                  u32(pe) == 0x4550, u16(pe + 4) == 0xaa64, u16(pe + 24) == 0x20b
            else { return nil }
            base = 0; span = u32(pe + 24 + 56); entry = u32(pe + 24 + 16); relocatable = true
        case .elf:
            // 64-bit little-endian AArch64 executable.
            guard b.count >= 64, b[4] == 2, b[5] == 1, u16(16) == 2 || u16(16) == 3, u16(18) == 183 else { return nil }
            let off = u64(32), size = u16(54), n = u16(56)
            guard size >= 56, n > 0, n <= 64, off <= UInt64(b.count),
                  Bytes.fits(b.count, at: Int(off), length: Int(size * n))
            else { return nil }
            table = Int(off); stride = Int(size); count = Int(n)
            var low = UInt64.max, high: UInt64 = 0
            var i = 0
            while i < count {
                let h = table + i * stride
                i += 1
                guard u32(h) == 1 else { continue }
                let fo = u64(h + 8), pa = u64(h + 24), fs = u64(h + 32), ms = u64(h + 40)
                if ms == 0 { continue }
                guard fs <= ms, ms <= Self.maximumSize, fo <= UInt64(b.count), fs <= UInt64(b.count) - fo,
                      pa <= UInt64.max - ms
                else { return nil }
                low = min(low, pa); high = max(high, pa + ms)
            }
            let e = u64(24)
            guard low < high, high - low <= Self.maximumSize, e >= low, e < high else { return nil }
            base = low; span = high - low; entry = e; relocatable = false
        case .linux:
            let offset = u64(8), declared = u64(16)
            let size = declared == 0 ? UInt64(b.count) : declared
            guard size >= UInt64(b.count), size <= Self.maximumSize, offset < 64 << 20 else { return nil }
            base = load ?? offset; span = size; entry = base; relocatable = load == nil
            guard base <= UInt64.max - size else { return nil }
        case .swiftos:
            let link = u64(0x10), size = u64(0x18), off = u64(0x20), n = u64(0x28)
            guard b.count >= 0x40, size > 0, size <= 256 << 20, size & (Self.block - 1) == 0,
                  off >= 0x40, off <= UInt64(b.count), off <= size, n <= 1 << 20,
                  Bytes.fits(b.count, at: Int(off), length: Int(n) * 4), link <= UInt64.max - size
            else { return nil }
            var i = 0
            while i < Int(n) {
                let at = u32(Int(off) + i * 4)
                guard at >= 0x40, at + 8 <= off else { return nil }
                i += 1
            }
            if let load, load & (Self.block - 1) != 0 || load > UInt64.max - size { return nil }
            linked = link; content = Int(off); table = Int(off); count = Int(n)
            base = load ?? 0; span = size; entry = base; relocatable = load == nil
        case .raw:
            guard entryOffset < UInt64(b.count), entryOffset & 3 == 0 else { return nil }
            base = load ?? 0; span = UInt64(b.count); relocatable = load == nil
            guard base <= UInt64.max - span else { return nil }
            entry = base + entryOffset
        }
    }

    /// Visits the pieces to copy. Addresses are relative to the same origin
    /// as `base`.
    public func forEachSegment(_ body: (BootSegment) -> Void) {
        if kind == .swiftos {
            body(BootSegment(fileOffset: 0, fileSize: content, address: base, memorySize: span))
            return
        }
        guard kind == .elf else {
            body(BootSegment(fileOffset: 0, fileSize: bytes.count, address: base, memorySize: span))
            return
        }
        var i = 0
        while i < count {
            let h = table + i * stride
            i += 1
            let ms = Bytes.le64(bytes, h + 40) ?? 0
            guard Bytes.le32(bytes, h) == 1, ms > 0 else { continue }
            body(BootSegment(fileOffset: Int(Bytes.le64(bytes, h + 8) ?? 0), fileSize: Int(Bytes.le64(bytes, h + 32) ?? 0),
                             address: Bytes.le64(bytes, h + 24) ?? 0, memorySize: ms))
        }
    }

    /// Adjusts absolute addresses in a copy of the image that will run at
    /// `address`. Other kinds need no adjustment.
    public func relocate(_ copy: UnsafeMutableRawBufferPointer, to address: UInt64) {
        guard kind == .swiftos, copy.count >= content else { return }
        let delta = address &- linked
        var i = 0
        while i < count {
            let at = Int(Bytes.le32(bytes, table + i * 4) ?? 0)
            Bytes.putLE((Bytes.le64(bytes, at) ?? 0) &+ delta, width: 8, into: copy, at: at)
            i += 1
        }
    }
}

/// Record passed in x1 to a payload entered after ExitBootServices. Every
/// field is a little-endian 64-bit word. x0 holds the device tree or zero,
/// which keeps the Arm64 Linux convention intact.
///
///     0x00 magic "SWBOOT01"      0x08 record size
///     0x10 memory map address    0x18 memory map size
///     0x20 descriptor size       0x28 ACPI RSDP
///     0x30 device tree           0x38 SMBIOS entry point
///     0x40 framebuffer base      0x48 framebuffer size
///     0x50 width                 0x58 height
///     0x60 pixels per row        0x68 pixel format (0 RGBX, 1 BGRX)
///     0x70 initrd address        0x78 initrd size
///     0x80 command line address  0x88 command line length
///     0x90 image base            0x98 image size
///     0xa0 exception level       0xa8 PSCI conduit (0 none, 1 SMC, 2 HVC)
///     0xb0 GIC distributor       0xb8 GIC redistributor
///     0xc0 UEFI system table     0xc8 flags (bit 0: MMU left on)
///     0xd0 arena base            0xd8 arena size
///     0xe0 next kernel entry     0xe8 next kernel device tree
///     0xf0 log buffer            0xf8 log buffer size
///     0x100 screen buffer        0x108 screen buffer size
///
/// The fields from 0xd0 on are filled for SwiftOS kernels. The arena is a
/// run of whole 2 MiB blocks holding the image, this record, and the data
/// it points to. The next kernel, when present, is entered with the Arm64
/// Linux convention and receives both buffers as files in its initrd.
public struct BootHandoff {
    public static var magic: UInt64 { 0x3130_544f_4f42_5753 }
    public static var size: Int { 0x110 }

    public var memoryMap: UInt64 = 0, memoryMapSize: UInt64 = 0, descriptorSize: UInt64 = 0
    public var rsdp: UInt64 = 0, deviceTree: UInt64 = 0, smbios: UInt64 = 0
    public var framebuffer: UInt64 = 0, framebufferSize: UInt64 = 0
    public var width: UInt64 = 0, height: UInt64 = 0, stride: UInt64 = 0, format: UInt64 = 0
    public var initrd: UInt64 = 0, initrdSize: UInt64 = 0
    public var cmdline: UInt64 = 0, cmdlineSize: UInt64 = 0
    public var imageBase: UInt64 = 0, imageSize: UInt64 = 0
    public var exceptionLevel: UInt64 = 0, psci: UInt64 = 0
    public var gicDistributor: UInt64 = 0, gicRedistributor: UInt64 = 0
    public var systemTable: UInt64 = 0, flags: UInt64 = 0
    public var arena: UInt64 = 0, arenaSize: UInt64 = 0
    public var nextEntry: UInt64 = 0, nextTree: UInt64 = 0
    public var log: UInt64 = 0, logSize: UInt64 = 0
    public var screen: UInt64 = 0, screenSize: UInt64 = 0

    public init() {}

    @discardableResult
    public func write(into out: UnsafeMutableRawBufferPointer) -> Bool {
        guard out.count >= Self.size else { return false }
        var o = 0
        func put(_ v: UInt64) { Bytes.putLE(v, width: 8, into: out, at: o); o += 8 }
        put(Self.magic); put(UInt64(Self.size))
        put(memoryMap); put(memoryMapSize); put(descriptorSize)
        put(rsdp); put(deviceTree); put(smbios)
        put(framebuffer); put(framebufferSize); put(width); put(height); put(stride); put(format)
        put(initrd); put(initrdSize); put(cmdline); put(cmdlineSize)
        put(imageBase); put(imageSize); put(exceptionLevel); put(psci)
        put(gicDistributor); put(gicRedistributor); put(systemTable); put(flags)
        put(arena); put(arenaSize); put(nextEntry); put(nextTree)
        put(log); put(logSize); put(screen); put(screenSize)
        return true
    }
}
