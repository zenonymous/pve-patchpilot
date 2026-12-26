#!/bin/bash
# pve-patchpilot discover -- inspect running guests (LXC, and VMs with the guest agent; read-only) and draft guests.d/<id>.conf files.
#
#   pve-patchpilot discover [--guest ID]... [--write]
#
#   default    : print one commented draft per running guest to stdout (status messages go to stderr)
#   --guest ID : only this guest (repeatable)
#   --write    : save each draft as guests.d/<id>.conf if that file does not exist yet, otherwise as
#                guests.d/<id>.conf.discovered next to it. Never overwrites a config.
#
# Guests are only inspected (ss, docker compose ls/ps, reading files). Stopped guests are never started.
# Network: candidate health checks are tried from the host (HTTP GET / TCP connect / DNS query, the same
# check_spec the nightly run uses), and helper-script sources are read from GitHub (raw) to find the app repo.
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
PP_LIB_DIR=${PP_LIB_DIR:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")}
. "$PP_LIB_DIR/guests.sh"   # functions + common.sh; its main() is guarded
PP_TAG=pve-patchpilot-discover
DISCOVER_SCRIPTS_URL=${DISCOVER_SCRIPTS_URL:-https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main}
MAX_ACTIVE_CHECKS=${MAX_ACTIVE_CHECKS:-3}

say() { printf '%s\n' "$*" >&2; }
dpy() { python3 -I "$PP_LIB_DIR/discover.py" "$@"; }

# ---- pure parsers (unit-tested) ----
# parse_listeners < `ss -Htlnp` -> "port process" per TCP port listening on a non-loopback address (ssh/smtp/rpcbind/mDNS/LLMNR skipped)
parse_listeners() {
    awk '{
        a = $4; p = a; sub(/.*:/, "", p); h = a; sub(/:[0-9]+$/, "", h)
        if (h ~ /^127\./ || h == "[::1]" || h ~ /%lo$/ || p ~ /^(22|25|111|5353|5355)$/) next   # ssh, smtp, rpcbind, mDNS, LLMNR
        proc = "?"; if (match($0, /users:\(\("[^"]+"/)) proc = substr($0, RSTART + 9, RLENGTH - 10)
        sub(/ .*/, "", proc)
        if (!(p in seen)) { seen[p] = 1; print p, proc }
    }' | sort -n
}
# parse_docker_ports < `docker ps --format "{{.Names}}|{{.Ports}}|{{compose project label}}"` -> "port container project|-"
parse_docker_ports() {
    awk -F'|' '{
        n = split($2, a, /, /)
        for (i = 1; i <= n; i++) if (match(a[i], /:[0-9]+->/)) print substr(a[i], RSTART + 1, RLENGTH - 3), $1, ($3 == "" ? "-" : $3)
    }' | sort -un -k1,1
}
# gh_release_of < ct/<app>.sh -> "app owner/repo" from the first check_for_gh_release "app" "owner/repo"
gh_release_of() { grep -m1 -oE 'check_for_gh_release "[^"]+" "[^"/]+/[^"]+"' | awk -F'"' '{print $2, $4}'; }
# health_preset OWNER PORT -> "path|want" known health endpoints (owner = process or container name)
health_preset() {
    case $1 in
        ntfy) printf '/v1/health|"healthy":true' ;;
        immich_server|immich-server) printf '/api/server/ping|pong' ;;
        pihole-FTL) [ "$2" = 80 ] && printf '/admin/|' || printf '/|' ;;
        *) printf '/|' ;;
    esac
}
# q VALUE -> bash-quoted array element (single quotes when it contains a double quote)
# q VALUE -> VALUE quoted for a config file (ppconf.py syntax): "..." unless it holds " $ ` \ , then '...'
q() { if [[ $1 == *[\"\$\`\\]* ]]; then printf "'%s'" "$1"; else printf '"%s"' "$1"; fi; }
# url_for KIND PORT PATH -> http://{ip}:PORT/PATH, dropping default ports
url_for() {
    local k=$1 p=$2 path=$3
    if { [ "$k" = http ] && [ "$p" = 80 ]; } || { [ "$k" = https ] && [ "$p" = 443 ]; }; then printf '%s://{ip}%s' "$k" "$path"
    else printf '%s://{ip}:%s%s' "$k" "$p" "$path"; fi
}

# first_passing_check ID IP PORT OWNER -> prints the first candidate spec that passes right now (or nothing)
first_passing_check() {
    local id=$1 ip=$2 port=$3 owner=$4 pre path want c
    pre=$(health_preset "$owner" "$port"); path=${pre%%|*}; want=${pre#*|}
    local cands=()
    for k in http https; do
        [ -n "$want" ] && cands+=("$(url_for $k "$port" "$path")|$want")
        cands+=("$(url_for $k "$port" "$path")")
        [ "$path" != / ] && cands+=("$(url_for $k "$port" /)")
    done
    cands+=("tcp:{ip}:$port")
    for c in "${cands[@]}"; do
        if check_spec "$id" "$ip" "$c" 2>/dev/null; then printf '%s' "$c"; return 0; fi
    done
    return 1
}

discover_guest() { # id -> draft on stdout
    local id=$1 key name ip os pm tags rootsz tmp ctscript src happ hrepo vfile port proc owner proj spec
    local pname pfile pstatus dir var val image kind repo cname managed=" " unhealthy loose
    local -a apps=() checks=() later=() notes=() extra=() settings=()
    local -A owner_has_check=()
    name=$(g_name "$id"); ip=$(g_ip "$id")
    os=$(gsh "$id" '. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown OS}"')
    pm=$(detect_pm "$id"); tags=$(g_tags "$id" | paste -sd' ')
    local init; init=$(gsh "$id" 'if command -v systemctl >/dev/null 2>&1; then echo systemd; elif command -v rc-status >/dev/null 2>&1; then echo openrc; else echo none; fi')
    tmp=$(mktemp -d -p "$DISC_TMP")
    local L; L=$(g_label "$id")
    say "$L$id $name: inspecting ($os, ${ip:-no IPv4})"

    # --- docker compose projects (Docker, or Podman through gsh's shim)
    if gsh "$id" 'command -v docker >/dev/null 2>&1'; then
        COMPOSE_ENGINE_ID=""
        if compose_check "$id"; then [[ $COMPOSE_ENGINE == podman* ]] && notes+=("containers: Podman (compose provider docker-compose via podman.socket)")
            [[ $COMPOSE_ENGINE == podman* ]] && ! gsh "$id" 'systemctl is-enabled podman-restart.service' >/dev/null 2>&1 &&
                notes+=("Podman starts containers after a reboot only with podman-restart.service, and only those with restart: always: systemctl enable podman-restart.service (until then, a reboot to load updated code is skipped)")
        else notes+=("compose apps can't be updated here: $COMPOSE_WHY"); fi
        while IFS=$'\t' read -r pname pfile pstatus; do
            [ -z "$pname" ] && continue
            dir=${pfile%/*}
            if ! gsh "$id" 'test -f "$1"' "$pfile"; then
                notes+=("compose project '$pname' ($pstatus): not updated, because its compose file $pfile isn't on this guest's disk (deleted, or kept inside another container, as Portainer does)")
                continue
            fi
            managed+="$pname "
            gsh "$id" 'cat "$1"' "$pfile" >"$tmp/compose"; gsh "$id" 'cat "$1/.env" 2>/dev/null' "$dir" >"$tmp/env"
            if grep -q $'^IMMICH_VERSION\t[^\t]*\tghcr.io/immich-app/immich-server\t' < <(dpy pins "$tmp/compose" "$tmp/env"); then
                apps+=("immich:$dir")
                settings+=("HEALTH_TIMEOUT=600          # Immich: DB migrations after a bump can take minutes")
                val=$(dpy pins "$tmp/compose" "$tmp/env" | awk -F'\t' '$1=="IMMICH_VERSION"{print $2; exit}')
                [[ $val =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
                    notes+=("IMMICH_VERSION='$val' is not an explicit version; the immich preset only bumps explicit pins (set e.g. IMMICH_VERSION=v1.2.3 in $dir/.env)")
                notes+=("Immich keeps photos + database in this CT; a rollback (only right after a failed update) reverts uploads made since the snapshot")
                continue
            fi
            apps+=("compose:$dir")
            while IFS=$'\t' read -r var val image kind; do
                if [ "$kind" = semver ]; then
                    repo=$(dpy ghcr-repo "$image")
                    extra+=("#  $(q "pin:$dir:$var:${repo:-OWNER/REPO}:minor")   # instead of compose:$dir -- $var=$val is pinned; bumps it from GitHub releases${repo:+ (repo guessed from the image, verify)}")
                else
                    notes+=("$pname: image $image:\${$var} = '${val:-<unset>}' floats; a pull follows whatever that tag points to (no version policy)")
                fi
            done < <(dpy pins "$tmp/compose" "$tmp/env")
        done < <(gsh "$id" 'docker compose ls -a --format json 2>/dev/null' | dpy compose-ls)
        gsh "$id" 'docker ps --format "{{.Names}}|{{.Ports}}|{{.Label \"com.docker.compose.project\"}}"' | parse_docker_ports >"$tmp/dports"
        loose=$(gsh "$id" 'docker ps -a --format "{{.Names}}|{{.Label \"com.docker.compose.project\"}}"' | awk -F'|' '$2==""{print $1}' | paste -sd' ')
        [ -n "$loose" ] && notes+=("containers not started by docker compose (not updated): $loose")
        unhealthy=$(gsh "$id" 'docker ps --filter health=unhealthy --format "{{.Names}}|{{.Label \"com.docker.compose.project\"}}"' |
            awk -F'|' -v m="$managed" 'index(m, " " $2 " "){print $1}' | paste -sd' ')
        if [ -n "$unhealthy" ]; then
            settings+=("DOCKER_HEALTH_IGNORE=$(q "$unhealthy")   # already unhealthy before any update; check why")
        fi
    else
        : >"$tmp/dports"
    fi

    # --- community helper script (/usr/bin/update)
    ctscript=$(gsh "$id" 'cat /usr/bin/update 2>/dev/null' | parse_update_entrypoint)
    if [ -n "$ctscript" ]; then
        apps+=(helper)
        src=$(curl -fsSL -m 20 "$DISCOVER_SCRIPTS_URL/$ctscript" 2>/dev/null)
        read -r happ hrepo < <(gh_release_of <<<"$src")
        if [ -n "${hrepo:-}" ]; then
            settings+=("HELPER_REPO=$hrepo")
            if gsh "$id" 'test -s "$1"' "/root/.$happ"; then vfile=/root/.$happ
            else vfile=$(gsh "$id" 'ls /opt/*_version.txt 2>/dev/null | head -n1'); fi
            settings+=("HELPER_VERSION_FILE=${vfile:-/root/.$happ}${vfile:+   # $(gsh "$id" 'tr -d " \n" <"$1"' "$vfile") installed}")
            [ -z "$vfile" ] && notes+=("no version file found yet; the helper writes /root/.$happ after its next successful update")
        else
            notes+=("helper script $ctscript has no check_for_gh_release line; set HELPER_REPO + HELPER_VERSION_FILE by hand (or drop 'helper')")
        fi
    fi

    # --- Pi-hole
    if gsh "$id" '[ -x /usr/local/bin/pihole ] || command -v pihole >/dev/null 2>&1'; then apps+=(pihole); fi

    # --- Podman's own updater: Quadlet / generate-systemd units with the autoupdate label, rootful and rootless
    if gsh "$id" 'command -v podman >/dev/null 2>&1'; then
        local pa pk pu
        pa=$(gsh "$id" "$PODAUTO_SH" dry | python3 -I "$PP_LIB_DIR/podauto.py" plan)
        if [ "${pa%%$'\t'*}" != none ]; then
            apps+=(podman-auto); notes+=("$(sed -n 2p <<<"$pa"): updated by Podman's own updater, inside pve-patchpilot's snapshot and health check")
        fi
        while IFS=$'\t' read -r pk pu _; do
            [ "$pk" = timer ] && notes+=("podman-auto-update.timer is enabled for $pu: it updates outside pve-patchpilot's snapshot; with podman-auto, disable it ($([ "$pu" = root ] && echo "systemctl disable --now podman-auto-update.timer" || echo "systemctl --user -M $pu@ disable --now podman-auto-update.timer"))")
        done < <(tail -n +3 <<<"$pa")
    fi

    # --- health checks from listening ports
    gsh "$id" 'ss -Htlnp 2>/dev/null' | parse_listeners >"$tmp/ports"
    while read -r port proc; do
        owner=$proc; proj=-
        if [ "$proc" = docker-proxy ]; then
            cname=""; proj=""   # read leaves them untouched when the port has no entry
            read -r cname proj < <(awk -v p="$port" '$1==p{print $2, $3}' "$tmp/dports")
            owner=${cname:-docker}; proj=${proj:--}
        fi
        if [ "$port" = 53 ]; then
            spec="dns:{ip}:debian.org"; check_spec "$id" "$ip" "$spec" || spec=""
        else
            spec=$(first_passing_check "$id" "$ip" "$port" "$owner") || spec=""
        fi
        [ -z "$spec" ] && { notes+=("port $port ($owner) is listening but no check passed from the host (firewall?)"); continue; }
        key=$owner; [[ $spec == dns:* ]] && key="$owner:dns"   # a DNS check doesn't use up the owner's slot
        if [ "$proj" != - ] && [[ $managed != *" $proj "* ]]; then
            later+=("$(q "$spec")   # $owner, compose project '$proj' is not managed")
        elif [ -n "${owner_has_check[$key]:-}" ] || [ "${#checks[@]}" -ge "$MAX_ACTIVE_CHECKS" ]; then
            later+=("$(q "$spec")   # $owner")
        else
            checks+=("$spec"); owner_has_check[$key]=1
        fi
    done <"$tmp/ports"

    # --- render
    printf '# %s%s %s -- drafted by pve-patchpilot discover on %s; review, then rename to %s.conf\n' "$L" "$id" "$name" "$(date +%F)" "$id"
    printf '# %s, package manager: %s, IPv4 %s%s\n' "$os" "$pm" "${ip:-?}" "${tags:+, PVE tags: $tags}"
    [[ " $DNS_IDS " == *" $id "* ]] && printf '# This guest is the host'\''s DNS server: it is processed last automatically (ORDER_LAST="dns").\n'
    rootsz=$(g_cfg "$id" | grep -v media=cdrom | sed -nE 's/^(rootfs|(scsi|virtio|sata|ide)0):.*size=([0-9]+)G.*/\3/p' | head -n1)
    if [ "${rootsz:-0}" -ge 200 ]; then
        settings=("KEEP_SNAPSHOTS=2            # ${rootsz}G root disk: on a thin pool each snapshot can grow toward that" "${settings[@]}")
    fi
    if [ "${#apps[@]}" -gt 0 ]; then
        printf 'APPS=('; local first=1 a; for a in "${apps[@]}"; do [ $first = 1 ] || printf ' '; q "$a"; first=0; done; printf ')\n'
    else
        printf '# APPS: none found -- OS packages only\n'
    fi
    local e; for e in "${extra[@]}"; do printf '%s\n' "$e"; done
    # data checks for apps whose data can be counted: an update that loses rows or files is rolled back
    local -a can=(); local x
    for x in "${apps[@]}"; do
        case $x in immich:*) can+=("$x") ;; pihole) can+=("preset:pihole") ;; esac
    done
    gsh "$id" '[ -d /var/lib/jellyfin/data ] && command -v sqlite3 >/dev/null' 2>/dev/null && can+=("preset:jellyfin")
    if [ ${#can[@]} -gt 0 ]; then
        printf 'CANARIES=('; local f2=1; for x in "${can[@]}"; do [ $f2 = 1 ] || printf ' '; q "$x"; f2=0; done
        printf ')   # data checks: these counts must not drop during an update (else: rollback)\n'
    fi
    local s; for s in "${settings[@]}"; do printf '%s\n' "$s"; done
    if [ "${#checks[@]}" -gt 0 ]; then
        printf 'CHECKS=('; local c f=1; for c in "${checks[@]}"; do [ $f = 1 ] || printf ' '; q "$c"; f=0; done; printf ')\n'
    else
        case $init in
            systemd) printf '# CHECKS: none (no reachable listening service) -- health = no new failed systemd units\n' ;;
            openrc)  printf '# CHECKS: none (no reachable listening service) -- health = no new crashed OpenRC services\n' ;;
            *)       printf '# CHECKS: none (no reachable listening service) -- WARNING: no systemd/OpenRC, so the guest only has to be running; add a CHECKS entry\n' ;;
        esac
    fi
    local l; for l in "${later[@]}"; do printf '#CHECKS+=(%s\n' "${l/   #/)   #}"; done
    local n; for n in "${notes[@]}"; do printf '# NOTE: %s\n' "$n"; done
}

discover_main() {
    local write=0 ids=() id out target L
    while [ $# -gt 0 ]; do
        case $1 in
            --guest) ids+=("$2"); shift 2 ;;
            --write) write=1; shift ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;;
            *) die "unknown option $1" ;;
        esac
    done
    if [ "${#ids[@]}" -eq 0 ]; then
        mapfile -t ids < <(all_guest_ids)
    fi
    DNS_IDS=$(dns_guests | paste -sd' ')
    DISC_TMP=$(mktemp -d); trap 'rm -rf "$DISC_TMP"' EXIT
    for id in "${ids[@]}"; do
        g_cfg "$id" >/dev/null 2>&1 || { say "$id: no such guest"; continue; }
        L=$(g_label "$id")
        if g_cfg "$id" | finds '^template: 1'; then say "$L$id: template, skipped"; continue; fi
        if ! g_agent_enabled "$id"; then say "$L$id $(g_name "$id"): guest agent not enabled, so it is not updated (set agent: 1 and install qemu-guest-agent)"; continue; fi
        if [ "$(g_status "$id")" != running ]; then
            say "$L$id $(g_name "$id"): stopped, not inspected (discover never starts guests); without a config it gets OS updates + the failed-unit health check"
            continue
        fi
        if [ "$L" = VM ] && ! g_agent_up "$id"; then say "VM$id $(g_name "$id"): guest agent not responding, not inspected"; continue; fi
        out=$(discover_guest "$id")
        if [ "$write" = 1 ]; then
            target="$PP_CONF_DIR/guests.d/$id.conf"
            [ -e "$target" ] && target+=".discovered"
            mkdir -p "$PP_CONF_DIR/guests.d"; printf '%s\n' "$out" >"$target"
            if [[ $target == *.discovered ]]; then say "$L$id: existing config kept; draft in $target (compare: diff -u ${target%.discovered} $target)"
            else say "$L$id: wrote $target"; fi
        else
            printf '%s\n\n' "$out"
        fi
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then discover_main "$@"; fi
