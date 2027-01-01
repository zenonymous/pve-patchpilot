# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2154  # pending, sec: locals of process_guest (guests.sh), changed here through bash's dynamic scope
# testfirst.sh -- functions only, sourced by guests.sh: test guests get their OS updates first.
#
# A guest with the tag <TAG_PREFIX>-test (or listed in TEST_GUESTS) is a test guest: updated at the start of the run, the
# usual way. The other guests with the same OS release install a package version once a test guest has run it for
# TEST_DAYS and is still healthy: checked every night, as after an update, against its last healthy night. That catches
# what the check right after an update can't: the service that dies the next day, the app you notice yourself.
# Never waiting: packages that no test guest has, security updates (TEST_SECURITY=1: they wait too), Alpine's packages
# (apk can't hold a package back), and a run with --no-wait. App updates have waiting periods of their own.
# What may go in is installed by name (OS_ONLY, os_update), with whatever it needs; the rest is left alone.
# State ($TF_DIR): ID.tsv the packages of test guest ID; ID.state, ID.units, ID.fp how healthy it was; waiting.tsv.

TF_DIR=$PP_STATE_DIR/testguests

# tf_begin -> this run's test guests in $RUN_DIR/testguests; what is known about guests that no longer are one goes
tf_begin() {
    local id f
    test_guests >"$RUN_DIR/testguests"
    [ "$DRY_RUN" = 1 ] && return 0
    for f in "$TF_DIR"/*.*; do
        id=${f##*/}; id=${id%%.*}
        [[ $id =~ ^[0-9]+$ ]] && ! grep -qx "$id" "$RUN_DIR/testguests" && rm -f "$f"
    done
    return 0
}
# tf_oskey "ID VERSION_ID" -> what two guests must share for one to test the other's packages   (pure, unit-tested)
tf_oskey() {
    local id v; read -r id v _ <<<"$1"
    case $id in almalinux|rocky|rhel|centos|ol) v=${v%%.*} ;; esac   # 9.6 and 9.7 have the same repositories
    printf '%s' "${id:-unknown}${v:+ $v}"
}
TF_OS_SH='. /etc/os-release 2>/dev/null || . /usr/lib/os-release 2>/dev/null; echo "${ID:-} ${VERSION_ID:-}"'
# what is installed, and since when. dpkg keeps no dates: the list of a package's files is written when it is unpacked
TF_PKGS_SH='if command -v dpkg-query >/dev/null 2>&1; then
    dpkg-query -W -f "\${db:Status-Abbrev} \${Package} \${Version}\n" | awk "\$1 ~ /^.i/ {print \"P\", \$1, \$2, \$3}"
    cd /var/lib/dpkg/info && stat -c "T %Y %n" -- *.list
else rpm -qa --qf "R %{INSTALLTIME} %{NAME} %|EPOCH?{%{EPOCH}:}|%{VERSION}-%{RELEASE}\n"; fi'
# of these "svc NAME" / "ctr NAME": the ones that were switched off or removed, or that finished their work (a container
# without a restart policy that ended without an error), which is no failure
TF_REMOVED_SH='for x in "$@"; do n=${x#* }
    case $x in
        svc*) systemctl is-enabled -q "$n" 2>/dev/null ;;
        */*)  u=${n%%/*}; (cd / && runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$u")" podman container exists "${n#*/}") 2>/dev/null ;;
        *)    case $(docker container inspect -f "{{.State.Status}}:{{.State.ExitCode}}:{{.HostConfig.RestartPolicy.Name}}" "$n" 2>/dev/null) in
                  ""|exited:0:|exited:0:no|exited:0:on-failure) false ;; esac ;;
    esac || echo "$x"
done; exit 0'

