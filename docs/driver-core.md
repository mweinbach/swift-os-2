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

## Class contracts

| Area | Contracts | Working logic in the module |
| --- | --- | --- |
| Network | `NetworkInterfaceDriver`, `WirelessDriver`, `CellularDriver` | `ManagedNetworkInterface` (validation, statistics, filters), `NetworkInterfaceTable` (default route), `WirelessJoinPolicy` |
| Entropy | `EntropySource` | `EntropyHealthMonitor`, ChaCha20 `SecureRandomGenerator`, `SMCCCTRNG` |
| Security | `TPMTransport`, `IOMMUDriver`, `SecureWorldDriver`, `CryptoEngine`, `FirmwareProvider` | `TPM2Client`, `DMAIsolationDomain`, `DMAAdmissionPolicy`, `QualcommSCM`, `VerifiedFirmwareLoader`, `ProcessorSecurityFeatures`, `BootTrustReport` |
| SoC resources | clocks, resets, power domains, regulators, interconnect, GPIO, pins, I2C, SPI, SPMI, mailbox, DMA | `SharedResourceCounter`, `ResourceSequence` |
| Platform management | thermal, cooling, power supply, embedded controller, performance, system power, watchdog, RTC | `ThermalGovernor`, `PSCIPowerController` |
| Compute and media | remote processor, accelerator, audio, display, camera, serial | none |

Existing `BlockDevice`, input, and GPU contracts in `Kernel/` remain the
interfaces for those classes. `InterfaceNetworkLink` adapts any
`NetworkInterfaceDriver` to the kernel's IPv4 stack.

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

## Evidence

- Exercised in QEMU by `make driver-core-smoke`: staged binding, the registry,
  FEAT_RNG and VirtIO entropy, and network statistics.
- Host-tested only: SMCCC TRNG (QEMU TCG does not implement it), TPM 2.0
  commands, DMA isolation, Qualcomm SCM calls, firmware verification, suspend
  and resume, and the thermal and resource helpers.
- Contracts without an implementation have no backend yet.
