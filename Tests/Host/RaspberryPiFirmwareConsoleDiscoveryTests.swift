@main
struct RaspberryPiFirmwareConsoleDiscoveryTests {
    static func main() {
        resolvesAliasedFirmwareConsoleThroughParentRanges()
        resolvesAbsoluteFirmwareConsolePath()
        fallsBackOnlyWhenFirmwareConsoleIsAbsent()
        redirectsFirmwareGPIOConsoleToMappedDebugUART()
        rejectsUnsafeGPIOConsoleFallbacks()
        rejectsUnmappedFirmwareSelectedUART()
        rejectsMalformedOrUnavailableFirmwareConsoles()
        acceptsOnlyRootBoardCompatibility()
        resolvesUniqueStandardAndLegacyPhandles()
        rejectsAmbiguousOrMalformedPhandleOwners()
        print("Raspberry Pi firmware console discovery host tests: 10 passed")
    }

    private static func resolvesAliasedFirmwareConsoleThroughParentRanges() {
        withFixture(FirmwareConsoleFixture()) { tree, address in
            let expected = DeviceResource(
                baseAddress: 0x10_7d00_1000,
                length: 0x200
            )
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011")
                    == .available(expected),
                "firmware serial10 alias did not resolve through parent ranges"
            )
            expect(
                Platform.discover(deviceTreeAddress: address)?.serial
                    == expected,
                "platform ignored the firmware-selected translated UART"
            )
        }
    }

    private static func resolvesAbsoluteFirmwareConsolePath() {
        var fixture = FirmwareConsoleFixture()
        fixture.stdout = consoleCString(
            "/soc@107d000000/serial@1000:921600n8"
        )
        fixture.includeAliases = false
        withFixture(fixture) { tree, address in
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011")
                    == .available(
                        DeviceResource(
                            baseAddress: 0x10_7d00_1000,
                            length: 0x200
                        )
                    ),
                "absolute firmware console path was not resolved"
            )
            expect(
                Platform.discover(deviceTreeAddress: address)?.serial
                    .baseAddress == 0x10_7d00_1000,
                "platform rejected the absolute firmware console path"
            )
        }
    }

    private static func fallsBackOnlyWhenFirmwareConsoleIsAbsent() {
        var fixture = FirmwareConsoleFixture()
        fixture.stdout = nil
        fixture.includeLegacyUART = true
        withFixture(fixture) { tree, address in
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011") == .absent,
                "a missing stdout-path was not distinguished from corruption"
            )
            expect(
                Platform.discover(deviceTreeAddress: address)?.serial
                    .baseAddress == 0x10_7d00_1000,
                "legacy UART10 fallback did not remain available"
            )
        }

        var missingChosen = fixture
        missingChosen.includeChosen = false
        withFixture(missingChosen) { tree, address in
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011") == .absent,
                "a missing chosen node was not distinguished from corruption"
            )
            expect(
                Platform.discover(deviceTreeAddress: address)?.serial
                    .baseAddress == 0x10_7d00_1000,
                "a genuinely missing chosen node disabled legacy fallback"
            )
        }

        fixture.stdout = consoleCString("missing-console:115200n8")
        withFixture(fixture) { tree, address in
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011") == .invalid,
                "a dangling firmware console alias was not rejected"
            )
            expect(
                Platform.discover(deviceTreeAddress: address) == nil,
                "an invalid firmware selection fell back to a different UART"
            )
        }
    }

    private static func redirectsFirmwareGPIOConsoleToMappedDebugUART() {
        var fixture = FirmwareConsoleFixture()
        fixture.stdout = consoleCString("serial0:115200n8")
        fixture.selectedAlias = "serial0"
        fixture.selectedBusBase = 0x1f_0002_f000
        fixture.selectedCompatibility = "arm,pl011-axi"
        fixture.selectedRegisterLength = 0x100
        fixture.includeLegacyUART = true

        withFixture(fixture) { tree, address in
            let gpioUART = DeviceResource(
                baseAddress: 0x1f_0003_0000,
                length: 0x100
            )
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011") == .invalid,
                "RP1 GPIO UART unexpectedly matched the BCM2712 PL011 binding"
            )
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011-axi")
                    == .available(gpioUART),
                "firmware-selected RP1 GPIO UART did not resolve safely"
            )
            expect(
                Platform.discover(deviceTreeAddress: address)?.serial
                    .baseAddress == 0x10_7d00_1000,
                "GPIO-header firmware console did not retain mapped UART10"
            )
        }
    }

    private static func rejectsUnsafeGPIOConsoleFallbacks() {
        var valid = FirmwareConsoleFixture()
        valid.stdout = consoleCString("serial0:115200n8")
        valid.selectedAlias = "serial0"
        valid.selectedBusBase = 0x1f_0002_f000
        valid.selectedCompatibility = "arm,pl011-axi"
        valid.selectedRegisterLength = 0x100
        valid.includeLegacyUART = true

        var fixtures: [FirmwareConsoleFixture] = []

        var wrongGPIOAddress = valid
        wrongGPIOAddress.selectedBusBase = 0x1f_0003_f000
        fixtures.append(wrongGPIOAddress)

        var shortGPIORegisters = valid
        shortGPIORegisters.selectedRegisterLength = 0x80
        fixtures.append(shortGPIORegisters)

        var oversizedGPIORegisters = valid
        oversizedGPIORegisters.selectedRegisterLength = 0x200
        fixtures.append(oversizedGPIORegisters)

        var disabledGPIOUART = valid
        disabledGPIOUART.selectedStatus = "disabled"
        fixtures.append(disabledGPIOUART)

        var disabledGPIOBus = valid
        disabledGPIOBus.busStatus = "disabled"
        fixtures.append(disabledGPIOBus)

        var danglingGPIOAlias = valid
        danglingGPIOAlias.alias = consoleCString("/missing/serial@1000")
        fixtures.append(danglingGPIOAlias)

        var ambiguousGPIOAlias = valid
        ambiguousGPIOAlias.duplicateAlias = true
        fixtures.append(ambiguousGPIOAlias)

        var ambiguousGPIOSelection = valid
        ambiguousGPIOSelection.duplicateStdout = true
        fixtures.append(ambiguousGPIOSelection)

        var ambiguousGPIONode = valid
        ambiguousGPIONode.duplicateSelectedNode = true
        fixtures.append(ambiguousGPIONode)

        var missingDebugUART = valid
        missingDebugUART.includeLegacyUART = false
        fixtures.append(missingDebugUART)

        var disabledDebugUART = valid
        disabledDebugUART.legacyUARTStatus = "disabled"
        fixtures.append(disabledDebugUART)

        var shortDebugRegisters = valid
        shortDebugRegisters.legacyUARTRegisterLength = 0x100
        fixtures.append(shortDebugRegisters)

        var wrongDebugAddress = valid
        wrongDebugAddress.legacyUARTBaseAddress = 0x10_7d00_2000
        fixtures.append(wrongDebugAddress)

        for index in fixtures.indices {
            withFixture(fixtures[index]) { _, address in
                expect(
                    Platform.discover(deviceTreeAddress: address) == nil,
                    "unsafe GPIO-header console fixture \(index) used fallback"
                )
            }
        }
    }

    private static func rejectsUnmappedFirmwareSelectedUART() {
        var fixture = FirmwareConsoleFixture()
        fixture.selectedBusBase = 0x20_0000_0000
        fixture.includeLegacyUART = true

        withFixture(fixture) { tree, address in
            expect(
                tree.chosenConsole(compatibleWith: "arm,pl011")
                    == .available(
                        DeviceResource(
                            baseAddress: 0x20_0000_1000,
                            length: 0x200
                        )
                    ),
                "unmapped firmware-selected PL011 fixture did not resolve"
            )
            expect(
                Platform.discover(deviceTreeAddress: address) == nil,
                "an unmapped firmware-selected PL011 was accepted or redirected"
            )
        }
    }

    private static func rejectsMalformedOrUnavailableFirmwareConsoles() {
        var fixtures: [FirmwareConsoleFixture] = []

        var noTerminator = FirmwareConsoleFixture()
        noTerminator.stdout = Array("serial10:115200n8".utf8)
        fixtures.append(noTerminator)

        var embeddedTerminator = FirmwareConsoleFixture()
        embeddedTerminator.stdout = consoleCString("serial10")
            + consoleCString("115200n8")
        fixtures.append(embeddedTerminator)

        var emptyOptions = FirmwareConsoleFixture()
        emptyOptions.stdout = consoleCString("serial10:")
        fixtures.append(emptyOptions)

        var relativeAlias = FirmwareConsoleFixture()
        relativeAlias.alias = consoleCString("soc@107d000000/serial@1000")
        fixtures.append(relativeAlias)

        var duplicateAlias = FirmwareConsoleFixture()
        duplicateAlias.duplicateAlias = true
        fixtures.append(duplicateAlias)

        var duplicateSelection = FirmwareConsoleFixture()
        duplicateSelection.duplicateStdout = true
        fixtures.append(duplicateSelection)

        var duplicateChosen = FirmwareConsoleFixture()
        duplicateChosen.duplicateChosen = true
        fixtures.append(duplicateChosen)

        var disabledDevice = FirmwareConsoleFixture()
        disabledDevice.selectedStatus = "disabled"
        fixtures.append(disabledDevice)

        var disabledBus = FirmwareConsoleFixture()
        disabledBus.busStatus = "disabled"
        fixtures.append(disabledBus)

        var wrongController = FirmwareConsoleFixture()
        wrongController.selectedCompatibility = "ns16550a"
        fixtures.append(wrongController)

        var ambiguousPath = FirmwareConsoleFixture()
        ambiguousPath.duplicateSelectedNode = true
        fixtures.append(ambiguousPath)

        for index in fixtures.indices {
            var fixture = fixtures[index]
            fixture.includeLegacyUART = true
            withFixture(fixture) { tree, address in
                expect(
                    tree.chosenConsole(compatibleWith: "arm,pl011")
                        == .invalid,
                    "unsafe firmware console fixture \(index) was accepted"
                )
                expect(
                    Platform.discover(deviceTreeAddress: address) == nil,
                    "unsafe firmware console fixture \(index) used fallback"
                )
            }
        }

        var shortRegisters = FirmwareConsoleFixture()
        shortRegisters.selectedRegisterLength = 0x100
        shortRegisters.includeLegacyUART = true
        withFixture(shortRegisters) { _, address in
            expect(
                Platform.discover(deviceTreeAddress: address) == nil,
                "undersized firmware-selected UART registers were accepted"
            )
        }
    }

    private static func acceptsOnlyRootBoardCompatibility() {
        var fixture = FirmwareConsoleFixture()
        fixture.rootBoardIdentity = false
        fixture.spoofChildBoardIdentity = true
        withFixture(fixture) { tree, address in
            expect(
                tree.contains(compatibleWith: "raspberrypi,5-model-b"),
                "spoof fixture did not publish a compatible descendant"
            )
            expect(
                !tree.rootIsCompatible(with: "raspberrypi,5-model-b"),
                "descendant compatibility was treated as machine identity"
            )
            expect(
                Platform.discover(deviceTreeAddress: address) == nil,
                "a descendant spoof misclassified a non-Pi machine"
            )
        }
    }

    private static func resolvesUniqueStandardAndLegacyPhandles() {
        withFixture(FirmwareConsoleFixture()) { tree, _ in
            expect(
                tree.propertyCells(
                    nodePhandle: 1,
                    property: "#interrupt-cells"
                )?.cell(at: 0) == 3,
                "standard controller phandle did not resolve"
            )
        }

        var legacy = FirmwareConsoleFixture()
        legacy.controllerStandardPhandle = nil
        legacy.controllerLegacyPhandle = 1
        withFixture(legacy) { tree, address in
            expect(
                tree.propertyCells(
                    nodePhandle: 1,
                    property: "#interrupt-cells"
                )?.cell(at: 0) == 3,
                "legacy linux,phandle controller did not resolve"
            )
            expect(
                Platform.discover(deviceTreeAddress: address) != nil,
                "legacy controller phandle broke platform interrupt discovery"
            )
        }

        var agreeing = FirmwareConsoleFixture()
        agreeing.controllerLegacyPhandle = 1
        withFixture(agreeing) { tree, _ in
            expect(
                tree.propertyCells(
                    nodePhandle: 1,
                    property: "#interrupt-cells"
                )?.cell(at: 0) == 3,
                "agreeing standard and legacy controller phandles disagreed"
            )
        }

        var disabledDuplicate = FirmwareConsoleFixture()
        disabledDuplicate.duplicatePhandleOwner = true
        disabledDuplicate.duplicatePhandleOwnerDisabled = true
        withFixture(disabledDuplicate) { tree, _ in
            expect(
                tree.propertyCells(
                    nodePhandle: 1,
                    property: "#interrupt-cells"
                )?.cell(at: 0) == 3,
                "a disabled phandle owner shadowed the enabled controller"
            )
        }
    }

    private static func rejectsAmbiguousOrMalformedPhandleOwners() {
        var fixtures: [FirmwareConsoleFixture] = []

        var duplicateOwner = FirmwareConsoleFixture()
        duplicateOwner.duplicatePhandleOwner = true
        fixtures.append(duplicateOwner)

        var conflictingLegacy = FirmwareConsoleFixture()
        conflictingLegacy.controllerLegacyPhandle = 7
        fixtures.append(conflictingLegacy)

        var duplicateProperty = FirmwareConsoleFixture()
        duplicateProperty.duplicateControllerPhandleProperty = true
        fixtures.append(duplicateProperty)

        var malformedProperty = FirmwareConsoleFixture()
        malformedProperty.controllerPhandleExtraCell = true
        fixtures.append(malformedProperty)

        var reservedPhandle = FirmwareConsoleFixture()
        reservedPhandle.controllerStandardPhandle = UInt32.max
        reservedPhandle.interruptParent = UInt32.max
        fixtures.append(reservedPhandle)

        var reservedLegacyPhandle = FirmwareConsoleFixture()
        reservedLegacyPhandle.controllerStandardPhandle = nil
        reservedLegacyPhandle.controllerLegacyPhandle = UInt32.max
        reservedLegacyPhandle.interruptParent = UInt32.max
        fixtures.append(reservedLegacyPhandle)

        for index in fixtures.indices {
            let fixture = fixtures[index]
            withFixture(fixture) { tree, address in
                expect(
                    tree.propertyCells(
                        nodePhandle: fixture.interruptParent,
                        property: "#interrupt-cells"
                    ) == nil,
                    "ambiguous controller phandle fixture \(index) resolved"
                )
                expect(
                    Platform.discover(deviceTreeAddress: address) == nil,
                    "ambiguous controller phandle fixture \(index) booted"
                )
            }
        }
    }

    private static func withFixture(
        _ fixture: FirmwareConsoleFixture,
        _ body: (FlattenedDeviceTree, UInt64) -> Void
    ) {
        let bytes = makeFirmwareConsoleFixture(fixture)
        bytes.withUnsafeBytes { storage in
            let address = UInt64(UInt(bitPattern: storage.baseAddress!))
            guard let tree = FlattenedDeviceTree(address: address) else {
                preconditionFailure("firmware console fixture was malformed")
            }
            body(tree, address)
        }
    }

    private static func expect(_ condition: Bool, _ message: String) {
        precondition(condition, message)
    }
}

