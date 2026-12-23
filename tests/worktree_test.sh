#!/usr/bin/env bash
# Tests for worktree.sh (config, status, provision) and wt.sh.  Run: bash tests/worktree_test.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
W=$SCRIPTS/worktree.sh
WT=$SCRIPTS/wt.sh
# git -C "" means the current directory, so stop if `worktree.sh create` gave no path.
need_path() { [[ -n $1 ]] || { echo "abort: worktree.sh create returned no path" >&2; exit 1; }; }

section "config: offer_bare_migration"
std=$(make_repo std)
check_eq "standard repo: offered" "$(cd "$std" && bash "$W" config | json_get '["offer_bare_migration"]')" True
mkdir -p "$std/.agents" && echo '{"offerBareLayout": false}' >"$std/.agents/spec-ops-pipeline.json"
check_eq "offerBareLayout false: not offered" \
  "$(cd "$std" && bash "$W" config | json_get '["offer_bare_migration"]')" False

repo=$(make_repo bare)
(cd "$repo" && echo SECRET=1 >.env && bash "$SCRIPTS/migrate_to_bare.sh" --apply >/dev/null 2>&1)
check_eq "bare layout: not offered" "$(cd "$repo" && bash "$W" config | json_get '["offer_bare_migration"]')" False

section "config: repo config found from the container root"
mkdir -p "$repo/main/.agents" && echo '{"maxParallel": 2}' >"$repo/main/.agents/spec-ops-pipeline.json"
check_eq "maxParallel read from main/.agents/spec-ops-pipeline.json" \
  "$(cd "$repo" && bash "$W" config | json_get '["max_parallel"]')" 2
rm -r "$repo/main/.agents"

section "config: autoMergeRisk / mergeMethod"
cfg_get() { (cd "$std" && bash "$W" config | json_get "$1"); }
risk_get() { (cd "$std" && env "$@" bash "$W" config | json_get '["auto_merge_risk"]'); }
cfgfile=$std/.agents/spec-ops-pipeline.json
check_eq "autoMergeRisk defaults to L, M" "$(cfg_get '["auto_merge_risk"]')" "['L', 'M']"
check_eq "mergeMethod defaults to squash" "$(cfg_get '["merge_method"]')" squash
echo '{"autoMergeRisk": ["H", "L"], "mergeMethod": "rebase"}' >"$cfgfile"
check_eq "autoMergeRisk read from the config (ordered)" "$(cfg_get '["auto_merge_risk"]')" "['L', 'H']"
check_eq "mergeMethod read from the config" "$(cfg_get '["merge_method"]')" rebase
check_eq "SOP_AUTO_MERGE_RISK wins over the config" "$(risk_get SOP_AUTO_MERGE_RISK=M)" "['M']"
check_eq "SOP_AUTO_MERGE_RISK=none" "$(risk_get SOP_AUTO_MERGE_RISK=none)" "[]"
check_eq "SOP_MERGE_METHOD wins over the config" \
  "$(cd "$std" && SOP_MERGE_METHOD=merge bash "$W" config | json_get '["merge_method"]')" merge
