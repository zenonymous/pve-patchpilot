# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# updates.sh -- functions only, sourced by guests.sh: OS package updates, application updates and the helper-script review.

# ---------- OS updates ----------
pending_pkgs() { # id pm [SIM-FILE] -> "name newversion" for each pending update (indexes already refreshed by os_pending)
    case $2 in   # apt: the simulation is kept in SIM-FILE for security_pkgs
        apt-get) gsh "$1" 'apt-get -s full-upgrade 2>/dev/null' | tee "${3:-/dev/null}" | apt_sim_pkgs ;;
        dnf|yum) gsh "$1" "$2 -q check-update 2>/dev/null" | dnf_check_pkgs ;;
    esac
}
security_pkgs() { # id pm [SIM-FILE] -> names of the pending security updates (the ones OS_UPDATE=security installs)
    case $2 in
        apt-get) if [ -n "${3:-}" ] && [ -s "$3" ]; then apt_sim_security_pkgs <"$3"
                 else gsh "$1" 'apt-get -s full-upgrade 2>/dev/null' | apt_sim_security_pkgs; fi ;;
        dnf|yum) gsh "$1" "$2 -q check-update --security 2>/dev/null" | dnf_check_pkgs | awk '{print $1}' ;;
    esac
}
APT_OPTS='-q -y -o Dpkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold'
detect_pm() { gsh "$1" 'for p in apt-get dnf yum apk; do command -v $p >/dev/null 2>&1 && { echo $p; exit 0; }; done; echo none'; }
# os_name ID -> the guest's PRETTY_NAME (for messages about guests it can't update)
os_name() { gsh "$1" '. /etc/os-release 2>/dev/null || . /usr/lib/os-release 2>/dev/null; echo "${PRETTY_NAME:-${ID:-an unknown OS}}"' 2>/dev/null | head -n 1 | tr -d '"\\'; }
# is_windows < guest config -> rc 0 for a Windows VM (PVE ostype win*, w2k*, wxp, wvista): its updates are Windows
# Update's job, and the guest agent can't run the sh scripts everything here is made of   (pure, unit-tested)
is_windows() { grep -qE '^ostype: (win|w2k|wxp|wvista)'; }

# apt_sim_count < "apt-get -s full-upgrade" output -> "TOTAL SECURITY"   (pure, unit-tested)
apt_sim_count() { awk "$AWK_APT_COUNT"; }
# apt_sim_security_pkgs < sim output -> package names whose candidate comes from a *-security origin
apt_sim_security_pkgs() { awk "$AWK_APT_SECPKGS"; }

