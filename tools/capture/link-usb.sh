#!/bin/sh
# Keeps a USB-C link up in whichever data role the cable negotiated.
#
#   device role  this machine offers a serial port and a network adapter
#   host role    this machine uses the network adapter the other end offers
#
# The controller that carries the boot drive is never touched. A port starts
# in the role its cable negotiated and tries the other one when that leads
# nowhere, unless LINK.CFG pins a role. A port whose partner only supplies
# power is left as it is.
#
#   link-usb.sh setup DRIVE [LOGDIR] | run | stop | save | ports | role PORT ROLE

R=/run/link
G=/sys/kernel/config/usb_gadget
D=/sys/kernel/debug/usb
BR=swlink0
ADDR=10.83.87.1

note() { echo "[$(now)] $*" >> "$R/log"; }
log() { note "link: $*"; echo "swiftos: link: $*" > /dev/console; }
cfg() { v=$(sed -n "s/^$1[[:space:]][[:space:]]*//p" "$R/cfg" 2>/dev/null | tr -d '\r' | head -n 1); echo "${v:-$2}"; }
now() { cut -d. -f1 /proc/uptime; }
val() { cat "$1" 2>/dev/null; }

# Directory of the controller behind a role switch.
controller() { p=$(readlink -f "/sys/class/usb_role/$1"); echo "${p%/usb_role/*}"; }

protected() { # Is the boot drive below this controller?
    d=$(cat "$R/drive")
    case "$d/" in "$1"/*) return 0 ;; esac
    return 1
}

# USB devices, other than root hubs, attached below a controller.
attached() {
    for u in /sys/bus/usb/devices/*; do
        [ -f "$u/idVendor" ] || continue
        case "${u##*/}" in usb*) continue ;; esac
        p=$(readlink -f "$u")
        case "$p/" in "$1"/*) echo "${u##*/} $(val "$u/idVendor"):$(val "$u/idProduct") $(val "$u/product")" ;; esac
    done
}

udc_of() {
    for u in /sys/class/udc/*; do
        [ -e "$u" ] || continue
        p=$(readlink -f "$u")
        case "$p/" in "$1"/*) echo "${u##*/}"; return 0 ;; esac
    done
    return 1
}

gadget_dir() { echo "$G/$(echo "$1" | tr -c 'A-Za-z0-9\n' '_')"; }

make_gadget() {
    g=$(gadget_dir "$1")
    if [ ! -d "$g" ]; then
        n=$(ls "$G" | wc -l)
        mkdir "$g" || return 1
        echo 0x1209 > "$g/idVendor"
        echo 0x5a17 > "$g/idProduct"
        echo 0x0200 > "$g/bcdUSB"
        echo 0x0200 > "$g/bcdDevice"
        echo 0xef > "$g/bDeviceClass"; echo 0x02 > "$g/bDeviceSubClass"; echo 0x01 > "$g/bDeviceProtocol"
        mkdir -p "$g/strings/0x409"
        echo SwiftOS > "$g/strings/0x409/manufacturer"
        echo "SwiftOS Link" > "$g/strings/0x409/product"
        echo "SWLINK$n" > "$g/strings/0x409/serialnumber"
        mkdir -p "$g/configs/c.1/strings/0x409"
        echo "serial and network" > "$g/configs/c.1/strings/0x409/configuration"
        echo 100 > "$g/configs/c.1/MaxPower"
        mkdir "$g/functions/acm.usb$n" && ln -s "$g/functions/acm.usb$n" "$g/configs/c.1/"
        if mkdir "$g/functions/ncm.usb$n"; then
            echo "02:53:57:00:00:0$n" > "$g/functions/ncm.usb$n/dev_addr"
            echo "02:53:57:00:01:0$n" > "$g/functions/ncm.usb$n/host_addr"
            ln -s "$g/functions/ncm.usb$n" "$g/configs/c.1/"
        fi
    fi
    if [ -z "$(val "$g/UDC")" ]; then
        if [ -w "$g/max_speed" ]; then
            [ -e "$R/top-$1" ] || val "$g/max_speed" > "$R/top-$1"
            speed=$(cfg speed auto)
            [ "$speed" = auto ] && speed=$(val "$R/slow-$1")
            [ -n "$speed" ] || speed=$(val "$R/top-$1")
            [ -n "$speed" ] && echo "$speed" > "$g/max_speed" 2>/dev/null
        fi
        echo "$1" > "$g/UDC" 2>/dev/null || { [ -e "$R/warned-$1" ] || log "could not offer a USB device on $1"; : > "$R/warned-$1"; return 1; }
    fi
}

