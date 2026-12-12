---
name: perfect
description: "Post-implementation quality pass: evaluate, grill loop, verification squad, and proof of correctness with user gates. Phase /4 of the sprint pipeline. Also invoked as /4."
---

# /perfect — Post-Implementation Quality Pass (alias: /4)

`/perfect` (session files) or `/perfect <subsystem>` (named target)

**Channel:** CT=`CURRENT_TASK_chN.md` (channeled) or `CURRENT_TASK.md`. Scripts: `SENTINEL_CHANNEL=N`. `[chN/]`=dispatch subdir, `[_chN]`=file suffix, `[chN_]`=squad prefix. Full rules: `.claude/reference/channel-routing.md`.

**Step 0:** Before any other work, TaskCreate every step. Mark in_progress->completed.

## Delegation

**Default mode:** Steps marked DELEGATE: spawn Sonnet subagent via `Agent(model: "sonnet")` with the delegation prompt. Output to `verification_findings/` paths specified per step.

**Duo mode:** Steps marked DELEGATE: update CT first, write self-contained prompt to `verification_findings/_pending_sonnet/[chN/]`, wait via `bash ~/.claude/scripts/wait_for_results.sh <paths>`.

## Phase 1: Scope and Evaluate

### 1. Scope

- Bare: session files, fall back to `git diff main...HEAD`.
- Named subsystem: read every file -> `verification_findings/perfect_inventory[_chN].md`.

### 2. Evaluate

Read in-scope files + authoritative spec + project rules. Catalog: accidental complexity, incomplete migrations, over/under-engineering, naming lies. Write to `verification_findings/perfect_evaluation[_chN].md`.

### 3. Branch — user gate

- **Already elegant** -> Phase 2.
- **Sound approach, messy execution** -> Step 4, then Phase 2.
- **Mediocre approach** -> Step 5, then Phase 2.

Present assessment. Wait for approval.

### 4. Simplify

DELEGATE four agents, one per Evaluate catalog item (accidental complexity, incomplete migrations, over/under-engineering, naming lies). Each reads the in-scope files plus `verification_findings/perfect_evaluation[_chN].md` and writes `verification_findings/perfect_simplify_<lens>[_chN].md` (`<lens>` = `complexity`, `migrations`, `engineering`, `naming`): findings as `file :: symbol`, what is wrong, suggested change. Report only. YAML frontmatter required.

### 5. Scrap and rewrite

**5a** Design -> user gate.
**5b** DELEGATE build. Sonnet: scaffolding. Opus: judgment.
**5c** DELEGATE swap. Rename, update imports, delete old.
**5d** Same as Step 4 scoped to new code.
**5e** Prove equivalence.

## Phase 2: Grill Loop (max 5 rounds)

`/grill` all `/perfect` work product. Fix -> test -> repeat until clean or 5 rounds. **Do NOT commit in /4.** Grill fixes accumulate and ship in /5's single sprint-close commit. **Commit protocol reference** (for the /5 commit): `.claude/reference/commit-protocol.md` (global copy: `~/.claude/reference/commit-protocol.md`) — build the verifier input as that protocol's step 2 says (`git diff HEAD -- <files>` plus untracked new files), never `git diff --cached`, never pre-stage.

## Phase 3: Verification Squad (includes the fidelity check)

Invoke `/verify` on all `/perfect` work product. Follow the /verify skill procedure EXACTLY — all steps, all roles, every round the stop rule requires. Do not abbreviate or substitute.

There is no separate fidelity phase. Spec-to-code fidelity is the `fidelity` role inside every verify round: "We designed X, with intention Y, and UX outcome Z. Does the code actually do that as written?".

