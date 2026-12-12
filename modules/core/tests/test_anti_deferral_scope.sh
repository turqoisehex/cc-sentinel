#!/usr/bin/env bash
# Tests for anti-deferral.sh file-path scoping and bounded patterns.
# Run: bash test_anti_deferral_scope.sh  (exit 0 = all pass)
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="$DIR/anti-deferral.sh"
[[ -f "$HOOK" ]] || HOOK="$DIR/../hooks/anti-deferral.sh"
PASS=0; FAIL=0
check() {  # name expected(fire|quiet) tool file content
  local name="$1" want="$2" tool="$3" file="$4" content="$5" json got
  if [[ "$tool" == "Write" ]]; then
    json="$(jq -n --arg f "$file" --arg c "$content" '{tool_name:"Write",tool_input:{file_path:$f,content:$c}}')"
  else
    json="$(jq -n --arg f "$file" --arg c "$content" '{tool_name:"Edit",tool_input:{file_path:$f,old_string:"x",new_string:$c}}')"
  fi
  if printf '%s' "$json" | bash "$HOOK" | grep -q 'additionalContext'; then got=fire; else got=quiet; fi
  if [[ "$got" == "$want" ]]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $name (want $want, got $got)"; fi
}
LONG="note: the teacher spoke for a while.$(printf ' and then she paused and smiled%.0s' {1..40}) and we meet again later"
check "prose: next session in personal notes"  quiet Write "/home/u/notes/retreat.md"            "We will continue in the next session with the lesson."
check "prose: transcript long line"              quiet Write "/home/u/notes/transcripts/day2.md"       "$LONG"
check "prose: pre-existing in a letter"          quiet Edit  "/home/u/letters/aunt.md"             "the pre-existing condition of the house"
check "CT: next session"                         fire  Write "D:/proj/CURRENT_TASK.md"                           "Leave the rest for the next session."
check "CT channel: deferred to"                  fire  Edit  "D:/proj/CURRENT_TASK_ch3.md"                       "item deferred to a future sprint"
check "HANDOFF: can wait"                        fire  Write "D:/proj/HANDOFF.md"                                "The flaky test can wait."
check "CLAUDE.md: pre-existing"                  fire  Edit  "D:/proj/CLAUDE.md"                                 "this is a pre-existing problem"
check "docs plan: out of scope for now"          fire  Write "D:/proj/docs/plans/plan.md"                        "Caching is out of scope for now."
check "verification_findings: known issue"       fire  Write "D:/proj/verification_findings/triage.md"           "known issue, leave it"
check ".claude rule file: tracked in"            fire  Edit  "/home/u/.claude/rules/x.md"                     "tracked in the backlog"
check "windows backslash path in scope"          fire  Write 'D:\proj\docs\spec.md'                              "future work: add retries"
check "python code: TODO later"                  fire  Edit  "D:/proj/src/app.py"                                "# TODO: handle this later"
check "go code: pre-existing"                  fire  Edit  "D:/proj/cmd/main.go"                             "// pre-existing bug, not ours"
check "bounded: note...later far apart in CT"    quiet Write "D:/proj/CURRENT_TASK.md"                           "$LONG"
check "clean CT text"                            quiet Write "D:/proj/CURRENT_TASK.md"                           "All fixes applied and verified."
echo "anti-deferral scope: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
