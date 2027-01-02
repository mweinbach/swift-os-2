#!/bin/sh
# Commands of the USB link. linkd calls this as `link.sh COMMAND ARGS AFTER`
# after the peer has authenticated. The payload arrives on stdin and the
# reply leaves on stdout. Files are written on the boot drive. An internal
# disk is written only by `disk apply`, which must name its serial number and
# current partition table, and afterwards only inside the installation's own
# data and control partitions.

cmd=$1
args=$2
after=$3
R=/run/link
S=$R/stage
B=/mnt/drive/SWIFTOS
BOOT=$B/BOOT
set -f
set -- $args
set +f

fail() { echo "$*"; exit 1; }
later() { echo "$*" > "$after"; }
val() { cat "$1" 2>/dev/null; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
key() { sed -n "s/^$2[[:space:]][[:space:]]*//p" "$1" 2>/dev/null | tr -d '\r' | head -n 1; }
slotdir() { case "$1" in a) echo "$BOOT/A" ;; b) echo "$BOOT/B" ;; *) return 1 ;; esac; }
has() { d=$(slotdir "$1") && [ -s "$d/SLOT.CFG" ]; }
state() { v=$(key "$BOOT/STATE.CFG" "$1"); echo "${v:-none}"; }

save_state() { # active once trial failed
    { printf 'active %s\nonce %s\ntrial %s\nfailed %s\n' "$1" "$2" "$3" "$4" > "$R/state"
      n=$(wc -c < "$R/state")
      { cat "$R/state"; printf "%$((127 - n))s\n" ""; } > "$BOOT/STATE.CFG"; } || fail "could not save boot state"
    sync
}

# Resolves a path below SWIFTOS.
inside() {
    case "/$1/" in */../*) fail "path leaves SWIFTOS" ;; esac
    case "$1" in /*) fail "use a path relative to SWIFTOS" ;; esac
    echo "$B/$1"
}

magic() { dd if="$1" bs=1 skip="$2" count=4 2>/dev/null | od -An -tx1 | tr -d ' \n'; }

kind() {
    h=$(magic "$1" 0)
    case "$h" in
    7f454c46) echo elf; return ;;
    4d5a*)
        [ "$(magic "$1" 4)" = 7a696d67 ] && { echo zboot; return; }
        [ "$(magic "$1" 56)" = 41524d64 ] && echo linux || echo efi; return ;;
    esac
    [ "$(magic "$1" 56)" = 41524d64 ] && { echo linux; return; }
    [ "$(dd if="$1" bs=1 skip=8 count=8 2>/dev/null | tr -c 'A-Z0-9' .)" = SWKERN01 ] && echo swiftos || echo raw
}

available() {
    case "$1" in
    a|b) has "$1" ;;
    payload) has "$(state active)" ;;
    capture|probe) ! installed ;;
    disk) ! installed && [ -s "$BOOT/NEXT.CFG" ] ;;
    link|setup|reboot|shutdown|exit) true ;;
    *) false ;;
    esac
}

spare() { [ "$(state active)" = a ] && echo b || echo a; }

receive() { # receive FILE SHA256
    cat > "$1.part" || { rm -f "$1.part"; fail "could not store the upload"; }
    [ -s "$1.part" ] || { rm -f "$1.part"; fail "no payload"; }
    [ "$(sha "$1.part")" = "$(echo "$2" | tr 'A-F' 'a-f')" ] || { rm -f "$1.part"; fail "SHA-256 mismatch"; }
    mv "$1.part" "$1"
}

configure() {
    echo "$1" | tr ';' '\n' | sed 's/^ *//; /^$/d' > "$S/config.new"
    while read -r k v; do
        case "$k" in
        name|args) ;;
        tree) case "$v" in auto|none) ;; *) fail "tree is auto or none" ;; esac ;;
        mmu) case "$v" in on|off) ;; *) fail "mmu is on or off" ;; esac ;;
        return) case "$v" in link|reset) ;; *) fail "return is link or reset" ;; esac ;;
        load|entry) echo "$v" | grep -qE '^(0[xX][0-9a-fA-F]+|[0-9]+)$' || fail "$k needs a number" ;;
        *) fail "unknown setting $k" ;;
        esac
    done < "$S/config.new"
    mv "$S/config.new" "$S/config"
}

