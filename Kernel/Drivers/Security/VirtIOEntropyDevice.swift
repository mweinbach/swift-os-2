import SwiftOSDriverCore

/// Polled VirtIO 1.x entropy device (device ID 4) on an MMIO transport.
/// `storage` is one coherent, identity-addressable 4 KiB page whose device
/// address is `deviceAddress`.
struct VirtIOEntropyDevice<Registers: RegisterAccess>: EntropySource {
    static var deviceID: UInt32 { 4 }
    static var storageByteCount: Int { 4096 }

    private enum Register {
        static var magic: UInt64 { 0x00 }
        static var version: UInt64 { 0x04 }
        static var deviceID: UInt64 { 0x08 }
        static var deviceFeatures: UInt64 { 0x10 }
        static var deviceFeaturesSelect: UInt64 { 0x14 }
        static var driverFeatures: UInt64 { 0x20 }
        static var driverFeaturesSelect: UInt64 { 0x24 }
        static var queueSelect: UInt64 { 0x30 }
        static var queueMaximum: UInt64 { 0x34 }
        static var queueSize: UInt64 { 0x38 }
        static var queueReady: UInt64 { 0x44 }
        static var queueNotify: UInt64 { 0x50 }
        static var interruptStatus: UInt64 { 0x60 }
        static var interruptAcknowledge: UInt64 { 0x64 }
        static var status: UInt64 { 0x70 }
        static var descriptors: UInt64 { 0x80 }
        static var available: UInt64 { 0x90 }
        static var used: UInt64 { 0xa0 }
    }

    private static var queueSize: UInt16 { 2 }
    private static var availableOffset: Int { 0x40 }
    private static var usedOffset: Int { 0x80 }
    private static var bufferOffset: Int { 0x100 }
    private static var bufferCapacity: Int { 256 }

    enum StartResult: Equatable {
        case ready
        /// Rejected before the device saw any memory.
        case unsupported
        /// The device may hold the queue address; keep the page reserved.
        case quarantined
    }

    private var registers: Registers
    private let storage: UnsafeMutableRawBufferPointer
    private let deviceAddress: UInt64
    private let pollLimit: Int
    private var index: UInt16 = 0
    private var running = false

    init?(
        registers: Registers,
        storage: UnsafeMutableRawBufferPointer,
        deviceAddress: UInt64,
        pollLimit: Int = 20_000_000
    ) {
        guard registers.apertureByteCount >= 0x100,
              storage.count >= Self.storageByteCount,
              Int(bitPattern: storage.baseAddress) & 0xf == 0,
              deviceAddress & 0xf == 0, pollLimit > 0
        else { return nil }
        self.registers = registers
        self.storage = storage
        self.deviceAddress = deviceAddress
        self.pollLimit = pollLimit
    }

    var kind: EntropySourceKind { .paravirtual }

    mutating func start() -> StartResult {
        guard !running,
              registers.read32(Register.magic) == 0x7472_6976,
              registers.read32(Register.version) == 2,
              registers.read32(Register.deviceID) == Self.deviceID
        else { return .unsupported }

        guard reset() else { return .unsupported }
        registers.write32(1, Register.status)
        registers.write32(3, Register.status)
        registers.write32(1, Register.deviceFeaturesSelect)
        // VIRTIO_F_VERSION_1 is bit 32.
        guard registers.read32(Register.deviceFeatures) & 1 != 0 else {
            registers.write32(0x80, Register.status)
            return .unsupported
        }
        registers.write32(0, Register.driverFeaturesSelect)
        registers.write32(0, Register.driverFeatures)
        registers.write32(1, Register.driverFeaturesSelect)
        registers.write32(1, Register.driverFeatures)
        registers.write32(0xb, Register.status)
        guard registers.read32(Register.status) & 0x8 != 0 else {
            registers.write32(0x80, Register.status)
            return .unsupported
        }
        registers.write32(0, Register.queueSelect)
        guard registers.read32(Register.queueReady) == 0,
              registers.read32(Register.queueMaximum) >= UInt32(Self.queueSize)
        else {
            registers.write32(0x80, Register.status)
            return .unsupported
        }

        Bytes.wipe(storage)
        index = 0
        // VIRTQ_AVAIL_F_NO_INTERRUPT: this driver polls.
        Bytes.putLE(1, width: 2, into: storage, at: Self.availableOffset)
        registers.barrier()
        registers.write32(UInt32(Self.queueSize), Register.queueSize)
        setAddress(Register.descriptors, 0)
        setAddress(Register.available, Self.availableOffset)
        setAddress(Register.used, Self.usedOffset)
        registers.write32(1, Register.queueReady)
        registers.write32(0xf, Register.status)
        registers.barrier()
        guard registers.read32(Register.status) & 0xc0 == 0 else {
            return reset() ? .unsupported : .quarantined
        }
        running = true
        return .ready
    }

