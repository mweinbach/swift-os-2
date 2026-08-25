/// Host-only adversarial write-back media for SwiftFS's freestanding provider.
///
/// Successful writes enter a volatile cache; only `synchronize()` establishes
/// an ordering/durability boundary. At a simulated power failure the controller
/// may nevertheless have persisted any selected subset of its pending sectors.
/// This deliberately models a weaker, more realistic contract than the
/// immediately durable memory devices used by ordinary filesystem unit tests.
private enum SwiftFSPowerFailureDeviceEvent: Equatable {
    case write(UInt64)
    case synchronize
}

private enum SwiftFSPowerFailureCutPhase: CaseIterable {
    case before
    case after
}

private enum SwiftFSPendingSectorSurvival: CaseIterable {
    case none
    case all
    case firstHalf
    case lastHalf
    case evenSectors
    case oddSectors

    func retains(index: Int, count: Int) -> Bool {
        switch self {
        case .none:
            return false
        case .all:
            return true
        case .firstHalf:
            return index < (count + 1) / 2
        case .lastHalf:
            return index >= count / 2
        case .evenSectors:
            return index & 1 == 0
        case .oddSectors:
            return index & 1 != 0
        }
    }
}

private struct SwiftFSPowerFailureCut {
    let eventIndex: Int
    let phase: SwiftFSPowerFailureCutPhase
    let survivingSectors: SwiftFSPendingSectorSurvival
}

private final class SwiftFSPowerFailureBlockDevice: BlockDevice {
    let geometry: BlockDeviceGeometry
    private(set) var durableBytes: [UInt8]
    private(set) var events: [SwiftFSPowerFailureDeviceEvent] = []
    private(set) var didLosePower = false

    private var pendingSectors: [UInt64: [UInt8]] = [:]
    private var pendingOrder: [UInt64] = []
    private var cut: SwiftFSPowerFailureCut?
    private var poweredOn = true

    init(blockCount: UInt64, blockByteCount: Int = 512) {
        geometry = BlockDeviceGeometry(
            logicalBlockByteCount: blockByteCount,
            logicalBlockCount: blockCount
        )!
        durableBytes = [UInt8](
            repeating: 0,
            count: Int(blockCount) * blockByteCount
        )
    }

    private init(geometry: BlockDeviceGeometry, durableBytes: [UInt8]) {
        self.geometry = geometry
        self.durableBytes = durableBytes
    }

    func durableCopy() -> SwiftFSPowerFailureBlockDevice {
        precondition(pendingOrder.isEmpty, "cloned unsynchronized media")
        return SwiftFSPowerFailureBlockDevice(
            geometry: geometry,
            durableBytes: durableBytes
        )
    }

    func arm(_ cut: SwiftFSPowerFailureCut?) {
        precondition(poweredOn, "armed powered-off media")
        precondition(pendingOrder.isEmpty, "armed unsynchronized media")
        events.removeAll(keepingCapacity: true)
        didLosePower = false
        self.cut = cut
    }

    func restartAfterPowerFailure() {
        precondition(didLosePower, "restarted media without a power failure")
        precondition(pendingOrder.isEmpty, "volatile cache survived power loss")
        poweredOn = true
        cut = nil
    }

    func readBlock(
        at logicalBlock: UInt64,
        into output: UnsafeMutableRawBufferPointer
    ) -> BlockDeviceIOResult {
        guard poweredOn else { return .transportFailure }
        guard logicalBlock < geometry.logicalBlockCount else {
            return .invalidBlock
        }
        guard output.count >= geometry.logicalBlockByteCount,
              let destination = output.baseAddress
        else { return .invalidBuffer }

        if let pending = pendingSectors[logicalBlock] {
            pending.withUnsafeBytes { bytes in
                destination.copyMemory(
                    from: bytes.baseAddress!,
                    byteCount: geometry.logicalBlockByteCount
                )
            }
        } else {
            let byteOffset = Int(logicalBlock) * geometry.logicalBlockByteCount
            durableBytes.withUnsafeBytes { bytes in
                destination.copyMemory(
                    from: bytes.baseAddress!.advanced(by: byteOffset),
                    byteCount: geometry.logicalBlockByteCount
                )
            }
        }
        return .success
    }

    func writeBlock(
        at logicalBlock: UInt64,
        from input: UnsafeRawBufferPointer
    ) -> BlockDeviceIOResult {
        guard poweredOn else { return .transportFailure }
        guard logicalBlock < geometry.logicalBlockCount else {
            return .invalidBlock
        }
        guard input.count >= geometry.logicalBlockByteCount,
              input.baseAddress != nil
        else { return .invalidBuffer }

        let eventIndex = record(.write(logicalBlock))
        guard !losePowerIfSelected(eventIndex: eventIndex, phase: .before) else {
            return .transportFailure
        }

        var sector = [UInt8](repeating: 0, count: geometry.logicalBlockByteCount)
        sector.withUnsafeMutableBytes { destination in
            destination.baseAddress!.copyMemory(
                from: input.baseAddress!,
                byteCount: geometry.logicalBlockByteCount
            )
        }
        if pendingSectors[logicalBlock] == nil {
            pendingOrder.append(logicalBlock)
        }
        pendingSectors[logicalBlock] = sector

        guard !losePowerIfSelected(eventIndex: eventIndex, phase: .after) else {
            return .transportFailure
        }
        return .success
    }