install() { # install SLOT
    [ -s "$S/image" ] || fail "stage an image first"
    d=$(slotdir "$1") || fail "usage: flash [a|b]"
    [ "$1" = "$(state active)" ] && fail "that slot is confirmed; flash the other one"
    need=$(du -k "$S" | cut -f1)
    free=$(df -k /mnt/drive | awk 'NR==2 {print $4}')
    [ -d "$d" ] && free=$((free + $(du -k "$d" | cut -f1)))
    [ "$need" -lt $((free - 4096)) ] || fail "not enough space on the drive"
    rm -f "$d/SLOT.CFG"; sync
    rm -rf "$d"; mkdir -p "$d" || fail "could not create the slot"
    : > "$R/slot"
    n=$(key "$S/config" name); [ -n "$n" ] && echo "name $n" >> "$R/slot"
    for pair in image:IMAGE.BIN initrd:INITRD.IMG dtb:BOARD.DTB; do
        f=${pair%%:*}; o=${pair#*:}
        [ -s "$S/$f" ] || continue
        cp "$S/$f" "$d/$o" || fail "could not write $o"
        sync
        echo 3 > /proc/sys/vm/drop_caches
        h=$(sha "$S/$f")
        [ "$(sha "$d/$o")" = "$h" ] || fail "$o did not read back correctly"
        echo "$f $o $h" >> "$R/slot"
    done
    grep -v '^name ' "$S/config" 2>/dev/null >> "$R/slot"
    cp "$R/slot" "$d/SLOT.CFG" || fail "could not write SLOT.CFG"
    sync
    failed=$(state failed); [ "$failed" = "$1" ] && failed=none
    save_state "$(state active)" "$(state once)" none "$failed"
    echo "installed $(kind "$S/image") image in slot $1"
}

boot_once() {
    available "$1" || fail "that target is not available"
    save_state "$(state active)" "$1" none "$(state failed)"
}

confirm() {
    has "$1" || fail "no such slot"
    failed=$(state failed); [ "$failed" = "$1" ] && failed=none
    rm -f "$(slotdir "$1")/TEMP"
    save_state "$1" "$(state once)" none "$failed"
}

start() {
    [ -s "$S/image" ] || fail "stage an image first"
    k=$(kind "$S/image")
    a=${1:-$(key "$S/config" args)}
    if { [ "$k" = linux ] || [ "$k" = zboot ]; } && [ ! -s "$S/dtb" ]; then
        i=-; [ -s "$S/initrd" ] && i=$S/initrd
        if linkd kexec "$S/image" "$i" "$a" 2> "$R/kexec.err"; then
            echo "starting $k kernel directly"
            later jump
            return
        fi
        cat "$R/kexec.err"
    fi
    [ -n "$1" ] && { grep -v '^args ' "$S/config" 2>/dev/null > "$S/c2"; echo "args $1" >> "$S/c2"; mv "$S/c2" "$S/config"; }
    s=$(spare)
    if has "$s" && [ ! -e "$(slotdir "$s")/TEMP" ] && ! installed; then
        fail "slot $s is in use; use 'flash $s' and 'boot $s' to replace it"
    fi
    install "$s"
    : > "$(slotdir "$s")/TEMP"
    boot_once "$s"
    if installed; then echo "restarting into slot $s"; else echo "restarting into slot $s; the firmware must boot this drive again"; fi
    later reboot
}

status() {
    echo "stage: linux"
    echo "kernel $(uname -r)"
    if [ -e /sys/class/dmi/id/product_name ]; then
        echo "machine $(val /sys/class/dmi/id/sys_vendor) $(val /sys/class/dmi/id/product_name) $(val /sys/class/dmi/id/product_version)"
    else
        echo "machine $(tr -d '\0' < /sys/firmware/devicetree/base/model 2>/dev/null)"
    fi
    echo "bios $(val /sys/class/dmi/id/bios_version)"
    echo "uptime $(cut -d. -f1 /proc/uptime)"
    echo "boot_id $(val /proc/sys/kernel/random/boot_id)"
    [ -e /swiftos-kernel.log ] && echo "returned yes"
    for k in active once trial failed; do echo "$k $(state $k)"; done
    echo "default $(key "$BOOT/MENU.CFG" default)"
    if installed; then
        echo "installed $(key "$BOOT/MENU.CFG" root)"
        echo "guard $(key "$BOOT/GUARD.CFG" boot) $(key "$BOOT/GUARD.CFG" slot) $(key "$BOOT/GUARD.CFG" last)"
    fi
    [ -s "$BOOT/NEXT.CFG" ] && echo "forwards $(val "$BOOT/NEXT.CFG")"
    for s in a b; do has $s && echo "$s $(key "$(slotdir $s)/SLOT.CFG" name)"; done
    for f in image initrd dtb; do [ -s "$S/$f" ] && echo "staged $f $(wc -c < "$S/$f") $(sha "$S/$f")"; done
    echo "free_kib $(df -k /mnt/drive | awk 'NR==2 {print $4}')"
    for c in "$B"/RUN[0-9]* "$B"/LINUX[0-9]* "$B"/LINK[0-9]* "$B"/WIN[0-9]*; do [ -d "$c" ] && echo "capture ${c##*/}"; done
    sh /etc/link-usb.sh ports
}

capture() {
    n=1
    while [ -e "$B/LINUX$(printf %03d $n)" ]; do n=$((n + 1)); done
    d=LINUX$(printf %03d $n)
    rm -rf /tmp/snap2
    sh /etc/collect.sh --no-firmware --into /tmp/snap2 > /dev/null 2>&1
    sh /etc/link-usb.sh ports > /tmp/snap2/link-ports.txt
    cp "$R/drive" /tmp/snap2/boot-drive.txt
    cp "$R/log" /tmp/snap2/link.log 2>/dev/null
    mkdir -p "$B/$d" && cp -r /tmp/snap2/. "$B/$d/" || fail "could not save the capture"
    echo "uefi_run: none" > "$B/$d/SOURCE.TXT"
    echo complete > "$B/$d/STATUS.TXT"
    rm -rf /tmp/snap2
    sync
    echo "$d"
}

# Digests of the files that a kernel test run depends on.
files() {
    for f in loader:/mnt/drive/EFI/BOOT/BOOTAA64.EFI marker:$B/CAPTURE.ID live:$B/LIVE/VMLINUZ.EFI \
             initrd:$B/LIVE/INITRD.IMG return:$B/LIVE/RETURN.IMG; do
        p=${f#*:}
        if [ -f "$p" ]; then echo "${f%%:*} $(sha "$p")"; else echo "${f%%:*} none"; fi
    done
    if installed; then
        # Either copy vouches for the other after an interrupted update.
        l=$(sha /mnt/drive/EFI/BOOT/BOOTAA64.EFI 2>/dev/null)
        if grep -qE "^(swiftos-capture|next) ${l:-x}\$" "$B/CAPTURE.ID" 2>/dev/null; then echo "recorded $l"
        elif [ -f "$SECOND" ] && grep -qE "^(swiftos-capture|next) $(sha "$SECOND")\$" "$B/CAPTURE.ID"; then echo "recorded ${l:-none}"
        else echo "recorded"; fi
        [ -f "$SECOND" ] && echo "second $(sha "$SECOND")"
    else
        echo "recorded $(sed -n 's/^swiftos-capture //p' "$B/CAPTURE.ID" 2>/dev/null)"
    fi
    echo "stamp $(val "$B/LIVE/TEST.SUM")"
}

# Replaces one of those files with a verified copy.
replace() { # replace loader|return|initrd SHA256 | replace stamp TEXT
    case "$1" in
    stamp) echo "$2" | grep -qE '^[0-9a-fno:]+$' || fail "invalid stamp"; echo "$2" > "$B/LIVE/TEST.SUM"; sync; echo saved; return ;;
    loader) installed && { replace_loader "$2"; return; }; p=/mnt/drive/EFI/BOOT/BOOTAA64.EFI ;;
    return) p=$B/LIVE/RETURN.IMG ;;
    initrd) p=$B/LIVE/INITRD.IMG ;;
    *) fail "usage: replace loader|return|initrd SHA256" ;;
    esac
    if [ "$1" = loader ]; then
        [ -f "$p" ] && [ "$(sha "$p")" = "$(sed -n 's/^swiftos-capture //p' "$B/CAPTURE.ID" 2>/dev/null)" ] \
            || fail "the boot loader on this drive was not installed by SwiftOS"
    fi
    receive "$p" "$2"
    sync
    echo 3 > /proc/sys/vm/drop_caches
    [ "$(sha "$p")" = "$2" ] || fail "$1 did not read back correctly"
    [ "$1" = loader ] && { echo "swiftos-capture $2" > "$B/CAPTURE.ID"; sync; }
    echo "replaced $1"
}

