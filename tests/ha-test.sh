#!/bin/bash
# ha-test.sh [TAG] -- mqtt.py against a real Mosquitto broker and a real Home Assistant (TAG, default stable). For CI: needs
# Docker and network. Makes and removes two containers and a network; touches nothing else.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
command -v docker >/dev/null || { echo "needs docker" >&2; exit 1; }
N=pp-ha-test-$$ F=0 P=0 W=$(mktemp -d)
trap 'docker rm -f "$N-ha" "$N-mq" >/dev/null 2>&1; docker network rm "$N" >/dev/null 2>&1; rm -rf "$W"' EXIT
ok() { if [ "$2" = "$3" ]; then P=$((P + 1)); echo "  ok   $1"; else F=$((F + 1)); echo "  FAIL $1: expected '$2', got '$3'"; fi; }
port() { docker port "$1" "$2" | head -n 1 | sed 's/.*://'; }

# the broker: a login, and TLS with a CA of its own
mkdir "$W/mq"; docker network create "$N" >/dev/null || exit 1
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=pp test CA" -keyout "$W/ca.key" -out "$W/mq/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" -keyout "$W/mq/srv.key" -out "$W/srv.csr" 2>/dev/null
printf 'subjectAltName=DNS:localhost\n' >"$W/ext"
openssl x509 -req -days 2 -in "$W/srv.csr" -CA "$W/mq/ca.crt" -CAkey "$W/ca.key" -CAcreateserial -extfile "$W/ext" -out "$W/mq/srv.crt" 2>/dev/null
printf 'listener 1883\nlistener 8883\ncertfile /mq/srv.crt\nkeyfile /mq/srv.key\nallow_anonymous false\npassword_file /tmp/pw\n' >"$W/mq/mosquitto.conf"
chmod -R a+rX "$W" "$W/mq"; chmod a+r "$W/mq/srv.key"
PW='Pp test $1 x"y'
docker run -d --name "$N-mq" --network "$N" -p 127.0.0.1::1883 -p 127.0.0.1::8883 -v "$W/mq:/mq:ro" -e PW="$PW" --user 1883 eclipse-mosquitto:2 \
    sh -c 'mosquitto_passwd -b -c /tmp/pw patchpilot "$PW" && exec mosquitto -c /mq/mosquitto.conf' >/dev/null || exit 1
for _ in $(seq 1 30); do docker logs "$N-mq" 2>&1 | grep -q running && break; sleep 1; done
export PP_MQTT_USER=patchpilot PP_MQTT_PASSWORD=$PW PP_MQTT_CA="" PP_MQTT_URL
PP_MQTT_URL="mqtt://127.0.0.1:$(port "$N-mq" 1883)"; TLS="mqtts://localhost:$(port "$N-mq" 8883)"
M() { python3 -I lib/pve-patchpilot/mqtt.py "$@" 2>&1; }

ok "login"                                  "|0" "$(M check)|$(M check >/dev/null; echo $?)"
ok "wrong password: said so"                "1" "$(PP_MQTT_PASSWORD=wrong M check | grep -c 'the broker refused the login')"
ok "TLS with its CA"                        "" "$(PP_MQTT_URL=$TLS PP_MQTT_CA=$W/mq/ca.crt M check)"
ok "TLS with an unknown CA: no"             "1" "$(PP_MQTT_URL=$TLS M check | grep -c 'no connection.*CERTIFICATE_VERIFY_FAILED')"

# what a night left behind: one guest updated, one rolled back, one excluded; something waits
ST=$W/state; mkdir -p "$ST/guests"
g() { printf '{"run": "guest", "started": "2026-12-31T03:35:00+0100", "results": [%s]}\n' "$2" >"$ST/guests/$1.json"; }
g 101 '{"ct": "101", "name": "web", "status": "updated", "pkgs": "12", "sec": "3", "snap": "patchpilot-20261231-0335"}'
g 102 '{"ct": "102", "name": "photos", "status": "rolled-back", "reason": "lost: port 80 \"nginx\""}'
g 103 '{"ct": "103", "name": "off", "status": "excluded"}'
echo '{"run": "guests", "started": "2026-12-31T03:34:42+0100", "finished": "2026-12-31T03:40:17+0100", "results": [], "counts": {"updated": 1}}' >"$ST/last-run-guests.json"
echo '{"run": "host", "started": "2026-12-27T05:28:34+0100", "finished": "2026-12-27T05:29:41+0100", "results": [{"host": "pve", "status": "ok"}]}' >"$ST/last-run-host.json"
printf 'abc123\tmajor\t101\tredis=8\tmajor:101\t%s\t%s\tCT101 web\tCT101 web: Redis 8 // read this first\n' "$(date +%s)" "$(date +%s)" >"$ST/held.tsv"
ok "sent before Home Assistant runs"        "|0" "$(M send "$ST" pve 14 "101 102 103")|$?"

