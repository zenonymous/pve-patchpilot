# shellcheck shell=bash
# common.sh (<prefix>/lib/pve-patchpilot) -- sourced by guests.sh / host.sh / discover.sh

# SPDX-License-Identifier: GPL-3.0-or-later
PP_LIB_DIR=${PP_LIB_DIR:-/usr/local/lib/pve-patchpilot}
PP_CONF_DIR=${PP_CONF_DIR:-/etc/pve-patchpilot}
PP_STATE_DIR=${PP_STATE_DIR:-/var/lib/pve-patchpilot}
PP_LOCK=${PP_LOCK:-/run/pve-patchpilot.lock}
NODE=$(hostname)
export PATH=${PP_TEST_PATH:+$PP_TEST_PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Output of lvs/pvesm/apt/zpool... is parsed: never in a translated locale or with decimal commas (guests: GSH_ENV)
export LANG=C.UTF-8 LC_ALL=C.UTF-8; unset LANGUAGE

# ---- which Proxmox product this host runs: pve (VE), pbs (Backup Server), pmg (Mail Gateway). Proxmox VE wins: a
# Backup Server installed next to it is still a PVE host. On pbs/pmg only the host routine (host, doctor, status,
# check-config) applies: there are no guests. ----
host_product() {
    if command -v pveversion >/dev/null 2>&1; then echo pve
    elif command -v pmgversion >/dev/null 2>&1; then echo pmg
    elif command -v proxmox-backup-manager >/dev/null 2>&1; then echo pbs; fi
}
PRODUCT=${PP_PRODUCT:-$(host_product)}
# product_info KEY [PRODUCT] -> name | tag (notification titles) | pkg (its version) | repo (download.proxmox.com/debian/
# REPO, also the pveXtoY-style checker's prefix) | services (must run after a reboot) | protected (a full-upgrade that
# would remove one is refused)   (pure, unit-tested)
product_info() {
    case "${2:-$PRODUCT}:$1" in
        pve:name) echo "Proxmox VE" ;;            pbs:name) echo "Proxmox Backup Server" ;;  pmg:name) echo "Proxmox Mail Gateway" ;;
        pve:tag|pve:repo) echo pve ;;             pbs:tag|pbs:repo) echo pbs ;;              pmg:tag|pmg:repo) echo pmg ;;
        pve:pkg) echo pve-manager ;;              pbs:pkg) echo proxmox-backup-server ;;     pmg:pkg) echo pmg-api ;;
        pve:services) echo "pve-cluster pvedaemon pveproxy pvestatd" ;;
        pbs:services) echo "proxmox-backup proxmox-backup-proxy" ;;
        pmg:services) echo "pmgproxy pmgdaemon pmgpolicy pmg-smtp-filter postfix" ;;
        pve:protected) echo "proxmox-ve pve-manager qemu-server pve-container pve-cluster pve-qemu-kvm" ;;
        pbs:protected) echo "proxmox-backup-server proxmox-backup" ;;
        pmg:protected) echo "proxmox-mailgateway pmg-api postfix" ;;
        *:tag) echo host ;;
    esac
}
# finds GREP-ARGS < input -> rc 0 if grep finds it. For pipes, instead of `grep -q`: that one stops at the first match, the
# command before it is killed if it still writes, and with pipefail this counts as "not found"
finds() { grep "$@" >/dev/null; }
# services_down -> the product's services that are not running, one per line
services_down() { local s; for s in $(product_info services); do systemctl is-active --quiet "$s" || echo "$s"; done; }
# services_lost DOWN-BEFORE [DOWN-NOW] -> of those down now, the ones that were not down before   (pure with both, unit-tested)
services_lost() {
    local s; for s in ${2-$(services_down)}; do [[ " $1 " == *" $s "* ]] || echo "$s"; done
}
# services_settle DOWN-BEFORE -> services_down (one line) once every service that ran before the reboot runs again; waits
# up to 3 minutes for that: on a slow machine some are still starting when the check after boot looks
services_settle() {
    local n down
    for ((n = 0; ; n++)); do
        down=$(services_down | paste -sd' ')
        { [ -z "$(services_lost "$1" "$down")" ] || [ "$n" -ge 18 ]; } && break
        sleep "${SERVICES_PAUSE:-10}"
    done
    printf '%s' "$down"
}
# units_timed UNIT... -> of these, the ones a timer starts: jobs for set times (a certificate, virus signatures, a report by
# mail). One that fails says something about its server or the internet, not about the host, and it runs again
units_timed() {
    local u; for u; do [[ "$(systemctl show -p TriggeredBy --value "$u" 2>/dev/null) " != *".timer "* ]] || echo "$u"; done
}
# boot_failures < journal lines in JSON -> the units that ended up failed within 15 minutes after the boot   (pure, unit-tested)
boot_failures() {
    python3 -I -c 'import json, sys
for l in sys.stdin:
    try: d = json.loads(l); u, t = d["UNIT"], int(d["__MONOTONIC_TIMESTAMP"])
    except (ValueError, KeyError, TypeError): continue
    if t < 900 * 10**6: print(u)' | sort -u
}
# product_version -> "pve-manager 9.3.1" (the product's main package and its installed version)
product_version() { local p; p=$(product_info pkg); [ -n "$p" ] && printf '%s %s' "$p" "$(dpkg-query -W -f '${Version}' "$p" 2>/dev/null)"; }
# product_major -> the installed major version (9 for PVE 9.x, 4 for PBS 4.x)
product_major() { product_version | awk '{split($2, v, "."); print v[1]}'; }
PT=$(product_info tag)   # notification titles: "pve host: ...", "pbs host: ...", "pmg host: ..."

