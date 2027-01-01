#!/bin/sh
# Collects bring-up data from a running Linux system onto this drive.
# Reads only. Run as root for pin state, ACPI tables, and the memory map.
#
#   sudo sh collect-linux.sh [--no-firmware] [--out DIR]

set -u
here=$(cd "$(dirname "$0")" && pwd)
out_root="$here"
firmware=1
while [ $# -gt 0 ]; do
    case "$1" in
    --no-firmware) firmware=0 ;;
    --out) shift; out_root=${1:?--out needs a directory} ;;
    *) echo "usage: $0 [--no-firmware] [--out DIR]" >&2; exit 2 ;;
    esac
    shift
done
[ -e "$here/NOFW" ] && firmware=0

n=1
while :; do
    out="$out_root/LINUX$(printf %03d "$n")"
    [ -e "$out" ] || break
    n=$((n + 1))
done
mkdir -p "$out" || { echo "cannot write to $out_root" >&2; exit 1; }
log="$out/collect.txt"
: > "$log"
[ "$(id -u)" = 0 ] || echo "warning: not root, so some data will be missing" | tee -a "$log"

have() { command -v "$1" >/dev/null 2>&1; }
safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

# save NAME COMMAND...: keeps output only when there is some.
save() {
    name=$1; shift
    have "$1" || { echo "missing $1" >> "$log"; return 0; }
    mkdir -p "$(dirname "$out/$name")"
    if have timeout; then timeout 30 "$@" > "$out/$name" 2>/dev/null; else "$@" > "$out/$name" 2>/dev/null; fi
    [ -s "$out/$name" ] || { rm -f "$out/$name"; echo "empty $name" >> "$log"; }
}
grab() { [ -r "$1" ] && save "$2" cat "$1"; return 0; }
step() { echo "== $1"; }

# Hides MAC addresses, serial numbers, and UUIDs in free text.
scrub() {
    sed -E \
        -e 's/([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}/xx:xx:xx:xx:xx:xx/g' \
        -e 's/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/<uuid>/g' \
        -e 's/([Ss]erial[ _]?([Nn]umber|[Nn]o)?)[=: ]+[^ ,]+/\1=<hidden>/g'
}

step "system"
{
    echo "kernel: $(uname -r)"
    echo "arch: $(uname -m)"
    for f in bios_vendor bios_version bios_date sys_vendor product_name product_version product_sku \
             product_family board_vendor board_name board_version ec_firmware_release; do
        [ -r "/sys/class/dmi/id/$f" ] && echo "dmi.$f: $(cat "/sys/class/dmi/id/$f" 2>/dev/null)"
    done
    for f in /sys/devices/soc0/*; do
        case "${f##*/}" in serial_number|uevent) continue ;; esac
        [ -f "$f" ] && echo "soc.${f##*/}: $(cat "$f" 2>/dev/null)"
    done
    [ -r /proc/device-tree/model ] && echo "dt.model: $(tr -d '\0' < /proc/device-tree/model)"
    [ -r /proc/device-tree/compatible ] && echo "dt.compatible: $(tr '\0' ' ' < /proc/device-tree/compatible)"
} > "$out/REPORT.TXT"
grab /proc/cpuinfo cpuinfo.txt
grab /proc/meminfo meminfo.txt
grab /proc/iomem iomem.txt
grab /proc/interrupts interrupts.txt
grab /proc/modules modules.txt
save dmesg.txt dmesg
[ -f "$out/dmesg.txt" ] && scrub < "$out/dmesg.txt" > "$out/d.tmp" && mv "$out/d.tmp" "$out/dmesg.txt"
save lscpu.txt lscpu -e

step "firmware tables"
for t in /sys/firmware/acpi/tables/* /sys/firmware/acpi/tables/dynamic/*; do
    [ -f "$t" ] || continue
    case "${t##*/}" in MSDM*|SLIC*|FACS) continue ;; esac
    grab "$t" "acpi/${t##*/}.aml"
done
grab /sys/firmware/fdt firmware.dtb
for e in /sys/firmware/efi/esrt/entries/*; do
    [ -d "$e" ] || continue
    for f in "$e"/*; do [ -f "$f" ] && echo "${e##*/} ${f##*/}=$(cat "$f" 2>/dev/null)"; done
done > "$out/esrt.txt"
[ -s "$out/esrt.txt" ] || rm "$out/esrt.txt"

step "pins, clocks, and power"
dbg=/sys/kernel/debug
mounted=0
if [ "$(id -u)" = 0 ] && [ ! -d "$dbg/pinctrl" ] && ! grep -q " $dbg debugfs" /proc/mounts; then
    mount -t debugfs debugfs "$dbg" 2>/dev/null && mounted=1
fi
grab "$dbg/gpio" pins/gpio.txt
for c in "$dbg"/pinctrl/*; do
    [ -d "$c" ] || continue
    for f in pins pinmux-pins pinmux-functions pingroups pinconf-pins pinconf-groups gpio-ranges; do
        grab "$c/$f" "pins/$(safe "${c##*/}")/$f.txt"
    done
