private enum PersistentLogTestDeviceEvent: Equatable {
    case write(UInt64)
    case synchronize
}

private final class CountingPersistentLogBlockDevice: BlockDevice {
    let base: MemoryBlockDevice
    var readCount = 0
    var synchronizationCount = 0
    var failSynchronizationNumber: Int?
    var events: [PersistentLogTestDeviceEvent] = []

    var geometry: BlockDeviceGeometry { base.geometry }

    init(blockCount: UInt64) {
        base = MemoryBlockDevice(blockCount: blockCount)
    }

    func readBlock(
        at logicalBlock: UInt64,
        into output: UnsafeMutableRawBufferPointer
    ) -> BlockDeviceIOResult {
        readCount += 1
        return base.readBlock(at: logicalBlock, into: output)
    }

    func writeBlock(
        at logicalBlock: UInt64,
        from input: UnsafeRawBufferPointer
    ) -> BlockDeviceIOResult {
        events.append(.write(logicalBlock))
        return base.writeBlock(at: logicalBlock, from: input)
    }

    func synchronize() -> BlockDeviceIOResult {
        synchronizationCount += 1
        events.append(.synchronize)
        if synchronizationCount == failSynchronizationNumber {
            return .transportFailure
        }
        return base.synchronize()
    }
}

@main
struct PersistentLogStoreTests {
    static func main() {
        formatsAndSeparatesTheDataVolume()
        publishesDataVolumeOnlyAfterDurableLogInitialization()
        boundsTheLogArenaByBytesForLargeBlocks()
        persistsAndBoundsKernelLogRecords()
        rejectsOutOfWindowReadsWithoutTouchingMedia()
        recoversFromTornRecordsAndOneBadSuperblock()
        roundTripsStructuredKernelEvents()
        rejectsInvalidStructuredKernelEvents()
        matchesTheVolatileRingRecordABI()
        recoversIncrementallyWithinCallerBlockBudgets()
        print("persistent log store host tests: 10 groups passed")
    }

    private static func boundsTheLogArenaByBytesForLargeBlocks() {
        let geometry = BlockDeviceGeometry(
            logicalBlockByteCount: 4_096,
            logicalBlockCount: 20_000
        )!
        expect(
            SwiftOSDataVolumeLayout(
                geometry: geometry,
                kernelLogBlockCount: 8_192
            ) != nil,
            "32 MiB 4K-block log arena was rejected"
        )
        expect(
            SwiftOSDataVolumeLayout(
                geometry: geometry,
                kernelLogBlockCount: 8_193
            ) == nil,
            "4K-block log arena exceeded the byte cap"
        )
    }

    private static func formatsAndSeparatesTheDataVolume() {
        let device = MemoryBlockDevice(blockCount: 24)
        device.bytes = [UInt8](repeating: 0xa5, count: device.bytes.count)
        withScratch { scratch in
            var formatter = device
            expect(
                SwiftOSDataVolume.initializeEmpty(
                    &formatter,
                    kernelLogBlockCount: 6,
                    scratch: scratch
                ) == .formatted(
                    SwiftOSDataVolumeLayout(
                        geometry: device.geometry,
                        kernelLogBlockCount: 6
                    )!
                ),
                "data volume formatting failed"
            )
            var opener = device
            guard case .volume(let layout) = SwiftOSDataVolume.open(
                &opener,
                scratch: scratch
            ) else { fail("formatted volume did not reopen") }
            expect(layout.kernelLogStartBlock == 2, "log arena start")
            expect(layout.kernelLogBlockCount == 6, "log arena size")
            expect(layout.userDataStartBlock == 8, "user arena start")
            expect(layout.userDataBlockCount == 16, "user arena size")
            expect(
                device.bytes[8 * 512] == 0xa5
                    && device.bytes[device.bytes.count - 1] == 0xa5,
                "formatting erased the user-data arena"
            )
        }
    }

