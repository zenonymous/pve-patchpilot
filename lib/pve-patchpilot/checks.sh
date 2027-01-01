# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# checks.sh -- functions only, sourced by guests.sh: health checks, data canaries and the zero-config fingerprint.

# ---------- health ----------
check_spec() { # id ip spec
    local id=$1 ip=$2 spec=${3//\{ip\}/$2} url want out code hp srv name
    case $spec in
        http://*|https://*)
            url=${spec%%|*}; want=""; [[ $spec == *"|"* ]] && want=${spec#*|}
            out=$(curl -ks -m 10 -w '\n%{http_code}' "$url") || return 1
            code=${out##*$'\n'}; out=${out%$'\n'*}
            [[ $code =~ ^[23] ]] || return 1
            [ -z "$want" ] || grep -qF -- "$want" <<<"$out" ;;
        tcp:*) hp=${spec#tcp:}; nc -z -w 5 "${hp%:*}" "${hp##*:}" ;;
        dns:*) srv=${spec#dns:}; name=${srv#*:}; srv=${srv%%:*}
               [ -n "$(dig +short +time=3 +tries=1 @"$srv" "$name" A 2>/dev/null)" ] ;;
        guest:*) gsh "$id" "${spec#guest:}" >/dev/null 2>&1 ;;
        *) log "  unknown check spec: $spec"; return 1 ;;
    esac
}
compose_health() { # id dir -> prints bad containers, rc 1 if any
    gsh "$1" 'cd "$1" || exit 1; ids=$(docker compose ps -aq) && [ -n "$ids" ] || exit 1
              docker inspect -f "{{.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}}" $ids' "$2" |
        compose_health_filter
}
# compose_health_filter < "/name status health exitcode" lines -> "name=status/health " for bad containers, rc 1 if any.
# Bad = not running, or running but not healthy. A container that exited with code 0 is a finished one-shot job
# (init/migration), not a failure. DOCKER_HEALTH_IGNORE names are skipped. Docker names start with "/", Podman's
# don't.   (pure, unit-tested)
compose_health_filter() {
    awk -v ign=" ${DOCKER_HEALTH_IGNORE:-} " '{n=$1; sub(/^\//, "", n); if (index(ign," " n " ")) next
         if ($2=="exited" && $4=="0") next
         if ($2!="running" || ($3!="healthy" && $3!="none")) {printf "%s=%s/%s ", n, $2, $3; bad=1}} END{exit bad}'
}
# app_dir SPEC -> compose dir for compose:/immich:/pin: specs (empty otherwise)
app_dir() {
    case $1 in
        compose:*|immich:*) printf '%s' "${1#*:}" ;;
        pin:*) local r=${1#pin:}; printf '%s' "${r%%:*}" ;;
    esac
}
# ---------- data canaries: counts that must not drop during an update ----------
# CANARIES=(...) entries: "SPEC" or "NAME|SPEC" or "NAME|SPEC|MAX-DROP-%" (default CANARY_MAX_DROP_PCT). SPEC:
#   immich:DIR      assets in Immich's database (compose project DIR, credentials from its .env)
#   files:PATH      regular files below PATH (one filesystem)
#   cmd:COMMAND     a shell command in the guest printing a number (its last number counts)
#   pg:DIR:SERVICE:TABLE  rows of a table in the PostgreSQL service of the compose project DIR (its own user and database)
#   preset:NAME     what the recipe NAME counts (recipes/NAME.conf: pihole, jellyfin)
# canary_list -> "name<TAB>spec<TAB>max-drop" per canary   (pure apart from CANARIES, unit-tested)
canary_list() {
    local c n s t all=()
    for c in "${CANARIES[@]}"; do
        # preset:NAME = the counts of that recipe (recipes.sh)
        if [[ $c == preset:* ]]; then mapfile -t -O "${#all[@]}" all < <(python3 -I "$PP_LIB_DIR/recipes.py" preset "$PP_LIB_DIR/recipes" "${c#preset:}" || echo "$c"); else all+=("$c"); fi
    done
    for c in "${all[@]}"; do
        # "|" splits only around the spec: a cmd: spec may contain shell pipes. NAME has no ":", MAX is digits.
        n=""; t=""; s=$c
        if [[ $s =~ ^([^:|]+)\|(.*)$ ]]; then n=${BASH_REMATCH[1]}; s=${BASH_REMATCH[2]}; fi
        if [[ $s =~ ^(.*[^|])\|\ *([0-9]+)\ *$ ]]; then s=${BASH_REMATCH[1]}; t=${BASH_REMATCH[2]}; fi
        [ -n "$n" ] || n=${s%%:*}-$(tr -c 'A-Za-z0-9\n' '-' <<<"${s#*:}" | sed 's/^-*//; s/-*$//' | cut -c1-30)
        printf '%s\t%s\t%s\n' "$n" "$s" "${t:-$CANARY_MAX_DROP_PCT}"
    done
}
canary_measure() { # id spec -> a number (rc 1 + message when it can't be measured)
    local out
    case $2 in
        immich:*) out=$(GSH_SHELL=bash gsh "$1" 'cd "$1" || exit 1; v() { sed -n "s/^$1=//p" .env 2>/dev/null | tr -d "\"'"'"'" | tail -n 1; }
                    u=$(v DB_USERNAME); d=$(v DB_DATABASE_NAME)
                    docker compose exec -T database psql -U "${u:-postgres}" -d "${d:-immich}" -tAc "select count(*) from asset"' "${2#immich:}" 2>&1) ;;
        pg:*)     local d=${2#pg:} t; t=${d##*:}; d=${d%:*}
                  # shellcheck disable=SC2016  # expanded in the database's container
                  out=$(gsh "$1" 'cd "$1" && docker compose exec -T "$2" sh -c '"'"'psql -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" -tAc "select count(*) from \"$0\""'"'"' "$3"' "${d%:*}" "${d##*:}" "$t" 2>&1) ;;
        files:*)  out=$(gsh "$1" 'find "$1" -xdev -type f 2>/dev/null | wc -l' "${2#files:}" 2>&1) ;;
        cmd:*)    out=$(gsh "$1" "${2#cmd:}" 2>&1) ;;
        *) echo "unknown kind"; return 1 ;;
    esac || { out=$({ grep -m 1 'ERROR: ' <<<"$out" || tail -n 1 <<<"$out"; } | cut -c1-120);   # (psql: a line with only a ^ comes last)
             echo "${out:-command failed}"; return 1; }
    out=$(grep -oE '[0-9]+' <<<"$out" | tail -n 1)
    [ -n "$out" ] || { echo "no number in the output"; return 1; }
    echo "$out"
}
canary_take() { # id -> "name<TAB>value" or "name<TAB>ERR reason" lines
    local n s t v
    while IFS=$'\t' read -r n s t; do
        if v=$(GUEST_CMD_TIMEOUT=${CANARY_TIMEOUT:-300} canary_measure "$1" "$s"); then printf '%s\t%s\n' "$n" "$v"
        else printf '%s\tERR %s\n' "$n" "$v"; fi
    done < <(canary_list)
}
# canary_compare BEFORE AFTER < canary_list -> one line per canary that dropped too far or stopped answering
# (a canary that couldn't be measured before is ignored)   (pure, unit-tested)
canary_compare() {
    awk -F'\t' -v B="$1" -v A="$2" '
        BEGIN { while ((getline l < B) > 0) { split(l, f, "\t"); b[f[1]] = f[2] }
                while ((getline l < A) > 0) { split(l, f, "\t"); a[f[1]] = f[2] } }
        { n = $1; t = $3 + 0; if (!(n in b) || b[n] !~ /^[0-9]+$/) next
          if (!(n in a) || a[n] !~ /^[0-9]+$/) { printf "data check %s could not be measured (was %s): %s\n", n, b[n], substr(a[n], 5); next }
          if (b[n] > 0 && (a[n] == 0 || a[n] < b[n] * (1 - t / 100)))
              printf "data check %s dropped %s -> %s (-%.1f%%, at most %s%% allowed)\n", n, b[n], a[n], (b[n] - a[n]) * 100 / b[n], t }'
}

