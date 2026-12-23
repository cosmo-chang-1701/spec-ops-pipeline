#!/usr/bin/env bash
# Tests for scripts/migrate_to_bare.sh.  Run: bash tests/migrate_bare_test.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
M=$SCRIPTS/migrate_to_bare.sh

# Puts a `git` shim first on PATH that fails once on the given argument sequence.
shim_fail_once() {
  mkdir -p "$WORK/shim"
  rm -f "$WORK/shim/fired"
  cat >"$WORK/shim/git" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" $1 "* && ! -e $WORK/shim/fired ]]; then
  touch $WORK/shim/fired; echo "shim: forced failure of '$1'" >&2; exit 1
fi
exec $REAL_GIT "\$@"
EOF
  chmod +x "$WORK/shim/git"
}

section "dry run"
repo=$(make_repo dry)
before=$(tree_of "$repo")
plan=$(cd "$repo" && bash "$M"); rc=$?
check_eq "dry run exits 0" "$rc" 0
check_eq "dry run is eligible" "$(json_get '["eligible"]' <<<"$plan")" True
check_eq "dry run targets <repo>/main" "$(json_get '["after"]["source_worktree"]' <<<"$plan")" "$repo/main"
check_eq "dry run changes nothing" "$(tree_of "$repo")" "$before"

section "dry run warns about personal skill symlinks into the repo"
repo=$(make_repo skill)
home=$WORK/skill-home
mkdir -p "$home/.claude/skills" "$home/.gemini/config/skills" "$home/.codex/skills" "$WORK/other"
ln -s "$repo" "$home/.claude/skills/whole"
ln -s "$repo/sub" "$home/.gemini/config/skills/nested"
ln -s "$WORK/other" "$home/.codex/skills/unrelated"
warnings=$(cd "$repo" && HOME=$home bash "$M" | json_get '["warnings"]')
check "link to the repo root reported with its new target" \
  grep -qF "ln -sfn $repo/main $home/.claude/skills/whole" <<<"$warnings"
check "link into a subdirectory reported with its new target" \
  grep -qF "ln -sfn $repo/main/sub $home/.gemini/config/skills/nested" <<<"$warnings"
check "unrelated link not reported" bash -c "! grep -qF unrelated <<<\"\$1\"" _ "$warnings"
git clone -q "$WORK/skill.up" "$home/.agents/skills/inplace" && touch "$home/.agents/skills/inplace/SKILL.md"
warnings=$(cd "$home/.agents/skills/inplace" && HOME=$home bash "$M" | json_get '["warnings"]')
check "repo that is itself a skill directory reported" \
  grep -qF "$home/.agents/skills/inplace is itself a skill in $home/.agents/skills" <<<"$warnings"
check_eq "plain repo outside the skills directories: no skill warning" \
  "$(cd "$repo" && touch SKILL.md && HOME=$home bash "$M" | json_get '["warnings"]' | grep -c 'is itself a skill')" 0

section "convert a dirty checkout (staged, unstaged, untracked, ignored, top-level main/)"
repo=$(make_repo dirty)
(cd "$repo"
 echo stashed >>a.txt && git stash -q
 echo staged >>a.txt && git add a.txt && echo unstaged >>a.txt
 echo new >new.txt && echo SECRET=1 >.env && mkdir -p main && echo x >main/x.txt)
state=$(state_of "$repo")
reflog=$(git -C "$repo" reflog | wc -l)
stash=$(git -C "$repo" stash list | wc -l)
out=$(cd "$repo/main" && bash "$M" --apply); rc=$?
check_eq "apply exits 0 (run from a subdirectory)" "$rc" 0
check_eq "result reports migrated" "$(json_get '["migrated"]' <<<"$out")" True
check ".bare is a bare repo" test "$(git --git-dir="$repo/.bare" config --bool core.bare)" = true
check_eq ".git is a gitfile" "$(cat "$repo/.git")" "gitdir: ./.bare"
check_eq "only .bare, .git and main/ at the root" "$(ls -A "$repo" | tr '\n' ' ')" ".bare .git main "
check_eq "status, staged and unstaged changes preserved" "$(state_of "$repo/main")" "$state"
check "ignored .env moved along" test -f "$repo/main/.env"
check "top-level main/ dir of the project kept" test -f "$repo/main/main/x.txt"
check_eq "HEAD reflog preserved" "$(git -C "$repo/main" reflog | wc -l)" "$reflog"
check_eq "stash preserved" "$(git -C "$repo/main" stash list | wc -l)" "$stash"
check "git works from the container root" git -C "$repo" rev-parse --git-common-dir
check_eq "worktree.sh sees the bare layout" \
  "$(cd "$repo" && bash "$SCRIPTS/worktree.sh" config | json_get '["layout"]')" bare
