# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# radar.sh -- functions only, sourced by guests.sh: security radar and end-of-life radar (logic in secradar.py).
#
# Security radar (SECURITY_RADAR=1):
#   - apps: published GitHub security advisories of the app's repository (pins/Immich, helper apps, Pi-hole, vendor
#     packages listed in ADVISORY_REPOS) are matched against the installed version. Affecting advisories -> a notice
#     (per advisory, repeated weekly). High or critical with a fix inside the pin policy -> that fix skips
#     PIN_MIN_AGE_DAYS (the waiting period is for unknown bugs, not for known holes).
#   - OS packages (CVE_LOOKUP=osv): which CVEs tonight's pending updates fix (OSV.dev, queried with source package names
#     and versions only; nothing else about the host is sent), with the distribution's or the CVSS severity, and
#     whether CISA lists them as actively exploited (KEV) -> high-priority notice.
# Security repository check (SECURITY_REPO_CHECK=1): Debian/Ubuntu without their release's security repository.
# End-of-life radar (EOL_RADAR=1): the guest's OS release and the runtimes found in it (Node.js, PostgreSQL also in
#   containers, MariaDB, Redis, PHP, Docker Engine), and the host's Proxmox VE, against endoflife.date: end of life
#   -> a notice (monthly), ending within 90 days -> a notice. `doctor` shows both.
# Downloads are cached in $PP_STATE_DIR/radar (advisories and KEV for a day, end-of-life data for a week, OSV records
# for 30 days); without network the cached copies are used, and without any copy the radar is silently skipped.

RADAR_DIR=$PP_STATE_DIR/radar
# vendor package -> GitHub repository with security advisories (extend per guest or globally with ADVISORY_REPOS)
RADAR_PKG_REPOS='jellyfin-server=jellyfin/jellyfin ntfy=binwiederhier/ntfy caddy=caddyserver/caddy traefik=traefik/traefik
grafana=grafana/grafana gitea=go-gitea/gitea forgejo=forgejo/forgejo'

