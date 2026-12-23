#!/usr/bin/env bash
# Tests for the isolation lib.sh provides, and for run_all.sh.  Run: bash tests/lib_test.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh

# child <script> [VAR=value ...]: a new bash that sources lib.sh under that environment.
child() {
  local script=$1
  shift
  env "$@" bash -c 'source "$1" || exit 1'$'\n'"$script" _ "$LIB"
}

section "docker"
mkdir -p "$WORK/recorder"
cat >"$WORK/recorder/docker" <<'EOF'
#!/bin/sh
echo "$*" >>"$RECORDER_LOG"
exit 0
EOF
chmod +x "$WORK/recorder/docker"
child '! docker ps' PATH="$WORK/recorder:$PATH" RECORDER_LOG="$WORK/recorder.log"; rc=$?
check_eq "docker ps fails in a test" "$rc" 0
check "the caller's docker is not called" test ! -e "$WORK/recorder.log"

out=$(child '
  mkdir -p "$WORK/later"
  printf "#!/bin/sh\necho later\n" >"$WORK/later/docker" && chmod +x "$WORK/later/docker"
  PATH="$WORK/later:$PATH" docker ps')
check_eq "a fake prepended after sourcing wins" "$out" later

section "environment"
child 'for v in GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE SOP_WORKTREE_ROOT SOP_COMPOSE_DOWN; do
    [[ -z ${!v+x} ]] || { echo "$v is still set" >&2; exit 1; }
  done' \
  GIT_DIR="$WORK/no-git-dir" GIT_INDEX_FILE="$WORK/no-index" GIT_WORK_TREE="$WORK/no-tree" \
  SOP_WORKTREE_ROOT="$WORK/no-root" SOP_COMPOSE_DOWN=0; rc=$?
check_eq "inherited GIT_* / SOP_* variables are unset" "$rc" 0

decoy=$(make_repo decoy)
head=$(git -C "$decoy" rev-parse HEAD)
child 'repo=$(make_repo inner) && git -C "$repo" rev-parse -q --verify HEAD >/dev/null' \
  GIT_DIR="$decoy/.git"; rc=$?
check_eq "make_repo works with a hostile GIT_DIR" "$rc" 0
check_eq "the repo GIT_DIR pointed at is untouched" "$(git -C "$decoy" rev-parse HEAD)" "$head"

section "abort"
# aborts <name> <output> <rc>: exit 1 and a single "abort:" line, so nothing ran afterwards.
aborts() {
  check_eq "$1: exit 1" "$3" 1
  check "$1: one abort: line only" test "${2%%:*}/$(wc -l <<<"$2")" = abort/1
}
out=$(child 'echo reached' TMPDIR="$WORK/no-such-dir" 2>&1); aborts "no temp dir" "$out" $?

mkdir -p "$WORK/badgit"
printf '#!/bin/sh\nexit 1\n' >"$WORK/badgit/git" && chmod +x "$WORK/badgit/git"
out=$(child 'echo reached' PATH="$WORK/badgit:$PATH" 2>&1); aborts "git config fails" "$out" $?

out=$(bash -c 'docker() { :; }; source "$1"; echo reached' _ "$LIB" 2>&1)
aborts "docker is not the stub" "$out" $?

section "run_all.sh"
RUN_ALL=$(dirname "$LIB")/run_all.sh
mkdir -p "$WORK/suite" "$WORK/runtmp"
printf 'source "%s"\ncheck "fine" true\nfinish\n' "$LIB" >"$WORK/suite/good_test.sh"
printf 'source "%s"\ncheck "broken-check" false\nfinish\n' "$LIB" >"$WORK/suite/bad_test.sh"
echo 'exit 0' >"$WORK/suite/silent_test.sh"
# run <file>...: the runner from another directory, with its own TMPDIR.
run() { (cd "$WORK/suite" && TMPDIR=$WORK/runtmp bash "$RUN_ALL" "$@" 2>&1); }

out=$(run good_test.sh); rc=$?
check_eq "a passing file: exit 0" "$rc" 0
check_eq "a passing file: one result line" "$out" "ok   good_test.sh: 1 passed, 0 failed"

out=$(run bad_test.sh good_test.sh); rc=$?
check_eq "a failing file: exit 1" "$rc" 1
check_eq "result lines keep the argument order" "$(head -n 2 <<<"$out")" \
  $'FAIL bad_test.sh: exit 1, 0 passed, 1 failed\nok   good_test.sh: 1 passed, 0 failed'
check "the failing file's output is shown" grep -q "FAIL broken-check" <<<"$out"
check "the passing file's output is not" bash -c '! grep -q "ok   fine" <<<"$1"' _ "$out"

out=$(run silent_test.sh); rc=$?
check_eq "a file without a summary: exit 1" "$rc" 1
check_eq "the runner removes its temp directory" "$(ls -A "$WORK/runtmp")" ""

finish