check_eq "worktree.sh source_worktree = main/" \
  "$(cd "$repo" && bash "$SCRIPTS/worktree.sh" config | json_get '["source_worktree"]')" "$repo/main"

section "blockers (nothing changes, exit 1)"
plan=$(cd "$repo" && bash "$M"); rc=$?
check_eq "already bare: exit 1" "$rc" 1
check "already bare: reason given" grep -q 'already a bare-repo' <<<"$plan"

blocked() {  # blocked <name> <pattern> <setup command...>
  local name=$1 pattern=$2 r before out rc
  shift 2
  r=$(make_repo "blk-$name")
  (cd "$r" && "$@") >/dev/null 2>&1
  before=$(tree_of "$r")
  out=$(cd "$r" && bash "$M" --apply 2>&1); rc=$?
  check_eq "$name: exit 1" "$rc" 1
  if grep -q -- "$pattern" <<<"$out"; then pass "$name: reason given"; else fail "$name: reason given ($out)"; fi
  check_eq "$name: untouched" "$(tree_of "$r")" "$before"
}
blocked submodule "submodules" touch .gitmodules
blocked detached "detached" git checkout -q --detach
blocked non-default "not the default branch" git switch -qc feature
blocked merge "merge is in progress" bash -c 'git switch -qc other HEAD~1 && echo x >a.txt && git commit -qam x &&
  git switch -q main && git merge -q other'
blocked index-lock "index.lock" touch .git/index.lock
blocked tmp-exists "already exists" mkdir .sop-migrate-tmp
blocked sop-leftover "earlier spec-ops-pipeline run" git worktree add -q -b sop/old ../sop-old

section "agent config is reachable from the container root"
repo=$(make_repo agent)
(cd "$repo" && mkdir -p .claude/skills/demo && echo skill >.claude/skills/demo/SKILL.md &&
 echo rules >AGENTS.md && git add -A && git commit -qm agent && echo local >CLAUDE.md)
plan=$(cd "$repo" && bash "$M")
check_eq "plan lists the root links" \
  "$(json_get '["after"]["root_links"]' <<<"$plan" | python3 -c 'import ast,sys; print(sorted(l["path"].rsplit("/",1)[1] for l in ast.literal_eval(sys.stdin.read())))')" \
  "['.claude', 'AGENTS.md', 'CLAUDE.md']"
out=$(cd "$repo" && bash "$M" --apply); rc=$?
check_eq "apply exits 0" "$rc" 0
check "result lists the root links" grep -qF '"target":"main/.claude"' <<<"$out"
check_eq "root holds .bare, .git, main/ and the links" "$(ls -A "$repo" | tr '\n' ' ')" ".bare .claude .git AGENTS.md CLAUDE.md main "
check_eq "links are relative" "$(readlink "$repo/.claude")" main/.claude
check_eq "skill readable from the root" "$(cat "$repo/.claude/skills/demo/SKILL.md")" skill
check_eq "untracked CLAUDE.md reachable from the root" "$(cat "$repo/CLAUDE.md")" local
check_eq "main/ status unchanged by the links" "$(git -C "$repo/main" status --porcelain)" "?? CLAUDE.md"

