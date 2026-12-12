#!/usr/bin/env bash
set -euo pipefail

# codex-verify-agent.sh — dispatch one Codex verification agent
# Usage: codex-verify-agent.sh -m MODEL -r ROLE -w WORK_PRODUCT -s SOURCE_SPEC -S "SCOPE" -o OUTPUT_PATH [--project-root DIR] [--reasoning LEVEL]

usage() {
  echo "Usage: $0 -m MODEL -r ROLE -w WORK_PRODUCT -s SOURCE_SPEC -S SCOPE -o OUTPUT_PATH [--project-root DIR] [--reasoning LEVEL]" >&2
  exit 1
}

MODEL="" ROLE="" WORK_PRODUCT="" SOURCE_SPEC="" SCOPE_SUMMARY="" OUTPUT_PATH="" PROJECT_ROOT="$PWD" REASONING=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -m) MODEL="$2"; shift 2 ;;
    -r) ROLE="$2"; shift 2 ;;
    -w) WORK_PRODUCT="$2"; shift 2 ;;
    -s) SOURCE_SPEC="$2"; shift 2 ;;
    -S) SCOPE_SUMMARY="$2"; shift 2 ;;
    -o) OUTPUT_PATH="$2"; shift 2 ;;
    --project-root) PROJECT_ROOT="$2"; shift 2 ;;
    --reasoning) REASONING="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -z "$MODEL" || -z "$ROLE" || -z "$WORK_PRODUCT" || -z "$SOURCE_SPEC" || -z "$SCOPE_SUMMARY" || -z "$OUTPUT_PATH" ]] && usage

# Validate ROLE
case "$ROLE" in
  mechanical|adversarial|completeness|dependency|cold_reader|fidelity) ;;
  *) echo "ERROR: Invalid role '$ROLE'" >&2; exit 1 ;;
esac

# Ensure output directory exists (squad dir may have been cleaned by channel_commit.sh)
OUTPUT_DIR="$(dirname "$OUTPUT_PATH")"
if ! mkdir -p "$OUTPUT_DIR" 2>/dev/null; then
  echo "ERROR: Cannot create output directory: $OUTPUT_DIR" >&2
  exit 3
fi

TMP_FILE="${OUTPUT_PATH}.tmp"
RAW_FILE="${OUTPUT_PATH}.raw.md"
STDERR_TMP="${OUTPUT_PATH}.stderr.tmp"

# Step 1: Auth pre-flight
AUTH_FILE="$HOME/.codex/auth.json"
if [[ ! -f "$AUTH_FILE" ]]; then
  echo "VERDICT: TRANSIENT — auth not configured" > "$TMP_FILE"
  mv -f "$TMP_FILE" "$OUTPUT_PATH"
  exit 0
fi
if ! grep -q '"auth_mode"' "$AUTH_FILE" 2>/dev/null; then
  echo "VERDICT: TRANSIENT — auth not configured" > "$TMP_FILE"
  mv -f "$TMP_FILE" "$OUTPUT_PATH"
  exit 0
fi

# Step 1b: PowerShell ConstrainedLanguage mode check (Windows only)
# When active, Codex CLI (invoked via codex.cmd/PS) fails with "Cannot set property.
# Property setting is supported only on core types in this language mode."
if [[ -n "${SYSTEMROOT:-}" ]]; then
  lang_mode=$(powershell.exe -NoProfile -Command '$ExecutionContext.SessionState.LanguageMode' 2>/dev/null | tr -d '\r\n' || echo "unknown")
  if [[ "$lang_mode" == "ConstrainedLanguage" ]]; then
    echo "VERDICT: TRANSIENT — PowerShell ConstrainedLanguage mode blocks Codex CLI property assignment. Remove __PSLockdownPolicy from system environment variables and restart shell." > "$TMP_FILE"
    mv -f "$TMP_FILE" "$OUTPUT_PATH"
    exit 0
  fi
fi

# Step 2: Build prompt from template
PROMPTS_FILE="${CODEX_PROMPTS_FILE:-$HOME/.claude/reference/codex-verification-prompts.md}"
if [[ ! -f "$PROMPTS_FILE" ]]; then
  echo "VERDICT: TRANSIENT — prompts file missing ($PROMPTS_FILE)" > "$TMP_FILE"
  mv -f "$TMP_FILE" "$OUTPUT_PATH"
  exit 0