# The log and screen a SwiftOS kernel left in this system's initramfs.
result() {
    [ -e /swiftos-kernel.log ] || fail "this session was not started by a SwiftOS kernel"
    case "$1" in
    ""|log) tr -d '\0' < /swiftos-kernel.log ;;
    screen) gzip -c /swiftos-screen.pgm ;;
    *) fail "usage: result [log|screen]" ;;
    esac
}

locked() { exec 9> "$R/lock"; flock 9; }

# ------------------------------------------------------------ internal disk

I=$R/disk
M=/mnt/data
E=/mnt/esp
SECOND=/mnt/drive/EFI/Microsoft/Boot/bootmgfw.efi
installed() { grep -q '^installed' "$BOOT/MENU.CFG" 2>/dev/null; }
num() { case "$1" in ""|*[!0-9]*) fail "expected a number, got '$1'" ;; esac; [ ${#1} -le 13 ] || fail "number too large"; }
trim() { tr -s ' \t' '__' < "$1" 2>/dev/null | sed 's/^_*//; s/_*$//'; }
sectors() { cat "/sys/class/block/$1/size"; }
parts() { for q in /sys/block/"$1"/*/partition; do [ -e "$q" ] && { q=${q%/partition}; echo "${q##*/}"; }; done; }
uuid_of() { sed -n 's/^PARTUUID=//p' "/sys/class/block/$1/uevent" 2>/dev/null; }
by_uuid() { # by_uuid GUID [DISK]
    [ -n "$1" ] || return 1
    hit=
    for u in /sys/class/block/*/uevent; do
        grep -qx "PARTUUID=$1" "$u" || continue
        [ -n "$hit" ] && return 1
        hit=${u%/uevent}; hit=${hit##*/}
    done
    [ -n "$hit" ] || return 1
    [ -z "$2" ] || [ -e "/sys/block/$2/$hit" ] || return 1
    echo "$hit"
}
parent() { q=$(readlink -f "/sys/class/block/$1"); [ -e "$q/partition" ] && q=${q%/*}; echo "${q##*/}"; }
serial_of() { s=$(trim "/sys/block/$1/device/serial"); echo "${s:-none}"; }
busy() { grep -q "^/dev/$1" /proc/mounts; }

# Only fixed NVMe disks are offered, and never the one this system runs from.
target() {
    case "$1" in nvme[0-9]*n[0-9]*) ;; *) fail "only NVMe disks can be used" ;; esac
    echo "$1" | grep -qE '^nvme[0-9]+n[0-9]+$' || fail "name a whole disk"
    [ -b "/dev/$1" ] && [ -d "/sys/block/$1" ] || fail "no disk $1"
}
lock_disk() {
    for q in $(parts "$1"); do blockdev --setro "/dev/$q" 2>/dev/null; done
    blockdev --setro "/dev/$1"
}
# Opens one partition for writing and keeps its neighbours locked.
open_part() { # open_part DISK PART
    blockdev --setrw "/dev/$1" || fail "cannot unlock $1"
    for q in $(parts "$1"); do
        [ "$q" = "$2" ] || [ "$q" = "$(val "$R/drive-dev")" ] || blockdev --setro "/dev/$q"
    done
    blockdev --setrw "/dev/$2" || fail "cannot unlock $2"
}
shut_part() { sync; blockdev --setro "/dev/$1" 2>/dev/null; }

