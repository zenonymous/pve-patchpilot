# shellcheck shell=bash
# tests/unit.sh -- sourced by every file in tests/unit/: an own, empty environment, `eq`, and the functions of guests.sh.
# The commands of a PVE host are stubs (tests/stubs): nothing here touches a real guest.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB=${PP_LIB_DIR:-$(cd "$HERE/../lib/pve-patchpilot" && pwd)}
export PP_TEST=1 PP_LIB_DIR=$LIB PP_FIXTURES=$HERE/fixtures PP_TEST_PATH=$HERE/stubs PP_RESOLV_CONF=$HERE/fixtures/resolv.conf
TMPDIR=$(mktemp -d); export TMPDIR   # every temporary file of the tests is in here
exec {ERR_FD}>&2 2>"$TMPDIR/stderr"; trap 'cat "$TMPDIR/stderr" >&$ERR_FD; rm -rf "$TMPDIR"' EXIT   # checked at the end
PP_CONF_DIR=$(mktemp -d); PP_STATE_DIR=$(mktemp -d); PP_LOCK=$(mktemp); export PP_CONF_DIR PP_STATE_DIR PP_LOCK
PP_PVE_DIR=$(mktemp -d); mkdir -p "$PP_PVE_DIR/qemu-server"; export PP_PVE_DIR   # g_kind: VMs = fixtures/qm/*.conf
for f in "$HERE"/fixtures/qm/*.conf; do : >"$PP_PVE_DIR/qemu-server/${f##*/}"; done
pass=0; fail=0
eq() { # name expected actual
    if [ "$2" == "$3" ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
    else fail=$((fail+1)); printf '  FAIL %s\n       expected: %q\n       actual:   %q\n' "$1" "$2" "$3"; fi
}
plan() { # fixture args...
    local f=$1; shift
    python3 -I "$LIB/pinplan.py" --now 2026-11-28T12:00:00Z "$@" <"$PP_FIXTURES/$f" | tr '\t' ' ' | paste -sd'|'
}
finish() { # the last line of every file
    eq "nothing unexpected on stderr" "" "$(grep -v 'Broken pipe' "$TMPDIR/stderr")"   # (GitHub's runner ignores SIGPIPE)
    echo "passed=$pass failed=$fail"
    [ "$fail" -eq 0 ]; exit
}

# shellcheck disable=SC1090
. "$LIB/guests.sh"   # functions only (main is guarded)
. "$LIB/discover.sh"; . "$LIB/doctor.sh"   # functions only

# used by several files
PPC() { python3 -I "$LIB/ppconf.py" "$@"; }
cf() { local f; f=$(mktemp); printf '%s\n' "$2" >"$f"; PPC "$1" "$f" 2>&1 | sed "s|^$f:|L|"; rm -f "$f"; }
ou() { ( gsh() { printf '%s' "$2"; }; log() { :; }; APT_OPTS="-y"; OS_OFFLINE=$1; os_update 100 "$2" "$3" "${4:-}" ) }
eval "$(sed -n '/^kv() {/,/^}/p' "$LIB/host.sh")"   # the one function of host.sh that others need: writes state files