repo=$(make_repo agent-rb)
(cd "$repo" && mkdir .claude && echo x >.claude/settings.json && git add -A && git commit -qm agent)
state=$(state_of "$repo") before=$(tree_of "$repo")
mkdir -p "$WORK/lnshim" && printf '#!/usr/bin/env bash\necho "shim: ln fails" >&2; exit 1\n' >"$WORK/lnshim/ln"
chmod +x "$WORK/lnshim/ln"
out=$(cd "$repo" && PATH="$WORK/lnshim:$PATH" bash "$M" --apply 2>&1); rc=$?
check_eq "failing link: exit 2" "$rc" 2
check_eq "failing link: files and .git restored" "$(tree_of "$repo")" "$before"
check_eq "failing link: changes restored" "$(state_of "$repo")" "$state"

section "linked worktrees inside and outside the repo are reconnected"
repo=$(make_repo linked)
git -C "$repo" worktree add -q -b in "$repo/.claude/worktrees/in"
git -C "$repo" worktree add -q -b out "$WORK/linked-out"
(cd "$repo" && bash "$M" --apply >/dev/null 2>&1); rc=$?
check_eq "apply exits 0" "$rc" 0
check_eq "nested worktree works at its new path" \
  "$(git -C "$repo/main/.claude/worktrees/in" rev-parse --path-format=absolute --git-common-dir)" "$repo/.bare"
check_eq "outside worktree works" \
  "$(git -C "$WORK/linked-out" rev-parse --path-format=absolute --git-common-dir)" "$repo/.bare"
check "no prunable worktree entries" bash -c "! git -C '$repo/main' worktree list --porcelain | grep -q '^prunable'"

section "stale worktree entries are warned about and left alone"
repo=$(make_repo stale)
git -C "$repo" worktree add -q --detach "$WORK/st-detached"
git -C "$repo" worktree add -q -b st-branch "$WORK/st-branch"
git -C "$repo" worktree add -q --detach "$WORK/st-locked"
git -C "$repo" worktree add -q --detach "$WORK/st-live"
git -C "$repo" worktree lock "$WORK/st-locked"
sha=$(git -C "$repo" rev-parse HEAD)
for w in detached branch locked; do mv "$WORK/st-$w" "$WORK/st-$w.away"; done
plan=$(cd "$repo" && bash "$M"); rc=$?
check_eq "dry run exits 0" "$rc" 0
check_eq "only the live worktree is linked" \
  "$(json_get '["linked_worktrees"]' <<<"$plan" | python3 -c 'import ast,sys; print([l["path"] for l in ast.literal_eval(sys.stdin.read())])')" \
  "['$WORK/st-live']"
warnings=$(json_get '["warnings"]' <<<"$plan")
check "stale detached entry reported with its HEAD" \
  grep -qF "stale worktree entry $WORK/st-detached (detached HEAD $sha) (git worktree prune removes it)" <<<"$warnings"
check "stale branch entry reported" \
  grep -qF "stale worktree entry $WORK/st-branch (git worktree prune removes it)" <<<"$warnings"
check "locked missing entry: keep it and repair after remounting" \
  grep -qF "locked worktree $WORK/st-locked (detached HEAD $sha) is missing; it may be on unmounted media, so do not prune it if it can come back; after remounting run: git -C $repo/main worktree repair $WORK/st-locked" <<<"$warnings"
out=$(cd "$repo" && bash "$M" --apply 2>&1); rc=$?
check_eq "apply exits 0" "$rc" 0
check "only the live worktree repaired" grep -qF "\"repaired_worktrees\":[\"$WORK/st-live\"]" <<<"$out"
check_eq "live detached worktree works" \
  "$(git -C "$WORK/st-live" rev-parse --path-format=absolute --git-common-dir)" "$repo/.bare"
mv "$WORK/st-locked.away" "$WORK/st-locked"
check "remounted locked worktree: advised repair succeeds" git -C "$repo/main" worktree repair "$WORK/st-locked"
check_eq "remounted locked worktree works" \
  "$(git -C "$WORK/st-locked" rev-parse --path-format=absolute --git-common-dir)" "$repo/.bare"

section "a root file named HEAD"
repo=$(make_repo headfile)
(cd "$repo" && echo x >HEAD && git add -- HEAD && echo y >>HEAD)
status=$(git -C "$repo" status --porcelain)
(cd "$repo" && bash "$M" --apply >/dev/null 2>&1); rc=$?
check_eq "apply exits 0" "$rc" 0
check_eq "status preserved" "$(git -C "$repo/main" status --porcelain)" "$status"
check_eq "file contents preserved" "$(cat "$repo/main/HEAD")" $'x\ny'