# Scripts run in the guest: refresh the package lists, find the updates. "@@why REASON" = updates may be missing. That has
# to be said: apt exits 0 when a server can't be reached (it goes on with the old lists), dnf finds nothing at all when
# one repository is gone, and "nothing pending" would look like up to date. A refresh that fails is tried once more after
# 30 seconds. "@@end" = the script got to its end.
PENDING_APT_SH=$(cat <<'EOS'
lists() { e=$(apt-get -qq update 2>&1 >/dev/null) && ! printf '%s\n' "$e" | grep -q '^W: Failed to fetch'; }
if [ "$2" != norefresh ]; then
    rm -f "$1"   # a major-version pin left by a crashed run
    lists || { sleep 30; lists; } ||
        printf '@@why its package lists could not all be refreshed: %s\n' "$(printf '%s\n' "$e" | grep -E '^(E: |W: Failed to fetch)' | head -n 1 | cut -c4-)"
fi
s=$(apt-get -s full-upgrade 2>&1) ||
    printf "@@why apt can't work out its updates: %s\n" "$(printf '%s\n' "$s" | grep '^E: ' | head -n 1 | cut -c4-)"
printf '%s\n' "$s" | grep '^Inst '
echo "@@end"
EOS
)
PENDING_DNF_SH=$(cat <<'EOS'
look() { o=$("$1" -q check-update 2>/dev/null); rc=$?; [ $rc = 0 ] || [ $rc = 100 ]; }
look "$1" || { sleep 30; e=$("$1" -q check-update 2>&1 >/dev/null); look "$1"; } ||
    printf '@@why its package lists could not be refreshed: %s\n' "$(printf '%s\n' "$e" | grep -v '^ *$' | head -n 1 | sed 's/^[Ee]rror: *//')"
echo "$(printf '%s\n' "$o" | grep -cE '^[[:alnum:]]') $("$1" -q check-update --security 2>/dev/null | grep -cE '^[[:alnum:]]')"
echo "@@end"
EOS
)
PENDING_APK_SH=$(cat <<'EOS'
lists() { e=$(apk update -q 2>&1); }
lists || { sleep 30; lists; } ||
    printf '@@why its package lists could not all be refreshed: %s\n' "$(printf '%s\n' "$e" | grep -E '^(WARNING|ERROR): ' | head -n 1 | sed 's/^[A-Z]*: //')"
echo "$(apk version -l '<' 2>/dev/null | tail -n +2 | wc -l) 0"
echo "@@end"
EOS
)
# pending_why < output of these scripts -> why updates may be missing; nothing if all is well   (pure, unit-tested)
pending_why() {
    awk '/^@@why / {if (w == "") w = substr($0, 7)} /^@@end$/ {e = 1}
         END {if (w != "") print w; else if (!e) print "looking for them did not finish"}' | short_error
}
os_pending() { # id pm [norefresh] -> "TOTAL SECURITY [WHY]" (refreshes the package lists; WHY: updates may be missing)
    local out="" n="" why
    case $2 in
        apt-get) out=$(gsh "$1" "$PENDING_APT_SH" "$MAJOR_PIN_FILE" "${3:-refresh}"); n=$(apt_sim_count <<<"$out") ;;
        dnf|yum) out=$(gsh "$1" "$PENDING_DNF_SH" "$2"); n=$(grep -m 1 -E '^[0-9]+ [0-9]+$' <<<"$out") ;;
        apk)     out=$(gsh "$1" "$PENDING_APK_SH"); n=$(grep -m 1 -E '^[0-9]+ [0-9]+$' <<<"$out") ;;
        none)    echo "0 0"; return ;;   # (process_guest says so)
        *)       echo "0 0 no command could be run in it"; return ;;
    esac
    why=$(pending_why <<<"$out")
    printf '%s\n' "${n:-0 0}${why:+ $why}"
}
# not_looked ID NAME WHY -- updates may be missing: on the guest's result line, and in one notice for the whole run
not_looked() {
    local f="$RUN_DIR/notlooked"
    OS_NOTE="updates may be missing: $3"; log "  $OS_NOTE"
    { awk -F'\t' -v g="$GL$1" '$1 != g' "$f" 2>/dev/null; printf '%s\t%s\t%s\n' "$GL$1" "$2" "$3"; } >"$f.new" && mv "$f.new" "$f"
}
not_looked_notice() { # one for all guests: an outage of the internet connection is one problem, not fourteen
    local n key text
    [ -s "$RUN_DIR/notlooked" ] || return 0
    n=$(wc -l <"$RUN_DIR/notlooked"); key=$(cut -f1 "$RUN_DIR/notlooked" | paste -sd,)
    if [ "$n" = 1 ]; then text=$(awk -F'\t' '{print $1 " " $2 ": updates may be missing: " $3}' "$RUN_DIR/notlooked")
    else
        text="$n guests: updates may be missing"$'\n'$(head -n 6 "$RUN_DIR/notlooked" | awk -F'\t' '{print "  " $1 " " $2 ": " substr($3, 1, 130)}')
        [ "$n" -gt 6 ] && text+=$'\n'"  and $((n - 6)) more"
    fi
    notice "not-looked:$key" "$text"
}
# Fetching is a step of its own: when it fails (no connection, a server that no longer has the file, a full disk),
# nothing has been installed, so there is nothing to roll back. Tried twice; rc 75 = nothing was installed.
PP_FETCH_SH='pp_fetch() { "$@" >/dev/null || { echo "download failed; trying again in 30 seconds" >&2; sleep 30; "$@" >/dev/null; } || return 75; }
pp_apt_fetch() { apt-get -qq update >/dev/null 2>&1; apt-get "$@"; }
'
# os_update ID PM MODE(1|security) [NAMES to hold back, space-separated (apt/dnf)] -> rc 0 done, 75 nothing installed
# (the packages could not be downloaded), else failed. A package source that can't be refreshed doesn't stop the updates
# from the others: os_pending has just reported it.
# OS_ONLY (testfirst.sh: the rest waits for a test guest) = the names of the updates to install, with whatever they need
os_update() {
    local ex=${4:-} x xs="" pre=$PP_FETCH_SH ao=$APT_OPTS get="" iget="" upd="" sec="" c="" all="" tg="" only="" clean="" awkp
    for x in $ex ${MAJOR_EXCLUDE:-}; do xs+=" --exclude=$x"; done   # (dnf) quarantined + vendor majors (majors.sh)
    for x in ${OS_ONLY:-}; do [ "$x" = - ] || [[ " $ex ${MAJOR_EXCLUDE:-} " == *" $x "* ]] || only+="${only:+ }$x"; done
    # OS_OFFLINE=1 (rehearsal clone, which has no network): nothing is fetched, so apt installs what was downloaded
    # before the snapshot. No --no-download: apt can't fetch anything anyway, and that flag breaks local file: repos.
    if [ "${OS_OFFLINE:-0}" = 1 ]; then pre=""; c=" -C"
    else
        upd="apt-get -qq update >/dev/null 2>&1; "
        get="pp_fetch pp_apt_fetch $ao -d full-upgrade && "; iget="pp_fetch pp_apt_fetch $ao -d install --only-upgrade \$pk && "
    fi
    case $2 in dnf|yum)
        [ "$3" = security ] && [ -z "$only" ] && sec=" --security"
        all="$2 -y upgrade$sec${only:+ $only}"
        # MAJOR_TARGETS: the newest same-major version of held majors, before everything else
        [ -n "${MAJOR_TARGETS:-}" ] && [ "$3" != security ] && tg="$2 -y upgrade$c ${MAJOR_TARGETS}"
        if [ -n "${OS_ONLY:-}" ] && [ -z "$only" ]; then   # nothing but those
            [ -n "$tg" ] || return 0
            gsh "$1" "$pre${pre:+pp_fetch $2 -y upgrade --downloadonly --refresh ${MAJOR_TARGETS} && }$tg"; return
        fi
        [ -n "$pre" ] && pre+="${tg:+pp_fetch $2 -y upgrade --downloadonly --refresh ${MAJOR_TARGETS} && }pp_fetch $all --downloadonly --refresh$xs && "
        gsh "$1" "$pre${tg:+$tg && }$all$c$xs"; return ;;
    esac
    [ -z "${OS_ONLY:-}" ] || [ -n "$only" ] || return 0   # everything that isn't waiting is held back
    if [ "$3" = security ] || [ -n "$only" ]; then
        [ "$3" = security ] || clean=" && apt-get $ao autoremove"
        # shellcheck disable=SC2016  # an awk program
        if [ -n "$only" ]; then awkp='/^Inst / && index(" " only " ", " " $2 " ") {print $2}'; else awkp=$AWK_APT_SECPKGS; fi
        case $2 in
            # (OS_ONLY too: what a held-back package keeps back is not in this list; asking for it by name would fail)
            apt-get) gsh "$1" "awkp=\$1; only=\$2; shift; $APT_HOLD_SH$pre${upd}pk=\$(apt-get -s full-upgrade 2>/dev/null | awk -v only=\"\$only\" \"\$awkp\") &&
                     for p in \"\$@\"; do pk=\$(printf '%s\\n' \$pk | grep -vxF \"\$p\" || true); done &&
                     { [ -z \"\$pk\" ] || { ${iget}apt-get $ao install --only-upgrade \$pk$clean; }; }; rc=\$?; unhold_ours; exit \$rc" "$awkp" "$only" $ex ;;
            *) log "  security-only not supported for $2; doing a full upgrade"; os_update "$1" "$2" 1 "$ex" ;;
        esac
        return
    fi
    case $2 in
        apt-get) if [ -n "$ex" ]; then
                     gsh "$1" "$APT_HOLD_SH$pre${get}apt-get $ao full-upgrade && apt-get $ao autoremove; rc=\$?; unhold_ours; exit \$rc" _ $ex
                 else gsh "$1" "$pre${get}apt-get $ao full-upgrade && apt-get $ao autoremove"; fi ;;
        # apk fetches and installs package by package: rc 75 only if nothing at all has changed
        apk)     gsh "$1" 'l() { apk info -v 2>/dev/null | sort; }; b=$(l); apk update; apk upgrade; rc=$?
                           [ $rc = 0 ] || [ "$b" != "$(l)" ] || rc=75; exit $rc' ;;
        *) return 0 ;;
    esac
}
# download_why < output of os_update with rc 75 -> why the packages could not be downloaded   (pure, unit-tested)
download_why() {
    awk '/^(E|Error|ERROR): / {l = $0; sub(/^[A-Za-z]+: /, "", l); if (l ~ /:$/ && (getline n) > 0) {sub(/^ +/, "", n); l = l " " n}; print l; exit}' | short_error
}
# Prefix for apt scripts run with the names to hold back as "$@" (after a placeholder $1): holds them for this run
# only (apt-mark hold), then unhold_ours releases exactly the ones that were not already held by the admin.
APT_HOLD_SH='shift; pre=$(apt-mark showhold 2>/dev/null); ours=""
for p in "$@"; do printf "%s\n" "$pre" | grep -qxF "$p" || { apt-mark hold "$p" >/dev/null 2>&1 && ours="$ours $p"; }; done
unhold_ours() { for p in $ours; do apt-mark unhold "$p" >/dev/null 2>&1; done; }
'
# os_apply_subset id pm "name version" lines on stdin -> install exactly those updates (bisect round); rc 75: they could
# not be downloaded. The package lists are refreshed first: bisect resets to the snapshot, which (stopped guests) can be
# older than the last refresh.
os_apply_subset() {
    local list
    list=$(cat)
    case $2 in
        apt-get) gsh "$1" "${PP_FETCH_SH}l=\$(printf '%s\n' \"\$1\" | awk '{print \$1\"=\"\$2}')
                           pp_fetch pp_apt_fetch $APT_OPTS -d install \$l && apt-get $APT_OPTS install \$l" "$list" ;;
        dnf|yum) gsh "$1" "${PP_FETCH_SH}l=\$(printf '%s\n' \"\$1\" | awk '{print \$1}')
                           pp_fetch $2 -y upgrade --downloadonly --refresh \$l && $2 -y upgrade \$l" "$list" ;;
        *) return 1 ;;
    esac
}