    private static func publishesDataVolumeOnlyAfterDurableLogInitialization() {
        let device = CountingPersistentLogBlockDevice(blockCount: 16)
        withScratch { scratch in
            var formatter = device
            guard case .formatted = SwiftOSDataVolume.initializeEmpty(
                &formatter,
                kernelLogBlockCount: 3,
                scratch: scratch
            ) else { fail("ordered data-volume initialization failed") }
        }
        expect(
            device.events == [
                .write(2), .write(3), .write(4), .synchronize,
                .write(0), .write(1), .synchronize,
            ],
            "data-volume superblocks preceded the durable empty log arena"
        )

        let interrupted = CountingPersistentLogBlockDevice(blockCount: 16)
        interrupted.base.bytes[0] = 0x5a
        interrupted.base.bytes[512] = 0xa5
        interrupted.failSynchronizationNumber = 1
        withScratch { scratch in
            var formatter = interrupted
            expect(
                SwiftOSDataVolume.initializeEmpty(
                    &formatter,
                    kernelLogBlockCount: 3,
                    scratch: scratch
                ) == .synchronizeFailed(.transportFailure),
                "undurable log initialization was reported as formatted"
            )
        }
        expect(
            interrupted.base.bytes[0] == 0x5a
                && interrupted.base.bytes[512] == 0xa5,
            "failed arena durability published a data-volume superblock"
        )
    }

    private static func persistsAndBoundsKernelLogRecords() {
        let device = formattedDevice(blockCount: 16, logBlocks: 2)
        withScratch { scratch in
            var store = openStore(device, scratch: scratch)
            expect(
                append([1, 2, 3], timestamp: 10, to: &store)
                    == .appended(sequence: 1),
                "first append"
            )
            expect(
                append([4, 5], timestamp: 20, to: &store)
                    == .appended(sequence: 2),
                "second append"
            )
            expect(
                append([6], timestamp: 30, to: &store)
                    == .appended(sequence: 3),
                "wrapped append"
            )

            var output = [UInt8](repeating: 0, count: 8)
            output.withUnsafeMutableBytes {
                expect(
                    store.read(sequence: 1, into: $0) == .notFound,
                    "overwritten record remained visible"
                )
                expect(
                    store.read(sequence: 2, into: $0)
                        == .record(
                            PersistentLogRecordMetadata(
                                sequence: 2,
                                timestampTicks: 20,
                                payloadByteCount: 2
                            )
                        ),
                    "retained record could not be read"
                )
            }
            expect(output[0] == 4 && output[1] == 5, "payload changed")

            let reopened = openStore(device, scratch: scratch)
            expect(reopened.newestSequence == 3, "recovery head changed")
        }
    }

    private static func rejectsOutOfWindowReadsWithoutTouchingMedia() {
        let device = CountingPersistentLogBlockDevice(blockCount: 16)
        withScratch { scratch in
            var formatter = device
            guard case .formatted = SwiftOSDataVolume.initializeEmpty(
                &formatter,
                kernelLogBlockCount: 2,
                scratch: scratch
            ) else { fail("bounded log-read fixture formatting failed") }

            guard case .store(var store) = PersistentLogStore.open(
                device: device,
                scratch: scratch
            ) else { fail("bounded log-read fixture did not mount") }
            var output = [UInt8](repeating: 0, count: 8)
            var readsBeforeProbe = device.readCount
            output.withUnsafeMutableBytes {
                expect(
                    store.read(sequence: 1, into: $0) == .notFound,
                    "empty persistent log exposed a record"
                )
            }
            expect(
                device.readCount == readsBeforeProbe,
                "empty persistent-log lookup touched media"
            )

            expect(
                append([1], timestamp: 1, to: &store)
                    == .appended(sequence: 1),
                "first bounded log append failed"
            )
            expect(
                append([2], timestamp: 2, to: &store)
                    == .appended(sequence: 2),
                "second bounded log append failed"
            )
            expect(
                append([3], timestamp: 3, to: &store)
                    == .appended(sequence: 3),
                "wrapped bounded log append failed"
            )

            readsBeforeProbe = device.readCount
            output.withUnsafeMutableBytes {
                expect(
                    store.read(sequence: 1, into: $0) == .notFound,
                    "expired persistent-log sequence remained visible"
                )
                expect(
                    store.read(sequence: 4, into: $0) == .notFound,
                    "future persistent-log sequence became visible"
                )
            }
            expect(
                device.readCount == readsBeforeProbe,
                "out-of-window persistent-log lookup touched media"
            )

            device.failSynchronizationNumber = device.synchronizationCount + 1
            expect(
                append([4], timestamp: 4, to: &store)
                    == .synchronizeFailed(.transportFailure),
                "undurable persistent-log append was reported as committed"
            )
            output.withUnsafeMutableBytes {
                expect(
                    store.read(sequence: 4, into: $0) == .notFound,
                    "failed append was visible through the live log store"
                )
            }
            expect(
                device.readCount == readsBeforeProbe,
                "failed uncommitted append required a media lookup"
            )

            output.withUnsafeMutableBytes {
                guard case .record(let metadata) = store.read(
                    sequence: 3,
                    into: $0
                ) else { fail("retained log sequence did not remain readable") }
                expect(metadata.sequence == 3, "retained log sequence changed")
            }
            expect(
                device.readCount == readsBeforeProbe + 1,
                "retained persistent-log lookup exceeded one block read"
            )
            print("Persistent-log absent/future/expired lookups: zero block reads")
        }
    }

