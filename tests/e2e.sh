#!/bin/bash
# tests/e2e.sh -- end-to-end tests on a real Proxmox VE host, using throwaway containers only.
#
#   tests/e2e.sh [--keep] [--only debian,alma,alpine,vzdump] [--keep-templates]
#
# Creates containers (tagged patchpilot-e2e) from stock templates, runs the real pipeline from THIS checkout (not an
# installed copy) with a scratch config, state dir and lock, and notifications off, checks the results, then destroys
# everything it created: containers, their backups, the temporary dir storage, templates it downloaded (also on failure
# or Ctrl-C). Never touches an existing guest: it refuses to start if one of its IDs is taken.
#
#   debian : forced rollback (package set identical), evidence + kept failed state + Notes/tag status, an update that
#            silently stops a service and a port (caught only by the zero-config fingerprint), `inspect`, real update,
#            `rollback` command, retention, `status`
#   bisect : a local package whose new version quietly stops a service, among ~96 real Debian updates: the search
#            must find exactly it, hold it, apply all the others, quarantine it, and hold it on the next run too
#   sources: a package source that is gone doesn't stop the updates of the others; a package that can't be downloaded is
#            reported: nothing installed, no rollback, no restart, no search for a culprit; the next run installs it
#   first  : test guests first: the test guest is updated first, the other one gets only security updates and what the
#            test guest doesn't have; a service of the test guest that stops keeps the rest waiting, days later it goes
#            in (rehearsed); --no-wait, quarantine add; the same with dnf and real updates
#   rehearse: REHEARSE=1: an update whose package hook quietly stops a service must fail on the offline clone and
#            leave the real guest untouched; without the hook the rehearsal passes and the real guest is updated
#   release: Debian 12 -> 13 via `release-upgrade`: a rehearsal that breaks a service leaves the guest on 12; a
#            passing --rehearse-only changes nothing; the real upgrade ends on 13 with the service running
#   second : `second-check` after an update: all fine -> no message; then a service that crashes over and over, one that is
#            gone, memory and disk filling up -> one message with all four and the way back, nothing changed; `rollback`
#            clears it; a guest that went down by itself is reported, one that someone stopped is not
#   alma   : stopped-guest flow (start, update, stop), dnf forced rollback
#   alpine : apk + OpenRC: forced rollback, real update
#   vm     : QEMU VM (Debian cloud image, guest agent via cloud-init): forced rollback, real update, `rollback`,
#            stopped-VM flow, agent down -> skipped
#   vzdump : guest on a storage without snapshots: vzdump fallback, no auto-rollback (restore command reported),
#            `rollback` restores the backup
#   drill  : restore drills from a vzdump backup: PASS (copy removed), --keep (offline + inert), a service only the
#            live guest has -> PARTIAL, a damaged backup -> FAIL; `backups` lists it
#   docker : Docker image preflight with a private registry in the guest: a new image without the program its
#            healthcheck runs is held (the other service is updated); accepted -> unhealthy -> rolled back; fixed -> updated
#   hooks  : PRE_UPDATE/POST_UPDATE: a failing first command -> not updated; a dump and a stopped service survive a forced
#            rollback (dump there, service on), a real update and `rollback`
#   qcow2  : VM with a qcow2 disk on file storage (E2E_FILE_STORAGES, default `dir` = a temporary dir storage; e.g.
#            "dir nfs1" for an NFS or CIFS storage too): PVE (qcow2-internal) snapshot, forced rollback, real update, `rollback`
#   podman : Podman (rootful, podman.socket, docker-compose as the compose provider) in a Debian container with a
#            private registry: discover asks for podman-restart.service; a new image is pulled and started; an image
#            that exits at start is rolled back and the app (restart: always) is back after the rollback
#   pbs    : backup gate against a Proxmox Backup Server (E2E_PBS_STORAGE, a PBS storage; skipped without; the parts
#            that damage a backup need that PBS on this host): no backup -> skipped; a backup -> updated; with
#            BACKUP_GATE_VERIFIED=1 an unverified one -> skipped, verified -> updated; a damaged chunk -> verification
#            fails -> skipped, and `backups` warns
#   quadlet: Podman's own updater (APPS podman-auto) for a rootful and a rootless (lingering user) Quadlet container
#            with AutoUpdate=registry, images from a private registry in the guest: discover suggests podman-auto; the
#            dry run lists both; a new image updates both; an image that exits at start is rolled back (both on the
#            previous image, running)
#   vendor : vendor repo packages stay on their major (newest same-major version installed, the major held with a notice,
#            pin gone afterwards, PKG_ALLOW_MAJOR lets it through, stopped-guest flow); a service whose binary the update
#            replaced is restarted (RESTART_OUTDATED)
#   scripts: community-scripts apps with a stand-in for GitHub and the scripts (no real app): a script that installs
#            nothing (an older OS than it wants, a version held back, the script is gone) is no failed update and the OS
#            updates stay; one that works updates the app; one that breaks off is rolled back; HELPER_SOURCE=upstream; a
#            breaking change the project announced holds the update until it is approved and the scripts have it
#   immich, pihole, helper: the app updaters against the real apps (Immich; Pi-hole; Gotify through its community-scripts
#            updater), NOT in the default list: they use today's upstream releases. From the release before, with data in
#            it: an update that fails after it ran is rolled back with the data intact, then the update goes through;
#            Immich: an unreachable registry changes nothing; Pi-hole: a failed `pihole -up` (exit code 0) is noticed
#
# The VM scenario downloads the Debian 13 genericcloud image (~400 MB, SHA512-checked against cloud.debian.org) to
# E2E_IMAGE_DIR (/var/lib/vz/pp-e2e-img) and removes it afterwards unless --keep-templates.
# Needs root on a single PVE node, a snapshot-capable storage (E2E_STORAGE), outbound internet for the guests' package
# mirrors, ~6 GB free. Takes ~15-20 minutes. Environment: E2E_STORAGE (local-lvm), E2E_TMPL_STORAGE (local),
# E2E_BACKUP_STORAGE (local), E2E_BRIDGE (vmbr0), E2E_BASE_ID (9901), E2E_EXTRA_TAGS (more PVE tags for the containers,
# e.g. to keep another updater away from them).
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later

REPO=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
STORAGE=${E2E_STORAGE:-local-lvm}
STYPE=$(pvesm status --storage "$STORAGE" 2>/dev/null | awk 'NR == 2 {print $2}')   # KEEP_FAILED keeps a state on lvmthin only
TSTORE=${E2E_TMPL_STORAGE:-local}
BSTORE=${E2E_BACKUP_STORAGE:-local}
BRIDGE=${E2E_BRIDGE:-vmbr0}
BASE=${E2E_BASE_ID:-9901}
EXTRA_TAGS=${E2E_EXTRA_TAGS:-}
DIRSTORE=pp-e2e-dir
DIRPATH=/var/lib/vz/pp-e2e
IMGDIR=${E2E_IMAGE_DIR:-/var/lib/vz/pp-e2e-img}
IMGURL=${E2E_VM_IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/latest}
IMGNAME=debian-13-genericcloud-amd64.qcow2
NOTES="pve-patchpilot "
KEEP=0 KEEP_TMPL=0 ONLY="debian,hooks,bisect,sources,first,rehearse,release,second,alma,alpine,vm,vzdump,docker,drill,vendor,qcow2,podman,quadlet,pbs,scripts"
PBSTORE=${E2E_PBS_STORAGE:-}
while [ $# -gt 0 ]; do
    case $1 in
        --keep) KEEP=1 ;;
        --keep-templates) KEEP_TMPL=1 ;;
        --only) ONLY=${2:?--only needs a list}; shift ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 64 ;;
    esac
    shift
done

pass=0; fail=0; CREATED=(); STORE_ADDED=0 IMG_DOWNLOADED=0
say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
ok()   { if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '   ok   %s\n' "$1"
         else fail=$((fail + 1)); BAD+=" $NOW"; printf '   FAIL %s\n        expected: %s\n        actual:   %s\n' "$1" "$2" "$3"; fi; }
okm()  { if [[ $3 =~ $2 ]]; then pass=$((pass + 1)); printf '   ok   %s\n' "$1"
         else fail=$((fail + 1)); BAD+=" $NOW"; printf '   FAIL %s\n        expected to match: %s\n        actual: %s\n' "$1" "$2" "$3"; fi; }
