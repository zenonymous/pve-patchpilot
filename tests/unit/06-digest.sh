#!/bin/bash
# Unit tests: digest, outbox, a run that dies half-way. Run it alone: bash tests/run.sh digest
. "${BASH_SOURCE[0]%/*}/../unit.sh"

echo "== notifications: weekly digest, urgent notices, attachments, outbox (digest.py/.sh, common.sh)"
DG=$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06)
eq "digest: title counts updated guests, problems, what waits" "pve weekly: 4 guest(s) updated, 1 problem(s), 1 waiting for you" "$(head -n 1 <<<"$DG")"
eq "digest: sections present, app moves named, empty package count left out" \
   "Problems|Waiting for you|Updated|Restarted|Open security advisories|End of life|Host|Notices|- CT105 delta: helper: 2.5.12 -> 2.5.13" \
   "$(grep -oE '^(Problems|Waiting for you|Updated|Restarted|Open security advisories|End of life|Host|Notices)' <<<"$DG" | paste -sd'|')|$(grep 'CT105' <<<"$DG")"
eq "digest: CVEs fixed this week counted" "1" "$(grep -c 'fixing 9 CVE(s)' <<<"$DG")"
DB=$(mktemp); printf '3f4d9f\tCT107 zeta\tjellyfin 10.11.6 -> 12.4 is a new major version\nhost\thost\thost updates on hold: x\n' >"$DB"
DGH=$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06 "$DB"); : >"$DB"
eq "digest + held list: waiting items with their ID, counted in the title; an empty list -> nothing waits" \
   "pve weekly: 4 guest(s) updated, 1 problem(s), 2 waiting for you|- CT107 zeta: jellyfin 10.11.6 -> 12.4 is a new major version [3f4d9f]|- host: host updates on hold: x [host]|pve weekly: 4 guest(s) updated, 1 problem(s)|0" \
   "$(head -n 1 <<<"$DGH")|$(grep '\[3f4d9f\]$' <<<"$DGH")|$(grep '^- host:' <<<"$DGH")|$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06 "$DB" | head -n 1)|$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06 "$DB" | grep -c 'Waiting for you')"
rm -f "$DB"
DS=$( DIGEST_LOG=$(mktemp); PP_STATE_DIR=$(mktemp -d); DRY_RUN=0; log() { :; }; notify() { printf 'SENT %s|%s\n' "$1" "$2"; }
      printf 'ct=1 name=a status=updated pkgs=2\n' >"$PP_STATE_DIR/r"; printf 'k1\tsome notice\n' >"$PP_STATE_DIR/n"
      digest_record "$PP_STATE_DIR/r" "$PP_STATE_DIR/n"; printf '%s|' "$(cut -f2,3 "$DIGEST_LOG" | tr '\t' ' ' | paste -sd,)"
      DIGEST_DAY=$(LC_ALL=C date +%a); digest_send_if_due; digest_send_if_due
      printf 'archived=%s last=%s left=%s\n' "$(find "$PP_STATE_DIR/digest-archive" -mindepth 1 -maxdepth 1 | grep -c .)" "$([ -s "$PP_STATE_DIR/digest-last" ] && echo yes)" "$([ -e "$DIGEST_LOG" ] && echo 1 || echo 0)"
      rm -rf "$PP_STATE_DIR" )
eq "digest: record, send on DIGEST_DAY once (not twice the same day), archive, new period" \
   "result -,notice k1|SENT pve weekly: 1 guest(s) updated|default
archived=1 last=yes left=0" "$DS"
eq "digest style: a normal message waits for the digest, an important one goes out" "SENT b high" \
   "$( (DIGEST_LOG=$(mktemp); NOTIFY_STYLE=digest PRODUCT=pve DRY_RUN=0; notify() { echo "SENT $1 $2"; }; notify_or_digest a default x y; notify_or_digest b high x y; rm -f "$DIGEST_LOG") )"
