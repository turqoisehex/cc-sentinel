#!/usr/bin/env bash
# Test harness for channel_commit.sh lock-serialization (two-channel collision test)
#
# SEQUENTIAL REGRESSION GUARD, NOT A CONCURRENCY TEST
# -------------------------------------------------------
# True concurrency (two real channel_commit.sh processes racing) cannot be driven
# reliably in this harness: channel_commit.sh runs UNLOCKED during the dispatch
# window (the long wait_for_results.sh call), so two concurrent invocations would
# not deterministically contend on the lock at all — they might both succeed with
# no collision observed, giving a vacuous green that proves nothing.
#
# Instead, the test drives the REAL lock mechanism deterministically:
#   1. The test manually pre-creates .git/commit.lock with FRESH holder files
#      (time/pid/channel) to simulate a held lock, defeating stale-detection.
#   2. channel 7 is launched in background — it loops on the exclusive create of
#      .git/commit.lock/pid and WAITS (real lock contention path exercised).
#   3. Contention is asserted: PID7 still alive + no new commit yet.
#   4. The simulated holder's lock is removed with rm -rf (the test owns it).
#   5. ch7 then acquires, stages, and commits.
#
# This is a sequential regression guard that locks the exact wait-loop behavior,
# per-channel file isolation, and lock-release contract. Label preserved per plan.
#
# Run: bash modules/commit-enforcement/tests/test_channel_commit_collision.sh

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
COMMIT_SCRIPT="$(cd "$SCRIPT_DIR/.." && pwd)/scripts/channel_commit.sh"

if [[ ! -f "$COMMIT_SCRIPT" ]]; then
  echo "ERROR: channel_commit.sh not found at $COMMIT_SCRIPT" >&2
  exit 1
fi

# Counters
PASS=0
FAIL=0
TOTAL=0

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'
if [[ ! -t 1 ]]; then RED=""; GREEN=""; NC=""; fi

# --- Test helpers (mirror test_channel_commit.sh) ---

setup_repo() {
  TMPDIR_ROOT=$(mktemp -d)
  REPO="$TMPDIR_ROOT/repo"
  mkdir -p "$REPO"
  cd "$REPO"

  git init --quiet
  git config user.email "test@test.com"
  git config user.name "Test"

  # Initial commit so HEAD exists
  echo "init" > init.txt
  git add init.txt
  git commit --quiet -m "initial"

  # Create verification_findings dir structure
  mkdir -p verification_findings/_pending_sonnet

  # Create a mock safe-commit.sh that just does git commit
  mkdir -p .claude/hooks
  cat > .claude/hooks/safe-commit.sh << 'MOCK_EOF'
#!/usr/bin/env bash
# Mock safe-commit.sh: just commit whatever is staged
shift  # consume --internal
MSG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -m) MSG="$2"; shift 2 ;;
    --local-verify|--skip-squad) shift ;;
    *) shift ;;
  esac
done
git commit --quiet -m "$MSG" --allow-empty-message 2>/dev/null
MOCK_EOF
  chmod +x .claude/hooks/safe-commit.sh

  # Create a mock wait_for_results.sh that creates fake result files
  # with the correct hash extracted from the dispatch file
  cat > "$TMPDIR_ROOT/mock_wait.sh" << 'MOCK_EOF'
#!/usr/bin/env bash
# Mock wait_for_results.sh: create result files immediately with matching hash
while [[ $# -gt 0 ]]; do
  case "$1" in
    --timeout) shift 2 ;;
    *) break ;;
  esac
done
# Look in all pending dirs for the dispatch file
DISPATCH=$(find verification_findings/_pending_sonnet -name 'verify_*.md' -print -quit 2>/dev/null)
HASH=""
if [[ -n "$DISPATCH" ]] && [[ -f "$DISPATCH" ]]; then
  HASH=$(grep '^Hash: ' "$DISPATCH" 2>/dev/null | awk '{print $2}')