    func synchronize() -> BlockDeviceIOResult {
        guard poweredOn else { return .transportFailure }
        let eventIndex = record(.synchronize)
        guard !losePowerIfSelected(eventIndex: eventIndex, phase: .before) else {
            return .transportFailure
        }

        flushPendingSectors(surviving: .all)

        guard !losePowerIfSelected(eventIndex: eventIndex, phase: .after) else {
            return .transportFailure
        }
        return .success
    }

    func corruptDurableByte(block: UInt64, byteOffset: Int) {
        precondition(pendingOrder.isEmpty, "corrupted volatile media")
        precondition(block < geometry.logicalBlockCount)
        precondition(byteOffset >= 0 && byteOffset < geometry.logicalBlockByteCount)
        let index = Int(block) * geometry.logicalBlockByteCount + byteOffset
        durableBytes[index] ^= 0x80
    }

    func replaceDurableBlock(
        _ logicalBlock: UInt64,
        with bytes: UnsafeMutableRawBufferPointer
    ) {
        precondition(pendingOrder.isEmpty, "replaced volatile media")
        precondition(logicalBlock < geometry.logicalBlockCount)
        precondition(bytes.count >= geometry.logicalBlockByteCount)
        let byteOffset = Int(logicalBlock) * geometry.logicalBlockByteCount
        durableBytes.withUnsafeMutableBytes { destination in
            destination.baseAddress!.advanced(by: byteOffset).copyMemory(
                from: bytes.baseAddress!,
                byteCount: geometry.logicalBlockByteCount
            )
        }
    }

    private func record(_ event: SwiftFSPowerFailureDeviceEvent) -> Int {
        let index = events.count
        events.append(event)
        return index
    }

    private func losePowerIfSelected(
        eventIndex: Int,
        phase: SwiftFSPowerFailureCutPhase
    ) -> Bool {
        guard let cut, cut.eventIndex == eventIndex, cut.phase == phase else {
            return false
        }
        flushPendingSectors(surviving: cut.survivingSectors)
        poweredOn = false
        didLosePower = true
        return true
    }

    private func flushPendingSectors(surviving policy: SwiftFSPendingSectorSurvival) {
        for (index, logicalBlock) in pendingOrder.enumerated() {
            guard policy.retains(index: index, count: pendingOrder.count),
                  let sector = pendingSectors[logicalBlock]
            else { continue }
            let byteOffset = Int(logicalBlock) * geometry.logicalBlockByteCount
            durableBytes.withUnsafeMutableBytes { destination in
                sector.withUnsafeBytes { source in
                    destination.baseAddress!.advanced(by: byteOffset).copyMemory(
                        from: source.baseAddress!,
                        byteCount: geometry.logicalBlockByteCount
                    )
                }
            }
        }
        pendingSectors.removeAll(keepingCapacity: true)
        pendingOrder.removeAll(keepingCapacity: true)
    }
}

private enum SwiftFSPowerFailureOperation: CaseIterable {
    case createRootFile
    case createNestedFile
    case createDirectory
    case overwriteFile
    case appendAcrossBlocks
    case sparseWrite
    case overwriteNestedFile
    case renameWithinDirectory
    case renameAcrossDirectories
    case renameDirectoryAcrossDirectories
    case removePackedDataFile
    case removeNestedFile
    case removeEmptyDirectory
    case recycleRemovedNode
}

private struct SwiftFSPowerFailureSnapshotNode: Equatable {
    let path: String
    let metadata: VFSNodeMetadata
    let contents: [UInt8]
}

private struct SwiftFSPowerFailureFixture {
    let device: SwiftFSPowerFailureBlockDevice
    let retiredIdentifier: VFSNodeIdentifier?
}

private enum SwiftFSPowerFailureDirectoryRead {
    case entry(
        name: String,
        identifier: VFSNodeIdentifier,
        nextCookie: VFSDirectoryCookie
    )
    case end
    case staleCookie
    case nameBufferTooSmall
    case failure(VFSProviderFailure)
}

@main
struct SwiftFSPowerFailureMatrixTests {
    private typealias Device = SwiftFSPowerFailureBlockDevice
    private typealias Provider = SwiftFSPersistentProvider<Device>
    private typealias Snapshot = [SwiftFSPowerFailureSnapshotNode]

