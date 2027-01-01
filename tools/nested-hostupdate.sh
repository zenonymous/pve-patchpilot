# shellcheck shell=bash
# tools/nested-hostupdate.sh -- sourced by nested-test.sh: the suite `hostupdate`, real updates of the test host itself.
#
# The setup puts a dozen Proxmox packages back to an older version, removes the newest kernel (the installer's stays) and
# adds a package of our own, pp-probe. So a host run has real updates to install, a new kernel among them. Every part
# starts the host run the way its timer does (pve-patchpilot-host.service):
#   nofetch  pp-probe's file is missing on its server: nothing installed, no hold, no root snapshot left, no reboot
#   halfway  pp-probe's install script fails: on hold, root snapshot kept, no reboot; then back by hand (--rollback-root)
#   broken   pp-probe breaks a main service from the next boot on: the check after boot rolls the host back
#   nonet    pp-probe gives the network card another name from the next boot on, as a new kernel can: nobody can reach the
#            host any more; the check after boot finds the router silent and rolls the host back
#   nohw     pp-probe makes a PCI device disappear from the next boot on, as a driver or kernel bug can: nothing else fails,
#            only the comparison of the hardware finds it, and the check after boot rolls the host back
#   noreboot (Proxmox VE) the new kernel is held, so nothing needs a reboot: a throwaway container and VM still start afterwards, no
#            hold, no root snapshot and no guest left behind
#   nostart  (Proxmox VE) the same, and pp-probe keeps every container from starting: the running ones don't notice, the
#            throwaway one does, and the host is rolled back
#   trial    like broken, with the kernel trial set up (skipped where there is none: ext4-bios)
#   good     everything newest, the new kernel through its trial boot, and still there after one more reboot. After the boot
#            some things are slow or broken, none of them a reason to roll back: the main service takes two minutes to
#            start, CT 101 can't start for six, pp-late.service fails (it did at the previous boot too), and so does
#            pp-job.service, which never did before, but is a job with a timer
#   again    (only when named; LVM) like broken, but GRUB can't be told to start the old kernel: a second reboot must do
#   selfback, self   (only when named; before a release) the host run also upgrades pve-patchpilot itself, from the published
#            package to this checkout's: its own files are replaced while it runs, and the new version does the check after
#            boot. selfback: that check fails, the new version rolls back, and the old one finds itself in the old root.
#            self: the old version set the kernel trial up too and starts it; after that a kernel pinned by hand must boot
# After a rollback the host must be exactly what it was: kernel, modules, /boot, every package, services and guests.
# Logs: NT_OUT/hu-PART-*.
# SPDX-License-Identifier: GPL-3.0-or-later
HU_ALL=nofetch,halfway,broken,nonet,nohw,noreboot,nostart,trial,good
HU_PKGS="pve-manager qemu-server pve-container pve-qemu-kvm libpve-storage-perl libpve-access-control libpve-guest-common-perl
 proxmox-widget-toolkit proxmox-backup-client proxmox-backup-file-restore spiceterm vncterm
 proxmox-backup-server proxmox-backup-docs proxmox-termproxy proxmox-mini-journalreader pve-xtermjs
 pmg-api pmg-gui pmg-docs pmg-log-tracker"