fi
for f in "$@"; do
  mkdir -p "$(dirname "$f")"
  printf 'Hash: %s\nVERDICT: PASS\n' "${HASH}" > "$f"
done
MOCK_EOF
  chmod +x "$TMPDIR_ROOT/mock_wait.sh"

  # Prepare scripts_mock directory with our mocked versions
  mkdir -p "$REPO/scripts_mock"
  cp "$COMMIT_SCRIPT" "$REPO/scripts_mock/channel_commit.sh"
  cp "$TMPDIR_ROOT/mock_wait.sh" "$REPO/scripts_mock/wait_for_results.sh"
  chmod +x "$REPO/scripts_mock/channel_commit.sh" "$REPO/scripts_mock/wait_for_results.sh"
}

# Create a fresh heartbeat so the script uses normal dispatch (not local-verify fallback)
create_heartbeat() {
  local pending="${1:-verification_findings/_pending_sonnet}"
  mkdir -p "$pending"
  touch "$pending/.heartbeat"
}

teardown_repo() {
  # Kill any background processes that may still be running
  if [[ -n "${BG_PID7:-}" ]]; then
    kill "$BG_PID7" 2>/dev/null || true
    wait "$BG_PID7" 2>/dev/null || true
    BG_PID7=""
  fi
  cd /
  rm -rf "$TMPDIR_ROOT" 2>/dev/null
}

# Create a tracked file then modify it (so there's a diff to commit)
create_test_file() {
  local name="$1" content="${2:-test content}"
  echo "$content" > "$name"
  git add "$name"
  git commit --quiet -m "add $name"
  # Now modify it so there's something to commit
  echo "${content} modified" > "$name"
}

assert_true() {
  local condition="$1" label="$2"
  TOTAL=$((TOTAL + 1))
  if eval "$condition" 2>/dev/null; then
    echo -e "  ${GREEN}PASS${NC}: $label"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: $label — condition not met: $condition"
    FAIL=$((FAIL + 1))
  fi
}

assert_no_lock() {
  local label="$1"
  TOTAL=$((TOTAL + 1))
  if [[ ! -d ".git/commit.lock" ]]; then
    echo -e "  ${GREEN}PASS${NC}: $label (no stale lock)"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: $label — commit.lock still exists"
    FAIL=$((FAIL + 1))
  fi
}

# ==================== TESTS ====================

echo "=== channel_commit.sh Collision / Lock Serialization Test Harness ==="
echo ""

# --- Test C1: Lock contention — ch7 waits while lock is manually held ---
#
# SEQUENTIAL REGRESSION GUARD: drives the real acquire_lock wait-loop by manually
# pre-creating the lock dir with FRESH holder files (defeating stale-detection),
# launching ch7 in background, asserting it is blocked, then releasing and
# asserting ch7 commits successfully.
echo "Test C1: Lock contention — ch7 waits on manually-held lock, commits after release"
BG_PID7=""
setup_repo
create_test_file "file_ch7.txt" "channel 7 content"
mkdir -p "verification_findings/_pending_sonnet/ch7"
create_heartbeat "verification_findings/_pending_sonnet/ch7"

# Capture the git log count BEFORE the lock-hold test
COMMITS_BEFORE=$(git log --oneline | wc -l | tr -d ' ')

# Step 1: Manually create the lock dir with FRESH holder files (defeating stale-detection).
# REQUIRED: without a fresh time, stale-detection (~120s threshold) would remove the lock
# and ch7 would acquire immediately — no contention.
LOCK_DIR=".git/commit.lock"
mkdir -p "$LOCK_DIR"
date +%s > "$LOCK_DIR/time"          # FRESH timestamp (0s old — well below 120s threshold)
echo "99999" > "$LOCK_DIR/pid"       # fake holder PID (not a real process)
echo "simulated-holder" > "$LOCK_DIR/channel"

