# Snapdragon X2 bring-up

This is the starting point for running SwiftOS on Snapdragon X2 laptops such
as the Lenovo Yoga Slim 7x Gen 11. The UEFI probe and the live Linux capture
have run on one 83QR with an X2E-88-100 and BIOS TCCN35WW, and so has a
bring-up path of the SwiftOS kernel that takes timer interrupts on all 18
CPUs, runs one EL0 thread, and starts drivers for most of the hardware. The
[kernel plan](snapdragon-x2-kernel-plan.md) says how far each one got and
what the rest takes.

## Target hardware

Lenovo's PSREF for the Yoga Slim 7 14Q8Y11 (machine type 83QR) lists the
X2E-88-100, X2E-80-100, and X2P-42-100. It does not list an X2 Elite Extreme.
The Extreme parts (X2E-96-100, X2E-94-100) use the same Glymur die as the
X2E-88-100 and ship in other laptops, such as the ASUS Zenbook A16.

| Part | Cores | SoC | Device tree compatible |
| --- | --- | --- | --- |
| X2E-96/94/90/88-100 | 18 | Glymur | `qcom,glymur` |
| X2E-80-100 | 12 | Mahua | `qcom,mahua` |
| X2P-42-100 | 6 | Kalambo | `qcom,kalambo` |

All 83QR units report the same SMBIOS model, so the SoC must be identified
separately. Booting the Glymur tree on another variant fails.

Facts for the Glymur Yoga, taken from the upstream device tree
`glymur-lenovo-yoga-slim7x.dts`, its bindings, and captures from one laptop:

- UEFI boot with ACPI. Firmware provides no device tree.
- GICv4 with distributor at `0x17000000`, PSCI over SMC, timer PPI 30.
- 22 `no-map` reserved regions owned by firmware.
- SMMU-500 instances and an SMMUv3 for PCIe.
- NVMe on PCIe 5, WCN7850 Wi-Fi 7 (`17cb:1107`) on PCIe 4, Bluetooth on UART.
  No Ethernet.
- Keyboard, touchpad, and touchscreen are HID over I2C.
- Compal embedded controller at I2C `0x70`. It enforces no thermal limit on
  manual fan control.
- On the captured 83QR, battery and USB-C management run on the SoCCP
  coprocessor, which firmware leaves running. Linux attached to it without
  extra firmware. The ADSP and CDSP need Lenovo-signed firmware.
- USB-C controllers: `0xa600000` is the left rear port, `0xa800000` the left
  front, and `0xa000000` the right.
- Three USB-C ports and no exposed serial port. The debug UART in the tables
  is a GENI UART at `0x894000`.

## Step 1: capture hardware data

`tools/swiftos_capture.py` turns a FAT32 USB drive into a capture drive:

```sh
python3 tools/swiftos_capture.py prepare            # or: make capture-drive
python3 tools/swiftos_capture.py prepare /Volumes/USB --dtb board.dtb
```

It picks the only mounted USB drive, or takes a mount point. It copies files
and never erases the drive. Options: `--no-firmware` skips firmware binaries,
`--poweroff` shuts down when done, and `--basic` saves only the summary and
ACPI tables if a later stage hangs.

Before booting it on a laptop:

1. Save the BitLocker recovery key. Changing Secure Boot can trigger recovery.
2. Disable Secure Boot in firmware setup. The probe is unsigned.
3. Boot from the USB drive through the one-time boot menu.

The probe is an EFI application written in Embedded Swift. Each boot writes a
new `SWIFTOS/RUNnnn` folder containing:

- `REPORT.TXT`: exception level, identity, memory, framebuffer, Secure Boot,
  entropy, and an ACPI summary.
- Every ACPI table except MSDM and SLIC, which hold product keys.
- `CAPTURE.TXT`: CPU ID and MMU registers, cache sizes, firmware component
  versions, display modes and EDID, TPM capabilities, full PCI configuration
  space and BARs, disks and partitions, USB and HID descriptors, UEFI variable
  names, and installed protocols. It also lists boot entries, USB host and
  function controllers, serial ports, and loaded firmware drivers.
- `MEMMAP.BIN`, `SMBIOS.BIN` with serial numbers and UUIDs removed, and
  `FIRMWARE.DTB` if firmware supplies a device tree.
- `FWnnnn.BIN`: firmware images found on FAT volumes of internal disks.

