# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# hosthw.sh -- functions only, sourced by host.sh and doctor.sh: does the host still have its hardware after an update?
#
# A new kernel can lose a network card, an NVMe drive or a GPU: its driver fails, or one built for the old kernel (DKMS) is
# missing. Nothing else has to fail because of that. So the hardware is listed before a host update (hw_before) and again
# after its reboot (hw_after), and compared by hosthw.py:
#   a reason to roll back   a PCI storage or network controller, GPU or USB controller that is gone or has no driver any
#                           more; an internal disk; whatever a guest that was running uses (/dev/..., a USB stick)
#   only said               the rest: sound, Wi-Fi, a USB disk or printer, which may just be switched off
# HOST_HW_WAIT is how long something missing gets to turn up; 0 = no check.
HW_FILE=$PP_STATE_DIR/host-hardware.json   # written before the root snapshot: still there after a rollback
hw_list() { # [ID...] -> the hardware now, and what these guests use of it
    local id l
    for id in "$@"; do l=$(g_label "$id")$id; g_cfg "$id" 2>/dev/null | sed "s/^/$l\t/"; done | timeout -k 5 60 python3 -I "$PP_LIB_DIR/hosthw.py" list
}
hw_before() { # [FILE] -> rc 0: FILE written, HW_SEEN says what is in it; rc 1: HW_WHY
    local f=${1:-$HW_FILE}; HW_SEEN=""; HW_WHY=""
    rm -f "$f"
    [ "${HOST_HW_WAIT:-180}" != 0 ] || { HW_WHY="switched off (HOST_HW_WAIT=0)"; return 1; }
    # shellcheck disable=SC2046  # a list of IDs
    if hw_list $(running_guest_ids) >"$f.new" && HW_SEEN=$(python3 -I "$PP_LIB_DIR/hosthw.py" count "$f.new") && mv "$f.new" "$f"; then return 0; fi
    rm -f "$f.new"; HW_WHY="could not list the hardware"; return 1
}
# hw_after [GUEST...] -> rc 0: nothing is missing that counts; rc 1: HW_LOST, one line. HW_NOTE: what else is missing, one per
# line. GUEST (CT101): not started (its encryption key is not loaded), so what only it uses is not waited for
# shellcheck disable=SC2120  # host.sh passes the guests
hw_after() {
    local out now t0 up; HW_LOST=""; HW_NOTE=""; now=$(mktemp); t0=$(date +%s)
    while :; do
        if ! hw_list >"$now" || ! out=$(python3 -I "$PP_LIB_DIR/hosthw.py" compare "$HW_FILE" "$now" "$@"); then
            rm -f "$now"; HW_NOTE="could not be compared with before the update"; return 0   # our own failure, not the update's
        fi
        HW_LOST=$(sed -n 's/^lost\t//p' <<<"$out" | awk '{printf "%s%s", (NR > 1 ? ", " : ""), $0}'); HW_NOTE=$(sed -n 's/^note\t//p' <<<"$out")
        up=$(( $(date +%s) - t0 ))
        # what doesn't count is given half a minute, not all of it
        if [ -z "$out" ] || [ "$up" -ge "${HOST_HW_WAIT:-180}" ] || { [ -z "$HW_LOST" ] && [ "$up" -ge 30 ]; }; then break; fi
        sleep "${HW_PAUSE:-5}"
    done
    rm -f "$now"; [ -z "$HW_LOST" ]
}
hw_verdict() { # after a rollback because of the hardware: is it back? (for the message)
    if hw_after; then echo "The hardware is back: the update had broken it."
    else echo "Still missing after the rollback: $HW_LOST. So the update may not be the cause: look at the hardware itself."; fi
}