NOW="" RAN="" BAD="" FINISHED=0   # the scenario running now, those started, those with a failed check, all done?
want() { [[ ",$ONLY," == *",$1,"* ]] || return 1; NOW=$1 RAN+=" $1"; }
to_run_again() { # -> the scenarios that failed, broke off or did not get their turn, comma-separated
    local s out=""
    for s in ${ONLY//,/ }; do
        [[ " $BAD " == *" $s "* || " $RAN " != *" $s "* ]] || { [ "$FINISHED" = 0 ] && [ "$s" = "$NOW" ]; } || continue
        out+=",$s"
    done; echo "${out#,}"
}

[ "$(id -u)" = 0 ] || { echo "run as root on a PVE node" >&2; exit 1; }
# one run at a time: two runs would share guest IDs, storage and templates and break each other
exec 8>/run/pve-patchpilot-e2e.lock
flock -n 8 || { echo "another tests/e2e.sh run is active (lock /run/pve-patchpilot-e2e.lock); refusing" >&2; exit 1; }
W=$(mktemp -d /tmp/pp-e2e.XXXXXX)   # only after the lock: a refused run leaves nothing behind
command -v pct >/dev/null && command -v pveam >/dev/null || { echo "pct/pveam not found: not a PVE node" >&2; exit 1; }

cleanup() {
    local id v
    say "cleanup"
    [ -z "$(to_run_again)" ] || info "to run again: $(to_run_again)"
    [ -n "${GHPID:-}" ] && kill "$GHPID" 2>/dev/null
    [ -n "${NTFYPID:-}" ] && kill "$NTFYPID" 2>/dev/null
    if [ "$KEEP" = 1 ]; then info "--keep: leaving guests ${CREATED[*]:-none}, storage $DIRSTORE, $W"; return; fi
    for id in "${CREATED[@]}"; do
        if pct config "$id" 2>/dev/null | grep -E '^tags:.*patchpilot-(e2e|inspect)' >/dev/null; then
            pct unlock "$id" 2>/dev/null; pct stop "$id" >/dev/null 2>&1; pct destroy "$id" --purge >/dev/null 2>&1 &&
                info "destroyed CT $id"
        elif qm config "$id" 2>/dev/null | grep -E '^tags:.*patchpilot-(e2e|rehearsal)' >/dev/null; then
            qm unlock "$id" 2>/dev/null; qm stop "$id" >/dev/null 2>&1
            qm destroy "$id" --purge --destroy-unreferenced-disks 1 >/dev/null 2>&1 && info "destroyed VM $id"
        fi
        for v in $(pvesh get "/nodes/$(hostname)/storage/$BSTORE/content" --content backup --vmid "$id" --output-format json 2>/dev/null |
                   python3 -I -c 'import json,sys
for x in json.load(sys.stdin):
    if str(x.get("notes","")).startswith(sys.argv[1]): print(x["volid"])' "$NOTES"); do
            pvesm free "$v" >/dev/null && info "deleted backup $v"
        done
        [ -n "$PBSTORE" ] && for v in $(pvesh get "/nodes/$(hostname)/storage/$PBSTORE/content" --content backup --vmid "$id" --output-format json 2>/dev/null |
                   python3 -I -c 'import json,sys
for x in json.load(sys.stdin): print(x["volid"])'); do   # every backup there of a guest this run created
            pvesm free "$v" >/dev/null && info "deleted backup $v"
        done
    done
    if [ "$STORE_ADDED" = 1 ]; then pvesm remove "$DIRSTORE" && rm -rf "$DIRPATH" && info "removed storage $DIRSTORE"; fi
    if [ "$IMG_DOWNLOADED" = 1 ] && [ "$KEEP_TMPL" = 0 ]; then rm -rf "$IMGDIR" && info "removed image dir $IMGDIR"; fi
    if [ "$KEEP_TMPL" = 0 ] && [ -s "$W/downloaded" ]; then
        while read -r v; do pveam remove "$v" >/dev/null && info "removed template $v"; done <"$W/downloaded"
    fi
    # E2E_LOG_DIR: keep the full log of every pve-patchpilot run when a check failed (the nested tests collect them)
    if [ -n "${E2E_LOG_DIR:-}" ] && [ "${fail:-0}" -gt 0 ]; then mkdir -p "$E2E_LOG_DIR" && cp "$W"/*.log "$E2E_LOG_DIR"/ 2>/dev/null; fi
    rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---- the code under test, isolated from any installed copy ----
mkdir -p "$W/conf/guests.d" "$W/state" "$W/ntfy"
# notifications go to a stand-in ntfy on 127.0.0.1 (never a real server): it keeps each message and attachment in
# $W/ntfy, and the debian scenario checks what a failed update sends
cat >"$W/ntfymock.py" <<'PY'
import http.server, json, os, sys, urllib.parse
D, n = sys.argv[1], [0]
class H(http.server.BaseHTTPRequestHandler):
    def save(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        u = urllib.parse.urlsplit(self.path); q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
        n[0] += 1; base = os.path.join(D, "%04d" % n[0])
        meta = {"title": q.get("title") or self.headers.get("Title", ""), "priority": q.get("priority") or self.headers.get("Priority", ""),
                "filename": q.get("filename", ""), "message": q["message"] if "filename" in q else body.decode("utf-8", "replace")}
        if "filename" in q: open(base + ".att", "wb").write(body)
        json.dump(meta, open(base + ".json", "w"))
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"id":"e2e"}')
    do_POST = do_PUT = save
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(D, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
python3 -I "$W/ntfymock.py" "$W/ntfy" >/dev/null 2>&1 & NTFYPID=$!
for _ in $(seq 1 40); do [ -s "$W/ntfy/port" ] && break; sleep 0.25; done
NTFYPORT=$(cat "$W/ntfy/port" 2>/dev/null)
ntfy_att() { find "$W/ntfy" -name '*.att' | sort | tail -n 1; }   # the newest attachment the stand-in got
ntfy_meta() { python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); print("|".join([m["priority"], m["title"], m["filename"]]))' "${1%.att}.json"; }
cat >"$W/conf/pve-patchpilot.conf" <<EOF
NOTIFY_BACKENDS=$([ -n "$NTFYPORT" ] && echo ntfy || echo none)
NTFY_URL=http://127.0.0.1:${NTFYPORT:-9}/pp-e2e
KEEP_SNAPSHOTS=2
VZDUMP_STORAGE=$BSTORE
HEALTH_TIMEOUT=60
RETRY_WAIT=10
# the older scenarios use local test repos whose versions jump majors, and they check what a health check sees right
# after an update: the vendor scenario turns these two on for its own guest
VENDOR_MAJOR_GUARD=0
RESTART_OUTDATED=off
SECOND_CHECK=1
# the radar asks api.osv.dev, GitHub and endoflife.date: off here (reproducible, offline-safe); the vendor scenario
# checks its in-guest parts directly
SECURITY_RADAR=0
EOL_RADAR=0
CVE_LOOKUP=off
EOF
pp() { PP_CONF_DIR=$W/conf PP_STATE_DIR=$W/state PP_LOCK=$W/lock "$REPO/bin/pve-patchpilot" "$@" 8>&-; }
N=0
run() { # ID ARGS... -> runs `pp guests --guest ID ARGS`, sets RES (the RESULT line) and LOGF
    N=$((N + 1)); LOGF=$W/run$N.log
    pp guests --guest "$@" >"$LOGF" 2>&1
    RES=$(grep -o 'RESULT .*' "$LOGF" | tail -n 1)
    info "${RES:-no RESULT line (see $LOGF)}"
}
field() { grep -oE "(^| )$2=(\"[^\"]*\"|[^ ]*)" <<<"$1" | head -n 1 | sed -E "s/^ ?$2=//; s/^\"//; s/\"\$//"; }
status_of() { pct status "$1" 2>/dev/null | awk '{print $2}'; }
notes() { pvesh get "/nodes/$(hostname)/lxc/$1/config" --output-format json | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("description",""))'; }
pkgsum() { pct exec "$1" -- sh -c 'if command -v dpkg-query >/dev/null; then dpkg-query -W -f "\${Package} \${Version}\n"
    elif command -v rpm >/dev/null; then rpm -qa; else apk info -v 2>/dev/null; fi | sort | md5sum' | cut -c1-12; }
snaps() { pct listsnapshot "$1" 2>/dev/null | grep -oE 'patchpilot-[0-9]{8}-[0-9]{4}(-[0-9]+)?' | sort -u | wc -l; }

template() { # PATTERN -> volid of a local template matching PATTERN (oldest = most pending updates), downloading the newest
    local v name
    v=$(pveam list "$TSTORE" 2>/dev/null | awk 'NR>1{print $1}' | grep -E "/$1" | sort | head -n 1)
    if [ -z "$v" ]; then
        name=$(pveam available --section system | awk '{print $2}' | grep -E "^$1" | grep amd64 | sort -V | tail -n 1)
        [ -n "$name" ] || { echo "no template matching $1" >&2; return 1; }
        info "downloading $name" >&2                # stdout is the return value
        pveam download "$TSTORE" "$name" >/dev/null || return 1
        v="$TSTORE:vztmpl/$name"; echo "$v" >>"$W/downloaded"   # runs in $(...): an array would not survive
    fi
    echo "$v"
}
mkct() { # ID TEMPLATE-PATTERN HOSTNAME [STORAGE] [SIZE-GB] -> created + started, network up
    local id=$1 tmpl st=${4:-$STORAGE} size=${5:-4}
    pct config "$id" >/dev/null 2>&1 && { echo "CT $id already exists; refusing (E2E_BASE_ID)" >&2; exit 1; }
    tmpl=$(template "$2") || exit 1
    info "CT $id: $tmpl on $st"
    pct create "$id" "$tmpl" --hostname "$3" --rootfs "$st:$size" --memory 1024 --cores 2 --unprivileged 1 \
        --features nesting=1 --net0 "name=eth0,bridge=$BRIDGE,ip=dhcp" --tags "patchpilot-e2e${EXTRA_TAGS:+;$EXTRA_TAGS}" >/dev/null 2>&1 ||
        { echo "pct create $id failed" >&2; exit 1; }
    CREATED+=("$id")
    pct start "$id" || exit 1
    for _ in $(seq 1 30); do
        pct exec "$id" -- sh -c 'ip -4 route | grep -q default' 2>/dev/null && break; sleep 2
    done
    # a persistent journal: an update that needs a reboot must not take the evidence (what happened before it) along
    pct exec "$id" -- sh -c 'command -v journalctl >/dev/null || exit 0; mkdir -p /var/log/journal
        systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1; systemctl restart systemd-journald' 2>/dev/null
    sleep 3
}

ensure_dirstore() { # temporary dir storage: no snapshots (vzdump scenario) + snippets (VM cloud-init)
    [ "$STORE_ADDED" = 1 ] && return 0
    if pvesm status --storage "$DIRSTORE" >/dev/null 2>&1; then echo "storage $DIRSTORE already exists; refusing" >&2; exit 1; fi
    mkdir -p "$DIRPATH" && pvesm add dir "$DIRSTORE" --path "$DIRPATH" --content rootdir,images,snippets >/dev/null &&
        STORE_ADDED=1 || { echo "could not add storage $DIRSTORE" >&2; exit 1; }
}
vmx() { # ID SCRIPT -> stdout of `sh -c SCRIPT` in the VM via the guest agent
    qm guest exec "$1" --timeout 120 -- sh -c "$2" 2>/dev/null |
        python3 -I -c 'import json,sys
try: print(json.load(sys.stdin).get("out-data",""), end="")
except Exception: pass'
}
vm_pkgsum() { vmx "$1" 'dpkg-query -W -f "\${Package} \${Version}\n" | sort | md5sum' | cut -c1-12; }
agent_up() { qm agent "$1" ping >/dev/null 2>&1; }
wait_agent() { local _; for _ in $(seq 1 ${2:-90}); do agent_up "$1" && return 0; sleep 5; done; return 1; }
vm_image() { # -> path of a verified Debian cloud image (downloaded if needed)
    local sums
    mkdir -p "$IMGDIR"
    sums=$(curl -fsSL "$IMGURL/SHA512SUMS") || { echo "cannot fetch $IMGURL/SHA512SUMS" >&2; return 1; }
    if ! (cd "$IMGDIR" && grep " $IMGNAME\$" <<<"$sums" | sha512sum -c --quiet >/dev/null 2>&1); then
        info "downloading $IMGNAME" >&2
        curl -fsSL -o "$IMGDIR/$IMGNAME" "$IMGURL/$IMGNAME" || return 1
        (cd "$IMGDIR" && grep " $IMGNAME\$" <<<"$sums" | sha512sum -c --quiet) || { echo "SHA512 mismatch for $IMGNAME" >&2; return 1; }
    fi
    echo "$IMGDIR/$IMGNAME"
}

# ==================================================================================================================
if want debian; then
    D=$BASE
    say "debian: CT $D"
    mkct "$D" 'debian-13-standard' pp-e2e-debian
    echo 'BISECT=0   # this scenario tests the health check; the bisect scenario tests the search' >"$W/conf/guests.d/$D.conf"
    echo 'GUEST_DISK_WARN_PCT=1   # every filesystem counts as full: the disk notice must appear' >>"$W/conf/guests.d/$D.conf"
    pct set "$D" --description "my own notes about this guest"
    # a unit that had failed before the update: not the update's fault (no rollback), but it gets a notice
    pct exec "$D" -- sh -c 'printf "[Service]\nExecStart=/bin/false\n" >/etc/systemd/system/pp-e2e-broken.service
        systemctl daemon-reload; systemctl start pp-e2e-broken.service >/dev/null 2>&1; true'
    pre=$(pkgsum "$D")
    run "$D" --simulate-health-failure
    ok  "notice: unit failed before the update"   "1" "$(grep -c "NOTICE CT$D pp-e2e-debian: pp-e2e-broken.service has failed" "$LOGF")"
    okm "notice: disk / over GUEST_DISK_WARN_PCT"  "NOTICE CT$D pp-e2e-debian: disk / is [0-9]+% full" "$(grep 'disk / is' "$LOGF")"
    ok  "disk state for doctor"                   "/" "$(cut -f1 "$W/state/disk-CT$D.tsv" 2>/dev/null | head -n 1)"
    ok  "forced failure -> rolled-back"           "rolled-back" "$(field "$RES" status)"
    ok  "package set identical after rollback"    "$pre" "$(pkgsum "$D")"
    ok  "still running after rollback"            "running" "$(status_of "$D")"
    ev=$(field "$RES" evidence)
    ok  "evidence bundle written"                 "yes" "$([ -s "$ev/summary.txt" ] && [ -s "$ev/guest.txt" ] && echo yes)"
    if [ "$STYPE" = lvmthin ]; then
        okm "failed state kept as a snapshot"     "^patchpilot-failed-" "$(field "$RES" failstate)"
        ok  "failed-state snapshot exists"        "1" "$(pct listsnapshot "$D" | grep -c "$(field "$RES" failstate)")"
    else
        ok  "no failed state kept ($STYPE: rollback needs the newest snapshot)" "" "$(field "$RES" failstate)"
    fi
    ok  "tag patchpilot-failed set"               "1" "$(pct config "$D" | grep -c '^tags:.*patchpilot-failed')"
    okm "Notes: own text kept, status block added" "^my own notes about this guest.*pve-patchpilot.*rolled back" "$(notes "$D" | tr '\n' ' ')"
    att=$(ntfy_att)
    okm "notification: high, ROLLED BACK, details.txt attached" '^high\|.*1 ROLLED BACK.*\|details\.txt$' "$([ -n "$att" ] && ntfy_meta "$att")"
    ok  "details: the reason, the journal, what the update changed" "yes" "$(head -n 1 "$att" 2>/dev/null | grep -q "^==== CT$D pp-e2e-debian -- update failed" &&
        grep -q '^reason: health: simulated failure' "$att" && grep -q '^--- journal' "$att" && grep -q '^--- packages the update changed' "$att" && echo yes)"

    say "debian: an update that quietly stops a service and a port (no failed unit)"
    pct exec "$D" -- sh -c 'cat >/etc/systemd/system/pp-e2e-sleep.service <<U
[Unit]
Description=pp e2e long-running service
[Service]
ExecStart=/bin/sleep infinity
[Install]
WantedBy=multi-user.target
U
cat >/etc/systemd/system/pp-e2e.socket <<U
[Socket]
ListenStream=127.0.0.1:8088
[Install]
WantedBy=sockets.target
U
printf "[Service]\nExecStart=/bin/true\n" >/etc/systemd/system/pp-e2e.service
printf "[Socket]\nListenStream=127.0.0.1:8089\n[Install]\nWantedBy=sockets.target\n" >/etc/systemd/system/pp-e2e-moved.socket
printf "[Service]\nExecStart=/bin/true\n" >/etc/systemd/system/pp-e2e-moved.service
systemctl daemon-reload && systemctl enable --now pp-e2e-sleep.service pp-e2e.socket >/dev/null 2>&1
echo "DPkg::Post-Invoke {\"systemctl disable --now pp-e2e-sleep.service pp-e2e.socket || true; systemctl enable --now pp-e2e-moved.socket || true\";};" >/etc/apt/apt.conf.d/99pp-e2e'
    ok  "test service + socket active"            "active active" "$(pct exec "$D" -- systemctl is-active pp-e2e-sleep.service pp-e2e.socket | paste -sd' ')"
    # an app that logs a secret while the update runs: the attached details must not carry it
    pct exec "$D" -- sh -c 'echo "DPkg::Post-Invoke {\"logger -p user.warning pp-e2e connect password=e2e-hunter2-secret || true\";};" >/etc/apt/apt.conf.d/98pp-e2e-log'
    run "$D"
    ok  "fingerprint caught it -> rolled-back"    "rolled-back" "$(field "$RES" status)"
    okm "reason names the lost port"              "port 8088 \([^)]*\) no longer listening" "$(field "$RES" reason)"
    okm "reason names the stopped service"        "service pp-e2e-sleep.service no longer running" "$(field "$RES" reason)"
    ok  "service back after rollback"             "active" "$(pct exec "$D" -- systemctl is-active pp-e2e-sleep.service)"
    ok  "only KEEP_FAILED=1 failed-state snapshot" "$([ "$STYPE" = lvmthin ] && echo 1 || echo 0)" "$(pct listsnapshot "$D" | grep -c 'patchpilot-failed-')"
    ev=$(field "$RES" evidence)
    ok  "evidence: summary lists what was lost"   "yes" "$(grep -q 'port 8088' "$ev/summary.txt" && echo yes)"
    okm "reason names what is new (moved port)"   "new: port 8089" "$(field "$RES" reason)"
    ok  "evidence: summary lists what is new"     "yes" "$(grep -A3 '^new since the update' "$ev/summary.txt" | grep 'port 8089' >/dev/null && echo yes)"
    ok  "evidence: guest journal since the update" "yes" "$(grep -A200 -E '^--- journal (since the update began|from the update until)' "$ev/guest.txt" | grep 'pp-e2e-sleep' >/dev/null && echo yes)"
    okm "evidence: package diff recorded"         '^[-+]' "$(head -n 1 "$ev/packages.diff" 2>/dev/null)"
    att=$(ntfy_att)
    ok  "details: what was lost; the logged secret masked" "yes|0" "$(grep -q 'port 8088' "$att" && grep -q 'password=<masked:' "$att" && echo yes)|$(grep -c 'e2e-hunter2-secret' "$att")"
    pct exec "$D" -- rm -f /etc/apt/apt.conf.d/98pp-e2e-log
    out=$(pp inspect "$D" --yes 2>&1); rc=$?
    if [ "$STYPE" != lvmthin ]; then
        ok  "inspect: nothing kept on $STYPE, says so" "1|1" "$([ "$rc" != 0 ] && echo 1)|$(grep -c 'kept when an update fails on LVM-thin' <<<"$out")"
    else
    ok  "inspect rc 0"                            "0" "$rc"
    newid=$(sed -nE 's/^Done\. CT([0-9]+) .*/\1/p' <<<"$out"); [ -n "$newid" ] && CREATED+=("$newid")
    okm "inspect created a copy"                  '^[0-9]+$' "$newid"
    if [ -n "$newid" ]; then
        ok  "copy has no network"                 "0" "$(pct config "$newid" | grep -c '^net[0-9]')"
        okm "copy tagged inspect + exclude"       "patchpilot-exclude;patchpilot-inspect" "$(pct config "$newid" | grep '^tags:')"   # PVE sorts tags
        pct start "$newid" >/dev/null 2>&1; sleep 3
        ok  "copy holds the broken state (hook present)" "yes" "$(pct exec "$newid" -- sh -c 'test -e /etc/apt/apt.conf.d/99pp-e2e && echo yes')"
        okm "copy holds the updated packages"     '^.' "$( [ "$(pkgsum "$newid")" != "$pre" ] && echo yes)"
        pct stop "$newid" >/dev/null 2>&1
    fi
    fi
    pct exec "$D" -- rm -f /etc/apt/apt.conf.d/99pp-e2e
    run "$D"
    okm "real update -> updated|ok"               '^(updated|ok)$' "$(field "$RES" status)"
    [ "$(field "$RES" status)" = updated ] && okm "packages changed" '^.' "$( [ "$(pkgsum "$D")" != "$pre" ] && echo yes)"
    ok  "running after update"                    "running" "$(status_of "$D")"
    ok  "tag patchpilot-failed cleared"           "0" "$(pct config "$D" | grep -c '^tags:.*patchpilot-failed')"
    okm "Notes: updated, own text still first"    "^my own notes about this guest.*pve-patchpilot.* updated" "$(notes "$D" | tr '\n' ' ')"
    ok  "Notes: exactly one status block"         "1" "$(notes "$D" | grep -c 'pve-patchpilot:begin')"
    pct exec "$D" -- sh -c 'echo after-update > /root/e2e-marker'
    pp rollback "$D" --yes >"$W/rollback.log" 2>&1; rc=$?
    ok  "rollback command rc 0"                    "0" "$rc"
    ok  "rollback restored the pre-update packages" "$pre" "$(pkgsum "$D")"
    ok  "marker written after the snapshot is gone" "" "$(pct exec "$D" -- cat /root/e2e-marker 2>/dev/null)"
    ok  "running after rollback"                   "running" "$(status_of "$D")"
    run "$D"; run "$D"
    ok  "retention: at most KEEP_SNAPSHOTS=2"      "2" "$(snaps "$D")"
    if [ "$STYPE" = zfspool ]; then   # ZFS rolls back to the newest snapshot only: an older one is explained, not tried
        old=$(pvesh get "/nodes/$(hostname)/lxc/$D/snapshot" --output-format json | python3 -I -c 'import json,sys
s=sorted((x for x in json.load(sys.stdin) if x.get("name","").startswith("patchpilot-")), key=lambda x: x.get("snaptime",0))
print(s[0]["name"] if s else "")')
        out=$(pp rollback "$D" "$old" --yes 2>&1); rc=$?
        ok  "ZFS: rollback to an older snapshot refused, says why" "1|1" "$rc|$(grep -c 'can only roll back to the newest snapshot' <<<"$out")"
        ok  "ZFS: the refusal changed nothing"     "2|running" "$(snaps "$D")|$(status_of "$D")"
    fi
    okm "status lists the guest"                   "CT$D +pp-e2e-debian +running" "$(pp status | grep "CT$D")"

    say "debian: a guest without its security repository"
    run "$D" --dry-run
    ok  "security repository present: no warning"  "|0" "$(field "$RES" secrepo)|$(grep -c 'has no security repository' "$LOGF")"
    pct exec "$D" -- sh -c 'mkdir /root/apt-keep && cp -a /etc/apt/sources.list* /root/apt-keep/ && rm -rf /etc/apt/sources.list /etc/apt/sources.list.d/* &&
        . /etc/os-release && echo "deb http://deb.debian.org/debian $VERSION_CODENAME main" >/etc/apt/sources.list'
    run "$D" --dry-run
    okm "no security repository: on the result line" "^no security repository for [a-z]+$" "$(field "$RES" secrepo)"
    okm "no security repository: notice with the line to add" "NOTICE CT$D pp-e2e-debian: apt has no security repository for .*deb http://security.debian.org/debian-security [a-z]+-security main" "$(grep 'has no security repository' "$LOGF")"
    pct exec "$D" -- sh -c 'rm -rf /etc/apt/sources.list /etc/apt/sources.list.d && cp -a /root/apt-keep/. /etc/apt/ && rm -rf /root/apt-keep'
    run "$D" --dry-run
    ok  "repository back: the warning is gone"     "" "$(field "$RES" secrepo)"
fi

if want hooks; then
    H=$((BASE + 23))
    say "hooks: CT $H (commands before and after an update)"
    mkct "$H" 'debian-13-standard' pp-e2e-hooks
    pct exec "$H" -- sh -c 'printf "[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n" >/etc/systemd/system/pp-e2e-app.service
        systemctl daemon-reload; systemctl enable --now pp-e2e-app.service >/dev/null 2>&1'
    hlog() { pct exec "$H" -- cat /root/hooks.log 2>/dev/null | paste -sd' '; }
    hconf() { printf "BISECT=0\nPRE_UPDATE='%s'\nPOST_UPDATE='systemctl enable --now pp-e2e-app.service && echo post >>/root/hooks.log'\n" "$1" >"$W/conf/guests.d/$H.conf"; }
    pre=$(pkgsum "$H")
    hconf 'echo pre >>/root/hooks.log; systemctl disable --now pp-e2e-app.service; false'
    run "$H" --dry-run
    ok  "dry run: named, not run"                  "1|" "$(grep -c 'would run in the guest: PRE_UPDATE POST_UPDATE' "$LOGF")|$(hlog)"
    run "$H"
    ok  "failing first command -> failed"          "failed" "$(field "$RES" status)"
    okm "reason says so"                           "PRE_UPDATE failed \(exit 1\); not updated" "$(field "$RES" reason)"
    ok  "nothing updated, no restore point made"   "$pre|0" "$(pkgsum "$H")|$(snaps "$H")"
    ok  "second command ran: the service is back"  "pre post|active" "$(hlog)|$(pct exec "$H" -- systemctl is-active pp-e2e-app.service)"
    pct exec "$H" -- rm -f /root/hooks.log
    # stopped AND disabled: only POST_UPDATE brings it back, not the boot after a rollback
    hconf 'echo pre >>/root/hooks.log; systemctl disable --now pp-e2e-app.service && date >/root/dump.sql'
    run "$H" --simulate-health-failure
    ok  "forced failure -> rolled-back"            "rolled-back" "$(field "$RES" status)"
    okm "healthy after the rollback"               "healthy after rollback" "$(field "$RES" detail)"
    ok  "packages back, the dump is still there"   "$pre|yes" "$(pkgsum "$H")|$(pct exec "$H" -- sh -c 'test -s /root/dump.sql && echo yes')"
    ok  "service on again after the rollback"      "pre post|active" "$(hlog)|$(pct exec "$H" -- systemctl is-active pp-e2e-app.service)"
    pct exec "$H" -- rm -f /root/hooks.log
    echo 'REHEARSE=1' >>"$W/conf/guests.d/$H.conf"   # the clone starts in the state the first command left behind
    run "$H"
    ok  "real update -> updated"                   "updated" "$(field "$RES" status)"
    case $STYPE in lvmthin|zfspool)
        ok "rehearsed first; second command in the clone too" "1|2" "$(grep -c 'rehearsal passed' "$LOGF")|$(grep -c 'POST_UPDATE: running' "$LOGF")" ;;
    esac
    ok  "first and second command once, service on" "pre post|active" "$(hlog)|$(pct exec "$H" -- systemctl is-active pp-e2e-app.service)"
    pp rollback "$H" --yes >"$W/hooks-rollback.log" 2>&1; rc=$?
    ok  "manual rollback: service on again"        "0|$pre|active" "$rc|$(pkgsum "$H")|$(pct exec "$H" -- systemctl is-active pp-e2e-app.service)"
    # update days: tomorrow only -> the nightly run (a dry run here: it is about all guests) leaves it alone, --guest doesn't
    echo "UPDATE_DAYS=$(LC_ALL=C TZ=UTC date -d "$(date +%F) +1 day" +%a)" >>"$W/conf/guests.d/$H.conf"
    pp guests --dry-run >"$W/hooks-days.log" 2>&1
    ok  "update days: not today"                   "1|0" "$(grep -c "^CT$H .*: not today, it is updated on" "$W/hooks-days.log")|$(grep -c "RESULT ct=$H " "$W/hooks-days.log")"
    ok  "update days: status shows them"           "1" "$(pp status | grep -c -- '-> updated on: ')"
    run "$H" --dry-run
    ok  "update days: by hand it is"               "dry-run" "$(field "$RES" status)"
    # someone's program from a shell, and an update that wants a restart: no reason to roll back
    pct exec "$H" -- sh -c 'setsid perl -MIO::Socket::INET -e "\$s = IO::Socket::INET->new(Listen => 5, LocalPort => 8099, ReuseAddr => 1) or die; sleep 9999" >/dev/null 2>&1 </dev/null &
        sleep 2; touch /var/run/reboot-required' 8>&-
    ok  "by hand: it listens"                      "1" "$(pct exec "$H" -- ss -Htln | grep -c ':8099 ')"
    hconf 'true'; run "$H"
    ok  "by hand: gone after the restart, not rolled back" "updated|0" "$(field "$RES" status)|$(pct exec "$H" -- ss -Htln | grep -c ':8099 ')"
    okm "by hand: said so"                         "CT$H .*the program on port 8099 \(perl\) had been started by hand" "$(cat "$LOGF")"
fi

if want bisect; then
    B=$((BASE + 5))
    say "bisect: CT $B (find the one bad update among ~98)"
    mkct "$B" 'debian-13-standard' pp-e2e-bisect
    pct exec "$B" -- bash -c '
set -e
cat >/etc/systemd/system/pp-e2e-sleep.service <<U
[Unit]
Description=pp e2e long-running service
[Service]
ExecStart=/bin/sleep infinity
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload; systemctl enable --now pp-e2e-sleep.service >/dev/null 2>&1
mk() { # name version [postinst]
    d=$(mktemp -d); mkdir -p "$d/DEBIAN"
    printf "Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: pve-patchpilot e2e test package\n" "$1" "$2" >"$d/DEBIAN/control"
    if [ -n "${3:-}" ]; then printf "#!/bin/sh\n%s\n" "$3" >"$d/DEBIAN/postinst"; chmod 755 "$d/DEBIAN/postinst"; fi
    dpkg-deb --build --root-owner-group "$d" "/root/$1_$2.deb" >/dev/null; rm -rf "$d"
}
mk pp-e2e-good 1.0; mk pp-e2e-bad 1.0
mk pp-e2e-good 2.0; mk pp-e2e-bad 2.0 "systemctl disable --now pp-e2e-sleep.service || true"
dpkg -i /root/pp-e2e-good_1.0.deb /root/pp-e2e-bad_1.0.deb >/dev/null
mkdir -p /opt/pp-repo; mv /root/pp-e2e-good_2.0.deb /root/pp-e2e-bad_2.0.deb /opt/pp-repo/
cd /opt/pp-repo
for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
echo "deb [trusted=yes] file:/opt/pp-repo ./" >/etc/apt/sources.list.d/pp-e2e.list'
    ok  "test service active"                      "active" "$(pct exec "$B" -- systemctl is-active pp-e2e-sleep.service)"
    run "$B"
    ok  "bisect: guest updated, not rolled back"   "updated" "$(field "$RES" status)"
    ok  "bisect: held exactly the bad package"     "pp-e2e-bad=2.0" "$(field "$RES" held)"
    okm "bisect: detail says what it found"        "bisect found pp-e2e-bad=2.0 in [0-9]+ rounds" "$(field "$RES" detail)"
    ok  "bad package stays on 1.0"                 "1.0" "$(pct exec "$B" -- dpkg-query -W -f '${Version}' pp-e2e-bad)"
    ok  "good package went to 2.0"                 "2.0" "$(pct exec "$B" -- dpkg-query -W -f '${Version}' pp-e2e-good)"
    ok  "everything else applied (only the bad one pending)" "pp-e2e-bad" "$(pct exec "$B" -- sh -c 'apt-get -s full-upgrade 2>/dev/null | awk "/^Inst /{print \$2}"' | paste -sd' ')"
    ok  "no hold left behind in apt"               "" "$(pct exec "$B" -- apt-mark showhold)"
    ok  "service still running"                    "active" "$(pct exec "$B" -- systemctl is-active pp-e2e-sleep.service)"
    ok  "no failed tag (the guest is fine)"        "0" "$(pct config "$B" | grep -c '^tags:.*patchpilot-failed')"
    okm "quarantine lists it"                      "pp-e2e-bad +2.0 +apt" "$(pp quarantine)"
    info "$(grep -E 'bisect' "$LOGF" | sed 's/^ *//' | tail -n 12 | sed 's/^/  | /' | paste -sd'\n')"
    run "$B"
    ok  "next run: held by quarantine, no bisect"  "ok|pp-e2e-bad=2.0|0" "$(field "$RES" status)|$(field "$RES" held)|$(grep -c 'bisect: ' "$LOGF")"
    ok  "next run: bad package still 1.0"          "1.0" "$(pct exec "$B" -- dpkg-query -W -f '${Version}' pp-e2e-bad)"
    pp quarantine release pp-e2e-bad >/dev/null
    ok  "quarantine release"                       "1" "$(pp quarantine | grep -c 'nothing quarantined')"
fi

if want sources; then
    G=$((BASE + 18))
    say "sources: CT $G (a package source that is gone; a package that can't be downloaded)"
    mkct "$G" 'debian-13-standard' pp-e2e-sources
    # only our own two sources, so that exactly one update is pending: /opt/pp-repo (good) and /opt/pp-gone (does not exist)
    pct exec "$G" -- bash -c '
set -e
mk() { # name version
    d=$(mktemp -d); mkdir -p "$d/DEBIAN"
    printf "Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: pve-patchpilot e2e test package\n" "$1" "$2" >"$d/DEBIAN/control"
    dpkg-deb --build --root-owner-group "$d" "/root/$1_$2.deb" >/dev/null; rm -rf "$d"
}
mk pp-e2e-good 1.0; mk pp-e2e-good 2.0; mk pp-e2e-good 3.0
dpkg -i /root/pp-e2e-good_1.0.deb >/dev/null
mkdir -p /opt/pp-repo /root/apt-off; mv /root/pp-e2e-good_2.0.deb /opt/pp-repo/
cat >/root/idx <<"X"
cd /opt/pp-repo; for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
X
sh /root/idx
for f in /etc/apt/sources.list /etc/apt/sources.list.d/*; do [ -e "$f" ] && mv "$f" /root/apt-off/; done
echo "deb [trusted=yes] file:/opt/pp-repo ./" >/etc/apt/sources.list.d/pp-e2e.list
echo "deb [trusted=yes] file:/opt/pp-gone ./" >/etc/apt/sources.list.d/pp-gone.list
touch /run/pp-e2e-same-boot'
    good() { pct exec "$G" -- dpkg-query -W -f '${Version}' pp-e2e-good; }
    same_boot() { pct exec "$G" -- sh -c '[ -e /run/pp-e2e-same-boot ] && echo yes || echo no'; }   # /run is empty after a restart
    ok  "apt-get update fails for the source that is gone" "100" "$(pct exec "$G" -- sh -c 'apt-get -qq update >/dev/null 2>&1; echo $?')"
    run "$G"
    ok  "gone source: the update from the other one is installed" "updated|2.0" "$(field "$RES" status)|$(good)"
    okm "gone source: said that updates may be missing"  "^updates may be missing: its package lists could not all be refreshed: " "$(field "$RES" os)"
    ok  "gone source: not rolled back, not restarted, no search for a culprit" "yes|0" "$(same_boot)|$(grep -cE 'bisect|ROLLBACK|rolling back' "$LOGF")"
    # the list has version 3.0, its file can't be fetched (a mirror in the middle of its update, a connection that broke off)
    pct exec "$G" -- sh -c 'rm /etc/apt/sources.list.d/pp-gone.list; mv /root/pp-e2e-good_3.0.deb /opt/pp-repo/; sh /root/idx; mv /opt/pp-repo/pp-e2e-good_3.0.deb /root/'
    run "$G"
    ok  "failed download: nothing installed, no failure" "ok|0|2.0" "$(field "$RES" status)|$(field "$RES" pkgs)|$(good)"
    okm "failed download: said, with the reason"   "^updates may be missing: 1 package.s. could not be downloaded, nothing was installed: Failed to fetch file:" "$(field "$RES" os)"
    ok  "failed download: not rolled back, not restarted, no search for a culprit" "yes|0" "$(same_boot)|$(grep -cE 'bisect|ROLLBACK|rolling back' "$LOGF")"
    ok  "failed download: no failed tag"           "0" "$(pct config "$G" | grep -c '^tags:.*patchpilot-failed')"
    okm "failed download: the Notes don't say up to date" "updates may be missing" "$(notes "$G" | tr '\n' ' ')"
    pct exec "$G" -- mv /root/pp-e2e-good_3.0.deb /opt/pp-repo/
    run "$G"
    ok  "the next run installs it"                 "updated|3.0|" "$(field "$RES" status)|$(good)|$(field "$RES" os)"
fi

if want first; then
    T=$((BASE + 19)) O=$((BASE + 20))
    say "first: CT $T (test guest) and CT $O (waits for it)"
    mkct "$T" 'debian-13-standard' pp-e2e-test
    mkct "$O" 'debian-13-standard' pp-e2e-other
    pct set "$T" --tags "$(pct config "$T" | sed -n 's/^tags: //p');patchpilot-test"
    # only our own sources in both: /opt/pp-repo, and /opt/pp-sec, whose Release file makes it a security archive
    for id in "$T" "$O"; do pct exec "$id" -- bash -c '
set -e
mk() { # name version [control line]
    d=$(mktemp -d); mkdir -p "$d/DEBIAN"
    printf "Package: %s\nVersion: %s\n%sArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: pve-patchpilot e2e test package\n" "$1" "$2" "${3:+$3
}" >"$d/DEBIAN/control"
    dpkg-deb --build --root-owner-group "$d" "/root/debs/$1_$2.deb" >/dev/null; rm -rf "$d"
}
mkdir -p /root/debs /root/apt-off /opt/pp-repo /opt/pp-sec
for v in 1.0 2.0 3.0 4.0; do mk pp-e2e-lib $v; done
mk pp-e2e-app 1.0 "Depends: pp-e2e-lib"; mk pp-e2e-app 2.0 "Depends: pp-e2e-lib (>= 2.0)"
for p in pp-e2e-own pp-e2e-sec; do mk $p 1.0; mk $p 2.0; done
cat >/root/idx <<"X"
for r in /opt/pp-repo /opt/pp-sec; do cd $r
    for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
done   # (in /opt/pp-sec now)
printf "Origin: pp\nLabel: pp\nSuite: stable-security\nDate: %s\nSHA256:\n %s %s Packages\n" "$(LC_ALL=C date -u "+%a, %d %b %Y %T UTC")" "$(sha256sum Packages | cut -d" " -f1)" "$(stat -c %s Packages)" >Release
X
cd /root/debs; mv pp-e2e-lib_2.0.deb pp-e2e-app_2.0.deb pp-e2e-own_2.0.deb /opt/pp-repo/; mv pp-e2e-sec_2.0.deb /opt/pp-sec/; bash /root/idx
for f in /etc/apt/sources.list /etc/apt/sources.list.d/*; do [ -e "$f" ] && mv "$f" /root/apt-off/; done
printf "deb [trusted=yes] file:/opt/pp-repo ./\ndeb [trusted=yes] file:/opt/pp-sec ./\n" >/etc/apt/sources.list.d/pp-e2e.list
dpkg -i pp-e2e-lib_1.0.deb pp-e2e-app_1.0.deb pp-e2e-sec_1.0.deb $1 >/dev/null; apt-mark auto pp-e2e-lib >/dev/null
printf "[Unit]\nDescription=pp e2e long-running service\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n" >/etc/systemd/system/pp-e2e-sleep.service
systemctl daemon-reload; systemctl enable --now pp-e2e-sleep.service >/dev/null 2>&1' _ "$([ "$id" = "$O" ] && echo pp-e2e-own_1.0.deb)"; done   # the test guest doesn't have pp-e2e-own
    vers() { pct exec "$1" -- sh -c 'for p in lib app own sec; do dpkg-query -W -f "\${Version} " pp-e2e-$p 2>/dev/null || printf -- "- "; done' | sed 's/ $//'; }
    newlib() { for id in "$T" "$O"; do pct exec "$id" -- sh -c "mv /root/debs/pp-e2e-lib_$1.deb /opt/pp-repo/ && bash /root/idx && apt-get -qq update"; done; }
    rest() { grep -o 'RESULT .*' "$LOGF" | head -n 1; }   # the test guest's result line (it runs first)
    run "$O" --guest "$T"
    ok  "the test guest is updated first"          "$T $O" "$(grep -oE 'RESULT ct=[0-9]+' "$LOGF" | grep -oE '[0-9]+$' | paste -sd' ')"
    ok  "the test guest gets everything"           "updated|2.0 2.0 - 2.0" "$(field "$(rest)" status)|$(vers "$T")"
    ok  "the other one: the security update and what only it has" "updated|2|1.0 1.0 2.0 2.0" "$(field "$RES" status)|$(field "$RES" pkgs)|$(vers "$O")"
    ok  "the rest waits, and it says until when"   "2 package(s) for test guest CT$T, until $(date -d '+3 days' +%F)" "$(field "$RES" waits)"
    okm "...in its Notes"                          "waiting: 2 package" "$(notes "$O" | tr '\n' ' ')"
    ok  "...and in status"                         "1" "$(pp status | grep -c 'waiting: 2 package')"
    # a service of the test guest stops the day after (no update did that): not healthy -> it goes on waiting
    pct exec "$T" -- systemctl stop pp-e2e-sleep.service
    run "$O" --guest "$T"
    okm "a service of the test guest is gone: noticed" "NOT healthy: service pp-e2e-sleep.service no longer running" "$(cat "$LOGF")"
    ok  "...what it got waits until that is fixed" "ok|1.0 1.0 2.0 2.0|2 package(s) for test guest CT$T, until healthy again" "$(field "$RES" status)|$(vers "$O")|$(field "$RES" waits)"
    pp approve "$(pp held | awk '/test guest is no longer/ {print $1}')" >/dev/null
    run "$O" --guest "$T"
    okm "approved: accepted as it is now"          "accepted as it is now" "$(cat "$LOGF")"
    okm "...and the waiting has an end again"      "until $(date +%Y)|until $(date -d '+3 days' +%Y)" "$(field "$RES" waits)"
    # the second check sees what the nightly check can't: a service that crashes over and over
    pct exec "$T" -- sh -c 'printf "[Unit]\nStartLimitIntervalSec=0\n[Service]\nExecStart=/bin/sh -c \"sleep 1; exit 1\"\nRestart=always\nRestartSec=100ms\n" >/etc/systemd/system/pp-e2e-loop.service
        systemctl daemon-reload; systemctl start pp-e2e-sleep.service pp-e2e-loop.service; sleep 8'
    pp second-check --guest "$T" >"$W/first-second.log" 2>&1
    run "$O" --guest "$T"
    okm "the second check found a crash loop on it" "NOT healthy: second check: service pp-e2e-loop.service keeps crashing" "$(cat "$LOGF")"
    ok  "...what it got waits"                     "2 package(s) for test guest CT$T, until healthy again" "$(field "$RES" waits)"
    pct exec "$T" -- sh -c 'systemctl stop pp-e2e-loop.service; rm /etc/systemd/system/pp-e2e-loop.service; systemctl daemon-reload; systemctl reset-failed'
    run "$O" --guest "$T"
    okm "...repaired: looked at again, its days start again" "healthy again; its 3 days start again" "$(cat "$LOGF")"
    okm "...and the waiting has an end again"      "until $(date +%Y)|until $(date -d '+3 days' +%Y)" "$(field "$RES" waits)"
    # "four days later": the files the installation time is read from get an older date; with a rehearsal on the way
    pct exec "$T" -- sh -c 'touch -d "4 days ago" /var/lib/dpkg/info/pp-e2e-*.list'
    awk -F'\t' -v OFS='\t' '{$4 -= 4 * 86400} 1' "$W/state/testguests/$T.state" >"$W/tfstate" && cp "$W/tfstate" "$W/state/testguests/$T.state"
    echo 'REHEARSE=1' >"$W/conf/guests.d/$O.conf"
    run "$O" --guest "$T"
    ok  "days later, still healthy: the other guest gets the rest" "updated|2|2.0 2.0 2.0 2.0|" "$(field "$RES" status)|$(field "$RES" pkgs)|$(vers "$O")|$(field "$RES" waits)"
    okm "...rehearsed with the same packages"      "rehearsal passed" "$(cat "$LOGF")"
    ok  "...a package that came as a dependency is still marked so" "pp-e2e-lib" "$(pct exec "$O" -- apt-mark showauto | grep pp-e2e)"
    rm -f "$W/conf/guests.d/$O.conf"
    # switched off on purpose; and not waiting, for once
    newlib 3.0; pct exec "$T" -- systemctl disable --now pp-e2e-sleep.service >/dev/null 2>&1
    run "$O" --guest "$T"
    ok  "a service that was switched off is not a failure" "1|0" "$(grep -c 'removed or switched off since the last run: pp-e2e-sleep.service' "$LOGF")|$(grep -c 'NOT healthy' "$LOGF")"
    ok  "the next version waits again"             "3.0|2.0|ok|0" "$(vers "$T" | cut -d' ' -f1)|$(vers "$O" | cut -d' ' -f1)|$(field "$RES" status)|$(field "$RES" pkgs)"
    run "$O" --no-wait
    ok  "--no-wait: installed"                     "updated|3.0|" "$(field "$RES" status)|$(vers "$O" | cut -d' ' -f1)|$(field "$RES" waits)"
    newlib 4.0
    okm "quarantine add: held back by hand"        "pp-e2e-lib=4.0 is held back on all guests" "$(pp quarantine add "$T" pp-e2e-lib)"
    run "$O" --guest "$T"
    ok  "...on the test guest and the other one"   "3.0|3.0|pp-e2e-lib=4.0|pp-e2e-lib=4.0" "$(vers "$T" | cut -d' ' -f1)|$(vers "$O" | cut -d' ' -f1)|$(field "$(rest)" held)|$(field "$RES" held)"
    pp quarantine release pp-e2e-lib >/dev/null
    pct stop "$T"; pct stop "$O"

    T=$((BASE + 21)) O=$((BASE + 22))
    say "first (dnf, real updates): CT $T (test guest) and CT $O"
    mkct "$T" 'almalinux-10-default' pp-e2e-dnftest
    mkct "$O" 'almalinux-10-default' pp-e2e-dnfother
    pct set "$T" --tags "$(pct config "$T" | sed -n 's/^tags: //p');patchpilot-test"
    left() { pct exec "$O" -- sh -c "dnf -q check-update ${1:-} 2>/dev/null | awk 'NF == 3 && \$1 ~ /\\./' | grep -c ."; }   # updates it still has
    run "$O" --guest "$T"
    if [ "$(field "$(rest)" pkgs)" = 0 ]; then info "no updates for this template: nothing to test"
    else
        ok  "dnf: the test guest gets everything"  "updated" "$(field "$(rest)" status)"
        okm "dnf: the other one waits"             "^[0-9]+ package\(s\) for test guest CT$T, until " "$(field "$RES" waits)"
        ok  "dnf: ...but not for security updates" "0" "$(left --security)"
        okm "dnf: updates are left"                '^[1-9]' "$(left)"
        awk -F'\t' -v OFS='\t' '$3 ~ /^[0-9]+$/ {$3 -= 4 * 86400} {print}' "$W/state/testguests/$T.tsv" >"$W/tsv" && cp "$W/tsv" "$W/state/testguests/$T.tsv"
        run "$O"
        ok  "dnf: days later it gets the rest"     "updated||0" "$(field "$RES" status)|$(field "$RES" waits)|$(left)"
    fi
fi

if want rehearse; then
    R=$((BASE + 6))
    say "rehearse: CT $R (offline clone first)"
    mkct "$R" 'debian-13-standard' pp-e2e-rehearse
    echo 'REHEARSE=1' >"$W/conf/guests.d/$R.conf"
    pct exec "$R" -- sh -c 'cat >/etc/systemd/system/pp-e2e-sleep.service <<U
[Unit]
Description=pp e2e long-running service
[Service]
ExecStart=/bin/sleep infinity
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload; systemctl enable --now pp-e2e-sleep.service >/dev/null 2>&1
echo "DPkg::Post-Invoke {\"systemctl disable --now pp-e2e-sleep.service || true\";};" >/etc/apt/apt.conf.d/99pp-e2e'
    pre=$(pkgsum "$R")
    run "$R"
    ok  "rehearsal caught it: real guest held"      "rehearsal-failed" "$(field "$RES" status)"
    okm "reason names the stopped service"          "service pp-e2e-sleep.service no longer running" "$(field "$RES" reason)"
    ok  "real guest untouched: same packages"       "$pre" "$(pkgsum "$R")"
    ok  "real guest: service still running"         "active" "$(pct exec "$R" -- systemctl is-active pp-e2e-sleep.service)"
    ok  "rehearsal clone removed"                   "0" "$(grep -l 'patchpilot-rehearsal' /etc/pve/lxc/*.conf 2>/dev/null | wc -l)"
    okm "log shows the offline clone"               "offline thin clone of patchpilot-" "$(cat "$LOGF")"
    ok  "evidence from the clone"                   "yes" "$( [ -s "$(field "$RES" evidence)/summary.txt" ] && echo yes)"
    pct exec "$R" -- rm -f /etc/apt/apt.conf.d/99pp-e2e
    run "$R"
    ok  "without the bad hook: rehearsal passes, real update" "updated" "$(field "$RES" status)"
    okm "log: rehearsal passed"                     "rehearsal passed" "$(cat "$LOGF")"
    okm "real guest packages changed"               '^.' "$( [ "$(pkgsum "$R")" != "$pre" ] && echo yes)"
    ok  "service running after the real update"     "active" "$(pct exec "$R" -- systemctl is-active pp-e2e-sleep.service)"
    ok  "no rehearsal clone left"                   "0" "$(grep -l 'patchpilot-rehearsal' /etc/pve/lxc/*.conf 2>/dev/null | wc -l)"
fi

if want release; then
    U=$((BASE + 7))
    say "release: CT $U (Debian 12 -> 13, rehearsed first)"
    mkct "$U" 'debian-12-standard' pp-e2e-release "" 8
    codename() { pct exec "$1" -- sh -c '. /etc/os-release; echo "$VERSION_CODENAME"'; }
    presnaps() { pct listsnapshot "$1" | grep -c 'pre-trixie'; }
    pct exec "$U" -- sh -c 'cat >/etc/systemd/system/pp-e2e-sleep.service <<V
[Unit]
Description=pp e2e long-running service
[Service]
ExecStart=/bin/sleep infinity
[Install]
WantedBy=multi-user.target
V
cat >/etc/systemd/system/pp-e2e.socket <<V
[Socket]
ListenStream=127.0.0.1:8088
[Install]
WantedBy=sockets.target
V
printf "[Service]\nExecStart=/bin/true\n" >/etc/systemd/system/pp-e2e.service
systemctl daemon-reload; systemctl enable --now pp-e2e-sleep.service pp-e2e.socket >/dev/null 2>&1
echo "DPkg::Post-Invoke {\"systemctl disable --now pp-e2e.socket || true\";};" >/etc/apt/apt.conf.d/99pp-e2e'
    ok  "starts on bookworm"                       "bookworm" "$(codename "$U")"
    out=$(pp release-upgrade "$U" --yes 2>&1); rc=$?
    ok  "broken rehearsal: refused (rc 1)"         "1" "$rc"
    okm "says the rehearsal failed"                "rehearsal FAILED" "$out"
    okm "names the lost port"                      "port 8088" "$out$(cat "$W"/state/evidence/release-*/summary.txt 2>/dev/null)"
    ok  "guest still on bookworm"                  "bookworm" "$(codename "$U")"
    ok  "snapshot removed again"                   "0" "$(presnaps "$U")"
    ok  "service still running"                    "active" "$(pct exec "$U" -- systemctl is-active pp-e2e-sleep.service)"
    ok  "no rehearsal clone left"                  "0" "$(grep -l 'patchpilot-rehearsal' /etc/pve/lxc/*.conf 2>/dev/null | wc -l)"
    pct exec "$U" -- rm -f /etc/apt/apt.conf.d/99pp-e2e
    ok  "socket still enabled (the guest was never changed)" "enabled" "$(pct exec "$U" -- systemctl is-enabled pp-e2e.socket)"
    out=$(pp release-upgrade "$U" --rehearse-only --yes 2>&1); rc=$?
    ok  "--rehearse-only passes (rc 0)"            "0" "$rc"
    okm "says the rehearsal passed"                "rehearsal PASSED" "$out"
    ok  "--rehearse-only: still bookworm"          "bookworm" "$(codename "$U")"
    ok  "--rehearse-only: no snapshot left"        "0" "$(presnaps "$U")"
    info "$(grep -o 'rehearsal PASSED.*' <<<"$out")"
    out=$(pp release-upgrade "$U" --yes 2>&1); rc=$?
    ok  "real upgrade rc 0"                        "0" "$rc"
    ok  "now on trixie"                            "trixie" "$(codename "$U")"
    ok  "running"                                  "running" "$(status_of "$U")"
    ok  "service still running after the upgrade"  "active" "$(pct exec "$U" -- systemctl is-active pp-e2e-sleep.service)"
    ok  "port 8088 still listening after the upgrade" "1" "$(pct exec "$U" -- sh -c 'ss -Htln | grep -c 127.0.0.1:8088')"
    ok  "pre-trixie snapshot kept"                 "1" "$(presnaps "$U")"
    ok  "sources now point to trixie"              "0" "$(pct exec "$U" -- sh -c 'cat /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null | grep -c bookworm')"
    info "$(tail -n 1 <<<"$out")"
fi

if want alma; then
    A=$((BASE + 1))
    say "alma (dnf, stopped-guest flow): CT $A"
    mkct "$A" 'almalinux-10-default' pp-e2e-alma
    pre=$(pkgsum "$A")
    run "$A" --simulate-health-failure
    ok  "dnf forced failure -> rolled-back"       "rolled-back" "$(field "$RES" status)"
    ok  "rpm set identical after rollback"        "$pre" "$(pkgsum "$A")"
    okm "config history: copied, although this image has no tar" 'first copy of its config' "$(pp history "$A")"
    pct shutdown "$A" --timeout 60 >/dev/null 2>&1 || pct stop "$A"
    run "$A"
    okm "stopped guest: updated|ok"               '^(updated|ok)$' "$(field "$RES" status)"
    ok  "stopped again afterwards"                "stopped" "$(status_of "$A")"
    okm "snapshot recorded"                       '^patchpilot-' "$(field "$RES" snap)"
    pct start "$A"; sleep 5
    [ "$(field "$RES" status)" = updated ] && okm "packages changed while stopped" '^.' "$( [ "$(pkgsum "$A")" != "$pre" ] && echo yes)"
fi

if want alpine; then
    L=$((BASE + 2))
    say "alpine (apk, OpenRC): CT $L"
    mkct "$L" 'alpine-3\.[0-9]+-default' pp-e2e-alpine
    pre=$(pkgsum "$L")
    run "$L" --simulate-health-failure
    ok  "apk forced failure -> rolled-back"       "rolled-back" "$(field "$RES" status)"
    ok  "apk set identical after rollback"        "$pre" "$(pkgsum "$L")"
    run "$L"
    okm "apk real update -> updated|ok"           '^(updated|ok)$' "$(field "$RES" status)"
    ok  "running after update"                    "running" "$(status_of "$L")"
fi

if want vm; then
    M=$((BASE + 4))
    say "vm (QEMU + guest agent, Debian cloud image): VM $M"
    qm config "$M" >/dev/null 2>&1 || pct config "$M" >/dev/null 2>&1 && { echo "guest $M already exists; refusing" >&2; exit 1; }
    ensure_dirstore
    mkdir -p "$DIRPATH/snippets"
    printf '%s\n' '#cloud-config' 'package_update: true' 'packages: [qemu-guest-agent]' \
        'runcmd: [[systemctl, enable, --now, qemu-guest-agent]]' >"$DIRPATH/snippets/pp-e2e-ci.yaml"
    [ -e "$IMGDIR" ] || IMG_DOWNLOADED=1     # only remove the image dir afterwards if this run created it
    img=$(vm_image) || exit 1
    info "VM $M: $img on $STORAGE"
    qm create "$M" --name pp-e2e-vm --memory 2048 --cores 2 --ostype l26 --scsihw virtio-scsi-single \
        --scsi0 "$STORAGE:0,import-from=$img" --ide2 "$STORAGE:cloudinit" --boot order=scsi0 \
        --serial0 socket --vga serial0 --agent enabled=1 --net0 "virtio,bridge=$BRIDGE" --ipconfig0 ip=dhcp \
        --cicustom "user=$DIRSTORE:snippets/pp-e2e-ci.yaml" --tags "patchpilot-e2e${EXTRA_TAGS:+;$EXTRA_TAGS}" >/dev/null 2>&1 ||
        { echo "qm create $M failed" >&2; exit 1; }
    CREATED+=("$M")
    qm disk resize "$M" scsi0 8G >/dev/null 2>&1
    qm start "$M" || exit 1
    info "waiting for cloud-init to install the guest agent (up to 7.5 min)"
    wait_agent "$M" 90 || { echo "guest agent never came up in VM $M" >&2; exit 1; }
    for _ in $(seq 1 30); do [ "$(vmx "$M" 'cloud-init status 2>/dev/null | grep -c done')" = 1 ] && break; sleep 5; done
    pre=$(vm_pkgsum "$M")
    okm "package list readable through the agent"  '^[0-9a-f]{12}$' "$pre"
    run "$M" --simulate-health-failure
    ok  "VM forced failure -> rolled-back"          "rolled-back" "$(field "$RES" status)"
    wait_agent "$M" 24
    ok  "VM package set identical after rollback"   "$pre" "$(vm_pkgsum "$M")"
    ok  "VM running after rollback"                 "running" "$(qm status "$M" | awk '{print $2}')"
    run "$M"
    okm "VM real update -> updated|ok"              '^(updated|ok)$' "$(field "$RES" status)"
    okm "VM result uses vm=<id>"                    "^RESULT vm=$M " "$RES"
    vmx "$M" 'echo after-update > /root/e2e-marker; sync' >/dev/null
    ok  "marker written"                            "after-update" "$(vmx "$M" 'cat /root/e2e-marker')"
    pp rollback "$M" --yes >"$W/rollback-vm.log" 2>&1; rc=$?
    ok  "VM rollback command rc 0"                  "0" "$rc"
    wait_agent "$M" 24
    ok  "VM marker gone after rollback"             "" "$(vmx "$M" 'cat /root/e2e-marker 2>/dev/null')"
    ok  "VM running after rollback"                 "running" "$(qm status "$M" | awk '{print $2}')"
    say "vm: rehearsal on an offline VM clone (REHEARSE=1)"
    vmx "$M" 'set -e; mk() { d=$(mktemp -d); mkdir -p "$d/DEBIAN"
        printf "Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: e2e\n" "$1" "$2" >"$d/DEBIAN/control"
        dpkg-deb --build --root-owner-group "$d" "/root/$1_$2.deb" >/dev/null; rm -rf "$d"; }
      mk pp-e2e-good 1.0; mk pp-e2e-good 2.0; dpkg -i /root/pp-e2e-good_1.0.deb >/dev/null
      mkdir -p /opt/pp-repo; mv /root/pp-e2e-good_2.0.deb /opt/pp-repo/; cd /opt/pp-repo
      for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
      echo "deb [trusted=yes] file:/opt/pp-repo ./" >/etc/apt/sources.list.d/pp-e2e.list
      printf "[Socket]\nListenStream=127.0.0.1:8088\n[Install]\nWantedBy=sockets.target\n" >/etc/systemd/system/pp-e2e.socket
      printf "[Service]\nExecStart=/bin/true\n" >/etc/systemd/system/pp-e2e.service
      systemctl daemon-reload; systemctl enable --now pp-e2e.socket >/dev/null 2>&1
      echo "DPkg::Post-Invoke {\"systemctl disable --now pp-e2e.socket || true\";};" >/etc/apt/apt.conf.d/99pp-e2e; echo ready' >/dev/null
    ok  "VM test socket listening"                   "1" "$(vmx "$M" 'ss -Htln | grep -c 127.0.0.1:8088')"
    echo 'REHEARSE=1' >"$W/conf/guests.d/$M.conf"
    run "$M"
    ok  "VM rehearsal caught it: real VM held"       "rehearsal-failed" "$(field "$RES" status)"
    okm "VM reason names the lost port"              "port 8088" "$(field "$RES" reason)"
    ok  "real VM untouched: package still 1.0"       "1.0" "$(vmx "$M" "dpkg-query -W -f '\${Version}' pp-e2e-good")"
    ok  "real VM: socket still enabled"              "enabled" "$(vmx "$M" 'systemctl is-enabled pp-e2e.socket' | tr -d '\n')"
    ok  "no VM rehearsal clone left"                 "0" "$(grep -l 'patchpilot-rehearsal' /etc/pve/qemu-server/*.conf 2>/dev/null | wc -l)"
    vmx "$M" 'rm -f /etc/apt/apt.conf.d/99pp-e2e' >/dev/null
    run "$M"
    ok  "without the hook: VM rehearsal passes, real update" "updated" "$(field "$RES" status)"
    okm "log: VM rehearsal passed"                   "rehearsal passed" "$(cat "$LOGF")"
    ok  "real VM package now 2.0"                    "2.0" "$(vmx "$M" "dpkg-query -W -f '\${Version}' pp-e2e-good")"
    rm -f "$W/conf/guests.d/$M.conf"
    qm shutdown "$M" --timeout 120 >/dev/null 2>&1 || qm stop "$M" >/dev/null
    run "$M"
    okm "stopped VM: updated|ok"                    '^(updated|ok)$' "$(field "$RES" status)"
    ok  "VM stopped again afterwards"               "stopped" "$(qm status "$M" | awk '{print $2}')"
    qm start "$M" >/dev/null; wait_agent "$M" 24
    vmx "$M" 'systemctl stop qemu-guest-agent' >/dev/null; sleep 3
    run "$M"
    ok  "agent down -> skipped"                     "skipped" "$(field "$RES" status)"
    ok  "skip reason"                               "agent-not-responding" "$(field "$RES" reason)"
fi

if want vzdump; then
    V=$((BASE + 3))
    say "vzdump fallback (storage without snapshots): CT $V"
    ensure_dirstore
    mkct "$V" 'debian-13-standard' pp-e2e-vzdump "$DIRSTORE"
    pre=$(pkgsum "$V")
    run "$V" --simulate-health-failure
    ok  "no snapshot possible -> failed, not rolled back" "failed" "$(field "$RES" status)"
    okm "backup recorded"                          ":backup/" "$(field "$RES" snap)"
    ok  "no failed-state snapshot on a dir storage" "" "$(field "$RES" failstate)"
    okm "restore command reported"                 'auto-rollback off; to restore: pct stop [0-9]+; pct restore [0-9]+ [^ ]+ --force --storage pp-e2e-dir' "$(field "$RES" detail)"
    pp rollback "$V" --yes >"$W/rollback-vz.log" 2>&1; rc=$?
    ok  "rollback restores the backup (rc 0)"      "0" "$rc"
    ok  "package set back to before the update"    "$pre" "$(pkgsum "$V")"
    ok  "running after restore"                    "running" "$(status_of "$V")"
fi

if want docker; then
    K=$((BASE + 8))
    say "docker image preflight: CT $K"
    mkct "$K" 'debian-13-standard' pp-e2e-docker "$STORAGE" 8
    pct exec "$K" -- sh -c 'DEBIAN_FRONTEND=noninteractive apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y docker.io docker-compose >/dev/null 2>&1' ||
        info "docker install failed"
    # a private registry inside the guest, two images: app (healthcheck runs curl) and side
    pct exec "$K" -- bash -c '
        set -e; docker run -d --restart=always -p 127.0.0.1:5000:5000 --name reg registry:2 >/dev/null
        mkdir -p /srv/b1 /srv/b2 /srv/b3 /srv/s1 /srv/s2 /srv/app
        printf "FROM alpine:3.20\nRUN apk add --no-cache curl busybox-extras && mkdir /www && echo ok >/www/health\nLABEL v=1\nCMD [\"busybox-extras\",\"httpd\",\"-f\",\"-p\",\"3000\",\"-h\",\"/www\"]\n" >/srv/b1/Dockerfile
        # v2: busybox only (shell, wget, httpd) -- no curl, like an image that went minimal
        printf "FROM busybox:1.36\nRUN mkdir /www && echo ok >/www/health\nLABEL v=2\nCMD [\"httpd\",\"-f\",\"-p\",\"3000\",\"-h\",\"/www\"]\n" >/srv/b2/Dockerfile
        printf "FROM alpine:3.20\nRUN apk add --no-cache curl busybox-extras && mkdir /www && echo ok >/www/health\nLABEL v=3\nCMD [\"busybox-extras\",\"httpd\",\"-f\",\"-p\",\"3000\",\"-h\",\"/www\"]\n" >/srv/b3/Dockerfile
        mkdir -p /srv/b4 /srv/s3
        printf "FROM alpine:3.20\nRUN apk add --no-cache curl busybox-extras && mkdir /www && echo ok >/www/health\nLABEL v=4\nCMD [\"sh\",\"-c\",\"rm -f /data/f1*; exec busybox-extras httpd -f -p 3000 -h /www\"]\n" >/srv/b4/Dockerfile
        printf "FROM busybox:1.36\nLABEL v=3\nCMD [\"sleep\",\"infinity\"]\n" >/srv/s3/Dockerfile
        printf "FROM busybox:1.36\nLABEL v=1\nCMD [\"sleep\",\"infinity\"]\n" >/srv/s1/Dockerfile
        printf "FROM busybox:1.36\nLABEL v=2\nCMD [\"sleep\",\"infinity\"]\n" >/srv/s2/Dockerfile
        for v in 1 2 3 4; do docker build -q -t localhost:5000/ppapp:v$v /srv/b$v >/dev/null; done
        for v in 1 2 3; do docker build -q -t localhost:5000/ppside:v$v /srv/s$v >/dev/null; done
        pub() { docker tag localhost:5000/$1:$2 localhost:5000/$1:latest && docker push -q localhost:5000/$1:latest >/dev/null; }
        pub ppapp v1; pub ppside v1
        printf "services:\n  app:\n    image: localhost:5000/ppapp:latest\n    restart: unless-stopped\n    ports: [\"3000:3000\"]\n    healthcheck:\n      test: [\"CMD\", \"curl\", \"-f\", \"http://localhost:3000/health\"]\n      interval: 5s\n      timeout: 3s\n      retries: 3\n  side:\n    image: localhost:5000/ppside:latest\n    restart: unless-stopped\n" >/srv/app/compose.yaml
        cd /srv/app && docker compose up -d 2>&1 | tail -n 5' || info "docker setup failed"
    sleep 15
    dimg() { pct exec "$K" -- docker inspect -f '{{index .Config.Labels "v"}}' "$(pct exec "$K" -- sh -c "cd /srv/app && docker compose ps -q $1")" 2>/dev/null; }
    dhealth() { pct exec "$K" -- sh -c "cd /srv/app && docker inspect -f '{{.State.Health.Status}}' \$(docker compose ps -q app)" 2>/dev/null; }
    ok  "setup: app v1 healthy, side v1" "1 healthy 1" "$(dimg app) $(dhealth) $(dimg side)"
    # a container without a restart policy: Docker leaves it down after a restart of the guest, which isn't the update's fault
    pct exec "$K" -- sh -c 'docker run -d --name bare -p 3009:3009 busybox:1.36 httpd -f -p 3009 >/dev/null; touch /var/run/reboot-required'
    bare() { pct exec "$K" -- docker inspect -f '{{.State.Status}}' bare 2>/dev/null; }
    bup=$(pct exec "$K" -- cut -d. -f1 /proc/uptime); printf 'OS_UPDATE=0\nBISECT=0\n' >"$W/conf/guests.d/$K.conf"
    run "$K"
    ok  "guest asks for a restart -> restarted, container without a restart policy up again" "ok running restarted" \
        "$(field "$RES" status) $(bare) $([ "$(pct exec "$K" -- cut -d. -f1 /proc/uptime)" -lt "$bup" ] && echo restarted)"
    okm "the log says why"                         'started again, because nothing else does after a restart: bare \(no restart policy\)' "$(cat "$LOGF")"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\n' >"$W/conf/guests.d/$K.conf"
    pct exec "$K" -- sh -c 'pub() { docker tag localhost:5000/$1:$2 localhost:5000/$1:latest && docker push -q localhost:5000/$1:latest >/dev/null; }; pub ppapp v2; pub ppside v2'
    run "$K"
    ok  "new app image without curl -> guest still updated (side)" "updated" "$(field "$RES" status)"
    okm "result says app was kept on its current image" 'kept on current image: app' "$(field "$RES" apps)"
    ok  "app still on v1 and healthy, side moved to v2" "1 healthy 2" "$(dimg app) $(dhealth) $(dimg side)"
    okm "preflight logged why"                     'preflight: HOLD app: its healthcheck runs curl, which the new image no longer has' "$(cat "$LOGF")"
    tok=$(grep -oE 'COMPOSE_PREFLIGHT_ACK="app@[0-9a-f]{12}"' "$LOGF" | head -n 1)
    okm "notice tells how to accept it"            '^COMPOSE_PREFLIGHT_ACK="app@[0-9a-f]{12}"$' "$tok"
    run "$K"
    ok  "next run: still held, nothing else to do" "1 ok" "$(dimg app) $(field "$RES" status)"
    # accepting the new image: the update goes ahead, the container turns unhealthy, the health check rolls it back
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\n%s\n' "$tok" >"$W/conf/guests.d/$K.conf"
    run "$K"
    ok  "accepted -> updated, unhealthy -> rolled back" "rolled-back" "$(field "$RES" status)"
    ok  "after rollback: app v1 healthy again"     "1 healthy" "$(dimg app) $(dhealth)"
    ok  "after rollback: the container without a restart policy is up too" "running" "$(bare)"
    okm "...so the guest counts as healthy"        'healthy after rollback' "$(field "$RES" detail)"
    # a fixed image (curl back) goes through
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\n' >"$W/conf/guests.d/$K.conf"
    pct exec "$K" -- sh -c 'docker tag localhost:5000/ppapp:v3 localhost:5000/ppapp:latest && docker push -q localhost:5000/ppapp:latest >/dev/null'
    run "$K"
    ok  "fixed image -> updated"                   "updated" "$(field "$RES" status)"
    ok  "app on v3 and healthy"                    "3 healthy" "$(sleep 10; dimg app) $(dhealth)"
    okm "no hold this time"                        '^[^k]*$' "$(field "$RES" apps | grep -o 'kept on current image' || echo none)"

    say "data checks (CANARIES): CT $K"
    # the app gets a data folder with 50 files; image v4 deletes 11 of them when it starts (22% > 5% allowed)
    pct exec "$K" -- sh -c 'mkdir -p /srv/appdata && for i in $(seq 1 50); do echo x >/srv/appdata/f$i; done
        cd /srv/app &&
        awk "{print} /image: localhost:5000\/ppapp:latest/{print \"    volumes: [\\\"/srv/appdata:/data\\\"]\"}" compose.yaml >c.new && mv c.new compose.yaml &&
        docker compose up -d >/dev/null 2>&1'
    sleep 10
    ok  "setup: 50 files, app v3 healthy with the data folder" "50 3 healthy" "$(pct exec "$K" -- sh -c 'ls /srv/appdata | wc -l') $(dimg app) $(dhealth)"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\nCANARIES=("data|files:/srv/appdata")\n' >"$W/conf/guests.d/$K.conf"
    pct exec "$K" -- sh -c 'docker tag localhost:5000/ppapp:v4 localhost:5000/ppapp:latest && docker push -q localhost:5000/ppapp:latest >/dev/null'
    run "$K"
    ok  "image that deletes data -> rolled back"   "rolled-back" "$(field "$RES" status)"
    okm "reason names the data check"              'data check data dropped 50 -> 39' "$(field "$RES" reason)"
    ok  "after rollback: 50 files, app v3 healthy" "50 3 healthy" "$(sleep 10; pct exec "$K" -- sh -c 'ls /srv/appdata | wc -l') $(dimg app) $(dhealth)"
    okm "data checks logged before the update"     'data checks: data=50' "$(cat "$LOGF")"

    say "away mode: CT $K"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\n' >"$W/conf/guests.d/$K.conf"
    pct exec "$K" -- sh -c 'docker tag localhost:5000/ppapp:v3 localhost:5000/ppapp:latest && docker push -q localhost:5000/ppapp:latest >/dev/null
        docker tag localhost:5000/ppside:v3 localhost:5000/ppside:latest && docker push -q localhost:5000/ppside:latest >/dev/null'
    pp away until "$(date -d '+3 days' +%F)" >/dev/null
    ok  "away status: on"                          "away mode: ON until $(date -d '+3 days' +%F) (since $(date +%F))" "$(pp away status | head -n 1)"
    run "$K"
    okm "away: app update waits"                   'away: app updates wait: compose /srv/app: would pull\+up' "$(cat "$LOGF")"
    ok  "away: side still on v2"                   "2" "$(dimg side)"
    # a security update that stops an app container: away mode defers app updates, but still checks the apps
    pct exec "$K" -- bash -c '
        set -e; mk() { d=$(mktemp -d); mkdir -p $d/DEBIAN
            printf "Package: pp-e2e-sec\nVersion: $1\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: e2e\n" >$d/DEBIAN/control
            [ -n "$2" ] && { printf "#!/bin/sh\n%s\n" "$2" >$d/DEBIAN/postinst; chmod 755 $d/DEBIAN/postinst; }
            dpkg-deb --build --root-owner-group $d /root/pp-e2e-sec_$1.deb >/dev/null; rm -rf $d; }
        mk 1.0 ""; dpkg -i /root/pp-e2e-sec_1.0.deb >/dev/null
        mk 2.0 "docker stop \$(docker ps -q --filter label=com.docker.compose.service=side) >/dev/null 2>&1 || true"
        mkdir -p /opt/pp-sec; mv /root/pp-e2e-sec_2.0.deb /opt/pp-sec/; cd /opt/pp-sec
        for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
        printf "Origin: pp-e2e\nLabel: pp-e2e-security\nSuite: pp-security\nCodename: pp-security\n" >Release
        echo "deb [trusted=yes] file:/opt/pp-sec ./" >/etc/apt/sources.list.d/pp-sec.list' || info "security repo setup failed"
    sed -i '/^FINGERPRINT=/d' "$W/conf/pve-patchpilot.conf"; echo FINGERPRINT=0 >>"$W/conf/pve-patchpilot.conf"   # only the app check may catch it
    printf 'OS_UPDATE=1\nAPPS=("compose:/srv/app")\nBISECT=0\n' >"$W/conf/guests.d/$K.conf"
    run "$K"
    ok  "away: security update stops an app container -> rolled back" "rolled-back" "$(field "$RES" status)"
    okm "away: the app check caught it"            'compose /srv/app: [a-z-]*side[a-z0-9-]*=exited' "$(field "$RES" reason)"
    ok  "away: the test package came in as a security update" "+pp-e2e-sec 2.0" "$(grep '^+pp-e2e-sec' "$(field "$RES" evidence)/packages.diff")"
    ok  "away: after rollback side runs on v2, pp-e2e-sec 1.0" "running 2 1.0" \
        "$(sleep 10; pct exec "$K" -- sh -c 'cd /srv/app && docker inspect -f {{.State.Status}} $(docker compose ps -q side)') $(dimg side) $(pct exec "$K" -- dpkg-query -W -f '${Version}' pp-e2e-sec)"
    pct exec "$K" -- sh -c 'rm -f /etc/apt/sources.list.d/pp-sec.list; rm -rf /opt/pp-sec; apt-get -qq update >/dev/null 2>&1'
    sed -i '/^FINGERPRINT=/d' "$W/conf/pve-patchpilot.conf"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\n' >"$W/conf/guests.d/$K.conf"
    okm "away off: the digest lists what waits"    'CT9909 pp-e2e-docker: compose /srv/app: new images \(if any\) are pulled when you are back' "$(pp away off)"
    run "$K"
    ok  "back: the waiting update goes through"    "3" "$(dimg side)"

    say "pinned stack + preflight hold: CT $K"
    # GitHub releases from a local stand-in: pp/e2e has 1.0.0 and 1.1.0
    mkdir -p "$W/gh/repos/pp/e2e"
    printf '[{"tag_name":"1.1.0","published_at":"2026-01-02T00:00:00Z","body":"fixes"},{"tag_name":"1.0.0","published_at":"2026-01-01T00:00:00Z","body":""}]\n' >"$W/gh/repos/pp/e2e/releases"
    GHPORT=$((20000 + RANDOM % 20000))
    python3 -m http.server --bind 127.0.0.1 --directory "$W/gh" "$GHPORT" >/dev/null 2>&1 & GHPID=$!
    export PP_GITHUB_API=http://127.0.0.1:$GHPORT
    # 1.1.0 = app without curl (its healthcheck needs curl: preflight holds it) + a new side
    pct exec "$K" -- bash -c '
        set -e; t() { docker build -q -t localhost:5000/$1:$3 /srv/$2 >/dev/null && docker push -q localhost:5000/$1:$3 >/dev/null; }
        t ppapp b1 1.0.0; t ppapp b2 1.1.0; t ppside s1 1.0.0; t ppside s2 1.1.0
        mkdir -p /srv/pin; cd /srv/pin; echo APP_VERSION=1.0.0 >.env
        printf "services:\n  app:\n    image: localhost:5000/ppapp:\${APP_VERSION}\n    restart: unless-stopped\n    ports: [\"3001:3000\"]\n    healthcheck:\n      test: [\"CMD\", \"curl\", \"-f\", \"http://localhost:3000/health\"]\n      interval: 5s\n      timeout: 3s\n      retries: 3\n  side:\n    image: localhost:5000/ppside:\${APP_VERSION}\n    restart: unless-stopped\n" >compose.yaml
        docker compose up -d 2>&1 | tail -n 3' || info "pinned stack setup failed"
    sleep 15
    pimg() { pct exec "$K" -- docker inspect -f '{{index .Config.Labels "v"}}' "$(pct exec "$K" -- sh -c "cd /srv/pin && docker compose ps -q $1")" 2>/dev/null; }
    penv() { pct exec "$K" -- sed -n 's/^APP_VERSION=//p' /srv/pin/.env; }
    ok  "setup: pinned stack 1.0.0, app v1, side v1" "1.0.0 1 1" "$(penv) $(pimg app) $(pimg side)"
    printf 'OS_UPDATE=0\nAPPS=("pin:/srv/pin:APP_VERSION:pp/e2e:minor")\nBISECT=0\nPIN_MIN_AGE_DAYS=0\n' >"$W/conf/guests.d/$K.conf"
    run "$K"
    okm "pinned: one service held -> the whole stack stays" 'APP_VERSION stays 1.0.0 \(0 container\(s\) on new image, preflight held: app\)' "$(field "$RES" apps)"
    ok  "pinned: .env, app and side all still on 1.0.0" "1.0.0 1 1" "$(penv) $(pimg app) $(pimg side)"
    ok  "pinned: nothing changed -> ok"            "ok" "$(field "$RES" status)"
    # a fixed 1.1.0 (curl back): the whole stack moves together
    pct exec "$K" -- sh -c 'docker build -q -t localhost:5000/ppapp:1.1.0 /srv/b3 >/dev/null && docker push -q localhost:5000/ppapp:1.1.0 >/dev/null'
    run "$K"
    ok  "pinned, fixed release: .env 1.1.0, app v3, side v2" "1.1.0 3 2" "$(sleep 10; penv) $(pimg app) $(pimg side)"
    kill "$GHPID" 2>/dev/null; unset PP_GITHUB_API; GHPID=""

    say "waiting period (IMAGE_MIN_AGE_DAYS): CT $K"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\nIMAGE_MIN_AGE_DAYS=3\n' >"$W/conf/guests.d/$K.conf"
    # (built again: the clean-up of old images may have removed ppside:v1)
    ok  "setup: a new side image in the registry"  "yes" "$(pct exec "$K" -- sh -c 'docker build -q -t localhost:5000/ppside:latest /srv/s1 >/dev/null && docker push -q localhost:5000/ppside:latest >/dev/null && echo yes')"
    run "$K"
    ok  "a new image waits: side stays on v3"      "3 ok" "$(dimg side) $(field "$RES" status)"
    okm "the result says it was kept"              'kept on current image: side' "$(field "$RES" apps)"
    okm "the log says since when"                  'waiting period: side stays on its current image: the new one \([0-9a-f]{12}\) was first seen 0 day' "$(grep 'waiting period' "$LOGF")"
    # three days later (the state file set back)
    awk -F'\t' -v OFS='\t' '{$5 -= 3 * 86400; $6 -= 3 * 86400; print}' "$W/state/image-wait.tsv" >"$W/iw" && mv "$W/iw" "$W/state/image-wait.tsv"
    run "$K"
    ok  "three days later it is installed"         "1 updated" "$(dimg side) $(field "$RES" status)"

    say "old images (COMPOSE_REMOVE_OLD_IMAGES): CT $K"
    # each version is pushed under the registry's other name (127.0.0.1:5000) and removed locally, so the guest only
    # gets it by pulling localhost:5000/...: the update's own pull moves the tag, as with a real :latest
    pct exec "$K" -- bash -c 'cat >/usr/local/bin/ppgc-push <<"EOS"
#!/bin/sh
set -e; d=$(mktemp -d)
printf "FROM busybox:1.36\nLABEL gc=%s\nCMD [\"sleep\",\"infinity\"]\n" "$2" >"$d/Dockerfile"
docker build -q -t "127.0.0.1:5000/$1:latest" "$d" >/dev/null; docker push -q "127.0.0.1:5000/$1:latest" >/dev/null
docker rmi "127.0.0.1:5000/$1:latest" >/dev/null; rm -rf "$d"
EOS
        chmod +x /usr/local/bin/ppgc-push; set -e; mkdir -p /srv/gc
        printf "services:\n  gc:\n    image: localhost:5000/ppgc:latest\n    restart: unless-stopped\n" >/srv/gc/compose.yaml
        /usr/local/bin/ppgc-push ppgc 0; docker pull -q localhost:5000/ppgc:latest >/dev/null    # gc 0: an older pull, untagged once 1 comes
        /usr/local/bin/ppgc-push ppgc 1; docker pull -q localhost:5000/ppgc:latest >/dev/null
        cd /srv/gc && docker compose up -d >/dev/null 2>&1
        /usr/local/bin/ppgc-push ppother o0; docker pull -q localhost:5000/ppother:latest >/dev/null   # another project: o0 untagged
        /usr/local/bin/ppgc-push ppother o1; docker pull -q localhost:5000/ppother:latest >/dev/null
        /usr/local/bin/ppgc-push ppgc 2' || info "old-images setup failed"
    gcimg() { pct exec "$K" -- sh -c 'docker images -q --no-trunc --filter label=gc | sort -u | xargs -r docker image inspect -f "{{index .Config.Labels \"gc\"}}"' | sort | paste -sd' '; }
    gcrun() { pct exec "$K" -- sh -c 'cd /srv/gc && docker compose ps -q gc | xargs -r docker inspect -f "{{.Image}}" | xargs -r docker image inspect -f "{{index .Config.Labels \"gc\"}}"'; }
    ok  "setup: gc runs 1, 0 left untagged, other project has o0 untagged + o1; 2 only in the registry" "1|0 1 o0 o1" "$(gcrun)|$(gcimg)"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/gc")\nBISECT=0\nCOMPOSE_REMOVE_OLD_IMAGES=1\n' >"$W/conf/guests.d/$K.conf"
    run "$K"
    okm "=1: the pull moved the tag; replaced (1) and older pull (0) removed" 'compose /srv/gc: 1 container\(s\) on new image, 2 old image\(s\) removed' "$(field "$RES" apps)"
    ok  "=1: gc on 2; the other project's untagged o0 still there (no blanket prune)" "2|2 o0 o1" "$(gcrun)|$(gcimg)"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/gc")\nBISECT=0\nCOMPOSE_REMOVE_OLD_IMAGES=0\n' >"$W/conf/guests.d/$K.conf"
    pct exec "$K" -- /usr/local/bin/ppgc-push ppgc 3; run "$K"
    ok  "=0: gc on 3, the image it replaced (2) stays" "3|2 3 o0 o1" "$(gcrun)|$(gcimg)"
    okm "=0: nothing removed this time" '^compose /srv/gc: 1 container\(s\) on new image; $' "$(field "$RES" apps)"
    pct exec "$K" -- /usr/local/bin/ppgc-push ppgc 4; run "$K"
    ok  "=0, next update: one generation kept (3), the older one (2) removed" "4|3 4 o0 o1" "$(gcrun)|$(gcimg)"
fi

if want qcow2; then
    Q=$((BASE + 11))
    for fs in ${E2E_FILE_STORAGES:-dir}; do
        ensure_dirstore   # snippets (cloud-init) live there in any case
        [ "$fs" = dir ] && fs=$DIRSTORE
        ftype=$(pvesm status --storage "$fs" 2>/dev/null | awk 'NR == 2 {print $2}')
        [[ $ftype =~ ^(dir|nfs|cifs)$ ]] || { echo "E2E_FILE_STORAGES: $fs is not a dir/nfs/cifs storage ($ftype)" >&2; exit 1; }
        say "qcow2 on $ftype storage $fs: VM $Q"
        qm config "$Q" >/dev/null 2>&1 || pct config "$Q" >/dev/null 2>&1 && { echo "guest $Q already exists; refusing" >&2; exit 1; }
        mkdir -p "$DIRPATH/snippets"
        printf '%s\n' '#cloud-config' 'package_update: true' 'packages: [qemu-guest-agent]' \
            'runcmd: [[systemctl, enable, --now, qemu-guest-agent]]' >"$DIRPATH/snippets/pp-e2e-ci.yaml"
        [ -e "$IMGDIR" ] || IMG_DOWNLOADED=1
        img=$(vm_image) || exit 1
        qm create "$Q" --name pp-e2e-qcow2 --memory 2048 --cores 2 --ostype l26 --scsihw virtio-scsi-single \
            --scsi0 "$fs:0,import-from=$img,format=qcow2" --ide2 "$fs:cloudinit,format=qcow2" --boot order=scsi0 \
            --serial0 socket --vga serial0 --agent enabled=1 --net0 "virtio,bridge=$BRIDGE" --ipconfig0 ip=dhcp \
            --cicustom "user=$DIRSTORE:snippets/pp-e2e-ci.yaml" --tags "patchpilot-e2e${EXTRA_TAGS:+;$EXTRA_TAGS}" >/dev/null 2>&1 ||
            { echo "qm create $Q on $fs failed" >&2; exit 1; }
        CREATED+=("$Q")
        okm "disk is qcow2 on $fs"                   "^scsi0: $fs:$Q/vm-$Q-disk-[0-9]+\.qcow2" "$(qm config "$Q" | grep '^scsi0:')"
        qm disk resize "$Q" scsi0 8G >/dev/null 2>&1
        qm start "$Q" || exit 1
        info "waiting for cloud-init to install the guest agent (up to 7.5 min)"
        wait_agent "$Q" 90 || { echo "guest agent never came up in VM $Q" >&2; exit 1; }
        for _ in $(seq 1 30); do [ "$(vmx "$Q" 'cloud-init status 2>/dev/null | grep -c done')" = 1 ] && break; sleep 5; done
        pre=$(vm_pkgsum "$Q")
        run "$Q" --simulate-health-failure
        ok  "$ftype: forced failure -> rolled-back (PVE snapshot, no vzdump)" "rolled-back|" "$(field "$RES" status)|$(field "$RES" snap | grep -o ':backup/')"
        wait_agent "$Q" 24
        ok  "$ftype: package set identical after rollback" "$pre" "$(vm_pkgsum "$Q")"
        run "$Q"
        okm "$ftype: real update -> updated|ok"      '^(updated|ok)$' "$(field "$RES" status)"
        vmx "$Q" 'echo after-update > /root/e2e-marker; sync' >/dev/null
        pp rollback "$Q" --yes >"$W/rollback-qcow2.log" 2>&1; rc=$?
        ok  "$ftype: rollback command rc 0"          "0" "$rc"
        wait_agent "$Q" 24
        ok  "$ftype: marker gone after rollback"     "" "$(vmx "$Q" 'cat /root/e2e-marker 2>/dev/null')"
        run "$Q"; run "$Q"
        ok  "$ftype: retention: at most KEEP_SNAPSHOTS=2" "2" "$(qm listsnapshot "$Q" | grep -oE 'patchpilot-[0-9]{8}-[0-9]{4}(-[0-9]+)?' | sort -u | wc -l)"
        qm stop "$Q" >/dev/null 2>&1; out=$(qm destroy "$Q" --purge --destroy-unreferenced-disks 1 2>&1) || info "qm destroy $Q: $out"
        ok  "$ftype: VM and its volumes removed"     "" "$(pvesm list "$fs" --vmid "$Q" --content images 2>/dev/null | awk 'NR > 1 {print $1}' | paste -sd' ')"
    done
fi

if want podman; then
    P=$((BASE + 12))
    say "podman compose app: CT $P"
    mkct "$P" 'debian-13-standard' pp-e2e-podman "$STORAGE" 8
    pct set "$P" --features nesting=1,keyctl=1 >/dev/null && pct reboot "$P" >/dev/null 2>&1; sleep 8
    pct exec "$P" -- sh -c 'DEBIAN_FRONTEND=noninteractive apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y podman docker-compose >/dev/null 2>&1' ||
        info "podman install failed"
    # Podman's Docker API on the usual socket; a registry inside the guest (insecure, local only); two app images
    pct exec "$P" -- bash -c '
        set -e; systemctl enable --now podman.socket >/dev/null 2>&1
        printf "[[registry]]\nlocation = \"localhost:5000\"\ninsecure = true\n" >/etc/containers/registries.conf.d/pp-e2e.conf
        podman run -d --restart=always -p 127.0.0.1:5000:5000 --name reg docker.io/library/registry:2 >/dev/null
        for v in 1 2; do mkdir -p /srv/b$v
            printf "FROM docker.io/library/busybox:1.36\nLABEL v=$v\nCMD [\"httpd\",\"-f\",\"-p\",\"3000\"]\n" >/srv/b$v/Dockerfile
            podman build -q -t localhost:5000/ppapp:v$v /srv/b$v >/dev/null; done
        mkdir -p /srv/b3; printf "FROM docker.io/library/busybox:1.36\nLABEL v=3\nCMD [\"false\"]\n" >/srv/b3/Dockerfile   # exits at start
        podman build -q -t localhost:5000/ppapp:v3 /srv/b3 >/dev/null
        podman tag localhost:5000/ppapp:v1 localhost:5000/ppapp:latest; podman push -q localhost:5000/ppapp:latest
        mkdir -p /srv/app; printf "services:\n  app:\n    image: localhost:5000/ppapp:latest\n    restart: always\n" >/srv/app/compose.yaml   # podman-restart starts only restart: always at boot
        cd /srv/app && DOCKER_HOST=unix:///run/podman/podman.sock docker-compose up -d 2>&1 | tail -n 3' || info "podman setup failed"
    sleep 10
    pimg() { pct exec "$P" -- sh -c 'podman ps -a --filter label=com.docker.compose.service=app --format "{{.ImageID}} {{.State}}" | head -n 1 |
        { read -r i s; echo "$(podman image inspect -f "{{index .Config.Labels \"v\"}}" "$i" 2>/dev/null) $s"; }'; }
    ok  "setup: app v1 running under Podman"    "1 running" "$(pimg)"
    disc=$(pp discover --guest "$P" 2>&1)
    okm "discover sees the compose app"        'compose:/srv/app' "$disc"
    okm "discover names the engine"            'containers: Podman' "$disc"
    okm "discover: podman-restart.service is not enabled" 'systemctl enable podman-restart.service' "$disc"
    # a reboot (to load updated code, or a rollback's restart) brings the containers back only with podman-restart
    pct exec "$P" -- systemctl enable podman-restart.service >/dev/null 2>&1
    ok  "discover: no hint once it is enabled"  "0" "$(pp discover --guest "$P" 2>&1 | grep -c 'enable podman-restart.service')"
    # a container started by hand, without a restart policy: nothing starts it at boot, which isn't the update's fault
    pct exec "$P" -- sh -c 'podman run -d --name bare docker.io/library/busybox:1.36 httpd -f -p 3009 >/dev/null; touch /var/run/reboot-required'
    printf 'OS_UPDATE=0\nBISECT=0\n' >"$W/conf/guests.d/$P.conf"
    run "$P"
    ok  "guest asks for a restart -> container without a restart policy up again" "ok running" \
        "$(field "$RES" status) $(pct exec "$P" -- podman inspect -f '{{.State.Status}}' bare 2>/dev/null)"
    okm "the log says why"                      'started again, because nothing else does after a restart: bare \(Podman does not start it at boot\)' "$(cat "$LOGF")"
    ok  "that container does not hold pve-patchpilot's lock" "free" "$(flock -n "$W/lock" echo free || echo held)"
    printf 'OS_UPDATE=0\nAPPS=("compose:/srv/app")\nBISECT=0\n' >"$W/conf/guests.d/$P.conf"
    pct exec "$P" -- sh -c 'podman tag localhost:5000/ppapp:v2 localhost:5000/ppapp:latest && podman push -q localhost:5000/ppapp:latest'
    run "$P"
    ok  "new image -> updated"                  "updated" "$(field "$RES" status)"
    [ "$(field "$RES" status)" = updated ] || pct exec "$P" -- sh -c 'podman ps -a --format "{{.Names}} {{.State}} {{.Status}} project={{index .Labels \"com.docker.compose.project\"}} wd={{index .Labels \"com.docker.compose.project.working_dir\"}} {{.Image}}"
        for c in $(podman ps -a --filter status=exited --format "{{.Names}}"); do echo "-- logs $c"; podman logs --tail 5 "$c" 2>&1; done
        systemctl is-enabled podman-restart.service; uptime' 2>&1 | sed 's/^/   | /'
    okm "apps: one container on a new image"    'compose /srv/app: 1 container\(s\) on new image' "$(field "$RES" apps)"
    ok  "app on v2, running"                    "2 running" "$(sleep 5; pimg)"
    pct exec "$P" -- sh -c 'podman tag localhost:5000/ppapp:v3 localhost:5000/ppapp:latest && podman push -q localhost:5000/ppapp:latest'
    run "$P"
    ok  "image that exits at start -> rolled back" "rolled-back" "$(field "$RES" status)"
    ok  "after rollback: app on v2, running"    "2 running" "$(sleep 10; pimg)"
fi

# ---- the app updaters against the real apps (immich, pihole, helper): current upstream releases, GitHub and registries,
# so not in the default list. Each starts from an older version with data in it; the first update is made to fail AFTER
# it ran completely (a check that is only true on the old version), so the rollback has a real migration to undo.
# (PATH: pct exec passes on ours, which over ssh has no /usr/local/bin, where pihole is)
gexec() { local id=$1; shift; pct exec "$id" -- env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c "$@"; }
run_dl() { # run, again (up to 3 times) while the public registry's own rate limit keeps the images from being downloaded
    local n; for n in 1 2 3; do run "$@"; [[ $RES == *"images not downloaded"* ]] && [ "$n" -lt 3 ] || return 0; info "registry rate limit: again in 90 s"; sleep 90; done
}
until_ok() { # SECONDS COMMAND... -> waits until the command succeeds
    local t=$1; shift; for _ in $(seq 1 $((t / 5))); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1
}
rel_pair() { # OWNER/REPO minor|any -> "OLD NEW" tags: NEW = the newest release of the newest major that has an older
             # release to start from; OLD = the newest one before it (minor: of an earlier minor version)
    curl -fsS -m 30 -A pve-patchpilot-e2e "https://api.github.com/repos/$1/releases?per_page=50" | python3 -I -c 'import json, re, sys
v = lambda t: tuple(map(int, t.lstrip("v").split(".")))
r = sorted((x["tag_name"] for x in json.load(sys.stdin) if not x["prerelease"] and not x["draft"] and re.fullmatch(r"v?\d+\.\d+\.\d+", x["tag_name"])), key=v, reverse=True)
for n in r:
    o = [t for t in r if v(t)[0] == v(n)[0] and (v(t)[:2] < v(n)[:2] if sys.argv[1] == "minor" else v(t) < v(n))]
    if o: print(o[0], n); break' "$2"
}

if want immich; then
    I=$((BASE + 15)); IO="" IV=""
    read -r IO IV < <(rel_pair immich-app/immich minor)
    say "Immich ${IO:-?} -> ${IV:-?}: CT $I"
    mkct "$I" 'debian-13-standard' pp-e2e-immich "$STORAGE" 20
    pct set "$I" --memory 4096 --cores 4 --features nesting=1,keyctl=1 >/dev/null && pct reboot "$I" >/dev/null 2>&1; sleep 8
    # Immich's own compose file and example.env of that release; only the machine-learning service is left out (size)
    gexec "$I" 'set -e; export DEBIAN_FRONTEND=noninteractive; apt-get -qq update; apt-get -qq install -y docker.io docker-compose curl jq >/dev/null 2>&1
        mkdir -p /opt/immich; cd /opt/immich; u=https://github.com/immich-app/immich/releases/download/$0
        curl -fsSL "$u/docker-compose.yml" -o docker-compose.yml; curl -fsSL "$u/example.env" -o .env
        sed -i "s/^IMMICH_VERSION=.*/IMMICH_VERSION=$0/" .env
        printf "services:\n  immich-machine-learning:\n    profiles: [off]\n" >docker-compose.override.yml
        docker compose up -d 2>&1 | tail -n 3' "$IO" || info "immich setup failed"
    iver() { gexec "$I" 'curl -fsS -m 5 http://127.0.0.1:2283/api/server/version | jq -r "\"v\(.major).\(.minor).\(.patch)\""' 2>/dev/null; }
    ienv() { gexec "$I" 'sed -n "s/^IMMICH_VERSION=//p" /opt/immich/.env'; }
    # what must survive: the number of assets in the database, and the originals on disk, byte for byte
    idata() { gexec "$I" 'cd /opt/immich; echo "$(docker compose exec -T database psql -U postgres -d immich -tAc "select count(*) from asset") $(find library -type f -name "*.png" -path "*upload*" -exec sha256sum {} + | cut -d" " -f1 | sort | sha256sum | cut -c1-12)"' 2>/dev/null; }
    until_ok 300 gexec "$I" 'curl -fsS -m 5 http://127.0.0.1:2283/api/server/ping | grep -q pong' || info "immich does not answer"
    gexec "$I" 'set -e; a=http://127.0.0.1:2283/api; j="Content-Type: application/json"; c="{\"email\":\"e2e@example.org\",\"password\":\"pp-e2e-pass\""
        curl -fsS -H "$j" -d "$c,\"name\":\"e2e\"}" $a/auth/admin-sign-up >/dev/null
        t=$(curl -fsS -H "$j" -d "$c}" $a/auth/login | jq -r .accessToken)
        for n in 1 2 3; do
            { echo iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg== | base64 -d; echo "photo $n"; } >/tmp/p$n.png
            curl -fsS -H "Authorization: Bearer $t" -F "assetData=@/tmp/p$n.png" -F "deviceAssetId=p$n" -F deviceId=e2e \
                -F fileCreatedAt=2026-01-0${n}T00:00:00.000Z -F fileModifiedAt=2026-01-0${n}T00:00:00.000Z $a/assets; echo
        done' 2>&1 | sed 's/^/   | /'
    sleep 10; D0=$(idata)
    ok  "setup: $IO runs with 3 photos"            "$IO 3" "$(iver) ${D0%% *}"
    okm "discover suggests the immich preset"      'immich:/opt/immich' "$(pp discover --guest "$I" 2>&1)"
    printf '%s\n' 'APPS=("immich:/opt/immich")' >"$W/conf/guests.d/$I.conf"
    okm "recipe: recognised without settings"     'recipe: Immich \(health checks: 1, data checks: 3\)$' "$(pp guests --dry-run --guest "$I" 2>&1)"
    okm "recipe: its counts work"                 'data checks: immich-photos=[1-9][0-9]*, immich-albums=[0-9]+, immich-users=[1-9]' "$(pp guests --dry-run --guest "$I" 2>&1)"
    iconf() { printf '%s\n' 'OS_UPDATE=0' 'APPS=("immich:/opt/immich")' 'CANARIES=("immich:/opt/immich")' 'BISECT=0' 'PIN_MIN_AGE_DAYS=0' "IMMICH_ACK=$IV" "HEALTH_TIMEOUT=$1" \
        "CHECKS=(\"http://{ip}:2283/api/server/ping|pong\"${2:+ \"$2\"})" >"$W/conf/guests.d/$I.conf"; }

    # the registry is unreachable: nothing changes, and above all no rollback (it would restart a healthy guest)
    iconf 60; ids() { gexec "$I" 'docker inspect -f "{{.Id}} {{.State.StartedAt}}" $(docker ps -q) | sort | sha256sum | cut -c1-12; cut -d" " -f22 /proc/1/stat'; }   # containers and their start times, the guest's own start
    # (installing Docker brought dbus, which asks for a reboot: a run would do that, and it is not what is tested here)
    pct reboot "$I" >/dev/null 2>&1; sleep 10
    until_ok 300 gexec "$I" 'curl -fsS -m 5 http://127.0.0.1:2283/api/server/ping | grep -q pong' || info "immich does not answer after the reboot"
    ok  "setup: no reboot pending"                 "no" "$(gexec "$I" '[ -e /run/reboot-required ] && echo yes || echo no')"
    X0=$(ids); gexec "$I" 'cp /etc/hosts /etc/hosts.pp; echo "127.0.0.1 ghcr.io" >>/etc/hosts'
    run "$I"
    ok  "registry down -> not rolled back"         "ok" "$(field "$RES" status)"
    okm "the result says why"                      'images not downloaded, nothing changed' "$(field "$RES" apps)"
    ok  "same containers, no restart, pin put back" "$X0 $IO" "$(ids) $(ienv)"
    gexec "$I" 'mv /etc/hosts.pp /etc/hosts'

    iconf 150 "guest:grep -qx IMMICH_VERSION=$IO /opt/immich/.env"
    run_dl "$I"
    ok  "update that ends unhealthy -> rolled back" "rolled-back" "$(field "$RES" status)"
    okm "the new version had really started (data checks, containers)" 'IMMICH_VERSION v[0-9.]+ -> v[0-9.]+; compose /opt/immich: [1-9]' "$(field "$RES" apps)"
    okm "healthy after the rollback (it waits for the containers)" 'healthy after rollback' "$(field "$RES" detail)"
    ok  "old version again, photos intact"         "$IO $IO $D0" "$(ienv) $(iver) $(idata)"

    iconf 300
    run_dl "$I"
    ok  "update"                                   "updated" "$(field "$RES" status)"
    ok  "$IV runs, photos intact"                  "$IV $IV $D0" "$(ienv) $(iver) $(idata)"
fi

if want pihole; then
    I=$((BASE + 16))
    say "Pi-hole: CT $I"
    mkct "$I" 'debian-13-standard' pp-e2e-pihole "$STORAGE" 6
    # the official installer; an existing pihole.toml makes it run without dialogs
    gexec "$I" 'set -e; export DEBIAN_FRONTEND=noninteractive; apt-get -qq update; apt-get -qq install -y curl git ca-certificates >/dev/null 2>&1
        mkdir -p /etc/pihole; printf "[dns]\n  upstreams = [ \"9.9.9.9\", \"1.1.1.1\" ]\n" >/etc/pihole/pihole.toml
        curl -fsSL https://raw.githubusercontent.com/pi-hole/pi-hole/master/automated%20install/basic-install.sh -o /root/pi.sh
        bash /root/pi.sh --unattended >/root/pi.log 2>&1 || { tail -n 15 /root/pi.log; exit 1; }
        pihole-FTL --config dns.hosts "[ \"192.0.2.10 nas.pp-e2e\" ]" >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db "insert or ignore into adlist (address, enabled) values ('"'"'https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts'"'"', 1)"
        pihole deny blocked.pp-e2e.example >/dev/null; pihole -g >/dev/null 2>&1' || { info "pihole setup failed"; gexec "$I" "tail -n 5 /root/pi.log; command -v pihole pihole-FTL"; }
    # step core back to the release before: the repository, then that release's own installer in repair mode (it installs the
    # scripts of the checked-out release), as on an install that missed the last update
    gexec "$I" 'set -e; cd /etc/.pihole; git fetch -q --unshallow --tags 2>/dev/null || git fetch -q --tags
        new=$(git describe --abbrev=0 --tags); old=$(git describe --abbrev=0 --tags "$new^"); git reset -q --hard "$old"
        echo "$old $new" >/root/versions
        bash "/etc/.pihole/automated install/basic-install.sh" --repair --unattended >/root/back.log 2>&1 || tail -n 8 /root/back.log
        pihole updatechecker' || info "pihole: could not step back"
    read -r PO PN < <(gexec "$I" 'cat /root/versions')
    info "core $PO -> $PN"
    pcore() { gexec "$I" 'pihole -v | sed -n "s/^Core version is \([^ ]*\).*/\1/p"'; }
    # what must survive: a local DNS record that resolves, an own deny rule that blocks, the blocklist
    pdata() { gexec "$I" 'q() { dig +short +time=3 +tries=2 @127.0.0.1 "$1" A | head -n 1; }; s() { pihole-FTL sqlite3 /etc/pihole/gravity.db "$1"; }
        echo "$(q nas.pp-e2e) $(q blocked.pp-e2e.example) lists=$(s "select count(*) from adlist where enabled=1") deny=$(s "select count(*) from domainlist") $([ "$(s "select count(*) from gravity")" -gt 10000 ] && echo filled)"'; }
    PD="192.0.2.10 0.0.0.0 lists=1 deny=1 filled"
    ok  "setup: core $PO, own data"                "$PO $PD" "$(pcore) $(pdata)"
    okm "discover suggests pihole"                 'pihole' "$(pp discover --guest "$I" 2>&1 | grep APPS)"
    okm "recipe: recognised without settings"     'recipe: Pi-hole \(health checks: 1, data checks: 2\)$' "$(pp guests --dry-run --guest "$I" 2>&1)"
    pconf() { printf '%s\n' 'OS_UPDATE=0' 'APPS=(pihole)' 'CANARIES=("preset:pihole")' 'BISECT=0' "CHECKS=(\"dns:{ip}:nas.pp-e2e\"${1:+ \"$1\"})" >"$W/conf/guests.d/$I.conf"; }

    # pihole -up can't reach GitHub: it fails, but the pihole command still exits 0
    pconf; gexec "$I" 'cp /etc/hosts /etc/hosts.pp; echo "127.0.0.1 github.com" >>/etc/hosts'
    ok  "pihole -up fails with exit code 0 (why the versions are checked)" "0" "$(gexec "$I" 'pihole -up >/dev/null 2>&1; echo $?')"
    run "$I"
    ok  "failed pihole -up -> not reported as updated" "rolled-back" "$(field "$RES" status)"
    okm "the result says so"                       'pihole -up FAILED' "$(field "$RES" apps)"
    gexec "$I" 'mv /etc/hosts.pp /etc/hosts'

    pconf "guest:test \$(git -C /etc/.pihole describe --tags) = $PO"
    sed -i 's/"guest:\(.*\)"/'"'guest:\\1'"'/' "$W/conf/guests.d/$I.conf"   # $ needs single quotes in a config
    run "$I"
    ok  "update that ends unhealthy -> rolled back" "rolled-back" "$(field "$RES" status)"
    okm "the update had really run"                "Core=$PN" "$(field "$RES" apps)"
    ok  "core $PO again, data intact"              "$PO $PD" "$(sleep 5; pcore) $(pdata)"

    pconf
    run "$I"
    ok  "update"                                   "updated" "$(field "$RES" status)"
    ok  "core $PN, data intact"                    "$PN $PD" "$(pcore) $(pdata)"
    run "$I"
    okm "next run: current"                        'pihole current' "$(field "$RES" apps)"
fi

if want helper; then
    I=$((BASE + 17)); HO="" HN=""
    read -r HO HN < <(rel_pair gotify/server any)
    say "community-scripts app (Gotify ${HO:-?} -> ${HN:-?}): CT $I"
    mkct "$I" 'debian-13-standard' pp-e2e-helper
    # laid out as the community script's installer does it, with the release before: /opt/gotify, the unit, the version
    # file and /usr/bin/update. The update itself is the real ct/gotify.sh, pinned by the cooldown.
    gexec "$I" 'set -e; export DEBIAN_FRONTEND=noninteractive; apt-get -qq update; apt-get -qq install -y curl unzip jq sudo >/dev/null 2>&1
        mkdir -p /opt/gotify; cd /opt/gotify; curl -fsSL "https://github.com/gotify/server/releases/download/$0/gotify-linux-amd64.zip" -o /tmp/g.zip
        unzip -q /tmp/g.zip; chmod +x gotify-linux-amd64; rm /tmp/g.zip; echo "${0#v}" >/root/.gotify
        printf "[Unit]\nDescription=Gotify\nAfter=network.target\n[Service]\nWorkingDirectory=/opt/gotify\nExecStart=/opt/gotify/gotify-linux-amd64 serve\nRestart=always\nRestartSec=3\n[Install]\nWantedBy=multi-user.target\n" >/etc/systemd/system/gotify.service
        printf "%s\n" "bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/gotify.sh)\"" >/usr/bin/update; chmod +x /usr/bin/update
        systemctl enable -q --now gotify; for i in $(seq 20); do curl -fsS -m 3 http://127.0.0.1/health >/dev/null 2>&1 && break; sleep 2; done
        t=$(curl -fsS -u admin:admin -F name=e2e http://127.0.0.1/application | jq -r .token)
        for n in 1 2 3; do curl -fsS "http://127.0.0.1/message?token=$t" -F "message=m$n" >/dev/null; done' "$HO" || info "gotify setup failed"
    hver() { gexec "$I" 'curl -fsS -m 5 http://127.0.0.1/version | jq -r .version' 2>/dev/null; }
    hdata() { gexec "$I" 'curl -fsS -m 5 -u admin:admin http://127.0.0.1/message | jq -r "[.messages[].message] | sort | join(\",\")"' 2>/dev/null; }
    ok  "setup: $HO runs with 3 messages"          "${HO#v} m1,m2,m3" "$(hver) $(hdata)"
    # (HELPER_BREAKING=0: whatever the project announces that week must not hold this test's update)
    hconf() { printf '%s\n' 'OS_UPDATE=0' 'APPS=(helper)' 'HELPER_REPO=gotify/server' 'HELPER_VERSION_FILE=/root/.gotify' 'BISECT=0' 'HELPER_BREAKING=0' \
        "CHECKS=(\"http://{ip}/health\"${1:+ \"$1\"})" >"$W/conf/guests.d/$I.conf"; }
    hconf "guest:grep -qx ${HO#v} /root/.gotify"
    run "$I" --dry-run
    okm "dry run names the pinned script"          'would run ct/gotify.sh via cooldown @[0-9a-f]{12}' "$(cat "$LOGF")"
    # the project's real lists: readable, and an app that was not updated for long gets its whole history (Gotify 3, July 2026)
    sed -i 's/^HELPER_BREAKING=0/HELPER_BREAKING=1/' "$W/conf/guests.d/$I.conf"
    run "$I" --dry-run; okm "the real list of breaking changes is readable" 'breaking changes of gotify since [0-9-]+ [0-9:]+: (none|hold)' "$(cat "$LOGF")"
    gexec "$I" 'touch -d "2024-01-01" /root/.gotify'; run "$I" --dry-run; gexec "$I" 'touch /root/.gotify'
    okm "...and so is the app's own"               'breaking changes of gotify since 2023-12-31 [0-9:]+: hold .*pr[0-9]+' "$(cat "$LOGF")"
    hconf "guest:grep -qx ${HO#v} /root/.gotify"
    run "$I"
    ok  "update that ends unhealthy -> rolled back" "rolled-back" "$(field "$RES" status)"
    okm "the update had really run"                "helper: ${HO#v} -> ${HN#v}" "$(field "$RES" apps)"
    ok  "$HO again, messages intact"               "${HO#v} m1,m2,m3" "$(sleep 5; hver) $(hdata)"
    hconf
    run "$I"
    ok  "update"                                   "updated" "$(field "$RES" status)"
    ok  "$HN runs, messages intact"                "${HN#v} m1,m2,m3" "$(hver) $(hdata)"
    run "$I"
    okm "next run: current"                        "helper: ${HN#v} current" "$(field "$RES" apps)"
fi

if want scripts; then
    I=$((BASE + 25)); CS=$W/cs; mkdir -p "$CS"
    say "community scripts, stand-in app: CT $I"
    # GitHub (releases, commits, raw files) from a stand-in on the bridge's address: the guest downloads the script itself
    cat >"$W/csmock.py" <<'PY'
import http.server, json, os, sys, urllib.parse
D, ADDR = sys.argv[1:3]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = urllib.parse.urlsplit(self.path).path.strip("/").split("/")
        read = lambda n: open(os.path.join(D, n)).read().strip()
        try:
            if p[-2:] == ["releases", "latest"]: b = json.dumps({"tag_name": read("latest")})
            elif p[0] == "repos" and p[-1] == "commits": b = json.dumps([{"sha": read("sha")}])
            elif p[0] == "community-scripts" and p[-1] == "ppapp.sh": b = read("ppapp.sh") + "\n"
            elif p[:2] == ["api", "breaking-changes"]: b = read("feed" if p[-1] == "rss" else "list")
            else: raise OSError
        except OSError:
            self.send_error(404); return
        self.send_response(200); self.send_header("Content-Length", str(len(b.encode()))); self.end_headers(); self.wfile.write(b.encode())
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer((ADDR, 0), H)
open(os.path.join(D, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
    BIP=$(ip -4 -o addr show dev "$BRIDGE" | awk '{sub("/.*", "", $4); print $4; exit}')
    python3 -I "$W/csmock.py" "$CS" "$BIP" >/dev/null 2>&1 & GHPID=$!
    for _ in $(seq 1 40); do [ -s "$CS/port" ] && break; sleep 0.25; done
    PP_GITHUB_API=http://$BIP:$(cat "$CS/port"); PP_GITHUB_RAW=$PP_GITHUB_API; PP_SCRIPTS_SITE=$PP_GITHUB_API; export PP_GITHUB_API PP_GITHUB_RAW PP_SCRIPTS_SITE
    # the project's lists of breaking changes: none for this app at first
    brk() { printf '%s' "[${1:+{\"slug\":\"ppapp\",\"pr_number\":$1,\"pr_url\":\"https://github.com/community-scripts/ProxmoxVE/pull/$1\",\"pr_title\":\"ppapp moves out\",\"summary\":\"New directory.\",\"severity\":\"warning\",\"merged_at\":\"$(date -u -d "$2" '+%F %T.000Z')\",\"action\":\"block\",\"pre_update_steps\":[\"Stop your own cron job\"]\}}]" >"$CS/list"; }
    brk; echo "<rss><channel><item><title>Old (other)</title><guid>https://github.com/community-scripts/ProxmoxVE/pull/1</guid><pubDate>$(date -uR -d '-300 days')</pubDate><description>Affected script: other. Severity: warning.</description></item></channel></rss>" >"$CS/feed"
    echo 1.1.0 >"$CS/latest"; printf 'a%.0s' $(seq 40) >"$CS/sha"
    mkct "$I" 'debian-13-standard' pp-e2e-scripts
    gexec "$I" 'set -e; export DEBIAN_FRONTEND=noninteractive; apt-get -qq update; apt-get -qq install -y curl >/dev/null 2>&1
        printf "%s\n" "[Service]" "ExecStart=/bin/sleep infinity" "[Install]" "WantedBy=multi-user.target" >/etc/systemd/system/ppapp.service
        systemctl enable -q --now ppapp; echo 1.0.0 >/root/.app
        printf "%s\n" "export SCRIPT_SLUG=\"ppapp\"" "export UPDATE_SCRIPT_NAME=\"ppapp\"" >/usr/bin/update; chmod +x /usr/bin/update' || info "stand-in app setup failed"
    sconf() { printf '%s\n' "OS_UPDATE=$1" 'APPS=(helper)' 'HELPER_REPO=pp/app' 'HELPER_VERSION_FILE=/root/.app' 'BISECT=0' >"$W/conf/guests.d/$I.conf"; }
    sver() { gexec "$I" 'echo "$(cat /root/.app) $(systemctl is-active ppapp)"' 2>/dev/null; }
    printf '%s\n' 'echo "  ✖️  Container OS debian 13 does not match the recommended debian 14 — skipping update."' \
        'echo "  ✖️  Upgrade the container OS to debian 14 first, then run this update again"; exit 0' >"$CS/ppapp.sh"
    sconf 1; pre=$(pkgsum "$I"); run "$I"
    okm "older OS than the script wants: no failure"  '^(updated|ok)$' "$(field "$RES" status)"
    ok  "...the app stays"                            "helper: stays on 1.0.0, the community scripts did not install 1.1.0; |1.0.0 active" "$(field "$RES" apps)|$(sver)"
    if [ "$(field "$RES" pkgs)" -gt 0 ]; then ok "...and the OS updates stay" "yes" "$([ "$(pkgsum "$I")" != "$pre" ] && echo yes)"; fi
    ok  "...the notice says why, and the way out"     "1" "$(grep -c "NOTICE CT$I .*debian 14 - skipping update.*pve-patchpilot release-upgrade $I" "$LOGF")"
    sconf 0
    echo 'echo "  ✔️  No update available: ppapp (1.0.0) - update held back: each release is tested first"; exit 0' >"$CS/ppapp.sh"; run "$I"
    ok  "held back by the project: no failure"        "ok|helper: stays on 1.0.0, the community scripts hold 1.1.0 back; " "$(field "$RES" status)|$(field "$RES" apps)"
    rm -f "$CS/ppapp.sh"; run "$I"
    ok  "the script is gone: nothing run, no failure" "ok|helper: ct/ppapp.sh not downloaded, nothing changed; " "$(field "$RES" status)|$(field "$RES" apps)"
    ok  "...with a notice"                            "1" "$(grep -c "NOTICE CT$I .*is not there (any more)" "$LOGF")"
    printf '%s\n' 'systemctl stop ppapp; echo "$COMMUNITY_SCRIPTS_CORE_URL" >/root/core-url; echo 1.1.0 >/root/.app; systemctl start ppapp' >"$CS/ppapp.sh"; run "$I"
    ok  "a script that works: updated"                "updated|helper: 1.0.0 -> 1.1.0; |1.1.0 active" "$(field "$RES" status)|$(field "$RES" apps)|$(sver)"
    ok  "...with the pinned scripts"                  "$PP_GITHUB_RAW/community-scripts/core/$(cat "$CS/sha")" "$(gexec "$I" 'cat /root/core-url')"
    echo 1.2.0 >"$CS/latest"; printf '%s\n' 'systemctl stop ppapp; echo "download failed"; exit 1' >"$CS/ppapp.sh"; run "$I"
    ok  "a script that breaks off: rolled back"       "rolled-back|1.1.0 active" "$(field "$RES" status)|$(sleep 3; sver)"
    echo HELPER_SOURCE=upstream >>"$W/conf/guests.d/$I.conf"; gexec "$I" 'echo "echo 1.2.0 >/root/.app" >>/usr/bin/update'; run "$I"
    ok  "HELPER_SOURCE=upstream: the guest's own update command" "updated|helper: 1.1.0 -> 1.2.0; |1.2.0 active" "$(field "$RES" status)|$(field "$RES" apps)|$(sver)"
    # breaking changes. The version file gets an old date, so that the last run of pve-patchpilot counts (with scripts 3 days
    # old), however fast this test is
    gexec "$I" 'echo "echo 1.3.0 >/root/.app; echo \"force=\$var_force_breaking_update\" >/root/force" >>/usr/bin/update; touch -d "10 days ago" /root/.app'
    echo 1.3.0 >"$CS/latest"; brk 7 '-2 days'; run "$I"
    ok  "breaking change: the app waits"              "ok|helper: 1.2.0 -> 1.3.0 blocked (breaking change pr7); |1.2.0 active" "$(field "$RES" status)|$(field "$RES" apps)|$(sver)"
    ok  "...the notice has the steps"                 "1" "$(grep -c "Before the update: Stop your own cron job" "$LOGF")"
    hid=$(pp held | awk '/ppapp moves out/ {print $1; exit}')
    okm "...held ID shows it again"                   "ppapp moves out .*Stop your own cron job.*pull/7" "$(pp held "$hid" 2>&1 | tr '\n' ' ')"
    okm "...approve"                                  "It goes ahead with the next run" "$(pp approve "$hid" 2>&1 | tr '\n' ' ')"; run "$I"
    ok  "approved: updated, the scripts' own stop is off" "updated|1.3.0 active|force=1" "$(field "$RES" status)|$(sver)|$(gexec "$I" 'cat /root/force')"
    sed -i '/^HELPER_SOURCE=/d' "$W/conf/guests.d/$I.conf"; gexec "$I" 'touch -d "10 days ago" /root/.app'
    echo 1.4.0 >"$CS/latest"; brk 8 '-1 day'; run "$I"; hid=$(pp held | awk '/ppapp moves out/ {print $1; exit}')
    ok  "a very recent one, scripts 3 days old: held at once" "helper: 1.3.0 -> 1.4.0 blocked (breaking change pr8); " "$(field "$RES" apps)"
    okm "...approved early: not before the scripts have it" "It goes ahead with the first run after 20[0-9-]+ [0-9:]+\\." "$(pp approve "$hid" 2>&1 | tr '\n' ' ')"; run "$I"
    okm "...and so it is"                             "^helper: 1.3.0 -> 1.4.0 blocked \\(pr8 approved, in the scripts from 20" "$(field "$RES" apps)"
    kill "$GHPID" 2>/dev/null; unset PP_GITHUB_API PP_GITHUB_RAW PP_SCRIPTS_SITE; GHPID=""
fi

if want vendor; then
    D=$((BASE + 10))
    say "vendor packages + restarts after updates: CT $D"
    mkct "$D" 'debian-13-standard' pp-e2e-vendor
    # bring the template up to date and reboot, so the only pending updates are the test packages below
    pct exec "$D" -- sh -c 'DEBIAN_FRONTEND=noninteractive apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq -y full-upgrade >/dev/null 2>&1' ||
        info "template upgrade failed"
    pct reboot "$D" >/dev/null 2>&1; sleep 5
    for _ in $(seq 1 30); do pct exec "$D" -- sh -c 'ip -4 route | grep -q default' 2>/dev/null && break; sleep 2; done
    pct exec "$D" -- bash -c '
set -e
mk() { # name version [repo-dir]  (ppd ships a copy of sleep as its binary)
    d=$(mktemp -d); mkdir -p "$d/DEBIAN"
    printf "Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: pve-patchpilot e2e\n" "$1" "$2" >"$d/DEBIAN/control"
    if [ "$1" = ppd ]; then mkdir -p "$d/usr/lib/pp-e2e"; cp /bin/sleep "$d/usr/lib/pp-e2e/ppd"; fi
    dpkg-deb --build --root-owner-group "$d" "${3:-/root}/$1_$2.deb" >/dev/null; rm -rf "$d"
}
idx() { cd "$1"; for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
        printf "Origin: %s\nLabel: %s\nSuite: %s\nCodename: %s\n" "$2" "$2" "$3" "$3" >Release; }
mkdir -p /opt/pp-vendor /opt/pp-distro
for p in ppvend-server ppvend-web; do mk $p 1.0; mk $p 1.1 /opt/pp-vendor; mk $p 2.0 /opt/pp-vendor; done
mk ppsolo 3.0; mk ppsolo 4.0 /opt/pp-vendor; mk ppd 1.0; mk ppd 1.1 /opt/pp-vendor
mk ppdistro 1.0; mk ppdistro 2.0 /opt/pp-distro
dpkg -i /root/ppvend-server_1.0.deb /root/ppvend-web_1.0.deb /root/ppsolo_3.0.deb /root/ppd_1.0.deb /root/ppdistro_1.0.deb >/dev/null
idx /opt/pp-vendor PPVendor stable; idx /opt/pp-distro Debian pp-distro
echo "deb [trusted=yes] file:/opt/pp-vendor ./" >/etc/apt/sources.list.d/pp-vendor.list
echo "deb [trusted=yes] file:/opt/pp-distro ./" >/etc/apt/sources.list.d/pp-distro.list
printf "[Service]\nExecStart=/usr/lib/pp-e2e/ppd infinity\n[Install]\nWantedBy=multi-user.target\n" >/etc/systemd/system/pp-e2e-ppd.service
systemctl daemon-reload; systemctl enable --now pp-e2e-ppd.service >/dev/null 2>&1' || info "vendor setup failed"
    vver() { pct exec "$D" -- sh -c 'for p in ppvend-server ppvend-web ppsolo ppd ppdistro; do printf "%s " "$(dpkg-query -W -f "\${Version}" $p 2>/dev/null)"; done' | sed 's/ $//'; }
    pinfile() { pct exec "$D" -- sh -c 'ls /etc/apt/preferences.d/ 2>/dev/null | grep -c pve-patchpilot-majors' 2>/dev/null; }
    ppdpid() { pct exec "$D" -- systemctl show -p MainPID --value pp-e2e-ppd.service; }
    ok  "setup: versions 1.0 1.0 3.0 1.0 1.0, service active" "1.0 1.0 3.0 1.0 1.0 active" "$(vver) $(pct exec "$D" -- systemctl is-active pp-e2e-ppd.service)"
    # radar, in-guest parts on real apt output: source packages + versions of the pending updates, OS/runtimes for EOL
    pct exec "$D" -- sh -c 'apt-get -qq update >/dev/null 2>&1'
    RPK=$(PP_STATE_DIR=$W/state PP_CONF_DIR=$W/conf bash -c '. "$1/lib/pve-patchpilot/guests.sh"; gsh "$2" "$RADAR_PKGS_APT_SH"' _ "$REPO" "$D" 2>/dev/null)
    ok  "radar: pending source packages with installed + candidate versions" \
        "ppd 1.0 1.1|ppdistro 1.0 2.0|ppsolo 3.0 4.0|ppvend-server 1.0 2.0|ppvend-web 1.0 2.0" "$(grep -v '^@@os' <<<"$RPK" | sort | paste -sd'|')"
    okm "radar: OS line for the OSV ecosystem"     '^@@os debian 13 13 \(trixie\)' "$(grep '^@@os' <<<"$RPK")"
    REL=$(PP_STATE_DIR=$W/state PP_CONF_DIR=$W/conf bash -c '. "$1/lib/pve-patchpilot/guests.sh"; gsh "$2" "$RADAR_EOL_SH"' _ "$REPO" "$D" 2>/dev/null)
    okm "radar: end-of-life scan finds the OS release" $'^debian\t13\tDebian 13' "$REL"
    printf 'OS_UPDATE=1\nBISECT=0\nVENDOR_MAJOR_GUARD=1\nRESTART_OUTDATED=auto\n' >"$W/conf/guests.d/$D.conf"
    run "$D" --dry-run
    okm "dry run: the vendor major is held"        'vendor major held: ppvend-server ppvend-web 1.0 -> 2.0 \(from PPVendor\); installing 1.1 instead' "$(cat "$LOGF")"
    ok  "dry run: no same-major target: just held" "vendor major held: ppsolo 3.0 -> 4.0 (from PPVendor)" "$(grep -o 'vendor major held: ppsolo.*' "$LOGF")"
    ok  "dry run: no pin written, nothing installed" "0|1.0 1.0 3.0 1.0 1.0" "$(pinfile)|$(vver)"
    pid0=$(ppdpid)
    run "$D"
    ok  "run: updated"                             "updated" "$(field "$RES" status)"
    ok  "run: same-major 1.1 installed, major held, distro package not held" "1.1 1.1 3.0 1.1 2.0" "$(vver)"
    m=$(field "$RES" majors)
    ok  "result names both waiting majors"         "yes yes" "$([[ $m == *"ppvend-server, ppvend-web 1.0 -> 2.0"* ]] && echo yes) $([[ $m == *"ppsolo 3.0 -> 4.0"* ]] && echo yes)"
    okm "notice says how to allow it"              'PKG_ALLOW_MAJOR=\("ppvend\*=2"\) in guests.d/'"$D"'.conf' "$(cat "$LOGF")"
    ok  "pin removed again after the run"          "0" "$(pinfile)"
    okm "the service on the replaced binary was restarted" 'pp-e2e-ppd.service' "$(field "$RES" restarted)"
    ok  "service active, new process, no replaced binary mapped" "active|new|0" \
        "$(pct exec "$D" -- systemctl is-active pp-e2e-ppd.service)|$([ "$(ppdpid)" != "$pid0" ] && echo new || echo same)|$(pct exec "$D" -- sh -c "grep -c '(deleted)' /proc/\$(systemctl show -p MainPID --value pp-e2e-ppd.service)/maps")"
    # the pre-update snapshot is a restore point: the run's temporary pin must not be in it
    pp rollback "$D" --yes >"$W/rollback-vendor.log" 2>&1
    ok  "rollback: back on 1.0, and the restore point has no pin" "1.0 1.0 3.0 1.0 1.0|0" "$(sleep 5; vver)|$(pinfile)"
    # notify-only: never changed, so no pin; its count leaves the held major (ppsolo, no same-major target) out
    printf 'MODE=notify\nOS_UPDATE=1\nVENDOR_MAJOR_GUARD=1\n' >"$W/conf/guests.d/$D.conf"
    run "$D"
    ok  "notify-only: 4 pending (ppsolo's major held), nothing installed, no pin" "notify-only 4|1.0 1.0 3.0 1.0 1.0|0" \
        "$(field "$RES" status) $(field "$RES" pkgs)|$(vver)|$(pinfile)"
    okm "notify-only: no pin written into the guest" '^$' "$(grep 'major-version pin' "$LOGF")"
    printf 'OS_UPDATE=1\nBISECT=0\nVENDOR_MAJOR_GUARD=1\nRESTART_OUTDATED=auto\n' >"$W/conf/guests.d/$D.conf"
    run "$D"
    ok  "updated again after the rollback"         "updated|1.1 1.1 3.0 1.1 2.0" "$(field "$RES" status)|$(vver)"
    printf 'OS_UPDATE=1\nBISECT=0\nVENDOR_MAJOR_GUARD=1\nRESTART_OUTDATED=auto\nPKG_ALLOW_MAJOR=("ppvend*=2")\n' >"$W/conf/guests.d/$D.conf"
    run "$D"
    ok  "PKG_ALLOW_MAJOR=ppvend*=2: 2.0 installed, ppsolo still held" "2.0 2.0 3.0" "$(vver | cut -d' ' -f1-3)"
    ok  "result: only ppsolo waits"                "ppsolo 3.0 -> 4.0" "$(field "$RES" majors)"
    okm "log says the major was allowed"           'vendor package ppvend-server: 1.1 -> 2.0 is a new major, allowed' "$(cat "$LOGF")"
    # stopped guest: the pin must be gone before it is stopped again
    pct shutdown "$D" --timeout 60 >/dev/null 2>&1 || pct stop "$D" >/dev/null 2>&1
    run "$D"
    okm "stopped run: ok/updated, ppsolo held"     '^(ok|updated)$' "$(field "$RES" status)"
    ok  "stopped run: guest stopped again"         "stopped" "$(status_of "$D")"
    pct mount "$D" >/dev/null 2>&1; r=/var/lib/lxc/$D/rootfs
    pf=$(find "$r/etc/apt/preferences.d/" -maxdepth 1 -name '*pve-patchpilot-majors*' 2>/dev/null | grep -c .); sv=$(awk '/^Package: ppsolo$/{p=1} p && /^Version:/{print $2; exit}' "$r/var/lib/dpkg/status")
    pct unmount "$D" >/dev/null 2>&1
    ok  "stopped run: pin removed before the stop, ppsolo held" "0|3.0" "$pf|$sv"
    pct start "$D" >/dev/null 2>&1; sleep 5
    # what waits for you: ppsolo's major; `pve-patchpilot approve` counts like PKG_ALLOW_MAJOR
    hid=$(pp held | awk '/ppsolo 3.0 -> 4.0/ {print $1; exit}')
    okm "held: the waiting major, with an ID"      '^[0-9a-f]{6}$' "$hid"
    okm "approve: recorded"                        "^approved: CT$D pp-e2e-vendor: ppsolo 3.0 -> 4.0 " "$(pp approve "$hid" 2>&1 | head -n 1)"
    run "$D"
    ok  "approved: ppsolo 4.0 installed, nothing waits any more" "4.0||0" "$(vver | cut -d' ' -f3)|$(field "$RES" majors)|$(pp held | grep -c "CT$D ")"
    # VENDOR_MAJOR_GUARD=0: the next major (5.0) goes through without anything. The vendor repo publishes 5.0 the way
    # a real one does: new index *and* new Release (apt keeps its cached index while the Release file is unchanged)
    pct exec "$D" -- bash -c 'set -e; d=$(mktemp -d); mkdir -p "$d/DEBIAN"
        printf "Package: ppsolo\nVersion: 5.0\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: pve-patchpilot e2e\n" >"$d/DEBIAN/control"
        dpkg-deb --build --root-owner-group "$d" /opt/pp-vendor/ppsolo_5.0.deb >/dev/null; rm -rf "$d"; cd /opt/pp-vendor
        for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
        printf "Origin: PPVendor\nLabel: PPVendor\nSuite: stable\nCodename: stable\nDate: %s\nSHA256:\n %s %s Packages\n" \
            "$(LC_ALL=C date -Ru)" "$(sha256sum <Packages | cut -d" " -f1)" "$(stat -c %s Packages)" >Release' ||
        info "ppsolo 5.0 setup failed"
    ok  "setup: the vendor repo now offers ppsolo 5.0" "5.0" \
        "$(pct exec "$D" -- sh -c 'apt-get -qq update >/dev/null 2>&1; apt-cache policy ppsolo' | awk '/Candidate:/ {print $2}')"
    # the pin can't be written (a directory in its place): no update without it, running or stopped
    printf 'OS_UPDATE=1\nBISECT=0\nVENDOR_MAJOR_GUARD=1\n' >"$W/conf/guests.d/$D.conf"
    pct exec "$D" -- mkdir /etc/apt/preferences.d/pve-patchpilot-majors.pref
    run "$D"
    ok  "pin not writable (running): failed, not updated, ppsolo still 4.0" "failed|could not write the major-version pin; not updated|4.0" \
        "$(field "$RES" status)|$(field "$RES" reason)|$(vver | cut -d' ' -f3)"
    pct shutdown "$D" --timeout 60 >/dev/null 2>&1 || pct stop "$D" >/dev/null 2>&1
    run "$D"
    ok  "pin not writable (stopped): failed, stopped again" "failed|could not write the major-version pin; not updated|stopped" \
        "$(field "$RES" status)|$(field "$RES" reason)|$(status_of "$D")"
    pct start "$D" >/dev/null 2>&1; sleep 5
    ok  "pin not writable (stopped): ppsolo still 4.0" "4.0" "$(vver | cut -d' ' -f3)"
    pct exec "$D" -- rmdir /etc/apt/preferences.d/pve-patchpilot-majors.pref
    printf 'OS_UPDATE=1\nBISECT=0\nVENDOR_MAJOR_GUARD=0\n' >"$W/conf/guests.d/$D.conf"
    run "$D"
    ok  "VENDOR_MAJOR_GUARD=0: the next major goes through" "5.0" "$(vver | cut -d' ' -f3)"
fi

if want quadlet; then
    Q=$((BASE + 14))
    say "Quadlet + podman auto-update, rootful and rootless: CT $Q"
    mkct "$Q" 'debian-13-standard' pp-e2e-quadlet "$STORAGE" 8
    # /dev/net/tun: rootless Podman's network (pasta) needs it, and a container has none by default
    modprobe tun 2>/dev/null
    pct set "$Q" --features nesting=1,keyctl=1 --dev0 path=/dev/net/tun,mode=0666 >/dev/null && pct reboot "$Q" >/dev/null 2>&1; sleep 8
    pct exec "$Q" -- sh -c 'DEBIAN_FRONTEND=noninteractive apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y podman uidmap dbus-user-session >/dev/null 2>&1' ||
        info "podman install failed"
    # registry (rootful, back after a restart through podman-restart), three images: v1, v2, v3 exits at start
    pct exec "$Q" -- bash -c '
        set -e; systemctl enable podman-restart.service >/dev/null 2>&1
        printf "[[registry]]\nlocation = \"localhost:5000\"\ninsecure = true\n" >/etc/containers/registries.conf.d/pp-e2e.conf
        podman run -d --restart=always -p 127.0.0.1:5000:5000 --name reg docker.io/library/registry:2 >/dev/null
        for v in 1 2 3; do mkdir -p /srv/q$v; c="[\"httpd\",\"-f\",\"-p\",\"3000\"]"; [ $v = 3 ] && c="[\"false\"]"
            printf "FROM docker.io/library/busybox:1.36\nLABEL v=$v\nCMD $c\n" >/srv/q$v/Dockerfile
            podman build -q -t localhost:5000/ppq:v$v /srv/q$v >/dev/null; done
        podman tag localhost:5000/ppq:v1 localhost:5000/ppq:latest; podman push -q localhost:5000/ppq:latest
        printf "[Container]\nImage=localhost:5000/ppq:latest\nContainerName=web\nAutoUpdate=registry\n[Install]\nWantedBy=multi-user.target\n" >/etc/containers/systemd/web.container
        systemctl daemon-reload; systemctl start web.service
        # rootless: alice with lingering; sub-IDs inside the unprivileged container'"'"'s 65536 IDs; vfs storage (no fuse here).
        # ignore_chown_errors: those IDs are too few for files of nobody (65534), which busybox has
        useradd -m -s /bin/bash alice; sed -i "/^alice:/d" /etc/subuid /etc/subgid; echo alice:10000:50000 >>/etc/subuid; echo alice:10000:50000 >>/etc/subgid
        loginctl enable-linger alice; for _ in $(seq 1 20); do [ -S /run/user/$(id -u alice)/bus ] && break; sleep 1; done
        runuser -u alice -- sh -c "mkdir -p ~/.config/containers/systemd && printf \"[storage]\ndriver = \\\"vfs\\\"\n[storage.options.vfs]\nignore_chown_errors = \\\"true\\\"\n\" >~/.config/containers/storage.conf"
        runuser -u alice -- sh -c "printf \"[Container]\nImage=localhost:5000/ppq:latest\nContainerName=uweb\nAutoUpdate=registry\n[Install]\nWantedBy=default.target\n\" >~/.config/containers/systemd/uweb.container"
        cd / && runuser -u alice -- env XDG_RUNTIME_DIR=/run/user/$(id -u alice) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u alice)/bus \
            sh -c "systemctl --user daemon-reload && systemctl --user start uweb.service"' >"$W/quadlet-setup.log" 2>&1 || { info "quadlet setup failed:"; tail -n 8 "$W/quadlet-setup.log" | sed 's/^/   | /'
            pct exec "$Q" -- sh -c 'ls -l /dev/net/tun; journalctl -n 40 --no-pager -o cat _UID=$(id -u alice)' 2>&1 | cut -c1-300 | sed 's/^/   | /'; }
    sleep 5
    qv() { pct exec "$Q" -- sh -c 'podman inspect -f "{{index .Config.Labels \"v\"}} {{.State.Status}}" web 2>/dev/null | head -n 1'; }
    uv() { pct exec "$Q" -- sh -c 'cd / && runuser -u alice -- env XDG_RUNTIME_DIR=/run/user/$(id -u alice) podman inspect -f "{{index .Config.Labels \"v\"}} {{.State.Status}}" uweb 2>/dev/null | head -n 1'; }
    ok  "setup: rootful Quadlet web on v1, running"   "1 running" "$(qv)"
    ok  "setup: rootless Quadlet alice/uweb on v1, running" "1 running" "$(uv)"
    pct exec "$Q" -- systemctl enable podman-auto-update.timer >/dev/null 2>&1
    disc=$(pp discover --guest "$Q" 2>&1)
    okm "discover suggests podman-auto"              '"podman-auto"|podman-auto' "$disc"
    okm "discover: the timer updates outside the snapshot" 'podman-auto-update.timer is enabled for root' "$disc"
    pct exec "$Q" -- systemctl disable --now podman-auto-update.timer >/dev/null 2>&1
    printf 'OS_UPDATE=0\nAPPS=("podman-auto")\nBISECT=0\n' >"$W/conf/guests.d/$Q.conf"
    # (pushed without moving the local tag: a new image exists only in the registry until the update pulls it)
    pct exec "$Q" -- sh -c 'podman push -q localhost:5000/ppq:v2 localhost:5000/ppq:latest'
    run "$Q" --dry-run
    okm "dry run lists both containers"              'would update web \(localhost:5000/ppq:latest\), alice/uweb \(localhost:5000/ppq:latest\)' "$(field "$RES" apps)"
    ok  "dry run changed nothing"                    "1 running|1 running" "$(qv)|$(uv)"
    run "$Q"
    ok  "new image -> updated"                       "updated" "$(field "$RES" status)"
    okm "apps: both updated"                         'podman auto-update: web \(localhost:5000/ppq:latest\), alice/uweb' "$(field "$RES" apps)"
    ok  "both on v2, running"                        "2 running|2 running" "$(sleep 3; qv)|$(uv)"
    [ "$(field "$RES" status)" = updated ] || sed -n '/podman/p' "$LOGF" | tail -n 8 | sed 's/^/   | /'
    pct exec "$Q" -- sh -c 'podman push -q localhost:5000/ppq:v3 localhost:5000/ppq:latest'
    run "$Q"
    ok  "image that exits at start -> rolled back"   "rolled-back" "$(field "$RES" status)"
    ok  "after rollback: both on v2, running"        "2 running|2 running" "$(sleep 10; qv)|$(uv)"
    unset -f qv uv
fi

if want pbs && [ -z "$PBSTORE" ]; then
    say "pbs: skipped (E2E_PBS_STORAGE not set)"
elif want pbs; then
    B=$((BASE + 13))
    say "backup gate on Proxmox Backup Server storage $PBSTORE: CT $B"
    [ "$(pvesm status --storage "$PBSTORE" 2>/dev/null | awk 'NR == 2 {print $2}')" = pbs ] || { echo "E2E_PBS_STORAGE: $PBSTORE is not a pbs storage" >&2; exit 1; }
    mkct "$B" 'debian-13-standard' pp-e2e-pbs
    gconf() { printf 'BISECT=0\nBACKUP_GATE_DAYS=1\nBACKUP_GATE_VERIFIED=%s\n' "$1" >"$W/conf/guests.d/$B.conf"; }
    pbsdump() { vzdump "$B" --storage "$PBSTORE" --mode snapshot --notes-template "e2e gate test" >"$W/vzdump-pbs.log" 2>&1; }
    gconf 0; pre=$(pkgsum "$B")
    run "$B"
    ok  "no backup at all -> skipped by the gate"    "skipped" "$(field "$RES" status)"
    okm "...says why"                                "^backup gate: no backup at all" "$(field "$RES" reason)"
    ok  "...and changed nothing"                      "$pre" "$(pkgsum "$B")"
    ok  "...with a notice"                            "1" "$(grep -c "NOTICE CT$B pp-e2e-pbs: NOT updated, the backup gate is on" "$LOGF")"
    pbsdump; ok "backup to PBS (rc 0)"                "0" "$?"
    gconf 1
    run "$B"
    ok  "BACKUP_GATE_VERIFIED=1, not verified yet -> skipped" "skipped" "$(field "$RES" status)"
    okm "...says why"                                 "no verified backup in the last 1 day\(s\): 1 recent, 0 failed verification, 1 not verified yet" "$(field "$RES" reason)"
    DS=$(pvesh get "/storage/$PBSTORE" --output-format json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["datastore"])')
    if command -v proxmox-backup-manager >/dev/null; then
        proxmox-backup-manager verify "$DS" >"$W/verify1.log" 2>&1
        ok  "PBS verify of the datastore (rc 0)"      "0" "$?"
        run "$B"
        okm "verified -> updated"                     "^(updated|ok)$" "$(field "$RES" status)"
        okm "...the log names the verified backup"    "backup gate: ok, backup [0-9-]+ on $PBSTORE \(verified\)" "$(grep 'backup gate: ok' "$LOGF")"
        # damage the backup: every chunk in this datastore belongs to this one guest's backups
        DP=$(proxmox-backup-manager datastore show "$DS" --output-format json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["path"])')
        pbsdump; ok "second backup (rc 0)"            "0" "$?"
        find "$DP/.chunks" -type f -size +1k | while read -r c; do printf 'damaged' | dd of="$c" bs=1 seek=64 conv=notrunc status=none; done
        proxmox-backup-manager verify "$DS" --ignore-verified false >"$W/verify2.log" 2>&1
        ok  "PBS verify reports the damage"           "1" "$({ [ $? -ne 0 ] || grep -qiE 'verification failed|verify failed|failed to verify|TASK ERROR' "$W/verify2.log"; } && echo 1)"
        gconf 0
        pre=$(pkgsum "$B")
        run "$B"
        ok  "every recent backup failed verification -> skipped" "skipped" "$(field "$RES" status)"
        okm "...says why"                             "every backup of the last 1 day\(s\) failed verification \(2," "$(field "$RES" reason)"
        ok  "...and changed nothing"                  "$pre" "$(pkgsum "$B")"
        okm "backups: warns about the failed verification" "WARN CT$B pp-e2e-pbs: .*its verification FAILED" "$(pp backups 2>&1 | grep "CT$B ")"
    else
        info "pbs: $PBSTORE is not on this host: the verify and damage steps are skipped"
    fi
    unset -f gconf pbsdump
fi

if want second; then
    T=$((BASE + 24))   # an ID that nobody rolled back in the last hours (this scenario run twice on one host): it would be skipped
    while pvesh get "/nodes/$(hostname)/tasks" --vmid "$T" --since "$(($(date +%s) - 25000))" --output-format json 2>/dev/null | grep -q rollback; do T=$((T + 20)); done
    say "second: CT $T (looked at again, hours after its update)"
    mkct "$T" 'debian-13-standard' pp-e2e-second
    pct exec "$T" -- bash -c '
set -e
# only our own package is updated: always exactly one update, and quick
rm -f /etc/apt/sources.list.d/*; : >/etc/apt/sources.list
cat >/etc/systemd/system/pp-e2e-sleep.service <<U
[Service]
ExecStart=/bin/sleep infinity
[Install]
WantedBy=multi-user.target
U
# fine until /root/crash exists; from then on it runs four seconds, dies and is started again, over and over
cat >/etc/systemd/system/pp-e2e-loop.service <<U
[Unit]
StartLimitIntervalSec=0
[Service]
ExecStart=/bin/sh -c "while [ ! -e /root/crash ]; do sleep 1; done; sleep 4; echo pp-e2e out of luck; exit 1"
Restart=always
RestartSec=100ms
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload; systemctl enable --now pp-e2e-sleep.service pp-e2e-loop.service >/dev/null 2>&1
mk() { # version
    d=$(mktemp -d); mkdir -p "$d/DEBIAN"
    printf "Package: pp-e2e-good\nVersion: %s\nArchitecture: all\nMaintainer: e2e <e2e@localhost>\nDescription: pve-patchpilot e2e test package\n" "$1" >"$d/DEBIAN/control"
    dpkg-deb --build --root-owner-group "$d" "$2" >/dev/null; rm -rf "$d"
}
mkdir -p /opt/pp-repo; mk 1.0 /root/old.deb; mk 2.0 /opt/pp-repo/new.deb; dpkg -i /root/old.deb >/dev/null; cd /opt/pp-repo
for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
echo "deb [trusted=yes] file:/opt/pp-repo ./" >/etc/apt/sources.list.d/pp-e2e.list'
    SD=$W/state/second/$T
    earlier() { python3 -I -c 'import json, sys, time   # as if the update had ended 5.5 hours ago
d = json.load(open(sys.argv[1])); d["end"] = int(time.time()) - 19800; d["start"] = d["end"] - 60; json.dump(d, open(sys.argv[1], "w"))' "$SD/info.json"; }
    found() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["result"], d["text"])' "$SD/result.json" 2>/dev/null || echo none; }
    sent() { find "$W/ntfy" -name '*.json' | wc -l; }
    version() { pct exec "$T" -- dpkg-query -W -f '${Version}' pp-e2e-good; }
    run "$T"; snap=$(field "$RES" snap)
    ok  "second: updated"                          "updated 2.0" "$(field "$RES" status) $(version)"
    ok  "second: how it was, before and after"     "yes" "$(grep -q '^mem [0-9]' "$SD/before" && grep -q '^disk.*/.' "$SD/after" && grep -q pp-e2e-loop "$SD/fp" && echo yes)"
    ok  "second: just updated: not yet"            "1|none" "$(pp second-check 2>&1 | grep -c "$T: updated less than 2 hours ago")|$(found)"
    earlier; n=$(sent); LOGF=$W/second1.log; pp second-check >"$LOGF" 2>&1
    ok  "second: all fine: no message"             "ok fine|0" "$(found)|$(($(sent) - n))"
    ok  "second: looked at once per update"        "1" "$(pp second-check 2>&1 | grep -c '0 guest(s) looked at')"
    info "now things break: a crash loop, a stopped service, memory and the disk filling up"
    # (random data: on ZFS fallocate takes no space at all, and zeros next to none)
    pct exec "$T" -- sh -c 'touch /root/crash; systemctl stop pp-e2e-sleep.service; head -c 1500M /dev/urandom >/root/fill; sync
        systemd-run --quiet --unit pp-e2e-mem sh -c "(head -c 960M /dev/zero; sleep 900) | tail"'
    sleep 25
    info "memory now: $(pct exec "$T" -- free -m | awk 'NR > 1 {printf "%s %s of %s MiB used  ", $1, $3, $2}')"
    LOGF=$W/second2.log; pp second-check --guest "$T" >"$LOGF" 2>&1
    info "$(grep PROBLEM "$LOGF" | sed 's/^ *//; s/^/  | /')"
    att=$(ntfy_att); msg=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["message"])' "${att%.att}.json" 2>/dev/null)
    ok  "second: one message, high priority, with details" "1|high|pve second check: CT$T pp-e2e-second has a problem since its update|details.txt" "$(($(sent) - n))|$(ntfy_meta "$att")"
    okm "second: a service that is gone"           "- lost: service pp-e2e-sleep.service no longer running" "$msg"
    okm "second: a crash loop"                     "- service pp-e2e-loop.service keeps crashing: restarted by itself [0-9]+ times since the update" "$msg"
    okm "second: memory, and what uses it"         "- its memory is nearly full: 9[0-9]% of 1.0 GiB \([0-9]+% before the update\); the largest processes: tail" "$msg"
    okm "second: a disk filling up"                "- disk / fills up: 1.5 GiB more since the update, .* full in about [0-9]+ hours" "$msg"
    okm "second: the way back"                     "pve-patchpilot rollback $T $snap " "$msg"
    ok  "second: details: the log of the crashing service" "yes" "$(grep -q 'pp-e2e out of luck' "$att" 2>/dev/null && echo yes)"
    ok  "second: nothing was changed"              "running|2.0|1" "$(status_of "$T")|$(version)|$(pct listsnapshot "$T" | grep -c -- "$snap")"
    ok  "second: status shows it"                  "1" "$(pp status | grep -cE -- '-> second check .*pp-e2e-loop.service keeps crashing')"
    pp rollback "$T" "$snap" --yes >"$W/second3.log" 2>&1; sleep 5
    ok  "second: rolled back: the old version, and no finding any more" "1.0|none|0" "$(version)|$(found)|$(pp status | grep -c -- '-> second check')"
    run "$T"
    pct exec "$T" -- poweroff 2>/dev/null; for _ in $(seq 1 30); do [ "$(status_of "$T")" = stopped ] && break; sleep 2; done
    pp second-check --guest "$T" >"$W/second4.log" 2>&1
    ok  "second: went down by itself"              "problem it is not running any more, and nobody stopped it from Proxmox" "$(found)"
    pct start "$T"; sleep 8; pct shutdown "$T" --timeout 60 >/dev/null 2>&1; n=$(sent)
    pp second-check --guest "$T" >"$W/second5.log" 2>&1
    ok  "second: stopped by someone: left alone"   "skipped stopped since|0" "$(found)|$(($(sent) - n))"
fi

if want drill; then
    R=$((BASE + 9))
    say "restore drill: CT $R"
    mkct "$R" 'debian-13-standard' pp-e2e-drill
    vzdump "$R" --storage "$BSTORE" --mode snapshot --compress zstd --notes-template "${NOTES}e2e drill" >"$W/vzdump-drill.log" 2>&1 ||
        info "vzdump failed (see $W/vzdump-drill.log)"
    bk=$(pvesh get "/nodes/$(hostname)/storage/$BSTORE/content" --content backup --vmid "$R" --output-format json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["volid"])')
    okm "backups: the guest and its backup are listed" "CT$R pp-e2e-drill" "$(pp backups)"
    pp restore-drill "$R" >"$W/drill1.log" 2>&1
    okm "good backup -> PASS"                      '^PASS: restores and boots, all services, ports and containers of the live guest present' "$(tail -n 1 "$W/drill1.log")"
    ok  "the drill copy is gone again"             "0" "$(pct list | grep -c -- 'pp-e2e-drill-drill')"
    okm "the drill is recorded"                    "	$R	$bk	PASS	" "$(cat "$W/state/drills.tsv")"
    pp restore-drill "$R" --keep >"$W/drill2.log" 2>&1
    kept=$(grep -oE 'kept as CT[0-9]+' "$W/drill2.log" | grep -oE '[0-9]+$')
    if [ -n "$kept" ]; then
        CREATED+=("$kept")
        okm "--keep: offline, not started at boot, tagged" '^(onboot: 0|tags: patchpilot-rehearsal;patchpilot-exclude)$' "$(pct config "$kept" | grep -E '^(onboot|tags):' | head -n 1)"
        ok  "--keep: no network"                   "0" "$(pct config "$kept" | grep -c '^net[0-9]')"
        pct stop "$kept" >/dev/null 2>&1; pct destroy "$kept" --purge >/dev/null 2>&1
    else ok "--keep leaves the copy" "kept" "none"; fi
    # the live guest gets a service the backup doesn't have -> PARTIAL, naming it
    pct exec "$R" -- systemd-run --unit pp-drill-listen python3 -m http.server 7777 >/dev/null 2>&1; sleep 3
    pp restore-drill "$R" >"$W/drill3.log" 2>&1
    okm "live guest has more than the backup -> PARTIAL, naming it" '^PARTIAL: .*missing compared with the live guest: .*7777' "$(tail -n 1 "$W/drill3.log")"
    # a damaged backup file
    f=$(pvesm path "$bk"); cbad=$(dirname "$f")/vzdump-lxc-$R-2000_01_01-00_00_00.tar.zst
    head -c $(( $(stat -c %s "$f") / 2 )) "$f" >"$cbad"
    pp restore-drill "$R" --backup "$BSTORE:backup/$(basename "$cbad")" >"$W/drill4.log" 2>&1
    okm "damaged backup -> FAIL"                   '^FAIL: the backup did not restore' "$(grep -E '^(PASS|PARTIAL|FAIL)' "$W/drill4.log" | tail -n 1)"
    ok  "nothing left behind by the failed restore" "0" "$(pct list | grep -c -- 'pp-e2e-drill-drill')"
    rm -f "$cbad"

    say "links + config history: CT $R"
    gip=$(pct exec "$R" -- sh -c "ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'")
    pct exec "$R" -- sh -c "mkdir -p /opt/app && printf 'API_URL=http://192.168.250.250:8080/api\nSSH_HOST=$gip:22\nDB_URL=postgres://app:e2eSecretPW@192.168.250.250:5432/app\n' >/opt/app/.env"
    L=$(pp links --guest "$R")
    okm "links: dead address explained"            'DEAD http://192.168.250.250:8080 +/opt/app/.env:1 \(API_URL\)  not on any network this host is on' "$L"
    okm "links: a live one is ok"                  "ok   $gip:22 " "$L"
    ok  "links: the password in the same file is never shown" "0" "$(grep -c e2eSecretPW <<<"$L")"
    printf 'OS_UPDATE=0\nBISECT=0\n' >"$W/conf/guests.d/$R.conf"
    run "$R"
    okm "history: first run -> first copy"          'first copy of its config' "$(pp history "$R")"
    pct exec "$R" -- sh -c 'echo "changed by hand" >>/etc/motd; echo "NEW_PASSWORD=e2eSecretPW" >>/opt/app/.env'
    run "$R"
    H=$(pp history "$R")
    okm "history: a hand edit shows as changed since the last run" 'changed since the last run \(by someone or something else\)' "$H"
    okm "history: ...with the files"               $'M\t/etc/motd' "$H"
    D=$(pp history "$R" --diff 1)
    okm "history: the diff shows the new setting, masked" '\+NEW_PASSWORD=<masked:[0-9a-f]{8}>' "$D"
    ok  "history: the password is not in the repository" "0" "$(grep -rc e2eSecretPW "$W/state/history" 2>/dev/null | awk -F: '{s+=$2} END{print s+0}')"
fi

FINISHED=1
say "result: passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
