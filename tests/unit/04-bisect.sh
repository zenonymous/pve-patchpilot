#!/bin/bash
# Unit tests: Notes, inspect, bisect and quarantine. Run it alone: bash tests/run.sh bisect
. "${BASH_SOURCE[0]%/*}/../unit.sh"

echo "== GUI status (Notes block + failed tag)"
NB=$(notes_block 'ct=102 name=beta status=updated pkgs=96 sec=39 apps="compose /opt/app: 2 container(s) on new image; " snap=patchpilot-20261130-0335' "2026-11-30 03:35" "Tue 2026-12-01 03:31")
eq "notes block: updated" "$NOTES_BEGIN|**pve-patchpilot** ✅ updated · 2026-11-30 03:35||- 96 package updates (39 security)|- apps: compose /opt/app: 2 container(s) on new image|- restore point: \`patchpilot-20261130-0335\`|- next run: Tue 2026-12-01 03:31|$NOTES_END" "$(paste -sd'|' <<<"$NB")"
NB2=$(notes_block 'ct=102 name=beta status=rolled-back reason="health: lost: port 2283 (docker-proxy) no longer listening" detail="rolled back to patchpilot-1, healthy after rollback" apps="" evidence=/var/lib/pve-patchpilot/evidence/102-x failstate=patchpilot-failed-20261130-0335' "2026-11-30 03:40" "")
eq "notes block: rolled back with evidence" "**pve-patchpilot** ⚠️ rolled back · 2026-11-30 03:40||- reason: health: lost: port 2283 (docker-proxy) no longer listening|- rolled back to patchpilot-1, healthy after rollback|- broken state kept as \`patchpilot-failed-20261130-0335\`: \`pve-patchpilot inspect 102\`|- evidence: \`/var/lib/pve-patchpilot/evidence/102-x\`" "$(sed -n '2,8p' <<<"$NB2" | grep -v '^\[//\]' | paste -sd'|')"
eq "notes merge: empty notes" "$NB" "$(notes_merge "" "$NB")"
eq "notes merge: appended after user text" "My notes|line 2||$(paste -sd'|' <<<"$NB")" "$(notes_merge $'My notes\nline 2\n\n\n' "$NB" | paste -sd'|')"
OLD=$'top\n'"$NB2"$'\nbottom'
eq "notes merge: replaced in place, user text above and below kept" "top|$(paste -sd'|' <<<"$NB")|bottom" "$(notes_merge "$OLD" "$NB" | paste -sd'|')"
eq "notes merge: CRLF notes" "a|b||$(paste -sd'|' <<<"$NB")" "$(notes_merge $'a\r\nb\r\n' "$NB" | paste -sd'|')"
eq "notes merge: idempotent" "$(notes_merge "x" "$NB")" "$(notes_merge "$(notes_merge "x" "$NB")" "$NB")"
eq "tags: add"              "web;prod;patchpilot-failed" "$(tags_with 'web;prod' patchpilot-failed on)"
eq "tags: add to empty"     "patchpilot-failed"          "$(tags_with '' patchpilot-failed on)"
eq "tags: already there"    "web;patchpilot-failed"      "$(tags_with 'web;patchpilot-failed' patchpilot-failed on)"
eq "tags: remove, order kept" "a;b"                      "$(tags_with 'a;patchpilot-failed;b' patchpilot-failed off)"
eq "tags: remove last one"  ""                           "$(tags_with 'patchpilot-failed' patchpilot-failed off)"
gu() { ( : >"$PP_STATE_DIR/stub.log"; log() { :; }; NOTES_STATUS=1; TAG_STATUS=1; NEXT_RUN=""
         STUB_CFG_JSON=$1 gui_update 100 "$2"; cat "$PP_STATE_DIR/stub.log" ) }
GU=$(gu '{"digest":"d1","description":"mine","tags":"web"}' 'ct=100 name=alpha status=rolled-back reason="x"')
eq "gui_update: one pvesh set with digest" "1|1" "$(grep -c '^SET /nodes/.*/lxc/100/config' <<<"$GU")|$(grep -c '\[--digest=d1\]' <<<"$GU")"
eq "gui_update: own notes kept + block added" "1|1" "$(grep -c '\[--description=mine' <<<"$GU")|$(grep -c 'pve-patchpilot:begin' <<<"$GU")"
eq "gui_update: failed tag added" "1" "$(grep -c '\[--tags=web;patchpilot-failed\]' <<<"$GU")"
GU=$(gu '{"digest":"d2","tags":"patchpilot-failed"}' 'ct=100 name=alpha status=ok pkgs=0')
eq "gui_update: ok clears the tag" "1" "$(grep -c '\[--delete=tags\]' <<<"$GU")"
eq "gui_update: excluded/skipped/dry-run guests untouched" "" "$(gu '{}' 'ct=100 name=alpha status=excluded'; gu '{}' 'ct=100 name=alpha status=skipped reason=x')"
eq "gui_update: off switches" "" "$( ( : >"$PP_STATE_DIR/stub.log"; NOTES_STATUS=0; TAG_STATUS=0; STUB_CFG_JSON='{}' gui_update 100 'ct=100 status=failed'; cat "$PP_STATE_DIR/stub.log") )"

