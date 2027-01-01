#!/bin/bash
# Unit tests: app recipes. Run it alone: bash tests/run.sh recipes
. "${BASH_SOURCE[0]%/*}/../unit.sh"

echo "== app recipes (recipes.py, recipes.sh, recipes/)"
RP() { python3 -I "$LIB/recipes.py" "$@"; }
T() { tr '\t' ' ' | paste -sd'~'; }
eq "the recipes here are well-formed" "|0" "$(RP check "$LIB/recipes"; echo "|$?")"
R=$(mktemp -d)
printf 'RECIPE_NAME="Bad"\nRECIPE_FIND=("unit:x.service")\nRECIPE_HEALTH=("http://{ip}:{port:80}/" "ping me")\nRECIPE_DATA=("rows|pg:/x:db:t" "immich")\n' >"$R/bad.conf"
printf 'RECIPE_NAME="X"\nRECIPE_RUN="rm -rf /"\n' >"$R/evil.conf"; printf 'RECIPE_NAME=$(id)\n' >"$R/exec.conf"; : >"$R/Name.conf"; : >"$R/empty.conf"
eq "check: what is wrong, by file" \
   'Name.conf: name: only a-z, 0-9 and -, ending in .conf~evil.conf:2: unknown setting RECIPE_RUN (did you mean RECIPE_NAME?)~exec.conf:1: unexpected '"'\$'"': quote the value ('"'...'"' is taken literally)~bad.conf: RECIPE_HEALTH: not understood: ping me~bad.conf: RECIPE_DATA: not understood: rows|pg:/x:db:t~bad.conf: RECIPE_DATA: not understood: immich~bad.conf: {dir} and {port:N} need image: in RECIPE_FIND: http://{ip}:{port:80}/~empty.conf: no RECIPE_NAME~empty.conf: no RECIPE_FIND~empty.conf: neither RECIPE_HEALTH nor RECIPE_DATA' \
   "$(RP check "$R" | T)"
rm -rf "$R"
m() { printf "$1" | RP match "$LIB/recipes" | T; }
IM='image\tghcr.io/immich-app/immich-server:v3.4.2@sha256:ab\t'
eq "match: Immich, with its published port and its folder" \
   "app Immich~health http://{ip}:8283/api/server/ping|pong~data immich-photos|pg:/opt/immich:database:asset~data immich-albums|pg:/opt/immich:database:album~data immich-users|pg:/opt/immich:database:user|0" \
   "$(m "${IM}0.0.0.0:8283->2283/tcp, [::]:8283->2283/tcp\t/opt/immich\nimage\tredis:7\t6379/tcp\t/opt/immich\n")"
eq "match: port only for the guest itself, folder with odd characters -> recognised, nothing checked" "app Immich" \
   "$(m "${IM}127.0.0.1:2283->2283/tcp\t/opt/my photos;x\n")"
eq "match: two of them in one guest -> named, not checked" "app Immich" "$(m "${IM}0.0.0.0:1->2283/tcp\t/a\n${IM}0.0.0.0:2->2283/tcp\t/b\n")"
eq "match: Pi-hole by its service, with what its preset counts" "app Pi-hole~health dns:{ip}:pi.hole~data pihole-lists~data pihole-domains" \
   "$(printf 'unit\tpihole-FTL.service\nunit\tcron.service\n' | RP match "$LIB/recipes" | cut -d'|' -f1 | T)"
eq "match: nothing known (another image with a similar name, no output at all)" "|" "$(m 'image\tghcr.io/immich-app/immich-machine-learning:v3\t\t/x\nunit\tcron.service\n')|$(m '')"
eq "image names without tag, digest and Docker Hub's own prefix" "a/b r:5000/a/b nginx ghcr.io/a/b" \
   "$(python3 -c 'import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); import recipes
