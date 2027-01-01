#!/bin/bash
# Unit tests: status, second check, config files, fingerprint. Run it alone: bash tests/run.sh checks
. "${BASH_SOURCE[0]%/*}/../unit.sh"

echo "== status / rollback subcommands"
F=$HERE/fixtures/status
SNAPJ=$(conf_snapshots <"$F/196.conf")
eq "snaps_newer: the two after the first, oldest first" "patchpilot-20261130-1001 manual-keep" "$(snaps_newer patchpilot-20261130-1000 <<<"$SNAPJ" | paste -sd' ')"
eq "snaps_newer: newest / unknown name / bad JSON -> nothing" "||" "$(snaps_newer manual-keep <<<"$SNAPJ")|$(snaps_newer nope <<<"$SNAPJ")|$(snaps_newer x <<<"garbage")"
eq "conf_snapshots" '[{"name": "patchpilot-20261130-1000", "snaptime": 1796030562}, {"name": "patchpilot-20261130-1001", "snaptime": 1796030624}, {"name": "manual-keep", "snaptime": 1796030625}]' "$SNAPJ"
BK='[{"volid":"local:backup/b-new","vmid":196,"content":"backup","notes":"pve-patchpilot rbtest","ctime":1796030800},
     {"volid":"local:backup/b-mine","vmid":196,"content":"backup","notes":"my own backup","ctime":1796030900},
     {"volid":"local:backup/b-other","vmid":197,"content":"backup","notes":"pve-patchpilot x","ctime":1796030950}]'
eq "rp_parse: ours only, by time" "snapshot patchpilot-20261130-1000 1796030562|snapshot patchpilot-20261130-1001 1796030624|backup local:backup/b-new 1796030800" \
    "$(printf '{"snapshots": %s, "backups": %s}' "$SNAPJ" "$BK" | rp_parse 196 | tr '\t' ' ' | paste -sd'|')"
eq "rp_parse: garbage -> nothing" "" "$(echo nope | rp_parse 196)"
eq "guest_rows: node filter, sorted, no templates" "100 CT alpha running|900 VM vm1 stopped" \
    "$(echo '[{"vmid":900,"type":"qemu","node":"pve","name":"vm1","status":"stopped"},{"vmid":100,"type":"lxc","node":"pve","name":"alpha","status":"running"},
             {"vmid":101,"type":"lxc","node":"other","name":"x","status":"running"},{"vmid":102,"type":"lxc","node":"pve","name":"tpl","status":"stopped","template":1},
             {"type":"storage","node":"pve"}]' | guest_rows pve | tr '\t' ' ' | paste -sd'|')"
SR=$(printf '102\tCT\tbeta\trunning\tpatchpilot-20261130-0335\t1\n103\tCT\tdns\trunning\tpatchpilot-20261130-0335\t3\n108\tCT\talma\tstopped\t\t0\n' |
     STATUS_TIMERS=$'guests\tTue 2026-12-01 03:31:03 CET\nhost\t' status_render "$F")
eq "status: runs" "  guests          2026-11-30 03:34 -> 03:36  4 ok, 2 updated; 1 notice(s)   (next: Tue 2026-12-01 03:31:03 CET)|  stopped-guests  never|  host            2026-11-29 05:09 -> 05:10  1 ok" "$(sed -n 2,4p <<<"$SR" | paste -sd'|')"
eq "status: guest rows" "$(tr -s " " <<<"  CT102    beta          running  updated     2026-11-30 03:35     1  patchpilot-20261130-0335              1")" "$(grep CT102 <<<"$SR" | tr -s " ")"
eq "status: never + no restore point" "$(tr -s " " <<<"  CT108    alma      stopped  never                               -                                  0")" "$(grep CT108 <<<"$SR" | tr -s " ")"
eq "status: rollback reason shown" "$(tr -s " " <<<"  CT103    dns          running  rolled-back 2026-11-30 03:36     5  patchpilot-20261130-0335              3|           -> health: http://127.0.0.1/admin/ failed")" "$(grep -A1 "^  CT103" <<<"$SR" | paste -sd'|' | tr -s " ")"
eq "status: notices" "  - CT103 dns: 2 security updates pending" "$(tail -1 <<<"$SR")"
eq "rollback plan: CT snapshot, running" "pct rollback 102 patchpilot-x --start 1" "$(GL=CT rollback_plan 102 snapshot patchpilot-x 1 local-lvm)"
eq "rollback plan: VM snapshot, stopped" "qm rollback 900 patchpilot-x --start 0" "$(GL=VM rollback_plan 900 snapshot patchpilot-x 0 "")"
eq "rollback plan: CT backup, running" "pct stop 196|pct restore 196 local:backup/v.tar.zst --force --storage local-lvm|pct start 196" "$(GL=CT rollback_plan 196 backup local:backup/v.tar.zst 1 local-lvm | paste -sd'|')"
eq "rollback plan: VM backup, stopped" "qmrestore local:backup/v.vma.zst 900 --force --storage local-lvm" "$(GL=VM rollback_plan 900 backup local:backup/v.vma.zst 0 local-lvm)"

