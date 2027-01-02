# Driver core

The driver core gives every hardware block one discovery record, one binding
lifecycle, and one contract per device class. It lives in two separately
compiled Embedded Swift modules under `Modules/`:

- `SwiftOSDriverCore` (`Modules/DriverCore`) holds the device model, registry,
  driver manager, service hooks, class contracts, and hardware catalog.
- `SwiftOSFirmware` (`Modules/Firmware`) turns ACPI, SMBIOS, UEFI, PCI, and
  device tree data into that model.

Both modules are allocation-free. Tables use storage the caller provides.

## Device model and binding

A `DeviceDescriptor` records identity (device tree compatible, ACPI ID, PCI or
USB IDs, VirtIO type), `DeviceClass`, vendor, register ranges, interrupt route,
DMA requirements, and the platform services the device needs, such as firmware
or clocks. `HardwareCatalog` fills in class and vendor from known identifiers.
A catalog entry describes hardware only and does not mean a driver exists.

`DeviceRegistry` stores descriptors behind generation-tagged handles and
rejects overlapping register ranges. `DriverManager` binds drivers to them:

- The most specific `DriverMatch` wins, then the highest `priority`.
- Drivers bind in `DriverStage` order: core, security, bus, storage, network,
  peripheral.
- A driver waits while its parent device or a required class is unbound.
- `probe` may bind, decline (the next match is tried), ask for a retry, finish
  later, fail, or quarantine. Quarantined devices are never released.
- `suspendAll` runs newest first and rolls back on refusal. `resumeAll` runs
  oldest first.

To add a driver, describe its match and hooks and register it in
`Kernel/Drivers/Core/KernelDriverRuntime.swift`:

```swift
table.add(DriverDescriptor(
    name: "example-nic",
    match: .classCode(.pci, value: 0x020000, mask: 0xffff00),
    stage: .network,
    dependencies: DeviceClassSet(.iommu),
    hooks: DriverHooks(probe: { _, handle in ExampleNIC.probe(handle) })
))
```

Hooks are C function pointers. Qualify static members inside them.

## Core services

`Modules/DriverCore/Core` holds what every driver builds on.

- `DeviceGraph` keeps variable-length lists of register ranges, interrupts,
  DMA streams, and named suppliers for each device, and orders devices so
  that suppliers start first. It breaks dependency cycles and counts them.
- `IRQDispatcher` is a handler table that masks a line nobody claims.
  `IRQHierarchy` and `CascadedIRQ` cover controllers behind the main one, and
  `MSIAllocator` hands out message-signaled vectors.
- `DirectDMA` and `IsolatedDMA` allocate and map device memory within address
  limits and budgets. `DMAPool` carves descriptors out of one buffer.
- `ByteReader`, `ByteWriter`, `FixedList`, `FixedQueue`, `StorageArena`,
  `RingCursor`, `FenceTimeline`, and `MessageChannel` are the shared
  building blocks for codecs and queues.

## Machine description

`Machine` describes one computer in user-facing terms: CPU clusters, TPM,
GPU, DSP, NPU, coprocessors, radios, display, cameras, audio endpoints, input
devices, switches, ports, storage, thermal zones, and supplies.
`DeviceTreeMachine.discover` in `Modules/Firmware/Platform` fills it from a
device tree through `DeviceTreeIndex`, which parses the blob once.
`BoardProfile` adds facts the tree omits, such as the TPM, the cameras, and
which side of the case each USB-C port is on. `MachinePolicy` turns lid,
privacy switch, battery, and heat events into actions.

On the host, `make inventory` builds `.build/swiftos-inventory`. Run it with
`--machine`, `--order`, or `--resources` and a `.dtb` file to see the
description, the startup order, or every resource.

## Class contracts

Contracts sit in the top-level files of `Modules/DriverCore`. Vendor-neutral
logic is in `Classes/`, and Qualcomm protocols and blocks are in `Qualcomm/`.