echo "== inspect"
eq "inspect strip: CT" "net0,mp1,net1,dev0" "$(printf 'arch: amd64\nnet0: name=eth0,bridge=vmbr0\nmp0: local-lvm:vm-1-disk-1,mp=/data,size=8G\nmp1: /srv/photos,mp=/photos\nnet1: name=eth1,bridge=vmbr1\ndev0: /dev/dri/card0\n[snap]\nnet2: name=x\n' | inspect_strip lxc)"
eq "inspect strip: VM" "net0,hostpci0,usb1" "$(printf 'net0: virtio=AA:BB,bridge=vmbr0\nscsi0: local-lvm:vm-9-disk-0,size=8G\nhostpci0: 0000:01:00\nusb1: host=1-2\n' | inspect_strip qemu)"
eq "inspect strip: nothing to strip" "" "$(printf 'arch: amd64\n' | inspect_strip lxc)"
eq "status shows evidence + kept state" "1|1" "$(d=$(mktemp -d); mkdir "$d/guests"
    echo '{"started":"2026-11-30T03:36:00+0100","results":[{"ct":"103","status":"rolled-back","reason":"r","evidence":"/e/103-x","failstate":"patchpilot-failed-1"}]}' >"$d/guests/103.json"
    o=$(printf '103\tCT\tdns\trunning\tpatchpilot-1\t1\n' | status_render "$d"); rm -rf "$d"
    echo "$(grep -c 'evidence: /e/103-x' <<<"$o")|$(grep -c 'broken state kept: patchpilot-failed-1 (pve-patchpilot inspect 103)' <<<"$o")")"

echo "== review fixes"
chf() { printf "$1" | DOCKER_HEALTH_IGNORE=${2:-} compose_health_filter; echo "|$?"; }
eq "compose: all running, healthy/no healthcheck" "|0" "$(chf '/web running healthy 0\n/db running none 0\n')"
eq "compose: one-shot job exited 0 is fine"       "|0" "$(chf '/web running healthy 0\n/migrate exited none 0\n')"
eq "compose: exited with an error is bad"         "migrate=exited/none |1" "$(chf '/web running healthy 0\n/migrate exited none 1\n')"
eq "compose: running but unhealthy is bad"        "web=running/unhealthy |1" "$(chf '/web running unhealthy 0\n')"
eq "compose: restarting is bad"                   "web=restarting/none |1" "$(chf '/web restarting none 137\n')"
eq "compose: ignored names skipped"               "|0" "$(chf '/dash running unhealthy 0\n' dash)"
eq "compose: Podman names (no leading /) kept whole" "app-app-1=exited/none |1" "$(chf 'app-app-1 exited none 1\n')"
eq "pinned kernel: none"            "" "$(printf 'Manually selected kernels:\nNone.\n\nAutomatically selected kernels:\n6.17.13-21-pve\n7.0.14-31-pve\n' | pinned_kernel)"
eq "pinned kernel: on the next line" "6.8.12-4-pve" "$(printf 'Manually selected kernels:\nNone.\n\nAutomatically selected kernels:\n6.8.12-4-pve\n6.11.0-1-pve\n\nPinned kernel:\n6.8.12-4-pve\n' | pinned_kernel)"
eq "pinned kernel: on the same line" "6.8.12-4-pve" "$(printf 'Pinned kernel: 6.8.12-4-pve\n' | pinned_kernel)"
eq "pinned kernel: next-boot wins"   "6.5.13-6-pve" "$(printf 'Pinned kernel:\n6.8.12-4-pve\n\nKernel pinned on next-boot:\n6.5.13-6-pve\n' | pinned_kernel)"
eq "disk size: G + T + M, cdrom/bind/snapshot skipped" "2081" "$(printf 'scsi0: local-lvm:vm-1-disk-0,size=32G\nscsi1: local-lvm:vm-1-disk-1,size=2T\nefidisk0: local-lvm:vm-1-disk-2,size=4M\nide2: local:iso/x.iso,media=cdrom,size=600M\n[snap]\nscsi2: local-lvm:x,size=900G\n' | cfg_disk_gb)"
eq "disk size: CT rootfs + volume mp, bind mount skipped" "264" "$(printf 'rootfs: local-lvm:vm-1-disk-0,size=8G\nmp0: local-lvm:vm-1-disk-1,mp=/data,size=256G\nmp1: /srv/x,mp=/x\n' | cfg_disk_gb)"
eq "disk size: nothing" "0" "$(printf 'arch: amd64\n' | cfg_disk_gb)"
eq "keep_failed_ok: KEEP_FAILED=0 -> never" "1" "$( (KEEP_FAILED_STATE=1; KEEP_FAILED=0; keep_failed_ok 100; echo $?) )"
eq "keep_failed_state prints only the name (prune log goes to stderr)" "1" "$( (KEEP_FAILED=1; log() { echo "LOG $*"; }; lvm_quiet() { :; }
    failed_snaps() { printf 'patchpilot-failed-20261101-0000\npatchpilot-failed-20261102-0000\n'; }
    out=$(keep_failed_state 100 2>/dev/null); grep -cxE 'patchpilot-failed-[0-9]{8}-[0-9]{4}' <<<"$out") )"