# Step 2: Launch ch7 in the background. It loops on the exclusive create of
# .git/commit.lock/pid (fails — the holder's pid exists) + sleep 1, i.e. it WAITS.
# --skip-squad avoids the squad step.
{
  bash "$REPO/scripts_mock/channel_commit.sh" \
    --channel 7 \
    --files "file_ch7.txt" \
    -m "test: ch7 collision" \
    --skip-squad \
    > "$TMPDIR_ROOT/ch7_stdout" 2> "$TMPDIR_ROOT/ch7_stderr"
  echo $? > "$TMPDIR_ROOT/ch7_exit"
} &
BG_PID7=$!

# Step 3: Assert contention — after ~1.5s, ch7 PID is alive AND no new commit yet.
sleep 2

# (a) PID7 still alive (ch7 is waiting on the lock)
TOTAL=$((TOTAL + 1))
if kill -0 "$BG_PID7" 2>/dev/null; then
  echo -e "  ${GREEN}PASS${NC}: ch7 PID still alive (blocked on lock)"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: ch7 process already exited (expected to be waiting on lock)"
  echo "    ch7 stderr: $(cat "$TMPDIR_ROOT/ch7_stderr" 2>/dev/null)"
  FAIL=$((FAIL + 1))
fi

# (b) No new commit while lock is held
COMMITS_DURING=$(git log --oneline | wc -l | tr -d ' ')
TOTAL=$((TOTAL + 1))
if [[ "$COMMITS_DURING" -le "$COMMITS_BEFORE" ]]; then
  echo -e "  ${GREEN}PASS${NC}: no new commit while lock is held (before=$COMMITS_BEFORE, during=$COMMITS_DURING)"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: unexpected commit while lock held (before=$COMMITS_BEFORE, during=$COMMITS_DURING)"
  FAIL=$((FAIL + 1))
fi

# Step 4: Release the simulated holder's lock with rm -rf (the test owns it, so no
# ordered release is needed). NOT rmdir — the dir contains holder files (time/pid/channel).
rm -rf "$LOCK_DIR"

# Step 5: Wait for ch7 to complete (it acquires lock, stages, and commits).
wait "$BG_PID7" 2>/dev/null || true
BG_PID7=""

CH7_EXIT=$(cat "$TMPDIR_ROOT/ch7_exit" 2>/dev/null || echo "unknown")
CH7_STDERR=$(cat "$TMPDIR_ROOT/ch7_stderr" 2>/dev/null || echo "")

# (c) ch7 exited successfully after lock released
TOTAL=$((TOTAL + 1))
if [[ "$CH7_EXIT" == "0" ]]; then
  echo -e "  ${GREEN}PASS${NC}: ch7 committed successfully after lock released (exit=0)"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: ch7 exited with code $CH7_EXIT (expected 0)"
  echo "    ch7 stderr: $CH7_STDERR"
  FAIL=$((FAIL + 1))
fi

# (d) ch7 commit is now in git log
TOTAL=$((TOTAL + 1))
if git log --oneline | grep -q "ch7 collision"; then
  echo -e "  ${GREEN}PASS${NC}: ch7 commit landed in git log"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: ch7 commit not found in git log"
  echo "    git log: $(git log --oneline)"
  FAIL=$((FAIL + 1))
fi

# (e) git fsck clean (--quiet not supported on all git versions, so omit it)
TOTAL=$((TOTAL + 1))
FSCK_OUT=$(git fsck --full 2>&1)
FSCK_EXIT=$?
if [[ $FSCK_EXIT -eq 0 ]]; then
  echo -e "  ${GREEN}PASS${NC}: git fsck clean after collision test"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: git fsck reported errors (exit=$FSCK_EXIT)"
  echo "    fsck: $FSCK_OUT"
  FAIL=$((FAIL + 1))
fi

# (f) lock dir absent after completion
assert_no_lock "lock dir absent after ch7 completion"

teardown_repo

