# Scripts and worktree layout

Script paths are relative to the skill directory (`SKILL_DIR` in SKILL.md).

## Scripts
| Script | Purpose | Exit codes |
| :--- | :--- | :--- |
| `scripts/preflight.sh --agent X [--fetch]` | The Lead's one-call preflight (SKILL.md step 0): one compact JSON line with `runtime` (`detect_runtime.sh`), `config`, `leftovers` (`worktree.sh status`), `run` (`rundir`), `pr` (`pr.sh preflight`), `baseline` (the step 0 baseline command in `source_worktree`), `base_check` (`default_base` vs `HEAD`; may carry `fetch_error` when the `--fetch` fetch failed and the remote base may be stale, or `error` when `default_base` does not resolve) and `docker_pool` (`worktree.sh pool`); the parts run in parallel; a failing part becomes `{"error":…}` with its last stderr line; `--fetch` fetches `default_base`'s remote first (nothing else fetches: `pr.sh preflight` only checks the branch with `git ls-remote`) | 0 printed, 2 usage |
| `scripts/detect_runtime.sh [--agent X]` | Ecosystem + model JSON | 0 ok, 2 usage |
| `scripts/worktree.sh config\|path\|create\|integrate\|remove\|list\|status\|provision\|rundir\|pool\|sync` | Layout-aware worktree lifecycle with auto-provisioning; `integrate` builds a stage's `sop-stage/<n>` branch; `status` adds state, base, ahead count and change counts per task/stage; `rundir [--archive]` creates (or archives) the persistent run dir; `remove` runs `docker compose down` for the worktree's own Compose projects first and then removes the Compose networks left without containers (the worktree directory's default project, the project its root compose file resolves to via `docker compose config`, and the projects it stopped); `SOP_COMPOSE_DOWN=0` skips both; Docker calls are bounded where `timeout` exists (`SOP_DOCKER_TIMEOUT` for each Docker query, also in `pool`, default 30 s; `SOP_COMPOSE_DOWN_TIMEOUT` per `compose down`, default 120 s; on timeout it warns and continues); it deletes the branch only if merged into the source worktree's `HEAD`, or with `--pr-merged` (also a squash- or rebase-merged PR); a stage branch rebuildable from its task branches is deleted too; a worktree whose directory is gone is cleaned up (exit 2, nothing removed, if it is locked, even when its directory exists, if two entries share its path, or if the directory's `.git` is missing or broken or it belongs to another worktree); `pool [--prune]` reports Docker address-pool capacity (JSON: total/used/free slots, `per_worktree` = networks one worktree's root Compose project takes, orphaned Compose networks; `--project`/`--compose-dir` limit the orphans; `--prune` removes the orphans; read-only otherwise; `{"docker":false,...}` without a daemon; `{"docker":true,"error":"...","pruned":[...]}` without counts when Docker data cannot be read or parsed); `sync` fast-forwards `source_worktree`'s branch to its upstream (JSON) | 0 ok, 1 merge conflict (`integrate`), dirty/missing (`status --check`) or skipped (`sync`, nothing changed), 2 error (incl. unknown `pool` argument; `pool` exits 0 even without docker) |
| `scripts/pr.sh preflight\|open\|merge\|state` | Opens an approved task's PR (push, `gh pr create`, reusing an open one) and merges it after its checks pass, deleting the remote branch only once the PR is `MERGED` (else `merge-pending`, branch kept; a branch with newer commits than the PR's head is kept too); `state` reports a PR's `OPEN` / `MERGED` / `CLOSED`; one JSON line on stdout. `preflight` = can PRs be opened at all. Never uses `--admin` | 0 ok, 1 not done (JSON says why), 2 usage |
| `scripts/run_logged.sh <log> '<command>'` | Runs a command with its output in a log file; prints a one-line summary (plus the tail on failure) | the command's exit code, 2 usage or log cannot be written (the command is not run) |
| `scripts/check_scope.sh <wt> <whitelist> [--base ref]` | Whitelist gate on all changes | 0 ok, 1 violations, 2 usage or git error |
| `scripts/check_scope.sh --list <dir> <whitelist>` · `--overlap <dir> <whitelist>...` | Spec-time: tracked files a whitelist covers · files (`OVERLAP`) and patterns (`POSSIBLE`) shared between whitelists | 0 ok, 1 `OVERLAP` found, 2 usage or git error |
| `scripts/migrate_to_bare.sh [--apply]` | Plan (default) or perform the in-place conversion to the bare-repo worktree layout; see [bare-layout.md](bare-layout.md) | 0 ok, 1 blocked, 2 failed + rolled back, 3 rollback incomplete |
| `scripts/wt.sh add\|remove\|list\|status\|link-config` | For people, not the Lead: everyday branch worktrees in the bare layout; `link-config` re-syncs the agent-config symlinks at the container root | 0 ok, 1 dirty/missing (`status --check`), 2 error |

