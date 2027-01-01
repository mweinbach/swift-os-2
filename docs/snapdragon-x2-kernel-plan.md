# SwiftOS kernel plan for the Yoga Slim 7x (Snapdragon X2)

This plan covers what the SwiftOS kernel needs to run on the Lenovo Yoga
Slim 7x Gen 11 (83QR, Snapdragon X2E-88-100 "Glymur", BIOS TCCN35WW, EC 1.35).
Every hardware fact comes from one laptop, observed through the UEFI probe
and the live Linux 7.4 survey described in
[Snapdragon X2 bring-up](snapdragon-x2.md). Stages 0 to 2 have run on that
laptop. The later stages are proposed work.

Addresses are listed to explain the hardware. Drivers should still take them
from the device tree or the boot handoff record.

## Approach

1. **Keep what firmware set up.** Firmware hands over a lit display, running
   clocks and rails, and a running coprocessor for battery and USB-C. It also
   trains the PCIe links before handoff. The first stages leave that state
   alone and never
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
4. **Leave the internal disk alone.** The NVMe drive holds BitLocker-encrypted
   Windows. Early storage is a RAM disk passed as an initrd, then the USB
   drive. NVMe starts read-only.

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
| TPM | TPM 2.0 in firmware, ACPI start method 9. Linux found no TPM with this tree |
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
| SMMU-500 | `0x15000000` | 186 stream groups, 111 context banks, 40-bit, 34 clients |
| GPU SMMU-500 | `0x3da0000` | 25 groups and banks |
| SMMUv3 | `0x15480000` | PCIe only, 40-bit. Firmware leaves it enabled |
| IPCC mailbox | `0x3e04000` | Doorbells to coprocessors |
| SMEM and hardware mutex | `0xffe00000`, `0x1f40000` | Shared memory with coprocessors |
| Thermal | 8 TSENS blocks | 92 sensors, 104 zones, critical trips at 115 °C |

### Peripherals

| Device | Connection | Notes |
| --- | --- | --- |
| Display | GOP framebuffer `0xf9a20000`, 1920x1200, BGRX | Samsung ATNA40HQ08 panel. Native DPU at `0xae01000` |
| Keyboard `048d:83db` | I2C `0xb80000`, address `0x3a`, GPIO 67 | HID descriptor at `0x1` |
| Touchpad `06cb:cfd8` | I2C `0xb80000`, address `0x2c`, GPIO 3 | HID descriptor at `0x20` |
| Touchscreen `27c6:0183` | I2C `0xa80000`, address `0x14`, GPIO 51 | HID descriptor at `0x1`, 200 ms power-on delay |
| Embedded controller | I2C `0xa84000`, address `0x70`, GPIO 66 | From a newer upstream tree. Linux drives this bus through GPI DMA |
| Lid, camera switch | GPIO 92, GPIO 99 | Power key is on the PMIC |
| NVMe, SanDisk SN5100S 1 TB | PCIe `0x1b40000`, Gen4 x4 | NVMe 2.0, 512-byte blocks, 19 MSI-X, 64 MiB host memory buffer preferred |
| Wi-Fi `17cb:1107` | PCIe `0x1bf0000`, Gen3 x2 | WCN7850, 32-bit DMA |
| Bluetooth | UART `0xa98000` | Shares the WCN7850 power sequencer |
| USB-C | `0xa600000` left rear, `0xa800000` left front, `0xa000000` right | DWC3 with eUSB2 and QMP PHYs and an SMB2370 repeater each |
| Battery, USB-C policy | SoCCP coprocessor, channel `PMIC_RTR_SOCCP_APPS` | Already running at handoff. 70 Wh battery |
| Audio | ADSP, then SoundWire | Needs signed firmware |
| NPU | CDSP | Needs signed firmware |
| GPU | `qcom,adreno-44070001` at `0x3d00000`, GMU at `0x3d6c000` | Not exercised |
| Debug UART | GENI `0x894000` | No external connector |

The third PCIe controller, `0x1c00000`, fails to start in Linux 7.4 and had
no device under UEFI.

## Where the current kernel falls short

This table describes the main kernel path. The bring-up path from stages 1
and 2 meets the memory, entry, console, PSCI, CPU, and extended SPI needs
for itself only.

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
  preloaded copy of the live Linux system, which returns the log.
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

### 3. Device model

- Connect the main kernel to the bring-up path: add the board to
  `BoardKind`, `Platform.discover`, and `BoardPolicy` with an optional serial
  port, and move the scheduler onto the larger CPU table.
- Parse the device tree once into an indexed table, so lookups by phandle
  and supplier do not rescan the blob.
- Give `DeviceDescriptor` variable-length lists of registers, interrupts, and
  DMA streams, backed by shared storage.