echo "== second check: what broke in the hours after an update (secondcheck.py, secondcheck.sh)"
SC=$(mktemp -d); T0=$(date -u -d '2026-12-01 04:00' +%s)   # updated from 04:00 to 04:05, looked at again at 09:30
scpy() { TZ=UTC python3 -I "$LIB/secondcheck.py" "$@"; }
scpy info 'ct=102 name=web status=updated pkgs=12 sec=3 apps="paperless 2.1->2.2" snap=patchpilot-20261201-0400' "$T0" $((T0 + 300)) >"$SC/info"
eq "second: the update, from its result line" "CT102 web 12 paperless 2.1->2.2 patchpilot-20261201-0400" \
   "$(for k in label name pkgs apps snap; do scpy get "$SC/info" $k; done | paste -sd' ')"
eq "second: its age" "19500" "$(scpy age "$SC/info" $((T0 + 19800)))"
: >"$SC/hist"
sc() { local n; for n in before after now; do printf '%b\n' "$1" >"$SC/$n"; shift; done   # three samples -> what is wrong
       scpy compare "$SC/info" "$SC/before" "$SC/after" "$SC/now" "$SC/hist" 90 $((T0 + 19800)) | cut -f3- | paste -sd'|'; }
eq "second: crash loops: a service and a container; two restarts are none" \
   "service a.service keeps crashing: restarted by itself 8 times since the update|container app keeps crashing: restarted by itself 4 times since the update" \
   "$(sc "" "svc a.service 1" "svc a.service 9\nsvc b.service 2\nctr app 4")"
eq "second: the old version crashed even more often: no news" "" "$(sc "svc a.service 30" "" "svc a.service 12")"
eq "second: a counter that began again" "service a.service keeps crashing: restarted by itself 4 times since the update" "$(sc "" "svc a.service 9" "svc a.service 4")"
eq "second: out of memory" "it ran out of memory: processes were killed once since the update" "$(sc "oom 0" "oom 0" "oom 1")"
eq "second: it ran out of memory before the update too: no news" "" "$(sc "oom 5" "oom 5" "oom 6")"
eq "second: memory nearly full, and what uses it" "its memory is nearly full: 95% of 977 MiB (50% before the update); the largest processes: java 781 MiB" \
   "$(sc "mem 1000000 500000" "mem 1000000 520000" "mem 1000000 950000\ntop 800000 java")"
eq "second: ...a part of it in swap counts too" "its memory is nearly full: 98% of 977 MiB (50% before the update); the largest processes: java 781 MiB; 98 MiB is in swap" \
   "$(sc "mem 1000000 500000 0" "mem 1000000 520000 0" "mem 1000000 880000 100000\ntop 800000 java")"