section "rollback restores the original repository"
for step in "worktree add" "worktree repair"; do
  repo=$(make_repo "rb-${step// /-}")
  git -C "$repo" worktree add -q -b out "$WORK/rb-${step// /-}-out"
  (cd "$repo" && echo dirty >>a.txt && git add a.txt && echo more >>a.txt && echo u >u.txt)
  state=$(state_of "$repo") before=$(tree_of "$repo")
  shim_fail_once "$step"
  out=$(cd "$repo" && PATH="$WORK/shim:$PATH" bash "$M" --apply 2>&1); rc=$?
  check_eq "failing '$step': exit 2" "$rc" 2
  check "failing '$step': reports restore" grep -q 'back to its original state' <<<"$out"
  check_eq "failing '$step': files and .git restored" "$(tree_of "$repo")" "$before"
  check_eq "failing '$step': changes restored" "$(state_of "$repo")" "$state"
  check "failing '$step': linked worktree still works" git -C "$WORK/rb-${step// /-}-out" status
done

# field <plan> <key>: one list of the plan, one item per line.
field() { python3 -c 'import json,sys; print(*json.load(sys.stdin)[sys.argv[1]], sep="\n")' "$2" <<<"$1"; }
common_of() { git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null; }

section "a newline in a worktree path blocks and nothing changes"
# odd <name> <worktree dir name>...: each listed worktree is added next to the repo.
odd() {
  local name=$1 r w before out rc
  shift
  r=$(make_repo "nl-$name")
  for w in "$@"; do git -C "$r" worktree add -q --detach "$WORK/nl-$name.d/$w"; done
  before=$(tree_of "$r")
  out=$(cd "$r" && bash "$M" --apply 2>/dev/null); rc=$?
  check_eq "$name: exit 1" "$rc" 1
  check "$name: reason given" grep -qi newline <<<"$(field "$out" blockers)"
  check "$name: not called stale" bash -c "! grep -q 'worktree entry' <<<\"\$1\"" _ "$(field "$out" warnings)"
  check_eq "$name: untouched" "$(tree_of "$r")" "$before"
  for w in "$@"; do
    check_eq "$name: worktree $(printf %q "$w") still connected" "$(common_of "$WORK/nl-$name.d/$w")" "$r/.git"
  done
}
odd middle $'n\nl'
odd locked-line $'x\nlocked'
odd prunable-line $'x\nprunable'
odd bare-line $'x\nbare'
odd head-line $'x\nHEAD 0123abc'
odd head-prunable $'x\nHEAD 0123abc\nprunable'
odd trailing $'x\n' x

section "tabs in a worktree path are kept"
repo=$(make_repo tabs)
wt=$WORK/$'in\tner\t'
git -C "$repo" worktree add -q --detach "$wt"
(cd "$repo" && bash "$M" --apply >/dev/null 2>&1); rc=$?
check_eq "apply exits 0" "$rc" 0
check_eq "worktree works" "$(common_of "$wt")" "$repo/.bare"

section "a locked worktree with an empty mount dir is left out of the repair"
repo=$(make_repo mount)
git -C "$repo" worktree add -q --detach "$WORK/mnt"
git -C "$repo" worktree add -q --detach "$WORK/mnt-live"
git -C "$repo" worktree lock "$WORK/mnt"
mv "$WORK/mnt" "$WORK/mnt.away" && mkdir "$WORK/mnt"
plan=$(cd "$repo" && bash "$M")
check "reported as locked and missing" grep -qF "locked worktree $WORK/mnt (detached HEAD" <<<"$(field "$plan" warnings)"
out=$(cd "$repo" && bash "$M" --apply 2>/dev/null); rc=$?
check_eq "apply exits 0" "$rc" 0
check "warning mentions the leftover .git file" grep -q 'may leave a .git file' <<<"$(field "$plan" warnings)"
check "only the live worktree repaired" grep -qF "\"repaired_worktrees\":[\"$WORK/mnt-live\"]" <<<"$out"
check_eq "live worktree works" "$(common_of "$WORK/mnt-live")" "$repo/.bare"

