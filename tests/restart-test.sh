#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# restart-test.sh -- CTR_START_SH (lib/pve-patchpilot/checks.sh) against a real Docker that is really restarted, and a
# real Podman: run.sh only stubs what they report. For CI only: it restarts Docker, and it needs root and busybox-static.
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "for CI only: this restarts Docker on the machine it runs on"; exit 2; }
cd "$(dirname "$0")/.." || exit 1
. lib/pve-patchpilot/checks.sh

P=0; F=0
eq() { if [ "$2" = "$3" ]; then P=$((P + 1)); echo "  ok   $1"; else F=$((F + 1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi; }
state() { local e=$1 c; shift; for c in "$@"; do "$e" inspect -f '{{.State.Status}}' "$c" 2>&1; done | paste -sd' '; }
D=$(mktemp -d); mkdir "$D/bin"; cp "$(command -v busybox)" "$D/bin/busybox"   # an image without a download
for e in docker podman; do tar -C "$D" -c bin | "$e" import - pp-busybox >/dev/null; "$e" --version; done

box() { docker run -d --stop-timeout 1 --name "$@" >/dev/null; }
box bare pp-busybox /bin/busybox sleep 3600
box own --restart unless-stopped pp-busybox /bin/busybox sleep 3600
box soft --restart on-failure pp-busybox /bin/busybox sh -c 'trap "exit 0" TERM; while :; do /bin/busybox sleep 1; done'
box task --label com.docker.swarm.task.id=x pp-busybox /bin/busybox sleep 3600
eq "setup: four containers run" "running running running running" "$(state docker bare own soft task)"
sleep 2; systemctl restart docker; for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
box late pp-busybox /bin/busybox true; sleep 3
eq "Docker restarted: only the one with a restart policy is back" "exited running exited exited exited" "$(state docker bare own soft task late)"
lost() { sh -c "$1$CTR_START_SH" sh "${@:2}" | sort | tr '\t' ':' | paste -sd';'; }
eq "started again: what nothing else brings back; not Swarm's, nor one that ended by itself since" \
   "bare:no restart policy;soft:restart policy on-failure, and it ended without an error" "$(lost "" bare own soft task late gone)"
eq "...and they run" "running running running exited exited" "$(state docker bare own soft task late)"
docker kill bare >/dev/null; sleep 1
eq "one that stops by itself after that stays down" "|exited" "$(lost "" bare)|$(state docker bare)"
docker rm -f bare own soft task late >/dev/null

# a job that ends by itself during an update is no loss; one that fails, is stopped, or should keep running is
T0=$(date +%s); sleep 1
box job pp-busybox /bin/busybox sleep 12
box auto --rm pp-busybox /bin/busybox sleep 12
box fails pp-busybox /bin/busybox sh -c '/bin/busybox sleep 12; exit 3'
box stopped pp-busybox /bin/busybox sh -c 'trap "exit 0" TERM; while :; do /bin/busybox sleep 1; done'
box killedrm --rm pp-busybox /bin/busybox sh -c 'trap "exit 0" TERM; while :; do /bin/busybox sleep 1; done'
T1=$(date +%s); sleep 1; docker stop stopped killedrm >/dev/null; sleep 14
ended() { sh -c "$CTR_ENDED_SH" sh "$@" | paste -sd' '; }
eq "ended by itself, without an error: also with --rm" "job auto" "$(ended "$((T1 + 1))" job auto fails stopped killedrm gone)"
eq "one that was only started since is another container" "" "$(ended "$T0" job auto)"
systemctl restart docker; for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
eq "Docker restarted: it can't tell, so nothing is excused" "" "$(ended "$((T1 + 1))" job auto fails stopped)"
docker rm -f job fails stopped >/dev/null 2>&1

# Podman has no daemon: here it is the guest's restart that counts (an uptime of 0 s: it has just booted)
podman run -d --stop-timeout 1 --name bare localhost/pp-busybox /bin/busybox sleep 3600 >/dev/null; sleep 2
podman stop bare >/dev/null; sleep 1; echo "0.00 0.00" >"$D/uptime"
eq "Podman: started again after a restart of the guest" "bare:Podman does not start it at boot|running" \
   "$(PP_UPTIME=$D/uptime lost 'docker() { podman "$@"; }; ' bare)|$(state podman bare)"
podman stop bare >/dev/null; echo "100000.00 0.00" >"$D/uptime"
eq "Podman: no restart since it started -> stays down" "|exited" "$(PP_UPTIME=$D/uptime lost 'docker() { podman "$@"; }; ' bare)|$(state podman bare)"
podman rm -f bare >/dev/null; rm -rf "${D:?}"
echo "passed=$P failed=$F"; [ "$F" = 0 ]