# --- Test C2: Per-channel file isolation — ch2 and ch7 write to distinct paths ---
#
# Verifies that each channel writes to its own verification_findings paths (commit_check_ch2.md
# vs commit_check_ch7.md) and that each commit includes only its own channel's files.
# Uses sequential commits (ch2 then ch7) to avoid the HEAD-advanced conflict between
# Phase 1 and Phase 2 that a concurrent race would trigger.
# Note: staged_diff_chN.diff files are cleaned up by channel_commit.sh after each commit
# (rm -f on line ~429) — assert on commit_check_chN.md files which persist.
echo ""
echo "Test C2: Per-channel file isolation — ch2 and ch7 use distinct verification paths"
setup_repo
create_test_file "file_ch2.txt" "channel 2 content"
create_test_file "file_ch7.txt" "channel 7 content"
create_heartbeat "verification_findings/_pending_sonnet/ch2"
create_heartbeat "verification_findings/_pending_sonnet/ch7"

# Commit ch2 first
bash "$REPO/scripts_mock/channel_commit.sh" \
  --channel 2 \
  --files "file_ch2.txt" \
  -m "test: ch2 isolation" \
  --skip-squad \
  > "$TMPDIR_ROOT/c2_stdout" 2> "$TMPDIR_ROOT/c2_stderr"
C2_EXIT=$?

# Commit ch7 second (sequential — avoids HEAD conflict without complex hash pre-seeding)
bash "$REPO/scripts_mock/channel_commit.sh" \
  --channel 7 \
  --files "file_ch7.txt" \
  -m "test: ch7 isolation" \
  --skip-squad \
  > "$TMPDIR_ROOT/c7_stdout" 2> "$TMPDIR_ROOT/c7_stderr"
C7_EXIT=$?

TOTAL=$((TOTAL + 1))
if [[ $C2_EXIT -eq 0 && $C7_EXIT -eq 0 ]]; then
  echo -e "  ${GREEN}PASS${NC}: both ch2 and ch7 committed successfully (exit 0)"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: ch2 exit=$C2_EXIT, ch7 exit=$C7_EXIT (expected both 0)"
  echo "    ch2 stderr: $(cat "$TMPDIR_ROOT/c2_stderr")"
  echo "    ch7 stderr: $(cat "$TMPDIR_ROOT/c7_stderr")"
  FAIL=$((FAIL + 1))
fi

# Two channel commits in log (plus initial + create_test_file commits)
TOTAL=$((TOTAL + 1))
CH2_MATCH=$(git log --oneline | grep -c "ch2 isolation" || true)
CH7_MATCH=$(git log --oneline | grep -c "ch7 isolation" || true)
if [[ $CH2_MATCH -ge 1 && $CH7_MATCH -ge 1 ]]; then
  echo -e "  ${GREEN}PASS${NC}: both ch2 and ch7 commits present in git log"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: expected both ch2+ch7 in git log (ch2=$CH2_MATCH, ch7=$CH7_MATCH)"
  echo "    git log: $(git log --oneline)"
  FAIL=$((FAIL + 1))
fi

# Per-channel verification result files exist (commit_check_chN.md persists after commit)
TOTAL=$((TOTAL + 1))
if [[ -f "verification_findings/commit_check_ch2.md" && -f "verification_findings/commit_check_ch7.md" ]]; then
  echo -e "  ${GREEN}PASS${NC}: per-channel commit_check files exist (ch2 + ch7 are distinct)"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: missing per-channel commit_check files"
  echo "    ch2: $(ls verification_findings/commit_check_ch2.md 2>/dev/null || echo 'MISSING')"
  echo "    ch7: $(ls verification_findings/commit_check_ch7.md 2>/dev/null || echo 'MISSING')"
  FAIL=$((FAIL + 1))
fi