# radar_fetch URL FILE HOURS [curl args...] -> rc 0 when FILE (fresh, or an older copy after a failed refresh) exists
radar_fetch() {
    local url=$1 f=$2 h=$3; shift 3
    mkdir -p "${f%/*}"
    if [ -s "$f" ] && [ -z "$(find "$f" -mmin "+$((h * 60))" 2>/dev/null)" ]; then return 0; fi
    if curl -fsS -m 30 -A pve-patchpilot "$@" "$url" -o "$f.tmp" 2>/dev/null && [ -s "$f.tmp" ]; then mv "$f.tmp" "$f"; else rm -f "$f.tmp"; fi
    [ -s "$f" ]
}
radar_ghsa() { # owner/repo -> path of the cached advisory list (rc 1 if none)
    local f=$RADAR_DIR/ghsa-${1//\//_}.json
    if [ -s "$f" ] && [ -z "$(find "$f" -mmin +1440 2>/dev/null)" ]; then echo "$f"; return 0; fi
    mkdir -p "$RADAR_DIR"
    if gh_api "repos/$1/security-advisories?state=published&per_page=100" >"$f.tmp" 2>/dev/null && [ -s "$f.tmp" ]; then mv "$f.tmp" "$f"; else rm -f "$f.tmp"; fi
    [ -s "$f" ] && echo "$f"
}

# in the guest: the apps whose versions can be matched: "repo<TAB>version<TAB>label"
RADAR_APPS_SH='if command -v pihole >/dev/null 2>&1; then
    pihole -v 2>/dev/null | awk "/ version is /{c=\$1; v=\$4; sub(/^v/, \"\", v)
        r = (c == \"Core\") ? \"pi-hole/pi-hole\" : (c == \"Web\") ? \"pi-hole/web\" : (c == \"FTL\") ? \"pi-hole/FTL\" : \"\"
        if (r != \"\" && v ~ /^[0-9]/) printf \"%s\t%s\tPi-hole %s\n\", r, v, c}"
fi
for kv in $1; do p=${kv%%=*}; r=${kv#*=}
    v=$(dpkg-query -W -f "\${Version}" "$p" 2>/dev/null) || continue; [ -n "$v" ] || continue
    printf "%s\t%s\t%s\n" "$r" "$(printf %s "$v" | sed "s/^[0-9]*://; s/[+~-].*//")" "$p"
done
exit 0'

# radar_apps ID NAME -> sets ADVISORIES (result line) and sends notices; also called for helper/pin apps via radar_app
radar_apps() {
    local id=$1 name=$2 a repo v label line pins=""
    ADVISORIES=""
    [ "${SECURITY_RADAR:-1}" = 1 ] || return 0
    # pinned apps (incl. Immich) and helper apps: version from the guest, repository from the config
    for a in "${APPS[@]}"; do
        a=$(normalise_app "$a")
        case $a in
            pin:*) local dir var r; IFS=: read -r _ dir var r _ <<<"$a"
                   v=$(gsh "$id" 'sed -n "s/^$2=//p" "$1/.env" | tr -d "\"'"'"' "' "$dir" "$var" 2>/dev/null)
                   [ -n "$v" ] && pins+="$r"$'\t'"$v"$'\t'"$var"$'\n' ;;
            helper) [ -n "$HELPER_REPO" ] && v=$(helper_version "$id" 2>/dev/null) && [ -n "$v" ] &&
                       pins+="$HELPER_REPO"$'\t'"$v"$'\t'"${HELPER_REPO#*/}"$'\n' ;;
        esac
    done
    while IFS=$'\t' read -r repo v label; do
        [ -n "$repo" ] && [ -n "$v" ] && radar_app "$id" "$name" "$repo" "$v" "$label"
    done < <(printf '%s' "$pins"; gsh "$id" "$RADAR_APPS_SH" "$RADAR_PKG_REPOS ${ADVISORY_REPOS[*]}" 2>/dev/null)
    return 0
}

radar_sev_counts() { # severities, one per line -> "2 critical, 4 high, ..." (most severe first)
    awk '{c[$1]++} END{n = split("critical high medium moderate low unknown", o, " ")
        for (i = 1; i <= n; i++) if (c[o[i]]) printf "%s%d %s", (k++ ? ", " : ""), c[o[i]], o[i]}'
}
radar_severe() { # REPO VERSION -> rc 0 if a high/critical advisory affects VERSION (no notices; for the pin fast lane)
    local f; f=$(radar_ghsa "$1") || return 1
    python3 -I "$PP_LIB_DIR/secradar.py" ghsa "$2" 2>/dev/null <"$f" | awk -F'\t' '$2=="high"||$2=="critical"{f=1} END{exit !f}'
}
host_eol_lines() { # the host's own release lines for radar_eol
    local v; v=$(pveversion 2>/dev/null | sed -n 's|^pve-manager/\([0-9]*\)\..*|\1|p')
    [ -n "$v" ] && printf 'proxmox-ve\t%s\tProxmox VE %s\n' "$v" "$(pveversion 2>/dev/null | sed -n 's|^pve-manager/\([0-9.]*\).*|\1|p')"
    . /etc/os-release 2>/dev/null && [ "${ID:-}" = debian ] && printf 'debian\t%s\tDebian %s (host)\n' "${VERSION_ID%%.*}" "$VERSION_ID"
}

# radar_app ID NAME REPO VERSION LABEL -> rc 0 if a high/critical advisory affects VERSION (notices sent, ADVISORIES set)
radar_app() {
    local id=$1 name=$2 repo=$3 v=$4 label=$5 f rows n top sev ghsa patched cve sum crit=1 comp=""
    f=$(radar_ghsa "$repo") || return 1
    [[ $repo == pi-hole/* ]] && comp=${label##* }   # Pi-hole's advisories name fixes per component (Core/Web/FTL)
    rows=$(python3 -I "$PP_LIB_DIR/secradar.py" ghsa "$v" ${comp:+"$comp"} 2>/dev/null <"$f")
    [ -n "$rows" ] || return 1
    n=$(grep -c . <<<"$rows")
    top=$(cut -f2 <<<"$rows" | radar_sev_counts)
    ADVISORIES+="${ADVISORIES:+; }$label ${v}: $top"
    while IFS=$'\t' read -r ghsa sev cve patched _ sum; do
        [[ $sev == critical || $sev == high ]] && crit=0
        notice "ghsa:$GL$id:$ghsa" "$GL$id $name: $label $v is affected by $ghsa ($sev${cve:+, $cve}): $sum. Fixed in: $patched" "$([ "$sev" = critical ] && echo urgent)"
    done < <(head -n 5 <<<"$rows")
    [ "$n" -gt 5 ] && log "  $label $v: $((n - 5)) more advisories (pve-patchpilot doctor lists them)"
    return $crit
}

# ---------- OS packages: which CVEs the pending update fixes ----------
# in the guest (apt): "source installed-source-version candidate-source-version" per pending source package, after
# "@@os ID VERSION_ID VERSION"
RADAR_PKGS_APT_SH='. /etc/os-release 2>/dev/null; echo "@@os ${ID:-?} ${VERSION_ID:-?} ${VERSION:-}"
apt-get -s full-upgrade 2>/dev/null | awk "/^Inst /{v=\$0; sub(/^[^(]*\\(/, \"\", v); split(v, a, \" \"); print \$2, a[1]}" |
awk -v w="${1:-}" "index(w, \" \" \$1 \" \") == 0" |
while read -r p cv; do
    s=$(apt-cache show --no-all-versions "$p=$cv" 2>/dev/null | sed -n "s/^Source: //p" | head -n 1)
    sn=${s%% *}; sv=$(printf "%s" "$s" | sed -n "s/.*(\(.*\)).*/\1/p")
    [ -n "$sn" ] || sn=$p; [ -n "$sv" ] || sv=$(printf "%s" "$cv" | sed "s/+b[0-9]*$//")
    iv=$(dpkg-query -W -f "\${source:Version}" "$p" 2>/dev/null)
    [ -n "$iv" ] && [ "$iv" != "$sv" ] && echo "$sn $iv $sv"
done | sort -u
exit 0'

# radar_os ID NAME PM -> sets FIXES (result line); KEV hits -> high-priority notice
radar_os() {
    local id=$1 name=$2 pm=$3 w eco fixed ids rows kev n top cves
    FIXES=""
    [ "${SECURITY_RADAR:-1}" = 1 ] && [ "${CVE_LOOKUP:-osv}" = osv ] && [ "$pm" = apt-get ] || return 0
    w=$(mktemp -d)
    # (not what waits for a test guest: tonight's update doesn't fix that yet)
    gsh "$id" "$RADAR_PKGS_APT_SH" "$([ -s "$RUN_DIR/tfwait.$id" ] && echo " $(cut -f1 "$RUN_DIR/tfwait.$id" | paste -sd' ') ")" >"$w/raw" 2>/dev/null
    read -r _ a b c < <(grep '^@@os' "$w/raw")
    eco=$(python3 -I "$PP_LIB_DIR/secradar.py" ecosystem "${a:-?}" "${b:-?}" "${c:-}")
    grep -v '^@@os' "$w/raw" >"$w/pkgs"
    if [ -z "$eco" ] || [ ! -s "$w/pkgs" ]; then rm -rf "$w"; return 0; fi
    python3 -I "$PP_LIB_DIR/secradar.py" osv-query "$eco" <"$w/pkgs" >"$w/q.json"
    if ! curl -fsS -m 60 -A pve-patchpilot -H 'Content-Type: application/json' -d @"$w/q.json" \
            "${PP_OSV_API:-https://api.osv.dev}/v1/querybatch" -o "$w/r.json" 2>/dev/null; then
        log "  CVE lookup (OSV) failed; skipped"; rm -rf "$w"; return 0
    fi
    python3 -I "$PP_LIB_DIR/secradar.py" osv-fixed "$w/pkgs" "$w/r.json" >"$w/fixed"
    ids=$(cut -f2 "$w/fixed" | tr ',' '\n' | sed '/^$/d' | sort -u)
    if [ -z "$ids" ]; then rm -rf "$w"; return 0; fi
    mkdir -p "$RADAR_DIR/osv"
    for v in $(head -n 60 <<<"$ids"); do
        radar_fetch "${PP_OSV_API:-https://api.osv.dev}/v1/vulns/$v" "$RADAR_DIR/osv/$v.json" 720 >/dev/null
    done
    # shellcheck disable=SC2046
    rows=$(python3 -I "$PP_LIB_DIR/secradar.py" vulns "$RADAR_DIR/osv" $(head -n 60 <<<"$ids"))
    n=$(grep -c . <<<"$ids")
    top=$(cut -f3 <<<"$rows" | grep -v '^unknown$' | radar_sev_counts)
    FIXES="$n CVE(s)${top:+ ($top)}"
    log "  pending updates fix $FIXES: $(cut -f1,2 "$w/fixed" | awk -F'\t' '{n=split($2, a, ","); printf "%s%s (%d)", (k++ ? ", " : ""), $1, n}')"
    cves=$(cut -f2 <<<"$rows" | grep '^CVE-' | sort -u)
    if [ -n "$cves" ] && radar_fetch "${PP_KEV_URL:-https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json}" "$RADAR_DIR/kev.json" 24; then
        # shellcheck disable=SC2086
        kev=$(python3 -I "$PP_LIB_DIR/secradar.py" kev "$RADAR_DIR/kev.json" $cves)
        if [ -n "$kev" ]; then
            FIXES+="; actively exploited: $(cut -f1 <<<"$kev" | paste -sd' ')"
            while IFS=$'\t' read -r c added vname; do
                notice "kev:$GL$id:$c" "$GL$id $name: tonight's update fixes $c, which CISA lists as actively exploited (since $added: $vname)" urgent
            done <<<"$kev"
            KEV_HIT=1
        fi
    fi
    rm -rf "$w"
    return 0
}

# ---------- end of life ----------
# in the guest: "product<TAB>cycle<TAB>what" for the OS and the runtimes found
RADAR_EOL_SH='. /etc/os-release 2>/dev/null
case ${ID:-} in
    debian) printf "debian\t%s\tDebian %s\n" "${VERSION_ID%%.*}" "$VERSION_ID" ;;
    ubuntu) printf "ubuntu\t%s\tUbuntu %s\n" "$VERSION_ID" "$VERSION_ID" ;;
    alpine) printf "alpine-linux\t%s\tAlpine %s\n" "$(echo "$VERSION_ID" | cut -d. -f1,2)" "$VERSION_ID" ;;
    almalinux) printf "almalinux\t%s\tAlmaLinux %s\n" "${VERSION_ID%%.*}" "$VERSION_ID" ;;
