@main
struct PersistentVolumeBootstrapTests {
    typealias Provider = SwiftFSPersistentProvider<MemoryBlockDevice>

    static func main() {
        initializesOnlyBlankOuterVolumes()
        initializesAndRemountsSwiftFS()
        refusesToFormatBlankSwiftFSWhenReadOnly()
        refusesNonblankUnknownMedia()
        preservesCorruptKnownMedia()
        preservesMediaWhenBothSuperblocksAreLost()
        rejectsBoundedMetadataAndDataSignatures()
        validatesLayoutBoundariesAndOverflowSafeFileSizes()
        validatesCanonicalOnDiskRecordsAndLogicalBlockBoundaries()
        validatesDirectoryCookieBoundaries()
        validatesTaggedNodeIncarnationGrammar()
        print("persistent volume bootstrap host tests: 11 groups passed")
    }

    private static func initializesOnlyBlankOuterVolumes() {
        var device = MemoryBlockDevice(blockCount: 96)
        withScratch { scratch in
            guard case .initialized(let initialized) =
                SwiftOSDataVolumeBootstrap.openOrInitializeBlank(
                    &device,
                    kernelLogBlockCount: 8,
                    scratch: scratch
                )
            else { fail("blank outer volume was not initialized") }
            expect(initialized.userDataStartBlock == 10, "outer user start")

            guard case .opened(let reopened) =
                SwiftOSDataVolumeBootstrap.openOrInitializeBlank(
                    &device,
                    kernelLogBlockCount: 8,
                    scratch: scratch
                )
            else { fail("valid outer volume did not reopen") }
            expect(reopened == initialized, "outer layout changed on reopen")
        }
    }

    private static func initializesAndRemountsSwiftFS() {
        let device = MemoryBlockDevice(blockCount: 80)
        withScratch { scratch in
            guard case .ready(var provider, .formatted) =
                SwiftFSPersistentVolumeBootstrap.openOrFormatBlank(
                    device,
                    volumeIdentifier: volume(42),
                    nodeCapacity: 8,
                    scratch: scratch
                )
            else { fail("blank SwiftFS volume was not formatted") }
            let root = provider.rootNodeIdentifier
            guard case .metadata(let metadata) = provider.metadata(for: root)
            else { fail("formatted root unavailable") }
            expect(metadata.kind == .directory, "formatted root kind")

            guard case .ready(_, .mounted) =
                SwiftFSPersistentVolumeBootstrap.openOrFormatBlank(
                    device,
                    volumeIdentifier: volume(42),
                    nodeCapacity: 8,
                    scratch: scratch
                )
            else { fail("SwiftFS volume did not remount") }
        }
    }

    private static func refusesToFormatBlankSwiftFSWhenReadOnly() {
        let device = MemoryBlockDevice(blockCount: 80)
        let before = device.bytes
        withScratch { scratch in
            guard case .failure(.mount(.noValidSuperblock)) =
                SwiftFSPersistentVolumeBootstrap.openOrFormatBlank(
                    device,
                    volumeIdentifier: volume(45),
                    nodeCapacity: 8,
                    accessMode: .readOnly,
                    scratch: scratch
                )
            else { fail("read-only mount formatted an empty SwiftFS volume") }
        }
        expect(device.bytes == before, "read-only bootstrap modified blank media")
    }

    private static func refusesNonblankUnknownMedia() {
        var outer = MemoryBlockDevice(blockCount: 96)
        outer.bytes[3] = 0x7f
        withScratch { scratch in
            expect(
                SwiftOSDataVolumeBootstrap.openOrInitializeBlank(
                    &outer,
                    kernelLogBlockCount: 8,
                    scratch: scratch
                ) == .failure(.nonblankMediaWithoutValidSuperblock),
                "unknown outer media was overwritten"
            )
        }

        let filesystem = MemoryBlockDevice(blockCount: 80)
        filesystem.bytes[10] = 0x55
        withScratch { scratch in
            guard case .failure(.nonblankMediaWithoutValidSuperblock) =
                SwiftFSPersistentVolumeBootstrap.openOrFormatBlank(
                    filesystem,
                    volumeIdentifier: volume(43),
                    nodeCapacity: 8,
                    scratch: scratch
                )
            else { fail("unknown filesystem media was overwritten") }
        }
    }

