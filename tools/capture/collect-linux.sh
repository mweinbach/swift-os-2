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
glue=
trace=
while [ $# -gt 0 ]; do
    case "$1" in
    --no-firmware) firmware=0 ;;
    --out) shift; out_root=${1:?--out needs a directory} ;;
    --into) shift; out=${1:?--into needs a directory} ;;
    --i2c-scan) i2cscan=1 ;;
    --trace) shift; trace=${1:?--trace needs start, more, or stop} ;;
    --glue) shift; glue=${1:?--glue needs a directory} ;;
    *) echo "usage: $0 [--no-firmware] [--out DIR]" >&2; exit 2 ;;
    esac
    shift
done
[ -e "$here/NOFW" ] && firmware=0

# Qualcomm USB glue registers, which debugfs does not show. Only the three
# known control words of controllers that a driver has bound are read.
if [ -n "$glue" ]; then
    mkdir -p "$glue/usb-link"
    for d in /sys/bus/platform/devices/*; do
        [ -e "$d/driver" ] && [ -r "$d/of_node/compatible" ] || continue
        tr '\0' '\n' < "$d/of_node/compatible" | grep -qx 'qcom,snps-dwc3' || continue
        reg=$(od -An -v -tx1 "$d/of_node/reg" | tr -d ' \n')
        [ ${#reg} -eq 32 ] || continue
        [ $((0x${reg#????????????????})) -ge $((0xfc100)) ] || continue
        addr=$((0x${reg%????????????????} + 0xf8800))
        ctl=$(cat "$d/power/control" 2>/dev/null)
        echo on > "$d/power/control" 2>/dev/null
        if [ "$(cat "$d/power/runtime_status" 2>/dev/null)" != suspended ]; then
            for r in GENERAL_CFG:8 HS_PHY_CTRL:16 SS_PHY_CTRL:48; do
                v=$(timeout 5 linkd peek $((addr + ${r#*:})) 1) && echo "${d##*/} ${r%%:*} $v"
            done
        fi
        [ -n "$ctl" ] && echo "$ctl" > "$d/power/control" 2>/dev/null
    done > "$glue/usb-link/qscratch.txt"
    [ -s "$glue/usb-link/qscratch.txt" ] || rm -f "$glue/usb-link/qscratch.txt"
    rmdir "$glue/usb-link" 2>/dev/null
    exit 0
fi

# Records, without changing anything, what drivers ask of firmware and power
# hardware while they start. Payloads of general buses are left out.
T=/sys/kernel/debug/tracing/instances/swiftos
case "$trace" in
start|more)
    # `more` picks up events that newly loaded modules define.
    if [ "$trace" = start ]; then
        mkdir "$T" 2>/dev/null || exit 0
        echo 2048 > "$T/buffer_size_kb" 2>/dev/null
        { echo 'protocol_id == 0x13' > "$T/events/scmi/scmi_msg_dump/filter"
          echo 'get == 0' > "$T/events/gpio/gpio_value/filter"; } 2>/dev/null
    fi
    [ -d "$T" ] || exit 0
    for e in rpmh/rpmh_send_msg scmi/scmi_msg_dump scmi/scmi_xfer_end qcom_scm/scm_smc_request qcom_scm/scm_smc_done \
             qcom_aoss/aoss_send qcom_glink/qcom_glink_cmd_version qcom_glink/qcom_glink_cmd_open \
             qcom_smp2p/smp2p_negotiate qcom_smp2p/smp2p_notify_in qcom_smp2p/smp2p_update_bits qrtr/qrtr_ns_server_add \
             spmi/spmi_write_begin clk/clk_enable clk/clk_disable clk/clk_set_rate clk/clk_set_parent \
             regulator/regulator_enable regulator/regulator_disable regulator/regulator_set_voltage \
             interconnect/icc_set_bw gpio/gpio_direction gpio/gpio_value iommu/attach_device_to_domain iommu/io_page_fault \
             ucsi/ucsi_run_command ucsi/ucsi_register_port pci_controller/pcie_ltssm_state_transition \
             qcom_geni_i2c/geni_i2c_bus_setup qcom_geni_spi/geni_spi_clk_cfg qcom_geni_serial/geni_serial_clk_cfg; do
        [ -w "$T/events/$e/enable" ] && echo 1 > "$T/events/$e/enable" 2>/dev/null
    done
    exit 0 ;;
