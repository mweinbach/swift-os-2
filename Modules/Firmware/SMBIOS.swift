import SwiftOSDriverCore

public struct SMBIOSEntryPoint {
    public let tableAddress: UInt64
    public let tableLength: Int

    public init?(_ bytes: UnsafeRawBufferPointer) {
        if Bytes.hasPrefix(bytes, "_SM3_") {
            guard let length = Bytes.u8(bytes, 6), length >= 24,
                  ACPITable.checksum(bytes, length: Int(length)),
                  let size = Bytes.le32(bytes, 12), let address = Bytes.le64(bytes, 16)
            else { return nil }
            tableAddress = address
            tableLength = Int(size)
        } else if Bytes.hasPrefix(bytes, "_SM_") {
            guard let length = Bytes.u8(bytes, 5), length >= 0x1f,
                  ACPITable.checksum(bytes, length: Int(length)),
                  let size = Bytes.le16(bytes, 0x16), let address = Bytes.le32(bytes, 0x18)
            else { return nil }
            tableAddress = UInt64(address)
            tableLength = Int(size)
        } else {
            return nil
        }
        guard tableAddress != 0, tableLength >= 4, tableLength <= 4 << 20 else { return nil }
    }
}

/// Identity strings from SMBIOS. Serial numbers and UUIDs are deliberately
/// not collected.
public struct SMBIOSIdentity {
    public var biosVendor = SMBIOSIdentity.empty
    public var biosVersion = SMBIOSIdentity.empty
    public var manufacturer = SMBIOSIdentity.empty
    public var product = SMBIOSIdentity.empty
    public var version = SMBIOSIdentity.empty
    public var sku = SMBIOSIdentity.empty
    public var family = SMBIOSIdentity.empty
    public var boardProduct = SMBIOSIdentity.empty
    public var processorManufacturer = SMBIOSIdentity.empty
    public var processorVersion = SMBIOSIdentity.empty

    static var empty: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: nil, count: 0) }

    public init(table: UnsafeRawBufferPointer) {
        var offset = 0
        var structures = 0
        while structures < 4096, Bytes.fits(table.count, at: offset, length: 4) {
            let type = table[offset]
            let length = Int(table[offset + 1])
            guard length >= 4, Bytes.fits(table.count, at: offset, length: length) else { return }
            let strings = offset + length
            var end = strings
            while end + 1 < table.count && !(table[end] == 0 && table[end + 1] == 0) { end += 1 }
            guard end + 1 < table.count else { return }
            let base = offset

            func string(_ field: Int) -> UnsafeRawBufferPointer {
                guard field < length else { return Self.empty }
                var wanted = Int(table[base + field])
                guard wanted > 0 else { return Self.empty }
                var cursor = strings
                while cursor < end {
                    var stop = cursor
                    while stop < end && table[stop] != 0 { stop += 1 }
                    wanted -= 1
                    if wanted == 0 {
                        return Bytes.slice(table, at: cursor, length: stop - cursor) ?? Self.empty
                    }
                    cursor = stop + 1
                }
                return Self.empty
            }

            switch type {
            case 0:
                biosVendor = string(4)
                biosVersion = string(5)
            case 1:
                manufacturer = string(4)
                product = string(5)
                version = string(6)
                sku = string(0x19)
                family = string(0x1a)
            case 2:
                if boardProduct.count == 0 { boardProduct = string(5) }
            case 4:
                if processorVersion.count == 0 {
                    processorManufacturer = string(7)
                    processorVersion = string(0x10)
                }
            case 127:
                return
            default:
                break
            }
            offset = end + 2
            structures += 1
        }
    }

    public var board: KnownBoard {
        KnownBoard(manufacturer: manufacturer, product: product, version: version, family: family)
    }

    public var socFamily: SoCFamily {
        let named = SoCProfile.family(processorName: processorVersion)
        if named != .unknown { return named }
        return SoCProfile.family(processorName: processorManufacturer)
    }
}