print(*map(recipes.repository, ["docker.io/a/b:1", "r:5000/a/b:2", "docker.io/library/nginx@sha256:1", "ghcr.io/a/b"]))' "$LIB")"
eq "preset: of a compose app, or an unknown one -> none (rc 1)" "1|1" "$(RP preset "$LIB/recipes" immich; echo $?)|$(RP preset "$LIB/recipes" nosuch; echo $?)"
eq "CANARIES with an unknown preset: still listed, so that it is reported" "preset-nosuch|preset:nosuch" "$(CANARIES=(preset:nosuch); canary_list | awk -F'\t' '{print $1 "|" $2}')"

# the probe itself, with a docker and a systemctl that answer as the real ones do
B=$(mktemp -d)
cat >"$B/docker" <<'X'
#!/bin/sh
[ "$1 $2" = "ps --format" ] || exit 9
# what Go's templates make of it
printf '%s\n' "$3" | sed 's/{{"\\t"}}/\t/g; s/{{.Image}}/app:1/; s/{{.Ports}}/80\/tcp/; s/{{.Label "com.docker.compose.project.working_dir"}}/\/opt\/app/'
X
printf '#!/bin/sh\necho "a.service loaded active running A"\n' >"$B/systemctl"; chmod 755 "$B"/*
eq "probe: one line for each container, service and file" "image app:1 80/tcp /opt/app~unit a.service~file $B/docker" "$(PATH=$B:$PATH sh -c "$RECIPE_PROBE_SH" x "$B/docker" "$B/none" | T)"
rm -rf "$B"

ru() { # PROBE [VAR=VALUE...] -> what recipe_use makes of it; check_spec fails for what is in BAD
    ( CHECKS=() CANARIES=() RECIPES=1 BAD=none P=$1; shift; for v in "$@"; do eval "$v"; done; gsh() { printf "$P"; }; g_ip() { echo 192.0.2.5; }
      check_spec() { [[ $3 != $BAD* ]]; }; log() { echo "LOG$*"; }; recipe_use 7; echo "checks=${CHECKS[*]} canaries=${#CANARIES[@]} on=$RECIPE_DATA_ON" ) | paste -sd'~'; }
PI='unit\tpihole-FTL.service\n'
eq "used: nothing of your own" "LOG  recipe: Pi-hole (health checks: 1, data checks: 2)~checks=dns:{ip}:pi.hole canaries=2 on=1" "$(ru "$PI")"
eq "used: a health check that fails already doesn't count" "LOG  recipe: Pi-hole (health checks: 0, data checks: 2); fails already, not counted: dns:192.0.2.5:pi.hole~checks= canaries=2 on=1" "$(ru "$PI" BAD=dns)"
eq "used: your own CHECKS and CANARIES come first" \
   "LOG  recipe: Pi-hole (health checks: your own, data checks: 2)~checks=mine canaries=2 on=1|LOG  recipe: Pi-hole (health checks: 1, data checks: your own)~checks=dns:{ip}:pi.hole canaries=1 on=0|checks=a canaries=1 on=0" \
   "$(ru "$PI" 'CHECKS=(mine)')|$(ru "$PI" 'CANARIES=(mine)')|$(ru "$PI" 'CHECKS=(a)' 'CANARIES=(b)')"
eq "not used: RECIPES=0, no known app" "checks= canaries=0 on=0|checks= canaries=0 on=0" "$(ru "$PI" RECIPES=0)|$(ru 'unit\tcron.service\n')"
eq "pg: rows of a table, with the user and database of the container itself" "/opt/app database user 42" \
   "$(gsh() { grep -q 'POSTGRES_USER' <<<"$2" && echo "$3 $4 $5" >"$TMPDIR/pg"; echo 42; }; n=$(canary_measure 7 pg:/opt/app:database:user); echo "$(cat "$TMPDIR/pg") $n")"
eq "pg: the error itself, not the line under it" 'ERROR:  relation "x" does not exist' \
   "$(gsh() { printf 'ERROR:  relation "x" does not exist\nLINE 1: select\n          ^\n'; return 1; }; canary_measure 7 pg:/opt/app:database:x)"

finish