stop)
    [ -d "$T" ] || exit 0
    echo 0 > "$T/tracing_on"
    grep -v '^#' "$T/trace" | head -n 100000 > /tmp/trace.txt
    rmdir "$T" 2>/dev/null
    exit 0 ;;
esac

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
        -e 's/(^|[^A-Za-z0-9_.])([Ss]erial[ _]?([Nn]umber|[Nn]o)?)[=: ]+[^ ,]+/\1\2=<hidden>/g'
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

step "buses and devices"
save pci.txt lspci -nnvvv
for d in /sys/bus/pci/devices/*; do
    [ -d "$d" ] || continue
    grab "$d/config" "pci/$(safe "${d##*/}").config"
    grab "$d/resource" "pci/$(safe "${d##*/}").resource"
done
save usb.txt lsusb -v
[ -f "$out/usb.txt" ] && sed -i.bak '/iSerial/d' "$out/usb.txt" && rm -f "$out/usb.txt.bak"
for bus in i2c spi spmi i3c platform acpi auxiliary soundwire slimbus amba rpmsg mipi-dsi serial typec thunderbolt scmi_protocol; do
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

step "USB-C and boot environment"
L=usb-link
mkdir -p "$out/$L"
where() { readlink -f "$1" | sed 's|^/sys/devices||'; }
node() { [ -e "$1/of_node" ] && readlink -f "$1/of_node" | sed 's|.*/devicetree/base||'; return 0; }
# Every readable attribute in a directory, except identifying ones.
allattrs() {
    for a in "$1"/*; do
        [ -f "$a" ] && [ -r "$a" ] && [ ! -L "$a" ] || continue
        case "${a##*/}" in uevent|*serial*|address|dev_addr|host_addr|*uuid*|remove|rescan) continue ;; esac
        v=$(timeout 5 cat "$a" 2>/dev/null | head -c 2000 | tr '\n' ' ' | sed 's/ *$//')
        [ -n "$v" ] && echo "$2 ${a##*/}=$v"
    done
    return 0
}

for d in /sys/class/usb_role/*; do
    [ -e "$d" ] || continue
    echo "${d##*/} path=$(where "$d")"
    echo "${d##*/} of=$(node "$d/../..")"
    attrs "$d" role
done > "$out/$L/roles.txt"
for d in /sys/class/udc/*; do
    [ -e "$d" ] || continue
    echo "${d##*/} path=$(where "$d")"
    allattrs "$d" "${d##*/}"
done > "$out/$L/udc.txt"
for d in /sys/class/typec/*; do
    [ -e "$d" ] || continue
    echo "${d##*/} path=$(where "$d")"
    [ -e "$d/firmware_node" ] && echo "${d##*/} of=$(readlink -f "$d/firmware_node" | sed 's|.*/devicetree/base||')"
    allattrs "$d" "${d##*/}"
    [ -d "$d/identity" ] && allattrs "$d/identity" "${d##*/}/identity"
    for x in "$d"/port* "$d"/usb*-port*; do [ -L "$x" ] && echo "${d##*/} link ${x##*/}=$(where "$x")"; done
done > "$out/$L/typec.txt"
for d in /sys/class/usb_power_delivery/*; do
    [ -e "$d" ] || continue
    allattrs "$d" "${d##*/}"
    for c in "$d"/source-capabilities/* "$d"/sink-capabilities/*; do
        [ -d "$c" ] && allattrs "$c" "${d##*/}/$(echo "${c#"$d"/}" | tr ':' '_')"
    done
done > "$out/$L/power-delivery.txt"
for d in /sys/class/power_supply/*; do
    [ -e "$d" ] || continue
    case "$(cat "$d/type" 2>/dev/null)" in USB*|Mains) allattrs "$d" "${d##*/}" ;; esac