eq "digest style on a Backup Server or Mail Gateway host: sent at once (no guest run that would send the digest)" "SENT a default|SENT a default|0" \
   "$( (DIGEST_LOG=$(mktemp); NOTIFY_STYLE=digest DRY_RUN=0; notify() { echo "SENT $1 $2"; }; for PRODUCT in pbs pmg; do notify_or_digest a default x y; done; grep -c . "$DIGEST_LOG"; rm -f "$DIGEST_LOG") | paste -sd'|')"
eq "digest: not due on another day" "1" "$( DIGEST_DAY=Xyz; digest_due; echo $?)"
NU=$( RUN_DIR=$(mktemp -d); notify_due() { return 0; }; log() { :; }; notice k1 "plain"; notice k2 "now!" urgent
      printf '%s|%s|%s' "$(grep -c . "$RUN_DIR/notices")" "$(cat "$RUN_DIR/urgent")" "$(cut -f1 "$RUN_DIR/notices.kv" | paste -sd,)"; rm -rf "$RUN_DIR" )
eq "notice: urgent ones also listed apart, keys kept for the digest" "2|- now!|k1,k2" "$NU"
FD=$( PP_STATE_DIR=$(mktemp -d); ev=$PP_STATE_DIR/evidence/102-20261205-023100; mkdir -p "$ev"
      printf 'CT102 beta -- update failed at 2026-12-05T02:31:00+01:00\nreason: health: lost: port 2283\n' >"$ev/summary.txt"
      printf 'app.service loaded failed failed App\n\n* app.service - App\n   Active: failed\n\n--- journal (warnings and worse, this boot, last 300 lines)\nDec 05 app[1]: db connect failed password=hunter2\n' >"$ev/guest.txt"
      printf -- '-libssl3 3.0.15-1\n+libssl3 3.0.16-1\n' >"$ev/packages.diff"
      printf 'Setting up libssl3 ...\ncurl -H "Authorization: Bearer abcdefghijklmnop" x\n' >"$ev/update.log"
      printf 'ct=102 name=beta status=rolled-back reason="x" evidence=%s failstate=y\nct=103 name=dns status=updated pkgs=1\n' "$ev" >"$PP_STATE_DIR/r"
      failure_details "$PP_STATE_DIR/r" "$PP_STATE_DIR/d"; echo "rc=$?"
      grep -E '^(====|reason:|--- |everything:)' "$PP_STATE_DIR/d" | sed "s#$PP_STATE_DIR#S#; s/ on .*$/ on HOST/"
      echo "secrets=$(grep -c 'hunter2\|abcdefghijklmnop' "$PP_STATE_DIR/d") unit=$(grep -c 'Active: failed' "$PP_STATE_DIR/d") journal=$(grep -c 'db connect failed password=<masked' "$PP_STATE_DIR/d")"
      failure_details /dev/null "$PP_STATE_DIR/e"; echo "none: rc=$?"
      rm -rf "$PP_STATE_DIR" )
eq "failure details: summary, failed units, journal, packages, update output; secrets masked; nothing -> rc 1" \
"rc=0
==== CT102 beta -- update failed at 2026-12-05T02:31:00+01:00
reason: health: lost: port 2283
--- failed units
--- journal, warnings and worse (end)
--- packages the update changed (- before, + after)
--- update output (end)
everything: S/evidence/102-20261205-023100 on HOST
secrets=0 unit=1 journal=1
none: rc=1" "$FD"
RN() { # STYLE AWAY SEL PRIO URGENT(0|1) -> what run_notify sends / collects
    ( RUN_DIR=$(mktemp -d); PP_STATE_DIR=$RUN_DIR; DIGEST_LOG=$RUN_DIR/dl; DIGEST_DAY=Xyz; DRY_RUN=0; NOTIFY_ON_NOOP=0
      NOTIFY_STYLE=$1 AWAY=$2 SEL_GUEST=$3; log() { :; }
      notify() { printf 'SENT %s|%s|%s|%s\n' "$1" "$2" "$(head -n 2 <<<"$4" | paste -sd'/')" "${5:+att}"; }
      away_record() { echo "AWAY $1"; }
      printf 'ct=1 name=a status=updated pkgs=2\n' >"$RUN_DIR/results"; printf -- '- n1\n' >"$RUN_DIR/notices"; printf 'k1\tn1\n' >"$RUN_DIR/notices.kv"
      [ "$5" = 1 ] && printf -- '- KEV fix\n' >"$RUN_DIR/urgent"
      run_notify "pve nightly: 1 updated" "$4" package "CT1 a: updated" "$([ "$4" = high ] && echo "$RUN_DIR/results")"
      [ -s "$DIGEST_LOG" ] && echo "DIGEST $(cut -f2 "$DIGEST_LOG" | paste -sd,)"; rm -rf "$RUN_DIR" ) | paste -sd' ' ; }