# ---- defaults (override in /etc/pve-patchpilot/pve-patchpilot.conf) ----
NTFY_URL=""
NTFY_TOKEN=""
NTFY_MAX_BYTES=3900
NOTIFY_BACKENDS=auto        # auto = ntfy if NTFY_URL set, webhook if WEBHOOK_URL set, else pve (else mail) | a list: "ntfy pve webhook mail" | none
MAIL_TO=root                # mail backend: recipient(s), handed to the local sendmail (Backup Server / Mail Gateway hosts)
WEBHOOK_URL=""              # generic JSON POST: {"title","message","priority","severity","tags","host"}
WEBHOOK_AUTH_HEADER=""      # optional extra header, e.g. "Authorization: Bearer <token>"
NOTIFY_ON_NOOP=1
NOTIFY_REPEAT_DAYS=7
NOTIFY_STYLE=nightly        # nightly: a summary after every run | digest: only what needs you now, the rest weekly (DIGEST_DAY)
DIGEST_DAY=Sun
NOTIFY_ATTACH=1             # ntfy: attach the evidence of a failed update
NOTIFY_FALLBACK_URL=""      # undelivered notifications for NOTIFY_FALLBACK_HOURS -> one content-free alert here
NOTIFY_FALLBACK_HOURS=12
NTFY_COMMAND_TOPIC=""; NTFY_BUTTON_TOKEN=""; NTFY_LISTEN_TOKEN=""   # tap-to-approve (held.sh, listen.py)
PING_URL=""                 # nightly guest run: healthchecks.io-style base URL or Uptime Kuma push URL
PING_URL_STOPPED=""         # monthly stopped-guest run
PING_URL_HOST=""            # weekly host run
PING_STYLE=auto             # auto | healthchecks | kuma
KUMA_PUSH_URL=""            # legacy alias for PING_URL
KUMA_URL=""; KUMA_USER=""; KUMA_PASSWORD=""; KUMA_TOKEN=""   # Uptime Kuma: maintenance windows during updates (kuma.sh)
MQTT_URL=""; MQTT_USER=""; MQTT_PASSWORD=""; MQTT_CA=""   # results in Home Assistant, over an MQTT broker (mqtt.sh)
KUMA_WINDOW_MIN=120         # such a window ends by itself after this many minutes
KUMA_HOST_MONITORS=()       # monitors to cover while the host reboots
GITHUB_TOKEN=""             # optional; raises the GitHub API limit from 60 to 5000 req/h
SNAP_PREFIX=patchpilot
KEEP_SNAPSHOTS=5
THIN_POOL=""                # "" = derive from each guest's storage (lvmthin vg/pool, zfspool); set vg/pool to force one pool
THIN_MAX_DATA_PCT=90
THIN_MAX_META_PCT=80
ZFS_MAX_CAP_PCT=85
THIN_WARN_DATA_PCT=80       # early-warning notice (no refusal) from these levels; >= the MAX values disables it
THIN_WARN_META_PCT=70
ZFS_WARN_CAP_PCT=75
STORAGE_MAX_PCT=92          # any other storage (directory/qcow2, NFS, CIFS, Ceph RBD/CephFS, ...): `pvesm status` usage
STORAGE_WARN_PCT=85
FSTRIM=1                    # LXC: run `pct fstrim` right before each snapshot, so freed blocks go back to the pool
VZDUMP_STORAGE=local
VZDUMP_NOTES_PREFIX="pve-patchpilot "  # vzdump fallback backups carry these notes; only those are listed/pruned/rolled back
GUEST_CMD_TIMEOUT=3600
HEALTH_TIMEOUT=180
RETRY_WAIT=60
BOOT_TIMEOUT=180
ORDER_LAST="dns"            # ids and/or the token "dns" (= guests serving the host's /etc/resolv.conf nameservers)
TAG_PREFIX=patchpilot       # PVE tags: <prefix>-exclude | -notify | -security | -last
APP_MAJOR_GUARD=1
SECURITY_RADAR=1            # match installed app versions against their published security advisories; notices; fixes skip PIN_MIN_AGE_DAYS
CVE_LOOKUP=osv              # which CVEs pending OS updates fix: osv (api.osv.dev, source package names + versions only) | off
SECURITY_REPO_CHECK=1       # Debian/Ubuntu guests and the host: warn when apt has no security repository for the running release
EOL_RADAR=1                 # OS releases and runtimes (Node.js, PostgreSQL, ...) past or near their end of life (endoflife.date)
RESTART_OUTDATED=auto       # after an update: restart services that still run replaced code; reboot the guest if PID 1/dbus is affected (auto | units | off)
VENDOR_MAJOR_GUARD=1        # packages from vendor repositories (Jellyfin, ntfy, Docker, PPAs) stay on their major version; a new major is a notice
APT_DISTRO_ORIGINS='^(Debian|Debian Backports|Ubuntu|Devuan|Raspbian)$'   # apt origins (o=) of the distribution itself: never held
DNF_DISTRO_REPOS='^(baseos|appstream|extras|crb|powertools|highavailability|resilientstorage|rt|nfv|sap|saphana|devel|plus|epel.*|fedora|updates.*)$'
IMAGE_MIN_AGE_DAYS=0        # compose: apps: a new image waits until it was first seen this many days ago (0 = off; at most 14 days in all)
COMPOSE_REMOVE_OLD_IMAGES=1 # after compose up: remove images the project used before and nothing uses now
RECIPES=1                   # apps it knows (recipes/): check that they are healthy and count their data, without settings of yours (recipes.sh)
CANARY_MAX_DROP_PCT=5       # data checks (CANARIES in guests.d): a count that drops more than this during an update -> rollback
COMPOSE_PREFLIGHT=1         # before compose up: check each new image still fits its compose file (healthcheck program, user, volumes, ports)
HELPER_SOURCE=cooldown      # cooldown = run community-scripts as of HELPER_COOLDOWN_DAYS ago (pinned SHA); upstream = /usr/bin/update (main)
HELPER_COOLDOWN_DAYS=3
PIN_MIN_AGE_DAYS=""         # default: IMMICH_MIN_AGE_DAYS, else 3
IMMICH_MIN_AGE_DAYS=3
IMMICH_ACK=""
LOCK_WAIT_GUESTS=3600
LOCK_WAIT_HOST=14400
HOST_REBOOT=1
ROOT_UNLOCK_UNATTENDED=0    # 1: an encrypted root unlocks by itself at boot (TPM, Tang/clevis, key file): reboots are not held
NEXT_DEBIAN_CODENAME=""     # "" = derived from the host's codename (next_debian_codename); set to override
ALLOW_CLUSTER=0             # 1 (or --allow-cluster): run on a cluster node, per node (see docs/cluster.md)
CLUSTER_LOCK_WAIT_MIN=90    # cluster: how long a node that needs a reboot waits while another node holds the reboot lock
CLUSTER_LOCK_MAX_H=6        # cluster: a reboot lock older than this is taken over (its node never came back to free it)
SECOND_CHECK=0              # 1: look at updated guests once more, hours later (secondcheck.sh): crash loops, memory, disks; only reports
FINGERPRINT=1               # zero-config health: ports/services/containers/web that worked before must work after
FINGERPRINT_IGNORE=""       # e.g. "port:8080 svc:foo* ctr:bar" (kind:name patterns)
KEEP_FAILED_STATE=1         # on a failed update, snapshot the broken state before rolling back (LVM-thin only)
KEEP_FAILED=1               # failed-state snapshots kept per guest
KEEP_EVIDENCE=5             # diagnostics bundles kept per guest (PP_STATE_DIR/evidence)
NOTES_STATUS=1              # write a status block into each guest's Notes (your own text is kept)
TAG_STATUS=1                # tag guests whose last update failed/rolled back with <TAG_PREFIX>-failed
BISECT=1                    # failed OS update (apt/dnf): find the package(s) that broke it, hold them, apply the rest
BISECT_MAX_ROUNDS=20        # test rounds (each: rollback, install a subset, health check); ~8 per culprit among 100
BISECT_MAX_MINUTES=60
BISECT_MAX_CULPRITS=2       # give up (plain rollback) if more packages than this are needed to explain the failure
QUARANTINE_DAYS=14          # a package version that broke a guest is held back on all guests this long (or until a newer one)
UPDATE_DAYS=""              # days the nightly run updates guests on: "Sat", "Mon-Fri" (empty: every day; updatedays.sh)
TEST_GUESTS=""              # test guests (IDs; or the tag <TAG_PREFIX>-test): updated first, the others wait for them (testfirst.sh)
TEST_DAYS=3                 # ...until a test guest has run a package version this many days and is still healthy (0 = don't wait)
TEST_SECURITY=0             # 1: security updates wait for the test guest too
HOST_ROOT_SNAPSHOT=1        # before a host upgrade: snapshot of / (LVM with free space in its VG, or ZFS root + systemd-boot); dropped after a good boot
HOST_SNAP_MIN_GB=2          # skip the snapshot if less than this is free in the VG (ZFS: in the pool, which must also be < 90 % full)
HOST_SNAP_MAX_GB=16         # snapshot size: min(this, VG free - 1 GB); it only has to hold the blocks the upgrade changes
HOST_CHECKS=()              # your own checks of the host: worked before a host update, fails after its reboot -> rollback (hostchecks.sh)
HOST_CHECK_WAIT=180         # seconds a failing one gets to recover after the reboot
HOST_NET_WAIT=600           # seconds the default router gets to answer again after a host update's reboot, else rollback; 0 = no check (hostnet.sh)
HOST_GUEST_TEST=1           # host update without a reboot: start a throwaway container and VM before and after it; they can't any more -> rollback (guesttest.sh)
HOST_HW_WAIT=180            # seconds a disk, network card or GPU gets to turn up again after that reboot, else rollback; 0 = no check (hosthw.sh)
HOST_ROLLBACK=1             # post-boot check failed and a valid root snapshot exists: merge it back and reboot (then: hold)
HELPER_REVIEW=1             # helper apps: review what changed in the community scripts before running a newer commit
HELPER_BREAKING=1           # helper apps: a breaking change the project announced for the app holds its update until you approved it
METRICS_FILE=auto           # Prometheus textfile: auto = /var/lib/prometheus/node-exporter/pve-patchpilot.prom if that dir exists; "" = off
PATCH_DEBT_DAYS=14          # security updates pending this long on a guest that isn't updated (notify-only, excluded, held) -> notice
POOL_FORECAST_DAYS=21       # notice when a thin pool is on course to reach THIN_MAX_DATA_PCT within this many days (0 = off)
SNAP_BUDGET_GB=0            # >0: per guest, older update snapshots may hold at most this much space alone; oldest dropped first
LINK_CHECK=1                # nightly run: notice when a config reference to a LAN address stops answering
LINK_IGNORE=""              # space-separated file globs or host[:port] the link check leaves out
GUEST_DISK_WARN_PCT=90      # notice when a filesystem in a guest is this full (98%+: urgent); 0 = off
FAILED_UNITS_IGNORE=""      # unit globs left out of the "had already failed before the update" notice
LINK_PATHS=""               # extra files/folders (in the guests) to read for links
HISTORY=1                   # each run copies guests' /etc + app configs (secrets masked) into a local git repository
BACKUP_MAX_AGE_DAYS=8       # doctor/backups: a guest whose newest backup is older than this (while a job covers it) -> warning
BACKUP_GATE_DAYS=0          # >0: a guest is only updated with a backup (a job's or by hand) at most this many days old that did
                            # not fail verification (Proxmox Backup Server); otherwise skipped with a notice. 0 = off
BACKUP_GATE_VERIFIED=0      # 1: ...and that backup must have passed verification (only Proxmox Backup Server verifies)
RESTORE_DRILL=0             # 1: the monthly stopped-guest run restores each guest's newest backup offline and checks it boots
RESTORE_DRILL_MAX_GB=50     # ...for backups up to this size
IP_WATCH=1                  # nightly run: notice when a running guest's address changed (DHCP after a reboot breaks links)
REHEARSE=0                  # 1 (best per guest): rehearse each update on an offline thin clone first (LVM-thin or ZFS, apt/dnf)
KERNEL_TRIAL=1              # after `pve-patchpilot host --setup-kernel-trial`: a new kernel is booted once (UEFI BootNext, systemd-boot one-shot, or GRUB)
                            # and only becomes the default (GRUB, or the proxmox-boot-tool pin) if the check after boot passes
PROTECTED_HOST_PKGS="proxmox-ve pve-manager qemu-server pve-container pve-cluster pve-qemu-kvm"

# conf_load PROFILE FILE -> sets the settings in FILE. Config files are parsed (ppconf.py: strict KEY=value / KEY=(...),
# known keys only, types checked), never executed. rc 2 and CONF_ERR ("file:line: message" lines) on any error.
conf_load() {
    local out
    CONF_ERR=""
    if out=$(python3 -I "$PP_LIB_DIR/ppconf.py" "$1" "$2" 2>&1); then eval "$out"; return 0; fi
    CONF_ERR=$out; return 2
}
CONF_FATAL=""
if [ -r "$PP_CONF_DIR/pve-patchpilot.conf" ] && ! conf_load global "$PP_CONF_DIR/pve-patchpilot.conf"; then
    CONF_FATAL=$CONF_ERR   # reported (and the run stopped) once log/notify exist, at the end of this file
fi
[ -z "$PING_URL" ] && [ -n "$KUMA_PUSH_URL" ] && PING_URL=$KUMA_PUSH_URL
[ -z "$PIN_MIN_AGE_DAYS" ] && PIN_MIN_AGE_DAYS=${IMMICH_MIN_AGE_DAYS:-3}
mkdir -p "$PP_STATE_DIR"

DRY_RUN=${DRY_RUN:-0}
PP_TAG=${PP_TAG:-pve-patchpilot}

log() {
    printf '%s\n' "$*"
    # under systemd stdout already goes to the journal; for manual runs mirror it there
    [ -z "${INVOCATION_ID:-}" ] && [ -z "${PP_TEST:-}" ] && logger -t "$PP_TAG" -- "$*"
    return 0
}
die() { log "ERROR: $*"; exit 1; }

take_lock() { # $1 = wait seconds (0 = non-blocking)
    exec 9>"$PP_LOCK"
    if [ "$1" = 0 ]; then flock -n 9; else flock -w "$1" 9; fi || die "another pve-patchpilot run holds $PP_LOCK"
}