(cd "$std" && SOP_AUTO_MERGE_RISK=X bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "invalid SOP_AUTO_MERGE_RISK: exit 2" "$rc" 2
echo '{"autoMergeRisk": "L"}' >"$cfgfile"
(cd "$std" && bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "autoMergeRisk not a list: exit 2" "$rc" 2
echo '{"mergeMethod": "ff"}' >"$cfgfile"
(cd "$std" && bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "invalid mergeMethod in the config: exit 2" "$rc" 2

section "config: removed autoMerge"
echo '{"autoMerge": "manual"}' >"$cfgfile"
err=$(cd "$std" && bash "$W" config 2>&1 >/dev/null); rc=$?
check_eq "deciding autoMerge in the repo config: exit 2" "$rc" 2
check "removed autoMerge: names the file and the replacement" \
  bash -c 'grep -qF "$1" <<<"$2" && grep -qF autoMergeRisk <<<"$2"' _ "$cfgfile" "$err"
echo '{"autoMerge": "manual", "autoMergeRisk": ["L"]}' >"$cfgfile"
err=$(cd "$std" && bash "$W" config 2>&1 >/dev/null); rc=$?
check_eq "autoMerge next to autoMergeRisk: exit 0" "$rc" 0
check "autoMerge next to autoMergeRisk: warned" grep -q "removed and is ignored" <<<"$err"
check_eq "autoMerge next to autoMergeRisk: autoMergeRisk applies" "$(cfg_get '["auto_merge_risk"]')" "['L']"
echo '{}' >"$cfgfile"
(cd "$std" && SOP_AUTO_MERGE=manual bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "deciding SOP_AUTO_MERGE: exit 2" "$rc" 2
check_eq "SOP_AUTO_MERGE_RISK outranks SOP_AUTO_MERGE" \
  "$(cd "$std" && SOP_AUTO_MERGE=manual SOP_AUTO_MERGE_RISK=none bash "$W" config 2>/dev/null | json_get '["auto_merge_risk"]')" "[]"
echo '{"autoMerge": "all"}' >"$cfgfile"
check_eq "SOP_AUTO_MERGE_RISK outranks a file's autoMerge" \
  "$(cd "$std" && SOP_AUTO_MERGE_RISK=L bash "$W" config 2>/dev/null | json_get '["auto_merge_risk"]')" "['L']"
echo '{"autoMergeRisk": 3' >"$cfgfile"
err=$(cd "$std" && bash "$W" config 2>&1 >/dev/null); rc=$?
check_eq "unparsable config: exit 2" "$rc" 2
check "unparsable config: one-line error, no traceback" bash -c '! grep -q Traceback <<<"$1"' _ "$err"
echo '{}' >"$cfgfile"

section "config: autoCleanup"
check_eq "autoCleanup defaults to true" "$(cfg_get '["auto_cleanup"]')" True
echo '{"autoCleanup": false}' >"$cfgfile"
check_eq "autoCleanup read from the config" "$(cfg_get '["auto_cleanup"]')" False
check_eq "SOP_AUTO_CLEANUP=1 wins over the config" \
  "$(cd "$std" && SOP_AUTO_CLEANUP=1 bash "$W" config | json_get '["auto_cleanup"]')" True
(cd "$std" && SOP_AUTO_CLEANUP=yes bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "invalid SOP_AUTO_CLEANUP: exit 2" "$rc" 2
echo '{"autoCleanup": "no"}' >"$cfgfile"
(cd "$std" && bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "autoCleanup not a bool: exit 2" "$rc" 2

section "config: user config"
userfile=$XDG_CONFIG_HOME/spec-ops-pipeline/config.json
mkdir -p "$(dirname "$userfile")"
echo '{"autoMergeRisk": ["L"], "mergeMethod": "merge", "maxParallel": 6, "autoCleanup": false,
  "defaultBase": "nope"}' >"$userfile"
echo '{"offerBareLayout": false}' >"$cfgfile"
check_eq "user config found" "$(cfg_get '["user_config_file"]')" "$userfile"
check_eq "autoMergeRisk from the user config" "$(cfg_get '["auto_merge_risk"]')" "['L']"
check_eq "maxParallel from the user config" "$(cfg_get '["max_parallel"]')" 6
check_eq "autoCleanup from the user config" "$(cfg_get '["auto_cleanup"]')" False
check_eq "repo-only keys ignored in the user config" "$(cfg_get '["default_base"]')" HEAD
echo '{"offerBareLayout": false, "autoMergeRisk": ["L", "M", "H"]}' >"$cfgfile"
check_eq "repo config wins over the user config" "$(cfg_get '["auto_merge_risk"]')" "['L', 'M', 'H']"
check_eq "other user keys still apply" "$(cfg_get '["merge_method"]')" merge
echo '{"offerBareLayout": false, "autoMerge": "manual"}' >"$cfgfile"
(cd "$std" && bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "repo autoMerge outranks the user's autoMergeRisk: exit 2" "$rc" 2
echo '{"offerBareLayout": false}' >"$cfgfile"
echo '{"autoMergeRisk": ["L"], "autoMerge": "all"}' >"$userfile"
check_eq "user autoMerge beside autoMergeRisk: ignored" "$(cfg_get '["auto_merge_risk"]')" "['L']"
echo '{"mergeMethod": "ff"}' >"$userfile"
err=$(cd "$std" && bash "$W" config 2>&1 >/dev/null)
check "invalid value names the user config" grep -qF "$userfile" <<<"$err"
check_eq "SOP_USER_CONFIG overrides the path" \
  "$(cd "$std" && SOP_USER_CONFIG=$cfgfile bash "$W" config | json_get '["user_config_file"]')" "$cfgfile"
(cd "$std" && SOP_USER_CONFIG=$WORK/missing.json bash "$W" config >/dev/null 2>&1); rc=$?
check_eq "unreadable SOP_USER_CONFIG: exit 2" "$rc" 2
rm -r "$XDG_CONFIG_HOME"
echo '{"offerBareLayout": false}' >"$cfgfile"

section "status"
(cd "$repo" && bash "$W" create clean-task >/dev/null 2>&1 && bash "$W" create dirty-task >/dev/null 2>&1)
check "create provisioned .env" test -f "$repo/sop/clean-task/.env"
echo change >>"$repo/sop/dirty-task/a.txt"
echo new >"$repo/sop/dirty-task/new.txt"
out=$(cd "$repo" && bash "$W" status)
line() { grep "\"slug\":\"$1\"" <<<"$out"; }
check_eq "clean task is clean" "$(line clean-task | json_get '["state"]')" clean
check_eq "dirty task is dirty" "$(line dirty-task | json_get '["state"]')" dirty
check_eq "dirty task: 1 unstaged" "$(line dirty-task | json_get '["unstaged"]')" 1
check_eq "dirty task: 1 untracked" "$(line dirty-task | json_get '["untracked"]')" 1
check_eq "base recorded" "$(line clean-task | json_get '["base"]')" "$(git -C "$repo/main" rev-parse origin/main)"
check_eq "ahead_of_base 0" "$(line clean-task | json_get '["ahead_of_base"]')" 0
check "main worktree not listed" bash -c "! grep -q '\"branch\":\"main\"' <<<'$out'"
(cd "$repo" && bash "$W" status --check >/dev/null); rc=$?
check_eq "--check with a dirty task: exit 1" "$rc" 1
rm -rf "$repo/sop/clean-task"
check_eq "deleted worktree dir is missing" \
  "$(cd "$repo" && bash "$W" status | grep '"clean-task"' | json_get '["state"]')" missing
git -C "$repo/main" worktree prune

section "provision"
rm -f "$repo/sop/dirty-task/.env"
out=$(cd "$repo" && bash "$W" provision sop/dirty-task 2>/dev/null)
check ".env provisioned into an existing worktree" test -f "$repo/sop/dirty-task/.env"
check "provision reports it" grep -q 'copy:.env' <<<"$out"
(cd "$repo" && bash "$W" provision main >/dev/null 2>&1); rc=$?
check_eq "source worktree refused" "$rc" 2
(cd "$repo" && bash "$W" provision "$WORK" >/dev/null 2>&1); rc=$?
check_eq "foreign directory refused" "$rc" 2

section "wt.sh"
git -C "$repo/main" branch local-branch
git -C "$WORK/bare.up" branch remote-branch && git -C "$repo/main" fetch -q origin
(cd "$repo" && bash "$WT" add feat/new >/dev/null 2>&1); rc=$?
check_eq "add new branch" "$rc" 0
check_eq "new branch starts at origin/main" "$(git -C "$repo/feat/new" rev-parse HEAD)" "$(git -C "$repo/main" rev-parse origin/main)"
check "new branch has no upstream" bash -c "! git -C '$repo/feat/new' rev-parse @{u}"
check "new worktree provisioned" test -f "$repo/feat/new/.env"
(cd "$repo" && bash "$WT" add local-branch >/dev/null 2>&1)
check_eq "existing local branch checked out" "$(git -C "$repo/local-branch" branch --show-current)" local-branch
(cd "$repo" && bash "$WT" add remote-branch >/dev/null 2>&1)
check_eq "remote-only branch tracks origin" "$(git -C "$repo/remote-branch" rev-parse --abbrev-ref @{u})" origin/remote-branch
(cd "$repo" && bash "$WT" add sop/x >/dev/null 2>&1); rc=$?
check_eq "sop/ branch refused" "$rc" 2
(cd "$repo/feat/new" && bash "$WT" st --check >/dev/null); rc=$?
check_eq "status --check with a dirty spec-ops-pipeline task: exit 1" "$rc" 1
check "status -s lists feat/new" bash -c "cd '$repo' && bash '$WT' st -s | grep -q '^CLEAN   feat/new'"
echo x >"$repo/feat/new/x.txt"
(cd "$repo" && bash "$WT" remove feat/new >/dev/null 2>&1); rc=$?
check_eq "remove dirty worktree refused" "$rc" 2
(cd "$repo" && bash "$WT" remove feat/new --force >/dev/null 2>&1)
check "remove --force drops worktree and empty feat/" test ! -e "$repo/feat"
check "branch kept after remove" git -C "$repo/main" show-ref --verify refs/heads/feat/new
(cd "$repo" && bash "$WT" remove main >/dev/null 2>&1); rc=$?
check_eq "default-branch worktree refused" "$rc" 2
(cd "$std" && bash "$WT" list >/dev/null 2>&1); rc=$?
check_eq "standard layout refused" "$rc" 2

section "wt.sh link-config"
mkdir -p "$repo/main/.claude/skills" && echo agents >"$repo/main/AGENTS.md" && echo mine >"$repo/main/CLAUDE.md"
echo root >"$repo/CLAUDE.md"
(cd "$repo/main" && bash "$WT" link-config >/dev/null 2>&1); rc=$?
check_eq "link-config exits 0" "$rc" 0
check_eq ".claude linked relative to the root" "$(readlink "$repo/.claude")" main/.claude
check_eq "AGENTS.md linked" "$(readlink "$repo/AGENTS.md")" main/AGENTS.md
check_eq "real CLAUDE.md at the root left as is" "$(cat "$repo/CLAUDE.md")" root
check "nothing linked for config main/ lacks" test ! -e "$repo/.gemini" -a ! -L "$repo/.gemini"
check "second run reports up to date" bash -c "cd '$repo' && bash '$WT' link-config | grep -q 'up to date'"
rm "$repo/.claude" && ln -s old/.claude "$repo/.claude"
(cd "$repo" && bash "$WT" link-config >/dev/null 2>&1)
check_eq "dangling link re-pointed" "$(readlink "$repo/.claude")" main/.claude
rm "$repo/main/AGENTS.md"
(cd "$repo" && bash "$WT" link-config >/dev/null 2>&1)
check "link removed once main/ has no AGENTS.md" test ! -L "$repo/AGENTS.md"
rm -r "$repo/.claude" "$repo/CLAUDE.md" "$repo/main/.claude" "$repo/main/CLAUDE.md"

section "rundir"
out=$(cd "$repo/sop/dirty-task" && bash "$W" rundir)
rd=$(json_get '["run_dir"]' <<<"$out")
check_eq "run dir in the git common dir" "$rd" "$(git -C "$repo/main" rev-parse --path-format=absolute --git-common-dir)/sop-run"
check_eq "same run dir from the source worktree" "$(cd "$repo/main" && bash "$W" rundir | json_get '["run_dir"]')" "$rd"
check "logs dir created" test -d "$rd/logs"
check_eq "no state yet" "$(json_get '["has_state"]' <<<"$out")" False
echo '{}' >"$rd/state.json"
check_eq "state detected" "$(cd "$repo" && bash "$W" rundir | json_get '["has_state"]')" True
check_eq "source worktree stays clean" "$(git -C "$repo/main" status --porcelain)" ""
arch=$(cd "$repo" && bash "$W" rundir --archive | json_get '["archived"]')
check "archived run dir keeps state" test -f "$arch/state.json"
check "run dir gone after archive" test ! -e "$rd"
(cd "$repo" && bash "$W" rundir --archive >/dev/null 2>&1); rc=$?
check_eq "archive without a run dir: exit 2" "$rc" 2

section "standard layout lifecycle still works (regression)"
rm -r "$std/.agents"
t=$(cd "$std" && bash "$W" create task-one 2>/dev/null | json_get '["worktree_path"]')
need_path "$t"
check_eq "task worktree at <parent>/worktrees/<repo>/<slug>" "$t" "$WORK/worktrees/std/task-one"
echo change >>"$t/a.txt"
printf 'a.txt\n' >"$WORK/whitelist"
check "check_scope passes for a whitelisted change" bash "$SCRIPTS/check_scope.sh" "$t" "$WORK/whitelist"
git -C "$t" commit -qam "sop(task-one): change"
(cd "$std" && bash "$W" integrate 1 --base HEAD sop/task-one >/dev/null 2>&1); rc=$?
check_eq "integrate exits 0" "$rc" 0
check_eq "status lists task and stage" "$(cd "$std" && bash "$W" status | python3 -c 'import json,sys; print(sorted({json.loads(l)["kind"] for l in sys.stdin}))')" \
  "['stage', 'task']"
(cd "$std" && bash "$W" remove --stage 1 >/dev/null 2>&1 && bash "$W" remove task-one >/dev/null 2>&1); rc=$?
check_eq "remove stage and task" "$rc" 0
check_eq "no spec-ops-pipeline worktrees left" "$(cd "$std" && bash "$W" list)" ""

section "remove --pr-merged"
t=$(cd "$std" && bash "$W" create squashed 2>/dev/null | json_get '["worktree_path"]')
need_path "$t"
echo squashed >>"$t/a.txt" && git -C "$t" commit -qam squashed
(cd "$std" && bash "$W" remove squashed >/dev/null 2>&1)
check "unmerged branch kept without --pr-merged" git -C "$std" show-ref --verify -q refs/heads/sop/squashed
t=$(cd "$std" && git worktree add -q "$WORK/sq2" sop/squashed && echo "$WORK/sq2")
need_path "$t"
echo dirty >>"$t/a.txt"
(cd "$std" && bash "$W" remove squashed --pr-merged >/dev/null 2>&1); rc=$?
check_eq "--pr-merged still refuses a dirty worktree" "$rc" 2
git -C "$t" checkout -q -- a.txt
(cd "$std" && bash "$W" remove squashed --pr-merged >/dev/null 2>&1); rc=$?
check_eq "--pr-merged exits 0" "$rc" 0
check "--pr-merged deletes the unmerged branch" bash -c "! git -C '$std' show-ref --verify -q refs/heads/sop/squashed"

section "sync"
sync_json() { (cd "$std" && bash "$W" sync 2>/dev/null); }
out=$(sync_json); rc=$?
check_eq "up to date: exit 0" "$rc" 0
check_eq "up to date: not updated" "$(json_get '["updated"]' <<<"$out")" False
up=$WORK/std.up
echo three >>"$up/a.txt" && git -C "$up" commit -qam three
new=$(git -C "$up" rev-parse HEAD)
echo untracked >"$std/scratch.txt"
out=$(sync_json); rc=$?
check_eq "behind upstream: exit 0" "$rc" 0
check_eq "behind upstream: fast-forwarded" "$(git -C "$std" rev-parse HEAD)" "$new"
check_eq "behind upstream: updated" "$(json_get '["updated"]' <<<"$out")" True
check "untracked files kept" test -f "$std/scratch.txt"
rm "$std/scratch.txt"
echo four >>"$up/a.txt" && git -C "$up" commit -qam four
echo dirty >>"$std/a.txt"
out=$(sync_json); rc=$?
check_eq "tracked changes: exit 1" "$rc" 1
check_eq "tracked changes: reason" "$(json_get '["reason"]' <<<"$out")" "uncommitted changes"
check_eq "tracked changes: HEAD unchanged" "$(git -C "$std" rev-parse HEAD)" "$new"
git -C "$std" checkout -q -- a.txt
echo local >>"$std/b.txt" && git -C "$std" add b.txt && git -C "$std" commit -qm local
out=$(sync_json); rc=$?
check_eq "local commits: exit 1" "$rc" 1
check_eq "local commits: reason" "$(json_get '["reason"]' <<<"$out")" "local commits not on origin"
git -C "$std" reset -q --hard "$new"
git -C "$std" checkout -q --detach
out=$(sync_json); rc=$?
check_eq "detached HEAD: exit 1" "$rc" 1
git -C "$std" checkout -q main
(cd "$std" && bash "$W" sync extra >/dev/null 2>&1); rc=$?
check_eq "sync with an argument: exit 2" "$rc" 2
bare_out=$(cd "$repo" && bash "$W" sync 2>/dev/null); rc=$?
check_eq "bare layout: syncs the default-branch worktree" "$rc" 0
check_eq "bare layout: worktree is main/" "$(json_get '["worktree"]' <<<"$bare_out")" "$repo/main"

section "remove: docker compose down"
# Fake docker: logs "<cwd>|<args>", prints $DOCKER_ROWS for `ps`, exits $DOCKER_DOWN_RC for `compose`.
mkdir -p "$WORK/dockershim"
cat >"$WORK/dockershim/docker" <<'SH'
#!/usr/bin/env bash
# State files: DOCKER_ROWS (ps rows "project<TAB>working_dir"), DOCKER_NETS (JSON array of
# networks: Name, Labels, IPAM), DOCKER_NETC ("network<TAB>container id" attachments),
# DOCKER_POOLS (JSON for `info`, absent = null), DOCKER_COMPOSE_CFG (JSON for `compose config`,
# absent = it fails). DOCKER_INFO_RC / DOCKER_NETRM_RC force failures, DOCKER_INFO_SLEEP a hang.
printf '%s|%s\n' "$PWD" "$*" >>"$DOCKER_LOG"
proj="" net="" quiet=0 fmt=0
for a in "$@"; do
  case $a in
    label=com.docker.compose.project=*) proj=${a#label=com.docker.compose.project=} ;;
    network=*) net=${a#network=} ;;
    -q) quiet=1 ;;
    --format) fmt=1 ;;
  esac
done
case $1 in
  ps)
    [[ -z ${DOCKER_PS_SLEEP:-} ]] || exec sleep "$DOCKER_PS_SLEEP"
    if [[ -n $net ]]; then awk -F'\t' -v n="$net" '$1 == n { print $2 }' "$DOCKER_NETC" 2>/dev/null
    elif [[ -n $proj ]]; then awk -F'\t' -v p="$proj" '$1 == p { print "cid" NR }' "$DOCKER_ROWS" 2>/dev/null
    else cat "$DOCKER_ROWS" 2>/dev/null
    fi
    exit 0 ;;
  info)
    [[ -z ${DOCKER_INFO_SLEEP:-} ]] || exec sleep "$DOCKER_INFO_SLEEP"
    [[ ${DOCKER_INFO_RC:-0} -eq 0 ]] || exit "$DOCKER_INFO_RC"
    cat "$DOCKER_POOLS" 2>/dev/null || echo null ;;
  network)
    case $2 in
      ls)
        [[ ${DOCKER_NETLS_RC:-0} -eq 0 ]] || { echo "ls boom" >&2; exit "$DOCKER_NETLS_RC"; }
        grep -o '"Name": "[^"]*", "Labels": {[^}]*}' "$DOCKER_NETS" |
          { if [[ -n $proj ]]; then grep -F "\"com.docker.compose.project\": \"$proj\"}"; else cat; fi; } |
          sed 's/^"Name": "\([^"]*\)".*/\1/' ;;
      inspect)
        if [[ ${DOCKER_NETINSPECT_RC:-0} -ne 0 || ( -e $DOCKER_NETS.rmd && -n ${DOCKER_INSPECT_RC_AFTER_RM:-} ) ]]; then
          echo "inspect boom" >&2; exit "${DOCKER_NETINSPECT_RC:-$DOCKER_INSPECT_RC_AFTER_RM}"
        fi
        if [[ -n ${DOCKER_INSPECT_RAW:-} ]]; then printf '%s\n' "$DOCKER_INSPECT_RAW"; else cat "$DOCKER_NETS"; fi ;;
      rm)
        [[ ${DOCKER_NETRM_RC:-0} -eq 0 ]] || exit "$DOCKER_NETRM_RC"
        : >"$DOCKER_NETS.rmd"
        python3 -c 'import json,sys
