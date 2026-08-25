// Minimal host stand-ins used only to compile the concrete RP1 access layer.
// The core driver tests below use deterministic register and DMA protocols.
struct DeviceResource {
    let baseAddress: UInt64
    let length: UInt64
}

enum MMIO {
    static func load32(at address: UInt) -> UInt32 {
        UnsafeRawPointer(bitPattern: address)!.load(as: UInt32.self)
    }

    static func store32(_ value: UInt32, at address: UInt) {
        UnsafeMutableRawPointer(bitPattern: address)!.storeBytes(
            of: value,
            as: UInt32.self
        )
    }
}

enum AArch64 {
    static var counterValue: UInt64 { 0 }
    static func spinHint() {}
    static func synchronizeData() {}
    static func cleanDataCache(address: UInt64, byteCount: UInt64) -> Bool {
        address > 0 && byteCount > 0
    }
    static func invalidateDataCache(address: UInt64, byteCount: UInt64) -> Bool {
        address > 0 && byteCount > 0
    }
}

private final class TestAllocation {
    let pointer: UnsafeMutableRawPointer
    let byteCount: Int

    init(byteCount: Int, alignment: Int = 64) {
        self.byteCount = byteCount
        pointer = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: alignment
        )
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
    }

    deinit {
        pointer.deallocate()
    }

    var address: UInt64 {
        UInt64(UInt(bitPattern: pointer))
    }
}

private final class TestHardware {
    var registerValues: [UInt: UInt32] = [
        CadenceGEMRegisterLayout.networkStatus: 1 << 2,
        CadenceGEMRegisterLayout.networkConfiguration: 0,
        CadenceGEMRegisterLayout.dmaConfiguration: 0,
    ]
    var phyRegisters: [UInt8: UInt16] = [
        1: (1 << 5) | (1 << 2),
        2: 0x600d,
        3: 0x8421,
    ]
    var writes: [(UInt, UInt32)] = []
    var events: [String] = []
    var mdioStuck = false
    var mdioIdleAfterSpinCount: Int?
    var completeTransmit = true
    var transmitErrorMask: UInt32 = 0
    var transmitStatusErrorMask: UInt32 = 0
    var requires64BitDataBusForTransmit = false
    var transmitDescriptorCPUAddress: UInt64 = 0
    var transmitDescriptorCount: UInt16 = 2
    var transmitCompletionIndex: UInt16 = 0
    var spinCount = 0
    var counter = UInt64(0)
    var ticksPerSpin = UInt64(0)
    var basicStatusReadyAfterSpinCount: Int?
    var transmitUsedAfterSpinCount: Int?
    var broadcomAuxiliaryMiscShadow: UInt16?
    var broadcomClockControlShadow: UInt16?
    var broadcomAuxiliaryMiscSelected = false
    var broadcomClockControlSelected = false
    var mdioCommandCount = 0
    var mdioStuckAfterCommandCount: Int?
    var phyIdentifierReadyAfterSpinCount: Int?
    var transientPHYIdentifierValue: UInt16 = UInt16.max

    func read32(at offset: UInt) -> UInt32 {
        if offset == CadenceGEMRegisterLayout.networkStatus,
           (mdioStuck
               && mdioIdleAfterSpinCount.map({ spinCount < $0 }) != false)
               || mdioStuckAfterCommandCount.map({ mdioCommandCount >= $0 })
                   == true {
            return 0
        }
        return registerValues[offset, default: 0]
    }

    func write32(_ value: UInt32, at offset: UInt) {
        writes.append((offset, value))
        if offset == CadenceGEMRegisterLayout.transmitStatus
            || offset == CadenceGEMRegisterLayout.receiveStatus {
            registerValues[offset, default: 0] &= ~value
        } else {
            registerValues[offset] = value
        }
        if offset == CadenceGEMRegisterLayout.phyMaintenance {
            mdioCommandCount += 1
            let operation = UInt8(truncatingIfNeeded: value >> 28) & 3
            let register = UInt8(truncatingIfNeeded: value >> 18) & 0x1f
            if operation == 2 {
                let phyValue: UInt16
                if (register == 2 || register == 3),
                   let readyAfter = phyIdentifierReadyAfterSpinCount,
                   spinCount < readyAfter {
                    phyValue = transientPHYIdentifierValue
                } else if register == 0x18, broadcomAuxiliaryMiscSelected,
                   let auxiliary = broadcomAuxiliaryMiscShadow {
                    phyValue = auxiliary
                } else if register == 0x1c, broadcomClockControlSelected,
                          let clock = broadcomClockControlShadow {
                    phyValue = (3 << 10) | clock
                } else if register == 1,
                   let readyAfter = basicStatusReadyAfterSpinCount,
                   spinCount >= readyAfter {
                    phyValue = (1 << 5) | (1 << 2)
                } else {
                    phyValue = phyRegisters[register, default: UInt16.max]
                }
                registerValues[offset] = value & 0xffff_0000
                    | UInt32(phyValue)
            } else if operation == 1 {
                let phyValue = UInt16(truncatingIfNeeded: value)
                if register == 0x18, phyValue == 0x7007 {
                    broadcomAuxiliaryMiscSelected = true
                } else if register == 0x18, phyValue & 0x8007 == 0x8007,
                          broadcomAuxiliaryMiscShadow != nil {
                    broadcomAuxiliaryMiscShadow = phyValue
                } else if register == 0x1c, phyValue == 3 << 10 {
                    broadcomClockControlSelected = true
                } else if register == 0x1c,
                          phyValue & 0xfc00 == 0x8000 | (3 << 10),
                          broadcomClockControlShadow != nil {
                    broadcomClockControlShadow = phyValue & 0x03ff
                } else {
                    phyRegisters[register] = phyValue
                }
            }
        }
        if offset == CadenceGEMRegisterLayout.networkControl,
           value & (1 << 9) != 0 {
            events.append("startTransmit")
            if completeTransmit {
                let descriptor = transmitDescriptorCPUAddress
                    + UInt64(transmitCompletionIndex) * 8 + 4
                let pointer = UnsafeMutableRawPointer(
                    bitPattern: UInt(descriptor)
                )!
                var status = pointer.load(as: UInt32.self)
                status |= (1 << 31) | transmitErrorMask
                pointer.storeBytes(of: status, as: UInt32.self)
                let configuredDataBusWidth = registerValues[
                    CadenceGEMRegisterLayout.networkConfiguration,
                    default: 0
                ] >> 21 & 3
                let busWidthError: UInt32 = requires64BitDataBusForTransmit
                    && configuredDataBusWidth != 1 ? 1 << 4 : 0
                registerValues[CadenceGEMRegisterLayout.transmitStatus]
                    = (1 << 5) | transmitStatusErrorMask | busWidthError
                transmitCompletionIndex = transmitCompletionIndex + 1
                    == transmitDescriptorCount ? 0 : transmitCompletionIndex + 1
            }
        }
    }
}

private struct TestRegisters: CadenceGEMRegisterAccess {
    let hardware: TestHardware

    func read32(at offset: UInt) -> UInt32 {
        hardware.read32(at: offset)
    }

    mutating func write32(_ value: UInt32, at offset: UInt) {
        hardware.write32(value, at: offset)
    }

    func counterValue() -> UInt64 {
        hardware.counter
    }

    func spinWaitHint() {
        hardware.spinCount += 1
        hardware.counter &+= hardware.ticksPerSpin
    }
}

