#!/usr/bin/env bash
# PreToolUse hook: inject terminology watchlist reminder when editing .md files
# Only fires for projects whose terminology watchlist (.claude/rules/ or .claude/reference/terminology.md) has real entries
set -u

INPUT="$(cat)"
TOOL="$(echo "$INPUT" | jq -r '.tool_name // ""' | tr -d '\r')"

# Only act on file-writing tools
[[ "$TOOL" != "Write" && "$TOOL" != "Edit" && "$TOOL" != "MultiEdit" ]] && exit 0

# Extract file path
if [[ "$TOOL" == "MultiEdit" ]]; then
  FILE="$(echo "$INPUT" | jq -r '.tool_input.edits[0]?.file_path // ""' | tr -d '\r')"
else
  FILE="$(echo "$INPUT" | jq -r '.tool_input.file_path // ""' | tr -d '\r')"
fi
[[ -z "$FILE" ]] && exit 0
[[ "$FILE" != *.md ]] && exit 0

# Only fire if project has a terminology watchlist. The cc-sentinel template installs to
# .claude/rules/terminology.md; a project may instead keep it in .claude/reference/.
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
TERM_FILE=""
for CAND in ".claude/reference/terminology.md" ".claude/rules/terminology.md"; do
  [[ -f "$PROJECT_DIR/$CAND" ]] && { TERM_FILE="$CAND"; break; }
done
[[ -z "$TERM_FILE" ]] && exit 0

# Stay silent while the watchlist is still the unfilled template: no table row other than
# the header, the separator and the "[wrong term]" placeholder rows.
if ! tr -d '\r' < "$PROJECT_DIR/$TERM_FILE" | grep -E '^\|' | grep -vE '^\|[[:space:]]*(WRONG|-)' | grep -qvF '[wrong term]'; then
  exit 0
fi

jq -cn --arg f "$TERM_FILE" '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: ("TERMINOLOGY CHECK: Editing a .md file. Check the text against the project terminology watchlist in " + $f + " and fix any deprecated or banned term before saving.")}}'