    private static let blockCount: UInt64 = 64
    private static let blockByteCount = 512
    private static let nodeCapacity: UInt32 = 12
    private static let volume = VFSVolumeIdentifier(rawValue: 0x53_46_53)!

    private static var crashCases = 0
    private static var corruptionCases = 0
    private static var publicationTraces = 0

    static func main() {
        formatsAtomicallyAcrossPowerFailures()
        recoversExactlyOneCommittedSnapshotAcrossEveryMutation()
        rejectsCorruptAndConflictingDurableSnapshots()
        print(
            "SwiftFS power-failure matrix: \(crashCases) crash cases, "
                + "\(corruptionCases) corruption cases, "
                + "\(publicationTraces) ordered publication traces passed"
        )
    }

    private static func formatsAtomicallyAcrossPowerFailures() {
        let oracle = Device(blockCount: blockCount)
        oracle.arm(nil)
        withScratch { scratch in
            var device = oracle
            guard case .formatted = Provider.format(
                &device,
                volumeIdentifier: volume,
                nodeCapacity: nodeCapacity,
                scratch: scratch
            ) else { fail("format oracle failed") }
        }
        let expected = captureSnapshot(oracle, context: "format oracle")
        let events = oracle.events
        expect(
            events.filter { $0 == .synchronize }.count == 3,
            "format omitted invalidation, snapshot, or publication synchronization"
        )
        publicationTraces += 1

        for eventIndex in events.indices {
            for phase in SwiftFSPowerFailureCutPhase.allCases {
                for survival in SwiftFSPendingSectorSurvival.allCases {
                    let device = Device(blockCount: blockCount)
                    device.arm(
                        SwiftFSPowerFailureCut(
                            eventIndex: eventIndex,
                            phase: phase,
                            survivingSectors: survival
                        )
                    )
                    withScratch { scratch in
                        var value = device
                        _ = Provider.format(
                            &value,
                            volumeIdentifier: volume,
                            nodeCapacity: nodeCapacity,
                            scratch: scratch
                        )
                    }
                    expect(device.didLosePower, "format missed its requested cut")
                    device.restartAfterPowerFailure()
                    withScratch { scratch in
                        switch Provider.mount(
                            device,
                            expectedVolumeIdentifier: volume,
                            scratch: scratch
                        ) {
                        case .failure(.noValidSuperblock):
                            break
                        case .mounted(var provider):
                            let actual = captureSnapshot(
                                &provider,
                                context: "format cut \(eventIndex)/\(phase)/\(survival)"
                            )
                            expect(actual == expected, "format published partial state")
                        case .failure(let failure):
                            fail("format cut returned unexpected mount failure \(failure)")
                        }
                    }
                    crashCases += 1
                }
            }
        }
    }

    private static func recoversExactlyOneCommittedSnapshotAcrossEveryMutation() {
        for operation in SwiftFSPowerFailureOperation.allCases {
            for startingBank: UInt8 in [0, 1] {
                let fixture = makeFixture(
                    for: operation,
                    startingBank: startingBank
                )
                let prior = captureSnapshot(
                    fixture.device,
                    context: "\(operation)/bank\(startingBank) prior"
                )
                let oracle = fixture.device.durableCopy()
                oracle.arm(nil)
                withScratch { scratch in
                    var provider = requireMounted(
                        oracle,
                        scratch: scratch,
                        context: "\(operation) oracle"
                    )
                    expect(
                        apply(operation, to: &provider, allowFailure: false),
                        "\(operation) oracle did not complete"
                    )
                }
                let committed = captureSnapshot(
                    oracle,
                    context: "\(operation)/bank\(startingBank) committed"
                )
                expect(prior != committed, "\(operation) was a no-op")
                verifyPublicationTrace(
                    oracle.events,
                    layout: SwiftFSLayout(
                        geometry: oracle.geometry,
                        nodeCapacity: nodeCapacity
                    )!,
                    sourceBank: startingBank,
                    context: "\(operation)/bank\(startingBank)"
                )

                for eventIndex in oracle.events.indices {
                    for phase in SwiftFSPowerFailureCutPhase.allCases {
                        for survival in SwiftFSPendingSectorSurvival.allCases {
                            let subject = fixture.device.durableCopy()
                            subject.arm(
                                SwiftFSPowerFailureCut(
                                    eventIndex: eventIndex,
                                    phase: phase,
                                    survivingSectors: survival
                                )
                            )
                            withScratch { scratch in
                                var provider = requireMounted(
                                    subject,
                                    scratch: scratch,
                                    context: "\(operation) pre-crash"
                                )
                                _ = apply(
                                    operation,
                                    to: &provider,
                                    allowFailure: true
                                )
                            }
                            let context = "\(operation)/bank\(startingBank)/event"
                                + "\(eventIndex)/\(phase)/\(survival)"
                            expect(subject.didLosePower, "\(context) missed its cut")
                            subject.restartAfterPowerFailure()
                            let actual = captureSnapshot(subject, context: context)
                            expect(
                                actual == prior || actual == committed,
                                "\(context) exposed mixed or torn filesystem state"
                            )
                            if let retired = fixture.retiredIdentifier {
                                assertRetiredIdentifierRejected(
                                    retired,
                                    on: subject,
                                    context: context
                                )
                            }
                            crashCases += 1
                        }
                    }
                }
            }
        }
    }

