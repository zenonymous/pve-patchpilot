#!/bin/bash
# Unit tests: what waits for you: held, approve, snooze, tap-to-approve. Run it alone: bash tests/run.sh held
. "${BASH_SOURCE[0]%/*}/../unit.sh"

echo "== held items, approve, snooze, tap-to-approve (held.py, held.sh, listen.py)"
eq "pinplan: an approved version beyond the policy is taken (here its notes still need a look)" \
   "notes v3.4.2|beyond v3.4.2 major|notes v3.0.0" \
   "$(plan immich-releases.json --current v2.9.0 --allow v3.4.2 | cut -d' ' -f1-2)|$(plan immich-releases.json --current v2.9.0 --allow v3.0.0 | sed 's/ v3.0.0(.*//')"
eq "pinplan: several acks/allows -> the highest counts; junk ignored" "bump v5.0.3|bump v5.0.3|beyond v5.0.3 major|bump v4.2.0" \
   "$(plan releases-synthetic.json --current v5.0.1 --min-age 0 --ack 'v5.0.1 v5.0.2')|$(plan releases-synthetic.json --current v4.1.5 --min-age 0 --allow v5.0.3 --ack v5.0.2)|$(plan releases-synthetic.json --current v4.1.5 --min-age 0 --allow junk)"
HD=$(mktemp -d); HN=1765000000
printf '%s\n' "aaaaaa	pkgmajor	101	jellyfin*=12	k1	1764000000	1764900000	CT101 a	old item, guest rolled back tonight" \
  "bbbbbb	preflight	102	tok1	k2	1764000000	1764900000	CT102 b	resolved on 102" \
  "cccccc	pin-notes	102	X=v2.0.0	k3	1764100000	1764900000	CT102 b	still held on 102 // second line" \
  "dddddd	helper-review	103	pro123	k4	1764000000	1764900000	CT103 c	103 not in tonight's run" \
  "eeeeee	helper-major	104	3.0.0	k5	1758000000	1758000000	CT104 d	stale" >"$HD/held.tsv"
printf '%s\n' "cccccc	pin-notes	102	X=v2.0.0	k3	CT102 b	still held on 102 // second line" "ffffff	rehearsal	101	12	k6	CT101 a	new on 101" \
  "999999	quarantine	-	openssl=3.5.4	k7	all guests	(from the quarantine file)" >"$HD/run"
printf '%s\n' 'ct=101 name=a status=rolled-back' 'ct=102 name=b status=updated pkgs=3' 'ct=103 name=c status=skipped reason=template' >"$HD/results"
python3 -I "$LIB/held.py" merge "$HD/held.tsv" "$HD/run" "$HD/results" "$HN"
eq "held merge: a rolled-back or skipped guest keeps its items, an updated one only tonight's, others kept, stale go; first seen kept" \
   "aaaaaa 101|ffffff 101 1765000000|cccccc 102 1764100000|dddddd 103" \
   "$(awk -F'\t' '{print $1, $3 ($1 ~ /^(cccccc|ffffff)$/ ? " " $6 : "")}' "$HD/held.tsv" | paste -sd'|')"
printf '1764990000\thelper-review\t103\tpro123\tcli\n' >"$HD/approved.tsv"; printf 'aaaaaa\t%s\t-\n' $((HN + 86400)) >"$HD/snoozed.tsv"
printf 'apt\topenssl\t3.5.4\t%s\tCT102 b\thealth: x\n' $((HN - 86400)) >"$HD/q.tsv"; echo 'rolled back: boot check failed' >"$HD/host-hold"
QID=$(held_id quarantine - openssl=3.5.4)
HL=$(python3 -I "$LIB/held.py" list "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN")
eq "held list: per guest, approved marked, snoozed counted, quarantine + host hold from their own state" \
   "ffffff cccccc dddddd $QID host|1|(1 snoozed;|13 day(s) left|still held on 102" \
   "$(grep -oE '^  ([0-9a-f]{6}|host) ' <<<"$HL" | tr -d ' ' | paste -sd' ')|$(grep -c '^  dddddd .*\[approved: goes ahead with the next run\]' <<<"$HL")|$(grep -o '(1 snoozed;' <<<"$HL")|$(grep -o '13 day(s) left' <<<"$HL")|$(grep -o 'still held on 102.*' <<<"$HL")"