# notify_backends -> the backends to use, one per line   (unit-tested)
notify_backends() {
    local b
    [ "$NOTIFY_BACKENDS" = none ] && return 0
    if [ "$NOTIFY_BACKENDS" != auto ]; then for b in $NOTIFY_BACKENDS; do echo "$b"; done; return 0; fi
    local any=0
    [ -n "$NTFY_URL" ] && { echo ntfy; any=1; }
    [ -n "$WEBHOOK_URL" ] && { echo webhook; any=1; }
    if [ "$any" = 0 ]; then
        if [ -e "${PP_PVE_NOTIFY_PM:-/usr/share/perl5/PVE/Notify.pm}" ]; then echo pve
        elif command -v "${PP_SENDMAIL:-sendmail}" >/dev/null 2>&1; then echo mail; fi   # PBS / PMG: no PVE notification system
    fi
    return 0
}
# pve_severity PRIORITY -> PVE notification severity (ntfy priority names/numbers in; pure, unit-tested)
pve_severity() {
    case $1 in
        urgent|max|5|high|4) echo error ;;
        low|min|1|2)         echo info ;;
        *)                   echo notice ;;
    esac
}
notify() { # title priority tags body [attachment file (ntfy; NOTIFY_ATTACH=1)]
    local title=$1 prio=$2 tags=$3 body=$4 att=${5:-} b backends
    backends=$(notify_backends | paste -sd' ')
    if [ "$DRY_RUN" = 1 ]; then
        log "DRY-RUN: would notify [prio=$prio via=${backends:-none}] $title"
        printf '%s\n' "$body" | sed 's/^/    | /'
        return 0
    fi
    if [ -z "$backends" ]; then
        [ "$NOTIFY_BACKENDS" = none ] && return 0
        log "WARN: no notification backend (set NTFY_URL, WEBHOOK_URL or NOTIFY_BACKENDS in $PP_CONF_DIR/pve-patchpilot.conf); not sent: $title"
        return 0
    fi
    body=$(printf '%s' "$body" | head -c "$NTFY_MAX_BYTES")
    for b in $backends; do
        case $b in
            ntfy)    notify_ntfy "$title" "$prio" "$tags" "$body" "$att" || outbox_put ntfy "$title" "$prio" "$tags" "$body" ;;
            pve)     notify_pve "$title" "$prio" "$body" ;;
            webhook) notify_webhook "$title" "$prio" "$tags" "$body" || outbox_put webhook "$title" "$prio" "$tags" "$body" ;;
            mail)    notify_mail "$title" "$prio" "$body" ;;
            *)       log "WARN: unknown notification backend '$b' (NOTIFY_BACKENDS)" ;;
        esac
    done
    return 0
}
notify_ntfy() { # title priority tags body [attachment] -> rc 1 if not delivered (the caller spools it)
    if [ -z "$NTFY_URL" ]; then log "WARN: ntfy backend selected but NTFY_URL is empty; not sent: $1"; return 0; fi
    local auth=() q
    [ -n "$NTFY_TOKEN" ] && auth=(-H "Authorization: Bearer $NTFY_TOKEN")
    # with an attachment the file is the request body; title/message/... go in the query (the message keeps its
    # newlines that way). A server without attachment-cache-dir refuses it: then the plain message is sent.
    if [ -n "${5:-}" ] && [ -s "$5" ] && [ "${NOTIFY_ATTACH:-1}" = 1 ]; then
        q=$(python3 -I -c 'import sys, urllib.parse as u
print(u.urlencode({"title": sys.argv[1], "priority": sys.argv[2], "tags": sys.argv[3], "message": sys.argv[4][:3500], "filename": sys.argv[5]}))' \
            "$1" "$2" "$3" "$4" "${6:-details.txt}")
        if curl -fsS -m 60 "${auth[@]}" -T "$5" "$NTFY_URL?$q" >/dev/null 2>&1; then return 0; fi
        log "WARN: ntfy did not take the attachment (base-url and attachment-cache-dir set in its server.yml?); sending the message without it"
    fi
    printf '%s' "$4" |
        curl -fsS -m 20 --retry 3 "${auth[@]}" -H "Title: $1" -H "Priority: $2" \
            -H "Tags: $3" --data-binary @- "$NTFY_URL" >/dev/null && return 0
    log "WARN: ntfy delivery failed for: $1"; return 1
}
# PVE-native: hands the message to PVE's notification system (Datacenter -> Notifications), so it reaches
# whatever targets the admin configured (mail, Gotify, webhook, ...). Matchers can select it with
# "match-field exact:type=pve-patchpilot"; severity follows the priority (pve_severity).
PVE_TEMPLATE=pve-patchpilot
pve_templates_ensure() { # creates <PP_PVE_DIR>/notification-templates/default/pve-patchpilot-{subject,body}.txt.hbs if missing
    local d="$PP_PVE_DIR/notification-templates/default"
    [ -e "$d/$PVE_TEMPLATE-subject.txt.hbs" ] && [ -e "$d/$PVE_TEMPLATE-body.txt.hbs" ] && return 0
    mkdir -p "$d" && printf '{{ title }}\n' >"$d/$PVE_TEMPLATE-subject.txt.hbs" && printf '{{ body }}\n' >"$d/$PVE_TEMPLATE-body.txt.hbs"
}
notify_pve() { # title priority body
    pve_templates_ensure || { log "WARN: cannot create PVE notification templates in $PP_PVE_DIR; not sent: $1"; return 0; }
    printf '%s' "$3" | AUN_SEV=$(pve_severity "$2") AUN_TITLE=$1 AUN_JOB=$PP_TAG AUN_TPL=$PVE_TEMPLATE perl -MPVE::Notify -e '
        local $/; my $body = <STDIN>;
        my $d = PVE::Notify::common_template_data();
        $d->{title} = $ENV{AUN_TITLE}; $d->{body} = $body;
        PVE::Notify::notify($ENV{AUN_SEV}, $ENV{AUN_TPL}, $d,
            { type => "pve-patchpilot", job => $ENV{AUN_JOB}, hostname => $d->{hostname} });' >/dev/null 2>&1 ||
        log "WARN: PVE notification failed for: $1"
}
# mail_message TITLE PRIORITY BODY TO -> an RFC 5322 message for sendmail -t   (pure, unit-tested)
mail_message() {
    python3 -I -c 'import sys, socket
from email.message import EmailMessage
t, p, b, to = sys.argv[1:5]
m = EmailMessage(); m["To"] = to; m["From"] = "pve-patchpilot <root@" + socket.getfqdn() + ">"; m["Subject"] = t
if p in ("urgent", "max", "5", "high", "4"): m["X-Priority"] = "1"; m["Importance"] = "high"
m["X-Mailer"] = "pve-patchpilot"; m.set_content(b + "\n")
sys.stdout.write(m.as_string())' "$1" "$2" "$3" "$4"
}
notify_mail() { # title priority body
    mail_message "$1" "$2" "$3" "$MAIL_TO" | "${PP_SENDMAIL:-sendmail}" -t -oi >/dev/null 2>&1 || log "WARN: mail delivery failed for: $1"
}
# webhook_json TITLE PRIORITY TAGS BODY -> JSON payload   (pure, unit-tested)
webhook_json() {
    python3 -I -c 'import json,sys,socket
t,p,g,b,s=sys.argv[1:6]
print(json.dumps({"title":t,"message":b,"priority":p,"severity":s,"tags":[x for x in g.split(",") if x],"host":socket.gethostname()}))' \
        "$1" "$2" "$3" "$4" "$(pve_severity "$2")"
}
notify_webhook() {
    if [ -z "$WEBHOOK_URL" ]; then log "WARN: webhook backend selected but WEBHOOK_URL is empty; not sent: $1"; return 0; fi
    local h=()
    [ -n "$WEBHOOK_AUTH_HEADER" ] && h=(-H "$WEBHOOK_AUTH_HEADER")
    webhook_json "$1" "$2" "$3" "$4" |
        curl -fsS -m 20 --retry 3 "${h[@]}" -H 'Content-Type: application/json' --data-binary @- "$WEBHOOK_URL" >/dev/null && return 0
    log "WARN: webhook delivery failed for: $1"; return 1
}

# ---- outbox: a notification that could not be delivered is kept and sent again later ----
# The notification server may be down (ntfy runs in a guest on this host, and this tool updates it). Undelivered
# messages wait in $PP_STATE_DIR/outbox and go out at the start of the next run, marked "(delayed from ...)". When they
# keep failing for NOTIFY_FALLBACK_HOURS and NOTIFY_FALLBACK_URL is set (e.g. a long random ntfy.sh topic), one
# content-free alert goes there: "N notification(s) undelivered since ..." (no guest names, no details).
OUTBOX=$PP_STATE_DIR/outbox
outbox_put() { # backend title priority tags body
    [ "$DRY_RUN" = 1 ] || [ "${OUTBOX_SENDING:-0}" = 1 ] && return 0
    mkdir -p "$OUTBOX" && chmod 700 "$OUTBOX"
    python3 -I -c 'import json, sys, time
json.dump({"backend": sys.argv[2], "title": sys.argv[3], "prio": sys.argv[4], "tags": sys.argv[5], "body": sys.argv[6], "time": int(time.time())},
          open(sys.argv[1], "w"))' "$OUTBOX/$(date +%s)-$$-$RANDOM.json" "$@" && log "  kept in the outbox, sent again with the next run: $2"
}
outbox_count() { find "$OUTBOX" -maxdepth 1 -name '*.json' 2>/dev/null | grep -c .; }
outbox_flush() { # -> resend what waits; content-free fallback alert when it keeps failing
    local f b t p g body tm n
    [ -d "$OUTBOX" ] && [ "$DRY_RUN" != 1 ] || return 0
    for f in $(find "$OUTBOX" -maxdepth 1 -name '*.json' 2>/dev/null | sort); do
        { IFS= read -r b; IFS= read -r t; IFS= read -r p; IFS= read -r g; IFS= read -r tm; body=$(cat); } < <(python3 -I -c 'import json, sys, time
d = json.load(open(sys.argv[1]))
print(d["backend"]); print(d["title"]); print(d["prio"]); print(d["tags"]); print(time.strftime("%d.%m %H:%M", time.localtime(d["time"]))); print(d["body"], end="")' "$f" 2>/dev/null) || { rm -f "$f"; continue; }
        case $b in
            ntfy)    OUTBOX_SENDING=1 notify_ntfy "$t (delayed from $tm)" "$p" "$g" "$body" ;;
            webhook) OUTBOX_SENDING=1 notify_webhook "$t (delayed from $tm)" "$p" "$g" "$body" ;;
            *) true ;;
        esac && rm -f "$f"
    done
    n=$(outbox_count)
    if [ "$n" = 0 ]; then rm -f "$OUTBOX/.fallback-sent"; return 0; fi
    [ -n "${NOTIFY_FALLBACK_URL:-}" ] && [ ! -e "$OUTBOX/.fallback-sent" ] || return 0
    f=$(find "$OUTBOX" -maxdepth 1 -name '*.json' | sort | head -n 1)
    [ -n "$(find "$f" -mmin "+$(( ${NOTIFY_FALLBACK_HOURS:-12} * 60 ))" 2>/dev/null)" ] || return 0
    if curl -fsS -m 20 -H "Title: pve-patchpilot on $(hostname): notifications failing" -H "Priority: high" \
            --data-binary "$n notification(s) could not be delivered since $(date -r "$f" '+%Y-%m-%d %H:%M'). Check the notification server." \
            "$NOTIFY_FALLBACK_URL" >/dev/null 2>&1; then
        : >"$OUTBOX/.fallback-sent"; log "notifications failing: fallback alert sent ($n waiting)"
    fi
}