| Area | Vendor-neutral | Qualcomm |
| --- | --- | --- |
| CPU | `CPUFeatures`, `CPUTopology`, `OperatingPointTable`, `FrequencyGovernor`, `CPUIdleGovernor`, `PSCICoreControl`, `SCMIPerformance` | `CPUCPMailbox` |
| TPM and secure world | `TPM2Client`, `TPMCRBTransport`, `TPMFIFOTransport`, `TPMEventLog`, `GuardedTPMTransport`, `SecureWorldDriver`, `CryptoEngine`, `CryptoSoftwareEngine` | `QualcommSecureMonitor`, `QSEECOMClient`, `QSEECOMTPMTransport`, `QTEEClient`, `QTEETPMTransport` |
| Entropy and crypto | `EntropyHealthMonitor`, `SecureRandomGenerator`, `SMCCCTRNG`, `RadioCrypto`, `CurveP256` | |
| GPU | `ComputeDevice` (contexts, buffers, queues, fences, hang recovery) | `AdrenoGPU`, `AdrenoCommands`, `AdrenoSMMU`, `AdrenoVotes`, `PM4Ring`, `HFIQueue` |
| NPU and DSP | `NeuralEngine`, `NeuralGraph`, `NeuralReferenceEngine`, `RemoteCallDriver` | `FastRPCDriver`, `HexagonNeuralEngine` |
| Coprocessors | `FirmwareELF`, `RemoteProcessor`, `VerifiedFirmwareLoader`, `FirmwareArchive` | `QualcommRemoteBoot`, `HexagonBootHost`, `CoprocessorLink`, `SMEM`, `SMP2P`, `IPCC`, `GLINK`, `QRTRLink`, `QMIClient`, `HexagonDomainMapper` |
| Camera and ISP | `ImageSensor`, `CameraSensor`, `CameraRawCapture`, `ISPProcessor`, `ISPCamera`, `CameraPipeline`, `AutoExposure` | `CamSSCapture`, `CamSSPhy`, `CCIMaster`, `PM8010` |
| Network | `ManagedNetworkInterface`, `NetworkInterfaceTable`, `DHCPProbe`, `CellularDriver` | |
| Wi-Fi | `WirelessStation`, `WirelessMLME`, `WPASupplicant`, `WPASAE`, `RegulatoryDomain`, `IEEE80211` | `WCNPowerSequencer`, `MHIHost`, `QCAWirelessDriver` |
| Bluetooth | `BluetoothStack`, `BluetoothSecurityManager`, `L2CAPLink`, `BluetoothSDPClient`, `BluetoothGATTClient`, `BluetoothHIDHost`, `BluetoothGATTInput` | `QCABluetoothController` |
| Display | `VideoTiming`, `DisplayDescription`, `DisplayPortTrainer`, `ScanoutPipeline`, `FirmwareFramebuffer` | `DPUEngine`, `DisplayPortController`, `EDPPHY`, `EDPPanel`, `EDPDisplayController` |
| Audio | `AudioEndpoint`, `PCMRing`, `PCMStream`, `AudioMeter`, `SoundWireBus` | `AudioReachEngine`, `SoundWireQcom`, `WSA884x`, `LPASSCard` |
| Input | `HIDLayout`, `HIDDecoder`, `HIDDevice`, `InputKeyboard`, `InputPointer`, `GPIOSwitch` | `GENII2C`, `GENIUART`, `GENISPI`, `GPIEngine`, `GENIGPII2C`, `EmbeddedControllerYoga` |
| USB | `XHCIController`, `USBEnumerator`, `USBMassStorage`, `USBKeyboard`, `USBFATReader`, `DWC3DeviceController`, `USBSerialGadget`, `ConsoleSession`, `UCSIController` | `USBQualcommGlue`, `USBEUSB2PHY`, `USBRepeater`, `USB3QMPPHY` |
| PCIe and storage | `PCIHost`, `PCIeMSIX`, `StorageWindow`, `PartitionTable`, `PCIeNVMe`, `InstallLayout`, `StorageFence` | `PCIeQcomHost`, `PCIeQMPPHY` |
| IOMMU and interrupts | `SMMUv2`, `SMMUv3`, `IOPageTable`, `SMMUStreamDMA`, `GICITS` | `AdrenoSMMU` |
| Power | `BatteryPolicy`, `RuntimePower`, `SystemSuspend`, `RegulatorLimits`, `ThermalGovernor`, `PSCIPowerController` | `CommandDatabase`, `RPMhController`, `GlymurRPMh`, `PMICGlink`, `AOSSMailbox` |
| SoC resources | `DeviceResources`, `SharedResourceCounter`, `ResourceSequence`, `DMAIsolationDomain`, `DMAAdmissionPolicy` | `ClockBlock`, `GlymurClockSet`, `GlymurPins`, `TSENS`, `TLMM`, `PDC`, `SPMIBus`, `PMICPins`, `PMICClock`, `PMICPowerKey` |

`DeviceResources` gives a driver its clocks, resets, power domains, supplies,
and pins by name. `DeviceTreeResources` in `Modules/Firmware/Platform`
resolves those names from the device tree.

### What the drivers cover

- **Clocks and power.** `ClockBlock` drives branch clocks, generators, PLLs,
  resets, and power domains from a table. Tables exist for the Glymur global,
  GPU, display, camera, and reference clock controllers. Resources firmware
  left on stay on, shared rails stay at their top level, a regulator stays on
  once voted, and the out-of-band QUP clocks are locked. Interconnect votes
  are fixed per path. RPMh sleep and wake command sets are unused.
