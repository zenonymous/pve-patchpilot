#!/bin/bash
# install.sh -- install pve-patchpilot from this checkout onto a Proxmox VE host.
#
#   ./install.sh [--prefix /usr/local] [--enable]       install; an existing config is never overwritten
#   ./install.sh --uninstall [--purge]                   remove; config + state are kept unless --purge
#
#   --prefix DIR  : program files go to DIR/sbin and DIR/lib/pve-patchpilot (default /usr/local)
#   --enable      : also enable + start the timers (default: print how to, after you have reviewed the config)
#   --destdir DIR : stage into DIR instead of / (packaging, tests); no systemctl, no root or PVE check
#   --force       : install on a machine that is no Proxmox VE, Backup Server or Mail Gateway host (tests only)
set -euo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later

PREFIX=/usr/local DESTDIR="" ACTION=install ENABLE=0 PURGE=0 FORCE=0
die() { echo "install.sh: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
    case $1 in
        --prefix) PREFIX=${2:?--prefix needs a directory}; shift ;;
        --destdir) DESTDIR=${2:?--destdir needs a directory}; shift ;;
        --enable) ENABLE=1 ;;
        --uninstall) ACTION=uninstall ;;
        --purge) PURGE=1 ;;
        --force) FORCE=1 ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done
case $PREFIX in /*) ;; *) die "--prefix must be absolute" ;; esac

SRC=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
BIN=$DESTDIR$PREFIX/sbin
LIB=$DESTDIR$PREFIX/lib/pve-patchpilot
ETC=$DESTDIR/etc/pve-patchpilot
UNITS=$DESTDIR/etc/systemd/system
STATE=$DESTDIR/var/lib/pve-patchpilot
TIMERS="pve-patchpilot-guests.timer pve-patchpilot-guests-stopped.timer pve-patchpilot-host.timer"
# a Backup Server / Mail Gateway host has no guests: the host routine only
if ! command -v pveversion >/dev/null 2>&1 && { command -v proxmox-backup-manager >/dev/null 2>&1 || command -v pmgversion >/dev/null 2>&1; }; then
    TIMERS="pve-patchpilot-host.timer"
fi
LIVE=0; [ -z "$DESTDIR" ] && LIVE=1

if [ "$LIVE" = 1 ]; then
    [ "$(id -u)" = 0 ] || die "run as root (or use --destdir to stage)"
    command -v pveversion >/dev/null || command -v proxmox-backup-manager >/dev/null || command -v pmgversion >/dev/null || [ "$FORCE" = 1 ] ||
        die "not a Proxmox VE, Backup Server or Mail Gateway host (--force to install anyway)"
fi
sysd() { if [ "$LIVE" = 1 ]; then systemctl "$@"; else echo "  (skipped: systemctl $*)"; fi; }

if [ "$ACTION" = uninstall ]; then
    echo "Removing pve-patchpilot from $PREFIX"
    # shellcheck disable=SC2086
    sysd disable --now $TIMERS 2>/dev/null || true
    sysd stop pve-patchpilot-second-check.timer 2>/dev/null || true
    sysd disable pve-patchpilot-postboot.service 2>/dev/null || true
    sysd disable --now pve-patchpilot-listen.service 2>/dev/null || true
    rm -f "$UNITS"/pve-patchpilot-*.service "$UNITS"/pve-patchpilot-*.timer
    sysd daemon-reload
    rm -f "$BIN/pve-patchpilot"
    rm -rf "$LIB"
    if [ "$PURGE" = 1 ]; then
        rm -rf "$ETC" "$STATE"
        rm -f "$DESTDIR"/etc/pve/notification-templates/default/pve-patchpilot-*.txt.hbs
        echo "Purged config ($ETC), state ($STATE) and PVE notification templates."
    else
        echo "Kept config ($ETC) and state ($STATE); --purge removes them."
    fi
    echo "Snapshots/backups made by pve-patchpilot are left alone (pct listsnapshot <id>)."
    exit 0
fi

echo "Installing pve-patchpilot $(sed -n 's/^PP_VERSION=//p' "$SRC/bin/pve-patchpilot") to $DESTDIR$PREFIX"
install -d -m 755 "$BIN" "$LIB" "$UNITS"
install -m 755 "$SRC/bin/pve-patchpilot" "$BIN/pve-patchpilot"
install -m 755 "$SRC"/lib/pve-patchpilot/*.sh "$LIB/"
install -m 644 "$SRC"/lib/pve-patchpilot/*.py "$LIB/"
install -d -m 755 "$LIB/recipes"; install -m 644 "$SRC"/lib/pve-patchpilot/recipes/*.conf "$LIB/recipes/"
chmod 644 "$LIB/common.sh"   # sourced, not run

install -d -m 755 "$ETC" "$ETC/guests.d"
install -m 644 "$SRC/etc/pve-patchpilot.conf.example" "$ETC/pve-patchpilot.conf.example"
install -m 644 "$SRC/etc/guests.d/example.conf" "$ETC/guests.d/example.conf.sample"
if [ -e "$ETC/pve-patchpilot.conf" ]; then
    echo "  kept existing $ETC/pve-patchpilot.conf (compare with pve-patchpilot.conf.example for new settings)"
else
    install -m 600 "$SRC/etc/pve-patchpilot.conf.example" "$ETC/pve-patchpilot.conf"   # 600: may hold tokens
    echo "  wrote $ETC/pve-patchpilot.conf"
fi
install -d -m 700 "$STATE"

for f in "$SRC"/systemd/*; do
    sed "s|/usr/local/sbin/pve-patchpilot|$PREFIX/sbin/pve-patchpilot|" "$f" >"$UNITS/$(basename "$f")"
    chmod 644 "$UNITS/$(basename "$f")"
done
sysd daemon-reload
sysd enable pve-patchpilot-postboot.service   # only acts after a reboot pve-patchpilot itself scheduled
sysd try-restart pve-patchpilot-listen.service 2>/dev/null || true   # an upgrade: if the listener runs, with the new version
if [ "$ENABLE" = 1 ]; then
    # shellcheck disable=SC2086
    sysd enable --now $TIMERS
elif [ "$LIVE" = 1 ] && systemctl is-active --quiet pve-patchpilot-guests.timer; then
    systemctl start pve-patchpilot-second-check.timer || true   # an upgrade: from the next boot on the nightly timer starts it
fi

cat <<EOF

Done. Next steps:
  1. Edit $ETC/pve-patchpilot.conf (notifications: NTFY_URL, WEBHOOK_URL, or PVE's own system by default).
  2. Optional: draft per-guest configs:   pve-patchpilot discover --write   (then review $ETC/guests.d/)
  3. Look before you leap:                pve-patchpilot guests --dry-run ; pve-patchpilot host --dry-run
EOF
[ "$ENABLE" = 1 ] || echo "  4. Enable the timers:                  systemctl enable --now $TIMERS"
echo "  Tap-to-approve buttons (optional, docs/operations.md): set NTFY_COMMAND_TOPIC + NTFY_BUTTON_TOKEN, then"
echo "                                        systemctl enable --now pve-patchpilot-listen.service"
echo "Uninstall: $SRC/install.sh --uninstall [--purge]"