# ---- dead-man's-switch pings ----
# ping_plan URL EVENT(start|success|fail) -> prints "METHOD URL" (or nothing) ; pure, unit-tested
ping_plan() {
    local url=$1 ev=$2 style=$PING_STYLE
    [ -z "$url" ] && return 0
    if [ "$style" = auto ]; then
        case $url in */api/push/*) style=kuma ;; *) style=healthchecks ;; esac
    fi
    url=${url%%\?*}; url=${url%/}
    case $style:$ev in
        healthchecks:start)   echo "GET $url/start" ;;
        healthchecks:success) echo "POST $url" ;;
        healthchecks:fail)    echo "POST $url/fail" ;;
        kuma:success)         echo "GET $url?status=up" ;;
        kuma:fail)            echo "GET $url?status=down" ;;
        kuma:start)           ;;
    esac
}
ping_send() { # URL EVENT MSG
    local p method u
    p=$(ping_plan "$1" "$2"); [ -z "$p" ] && return 0
    method=${p%% *}; u=${p#* }
    if [ "$DRY_RUN" = 1 ]; then log "DRY-RUN: would ping $method ${u%%\?*} ($2)"; return 0; fi
    if [ "$method" = POST ]; then
        printf '%s' "$3" | head -c 9000 | curl -fsS -m 15 --retry 2 --data-binary @- "$u" >/dev/null
    else
        case $u in *\?*) curl -fsS -m 15 --retry 2 -G --data-urlencode "msg=$(head -n 1 <<<"$3" | cut -c1-200)" "$u" >/dev/null ;;
                   *)    curl -fsS -m 15 --retry 2 "$u" >/dev/null ;; esac
    fi || log "WARN: ping ($2) failed"
}

# notify_due KEY -> 0 if a notify-only item should be (re)announced now; records it unless dry-run
notify_due() {
    local key=$1 f=$PP_STATE_DIR/notified.tsv now last
    now=$(date +%s)
    last=$(awk -F'\t' -v k="$key" '$1==k{print $2}' "$f" 2>/dev/null | tail -n1)
    if [ -n "$last" ] && [ $((now - last)) -lt $((NOTIFY_REPEAT_DAYS * 86400)) ]; then return 1; fi
    [ "$DRY_RUN" = 1 ] && return 0
    { awk -F'\t' -v k="$key" '$1!=k' "$f" 2>/dev/null; printf '%s\t%s\n' "$key" "$now"; } >"$f.tmp" && mv "$f.tmp" "$f"
    return 0
}

# short_error < an error message -> its first line, short enough for a notification: addresses without path and login, no
# quotes or backslashes (it goes into result lines)   (pure, unit-tested)
short_error() {
    head -n 1 | sed -E 's#(https?://)([^/@ ]*@)?([^/ ]+)/[^ ]*#\1\3#g; s/["\\]//g; s/[[:space:]]+/ /g; s/ $//
                       s/ \([0-9a-fA-F.]*[.:][0-9a-fA-F.:]+\)//g; s/(connect \([0-9]+: [^)]*\)).*/\1/' | cut -c1-200
}

# pct_level VALUE WARN MAX -> ok | warn | over   (pure, unit-tested; decimals allowed)
pct_level() { awk -v v="$1" -v w="$2" -v m="$3" 'BEGIN{print (v>=m) ? "over" : (v>=w) ? "warn" : "ok"}'; }

