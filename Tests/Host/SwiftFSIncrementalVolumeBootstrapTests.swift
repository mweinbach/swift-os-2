private final class IncrementalBootstrapBlockDevice: BlockDevice {
    let geometry: BlockDeviceGeometry
    var bytes: [UInt8]
    private(set) var readCount = 0
    private(set) var writeCount = 0
    private(set) var synchronizeCount = 0
    private(set) var attemptedWriteBlocks: [UInt64] = []
    private(set) var synchronizationWriteCounts: [Int] = []
    var failedReadBlock: UInt64?
    var failedWriteOrdinal: Int?

    init(blockCount: UInt64, blockByteCount: Int = 512) {
        geometry = BlockDeviceGeometry(
            logicalBlockByteCount: blockByteCount,
            logicalBlockCount: blockCount
        )!
        bytes = [UInt8](
            repeating: 0,
            count: Int(blockCount) * blockByteCount
        )
    }

    var operationCount: Int {
        readCount + writeCount + synchronizeCount
    }

    func resetCounts() {
        readCount = 0
        writeCount = 0
        synchronizeCount = 0
        attemptedWriteBlocks.removeAll(keepingCapacity: true)
        synchronizationWriteCounts.removeAll(keepingCapacity: true)
    }

    func readBlock(
        at logicalBlock: UInt64,
        into output: UnsafeMutableRawBufferPointer
    ) -> BlockDeviceIOResult {
        readCount += 1
        if logicalBlock == failedReadBlock { return .transportFailure }
        guard logicalBlock < geometry.logicalBlockCount else {
            return .invalidBlock
        }
        guard output.count >= geometry.logicalBlockByteCount,
              let destination = output.baseAddress
        else { return .invalidBuffer }
        let offset = Int(logicalBlock) * geometry.logicalBlockByteCount
        bytes.withUnsafeBytes { source in
            destination.copyMemory(
                from: source.baseAddress!.advanced(by: offset),
                byteCount: geometry.logicalBlockByteCount
            )
        }
        return .success
    }

    func writeBlock(
        at logicalBlock: UInt64,
        from input: UnsafeRawBufferPointer
    ) -> BlockDeviceIOResult {
        writeCount += 1
        attemptedWriteBlocks.append(logicalBlock)
        if writeCount == failedWriteOrdinal { return .transportFailure }
        guard logicalBlock < geometry.logicalBlockCount else {
            return .invalidBlock
        }
        guard input.count >= geometry.logicalBlockByteCount,
              let source = input.baseAddress
        else { return .invalidBuffer }
        let offset = Int(logicalBlock) * geometry.logicalBlockByteCount
        bytes.withUnsafeMutableBytes { destination in
            destination.baseAddress!.advanced(by: offset).copyMemory(
                from: source,
                byteCount: geometry.logicalBlockByteCount
            )
        }
        return .success
    }

    func synchronize() -> BlockDeviceIOResult {
        synchronizeCount += 1
        synchronizationWriteCounts.append(writeCount)
        return .success
    }

    func corrupt(block: UInt64, byteOffset: Int) {
        bytes[Int(block) * geometry.logicalBlockByteCount + byteOffset] ^= 0x80
    }
}

@main
struct SwiftFSIncrementalVolumeBootstrapTests {
    private typealias Device = IncrementalBootstrapBlockDevice
    private typealias Provider = SwiftFSPersistentProvider<Device>
    private typealias Bootstrap = SwiftFSIncrementalVolumeBootstrap<Device>

