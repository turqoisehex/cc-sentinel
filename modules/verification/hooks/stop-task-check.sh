#!/usr/bin/env bash
# Stop hook: three blocking checks (R1, R2, R7) with supporting behaviors (R3-R6).
#
# Glossary: CC = Claude Code, CT = CURRENT_TASK (the .md state files).
#
# REQUIREMENTS:
#   R1. Completion gate — if assistant claims work is done (completion language
#       in last message), require verification evidence before allowing stop.
#       Evidence: squad dir with all expected PASS/WARN verdicts, or VERIFICATION_BLOCKED
#       marker in the active CT file. (WARN = issues found but non-blocking.)
#   R2. Staleness gate — if any active CT file is stale (default 15 min,
#       env-overridable via SENTINEL_STALE_SEC), block and request a progress
#       update before stopping.
#   R3. Listener bypass — Sonnet/Opus listener sessions (stateless service
#       loops) must never be blocked. Detection: SENTINEL_LISTENER env var
#       (primary, set by spawn.py) or "Watching _pending_(sonnet|opus)/"
#       / "Waiting for work on ch[0-9]+" message patterns (fallback).
#   R4. Channel scoping — each session only checks its own CT files.
#       SENTINEL_CHANNEL=N → shared CT + ch{N} CT.
#       No env var → the resolver derives the channel from the session transcript
#       (genuine /opus N, re-derived every Stop) or the per-session registry
#       (.session_channel/<session_id>); presence-but-unresolved fails closed on
#       a completion claim.
#       Unset (truly unchanneled) → shared CT + every channel CT (parent has no
#       channel of its own, so it owns every channel CT in the repo).
#       Squad evidence is always scoped to the active channels found above.
#   R5. Anti-loop — CC sets stop_hook_active=true after first block.
#       Second stop attempt always allowed.
#   R6. Fail-open at boundaries — input-parse / decision-emit failures
#       (jq / unknown JSON shape) → exit 0, no output → allow stop. This
#       prevents a malformed input from soft-bricking the session.
#       Note: this fail-open rule does NOT extend to evidence integrity.
#       Commit-pair recency (Check 1.5) fails CLOSED when stat/date return
#       0/empty or yield a negative age — unknown age is treated as "not
#       recent," not as "recent."
#   R7. Deferral gate — if assistant message contains deferral language
#       ("deferred items", "future sprint", etc.), block and require developer
#       permission. Complements PreToolUse anti-deferral hook (which only
#       sees file writes, not conversational output).
#
# Checks CURRENT_TASK.md (shared index) + CURRENT_TASK_ch{N}.md (own channel).
# Agent names for squad validation: see modules/verification/reference/verification-squad.md.
set -u

LOGFILE="${SENTINEL_DEBUG_LOG:-/dev/null}"
[[ -n "${SENTINEL_DEBUG:-}" ]] && LOGFILE="/tmp/stop-hook-debug-$$.log"

# Read hook input from stdin
INPUT="$(cat)" || exit 0

# Log every invocation for diagnostics
{
  echo "=== $(date '+%Y-%m-%d %H:%M:%S') ==="
  echo "$INPUT" | jq '{session_id, cwd, stop_hook_active, hook_event_name, msg_len: (.last_assistant_message | length)}' 2>/dev/null
} >> "$LOGFILE" 2>/dev/null