# ch2's commit_check does not contain ch7's file path (no cross-channel bleed)
TOTAL=$((TOTAL + 1))
if [[ -f "verification_findings/commit_check_ch2.md" ]]; then
  if ! grep -q "file_ch7.txt" "verification_findings/commit_check_ch2.md" 2>/dev/null; then
    echo -e "  ${GREEN}PASS${NC}: ch2 commit_check contains no ch7 files (no cross-channel bleed)"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: ch2 commit_check CONTAINS ch7 file (cross-channel bleed!)"
    FAIL=$((FAIL + 1))
  fi
else
  echo -e "  ${RED}FAIL${NC}: ch2 commit_check missing — cannot verify isolation"
  FAIL=$((FAIL + 1))
fi

# ch7's commit_check does not contain ch2's file path
TOTAL=$((TOTAL + 1))
if [[ -f "verification_findings/commit_check_ch7.md" ]]; then
  if ! grep -q "file_ch2.txt" "verification_findings/commit_check_ch7.md" 2>/dev/null; then
    echo -e "  ${GREEN}PASS${NC}: ch7 commit_check contains no ch2 files (no cross-channel bleed)"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: ch7 commit_check CONTAINS ch2 file (cross-channel bleed!)"
    FAIL=$((FAIL + 1))
  fi
else
  echo -e "  ${RED}FAIL${NC}: ch7 commit_check missing — cannot verify isolation"
  FAIL=$((FAIL + 1))
fi

# Each commit in git log includes only its own channel's file (no cross-channel staging leak)
TOTAL=$((TOTAL + 1))
CH2_COMMIT=$(git log --oneline | grep "ch2 isolation" | awk '{print $1}')
CH7_COMMIT=$(git log --oneline | grep "ch7 isolation" | awk '{print $1}')
CH2_OK="true"
CH7_OK="true"
if [[ -n "$CH2_COMMIT" ]]; then
  if git show --stat "$CH2_COMMIT" 2>/dev/null | grep -q "file_ch7.txt"; then
    CH2_OK="false"
  fi
fi
if [[ -n "$CH7_COMMIT" ]]; then
  if git show --stat "$CH7_COMMIT" 2>/dev/null | grep -q "file_ch2.txt"; then
    CH7_OK="false"
  fi
fi
if [[ "$CH2_OK" == "true" && "$CH7_OK" == "true" ]]; then
  echo -e "  ${GREEN}PASS${NC}: each commit includes only its own channel's files (no staging leak)"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: cross-channel file leaked into commit (ch2_ok=$CH2_OK, ch7_ok=$CH7_OK)"
  FAIL=$((FAIL + 1))
fi

# git fsck clean
TOTAL=$((TOTAL + 1))
FSCK_OUT2=$(git fsck --full 2>&1)
FSCK_EXIT2=$?
if [[ $FSCK_EXIT2 -eq 0 ]]; then
  echo -e "  ${GREEN}PASS${NC}: git fsck clean after isolation test"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: git fsck reported errors (exit=$FSCK_EXIT2)"
  echo "    fsck: $FSCK_OUT2"
  FAIL=$((FAIL + 1))
fi

assert_no_lock "lock dir absent after both channel commits"
teardown_repo

# --- Test C3: Concurrent two-channel end-to-end integration ---
#
# INTEGRATION TEST (tagged slow — two real concurrent processes).
# Unlike C1 (lock-contention unit) and C2 (sequential isolation), this test
# launches channel 2 and channel 3 as TRUE concurrent background processes and
# asserts that BOTH commits land with no file loss and no cross-channel staging
# leak.  Uses --governance to bypass the verification pipeline (governance mode
# sets LOCAL_VERIFY=true and skips dispatch entirely), which is the correct path
# for an integration harness that only wants to validate the lock serialization
# and per-channel staging logic end-to-end.
#
# Why --governance rather than --skip-squad:
#   --skip-squad still requires a heartbeat + mock wait_for_results.sh.  Two
#   concurrent invocations calling the same mock simultaneously would both try
#   to read from _pending_sonnet at the same time, producing a race on the
#   dispatch-file lookup.  --governance exits the verify loop immediately after
#   Phase 1 (no dispatch file written, no wait) and goes straight to Phase 2,
#   so the only shared resource is the .git/commit.lock — exactly what we test.
#
# Skip guard: set SKIP_SLOW_TESTS=1 to exclude from the fast commit-time suite.
echo ""
echo "Test C3: Concurrent two-channel end-to-end integration (SLOW — two real background processes)"