eq "second: ...what was in swap before the update too is no news" "" "$(sc "mem 1000000 500000 400000" "mem 1000000 500000 0" "mem 1000000 600000 390000")"
eq "second: always was that full: no news" "" "$(sc "mem 1000000 920000" "mem 1000000 900000" "mem 1000000 950000")"
schist() { python3 -I -c 'import json, sys   # Proxmox history: 40% until the update, then so many points more every hour
t0, rate = int(sys.argv[1]), float(sys.argv[2])
print(json.dumps([{"time": t, "maxmem": 1000, "mem": 10 * (40 + max(0, t - t0 - 300) / 3600 * rate)} for t in range(t0 - 86400, t0 + 19800, 60)]))' "$T0" "$1" >"$SC/hist"; }
schist 5
eq "second: memory growing hour after hour" \
   "its memory use keeps growing: at most 40% in the day before the update, 66% of 977 MiB now, about 5 points more every hour: full in about 7 hours" \
   "$(sc "mem 1000000 400000" "mem 1000000 400000" "mem 1000000 670000")"
eq "second: ...but the guest itself says it is cache: no news" "" "$(sc "mem 1000000 400000" "mem 1000000 400000" "mem 1000000 420000")"
schist 0.5
eq "second: a little more every hour is normal" "" "$(sc "mem 1000000 400000" "mem 1000000 400000" "mem 1000000 430000")"
: >"$SC/hist"
eq "second: disk over the limit" "disk / is 93% full, 2.1 GiB free (70% right after the update)" "$(sc "" "disk\t/\t70\t9000" "disk\t/\t93\t2100")"
eq "second: disk already over it: the nightly run says so" "" "$(sc "" "disk\t/\t92\t2500" "disk\t/\t93\t2100")"
eq "second: disk filling up" "disk /var lib fills up: 37.1 GiB more since the update, 21.5 GiB free: full in about 3 hours at this rate" \
   "$(sc "" "disk\t/var lib\t40\t60000" "disk\t/var lib\t62\t22000")"
eq "second: slowly growing disk: no news" "" "$(sc "" "disk\t/\t40\t60000" "disk\t/\t46\t54000")"
eq "second: nothing known: nothing said, no error" "0" "$(rm -f "$SC/before" "$SC/after" "$SC/now"; scpy compare "$SC/info" "$SC/before" "$SC/after" "$SC/now" "$SC/none" 90 $((T0 + 19800)); echo $?)"
sct() { printf '%s' "$1" | scpy tasks 1000; }
eq "second: rolled back since" "rolled-back" "$(sct '[{"type":"vzrollback","starttime":2000,"status":"OK"},{"type":"vzstart","starttime":2005,"status":"OK"}]')"
eq "second: a failed rollback, or one before the update, is none" "|" "$(sct '[{"type":"vzrollback","starttime":2000,"status":"snapshot not found"}]')|$(sct '[{"type":"qmrollback","starttime":900,"status":"OK"}]')"
eq "second: someone stopped it; started again" "stopped|" \
   "$(sct '[{"type":"vzstart","starttime":1500,"status":"OK"},{"type":"vzshutdown","starttime":2000,"status":"OK"}]')|$(sct '[{"type":"qmstop","starttime":1500,"status":"OK"},{"type":"qmstart","starttime":2000,"status":"OK"}]')"
eq "second: no task list" "" "$(sct '')"
eq "second: the message" "CT102 web: updated 04:05 (12 packages; paperless 2.1->2.2) and fine then. Now, 5 hours later:
- new failed units: a.service
- lost: web 80
- it ran out of memory
Nothing was changed. If the update caused it, go back to before it: pve-patchpilot rollback 102 patchpilot-20261201-0400 (or in Proxmox: CT102 > Snapshots > patchpilot-20261201-0400 > Rollback). Everything written to CT102 since 04:00 is lost then, including app data. Tag it patchpilot-notify afterwards, or the next nightly run installs the same update again." \
   "$(printf 'new failed units: a.service; lost: web 80\nit ran out of memory\n' | scpy message "$SC/info" $((T0 + 19800)) snapshot "$T0" patchpilot-notify)"
eq "second: the message when the snapshot is gone" "Nothing was changed. The restore point from before the update (patchpilot-20261201-0400) is gone, so there is nothing to roll back to." \
   "$(echo x | scpy message "$SC/info" $((T0 + 19800)) gone 0 patchpilot-notify | tail -n 1)"
# the whole thing against a stub guest: $SC/guest = its sample, $SC/health = what the health check finds
scrun() { ( SECOND_DIR=$SC/state; RUN_DIR=$SC/run; DRY_RUN=0; MODE=auto; SECOND_CHECK=1; NODE=pve; KEEP_EVIDENCE=0; RETRY_WAIT=0; PP_CONF_DIR=$SC/conf
            take_lock() { :; }; outbox_flush() { :; }; log() { echo "$*"; }; apply_tags() { :; }; wait_booted() { :; }; g_label() { echo CT; }; g_name() { echo web; }
            mktemp() { mkdir -p "$SC/run2"; echo "$SC/run2"; }; g_cfg() { [ ! -e "$SC/deleted" ]; }; g_status() { cat "$SC/power"; }; g_failed_units() { :; }
            gsh() { [ -s "$SC/guest" ] && printf '%b\n' "$(cat "$SC/guest")"; }; pvesh() { [[ $* != */tasks* ]] || cat "$SC/tasks"; }
            health_wait() { HEALTH_MSG=$(cat "$SC/health"); [ "${LOOK_ONLY:-0}" = 1 ] || HEALTH_MSG="it may change the guest"; [ -z "$HEALTH_MSG" ]; }
            restore_points() { printf 'snapshot\tpatchpilot-20261201-0400\t%s\n' "$T0"; }; notify() { printf '%s|%s|%s\n' "$1" "$2" "$4" >"$SC/sent"; }
            "$@" ); }
scnight() { # RESULT-LINE: a nightly run that ends so, five hours ago
    rm -rf "$SC/state" "$SC/run" "$SC/sent"; mkdir -p "$SC/run" "$SC/conf"; : >"$SC/health"; : >"$SC/tasks"; echo running >"$SC/power"; echo "svc a.service 0\noom 0" >"$SC/guest"
    scrun second_before 102; echo "$1" >"$SC/run/results"; scrun second_note 102
    [ -e "$SC/state/102/info.json" ] && python3 -I -c 'import json, sys, time
d = json.load(open(sys.argv[1])); d["start"] = int(time.time()) - 18300; d["end"] = d["start"] + 300; json.dump(d, open(sys.argv[1], "w"))' "$SC/state/102/info.json"; }
SCU='ct=102 name=web status=updated pkgs=3 sec=1 apps="" snap=patchpilot-20261201-0400'
scsent() { if [ -e "$SC/sent" ]; then echo sent; else echo 'no message'; fi; }
scres() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["result"], d["text"])' "$SC/state/102/result.json" 2>/dev/null || echo none; }
scnight "${SCU/updated/ok}"
eq "second: nothing was updated: nothing to look at again" "second check: 0 guest(s) looked at, 0 with a problem" "$(scrun cmd_second_check)"
scnight "$SCU"
eq "second: all fine: no message" "CT102 web: fine|second check: 1 guest(s) looked at, 0 with a problem|ok fine|no message" "$(scrun cmd_second_check | paste -sd'|')|$(scres)|$(scsent)"
eq "second: each update is looked at once" "second check: 0 guest(s) looked at, 0 with a problem" "$(scrun cmd_second_check)"
echo "svc a.service 7" >"$SC/guest"; echo "lost: port 80 nginx" >"$SC/health"
eq "second: --guest looks again; --dry-run keeps nothing" "second check: 1 guest(s) looked at, 1 with a problem|ok fine" "$(scrun cmd_second_check --guest 102 --dry-run | tail -n 1)|$(scres)"
scrun cmd_second_check --guest 102 >/dev/null
eq "second: a problem: one message, high priority" "pve second check: CT102 web has a problem since its update|high|1|1" "$(head -n 1 "$SC/sent" | cut -d'|' -f1,2)|$(grep -c '^- lost: port 80 nginx$' "$SC/sent")|$(grep -c 'a.service keeps crashing: restarted by itself 7 times' "$SC/sent")"
eq "second: ...and kept for the status" "problem lost: port 80 nginx; service a.service keeps crashing: restarted by itself 7 times since the update" "$(scres)"
eq "second: ...apart from it, what only this check can see (for test guests)" "service a.service keeps crashing: restarted by itself 7 times since the update" "$(scrun second_get 102 own)"
eq "second: status shows it under the guest" "1" \
   "$(mkdir -p "$SC/st"; cp -r "$SC/state" "$SC/st/second"; printf '102\tCT\tweb\trunning\t\t0\n' | status_render "$SC/st" | grep -cE -- '-> second check [0-9: -]+: lost: port 80 nginx; service a')"
scnight "$SCU"; echo stopped >"$SC/power"
eq "second: not running any more" "problem it is not running any more, and nobody stopped it from Proxmox" "$(scrun cmd_second_check >/dev/null; scres)"
scnight "$SCU"; echo stopped >"$SC/power"; echo '[{"type":"vzstop","starttime":9999999999,"status":"OK"}]' >"$SC/tasks"
eq "second: someone stopped it: left alone, no message" "skipped stopped since|no message" "$(scrun cmd_second_check >/dev/null; scres)|$(scsent)"
scnight "$SCU"; echo '[{"type":"vzrollback","starttime":9999999999,"status":"OK"}]' >"$SC/tasks"; echo "lost: x" >"$SC/health"
eq "second: rolled back since: left alone" "skipped rolled back since|no message" "$(scrun cmd_second_check >/dev/null; scres)|$(scsent)"
scnight "$SCU"; : >"$SC/guest"
eq "second: it hangs" "problem commands in it no longer finish (tried twice, 60 seconds each)" "$(scrun cmd_second_check >/dev/null; scres)"
scnight "$SCU"; sed -i 's/"end": [0-9]*/"end": 9999999999/' "$SC/state/102/info.json"
eq "second: updated just now: next time" "102: updated less than 2 hours ago, next time" "$(scrun cmd_second_check | head -n 1)"
touch "$SC/deleted"; scrun cmd_second_check >/dev/null
eq "second: a deleted guest is forgotten" "0" "$(find "$SC/state" -mindepth 1 | wc -l)"
eq "second: the sample script runs here, and is read back" "1 1" \
   "$( (gsh() { sh -c "$2" sh "$3"; }; GL=CT; second_sample 102 >"$SC/now"); echo "$(grep -cE '^mem [0-9]+ [0-9]+ [0-9]+$' "$SC/now") $(grep -c '^top ' "$SC/now" | sed 's/[1-3]/1/')")"
printf 'MemTotal: 1000 kB\nMemAvailable: 300 kB\nSwapTotal: 500 kB\nSwapFree: 450 kB\n' >"$SC/meminfo"; mkdir -p "$SC/cg"; echo 122880 >"$SC/cg/memory.swap.current"
smem() { PP_MEMINFO=$SC/meminfo PP_CGROUP=$SC/$2 sh -c "$SECOND_SAMPLE_SH" sh "$1" 2>/dev/null | grep '^mem'; }
eq "second: swap in use: a container's own, a VM's, a container that doesn't show it" "mem 1000 700 120|mem 1000 700 50|mem 1000 700 0" "$(smem CT cg)|$(smem VM cg)|$(smem CT none)"
rm -rf "$SC"; unset -f scpy sc schist sct scrun scnight scsent scres

echo "== config parser (ppconf.py: nothing in a config file is executed)"
eq "config: HOST_CHECKS is a global list" "HOST_CHECKS=(mount:/mnt/nas 'cmd:a | b')|1" "$(cf global "HOST_CHECKS=(\"mount:/mnt/nas\" 'cmd:a | b')")|$(cf guest 'HOST_CHECKS=(a)' | grep -c 'global setting')"
eq "scalars: bare, quoted, empty, comments" "KEEP_SNAPSHOTS=2|NTFY_URL=http://x/y|PING_URL='a b'|WEBHOOK_AUTH_HEADER='Authorization: Bearer \$X'|GITHUB_TOKEN=''" \
   "$(cf global $'# c\n\nKEEP_SNAPSHOTS=2   # two\nNTFY_URL=http://x/y\nPING_URL="a b" # c\nWEBHOOK_AUTH_HEADER=\'Authorization: Bearer $X\'\nGITHUB_TOKEN=' | paste -sd'|')"
eq "list over several lines with comments" "APPS=(helper compose:/opt/a pin:/opt/b:V:o/r:minor)|CHECKS=('http://{ip}/|\"ok\":true' 'tcp:{ip}:22')" \
   "$(cf guest $'APPS=(helper   # first\n  "compose:/opt/a"\n  # a comment line\n  \'pin:/opt/b:V:o/r:minor\'\n)\nCHECKS=(\'http://{ip}/|"ok":true\' "tcp:{ip}:22")' | paste -sd'|')"
eq "empty list" "APPS=()" "$(cf guest 'APPS=()')"
eq "PIN_ACK_<VAR> pattern" "PIN_ACK_APP_VERSION=v1.2.3" "$(cf guest 'PIN_ACK_APP_VERSION=v1.2.3')"
eq "PIN_ACK_<var> with a lowercase .env variable (as the notice suggests it)" "PIN_ACK_app_version=v2.3.0" "$(cf global 'PIN_ACK_app_version=v2.3.0')"
eq "Windows line endings (CRLF) accepted" "KEEP_SNAPSHOTS=2|APPS=(helper)" \
   "$(f=$(mktemp); printf 'KEEP_SNAPSHOTS=2\r\nAPPS=(helper)\r\n' >"$f"; PPC guest "$f" 2>&1 | paste -sd'|'; rm -f "$f")"
eval "$(sed -n '/^kv() {/,/^}/p' "$LIB/host.sh")"
eq "host marker (kv): unit names with backslash escapes survive the round trip" \
   "FAILED_BEFORE='mnt-pve-nas\\x2dbackup.mount systemd-cryptsetup@luks\\x2d1.service'" \
   "$(f=$(mktemp); kv "$f" 'FAILED_BEFORE=mnt-pve-nas\x2dbackup.mount systemd-cryptsetup@luks\x2d1.service'; PPC marker "$f" 2>&1; rm -f "$f")"
eq "command substitution refused" "L1: unexpected '\$': quote the value ('...' is taken literally)" "$(cf global 'NTFY_URL=$(curl evil)')"
eq "\$ in double quotes refused" "L1: '\$' inside \"...\" is not allowed (nothing is expanded); use '...' for a literal" "$(cf global 'NTFY_URL="http://$HOST/x"')"
eq "backticks refused" "L1: unexpected '\`': quote the value ('...' is taken literally)" "$(cf global 'NTFY_URL=`id`')"
eq "two assignments on a line" "L1: unexpected text after the value (one setting per line; quote values with spaces)" "$(cf guest 'HELPER_REPO=a/b  HELPER_VERSION_FILE=/root/.b')"
eq "command after ;" "L1: unexpected ';' right after a value (one value per word; quote values with spaces)" "$(cf global 'FSTRIM=1; rm -rf /')"
eq "export refused" "L1: expected KEY=value" "$(cf global 'export FSTRIM=1')"
eq "unknown key + hint" "L2: unknown setting KEEP_SNAPSHOT (did you mean KEEP_SNAPSHOTS?)" "$(cf global $'# x\nKEEP_SNAPSHOT=3')"
eq "global key in guest file" "L1: NTFY_URL is a global setting (pve-patchpilot.conf), not a per-guest one" "$(cf guest 'NTFY_URL=x')"
eq "guest key in global file" "L1: MODE is a per-guest setting (guests.d/<vmid>.conf)" "$(cf global 'MODE=notify')"
eq "type: int" "L1: KEEP_SNAPSHOTS must be a whole number, got 'five'" "$(cf guest 'KEEP_SNAPSHOTS=five')"
eq "type: bool" "L1: FSTRIM must be 0 or 1, got 'yes'" "$(cf guest 'FSTRIM=yes')"
eq "type: enum" "L1: MODE must be one of auto|notify|exclude, got 'off'" "$(cf guest 'MODE=off')"
eq "list key needs a list" "L1: APPS is a list: APPS=(\"...\" \"...\")" "$(cf guest 'APPS=helper')"
eq "scalar key given a list" "L1: KEEP_SNAPSHOTS takes a single value, not a list" "$(cf guest 'KEEP_SNAPSHOTS=(1 2)')"
eq "unclosed list" "L1: APPS=( is never closed" "$(cf guest $'APPS=(helper\n"compose:/x"')"
eq "unterminated quote" "L1: unterminated '...'" "$(cf global "NTFY_URL='abc")"
eq "all errors reported, nothing printed" "L1|L3|rc=2" "$(f=$(mktemp); printf 'FSTRIM=2\nKEEP_SNAPSHOTS=1\nFOO=1\n' >"$f"; PPC global "$f" 2>&1 >/dev/null | sed "s|^$f:\([0-9]*\):.*|L\1|" | paste -sd'|' | tr -d '\n'; o=$(PPC global "$f" 2>/dev/null); printf '|rc=%s%s' "$(PPC global "$f" >/dev/null 2>&1; echo $?)" "$o"; rm -f "$f")"
QV=$'a \'b\' "c" $d `e` \\f | ; & < > ( ) # * ? ~'
eq "odd characters survive the round trip" "$QV" "$( f=$(mktemp); printf "PROTECTED_HOST_PKGS='%s'\n" "${QV//\'/}" >"$f"; eval "$(PPC global "$f")"; rm -f "$f"; printf '%s' "${PROTECTED_HOST_PKGS}" | sed "s/a b \"c\"/a 'b' \"c\"/")"
eq "shipped examples parse" "0 0" "$(PPC global "$HERE/../etc/pve-patchpilot.conf.example" >/dev/null; printf '%s ' $?; PPC guest "$HERE/../etc/guests.d/example.conf" >/dev/null; printf '%s' $?)"
eq "every default in common.sh is a known setting" "" "$(sed -n '/^# ---- defaults/,/^# conf_load/p' "$LIB/common.sh" | grep -oE '^[A-Z][A-Z0-9_]*=' | tr -d = |
    python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import ppconf; print(" ".join(k for k in sys.stdin.read().split() if k not in ppconf.GLOBAL))' "$LIB")"
cl() { ( CONF_ERR=x; f=$(mktemp); printf '%s\n' "$1" >"$f"; KEEP_SNAPSHOTS=9; conf_load guest "$f"; r=$?; rm -f "$f"; printf '%s|%s|%s' "$r" "$KEEP_SNAPSHOTS" "${CONF_ERR##*: }" ); }
eq "conf_load ok sets values" "0|3|" "$(cl 'KEEP_SNAPSHOTS=3')"
eq "conf_load error keeps values, sets CONF_ERR" "2|9|unknown setting FOO" "$(cl 'FOO=1')"
eq "broken global config stops every command (rc 78)" "78|1" "$(d=$(mktemp -d); echo 'FSTRIM=maybe' >"$d/pve-patchpilot.conf"
    out=$(PP_CONF_DIR=$d INVOCATION_ID='' bash -c ". '$LIB/common.sh'; echo reached" 2>&1); r=$?; rm -rf "$d"
    printf '%s|%s' "$r" "$(grep -c 'FSTRIM must be 0 or 1' <<<"$out")")"
eq "check-config" "ok|FAIL|rc=2" "$(d=$(mktemp -d); mkdir "$d/guests.d"; echo 'FSTRIM=1' >"$d/pve-patchpilot.conf"; echo 'MODE=off' >"$d/guests.d/101.conf"
    o=$(PPC --check "$d"); r=$?; rm -rf "$d"; printf '%s|%s|rc=%s' "$(sed -n 1p <<<"$o" | cut -c1-4 | tr -d ' ')" "$(sed -n 2p <<<"$o" | cut -c1-4)" "$r")"