private struct FirmwareConsoleFixture {
    var stdout: [UInt8]? = consoleCString("serial10:115200n8")
    var alias = consoleCString("/soc@107d000000/serial@1000")
    var selectedAlias = "serial10"
    var selectedBusBase: UInt64 = 0x10_7d00_0000
    var includeChosen = true
    var includeAliases = true
    var duplicateAlias = false
    var duplicateChosen = false
    var duplicateStdout = false
    var selectedStatus: String?
    var busStatus: String?
    var selectedCompatibility = "arm,pl011"
    var selectedRegisterLength: UInt32 = 0x200
    var duplicateSelectedNode = false
    var includeLegacyUART = false
    var legacyUARTBaseAddress: UInt64 = 0x10_7d00_1000
    var legacyUARTRegisterLength: UInt64 = 0x200
    var legacyUARTStatus: String?
    var rootBoardIdentity = true
    var spoofChildBoardIdentity = false
    var controllerStandardPhandle: UInt32? = 1
    var interruptParent: UInt32 = 1
    var controllerLegacyPhandle: UInt32?
    var duplicateControllerPhandleProperty = false
    var controllerPhandleExtraCell = false
    var duplicatePhandleOwner = false
    var duplicatePhandleOwnerDisabled = false
}

private func makeFirmwareConsoleFixture(
    _ fixture: FirmwareConsoleFixture
) -> [UInt8] {
    let names = [
        "#address-cells", "#size-cells", "compatible", "reg", "ranges",
        "status", "stdout-path", "serial10", "serial0", "interrupt-parent",
        "interrupt-controller", "#interrupt-cells", "phandle",
        "linux,phandle", "interrupts",
    ]
    var strings: [UInt8] = []
    var offsets: [String: UInt32] = [:]
    for name in names {
        offsets[name] = UInt32(strings.count)
        strings.append(contentsOf: consoleCString(name))
    }

    var structure: [UInt8] = []
    consoleBeginNode("", into: &structure)
    consoleProperty(
        offsets["#address-cells"]!,
        consoleBE32(2),
        into: &structure
    )
    consoleProperty(
        offsets["#size-cells"]!,
        consoleBE32(2),
        into: &structure
    )
    let rootCompatibility = fixture.rootBoardIdentity
        ? consoleCString("raspberrypi,5-model-b")
            + consoleCString("brcm,bcm2712")
        : consoleCString("swiftos,unrelated-machine")
    consoleProperty(
        offsets["compatible"]!,
        rootCompatibility,
        into: &structure
    )
    consoleProperty(
        offsets["interrupt-parent"]!,
        consoleBE32(fixture.interruptParent),
        into: &structure
    )

    if fixture.includeChosen {
        consoleBeginNode("chosen", into: &structure)
        if let stdout = fixture.stdout {
            consoleProperty(offsets["stdout-path"]!, stdout, into: &structure)
            if fixture.duplicateStdout {
                consoleProperty(
                    offsets["stdout-path"]!,
                    stdout,
                    into: &structure
                )
            }
        }
        consoleEndNode(into: &structure)
    }

    if fixture.duplicateChosen {
        consoleBeginNode("chosen", into: &structure)
        if let stdout = fixture.stdout {
            consoleProperty(offsets["stdout-path"]!, stdout, into: &structure)
        }
        consoleEndNode(into: &structure)
    }

    if fixture.includeAliases {
        consoleBeginNode("aliases", into: &structure)
        consoleProperty(
            offsets[fixture.selectedAlias]!,
            fixture.alias,
            into: &structure
        )
        if fixture.duplicateAlias {
            consoleProperty(
                offsets[fixture.selectedAlias]!,
                fixture.alias,
                into: &structure
            )
        }
        consoleEndNode(into: &structure)
    }

    consoleBeginNode("soc@107d000000", into: &structure)
    consoleProperty(
        offsets["#address-cells"]!,
        consoleBE32(1),
        into: &structure
    )
    consoleProperty(
        offsets["#size-cells"]!,
        consoleBE32(1),
        into: &structure
    )
    consoleProperty(
        offsets["ranges"]!,
        consoleBE32(0) + consoleBE64(fixture.selectedBusBase)
            + consoleBE32(0x0010_0000),
        into: &structure
    )
    if let status = fixture.busStatus {
        consoleProperty(
            offsets["status"]!,
            consoleCString(status),
            into: &structure
        )
    }

    consoleSelectedUART(fixture, offsets: offsets, into: &structure)
    if fixture.duplicateSelectedNode {
        consoleSelectedUART(fixture, offsets: offsets, into: &structure)
    }
    consoleEndNode(into: &structure)

    if fixture.includeLegacyUART {
        consoleBeginNode("legacy-serial@107d001000", into: &structure)
        consoleProperty(
            offsets["compatible"]!,
            consoleCString("arm,pl011"),
            into: &structure
        )
        consoleProperty(
            offsets["reg"]!,
            consoleBE64(fixture.legacyUARTBaseAddress)
                + consoleBE64(fixture.legacyUARTRegisterLength),
            into: &structure
        )
        if let status = fixture.legacyUARTStatus {
            consoleProperty(
                offsets["status"]!,
                consoleCString(status),
                into: &structure
            )
        }
        consoleEndNode(into: &structure)
    }

    consoleBeginNode("interrupt-controller@107fff9000", into: &structure)
    consoleProperty(
        offsets["compatible"]!,
        consoleCString("arm,gic-400"),
        into: &structure
    )
    consoleProperty(
        offsets["reg"]!,
        consoleBE64(0x10_7fff_9000) + consoleBE64(0x1000)
            + consoleBE64(0x10_7fff_a000) + consoleBE64(0x2000),
        into: &structure
    )
    consoleProperty(offsets["interrupt-controller"]!, [], into: &structure)
    consoleProperty(
        offsets["#interrupt-cells"]!,
        consoleBE32(3),
        into: &structure
    )
    if let standard = fixture.controllerStandardPhandle {
        let standardCells = consoleBE32(standard)
            + (fixture.controllerPhandleExtraCell ? consoleBE32(9) : [])
        consoleProperty(
            offsets["phandle"]!,
            standardCells,
            into: &structure
        )
        if fixture.duplicateControllerPhandleProperty {
            consoleProperty(
                offsets["phandle"]!,
                standardCells,
                into: &structure
            )
        }
    }
    if let legacy = fixture.controllerLegacyPhandle {
        consoleProperty(
            offsets["linux,phandle"]!,
            consoleBE32(legacy),
            into: &structure
        )
    }
    consoleEndNode(into: &structure)

    if fixture.duplicatePhandleOwner {
        consoleBeginNode("duplicate-phandle-owner", into: &structure)
        consoleProperty(
            offsets["phandle"]!,
            consoleBE32(1),
            into: &structure
        )
        if fixture.duplicatePhandleOwnerDisabled {
            consoleProperty(
                offsets["status"]!,
                consoleCString("disabled"),
                into: &structure
            )
        }
        consoleEndNode(into: &structure)
    }

    consoleBeginNode("timer", into: &structure)
    consoleProperty(
        offsets["compatible"]!,
        consoleCString("arm,armv8-timer"),
        into: &structure
    )
    consoleProperty(
        offsets["interrupts"]!,
        consoleBE32(1) + consoleBE32(13) + consoleBE32(0x0f08)
            + consoleBE32(1) + consoleBE32(14) + consoleBE32(0x0f08),
        into: &structure
    )
    consoleEndNode(into: &structure)

    if fixture.spoofChildBoardIdentity {
        consoleBeginNode("spoofed-board-child", into: &structure)
        consoleProperty(
            offsets["compatible"]!,
            consoleCString("raspberrypi,5-model-b")
                + consoleCString("brcm,bcm2712"),
            into: &structure
        )
        consoleEndNode(into: &structure)
    }

    consoleEndNode(into: &structure)
    structure.append(contentsOf: consoleBE32(9))

    let headerSize = 40
    let reservation = Array(repeating: UInt8(0), count: 16)
    let structureOffset = headerSize + reservation.count
    let stringsOffset = structureOffset + structure.count
    let totalSize = stringsOffset + strings.count
    return consoleBE32(0xd00d_feed)
        + consoleBE32(UInt32(totalSize))
        + consoleBE32(UInt32(structureOffset))
        + consoleBE32(UInt32(stringsOffset))
        + consoleBE32(UInt32(headerSize))
        + consoleBE32(17)
        + consoleBE32(16)
        + consoleBE32(0)
        + consoleBE32(UInt32(strings.count))
        + consoleBE32(UInt32(structure.count))
        + reservation + structure + strings
}

