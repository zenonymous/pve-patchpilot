#!/bin/bash
# Offline unit tests for pve-patchpilot (no network, no guest access, no root changes). The files in tests/unit/ run side
# by side, each on its own; their output comes in order.
#   tests/run.sh             all of them
#   tests/run.sh NAME...     only these: "held" for tests/unit/07-held.sh
# PP_TEST_JOBS: how many at a time (default: one per CPU)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
jobs=${PP_TEST_JOBS:-$(nproc 2>/dev/null || echo 2)}
files=()
if [ $# -eq 0 ]; then files=("$HERE"/unit/[0-9]*.sh)
else for n in "$@"; do f=("$HERE"/unit/[0-9]*-"$n".sh); [ -e "${f[0]}" ] || { echo "no such tests: $n" >&2; exit 2; }; files+=("${f[0]}"); done; fi
out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
for f in "${files[@]}"; do
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do wait -n; done
    bash "$f" >"$out/${f##*/}" 2>&1 &
done
wait
pass=0 fail=0
for f in "${files[@]}"; do
    f=${f##*/}; echo "#### $f"; grep -v '^passed=' "$out/$f"
    if [[ $(grep '^passed=' "$out/$f" | tail -n 1) =~ ^passed=([0-9]+)\ failed=([0-9]+)$ ]]; then pass=$((pass + BASH_REMATCH[1])); fail=$((fail + BASH_REMATCH[2]))
    else echo "  FAIL $f stopped half-way"; fail=$((fail + 1)); fi
done
echo; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