esac
if command -v node >/dev/null 2>&1; then v=$(node -v 2>/dev/null); v=${v#v}; [ -n "$v" ] && printf "nodejs\t%s\tNode.js %s\n" "${v%%.*}" "$v"; fi
for p in /usr/lib/postgresql/*/bin/postgres; do [ -x "$p" ] || continue
    v=$("$p" --version 2>/dev/null | awk "{print \$3}"); [ -n "$v" ] && printf "postgresql\t%s\tPostgreSQL %s\n" "${v%%.*}" "$v"; done
for b in mariadbd mysqld; do command -v $b >/dev/null 2>&1 || continue
    v=$($b --version 2>/dev/null | grep -oE "[0-9]+\.[0-9]+\.[0-9]+-MariaDB" | head -n 1); [ -n "$v" ] &&
        printf "mariadb\t%s\tMariaDB %s\n" "$(echo "$v" | cut -d. -f1,2)" "${v%-MariaDB}"; break; done
if command -v redis-server >/dev/null 2>&1; then v=$(redis-server --version 2>/dev/null | sed -n "s/.* v=\([0-9.]*\).*/\1/p")
    [ -n "$v" ] && printf "redis\t%s\tRedis %s\n" "$(echo "$v" | cut -d. -f1,2)" "$v"; fi
if command -v php >/dev/null 2>&1; then v=$(php -r "echo PHP_MAJOR_VERSION.\".\".PHP_MINOR_VERSION;" 2>/dev/null)
    [ -n "$v" ] && printf "php\t%s\tPHP %s\n" "$v" "$v"; fi
if command -v docker >/dev/null 2>&1; then
    v=$(docker version --format "{{.Server.Version}}" 2>/dev/null); [ -n "$v" ] && printf "docker-engine\t%s\tDocker Engine %s\n" "${v%%.*}" "$v"
    docker ps --format "{{.Names}} {{.Image}}" 2>/dev/null | while read -r n i; do
        case $i in *postgres*|*pgvecto*|*vectorchord*|*postgis*)
            v=$(docker exec "$n" postgres --version 2>/dev/null | awk "{print \$3}")
            [ -n "$v" ] && printf "postgresql\t%s\tPostgreSQL %s (container %s)\n" "${v%%.*}" "$v" "$n" ;;
        esac
    done
