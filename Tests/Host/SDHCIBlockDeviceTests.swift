private final class TestSDHCIEventLog {
    var entries: [String] = []
}

private final class TestSDCardBoard: SDCardBoardControl {
    var result = SDCardBoardPreparationResult.ready
    var calls: [(UInt64, UInt64)] = []
    let eventLog: TestSDHCIEventLog?

    init(eventLog: TestSDHCIEventLog? = nil) {
        self.eventLog = eventLog
    }

    func prepareSDCard(
        maximumPollCount: UInt64,
        maximumElapsedTicks: UInt64
    ) -> SDCardBoardPreparationResult {
        calls.append((maximumPollCount, maximumElapsedTicks))
        eventLog?.entries.append("board.prepare")
        return result
    }
}

private final class TestSDHCIHardware {
    var bytes = [UInt8](repeating: 0, count: 0x100)
    var commands: [(index: UInt8, argument: UInt32)] = []
    var counter: UInt64 = 0
    var ticksPerSpin: UInt64 = 1
    var spinCount = 0
    var resetStuck = false
    var clockStuck = false
    var operatingConditionsReady = true
    var operatingConditionsHighCapacity = true
    var operatingConditionsVoltage: UInt32 = 0x00ff_8000
    var appCommandAccepted = true
    var r6Status: UInt32 = 0
    var suppressCommandCompletion = false
    var completeCommandAfterSpinCount: Int?
    var pendingCommandCompletion: UInt32?
    var busyTransferCompletes = true
    var busyErrorStatus: UInt32 = 0
    var readCompletionErrorStatus: UInt32 = 0
    var writeResponseStatus: UInt32 = 0
    var queuedCardStatusResponses: [UInt32] = []
    var readBlock = [UInt8](repeating: 0, count: 512)
    var writtenBlock = [UInt8]()
    var dataWordIndex = 0
    var csdWords = [UInt32](repeating: 0, count: 4)
    var spinObserver: ((TestSDHCIHardware) -> Void)?
    let eventLog: TestSDHCIEventLog?

    init(eventLog: TestSDHCIEventLog? = nil) {
        self.eventLog = eventLog
        write32Raw(0x40, (1 << 24) | 1) // 3.3 V and a timeout clock.
        write16Raw(0xfe, 2) // SDHCI 3.00.
        setCSDField(high: 127, low: 126, value: 1)
        setCSDField(high: 69, low: 48, value: 31)
        var index = 0
        while index < readBlock.count {
            readBlock[index] = UInt8(truncatingIfNeeded: index ^ 0xa5)
            index += 1
        }
    }

    func read8(_ offset: UInt) -> UInt8 { bytes[Int(offset)] }

    func read16(_ offset: UInt) -> UInt16 {
        let index = Int(offset)
        return UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
    }

    func read32(_ offset: UInt) -> UInt32 {
        if offset == 0x20 {
            let byteIndex = dataWordIndex * 4
            dataWordIndex += 1
            if dataWordIndex == 128, readCompletionErrorStatus != 0 {
                write32Raw(
                    0x30,
                    read32Raw(0x30) | (1 << 1) | readCompletionErrorStatus
                )
            }
            return UInt32(readBlock[byteIndex])
                | UInt32(readBlock[byteIndex + 1]) << 8
                | UInt32(readBlock[byteIndex + 2]) << 16
                | UInt32(readBlock[byteIndex + 3]) << 24
        }
        return read32Raw(offset)
    }

    func write8(_ value: UInt8, _ offset: UInt) {
        if offset == 0x2f {
            eventLog?.entries.append("host.reset")
            bytes[Int(offset)] = resetStuck ? value : 0
            return
        }
        if offset == 0x29, value == 0 {
            eventLog?.entries.append("host.powerOff")
        }
        bytes[Int(offset)] = value
    }

    func write16(_ value: UInt16, _ offset: UInt) {
        if offset == 0x2c {
            if value == 0 { eventLog?.entries.append("host.clockOff") }
            var clock = value
            if value & 1 != 0, !clockStuck { clock |= 1 << 1 }
            write16Raw(offset, clock)
            return
        }
        write16Raw(offset, value)
    }

    func write32(_ value: UInt32, _ offset: UInt) {
        switch offset {
        case 0x0c:
            write32Raw(offset, value)
            issueCommand(value)
        case 0x20:
            writtenBlock.append(UInt8(truncatingIfNeeded: value))
            writtenBlock.append(UInt8(truncatingIfNeeded: value >> 8))
            writtenBlock.append(UInt8(truncatingIfNeeded: value >> 16))
            writtenBlock.append(UInt8(truncatingIfNeeded: value >> 24))
        case 0x30:
            write32Raw(offset, read32Raw(offset) & ~value)
        default:
            write32Raw(offset, value)
        }
    }

    private func issueCommand(_ combined: UInt32) {
        let index = UInt8(truncatingIfNeeded: combined >> 24) & 0x3f
        let argument = read32Raw(0x08)
        commands.append((index, argument))
        if suppressCommandCompletion {
            if completeCommandAfterSpinCount != nil {
                pendingCommandCompletion = combined
            }
            return
        }
        completeCommand(index)
    }

    func completePendingCommand() {
        guard let combined = pendingCommandCompletion else { return }
        pendingCommandCompletion = nil
        suppressCommandCompletion = false
        completeCommand(UInt8(truncatingIfNeeded: combined >> 24) & 0x3f)
    }

    private func completeCommand(_ index: UInt8) {
        switch index {
        case 8:
            write32Raw(0x10, 0x1aa)
        case 41:
            write32Raw(
                0x10,
                (operatingConditionsReady ? UInt32(1) << 31 : 0)
                    | (operatingConditionsHighCapacity ? UInt32(1) << 30 : 0)
                    | operatingConditionsVoltage
            )
        case 3:
            write32Raw(0x10, 0x1234_0000 | r6Status)
        case 9:
            publishLongResponse(csdWords)
        case 13:
            let status = queuedCardStatusResponses.isEmpty
                ? (1 << 8) | (4 << 9)
                : queuedCardStatusResponses.removeFirst()
            write32Raw(0x10, status)
        case 55:
            write32Raw(0x10, appCommandAccepted ? 1 << 5 : 0)
        case 17:
            write32Raw(0x10, 0)
            dataWordIndex = 0
        case 24:
            write32Raw(0x10, writeResponseStatus)
            writtenBlock.removeAll(keepingCapacity: true)
        default:
            write32Raw(0x10, 0)
        }

        var status: UInt32 = 1
        if index == 7 {
            if busyTransferCompletes { status |= 1 << 1 }
            status |= busyErrorStatus
        }
        if index == 17 {
            status |= 1 << 5
            if readCompletionErrorStatus == 0 { status |= 1 << 1 }
        }
        if index == 24 { status |= (1 << 4) | (1 << 1) }
        write32Raw(0x30, read32Raw(0x30) | status)
    }