eq "run_notify: nightly -> the summary now"               "SENT pve nightly: 1 updated|default|CT1 a: updated|"  "$(RN nightly 0 "" default 0)"
eq "run_notify: nightly, nothing done, no NOOP -> silent" ""                                                     "$(RN nightly 0 "" low 0)"
eq "run_notify: digest -> nothing now, collected"         "DIGEST result,notice"                                 "$(RN digest 0 "" default 0)"
eq "run_notify: digest + urgent -> now, urgent first"     "SENT pve nightly: 1 updated (urgent notice)|high|Urgent:/- KEV fix| DIGEST result,notice" "$(RN digest 0 "" default 1)"
eq "run_notify: digest + problem -> now, with details"    "SENT pve nightly: 1 updated|high|CT1 a: updated|att DIGEST result,notice" "$(RN digest 0 "" high 0)"
eq "run_notify: digest, one guest by hand -> now"         "SENT pve nightly: 1 updated|default|CT1 a: updated|"  "$(RN digest 0 102 default 0)"
eq "run_notify: away + urgent -> now"                     "AWAY result AWAY notice SENT [away] pve nightly: 1 updated (urgent notice)|high|Urgent:/- KEV fix|" "$(RN nightly 1 "" default 1)"
eq "run_notify: away -> collected only"                   "AWAY result AWAY notice"                              "$(RN nightly 1 "" default 0)"
# ntfy with an attachment, a server refusing attachments, delivery failure -> outbox
NT() { # mode(ok|noattach|down) -> calls
    ( C=$(mktemp); NTFY_URL=http://ntfy.test/t; NTFY_TOKEN=""; NOTIFY_ATTACH=1; log() { echo "LOG $*" >>"$C"; }
      curl() { local a="$*"; case $MODE in ok) ;; noattach) [[ $a == *" -T "* ]] && { echo "CURL-T-FAIL" >>"$C"; return 22; } ;; down) echo "CURL-FAIL" >>"$C"; return 7 ;; esac
               [[ $a == *" -T "* ]] && echo "UPLOAD ${a##*\?}" >>"$C" || { cat >/dev/null; echo "PLAIN" >>"$C"; }; return 0; }   # (read the body, as curl does: else printf may get SIGPIPE)
      MODE=$1; f=$(mktemp); echo evidence >"$f"
      notify_ntfy "Title" high warning "line1
line2" "$f"; echo "rc=$?" >>"$C"; cat "$C"; rm -f "$C" "$f" ) }
eq "ntfy: attachment uploaded, message with newlines in the query" "UPLOAD title=Title&priority=high&tags=warning&message=line1%0Aline2&filename=details.txt|rc=0" "$(NT ok | paste -sd'|')"
eq "ntfy: attachment refused -> plain message" "CURL-T-FAIL|LOG WARN: ntfy did not take the attachment (base-url and attachment-cache-dir set in its server.yml?); sending the message without it|PLAIN|rc=0" "$(NT noattach | paste -sd'|')"
eq "ntfy: server down -> rc 1" "rc=1" "$(NT down | grep rc=)"
OB=$( PP_STATE_DIR=$(mktemp -d); OUTBOX=$PP_STATE_DIR/outbox; DRY_RUN=0; NTFY_URL=http://ntfy.test/t; NOTIFY_BACKENDS=ntfy; NTFY_MAX_BYTES=4000
      log() { :; }; UP=0; curl() { [ "$UP" = 1 ] && { echo "SENT ${*}" | grep -o 'Title: [^-]*' >>"$PP_STATE_DIR/sent"; return 0; }; return 7; }
      notify "Night summary" default package "body"; printf 'spooled=%s ' "$(outbox_count)"
      outbox_flush; printf 'still=%s ' "$(outbox_count)"
      NOTIFY_FALLBACK_URL=http://fallback.test/x; NOTIFY_FALLBACK_HOURS=1; touch -d '-2 hours' "$OUTBOX"/*.json
      curl() { [[ $* == *fallback.test* ]] && { echo "FALLBACK" >>"$PP_STATE_DIR/sent"; return 0; }; return 7; }
      outbox_flush; outbox_flush; printf 'fallbacks=%s ' "$(grep -c FALLBACK "$PP_STATE_DIR/sent")"
      UP=1; curl() { echo "$*" | grep -o 'Title: [^)]*)' >>"$PP_STATE_DIR/sent"; return 0; }
      outbox_flush; printf 'left=%s marker=%s|%s' "$(outbox_count)" "$(find "$OUTBOX" -maxdepth 1 -name '*fallback*' | grep -c .)" "$(tail -n 1 "$PP_STATE_DIR/sent" | sed 's/[0-9][0-9]\.[0-9][0-9] [0-9][0-9]:[0-9][0-9]/DATE/')"
      rm -rf "$PP_STATE_DIR" )