unbind_gadget() {
    g=$(gadget_dir "$1")
    [ -n "$(val "$g/UDC")" ] && echo "" > "$g/UDC" 2>/dev/null
    return 0
}

set_role() { # set_role SWITCH ROLE
    c=$(controller "$1")
    protected "$c" && return 1
    [ "$(val "/sys/class/usb_role/$1/role")" = "$2" ] && return 0
    u=$(udc_of "$c") && unbind_gadget "$u"
    echo "$2" > "/sys/class/usb_role/$1/role" 2>/dev/null || return 1
    now > "$R/since-$1"
    note "role $1 -> $2"
}

# ---------------------------------------------------------------- USB-C ports

node() { [ -e "$1" ] && readlink -f "$1" | sed 's|.*/devicetree/base||'; return 0; }
chosen() { val "$1" | sed -n 's/.*\[\([a-z0-9]*\)\].*/\1/p'; }
other() { if [ "$1" = device ]; then echo host; else echo device; fi; }

# Connector node behind a Type-C port.
connector() {
    k=$(node "/sys/class/typec/$1/firmware_node")
    if [ -z "$k" ]; then
        case "$(readlink -f "/sys/class/typec/$1")" in *pmic*glink*) k=/pmic-glink/connector@${1#port} ;; esac
    fi
    echo "$k"
}

# Type-C port wired to a role switch, from the table built with the trees.
typec_of() {
    k=$(val "$R/typec-$1")
    [ -n "$k" ] && [ -e "/sys/class/typec/$k" ] && { echo "$k"; return 0; }
    [ -s "$R/wiring" ] || return 1
    me=$(node "$(controller "$1")/of_node")
    [ -n "$me" ] || return 1
    for tp in /sys/class/typec/port[0-9]; do
        [ -e "$tp" ] || continue
        k=$(connector "${tp##*/}")
        [ -n "$k" ] && grep -qxF "$k $me" "$R/wiring" && { echo "${tp##*/}" > "$R/typec-$1"; echo "${tp##*/}"; return 0; }
    done
    return 1
}

# Data role the cable on a Type-C port negotiated, or nothing.
negotiated() {
    [ -n "$1" ] && [ -e "/sys/class/typec/$1-partner" ] || return 0
    chosen "/sys/class/typec/$1/data_role"
}

# Asks the other end of the cable to trade data roles, once per connection.
swap() { # swap SWITCH PORT ROLE
    tp=/sys/class/typec/$2
    [ -e "$R/swapped-$1" ] && return 1
    : > "$R/swapped-$1"
    [ "$(val "$tp-partner/supports_usb_power_delivery")" = yes ] || return 1
    case "$(val "$tp/data_role")" in *" "*) ;; *) return 1 ;; esac
    if timeout 10 sh -c 'echo "$1" > "$2"' sh "$3" "$tp/data_role" 2>/dev/null && [ "$(chosen "$tp/data_role")" = "$3" ]; then
        log "${1%-role-switch}: traded data roles, now $3"
        return 0
    fi
    note "${1%-role-switch}: the other end declined a trade to $3"
    return 1
}