eq "held list --all shows the snoozed one" "1" "$(python3 -I "$LIB/held.py" list "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN" all | grep -c '^  aaaaaa .*snoozed until')"
eq "held get: an item, a quarantined version, the host hold; unknown -> rc 1" "pin-notes X=v2.0.0|quarantine openssl=3.5.4|host-hold -|rc=1" \
   "$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" cccccc "$HN" | cut -f2,4 | tr '\t' ' ')|$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$QID" "$HN" | cut -f2,4 | tr '\t' ' ')|$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" host "$HN" | cut -f2,4 | tr '\t' ' ')|$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" 123456 "$HN" >/dev/null; echo "rc=$?")"
eq "held brief (weekly digest): all that waits, approved/snoozed left out, guest named once" \
   "ffffff CT101 a new on 101|cccccc CT102 b still held on 102|$QID all guests openssl 3.5.4|host host host updates on hold" \
   "$(python3 -I "$LIB/held.py" brief "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN" | awk -F'\t' '{t = $3; sub(/ [(].*/, "", t); print $1, $2, t}' | sed 's/: rolled back.*//' | paste -sd'|')"
eq "held waiting: button kinds only, not approved, not snoozed" "ffffff cccccc" \
   "$(python3 -I "$LIB/held.py" waiting "$HD/held.tsv" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN" "$HELD_BUTTON_KINDS" | cut -f1 | paste -sd' ')"
rm -rf "$HD"
HID=$(held_id pkgmajor 107 'jellyfin*=12')
HO=$( RUN_DIR=$(mktemp -d); PP_STATE_DIR=$RUN_DIR; GL=CT; name=zeta; log() { :; }; notify_due() { return 0; }
      hold pkgmajor 107 'jellyfin*=12' pkgmajor:107:Jellyfin:12.4 "CT107 zeta: jellyfin 12.4 is a new major"$'\n'"details"
      printf '%s|%s|%s\n' "$(cut -f1-4,6,7 "$RUN_DIR/held" | tr '\t' ' ')" "$(grep -c "^Approve: pve-patchpilot approve $HID (no reminders for a week: pve-patchpilot snooze $HID)" "$RUN_DIR/notices")" "$(cat "$RUN_DIR/held-new")"
      printf '%s\t%s\t-\n' "$HID" $(( $(date +%s) + 3600 )) >"$RUN_DIR/snoozed.tsv"; : >"$RUN_DIR/notices"
      hold pkgmajor 107 'jellyfin*=12' k "again"; printf 'held=%s notices=%s new=%s' "$(grep -c . "$RUN_DIR/held")" "$(grep -c . "$RUN_DIR/notices")" "$(grep -c . "$RUN_DIR/held-new")"
      rm -rf "$RUN_DIR" )
eq "hold: listed with its ID, notice says how to approve, new ones queued for a request; snoozed: listed, not notified" \
   "$HID pkgmajor 107 jellyfin*=12 CT107 zeta CT107 zeta: jellyfin 12.4 is a new major // details|1|$HID
held=2 notices=0 new=1" "$HO"
AP=$( PP_STATE_DIR=$(mktemp -d); log() { :; }; notify() { echo "NOTIFY $1|$2"; }; QUARANTINE_DAYS=14; q_file() { echo "$PP_STATE_DIR/q.tsv"; }
      printf '%s\tpkgmajor\t107\tjellyfin*=12\tk\t1\t1\tCT107 zeta\tjellyfin 12.4 is a new major // details\n' "$HID" >"$PP_STATE_DIR/held.tsv"
      printf 'apt\topenssl\t3.5.4\t%s\tCT102 b\tx\n' "$(date +%s)" >"$PP_STATE_DIR/q.tsv"
      cmd_approve "$HID"; echo "rc=$?"; approved pkgmajor 107; is_approved pkgmajor 107 'jellyfin*=12' && echo approved-yes
      cmd_approve "$HID" | head -n 1; cmd_approve 000000; echo "rc=$?"
      cmd_approve "$HID" --via phone | tail -n 1
      ( cmd_approve "$(held_id quarantine - openssl=3.5.4)" --via phone >/dev/null 2>&1 ); echo "quarantine by phone rc=$? left=$(grep -c . "$PP_STATE_DIR/q.tsv")"
      cmd_snooze "$HID" 3 | cut -d: -f1; snoozed "$HID" && echo snoozed-yes
      ( cmd_snooze "$HID" 100 >/dev/null 2>&1 ); echo "snooze 100 rc=$?"
      approval_drop pkgmajor 107; echo "after drop: $(approved pkgmajor 107 | grep -c .)"
      rm -rf "$PP_STATE_DIR" )
