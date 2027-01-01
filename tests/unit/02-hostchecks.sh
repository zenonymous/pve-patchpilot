#!/bin/bash
# Unit tests: discover, notifications, what the host is checked for after an update. Run it alone: bash tests/run.sh hostchecks
. "${BASH_SOURCE[0]%/*}/../unit.sh"

D=$PP_FIXTURES/discover
echo "== discover parsers"
eq "listeners webapp (loopback/22/25 skipped, dedup v4/v6)" "3000 next-server|3001 next-server|7575 nginx" "$(parse_listeners <"$D/ss-webapp.txt" | paste -sd'|')"
eq "listeners pihole"   "53 pihole-FTL|80 pihole-FTL|443 pihole-FTL" "$(parse_listeners <"$D/ss-pihole.txt" | paste -sd'|')"
eq "listeners docker host (127.0.0.53%lo skipped)" "2283 docker-proxy|3000 docker-proxy|8080 docker-proxy|8081 docker-proxy|27017 docker-proxy" "$(parse_listeners <"$D/ss-docker.txt" | paste -sd'|')"
eq "listeners: LLMNR/rpcbind skipped" "8080 app" "$(parse_listeners <"$D/ss-vm.txt" | paste -sd'|')"
eq "docker ports -> container + project" "2283 app_server app|3000 dash app|8081 old-admin old|9000 loose -" "$(parse_docker_ports <"$D/docker-ps.txt" | paste -sd'|')"
eq "gh_release_of"      "uptime-kuma louislam/uptime-kuma" "$(printf '  if check_for_gh_release "uptime-kuma" "louislam/uptime-kuma"; then\n  check_for_gh_release "x" "y/z"\n' | gh_release_of)"
eq "compose-ls (first config file)" "app /opt/app/docker-compose.yml running(5)|old /opt/old/compose.yaml running(3)" "$(dpy compose-ls <"$D/compose-ls.json" | tr '\t' ' ' | paste -sd'|')"
eq "compose-ls garbage -> nothing" "" "$(echo 'not json' | dpy compose-ls)"
eq "pins: .env value, default, quotes, commented env ignored" \
   "IMMICH_VERSION v3.4.2 ghcr.io/immich-app/immich-server semver|IMMICH_VERSION v3.4.2 ghcr.io/immich-app/immich-machine-learning semver|WIDGET_TAG 1.2.3 ghcr.io/acme/widget-server semver|SIDE_TAG latest registry.local:5000/team/side floating" \
   "$(dpy pins "$D/compose.yml" "$D/env" | tr '\t' ' ' | paste -sd'|')"
eq "ghcr-repo strips -server" "acme/widget" "$(dpy ghcr-repo ghcr.io/acme/widget-server)"
eq "ghcr-repo non-ghcr -> nothing" "" "$(dpy ghcr-repo docker.io/library/nginx)"
eq "url_for default ports"  "http://{ip}/admin/|https://{ip}/|http://{ip}:8080/" "$(url_for http 80 /admin/)|$(url_for https 443 /)|$(url_for http 8080 /)"
eq "q quoting"              "\"a b\"|'x|\"ok\":true'" "$(q 'a b')|$(q 'x|"ok":true')"
eq "q: \$ \` \\ get single quotes" "'cost \$5'|'a\`b\`'|'c\\d'|\"plain\"" "$(q 'cost $5')|$(q 'a`b`')|$(q 'c\d')|$(q plain)"
eq "q output survives bash" 'cost $5|a`b`|c\d' "$(x=(); eval "x=($(q 'cost $5') $(q 'a`b`') $(q 'c\d'))"; IFS='|'; echo "${x[*]}")"
eq "health presets"         '/v1/health|"healthy":true + /admin/| + /| + /api/server/ping|pong' "$(health_preset ntfy 80) + $(health_preset pihole-FTL 80) + $(health_preset nginx 7575) + $(health_preset immich_server 2283)"

echo "== LVM warning noise + thin provisioning report"
LVMOUT='  WARNING: You have not turned on protection against thin pools running out of space.
  WARNING: Set activation/thin_pool_autoextend_threshold below 100 to trigger automatic extension of thin pools before they get full.
  Logical volume "snap_vm-102-disk-0_patchpilot-20261130-0335" created.
  WARNING: Sum of all thin volume sizes (1.78 TiB) exceeds the size of thin pool pve/data and the size of whole volume group (<952.87 GiB).
  WARNING: Thin pool pve-data-tpool is out of space.'
eq "noise filter keeps the rest" '  Logical volume "snap_vm-102-disk-0_patchpilot-20261130-0335" created.
  WARNING: Thin pool pve-data-tpool is out of space.' "$(lvm_noise_filter <<<"$LVMOUT")"
