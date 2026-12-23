#!/usr/bin/env bash
# Tests for pr.sh (preflight, open, merge) with a fake `gh`.  Run: bash tests/pr_test.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
P=$SCRIPTS/pr.sh
W=$SCRIPTS/worktree.sh

# Fake gh: logs its arguments to $GH_LOG; behaviour comes from GH_* variables.
mkdir -p "$WORK/ghshim"
cat >"$WORK/ghshim/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$1 $2" in
  "auth status") [[ ${GH_AUTH:-ok} == fail ]] && exit 1; exit 0 ;;
  "pr view")
    case "$*" in
      *headRefOid*)
        [[ ${GH_OID:-} == fail ]] && exit 1
        if [[ -n ${GH_OID:-} ]]; then echo "$GH_OID"; else
          git -C "$GH_UP" rev-parse --verify -q "refs/heads/${GH_HEAD:-}"
        fi
        exit ;;
      *state,headRefName*)
        [[ ${GH_VIEW:-ok} == fail ]] && exit 1
        state=${GH_STATE:-OPEN}
        if [[ -e $GH_LOG.merged ]]; then
          case ${GH_AFTER:-merged} in
            merged) state=MERGED ;;
            late) # not yet on the first ask after the merge
              [[ -e $GH_LOG.asked ]] && state=MERGED
              : >"$GH_LOG.asked" ;;
            unreadable) exit 1 ;;
          esac
        fi
        printf '%s %s\n' "$state" "${GH_HEAD:-}"; exit 0 ;;
      *headRefName*) printf '%s\n' "${GH_HEAD:-}"; exit 0 ;;
      *) [[ -n ${GH_EXISTING_PR:-} ]] && { printf '%s\n' "$GH_EXISTING_PR"; exit 0; }; exit 1 ;;
    esac ;;
  "pr create") [[ ${GH_CREATE:-ok} == fail ]] && exit 1; echo "https://example.test/pull/7"; exit 0 ;;
  "pr checks")
    case ${GH_CHECKS:-pass} in
      pass) exit 0 ;;
      fail) echo "build  fail"; exit 1 ;;
      hang) exec sleep 10 ;;
      none) echo "no checks reported on the 'sop/task' branch"; exit 1 ;;
      none-then-pass)
        n=$(cat "$GH_LOG.n" 2>/dev/null || echo 0); echo $((n + 1)) >"$GH_LOG.n"
        if ((n == 0)); then echo "no checks reported on the 'sop/task' branch"; exit 1; fi
        exit 0 ;;
    esac ;;
  "pr merge")
    [[ ${GH_MERGE:-ok} == refuse ]] && { echo "Pull request is not mergeable"; exit 1; }
    : >"$GH_LOG.merged"; exit 0 ;;
esac
exit 0
SH
chmod +x "$WORK/ghshim/gh"
export GH_LOG=$WORK/gh.log
: >"$GH_LOG"
# pr <dir> [VAR=value...] -- <pr.sh args>: run pr.sh from <dir> with the fake gh first in PATH.
pr() {
  local dir=$1; shift
  local -a vars=()
  while [[ $1 != -- ]]; do vars+=("$1"); shift; done
  shift
  rm -f "$GH_LOG.merged" "$GH_LOG.asked"
  (cd "$dir" && env PATH="$WORK/ghshim:$PATH" SOP_PR_CHECKS_DELAY=0 "${vars[@]}" bash "$P" "$@")
}

std=$(make_repo std)
up=$WORK/std.up
export GH_UP=$up
body=$WORK/body.md
echo "pr body" >"$body"

