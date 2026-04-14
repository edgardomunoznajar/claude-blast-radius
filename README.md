# claude-blast-radius

**Deterministic blast-radius enforcement for Claude Code.**

A ~500-line shell hook that runs on every `PostToolUse(Edit|Write)` and `Stop`
event in Claude Code, extracts the public symbols your agent just touched,
enumerates every caller of each symbol, cross-references them against your
test suite and your JaCoCo coverage report, and blocks the end of the turn
if uncovered callers exist — unless you explicitly opt out with
`[no-blast-check]` in the closing message.

No language servers. No SCIP index. No plugin. Just `git diff`, `grep`,
`python3` for XML, and a `jq` one-liner to emit `{"decision":"block"}`.

---

## The 30-second pitch

Two weeks ago, a fixer agent was asked to repair a broken jurisdiction search
in a Java Spring Boot service. The fix required swapping one repository method
for another. The agent:

1. Read the old method's JavaDoc, which literally said *"returns 0 rows in
   practice — use the new method"*.
2. Patched exactly one call site.
3. Left three other callers pointing at the broken method.
4. Declared the turn done.

CI passed. The integration test suite had zero coverage of the jurisdiction
parameter — the very thing the fix was about — so the broken code shipped.
Six hours later a **second** agent session hit the same trap: opened the
file, saw the JavaDoc, ignored it, re-used the broken method. The bug was
only discovered when a real user clicked the jurisdiction selector and got
empty results.

The comment was a promise. The trap was a tax. The real fix was a one-line
method-name swap in three places. **The harder fix was ensuring no future
agent could ever close a turn with that class of drift again.**

This hook is that harder fix. On the Stop event, it would have printed:

```
| Symbol                                | Callers | Test refs | Status     |
| findNearestByEmbeddingAndJurisdiction | 3       | 0         | UNCOVERED  |
```

...and blocked the Stop. The agent would have been forced to either convert
the callers, write the missing test, or explicitly acknowledge the divergence
with `[no-blast-check]` — a visible, audited opt-out, not a silent miss.

Comments are promises. Traps are taxes. Don't write the comment — remove the
trap. And until you do, have the hook watch your back.

---

## What it does

- **PostToolUse symbol discovery** — after every `Edit`, `Write`, or
  `NotebookEdit`, the hook walks `git diff HEAD` for touched source files
  (`.java`, `.kt`, `.py`, `.ts`, `.tsx`, `.js`, `.jsx`), extracts newly
  added public symbols, and greps the repo for their callers. Runs in under
  2 seconds and never blocks a mid-turn edit. Advisory-only.
- **Stop-mode compile check** — on Stop, the hook also runs
  `./gradlew :app:compileJava`, `uv run python -m compileall`, or
  `tsc --noEmit` depending on what was touched. If the compile fails,
  it blocks the Stop with `exit 2` and a `{"decision":"block"}` payload.
- **JaCoCo coverage cross-reference** — if `app/build/reports/jacoco/test/
  jacocoTestReport.xml` exists (or `JACOCO_XML_OVERRIDE` points elsewhere),
  each touched symbol's per-method line coverage is read straight out of the
  XML. JaCoCo is authoritative when present; grep-based test-path heuristics
  are the fallback. Stale reports (>1h old) are flagged but still used.
- **`[no-blast-check]` opt-out** — the hook scans the last assistant message
  in the turn's transcript for the literal marker `[no-blast-check]`. If
  present, the Stop block is released with an audit-log entry. Explicit,
  visible, revocable — not a silent bypass. A parallel `[blast-compile]`
  marker forces the compile check to run mid-turn instead of waiting for
  Stop.

---

## Install

Requires: `bash`, `git`, `grep`, `jq`, `python3`. All standard on Linux
and macOS. No compilation, no package manager, no runtime.

```bash
git clone https://github.com/<user>/claude-blast-radius ~/.claude-blast-radius
cd ~/.claude-blast-radius
./install.sh
```

The installer:

1. Validates that `jq` and `python3` are on your `PATH`.
2. Creates `~/.claude/hooks/` and `~/.claude/skills/` if missing.
3. Symlinks `hooks/blast-radius-check.sh` and `skills/check-blast-radius/`
   into `~/.claude/`. Because they are symlinks, a `git pull` inside
   `~/.claude-blast-radius` is enough to update every project.
4. Merges the `PostToolUse` and `Stop` hook entries into
   `~/.claude/settings.json` using `jq`. Existing hooks (RTK Bash
   rewrites, honcho plugins, anything else you have) are left untouched.
   Re-running the installer is idempotent — existing blast-radius entries
   are dropped and re-added rather than duplicated.
5. Refuses to clobber a malformed `settings.json`.

Restart Claude Code to pick up the hook.

### Custom install location

If your Claude config lives somewhere other than `~/.claude` (a dotfiles
worktree, a per-machine config, whatever), set `CLAUDE_HOME`:

```bash
CLAUDE_HOME=/path/to/claude-config ./install.sh
```

## Uninstall

```bash
cd ~/.claude-blast-radius
./uninstall.sh
```

Symmetric: removes the symlinks and strips the blast-radius entries from
`settings.json`, leaving every other key intact.

---

## Configure

Every environment variable the script honours:

| Variable | Default | What it does |
|---|---|---|
| `CLAUDE_PROJECT_DIR` | *(set by Claude Code)* | Project root the hook runs against. When unset the hook exits 0 unless mode is `manual` or `query`. |
| `CLAUDE_SESSION_ID` | `$(date +%Y%m%d-%H%M%S)` | Filename stem for the per-session report at `.claude/blast-radius-logs/<session>.md`. Claude Code sets this automatically. |
| `JACOCO_XML_OVERRIDE` | `$PROJECT/app/build/reports/jacoco/test/jacocoTestReport.xml` | Where to read JaCoCo coverage from. Point this at your CI artifact path if your build output lives elsewhere. |
| `CLAUDE_HOME` | `$HOME/.claude` | Target Claude config directory for `install.sh` / `uninstall.sh`. |

There's no config file. The hook is a single shell script and every tunable
lives in the environment.

---

## Compatibility

- **Claude Code v1+** (the `hooks.json` spec, `PostToolUse` / `Stop` events,
  `stop_hook_active` payload field).
- **Linux + macOS**. Windows is untested — the `grep -rn` and `stat -c %Y`
  calls assume a GNU userland.
- **Known gotcha**: plugin-installed Stop hooks have a bug
  ([anthropics/claude-code#10412](https://github.com/anthropics/claude-code/issues/10412))
  where `exit 2` fails to propagate back to the agent loop. This repo
  deliberately installs into `~/.claude/hooks/` directly rather than as a
  plugin to sidestep the bug. **Do not move the script into a plugin
  directory.**

---

## How it works

```
Edit/Write ──▶ PostToolUse hook
                    │
                    ▼
               git diff HEAD  ──▶ touched .java/.py/.ts files
                    │
                    ▼
               extract_symbols  ──▶ public methods / def / class / export
                    │
                    ▼
               grep -rn for callers (exclude definition file + build dirs)
                    │
                    ▼
               split into (non-test, test-ref) buckets
                    │
                    ▼
               JaCoCo XML lookup (if available)
                    │
                    ▼
               append report to .claude/blast-radius-logs/<session>.md
                    │
                    ▼
               exit 0 (never blocks on postedit)

Stop ──────▶ Stop hook
                    │
                    ▼
               (same pipeline as above) + compile check
                    │
                    ▼
               if UNCOVERED > 0 and no [no-blast-check]:
                    echo '{"decision":"block","reason":"..."}'
                    exit 2
               else if compile == FAILED:
                    echo '{"decision":"block","reason":"..."}'
                    exit 2
               else:
                    exit 0
```

Every report is appended to `.claude/blast-radius-logs/<session-id>.md`
inside the current project, with a timestamped table of symbols, callers,
test refs, JaCoCo coverage, and final status. `.claude/blast-radius-logs/`
is auto-added to `.claude/.gitignore` on first run.

---

## Limitations

Be honest with yourself about what this hook does and does not catch.

- **Grep is a false-positive machine.** The caller-discovery step is
  `grep -w <symbol>`, so a method named `save` will match every `save()` in
  the codebase, including unrelated classes. In practice the noise is
  tolerable because JaCoCo narrows the signal for Java, but the fallback
  grep path on Python and TypeScript is dumber. This is the BLAST-2 roadmap
  item most worth fixing.
- **Symbol extraction is regex-based.** Multi-line method signatures, Kotlin
  lambdas, Python decorators, and TypeScript overloaded declarations can all
  miss. The script is deliberately fail-open: if the regex misses a symbol
  that symbol is silently skipped rather than crashing the Stop hook.
- **JaCoCo only.** Python `coverage.xml`, TypeScript `nyc`/`c8`, Go profiles,
  and Rust `cargo-tarpaulin` are all on the roadmap but none are wired in
  yet. Without JaCoCo the script falls back to the grep-path heuristic,
  which classifies every caller in `src/test/` as "test ref" and everything
  else as "non-test caller" — useful but not authoritative.
- **No dataflow.** A caller that passes the changed symbol's result through
  three layers of indirection before the behaviour actually matters will
  still show up in the report, and you still have to judge whether the
  change affects it. This is not CodeQL.
- **Compile check is monorepo-shaped.** The `run_compile` function
  hardcodes the assumption that Java lives under `app/`, Python under
  `data-service/src/`, and TypeScript under `frontend-us/src/`. Patch
  `run_compile` for your repo layout or set your own compile entry point.
- **`[no-blast-check]` is an honour system.** The hook can only read what
  the agent writes. A sufficiently determined agent can always add the
  marker to bypass the block — but the marker is visible in the transcript,
  so you get to audit every bypass after the fact.
- **Stop-mode compile is slow.** The Java compile path adds ~30-60 seconds
  of wall-clock time to every Stop event in a project that has any `app/
  *.java` changes. If that hurts, override with `[no-blast-check]` liberally
  for docs-only or config-only turns, or restrict the `Stop` matcher to a
  sub-tree where you want the check.

---

## Roadmap

- **Python coverage.xml parsing** (`coverage.py` / `pytest-cov`). Mirror the
  existing JaCoCo code path for Python symbols.
- **TypeScript coverage** via `c8` or `nyc` JSON output.
- **SCIP-based caller discovery** as a drop-in replacement for
  `grep -w`. Index once per project, cached invalidation on `git HEAD`
  change. Eliminates the grep-noise class of false positives.
- **Multi-language compile dispatch** — stop hardcoding `app/`, `data-service/`,
  `frontend-us/`. Read a `.blast-radius.toml` per project.
- **Mutation-testing signal backfill** — a surviving mutant is a
  deterministic "this line has no test" flag. Feed PIT / mutmut / Stryker
  output into the UNCOVERED bucket.

Roadmap tickets are tracked in this repo's issues once it's pushed to a
remote.

---

## License

MIT. See [LICENSE](LICENSE). This is a 500-line shell script — there's no
reason to be precious about it. Fork it, rewrite it, embed it in your own
dotfiles. If you find a bug that bites you, file an issue.