eq "noise filter, empty input rc 0" "0" "$(lvm_noise_filter </dev/null; echo $?)"
lq() { printf '%s\n' "$LVMOUT"; return "$1"; }
eq "lvm_quiet keeps rc + filters to stderr" "3|2" "$( (lvm_quiet lq 3 2>"$PP_STATE_DIR/lq.err" >/dev/null); echo "$?|$(wc -l <"$PP_STATE_DIR/lq.err")")"
eq "lvm_quiet stdout empty" "" "$(lvm_quiet lq 0 2>/dev/null)"
PROV='P|pve|data|876395626496|66.58
V|pve|data|876395626496
V|pve||8589934592
V|pve|data|1084257943552
P|ssd|tp|107374182400|10.00
V|ssd||5368709120'
eq "provision report" "thin pool pve/data: 1.78 TiB provisioned on 816.21 GiB (2.2x), data 66.58%
thin pool ssd/tp: 0.00 B provisioned on 100.00 GiB (0.0x), data 10.00%" "$(thin_provision_calc <<<"$PROV")"
eq "provision report: no pools, no output" "" "$(thin_provision_calc <<<'V|pve||1024')"
eq "provision report: zero-size pool skipped" "" "$(thin_provision_calc <<<'P|x|y|0|1')"

echo "== notification backends"
nb() { ( NTFY_URL=$1 WEBHOOK_URL=$2 NOTIFY_BACKENDS=$3 PP_PVE_NOTIFY_PM=$4 PP_SENDMAIL=${5:-/nonexistent/sendmail} notify_backends | paste -sd' ' ); }
eq "auto: no PVE::Notify but a sendmail (Backup Server / Mail Gateway) -> mail" "mail" "$(nb "" "" auto /nonexistent true)"
eq "auto: PVE::Notify wins over sendmail" "pve" "$(nb "" "" auto /dev/null true)"
eq "mail_message: To, Subject, high priority, body" "To: root ops@x|Subject: pbs host: reboot OK|X-Priority: 1|line 1" \
   "$(mail_message "pbs host: reboot OK" high $'line 1\nline 2' "root ops@x" | grep -E '^(To|Subject|X-Priority):|^line 1' | paste -sd'|')"
eq "mail_message: default priority has no X-Priority" "0" "$(mail_message T default b root | grep -c '^X-Priority')"
eq "product_info: tag, package, repo, services per product" \
   "pve pve-manager pve|pbs proxmox-backup-server pbs|pmg pmg-api pmg|proxmox-backup proxmox-backup-proxy|host" \
   "$(for p in pve pbs pmg; do printf '%s %s %s|' "$(product_info tag $p)" "$(product_info pkg $p)" "$(product_info repo $p)"; done)$(product_info services pbs)|$(product_info tag none)"
eq "product_info: a Mail Gateway's Postfix is postfix.service (Debian 13), not the old postfix@-" \
   "pmgproxy pmgdaemon pmgpolicy pmg-smtp-filter postfix" "$(product_info services pmg)"
eq "services_down: only the ones that are not active" "pmgpolicy postfix" \
   "$(PRODUCT=pmg; systemctl() { case ${*: -1} in postfix|pmgpolicy) return 3 ;; esac; }; services_down | paste -sd' ')"
. "$LIB/hostchecks.sh"
hcx() { ( hc_one() { echo "$1" >>"$HL"; case $1 in bad*) return 1 ;; late*) [ "$(grep -cx "$1" "$HL")" -ge 3 ] ;; esac; }; sleep() { :; }
    HL=$(mktemp); HOST_CHECK_WAIT=$1; b=$2; shift 2; HOST_CHECKS=("$@"); hc_after "$b"
    printf 'lost=%s still=%s' "$(printf %s "$HC_LOST" | paste -sd,)" "$(printf %s "$HC_STILL" | paste -sd,)"; rm -f "$HL" ) }
eq "host checks: fine, lost, and one that failed before too" "lost=bad:1 still=bad:2" "$(hcx 0 "$(hc_id bad:2)" ok:1 bad:1 bad:2)"
eq "host checks: one that recovers in time isn't lost" "lost= still=" "$(hcx 60 "" late:1)"
eq "host checks: none set" "lost= still=" "$(hcx 0 "")"
eq "hc_ids: one per failing spec, nothing for none" "$(hc_id "cmd:a 'b' \$c") $(hc_id x)|" "$(printf '%s\n' "cmd:a 'b' \$c" x | hc_ids)|$(hc_ids <<<"")"
hcp() { ( own=$2; PP_CONF_DIR=$(mktemp -d); : >"$PP_CONF_DIR/pve-patchpilot.conf"; chmod "$1" "$PP_CONF_DIR/pve-patchpilot.conf"
    stat() { command stat "$@" | sed "s/^[0-9]* /$own /"; }; hc_one "$3" && echo pass || echo "fail${HC_WHY:+ (${HC_WHY%%:*})}"; rm -rf "$PP_CONF_DIR" ) }