section "preflight"
out=$(pr "$std" -- preflight); rc=$?
check_eq "ok: exit 0" "$rc" 0
check_eq "ok: into is origin's default branch" "$(json_get '["into"]' <<<"$out")" main
out=$(pr "$std" GH_AUTH=fail -- preflight); rc=$?
check_eq "gh not logged in: exit 1" "$rc" 1
check_eq "gh not logged in: reason" "$(json_get '["reason"]' <<<"$out")" "gh is not logged in"
mkdir -p "$WORK/nogh" && ln -sf "$REAL_GIT" "$WORK/nogh/git"   # a PATH without gh
out=$(cd "$std" && env PATH="$WORK/nogh" "$BASH" "$P" preflight); rc=$?
check_eq "no gh: exit 1" "$rc" 1
check_eq "no gh: ok is false" "$(json_get '["ok"]' <<<"$out")" False
git -C "$std" remote set-head origin -d >/dev/null   # a clone without refs/remotes/origin/HEAD
out=$(pr "$std" -- preflight); rc=$?
check_eq "no origin/HEAD: asks the remote" "$(json_get '["into"]' <<<"$out")" main
git -C "$std" remote set-head origin -a >/dev/null
git clone -q "$up" "$WORK/noorigin" && git -C "$WORK/noorigin" remote remove origin
out=$(pr "$WORK/noorigin" -- preflight); rc=$?
check_eq "no origin: exit 1" "$rc" 1
before=$(git -C "$std" rev-parse origin/main)
git -C "$up" commit -q --allow-empty -m "upstream moved"
pr "$std" -- preflight >/dev/null
check_eq "preflight leaves origin/<into> as it was (no fetch)" "$(git -C "$std" rev-parse origin/main)" "$before"
git -C "$std" fetch -q origin
out=$(pr "$std" -- preflight --into no-such-branch); rc=$?
check_eq "missing target branch: exit 1" "$rc" 1
check_eq "missing target branch: reason" "$(json_get '["reason"]' <<<"$out")" "cannot find branch 'no-such-branch' on origin"