section "a skipped entry that git worktree repair would fail on blocks"
# skip_blocked <name> <pattern> <worktree path, {r} = repo> <setup using $p>
skip_blocked() {
  local name=$1 pattern=$2 r p before out rc
  r=$(make_repo "sk-$name")
  p=${3//\{r\}/$r}
  git -C "$r" worktree add -q --detach "$p"
  git -C "$r" worktree add -q --detach "$WORK/sk-$name-live"
  git -C "$r" worktree lock "$p"
  mv "$p" "$WORK/sk-$name.away"
  eval "$4"
  before=$(tree_of "$r")
  out=$(cd "$r" && bash "$M" --apply 2>/dev/null); rc=$?
  check_eq "$name: exit 1" "$rc" 1
  check "$name: reason names the path" grep -qF "skipped worktree entry $p $pattern" <<<"$(field "$out" blockers)"
  check_eq "$name: untouched" "$(tree_of "$r")" "$before"
}
skip_blocked file "is not a directory" "$WORK/sk-file-wt" 'echo x >"$p"'
skip_blocked dangling "is not a directory" "$WORK/sk-dangling-wt" 'ln -s "$WORK/nowhere" "$p"'
skip_blocked inside "is inside the repository" "{r}/sk-in" 'mkdir "$p"'
if (($(id -u))); then
  skip_blocked readonly "is a directory you cannot write to" "$WORK/sk-ro-wt" 'mkdir -m 555 "$p"'
  chmod 755 "$WORK/sk-ro-wt"
else
  printf '  skip read-only mount dir (running as root)\n'
fi

section "another repository at a registered path blocks and is not rewritten"
for kind in worktree clone; do
  repo=$(make_repo "fr-$kind")
  other=$(make_repo "fr-$kind-other")
  p=$WORK/fr-$kind-wt
  git -C "$repo" worktree add -q --detach "$p"
  mv "$p" "$p.away"
  if [[ $kind == worktree ]]; then git -C "$other" worktree add -q --detach "$p"
  else git clone -q "$other" "$p"
  fi
  before=$(tree_of "$repo") theirs=$(tree_of "$p") gitfile=$(cat "$p/.git" 2>/dev/null)
  out=$(cd "$repo" && bash "$M" --apply 2>/dev/null); rc=$?
  check_eq "$kind: exit 1" "$rc" 1
  check "$kind: reason names the path" grep -qF "$p/.git " <<<"$(field "$out" blockers)"
  check_eq "$kind: repository untouched" "$(tree_of "$repo")" "$before"
  check_eq "$kind: other checkout untouched" "$(tree_of "$p")" "$theirs"
  check_eq "$kind: other gitfile untouched" "$(cat "$p/.git" 2>/dev/null)" "$gitfile"
done

section "a directory without .git that git does not call prunable or locked blocks"
repo=$(make_repo nogit)
git -C "$repo" worktree add -q --detach "$WORK/nogit-wt"
mkdir -p "$WORK/nogitshim"
cat >"$WORK/nogitshim/git" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"worktree list --porcelain") $REAL_GIT "\$@"; printf 'worktree $WORK/gone\nHEAD 0123abc\ndetached\n\n' ;;
  *) exec $REAL_GIT "\$@" ;;
esac
EOF
chmod +x "$WORK/nogitshim/git"
out=$(cd "$repo" && PATH="$WORK/nogitshim:$PATH" bash "$M" --apply 2>/dev/null); rc=$?
check_eq "exit 1" "$rc" 1
check "reason names the path" grep -qF "worktree directory $WORK/gone was not found" <<<"$(field "$out" blockers)"

section "repair commands can be pasted"
repo=$(make_repo "sp ace")
git -C "$repo" worktree add -q --detach "$WORK/lk out"
git -C "$repo" worktree add -q --detach "$repo/lk in"
for w in "$WORK/lk out" "$repo/lk in"; do git -C "$repo" worktree lock "$w" && mv "$w" "$w.away"; done
mv "$repo/lk in.away" "$WORK/lk-in.away"
warnings=$(field "$(cd "$repo" && bash "$M")" warnings)
q() { printf %q "$1"; }
check "outside path quoted" grep -qF \
  "after remounting run: git -C $(q "$repo/main") worktree repair $(q "$WORK/lk out")" <<<"$warnings"
