#!/usr/bin/env bash
# Tests for detect_runtime.sh.  Run: bash tests/detect_runtime_test.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
D=$SCRIPTS/detect_runtime.sh
# A clean env so the caller's agent markers and API keys do not leak into detection.
run() { env -i PATH="$PATH" HOME="$WORK" "$@" bash "$D" --agent "$AGENT"; }
# detect [VAR=value...] [-- args...]: run without --agent unless given in args.
detect() {
  local vars=()
  while (($#)) && [[ $1 != -- ]]; do vars+=("$1"); shift; done
  (($#)) && shift
  env -i PATH="$PATH" HOME="$WORK" "${vars[@]}" bash "$D" "$@"
}
# parse <json>: one python call, filling J["lead.model"] etc. J stays empty on invalid JSON.
declare -A J
parse() {
  local k v
  J=()
  while IFS= read -r -d '' k && IFS= read -r -d '' v; do J[$k]=$v; done < <(python3 -c '
import json, sys
def walk(obj, prefix):
    for k, v in obj.items():
        nested = isinstance(v, dict)
        sys.stdout.write("%s%s\0%s\0" % (prefix, k, "" if nested else v))
        if nested:
            walk(v, prefix + k + ".")
walk(json.load(sys.stdin), "")
' <<<"$1" 2>/dev/null)
}
# role <name>: model/effort/dispatch_model from the last parse.
role() { printf '%s/%s/%s' "${J[$1.model]-}" "${J[$1.effort]-}" "${J[$1.dispatch_model]-}"; }

section "claude defaults"
AGENT=claude; parse "$(run)"
check_eq "lead model" "${J[lead.model]-}" claude-opus-5-6
check_eq "lead effort" "${J[lead.effort]-}" high
check_eq "lead dispatch alias" "${J[lead.dispatch_model]-}" opus
check_eq "worker model" "${J[worker.model]-}" claude-sonnet-5-6
check_eq "worker effort" "${J[worker.effort]-}" medium
check_eq "worker dispatch alias" "${J[worker.dispatch_model]-}" sonnet
check_eq "worker_high model" "${J[worker_high.model]-}" claude-sonnet-5-6
check_eq "worker_high effort" "${J[worker_high.effort]-}" high
check_eq "worker_high dispatch alias" "${J[worker_high.dispatch_model]-}" sonnet
check_eq "light worker model" "${J[worker_light.model]-}" claude-haiku-5-5
check_eq "light worker effort" "${J[worker_light.effort]-}" medium
check_eq "light worker dispatch alias" "${J[worker_light.dispatch_model]-}" haiku
check_eq "scout model" "${J[scout.model]-}" claude-haiku-5-5
check_eq "scout effort" "${J[scout.effort]-}" medium
check_eq "scout dispatch alias" "${J[scout.dispatch_model]-}" haiku
check_eq "no lead_phase2 key" "${J[lead_phase2]+present}" ""

SETTINGS=$WORK/.gemini/antigravity-cli/settings.json
mkdir -p "${SETTINGS%/*}"
# gemini_case <label> <settings content or ""> <profile> <source> <lead model> <worker model> <worker effort>
gemini_case() {
  rm -f "$SETTINGS"
  [[ -z $2 ]] || printf '%s\n' "$2" >"$SETTINGS"
  AGENT=gemini; parse "$(run)"
  local r
  check_eq "$1: detected_by" "${J[detected_by]-}" "flag:--agent;model:$3($4)"
  check_eq "$1: lead" "$(role lead)" "$5/high/$5"
  for r in worker worker_light; do
    check_eq "$1: $r" "$(role "$r")" "$6/$7/$6"
  done
  local worker_high=$6/$7/$6
  [[ $3 != claude ]] || worker_high=claude-sonnet-5-5-high/high/claude-sonnet-5-5-high
  check_eq "$1: worker_high" "$(role worker_high)" "$worker_high"
  local scout=gemini-helium-high/high/gemini-helium-high
  [[ $3 != claude ]] || scout=$6/$7/$6
  check_eq "$1: scout" "$(role scout)" "$scout"
}
section "gemini profiles"
gemini_case "no settings file" "" gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "gemini 4 neon display name" '{
  "model": "Gemini 4 Neon (Medium)"
}' gemini-4 settings gemini-4-neon-high gemini-helium-high high
gemini_case "gemini 4 neon id" '{
  "model": "gemini-4-neon-high"
}' gemini-4 settings gemini-4-neon-high gemini-helium-high high
gemini_case "gemini 4 hydrogen display name" '{
  "model": "Gemini 4 Hydrogen (Medium)"
}' gemini-4 settings gemini-4-neon-high gemini-helium-high high
gemini_case "gemini 4 hydrogen id" '{
  "model": "gemini-4-hydrogen-high"
}' gemini-4 settings gemini-4-neon-high gemini-helium-high high
gemini_case "gemini hydrogen display name" '{
  "model": "Gemini Hydrogen (High)"
}' gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "gemini neon display name" '{
  "model": "Gemini Neon (High)"
}' gemini-4 settings gemini-4-neon-high gemini-helium-high high
gemini_case "gemini carbon display name" '{
  "model": "Gemini Carbon (High)"
}' gemini-4 settings gemini-4-neon-high gemini-helium-high high
gemini_case "gemini helium display name" '{
  "model": "Gemini Helium (High)"
}' gemini-helium settings gemini-4-neon-high gemini-helium-high high
gemini_case "gemini helium id" '{
  "model": "gemini-helium-high"
}' gemini-helium settings gemini-4-neon-high gemini-helium-high high
gemini_case "claude display name" '{
  "model": "Claude Opus 5.5 (High)"
}' claude settings claude-opus-5-5-high claude-sonnet-5-5-medium medium
gemini_case "claude sonnet display name" '{
  "model": "Claude Sonnet 5.5 (Medium)"
}' claude settings claude-opus-5-5-high claude-sonnet-5-5-medium medium
gemini_case "claude id" '{
  "model": "claude-sonnet-5-5-medium"
}' claude settings claude-opus-5-5-high claude-sonnet-5-5-medium medium
gemini_case "flash display name" '{
  "model": "Gemini 3.8 Flash (Low)"
}' gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "flash id" '{
  "model": "gemini-3.8-flash-high"
}' gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "unrecognised model" '{
  "model": "GPT-OSS 120B (Medium)"
}' gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "top-level model wins over a later nested one" '{
  "model": "Claude Opus 5.5 (High)",
  "permissions": {
    "model": "Gemini 4 Neon (High)"
  }
}' claude settings claude-opus-5-5-high claude-sonnet-5-5-medium medium
gemini_case "no model key" '{
  "colorScheme": "dark"
}' gemini-4 default gemini-4-neon-high gemini-helium-high high
printf '{\n  "model": "Claude Opus 5.5 (High)"\n}\n' >"$SETTINGS"
parse "$(run SOP_WORKER_MODEL=x)"
check_eq "SOP_WORKER_MODEL beats the profile" "${J[worker.model]-}" x
check_eq "profile still applies to the lead" "${J[lead.model]-}" claude-opus-5-5-high