# tf_known ID -- what tf_look compares with: the fingerprint of the last healthy night, without what was removed on purpose
# since (then no port counts: the ones that are gone may have belonged to it)
tf_known() {
    local gone=() f="$TF_DIR/$1.fp" to="$RUN_DIR/tf.$1/fp.$1"
    mkdir -p "$RUN_DIR/tf.$1"
    [ -s "$f" ] && [ -s "$RUN_DIR/fp.$1" ] || return 0
    mapfile -t gone < <(comm -23 <(grep -E '^(svc|ctr) ' "$f" | sort) <(sort "$RUN_DIR/fp.$1"))
    [ ${#gone[@]} -gt 0 ] && mapfile -t gone < <(gsh "$1" "$TF_REMOVED_SH" "${gone[@]}" 2>/dev/null)
    if [ ${#gone[@]} -eq 0 ]; then cp "$f" "$to"; return; fi
    log "  test guest: removed, switched off or finished since the last run: $(printf '%s\n' "${gone[@]#* }" | paste -sd' ')"
    grep -vE '^(port|http) ' "$f" | grep -vxF -f <(printf '%s\n' "${gone[@]}") >"$to"
    return 0
}
# tf_look ID -> what is worse than on the last healthy night ("" = nothing): the check an update gets, with that as "before"
tf_look() {
    local u="$TF_DIR/$1.units"; [ -e "$u" ] || u="$RUN_DIR/base.$1"
    ( RUN_DIR="$RUN_DIR/tf.$1"; SIM_FAIL=0; health_once "$1" "$u" || sed -E 's/[; ]+$//; s/(^|; )lost: /\1/g' <<<"$HEALTH_MSG" )
}
# tf_second ID SINCE WAS -> TF_SECOND: what only the second check (secondcheck.sh) can see: a service that keeps crashing,
# memory, disks ("" = nothing). It is looked at again here: it may be repaired. WAS, what was wrong last night, stays if
# that can't be measured any more: updated since (the second check compares with the newer state then), or rolled back by a
# run of ours. Only you end that, with a rollback or your OK.
tf_second() {
    local end="" ran
    TF_SECOND=$(second_get "$1" own)
    if [ -n "$TF_SECOND" ] && [ "$DRY_RUN" != 1 ]; then
        log "  test guest: the second check found a problem; looking again"
        ( RUN_DIR="$RUN_DIR/tf2.$1"; mkdir -p "$RUN_DIR"; : >"$RUN_DIR/results"; KEEP_EVIDENCE=0; SIM_FAIL=0; second_look "$1" ) || true
        TF_SECOND=$(second_get "$1" own)
    fi
    if [ -z "$TF_SECOND" ] && [[ $3 == "second check: "* ]] && [ "${SECOND_CHECK:-0}" = 1 ]; then
        [ ! -s "$SECOND_DIR/$1/info.json" ] || end=$(sc_py get "$SECOND_DIR/$1/info.json" end)
        ran=$(stat -c %Y "$TF_DIR/$1.tsv" 2>/dev/null || echo "$2")   # the end of its last run (tf_record)
        if ! { [ "${end:-9999999999}" -le "$2" ] && [[ $(second_get "$1" result) =~ ^(ok|problem)$ ]]; } &&   # measured again
           [ "$(second_tasks "$1" "$ran")" != rolled-back ]; then TF_SECOND=$(sed 's/ *$//' <<<"${3#second check: }"); fi
    fi
    [ -z "$TF_SECOND" ] || TF_SECOND="second check: $TF_SECOND"
}
# tf_health ID NAME -- a test guest, before its own update: still as healthy as on the last healthy night?
tf_health() {
    local id=$1 name=$2 bad look good=0 since=0 well=0 was=""
    tf_known "$id"; bad=$(tf_look "$id")
    if [ -n "$bad" ]; then   # it may just be starting, or busy: a second look
        sleep "$RETRY_WAIT"; g_failed_units "$id" | sed '/^$/d' >"$RUN_DIR/base.$id"
        [ "$FINGERPRINT" = 1 ] && fp_take "$id" "$(g_ip "$id")" >"$RUN_DIR/fp.$id"
        bad=$(tf_look "$id")
    fi
    [ -e "$TF_DIR/$id.state" ] && IFS=$'\t' read -r _ good since well was <"$TF_DIR/$id.state"
    if [ -z "$bad" ]; then tf_second "$id" "${since:-0}" "$was"; bad=$TF_SECOND; fi
    [ "$DRY_RUN" = 1 ] && { log "  test guest: ${bad:-healthy}"; return 0; }
    look=$(date +%s); mkdir -p "$TF_DIR"
    if [ -n "$bad" ] && [ "${since:-0}" != 0 ] && is_approved test-guest "$id" "$since"; then
        log "  test guest: accepted as it is now (pve-patchpilot approve): $bad"; approval_drop test-guest "$id"; bad=""; since=0
        [ "$(second_get "$id" result)" != problem ] || second_done "$id" ok "accepted as it is (pve-patchpilot approve)"
    fi
    if [ -z "$bad" ]; then
        [ "${since:-0}" = 0 ] || { well=$look; log "  test guest: healthy again; its $TEST_DAYS days start again"; }
        printf '%s\t%s\t0\t%s\t\n' "$look" "$look" "${well:-0}" >"$TF_DIR/$id.state"
        cp "$RUN_DIR/base.$id" "$TF_DIR/$id.units"
        # (without the ports of ssh sessions, X11 and port forwarding, and of programs started by hand: the next restart ends them)
        [ ! -e "$RUN_DIR/fp.$id" ] || awk 'NR == FNR {if ($1 == "hand") h[$2] = 1; next}
            $1 == "hand" || (($1 == "port" || $1 == "http") && $2 in h) || ($1 == "port" && $3 ~ /^sshd/ && $4 == "lo") {next} {print}' \
            "$RUN_DIR/fp.$id" "$RUN_DIR/fp.$id" >"$TF_DIR/$id.fp"
        return 0
    fi
    [ "${since:-0}" != 0 ] || since=$look
    printf '%s\t%s\t%s\t%s\t%s\n' "$look" "${good:-0}" "$since" "${well:-0}" "$(tr '\t\n' '  ' <<<"$bad")" >"$TF_DIR/$id.state"
    log "  test guest: NOT healthy: $bad"
    if [[ $bad == "second check: "* ]]; then look="waits on the other guests. Once that is solved, approve it, or roll it back"
    else look="waits on the other guests until that is fixed, and then $TEST_DAYS days more. If it is meant to be like this now, approve it"; fi
    hold test-guest "$id" "$since" "test-guest:$id:$since" "$GL$id $name: this test guest is no longer as healthy as it was: $bad. What it got in the last $TEST_DAYS days $look."
}
# tf_record ID -- a test guest, after its own run: what it has now
tf_record() {
    local id=$1
    [ "$DRY_RUN" != 1 ] && grep -qx "$id" "$RUN_DIR/testguests" && [ -e "$TF_DIR/$id.state" ] && [ "$(g_status "$id")" = running ] || return 0
    grep -qE "^(ct|vm)=$id .*status=(excluded|skipped)( |$)" "$RUN_DIR/results" && return 0
    gsh "$id" "$TF_PKGS_SH" 2>/dev/null |
        python3 -I "$PP_LIB_DIR/testfirst.py" record "$TF_DIR" "$id" "$(g_label "$id")$id" \
            "$(tf_oskey "$(gsh "$id" "$TF_OS_SH" 2>/dev/null)")" "$(date +%s)" "$RUN_DIR/offer.$id" ||
        log "  WARN: could not read the packages of test guest $id"
}
# tf_applies ID PM -> rc 0 if updates of this guest wait for a test guest
tf_applies() {
    [ "${NO_WAIT:-0}" != 1 ] && [ "${TEST_DAYS:-0}" -gt 0 ] && [ -n "$(pm_family "$2")" ] && [ -s "$RUN_DIR/testguests" ] &&
        ! grep -qx "$1" "$RUN_DIR/testguests"
}
# tf_wait ID PM -- before the update of any other guest: what waits is taken out of pending (and sec) and out of the
# pending list; WAITS says so in the reports, OS_ONLY names what may be installed ("-": nothing but MAJOR_TARGETS)
tf_wait() {
    local id=$1 pm=$2 w="$RUN_DIR/tfwait.$1" p="$RUN_DIR/pend.$1" free="$RUN_DIR/tffree.$1" names n new a ids
    security_pkgs "$id" "$pm" "$RUN_DIR/sim.$id" | sort -u >"$free.sec"
    if [ "${TEST_SECURITY:-0}" = 1 ]; then : >"$free"; else cp "$free.sec" "$free"; fi
    mapfile -t ids <"$RUN_DIR/testguests"
    {   if [ "$OS_UPDATE" = security ]; then awk 'NR == FNR {s[$1] = 1; next} $1 in s' "$free.sec" "$p"; else cat "$p"; fi
        # dnf: a held major's newest same-major version is installed too (majors.sh); it is not in the pending list
        [ -z "${MAJOR_TARGETS:-}" ] || [ "$OS_UPDATE" = security ] ||
            awk -F'\t' '$1 == "hold" && $5 != "-" {v = $5; sub(/^0:/, "", v); print $2, v}' "$RUN_DIR/majors.$id"
    } | python3 -I "$PP_LIB_DIR/testfirst.py" wait "$TF_DIR" "$(tf_oskey "$(gsh "$id" "$TF_OS_SH" 2>/dev/null)")" "$id" "$TEST_DAYS" \
            "$(date +%s)" "$free" "$([ "$DRY_RUN" = 1 ] && echo 0 || echo 1)" "${ids[@]}" >"$w"
    [ -s "$w" ] || return 0
    WAITS=$(python3 -I "$PP_LIB_DIR/testfirst.py" text <"$w")
    names=" $(cut -f1 "$w" | sort -u | paste -sd' ') "; n=$(wc -w <<<"$names")
    log "  waiting: $WAITS: $(awk -F'\t' '{print $1 "=" $2}' "$w" | head -n 12 | paste -sd' ')$([ "$n" -gt 12 ] && echo " ...")"
    [ "$DRY_RUN" = 1 ] || awk -F'\t' -v g="$GL$id" '$4 == "missing" || $4 == "unseen" {print g "\t" $0}' "$w" >>"$RUN_DIR/tfstuck"
    a=$(awk -v h="$names" 'index(h, " " $1 " ")' "$free.sec" | grep -c .)
    if [ "$a" -gt 0 ]; then SEC_HELD=$((${SEC_HELD:-0} + a)); sec=$((sec > a ? sec - a : 0)); fi
    # a package that isn't installed yet comes with the one that needs it: no update of its own
    new=" $([ "$pm" = apt-get ] && awk '/^Inst / && $3 !~ /^\[/ {print $2}' "$RUN_DIR/sim.$id" | paste -sd' ') "
    awk -v h="$names" -v x="$new" 'index(h, " " $1 " ") == 0 && index(x, " " $1 " ") == 0' "$p" >"$p.tmp" && mv "$p.tmp" "$p"
    MAJOR_TARGETS=$(for a in ${MAJOR_TARGETS:-}; do
        awk -F'\t' -v t="$a" '$1 "-" $2 == t {f = 1} END {exit !f}' "$w" || echo "$a"; done | paste -sd' ')
    if [ "$OS_UPDATE" = security ]; then OS_ONLY=$(awk 'NR == FNR {s[$1] = 1; next} $1 in s {print $1}' "$free.sec" "$p" | paste -sd' ')
    else OS_ONLY=$(awk '{print $1}' "$p" | paste -sd' '); fi
    pending=$(wc -w <<<"$OS_ONLY")
    [ "$OS_UPDATE" = security ] || pending=$((pending + $(wc -w <<<"$MAJOR_TARGETS")))
    [ -n "$OS_ONLY" ] || OS_ONLY=-
}
# tf_stuck_notice -- what has waited for a week longer than it should, because the test guest doesn't get it
tf_stuck_notice() {
    local t
    [ -s "$RUN_DIR/tfstuck" ] || return 0
    t=$(awk -F'\t' -v now="$(date +%s)" -v max="$(( (TEST_DAYS + 7) * 86400 ))" 'now - $7 >= max {
            if (!($2 in g)) o[++n] = $2; if (!(($2, $1) in had)) g[$2] = g[$2] (g[$2] ? ", " : "") $1; had[$2, $1] = 1; l[$6] = 1}
        END {if (!n) exit; for (x in l) s = s (s ? ", " : "") x
             printf "%s\t", s; for (i = 1; i <= n && i <= 6; i++) printf "%s%s (%s)", (i > 1 ? ", " : ""), o[i], g[o[i]]; if (n > 6) printf ", and %d more", n - 6}' "$RUN_DIR/tfstuck")
    [ -n "$t" ] || return 0
    notice "test-stuck:${t%%$'\t'*}" "test guest ${t%%$'\t'*} doesn't get these updates, and other guests have been waiting for them for more than $((TEST_DAYS + 7)) days: ${t#*$'\t'}. Is it stopped, excluded or not updated (pve-patchpilot status), or are they on hold in it (apt-mark showhold)? To update a guest without waiting: pve-patchpilot guests --guest ID --no-wait"
}
# tf_doctor ID STATE MODE OS_UPDATE -> for doctor: sets TF_NOTE (what the guest is or waits for) and TF_ISSUE
tf_doctor() {
    local id=$1 key f since=0 why=""
    TF_NOTE=""; TF_ISSUE=""
    [ -n "${TEST_LIST:-}" ] && [ "${TEST_DAYS:-0}" -gt 0 ] || return 0
    if [[ " $TEST_LIST " == *" $id "* ]]; then
        TF_NOTE=", test guest"
        [ -e "$TF_DIR/$id.state" ] && IFS=$'\t' read -r _ _ since _ why <"$TF_DIR/$id.state"
        if [ "$3" = exclude ]; then TF_ISSUE="it is a test guest, but excluded: nothing gets tested on it"
        elif [ "$2" != running ]; then TF_ISSUE="it is a test guest, but stopped: nothing gets tested on it"
        elif [ "$3" = notify ]; then TF_ISSUE="it is a test guest, but notify-only: the other guests wait until you have updated it yourself"
        elif [ "$4" != 1 ]; then TF_ISSUE="it is a test guest, but $([ "$4" = security ] && echo "gets security updates only: the other packages are not tested on it" || echo "its OS is not updated (OS_UPDATE=0)")"
        elif [ -z "$(pm_family "$(detect_pm "$id")")" ]; then TF_ISSUE="it is a test guest, but only the packages of apt and dnf/yum guests can wait"
        elif [ "${since:-0}" != 0 ]; then TF_ISSUE="this test guest is no longer as healthy as it was, so what it got since then waits on the other guests: $why (pve-patchpilot held)"; fi
    elif [ "$2" = running ] && [ "$3" = auto ]; then
        key=$(tf_oskey "$(gsh "$id" "$TF_OS_SH" 2>/dev/null)"); why=""
        for f in $TEST_LIST; do [ -r "$TF_DIR/$f.tsv" ] && grep -qxF "#os $key" "$TF_DIR/$f.tsv" && why+=" $(g_label "$f")$f"; done
        TF_NOTE=", $([ -n "$why" ] && echo "test guest:$why" || echo "no test guest for $key")"
    fi
}