    private static func rejectsCorruptAndConflictingDurableSnapshots() {
        let fixture = makeFixture(for: .overwriteFile, startingBank: 0)
        let prior = captureSnapshot(fixture.device, context: "corruption prior")
        let committedDevice = fixture.device.durableCopy()
        withScratch { scratch in
            var provider = requireMounted(
                committedDevice,
                scratch: scratch,
                context: "corruption oracle"
            )
            expect(
                apply(.overwriteFile, to: &provider, allowFailure: false),
                "corruption oracle write failed"
            )
        }
        let committed = captureSnapshot(
            committedDevice,
            context: "corruption committed"
        )
        let latest = newestSuperblock(committedDevice)
        let olderBank: UInt8 = latest.activeBank == 0 ? 1 : 0
        let latestRoot = latest.layout.metadataBlock(
            for: SwiftFSOnDisk.rootSlot,
            bank: latest.activeBank
        )!
        let olderRoot = latest.layout.metadataBlock(
            for: SwiftFSOnDisk.rootSlot,
            bank: olderBank
        )!

        for corruption in [
            (block: UInt64(latest.activeBank), offset: 0),
            (block: UInt64(latest.activeBank), offset: 124),
            (block: latestRoot, offset: 0),
            (block: latestRoot, offset: 92),
            (block: latest.layout.dataStartBlock(for: latest.activeBank), offset: 0),
            (
                block: latest.layout.dataStartBlock(for: latest.activeBank),
                offset: SwiftFSOnDisk.dataHeaderByteCount
            ),
        ] {
            let subject = committedDevice.durableCopy()
            subject.corruptDurableByte(
                block: corruption.block,
                byteOffset: corruption.offset
            )
            expect(
                captureSnapshot(subject, context: "newest corruption") == prior,
                "newest corrupt snapshot did not fall back to exact prior state"
            )
            corruptionCases += 1
        }

        let corruptOlder = committedDevice.durableCopy()
        corruptOlder.corruptDurableByte(block: olderRoot, byteOffset: 92)
        expect(
            captureSnapshot(corruptOlder, context: "older corruption") == committed,
            "an older corrupt bank displaced the valid newest snapshot"
        )
        corruptionCases += 1

        let bothSuperblocks = committedDevice.durableCopy()
        bothSuperblocks.corruptDurableByte(block: 0, byteOffset: 124)
        bothSuperblocks.corruptDurableByte(block: 1, byteOffset: 124)
        assertMountFailure(
            .noValidSuperblock,
            on: bothSuperblocks,
            context: "both superblock CRCs"
        )

        let bothSnapshots = committedDevice.durableCopy()
        bothSnapshots.corruptDurableByte(block: latestRoot, byteOffset: 92)
        bothSnapshots.corruptDurableByte(block: olderRoot, byteOffset: 92)
        assertMountFailure(
            .noValidSnapshot,
            on: bothSnapshots,
            context: "both metadata-bank CRCs"
        )

        let foreignVolume = committedDevice.durableCopy()
        replaceSuperblock(
            on: foreignVolume,
            at: UInt64(latest.activeBank),
            with: SwiftFSSuperblock(
                layout: latest.layout,
                volumeIdentifier: VFSVolumeIdentifier(rawValue: volume.rawValue + 1)!,
                sequence: latest.sequence,
                activeBank: latest.activeBank
            )
        )
        assertMountFailure(
            .conflictingSuperblocks,
            on: foreignVolume,
            context: "conflicting durable volume identities"
        )

        let foreignLayout = committedDevice.durableCopy()
        replaceSuperblock(
            on: foreignLayout,
            at: UInt64(latest.activeBank),
            with: SwiftFSSuperblock(
                layout: SwiftFSLayout(
                    geometry: foreignLayout.geometry,
                    nodeCapacity: nodeCapacity - 1
                )!,
                volumeIdentifier: volume,
                sequence: latest.sequence,
                activeBank: latest.activeBank
            )
        )
        assertMountFailure(
            .conflictingSuperblocks,
            on: foreignLayout,
            context: "conflicting durable partition geometries"
        )
    }

