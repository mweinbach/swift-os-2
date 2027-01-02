#!/bin/sh
# PID 1 of the live capture system. Loads drivers, finds the drive it was
# booted from, and saves hardware data there. Every other disk is marked
# read-only and is only ever mounted read-only. On an installed system only
# its own boot partition stays writable.

/bin/busybox mkdir -p /bin /sbin
/bin/busybox --install -s /bin
export PATH=/bin:/sbin HOME=/tmp
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev 2>/dev/null
mount -t tmpfs tmp /tmp
mount -t debugfs debugfs /sys/kernel/debug
exec </dev/console >/dev/console 2>&1

opt() { tr ' ' '\n' < /proc/cmdline | sed -n "s/^swiftos\.$1=//p" | head -n 1; }
id=$(opt id)
run=$(opt run)
mode=$(opt mode)
returned=$(opt returned)
log=/tmp/live.log
: > "$log"
say() { echo "swiftos: $*"; echo "$*" >> "$log"; }
stage() { say "$1"; [ -n "$dest" ] && { echo "$1" > "$dest/STATUS.TXT"; cp "$log" "$dest/live.log"; sync; }; return 0; }

finish() {
    sync
    [ -n "$mounted" ] && umount /mnt/drive
    say "$1"
    sleep "${2:-8}"
    # After a kernel test, a restart through firmware is the way back.
    [ -n "$returned" ] && [ -z "$closed" ] && reboot -f
    poweroff -f
    while :; do sleep 3600; done
}

load() {
    while read -r m; do
        read -r t _ < /proc/uptime
        if insmod "/lib/modules/$m.ko" 2>> /tmp/insmod.log; then r=ok; else r=failed; fi
        echo "$t $m $r" >> /tmp/probe-order.txt
        case "$m" in spmi|qrtr|qcom_glink|qcom_aoss|smp2p|typec_ucsi|i2c_qcom_geni|spi_geni_qcom)
            sh /etc/collect.sh --trace more ;;
        esac
    done < "$1"
    sh /etc/collect.sh --trace more
}

# Whole disk that holds a block device.
disk_of() {
    p=$(readlink -f "/sys/class/block/$1")
    [ -e "$p/partition" ] && p=${p%/*}
    echo "${p##*/}"
}

lock_others() {
    for b in /sys/block/*; do
        n=${b##*/}
        case "$n" in loop*|ram*|zram*) continue ;; esac
        if [ "$n" = "$drive_disk" ]; then
            # A locked disk locks its partitions too, so lock them one by one.
            [ -n "$installed" ] && for part in "$b/$n"*; do
                [ -e "$part/partition" ] && [ "${part##*/}" != "$drive" ] && blockdev --setro "/dev/${part##*/}" 2>/dev/null
            done
            continue
        fi
        blockdev --setro "/dev/$n" 2>/dev/null
        for part in "$b/$n"*; do [ -e "$part/partition" ] && blockdev --setro "/dev/${part##*/}" 2>/dev/null; done
    done
}

find_drive() {
    for b in /sys/class/block/*; do
        n=${b##*/}
        case "$n" in loop*|ram*|zram*) continue ;; esac
        # Only FAT boot sectors end in 55 aa.
        [ "$(dd if="/dev/$n" bs=512 count=1 2>/dev/null | od -An -tx1 -j510 | tr -d ' ')" = 55aa ] || continue
        mount -t vfat -o ro "/dev/$n" /mnt/drive 2>/dev/null || continue
        if [ -n "$id" ] && grep -q "swiftos.id=$id" /mnt/drive/SWIFTOS/LIVE/BOOT.CFG 2>/dev/null; then
            installed=
            grep -q '^installed' /mnt/drive/SWIFTOS/BOOT/MENU.CFG 2>/dev/null && installed=1
            umount /mnt/drive
            drive=$n
            drive_disk=$(disk_of "$n")
            return 0
        fi
        umount /mnt/drive
    done
    return 1
}

