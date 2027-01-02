import SwiftOSDriverCore

public struct PCIAddress: Equatable {
    public var segment: UInt16
    public var bus: UInt8
    public var device: UInt8
    public var function: UInt8

    public init(segment: UInt16, bus: UInt8, device: UInt8, function: UInt8) {
        self.segment = segment
        self.bus = bus
        self.device = device & 0x1f
        self.function = function & 0x7
    }

    public var packed: UInt64 {
        UInt64(segment) << 16 | UInt64(requesterID)
    }

    public var requesterID: UInt16 {
        UInt16(bus) << 8 | UInt16(device) << 3 | UInt16(function)
    }

    /// ECAM address of this function's configuration space.
    public func ecamAddress(in window: PCISegmentWindow) -> UInt64? {
        guard segment == window.segment, bus >= window.startBus, bus <= window.endBus else {
            return nil
        }
        return window.base + UInt64(requesterID) << 12
    }
}

public protocol PCIConfigAccess {
    mutating func read32(_ address: PCIAddress, _ offset: UInt16) -> UInt32
}

public struct PCIFunction: Equatable {
    public var address: PCIAddress
    public var vendorID: UInt16
    public var deviceID: UInt16
    public var classCode: UInt32
    public var revision: UInt8
    public var isBridge: Bool
    public var secondaryBus: UInt8
    /// Base of the first memory BAR assigned by firmware, or zero.
    public var firstMemoryBAR: UInt64
    public var parentBus: UInt8?
    public var multifunction: Bool

    public var descriptor: DeviceDescriptor {
        HardwareCatalog.classified(DeviceDescriptor(
            identity: .pci(vendor: vendorID, device: deviceID, classCode: classCode),
            dma: DMARequirements(translation: .identity, streamID: UInt32(address.requesterID)),
            location: address.packed
        ))
    }
}

/// Read-only enumeration of a firmware-configured PCI hierarchy. It follows
/// bridges from the root bus and never writes configuration space.
public enum PCIEnumerator {
    public static func enumerate<A: PCIConfigAccess>(
        _ window: PCISegmentWindow,
        access: inout A,
        limit: Int = 256,
        _ body: (PCIFunction) -> Void
    ) -> Int {
        // Breadth-first queue of buses; each bus is visited at most once.
        var queue = BusQueue()
        queue.push(window.startBus, parent: nil)
        var found = 0
        while let (bus, parent) = queue.pop() {
            var device: UInt8 = 0
            while device < 32 {
                defer { device += 1 }
                var function: UInt8 = 0
                var functions: UInt8 = 1
                while function < functions {
                    defer { function += 1 }
                    let address = PCIAddress(segment: window.segment, bus: bus, device: device, function: function)
                    guard let entry = inspect(address, parentBus: parent, access: &access) else { continue }
                    if function == 0 && entry.multifunction { functions = 8 }
                    if entry.isBridge && entry.secondaryBus > bus && entry.secondaryBus <= window.endBus {
                        queue.push(entry.secondaryBus, parent: bus)
                    }
                    guard found < limit else { return found }
                    body(entry)
                    found += 1
                }
            }
        }
        return found
    }

    public static func inspect<A: PCIConfigAccess>(
        _ address: PCIAddress, parentBus: UInt8? = nil, access: inout A
    ) -> PCIFunction? {
        let id = access.read32(address, 0x00)
        let vendor = UInt16(truncatingIfNeeded: id)
        // 0x0001 signals a configuration retry on newer root ports.
        if vendor == 0xffff || vendor == 0 || vendor == 0x0001 { return nil }
        let classWord = access.read32(address, 0x08)
        let header = UInt8(truncatingIfNeeded: access.read32(address, 0x0c) >> 16)
        let layout = header & 0x7f
        return PCIFunction(
            address: address, vendorID: vendor,
            deviceID: UInt16(truncatingIfNeeded: id >> 16),
            classCode: classWord >> 8,
            revision: UInt8(truncatingIfNeeded: classWord),
            isBridge: layout == 1,
            secondaryBus: layout == 1 ? UInt8(truncatingIfNeeded: access.read32(address, 0x18) >> 8) : 0,
            firstMemoryBAR: layout <= 1 ? firstMemoryBAR(address, count: layout == 1 ? 2 : 6, &access) : 0,
            parentBus: parentBus,
            multifunction: header & 0x80 != 0
        )
    }

    static func firstMemoryBAR<A: PCIConfigAccess>(_ address: PCIAddress, count: Int, _ access: inout A) -> UInt64 {
        var index = 0
        while index < count {
            let offset = UInt16(0x10 + index * 4)
            let low = access.read32(address, offset)
            if low & 1 == 0 {
                var base = UInt64(low & ~0xf)
                let wide = (low >> 1) & 3 == 2
                if wide {
                    guard index + 1 < count else { return 0 }
                    base |= UInt64(access.read32(address, offset + 4)) << 32
                    index += 1
                }
                if base != 0 { return base }
            }
            index += 1
        }
        return 0
    }
}

/// Fixed 256-entry bus queue with a visited bitmap.
struct BusQueue {
    typealias Words = (UInt64, UInt64, UInt64, UInt64)
    typealias Block = (Words, Words, Words, Words)
    var visited: Words = (0, 0, 0, 0)
    // Two bytes per entry: bus and parent. 512 bytes.
    var items: (Block, Block, Block, Block) = (
        ((0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0)),
        ((0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0)),
        ((0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0)),
        ((0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0))
    )
    var head = 0
    var tail = 0

    mutating func push(_ bus: UInt8, parent: UInt8?) {
        let fresh = withUnsafeMutableBytes(of: &visited) { bits -> Bool in
            let mask = UInt8(1) << (bus % 8)
            if bits[Int(bus / 8)] & mask != 0 { return false }
            bits[Int(bus / 8)] |= mask
            return true
        }
        guard fresh else { return }
        let slot = tail * 2
        withUnsafeMutableBytes(of: &items) {
            $0[slot] = bus
            $0[slot + 1] = parent ?? bus
        }
        tail += 1
    }

    mutating func pop() -> (UInt8, UInt8?)? {
        guard head < tail else { return nil }
        let slot = head * 2
        head += 1
        return withUnsafeBytes(of: items) { b in
            (b[slot], b[slot] == b[slot + 1] ? nil : b[slot + 1])
        }
    }
}
