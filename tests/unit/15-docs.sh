#!/bin/bash
# Unit tests: update days, Home Assistant, documentation, style. Run it alone: bash tests/run.sh docs
. "${BASH_SOURCE[0]%/*}/../unit.sh"

echo "== update days (updatedays.sh)"
eq "days: one, a range, a mix, around the weekend, none" "6|12345|126|1567|" "$(for d in Sat Mon-Fri "tue, SAT,Mon" Fri-Mon ""; do ud_norm "$d"; echo; done | paste -sd'|')"
eq "days: their names" "Mon, Tue, Sat|" "$(ud_names 126)|$(ud_names "")"
eq "days: the next one: today, in two days, next week, the year after; every day" \
   "Thu 2026-12-31 03:39|Sat 2027-01-02 03:39|Wed 2027-01-06 03:39|Thu 2026-12-31 03:39|" \
   "$(for d in Thu Sat Wed ""; do ud_next "Thu 2026-12-31 03:39" "$d"; echo; done | paste -sd'|')|$(ud_next "" Sat)"
udc() { python3 -I "$LIB/ppconf.py" "$1" <(printf 'UPDATE_DAYS=%s\n' "$2") 2>&1 | sed 's/.*: //'; }
eq "days: what the config accepts" "UPDATE_DAYS=Sat|UPDATE_DAYS='Mon-Fri, sun'|UPDATE_DAYS=''" "$(udc guest Sat)|$(udc guest '"Mon-Fri, sun"')|$(udc global '""')"
eq "days: what it refuses" "3" "$(for d in Saturday 6 "'Sat;Sun'"; do udc guest "$d"; done | grep -c 'every day), got')"
UD=$(mktemp -d); mkdir "$UD/guests.d"; echo 'UPDATE_DAYS="Sat"' >"$UD/guests.d/102.conf"; printf 'UPDATE_DAYS=Sat\nMODE=notify\n' >"$UD/guests.d/103.conf"
echo 'UPDATE_DAYS=Someday' >"$UD/guests.d/104.conf"; echo 'UPDATE_DAYS=Mon-Sun' >"$UD/guests.d/105.conf"; echo 'UPDATE_DAYS=Sat' >"$UD/guests.d/106.conf"
udf() { ( PP_CONF_DIR=$UD; UPDATE_DAYS=${2:-}; g_label() { echo CT; }; g_name() { echo web; }; g_tags() { [ "$1" != 106 ] || echo patchpilot-exclude; }
          log() { echo "$*" >>"$UD/log"; }; ud_filter "$1" 101 102 103 104 105 106 | paste -sd' ' ); }
eq "days: Thursday: 102 waits; not one that is never changed, one with a config error, or one for every day" "101 103 104 105 106" "$(udf 4)"
eq "days: ...and the log says so" "CT102 web: not today, it is updated on Sat (now: pve-patchpilot guests --guest 102)" "$(cat "$UD/log" 2>/dev/null)"
eq "days: Saturday: all of them" "101 102 103 104 105 106" "$(udf 6)"
eq "days: for all guests, and one that has its own" "103 104 105 106|101 102 103 104 105 106" "$(udf 4 Sun)|$( (echo 'UPDATE_DAYS=Sun' >"$UD/guests.d/102.conf"; udf 7 Sun) )"
eq "days: status shows them, for a running guest" "1|0" \
   "$(printf '102\tCT\tweb\trunning\t\t0\tMon, Sat\n' | status_render "$UD" | grep -c -- '-> updated on: Mon, Sat')|$(printf '102\tCT\tweb\tstopped\t\t0\tSat\n' | status_render "$UD" | grep -c -- 'updated on')"
son() { ( PP_CONF_DIR=$UD; SECOND_CHECK=$1; second_on && echo on || echo off ); }
eq "second check: off by default" "0 off" "$( (. "$LIB/common.sh"; echo "$SECOND_CHECK") 2>/dev/null) $(son 0)"
echo 'SECOND_CHECK=1   # only here' >>"$UD/guests.d/102.conf"
eq "second check: on for one guest, or for all" "on on" "$(son 0) $(rm "$UD/guests.d/102.conf"; son 1)"