    private static func makeFixture(
        for operation: SwiftFSPowerFailureOperation,
        startingBank: UInt8
    ) -> SwiftFSPowerFailureFixture {
        let device = Device(blockCount: blockCount)
        var retiredIdentifier: VFSNodeIdentifier?
        withScratch { scratch in
            var transport = device
            guard case .formatted = Provider.format(
                &transport,
                volumeIdentifier: volume,
                nodeCapacity: nodeCapacity,
                scratch: scratch
            ) else { fail("fixture format failed") }

            var provider = requireMounted(
                device,
                scratch: scratch,
                context: "fixture mount"
            )
            let root = provider.rootNodeIdentifier
            let documents = create(
                &provider,
                parent: root,
                name: "documents",
                kind: .directory,
                second: 1
            )
            _ = create(
                &provider,
                parent: root,
                name: "archive",
                kind: .directory,
                second: 2
            )
            let alpha = create(
                &provider,
                parent: root,
                name: "alpha",
                kind: .regularFile,
                second: 3
            )
            let stable = create(
                &provider,
                parent: root,
                name: "stable",
                kind: .regularFile,
                second: 4
            )
            _ = create(
                &provider,
                parent: root,
                name: "empty",
                kind: .directory,
                second: 5
            )
            let marker = create(
                &provider,
                parent: root,
                name: "marker",
                kind: .regularFile,
                second: 6
            )
            let note = create(
                &provider,
                parent: documents,
                name: "note",
                kind: .regularFile,
                second: 7
            )
            _ = create(
                &provider,
                parent: documents,
                name: "project",
                kind: .directory,
                second: 8
            )

            write(
                &provider,
                node: alpha,
                offset: 0,
                bytes: patternedBytes(count: 610, seed: 0x13)
            )
            write(
                &provider,
                node: stable,
                offset: 0,
                bytes: patternedBytes(count: 501, seed: 0x61)
            )
            write(
                &provider,
                node: note,
                offset: 0,
                bytes: patternedBytes(count: 47, seed: 0xc1)
            )
            write(&provider, node: marker, offset: 0, bytes: [0x33])

            if operation == .recycleRemovedNode {
                let retired = create(
                    &provider,
                    parent: root,
                    name: "retired",
                    kind: .regularFile,
                    second: 20
                )
                write(
                    &provider,
                    node: retired,
                    offset: 0,
                    bytes: patternedBytes(count: 489, seed: 0x9b)
                )
                withName("retired") { name in
                    expect(
                        provider.remove(
                            parent: root,
                            name: name,
                            timestamp: timestamp(21)
                        ) == .completed,
                        "fixture removal did not free its metadata/data slot"
                    )
                }
                retiredIdentifier = retired
            }

            if newestSuperblock(device).activeBank != startingBank {
                write(&provider, node: marker, offset: 0, bytes: [0x44])
            }
            expect(
                newestSuperblock(device).activeBank == startingBank,
                "fixture did not reach requested bank"
            )
        }
        return SwiftFSPowerFailureFixture(
            device: device,
            retiredIdentifier: retiredIdentifier
        )
    }

    @discardableResult
    private static func apply(
        _ operation: SwiftFSPowerFailureOperation,
        to provider: inout Provider,
        allowFailure: Bool
    ) -> Bool {
        let root = provider.rootNodeIdentifier
        switch operation {
        case .createRootFile:
            return attemptCreate(
                &provider,
                parent: root,
                name: "fresh",
                kind: .regularFile,
                allowFailure: allowFailure
            )
        case .createNestedFile:
            let documents = lookup(&provider, parent: root, name: "documents")
            return attemptCreate(
                &provider,
                parent: documents,
                name: "fresh",
                kind: .regularFile,
                allowFailure: allowFailure
            )
        case .createDirectory:
            return attemptCreate(
                &provider,
                parent: root,
                name: "new-directory",
                kind: .directory,
                allowFailure: allowFailure
            )
        case .overwriteFile:
            let alpha = lookup(&provider, parent: root, name: "alpha")
            return attemptWrite(
                &provider,
                node: alpha,
                offset: 33,
                bytes: patternedBytes(count: 95, seed: 0xe1),
                allowFailure: allowFailure
            )
        case .appendAcrossBlocks:
            let alpha = lookup(&provider, parent: root, name: "alpha")
            return attemptWrite(
                &provider,
                node: alpha,
                offset: 610,
                bytes: patternedBytes(count: 417, seed: 0xa4),
                allowFailure: allowFailure
            )
        case .sparseWrite:
            let alpha = lookup(&provider, parent: root, name: "alpha")
            return attemptWrite(
                &provider,
                node: alpha,
                offset: 1_441,
                bytes: patternedBytes(count: 73, seed: 0xd2),
                allowFailure: allowFailure
            )
        case .overwriteNestedFile:
            let documents = lookup(&provider, parent: root, name: "documents")
            let note = lookup(&provider, parent: documents, name: "note")
            return attemptWrite(
                &provider,
                node: note,
                offset: 11,
                bytes: patternedBytes(count: 513, seed: 0x35),
                allowFailure: allowFailure
            )
        case .renameWithinDirectory:
            return attemptRename(
                &provider,
                sourceParent: root,
                sourceName: "alpha",
                destinationParent: root,
                destinationName: "renamed-alpha",
                allowFailure: allowFailure
            )
        case .renameAcrossDirectories:
            let documents = lookup(&provider, parent: root, name: "documents")
            let archive = lookup(&provider, parent: root, name: "archive")
            return attemptRename(
                &provider,
                sourceParent: documents,
                sourceName: "note",
                destinationParent: archive,
                destinationName: "archived-note",
                allowFailure: allowFailure
            )
        case .renameDirectoryAcrossDirectories:
            let documents = lookup(&provider, parent: root, name: "documents")
            let archive = lookup(&provider, parent: root, name: "archive")
            return attemptRename(
                &provider,
                sourceParent: documents,
                sourceName: "project",
                destinationParent: archive,
                destinationName: "moved-project",
                allowFailure: allowFailure
            )
        case .removePackedDataFile:
            return attemptRemove(
                &provider,
                parent: root,
                name: "alpha",
                allowFailure: allowFailure
            )
        case .removeNestedFile:
            let documents = lookup(&provider, parent: root, name: "documents")
            return attemptRemove(
                &provider,
                parent: documents,
                name: "note",
                allowFailure: allowFailure
            )
        case .removeEmptyDirectory:
            return attemptRemove(
                &provider,
                parent: root,
                name: "empty",
                allowFailure: allowFailure
            )
        case .recycleRemovedNode:
            return attemptCreate(
                &provider,
                parent: root,
                name: "replacement",
                kind: .regularFile,
                allowFailure: allowFailure
            )
        }
    }