if [[ "${SKIP_SLOW_TESTS:-0}" == "1" ]]; then
  echo "  SKIP: SKIP_SLOW_TESTS=1 — skipping slow integration test"
else
  BG_PID2=""
  BG_PID3=""
  setup_repo
  create_test_file "file_ch2_c3.txt" "channel 2 c3 content"
  create_test_file "file_ch3_c3.txt" "channel 3 c3 content"

  # Launch ch2 and ch3 concurrently.  --governance skips the entire verification
  # pipeline so no heartbeat or mock wait is needed.
  {
    bash "$REPO/scripts_mock/channel_commit.sh" \
      --channel 2 \
      --files "file_ch2_c3.txt" \
      -m "test: ch2 concurrent" \
      --governance \
      > "$TMPDIR_ROOT/c3_ch2_stdout" 2> "$TMPDIR_ROOT/c3_ch2_stderr"
    echo $? > "$TMPDIR_ROOT/c3_ch2_exit"
  } &
  BG_PID2=$!

  {
    bash "$REPO/scripts_mock/channel_commit.sh" \
      --channel 3 \
      --files "file_ch3_c3.txt" \
      -m "test: ch3 concurrent" \
      --governance \
      > "$TMPDIR_ROOT/c3_ch3_stdout" 2> "$TMPDIR_ROOT/c3_ch3_stderr"
    echo $? > "$TMPDIR_ROOT/c3_ch3_exit"
  } &
  BG_PID3=$!

  # Wait for both to complete (governance path is fast — Phase1+Phase2 with no dispatch).
  wait "$BG_PID2" 2>/dev/null || true
  wait "$BG_PID3" 2>/dev/null || true
  BG_PID2=""
  BG_PID3=""

  C3_CH2_EXIT=$(cat "$TMPDIR_ROOT/c3_ch2_exit" 2>/dev/null || echo "unknown")
  C3_CH3_EXIT=$(cat "$TMPDIR_ROOT/c3_ch3_exit" 2>/dev/null || echo "unknown")

  # (a) Both processes exited successfully
  TOTAL=$((TOTAL + 1))
  if [[ "$C3_CH2_EXIT" == "0" && "$C3_CH3_EXIT" == "0" ]]; then
    echo -e "  ${GREEN}PASS${NC}: both ch2 and ch3 exited 0 (concurrent governance commits)"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: expected both exit 0 — ch2=$C3_CH2_EXIT ch3=$C3_CH3_EXIT"
    echo "    ch2 stderr: $(cat "$TMPDIR_ROOT/c3_ch2_stderr" 2>/dev/null)"
    echo "    ch3 stderr: $(cat "$TMPDIR_ROOT/c3_ch3_stderr" 2>/dev/null)"
    FAIL=$((FAIL + 1))
  fi

  # (b) Both commit messages are present in git log (no commit was lost)
  TOTAL=$((TOTAL + 1))
  C3_CH2_MATCH=$(git log --oneline | grep -c "ch2 concurrent" || true)
  C3_CH3_MATCH=$(git log --oneline | grep -c "ch3 concurrent" || true)
  if [[ $C3_CH2_MATCH -ge 1 && $C3_CH3_MATCH -ge 1 ]]; then
    echo -e "  ${GREEN}PASS${NC}: both ch2 and ch3 concurrent commits present in git log (no commit lost)"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: missing commit(s) — ch2=$C3_CH2_MATCH ch3=$C3_CH3_MATCH"
    echo "    git log: $(git log --oneline)"
    FAIL=$((FAIL + 1))
  fi

  # (c) ch2's commit does not contain ch3's file (no cross-channel staging leak)
  TOTAL=$((TOTAL + 1))
  C3_CH2_COMMIT=$(git log --oneline | grep "ch2 concurrent" | awk '{print $1}' | head -1)
  if [[ -n "$C3_CH2_COMMIT" ]]; then
    if ! git show --stat "$C3_CH2_COMMIT" 2>/dev/null | grep -q "file_ch3_c3.txt"; then
      echo -e "  ${GREEN}PASS${NC}: ch2 concurrent commit contains no ch3 files (no staging leak)"
      PASS=$((PASS + 1))
    else
      echo -e "  ${RED}FAIL${NC}: ch2 concurrent commit CONTAINS ch3 file (cross-channel staging leak)"
      FAIL=$((FAIL + 1))
    fi
  else
    echo -e "  ${RED}FAIL${NC}: ch2 concurrent commit not found — cannot verify isolation"
    FAIL=$((FAIL + 1))
  fi

  # (d) ch3's commit does not contain ch2's file
  TOTAL=$((TOTAL + 1))
  C3_CH3_COMMIT=$(git log --oneline | grep "ch3 concurrent" | awk '{print $1}' | head -1)
  if [[ -n "$C3_CH3_COMMIT" ]]; then
    if ! git show --stat "$C3_CH3_COMMIT" 2>/dev/null | grep -q "file_ch2_c3.txt"; then
      echo -e "  ${GREEN}PASS${NC}: ch3 concurrent commit contains no ch2 files (no staging leak)"
      PASS=$((PASS + 1))
    else
      echo -e "  ${RED}FAIL${NC}: ch3 concurrent commit CONTAINS ch2 file (cross-channel staging leak)"
      FAIL=$((FAIL + 1))
    fi
  else
    echo -e "  ${RED}FAIL${NC}: ch3 concurrent commit not found — cannot verify isolation"
    FAIL=$((FAIL + 1))
  fi

  # (e) Both files exist on disk after concurrent commits (no file was lost)
  TOTAL=$((TOTAL + 1))
  if [[ -f "file_ch2_c3.txt" && -f "file_ch3_c3.txt" ]]; then
    echo -e "  ${GREEN}PASS${NC}: both channel files present on disk after concurrent commits"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: file(s) missing after concurrent commits"
    echo "    ch2 file: $(ls file_ch2_c3.txt 2>/dev/null || echo 'MISSING')"
    echo "    ch3 file: $(ls file_ch3_c3.txt 2>/dev/null || echo 'MISSING')"
    FAIL=$((FAIL + 1))
  fi

  # (f) git fsck clean after concurrent commits
  TOTAL=$((TOTAL + 1))
  FSCK_OUT3=$(git fsck --full 2>&1)
  FSCK_EXIT3=$?
  if [[ $FSCK_EXIT3 -eq 0 ]]; then
    echo -e "  ${GREEN}PASS${NC}: git fsck clean after concurrent commit test"
    PASS=$((PASS + 1))
  else
    echo -e "  ${RED}FAIL${NC}: git fsck reported errors after concurrent commits (exit=$FSCK_EXIT3)"
    echo "    fsck: $FSCK_OUT3"
    FAIL=$((FAIL + 1))
  fi

  # (g) lock dir absent after both concurrent processes finish
  assert_no_lock "lock dir absent after concurrent two-channel commit"

  teardown_repo