# Connector status from the USB-C manager. Its low word holds the power
# mode, connection, direction, partner flags, and partner type.
ucsi() {
    for dbg in $D/ucsi/*; do
        [ -w "$dbg/command" ] || continue
        num=${1#port}
        k=$(connector "$1")
        reg=/sys/firmware/devicetree/base$k/reg
        [ -n "$k" ] && [ -f "$reg" ] && num=$((0x$(od -An -tx1 "$reg" | tr -d ' \n')))
        timeout 5 sh -c 'echo "$1" > "$2"' sh "$(printf '0x%x0012' $((num + 1)))" "$dbg/command" 2>/dev/null || return 0
        raw=$(val "$dbg/response")
        [ -n "$raw" ] || return 0
        w=$((0x$(echo "$raw" | awk '{print substr($0, length($0) - 7)}')))
        set -- default bc pd 1.5A 3.0A
        opm=$(((w >> 16) & 7)); [ "$opm" -ge 1 ] && [ "$opm" -le 5 ] && eval "opm=\${$opm}"
        set -- dfp ufp cable cable+ufp debug audio
        kind=$(((w >> 29) & 7)); [ "$kind" -ge 1 ] && [ "$kind" -le 6 ] && eval "kind=\${$kind}"
        flags=$(((w >> 21) & 255)); f=
        [ $((flags & 1)) = 1 ] && f="${f}usb+"
        [ $((flags & 2)) = 2 ] && f="${f}altmode+"
        [ $((flags & 12)) != 0 ] && f="${f}usb4+"
        echo "ucsi connected=$(((w >> 19) & 1)) mode=$opm source=$(((w >> 20) & 1)) partner=$kind flags=${f%+} raw=$raw"
        return 0
    done
}

# True when the USB-C manager says the partner on a port supplies power and
# offers no data, as a charger does. Without an answer the partner may be a
# computer.
charge_only() {
    case "$(ucsi "$1")" in
    *"connected=1 "*"source=0 "*"flags= "*) return 0 ;;
    esac
    return 1
}

# Records whether the cable on a port is charge-only.
classify() { # classify SWITCH PORT
    if charge_only "$2"; then
        [ -e "$R/charge-$1" ] || log "${1%-role-switch}: charger connected; leaving this port alone"
        : > "$R/charge-$1"
    elif [ -e "$R/charge-$1" ]; then
        rm -f "$R/charge-$1"
        log "${1%-role-switch}: the partner now offers data"
    fi
    return 0
}

# What the controller saw during an attempt that went nowhere.
diagnose() { # diagnose CONTROLLER
    dbg=$D/${1##*/}
    if [ -r "$dbg/regdump" ]; then
        note "${1##*/} idle: $(val "$dbg/mode") $(val "$dbg/link_state")" \
            "$(grep -E '^(GCTL|GSTS|GUSB2PHYCFG.0.|GUSB3PIPECTL.0.|DCFG|DCTL|DSTS) ' "$dbg/regdump" | sed 's/ = /=/' | tr '\n' ' ')"
    fi
    for h in "$1"/xhci-hcd.*; do
        [ -e "$h" ] || continue
        for f in $D/xhci/${h##*/}/ports/*/portsc; do
            [ -r "$f" ] && note "${1##*/} idle: $(basename "$(dirname "$f")") $(val "$f")"
        done
    done
    return 0
}

full_speed() { # full_speed CONTROLLER
    u=$(udc_of "$1") || return 0
    rm -f "$R/resets-$u"
    [ -e "$R/slow-$u" ] && { rm -f "$R/slow-$u"; unbind_gadget "$u"; }
    return 0
}

# Resets of a USB link are too brief for a once-a-second look, so the
# controller's own trace events record them.
T=/sys/kernel/debug/tracing/instances/swlink
watch_resets() {
    [ -d "$T" ] && return 0
    mkdir "$T" 2>/dev/null || return 0
    { echo 16 > "$T/buffer_size_kb"
      echo 'name == "ep1out"' > "$T/events/dwc3/dwc3_gadget_ep_disable/filter"
      echo 1 > "$T/events/dwc3/dwc3_gadget_ep_disable/enable"; } 2>/dev/null
    return 0
}