f = sys.argv[2]
d = [n for n in json.load(open(f)) if n["Name"] != sys.argv[1]]
json.dump(d, open(f, "w"))' "$3" "$DOCKER_NETS" ;;
    esac ;;
  compose)
    if [[ $2 == config ]]; then
      [[ -n ${DOCKER_COMPOSE_CFG:-} && -f $DOCKER_COMPOSE_CFG ]] || exit 1
      cat "$DOCKER_COMPOSE_CFG"; exit 0
    fi
    [[ -z ${DOCKER_DOWN_SLEEP:-} ]] || exec sleep "$DOCKER_DOWN_SLEEP"
    rc=${DOCKER_DOWN_RC:-0}
    if [[ $rc -eq 0 && $2 == -p ]]; then   # a successful down removes the project's containers
      awk -F'\t' -v p="$3" '$1 != p' "$DOCKER_ROWS" >"$DOCKER_ROWS.tmp" && mv "$DOCKER_ROWS.tmp" "$DOCKER_ROWS"
    fi
    exit "$rc" ;;
esac
SH
chmod +x "$WORK/dockershim/docker"
export DOCKER_LOG=$WORK/docker.log DOCKER_ROWS=$WORK/docker.rows
export DOCKER_NETS=$WORK/docker.nets DOCKER_NETC=$WORK/docker.netc DOCKER_POOLS=$WORK/docker.pools
echo '[]' >"$DOCKER_NETS"
dremove() { (cd "$repo" && PATH="$WORK/dockershim:$PATH" bash "$W" remove "$@"); }
new_task() { (cd "$repo" && bash "$W" create "$1" 2>/dev/null | json_get '["worktree_path"]'); }

t=$(new_task compose-own)
printf 'compose-own\t%s\ncompose-own\t%s/svc\nother\t%s/main\n' "$t" "$t" "$repo" >"$DOCKER_ROWS"
: >"$DOCKER_LOG"
dremove compose-own >/dev/null 2>&1; rc=$?
check_eq "remove with own compose project exits 0" "$rc" 0
check_eq "down run once, in the project's dir, without -v" "$(grep -c '|compose' "$DOCKER_LOG")" 1
check "down targets the project" grep -qxF "$t|compose -p compose-own down" "$DOCKER_LOG"
check "worktree removed" test ! -e "$t"

