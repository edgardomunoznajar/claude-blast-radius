---
name: check-blast-radius
description: Report the blast radius of recent source edits. Lists touched public symbols, their callers, and coverage status. Call this before closing a turn where you edited Java/Python/TS code and aren't sure every caller is still consistent with your change. Also useful during exploration ("before I edit findNearestByEmbedding, what would break?").
disable-model-invocation: false
---

# /check-blast-radius

Deterministic "who calls this?" report for source code you're about to change, or just changed. Wraps the user-level `~/.claude/hooks/blast-radius-check.sh` hook (BLAST-1) in its on-demand modes:

- **No argument**: runs `manual` mode over the current git diff. Reports every public symbol touched in unstaged / staged / HEAD changes, plus each symbol's callers and coverage status.
- **With a symbol argument** (`/check-blast-radius findNearestByEmbedding`): runs `query` mode against the named symbol regardless of git state. Useful for pre-edit reconnaissance.

Use this skill when:

1. You just finished editing a method / function / exported symbol and want a mechanical list of everything you might have just broken.
2. You're about to edit something and want the caller map in front of you before you touch a line.
3. A reviewer or prior agent pointed at a symbol and asked "are all the callers still consistent?"

## Live report

!`if [ -n "$ARGUMENTS" ]; then CLAUDE_PROJECT_DIR=${CLAUDE_PROJECT_DIR:-$PWD} CLAUDE_SESSION_ID=${CLAUDE_SESSION_ID:-interactive} ~/.claude/hooks/blast-radius-check.sh query "$ARGUMENTS" 2>&1; else CLAUDE_PROJECT_DIR=${CLAUDE_PROJECT_DIR:-$PWD} CLAUDE_SESSION_ID=${CLAUDE_SESSION_ID:-interactive} ~/.claude/hooks/blast-radius-check.sh manual 2>&1; fi`

## How to act on the report

- **UNCOVERED** rows: at least one non-test caller exists and there are zero test references. Either add a test that pins the new behaviour at the caller, convert the caller to match the new semantics, or write a one-sentence justification for why the caller is expected to diverge. Do not close the turn with UNCOVERED rows unresolved.
- **Partial** (non-test callers > 0, test refs > 0): decide whether the uncovered non-test lines are paths your change actually affects. If yes, treat like UNCOVERED. If no, note it and move on.
- **covered**: safe to ship — at least one test exercises a caller of the symbol.
- **isolated**: no callers found anywhere. Either the symbol is dead code (consider deleting), a freshly-added entry point (fine), or your change broke the definition regex and the skill missed it (re-inspect manually).
- **test-only**: only tests reference the symbol. Usually means it's a test helper — fine.

## Extending

- Report bugs or add language support: edit `~/.claude/hooks/blast-radius-check.sh`. The script is project-agnostic and lives at user scope, so changes flow to every project automatically.
- Design rationale: `docs/research/agent-side-effect-awareness-2026-04-14.md` inside the oblique-lawyer repo.
- Related upgrades: BLAST-2 adds a compile check to the hook; BLAST-3 flips `stop` mode to blocking when UNCOVERED callers exist without a `[no-blast-check]` escape hatch in the closing message.
