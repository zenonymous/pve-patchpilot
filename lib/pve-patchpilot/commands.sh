# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# commands.sh -- functions only, sourced by guests.sh: the status, rollback, inspect and quarantine subcommands.

# ---------- status / rollback subcommands ----------
UNIT_PREFIX=${UNIT_PREFIX:-pve-patchpilot}
# rp_parse ID SNAP_PREFIX NOTES_PREFIX < '{"snapshots": [...pvesh snapshot list...], "backups": [...storage content...]}'
# -> "snapshot|backup<TAB>name<TAB>epoch" for this tool's restore points, oldest first   (pure, unit-tested)
rp_parse() {
    python3 -I -c 'import json,re,sys
vmid,prefix,notes=sys.argv[1:4]
try: d=json.load(sys.stdin)
except Exception: sys.exit()
out=[]
for s in d.get("snapshots") or []:
    if isinstance(s,dict) and re.fullmatch(re.escape(prefix)+r"-\d{8}-\d{4}(-\d+)?", str(s.get("name",""))):
        out.append(("snapshot", s["name"], int(s.get("snaptime") or 0)))
for b in d.get("backups") or []:
    if isinstance(b,dict) and str(b.get("vmid"))==vmid and b.get("content","backup")=="backup" and str(b.get("notes","")).startswith(notes):
        out.append(("backup", b["volid"], int(b.get("ctime") or 0)))
for k,n,t in sorted(out, key=lambda x:(x[2],x[1])): print(f"{k}\t{n}\t{t}")' "$1" "$SNAP_PREFIX" "$VZDUMP_NOTES_PREFIX"
}
backup_content_json() { # -> storage content JSON of VZDUMP_STORAGE (all guests), "[]" on error
    pvesh get "/nodes/$NODE/storage/$VZDUMP_STORAGE/content" --content backup --output-format json 2>/dev/null || echo '[]'
}
# conf_snapshots < raw guest config (/etc/pve/{lxc,qemu-server}/ID.conf) -> JSON [{"name","snaptime"}]   (pure, unit-tested)
conf_snapshots() {
    python3 -I -c 'import json,re,sys
out=[]; cur=None
for line in sys.stdin:
    m=re.match(r"^\[([^\]]+)\]\s*$", line)
    if m:
        cur={"name":m.group(1),"snaptime":0}
        if cur["name"]!="pending": out.append(cur)
        continue
    m=re.match(r"^snaptime:\s*(\d+)", line)
    if m and cur is not None: cur["snaptime"]=int(m.group(1))
print(json.dumps(out))'
}
# snaps_newer NAME < conf_snapshots JSON -> snapshots taken after NAME, oldest first   (pure, unit-tested)
snaps_newer() {
    python3 -I -c 'import json,sys
try: s=json.load(sys.stdin)
except Exception: sys.exit()
t=[x["snaptime"] for x in s if x.get("name")==sys.argv[1]]
if t: print("\n".join(x["name"] for x in sorted(s, key=lambda x: x["snaptime"]) if x["snaptime"]>t[0] and x["name"]!=sys.argv[1]))' "$1"
}
restore_points() { # id [backup content JSON] -> rp_parse lines
    local snaps backups=${2:-} dir=lxc
    [ "$(g_kind "$1")" = qemu ] && dir=qemu-server
    snaps=$(conf_snapshots 2>/dev/null <"$PP_PVE_DIR/$dir/$1.conf") || snaps='[]'
    [ -n "$backups" ] || backups=$(backup_content_json)
    printf '{"snapshots": %s, "backups": %s}' "${snaps:-[]}" "${backups:-[]}" | rp_parse "$1"
}
# status_render STATE_DIR < "id<TAB>label<TAB>name<TAB>state<TAB>newest restore point<TAB>count" lines
# (env STATUS_TIMERS: "run<TAB>next" lines) -> human-readable status   (pure, unit-tested)
status_render() {
    local py
    py=$(cat <<'PY'
import json, os, sys, time
sd = sys.argv[1]
def load(p):
    try:
        with open(p) as f: return json.load(f)
    except Exception: return None
def hm(ts): return (ts or "")[:16].replace("T", " ")
timers = dict(l.split("\t", 1) for l in os.environ.get("STATUS_TIMERS", "").splitlines() if "\t" in l)
print("Last runs:")
for run in ("guests", "stopped-guests", "host"):
    d = load(os.path.join(sd, f"last-run-{run}.json"))
    nxt = timers.get(run, "").strip()
    if d:
        c = d.get("counts") or {}
        cs = ", ".join(f"{v} {k}" for k, v in sorted(c.items(), key=lambda kv: (-kv[1], kv[0]))) or "no guests"
        line = f"  {run:<15} {hm(d.get('started'))} -> {hm(d.get('finished'))[11:]}  {cs}"
        if d.get("notices"): line += f"; {len(d['notices'])} notice(s)"
    else:
        line = f"  {run:<15} never"
    print(line + (f"   (next: {nxt})" if nxt else ""))
print()
rows = [l.rstrip("\n").split("\t") for l in sys.stdin if l.strip()]
print(f"  {'ID':<9}{'NAME':<16}{'STATE':<9}{'LAST RESULT':<12}{'WHEN':<17}{'PKGS':>5}  {'NEWEST RESTORE POINT':<34}{'#':>2}")
for r in rows:
    r += [""] * (7 - len(r))
    gid, label, name, state, rp, n, days = r[:7]
    d = load(os.path.join(sd, "guests", f"{gid}.json")) or {}
    res = (d.get("results") or [{}])[0]
    st = res.get("status", "never") if d else "never"
    when = hm(d.get("started")) if d else ""
    pk = res.get("pkgs", "") if d else ""
    print(f"  {label+gid:<9}{name[:15]:<16}{state:<9}{st:<12}{when:<17}{pk:>5}  {(rp or '-')[:33]:<34}{n or '0':>2}")
    if days and state == "running": print(f"  {'':<9}-> updated on: {days}")
    why = res.get("reason") or res.get("detail") or ""
    if st in ("failed", "rolled-back") and why: print(f"  {'':<9}-> {why}")
    if st in ("failed", "rolled-back") and res.get("failstate"): print(f"  {'':<9}-> broken state kept: {res['failstate']} (pve-patchpilot inspect {gid})")
    if st in ("failed", "rolled-back") and res.get("evidence"): print(f"  {'':<9}-> evidence: {res['evidence']}")
    if res.get("os"): print(f"  {'':<9}-> OS packages: {res['os']}")
    if res.get("held"): print(f"  {'':<9}-> held back: {res['held']}")
    if res.get("waits"): print(f"  {'':<9}-> waiting: {res['waits']}")
    if res.get("majors"): print(f"  {'':<9}-> new major waiting for your OK: {res['majors']}")
    if res.get("restarted"): print(f"  {'':<9}-> to load the updated code: {res['restarted']}")
    if res.get("fixes"): print(f"  {'':<9}-> fixed: {res['fixes']}")
    if res.get("advisories"): print(f"  {'':<9}-> open security advisories: {res['advisories']}")
    if res.get("eol"): print(f"  {'':<9}-> end of life: {res['eol']}")
    if res.get("secrepo"): print(f"  {'':<9}-> no security fixes: {res['secrepo']}")
    sc = load(os.path.join(sd, "second", gid, "result.json")) or {}
    if sc.get("result") == "problem": print(f"  {'':<9}-> second check {hm(sc.get('at'))}: {sc.get('text')}")
g = load(os.path.join(sd, "last-run-guests.json")) or {}
if g.get("notices"):
    print("\nNotices (last guests run):")
    for n in g["notices"]: print("  - " + n)
PY
)
    python3 -I -c "$py" "$1"
}
# guest_rows NODE < /cluster/resources JSON -> "id<TAB>CT|VM<TAB>name<TAB>status" for guests on NODE, by id   (pure, unit-tested)
guest_rows() {
    python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit()
r=[x for x in d if isinstance(x,dict) and x.get("node")==sys.argv[1] and x.get("type") in ("lxc","qemu") and not x.get("template")]
for x in sorted(r, key=lambda x:int(x["vmid"])):
    print("%s\t%s\t%s\t%s" % (x["vmid"], "VM" if x["type"]=="qemu" else "CT", x.get("name",""), x.get("status","")))' "$1"
}
cmd_status() {
    local id content rp pts=() runs=(guests stopped-guests host) units=(guests guests-stopped host) i
    case ${1:-} in -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;; "") ;; *) die "status takes no arguments" ;; esac
    content=$(backup_content_json)
    STATUS_TIMERS=$(for i in 0 1 2; do
        printf '%s\t%s\n' "${runs[i]}" "$(systemctl show -p NextElapseUSecRealtime --value "$UNIT_PREFIX-${units[i]}.timer" 2>/dev/null | sed '/^$/d')"
    done) || true
    export STATUS_TIMERS
    # one cluster query for name/state of every guest on this node (pct/qm per guest is slow)
    while IFS=$'\t' read -r id label name state; do
        mapfile -t pts < <(restore_points "$id" "$content")
        rp=""; [ ${#pts[@]} -gt 0 ] && rp=$(cut -f2 <<<"${pts[-1]}")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$label" "$name" "$state" "$rp" "${#pts[@]}" "$(ud_names "$(ud_of "$id")")"
    done < <(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null | guest_rows "$NODE") | status_render "$PP_STATE_DIR"
    i=$(cmd_held | grep -cE '^  ([0-9a-f]{6}|host) ')
    [ "$i" -gt 0 ] && printf '\n%s item(s) wait for you: pve-patchpilot held\n' "$i"
    return 0
}
# rollback_plan ID KIND TARGET WAS_RUNNING STORAGE -> the commands cmd_rollback runs, one per line   (pure, unit-tested)
rollback_plan() {
    local id=$1 kind=$2 target=$3 run=$4 st=$5 cli=pct
    [ "$GL" = VM ] && cli=qm
    if [ "$kind" = snapshot ]; then echo "$cli rollback $id $target --start $run"; return; fi
    [ "$run" = 1 ] && echo "$cli stop $id"
    if [ "$cli" = qm ]; then echo "qmrestore $target $id --force${st:+ --storage $st}"
    else echo "pct restore $id $target --force${st:+ --storage $st}"; fi
    [ "$run" = 1 ] && echo "$cli start $id"
    return 0
}
cmd_rollback() {
    local id="" target="" yes=0 pts=() p kind="" t=0 state name run st tags ans line own=1
    while [ $# -gt 0 ]; do
        case $1 in
            --yes|-y) yes=1 ;;
            --dry-run) DRY_RUN=1 ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;;
            -*) die "unknown rollback option: $1" ;;
            *) if [ -z "$id" ]; then id=$1; elif [ -z "$target" ]; then target=$1; else die "too many arguments"; fi ;;
        esac
        shift
    done
    [[ $id =~ ^[0-9]+$ ]] || die "usage: pve-patchpilot rollback ID [SNAPSHOT|BACKUP-VOLID] [--yes] [--dry-run]"
    g_cfg "$id" >/dev/null 2>&1 || die "guest $id does not exist on this node"
    GL=$(g_label "$id"); RK=${GL,,}; name=$(g_name "$id"); state=$(g_status "$id")
    mapfile -t pts < <(restore_points "$id")
    if [ -z "$target" ]; then
        [ ${#pts[@]} -gt 0 ] || die "$GL$id has no $SNAP_PREFIX-* snapshot or pve-patchpilot backup to roll back to"
        IFS=$'\t' read -r kind target t <<<"${pts[-1]}"
    else
        for p in "${pts[@]}"; do [ "$(cut -f2 <<<"$p")" = "$target" ] && IFS=$'\t' read -r kind target t <<<"$p"; done
        if [ -z "$kind" ]; then
            if [[ $target == *:backup/* ]]; then kind=backup
            elif snapshot_names "$id" | finds -Fx -- "$target"; then kind=snapshot
            else die "$target is not a snapshot or backup of $GL$id (see: pve-patchpilot status)"; fi
            log "note: $target was not made by pve-patchpilot"; own=0
        fi
    fi
    if [ "$kind" = snapshot ]; then   # ZFS rolls a volume back to its newest snapshot only: say so before PVE fails
        local s sk sn newer dir=lxc; [ "$GL" = VM ] && dir=qemu-server
        newer=$(conf_snapshots 2>/dev/null <"$PP_PVE_DIR/$dir/$id.conf" | snaps_newer "$target")
        if [ -n "$newer" ]; then
            for s in $(guest_storages "$id"); do
                read -r sk sn < <(storage_pool_spec "$s")
                [ "$sk" = zfs ] || continue
                die "$GL$id has a disk on ZFS storage $s ($sn), where Proxmox can only roll back to the newest snapshot.
  $target has newer ones: $(paste -sd' ' <<<"$newer")
  To go back to $target, delete those first (they are lost): $(sed "s|^|$(g_cli "$id") delsnapshot $id |" <<<"$newer" | paste -sd';' | sed 's/;/; /g')
  or roll back to the newest one: pve-patchpilot rollback $id $(tail -n 1 <<<"$newer")"
            done
        fi
    fi
    run=0; [ "$state" = running ] && run=1
    st=""; [ "$kind" = backup ] && st=$(g_cfg "$id" | sed -nE 's/^(rootfs|scsi0|virtio0|sata0|ide0): ([^:,]+):.*/\2/p' | head -n 1)
    echo "$GL$id $name ($state)"
    echo "  roll back to: $target ($kind$([ "$t" -gt 0 ] && date -d "@$t" '+, taken %F %H:%M'))"
    echo "  everything written to $GL$id since then is lost, including app data (uploads, databases)."
    [ "$kind" = backup ] && echo "  a restore replaces the whole disk: all snapshots of $GL$id are deleted too."
    echo "  commands:"; rollback_plan "$id" "$kind" "$target" "$run" "$st" | sed 's/^/    /'
    # our restore points are made after PRE_UPDATE (hooks.sh): what it switched off is off again
    PRE_UPDATE=""; POST_UPDATE=""
    if [ -r "$PP_CONF_DIR/guests.d/$id.conf" ]; then conf_load guest "$PP_CONF_DIR/guests.d/$id.conf" || log "WARN: config error, POST_UPDATE not run: $CONF_ERR"; fi
    [ "$own" = 1 ] && [ "$run" = 1 ] && [ -n "$POST_UPDATE" ] && echo "    then, inside the guest: its POST_UPDATE command" || POST_UPDATE=""
    [ "$DRY_RUN" = 1 ] && { echo "  (dry-run: nothing done)"; return 0; }
    if [ "$yes" != 1 ]; then
        [ -t 0 ] || die "no terminal to confirm on; add --yes"
        read -r -p "Type the guest ID ($id) to roll back: " ans
        [ "$ans" = "$id" ] || { echo "aborted"; return 1; }
    fi
    take_lock 0
    log "manual rollback: $GL$id $name -> $target ($kind)"
    while IFS= read -r line; do
        log "  run: $line"
        # shellcheck disable=SC2086
        lvm_quiet $line 9>&- || { log "ERROR: '$line' failed; $GL$id may need attention"; return 1; }
    done < <(rollback_plan "$id" "$kind" "$target" "$run" "$st")
    if [ -n "$POST_UPDATE" ]; then wait_booted "$id" || true; HOOK_OPEN=1; hook_post "$id" quiet; fi
    log "manual rollback done: $GL$id is now $(g_status "$id")"
    rm -rf "${SECOND_DIR:?}/$id"   # that update is gone: no second look, and what one found is over
    gui_update "$id" "$RK=$id name=$name status=rolled-back reason=\"rolled back by hand to $target\""
    tags=$(g_cfg "$id" | sed -n 's/^tags: //p')
    case ";$tags;" in
        *";$TAG_PREFIX-exclude;"*) ;;
        *) echo "Note: the next nightly run updates $GL$id again. To hold it: $(g_cli "$id") set $id --tags \"${tags:+$tags;}$TAG_PREFIX-exclude\""
           echo "      If you know which package broke it, hold back only that one, on all guests: pve-patchpilot quarantine add $id NAME" ;;
    esac
}

# inspect_strip KIND < guest config -> comma list of keys to delete from an inspection clone: all network devices,
# bind mounts (they'd share host data with production), passed-through devices   (pure, unit-tested)
inspect_strip() {
    awk -v k="$1" -F': ' '/^\[/{exit}
        $1 ~ /^net[0-9]+$/ { print $1 }
        k == "lxc" && $1 ~ /^mp[0-9]+$/ && $2 ~ /^\// { print $1 }
        k == "lxc" && $1 ~ /^dev[0-9]+$/ { print $1 }
        k == "qemu" && $1 ~ /^(hostpci|usb|serial|parallel)[0-9]+$/ { print $1 }' | paste -sd,
}
cmd_inspect() { # ID [FAILED-SNAPSHOT] [--yes] [--dry-run]
    local id="" target="" yes=0 newid kind cli name strip size ans s cmds=()
    while [ $# -gt 0 ]; do
        case $1 in
            --yes|-y) yes=1 ;;
            --dry-run) DRY_RUN=1 ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;;
            -*) die "unknown inspect option: $1" ;;
            *) if [ -z "$id" ]; then id=$1; elif [ -z "$target" ]; then target=$1; else die "too many arguments"; fi ;;
        esac
        shift
    done
    [[ $id =~ ^[0-9]+$ ]] || die "usage: pve-patchpilot inspect ID [FAILED-SNAPSHOT] [--yes] [--dry-run]"
    g_cfg "$id" >/dev/null 2>&1 || die "guest $id does not exist on this node"
    kind=$(g_kind "$id"); cli=$(g_cli "$id"); GL=$(g_label "$id"); name=$(g_name "$id")
    if [ -z "$target" ]; then
        target=$(failed_snaps "$id" | tail -n 1)
        [ -n "$target" ] || die "$GL$id has no $SNAP_PREFIX-failed-* snapshot (kept when an update fails on LVM-thin storage)"
    else
        snapshot_names "$id" | finds -Fx -- "$target" || die "$GL$id has no snapshot $target"
    fi
    newid=$(pvesh get /cluster/nextid 2>/dev/null) || die "could not get a free guest ID"
    strip=$(g_cfg "$id" | inspect_strip "$kind")
    size=$(g_cfg "$id" | cfg_disk_gb)
    if [ "$kind" = qemu ]; then
        cmds=("qm clone $id $newid --snapname $target --full 1 --name $name-inspect")
    else
        cmds=("pct clone $id $newid --snapname $target --full 1 --hostname $name-inspect")
    fi
    cmds+=("$cli set $newid --onboot 0 --tags $TAG_PREFIX-inspect;$TAG_PREFIX-exclude${strip:+ --delete $strip}")
    echo "$GL$id $name: copy the failed state $target into a new $GL$newid ($name-inspect)"
    echo "  full copy of the disks (~${size} GB, same storage), not started; removed from the copy: ${strip:-nothing}"
    echo "  tagged $TAG_PREFIX-inspect + $TAG_PREFIX-exclude, so updates never touch it. Production is not affected."
    echo "  commands:"; printf '    %s\n' "${cmds[@]}"
    [ "$DRY_RUN" = 1 ] && { echo "  (dry-run: nothing done)"; return 0; }
    if [ "$yes" != 1 ]; then
        [ -t 0 ] || die "no terminal to confirm on; add --yes"
        read -r -p "Type the guest ID ($id) to create the copy: " ans
        [ "$ans" = "$id" ] || { echo "aborted"; return 1; }
    fi
    log "inspect: $GL$id $target -> $GL$newid"
    for s in "${cmds[@]}"; do
        log "  run: $s"
        # shellcheck disable=SC2086
        lvm_quiet $s || { log "ERROR: '$s' failed"; return 1; }
    done
    echo "Done. $GL$newid is the broken state of $GL$id, without network."
    if [ "$kind" = qemu ]; then echo "  look:   qm start $newid, then its console in the GUI"; echo "  remove: qm destroy $newid --purge"
    else echo "  look:   pct start $newid && pct enter $newid"; echo "  remove: pct destroy $newid --purge"; fi
}