eq "approve: recorded once, counts like the setting; unknown ID rc 1; by phone confirmed; quarantine not by phone; snooze" \
   "approved: CT107 zeta: jellyfin 12.4 is a new major
It goes ahead with the next run (now: pve-patchpilot guests --guest 107).
rc=0
jellyfin*=12
approved-yes
already approved: CT107 zeta: jellyfin 12.4 is a new major
nothing waits under 000000 (pve-patchpilot held lists what does)
rc=1
NOTIFY Approved: CT107 zeta|low
quarantine by phone rc=1 left=1
no reminders about CT107 zeta until $(date -d '+3 days' '+%a %d %b')
snoozed-yes
snooze 100 rc=1
after drop: 0" "$AP"
LS=$( export PP_STATE_DIR; PP_STATE_DIR=$(mktemp -d)
      c=$(python3 -I "$LIB/listen.py" sign approve abc123 1)
      python3 -I "$LIB/listen.py" check "$c"; python3 -I "$LIB/listen.py" check "$c"
      python3 -I "$LIB/listen.py" check "${c/abc123/abc124}"
      python3 -I "$LIB/listen.py" check "$(python3 -I "$LIB/listen.py" sign snooze abc123 -1)"
      python3 -I "$LIB/listen.py" check "pp1 approve abc123"; python3 -I "$LIB/listen.py" check "pp1 rm abc123 1 2 3"
      python3 -I "$LIB/listen.py" sign approve host 1 2>&1 | head -n 1
      stat -c '%a' "$PP_STATE_DIR/command.key"; rm -rf "$PP_STATE_DIR" )
eq "commands: signed ones work once; tampered, expired, malformed refused; no command for the host hold; key 0600" \
   "approve abc123
already used
bad signature
expired
not a pve-patchpilot command
malformed command
listen.py: bad action or id
600" "$LS"
LL=$( d=$(mktemp -d); export PP_STATE_DIR=$d
      good=$(python3 -I "$LIB/listen.py" sign approve abc123 1); snz=$(python3 -I "$LIB/listen.py" sign snooze def456 1)
      printf '#!/bin/sh\necho "$@" >>%s/ran\necho done\n' "$d" >"$d/pp"; chmod +x "$d/pp"
      python3 -I -c 'import http.server, json, sys
d, good, snz = sys.argv[1:4]
msgs = [{"id": "k1", "event": "keepalive"}, {"id": "m1", "event": "message", "message": good},
        {"id": "m2", "event": "message", "message": "hello"}, {"id": "m3", "event": "message", "message": good},
        {"id": "m4", "event": "message", "message": snz}]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(d + "/req", "a").write(self.path + " " + str(self.headers.get("Authorization")) + "\n")
        self.send_response(200); self.end_headers()
        for m in msgs: self.wfile.write((json.dumps(m) + "\n").encode())
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H); open(d + "/port", "w").write(str(s.server_address[1])); s.serve_forever()' "$d" "$good" "$snz" &
      sp=$!; for _ in $(seq 1 50); do [ -s "$d/port" ] && break; sleep 0.1; done
      PP_NTFY_BASE=http://127.0.0.1:$(cat "$d/port") PP_CMD_TOPIC=pp-cmd PP_NTFY_TOKEN=tk_test PP_BIN=$d/pp timeout 5 python3 -I "$LIB/listen.py" listen >"$d/out" 2>&1
      kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
      printf '%s|%s|%s|%s|%s|%s\n' "$(sort "$d/ran" | paste -sd,)" "$(head -n 1 "$d/req")" "$(sed -n 2p "$d/req" | cut -d' ' -f1)" "$(cat "$d/listen-last")" \
          "$(grep -c 'not a pve-patchpilot command' "$d/out" | sed 's/^[1-9][0-9]*$/yes/')" "$(grep -c 'already used' "$d/out" | sed 's/^[1-9][0-9]*$/yes/')"
      rm -rf "$d" )