health_once() { # id baseline_file -> sets HEALTH_MSG
    local id=$1 base=$2 ip spec now new a d out bad=""
    [ "$SIM_FAIL" = 1 ] && { HEALTH_MSG="simulated failure (--simulate-health-failure)"; return 1; }
    [ "$(g_status "$id")" = running ] || { HEALTH_MSG="guest not running"; return 1; }
    now=$(g_failed_units "$id")
    new=$(comm -13 "$base" <(printf '%s\n' "$now" | sed '/^$/d'))
    [ -n "$new" ] && bad+="new failed units: $(paste -sd' ' <<<"$new"); "
    ip=$(g_ip "$id")
    for spec in "${CHECKS[@]}"; do
        check_spec "$id" "$ip" "$spec" || bad+="check failed: ${spec//\{ip\}/$ip}; "
    done
    for a in "${APPS[@]}"; do
        d=$(app_dir "$a"); [ -z "$d" ] && continue
        out=$(compose_health "$id" "$d") || bad+="compose $d: ${out:-no containers}; "
    done
    if [ "$FINGERPRINT" = 1 ] && [ -s "$RUN_DIR/fp.$id" ]; then
        fp_take "$id" "$ip" "$(fp_ok_web_ports "$RUN_DIR/fp.$id")" >"$RUN_DIR/fpafter.$id"
        if ! fp_diff "$RUN_DIR/fp.$id" "$RUN_DIR/fpafter.$id" >"$RUN_DIR/fpdiff.$id"; then
            # gone, but not because of the update (gone_ok): doesn't count
            [ ! -s "$RUN_DIR/gone.$id" ] || { out=$(grep -vxF -f "$RUN_DIR/gone.$id" "$RUN_DIR/fpdiff.$id"); printf '%s' "${out:+$out$'\n'}" >"$RUN_DIR/fpdiff.$id"; }
        fi
        if grep -q . "$RUN_DIR/fpdiff.$id"; then
            bad+="lost: $(paste -sd',' "$RUN_DIR/fpdiff.$id" | sed 's/,/, /g'); "
            fp_new "$RUN_DIR/fp.$id" "$RUN_DIR/fpafter.$id" >"$RUN_DIR/fpnew.$id"
            [ -s "$RUN_DIR/fpnew.$id" ] && bad+="new: $(head -n 5 "$RUN_DIR/fpnew.$id" | paste -sd',' | sed 's/,/, /g'); "
        fi
    fi
    # data canaries last (they may be slow): only once everything else is fine
    if [ -z "$bad" ] && [ ${#CANARIES[@]} -gt 0 ] && [ -s "$RUN_DIR/canary.$id" ]; then
        canary_take "$id" >"$RUN_DIR/canaryafter.$id"
        out=$(canary_list | canary_compare "$RUN_DIR/canary.$id" "$RUN_DIR/canaryafter.$id")
        [ -n "$out" ] && bad+="$(paste -sd';' <<<"$out" | sed 's/;/; /g'); "
    fi
    bad=${bad%; }
    HEALTH_MSG=${bad:-ok}
    [ -z "$bad" ]
}
# In the guest, with the names of missing containers (as in the fingerprint: NAME, rootless Podman USER/NAME): starts
# those again that only a restart of the guest or of Docker stopped and that nothing brings back: no restart policy, or
# with Podman nothing that acts on it. Prints "NAME<TAB>why" for each. Left alone: a container that has been started since
# that restart (it stopped by itself), one that Docker or podman-restart.service should have started (that is a finding),
# and one that something else looks after (Swarm, Kubernetes, Nomad, a systemd unit). Oldest first: what was started
# first may be what the others need.
CTR_START_SH='sp() { u=""; c=$1; case $1 in */*) u=${1%%/*}; c=${1#*/} ;; esac; }
as() { cd / && runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$u")" "$@"; }
eng() { if [ -n "$u" ]; then (as podman "$@"); else docker "$@"; fi; }
sc() { if [ -n "$u" ]; then (as systemctl --user "$@"); else systemctl "$@"; fi; }
back() { # Podman: does podman-restart.service start a container with restart policy $1?
    sc is-enabled podman-restart.service >/dev/null 2>&1 || return 1
    l=" $(sc cat podman-restart.service 2>/dev/null | grep -o "restart-policy=[a-z-]*" | cut -d= -f2 | sort -u | tr "\n" " ")"
    [ "$l" = " " ] && l=" always "
    case $l in *" $1 "*) return 0 ;; esac; return 1
}
tab=$(printf "\t"); boot=$(($(date +%s) - $(cut -d. -f1 "${PP_UPTIME:-/proc/uptime}")))
main=docker; docker --version 2>/dev/null | grep -qi podman && main=podman
own="{{with .Config.Labels}}{{index . \"com.docker.swarm.task.id\"}}{{index . \"io.kubernetes.pod.uid\"}}"
own="$own{{index . \"com.hashicorp.nomad.alloc_id\"}}{{index . \"PODMAN_SYSTEMD_UNIT\"}}{{end}}"
for n in "$@"; do
    sp "$n"; e=$main; [ -n "$u" ] && e=podman
    f="{{.State.StartedAt}}"; [ $e = podman ] && f="{{.State.StartedAt.Unix}}"
    i=$(eng inspect -f "{{.State.Status}}|{{.HostConfig.RestartPolicy.Name}}|{{.State.ExitCode}}|$f|$own" "$c" 2>/dev/null) || continue
    st=${i%%|*}; i=${i#*|}; pol=${i%%|*}; i=${i#*|}; code=${i%%|*}; i=${i#*|}; t=${i%%|*}
    case $st:${i#*|} in exited:|stopped:) ;; *) continue ;; esac
    if [ $e = podman ]; then
        since=$boot; why="Podman does not start it at boot"
        back "${pol:-no}" && continue
    else
        since=$(stat -c %Y "${PP_DOCKER_PID:-/var/run/docker.pid}" 2>/dev/null) || since=$boot   # when this Docker started
        t=$(date -u -d "$(echo "$t" | cut -c1-19 | tr T " ")" +%s 2>/dev/null) || continue
        case ${pol:-no}:$code in
            no:*) why="no restart policy" ;;
            on-failure:0) why="restart policy on-failure, and it ended without an error" ;;
            *) continue ;;
        esac
    fi
    [ "$t" -lt "$since" ] 2>/dev/null && printf "%s\t%s\t%s\n" "$t" "$n" "$why"
