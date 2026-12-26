#!/bin/bash
# tools/nested-test.sh -- real-host tests in a throwaway nested Proxmox VE VM.
#
#   nested-test.sh build LAYOUT      install PVE (LAYOUT: zfs | zfs-mirror | zfs-bios | zfs-sb | ext4 | ext4-bios | ext4-sb |
#                                    xfs), a Proxmox Backup Server (pbs: ext4, pbs-zfs) or a Mail Gateway (pmg: ext4) into a
#                                    new test VM from an auto-install ISO (-bios: legacy BIOS; zfs-bios is a mirror of two
#                                    disks like zfs-mirror, with GRUB managed by proxmox-boot-tool; -sb: Secure Boot on,
#                                    Microsoft's keys enrolled: shim + GRUB; the build fails if it isn't on),
#                                    switch it to the no-subscription repo, upgrade, snapshot `clean-install`
#   nested-test.sh prepare           copy THIS checkout into it, install, add test guests, snapshot `prepared`
#   nested-test.sh run SUITE...      unit | host | hostrun | hostupdate | enc | kuma | byhand | e2e:SCENARIOS (e.g. e2e:debian,rehearse);
#                                    reports in NT_OUT.
#                                    hostrun: a real `pve-patchpilot host` (no reboot), doctor without ✗, a test mail on
#                                    Backup Server / Mail Gateway hosts. Guest suites are skipped on those.
#                                    hostupdate[:PARTS]: host runs with real packages and a new kernel to install: one that
#                                    fails halfway, ones that break a service or the network (rolled back), a good
#                                    one. Parts and details: tools/nested-hostupdate.sh
#                                    enc: (ZFS hosts) a running container on an encrypted dataset whose key is not
#                                    loaded after a reboot: the root snapshot self-test must still pass (not roll back),
#                                    the guest run skips it, doctor names the dataset
#                                    byhand: reboots by hand with the kernel trial set up: a kernel pinned with
#                                    proxmox-boot-tool must boot, and a host run must leave it alone; then, unpinned and
#                                    with HOST_REBOOT=0, a host run must make a plain reboot boot the newest kernel
#                                    (2 reboots, then rolled back)
#                                    e2e:...qcow2... also runs on a network share of the test VM itself, added for the run
#                                    only: CIFS on hosts with an LVM root, NFS on ZFS hosts (the scenario is the same);
#                                    e2e:...pbs... installs Proxmox Backup Server in the test VM (a datastore and a
#                                    PVE storage for it, removed after the run; the package stays)
#                                    A suite that needs the internet and fails while the connection was down gets one
#                                    second try from the snapshot `prepared` (e2e: only the scenarios that need it);
#                                    the summary shows both tries, the first one's logs are in NT_OUT/first-try-SUITE/
#   nested-test.sh ssh [CMD]         a shell (or CMD) in the test VM
#   nested-test.sh status | destroy
#
# Where it runs: on the PVE host as root (pvesh/qm), or anywhere with an API token (NT_API + NT_TOKEN), e.g. a CI
# runner in a container. It only ever touches ONE VM: NT_VMID, inside NT_VMID_MIN..NT_VMID_MAX, in pool NT_POOL,
# carrying the tag pp-nested-test; anything else with that ID is refused. It refuses to build when NT_STORAGE has
# less than NT_MIN_FREE_GB free. Before every reboot test it snapshots the VM; a VM that does not answer within
# 10 minutes is stopped and rolled back to that snapshot (the serial console is logged when running on the host).
#
# Settings: NT_CONF (default /etc/pp-nested-test.conf, KEY=value lines), environment overrides. Addresses and
# credentials live there, never in the repo:
#   NT_IP (CIDR) NT_GW NT_DNS             the test VM's static address (required)
#   NT_VMID (9001) NT_VMID_MIN (9000) NT_VMID_MAX (9099) NT_POOL (pp-ci) NT_NODE (this host's name)
#   NT_STORAGE (local-lvm) NT_ISO_STORAGE (local) NT_BRIDGE (vmbr0) NT_TAGS (more tags, e.g. one that keeps
#   an updater away) NT_CORES (4) NT_MEM (8192) NT_DISK_GB (64; ext4, xfs: 96) NT_MIN_FREE_GB (150)
#   NT_GUEST_NET (10.99.0)                the test guests' private /24 inside the test VM (bridge vmbr1, DHCP from
#                                         dnsmasq, NAT out): they never take addresses on the outer network
#   NT_ISO_URL NT_ISO_SHA256              the PVE installer ISO; without a checksum it is checked against the
#                                         SHA256SUMS next to it on the download server
#   NT_PBS_ISO_URL NT_PMG_ISO_URL         the Backup Server / Mail Gateway installer ISOs (checked the same way)
#   NT_SSH_KEY (~/.ssh/id_ed25519)        private key; its .pub goes into the VM
#   NT_CACHE (/var/cache/pp-nested-test) NT_OUT (./nested-out)
#   NT_API (https://host:8006) NT_TOKEN ('user@realm!id=secret') NT_CA (CA file for the API's certificate)
# Needs: proxmox-auto-install-assistant, ssh, rsync, curl, python3.
set -euo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later