    private static func preservesCorruptKnownMedia() {
        let device = MemoryBlockDevice(blockCount: 80)
        withScratch { scratch in
            var formatted = device
            guard case .formatted = Provider.format(
                &formatted,
                volumeIdentifier: volume(44),
                nodeCapacity: 8,
                scratch: scratch
            ) else { fail("fixture format failed") }
            formatted.bytes[124] ^= 0x80
            let before = formatted.bytes
            guard case .failure =
                SwiftFSPersistentVolumeBootstrap.openOrFormatBlank(
                    formatted,
                    volumeIdentifier: volume(44),
                    nodeCapacity: 8,
                    scratch: scratch
                )
            else { fail("corrupt filesystem unexpectedly mounted") }
            expect(formatted.bytes == before, "corrupt filesystem was changed")
        }
    }

    private static func preservesMediaWhenBothSuperblocksAreLost() {
        let device = MemoryBlockDevice(blockCount: 80)
        withScratch { scratch in
            var formatted = device
            guard case .formatted = Provider.format(
                      &formatted,
                      volumeIdentifier: volume(46),
                      nodeCapacity: 8,
                      scratch: scratch
                  )
            else { fail("erased-superblock fixture format failed") }

            let erasedByteCount = Int(SwiftFSLayout.superblockCount)
                * device.geometry.logicalBlockByteCount
            var index = 0
            while index < erasedByteCount {
                device.bytes[index] = 0
                index += 1
            }
            let before = device.bytes

            guard case .failure(.nonblankMediaWithoutValidSuperblock) =
                SwiftFSPersistentVolumeBootstrap.openOrFormatBlank(
                    device,
                    volumeIdentifier: volume(46),
                    nodeCapacity: 8,
                    scratch: scratch
                )
            else { fail("erased superblocks authorized metadata destruction") }
            expect(device.bytes == before, "surviving metadata was overwritten")
        }
    }

    private static func rejectsBoundedMetadataAndDataSignatures() {
        let reference = MemoryBlockDevice(blockCount: 80)
        let layout = SwiftFSLayout(geometry: reference.geometry, nodeCapacity: 8)!
        let markedBlocks = [
            layout.metadataBank0StartBlock,
            layout.metadataBank1StartBlock + 1,
            layout.dataBank0StartBlock,
            layout.dataBank1StartBlock,
        ]

        for markedBlock in markedBlocks {
            let device = MemoryBlockDevice(blockCount: 80)
            device.bytes[
                Int(markedBlock) * device.geometry.logicalBlockByteCount + 19
            ] = 0xa5
            let before = device.bytes
            withScratch { scratch in
                guard case .failure(.nonblankMediaWithoutValidSuperblock) =
                    SwiftFSPersistentVolumeBootstrap.openOrFormatBlank(
                        device,
                        volumeIdentifier: volume(47),
                        nodeCapacity: 8,
                        scratch: scratch
                    )
                else { fail("occupied format-probe block was overwritten") }
            }
            expect(device.bytes == before, "occupied format-probe block changed")
        }
    }