private func consoleSelectedUART(
    _ fixture: FirmwareConsoleFixture,
    offsets: [String: UInt32],
    into structure: inout [UInt8]
) {
    consoleBeginNode("serial@1000", into: &structure)
    consoleProperty(
        offsets["compatible"]!,
        consoleCString(fixture.selectedCompatibility),
        into: &structure
    )
    consoleProperty(
        offsets["reg"]!,
        consoleBE32(0x1000) + consoleBE32(fixture.selectedRegisterLength),
        into: &structure
    )
    if let status = fixture.selectedStatus {
        consoleProperty(
            offsets["status"]!,
            consoleCString(status),
            into: &structure
        )
    }
    consoleEndNode(into: &structure)
}

private func consoleBeginNode(_ name: String, into bytes: inout [UInt8]) {
    bytes.append(contentsOf: consoleBE32(1))
    bytes.append(contentsOf: consoleCString(name))
    consolePad(&bytes)
}

private func consoleEndNode(into bytes: inout [UInt8]) {
    bytes.append(contentsOf: consoleBE32(2))
}

private func consoleProperty(
    _ nameOffset: UInt32,
    _ value: [UInt8],
    into bytes: inout [UInt8]
) {
    bytes.append(contentsOf: consoleBE32(3))
    bytes.append(contentsOf: consoleBE32(UInt32(value.count)))
    bytes.append(contentsOf: consoleBE32(nameOffset))
    bytes.append(contentsOf: value)
    consolePad(&bytes)
}

private func consolePad(_ bytes: inout [UInt8]) {
    while bytes.count & 3 != 0 {
        bytes.append(0)
    }
}

private func consoleCString(_ value: String) -> [UInt8] {
    Array(value.utf8) + [0]
}

private func consoleBE32(_ value: UInt32) -> [UInt8] {
    [
        UInt8(truncatingIfNeeded: value >> 24),
        UInt8(truncatingIfNeeded: value >> 16),
        UInt8(truncatingIfNeeded: value >> 8),
        UInt8(truncatingIfNeeded: value),
    ]
}

private func consoleBE64(_ value: UInt64) -> [UInt8] {
    consoleBE32(UInt32(truncatingIfNeeded: value >> 32))
        + consoleBE32(UInt32(truncatingIfNeeded: value))
}
