# SwiftOS kernel plan for the Yoga Slim 7x (Snapdragon X2)

This plan covers what the SwiftOS kernel needs to run on the Lenovo Yoga
Slim 7x Gen 11 (83QR, Snapdragon X2E-88-100 "Glymur", BIOS TCCN35WW, EC 1.35).
Every hardware fact comes from one laptop, observed through the UEFI probe
and the live Linux 7.4 survey described in
[Snapdragon X2 bring-up](snapdragon-x2.md), and later through the bring-up
path of the kernel. Stages 0 to 2, 4, 6, 7, and 9 are done, and parts of every
other stage have run there. Each stage says what ran on the laptop and what is
only host-tested. All of it lives in the bring-up path, where drivers are
started with the [`start=` option](bootloader-and-link.md#drivers) and poll.
The main kernel does not use these drivers yet.

Addresses are listed to explain the hardware. Drivers should still take them
from the device tree or the boot handoff record.

## Approach

1. **Keep what firmware set up.** Firmware hands over a lit display, running
   clocks and rails, and a running coprocessor for battery and USB-C. PCIe
   links are down by then. Drivers leave inherited state alone and never
   switch off a clock, rail, or power domain they do not own. The live Linux
   system boots the same way (`clk_ignore_unused pd_ignore_unused
   regulator_ignore_unused`).
2. **Use the board device tree for discovery.** Firmware offers only ACPI.
   The loader passes the board tree, and the kernel reads RAM, framebuffer,
   and boot arguments from the `SWBOOT01` handoff record. ACPI is a fallback
   for the GIC, PSCI, and CPU list.
3. **Build shared infrastructure before peripherals.** The keyboard depends,
   directly or indirectly, on 25 other devices. The NVMe PCIe controller and
   each USB controller depend on 23 to 26. Most of that is one shared base:
   RPMh, clocks, interconnect votes, pins, SPMI, and the SMMU.
4. **Write to the internal disk only on purpose.** Early storage was a RAM
   disk passed as an initrd, then the USB drive. NVMe starts read-only. The
   laptop's BitLocker-encrypted Windows has since been replaced by an
   installed SwiftOS, and the kernel writes only inside that installation's
   partitions.

## What the survey found

### Processors and firmware

| Item | Observed |
| --- | --- |
| Entry | EL2, `HCR_EL2` `0x88000010`, `CPTR_EL2` 0, `CNTHCTL_EL2` 0, `MDCR_EL2` `0xc`, boot CPU MPIDR 0 |
| CPUs | 18 in three clusters of 6. Core index in Aff1, cluster in Aff2 |
| Cluster 0 (CPU 0-5) | `qcom,oryon-2-2`, MIDR `0x512f0021`, capacity 764, 355-3417 MHz in 19 steps |
| Clusters 1-2 (CPU 6-17) | `qcom,oryon-2-1`, MIDR `0x511f0021`, capacity 1024, 355-4723 MHz in 21 steps, 4032 MHz sustained |
| Caches | 64 KiB L1D, 128 KiB L1I, 12 MiB L2 per cluster, 64-byte lines |
| MMU | 44-bit physical addresses, 16-bit ASIDs, 4 KiB and 64 KiB granules |
| Features | LSE atomics, SVE (128-bit), SME (512-bit), PAC (QARMA3), BTI, PAN, RNG, VHE, 13 PMU counters |
| PSCI | 1.1 over SMC, compatible `arm,psci-1.0` only. Supports `SYSTEM_SUSPEND`, `SYSTEM_RESET2`, `MEM_PROTECT` |
| Idle | OS-initiated mode only; platform-coordinated mode is refused. States `0x4` (CPU), `0x1000054` (cluster), `0x200c354` (system) |
| CPU frequency | SCMI performance protocol through the CPUCP mailbox at `0x17610000`, shared memory at `0x81e08600` |
| Secure world | Qualcomm SCM over SMC64. 98 UEFI variables are reachable through QSEECOM |
| TPM | TPM 2.0 in firmware, ACPI start method 9. Reached through the `qcom.tz.tpm` QSEECOM application, with its buffer at `0x81d10000`. Linux found no TPM with this tree |
| RTC | PMIC counter that reads 1970, so wall time needs a stored offset |

The boot CPU is one of the slower cores.

### Memory

UEFI reports 327 regions. After merging, 31.6 GiB is usable, and only
1.6 GiB of that lies below 4 GiB.

| Range | Size |
| --- | --- |
| `0x93f00000`-`0xa8f00000` | 336 MiB. The probe's suggested kernel slot is `0x94000000` |
| `0xa9100000`-`0xd4720000` | 694 MiB |
| `0xd9dc0000`-`0xf9a20000` | 508 MiB |
| `0x880000000`-`0x8bedfc000` | 1006 MiB |
| `0x8c0000000`-`0x1000000000` | 29 GiB |

The device tree marks 22 regions `no-map`, about 206 MiB, mostly between
`0x81400000` and `0x93500000`. UEFI already lists them as reserved or omits
them. The stock device tree has no `/memory` node. A few `no-map` regions
must be mapped on demand by their drivers: the RPMh command database
(`0x81c60000`), SCMI shared memory, and SMEM (`0xffe00000`).

### Interrupts and timers

- GICv4.1. Distributor `0x17000000`, 18 redistributors from `0x17080000` at a
  `0x40000` stride, ITS at `0x17040000`.
- 960 SPIs and 1024 extended SPIs. The tree uses 330 wired interrupts. The
  highest standard INTID is 978, and 29 are extended SPIs (4096 and up):
  the keyboard I2C controller (4188), the PCIe SMMUv3 (4096, 4098, 4100),
  and the GPI DMA engines.
- Erratum 2941627 (GIC-700): an SPI wake request can be lost when another CPU
  deactivates an interrupt aimed at a sleeping CPU. It matters once deep idle
  is in use.
- Secondary controllers: PDC at `0xb220000` for wake sources, TLMM GPIO,
  the SPMI arbiter, IPCC, and SMP2P.
- Generic timer at 19.2 MHz, PPI 30 physical and 27 virtual. A memory-mapped
  timer at `0x17810000` serves as the broadcast timer.
- Watchdog at `0x17600000` (`qcom,kpss-wdt`), INTID 32. Its device tree clock
  is 32000 Hz and the counter measured about 32600 Hz. The live system does
  not load its driver.
- Firmware hands over `GICD_CTLR` as `0x10`: affinity routing on, two
  security states, and no shared interrupts enabled.

### Shared SoC infrastructure

| Block | Where | Scale |
| --- | --- | --- |
| RPMh RSC | `0x18920000` (drv 2), TCS at `+0xd00` | 2 active, 3 sleep, 3 wake command sets |
| Command database | `0x81c60000` | 157 resources: 47 level votes, 28 bandwidth, 82 regulator |
| Global clock controller | `0x100000` | 416 of 699 clocks; 79 power domains in all |
| TCSR clock controller | `0x1fd5000` | Reference clocks. Reading its whole register map reset the laptop |
| Interconnect | 25 nodes | Bandwidth votes through RPMh |
| Always-on mailbox (AOSS QMP) | `0xc300000` | Load-state messages |
| TLMM pins | `0xf100000` | 249 GPIOs. 4-7, 10-11, 44-47, and 65 are reserved |
| SPMI arbiter | `0xc400000` | New Glymur layout with a separate channel map; 15 PMIC nodes |
| SMMU-500 | `0x15000000` | 186 stream groups, 111 context banks, 40-bit, 34 clients. Firmware leaves 24 streams set up |
| GPU SMMU-500 | `0x3da0000` | 25 groups and banks |
| SMMUv3 | `0x15480000` | PCIe only, 40-bit. Firmware leaves it enabled |
| IPCC mailbox | `0x3e04000` | Doorbells to coprocessors |
| SMEM and hardware mutex | `0xffe00000`, `0x1f40000` | Shared memory with coprocessors |
| Thermal | 8 TSENS blocks | 92 sensors, 104 zones, critical trips at 115 °C |

### Peripherals

| Device | Connection | Notes |
| --- | --- | --- |
| Display | GOP framebuffer `0xf9a20000`, 1920x1200, BGRX | Samsung panel, ATNA40HQ08 in the tree and ATNA40CT03-0 in its EDID. Native DPU at `0xae01000` |
| Keyboard `048d:83db` | I2C `0xb80000`, address `0x3a`, GPIO 67 | HID descriptor at `0x1` |
| Touchpad `06cb:cfd8` | I2C `0xb80000`, address `0x2c`, GPIO 3 | HID descriptor at `0x20` |
| Touchscreen `27c6:0183` | I2C `0xa80000`, address `0x14`, GPIO 51 | HID descriptor at `0x1`, 200 ms power-on delay |
| Embedded controller | I2C `0xa84000`, address `0x70`, GPIO 66 | From a newer upstream tree. The bus works only through GPI DMA |
| Lid, camera switch | GPIO 92, GPIO 99 | Power key is on the PMIC |
| NVMe, SanDisk SN5100S 1 TB | PCIe `0x1b40000`, Gen4 x4 | NVMe 2.0, 512-byte blocks, 19 MSI-X, 64 MiB host memory buffer preferred |
| Wi-Fi `17cb:1107` | PCIe `0x1bf0000`, Gen3 x2 | WCN7850, 32-bit DMA |
| Bluetooth | UART `0xa98000` | Shares the WCN7850 power sequencer |
| USB-C | `0xa600000` left rear, `0xa800000` left front, `0xa000000` right | DWC3 with eUSB2 and QMP PHYs and an SMB2370 repeater each |
| Battery, USB-C policy | SoCCP coprocessor, channel `PMIC_RTR_SOCCP_APPS` | Already running at handoff. 70 Wh battery |
| Audio | ADSP, then SoundWire | Four WSA884x amplifiers and four digital microphones. Needs signed firmware |
| NPU | CDSP at `0x32300000` | Needs signed firmware and a FastRPC shell |
| Camera | OV08X40 on CCI, PM8010 power chip on I2C `0xb94000` | Absent from the board tree |
| GPU | `qcom,adreno-44070001` at `0x3d00000`, GMU at `0x3d6c000` | 12 levels from 310 to 1850 MHz |
| Debug UART | GENI `0x894000` | No external connector |

The third PCIe controller, `0x1c00000`, fails to start in Linux 7.4 and had
no device under UEFI.

## Where the current kernel falls short

This table describes the main kernel path. The bring-up path meets most of
these needs for itself only. It does not use the ITS or secondary interrupt
controllers.

| Area | Today | Needed |
| --- | --- | --- |
| Load address | Fixed at `0x40080000`, image under 32 MiB | Relocatable, or linked for `0x94000000` |
| Entry | Reads only x0 | Also the `SWBOOT01` record in x1 |
| Bootstrap map | 0-2 GiB in 1 GiB blocks | 2 MiB granularity that avoids carve-outs |
| Memory ranges | 256 entries | Room for 327 UEFI regions, or merging first |
| `no-map` | Treated like any other reservation | Left unmapped |
| Page tables | 32 L2 and 96 L3 tables | Sized for 32 GiB of RAM and scattered MMIO |
| MMIO windows | 21, of which 16 for drivers | About 270 across all devices |
| Board | `qemuVirt`, `raspberryPi5` | A Glymur board, or generic UEFI discovery |
| Console | Requires a PL011 | Framebuffer console |
| PSCI | Requires `arm,psci-0.2` | Accept `arm,psci-1.0` |
| Online CPUs | 4, with per-CPU state written out by hand | 18 |
| Interrupts | SPI up to 987, no ITS or LPI, no secondary controllers | Extended SPIs, ITS, PDC, GPIO, SPMI, IPCC |
| Devices and drivers | 96 and 24 | About 225 devices and 130 distinct compatibles, excluding debug blocks |
| Per device | 2 register ranges, 1 interrupt, 1 DMA stream | Up to 14 ranges, 113 interrupts, 3 streams |
| Dependencies | Parent and required class | Named suppliers for clocks, rails, domains, PHYs |

The 39-bit virtual address space and 4 KiB granule are sufficient, since RAM
ends at 64 GiB. The existing GICv3 redistributor walk, timer, and PSCI SMC
path should carry over.

## Stages

Each stage ends with a check on the laptop. Before that, run it in QEMU
through the same loader wherever QEMU can model the hardware.

### 0. Test loop (done)

`python3 tools/swiftos_link.py test` builds the kernel, starts it on the
laptop, and collects its log and a copy of its screen. The USB drive is first
in the firmware boot order. A round took 24 seconds. See
[Kernel test loop](bootloader-and-link.md#kernel-test-loop).

- RAM contents did not survive `SYSTEM_RESET`, a warm `SYSTEM_RESET2`, or a
  warm reset after `MEM_PROTECT(0)`. A runtime `SetVariable` call from a test
  payload did not store a variable either. The kernel therefore jumps into a
  preloaded copy of the live Linux system, which returns the log. With
  `start=link` the kernel also serves the log over its own USB console.
  Starting the next kernel still goes through Linux.
- `make bringup-smoke` starts the same image through the loader in QEMU at
  EL1 and EL2.
- `make bringup-host-test` feeds the captured memory map and the relevant
  parts of the board tree to the kernel's parsers.

The watchdog from stage 2 recovers a hung kernel.

### 1. First output (done)

- `make kernel-image` packages the kernel as a flat image with a fixup table,
  and the loader relocates it. It ran at `0x82a00000`, which the loader
  chose, and at `0x900000000` on request. The kernel stays identity mapped.
- `Kernel/Arch/AArch64/Handoff.S` takes the handoff record in x1, saves the
  EL2 state, and drops to EL1 with only `HCR_EL2.RW` set. It restores that
  state on the way out. Staying at EL2 with VHE can wait until virtualization
  matters.
- The map covers only the arena that holds the image and handoff data, in
  2 MiB blocks, and the framebuffer.
- `Kernel/BringUp/` validates the record, reads the memory map and device
  tree, and draws the `SWIFTOS:` lines on the framebuffer. A deliberate fault
  was reported with its offset in the image.

```text
SWIFTOS:EL1 entered=EL2 hcr=0x88000010 cptr=0x0 cnthctl=0x0 mdcr=0xc
SWIFTOS:CPU midr=0x512f0021 mpidr=0x80000000 counter=19200000Hz
SWIFTOS:BOARD=lenovo-yoga-slim-7x-gen11 soc=snapdragon-x2-glymur
SWIFTOS:CPUS=18 devices=291 reserved=22 no-map=22 (197 MiB)
SWIFTOS:GIC d=0x17000000 r=0x17080000+0x480000 psci=smc
SWIFTOS:DISPLAY=1920x1200 bgrx 0xf9a20000+0x8ca000
SWIFTOS:PSCI=1.1
SWIFTOS:BRINGUP_OK
```

### 2. Core kernel (done)

The bring-up path grew one piece at a time, and each piece returned its log.

- **Watchdog.** `BringUpWatchdog` drives `qcom,kpss-wdt` behind
  `WatchdogDriver`. After 10 seconds without service its interrupt reports
  where the kernel was stuck and returns the log. After 20 seconds it resets
  the machine. Both were tested on the laptop.
- **Memory.** `BringUpMemory` adopts conventional memory from the UEFI map,
  merges neighbors, and removes reserved and `no-map` ranges, the arena, and
  the framebuffer. Loader and boot services memory is left alone. The map
  uses 1 GiB blocks for whole gigabytes and has 128 spare tables.
- **Interrupts.** `BringUpGIC` handles standard and extended SPIs. The kernel
  raises one of each in software to prove delivery, and takes its tick from
  the physical timer, with the virtual timer as a fallback. Both timers
  worked on the laptop.
- **CPUs.** `CorePlatform` reads affinity, cluster, and capacity from the
  device tree. A table holds up to 32 CPUs. Each secondary starts through
  PSCI, takes timer interrupts, and answers an inter-processor interrupt.
- **Entropy.** FEAT_RNG seeds the ChaCha20 generator through the health
  checks in `EntropyHealthMonitor`.
- **EL0.** The existing `swiftos_user_init` workload runs with only its code,
  constants, and stack accessible. The kernel checks its checksums and that
  timer interrupts arrive while it runs.
- Before jumping to Linux the kernel powers the secondaries off and restores
  the GIC state it found. Linux then brought all 18 CPUs up again.

```text
SWIFTOS:WATCHDOG=0x17600000 bark=10s bite=20s irq=32 clock=32000Hz measured=32650Hz
SWIFTOS:ENTROPY=rndr bits=4096
SWIFTOS:RAM free=31913MiB runs=23 largest=0x8c0000000+0x740000000 tables=34
SWIFTOS:GIC_OK iidr=0x402143b ctlr=0x10 spi=960 espi=1024 masked=0 r=0x17080000
SWIFTOS:TIMER_OK phys irq=30 ticks=10 ms=20
SWIFTOS:IRQ_OK sgi=1 spi=991 espi=4172
SWIFTOS:CPU17 mpidr=0x20500 cluster=2 cap=1024 midr=0x511f0021 el=2 ticks=10 ipi=1
SWIFTOS:CLUSTER0 cpus=6/6 cap=764 midr=0x512f0021 ticks>=13
SWIFTOS:CLUSTER1 cpus=6/6 cap=1024 midr=0x511f0021 ticks>=11
SWIFTOS:CLUSTER2 cpus=6/6 cap=1024 midr=0x511f0021 ticks>=10
SWIFTOS:SMP_OK cpus=18/18 online=18 clusters=3
SWIFTOS:EL0_OK entry=0x82aaf000 calls=9 reports=8 ticks=5
SWIFTOS:QUIESCED stopped=17 gic=restored
```

This is a proof that the pieces work. The secondaries only count interrupts,
one EL0 thread runs on the boot CPU, and the main kernel's scheduler, monitor,
and drivers are not connected to this path. QEMU's GIC has no extended SPIs
and no KPSS watchdog, so those two rely on host tests and the laptop.

### 3. Device model (discovery done)

The `devices` stage of the bring-up path (`Kernel/BringUp/BringUpDevices.swift`)
runs between CPU startup and the EL0 thread.

- `DeviceTreeIndex` parses the tree once, and `DeviceTreeGraph` builds a
  `DeviceGraph` with variable-length resource lists and supplier edges.
  Only devices the catalog recognizes are included, which is why the counts
  are lower than the survey's. Two dependency cycles are broken.
- `DeviceTreeMachine` fills a `Machine` description. The TPM, cameras,
  embedded controller, internal drive, and port locations come from
  `BoardProfile`.
- `IRQDispatcher` delivered one interrupt on the laptop, and `DirectDMA`
  allocated memory below 4 GiB. IOMMU-backed DMA came with stage 6.
  Secondary interrupt domains are host-tested only.

```text
SWIFTOS:CPU_FEATURES pa=44 asid=16 lse crc32 sve sme dot i8mm bf16 fp16 vhe
SWIFTOS:MACHINE cpu cores=18 clusters=3 idle=3 domains=3
SWIFTOS:MACHINE security tpm=trusted-app secure-world=1 iommu=3
SWIFTOS:MACHINE gpu at=0x3d00000 model=0x44070001 points=12 min-mhz=310 max-mhz=1850
SWIFTOS:MACHINE npu at=0x32300000 sessions=11
SWIFTOS:MACHINE radio wifi=0x17cb1107 wifi-bus=0x1bf0000 wifi-pin=117 bt-bus=0xa98000 baud=3200000 bt-pin=116
SWIFTOS:MACHINE input kind=keyboard bus=0xb80000 addr=0x3a irq=67
SWIFTOS:MACHINE port index=0 at=left-rear usb=0xa600000 dp=0xaf54000 dual-role
SWIFTOS:GRAPH devices=202 resources=1194 edges=410 cycles=2
SWIFTOS:DISCOVERED nodes=1491 ms=15 online=18
SWIFTOS:DISPATCH_OK irq=991
SWIFTOS:DMA_OK at=0x81a60000
```

The `devices` kernel option logs every device in startup order. Still open:
connecting the main kernel to this path through `BoardKind`,
`Platform.discover`, and `BoardPolicy`, moving the scheduler onto the larger
CPU table, and binding drivers from the graph. The bring-up drivers start in
a fixed order from `Kernel/BringUp/BringUpDriverList.swift`.

### 4. Power, clocks, and pins (done)

The kernel reads the command database, the temperature sensors, and the lid
and camera switches on every boot. The database counts match the survey, and
all 25 named supplies resolved.

```text
SWIFTOS:CMDDB version=0x1 resources=157 levels=47 regulators=82 bandwidth=28 supplies=25 of=25
SWIFTOS:THERMAL blocks=8 zones=92 min=32C max=34C at=aoss-6-thermal state=ok
SWIFTOS:SWITCH lid=open camera-privacy=off
```

Drivers open the controllers they need on first use and reach them through
`DeviceResources`. On the laptop:

- `RPMhController` and `GlymurRPMh` submit level, regulator, clock, and
  interconnect votes. Interconnect votes are fixed per path.
- `GlymurClockSet` covers the global, GPU, display, camera, and reference
  clock controllers. At handoff 135 global clocks and 14 power domains were
  running.
- `GlymurPins` configures pins, and `SPMIBus` reaches the 15 PMICs on three
  buses. The bus stays read-only except around writes a driver needs.

```text
SWIFTOS:CLOCKS gcc=424 rsc=0x400 pins=250
SWIFTOS:CLOCKS running=135 domains=14
SWIFTOS:SPMI bus=0 version=0x80000002 step=6 first=0 channels=1024 peripherals=811 owned=112 read-only transfers=0 failures=0
SWIFTOS:PMIC bus=0 2=pmcx0102/0x62 3=pmcx0102/0x62 1=pmh0101/0x5d 5=pmh0110/0x61 7=pmh0110/0x61 8=pmh0104/0x60 9=pmh0104/0x60 0=pmk8850/0x5c
SWIFTOS:KEY code=116 status=ok released irq=0x1307
SWIFTOS:RTC status=ok seconds=7945 running
SWIFTOS:PMIC pins=148 alarms=11 tripped=0 max=37C scratch=1
```

Resources firmware left on stay on, and the out-of-band QUP clocks are
locked. Other Glymur laptops have shown that the secure world depends on
those clocks, which the device tree does not mention, to reach the flash
that holds TPM state. Keep both rules until every consumer is accounted for.

A regulator that `GlymurRPMh` votes on also stays on for the rest of the
boot. Reading a regulator's vote back only shows whether the application
processors hold one, and firmware may run that regulator for consumers the
tree omits. The camera PMIC's feed `vreg_s7f_e0` read back as off. In two
runs that withdrew the vote on it after camera use, the laptop reset without
a log, and runs that kept the vote succeeded. Those resets may have had the
cause described under stage 10.

Still open: GPIO, SPMI, and PDC interrupts are host-tested and not connected
to the kernel, RPMh sleep and wake command sets are unused, temperatures are
read once at boot without a shutdown at the critical trip, and the RTC has
no stored offset.

### 5. Input (devices start, typing unconfirmed)

`HIDDevice` starts the keyboard, touchpad, and touchscreen through `GENII2C`
in FIFO mode and parses their report descriptors. The identifiers match the
survey.

```text
SWIFTOS:GENI at=0xa80000 version=0x40020000 proto=3 fifo khz=14745,19200,32000,48000,64000,96000,100000,19200
SWIFTOS:INPUT kind=touchscreen addr=0x14 status=ok id=0x27c60183 layout=647 fields=46 contacts=10 size=19200x12000
SWIFTOS:INPUT kind=touchpad addr=0x2c status=ok id=0x6cbcfd8 layout=694 fields=46 contacts=5 size=1584x924
SWIFTOS:INPUT kind=keyboard addr=0x3a status=ok id=0x48d83db layout=138 fields=17 quiet-reset
```

The kernel polls each device's GPIO. Typed text echoes on screen and is
logged as `SWIFTOS:TYPED`, Escape ends the run, and pointer and touch events
are logged. Nobody has pressed a key or touched the laptop during a run, so
event decoding is host-tested only.

Done when typing works in the monitor. That also needs this input connected
to the main kernel's input queue.

### 6. IOMMU and USB (done)

- `SMMUv2` keeps the 24 streams firmware set up and takes over only those
  of devices a driver starts. Each device gets its own address space.
- `start=link` runs DWC3 in device mode on the port a computer is attached
  to. The Mac read the log from that CDC serial console at USB 2 speed and
  sent commands back. See [Kernel console](bootloader-and-link.md#kernel-console).
- `XHCIController` enumerated the USB drive at SuperSpeed on the left front
  port, and `USBFATReader` listed its files. An earlier build that tried
  the same drive at USB 2 speed failed to enumerate it.

```text
SWIFTOS:smmuv2 step=5 status=ok err=0x0 cr0=0x2c0406 inherited=24 quirk=0 faults=0
SWIFTOS:SMMU reclaimed=0x420 status=ok
SWIFTOS:SMMU sid=0x420 isolated coherent
SWIFTOS:LINK port=2 at=right usb=0xa000000
SWIFTOS:usb-serial step=5 speed=3 addr=5 lines=3 opens=1 tx=7172 rx=15 queued=11 dropped=0 stalls=0
SWIFTOS:USB3 at=0xa800000 status=ok
SWIFTOS:usb-device port=1 slot=1 speed=4 id=0x951173c name=DataTraveler_Duo if=0x80650
SWIFTOS:usb-storage step=6 model=KingstonDataTraveler_Duo block=512 blocks=242155520 ro=1 cmd=0x25
SWIFTOS:FAT entries=29 status=ok .Spotlight-V100/ EFI/ ._EFI ...
```

The log no longer depends on the live Linux system, but starting the next
kernel still does. Removing that dependency needs a way to receive a kernel
image over the console and either start it directly or write it to the USB
drive. Writes to USB storage stay inside one container file, and the USB
keyboard has run only in QEMU.

**Files.** `start=fs` mounts the drive read-only at `/usb` and the FAT32
volume inside `SWIFTOS/DATA.IMG` read-write at `/data`. On the Yoga the
kernel checked that none of the drive's other files shared the container's
clusters, passed its self-test, and created, renamed, and removed files on
command over the console. A 700 KB file written in one boot read back intact
in the next. Linux mounted the container afterwards, `fsck_msdos` found it
clean, and the files outside it were unchanged. The second boot took its
Wi-Fi firmware and credentials from `/data`, with no archive. See
[Files](bootloader-and-link.md#files).

```text
SWIFTOS:FS /usb fat32 cluster=32768 clusters=3782754 free=3765295 rw=0 dirty=1
SWIFTOS:FS container step=5 status=ok clusters=8192 extents=1 dirs=286 entries=2932 complete=1 dirty=1 ms=526
SWIFTOS:FS /data fat32 cluster=2048 clusters=130552 free=113136 rw=1
SWIFTOS:FSTEST /data selftest step=passed status=ok bytes=20123 ms=173
SWIFTOS:FS boot=2
SWIFTOS:FS firmware-loaded=3 bytes=9446160
```

Unplugging a mounted drive and power loss during a write have not been
tried on hardware.

### 7. Battery and USB-C (done)

The kernel attaches to the running SoCCP over SMEM, IPCC, and GLINK, and
reads the battery and all three USB-C ports through PMIC GLINK. It needs no
firmware file. The `link` and `usb` drivers choose their ports from this.

```text
SWIFTOS:SMEM partitions=19 ours=8 items=32
SWIFTOS:SOC id=698 rev=2.0 family=0xa1 platform=40 clusters=3 chip=X2000094
SWIFTOS:REMOTE role=soccp smp2p=2 entries=1 state=0x6 ready
SWIFTOS:GLINK role=soccp state=0x6 fifo=16/16,120/120 channels=glink_ssr,PMIC_RTR_SOCCP_APPS,PMIC_LOGS_SOCCP_APPS,IPCRTR
SWIFTOS:BATTERY percent=99 state=idle external=1 mv=17664 rate=52 left=69910 full=70000 design=70000 unit=mWh cycles=8 health=100 temp=29C
SWIFTOS:UCSI status=ok version=0x210 ports=3
SWIFTOS:PORT index=0 at=left-rear data=device power=sink pd ma=3250
SWIFTOS:PORT index=1 at=left-front data=host power=source
SWIFTOS:PORT index=2 at=right data=device power=sink
```

The kernel polls for change notifications. Plugging or unplugging a cable
during a run has not been tried.

### 8. CPU frequency and idle

`SCMIPerformance` reads all three domains on the laptop. The protocol version
query worked there. No level has been changed.

```text
SWIFTOS:SCMI vendor=Qualcomm base=0x20000 perf=ok version=0x40000 domains=3
SWIFTOS:SCMI_DOMAIN id=0 levels=19 min-mhz=355 max-mhz=3417 now-mhz=355
SWIFTOS:SCMI_DOMAIN id=1 levels=21 min-mhz=355 max-mhz=4723 now-mhz=355
```

- CPUCP mailbox and SCMI client. Poll for completion: on this firmware,
  replies can arrive without the doorbell interrupt when the first
  performance request follows the start of CPU idle.
- Use the fast-channel registers for level changes.
- Connect `ThermalGovernor` to frequency limits.
- Add PSCI idle in OS-initiated mode, the broadcast timer, and the GIC
  erratum workaround.

Done when all cores hold a sustained load below the thermal limit.

### 9. PCIe and NVMe (done)

Firmware leaves every PCIe link down at handoff, so the kernel trains them
itself.

- `PCIeQcomHost` and `PCIeQMPPHY` brought the Wi-Fi link up at Gen3 x2 and
  the NVMe link at Gen4 x4. `PCIHost` enumerated both and placed their BARs.
- `SMMUv3` replaced the configuration firmware left enabled and confined the
  DMA of both devices.
- `PCIeNVMe` read the partition table and a FAT directory with
  `start=pcie,nvme`. It uses one polled queue pair and no host memory buffer.
- SwiftOS is now [installed](bootloader-and-link.md#installed-system) on the
  drive. `InstallLayout` checks both copies of the GPT, and `StorageFence`
  limits writes to the data and control partitions. `/data` is a 32 GiB
  FAT32 volume there.
- `GICITS` and `PCIeMSIX` are host-tested. The kernel polls.

```text
SWIFTOS:pcie step=15 status=ok err=0x0 core=0x3630302a
SWIFTOS:PCIE segment=4 devices=2 status=ok
SWIFTOS:PCI 00:00.0 17cb:0120 class=0x60400
SWIFTOS:PCI 01:00.0 17cb:1107 class=0x28000 bar=0x78400000+0x200000 gen=3 lanes=2
SWIFTOS:smmuv3 step=10 status=ok err=0x0 idr0=0x80e723b idr1=0xe739814 was=0xd sidbits=20 levels=2 gerror=0x0 faults=0
SWIFTOS:SMMU sid=0x40100 isolated coherent
SWIFTOS:PCIE segment=5 devices=2 status=ok
SWIFTOS:PCI 01:00.0 15b7:5062 class=0x10802 bar=0x7a300000+0x4000 gen=4 lanes=4
SWIFTOS:SMMU sid=0x50100 isolated coherent
SWIFTOS:NVME model=Sandisk_PC_SN5100S_SDFPMSM-1T00-1101 version=0x20000 block=512 blocks=2000409264
SWIFTOS:INSTALL root=5338dbb8-... data=931840 mib=32768 control=923648 rw=1 boot=1 previous=0 was=new rtc=27893
SWIFTOS:FS /data fat32 cluster=16384 clusters=2096127 free=2093971 rw=1
SWIFTOS:FSTEST /data selftest step=passed status=ok bytes=82043 ms=27
SWIFTOS:HEALTH boot=1 state=up seq=3
```

Done when the kernel reads the partition table of the internal drive.

### 10. Firmware-backed devices (each one starts)

Every device in this stage has started on the laptop. Vendor firmware
arrives in a [firmware archive](bootloader-and-link.md#firmware-archive).
The runs below used linux-firmware for the GPU and radios, and the
Lenovo-signed DSP images and FastRPC shell from the public
`lenovo-yoga-slim-7-14q8y11-firmware` package. The
[driver core](driver-core.md#what-the-drivers-cover) lists what each driver
covers.

**Coprocessors.** `QualcommRemoteBoot` loads the ADSP and CDSP through SCM,
and GLINK and QRTR come up on both.

The secure world protects an image and its metadata once it takes them. The
kernel therefore unmaps both from the CPUs before handing them over. The
metadata lives in RAM that was set aside before the rest was mapped, so
removing it never splits a block in use. Of shared memory, the kernel maps
only the table of contents and the partitions meant for the application
processors.

Many earlier builds reset the laptop silently 50 to 125 ms after releasing
the ADSP. A normal start takes about 315 ms to answer. The cause is unknown:

- Most release builds reset and development builds of the same source did
  not. Relinking one failing build in another order made it pass.
- One failing build reset in all four runs with `link` and passed once
  without it. Patched copies of that build passed once when the CPU idled
  for half a second before polling, and twice when it left the USB
  controller alone while waiting. A copy that only read one USB register
  there reset once.
- Unmapping the metadata in that build passed once and reset once, so single
  runs prove little. Flushing caches and unmapping the image regions did not
  help either.

The build that added the separate metadata memory and the narrower shared
memory mapping started the ADSP in four of four runs, one of them with all
15 drivers. That could still be an accident of layout.

```text
SWIFTOS:DSP role=cdsp status=ok step=running ms=419 maps=103 table=0x43d8 state=0x6 signal=1
SWIFTOS:GLINK role=cdsp state=0x6 fifo=952/952,1408/1408 channels=IPCRTR,LOOPBACK_CTL_CDSP,fastrpcglink-apps-dsp,cdsprmglink-apps-dsp
SWIFTOS:QRTR role=cdsp peer=0xa lookups=3 services=0x42/76,0x2b/23,0xf/64,0x33/13,0x18/67,0x17/67
```

**NPU.** `FastRPCDriver` opened a session on the CDSP, and
`HexagonNeuralEngine` ran a small classifier there with the expected result.
The module is scalar code. HVX and HMX are unused.

```text
SWIFTOS:FASTRPC step=6 status=ok arch=0x8081 hvx=8 hmx=0 vtcm-kib=8192 unsigned=1
SWIFTOS:NPU dsp=ok us=278 step=4 status=ok
```

**GPU.** `AdrenoGPU` booted the GMU and ran writes, a fill, a copy, and
timestamps in a private address space. Hang recovery is host-tested only.

```text
SWIFTOS:GPU selftest=ok stage=7 ticks=353 mhz=572 levels=12 copy=block
```

The [Vulkan driver](vulkan.md) then compiled SPIR-V shaders on the laptop,
passed checks for transfers, drawing, and compute, and presented an animated
1920x1200 scene at 60 frames per second.

```text
SWIFTOS:VULKAN passed=5 of=5
SWIFTOS:DEMO result=success shown=1 frames=356 fps=59 setup-us=14788 record-us=113 gpu-us=934 worst-us=951
```

**Wi-Fi.** `QCAWirelessDriver` booted the WCN7850, scanned both bands, and
joined a WPA3 network at 5500 MHz. `BringUpNetwork` then ran the kernel's
IPv4 stack over that link: it took a DHCP lease, pinged the router, resolved
a name, and pinged a host on the internet. While the drivers stayed up, the
stack answered a ping from the network.

The firmware describes its two radios under a mode the driver did not
expect, so the first builds kept only the 5 GHz radio's capabilities. The
driver now merges the radios of the preferred mode.

```text
SWIFTOS:wcn7850 step=23 status=ok code=0x0 boot=6 image=2 board=2 chip=2 bid=255 ... channels=41
SWIFTOS:wcn7850-channels country=00 low=13 high=28 bands=3 offered=0x8282525103 ...
SWIFTOS:WIFISCAN networks=48 low=10 reason=0
SWIFTOS:mlme state=5 problem=0 ... akm=8 retries=0 rekeys=0 eapol-drop=0 ...
SWIFTOS:WIFI joined=0x... mhz=5500 security=wpa3
SWIFTOS:DHCP addr=192.168.0.135 mask=255.255.255.0 router=192.168.0.1 dns=192.168.0.1 server=192.168.0.1 lease=86400 ms=683 discovers=1 requests=1
SWIFTOS:PING to=192.168.0.1 sent=3 replies=3 best-us=1910
SWIFTOS:DNS name=example.com addr=172.66.147.243 ms=130
SWIFTOS:PING to=1.1.1.1 sent=3 replies=3 best-us=6659
```

WPA2, OWE, open networks, joining at 2.4 GHz, and rekeying are host-tested
only. Throughput has not been measured, and the kernel does not rejoin after
losing the link.

**Bluetooth.** `QCABluetoothController` loaded firmware and scanned.
Pairing and the HID profiles are host-tested only. `start=bt,pair` tries
them with the strongest input device found.

```text
SWIFTOS:BT step=10 status=ok product=0x19 rom=0x200 soc=0x40170200 board=0x112 baud=3000000 confirmed ...
SWIFTOS:BTSCAN peers=5 inputs=0
```

**Display.** `EDPDisplayController` adopted firmware's scanout, flipped to
another buffer and back, and changed the backlight. With `start=modeset` it
turned the panel off, trained the link again at 5.4 Gbit/s on two lanes, and
set up the DPU from scratch. The evidence is register state and vblank
timing. Nobody looked at the panel.

```text
SWIFTOS:dpu step=dpu-adopted status=ok rev=0xc0020000 ctl=0 intf=5 mixers=0x1 stage=6 pipe=0 pipes=1 addr=0xf9a20000 w=1920 h=1200 vblanks=0
SWIFTOS:FLIP to=0x85d90000 status=ok back=ok
SWIFTOS:BACKLIGHT from=1024 to=512 status=ok back=ok
SWIFTOS:EDP step=running status=ok vendor=0x4c83 product=0x4208 model=ATNA40CT03-0 nits=617 dpcd=0x14 rate=540 lanes=2 hpd=1 light=2 level=1003 max=2047 mhz=60002
SWIFTOS:dpu step=dpu-running status=ok raw=0x236ff rev=0xc0020000 ctl=0 intf=5 mixers=0x1 stage=1 pipe=4 pipes=1 addr=0xf9a20000 w=1920 h=1200 vblanks=7
SWIFTOS:VBLANK frames=6 us=101277
```

**Camera.** The board tree omits the camera, so `CamSSGlymur` and
`CamSSYogaCamera` hold its addresses and wiring. `CamSSCapture` took frames
from the test pattern generator and from the OV08X40 sensor, and
`ISPProcessor` converted them on the CPU. Only levels are logged.

```text
SWIFTOS:SENSOR pmic=ok id=0x4a1
SWIFTOS:ov08x40 step=3 status=ok error=0x0
SWIFTOS:camss csid=csid0 step=6 status=ok error=0x0 ... frames=20 dropped=0 rearms=0 packets=24200 crc=0 ...
SWIFTOS:CAMERA status=ok frames=20 ms=677 luma=409 r=162 g=168 b=164 min=32 max=185
```

**Audio.** `LPASSCard` enumerated two amplifiers on each SoundWire bus.
`AudioReachEngine` recorded the room, then played a 1 kHz tone through the
speakers while recording, and both microphones picked the tone up clearly.
The microphones reach full scale when they start, so the check skips the
first half second. Speaker protection is not implemented, which is why gain
is capped low.

```text
SWIFTOS:DSP role=adsp status=ok step=running ms=703 maps=181 table=0x7228 state=0x6 signal=1
SWIFTOS:SOUNDWIRE bus=0 version=0x3010000 devices=2 step=3 err=0x0 amp=6 variant=5
SWIFTOS:SOUNDWIRE bus=1 version=0x3010000 devices=2 step=3 err=0x0 amp=6 variant=5
SWIFTOS:AUDIO record status=ok step=8 done=32 bytes=192000 settle=32768 peak=138 dc=0,0 level=32,21 tone=1,0
SWIFTOS:AUDIO play status=ok step=8 done=75 bytes=144000 peak=1539 dc=0,0 level=598,788 tone=568,1165
```

**Embedded controller.** `EmbeddedControllerYoga` read temperatures, fan
speed, and keyboard backlight over GPI DMA. Fan control stays with the EC.

```text
SWIFTOS:GENI at=0xa84000 version=0x40020000 proto=3 gpi khz=14745,19200,19200,48000,64000,19200,100000,19200
SWIFTOS:EC temps=33,30,31,33,31,-1 rpm=2800 backlight=100 fnlock=0
```

### TPM (read-only access done)

Retail firmware serves the TPM from the `qcom.tz.tpm` application over
QSEECOM. The newer QTEE object interface answers, but has no TPM service on
this laptop. `QSEECOMTPMTransport` asks the application for its buffer
window, and the kernel maps that window only if UEFI lists it as reserved.
No shared-memory bridge was needed. Commands pass through
`GuardedTPMTransport`, so measurements that BitLocker relies on stay intact.

```text
SWIFTOS:SCM pas=1 adsp=1 cdsp=1 qtee=1
SWIFTOS:QSEECOM version=0x1402000 tpm=firmware
SWIFTOS:TPM_OK kind=firmware service=0x10000 at=0x81d10000 vendor=QCOM rev=162 fw=0x4000000000001 pcrs=24 owner=0 resets=129 random=16 pcr0=13ef1a3678e4705e
```

## Open questions

- Which rails does firmware leave active at `ExitBootServices`? `start=clocks`
  and `start=smmu` answer this for clocks, power domains, and SMMU mappings.
- Does the framebuffer stay lit indefinitely when nothing touches display
  clocks?
- Why did starting the ADSP reset the machine with some builds?
- Why does the USB 3 link reset? See
  [Bootloader and USB-C link](bootloader-and-link.md).
- What requests do drivers send during a full boot? The next capture boot
  records them in `soc/trace.txt`.

## Safety while exploring

Reading the full register map of the TCSR clock controller at `0x1fd5000`
through Linux debugfs reset the laptop immediately. Other blocks are likely
protected the same way. Read only registers a driver is known to use, one
block at a time, and avoid blind sweeps of address space. The survey sticks
to interfaces that drivers expose for that reason.
