# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# majors.sh -- functions only, sourced by guests.sh: packages from vendor repositories stay on their major version.
#
# A package whose update comes from a vendor's repository (repo.jellyfin.org, archive.ntfy.sh, download.docker.com,
# a PPA; not the distribution's own archive: APT_DISTRO_ORIGINS / DNF_DISTRO_REPOS) and whose new version is a new major
# (first number of the version, or a new epoch) is held: the newest version of its current major is installed instead
# (Jellyfin 10.11.6 -> 10.11.11, not 12.4), and a notice says what waits. PKG_ALLOW_MAJOR=("jellyfin*=12") in
# guests.d/ID.conf lets it through (once per major); ("name") always. VENDOR_MAJOR_GUARD=0 turns it off.
# apt: a pin file in the guest (MAJOR_PIN_FILE) for the duration of the run, so simulate, upgrade, security-only mode,
# bisect and rehearsal all see the same choice; it is removed before the run ends (and before a guest that was started
# for its update is stopped again). Restore points never contain it: it is taken out for the pre-update snapshot (or
# backup) and written again afterwards, and into the rehearsal clone and after each bisect rollback explicitly.
# Notify-only guests never get it (they are not changed); their pending count leaves the held packages out instead.
# dnf: the package is excluded and its same-major version installed explicitly.

MAJOR_PIN_FILE=/etc/apt/preferences.d/pve-patchpilot-majors.pref

MAJORS_APT_SH='pk=$(apt-get -s full-upgrade 2>/dev/null | awk "/^Inst /{print \$2}")
[ -n "$pk" ] || exit 0
apt-cache policy 2>/dev/null; echo @@pkgs; apt-cache policy $pk 2>/dev/null; exit 0'
MAJORS_DNF_SH='up=$(dnf -q repoquery --upgrades --qf "%{name}\n" 2>/dev/null | sed "/^$/d" | sort -u)
[ -n "$up" ] || exit 0
echo @@installed; rpm -q --qf "%{NAME} %{EPOCHNUM}:%{VERSION}-%{RELEASE}\n" $up 2>/dev/null
echo @@available; dnf -q repoquery --available --showduplicates --qf "%{name} %{evr} %{repoid}\n" $up 2>/dev/null; exit 0'

# vendor_majors ID PM NAME -> rc 0 if majors are held. Sets MAJORS (for the result line), MAJOR_PIN_ERR=1 if the apt
# pin could not be written into the guest, MAJOR_EXCLUDE and
# MAJOR_TARGETS (dnf); writes $RUN_DIR/majors.ID (pkgmajor.py output) and, for apt, $RUN_DIR/majorpins.ID + the pin.
vendor_majors() {
    local id=$1 pm=$2 name=$3 f allow k origin names inst cand target sugg rx pins=""
    f=$RUN_DIR/majors.$id
    MAJORS=""; MAJOR_EXCLUDE=""; MAJOR_TARGETS=""; MAJOR_PIN_ERR=0
    [ "${VENDOR_MAJOR_GUARD:-1}" = 1 ] || return 1
    case $pm in apt-get) k=apt; rx=$APT_DISTRO_ORIGINS ;; dnf) k=dnf; rx=$DNF_DISTRO_REPOS ;; *) return 1 ;; esac
    allow=$(mktemp)
    { printf '%s\n' "${PKG_ALLOW_MAJOR[@]}"; approved pkgmajor "$id" | tr ' ' '\n'; } >"$allow"   # settings + pve-patchpilot approve
    if [ "$k" = apt ]; then gsh "$id" "$MAJORS_APT_SH"; else gsh "$id" "$MAJORS_DNF_SH"; fi 2>/dev/null |
        python3 -I "$PP_LIB_DIR/pkgmajor.py" "$k" "$rx" "$allow" >"$f"
    rm -f "$allow"
    while IFS=$'\t' read -r _ names inst cand; do
        log "  vendor package $names: $inst -> $cand is a new major, allowed (PKG_ALLOW_MAJOR)"
    done < <(grep '^allowed' "$f")
    grep -q '^hold' "$f" || return 1
    while IFS=$'\t' read -r k origin names inst cand target sugg; do
        [ "$k" = group ] || continue
        [ "$target" = - ] && target=""
        log "  vendor major held: $names $inst -> $cand (from $origin)${target:+; installing $target instead}"
        hold pkgmajor "$id" "$(tr -d '"' <<<"$sugg")" "pkgmajor:$id:$origin:$cand" "$GL$id $name: ${names// /, } $inst -> $cand (from $origin) is a new major version: held${target:+, $target (same major) installed instead}. Read its release notes, then allow it: PKG_ALLOW_MAJOR=($sugg) in guests.d/$id.conf"
        MAJORS+="${MAJORS:+; }${names// /, } $inst -> $cand"
    done <"$f"
    while IFS=$'\t' read -r k names inst cand target origin rx; do
        [ "$k" = hold ] || continue
        if [ "$pm" = apt-get ]; then
            pins+="Package: $names"$'\n'"Pin: version $rx"$'\n'"Pin-Priority: 990"$'\n\n'
        else
            MAJOR_EXCLUDE+="${MAJOR_EXCLUDE:+ }$names"
            [ "$target" != - ] && MAJOR_TARGETS+="${MAJOR_TARGETS:+ }$names-${target#0:}"
        fi
    done <"$f"
    if [ -n "$pins" ] && [ "${MODE:-auto}" != notify ]; then   # notify-only guests are not changed: no pin
        printf '%s\n%s' "# pve-patchpilot: for this update run only (removed again afterwards). Vendor packages stay on their
# major version until allowed with PKG_ALLOW_MAJOR in /etc/pve-patchpilot/guests.d/$id.conf on the host." "$pins" >"$RUN_DIR/majorpins.$id"
        [ "$DRY_RUN" = 1 ] || major_pin_apply "$id" || MAJOR_PIN_ERR=1   # process_guest: no update without it
    fi
    return 0
}

major_pin_apply() { # ID [INTO_ID] -> (re)writes ID's apt pin in the guest (after the snapshot, after a bisect round's
    # rollback) or in INTO_ID (the rehearsal clone of ID)
    local into=${2:-$1}
    [ -s "$RUN_DIR/majorpins.$1" ] || return 0
    gsh "$into" 'mkdir -p "${2%/*}" && printf "%s\n" "$1" >"$2"' "$(cat "$RUN_DIR/majorpins.$1")" "$MAJOR_PIN_FILE" ||
        { log "  WARN: could not write the major-version pin in $(g_label "$into")$into"; return 1; }
}
major_pin_remove() { # ID -> removes the pin again (guest must be running; restore points never have it)
    [ -n "${RUN_DIR:-}" ] && [ -s "$RUN_DIR/majorpins.$1" ] && [ "$DRY_RUN" != 1 ] || return 0
    [ "$(g_status "$1")" = running ] || return 0
    gsh "$1" 'rm -f "$1"' "$MAJOR_PIN_FILE" || log "  WARN: could not remove $MAJOR_PIN_FILE in $(g_label "$1")$1"
}