eq "listener: follows the topic (token, since), runs each valid command once, ignores the rest" \
   "approve abc123 --via phone,snooze def456 7 --via phone|/pp-cmd/json?since=all Bearer tk_test|/pp-cmd/json?since=m4|m4|yes|yes" "$LL"
AR=$( export PP_STATE_DIR; PP_STATE_DIR=$(mktemp -d); log() { echo "LOG $*"; }
      NTFY_URL=http://ntfy.test/updates NTFY_TOKEN=tk_pub NTFY_COMMAND_TOPIC=pp-cmd NTFY_BUTTON_TOKEN=tk_btn NOTIFY_BACKENDS=ntfy DRY_RUN=0
      curl() { cat >"$PP_STATE_DIR/json"; echo "$*" >"$PP_STATE_DIR/args"; }
      approval_request abc123 "CT107 zeta" "jellyfin 12.4 is a new major // read the notes"
      python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); a=d["actions"]
print(d["topic"], "|", d["title"], "|", d["priority"], "|", d["message"].splitlines()[1])
print(len(a), a[0]["label"], a[0]["url"], a[0]["method"], a[0]["headers"]["Authorization"], " ".join(a[0]["body"].split()[:3]), a[0]["clear"], "|", a[1]["label"], a[1]["body"].split()[1])' "$PP_STATE_DIR/json"
      grep -o ' http://ntfy.test/$' "$PP_STATE_DIR/args"; grep -c 'tk_pub' "$PP_STATE_DIR/args"
      python3 -I "$LIB/listen.py" check "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["actions"][0]["body"])' "$PP_STATE_DIR/json")"
      rm -rf "$PP_STATE_DIR" )
eq "approval request: JSON publish, Approve + Snooze buttons with the button token and a signed command each" \
   "updates | Waiting for you: CT107 zeta | 2 | read the notes
2 Approve http://ntfy.test/pp-cmd POST Bearer tk_btn pp1 approve abc123 True | Snooze 7 days snooze
 http://ntfy.test/
1
approve abc123" "$AR"
RQ=$( export PP_STATE_DIR; PP_STATE_DIR=$(mktemp -d); log() { :; }; DRY_RUN=0
      NTFY_URL=http://ntfy.test/t NTFY_COMMAND_TOPIC=c NTFY_BUTTON_TOKEN=b NOTIFY_BACKENDS=ntfy
      approval_request() { echo "REQ $1 $2"; }
      printf '%s\n' "a00001	pkgmajor	1	v	k	1	1	CT1 a	t1" "a00002	preflight	2	v	k	1	1	CT2 b	t2" \
        "a00003	helper-review	3	v	k	1	1	CT3 c	t3" >"$PP_STATE_DIR/held.tsv"
      printf '1\tpreflight\t2\tv\tcli\n' >"$PP_STATE_DIR/approved.tsv"
      approval_requests; echo a00003 >"$PP_STATE_DIR/new"; approval_requests "$PP_STATE_DIR/new"
      NTFY_BUTTON_TOKEN=""; approval_requests; DRY_RUN=1 NTFY_BUTTON_TOKEN=b; approval_requests
      rm -rf "$PP_STATE_DIR" )
eq "approval requests: for what waits (not approved), only the new ones after a run; none without buttons or in a dry run" \
   "REQ a00001 CT1 a|REQ a00003 CT3 c|REQ a00003 CT3 c" "$(paste -sd'|' <<<"$RQ")"
eq "config: NTFY_COMMAND_TOPIC / NTFY_BUTTON_TOKEN" "NTFY_COMMAND_TOPIC=pp-cmd-x|NTFY_BUTTON_TOKEN=tk_x" \
   "$(cf global 'NTFY_COMMAND_TOPIC=pp-cmd-x')|$(cf global 'NTFY_BUTTON_TOKEN=tk_x')"

finish