done > "$out/$L/power-supply.txt"
for d in /sys/bus/usb/devices/*; do
    [ -e "$d" ] || continue
    case "${d##*/}" in
    *:*)
        attrs "$d" bInterfaceClass bInterfaceSubClass bInterfaceProtocol bNumEndpoints interface
        [ -e "$d/driver" ] && echo "${d##*/} driver=$(basename "$(readlink "$d/driver")")" ;;
    *)
        echo "${d##*/} path=$(where "$d")"
        attrs "$d" bConfigurationValue bNumConfigurations bNumInterfaces removable rx_lanes tx_lanes
        for p in "$d"/*/*-port[0-9]*; do
            [ -d "$p" ] || continue
            attrs "$p" connect_type location over_current_count state quirks usb3_lpm_permit
            [ -e "$p/connector" ] && echo "${p##*/} connector=$(basename "$(readlink "$p/connector")")"
            [ -e "$p/peer" ] && echo "${p##*/} peer=$(basename "$(readlink "$p/peer")")"
        done ;;
    esac
done > "$out/$L/topology.txt"
for d in /sys/bus/platform/devices/*; do
    [ -r "$d/of_node/compatible" ] || continue
    c=$(tr '\0' ' ' < "$d/of_node/compatible")
    echo "$c" | grep -qiE 'dwc3|xhci|usb|typec|pmic-glink|ucsi|eusb2|qmp-(usb|combo)|ps883|repeater|smmu|mmu-500' || continue
    echo "${d##*/} compatible=$c"
    echo "${d##*/} path=$(where "$d")"
    echo "${d##*/} of=$(node "$d")"
    [ -e "$d/driver" ] && echo "${d##*/} driver=$(basename "$(readlink "$d/driver")")"
    [ -e "$d/iommu_group" ] && echo "${d##*/} iommu_group=$(basename "$(readlink "$d/iommu_group")") $(cat "$d/iommu_group/type" 2>/dev/null)"
    attrs "$d/power" runtime_status control | sed "s|^power|${d##*/}|"
done > "$out/$L/controllers.txt"

for d in "$dbg"/usb/*; do
    [ -d "$d" ] || continue
    n=$(safe "${d##*/}")
    for f in regdump mode link_state testmode; do grab "$d/$f" "$L/dwc3-$n/$f.txt"; done
    for e in "$d"/ep*; do
        [ -d "$e" ] || continue
        for f in "$e"/*; do
            case "${f##*/}" in *queue|trb_ring|GDBGEPINFO) continue ;; esac
            [ -f "$f" ] && echo "${e##*/} ${f##*/}=$(timeout 5 cat "$f" 2>/dev/null | tr '\n' ' ')"
        done
    done > "$out/$L/ep.tmp"
    if [ -s "$out/$L/ep.tmp" ]; then mkdir -p "$out/$L/dwc3-$n"; mv "$out/$L/ep.tmp" "$out/$L/dwc3-$n/endpoints.txt"; else rm -f "$out/$L/ep.tmp"; fi
done
for d in "$dbg"/usb/xhci/*; do
    [ -d "$d" ] || continue
    for f in "$d"/reg-*; do grab "$f" "$L/xhci-$(safe "${d##*/}")/$(safe "${f##*/}").txt"; done
    for f in "$d"/ports/*/portsc; do [ -f "$f" ] && echo "$(basename "$(dirname "$f")") $(cat "$f" 2>/dev/null)"; done > "$out/$L/p.tmp"
    if [ -s "$out/$L/p.tmp" ]; then mkdir -p "$out/$L/xhci-$(safe "${d##*/}")"; mv "$out/$L/p.tmp" "$out/$L/xhci-$(safe "${d##*/}")/ports.txt"; else rm -f "$out/$L/p.tmp"; fi
done
for d in "$dbg"/usb/tcpm* "$dbg"/usb/ucsi/* "$dbg"/tcpm*; do
    [ -e "$d" ] || continue
    if [ -d "$d" ]; then
        for f in "$d"/*; do case "${f##*/}" in command) ;; *) [ -f "$f" ] && grab "$f" "$L/tcpm/$(safe "${d##*/}-${f##*/}").txt" ;; esac; done
    else grab "$d" "$L/tcpm/$(safe "${d##*/}").txt"; fi
done
for f in "$dbg"/qcom_glink/*/* "$dbg"/pmic-glink/*/*; do [ -f "$f" ] && echo "${f#"$dbg"/}: $(timeout 5 cat "$f" 2>/dev/null | head -c 4000)"; done > "$out/$L/glink.txt"
for d in /sys/class/net/*; do
    [ -e "$d/device" ] || continue
    echo "${d##*/} path=$(where "$d") driver=$(basename "$(readlink "$d/device/driver" 2>/dev/null)")"
    attrs "$d" operstate carrier speed mtu