section "open"
t=$(cd "$std" && bash "$W" create task 2>/dev/null | json_get '["worktree_path"]')
branch=sop/task
out=$(pr "$std" -- open "$t" --title "sop(task): x" --body-file "$body"); rc=$?
check_eq "no commit yet: exit 1" "$rc" 1
check_eq "no commit yet: reason" "$(json_get '["reason"]' <<<"$out")" nothing-to-pr
echo change >>"$t/a.txt"
out=$(pr "$std" -- open "$t" --title "sop(task): x" --body-file "$body"); rc=$?
check_eq "dirty worktree: exit 1" "$rc" 1
check_eq "dirty worktree: reason" "$(json_get '["reason"]' <<<"$out")" dirty
git -C "$t" commit -qam "sop(task): change"
: >"$GH_LOG"
out=$(pr "$std" -- open "$t" --title "sop(task): x" --body-file "$body"); rc=$?
check_eq "open: exit 0" "$rc" 0
check_eq "open: PR url" "$(json_get '["pr"]' <<<"$out")" https://example.test/pull/7
check_eq "open: not reused" "$(json_get '["reused"]' <<<"$out")" False
check "open: branch pushed to origin" git -C "$up" rev-parse --verify -q "refs/heads/$branch"
check "open: gh pr create --base main" grep -q -- "pr create --base main --head $branch" "$GH_LOG"
: >"$GH_LOG"
out=$(pr "$std" GH_EXISTING_PR=https://example.test/pull/3 -- open "$t" --title x --body-file "$body"); rc=$?
check_eq "existing PR: exit 0" "$rc" 0
check_eq "existing PR: reused" "$(json_get '["reused"]' <<<"$out")" True
check_eq "existing PR: url" "$(json_get '["pr"]' <<<"$out")" https://example.test/pull/3
check "existing PR: no gh pr create" bash -c "! grep -q 'pr create' '$GH_LOG'"

# A task whose base is a local commit nobody pushed.
echo local >>"$std/a.txt" && git -C "$std" commit -qam "local only"
t2=$(cd "$std" && bash "$W" create task-two 2>/dev/null | json_get '["worktree_path"]')
echo two >"$t2/two.txt" && git -C "$t2" add -A && git -C "$t2" commit -qm "sop(task-two): two"
out=$(pr "$std" -- open "$t2" --title x --body-file "$body"); rc=$?
check_eq "base not on origin: exit 1" "$rc" 1
check_eq "base not on origin: reason" "$(json_get '["reason"]' <<<"$out")" base-not-on-main
check "base not on origin: nothing pushed" bash -c "! git -C '$up' rev-parse --verify -q refs/heads/sop/task-two"
out=$(pr "$std" -- open "$t2" --title x --body-file "$body" --base origin/main); rc=$?
check_eq "--base override: exit 0" "$rc" 0
git -C "$std" reset -q --hard origin/main

git -C "$std" config remote.origin.pushurl "$WORK/no-such-repo"
: >"$GH_LOG"
out=$(pr "$std" -- open "$t" --title x --body-file "$body" 2>/dev/null); rc=$?
check_eq "push failure: exit 1" "$rc" 1
check_eq "push failure: reason" "$(json_get '["reason"]' <<<"$out")" "push failed"
check "push failure: gh not asked" bash -c "! grep -q 'pr ' '$GH_LOG'"
git -C "$std" config --unset remote.origin.pushurl
out=$(pr "$std" GH_CREATE=fail -- open "$t" --title x --body-file "$body"); rc=$?
check_eq "create failure: exit 1" "$rc" 1
check_eq "create failure: reason" "$(json_get '["reason"]' <<<"$out")" "gh pr create failed"
out=$(pr "$std" -- open "$t" --title x --body-file "$body" --base nope 2>"$WORK/err"); rc=$?
check_eq "bad --base: exit 2" "$rc" 2
check "bad --base: message" grep -q "does not resolve to a commit: nope" "$WORK/err"
sopbase=$(git -C "$t" rev-parse --absolute-git-dir)/sop-base
saved=$(<"$sopbase"); echo gone >"$sopbase"
pr "$std" -- open "$t" --title x --body-file "$body" >/dev/null 2>&1; rc=$?
check_eq "bad recorded base: exit 2" "$rc" 2
echo "$saved" >"$sopbase"

section "merge"
mergebr() { git -C "$up" rev-parse --verify -q "refs/heads/$branch" >/dev/null; }
# check_branch <label> <True|False> <reason|None>: branch_deleted and reason in $out.
check_branch() {
  check_eq "$1: branch_deleted" "$(json_get '["branch_deleted"]' <<<"$out")" "$2"
  check_eq "$1: branch reason" "$(json_get '.get("reason")' <<<"$out")" "$3"
}
moved="still on origin: moved since the merge, or the deletion was refused"
unreadable="still on origin: cannot read the PR's head commit"
: >"$GH_LOG"
out=$(pr "$std" GH_HEAD=$branch -- merge https://example.test/pull/7 --method squash); rc=$?
check_eq "checks pass: exit 0" "$rc" 0
check_eq "checks pass: merged" "$(json_get '["state"]' <<<"$out")" merged
check "checks pass: gh pr merge --squash" grep -q -- "pr merge https://example.test/pull/7 --squash" "$GH_LOG"
check "checks pass: no --admin / --delete-branch" bash -c "! grep -qE -- '--admin|--delete-branch' '$GH_LOG'"
check "checks pass: remote branch deleted" bash -c "! git -C '$up' rev-parse --verify -q refs/heads/$branch"
check_branch "checks pass" True None

git -C "$t" push -q -u origin "$branch"
: >"$GH_LOG"
out=$(pr "$std" GH_CHECKS=fail GH_HEAD=$branch -- merge 7 --method squash); rc=$?
check_eq "checks fail: exit 1" "$rc" 1
check_eq "checks fail: state" "$(json_get '["state"]' <<<"$out")" checks-failed
check "checks fail: no gh pr merge" bash -c "! grep -q 'pr merge' '$GH_LOG'"
check "checks fail: remote branch kept" mergebr

: >"$GH_LOG"; rm -f "$GH_LOG.n"
out=$(pr "$std" GH_CHECKS=none-then-pass GH_HEAD=$branch -- merge 7 --method rebase --timeout 60); rc=$?
check_eq "checks appear late: exit 0" "$rc" 0
check "checks appear late: asked twice" bash -c "[[ \$(grep -c 'pr checks' '$GH_LOG') -eq 2 ]]"
check "rebase method passed as --rebase" grep -q -- "pr merge 7 --rebase" "$GH_LOG"

git -C "$t" push -q -u origin "$branch"
: >"$GH_LOG"
out=$(pr "$std" GH_CHECKS=none GH_HEAD=$branch -- merge 7 --method merge); rc=$?
check_eq "no checks at all: merged anyway" "$rc" 0
check "no checks at all: gh pr merge --merge" grep -q -- "pr merge 7 --merge" "$GH_LOG"

git -C "$t" push -q -u origin "$branch"
out=$(pr "$std" GH_MERGE=refuse GH_HEAD=$branch -- merge 7 --method squash); rc=$?
check_eq "merge refused: exit 1" "$rc" 1
check_eq "merge refused: state" "$(json_get '["state"]' <<<"$out")" merge-refused
check_eq "merge refused: gh's reason" "$(json_get '["reason"]' <<<"$out")" "Pull request is not mergeable"
check "merge refused: remote branch kept" mergebr

git -C "$t" push -q -u origin "$branch"
: >"$GH_LOG"
out=$(pr "$std" GH_AFTER=open GH_HEAD=$branch -- merge 7 --method squash); rc=$?
check_eq "merge queued: exit 1" "$rc" 1
check_eq "merge queued: state" "$(json_get '["state"]' <<<"$out")" merge-pending
check_eq "merge queued: pr" "$(json_get '["pr"]' <<<"$out")" 7
check "merge queued: remote branch kept" mergebr
check "merge queued: state asked twice after merge" bash -c "[[ \$(sed -n '/^pr merge/,\$p' '$GH_LOG' | grep -c 'state,headRefName') -eq 2 ]]"
out=$(pr "$std" GH_AFTER=unreadable GH_HEAD=$branch -- merge 7 --method squash); rc=$?
check_eq "state unreadable after merge: merge-pending" "$(json_get '["state"]' <<<"$out")" merge-pending
check "state unreadable after merge: remote branch kept" mergebr
out=$(pr "$std" GH_AFTER=late GH_HEAD=$branch -- merge 7 --method squash); rc=$?
check_eq "merged on second ask: exit 0" "$rc" 0
check "merged on second ask: remote branch deleted" bash -c "! git -C '$up' rev-parse --verify -q refs/heads/$branch"

git -C "$t" push -q -u origin "$branch"
: >"$GH_LOG"
out=$(pr "$std" GH_STATE=MERGED GH_CHECKS=fail GH_MERGE=refuse GH_HEAD=$branch -- merge 7 --method squash); rc=$?
check_eq "already merged: exit 0" "$rc" 0
check_eq "already merged: state" "$(json_get '["state"]' <<<"$out")" merged
check "already merged: no checks, no merge" bash -c "! grep -qE 'pr (checks|merge)' '$GH_LOG'"
check "already merged: remote branch deleted" bash -c "! git -C '$up' rev-parse --verify -q refs/heads/$branch"
check_branch "already merged" True None
out=$(pr "$std" GH_STATE=MERGED GH_HEAD=$branch -- merge 7 --method squash 2>/dev/null); rc=$?
check_eq "already merged, branch gone: exit 0" "$rc" 0
check_branch "already merged, branch gone" True None
out=$(pr "$std" GH_STATE=MERGED GH_OID=fail GH_HEAD=$branch -- merge 7 --method squash 2>/dev/null)
check_branch "unreadable head commit, branch gone" True None

git -C "$t" push -q -u origin "$branch"
oid=$(git -C "$t" rev-parse HEAD)
newer=$(git -C "$up" commit-tree -p "$branch" -m "after the merge" "$branch^{tree}")
git -C "$up" update-ref "refs/heads/$branch" "$newer"
out=$(pr "$std" GH_STATE=MERGED GH_OID=$oid GH_HEAD=$branch -- merge 7 --method squash 2>"$WORK/err"); rc=$?
check_eq "newer commits: exit 0" "$rc" 0
check_eq "newer commits: merged" "$(json_get '["state"]' <<<"$out")" merged
check_eq "newer commits: branch and commit kept" "$(git -C "$up" rev-parse "refs/heads/$branch")" "$newer"
check "newer commits: warning" grep -q "did not delete remote branch $branch" "$WORK/err"
check_branch "newer commits" False "$moved"
out=$(pr "$std" GH_STATE=MERGED GH_OID=fail GH_HEAD=$branch -- merge 7 --method squash 2>"$WORK/err"); rc=$?
check_eq "unreadable head commit: exit 0" "$rc" 0
check "unreadable head commit: branch kept" mergebr
check "unreadable head commit: warning" grep -q "cannot read the PR's head commit" "$WORK/err"
check_branch "unreadable head commit" False "$unreadable"
out=$(pr "$std" GH_STATE=MERGED -- merge 7 --method squash 2>"$WORK/err"); rc=$?
check_eq "no head branch: exit 0" "$rc" 0
check "no head branch: warning" grep -q "cannot tell the PR's head branch" "$WORK/err"
check_branch "no head branch" False "cannot tell the PR's head branch"
url=$(git -C "$std" config remote.origin.url)
git -C "$std" config remote.origin.url "$WORK/no-such-repo"
out=$(pr "$std" GH_STATE=MERGED GH_OID=$oid GH_HEAD=$branch -- merge 7 --method squash 2>/dev/null); rc=$?
check_eq "origin unreachable: exit 0" "$rc" 0
check_eq "origin unreachable: merged" "$(json_get '["state"]' <<<"$out")" merged
check_branch "origin unreachable" False "cannot tell"
git -C "$std" config remote.origin.url "$url"
git -C "$up" update-ref -d "refs/heads/$branch"

git -C "$t" push -q -u origin "$branch"
: >"$GH_LOG"
out=$(pr "$std" GH_CHECKS=hang GH_HEAD=$branch -- merge 7 --method squash --timeout 1); rc=$?
check_eq "checks timeout: exit 1" "$rc" 1
check_eq "checks timeout: state" "$(json_get '["state"]' <<<"$out")" checks-timeout
check "checks timeout: no gh pr merge" bash -c "! grep -q 'pr merge' '$GH_LOG'"

: >"$GH_LOG"
pr "$std" -- merge 7 --method squash --timeout 0 >/dev/null 2>&1; rc=$?
check_eq "--timeout 0: exit 2" "$rc" 2
pr "$std" SOP_PR_TIMEOUT=0 -- merge 7 --method squash >/dev/null 2>&1; rc=$?
check_eq "SOP_PR_TIMEOUT=0: exit 2" "$rc" 2
check "timeout 0: gh not called" bash -c "[[ ! -s '$GH_LOG' ]]"

pr "$std" -- merge 7 --method ff >/dev/null 2>&1; rc=$?
check_eq "invalid --method: exit 2" "$rc" 2
pr "$std" -- merge >/dev/null 2>&1; rc=$?
check_eq "merge without a PR: exit 2" "$rc" 2
pr "$std" -- bogus >/dev/null 2>&1; rc=$?
check_eq "unknown command: exit 2" "$rc" 2

section "state"
out=$(pr "$std" GH_STATE=MERGED GH_HEAD=sop/task -- state 7); rc=$?
check_eq "merged PR: exit 0" "$rc" 0
check_eq "merged PR: state" "$(json_get '["state"]' <<<"$out")" MERGED
check_eq "merged PR: head" "$(json_get '["head"]' <<<"$out")" sop/task
out=$(pr "$std" GH_HEAD=sop/task -- state 7)
check_eq "open PR: state" "$(json_get '["state"]' <<<"$out")" OPEN
out=$(pr "$std" GH_VIEW=fail -- state 7); rc=$?
check_eq "gh cannot read the PR: exit 1" "$rc" 1
check_eq "gh cannot read the PR: state unknown" "$(json_get '["state"]' <<<"$out")" unknown
pr "$std" -- state >/dev/null 2>&1; rc=$?
check_eq "state without a PR: exit 2" "$rc" 2

section "help"
help=$(bash "$P" --help); rc=$?
check_eq "--help: exit 0" "$rc" 0
check_eq "--help: the whole comment header" "$help" "$(sed -n '2,/^set -euo/{/^#/!d;s/^# \{0,1\}//;p}' "$P")"
check "--help: last header line" grep -q "default 20)" <<<"$help"

finish