fi

# --- Test C4: Held lock still blocks when mkdir reports success on an existing dir ---
#
# uutils mkdir (the default coreutils on Ubuntu 25.10 and later) can report
# success to two concurrent callers. A lock whose ownership is the mkdir lets
# both into the critical section (that is how C3 failed on ubuntu-26.04 CI). This
# test makes the race deterministic: a PATH shim mkdir exits 0 whenever the
# directory already exists, the lock is held by a simulated holder, and ch4 must
# still wait.
echo ""
echo "Test C4: Held lock blocks even when mkdir reports success on an existing dir"
BG_PID7=""
setup_repo
create_test_file "file_ch4.txt" "channel 4 content"
mkdir -p "verification_findings/_pending_sonnet/ch4"
create_heartbeat "verification_findings/_pending_sonnet/ch4"

SHIM_DIR="$TMPDIR_ROOT/shim"
mkdir -p "$SHIM_DIR"
REAL_MKDIR="$(command -v mkdir)"
cat > "$SHIM_DIR/mkdir" << SHIM_EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in -*) ;; *) [[ -d "\$a" ]] && exit 0 ;; esac
done
exec "$REAL_MKDIR" "\$@"
SHIM_EOF
chmod +x "$SHIM_DIR/mkdir"

COMMITS_BEFORE=$(git log --oneline | wc -l | tr -d ' ')
LOCK_DIR=".git/commit.lock"
mkdir -p "$LOCK_DIR"
date +%s > "$LOCK_DIR/time"
echo "99999" > "$LOCK_DIR/pid"
echo "simulated-holder" > "$LOCK_DIR/channel"