done > "$out/$L/net.txt"
for f in "$out/$L"/*.txt; do [ -f "$f" ] && { [ -s "$f" ] || rm -f "$f"; }; done
rmdir "$out/$L" 2>/dev/null

mkdir -p "$out/boot"
scrub < /proc/cmdline > "$out/boot/cmdline.txt"
for f in /sys/firmware/efi/*; do [ -f "$f" ] && [ "${f##*/}" != systab ] && echo "${f##*/}=$(cat "$f" 2>/dev/null)"; done > "$out/boot/efi.txt"
grab /sys/firmware/efi/systab boot/efi-systab.txt
for f in /sys/firmware/efi/runtime-map/*/*; do [ -f "$f" ] && echo "${f#/sys/firmware/efi/runtime-map/}=$(cat "$f" 2>/dev/null)"; done > "$out/boot/efi-runtime-map.txt"
for f in /proc/device-tree/chosen/*; do
    [ -f "$f" ] || continue
    case "${f##*/}" in *seed*|kaslr*|bootargs) continue ;; esac
    echo "${f##*/}=$(hexof "$f")"
done > "$out/boot/chosen.txt"
for g in /sys/kernel/iommu_groups/*; do
    [ -d "$g" ] || continue
    echo "${g##*/} type=$(cat "$g/type" 2>/dev/null) devices=$(ls "$g/devices" | tr '\n' ' ')"
    [ -s "$g/reserved_regions" ] && sed "s|^|${g##*/} reserved |" "$g/reserved_regions"
done > "$out/boot/iommu-groups.txt"
grab "$dbg/cmd-db" boot/cmd-db.txt
for f in "$dbg"/cmd-db/*; do
    [ -f "$f" ] || continue
    grab "$f" "boot/$(safe "${f#"$dbg"/}").txt"
done
for f in /proc/device-tree/aliases/*; do [ -f "$f" ] && echo "${f##*/}=$(tr -d '\0' < "$f")"; done > "$out/boot/aliases.txt"
for d in /sys/class/tty/*; do [ -e "$d/device" ] && echo "${d##*/} $(where "$d")"; done | grep -v '/serial8250/' > "$out/boot/ttys.txt"
for d in /sys/class/remoteproc/*; do [ -e "$d" ] && { echo "${d##*/} path=$(where "$d")"; attrs "$d" name state firmware recovery coredump; }; done > "$out/boot/remoteproc.txt"
for d in /sys/class/watchdog/*; do [ -e "$d" ] && attrs "$d" identity state status timeout bootstatus nowayout; done > "$out/boot/watchdog.txt"
for f in "$out"/boot/*.txt; do [ -f "$f" ] && { [ -s "$f" ] || rm -f "$f"; }; done
rmdir "$out/boot" 2>/dev/null

step "SoC survey"
# Only files known to be safe are read here. Dumping whole register maps can
# reset the machine.
S=soc
mkdir -p "$out/$S"
# Many small attributes in one process: "PATH=VALUE".
many() { xargs -r awk '{ if (FILENAME != f) { if (f != "") print f "=" v; f = FILENAME; v = $0 } else v = v " " $0 } END { if (f != "") print f "=" v }' 2>/dev/null; }
cpu=/sys/devices/system/cpu

{
    for f in "$cpu"/online "$cpu"/possible "$cpu"/isolated "$cpu"/cpuidle/current_driver "$cpu"/cpuidle/current_governor \
             "$cpu"/vulnerabilities/* /proc/sys/abi/sve_default_vector_length /proc/sys/abi/sme_default_vector_length \
             /sys/kernel/address_bits; do
        [ -f "$f" ] && echo "${f#/sys/devices/system/cpu/}=$(cat "$f" 2>/dev/null)"
    done
} > "$out/$S/cpu.txt"
find "$cpu"/cpu[0-9]*/topology "$cpu"/cpu[0-9]*/cache "$cpu"/cpu[0-9]*/cpuidle "$cpu"/cpu[0-9]*/regs "$cpu"/cpu[0-9]*/acpi_cppc \
    -type f ! -path "*/s2idle/*" 2>/dev/null | grep -E '/(cluster_id|core_id|die_id|physical_package_id|cluster_cpus_list|package_cpus_list|thread_siblings_list|level|type|size|ways_of_associativity|number_of_sets|coherency_line_size|shared_cpu_list|id|name|desc|latency|residency|usage|time|[a-z0-9]*_el1|highest_perf|nominal_perf|lowest_perf|lowest_nonlinear_perf|nominal_freq|lowest_freq)$' \
    | many | sed "s|^$cpu/||" > "$out/$S/cpu-topology.txt"
