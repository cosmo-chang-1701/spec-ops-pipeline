#!/usr/bin/env bash
# Run the test files in parallel.  Run: bash tests/run_all.sh [<test file>...]
#
# Default: every *_test.sh next to this script. Prints one result line per file, in order,
# then the full output of each failing file. A file fails if it exits non-zero or ends
# without an "N passed, 0 failed" summary. Exit 1 if any file failed, else 0.
set -uo pipefail

abort() { printf 'abort: %s\n' "$*" >&2; exit 1; }

files=("$@")
((${#files[@]})) || files=("$(dirname "${BASH_SOURCE[0]}")"/*_test.sh)

OUT=$(mktemp -d "${TMPDIR:-/tmp}/sop-run-all.XXXXXX" 2>/dev/null) && [[ -d $OUT ]] ||
  abort "cannot create a temporary directory under ${TMPDIR:-/tmp}"
trap 'rm -rf "$OUT"' EXIT
trap 'kill $(jobs -p) 2>/dev/null; exit 130' INT TERM

pids=()
for i in "${!files[@]}"; do
  bash -- "${files[i]}" >"$OUT/$i" 2>&1 </dev/null &
  pids+=("$!")
done

failed=()
for i in "${!files[@]}"; do
  wait "${pids[i]}"
  rc=$?
  summary=$(grep -E '^[0-9]+ passed, [0-9]+ failed$' "$OUT/$i" | tail -n 1)
  if ((rc == 0)) && [[ $summary == *" passed, 0 failed" ]]; then
    printf 'ok   %s: %s\n' "${files[i]##*/}" "$summary"
  else
    printf 'FAIL %s: exit %d, %s\n' "${files[i]##*/}" "$rc" "${summary:-no summary}"
    failed+=("$i")
  fi
done

for i in "${failed[@]}"; do
  printf '\n===== %s =====\n' "${files[i]}"
  cat "$OUT/$i"
done
((${#failed[@]} == 0))
