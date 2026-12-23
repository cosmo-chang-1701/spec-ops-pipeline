#!/usr/bin/env bash
# Tests for the isolation lib.sh provides.  Run: bash tests/lib_test.sh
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

finish
