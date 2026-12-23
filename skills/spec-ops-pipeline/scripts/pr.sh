#!/usr/bin/env bash
# Open and merge the PR of an approved task (needs `gh`; the Lead calls it per task).
#
# Usage:
#   pr.sh preflight [--into <branch>]
#       Can PRs be opened at all? gh installed and logged in, `origin` set, the target branch
#       exists on origin (`git ls-remote`: no local ref is updated; `open` fetches it itself).
#   pr.sh open <worktree> --title <title> --body-file <file> [--into <branch>] [--base <ref>]
#       Push the worktree's branch and open a PR into <branch>. Reuses an open PR for the
#       same branch, so re-running after an interruption is safe. The worktree must be clean
#       and hold at least one commit since its base; the base (default: the fork point
#       recorded by `worktree.sh create`/`integrate`, or --base) must already be on
#       origin/<branch> — otherwise the PR would carry commits nobody pushed.
#   pr.sh merge <pr-url|number> --method squash|merge|rebase [--timeout <seconds>]
#       Wait for the PR's checks, merge it, then delete the remote head branch once GitHub
#       says the PR is MERGED. A PR that is only queued is "merge-pending" (branch kept);
#       run merge again once it is MERGED: an already merged PR only loses its branch.
#       The branch is deleted only while its tip is still the PR's head commit; one with newer
#       commits (or an unreadable head commit) is kept, with a warning.
#       A "merged" line has "branch_deleted":true (the head branch is no longer on origin) or
#       false with a "reason" (still on origin, "cannot tell", or unknown head branch).
#       Never uses --admin and never bypasses branch protection. A PR without any checks is
#       merged after one retry.
#   pr.sh state <pr-url|number>
#       Report the PR's state (OPEN, MERGED or CLOSED) and head branch, e.g. to clean up a task
#       once the user merged its PR.
#
# <branch> defaults to origin's default branch (refs/remotes/origin/HEAD, else asked from origin).
# stdout is one JSON line; gh/git chatter goes to stderr. Exit: 0 = done, 1 = not done (the
# JSON says why: "ok":false / "state":"checks-failed"|"checks-timeout"|"merge-refused"|
# "merge-pending"|"unknown"), 2 = usage error.
# Env: SOP_PR_TIMEOUT (seconds to wait for checks, default 1800; 0 is rejected),
# SOP_PR_CHECKS_DELAY (seconds before re-asking a PR that reports no checks yet, or the
# merge state of a PR not MERGED yet after `gh pr merge`, default 20).
set -euo pipefail