    private static func verifyPublicationTrace(
        _ events: [SwiftFSPowerFailureDeviceEvent],
        layout: SwiftFSLayout,
        sourceBank: UInt8,
        context: String
    ) {
        let targetBank: UInt8 = sourceBank == 0 ? 1 : 0
        var publicationIndex: Int?
        var synchronizationCount = 0
        for (index, event) in events.enumerated() {
            switch event {
            case .synchronize:
                synchronizationCount += 1
            case .write(let block):
                if block < SwiftFSLayout.superblockCount {
                    expect(
                        block == UInt64(targetBank),
                        "\(context) rewrote the confirmed superblock"
                    )
                    expect(publicationIndex == nil, "\(context) published twice")
                    publicationIndex = index
                    expect(
                        synchronizationCount == 1,
                        "\(context) published without a preceding snapshot barrier"
                    )
                } else {
                    expect(publicationIndex == nil, "\(context) mutated after publish")
                    let metadataStart = layout.metadataStartBlock(for: targetBank)
                    let metadataEnd = metadataStart + UInt64(layout.nodeCapacity)
                    let dataStart = layout.dataStartBlock(for: targetBank)
                    let dataEnd = dataStart + layout.dataBankBlockCount
                    expect(
                        (block >= metadataStart && block < metadataEnd)
                            || (block >= dataStart && block < dataEnd),
                        "\(context) overwrote the previously confirmed bank"
                    )
                }
            }
        }
        guard let publicationIndex else { fail("\(context) did not publish") }
        expect(synchronizationCount == 2, "\(context) omitted a durable barrier")
        expect(
            publicationIndex + 1 == events.count - 1
                && events.last == .synchronize,
            "\(context) did not finish by synchronizing its publication"
        )
        publicationTraces += 1
    }

    private static func captureSnapshot(
        _ device: Device,
        context: String
    ) -> Snapshot {
        withScratchResult { scratch in
            var provider = requireMounted(device, scratch: scratch, context: context)
            return captureSnapshot(&provider, context: context)
        }
    }

    private static func captureSnapshot(
        _ provider: inout Provider,
        context: String
    ) -> Snapshot {
        var nodes: Snapshot = []
        appendSnapshot(
            of: provider.rootNodeIdentifier,
            path: "/",
            provider: &provider,
            into: &nodes,
            context: context
        )
        return nodes
    }