fi
exit 0'

# radar_eol ID NAME [LINES] -> notices for end-of-life software; sets EOL (result line). LINES: product/cycle/what lines
# (the host passes its own); default: detected in the guest
radar_eol() {
    local id=$1 name=$2 lines=${3:-} prod cyc what st d left latest
    EOL=""
    [ "${EOL_RADAR:-1}" = 1 ] || return 0
    [ -n "$lines" ] || lines=$(gsh "$id" "$RADAR_EOL_SH" 2>/dev/null)
    while IFS=$'\t' read -r prod cyc what; do
        [ -n "$prod" ] && [ -n "$cyc" ] || continue
        radar_fetch "${PP_EOL_API:-https://endoflife.date/api/v1}/products/$prod/" "$RADAR_DIR/eol-$prod.json" 168 || continue
        IFS=$'\t' read -r st d left latest < <(python3 -I "$PP_LIB_DIR/secradar.py" eol "$RADAR_DIR/eol-$prod.json" "$cyc" "$(date +%F)")
        case $st in
            eol)  EOL+="${EOL:+; }$what: end of life since $d"
                  notice "eol:$GL$id:$prod:$cyc:$(date +%Y-%m)" "$GL$id $name: $what is end of life since $d: no more security fixes. Move to a supported version (endoflife.date/$prod)" ;;
            soon) EOL+="${EOL:+; }$what: end of life on $d"
                  notice "eolsoon:$GL$id:$prod:$cyc:$(date +%Y-%m)" "$GL$id $name: $what reaches end of life on $d ($left days): plan the move to a supported version (endoflife.date/$prod)" ;;
        esac
    done <<<"$lines"
    return 0
}