    private static func recoversFromTornRecordsAndOneBadSuperblock() {
        let device = formattedDevice(blockCount: 18, logBlocks: 4)
        withScratch { scratch in
            var store = openStore(device, scratch: scratch)
            _ = append([0x10], timestamp: 1, to: &store)
            _ = append([0x20], timestamp: 2, to: &store)

            // Sequence two occupies log slot one, physical block three.
            device.bytes[3 * 512 + 40] ^= 0xff
            var recovered = openStore(device, scratch: scratch)
            expect(recovered.newestSequence == 1, "torn newest record was accepted")
            expect(
                append([0x30], timestamp: 3, to: &recovered)
                    == .appended(sequence: 2),
                "recovery did not reuse the uncommitted sequence"
            )

            device.bytes[0] ^= 0xff
            var oneHeader = device
            guard case .volume = SwiftOSDataVolume.open(
                &oneHeader,
                scratch: scratch
            ) else { fail("backup superblock was not used") }
            device.bytes[512] ^= 0xff
            var noHeaders = device
            expect(
                SwiftOSDataVolume.open(&noHeaders, scratch: scratch)
                    == .failure(.missingSuperblock),
                "volume with no valid superblock was accepted"
            )
        }
    }

    private static func roundTripsStructuredKernelEvents() {
        let entry = KernelLogEntry(
            sequence: 99,
            event: KernelLogEvent(
                timestampTicks: 123_456,
                level: .error,
                subsystem: .drivers,
                eventCode: 0x1234_5678,
                processorID: 3,
                flags: 7,
                argument0: 8,
                argument1: 9
            )
        )
        var bytes = [UInt8](repeating: 0, count: 48)
        bytes.withUnsafeMutableBytes {
            expect(
                PersistentKernelLogCodec.encode(entry, into: $0),
                "kernel event encode failed"
            )
        }
        let decoded = bytes.withUnsafeBytes {
            PersistentKernelLogCodec.decode($0)
        }
        expect(decoded == entry, "kernel event payload changed")

        let device = formattedDevice(blockCount: 12, logBlocks: 3)
        withScratch { scratch in
            var store = openStore(device, scratch: scratch)
            expect(
                store.appendKernelLogEntry(entry) == .appended(sequence: 1),
                "structured kernel event append failed"
            )
        }
    }

    private static func rejectsInvalidStructuredKernelEvents() {
        let event = KernelLogEvent(
            timestampTicks: 1,
            level: .info,
            subsystem: .boot,
            eventCode: 2
        )
        let zeroSequence = KernelLogEntry(sequence: 0, event: event)
        var bytes = [UInt8](
            repeating: 0,
            count: PersistentKernelLogCodec.payloadByteCount
        )
        bytes.withUnsafeMutableBytes { output in
            expect(
                !PersistentKernelLogCodec.encode(zeroSequence, into: output),
                "persistent codec encoded the reserved zero kernel sequence"
            )
            expect(
                PersistentKernelLogCodec.encode(
                    KernelLogEntry(sequence: 1, event: event),
                    into: output
                ),
                "valid kernel event fixture was rejected"
            )
        }

        var zeroPayload = bytes
        for index in 0..<8 { zeroPayload[index] = 0 }
        zeroPayload.withUnsafeBytes { input in
            expect(
                PersistentKernelLogCodec.decode(input) == nil,
                "persistent codec decoded the reserved zero kernel sequence"
            )
        }

        let oversized = bytes + [0]
        oversized.withUnsafeBytes { input in
            expect(
                PersistentKernelLogCodec.decode(input) == nil,
                "persistent codec accepted a noncanonical payload size"
            )
        }

        let device = formattedDevice(blockCount: 12, logBlocks: 3)
        withScratch { scratch in
            var store = openStore(device, scratch: scratch)
            expect(
                store.appendKernelLogEntry(zeroSequence) == .encoderRejected,
                "reserved zero kernel sequence reached persistent media"
            )
        }
    }