    private static func appendSnapshot(
        of identifier: VFSNodeIdentifier,
        path: String,
        provider: inout Provider,
        into nodes: inout Snapshot,
        context: String
    ) {
        guard case .metadata(let metadata) = provider.metadata(for: identifier) else {
            fail("\(context) could not read metadata for \(path)")
        }
        if metadata.kind == .regularFile {
            guard metadata.byteCount <= UInt64(Int.max) else {
                fail("\(context) exposed an impossible file length")
            }
            var bytes = [UInt8](repeating: 0, count: Int(metadata.byteCount))
            let result = bytes.withUnsafeMutableBytes { output in
                provider.read(node: identifier, at: 0, into: output)
            }
            expect(
                result == .transferred(byteCount: bytes.count),
                "\(context) could not read exact contents for \(path)"
            )
            nodes.append(
                SwiftFSPowerFailureSnapshotNode(
                    path: path,
                    metadata: metadata,
                    contents: bytes
                )
            )
            return
        }

        expect(metadata.kind == .directory, "\(context) exposed unsupported node")
        nodes.append(
            SwiftFSPowerFailureSnapshotNode(
                path: path,
                metadata: metadata,
                contents: []
            )
        )

        var children: [(name: String, identifier: VFSNodeIdentifier)] = []
        var nameBuffer = [UInt8](repeating: 0, count: 255)
        var cookie = VFSDirectoryCookie.start
        while true {
            let result = nameBuffer.withUnsafeMutableBytes {
                output -> SwiftFSPowerFailureDirectoryRead in
                switch provider.readDirectory(
                    node: identifier,
                    after: cookie,
                    nameOutput: output
                ) {
                case .end:
                    return .end
                case .entry(let entry, let nextCookie):
                    // `entry.name` borrows `output`; copy it before leaving the
                    // buffer's lifetime rather than returning the borrowed view.
                    var nameBytes: [UInt8] = []
                    for index in 0..<entry.name.byteCount {
                        guard let byte = entry.name.byte(at: index) else {
                            fail("\(context) returned a truncated directory name")
                        }
                        nameBytes.append(byte)
                    }
                    return .entry(
                        name: String(decoding: nameBytes, as: UTF8.self),
                        identifier: entry.identifier,
                        nextCookie: nextCookie
                    )
                case .failure(let failure):
                    return .failure(failure)
                case .staleCookie:
                    return .staleCookie
                case .nameBufferTooSmall:
                    return .nameBufferTooSmall
                }
            }
            switch result {
            case .end:
                for child in children {
                    let childPath = path == "/"
                        ? "/" + child.name
                        : path + "/" + child.name
                    appendSnapshot(
                        of: child.identifier,
                        path: childPath,
                        provider: &provider,
                        into: &nodes,
                        context: context
                    )
                }
                return
            case .entry(let name, let identifier, let nextCookie):
                children.append(
                    (
                        name: name,
                        identifier: identifier
                    )
                )
                cookie = nextCookie
            case .failure(let failure):
                fail("\(context) failed to enumerate \(path): \(failure)")
            case .staleCookie:
                fail("\(context) invalidated an unmodified directory cookie")
            case .nameBufferTooSmall:
                fail("\(context) exceeded the bounded VFS name length")
            }
        }
    }

    private static func assertRetiredIdentifierRejected(
        _ identifier: VFSNodeIdentifier,
        on device: Device,
        context: String
    ) {
        withScratch { scratch in
            var provider = requireMounted(device, scratch: scratch, context: context)
            guard case .failure(.notFound) = provider.metadata(for: identifier) else {
                fail("\(context) resurrected a retired metadata identifier")
            }
            var output = [UInt8](repeating: 0, count: 1)
            let result = output.withUnsafeMutableBytes { bytes in
                provider.read(node: identifier, at: 0, into: bytes)
            }
            expect(
                result == .failure(.notFound),
                "\(context) aliased a retired data identifier"
            )
        }
    }

    private static func assertMountFailure(
        _ expected: SwiftFSMountFailure,
        on device: Device,
        context: String
    ) {
        withScratch { scratch in
            guard case .failure(let actual) = Provider.mount(
                device,
                expectedVolumeIdentifier: volume,
                scratch: scratch
            ), actual == expected else {
                fail("\(context) did not fail closed with \(expected)")
            }
        }
        corruptionCases += 1
    }

    private static func replaceSuperblock(
        on device: Device,
        at logicalBlock: UInt64,
        with superblock: SwiftFSSuperblock
    ) {
        withScratch { scratch in
            let block = UnsafeMutableRawBufferPointer(
                start: scratch.baseAddress!,
                count: blockByteCount
            )
            SwiftFSOnDisk.encodeSuperblock(superblock, into: block)
            device.replaceDurableBlock(logicalBlock, with: block)
        }
    }

    private static func newestSuperblock(_ device: Device) -> SwiftFSSuperblock {
        withScratchResult { scratch in
            let block = UnsafeMutableRawBufferPointer(
                start: scratch.baseAddress!,
                count: blockByteCount
            )
            var newest: SwiftFSSuperblock?
            for blockIndex: UInt64 in [0, 1] {
                expect(
                    device.readBlock(at: blockIndex, into: block) == .success,
                    "could not inspect durable superblock"
                )
                guard let candidate = SwiftFSOnDisk.decodeSuperblock(
                    block,
                    geometry: device.geometry
                ), candidate.activeBank == UInt8(blockIndex) else {
                    continue
                }
                if newest == nil || candidate.sequence > newest!.sequence {
                    newest = candidate
                }
            }
            guard let newest else { fail("fixture had no valid durable superblock") }
            return newest
        }
    }

    private static func requireMounted(
        _ device: Device,
        scratch: UnsafeMutableRawBufferPointer,
        context: String
    ) -> Provider {
        switch Provider.mount(
            device,
            expectedVolumeIdentifier: volume,
            scratch: scratch
        ) {
        case .mounted(let provider):
            return provider
        case .failure(let failure):
            fail("\(context) mount failed: \(failure)")
        }
    }

