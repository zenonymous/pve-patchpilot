#!/bin/bash
# Unit tests: can guests still start after a host update. Run it alone: bash tests/run.sh guesttest
. "${BASH_SOURCE[0]%/*}/../unit.sh"

echo "== guests after a host update without a reboot (guesttest.sh)"
. "$LIB/guesttest.sh"
eq "gt_params: storage, bridge, unprivileged; not those of a snapshot" "local-lvm|vmbr0|0 zfs1|vnet.5|1" \
   "$(gt_params lxc <"$PP_FIXTURES/pct/100.conf") $(printf 'net1: name=eth1,bridge=vnet.5,firewall=1\nrootfs: zfs1:subvol-1-disk-0,size=8G\nunprivileged: 1\n[old]\nrootfs: x:y\n' | gt_params lxc)"
eq "gt_params: container on a folder of the host -> no storage" "1" "$(printf 'rootfs: /srv/ct,size=8G\n' | gt_params lxc; echo $?)"
eq "gt_params: VM without a network card" "||0" "$(printf 'name: x\nscsi0: local-lvm:vm-1-disk-0\n' | gt_params qemu)"
T=$(mktemp); gt_template "$T"; R=$(mktemp -d); tar -C "$R" -xf "$T"
eq "template: enough for Proxmox (sbin, 10 members), and small" "yes yes yes" \
   "$(tar -tf "$T" | grep -q '^./sbin/$' && echo yes) $([ "$(tar -tf "$T" | wc -l)" -ge 10 ] && echo yes) $([ "$(stat -c %s "$T")" -lt 30000000 ] && echo yes)"
eq "template: every library that sh and sleep need is in it" "" \
   "$(ldd /bin/sh /bin/sleep | grep -oE '/[^ ]+\.so[^ ]*' | while read -r f; do [ -s "$R$f" ] || echo "$f"; done)"
rm -rf "$T" "$R"

# pct and qm that remember their guests in $B; $B/fail-KIND-WHAT: that step fails, with this text
B=$(mktemp -d); mkdir "$B/bin"
cat >"$B/bin/pct" <<'X'
#!/bin/bash
k=${0##*/}; B=${0%/bin/*}; c=$1 id=$2; f=$B/$k.$id
echo "$k $*" | sed -E 's# /[^ ]*\.tar# TAR#' >>"$B/log"
bad() { [ -e "$B/fail-$k-$1" ] || return 1; echo "first line"; cat "$B/fail-$k-$1"; }
case $c in
  list) printf 'ID S\n'; for f in "$B/$k".*; do [ -e "$f" ] || continue; i=${f##*.}; if [ $k = qm ]; then echo "$i x running"; else echo "$i running"; fi; done ;;
  create) ! bad create || exit 1; [ ! -e "$f" ] || { echo "$id already exists"; exit 1; }
     echo "stopped" >"$f.st"; n=$(sed -E 's/.*--(hostname|name) ([^ ]+).*/\2/' <<<"$*"); [ $k = qm ] && echo "name: $n" >"$f" || echo "hostname: $n" >"$f" ;;
  config) cat "$f" ;;
  start) ! bad start || exit 1; if bad stays >/dev/null; then echo stopped; else echo running; fi >"$f.st" ;;
  stop) echo stopped >"$f.st" ;;
  status) echo "status: $(cat "$f.st")" ;;
  destroy) ! bad destroy || exit 1; rm "$f" "$f.st" ;;
esac
X
chmod 755 "$B/bin/pct"; cp "$B/bin/pct" "$B/bin/qm"; PATH=$B/bin:$PATH; hash -r
export GT_PAUSE=0 GT_AGAIN=0
running_guest_ids() { printf '%s\n' ${GUESTS-101 102 201}; }
g_kind() { case $1 in 2*) echo qemu ;; 9999) cat "$B/kind" ;; *) echo lxc ;; esac; }
g_cfg() { if [ "$1" = 201 ]; then printf 'name: vm\nnet0: virtio=AA:BB,bridge=vmbr1\n'; else printf 'hostname: a\nrootfs: st%s:x,size=8G\nnet0: name=eth0,bridge=vmbr0\nunprivileged: 1\n' "$1"; fi; }
log() { echo "LOG $*" >>"$B/host.log"; }
systemctl() { echo "systemctl $*" >>"$B/log"; }
eval "$(declare -f gt_run | sed '1s/gt_run/gt_run_real/')"; gt_run() { echo "$1" >"$B/kind"; gt_run_real "$@"; }   # (g_kind of 9999, the ID that the stub of pvesh gives)
left() { find "$B" -name "*9999*" | wc -l; find "$PP_STATE_DIR" -name guest-start-test | wc -l; }
gb() { : >"$B/log"; gt_before; echo "rc=$? on=${GT_ON[*]} seen=$GT_SEEN why=$GT_WHY left=$(left | paste -sd,)"; }
ga() { : >"$B/log"; gt_after; echo "rc=$? lost=$GT_LOST note=$GT_NOTE left=$(left | paste -sd,)"; }
eq "before: both kinds start, like the first running guest of each; nothing left" \
   "rc=0 on=lxc=st101|vmbr0|1 qemu=|vmbr1|0 seen=a container and a VM why= left=0,0" "$(gb)"
