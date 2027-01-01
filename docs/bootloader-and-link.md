# Bootloader and USB-C link

A capture drive prepared with `--live` also carries a bootloader and a USB-C
link. Together they let a development computer inspect a target machine, pull
captures, and install or start custom bootloaders and kernels without moving
the drive.

```sh
python3 tools/swiftos_capture.py prepare --live
```

On one Lenovo Yoga Slim 7x (83QR, BIOS TCCN35WW), the menu started the
capture and the live system found its drive on the front left port. A Mac
attached to the right port through a hub connected to the link at 10 Gb/s,
with the Yoga acting as the USB device. Status, logs, capture pulls, a fresh
capture, shell commands, and the serial port worked over that connection.
With the USB drive first in the firmware boot order, `run` and `test` started
raw, Linux, and SwiftOS payloads there unattended. Confirming a slot over the
link, ELF payloads, and fastboot have been exercised only in QEMU, which has
no dual-role USB controller.

At USB 3 speeds that connection kept resetting and recovering, usually in
under a second. Four consecutive 150-second runs on the same cable and hub
gave:

| Speed | Resets |
| --- | --- |
| 10 Gb/s | 34 |
| 480 Mb/s (USB 2) | 0 |
| 5 Gb/s | 8 |
| 10 Gb/s requested, 5 Gb/s negotiated | 6 |

The cause is unknown, and a direct cable was not tried. The link now drops to
USB 2 on its own when resets repeat. On the same laptop that switch worked
and was followed by six minutes without a reset. The handling of charge-only
ports below also worked there.

## Boot menu

The same EFI application that captures hardware data shows a menu when
`SWIFTOS/BOOT/MENU.CFG` exists.

| Key | Target | Action |
| --- | --- | --- |
| C | `capture` | Firmware capture, then live Linux capture |
| L | `link` | Start the USB link without capturing |
| P | `probe` | Firmware capture only |
| A, B | `a`, `b` | Start the payload in that slot |
| F | `setup` | Open firmware setup, when firmware supports it |
| R, S, X | `reboot`, `shutdown`, `exit` | Restart, power off, return to firmware |

`--default TARGET` and `--menu-timeout SECONDS` set what starts on its own.
`--default payload` follows whichever slot is confirmed. Without `--live`,
`--menu` or `--payload FILE` turns the menu on.

## Payloads and slots

Slots A and B are folders under `SWIFTOS/BOOT` on the USB drive. Nothing is
written to internal disks. Each file is checked against the SHA-256 in
`SLOT.CFG` before it starts. That catches corruption and does not prove who
built the image.