rd() { dd if="/dev/$1" bs=512 skip="$2" count="$3" status=none; }
wr() { dd if="$3" of="/dev/$1" bs=512 seek="$2" conv=notrunc,fsync status=none; }
sum_of() { rd "$1" "$2" "$3" | sha256sum | cut -d' ' -f1; }
table_sum() { n=$(sectors "$1"); { rd "$1" 0 34; rd "$1" $((n - 33)) 33; } | sha256sum | cut -d' ' -f1; }
fresh() { sync; echo 3 > /proc/sys/vm/drop_caches; blockdev --flushbufs "/dev/$1" 2>/dev/null; }
same() { # same DEV SECTOR FILE
    fresh "$1"
    n=$(( $(wc -c < "$3") / 512 ))
    [ "$(sum_of "$1" "$2" "$n")" = "$(sha "$3")" ] || fail "$1 did not read back correctly at sector $2"
}

battery() { cat /sys/class/power_supply/*/capacity 2>/dev/null | head -n 1; }
plugged() { cat /sys/class/power_supply/*/online 2>/dev/null | grep -q 1; }

disk_list() {
    for b in /sys/block/nvme*; do
        [ -e "$b" ] || continue
        n=${b##*/}
        boot=0; [ "$n" = "$(parent "$(val "$R/drive-dev")")" ] && boot=1
        echo "disk $n sectors=$(sectors "$n") block=$(val "$b/queue/logical_block_size") serial=$(serial_of "$n") model=$(trim "$b/device/model") boot=$boot"
        for q in $(parts "$n"); do
            echo "part $q start=$(val "/sys/class/block/$q/start") sectors=$(sectors "$q") uuid=$(uuid_of "$q")"
        done
    done
    c=$(battery); [ -n "$c" ] && echo "battery $c $(plugged && echo plugged || echo unplugged)"
    echo "rtc $(val /sys/class/rtc/rtc0/since_epoch || echo 0)"
}

# The installation this session serves: its own, or the one the drive
# forwards to.
find_install() {
    if installed; then
        esp=$(val "$R/drive-dev"); menu=$BOOT/MENU.CFG
    else
        g=$(tr -d ' \r\n' < "$BOOT/NEXT.CFG" 2>/dev/null)
        esp=$(by_uuid "$g") || fail "no installed system"
        mkdir -p "$E" "$I"
        mount -t vfat -o ro "/dev/$esp" "$E" || fail "cannot read the installed system"
        cp "$E/SWIFTOS/BOOT/MENU.CFG" "$I/menu" 2>/dev/null || : > "$I/menu"
        umount "$E"
        menu=$I/menu
    fi
    idisk=$(parent "$esp")
    root=$(key "$menu" root); ctl=$(key "$menu" control)
    data=$(by_uuid "$root" "$idisk") || fail "the data partition is missing"
    control=$(by_uuid "$ctl" "$idisk") || fail "the control partition is missing"
}

# Applies a prepared installation. Everything is checked before the first
# write, and the work then runs without the other computer.
apply() { # apply DISK SERIAL TABLE_SHA BUNDLE_SHA
    disk=$1
    installed && fail "boot from the USB drive to install again"
    target "$disk"
    [ "$(serial_of "$disk")" = "$2" ] || fail "$disk has another serial number"
    [ "$disk" != "$(parent "$(val "$R/drive-dev")")" ] || fail "that is the boot disk"
    [ "$(val "/sys/block/$disk/queue/logical_block_size")" = 512 ] || fail "only 512-byte sectors are supported"
    busy "$disk" && fail "$disk is in use"
    c=$(battery)
    if [ -n "$c" ] && [ "$c" -lt 30 ] && ! plugged; then fail "battery at $c%; connect a charger"; fi
    fresh "$disk"
    [ "$(table_sum "$disk")" = "$3" ] || fail "the partition table changed since it was inspected"
    [ -s "$I/bundle" ] && [ "$(sha "$I/bundle")" = "$4" ] || fail "stage the installation first"

    W=$I/work
    rm -rf "$W"; mkdir -p "$W"
    tar -xf "$I/bundle" -C "$W" || fail "cannot unpack the installation"
    (cd "$W" && sha256sum -c SUMS > /dev/null) || fail "the installation is damaged"
    total=$(sectors "$disk")
    [ "$(key "$W/plan" sectors)" = "$total" ] || fail "the plan is for another disk"
    [ "$(wc -c < "$W/head")" = 17408 ] && [ "$(wc -c < "$W/tail")" = 16896 ] || fail "bad partition table"
    [ "$(dd if="$W/head" bs=512 skip=1 count=1 status=none | head -c 8)" = "EFI PART" ] || fail "bad partition table"
    gunzip "$W/format.gz" || fail "cannot unpack the format"
    [ -s "$W/esp-format.gz" ] && { gunzip "$W/esp-format.gz" || fail "cannot unpack the format"; }
    for f in VMLINUZ.EFI INITRD.IMG; do [ -s "$B/LIVE/$f" ] || fail "this drive has no live system"; done
    [ -s "$BOOT/LINK.KEY" ] || fail "this drive has no link key"
    for f in $(key "$W/plan" trees); do [ -f "$B/LIVE/$f" ] || fail "this drive lacks LIVE/$f"; done
    date -u -s "@$(key "$W/plan" epoch)" > /dev/null 2>&1
    mkdir -p "$M" "$E" /mnt/old
    if [ ! -s "$W/esp-format" ]; then
        old=$(by_uuid "$(key "$W/plan" system | cut -d' ' -f1)" "$disk") || fail "the system partition to keep is missing"
        mount -t vfat -o ro,utf8 "/dev/$old" "$E" || fail "cannot read the system partition"
        umount "$E"
    fi
    carry=
    if [ "$(key "$W/plan" carry)" = 1 ] && [ -f "$B/DATA.IMG" ]; then
        losetup -r /dev/loop7 "$B/DATA.IMG" || fail "cannot open DATA.IMG"
        mount -t vfat -o ro,utf8 /dev/loop7 /mnt/old || { losetup -d /dev/loop7; fail "cannot read DATA.IMG"; }
        umount /mnt/old; losetup -d /dev/loop7
        carry=1
    fi

    echo "installing on $disk" >> "$R/log"
    trap 'umount "$M" 2>/dev/null; umount "$E" 2>/dev/null; umount /mnt/old 2>/dev/null; losetup -d /dev/loop7 2>/dev/null; lock_disk "$disk"' EXIT
    blockdev --setrw "/dev/$disk" || fail "cannot unlock $disk"
    # The backup copy goes first.
    wr "$disk" $((total - 33)) "$W/tail" || fail "cannot write the backup partition table"
    same "$disk" $((total - 33)) "$W/tail"
    wr "$disk" 0 "$W/head" || fail "cannot write the partition table"
    same "$disk" 0 "$W/head"
    blockdev --rereadpt "/dev/$disk" || fail "cannot reread the partition table"
    i=0
    while [ $i -lt 10 ] && ! by_uuid "$(key "$W/plan" root | cut -d' ' -f1)" "$disk" > /dev/null; do sleep 1; i=$((i + 1)); done
    claim() { # claim NAME
        set -- "$1" $(key "$W/plan" "$1")
        q=$(by_uuid "$2" "$disk") || return 1
        [ "$(val "/sys/class/block/$q/start")" = "$3" ] && [ "$(sectors "$q")" = "$4" ] || return 1
        [ -b "/dev/$q" ] || return 1
        echo "$q"
    }
    esp=$(claim system) || fail "system partition check failed"
    control=$(claim control) || fail "control partition check failed"
    data=$(claim root) || fail "data partition check failed"
    for q in $(parts "$disk"); do
        case "$q" in "$esp"|"$control"|"$data") blockdev --setrw "/dev/$q" ;; *) blockdev --setro "/dev/$q" ;; esac
    done
    echo "partition table written"

    dd if=/dev/zero of="/dev/$control" bs=1M count=1 conv=fsync status=none || fail "cannot clear $control"
    wr "$control" 0 "$W/control" || fail "cannot write $control"
    same "$control" 0 "$W/control"

    dd if="$W/format" of="/dev/$data" bs=1M conv=fsync status=none || fail "cannot format $data"
    same "$data" 0 "$W/format"
    mkdir -p "$M" "$E"
    mount -t vfat -o rw,utf8 "/dev/$data" "$M" || fail "cannot mount the new data partition"
    [ -s "$W/data.tar" ] && { tar -xof "$W/data.tar" -C "$M" || fail "cannot copy files to the data partition"; }
    if [ -n "$carry" ]; then
        losetup -r /dev/loop7 "$B/DATA.IMG" && mount -t vfat -o ro,utf8 /dev/loop7 /mnt/old || fail "cannot open DATA.IMG"
        # Files sent with the installation win.
        (cd /mnt/old && find . -type f) > "$W/old"
        while IFS= read -r f; do
            case "$f" in ./boot.log|./boot.old|./boots|./README.txt) continue ;; esac
            [ -e "$M/$f" ] && continue
            mkdir -p "$(dirname "$M/$f")" && cp "/mnt/old/$f" "$M/$f" || fail "cannot copy $f"
        done < "$W/old"
        umount /mnt/old; losetup -d /dev/loop7
        echo "carried over the files in DATA.IMG"
    fi
    (cd "$M" && find . -type f -exec sha256sum {} +) > "$W/data.sums"
    umount "$M" || fail "cannot unmount $data"
    fresh "$data"
    mount -t vfat -o ro,utf8 "/dev/$data" "$M" || fail "cannot remount $data"
    [ ! -s "$W/data.sums" ] || (cd "$M" && sha256sum -c "$W/data.sums" > /dev/null) || fail "data files did not read back correctly"
    umount "$M"
    echo "data partition ready"

    if [ -s "$W/esp-format" ]; then
        dd if="$W/esp-format" of="/dev/$esp" bs=1M conv=fsync status=none || fail "cannot format $esp"
        same "$esp" 0 "$W/esp-format"
    fi
    mount -t vfat -o rw,utf8 "/dev/$esp" "$E" || fail "cannot mount $esp"
    find "$E" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || fail "cannot clear $esp"
    tar -xof "$W/esp.tar" -C "$E" || fail "cannot fill $esp"
    T=$E/SWIFTOS
    mkdir -p "$T/LIVE"
    : > "$W/live.sums"
    for f in VMLINUZ.EFI INITRD.IMG RETURN.IMG TEST.SUM $(key "$W/plan" trees); do
        [ -f "$B/LIVE/$f" ] || continue
        cp "$B/LIVE/$f" "$T/LIVE/$f" || fail "cannot copy $f"
        echo "$(sha "$B/LIVE/$f")  SWIFTOS/LIVE/$f" >> "$W/live.sums"
    done
    cp "$BOOT/LINK.KEY" "$T/BOOT/LINK.KEY" || fail "cannot copy the link key"
    [ -f "$BOOT/LINK.CFG" ] && cp "$BOOT/LINK.CFG" "$T/BOOT/LINK.CFG"
    umount "$E" || fail "cannot unmount $esp"
    fresh "$esp"
    mount -t vfat -o ro,utf8 "/dev/$esp" "$E" || fail "cannot remount $esp"
    (cd "$E" && sha256sum -c "$W/esp.sums" > /dev/null && sha256sum -c "$W/live.sums" > /dev/null) || fail "system files did not read back correctly"
    cmp -s "$BOOT/LINK.KEY" "$E/SWIFTOS/BOOT/LINK.KEY" || fail "the link key did not copy correctly"
    umount "$E"
    echo "system partition ready"
    rm -rf "$W" "$I/bundle"
    echo "installed"
}