private final class TestDMA: CadenceGEMDMAAccess {
    let hardware: TestHardware
    var cleanResult = true
    var invalidateResult = true
    var copyResult = true
    var cleanCalls: [(UInt64, UInt64)] = []
    var invalidateCalls: [(UInt64, UInt64)] = []
    var corruptDescriptorOnClean: (address: UInt64, value: UInt32)?
    var corruptDescriptorOnInvalidate: (address: UInt64, value: UInt32)?

    init(hardware: TestHardware) {
        self.hardware = hardware
    }

    func loadDescriptorWord(at cpuAddress: UInt64) -> UInt32 {
        let pointer = UnsafeMutableRawPointer(bitPattern: UInt(cpuAddress))!
        var value = pointer.load(as: UInt32.self)
        if cpuAddress == hardware.transmitDescriptorCPUAddress + 4,
           hardware.events.contains("startTransmit"),
           let readyAfter = hardware.transmitUsedAfterSpinCount,
           hardware.spinCount >= readyAfter {
            value |= 1 << 31
            pointer.storeBytes(of: value, as: UInt32.self)
        }
        return value
    }

    func storeDescriptorWord(_ value: UInt32, at cpuAddress: UInt64) {
        hardware.events.append("descriptorStore")
        UnsafeMutableRawPointer(bitPattern: UInt(cpuAddress))!.storeBytes(
            of: value,
            as: UInt32.self
        )
    }

    func copyIntoDMA(
        _ source: UnsafeRawBufferPointer,
        destinationCPUAddress: UInt64
    ) -> Bool {
        hardware.events.append("copyIntoDMA")
        guard copyResult, let sourceBase = source.baseAddress else { return false }
        UnsafeMutableRawPointer(bitPattern: UInt(destinationCPUAddress))!.copyMemory(
            from: sourceBase,
            byteCount: source.count
        )
        return true
    }

    func copyFromDMA(
        sourceCPUAddress: UInt64,
        byteCount: Int,
        into destination: UnsafeMutableRawBufferPointer
    ) -> Bool {
        hardware.events.append("copyFromDMA")
        guard copyResult, let destinationBase = destination.baseAddress else {
            return false
        }
        destinationBase.copyMemory(
            from: UnsafeRawPointer(bitPattern: UInt(sourceCPUAddress))!,
            byteCount: byteCount
        )
        return true
    }

    func cleanForDevice(cpuAddress: UInt64, byteCount: UInt64) -> Bool {
        hardware.events.append("clean")
        cleanCalls.append((cpuAddress, byteCount))
        if let corruption = corruptDescriptorOnClean {
            corruptDescriptorOnClean = nil
            UnsafeMutableRawPointer(bitPattern: UInt(corruption.address))!
                .storeBytes(of: corruption.value, as: UInt32.self)
        }
        return cleanResult
    }

    func invalidateForCPU(cpuAddress: UInt64, byteCount: UInt64) -> Bool {
        hardware.events.append("invalidate")
        invalidateCalls.append((cpuAddress, byteCount))
        if let corruption = corruptDescriptorOnInvalidate {
            corruptDescriptorOnInvalidate = nil
            UnsafeMutableRawPointer(bitPattern: UInt(corruption.address))!
                .storeBytes(of: corruption.value, as: UInt32.self)
        }
        return invalidateResult
    }

    func synchronizeOwnership() {
        hardware.events.append("barrier")
    }
}

private final class TestBoard: CadenceGEMBoardControl {
    var preparationResult = CadenceGEMBoardPreparationResult.ready
    var linkStatus = CadenceGEMBoardLinkStatus.up(.gigabitFullDuplex)
    var requiresRGMIIUserIO = false
    var requiresBroadcomRGMIIClockDelays = false
    var hardware: TestHardware?
    var preparationCalls: [UInt64] = []

    func prepareHardware(
        maximumPollCount: UInt64
    ) -> CadenceGEMBoardPreparationResult {
        preparationCalls.append(maximumPollCount)
        return preparationResult
    }

    func currentLinkStatus() -> CadenceGEMBoardLinkStatus {
        if requiresRGMIIUserIO,
           hardware?.registerValues[
               CadenceGEMRegisterLayout.userIO,
               default: 0
           ] != 1 {
            return .down
        }
        if requiresBroadcomRGMIIClockDelays {
            guard hardware?.broadcomAuxiliaryMiscShadow.map({
                      $0 & 0x0100 != 0
                  }) == true,
                  hardware?.broadcomClockControlShadow.map({
                      $0 & 0x0200 != 0
                  }) == true
            else {
                return .down
            }
        }
        return linkStatus
    }
}

private final class TestRP1Preparation: RP1GEMHardwarePreparation {
    var result = CadenceGEMBoardPreparationResult.ready
    var calls: [UInt64] = []

    func prepareRP1Ethernet(
        maximumPollCount: UInt64
    ) -> CadenceGEMBoardPreparationResult {
        calls.append(maximumPollCount)
        return result
    }
}

private final class TestRP1StatusRegisters: RP1GEMConfigurationRegisterAccess {
    var status: UInt32 = 0

    func read32(at offset: UInt) -> UInt32 {
        offset == RP1GEMConfigurationRegisterLayout.status ? status : 0
    }
}

private final class GEMFixture {
    let receiveDescriptors = TestAllocation(byteCount: 64)
    let transmitDescriptors = TestAllocation(byteCount: 64)
    let receiveBuffers = TestAllocation(byteCount: 3_072)
    let transmitBuffers = TestAllocation(byteCount: 3_072)
    let hardware = TestHardware()
    let dma: TestDMA
    let board = TestBoard()
    let storage: CadenceGEMDMAStorage
    let configuration: CadenceGEMDeviceConfiguration

    init(
        maximumPollCount: UInt64 = 8,
        maximumWaitTicks: UInt64 = 8,
        axiPipeline: CadenceGEMAXIPipelineConfiguration? = nil
    ) {
        dma = TestDMA(hardware: hardware)
        guard let receiveDescriptorRegion = Self.region(
                  receiveDescriptors,
                  deviceAddress: 0x0010_0000,
                  cacheMode: .uncached
              ),
              let transmitDescriptorRegion = Self.region(
                  transmitDescriptors,
                  deviceAddress: 0x0011_0000,
                  cacheMode: .uncached
              ),
              let receiveBufferRegion = Self.region(
                  receiveBuffers,
                  deviceAddress: 0x0012_0000,
                  cacheMode: .writeBack
              ),
              let transmitBufferRegion = Self.region(
                  transmitBuffers,
                  deviceAddress: 0x0013_0000,
                  cacheMode: .writeBack
              ),
              let storage = CadenceGEMDMAStorage(
                  receiveDescriptors: receiveDescriptorRegion,
                  receiveDescriptorCount: 2,
                  transmitDescriptors: transmitDescriptorRegion,
                  transmitDescriptorCount: 2,
                  receiveBuffers: receiveBufferRegion,
                  transmitBuffers: transmitBufferRegion
              ),
              let configuration = CadenceGEMDeviceConfiguration(
                  macAddress: MACAddress(0x02, 0x53, 0x57, 0x49, 0x46, 0x54),
                  phyAddress: 1,
                  mdcClockDividerEncoding: 5,
                  maximumPollCount: maximumPollCount,
                  maximumWaitTicks: maximumWaitTicks,
                  axiPipeline: axiPipeline
              )
        else {
            fatalError("valid GEM fixture rejected")
        }
        self.storage = storage
        self.configuration = configuration
        hardware.transmitDescriptorCPUAddress = transmitDescriptors.address
        board.hardware = hardware
    }

