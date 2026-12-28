# Spec Ops Pipeline

**English** | [繁體中文](README.zh-TW.md)

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Shell: Bash](https://img.shields.io/badge/shell-bash-4EAA25.svg)
![Agents: Claude Code · Codex · Antigravity](https://img.shields.io/badge/agents-Claude%20Code%20%C2%B7%20Codex%20%C2%B7%20Antigravity-blueviolet.svg)

Stop letting a single AI agent "quickly fix" things across your repository, touch unrelated
files, and grade its own homework.

**Spec Ops Pipeline** turns codebase audits and multi-file refactoring into a
**disciplined, parallel Lead-Worker pipeline** — giving you **strict file-scope guarantees,
independent code review, parallel subagent speed, and a lean context window** while keeping
your main checkout 100% untouched.

## Table of contents

- [Why](#why)
- [Key benefits](#key-benefits)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [Configuration](#configuration)
- [Scripts](#scripts)
- [Project structure](#project-structure)
- [Testing](#testing)
- [Contributing](#contributing)
- [License](#license)

## Why

When one agent both audits and edits your code in a single checkout, changes sprawl across
unrelated files, tests flood the context window, and self-reviews miss subtle regressions.

| Common single-agent pain point | With Spec Ops Pipeline |
| :--- | :--- |
| **Scope creep** — agent edits "just one more file" outside the task | **Hard scope gate** — `check_scope.sh` rejects any change outside the task's file whitelist |
| **Self-grading bias** — the same agent writes and approves its own code | **Strict role separation** — the Lead never edits code; Workers never approve or merge their own work |
| **Dirty working tree** — half-baked edits pollute your active checkout | **Isolated git worktrees** — your main checkout is checksummed before and after, remaining completely untouched |
| **Context bloat & high token cost** — test logs and multi-file edits exhaust context | **Lean context & smart routing** — test outputs are summarized to 1 line, large runs split across sessions, and Workers use faster models |
| **Slow sequential fixes** — fixing 5 issues takes 5× the wall-clock time | **Parallel & staged execution** — independent tasks run simultaneously; dependent tasks run in verified stages |

To enforce this, the skill strictly separates responsibilities:

| Role | May | Must not |
| :--- | :--- | :--- |
| **Lead** (reviewer / orchestrator) | Read and search code, run tests and linters, write specs and reviews, manage worktrees; after your checkpoint approval, commit approved work and open / merge its PR | Edit application files — anywhere; merge a task that was not approved |
| **Worker** (subagent) | Edit files matched by its whitelist, inside its own worktree, until the DoD passes | Touch non-whitelisted files, commit, push, or leave its worktree |

## Key benefits

### 🛡️ Zero unintended blast radius
- **Guaranteed clean main checkout**: The Lead records a cryptographic baseline of your working tree before starting and verifies it at close-out. The only change it then makes there is the cleanup's fast-forward to your merged PRs, and only when the checkout has no uncommitted changes or local commits.
- **Enforced file whitelists**: Every task gets an explicit glob whitelist (`<slug>.wl`). `check_scope.sh` blocks committed, staged, unstaged, or untracked changes outside that boundary.
- **Human-in-the-loop control**: Nothing is dispatched until you approve the decision matrix and specs. That one approval also covers the commit, push and PR of every task that passes review; whether the PR is merged for you is your `autoMergeRisk` setting (by default every L/M-risk PR; H-risk PRs are yours to merge), and by default (`autoCleanup`) it also covers cleaning up after each merged PR.

### 🔍 Higher code quality through adversarial verification
- **Evidence-based read-only audit**: Produces a structured gap report with `file:line`, severity, concrete evidence, and proposed fixes before a single line of code is touched.
- **Pre-flight DoD validation & Plan Critic**: Definition-of-Done commands are dry-run ahead of time to catch broken tests, and complex/high-risk plans are challenged by a read-only Plan Critic before you review them.
- **Bounded independent code review**: Every Worker's diff is verified against its DoD and reviewed line-by-line on the Lead model by a read-only Reviewer subagent whose findings the Lead verifies (capped at 3 rounds before escalating to you, preventing infinite agent loops).

### ⚡ Faster delivery with safe parallelism
- **Concurrent Worker subagents**: Independent tasks run in parallel inside separate git worktrees; dependent tasks run in dependency-ordered stages (`staged` mode), each building on the verified, integrated result of the previous stage.
- **Ready-to-test worktrees out of the box**: Gitignored `.env` / `.env.*` files are automatically copied and `.venv` directories symlinked into every new worktree so test suites work immediately without manual setup.
- **Self-contained Worker context**: Repo rules from `AGENTS.md` / `CLAUDE.md` and project-specific pitfalls are baked directly into each spec so Workers succeed on the first try.

### 💡 Lean context window & lower token costs
- **1-line log compression**: Every test, linter, and build runs through `run_logged.sh`, returning a single summary line (plus log tail only on failure) so verbose test suites never pollute the Lead's context.
- **Subagent context isolation & persistent run state**: Heavy Phase 1 code reading is offloaded to read-only Scout and Planner subagents, and run state is saved in `<git-common-dir>/sop-run/` so the main thread's context stays clean across the entire run (with optional `/clear` + `resume` session splitting).
- **Zero-switch model routing**: The main thread stays on the fast, cost-effective `worker` model from start to finish — no manual `/model` switching between phases — while dispatching top-tier `lead` subagents (`Planner`, `Plan Critic`, `Reviewer`) only where deep reasoning is needed.

### 🔧 Zero-config & layout-aware
- **Works with your repo as-is**: Automatically adapts to standard git checkouts and bare-repo worktree layouts (`<root>/.bare` + `<root>/main/`), with optional in-place migration (`migrate_to_bare.sh`, dry-run first + automatic rollback) and root-level agent config symlinks.

## How it works

```mermaid
flowchart LR
    subgraph P1["Phase 1 · Audit & Plan"]
    A[0. Preflight] --> B["1. Audit<br/>Planner subagent (lead)"]
    B --> C["2. Spec<br/>dry run + Critic<br/>user approval"]
    end
    C -->|state.json<br/>same session or resume| D["3. Worktree<br/>+ dispatch (worker)"]
    subgraph P2["Phase 2 · Execute & Review"]
    D --> E["4. Gate<br/>scope + DoD"]
    E --> F["5. Review<br/>Reviewer subagent (lead)"]
    F -->|REQUEST_CHANGES| D
    F -->|next stage| D
    F -->|APPROVE| PR["Commit + PR<br/>merge per autoMergeRisk"]
    PR --> G[6. Close-out]
    end
```

1. **Preflight** — detect the runtime and worktree layout, check that the main thread is on
   the `worker` model, check for leftover tasks, and record a baseline of the Lead's checkout.
2. **Audit** — run existing lint/test/type-check commands via `run_logged.sh` (and optional
   parallel [Scouts](skills/spec-ops-pipeline/references/scout.md) for large scopes), then dispatch a read-only
   [Planner subagent](skills/spec-ops-pipeline/references/planner.md) on the `lead` model to produce the gap report,
   the [execution plan](skills/spec-ops-pipeline/references/execution-plan.md) (`independent` or `staged`), and each
   task's [Worker spec](skills/spec-ops-pipeline/references/worker-spec-template.md) and whitelist.
3. **Spec** — verify every cited `file:line` in `source_worktree`, save the artefacts to the
   run dir, check whitelists for overlap, dry-run every DoD command to catch broken or
   unreachable ones, and for larger or riskier plans have a read-only
   [Plan Critic](skills/spec-ops-pipeline/references/plan-critic.md) challenge the specs. The user gets a decision
   matrix (scope, risk, shared resources per task) ahead of the full specs. **Nothing is
   dispatched until the user approves.**
   After approval the Lead writes `state.json` to the run dir and continues directly to step 3
   in the same session (`single`, default — Phase 1 file reading stayed inside the Planner
   subagent and the main thread is already on `worker`). Set `SOP_SESSION_SPLIT=always` (or
   `auto`, or say so at the checkpoint) to start phase 2 in a fresh session via `/clear` and
   `/spec-ops-pipeline resume`.
4. **Worktree + dispatch** — create one worktree per task on branch `sop/<slug>` and
   dispatch the stage's Workers in parallel (see [dispatch.md](skills/spec-ops-pipeline/references/dispatch.md)).
5. **Gate** — run `check_scope.sh`, then re-run every DoD command (through
   `run_logged.sh`); all must pass.
6. **Review** — review the diff against the recorded base using the
   [review checklist](skills/spec-ops-pipeline/references/review-checklist.md): a read-only
   Reviewer subagent on the `lead` model does the review and the main thread verifies its
   findings. On APPROVE the task is committed, pushed and opened as a PR automatically, and the
   PR is merged when `autoMergeRisk` allows it ([rules](#auto-merge-modes)). In staged mode,
   approved tasks are committed locally and merged into `sop-stage/<n>` before the next stage
   starts, and the last stage becomes a single PR; between stages the run stays in the same
   session unless its context has grown large, when the Lead offers a fresh one.
7. **Close-out** — verify the baseline is unchanged and summarise each PR's state. For every
   merged PR, remove its worktrees and local branches, fast-forward your checkout's branch to
   origin (skipped if it has uncommitted changes or local commits), and archive the run dir
   once every task is cleaned up — automatically with `autoCleanup` (default), otherwise after
   asking. PRs left for you to merge (H risk) keep their worktrees; after merging them, run
   `/spec-ops-pipeline cleanup`.

The full procedure lives in [SKILL.md](skills/spec-ops-pipeline/SKILL.md).

## Requirements

- **Bash ≥ 4.4** and **git ≥ 2.31**
- **python3** (used to read and emit JSON configuration)
- An agent runtime that supports skills and subagents:
  [Claude Code](https://docs.claude.com/en/docs/claude-code), Codex CLI, or Antigravity CLI
- Optional: [Node.js](https://nodejs.org/) ≥ 22 (only for the `npx skills` install)
- [GitHub CLI](https://cli.github.com/) (`gh`), logged in, for the automatic PRs; without it tasks are only committed locally

## Installation

Install with the [`skills` CLI](https://github.com/vercel-labs/skills):

```bash
# Current project: installs to .agents/skills/ and links .claude/skills/ etc.
npx skills add cosmo-chang-1701/spec-ops-pipeline

# All projects: installs to ~/.agents/skills/spec-ops-pipeline and links ~/.claude/skills/
npx skills add cosmo-chang-1701/spec-ops-pipeline -g

# All projects, named agents only (no PromptScript warning)
npx skills add cosmo-chang-1701/spec-ops-pipeline -g -a claude-code

# Pick agents explicitly
npx skills add cosmo-chang-1701/spec-ops-pipeline -a claude-code -a codex

# Preview what would be installed
npx skills add cosmo-chang-1701/spec-ops-pipeline --list

# Update / uninstall
npx skills update
npx skills remove spec-ops-pipeline
```

Only the `skills/spec-ops-pipeline/` directory is installed; the README, LICENSE and
`tests/` stay in the repository.

> **Note**: a global install (`-g`) may print
> `✗ spec-ops-pipeline → PromptScript: PromptScript does not support global skill installation`.
> It is harmless and can be ignored. When `-g` is used without `-a` and the CLI detects
> only one installed agent (or `-y` is passed), it also targets every "universal" agent
> that reads `.agents/skills`. PromptScript is one of them but supports project-level
> installs only, so its install fails. This is `skills` CLI behaviour, not a problem with
> this skill: the skill is still installed to `~/.agents/skills/spec-ops-pipeline`
> and linked into `~/.claude/skills/`. To avoid the line, name the agent(s) explicitly,
> e.g. `-g -a claude-code`. With only `-a claude-code`, the CLI copies the skill straight
> into `~/.claude/skills/spec-ops-pipeline` instead of installing it under
> `~/.agents/skills/` (add more `-a` flags for other agents).

### Manual / development install

The repository root is no longer a skill, so do **not** clone it into
`~/.agents/skills/spec-ops-pipeline` (that is also where `npx skills add -g` writes).
Clone it somewhere else and symlink the skill directory:

```bash
git clone https://github.com/cosmo-chang-1701/spec-ops-pipeline.git \
  ~/src/spec-ops-pipeline

ln -s ~/src/spec-ops-pipeline/skills/spec-ops-pipeline \
  ~/.agents/skills/spec-ops-pipeline
ln -s ~/src/spec-ops-pipeline/skills/spec-ops-pipeline \
  ~/.claude/skills/spec-ops-pipeline
```

<!-- legacy-names:start -->
## Migrating from spec-audit-and-refactor

This project was renamed from `spec-audit-and-refactor` (branch prefix `sar/`, env vars `SAR_*`)
to `spec-ops-pipeline` (branch prefix `sop/`, env vars `SOP_*`). There is no backward compatibility: the new
version does not read any old name. Existing users should:

1. **Finish, or archive and clean up, any run in progress with the old version first.** The new
   version does not recognise `.git/sar-run`, `sar/*` / `sar-stage/*` branches or their worktrees.
   With the old version, run `worktree.sh remove ...` for each worktree and
   `worktree.sh rundir --archive`.
2. **Reinstall**: `npx skills remove spec-audit-and-refactor` (add `-g` if installed globally),
   then `npx skills add cosmo-chang-1701/spec-ops-pipeline` (same flags as before). For a manual symlink
   install, re-point or rename the symlinks to `skills/spec-ops-pipeline`.
3. **Rename** `.agents/spec-audit.json` to `.agents/spec-ops-pipeline.json` in your repos.
4. **Rename** every `SAR_*` environment variable to `SOP_*` (for example `SAR_LEAD_MODEL` becomes
   `SOP_LEAD_MODEL`).
5. **Invoke** the skill as `/spec-ops-pipeline` instead of `/spec-audit-and-refactor`.
<!-- legacy-names:end -->

## Usage

Ask your agent in plain language; the skill triggers on requests such as:

```text
Audit src/auth for security issues and fix what you find.
Delegate this refactor to subagents in separate worktrees.
Run a spec-driven Lead-Worker implementation of the plan in docs/plan.md.
Review the worker's branch sop/fix-token-expiry before merging.
```

A typical run pauses twice for your input: once to agree on audit scope, and once to
approve the gap report, specs and execution plan. Because the main thread stays on the `worker`
model and heavy Phase 1 code reading happens inside the `lead` Planner subagent, the run
continues directly in the same session after approval. If you opt into a fresh phase 2 session
(`SOP_SESSION_SPLIT=always` or `auto`), or resume an interrupted run, continue with:

```text
/clear
/spec-ops-pipeline resume
```

Your checkpoint approval covers the commit, push and PR of every approved task (and the merge,
per [`autoMergeRisk`](#auto-merge-modes)) and, with `autoCleanup` (default), the cleanup after
each merged PR. Once you have merged the PRs left to you, finish the cleanup with:

```text
/spec-ops-pipeline cleanup
```

### Default model assignment

| Ecosystem | Main thread (Orchestrator) | `lead` subagents (Planner, Plan Critic, Reviewer) | `worker` subagents (Standard Worker) | High Worker (`worker_high`) | Light Worker | Scout |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| Claude (Claude Code) | `claude-sonnet-5-6` · medium | `claude-opus-5-6` · high | `claude-sonnet-5-6` · medium | `claude-sonnet-5-6` · high | `claude-haiku-5-5` · medium | `claude-haiku-5-5` · medium |
| Gemini 4 (Antigravity, default) | `gemini-helium-high` · high | `gemini-4-neon-high` · high | `gemini-helium-high` · high | `gemini-helium-high` · high | same as Worker | `gemini-helium-high` · high |
| Gemini Helium (Antigravity) | `gemini-helium-high` · high | `gemini-4-neon-high` · high | `gemini-helium-high` · high | `gemini-helium-high` · high | same as Worker | `gemini-helium-high` · high |
| Claude (Antigravity) | `claude-sonnet-5-5-medium` · medium | `claude-opus-5-5-high` · high | `claude-sonnet-5-5-medium` · medium | `claude-sonnet-5-5-high` · high | same as Worker | same as Worker |
| Codex | `gpt-6.2-sol` · medium | `gpt-6.3-astra` · high | `gpt-6.2-sol` · medium | `gpt-6.2-sol` · high | `gpt-6-luna` · medium | `gpt-6-luna` · medium |

Gemini profile: Antigravity's current model (`model` in `~/.gemini/antigravity-cli/settings.json`) picks the row — `Gemini Helium ...` selects `gemini-helium` (Neon is `lead` while it has quota; set `SOP_LEAD_MODEL=gemini-helium-high` when `gemini-4-neon-high` is out of quota or unavailable; Scout uses `gemini-helium-high`; other roles remain Helium), `Claude ...` selects `claude` (`worker_high` uses `claude-sonnet-5-5-high` · high; other non-lead roles use `claude-sonnet-5-5-medium` · medium), and `Gemini Neon ...`, `Gemini Carbon ...`, anything else, or no file selects `gemini-4` (Scout on `gemini-helium-high`). The older `Gemini 4 ...` names still match. In Codex, if `gpt-6.3-astra` is out of quota or unavailable, fall back to `gpt-6.2-sol` · high for `lead` subagents via `SOP_LEAD_MODEL=gpt-6.2-sol`.

Each phase dispatches the right model for the job while keeping the main thread on `worker`:
- **Planner** — a read-only subagent on the `lead` model audits the code, groups findings,
  and drafts the execution plan and Worker specs ([planner.md](skills/spec-ops-pipeline/references/planner.md)); the main
  thread verifies every cited `file:line`, saves the files, and runs the overlap and DoD
  checks.
- **Plan Critic** — a read-only subagent on the `lead` model challenges the specs and
  execution plan before the checkpoint ([plan-critic.md](skills/spec-ops-pipeline/references/plan-critic.md)).
- **Reviewer** — the read-only subagent that reviews each Worker's diff always runs on the
  `lead` model; the main thread verifies its findings.
- **High Worker (`worker_high`)** — assigned to H-risk tasks and cross-module
  wiring/integration tasks (e.g. connecting routes, DI, hooks, config/plumbing across
  modules). A `standard` task that fails its first review is re-dispatched on `worker_high`.
- **Light Worker** — a task gets it only when it is L-risk, mechanical (rename, dead code,
  lint/type fixes), touches at most 5 files, and has a DoD that can tell fixed from unfixed.
  The tier shows in the checkpoint's decision matrix, and a light task that fails its first
  review is re-dispatched on the `worker` model.
- **Scout** — for a large audit scope, read-only scouts sweep it in parallel and return
  `file:line` leads for the Planner to verify.

Override with `SOP_LEAD_MODEL`, `SOP_LEAD_EFFORT`,
`SOP_WORKER_MODEL`, `SOP_WORKER_EFFORT`, `SOP_WORKER_HIGH_MODEL`, `SOP_WORKER_HIGH_EFFORT`,
`SOP_WORKER_LIGHT_MODEL`, `SOP_WORKER_LIGHT_EFFORT`,
`SOP_SCOUT_MODEL`, `SOP_SCOUT_EFFORT`. Details: [models.md](skills/spec-ops-pipeline/references/models.md).

## Configuration

No per-repo setup is required — the worktree layout and defaults are detected
automatically:

| | Bare container (`<root>/.bare` + `<root>/main/`) | Standard repo (`.git` in the checkout) |
| :--- | :--- | :--- |
| Task worktree | `<root>/sop/<slug>` | `<parent>/worktrees/<repo>/<slug>` |
| Stage worktree | `<root>/sop-stage/<id>` | `<parent>/worktrees/<repo>/_stage-<id>` |
| Default base | `origin/<default branch>` | `HEAD` |
| Run dir | `<root>/.bare/sop-run/` | `<repo>/.git/sop-run/` |

The run dir (`worktree.sh rundir`) holds the plan, specs, whitelists, logs and `state.json`
of the current run. It sits in the git common dir, so it never shows up as a change, is
shared by all worktrees, and survives a new agent session.

For repos that deviate, add `.agents/spec-ops-pipeline.json`:

```json
{
  "worktreeRoot": "../wt",
  "pathStyle": "slug",
  "defaultBase": "origin/main",
  "provision": { "copy": [".env.local"], "link": [".venv"], "copyMode": "644" },
  "maxParallel": 4,
  "workerNotes": "Run tests with `make test`, never `pytest` directly.",
  "offerBareLayout": false,
  "autoMergeRisk": ["L", "M"],
  "mergeMethod": "squash",
  "autoCleanup": true
}
```

`maxParallel` must be an integer of at least 1 (default `4`); anything else is an error (exit 2).
Configured `provision` paths must be repo-relative and `copyMode` an octal or symbolic mode; both
are checked before a worktree is created. A link such as `.venv` is made only if the ignore
pattern also matches a symlink: write `.venv` in `.gitignore`, not `.venv/`.

Settings you want in every repo go in the user config, `~/.config/spec-ops-pipeline/config.json`
(or `$XDG_CONFIG_HOME/spec-ops-pipeline/config.json`; env `SOP_USER_CONFIG` names another file).
It takes the repo-independent keys `autoMergeRisk`, `mergeMethod`, `autoCleanup`, `maxParallel`,
`workerNotes` and `offerBareLayout`; a repo's `.agents/spec-ops-pipeline.json` overrides it key by key.

```json
{
  "autoMergeRisk": ["L", "M"],
  "mergeMethod": "squash"
}
```

<a id="auto-merge-modes"></a>
Every task that passes review gets a PR. `autoMergeRisk` lists the risk levels whose PRs the
Lead then merges (after the PR's checks pass, never with `--admin`, deleting the remote branch
afterwards). The default, `["L", "M"]`, leaves only H-risk PRs to you; `[]` leaves all of them,
`["L", "M", "H"]` none. The removed `autoMerge` / `SOP_AUTO_MERGE` settings are an error
until you replace them, so an old `"manual"` opt-out never turns into auto-merging. A PR is
merged only if its task was also approved in review round 1 and not escalated to a higher
Worker tier; in `staged` mode the single PR is merged only if every task qualifies.

`mergeMethod` is `squash` (default), `merge` or `rebase`. You can change the list, or a single
task's Merge value, when you approve the checkpoint.

`autoCleanup` (default `true`) lets the Lead clean up after merged PRs without asking: remove
the task and stage worktrees and their local branches (also squash- or rebase-merged ones, once
`gh` confirms the PR is merged), fast-forward your checkout's branch to origin, and archive the
run dir when nothing is left. It never uses `--force`: a worktree with uncommitted changes is
kept and reported, and the fast-forward is skipped if your checkout has uncommitted changes or
local commits. Set it to `false`, or say "no cleanup" at the checkpoint, to be asked instead.
`remove` also deletes the worktree's unused Docker Compose networks, so their address-pool slots
are returned. Before creating a stage's worktrees the Lead checks `worktree.sh pool` and, when
the pool is short, asks you to approve `worktree.sh pool --prune` at the checkpoint (it removes
the unused Compose networks of every project on the machine; Compose recreates them on demand).

| Environment variable | Effect |
| :--- | :--- |
| `SOP_WORKTREE_ROOT` | Override the worktree root (wins over `worktreeRoot`) |
| `SOP_CONFIG` | Path to a config file to use instead of `.agents/spec-ops-pipeline.json` |
| `SOP_USER_CONFIG` | Path to the user config (default `~/.config/spec-ops-pipeline/config.json`) |
| `SOP_PROVISION=0` | Disable auto-provisioning of `.env` / `.venv` |
| `SOP_BRANCH_PREFIX` | Task branch prefix (default `sop/`) |
| `SOP_STAGE_PREFIX` | Stage branch prefix (default `sop-stage/`) |
| `SOP_ECOSYSTEM` | Force the runtime ecosystem (`claude`, `gemini`, `codex`) |
| `SOP_SESSION_SPLIT` | Fresh session for phase 2: `never` (default; continue in the same session), `always`, or `auto` (split for runs with an H-risk task, 3+ tasks or stages) |
| `SOP_AUTO_MERGE_RISK` | Risk levels to auto-merge, e.g. `L,M`, or `none` (wins over `autoMergeRisk`) |
| `SOP_MERGE_METHOD` | `squash`, `merge` or `rebase` (wins over `mergeMethod`) |
| `SOP_AUTO_CLEANUP` | `1` or `0` (wins over `autoCleanup`) |
| `SOP_PR_TIMEOUT` | Seconds `pr.sh merge` waits for a PR's checks (default `1800`) |
| `SOP_PR_CHECKS_DELAY` | Seconds before `pr.sh` asks again when a PR has no checks yet, or GitHub does not show it as merged yet after a merge (default `20`) |
| `SOP_DOCKER_TIMEOUT` | Seconds `worktree.sh` waits for a Docker query to answer (default `30`) |
| `SOP_COMPOSE_DOWN_TIMEOUT` | Seconds `worktree.sh remove` waits for `docker compose down` (default `120`) |
| `SOP_COMPOSE_DOWN=0` | Do not stop Compose projects or reclaim their networks when removing a worktree |
| `SOP_LOG_TAIL` | Lines of log `run_logged.sh` prints on failure (default `40`) |

See `skills/spec-ops-pipeline/scripts/worktree.sh --help` for the full resolution rules.

## Scripts

All scripts can also be used on their own.

| Script | Purpose |
| :--- | :--- |
| [`preflight.sh`](skills/spec-ops-pipeline/scripts/preflight.sh) | The Lead's one-call preflight: prints one JSON line with the runtime, config, leftovers, run dir, PR readiness, baseline, base check and Docker pool |
| [`detect_runtime.sh`](skills/spec-ops-pipeline/scripts/detect_runtime.sh) | Detect the agent ecosystem and print the `lead`, `worker`, `worker_high`, `worker_light` and `scout` models as JSON |
| [`worktree.sh`](skills/spec-ops-pipeline/scripts/worktree.sh) | Layout-aware worktree lifecycle: `config`, `path`, `create`, `integrate`, `remove`, `list`, `status`, `provision`, `rundir`, `pool`, `sync`; `pool [--prune]` reports free Docker address-pool slots and orphaned Compose networks, and `remove` also deletes the worktree's unused Compose networks |
| [`run_logged.sh`](skills/spec-ops-pipeline/scripts/run_logged.sh) | Run a command with its output in a log file; print a one-line summary (plus the tail on failure) and keep the exit code |
| [`pr.sh`](skills/spec-ops-pipeline/scripts/pr.sh) | `preflight` / `open` / `merge` / `state`: check that PRs can be opened, push a task branch and open (or reuse) its PR, wait for checks and merge it, report a PR's state; prints one JSON line |
| [`check_scope.sh`](skills/spec-ops-pipeline/scripts/check_scope.sh) | Fail if any changed file falls outside the whitelist; `--list` / `--overlap` show a whitelist's files and overlaps between whitelists at spec time |
| [`migrate_to_bare.sh`](skills/spec-ops-pipeline/scripts/migrate_to_bare.sh) | Plan (default) or apply an in-place conversion to the bare-repo worktree layout |
| [`wt.sh`](skills/spec-ops-pipeline/scripts/wt.sh) | Everyday branch worktrees in the bare layout — for people, not the Lead; `link-config` re-syncs the agent-config symlinks at the container root |

Whitelist format used by `check_scope.sh`:

```text
src/auth/**          # ** spans directories
src/auth/*.ts        # *  stays within one directory
tests/auth/          # trailing / means the whole directory
!src/auth/secrets.ts # leading ! forbids, overriding positive matches
```

Surrounding whitespace is ignored, and a comment may contain anything. `check_scope.sh` exits 2, naming the file and line, for a pattern that would silently match nothing:

- not valid UTF-8, or containing a control or invisible format character (such as a zero-width space; the zero-width joiner and non-joiner are refused only at the start or end);
- empty after `!`, starting with `/`, or with a `.` or `..` path component (including a leading `./`);
- on a `!` line, a `#` directly after a non-blank character (put a space before a comment).

The directory given to it must be the root of the worktree, not a subdirectory.

## Project structure

```text
.
├── skills/
│   └── spec-ops-pipeline/ # The skill itself: the only part that gets installed
│       ├── SKILL.md             # Entry point read by the agent
│       ├── references/
│       │   ├── bare-layout.md           # Bare-repo layout and the migration prompt
│       │   ├── dispatch.md              # How to dispatch Workers per runtime
│       │   ├── execution-plan.md        # Dependency analysis, modes, checkpoint report, run state
│       │   ├── models.md                # Models per role, Worker tiers and escalation
│       │   ├── plan-critic.md           # Read-only adversarial review of the specs
│       │   ├── planner.md               # Read-only Planner subagent (audit, plan & specs)
│       │   ├── review-checklist.md      # Diff review and verdict format
│       │   ├── scout.md                 # Read-only audit sweeps on a cheap model
│       │   ├── scripts-and-layout.md    # Script exit codes, worktree layout, config overrides
│       │   └── worker-spec-template.md  # Spec handed to each Worker
│       └── scripts/             # Bash helpers (see above)
├── tests/                       # Script tests in throwaway repos (not installed)
│   └── run_all.sh               # Runs all test files in parallel
├── README.md
├── README.zh-TW.md
└── LICENSE
```

## Testing

The tests create throwaway repositories in a temporary directory, ignore your global and
system git config, never use the real Docker (a failing stub stands in), and clean up on exit:

```bash
bash tests/run_all.sh                     # all test files, in parallel
bash tests/run_all.sh tests/pr_test.sh    # only the given files
bash tests/pr_test.sh                     # or one file on its own
```

## Contributing

Issues and pull requests are welcome. Before submitting:

1. Keep scripts in Bash with `set -euo pipefail`, matching the existing style.
2. Add or update tests under `tests/` for any script change, and make sure all test
   suites pass (`bash tests/run_all.sh`).
3. Keep `skills/spec-ops-pipeline/SKILL.md` and the files under
   `skills/spec-ops-pipeline/references/` in sync with script behaviour.

## License

Released under the [MIT License](LICENSE).