    private static func matchesTheVolatileRingRecordABI() {
        let event = KernelLogEvent(
            timestampTicks: 0x0102_0304_0506_0708,
            level: .notice,
            subsystem: .memory,
            eventCode: 0x1122_3344,
            processorID: 0x5566_7788,
            flags: 0x99aa_bbcc,
            argument0: 0xddee_ff00_1234_5678,
            argument1: 0x8877_6655_4433_2211
        )
        var ringBytes = [UInt8](repeating: 0, count: KernelLogRing.recordByteCount)
        ringBytes.withUnsafeMutableBytes { storage in
            var ring = KernelLogRing(storage: storage)!
            expect(
                ring.append(event) == .appended(
                    sequence: 1,
                    overwrittenSequence: nil
                ),
                "volatile ring fixture append failed"
            )
        }
        var persistentBytes = [UInt8](
            repeating: 0,
            count: PersistentKernelLogCodec.payloadByteCount
        )
        persistentBytes.withUnsafeMutableBytes { output in
            expect(
                PersistentKernelLogCodec.encode(
                    KernelLogEntry(sequence: 1, event: event),
                    into: output
                ),
                "persistent ABI fixture encode failed"
            )
        }
        expect(
            persistentBytes == ringBytes,
            "persistent kernel-log payload drifted from the volatile ring ABI"
        )
    }

    private static func recoversIncrementallyWithinCallerBlockBudgets() {
        let device = formattedDevice(blockCount: 16, logBlocks: 4)
        withScratch { scratch in
            guard case .recovery(var recovery) =
                    PersistentLogStoreRecovery<MemoryBlockDevice>.begin(
                        device: device,
                        scratch: scratch
                    )
            else { fail("incremental recovery did not validate superblocks") }
            expect(
                recovery.advance(maximumBlockCount: 0)
                    .isProgress(scanned: 0, total: 4),
                "zero budget consumed recovery work"
            )
            var expected: UInt64 = 1
            while expected < 4 {
                expect(
                    recovery.advance(maximumBlockCount: 1)
                        .isProgress(scanned: expected, total: 4),
                    "incremental scan exceeded one block"
                )
                expected += 1
            }
            guard case .store(let opened) = recovery.advance(
                      maximumBlockCount: 1
                  )
            else { fail("incremental recovery did not complete") }
            expect(opened.newestSequence == nil, "empty arena manufactured a head")
        }
    }

    private static func formattedDevice(
        blockCount: UInt64,
        logBlocks: UInt64
    ) -> MemoryBlockDevice {
        let device = MemoryBlockDevice(blockCount: blockCount)
        withScratch { scratch in
            var formatter = device
            guard case .formatted = SwiftOSDataVolume.initializeEmpty(
                &formatter,
                kernelLogBlockCount: logBlocks,
                scratch: scratch
            ) else { fail("test volume format failed") }
        }
        return device
    }

    private static func openStore(
        _ device: MemoryBlockDevice,
        scratch: UnsafeMutableRawBufferPointer
    ) -> PersistentLogStore<MemoryBlockDevice> {
        switch PersistentLogStore.open(device: device, scratch: scratch) {
        case .store(let store): return store
        case .failure: fail("test log store open failed")
        }
    }

    private static func append<Device: BlockDevice>(
        _ payload: [UInt8],
        timestamp: UInt64,
        to store: inout PersistentLogStore<Device>
    ) -> PersistentLogAppendResult {
        store.append(
            payloadByteCount: payload.count,
            timestampTicks: timestamp
        ) { output in
            payload.withUnsafeBytes { source in
                guard let destination = output.baseAddress,
                      let sourceAddress = source.baseAddress
                else { return false }
                destination.copyMemory(
                    from: sourceAddress,
                    byteCount: payload.count
                )
                return true
            }
        }
    }

    private static func withScratch(
        _ body: (UnsafeMutableRawBufferPointer) -> Void
    ) {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 512, alignment: 8)
        defer { pointer.deallocate() }
        body(UnsafeMutableRawBufferPointer(start: pointer, count: 512))
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: StaticString
    ) {
        if !condition() { fail(message) }
    }

    private static func fail(_ message: StaticString) -> Never {
        fatalError("FAIL: \(message)")
    }
}

private extension PersistentLogStoreRecoveryStep {
    func isProgress(scanned: UInt64, total: UInt64) -> Bool {
        guard case .progress(let actualScanned, let actualTotal) = self else {
            return false
        }
        return actualScanned == scanned && actualTotal == total
    }
}
