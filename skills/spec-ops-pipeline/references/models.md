# Model assignment

`bash SKILL_DIR/scripts/detect_runtime.sh --agent <claude|gemini|codex>` prints one block per
role. Pass **your own runtime** (you know which CLI you are running in; the flag beats env
heuristics — e.g. a Claude Code session may also run next to other agents' env markers).

## Roles and defaults

| Role | Runs | Claude (Claude Code) | Gemini (Antigravity) | Codex |
| :--- | :--- | :--- | :--- | :--- |
| Lead (main thread) | Steps 0–6 orchestration, test/DoD runs, subagent disposition, worktrees, PRs | `worker` (`claude-sonnet-5-6` · medium) | `worker` (`gemini-helium-high` · high) | `worker` (`gpt-6.2-sol` · medium) |
| `lead` | Planner ([planner.md](planner.md)), Plan Critic ([plan-critic.md](plan-critic.md)) & Reviewer ([review-checklist.md](review-checklist.md#reviewer-subagent)) subagents | `claude-opus-5-6` · high | `gemini-4-neon-high` · high | `gpt-6.3-astra` · high |
| `worker` | Main thread · standard Worker tasks | `claude-sonnet-5-6` · medium | `gemini-helium-high` · high | `gpt-6.2-sol` · medium |
| `worker_high` | High-risk (`H`) & cross-module wiring/integration tasks ([tiers](#worker-tier)) | `claude-sonnet-5-6` · high | `gemini-helium-high` · high | `gpt-6.2-sol` · high |
| `worker_light` | Light tasks ([tiers](#worker-tier)) | `claude-haiku-5-5` · medium | same as `worker` | `gpt-6-luna` · medium |
| `scout` | Read-only audit sweeps ([scout.md](scout.md)) | `claude-haiku-5-5` · medium | `gemini-helium-high` · high | `gpt-6-luna` · medium |

The Gemini column is the `gemini-4` profile (default). The `model` key of
`~/.gemini/antigravity-cli/settings.json` (display name or id) selects the Antigravity profile;
`detected_by` reports `model:<profile>(settings|default)`:
- `Gemini Helium ...` (`gemini-helium`): `lead` uses `gemini-4-neon-high` · high while Neon has
  quota; when it is out of quota or unavailable (the script cannot detect this), set
  `SOP_LEAD_MODEL=gemini-helium-high` to fall back to Helium · high. `scout` uses
  `gemini-helium-high` · high; every other role remains `gemini-helium-high` · high.
- `Claude ...` (`claude`): `lead` `claude-opus-5-5-high` · high; `worker_high`
  `claude-sonnet-5-5-high` · high; every other role `claude-sonnet-5-5-medium` · medium
  (Antigravity offers only Claude 5.5).
- `Gemini Neon ...`, `Gemini Carbon ...`, a missing file, or any other model keeps `gemini-4`
  (`scout` on `gemini-helium-high` · high). The older `Gemini 4 ...` names still match.

In Codex, if `gpt-6.3-astra` is out of quota or unavailable, fall back to `gpt-6.2-sol` · high
for `lead` via `SOP_LEAD_MODEL=gpt-6.2-sol`.

Switching to the main-thread (`worker`) model: [SKILL.md](../SKILL.md#model-assignment).
Unknown ecosystems fall back to the Claude column. Each block also has `dispatch_model`, the
value to pass to the runtime's dispatch call (`opus`, `sonnet`, `haiku` in Claude Code).
Opus 5.6 and Sonnet 5.6 need Claude Code 2.1.354 or later.

Overrides: `SOP_LEAD_MODEL`, `SOP_LEAD_EFFORT`,
`SOP_WORKER_MODEL`, `SOP_WORKER_EFFORT`, `SOP_WORKER_HIGH_MODEL`, `SOP_WORKER_HIGH_EFFORT`,
`SOP_WORKER_LIGHT_MODEL`, `SOP_WORKER_LIGHT_EFFORT`,
`SOP_SCOUT_MODEL`, `SOP_SCOUT_EFFORT`. Setting a model also sets its `dispatch_model`.

## Worker tier
Decide each task's tier at step 2 and show it in the decision matrix's **Worker** column
([execution-plan.md §3](execution-plan.md#3-checkpoint-report)); the user may override it
with the approval. A task is `light` only when **all** of these hold:
- Risk **L**;
- mechanical and behaviour-preserving: rename, move, dead-code removal, lint or type fixes,
  docstrings — no new logic;
- the whitelist covers at most 5 files (`check_scope.sh --list`);
- its DoD can tell done from not done: at least one command is not `PASS`, or the touched
  code is covered by tests the DoD runs.

A task is `high` when **any** of these hold:
- Risk **H**;
- cross-module wiring/integration (e.g. connecting routes, DI, hooks, config/plumbing across
  modules).

Everything else is `standard`. Record the tier as `worker_tier` in `state.json`.

**Escalation** — on REQUEST_CHANGES in round 1 (a failed gate counts), escalate the task one
tier and re-dispatch it:
- `light` → set `worker_tier` to `standard`, re-dispatch on the `worker` model;
- `standard` → set `worker_tier` to `high`, re-dispatch on the `worker_high` model.

Auto-merge stays disabled after any tier escalation. A Worker blocked on a non-whitelisted file
is a spec problem, not a model one: handle it per the review checklist (ask the user before
widening the whitelist) without escalating. The re-dispatch is a new dispatch (not a message to
the old Worker, which keeps its model) with the full spec plus the `open_findings`, into the
same worktree — as on [resume](entrypoints.md#resume-phase-2). Add a section above the spec's
Repo rules telling the new Worker that the worktree already holds the earlier round's
uncommitted changes, to keep them, and to fix only the numbered findings. Rounds keep
counting; escalation does not reset them.