t=$(new_task compose-shared)
printf 'shared\t%s\nshared\t%s/main\n' "$t" "$repo" >"$DOCKER_ROWS"
: >"$DOCKER_LOG"
err=$(dremove compose-shared 2>&1 >/dev/null)
check "shared project: no down" test "$(grep -c '|compose' "$DOCKER_LOG")" -eq 0
check "shared project: reported as left running" grep -q "left running" <<<"$err"
check "shared project: worktree still removed" test ! -e "$t"

t=$(new_task compose-off)
printf 'off\t%s\n' "$t" >"$DOCKER_ROWS"
: >"$DOCKER_LOG"
SOP_COMPOSE_DOWN=0 dremove compose-off >/dev/null 2>&1
check_eq "SOP_COMPOSE_DOWN=0: docker not called" "$(wc -l <"$DOCKER_LOG")" 0

t=$(new_task compose-dirty)
printf 'dirty\t%s\n' "$t" >"$DOCKER_ROWS"
echo change >>"$t/a.txt"
: >"$DOCKER_LOG"
dremove compose-dirty >/dev/null 2>&1; rc=$?
check_eq "dirty worktree refused" "$rc" 2
check_eq "dirty worktree: docker not called" "$(wc -l <"$DOCKER_LOG")" 0

printf 'dirty\t%s\n' "$t" >"$DOCKER_ROWS"
: >"$DOCKER_LOG"
DOCKER_DOWN_RC=1 dremove compose-dirty --force >/dev/null 2>&1; rc=$?
check_eq "failed down does not block remove" "$rc" 0
check "failed down: down was attempted" grep -q '|compose -p dirty down' "$DOCKER_LOG"
check "failed down: worktree removed" test ! -e "$t"

section "remove: merged branches only"
m=$(make_repo merged)
mw() { (cd "$m" && bash "$W" "$@"); }
m_task() { mw create "$1" 2>/dev/null | json_get '["worktree_path"]'; }
has_branch() { git -C "$1" show-ref --verify -q "refs/heads/$2"; }
no_branch() { ! has_branch "$@"; }
commit_in() { echo "$2" >"$1/$2.txt" && git -C "$1" add -A && git -C "$1" commit -qm "$2"; }

t=$(m_task pushed); need_path "$t"
commit_in "$t" pushed && git -C "$t" push -q -u origin sop/pushed
err=$(mw remove pushed 2>&1); rc=$?
check_eq "pushed unmerged: exit 0" "$rc" 0
check "pushed unmerged: branch kept" has_branch "$m" sop/pushed
check "pushed unmerged: reported as kept" grep -q "kept branch" <<<"$err"

t=$(m_task done-work); need_path "$t"
commit_in "$t" done-work && git -C "$m" merge -q --ff-only sop/done-work
mw remove done-work >/dev/null 2>&1
check "merged: branch deleted" no_branch "$m" sop/done-work

t=$(m_task inside); need_path "$t"
commit_in "$t" inside
(cd "$t" && bash "$W" remove inside >/dev/null 2>&1); rc=$?
check_eq "run inside the task worktree: exit 0" "$rc" 0
check "run inside the task worktree: unmerged branch kept" has_branch "$m" sop/inside
t=$(m_task inside-merged); need_path "$t"
(cd "$t" && bash "$W" remove inside-merged >/dev/null 2>&1)
check "run inside the task worktree: merged branch deleted" no_branch "$m" sop/inside-merged

section "remove: missing directory"
other=$(m_task other); need_path "$other"
mv "$other" "$WORK/other.moved"
t=$(m_task gone-merged); need_path "$t"
mv "$t" "$WORK/gm.moved"
err=$(mw remove gone-merged 2>&1); rc=$?
check_eq "merged: exit 0" "$rc" 0
check "merged: reported as already gone" grep -q "already gone" <<<"$err"
check "merged: branch deleted" no_branch "$m" sop/gone-merged
check "merged: entry removed" bash -c "! git -C '$m' worktree list --porcelain | grep -qxF 'worktree $t'"
check "other stale entry untouched" bash -c "git -C '$m' worktree list --porcelain | grep -qxF 'worktree $other'"

t=$(m_task gone-unmerged); need_path "$t"
commit_in "$t" gone-unmerged && rm -rf "$t"
mw remove gone-unmerged >/dev/null 2>&1; rc=$?
check_eq "unmerged: exit 0" "$rc" 0
check "unmerged: branch kept" has_branch "$m" sop/gone-unmerged

t=$(m_task staged); need_path "$t"
commit_in "$t" staged
s=$(mw integrate 3 --base HEAD sop/staged 2>/dev/null | json_get '["worktree_path"]'); need_path "$s"
rm -rf "$s"
err=$(mw remove --stage 3 2>&1); rc=$?
check_eq "stage: exit 0" "$rc" 0
check "stage: rebuildable branch deleted" no_branch "$m" sop-stage/3
check "stage: other stale entry still there" bash -c "git -C '$m' worktree list --porcelain | grep -qxF 'worktree $other'"

t=$(m_task locked); need_path "$t"
git -C "$m" worktree lock --reason "on usb" "$t" && mv "$t" "$WORK/locked.moved"
err=$(mw remove locked --force 2>&1); rc=$?
check_eq "locked and missing: exit 2" "$rc" 2
check "locked and missing: names the lock" grep -q "locked on usb" <<<"$err"
check "locked and missing: entry kept" bash -c "git -C '$m' worktree list --porcelain | grep -qxF 'worktree $t'"
check "locked and missing: branch kept" has_branch "$m" sop/locked

section "remove: the common dir HEAD is the branch itself"
for from in root other-worktree; do
  b=$(make_repo "selfhead-$from")
  (cd "$b" && bash "$SCRIPTS/migrate_to_bare.sh" --apply >/dev/null 2>&1)
  t=$(cd "$b" && bash "$W" create x 2>/dev/null | json_get '["worktree_path"]'); need_path "$t"
  o=$(cd "$b" && bash "$W" create o 2>/dev/null | json_get '["worktree_path"]'); need_path "$o"
  commit_in "$t" unmerged
  git -C "$b/.bare" symbolic-ref HEAD refs/heads/sop/x
  dir=$b; [[ $from == root ]] || dir=$o
  err=$(cd "$dir" && bash "$W" remove x 2>&1); rc=$?
  check_eq "from $from: exit 0" "$rc" 0
  check "from $from: worktree removed" test ! -e "$t"
  check "from $from: unmerged branch kept" git -C "$b/.bare" show-ref --verify -q refs/heads/sop/x
done

section "remove: run inside a worktree with its own config"
t=$(m_task own-config); need_path "$t"
mkdir -p "$t/.agents" && echo '{"pathStyle": "branch", "worktreeRoot": "../worktrees/merged"}' >"$t/.agents/spec-ops-pipeline.json"
git -C "$t" add -A && git -C "$t" commit -qm config
err=$(cd "$t" && bash "$W" remove own-config 2>&1); rc=$?
check_eq "exit 0" "$rc" 0
check "no traceback" bash -c '! grep -q Traceback <<<"$1"' _ "$err"

section "remove: live entry wins over a stale one"
stale=$(m_task twice); need_path "$stale"
git -C "$m" worktree add -q -f "$WORK/twice.live" sop/twice && rm -rf "$stale"
mw remove twice >/dev/null 2>&1; rc=$?
check_eq "exit 0" "$rc" 0
check "live worktree removed" test ! -e "$WORK/twice.live"
check "stale entry left" bash -c "git -C '$m' worktree list --porcelain | grep -qxF 'worktree $stale'"

section "remove: locked and present"
mdremove() { (cd "$m" && PATH="$WORK/dockershim:$PATH" bash "$W" remove "$@"); }
t=$(m_task held); need_path "$t"
git -C "$m" worktree lock --reason "keep me" "$t"
printf 'held\t%s\n' "$t" >"$DOCKER_ROWS"
for flag in "" --force; do
  : >"$DOCKER_LOG"
  err=$(mdremove held $flag 2>&1); rc=$?
  check_eq "locked $flag: exit 2" "$rc" 2
  check "locked $flag: names the lock and unlock" grep -q "locked keep me.*git worktree unlock" <<<"$err"
  check_eq "locked $flag: docker not called" "$(wc -l <"$DOCKER_LOG")" 0
done
check "locked: directory kept" test -f "$t/a.txt"
check "locked: branch kept" has_branch "$m" sop/held