for p in "$cpu"/cpufreq/policy*; do
    [ -d "$p" ] || continue
    attrs "$p" related_cpus scaling_driver scaling_governor scaling_available_governors cpuinfo_min_freq cpuinfo_max_freq \
        cpuinfo_cur_freq scaling_cur_freq cpuinfo_transition_latency scaling_available_frequencies scaling_boost_frequencies \
        cpuinfo_avg_freq base_frequency
done > "$out/$S/cpufreq.txt"
for p in /sys/bus/event_source/devices/*; do
    [ -d "$p" ] || continue
    case "${p##*/}" in breakpoint|kprobe|software|tracepoint|uprobe|ibs*|power) continue ;; esac
    echo "${p##*/} events=$(ls "$p/events" 2>/dev/null | wc -l)"
    attrs "$p" cpus cpumask
    [ -d "$p/caps" ] && attrs "$p/caps" $(ls "$p/caps") | sed "s|^caps|${p##*/}|"
done > "$out/$S/pmu.txt"
{
    for f in /sys/devices/system/clocksource/clocksource0/available_clocksource /sys/devices/system/clocksource/clocksource0/current_clocksource \
             /sys/devices/system/clockevents/clockevent0/current_device /sys/devices/system/clockevents/broadcast/current_device; do
        [ -f "$f" ] && echo "${f#/sys/devices/system/}=$(cat "$f" 2>/dev/null)"
    done
} > "$out/$S/timers.txt"

# Memory.
grab "$dbg/memblock/memory" "$S/memblock.txt"
grab "$dbg/memblock/reserved" "$S/memblock-reserved.txt"
{
    for f in /sys/devices/system/memory/block_size_bytes /sys/devices/system/node/online "$dbg"/swiotlb/io_tlb_nslabs \
             "$dbg"/swiotlb/io_tlb_used_hiwater "$dbg"/dma_pools/* "$dbg"/qcom_smem/hbb "$dbg"/qcom_smem/dram_frequencies; do
        [ -f "$f" ] && echo "${f##*/}=$(cat "$f" 2>/dev/null | tr '\n' ' ')"
    done
    for h in /sys/class/dma_heap/*; do [ -e "$h" ] && echo "dma_heap=${h##*/}"; done
} > "$out/$S/memory.txt"