    private static func create(
        _ provider: inout Provider,
        parent: VFSNodeIdentifier,
        name: String,
        kind: VFSNodeKind,
        second: Int64
    ) -> VFSNodeIdentifier {
        withName(name) { view in
            guard case .created(let metadata) = provider.create(
                parent: parent,
                name: view,
                kind: kind,
                timestamp: timestamp(second)
            ) else { fail("fixture create \(name) failed") }
            return metadata.identifier
        }
    }

    private static func lookup(
        _ provider: inout Provider,
        parent: VFSNodeIdentifier,
        name: String
    ) -> VFSNodeIdentifier {
        withName(name) { view in
            guard case .node(let metadata) = provider.lookup(
                parent: parent,
                name: view
            ) else { fail("fixture lookup \(name) failed") }
            return metadata.identifier
        }
    }

    private static func write(
        _ provider: inout Provider,
        node: VFSNodeIdentifier,
        offset: UInt64,
        bytes: [UInt8]
    ) {
        expect(
            attemptWrite(
                &provider,
                node: node,
                offset: offset,
                bytes: bytes,
                allowFailure: false
            ),
            "fixture write failed"
        )
    }

    private static func attemptCreate(
        _ provider: inout Provider,
        parent: VFSNodeIdentifier,
        name: String,
        kind: VFSNodeKind,
        allowFailure: Bool
    ) -> Bool {
        withName(name) { view in
            switch provider.create(
                parent: parent,
                name: view,
                kind: kind,
                timestamp: timestamp(100)
            ) {
            case .created:
                return true
            case .failure(let failure):
                if !allowFailure { fail("create \(name) failed: \(failure)") }
                return false
            }
        }
    }

    private static func attemptWrite(
        _ provider: inout Provider,
        node: VFSNodeIdentifier,
        offset: UInt64,
        bytes: [UInt8],
        allowFailure: Bool
    ) -> Bool {
        bytes.withUnsafeBytes { input in
            let result = provider.write(node: node, at: offset, from: input)
            if result == .transferred(byteCount: bytes.count) { return true }
            if !allowFailure { fail("write at \(offset) failed: \(result)") }
            return false
        }
    }

    private static func attemptRemove(
        _ provider: inout Provider,
        parent: VFSNodeIdentifier,
        name: String,
        allowFailure: Bool
    ) -> Bool {
        withName(name) { view in
            let result = provider.remove(
                parent: parent,
                name: view,
                timestamp: timestamp(100)
            )
            if result == .completed { return true }
            if !allowFailure { fail("remove \(name) failed: \(result)") }
            return false
        }
    }

    private static func attemptRename(
        _ provider: inout Provider,
        sourceParent: VFSNodeIdentifier,
        sourceName: String,
        destinationParent: VFSNodeIdentifier,
        destinationName: String,
        allowFailure: Bool
    ) -> Bool {
        withName(sourceName) { oldName in
            withName(destinationName) { newName in
                let result = provider.rename(
                    sourceParent: sourceParent,
                    sourceName: oldName,
                    destinationParent: destinationParent,
                    destinationName: newName,
                    timestamp: timestamp(100)
                )
                if result == .completed { return true }
                if !allowFailure {
                    fail("rename \(sourceName) -> \(destinationName) failed: \(result)")
                }
                return false
            }
        }
    }

    private static func patternedBytes(count: Int, seed: UInt8) -> [UInt8] {
        (0..<count).map { index in
            seed &+ UInt8(truncatingIfNeeded: index &* 37)
        }
    }

    private static func withName<Result>(
        _ string: String,
        _ body: (VFSNameView) -> Result
    ) -> Result {
        Array(string.utf8).withUnsafeBytes { raw in
            guard case .name(let view) = VFSNameValidator.validate(raw) else {
                fail("invalid matrix fixture name \(string)")
            }
            return body(view)
        }
    }

    private static func timestamp(_ second: Int64) -> VFSTimestamp {
        VFSTimestamp(secondsSinceUnixEpoch: second, nanoseconds: 0)!
    }

    private static func withScratch(
        _ body: (UnsafeMutableRawBufferPointer) -> Void
    ) {
        withScratchResult(body)
    }

    private static func withScratchResult<Result>(
        _ body: (UnsafeMutableRawBufferPointer) -> Result
    ) -> Result {
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: blockByteCount * 2,
            alignment: 8
        )
        defer { pointer.deallocate() }
        return body(
            UnsafeMutableRawBufferPointer(
                start: pointer,
                count: blockByteCount * 2
            )
        )
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition { fail(message()) }
    }

    private static func fail(_ message: String) -> Never {
        fatalError("SwiftFS power-failure matrix: \(message)")
    }
}