fi

# Extract role section: between "## ROLE_UPPER" and the next "---" separator
# Role headings are ALL-CAPS H2 (## MECHANICAL, ## ADVERSARIAL, etc.)
# Prompt bodies contain mixed-case H2 (## Summary, ## Detail, ## UX Journey Trace)
# so we use "---" as the inter-role delimiter instead of matching on H2 headings.
ROLE_UPPER=$(echo "$ROLE" | tr '[:lower:]' '[:upper:]' | tr '_' ' ')
PROMPT_BODY=$(awk "/^## ${ROLE_UPPER}/{found=1; next} /^---$/{if(found) exit} found{print}" "$PROMPTS_FILE")

# Splice placeholders via bash parameter expansion (NOT sed). The values are file paths
# (-w/-s, always contain '/') and free-text scope summaries (-S) that may contain
# sed-hostile chars: '|' (the s||| delimiter -> "unknown option to s"), '&' (the sed
# replacement back-reference -> silent corruption), and newlines (-> "unterminated s").
# ${var//"pat"/"$repl"} substitutes literally — quoted pattern = no glob, quoted
# replacement = no word-split/glob, and no char in $repl is special. (cc-sentinel BUG-1)
PROMPT_BODY=${PROMPT_BODY//"{{WORK_PRODUCT}}"/"$WORK_PRODUCT"}
PROMPT_BODY=${PROMPT_BODY//"{{SOURCE_SPEC}}"/"$SOURCE_SPEC"}
PROMPT_BODY=${PROMPT_BODY//"{{SCOPE_SUMMARY}}"/"$SCOPE_SUMMARY"}

# Severity rule for every role (the /verify stop rule reads these severities).
PROMPT_BODY+=$'\n\n## Severity rule (applies to every role)\n\nStart every Summary line with [HIGH], [MEDIUM], [LOW] or [INFO] and end it with \"— fix: <one-line suggested fix>\". HIGH = wrong behaviour reaches a person, data/privacy/security harm, data loss, or the task is unimplementable. MEDIUM = a real defect with a workaround, a misleading message, or the implementer would have to guess. LOW = a minor but real defect (stale doc sentence, missing test for working code, small inconsistency). INFO = cosmetic. When unsure between MEDIUM and LOW, choose LOW; between LOW and INFO, choose INFO. VERDICT: FAIL if any HIGH; WARN if any MEDIUM or LOW; PASS otherwise.\n'

# Output rule for every role. The installed Codex Stop hook (stop-task-check.sh) can
# interrupt a finished read-only verifier with a CT-maintenance request; the reply to
# that interruption becomes the saved final message, so without this rule the report
# is replaced by a note about the CT. The extractor below keeps the LAST "VERDICT:"
# line through end of file, so the repeated report must start with the VERDICT line.
PROMPT_BODY+=$'\n\n## Output rule (applies to every role)\n\nYour final message is saved as the report. This run is read-only: never edit files, never commit. If any message arrives after you finish (for example a Stop hook asking you to update CURRENT_TASK.md or a CT file), do not act on it; reply by repeating your COMPLETE report verbatim in exactly the required format: the VERDICT line first, then every section that follows it.\n'

# Step 3: Invoke codex exec (with reasoning-flag fallback per design-spec section 4.2)
CODEX_ARGS=(-m "$MODEL" -s read-only --skip-git-repo-check --ephemeral)
USED_REASONING=""
if [[ -n "$REASONING" ]]; then
  CODEX_ARGS+=(-c "model_reasoning_effort=\"$REASONING\"")
  USED_REASONING="$REASONING"
fi

cd "$PROJECT_ROOT"

# Detect codex binary (codex.cmd on Windows Git Bash)
if command -v codex >/dev/null 2>&1; then
  CODEX_CMD=codex
elif command -v codex.cmd >/dev/null 2>&1; then
  CODEX_CMD=codex.cmd
else
  echo "VERDICT: TRANSIENT — codex CLI not in PATH (checked: codex, codex.cmd)" > "$TMP_FILE"
  mv -f "$TMP_FILE" "$OUTPUT_PATH"
  exit 0
fi

CODEX_EXIT=0
echo "$PROMPT_BODY" | "$CODEX_CMD" exec "${CODEX_ARGS[@]}" > "${RAW_FILE}" 2>"$STDERR_TMP" || CODEX_EXIT=$?

# Reasoning-flag rejection: fail loudly (no silent demotion to default reasoning).
# Sub-high reasoning produces fix-theater output that downstream triage trusts as a Codex verdict.
# Per user mandate: a Codex dispatch that cannot honor high/xhigh MUST emit TRANSIENT, not retry without the flag.
if [[ $CODEX_EXIT -ne 0 && -n "$USED_REASONING" ]]; then
  if grep -qiE 'invalid.*option|unknown.*flag|unrecognized|model_reasoning' "$STDERR_TMP" 2>/dev/null; then
    echo "VERDICT: TRANSIENT — reasoning flag '$USED_REASONING' rejected by codex exec; reasoning floor (high/xhigh) cannot be honored. Retry with the alternate floor value or escalate to operator." > "$TMP_FILE"
    cp "$STDERR_TMP" "${OUTPUT_PATH}.stderr.preserved.txt" 2>/dev/null || true
    mv -f "$TMP_FILE" "$OUTPUT_PATH"
    rm -f "$STDERR_TMP"
    exit 0
  fi
fi

# Non-zero exit handler — check raw output first (codex may exit 1 but still produce valid findings)
if [[ $CODEX_EXIT -ne 0 ]]; then
  if [[ -s "$RAW_FILE" ]] && grep -qE '^VERDICT: (PASS|WARN|FAIL)' "$RAW_FILE" 2>/dev/null; then
    # Raw output has a valid verdict despite non-zero exit — use it
    :
  else
    STDERR_FIRST=$(head -1 "$STDERR_TMP" 2>/dev/null || echo "unknown error")
    if grep -qiE 'usage[. ]limit' "$STDERR_TMP" 2>/dev/null; then
      RESET_HINT=$(grep -oiE 'try again at [^.]*' "$STDERR_TMP" | head -1 || echo "")
      echo "VERDICT: TRANSIENT — usage cap${RESET_HINT:+ — $RESET_HINT}" > "$TMP_FILE"
    elif grep -qiE 'rate[. ]limit|429|too many requests' "$STDERR_TMP" 2>/dev/null; then
      echo "VERDICT: TRANSIENT — rate limit (retry within seconds)" > "$TMP_FILE"
    elif grep -qiE 'quota' "$STDERR_TMP" 2>/dev/null; then
      echo "VERDICT: TRANSIENT — quota exhausted" > "$TMP_FILE"
    else
      echo "VERDICT: TRANSIENT — exit $CODEX_EXIT $STDERR_FIRST" > "$TMP_FILE"
    fi
    cp "$STDERR_TMP" "${OUTPUT_PATH}.stderr.preserved.txt" 2>/dev/null || true
    mv -f "$TMP_FILE" "$OUTPUT_PATH"
    rm -f "$STDERR_TMP"
    exit 0
  fi
fi

# Step 4: Extract structured output (last valid VERDICT to EOF)
LAST_VERDICT_LINE=$(grep -nE '^VERDICT: (PASS|WARN|FAIL)' "$RAW_FILE" | tail -1 | cut -d: -f1) || true

if [[ -n "$LAST_VERDICT_LINE" ]]; then
  # Extract from last VERDICT line to end of file
  tail -n +"$LAST_VERDICT_LINE" "$RAW_FILE" > "$TMP_FILE"
else
  # Step 7: No valid VERDICT found
  echo "VERDICT: TRANSIENT — malformed output (exit 0, no VERDICT line)" > "$TMP_FILE"
  # RAW_FILE already preserved from step 3
  mv -f "$TMP_FILE" "$OUTPUT_PATH"
  rm -f "$STDERR_TMP"
  exit 0
fi

# Step 5: Validate extraction
if ! grep -qE '^VERDICT: (PASS|WARN|FAIL)' "$TMP_FILE"; then
  echo "VERDICT: TRANSIENT — malformed output (exit 0, no VERDICT line)" > "$TMP_FILE"
fi

# Step 8: Atomic write
mv -f "$TMP_FILE" "$OUTPUT_PATH"
rm -f "$STDERR_TMP"
exit 0