# Firmware interfaces.
grab "$dbg/psci" "$S/psci.txt"
{
    for f in /sys/power/state /sys/power/mem_sleep /sys/power/disk /sys/kernel/reboot/mode /sys/class/misc/hw_random/rng_available; do
        [ -f "$f" ] && echo "${f#/sys/}=$(cat "$f" 2>/dev/null)"
    done
    for f in /sys/class/reboot-mode/*/reboot_modes; do [ -f "$f" ] && echo "reboot_modes=$(cat "$f" 2>/dev/null)"; done
} > "$out/$S/power-states.txt"
# The `oem` field can name the person who built the firmware.
[ -d "$dbg/qcom_socinfo" ] && find "$dbg/qcom_socinfo" -type f ! -name oem ! -name '*serial*' ! -name chip_serial_number 2>/dev/null \
    | many | sed "s|^$dbg/qcom_socinfo/||" > "$out/$S/socinfo.txt"
grab "$dbg/mailbox/mailbox_summary" "$S/mailboxes.txt"
{
    for d in /sys/bus/scmi_protocol/devices/*; do
        [ -d "$d" ] || continue
        attrs "$d" protocol_id name
        [ -e "$d/driver" ] && echo "${d##*/} driver=$(basename "$(readlink "$d/driver")")"
        p=$(dirname "$(readlink -f "$d")")
        [ -f "$p/protocol_version" ] && attrs "$p" protocol_version firmware_version vendor_id sub_vendor_id
    done | sort -u
    for d in "$dbg"/scmi/*; do
        [ -d "$d/transport" ] || continue
        attrs "$d/transport" type is_atomic max_msg_size max_rx_timeout_ms rx_max_msg tx_max_msg | sed "s|^transport|scmi${d##*/}|"
        if have hwprobe && [ -w "$d/raw/message" ]; then
            for q in 0 1 3 4 5 "6 0"; do timeout 5 hwprobe scmi "$d/raw/message" 0x10 $q 2>/dev/null | sed "s|^|scmi${d##*/} |"; done
            # Performance levels. Polled, because some firmware answers
            # without raising the completion interrupt.
            perf() { timeout 5 hwprobe scmi "$d/raw/message_poll" 0x13 "$@" 2>/dev/null; }
            say() { echo "scmi${d##*/} $r"; }
            if r=$(perf 1) && case "$r" in *"status=0x0 "*) true ;; *) false ;; esac; then
                say
                count=$((0x$(echo "$r" | sed 's/.*data=....//; s/,.*//')))
                r=$(perf 0) && say
                dom=0
                while [ $dom -lt $count ] && [ $dom -lt 16 ]; do
                    for q in "3 $dom" "6 $dom" "8 $dom" "11 $dom 7" "11 $dom 8" "11 $dom 6" "12 $dom"; do r=$(perf $q) && say; done
                    at=0
                    while [ $at -lt 128 ] && r=$(perf 4 $dom $at); do
                        case "$r" in *"status=0x0 data="*) ;; *) break ;; esac
                        say
                        w=$((0x$(echo "$r" | sed 's/.*data=//; s/,.*//')))
                        got=$((w & 4095)); left=$((w >> 16))
                        [ $got -gt 0 ] && [ $left -gt 0 ] || break
                        at=$((at + got))
                    done
                    dom=$((dom + 1))
                done
            fi
        fi
    done
} > "$out/$S/scmi.txt"
have hwprobe && grep -q QIPCRTR /proc/net/protocols 2>/dev/null && save "$S/qrtr.txt" hwprobe qrtr
for d in "$dbg"/remoteproc/*; do
    [ -d "$d" ] || continue
    for f in name carveout_memories resource_table; do
        [ -r "$d/$f" ] && timeout 5 cat "$d/$f" 2>/dev/null | sed "s|^|${d##*/} $f: |"
    done
done > "$out/$S/remoteproc.txt"
for d in /sys/bus/nvmem/devices/*; do
    [ -d "$d" ] || continue
    # Contents can identify the device, so only the layout is kept.
    echo "${d##*/} path=$(where "$d")"
    attrs "$d" type
    echo "${d##*/} bytes=$(stat -c %s "$d/nvmem" 2>/dev/null)"
    [ -d "$d/cells" ] && echo "${d##*/} cells=$(ls "$d/cells" | tr '\n' ' ')"
done > "$out/$S/nvmem.txt"

# Names and sizes of UEFI variables; their contents stay unread.
ev=/sys/firmware/efi/efivars
if [ -d "$ev" ]; then
    evm=0
    if [ -z "$(ls "$ev" 2>/dev/null)" ] && [ "$(id -u)" = 0 ] && mount -t efivarfs -o ro efivarfs "$ev" 2>/dev/null; then evm=1; fi
    find "$ev" -maxdepth 1 -type f -exec stat -c '%n %s' {} + 2>/dev/null | sed "s|^$ev/||" | sort > "$out/$S/efi-variables.txt"
    [ "$evm" = 1 ] && umount "$ev" 2>/dev/null