wait_drive() {
    i=0
    while [ $i -lt "$1" ]; do
        find_drive && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# USB-C connectors that a coprocessor manages.
managed=$(ls -d /sys/firmware/devicetree/base/pmic-glink/connector* 2>/dev/null | wc -l)

# Gives the USB-C manager time to bring up every port. Forcing a role while
# it starts races with it.
settle() {
    [ "$managed" -gt 0 ] && [ -z "$settled" ] || return 0
    settled=1
    i=0
    while [ $i -lt "$1" ]; do
        if [ "$(ls -d /sys/class/typec/port[0-9] 2>/dev/null | wc -l)" -ge "$managed" ]; then
            sleep 3
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    say "USB-C manager did not bring up all $managed ports"
    return 1
}

# Dual-role USB-C controllers start in device mode until the USB-C manager
# reports a connection. Without that manager, ask for host mode directly.
force_host() {
    for r in /sys/class/usb_role/*/role; do
        [ -w "$r" ] && [ "$(cat "$r")" != host ] && { say "switching ${r%/role} to host"; echo host > "$r"; }
    done
}

find /sys/firmware/devicetree/base -name firmware-name 2>/dev/null | while read -r f; do tr '\0' '\n' < "$f"; done | sort -u > /tmp/wanted

# Offer firmware to the kernel under the names the tree asks for. Files the
# owner placed in SWIFTOS/FIRMWARE win, then this capture, then older ones.
offer_firmware() {
    while read -r w; do
        [ -e "/lib/firmware/$w" ] && continue
        f=
        for src in "$base/FIRMWARE" ${dest:+"$dest/firmware"} "$base"/LINUX*/firmware "$base"/WIN*/firmware; do
            [ -d "$src" ] || continue
            f=$(find "$src" -type f \( -iname "${w##*/}" -o -iname "${w##*/}.zst" -o -iname "${w##*/}.xz" \) 2>/dev/null | head -n 1)
            [ -n "$f" ] && break
        done
        [ -n "$f" ] || continue
        mkdir -p "/lib/firmware/$(dirname "$w")"
        case "$f" in *.zst) w=$w.zst ;; *.xz) w=$w.xz ;; esac
        ln -sf "$f" "/lib/firmware/$w"
        [ -n "$dest" ] && echo "$w <- ${f#"$base"/}" >> "$dest/firmware-used.txt"
    done < /tmp/wanted
}

link_cfg() { v=$(sed -n "s/^$1[[:space:]][[:space:]]*//p" "$base/BOOT/LINK.CFG" 2>/dev/null | tr -d '\r' | head -n 1); echo "${v:-$2}"; }

# A folder for the logs of a boot that only serves the link.
link_folder() {
    n=1
    if [ -n "$installed" ]; then
        # The system partition is small, so only recent sessions are kept.
        ls -d "$base"/LINK[0-9]* 2>/dev/null | sed 's|.*/LINK||' | sort -n > /tmp/links
        last=$(tail -n 1 /tmp/links)
        [ -n "$last" ] && n=$(( $(echo "$last" | sed 's/^0*//') + 1 ))
        awk '{ a[NR] = $0 } END { for (i = 1; i <= NR - 9; i++) print a[i] }' /tmp/links | while read -r old; do rm -rf "$base/LINK$old"; done
    fi
    while [ -e "$base/LINK$(printf %03d "$n")" ]; do n=$((n + 1)); done
    d="$base/LINK$(printf %03d "$n")"
    mkdir -p "$d" || return 0
    echo "uefi_run: none" > "$d/SOURCE.TXT"
    echo complete > "$d/STATUS.TXT"
    readlink -f "/sys/class/block/$drive" > "$d/boot-drive.txt"
    cp /tmp/insmod.log "$d/insmod.log" 2>/dev/null
    if [ -e /swiftos-kernel.log ]; then
        tr -d '\0' < /swiftos-kernel.log > "$d/swiftos-kernel.log"
        gzip -c /swiftos-screen.pgm > "$d/swiftos-screen.pgm.gz"
        sync
    fi
    echo "$d"
}