section "gemini settings parsing"
gemini_case "one-line JSON" '{"colorScheme": "dark", "model": "Claude Opus 5.5 (High)"}' \
  claude settings claude-opus-5-5-high claude-sonnet-5-5-medium medium
gemini_case "nested model before the top-level one" '{
  "permissions": {
    "model": "Claude Opus 5.5 (High)"
  },
  "model": "Gemini Helium (High)"
}' gemini-helium settings gemini-4-neon-high gemini-helium-high high
gemini_case "only a nested model" '{
  "permissions": {
    "model": "Claude Opus 5.5 (High)"
  }
}' gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "non-string model" '{"model": 5}' gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "top-level array" '[{"model": "Claude Opus 5.5 (High)"}]' \
  gemini-4 default gemini-4-neon-high gemini-helium-high high
gemini_case "unparsable JSON falls back to awk" '{
  "model": "Claude Opus 5.5 (High)",
}' claude settings claude-opus-5-5-high claude-sonnet-5-5-medium medium
mkdir -p "$WORK/nopy"
printf '#!/bin/sh\nexit 127\n' >"$WORK/nopy/python3"
chmod +x "$WORK/nopy/python3"
printf '{\n  "model": "Claude Opus 5.5 (High)"\n}\n' >"$SETTINGS"
parse "$(run PATH="$WORK/nopy:$PATH")"
check_eq "without a working python3: awk" "${J[detected_by]-}" "flag:--agent;model:claude(settings)"
# A PATH holding only what detect_runtime.sh needs with --agent, so python3 is absent.
mkdir -p "$WORK/minbin"
for tool in bash tr awk; do ln -s "$(type -P "$tool")" "$WORK/minbin/$tool"; done
check "no python3 on the minimal PATH" env -i PATH="$WORK/minbin" "$BASH" -c '! command -v python3'
# Valid JSON where awk (first "model" line) and python3 (top-level key) disagree.
printf '{\n  "permissions": {\n    "model": "Claude Opus 5.5 (High)"\n  },\n  "model": "Gemini Helium (High)"\n}\n' >"$SETTINGS"
parse "$(run PATH="$WORK/minbin")"
check_eq "no python3: awk result" "${J[detected_by]-}" "flag:--agent;model:claude(settings)"
parse "$(run SOP_SCOUT_MODEL=s SOP_SCOUT_EFFORT=low)"
check_eq "SOP_SCOUT_* beats the claude profile" "$(role scout)" s/low/s
rm -f "$SETTINGS"
parse "$(run SOP_SCOUT_MODEL=s SOP_SCOUT_EFFORT=low)"
check_eq "SOP_SCOUT_* beats the Helium scout" "$(role scout)" s/low/s

