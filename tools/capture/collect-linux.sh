#!/bin/sh
# Collects bring-up data from a running Linux system onto this drive.
# Reads only. Run as root for pin state, ACPI tables, and the memory map.
#
#   sudo sh collect-linux.sh [--no-firmware] [--out DIR]

set -u
here=$(cd "$(dirname "$0")" && pwd)
out_root="$here"
firmware=1
out=
i2cscan=0
while [ $# -gt 0 ]; do
    case "$1" in
    --no-firmware) firmware=0 ;;
    --out) shift; out_root=${1:?--out needs a directory} ;;
    --into) shift; out=${1:?--into needs a directory} ;;
    --i2c-scan) i2cscan=1 ;;
    *) echo "usage: $0 [--no-firmware] [--out DIR]" >&2; exit 2 ;;
    esac
    shift
done
[ -e "$here/NOFW" ] && firmware=0

if [ -z "$out" ]; then
    n=1
    while :; do
        out="$out_root/LINUX$(printf %03d "$n")"
        [ -e "$out" ] || break
        n=$((n + 1))
    done
fi
mkdir -p "$out" || { echo "cannot write to $out" >&2; exit 1; }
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
for bus in i2c spi spmi i3c platform acpi auxiliary soundwire slimbus amba rpmsg mipi-dsi serial; do
    [ -d "/sys/bus/$bus/devices" ] || continue
    (
        cd "/sys/bus/$bus/devices" || exit
        set -- *
        [ -e "$1" ] || exit
        ls -l */driver */of_node 2>/dev/null | awk '{print "L", $(NF-2), $NF}'
        for k in modalias name; do
            ls -d */$k 2>/dev/null | xargs -r awk -v k="$k" '{ d = FILENAME; sub("/" k "$", "", d); print "V " k " " d " " $0; nextfile }' 2>/dev/null
        done
        for d in "$@"; do echo "D $d"; done
    ) | awk '
        $1 == "L" { split($2, p, "/"); if (p[2] == "driver") { n = split($3, q, "/"); drv[p[1]] = q[n] }
                    else { sub(/.*devicetree\/base/, "", $3); node[p[1]] = " of=" $3 } }
        $1 == "V" { line = $0; sub(/^V [^ ]+ [^ ]+ /, "", line); val[$3, $2] = line }
        $1 == "D" { d = $2; print d " driver=" (d in drv ? drv[d] : "-") " modalias=" val[d, "modalias"] " " val[d, "name"] node[d] }
    ' > "$out/bus-$bus.txt"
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
                 charge_full_design energy_full_design max_brightness power_role data_role \
                 online capacity voltage_now; do
            [ -f "$d/$f" ] && echo "${d##*/} $f=$(cat "$d/$f" 2>/dev/null)"
        done
    done > "$out/$c.txt"
    [ -s "$out/$c.txt" ] || rm "$out/$c.txt"
done
save block.txt lsblk -o NAME,SIZE,TYPE,FSTYPE,TRAN,PARTLABEL,PARTTYPENAME
save asound.txt cat /proc/asound/cards
save rfkill.txt rfkill

step "live device state"
attrs() {
    d=$1; shift
    for f in "$@"; do
        [ -f "$d/$f" ] && [ -r "$d/$f" ] || continue
        v=
        while IFS= read -r l || [ -n "$l" ]; do v="${v:+$v }$l"; l=; done 2>/dev/null < "$d/$f"
        [ -n "$v" ] && echo "${d##*/} $f=$v"
    done
    return 0
}
keep() { [ -s "$out/$1" ] || rm -f "$out/$1"; }
hexof() { od -An -v -tx1 "$1" | tr -d ' \n'; }

for c in /sys/devices/system/cpu/cpu[0-9]*; do
    {
        attrs "$c" cpu_capacity online
        attrs "$c/regs/identification" midr_el1 revidr_el1 smidr_el1
        attrs "$c/topology" cluster_id core_id physical_package_id
        attrs "$c/cpufreq" cpuinfo_min_freq cpuinfo_max_freq scaling_cur_freq scaling_driver
    } | sed "s|^[^ ]*|${c##*/}|"
done > "$out/cpus.txt"
keep cpus.txt

