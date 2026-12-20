# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# links.sh -- functions only, sourced by guests.sh: the broken-link finder.
#
#   pve-patchpilot links [--guest ID] [--dead]
#
# Reads the config files of each running guest (compose project folders and /opt/*, two levels deep, config file
# types only, data folders skipped; nginx/Caddy/HAProxy/Traefik configs; LINK_PATHS), finds the LAN addresses they
# point at (private IPv4, .lan/.local/... names, this host's guest names; not Docker-internal networks, not public
# sites), tries each one from inside that guest, and explains the dead ones (old address of a guest, a network this
# host isn't on, a guest that doesn't answer on that port). Lines can contain passwords: only file, line, setting
# name and scheme://host:port are ever shown or stored.
# Nightly (LINK_CHECK=1): a notice for each link that is dead now and wasn't last time. LINK_IGNORE: space-separated
# file globs or host[:port] to leave out (LINK_IGNORE and LINK_PATHS also per guest in guests.d/ID.conf). State: $PP_STATE_DIR/links-<label>.tsv (last result per guest).

LINKS_COLLECT_SH='cfgdirs() {
    if command -v docker >/dev/null 2>&1; then
        docker compose ls -a --format json 2>/dev/null | grep -o "\"ConfigFiles\":\"[^\"]*\"" | cut -d\" -f4 | tr , "\n" |
            while read -r f; do [ -n "$f" ] && dirname "$f"; done
    fi
    for d in /opt/*; do [ -d "$d" ] && echo "$d"; done
}
{ cfgdirs | sort -u | while read -r d; do
      find "$d" -maxdepth 2 \( -name node_modules -o -name .git -o -name postgres -o -name pgdata -o -name library \
          -o -name upload -o -name uploads -o -name cache -o -name thumbs -o -name model-cache -o -name encoded-video \
          -o -name backups \) -prune -o -type f -size -512k \( -name "*.yml" -o -name "*.yaml" -o -name "*.env" \
          -o -name ".env" -o -name "*.json" -o -name "*.conf" -o -name "*.toml" -o -name "*.ini" -o -name "*.cfg" \
          -o -name "*.xml" -o -name "*.properties" \) -print 2>/dev/null
  done
  ls /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf /etc/caddy/Caddyfile /etc/haproxy/haproxy.cfg \
     /etc/traefik/*.yml /etc/traefik/*.yaml /etc/traefik/*.toml 2>/dev/null
  for p in $1; do [ -e "$p" ] && find "$p" -maxdepth 2 -type f -size -512k 2>/dev/null; done   # LINK_PATHS: globs expand here
} | sort -u | head -n 400 | while read -r f; do
    grep -IHnE "://|([0-9]{1,3}\.){3}[0-9]{1,3}" "$f" 2>/dev/null | head -n 200
done | head -n 5000
echo "@@nets"
ip -4 route 2>/dev/null | awk "/ dev (docker[0-9]*|br-[0-9a-f]+|veth[^ ]*) /{print \$1}"'

# probe in the guest: "host port" args (sanitised by the caller) -> "host port ok|dead|noname|unknown"
LINKS_PROBE_SH='for a in "$@"; do h=${a% *}; p=${a#* }; r=unknown
    case $h in *[!0-9.]*) getent hosts "$h" >/dev/null 2>&1 || { echo "$h $p noname"; continue; } ;; esac
    if [ "$p" = - ]; then
        if command -v ping >/dev/null 2>&1; then ping -c1 -W2 "$h" >/dev/null 2>&1 && r=ok || r=dead; fi
    elif command -v bash >/dev/null 2>&1; then
        timeout 4 bash -c "exec 3<>/dev/tcp/$h/$p" >/dev/null 2>&1 && r=ok || r=dead
    elif command -v nc >/dev/null 2>&1; then
        nc -z -w3 "$h" "$p" >/dev/null 2>&1 && r=ok || r=dead
    fi
    echo "$h $p $r"
done'

link_ignored() { # file target -> rc 0 when LINK_IGNORE matches
    local g f=$1 t=$2 hp=${2#*://}
    for g in ${LINK_IGNORE:-}; do
        # shellcheck disable=SC2053
        [[ $f == $g || $hp == "$g" || ${hp%%:*} == "$g" ]] && return 0
    done
    return 1
}

# links_guest ID OUTFILE -> classified lines (file line key target status note) for one running guest; rc 1 = skipped
# links_guest_table -> "label<TAB>name<TAB>configured-ip<TAB>" per guest of this node, read straight from the config
# files (pct/qm config per guest is far too slow to repeat for every scanned guest); cached for the run
links_guest_table() {
    [ -n "${LINKS_GT:-}" ] && { printf '%s\n' "$LINKS_GT"; return; }
    local f id lab
    LINKS_GT=$(for f in "$PP_PVE_DIR"/lxc/*.conf "$PP_PVE_DIR"/qemu-server/*.conf; do
        [ -r "$f" ] || continue
        id=${f##*/}; id=${id%.conf}; [[ $f == */lxc/* ]] && lab=CT || lab=VM
        awk -v l="$lab$id" '/^\[/{exit} /^(hostname|name):/{n=$2} /^(net0|ipconfig0):/ && match($0, /[ ,]ip=[0-9.]+\//){ip=substr($0, RSTART+4, RLENGTH-5)}
            END{printf "%s\t%s\t%s\t\n", l, n, ip}' "$f"
    done)
    printf '%s\n' "$LINKS_GT"
}

links_guest() {
    local id=$1 out=$2 w raw names args=() l h p f ln k t s n
    w=$(mktemp -d)
    raw=$(GUEST_CMD_TIMEOUT=120 gsh "$id" "$LINKS_COLLECT_SH" "${LINK_PATHS:-}") || { rm -rf "$w"; return 1; }
    names=$(links_guest_table | cut -f2 | sed '/^$/d' | paste -sd,)
    sed '/^@@nets$/,$d' <<<"$raw" | python3 -I "$PP_LIB_DIR/links.py" extract "$(sed '1,/^@@nets$/d' <<<"$raw" | paste -sd,)" "$names" >"$w/refs"
    while IFS=$'\t' read -r _ _ _ _ h p; do
        [[ $h =~ ^[A-Za-z0-9.-]+$ && ( $p == - || $p =~ ^[0-9]+$ ) ]] && args+=("$h $p")
    done < <(sort -t$'\t' -k5,6 -u "$w/refs")
    : >"$w/probes"
    [ ${#args[@]} -gt 0 ] && GUEST_CMD_TIMEOUT=600 gsh "$id" "$LINKS_PROBE_SH" "${args[@]}" >"$w/probes" 2>/dev/null
    if [ -r "$PP_STATE_DIR/addresses.tsv" ]; then awk -F'\t' '{print $1"\t\t"$2"\t"$5}' "$PP_STATE_DIR/addresses.tsv"; fi >"$w/guests.tmp"
    links_guest_table >"$w/guests"
    awk -F'\t' 'NR==FNR {n[$1]=$2; next} {print $1"\t"n[$1]"\t"$3"\t"$4}' "$w/guests" "$w/guests.tmp" >>"$w/guests"
    ip -4 route | awk '/proto kernel/ && /scope link/ {print $1}' >"$w/hostnets"
    python3 -I "$PP_LIB_DIR/links.py" classify "$w/refs" "$w/probes" "$w/guests" "$w/hostnets" >"$w/all"
    while IFS=$'\t' read -r f ln k t s n; do link_ignored "$f" "$t" || printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$f" "$ln" "$k" "$t" "$s" "$n"; done <"$w/all" >"$out"
    rm -rf "$w"
}

# links_guest_conf ID OUTFILE -> links_guest with the guest's own LINK_PATHS / LINK_IGNORE from guests.d/ID.conf
links_guest_conf() {
    ( if [ -r "$PP_CONF_DIR/guests.d/$1.conf" ]; then conf_load guest "$PP_CONF_DIR/guests.d/$1.conf" 2>/dev/null || true; fi
      links_guest "$@" )
}

# link_watch -- nightly: notice for each link that is dead now and wasn't in the last run
link_watch() {
    local id st f lab prev tmp key
    [ "${LINK_CHECK:-1}" = 1 ] || return 0
    links_guest_table >/dev/null   # fills the cache once (links_guest reads it from subshells)
    for id in "$@"; do
        st=$(g_status "$id"); [ "$st" = running ] || continue
        [ "$(g_kind "$id")" = qemu ] && ! g_agent_up "$id" && continue
        lab=$(g_label "$id")$id; f=$PP_STATE_DIR/links-$lab.tsv; tmp=$(mktemp)
        links_guest_conf "$id" "$tmp" || { rm -f "$tmp"; continue; }
        while IFS=$'\t' read -r fl ln k t s n; do
            [ "$s" = dead ] || [ "$s" = noname ] || continue
            key="$fl"$'\t'"$t"
            prev=$(awk -F'\t' -v f="$fl" -v t="$t" '$1==f && $4==t {print $5; exit}' "$f" 2>/dev/null)
            [ "$prev" = dead ] || [ "$prev" = noname ] && continue
            notice "link:$lab:$(md5sum <<<"$key" | cut -c1-10)" "$lab $(g_name "$id"): $fl line $ln${k:+ ($k)} points to $t, which doesn't answer${n:+: $n}. To leave it out: LINK_IGNORE=\"$fl\""
        done <"$tmp"
        mv "$tmp" "$f"
    done
}

cmd_links() {
    local sel=() dead=0 id tmp n=0 nd=0 f ln k t s note
    while [ $# -gt 0 ]; do
        case $1 in
            --guest) sel+=("${2:?--guest needs an ID}"); shift ;;
            --dead) dead=1 ;;
            -h|--help) sed -n '/^#   pve-patchpilot links/,/^# Nightly/p' "$PP_LIB_DIR/links.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
            *) die "unknown argument: $1" ;;
        esac; shift
    done
    [ ${#sel[@]} -gt 0 ] || mapfile -t sel < <(running_guest_ids)
    tmp=$(mktemp); links_guest_table >/dev/null
    for id in "${sel[@]}"; do
        [ "$(g_status "$id")" = running ] || { echo "$(g_label "$id")$id $(g_name "$id"): not running, skipped"; continue; }
        if [ "$(g_kind "$id")" = qemu ] && ! g_agent_up "$id"; then echo "VM$id $(g_name "$id"): guest agent not answering, skipped"; continue; fi
        links_guest_conf "$id" "$tmp" || { echo "$(g_label "$id")$id $(g_name "$id"): could not read its configs"; continue; }
        [ -s "$tmp" ] || continue
        [ "$dead" = 1 ] && ! grep -qE $'\t(dead|noname)\t' "$tmp" && continue
        echo "$(g_label "$id")$id $(g_name "$id"):"
        while IFS=$'\t' read -r f ln k t s note; do
            n=$((n + 1))
            case $s in ok) [ "$dead" = 1 ] && continue; m="ok  " ;; dead|noname) m="DEAD"; nd=$((nd + 1)) ;; *) m="?   " ;; esac
            printf '  %s %-44s %s:%s%s%s\n' "$m" "$t" "$f" "$ln" "$([ "$k" != - ] && echo " ($k)")" "${note:+  $note}"
        done <"$tmp"
    done
    rm -f "$tmp"
    echo; echo "$n link(s), $nd dead"
}