# Steps a link that keeps resetting down to USB 2 speed. The choice holds
# until the cable is unplugged.
steady() { # steady UDC
    [ "$(cfg speed auto)" = auto ] || return 0
    [ -w "$(gadget_dir "$1")/max_speed" ] || return 0
    case "$(val "/sys/class/udc/$1/current_speed")" in super-speed*) ;; *) return 0 ;; esac
    watch_resets
    [ -r "$T/trace" ] || return 0
    # Events name the controller by address on newer kernels.
    match=ep1out
    grep -q 'ep_disable: 0x' "$T/trace" 2>/dev/null && match="0*${1%%.*}: ep1out"
    n=$(grep -c "$match" "$T/trace" 2>/dev/null)
    [ "${n:-0}" -gt 0 ] || return 0
    : > "$T/trace"
    set -- "$1" $(cat "$R/resets-$1" 2>/dev/null)
    first=${2:-$t}; total=${3:-0}
    [ $((t - first)) -gt 180 ] && { first=$t; total=0; }
    total=$((total + n))
    echo "$first $total" > "$R/resets-$1"
    [ "$total" -ge 3 ] || return 0
    log "$1 reset $total times within three minutes; switching to high speed (USB 2)"
    echo high-speed > "$R/slow-$1"
    rm -f "$R/resets-$1"
    unbind_gadget "$1"
    make_gadget "$1"
    : > "$T/trace"
    return 0
}

# Next thing to try on a connected port whose negotiated role stayed idle:
# USB 2 speed once, then a trade of roles once, then the other role anyway.
retry() { # retry SWITCH CONTROLLER PORT NEGOTIATED
    tries=$(($(cat "$R/tries-$1") + 1))
    echo "$tries" > "$R/tries-$1"
    diagnose "$2"
    if [ "$tries" = 1 ] && [ "$4" = device ] && [ "$(cfg speed auto)" = auto ] && u=$(udc_of "$2") && [ -w "$(gadget_dir "$u")/max_speed" ]; then
        echo high-speed > "$R/slow-$u"
        unbind_gadget "$u"
        note "${1%-role-switch}: retrying at high speed"
        return 0
    fi
    full_speed "$2"
    swap "$1" "$3" "$(other "$4")" && return 0
    set_role "$1" "$(other "$4")"
}

serve_tty() {
    [ -c "/dev/$1" ] || return 0
    pid=$(val "$R/tty-$1")
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
    linkd tty "/dev/$1" < /dev/null > /dev/null 2>&1 &
    echo $! > "$R/tty-$1"
}

join_net() {
    i=$1
    [ -e "/sys/class/net/$i/master" ] && return 0
    ip link set "$i" up 2>/dev/null
    ip link set "$i" master $BR 2>/dev/null || brctl addif $BR "$i" 2>/dev/null || return 1
    log "network interface $i joined"
}

# True for interfaces that belong on the link: gadget adapters and USB
# network adapters that look like another computer.
link_net() {
    n=/sys/class/net/$1
    [ "$1" = lo ] || [ "$1" = $BR ] && return 1
    [ "$(cfg net usb)" = any ] && [ -e "$n/device" ] && return 0
    p=$(readlink -f "$n")
    case "$p" in */gadget*) return 0 ;; esac
    drv=$(basename "$(readlink "$n/device/driver" 2>/dev/null)")
    case "$drv" in cdc_ncm|cdc_ether|cdc_eem|rndis_host) ;; *) return 1 ;; esac
    # Skip ordinary USB Ethernet dongles that use the same class drivers.
    case "$(val "$n/device/../idVendor")" in 0bda|0b95|0424|17ef|413c|03f0|05e3) return 1 ;; esac
    return 0
}