echo "== Home Assistant (mqtt.py, mqtt.sh)"
MQ=$(mktemp -d); mkdir -p "$MQ/guests" "$MQ/second/104"
mqg() { printf '{"started": "2026-12-31T03:35:00+0100", "results": [%s]}' "$2" >"$MQ/guests/$1.json"; }
mqg 101 '{"ct": "101", "name": "web", "status": "updated", "pkgs": "12"}'; mqg 102 '{"vm": "102", "name": "db", "status": "failed", "reason": "no space"}'
mqg 103 '{"ct": "103", "name": "off", "status": "excluded"}'; mqg 104 '{"ct": "104", "name": "app", "status": "ok"}'; mqg 105 '{"ct": "105", "name": "deleted", "status": "failed"}'
echo '{"result": "problem", "text": "disk full"}' >"$MQ/second/104/result.json"
NOWM=$(date +%s); mqh() { printf '%s\t%s\t%s\t%s\tk\t%s\t%s\tCT%s x\tCT%s x: %s // more\n' "$1" "$2" "$3" "$4" "$NOWM" "$NOWM" "$3" "$3" "$5"; }
{ mqh aaaaaa major 101 v2 "waits"; mqh bbbbbb major 101 v3 "approved"; mqh cccccc pin 102 v4 "snoozed"; } >"$MQ/held.tsv"
printf '%s\tmajor\t101\tv3\tcli\n' "$NOWM" >"$MQ/approved.tsv"; printf 'cccccc\t%s\t-\n' "$((NOWM + 999))" >"$MQ/snoozed.tsv"
mqs() { python3 -I "$LIB/mqtt.py" show "$MQ" "${2:-pve}" 14 "101 102 103 104"; }
mqv() { mqs | grep -A1 "^pve-patchpilot/pve/$1\$" | tail -n 1 | python3 -I -c "import json, sys; d = json.load(sys.stdin); print($2)"; }
eq "mqtt: problems: a failed guest, one the second check found; not one that is gone" "ON ['VM102 db: failed: no space', 'CT104 app: second check: disk full']" "$(mqv state 'd["problem"], d["problems"]')"
eq "mqtt: what waits: not what is approved or snoozed" "1 ['CT101 x: waits']" "$(mqv state 'd["waiting"], d["waiting_items"]')"
eq "mqtt: a guest" "updated {'last_run': '2026-12-31T03:35:00+01:00', 'packages': '12'}" "$(mqv guest/101 'd["status"], d["attributes"]')"
eq "mqtt: no excluded guest, no host or run that never was" "0|0" "$(mqs | grep -c guest_103)|$(mqs | grep -cE 'last_host_run|last_guest_run|/host/')"
echo '{"finished": "2026-12-27T05:29:41+0100", "results": [{"host": "pve", "status": "ok"}]}' >"$MQ/last-run-host.json"
eq "mqtt: the host" "ok 2026-12-27T05:29:41+01:00" "$(mqv state 'd["host"], d["host_run"]')"
echo "problems after the reboot: no NAS" >"$MQ/host-problem"; eq "mqtt: ...with problems after its reboot" "problem host: problems after the reboot: no NAS" "$(mqv state 'd["host"], d["problems"][0]')"
echo "2026-12-27 rolled back" >"$MQ/host-hold"; eq "mqtt: ...rolled back, on hold" "on hold host: updates on hold: 2026-12-27 rolled back" "$(mqv state 'd["host"], d["problems"][0]')"
eq "mqtt: a node name with a dot is no topic of its own" "homeassistant/binary_sensor/pve_patchpilot_pve_a/problem/config" "$(mqs x pve.a | head -n 1)"
eq "mqtt: the protocol: lengths, login, QoS 1 and retained" "00 7f 8001 ffff03|101600044d51545404c2003c00026964000175000370c3bc|3308000161000762 7b7d" \
   "$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import mqtt
print(*(mqtt._len(n).hex() for n in (0, 127, 128, 65535)), end="|"); print(mqtt.connect_packet("id", "u", "pü").hex(), end="|"); p = mqtt.publish_packet("a", "b{}", 7).hex(); print(p[:16], p[16:])' "$LIB" 2>&1)"
# a stand-in broker: takes the login "u", answers each message, writes the topics to $MQ/got; "e" = an emptied one
cat >"$MQ/broker.py" <<'PY'
import socket, sys
s = socket.create_server(("127.0.0.1", 0)); print(s.getsockname()[1], flush=True)
while True:
    c, _ = s.accept(); f = c.makefile("rb")
    try:
        while (h := f.read(1)):
            n = k = 0
            while True:
                d = f.read(1)[0]; n |= (d & 127) << k; k += 7
                if d < 128: break
            b = f.read(n)
            if h[0] == 0x10: c.sendall(bytes([0x20, 2, 0, 0 if b.endswith(b"\0\x01u\0\x01p") else 4]))
            elif h[0] == 0x33:
                t = int.from_bytes(b[:2], "big")
                with open(sys.argv[1], "a") as o: o.write(("e " if len(b) == t + 4 else "") + b[2:2 + t].decode() + "\n")
                c.sendall(b"\x40\x02" + b[2 + t:4 + t])
            else: break
    except OSError: pass
    c.close()
