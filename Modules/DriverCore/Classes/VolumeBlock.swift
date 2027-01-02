/// A block device over caller memory. Copies address the same memory.
public struct VolumeRAMDisk: StorageDriver {
    public let memory: UnsafeMutableRawBufferPointer
    public let geometry: StorageGeometry

    /// Contents are kept as they are. A trailing partial block is unused.
    public init?(_ memory: UnsafeMutableRawBufferPointer, blockBytes: Int = 512, readOnly: Bool = false) {
        guard blockBytes >= 512, let g = StorageGeometry(blockBytes: blockBytes, blocks: UInt64(memory.count / blockBytes),
                                                         maxBlocks: max(1, (1 << 20) / blockBytes), readOnly: readOnly)
        else { return nil }
        self.memory = Bytes.part(memory, 0, Int(g.bytes)); geometry = g
    }

    public func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        let s = geometry.check(lba, bytes: out.count)
        guard s == .success else { return s }
        _ = Bytes.move(Bytes.part(Bytes.frozen(memory), Int(lba) * geometry.blockBytes, out.count), into: out)
        return .success
    }

    public func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        let s = geometry.check(lba, bytes: data.count)
        guard s == .success else { return s }
        _ = Bytes.move(data, into: memory, at: Int(lba) * geometry.blockBytes)
        return .success
    }

    public func flush() -> DriverStatus { .success }
}

/// A device kept at a stable address so several users share one instance.
/// Optionally a window onto part of it. Transfers are split to the
/// device's limit, and writes are refused unless `writable`.
public struct VolumeSharedDisk<D: StorageDriver>: StorageDriver {
    public let device: UnsafeMutablePointer<D>
    public let geometry: StorageGeometry
    public let start: UInt64

    public init?(_ device: UnsafeMutablePointer<D>, start: UInt64 = 0, blocks: UInt64? = nil, writable: Bool = false) {
        let g = device.pointee.geometry
        guard start < g.blocks else { return nil }
        let n = blocks ?? g.blocks - start
        guard n <= g.blocks - start,
              let w = StorageGeometry(blockBytes: g.blockBytes, blocks: n, maxBlocks: g.maxBlocks,
                                      readOnly: g.readOnly || !writable, removable: g.removable) else { return nil }
        self.device = device; geometry = w; self.start = start
    }

    var chunk: Int { min(geometry.maxBlocks, (1 << 30) / geometry.blockBytes) * geometry.blockBytes }

    public func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        var s = geometry.check(lba, bytes: out.count), o = 0
        while s == .success && o < out.count {
            let n = min(chunk, out.count - o)
            s = device.pointee.read(start + lba + UInt64(o / geometry.blockBytes), into: Bytes.part(out, o, n))
            o += n
        }
        return s
    }

    public func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        var s = geometry.check(lba, bytes: data.count), o = 0
        while s == .success && o < data.count {
            let n = min(chunk, data.count - o)
            s = device.pointee.write(start + lba + UInt64(o / geometry.blockBytes), from: Bytes.part(data, o, n))
            o += n
        }
        return s
    }

    public func flush() -> DriverStatus { geometry.readOnly ? .success : device.pointee.flush() }

    public func discard(_ lba: UInt64, blocks: UInt64) -> DriverStatus {
        guard !geometry.readOnly else { return .denied }
        guard blocks > 0, lba < geometry.blocks, blocks <= geometry.blocks - lba else { return .invalidArgument }
        return device.pointee.discard(start + lba, blocks: blocks)
    }

    public func health() -> StorageHealth? { device.pointee.health() }
}

/// Any of the devices a namespace may hold, as one type: a window on a
/// shared device, a RAM disk, or a container file.
public struct VolumeDisk<D: StorageDriver>: StorageDriver {
    enum Backing {
        case shared(VolumeSharedDisk<D>)
        case ram(VolumeRAMDisk)
        case file(VolumeFileDisk<D>)
    }
    let backing: Backing
    public let geometry: StorageGeometry

    /// A window on a shared device, read-only unless `writable`.
    public init?(shared device: UnsafeMutablePointer<D>, start: UInt64 = 0, blocks: UInt64? = nil, writable: Bool = false) {
        guard let d = VolumeSharedDisk(device, start: start, blocks: blocks, writable: writable) else { return nil }
        backing = .shared(d); geometry = d.geometry
    }

    public init(_ d: VolumeSharedDisk<D>) { backing = .shared(d); geometry = d.geometry }
    public init(_ d: VolumeRAMDisk) { backing = .ram(d); geometry = d.geometry }
    public init(_ d: VolumeFileDisk<D>) { backing = .file(d); geometry = d.geometry }

    public func read(_ lba: UInt64, into out: UnsafeMutableRawBufferPointer) -> DriverStatus {
        switch backing {
        case .shared(let d): return d.read(lba, into: out)
        case .ram(let d): return d.read(lba, into: out)
        case .file(let d): return d.read(lba, into: out)
        }
    }

    public func write(_ lba: UInt64, from data: UnsafeRawBufferPointer) -> DriverStatus {
        switch backing {
        case .shared(let d): return d.write(lba, from: data)
        case .ram(let d): return d.write(lba, from: data)
        case .file(let d): return d.write(lba, from: data)
        }
    }

    public func flush() -> DriverStatus {
        switch backing {
        case .shared(let d): return d.flush()
        case .ram(let d): return d.flush()
        case .file(let d): return d.flush()
        }
    }
}