REPO=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
CONF=${NT_CONF:-/etc/pp-nested-test.conf}
if [ -r "$CONF" ]; then
    while IFS='=' read -r k v; do
        [[ $k =~ ^NT_[A-Z0-9_]+$ ]] || continue
        v=${v%\"}; v=${v#\"}; v=${v%\'}; v=${v#\'}
        [ -n "${!k+x}" ] || export "$k=$v"          # the environment wins over the file
    done <"$CONF"
fi
NT_VMID=${NT_VMID:-9001} NT_VMID_MIN=${NT_VMID_MIN:-9000} NT_VMID_MAX=${NT_VMID_MAX:-9099} NT_POOL=${NT_POOL:-pp-ci}
NT_STORAGE=${NT_STORAGE:-local-lvm} NT_ISO_STORAGE=${NT_ISO_STORAGE:-local} NT_BRIDGE=${NT_BRIDGE:-vmbr0}
NT_GUEST_NET=${NT_GUEST_NET:-10.99.0}
[[ $NT_GUEST_NET =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || { echo "NT_GUEST_NET must be the first three octets, e.g. 10.99.0" >&2; exit 1; }
NT_CORES=${NT_CORES:-4} NT_MEM=${NT_MEM:-8192} NT_DISK_GB=${NT_DISK_GB:-} NT_MIN_FREE_GB=${NT_MIN_FREE_GB:-150}
NT_ISO_URL=${NT_ISO_URL:-https://enterprise.proxmox.com/iso/proxmox-ve_9.3-1.iso}
NT_ISO_SHA256=${NT_ISO_SHA256:-}
NT_PBS_ISO_URL=${NT_PBS_ISO_URL:-https://enterprise.proxmox.com/iso/proxmox-backup-server_4.2-1.iso}
NT_PMG_ISO_URL=${NT_PMG_ISO_URL:-https://enterprise.proxmox.com/iso/proxmox-mail-gateway_9.1-1.iso}
NT_SSH_KEY=${NT_SSH_KEY:-$HOME/.ssh/id_ed25519} NT_CACHE=${NT_CACHE:-/var/cache/pp-nested-test} NT_OUT=${NT_OUT:-$PWD/nested-out}
NT_TAGS=${NT_TAGS:-} NT_API=${NT_API:-} NT_TOKEN=${NT_TOKEN:-} NT_CA=${NT_CA:-}
TAG=pp-nested-test
VMID=$NT_VMID

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c is required"; done; }
mkdir -p "$NT_CACHE" "$NT_OUT"; chmod 700 "$NT_CACHE"
. "$REPO/tools/nested-net.sh"
. "$REPO/tools/nested-hostupdate.sh"

# ---------- the PVE API: pvesh on the host, or curl with a token ----------
api() { # METHOD PATH [key=value ...] -> the response's data as JSON
    local m=$1 p=$2; shift 2
    if [ -n "$NT_TOKEN" ]; then
        local a=() kv; for kv in "$@"; do a+=(--data-urlencode "$kv"); done
        local c=(curl -fsS --max-time 600 -H "Authorization: PVEAPIToken=$NT_TOKEN"); [ -n "$NT_CA" ] && c+=(--cacert "$NT_CA")
        case $m in
            get) "${c[@]}" -G "$NT_API/api2/json$p" "${a[@]}" ;;
            create) "${c[@]}" -X POST "$NT_API/api2/json$p" "${a[@]}" ;;
            set) "${c[@]}" -X PUT "$NT_API/api2/json$p" "${a[@]}" ;;
            delete) "${c[@]}" -X DELETE -G "$NT_API/api2/json$p" "${a[@]}" ;;
        esac | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("data")))'
    else
        local a=() kv; for kv in "$@"; do a+=("--${kv%%=*}" "${kv#*=}"); done
        # pvesh runs the call in-process: storage tools (LVM) may print to stdout before the JSON line
        pvesh "$m" "$p" "${a[@]}" --output-format json | python3 -I -c 'import json,sys
out = "null"
for line in sys.stdin:
    try: json.loads(line); out = line.strip()
    except ValueError: print(line.rstrip(), file=sys.stderr)
print(out)'
    fi
}
jget() { python3 -I -c 'import json,sys
d = json.load(sys.stdin)
for k in sys.argv[1:]: d = d.get(k) if isinstance(d, dict) else None
print("" if d is None else d)' "$@"; }
task() { # METHOD PATH [k=v...]: run an API call that starts a task; wait for it; rc 1 unless it ended OK
    local upid st; upid=$(api "$@" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d if isinstance(d,str) else "")')
    [[ $upid == UPID:* ]] || return 0                 # synchronous call
    local u=$upid   # pvesh takes the task ID as it is; in a URL it must be encoded
    [ -n "$NT_TOKEN" ] && u=$(python3 -I -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$upid")
    for _ in $(seq 1 1800); do
        st=$(api get "/nodes/$NODE/tasks/$u/status")
        [ "$(jget status <<<"$st")" = stopped ] && { [ "$(jget exitstatus <<<"$st")" = OK ] && return 0; log "task failed: $(jget exitstatus <<<"$st")"; return 1; }
        sleep 2
    done; log "task timed out: $upid"; return 1
}
NODE=${NT_NODE:-}
if [ -z "$NODE" ]; then
    if [ -n "$NT_TOKEN" ]; then NODE=$(api get /nodes | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["node"])')
    else NODE=$(hostname); fi
fi
Q=/nodes/$NODE/qemu/$VMID

# ---------- the one VM this script may touch ----------
[[ $VMID =~ ^[0-9]+$ ]] && [ "$VMID" -ge "$NT_VMID_MIN" ] && [ "$VMID" -le "$NT_VMID_MAX" ] \
    || die "NT_VMID $VMID is outside NT_VMID_MIN..NT_VMID_MAX ($NT_VMID_MIN..$NT_VMID_MAX)"
vm_exists() { api get "$Q/status/current" >/dev/null 2>&1; }
vm_ours() { # rc 0: exists, carries our tag, and sits in our pool
    local cfg; cfg=$(api get "$Q/config" 2>/dev/null) || return 1
    tr ';,' '\n\n' <<<"$(jget tags <<<"$cfg")" | grep -qx "$TAG" || return 1
    api get /pools poolid="$NT_POOL" 2>/dev/null | python3 -I -c 'import json,sys
d = json.load(sys.stdin) or []
d = d if isinstance(d, list) else [d]
sys.exit(0 if any(str(m.get("vmid")) == sys.argv[1] for p in d for m in p.get("members", [])) else 1)' "$VMID"
}
guard() { vm_exists || die "VM $VMID does not exist (build first)"; vm_ours || die "VM $VMID is not a test VM (tag $TAG, pool $NT_POOL): refusing"; }
vm_state() { api get "$Q/status/current" | jget status; }
vm_stop() { [ "$(vm_state)" = stopped ] || task create "$Q/status/stop"; }
vm_start() { [ "$(vm_state)" = running ] || task create "$Q/status/start"; }
snap() { # NAME DESCRIPTION: (re)take a VM snapshot, VM shut down cleanly first
    api get "$Q/snapshot/$1/config" >/dev/null 2>&1 && task delete "$Q/snapshot/$1"
    [ "$(vm_state)" = running ] && task create "$Q/status/shutdown" timeout=180 forceStop=1
    task create "$Q/snapshot" snapname="$1" description="$2"; vm_start; wait_ssh 900 >/dev/null
}
rollback() { log "rolling VM $VMID back to $1"; vm_stop || true; task create "$Q/snapshot/$1/rollback"; vm_start; wait_ssh 900 >/dev/null; }

# ---------- ssh into the test VM ----------
IP=${NT_IP%/*}
KH=$NT_CACHE/known_hosts-$VMID
SSH=(ssh -i "$NT_SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 -o UserKnownHostsFile="$KH" -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
on() { "${SSH[@]}" "root@$IP" "$@"; }
wait_ssh() { # SECONDS -> rc 0 once ssh answers
    local end=$(( $(date +%s) + $1 ))
    while [ "$(date +%s)" -lt "$end" ]; do timeout 10 "${SSH[@]}" "root@$IP" true </dev/null 2>/dev/null && return 0; sleep 5; done; return 1
}
SERIAL_PID=""
serial_start() { # on the host only: log the VM's serial console
    [ -z "$NT_TOKEN" ] && command -v socat >/dev/null && [ -S "/var/run/qemu-server/$VMID.serial0" ] || return 0
    socat -u "UNIX-CONNECT:/var/run/qemu-server/$VMID.serial0" "OPEN:$NT_OUT/serial-$1.log,creat,append" </dev/null >/dev/null 2>&1 &
    SERIAL_PID=$!
}
serial_stop() { [ -n "$SERIAL_PID" ] && kill "$SERIAL_PID" 2>/dev/null; SERIAL_PID=""; }
NET_PID=""
trap 'serial_stop; [ -z "$NET_PID" ] || kill "$NET_PID" 2>/dev/null' EXIT

# ---------- build ----------
lay_product() { case $1 in pbs*) echo pbs ;; pmg*) echo pmg ;; *) echo pve ;; esac; }   # LAYOUT -> pve | pbs | pmg
lay_fs() { case $1 in ext4|ext4-bios|ext4-sb|pbs|pmg) echo ext4 ;; xfs) echo xfs ;; *) echo zfs ;; esac; }   # LAYOUT -> ext4 | xfs | zfs
lay_mirror() { [[ $1 == zfs-mirror || $1 == zfs-bios ]]; }   # LAYOUT -> rc 0: two disks, two ESPs kept in sync by proxmox-boot-tool
answer() { # LAYOUT PASSWORD PUBKEY -> answer.toml for the automated installer
    local fs disks='"sda"'; fs=$(lay_fs "$1"); lay_mirror "$1" && disks='"sda", "sdb"'
    cat <<EOF
[global]
keyboard = "en-us"
country = "us"
fqdn = "pp-nested-$1.invalid"
mailto = "root@pp-nested-$1.invalid"
timezone = "UTC"
root-password = "$2"
root-ssh-keys = ["$3"]
reboot-on-error = false

[network]
source = "from-answer"
cidr = "$NT_IP"
dns = "$NT_DNS"
gateway = "$NT_GW"
filter.ID_NET_NAME = "en*"

[disk-setup]
filesystem = "$fs"
disk-list = [$disks]
EOF
    if lay_mirror "$1"; then echo 'zfs.raid = "raid1"'; elif [ "$fs" = zfs ]; then echo 'zfs.raid = "raid0"'; fi
    [ "$fs" != zfs ] && echo 'lvm.minfree = 16'      # free space in the VG: the host root snapshot needs it
    return 0
}
iso_upload() { # LOCAL-FILE NAME
    if [ -z "$NT_TOKEN" ]; then cp "$1" "$(pvesm path "$NT_ISO_STORAGE:iso/$2")"
    else
        local c=(curl -fsS --max-time 3600 -H "Authorization: PVEAPIToken=$NT_TOKEN"); [ -n "$NT_CA" ] && c+=(--cacert "$NT_CA")
        "${c[@]}" -X POST "$NT_API/api2/json/nodes/$NODE/storage/$NT_ISO_STORAGE/upload" \
            -F content=iso -F "filename=@$1;filename=$2" >/dev/null
        sleep 5
    fi
}
iso_present() { api get "/nodes/$NODE/storage/$NT_ISO_STORAGE/content" content=iso | grep "\"$NT_ISO_STORAGE:iso/$1\"" >/dev/null; }

build() {
    local layout=$1 disk2=() fw prod url
    [[ $layout =~ ^(zfs|zfs-mirror|zfs-bios|zfs-sb|ext4|ext4-bios|ext4-sb|xfs|pbs|pbs-zfs|pmg)$ ]] || die "LAYOUT is zfs, zfs-mirror, zfs-bios, zfs-sb, ext4, ext4-bios, ext4-sb, xfs, pbs, pbs-zfs or pmg"
    prod=$(lay_product "$layout"); case $prod in pbs) url=$NT_PBS_ISO_URL ;; pmg) url=$NT_PMG_ISO_URL ;; *) url=$NT_ISO_URL ;; esac
    # ext4, xfs: the guests get only what root, swap and the free VG space leave (a thin pool that all e2e scenarios fill)
    [ -n "$NT_DISK_GB" ] || { NT_DISK_GB=64; [[ $layout != ext4* && $layout != xfs ]] || NT_DISK_GB=96; }
    lay_mirror "$layout" && disk2=(scsi1="$NT_STORAGE:$NT_DISK_GB,discard=on")
    fw=(bios=ovmf efidisk0="$NT_STORAGE:1,efitype=4m,pre-enrolled-keys=0")
    [[ $layout == *-sb ]] && fw=(bios=ovmf efidisk0="$NT_STORAGE:1,efitype=4m,pre-enrolled-keys=1")   # Secure Boot on
    [[ $layout == *-bios ]] && fw=(bios=seabios)   # legacy BIOS: GRUB, on ZFS managed by proxmox-boot-tool
    need proxmox-auto-install-assistant curl ssh python3
    [ -n "${NT_IP:-}" ] && [ -n "${NT_GW:-}" ] && [ -n "${NT_DNS:-}" ] || die "NT_IP, NT_GW and NT_DNS must be set (see $CONF)"
    [ -r "$NT_SSH_KEY.pub" ] || die "no public key $NT_SSH_KEY.pub"
    if vm_exists; then vm_ours || die "VM $VMID exists and is not a test VM: refusing"; destroy; fi
    ping -c 2 -W 1 "$IP" >/dev/null 2>&1 && die "$IP already answers: pick a free address for NT_IP"
    net_wait || die "no working internet connection for an hour"
    local free; free=$(api get "/nodes/$NODE/storage/$NT_STORAGE/status" | jget avail)
    [ -n "$free" ] && [ $(( free / 1073741824 )) -ge "$NT_MIN_FREE_GB" ] \
        || die "$NT_STORAGE has $(( ${free:-0} / 1073741824 )) GB free, less than NT_MIN_FREE_GB ($NT_MIN_FREE_GB): refusing to build"

    local base=$NT_CACHE/${url##*/}
    if [ ! -s "$base" ]; then
        log "downloading ${url##*/}"; curl -fL "${CURL_AGAIN[@]}" -o "$base.part" "$url"; mv "$base.part" "$base"; fi
    local sum=""; [ "$prod" = pve ] && sum=$NT_ISO_SHA256
    [ -n "$sum" ] || sum=$(curl -fsS "${CURL_AGAIN[@]}" "${url%/*}/SHA256SUMS" | awk -v f="${url##*/}" '$2 == f || $2 == "*" f {print $1}')
    [ -n "$sum" ] || die "no checksum for ${url##*/} (set NT_ISO_SHA256)"
    echo "$sum  $base" | sha256sum -c --quiet || { rm -f "$base"; die "ISO checksum mismatch"; }
    local pass; pass=$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9'); printf '%s\n' "$pass" >"$NT_CACHE/root-password-$VMID"
    answer "$layout" "$pass" "$(cat "$NT_SSH_KEY.pub")" >"$NT_CACHE/answer-$VMID.toml"
    local name="pp-nested-$VMID-auto.iso" w; w=$(mktemp -d "$NT_CACHE/iso.XXXXXX")
    proxmox-auto-install-assistant prepare-iso "$base" --fetch-from iso --answer-file "$NT_CACHE/answer-$VMID.toml" \
        --output "$w/$name" >/dev/null
    log "uploading the auto-install ISO"; iso_upload "$w/$name" "$name"; rm -rf "$w"

    log "creating VM $VMID ($layout)"
    # first a bare VM in the pool (needs VM.Allocate on the pool only), then its config: once it is a member, the pool's
    # rights cover /vms/$VMID too, so an API token needs no ACL on the VM itself (PVE deletes those with the VM)
    task create "/nodes/$NODE/qemu" vmid="$VMID" pool="$NT_POOL" || die "could not create VM $VMID in pool $NT_POOL"
    api set "$Q/config" tags="$(printf '%s' "$TAG;$NT_TAGS" | sed 's/;$//')" >/dev/null \
        || { task delete "$Q" purge=1; die "could not tag VM $VMID (removed it again)"; }
    task create "$Q/config" name="pp-nested-$layout" \
        tags="$(printf '%s' "$TAG;$NT_TAGS" | sed 's/;$//')" ostype=l26 machine=q35 "${fw[@]}" \
        cpu=host cores="$NT_CORES" memory="$NT_MEM" \
        scsihw=virtio-scsi-single scsi0="$NT_STORAGE:$NT_DISK_GB,discard=on" "${disk2[@]}" net0="virtio,bridge=$NT_BRIDGE" \
        serial0=socket ide2="$NT_ISO_STORAGE:iso/$name,media=cdrom" boot="order=scsi0;ide2" onboot=0 \
        description="Throwaway nested PVE for pve-patchpilot tests (tools/nested-test.sh). Safe to destroy." || die "could not configure VM $VMID"
    rm -f "$KH"; vm_start; serial_start install
    log "installing (up to 30 min)"; wait_ssh 1800 || die "the installer did not finish within 30 minutes"
    serial_stop
    api set "$Q/config" delete=ide2 boot=order=scsi0 >/dev/null
    api delete "/nodes/$NODE/storage/$NT_ISO_STORAGE/content/$NT_ISO_STORAGE:iso/$name" >/dev/null 2>&1 || true

    log "no-subscription repo, upgrade, tools"
    on "LAYOUT=$layout PRODUCT=$prod FS=$(lay_fs "$layout") GN=$NT_GUEST_NET bash -s" <<'EOS'
set -e
# errors with a timestamp, like log lines: the workflow shows only those
exec 2> >(while IFS= read -r l; do printf '%s %s\n' "$(date '+%F %T')" "$l" >&2; done)
export DEBIAN_FRONTEND=noninteractive
cat >/usr/local/bin/pp-again <<'A'
#!/bin/bash
# test-only: a command that needs the internet; if it fails, again every minute, up to 20 times
for i in $(seq 1 20); do "$@" && exit 0; echo "try $i failed: $*" >&2; sleep 60; done; exit 1
A
chmod 755 /usr/local/bin/pp-again
cd /etc/apt/sources.list.d
for f in *enterprise*.sources ceph.sources; do [ -e $f ] && ! grep -q '^Enabled: false' $f && echo 'Enabled: false' >>$f; done
. /etc/os-release
printf "Types: deb\nURIs: http://download.proxmox.com/debian/$PRODUCT\nSuites: %s\nComponents: $PRODUCT-no-subscription\nSigned-By: /usr/share/keyrings/proxmox-archive-keyring.gpg\n" "$VERSION_CODENAME" >proxmox.sources
# a freshly installed host may still be refreshing its package lists (first boot): wait for it, up to 10 minutes
for _ in $(seq 1 120); do pgrep -x 'apt-get|apt|unattended-upgr' >/dev/null || break; sleep 5; done
echo 'DPkg::Lock::Timeout "600";' >/etc/apt/apt.conf.d/90pp-lock-wait
pp-again apt-get -q -o APT::Update::Error-Mode=any update >/dev/null   # (without it: rc 0 when a list can't be fetched)
pp-again apt-get -q -y -o Dpkg::Options::=--force-confold full-upgrade >/dev/null
pp-again apt-get -q -y install git make shellcheck python3 bc curl efibootmgr jq rsync socat mokutil >/dev/null
if [ "$PRODUCT" = pve ]; then   # (a Backup Server / Mail Gateway has no guests)
# the test guests' own network: vmbr1 with DHCP (dnsmasq, on vmbr1 only) and NAT out through vmbr0. On vmbr0 every
# throwaway guest took a lease from the outer network's DHCP server, and a busy day of runs ran its pool dry.
grep -q '^auto vmbr1' /etc/network/interfaces || cat >>/etc/network/interfaces <<NET

auto vmbr1
iface vmbr1 inet static
	address $GN.1/24
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	post-up sysctl -qw net.ipv4.ip_forward=1
	post-up iptables -t nat -A POSTROUTING -s $GN.0/24 ! -o vmbr1 -j MASQUERADE
	post-down iptables -t nat -D POSTROUTING -s $GN.0/24 ! -o vmbr1 -j MASQUERADE
NET
mkdir -p /etc/dnsmasq.d
printf 'interface=vmbr1\nbind-interfaces\nexcept-interface=lo\ndhcp-range=%s.100,%s.250,2h\ndhcp-option=option:router,%s.1\ndhcp-option=option:dns-server,%s.1\n' \
    "$GN" "$GN" "$GN" "$GN" >/etc/dnsmasq.d/pp-guests.conf
ifreload -a
# installed without starting (policy-rc.d): Debian's default instance would serve DNS on every interface first
printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d; chmod 755 /usr/sbin/policy-rc.d
pp-again apt-get -q -y install dnsmasq >/dev/null || { rm -f /usr/sbin/policy-rc.d; echo "dnsmasq install failed" >&2; exit 1; }
rm -f /usr/sbin/policy-rc.d
systemctl enable dnsmasq >/dev/null 2>&1
systemctl restart dnsmasq || { echo "dnsmasq did not start:" >&2; journalctl -u dnsmasq -n 15 --no-pager >&2; ip -br addr >&2; exit 1; }
fi
if [ "$LAYOUT" = zfs-bios ] || [ "$LAYOUT" = zfs-sb ]; then   # GRUB under proxmox-boot-tool: options from /etc/default/grub, written to every ESP
    sed -i 's/^GRUB_CMDLINE_LINUX="\(.*\)"/GRUB_CMDLINE_LINUX="\1 console=ttyS0,115200 console=tty0"/' /etc/default/grub
    proxmox-boot-tool refresh >/dev/null 2>&1
elif [ "$FS" = zfs ]; then
    grep -q console=ttyS0 /etc/kernel/cmdline || sed -i 's/$/ console=ttyS0,115200 console=tty0/' /etc/kernel/cmdline
    proxmox-boot-tool refresh >/dev/null 2>&1
else
    sed -i 's/^GRUB_CMDLINE_LINUX="\(.*\)"/GRUB_CMDLINE_LINUX="\1 console=ttyS0,115200 console=tty0"/' /etc/default/grub
    update-grub >/dev/null 2>&1
fi
echo "kernels: $(ls /boot/vmlinuz-* | sed 's|/boot/vmlinuz-||' | paste -sd' ')"
EOS
    on systemctl reboot || true; sleep 20; wait_ssh 600 || die "no ssh after the first reboot"
    if [[ $layout == *-sb ]]; then   # (asked after the upgrade and a reboot: that is the state the tests run in)
        on 'mokutil --sb-state' 2>/dev/null | grep -qx 'SecureBoot enabled' || die "Secure Boot is not on in the test VM"
        log "Secure Boot is on"
    fi
    snap clean-install "$prod $layout, upgraded, tools installed"
    log "built: VM $VMID, $(on 'dpkg-query -W -f "\${Package} \${Version}\n" pve-manager proxmox-backup-server pmg-api 2>/dev/null; uname -r' | paste -sd' ')"
}

# ---------- prepare: this checkout + test guests ----------
prod_on() { on 'if command -v pveversion >/dev/null; then echo pve; elif command -v pmgversion >/dev/null; then echo pmg; else echo pbs; fi'; }
prepare() {
    guard; need rsync
    local gst="" prod; prod=$(prod_on)
    if [ "$prod" = pve ]; then
        gst=$(on 'pvesm status --content rootdir 2>/dev/null | awk "NR>1 && \$1 != \"local\" {print \$1; exit}"')
        [ -n "$gst" ] || die "no guest storage in the test VM"
    fi
    rsync -a --delete -e "${SSH[*]}" "$REPO/" "root@$IP:/root/pve-patchpilot/"
    on "GST=$gst PRODUCT=$prod bash -s" <<'EOS'
set -e
mkdir -p /var/lib/vz   # logs the tests read (on PVE a separate dataset, not part of a root rollback)
git config --global --add safe.directory /root/pve-patchpilot
cd /root/pve-patchpilot && ./install.sh >/dev/null
cat >/usr/local/sbin/pp-webhook-catcher <<"PY"
#!/usr/bin/python3 -I
# test-only: logs every POST body (pve-patchpilot WEBHOOK_URL) to /var/lib/vz/pp-notify.log (not part of a rollback)
import http.server, datetime
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        b = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8", "replace")
        with open("/var/lib/vz/pp-notify.log", "a") as f: f.write(datetime.datetime.now().isoformat(timespec="seconds") + " " + b + "\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 8099), H).serve_forever()
PY
chmod 755 /usr/local/sbin/pp-webhook-catcher
printf '[Unit]\nDescription=test-only webhook catcher\nBefore=pve-patchpilot-postboot.service\n[Service]\nExecStart=/usr/local/sbin/pp-webhook-catcher\n[Install]\nWantedBy=multi-user.target\n' \
    >/etc/systemd/system/pp-webhook-catcher.service
systemctl daemon-reload; systemctl enable --now pp-webhook-catcher.service >/dev/null 2>&1
sed -i 's|^WEBHOOK_URL=.*|WEBHOOK_URL="http://127.0.0.1:8099/"|; s|^NOTIFY_BACKENDS=.*|NOTIFY_BACKENDS=webhook|' /etc/pve-patchpilot/pve-patchpilot.conf
[ "$PRODUCT" = pve ] || exit 0   # no guests on a Backup Server / Mail Gateway
pp-again pveam update >/dev/null
T=$(pveam available --section system | awk '/debian-13-standard.*amd64/ {print $2}' | sort -V | tail -n 1)
pveam list local | grep -q "$T" || pp-again pveam download local "$T" >/dev/null
for id in 100 101; do pct status $id >/dev/null 2>&1 && pct destroy $id --purge --force >/dev/null; done
pct create 100 "local:vztmpl/$T" --hostname ct-onboot --rootfs "$GST:2" --memory 256 --net0 name=eth0,bridge=vmbr1,ip=dhcp --onboot 1 --unprivileged 1 --features nesting=1 >/dev/null
pct create 101 "local:vztmpl/$T" --hostname ct-noboot --rootfs "$GST:2" --memory 256 --net0 name=eth0,bridge=vmbr1,ip=dhcp --onboot 0 --unprivileged 1 --features nesting=1 >/dev/null
pct start 100; pct start 101
EOS
    snap prepared "checkout $(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo '?') installed$([ "$prod" = pve ] && echo ", CT100 + CT101")"
    log "prepared: $(on 'cd /root/pve-patchpilot && git log --oneline -1')"
}

# ---------- Proxmox Backup Server for the pbs scenario: installed next to PVE in the test VM (supported by Proxmox),
# a datastore on the root pool, a PVE storage with an API token of root@pam. Only while e2e runs. ----------
PBS_STORE=pp-pbs
pbs_on() {
    on "S=$PBS_STORE bash -s" <<'EOS'
set -e
if ! command -v proxmox-backup-manager >/dev/null; then
    printf 'Types: deb\nURIs: http://download.proxmox.com/debian/pbs\nSuites: %s\nComponents: pbs-no-subscription\nSigned-By: /usr/share/keyrings/proxmox-archive-keyring.gpg\n' \
        "$(. /etc/os-release; echo "$VERSION_CODENAME")" >/etc/apt/sources.list.d/pp-pbs.sources
    pp-again apt-get -q -o APT::Update::Error-Mode=any update >/dev/null
    DEBIAN_FRONTEND=noninteractive pp-again apt-get -q -y install proxmox-backup-server >/dev/null
fi
systemctl is-active --quiet proxmox-backup-proxy || systemctl start proxmox-backup-proxy
proxmox-backup-manager datastore list --output-format json | grep -q '"pp-e2e"' || { mkdir -p /var/lib/pp-pbs; proxmox-backup-manager datastore create pp-e2e /var/lib/pp-pbs >/dev/null; }
proxmox-backup-manager user delete-token root@pam pp-e2e >/dev/null 2>&1 || true
# (generate-token has no --output-format: it prints "Result: {...}"; the secret is the only UUID in it)
tok=$(proxmox-backup-manager user generate-token root@pam pp-e2e | grep -oE '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' | head -n 1)
[ -n "$tok" ] || { echo "no API token secret in generate-token's output" >&2; exit 1; }
proxmox-backup-manager acl update /datastore/pp-e2e DatastoreAdmin --auth-id 'root@pam!pp-e2e'
fp=$(proxmox-backup-manager cert info | sed -n 's/^Fingerprint (sha256): //p')
pvesm remove "$S" 2>/dev/null || true
pvesm add pbs "$S" --server 127.0.0.1 --datastore pp-e2e --username 'root@pam!pp-e2e' --password "$tok" --fingerprint "$fp" --content backup
for _ in $(seq 1 30); do pvesm status --storage "$S" 2>/dev/null | awk 'NR == 2 {print $3}' | grep -qx active && exit 0; sleep 2; done
echo "storage $S not active" >&2; exit 1
EOS
}
pbs_off() {
    on "S=$PBS_STORE bash -s" <<'EOS' || true
pvesm remove "$S" 2>/dev/null
proxmox-backup-manager datastore remove pp-e2e >/dev/null 2>&1; rm -rf /var/lib/pp-pbs
proxmox-backup-manager user delete-token root@pam pp-e2e >/dev/null 2>&1
EOS
}

# ---------- a network share for the qcow2 scenario: NFS or CIFS on the loopback, only while e2e runs (a hard NFS mount
# whose server stops first can hang a reboot, so it never stays for the host tests) ----------
nfs_on() { # STORAGE
    on "S=$1 bash -s" <<'EOS'
set -e
command -v exportfs >/dev/null || DEBIAN_FRONTEND=noninteractive pp-again apt-get -q -y install nfs-kernel-server >/dev/null
mkdir -p /srv/pp-nfs
grep -q '^/srv/pp-nfs ' /etc/exports 2>/dev/null || echo '/srv/pp-nfs 127.0.0.1(rw,sync,no_root_squash,no_subtree_check)' >>/etc/exports
systemctl enable --now nfs-server >/dev/null 2>&1; exportfs -ra
pvesm status --storage "$S" >/dev/null 2>&1 || pvesm add nfs "$S" --server 127.0.0.1 --export /srv/pp-nfs --content images,rootdir --options vers=4.2
for _ in $(seq 1 30); do pvesm status --storage "$S" 2>/dev/null | awk 'NR == 2 {print $3}' | grep -qx active && exit 0; sleep 2; done
echo "storage $S not active" >&2; exit 1
EOS
}
nfs_off() { # STORAGE
    on "S=$1 bash -s" <<'EOS' || true
pvesm remove "$S" 2>/dev/null; umount -f -l "/mnt/pve/$S" 2>/dev/null
sed -i '\#^/srv/pp-nfs #d' /etc/exports; exportfs -ra; systemctl disable --now nfs-server >/dev/null 2>&1; rm -rf /srv/pp-nfs
EOS
}
cifs_on() { # STORAGE
    on "S=$1 bash -s" <<'EOS'
set -e
if ! command -v smbd >/dev/null; then   # installed without starting (policy-rc.d): Debian's default serves every interface
    printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d; chmod 755 /usr/sbin/policy-rc.d; r=0
    DEBIAN_FRONTEND=noninteractive pp-again apt-get -q -y install samba >/dev/null || r=1
    rm -f /usr/sbin/policy-rc.d; [ $r = 0 ]
fi
mkdir -p /srv/pp-cifs
printf '%s\n' '[global]' 'interfaces = lo' 'bind interfaces only = yes' 'disable netbios = yes' 'smb ports = 445' 'load printers = no' \
    '[pp-cifs]' 'path = /srv/pp-cifs' 'read only = no' 'valid users = ppcifs' >/etc/samba/smb.conf
id ppcifs >/dev/null 2>&1 || useradd -M -s /usr/sbin/nologin ppcifs
chown ppcifs: /srv/pp-cifs
p=$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9'); printf '%s\n%s\n' "$p" "$p" | smbpasswd -s -a ppcifs >/dev/null
systemctl restart smbd
pvesm status --storage "$S" >/dev/null 2>&1 || pvesm add cifs "$S" --server 127.0.0.1 --share pp-cifs --username ppcifs --password "$p" --content images
for _ in $(seq 1 30); do pvesm status --storage "$S" 2>/dev/null | awk 'NR == 2 {print $3}' | grep -qx active && exit 0; sleep 2; done
echo "storage $S not active" >&2; exit 1
EOS
}
cifs_off() { # STORAGE
    on "S=$1 bash -s" <<'EOS' || true
pvesm remove "$S" 2>/dev/null; umount -f -l "/mnt/pve/$S" 2>/dev/null
systemctl disable --now smbd >/dev/null 2>&1; smbpasswd -x ppcifs >/dev/null 2>&1; userdel ppcifs 2>/dev/null; rm -rf /srv/pp-cifs
EOS
}

# ---------- run ----------
RESULTS=()
result() { RESULTS+=("$1 $2"); log "$1: $2"; }
host_test() { # NAME COMMAND REPORT-FILE: a self-test that reboots the VM; snapshot first, rollback if it never comes back
    local name=$1 cmd=$2 rep=$3 end r=""
    snap "pre-$name" "before $name"
    on "rm -f $rep; nohup $cmd --yes </dev/null >/var/lib/vz/$name.log 2>&1 &"
    serial_start "$name"; end=$(( $(date +%s) + 2400 ))
    local down_since=""
    while [ "$(date +%s)" -lt "$end" ]; do
        sleep 15
        if r=$(timeout 15 "${SSH[@]}" "root@$IP" "cat $rep 2>/dev/null" </dev/null 2>/dev/null); then
            down_since=""; grep -qE 'ALL PASSED|FAILED' <<<"$r" && break
        else
            down_since=${down_since:-$(date +%s)}
            if [ $(( $(date +%s) - down_since )) -gt 600 ]; then
                serial_stop; result "$name" "FAILED: no ssh for 10 minutes (serial: $NT_OUT/serial-$name.log)"; rollback "pre-$name"; return 1
            fi
        fi
    done
    serial_stop; printf '%s\n' "$r" >"$NT_OUT/$name-report.txt"
    grep -q 'ALL PASSED' <<<"$r" && { result "$name" "ALL PASSED"; return 0; }
    result "$name" "FAILED (report: $NT_OUT/$name-report.txt)"; return 1
}
host_checks_test() { # a HOST_CHECKS entry that only passes in the boot before the reboot: the host must roll itself back
    local h="" end; snap pre-host-checks "before host-checks"
    on 'sed -i "/^HOST_CHECKS=/d" /etc/pve-patchpilot/pve-patchpilot.conf
        printf "HOST_CHECKS=(\"tcp:127.0.0.1:1\" \"cmd:grep -q %s /proc/sys/kernel/random/boot_id\")\n" "$(cat /proc/sys/kernel/random/boot_id)" >>/etc/pve-patchpilot/pve-patchpilot.conf
        pve-patchpilot doctor' >"$NT_OUT/host-checks.log" 2>&1 || true
    on 'pve-patchpilot host --test-root-snapshot good --yes' >>"$NT_OUT/host-checks.log" 2>&1 || true
    serial_start host-checks; end=$(( $(date +%s) + 1200 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        sleep 15; h=$(timeout 15 "${SSH[@]}" "root@$IP" 'cat /var/lib/pve-patchpilot/host-hold' </dev/null 2>/dev/null) && [ -n "$h" ] && break
    done
    serial_stop; echo "hold: $h" >>"$NT_OUT/host-checks.log"
    if [[ $h == *"rolled back: host check failed: cmd:grep"* && $h != *tcp:* ]] && grep -q '✓ host check: cmd:grep' "$NT_OUT/host-checks.log" &&
       grep -q '! host check fails: tcp:127.0.0.1:1' "$NT_OUT/host-checks.log"; then
        on 'pve-patchpilot host --release-hold' >/dev/null; result host-checks "passed (own check failed after the reboot -> rolled back; one failing before is ignored)"; return 0
    fi
    result host-checks "FAILED (log: $NT_OUT/host-checks.log, serial-host-checks.log)"; [ -n "$h" ] || rollback pre-host-checks; return 1
}
trial_ok() { on '[ -d /sys/firmware/efi ] || [ -s /etc/kernel/proxmox-boot-uuids ]'; }   # -> rc 0: this host can do the kernel trial
plain_reboot() { # reboot the VM the ordinary way -> rc 0 once it is up again (a new boot ID), rc 1 after 10 minutes
    local b; b=$(on 'cat /proc/sys/kernel/random/boot_id'); on systemctl reboot || true
    new_boot "$b"
}
new_boot() { # OLD-BOOT-ID -> rc 0 once the VM runs another boot, rc 1 after 10 minutes
    local b=$1 n end
    end=$(( $(date +%s) + 600 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        sleep 10; n=$(timeout 15 "${SSH[@]}" "root@$IP" 'cat /proc/sys/kernel/random/boot_id' </dev/null 2>/dev/null) || continue
        [ -n "$n" ] && [ "$n" != "$b" ] && { sleep 30; return 0; }
    done
    return 1
}
second_try() { # SUITE STARTED FIRST-RESULT: after a failure; rc 0 = try again (the connection was down meanwhile)
    local n i; n=$(net_down_since "$NT_OUT/net-down.log" "$2")
    net_suite "$1" && [ "$n" -gt 0 ] || return 1
    log "$1 failed, and the internet connection was down meanwhile ($n checks): waiting for it, then once more"
    for (( i = $3; i < ${#RESULTS[@]}; i++ )); do RESULTS[i]="first try, connection down ($n checks): ${RESULTS[i]}"; done
    local d=$NT_OUT/first-try-${1%%:*}; mkdir -p "$d"; find "$NT_OUT" -maxdepth 1 -type f ! -name net-down.log -exec cp -a -t "$d" {} +
    net_wait || { log "no working internet connection for an hour: no second try"; return 1; }
    rollback prepared || log "could not roll back to the snapshot prepared: trying as it is"
}
run() {
    guard; local s try started first all=0 rc=0 prod begin; prod=$(prod_on); begin=$(date +%s)
    on 'cd /root/pve-patchpilot && git log --oneline -1' >"$NT_OUT/commit.txt" || true
    net_watch "$NT_OUT/net-down.log" </dev/null >/dev/null 2>&1 & NET_PID=$!
    for s in "$@"; do for try in 1 2; do
        if [ $try = 1 ]; then all=$(( all | rc )); rc=0; started=$(date +%s); first=${#RESULTS[@]}
        else [ $rc = 1 ] && second_try "$s" "$started" "$first" || break; rc=0; fi
        if [ "$prod" != pve ] && [[ $s == e2e:* || $s == enc || $s == kuma || $s == byhand ]]; then result "$s" "skipped: no guests on a $prod host"; continue; fi
        case $s in
            hostrun)
                # a real host run (without the reboot: the self-tests cover that), then doctor, then (no PVE
                # notification system there) a test mail through the local sendmail
                local hl hr hd hm
                hl=$NT_OUT/hostrun.log
                hr=0; on 'rm -rf /tmp/pp-hr && cp -a /etc/pve-patchpilot /tmp/pp-hr && printf "HOST_REBOOT=0\nNOTIFY_BACKENDS=\"webhook mail\"\n" >>/tmp/pp-hr/pve-patchpilot.conf &&
                    PP_CONF_DIR=/tmp/pp-hr pve-patchpilot host' >"$hl" 2>&1 || hr=$?
                hd=$(on 'PP_CONF_DIR=/tmp/pp-hr pve-patchpilot doctor 2>&1' | tee "$NT_OUT/doctor.log" | grep -c '✗') || true   # (set -e: grep -c exits 1 when it counts 0)
                # (a service "not running" on a fresh host means a wrong name in our list: the after-boot check would never miss it)
                grep -q 'not running:' "$NT_OUT/doctor.log" && hd="$hd, service not running"
                hm=$(on 'PP_CONF_DIR=/tmp/pp-hr pve-patchpilot doctor --send-test >/dev/null 2>&1; sleep 5; journalctl --since -2min --no-pager 2>/dev/null | grep -c "postfix/pickup.*uid=0"') || true
                if [ "$hr" = 0 ] && grep -q 'SUMMARY' "$hl" && ! grep -q 'mail delivery failed' "$hl" && [ "${hd:-1}" = 0 ] && { [ "$prod" = pve ] || [ "${hm:-0}" -ge 1 ]; }; then
                    result hostrun "passed ($(grep -o 'SUMMARY .*' "$hl" | tail -n 1); doctor: no ✗$([ "$prod" = pve ] || echo "; test mail taken by postfix"))"
                else result hostrun "FAILED (rc $hr, doctor ✗: $hd, mails: $hm; logs: $hl $NT_OUT/doctor.log)"; rc=1; fi ;;
            hostupdate|hostupdate:*) hostupdate "$s" || rc=1 ;;
            unit)
                if on 'cd /root/pve-patchpilot && make check' >"$NT_OUT/unit.log" 2>&1; then result unit "passed ($(grep -E 'passed=' "$NT_OUT/unit.log" | paste -sd' '))"
                else result unit "FAILED (log: $NT_OUT/unit.log)"; rc=1; fi ;;
            host)
                on 'pve-patchpilot host --check-root-snapshot' >"$NT_OUT/check-root-snapshot.log" 2>&1 \
                    && result check-root-snapshot "ok" || { result check-root-snapshot "FAILED (log: $NT_OUT/check-root-snapshot.log)"; rc=1; }
                # HOST_CHECKS in the self-test: one that passes, one that fails before and after (must not count)
                on 'cp -a /etc/pve-patchpilot/pve-patchpilot.conf /root/pp-conf-keep && printf "HOST_CHECK_WAIT=20\nHOST_CHECKS=(\"mount:/proc\" \"tcp:127.0.0.1:1\")\n" >>/etc/pve-patchpilot/pve-patchpilot.conf'
                host_test root-snapshot "pve-patchpilot host --test-root-snapshot all" /var/lib/pve-patchpilot/host-test-report.txt || rc=1
                # still in the boot that rolled back: the next upgrade must be able to take a root snapshot again
                on 'cat /proc/cmdline; pve-patchpilot host --check-root-snapshot' >"$NT_OUT/check-after-rollback.log" 2>&1 \
                    && result check-after-rollback "ok" || { result check-after-rollback "FAILED (log: $NT_OUT/check-after-rollback.log)"; rc=1; }
                host_checks_test || rc=1
                on 'mv /root/pp-conf-keep /etc/pve-patchpilot/pve-patchpilot.conf'
                if ! trial_ok; then   # nothing there can boot a kernel just once: the setup must say so
                    if ! on 'pve-patchpilot host --setup-kernel-trial --yes' >"$NT_OUT/setup-kernel-trial.log" 2>&1 && grep -q 'not booted via UEFI' "$NT_OUT/setup-kernel-trial.log"
                    then result kernel-trial "refused, as it must be on this layout"; else result kernel-trial "FAILED: not refused (log: $NT_OUT/setup-kernel-trial.log)"; rc=1; fi
                elif [ "$(on 'ls /boot/vmlinuz-* | wc -l')" -ge 2 ]; then
                    on 'pve-patchpilot host --setup-kernel-trial --yes' >"$NT_OUT/setup-kernel-trial.log" 2>&1 \
                        || { result kernel-trial "FAILED: setup (log: $NT_OUT/setup-kernel-trial.log)"; rc=1; continue; }
                    host_test kernel-trial "pve-patchpilot host --test-kernel-trial" /var/lib/pve-patchpilot/kernel-test-report.txt || rc=1
                else result kernel-trial "skipped: only one kernel installed"; fi ;;
            enc)
                on 'zfs list -H rpool >/dev/null 2>&1' || { result enc "skipped: no ZFS pool rpool"; continue; }
                if ! on 'bash -s' >"$NT_OUT/enc-setup.log" 2>&1 <<'EOS'; then result enc "FAILED: setup (log: $NT_OUT/enc-setup.log)"; rc=1; continue; fi
set -e
echo pp-nested-passphrase | zfs create -o encryption=on -o keyformat=passphrase -o keylocation=prompt rpool/pp-enc
pvesm add zfspool pp-enc --pool rpool/pp-enc --content rootdir,images
t=$(pveam list local | awk 'NR > 1 && /debian-13-standard/ {print $1}' | head -n 1)
if [ -z "$t" ]; then n=$(pveam available --section system | awk '{print $2}' | grep '^debian-13-standard' | sort -V | tail -n 1); pveam download local "$n" >/dev/null; t=local:vztmpl/$n; fi
pct create 9950 "$t" --hostname pp-enc --rootfs pp-enc:2 --memory 512 --unprivileged 1 --net0 name=eth0,bridge=vmbr1,ip=dhcp --onboot 1 >/dev/null
# (snap shuts the VM down, which unloads the key: every test must load it and start the guest itself, just before)
cat >/root/pp-enc-go <<'GO'
#!/bin/bash
[ "$(zfs get -H -o value keystatus rpool/pp-enc)" = available ] || echo pp-nested-passphrase | zfs load-key rpool/pp-enc || exit 1
pct status 9950 | grep -q running || pct start 9950 || exit 1
for _ in $(seq 1 30); do pct exec 9950 -- true 2>/dev/null && break; sleep 2; done
pct status 9950 | grep -q running || exit 1
echo "enc guest running before: yes"
[ $# = 0 ] || exec "$@"
GO
chmod 755 /root/pp-enc-go
/root/pp-enc-go
EOS
                # first one reboot without a rollback, with the guest running before it: what did the check after boot say?
                local ej er ed eb
                snap pre-enc-good "before the enc reboot"; eb=$(on 'cat /proc/sys/kernel/random/boot_id')
                on '/root/pp-enc-go pve-patchpilot host --test-root-snapshot good --yes' >"$NT_OUT/enc-good.log" 2>&1 || true
                new_boot "$eb" || { result enc "FAILED: no ssh after the reboot"; rc=1; rollback pre-enc-good; continue; }
                on 'for _ in $(seq 1 60); do journalctl -b -t pve-patchpilot-host | grep -q POSTBOOT && break; sleep 5; done; journalctl -b -t pve-patchpilot-host --no-pager' >"$NT_OUT/enc-postboot.log" 2>&1 || true
                ej=$(grep -c "CT9950 was running before reboot; not started: encryption key not loaded (rpool/pp-enc)" "$NT_OUT/enc-postboot.log") || true
                grep -q 'POSTBOOT ok' "$NT_OUT/enc-postboot.log" || ej=0   # ...and the host must count as fine
                grep -q 'enc guest running before: yes' "$NT_OUT/enc-good.log" || ej=0     # ...with the guest really running before
                er=$(on 'pve-patchpilot guests --guest 9950 2>&1 | grep -o "RESULT .*" | tail -n 1') || true
                ed=$(on 'pve-patchpilot doctor 2>&1 | grep -c "with the key not loaded: rpool/pp-enc"') || true
                { echo "post-boot journal lines: $ej"; echo "guest run: $er"; echo "doctor lines: $ed"; } >"$NT_OUT/enc-checks.txt"
                if [ "${ej:-0}" -ge 1 ] && [[ $er == *status=skipped*reason=key-not-loaded* ]] && [ "${ed:-0}" -ge 1 ]; then result enc-checks "passed (post-boot, guest run, doctor)"
                else result enc-checks "FAILED ($(paste -sd';' "$NT_OUT/enc-checks.txt"))"; rc=1; fi
                # then the full self-test with its forced rollback, again with the guest running before
                host_test enc-root-snapshot "/root/pp-enc-go pve-patchpilot host --test-root-snapshot all" /var/lib/pve-patchpilot/host-test-report.txt || rc=1
                on 'grep -q "enc guest running before: yes" /var/lib/vz/enc-root-snapshot.log' || { result enc-root-snapshot-guest "FAILED: the guest was not running before the test"; rc=1; }
                on 'echo pp-nested-passphrase | zfs load-key rpool/pp-enc 2>/dev/null; pct stop 9950 >/dev/null 2>&1; pct destroy 9950 --purge >/dev/null 2>&1; pvesm remove pp-enc; zfs destroy -r rpool/pp-enc; rm -f /root/pp-enc-go' >/dev/null 2>&1 || true ;;
            kuma)
                # Uptime Kuma in a guest of this host: windows around that guest's own update, a forced rollback and the
                # host's reboot (Kuma goes down and comes back each time)
                snap pre-kuma "before kuma"
                if ! on 'bash -s' >"$NT_OUT/kuma-setup.log" 2>&1 <<'EOS'; then result kuma "FAILED: setup (log: $NT_OUT/kuma-setup.log)"; rc=1; continue; fi
set -ex
t=$(pveam list local | awk 'NR > 1 && /debian-13-standard/ {print $1}' | head -n 1)
if [ -z "$t" ]; then pveam update >/dev/null; n=$(pveam available --section system | awk '{print $2}' | grep '^debian-13-standard' | sort -V | tail -n 1); pveam download local "$n" >/dev/null; t=local:vztmpl/$n; fi
st=$(pvesm status --content rootdir | awk 'NR > 1 && $1 ~ /^local-(lvm|zfs)$/ {print $1; exit}')
pct create 9960 "$t" --hostname pp-kuma --rootfs "$st:8" --memory 1536 --cores 2 --unprivileged 1 --features nesting=1 --net0 name=eth0,bridge=vmbr1,ip=dhcp --onboot 1 >/dev/null
pct start 9960; for _ in $(seq 1 30); do pct exec 9960 -- sh -c 'ip -4 route | grep -q default' && break; sleep 2; done
pct exec 9960 -- sh -c 'export DEBIAN_FRONTEND=noninteractive; apt-get -qq update && apt-get -qq install -y docker.io >/dev/null 2>&1
    for i in 1 2 3; do docker pull -q louislam/uptime-kuma:2 && break; sleep 20; done
    docker run -d --name kuma --restart=always -p 3001:3001 -e UPTIME_KUMA_DB_TYPE=sqlite -v kuma:/app/data louislam/uptime-kuma:2'
ip=$(pct exec 9960 -- ip -4 -o addr show eth0 | awk '{sub("/.*", "", $4); print $4; exit}')
for _ in $(seq 1 60); do curl -fs "http://$ip:3001/socket.io/?EIO=4&transport=polling" | grep -q '^0{' && break; sleep 3; done
python3 -I - "http://$ip:3001" <<'PY'
import sys; sys.path.insert(0, "/root/pve-patchpilot/lib/pve-patchpilot"); import kuma
k = kuma.Kuma(sys.argv[1], 60); k.call("setup", "admin", "Pp-nested-1"); k.login("admin", "Pp-nested-1", "")
k.call("add", {"name": "Homelab", "type": "port", "hostname": "127.0.0.1", "port": 3001, "interval": 20, "retryInterval": 20, "resendInterval": 0, "maxretries": 0, "timeout": 10,
    "parent": None, "notificationIDList": {}, "accepted_statuscodes": ["200-299"], "conditions": [], "maxredirects": 10, "active": True, "kafkaProducerBrokers": [],
    "kafkaProducerSaslOptions": {}, "rabbitmqNodes": []})
PY
cp -a /etc/pve-patchpilot/pve-patchpilot.conf /root/pp-kuma-keep
printf "KUMA_URL=http://%s:3001\nKUMA_USER=admin\nKUMA_PASSWORD=Pp-nested-1\nKUMA_HOST_MONITORS=(Homelab)\nHOST_REBOOT=1\n" "$ip" >>/etc/pve-patchpilot/pve-patchpilot.conf
printf 'BISECT=0\nKUMA_MONITORS=(Homelab)\n' >/etc/pve-patchpilot/guests.d/9960.conf
cat >/root/pp-kuma-n <<'GO'
#!/bin/bash
# how many windows does Kuma have? (once it answers)
. /root/pve-patchpilot/lib/pve-patchpilot/common.sh
export PP_KUMA_URL=$KUMA_URL
for _ in $(seq 1 30); do
    n=$(python3 -I -c 'import os, sys; sys.path.insert(0, "/root/pve-patchpilot/lib/pve-patchpilot"); import kuma
k = kuma.Kuma(os.environ["PP_KUMA_URL"]); k.login("admin", "Pp-nested-1", ""); print(len(k.wait("maintenanceList")))' 2>/dev/null) && break; sleep 5
done; echo "windows: $n"
GO
chmod 755 /root/pp-kuma-n
EOS
                local kl kb kp kok=1; kl=$NT_OUT/kuma.log
                { on 'pve-patchpilot doctor | grep "Uptime Kuma"; echo "#### update"; pve-patchpilot guests --guest 9960 2>&1; /root/pp-kuma-n
                      echo "#### rollback"; pve-patchpilot guests --guest 9960 --simulate-health-failure 2>&1; /root/pp-kuma-n'
                  kb=$(on 'cat /proc/sys/kernel/random/boot_id'); echo "#### host"; on 'touch /run/reboot-required; pve-patchpilot host 2>&1'
                  new_boot "$kb" || echo "NO SSH after the reboot"
                  on 'for _ in $(seq 1 90); do journalctl -b -t pve-patchpilot-host | grep -q POSTBOOT && break; sleep 5; done; journalctl -b -t pve-patchpilot-host --no-pager -o cat; /root/pp-kuma-n'
                } >"$kl" 2>&1 || true
                part() { sed -n "/^#### $1/,/^#### /p" "$kl"; }
                grep -q '✓ Uptime Kuma: login works, 1 monitor' "$kl" || kok=0
                for kp in update rollback host; do
                    part "$kp" | grep -qE 'maintenance window [0-9]+ open' && part "$kp" | grep -qE 'maintenance window [0-9]+ closed' && part "$kp" | grep -qx 'windows: 0' || { kok=0; echo "-> $kp: not as expected" >>"$kl"; }
                done
                part update | grep -qE 'RESULT .*status=(updated|ok)' && part rollback | grep -q 'status=rolled-back' && part host | grep -q 'POSTBOOT ok' || kok=0
                if [ "$kok" = 1 ]; then result kuma "passed (guest update, forced rollback, host reboot: each window opened and closed)"; else result kuma "FAILED (log: $kl)"; rc=1; fi
                on 'pct stop 9960; pct destroy 9960 --purge; mv /root/pp-kuma-keep /etc/pve-patchpilot/pve-patchpilot.conf; rm -f /etc/pve-patchpilot/guests.d/9960.conf /root/pp-kuma-n' >/dev/null 2>&1 || true ;;
            byhand)
                # reboots by hand with the kernel trial set up. 1: the admin pins the older kernel. It must boot, and a host run
                # must leave it alone. 2: no pin any more and HOST_REBOOT=0, that older kernel is still the saved default: a host
                # run must make the newest kernel the default, so that a plain reboot boots it
                trial_ok || { result byhand "skipped: no kernel trial on this layout"; continue; }
                [ "$(on 'ls /boot/vmlinuz-*-pve | wc -l')" -ge 2 ] || { result byhand "skipped: only one kernel installed"; continue; }
                snap pre-byhand "before byhand"
                if ! on 'bash -s' >"$NT_OUT/byhand-setup.log" 2>&1 <<'EOS'; then result byhand "FAILED: setup (log: $NT_OUT/byhand-setup.log)"; rc=1; continue; fi
set -ex
pve-patchpilot host --setup-kernel-trial --yes
old=$(ls /boot/vmlinuz-*-pve | sed 's|.*/vmlinuz-||' | sort -V | head -n 1)
[ "$old" != "$(uname -r)" ]
proxmox-boot-tool kernel pin "$old"
if [ -s /etc/kernel/proxmox-boot-uuids ]; then proxmox-boot-tool refresh; else grep "set default=" /boot/grub/grub.cfg; fi
c=/etc/pve-patchpilot/pve-patchpilot.conf; sed -i '/^HOST_REBOOT=/d' "$c"; echo HOST_REBOOT=0 >>"$c"
echo "$old" >/root/byhand-old
EOS
                local bo b1 b2 bn bp
                plain_reboot || { result byhand "FAILED: no ssh after the reboot into the pinned kernel"; rc=1; rollback pre-byhand; continue; }
                bo=$(on 'cat /root/byhand-old'); b1=$(on 'uname -r')
                [ "$b1" = "$bo" ] || { result byhand "FAILED ($bo is pinned, but a reboot by hand ran $b1; log: $NT_OUT/byhand-setup.log)"; rc=1; rollback pre-byhand; continue; }
                on 'pve-patchpilot host' >"$NT_OUT/byhand-pinned.log" 2>&1 || true
                bp=$(grep -c "pinned=$bo need_reboot=0" "$NT_OUT/byhand-pinned.log") || true
                if [ "$bp" != 1 ] || ! on 'bash -s' >>"$NT_OUT/byhand-setup.log" 2>&1 <<'EOS'; then result byhand "FAILED: on the pinned kernel (logs: $NT_OUT/byhand-pinned.log, byhand-setup.log)"; rc=1; rollback pre-byhand; continue; fi
set -ex
old=$(cat /root/byhand-old); st=/var/lib/pve-patchpilot/kernel-trial.conf
proxmox-boot-tool kernel unpin
if grep -qE "sdboot|pbtgrub" "$st"; then   # proxmox-boot-tool keeps the default kernel (legacy BIOS too): our own pin, as after a trial that failed
    proxmox-boot-tool kernel pin "$old"; proxmox-boot-tool refresh
    sed -i '/^OWN_PIN=/d' "$st"; echo "OWN_PIN='$old'" >>"$st"
else   # GRUB: the pinned kernel has become the saved default
    grub-editenv - list; grub-editenv - list | grep "^saved_entry=.*>gnulinux-$old-advanced-"
fi
EOS
                on 'pve-patchpilot host' >"$NT_OUT/byhand-host.log" 2>&1 || true
                bn=$(on "ls /boot/vmlinuz-*-pve | sed 's|.*/vmlinuz-||' | sort -V | tail -n 1")
                plain_reboot || { result byhand "FAILED: no ssh after the reboot by hand"; rc=1; rollback pre-byhand; continue; }
                b2=$(on 'uname -r')
                if [ "$b1" = "$bo" ] && [ "$bn" != "$bo" ] && [ "$b2" = "$bn" ]; then result byhand "passed (pinned $b1, then $b2)"
                else result byhand "FAILED (older $bo, ran $b1; newest $bn, a reboot by hand ran $b2; log: $NT_OUT/byhand-host.log)"; rc=1; fi
                rollback pre-byhand ;;
            e2e:*)
                local sc=${s#e2e:} gst lg fst="" pst="" share=cifs; lg=$NT_OUT/e2e-${sc//,/-}.log
                # second try: only what failed or did not get its turn
                [ $try = 1 ] || { sc=$(sed -n 's/^ *to run again: //p' "$lg" | tail -n 1); sc=${sc:-${s#e2e:}}; lg=$NT_OUT/e2e-second-try.log; }
                gst=$(on 'pvesm status --content rootdir 2>/dev/null | awk "NR>1 && \$1 != \"local\" {print \$1; exit}"')
                if [[ ,$sc, == *,qcow2,* ]]; then
                    on 'zfs list -H rpool >/dev/null 2>&1' && share=nfs
                    "${share}_on" "pp-$share" >"$NT_OUT/$share-setup.log" 2>&1 && fst="dir pp-$share" ||
                        { "${share}_off" "pp-$share"; result "e2e $sc" "FAILED: ${share^^} setup (log: $NT_OUT/$share-setup.log): $(tail -n 1 "$NT_OUT/$share-setup.log")"; rc=1; continue; }
                fi
                if [[ ,$sc, == *,pbs,* ]]; then pbs_on >"$NT_OUT/pbs-setup.log" 2>&1 && pst=$PBS_STORE || { result "e2e $sc" "FAILED: Proxmox Backup Server setup (log: $NT_OUT/pbs-setup.log): $(tail -n 1 "$NT_OUT/pbs-setup.log")"; rc=1; [ -z "$fst" ] || "${share}_off" "pp-$share"; continue; }; fi
                if on "cd /root/pve-patchpilot && E2E_STORAGE=$gst E2E_FILE_STORAGES='$fst' E2E_PBS_STORAGE='$pst' E2E_BRIDGE=vmbr1 E2E_LOG_DIR=/var/lib/vz/e2e-logs tests/e2e.sh --only $sc" >"$lg" 2>&1; then
                    result "e2e $sc" "passed ($(sed 's/\x1b\[[0-9;]*m//g' "$lg" | grep -oE 'passed=[0-9]+ failed=[0-9]+' | tail -n 1))"
                else result "e2e $sc" "FAILED ($(sed 's/\x1b\[[0-9;]*m//g' "$lg" | grep -oE 'passed=[0-9]+ failed=[0-9]+' | tail -n 1); log: $lg)"; rc=1
                    on 'cd /var/lib/vz/e2e-logs 2>/dev/null && tar cz . && rm -rf /var/lib/vz/e2e-logs' >"${lg%.log}-runs.tgz" || true; fi
                [ -z "$fst" ] || "${share}_off" "pp-$share"
                [ -z "$pst" ] || pbs_off ;;
            *) die "unknown suite: $s" ;;
        esac
    done; done
    { echo "pve-patchpilot nested test, $(date -Is)"; echo "commit: $(cat "$NT_OUT/commit.txt")"
      echo "host: $(on 'pveversion 2>/dev/null || dpkg-query -W -f "\${Package} \${Version}\n" proxmox-backup-server pmg-api 2>/dev/null; uname -r; proxmox-boot-tool status 2>/dev/null | grep -iE "configured with|uefi|legacy" | head -n 2' | paste -sd' ')"
      echo "root filesystem: $(on 'findmnt -rno FSTYPE,SOURCE /')"   # what the installer really made of the layout
      echo "internet connection: down in $(net_down_since "$NT_OUT/net-down.log" "$begin") checks (one every $NET_PAUSE s)"
      printf '%s\n' "${RESULTS[@]}"; } | tee "$NT_OUT/summary.txt"
    return $(( all | rc ))
}

destroy() {
    vm_exists || { log "VM $VMID does not exist"; return 0; }
    vm_ours || die "VM $VMID is not a test VM: refusing to destroy it"
    vm_stop || true; task delete "$Q" purge=1 destroy-unreferenced-disks=1; rm -f "$KH"; log "VM $VMID destroyed"
}

case ${1:-} in
    build) build "${2:-}" ;;
    prepare) prepare ;;
    run) shift; [ $# -gt 0 ] || die "run what? unit | host | e2e:SCENARIOS"; run "$@" ;;
    ssh) shift; guard; on "$@" ;;
    status) if vm_exists; then echo "VM $VMID: $(vm_state); test VM: $(vm_ours && echo yes || echo NO)"; api get "$Q/snapshot" | python3 -I -c 'import json,sys; print("snapshots:", " ".join(s["name"] for s in json.load(sys.stdin)))'
            else echo "VM $VMID: none"; fi ;;
    destroy) destroy ;;
    *) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