- Add supplier edges between specific devices and bind in dependency order.
  The survey found about 575 edges.
- Add interrupt domains for controllers behind the GIC, and a handler table
  that drivers register with.
- Add a DMA API that works with or without an IOMMU and honors 32-bit and
  40-bit limits.

Done when the kernel lists every enabled device from the captured tree in
dependency order.

### 4. Power, clocks, and pins

Implement these behind the [driver core](driver-core.md) contracts, in order:

1. Command database parser and RPMh command submission.
2. RPMh clocks, power domains, and regulators.
3. Interconnect bandwidth votes. Fixed votes are enough at first.
4. Global clock controller: only the clocks, resets, and power domains the
   next stages use. Of 699 clocks, Linux drivers enabled 89.
5. TLMM pin control, GPIO, and GPIO interrupts, with the PDC for wake pins.
6. SPMI arbiter and PMIC GPIO. The 3.3 V rails for the input devices and the
   NVMe drive are switched by PMIC pins.
7. Thermal sensors, with a shutdown at the critical trip.

Never lower or disable a resource that firmware left on until every consumer
is accounted for.

Done when the kernel reads temperatures and the lid switch.

### 5. Input

- GENI I2C in FIFO mode. Linux drove the keyboard and touchscreen buses
  without DMA.
- HID over I2C and a HID report parser feeding the existing input queue.
- Poll the GPIO lines first if interrupts are not ready.

Done when typing works in the monitor.

### 6. IOMMU and USB

- SMMU-500 driver behind `IOMMUDriver`. Keep the display stream in
  pass-through so the framebuffer survives.
- eUSB2 PHY, SMB2370 repeater, and QMP USB3 PHY. Starting at USB 2 avoids the
  QMP PHY.
- DWC3 in device mode, reusing the USB gadget, SDBG, and live update code
  from the Raspberry Pi port. This gives a remote console and log.
- xHCI host mode with USB mass storage and HID.

Done when the development computer reads kernel logs over USB-C and the
kernel reads a file from the USB drive.

### 7. Battery and USB-C

- Hardware mutex, SMEM, IPCC, SMP2P, and GLINK.
- Attach to the running SoCCP. It needs no firmware file.
- PMIC GLINK clients for the battery and for UCSI port control.

Done when the kernel reports battery charge and notices a cable.

### 8. CPU frequency and idle

- CPUCP mailbox and SCMI client. Poll for completion: on this firmware,
  replies can arrive without the doorbell interrupt when the first
  performance request follows the start of CPU idle. Firmware also rejects
  the protocol version query.
- Use the fast-channel registers for level changes.
- Connect `ThermalGovernor` to frequency limits.
- Add PSCI idle in OS-initiated mode, the broadcast timer, and the GIC
  erratum workaround.

Done when all cores hold a sustained load below the thermal limit.

### 9. PCIe and NVMe

- SMMUv3. Take over or reset the configuration firmware left enabled.
- ITS and LPI support for MSI-X. Polling or the controller's wired MSI lines
  can bridge the gap.
- Qualcomm PCIe controller and PHY. If firmware leaves the link up, reusing
  it may work at first.
- NVMe behind `BlockDevice`, read-only. Writes stay off until there is a
  dedicated partition or a spare drive.

QEMU models SMMUv3, ITS, PCIe, and NVMe, so most of this can be tested there.

Done when the kernel reads the partition table.

### 10. Firmware-backed devices

These need vendor firmware. The UEFI probe already copied some candidates
from an unencrypted internal partition: Wi-Fi (`amssall_hmt.bin`), Bluetooth
(`btfw_hmt.bin`), and GENI serial engine firmware (`qupv3fw.elf`). None has
been tried. DSP and GPU firmware were not there. Copy those with
`COLLECT-WINDOWS.cmd` from Windows, since the live system cannot read the
BitLocker volume.

- SCM peripheral authentication and remote processor loading for the ADSP
  and CDSP (`qcadsp8480.mbn`, `qccdsp8480.mbn`, and their device trees).
- QRTR and QMI messaging.
- WCN7850 power sequencing, Wi-Fi, and Bluetooth.
- Native display controller and eDP, then the Adreno GPU.
- Audio over the ADSP and SoundWire.
- Embedded controller over GPI DMA. Leave fan control to the EC.

Each of Wi-Fi, GPU, and audio is a project on the scale of all earlier stages.

## Open questions

- Which clocks, rails, and SMMU mappings does firmware leave active at
  `ExitBootServices`? A small native payload that records a vetted list of
  registers would answer this.
- Does the framebuffer stay lit indefinitely when nothing touches display
  clocks?
- Is the PCIe link still up after `ExitBootServices`, and can firmware's
  SMMUv3 setup be reused?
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