- **IOMMU.** Stage 1 and stage 2 translation. `SMMUv2` keeps the streams
  firmware set up. `SMMUv3` resets a configuration firmware left enabled.
  Substreams, ATS, and nested translation are left out.
- **PCIe and NVMe.** Enumeration, BAR placement, MSI-X, and link training on
  the Qualcomm controller. The PHY reuses the configuration firmware loaded.
  NVMe writes are off by default. `InstallLayout` finds an installed
  system's partitions, and only then are writes allowed inside its data and
  control partitions. DMA addresses for PCI devices avoid the host's MMIO
  windows.
- **USB.** DWC3 device mode with a CDC serial gadget, and xHCI host mode with
  bulk-only storage, a boot keyboard, and a read-only FAT32 reader. Hubs,
  isochronous transfers, and automatic role switching are left out.
- **Files.** `VolumeFAT` reads and writes FAT32 and FAT16 with long names and
  reads FAT12. `VolumeNamespace` mounts volumes at top-level names and offers
  paths, handles, and whole-file helpers. `VolumeFileDisk` presents one
  preallocated file as a block device, `VolumeArchive` presents a firmware
  archive, and `VolumeFirmware` loads firmware from a directory. Writes are
  ordered so that a crash leaks clusters instead of sharing them, though a
  crash during a rename can lose the file. There is no locking, no exFAT,
  and no connection to the main kernel's VFS.
- **Display.** The DPU driver adopts firmware's scanout or sets a mode from
  scratch. The eDP PHY supports 1.62 to 8.1 Gbit/s on two or four lanes.
  External DisplayPort, scaling, DSC, and panel self refresh are left out.
- **GPU.** `AdrenoGPU` is a `ComputeBackend` for the A8xx generation. It
  boots the GMU, submits indirect buffers, gives each context its own
  address space, and recovers from hangs. Commands cover write, fill, copy,
  and timestamps. The [Vulkan driver](vulkan.md) builds shaders, drawing,
  and blits on top of it.
- **NPU.** `NeuralGraph` defines the `SWNG` format for int8 and int32 graphs
  (matrix multiply, add, ReLU, requantize, softmax, argmax, copy).
  `HexagonNeuralEngine` runs them on the CDSP through FastRPC in the module
  built by `tools/hexagon/build.sh`. That module is scalar and uses neither
  HVX nor HMX.
- **Camera.** `CamSSCapture` dumps raw frames from a sensor or the built-in
  test pattern generator. `ISPProcessor` demosaics and corrects them on the
  CPU. Sensor tables cover the OV08X40 and OV02C10.
- **Audio.** `LPASSCard` connects a fixed AudioReach graph to the WSA884x
  amplifiers over SoundWire and to the digital microphones. Speaker
  protection, headset, and DisplayPort audio are left out.
- **Wi-Fi.** `QCAWirelessDriver` boots the WCN7850 and carries management
  and data frames. `WirelessMLME` and `WPASupplicant` join open, OWE, WPA2,
  and WPA3 (SAE) networks. The link is limited to 802.11n on 20 MHz channels
  at 2.4 and 5 GHz, without aggregation. Enterprise authentication and TKIP
  are unsupported.
- **Bluetooth.** Classic and LE Secure Connections pairing, L2CAP, SDP, GATT,
  and HID over both transports. Bonds are kept in memory. Audio profiles and
  the LE responder role are left out.

Existing `BlockDevice`, input, and GPU contracts in `Kernel/` remain the
interfaces for those classes. `InterfaceNetworkLink` adapts any
`NetworkInterfaceDriver` to the kernel's IPv4 stack, and
`Kernel/BringUp/BringUpNetwork.swift` runs that stack on the bring-up path.

Intel and AMD devices can be described, classified, and discovered through
ACPI (including DMAR and IVRS) and PCI. The kernel itself is AArch64 only, so
running on x86 hardware also needs an architecture port.

## What runs in the kernel

After interrupts are configured, `KernelDriverRuntime.start` enumerates
devices and binds drivers. On QEMU this replaces the separate VirtIO scans for
storage, network, and input. Polling work is registered in a
`ServiceHookTable`, which the monitor loop, the accelerated desktop loop, and
the EL0 timer hook all call. DNS requests go to the resolver the bound network
driver registered. Per-board boot decisions live in `BoardPolicy`.

