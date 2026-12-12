#!/usr/bin/env bash
# PreToolUse hook (matcher: Agent): ask the user before a subagent runs on anything
# other than a model positively identified as Sonnet or Haiku.
#
# Model resolution follows Claude Code's precedence: the call's `model` parameter, then
# the requested agent definition's `model:` frontmatter, then CLAUDE_CODE_SUBAGENT_MODEL,
# then the main session's model. Built-in Plan and fork run on the main session's model.
# Unknown agent types, unparseable input and unrecognised model names all ask.
# Rationale: an Opus subagent run costs several times as much as a Sonnet run, so Opus
# subagents should be a deliberate choice. Pair with env CLAUDE_CODE_SUBAGENT_MODEL=sonnet
# so subagents without an explicit model default to Sonnet and pass this gate silently.
set -u

ask() {
  local reason="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -n --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
  else
    reason="${reason//\\/\\\\}"; reason="${reason//\"/\\\"}"
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"%s"}}\n' "$reason"
  fi
  exit 0
}

INPUT="$(cat)"
if ! command -v jq >/dev/null 2>&1 || ! printf '%s' "$INPUT" | jq -e . >/dev/null 2>&1; then
  ask "The Opus gate could not read this Agent call (jq missing or invalid hook input), so it cannot tell which model the subagent would use."
fi

TOOL="$(printf '%s' "$INPUT" | jq -r '.tool_name // ""' | tr -d '\r')"
[[ "$TOOL" != "Agent" ]] && exit 0

normalize() {
  # Trim CR, an inline YAML comment, whitespace and one pair of surrounding quotes; lowercase.
  local v="$1"
  v="${v//$'\r'/}"
  v="$(printf '%s' "$v" | sed -E 's/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//')"
  v="$(printf '%s' "$v" | sed -E "s/^\"(.*)\"$/\\1/; s/^'(.*)'$/\\1/")"
  printf '%s' "$v" | tr '[:upper:]' '[:lower:]'
}

frontmatter_model() {
  # Print the raw `model:` value from the YAML frontmatter of $1 (empty if none).
  awk 'NR==1 { sub(/\r$/, ""); if ($0 != "---") exit; next }
       { sub(/\r$/, "") }
       $0 == "---" { exit }
       /^model[[:space:]]*:/ { sub(/^model[[:space:]]*:[[:space:]]*/, ""); print; exit }' "$1" 2>/dev/null
}

MODEL="$(normalize "$(printf '%s' "$INPUT" | jq -r '.tool_input.model // ""')")"
STYPE="$(printf '%s' "$INPUT" | jq -r '.tool_input.subagent_type // ""' | tr -d '\r')"
LABEL="${STYPE:-general-purpose}"
SOURCE="model parameter"

if [[ -z "$MODEL" ]]; then
  case "$STYPE" in
    ""|general-purpose|claude)
      MODEL="$(normalize "${CLAUDE_CODE_SUBAGENT_MODEL:-inherit}")"; SOURCE="CLAUDE_CODE_SUBAGENT_MODEL" ;;
    Explore|claude-code-guide|statusline-setup|web-fetch|output-style-setup)
      exit 0 ;;  # built-in agents with their own fixed models
    Plan|fork)
      MODEL="inherit"; SOURCE="built-in $STYPE runs on the main session's model" ;;
    *)
      DEF=""
      if [[ "$STYPE" == *:* ]]; then
        PLUGIN="${STYPE%%:*}"; NAME="${STYPE#*:}"
        DEF="$(ls -d "$HOME"/.claude/plugins/cache/*/"$PLUGIN"/*/agents/"$NAME".md 2>/dev/null | sort | tail -1)"
      else
        PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
        for CAND in "$PROJECT_DIR/.claude/agents/$STYPE.md" "$HOME/.claude/agents/$STYPE.md"; do
          [[ -f "$CAND" ]] && { DEF="$CAND"; break; }
        done
      fi
      if [[ -z "$DEF" ]]; then
        ask "The Opus gate could not find a definition for agent type '$STYPE', so it cannot tell which model it would use. Approve only if you know it runs on Sonnet or Haiku, or the task needs Opus-level judgment."
      fi
      MODEL="$(normalize "$(frontmatter_model "$DEF")")"; SOURCE="agent definition $DEF"
      if [[ -z "$MODEL" ]]; then
        MODEL="$(normalize "${CLAUDE_CODE_SUBAGENT_MODEL:-inherit}")"; SOURCE="CLAUDE_CODE_SUBAGENT_MODEL (definition sets no model)"
      fi ;;
  esac
fi

case "$MODEL" in
  sonnet|haiku|sonnet\[*|haiku\[*|claude-sonnet-*|claude-haiku-*) exit 0 ;;
esac

ask "This subagent ($LABEL) would run on '$MODEL' ($SOURCE). An Opus subagent run costs several times as much as a Sonnet run. Approve only if the task needs Opus-level judgment; otherwise re-run it with model \"sonnet\" or a Sonnet agent type."