eq "hc_one cmd: exit code; refused when others can write the config, or it isn't root's" "pass|fail|fail (not run)|fail (not run)" \
   "$(hcp 600 0 'cmd:true')|$(hcp 644 0 'cmd:exit 3')|$(hcp 664 0 'cmd:true')|$(hcp 600 1000 'cmd:true')"
eq "hc_one mount: a mount, a plain folder, nothing there; unknown kind" "pass|fail|fail|fail (unknown kind (mount)" \
   "$(hcp 600 0 mount:/proc)|$(hcp 600 0 mount:/etc)|$(hcp 600 0 mount:/nonexistent)|$(hcp 600 0 guest:x)"
. "$LIB/hostnet.sh"
NF=$(mktemp -d); mkdir -p "$NF"/{enp1s0,enp2s0}/device "$NF"/{vmbr0,vmbr1,vmbr0.10,bond0,veth100i0}   # a fake /sys/class/net
echo 1 >"$NF/enp1s0/carrier"; echo 0 >"$NF/enp2s0/carrier"; echo 1 >"$NF/veth100i0/carrier"
ln -s ../enp1s0 "$NF/vmbr0/lower_enp1s0"; ln -s ../veth100i0 "$NF/vmbr0/lower_veth100i0"; ln -s ../vmbr0 "$NF/vmbr0.10/lower_vmbr0"
ln -s ../enp1s0 "$NF/bond0/lower_enp1s0"; ln -s ../enp2s0 "$NF/bond0/lower_enp2s0"; ln -s ../veth100i0 "$NF/vmbr1/lower_veth100i0"
R="default via 192.0.2.1 dev vmbr0 proto kernel onlink "
# net_t COMMAND...: with the default routes R4 and R6, and UP = the routers that answer (from the LATE-th question on)
net_t() { ( NET_SYS=${SYS:-$NF} NET_PAUSE=0 asked=0; ping() { return 1; }
    ip() { case "$*" in "-4 -o route show default") printf '%s' "${R4:-}" ;; "-6 -o route show default") printf '%s' "${R6:-}" ;;
        "neigh replace "*) asked=$((asked + 1)); echo "$asked" >"$NF/.asked" ;;
        "neigh show to "*) if [[ " ${UP:-} " == *" $4 "* ]] && [ "$(cat "$NF/.asked" 2>/dev/null || echo 0)" -ge "${LATE:-1}" ]; then echo "$4 dev $6 lladdr 02:00:00:00:00:01 ${NUD:-REACHABLE}"; else echo "$4 dev $6 FAILED"; fi ;; esac; }
    rm -f "$NF/.asked"; "$@" ); }
net_b() { net_before && echo "$NET_BEFORE" || echo "no: $NET_WHY"; }
net_a() { net_after "$1" && echo fine || echo "lost: $NET_WHY"; }
eq "net_routers: a plain route, one with two routers, the preferred of two, over IPv6, without a router, none" \
   "192.0.2.1 vmbr0|192.0.2.1 vmbr0,192.0.2.2 vmbr1|192.0.2.1 vmbr0|fe80::1 vmbr0||" \
   "$(R4=$R net_t net_routers 4)|$(R4=$'default proto static metric 100 \\\tnexthop via 192.0.2.1 dev vmbr0 weight 1 \\\tnexthop via 192.0.2.2 dev vmbr1 weight 1 ' net_t net_routers 4 | paste -sd,)|$(
      R4=$R$'\n''default via 192.0.2.9 dev vmbr1 metric 50 ' net_t net_routers 4)|$(R4='default via inet6 fe80::1 dev vmbr0 ' net_t net_routers 4)|$(R4='default dev ppp0 scope link ' net_t net_routers 4)|$(net_t net_routers 4)"
eq "net_cards: of a bridge (not its guests' ports), a VLAN, a bond with one dead link, itself, a bridge without a card" "enp1s0|enp1s0|enp1s0|enp1s0|" \
   "$(net_t net_cards vmbr0)|$(net_t net_cards vmbr0.10)|$(net_t net_cards bond0 | paste -sd,)|$(net_t net_cards enp1s0)|$(net_t net_cards vmbr1)"
eq "net_before: the router and the cards; IPv6 without an IPv4 route" "4 192.0.2.1 vmbr0 02:00:00:00:00:01 enp1s0 / enp1s0 enp2s0|6 fe80::1 vmbr0 02:00:00:00:00:01 enp1s0 / enp1s0 enp2s0" \
   "$(R4=$R UP=192.0.2.1 net_t net_b)|$(R6="default via fe80::1 dev vmbr0 proto ra metric 1024 " UP=fe80::1 net_t net_b)"