km() { ( curl() { local a; for a in "$@"; do [[ $a == msg=* ]] && printf '%s' "${a#msg=}" >"$PP_STATE_DIR/kmsg"; done; return 0; }
         log() { echo "LOG $*"; }; DRY_RUN=0; rm -f "$PP_STATE_DIR/kmsg"; ping_send "http://k/api/push/x?status=up" success "$1"; cat "$PP_STATE_DIR/kmsg" ) }
eq "kuma ping msg: first line only"  "title-line" "$(km "title-line"$'\n'"$(printf 'x%.0s' {1..20000})")"
eq "kuma ping msg: max 200 chars"    "200" "$(km "$(printf 'y%.0s' {1..500})" | wc -c)"
mkdir -p "$PP_PVE_DIR/lxc"; cp "$PP_FIXTURES/status/196.conf" "$PP_PVE_DIR/lxc/196.conf"
# rollback on ZFS (CT 102 has a disk on zfs1) to an older snapshot: explained before PVE would fail; newest still works
cp "$PP_FIXTURES/status/196.conf" "$PP_PVE_DIR/lxc/102.conf"
ZR=$(cmd_rollback 102 patchpilot-20261130-1000 --dry-run 2>&1); zrc=$?
eq "rollback ZFS older snapshot: refused, names the newer ones and the fix" "1|1|1" \
   "$zrc|$(grep -c 'newer ones: patchpilot-20261130-1001 manual-keep' <<<"$ZR")|$(grep -c 'pct delsnapshot 102 patchpilot-20261130-1001; pct delsnapshot 102 manual-keep' <<<"$ZR")"
eq "rollback ZFS newest snapshot: allowed" "0|1" "$(cmd_rollback 102 manual-keep --dry-run >/dev/null 2>&1; echo $?)|$(cmd_rollback 102 manual-keep --dry-run 2>&1 | grep -c 'dry-run: nothing done')"
eq "rollback LVM-thin older snapshot: no ZFS refusal" "0" "$(cmd_rollback 196 patchpilot-20261130-1000 --dry-run 2>&1 | grep -c 'newest snapshot')"
rm -f "$PP_PVE_DIR/lxc/102.conf"
eq "snapshot names: exact list from the config" "patchpilot-20261130-1000 patchpilot-20261130-1001 manual-keep" "$(snapshot_names 196 | paste -sd' ')"
eq "snapshot names: a word from a description is not a snapshot" "1" "$(snapshot_names 196 | grep -qFx -- snapshot; echo $?)"
rm -f "$PP_PVE_DIR/lxc/196.conf"

