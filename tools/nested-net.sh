# shellcheck shell=bash
# tools/nested-net.sh -- sourced by nested-test.sh: an outage of the internet connection costs a wait, not hours of tests.
#
# Downloads wait and try again. While suites run, the connection is watched: a suite that needs the internet and fails
# gets ONE second try, and only if the connection was really down meanwhile (no server in NET_URLS answered). The first
# try stays in the summary and its logs in first-try-SUITE/, so a second try never hides anything.
# SPDX-License-Identifier: GPL-3.0-or-later
NET_URLS=${NT_NET_URLS:-http://deb.debian.org/debian/dists/stable/Release https://github.com/robots.txt}
NET_PAUSE=${NT_NET_PAUSE:-10}
CURL_AGAIN=(--retry 20 --retry-delay 30 --retry-all-errors --connect-timeout 20)   # for the downloads: up to 10 minutes and more

net_answers() { # -> how many of NET_URLS answer
    local u n=0; for u in $NET_URLS; do curl -fsS -o /dev/null --max-time 8 "$u" 2>/dev/null && n=$((n + 1)); done; echo "$n"
}
net_wait() { # [MINUTES] -> rc 0 once all of them answered three times in a row; rc 1 after MINUTES (60)
    local ok=0 end; end=$(( $(date +%s) + ${1:-60} * 60 ))
    while :; do
        if [ "$(net_answers)" = "$(wc -w <<<"$NET_URLS")" ]; then ok=$((ok + 1)); [ $ok -lt 3 ] || return 0; else ok=0; fi
        [ "$(date +%s)" -lt "$end" ] || return 1
        sleep "$NET_PAUSE"
    done
}
net_watch() { # FILE: until killed, a line (seconds since the epoch) for every check that no server answered
    while :; do [ "$(net_answers)" != 0 ] || date +%s >>"$1"; sleep "$NET_PAUSE"; done
}
net_down_since() { # FILE SECONDS -> how many of those checks since then
    [ -r "$1" ] || { echo 0; return; }
    awk -v t="$2" '$1 >= t {n++} END {print n + 0}' "$1"
}
net_suite() { # SUITE -> rc 0 if it needs the internet (unit and the boot self-tests don't: they never get a second try)
    case $1 in hostrun|hostupdate|hostupdate:*|enc|kuma|byhand|e2e:*) return 0 ;; *) return 1 ;; esac
}