section "help"
help=$(detect -- --help)
check_eq "--help prints the whole header" "$help" "$(awk 'NR > 1 { if (!/^#/) exit; print }' "$D")"
check "--help names the Helium scout" grep -q Helium <<<"$help"
last=$(env -i PATH="$PATH" HOME="$WORK" bash "$D" --help | tail -n 1)
check_eq "--help ends at the last header line" "${last:0:1}" "#"
check_eq "--help does not print code" "$(env -i PATH="$PATH" HOME="$WORK" bash "$D" --help | grep -c '^set -euo')" 0

section "codex defaults"
AGENT=codex; parse "$(run)"
check_eq "codex lead" "$(role lead)" gpt-6.3-astra/high/gpt-6.3-astra
check_eq "codex worker" "$(role worker)" gpt-6.2-sol/medium/gpt-6.2-sol
check_eq "codex worker_high" "$(role worker_high)" gpt-6.2-sol/high/gpt-6.2-sol
check_eq "codex worker_light" "$(role worker_light)" gpt-6-luna/medium/gpt-6-luna
check_eq "codex scout" "$(role scout)" gpt-6-luna/medium/gpt-6-luna
parse "$(run SOP_LEAD_MODEL=gpt-6.2-sol)"
check_eq "codex lead fallback" "$(role lead)" gpt-6.2-sol/high/gpt-6.2-sol
check_eq "codex worker under lead fallback" "$(role worker)" gpt-6.2-sol/medium/gpt-6.2-sol