    /// Returns true when the device has released the queue page.
    mutating func stop() -> Bool {
        running = false
        guard reset() else { return false }
        Bytes.wipe(storage)
        return true
    }

    private mutating func reset() -> Bool {
        registers.write32(0, Register.status)
        var polls = 0
        while registers.read32(Register.status) != 0 {
            polls += 1
            if polls >= pollLimit { return false }
            registers.relax()
        }
        return true
    }

    private mutating func setAddress(_ register: UInt64, _ offset: Int) {
        let address = deviceAddress + UInt64(offset)
        registers.write32(UInt32(truncatingIfNeeded: address), register)
        registers.write32(UInt32(truncatingIfNeeded: address >> 32), register + 4)
    }

    private mutating func fail() -> EntropyRead {
        running = false
        registers.write32(0x80, Register.status)
        return .fault
    }

    mutating func read(into output: UnsafeMutableRawBufferPointer) -> EntropyRead {
        guard running else { return .unavailable }
        let length = min(output.count, Self.bufferCapacity)
        guard length > 0 else { return .filled(byteCount: 0) }
        let view = UnsafeRawBufferPointer(storage)

        Bytes.putLE(deviceAddress + UInt64(Self.bufferOffset), width: 8, into: storage, at: 0)
        Bytes.putLE(UInt64(length), width: 4, into: storage, at: 8)
        Bytes.putLE(2, width: 2, into: storage, at: 12) // VIRTQ_DESC_F_WRITE
        Bytes.putLE(0, width: 2, into: storage, at: 14)
        let slot = Int(index % Self.queueSize)
        Bytes.putLE(0, width: 2, into: storage, at: Self.availableOffset + 4 + slot * 2)
        registers.barrier()
        let next = index &+ 1
        storage.storeBytes(of: next, toByteOffset: Self.availableOffset + 2, as: UInt16.self)
        registers.barrier()
        registers.write32(0, Register.queueNotify)

        var polls = 0
        while true {
            registers.barrier()
            let used = view.load(fromByteOffset: Self.usedOffset + 2, as: UInt16.self)
            if used == next { break }
            if used != index || registers.read32(Register.status) & 0x40 != 0 { return fail() }
            polls += 1
            if polls >= pollLimit { return fail() }
            registers.relax()
        }
        registers.barrier()
        let element = Self.usedOffset + 4 + slot * 8
        let id = Bytes.le32(view, element) ?? 1
        let written = Int(Bytes.le32(view, element + 4) ?? 0)
        guard id == 0, written <= length else { return fail() }
        index = next

        let pending = registers.read32(Register.interruptStatus)
        if pending != 0 { registers.write32(pending, Register.interruptAcknowledge) }

        let buffer = UnsafeMutableRawBufferPointer(
            rebasing: storage[Self.bufferOffset..<(Self.bufferOffset + length)]
        )
        Bytes.copy(UnsafeRawBufferPointer(start: buffer.baseAddress, count: written), into: output)
        Bytes.wipe(buffer)
        return .filled(byteCount: written)
    }
}