section "remove: two entries share a path"
d=$(make_repo dup); dp=$WORK/worktrees/dup
(cd "$d" && bash "$W" create a >/dev/null 2>&1 && bash "$W" create b >/dev/null 2>&1)
rm -r "$dp/a" && mv "$dp/b" "$dp/a" && git -C "$d" worktree repair "$dp/a" >/dev/null 2>&1
printf 'a\t%s\n' "$dp/a" >"$DOCKER_ROWS"
dup_refused() { # <label>
  local n
  for n in a b; do
    : >"$DOCKER_LOG"
    (cd "$d" && PATH="$WORK/dockershim:$PATH" bash "$W" remove "$n" --force >/dev/null 2>&1); rc=$?
    check_eq "$1: remove $n: exit 2" "$rc" 2
    check_eq "$1: remove $n: docker not called" "$(wc -l <"$DOCKER_LOG")" 0
    check "$1: remove $n: branch kept" has_branch "$d" "sop/$n"
  done
  check_eq "$1: both entries kept" "$(git -C "$d" worktree list --porcelain | grep -cxF "worktree $dp/a")" 2
}
dup_refused present
check "shared path: b's directory kept" test -f "$dp/a/a.txt"
mv "$dp/a" "$WORK/dup.moved"
dup_refused missing

section "provision: link ending in /."
l=$(make_repo linkdot)
echo shared >>"$l/.git/info/exclude" && mkdir "$l/shared"
for rel in shared/. shared/./; do
  echo "{\"provision\":{\"link\":[\"$rel\"]}}" >"$WORK/linkdot.json"
  n=dot${#rel}
  (cd "$l" && SOP_CONFIG="$WORK/linkdot.json" bash "$W" create "$n" >/dev/null 2>&1); rc=$?
  check_eq "$rel: create exits 0" "$rc" 0
  check "$rel: linked" test -L "$WORK/worktrees/linkdot/$n/shared"
done

section "wt.sh remove: only the requested worktree"
r=$(make_repo wtrm)
(cd "$r" && bash "$SCRIPTS/migrate_to_bare.sh" --apply >/dev/null 2>&1)
wtr() { (cd "$r" && bash "$WT" "$@"); }
has_entry() { git -C "$r/main" worktree list --porcelain | grep -qxF "worktree $1"; }
for n in wa wb wc wd held; do wtr add "$n" >/dev/null 2>&1; done
rm -r "$r/wa" "$r/wb"
check "status: suggests wt.sh remove, not prune" bash -c \
  "cd '$r' && out=\$(bash '$WT' st) && grep -q 'wt.sh remove wa' <<<\"\$out\" && ! grep -q prune <<<\"\$out\""
wtr remove wa >/dev/null 2>&1; rc=$?
check_eq "missing directory: exit 0" "$rc" 0
check "missing directory: entry removed" bash -c "! git -C '$r/main' worktree list --porcelain | grep -qxF 'worktree $r/wa'"
check "missing directory: other stale entry kept" has_entry "$r/wb"
wtr remove wc >/dev/null 2>&1; rc=$?
check_eq "normal remove: exit 0" "$rc" 0
check "normal remove: stale entry kept" has_entry "$r/wb"
git -C "$r/main" worktree lock "$r/held" && mv "$r/held" "$WORK/held.moved"
wtr remove held --force >/dev/null 2>&1; rc=$?
check_eq "locked and missing: exit 2" "$rc" 2
check "locked and missing: entry kept" has_entry "$r/held"
wtr add we >/dev/null 2>&1
rm -r "$r/we" && mv "$r/wd" "$r/we"
wtr remove we --force >/dev/null 2>&1; rc=$?
check_eq "another worktree's directory: exit 2" "$rc" 2
check "another worktree's directory: kept" test -f "$r/we/a.txt"
check "another worktree's directory: entry kept" has_entry "$r/we"
git -C "$r/main" worktree repair "$r/we" >/dev/null 2>&1
for n in wd we; do
  wtr remove "$n" --force >/dev/null 2>&1; rc=$?
  check_eq "shared path: remove $n: exit 2" "$rc" 2
done
check "shared path: directory kept" test -f "$r/we/a.txt"
check_eq "shared path: both entries kept" "$(git -C "$r/main" worktree list --porcelain | grep -cxF "worktree $r/we")" 2

section "remove: broken .git"
t=$(m_task broken); need_path "$t"
for how in missing garbage; do
  if [[ $how == missing ]]; then mv "$t/.git" "$WORK/dotgit"; else echo "gitdir: /nonexistent" >"$t/.git"; fi
  : >"$DOCKER_LOG"
  (cd "$m" && PATH="$WORK/dockershim:$PATH" bash "$W" remove broken --force >/dev/null 2>&1); rc=$?
  check_eq ".git $how: exit 2" "$rc" 2
  check ".git $how: nothing deleted" test -d "$t" -a -f "$t/a.txt"
  check ".git $how: branch kept" has_branch "$m" sop/broken
  check_eq ".git $how: docker not called" "$(wc -l <"$DOCKER_LOG")" 0
done

section "remove: hung docker"
t=$(new_task hung-ps)
: >"$DOCKER_LOG"
err=$(DOCKER_PS_SLEEP=20 SOP_DOCKER_TIMEOUT=0.5 dremove hung-ps 2>&1); rc=$?
check_eq "hung docker ps: exit 0" "$rc" 0
check "hung docker ps: warned" grep -q "docker ps timed out after 0.5s" <<<"$err"
check "hung docker ps: worktree removed" test ! -e "$t"

t=$(new_task hung-down)
printf 'hung\t%s\n' "$t" >"$DOCKER_ROWS"
: >"$DOCKER_LOG"
err=$(DOCKER_DOWN_SLEEP=20 SOP_COMPOSE_DOWN_TIMEOUT=0.5 dremove hung-down 2>&1); rc=$?
check_eq "hung compose down: exit 0" "$rc" 0
check "hung compose down: warned" grep -q "compose down timed out after 0.5s" <<<"$err"
check "hung compose down: worktree removed" test ! -e "$t"

t=$(new_task gone-compose)
printf 'gonec\t%s\n' "$t" >"$DOCKER_ROWS"
rm -rf "$t"
: >"$DOCKER_LOG"
SOP_DOCKER_TIMEOUT=abc SOP_COMPOSE_DOWN_TIMEOUT=0 dremove gone-compose >/dev/null 2>&1; rc=$?
check_eq "missing directory, invalid timeouts: exit 0" "$rc" 0
check "missing directory: down run from /, without -v" grep -qxF "/|compose -p gonec down" "$DOCKER_LOG"

section "slow git worktree list (wt.sh)"
# After the real entries, a pause and many more: a reader that stops at its match gets the
# writer killed by SIGPIPE.
mkdir -p "$WORK/slowgit"
cat >"$WORK/slowgit/git" <<SH
#!/usr/bin/env bash
case "\$*" in
  "worktree list --porcelain")
    $REAL_GIT "\$@"; sleep 0.3
    for ((i = 0; i < 4000; i++)); do printf 'worktree /nonexistent/%d\nbranch refs/heads/fake-%d\n\n' "\$i" "\$i"; done ;;
  *) exec $REAL_GIT "\$@" ;;
esac
SH
chmod +x "$WORK/slowgit/git"
(cd "$repo" && bash "$WT" add slow/one >/dev/null 2>&1)
(cd "$repo" && PATH="$WORK/slowgit:$PATH" bash "$WT" link-config >/dev/null 2>&1); rc=$?
check_eq "link-config exits 0" "$rc" 0
(cd "$repo" && PATH="$WORK/slowgit:$PATH" bash "$WT" remove slow/one >/dev/null 2>&1); rc=$?
check_eq "remove exits 0" "$rc" 0
check "worktree removed" test ! -e "$repo/slow/one"

section "remove: reclaim networks"
# net_json <name> <project|-> [subnet]  ->  one network object
net_json() {
  local labels='{}' config=null
  [[ $2 == - ]] || labels="{\"com.docker.compose.project\": \"$2\"}"
  [[ -z ${3:-} ]] || config="[{\"Subnet\": \"$3\"}]"
  printf '{"Name": "%s", "Labels": %s, "IPAM": {"Config": %s}}' "$1" "$labels" "$config"
}
set_nets() { local IFS=,; echo "[$*]" >"$DOCKER_NETS"; }
net_exists() { grep -q "\"Name\": \"$1\"" "$DOCKER_NETS"; }
rm_count() { grep -c '|network rm' "$DOCKER_LOG" || true; }
: >"$DOCKER_NETC"

# Root-level compose file: project name is the worktree dir name; `run --rm` left only a network.
t=$(new_task reclaim-own)
: >"$DOCKER_ROWS"
set_nets "$(net_json reclaim-own_default reclaim-own 172.20.0.0/16)" "$(net_json unrelated_default unrelated 172.21.0.0/16)"
: >"$DOCKER_LOG"
err=$(dremove reclaim-own 2>&1 >/dev/null)
check "reclaim: own network removed" test ! -e "$t" -a "$(rm_count)" -eq 1
check "reclaim: own network gone from daemon" bash -c "! grep -q reclaim-own_default '$DOCKER_NETS'"
check "reclaim: message printed" grep -qxF "removed network: reclaim-own_default" <<<"$err"
check "reclaim: other project's network kept" grep -q unrelated_default "$DOCKER_NETS"