docker run -d --name "$N-ha" --network "$N" -p 127.0.0.1::8123 "ghcr.io/home-assistant/home-assistant:${1:-stable}" >/dev/null || exit 1
HA="http://127.0.0.1:$(port "$N-ha" 8123)"; TOKEN=""
api() { local m=$1 p=$2; shift 2; curl -sS -m 60 -X "$m" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "$HA$p" "$@"; }
js() { python3 -I -c "import json,sys; d=json.load(sys.stdin); print($1)" 2>&1 | tail -n 1; }
for _ in $(seq 1 90); do api GET /api/onboarding 2>/dev/null | grep -q '"step"' && break; sleep 2; done
code=$(api POST /api/onboarding/users -d "{\"client_id\": \"$HA/\", \"name\": \"pp\", \"username\": \"pp\", \"password\": \"pp-test-1\", \"language\": \"en\"}" | js 'd["auth_code"]')
TOKEN=$(curl -sS -m 60 "$HA/auth/token" --data-urlencode grant_type=authorization_code --data-urlencode "code=$code" --data-urlencode "client_id=$HA/" | js 'd["access_token"]')
r=$(api POST /api/config/config_entries/flow -d '{"handler": "mqtt"}'); flow=$(js 'd["flow_id"]' <<<"$r"); form=$r
r=$(api POST "/api/config/config_entries/flow/$flow" -d "$(PW=$PW B="$N-mq" python3 -I -c 'import json, os; print(json.dumps({"broker": os.environ["B"], "port": 1883, "username": "patchpilot", "password": os.environ["PW"], "other_settings": {"set_client_cert": False, "set_ca_cert": "off"}}))')")
ok "Home Assistant $(api GET /api/config | js 'd["version"]') uses the broker" "create_entry" "$(js 'd["type"]' <<<"$r")"
[ "$(js 'd["type"]' <<<"$r")" = create_entry ] || { cut -c1-600 <<<"$r"; cut -c1-6000 <<<"$form"; }

val() { api GET /api/states | NAME=$1 js '[s["state"] for s in d if s["attributes"].get("friendly_name") == __import__("os").environ["NAME"]]'; }
attr() { api GET /api/states | NAME=$1 js "[s['attributes'].get('$2') for s in d if s['attributes'].get('friendly_name') == __import__('os').environ['NAME']]"; }
until_val() { local _; for _ in $(seq 1 30); do [ "$(val "$1")" = "$2" ] && break; sleep 2; done; val "$1"; }
D="Updates pve"
ok "a guest and its last result"            "['updated']" "$(until_val "$D CT101 web" "['updated']")"
ok "...with details"                        "['12']" "$(attr "$D CT101 web" packages)"
ok "rolled back"                            "['rolled-back']" "$(val "$D CT102 photos")"
ok "an excluded guest is not there"         "[]" "$(val "$D CT103 off")"
ok "problem: on, and which"                 "['on']|[['CT102 photos: rolled-back: lost: port 80 \"nginx\"']]" "$(val "$D Problem")|$(attr "$D Problem" problems)"
ok "waiting, and what"                      "['1']|[['CT101 web: Redis 8']]" "$(val "$D Waiting for you")|$(attr "$D Waiting for you" items)"
ok "times"                                  "['2026-12-31T02:40:17+00:00']|['2026-12-27T04:29:41+00:00']" "$(val "$D Last guest run")|$(val "$D Last host run")"
ok "host; guests updated"                   "['ok']|['1']" "$(val "$D Host")|$(val "$D Guests updated in the last run")"
# the next night: repaired; 101 is gone
g 102 '{"ct": "102", "name": "photos", "status": "ok"}'; echo "2026-12-31T05:00:00+01:00 rolled back: no network" >"$ST/host-hold"
ok "sent again"                             "|0" "$(M send "$ST" pve 14 "102 103")|$?"
ok "the guest is fine again"                "['ok']" "$(until_val "$D CT102 photos" "['ok']")"
ok "a deleted guest disappears"             "[]" "$(until_val "$D CT101 web" "[]")"
ok "the host's updates on hold"             "['on hold']|['on']" "$(val "$D Host")|$(val "$D Problem")"
docker restart "$N-ha" >/dev/null; HA="http://127.0.0.1:$(port "$N-ha" 8123)"
ok "Home Assistant restarted: still there"  "['ok']" "$(for _ in $(seq 1 60); do [ "$(val "$D CT102 photos" 2>/dev/null)" = "['ok']" ] && break; sleep 2; done; val "$D CT102 photos")"
ok "taken out again"                        "|0|[]|[]" "$(M remove "$ST")|$?|$(until_val "$D Problem" "[]")|$(val "$D CT102 photos")"
echo; echo "Home Assistant: passed=$P failed=$F"; [ "$F" = 0 ]