# pool_ok KIND NAME -> rc 0 if below the refusal thresholds; sets POOL_MSG, and POOL_WARN (text) when at/over a
# warning threshold but still below the refusal one (POOL_WARN="" otherwise)
pool_ok() {
    local d m c ld lm
    POOL_WARN=""
    case $1 in
        lvmthin)
            read -r d m < <(lvs --noheadings --nosuffix -o data_percent,metadata_percent "$2" 2>/dev/null | tr ',' '.')
            if [ -z "$d" ]; then POOL_MSG="thin pool $2 not found"; return 0; fi
            POOL_MSG="thin pool $2 data=${d}% meta=${m}%"
            ld=$(pct_level "$d" "$THIN_WARN_DATA_PCT" "$THIN_MAX_DATA_PCT"); lm=$(pct_level "${m:-0}" "$THIN_WARN_META_PCT" "$THIN_MAX_META_PCT")
            if [ "$ld" = over ] || [ "$lm" = over ]; then return 1; fi
            [ "$ld" = warn ] && POOL_WARN="thin pool $2 data at ${d}% (warning from ${THIN_WARN_DATA_PCT}%, updates refused from ${THIN_MAX_DATA_PCT}%)"
            [ "$lm" = warn ] && POOL_WARN+="${POOL_WARN:+; }thin pool $2 metadata at ${m}% (warning from ${THIN_WARN_META_PCT}%, updates refused from ${THIN_MAX_META_PCT}%)"
            return 0 ;;
        zfs)
            c=$(zpool list -Hp -o capacity "$2" 2>/dev/null | tr -d '%')
            if [ -z "$c" ]; then POOL_MSG="zpool $2 not found"; return 0; fi
            POOL_MSG="zpool $2 capacity=${c}%"
            case $(pct_level "$c" "$ZFS_WARN_CAP_PCT" "$ZFS_MAX_CAP_PCT") in
                over) return 1 ;;
                warn) POOL_WARN="zpool $2 at ${c}% (warning from ${ZFS_WARN_CAP_PCT}%, updates refused from ${ZFS_MAX_CAP_PCT}%)" ;;
            esac
            return 0 ;;
        pvesm)   # every other storage type, as PVE itself reports it (Ceph: the pool's share of the cluster's free space)
            read -r c d < <(pvesm status --storage "$2" 2>/dev/null | awk 'NR==2 {print $3, ($4 > 0 ? sprintf("%.1f", $5 * 100 / $4) : "")}')
            if [ "$c" != active ] || [ -z "$d" ]; then POOL_MSG="storage $2: no usage reported (${c:-not found})"; return 0; fi
            POOL_MSG="storage $2 used=${d}%"
            case $(pct_level "$d" "$STORAGE_WARN_PCT" "$STORAGE_MAX_PCT") in
                over) return 1 ;;
                warn) POOL_WARN="storage $2 at ${d}% (warning from ${STORAGE_WARN_PCT}%, updates refused from ${STORAGE_MAX_PCT}%)" ;;
            esac
            return 0 ;;
        *) POOL_MSG="storage type $2: no pool guard"; return 0 ;;
    esac
}
# storage_pool_spec STORAGE_ID -> "lvmthin vg/pool" | "zfs pool" | "pvesm STORAGE_ID" (any other type) | "none <type>"
storage_pool_spec() {
    pvesh get "/storage/$1" --output-format json 2>/dev/null | python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: print("none unknown"); sys.exit()
t=d.get("type")
if t=="lvmthin": print("lvmthin", d["vgname"]+"/"+d["thinpool"])
elif t=="zfspool": print("zfs", d["pool"].split("/")[0])
elif t and t != "pbs": print("pvesm", d.get("storage") or sys.argv[1])
else: print("none", t or "unknown")' "$1"
}
# zfs_storage_dataset STORAGE_ID -> the dataset a zfspool storage keeps its volumes in (e.g. rpool/data)
zfs_storage_dataset() {
    pvesh get "/storage/$1" --output-format json 2>/dev/null | python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit()
if d.get("type")=="zfspool": print(d.get("pool",""))'
}
# storage_type STORAGE_ID -> PVE storage type (dir, lvmthin, zfspool, rbd, pbs, ...), empty if unknown
storage_type() { pvesh get "/storage/$1" --output-format json 2>/dev/null | python3 -I -c 'import json,sys
try: print(json.load(sys.stdin).get("type",""))
except Exception: pass'; }
# guest_storages ID -> unique storage ids of rootfs/mpN volumes (bind mounts skipped)
guest_storages() {
    g_cfg "$1" | grep -v 'media=cdrom' |
        sed -nE 's/^(rootfs|mp[0-9]+|(scsi|virtio|sata|ide)[0-9]+|efidisk0|tpmstate0): ([^,]+).*/\3/p' |
        grep -v '^/' | grep -vx none | cut -d: -f1 | sort -u
}
# root_unlock_prompt -> rc 0 (UNLOCK_WHY set) if booting this host waits for someone to type a passphrase: a ZFS root
# whose encryption root has keylocation=prompt, or a root on LUKS whose crypttab entry has no key file. An automatic
# reboot would hang there; ROOT_UNLOCK_UNATTENDED=1 says it unlocks by itself (TPM, Tang/clevis, a key in the initramfs).
root_unlock_prompt() {
    local src fs er kl n key
    UNLOCK_WHY=""
    [ "${ROOT_UNLOCK_UNATTENDED:-0}" = 1 ] && return 1
    read -r src fs < <(findmnt -n -o SOURCE,FSTYPE / 2>/dev/null)
    src=${src%%\[*}   # btrfs: /dev/mapper/NAME[/@SUBVOLUME]
    if [ "$fs" = zfs ]; then
        er=$(zfs get -H -o value encryptionroot "$src" 2>/dev/null)
        [ -n "$er" ] && [ "$er" != - ] || return 1
        kl=$(zfs get -H -o value keylocation "$er" 2>/dev/null)
        [ "$kl" = prompt ] || return 1
        UNLOCK_WHY="the root dataset $src is encrypted and $er asks for its passphrase at boot"; return 0
    fi
    for n in $(lsblk -n -s -o NAME,TYPE "$src" 2>/dev/null | awk '$2 == "crypt" {sub(/^[^[:alnum:]]+/, "", $1); print $1}'); do
        key=$(awk -v n="$n" '$1 == n {print $3}' "${PP_CRYPTTAB:-/etc/crypttab}" 2>/dev/null)
        case $key in ""|none|-) UNLOCK_WHY="the root filesystem is on the encrypted device $n, unlocked with a passphrase at boot (/etc/crypttab)"; return 0 ;; esac
    done
    return 1
}
# storage_dir STORAGE -> the folder of a directory storage (its disks are files in it), or nothing
storage_dir() {
    pvesh get "/storage/$1" --output-format json 2>/dev/null | python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit()
if d.get("type")=="dir": print(d.get("path",""))'
}
# path_locked_key PATH -> "dataset<TAB>encryption root" if PATH is on a ZFS dataset (the one with the longest mountpoint
# above it) whose key is not loaded; nothing otherwise
path_locked_key() {
    zfs list -H -t filesystem -o name,mountpoint,keystatus,encryptionroot 2>/dev/null | awk -F'\t' -v p="${1%/}/" '
        $2 ~ /^\// { m = $2; sub(/\/$/, "", m); m = m "/"; if (index(p, m) == 1 && length(m) >= best) { best = length(m); st = $3; d = $1 "\t" $4 } }
        END { if (st == "unavailable") print d }'
}
# guest_locked_keys ID -> "dataset (key of ENCRYPTIONROOT not loaded)" per ZFS volume, directory-storage volume or bind
# mount of the guest whose encryption key is not loaded (an encrypted data dataset whose key is loaded by hand after
# boot): the guest can't start until then, or would start on an empty folder
guest_locked_keys() {
    local st vol ds root
    while IFS=: read -r st vol; do
        if [[ $st == /* ]]; then ds=""; vol=$st; else ds=$(zfs_storage_dataset "$st"); vol=${vol##*/}; fi   # (linked clone: base-.../vm-...)
        if [ -z "$ds" ]; then
            [[ $st == /* ]] || vol=$(storage_dir "$st"); [ -n "$vol" ] || continue
            IFS=$'\t' read -r ds root < <(path_locked_key "$vol") || continue
            printf '%s (key of %s not loaded)\n' "$ds" "${root:-?}"; continue
        fi
        [ "$(zfs get -H -o value keystatus "$ds/$vol" 2>/dev/null)" = unavailable ] || continue
        root=$(zfs get -H -o value encryptionroot "$ds/$vol" 2>/dev/null)
        printf '%s (key of %s not loaded)\n' "$ds/$vol" "${root:-?}"
    done < <(g_cfg "$1" | sed '/^\[/,$d' | grep -v 'media=cdrom' |
             sed -nE 's/^(rootfs|mp[0-9]+|(scsi|virtio|sata|ide)[0-9]+|efidisk0|tpmstate0): ([^,]+).*/\3/p' | grep -E '^/|:')
}
# key_roots < guest_locked_keys output -> the unique encryption roots, space-separated   (pure)
key_roots() { sed -nE 's/.*\(key of (.*) not loaded\)$/\1/p' | sort -u | paste -sd' '; }
# guest_pools_ok ID -> rc 1 if any pool backing the guest is over its limit; sets THIN_MSG, and POOL_WARNS
# (one "KIND:NAME<TAB>text" line per pool at a warning level; empty if none)
guest_pools_ok() {
    local s kind name rc=0 msg=""
    POOL_WARNS=""
    if [ -n "$THIN_POOL" ]; then
        pool_ok lvmthin "$THIN_POOL"; rc=$?; THIN_MSG=$POOL_MSG
        [ -n "$POOL_WARN" ] && POOL_WARNS="lvmthin:$THIN_POOL"$'\t'"$POOL_WARN"
        return $rc
    fi
    for s in $(guest_storages "$1"); do
        read -r kind name < <(storage_pool_spec "$s")
        pool_ok "$kind" "$name" || rc=1
        [ -n "$POOL_WARN" ] && POOL_WARNS+="${POOL_WARNS:+$'\n'}$kind:$name"$'\t'"$POOL_WARN"
        msg+="${msg:+; }$s: $POOL_MSG"
    done
    THIN_MSG=${msg:-no pool-backed volumes}
    return $rc
}
# lvm_noise_filter -- drop LVM's routine thin-provisioning warnings (printed on every snapshot); the pool guard
# watches real usage, and thin_provision_lines reports overcommit once per run   (pure, unit-tested)
lvm_noise_filter() {
    sed -E '/WARNING: (You have not turned on protection against thin pools running out of space|Set activation\/thin_pool_autoextend_threshold below 100|Sum of all thin volume sizes .* exceeds the size of (thin pool|the thin pool|whole volume group))/d'
}
# lvm_quiet CMD... -- run CMD, re-emit its output on stderr minus lvm_noise_filter lines, keep its exit code
lvm_quiet() {
    local out rc
    out=$("$@" 2>&1); rc=$?
    [ -n "$out" ] && lvm_noise_filter <<<"$out" >&2
    return $rc
}
# thin_provision_calc -- stdin: "P|vg|pool|size|data%" (thin pools) and "V|vg|pool_lv|size" (all LVs), bytes;
# prints "thin pool VG/POOL: X provisioned on Y (N.Nx), data D%" per pool   (pure, unit-tested)
thin_provision_calc() {
    awk -F'|' 'function h(b,  u,i){split("B KiB MiB GiB TiB PiB",u," "); i=1; while (b>=1024 && i<6) {b/=1024; i++}; return sprintf("%.2f %s", b, u[i])}
        $1=="P" && $4>0 {p[$2"/"$3]=$4; d[$2"/"$3]=$5; o[++n]=$2"/"$3}
        $1=="V" && $3!="" {v[$2"/"$3]+=$4}
        END{for (i=1; i<=n; i++) {k=o[i]; printf "thin pool %s: %s provisioned on %s (%.1fx), data %s%%\n", k, h(v[k]+0), h(p[k]), (v[k]+0)/p[k], d[k]}}'
}
thin_provision_lines() {
    { lvs --noheadings --units b --nosuffix --separator '|' -S segtype=thin-pool -o vg_name,lv_name,lv_size,data_percent 2>/dev/null | sed 's/^ *//; s/^/P|/'
      lvs --noheadings --units b --nosuffix --separator '|' -o vg_name,pool_lv,lv_size 2>/dev/null | sed 's/^ *//; s/^/V|/'; } | tr -d ' ' | thin_provision_calc
}
thin_pool_ok() { pool_ok lvmthin "${THIN_POOL:-pve/data}"; local rc=$?; THIN_MSG=$POOL_MSG; return $rc; }  # legacy

# pinned_kernel < `proxmox-boot-tool kernel list` -> the kernel the next boot will use if one is pinned, else nothing.
# The version may be on the same line as the heading or on the next; a next-boot pin wins over a permanent one. (pure, unit-tested)
pinned_kernel() {
    awk 'function val(s) { sub(/^[^:]*:[ \t]*/, "", s); return s }
         want { if ($0 ~ /[0-9]/) { v[want] = $1 }; want = ""; next }
         /^Kernel pinned on next-boot:/ { x = val($0); if (x ~ /[0-9]/) v["next"] = x; else want = "next"; next }
         /^Pinned kernel:/              { x = val($0); if (x ~ /[0-9]/) v["pin"] = x; else want = "pin"; next }
         END { if ("next" in v) print v["next"]; else if ("pin" in v) print v["pin"] }'
}
# ---- Prometheus metrics (node_exporter textfile collector) ----
# metrics_text RUN RESULTS-FILE NOW [PREVIOUS-FILE [KNOWN-IDS]] -> textfile lines for this run (pure, unit-tested).
# The host, nightly and stopped-guests runs share one file: what PREVIOUS-FILE holds for the other runs is kept (their
# run="..." series, and the per-guest series of guests this run did not report, unless KNOWN-IDS, space-separated,
# says the guest no longer exists). Quarantine and pool gauges are left out: metrics_write adds them fresh.
# A guest's last-success time (status updated or ok) carries over from PREVIOUS-FILE while its runs fail; the host_*
# series come from the host run's line and are kept by the other runs.
metrics_text() {
    python3 -I - "$@" <<'PY'
import os, re, shlex, sys
run, results, now = sys.argv[1:4]
prev = sys.argv[4] if len(sys.argv) > 4 else ""
known = set(sys.argv[5].split()) if len(sys.argv) > 5 and sys.argv[5].strip() else None
esc = lambda v: str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")
rows, hosts = [], []
for line in open(results):
    try: kv = dict(p.split("=", 1) for p in shlex.split(line) if "=" in p)
    except ValueError: continue
    gid = kv.get("ct") or kv.get("vm")
    if gid: rows.append((gid, "vm" if "vm" in kv else "ct", kv))
    elif kv.get("host"): hosts.append(kv)
P = "pve_patchpilot_"
fams = [("last_run_timestamp_seconds", "End of the last run."),
        ("run_guests", "Guests per result in the last run."),
        ("guest_status", "1 for the guest's last result."),
        ("guest_pending_updates", "Package updates found (pending, or installed by this run)."),
        ("guest_security_updates", "Security updates among them."),
        ("guest_last_success_timestamp_seconds", "When the guest last ended updated or ok, with no updates missing (alert on its age)."),
        ("host_status", "1 for the host run's last result."),
        ("host_pending_updates", "Host package updates found by the last host run."),
        ("host_security_updates", "Security updates among them."),
        ("host_kernel_outdated", "1 when the host runs an older kernel than the newest installed one.")]
lines = {f: [] for f, _ in fams}
lines["last_run_timestamp_seconds"].append(f'{P}last_run_timestamp_seconds{{run="{esc(run)}"}} {now}')
counts = {}
for _, _, kv in rows: counts[kv.get("status", "?")] = counts.get(kv.get("status", "?"), 0) + 1
lines["run_guests"] += [f'{P}run_guests{{run="{esc(run)}",status="{esc(s)}"}} {n}' for s, n in sorted(counts.items())]
lines["guest_status"] += [f'{P}guest_status{{id="{g}",kind="{k}",name="{esc(kv.get("name", ""))}",status="{esc(kv.get("status", "?"))}"}} 1' for g, k, kv in rows]
for fam, key in (("guest_pending_updates", "pkgs"), ("guest_security_updates", "sec")):
    lines[fam] += [f'{P}{fam}{{id="{g}",name="{esc(kv.get("name", ""))}"}} {kv[key]}' for g, _, kv in rows if kv.get(key, "").isdigit()]
# a guest that could not look for its updates (or download them) ends "ok" too, but that is no success
good = lambda kv: kv.get("status") in ("updated", "ok") and not kv.get("os", "").startswith("updates may be missing")
lines["guest_last_success_timestamp_seconds"] += [f'{P}guest_last_success_timestamp_seconds{{id="{g}",name="{esc(kv.get("name", ""))}"}} {now}'
                                                  for g, _, kv in rows if good(kv)]
for kv in hosts:
    h = esc(kv["host"])
    lines["host_status"].append(f'{P}host_status{{host="{h}",status="{esc(kv.get("status", "?"))}"}} 1')
    for fam, key in (("host_pending_updates", "pkgs"), ("host_security_updates", "sec")):
        if kv.get(key, "").isdigit(): lines[fam].append(f'{P}{fam}{{host="{h}"}} {kv[key]}')
    if kv.get("kernel_running") and kv.get("kernel_newest"):   # (kernel_newest: the newest installed, or the pinned one)
        lines["host_kernel_outdated"].append(f'{P}host_kernel_outdated{{host="{h}"}} {int(kv["kernel_running"] != kv["kernel_newest"])}')
ids = {g for g, _, _ in rows}
succeeded = {g for g, _, kv in rows if good(kv)}
if prev and os.path.exists(prev):
    for l in open(prev):
        m = re.match(r"^" + P + r"([a-z_]+)\{(.*)\} (\S+)$", l.strip())
        if not m or m.group(1) not in lines: continue
        lab = dict(re.findall(r'(\w+)="((?:[^"\\]|\\.)*)"', m.group(2)))
        if m.group(1) == "guest_last_success_timestamp_seconds":   # this run's failure keeps the earlier success
            keep = lab.get("id") not in succeeded and (known is None or lab.get("id") in known)
        elif m.group(1).startswith("guest_"):
            keep = lab.get("id") not in ids and (known is None or lab.get("id") in known)
        elif m.group(1).startswith("host_"):
            keep = not hosts
        else:
            keep = lab.get("run") not in (None, run)
        if keep: lines[m.group(1)].append(l.strip())
out = []
for f, h in fams:
    out += [f"# HELP {P}{f} {h}", f"# TYPE {P}{f} gauge"] + lines[f]
print("\n".join(out))
PY
}
metrics_write() { # RUN RESULTS-FILE -> writes METRICS_FILE atomically (plus quarantine and pool gauges); never fails the run
    local f=$METRICS_FILE line
    if [ "$f" = auto ]; then f=""; [ -d /var/lib/prometheus/node-exporter ] && f=/var/lib/prometheus/node-exporter/pve-patchpilot.prom; fi
    [ -n "$f" ] && [ "$DRY_RUN" != 1 ] || return 0
    {
        metrics_text "$1" "$2" "$(date +%s)" "$f" "$(all_guest_ids 2>/dev/null | paste -sd' ')"
        echo "# HELP pve_patchpilot_quarantined_packages Package versions held back on all guests after breaking one."
        echo "# TYPE pve_patchpilot_quarantined_packages gauge"
        echo "pve_patchpilot_quarantined_packages $(awk -F'\t' -v cut="$(( $(date +%s) - QUARANTINE_DAYS * 86400 ))" '$4>=cut' "$PP_STATE_DIR/quarantine.tsv" 2>/dev/null | wc -l)"
        echo "# HELP pve_patchpilot_thin_pool_data_percent Thin pool data usage."
        echo "# TYPE pve_patchpilot_thin_pool_data_percent gauge"
        while read -r line; do
            set -- $line
            [ -n "${2:-}" ] && echo "pve_patchpilot_thin_pool_data_percent{pool=\"$1\"} $2"
        done < <(lvs --noheadings --nosuffix -S segtype=thin-pool -o vg_name,lv_name,data_percent 2>/dev/null | awk '{print $1 "/" $2, $3}')
    } >"$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" || { rm -f "$f.tmp"; log "WARN: could not write metrics to $f"; }
    return 0
}

# ---- host root snapshot (classic LVM snapshot of a linear root LV) ----
HOST_SNAP_NAME=pp-root-snap
# host_snap_size_gb VG-FREE-GB -> snapshot size in GB, or nothing if there is not enough room   (pure, unit-tested)
host_snap_size_gb() {
    awk -v f="$1" -v mn="$HOST_SNAP_MIN_GB" -v mx="$HOST_SNAP_MAX_GB" 'BEGIN{s = int(f) - 1; if (s > mx) s = mx; if (s >= mn) print s}'
}
# snap_state < `lvs -a --noheadings -o lv_name,lv_attr,snap_percent VG` -> none|snapshot|merging|invalid for HOST_SNAP_NAME
# (lv_attr: s = snapshot, S = merging snapshot, I = invalid; brackets = hidden while merging)   (pure, unit-tested)
snap_state() {
    awk -v n="$HOST_SNAP_NAME" '{ name = $1; gsub(/[][]/, "", name); if (name != n) next; a = $2; f = 1
         if (substr(a, 1, 1) == "S") print "merging"; else if (substr(a, 5, 1) == "I" || $3 + 0 >= 100) print "invalid"; else print "snapshot" }
         END { if (!f) print "none" }'
}
# root_lv -> "VG LV" if / is a linear LVM logical volume, nothing otherwise
root_lv() {
    local dev; dev=$(findmnt -no SOURCE / 2>/dev/null) || return 0
    lvs --noheadings -o vg_name,lv_name,segtype "$dev" 2>/dev/null | awk '$3 == "linear" {print $1, $2}'
}

# ---- host root on ZFS (proxmox-boot-tool + systemd-boot): snapshot, rolled back by zfs-initramfs on a one-shot boot ----
HOST_ZFS_SNAP=pve-patchpilot-pre-update
# zfs_root_parse < `findmnt -no SOURCE,FSTYPE /` -> the root dataset if / is a ZFS file system (pool/...), else nothing
# (a root booted from a snapshot, pool/ds@snap, is not a dataset we can snapshot)   (pure, unit-tested)
zfs_root_parse() { awk '$2 == "zfs" && $1 ~ /^[^@[:space:]]+\/[^@[:space:]]+$/ { print $1; exit }'; }
root_zfs() { findmnt -no SOURCE,FSTYPE / 2>/dev/null | zfs_root_parse; }
# zfs_snap_state DATASET < `zfs list -H -t snapshot -o name -d 1 DATASET` -> none|snapshot for DATASET@HOST_ZFS_SNAP
# (a ZFS snapshot can't overflow or be half-merged like an LVM one)   (pure, unit-tested)
zfs_snap_state() { awk -v s="$1@$HOST_ZFS_SNAP" '$1 == s { f = 1 } END { print (f ? "snapshot" : "none") }'; }
# zfs_snap_room FREE-BYTES SIZE-BYTES -> whole GB free if a root snapshot may be taken, else nothing. A ZFS snapshot
# reserves nothing: it grows with every block the upgrade rewrites, out of the pool's free space. Needs at least
# HOST_SNAP_MIN_GB free and the pool below 90 % full (ZFS slows down and can fail allocations near full)   (pure, unit-tested)
zfs_snap_room() {
    awk -v f="$1" -v s="$2" -v mn="$HOST_SNAP_MIN_GB" 'BEGIN { g = int(f / 1073741824); if (s + 0 > 0 && g >= mn + 0 && f * 100 / s >= 10) print g }'
}
# zfs_rollback_cmdline DATASET SNAP < /etc/kernel/cmdline -> the same kernel arguments with root=ZFS=DATASET@SNAP and
# rollback=on: zfs-initramfs then runs `zfs rollback -Rf DATASET@SNAP` before it mounts DATASET as /. Nothing (rc 1)
# if there is no root=ZFS=DATASET argument to rewrite   (pure, unit-tested)
zfs_rollback_cmdline() {
    awk -v ds="$1" -v sn="$2" 'NR == 1 { for (i = 1; i <= NF; i++) { t = $i
             if (t ~ /^(initrd|rollback)=/) continue
             if (t == "root=ZFS=" ds) { t = t "@" sn; hit = 1 }
             out = out (out == "" ? "" : " ") t } }
         END { if (!hit) exit 1; print out " rollback=on" }'
}
# sdboot_entry TITLE VERSION OPTIONS LINUX INITRD -> a systemd-boot (Boot Loader Specification type #1) entry   (pure)
sdboot_entry() { printf 'title    %s\nversion  %s\noptions  %s\nlinux    %s\ninitrd   %s\n' "$@"; }
# ---- GRUB managed by proxmox-boot-tool (legacy BIOS, Secure Boot): grub.cfg, grubenv and custom.cfg live on every ESP. Our one-time
# entries go into custom.cfg (sourced by grub.cfg's 41_custom, untouched by proxmox-boot-tool refresh), between markers;
# GRUB boots next_entry from grubenv once and clears it (save_env) before starting the kernel. ----
# grub_linux_opts KERNEL < grub.cfg -> the options of KERNEL's normal (not recovery) entry; rc 1 if none   (pure, unit-tested)
grub_linux_opts() {
    awk -v k="/vmlinuz-$1" '
        /^[ \t]*menuentry / { rec = ($0 ~ /recovery mode/) }
        $1 == "linux" && $2 == k && !rec { out = ""; for (i = 3; i <= NF; i++) out = out (out == "" ? "" : " ") $i; print out; found = 1; exit }
        END { exit !found }'
}
# grub_custom_entry ID TITLE LINUX INITRD OPTIONS ESP-UUID -> a custom.cfg block, between "# pve-patchpilot:ID" markers   (pure)
grub_custom_entry() {
    printf '# pve-patchpilot:%s begin (written and removed by pve-patchpilot)\n' "$1"
    printf "menuentry '%s' --id %s {\n" "${2//\'/}" "$1"
    printf '\tinsmod part_gpt\n\tinsmod part_msdos\n\tinsmod fat\n'
    [ -n "$6" ] && printf '\tsearch --no-floppy --fs-uuid --set=root %s\n' "$6"
    printf '\tlinux\t%s %s\n\tinitrd\t%s\n}\n' "$3" "$5" "$4"
    printf '# pve-patchpilot:%s end\n' "$1"
}
# grub_custom_strip ID < custom.cfg -> the same without our block for ID (everything else kept)   (pure, unit-tested)
grub_custom_strip() { awk -v b="# pve-patchpilot:$1 begin" -v e="# pve-patchpilot:$1 end" 'index($0, b) == 1 { skip = 1 } !skip { print } index($0, e) == 1 { skip = 0 }'; }
# grub_once_select ID ESP-UUID -> the custom.cfg block that makes entry ID the default for one boot: the flag pp_next in
# \EFI\pp-trial\grubenv is on the EFI partition because GRUB can't write to LVM. The flag is cleared first; if that
# fails, the normal default boots, so a trial can never repeat.   (pure)
grub_once_select() {
    printf '# pve-patchpilot:%s-once begin (written and removed by pve-patchpilot)\n' "$1"
    printf 'insmod part_gpt\ninsmod fat\nsearch --no-floppy --fs-uuid --set=pp_esp %s\n' "$2"
    printf 'if [ -n "${pp_esp}" ]; then\n\tset pp_next=\n\tload_env --file (${pp_esp})/EFI/pp-trial/grubenv pp_next\n'
    printf '\tif [ "${pp_next}" = "1" ]; then\n\t\tset pp_next=\n'
    printf '\t\tif save_env --file (${pp_esp})/EFI/pp-trial/grubenv pp_next; then set default=%s; fi\n\tfi\nfi\n' "$1"
    printf '# pve-patchpilot:%s-once end\n' "$1"
}
# cmdline_panic < cmdline -> the arguments with panic=30 added unless a panic= is there (a panicking kernel reboots
# instead of hanging, so systemd-boot's one-shot entry falls back to the default)   (pure, unit-tested)
cmdline_panic() { awk 'NR == 1 { out = ""; p = 0; for (i = 1; i <= NF; i++) { if ($i ~ /^panic=/) p = 1; out = out (out == "" ? "" : " ") $i }; print out (p ? "" : " panic=30") }'; }

# ---- kernel trial boot (UEFI BootNext + the kernel's EFI stub; GRUB keeps booting the last good kernel) ----
# grub_entry_id KERNEL < /boot/grub/grub.cfg -> GRUB id of that kernel's normal (non-recovery) entry, with the
# submenu id in front ("submenu>entry") as grub-set-default expects   (pure, unit-tested)
grub_entry_id() {
    awk -v k="$1" '
        /^submenu / { if (match($0, /\$menuentry_id_option '"'"'[^'"'"']+'"'"'/)) { sub_id = substr($0, RSTART + 22, RLENGTH - 23) } }
        /^[ \t]*menuentry / && index($0, "with Linux " k "'"'"'") && $0 !~ /recovery mode/ {
            if (match($0, /\$menuentry_id_option '"'"'[^'"'"']+'"'"'/)) { id = substr($0, RSTART + 22, RLENGTH - 23); print (sub_id != "" ? sub_id ">" : "") id; exit } }'
}
# grub_next_boot KERNEL -> rc 0 if GRUB's next boot runs KERNEL (grub-reboot: next_entry in grubenv)   (unit-tested)
grub_next_boot() {
    local id d=${PP_GRUB_DIR:-/boot/grub}
    id=$(grub_entry_id "$1" 2>/dev/null <"$d/grub.cfg") && [ -n "$id" ] || return 1
    grub-reboot "$id" >/dev/null 2>&1 || return 1
    [ "$(grub-editenv "$d/grubenv" list 2>/dev/null | sed -n 's/^next_entry=//p')" = "$id" ]
}
# trial_cmdline < /proc/cmdline -> load options for the trial entry: same kernel arguments without BOOT_IMAGE,
# plus panic=30 (a kernel that panics reboots, and the firmware then boots normally) and the ESP initrd   (pure, unit-tested)
trial_cmdline() {
    awk '{ out = ""; p = 0
           for (i = 1; i <= NF; i++) { if ($i ~ /^BOOT_IMAGE=/ || $i ~ /^initrd=/) continue; if ($i ~ /^panic=/) p = 1; out = out (out == "" ? "" : " ") $i }
           if (!p) out = out " panic=30"
           print out " initrd=\\EFI\\pp-trial\\initrd.img" }'
}

# next_debian_codename CODENAME -> the following Debian release's codename, "" if unknown   (pure, unit-tested)
# PVE majors follow Debian: PVE 8 = bookworm, 9 = trixie, 10 = forky (per Debian's announced codenames).
# pve_major "pve-manager/9.1.2/abc (running kernel: ...)" -> 9 (empty if it can't be read)   (pure, unit-tested)
pve_major() { sed -n 's|^pve-manager/\([0-9][0-9]*\)\..*|\1|p' <<<"$1" | head -n 1; }
next_debian_codename() {
    case $1 in
        buster) echo bullseye ;; bullseye) echo bookworm ;; bookworm) echo trixie ;;
        trixie) echo forky ;;    forky) echo duke ;;
        *) echo "" ;;
    esac
}