# A project with a container elsewhere keeps its networks.
t=$(new_task reclaim-shared)
printf 'reclaim-shared\t%s/main\n' "$repo" >"$DOCKER_ROWS"
set_nets "$(net_json reclaim-shared_default reclaim-shared 172.20.0.0/16)"
: >"$DOCKER_LOG"
dremove reclaim-shared >/dev/null 2>&1
check "reclaim: project with a container elsewhere kept" test "$(rm_count)" -eq 0
check "reclaim: shared network still present" grep -q reclaim-shared_default "$DOCKER_NETS"

# A stopped non-compose container is still attached.
t=$(new_task reclaim-stopped)
: >"$DOCKER_ROWS"
set_nets "$(net_json reclaim-stopped_default reclaim-stopped 172.20.0.0/16)"
printf 'reclaim-stopped_default\tabc123\n' >"$DOCKER_NETC"
: >"$DOCKER_LOG"
dremove reclaim-stopped >/dev/null 2>&1
check "reclaim: network with a stopped non-compose container kept" test "$(rm_count)" -eq 0
: >"$DOCKER_NETC"

# SOP_COMPOSE_DOWN=0 disables the reclaim too.
t=$(new_task reclaim-off)
: >"$DOCKER_ROWS"
set_nets "$(net_json reclaim-off_default reclaim-off 172.20.0.0/16)"
: >"$DOCKER_LOG"
SOP_COMPOSE_DOWN=0 dremove reclaim-off >/dev/null 2>&1
check "reclaim: SOP_COMPOSE_DOWN=0 no network rm" test "$(rm_count)" -eq 0

# A project compose_down just stopped (named differently from the directory) is reclaimed too.
t=$(new_task reclaim-named)
printf 'custom\t%s\n' "$t" >"$DOCKER_ROWS"
set_nets "$(net_json custom_default custom 172.20.0.0/16)"
: >"$DOCKER_LOG"
dremove reclaim-named >/dev/null 2>&1
check "reclaim: stopped project's network removed" bash -c "! grep -q custom_default '$DOCKER_NETS'"

# A failed rm is only a warning.
t=$(new_task reclaim-fail)
: >"$DOCKER_ROWS"
set_nets "$(net_json reclaim-fail_default reclaim-fail 172.20.0.0/16)"
DOCKER_NETRM_RC=1 dremove reclaim-fail >/dev/null 2>&1; rc=$?
check_eq "reclaim: failed network rm is not fatal" "$rc" 0
check "reclaim: worktree removed despite failed rm" test ! -e "$t"

# A root compose file whose project name is overridden (`name:` / COMPOSE_PROJECT_NAME in .env):
# the name `docker compose config` resolves is reclaimed too.
t=$(new_task reclaim-cfgname)
need_path "$t"
echo 'services: {}' >"$t/compose.yaml"
git -C "$t" add compose.yaml && git -C "$t" commit -qm compose
echo '{"name": "myapp-dev", "networks": {"default": {"name": "myapp-dev_default"}}}' >"$WORK/compose.cfg"
: >"$DOCKER_ROWS"
set_nets "$(net_json myapp-dev_default myapp-dev 172.20.0.0/16)" "$(net_json keep_default keep 172.21.0.0/16)"
: >"$DOCKER_LOG"
DOCKER_COMPOSE_CFG=$WORK/compose.cfg dremove reclaim-cfgname >/dev/null 2>&1
check "reclaim: compose config ran in the worktree" grep -qF "$t|compose config --format json" "$DOCKER_LOG"
check "reclaim: overridden project name's network removed" bash -c "! grep -q myapp-dev_default '$DOCKER_NETS'"
check "reclaim: unrelated orphan left to pool --prune" grep -q keep_default "$DOCKER_NETS"
# Without a root compose file no `compose config` is run.
t=$(new_task reclaim-nocompose)
: >"$DOCKER_LOG"
DOCKER_COMPOSE_CFG=$WORK/compose.cfg dremove reclaim-nocompose >/dev/null 2>&1
check_eq "reclaim: no compose file, no compose config" "$(grep -c '|compose config' "$DOCKER_LOG" || true)" 0

# Directory-name normalisation: stage worktrees are named _stage-<id> -> project stage-<id>.
t=$(cd "$std" && bash "$W" create reclaim-stagebr 2>/dev/null | json_get '["worktree_path"]')
need_path "$t"
git -C "$t" commit --allow-empty -qm x
(cd "$std" && bash "$W" integrate 9 --base HEAD sop/reclaim-stagebr >/dev/null 2>&1)
set_nets "$(net_json stage-9_default stage-9 172.20.0.0/16)"
: >"$DOCKER_ROWS"; : >"$DOCKER_LOG"
(cd "$std" && PATH="$WORK/dockershim:$PATH" bash "$W" remove --stage 9 >/dev/null 2>&1)
check "reclaim: _stage-9 maps to project stage-9" bash -c "! grep -q stage-9_default '$DOCKER_NETS'"
(cd "$std" && PATH="$WORK/dockershim:$PATH" bash "$W" remove reclaim-stagebr --force >/dev/null 2>&1)

section "pool"
pool() { (cd "$repo" && PATH="$WORK/dockershim:$PATH" bash "$W" pool "$@"); }
pjson() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps(eval(sys.argv[1], {"d": d})))' "$1"; }
: >"$DOCKER_ROWS"; : >"$DOCKER_NETC"; rm -f "$DOCKER_POOLS"

set_nets "$(net_json bridge - 172.17.0.0/16)" "$(net_json host - '')" "$(net_json none - '')" \
  "$(net_json v6only - 'fd00::/64')"
out=$(pool); rc=$?
check_eq "pool: exit 0" "$rc" 0
check_eq "pool: default pools total 31" "$(pjson 'd["total"]' <<<"$out")" 31
check_eq "pool: default pools source" "$(pjson 'd["pools_from"]' <<<"$out")" '"default"'
check_eq "pool: null IPAM ignored (bridge only, v6 ignored)" "$(pjson 'd["used"]' <<<"$out")" 1
check_eq "pool: free = total - used" "$(pjson 'd["free"]' <<<"$out")" 30

# A /20 inside 192.168.0.0/16 uses one slot; a /12 inside 172.16/12 covers 15 slots (172.17-31).
set_nets "$(net_json a - 192.168.16.0/24)" "$(net_json b - 192.168.16.128/25)" "$(net_json c - 172.16.0.0/12)"
out=$(pool)
check_eq "pool: overlapping subnets counted per slot" "$(pjson 'd["used"]' <<<"$out")" 16

# Daemon pools: 10.0.0.0/8 at /24 = 65536 slots plus 172.30.0.0/16 at /24 = 256.
echo '[{"Base":"10.0.0.0/8","Size":24},{"Base":"172.30.0.0/16","Size":24}]' >"$DOCKER_POOLS"
set_nets "$(net_json a - 10.1.2.0/24)" "$(net_json b - 10.1.2.0/23)" "$(net_json c - 172.30.5.0/25)"
out=$(pool)
check_eq "pool: daemon pools" "$(pjson '[d["pools_from"], d["total"], d["used"], d["free"]]' <<<"$out")" '["daemon", 65792, 3, 65789]'
rm -f "$DOCKER_POOLS"

# Orphans and prune.
set_nets "$(net_json bridge - 172.17.0.0/16)" \
  "$(net_json orph_default orph 172.20.0.0/16)" \
  "$(net_json live_default live 172.21.0.0/16)" \
  "$(net_json held_default held 172.22.0.0/16)" \
  "$(net_json attached_default att 172.23.0.0/16)" \
  "$(net_json plain - 172.24.0.0/16)"
printf 'live\t/somewhere\n' >"$DOCKER_ROWS"
printf 'attached_default\tdeadbeef\n' >"$DOCKER_NETC"
: >"$DOCKER_LOG"
out=$(pool)
check_eq "pool: orphans sorted, only truly unused" "$(pjson 'd["orphans"]' <<<"$out")" '["held_default", "orph_default"]'
check_eq "pool: no prune: pruned empty" "$(pjson 'd["pruned"]' <<<"$out")" '[]'
check_eq "pool: read-only without --prune" "$(rm_count)" 0
out=$(pool --prune 2>/dev/null)
check_eq "pool: prune removes only orphans" "$(pjson '[d["pruned"], d["used"]]' <<<"$out")" '[["held_default", "orph_default"], 4]'
check "pool: live, attached and unlabelled kept" bash -c "grep -q live_default '$DOCKER_NETS' && grep -q attached_default '$DOCKER_NETS' && grep -q '\"plain\"' '$DOCKER_NETS'"
set_nets "$(net_json a_default a 172.20.0.0/16)" "$(net_json b_default b 172.21.0.0/16)"
: >"$DOCKER_ROWS"; : >"$DOCKER_NETC"
out=$(pool --project a)
check_eq "pool --project: orphans limited, no per_worktree" "$(pjson '[d["orphans"], "per_worktree" in d]' <<<"$out")" '[["a_default"], false]'

