# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# hostnet.sh -- functions only, sourced by host.sh and doctor.sh: does the host still have its network after a host update?
#
# With a new kernel a network card can get another name, or its driver can fail. Proxmox VE starts all the same, guests
# and all, and no unit fails (networking.service always succeeds): only nobody can reach the host any more, or repair it
# from a distance. So the default router is asked before a host update (net_before) and again after its reboot (net_after).
# It answered before and doesn't within HOST_NET_WAIT seconds: the check after boot fails, as for a PVE service that is
# down. "Answers" means its hardware address (ARP, neighbour discovery): some routers ignore pings, none ignores that.
#
# The router can be a guest of this host. Then it answers over the bridge even with the cable side dead, so one of the
# network cards under that bridge must have a link again too, if one had before.

# net_routers FAMILY -> "ADDRESS DEVICE" of the default router, one per line if the route has several (FAMILY: 4 or 6)
net_routers() { # the kernel lists the route it prefers first
    ip "-$1" -o route show default 2>/dev/null | head -n 1 | grep -oE 'via (inet6 )?[0-9A-Fa-f.:]+ dev [^ ]+' | sed -E 's/^via (inet6 )?//; s/ dev / /'
}
net_answers() { # ADDRESS DEVICE -> rc 0 if it answers within 10 seconds
    local n
    for ((n = 0; n < 10; n++)); do
        case $(ip neigh show to "$1" dev "$2" 2>/dev/null) in
            *REACHABLE*) return 0 ;;
            *PERMANENT*|*NOARP*) ping -n -c 1 -W 2 -I "$2" "$1" >/dev/null 2>&1; return ;;   # set by hand: never asked for
        esac
        ip neigh replace "$1" dev "$2" use 2>/dev/null || return 1   # the kernel asks for its hardware address
        sleep "${NET_PAUSE:-1}"
    done
    return 1
}
net_cards() { # DEVICE -> the network cards with a link that it uses: itself, the ports of a bridge or bond, what a VLAN is on
    local l d=${NET_SYS:-/sys/class/net}/$1
    if [ -e "$d/device" ]; then [ "$(cat "$d/carrier" 2>/dev/null)" != 1 ] || echo "$1"; return 0; fi
    for l in "$d"/lower_*; do [ ! -e "$l" ] || net_cards "${l##*/lower_}"; done
}
net_all_cards() { local d; for d in "${NET_SYS:-/sys/class/net}"/*; do [ ! -e "$d/device" ] || echo "${d##*/}"; done; }
# net_look FAMILY -> rc 0: NET_ROUTER ("ADDRESS DEVICE") answers, its hardware address is NET_MAC, reached through NET_CARDS;
# rc 1: NET_WHY
net_look() {
    local a d list; NET_ROUTER=""; NET_MAC=-; NET_CARDS=""; NET_WHY=""
    list=$(net_routers "$1")
    [ -n "$list" ] || { NET_WHY="no default route"; return 1; }
    while read -r a d; do
        if net_answers "$a" "$d"; then
            NET_MAC=$(ip neigh show to "$a" dev "$d" 2>/dev/null | sed -n '1s/.* lladdr \([^ ]*\).*/\1/p'); NET_MAC=${NET_MAC:--}
            NET_WHY=""; NET_ROUTER="$a $d"; NET_CARDS=$(net_cards "$d" | paste -sd' '); return 0
        fi
        NET_WHY="no answer from the router $a ($d)"
    done <<<"$list"
    return 1
}
# net_before -> NET_BEFORE = "FAMILY ADDRESS DEVICE HARDWARE-ADDRESS CARDS / ALL-CARDS" for the reboot marker; empty and
# rc 1: there is nothing the check after the reboot could compare with (NET_WHY)
net_before() {
    local f why=""; NET_BEFORE=""
    [ "${HOST_NET_WAIT:-600}" != 0 ] || { NET_WHY="switched off (HOST_NET_WAIT=0)"; return 1; }
    for f in 4 6; do
        net_look "$f" && { NET_BEFORE="$f $NET_ROUTER $NET_MAC $NET_CARDS / $(net_all_cards | paste -sd' ')"; return 0; }
        [ "$NET_WHY" = "no default route" ] || why=${why:-$NET_WHY}
    done
    NET_WHY=${why:-no default route}; return 1
}
# net_after NET_BEFORE -> rc 0 as soon as the host has its network again; rc 1: not within HOST_NET_WAIT seconds, NET_WHY
# says what is wrong. It ends up in kv files: no ' in it.
net_after() {
    local fam cards all c new end
    read -r fam _ _ _ cards <<<"$1"; all=" ${cards#*/} "; cards=${cards%%/*}; cards=${cards% }
    end=$(( $(date +%s) + ${HOST_NET_WAIT:-600} ))
    while :; do
        if net_look "$fam"; then
            [ -n "$cards" ] && [ -z "$NET_CARDS" ] || return 0
            NET_WHY="no network card with a link under ${NET_ROUTER#* }"
        fi
        [ "$(date +%s)" -lt "$end" ] || break
        sleep "${NET_PAUSE:-10}"
    done
    for c in $cards; do
        if [ ! -e "${NET_SYS:-/sys/class/net}/$c" ]; then NET_WHY+=", network card $c is gone"
        elif [ "$(cat "${NET_SYS:-/sys/class/net}/$c/carrier" 2>/dev/null)" != 1 ]; then NET_WHY+=", network card $c has no link"; fi
    done
    new=$(for c in $(net_all_cards); do [[ $all == *" $c "* ]] || echo "$c"; done | paste -sd' ')
    [ -z "$new" ] || NET_WHY+=", new network card: $new"
    return 1
}
# net_guest NET_BEFORE ID... -> which of these guests is the router (it has that hardware address); nothing if none is
net_guest() {
    local mac id; read -r _ _ _ mac _ <<<"$1"; shift
    [[ $mac == *:* ]] || return 0
    for id in "$@"; do if g_cfg "$id" | finds -iF -- "$mac"; then echo "$id"; return 0; fi; done
}
# net_verdict REASON NET_BEFORE -> after a rollback because of the network: does it work again? (for the message)
net_verdict() {
    local t
    if net_after "$2"; then
        echo "The router answers again: the update had broken the network."
        [[ $1 == *" is gone"*"new network card: "* ]] || return 0
        for t in pve-network-interface-pinning proxmox-network-interface-pinning; do   # the second: Backup Server, Mail Gateway
            command -v $t >/dev/null || continue
            echo "The network card had another name after it. Pin the names before the next update: $t generate"; break
        done
    else echo "Still no network ($NET_WHY), so the update may not be the cause: look at the router, the switch and the cable."; fi
}