fi

# Wiring between devices.
find /sys/kernel/irq -mindepth 2 -type f 2>/dev/null | grep -E '/(actions|chip_name|hwirq|name|type|wakeup)$' | many \
    | sed 's|^/sys/kernel/irq/||; s|/| |' > "$out/$S/irqs.txt"
find /sys/devices -name 'supplier:*' 2>/dev/null | awk '{
    n = split($0, p, "/"); c = p[n - 1]; s = p[n]; sub(/^supplier:/, "", s); print c " <- " s }' | sort -u > "$out/$S/dependencies.txt"
for d in /sys/bus/platform/devices/*; do
    [ -d "$d" ] || continue
    st=; read -r st 2>/dev/null < "$d/power/runtime_status" || :
    w=; [ -f "$d/waiting_for_supplier" ] && read -r w < "$d/waiting_for_supplier"
    echo "${d##*/} runtime=${st:-none} waiting=${w:-0} path=$(where "$d")"
done > "$out/$S/platform.txt"
for d in /sys/class/iommu/*; do
    [ -d "$d" ] || continue
    echo "${d##*/} device=$(basename "$(readlink -f "$d/device")") clients=$(ls "$d/devices" 2>/dev/null | tr '\n' ' ')"
done > "$out/$S/iommu.txt"

# Power and clocks.
grab "$dbg/pwrseq" "$S/pwrseq.txt"
grab "$dbg/devfreq/devfreq_summary" "$S/devfreq.txt"
grab "$dbg/interconnect/interconnect_graph" "$S/interconnect.dot"
grab "$dbg/clk/clk_orphan_summary" "$S/clocks-orphan.txt"
[ -d "$dbg/clk" ] && find "$dbg/clk" -maxdepth 2 -type f \( -name clk_possible_parents -o -name clk_flags -o -name clk_min_rate -o -name clk_max_rate \) 2>/dev/null \
    | many | sed "s|^$dbg/clk/||; s|/| |" > "$out/$S/clock-limits.txt"
[ -d "$dbg/opp" ] && find "$dbg/opp" -type f \( -name rate_hz -o -name level -o -name available -o -name turbo -o -name of_name \
    -o -name 'u_volt*' -o -name peak_bw -o -name avg_bw -o -name name -o -name performance \) 2>/dev/null \
    | many | sed "s|^$dbg/opp/||; s|/| |" > "$out/$S/opp.txt"
[ -d "$dbg/energy_model" ] && find "$dbg/energy_model" -type f 2>/dev/null | many | sed "s|^$dbg/energy_model/||" > "$out/$S/energy-model.txt"
[ -d "$dbg/pm_genpd" ] && find "$dbg/pm_genpd" -type f \( -name perf_state -o -name sub_domains -o -name current_state \) 2>/dev/null \
    | many | sed "s|^$dbg/pm_genpd/||; s|/| |" > "$out/$S/domains.txt"
for d in /sys/class/devfreq/*; do
    [ -d "$d" ] && attrs "$d" name governor cur_freq min_freq max_freq available_frequencies
done > "$out/$S/devfreq-devices.txt"
find /sys/class/thermal/*/ -maxdepth 1 -type f 2>/dev/null \
    | grep -E '/(type|temp|mode|policy|max_state|cur_state|trip_point_[0-9]+_(temp|type|hyst))$' | many \
    | sed 's|^/sys/class/thermal/||; s|/| |' > "$out/$S/thermal.txt"
for d in "$dbg"/tsens/*; do
    [ -d "$d" ] && echo "${d##*/} version=$(cat "$d/version" 2>/dev/null) $(head -n 2 "$d/sensors" 2>/dev/null | tr '\n' ' ')"