# Lets this drive hand over to an installed system.
forward() { # forward GUID|off
    installed && fail "this is already the installed system"
    if [ "$1" = off ]; then
        if [ -f "$BOOT/MENU.OLD" ]; then cp "$BOOT/MENU.OLD" "$BOOT/MENU.CFG" && sync && rm -f "$BOOT/MENU.OLD"; fi
        rm -f "$BOOT/NEXT.CFG"; sync; echo "forwarding off"; return
    fi
    echo "$1" | grep -qE '^[0-9a-f-]{36}$' && by_uuid "$1" > /dev/null || fail "no such partition"
    echo "$1" > "$BOOT/NEXT.CFG"
    [ -f "$BOOT/MENU.OLD" ] || cp "$BOOT/MENU.CFG" "$BOOT/MENU.OLD" || fail "cannot save the menu"
    { printf 'default disk\ntimeout 2\n'; grep -vE '^(default|timeout)' "$BOOT/MENU.OLD"; } > "$R/menu"
    cp "$R/menu" "$BOOT/MENU.CFG" && sync || fail "cannot save the menu"
    echo "forwarding to $1"
}

control_write() { # control_write COPY SHA256
    case "$1" in 0|1) ;; *) fail "usage: disk control-write 0|1 SHA256" ;; esac
    mkdir -p "$I"
    receive "$I/record" "$2"
    [ "$(wc -c < "$I/record")" = 4096 ] && [ "$(head -c 7 "$I/record")" = SWCTRL1 ] || fail "not a control record"
    grep -aq "^root $root\$" "$I/record" || fail "that record belongs to another installation"
    trap 'shut_part "$control"' EXIT
    open_part "$idisk" "$control"
    wr "$control" $(($1 * 8)) "$I/record"; r=$?
    shut_part "$control"
    [ $r = 0 ] || fail "cannot write the control record"
    same "$control" $(($1 * 8)) "$I/record"
    echo saved
}