done
grab "$dbg/pinctrl/pinctrl-maps" pins/pinctrl-maps.txt
grab "$dbg/pinctrl/pinctrl-handles" pins/pinctrl-handles.txt
save pins/gpioinfo.txt gpioinfo
grab "$dbg/clk/clk_summary" power/clocks.txt
grab "$dbg/regulator/regulator_summary" power/regulators.txt
grab "$dbg/pm_genpd/pm_genpd_summary" power/domains.txt
grab "$dbg/interconnect/interconnect_summary" power/interconnect.txt
grab "$dbg/devices_deferred" deferred-devices.txt
grab "$dbg/pwm" pins/pwm.txt
for d in "$dbg"/dri/*; do grab "$d/state" "display/dri-${d##*/}.txt"; done
[ "$mounted" = 1 ] && umount "$dbg" 2>/dev/null

step "buses and devices"
save pci.txt lspci -nnvvv
for d in /sys/bus/pci/devices/*; do
    [ -d "$d" ] || continue
    grab "$d/config" "pci/$(safe "${d##*/}").config"
    grab "$d/resource" "pci/$(safe "${d##*/}").resource"
done
save usb.txt lsusb -v
[ -f "$out/usb.txt" ] && sed -i.bak '/iSerial/d' "$out/usb.txt" && rm -f "$out/usb.txt.bak"
for bus in i2c spi platform acpi auxiliary soundwire slimbus amba rpmsg; do
    [ -d "/sys/bus/$bus/devices" ] || continue
    for d in /sys/bus/$bus/devices/*; do
        [ -e "$d" ] || continue
        drv=-
        [ -e "$d/driver" ] && drv=$(basename "$(readlink "$d/driver")")
        echo "${d##*/} driver=$drv modalias=$(cat "$d/modalias" 2>/dev/null) $(cat "$d/name" 2>/dev/null)"
    done > "$out/bus-$bus.txt"
    [ -s "$out/bus-$bus.txt" ] || rm "$out/bus-$bus.txt"
done
for d in /sys/bus/hid/devices/*; do
    [ -r "$d/report_descriptor" ] && grab "$d/report_descriptor" "hid/$(safe "${d##*/}").hid"
done
grab /proc/bus/input/devices input.txt
[ -f "$out/input.txt" ] && scrub < "$out/input.txt" | grep -v '^U: Uniq' > "$out/i.tmp" && mv "$out/i.tmp" "$out/input.txt"
for e in /sys/class/drm/*/edid; do
    [ -r "$e" ] && grab "$e" "display/$(basename "$(dirname "$e")").edid"
done
for c in thermal power_supply remoteproc backlight typec; do
    for d in /sys/class/$c/*; do
        [ -d "$d" ] || continue
        for f in type temp name state firmware status manufacturer model_name technology \
                 charge_full_design energy_full_design max_brightness power_role data_role; do
            [ -f "$d/$f" ] && echo "${d##*/} $f=$(cat "$d/$f" 2>/dev/null)"
        done
    done > "$out/$c.txt"
    [ -s "$out/$c.txt" ] || rm "$out/$c.txt"
done
save block.txt lsblk -o NAME,SIZE,TYPE,FSTYPE,TRAN,PARTLABEL,PARTTYPENAME
save asound.txt cat /proc/asound/cards
save rfkill.txt rfkill

if [ "$firmware" = 1 ]; then
    step "firmware files"
    # Only SoC firmware. The whole tree can be several gigabytes.
    for root in /lib/firmware /usr/lib/firmware; do
        [ -d "$root" ] || continue
        (cd "$root" && find -L qcom ath11k ath12k qca -type f 2>/dev/null) > "$out/firmware-list.txt"
        model=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
        wanted=$(find /proc/device-tree/ -name firmware-name 2>/dev/null | while read -r f; do tr '\0' '\n' < "$f"; done)
        {
            for w in $wanted; do grep -F "$w" "$out/firmware-list.txt" | grep "^$w"; done
            [ -n "$model" ] && grep -F "/$model/" "$out/firmware-list.txt"
            grep -E '^qcom/(gen[0-9]|a[0-9]{3}_|qcdx|venus|vpu|[^/]+/(gen|a[0-9]|qc|venus|vpu|soccp))' "$out/firmware-list.txt"
            grep -E '^(ath12k|qca)/' "$out/firmware-list.txt"
        } | sort -u > "$out/firmware-wanted.txt"
        total=0
        while read -r f; do
            size=$(wc -c < "$root/$f")
            total=$((total + size))
            if [ "$total" -gt 1073741824 ]; then echo "firmware limit reached at $f" >> "$log"; break; fi
            mkdir -p "$out/firmware/$(dirname "$f")"
            cp -L "$root/$f" "$out/firmware/$f" || echo "could not copy $f" >> "$log"
        done < "$out/firmware-wanted.txt"
        break
    done
fi

sync
echo "Saved $(find "$out" -type f | wc -l | tr -d ' ') files to $out"