# q_render < quarantine.tsv (pure, unit-tested) -> human-readable list (NOW, DAYS from the environment)
q_render() {
    awk -F'\t' -v now="${NOW:-$(date +%s)}" -v days="$QUARANTINE_DAYS" '
        { left = int(($4 + days * 86400 - now) / 86400); if (left < 0) next
          printf "  %-28s %-26s %-6s %3d days left  %s: %s\n", $2, $3, $1, left, $5, $6; n++ }
        END { if (!n) print "  (nothing quarantined)" }'
}
# quarantine_add ID NAME[=VERSION] -- you found out that it is broken, not a check: held back on all guests, as if one had
quarantine_add() {
    local id=${1:-} n=${2:-} v="" pm fam have pend
    [[ $n == *=* ]] && v=${n#*=}
    n=${n%%=*}
    [[ $id =~ ^[0-9]+$ && $n =~ ^[A-Za-z0-9][A-Za-z0-9.+_:~-]*$ ]] || die "usage: pve-patchpilot quarantine add ID NAME[=VERSION]   (ID: a guest that has it)"
    [ "$(g_status "$id")" = running ] || die "guest $id is not running"
    pm=$(detect_pm "$id"); fam=$(pm_family "$pm"); [ -n "$fam" ] || die "only apt and dnf/yum packages can be held back (guest $id: ${pm:-?})"
    # shellcheck disable=SC2016  # a script for the guest
    have=$(gsh "$id" 'if command -v dpkg-query >/dev/null 2>&1; then dpkg-query -W -f "\${Version}\n" "$1"
                      else rpm -q --qf "%|EPOCH?{%{EPOCH}:}|%{VERSION}-%{RELEASE}\n" "$1"; fi 2>/dev/null' "$n" | grep -v ' ' | tail -n 1)
    [ -n "$have" ] || die "guest $id has no package $n"
    pend=$(pending_pkgs "$id" "$pm" | awk -v n="$n" '$1 == n {print $2; exit}')
    [ -n "$v" ] || v=${pend:-$have}
    [[ $v =~ ^[A-Za-z0-9.+_:~^-]+$ ]] || die "not a version: $v"
    q_add "$fam" "$n" "$v" "$(g_label "$id")$id $(g_name "$id")" "held back by hand"
    echo "$n=$v is held back on all guests for $QUARANTINE_DAYS days or until a newer version (undo: pve-patchpilot quarantine release $n)"
    if [ "$v" = "$have" ]; then echo "$(g_label "$id")$id has it installed; to go back to the state before its last update: pve-patchpilot rollback $id"
    else echo "$(g_label "$id")$id has $have${pend:+; its next update would be $pend}"; fi
    log "quarantine: added $n=$v by hand"
}
cmd_quarantine() { # [list] | add ID NAME[=VERSION] | release NAME[=VERSION]|--all
    local f; f=$(q_file)
    case ${1:-list} in
        list) echo "Held back on all guests (a version that broke a guest; QUARANTINE_DAYS=$QUARANTINE_DAYS):"; if [ -r "$f" ]; then q_render <"$f"; else echo "  (nothing quarantined)"; fi ;;
        release)
            [ -n "${2:-}" ] || die "usage: pve-patchpilot quarantine release NAME[=VERSION] | --all"
            [ -s "$f" ] || { echo "nothing quarantined"; return 0; }
            take_lock 0
            if [ "$2" = --all ]; then : >"$f"; echo "released everything"
            else
                local rname=${2%%=*} rver=""; [[ $2 == *=* ]] && rver=${2#*=}
                awk -F'\t' -v n="$rname" -v v="$rver" '!($2 == n && (v == "" || $3 == v))' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
                echo "released $2 (the next run installs it again)"; log "quarantine: released $2"
            fi ;;
        add) shift; quarantine_add "$@" ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0" ;;
        *) die "usage: pve-patchpilot quarantine [list | add ID NAME[=VERSION] | release NAME[=VERSION] | release --all]" ;;
    esac
}