{
  PATH="$SHIM_DIR:$PATH" bash "$REPO/scripts_mock/channel_commit.sh" \
    --channel 4 \
    --files "file_ch4.txt" \
    -m "test: ch4 shim mkdir" \
    --skip-squad \
    > "$TMPDIR_ROOT/ch4_stdout" 2> "$TMPDIR_ROOT/ch4_stderr"
  echo $? > "$TMPDIR_ROOT/ch4_exit"
} &
BG_PID7=$!

sleep 2

TOTAL=$((TOTAL + 1))
if kill -0 "$BG_PID7" 2>/dev/null; then
  echo -e "  ${GREEN}PASS${NC}: ch4 still waiting while the lock is held"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: ch4 exited while the lock was held (took the lock because mkdir reported success)"
  echo "    ch4 stderr: $(cat "$TMPDIR_ROOT/ch4_stderr" 2>/dev/null)"
  FAIL=$((FAIL + 1))
fi

COMMITS_DURING=$(git log --oneline | wc -l | tr -d ' ')
TOTAL=$((TOTAL + 1))
if [[ "$COMMITS_DURING" -le "$COMMITS_BEFORE" ]]; then
  echo -e "  ${GREEN}PASS${NC}: no commit while the lock is held (before=$COMMITS_BEFORE, during=$COMMITS_DURING)"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: commit landed while the lock was held (before=$COMMITS_BEFORE, during=$COMMITS_DURING)"
  FAIL=$((FAIL + 1))
fi

rm -rf "$LOCK_DIR"
wait "$BG_PID7" 2>/dev/null || true
BG_PID7=""

CH4_EXIT=$(cat "$TMPDIR_ROOT/ch4_exit" 2>/dev/null || echo "unknown")
TOTAL=$((TOTAL + 1))
if [[ "$CH4_EXIT" == "0" ]] && git log --oneline | grep -q "ch4 shim mkdir"; then
  echo -e "  ${GREEN}PASS${NC}: ch4 committed after the lock was released"
  PASS=$((PASS + 1))
else
  echo -e "  ${RED}FAIL${NC}: ch4 did not commit after release (exit=$CH4_EXIT)"
  echo "    ch4 stderr: $(cat "$TMPDIR_ROOT/ch4_stderr" 2>/dev/null)"
  FAIL=$((FAIL + 1))
fi

assert_no_lock "lock dir absent after ch4 completion"

teardown_repo

# ==================== SUMMARY ====================

echo ""
echo "========================================="
echo "  RESULTS: $PASS passed, $FAIL failed ($TOTAL total)"
echo "========================================="

if [[ $FAIL -gt 0 ]]; then
  exit 1
else
  echo "All tests passed."
  exit 0
fi
