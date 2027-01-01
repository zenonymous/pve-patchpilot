# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# updatedays.sh -- functions only (sourced by guests.sh and doctor.sh): the days a guest is updated on.
#
# UPDATE_DAYS="Sat", "Mon-Fri", "Tue,Sat" (guests.d/ID.conf, or for all guests in pve-patchpilot.conf; empty: every day).
# The nightly run leaves a guest alone on other days: nothing is run in it, and its last result stays as it is. The day
# is the one the run starts on: at 03:30, "Sat" is the night from Friday to Saturday. A run that names the guest
# (--guest ID) and the monthly run for stopped guests don't look at it; notify-only and excluded guests change nothing,
# so they aren't left out either. ppconf.py checks the syntax.

ud_norm() { # SPEC -> the days as digits, Monday = 1: "Sat,Mon-Wed" -> 1236; nothing for an empty one
    local t a b i n=mon.tue.wed.thu.fri.sat.sun out=""
    for t in $(tr 'A-Z,' 'a-z ' <<<"$1"); do
        a=${t%%-*}; b=${t##*-}
        a=${n%%"$a"*}; b=${n%%"$b"*}; a=$((${#a} / 4)); b=$((${#b} / 4))
        i=$a; out+=$((i + 1))
        while [ "$i" -ne "$b" ]; do i=$(((i + 1) % 7)); out+=$((i + 1)); done
    done
    [ -z "$out" ] || fold -w1 <<<"$out" | sort -u | tr -d '\n'
}
ud_names() { # DIGITS -> "Mon, Tue, Sat"
    local n=(x Mon Tue Wed Thu Fri Sat Sun) i out=""
    for ((i = 0; i < ${#1}; i++)); do out+="${out:+, }${n[${1:i:1}]}"; done
    printf '%s' "$out"
}
ud_of() { # ID -> the digits of the days it is updated on; nothing: every day (or never changed anyway)
    local f=$PP_CONF_DIR/guests.d/$1.conf
    [ -n "${UPDATE_DAYS:-}" ] || grep -qsE '^[[:space:]]*UPDATE_DAYS=' "$f" || return 0
    (
        MODE=auto
        if [ -r "$f" ]; then conf_load guest "$f" || exit 0; fi   # a config error: process_guest reports it
        apply_tags "$1"
        [ "$MODE" = auto ] || exit 0
        d=$(ud_norm "$UPDATE_DAYS"); [ "$d" = 1234567 ] || printf '%s' "$d"
    )
}
ud_filter() { # DOW IDS... -> the ones to update on that day (1-7), one per line; what is left out goes to the log
    local dow=$1 id d; shift
    for id in "$@"; do
        d=$(ud_of "$id")
        if [ -z "$d" ] || [[ $d == *"$dow"* ]]; then echo "$id"
        else log "$(g_label "$id")$id $(g_name "$id"): not today, it is updated on $(ud_names "$d") (now: pve-patchpilot guests --guest $id)" >&2; fi
    done
}
ud_next() { # "Thu 2026-12-31 03:39" SPEC -> the same time on the first of its days from then on
    local d i t when=$1
    d=$(ud_norm "$2")
    if [ -n "$d" ] && [[ $when =~ ([0-9]{4}-[0-9]{2}-[0-9]{2})(\ [0-9:]+)? ]]; then
        t=${BASH_REMATCH[2]}
        for i in 0 1 2 3 4 5 6; do
            when=$(LC_ALL=C TZ=UTC date -d "${BASH_REMATCH[1]} +$i day" '+%u %a %F')
            [[ $d == *"${when%% *}"* ]] && break
        done
        when="${when#* }$t"
    fi
    printf '%s' "$when"
}
