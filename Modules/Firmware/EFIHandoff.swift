import SwiftOSDriverCore

public enum EFIMemoryKind: UInt8 {
    /// Free for the kernel after ExitBootServices.
    case usable
    /// Holds the loader or its data; reclaimable once handoff completes.
    case loader
    case acpiReclaimable
    case acpiNVS
    case runtime
    case mmio
    case reserved
}

public struct EFIMemoryRegion: Equatable {
    public var range: MMIORange
    public var kind: EFIMemoryKind
    public var rawType: UInt32
    public var attributes: UInt64
}

/// View over the descriptor array returned by GetMemoryMap.
public struct EFIMemoryMap {
    let bytes: UnsafeRawBufferPointer
    let stride: Int

    public init?(bytes: UnsafeRawBufferPointer, descriptorSize: Int) {
        guard descriptorSize >= 40, descriptorSize <= 4096, bytes.count >= descriptorSize,
              bytes.count % descriptorSize == 0
        else { return nil }
        self.bytes = bytes
        stride = descriptorSize
    }

    public var count: Int { bytes.count / stride }

    public func region(at index: Int) -> EFIMemoryRegion? {
        guard index >= 0, index < count else { return nil }
        let o = index * stride
        let type = Bytes.le32(bytes, o) ?? 0
        let base = Bytes.le64(bytes, o + 8) ?? 0
        let pages = Bytes.le64(bytes, o + 24) ?? 0
        let attributes = Bytes.le64(bytes, o + 32) ?? 0
        guard pages > 0, pages <= UInt64.max >> 12 else { return nil }
        let range = MMIORange(base: base, length: pages << 12)
        guard range.isValid else { return nil }
        var kind: EFIMemoryKind
        switch type {
        case 1, 2: kind = .loader
        case 3, 4, 7: kind = .usable
        case 5, 6: kind = .runtime
        case 9: kind = .acpiReclaimable
        case 10: kind = .acpiNVS
        case 11, 12: kind = .mmio
        default: kind = .reserved
        }
        if attributes & (1 << 63) != 0 && kind != .mmio { kind = .runtime }
        // EFI_MEMORY_SP marks special-purpose memory the OS must not adopt.
        if attributes & 0x40000 != 0 && kind == .usable { kind = .reserved }
        return EFIMemoryRegion(range: range, kind: kind, rawType: type, attributes: attributes)
    }

    public func totalBytes(_ kind: EFIMemoryKind) -> UInt64 {
        var total: UInt64 = 0
        var index = 0
        while index < count {
            if let r = region(at: index), r.kind == kind {
                let sum = total.addingReportingOverflow(r.range.length)
                total = sum.overflow ? UInt64.max : sum.partialValue
            }
            index += 1
        }
        return total
    }

    /// Whether `[address, address+length)` lies inside readable RAM. Firmware
    /// tables may straddle adjacent descriptors of different RAM types.
    public func isReadableRAM(address: UInt64, length: UInt64) -> Bool {
        guard MMIORange(base: address, length: length).isValid else { return false }
        let end = address + length
        var cursor = address
        var steps = 0
        while cursor < end && steps <= count {
            var advanced = false
            var index = 0
            while index < count {
                if let r = region(at: index), r.range.base <= cursor,
                   cursor < r.range.base + r.range.length {
                    switch r.rawType {
                    case 1...7, 9, 10:
                        cursor = r.range.base + r.range.length
                        advanced = true
                    default:
                        return false
                    }
                    break
                }
                index += 1
            }
            if !advanced { return false }
            steps += 1
        }
        return cursor >= end
    }

    /// Lowest aligned usable placement for a kernel image.
    public func findPlacement(length: UInt64, alignment: UInt64, below limit: UInt64 = .max) -> UInt64? {
        guard length > 0, alignment > 0, alignment & (alignment - 1) == 0 else { return nil }
        var best: UInt64?
        var index = 0
        while index < count {
            defer { index += 1 }
            guard let r = region(at: index), r.kind == .usable, r.rawType == 7,
                  r.range.base <= UInt64.max - alignment
            else { continue }
            let start = (r.range.base + alignment - 1) & ~(alignment - 1)
            let end = min(r.range.base + r.range.length, limit)
            if start < end, length <= end - start, best == nil || start < best! {
                best = start
            }
        }
        return best
    }
}

public enum BootPixelFormat: UInt8 {
    case rgbx8888
    case bgrx8888
}

/// Linear framebuffer handed over by UEFI GOP.
public struct BootFramebuffer: Equatable {
    public var range: MMIORange
    public var width: UInt32
    public var height: UInt32
    public var strideInPixels: UInt32
    public var format: BootPixelFormat

    /// `pixelFormat` is the EFI_GRAPHICS_PIXEL_FORMAT value. Bit-mask and
    /// Blt-only modes have no directly usable layout here.
    public init?(
        base: UInt64, size: UInt64, width: UInt32, height: UInt32,
        strideInPixels: UInt32, pixelFormat: UInt32
    ) {
        switch pixelFormat {
        case 0: format = .rgbx8888
        case 1: format = .bgrx8888
        default: return nil
        }
        guard base != 0, base & 3 == 0, width > 0, height > 0, width <= 16384, height <= 16384,
              strideInPixels >= width, strideInPixels <= 65536
        else { return nil }
        let needed = UInt64(strideInPixels) * UInt64(height) * 4
        guard needed <= size else { return nil }
        range = MMIORange(base: base, length: needed)
        guard range.isValid else { return nil }
        self.width = width
        self.height = height
        self.strideInPixels = strideInPixels
    }
}
