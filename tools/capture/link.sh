#!/bin/sh
# Commands of the USB link. linkd calls this as `link.sh COMMAND ARGS AFTER`
# after the peer has authenticated. The payload arrives on stdin and the
# reply leaves on stdout. Files are written only on the boot drive.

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
    capture|link|probe|setup|reboot|shutdown|exit) true ;;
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
    if has "$s" && [ ! -e "$(slotdir "$s")/TEMP" ]; then
        fail "slot $s is in use; use 'flash $s' and 'boot $s' to replace it"
    fi
    install "$s"
    : > "$(slotdir "$s")/TEMP"
    boot_once "$s"
    echo "restarting into slot $s; the firmware must boot this drive again"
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
    echo "recorded $(sed -n 's/^swiftos-capture //p' "$B/CAPTURE.ID" 2>/dev/null)"
    echo "stamp $(val "$B/LIVE/TEST.SUM")"
}

# Replaces one of those files with a verified copy.
replace() { # replace loader|return|initrd SHA256 | replace stamp TEXT
    case "$1" in
    stamp) echo "$2" | grep -qE '^[0-9a-fno:]+$' || fail "invalid stamp"; echo "$2" > "$B/LIVE/TEST.SUM"; sync; echo saved; return ;;
    loader) p=/mnt/drive/EFI/BOOT/BOOTAA64.EFI ;;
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
capture) locked; capture ;;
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
boot) locked; boot_once "$1"; echo "restarting into $1; the firmware must boot this drive again"; later reboot ;;
once) locked; boot_once "$1"; echo saved ;;
confirm) locked; confirm "$1"; echo confirmed ;;
default)
    locked
    case "$1" in capture|link|probe|payload|a|b) ;; *) fail "usage: default capture|link|probe|payload|a|b" ;; esac
    { echo "default $1"; grep -v '^default' "$BOOT/MENU.CFG"; } > "$R/menu"
    cp "$R/menu" "$BOOT/MENU.CFG" && sync && echo saved ;;
fastboot)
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