if have hwprobe; then
    mkdir -p "$out/pins"
    echo "chip,label,line,name,consumer,state,direction,polarity,bias,edge,drive" > "$out/pins/gpio-lines.csv"
    for c in /dev/gpiochip*; do [ -c "$c" ] && hwprobe gpio "$c" >> "$out/pins/gpio-lines.csv"; done
    [ "$(wc -l < "$out/pins/gpio-lines.csv")" -gt 1 ] || rm "$out/pins/gpio-lines.csv"

    for d in /sys/bus/i2c/devices/[0-9]*-*; do
        [ -r "$d/of_node/hid-descr-addr" ] || continue
        id=${d##*/}
        timeout 5 hwprobe hid "/dev/i2c-${id%%-*}" "0x${id#*-}" "0x$(hexof "$d/of_node/hid-descr-addr")"
    done > "$out/i2c-hid.txt"
    keep i2c-hid.txt
    if [ "$i2cscan" = 1 ]; then
        for b in /dev/i2c-*; do [ -c "$b" ] && timeout 20 hwprobe scan "$b"; done > "$out/i2c-scan.txt"
        keep i2c-scan.txt
    fi
fi

grab "$dbg/dmaengine/summary" dmaengine.txt
grab "$dbg/wakeup_sources" power/wakeup-sources.txt
grab "$dbg/usb/devices" usb-kernel.txt
[ -f "$out/usb-kernel.txt" ] && sed -i.bak '/SerialNumber/d' "$out/usb-kernel.txt" && rm -f "$out/usb-kernel.txt.bak"
for f in "$dbg"/qcom_stats/*; do [ -f "$f" ] && grab "$f" "power/qcom-stats-$(safe "${f##*/}").txt"; done
for r in /sys/class/regulator/*; do
    [ -d "$r" ] && attrs "$r" name state status microvolts min_microvolts max_microvolts num_users opmode
done > "$out/regulators.txt"
keep regulators.txt

for d in /sys/bus/pci/devices/*; do
    [ -d "$d" ] || continue
    attrs "$d" vendor device class irq current_link_speed current_link_width max_link_speed max_link_width
    [ -e "$d/driver" ] && echo "${d##*/} driver=$(basename "$(readlink "$d/driver")")"
    [ -e "$d/iommu_group" ] && echo "${d##*/} iommu_group=$(basename "$(readlink "$d/iommu_group")")"
done > "$out/pci-devices.txt"
keep pci-devices.txt
for d in /sys/bus/usb/devices/*; do
    [ -f "$d/idVendor" ] || continue
    attrs "$d" idVendor idProduct bcdDevice manufacturer product speed version bDeviceClass bMaxPower
    grab "$d/descriptors" "usb/$(safe "${d##*/}").desc"
done > "$out/usb-devices.txt"
keep usb-devices.txt
for d in /sys/bus/hid/devices/*; do
    [ -r "$d/uevent" ] && echo "${d##*/} $(grep -E '^HID_(NAME|PHYS)=' "$d/uevent" | tr '\n' ' ')"
done > "$out/hid-devices.txt"
keep hid-devices.txt

for d in /sys/class/drm/card*-* /sys/class/graphics/fb[0-9]*; do
    [ -d "$d" ] && attrs "$d" status enabled modes name virtual_size bits_per_pixel stride
done > "$out/display.txt"
keep display.txt
for d in /sys/class/hwmon/*; do
    [ -d "$d" ] || continue
    attrs "$d" name
    for f in "$d"/*_input "$d"/*_label; do [ -f "$f" ] && attrs "$d" "${f##*/}"; done
done > "$out/hwmon.txt"
keep hwmon.txt
for d in /sys/class/leds/* /sys/class/tpm/* /sys/class/iommu/* /sys/class/watchdog/* /sys/class/rtc/* /sys/class/usb_role/*; do
    [ -d "$d" ] || continue
    echo "${d%/*} ${d##*/} $(readlink -f "$d" | sed 's|^/sys/devices||')" | sed 's|/sys/class/||'
    attrs "$d" max_brightness tpm_version_major identity timeout role
done > "$out/misc-devices.txt"
keep misc-devices.txt
for b in /sys/class/block/*; do
    case "${b##*/}" in loop*|ram*|zram*) continue ;; esac
    [ -d "$b" ] || continue
    echo "${b##*/} sectors=$(cat "$b/size") $(grep '^PARTNAME=' "$b/uevent") $(cat "$b/device/model" "$b/device/firmware_rev" 2>/dev/null | tr '\n' ' ')"
done > "$out/block-devices.txt"
keep block-devices.txt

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