DEBIAN_STABLE=""
release_check() { # id name -> notify-only on new distro release
    local id=$1 name=$2 os ver out rel
    os=$(gsh "$id" '. /etc/os-release; echo "$ID $VERSION_ID"')
    case $os in
        ubuntu*)
            if out=$(gsh "$id" 'command -v do-release-upgrade >/dev/null && do-release-upgrade -c 2>&1'); then
                rel=$(grep -o "New release '[^']*'" <<<"$out" | head -n1)
                notice "release:$id:$rel" "$GL$id $name: Ubuntu ${os#* } -> ${rel:-new release} available (notify-only; do-release-upgrade)"
            fi ;;
        debian*)
            [ -z "$DEBIAN_STABLE" ] && DEBIAN_STABLE=$(curl -fsS -m 15 http://deb.debian.org/debian/dists/stable/Release | awk '/^Version:/{print int($2); exit}')
            ver=${os#* }; ver=${ver%%.*}
            if [ -n "$DEBIAN_STABLE" ] && [ -n "$ver" ] && [ "$ver" -lt "$DEBIAN_STABLE" ]; then
                notice "release:$id:debian$DEBIAN_STABLE" "$GL$id $name: Debian $ver -> $DEBIAN_STABLE available (notify-only)"
            fi ;;
    esac
}

# compose_pull ID DIR -- docker compose pull, three tries: registries answer "toomanyrequests" or time out now and then
# (messages to stderr: compose_update's stdout is its result)
compose_pull() {
    local w
    for w in 10 30 0; do
        gsh "$1" 'cd "$1" && docker compose pull -q' "$2" >/dev/null && return 0
        [ "$w" = 0 ] || { log "  compose $2: image download failed; trying again in ${w}s" >&2; sleep "$w"; }
    done
    return 1
}
# the notice for a compose project whose images could not be downloaded (id name dir)
compose_nopull() { notice "compose-pull:$1:$3" "$GL$1 $2: compose $3: the new images could not be downloaded (registry error, rate limit or network). Nothing was changed; the next run tries again. Look: docker compose pull in $3"; }

# ---------- applications ----------
# compose_update id dir -> prints "N container(s) on new image[, R old image(s) removed]"
# Old images (none used by any container, running or stopped, afterwards; removed by ID, they remain inside the
# pre-update snapshot for rollback). The project's untagged images are the ones pulled from one of its services' image
# repositories whose tag moved on (Docker keeps the repository in RepoDigests): from this pull, a rehearsal's prefetch,
# or an earlier night (a service held by the preflight). COMPOSE_REMOVE_OLD_IMAGES=1: those plus whatever this project's
# containers ran before. 0: the images this update replaced stay (for a quick `docker run` of the previous version),
# only older untagged ones of the project go. Images of other projects in the guest are never touched.
# With COMPOSE_PREFLIGHT=1 each new image is checked first (preflight): a service whose new image doesn't fit its compose
# file keeps its current container ("kept on current image: svc" in the output) and gets a notice.
# WHOLE=1 (pinned projects, whose services belong to one release): any hold keeps the whole project as it is, rc 3.
# (rc 4: the images could not be downloaded; the containers were not touched)
compose_update() {
    local id=$1 dir=$2 whole=${3:-0}
    PF_HELD=""
    compose_pull "$id" "$dir" || return 4   # nothing has changed yet: no reason to roll the guest back
    # (a new release of a pinned app has had its own wait: PIN_MIN_AGE_DAYS)
    [ "$whole" != 1 ] && [ "${IMAGE_MIN_AGE_DAYS:-0}" -gt 0 ] && image_wait "$id" "$dir" >&2
    [ "${COMPOSE_PREFLIGHT:-1}" = 1 ] && preflight "$id" "$dir" >&2   # stdout is this function's result
    if [ "$whole" = 1 ] && [ -n "$PF_HELD" ]; then echo "0 container(s) on new image, preflight held: $PF_HELD"; return 3; fi
    GSH_SHELL=bash gsh "$id" 'set -o pipefail; cd "$1" || exit 1
        held=" $3 "
        snap() { docker compose ps -q | xargs -r docker inspect -f "{{.Name}} {{.Image}}" | sort; }
        before=$(snap); before_imgs=$(awk "{print \$2}" <<<"$before" | sort -u)
        if [ "$held" = "  " ]; then docker compose up -d 2>&1 | tail -n 5 >&2 || exit 1
        else   # update everything except the held services (their containers keep running unchanged)
            svcs=$(docker compose config --services | while read -r s; do [[ $held == *" $s "* ]] || echo "$s"; done)
            if [ -n "$svcs" ]; then docker compose up -d --no-deps $svcs 2>&1 | tail -n 5 >&2 || exit 1; fi
        fi
        after=$(snap)
        msg="$(comm -13 <(echo "$before") <(echo "$after") | grep -c .) container(s) on new image"
        [ -n "$3" ] && msg+=", kept on current image: $3"
        norm() { sed -E "s#@.*##; s#^docker\.io/##; s#^library/##"; }
        repos=$(docker compose config --images 2>/dev/null | sed -E "s#:[^:/@]*(@.*)?\$##" | norm | sort -u)
        mine=""
        [ -n "$repos" ] && mine=$(docker images -q --no-trunc -f dangling=true 2>/dev/null | sort -u | while read -r i; do
                docker image inspect -f "{{range .RepoDigests}}{{println .}}{{end}}" "$i" 2>/dev/null | norm | grep -xF -f <(echo "$repos") >/dev/null && echo "$i"
            done)
        if [ "$2" = 1 ]; then old=$(printf "%s\n%s\n" "$before_imgs" "$mine" | sed "/^\$/d" | sort -u)
        else old=$(comm -23 <(echo "$mine" | sed "/^\$/d" | sort -u) <(echo "$before_imgs")); fi
        used=$(docker ps -aq | xargs -r docker inspect -f "{{.Image}}" | sort -u); r=0
        for i in $(comm -23 <(echo "$old") <(echo "$used")); do docker image rm "$i" >/dev/null 2>&1 && r=$((r+1)); done
        [ "$r" -gt 0 ] && msg+=", $r old image(s) removed"
        echo "$msg"' "$dir" "${COMPOSE_REMOVE_OLD_IMAGES:-1}" "$PF_HELD"
}

# image_wait ID DIR -- after pull, before up: a service whose new image is younger than IMAGE_MIN_AGE_DAYS stays on its
# current one (added to PF_HELD). If the project can't be read, nothing waits: the update goes ahead as without it.
image_wait() {
    local id=$1 dir=$2 w args=() svc ref cur img age waited
    w=$(mktemp -d "${RUN_DIR:-/tmp}/iw.XXXXXX")
    if gsh "$id" 'cd "$1" && docker compose config --format json' "$dir" >"$w/config.json" 2>/dev/null &&
       gsh "$id" 'cd "$1" && docker compose ps -aq | xargs -r docker inspect -f "{{index .Config.Labels \"com.docker.compose.service\"}} {{.Image}}"' \
             "$dir" >"$w/containers" 2>/dev/null; then
        while read -r svc ref cur; do args+=("$svc=$cur=$ref"); done < <(python3 -I "$PP_LIB_DIR/imgcheck.py" refs "$w")
        if [ ${#args[@]} -gt 0 ] && gsh "$id" 'for a in "$@"; do s=${a%%=*}; a=${a#*=}; c=${a%%=*}
                i=$(docker image inspect -f "{{.Id}}" "${a#*=}" 2>/dev/null) && echo "$s $i $c"; done; exit 0' "${args[@]}" >"$w/new" 2>/dev/null; then
            while read -r svc img age waited; do
                PF_HELD+="${PF_HELD:+ }$svc"
                log "  waiting period: $svc stays on its current image: the new one ($img) was first seen $age day(s) ago, IMAGE_MIN_AGE_DAYS=$IMAGE_MIN_AGE_DAYS (waiting for $waited day(s), 14 at most)"
            done < <(python3 -I "$PP_LIB_DIR/imgcheck.py" wait "$PP_STATE_DIR/image-wait.tsv" "$id" "$dir" "$IMAGE_MIN_AGE_DAYS" "$(date +%s)" <"$w/new")
        fi
    else log "  waiting period $dir: could not read the compose project; not applied"; fi
    rm -rf "$w"; return 0
}

# preflight ID DIR -- after pull, before up: compare each service's new image with the one its container runs
# (imgcheck.py decides). Sets PF_HELD ("svc ...": keep on the current image); a held service gets a notice.
# Any error in the preflight itself is logged and the update goes ahead as without it.
preflight() {
    local id=$1 dir=$2 w args=() l svc tok why
    w=$(mktemp -d "${RUN_DIR:-/tmp}/pf.XXXXXX")
    if ! gsh "$id" 'cd "$1" && docker compose config --format json' "$dir" >"$w/config.json" 2>/dev/null ||
       ! gsh "$id" 'cd "$1" && docker compose ps -aq | xargs -r docker inspect -f "{{index .Config.Labels \"com.docker.compose.service\"}} {{.Image}}"' \
             "$dir" >"$w/containers" 2>/dev/null; then
        log "  preflight $dir: could not read the compose project; skipped"; rm -rf "$w"; return 0
    fi
    # (a service that waits anyway is judged when its turn comes)
    while read -r svc l tok; do [[ " $PF_HELD " == *" $svc "* ]] || args+=("new:$svc=$l" "old:$svc=$tok"); done < <(python3 -I "$PP_LIB_DIR/imgcheck.py" refs "$w")
    [ ${#args[@]} -gt 0 ] || { rm -rf "$w"; return 0; }
    gsh "$id" 'for a in "$@"; do k=${a%%:*}; a=${a#*:}; s=${a%%=*}; r=${a#*=}
            i=$(docker image inspect -f "{{.Id}}" "$r" 2>/dev/null); echo "@@$k $s $i"
            [ -n "$i" ] && docker image inspect -f "{{json .Config}}" "$i"; done; exit 0' "${args[@]}" >"$w/images" 2>/dev/null
    mapfile -t args < <(python3 -I "$PP_LIB_DIR/imgcheck.py" plan "$w" | sed 's/ /|/')
    if [ ${#args[@]} -gt 0 ]; then
        # a created (never started) container per image: docker cp -L tells whether a path exists in it
        GSH_SHELL=bash gsh "$id" 'declare -A c; for a in "$@"; do i=${a%%|*}; p=${a#*|}
                [ -n "${c[$i]:-}" ] || c[$i]=$(docker create --entrypoint /pp-preflight "$i" 2>/dev/null) || continue
                if [ "$p" = @os ]; then echo "@@os $i"
                    { docker cp -L "${c[$i]}:/etc/os-release" - 2>/dev/null || docker cp -L "${c[$i]}:/usr/lib/os-release" - 2>/dev/null; } |
                        tar -xO 2>/dev/null | grep -E "^(ID|VERSION_ID)="
                elif docker cp -L "${c[$i]}:$p" - >/dev/null 2>&1; then echo "Y $i $p"; else echo "N $i $p"; fi
            done; for x in "${c[@]}"; do docker rm -f -v "$x" >/dev/null 2>&1; done; exit 0' "${args[@]}" >"$w/files" 2>/dev/null
    fi
    while read -r l svc tok why; do
        case $l in
            HOLD) [[ " $PF_HELD " == *" $svc "* ]] || PF_HELD+="${PF_HELD:+ }$svc"
                  log "  preflight: HOLD $svc: $why"
                  hold preflight "$id" "$tok" "preflight:$id:$tok" "$GL$id ${name:-}: compose $dir: kept $svc on its current image: $why. Fix the compose file, or accept the new image: COMPOSE_PREFLIGHT_ACK=\"$tok\" in guests.d/$id.conf" ;;
            INFO) log "  preflight: $svc: $tok $why" ;;
        esac
    done < <(python3 -I "$PP_LIB_DIR/imgcheck.py" verdict "$w" "${COMPOSE_PREFLIGHT_ACK:-} $(approved preflight "$id" | paste -sd' ')")
    rm -rf "$w"
    return 0
}

# normalise_app SPEC -> canonical spec (immich:<dir> -> pin:<dir>:IMMICH_VERSION:immich-app/immich:minor)
normalise_app() {
    case $1 in
        immich:*) printf 'pin:%s:IMMICH_VERSION:immich-app/immich:minor' "${1#immich:}" ;;
        *) printf '%s' "$1" ;;
    esac
}

# helper_cooldown_urls -> "SCRIPTS_URL CORE_URL" pinned to commits older than HELPER_COOLDOWN_DAYS (cached per run; a guest
# can have its own number of days)
helper_cooldown_urls() {
    local c="$RUN_DIR/helper-urls-$HELPER_COOLDOWN_DAYS" a b
    if [ ! -s "$c" ]; then
        helper_asof >/dev/null   # noted before the look-up: what was merged before it is in these commits
        a=$(gh_commit_before community-scripts/ProxmoxVE "$HELPER_COOLDOWN_DAYS") || return 1
        b=$(gh_commit_before community-scripts/core "$HELPER_COOLDOWN_DAYS") || return 1
        echo "$GH_RAW/community-scripts/ProxmoxVE/$a $GH_RAW/community-scripts/core/$b" >"$c"
    fi
    cat "$c"
}

# helper_asof -> epoch: community-scripts changes merged before it are in the scripts this run uses (one moment per run and delay)
helper_asof() {
    local d=0 f
    [ "$HELPER_SOURCE" = cooldown ] && d=$HELPER_COOLDOWN_DAYS
    f=$RUN_DIR/helper-asof-$d
    [ -s "$f" ] || echo $(($(date +%s) - d * 86400)) >"$f"
    cat "$f"
}

# pihole_state < "pihole -v" output -> current | outdated | unknown   (pure, unit-tested)
# Lines look like "Core version is v6.6 (Latest: v6.6)". unknown = no such line, or a Latest that is empty/N/A/null
# (pihole missing, GitHub check failed). Any component behind wins over unknown, because pihole -up can still fix it.
pihole_state() {
    awk '/ version is .*Latest:/{gsub(/[()]/,""); n++; if ($6=="" || $6=="N/A" || $6=="null") u=1; else if ($4!=$6) d=1}
         END{print d ? "outdated" : (n==0 || u) ? "unknown" : "current"}'
}

# ---- podman-auto[:USER,...]: Podman's own updater (`podman auto-update`), run inside pve-patchpilot's snapshot and health
# check: Quadlet units with AutoUpdate=registry|local and `podman generate systemd` units with the
# io.containers.autoupdate label. Rootful (root) and rootless (each user with lingering, or the users named), each user
# as itself. Podman rolls a unit that doesn't come back to the previous image; that is reported as a failed update, so
# the guest's snapshot is rolled back like for any other failed app. podman-auto-update.timer, if enabled, updates
# outside the snapshot: a notice says so (pve-patchpilot doesn't change it).
# PODAUTO_SH MODE(dry|apply) [USER...] -> "USER<TAB>RC<TAB>TIMER<TAB>JSON<TAB>STDERR" per user (podauto.py's input)
PODAUTO_SH='mode=$1; shift
command -v podman >/dev/null 2>&1 || { printf "root\t127\tdisabled\t\tpodman is not installed\n"; exit 0; }
users="$*"; [ -n "$users" ] || users="root $(ls /var/lib/systemd/linger 2>/dev/null | tr "\n" " ")"
e=$(mktemp); trap "rm -f $e" EXIT
for u in $users; do
    if [ "$u" = root ]; then set -- ; sc=""
    else
        uid=$(id -u "$u" 2>/dev/null) || { printf "%s\t1\tdisabled\t\tno such user\n" "$u"; continue; }
        [ -S "/run/user/$uid/bus" ] || { printf "%s\t1\tdisabled\t\tits systemd user manager is not running (loginctl enable-linger %s)\n" "$u" "$u"; continue; }
        set -- runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"; sc=--user
    fi
    t=disabled; (cd / && "$@" systemctl $sc is-enabled podman-auto-update.timer) >/dev/null 2>&1 && t=enabled
    if [ "$mode" = dry ]; then out=$(cd / && "$@" podman auto-update --dry-run --format json 2>"$e"); rc=$?
    else out=$(cd / && "$@" podman auto-update --format json 2>"$e"); rc=$?; fi
    printf "%s\t%s\t%s\t%s\t%s\n" "$u" "$rc" "$t" "$(printf "%s" "$out" | tr "\n\t" "  ")" "$(tail -c 8000 "$e" | tr "\n\t" "  ")"
done'

# app_step id name app phase(plan|apply) -> appends to APP_LOG; rc 1 = failure, rc 2 = notify-only/skip
APP_LOG=""; APP_CHANGED=0
app_step() {
    local id=$1 name=$2 app phase=$4 dir var repo policy cur plan action arg info latest inst out rc now target ack pre_changed
    app=$(normalise_app "$3")
    case $app in compose:*|pin:*)   # Docker, or Podman with a compatible compose provider
        if ! compose_check "$id"; then
            notice "compose-engine:$GL$id" "$GL$id $name: its compose apps are not updated: $COMPOSE_WHY"
            APP_LOG+="${app%%:*} ${app#*:}: skipped ($COMPOSE_ENGINE); "; return 2
        fi ;;
    esac
    case $app in
    pin:*)
        IFS=: read -r _ dir var repo policy <<<"$app"; policy=${policy:-minor}
        if [ -z "$dir" ] || [ -z "$var" ] || [ -z "$repo" ]; then APP_LOG+="bad pin spec '$3'; "; return 2; fi
        cur=$(gsh "$id" 'sed -n "s/^$2=//p" "$1/.env" | tr -d "\"'"'"' "' "$dir" "$var")
        local ackvar="PIN_ACK_$var"; ack=${!ackvar:-}; [ "$var" = IMMICH_VERSION ] && [ -z "$ack" ] && ack=$IMMICH_ACK
        local minage=$PIN_MIN_AGE_DAYS
        if [ "${SECURITY_RADAR:-1}" = 1 ] && [ -n "$cur" ] && radar_severe "$repo" "$cur"; then
            minage=0; log "  $var $cur has a high/critical security advisory: a fixing release doesn't wait PIN_MIN_AGE_DAYS"
        fi
        # approvals (pve-patchpilot approve): release notes reviewed up to a version; a version beyond the policy
        ack+=" $(approved pin-notes "$id" | sed -n "s/^$var=//p" | paste -sd' ')"
        plan=$(gh_api "repos/$repo/releases?per_page=50" |
               python3 -I "$PP_LIB_DIR/pinplan.py" --current "${cur:-none}" --policy "$policy" \
                   --min-age "$minage" --ack "$ack" --allow "$(approved pin-major "$id" | sed -n "s/^$var=//p" | paste -sd' ')") ||
            { APP_LOG+="$var: GitHub API error; "; return 2; }
        target=""
        while IFS=$'\t' read -r action arg info; do
            case $action in
                beyond)  hold pin-major "$id" "$var=$arg" "pin:$var:$arg" "$GL$id $name: $repo $arg (new $info, policy=$policy) available, $var=$cur (notify-only)" ;;
                waiting) log "  $var: $arg published $info, younger than ${PIN_MIN_AGE_DAYS}d; waiting" ;;
                notes)   hold pin-notes "$id" "$var=$arg" "pin:notes:$var:$arg" "$GL$id $name: $repo $arg release notes mention: $info -- not bumping. Review, then set PIN_ACK_$var=$arg in pve-patchpilot.conf" ;;
                bump)    target=$arg ;;
                current) log "  $var: $arg is the latest release" ;;
                error)   notice "pin:error:$id:$var" "$GL$id $name: $var: $arg"; APP_LOG+="$var: not pinned; "; return 2 ;;
            esac
        done <<<"$plan"
        if [ -n "$target" ]; then
            if [ "$phase" = plan ]; then APP_LOG+="$var $cur -> $target (would bump .env); "
            else
                gsh "$id" 'sed -i "s/^$2=.*/$2=$3/" "$1/.env"' "$dir" "$var" "$target" || return 1
                APP_LOG+="$var $cur -> $target; "; pre_changed=$APP_CHANGED; APP_CHANGED=1
            fi
        fi
        if [ "$phase" = apply ]; then
            # one release: a preflight hold on any service keeps the whole stack (and the .env) on the current version
            out=$(compose_update "$id" "$dir" "$([ -n "$target" ] && echo 1)"); rc=$?
            if [ "$rc" = 3 ]; then
                gsh "$id" 'sed -i "s/^$2=.*/$2=$3/" "$1/.env"' "$dir" "$var" "$cur" || return 1
                APP_LOG+="$var stays $cur ($out); "; APP_CHANGED=${pre_changed:-0}; return 0
            fi
            if [ "$rc" = 4 ]; then
                [ -z "$target" ] || gsh "$id" 'sed -i "s/^$2=.*/$2=$3/" "$1/.env"' "$dir" "$var" "$cur" || return 1
                [ -z "$target" ] || APP_CHANGED=$pre_changed
                compose_nopull "$id" "$name" "$dir"
                APP_LOG+="${target:+$var stays $cur, }compose $dir: images not downloaded, nothing changed; "; return 2
            fi
            [ "$rc" = 0 ] || { APP_LOG+="compose $dir FAILED; "; return 1; }
            APP_LOG+="compose $dir: $out; "; [[ $out == 0\ * ]] || APP_CHANGED=1
        else
            APP_LOG+="compose $dir: would pull+up; "
        fi ;;
    compose:*)
        dir=${app#compose:}
        if [ "$phase" = plan ]; then APP_LOG+="compose $dir: would pull+up; "
        else out=$(compose_update "$id" "$dir"); rc=$?
             if [ "$rc" = 4 ]; then compose_nopull "$id" "$name" "$dir"; APP_LOG+="compose $dir: images not downloaded, nothing changed; "; return 2; fi
             [ "$rc" = 0 ] || { APP_LOG+="compose $dir FAILED; "; return 1; }
             APP_LOG+="compose $dir: $out; "; [[ $out == 0\ * ]] || APP_CHANGED=1; fi ;;
    helper)
        inst=$(helper_version "$id")
        if [ -z "$inst" ]; then
            notice "helper-nover:$id" "$GL$id $name: installed version unknown (no $HELPER_VERSION_FILE or /root/.${HELPER_REPO##*/}); helper update skipped, set HELPER_VERSION_FILE"
            APP_LOG+="helper: installed version unknown, skipped; "; return 0
        fi
        latest=$(gh_latest_tag "$HELPER_REPO") || { APP_LOG+="helper: GitHub API error; "; return 2; }
        if ver_ge "$inst" "$latest"; then APP_LOG+="helper: $inst current; "; return 0; fi
        local upd ctscript names urls="" why wait="" checked=0; HR_INFO=""   # (helper_review sets it; HELPER_SOURCE=upstream runs without one)
        if [ "$APP_MAJOR_GUARD" = 1 ] && [ "$(semver_major "$latest")" != "$(semver_major "$inst")" ] && ! is_approved helper-major "$id" "$latest"; then
            hold helper-major "$id" "$latest" "helper:$id:$latest" "$GL$id $name: $HELPER_REPO $latest (new major) available, installed $inst (notify-only, APP_MAJOR_GUARD)"
            wait=major
        fi
        upd=$(gsh "$id" 'cat /usr/bin/update 2>/dev/null'); ctscript=$(parse_update_entrypoint <<<"$upd"); names=$(update_names <<<"$upd")
        BRK_STATE=""
        if [ "$HELPER_BREAKING" = 1 ] && [ -n "$names" ]; then
            if breaking_check "$id" "$names"; then
                checked=1
                case $BRK_STATE in
                    hold) hold helper-breaking "$id" "$BRK_TOKENS" "helper-breaking:$id:${BRK_TOKENS// /-}" "$GL$id $name: $BRK_HEAD. Have a look before $HELPER_REPO $latest is installed (installed: $inst)."$'\n'"$BRK_TEXT"
                          wait+="${wait:+, }breaking change $BRK_TOKENS" ;;
                    later) wait+="${wait:+, }$BRK_TOKENS approved, in the scripts from $BRK_FROM on" ;;
                esac
            elif breaking_wait; then wait+="${wait:+, }the list of breaking changes is not readable, next run tries again"
            else notice helper-nolist "The community scripts' list of breaking changes ($CS_SITE) can't be read for days now. Their app updates go ahead without that check (HELPER_BREAKING=0 turns it off)."
            fi
        fi
        # nothing but a breaking change waits, and the scripts have it already: review them now too, so that you decide about both at once
        if [ "$phase" = apply ] && [ "$HELPER_SOURCE" = cooldown ] && [ -n "$ctscript" ] && [ "$BRK_STATE" = hold ] && [ -z "$BRK_FROM" ] && [[ $wait != major* ]]; then
            urls=$(helper_cooldown_urls) && ! helper_review_ok "$id" "$ctscript" "$urls" "$latest" && wait+=", script changes to review"
        fi
        if [ -n "$wait" ]; then APP_LOG+="helper: $inst -> $latest blocked ($wait); "; return 0; fi
        if [ "$HELPER_SOURCE" = cooldown ]; then
            [ -n "$ctscript" ] || { APP_LOG+="helper: cannot find ct/<app>.sh in /usr/bin/update; "; return 2; }
            urls=$(helper_cooldown_urls) || { APP_LOG+="helper: cannot resolve cooldown commits; "; return 2; }
        fi
        if [ "$phase" = plan ]; then
            local sha=${urls%% *}; sha=${sha##*/}
            APP_LOG+="helper: $inst -> $latest (would run ${ctscript:-update} via ${HELPER_SOURCE}${urls:+ @${sha:0:12}}); "
            return 0
        fi
        if [ "$HELPER_SOURCE" = cooldown ] && ! helper_review_ok "$id" "$ctscript" "$urls" "$latest"; then
            APP_LOG+="helper: $inst -> $latest held for review (script changes); "; return 0
        fi
        [ -n "$HR_INFO" ] && notice "helper-info:$id:$(md5sum <<<"$HR_INFO" | cut -c1-10)" "$GL$id $name: for information, the community scripts used for this update now also download from:"$'\n'"$HR_INFO"
        if [ "$HELPER_SOURCE" = cooldown ]; then
            log "  helper: running $ctscript at ${urls%% *} (core ${urls##* })"
            out=$(GSH_SHELL=bash gsh "$id" '
                [ -f /etc/profile.d/90-http-proxy.sh ] && { set -a; . /etc/profile.d/90-http-proxy.sh; set +a; }
                export COMMUNITY_SCRIPTS_URL="$1" COMMUNITY_SCRIPTS_CORE_URL="$2"
                [ "$4" = 1 ] && export var_force_breaking_update=1
                s=$(curl -fsSL "$1/$3") || { echo pp-no-script; exit 90; }
                bash -c "$s"' "${urls%% *}" "${urls##* }" "$ctscript" "$checked" 2>&1); rc=$?
        else
            out=$(gsh "$id" '[ "$1" = 1 ] && export var_force_breaking_update=1; bash /usr/bin/update' "$checked" 2>&1); rc=$?
        fi
        printf '%s\n' "$out" | tail -n 15 | sed "s/^/  [$GL$id update] /"
        if [ $rc = 90 ] && [ "${out##*$'\n'}" = pp-no-script ]; then   # the script itself was not there: nothing was run
            why="could not be downloaded (network or GitHub). Nothing was changed; the next run tries again."
            if [[ $out == *"error: 404"* ]]; then why=${ctscript##*/}; why="is not there (any more), so they can't install it. Nothing was changed. Look: https://community-scripts.org/scripts/${why%.sh}"; fi
            notice "helper-noscript:$id:$latest" "$GL$id $name: $HELPER_REPO $latest is available, but $ctscript of the community scripts $why"
            APP_LOG+="helper: $ctscript not downloaded, nothing changed; "; return 2
        fi
        now=$(helper_version "$id")
        if [ $rc -ne 0 ]; then APP_LOG+="helper update FAILED (rc=$rc, version ${now:-?}); "; return 1; fi
        if [ "$now" = "$inst" ]; then
            # the script ended well and left the app as it was: a version it holds back on purpose, an app it switched off, a
            # guest on an older OS release than it wants. No reason to roll the guest back; the health check still follows
            why=$(helper_said <<<"$out")
            if [[ $why == "No update available"*"held back"* ]]; then   # a new version is tested there first: nothing to do about it
                log "  helper: $why"; APP_LOG+="helper: stays on $inst, the community scripts hold $latest back; "; return 0
            fi
            [[ $why == *"Upgrade the container OS"* ]] && [ "$GL" = CT ] && why+=" (pve-patchpilot release-upgrade $id upgrades it, rehearsed first)"
            notice "helper-stays:$id:$latest" "$GL$id $name: $HELPER_REPO $latest is available, but the community scripts did not install it; it stays on $inst. They said: $why"
            APP_LOG+="helper: stays on $inst, the community scripts did not install $latest; "; return 0
        fi
        if [ -z "$now" ]; then
            notice "helper-nover:$id" "$GL$id $name: helper update ran (rc=0) but no version file found afterwards; set HELPER_VERSION_FILE"
            now="? (version file not found)"
        fi
        if [ "$HELPER_SOURCE" = cooldown ] && [ "$DRY_RUN" != 1 ]; then
            # the baseline for next time: the reviewed commits, and which moment's scripts they are
            mkdir -p "$PP_STATE_DIR/helper"; printf '%s\nasof=%s\n' "$HR_NEW" "$(helper_asof)" >"$PP_STATE_DIR/helper/$id.sha"
        fi
        APP_LOG+="helper: $inst -> $now; "; APP_CHANGED=1 ;;
    podman-auto|podman-auto:*)
        local users="" st n txt k u e
        [ "$app" = podman-auto ] || users=${app#podman-auto:}
        out=$(gsh "$id" "$PODAUTO_SH" "$([ "$phase" = plan ] || [ "$DRY_RUN" = 1 ] && echo dry || echo apply)" ${users//,/ } |
              python3 -I "$PP_LIB_DIR/podauto.py" "$([ "$phase" = plan ] && echo plan || echo apply)") || { APP_LOG+="podman-auto: could not run; "; return 2; }
        { IFS=$'\t' read -r st n; IFS= read -r txt; } <<<"$out"
        while IFS=$'\t' read -r k u e; do
            case $k in
                timer) notice "podman-timer:$GL$id:$u" "$GL$id $name: podman-auto-update.timer is enabled for $u: it updates those containers outside pve-patchpilot's snapshot and health check. To leave them to pve-patchpilot: $([ "$u" = root ] && echo "systemctl disable --now podman-auto-update.timer" || echo "systemctl --user -M $u@ disable --now podman-auto-update.timer")" ;;
                err) notice "podman-auto-err:$GL$id:$u" "$GL$id $name: podman-auto: could not ask Podman for $u: ${e:0:400}" ;;
                nopull) notice "podman-pull:$GL$id:$u" "$GL$id $name: podman-auto: the new image could not be checked or downloaded (registry error, rate limit or network) for $e. Nothing was changed; the next run tries again" ;;
            esac
        done < <(tail -n +3 <<<"$out")
        log "  $txt"
        APP_LOG+="$txt; "
        case $st in
            failed) return 1 ;;
            updated) APP_CHANGED=1 ;;
            none) [ "$phase" = apply ] && notice "podman-auto-none:$GL$id" "$GL$id $name: APPS has podman-auto, but no container has an io.containers.autoupdate label (Quadlet: AutoUpdate=registry in the [Container] section)" ;;
        esac ;;
    pihole)
        out=$(gsh "$id" 'pihole -v' 2>&1); rc=$?
        case $( [ $rc -eq 0 ] && pihole_state <<<"$out" || echo unknown ) in
        current) APP_LOG+="pihole current; "; return 0 ;;
        unknown) APP_LOG+="pihole: version check failed (rc=$rc); "
                 notice "pihole-nover:$id" "$GL$id $name: 'pihole -v' failed or showed no Latest versions (rc=$rc: $(head -n 2 <<<"$out" | tr '\n' ' ')); Pi-hole not updated"
                 return 2 ;;
        esac
        if [ "$phase" = plan ]; then APP_LOG+="pihole: $(tr '\n' ' ' <<<"$out")(would run pihole -up); "; return 0; fi
        gsh "$id" 'pihole -up' 2>&1 | tail -n 8 | sed "s/^/  [$GL$id pihole] /"
        [ "${PIPESTATUS[0]}" = 0 ] || { APP_LOG+="pihole -up FAILED; "; return 1; }
        # the pihole command ends with "exit 0" whatever happened to the update: only the versions tell. (Its installer
        # refreshes them as its last step, so a failed one still reads as behind.)
        out=$(gsh "$id" 'pihole -v' 2>&1); rc=$?
        if [ "$rc" -ne 0 ] || [ "$(pihole_state <<<"$out")" = outdated ]; then
            APP_LOG+="pihole -up FAILED (afterwards: $(tr '\n' ' ' <<<"$out" | cut -c1-200)); "; return 1
        fi
        APP_LOG+="pihole: $(awk '/version is/{printf "%s=%s ", $1, $4}' <<<"$out"); "; APP_CHANGED=1 ;;
    *) APP_LOG+="unknown app spec '$app'; "; return 2 ;;
    esac
    return 0
}

