import SwiftOSDriverCore

/// The kernel's view of the `SWBOOT01` record that the SwiftOS bootloader
/// passes in x1. `BootHandoff` in SwiftOSBootCore writes the same layout.
public struct HandoffRecord {
    public static var magic: UInt64 { 0x3130_544f_4f42_5753 }
    /// Size of the original record.
    public static var baseSize: Int { 0xd0 }
    /// Size with the arena and the fields for handing control onward.
    public static var size: Int { 0x110 }
    /// Everything the kernel touches lies in its 39-bit address space.
    public static var addressLimit: UInt64 { 1 << 39 }

    public var memoryMap = MMIORange()
    public var descriptorSize = 0
    public var rsdp: UInt64 = 0
    public var deviceTree: UInt64 = 0
    public var smbios: UInt64 = 0
    public var framebuffer: BootFramebuffer?
    public var initrd = MMIORange()
    public var commandLine = MMIORange()
    public var image = MMIORange()
    public var exceptionLevel: UInt64 = 0
    public var psci = PSCIConduitKind.none
    public var gicDistributor: UInt64 = 0
    public var gicRedistributor: UInt64 = 0
    public var mmuWasOn = false
    /// Whole 2 MiB blocks that hold the image and all data listed here,
    /// except the framebuffer and firmware tables.
    public var arena = MMIORange()
    /// Kernel to start when this one finishes, and its device tree.
    public var nextEntry: UInt64 = 0
    public var nextTree: UInt64 = 0
    /// Buffers inside the arena that the next kernel receives.
    public var log = MMIORange()
    public var screen = MMIORange()

    public init() {}

    static func range(_ base: UInt64, _ length: UInt64) -> MMIORange? {
        if length == 0 { return MMIORange() }
        guard base != 0, base < addressLimit, length <= addressLimit - base else { return nil }
        return MMIORange(base: base, length: length)
    }

    public static func contains(_ outer: MMIORange, _ inner: MMIORange) -> Bool {
        inner.length == 0 || (inner.base >= outer.base && inner.length <= outer.length
            && inner.base - outer.base <= outer.length - inner.length)
    }

    /// Rejects a record whose ranges are malformed or lie outside the arena.
    /// An unusable framebuffer is dropped and the rest is kept.
    public init?(_ bytes: UnsafeRawBufferPointer) {
        func f(_ o: Int) -> UInt64 { Bytes.le64(bytes, o) ?? 0 }
        guard bytes.count >= Self.baseSize, f(0) == Self.magic,
              f(8) >= UInt64(Self.baseSize), f(8) <= 4096
        else { return nil }
        let extended = f(8) >= UInt64(Self.size) && bytes.count >= Self.size
        func x(_ o: Int) -> UInt64 { extended ? f(o) : 0 }

        guard let map = Self.range(f(0x10), f(0x18)), f(0x18) <= 16 << 20,
              let rd = Self.range(f(0x70), f(0x78)),
              let cl = Self.range(f(0x80), f(0x88)), f(0x88) <= 4096,
              let img = Self.range(f(0x90), f(0x98)), img.isValid,
              f(0xa0) == 1 || f(0xa0) == 2,
              let conduit = PSCIConduitKind(rawValue: UInt8(truncatingIfNeeded: min(f(0xa8), 255))),
              let ar = Self.range(x(0xd0), x(0xd8)),
              let lg = Self.range(x(0xf0), x(0xf8)), let sc = Self.range(x(0x100), x(0x108))
        else { return nil }
        if map.isValid {
            guard f(0x20) >= 40, f(0x20) <= 4096, map.length % f(0x20) == 0 else { return nil }
        }
        if ar.isValid {
            let block: UInt64 = 2 << 20
            guard ar.base & (block - 1) == 0, ar.length & (block - 1) == 0, ar.length <= 1 << 30,
                  Self.contains(ar, map), Self.contains(ar, rd), Self.contains(ar, cl),
                  Self.contains(ar, img), Self.contains(ar, lg), Self.contains(ar, sc),
                  f(0x30) == 0 || Self.contains(ar, MMIORange(base: f(0x30), length: 40))
            else { return nil }
        } else if lg.isValid || sc.isValid {
            return nil
        }
        let next = x(0xe0), tree = x(0xe8)
        guard next & 3 == 0, next < Self.addressLimit, tree & 7 == 0, tree < Self.addressLimit,
              next == 0 || (tree != 0 && !ar.overlaps(MMIORange(base: next, length: 4)))
        else { return nil }

        memoryMap = map; descriptorSize = Int(f(0x20))
        rsdp = f(0x28); deviceTree = f(0x30); smbios = f(0x38)
        if let fb = Self.range(f(0x40), f(0x48)), fb.isValid, f(0x50) <= 16384, f(0x58) <= 16384,
           f(0x60) <= 65536, f(0x68) <= 1 {
            framebuffer = BootFramebuffer(base: fb.base, size: fb.length, width: UInt32(f(0x50)),
                                          height: UInt32(f(0x58)), strideInPixels: UInt32(f(0x60)),
                                          pixelFormat: UInt32(f(0x68)))
            if let b = framebuffer, b.range.overlaps(ar) { framebuffer = nil }
        }
        initrd = rd; commandLine = cl; image = img
        exceptionLevel = f(0xa0); psci = conduit
        gicDistributor = f(0xb0); gicRedistributor = f(0xb8)
        mmuWasOn = f(0xc8) & 1 != 0
        arena = ar; nextEntry = next; nextTree = tree; log = lg; screen = sc
    }
}

/// Space-separated `key=value` and bare `key` options from a command line.
public struct BootOptions {
    let bytes: UnsafeRawBufferPointer

    public init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    /// The value for `key`, empty for a bare key, or nil when absent.
    public func value(_ key: StaticString) -> UnsafeRawBufferPointer? {
        let k = Bytes.view(key)
        var found: UnsafeRawBufferPointer?
        var i = 0
        while i < bytes.count {
            while i < bytes.count && bytes[i] == 32 { i += 1 }
            let s = i
            while i < bytes.count && bytes[i] != 32 && bytes[i] != 0 { i += 1 }
            let word = UnsafeRawBufferPointer(rebasing: bytes[s..<i])
            if Bytes.hasPrefix(word, key) {
                if word.count == k.count { found = UnsafeRawBufferPointer(start: nil, count: 0) }
                else if word[k.count] == 61 { found = UnsafeRawBufferPointer(rebasing: word[(k.count + 1)...]) }
            }
            if i < bytes.count && bytes[i] == 0 { break }
        }
        return found
    }

    public func has(_ key: StaticString) -> Bool { value(key) != nil }

    public func `is`(_ key: StaticString, _ expected: StaticString) -> Bool {
        guard let v = value(key) else { return false }
        return Bytes.equal(v, expected)
    }

    public func number(_ key: StaticString) -> UInt64? {
        guard let v = value(key), v.count > 0, v.count <= 9 else { return nil }
        var n: UInt64 = 0
        var i = 0
        while i < v.count {
            guard v[i] >= 48, v[i] <= 57 else { return nil }
            n = n * 10 + UInt64(v[i] - 48)
            i += 1
        }
        return n
    }
}
