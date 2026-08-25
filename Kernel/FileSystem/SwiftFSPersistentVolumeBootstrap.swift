enum SwiftFSPersistentVolumeState: UInt8, Equatable {
    case mounted = 1
    case formatted = 2
}

enum SwiftFSPersistentVolumeBootstrapFailure: Equatable {
    case mount(SwiftFSMountFailure)
    case nonblankMediaWithoutValidSuperblock
    case blankProbe(BlockDeviceBlankProbeResult)
    case format(SwiftFSFormatFailure)
    case postFormatMount(SwiftFSMountFailure)
}

enum SwiftFSPersistentVolumeBootstrapResult<Device: BlockDevice> {
    case ready(
        provider: SwiftFSPersistentProvider<Device>,
        state: SwiftFSPersistentVolumeState
    )
    case failure(SwiftFSPersistentVolumeBootstrapFailure)
}

/// Opens one bounded filesystem authority and formats it only after both
/// superblocks, every inferred metadata block, and the leading block of each
/// data bank are zero. This deliberately bounded proof detects surviving
/// SwiftFS metadata after both superblocks are lost without scanning an entire
/// potentially large user-data partition. Bytes elsewhere in either data bank
/// are not claimed to have been inspected.
///
/// The same routine is used regardless of whether `Device` ultimately reaches
/// VirtIO, SDHCI, RAM, or another block transport.
enum SwiftFSPersistentVolumeBootstrap {
    static func openOrFormatBlank<Device: BlockDevice>(
        _ suppliedDevice: Device,
        volumeIdentifier: VFSVolumeIdentifier,
        nodeCapacity: UInt32,
        accessMode: SwiftFSAccessMode = .readWrite,
        scratch: UnsafeMutableRawBufferPointer
    ) -> SwiftFSPersistentVolumeBootstrapResult<Device> {
        switch SwiftFSPersistentProvider<Device>.mount(
            suppliedDevice,
            expectedVolumeIdentifier: volumeIdentifier,
            accessMode: accessMode,
            scratch: scratch
        ) {
        case .mounted(let provider):
            return .ready(provider: provider, state: .mounted)
        case .failure(let failure):
            guard failure == .noValidSuperblock else {
                return .failure(.mount(failure))
            }
        }

        var device = suppliedDevice
        guard let layout = SwiftFSLayout(
                  geometry: device.geometry,
                  nodeCapacity: nodeCapacity
              )
        else { return .failure(.format(.invalidLayout)) }

        switch probeBlankFormatRegion(&device, layout: layout, scratch: scratch) {
        case .blank:
            guard accessMode == .readWrite else {
                return .failure(.mount(.noValidSuperblock))
            }
        case .containsData:
            return .failure(.nonblankMediaWithoutValidSuperblock)
        case .invalidScratch:
            return .failure(.blankProbe(.invalidScratch))
        case .readFailed(let block, let result):
            return .failure(
                .blankProbe(.readFailed(block: block, result: result))
            )
        }

        switch SwiftFSPersistentProvider<Device>.format(
            &device,
            volumeIdentifier: volumeIdentifier,
            nodeCapacity: nodeCapacity,
            scratch: scratch
        ) {
        case .formatted:
            break
        case .failure(let failure):
            return .failure(.format(failure))
        }

        switch SwiftFSPersistentProvider<Device>.mount(
            device,
            expectedVolumeIdentifier: volumeIdentifier,
            accessMode: accessMode,
            scratch: scratch
        ) {
        case .mounted(let provider):
            return .ready(provider: provider, state: .formatted)
        case .failure(let failure):
            return .failure(.postFormatMount(failure))
        }
    }

    private static func probeBlankFormatRegion<Device: BlockDevice>(
        _ device: inout Device,
        layout: SwiftFSLayout,
        scratch: UnsafeMutableRawBufferPointer
    ) -> BlockDeviceBlankProbeResult {
        // Both metadata banks are contiguous between the superblocks and the
        // first data bank. Include the first data header in that same bounded
        // prefix, then inspect the other bank's leading header separately.
        let prefix = BlockDeviceBlankProbe.firstBlocks(
            &device,
            blockCount: layout.dataBank0StartBlock + 1,
            scratch: scratch
        )
        guard prefix == .blank else { return prefix }

        let block = layout.dataBank1StartBlock
        let read = device.readBlock(at: block, into: scratch)
        guard read == .success else {
            return .readFailed(block: block, result: read)
        }
        var byteIndex = 0
        while byteIndex < layout.logicalBlockByteCount {
            if scratch[byteIndex] != 0 { return .containsData }
            byteIndex += 1
        }
        return .blank
    }
}