# ---------- breaking changes of the community scripts ----------
# The project lists the changes that can need something from the user (community-scripts.org/api/breaking-changes). Its scripts
# show them for 30 days, and mostly just warn in an unattended run. Here a change that is new for a guest holds the app's update until
# you approved it. The lists are fetched once per run, and whole: the site doesn't learn which apps you have.
CS_SITE=${PP_SCRIPTS_SITE:-https://community-scripts.org}   # (PP_SCRIPTS_SITE: environment, tests only)
breaking_get() { # NAME QUERY -> $RUN_DIR/breaking.NAME; rc 1 = not readable (tried once per run)
    local f=$RUN_DIR/breaking.$1
    [ -s "$f" ] && return 0
    [ ! -e "$f.failed" ] || return 1
    if curl -fsSL -m 20 --retry 2 --max-filesize 5000000 -A pve-patchpilot "$CS_SITE/api/breaking-changes$2" -o "$f.tmp" 2>/dev/null && [ -s "$f.tmp" ]; then
        mv "$f.tmp" "$f"
    else rm -f "$f.tmp"; : >"$f.failed"; return 1; fi
}
# breaking_check ID NAMES -> BRK_STATE none|ok|later|hold, BRK_TOKENS (pr12345 ...), BRK_FROM (when the scripts have it, if they
# don't yet), BRK_HEAD, BRK_TEXT; rc 1 = the lists can't be read
breaking_check() {
    local id=$1 names=$2 since now out n acks feeds=()
    BRK_STATE="" BRK_TOKENS="" BRK_FROM="" BRK_HEAD="" BRK_TEXT=""
    since=$(helper_since "$id"); now=$(date +%s)
    acks="${HELPER_ACK:-} $(approved helper-breaking "$id" | paste -sd' ')"
    breaking_get list "" && breaking_get feed /rss &&
        out=$(python3 -I "$PP_LIB_DIR/breaking.py" check "$names" "$since" "$(helper_asof)" "$now" "$acks" "$RUN_DIR/breaking.list" "$RUN_DIR/breaking.feed" 2>&1) ||
        { log "  helper: the list of breaking changes can't be read${out:+ ($out)}"; return 1; }
    if [[ $out == feed$'\t'* ]]; then   # the last run is longer ago than the list goes back: the app's own one has everything
        for n in ${names//,/ }; do breaking_get "feed-$n" "/rss?slug=$n" && feeds+=("$RUN_DIR/breaking.feed-$n") || { log "  helper: the list of breaking changes of $n can't be read"; return 1; }; done
        out=$(python3 -I "$PP_LIB_DIR/breaking.py" check "$names" "$since" "$(helper_asof)" "$now" "$acks" "$RUN_DIR/breaking.list" --own "${feeds[@]}" 2>&1) ||
            { log "  helper: the list of breaking changes can't be read ($out)"; return 1; }
    fi
    [ "$DRY_RUN" = 1 ] || rm -f "$PP_STATE_DIR/helper/list-unreadable"
    { IFS=$'\t' read -r BRK_STATE BRK_TOKENS BRK_FROM; IFS= read -r BRK_HEAD; BRK_TEXT=$(cat); } <<<"$out"
    log "  helper: breaking changes of ${names%%,*} since $(date -d "@$since" '+%F %H:%M'): $BRK_STATE${BRK_HEAD:+ $BRK_TOKENS}"
    if [ "$BRK_FROM" = - ]; then BRK_FROM=""
    else BRK_FROM=$(date -d "@$BRK_FROM" '+%F %H:%M')
        BRK_TEXT+="${BRK_TEXT:+$'\n'}  The scripts are used with a delay of $HELPER_COOLDOWN_DAYS days (HELPER_COOLDOWN_DAYS) and $BRK_SINCE_WHEN $BRK_FROM on. The update waits until then, also once you approved it."
    fi
}
# helper_since ID -> epoch: community-scripts changes merged before it were in the scripts that ran on this guest last time
helper_since() {
    local st=$PP_STATE_DIR/helper/$1.sha t t_st asof
    t=$(gsh "$1" 'for f in "$1" "$2"; do [ -n "$f" ] && [ -s "$f" ] && { stat -Lc %Y "$f"; exit 0; }; done' "$HELPER_VERSION_FILE" "/root/.${HELPER_REPO##*/}")
    [[ $t =~ ^[0-9]+$ ]] || t=0
    if [ -s "$st" ]; then
        t_st=$(stat -c %Y "$st")
        if [ "$t" -le $((t_st + 600)) ]; then   # (else: updated by hand since then)
            asof=$(sed -n '2s/^asof=\([0-9][0-9]*\)$/\1/p' "$st"); echo "${asof:-$((t_st - HELPER_COOLDOWN_DAYS * 86400))}"; return
        fi
    fi
    # installed or updated by hand (or with HELPER_SOURCE=upstream): with the scripts of that hour. A version file without a real
    # date (before 2020): the last 30 days, like the project's own check
    if [ "$t" -ge 1577836800 ]; then echo $((t - 3600)); else echo $(($(date +%s) - 30 * 86400)); fi
}
breaking_wait() { # after a failed breaking_check -> rc 0: wait for the next run; rc 1: it has failed for 3 days, go on without it
    local f=$PP_STATE_DIR/helper/list-unreadable first="" last="" now
    now=$(date +%s); [ -s "$f" ] && read -r first last <"$f"
    [ $((now - ${last:-0})) -lt $((8 * 86400)) ] || first=$now   # the last time is long ago: not in a row
    [ "$DRY_RUN" = 1 ] || { mkdir -p "${f%/*}"; echo "$first $now" >"$f"; }
    [ $((now - first)) -lt $((3 * 86400 - 3600)) ]
}
# update_names < /usr/bin/update -> the names its script has in the project's lists: its slug and its file name (nearly always
# the same), both also without "alpine-"; separated by commas   (pure, unit-tested)
update_names() {
    local t slug f n out=,
    t=$(cat); slug=$(sed -nE 's/^export SCRIPT_SLUG="([A-Za-z0-9._-]+)".*/\1/p' <<<"$t" | head -n 1)
    f=$(parse_update_entrypoint <<<"$t"); f=${f#ct/}; f=${f%.sh}
    for n in "$slug" "$f" "${slug#alpine-}" "${f#alpine-}"; do [ -z "$n" ] || [[ $out == *",$n,"* ]] || out+="$n,"; done
    out=${out#,}; printf '%s' "${out%,}"
}

# ---------- helper-script review: what changed in the community scripts since this guest's last successful run ----------
# helper_review_ok ID CTSCRIPT URLS LATEST -> rc 0 = may run; rc 1 = held for you
helper_review_ok() {
    helper_review "$1" "$2" "$3" && return 0
    hold helper-review "$1" "$(helper_review_ack)" "helper-review:$1:$(helper_review_ack | tr ' ' '-')" "$GL$1 $name: the community scripts changed in a way that needs a look before $HELPER_REPO $4 is installed:"$'\n'"$HR_SUMMARY""Not run. To allow it: HELPER_ACK=\"$(helper_review_ack)\" in guests.d/$1.conf"
    return 1
}
# helper_review ID CTSCRIPT URLS -> rc 0 = may run; rc 1 = held (HR_SUMMARY says why). Sets HR_NEW ("pvesha coresha"),
# HR_INFO (info-only findings). State: PP_STATE_DIR/helper/<id>.sha = the commits of the last successful run.
helper_review() {
    local id=$1 ct=$2 urls=$3 st new_p new_c old_p old_c app out acks ok=1 r f d tok
    new_p=${urls%% *}; new_p=${new_p##*/}; new_c=${urls##* }; new_c=${new_c##*/}
    HR_NEW="$new_p $new_c"; HR_INFO=""; HR_SUMMARY=""; HR_ACK=""
    [ "$HELPER_REVIEW" = 1 ] || return 0
    st="$PP_STATE_DIR/helper/$id.sha"
    [ -s "$st" ] || { log "  helper review: first run on $GL$id, recording the commits as the baseline"; return 0; }
    read -r old_p old_c <"$st"
    app=${ct#ct/}; app=${app%.sh}
    acks=" ${HELPER_ACK:-} $(approved helper-review "$id" | paste -sd' ') "
    for r in "ProxmoxVE $old_p $new_p ct/$app.sh,install/$app-install.sh misc/" "core $old_c $new_c '' lib/,misc/,core/,api/"; do
        eval "set -- $r"
        [ "$2" = "$3" ] && continue
        d=$(mktemp -d "$RUN_DIR/hr.XXXXXX")
        gh_api "repos/community-scripts/$1/compare/$2...$3" >"$d/cmp.json" 2>/dev/null || echo '{}' >"$d/cmp.json"
        for f in $(python3 -I -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit()
ps=[p for p in (sys.argv[2]+","+sys.argv[3]).split(",") if p]
for x in d.get("files") or []:
    if any(x["filename"].startswith(p) for p in ps): print(x["filename"])' "$d/cmp.json" "$4" "$5" | head -n 40); do
            mkdir -p "$d/old/$(dirname "$f")"
            curl -fsSL -m 20 "$GH_RAW/community-scripts/$1/$2/$f" -o "$d/old/$f" 2>/dev/null || true
        done
        out=$(python3 -I "$PP_LIB_DIR/scriptdiff.py" "$4" "$5" "$d/old" <"$d/cmp.json")
        read -r risk n_hold n_info < <(python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["risk"], len(d["hold"]), len(d["info"]))' <<<"$out")
        HR_INFO+=$(python3 -I -c 'import json,sys; [print("  - " + x) for x in json.load(sys.stdin)["info"]]' <<<"$out")
        if [ "$risk" = hold ]; then
            # the ack names the findings, not the commit: the cooldown commit moves on nearly every night, the
            # findings stay the same until something new turns up (an old-style commit ack still counts)
            tok=$(python3 -I -c 'import hashlib,json,sys; d=json.load(sys.stdin); print(sys.argv[1][:3].lower() + hashlib.sha1("\n".join(sorted(d["hold"])).encode()).hexdigest()[:10])' "$1" <<<"$out")
            HR_ACK+="$tok "
            if [[ $acks == *" $tok "* || $acks == *" ${3:0:12} "* ]]; then log "  helper review: $1 ${3:0:12} has findings, acknowledged (HELPER_ACK)"
            else ok=0; HR_SUMMARY+="$1 ${2:0:12}..${3:0:12}:"$'\n'"$(python3 -I -c 'import json,sys; [print("  - " + x) for x in json.load(sys.stdin)["hold"]]' <<<"$out")"$'\n'; fi
        fi
        log "  helper review: $1 ${2:0:12}..${3:0:12}: $risk ($n_hold to hold, $n_info info)"
    done
    [ "$ok" = 1 ]
}
helper_review_ack() { printf '%s' "${HR_ACK% }"; }   # one token per repository with held findings

# helper_said < output of a community script -> why it installed nothing, on one line: its errors, else its "No update
# available: ..." line, else its last line; without colours and symbols   (pure, unit-tested)
helper_said() {
    LC_ALL=C awk '
        { gsub(/\033\[[0-9;?]*[A-Za-z]/, ""); sub(/\r$/, ""); sub(/.*\r/, ""); e = index($0, "✖")
          gsub(/[^ -~]+/, "-"); sub(/^[^A-Za-z0-9]+/, ""); sub(/[ \t]+$/, "") }
        $0 == "" { next }
        { last = $0; if (e) err = err (err == "" ? "" : " ") $0; else if (/^No update available/) no = $0 }
        END { t = err != "" ? err : no != "" ? no : last; if (length(t) > 400) t = substr(t, 1, 397) "..."; print t == "" ? "(nothing)" : t }'
}

# parse_update_entrypoint < /usr/bin/update -> "ct/<name>.sh". Handles both community-scripts formats:
#   legacy:  bash -c "$(curl -fsSL .../ProxmoxVE/main/ct/uptimekuma.sh)"
#   2026+:   export UPDATE_SCRIPT_NAME="homarr" / export SCRIPT_SLUG="homarr" (then core misc/update.sh)
parse_update_entrypoint() {
    awk '
        match($0, /^export UPDATE_SCRIPT_NAME="[A-Za-z0-9._-]+"/) { n = substr($0, 28, RLENGTH - 28) }
        match($0, /^export SCRIPT_SLUG="[A-Za-z0-9._-]+"/)        { s = substr($0, 21, RLENGTH - 21) }
        !l && match($0, /ct\/[A-Za-z0-9._-]+\.sh/)              { l = substr($0, RSTART, RLENGTH) }
        END { if (n != "") print "ct/" n ".sh"; else if (s != "") print "ct/" s ".sh"; else if (l != "") print l }'
}

# helper_version ID -> installed version of a community-helper app. Reads HELPER_VERSION_FILE; falls back to the
# framework's newer /root/.<repo-name> location (e.g. Homarr 2.x moved /opt/Homarr_version.txt -> /root/.homarr).
helper_version() {
    gsh "$1" 'for f in "$1" "$2"; do [ -n "$f" ] && [ -s "$f" ] && { tr -d " \n" <"$f"; exit 0; }; done' \
        "$HELPER_VERSION_FILE" "/root/.${HELPER_REPO##*/}"
}

detect_unconfigured() { # id -> warn about app installs not covered by APPS
    local id=$1 d a known=""
    for a in "${APPS[@]}"; do known+=" $(app_dir "$(normalise_app "$a")") "; done
    while read -r d; do
        [ -z "$d" ] && continue
        [[ $known == *" $d "* ]] || log "  note: compose project $d not configured (not updated)"
    done < <(gsh "$id" 'command -v docker >/dev/null && docker compose ls -a --format json 2>/dev/null | python3 -c "import json,sys,os
for p in json.load(sys.stdin):
    print(os.path.dirname(p[\"ConfigFiles\"].split(\",\")[0]))" 2>/dev/null')
    gsh "$id" '[ -x /usr/bin/update ]' && ! printf '%s\n' "${APPS[@]}" | finds -x helper &&
        log "  note: helper-script /usr/bin/update present but 'helper' not configured"
    return 0
}

rollback() { # id snap start(0|1)
    log "  ROLLBACK $(g_label "$1")$1 -> $2"
    g_restarted "$1"; [ ! -e "$RUN_DIR/gone.$1" ] || sed -i '/^container /d' "$RUN_DIR/gone.$1"   # a job that ran then starts over
    lvm_quiet "$(g_cli "$1")" rollback "$1" "$2" --start "$3" 9>&- || return
    if declare -F hook_rolled_back >/dev/null; then hook_rolled_back; fi
}
