#!/bin/sh
# PID 1 of the live capture system. Loads drivers, finds the drive it was
# booted from, and saves hardware data there. Every other disk is marked
# read-only and is only ever mounted read-only.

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
log=/tmp/live.log
: > "$log"
say() { echo "swiftos: $*"; echo "$*" >> "$log"; }
stage() { say "$1"; [ -n "$dest" ] && { echo "$1" > "$dest/STATUS.TXT"; cp "$log" "$dest/live.log"; sync; }; return 0; }

finish() {
    sync
    [ -n "$dest" ] && umount /mnt/drive
    say "$1"
    sleep "${2:-8}"
    poweroff -f
    while :; do sleep 3600; done
}

load() {
    while read -r m; do
        insmod "/lib/modules/$m.ko" 2>> /tmp/insmod.log
    done < "$1"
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
        [ "$n" = "$drive_disk" ] && continue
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

# Dual-role USB-C controllers start in device mode until the USB-C manager
# reports a connection. Without that manager, ask for host mode directly.
force_host() {
    for r in /sys/class/usb_role/*/role; do
        [ -w "$r" ] && [ "$(cat "$r")" != host ] && { say "switching ${r%/role} to host"; echo host > "$r"; }
    done
}

say "live capture starting on $(uname -r)"
mkdir -p /mnt/drive /mnt/disk
say "loading drivers"
load /etc/modules.early

late_loaded=0
if ! wait_drive 10; then
    say "drive not visible yet; starting coprocessors"
    load /etc/modules.late
    late_loaded=1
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

base=/mnt/drive/SWIFTOS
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

find /sys/firmware/devicetree/base -name firmware-name 2>/dev/null | while read -r f; do tr '\0' '\n' < "$f"; done | sort -u > /tmp/wanted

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

# Offer the copied firmware to the kernel under the names the tree asks for.
while read -r w; do
    f=$(find "$dest/firmware" -type f -iname "${w##*/}" 2>/dev/null | head -n 1)
    [ -n "$f" ] || continue
    mkdir -p "/lib/firmware/$(dirname "$w")"
    ln -sf "$f" "/lib/firmware/$w"
done < /tmp/wanted

if [ "$late_loaded" = 0 ] && [ -s /etc/modules.late ]; then
    stage "starting coprocessors and display"
    # Keep the first snapshot in case this stage hangs.
    mkdir -p "$dest/early"
    cp "$dest/dmesg.txt" "$dest/early/" 2>/dev/null
    [ -d "$dest/pins" ] && cp -r "$dest/pins" "$dest/early/"
    sync
    load /etc/modules.late
    sleep 6
    stage "collecting again"
    collect
fi

stage complete
count=$(find "$dest" -type f | wc -l)
finish "done: $count files saved to SWIFTOS/${dest##*/}. Powering off."
