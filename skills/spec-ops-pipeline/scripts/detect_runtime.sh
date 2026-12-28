#!/usr/bin/env bash
# Detect the agent ecosystem and resolve Lead / Worker model assignments.
#
# Usage: detect_runtime.sh [--agent claude|gemini|codex]
#
# Detection priority (first hit wins):
#   1. --agent flag            (the running agent knows who it is; most reliable)
#   2. SOP_ECOSYSTEM env var   (user override)
#   3. Runtime markers         (env vars injected by the agent CLI itself)
#   4. Fallback                (claude; provider API keys are deliberately not read)
#
# Roles: the main thread (Orchestrator) runs on "worker" across all steps; "lead" runs
# high-reasoning read-only subagents — Planner (step 1-2 audit, gap report, plan & specs),
# Plan Critic (step 2 adversarial spec review), and Reviewer of a Worker's diff (step 5);
# "worker" also implements standard tasks; "worker_high" implements high-risk (H) and
# cross-module wiring/integration tasks; "worker_light" implements small mechanical
# L-risk tasks; "scout" sweeps code read-only during the audit.
# Per-field overrides: SOP_LEAD_MODEL, SOP_LEAD_EFFORT, SOP_WORKER_MODEL, SOP_WORKER_EFFORT,
# SOP_WORKER_HIGH_MODEL, SOP_WORKER_HIGH_EFFORT, SOP_WORKER_LIGHT_MODEL,
# SOP_WORKER_LIGHT_EFFORT, SOP_SCOUT_MODEL, SOP_SCOUT_EFFORT.
# Gemini profile: the `model` key of ~/.gemini/antigravity-cli/settings.json (display name or
# id) picks claude (Claude...), gemini-helium (Gemini Helium...; lead is still Neon, set
# SOP_LEAD_MODEL=gemini-helium-high when Neon is out of quota), or gemini-4 (default, also
# for Gemini Neon..., Gemini Carbon... or any unrecognised model or missing file). The older
# Gemini 4 ... names still match. Reported in detected_by as model:<profile>(settings|default).
# The Gemini scout runs on Helium (gemini-helium-high); under the claude profile it uses the
# worker model.
# Session split: SOP_SESSION_SPLIT = never (default: continue in the same session at phase 2),
# always (fresh session for phase 2), or auto (split with an H-risk task, 3+ tasks, or staged
# mode); reported as "session_split".
# Output: a single JSON object on stdout.
set -euo pipefail

readonly VALID_ECOSYSTEMS="claude gemini codex"

die() { printf 'detect_runtime: %s\n' "$*" >&2; exit 2; }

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

is_valid_ecosystem() { [[ " $VALID_ECOSYSTEMS " == *" $1 "* ]]; }

has_env_prefix() {
  # Succeeds if any exported variable name matches the ERE (anchored at name start).
  # grep must read all of the input: an early exit can break the pipe and, under pipefail,
  # turn a match into "not found". grep also stops early when writing to /dev/null itself.
  compgen -e | grep -E "^($1)" | cat >/dev/null
}

gemini_configured_model() {
  local settings="$HOME/.gemini/antigravity-cli/settings.json"
  [[ -r $settings ]] || return 0
  # The top-level "model" string; never fails the script.
  if command -v python3 >/dev/null 2>&1 && python3 -I -c '
import json, sys
with open(sys.argv[1], encoding="utf-8-sig") as f:
    data = json.load(f)
model = data.get("model") if isinstance(data, dict) else None
if isinstance(model, str):
    sys.stdout.buffer.write(model.encode("utf-8", "replace"))
' "$settings" 2>/dev/null; then
    return 0
  fi
  # No python3 or unparsable JSON: the first `"model": "..."` that starts a line.
  awk '/^[[:space:]]*"model"[[:space:]]*:[[:space:]]*"/{sub(/^[^:]*:[[:space:]]*"/, ""); sub(/".*$/, ""); print; exit}' "$settings" 2>/dev/null || true
}