section "overrides"
AGENT=claude; parse "$(run SOP_LEAD_EFFORT=max SOP_WORKER_MODEL=haiku SOP_WORKER_EFFORT=low)"
check_eq "SOP_LEAD_MODEL sets the dispatch alias" "$(json_get '["lead"]["dispatch_model"]' <<<"$(run SOP_LEAD_MODEL=sonnet)")" sonnet
check_eq "SOP_LEAD_EFFORT" "${J[lead.effort]-}" max
check_eq "SOP_WORKER_MODEL" "${J[worker.model]-}" haiku
check_eq "SOP_WORKER_EFFORT" "${J[worker.effort]-}" low
check_eq "SOP_WORKER_MODEL sets the dispatch alias" "${J[worker.dispatch_model]-}" haiku
parse "$(run SOP_WORKER_HIGH_MODEL=opus SOP_WORKER_HIGH_EFFORT=max SOP_WORKER_LIGHT_MODEL=sonnet SOP_WORKER_LIGHT_EFFORT=low SOP_SCOUT_MODEL=sonnet SOP_SCOUT_EFFORT=medium)"
check_eq "SOP_WORKER_HIGH_MODEL" "${J[worker_high.model]-}" opus
check_eq "SOP_WORKER_HIGH_EFFORT" "${J[worker_high.effort]-}" max
check_eq "SOP_WORKER_HIGH_MODEL sets the dispatch alias" "${J[worker_high.dispatch_model]-}" opus
check_eq "SOP_WORKER_LIGHT_MODEL sets the dispatch alias" "${J[worker_light.dispatch_model]-}" sonnet
check_eq "SOP_WORKER_LIGHT_EFFORT" "${J[worker_light.effort]-}" low
check_eq "SOP_SCOUT_MODEL sets the dispatch alias" "${J[scout.dispatch_model]-}" sonnet
check_eq "SOP_SCOUT_EFFORT" "${J[scout.effort]-}" medium
check_eq "session split defaults to never" "${J[session_split]-}" never
check_eq "SOP_SESSION_SPLIT=always" "$(json_get '["session_split"]' <<<"$(run SOP_SESSION_SPLIT=always)")" always
check_eq "SOP_SESSION_SPLIT=auto" "$(json_get '["session_split"]' <<<"$(run SOP_SESSION_SPLIT=auto)")" auto
run SOP_SESSION_SPLIT=bogus >/dev/null 2>&1; rc=$?
check_eq "invalid SOP_SESSION_SPLIT: exit 2" "$rc" 2

section "detection"
check_eq "--agent wins over runtime markers" \
  "$(env -i PATH="$PATH" HOME="$WORK" CLAUDECODE=1 bash "$D" --agent codex | json_get '["ecosystem"]')" codex
check_eq "Claude Code marker" "$(env -i PATH="$PATH" HOME="$WORK" CLAUDECODE=1 bash "$D" | json_get '["ecosystem"]')" claude
bash "$D" --agent other >/dev/null 2>&1; rc=$?
check_eq "invalid --agent: exit 2" "$rc" 2
err=$(detect -- --agent 2>&1); rc=$?
check_eq "--agent without a value: exit 2" "$rc" 2
check "--agent without a value: message" grep -q 'needs a value' <<<"$err"
parse "$(detect SOP_ECOSYSTEM=codex CLAUDECODE=1)"
check_eq "SOP_ECOSYSTEM beats runtime markers" "${J[ecosystem]-}/${J[detected_by]-}" codex/env:SOP_ECOSYSTEM
parse "$(detect SOP_ECOSYSTEM=codex -- --agent=gemini)"
check_eq "--agent= beats SOP_ECOSYSTEM" "${J[ecosystem]-}/${J[detected_by]-}" "gemini/flag:--agent;model:gemini-4(default)"
detect SOP_ECOSYSTEM=other >/dev/null 2>&1; rc=$?
check_eq "invalid SOP_ECOSYSTEM: exit 2" "$rc" 2
# marker_case <VAR> <ecosystem> <detected_by>
marker_case() {
  parse "$(detect "$1=1")"
  check_eq "$1 marker" "${J[ecosystem]-}/${J[detected_by]-}" "$2/$3"
}
marker_case CLAUDE_CODE_ENTRYPOINT claude runtime:claude-code
for v in CODEX_SANDBOX CODEX_THREAD_ID CODEX_SESSION_ID CODEX_MANAGED_BY_NPM; do
  marker_case "$v" codex runtime:codex
done
for v in ANTIGRAVITY_AGENT AGY_SESSION JETSKI_ID GEMINI_CLI; do
  marker_case "$v" gemini "runtime:antigravity-or-gemini-cli;model:gemini-4(default)"
done
parse "$(detect OPENAI_API_KEY=x GEMINI_API_KEY=x CODEX_HOME=x)"
check_eq "fallback ignores API keys" "${J[ecosystem]-}/${J[detected_by]-}" claude/fallback

section "JSON escaping"
value=$'q"b\\s\n\t\r\x01\x1b\x1f end'
AGENT=claude; parse "$(run SOP_LEAD_MODEL="$value")"
check_eq "quotes, backslashes and control characters round-trip" "${J[lead.model]-}" "$value"

finish