    private static func validatesLayoutBoundariesAndOverflowSafeFileSizes() {
        let insufficient = BlockDeviceGeometry(
            logicalBlockByteCount: 512,
            logicalBlockCount: 7
        )!
        expect(
            SwiftFSLayout(geometry: insufficient, nodeCapacity: 2) == nil,
            "layout accepted fewer than one data block in each bank"
        )

        let minimum = BlockDeviceGeometry(
            logicalBlockByteCount: 512,
            logicalBlockCount: 8
        )!
        guard let layout = SwiftFSLayout(geometry: minimum, nodeCapacity: 2)
        else { fail("minimum valid dual-bank geometry was rejected") }
        expect(layout.metadataBank0StartBlock == 2, "first metadata-bank start")
        expect(layout.metadataBank1StartBlock == 4, "second metadata-bank start")
        expect(layout.dataBank0StartBlock == 6, "first data-bank start")
        expect(layout.dataBank1StartBlock == 7, "second data-bank start")
        expect(layout.dataBankBlockCount == 1, "minimum data-bank block count")
        expect(layout.metadataBlock(for: 0, bank: 0) == nil, "zero metadata slot")
        expect(layout.metadataBlock(for: 3, bank: 0) == nil, "overflow metadata slot")
        expect(layout.metadataBlock(for: 1, bank: 2) == nil, "invalid metadata bank")
        expect(layout.dataBlock(relativeBlock: 1, bank: 0) == nil, "overflow data block")
        expect(layout.dataBlock(relativeBlock: 0, bank: 2) == nil, "invalid data bank")

        let payload = UInt64(layout.dataPayloadByteCountPerBlock)
        let expectedBlocks = UInt64.max / payload + 1
        expect(
            SwiftFSOnDisk.dataBlockCount(for: UInt64.max, layout: layout)
                == expectedBlocks,
            "maximum file length overflowed its otherwise representable block count"
        )
        expect(
            SwiftFSOnDisk.payloadByteCount(
                fileByteCount: UInt64.max,
                fileBlockIndex: expectedBlocks - 1,
                layout: layout
            ) == Int(UInt64.max % payload),
            "maximum file length had the wrong final-block payload"
        )
    }

    private static func validatesCanonicalOnDiskRecordsAndLogicalBlockBoundaries() {
        let device = MemoryBlockDevice(blockCount: 80)
        let layout = SwiftFSLayout(geometry: device.geometry, nodeCapacity: 8)!

        withScratch { scratch in
            let logicalBlock = UnsafeMutableRawBufferPointer(
                start: scratch.baseAddress,
                count: device.geometry.logicalBlockByteCount
            )

            SwiftFSOnDisk.encodeSuperblock(
                SwiftFSSuperblock(
                    layout: layout,
                    volumeIdentifier: volume(48),
                    sequence: 1,
                    activeBank: 0
                ),
                into: logicalBlock
            )
            scratch[device.geometry.logicalBlockByteCount + 37] = 0xa5
            expect(
                SwiftFSOnDisk.decodeSuperblock(scratch, geometry: device.geometry)
                    != nil,
                "superblock checksum included bytes outside its logical block"
            )
            logicalBlock[SwiftFSOnDisk.superblockHeaderByteCount] = 0xa5
            rewriteChecksum(in: logicalBlock, at: 124)
            expect(
                SwiftFSOnDisk.decodeSuperblock(
                    logicalBlock,
                    geometry: device.geometry
                ) == nil,
                "noncanonical superblock padding was accepted"
            )

            SwiftFSOnDisk.encodeNode(
                SwiftFSOnDisk.initialRootRecord(),
                name: nil,
                into: logicalBlock
            )
            scratch[device.geometry.logicalBlockByteCount + 41] = 0x5a
            guard case .node = SwiftFSOnDisk.decodeNode(
                      scratch,
                      expectedSlot: SwiftFSOnDisk.rootSlot,
                      layout: layout
                  )
            else { fail("node checksum included bytes outside its logical block") }
            logicalBlock[SwiftFSOnDisk.nodeHeaderByteCount] = 0xa5
            rewriteChecksum(in: logicalBlock, at: 92)
            expect(
                SwiftFSOnDisk.decodeNode(
                    logicalBlock,
                    expectedSlot: SwiftFSOnDisk.rootSlot,
                    layout: layout
                ) == nil,
                "noncanonical node-name padding was accepted"
            )

            SwiftFSOnDisk.zero(logicalBlock)
            logicalBlock[SwiftFSOnDisk.dataHeaderByteCount] = 0x4a
            SwiftFSOnDisk.encodeDataBlock(
                nodeSlot: 2,
                fileBlockIndex: 0,
                nodeGeneration: 1,
                payloadByteCount: 1,
                into: logicalBlock
            )
            scratch[device.geometry.logicalBlockByteCount + 43] = 0x33
            expect(
                SwiftFSOnDisk.validateDataBlock(
                    scratch,
                    nodeSlot: 2,
                    fileBlockIndex: 0,
                    nodeGeneration: 1,
                    expectedPayloadByteCount: 1,
                    layout: layout
                ),
                "data checksum included bytes outside its logical block"
            )
            expect(
                !SwiftFSOnDisk.validateDataBlock(
                    scratch,
                    nodeSlot: 2,
                    fileBlockIndex: 0,
                    nodeGeneration: 1,
                    expectedPayloadByteCount: -1,
                    layout: layout
                ),
                "negative data-block payload was accepted"
            )
            expect(
                !SwiftFSOnDisk.validateDataBlock(
                    scratch,
                    nodeSlot: 2,
                    fileBlockIndex: 0,
                    nodeGeneration: 1,
                    expectedPayloadByteCount:
                        layout.dataPayloadByteCountPerBlock + 1,
                    layout: layout
                ),
                "data-block payload exceeded logical-block capacity"
            )
        }
    }