agent_flag=""
while (($#)); do
  case $1 in
    --agent) [[ $# -ge 2 ]] || die "--agent needs a value"; agent_flag=$2; shift 2 ;;
    --agent=*) agent_flag=${1#*=}; shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; print }' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

session_split=${SOP_SESSION_SPLIT:-never}
case $session_split in
  auto|always|never) ;;
  *) die "SOP_SESSION_SPLIT must be one of: auto always never" ;;
esac

ecosystem="" detected_by=""
if [[ -n $agent_flag ]]; then
  is_valid_ecosystem "$agent_flag" || die "--agent must be one of: $VALID_ECOSYSTEMS"
  ecosystem=$agent_flag detected_by="flag:--agent"
elif [[ -n ${SOP_ECOSYSTEM:-} ]]; then
  is_valid_ecosystem "$SOP_ECOSYSTEM" || die "SOP_ECOSYSTEM must be one of: $VALID_ECOSYSTEMS"
  ecosystem=$SOP_ECOSYSTEM detected_by="env:SOP_ECOSYSTEM"
elif [[ -n ${CLAUDECODE:-} ]] || has_env_prefix 'CLAUDE_CODE_'; then
  ecosystem=claude detected_by="runtime:claude-code"
elif has_env_prefix 'CODEX_(SANDBOX|THREAD_ID|SESSION|MANAGED)'; then
  ecosystem=codex detected_by="runtime:codex"
elif has_env_prefix 'ANTIGRAVITY_|AGY_|JETSKI|GEMINI_CLI'; then
  ecosystem=gemini detected_by="runtime:antigravity-or-gemini-cli"
else
  ecosystem=claude detected_by="fallback"
fi

case $ecosystem in
  claude)
    lead_model=claude-opus-5-6   lead_effort=high   lead_alias=opus
    worker_model=claude-sonnet-5-6 worker_effort=medium
    worker_alias=sonnet
    worker_high_model=claude-sonnet-5-6 worker_high_effort=high
    worker_high_alias=sonnet
    light_model=claude-haiku-5-5   light_effort=medium light_alias=haiku
    scout_model=claude-haiku-5-5   scout_effort=medium scout_alias=haiku ;;
  gemini)
    # Antigravity encodes effort in the model id (see `agy models`).
    gemini_source=default
    gemini_cfg=$(gemini_configured_model | tr '[:upper:]' '[:lower:]')
    case $gemini_cfg in
      "claude"*|claude-*)
        gemini_profile=claude            gemini_source=settings ;;
      "gemini helium"*|gemini-helium*)
        gemini_profile=gemini-helium     gemini_source=settings ;;
      "gemini neon"*|"gemini carbon"*|"gemini 4"*|gemini-4-*)
        gemini_profile=gemini-4          gemini_source=settings ;;
      *)
        gemini_profile=gemini-4 ;;
    esac
    case $gemini_profile in
      claude)
        lead_model=claude-opus-5-5-high      lead_effort=high
        worker_model=claude-sonnet-5-5-medium worker_effort=medium
        worker_high_model=claude-sonnet-5-5-high worker_high_effort=high
        scout_model=$worker_model            scout_effort=$worker_effort ;;
      *)
        lead_model=gemini-4-neon-high       lead_effort=high
        worker_model=gemini-helium-high     worker_effort=high
        worker_high_model=gemini-helium-high worker_high_effort=high
        scout_model=gemini-helium-high      scout_effort=high ;;
    esac
    lead_alias=$lead_model
    worker_alias=$worker_model
    worker_high_alias=$worker_high_model
    light_model=$worker_model light_effort=$worker_effort light_alias=$worker_alias
    scout_alias=$scout_model
    detected_by+=";model:$gemini_profile($gemini_source)" ;;
  codex)
    lead_model=gpt-6.3-astra lead_effort=high     lead_alias=$lead_model
    worker_model=gpt-6.2-sol worker_effort=medium worker_alias=$worker_model
    worker_high_model=gpt-6.2-sol worker_high_effort=high worker_high_alias=$worker_high_model
    light_model=gpt-6-luna   light_effort=medium  light_alias=$light_model
    scout_model=gpt-6-luna   scout_effort=medium  scout_alias=$scout_model ;;
esac

lead_model=${SOP_LEAD_MODEL:-$lead_model}
lead_effort=${SOP_LEAD_EFFORT:-$lead_effort}
[[ -n ${SOP_LEAD_MODEL:-} ]] && lead_alias=$SOP_LEAD_MODEL
worker_model=${SOP_WORKER_MODEL:-$worker_model}
worker_effort=${SOP_WORKER_EFFORT:-$worker_effort}
[[ -n ${SOP_WORKER_MODEL:-} ]] && worker_alias=$SOP_WORKER_MODEL
worker_high_model=${SOP_WORKER_HIGH_MODEL:-$worker_high_model}
worker_high_effort=${SOP_WORKER_HIGH_EFFORT:-$worker_high_effort}
[[ -n ${SOP_WORKER_HIGH_MODEL:-} ]] && worker_high_alias=$SOP_WORKER_HIGH_MODEL
light_model=${SOP_WORKER_LIGHT_MODEL:-$light_model}
light_effort=${SOP_WORKER_LIGHT_EFFORT:-$light_effort}
[[ -n ${SOP_WORKER_LIGHT_MODEL:-} ]] && light_alias=$SOP_WORKER_LIGHT_MODEL
scout_model=${SOP_SCOUT_MODEL:-$scout_model}
scout_effort=${SOP_SCOUT_EFFORT:-$scout_effort}
[[ -n ${SOP_SCOUT_MODEL:-} ]] && scout_alias=$SOP_SCOUT_MODEL

printf '{"ecosystem":"%s","detected_by":"%s","lead":{"model":"%s","effort":"%s","dispatch_model":"%s"},"worker":{"model":"%s","effort":"%s","dispatch_model":"%s"},"worker_high":{"model":"%s","effort":"%s","dispatch_model":"%s"},"worker_light":{"model":"%s","effort":"%s","dispatch_model":"%s"},"scout":{"model":"%s","effort":"%s","dispatch_model":"%s"},"session_split":"%s"}\n' \
  "$ecosystem" "$(json_escape "$detected_by")" \
  "$(json_escape "$lead_model")" "$(json_escape "$lead_effort")" "$(json_escape "$lead_alias")" \
  "$(json_escape "$worker_model")" "$(json_escape "$worker_effort")" "$(json_escape "$worker_alias")" \
  "$(json_escape "$worker_high_model")" "$(json_escape "$worker_high_effort")" "$(json_escape "$worker_high_alias")" \
  "$(json_escape "$light_model")" "$(json_escape "$light_effort")" "$(json_escape "$light_alias")" \
  "$(json_escape "$scout_model")" "$(json_escape "$scout_effort")" "$(json_escape "$scout_alias")" \
  "$session_split"
