# Snapdragon X2 bring-up

This is the starting point for running SwiftOS on Snapdragon X2 laptops such
as the Lenovo Yoga Slim 7x Gen 11. Nothing here has run on that hardware. The
UEFI probe has been booted only under EDK2 in QEMU, and the parsers have been
run over published firmware tables.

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
`glymur-lenovo-yoga-slim7x.dts`, its bindings, and a published ACPI dump:

- UEFI boot with ACPI. Firmware provides no device tree.
- GICv4 with distributor at `0x17000000`, PSCI over SMC, timer PPI 30.
- 22 `no-map` reserved regions owned by firmware.
- SMMU-500 instances and an SMMUv3 for PCIe.
- NVMe on PCIe 5, WCN7850 Wi-Fi 7 (`17cb:1107`) on PCIe 4, Bluetooth on UART.
  No Ethernet.
- Keyboard, touchpad, and touchscreen are HID over I2C.
- Compal embedded controller at I2C `0x70`. It enforces no thermal limit on
  manual fan control.
- Battery and USB-C depend on the ADSP, which needs Lenovo-signed firmware.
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
  names, and installed protocols.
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
the machine off. It needs no input. During the five-second countdown, S skips
it and A boots without a device tree.

The live system is a pinned mainline Linux 7.4 build from Ubuntu's kernel
archive plus BusyBox. The first `prepare --live` downloads about 340 MB into
`.build/live/cache` and needs zstd (`brew install zstd`). The initramfs holds
only the drivers that match the bundled device trees and is a few megabytes.
`--kernel-deb` substitutes other Debian kernel packages.

Linux on Snapdragon laptops needs a board device tree. The probe picks one
from the SMBIOS model and SoC, installs it, and starts the kernel. If none
matches a Qualcomm machine, live capture is skipped. `--board NAME` or
`--dtb FILE` forces a choice, and `--board acpi` boots without one.

The live system collects:

- GPIO lines with their consumers, direction, and bias, and the pin
  controller's mux and configuration state.
- Clocks, regulators, power domains, interconnects, and thermal readings.
- Every bus device with its bound driver, and devices still waiting to probe.
- HID report descriptors and HID-over-I2C descriptors.
- PCI, USB, storage, and CPU details and the kernel log.
- Firmware from the Windows driver store or a Linux firmware directory.

Internal disks are set read-only and mounted read-only. BitLocker volumes
cannot be read, so on an encrypted laptop use `COLLECT-WINDOWS.cmd` for
firmware. Coprocessor drivers load last, after a first snapshot is saved,
using any firmware just copied. The native display driver stays off so the
firmware framebuffer survives; `--display` loads it to read EDID.
`--i2c-scan` probes every I2C address.

This path has been exercised only in QEMU. If the laptop hangs in Linux, hold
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
their original names. `capture-share.zip` leaves out firmware binaries.

Pins, I2C and SPI addresses, interrupts, and HID descriptor registers are
extracted from ACPI without executing it. Alternatives for optional parts all
appear, and values computed at run time are missing or marked with `?`.
Qualcomm ACPI GPIO numbers do not always equal SoC pin numbers. Passing the
board's device tree adds its pin assignments and lists required firmware.

### Manual use

```sh
make uefi-probe                         # .build/uefi/esp/
make uefi-image UEFI_DTB=board.dtb      # .build/uefi/swiftos-probe.img
make uefi-smoke                         # boot it under EDK2 in QEMU
make live-capture-smoke                 # boot the live system in QEMU
make inventory
.build/swiftos-inventory /path/to/RUN001
.build/swiftos-inventory board.dtb
```

## What the first report should settle

- `cpu.el`: whether firmware enters at EL1 or EL2. Glymur can run a kernel at
  EL2.
- `memory.kernel_slot` and the `memmap` lines: where a kernel can be placed.
- `display`: whether GOP leaves a linear framebuffer.
- `soc` and `cpu.version`: whether the SMBIOS processor string identifies the
  part.
- `security.entropy_sources` and `acpi.tpm_start_method`.

## Remaining work to boot the kernel

1. **Loader.** Extend the probe into a loader that places the kernel, builds a
   handoff record, and calls `ExitBootServices`. `Boot.S` and `Kernel/linker.ld`
   assume a fixed load address, so the kernel needs relocation or a fixed
   virtual mapping.
2. **Early console.** `Platform.discover` requires a PL011. Add a framebuffer
   console, since laptops expose no usable UART.
3. **Memory.** Feed the UEFI memory map to the allocator and keep `no-map` and
   reserved ranges out of every mapping, including the bootstrap map. The
   256-entry range map and 16-entry MMIO set need review against a real map.
4. **Platform discovery.** Accept ACPI or a supplied device tree, `arm,psci-1.0`
   without the `arm,psci-0.2` alias, and GICv3 extended SPIs. Raise the
   four-CPU limit.
5. **SoC resources.** Implement RPMh clocks, regulators, and power domains,
   GCC, TLMM, and the SMMU behind the driver core contracts.
6. **Peripherals.** GENI I2C and HID over I2C for input, PCIe and NVMe for
   storage, xHCI for USB.
7. **Firmware-backed devices.** SCM-authenticated DSP boot for battery and
   USB-C, then Wi-Fi and Adreno. Each needs vendor firmware.

Until step 6, keep the internal NVMe drive untouched.