setup() {
    mkdir -p "$R/stage"
    [ -n "$2" ] && echo "$2" > "$R/out"
    board=$( { tr '\0' '\n' < /sys/firmware/devicetree/base/compatible; } 2>/dev/null | head -n 1)
    [ -n "$board" ] && awk -v b="$board" '$1 == b {print $2, $3}' /etc/link-wiring > "$R/wiring" 2>/dev/null
    base=/mnt/drive/SWIFTOS
    [ -r "$base/BOOT/LINK.KEY" ] || return 1
    cp "$base/BOOT/LINK.KEY" "$R/key"
    cp "$base/BOOT/LINK.CFG" "$R/cfg" 2>/dev/null || : > "$R/cfg"
    readlink -f "/sys/class/block/$1" > "$R/drive"
    echo "$1" > "$R/drive-dev"
    { val /sys/class/dmi/id/product_name || tr -d '\0' < /proc/device-tree/model; } > "$R/name" 2>/dev/null
    [ "$(cfg poke off)" = on ] && : > "$R/poke"
    [ "$(cfg fastboot off)" = on ] && : > "$R/fastboot"
    while read -r m; do insmod "/lib/modules/$m.ko" 2>> /tmp/insmod.log; done < /etc/modules.link
    mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
    ip link set lo up
    ip link add $BR type bridge 2>/dev/null || brctl addbr $BR
    ip link set $BR address 02:53:57:ff:00:01
    ip addr add $ADDR/24 dev $BR
    ip link set $BR up
    linkd net $BR $ADDR < /dev/null > /dev/null 2>> "$R/log" &
    echo $! > "$R/net.pid"
    log "ready at $ADDR"
    note "boot drive on $(cat "$R/drive")"
    grep -v '^#' "$R/cfg" 2>/dev/null | while read -r line; do [ -n "$line" ] && note "setting $line"; done
    return 0
}