done > "$out/$S/tsens.txt"
for d in /sys/class/power_supply/*; do
    [ -d "$d" ] && attrs "$d" type present status technology charge_full charge_full_design energy_full energy_full_design \
        voltage_now voltage_max_design current_now power_now cycle_count temp charge_control_start_threshold charge_control_end_threshold
done > "$out/$S/battery.txt"
for d in /sys/class/rtc/*; do [ -d "$d" ] && attrs "$d" name range hctosys; done > "$out/$S/rtc.txt"

# PCIe and storage.
for d in /sys/bus/pci/devices/*; do
    [ -d "$d" ] || continue
    echo "${d##*/} path=$(where "$d")"
    attrs "$d" revision subsystem_vendor subsystem_device devspec dma_mask_bits consistent_dma_mask_bits power_state reset_method ari_enabled
    if [ -d "$d/msi_irqs" ]; then
        echo "${d##*/} msi_count=$(ls "$d/msi_irqs" | wc -l)"
        echo "${d##*/} msi_kind=$(cat "$d"/msi_irqs/* | sort -u | tr '\n' ' ')"
    fi
    for f in "$d"/link/*; do [ -f "$f" ] && echo "${d##*/} ${f##*/}=$(cat "$f" 2>/dev/null)"; done
done > "$out/$S/pci.txt"
for d in "$dbg"/pcie@*; do
    [ -r "$d/link_transition_count" ] && timeout 5 cat "$d/link_transition_count" 2>/dev/null | sed "s|^|${d##*/} |"
done > "$out/$S/pcie-links.txt"
for nv in /sys/class/nvme/nvme*; do
    [ -d "$nv" ] || continue
    d=$nv
    attrs "$d" model firmware_rev cntlid cntrltype queue_count sqsize state transport hmb quirks kato
    have hwprobe && save "$S/${d##*/}-controller.bin" hwprobe nvme "/dev/${d##*/}"
    for n in "$nv"/nvme*n*; do
        [ -f "$n/nsid" ] || continue
        attrs "$n" nsid size queue_depth csi
        attrs "$n/queue" logical_block_size physical_block_size max_hw_sectors_kb max_segments max_segment_size \
            discard_max_hw_bytes write_cache fua dma_alignment virt_boundary_mask | sed "s|^queue|${n##*/}|"
        have hwprobe && save "$S/${nv##*/}-ns$(cat "$n/nsid").bin" hwprobe nvme "/dev/${nv##*/}" "$(cat "$n/nsid")"
    done
done > "$out/$S/nvme.txt"

# Display and the rest of the device classes.
for d in "$dbg"/dri/*; do
    [ -L "$d" ] || [ ! -d "$d" ] && continue
    for f in name framebuffer gpu; do grab "$d/$f" "$S/dri-$(safe "${d##*/}")-$f.txt"; done
done
grab "$dbg/dri/bridges" "$S/dri-bridges.txt"
for c in /sys/class/*; do
    n=$(ls "$c" 2>/dev/null | wc -l)
    [ "$n" -gt 0 ] && echo "${c##*/} $n: $(ls "$c" | head -n 40 | tr '\n' ' ')"
done > "$out/$S/classes.txt"
for b in /sys/bus/*; do
    n=$(ls "$b/devices" 2>/dev/null | wc -l)
    [ "$n" -gt 0 ] && echo "${b##*/} devices=$n drivers=$(ls "$b/drivers" 2>/dev/null | tr '\n' ' ')"
done > "$out/$S/buses.txt"
for d in /sys/bus/i2c/devices/i2c-* /sys/class/spi_master/*; do
    [ -d "$d" ] && echo "${d##*/} path=$(where "$d")"
done > "$out/$S/serial-buses.txt"
[ -s /tmp/trace.txt ] && cp /tmp/trace.txt "$out/$S/trace.txt"
[ -s /tmp/probe-order.txt ] && cp /tmp/probe-order.txt "$out/$S/probe-order.txt"
for f in "$out/$S"/*; do [ -f "$f" ] && { [ -s "$f" ] || rm -f "$f"; }; done
rmdir "$out/$S" 2>/dev/null
[ "$mounted" = 1 ] && umount "$dbg" 2>/dev/null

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