hu_setup() { # updates waiting on the test host, the installer's kernel the only one; snapshot `pre-hostupdate`
    on "PKGS='$HU_PKGS' bash -s" <<'EOS' || return 1
set -ex
export DEBIAN_FRONTEND=noninteractive
[ ! -r /var/lib/pve-patchpilot/kernel-trial.conf ] || pve-patchpilot host --remove-kernel-trial --yes
apt-get -qq update
mapfile -t ks < <(ls /boot/vmlinuz-*-pve | sed 's|.*/vmlinuz-||' | sort -V)
[ ${#ks[@]} -ge 2 ] || { echo "only one kernel installed"; exit 1; }
old=${ks[0]} new=${ks[-1]} meta=proxmox-kernel-$(cut -d. -f1,2 <<<"${ks[-1]}")
apt-cache madison "$meta" | awk '{print $3}' | grep -qx "${old%-pve}" || { echo "$meta has no version ${old%-pve}"; exit 1; }
want=("$meta=${old%-pve}") gone=0 names=("$meta")
for k in "${ks[@]:1}"; do want+=("$(dpkg-query -S "/boot/vmlinuz-$k" | cut -d: -f1)-"); gone=$((gone + 1)); done
# as many of PKGS as apt can put back without removing anything else
for p in $PKGS; do
    cur=$(dpkg-query -W -f='${db:Status-Abbrev}${Version}' "$p" 2>/dev/null) || continue
    [[ $cur == "ii "* ]] || continue
    v=$(apt-cache madison "$p" | awk '{print $3}' | while read -r x; do if dpkg --compare-versions "$x" lt "${cur#ii }"; then echo "$x"; break; fi; done)
    [ -n "$v" ] || continue
    sim=$(apt-get -s install --allow-downgrades "${want[@]}" "$p=$v" 2>/dev/null) || continue
    [ "$(grep -c '^Remv ' <<<"$sim")" = "$gone" ] || continue
    want+=("$p=$v"); names+=("$p")
done
[ ${#names[@]} -ge 4 ] || { echo "only ${#names[@]} packages have an older version"; exit 1; }
apt-get -q -y -o Dpkg::Options::=--force-confold --purge install --allow-downgrades "${want[@]}"
if command -v pveversion >/dev/null; then echo pveproxy; elif command -v pmgversion >/dev/null; then echo pmgproxy; else echo proxmox-backup-proxy; fi >/root/pp-service
echo "$new" >/root/pp-new-kernel; echo "${names[@]}" >/root/pp-packages

cat >/usr/local/sbin/pp-offer <<'GO'
#!/bin/bash
# test-only: pp-offer VERSION [halfway|broken|again|nonet|nohw|nostart]: the local repository has this version of pp-probe
set -e
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; mkdir -p "$d/DEBIAN" "$d/usr/share/pp-probe" /opt/pp-repo
echo "$1" >"$d/usr/share/pp-probe/version"
printf 'Package: pp-probe\nVersion: %s\nArchitecture: all\nMaintainer: tests <root@localhost>\nDescription: test-only\n' "$1" >"$d/DEBIAN/control"
case ${2:-} in
    halfway) printf '#!/bin/sh\necho "pp-probe: made to fail" >&2\nexit 1\n' >"$d/DEBIAN/postinst"; chmod 755 "$d/DEBIAN/postinst" ;;
    broken|again)   # fine until the reboot: the service only starts in the boot this package was made in
        u=$d/usr/lib/systemd/system/$(cat /root/pp-service).service.d; mkdir -p "$u"
        printf '[Service]\nExecStartPre=/bin/grep -q %s /proc/sys/kernel/random/boot_id\n' "$(cat /proc/sys/kernel/random/boot_id)" >"$u/pp-probe.conf"
        [ "$2" = broken ] || { mkdir -p "$d/usr/local/sbin"; printf '#!/bin/sh\nexit 0\n' >"$d/usr/local/sbin/grub-reboot"; chmod 755 "$d/usr/local/sbin/grub-reboot"; } ;;
    nonet)   # the card of the default route: that device itself (Backup Server, Mail Gateway) or the port of the bridge
        r=$(ip -4 -o route show default | sed -n '1s/.* dev \([^ ]*\).*/\1/p'); m=""
        for l in "/sys/class/net/$r" "/sys/class/net/$r"/lower_*; do [ ! -e "$l/device" ] || m=$(cat "$l/address"); done
        [ -n "$m" ] || { echo "no network card found under $r" >&2; exit 1; }
        mkdir -p "$d/usr/lib/systemd/network"
        printf '[Match]\nMACAddress=%s\nType=ether\n\n[Link]\nName=ppnet0\n' "$m" >"$d/usr/lib/systemd/network/10-pp-probe.link" ;;
    nostart) mkdir -p "$d/usr/share/lxc/config/common.conf.d"; echo 'lxc.hook.pre-start = /bin/false' >"$d/usr/share/lxc/config/common.conf.d/99-pp-probe.conf" ;;
    nohw)   # one the host can do without: a USB controller, or the display
        m=""; for l in /sys/bus/pci/devices/*; do case $(cat "$l/class") in 0x0c03*|0x03*) [ ! -e "$l/driver" ] || m=${l##*/} ;; esac; done
        [ -n "$m" ] || { echo "no USB controller or display found" >&2; exit 1; }
        u=$d/usr/lib/systemd/system; mkdir -p "$u/multi-user.target.wants"; ln -s ../pp-probe-hw.service "$u/multi-user.target.wants/"
        printf '[Unit]\nDescription=test-only: a PCI device disappears\nBefore=pve-patchpilot-postboot.service\n[Service]\nType=oneshot\nExecStart=/bin/sh -c "echo 1 >/sys/bus/pci/devices/%s/remove"\n' \
            "$m" >"$u/pp-probe-hw.service" ;;