`STATUS.TXT` names the stage in progress, so a hang leaves partial results.
The probe stays inside UEFI boot services and writes only to its own volume.
It asks firmware to attach drivers to internal storage so those volumes are
visible. It reads no device registers directly and saves the contents of only
a few boot-state variables. Press R to restart, S to shut down, or another key
to return to firmware.

### Live data in the same boot

```sh
python3 tools/swiftos_capture.py prepare --live
python3 tools/swiftos_capture.py prepare --live --board glymur-lenovo-yoga-slim7x
```

With `--live`, the probe hands off to a minimal Linux system after saving its
own capture. That system records live state into `SWIFTOS/LINUXnnn` and powers
the machine off. It needs no input. A boot menu appears first, and after the
capture the machine waits three minutes for a USB-C connection from a development
computer. [Bootloader and USB-C link](bootloader-and-link.md) covers both.
`--no-link` leaves them out; then a five-second countdown offers S to skip
Linux and A to boot without a device tree.

The live system is a pinned mainline Linux 7.4 build from Ubuntu's kernel
archive plus BusyBox. The first `prepare --live` downloads about 340 MB into
`.build/live/cache` and needs zstd (`brew install zstd`). The initramfs holds
only the drivers that match the bundled device trees and is a few megabytes.
`--kernel-deb` substitutes other Debian kernel packages.

Linux on Snapdragon laptops needs a board device tree. The probe picks one
from the SMBIOS model and SoC, installs it, and starts the kernel. If none
matches a Qualcomm machine, live capture is skipped. `--board NAME` or
`--dtb FILE` forces a choice, and `--board acpi` boots without one.

The Linux 7.4 tree for the Yoga leaves the SMB2370 power chip for the right
USB-C port disabled. That port then never starts, and Linux abandons USB-C
management on all three. `prepare` enables the chip in the bundled tree, as
upstream commit 6b47d66669c8 does. A tree given with `--dtb` is used as is.

The live system collects:

- GPIO lines with their consumers, direction, and bias, and the pin
  controller's mux and configuration state.
- Clocks, regulators, power domains, interconnects, and thermal readings.
- Every bus device with its bound driver, and devices still waiting to probe.
- HID report descriptors and HID-over-I2C descriptors.
- PCI, USB, storage, and CPU details and the kernel log.
- USB-C roles, Type-C and power delivery state, USB controller registers,
  IOMMU groups, and coprocessor state.