    func makeDevice() -> CadenceGEMNetworkDevice<
        TestRegisters,
        TestDMA,
        TestBoard
    > {
        CadenceGEMNetworkDevice(
            registers: TestRegisters(hardware: hardware),
            dma: dma,
            board: board,
            storage: storage,
            configuration: configuration
        )
    }

    static func region(
        _ allocation: TestAllocation,
        deviceAddress: UInt64,
        cacheMode: CadenceGEMCPUCacheMode,
        coherency: DMACoherency = .softwareManaged
    ) -> CadenceGEMDMARegion? {
        guard let mapping = DMAMapping(
            cpuPhysicalAddress: allocation.address,
            deviceAddress: deviceAddress,
            byteCount: UInt64(allocation.byteCount),
            deviceAddressWidth: .bits32,
            coherency: coherency
        ) else {
            return nil
        }
        return CadenceGEMDMARegion(mapping: mapping, cpuCacheMode: cacheMode)
    }
}

@main
struct CadenceGEMDeviceTests {
    static func main() {
        validatesDMAStorageAndConfiguration()
        initializesMACDMAClause22AndLink()
        selectsRGMIIBeforeStartingPHYAutonegotiation()
        programsBroadcomRGMIIClockDelaysBeforeAutonegotiation()
        configuresRP1s64BitDMADataBus()
        programsDeviceTreeAXIPipelineBeforeDMA()
        waitsForPHYIdentityAfterExternalReset()
        reportsBoundedInitializationFailures()
        acceptsHardwareReadinessOnTheFinalPermittedSpin()
        receivesAndRecyclesBuffersWithCacheOwnership()
        faultsBeforePublishingCorruptedReceiveDescriptors()
        transmitsAndReportsBoundedCompletionFailures()
        faultsBeforePublishingCorruptedTransmitDescriptors()
        acceptsUsedDescriptorReadAfterSuccessfulTransmit()
        mapsRP1WrapperStatusWithoutEmbeddingBringUpPolicy()
        print("cadence GEM network device: 15 groups passed")
    }

    private static func validatesDMAStorageAndConfiguration() {
        let fixture = GEMFixture()
        expect(
            CadenceGEMDeviceConfiguration(
                macAddress: .zero,
                phyAddress: 1,
                mdcClockDividerEncoding: 5,
                maximumPollCount: 8,
                maximumWaitTicks: 8
            ) == nil,
            "zero MAC address accepted"
        )
        expect(
            CadenceGEMDeviceConfiguration(
                macAddress: MACAddress(2, 1, 2, 3, 4, 5),
                phyAddress: 32,
                mdcClockDividerEncoding: 5,
                maximumPollCount: 8,
                maximumWaitTicks: 8
            ) == nil,
            "out-of-range Clause 22 PHY address accepted"
        )
        expect(
            CadenceGEMDeviceConfiguration(
                macAddress: MACAddress(2, 1, 2, 3, 4, 5),
                phyAddress: 1,
                mdcClockDividerEncoding: 5,
                maximumPollCount: 8,
                maximumWaitTicks: 0
            ) == nil,
            "zero elapsed-time limit was accepted"
        )
        expect(
            GEMFixture.region(
                fixture.receiveDescriptors,
                deviceAddress: 0x0020_0000,
                cacheMode: .uncached,
                coherency: .hardwareCoherent
            ) == nil,
            "coherent mapping accepted for non-coherent RP1 policy"
        )

        guard let rxDescriptors = GEMFixture.region(
                  fixture.receiveDescriptors,
                  deviceAddress: 0x0020_0000,
                  cacheMode: .writeBack
              ),
              let txDescriptors = GEMFixture.region(
                  fixture.transmitDescriptors,
                  deviceAddress: 0x0021_0000,
                  cacheMode: .uncached
              ),
              let rxBuffers = GEMFixture.region(
                  fixture.receiveBuffers,
                  deviceAddress: 0x0022_0000,
                  cacheMode: .writeBack
              ),
              let txBuffers = GEMFixture.region(
                  fixture.transmitBuffers,
                  deviceAddress: 0x0023_0000,
                  cacheMode: .writeBack
              )
        else {
            fatalError("storage validation fixture creation failed")
        }
        expect(
            CadenceGEMDMAStorage(
                receiveDescriptors: rxDescriptors,
                receiveDescriptorCount: 2,
                transmitDescriptors: txDescriptors,
                transmitDescriptorCount: 2,
                receiveBuffers: rxBuffers,
                transmitBuffers: txBuffers
            ) == nil,
            "write-back descriptor ring accepted"
        )
        let uncachedRX = CadenceGEMDMARegion(
            mapping: rxDescriptors.mapping,
            cpuCacheMode: .uncached
        )!
        expect(
            CadenceGEMDMAStorage(
                receiveDescriptors: uncachedRX,
                receiveDescriptorCount: 1,
                transmitDescriptors: txDescriptors,
                transmitDescriptorCount: 2,
                receiveBuffers: rxBuffers,
                transmitBuffers: txBuffers
            ) == nil,
            "single-descriptor GEM ring accepted"
        )
    }

    private static func initializesMACDMAClause22AndLink() {
        let fixture = GEMFixture()
        var device = fixture.makeDevice()
        expect(device.initialize() == .ready, "valid GEM initialization failed")
        expect(device.linkState == .up, "resolved link was not exposed")
        expect(device.phyIdentifier1 == 0x600d, "PHY identifier 1 lost")
        expect(device.phyIdentifier2 == 0x8421, "PHY identifier 2 lost")
        expect(fixture.board.preparationCalls == [8], "board preparation mismatch")
        expect(
            fixture.hardware.phyRegisters[0] == 0x1200,
            "Clause 22 autonegotiation was not restarted"
        )
        expect(
            fixture.hardware.registerValues[
                CadenceGEMRegisterLayout.specificAddress1Bottom
            ] == 0x4957_5302
                && fixture.hardware.registerValues[
                    CadenceGEMRegisterLayout.specificAddress1Top
                ] == 0x5446,
            "specific address register encoding mismatch"
        )
        let networkConfiguration = fixture.hardware.registerValues[
            CadenceGEMRegisterLayout.networkConfiguration,
            default: 0
        ]
        expect(
            networkConfiguration & ((1 << 10) | (1 << 1) | (1 << 17))
                == (1 << 10) | (1 << 1) | (1 << 17),
            "gigabit/full-duplex/FCS removal configuration mismatch"
        )
        expect(
            (networkConfiguration >> 18) & 7 == 5,
            "board-selected MDC divider was lost"
        )
        let dmaConfiguration = fixture.hardware.registerValues[
            CadenceGEMRegisterLayout.dmaConfiguration,
            default: 0
        ]
        expect(
            (dmaConfiguration >> 16) & 0xff == 24,
            "1536-byte RX buffer size was not programmed"
        )
        expect(
            dmaConfiguration & ((1 << 30) | (1 << 29) | (1 << 28) | (1 << 7))
                == 0,
            "32-bit two-word little-endian descriptor mode not enforced"
        )
        expect(
            read32(fixture.receiveDescriptors.pointer) == 0x0012_0000
                && read32(fixture.receiveDescriptors.pointer + 8)
                    == 0x0012_0602,
            "RX descriptor addresses/wrap bit mismatch"
        )
        expect(
            read32(fixture.transmitDescriptors.pointer + 4) == 1 << 31
                && read32(fixture.transmitDescriptors.pointer + 12)
                    == (1 << 31) | (1 << 30),
            "TX descriptors did not begin software-owned"
        )
        expect(
            fixture.dma.cleanCalls.count == 2,
            "RX buffers were not cleaned before first device ownership"
        )
    }