# Serves the USB link. With a limit, gives up when nobody connects.
serve_link() {
    [ -x /bin/linkd ] && [ -r "$base/BOOT/LINK.KEY" ] || return 1
    limit=$1
    [ "$limit" = 0 ] && return 1
    if [ "$late_loaded" = 0 ]; then offer_firmware; load /etc/modules.late; late_loaded=1; sleep 3; lock_others; fi
    settle 20
    sh /etc/collect.sh --trace stop
    logs=${dest:-$(link_folder)}
    sh /etc/link-usb.sh setup "$drive" "$logs" || return 1
    sh /etc/link-usb.sh run &
    echo $! > /run/link/supervisor
    say "connect a USB-C cable to another computer, then run: python3 tools/swiftos_link.py info"
    [ "$limit" != forever ] && say "waiting $limit s for a connection"
    [ -n "$logs" ] && say "link log in SWIFTOS/${logs##*/}"
    idle=0
    tick=0
    saved=
    while [ ! -e /run/link/done ]; do
        sleep 1
        [ -e /run/link/leaving ] && { while :; do sleep 3600; done; }
        tick=$((tick + 1))
        if [ -n "$logs" ] && [ $((tick % 5)) = 2 ]; then
            size=$(wc -c < /run/link/log)
            # Also refresh the kernel log now and then during the first minutes.
            if [ "$size" != "$saved" ] || { [ $tick -lt 600 ] && [ $((tick % 30)) = 2 ]; }; then
                cp "$log" "$logs/live.log" 2>/dev/null
                sh /etc/link-usb.sh save
                saved=$size
            fi
        fi
        [ -e /run/link/seen ] && [ ! -e /tmp/reached ] && : > /tmp/reached
        [ "$limit" = forever ] && continue
        if [ -e /run/link/seen ]; then
            rm -f /run/link/seen; idle=0; limit=$(link_cfg idle 1800)
        elif [ -e /run/link/up ] && [ -z "$seen_up" ]; then
            seen_up=1; idle=0; [ "$limit" -lt 300 ] && limit=300
        fi
        idle=$((idle + 1))
        [ "$idle" -ge "$limit" ] && break
    done
    kill "$(cat /run/link/supervisor)" 2>/dev/null
    [ -n "$logs" ] && cp "$log" "$logs/live.log" 2>/dev/null
    sh /etc/link-usb.sh save
    sh /etc/link-usb.sh stop
    return 0
}

say "live ${mode:-capture} starting on $(uname -r)"
if [ -n "$returned" ]; then
    say "returned from a SwiftOS kernel"
    # Nobody reached this session, so try again through firmware.
    ( sleep 300; [ -e /tmp/reached ] || [ -e /run/link/leaving ] || { sync; reboot -f; } ) &
fi
mkdir -p /mnt/drive /mnt/disk
say "loading drivers"
sh /etc/collect.sh --trace start
load /etc/modules.early

late_loaded=0
# With managed USB-C ports the drive rarely appears before the coprocessors.
first=10
[ "$managed" -gt 0 ] && [ -s /etc/modules.late ] && first=3
if ! wait_drive $first; then
    say "drive not visible yet; starting coprocessors"
    load /etc/modules.late
    late_loaded=1
    settle 20
    if ! wait_drive 10; then
        force_host
        if ! wait_drive 15; then
            dmesg | tail -n 25
            cat /sys/kernel/debug/devices_deferred 2>/dev/null | head -n 15
            finish "could not find the capture drive; nothing was saved" 120
        fi
    fi
fi
lock_others
mount -t vfat -o rw,utf8 "/dev/$drive" /mnt/drive || finish "could not mount the capture drive" 60
mounted=1

base=/mnt/drive/SWIFTOS
if [ -n "$installed" ]; then
    mode=link
    g=$base/BOOT/GUARD.CFG
    # A kernel that jumped here directly has finished its run.
    if [ -n "$returned" ] && grep -q '^armed 1' "$g" 2>/dev/null; then
        { sed -n 's/^boot /boot /p' "$g"; echo "armed 0"; sed -n 's/^slot /slot /p' "$g"
          echo "test 0"; echo "last link"; } > /tmp/guard
        { cat /tmp/guard; printf "%$((127 - $(wc -c < /tmp/guard)))s\n" ""; } > "$g"
        sync
    fi