echo "== bisect + fleet quarantine"
eq "apt_sim_pkgs" "libssl3t64 3.5.4-1~deb13u1|openssl 3.5.4-1~deb13u1|newpkg 1.0-1" "$(printf 'NOTE: x\nInst libssl3t64 [3.5.1-1] (3.5.4-1~deb13u1 Debian-Security:13/stable-security [amd64])\nInst openssl [3.5.1-1] (3.5.4-1~deb13u1 Debian-Security:13/stable-security [amd64]) []\nInst newpkg (1.0-1 Debian:13.2/stable [amd64])\nConf openssl (3.5.4-1~deb13u1 Debian-Security:13/stable-security [amd64])\n' | apt_sim_pkgs | paste -sd'|')"
eq "dnf_check_pkgs" "openssl-libs 1:3.2.2-16.el10_1|kernel-core 6.12.0-55.12.1.el10_0" "$(printf '\nopenssl-libs.x86_64     1:3.2.2-16.el10_1     baseos\nkernel-core.x86_64      6.12.0-55.12.1.el10_0 baseos\nObsoleting Packages\nfoo.x86_64 1.0-1 appstream\n' | dnf_check_pkgs | paste -sd'|')"
QA=$(mktemp); printf 'libfoo 2.3-1\nbar 1.0\n' >"$QA"
eq "q_match: only the exact quarantined version" "libfoo" "$(printf 'libfoo 2.3-1\nbar 1.1\nbaz 1.0\n' | q_match "$QA")"
rm -f "$QA"
( : >"$(q_file)"; QUARANTINE_DAYS=14; DRY_RUN=0
  q_add apt libfoo 2.3-1 "CT102 beta" "port 2283 no longer listening"; q_add apt libfoo 2.3-1 "CT103 x" "dup"; q_add rpm libfoo 2.3-1 "CT108 alma" "r"
  eq "q_add dedups per family+name+version" "2" "$(wc -l <"$(q_file)")"
  eq "q_active per family" "libfoo 2.3-1" "$(q_active apt)"
  printf 'apt\told\t1\t%s\tCT1 x\tr\n' "$(( $(date +%s) - 20 * 86400 ))" >>"$(q_file)"
  eq "q_active ignores expired" "libfoo 2.3-1" "$(q_active apt)"
  q_prune; eq "q_prune drops expired" "0" "$(grep -c old "$(q_file)")"
  eq "q_render" "  libfoo                       2.3-1                      apt     14 days left  CT102 beta: port 2283 no longer listening" "$(grep apt "$(q_file)" | NOW=$(awk -F'\t' '$1=="apt"{print $4; exit}' "$(q_file)") q_render)"
  eq "quarantine release: other version -> kept" "2" "$(log() { :; }; PP_LOCK=$(mktemp); cmd_quarantine release libfoo=9.9 >/dev/null; wc -l <"$(q_file)")"
  eq "quarantine release: NAME=VER (all families)" "0" "$(log() { :; }; PP_LOCK=$(mktemp); cmd_quarantine release libfoo=2.3-1 >/dev/null; wc -l <"$(q_file)")"
  rm -f "$(q_file)"
  eq "quarantine list: no file yet -> no error" "Held back on all guests (a version that broke a guest; QUARANTINE_DAYS=14):|  (nothing quarantined)|" "$(cmd_quarantine 2>&1 | paste -sd'|')|"
  : >"$(q_file)"; echo "$pass $fail" >"$PP_STATE_DIR/.subcounts" )
read -r pass fail <"$PP_STATE_DIR/.subcounts"   # the block runs in a subshell: keep its results
# the apt hold wrapper, run against fake apt-mark/apt-get
AH=$(mktemp -d); for c in grep printf; do ln -sf "$(command -v $c)" "$AH/$c" 2>/dev/null; done
printf '#!/bin/sh\necho "apt-mark $*" >>"%s/log"; [ "$1" = showhold ] && echo userheld; exit 0\n' "$AH" >"$AH/apt-mark"
printf '#!/bin/sh\necho "apt-get $*" >>"%s/log"; exit 0\n' "$AH" >"$AH/apt-get"; chmod +x "$AH/apt-mark" "$AH/apt-get"
PATH=$AH /bin/sh -c "$APT_HOLD_SH apt-get full-upgrade; rc=\$?; unhold_ours; exit \$rc" sh _ libfoo userheld   # as gsh passes it
eq "apt hold wrapper: holds ours, keeps the admin's hold" "apt-mark showhold|apt-mark hold libfoo|apt-get full-upgrade|apt-mark unhold libfoo" "$(paste -sd'|' "$AH/log")"
rm -rf "$AH"
# bisect search logic, with the install+health round replaced by a model: broken if the set contains a culprit
bs() { # culprits-regex n-packages [max-culprits] -> "rc|held|rounds"
    ( log() { :; }; RUN_DIR=$(mktemp -d); GL=CT; BISECT_MAX_ROUNDS=${4:-20}; BISECT_MAX_MINUTES=60; BISECT_MAX_CULPRITS=${3:-2}; BISECT_FIRST_REASON=r
      for i in $(seq 1 "$2"); do echo "pkg$i 1.$i"; done >"$RUN_DIR/pend.100"
      bisect_try() { BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); if grep -qE "^($CUL) " ; then HEALTH_MSG="broken by model"; return 1; fi; cat >/dev/null; return 0; }
      bisect_try_without() { local x; BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); shift 2; for x in $(seq 1 "$NPKG"); do
              [[ " $* " == *" pkg$x "* ]] && continue; [[ "pkg$x" =~ ^($CUL)$ ]] && { HEALTH_MSG="still broken"; return 1; }; done; return 0; }
      CUL=$1 NPKG=$2; bisect_os 100 apt-get; r=$?; printf '%s|%s|%s' "$r" "$BISECT_HELD" "$BISECT_ROUNDS"; rm -rf "$RUN_DIR" ) }