PY
python3 -I "$MQ/broker.py" "$MQ/got" >"$MQ/port" & MQP=$!
for _ in $(seq 1 50); do [ -s "$MQ/port" ] && break; sleep 0.1; done
mqx() { PP_MQTT_URL=${MQU:-mqtt://127.0.0.1:$(cat "$MQ/port")} PP_MQTT_USER=u PP_MQTT_PASSWORD=${MQPW:-p} python3 -I "$LIB/mqtt.py" "$@" 2>&1; }
eq "mqtt: sent: all of it" "rc0 same" "$(mqx send "$MQ" pve 14 "101 102 103 104"; echo "rc$? $([ "$(cat "$MQ/got")" = "$(mqs | grep -v '^  ')" ] && echo same)")"
: >"$MQ/got"; mqx send "$MQ" pve 14 "101 104"
eq "mqtt: a guest that is gone is taken out" "e homeassistant/sensor/pve_patchpilot_pve/guest_102/config e pve-patchpilot/pve/guest/102" "$(grep '^e ' "$MQ/got" | paste -sd' ')"
: >"$MQ/got"; mqx remove "$MQ"; eq "mqtt: --remove: everything" "0 yes" "$(grep -vc '^e ' "$MQ/got") $([ "$(wc -l <"$MQ/got")" -ge 9 ] && echo yes)"
eq "mqtt: wrong password" "the broker refused the login: wrong user or password rc1" "$(MQPW=x mqx check) $(MQPW=x mqx check >/dev/null; echo "rc$?")"
kill "$MQP"; wait "$MQP" 2>/dev/null
eq "mqtt: no broker there" "1" "$(mqx check | grep -c '^no connection to 127.0.0.1: ')"
eq "mqtt: an address it can't use" "3" "$(for u in 192.0.2.1:1883 mqtt://u:p@192.0.2.1 http://192.0.2.1; do MQU=$u mqx check; done | grep -c '^MQTT_URL must look like')"
mqw() { ( MQTT_URL=$1; DRY_RUN=$2; log() { echo "$*"; }; mqtt_py() { echo "no route"; return 1; }; all_guest_ids() { :; }; mqtt_send; echo "rc$?" ) | paste -sd'|'; }
eq "mqtt: off, a dry run: nothing; no broker: a line in the log" "rc0;rc0;WARN: MQTT: nothing sent to Home Assistant: no route|rc1" "$(mqw "" 0);$(mqw mqtt://x 1);$(mqw mqtt://x 0)"

echo "== documentation: every setting and command is in it"
if [ -r "$HERE/../docs/how-it-works.md" ] && [ -r "$HERE/../README.md" ]; then
    # DOC is the settings reference only: a mention elsewhere in the file doesn't count
    undocumented() { python3 -I -c 'import re, sys; sys.path.insert(0, sys.argv[1]); import ppconf
doc = open(sys.argv[2]).read().split("## Config reference", 1)[1]
print(" ".join(sorted(k for k in {**ppconf.GLOBAL, **ppconf.GUEST_ONLY} if not re.search(r"\b" + k + r"\b", doc))))' "$LIB" "$1"; }
    eq "docs: every setting is in how-it-works.md's config reference" "" "$(undocumented "$HERE/../docs/how-it-works.md")"
    DT=$(mktemp); sed 's/KERNEL_TRIAL/x/g' "$HERE/../docs/how-it-works.md" >"$DT"
    eq "docs: a missing setting is found" "KERNEL_TRIAL" "$(undocumented "$DT")"; rm -f "$DT"
    # commands: the names bin/pve-patchpilot accepts (init is the old name of discover)
    cmds=$(sed -n '/^case \$cmd in/,/^esac/p' "$HERE/../bin/pve-patchpilot" | grep -oE '^    [a-z|-]+' | tr -d ' ' | tr '|' '\n' | grep -vE '^(-.*|init)$' | sort -u)
    miss() { local c; for c in $cmds; do grep -qE "(pve-patchpilot|\|) $c( |\$)" <<<"$1" || echo "$c"; done | paste -sd' '; }
    eq "docs: the command names were found" "yes" "$([ "$(wc -w <<<"$cmds")" -ge 20 ] && echo yes || echo "only: $cmds")"
    eq "docs: every command is in the README" "" "$(miss "$(sed -n '/^## Commands/,/^## Configure/p' "$HERE/../README.md")")"
    eq "docs: every command is in the built-in help" "" "$(miss "$(sed -n '2,/^[^#]/p' "$HERE/../bin/pve-patchpilot")")"
fi

echo "== how the scripts are written"
eq "no pipe into grep -q on the host: finds (see common.sh)" "" \
   "$(grep -nE '[^|]\| *grep -[a-zA-Z]*q' "$LIB"/*.sh | grep -vE 'docker --version|rc-status|apt-mark hold|\^W: Failed to fetch' | sed 's|.*/||')"
eq "no <FILE 2>/dev/null: a missing file is still reported; 2>/dev/null <FILE" "" "$(grep -nE '<"?\$[^ |]+"? 2>/dev/null' "$LIB"/*.sh | sed 's|.*/||')"

finish