eq "net_before: nothing to compare with: no answer, no route, switched off" "no: no answer from the router 192.0.2.1 (vmbr0)|no: no default route|no: switched off (HOST_NET_WAIT=0)" \
   "$(R4=$R net_t net_b)|$(net_t net_b)|$(HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_b)"
eq "net_answers: an address set by hand is pinged, not believed" "no: no answer from the router 192.0.2.1 (vmbr0)" "$(R4=$R UP=192.0.2.1 NUD=PERMANENT net_t net_b)"
B="4 192.0.2.1 vmbr0 02:00:00:00:00:01 enp1s0 / enp1s0 enp2s0"
eq "net_after: the router answers; only later; it has another address now" "fine|fine|fine" \
   "$(HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_a "$B")|$(HOST_NET_WAIT=60 LATE=35 R4=$R UP=192.0.2.1 net_t net_a "$B")|$(HOST_NET_WAIT=0 R4="default via 192.0.2.7 dev vmbr0 " UP=192.0.2.7 net_t net_a "$B")"
eq "net_after: no answer; no route any more" "lost: no answer from the router 192.0.2.1 (vmbr0)|lost: no default route" "$(HOST_NET_WAIT=0 R4=$R net_t net_a "$B")|$(HOST_NET_WAIT=0 net_t net_a "$B")"
G=$(mktemp -d); mkdir -p "$G"/enp1s0/device "$G/vmbr0"; echo 0 >"$G/enp1s0/carrier"; ln -s ../enp1s0 "$G/vmbr0/lower_enp1s0"
eq "net_after: the router is a guest and answers, but the cable side is dead" "lost: no network card with a link under vmbr0, network card enp1s0 has no link" \
   "$(SYS=$G HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_a "$B")"
eq "net_after: no card had a link before: not asked for" "fine" "$(SYS=$G HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_a "4 192.0.2.1 vmbr0 -  / enp1s0")"
rm -r "$G/enp1s0" "$G/vmbr0/lower_enp1s0"; mkdir -p "$G/enp9s0/device"
W=$(SYS=$G HOST_NET_WAIT=0 R4=$R net_t net_a "$B"); W=${W#lost: }
eq "net_after: the card has another name" "no answer from the router 192.0.2.1 (vmbr0), network card enp1s0 is gone, new network card: enp9s0" "$W"
eq "the reason of a lost network survives the note on the EFI partition" "no network: $W" \
   "$( ( eval "$(sed -n '/^kv() {/,/^}/p' "$LIB/host.sh")"; f=$(mktemp); kv "$f" "REASON=no network: $W"; conf_load marker "$f"; rm -f "$f"; printf %s "$REASON" ) )"
net_g() { ( g_cfg() { case $1 in 101) echo "net0: name=eth0,bridge=vmbr0,hwaddr=02:00:00:00:00:02,type=veth" ;; 102) echo "net0: virtio=02:00:00:00:00:0A,bridge=vmbr0" ;; esac; }; net_guest "$@" ); }
eq "net_guest: the router is one of the guests, none of them, has no known address; no guests" "102|||" \
   "$(net_g "4 192.0.2.1 vmbr0 02:00:00:00:00:0a enp1s0 / enp1s0" 101 102)|$(net_g "$B" 101 102)|$(net_g "4 192.0.2.1 vmbr0 -  / enp1s0" 101 102)|$(net_g "$B")"
net_v() { ( command() { [ "$2" = "$TOOL" ]; }; net_verdict "$1" "$B" ) | paste -sd'|'; }
eq "net_verdict: works again after the rollback; the names can be pinned" \
   "The router answers again: the update had broken the network.|The network card had another name after it. Pin the names before the next update: proxmox-network-interface-pinning generate" \
   "$(TOOL=proxmox-network-interface-pinning HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_v "no network: $W")"
eq "net_verdict: no other name: no advice about names; still no network: not the update" \
   "The router answers again: the update had broken the network.|Still no network (no answer from the router 192.0.2.1 (vmbr0)), so the update may not be the cause: look at the router, the switch and the cable." \
   "$(TOOL=pve-network-interface-pinning HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_v "no network: no default route")|$(TOOL="" HOST_NET_WAIT=0 R4=$R net_t net_v "no network: $W")"
eq "check after a reboot: the network after the guests (the router can be one), before the admin's own checks" "guests_start net_after hc_after" \
   "$(sed -n '/^        guests_start "/,/POSTBOOT bad/p' "$LIB/host.sh" | grep -oE 'guests_start "|net_after "|hc_after "' | tr -d ' "' | paste -sd' ')"