die() { printf 'pr: %s\n' "$*" >&2; exit 2; }
warn() { printf 'pr: %s\n' "$*" >&2; }
usage() { awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$0"; }

json_escape() {
  local s=$1 i c hex
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/\\r}
  if [[ $s == *[[:cntrl:]]* ]]; then
    for ((i = 1; i < 32; i++)); do
      printf -v hex '%02x' "$i"; printf -v c "\\x$hex"
      s=${s//"$c"/\\u00$hex}
    done
  fi
  printf '%s' "$s"
}

# not_done <json-key> <value> <reason> [<extra json fields>]: print the JSON line, exit 1.
not_done() {
  printf '{"%s":%s,"reason":"%s"%s}\n' "$1" "$2" "$(json_escape "$3")" "${4:-}"
  exit 1
}

# default_into [<dir>]: prints the branch PRs go into, origin's default branch: the local
# refs/remotes/origin/HEAD, else what the remote itself reports for HEAD (many clones lack
# the former).
default_into() {
  local dir=${1:-.} ref
  ref=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [[ -z $ref ]]; then
    ref=$(git -C "$dir" ls-remote --symref origin HEAD 2>/dev/null |
      awk '$1 == "ref:" { sub(/^refs\/heads\//, "", $2); print $2; exit }' || true)
  fi
  printf '%s' "${ref#origin/}"
}

cmd_preflight() {
  local into=""
  while (($#)); do
    case $1 in
      --into) [[ $# -ge 2 ]] || die "--into needs a value"; into=$2; shift 2 ;;
      *) die "preflight: unknown argument: $1" ;;
    esac
  done
  [[ -n $into ]] || into=$(default_into)
  fail() { not_done ok false "$1" ",\"into\":\"$(json_escape "$into")\""; }
  command -v gh >/dev/null || fail "gh is not installed"
  gh auth status >/dev/null 2>&1 || fail "gh is not logged in"
  git remote get-url origin >/dev/null 2>&1 || fail "no 'origin' remote"
  [[ -n $into ]] || fail "cannot tell origin's default branch (pass --into)"
  git ls-remote --exit-code --heads origin "refs/heads/$into" >/dev/null 2>&1 ||
    fail "cannot find branch '$into' on origin"
  printf '{"ok":true,"into":"%s","reason":""}\n' "$(json_escape "$into")"
}

cmd_open() {
  local worktree=${1:-} title="" body_file="" into="" base="" branch git_dir count existing url
  [[ -n $worktree && $worktree != --* ]] || die "open: usage: pr.sh open <worktree> --title <t> --body-file <f>"
  shift
  while (($#)); do
    case $1 in
      --title) [[ $# -ge 2 ]] || die "--title needs a value"; title=$2; shift 2 ;;
      --body-file) [[ $# -ge 2 ]] || die "--body-file needs a value"; body_file=$2; shift 2 ;;
      --into) [[ $# -ge 2 ]] || die "--into needs a value"; into=$2; shift 2 ;;
      --base) [[ $# -ge 2 ]] || die "--base needs a value"; base=$2; shift 2 ;;
      *) die "open: unknown argument: $1" ;;
    esac
  done
  [[ -d $worktree ]] || die "open: not a directory: $worktree"
  [[ -n $title ]] || die "open: --title is required"
  [[ -r $body_file ]] || die "open: --body-file is not readable: ${body_file:-<unset>}"

  git_dir=$(git -C "$worktree" rev-parse --absolute-git-dir) || die "open: not a git worktree: $worktree"
  if [[ -z $base ]]; then
    [[ -r $git_dir/sop-base ]] || die "open: no recorded base in $git_dir (pass --base)"
    base=$(<"$git_dir/sop-base")
  fi
  branch=$(git -C "$worktree" symbolic-ref --quiet --short HEAD) || die "open: $worktree is on a detached HEAD"
  [[ -n $into ]] || into=$(default_into "$worktree")
  [[ -n $into ]] || die "open: cannot tell origin's default branch (pass --into)"

  fail() { not_done ok false "$1" ",\"branch\":\"$(json_escape "$branch")\",\"into\":\"$(json_escape "$into")\""; }
  git -C "$worktree" rev-parse --verify --quiet "$base^{commit}" >/dev/null ||
    die "open: base does not resolve to a commit: $base"
  [[ -z $(git -C "$worktree" status --porcelain) ]] || fail "dirty"
  count=$(git -C "$worktree" rev-list --count "$base..HEAD")
  ((count > 0)) || fail "nothing-to-pr"
  git -C "$worktree" fetch --quiet origin "$into" >&2 2>&1 || fail "cannot fetch origin/$into"
  git -C "$worktree" merge-base --is-ancestor "$base" "origin/$into" || fail "base-not-on-$into"
  git -C "$worktree" push --quiet -u origin "$branch" >&2 2>&1 || fail "push failed"

  existing=$(cd "$worktree" && gh pr view "$branch" --json url,state \
    --jq 'select(.state == "OPEN") | .url' 2>/dev/null || true)
  if [[ -n $existing ]]; then
    printf '{"ok":true,"pr":"%s","branch":"%s","into":"%s","reused":true}\n' \
      "$(json_escape "$existing")" "$(json_escape "$branch")" "$(json_escape "$into")"
    return
  fi
  url=$(cd "$worktree" && gh pr create --base "$into" --head "$branch" --title "$title" \
    --body-file "$body_file" | tail -n 1) || fail "gh pr create failed"
  [[ -n $url ]] || fail "gh pr create printed no URL"
  printf '{"ok":true,"pr":"%s","branch":"%s","into":"%s","reused":false}\n' \
    "$(json_escape "$url")" "$(json_escape "$branch")" "$(json_escape "$into")"
}

# wait_for_checks <pr> <timeout>: 0 = checks passed or none exist, 1 = failed, 124 = timed out.
wait_for_checks() {
  local pr=$1 timeout_s=$2 out rc attempt
  local -a runner=()
  command -v timeout >/dev/null && runner=(timeout "$timeout_s")
  out=$(mktemp)
  for attempt in 1 2; do
    rc=0
    ${runner[@]+"${runner[@]}"} gh pr checks "$pr" --watch --fail-fast --interval 15 >"$out" 2>&1 || rc=$?
    cat "$out" >&2
    if ((rc != 0)) && grep -qi 'no checks reported' "$out"; then
      # Checks register a moment after the push; ask again once, then treat it as "no CI".
      if ((attempt == 1)); then sleep "${SOP_PR_CHECKS_DELAY:-20}"; continue; fi
      rc=0
    fi
    break
  done
  rm -f "$out"
  return "$rc"
}

# pr_view <pr>: prints "<state> <head branch>".
pr_view() {
  gh pr view "$1" --json state,headRefName --jq '.state + " " + .headRefName' 2>/dev/null
}

# merged <pr> <method> <head>: GitHub says MERGED, so drop the remote head branch and report.
# The lease deletes it only while its tip is what the PR merged, so newer commits survive.
# When the push deleted nothing, origin itself says whether the branch is still there.
merged() {
  local head=$3 oid deleted=false reason="" kept="" rc=0 extra
  oid=$(gh pr view "$1" --json headRefOid --jq .headRefOid 2>/dev/null) || oid=""
  if [[ -z $head ]]; then
    warn "cannot tell the PR's head branch; no remote branch deleted"
    reason="cannot tell the PR's head branch"
  elif [[ -z $oid ]]; then
    # An empty lease value would mean "must not exist", so do not push at all.
    warn "cannot read the PR's head commit; kept remote branch $head"
    kept="still on origin: cannot read the PR's head commit"
  elif git push --quiet --force-with-lease="refs/heads/$head:$oid" origin ":refs/heads/$head" >&2 2>&1; then
    deleted=true
  else
    warn "did not delete remote branch $head (already gone, moved since the merge, or refused)"
    kept="still on origin: moved since the merge, or the deletion was refused"
  fi
  if [[ -n $kept ]]; then
    git ls-remote --exit-code --heads origin "refs/heads/$head" >/dev/null 2>&1 || rc=$?
    case $rc in
      0) reason=$kept ;;
      2) deleted=true ;;
      *) reason="cannot tell" ;;
    esac
  fi
  extra="\"branch_deleted\":$deleted"
  [[ $deleted == true ]] || extra+=",\"reason\":\"$(json_escape "$reason")\""
  printf '{"state":"merged","pr":"%s","method":"%s",%s}\n' "$(json_escape "$1")" "$2" "$extra"
}

cmd_merge() {
  local pr=${1:-} method="" timeout_s=${SOP_PR_TIMEOUT:-1800} rc=0 head="" merge_out view state=""
  [[ -n $pr && $pr != --* ]] || die "merge: usage: pr.sh merge <pr-url|number> --method squash|merge|rebase"
  shift
  while (($#)); do
    case $1 in
      --method) [[ $# -ge 2 ]] || die "--method needs a value"; method=$2; shift 2 ;;
      --timeout) [[ $# -ge 2 ]] || die "--timeout needs a value"; timeout_s=$2; shift 2 ;;
      *) die "merge: unknown argument: $1" ;;
    esac
  done
  case $method in squash|merge|rebase) ;; *) die "merge: --method must be squash, merge or rebase" ;; esac
  [[ $timeout_s =~ ^[0-9]+$ && $timeout_s =~ [1-9] ]] ||
    die "merge: timeout must be a positive number of seconds"

  fail() { not_done state "\"$1\"" "$2" ",\"pr\":\"$(json_escape "$pr")\""; }
  # Merged earlier (by the user or a merge queue): nothing to wait for or to merge.
  view=$(pr_view "$pr") || view=""
  read -r state head <<<"$view" || true
  if [[ $state == MERGED ]]; then
    merged "$pr" "$method" "$head"
    return
  fi

  wait_for_checks "$pr" "$timeout_s" || rc=$?
  ((rc != 124)) || fail checks-timeout "checks did not finish within ${timeout_s}s"
  ((rc == 0)) || fail checks-failed "a check failed"

  merge_out=$(gh pr merge "$pr" "--$method" 2>&1) || fail merge-refused "$(tail -n 1 <<<"$merge_out")"
  # Exit 0 may only mean "queued"; deleting the head branch would then close the PR.
  view=$(pr_view "$pr") || view=""
  if [[ ${view%% *} != MERGED ]]; then
    sleep "${SOP_PR_CHECKS_DELAY:-20}"
    view=$(pr_view "$pr") || view=""
  fi
  read -r state head <<<"$view" || true
  [[ $state == MERGED ]] ||
    fail merge-pending "gh pr merge succeeded but the PR is not reported MERGED; remote branch kept"
  merged "$pr" "$method" "$head"
}

cmd_state() {
  local pr=${1:-} out state head
  [[ -n $pr && $pr != --* && $# -eq 1 ]] || die "state: usage: pr.sh state <pr-url|number>"
  out=$(pr_view "$pr") ||
    not_done state '"unknown"' "gh cannot read the PR" ",\"pr\":\"$(json_escape "$pr")\""
  read -r state head <<<"$out"
  printf '{"state":"%s","pr":"%s","head":"%s"}\n' \
    "$(json_escape "$state")" "$(json_escape "$pr")" "$(json_escape "$head")"
}

case ${1:-} in
  preflight) shift; cmd_preflight "$@" ;;
  open) shift; cmd_open "$@" ;;
  merge) shift; cmd_merge "$@" ;;
  state) shift; cmd_state "$@" ;;
  -h|--help) usage ;;
  *) die "usage: pr.sh preflight|open|merge|state ... (see --help)" ;;
esac
