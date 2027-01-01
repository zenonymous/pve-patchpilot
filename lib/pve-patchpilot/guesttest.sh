# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# guesttest.sh -- functions only, sourced by host.sh: can guests still start after a host update that needs no reboot?
#
# An update of lxc, AppArmor or QEMU can break the start of every guest, and nobody notices: the running ones keep running
# until their next restart. So a throwaway guest of each kind that runs here is started before the update (gt_before) and
# again after it (gt_after), stopped and removed:
#   a container   64 MB on the storage and the bridge of a running one; inside: this host's own sh and sleep, no address
#   a VM          no disk; a network card on the bridge of a running one, its link down
# Only a kind that started before the update and doesn't after it counts. HOST_GUEST_TEST=0: no such test.
GT_NAME=pve-patchpilot-start-test
GT_LEFT=$PP_STATE_DIR/guest-start-test   # the ID of the throwaway guest while it exists
gt_sample() { # lxc|qemu -> the ID of the first running guest of that kind, or nothing
    local id; for id in $(running_guest_ids); do [ "$(g_kind "$id")" != "$1" ] || { echo "$id"; return; }; done
}
# gt_params lxc|qemu (config on stdin) -> "STORAGE|BRIDGE|UNPRIVILEGED"   (pure, unit-tested)
gt_params() {
    awk -F': ' -v k="$1" '/^\[/ {exit}
        $1 == "rootfs" && $2 !~ /^\// {split($2, a, ":"); st = a[1]}
        $1 ~ /^net[0-9]+$/ && br == "" && match($2, /bridge=[A-Za-z0-9_.-]+/) {br = substr($2, RSTART + 7, RLENGTH - 7)}
        $1 == "unprivileged" {un = $2}
        END {if (k == "lxc" && st == "") exit 1; printf "%s|%s|%d\n", st, br, un}'
}
gt_template() { # FILE -> a tar with just enough for a container: this host's sh and sleep, and an init that waits
    local d f rc; d=$(mktemp -d) || return 1
    mkdir -p "$d"/{bin,sbin,lib,etc,proc,sys,dev,run,tmp,var,root} || { rm -rf "$d"; return 1; }
    printf '#!/bin/sh\ntrap "exit 0" TERM PWR INT\nwhile :; do sleep 1; done\n' >"$d/sbin/init"; chmod 755 "$d/sbin/init"
    for f in /bin/sh /bin/sleep $(ldd /bin/sh /bin/sleep 2>/dev/null | grep -oE '/[^ ]+\.so[^ ]*' | sort -u); do
        mkdir -p "$d${f%/*}"; cp -L "$f" "$d$f" || { rm -rf "$d"; return 1; }
    done
    tar -C "$d" --owner=0 --group=0 -cf "$1" .; rc=$?
    rm -rf "$d"; return $rc
}
gt_remove() { # ID -> stopped and destroyed, only if it is ours
    local c; c=$(g_cli "$1")
    if ! "$c" config "$1" 2>/dev/null | grep -xE "(hostname|name): $GT_NAME" >/dev/null; then rm -f "$GT_LEFT"; return 0; fi
    timeout 60 "$c" stop "$1" >/dev/null 2>&1
    [ "$c" != pct ] || systemctl reset-failed "pve-container@$1.service" 2>/dev/null   # a failed start leaves a failed unit
    if timeout 120 "$c" destroy "$1" --purge >/dev/null 2>&1; then rm -f "$GT_LEFT"
    else log "WARN: could not remove the throwaway guest $1 ($GT_NAME): $c destroy $1"; fi
}
gt_run() { # lxc|qemu PARAMS -> rc 0: it started and keeps running; 1: it doesn't, GT_ERR; 2: there was nothing to start, GT_ERR
    local st br un id c tar out rc=0; IFS='|' read -r st br un <<<"$2"; GT_ERR=""
    [ ! -s "$GT_LEFT" ] || gt_remove "$(<"$GT_LEFT")"   # of a run that was interrupted
    id=$(pvesh get /cluster/nextid 2>/dev/null) && [[ $id =~ ^[0-9]+$ ]] || { GT_ERR="no free guest ID"; return 2; }
    echo "$id" >"$GT_LEFT"
    if [ "$1" = lxc ]; then
        c=pct; tar=$(mktemp --suffix=.tar)
        if ! gt_template "$tar"; then out="no small system to put in it"; rc=2
        else
            out=$(timeout 180 pct create "$id" "$tar" --hostname "$GT_NAME" --ostype unmanaged --arch "$(dpkg --print-architecture)" --rootfs "$st:0.0625" \
                --memory 64 --swap 0 --unprivileged "$un" --onboot 0 ${br:+--net0 "name=eth0,bridge=$br"} 9>&- 2>&1) || rc=2
        fi
        rm -f "$tar"
    else
        c=qm; out=$(timeout 60 qm create "$id" --name "$GT_NAME" --memory 64 --onboot 0 ${br:+--net0 "virtio,bridge=$br,link_down=1"} 9>&- 2>&1) || rc=2
    fi
    if [ "$rc" = 0 ]; then
        if ! out=$(timeout 120 "$c" start "$id" 9>&- 2>&1); then rc=1
        else
            sleep "${GT_PAUSE:-3}"
            [ "$("$c" status "$id" 2>/dev/null | awk '{print $2}')" = running ] || { out="it stopped again right after its start"; rc=1; }
        fi
    fi
    [ "$rc" = 0 ] || { GT_ERR=$(grep . <<<"$out" | tail -n 1 | short_error); GT_ERR=${GT_ERR:-no reason given}; }
    gt_remove "$id"
    return "$rc"
}
gt_word() { if [ "$1" = qemu ]; then echo VM; else echo container; fi; }
# gt_before -> rc 0: GT_ON has the kinds that start now ("lxc=STORAGE|BRIDGE|1"), GT_SEEN says so; rc 1: none. GT_WHY: what can't be tested
gt_before() {
    local k id p; GT_ON=() GT_SEEN="" GT_WHY=""
    [ "${HOST_GUEST_TEST:-1}" = 1 ] || { GT_WHY="switched off (HOST_GUEST_TEST=0)"; return 1; }
    for k in lxc qemu; do
        id=$(gt_sample "$k"); [ -n "$id" ] || continue
        if ! p=$(g_cfg "$id" 2>/dev/null | gt_params "$k"); then GT_WHY+="${GT_WHY:+; }a $(gt_word $k): no storage to put it on"
        elif gt_run "$k" "$p"; then GT_ON+=("$k=$p"); GT_SEEN+="${GT_SEEN:+ and }a $(gt_word $k)"
        else GT_WHY+="${GT_WHY:+; }a $(gt_word $k) doesn't start before the update either: $GT_ERR"; fi
    done
    [ ${#GT_ON[@]} -gt 0 ] || { GT_WHY=${GT_WHY:-no guest runs here}; return 1; }
}
# gt_after -> rc 0: each of them still starts; rc 1: GT_LOST, one line. Tried twice. GT_NOTE: could not be tested this time
gt_after() {
    local e k rc; GT_LOST="" GT_NOTE=""
    for e in "${GT_ON[@]}"; do
        k=${e%%=*}; gt_run "$k" "${e#*=}"; rc=$?
        [ "$rc" = 0 ] || { sleep "${GT_AGAIN:-20}"; gt_run "$k" "${e#*=}"; rc=$?; }
        case $rc in
            1) GT_LOST+="${GT_LOST:+; }a new $(gt_word "$k") can't start any more: $GT_ERR" ;;
            2) GT_NOTE+="${GT_NOTE:+; }a $(gt_word "$k") could not be made: $GT_ERR" ;;
        esac
    done
    [ -z "$GT_LOST" ]
}