# Security repository (SECURITY_REPO_CHECK=1): a Debian/Ubuntu guest without its release's security repository looks up to
# date while it gets no security fixes. Printed: @@os ID CODENAME, @@conf SUITE (apt's configured package sources; asks
# apt, so .list, deb822 and disabled entries are all read as apt reads them), @@have SUITE|CODENAME (package lists apt
# holds). Neither command takes a lock, writes, or uses the network. No VERSION_ID (testing/sid): no @@os line.
SECREPO_SH='. /etc/os-release 2>/dev/null
case ${ID:-} in debian|ubuntu) ;; *) exit 0 ;; esac
[ -n "${VERSION_ID:-}" ] && [ -n "${VERSION_CODENAME:-}" ] || exit 0
u=$(apt-get --print-uris update 2>/dev/null) || exit 0
echo "@@os $ID $VERSION_CODENAME"
printf "%s\n" "$u" | sed -n "s|.*/dists/\(.*\)/[^/]*/binary-.*|@@conf \1|p" | sort -u
apt-get indextargets --format "@@have \$(RELEASE)|\$(CODENAME)" "Created-By: Packages" 2>/dev/null | sort -u
exit 0'
# secrepo_state < SECREPO_SH output -> ok | unknown | missing ID CODENAME | other ID CODENAME SUITES | nolist ID CODENAME
# (tab-separated)   (pure, unit-tested)
secrepo_state() {
    awk '
        $1 == "@@os" { id = $2; cn = $3 }
        $1 == "@@conf" { conf[$2] = 1; nc++ }
        $1 == "@@have" { split($2, h, "|"); have[h[1]] = h[2]; nh++ }
        function alias(s) { return s ~ /^(old)*stable(-security|\/updates)$/ }
        END {
            if (cn == "") { print "unknown"; exit }
            for (s in conf) {
                if (s !~ /(-security|\/updates)$/) continue
                # "stable-security": which release that is, only the downloaded list tells
                if (s == cn "-security" || s == cn "/updates" ||
                    (alias(s) && (!(s in have) || have[s] == "" || have[s] == cn || have[s] == cn "-security"))) {
                    if (nh > 0 && !(s in have)) nolist = 1; else good = 1
                } else other = other (other == "" ? "" : " ") s
            }
            if (good) print "ok"
            else if (nolist) printf "nolist\t%s\t%s\n", id, cn
            else if (other != "") printf "other\t%s\t%s\t%s\n", id, cn, other
            else printf "missing\t%s\t%s\n", id, cn
        }'
}
# secrepo_check ID NAME [LINES] -> notice when the security repository is missing, for another release, or never
# downloaded; sets SECREPO (result line). LINES: SECREPO_SH output (the host passes its own); default: run in the guest
secrepo_check() {
    local id=$1 name=$2 lines=${3:-} st os cn found line
    SECREPO=""
    [ "${SECURITY_REPO_CHECK:-1}" = 1 ] || return 0
    [ $# -ge 3 ] || lines=$(gsh "$id" "$SECREPO_SH" 2>/dev/null)
    IFS=$'\t' read -r st os cn found < <(secrepo_state <<<"$lines")
    case $st in missing|other|nolist) ;; *) return 0 ;; esac
    line="deb http://security.debian.org/debian-security $cn-security main"
    [ "$os" = ubuntu ] && line="deb http://security.ubuntu.com/ubuntu $cn-security main universe"
    case $st in
        missing) SECREPO="no security repository for $cn"
                 notice "secrepo:$GL$id:$st:$cn:$(date +%Y-%m)" "$GL$id $name: apt has no security repository for $cn, so this system gets no security fixes and only looks up to date. Add to its apt sources: $line" ;;
        other)   SECREPO="security repository is for $found, not $cn"
                 notice "secrepo:$GL$id:$st:$cn:$(date +%Y-%m)" "$GL$id $name: runs $cn, but its security repository is for another release ($found), so it gets no security fixes. Change its apt sources to: $line" ;;
        nolist)  SECREPO="security repository for $cn not downloaded"
                 notice "secrepo:$GL$id:$st:$cn:$(date +%Y-%m)" "$GL$id $name: the security repository for $cn is set up, but apt could not download its package list, so security fixes are missing. Look: apt-get update" ;;
    esac
    return 0
}