    private static func validatesDirectoryCookieBoundaries() {
        expect(
            SwiftFSOnDisk.directoryCookie(generation: 1, nextSlot: 0) == nil,
            "directory cookie accepted metadata slot zero"
        )
        expect(
            SwiftFSOnDisk.directoryCookie(
                generation: 1,
                nextSlot: SwiftFSLayout.maximumNodeCapacity + 2
            ) == nil,
            "directory cookie accepted a slot beyond every legal layout"
        )
        expect(
            SwiftFSOnDisk.decodeDirectoryCookie(VFSDirectoryCookie(rawValue: 7))
                == nil,
            "directory cookie accepted a zero generation"
        )
        expect(
            SwiftFSOnDisk.decodeDirectoryCookie(
                VFSDirectoryCookie(
                    rawValue: UInt64(1)
                        << SwiftFSOnDisk.directoryCookieIndexBitCount
                )
            ) == nil,
            "directory cookie decoded metadata slot zero"
        )
        guard let maximum = SwiftFSOnDisk.directoryCookie(
                  generation: SwiftFSOnDisk.maximumNodeGeneration,
                  nextSlot: SwiftFSLayout.maximumNodeCapacity + 1
              ),
              let decoded = SwiftFSOnDisk.decodeDirectoryCookie(maximum)
        else { fail("maximum representable valid directory cookie was rejected") }
        expect(
            decoded.generation == SwiftFSOnDisk.maximumNodeGeneration,
            "directory cookie changed its maximum generation"
        )
        expect(
            decoded.nextSlot == SwiftFSLayout.maximumNodeCapacity + 1,
            "directory cookie changed its maximum terminal slot"
        )
    }

