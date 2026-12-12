#!/usr/bin/env bash
# Every registered agent file must open with YAML frontmatter that parses and has name and description.
# sonnet-verifier.md is deliberately unregistered (no frontmatter) and is skipped.
# Checked directories: the project's .claude/agents, ~/.claude/agents, and (in the cc-sentinel
# source tree) every modules/*/agents directory.
set -u
PY=python; command -v python >/dev/null || PY=python3
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIRS=("${CLAUDE_PROJECT_DIR:-$PWD}/.claude/agents" "$HOME/.claude/agents")
for d in "$DIR"/../agents "$DIR"/../../*/agents; do
  [[ -d "$d" ]] && DIRS+=("$(cd "$d" && pwd)")
done
"$PY" - "${DIRS[@]}" <<'PYEOF'
import sys, pathlib, re
try:
    import yaml
except ImportError:
    yaml = None
fail = ok = 0
seen = set()
for d in sys.argv[1:]:
    for p in sorted(pathlib.Path(d).glob("*.md")):
        key = p.resolve()
        if key in seen or p.name == "sonnet-verifier.md":
            continue
        seen.add(key)
        text = p.read_text(encoding="utf-8").replace("\r\n", "\n")
        err = None
        if not text.startswith("---\n"):
            err = "no frontmatter"
        else:
            end = text.find("\n---", 4)
            if end < 0:
                err = "unterminated frontmatter"
            elif yaml is not None:
                try:
                    fm = yaml.safe_load(text[4:end])
                    if not isinstance(fm, dict):
                        err = "frontmatter is not a mapping"
                    elif not fm.get("name") or not fm.get("description"):
                        err = "missing name or description"
                except yaml.YAMLError as e:
                    err = "YAML error: %s" % str(e).splitlines()[0]
            else:
                body = text[4:end]
                if not re.search(r"^name:\s*\S", body, re.M) or not re.search(r"^description:\s*\S", body, re.M):
                    err = "missing name or description"
        if err:
            fail += 1; print("FAIL %s: %s" % (p, err))
        else:
            ok += 1; print("PASS %s" % p.name)
print("agent frontmatter: %d passed, %d failed" % (ok, fail))
sys.exit(1 if fail else 0)
PYEOF