done | sort -n | while IFS=$tab read -r t n why; do
    sp "$n"; eng start "$c" >/dev/null 2>&1 </dev/null && printf "%s\t%s\n" "$n" "$why"
done
exit 0'
# ctr_start_lost ID -- after a failed health check: starts the containers again that are missing for no other reason than
# the restart of the guest (or of Docker) that the update or the rollback needed (CTR_START_SH). Without this the update
# gets the blame: it is rolled back, night after night, and the containers stay down all the same.
ctr_start_lost() {
    local id=$1 names=() out n why fix
    [ "$FINGERPRINT" = 1 ] && [ -s "$RUN_DIR/fpdiff.$id" ] || return 0
    mapfile -t names < <(sed -n 's/^container \(.*\) no longer running$/\1/p' "$RUN_DIR/fpdiff.$id")
    [ ${#names[@]} -gt 0 ] || return 0
    out=$(GUEST_CMD_TIMEOUT=120 gsh "$id" "$CTR_START_SH" "${names[@]}" 2>/dev/null)
    [ -n "$out" ] || return 0
    log "  started again, because nothing else does after a restart: $(awk -F'\t' '{printf "%s%s (%s)", (NR > 1 ? ", " : ""), $1, $2}' <<<"$out")"
    while IFS=$'\t' read -r n why; do
        case $why in
            Podman*) fix="use a Quadlet unit, or the restart policy \"always\" together with podman-restart.service" ;;
            *) fix="docker update --restart unless-stopped $n (and \"restart: unless-stopped\" in its compose file, if it has one)" ;;
        esac
        notice "ctr-restart:$(g_label "$id")$id:$n" "$(g_label "$id")$id $(g_name "$id"): container $n was stopped by a restart that an update needed, and started again by pve-patchpilot ($why). After any other restart of the guest or the host it stays down. To change that, in the guest: $fix"
    done <<<"$out"
}
# In the guest, $1 = when the fingerprint was taken, then names of missing containers: prints those that came to their own
# end since: a job without a restart policy (or started with --rm) that finished without an error, and that nobody stopped
# (Docker's events; it forgets them when it restarts, and then this says nothing). Docker only.
CTR_ENDED_SH='docker --version 2>/dev/null | grep -qi "^docker version" || exit 0
since=$1; shift
for n in "$@"; do
    pol=$(docker inspect -f "{{.State.Status}}:{{.HostConfig.RestartPolicy.Name}}" "$n" 2>/dev/null)
    case $pol in exited:no|exited:|exited:on-failure) ;; "") pol=removed ;; *) continue ;; esac
    docker events --since "$since" --until "$(date +%s)" --filter type=container --filter "container=$n" \
        --format "{{.Action}} {{index .Actor.Attributes \"exitCode\"}}" 2>/dev/null |
        awk -v n="$n" "\$1 == \"die\" {d = (\$2 == \"0\")} \$1 ~ /^(kill|start|create|oom)\$/ {no = 1} END {if (d && !no) print n}"