fi
if [ "$mode" = link ]; then
    serve_link forever || finish "the USB link is not set up on this drive" 60
    closed=1
    finish "link closed. Powering off." 2
fi
n=1
while [ -e "$base/LINUX$(printf %03d "$n")" ]; do n=$((n + 1)); done
dest="$base/LINUX$(printf %03d "$n")"
mkdir -p "$dest" || { dest=; umount /mnt/drive; finish "the capture drive is not writable" 60; }
echo "uefi_run: $run" > "$dest/SOURCE.TXT"
firmware=1
[ -e "$base/NOFW" ] && firmware=0
extra=
[ -n "$(opt i2cscan)" ] && extra=--i2c-scan

collect() {
    rm -rf /tmp/snap
    sh /etc/collect.sh --no-firmware --into /tmp/snap $extra >> "$log" 2>&1
    cp -r /tmp/snap/. "$dest/"
    cp /tmp/insmod.log "$dest/insmod.log" 2>/dev/null
    sync
}

stage "collecting"
sleep 2
collect

# ------------------------------------------------------------ firmware

# Case-insensitive lookup of a path below a directory.
ipath() {
    cur=$1; shift
    for part in "$@"; do
        cur=$(find "$cur" -mindepth 1 -maxdepth 1 -iname "$part" 2>/dev/null | head -n 1)
        [ -n "$cur" ] || return 1
    done
    echo "$cur"
}

budget=$(( $(df -k /mnt/drive | awk 'NR==2 {print $4}') * 1024 - 67108864 ))
[ "$budget" -gt 2147483648 ] && budget=2147483648