eq "outbox: kept when ntfy is down, one fallback alert after NOTIFY_FALLBACK_HOURS, resent marked delayed, marker cleared" \
   "spooled=1 still=1 fallbacks=1 left=0 marker=0|Title: Night summary (delayed from DATE)" "$OB"
eq "config: NOTIFY_STYLE / DIGEST_DAY / NOTIFY_FALLBACK_URL" "NOTIFY_STYLE=digest|DIGEST_DAY=Sun|L1: DIGEST_DAY must be one of Mon|Tue|Wed|Thu|Fri|Sat|Sun, got 'sunday'" \
   "$(cf global 'NOTIFY_STYLE=digest')|$(cf global 'DIGEST_DAY=Sun')|$(cf global 'DIGEST_DAY=sunday')"

echo "== a guest's part of the run that dies half-way (guest_run)"
gr_t() { # what process_guest does -> the result lines and what else happened
    ( RUN_DIR=$(mktemp -d); DO=$1; UNIT_PREFIX=pve-patchpilot; log() { :; }; result() { echo "$*" | tee -a "$RUN_DIR/results"; }; g_label() { echo CT; }; g_name() { echo beta; }; g_shutdown() { echo "shutdown $1"; }
      process_guest() { eval "$DO"; }; guest_run 102 2>/dev/null; rm -rf "$RUN_DIR" )
}
GR='ct=102 name=beta status=failed reason="pve-patchpilot itself broke off in the middle of this guest and checked nothing after that. The journal says where (journalctl -u pve-patchpilot-guests): please report it'
eq "a guest with a result: nothing added"             "ct=102 name=beta status=ok"  "$(gr_t 'result ct=102 name=beta status=ok')"
eq "a failed guest with a result: nothing added"      "ct=102 name=beta status=failed" "$(gr_t 'result ct=102 name=beta status=failed; return 1')"
eq "died before the snapshot: in the report"          "$GR\""  "$(gr_t ': "$NOT_SET_ANYWHERE"; result ct=102 status=ok')"
eq "died after it: in the report, with the way back"  "$GR. Back to before the update: pve-patchpilot rollback 102 s1\" snap=s1" "$(gr_t 'echo s1 >"$RUN_DIR/snap.102"; exit 3')"
eq "killed after it had started a stopped guest: shut down again" "shutdown 102|$GR. Back to before the update: pve-patchpilot rollback 102 s1\" snap=s1" \
   "$(gr_t 'echo s1 >"$RUN_DIR/snap.102"; : >"$RUN_DIR/started.102"; kill -9 $BASHPID' | paste -sd'|')"
eq "another guest's result does not count for this one" "ct=1024 name=x status=ok|$GR\"" "$(gr_t 'result ct=1024 name=x status=ok; exit 1' | paste -sd'|')"
eq "the run uses it for every guest" "1" "$(sed -n '/^main()/,/^}/p' "$LIB/guests.sh" | grep -c '^        guest_run "$id"$')"

finish