eq "bisect: one culprit among 96 -> found, <= 8 rounds" "0|pkg37=1.37|ok" "$(bs 'pkg37' 96 | awk -F'|' '{print $1 "|" $2 "|" ($3 <= 8 ? "ok" : $3)}')"
eq "bisect: culprit is the last package"                "0|pkg96=1.96|8" "$(bs 'pkg96' 96)"
eq "bisect: single pending update"                      "0|pkg1=1.1|1" "$(bs 'pkg1' 1)"
eq "bisect: two culprits -> both held"                  "0|pkg10=1.10 pkg80=1.80" "$(bs 'pkg10|pkg80' 96 | cut -d'|' -f1,2)"
eq "bisect: three culprits, max 2 -> gives up"          "1" "$(bs 'pkg10|pkg50|pkg80' 96 | cut -d'|' -f1)"
eq "bisect: round budget respected"                     "1" "$(bs 'pkg37' 96 2 3 | cut -d'|' -f1)"
eq "bisect: everything fails (not a package) -> stops after one search" "1|7" "$(bs 'pkg[0-9]+' 96 | awk -F'|' '{print $1 "|" $3}')"
# apt pulls the culprit (pkg80) in when pkg10 is installed (pkg10 depends on it): pkg10 looks guilty first, then the
# second search finds pkg80. Only pkg80 may be quarantined, and the guest ends healthy (last try = healthy set)
bsdep() {
    ( log() { :; }; RUN_DIR=$(mktemp -d); GL=CT; BISECT_MAX_ROUNDS=40; BISECT_MAX_MINUTES=60; BISECT_MAX_CULPRITS=2; BISECT_FIRST_REASON=r
      for i in $(seq 1 96); do echo "pkg$i 1.$i"; done >"$RUN_DIR/pend.100"
      bisect_try() { BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); LAST=broken; if grep -qE "^(pkg10|pkg80) "; then HEALTH_MSG=x; return 1; fi; LAST=ok; return 0; }
      bisect_try_without() { BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); shift 2; LAST=broken
              [[ " $* " == *" pkg80 "* ]] || { HEALTH_MSG="still broken"; return 1; }; LAST=ok; return 0; }
      bisect_os 100 apt-get; r=$?; printf '%s|%s|%s' "$r" "$BISECT_HELD" "$LAST"; rm -rf "$RUN_DIR" ) }
eq "bisect: a dependent package suspected first is not quarantined; guest left healthy" "0|pkg80=1.80|ok" "$(bsdep)"
eq "notes block: could not look for updates is not up to date" "**pve-patchpilot** ⚠️ updates may be missing · w|- OS packages: updates may be missing: no DNS" \
   "$(notes_block 'ct=102 name=x status=ok pkgs=0 sec=0 apps="" os="updates may be missing: no DNS"' w '' | sed -n '2p;/^- OS/p' | paste -sd'|')"
eq "notes block: an OS we can't update" "**pve-patchpilot** ✅ checked · w|- OS packages: not updated: no apt, dnf/yum or apk in Arch Linux" \
   "$(notes_block 'ct=102 name=x status=ok pkgs=0 os="not updated: no apt, dnf/yum or apk in Arch Linux"' w '' | sed -n '2p;/^- OS/p' | paste -sd'|')"
eq "notes block: held back" "- held back: libfoo 2.3-1 (broke a guest; quarantined on all guests)" "$(notes_block 'ct=102 name=x status=updated pkgs=95 held="libfoo=2.3-1"' w '' | grep 'held back')"

finish