eq "what is made: no address, no start at boot, the VM's link down; then stopped and destroyed" \
   "pct create 9999 TAR --hostname pve-patchpilot-start-test --ostype unmanaged --arch $(dpkg --print-architecture) --rootfs st101:0.0625 --memory 64 --swap 0 --unprivileged 1 --onboot 0 --net0 name=eth0,bridge=vmbr0|pct start 9999|pct stop 9999|systemctl reset-failed pve-container@9999.service|pct destroy 9999 --purge|qm create 9999 --name pve-patchpilot-start-test --memory 64 --onboot 0 --net0 virtio,bridge=vmbr1,link_down=1|qm start 9999|qm stop 9999|qm destroy 9999 --purge" \
   "$(grep -vE ' (config|status) ' "$B/log" | paste -sd'|')"
gt_before
eq "after: both still start" "rc=0 lost= note= left=0,0" "$(ga)"
echo "startup for container '9999' failed" >"$B/fail-pct-start"
eq "after: containers can't start any more -> lost, tried twice, nothing left" "rc=1 lost=a new container can't start any more: startup for container '9999' failed note= left=0,0|2" "$(ga)|$(grep -c 'pct start' "$B/log")"
eq "before: a kind that doesn't start before the update either is left out" \
   "rc=0 on=qemu=|vmbr1|0 seen=a VM why=a container doesn't start before the update either: startup for container '9999' failed left=0,0" "$(gb)"
rm "$B/fail-pct-start"; : >"$B/fail-qm-stays"
eq "after: a VM that stops right away is lost too" "rc=1 lost=a new VM can't start any more: it stopped again right after its start note= left=0,0" "$(ga)"
rm "$B/fail-qm-stays"; echo "storage is full" >"$B/fail-pct-create"
eq "after: it can't be made -> says nothing about starting: no failure" "rc=0 lost= note=a container could not be made: storage is full left=0,0" "$(ga)"
rm "$B/fail-pct-create"
eq "switched off; no running guest" "rc=1 on= seen= why=switched off (HOST_GUEST_TEST=0) left=0,0 / rc=1 on= seen= why=no guest runs here left=0,0" "$(HOST_GUEST_TEST=0 gb) / $(GUESTS="" gb)"
# left by a run that was interrupted
echo "hostname: $GT_NAME" >"$B/pct.9999"; echo running >"$B/pct.9999.st"; echo 9999 >"$GT_LEFT"
eq "left over from an interrupted run: removed first, then the test" "rc=0 0,0" "$(gt_run lxc "st|vmbr0|1"; echo "rc=$? $(left | paste -sd,)")"
echo "hostname: somebody" >"$B/pct.9999"; echo running >"$B/pct.9999.st"; echo 9999 >"$GT_LEFT"; : >"$B/log"
eq "somebody else's guest has that ID by now: not touched" "rc=2 somebody running 0" \
   "$(gt_run lxc "st|vmbr0|1"; echo "rc=$? $(cut -d' ' -f2 "$B/pct.9999") $(cat "$B/pct.9999.st") $(grep -cE 'pct (stop|destroy)' "$B/log")")"
rm -f "$B"/pct.9999*; : >"$B/fail-pct-destroy"; : >"$B/host.log"
eq "can't be removed: said so, and remembered for the next run" "rc=0 9999 LOG WARN: could not remove the throwaway guest 9999 (pve-patchpilot-start-test): pct destroy 9999" \
   "$(gt_run lxc "st|vmbr0|1"; echo "rc=$? $(cat "$GT_LEFT") $(cat "$B/host.log")")"
rm -f "$B"/pct.9999* "$B/fail-pct-destroy" "$GT_LEFT"

# what the host run does about it
eval "$(awk '/^gt_check\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$LIB/host.sh")"
gc() { # [VAR=VALUE...] -> rc and GT_DO
    ( GT_ON=("lxc=st|vmbr0|1") HOST_ROLLBACK=1 HOST_REBOOT=1 need_reboot=0 SNAP=snapshot ASKS=0 BUSY=0 CL=0 LOST=1; for v in "$@"; do eval "$v"; done
      gt_after() { GT_LOST=x GT_NOTE=""; return "$LOST"; }; snap_now() { echo "$SNAP"; }; root_unlock_prompt() { [ "$ASKS" = 1 ]; }; busy_wait() { [ "$BUSY" = 0 ]; }
      is_cluster_node() { [ "$CL" != 0 ]; }; cluster_reboot_check() { [ "$CL" = 1 ]; }; gt_check; echo "$?${GT_DO:+ $GT_DO}" ); }
eq "host run: all fine, or nothing tested -> nothing to do" "0|0" "$(gc LOST=0)|$(gc 'GT_ON=()')"
eq "host run: lost -> back; also in a cluster that can miss this host" "1 back|1 back" "$(gc)|$(gc CL=1)"
eq "host run: lost, but no reboot by itself -> hold" "1 hold|1 hold|1 hold|1 hold|1 hold|1 hold" \
   "$(gc HOST_ROLLBACK=0)|$(gc HOST_REBOOT=0)|$(gc need_reboot=1)|$(gc ASKS=1)|$(gc BUSY=1)|$(gc CL=2)"
eq "host run: lost without a root snapshot -> only told" "1 tell" "$(gc SNAP=none)"

finish