# Extract all needed fields from JSON in one jq call (avoids 4-5 subprocess forks)
# session_id + transcript_path go BEFORE last_assistant_message because the message
# is variable-length (sed grabs lines 6+). Do NOT reorder without updating the sed
# indices below.
PARSED="$(echo "$INPUT" | jq -r '[
  (.stop_hook_active // "false"),
  (.last_assistant_message | length | tostring),
  (.cwd // ""),
  (.session_id // ""),
  (.transcript_path // ""),
  (.last_assistant_message // "")
] | join("\n")' 2>/dev/null | tr -d '\r')" || exit 0

# Split into variables by line number (last field captures lines 6+ for multiline messages)
STOP_HOOK_ACTIVE="$(echo "$PARSED" | sed -n '1p')"
LAST_MSG_LEN="$(echo "$PARSED" | sed -n '2p')"
CWD="$(echo "$PARSED" | sed -n '3p')"
SESSION_ID="$(echo "$PARSED" | sed -n '4p')"
TRANSCRIPT_PATH="$(echo "$PARSED" | sed -n '5p')"
LAST_MSG="$(echo "$PARSED" | sed -n '6,$p')"

# Prevent infinite loops: if we already blocked once, allow the stop
if [[ "$STOP_HOOK_ACTIVE" == "true" ]]; then
  echo "  -> ALLOW (stop_hook_active)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

# Guard: if no assistant message, this is startup/init — always allow
if [[ -z "$LAST_MSG_LEN" ]] || [[ "$LAST_MSG_LEN" -lt 1 ]]; then
  echo "  -> ALLOW (no assistant message / startup)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

# --- BYPASS: Listener sessions (environment variable) ---
# Set by spawn.py for listener sessions at launch time. Unconditional bypass —
# listeners are stateless service loops that must not touch CT files.
# Value must be the string literal "true" (set by spawn.py at launch time).
# The message pattern check below is a fallback for manual launches.
HOOK_LISTENER="${SENTINEL_LISTENER:-}"
if [[ "$HOOK_LISTENER" == "true" ]]; then
  echo "  -> ALLOW (listener env var)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

# Find project directory containing CURRENT_TASK.md
PROJECT_DIR=""
for dir in "$CWD" "$(pwd)" "$(git rev-parse --show-toplevel 2>/dev/null || true)"; do
  [[ -z "$dir" ]] && continue
  if [[ -f "$dir/CURRENT_TASK.md" ]]; then
    PROJECT_DIR="$dir"
    break
  fi
done

if [[ -z "$PROJECT_DIR" ]]; then
  echo "  -> ALLOW (no CURRENT_TASK.md)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

# Channel scoping starts here. This env line reads the channel from the env var (the
# /spawn back-compat path); the resolver below derives it from the transcript or registry
# when no env var is set. A RESOLVED channel scopes TASK_FILES to own-channel CT + shared
# CT (the FM-2 fix). A TRULY unchanneled session (no env, no transcript/registry witness)
# is the parent: TASK_FILES = shared + EVERY channel CT so Check 1 can catch any channel's
# VERIFICATION_BLOCKED — but the CHECK 2 staleness guard skips channel CTs for it (a parent
# isn't nagged about other channels' staleness). See the TASK_FILES build + guards below.
# Deployed mirrors may extend this with project-local fallbacks (e.g.,
# a project-local channel env var (e.g. ${MYPROJECT_CHANNEL})). See spec § F8 canonical/deployed divergence note.
HOOK_CHANNEL="${SENTINEL_CHANNEL:-}"
# Sanitize: channel must be a bare integer (prevents glob/pattern injection in
# file-path construction and [[ pattern ]] matching downstream).
if [[ -n "$HOOK_CHANNEL" ]] && ! [[ "$HOOK_CHANNEL" =~ ^[0-9]+$ ]]; then
  echo "  -> SENTINEL_CHANNEL='$HOOK_CHANNEL' is not a bare integer; treating as unchanneled" >> "$LOGFILE" 2>/dev/null
  HOOK_CHANNEL=""
fi
# Normalize leading zeros from the env channel too (SENTINEL_CHANNEL=04 -> 4), matching the
# transcript + pre-warm paths so every channel source builds the same ch{N} filenames.
[[ -n "$HOOK_CHANNEL" ]] && HOOK_CHANNEL="$((10#$HOOK_CHANNEL))"

# BEGIN resolve_hook_channel
# Env-var-free channel resolution. Operates only on $HOOK_CHANNEL (already set by the
# per-copy env-layer line), $SESSION_ID, $TRANSCRIPT_PATH — NO SENTINEL_/<PROJECT>_ tokens
# here, so this region is byte-identical across canonical + deployed copies (parity-drift
# check enforces it). Sets HOOK_CHANNEL=N on CHANNELED; sets RESOLVE_STATE for the
# PRESENCE-but-unresolved states (consumed by the guards below). All jq runs without
# pipefail/-e, captured via 2>/dev/null; on empty/error it falls through to the PRESENCE
# decision (which fails CLOSED on a completion claim).
_rhc_find_transcript() {
  local tp="$1" sid="$2" cwd="$3"
  tp="${tp/#\~/$HOME}"
  if [[ -n "$tp" ]] && [[ -f "$tp" ]]; then printf '%s' "$tp"; return 0; fi
  [[ -z "$sid" ]] && return 1
  local -a cands=()
  shopt -s nullglob
  local g
  for g in "$HOME"/.claude/projects/*/"$sid".jsonl; do cands+=("$g"); done
  shopt -u nullglob
  [[ ${#cands[@]} -eq 0 ]] && return 1
  local -A seen=()
  local -a uniq=()
  local c rp
  for c in "${cands[@]}"; do
    rp="$(realpath "$c" 2>/dev/null || echo "$c")"
    if [[ -z "${seen[$rp]:-}" ]]; then seen[$rp]=1; uniq+=("$c"); fi
  done
  if [[ ${#uniq[@]} -eq 1 ]]; then printf '%s' "${uniq[0]}"; return 0; fi
  local slug
  slug="$(printf '%s' "$cwd" | sed 's#[/:\\]#-#g')"
  for c in "${uniq[@]}"; do
    if [[ "$c" == *"$slug"* ]]; then printf '%s' "$c"; return 0; fi
  done
  # No cwd-slug match (e.g. a case-variant project dir) — fall back to newest mtime.
  echo "  -> transcript glob: no cwd-slug match among ${#uniq[@]} candidates; using newest mtime" >> "$LOGFILE" 2>/dev/null
  local newest="" newest_mt=0 mt
  for c in "${uniq[@]}"; do
    mt="$(stat -c %Y "$c" 2>/dev/null || stat -f %m "$c" 2>/dev/null || echo 0)"
    if [[ "$mt" -gt "$newest_mt" ]]; then newest_mt="$mt"; newest="$c"; fi
  done
  [[ -n "$newest" ]] && { printf '%s' "$newest"; return 0; }
  return 1
}
_rhc_transcript_channel() {
  local file="$1"
  { [[ -z "$file" ]] || [[ ! -f "$file" ]]; } && return 1
  local n
  # Tag asymmetry is INTENTIONAL (spec F3): the grep prefilter keys on
  # <command-name>/opus</command-name> (cheap line narrowing); the jq predicate keys on
  # <command-message>opus</command-message> (the genuine-wrapper witness). Both tags appear
  # on every real /opus invocation and on NO tool_result/echo — equivalent narrowing gates.
  n="$(grep -a '<command-name>/opus</command-name>' "$file" 2>/dev/null \
    | jq -r 'select(.type=="user")
        | select((.message.content|type)=="string")
        | select(.isSidechain!=true)
        | select(.message.content|test("<command-message>opus</command-message>"))
        | (.message.content|capture("<command-args>(?<n>[0-9]+)")|.n)' 2>/dev/null \
    | tr -d '\r' | grep -E '^[0-9]+$' | tail -1)"
  # Normalize leading zeros (/opus 04 -> 4) so HOOK_CHANNEL matches CURRENT_TASK_ch4.md,
  # not a nonexistent ch04. 10# forces base-10 (no octal); digit-only validated above.
  [[ -n "$n" ]] && n="$((10#$n))"
  [[ -n "$n" ]] && { printf '%s' "$n"; return 0; }
  return 1
}
_rhc_transcript_presence() {
  local file="$1"
  { [[ -z "$file" ]] || [[ ! -f "$file" ]]; } && return 1
  # Same intentional tag asymmetry as _rhc_transcript_channel (grep prefilter on
  # <command-name>, jq witness on <command-message>; spec F3).
  grep -a '<command-name>/opus</command-name>' "$file" 2>/dev/null \
    | jq -e 'select(.type=="user")
        | select((.message.content|type)=="string")
        | select(.isSidechain!=true)
        | select(.message.content|test("<command-message>opus</command-message>"))' \
        >/dev/null 2>&1
}
_rhc_cache_write() {
  local n="$1"
  [[ "$SESSION_ID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || return 0
  local dir="${PROJECT_DIR}/verification_findings/.session_channel"
  local tmp="${dir}/.${SESSION_ID}.tmp.$$"
  { mkdir -p "$dir" && printf '%s' "$n" > "$tmp" && mv -f "$tmp" "$dir/$SESSION_ID"; } 2>/dev/null || true
}
resolve_hook_channel() {
  RESOLVE_STATE=""  # NOT local on purpose: consumed by the fail-closed + conservative
                    # guards AFTER this call returns. Adding 'local' here silently breaks them.
  local cache_dir="${PROJECT_DIR}/verification_findings/.session_channel"
  local cache_file="${cache_dir}/${SESSION_ID}"
  local sid_ok="false"
  [[ "$SESSION_ID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] && sid_ok="true"
  if [[ -n "$HOOK_CHANNEL" ]]; then
    if [[ "$sid_ok" == "true" ]]; then
      local _tf _tn
      _tf="$(_rhc_find_transcript "$TRANSCRIPT_PATH" "$SESSION_ID" "$CWD")" || _tf=""
      _tn="$(_rhc_transcript_channel "$_tf")" || _tn=""
      if [[ -n "$_tn" ]] && [[ "$_tn" != "$HOOK_CHANNEL" ]]; then
        echo "  -> env channel $HOOK_CHANNEL wins; transcript disagrees ($_tn)" >> "$LOGFILE" 2>/dev/null
      fi
      # Seed the registry from the env channel (spawn-back-compat: a future env-less
      # resume of this session reads it as the step-3 fallback). Not cache invalidation.
      _rhc_cache_write "$HOOK_CHANNEL"
    fi
    return 0
  fi
  [[ "$sid_ok" == "false" ]] && return 0
  local tfile tchan
  tfile="$(_rhc_find_transcript "$TRANSCRIPT_PATH" "$SESSION_ID" "$CWD")" || tfile=""
  tchan="$(_rhc_transcript_channel "$tfile")" || tchan=""
  if [[ -n "$tchan" ]]; then
    HOOK_CHANNEL="$tchan"
    _rhc_cache_write "$tchan"
    return 0
  fi
  if [[ -f "$cache_file" ]]; then
    local cval
    cval="$(tr -d '\r' < "$cache_file" 2>/dev/null | head -n1)"
    if [[ "$cval" =~ ^[0-9]+$ ]]; then
      HOOK_CHANNEL="$((10#$cval))"  # normalize (defensive; all writers already normalize)
      return 0
    fi
  fi
  # No valid N. Compute PRESENCE (wrapper-level witness, no args-validation):
  # (i) a registry entry exists, OR (ii) a genuine /opus wrapper in the transcript.
  local presence="false"
  [[ -f "$cache_file" ]] && presence="true"
  if [[ "$presence" == "false" ]]; then
    _rhc_transcript_presence "$tfile" && presence="true"
  fi
  [[ "$presence" == "true" ]] && RESOLVE_STATE="ambiguous-presence"
  return 0
}
resolve_hook_channel
# END resolve_hook_channel

TASK_FILES=()
if [[ -n "$HOOK_CHANNEL" ]]; then
  # Channeled session: own channel + shared index
  [[ -f "${PROJECT_DIR}/CURRENT_TASK.md" ]] && TASK_FILES+=("${PROJECT_DIR}/CURRENT_TASK.md")
  [[ -f "${PROJECT_DIR}/CURRENT_TASK_ch${HOOK_CHANNEL}.md" ]] && TASK_FILES+=("${PROJECT_DIR}/CURRENT_TASK_ch${HOOK_CHANNEL}.md")
else
  # Manual session (no channel env var): scope = shared CT + every channel CT
  # in project root. Recovers stop-time enforcement for sessions that didn't
  # go through spawn.py. Terminal-status channels (PAUSED/AWAITING/etc.) are
  # treated as non-active below, so this won't false-positive on idle channels.
  [[ -f "${PROJECT_DIR}/CURRENT_TASK.md" ]] && TASK_FILES+=("${PROJECT_DIR}/CURRENT_TASK.md")
  shopt -s nullglob
  for ct in "${PROJECT_DIR}"/CURRENT_TASK_ch*.md; do
    TASK_FILES+=("$ct")
  done
  shopt -u nullglob
fi

# Helper: extract channel number from a CT file (empty = unchanneled/shared)
get_channel() {
  local f="$1"
  grep -oE '\*\*Channel:\*\*[[:space:]]*[0-9]+' "$f" 2>/dev/null | grep -oE '[0-9]+' | head -1
}

# Determine aggregate task status across all CT files
# "active" if ANY file has active work; "complete" if any claims complete; "none" otherwise
TASK_STATUS="none"
ACTIVE_FILES=()
for tf in "${TASK_FILES[@]}"; do
  if grep -qiE '\*\*Status:\*\*[[:space:]]*(COMPLETE|ALL DONE|PAUSED|AWAITING|BLOCKED|ARCHIVED)' "$tf" 2>/dev/null; then
    [[ "$TASK_STATUS" == "none" ]] && TASK_STATUS="complete"
  elif grep -qiE '\*\*Status:\*\*' "$tf" 2>/dev/null; then
    # Any non-COMPLETE status with a Status header = active
    TASK_STATUS="active"
    ACTIVE_FILES+=("$tf")
  elif grep -qiE '^\|\s*[0-9]+\s*\|.*\|\s*IN PROGRESS' "$tf" 2>/dev/null; then
    # Active Channels pipe-table row: | N | Owner | IN PROGRESS -- ... | CT file |
    TASK_STATUS="active"
    ACTIVE_FILES+=("$tf")
  elif grep -iE '\*\*Phase:\*\*[[:space:]]*/[0-9]' "$tf" 2>/dev/null | grep -qivE '(complete|done|finished)'; then
    TASK_STATUS="active"
    ACTIVE_FILES+=("$tf")
  fi
done

if [[ "$TASK_STATUS" == "none" ]]; then
  echo "  -> ALLOW (no active task in any CT file)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

# Completion language patterns (hoisted here so the fail-closed gate below can use it)
COMPLETION_PATTERNS="(all (items |steps |tasks |work )?(are |is )?(done|complete)|work is (complete|done|finished)|sprint is (complete|done)|task is (complete|done)|everything.s (done|complete)|implementation.* complete|ship.ready|what.s next|what should we|shall we move on|ready to move)"

# Fail-closed gate (spec D / C.1): a PRESENCE-but-unresolved session that claims
# completion must BLOCK before Check 1 — otherwise ACTIVE_FILES (built from the
# unchanneled glob-all) lets a FOREIGN channel's VERIFICATION_BLOCKED satisfy R1
# (the live FM-2). Independent gate; precedes Check 1 AND the bypasses. The completion
# test is disjoint from the waiting-for-agents bypass language, so a waiting session is
# unaffected; for an ambiguous-presence session, a completion claim correctly takes
# precedence (channel ambiguity must be resolved with /opus N first).
if [[ "${RESOLVE_STATE:-}" == "ambiguous-presence" ]]; then
  if echo "$LAST_MSG" | grep -qiE "$COMPLETION_PATTERNS" 2>/dev/null; then
    REASON="COMPLETION WITHOUT RESOLVED CHANNEL: This session adopted a channel (a genuine /opus invocation or a registry entry is present) but no valid channel number resolved (e.g. /opus with missing or non-numeric args, or a corrupt registry entry). Re-run /opus N to re-adopt your channel, then stop again."
    REASON_JSON=$(printf '%s' "$REASON" | jq -Rs '.' | tr -d '\r') || exit 0
    echo "  -> BLOCK (fail-closed: presence but unresolved channel)" >> "$LOGFILE" 2>/dev/null
    echo "{\"decision\": \"block\", \"reason\": ${REASON_JSON}}"
    exit 0
  fi
  # PRESENCE && !completion-claim -> UNCHANNELED_CONSERVATIVE: credit zero channel
  # evidence (skip Check 1.5 below); own-staleness suppression is handled by the
  # existing empty-HOOK_CHANNEL staleness guard.
  RESOLVE_STATE="conservative"
fi

# --- CHECK 1: Completion claim without verification ---
# LAST_MSG already extracted in consolidated jq call above

# --- BYPASS: Waiting for agents (fires before R1 — agents need time, not verification) ---
if echo "$LAST_MSG" | grep -qiE "(agent|agents).*(still running|running|pending|remaining|waiting)|(waiting for).*(agent|results|report)" 2>/dev/null; then
  echo "  -> ALLOW (waiting for agents)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

# --- BYPASS: Listener sessions (message pattern — fallback for manual launches) ---
# Fires before R1 — listeners are stateless and never claim completion.
# Matches the idle announce line. Once the listener picks up work, the last
# message changes and normal CT enforcement applies. (See R3 in header.)
if echo "$LAST_MSG" | grep -qiE "Watching _pending_(sonnet|opus)/|Waiting for work on ch[0-9]+" 2>/dev/null; then
  echo "  -> ALLOW (listener session — announce pattern)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

# Completion signal: completion language in assistant message (REQUIRED).
# COMPLETE status in CURRENT_TASK.md alone is NOT sufficient — it may be stale
# from a previous task. The commit hook (safe-commit.sh) is the hard gate at commit time.
COMPLETION_CLAIMED="false"
if echo "$LAST_MSG" | grep -qiE "$COMPLETION_PATTERNS" 2>/dev/null; then
  COMPLETION_CLAIMED="true"
fi

# --- BYPASS: Question-ending messages WITHOUT completion language ---
# "Which spec?" → bypass. "Work is done, what next?" → still blocked.
LAST_MSG_TRIMMED="$(echo "$LAST_MSG" | sed 's/[[:space:]]*$//')"
if [[ "$COMPLETION_CLAIMED" == "false" ]] && [[ "$LAST_MSG_TRIMMED" == *"?" ]]; then
  echo "  -> ALLOW (question, no completion language)" >> "$LOGFILE" 2>/dev/null
  exit 0
fi

if [[ "$COMPLETION_CLAIMED" == "true" ]]; then
  # Claimed completion — check for verification evidence
  VERIFICATION_FOUND="false"
  PAIR_FAIL=""  # Hoisted to outer scope so the terminal REASON block can name failing pair files (A4).

  # Check 1: VERIFICATION_BLOCKED marker in ACTIVE CT files only (not all files)
  # BLOCKED means max-rounds exhausted and issues presented to user — still counts as verification done
  # NOTE: VERIFICATION_PASSED is NOT accepted here — it's self-attestation (model writes it without
  # proof that Squad actually ran). Only actual squad files or VERIFICATION_BLOCKED satisfy this gate.
  # Scoped to ACTIVE_FILES to prevent cross-channel leak (ch1 BLOCKED satisfying ch2 gate).
  for tf in "${ACTIVE_FILES[@]}"; do
    if grep -qE "VERIFICATION_BLOCKED" "$tf" 2>/dev/null; then
      VERIFICATION_FOUND="true"
      break
    fi
  done

  # Check 1.5: Commit-time pair (commit-adversarial + commit-cold-reader)
  # channel_commit.sh runs these two reviewers before letting a commit land. If
  # their PASS/WARN verdicts are recent, they satisfy R1 for the work that just
  # landed. Window is configurable via SENTINEL_COMMIT_RECENCY_SEC (default 900s).
  # Fail-closed on clock or stat failure — unknown age != recent.
  # Trust model is the same as VERIFICATION_BLOCKED: operator + audit, not crypto.
  # Conservative guard (D7/C.1): an UNCHANNELED_CONSERVATIVE session must NOT read the
  # commit pair (skip the whole block) — else it falls through to the top-level unsuffixed
  # pair, a new FM-3 variant. Defensive depth: a conservative session has no completion
  # claim at time of writing, so it never reaches this block via the current code path —
  # this guards a future refactor.
  if [[ "$VERIFICATION_FOUND" == "false" ]] && [[ "${RESOLVE_STATE:-}" != "conservative" ]]; then
    COMMIT_RECENCY_SEC="${SENTINEL_COMMIT_RECENCY_SEC:-900}"

    # Channel comes from the resolver above (env / transcript / registry).
    if [[ -n "$HOOK_CHANNEL" ]]; then
      PAIR_CHECK="${PROJECT_DIR}/verification_findings/commit_check_ch${HOOK_CHANNEL}.md"
      PAIR_COLD="${PROJECT_DIR}/verification_findings/commit_cold_read_ch${HOOK_CHANNEL}.md"
    else
      PAIR_CHECK="${PROJECT_DIR}/verification_findings/commit_check.md"
      PAIR_COLD="${PROJECT_DIR}/verification_findings/commit_cold_read.md"
    fi

    if [[ -f "$PAIR_CHECK" ]] && [[ -f "$PAIR_COLD" ]]; then
      PAIR_CHECK_OK="false"
      PAIR_COLD_OK="false"
      grep -qE "^VERDICT: (PASS|WARN)( |$)" "$PAIR_CHECK" 2>/dev/null && PAIR_CHECK_OK="true"
      grep -qE "^VERDICT: (PASS|WARN)( |$)" "$PAIR_COLD" 2>/dev/null && PAIR_COLD_OK="true"

      if [[ "$PAIR_CHECK_OK" == "true" ]] && [[ "$PAIR_COLD_OK" == "true" ]]; then
        NOW=$(date +%s 2>/dev/null || echo 0)
        CHECK_MTIME=$(stat -c %Y "$PAIR_CHECK" 2>/dev/null || stat -f %m "$PAIR_CHECK" 2>/dev/null || echo 0)
        COLD_MTIME=$(stat -c %Y "$PAIR_COLD" 2>/dev/null || stat -f %m "$PAIR_COLD" 2>/dev/null || echo 0)

        # Fail-closed on clock or stat failure: unknown age != recent
        if [[ "$NOW" -gt 0 ]] && [[ "$CHECK_MTIME" -gt 0 ]] && [[ "$COLD_MTIME" -gt 0 ]]; then
          CHECK_AGE=$((NOW - CHECK_MTIME))
          COLD_AGE=$((NOW - COLD_MTIME))
          # Fail-closed on negative age (clock skew / future-dated pair file):
          # Bash -le treats negative ages as "within window," so without this
          # guard a future-dated pair would silently satisfy R1.
          if [[ "$CHECK_AGE" -ge 0 ]] && [[ "$COLD_AGE" -ge 0 ]] && [[ "$CHECK_AGE" -le "$COMMIT_RECENCY_SEC" ]] && [[ "$COLD_AGE" -le "$COMMIT_RECENCY_SEC" ]]; then
            VERIFICATION_FOUND="true"
            echo "  -> commit pair satisfies R1 ($(basename "$PAIR_CHECK") + $(basename "$PAIR_COLD"), ages ${CHECK_AGE}s/${COLD_AGE}s)" >> "$LOGFILE" 2>/dev/null
          else
            _pair_note=""
            [[ "$CHECK_AGE" -lt 0 || "$COLD_AGE" -lt 0 ]] && _pair_note=" (negative age = future-dated file, check clock skew)"
            PAIR_FAIL="${PAIR_FAIL} $(basename "$PAIR_CHECK")(age=${CHECK_AGE}s) $(basename "$PAIR_COLD")(age=${COLD_AGE}s) vs window ${COMMIT_RECENCY_SEC}s${_pair_note}"
            echo "  -> commit pair stale or future-dated (ages ${CHECK_AGE}s/${COLD_AGE}s vs window ${COMMIT_RECENCY_SEC}s)" >> "$LOGFILE" 2>/dev/null
          fi
        else
          echo "  -> commit pair recency check skipped (clock/stat failure: NOW=$NOW CHECK_MTIME=$CHECK_MTIME COLD_MTIME=$COLD_MTIME)" >> "$LOGFILE" 2>/dev/null
        fi
      else
        [[ "$PAIR_CHECK_OK" == "false" ]] && PAIR_FAIL="${PAIR_FAIL} $(basename "$PAIR_CHECK")"
        [[ "$PAIR_COLD_OK" == "false" ]] && PAIR_FAIL="${PAIR_FAIL} $(basename "$PAIR_COLD")"
        echo "  -> commit pair present but no PASS/WARN verdict:${PAIR_FAIL}" >> "$LOGFILE" 2>/dev/null
      fi
    fi
  fi

  # Check 1.6: Squad validation — scoped to active channels to prevent cross-channel leak
  # (numbered 1.6, between Check 1.5 and the CHECK 2 staleness section, to avoid the
  # name collision the spec § C.1 warned about: the hook's CHECK 2 is the *staleness* gate).
  # Build allowed squad dir patterns from ACTIVE_FILES
  SQUAD_PATTERNS=()
  HAS_UNCHANNELED_ACTIVE="false"
  for tf in "${ACTIVE_FILES[@]}"; do
    ACH=$(get_channel "$tf")
    if [[ -n "$ACH" ]]; then
      SQUAD_PATTERNS+=("squad_ch${ACH}_")
    else
      HAS_UNCHANNELED_ACTIVE="true"
    fi
  done

  for SQUAD_DIR in "${PROJECT_DIR}/verification_findings/squad_"*/; do
    [[ ! -d "$SQUAD_DIR" ]] && continue
    SQUAD_TAG="$(basename "$SQUAD_DIR")"

    # Hard channel isolation (primary gate): channeled sessions only check
    # their own channel's squad dirs; unchanneled sessions only check
    # unchanneled squad dirs. Prevents cross-channel blocking entirely.
    if [[ -n "$HOOK_CHANNEL" ]]; then
      [[ "$SQUAD_TAG" != squad_ch${HOOK_CHANNEL}_* ]] && continue
    else
      # Unchanneled: skip any channeled squad dir
      [[ "$SQUAD_TAG" == squad_ch[0-9]* ]] && continue
      # Also skip unchanneled squad dirs unless there's active unchanneled work
      [[ "$HAS_UNCHANNELED_ACTIVE" == "false" ]] && continue
    fi

    # Secondary scope check via ACTIVE_FILES (handles multi-channel edge cases)
    SQUAD_ALLOWED="false"
    if [[ ${#SQUAD_PATTERNS[@]} -gt 0 ]]; then
      for sp in "${SQUAD_PATTERNS[@]}"; do
        if [[ "$SQUAD_TAG" == ${sp}* ]]; then
          SQUAD_ALLOWED="true"
          break
        fi
      done
    fi
    if [[ "$HAS_UNCHANNELED_ACTIVE" == "true" ]] && [[ "$SQUAD_TAG" != squad_ch[0-9]* ]]; then
      SQUAD_ALLOWED="true"
    fi
    [[ "$SQUAD_ALLOWED" == "false" ]] && continue
    # Source of truth for agent names: modules/verification/reference/verification-squad.md
    SQUAD_EXPECTED=("mechanical.md" "adversarial.md" "completeness.md" "dependency.md" "cold_reader.md" "fidelity.md")

    # Check for manifest.json (smart filtering) — overrides default SQUAD_EXPECTED
    if [[ -f "$SQUAD_DIR/manifest.json" ]]; then
      if ! jq -e '.launched' "$SQUAD_DIR/manifest.json" >/dev/null 2>&1; then
        echo "WARNING: manifest.json exists but contains invalid JSON — using default agents" >&2
      else
        MANIFEST_AGENTS=$(jq -r '.launched[]? // empty' "$SQUAD_DIR/manifest.json" 2>/dev/null | tr -d '\r')
        if [[ -n "$MANIFEST_AGENTS" ]]; then
          SQUAD_EXPECTED=()
          while IFS= read -r agent; do
            agent="${agent//$'\r'/}"
            [[ -n "$agent" ]] && SQUAD_EXPECTED+=("${agent}")
          done <<< "$MANIFEST_AGENTS"
          # If we ended up with empty array, restore default
          if [[ ${#SQUAD_EXPECTED[@]} -eq 0 ]]; then
            SQUAD_EXPECTED=("mechanical.md" "adversarial.md" "completeness.md" "dependency.md" "cold_reader.md" "fidelity.md")
          fi
        fi
      fi
    fi

    SQUAD_EXISTS=0
    SQUAD_PASS=0
    SQUAD_MISSING=""
    SQUAD_FAILED=""
    for tf in "${SQUAD_EXPECTED[@]}"; do
      if [[ -f "$SQUAD_DIR/$tf" ]]; then
        SQUAD_EXISTS=$((SQUAD_EXISTS + 1))
        if grep -qE "^VERDICT: (PASS|WARN)( |$)" "$SQUAD_DIR/$tf" 2>/dev/null; then
          SQUAD_PASS=$((SQUAD_PASS + 1))
        else
          SQUAD_FAILED="${SQUAD_FAILED} ${tf}"
        fi
      else
        SQUAD_MISSING="${SQUAD_MISSING} ${tf}"
      fi
    done

    # NOTE: Blocks on first incomplete squad dir where at least one expected
    # agent file exists. Empty/irrelevant dirs are skipped (the no-evidence
    # block fires instead). If a newer passing squad also exists, the old one
    # still blocks — clean up old dirs before claiming completion. Safe direction
    # (false block, not false allow). The anti-loop (R5) limits to one extra stop.
    # H3 fix: if commit-pair (Check 1.5) or VERIFICATION_BLOCKED (Check 1) already
    # satisfied R1, do not block on a stale partial squad. Stale dirs should still
    # be cleaned up; pair path provides relief, not amnesty.
    if [[ "$VERIFICATION_FOUND" == "false" ]] && [[ "$SQUAD_EXISTS" -gt 0 ]] && [[ "$SQUAD_PASS" -lt ${#SQUAD_EXPECTED[@]} ]]; then
      REASON="INCOMPLETE VERIFICATION SQUAD (${SQUAD_TAG}): Squad directory exists but not all ${#SQUAD_EXPECTED[@]} agents passed (${SQUAD_PASS}/${#SQUAD_EXPECTED[@]})."
      if [[ -n "$SQUAD_MISSING" ]]; then
        REASON="${REASON} Missing:${SQUAD_MISSING}."
      fi
      if [[ -n "$SQUAD_FAILED" ]]; then
        REASON="${REASON} Failed (no VERDICT: PASS or WARN):${SQUAD_FAILED}."
      fi
      REASON="${REASON} Fix failing agents and re-run. All ${#SQUAD_EXPECTED[@]} must PASS or WARN before completion."
      REASON_JSON=$(printf '%s' "$REASON" | jq -Rs '.' | tr -d '\r') || exit 0
      echo "  -> BLOCK (${SQUAD_TAG} incomplete: ${SQUAD_PASS}/${#SQUAD_EXPECTED[@]} pass)" >> "$LOGFILE" 2>/dev/null
      echo "{\"decision\": \"block\", \"reason\": ${REASON_JSON}}"
      exit 0
    fi

    # All agents exist and pass — this squad counts as verification evidence
    if [[ "$SQUAD_PASS" -eq ${#SQUAD_EXPECTED[@]} ]]; then
      VERIFICATION_FOUND="true"
    fi
  done

  if [[ "$VERIFICATION_FOUND" == "false" ]]; then
    REASON="COMPLETION WITHOUT VERIFICATION: No verification evidence found. Run the Verification Squad — it is required by default for all non-exempt work. The feeling of completion is a trigger to BEGIN verification, not end work. If the completion language in your message was incidental (not a real claim), you may stop again — the anti-loop (R5) always allows the second stop."
    if [[ -n "$PAIR_FAIL" ]]; then
      REASON="${REASON} Commit pair did not satisfy R1:${PAIR_FAIL}. Both files must have VERDICT: PASS|WARN and mtimes within ${COMMIT_RECENCY_SEC}s. Fix the failing pair file(s) or rerun the commit-time agents and stop again."
    fi
    REASON_JSON=$(printf '%s' "$REASON" | jq -Rs '.' | tr -d '\r') || exit 0
    echo "  -> BLOCK (completion without verification)" >> "$LOGFILE" 2>/dev/null
    echo "{\"decision\": \"block\", \"reason\": ${REASON_JSON}}"
    exit 0
  fi
fi

# --- CHECK 2: Stale CT files (only for active/in-progress tasks) ---
if [[ "$TASK_STATUS" == "active" ]] && [[ ${#ACTIVE_FILES[@]} -gt 0 ]]; then
  NOW=$(date +%s) || exit 0
  # Staleness threshold (spec D7): 15 min default, env-overridable. Channeling
  # re-activates this check per-channel; the old 120s was too aggressive mid-workflow.
  STALE_SEC="${SENTINEL_STALE_SEC:-900}"
  if ! [[ "$STALE_SEC" =~ ^[0-9]+$ ]]; then STALE_SEC=900; fi
  STALE_FILES=""
  for tf in "${ACTIVE_FILES[@]}"; do
    FNAME="$(basename "$tf")"
    # Channeled sessions own their channel CT — skip shared CT staleness check
    # to avoid forcing shared CT writes that bloat the shared index.
    if [[ -n "$HOOK_CHANNEL" ]] && [[ "$FNAME" == "CURRENT_TASK.md" ]]; then
      continue
    fi
    # Symmetric guard: unchanneled (manual) sessions don't own channel CTs.
    # The glob fallback above adds every active channel CT to ACTIVE_FILES so
    # the completion gate (R1) can detect verification claims, but staleness
    # of other sessions' CTs is not this session's responsibility to fix.
    if [[ -z "$HOOK_CHANNEL" ]] && [[ "$FNAME" == CURRENT_TASK_ch*.md ]]; then
      continue
    fi
    FILE_MTIME=$(stat -c %Y "$tf" 2>/dev/null || stat -f %m "$tf" 2>/dev/null) || continue
    FILE_MTIME=$(echo "$FILE_MTIME" | tr -d '\r')
    DIFF=$((NOW - FILE_MTIME)) || continue
    if [[ "$DIFF" -ge "$STALE_SEC" ]]; then
      CH=$(get_channel "$tf")
      if [[ -n "$CH" ]]; then
        STALE_FILES="${STALE_FILES} ${FNAME} (ch${CH}, ${DIFF}s)"
      else
        STALE_FILES="${STALE_FILES} ${FNAME} (${DIFF}s)"
      fi
    fi
  done

  # NOTE: A previous ANY_FRESH shortcut allowed stop if ANY active CT was fresh,
  # even when other channels' CTs were stale. This was removed because in multi-
  # channel setups, one channel's activity would exempt all others — allowing
  # sessions to stop without updating their own CT. Now each stale file is
  # reported individually. The stop_hook_active anti-loop (R5) ensures a
  # session can always stop on its second attempt.

  if [[ -n "$STALE_FILES" ]]; then
    if [[ -n "$HOOK_CHANNEL" ]]; then
      REASON="Active CT file(s) not updated recently:${STALE_FILES}. Before stopping, bring your channel CT up to date: tick off completed steps ([ ] -> [x]), add any new tasks or follow-ups you discovered, and revise the status / next-step to match reality. This is real maintenance, NOT a one-line status append — but do NOT blank the file or delete completed history. Then stop again."
    else
      REASON="Active CT file(s) not updated recently:${STALE_FILES}. Before stopping, bring the CT up to date: tick off completed steps ([ ] -> [x]), add any newly-discovered tasks, and revise the status to match reality. This is real maintenance, NOT a one-line status append — but do NOT blank or rewrite it from scratch. Then stop again."
    fi
    REASON_JSON=$(printf '%s' "$REASON" | jq -Rs '.' | tr -d '\r') || exit 0
    echo "  -> BLOCK (stale:${STALE_FILES})" >> "$LOGFILE" 2>/dev/null
    echo "{\"decision\": \"block\", \"reason\": ${REASON_JSON}}"
    exit 0
  fi
fi

# --- CHECK 3: Deferral language in assistant message ---
# Catches "Deferred items:", "future sprint", etc. in conversational output
# where the PreToolUse anti-deferral hook cannot see it (not a file write).
DEFERRAL_PATTERNS="deferred (items|deployment|to |as )|future sprint|later sprint|next sprint|handle this later|address this later|out of scope for now|separate (pass|effort|session) needed"
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|flag(ging|ged)?( this| it| them)?( for| as) (future|later|cleanup|follow.?up)"
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|noting (this |it |them )?for (future|later|cleanup|follow.?up)"
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|not (touching|fixing|changing|addressing|resolving)( this| that| it| them)? without (your |the |developer |explicit )?permission"
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|leaving( this| that| it| them)? (for|to) (future|later|cleanup|follow.?up)"
# Responsibility deflection — reclassifying found work as "not mine to fix".
# Mirrors the DEFLECT cluster in modules/core/hooks/anti-deferral.sh so the
# Stop hook catches the same pattern in conversational output (PreToolUse
# only sees file writes).
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|pre.?existing"
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|known (issue|bug|debt|problem)|existing (issue|bug|debt|problem)|legacy (issue|bug|debt|problem)"
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|inherited (issue|bug|debt|problem)|outside (my|this|the|current) scope"
DEFERRAL_PATTERNS="${DEFERRAL_PATTERNS}|not (my|our) (problem|responsibility|concern|job)|was (like this|this way) before"
if echo "$LAST_MSG" | grep -qiE "$DEFERRAL_PATTERNS" 2>/dev/null; then
  REASON="DEFERRAL IN CONVERSATION: Your last message contains deferral language. Rule 0: fix it now, UNLESS the developer already approved this specific deferral in this conversation (then ignore and stop again). First confirm this is a real in-scope unfixed item and not a false-positive phrase match; if it is a false match, stop again. If it is real and the correct fix is not obvious, UNDERSTAND it before touching code: check git history, read the relevant spec, and investigate end-to-end (never assume a deviation is a bug). Ask for a DD only when the design intent is genuinely unclear. Once you understand the problem, make the fix, then /grill to stress-test it before stopping."
  REASON_JSON=$(printf '%s' "$REASON" | jq -Rs '.' | tr -d '\r') || exit 0
  echo "  -> BLOCK (deferral language)" >> "$LOGFILE" 2>/dev/null
  echo "{\"decision\": \"block\", \"reason\": ${REASON_JSON}}"
  exit 0
fi

# All three checks passed (completion, staleness, deferral) — allow stop
echo "  -> ALLOW (all checks passed)" >> "$LOGFILE" 2>/dev/null
exit 0