The script tests live in the source repository's `tests/` directory, not in the installed skill.

## Worktree layout
Detected automatically; nothing to configure per repo. A standard repo can be converted to
the bare layout in place (preflight step 3, [bare-layout.md](bare-layout.md)).

| | Bare container (`<root>/.bare` + `<root>/main/`) | Standard repo (`.git` in the checkout) |
| :--- | :--- | :--- |
| Task worktree | `<root>/sop/<slug>` (dir = branch name) | `<parent>/worktrees/<repo>/<slug>` |
| Stage worktree | `<root>/sop-stage/<id>` | `<parent>/worktrees/<repo>/_stage-<id>` |
| Source (Lead's checkout) | worktree on the default branch, e.g. `<root>/main` | the main checkout |
| Default base | `origin/<default branch>` (else `<default branch>`) | `HEAD` |

Provisioning (both layouts): each new task/stage worktree gets the source worktree's
gitignored, untracked `.env` / `.env.*` files copied (mode kept) and `.venv` dirs symlinked,
so tests run there like in the source. Paths not gitignored in the new worktree are
skipped and never become changes; so is a link whose ignore pattern matches directories only
(ignore `.venv`, not `.venv/`). Configured `provision` paths must be repo-relative and
`copyMode` an octal or symbolic mode, else exit 2 before a worktree is created. Disable with `SOP_PROVISION=0`. Workers must not edit
these files or install into a linked venv (it is the source worktree's) — the spec
template says so.

Overrides, only for a repo that deviates: env `SOP_WORKTREE_ROOT`, or
`.agents/spec-ops-pipeline.json` (in `SOP_CONFIG`, the worktree toplevel, or — bare layout — the
default-branch worktree or the container root) with keys `worktreeRoot`, `pathStyle`
(`slug`|`branch`), `defaultBase`, `sourceWorktree`, `provision`
(`{"copy": [...], "link": [...], "copyMode": "644"}`, replaces auto-discovery),
`maxParallel` (an integer >= 1, default 4; else exit 2), `workerNotes`, `offerBareLayout` (`false` = never offer the conversion),
`autoMergeRisk` (Risk levels whose PRs are merged automatically, default `["L", "M"]`; env
`SOP_AUTO_MERGE_RISK=L,M|none`) and `mergeMethod` (`squash` (default) | `merge` | `rebase`; env
`SOP_MERGE_METHOD`) and `autoCleanup` (default `true`; env `SOP_AUTO_CLEANUP=1|0`); see
`worktree.sh --help`. The repo-independent keys (`maxParallel`, `workerNotes`,
`offerBareLayout`, `autoMergeRisk`, `mergeMethod`, `autoCleanup`) can also be set for every repo
in the user config, `spec-ops-pipeline/config.json` under `$XDG_CONFIG_HOME` (default: `$HOME` + `/.config`; env
`SOP_USER_CONFIG`); the repo config wins key by key.
`pr.sh` reads `SOP_PR_TIMEOUT` (seconds to wait for checks, default 1800) and
`SOP_PR_CHECKS_DELAY` (seconds before re-asking for checks not reported yet, or for the merge
state of a PR not `MERGED` yet, default 20).
Branch prefixes: `SOP_BRANCH_PREFIX` (tasks, default `sop/`), `SOP_STAGE_PREFIX` (stages, default `sop-stage/`).