    private static func selectsRGMIIBeforeStartingPHYAutonegotiation() {
        let fixture = GEMFixture(maximumPollCount: 4)
        fixture.board.requiresRGMIIUserIO = true
        fixture.hardware.registerValues[CadenceGEMRegisterLayout.userIO]
            = 0xffff_fffe
        var device = fixture.makeDevice()

        expect(
            device.initialize() == .ready,
            "RP1 PHY link remained unavailable because GEM never selected RGMII"
        )
        expect(
            fixture.hardware.registerValues[CadenceGEMRegisterLayout.userIO] == 1,
            "GEM USRIO did not select the RP1 RGMII interface exclusively"
        )
        guard let interfaceWrite = fixture.hardware.writes.firstIndex(where: {
                  $0.0 == CadenceGEMRegisterLayout.userIO && $0.1 == 1
              }), let firstMDIOCommand = fixture.hardware.writes.firstIndex(where: {
                  $0.0 == CadenceGEMRegisterLayout.phyMaintenance
              })
        else {
            fatalError("RGMII selection or first Clause 22 command was missing")
        }
        expect(
            interfaceWrite < firstMDIOCommand,
            "RGMII was selected after PHY autonegotiation had started"
        )
    }

    private static func programsBroadcomRGMIIClockDelaysBeforeAutonegotiation() {
        do {
            let fixture = GEMFixture()
            fixture.hardware.phyRegisters[3] = 0x84a2
            fixture.hardware.broadcomAuxiliaryMiscShadow = 0x0060
            fixture.hardware.broadcomClockControlShadow = 0x0025
            fixture.board.requiresBroadcomRGMIIClockDelays = true
            var device = fixture.makeDevice()

            expect(
                device.initialize() == .ready,
                "BCM54213PE RGMII-ID link failed because internal clock delays were not configured"
            )
            expect(
                fixture.hardware.broadcomAuxiliaryMiscShadow == 0x8167,
                "BCM54213PE internal RX skew was not enabled with preserved AUX shadow fields"
            )
            expect(
                fixture.hardware.broadcomClockControlShadow == 0x0225,
                "BCM54213PE internal TX delay was not enabled with preserved shadow fields"
            )
            let phyWrites = fixture.hardware.writes.compactMap {
                (offset, command) -> (UInt8, UInt16)? in
                guard offset == CadenceGEMRegisterLayout.phyMaintenance,
                      command >> 28 & 3 == 1
                else {
                    return nil
                }
                return (
                    UInt8(truncatingIfNeeded: command >> 18) & 0x1f,
                    UInt16(truncatingIfNeeded: command)
                )
            }
            expect(
                phyWrites.map(\.0) == [0x18, 0x18, 0x1c, 0x1c, 0],
                "BCM54213PE shadow programming was omitted or reordered after autonegotiation"
            )
            expect(
                phyWrites.map(\.1)
                    == [0x7007, 0x8167, 0x0c00, 0x8e25, 0x1200],
                "BCM54213PE shadow-selection or write-enable encoding is incorrect"
            )
        }

        do {
            let fixture = GEMFixture(maximumPollCount: 3)
            fixture.hardware.phyRegisters[3] = 0x84a2
            fixture.hardware.broadcomAuxiliaryMiscShadow = 0x0060
            fixture.hardware.broadcomClockControlShadow = 0x0025
            fixture.hardware.mdioStuckAfterCommandCount = 3
            var device = fixture.makeDevice()

            expect(
                device.initialize() == .mdioTimedOut,
                "BCM54213PE shadow-access timeout continued into unsafe autonegotiation"
            )
            expect(
                fixture.hardware.phyRegisters[0] == nil,
                "autonegotiation started after a failed Broadcom shadow transaction"
            )
        }

        do {
            let fixture = GEMFixture()
            fixture.hardware.broadcomAuxiliaryMiscShadow = 0x0060
            fixture.hardware.broadcomClockControlShadow = 0x0025
            var device = fixture.makeDevice()

            expect(device.initialize() == .ready, "generic PHY initialization failed")
            expect(
                !fixture.hardware.broadcomAuxiliaryMiscSelected
                    && !fixture.hardware.broadcomClockControlSelected,
                "Broadcom vendor-specific shadow pages were written on an unrelated PHY"
            )
        }
    }