- A survey of the whole SoC, described [below](#soc-survey).
- Firmware from the Windows driver store or a Linux firmware directory.

Internal disks are set read-only and mounted read-only. BitLocker volumes
cannot be read, so on an encrypted laptop use `COLLECT-WINDOWS.cmd` for
firmware. Coprocessor drivers load last, after a first snapshot is saved,
using any firmware just copied. When the drive is on a USB-C port that those
coprocessors manage, they load at once and use firmware from earlier
captures. The native display driver stays off so the
firmware framebuffer survives; `--display` loads it to read EDID.
`--i2c-scan` probes every I2C address.

This path has completed on one 83QR and in QEMU. With the repaired device
tree, that laptop brought up USB-C management on all three ports and carried
the USB link on the right port. If the laptop hangs in Linux, hold
the power button. The UEFI capture and any finished stage remain on the drive.

### Data the boot probe cannot reach

UEFI cannot read the NTFS or BitLocker volume where Windows keeps the signed
DSP, GPU, and Wi-Fi firmware, and the probe does not read GPIO registers.
Besides the live system, the drive carries two collectors:

- `COLLECT-WINDOWS.cmd` copies SoC firmware from the driver store, plus the
  device list, assigned memory and interrupts, EDID, and ACPI tables, into
  `SWIFTOS/WINnnn`.
- `sudo sh SWIFTOS/collect-linux.sh` records live pin configuration, GPIO
  state, clocks, regulators, power domains, HID descriptors, and the kernel
  log into `SWIFTOS/LINUXnnn`.

### Bring the results back

```sh
python3 tools/swiftos_capture.py collect            # or: make capture-collect
python3 tools/swiftos_capture.py decode DIR --dtb board.dtb
```

`collect` copies each capture into a local `capture-*` folder and adds a
`decoded` folder with `SUMMARY.md`, `acpi-devices.txt`, `pins.csv`,
`buses.csv`, `memory-map.csv`, `capture.json`, and the firmware files under
their original names. `BRINGUP.md` gathers what a custom bootloader or USB-C
link needs, and `SOC.md` surveys the SoC. `capture-share.zip` leaves out
firmware binaries.

Pins, I2C and SPI addresses, interrupts, and HID descriptor registers are
extracted from ACPI without executing it. Alternatives for optional parts all
appear, and values computed at run time are missing or marked with `?`.
Qualcomm ACPI GPIO numbers do not always equal SoC pin numbers. Passing the
board's device tree adds its pin assignments and lists required firmware.

### SoC survey

Every Linux capture includes a `soc/` folder with what kernel planning needs:

- CPU topology, caches, idle states, and frequency levels.
- The memory layout, including ranges that must stay unmapped.
- PSCI features, SoC and firmware versions, SCMI protocols, mailboxes, and
  services offered by coprocessors.
- Every interrupt with its controller, and the dependencies between devices.
- Clock limits, operating points, power domains, the interconnect graph, and
  thermal trip points.
- IOMMU clients, PCIe links, and NVMe identify data with serial numbers
  removed.
- Names and sizes of UEFI variables. Their contents are not read.

While it boots, the live system also records the order in which drivers load
and what they ask of firmware and power hardware: RPMh, SCMI, SCM, clock,
regulator, interconnect, GPIO, and IOMMU requests. Every capture from that
boot includes them in `soc/trace.txt` and `soc/probe-order.txt`.

The survey reads interfaces that drivers provide and sends only queries. It
does not dump register maps, because reading some of them resets the machine.

Decoding writes `SOC.md` and `soc.json`, with tables beside them:

| File | Contents |
| --- | --- |
| `soc-devices.csv` | Each device with subsystem, registers, interrupts, resources, and Linux driver |
| `soc-dependencies.csv` | Which device needs which |
| `soc-interrupts.csv` | Every wired interrupt and its GIC number |
| `soc-memory.csv` | RAM and reserved regions |
| `soc-rpmh.csv` | RPMh resources and their levels |
| `soc-clocks.csv` | Clock tree with rates and consumers |
| `soc-cpu-levels.csv` | CPU frequency steps |
| `soc-trace.csv`, `soc-rpmh-trace.csv` | Requests seen during boot |

`SOC.md` also lists errata and probe failures, everything each peripheral
depends on, and a bring-up order derived from the device tree.

### Manual use

```sh
make uefi-probe                         # .build/uefi/esp/
make uefi-image UEFI_DTB=board.dtb      # .build/uefi/swiftos-probe.img
make uefi-smoke                         # boot it under EDK2 in QEMU
make live-capture-smoke                 # boot the live system in QEMU
make bootloader-smoke link-smoke        # boot menu, slots, and USB link
make inventory
.build/swiftos-inventory /path/to/RUN001
.build/swiftos-inventory board.dtb
.build/swiftos-inventory --machine board.dtb   # or --order, --resources
```

## What the first capture showed

- Firmware enters at EL2 on CPU 0.
- The SMBIOS processor string identifies the part.
- 31.6 GiB of RAM is usable. The lowest range that fits a 64 MiB kernel
  starts at `0x94000000`.
- GOP leaves a linear 1920x1200 BGRX framebuffer.
- Two entropy sources and a TPM 2.0 with ACPI start method 9 are present.

## Remaining work to boot the kernel

The [kernel plan](snapdragon-x2-kernel-plan.md) has the full survey results,
the gaps in the current kernel, and an ordered set of stages:

1. A repeatable test loop through the [bootloader](bootloader-and-link.md#kernel-test-loop). Done.
2. Handoff, relocation, and a framebuffer console. Done.
3. Memory, interrupts, timers, and all 18 CPUs. Done.
4. A device model that handles dependencies. Discovery is done.
5. Power, clocks, and pins. Done.
6. Keyboard and touch input. The devices start, and typing is unconfirmed.
7. IOMMU and USB. Done.
8. Battery and USB-C through the SoCCP, which needs no extra firmware. Done.
9. CPU frequency and idle states. Only queries have run.
10. PCIe and NVMe. Done.
11. Devices that need vendor firmware: DSPs, Wi-Fi, GPU, and audio. Each one
    starts.

SwiftOS can now be [installed on the internal drive](bootloader-and-link.md#installed-system),
which erases it. Until then the kernel only reads that drive, and only when
asked to.