disk() {
    mkdir -p "$I"
    # Stray warnings would spoil binary replies.
    exec 2>> "$R/log"
    case "$1" in
    list) disk_list ;;
    read|sum)
        target "$2"; num "$3"; num "$4"
        [ "$4" -gt 0 ] && [ $(($3 + $4)) -le "$(sectors "$2")" ] || fail "outside the disk"
        if [ "$1" = sum ]; then sum_of "$2" "$3" "$4"; return; fi
        [ "$4" -le 524288 ] || fail "read at most 256 MiB at a time"
        rd "$2" "$3" "$4" | gzip -1 ;;
    stage) locked; receive "$I/bundle" "$2"; echo staged ;;
    apply) locked; apply "$2" "$3" "$4" "$5" ;;
    forward) locked; forward "$2" ;;
    info)
        find_install
        echo "disk $idisk"; echo "system $(uuid_of "$esp")"; echo "root $root"; echo "control $ctl"
        echo "rtc $(val /sys/class/rtc/rtc0/since_epoch || echo 0)"
        installed && for k in boot armed slot test last; do echo "guard_$k $(key "$BOOT/GUARD.CFG" $k)"; done ;;
    control) find_install; rd "$control" 0 16 ;;
    control-write) locked; find_install; control_write "$2" "$3" ;;
    *) fail "usage: disk list|read|sum|stage|apply|forward|info|control|control-write" ;;
    esac
}