    private func publishLongResponse(_ words: [UInt32]) {
        // Inverse of the SDHCI response-window reconstruction in the driver.
        write32Raw(0x1c, words[0] >> 8)
        write32Raw(0x18, (words[0] & 0xff) << 24 | words[1] >> 8)
        write32Raw(0x14, (words[1] & 0xff) << 24 | words[2] >> 8)
        write32Raw(0x10, (words[2] & 0xff) << 24 | words[3] >> 8)
    }

    func setCSDField(high: Int, low: Int, value: UInt32) {
        var source = 0
        var bit = low
        while bit <= high {
            let word = 3 - bit / 32
            let wordBit = bit & 31
            csdWords[word] &= ~(UInt32(1) << UInt32(wordBit))
            csdWords[word] |= ((value >> UInt32(source)) & 1)
                << UInt32(wordBit)
            source += 1
            bit += 1
        }
    }

    private func write16Raw(_ offset: UInt, _ value: UInt16) {
        let index = Int(offset)
        bytes[index] = UInt8(truncatingIfNeeded: value)
        bytes[index + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private func write32Raw(_ offset: UInt, _ value: UInt32) {
        let index = Int(offset)
        bytes[index] = UInt8(truncatingIfNeeded: value)
        bytes[index + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[index + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[index + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private func read32Raw(_ offset: UInt) -> UInt32 {
        let index = Int(offset)
        let byte0 = UInt32(bytes[index])
        let byte1 = UInt32(bytes[index + 1]) << 8
        let byte2 = UInt32(bytes[index + 2]) << 16
        let byte3 = UInt32(bytes[index + 3]) << 24
        return byte0 | byte1 | byte2 | byte3
    }
}

private struct TestSDHCIRegisters: SDHCIRegisterAccess {
    let hardware: TestSDHCIHardware

    mutating func read8(at offset: UInt) -> UInt8 { hardware.read8(offset) }
    mutating func read16(at offset: UInt) -> UInt16 { hardware.read16(offset) }
    mutating func read32(at offset: UInt) -> UInt32 { hardware.read32(offset) }
    mutating func write8(_ value: UInt8, at offset: UInt) {
        hardware.write8(value, offset)
    }
    mutating func write16(_ value: UInt16, at offset: UInt) {
        hardware.write16(value, offset)
    }
    mutating func write32(_ value: UInt32, at offset: UInt) {
        hardware.write32(value, offset)
    }
    mutating func synchronizePostedWrites() {}
    mutating func counterValue() -> UInt64 { hardware.counter }
    mutating func spinWaitHint() {
        hardware.spinCount += 1
        hardware.counter &+= hardware.ticksPerSpin
        hardware.spinObserver?(hardware)
        if let remaining = hardware.completeCommandAfterSpinCount {
            if remaining <= 1 {
                hardware.completeCommandAfterSpinCount = nil
                hardware.completePendingCommand()
            } else {
                hardware.completeCommandAfterSpinCount = remaining - 1
            }
        }
    }
}

@main
struct SDHCIBlockDeviceTests {
    static func main() {
        selectsBoundedVersion3ClockDivisors()
        parsesVersion1AndVersion2CSDCapacity()
        acceptsExactSDSCAndSDHCCapacityBoundaries()
        rejectsKnownWriteProtectedCardsWithoutIssuingCMD24()
        initializesAndTransfersExactlyOneBlock()
        coalescesDurabilityBarriersWithoutLosingFailedWrites()
        sharesDurabilityEpochsAcrossPartitionAliases()
        transfersUnalignedBuffersWithoutTouchingSentinels()
        preservesBoundsFailuresWithoutFaultingDevice()
        boundsResetClockAndCardNegotiationStalls()
        acceptsInterruptCompletionOnTheFinalPermittedSpin()
        acceptsControllerReadinessOnTheFinalPermittedSpin()
        acceptsCardReadinessOnTheFinalPermittedSpin()
        preservesStoppedCounterAndElapsedDeadlineBounds()
        boundsPowerSettlingAcrossCoarseAndWrappingCounters()
        rejectsOCRAndCSDAddressingContradictions()
        restrictsOCRNegotiationToTheFixedThreeVoltRail()
        quarantinesWriteProtectionWhenLineRecoveryFails()
        rejectsWriteProtectionCombinedWithFatalCardErrors()
        consumesBusyCompletionAndErrors()
        honorsTransferCompletePriorityAtTimeoutBoundary()
        rejectsHostAndApplicationCommandAmbiguity()
        quiescesFirmwareHostBeforeBoardPowerCycle()
        print("SDHCI block device: 23 groups passed")
    }

    private static func selectsBoundedVersion3ClockDivisors() {
        let initialization = SDHCIClockSelection.select(
            inputClockHertz: 200_000_000,
            maximumClockHertz: 400_000
        )
        expect(initialization?.encodedDivisor == 0xfa00, "bad 400-kHz divisor")
        expect(initialization?.actualClockHertz == 400_000, "bad init clock")
        let transfer = SDHCIClockSelection.select(
            inputClockHertz: 200_000_000,
            maximumClockHertz: 25_000_000
        )
        expect(transfer?.encodedDivisor == 0x0400, "bad 25-MHz divisor")
        expect(transfer?.actualClockHertz == 25_000_000, "bad transfer clock")
        expect(
            SDHCIClockSelection.select(
                inputClockHertz: 2_000_000_000,
                maximumClockHertz: 1
            ) == nil,
            "unencodable divisor was accepted"
        )
    }

    private static func parsesVersion1AndVersion2CSDCapacity() {
        let hardware = TestSDHCIHardware()
        let version2 = SDCardCSD(
            word0: hardware.csdWords[0],
            word1: hardware.csdWords[1],
            word2: hardware.csdWords[2],
            word3: hardware.csdWords[3]
        )
        expect(version2.logicalBlockCount == 32 * 1_024, "bad CSD v2 size")

        let version1Hardware = TestSDHCIHardware()
        version1Hardware.csdWords = [0, 0, 0, 0]
        version1Hardware.setCSDField(high: 83, low: 80, value: 9)
        version1Hardware.setCSDField(high: 73, low: 62, value: 1_023)
        version1Hardware.setCSDField(high: 49, low: 47, value: 7)
        let version1 = SDCardCSD(
            word0: version1Hardware.csdWords[0],
            word1: version1Hardware.csdWords[1],
            word2: version1Hardware.csdWords[2],
            word3: version1Hardware.csdWords[3]
        )
        expect(version1.logicalBlockCount == 524_288, "bad CSD v1 size")
    }

    private static func acceptsExactSDSCAndSDHCCapacityBoundaries() {
        let standardCapacity = TestSDHCIHardware()
        standardCapacity.operatingConditionsHighCapacity = false
        standardCapacity.csdWords = [0, 0, 0, 0]
        standardCapacity.setCSDField(high: 83, low: 80, value: 11)
        standardCapacity.setCSDField(high: 73, low: 62, value: 0x0fff)
        standardCapacity.setCSDField(high: 49, low: 47, value: 7)
        var standardDevice = makeDevice(
            hardware: standardCapacity,
            board: TestSDCardBoard()
        )
        expect(standardDevice.initialize() == .ready, "maximum SDSC card rejected")
        expect(
            standardDevice.geometry.logicalBlockCount == 8_388_608,
            "maximum byte-addressed SDSC geometry changed"
        )
        expect(
            standardCapacity.commands.contains {
                $0.index == 16 && $0.argument == 512
            },
            "byte-addressed SDSC card did not negotiate 512-byte blocks"
        )
        var sector = [UInt8](repeating: 0, count: 512)
        expect(
            sector.withUnsafeMutableBytes {
                standardDevice.readBlock(at: 8_388_607, into: $0)
            } == .success,
            "maximum representable SDSC sector was rejected"
        )
        expect(
            standardCapacity.commands.last?.argument == 0xffff_fe00,
            "maximum SDSC sector was not converted to a 32-bit byte address"
        )
        let standardCommandCount = standardCapacity.commands.count
        expect(
            sector.withUnsafeMutableBytes {
                standardDevice.readBlock(at: 8_388_608, into: $0)
            } == .invalidBlock,
            "SDSC byte-address wrap escaped its capacity boundary"
        )
        expect(
            standardCapacity.commands.count == standardCommandCount,
            "out-of-capacity SDSC block reached the card"
        )

        let highCapacity = TestSDHCIHardware()
        highCapacity.setCSDField(high: 69, low: 48, value: 0x3f_ffff)
        var highDevice = makeDevice(
            hardware: highCapacity,
            board: TestSDCardBoard()
        )
        expect(highDevice.initialize() == .ready, "maximum SDHC card rejected")
        expect(
            highDevice.geometry.logicalBlockCount == UInt64(UInt32.max) + 1,
            "maximum block-addressed SDHC geometry changed"
        )
        expect(
            sector.withUnsafeMutableBytes {
                highDevice.readBlock(at: UInt64(UInt32.max), into: $0)
            } == .success,
            "maximum representable SDHC sector was rejected"
        )
        expect(
            highCapacity.commands.last?.argument == UInt32.max,
            "maximum SDHC sector was not kept block-addressed"
        )
        let highCommandCount = highCapacity.commands.count
        expect(
            sector.withUnsafeMutableBytes {
                highDevice.readBlock(at: UInt64(UInt32.max) + 1, into: $0)
            } == .invalidBlock,
            "SDHC block-address wrap escaped its capacity boundary"
        )
        expect(
            highCapacity.commands.count == highCommandCount,
            "out-of-capacity SDHC block reached the card"
        )
    }

    private static func rejectsKnownWriteProtectedCardsWithoutIssuingCMD24() {
        for protectionBit in [12, 13] {
            let hardware = TestSDHCIHardware()
            hardware.setCSDField(
                high: protectionBit,
                low: protectionBit,
                value: 1
            )
            var device = makeDevice(
                hardware: hardware,
                board: TestSDCardBoard()
            )
            expect(device.initialize() == .ready, "protected SD card failed to mount")
            let commandCount = hardware.commands.count
            let statusCount = cardStatusCommandCount(hardware)
            let input = [UInt8](repeating: 0x35, count: 512)
            expect(
                input.withUnsafeBytes { device.writeBlock(at: 1, from: $0) }
                    == .readOnly,
                "CSD-advertised SD write protection was ignored"
            )
            expect(
                hardware.commands.count == commandCount,
                "known read-only SD card received CMD24"
            )
            expect(device.synchronize() == .success, "clean read-only SD barrier")
            expect(
                cardStatusCommandCount(hardware) == statusCount,
                "rejected read-only SD write created a false dirty epoch"
            )
            var output = [UInt8](repeating: 0, count: 512)
            expect(
                output.withUnsafeMutableBytes {
                    device.readBlock(at: 1, into: $0)
                } == .success,
                "known read-only SD card became unreadable"
            )
        }
    }

    private static func initializesAndTransfersExactlyOneBlock() {
        let hardware = TestSDHCIHardware()
        let board = TestSDCardBoard()
        var device = makeDevice(hardware: hardware, board: board)
        expect(device.initialize() == .ready, "valid card did not initialize")
        expect(device.geometry.logicalBlockByteCount == 512, "wrong block size")
        expect(device.geometry.logicalBlockCount == 32_768, "wrong geometry")
        expect(
            hardware.commands.map(\.index) == [0, 8, 55, 41, 2, 3, 9, 7, 55, 6, 13],
            "unexpected initialization command sequence"
        )
        expect(board.calls.count == 1, "board was not prepared exactly once")
        expect(hardware.read16(0x2c) & 4 != 0, "card clock was not enabled")
        expect(hardware.read8(0x28) & 2 != 0, "four-bit bus was not selected")
        expect(hardware.read8(0x28) & 4 == 0, "high-speed mode was enabled")
        expect(hardware.read16(0x3e) & 0x800f == 0, "UHS state was retained")

        var output = [UInt8](repeating: 0, count: 512)
        let readResult = output.withUnsafeMutableBytes {
            device.readBlock(at: 7, into: $0)
        }
        expect(readResult == .success, "single-block read failed")
        expect(output == hardware.readBlock, "PIO read bytes were reordered")
        expect(hardware.commands.last?.index == 17, "CMD17 was not issued")
        expect(hardware.commands.last?.argument == 7, "SDHC LBA was not used")

        var input = [UInt8](repeating: 0, count: 512)
        var index = 0
        while index < input.count {
            input[index] = UInt8(truncatingIfNeeded: index &* 3)
            index += 1
        }
        let writeResult = input.withUnsafeBytes {
            device.writeBlock(at: 9, from: $0)
        }
        expect(writeResult == .success, "single-block write failed")
        expect(hardware.writtenBlock == input, "PIO write bytes were reordered")
        expect(hardware.commands.last?.index == 24, "CMD24 was not issued")
        expect(device.synchronize() == .success, "CMD13 flush failed")
    }

    private static func coalescesDurabilityBarriersWithoutLosingFailedWrites() {
        let hardware = TestSDHCIHardware()
        var device = makeDevice(hardware: hardware, board: TestSDCardBoard())
        expect(device.initialize() == .ready, "SD durability fixture setup")
        let initialStatusCount = cardStatusCommandCount(hardware)

        expect(device.synchronize() == .success, "clean initial SD barrier")
        expect(
            cardStatusCommandCount(hardware) == initialStatusCount,
            "clean SD transport issued CMD13"
        )

        var block = [UInt8](repeating: 0x72, count: 512)
        expect(
            block.withUnsafeMutableBytes { device.readBlock(at: 0, into: $0) }
                == .success,
            "read-only SD durability epoch"
        )
        expect(device.synchronize() == .success, "read-only SD barrier")
        expect(
            cardStatusCommandCount(hardware) == initialStatusCount,
            "read-only SD epoch issued CMD13"
        )

        expect(
            block.withUnsafeBytes { device.writeBlock(at: 2, from: $0) }
                == .success,
            "first dirty SD write"
        )
        expect(
            block.withUnsafeBytes { device.writeBlock(at: 3, from: $0) }
                == .success,
            "second dirty SD write"
        )
        hardware.queuedCardStatusResponses = [7 << 9, (1 << 8) | (4 << 9)]
        expect(device.synchronize() == .success, "programming SD card did not settle")
        expect(
            cardStatusCommandCount(hardware) == initialStatusCount + 2,
            "SD barrier did not wait for the exact transfer-ready state"
        )
        expect(device.synchronize() == .success, "duplicate clean SD barrier")
        expect(
            cardStatusCommandCount(hardware) == initialStatusCount + 2,
            "duplicate clean SD barrier issued CMD13"
        )

        hardware.writeResponseStatus = 1 << 26
        expect(
            block.withUnsafeBytes { device.writeBlock(at: 4, from: $0) }
                == .readOnly,
            "recoverable rejected SD write was not reported"
        )
        hardware.writeResponseStatus = 0
        expect(
            device.synchronize() == .success,
            "attempted rejected SD write lost its conservative barrier"
        )
        expect(
            cardStatusCommandCount(hardware) == initialStatusCount + 3,
            "attempted rejected SD write was treated as clean"
        )
    }

    private static func sharesDurabilityEpochsAcrossPartitionAliases() {
        let hardware = TestSDHCIHardware()
        var device = makeDevice(hardware: hardware, board: TestSDCardBoard())
        expect(device.initialize() == .ready, "aliased SD durability fixture setup")
        let initialStatusCount = cardStatusCommandCount(hardware)

        withUnsafeMutablePointer(to: &device) { base in
            guard let firstRange = BlockDeviceRange(
                      startBlock: 2,
                      blockCount: 8,
                      within: base.pointee.geometry.logicalBlockCount
                  ),
                  let secondRange = BlockDeviceRange(
                      startBlock: 10,
                      blockCount: 8,
                      within: base.pointee.geometry.logicalBlockCount
                  ),
                  var first = BorrowedBlockDeviceRegion(
                      borrowing: base,
                      partitionRange: firstRange
                  ),
                  var second = BorrowedBlockDeviceRegion(
                      borrowing: base,
                      partitionRange: secondRange
                  )
            else { fatalError("aliased SD partition construction") }

            let block = [UInt8](repeating: 0x34, count: 512)
            expect(
                block.withUnsafeBytes { first.writeBlock(at: 0, from: $0) }
                    == .success,
                "first SD alias write"
            )
            expect(second.synchronize() == .success, "cross-alias SD barrier")
            expect(
                cardStatusCommandCount(hardware) == initialStatusCount + 1,
                "SD alias barrier did not flush shared transport"
            )
            expect(first.synchronize() == .success, "clean first SD alias barrier")
            expect(
                cardStatusCommandCount(hardware) == initialStatusCount + 1,
                "SD aliases did not share clean durability epoch"
            )

            expect(
                block.withUnsafeBytes { second.writeBlock(at: 0, from: $0) }
                    == .success,
                "second SD alias write"
            )
            expect(first.synchronize() == .success, "second cross-alias SD barrier")
            expect(
                cardStatusCommandCount(hardware) == initialStatusCount + 2,
                "new SD alias write lost its durability barrier"
            )
        }
    }

    private static func transfersUnalignedBuffersWithoutTouchingSentinels() {
        let hardware = TestSDHCIHardware()
        var device = makeDevice(hardware: hardware, board: TestSDCardBoard())
        expect(device.initialize() == .ready, "unaligned SD fixture setup")

        var input = [UInt8](repeating: 0xe3, count: 514)
        for index in 0..<512 {
            input[index + 1] = UInt8(truncatingIfNeeded: index &* 11)
        }
        let write = input.withUnsafeBytes { bytes in
            let sector = UnsafeRawBufferPointer(
                start: bytes.baseAddress!.advanced(by: 1),
                count: 512
            )
            return device.writeBlock(at: 7, from: sector)
        }
        expect(write == .success, "unaligned SD sector write")
        expect(
            hardware.writtenBlock == Array(input[1..<513]),
            "unaligned SD sector write payload changed"
        )

        var output = [UInt8](repeating: 0xb8, count: 514)
        let read = output.withUnsafeMutableBytes { bytes in
            let sector = UnsafeMutableRawBufferPointer(
                start: bytes.baseAddress!.advanced(by: 1),
                count: 512
            )
            return device.readBlock(at: 7, into: sector)
        }
        expect(read == .success, "unaligned SD sector read")
        expect(output[0] == 0xb8, "unaligned SD read changed leading guard")
        expect(output[513] == 0xb8, "unaligned SD read changed trailing guard")
        expect(
            Array(output[1..<513]) == hardware.readBlock,
            "unaligned SD sector read payload changed"
        )
    }

    private static func cardStatusCommandCount(_ hardware: TestSDHCIHardware) -> Int {
        hardware.commands.filter { $0.index == 13 }.count
    }

    private static func preservesBoundsFailuresWithoutFaultingDevice() {
        let hardware = TestSDHCIHardware()
        let board = TestSDCardBoard()
        var device = makeDevice(hardware: hardware, board: board)
        expect(device.initialize() == .ready, "setup failed")
        var small = [UInt8](repeating: 0, count: 511)
        expect(
            small.withUnsafeMutableBytes {
                device.readBlock(at: 0, into: $0)
            } == .invalidBuffer,
            "short read buffer was accepted"
        )
        var sector = [UInt8](repeating: 0, count: 512)
        expect(
            sector.withUnsafeMutableBytes {
                device.readBlock(at: device.geometry.logicalBlockCount, into: $0)
            } == .invalidBlock,
            "out-of-range LBA was accepted"
        )
        expect(
            sector.withUnsafeMutableBytes {
                device.readBlock(at: 1, into: $0)
            } == .success,
            "validation failure incorrectly faulted the transport"
        )
    }

    private static func boundsResetClockAndCardNegotiationStalls() {
        let resetHardware = TestSDHCIHardware()
        resetHardware.resetStuck = true
        var resetDevice = makeDevice(
            hardware: resetHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 8
        )
        expect(resetDevice.initialize() == .hostResetTimedOut, "reset stall escaped")
        expect(resetHardware.spinCount == 8, "reset poll bound was not exact")

        let clockHardware = TestSDHCIHardware()
        clockHardware.clockStuck = true
        var clockDevice = makeDevice(
            hardware: clockHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 8
        )
        expect(clockDevice.initialize() == .clockTimedOut, "clock stall escaped")
        expect(clockHardware.spinCount == 8, "clock poll bound was not exact")

        let cardHardware = TestSDHCIHardware()
        cardHardware.operatingConditionsReady = false
        var cardDevice = makeDevice(
            hardware: cardHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 8
        )
        expect(
            cardDevice.initialize() == .cardInitializationTimedOut,
            "ACMD41 stall escaped"
        )
        expect(cardHardware.spinCount <= 10, "card negotiation exceeded its bound")
    }

    private static func acceptsInterruptCompletionOnTheFinalPermittedSpin() {
        let hardware = TestSDHCIHardware()
        var device = makeDevice(
            hardware: hardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(device.initialize() == .ready, "SD interrupt-boundary fixture setup")
        let initialSpins = hardware.spinCount
        hardware.suppressCommandCompletion = true
        hardware.completeCommandAfterSpinCount = 3
        var output = [UInt8](repeating: 0, count: 512)
        expect(
            output.withUnsafeMutableBytes {
                device.readBlock(at: 1, into: $0)
            } == .success,
            "SD command completion on the final permitted spin was rejected"
        )
        expect(
            hardware.spinCount == initialSpins + 3,
            "SD interrupt-boundary completion exceeded its exact spin budget"
        )
        expect(output == hardware.readBlock, "SD interrupt-boundary payload changed")
    }

    private static func acceptsControllerReadinessOnTheFinalPermittedSpin() {
        let resetHardware = TestSDHCIHardware()
        resetHardware.resetStuck = true
        var resetSpinsRemaining = 3
        resetHardware.spinObserver = { current in
            guard current.resetStuck else { return }
            resetSpinsRemaining -= 1
            guard resetSpinsRemaining == 0 else { return }
            current.resetStuck = false
            current.write8(0, 0x2f)
        }
        var resetDevice = makeDevice(
            hardware: resetHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            resetDevice.initialize() == .ready,
            "host reset completing on its final permitted spin was rejected"
        )
        expect(
            resetSpinsRemaining == 0,
            "host reset completion extended its exact spin budget"
        )
        expect(resetHardware.spinCount == 4, "host reset took extra bounded spins")

        let clockHardware = TestSDHCIHardware()
        clockHardware.clockStuck = true
        var clockSpinsRemaining = 3
        clockHardware.spinObserver = { current in
            guard current.clockStuck,
                  current.read16(0x2c) & 1 != 0
            else { return }
            clockSpinsRemaining -= 1
            guard clockSpinsRemaining == 0 else { return }
            current.clockStuck = false
            current.write16(current.read16(0x2c) | (1 << 1), 0x2c)
        }
        var clockDevice = makeDevice(
            hardware: clockHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            clockDevice.initialize() == .ready,
            "host clock stabilizing on its final permitted spin was rejected"
        )
        expect(
            clockSpinsRemaining == 0,
            "host clock stabilization extended its exact spin budget"
        )
        expect(clockHardware.spinCount == 4, "host clock took extra bounded spins")

        let inhibitHardware = TestSDHCIHardware()
        var inhibitDevice = makeDevice(
            hardware: inhibitHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(inhibitDevice.initialize() == .ready, "inhibit boundary fixture setup")
        inhibitHardware.write32(1, 0x24)
        var inhibitSpinsRemaining = 3
        inhibitHardware.spinObserver = { current in
            guard current.read32(0x24) & 1 != 0 else { return }
            inhibitSpinsRemaining -= 1
            guard inhibitSpinsRemaining == 0 else { return }
            current.write32(0, 0x24)
        }
        let initialInhibitSpins = inhibitHardware.spinCount
        var output = [UInt8](repeating: 0, count: 512)
        expect(
            output.withUnsafeMutableBytes {
                inhibitDevice.readBlock(at: 1, into: $0)
            } == .success,
            "command inhibit clearing on its final permitted spin was rejected"
        )
        expect(
            inhibitHardware.spinCount == initialInhibitSpins + 3,
            "command inhibit completion exceeded its exact spin budget"
        )
    }

    private static func acceptsCardReadinessOnTheFinalPermittedSpin() {
        let negotiationHardware = TestSDHCIHardware()
        negotiationHardware.operatingConditionsReady = false
        var negotiationSpinsRemaining = 3
        negotiationHardware.spinObserver = { current in
            guard current.commands.last?.index == 41,
                  !current.operatingConditionsReady
            else { return }
            negotiationSpinsRemaining -= 1
            guard negotiationSpinsRemaining == 0 else { return }
            current.operatingConditionsReady = true
        }
        var negotiationDevice = makeDevice(
            hardware: negotiationHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            negotiationDevice.initialize() == .ready,
            "ACMD41 readiness on its final permitted spin was rejected"
        )
        expect(
            negotiationHardware.commands.filter { $0.index == 41 }.count == 4,
            "ACMD41 did not observe readiness after the final bounded spin"
        )
        expect(
            negotiationSpinsRemaining == 0,
            "ACMD41 readiness extended its exact spin budget"
        )
        expect(
            negotiationHardware.spinCount == 4,
            "ACMD41 readiness took extra bounded spins"
        )

        let synchronizationHardware = TestSDHCIHardware()
        var synchronizationDevice = makeDevice(
            hardware: synchronizationHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            synchronizationDevice.initialize() == .ready,
            "card durability boundary fixture setup"
        )
        let input = [UInt8](repeating: 0x5a, count: 512)
        expect(
            input.withUnsafeBytes {
                synchronizationDevice.writeBlock(at: 1, from: $0)
            } == .success,
            "card durability boundary did not create a pending write"
        )
        synchronizationHardware.queuedCardStatusResponses = [
            7 << 9,
            7 << 9,
            7 << 9,
        ]
        let initialStatusCount = cardStatusCommandCount(synchronizationHardware)
        let initialSpins = synchronizationHardware.spinCount
        expect(
            synchronizationDevice.synchronize() == .success,
            "CMD13 readiness on its final permitted spin was rejected"
        )
        expect(
            cardStatusCommandCount(synchronizationHardware)
                == initialStatusCount + 4,
            "CMD13 did not observe transfer readiness after the final spin"
        )
        expect(
            synchronizationHardware.spinCount == initialSpins + 3,
            "CMD13 card synchronization exceeded its exact spin budget"
        )
    }

    private static func preservesStoppedCounterAndElapsedDeadlineBounds() {
        let stoppedHardware = TestSDHCIHardware()
        var stoppedDevice = makeDevice(
            hardware: stoppedHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(stoppedDevice.initialize() == .ready, "stopped-counter fixture setup")
        let input = [UInt8](repeating: 0x6d, count: 512)
        expect(
            input.withUnsafeBytes { stoppedDevice.writeBlock(at: 1, from: $0) }
                == .success,
            "stopped-counter fixture did not create a pending card write"
        )
        stoppedHardware.ticksPerSpin = 0
        stoppedHardware.queuedCardStatusResponses = [
            7 << 9,
            7 << 9,
            7 << 9,
            7 << 9,
        ]
        let stoppedSpins = stoppedHardware.spinCount
        expect(
            stoppedDevice.synchronize() == .transportFailure,
            "stopped counter let an unresolved SD durability barrier succeed"
        )
        expect(
            stoppedHardware.spinCount == stoppedSpins + 3,
            "stopped-counter SD synchronization exceeded its exact spin budget"
        )
        let commandCount = stoppedHardware.commands.count
        var output = [UInt8](repeating: 0, count: 512)
        expect(
            output.withUnsafeMutableBytes {
                stoppedDevice.readBlock(at: 1, into: $0)
            } == .transportFailure,
            "failed SD durability barrier left the transport available"
        )
        expect(
            stoppedHardware.commands.count == commandCount,
            "faulted SD durability barrier issued another card command"
        )

        let lateResetHardware = TestSDHCIHardware()
        lateResetHardware.resetStuck = true
        lateResetHardware.ticksPerSpin = 11
        lateResetHardware.spinObserver = { current in
            current.resetStuck = false
            current.write8(0, 0x2f)
        }
        var lateResetDevice = makeDevice(
            hardware: lateResetHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            lateResetDevice.initialize() == .hostResetTimedOut,
            "host reset completed after its elapsed deadline was accepted"
        )
        expect(
            lateResetHardware.spinCount == 1,
            "expired host-reset deadline consumed another bounded spin"
        )

        let lateCardHardware = TestSDHCIHardware()
        var lateCardDevice = makeDevice(
            hardware: lateCardHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(lateCardDevice.initialize() == .ready, "late card deadline fixture")
        expect(
            input.withUnsafeBytes { lateCardDevice.writeBlock(at: 1, from: $0) }
                == .success,
            "late card deadline did not create a pending write"
        )
        lateCardHardware.ticksPerSpin = 21
        lateCardHardware.queuedCardStatusResponses = [7 << 9]
        let initialLateSpins = lateCardHardware.spinCount
        expect(
            lateCardDevice.synchronize() == .transportFailure,
            "CMD13 readiness after its elapsed deadline was accepted"
        )
        expect(
            lateCardHardware.spinCount == initialLateSpins + 1,
            "expired CMD13 deadline consumed another bounded spin"
        )
    }

    private static func boundsPowerSettlingAcrossCoarseAndWrappingCounters() {
        let overdue = TestSDHCIHardware()
        overdue.ticksPerSpin = 11
        var overdueDevice = makeDevice(
            hardware: overdue,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            overdueDevice.initialize() == .clockTimedOut,
            "SD power settling accepted a counter sample beyond its deadline"
        )
        expect(overdue.spinCount == 1, "expired SD settling consumed another spin")
        expect(
            overdue.commands.isEmpty,
            "expired SD power settling issued a card command"
        )

        let exact = TestSDHCIHardware()
        exact.ticksPerSpin = 10
        var exactDevice = makeDevice(
            hardware: exact,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            exactDevice.initialize() == .ready,
            "SD power settling at its exact elapsed deadline was rejected"
        )
        expect(exact.spinCount == 1, "exact SD settling took an extra spin")

        let wrapping = TestSDHCIHardware()
        wrapping.counter = UInt64.max - 4
        wrapping.ticksPerSpin = 10
        var wrappingDevice = makeDevice(
            hardware: wrapping,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            wrappingDevice.initialize() == .ready,
            "SD power settling rejected a valid wrapping architectural counter"
        )
        expect(wrapping.spinCount == 1, "wrapping SD settling took an extra spin")

        let stopped = TestSDHCIHardware()
        stopped.ticksPerSpin = 0
        var stoppedDevice = makeDevice(
            hardware: stopped,
            board: TestSDCardBoard(),
            maximumPollCount: 3
        )
        expect(
            stoppedDevice.initialize() == .clockTimedOut,
            "stopped SD settling counter bypassed its bounded poll budget"
        )
        expect(stopped.spinCount == 3, "stopped SD settling exceeded its spin budget")
        expect(stopped.commands.isEmpty, "stopped SD settling reached card I/O")
    }

    private static func rejectsOCRAndCSDAddressingContradictions() {
        let voltageHardware = TestSDHCIHardware()
        voltageHardware.operatingConditionsVoltage = 0
        var voltageDevice = makeDevice(
            hardware: voltageHardware,
            board: TestSDCardBoard()
        )
        expect(
            voltageDevice.initialize() == .unsupportedCard,
            "ready OCR without requested voltage overlap was accepted"
        )

        let mismatchHardware = TestSDHCIHardware()
        mismatchHardware.csdWords = [0, 0, 0, 0]
        mismatchHardware.setCSDField(high: 83, low: 80, value: 9)
        mismatchHardware.setCSDField(high: 73, low: 62, value: 1_023)
        mismatchHardware.setCSDField(high: 49, low: 47, value: 7)
        var mismatchDevice = makeDevice(
            hardware: mismatchHardware,
            board: TestSDCardBoard()
        )
        expect(
            mismatchDevice.initialize() == .unsupportedCard,
            "CCS/CSD addressing mismatch was accepted before writes"
        )
        expect(
            !mismatchHardware.commands.map(\.index).contains(24),
            "mismatched card reached CMD24"
        )
    }

    private static func restrictsOCRNegotiationToTheFixedThreeVoltRail() {
        let compatible = TestSDHCIHardware()
        compatible.operatingConditionsVoltage = 0x0030_0000
        var compatibleDevice = makeDevice(
            hardware: compatible,
            board: TestSDCardBoard()
        )
        expect(
            compatibleDevice.initialize() == .ready,
            "card advertising the fixed 3.3-V OCR window was rejected"
        )
        expect(
            compatible.commands.first { $0.index == 41 }?.argument
                == 0x4030_0000,
            "ACMD41 advertised voltages the fixed 3.3-V rail cannot supply"
        )

        for unsupportedVoltage in [UInt32(0x0000_8000), UInt32(0x0080_0000)] {
            let incompatible = TestSDHCIHardware()
            incompatible.operatingConditionsVoltage = unsupportedVoltage
            var incompatibleDevice = makeDevice(
                hardware: incompatible,
                board: TestSDCardBoard()
            )
            expect(
                incompatibleDevice.initialize() == .unsupportedCard,
                "card without a 3.3-V OCR window reached data mode"
            )
            expect(
                !incompatible.commands.map(\.index).contains(24),
                "voltage-incompatible card reached CMD24"
            )
        }
    }

    private static func quarantinesWriteProtectionWhenLineRecoveryFails() {
        let healthy = TestSDHCIHardware()
        var healthyDevice = makeDevice(
            hardware: healthy,
            board: TestSDCardBoard()
        )
        expect(healthyDevice.initialize() == .ready, "read-only fixture setup")
        healthy.writeResponseStatus = 1 << 26
        let input = [UInt8](repeating: 0xa5, count: 512)
        expect(
            input.withUnsafeBytes {
                healthyDevice.writeBlock(at: 1, from: $0)
            } == .readOnly,
            "recoverable write protection did not preserve read-only status"
        )
        var output = [UInt8](repeating: 0, count: 512)
        expect(
            output.withUnsafeMutableBytes {
                healthyDevice.readBlock(at: 1, into: $0)
            } == .success,
            "successful protected-write recovery poisoned later reads"
        )

        let stuck = TestSDHCIHardware()
        var stuckDevice = makeDevice(
            hardware: stuck,
            board: TestSDCardBoard(),
            maximumPollCount: 8
        )
        expect(stuckDevice.initialize() == .ready, "stuck-reset fixture setup")
        stuck.writeResponseStatus = 1 << 26
        stuck.resetStuck = true
        expect(
            input.withUnsafeBytes {
                stuckDevice.writeBlock(at: 1, from: $0)
            } == .transportFailure,
            "failed command/data reset was misreported as safe write protection"
        )
        let commandCount = stuck.commands.count
        expect(
            output.withUnsafeMutableBytes {
                stuckDevice.readBlock(at: 1, into: $0)
            } == .transportFailure,
            "unrecoverable protected write left the SD transport usable"
        )
        expect(
            stuck.commands.count == commandCount,
            "quarantined SD transport issued another card command"
        )
    }

    private static func rejectsWriteProtectionCombinedWithFatalCardErrors() {
        let hardware = TestSDHCIHardware()
        var device = makeDevice(
            hardware: hardware,
            board: TestSDCardBoard()
        )
        expect(device.initialize() == .ready, "mixed SD status fixture setup")
        // WRITE_PROTECT_VIOLATION cannot mask an unrelated ADDRESS_OUT_OF_RANGE.
        hardware.writeResponseStatus = (1 << 26) | (1 << 31)
        let input = [UInt8](repeating: 0xc7, count: 512)
        expect(
            input.withUnsafeBytes { device.writeBlock(at: 1, from: $0) }
                == .transportFailure,
            "fatal card status was downgraded to recoverable write protection"
        )
        let commandCount = hardware.commands.count
        var output = [UInt8](repeating: 0, count: 512)
        expect(
            output.withUnsafeMutableBytes {
                device.readBlock(at: 1, into: $0)
            } == .transportFailure,
            "mixed fatal SD status left the transport available"
        )
        expect(
            device.synchronize() == .transportFailure,
            "uncertain fatal SD write was reported durably clean"
        )
        expect(
            hardware.commands.count == commandCount,
            "faulted mixed-status SD transport issued another command"
        )
    }

    private static func consumesBusyCompletionAndErrors() {
        let timeoutHardware = TestSDHCIHardware()
        timeoutHardware.busyTransferCompletes = false
        var timeoutDevice = makeDevice(
            hardware: timeoutHardware,
            board: TestSDCardBoard(),
            maximumPollCount: 8
        )
        expect(
            timeoutDevice.initialize() == .cardRejectedCommand(7),
            "R1b without Transfer Complete was accepted"
        )
        expect(timeoutHardware.spinCount <= 10, "R1b timeout was not bounded")

        let errorHardware = TestSDHCIHardware()
        errorHardware.busyErrorStatus = 1 << 16
        var errorDevice = makeDevice(
            hardware: errorHardware,
            board: TestSDCardBoard()
        )
        expect(
            errorDevice.initialize() == .cardRejectedCommand(7),
            "R1b data-timeout status was ignored"
        )
    }

    private static func honorsTransferCompletePriorityAtTimeoutBoundary() {
        let hardware = TestSDHCIHardware()
        let board = TestSDCardBoard()
        var device = makeDevice(hardware: hardware, board: board)
        expect(device.initialize() == .ready, "priority fixture did not initialize")
        hardware.readCompletionErrorStatus = (1 << 15) | (1 << 20)
        var output = [UInt8](repeating: 0, count: 512)
        expect(
            output.withUnsafeMutableBytes {
                device.readBlock(at: 1, into: $0)
            } == .success,
            "TC plus sole data-timeout was not accepted at the boundary"
        )
        expect(hardware.read32(0x30) == 0, "boundary status was not consumed")
    }

    private static func rejectsHostAndApplicationCommandAmbiguity() {
        let noTimeoutClock = TestSDHCIHardware()
        noTimeoutClock.write32(1 << 24, 0x40)
        let noTimeoutBoard = TestSDCardBoard()
        var noTimeoutDevice = makeDevice(
            hardware: noTimeoutClock,
            board: noTimeoutBoard
        )
        expect(
            noTimeoutDevice.initialize() == .unsupportedHost,
            "host without timeout clock was accepted"
        )
        expect(noTimeoutBoard.calls.isEmpty, "unsupported host power-cycled card")

        let reservedBlock = TestSDHCIHardware()
        reservedBlock.write32((1 << 24) | (3 << 16) | 1, 0x40)
        var reservedDevice = makeDevice(
            hardware: reservedBlock,
            board: TestSDCardBoard()
        )
        expect(
            reservedDevice.initialize() == .unsupportedHost,
            "reserved maximum-block encoding was accepted"
        )

        let noApplication = TestSDHCIHardware()
        noApplication.appCommandAccepted = false
        var noApplicationDevice = makeDevice(
            hardware: noApplication,
            board: TestSDCardBoard()
        )
        expect(
            noApplicationDevice.initialize() == .cardRejectedCommand(55),
            "CMD55 without APP_CMD was treated as an ACMD prefix"
        )
        expect(
            !noApplication.commands.map(\.index).contains(6),
            "regular CMD6 was issued after APP_CMD rejection"
        )

        let malformedR6 = TestSDHCIHardware()
        malformedR6.r6Status = 1 << 14
        var malformedR6Device = makeDevice(
            hardware: malformedR6,
            board: TestSDCardBoard()
        )
        expect(
            malformedR6Device.initialize() == .unsupportedCard,
            "CMD3 R6 illegal-command status was ignored"
        )
    }

    private static func quiescesFirmwareHostBeforeBoardPowerCycle() {
        let log = TestSDHCIEventLog()
        let hardware = TestSDHCIHardware(eventLog: log)
        hardware.write16(0x0007, 0x2c)
        hardware.write8(0x0f, 0x29)
        hardware.write8(0x1e, 0x28)
        hardware.write16(0x800f, 0x3e)
        log.entries.removeAll()
        let board = TestSDCardBoard(eventLog: log)
        var device = makeDevice(hardware: hardware, board: board)
        expect(device.initialize() == .ready, "quiesce-order fixture failed")
        let boardIndex = log.entries.firstIndex(of: "board.prepare")!
        let firstReset = log.entries.firstIndex(of: "host.reset")!
        let clockOff = log.entries.firstIndex(of: "host.clockOff")!
        let powerOff = log.entries.firstIndex(of: "host.powerOff")!
        let laterReset = log.entries.lastIndex(of: "host.reset")!
        expect(clockOff < boardIndex, "board power changed before SDCLK stopped")
        expect(powerOff < boardIndex, "board power changed before bus power stopped")
        expect(firstReset < boardIndex, "firmware host was not reset before VMMC")
        expect(laterReset > boardIndex, "host epoch was not reset after card power")
    }

    private static func makeDevice(
        hardware: TestSDHCIHardware,
        board: TestSDCardBoard,
        maximumPollCount: UInt64 = 64
    ) -> SDHCIBlockDevice<TestSDHCIRegisters, TestSDCardBoard> {
        let configuration = SDHCIDeviceConfiguration(
            inputClockHertz: 200_000_000,
            counterFrequency: 1_000,
            maximumPollCount: maximumPollCount,
            commandTimeoutMilliseconds: 10,
            initializationTimeoutMilliseconds: 20
        )!
        return SDHCIBlockDevice(
            registers: TestSDHCIRegisters(hardware: hardware),
            board: board,
            configuration: configuration
        )!
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }
}