done
exit 0'
# gone_ok ID -- after a failed health check: what is gone for a reason of its own goes to $RUN_DIR/gone.ID, and the next
# look leaves it out. Two cases: a container that finished its work, and a port of a program that someone had started by
# hand, when the guest has been restarted since (for the update or for a rollback, which can't bring it back either).
gone_ok() {
    local id=$1 names=() n p what since
    [ "$FINGERPRINT" = 1 ] && [ -s "$RUN_DIR/fpdiff.$id" ] || return 0
    mapfile -t names < <(sed -n 's/^container \([^/]*\) no longer running$/\1/p' "$RUN_DIR/fpdiff.$id")
    if [ ${#names[@]} -gt 0 ] && since=$(stat -c %Y "$RUN_DIR/fp.$id"); then
        while IFS= read -r n; do
            [ -n "$n" ] || continue
            log "  container $n finished its work in the meantime (no error, nothing stopped it): not counted"
            echo "container $n no longer running" >>"$RUN_DIR/gone.$id"
        done < <(GUEST_CMD_TIMEOUT=60 gsh "$id" "$CTR_ENDED_SH" "$((since - 60))" "${names[@]}" 2>/dev/null)
    fi
    [ -e "$RUN_DIR/restarted.$id" ] || return 0
    while read -r _ p what; do
        grep -qx "hand $p" "$RUN_DIR/fp.$id" || continue
        what=${what%% no longer*}
        echo "port $p $what no longer listening" >>"$RUN_DIR/gone.$id"
        log "  port $p $what: started by hand, and gone since the guest's restart: not counted"
        notice "by-hand:$(g_label "$id")$id:$p" "$(g_label "$id")$id $(g_name "$id"): the program on port $p $what had been started by hand, and an update needed a restart of the guest: it is not running any more. Start it again; as a systemd service (systemctl enable) it would come back by itself"
    done < <(grep '^port ' "$RUN_DIR/fpdiff.$id")
}
health_wait() { # id baseline -> poll until HEALTH_TIMEOUT, then one retry after RETRY_WAIT. LOOK_ONLY=1: starts nothing
    local id=$1 base=$2 t=0
    while :; do
        health_once "$id" "$base" && return 0
        [ "$SIM_FAIL" = 1 ] && break
        gone_ok "$id"
        [ "${LOOK_ONLY:-0}" = 1 ] || ctr_start_lost "$id"   # the next look tells whether they stay up
        [ $t -ge "$HEALTH_TIMEOUT" ] && break
        sleep 10; t=$((t + 10))
    done
    log "  health not OK after ${t}s ($HEALTH_MSG); retrying in ${RETRY_WAIT}s"
    sleep "$RETRY_WAIT"
    health_once "$id" "$base"
}

# ---------- fingerprint: zero-config health ("nothing that worked before the update may stop working") ----------
# Runs inside the guest (POSIX sh). One line per item: "port PORT PROCESS any|lo", "svc NAME", "ctr NAME"; and "hand PORT"
# for a port of a program that no restart brings back: started in a session (a shell, tmux, pct enter) or a service that is
# not enabled (gone_ok).
# Ports: TCP listeners below the ephemeral range. Services: running, enabled at boot, not started by a timer (so
# services that are started on demand -- by a timer, a socket or D-Bus (BusName=) -- don't count: they come and go,
# and if one of them breaks it shows up as a failed unit, which is checked anyway). Containers: running docker containers.
GUEST_FP_SH=$(cat <<'EOS'
lo=$(cut -f1 /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null); [ -n "$lo" ] || lo=32768
fp_ports() {
    awk -v lo="$lo" -v mode="$1" '
        { if (mode == "ss") { a = $4; p = "-"; if (match($0, /users:\(\("[^"]+"/)) p = substr($0, RSTART + 9, RLENGTH - 10) }
          else { if ($6 != "LISTEN") next; a = $4; p = $7; sub(/^[0-9]+\//, "", p); if (p == "" || p == "-") p = "-" }
          port = a; sub(/.*:/, "", port); addr = a; sub(/:[^:]*$/, "", addr)
          if (port !~ /^[0-9]+$/ || port + 0 >= lo + 0) next
          sc = (addr ~ /^(127\.|\[::1\]|::1$)/ || addr ~ /%lo$/) ? "lo" : "any"
          if (!(port in P)) { P[port] = p; S[port] = sc } else if (sc == "any") S[port] = "any" }
        END { for (k in P) print "port " k " " P[k] " " S[k] }'
}
if command -v ss >/dev/null 2>&1; then ss -Htlnp 2>/dev/null | fp_ports ss
elif command -v netstat >/dev/null 2>&1; then netstat -tlnp 2>/dev/null | fp_ports netstat; fi
if command -v systemctl >/dev/null 2>&1 && [ -d "${FP_SYSTEMD_DIR:-/run/systemd/system}" ]; then
    u=$(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}')
    [ -n "$u" ] && systemctl show -p Id -p UnitFileState -p TriggeredBy -p BusName $u 2>/dev/null | awk 'BEGIN { RS = "" }
        { id = ""; st = ""; t = 0; n = split($0, L, "\n")
          for (i = 1; i <= n; i++) { if (L[i] ~ /^Id=/) id = substr(L[i], 4); else if (L[i] ~ /^UnitFileState=/) st = substr(L[i], 15)
                                     else if (L[i] ~ /^(TriggeredBy|BusName)=./) t = 1 }
          if (id != "" && (st == "enabled" || st == "enabled-runtime") && !t) print "svc " id }'
elif command -v rc-status >/dev/null 2>&1; then
    rc-status -C default 2>/dev/null | awk '$2 == "[" && $3 == "started" { print "svc " $1 }'
fi
: ${PP_PROC:=/proc}
if command -v ss >/dev/null 2>&1 && [ -d "${FP_SYSTEMD_DIR:-/run/systemd/system}" ]; then
    ss -Htlnp 2>/dev/null | awk '{ a = $4; sub(/.*:/, "", a); while (match($0, /pid=[0-9]+/)) { print a, substr($0, RSTART + 4, RLENGTH - 4); $0 = substr($0, RSTART + RLENGTH) } }' |
    while read -r port pid; do
        c=""; [ -r "$PP_PROC/$pid/cgroup" ] && while IFS= read -r l; do case $l in 0::*|*:name=systemd:*) c=${l##*/} ;; esac; done <"$PP_PROC/$pid/cgroup"
        case $c in
            session-*.scope|tmux-spawn-*.scope|.lxc) echo "hand $port" ;;
            *.service) if [ "$(systemctl is-enabled "$c" 2>/dev/null)" = disabled ] &&
                    [ -z "$(systemctl show -p TriggeredBy -p WantedBy -p RequiredBy --value "$c" 2>/dev/null | tr -d ' \n')" ]; then echo "hand $port"; else echo "keep $port"; fi ;;
            *) echo "keep $port" ;;
        esac
    done | awk '$1 == "keep" {k[$2] = 1} $1 == "hand" {h[$2] = 1} END {for (p in h) if (!(p in k)) print "hand " p}'
fi
command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | sed 's/^/ctr /'
# rootless Podman: each user with lingering, as "ctr USER/NAME"
if command -v podman >/dev/null 2>&1; then
    for l in /var/lib/systemd/linger/*; do
        [ -e "$l" ] || continue; u=${l##*/}; uid=$(id -u "$u" 2>/dev/null) || continue; [ -d "/run/user/$uid" ] || continue
        (cd / && runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" podman ps --format '{{.Names}}' 2>/dev/null) | sed "s|^|ctr $u/|"
    done
fi
exit 0
EOS
)
# fp_http_class IP PORT -> ok (answers < 500) | 5xx | none (no HTTP answer)
fp_http_class() {
    local c
    c=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://$1:$2/" 2>/dev/null) || true
    [ "${c:-000}" = 000 ] && { c=$(curl -ks -o /dev/null -m 3 -w '%{http_code}' "https://$1:$2/" 2>/dev/null) || true; }
    case ${c:-000} in 000) echo none ;; 5??) echo 5xx ;; *) echo ok ;; esac
}
# fp_take ID IP [PORTS] -> fingerprint lines, sorted. Web probes (from the host) for reachable ports: all of them, or
# only PORTS (the ones that answered before, when re-checking).
fp_take() {
    local id=$1 ip=$2 only=${3-all} out port n=0 _p _proc scope
    out=$(gsh "$id" "$GUEST_FP_SH" 2>/dev/null)
    {
        printf '%s\n' "$out" | grep -E '^(port|svc|ctr|hand) '
        if [ -n "$ip" ]; then
            while read -r _p port _proc scope; do
                [ "$scope" = any ] || continue
                if [ "$only" != all ]; then [[ " $only " == *" $port "* ]] || continue; fi
                n=$((n + 1)); [ "$n" -gt 10 ] && break
                printf 'http %s %s\n' "$port" "$(fp_http_class "$ip" "$port")"
            done < <(printf '%s\n' "$out" | grep '^port ' | sort -k2,2n)
        fi
    } | sort -u
}
fp_summary() { awk '{n[$1]++} END{printf "%d ports, %d services, %d containers, %d web", n["port"], n["svc"], n["ctr"], n["http"]}' "$1"; }
# fp_diff BEFORE AFTER -> one line per thing that worked before and doesn't now (FINGERPRINT_IGNORE: space-separated
# kind:name patterns, e.g. "port:8080 svc:foo* ctr:bar"); rc 1 if any. Never counted: Podman's network helpers, which
# come and go with the containers that use them (aardvark-dns's port, netavark-firewalld-reload.service), and a pod's
# helper container named after the pod's ID (<12 hex digits>-infra), which gets a new name each time the pod is made
# again: a container that stopped is reported as such.   (pure, unit-tested)
fp_diff() {
    python3 -I -c 'import fnmatch, re, sys
def load(p):
    d = {"port": {}, "svc": set(), "ctr": set(), "http": {}}
    for l in open(p):
        f = l.split()
        if len(f) < 2: continue
        if f[0] == "port": d["port"][f[1]] = f[2] if len(f) > 2 else "-"
        elif f[0] in ("svc", "ctr"): d[f[0]].add(f[1])
        elif f[0] == "http" and len(f) > 2: d["http"][f[1]] = f[2]
    return d
b, a = load(sys.argv[1]), load(sys.argv[2])
ign = sys.argv[3].split() + ["svc:netavark-firewalld-reload.service"]
b["port"] = {p: n for p, n in b["port"].items() if n != "aardvark-dns"}
b["ctr"] = {c for c in b["ctr"] if not re.fullmatch(r"([^/]+/)?[0-9a-f]{12}-infra", c)}
skip = lambda k, n: any(fnmatch.fnmatchcase(k + ":" + n, g) for g in ign)
lost = []
for p in sorted(b["port"], key=int):
    if p not in a["port"] and not skip("port", p): lost.append("port %s (%s) no longer listening" % (p, b["port"][p]))
for s in sorted(b["svc"] - a["svc"]):
    if not skip("svc", s): lost.append("service %s no longer running" % s)
for c in sorted(b["ctr"] - a["ctr"]):
    if not skip("ctr", c): lost.append("container %s no longer running" % c)
for p in sorted(b["http"], key=int):
    if b["http"][p] == "ok" and p in a["port"] and a["http"].get(p, "ok") != "ok" and not skip("port", p):
        lost.append("web on port %s answered before, now %s" % (p, "no answer" if a["http"][p] == "none" else "HTTP 5xx"))
print("\n".join(lost))
sys.exit(1 if lost else 0)' "$1" "$2" "${FINGERPRINT_IGNORE:-}"
}
# fp_new BEFORE AFTER -> what listens/runs now that didn't before (context for a failure: a port that moved)   (pure, unit-tested)
fp_new() {
    awk 'NR==FNR { if ($1=="port"||$1=="svc"||$1=="ctr") b[$1 " " $2]=1; next }
         ($1=="port"||$1=="svc"||$1=="ctr") && !(($1 " " $2) in b) {
             if ($1=="port") printf "port %s (%s)\n", $2, ($3=="" ? "-" : $3)
             else printf "%s %s\n", ($1=="svc" ? "service" : "container"), $2 }' "$1" "$2"
}
fp_ok_web_ports() { awk '$1=="http" && $3=="ok"{print $2}' "$1" | paste -sd' '; }