# Files on the installed data partition.
below() {
    case "/$1/" in */../*) fail "path leaves /data" ;; esac
    echo "$M/${1#/}"
}
data_cmd() {
    exec 2>> "$R/log"
    locked
    find_install
    op=$1; shift
    mkdir -p "$M" "$I"
    mode=ro
    case "$op" in
    put|unpack) receive "$I/upload" "$1"; shift; mode=rw ;;
    rm|mkdir|mv) mode=rw ;;
    ls|get|sum|df|tar) ;;
    *) fail "usage: data ls|get|sum|df|tar|put|unpack|rm|mkdir|mv" ;;
    esac
    umount "$M" 2>/dev/null
    trap 'umount "$M" 2>/dev/null; [ $mode = rw ] && shut_part "$data"; rm -f "$I/upload"' EXIT
    [ $mode = rw ] && open_part "$idisk" "$data"
    mount -t vfat -o "$mode,utf8" "/dev/$data" "$M" || fail "cannot mount the data partition"
    p=$(below "$1") || fail "$p"
    case "$op" in
    ls) [ -d "$p" ] || fail "no such directory"; ls -l "$p" ;;
    df) df -k "$M" ;;
    get) [ -f "$p" ] || fail "no such file"; cat "$p" ;;
    sum) [ -f "$p" ] || fail "no such file"; echo "$(sha "$p") $(wc -c < "$p")" ;;
    tar) [ -d "$p" ] || fail "no such directory"; tar -C "$p" -cf - . ;;
    put)
        [ -n "$1" ] && [ ! -d "$p" ] || fail "name a file"
        mkdir -p "${p%/*}" && cp "$I/upload" "$p.part" && mv "$p.part" "$p" || { rm -f "$p.part"; fail "cannot write $1"; }
        cmp -s "$I/upload" "$p" || fail "$1 did not read back correctly"
        echo "stored $1" ;;
    unpack)
        tar -tf "$I/upload" > "$I/names" || fail "not a tar archive"
        grep -qE '^/|(^|/)\.\.(/|$)' "$I/names" && fail "the archive leaves its directory"
        mkdir -p "$p" && tar -xof "$I/upload" -C "$p" || fail "cannot unpack the archive"
        echo "unpacked $(wc -l < "$I/names") entries" ;;
    rm) [ -n "$1" ] && [ -e "$p" ] || fail "no such file"; rm -rf "$p" && echo "removed $1" ;;
    mkdir) mkdir -p "$p" && echo "created $1" ;;
    mv) q=$(below "$2") || fail "$q"; [ -n "$1" ] && [ -n "$2" ] && mv "$p" "$q" && echo moved || fail "cannot move $1" ;;
    esac
    umount "$M" || fail "cannot unmount the data partition"
}

# Replaces both copies of an installed loader, one after the other, so that
# one intact copy always remains.
replace_loader() {
    first=/mnt/drive/EFI/BOOT/BOOTAA64.EFI
    ours() { [ -f "$1" ] && grep -qE "^(swiftos-capture|next) $(sha "$1")\$" "$B/CAPTURE.ID"; }
    ours "$first" || ours "$SECOND" || fail "the boot loader on this disk was not installed by SwiftOS"
    mkdir -p "$I"
    receive "$I/loader" "$1"
    [ "$(kind "$I/loader")" = efi ] || fail "that is not an EFI loader"
    old=$(sha "$first"); ours "$first" || old=$(sha "$SECOND")
    printf 'swiftos-capture %s\nnext %s\n' "$old" "$1" > "$B/CAPTURE.ID"; sync
    for p in "$first" "$SECOND"; do
        [ "$p" = "$SECOND" ] && [ ! -d "${p%/*}" ] && continue
        cp "$I/loader" "$p.part" && sync && mv "$p.part" "$p" || fail "cannot write $p"
        sync; echo 3 > /proc/sys/vm/drop_caches
        [ "$(sha "$p")" = "$1" ] || fail "$p did not read back correctly"
    done
    echo "swiftos-capture $1" > "$B/CAPTURE.ID"; sync
    rm -f "$I/loader"
    echo "replaced loader"
}

case "$cmd" in
help)
    cat <<'EOF'
info | status                 machine, slots, and USB ports
ports                         USB-C ports and their roles
role PORT host|device|auto    pin a port's data role
ls [PATH] | get PATH          list or fetch files below SWIFTOS
tar PATH                      fetch a directory as a tar archive
capture                       take a fresh capture
dmesg | log                   kernel log or link log
put image|initrd|dtb SHA256   stage a payload
config KEY VALUE; ...         settings for the staged payload
run [ARGS]                    start the staged payload
flash [a|b] | erase a|b       write or clear a slot
boot TARGET | once TARGET     start a target now, or on the next boot
confirm a|b | default TARGET  keep a slot, or change the menu default
upload NAME SHA256            store a file in SWIFTOS/FILES
result [log|screen]           output of the SwiftOS kernel that ran before
files                         digests of the loader and live system
replace loader|return|initrd SHA256   update one of them
disk list|info|...            internal disks and the installed system
data ls|get|put|rm|mkdir|mv|df|tar|unpack   files in the installed /data
clock EPOCH                   set this session's clock
peek ADDRESS [COUNT]          read 32-bit registers
read ADDRESS LENGTH           read physical memory
poke ADDRESS VALUE            write a register (needs 'poke on')
fastboot on|off               allow fastboot over TCP port 5554
sh COMMAND                    run a shell command
reboot | poweroff | done
EOF
    ;;
info|status) status ;;
ports) sh /etc/link-usb.sh ports ;;
role) sh /etc/link-usb.sh role "$1" "$2" ;;
ls) p=$(inside "$1") || fail "$p"; [ -d "$p" ] || fail "no such directory"; ls -l "$p" ;;
get)
    p=$(inside "$1") || fail "$p"
    [ -f "$p" ] || fail "no such file"
    case "$(echo "$p" | tr 'a-z' 'A-Z')" in *LINK.KEY) fail "the link key stays on the drive" ;; esac
    cat "$p" ;;
tar)
    p=$(inside "$1") || fail "$p"
    [ -n "$1" ] && [ -d "$p" ] || fail "usage: tar DIRECTORY"
    case "$(echo "$1" | tr 'a-z' 'A-Z')" in BOOT|BOOT/*) fail "fetch single files from BOOT" ;; esac
    tar -C "$p" -cf - . ;;
capture) installed && fail "capture is not available on an installed system"; locked; capture ;;
disk) disk "$@" ;;
data) data_cmd "$@" ;;
clock) num "$1"; date -u -s "@$1" > /dev/null && echo saved ;;
dmesg) dmesg ;;
log) cat /tmp/live.log "$R/log" 2>/dev/null ;;
put)
    locked
    case "$1" in
    image) receive "$S/image" "$2"; rm -f "$S/initrd" "$S/dtb" "$S/config" ;;
    initrd|dtb) [ -s "$S/image" ] || fail "stage an image first"; receive "$S/$1" "$2" ;;
    *) fail "usage: put image|initrd|dtb SHA256" ;;
    esac
    echo "received $(wc -c < "$S/$1") bytes ($1$([ "$1" = image ] && echo ", $(kind "$S/image")"))" ;;
upload)
    echo "$1" | grep -qE '^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$' || fail "usage: upload NAME SHA256"
    mkdir -p "$B/FILES"
    receive "$B/FILES/$1" "$2"; sync
    echo "stored FILES/$1" ;;
result) result "$1" ;;
files) files ;;
replace) locked; replace "$1" "$2" ;;
config) locked; [ -s "$S/image" ] || fail "stage an image first"; configure "$args"; echo configured ;;
run) locked; start "$args" ;;
flash) locked; install "${1:-$(spare)}" ;;
erase)
    locked
    d=$(slotdir "$1") || fail "usage: erase a|b"
    [ "$1" = "$(state active)" ] && fail "that slot is confirmed"
    rm -rf "$d"; sync; echo "erased slot $1" ;;
boot) locked; boot_once "$1"; if installed; then echo "restarting into $1"; else echo "restarting into $1; the firmware must boot this drive again"; fi; later reboot ;;
once) locked; boot_once "$1"; echo saved ;;
confirm) locked; confirm "$1"; echo confirmed ;;
default)
    locked
    if installed; then
        case "$1" in link|payload|a|b) ;; *) fail "usage: default link|payload|a|b" ;; esac
    else
        case "$1" in capture|link|probe|payload|a|b) ;; *) fail "usage: default capture|link|probe|payload|a|b" ;; esac
    fi
    { echo "default $1"; grep -v '^default' "$BOOT/MENU.CFG"; } > "$R/menu"
    cp "$R/menu" "$BOOT/MENU.CFG" && sync && echo saved ;;
fastboot)
    [ "$1" = on ] && installed && fail "fastboot is not available on an installed system"
    case "$1" in on) : > "$R/fastboot" ;; off) rm -f "$R/fastboot" ;; *) fail "usage: fastboot on|off" ;; esac
    echo "fastboot $1" ;;
sh) [ -n "$args" ] || fail "usage: sh COMMAND"; timeout 300 sh -c "$args" ;;
memmap) cat /proc/iomem ;;
reboot) echo restarting; later reboot ;;
poweroff) echo "powering off"; later poweroff ;;
done) echo "closing the link"; later done ;;

after)
    case "$1" in
    done) : > "$R/done" ;;
    reboot|poweroff|jump)
        : > "$R/leaving"
        [ -f "$R/supervisor" ] && kill "$(cat "$R/supervisor")" 2>/dev/null
        cp /tmp/live.log "$(val "$R/out")/live.log" 2>/dev/null
        sh /etc/link-usb.sh save
        for g in /sys/kernel/config/usb_gadget/*; do [ -n "$(val "$g/UDC")" ] && echo "" > "$g/UDC" 2>/dev/null; done
        sync; umount /mnt/drive 2>/dev/null || mount -o remount,ro /mnt/drive 2>/dev/null
        case "$1" in
        reboot) reboot -f ;;
        poweroff) poweroff -f ;;
        jump) linkd jump; reboot -f ;;
        esac ;;
    esac ;;

_fb-download) locked; cat > "$S/image"; rm -f "$S/initrd" "$S/dtb" "$S/config" ;;
_fb)
    locked
    arg=${args#*:}
    case "$args" in
    getvar:version|getvar:version-bootloader) echo 0.4 ;;
    getvar:product) echo "$(val "$R/name")" ;;
    getvar:serialno) echo SWLINK ;;
    getvar:max-download-size) echo 0x20000000 ;;
    getvar:is-userspace) echo no ;;
    getvar:secure) echo no ;;
    getvar:unlocked) echo yes ;;
    getvar:slot-count) echo 2 ;;
    getvar:current-slot) s=$(state active); [ "$s" = none ] && s=a; echo "$s" ;;
    getvar:has-slot:*) echo yes ;;
    getvar:slot-successful:a|getvar:slot-successful:b) [ "$(state active)" = "${args##*:}" ] && echo yes || echo no ;;
    getvar:slot-unbootable:a|getvar:slot-unbootable:b) has "${args##*:}" && echo no || echo yes ;;
    getvar:all) echo "product:$(val "$R/name")"; echo "slot-count:2"; echo "current-slot:$(state active)"; echo "max-download-size:0x20000000" ;;
    getvar:*) fail "unknown variable" ;;
    flash:*)
        case "$arg" in
        a|b) install "$arg" ;;
        *_a|*_b) install "${arg##*_}" ;;
        boot|bootloader|payload|image) install "$(spare)" ;;
        *) fail "only the boot drive's slots a and b can be flashed" ;;
        esac ;;
    erase:a|erase:b|erase:*_a|erase:*_b)
        s=${arg##*_}; [ "$s" = "$(state active)" ] && fail "that slot is confirmed"
        rm -rf "$(slotdir "$s")"; sync ;;
    set_active:a|set_active:b) confirm "$arg" ;;
    boot) start "" ;;
    continue) later done ;;
    reboot) later reboot ;;
    reboot-bootloader|reboot-fastboot) boot_once link; later reboot ;;
    "oem ports") sh /etc/link-usb.sh ports ;;
    "oem status") status ;;
    "oem role "*) set -- $args; sh /etc/link-usb.sh role "$3" "$4" ;;
    "oem config "*) configure "${args#oem config }" ;;
    "oem boot "*) boot_once "${args#oem boot }"; later reboot ;;
    *) fail "unsupported command" ;;
    esac ;;
*) fail "unknown command; try help" ;;
esac