# per_worktree: non-external networks of the source worktree's root compose file.
out=$(pool)
check_eq "pool: no root compose file -> per_worktree 0" "$(pjson 'd["per_worktree"]' <<<"$out")" 0
src=$(cd "$repo" && bash "$W" config | json_get '["source_worktree"]')
echo 'services: {}' >"$src/compose.yaml"
echo '{"name": "x", "networks": {"default": {}, "back": {}, "ext": {"external": true}}}' >"$WORK/compose.cfg"
out=$(DOCKER_COMPOSE_CFG=$WORK/compose.cfg pool)
check_eq "pool: per_worktree counts non-external networks" "$(pjson 'd["per_worktree"]' <<<"$out")" 2
out=$(pool)
check_eq "pool: compose config fails -> per_worktree null" "$(pjson 'd["per_worktree"]' <<<"$out")" null
rm "$src/compose.yaml"

out=$(DOCKER_INFO_SLEEP=20 SOP_DOCKER_TIMEOUT=0.3 pool); rc=$?
check_eq "pool: hung daemon -> docker false" "$rc $(pjson '[d["docker"], d["reason"]]' <<<"$out")" '0 [false, "docker daemon not responding"]'

out=$(SOP_DOCKER_TIMEOUT=0 pool); rc=$?
check_eq "pool: SOP_DOCKER_TIMEOUT=0 means the default" "$rc $(pjson 'd["docker"]' <<<"$out")" '0 true'

# Unreachable daemon and absent docker.
out=$(DOCKER_INFO_RC=1 pool); rc=$?
check_eq "pool: daemon unreachable" "$rc $(pjson '[d["docker"]]' <<<"$out")" '0 [false]'
nobin=$WORK/nodocker; mkdir -p "$nobin"
for c in git bash python3 awk sed sort grep cat dirname basename readlink mkdir env tr head cut uname date rm cp ls id wc mktemp find xargs mv sleep tail printf sha1sum; do
  command -v "$c" >/dev/null && ln -sf "$(command -v "$c")" "$nobin/$c"
done
out=$(cd "$repo" && PATH="$nobin" bash "$W" pool); rc=$?
check_eq "pool: docker absent" "$rc $(pjson '[d["docker"]]' <<<"$out")" '0 [false]'
(pool --bogus >/dev/null 2>&1); rc=$?
check_eq "pool: bad argument exit 2" "$rc" 2

# Unreadable or invalid Docker data -> error form (exit 0, no counts, no traceback).
perr() { pool "$@" 2>"$WORK/pool.err"; }
no_tb() { ! grep -q Traceback "$WORK/pool.err"; }
set_nets "$(net_json bridge - 172.17.0.0/16)"
out=$(DOCKER_NETLS_RC=1 perr); rc=$?
check_eq "pool: ls fails -> error form" "$rc $(pjson '[d["docker"], d["error"], d["pruned"], "total" in d]' <<<"$out")" '0 [true, "docker network ls failed: ls boom", [], false]'
out=$(DOCKER_NETINSPECT_RC=1 perr); rc=$?
check_eq "pool: inspect fails -> error form" "$rc $(pjson '[d["error"], sorted(d)]' <<<"$out")" '0 ["docker network inspect failed: inspect boom", ["docker", "error", "pruned"]]'
for raw in 'not json' '{"a":1}' '[1]'; do
  out=$(DOCKER_INSPECT_RAW=$raw perr); rc=$?
  check_eq "pool: inspect output '$raw' -> error form" "$rc $(pjson '["error" in d, "used" in d]' <<<"$out")" '0 [true, false]'
  check "pool: inspect output '$raw': no traceback" no_tb
done
# Pool validation.
set_nets "$(net_json n1 - 10.1.0.0/24)"
echo '[{"Base":"bogus","Size":24},{"Base":"10.0.0.0/8","Size":24},{"Base":"10.0.0.0/8","Size":"x"},"x",{"Base":"10.0.0.0/16","Size":8}]' >"$DOCKER_POOLS"
out=$(perr); rc=$?
check_eq "pool: invalid entries skipped" "$rc $(pjson '[d["pools_from"], d["total"], d["used"]]' <<<"$out")" '0 ["daemon", 65536, 1]'
check_eq "pool: one stderr line per invalid entry" "$(grep -c 'ignoring invalid default-address-pools entry' "$WORK/pool.err")" 4
check "pool: invalid entries: no traceback" no_tb
for raw in '[{"Base":"bogus","Size":24}]' '["10.0.0.0/8"]' '{"Base":"10.0.0.0/8"}' '[{"Base":"fd00::/8","Size":64}]' '5'; do
  echo "$raw" >"$DOCKER_POOLS"
  : >"$DOCKER_LOG"
  out=$(perr --prune); rc=$?
  check_eq "pool: no valid pool '$raw' -> error" "$rc $(pjson '[d["error"], d["pruned"], "total" in d]' <<<"$out")" '0 ["no valid default-address-pools entry", [], false]'
  check "pool: no valid pool '$raw': no traceback, nothing pruned" bash -c "[[ \$(grep -c '|network rm' '$DOCKER_LOG' || true) == 0 ]] && ! grep -q Traceback '$WORK/pool.err'"
done
echo '[]' >"$DOCKER_POOLS"
out=$(perr)
check_eq "pool: empty pool list -> defaults" "$(pjson 'd["pools_from"]' <<<"$out")" '"default"'
rm -f "$DOCKER_POOLS"
# Prune: discovery failure removes nothing; recount failure reports what was removed.
set_nets "$(net_json bridge - 172.17.0.0/16)" "$(net_json orph_default orph 172.20.0.0/16)"
: >"$DOCKER_LOG"; rm -f "$DOCKER_NETS.rmd"
out=$(DOCKER_NETLS_RC=1 perr --prune); rc=$?
check_eq "pool --prune: discovery fails -> error, nothing removed" "$rc $(pjson '[d["pruned"]]' <<<"$out") $(rm_count)" '0 [[]] 0'
out=$(DOCKER_INSPECT_RC_AFTER_RM=1 perr --prune 2>/dev/null); rc=$?
check_eq "pool --prune: recount fails -> error with pruned" "$rc $(pjson '[d["error"], d["pruned"], "used" in d]' <<<"$out")" '0 ["docker network inspect failed: inspect boom", ["orph_default"], false]'
rm -f "$DOCKER_NETS.rmd"

section "integrate: conflict"
c=$(make_repo conflict)
cw() { (cd "$c" && bash "$W" "$@"); }
accent=$(printf '\303\251.txt')
for s in first second; do
  t=$(cw create "$s" 2>/dev/null | json_get '["worktree_path"]'); need_path "$t"
  if [[ $s == first ]]; then echo first >"$t/first.txt"
  else for f in "my file.txt" "$accent" $'tab\there'; do echo "$s" >"$t/$f"; done
  fi
  git -C "$t" add -A && git -C "$t" commit -qm "$s"
done
t=$(cw create third 2>/dev/null | json_get '["worktree_path"]'); need_path "$t"
for f in "my file.txt" "$accent" $'tab\there'; do echo third >"$t/$f"; done
git -C "$t" add -A && git -C "$t" commit -qm third
out=$(cw integrate 1 --base HEAD sop/first sop/second sop/third 2>"$WORK/integrate.err"); rc=$?
s=$(cw path x | json_get '["worktree_path"]'); s=${s%/x}/_stage-1
check_eq "conflict: exit 1" "$rc" 1
check_eq "conflict: one line per file, quoted only for control characters" "$(LC_ALL=C sort <<<"$out")" \
  "$(printf 'CONFLICT  %s\n' "my file.txt" "$(printf '%q' $'tab\there')" "$accent" | LC_ALL=C sort)"
check "conflict: worktree kept" test -d "$s"
check "conflict: no merge left in progress" bash -c "! git -C '$s' rev-parse -q --verify MERGE_HEAD"
check_eq "conflict: worktree clean" "$(git -C "$s" status --porcelain)" ""
check "conflict: earlier branches merged" test -f "$s/first.txt" -a -f "$s/my file.txt"
check "conflict: merged branches reported" grep -qF 'merged so far: ["sop/first","sop/second"]' "$WORK/integrate.err"