Key alignment points (duplicated here to prevent bypass):
- **R1 = ALL 6 roles** (mechanical, adversarial, completeness, dependency, cold_reader, fidelity) on every slice. No filtering. Partial run = INVALID.
- **Slices:** when the work product exceeds about 3,000 changed lines, split it into slices (a subsystem plus its spec sections, about 3,000 changed lines each) and run every role on every slice in R1.
- **DESIGN_SOURCES** for the fidelity role = the decision log, approved wording and UX/design docs, plus the governing spec sections.
- **Audit-pointer rule:** when any squad agent proposes a fix to a durable artifact (spec, extraction doc, fidelity/field-consumption audit, SC, CIP, CT cold-start), the fix MUST specify a symbolic address per `~/.claude/reference/audit-pointer-rules.md`, not a new line number. Two consecutive rounds flagging line-ref staleness in the same artifact = next fix strips line numbers from that artifact entirely.
- Write `manifest.json` before launching. Launch the whole round in ONE message.
- **The parent triages every finding** (REAL / FALSE POSITIVE / DESIGN QUESTION) by checking the cited code, spec and decisions itself, before any fix. Then fix ALL REAL findings above INFO (HIGH, MEDIUM, LOW), test first, before the next round. Only INFO is deferred.
- **Rounds and models:** R1-R2 Sonnet; R3-R5 Codex (the model set in manifest `codex_model`, reasoning high; Sonnet when Codex is unavailable); no Opus round.
- **Stop rule:** stop after R3 when R3 had no REAL MEDIUM/HIGH finding (its LOWs are fixed, no further round); otherwise R4, then R5, with the same check. If R5 produced any REAL MEDIUM/HIGH finding (its fix is unverified) → write `VERIFICATION_BLOCKED` + remaining issues to CT and present to the user.
- Re-run only the role-slice pairs with a REAL finding above INFO in the previous round. Fresh open-ended prompts, never "verify fix X."

### Audit artifacts (built from the last verify round)

After the verify loop ends, assemble the two durable audit files from the most recent fidelity output of every slice:
- `verification_findings/fidelity_audit[_chN].md`: every design item (X / Y / Z / code path / status) with the final status after fixes, plus the merged Hunt Coverage (H1-H7) of the last round; any item not `[OK]` must be a REAL finding that was fixed, or a recorded DESIGN QUESTION.
- `verification_findings/field_consumption_audit[_chN].md`: the merged field table. A shared field is `[C]` if any consumer reads it, `[T]` if only tests read it, `[D]` only if dead everywhere. `PASS (N/A)` when no data-model fields were in scope.

Each file's FIRST line is `VERDICT: PASS` only when every item is `[OK]` and no field is an unresolved `[D]`/`[T]` (a field reserved by an SC forward-schema entry is resolved; its SC id is cited in the Reader column) (`VERDICT: PASS (N/A)` for `field_consumption_audit` when no data-model fields were in scope); otherwise `VERDICT: FAIL`. Stamp both with the date and the final commit or diff base. Cite code with symbolic addresses (`file.ext :: Class::method`), never line numbers. The PARENT grep/Read-confirms every citation before writing it; an unconfirmable citation is left out and treated as a live finding.

## Phase 4: Prove Correctness — user gate

DELEGATE two agents. `behavioral-change-map` writes `verification_findings/perfect_behavior_map[_chN].md`: for each changed file, what the code did before and does now, in plain terms. `test-coverage-audit` writes `verification_findings/perfect_test_coverage[_chN].md`: for each behavior change, the test that covers it (`file :: test`) or `none`. Opus combines -> present plain English: what changed, what's tested, what's not.

### Verification Summary Table

Include a summary table of all verification rounds run during this `/4` session (Phase 2 grill + Phase 3 squad), and point to the two audit files from Phase 3. This gives the developer a quick audit trail confirming verification was thorough. Format:

```markdown
### Verification Rounds

| Round | Type | Agents | Result | Fixes applied |
|-------|------|--------|--------|---------------|
| Grill R1 | /grill | — | Clean | 0 |
| Squad R1 | /verify (Sonnet) | 6/6 (mech, adv, comp, dep, cold, fid) | 4 PASS, 2 WARN | 3 real (1 MEDIUM, 2 LOW), 2 false positives |
| Squad R2 | /verify (Sonnet; adv, fid) | 2/2 | 1 PASS, 1 WARN | 1 real LOW |
| Squad R3 | /verify (Codex; fid) | 1/1 | PASS | 0 — stop rule met |
```

- One row per round (grill rounds + squad rounds).
- **Agents** column: count launched / count expected. For squad rounds, list agent names in parentheses. For re-runs, list only the re-run agents.
- **Result** column: per-agent verdicts summarized (e.g., "4 PASS, 2 WARN").
- **Fixes applied** counts REAL findings by severity and the false positives the parent rejected.
- Table goes in the Phase 4 presentation to the user, after the behavioral proof and before announcing `/4` complete.

## Rules

1. Evaluate before acting. Never simplify what you'll scrap.
2. Sonnet runs analysis and reviews; the main session triages; a Sonnet fixer agent applies the fixes.
3. Finish migrations completely.
4. Tests earn their place. Delete bad tests.
5. Plain English proof, not code dump.
6. User gates: Step 3, Step 5a, Phase 4.
7. No scope creep.
8. Subsystem inventory in flat file, not memory.

After Phase 4 user gate: announce `/4` complete, ready for `/5` (`/finalize`).