    private static func validatesTaggedNodeIncarnationGrammar() {
        let device = MemoryBlockDevice(blockCount: 80)
        let layout = SwiftFSLayout(geometry: device.geometry, nodeCapacity: 8)!
        let tag = UInt64(1) << 52
        let epochBitCount: UInt64 = 21
        let timestamp = VFSTimestamp(secondsSinceUnixEpoch: 0, nanoseconds: 0)!
        let nameBytes = Array("epoch".utf8)

        withScratch { scratch in
            let block = UnsafeMutableRawBufferPointer(
                start: scratch.baseAddress,
                count: device.geometry.logicalBlockByteCount
            )

            var root = SwiftFSOnDisk.initialRootRecord()
            root.generation = tag | UInt64(1) << epochBitCount | 1
            SwiftFSOnDisk.encodeNode(root, name: nil, into: block)
            expect(
                SwiftFSOnDisk.decodeNode(
                    block,
                    expectedSlot: SwiftFSOnDisk.rootSlot,
                    layout: layout
                ) == nil,
                "root node accepted a tagged durable incarnation"
            )

            nameBytes.withUnsafeBytes { raw in
                guard case .name(let name) = VFSNameValidator.validate(raw)
                else { fail("tagged-incarnation fixture name") }
                var record = SwiftFSNodeRecord(
                    slot: 2,
                    kind: .regularFile,
                    parentSlot: SwiftFSOnDisk.rootSlot,
                    nameByteCount: UInt16(name.byteCount),
                    byteCount: 0,
                    firstDataBlock: 0,
                    dataBlockCount: 0,
                    generation: tag | 1,
                    createdAt: timestamp,
                    modifiedAt: timestamp,
                    availableAccess: SwiftFSOnDisk.regularFileAccess
                )

                SwiftFSOnDisk.encodeNode(record, name: name, into: block)
                expect(
                    SwiftFSOnDisk.decodeNode(
                        block,
                        expectedSlot: 2,
                        layout: layout
                    ) == nil,
                    "tagged node accepted a zero incarnation epoch"
                )

                record.generation = tag | UInt64(1) << epochBitCount
                SwiftFSOnDisk.encodeNode(record, name: name, into: block)
                expect(
                    SwiftFSOnDisk.decodeNode(
                        block,
                        expectedSlot: 2,
                        layout: layout
                    ) == nil,
                    "tagged node accepted a zero incarnation revision"
                )

                record.generation = tag | UInt64(3) << epochBitCount | 1
                SwiftFSOnDisk.encodeNode(record, name: name, into: block)
                guard case .node(let tagged)? = SwiftFSOnDisk.decodeNode(
                          block,
                          expectedSlot: 2,
                          layout: layout
                      ), tagged.generation == record.generation
                else { fail("valid tagged durable incarnation was rejected") }

                record.generation = tag - 1
                SwiftFSOnDisk.encodeNode(record, name: name, into: block)
                guard case .node(let legacy)? = SwiftFSOnDisk.decodeNode(
                          block,
                          expectedSlot: 2,
                          layout: layout
                      ), legacy.generation == record.generation
                else { fail("existing untagged legacy generation was rejected") }
            }
        }
    }

    private static func rewriteChecksum(
        in block: UnsafeMutableRawBufferPointer,
        at offset: Int
    ) {
        SwiftFSOnDisk.writeLE32(0, into: block, at: offset)
        var checksum = StorageCRC32()
        checksum.update(
            UnsafeRawBufferPointer(start: block.baseAddress, count: offset)
        )
        let trailingOffset = offset + 4
        checksum.update(
            UnsafeRawBufferPointer(
                start: block.baseAddress!.advanced(by: trailingOffset),
                count: block.count - trailingOffset
            )
        )
        SwiftFSOnDisk.writeLE32(checksum.value, into: block, at: offset)
    }

    private static func withScratch(_ body: (UnsafeMutableRawBufferPointer) -> Void) {
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: 1_024,
            alignment: 16
        )
        defer { pointer.deallocate() }
        body(UnsafeMutableRawBufferPointer(start: pointer, count: 1_024))
    }

    private static func volume(_ value: UInt64) -> VFSVolumeIdentifier {
        VFSVolumeIdentifier(rawValue: value)!
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: StaticString) {
        if !condition() { fail(message) }
    }

    private static func fail(_ message: StaticString) -> Never {
        fatalError("persistent volume bootstrap test failed: \(message)")
    }
}
