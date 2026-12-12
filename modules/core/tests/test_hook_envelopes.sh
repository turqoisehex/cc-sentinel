#!/usr/bin/env bash
# Each context-injecting hook, fed a triggering input, must print JSON whose
# hookSpecificOutput.hookEventName matches its event and carries additionalContext.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Hooks sit beside this test in a deployed install; in the cc-sentinel source tree they sit
# in modules/<module>/hooks/ (this test lives in modules/core/tests/).
find_hook() {
  local name="$1" cand
  for cand in "$DIR/$name" "$DIR/../hooks/$name" "$DIR"/../../*/hooks/"$name"; do
    [[ -f "$cand" ]] && { printf '%s' "$cand"; return 0; }
  done
  return 1
}
PASS=0; FAIL=0
FIX="$(mktemp -d)"
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/.claude/reference"
printf '| WRONG | RIGHT | Notes |
|---|---|---|
| old name | new name | renamed |
' > "$FIX/.claude/reference/terminology.md"
printf '# CT\n**Status:** IN PROGRESS\n' > "$FIX/CURRENT_TASK.md"
printf '# Rules\n' > "$FIX/CLAUDE.md"

check() { # name hook event input
  local name="$1" hook="$2" event="$3" input="$4" out got ctx path
  path="$(find_hook "$hook")" || { FAIL=$((FAIL+1)); echo "FAIL $name (hook $hook not found)"; return; }
  out="$(cd "$FIX" && printf '%s' "$input" | CLAUDE_PROJECT_DIR="$FIX" SENTINEL_LISTENER=true bash "$path" 2>/dev/null | tr -d '\r')"
  got="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName // ""' 2>/dev/null)"
  ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null)"
  if [[ "$got" == "$event" && -n "$ctx" ]] && ! printf '%s' "$out" | jq -e 'has("additionalContext")' >/dev/null 2>&1; then
    PASS=$((PASS+1)); echo "PASS $name"
  else
    FAIL=$((FAIL+1)); echo "FAIL $name (event='$got', ctx-len=${#ctx}, out=${out:0:120})"
  fi
}

check terminology-check terminology-check.sh PreToolUse \
  '{"tool_name":"Edit","tool_input":{"file_path":"a.md","new_string":"x"}}'
check agent-file-reminder-explore agent-file-reminder.sh PreToolUse \
  '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"look"}}'
check agent-file-reminder-nofile agent-file-reminder.sh PreToolUse \
  '{"tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","prompt":"think hard"}}'
check anti-deferral-deflect anti-deferral.sh PreToolUse \
  '{"tool_name":"Edit","tool_input":{"file_path":"a.py","new_string":"this is a known issue"}}'
check anti-deferral-punt anti-deferral.sh PreToolUse \
  '{"tool_name":"Edit","tool_input":{"file_path":"a.py","new_string":"handle this in a future sprint"}}'
check comment-replacement comment-replacement.sh PostToolUse \
  "$(jq -nc '{tool_name:"Edit",tool_input:{file_path:"a.py",old_string:"x = 1\ny = 2\nz = 3",new_string:"# rest unchanged\n# ...\n# more"}}')"
check session-orient session-orient.sh SessionStart \
  "$(jq -nc --arg c "$FIX" '{cwd:$c,source:"startup"}')"
check post-compact-reorient post-compact-reorient.sh SessionStart \
  '{"source":"compact"}'

# An unfilled template watchlist must stay silent.
printf '| WRONG | RIGHT | Notes |
|---|---|---|
| [wrong term] | [correct term] | [Why] |
' > "$FIX/.claude/reference/terminology.md"
quiet="$(cd "$FIX" && printf '%s' '{"tool_name":"Edit","tool_input":{"file_path":"a.md","new_string":"x"}}' | CLAUDE_PROJECT_DIR="$FIX" bash "$(find_hook terminology-check.sh)" 2>/dev/null)"
if [[ -z "$quiet" ]]; then PASS=$((PASS+1)); echo "PASS terminology-check silent on unfilled template"; else FAIL=$((FAIL+1)); echo "FAIL terminology-check fired on unfilled template"; fi

echo "envelopes: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
