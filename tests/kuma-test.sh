#!/bin/bash
# kuma-test.sh TAG -- kuma.py against a real Uptime Kuma container (louislam/uptime-kuma:TAG). For CI: needs Docker and
# network. Makes and removes one container; touches nothing else.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
command -v docker >/dev/null || { echo "needs docker" >&2; exit 1; }
C=pp-kuma-test-$$ F=0 P=0
trap 'docker rm -f "$C" >/dev/null 2>&1' EXIT
ok() { if [ "$2" = "$3" ]; then P=$((P + 1)); echo "  ok   $1"; else F=$((F + 1)); echo "  FAIL $1: expected '$2', got '$3'"; fi; }
docker run -d --name "$C" -p 127.0.0.1::3001 -e UPTIME_KUMA_DB_TYPE=sqlite "louislam/uptime-kuma:$1" >/dev/null || exit 1
url() { echo "http://127.0.0.1:$(docker port "$C" 3001 | head -n 1 | sed 's/.*://')"; }
export TAG=$1 PP_KUMA_URL PP_KUMA_USER=admin PP_KUMA_PASSWORD='Pp-test-$1 x"y' PP_KUMA_TOKEN=""
PP_KUMA_URL=$(url)
for _ in $(seq 1 60); do curl -fs "$PP_KUMA_URL/socket.io/?EIO=4&transport=polling" 2>/dev/null | grep -q '^0{' && break; sleep 2; done
K() { python3 -I lib/pve-patchpilot/kuma.py "$@" 2>&1; }
py() { python3 -I -c 'import os, sys, time; sys.path.insert(0, "lib/pve-patchpilot"); import kuma
def conn():
    k = kuma.Kuma(os.environ["PP_KUMA_URL"]); k.login("admin", os.environ["PP_KUMA_PASSWORD"], ""); return k
exec(sys.argv[1])' "$1"; }
# an account, a group with a monitor of a closed port in it (always down), and one outside the group
py 'k = kuma.Kuma(os.environ["PP_KUMA_URL"], 60); k.call("setup", "admin", os.environ["PP_KUMA_PASSWORD"])
k.login("admin", os.environ["PP_KUMA_PASSWORD"], "")
new = {} if os.environ["TAG"] == "1" else {"conditions": [], "rabbitmqNodes": []}   # not in 1.x
def add(name, typ, parent=None):
    return k.call("add", {**new, "name": name, "type": typ, "hostname": "127.0.0.1", "port": 9, "url": "http://127.0.0.1:9/", "method": "GET", "interval": 20, "retryInterval": 20,
        "resendInterval": 0, "maxretries": 0, "timeout": 10, "parent": parent, "notificationIDList": {}, "accepted_statuscodes": ["200-299"],
        "maxredirects": 10, "ignoreTls": False, "upsideDown": False, "active": True, "kafkaProducerBrokers": [], "kafkaProducerSaslOptions": {}})["monitorID"]
g = add("Homelab", "group"); add("My app", "port", g); add("Other", "port"); print("set up")' || { docker logs "$C" 2>&1 | tail -n 20; exit 1; }
# status of a monitor in its next heartbeat: 0 down, 1 up, 3 maintenance
beat() { py 'k = conn(); n = os.environ["MON"]; ids, _ = kuma.find_monitors(k.wait("monitorList"), [n]); k.end = time.time() + 60; k.events.pop("heartbeat", None)
while str((k.events.get("heartbeat") or {}).get("monitorID")) != str(ids[0]): k._poll()
print(k.events["heartbeat"]["status"])'; }
windows() { py 'k = conn(); print(len(k.wait("maintenanceList")))'; }

ok "check: login works, names found"        "|0" "$(K check Homelab 'My app')|$(K check Homelab >/dev/null; echo $?)"
ok "check: an unknown name"                 "no such monitor: Nope|1" "$(K check Homelab Nope)|$(K check Nope >/dev/null; echo $?)"
ok "wrong password: said so, rc 1"          "1|1" "$(PP_KUMA_PASSWORD=wrong K check Homelab | grep -c 'login:')|$(PP_KUMA_PASSWORD=wrong K check Homelab >/dev/null; echo $?)"
ok "before: the monitor is down"            "0" "$(MON='My app' beat)"
id=$(K start "CT101 app" 10 Homelab)
ok "start: a window"                        "yes" "$([[ $id =~ ^[0-9]+$ ]] && echo yes || echo "$id")"
MON='My app' beat >/tmp/kb1.$$ & MON=Other beat >/tmp/kb2.$$ & wait %1 %2 2>/dev/null; wait
ok "in the group: maintenance; outside: not" "3|0" "$(cat /tmp/kb1.$$)|$(cat /tmp/kb2.$$)"; rm -f /tmp/kb1.$$ /tmp/kb2.$$
ok "stop: the window is gone"               "|0" "$(K stop "$id")|$(windows)"
ok "after: down again, so its alert comes"  "0" "$(MON='My app' beat)"
id=$(K start "ends at once" 0 'My app')
ok "a window that is over covers nothing"   "0" "$(MON='My app' beat)"
id=$(K start "next" 10 'My app')
ok "the next start removed the ended one"   "1" "$(windows)"
docker restart "$C" >/dev/null; PP_KUMA_URL=$(url)   # (another port)
for _ in $(seq 1 60); do K check Homelab >/dev/null && break; sleep 2; done
ok "Kuma restarted: the window still holds" "3" "$(MON='My app' beat)"
ok "none of the monitors known: no window"  "no such monitor: Nope|1" "$(K start x 10 Nope)|$(windows)"
tok=$(py 'k = kuma.Kuma(os.environ["PP_KUMA_URL"]); print(k.call("login", {"username": "admin", "password": os.environ["PP_KUMA_PASSWORD"], "token": ""})["token"])')
ok "login by token"                         "|0" "$(PP_KUMA_TOKEN=$tok PP_KUMA_USER='' PP_KUMA_PASSWORD='' K stop "$id")|$(windows)"
echo; echo "Uptime Kuma $1: passed=$P failed=$F"; [ "$F" = 0 ]
