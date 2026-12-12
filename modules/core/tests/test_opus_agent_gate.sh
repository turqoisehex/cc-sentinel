#!/usr/bin/env bash
# Tests for opus-agent-gate.sh. Run: bash test_opus_agent_gate.sh  (exit 0 = all pass)
set -u
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
# Deployed layout: hook beside this test. Source layout: modules/core/hooks/ next to modules/core/tests/.
HOOK="$TEST_DIR/opus-agent-gate.sh"
[[ -f "$HOOK" ]] || HOOK="$TEST_DIR/../hooks/opus-agent-gate.sh"
TMP="$(mktemp -d)"
trap 'rm -r "$TMP"' EXIT
mkdir -p "$TMP/proj/.claude/agents" "$TMP/home/.claude/agents" "$TMP/home/.claude/plugins/cache/mkt/someplugin/1.0.0/agents"
def() { printf -- '---\nname: %s\ndescription: t\n%b---\nbody\n' "$2" "$3" > "$1"; }
def "$TMP/proj/.claude/agents/dq.md"        dq        'model: "opus"\n'
def "$TMP/proj/.claude/agents/sq.md"        sq        "model: 'opus'\n"
def "$TMP/proj/.claude/agents/cm.md"        cm        'model: opus   # judgment\n'
def "$TMP/proj/.claude/agents/crlf.md"      crlf      $'model: opus\r\n'
def "$TMP/proj/.claude/agents/son.md"       son       'model: sonnet\n'
def "$TMP/proj/.claude/agents/nomodel.md"   nomodel   ''
def "$TMP/proj/.claude/agents/inh.md"       inh       'model: inherit\n'
def "$TMP/home/.claude/agents/userop.md"    userop    'model: Opus\n'
def "$TMP/home/.claude/plugins/cache/mkt/someplugin/1.0.0/agents/rev.md" rev 'model: opus\n'
def "$TMP/home/.claude/plugins/cache/mkt/someplugin/1.0.0/agents/fast.md" fast 'model: haiku\n'

PASS=0; FAIL=0
check() {  # name expected(ask|allow) json [env-model]
  local name="$1" want="$2" json="$3" envm="${4-sonnet}" got
  got="$(printf '%s' "$json" | HOME="$TMP/home" CLAUDE_PROJECT_DIR="$TMP/proj" CLAUDE_CODE_SUBAGENT_MODEL="$envm" bash "$HOOK" | grep -o '"permissionDecision": *"ask"' >/dev/null && echo ask || echo allow)"
  if [[ "$got" == "$want" ]]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $name (want $want, got $got)"; fi
}
A='{"tool_name":"Agent","tool_input":{"prompt":"x"'
check "explicit opus"                ask   "$A,\"model\":\"opus\"}}"
check "explicit fable"               ask   "$A,\"model\":\"fable\"}}"
check "explicit full opus id"        ask   "$A,\"model\":\"claude-opus-5-5\"}}"
check "explicit sonnet"              allow "$A,\"model\":\"sonnet\"}}"
check "explicit haiku"               allow "$A,\"model\":\"haiku\"}}"
check "unknown alias"                ask   "$A,\"model\":\"best\"}}"
check "gp no model, env sonnet"      allow "$A,\"subagent_type\":\"general-purpose\"}}"
check "gp no model, env opus"        ask   "$A,\"subagent_type\":\"general-purpose\"}}" opus
check "gp no model, env unset"       ask   "$A}}" ""
check "Explore built-in"             allow "$A,\"subagent_type\":\"Explore\"}}"
check "Plan inherits"                ask   "$A,\"subagent_type\":\"Plan\"}}"
check "fork inherits"                ask   "$A,\"subagent_type\":\"fork\"}}"
check "def double-quoted opus"       ask   "$A,\"subagent_type\":\"dq\"}}"
check "def single-quoted opus"       ask   "$A,\"subagent_type\":\"sq\"}}"
check "def opus with comment"        ask   "$A,\"subagent_type\":\"cm\"}}"
check "def opus with CRLF"           ask   "$A,\"subagent_type\":\"crlf\"}}"
check "def sonnet"                   allow "$A,\"subagent_type\":\"son\"}}"
check "def no model, env sonnet"     allow "$A,\"subagent_type\":\"nomodel\"}}"
check "def inherit"                  ask   "$A,\"subagent_type\":\"inh\"}}"
check "user-level def Opus (case)"   ask   "$A,\"subagent_type\":\"userop\"}}"
check "plugin def opus"              ask   "$A,\"subagent_type\":\"someplugin:rev\"}}"
check "plugin def haiku"             allow "$A,\"subagent_type\":\"someplugin:fast\"}}"
check "unknown agent type"           ask   "$A,\"subagent_type\":\"nosuch\"}}"
check "explicit sonnet beats def"    allow "$A,\"subagent_type\":\"dq\",\"model\":\"sonnet\"}}"
check "invalid JSON input"           ask   'not json'
check "non-Agent tool"               allow '{"tool_name":"Bash","tool_input":{"command":"ls"}}'
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