    static func main() {
        boundsEveryCooperativeStepAndRemounts()
        preservesCorruptNonblankMedia()
        fallsBackFromTheNewestTornSnapshot()
        refusesToFormatBlankMediaWhenReadOnly()
        boundsSparseSnapshotValidationByOccupiedSlots()
        preservesMediaWhenBothSuperblocksAreLost()
        rejectsBoundedMetadataAndDataSignatures()
        reportsBoundedBlankProbeFailuresWithoutWrites()
        rejectsNodeIncarnationsBeyondTheCommittedSnapshot()
        recoversTheOlderSnapshotAfterAFutureNodeIncarnation()
        elidesPreverifiedEmptyMetadataWrites()
        preservesFirstFormatPublicationBarriersOnWriteFailures()
        print("incremental SwiftFS bootstrap host tests: 12 groups passed")
    }

    private static func boundsEveryCooperativeStepAndRemounts() {
        let device = Device(blockCount: 80)
        withScratch { scratch in
            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(71),
                nodeCapacity: 8,
                scratch: scratch
            )
            var formatted = requireReady(
                &bootstrap,
                device: device,
                expectedState: .formatted
            )
            expect(device.writeCount > 0, "blank media was not formatted")
            expect(
                device.synchronizeCount == 3,
                "format did not preserve its three durability barriers"
            )
            guard case .metadata(let root) = formatted.metadata(
                      for: formatted.rootNodeIdentifier
                  ), root.kind == .directory
            else { fail("formatted provider root unavailable") }

            device.resetCounts()
            var remount = Bootstrap(
                device: device,
                volumeIdentifier: volume(71),
                nodeCapacity: 8,
                scratch: scratch
            )
            _ = requireReady(
                &remount,
                device: device,
                expectedState: .mounted
            )
            expect(device.writeCount == 0, "remount rewrote valid media")
            expect(
                device.synchronizeCount == 0,
                "remount synchronized unchanged media"
            )
        }
    }

    private static func preservesCorruptNonblankMedia() {
        let device = Device(blockCount: 80)
        withScratch { scratch in
            var formatter = device
            guard case .formatted = Provider.format(
                      &formatter,
                      volumeIdentifier: volume(72),
                      nodeCapacity: 8,
                      scratch: scratch
                  )
            else { fail("corrupt-media fixture format") }
            device.corrupt(block: 0, byteOffset: 124)
            let before = device.bytes
            device.resetCounts()

            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(72),
                nodeCapacity: 8,
                scratch: scratch
            )
            let failure = requireFailure(&bootstrap, device: device)
            guard failure == .nonblankMediaWithoutValidSuperblock else {
                fail("corrupt nonblank media had the wrong failure")
            }
            expect(device.bytes == before, "corrupt media was modified")
            expect(device.writeCount == 0, "corrupt media was reformatted")
            expect(
                device.synchronizeCount == 0,
                "corrupt media was synchronized"
            )
        }
    }

    private static func fallsBackFromTheNewestTornSnapshot() {
        let device = Device(blockCount: 80)
        let layout = SwiftFSLayout(
            geometry: device.geometry,
            nodeCapacity: 8
        )!
        withScratch { scratch in
            var formatter = device
            guard case .formatted = Provider.format(
                      &formatter,
                      volumeIdentifier: volume(73),
                      nodeCapacity: 8,
                      scratch: scratch
                  )
            else { fail("fallback fixture format") }
            installSecondEmptySnapshot(
                on: device,
                layout: layout,
                volumeIdentifier: volume(73),
                scratch: scratch
            )
            device.corrupt(
                block: layout.metadataBank1StartBlock,
                byteOffset: 92
            )
            device.resetCounts()

            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(73),
                nodeCapacity: 8,
                scratch: scratch
            )
            var provider = requireReady(
                &bootstrap,
                device: device,
                expectedState: .mounted
            )
            guard case .metadata(let root) = provider.metadata(
                      for: provider.rootNodeIdentifier
                  ), root.kind == .directory
            else { fail("older valid snapshot did not mount") }
            expect(device.writeCount == 0, "fallback mount rewrote media")
        }
    }

    private static func refusesToFormatBlankMediaWhenReadOnly() {
        let device = Device(blockCount: 80)
        let before = device.bytes
        withScratch { scratch in
            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(74),
                nodeCapacity: 8,
                accessMode: .readOnly,
                scratch: scratch
            )
            expect(
                requireFailure(&bootstrap, device: device)
                    == .mount(.noValidSuperblock),
                "read-only cooperative bootstrap formatted blank media"
            )
        }
        expect(device.bytes == before, "read-only cooperative bootstrap changed media")
        expect(device.writeCount == 0, "read-only bootstrap issued a block write")
        expect(device.synchronizeCount == 0, "read-only bootstrap synchronized media")
    }

    private static func boundsSparseSnapshotValidationByOccupiedSlots() {
        let capacity: UInt32 = 128
        let device = Device(blockCount: 320)
        withScratch { scratch in
            var formatter = device
            guard case .formatted = Provider.format(
                      &formatter,
                      volumeIdentifier: volume(75),
                      nodeCapacity: capacity,
                      scratch: scratch
                  )
            else { fail("sparse cooperative mount fixture format") }
            device.resetCounts()

            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(75),
                nodeCapacity: capacity,
                scratch: scratch
            )
            _ = requireReady(
                &bootstrap,
                device: device,
                expectedState: .mounted
            )
            expect(
                device.readCount == Int(capacity) + 2,
                "empty metadata tail was reread during cooperative mount: "
                    + "\(device.readCount) reads for \(capacity) slots"
            )
            expect(device.writeCount == 0, "sparse remount rewrote media")
        }
    }

    private static func preservesMediaWhenBothSuperblocksAreLost() {
        let device = Device(blockCount: 80)
        withScratch { scratch in
            var formatter = device
            guard case .formatted = Provider.format(
                      &formatter,
                      volumeIdentifier: volume(76),
                      nodeCapacity: 8,
                      scratch: scratch
                  )
            else { fail("erased-superblock fixture format") }

            let erasedByteCount = Int(SwiftFSLayout.superblockCount)
                * device.geometry.logicalBlockByteCount
            var index = 0
            while index < erasedByteCount {
                device.bytes[index] = 0
                index += 1
            }
            let before = device.bytes
            device.resetCounts()

            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(76),
                nodeCapacity: 8,
                scratch: scratch
            )
            expect(
                requireFailure(&bootstrap, device: device)
                    == .nonblankMediaWithoutValidSuperblock,
                "surviving metadata was treated as disposable blank media"
            )
            expect(device.bytes == before, "surviving metadata was overwritten")
            expect(device.writeCount == 0, "lost superblocks triggered a format")
        }
    }

    private static func rejectsBoundedMetadataAndDataSignatures() {
        let reference = Device(blockCount: 80)
        let layout = SwiftFSLayout(geometry: reference.geometry, nodeCapacity: 8)!
        let markedBlocks = [
            layout.metadataBank0StartBlock,
            layout.metadataBank1StartBlock + 1,
            layout.dataBank0StartBlock,
            layout.dataBank1StartBlock,
        ]

        for markedBlock in markedBlocks {
            let device = Device(blockCount: 80)
            let offset = Int(markedBlock)
                * device.geometry.logicalBlockByteCount + 17
            device.bytes[offset] = 0xa5
            let before = device.bytes

            withScratch { scratch in
                var bootstrap = Bootstrap(
                    device: device,
                    volumeIdentifier: volume(77),
                    nodeCapacity: 8,
                    scratch: scratch
                )
                expect(
                    requireFailure(&bootstrap, device: device)
                        == .nonblankMediaWithoutValidSuperblock,
                    "occupied block \(markedBlock) was reformatted"
                )
                expect(
                    device.readCount <= Int(layout.dataBank0StartBlock) + 2,
                    "blank-media proof scanned beyond its bounded metadata region"
                )
            }
            expect(device.bytes == before, "occupied probe region was modified")
            expect(device.writeCount == 0, "occupied probe region was formatted")
        }
    }

    private static func reportsBoundedBlankProbeFailuresWithoutWrites() {
        let device = Device(blockCount: 80)
        let failedBlock = SwiftFSLayout(
            geometry: device.geometry,
            nodeCapacity: 8
        )!.metadataBank1StartBlock
        device.failedReadBlock = failedBlock

        withScratch { scratch in
            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(78),
                nodeCapacity: 8,
                scratch: scratch
            )
            expect(
                requireFailure(&bootstrap, device: device)
                    == .blankProbe(
                        .readFailed(
                            block: failedBlock,
                            result: .transportFailure
                        )
                    ),
                "metadata probe transport failure was not preserved"
            )
        }
        expect(device.writeCount == 0, "failed blank proof authorized a write")
        expect(
            device.synchronizeCount == 0,
            "failed blank proof synchronized unwritten media"
        )
    }

    private static func rejectsNodeIncarnationsBeyondTheCommittedSnapshot() {
        let device = Device(blockCount: 80)
        let layout = SwiftFSLayout(geometry: device.geometry, nodeCapacity: 8)!
        withScratch { scratch in
            var formatter = device
            guard case .formatted = Provider.format(
                      &formatter,
                      volumeIdentifier: volume(79),
                      nodeCapacity: 8,
                      scratch: scratch
                  )
            else { fail("future-incarnation fixture format") }
            installTaggedNode(
                on: device,
                layout: layout,
                bank: 0,
                epoch: 2,
                scratch: scratch
            )

            guard case .failure(.noValidSnapshot) = Provider.mount(
                      device,
                      expectedVolumeIdentifier: volume(79),
                      scratch: scratch
                  )
            else { fail("synchronous mount accepted a future node incarnation") }
            let before = device.bytes
            device.resetCounts()

            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(79),
                nodeCapacity: 8,
                scratch: scratch
            )
            expect(
                requireFailure(&bootstrap, device: device)
                    == .mount(.noValidSnapshot),
                "cooperative mount accepted an uncommitted node incarnation"
            )
            expect(device.bytes == before, "future-incarnation snapshot changed")
            expect(device.writeCount == 0, "future incarnation authorized a write")
        }
    }

    private static func recoversTheOlderSnapshotAfterAFutureNodeIncarnation() {
        let device = Device(blockCount: 80)
        let layout = SwiftFSLayout(geometry: device.geometry, nodeCapacity: 8)!
        withScratch { scratch in
            var formatter = device
            guard case .formatted = Provider.format(
                      &formatter,
                      volumeIdentifier: volume(80),
                      nodeCapacity: 8,
                      scratch: scratch
                  )
            else { fail("future-incarnation fallback fixture format") }
            installSecondEmptySnapshot(
                on: device,
                layout: layout,
                volumeIdentifier: volume(80),
                scratch: scratch
            )
            installTaggedNode(
                on: device,
                layout: layout,
                bank: 1,
                epoch: 3,
                scratch: scratch
            )
            guard case .mounted = Provider.mount(
                      device,
                      expectedVolumeIdentifier: volume(80),
                      scratch: scratch
                  )
            else { fail("synchronous mount lost its valid older snapshot") }
            device.resetCounts()

            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(80),
                nodeCapacity: 8,
                scratch: scratch
            )
            var provider = requireReady(
                &bootstrap,
                device: device,
                expectedState: .mounted
            )
            let rawName = Array("future".utf8)
            rawName.withUnsafeBytes { raw in
                guard case .name(let name) = VFSNameValidator.validate(raw)
                else { fail("future-incarnation fallback lookup name") }
                guard case .failure(.notFound) = provider.lookup(
                          parent: provider.rootNodeIdentifier,
                          name: name
                      )
                else {
                    fail("cooperative mount published the invalid newer snapshot")
                }
            }
            expect(
                device.writeCount == 0,
                "future-incarnation fallback modified either committed snapshot"
            )
        }
    }

    private static func elidesPreverifiedEmptyMetadataWrites() {
        let capacity: UInt32 = 32
        let device = Device(blockCount: 96)
        let layout = SwiftFSLayout(
            geometry: device.geometry,
            nodeCapacity: capacity
        )!

        withScratch { scratch in
            var bootstrap = Bootstrap(
                device: device,
                volumeIdentifier: volume(81),
                nodeCapacity: capacity,
                scratch: scratch
            )
            _ = requireReady(
                &bootstrap,
                device: device,
                expectedState: .formatted
            )
        }

        expect(
            device.writeCount == 4,
            "blank first format rewrote preverified zero metadata slots: "
                + "\(device.writeCount) writes for \(capacity) slots"
        )
        expect(
            device.attemptedWriteBlocks == [
                0,
                1,
                layout.metadataBank0StartBlock,
                0,
            ],
            "first format touched blocks outside its invalidation/root/publication set"
        )
        expect(
            device.synchronizationWriteCounts == [2, 3, 4],
            "first format changed invalidation, snapshot, or publication barriers"
        )
        print(
            "SwiftFS cooperative first format: \(device.writeCount) writes "
                + "instead of \(capacity + 3), with three durability barriers"
        )
    }

    private static func preservesFirstFormatPublicationBarriersOnWriteFailures() {
        let cases: [(failedOrdinal: Int, failedBlock: UInt64, barriers: [Int])] = [
            (3, 2, [2]),
            (4, 0, [2, 3]),
        ]

        for failureCase in cases {
            let device = Device(blockCount: 96)
            device.failedWriteOrdinal = failureCase.failedOrdinal
            withScratch { scratch in
                var bootstrap = Bootstrap(
                    device: device,
                    volumeIdentifier: volume(82),
                    nodeCapacity: 32,
                    scratch: scratch
                )
                expect(
                    requireFailure(&bootstrap, device: device)
                        == .format(
                            .writeFailed(
                                block: failureCase.failedBlock,
                                result: .transportFailure
                            )
                        ),
                    "first-format write failure lost its exact block identity"
                )
                guard case .failure(.noValidSuperblock) = Provider.mount(
                          device,
                          expectedVolumeIdentifier: volume(82),
                          scratch: scratch
                      )
                else { fail("failed first-format write published a valid snapshot") }
            }
            expect(
                device.synchronizationWriteCounts == failureCase.barriers,
                "failed root/publication write crossed a later durability barrier"
            )
            expect(
                device.writeCount == failureCase.failedOrdinal,
                "first-format write failure did not stop later block writes"
            )
        }
    }

    private static func installTaggedNode(
        on device: Device,
        layout: SwiftFSLayout,
        bank: UInt8,
        epoch: UInt64,
        scratch: UnsafeMutableRawBufferPointer
    ) {
        let block = UnsafeMutableRawBufferPointer(
            start: scratch.baseAddress,
            count: device.geometry.logicalBlockByteCount
        )
        let rawName = Array("future".utf8)
        rawName.withUnsafeBytes { raw in
            guard case .name(let name) = VFSNameValidator.validate(raw)
            else { fail("future-incarnation fixture name") }
            let timestamp = VFSTimestamp(secondsSinceUnixEpoch: 0, nanoseconds: 0)!
            let record = SwiftFSNodeRecord(
                slot: 2,
                kind: .regularFile,
                parentSlot: SwiftFSOnDisk.rootSlot,
                nameByteCount: UInt16(name.byteCount),
                byteCount: 0,
                firstDataBlock: 0,
                dataBlockCount: 0,
                generation: UInt64(1) << 52 | epoch << 21 | 1,
                createdAt: timestamp,
                modifiedAt: timestamp,
                availableAccess: SwiftFSOnDisk.regularFileAccess
            )
            SwiftFSOnDisk.encodeNode(record, name: name, into: block)
        }
        guard device.writeBlock(
                  at: layout.metadataBlock(for: 2, bank: bank)!,
                  from: UnsafeRawBufferPointer(block)
              ) == .success
        else { fail("future-incarnation fixture metadata write") }
    }

    private static func installSecondEmptySnapshot(
        on device: Device,
        layout: SwiftFSLayout,
        volumeIdentifier: VFSVolumeIdentifier,
        scratch: UnsafeMutableRawBufferPointer
    ) {
        let blockBytes = device.geometry.logicalBlockByteCount
        let block = UnsafeMutableRawBufferPointer(
            start: scratch.baseAddress,
            count: blockBytes
        )
        var slot: UInt32 = 1
        while slot <= layout.nodeCapacity {
            if slot == SwiftFSOnDisk.rootSlot {
                SwiftFSOnDisk.encodeNode(
                    SwiftFSOnDisk.initialRootRecord(),
                    name: nil,
                    into: block
                )
            } else {
                SwiftFSOnDisk.zero(block)
            }
            let logicalBlock = layout.metadataBlock(for: slot, bank: 1)!
            expect(
                device.writeBlock(
                    at: logicalBlock,
                    from: UnsafeRawBufferPointer(block)
                ) == .success,
                "second snapshot metadata write"
            )
            slot += 1
        }
        expect(device.synchronize() == .success, "second snapshot sync")
        SwiftFSOnDisk.encodeSuperblock(
            SwiftFSSuperblock(
                layout: layout,
                volumeIdentifier: volumeIdentifier,
                sequence: 2,
                activeBank: 1
            ),
            into: block
        )
        expect(
            device.writeBlock(
                at: 1,
                from: UnsafeRawBufferPointer(block)
            ) == .success,
            "second superblock publication"
        )
        expect(device.synchronize() == .success, "second publication sync")
    }

    private static func requireReady(
        _ bootstrap: inout Bootstrap,
        device: Device,
        expectedState: SwiftFSPersistentVolumeState
    ) -> Provider {
        var pass = 0
        while pass < 20_000 {
            let before = device.operationCount
            let step = bootstrap.serviceOnce()
            let operationDelta = device.operationCount - before
            expect(
                operationDelta >= 0 && operationDelta <= 1,
                "one cooperative pass performed multiple device operations"
            )
            switch step {
            case .advanced:
                pass += 1
            case .ready(let provider, let state):
                expect(state == expectedState, "unexpected ready state")
                return provider
            case .failure:
                fail("incremental bootstrap unexpectedly failed")
            }
        }
        fail("incremental bootstrap did not become ready")
    }

    private static func requireFailure(
        _ bootstrap: inout Bootstrap,
        device: Device
    ) -> SwiftFSPersistentVolumeBootstrapFailure {
        var pass = 0
        while pass < 20_000 {
            let before = device.operationCount
            let step = bootstrap.serviceOnce()
            let operationDelta = device.operationCount - before
            expect(
                operationDelta >= 0 && operationDelta <= 1,
                "failed cooperative pass performed multiple operations"
            )
            switch step {
            case .advanced:
                pass += 1
            case .ready:
                fail("incremental bootstrap unexpectedly became ready")
            case .failure(let failure):
                return failure
            }
        }
        fail("incremental bootstrap did not resolve its failure")
    }

    private static func withScratch(
        _ body: (UnsafeMutableRawBufferPointer) -> Void
    ) {
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: 1_024,
            alignment: 16
        )
        defer { pointer.deallocate() }
        body(
            UnsafeMutableRawBufferPointer(
                start: pointer,
                count: 1_024
            )
        )
    }

    private static func volume(_ rawValue: UInt64) -> VFSVolumeIdentifier {
        VFSVolumeIdentifier(rawValue: rawValue)!
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        if !condition() { fatalError(message) }
    }

    private static func fail(_ message: String) -> Never {
        fatalError(message)
    }
}