section "provision: configured copy / link / copyMode"
p=$(make_repo prov)
pw() { (cd "$p" && SOP_CONFIG=$WORK/prov.json bash "$W" "$@"); }
printf 'secret\nshared\n' >>"$p/.git/info/exclude"
echo s >"$p/secret" && chmod 600 "$p/secret" && mkdir "$p/shared" && echo d >"$p/shared/f"
echo '{"provision": {"copy": ["secret"], "link": ["shared"], "copyMode": "640"}}' >"$WORK/prov.json"
t=$(pw create octal 2>/dev/null | json_get '["worktree_path"]'); need_path "$t"
check "copy: a regular file" test -f "$t/secret" -a ! -L "$t/secret"
check_eq "copyMode: octal applied" "$(stat -c %a "$t/secret")" 640
check_eq "link: points at the source" "$(readlink "$t/shared")" "$p/shared"
check_eq "provisioned files never show as changes" "$(git -C "$t" status --porcelain)" ""
echo '{"provision": {"copy": ["secret"], "copyMode": "u=r,go="}}' >"$WORK/prov.json"
t=$(pw create symbolic 2>/dev/null | json_get '["worktree_path"]'); need_path "$t"
check_eq "copyMode: symbolic applied" "$(stat -c %a "$t/secret")" 400
for case in '=644 644 opeq' '+111 711 opplus'; do
  read -r mode want slug <<<"$case"
  echo "{\"provision\": {\"copy\": [\"secret\"], \"copyMode\": \"$mode\"}}" >"$WORK/prov.json"
  t=$(pw create "$slug" 2>/dev/null | json_get '["worktree_path"]'); need_path "$t"
  check_eq "copyMode: $mode applied" "$(stat -c %a "$t/secret")" "$want"
done
echo '{"provision": {"link": ["shared/"]}}' >"$WORK/prov.json"
t=$(pw create slashed 2>/dev/null | json_get '["worktree_path"]'); need_path "$t"
check_eq "link with a trailing slash: linked" "$(readlink "$t/shared")" "$p/shared"
check_eq "link with a trailing slash: config output unchanged" \
  "$(pw config | json_get '["provision"]["link"]')" "['shared/']"

section "provision: bad path or copyMode leaves nothing behind"
git -C "$p" branch -q topic && git -C "$p" worktree add -q "$WORK/prov-topic" topic
echo t >"$WORK/prov-topic/t.txt" && git -C "$WORK/prov-topic" add t.txt && git -C "$WORK/prov-topic" commit -qm t
for bad in '{"copy": ["../x"]}' '{"copy": ["/etc/hosts"]}' '{"link": ["a/../../x"]}' \
  '{"copy": ["secret"], "copyMode": "999"}' '{"copy": ["secret"], "copyMode": "rw"}' \
  '{"copy": ["secret"], "copyMode": true}'; do
  echo "{\"provision\": $bad}" >"$WORK/prov.json"
  pw create bad >/dev/null 2>&1; rc=$?
  pw integrate 2 --base HEAD topic >/dev/null 2>&1; rc2=$?
  check_eq "$bad: create and integrate exit 2" "$rc $rc2" "2 2"
  check "$bad: no branch" bash -c "[[ -z \$(git -C '$p' branch --list sop/bad sop-stage/2) ]]"
  check "$bad: no worktree" test ! -e "$WORK/worktrees/prov/bad" -a ! -e "$WORK/worktrees/prov/_stage-2"
  rm "$WORK/prov-topic/secret" 2>/dev/null
  pw provision "$WORK/prov-topic" >/dev/null 2>&1; rc=$?
  check_eq "$bad: provision exits 2" "$rc" 2
  check "$bad: provision copies nothing" test ! -e "$WORK/prov-topic/secret"
done

section "provision: non-ASCII paths"
dir=$(printf '\303\251')
mkdir "$p/$dir" && echo x >"$p/$dir/t" && git -C "$p" add "$dir" && git -C "$p" commit -qm dir
echo S=1 >"$p/$dir/.env"
t=$( (cd "$p" && bash "$W" create accented 2>/dev/null) | json_get '["worktree_path"]'); need_path "$t"
check "non-ASCII: .env provisioned" test -f "$t/$dir/.env"

section "provision: .venv/ matches directories only"
mkdir -p "$p/.venv"
err=$( (cd "$p" && bash "$W" create venv) 2>&1 >/dev/null); rc=$?
check_eq ".venv/: exit 0" "$rc" 0
check ".venv/: no link" test ! -e "$WORK/worktrees/prov/venv/.venv" -a ! -L "$WORK/worktrees/prov/venv/.venv"
check ".venv/: says why and suggests the pattern" \
  grep -qF 'ignored only as a directory' <<<"$err"
check ".venv/: names the pattern without the slash" grep -qF '".venv" without the trailing slash' <<<"$err"
echo '{"provision": {"link": [".venv/"]}}' >"$WORK/prov.json"
err=$(pw create venv-configured 2>&1 >/dev/null); rc=$?
check_eq "configured .venv/: exit 0" "$rc" 0
check "configured .venv/: no link" test ! -e "$WORK/worktrees/prov/venv-configured/.venv" -a ! -L "$WORK/worktrees/prov/venv-configured/.venv"
check "configured .venv/: directory-only message" grep -qF 'ignored only as a directory' <<<"$err"

section "config: maxParallel"
for bad in 0 -1 1.5 '"2"' true null; do
  echo "{\"maxParallel\": $bad}" >"$WORK/prov.json"
  err=$(pw config 2>&1 >/dev/null); rc=$?
  check_eq "maxParallel $bad: exit 2" "$rc" 2
  check "maxParallel $bad: names the repo config" grep -qF "$WORK/prov.json" <<<"$err"
done
echo '{"maxParallel": 0}' >"$WORK/prov.json"
err=$( (cd "$p" && SOP_USER_CONFIG=$WORK/prov.json bash "$W" config) 2>&1 >/dev/null); rc=$?
check_eq "user maxParallel 0: exit 2" "$rc" 2
check "user maxParallel 0: names the user config" grep -qF "from $WORK/prov.json" <<<"$err"
echo '{"maxParallel": 1}' >"$WORK/prov.json"
check_eq "maxParallel 1 accepted" "$(pw config | json_get '["max_parallel"]')" 1

section "create: rejected arguments"
for bad in Upper -lead a_b 'a/b' ''; do
  pw create "$bad" >/dev/null 2>&1; rc=$?
  check_eq "invalid slug '$bad': exit 2" "$rc" 2
done
echo '{}' >"$WORK/prov.json"
git -C "$p" branch -q sop/taken
err=$(pw create taken 2>&1); rc=$?
check_eq "existing branch: exit 2" "$rc" 2
check "existing branch: reported" grep -q "already exists" <<<"$err"
mkdir -p "$WORK/worktrees/prov/occupied"
err=$(pw create occupied 2>&1); rc=$?
check_eq "existing path: exit 2" "$rc" 2
check "existing path: reported" grep -q "target path already exists" <<<"$err"
check "existing path: no branch" bash -c "[[ -z \$(git -C '$p' branch --list sop/occupied) ]]"
err=$(pw create based --base no-such-ref 2>&1); rc=$?
check_eq "bad base: exit 2" "$rc" 2
check "bad base: reported" grep -q "base ref 'no-such-ref' not found" <<<"$err"
check "bad base: no branch" bash -c "[[ -z \$(git -C '$p' branch --list sop/based) ]]"

section "sync: fetch failure"
mv "$WORK/prov.up" "$WORK/prov.gone"
before=$(git -C "$p" rev-parse HEAD)
out=$(pw sync 2>/dev/null); rc=$?
check_eq "fetch failure: exit 1" "$rc" 1
check_eq "fetch failure: reason" "$(json_get '["reason"]' <<<"$out")" "cannot fetch origin/main"
check_eq "fetch failure: HEAD unchanged" "$(git -C "$p" rev-parse HEAD)" "$before"

section "wt.sh add: base, invalid name, existing target"
(cd "$repo" && bash "$WT" add feat/based origin/main~1 >/dev/null 2>&1); rc=$?
check_eq "add with a base: exit 0" "$rc" 0
check_eq "add with a base: starts there" "$(git -C "$repo/feat/based" rev-parse HEAD)" \
  "$(git -C "$repo/main" rev-parse origin/main~1)"
(cd "$repo" && bash "$WT" add 'bad..name' >/dev/null 2>&1); rc=$?
check_eq "invalid name: exit 2" "$rc" 2
mkdir -p "$repo/occupied"
(cd "$repo" && bash "$WT" add occupied >/dev/null 2>&1); rc=$?
check_eq "existing target: exit 2" "$rc" 2
check "existing target: no branch" bash -c "! git -C '$repo/main' show-ref --verify -q refs/heads/occupied"

section "usage"
out=$(cd "$repo" && bash "$W" 2>&1 >/dev/null); rc=$?
check_eq "usage: no args exit 2" "$rc" 2
printf '%s\n' "$out" >"$WORK/usage.out"
check "usage: no args lists sync and pool entries" bash -c "grep -q 'worktree.sh sync' '$WORK/usage.out' && grep -q 'worktree.sh pool' '$WORK/usage.out' && grep -q '^Usage:' '$WORK/usage.out'"
check "usage: no args stops before Built-in defaults" bash -c "! grep -q 'Built-in defaults' '$WORK/usage.out'"
check "usage: --help prints full header" bash -c "bash '$W' --help | grep -q 'Built-in defaults'"

finish