rm -rf "$NF" "$G"; unset -f net_t net_b net_a net_v net_g; unset R B W G
. "$LIB/hosthw.sh"
HR=$(mktemp -d)   # a fake /: hw_pci ADDRESS CLASS VENDOR DEVICE [DRIVER], hw_disk NAME MODEL SECTORS [BUS], hw_usb PORT VENDOR PRODUCT NAME
hw_pci() { local d=$HR/sys/bus/pci/devices/$1; mkdir -p "$d" "$HR/drivers/${5:-none}"; echo "0x${2}00" >"$d/class"; echo "0x$3" >"$d/vendor"; echo "0x$4" >"$d/device"; rm -f "$d/driver"; [ -z "${5:-}" ] || ln -s "$HR/drivers/$5" "$d/driver"; }
hw_disk() { local d=$HR/sys/devices/${4:-pci0}/$1; mkdir -p "$d/device" "$HR/sys/block"; echo "$2" >"$d/device/model"; echo "$3" >"$d/size"; echo 0 >"$d/removable"; ln -s "$d" "$HR/sys/block/$1"; }
hw_usb() { local d=$HR/sys/bus/usb/devices/$1; mkdir -p "$d"; echo "$2" >"$d/idVendor"; echo "$3" >"$d/idProduct"; echo "$4" >"$d/product"; echo 00 >"$d/bDeviceClass"; }
hw_all() { rm -rf "${HR:?}"/*; mkdir -p "$HR/dev/dri" "$HR/etc/modprobe.d"; : >"$HR/dev/dri/renderD128"; : >"$HR/dev/ttyUSB0"
    hw_pci 0000:00:14.0 0c05 8086 a0a3 i801_smbus; hw_pci 0000:01:00.0 0200 10ec 8125 r8169; hw_pci 0000:02:00.0 0200 8086 1521 igb; hw_pci 0000:02:00.1 0200 8086 1521 igb
    hw_pci 0000:03:00.0 0300 10de 2882 nvidia; hw_pci 0000:04:00.0 0403 8086 a0c8 snd_hda_intel; hw_pci 0000:05:00.0 0107 1000 0072 vfio-pci
    hw_disk nvme0n1 "Example SSD" 2000000000; hw_disk sda "O'Disk" 8000000000; hw_disk sdb "Stick" 60000000 usb1; hw_disk zd0 x 100
    hw_usb 1-2 1a86 7523 "Zigbee stick"; hw_usb 1-3 04a9 1234 Printer; }
hw_py() { python3 -I "$LIB/hosthw.py" "$@"; }
HG=$'CT101\tdev0: gid=104,path=/dev/dri/renderD128\nCT101\tnet0: name=eth0\nCT102\tlxc.mount.entry: /dev/ttyUSB0 dev/ttyUSB0 none bind,optional\nCT102\tlxc.mount.entry: /dev/bus/usb/001/004 x none bind\nVM103\tusb0: host=1A86:7523,usb3=1'
# hw_c CHANGE [GUEST...] -> what the comparison says after that change
hw_c() { local c=$1; shift; hw_all; hw_py list "$HR" <<<"$HG" >"$HR/b"; eval "$c"; hw_py list "$HR" </dev/null >"$HR/n"; HW_ROOT=$HR python3 -c 'import runpy,sys; sys.argv=sys.argv[1:]; runpy.run_path(sys.argv[0], run_name="__main__")' "$LIB/hosthw.py" compare "$HR/b" "$HR/n" "$@" | tr '\t' ' ' | paste -sd'|'; }
hw_all; hw_py list "$HR" <<<"$HG" >"$HR/b"
eq "hardware: what is listed (no zvol, no numbered USB path)" "6 devices, 3 disks, 2 on USB, 3 used by guests" "$(hw_py count "$HR/b")"
eq "hardware: the maker's short name" "AMD Intel " "$(python3 - "$LIB" <<<'import sys; sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True
import hosthw as h; print(h.maker("Advanced Micro Devices, Inc. [AMD]"), h.maker("Intel Corporation"), h.maker(""))')"
eq "hardware: nothing changed; other addresses, names and drivers are no loss" "|" \
   "$(hw_c :)|$(hw_c 'mv $HR/sys/bus/pci/devices/0000:01:00.0 $HR/sys/bus/pci/devices/0000:09:00.0; mv $HR/sys/block/sda $HR/sys/block/sdc; hw_pci 0000:03:00.0 0300 10de 2882 nova; mv $HR/sys/bus/usb/devices/1-2 $HR/sys/bus/usb/devices/3-1')"
eq "hardware: a network card is gone; one port of two; a driver is gone" \
   "lost PCI device 10ec:8125 is gone/lost PCI device 8086:1521 is gone/lost PCI device 10de:2882 has no driver any more (before: nvidia)" \
   "$(hw_c 'rm -r $HR/sys/bus/pci/devices/0000:01:00.0')/$(hw_c 'rm -r $HR/sys/bus/pci/devices/0000:02:00.1')/$(hw_c 'hw_pci 0000:03:00.0 0300 10de 2882')"
eq "hardware: no reason to roll back: sound, SMBus (not even said), a driver that is blacklisted, a card whose VM doesn't run yet" \
   "note PCI device 8086:a0c8 has no driver any more (before: snd_hda_intel)//note PCI device 10de:2882 has no driver: nvidia is switched off in modprobe.d/" \
   "$(hw_c 'hw_pci 0000:04:00.0 0403 8086 a0c8')/$(hw_c 'hw_pci 0000:00:14.0 0c05 8086 a0a3')/$(hw_c 'hw_pci 0000:03:00.0 0300 10de 2882; echo "blacklist nvidia" >$HR/etc/modprobe.d/x.conf')/$(hw_c 'hw_pci 0000:05:00.0 0107 1000 0072')"
eq "hardware: an internal disk is gone; a USB disk; one whose controller a VM has now" \
   "lost disk O Disk (4096 GB) is gone/note USB disk Stick (31 GB) is gone/note disk O Disk (4096 GB) is gone" \
   "$(hw_c 'rm $HR/sys/block/sda')/$(hw_c 'rm $HR/sys/block/sdb')/$(hw_c 'rm $HR/sys/block/sda; hw_pci 0000:03:00.0 0300 10de 2882 vfio-pci')"
eq "hardware: USB: a printer; a stick that a guest uses; that guest waits for its key" \
   "note USB device Printer is gone/lost USB device Zigbee stick is gone (used by VM103)/note USB device Zigbee stick is gone" \
   "$(hw_c 'rm -r $HR/sys/bus/usb/devices/1-3')/$(hw_c 'rm -r $HR/sys/bus/usb/devices/1-2')/$(hw_c 'rm -r $HR/sys/bus/usb/devices/1-2' VM103)"
eq "hardware: a device file that a guest uses is gone; that guest waits for its key" "lost /dev/dri/renderD128 is gone (used by CT101)/" \
   "$(hw_c 'rm $HR/dev/dri/renderD128')/$(hw_c 'rm $HR/dev/dri/renderD128' CT101)"
# hw_w WAIT OUTPUT...: what the comparison says each time it is asked (the last one from then on)
hw_w() { ( HOST_HW_WAIT=$1 HW_PAUSE=0; shift; printf '%s\n' "$@" >"$HR/says"; echo 0 >"$HR/n"; hw_list() { echo '{}'; }
    python3() { local n; n=$(($(cat "$HR/n") + 1)); echo "$n" >"$HR/n"; [ "$1" != fail ] || return 1; { sed -n "${n}p" "$HR/says" | grep . || tail -n 1 "$HR/says"; } | sed 's/^-$//; s/;/\n/g; /^$/d'; }
    date() { cat "$HR/n"; }; hw_after && echo "fine [$HW_NOTE]" || echo "lost: $HW_LOST [$HW_NOTE]" ); }
eq "hw_after: turns up later; never; two things and a note" "fine []/lost: a is gone []/lost: a is gone, b, c is gone [d is gone]" \
   "$(hw_w 60 $'lost\ta is gone' $'lost\ta is gone' -)/$(hw_w 5 $'lost\ta is gone')/$(hw_w 5 $'lost\ta is gone;lost\tb, c is gone;note\td is gone')"
eq "hw_after: what doesn't count is waited for half a minute; a comparison that fails is no reason to roll back" \
   "fine [d is gone]|fine [could not be compared with before the update]" \
   "$(hw_w 600 $'note\td is gone')|$(hw_list() { return 1; }; HW_PAUSE=0; hw_after && echo "fine [$HW_NOTE]")"
eq "hw_before: switched off: no list is left behind" "switched off (HOST_HW_WAIT=0) none" \
   "$( : >"$HW_FILE"; HOST_HW_WAIT=0; hw_before || echo "$HW_WHY $([ -e "$HW_FILE" ] && echo old || echo none)")"
eq "check after a reboot: the hardware after the guests, before the network" "guests_start hw_after net_after" \
   "$(sed -n '/^        guests_start "/,/POSTBOOT bad/p' "$LIB/host.sh" | grep -oE 'guests_start "|hw_after "|net_after "' | tr -d ' "' | paste -sd' ')"
eq "a weekly run lists the hardware before the root snapshot, a dry run doesn't" "hw_measure host_snap_create" \
   "$(sed -n '/^# ---------- weekly run/,$p' "$LIB/host.sh" | grep -oE '\[ "\$DRY_RUN" = 1 \] \|\| hw_measure|host_snap_create &&' | sed 's/.*|| //; s/ &&//' | paste -sd' ')"
rm -rf "$HR"; unset -f hw_pci hw_disk hw_usb hw_all hw_py hw_c hw_w; unset HR HG
eq "services_lost: down before the reboot too -> not counted; newly down -> counted" "|postfix|pmgproxy postfix" \
   "$(services_lost "pmgpolicy" "pmgpolicy" | paste -sd' ')|$(services_lost "pmgpolicy" "pmgpolicy postfix" | paste -sd' ')|$(services_lost "" "pmgproxy postfix" | paste -sd' ')"
settle() { # DOWN-BEFORE N: pveproxy is still down at the first N looks -> what is left|number of looks
    ( SERVICES_PAUSE=0; looks=$(mktemp); down_for=$2; services_down() { echo x >>"$looks"; [ "$(wc -l <"$looks")" -gt "$down_for" ] || echo pveproxy; }
      echo "$(services_settle "$1")|$(wc -l <"$looks")"; rm -f "$looks" ); }
eq "services_settle: all running: one look" "|1" "$(settle "" 0)"
eq "services_settle: still starting: looks again until it runs" "|4" "$(settle "" 3)"
eq "services_settle: down for good: reported after 3 minutes" "pveproxy|19" "$(settle "" 99)"
eq "services_settle: it was down before: no waiting" "pveproxy|1" "$(settle "pveproxy" 99)"
eq "boot_failures: only what failed in the first 15 minutes, once each" "mnt-nas.mount smartd.service" \
   "$(printf '%s\n' '{"UNIT":"smartd.service","__MONOTONIC_TIMESTAMP":"41000000"}' '{"UNIT":"mnt-nas.mount","__MONOTONIC_TIMESTAMP":"95000000"}' '{"UNIT":"mnt-nas.mount","__MONOTONIC_TIMESTAMP":"99000000"}' \
      '{"UNIT":"lxcfs.service","__MONOTONIC_TIMESTAMP":"603944000000"}' '{"USER_UNIT":"x","__MONOTONIC_TIMESTAMP":"1"}' 'not json' | boot_failures | paste -sd' ')"
timers() { case ${*: -1} in clamav-freshclam-once.service) echo clamav-freshclam-once.timer ;; both.service) echo "both.socket both.timer" ;; ssh.service) echo ssh.socket ;; *) echo ;; esac; }
eq "units_timed: the ones a timer starts; not a socket" "clamav-freshclam-once.service both.service" \
   "$(systemctl() { timers "$@"; }; units_timed ssh.service clamav-freshclam-once.service pveproxy.service both.service | paste -sd' ')"
eval "$(sed -n '/^failed_sort() {/,/^}/p' "$LIB/host.sh")"
fsort() { ( systemctl() { timers "$@"; }; fnow=$2; host_failed_units() { printf '%s' "$fnow"; }; failed_sort "$1"; echo "new=$F_NEW|known=$F_KNOWN|jobs=$F_JOBS" ); }
eq "failed_sort: nothing failed" "new=|known=|jobs=" "$(fsort "mnt-nas.mount" "")"
eq "failed_sort: a job with a timer is no reason to roll back" "new=|known=|jobs=clamav-freshclam-once.service" "$(fsort "" "clamav-freshclam-once.service")"
eq "failed_sort: a service that is new among them still is" "new=pmgproxy.service zed.service|known=mnt-nas.mount|jobs=both.service" \
   "$(fsort "mnt-nas.mount ssh.service" $'both.service\nmnt-nas.mount\npmgproxy.service\nzed.service')"
eq "failed_sort: a job that failed before too is a known one" "new=|known=clamav-freshclam-once.service|jobs=" "$(fsort "clamav-freshclam-once.service" "clamav-freshclam-once.service")"
eq "the host run starts after the main services of a Backup Server and a Mail Gateway" "" \
   "$(for s in $(product_info services pbs) $(product_info services pmg); do sed -n 's/^After=//p' "$HERE/../systemd/pve-patchpilot-host.service" | tr ' ' '\n' | grep -qxF "$s.service" || echo "$s"; done)"
eval "$(sed -n '/^guests_start() {/,/^}/p' "$LIB/host.sh")"
gst() { ( W=$(mktemp -d); g_cli() { echo fake; }; log() { echo "LOG $*"; }; GUESTS_PAUSE=0; r=$1; shift
          fake() { case $1 in status) [ -e "$W/$2" ] && echo "status: running" || echo "status: stopped" ;; start) echo x >>"$W/n$2"; [ "$(wc -l <"$W/n$2")" -ge "${r#*:}" ] || [ "$2" != "${r%:*}" ] || return 1; : >"$W/$2" ;; esac; }
          guests_start "$@"; echo "bad=$GS_BAD tries=$(cat "$W"/n* 2>/dev/null | wc -l)"; rm -rf "$W" ) | paste -sd'|'; }
eq "guests_start: nothing to start" "bad= tries=0" "$(gst 0:0)"
eq "guests_start: both start at once" "bad= tries=2" "$(gst 0:0 100 101)"
eq "guests_start: one whose storage comes later is tried again, the other is not" "LOG could not start 101 yet; trying again in a minute|LOG could not start 101 yet; trying again in a minute|bad= tries=4" "$(gst 101:3 100 101)"
eq "guests_start: one that never starts: named after 6 tries" "bad=101 tries=6" "$(gst 101:99 101 | grep -o 'bad=.*')"
unset -f settle gst guests_start
eq "every key host.sh writes into the reboot marker can be read back" "ok a b" \
   "$(f=$(mktemp); grep -A2 'kv "$MARKER"' "$LIB/host.sh" | grep -oE '"[A-Z_]+=' | tr -d '"=' | sort -u | sed "s/\$/='a b'/" >"$f"
      DOWN_BEFORE=""; conf_load marker "$f" && echo "ok $DOWN_BEFORE" || echo "$CONF_ERR"; rm -f "$f")"
eq "host_product: PVE wins over a Backup Server next to it" "pve|pbs|pmg|" \
   "$(d=$(mktemp -d); for c in pveversion proxmox-backup-manager pmgversion; do printf '#!/bin/sh\n' >"$d/$c"; chmod +x "$d/$c"; done
      r1=$(PATH=$d host_product); rm "$d/pveversion" "$d/pmgversion"; r2=$(PATH=$d host_product)
      rm "$d/proxmox-backup-manager"; printf '#!/bin/sh\n' >"$d/pmgversion"; chmod +x "$d/pmgversion"; r3=$(PATH=$d host_product); rm "$d/pmgversion"; r4=$(PATH=$d host_product)
      rm -rf "$d"; echo "$r1|$r2|$r3|$r4")"
eq "auto: ntfy only"               "ntfy"         "$(nb http://n "" auto /dev/null)"
eq "auto: ntfy + webhook"          "ntfy webhook" "$(nb http://n http://w auto /dev/null)"
eq "auto: nothing set -> pve"      "pve"          "$(nb "" "" auto /dev/null)"
eq "auto: nothing, no PVE::Notify" ""             "$(nb "" "" auto /nonexistent)"
eq "explicit list"                 "pve webhook"  "$(nb http://n "" "pve webhook" /dev/null)"
eq "explicit empty = none"         ""             "$(nb http://n "" "" /dev/null)"
eq "none = no backend"           ""             "$(nb http://n http://w none /dev/null)"
eq "none: silent, no warning"      "" "$( (DRY_RUN=0; NOTIFY_BACKENDS=none; log() { echo "$*"; }; notify T low x b) )"
eq "pve severity" "error error notice notice info info" "$(for p in high 5 default 3 low 1; do pve_severity "$p"; done | paste -sd' ')"
eq "webhook json" '{"title": "T \"q\"", "message": "a\nb", "priority": "high", "severity": "error", "tags": ["package", "x"], "host": "H"}' \
    "$(webhook_json 'T "q"' high package,x $'a\nb' | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d["host"]="H"; print(json.dumps(d))')"
nd() { ( SENT=$(mktemp); DRY_RUN=0; log() { printf 'LOG %s\n' "$*" >>"$SENT"; }
         notify_ntfy() { printf 'ntfy %s|%s|%s|%s\n' "$1" "$2" "$3" "${#4}" >>"$SENT"; }
         notify_pve() { printf 'pve %s|%s|%s\n' "$1" "$2" "${#3}" >>"$SENT"; }
         notify_webhook() { printf 'webhook %s|%s|%s|%s\n' "$1" "$2" "$3" "${#4}" >>"$SENT"; }
         NOTIFY_BACKENDS=$1 NTFY_MAX_BYTES=5 notify "T" high tag "0123456789"; paste -sd';' "$SENT"; rm -f "$SENT" ); }
eq "notify fans out + truncates" "ntfy T|high|tag|5;pve T|high|5;webhook T|high|tag|5" "$(nd "ntfy pve webhook")"
eq "notify: unknown backend warns" "LOG WARN: unknown notification backend 'pager' (NOTIFY_BACKENDS)" "$(nd pager)"
eq "notify: no backend warns" "1" "$(nd "" | grep -c 'no notification backend')"
eq "dry-run names backends" "DRY-RUN: would notify [prio=low via=pve webhook] T" "$( (DRY_RUN=1; NOTIFY_BACKENDS="pve webhook"; log() { echo "$*"; }; notify T low x b) | head -1)"
( rm -rf "$PP_PVE_DIR/notification-templates"; pve_templates_ensure )
eq "pve templates created" "{{ title }}|{{ body }}" "$(cat "$PP_PVE_DIR/notification-templates/default/pve-patchpilot-subject.txt.hbs")|$(cat "$PP_PVE_DIR/notification-templates/default/pve-patchpilot-body.txt.hbs")"
echo custom >"$PP_PVE_DIR/notification-templates/default/pve-patchpilot-body.txt.hbs"; pve_templates_ensure
eq "pve templates: admin edits kept" "custom" "$(cat "$PP_PVE_DIR/notification-templates/default/pve-patchpilot-body.txt.hbs")"

finish