DQ=$(f=$(mktemp); { printf 'CHECKS=('; q 'http://{ip}/|"healthy":true'; printf ' '; q 'guest:test $(id) = 0'; printf ' '; q "plain"; printf ')\n'; } >"$f"; PPC guest "$f"; rm -f "$f")
eq "discover's quoting parses" "CHECKS=('http://{ip}/|\"healthy\":true' 'guest:test \$(id) = 0' plain)" "$DQ"

echo "== fingerprint (zero-config health)"
FPS=$(mktemp -d); for c in awk sed cut sort grep cat; do ln -s "$(command -v $c)" "$FPS/$c"; done
cat >"$FPS/ss" <<'S'
#!/bin/sh
cat <<'O'
LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))
LISTEN 0 4096 [::]:22 [::]:* users:(("sshd",pid=1,fd=4))
LISTEN 0 511 127.0.0.1:5432 0.0.0.0:* users:(("postgres",pid=2,fd=5))
LISTEN 0 128 127.0.0.53%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=3,fd=6))
LISTEN 0 4096 *:2283 *:* users:(("docker-proxy",pid=4,fd=7))
LISTEN 0 4096 0.0.0.0:41234 0.0.0.0:* users:(("rpc.statd",pid=5,fd=8))
O
S
cat >"$FPS/systemctl" <<'S'
#!/bin/sh
case "$1" in
  list-units) printf 'ssh.service loaded active running OpenBSD Secure Shell server\ncron.service loaded active running cron\napt-daily.service loaded active running Daily apt\nsystemd-hostnamed.service loaded active running Hostname\ndocker.service loaded active running Docker\nNetworkManager-dispatcher.service loaded active running NM dispatcher\n' ;;
  show) printf 'Id=ssh.service\nUnitFileState=enabled\n\nId=cron.service\nUnitFileState=enabled\n\nId=apt-daily.service\nUnitFileState=static\nTriggeredBy=apt-daily.timer\n\nId=systemd-hostnamed.service\nUnitFileState=static\n\nId=docker.service\nUnitFileState=enabled\nTriggeredBy=docker.socket\n\nId=NetworkManager-dispatcher.service\nUnitFileState=enabled\nBusName=org.freedesktop.nm_dispatcher\n' ;;
