#!/bin/bash
# migrate-from-autoupdate.sh -- move a pre-release "autoupdate" install to pve-patchpilot.
#
#   tools/migrate-from-autoupdate.sh            show what would happen (changes nothing)
#   tools/migrate-from-autoupdate.sh --apply    do it
#
# Run ./install.sh first (without --enable). Then this script:
#   1. copies /etc/autoupdate/autoupdate.conf to /etc/pve-patchpilot/pve-patchpilot.conf and pins the old
#      names (SNAP_PREFIX=autoupd, TAG_PREFIX=autoupdate, VZDUMP_NOTES_PREFIX="autoupdate "), so existing
#      snapshots, vzdump backups and PVE tags keep counting for retention, rollback and selection;
#   2. copies guests.d/*.conf and the state (/var/lib/autoupdate: last runs, per-guest results, notices);
#   3. disables the autoupdate-* timers and enables the pve-patchpilot-* ones (same schedule).
# Old files are left in place (only disabled), so the switch can be undone; the script prints how.
# ROOT=/some/dir runs everything below that directory instead of / (tests; no systemctl).
set -euo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later

APPLY=0
case ${1:-} in --apply) APPLY=1 ;; "") ;; -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;; *) echo "unknown argument: $1" >&2; exit 2 ;; esac
R=${ROOT:-}
OLD_ETC=$R/etc/autoupdate NEW_ETC=$R/etc/pve-patchpilot
OLD_STATE=$R/var/lib/autoupdate NEW_STATE=$R/var/lib/pve-patchpilot
OLD_TIMERS="autoupdate-guests.timer autoupdate-guests-stopped.timer autoupdate-host.timer"
NEW_TIMERS="pve-patchpilot-guests.timer pve-patchpilot-guests-stopped.timer pve-patchpilot-host.timer"

die() { echo "migrate: $*" >&2; exit 1; }
do_() { if [ "$APPLY" = 1 ]; then "$@"; else printf '  would:'; printf ' %q' "$@"; echo; fi; }
sysd() { if [ -z "$R" ]; then do_ systemctl "$@"; else echo "  (ROOT set, skipped: systemctl $*)"; fi; }

[ -z "$R" ] && [ "$(id -u)" != 0 ] && die "run as root"
[ -r "$OLD_ETC/autoupdate.conf" ] || die "no old install found ($OLD_ETC/autoupdate.conf missing)"
[ -d "$NEW_ETC" ] || die "$NEW_ETC missing: run ./install.sh first"
LIBDIR="$(cd "$(dirname "$(readlink -f "$0")")/../lib/pve-patchpilot" && pwd)"
# cfg_untouched FILE -> rc 0 if every setting in FILE still has pve-patchpilot's default value (a fresh install's
# config, from whichever version of the example), i.e. replacing it loses nothing
cfg_untouched() {
    bash -c 'PP_CONF_DIR=/nonexistent PP_STATE_DIR=$(mktemp -d); . "$1/common.sh" >/dev/null 2>&1 || exit 2
        out=$(python3 -I "$1/ppconf.py" global "$2") || exit 2
        while IFS= read -r line; do
            [ -n "$line" ] || continue; k=${line%%=*}
            before=$(declare -p "$k" 2>/dev/null | sed -E "s/^declare -[a-zA-Z-]+ //"); eval "$line"
            after=$(declare -p "$k" 2>/dev/null | sed -E "s/^declare -[a-zA-Z-]+ //")
            [ "$before" = "$after" ] || { echo "$k"; exit 1; }
        done <<<"$out"' _ "$LIBDIR" "$1"
}
if [ -e "$NEW_ETC/pve-patchpilot.conf" ] && ! changed=$(cfg_untouched "$NEW_ETC/pve-patchpilot.conf"); then
    die "$NEW_ETC/pve-patchpilot.conf was edited (e.g. ${changed:-?} differs from the default); move it away first if the old config should replace it"
fi
[ "$APPLY" = 1 ] || echo "Dry run (nothing changes; --apply to do it):"

echo "0. config syntax (pve-patchpilot parses config files and never runs them: plain KEY=value / KEY=(...) only)"
PPCONF="$(cd "$(dirname "$(readlink -f "$0")")/../lib/pve-patchpilot" && pwd)/ppconf.py"
bad=0
python3 -I "$PPCONF" global "$OLD_ETC/autoupdate.conf" >/dev/null || bad=1
for f in "$OLD_ETC"/guests.d/*.conf; do [ -e "$f" ] && { python3 -I "$PPCONF" guest "$f" >/dev/null || bad=1; }; done
[ "$bad" = 0 ] || die "fix the lines above in $OLD_ETC first (the old scripts accepted them, pve-patchpilot does not)"
echo "  ok"

echo "1. config"
pins=""
for kv in 'SNAP_PREFIX=autoupd' 'TAG_PREFIX=autoupdate' 'VZDUMP_NOTES_PREFIX="autoupdate "'; do
    grep -qE "^${kv%%=*}=" "$OLD_ETC/autoupdate.conf" || pins+="$kv"$'\n'
done
do_ install -m 600 "$OLD_ETC/autoupdate.conf" "$NEW_ETC/pve-patchpilot.conf"
if [ -n "$pins" ]; then
    echo "  pinning old names: $(paste -sd' ' <<<"$pins")"
    [ "$APPLY" = 1 ] && printf '\n# migrated from autoupdate %s: keep the old names so existing snapshots, backups and tags still count\n%s' \
        "$(date +%F)" "$pins" >>"$NEW_ETC/pve-patchpilot.conf"
fi
for f in "$OLD_ETC"/guests.d/*.conf; do
    [ -e "$f" ] || continue
    if [ -e "$NEW_ETC/guests.d/$(basename "$f")" ]; then echo "  kept existing guests.d/$(basename "$f")"
    else do_ install -m 644 "$f" "$NEW_ETC/guests.d/"; fi
done

echo "2. state"
if [ -d "$OLD_STATE" ]; then
    do_ install -d -m 700 "$NEW_STATE"
    do_ cp -a "$OLD_STATE/." "$NEW_STATE/"
    do_ chmod 700 "$NEW_STATE"      # cp -a gives it the old directory's own mode (often 755); the state stays private
else
    echo "  no old state ($OLD_STATE)"
fi

echo "3. timers"
# shellcheck disable=SC2086
sysd disable --now $OLD_TIMERS
sysd disable autoupdate-postboot.service
sysd enable pve-patchpilot-postboot.service
# shellcheck disable=SC2086
sysd enable --now $NEW_TIMERS

cat <<EOF

Check:  pve-patchpilot status ; pve-patchpilot guests --dry-run
Undo:   systemctl disable --now $NEW_TIMERS; systemctl enable --now $OLD_TIMERS; systemctl enable autoupdate-postboot.service
Later, remove the old install (after a few good runs):
  rm -r /etc/autoupdate /var/lib/autoupdate /usr/local/lib/autoupdate
  rm /usr/local/sbin/autoupdate-guests /usr/local/sbin/autoupdate-host /usr/local/sbin/autoupdate-discover
  rm /etc/systemd/system/autoupdate-*.service /etc/systemd/system/autoupdate-*.timer; systemctl daemon-reload
  rm /etc/pve/notification-templates/default/autoupdate-*.txt.hbs
  (other units that source /usr/local/lib/autoupdate/common.sh, e.g. one-off reminders, stop working then)
EOF