# ---- cluster: per-node mode ----
# A node is clustered when the cluster fs has corosync.conf. Refused unless ALLOW_CLUSTER=1; then each node is
# installed and runs on its own, with these rules (docs/cluster.md):
#  - guests: only this node's (pct/qm list are local); HA-managed guests are skipped (the HA stack would restart,
#    migrate or recover them while pve-patchpilot stops, snapshots or rolls them back)
#  - host reboot only if the cluster stays quorate without this node, no HA resource is running here (unless
#    datacenter.cfg has ha: shutdown_policy=migrate), and this node holds the cluster-wide reboot lock: one node
#    reboots at a time. The lock is a directory in /etc/pve: mkdir there is atomic cluster-wide (PVE's own cfs locks
#    work the same way) and fails without quorum. Released by the post-boot check, taken over after CLUSTER_LOCK_MAX_H.
is_cluster_node() { [ -e "$PP_PVE_DIR/corosync.conf" ]; }
cluster_guard() { # -> rc 0 = may run; rc 1 = refuse (logged, and notified at most every NOTIFY_REPEAT_DAYS)
    is_cluster_node || return 0
    if [ "$ALLOW_CLUSTER" = 1 ]; then log "cluster node: per-node mode (only this node's guests; HA guests skipped; reboots need quorum and the cluster reboot lock)"; return 0; fi
    log "ERROR: this node is part of a Proxmox VE cluster; refusing to run (set ALLOW_CLUSTER=1 or pass --allow-cluster)"
    if [ "$DRY_RUN" != 1 ] && notify_due "cluster-refused:${PP_TAG:-pve-patchpilot}"; then
        notify "$NODE: ${PP_TAG:-pve-patchpilot} refused (cluster node)" high warning \
            "This node is part of a Proxmox VE cluster and pve-patchpilot did nothing. Per-node mode (only this node's guests, HA guests skipped, a host reboot only with quorum to spare and one node at a time): ALLOW_CLUSTER=1 in $PP_CONF_DIR/pve-patchpilot.conf, or --allow-cluster. See docs/cluster.md."
    fi
    return 1
}
# quorum_spare < `pvecm status` -> "ok|no TOTAL QUORUM LOCAL": does the cluster keep quorum while this node
# (LOCAL votes) is down? rc 1 + "no" also when not quorate now or unparsable.   (pure, unit-tested)
quorum_spare() {
    awk '/^Total votes:/{t=$3} /^Quorum:/{q=$2} /^Quorate:/{qa=$2} /^Flags:/{if($0~/Quorate/) qa="Yes"}
         /\(local\)/{for(i=1;i<NF;i++) if($i ~ /^0x/) l=$(i+1)}
         END{ if(t==""||q==""||l=="") {print "no ? ? ?"; exit 1}
              ok=(qa=="Yes" && t-l>=q); printf "%s %s %s %s\n", ok?"ok":"no", t, q, l; exit !ok }'
}
# ha_guest_ids < /etc/pve/ha/resources.cfg -> VMIDs of HA-managed guests, one per line   (pure, unit-tested)
ha_guest_ids() { awk -F'[: \t]+' '/^(vm|ct):/{print $2}'; }
# ha_started_on NODE < `ha-manager status` -> HA resources started on NODE ("vm:100 ct:101")   (pure, unit-tested)
ha_started_on() { awk -v n="$1" '$1=="service" && $3=="("n"," && $4 ~ /^started\)/{printf "%s%s", s, $2; s=" "} END{print ""}'; }
# ha_migrates_on_shutdown < datacenter.cfg -> rc 0 if HA moves services away when a node shuts down   (pure)
ha_migrates_on_shutdown() { grep -qE '^ha:.*shutdown_policy=migrate'; }
is_ha_guest() { [ -r "$PP_PVE_DIR/ha/resources.cfg" ] && ha_guest_ids <"$PP_PVE_DIR/ha/resources.cfg" | finds -x "$1"; }
CLUSTER_LOCK_DIR() { echo "$PP_PVE_DIR/pve-patchpilot/reboot-lock"; }
# cluster_lock_take -> rc 0 with this node holding the reboot lock; rc 1 + CLUSTER_WHY otherwise
cluster_lock_take() {
    local d owner at age; d=$(CLUSTER_LOCK_DIR); mkdir -p "${d%/*}" 2>/dev/null
    if ! mkdir "$d" 2>/dev/null; then
        IFS=' ' read -r owner at 2>/dev/null <"$d/owner" || true
        [ "$owner" = "$NODE" ] && return 0
        age=$(( ($(date +%s) - ${at:-0}) / 3600 ))
        if [ -n "$at" ] && [ "$age" -lt "$CLUSTER_LOCK_MAX_H" ]; then
            CLUSTER_WHY="node ${owner:-?} holds the cluster reboot lock (since $(date -d "@$at" '+%F %R' 2>/dev/null)); one node reboots at a time"
            CLUSTER_LOCK_HELD=1; return 1
        fi
        [ -e "$d" ] || { CLUSTER_WHY="cannot create $d (cluster fs read-only: no quorum?)"; return 1; }
        log "WARN: taking over the cluster reboot lock from ${owner:-?} (${age}h old, CLUSTER_LOCK_MAX_H=$CLUSTER_LOCK_MAX_H)"
    fi
    printf '%s %s\n' "$NODE" "$(date +%s)" >"$d/owner" 2>/dev/null || { CLUSTER_WHY="cannot write $d/owner"; return 1; }
}
cluster_lock_release() { # only our own lock
    local d owner _; d=$(CLUSTER_LOCK_DIR); [ -d "$d" ] || return 0
    IFS=' ' read -r owner _ 2>/dev/null <"$d/owner" || true
    [ "${owner:-}" = "$NODE" ] || [ -z "${owner:-}" ] || return 0
    rm -f "$d/owner"; rmdir "$d" 2>/dev/null && log "cluster reboot lock released"
}
# cluster_reboot_check -> rc 0 if this cluster node may reboot now (taking the lock unless DRY_RUN); rc 1 + CLUSTER_WHY.
# While another node holds the lock (it is rebooting), waits up to CLUSTER_LOCK_WAIT_MIN and checks everything again.
cluster_reboot_check() {
    local end=$(( $(date +%s) + ${CLUSTER_LOCK_WAIT_MIN:-90} * 60 ))
    while :; do
        cluster_reboot_check_once && return 0
        [ "$CLUSTER_LOCK_HELD" = 1 ] && [ "$(date +%s)" -lt "$end" ] || return 1
        log "waiting for the cluster reboot lock: $CLUSTER_WHY"; sleep "${CLUSTER_LOCK_POLL:-60}"
    done
}
cluster_reboot_check_once() {
    local q ha; CLUSTER_WHY="" CLUSTER_LOCK_HELD=0
    if ! q=$(pvecm status 2>/dev/null | quorum_spare); then
        read -r _ t qn l <<<"$q"
        CLUSTER_WHY="the cluster would lose quorum while this node reboots ($t votes now, $qn needed, this node has $l), or is not quorate"; return 1
    fi
    ha=$(ha-manager status 2>/dev/null | ha_started_on "$NODE")
    if [ -n "$ha" ] && ! ha_migrates_on_shutdown 2>/dev/null <"$PP_PVE_DIR/datacenter.cfg"; then
        CLUSTER_WHY="HA resources run on this node ($ha) and datacenter.cfg has no ha: shutdown_policy=migrate; migrate them or set that policy"; return 1
    fi
    [ "$DRY_RUN" = 1 ] && return 0
    cluster_lock_take
}