take() { # take ROOT FILE PREFIX
    rel=${2#"$1"/}
    size=$(stat -c %s "$2")
    if [ "$size" -gt "$budget" ]; then echo "skipped (no space) $rel" >> "$dest/firmware-notes.txt"; return; fi
    target="$dest/firmware/$3/$rel"
    mkdir -p "$(dirname "$target")"
    if cp "$2" "$target"; then budget=$((budget - size)); else echo "could not copy $rel" >> "$dest/firmware-notes.txt"; fi
}

from_windows() {
    store=$(ipath /mnt/disk Windows System32 DriverStore FileRepository) || return 1
    find "$store" -type f \( -iname '*.mbn' -o -iname '*.mdt' -o -iname '*.elf' -o -iname '*.jsn' \
        -o -iname '*.dtb' -o -iname '*.b[0-9][0-9]' \) | sed "s|^$store/||; s|/.*||" | sort -u > /tmp/pkgs
    ls "$store" | grep -iE '^(qc|athw)' >> /tmp/pkgs
    sort -u /tmp/pkgs | while read -r pkg; do
        find "$store/$pkg" -type f | grep -iE '\.(mbn|mdt|elf|jsn|dtb|dtbo|b[0-9][0-9]|bin|fw|tlv|img|dat|acdb|qwsp)$' > /tmp/files
        [ -s /tmp/files ] || continue
        find "$store/$pkg" -maxdepth 1 -type f -iname '*.inf' >> /tmp/files
        cat /tmp/files
    done > /tmp/take
    while read -r f; do take "$store" "$f" windows; done < /tmp/take
}

from_linux() {
    root=
    for c in "usr lib firmware" "lib firmware"; do root=$(ipath /mnt/disk $c) && break; done
    [ -n "$root" ] || return 1
    : > /tmp/take
    while read -r w; do
        for f in "$root/$w" "$root/$w".zst "$root/$w".xz; do [ -f "$f" ] && readlink -f "$f" >> /tmp/take; done
    done < /tmp/wanted
    sort -u /tmp/take > /tmp/take2
    while read -r f; do take "$root" "$f" linux; done < /tmp/take2
}

from_esp() {
    find /mnt/disk -type f \( -iname '*.mbn' -o -iname '*.mdt' -o -iname '*.elf' -o -iname '*.dtb' \) > /tmp/take
    while read -r f; do take /mnt/disk "$f" "esp-$1"; done < /tmp/take
}

if [ "$firmware" = 1 ]; then
    stage "copying firmware"
    lock_others
    for b in /sys/class/block/*; do
        n=${b##*/}
        case "$n" in loop*|ram*|zram*) continue ;; esac
        [ "$(disk_of "$n")" = "$drive_disk" ] && continue
        [ -e "$b/partition" ] || [ -z "$(ls -d "$b/$n"* 2>/dev/null)" ] || continue
        magic=$(dd if="/dev/$n" bs=16 count=1 2>/dev/null | tr -c 'A-Za-z0-9-' '.')
        note="$dest/firmware-notes.txt"
        case "$magic" in
        *FVE-FS*) echo "$n: encrypted with BitLocker; run COLLECT-WINDOWS.cmd from Windows instead" | tee -a "$note"; continue ;;
        LUKS*) echo "$n: encrypted with LUKS" >> "$note"; continue ;;
        esac
        type=$(blkid "/dev/$n" | sed -n 's/.* TYPE="\([^"]*\)".*/\1/p')
        case "$magic" in *NTFS*) type=ntfs ;; esac
        case "$type" in
        ntfs)
            if mount -t ntfs3 -o ro "/dev/$n" /mnt/disk 2>/dev/null || mount -t ntfs -o ro "/dev/$n" /mnt/disk 2>/dev/null; then
                from_windows && echo "$n: Windows driver store read" >> "$note"
            else echo "$n: could not mount NTFS" >> "$note"; continue; fi ;;
        ext4|ext3|ext2)
            mount -t ext4 -o ro,noload "/dev/$n" /mnt/disk 2>/dev/null || continue
            from_linux && echo "$n: Linux firmware directory read" >> "$note" ;;
        vfat)
            mount -t vfat -o ro "/dev/$n" /mnt/disk 2>/dev/null || continue
            from_esp "$n" ;;
        *) continue ;;
        esac
        umount /mnt/disk
    done
    if [ -d "$dest/firmware" ]; then
        (cd "$dest/firmware" && find . -type f -exec sha256sum {} +) > "$dest/firmware.sha256"
        say "copied $(wc -l < "$dest/firmware.sha256") firmware files"
    fi
fi

offer_firmware

if [ "$late_loaded" = 0 ] && [ -s /etc/modules.late ]; then
    stage "starting coprocessors and display"
    # Keep the first snapshot in case this stage hangs.
    mkdir -p "$dest/early"
    cp "$dest/dmesg.txt" "$dest/early/" 2>/dev/null
    [ -d "$dest/pins" ] && cp -r "$dest/pins" "$dest/early/"
    [ -d "$dest/usb-link" ] && cp -r "$dest/usb-link" "$dest/early/"
    sync
    load /etc/modules.late
    sleep 6
    settle 20
    stage "collecting again"
    sh /etc/collect.sh --trace stop
    collect
elif [ ! -s /tmp/trace.txt ]; then
    sh /etc/collect.sh --trace stop
    mkdir -p "$dest/soc"
    cp /tmp/trace.txt /tmp/probe-order.txt "$dest/soc/" 2>/dev/null
fi

stage complete
echo "$(readlink -f "/sys/class/block/$drive")" > "$dest/boot-drive.txt"
if [ -x /bin/linkd ] && [ "$(link_cfg regs on)" = on ]; then
    stage "reading USB glue registers"
    sh /etc/collect.sh --glue "$dest" >> "$log" 2>&1
    stage complete
fi
count=$(find "$dest" -type f | wc -l)
if [ -r "$base/BOOT/LINK.KEY" ] && [ "$(link_cfg wait 180)" != 0 ]; then
    say "$count files saved to SWIFTOS/${dest##*/}"
    sync
    serve_link "$(link_cfg wait 180)"
fi
finish "done: $count files saved to SWIFTOS/${dest##*/}. Powering off."