esac
S
printf '#!/bin/sh\nprintf "app_server\\napp_db\\n"\n' >"$FPS/docker"
chmod +x "$FPS"/ss "$FPS"/systemctl "$FPS"/docker
mkdir -p "$FPS/sd"
FPOUT=$(cd / && PATH=$FPS FP_SYSTEMD_DIR=$FPS/sd /bin/sh -c "$GUEST_FP_SH" | sort)
eq "guest fingerprint: ports (dedup v4/v6, loopback scope, no ephemeral)" "port 22 sshd any|port 2283 docker-proxy any|port 53 systemd-resolve lo|port 5432 postgres lo" "$(grep '^port' <<<"$FPOUT" | sort -k2,2 | paste -sd'|')"
eq "guest fingerprint: enabled, not timer/socket/D-Bus-started services only" "svc cron.service|svc ssh.service" "$(grep '^svc' <<<"$FPOUT" | paste -sd'|')"
eq "guest fingerprint: running containers" "ctr app_db|ctr app_server" "$(grep '^ctr' <<<"$FPOUT" | paste -sd'|')"
rm "$FPS/ss" "$FPS/systemctl" "$FPS/docker"; rmdir "$FPS/sd"
cat >"$FPS/netstat" <<'S'
#!/bin/sh
printf 'Active Internet connections (only servers)\nProto Recv-Q Send-Q Local Address Foreign Address State PID/Program name\n'
printf 'tcp 0 0 0.0.0.0:22 0.0.0.0:* LISTEN 301/sshd\ntcp 0 0 :::80 :::* LISTEN 302/nginx\ntcp 0 0 127.0.0.1:6379 0.0.0.0:* LISTEN 303/redis-server\n'
S
cat >"$FPS/rc-status" <<'S'
#!/bin/sh
printf 'Runlevel: default\n sshd     [  started  ]\n crond    [  started  ]\n nginx    [  stopped  ]\n'
S
chmod +x "$FPS"/netstat "$FPS"/rc-status
FPOUT=$(cd / && PATH=$FPS /bin/sh -c "$GUEST_FP_SH" | sort)
eq "guest fingerprint: busybox netstat + OpenRC" "port 22 sshd any|port 6379 redis-server lo|port 80 nginx any|svc crond|svc sshd" "$(sort -k1,1 -k2,2 <<<"$FPOUT" | paste -sd'|')"
rm -rf "$FPS"
FB=$(mktemp); FA=$(mktemp)
printf 'port 22 sshd any\nport 8096 webapp any\nport 5432 postgres lo\nsvc ssh.service\nsvc webapp.service\nctr app\nhttp 8096 ok\nhttp 22 none\n' >"$FB"
cp "$FB" "$FA"
eq "fp_diff: unchanged -> rc 0, nothing" "0|" "$(o=$(fp_diff "$FB" "$FA"); echo "$?|$o")"
printf 'port 22 sshd any\nport 5432 postgres lo\nsvc ssh.service\nhttp 22 none\nport 9999 new any\nsvc new.service\n' >"$FA"
eq "fp_diff: lost port, service, container (new things are fine)" "1|port 8096 (webapp) no longer listening;service webapp.service no longer running;container app no longer running" "$(o=$(fp_diff "$FB" "$FA"); echo "$?|$(paste -sd';' <<<"$o")")"
eq "fp_new: what runs now that didn't before" "port 9999 (new)|service new.service" "$(fp_new "$FB" "$FA" | paste -sd'|')"
eq "fp_new: nothing new" "" "$(fp_new "$FB" "$FB")"
printf 'port 22 sshd any\nport 8096 webapp any\nport 5432 postgres lo\nsvc ssh.service\nsvc webapp.service\nctr app\nhttp 8096 5xx\n' >"$FA"
eq "fp_diff: web answered before, 5xx now" "web on port 8096 answered before, now HTTP 5xx" "$(fp_diff "$FB" "$FA")"
sed -i 's/^http 8096 5xx/http 8096 none/' "$FA"
eq "fp_diff: web answered before, no answer now" "web on port 8096 answered before, now no answer" "$(fp_diff "$FB" "$FA")"
printf 'port 22 sshd any\n' >"$FA"
eq "fp_diff: FINGERPRINT_IGNORE patterns" "0|" "$(o=$(FINGERPRINT_IGNORE='port:8096 port:5432 svc:* ctr:ap?' fp_diff "$FB" "$FA"); echo "$?|$o")"
printf 'port 22 sshd any\nport 53 aardvark-dns any\nport 5000 conmon any\nsvc netavark-firewalld-reload.service\nctr reg\n' >"$FB"
printf 'port 22 sshd any\n' >"$FA"
eq "fp_diff: Podman's network helpers are not counted, the container and its port are" \
   "port 5000 (conmon) no longer listening;container reg no longer running" "$(fp_diff "$FB" "$FA" | paste -sd';')"
printf 'ctr 3f2a9c1b77de-infra\nctr alice/81c04be2a9f0-infra\nctr alice/web-app\nctr shop-infra\n' >"$FB"; printf 'ctr 0a1b2c3d4e5f-infra\nctr alice/web-app\n' >"$FA"
eq "fp_diff: a pod's helper container has a new name each time; other containers count" "container shop-infra no longer running" "$(fp_diff "$FB" "$FA")"
printf 'port 22 sshd any\nport 8096 webapp any\nport 5432 postgres lo\nsvc ssh.service\nsvc webapp.service\nctr app\nhttp 8096 ok\nhttp 22 none\n' >"$FB"
eq "fp_summary" "3 ports, 2 services, 1 containers, 2 web" "$(fp_summary "$FB")"
eq "fp_ok_web_ports" "8096" "$(fp_ok_web_ports "$FB")"
rm -f "$FB" "$FA"

finish
