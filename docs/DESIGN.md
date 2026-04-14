# Design rationale

This document abridges a longer research report on how 2026-era coding
agents handle "side-effect awareness" — the problem of knowing what your
edit to a method has just done to the rest of the codebase. The full
report was originally written inside a private legal-tech project. The
relevant sections are reproduced below.

---

## TL;DR

Every commercial coding agent in 2026 advertises "codebase-wide
understanding," but the actual impact-analysis stack is thinner than the
marketing. Cursor Composer and Aider lean on static repo-maps (tree-sitter
+ PageRank) to pull related files into context — useful for discovery,
useless for enforcement. Devin, OpenHands CodeAct, and SWE-agent all rely
on the same underlying primitive: **run the test suite and loop until it
passes**. That only catches regressions you already have tests for. The
SWE-bench Verified scoring rule (any broken PASS_TO_PASS kills the
instance) is the clearest formalisation of "don't break what worked" that
the field has produced, and it is just `pytest` in a sandbox.

The missing primitive is deterministic **blast-radius discovery** — "here
is every caller of the symbol you just edited, and here is the test that
does or does not cover each caller." Classical tools solved this years ago:
LSP `textDocument/references`, SCIP indexes, CodeQL, semgrep, and the JVM
compiler itself. They are trivially wrappable in shell. The reason agents
rarely use them is that **no layer in the agent loop forces the agent to
run them** — current practice is "ask nicely in the system prompt." Claude
Code now has the only mechanism that can force discipline without relying
on model goodwill: **`PostToolUse` and `Stop` hooks that return
`{"decision":"block"}`**.

Recommendation: ship a `Stop`-event hook that runs a compile check plus a
grep-based callers-of-touched-symbols report, appends the report to
`.claude/blast-radius-logs/<session>.md`, and blocks the Stop event until
the report is acknowledged in the turn. A `/check-blast-radius` skill is
the polite version; the hook is the enforced version. **Ship the hook.**

---

## Survey of 2026 agent frameworks

| System | Impact-analysis technique | Evidence | Cost | Failure mode |
|---|---|---|---|---|
| **Cursor Composer** | Codebase-wide semantic search + rename/refactor tool that "updates all references and imports." Inline linter after edits, but per-file only. | Composer blog, Cursor 2.0 post. No published benchmark of cross-file refactor correctness. | Up to 25 tool calls per turn. | Linter is per-file; if file A's edit breaks file B, Composer does not notice until the next prompt. |
| **Aider** | `repo-map`: tree-sitter AST extraction → directed graph of file-level references → NetworkX PageRank → top-N files inserted in context. | Documented in aider.chat/docs/repomap.html. Proven for context packing; not an impact-check. | Cheap (indexing is local). | Discovery only. Aider never asserts "all callers still compile." |
| **Devin 2.2** | Test-debug-fix loop. Computer-use to drive the CI/CD. "Self-verify and auto-fix" means: if PR review flags something, re-open the agent. | Cognition blog, X announcement. No independent reproduction of the self-verify claim. | Expensive — each fix iteration is a full agent spin-up. | Depends on tests existing. Silent if coverage gap hides the regression. |
| **GitHub Copilot Workspace** | Spec → plan → edit → test loop. Uses GitHub Actions as oracle. | GitHub announcements; no public impact-analysis benchmark. | Latency dominated by CI runs. | Same coverage-gap problem. |
| **Sweep AI** | AST-space planning instead of file-space planning; generates a "blast-radius report" of files/tests/services likely to break before commit (per Sweep's own blog). | Sweep GH repo + blog post on AI code planning. No external validation. | Heavier indexing pass per repo. | Report is advisory, not enforcing. |
| **OpenHands CodeAct 2.1** | "Reproduce-the-bug script → edit → rerun reproducer" discipline. Python-centric. | openhands.dev blog, research paper. SWE-bench Verified top-10. | Moderate. | The reproducer only tests the one reported bug. No enumeration of other callers. |
| **SWE-agent / SWE-bench Verified** | Dual-test oracle: FAIL_TO_PASS tests must flip, PASS_TO_PASS tests must stay green. A single broken PASS_TO_PASS → score 0. | aclanthology.org/2025.acl-long.189, epoch.ai benchmark. This is the SOTA formalisation. | One full test-suite run per candidate patch. | If the test suite is a coverage swiss cheese, the oracle is a swiss cheese. |
| **AutoGPT / BabyAGI** | None. Task queue with no code-grounding layer. | Historical. | — | Reference example of "no impact analysis at all". |
| **CrewAI / LangGraph** | Multi-agent review pattern: reviewer agent reads diff and opines. Non-deterministic. | Framework docs. | Doubles token budget. | Reviewer hallucinates approval. No ground-truth oracle. |

**Academic 2024–2026 line:** mutation-guided LLM test generation (Meta
ACH, LLMorpheus, testdouble.com "keep your coding agent on task with
mutation testing") is the one direction with a real signal. A surviving
mutant is a deterministic "this line has no test" flag — exactly what a
coverage gap needs. Not yet packaged for agent pipelines.

---

## Claude Code specifics

Verified against https://code.claude.com/docs/en/hooks and
https://code.claude.com/docs/en/skills (fetched 2026-04-14).

**Hook events that matter here:**

- `PreToolUse` — fires before a tool executes. Returns
  `permissionDecision: allow|deny|ask|defer`. Can rewrite `tool_input`.
  Exit 2 or `{"decision":"block"}` denies the call and surfaces stderr to
  Claude. This is where you gate a `Write` to a sensitive file.
- `PostToolUse` — fires after success. Cannot unwind the edit, but
  `{"decision":"block","reason":"..."}` halts Claude and injects the reason
  as a new user message. This is where "you just edited a repository, here
  is the blast-radius report" lives.
- `Stop` — fires when the agent wants to end the turn.
  `{"decision":"block","reason":"..."}` or exit 2 forces the agent to keep
  working. The `stop_hook_active` flag in payload prevents infinite loops.
  **This is the enforcement point.** Known bug: plugin-installed Stop hooks
  sometimes fail to continue on exit 2
  ([anthropics/claude-code#10412](https://github.com/anthropics/claude-code/issues/10412));
  use `~/.claude/hooks/` direct install to avoid it.
- `SubagentStop` / `TaskCompleted` — fire when a spawned sub-agent ends.
  Useful for wrapping impact analysis around Task-tool-spawned workers.

**Skills model:**

- Skills are `SKILL.md` files in `~/.claude/skills/<name>/` (personal) or
  `.claude/skills/<name>/` (project). YAML frontmatter + markdown body.
  Slash-invoked (`/check-blast-radius`) or auto-loaded via `description`
  matching.
- Skills can run `` !`<shell>` `` at render time, so the SKILL.md can
  pre-populate itself with live `git diff` output before Claude reads it.
- **Skills cannot force themselves to run.** Only hooks can block the main
  loop. Skills are aspirational; hooks are mechanical.

---

## Ship a hook, not a skill

The bug that motivated this work happened because a fixer agent declared
done with three unconverted call sites still live. A skill the agent
*could* invoke does not help — the agent did not feel the need to. A
`Stop` hook **must** run. Discipline is the real problem. Mechanism beats
ritual.

The `/check-blast-radius` skill exists in this repo as the polite,
on-demand counterpart — useful during exploration ("what would break if I
change this method?"), useless for enforcement. The hook is the thing that
actually matters. If you install only one of the two, install the hook.

---

*Originally researched in the oblique-lawyer project on 2026-04-14; see
the source report for full citations and the complete classical-tools
survey.*