check "inside path: old and new location" grep -qF \
  "repair the path where it reappears: git -C $(q "$repo/main") worktree repair $(q "$repo/lk in") or git -C $(q "$repo/main") worktree repair $(q "$repo/main/lk in")" <<<"$warnings"
git -C "$repo" checkout -q --detach
warnings=$(field "$(cd "$repo" && bash "$M")" warnings)
check "<branch> placeholder is not quoted" grep -qF "git -C $(q "$repo")/<branch> worktree repair" <<<"$warnings"
git -C "$repo" checkout -q main
home="$WORK/q home"
mkdir -p "$home/.claude/skills" && ln -s "$repo" "$home/.claude/skills/the link"
warnings=$(field "$(cd "$repo" && HOME=$home bash "$M")" warnings)
check "skill symlink command quoted" grep -qF \
  "ln -sfn $(q "$repo/main") $(q "$home/.claude/skills/the link")" <<<"$warnings"
repo=$(make_repo "q home/.agents/skills/in place") && touch "$repo/SKILL.md"
warnings=$(field "$(cd "$repo" && HOME=$home bash "$M")" warnings)
check "skill-directory command quoted" grep -qF "ln -s <new repo path>/main $(q "$repo")" <<<"$warnings"

section "a control character in a path gives valid JSON"
repo=$(make_repo ctrl)
git -C "$repo" worktree add -q --detach "$WORK/"$'c\001d'
plan=$(cd "$repo" && bash "$M"); rc=$?
check_eq "exit 0" "$rc" 0
check_eq "path round-trips" "$(json_get '["linked_worktrees"][0]["path"]' <<<"$plan")" "$WORK/"$'c\001d'

section "slow git worktree list (migrate_to_bare.sh)"
repo=$(make_repo slow)
git -C "$repo" worktree add -q --detach "$WORK/slow-live"
mkdir -p "$WORK/slowgit"
cat >"$WORK/slowgit/git" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"worktree list --porcelain")
    $REAL_GIT "\$@"; sleep 0.3
    for ((i = 0; i < 1500; i++)); do printf 'worktree /nonexistent/%d\nHEAD 0123abc\ndetached\nprunable gone\n\n' "\$i"; done ;;
  *) exec $REAL_GIT "\$@" ;;
esac
EOF
chmod +x "$WORK/slowgit/git"
plan=$(cd "$repo" && PATH="$WORK/slowgit:$PATH" bash "$M"); rc=$?
check_eq "exit 0" "$rc" 0
check_eq "live worktree linked" "$(json_get '["linked_worktrees"][0]["path"]' <<<"$plan")" "$WORK/slow-live"
check "last entry read" grep -qF "stale worktree entry /nonexistent/1499 " <<<"$plan"

section "rollback with a stale entry"
repo=$(make_repo rb-stale)
git -C "$repo" worktree add -q --detach "$WORK/rbs-gone"
git -C "$repo" worktree add -q --detach "$WORK/rbs-live"
mv "$WORK/rbs-gone" "$WORK/rbs-gone.away"
before=$(tree_of "$repo")
shim_fail_once "worktree repair"
(cd "$repo" && PATH="$WORK/shim:$PATH" bash "$M" --apply >/dev/null 2>&1); rc=$?
check_eq "exit 2" "$rc" 2
check_eq "restored" "$(tree_of "$repo")" "$before"
check "stale entry still listed" grep -qxF "worktree $WORK/rbs-gone" <<<"$(git -C "$repo" worktree list --porcelain)"
check_eq "live worktree works" "$(common_of "$WORK/rbs-live")" "$repo/.git"

section "skill files mention no specific project"
project=nex; project+=us   # split so this file does not match itself
if grep -rqi "$project" "$SKILL_DIR"; then fail "no project name in skill files"; else pass "no project name in skill files"; fi

finish