esac
cd /opt/pp-repo; rm -f ./*.deb; dpkg-deb --root-owner-group -b "$d" "pp-probe_$1_all.deb" >/dev/null
for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; echo; done >Packages
GO
cat >/usr/local/sbin/pp-state <<'GO'
#!/bin/bash
# test-only: what a rollback of the host must bring back
k=$(uname -r) s=$(cat /root/pp-service)
echo "kernel $k, modules $([ -d "/lib/modules/$k/kernel" ] && echo there || echo MISSING)"
echo "service $s $(systemctl is-active "$s")"
echo "failed units: $(systemctl --failed --plain --no-legend | awk '{print $1}' | paste -sd' ')"
if command -v pct >/dev/null; then pct list | awk 'NR > 1 {print "CT" $1, $2}'; fi
lvs --noheadings -o vg_name,lv_name 2>/dev/null | awk '{print "volume " $1 "/" $2}' | sort
echo "kernels in /boot: $(ls /boot | sed -n 's/^vmlinuz-//p' | sort -V | paste -sd' ')"
echo "module folders: $(ls /lib/modules | sort -V | paste -sd' ')"
proxmox-boot-tool status 2>/dev/null | grep -i 'configured with'
echo "changed package files:"; dpkg -V $(cat /root/pp-packages) 2>&1 | sort
dpkg-query -W -f='${db:Status-Abbrev}${Package} ${Version}\n'
GO
cat >/usr/local/sbin/pp-slow <<'GO'
#!/bin/sh
# test-only: pp-slow SECONDS: rc 1 in the first SECONDS after the boot; also the hook script of CT 101: pp-slow ID PHASE
s=$1; [ -z "$2" ] || { [ "$2" = pre-start ] || exit 0; s=360; }
read -r up _ </proc/uptime; [ "${up%.*}" -ge "$s" ] || { echo "test-only: not in the first $s seconds after a boot" >&2; exit 1; }
GO
printf '[Unit]\nDescription=test-only: fails at every boot\n[Service]\nType=oneshot\nExecStart=/bin/false\n[Install]\nWantedBy=multi-user.target\n' >/etc/systemd/system/pp-late.service
systemctl enable pp-late.service
chmod 755 /usr/local/sbin/pp-offer /usr/local/sbin/pp-state /usr/local/sbin/pp-slow
pp-offer 1; echo "deb [trusted=yes] file:/opt/pp-repo ./" >/etc/apt/sources.list.d/pp-probe.list
apt-get -qq update; apt-get -q -y install pp-probe
EOS
    snap pre-hostupdate "updates waiting, the installer's kernel"
}
hu_wait() { # OLD-BOOT-ID PATTERN SECONDS [NO-SSH] -> the journal line of a later boot that has PATTERN; rc 1: not in time, 2: no ssh for NO-SSH (600) seconds
    local end r down=""; end=$(( $(date +%s) + $3 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        sleep 10
        if r=$(timeout 20 "${SSH[@]}" "root@$IP" "cat /proc/sys/kernel/random/boot_id; journalctl -b -t pve-patchpilot-host --no-pager -o cat | grep -E '$2' | tail -n 1" </dev/null 2>/dev/null); then
            down=""; [ "$(head -n 1 <<<"$r")" = "$1" ] || [ -z "$(sed 1d <<<"$r")" ] || { sleep 5; sed 1d <<<"$r"; return 0; }
        else down=${down:-$(date +%s)}; [ $(( $(date +%s) - down )) -lt "${4:-600}" ] || return 2; fi
    done; return 1
}
hu_autopsy() { # FILE: what the last boots say. A VM that does not answer is reset first: its journal is on the disk
    if ! wait_ssh 60; then
        log "the VM does not answer: resetting it to read its journal"; echo "no ssh: had to be reset" >"$1"
        vm_stop; vm_start; wait_ssh 600 || { echo "no ssh after the reset either" >>"$1"; return 1; }
    fi
    on 'for b in -3 -2 -1 0; do echo "== boot $b: $(journalctl -b $b -k -o cat --no-pager 2>/dev/null | grep -m 1 -o "Linux version [^ ]*")"
        journalctl -b $b -p err -o cat --no-pager 2>/dev/null | head -n 25; echo "-- pve-patchpilot"; journalctl -b $b -t pve-patchpilot-host -o cat --no-pager 2>/dev/null | tail -n 25; done; echo "== now"; pp-state | head -n 12' >>"$1" 2>&1
}
hu_part() { # PART -> rc 0 and what was seen; rc 1 and what was wrong
    local p=$1 f=$NT_OUT/hu-$1 b n new old pin svc line hold w bad=()
    if ! on "bash -s $p" >"$f-before.txt" 2>"$f-prepare.log" <<'EOS'; then echo "could not prepare it (log: $f-prepare.log)"; return 1; fi
exec 3>&1 1>&2; set -ex
old_release() { # the published package takes the place of this checkout; a local repository has this checkout's as its update
    [ ! -e /opt/pp-self/Packages ] || return 0
    cd /root/pve-patchpilot; ./install.sh --uninstall; mkdir /root/pp-keep; mv /etc/pve-patchpilot /root/pp-keep/etc; mv /var/lib/pve-patchpilot /root/pp-keep/lib
    u=https://zenonymous.github.io/pve-patchpilot/apt k=/usr/share/keyrings/pve-patchpilot.gpg
    pp-again curl -fsSL "$u/pve-patchpilot.gpg" -o $k
    printf 'Types: deb\nURIs: %s\nSuites: stable\nComponents: main\nSigned-By: %s\n' "$u" "$k" >/etc/apt/sources.list.d/pve-patchpilot.sources
    pp-again apt-get -q -o APT::Update::Error-Mode=any update; pp-again apt-get -q -y install pve-patchpilot
    c=/etc/pve-patchpilot/pve-patchpilot.conf; sed -i 's|^WEBHOOK_URL=.*|WEBHOOK_URL="http://127.0.0.1:8099/"|; s|^NOTIFY_BACKENDS=.*|NOTIFY_BACKENDS=webhook|' $c
    grep -q '^WEBHOOK_URL="http://127' $c; grep -q '^NOTIFY_BACKENDS=webhook' $c; pve-patchpilot check-config; pve-patchpilot version >/root/pp-old-version
    tools/release.sh 99.0.0-test --from-index --out /root/pp-dist --skip-checks; tools/build-deb.sh 99.0.0-test --dist /root/pp-dist
    mkdir -p /opt/pp-self; cd /opt/pp-self; cp /root/pp-dist/pve-patchpilot_99.0.0~test_all.deb .
    for f in *.deb; do dpkg-deb -f "$f"; echo "Filename: ./$f"; echo "Size: $(stat -c %s "$f")"; echo "SHA256: $(sha256sum "$f" | cut -d" " -f1)"; done >Packages
    echo "deb [trusted=yes] file:/opt/pp-self ./" >/etc/apt/sources.list.d/pp-self.list; cd /
}
timeout 600 systemctl is-system-running --wait || true   # booted a moment ago: some services may still be starting
case $1 in self*) old_release ;; esac
if [ -d /sys/firmware/efi ] || { [ "$1" != self ] && [ -s /etc/kernel/proxmox-boot-uuids ]; }; then   # (as trial_ok; 0.2.0: UEFI only)
    case $1 in trial|good|self) [ -r /var/lib/pve-patchpilot/kernel-trial.conf ] || pve-patchpilot host --setup-kernel-trial --yes ;; esac
fi
case $1 in nofetch) pp-offer 2; rm /opt/pp-repo/*.deb ;; halfway) pp-offer 2 halfway ;; trial|selfback) pp-offer 3 broken ;; good|self|noreboot) pp-offer 4 ;; *) pp-offer 3 "$1" ;; esac
if command -v pct >/dev/null; then for id in 100 101; do pct status $id | grep -q running || pct start $id; done; fi
case $1 in noreboot|nostart)
    apt-mark hold "$(cut -d' ' -f1 /root/pp-packages)"; rm -f /run/reboot-required
    # a VM too, where the test host can run one
    qm create 102 --name vm-nodisk --memory 64 && { qm start 102 || qm destroy 102; } ;; esac
sed -i '/^HOST_NET_WAIT=/d' /etc/pve-patchpilot/pve-patchpilot.conf
[ "$1" != nonet ] || echo 'HOST_NET_WAIT=60' >>/etc/pve-patchpilot/pve-patchpilot.conf
if [ "$1" = good ]; then
    systemctl reset-failed pp-late.service   # fixed by hand since the boot
    # started at boot and by a timer, like a Mail Gateway's clamav-freshclam-once.service; fine in this boot only
    printf '[Unit]\nDescription=test-only: a job with a timer\n[Service]\nType=oneshot\nExecStart=/bin/grep -q %s /proc/sys/kernel/random/boot_id\n[Install]\nWantedBy=multi-user.target\n' \
        "$(cat /proc/sys/kernel/random/boot_id)" >/etc/systemd/system/pp-job.service
    printf '[Timer]\nOnCalendar=yearly\n[Install]\nWantedBy=timers.target\n' >/etc/systemd/system/pp-job.timer
    systemctl daemon-reload; systemctl enable --now pp-job.service pp-job.timer
    u=/etc/systemd/system/$(cat /root/pp-service).service.d; mkdir -p "$u"
    printf '[Service]\nTimeoutStartSec=400\nExecStartPre=/bin/sh -c "until pp-slow 150; do sleep 5; done"\n' >"$u/pp-slow.conf"; systemctl daemon-reload
    if command -v pct >/dev/null; then
        mkdir -p /var/lib/vz/snippets; cp /usr/local/sbin/pp-slow /var/lib/vz/snippets/
        pvesm set local --content "$(pvesh get /storage/local --output-format json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["content"])'),snippets"
        pct set 101 --hookscript local:snippets/pp-slow
    fi
fi
apt-get -qq update; apt-get -s full-upgrade | awk '/^Inst / {print $2}' >/root/pp-pending
grep -qx pp-probe /root/pp-pending
# the kernel that waits now: Proxmox may have published a newer one since hu_setup
k=$(sed -nE 's/^proxmox-kernel-([0-9].*-pve)(-signed)?$/\1/p' /root/pp-pending | sort -V | tail -n 1); case $1 in noreboot|nostart) [ -z "$k" ]; k=$(uname -r) ;; esac; [ -n "$k" ]; echo "$k" >/root/pp-new-kernel
[[ $1 != self* ]] || grep -qx pve-patchpilot /root/pp-pending
pp-state >&3
EOS
    n=$(on 'wc -l </root/pp-pending'); new=$(on 'cat /root/pp-new-kernel'); svc=$(on 'cat /root/pp-service'); b=$(on 'cat /proc/sys/kernel/random/boot_id')
    on 'systemctl start --no-block pve-patchpilot-host.service'
    if [ "$p" = halfway ] || [ "$p" = nofetch ] || [ "$p" = noreboot ]; then
        for _ in $(seq 1 120); do sleep 10; [ "$(on 'systemctl show -p ActiveState --value pve-patchpilot-host.service' || true)" = activating ] || break; done
        on 'journalctl -b -t pve-patchpilot-host -o cat --no-pager' >"$f-run.log" || true
    fi
    if [ "$p" = nofetch ]; then
        grep -q "SUMMARY .*: $n package(s) could not be downloaded\$" "$f-run.log" || bad+=("the summary says: $(grep -o 'SUMMARY .*' "$f-run.log" | tail -n 1)")
        on 'grep . /var/lib/vz/pp-notify.log | tail -n 1' >"$f-notify.txt" || true
        grep -q 'NOT installed: they could not be downloaded (3 tries): Failed to fetch file:' "$f-notify.txt" || bad+=("no message with the reason")
        [ "$(on 'cat /proc/sys/kernel/random/boot_id')" = "$b" ] || bad+=("it rebooted")
        w=$(on 'cat /var/lib/pve-patchpilot/host-hold 2>/dev/null; ls -d /var/lib/pve-patchpilot/host-snapshot.info 2>/dev/null; lvs --noheadings -o lv_name 2>/dev/null | grep pp-root-snap; zfs list -H -t snapshot -o name 2>/dev/null | grep pve-patchpilot-pre-update; true') || w="no answer"
        [ -z "$w" ] || bad+=("left behind: $(paste -sd' ' <<<"$w")")
        on pp-state >"$f-after.txt" || bad+=("could not read the state")
        diff "$f-before.txt" "$f-after.txt" >"$f-diff.txt" || bad+=("$(grep -c '^[<>]' "$f-diff.txt") lines differ from before, first: $(grep -m 1 '^>' "$f-diff.txt")")
        [ ${#bad[@]} = 0 ] || { (IFS=';'; echo "${bad[*]} (logs: $f-*)"); return 1; }
        echo "$n packages waiting, none installed, no hold, no snapshot"; return 0
    fi
    if [ "$p" = noreboot ]; then
        grep -q "SUMMARY .*: $n package(s) upgraded\$" "$f-run.log" || bad+=("the summary says: $(grep -o 'SUMMARY .*' "$f-run.log" | tail -n 1)")
        w=$(grep -o 'guests: a container.* still start$' "$f-run.log") || bad+=("no test of the guests: $(grep -o 'guests: .*' "$f-run.log" | paste -sd';')")
        ! on 'qm status 102 2>/dev/null | grep -q running' || [[ $w == *"and a VM"* ]] || bad+=("a VM runs here, but none was tested: $(grep -o 'guests: .*' "$f-run.log" | paste -sd';')")
        [ "$(on 'cat /proc/sys/kernel/random/boot_id')" = "$b" ] || bad+=("it rebooted")
        hold=$(on 'cat /var/lib/pve-patchpilot/host-hold 2>/dev/null; ls -d /var/lib/pve-patchpilot/host-snapshot.info /var/lib/pve-patchpilot/guest-start-test 2>/dev/null; lvs --noheadings -o lv_name 2>/dev/null | grep pp-root-snap; zfs list -H -t snapshot -o name 2>/dev/null | grep pve-patchpilot-pre-update; { pct list; qm list; } | grep pve-patchpilot-start-test; systemctl --failed --plain --no-legend | grep pve-container; true') || hold="no answer"
        [ -z "$hold" ] || bad+=("left behind: $(paste -sd' ' <<<"$hold")")
        diff <(grep -E '^(CT|volume)' "$f-before.txt") <(on pp-state | grep -E '^(CT|volume)') >"$f-diff.txt" || bad+=("not the same guests and volumes: $(grep -m 1 '^[<>]' "$f-diff.txt")")
        [ ${#bad[@]} = 0 ] || { (IFS=';'; echo "${bad[*]} (logs: $f-*)"); return 1; }
        echo "$n packages, no reboot; $w"; return 0
    fi
    if [ "$p" = halfway ]; then
        grep -q 'SUMMARY .*update FAILED' "$f-run.log" || bad+=("not reported as failed")
        [ "$(on 'cat /proc/sys/kernel/random/boot_id')" = "$b" ] || bad+=("it rebooted")
        hold=$(on 'cat /var/lib/pve-patchpilot/host-hold' 2>/dev/null) || true; [[ $hold == *"full-upgrade failed"* ]] || bad+=("not on hold after the failure")
        on 'pve-patchpilot host --rollback-root --yes' >"$f-rollback.log" 2>&1 || true
    fi
    w=600; [ "$p" != nonet ] || w=1200   # there nobody can reach the VM until it has rolled itself back
    line=$(hu_wait "$b" 'POSTBOOT( ok| rolled back| interrupted|:)' 2400 "$w"); case $? in
        1) bad+=("no result of the check after boot within 40 minutes") ;;
        2) bad+=("no ssh for $((w / 60)) minutes") ;;
    esac
    if [ ${#bad[@]} -gt 0 ] && [ -z "$line" ]; then hu_autopsy "$f-autopsy.txt" || true; (IFS=';'; echo "${bad[*]} (see $f-autopsy.txt)"); return 1; fi
    on pp-state >"$f-after.txt" || bad+=("could not read the state")
    on 'journalctl -t pve-patchpilot-host -o short-iso --no-pager | tail -n 200' >"$f-journal.txt" || true
    on 'tail -n 6 /var/lib/vz/pp-notify.log' >"$f-notify.txt" || true
    hold=$(on 'cat /var/lib/pve-patchpilot/host-hold 2>/dev/null') || hold=""
    if [ "$p" = good ]; then
        w="kernel $new passed its trial boot and is now the default"; trial_ok || w=""
        [[ $line == *"POSTBOOT ok"*"$w"* ]] || bad+=("check after boot: $line")
        grep -q "SUMMARY .*: $n package(s) upgraded, rebooting" "$f-journal.txt" || bad+=("the summary does not say $n packages")
        for w in "kernel $new, modules there" "service $svc active" "failed units: pp-job.service pp-late.service"; do grep -qxF "$w" "$f-after.txt" || bad+=("not found: $w"); done
        diff <(grep '^CT' "$f-before.txt") <(grep '^CT' "$f-after.txt") >/dev/null || bad+=("not the same guests running")   # (none on pbs/pmg)
        w=$(on "apt-get -s full-upgrade | grep -c '^Inst '") || true; [ "$w" = 0 ] || bad+=("$w packages still waiting")
        [ -z "$hold" ] || bad+=("on hold: $hold")
        [[ $line == *"failed, as before the update or after the previous boot: pp-late.service"* ]] || bad+=("pp-late.service, which fails at every boot, is not mentioned")
        sed -n '/upgraded, rebooting/,$p' "$f-journal.txt" | grep -q 'network: the router answers again' || bad+=("the network was not checked after the reboot")
        sed -n '/upgraded, rebooting/,$p' "$f-journal.txt" | grep -q 'hardware: nothing missing that was there before' || bad+=("the hardware was not compared after the reboot")
        [[ $line == *"failed, but no reason to roll back (a timer starts it again): pp-job.service"* ]] || bad+=("pp-job.service, a job with a timer, is not mentioned")
        ! grep -q '^CT' "$f-before.txt" || grep -q 'could not start 101 yet; trying again' "$f-journal.txt" || bad+=("CT 101 started at once: that check tested nothing")
        plain_reboot || bad+=("no ssh after one more reboot"); w=$(on 'uname -r') || w="no answer"; [ "$w" = "$new" ] || bad+=("one more reboot ran $w")
        line="$n packages, kernel $new"
    elif [ "$p" = self ]; then
        [[ $line == *"POSTBOOT ok"* ]] || bad+=("check after boot: $line")
        grep -q "SUMMARY .*: $n package(s) upgraded, rebooting" "$f-journal.txt" || bad+=("the summary does not say $n packages")
        # sent by the old version after its files had been replaced, then by the new one
        for w in 'package(s) upgraded, rebooting' 'reboot OK'; do grep -qF "$w" "$f-notify.txt" || bad+=("no message: $w"); done
        for w in "kernel $new, modules there" "service $svc active" "$(grep '^failed units:' "$f-before.txt")"; do grep -qxF "$w" "$f-after.txt" || bad+=("not found: $w"); done
        w=$(on 'pve-patchpilot version') || true; [ "$w" = "pve-patchpilot 99.0.0-test" ] || bad+=("runs $w")
        [ -z "$hold" ] || bad+=("on hold: $hold")
        w="$n packages, kernel $new, and $(on 'cat /root/pp-old-version') upgraded itself"
        if on 'test -d /sys/firmware/efi'; then   # the old version set the kernel trial up
            [[ $line == *"kernel $new passed its trial boot and is now the default"* ]] || bad+=("no trial boot: $line")
            old=$(sed -n '1s/^kernel \([^,]*\).*/\1/p' "$f-before.txt")
            on "set -x; cat /etc/default/grub.d/pve-patchpilot.cfg; proxmox-boot-tool kernel pin $old && { [ ! -s /etc/kernel/proxmox-boot-uuids ] || proxmox-boot-tool refresh; }" >"$f-pin.log" 2>&1 ||
                bad+=("could not pin $old")
            plain_reboot || bad+=("no ssh after the reboot into the pinned kernel")
            pin=$(on 'uname -r') || pin="no answer"; [ "$pin" = "$old" ] || bad+=("$old is pinned, but a reboot by hand ran $pin")
            w+=" with a trial boot; then pinned $pin"
        fi
        line=$w
    else
        diff "$f-before.txt" "$f-after.txt" >"$f-diff.txt" || bad+=("$(grep -c '^[<>]' "$f-diff.txt") lines differ from before, first: $(grep -m 1 '^>' "$f-diff.txt")")
        grep -q 'rolled back to the pre-update state' "$f-notify.txt" || bad+=("no message about the rollback")
        [[ $hold == *"rolled back"* ]] || bad+=("not on hold after the rollback: ${hold:-nothing}")
        if [ "$p" != halfway ]; then
            if [ "$p" = nonet ]; then   # units that need the network may be named after it
                [[ $hold == *"rolled back: no network: "*" is gone, new network card: ppnet0"* ]] || bad+=("other reason: $hold")
                grep -q 'The router answers again: the update had broken the network' "$f-notify.txt" || bad+=("the message does not say that the network is back")
            elif [ "$p" = nohw ]; then
                [[ $hold == *"rolled back: hardware: "*" is gone"* ]] || bad+=("other reason: $hold")
                grep -q 'The hardware is back: the update had broken it' "$f-notify.txt" || bad+=("the message does not say that the hardware is back")
            elif [ "$p" = nostart ]; then
                [[ $hold == *"rolled back: guests: a new container can't start any more: "* ]] || bad+=("other reason: $hold")
                on '! { pct list; qm list; } | grep pve-patchpilot-start-test' || bad+=("a throwaway guest is left")
            else [[ $hold == *"$svc not running"* ]] || bad+=("other reason: $hold"); fi
            w=$(on 'head -n 2 "$(ls -td /var/lib/pve-patchpilot/evidence/host-* | head -n 1)/failed-boot.log"') || true
            [[ $w == *"kernel $new;"* ]] || bad+=("the check did not fail on the new kernel: $w")
        fi
        on 'pve-patchpilot host --release-hold && pve-patchpilot host --check-root-snapshot' >"$f-release.log" 2>&1 || bad+=("no new root snapshot possible")
        line="$n packages with kernel $new gone again, all as before on $(sed -n '1s/^kernel \([^,]*\).*/\1/p' "$f-after.txt")"
        [ "$p" != selfback ] || line+=", $(on 'pve-patchpilot version') too"
    fi
    [ ${#bad[@]} = 0 ] && { echo "$line"; return 0; }
    hu_autopsy "$f-autopsy.txt" || true; (IFS=';'; echo "${bad[*]} (logs: $f-*)"); return 1
}
hostupdate() { # hostupdate[:PART,PART...] -> results; rc 1 if anything failed
    local p was="" out rc=0 list=${1#hostupdate}; local -a parts; list=${list#:}; IFS=, read -r -a parts <<<"${list:-$HU_ALL}"
    hu_setup >"$NT_OUT/hu-setup.log" 2>&1 || { result hostupdate "FAILED: setup (log: $NT_OUT/hu-setup.log)"; rollback prepared; return 1; }
    for p in "${parts[@]}"; do
        if [ "$p" = trial ] && ! trial_ok; then result "hostupdate $p" "skipped: no kernel trial on this layout"; continue; fi
        if [[ $p == self* ]] && [ "$(prod_on)" != pve ]; then result "hostupdate $p" "skipped: no published package for this host yet (0.3.0 is the first)"; continue; fi
        # the self parts bring their own installation: they start from the snapshot, and so does a part after them
        if [[ $p == noreboot || $p == nostart ]] && [ "$(prod_on)" != pve ]; then result "hostupdate $p" "skipped: no guests on this host"; continue; fi
        # (a part with the kernel on hold leaves that behind)
        if [ -n "$was" ] && [[ $was$p == *self* || $was == noreboot || $was == nostart ]]; then rollback pre-hostupdate; fi
        was=$p
        if out=$(hu_part "$p"); then result "hostupdate $p" "passed ($out)"
        else result "hostupdate $p" "FAILED: $out"; rc=1; rollback pre-hostupdate; fi
    done
    rollback prepared; return $rc
}