    private static func configuresRP1s64BitDMADataBus() {
        for inheritedWidth in [UInt32(0), UInt32(2), UInt32(3)] {
            let fixture = GEMFixture()
            fixture.hardware.requires64BitDataBusForTransmit = true
            fixture.hardware.registerValues[
                CadenceGEMRegisterLayout.networkConfiguration
            ] = (inheritedWidth << 21) | (1 << 25)
            var device = fixture.makeDevice()

            expect(
                device.initialize() == .ready,
                "RP1 64-bit DMA data-bus fixture failed to initialize"
            )
            let networkConfiguration = fixture.hardware.registerValues[
                CadenceGEMRegisterLayout.networkConfiguration,
                default: 0
            ]
            expect(
                networkConfiguration >> 21 & 3 == 1,
                "RP1 GEM retained an incompatible 32-bit or 128-bit DMA data-bus width"
            )
            expect(
                networkConfiguration & (1 << 25) != 0,
                "DMA data-bus programming destroyed an unrelated network-configuration bit"
            )
            let frame = [UInt8](repeating: 0xa5, count: 60)
            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .sent,
                "RP1 GEM DMA reported a bus error because its 64-bit width was not programmed"
            )
        }
    }

    private static func programsDeviceTreeAXIPipelineBeforeDMA() {
        guard let pipeline = CadenceGEMAXIPipelineConfiguration(
                  maximumOutstandingWrites: 8,
                  maximumOutstandingReads: 8,
                  useWriteResponseFill: true
              )
        else {
            fatalError("valid RP1 AXI pipeline configuration rejected")
        }
        let fixture = GEMFixture(axiPipeline: pipeline)
        let initialPipeline: UInt32 = 0xa5a4_3322
        let expectedPipeline: UInt32 = 0xa5a5_0808
        fixture.hardware.registerValues[
            CadenceGEMRegisterLayout.axiMaximumPipeline
        ] = initialPipeline
        var device = fixture.makeDevice()

        expect(device.initialize() == .ready, "AXI pipeline fixture failed")
        expect(
            fixture.hardware.registerValues[
                CadenceGEMRegisterLayout.axiMaximumPipeline
            ] == expectedPipeline,
            "firmware AXI pipeline limits/fill policy were not preserved"
        )
        guard let pipelineWrite = fixture.hardware.writes.firstIndex(where: {
                  $0.0 == CadenceGEMRegisterLayout.axiMaximumPipeline
              }), let dmaWrite = fixture.hardware.writes.firstIndex(where: {
                  $0.0 == CadenceGEMRegisterLayout.dmaConfiguration
              })
        else {
            fatalError("AXI pipeline or DMA programming was omitted")
        }
        expect(
            pipelineWrite < dmaWrite,
            "RP1 AXI pipeline was programmed after DMA became eligible"
        )

        let partialOverrides: [(
            CadenceGEMAXIPipelineConfiguration,
            UInt32
        )] = [
            (
                CadenceGEMAXIPipelineConfiguration(
                    maximumOutstandingWrites: nil,
                    maximumOutstandingReads: 9,
                    useWriteResponseFill: false
                )!,
                0xa5a4_3309
            ),
            (
                CadenceGEMAXIPipelineConfiguration(
                    maximumOutstandingWrites: 7,
                    maximumOutstandingReads: nil,
                    useWriteResponseFill: false
                )!,
                0xa5a4_0722
            ),
            (
                CadenceGEMAXIPipelineConfiguration(
                    maximumOutstandingWrites: nil,
                    maximumOutstandingReads: nil,
                    useWriteResponseFill: true
                )!,
                0xa5a5_3322
            ),
        ]
        for (override, expected) in partialOverrides {
            let partialFixture = GEMFixture(axiPipeline: override)
            partialFixture.hardware.registerValues[
                CadenceGEMRegisterLayout.axiMaximumPipeline
            ] = initialPipeline
            var partialDevice = partialFixture.makeDevice()
            expect(
                partialDevice.initialize() == .ready
                    && partialFixture.hardware.registerValues[
                        CadenceGEMRegisterLayout.axiMaximumPipeline
                    ] == expected,
                "partial AXI pipeline metadata rewrote an unspecified field"
            )
        }

        let absentFixture = GEMFixture()
        var absentDevice = absentFixture.makeDevice()
        expect(absentDevice.initialize() == .ready, "legacy GEM fixture failed")
        expect(
            !absentFixture.hardware.writes.contains {
                $0.0 == CadenceGEMRegisterLayout.axiMaximumPipeline
            },
            "controller without AXI metadata changed its hardware defaults"
        )
        expect(
            CadenceGEMAXIPipelineConfiguration(
                maximumOutstandingWrites: 0,
                maximumOutstandingReads: 8,
                useWriteResponseFill: true
            ) == nil,
            "zero outstanding AXI write depth was accepted"
        )
        expect(
            CadenceGEMAXIPipelineConfiguration(
                maximumOutstandingWrites: nil,
                maximumOutstandingReads: 0,
                useWriteResponseFill: true
            ) == nil,
            "zero outstanding AXI read depth was accepted"
        )
        expect(
            CadenceGEMAXIPipelineConfiguration(
                maximumOutstandingWrites: nil,
                maximumOutstandingReads: nil,
                useWriteResponseFill: false
            ) == nil,
            "empty AXI pipeline override was accepted"
        )
    }

    private static func waitsForPHYIdentityAfterExternalReset() {
        for transitionalValue in [UInt16(0), UInt16.max] {
            let fixture = GEMFixture(maximumPollCount: 8)
            fixture.hardware.phyIdentifierReadyAfterSpinCount = 3
            fixture.hardware.transientPHYIdentifierValue = transitionalValue
            var device = fixture.makeDevice()

            expect(
                device.initialize() == .ready,
                "a transient PHY identity immediately after reset permanently disabled Ethernet"
            )
            expect(
                device.phyIdentifier1 == 0x600d
                    && device.phyIdentifier2 == 0x8421,
                "the recovered post-reset PHY identity was not retained"
            )
            expect(
                fixture.hardware.spinCount == 3,
                "PHY identity recovery did not stop immediately after valid data appeared"
            )
        }

        do {
            let fixture = GEMFixture(maximumPollCount: 4)
            fixture.hardware.phyIdentifierReadyAfterSpinCount = 5
            var device = fixture.makeDevice()

            expect(
                device.initialize() == .phyNotFound(
                    identifier1: UInt16.max,
                    identifier2: UInt16.max
                ),
                "an absent PHY did not preserve its exact final all-ones identity"
            )
            expect(
                fixture.hardware.spinCount == 3,
                "missing-PHY retries exceeded their caller-provided poll bound"
            )
        }

        do {
            let fixture = GEMFixture(maximumPollCount: 1_000)
            fixture.hardware.phyIdentifierReadyAfterSpinCount = 300
            var device = fixture.makeDevice()

            expect(
                device.initialize() == .phyNotFound(
                    identifier1: UInt16.max,
                    identifier2: UInt16.max
                ),
                "a stopped timer allowed unbounded PHY identity probing"
            )
            expect(
                fixture.hardware.spinCount == 255
                    && fixture.hardware.mdioCommandCount == 512,
                "post-reset PHY discovery escaped its independent 256-read-pair cap"
            )
        }

        do {
            let fixture = GEMFixture(maximumPollCount: 100, maximumWaitTicks: 3)
            fixture.hardware.phyIdentifierReadyAfterSpinCount = 10
            fixture.hardware.ticksPerSpin = 1
            var device = fixture.makeDevice()

            expect(
                device.initialize() == .phyNotFound(
                    identifier1: UInt16.max,
                    identifier2: UInt16.max
                ),
                "PHY discovery ignored its architectural-counter deadline"
            )
            expect(
                fixture.hardware.spinCount == 3,
                "post-reset PHY discovery ran past its elapsed-time deadline"
            )
        }
    }

    private static func reportsBoundedInitializationFailures() {
        do {
            let fixture = GEMFixture(maximumPollCount: 4)
            fixture.board.preparationResult = .timedOut
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .boardPreparationTimedOut,
                "board timeout was hidden"
            )
        }
        do {
            let fixture = GEMFixture(maximumPollCount: 4)
            fixture.hardware.mdioStuck = true
            var device = fixture.makeDevice()
            expect(device.initialize() == .mdioTimedOut, "MDIO timeout was hidden")
            expect(fixture.hardware.spinCount == 4, "MDIO polling was not bounded")
        }
        do {
            let fixture = GEMFixture(
                maximumPollCount: 100,
                maximumWaitTicks: 3
            )
            fixture.hardware.counter = UInt64.max - 1
            fixture.hardware.ticksPerSpin = 1
            fixture.hardware.mdioStuck = true
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .mdioTimedOut,
                "elapsed MDIO deadline was hidden"
            )
            expect(
                fixture.hardware.spinCount == 3
                    && fixture.hardware.counter == 1,
                "MDIO elapsed deadline was not wrap-safe"
            )
        }
        do {
            let fixture = GEMFixture(maximumPollCount: 4)
            fixture.hardware.phyRegisters[2] = 0
            fixture.hardware.phyRegisters[3] = 0
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .phyNotFound(identifier1: 0, identifier2: 0),
                "absent PHY identifiers were accepted"
            )
        }
        do {
            let fixture = GEMFixture(maximumPollCount: 4)
            fixture.hardware.phyRegisters[1] = 0
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .phyAutonegotiationTimedOut,
                "incomplete autonegotiation was accepted"
            )
            expect(fixture.hardware.spinCount == 4, "link polling was not bounded")
        }
        do {
            let fixture = GEMFixture(maximumPollCount: 100)
            fixture.board.linkStatus = .faulted
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .linkModeUnavailable,
                "a persistent RP1 wrapper fault was retried as missing PHY link"
            )
            expect(
                fixture.hardware.spinCount == 0,
                "a known RP1 bus fault consumed the watchdog's autonegotiation window"
            )
            expect(
                device.linkState == .faulted,
                "a faulted RP1 wrapper left GEM eligible for later DMA"
            )
        }
        do {
            let fixture = GEMFixture(
                maximumPollCount: 100,
                maximumWaitTicks: 3
            )
            fixture.hardware.ticksPerSpin = 1
            fixture.hardware.phyRegisters[1] = 0
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .phyAutonegotiationTimedOut,
                "elapsed PHY-autonegotiation deadline was hidden"
            )
            expect(
                fixture.hardware.spinCount == 3,
                "PHY autonegotiation exceeded its elapsed deadline"
            )
        }
        do {
            let fixture = GEMFixture(
                maximumPollCount: 100,
                maximumWaitTicks: 3
            )
            fixture.hardware.ticksPerSpin = 1
            fixture.hardware.phyRegisters[1] = 0
            fixture.hardware.basicStatusReadyAfterSpinCount = 2
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .ready,
                "link mode observed on the final permitted poll was rejected"
            )
            expect(
                fixture.hardware.spinCount == 2,
                "final permitted link poll used an unexpected wait count"
            )
        }
        do {
            let fixture = GEMFixture(maximumPollCount: 4)
            fixture.dma.cleanResult = false
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .dmaCacheMaintenanceFailed,
                "initial DMA clean failure was hidden"
            )
        }
    }

    private static func acceptsHardwareReadinessOnTheFinalPermittedSpin() {
        let bounds: [(pollCount: UInt64, waitTicks: UInt64, ticksPerSpin: UInt64)] = [
            (4, 8, 0),
            (100, 4, 1),
        ]
        for bound in bounds {
            do {
                let fixture = GEMFixture(
                    maximumPollCount: bound.pollCount,
                    maximumWaitTicks: bound.waitTicks
                )
                fixture.hardware.ticksPerSpin = bound.ticksPerSpin
                fixture.hardware.mdioStuck = true
                fixture.hardware.mdioIdleAfterSpinCount = 4
                var device = fixture.makeDevice()

                expect(
                    device.initialize() == .ready,
                    "MDIO idle on the final permitted spin was discarded"
                )
                expect(
                    fixture.hardware.spinCount == 4,
                    "MDIO final readiness exceeded its independent spin bound"
                )
            }

            do {
                let fixture = GEMFixture(
                    maximumPollCount: bound.pollCount,
                    maximumWaitTicks: bound.waitTicks
                )
                fixture.hardware.ticksPerSpin = bound.ticksPerSpin
                fixture.hardware.phyRegisters[1] = 0
                fixture.hardware.basicStatusReadyAfterSpinCount = 4
                var device = fixture.makeDevice()

                expect(
                    device.initialize() == .ready,
                    "PHY link on the final permitted spin was discarded"
                )
                expect(
                    fixture.hardware.spinCount == 4,
                    "PHY final readiness exceeded its independent spin bound"
                )
            }

            do {
                let fixture = GEMFixture(
                    maximumPollCount: bound.pollCount,
                    maximumWaitTicks: bound.waitTicks
                )
                fixture.hardware.ticksPerSpin = bound.ticksPerSpin
                var device = fixture.makeDevice()
                expect(device.initialize() == .ready, "TX final-spin fixture failed")
                fixture.hardware.completeTransmit = false
                fixture.hardware.transmitUsedAfterSpinCount = 4
                let frame = [UInt8](repeating: 0xa5, count: 60)

                expect(
                    frame.withUnsafeBytes { device.transmit($0) } == .sent,
                    "TX completion on the final permitted spin was discarded"
                )
                expect(
                    fixture.hardware.spinCount == 4 && device.linkState == .up,
                    "final TX completion exceeded its bound or faulted the link"
                )
            }
        }
    }

    private static func receivesAndRecyclesBuffersWithCacheOwnership() {
        let fixture = GEMFixture()
        var device = fixture.makeDevice()
        expect(device.initialize() == .ready, "RX fixture did not initialize")
        fixture.hardware.events.removeAll(keepingCapacity: true)
        fixture.dma.cleanCalls.removeAll(keepingCapacity: true)
        fixture.dma.invalidateCalls.removeAll(keepingCapacity: true)

        let frame = (0..<64).map { UInt8(truncatingIfNeeded: $0 &+ 1) }
        frame.withUnsafeBytes { bytes in
            fixture.receiveBuffers.pointer.copyMemory(
                from: bytes.baseAddress!,
                byteCount: bytes.count
            )
        }
        write32((1 << 14) | (1 << 15) | UInt32(frame.count),
                to: fixture.receiveDescriptors.pointer + 4)
        write32(read32(fixture.receiveDescriptors.pointer) | 1,
                to: fixture.receiveDescriptors.pointer)

        var output = [UInt8](repeating: 0, count: 128)
        let result = output.withUnsafeMutableBytes { bytes in
            device.pollReceive(into: bytes)
        }
        expect(result == .received(byteCount: 64), "valid RX frame was not returned")
        expect(Array(output.prefix(64)) == frame, "RX payload copy mismatch")
        expect(
            fixture.hardware.events.prefix(3) == [
                "barrier", "invalidate", "copyFromDMA",
            ],
            "RX device-to-CPU ownership order mismatch"
        )
        expect(
            fixture.dma.cleanCalls.count == 1
                && fixture.dma.invalidateCalls.count == 1,
            "RX buffer did not cross both cache ownership boundaries"
        )
        expect(
            read32(fixture.receiveDescriptors.pointer) & 1 == 0,
            "RX descriptor was not recycled to hardware"
        )
        expect(
            output.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                == .noPacket,
            "empty RX descriptor did not report no packet"
        )

        let descriptor1 = fixture.receiveDescriptors.pointer + 8
        write32((1 << 14) | (1 << 15) | 100, to: descriptor1 + 4)
        write32(read32(descriptor1) | 1, to: descriptor1)
        var shortOutput = [UInt8](repeating: 0, count: 32)
        expect(
            shortOutput.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                == .outputTooSmall(requiredByteCount: 100),
            "short receive output was not diagnosed"
        )

        write32((1 << 14) | 64, to: fixture.receiveDescriptors.pointer + 4)
        write32(read32(fixture.receiveDescriptors.pointer) | 1,
                to: fixture.receiveDescriptors.pointer)
        expect(
            output.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                == .malformedFrame,
            "fragmented frame was accepted despite one-buffer mode"
        )
    }

    private static func faultsBeforePublishingCorruptedReceiveDescriptors() {
        for corruptedAddress in [
            UInt32(0xdead_0001),
            UInt32(0x0012_0003),
            UInt32(0xdead_0000),
        ] {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "corrupt RX fixture init failed")
            fixture.hardware.events.removeAll(keepingCapacity: true)
            fixture.dma.cleanCalls.removeAll(keepingCapacity: true)
            fixture.dma.invalidateCalls.removeAll(keepingCapacity: true)
            write32((1 << 14) | (1 << 15) | 64,
                    to: fixture.receiveDescriptors.pointer + 4)
            write32(corruptedAddress, to: fixture.receiveDescriptors.pointer)

            var output = [UInt8](repeating: 0xa5, count: 128)
            expect(
                output.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                    == .deviceFault,
                "a corrupted RX descriptor DMA address/wrap was accepted"
            )
            expect(
                output.allSatisfy { $0 == 0xa5 },
                "stale RX buffer contents escaped before descriptor validation"
            )
            expect(
                fixture.dma.cleanCalls.isEmpty
                    && fixture.dma.invalidateCalls.isEmpty
                    && !fixture.hardware.events.contains("copyFromDMA")
                    && !fixture.hardware.events.contains("descriptorStore"),
                "corrupted RX DMA ownership was exposed or republished"
            )
            expect(
                read32(fixture.receiveDescriptors.pointer) == corruptedAddress
                    && device.linkState == .faulted,
                "corrupted RX descriptor was silently repaired or left reusable"
            )
        }

        do {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "RX wrap fixture init failed")
            write32((1 << 14) | (1 << 15) | 64,
                    to: fixture.receiveDescriptors.pointer + 4)
            write32(read32(fixture.receiveDescriptors.pointer) | 1,
                    to: fixture.receiveDescriptors.pointer)
            var output = [UInt8](repeating: 0, count: 128)
            expect(
                output.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                    == .received(byteCount: 64),
                "valid first RX descriptor did not advance to ring wrap"
            )
            fixture.hardware.events.removeAll(keepingCapacity: true)
            fixture.dma.invalidateCalls.removeAll(keepingCapacity: true)
            let wrappedDescriptor = fixture.receiveDescriptors.pointer + 8
            write32((1 << 14) | (1 << 15) | 64, to: wrappedDescriptor + 4)
            write32(0x0012_0601, to: wrappedDescriptor)

            expect(
                output.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                    == .deviceFault,
                "the final RX descriptor was accepted without its mandatory wrap bit"
            )
            expect(
                fixture.dma.invalidateCalls.isEmpty
                    && !fixture.hardware.events.contains("descriptorStore"),
                "a broken RX ring wrap was returned to hardware"
            )
        }

        do {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "RX mutation fixture init failed")
            fixture.hardware.events.removeAll(keepingCapacity: true)
            write32((1 << 14) | (1 << 15) | 64,
                    to: fixture.receiveDescriptors.pointer + 4)
            write32(read32(fixture.receiveDescriptors.pointer) | 1,
                    to: fixture.receiveDescriptors.pointer)
            fixture.dma.corruptDescriptorOnInvalidate = (
                address: fixture.receiveDescriptors.address,
                value: 0xdead_0001
            )
            var output = [UInt8](repeating: 0xa5, count: 128)

            expect(
                output.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                    == .deviceFault,
                "RX descriptor mutation during cache invalidation was accepted"
            )
            expect(
                output.allSatisfy { $0 == 0xa5 }
                    && !fixture.hardware.events.contains("copyFromDMA")
                    && !fixture.hardware.events.contains("descriptorStore"),
                "RX descriptor changed before payload exposure or ownership publication"
            )
        }

        do {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "RX recycle fixture init failed")
            fixture.hardware.events.removeAll(keepingCapacity: true)
            write32((1 << 14) | (1 << 15) | 64,
                    to: fixture.receiveDescriptors.pointer + 4)
            write32(read32(fixture.receiveDescriptors.pointer) | 1,
                    to: fixture.receiveDescriptors.pointer)
            fixture.dma.corruptDescriptorOnClean = (
                address: fixture.receiveDescriptors.address,
                value: 0xdead_0001
            )
            var output = [UInt8](repeating: 0, count: 128)

            expect(
                output.withUnsafeMutableBytes { device.pollReceive(into: $0) }
                    == .deviceFault,
                "RX descriptor mutation during recycle clean was accepted"
            )
            expect(
                !fixture.hardware.events.contains("descriptorStore"),
                "mutated RX destination was returned to hardware ownership"
            )
        }
    }

    private static func transmitsAndReportsBoundedCompletionFailures() {
        do {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "TX fixture did not initialize")
            fixture.hardware.events.removeAll(keepingCapacity: true)
            let frame = [UInt8](repeating: 0xa5, count: 60)
            let result = frame.withUnsafeBytes { device.transmit($0) }
            expect(result == .sent, "valid TX frame was not sent")
            expect(
                fixture.hardware.events.prefix(4) == [
                    "copyIntoDMA", "clean", "descriptorStore", "barrier",
                ],
                "TX CPU-to-device ownership order mismatch"
            )
            expect(
                fixture.hardware.events.contains("startTransmit"),
                "TX start command was not issued"
            )
            let transmitted = UnsafeRawBufferPointer(
                start: fixture.transmitBuffers.pointer,
                count: frame.count
            )
            expect(Array(transmitted) == frame, "TX DMA buffer copy mismatch")
        }
        do {
            let fixture = GEMFixture(maximumPollCount: 4)
            fixture.hardware.completeTransmit = false
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "TX timeout fixture init failed")
            let frame = [UInt8](repeating: 0x5a, count: 60)
            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .timedOut,
                "TX completion timeout was hidden"
            )
            expect(device.linkState == .faulted, "timed-out DMA stayed reusable")
        }
        do {
            let fixture = GEMFixture(
                maximumPollCount: 100,
                maximumWaitTicks: 3
            )
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .ready,
                "TX availability-deadline fixture init failed"
            )
            fixture.hardware.counter = 0
            fixture.hardware.spinCount = 0
            fixture.hardware.ticksPerSpin = 1
            write32(0, to: fixture.transmitDescriptors.pointer + 4)
            let frame = [UInt8](repeating: 0x5a, count: 60)
            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .timedOut,
                "elapsed TX-descriptor deadline was hidden"
            )
            expect(
                fixture.hardware.spinCount == 3,
                "TX descriptor wait exceeded its elapsed deadline"
            )
        }
        do {
            let fixture = GEMFixture(
                maximumPollCount: 100,
                maximumWaitTicks: 3
            )
            fixture.hardware.completeTransmit = false
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .ready,
                "TX completion-deadline fixture init failed"
            )
            fixture.hardware.counter = 0
            fixture.hardware.spinCount = 0
            fixture.hardware.ticksPerSpin = 1
            let frame = [UInt8](repeating: 0x5a, count: 60)
            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .timedOut,
                "elapsed TX-completion deadline was hidden"
            )
            expect(
                fixture.hardware.spinCount == 3,
                "TX completion wait exceeded its elapsed deadline"
            )
        }
        do {
            let fixture = GEMFixture(
                maximumPollCount: 100,
                maximumWaitTicks: 3
            )
            fixture.hardware.completeTransmit = false
            var device = fixture.makeDevice()
            expect(
                device.initialize() == .ready,
                "final TX-completion fixture init failed"
            )
            fixture.hardware.counter = 0
            fixture.hardware.spinCount = 0
            fixture.hardware.ticksPerSpin = 1
            fixture.hardware.transmitUsedAfterSpinCount = 2
            let frame = [UInt8](repeating: 0x5a, count: 60)
            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .sent,
                "TX completion on the final permitted poll was rejected"
            )
            expect(
                fixture.hardware.spinCount == 2,
                "final permitted TX completion used an unexpected wait count"
            )
        }
        do {
            let fixture = GEMFixture()
            fixture.hardware.transmitStatusErrorMask = 1 << 4
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "TX error fixture init failed")
            let frame = [UInt8](repeating: 0x5a, count: 60)
            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .deviceFault,
                "TX bus-error status was ignored"
            )
        }
    }

    private static func faultsBeforePublishingCorruptedTransmitDescriptors() {
        for corruptedAddress in [
            UInt32(0xdead_0000),
            UInt32(0x0013_0004),
            UInt32(0x0012_0000),
        ] {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "corrupt TX fixture init failed")
            fixture.hardware.events.removeAll(keepingCapacity: true)
            fixture.dma.cleanCalls.removeAll(keepingCapacity: true)
            write32(corruptedAddress, to: fixture.transmitDescriptors.pointer)
            let frame = [UInt8](repeating: 0xa5, count: 60)

            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .deviceFault,
                "a corrupted TX descriptor DMA source address was published"
            )
            expect(
                fixture.dma.cleanCalls.isEmpty
                    && !fixture.hardware.events.contains("copyIntoDMA")
                    && !fixture.hardware.events.contains("descriptorStore")
                    && !fixture.hardware.events.contains("startTransmit")
                    && device.linkState == .faulted,
                "corrupted TX DMA ownership was exposed before device shutdown"
            )
        }

        for corruptedStatus in [
            UInt32(1 << 31 | 1 << 30),
            UInt32(1 << 31 | 1 << 24),
            UInt32(1 << 31 | 1 << 26),
            UInt32(1 << 31 | 64),
            UInt32(1 << 31 | 1 << 15 | 8),
        ] {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "TX status fixture init failed")
            fixture.hardware.events.removeAll(keepingCapacity: true)
            write32(corruptedStatus, to: fixture.transmitDescriptors.pointer + 4)
            let frame = [UInt8](repeating: 0xa5, count: 60)

            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .deviceFault,
                "corrupted TX wrap, completion error, or stale frame control was accepted"
            )
            expect(
                !fixture.hardware.events.contains("copyIntoDMA")
                    && !fixture.hardware.events.contains("descriptorStore")
                    && !fixture.hardware.events.contains("startTransmit"),
                "corrupted TX descriptor control reached hardware ownership"
            )
        }

        do {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "TX wrap fixture init failed")
            let frame = [UInt8](repeating: 0xa5, count: 60)
            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .sent,
                "valid first TX descriptor did not advance to ring wrap"
            )
            fixture.hardware.events.removeAll(keepingCapacity: true)
            write32(1 << 31, to: fixture.transmitDescriptors.pointer + 12)

            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .deviceFault,
                "the final TX descriptor was accepted without its mandatory wrap bit"
            )
            expect(
                !fixture.hardware.events.contains("copyIntoDMA")
                    && !fixture.hardware.events.contains("startTransmit"),
                "a broken TX ring wrap was published to hardware"
            )
        }

        do {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "TX mutation fixture init failed")
            fixture.hardware.events.removeAll(keepingCapacity: true)
            fixture.dma.corruptDescriptorOnClean = (
                address: fixture.transmitDescriptors.address,
                value: 0xdead_0000
            )
            let frame = [UInt8](repeating: 0xa5, count: 60)

            expect(
                frame.withUnsafeBytes { device.transmit($0) } == .deviceFault,
                "TX descriptor mutation during cache clean was published"
            )
            expect(
                fixture.hardware.events.contains("copyIntoDMA")
                    && fixture.hardware.events.contains("clean")
                    && !fixture.hardware.events.contains("descriptorStore")
                    && !fixture.hardware.events.contains("startTransmit"),
                "TX DMA source changed before ownership publication"
            )
        }

        do {
            let fixture = GEMFixture()
            var device = fixture.makeDevice()
            expect(device.initialize() == .ready, "TX reuse fixture init failed")
            let frame = [UInt8](repeating: 0xa5, count: 60)
            for _ in 0..<5 {
                expect(
                    frame.withUnsafeBytes { device.transmit($0) } == .sent,
                    "a valid completed TX descriptor failed ring-wrap reuse"
                )
            }
        }
    }

    private static func acceptsUsedDescriptorReadAfterSuccessfulTransmit() {
        let fixture = GEMFixture()
        fixture.hardware.transmitStatusErrorMask = 1 << 0
        var device = fixture.makeDevice()
        expect(
            device.initialize() == .ready,
            "used-descriptor transmit fixture did not initialize"
        )
        let firstFrame = [UInt8](repeating: 0xa5, count: 60)
        expect(
            firstFrame.withUnsafeBytes { device.transmit($0) } == .sent,
            "normal used-descriptor indication faulted a completed transmit"
        )
        expect(
            fixture.hardware.registerValues[
                CadenceGEMRegisterLayout.transmitStatus,
                default: UInt32.max
            ] == 0,
            "normal used-descriptor indication was not acknowledged"
        )
        let secondFrame = [UInt8](repeating: 0x5a, count: 60)
        expect(
            secondFrame.withUnsafeBytes { device.transmit($0) } == .sent,
            "used-descriptor indication permanently stopped the transmit ring"
        )
        expect(device.linkState == .up, "successful transmit faulted its link")
    }

    private static func mapsRP1WrapperStatusWithoutEmbeddingBringUpPolicy() {
        let preparation = TestRP1Preparation()
        let status = TestRP1StatusRegisters()
        var board = RP1GEMBoardControl(
            preparation: preparation,
            statusRegisters: status
        )
        expect(
            board.prepareHardware(maximumPollCount: 99) == .ready
                && preparation.calls == [99],
            "RP1 preparation policy was not delegated"
        )
        status.status = 1
        expect(
            board.currentLinkStatus() == .up(.megabit10HalfDuplex),
            "RP1 10M half-duplex decode mismatch"
        )
        status.status = 1 | (1 << 1) | (1 << 3)
        expect(
            board.currentLinkStatus() == .up(.megabit100FullDuplex),
            "RP1 100M full-duplex decode mismatch"
        )
        status.status = 1 | (2 << 1) | (1 << 3)
        expect(
            board.currentLinkStatus() == .up(.gigabitFullDuplex),
            "RP1 gigabit full-duplex decode mismatch"
        )
        status.status = 1 << 5
        expect(
            board.currentLinkStatus() == .faulted,
            "RP1 illegal AXI burst was not promoted to a fault"
        )

        let gemRegisters = TestAllocation(byteCount: 256)
        expect(
            RP1GEMMMIORegisterAccess(
                resource: DeviceResource(
                    baseAddress: gemRegisters.address,
                    length: 0xff
                )
            ) == nil,
            "undersized RP1 GEM aperture was accepted"
        )
        guard var gemAccess = RP1GEMMMIORegisterAccess(
                  resource: DeviceResource(
                      baseAddress: gemRegisters.address,
                      length: 0x100
                  )
              )
        else {
            fatalError("valid RP1 GEM aperture rejected")
        }
        gemAccess.write32(0x1234_5678, at: CadenceGEMRegisterLayout.networkControl)
        expect(
            gemAccess.read32(at: CadenceGEMRegisterLayout.networkControl)
                == 0x1234_5678,
            "RP1 GEM volatile register access mismatch"
        )

        let wrapperRegisters = TestAllocation(byteCount: 64)
        write32(1 | (2 << 1) | (1 << 3), to: wrapperRegisters.pointer + 4)
        guard let wrapperAccess = RP1GEMConfigurationMMIORegisterAccess(
                  resource: DeviceResource(
                      baseAddress: wrapperRegisters.address,
                      length: 8
                  )
              )
        else {
            fatalError("valid RP1 ETH_CFG aperture rejected")
        }
        expect(
            wrapperAccess.read32(at: RP1GEMConfigurationRegisterLayout.status)
                == 13,
            "RP1 ETH_CFG volatile status access mismatch"
        )
    }

    private static func read32(_ pointer: UnsafeRawPointer) -> UInt32 {
        pointer.load(as: UInt32.self)
    }

    private static func write32(_ value: UInt32, to pointer: UnsafeMutableRawPointer) {
        pointer.storeBytes(of: value, as: UInt32.self)
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) {
        if !condition() {
            fatalError(message)
        }
    }
}
