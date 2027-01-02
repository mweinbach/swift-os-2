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
| D | `disk` | Hand over to the [installed system](#installed-system), when the drive forwards to one |
| A, B | `a`, `b` | Start the payload in that slot |
| F | `setup` | Open firmware setup, when firmware supports it |
| R, S, X | `reboot`, `shutdown`, `exit` | Restart, power off, return to firmware |

`--default TARGET` and `--menu-timeout SECONDS` set what starts on its own.
`--default payload` follows whichever slot is confirmed. Without `--live`,
`--menu` or `--payload FILE` turns the menu on.

## Payloads and slots

Slots A and B are folders under `SWIFTOS/BOOT` on the boot volume. Internal
disks are written only by [`install`](#installed-system) and inside an
installed system. Each file is checked against the SHA-256 in `SLOT.CFG`
before it starts. That catches corruption and does not prove who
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
the link back soonest after a failure. An [installed system](#installed-system)
needs neither.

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
| `--cmd COMMAND` | Run a command on the kernel console before the kernel finishes. Repeatable, and needs `start=link` |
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
maps free RAM, starts the GIC and timer, starts the other CPUs, discovers
devices, starts any drivers named in `start=`, and runs one EL0 thread.
Interrupts need a GICv3 and a generic timer in the device tree. Before
leaving, the kernel powers the other CPUs off and restores the GIC. If a CPU
will not stop, it resets the machine. The rest of the kernel does not run on
this path.

| Kernel option | Meaning |
| --- | --- |
| `hold=SECONDS\|forever` | Time before leaving (default 10) |
| `exit=auto\|link\|reset\|off` | Where to go. `auto` picks `link` when available, else `reset` |
| `fault` | Raise an exception on purpose |
| `id=TOKEN` | Echoed as `SWIFTOS:ID=` |
| `stage=early\|memory\|irq\|smp\|devices\|user` | Last stage to run (default `user`). `early` skips the watchdog too |
| `devices` | Log every discovered device in startup order |
| `probe=none\|read\|query\|bridge` | Hardware the device stage touches. `read` only looks at shared tables, sensors, and switches. `query` (default) also asks the CPU control firmware and the secure world, including read-only TPM commands. `bridge` additionally opens shared-memory bridges for the TPM, which the tested laptop does not need |
| `watchdog=SECONDS\|off` | Seconds before the watchdog interrupt (default 10). The reset follows later, within the 32 second range |
| `hang=bark\|bite` | Hang on purpose after the last stage |
| `timer=phys\|virt` | Timer to use (default `phys`, falling back to `virt`) |
| `cpus=N` | Start at most N CPUs |
| `start=NAME,...\|all` | Drivers to start after discovery. See below |
| `stay=SECONDS\|forever` | How long to keep those drivers running (default 0, or 20 with `link`). `forever` opens a prompt on the screen |
| `epoch=SECONDS` | Time since 1970 for file timestamps. `test` adds it when `fs` starts |
| `root=`, `control=`, `boot=`, `trial` | Added by the loader of an installed system |

### Drivers

Drivers start in this order, whatever order `start=` lists them in. Each
brings up the clocks, rails, IOMMU, and coprocessor link it needs.

| Name | What it does |
| --- | --- |
| `clocks` | Lists power domains firmware left on. Only when named |
| `smmu` | Reads the state firmware left in each SMMU |
| `battery` | Reads the battery and USB-C port state from the SoCCP |
| `link` | Opens the kernel's own USB console |
| `pmic` | Reads PMIC identities, the RTC, the power key, and thermal alarms |
| `display` | Adopts the screen firmware lit |
| `modeset` | Turns the screen off and sets it up again. Only when named |
| `input` | Starts the keyboard, touchpad, and touchscreen |
| `ec` | Reads temperatures and fan speed from the embedded controller |
| `disk` | Opens the internal disk of an installed system. Starts by itself there, along with `fs` |
| `pcie` | Enumerates PCIe. On the Yoga it trains only the Wi-Fi link |
| `usb` | Enumerates USB devices and lists files on a FAT32 drive, read-only |
| `fs` | Starts `usb` too, mounts file systems, and tests the writable ones. `input` and `ec` then start after it |
| `wifi` | Boots the radio, scans, and joins the network named in `swiftos/wifi` or `/data/wifi` |
| `gpu` | Boots the engine, runs a self-test and the [Vulkan checks](vulkan.md), and keeps it available. Also starts `display` |
| `bt` | Boots the radio and scans |
| `camera` | Captures frames from the camera block's test pattern generator |
| `audio` | Boots the ADSP, measures the microphones, and plays a 1 kHz tone while listening for it |
| `npu` | Boots the CDSP and runs a self-test |

Extra names in the same list change how drivers behave:

| Name | Effect |
| --- | --- |
| `trace` | Send the log over `link` while drivers start |
| `link0`, `link1`, `link2` | Choose the console port |
| `flip`, `dim` | With `display`, swap framebuffers or halve the backlight briefly |
| `nvme` | With `pcie`, train the internal drive's link and read it |
| `usb2`, `usbflip` | Keep USB hosts at USB 2, or reverse the USB 3 orientation |
| `fsro` | With `fs`, keep `/data` read-only |
| `pair`, `slowbt` | Pair with the strongest Bluetooth input device found, or use 115200 baud |
| `sensor`, `sensorbars` | With `camera`, also capture from the image sensor, optionally with its test pattern |
| `camlite`, `camhold` | Use a lite capture path, or hold one buffer address |
| `gpushared`, `gpunopriv`, `noacd` | Share one GPU address space, drop privilege checks, or skip adaptive clocking |
| `demo`, `novulkan` | With `gpu`, play the Vulkan demo at startup, or skip Vulkan |
| `npucpu`, `builtinshell`, `reffw` | Run the neural test on the CPU only, allow the DSP's built-in shell, or use reference DSP firmware |
| `dspmaps` | With `trace`, log every DSP memory mapping |
| `allclocks`, `noclocks`, `noread`, `bypass` | List every running clock, leave clocks and rails as firmware set them, skip RPMh read-back, or bypass the IOMMU |

Drivers that change hardware in ways the next kernel should not inherit make
the kernel log `SWIFTOS:RESET_NEEDED`. `test` then restarts the machine
through firmware before it returns.

A fault or watchdog bark while drivers are active leaves them running. The
kernel offers its log on the console for up to 30 seconds and then resets
the machine, provided the host collected the log or a driver had already
asked for a reset. Otherwise it still hands the log to the live system. An
earlier build always did that, and on the Yoga a fault with the ADSP running
left the machine unresponsive. A deliberate panic in the same situation now
brings the link back through firmware.

### Kernel console

`start=link` turns one USB-C port into a CDC serial device named
`SwiftOS Link`, which appears as `/dev/cu.usbmodemSWKERN*` on macOS. The
kernel picks a port where a computer is attached and prefers one without
power delivery, since a charger looks similar. The link runs at USB 2 speed.

`test` reads the log from this console and tells the kernel to finish. With
`trace`, the log arrives while drivers start, so it survives a reset that
would otherwise lose it. The copy is saved as `console.log`, and `test`
fails when a trace ends before every driver has started.
`python3 tools/swiftos_link.py console [COMMAND]` talks to the console
directly. Commands are `hello`, `log`, `follow`, `status`, `done`, `reset`,
and `off`, plus `gpu`, `net`, `ping ADDR`, and `dns NAME` once Wi-Fi has joined,
and the file commands below. Replies start with a line `SWK1 LENGTH`. A
command sent as `+LENGTH COMMAND` is followed by that many raw bytes, up to
1 MiB.

`test --cmd COMMAND` runs commands in order after every driver has started.
The transcript goes to `commands.log`, and a failed command fails the run.
Without `stay=`, the kernel then waits up to ten minutes.

Starting the next kernel still goes through the live Linux system.

### Firmware archive

Vendor firmware reaches the kernel as a ustar archive passed with `--initrd`.
Names follow the layout of `/lib/firmware`.

```sh
tools/hexagon/build.sh
python3 tools/pack_firmware.py -o fw.tar --root /path/to/firmware \
    ath12k/WCN7850/hw2.0 qca qcom/gen80100_gmu.bin qcom/gen80100_sqe.fw \
    qcom/gen80100_aqe.fw qcom/glymur \
    --add qcom/glymur/cdsp/libswiftos_neural_skel.so=.build/hexagon/libswiftos_neural_skel.so
python3 tools/swiftos_link.py test --initrd fw.tar --args 'start=link,wifi,npu stay=5'
```

The NPU also needs `qcom/glymur/cdsp/fastrpc_shell_unsigned_3`. To join a
Wi-Fi network, add a file named `swiftos/wifi` with the SSID on the first
line and the passphrase on the second. The kernel then takes a DHCP lease,
pings the router, resolves `example.com`, and pings `1.1.1.1`. It answers
pings while it keeps running. The archive holds that passphrase in plain
text, and `test` leaves a copy of the archive in the drive's boot slot.

### Files

`start=fs` mounts these volumes:

| Path | Contents | Access |
| --- | --- | --- |
| `/boot` | The firmware archive | Read-only |
| `/tmp` | 32 MiB of memory, emptied at each boot | Read-write |
| `/usb` | The first FAT volume on a USB drive | Read-only |
| `/data` | The FAT volume inside `SWIFTOS/DATA.IMG` on that drive, or the data partition of an installed system | Read-write |
| `/system` | The EFI system partition of an installed system | Read-only |

The kernel never changes the drive's own allocation table or directories.
Create the container once on the host and copy it to the drive:

```sh
python3 tools/make_volume.py DATA.IMG --size 256M --from ./seed
python3 tools/swiftos_link.py upload DATA.IMG
python3 tools/swiftos_link.py sh 'mv /mnt/drive/SWIFTOS/FILES/DATA.IMG /mnt/drive/SWIFTOS/ && sync'
python3 tools/swiftos_link.py test --args 'start=link,fs' \
    --cmd 'store /data/hello.txt hello from the Mac' --cmd 'ls /data'
```

Before writing, the kernel checks that the container's cluster chain matches
its size, that both copies of the table agree on it, and that no other file
on the drive uses those clusters. If that last check cannot cover the whole
drive, or the inner volume was not cleanly closed, `/data` mounts read-only.
Repair such a container on the host with `fsck_msdos` or `fsck.fat`. A stale
dirty mark on the drive itself is logged and otherwise ignored.

Each boot runs a self-test in a scratch directory on `/tmp` and `/data`,
increments `/data/boots`, and saves its log as `/data/boot.log` on the way
out. Drivers look for firmware in the archive, then `/data/firmware`, then
`/usb/SWIFTOS/FIRMWARE`, with the same layout as the archive. `/data/wifi`
takes the place of `swiftos/wifi`. A file named `swiftos/fs` in the archive
holds file commands to run at boot, one per line.

On the console, `ls`, `cd`, `pwd`, `stat`, `cat`, `sum` (SHA-256), `df`,
`mkdir`, `rm`, `mv`, `truncate`, and `sync` work as expected. `upload LOCAL
REMOTE` and `download REMOTE LOCAL` copy files in chunks and compare hashes,
and `store REMOTE TEXT` writes one line. Programs can send `fsx COMMAND` to
get an `ok LENGTH` line ahead of each successful reply. The raw commands are
listed in `Modules/DriverCore/Classes/VolumeConsole.swift`.

## Installed system

`install` puts SwiftOS on the target's internal NVMe disk, so the USB drive
is needed only once. **Installing erases everything on that disk.**

```sh
python3 tools/swiftos_link.py install                    # show the plan only
python3 tools/swiftos_link.py install --erase SERIAL     # erase and install
python3 tools/swiftos_link.py update                     # build, try, keep
python3 tools/swiftos_link.py system                     # what is running
python3 tools/swiftos_link.py data put notes.txt         # copy into /data
```

Start from the link on a USB drive prepared with `--live`. Without `--erase`
the command prints the current and proposed layouts and changes nothing on
the internal disk.

### Layout

| Partition | Size | Contents |
| --- | --- | --- |
| EFI system | Kept, or 512 MiB | Loader, both kernel slots, the live system, and the link key |
| SwiftOS control | 4 MiB | Two copies of the boot health record |
| SwiftOS data | 32 GiB (`--data-size`) | FAT32 volume mounted at `/data` |
| SwiftOS reserve | The rest | Left empty for later use |

An existing EFI system partition keeps its position, size, and identity, and
its FAT32 volume when that looks sound. Its files are replaced. The loader
goes to `EFI/BOOT/BOOTAA64.EFI` and to `EFI/Microsoft/Boot/bootmgfw.efi`, so
a firmware boot entry left by Windows still finds it. No firmware settings
or boot entries are changed. Secure Boot has to be off.

The installer accepts NVMe disks with 512-byte sectors and a standard GPT,
or a blank disk. It refuses a damaged or unusual table, a hybrid MBR, more
than one EFI system partition or one under 200 MiB, unknown partitions
marked as required by the platform, a battery below 30% without a charger,
and a disk that already holds SwiftOS unless `--reinstall` is given.

### What installing does

1. Saves the partition table and each unencrypted partition up to 4 GiB in
   `~/.local/share/swiftos/backups/`, and compares each copy with a hash
   computed on the target. Encrypted and larger partitions are skipped.
   `--backup DIR` and `--no-backup` change this.
2. Sends the whole installation to the live system, which checks the disk's
   serial number, the partition table it was planned against, and every
   file before the first write. The writes then finish without the host.
3. Writes the backup GPT first, then the primary, formats the new
   partitions, and copies the files. Everything is read back and compared.
4. Sets the USB drive to hand over to the installed loader, restarts into
   the installed link, and tries slot A as `update` does.

Files in the drive's `SWIFTOS/DATA.IMG` are carried into `/data` unless
`--no-carry` is given. `--from DIR` adds files and `--firmware DIR` fills
`/data/firmware`. `--no-start` stops once the disk is written. If the write
is interrupted, boot from the USB drive and run `install` again with
`--reinstall`.

While the USB drive stays plugged in, its menu hands over to the installed
system after two seconds. Press L there to use the drive's own link, where
`disk forward off` restores the drive's earlier menu. Keep the drive as a
way back in.

### Updating

`update` builds the kernel and loader, restarts a running kernel into the
link, writes the spare slot, and starts it once. The slot is confirmed only
when the kernel mounted `/data` read-write, passed its self-test, recorded a
healthy start, finished starting every driver, and answered on its USB
console. The confirmed kernel is then started. Otherwise the previous slot
stays confirmed and the machine waits in the link. A driver other than the
disk that fails to start is reported and does not fail the trial.

| Option | Meaning |
| --- | --- |
| `--args TEXT` | Kernel options. `update` reuses the current ones, and `install` uses `start=link,input,ec,wifi stay=forever` |
| `--cmd COMMAND` | Console command that must succeed during the trial. Repeatable |
| `--dtb FILE`, `--initrd FILE` | Pass a device tree or initrd. `update` keeps the current tree |
| `--no-confirm` | Try the kernel and leave it unconfirmed |
| `--stay-in-link` | Confirm without starting the kernel |
| `--no-console` | Judge from the saved log when the kernel has no USB console |
| `--no-build`, `--keep-loader`, `--limit`, `-o` | As for `test` |

Logs and a screenshot go to `.build/runs/`. A new loader replaces its two
copies one at a time, so one intact copy remains. `test` works as before and
also leaves a running kernel by itself. On an installed system the test
kernel mounts `/data` too, and the spare slot is overwritten.

### Everyday use

| Command | Action |
| --- | --- |
| `system` | State of the running kernel, or of the slots from the link |
| `system start`, `system link` | Move between the kernel and the link |
| `system restart`, `system off`, `system log` | Restart, power off, show the kernel log |
| `data ls [PATH]`, `data df` | List `/data` or show free space |
| `data get PATH [LOCAL]`, `data put LOCAL [PATH]` | Copy a file, or send a whole directory |
| `data mkdir PATH`, `data rm PATH`, `data mv FROM TO` | Change files |

`data` goes through the running kernel when its console is present and
through the link otherwise. Paths are relative to `/data`. With `--host`,
`--serial`, or `SWIFTOS_LINK` set, these commands and `test` ignore any
kernel console attached to this computer, since it may belong to another
machine.

With `stay=forever` the kernel keeps running and shows a prompt on the
built-in screen. `help` lists its commands: `info`, `disk`, `battery`,
`date`, `log`, `gpu`, the network and file commands, `clear`, `reboot`, `poweroff`,
and `link`. The USB console takes `info`, `disk`, `battery`, `date`, `gpu`, and
`link` as well, plus `screen [gpu] FILE.png` and `type TEXT`, which enters a line
at the local prompt. There, `done` and `link` both restart into the link.
If no computer was attached at boot, the kernel opens the console when one
is plugged in.

The clock comes from the host at each `update` or `system start` and is
carried across restarts by the hardware counter. `date` sets it by hand.

### Boot guard

Before each start the loader arms `SWIFTOS/BOOT/GUARD.CFG` and appends
`root=GUID control=GUID boot=N` to the command line. The kernel answers in
the control partition with `up`, `link`, or `failed` for that number. On the
next boot, a missing or failed answer starts the link. A kernel that hangs
therefore leads to the link after one forced restart, and the boot after
that tries the kernel again. A fault after a healthy start is recorded as
failed when the kernel still can.

An unconfirmed slot also gets `trial` and always returns to the link. The
kernel ends the trial itself after 30 seconds without a USB host, 90 seconds
without a command, or five minutes of silence after one. A trial that fails
before `/data` is mounted leaves no log. `test` is the better place to
debug such a kernel.

### Write protection

The loader only reads raw blocks. The kernel opens the disk read-only and
checks both copies of the GPT and the types and identities of the
partitions. Only then does it allow writes, and only inside the data and
control partitions. `/system` is read-only, so a kernel cannot damage its
own loader or slots. The live system keeps the other partitions locked and
opens the data or control partition only for the length of one command.
`capture` and `fastboot` are off there, and the ten newest link logs are
kept.

After a power cut, `/data` mounts read-write if its two allocation tables
agree. Otherwise the kernel gives up and the link starts. FAT has no
journal, so files written just before may be lost.

### Limits

The kernel's USB console has no authentication. Anyone who can attach a
computer to the running system can read and change `/data`, including the
Wi-Fi passphrase stored there in plain text. The link key sits on the
system partition, where anyone with the machine can read it. `/data` is
FAT32, with no owners or permissions and a 4 GiB limit per file. The kernel
finds internal storage only on the Yoga Slim 7x (83QR) and in QEMU.

### What has run on hardware

On the same Yoga, `install` replaced Windows on the 1 TB SanDisk SN5100S
and confirmed slot A. The installed kernel started with the USB console,
disk, files, input, embedded controller, and Wi-Fi, taking firmware and
credentials from `/data`. A 3 MB file survived restarts and read back the
same through the kernel and through the link, and `fsck_msdos` found `/data`
clean. A restart took about 25 seconds. `test` left the running kernel and
returned in about 90 seconds. An `update` with a kernel that faulted on
purpose was rejected and left slot A confirmed, and a following good
`update` confirmed slot B.

In those runs the USB drive was still attached and handed over to the
installed loader. With the drive removed, the firmware started the internal
disk by itself: `system restart` brought the kernel back healthy in about
25 seconds, `system link` reached the installed link, which saw no other
disk, and `system start` returned to the kernel. Those were warm restarts.
Replacing an installed loader has been seen only in QEMU. Typing on the
built-in keyboard at the prompt, plugging in the console cable after boot,
and recovery from a power cut are unconfirmed.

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
make boot-core-host-test bringup-host-test install-host-test capture-tool-test
make bootloader-smoke bringup-smoke install-smoke
make link-smoke installer-smoke   # need the downloaded kernel
```