| Image | How it starts |
| --- | --- |
| AArch64 EFI application, including EFI-stub and zboot kernels | Through firmware, with the boot drive attached so it can read and write files there |
| AArch64 ELF executable | Placed at its physical addresses and entered after `ExitBootServices` |
| Arm64 Linux `Image` | Entered after `ExitBootServices` with a device tree holding the command line, initrd, and RAM |
| SwiftOS kernel (`make kernel-image`) | Relocated to free memory and entered after `ExitBootServices`. See [Kernel test loop](#kernel-test-loop) |
| Raw code (`--raw`) | Placed at `--load`, or anywhere 2 MiB aligned, and entered at `--entry` |

Options are `--name`, `--initrd`, `--dtb FILE|auto|none`, `--args`, `--load`,
`--entry`, `--mmu on|off`, and `--return link|reset`. `prepare` takes the
same options with a `--payload-` prefix. Linux and SwiftOS images default to
`--dtb auto`, which passes the device tree detected for the board.

```sh
python3 tools/swiftos_capture.py prepare --live --payload myloader.efi
python3 tools/swiftos_link.py drive /Volumes/USB install myloader.efi --slot b
python3 tools/swiftos_link.py drive /Volumes/USB once b
python3 tools/swiftos_link.py drive /Volumes/USB confirm b
python3 tools/swiftos_link.py drive /Volumes/USB default payload
```

Starting an unconfirmed slot with `once` or `boot` is a trial. The request is
cleared before the payload starts, so a payload that hangs is not started
again and the next boot returns to the default. `confirm` keeps the slot. The
link refuses to overwrite or erase the confirmed slot. If the drive already
held another boot loader, `prepare --replace-loader` keeps it as
`BOOTAA64.BAK` and in a slot.

### Native handoff

ELF, raw, and SwiftOS payloads are entered at the firmware's exception level with
interrupts masked and, unless `--mmu on`, with the MMU and data cache off.
x0 holds the device tree or zero. x1 holds a record of little-endian 64-bit
words:

| Offset | Field | Offset | Field |
| --- | --- | --- | --- |
| 0x00 | magic `SWBOOT01` | 0x68 | pixel format (0 RGBX, 1 BGRX) |
| 0x08 | record size | 0x70, 0x78 | initrd address, size |
| 0x10, 0x18 | UEFI memory map address, size | 0x80, 0x88 | command line address, length |
| 0x20 | descriptor size | 0x90, 0x98 | image base, size |
| 0x28 | ACPI RSDP | 0xa0 | exception level |
| 0x30 | device tree | 0xa8 | PSCI conduit (0 none, 1 SMC, 2 HVC) |
| 0x38 | SMBIOS entry point | 0xb0, 0xb8 | GIC distributor, redistributor |
| 0x40, 0x48 | framebuffer base, size | 0xc0 | UEFI system table |
| 0x50, 0x58, 0x60 | width, height, pixels per row | 0xc8 | flags (bit 0: MMU left on) |
| 0xd0, 0xd8 | arena base, size | 0xf0, 0xf8 | log buffer address, size |
| 0xe0, 0xe8 | next kernel entry, device tree | 0x100, 0x108 | screen buffer address, size |

The fields from 0xd0 on are zero except for SwiftOS kernels.

## Kernel test loop

```sh
python3 tools/swiftos_link.py test              # build, start, collect
python3 tools/swiftos_link.py test --hold 0 --args 'x=1'
python3 tools/swiftos_link.py test --fault      # check fault reporting
python3 tools/swiftos_link.py result screen -o screen.png
```

`make bringup-test BRINGUP_ARGS="--hold 0"` does the same. The USB drive must
be first in the firmware boot order, and `default link` in the menu brings
the link back soonest after a failure.

`test` builds the kernel and the loader, starts the kernel once from the
spare slot, waits for the link, prints the kernel log, and saves `kernel.log`
and a grayscale `screen.png` under `.build/runs/`. It exits nonzero when the
kernel faults, panics, or returns no log. On the Yoga a round took 24 seconds
with `--hold 0`.

| Option | Meaning |
| --- | --- |
| `--hold SECONDS` | Time the kernel keeps its screen up (default 5) |
| `--args TEXT` | More kernel options |
| `--fault` | Raise an exception and expect a fault report |
| `--dtb FILE`, `--initrd FILE` | Pass a device tree or initrd to the kernel |
| `--load ADDR` | Place the kernel at this 2 MiB aligned address |
| `--limit SECONDS` | How long to wait for the link (default 420) |
| `-o DIR` | Where to save the results |
| `--no-build`, `--keep-loader` | Skip building, or leave the drive's loader alone |

The first run, and any run after the loader or the live scripts change,
updates the drive over the link. It replaces `EFI/BOOT/BOOTAA64.EFI` only if
that file matches `SWIFTOS/CAPTURE.ID`, stores an uncompressed live kernel as
`SWIFTOS/LIVE/RETURN.IMG`, and appends current scripts to
`SWIFTOS/LIVE/INITRD.IMG`.

### How the log comes back

Memory on the Yoga does not survive a reset, so the kernel hands its output
on without one. With `return link` in `SLOT.CFG`, the loader also places the
live Linux kernel in memory and appends two empty files to its initramfs:
`swiftos-kernel.log` (64 KiB) and `swiftos-screen.pgm` (1 MiB). The SwiftOS
kernel writes into those buffers and, when it ends, restores the entry
exception level and jumps to Linux. Linux finds the files in its root
directory, serves them as `result`, and copies them into its `SWIFTOS/LINKnnn`
folder. This needs a device tree for the live system.

If the loader refuses the kernel, or the kernel resets early, the link starts
again through firmware and `test` reports that no log came back. If nobody
connects within five minutes after a run, the live system restarts through
firmware, and `test` looks for the saved copy on the drive.

When the device tree has a `qcom,kpss-wdt` watchdog, the kernel arms it. A
hang with interrupts on produces `SWIFTOS:FAULT watchdog` with the address
where the kernel was stuck, and the log comes back. A hang with interrupts
off resets the machine, and no log comes back. Without that watchdog, or
before it is armed, hold the power button. The next boot returns to the
default entry. To test both cases, pass `--args 'watchdog=2 hang=bark'` and
then `--args 'watchdog=2 hang=bite'`.

### Kernel image and options

`tools/elf_to_kernel.py` turns an ELF linked with `--emit-relocs` into a flat
image. A 4 KiB header holds a branch to `handoff_start`, the magic `SWKERN01`
at 0x08, the link address at 0x10, the memory span at 0x18, and the offset
and count of a fixup table at 0x20 and 0x28. Each 32-bit fixup is the offset
of a 64-bit address that the loader adjusts.

The loader reserves an arena of whole 2 MiB blocks for the image, the handoff
record, the memory map, the device tree, and the buffers. The kernel starts
with only that arena mapped.

The bring-up path in `Kernel/BringUp/` then arms the watchdog, seeds entropy,
maps free RAM, starts the GIC and timer, starts the other CPUs, and runs one
EL0 thread. Interrupts need a GICv3 and a generic timer in the device tree.
Before leaving, the kernel powers the other CPUs off and restores the GIC.
If a CPU will not stop, it resets the machine. The rest of the kernel does
not run on this path.

| Kernel option | Meaning |
| --- | --- |
| `hold=SECONDS\|forever` | Time before leaving (default 10) |
| `exit=auto\|link\|reset\|off` | Where to go. `auto` picks `link` when available, else `reset` |
| `fault` | Raise an exception on purpose |
| `id=TOKEN` | Echoed as `SWIFTOS:ID=` |
| `stage=early\|memory\|irq\|smp\|user` | Last stage to run (default `user`). `early` skips the watchdog too |
| `watchdog=SECONDS\|off` | Seconds before the watchdog interrupt (default 10). The reset follows later, within the 32 second range |
| `hang=bark\|bite` | Hang on purpose after the last stage |
| `timer=phys\|virt` | Timer to use (default `phys`, falling back to `virt`) |
| `cpus=N` | Start at most N CPUs |

## USB-C link

Press L in the menu, or connect a cable during the three minutes after a
capture (`--link-wait SECONDS`, 0 to skip). The link runs in the live Linux system,
because laptop firmware usually offers no USB device mode. A link started
with L stays up until it is told to stop.

The link works in either data role. As a USB device, the target appears as
"SwiftOS Link" (`1209:5a17`) with a serial port and a CDC-NCM network adapter.
As a USB host, it uses the NCM, ECM, EEM, or RNDIS adapter the other computer
offers, which is how recent Macs present themselves. The controller carrying
the boot drive is left alone. The target is at `10.83.87.1` and hands out an address by DHCP without
a default route. IPv6 link-local works too.

When the USB-C manager reports a cable, the port takes the data role that was
negotiated and holds it for 24 seconds. If nothing connects, it retries once
at USB 2 speed in the device role, asks the other end once to trade roles,
and then alternates. Ports without a reported cable alternate every 12
seconds. Taking the negotiated device role has worked on hardware. The
retries, role trades, and host role have been tested only against simulated
ports.

When the USB-C manager reports a partner that supplies power and offers no
data, such as a charger, the port is left alone and `ports` marks it
`charge-only`. It is checked again every 12 seconds and returns to normal
handling if data appears.

With `speed auto`, three resets of a USB 3 device link within three minutes
move it to USB 2 until the cable is unplugged. `ports` then shows
`capped=high-speed`. Resets are counted from the dwc3 driver's trace events,
so other controllers keep their speed. Set `speed high-speed` to start at
USB 2.

If the connection breaks, the client reconnects for up to 30 seconds and
repeats commands that are safe to repeat, such as transfers and status
queries. For any other command it reports that the command may have run.

On Glymur, prefer an ordinary USB-C data cable. Linux 7.4 lets the firmware
negotiate USB4 or Thunderbolt. Upstream commit b66da7456771 turns that off so
connected devices fall back to USB 3, and a direct Thunderbolt cable may
therefore behave worse with 7.4.

```sh
python3 tools/swiftos_link.py --wait 120 info
python3 tools/swiftos_link.py ports
python3 tools/swiftos_link.py role a600000.usb device
python3 tools/swiftos_link.py pull                  # copy and decode captures
python3 tools/swiftos_link.py capture               # take a new one
python3 tools/swiftos_link.py run myloader.efi      # start once
python3 tools/swiftos_link.py flash myloader.efi --boot
python3 tools/swiftos_link.py confirm a
python3 tools/swiftos_link.py peek 0xa60c120 4
python3 tools/swiftos_link.py read 0xa60c100 0x100 -o regs.bin
python3 tools/swiftos_link.py sh 'cat /proc/interrupts'
python3 tools/swiftos_link.py shell
python3 tools/swiftos_link.py help
```

`run` starts a Linux kernel directly through kexec when no custom device tree
is given. Anything else is written to a spare slot and started after a
restart. `boot` and `run` therefore need firmware to boot the USB drive again
on its own. Put the drive first in the boot order, or pick it from the
one-time menu at each restart.

`prepare` creates a key in `~/.config/swiftos/link.key` and copies it to
`SWIFTOS/BOOT/LINK.KEY`. The client proves it holds the key without sending
it. Traffic is not encrypted. Whoever holds the key has root in the live
system, so treat the drive accordingly. `swiftos_link.py drive DRIVE pair`
pairs a drive with another computer. `--no-link` leaves the link out.

### Settings

`SWIFTOS/BOOT/LINK.CFG` holds one `KEY VALUE` per line. Set them with
`prepare --link-cfg KEY=VALUE` or `swiftos_link.py drive DRIVE set KEY=VALUE`.

| Key | Default | Meaning |
| --- | --- | --- |
| `role` | `auto` | `auto`, `host`, or `device` |
| `port` | all | Use only the controller whose name contains this, such as `a600000` |
| `dwell` | 12 | Seconds an idle port keeps one role |
| `speed` | `auto` | Highest speed offered as a device. `auto` falls back to USB 2 after repeated resets; `high-speed`, `super-speed`, and `super-speed-plus` pin it |
| `wait` | 180 | Seconds to wait for a connection after a capture |
| `idle` | 1800 | Seconds without commands before a post-capture link closes. Does not apply to L |
| `net` | `usb` | `any` also serves wired interfaces |
| `fastboot` | `off` | Accept fastboot without the key |
| `poke` | `off` | Allow register writes |
| `regs` | `on` | Read three USB glue registers per controller during capture |

Files placed in `SWIFTOS/FIRMWARE` are offered to the kernel under the names
the device tree asks for. Firmware from earlier captures on the drive is
reused the same way.

### Logs

While the link runs, `link.log`, `link-ports.txt`, and `link-dmesg.txt` are
written to the drive every few seconds, so they survive a forced power off.
`link.log` records each role change, cable event, and USB-C status, with the
controller state after each failed attempt. After a capture the files go in
that capture's folder. A session started with L gets its own
`SWIFTOS/LINKnnn`, which `collect` and `pull` pick up.

### Fastboot

After `swiftos_link.py fastboot on`, stock fastboot works over TCP:

```sh
fastboot -s tcp:10.83.87.1 flash boot myloader.efi
fastboot -s tcp:10.83.87.1 oem boot a
```

Only the two slots exist as partitions. `oem status`, `oem ports`,
`oem role PORT ROLE`, `oem config 'KEY VALUE;...'`, and `oem boot TARGET` are
available. While enabled, anyone on the link can use it.

### Firmware serial link

`--serial-link` serves a subset of the protocol on the first UEFI serial port
while the menu waits. It can start an EFI payload without restarting. Connect
with `swiftos_link.py --serial /dev/cu.usbserial` at 115200 8N1. Leave it off unless a cable
reaches that port, since it detaches firmware's console from it.

### Protocol

TCP port 21335, USB serial, or UEFI serial. A request is
`SWL1 <length> <command> [arguments]\n` followed by `<length>` bytes. The
reply is `OK <length>\n` or `ERR <length>\n` followed by that many bytes.
`hello` returns `swiftos-link 1 <stage> <challenge>`, and `auth` takes the hex
SHA-256 of the key followed by the challenge. A UDP `SWL1?` to port 21336
finds machines.

## Bring-up data

Each decoded capture has `BRINGUP.md` and `bringup.json` with what a custom
bootloader or USB link needs:

- Entry exception level, PSCI conduit, GIC, timer, framebuffer, and the
  largest ranges free after `ExitBootServices`.
- Boot entries, boot order, and whether firmware offers a setup shortcut.
- Firmware USB hosts and their port state, USB function and Qualcomm USB
  configuration handles, serial ports, and the names of loaded firmware
  drivers (`firmware-drivers.csv`).
- IOMMU stream IDs from IORT, debug ports from DBG2, and USB devices in ACPI.
- From the device tree: each USB controller and PHY with registers,
  interrupts, clocks, resets, power domains, supplies, IOMMU streams, and the
  connector it leads to, plus reserved memory.
- From Linux, under `usb-link/` and `boot/`: role switches, device
  controllers, Type-C and power delivery state, dwc3 and xHCI registers, USB
  glue registers, IOMMU groups, coprocessors, and the controller that carried
  the boot drive.

Linux captures also get `SOC.md`, a survey of the whole SoC for kernel
planning. See [Snapdragon X2 bring-up](snapdragon-x2.md#soc-survey).

SMMU registers are not read during capture. `peek` can read them on request,
at the risk of a fault or a hang. On the Yoga, reading the register map of
the clock controller at `0x1fd5000` reset the machine at once.

## Tests

```sh
make boot-core-host-test bringup-host-test capture-tool-test
make bootloader-smoke bringup-smoke
make link-smoke        # needs the downloaded kernel
```