# ---- guest kind: LXC container or QEMU VM (VMIDs are unique across both) ----
PP_PVE_DIR=${PP_PVE_DIR:-/etc/pve}
g_kind()  { if [ -e "$PP_PVE_DIR/qemu-server/$1.conf" ]; then echo qemu; else echo lxc; fi; }  # /etc/pve/qemu-server = this node
g_cli()   { if [ "$(g_kind "$1")" = qemu ]; then echo qm; else echo pct; fi; }
g_label() { if [ "$(g_kind "$1")" = qemu ]; then echo VM; else echo CT; fi; }
g_cfg()   { "$(g_cli "$1")" config "$1"; }
running_guest_ids() { { pct list 2>/dev/null | awk 'NR>1 && $2=="running"{print $1}'; qm list 2>/dev/null | awk 'NR>1 && $3=="running"{print $1}'; } | sort -n; }
all_guest_ids() { { pct list 2>/dev/null; qm list 2>/dev/null; } | awk '$1 ~ /^[0-9]+$/{print $1}' | sort -n; }
# vm_agent_ipv4 ID -> non-loopback IPv4 addresses reported by the guest agent
vm_agent_ipv4() {
    timeout 15 qm guest cmd "$1" network-get-interfaces 2>/dev/null | python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except ValueError: sys.exit()
for i in d:
    for a in i.get("ip-addresses") or []:
        if a.get("ip-address-type")=="ipv4" and not a["ip-address"].startswith("127."): print(a["ip-address"])'
}