step() {
    mode=$(cfg role auto)
    only=$(cfg port "")
    dwell=$(cfg dwell 12)
    t=$(now)
    busy=0

    for s in /sys/class/usb_role/*; do
        [ -e "$s" ] || continue
        s=${s##*/}
        c=$(controller "$s")
        protected "$c" && continue
        [ -n "$only" ] && case "$s" in *"$only"*) ;; *) continue ;; esac
        want=$(val "$R/want-$s")
        [ -n "$want" ] || want=$mode
        role=$(val "/sys/class/usb_role/$s/role")
        [ -e "$R/since-$s" ] || echo "$t" > "$R/since-$s"
        port=$(typec_of "$s")
        neg=$(negotiated "$port")
        # A cable seen before this version of the supervisor started.
        if [ -n "$neg" ] && [ "$neg" = "$(val "$R/neg-$s")" ] && [ ! -e "$R/checked-$s" ]; then
            : > "$R/checked-$s"; classify "$s" "$port"
        fi
        if [ "$neg" != "$(val "$R/neg-$s")" ]; then
            echo "$neg" > "$R/neg-$s"
            echo 0 > "$R/tries-$s"
            echo "$t" > "$R/since-$s"
            full_speed "$c"
            if [ -n "$neg" ]; then
                log "${s%-role-switch}: cable connected, negotiated $neg"
                : > "$R/checked-$s"
                classify "$s" "$port"
                [ "$want" = auto ] && [ ! -e "$R/charge-$s" ] && set_role "$s" "$neg"
                role=$(val "/sys/class/usb_role/$s/role")
            else
                rm -f "$R/swapped-$s" "$R/charge-$s" "$R/checked-$s"
                log "${s%-role-switch}: cable disconnected"
            fi
        fi
        case "$want" in
        host|device)
            [ -n "$neg" ] && [ "$neg" != "$want" ] && [ ! -e "$R/charge-$s" ] && swap "$s" "$port" "$want"
            set_role "$s" "$want" ;;
        auto)
            u=$(udc_of "$c")
            state=$(val "/sys/class/udc/$u/state")
            age=$((t - $(cat "$R/since-$s")))
            if [ -e "$R/charge-$s" ]; then
                # The manager can report data a moment after power, and some
                # report none at all. A device that enumerates anyway counts.
                if [ "$state" = configured ] || [ -n "$(attached "$c")" ]; then
                    rm -f "$R/charge-$s"
                    log "${s%-role-switch}: data arrived on a charge-only port"
                else
                    [ "$age" -ge "$dwell" ] || continue
                    echo "$t" > "$R/since-$s"
                    classify "$s" "$port"
                    [ -e "$R/charge-$s" ] && continue
                    set_role "$s" "$neg"
                    continue
                fi
            fi
            hold=$dwell
            [ -n "$neg" ] && [ "$role" = "$neg" ] && hold=$((dwell * 2))
            if [ -n "$u" ] && [ "$state" = configured ]; then
                echo "$t" > "$R/since-$s"
            elif [ -n "$u" ] && [ -n "$state" ] && [ "$state" != "not attached" ] && [ "$age" -lt $((hold * 2)) ]; then
                : # Enumeration may be under way; allow extra time.
            elif [ -n "$(attached "$c")" ]; then
                echo "$t" > "$R/since-$s"
            elif [ "$age" -ge "$hold" ]; then
                if [ -z "$neg" ]; then
                    set_role "$s" "$(other "$role")"
                elif [ "$role" = "$neg" ]; then
                    retry "$s" "$c" "$port" "$neg"
                else
                    diagnose "$c"
                    set_role "$s" "$neg"
                fi
                now > "$R/since-$s"
            fi ;;
        esac
    done

    for u in /sys/class/udc/*; do
        [ -e "$u" ] || continue
        u=${u##*/}
        p=$(readlink -f "/sys/class/udc/$u")
        # An older two-level controller keeps the UDC one level down.
        d=$(cat "$R/drive")
        case "$d/" in "${p%/udc/*}"/*) continue ;; esac
        [ -n "$only" ] && case "$p" in *"$only"*) ;; *) continue ;; esac
        make_gadget "$u"
        if [ "$(val "/sys/class/udc/$u/state")" = configured ]; then
            busy=1
            steady "$u"
            [ -e "$R/up-$u" ] || { : > "$R/up-$u"; log "connected as a USB device on $u ($(val "/sys/class/udc/$u/current_speed"))"; }
        else
            [ -e "$R/up-$u" ] && { rm "$R/up-$u"; log "USB device link on $u closed"; }
        fi
    done
    for g in /dev/ttyGS*; do [ -c "$g" ] && serve_tty "${g#/dev/}"; done
    extra=$(tr ' ' '\n' < /proc/cmdline | sed -n 's/^swiftos.linktty=//p')
    [ -n "$extra" ] && serve_tty "$extra"

    for i in /sys/class/net/*; do
        i=${i##*/}
        link_net "$i" || continue
        join_net "$i"
        case "$(readlink -f "/sys/class/net/$i")" in
        */gadget*) ;;
        *) [ "$(val "/sys/class/net/$i/carrier")" = 1 ] && busy=1 ;;
        esac
    done
    if [ $busy = 1 ]; then : > "$R/up"; else rm -f "$R/up"; fi
}

