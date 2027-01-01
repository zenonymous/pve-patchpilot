# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# recipes.sh -- functions only, sourced by guests.sh: apps that pve-patchpilot knows (recipes/NAME.conf, recipes.py).
#
# A recipe says how to recognise an app in a guest, how to tell that it is healthy and which data to count. They work
# without any setting, so they must never do harm where they don't fit:
#   - your own CHECKS and CANARIES for a guest come first: a recipe only fills in what you left empty
#   - a health check counts only if it passes before the update; a count only if it could be taken before it
#   - only around the update: the second check hours later doesn't use them (by then somebody may have deleted something)
# What runs in the guest, one line each: "image REPOSITORY PORTS COMPOSE-FOLDER", "unit NAME", "file PATH" (tabs between)
# shellcheck disable=SC2016  # expanded in the guest
RECIPE_PROBE_SH='command -v docker >/dev/null 2>&1 && docker ps --format "image{{\"\t\"}}{{.Image}}{{\"\t\"}}{{.Ports}}{{\"\t\"}}{{.Label \"com.docker.compose.project.working_dir\"}}" 2>/dev/null
command -v systemctl >/dev/null 2>&1 && systemctl list-units --type=service --state=running --plain --no-legend --no-pager 2>/dev/null | awk "{print \"unit\t\" \$1}"
for f in "$@"; do [ ! -e "$f" ] || printf "file\t%s\n" "$f"; done; true'
# recipe_use ID -> fills CHECKS and CANARIES where they are empty. RECIPE_DATA_ON=1: CANARIES comes from a recipe
recipe_use() {
    local id=$1 k v ip out health=() data=() apps=() off=(); RECIPE_DATA_ON=0
    [ "${RECIPES:-1}" = 1 ] || return 0
    [ ${#CHECKS[@]} = 0 ] || [ ${#CANARIES[@]} = 0 ] || return 0
    [ -n "${RECIPE_FILES+x}" ] || mapfile -t RECIPE_FILES < <(python3 -I "$PP_LIB_DIR/recipes.py" files "$PP_LIB_DIR/recipes")
    out=$(gsh "$id" "$RECIPE_PROBE_SH" "${RECIPE_FILES[@]}" 2>/dev/null) || return 0
    while IFS=$'\t' read -r k v; do
        case $k in app) apps+=("$v") ;; health) health+=("$v") ;; data) data+=("$v") ;; esac
    done < <(python3 -I "$PP_LIB_DIR/recipes.py" match "$PP_LIB_DIR/recipes" <<<"$out")
    [ ${#apps[@]} -gt 0 ] || return 0
    if [ ${#CHECKS[@]} = 0 ]; then
        ip=$(g_ip "$id")
        for v in "${health[@]}"; do if check_spec "$id" "$ip" "$v"; then CHECKS+=("$v"); else off+=("${v//\{ip\}/$ip}"); fi; done
        v=${#CHECKS[@]}
    else v="your own"; fi
    if [ ${#CANARIES[@]} = 0 ]; then
        [ ${#data[@]} = 0 ] || { CANARIES=("${data[@]}"); RECIPE_DATA_ON=1; CANARY_TIMEOUT=60; }
        k=${#CANARIES[@]}
    else k="your own"; fi
    log "  recipe: $(printf '%s\n' "${apps[@]}" | paste -sd',' | sed 's/,/, /g') (health checks: $v, data checks: $k)${off[*]:+; fails already, not counted: ${off[*]}}"
}