`KernelSecurityRuntime` seeds the random generator from FEAT_RNG, SMCCC TRNG,
and VirtIO entropy. When seeded, the generator supplies the DHCP transaction
ID on QEMU. Boot prints `SWIFTOS:ENTROPY_READY=<sources>` or
`SWIFTOS:ENTROPY_UNAVAILABLE`, then `SWIFTOS:DRIVERS_BOUND=<count>`. The
monitor command `DEVICES` lists the registry.

On Raspberry Pi 5 the existing cooperative scheduler still owns storage and
Ethernet ordering. The registry tracks their state and inventories other
blocks without touching them. SMCCC TRNG probing is off there.

The bring-up path has its own device stage in
`Kernel/BringUp/BringUpDevices.swift`. It builds the machine description,
connects the interrupt table and DMA allocator, reads shared tables and
sensors, and queries CPU performance firmware and the secure world. It
changes no clocks, rails, or frequencies, and its TPM commands pass through
`GuardedTPMTransport`, which admits only read-only ones.

With the `start=` option, `Kernel/BringUp/BringUpDrivers.swift` then starts
the named drivers in a fixed order, polls them for `stay=` seconds, and stops
them in reverse. Each driver logs `SWIFTOS:DRIVER name up` or `down`, and a
failure names the step it reached. Drivers on this path poll. They are not
bound through `DriverManager` or connected to the main kernel. See
[Kernel image and options](bootloader-and-link.md#kernel-image-and-options).

## Evidence

On one Lenovo Yoga Slim 7x (Snapdragon X2), through the bring-up path:

- Discovery and core: CPU features and topology, device graph and machine
  discovery, interrupt dispatch, direct DMA, the command database, SMEM, SoC
  identity, SMP2P state, TSENS, TLMM inputs, and SCMI performance queries.
- Secure world: SCM queries, coprocessor authentication, and read-only
  TPM 2.0 commands through QSEECOM. The QTEE version query also worked in an
  earlier build. The kernel now tries QTEE only when no QSEECOM TPM is
  present.
- Platform: RPMh votes, clocks and power domains, pin configuration, SPMI,
  PMIC identity, RTC, power key state, and SMMUv2 and SMMUv3 isolation.
- Buses: GENI I2C, GPI DMA I2C, GENI UART, and PCIe link training and
  enumeration for the Wi-Fi device and the NVMe drive.
- Storage: NVMe reads and writes behind the SMMUv3, confined to the
  partitions of an [installed system](bootloader-and-link.md#installed-system),
  with a FAT32 volume that persisted across boots.
- USB: the DWC3 serial console at USB 2 speed, and xHCI reading a FAT32
  directory from a USB 3 drive.
- Files: browsing that drive read-only, and creating, writing, renaming, and
  removing files in a FAT32 container on it that persisted across boots.
  Drivers loaded firmware from the container.
- Display: adopting firmware's scanout, flipping, backlight changes, and a
  mode set from scratch, judged by register state and vblank timing.
- Power and input: battery and USB-C port state, embedded controller
  readings, and startup of the keyboard, touchpad, and touchscreen.
- Coprocessors: ADSP and CDSP boot, GLINK, QRTR, a FastRPC session, and a
  neural graph on the CDSP. Some builds reset the laptop while the ADSP
  started, for an unknown reason that the kernel plan describes.
- GPU: the self-test with writes, fill, copy, and timestamps, and the
  [Vulkan checks and demo](vulkan.md#evidence).
- Camera: frames from the test pattern generator and the OV08X40 sensor.
- Audio: both SoundWire buses with their amplifiers, and a tone played
  through the speakers and picked up by the microphones.
- Radios: Wi-Fi firmware boot, scans at 2.4 and 5 GHz, a WPA3 (SAE) join at
  5 GHz, and DHCP, ARP, ICMP, and DNS over that link through the kernel's
  IPv4 stack. Bluetooth firmware boot and scan.

The [kernel plan](snapdragon-x2-kernel-plan.md#stages) has log excerpts.

In QEMU, `make driver-core-smoke` covers staged binding, the registry,
FEAT_RNG and VirtIO entropy, and network statistics. `make bringup-smoke`
covers discovery, dispatch, and DMA on the bring-up path, and PCIe, NVMe,
xHCI, USB storage, and a USB keyboard behind an SMMUv3. It also writes files
inside a container on a USB disk and checks that nothing outside it changed.
`make install-smoke` boots from an NVMe disk and checks the write fence, the
boot guard, and the prompt.

Everything else is host-tested only, against simulated hardware. That
includes WPA2, OWE, and open Wi-Fi joins, Wi-Fi rekeying, Bluetooth pairing
and profiles, keypress and touch decoding, GPU hang recovery, ITS and
secondary interrupts, frequency and idle governors, and SMCCC TRNG. `make module-host-test` runs those tests. Contracts without an
implementation have no backend yet.