ports() {
    for s in /sys/class/usb_role/*; do
        [ -e "$s" ] || continue
        s=${s##*/}
        c=$(controller "$s")
        line="${s%-role-switch} role=$(val "/sys/class/usb_role/$s/role")"
        protected "$c" && line="$line boot-drive"
        port=$(typec_of "$s") && line="$line $port"
        [ -e "$R/want-$s" ] && line="$line pinned=$(cat "$R/want-$s")"
        [ -e "$R/charge-$s" ] && line="$line charge-only"
        u=$(udc_of "$c") && line="$line gadget=$(val "/sys/class/udc/$u/state" | tr ' ' '-')"
        [ -n "$u" ] && [ -e "$R/slow-$u" ] && line="$line capped=$(cat "$R/slow-$u")"
        echo "$line"
        attached "$c" | sed 's/^/  device /'
    done
    for p in /sys/class/typec/port[0-9]; do
        [ -e "$p" ] || continue
        line="typec ${p##*/} data=$(val "$p/data_role") power=$(val "$p/power_role")"
        if [ -e "$p-partner" ]; then
            line="$line partner"
            for a in power_operation_mode orientation; do v=$(val "$p/$a"); [ -n "$v" ] && line="$line $v"; done
            v=$(val "$p-partner/identity/id_header"); [ -n "$v" ] && [ "$v" != 0x00000000 ] && line="$line id=$v"
            v=$(chosen "$p-partner/usb_mode"); [ -n "$v" ] && line="$line $v"
        else
            line="$line empty"
        fi
        echo "$line"
    done
    for i in /sys/class/net/$BR/brif/*; do
        [ -e "$i" ] && echo "net ${i##*/} carrier=$(val "/sys/class/net/${i##*/}/carrier")"
    done
    return 0
}

# Records what changed since the last look.
watch() {
    [ "$(wc -c < "$R/log")" -gt 2000000 ] && return 0
    ports > "$R/now"
    # BusyBox grep drops every line when the pattern file is empty.
    [ -e "$R/last" ] || echo "-" > "$R/last"
    cmp -s "$R/now" "$R/last" && return 0
    grep -vxF -f "$R/last" "$R/now" | while read -r line; do
        note "$line"
        case "$line" in typec\ *)
            set -- $line
            st=$(ucsi "$2")
            [ -n "$st" ] && note "$2 $st" ;;
        esac
    done
    [ -s "$R/now" ] && mv "$R/now" "$R/last"
    return 0
}

# Copies the logs to the drive, so they survive a forced power off.
save() {
    out=$(val "$R/out")
    [ -n "$out" ] && [ -d "$out" ] || return 0
    cp "$R/log" "$out/link.log" 2>/dev/null
    ports > "$out/link-ports.txt" 2>/dev/null
    dmesg 2>/dev/null | sed -E \
        -e 's/([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}/xx:xx:xx:xx:xx:xx/g' \
        -e 's/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/<uuid>/g' \
        -e 's/(^|[^A-Za-z0-9_.])([Ss]erial[ _]?([Nn]umber|[Nn]o)?)[=: ]+[^ ,]+/\1\2=<hidden>/g' > "$R/dmesg"
    cp "$R/dmesg" "$out/link-dmesg.txt" 2>/dev/null
    sync
    return 0
}

stop() {
    for f in "$R"/tty-* "$R/net.pid"; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done
    killall linkd 2>/dev/null
    for g in "$G"/*; do [ -n "$(val "$g/UDC")" ] && echo "" > "$g/UDC" 2>/dev/null; done
    rmdir "$T" 2>/dev/null
    return 0
}

case "$1" in
setup) setup "$2" "$3" ;;
run) while :; do step; watch; sleep 1; done ;;
step) step; watch ;;
save) save ;;
stop) stop ;;
ports) ports ;;
role)
    for s in /sys/class/usb_role/*; do
        s=${s##*/}
        case "$s" in "$2"|"$2-role-switch") ;; *) continue ;; esac
        protected "$(controller "$s")" && { echo "$2 carries the boot drive"; exit 1; }
        case "$3" in
        auto) rm -f "$R/want-$s" "$R/neg-$s"; echo "$2 alternates when idle" ;;
        host|device) echo "$3" > "$R/want-$s"; set_role "$s" "$3" || { echo "could not switch $2"; exit 1; }; echo "$2 is now $3" ;;
        *) echo "usage: role PORT host|device|auto"; exit 1 ;;
        esac
        exit 0
    done
    echo "no such port"; exit 1 ;;
*) exit 2 ;;
esac