# dns_guests -> ids of guests whose IPv4 is a nameserver in PP_RESOLV_CONF (static net*/ipconfig*: ip=, else lxc-info / guest agent)
dns_guests() {
    local ns id ips
    ns=" $(awk '/^nameserver/{print $2}' "${PP_RESOLV_CONF:-/etc/resolv.conf}" | paste -sd' ') "
    [ "$ns" = "  " ] && return 0
    for id in $(all_guest_ids); do
        ips=$(g_cfg "$id" | sed -nE 's/^(net|ipconfig)[0-9]+:.*[,: ]ip=([0-9.]+).*/\2/p')
        if [ -z "$ips" ] && [ "$("$(g_cli "$id")" status "$id" 2>/dev/null | awk '{print $2}')" = running ]; then
            if [ "$(g_kind "$id")" = qemu ]; then ips=$(vm_agent_ipv4 "$id"); else ips=$(lxc-info -n "$id" -iH 2>/dev/null); fi
        fi
        for ip in $ips; do [[ $ns == *" $ip "* ]] && { echo "$id"; break; }; done
    done
}

GH_RAW=${PP_GITHUB_RAW:-https://raw.githubusercontent.com}   # (PP_GITHUB_RAW: environment, tests only)
gh_api() { # path (e.g. repos/o/r/releases/latest) -> JSON on stdout. PP_GITHUB_API (environment, tests only): another
    # API base URL; the token is never sent there.
    local auth=()
    [ -n "$GITHUB_TOKEN" ] && [ -z "${PP_GITHUB_API:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
    curl -fsS -m 20 -A 'pve-patchpilot' -H 'Accept: application/vnd.github+json' "${auth[@]}" \
        "${PP_GITHUB_API:-https://api.github.com}/$1"
}
gh_latest_tag() { # owner/repo -> tag of latest non-prerelease release
    gh_api "repos/$1/releases/latest" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])'
}
gh_commit_before() { # owner/repo days -> SHA of the newest commit on main older than <days>
    local until
    until=$(date -u -d "-$2 days" +%Y-%m-%dT%H:%M:%SZ)
    gh_api "repos/$1/commits?sha=main&until=$until&per_page=1" |
        python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["sha"])'
}

# apt-get -s full-upgrade parsing; security = candidate origin (text after the first "(") has a *-security pocket
AWK_APT_COUNT='/^Inst /{t++; o=$0; sub(/^[^(]*\(/,"",o); if (tolower(o) ~ /-security[] ,]/) s++} END{print t+0, s+0}'
AWK_APT_SECPKGS='/^Inst /{o=$0; sub(/^[^(]*\(/,"",o); if (tolower(o) ~ /-security[] ,]/) print $2}'

# apt_sim_pkgs < `apt-get -s full-upgrade` -> "name newversion" per Inst line   (pure, unit-tested)
apt_sim_pkgs() { awk '/^Inst /{v=$0; sub(/^[^(]*\(/, "", v); split(v, a, " "); print $2, a[1]}'; }
# dnf_check_pkgs < `dnf -q check-update` -> "name version-release" (arch stripped; stops at "Obsoleting")   (pure, unit-tested)
dnf_check_pkgs() { awk '/^Obsoleting/{exit} NF>=3 && $1 ~ /\./ && $2 ~ /[0-9]/ {n=$1; sub(/\.[^.]+$/, "", n); print n, $2}'; }

# ---- fleet quarantine: package versions that broke a guest are held back on every guest for QUARANTINE_DAYS ----
# file: family<TAB>name<TAB>version<TAB>since-epoch<TAB>guest<TAB>reason   (family: apt | rpm)
pm_family() { case $1 in apt-get) echo apt ;; dnf|yum) echo rpm ;; *) echo "" ;; esac; }
q_file() { printf '%s' "$PP_STATE_DIR/quarantine.tsv"; }
q_active() { # family -> "name version" lines still in force
    local now; now=$(date +%s)
    awk -F'\t' -v f="$1" -v cut="$((now - QUARANTINE_DAYS * 86400))" '$1==f && $4>=cut {print $2, $3}' "$(q_file)" 2>/dev/null
}
# q_match ACTIVE-FILE < "name version" pending lines -> names whose pending version is quarantined   (pure, unit-tested)
q_match() { awk 'NR==FNR {q[$1" "$2]=1; next} ($1" "$2) in q {print $1}' "$1" -; }
q_add() { # family name version guest reason
    local f; f=$(q_file)
    awk -F'\t' -v f="$1" -v n="$2" -v v="$3" '$1==f && $2==n && $3==v {found=1} END{exit !found}' "$f" 2>/dev/null && return 0
    [ "$DRY_RUN" = 1 ] && return 0
    mkdir -p "$PP_STATE_DIR"; printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$(date +%s)" "$4" "${5//$'\t'/ }" >>"$f"
}
q_prune() { # drop entries older than QUARANTINE_DAYS
    local f now; f=$(q_file); [ -s "$f" ] || return 0; now=$(date +%s)
    awk -F'\t' -v cut="$((now - QUARANTINE_DAYS * 86400))" '$4>=cut' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}

semver_major() { local v=${1#v}; printf '%s' "${v%%.*}"; }
ver_ge() { # INSTALLED LATEST -> rc 0 if INSTALLED is LATEST, or newer (plain numbers only: 2.0-beta says nothing about 2.0)
    local a=${1#v} b=${2#v} n='^[0-9]+(\.[0-9]+)*$'
    [ "$a" = "$b" ] || { [[ $a =~ $n && $b =~ $n ]] && [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n 1)" = "$a" ]; }
}

# status_json OUTFILE LABEL STARTED RESULTS_FILE NOTICES_FILE -- machine-readable run status
status_json() {
    python3 -I - "$@" <<'PY'
import json, shlex, sys, time, os
out, label, started, results, notices = sys.argv[1:6]
rows = []
for line in open(results):
    line = line.strip()
    if not line: continue
    try: kv = dict(p.split("=", 1) for p in shlex.split(line) if "=" in p)
    except ValueError: kv = {"raw": line}
    rows.append(kv)
n = [l[2:].strip() for l in open(notices) if l.startswith("- ")] if os.path.exists(notices) else []
doc = {"run": label, "started": started, "finished": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
       "results": rows, "notices": n,
       "counts": {s: sum(1 for r in rows if r.get("status") == s) for s in {r.get("status") for r in rows}}}
tmp = out + ".tmp"
with open(tmp, "w") as f: json.dump(doc, f, indent=1)
os.replace(tmp, out)
PY
}

# ---- refuse to run on a broken config (defaults + half a config could do the wrong thing) ----
if [ -n "$CONF_FATAL" ]; then
    while IFS= read -r l; do log "ERROR: config: $l"; done <<<"$CONF_FATAL"
    log "ERROR: fix $PP_CONF_DIR/pve-patchpilot.conf (check: pve-patchpilot check-config); nothing was done"
    [ -n "${INVOCATION_ID:-}" ] && notify "$NODE: pve-patchpilot config error, nothing was done" high warning \
        "$CONF_FATAL"$'\n'"Check with: pve-patchpilot check-config"
    exit 78
fi
