#!/usr/bin/env bash
# Tests for blast-radius-check.sh: which coverage source decides each row, and
# which rows block Stop.
#
# What these can fail on:
#   - a coverage.py report that says a symbol ran is ignored (the row falls back
#     to the name grep and reads UNCOVERED)
#   - a function's `def` line, which runs at import, is counted as coverage
#   - a report older than the source is trusted
#   - a FastAPI route handler tested through its URL reads UNCOVERED
#   - a heuristic-only UNCOVERED row blocks without the opt-in, or fails to
#     block with it
#   - a Java symbol with a JaCoCo report gets a different verdict or exit code
#     from the old hook ($OLD_HOOK)
#
# Usage: HOOK=<hook under test> OLD_HOOK=<pre-change hook> bash test_blast_radius.sh
set -uo pipefail
HOOK="${HOOK:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/blast-radius-check.sh}"
OLD_HOOK="${OLD_HOOK:-/home/edgardo/.claude/hooks/blast-radius-check.sh.bak-2026-09-23-pycov}"
SCRATCH_ROOT="${SCRATCH_ROOT:-/tmp/claude-1000/-mnt-bigdata-home-edgardo-projectsd-narrative-studio/7a4d0516-84f1-4bca-833e-755ce920eafa/scratchpad}"
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  FAIL %s -- %s\n' "$1" "$2"; fail=$((fail+1)); }

mkdir -p "$SCRATCH_ROOT"
tmp="$(mktemp -d "$SCRATCH_ROOT/blast-test.XXXXXX")"; trap 'rm -rf "$tmp"' EXIT
unset JACOCO_XML_OVERRIDE PY_COVERAGE_REPORT_OVERRIDE BLAST_BLOCK_ON_HEURISTIC

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------
# pkg/mod.py, with fixed line numbers the coverage fixtures refer to:
#   4-7   helper      (body lines 6-7; line 5 is a docstring)
#   10-11 unused_fn   (body line 11)
#   14-16 api_thing   (route /api/things/{thing_id}; body line 16)
PY_SRC='router = object()


def helper(x):
    """doc"""
    y = x + 1
    return y


def unused_fn(x):
    return x * 2


@router.get("/api/things/{thing_id}")
def api_thing(thing_id: str) -> dict:
    return {"id": thing_id}
'

new_py_repo() { # new_py_repo <name> -> echoes repo path
  local r="$tmp/$1"; mkdir -p "$r/pkg" "$r/tests"
  ( cd "$r" && git init -q . && git config user.email t@t && git config user.name t
    printf '%s' "$PY_SRC" > pkg/mod.py
    # non-test callers of every symbol
    printf 'from pkg.mod import helper, unused_fn, api_thing\nhelper(1)\nunused_fn(2)\nROUTES = [api_thing]\n' > app.py
    git add -A && git commit -qm init )
  mkdir -p "$r/.claude/blast-radius-logs"
  echo "$r"
}

# coverage.py JSON: def lines 4, 10, 15 and decorator 14 ran at import.
# helper's body ran; unused_fn's and api_thing's bodies did not.
write_cov_json() { # write_cov_json <repo>
  cat > "$1/coverage.json" <<'J'
{"meta": {"format": 3, "version": "7.6.0"},
 "files": {"pkg/mod.py": {"executed_lines": [1, 4, 6, 7, 10, 14, 15],
                          "missing_lines": [11, 16]}}}
J
}

write_cov_xml() { # write_cov_xml <repo> ; Cobertura, same facts as the JSON
  cat > "$1/coverage.xml" <<X
<?xml version="1.0" ?>
<coverage version="7.6.0">
  <sources><source>$1</source></sources>
  <packages><package name="pkg"><classes>
    <class name="mod.py" filename="pkg/mod.py"><lines>
      <line number="1" hits="1"/><line number="4" hits="1"/>
      <line number="6" hits="1"/><line number="7" hits="1"/>
      <line number="10" hits="1"/><line number="11" hits="0"/>
      <line number="14" hits="1"/><line number="15" hits="1"/>
      <line number="16" hits="0"/>
    </lines></class>
  </classes></package></packages>
</coverage>
X
}

# run_stop <repo> <session> [hook] -> echoes exit code; log at $repo/.claude/blast-radius-logs/<session>.md
run_stop() {
  local repo="$1" sess="$2" hook="${3:-$HOOK}"
  ( cd "$repo" && git ls-files '*.py' '*.java' | grep -vE '(^|/)(tests?/|test_)|app\.py|Bar\.java' \
      > .claude/blast-radius-logs/edits-pending.txt )
  printf '{"stop_hook_active":false}' \
    | CLAUDE_PROJECT_DIR="$repo" CLAUDE_SESSION_ID="$sess" bash "$hook" stop 2>"$tmp/err.$sess" >/dev/null
  echo $?
}

# col <log> <symbol> <column header> -> the cell of that column in the symbol's row
col() {
  awk -F'|' -v sym="\`$2\`" -v want="$3" '
    /^\| Symbol \|/ { for (i = 1; i <= NF; i++) { h = $i; gsub(/^ +| +$/, "", h); if (h == want) c = i } }
    c && index($0, "| " sym " |") == 1 { v = $c; gsub(/^ +| +$/, "", v); print v; exit }
  ' "$1"
}
logof() { echo "$1/.claude/blast-radius-logs/$2.md"; }

# ---------------------------------------------------------------------------
echo "Python, coverage.py JSON"
r="$(new_py_repo pyjson)"
touch -d '-60 seconds' "$r/pkg/mod.py"; write_cov_json "$r"
rc="$(run_stop "$r" s1)"; L="$(logof "$r" s1)"
[ "$(col "$L" helper Source)" = "coverage.py" ] \
  && ok "executed symbol: source is coverage.py" || no "executed symbol source" "got '$(col "$L" helper Source)'"
[ "$(col "$L" helper Status)" = "covered" ] \
  && ok "executed symbol with no test ref by name reads covered" || no "executed -> covered" "got '$(col "$L" helper Status)'"
[ "$(col "$L" unused_fn Status)" = "UNCOVERED" ] && [ "$(col "$L" unused_fn Source)" = "coverage.py" ] \
  && ok "def line ran at import, body did not: UNCOVERED from coverage.py" \
  || no "unexecuted -> UNCOVERED" "got '$(col "$L" unused_fn Status)' / '$(col "$L" unused_fn Source)'"
[ "$rc" = "2" ] && ok "a coverage.py UNCOVERED row blocks Stop (exit 2)" || no "coverage.py UNCOVERED blocks" "got exit $rc"
grep -q 'BLAST_BLOCK_ON_HEURISTIC' "$L" && ok "report header names BLAST_BLOCK_ON_HEURISTIC" \
                                        || no "header names the opt-in" "not in log"

echo "Python, Cobertura XML"
r="$(new_py_repo pyxml)"
touch -d '-60 seconds' "$r/pkg/mod.py"; write_cov_xml "$r"
rc="$(run_stop "$r" s2)"; L="$(logof "$r" s2)"
[ "$(col "$L" helper Status)" = "covered" ] && [ "$(col "$L" helper Source)" = "coverage.py" ] \
  && ok "Cobertura: executed symbol reads covered from coverage.py" \
  || no "Cobertura executed" "got '$(col "$L" helper Status)' / '$(col "$L" helper Source)'"
[ "$(col "$L" unused_fn Status)" = "UNCOVERED" ] && [ "$rc" = "2" ] \
  && ok "Cobertura: unexecuted symbol blocks" || no "Cobertura unexecuted blocks" "status '$(col "$L" unused_fn Status)' exit $rc"

echo "Python, override variable"
r="$(new_py_repo pyover)"; mkdir -p "$tmp/elsewhere"
touch -d '-60 seconds' "$r/pkg/mod.py"; write_cov_json "$tmp/elsewhere"
rc="$(PY_COVERAGE_REPORT_OVERRIDE="$tmp/elsewhere/coverage.json" run_stop "$r" s3)"; L="$(logof "$r" s3)"
[ "$(col "$L" helper Source)" = "coverage.py" ] && [ "$(col "$L" helper Status)" = "covered" ] \
  && ok "PY_COVERAGE_REPORT_OVERRIDE points at a report outside the repo" \
  || no "override" "got '$(col "$L" helper Source)' / '$(col "$L" helper Status)'"

echo "Python, stale report"
r="$(new_py_repo pystale)"
write_cov_json "$r"; touch -d '-120 seconds' "$r/coverage.json"; touch "$r/pkg/mod.py"
rc="$(run_stop "$r" s4)"; L="$(logof "$r" s4)"
[ "$(col "$L" helper Source)" = "stale" ] \
  && ok "report older than the source: source is stale" || no "stale source" "got '$(col "$L" helper Source)'"
[ "$(col "$L" helper Status)" != "covered" ] \
  && ok "stale report is not counted as coverage" || no "stale not counted" "helper read covered"
[ "$rc" = "0" ] && ok "stale report does not block by default" || no "stale does not block" "exit $rc"

echo "Python, route handler, no report"
r="$(new_py_repo pyroute)"
printf 'def test_thing(client):\n    tid = "x1"\n    assert client.get(f"/api/things/{tid}").status_code == 200\n' > "$r/tests/test_api.py"
rc="$(run_stop "$r" s5)"; L="$(logof "$r" s5)"
[ "$(col "$L" api_thing Status)" != "UNCOVERED" ] && [ -n "$(col "$L" api_thing Status)" ] \
  && ok "route handler whose path a test calls is not UNCOVERED (got '$(col "$L" api_thing Status)')" \
  || no "route path counted" "got '$(col "$L" api_thing Status)'"
[ "$(col "$L" api_thing Source)" = "heuristic" ] \
  && ok "route row names heuristic as its source" || no "route source" "got '$(col "$L" api_thing Source)'"

echo "Python, no report, no reference: heuristic"
r="$(new_py_repo pyheur)"
rc="$(run_stop "$r" s6)"; L="$(logof "$r" s6)"
[ "$(col "$L" helper Status)" = "UNCOVERED" ] && [ "$(col "$L" helper Source)" = "heuristic" ] \
  && ok "no report, no test ref: UNCOVERED by heuristic" \
  || no "heuristic UNCOVERED" "got '$(col "$L" helper Status)' / '$(col "$L" helper Source)'"
[ "$rc" = "0" ] && ok "heuristic UNCOVERED warns and does not block by default" || no "heuristic default" "got exit $rc"
grep -qi 'warn' "$tmp/err.s6" && ok "the warning is printed on stderr" || no "warning printed" "$(cat "$tmp/err.s6")"
rc="$(BLAST_BLOCK_ON_HEURISTIC=1 run_stop "$r" s7)"
[ "$rc" = "2" ] && ok "BLAST_BLOCK_ON_HEURISTIC=1 makes it block" || no "opt-in blocks" "got exit $rc"

echo "Java, JaCoCo: same verdict as the old hook"
new_java_repo() {
  local r="$tmp/$1"; mkdir -p "$r/src"
  ( cd "$r" && git init -q . && git config user.email t@t && git config user.name t
    printf 'public class Foo {\n    public int coveredM() { return 1; }\n    public int uncoveredM() { return 2; }\n    public int absentM() { return 3; }\n}\n' > src/Foo.java
    printf 'class Bar { void go(Foo f) { f.coveredM(); f.uncoveredM(); f.absentM(); } }\n' > src/Bar.java
    git add -A && git commit -qm init )
  mkdir -p "$r/.claude/blast-radius-logs"
  cat > "$r/jacoco.xml" <<'X'
<?xml version="1.0" encoding="UTF-8"?>
<report name="t"><package name="p"><class name="p/Foo">
  <method name="coveredM" desc="()I" line="2"><counter type="LINE" missed="0" covered="1"/></method>
  <method name="uncoveredM" desc="()I" line="3"><counter type="LINE" missed="1" covered="0"/></method>
</class></package></report>
X
  echo "$r"
}
ro="$(new_java_repo jold)"; rn="$(new_java_repo jnew)"
rc_old="$(JACOCO_XML_OVERRIDE="$ro/jacoco.xml" run_stop "$ro" j1 "$OLD_HOOK")"
rc_new="$(JACOCO_XML_OVERRIDE="$rn/jacoco.xml" run_stop "$rn" j2)"
Lo="$(logof "$ro" j1)"; Ln="$(logof "$rn" j2)"
for s in coveredM uncoveredM absentM; do
  a="$(col "$Lo" "$s" Status)"; b="$(col "$Ln" "$s" Status)"
  [ -n "$a" ] && [ "$a" = "$b" ] && ok "$s: old '$a' = new '$b'" || no "$s verdict" "old '$a' new '$b'"
done
[ "$rc_old" = "$rc_new" ] && ok "exit code identical ($rc_old)" || no "java exit code" "old $rc_old new $rc_new"
[ "$(col "$Ln" uncoveredM Source)" = "jacoco" ] && ok "Java row names jacoco as its source" \
                                                || no "java source" "got '$(col "$Ln" uncoveredM Source)'"

echo "Java, no JaCoCo report: heuristic now warns"
r="$(new_java_repo jnone)"; rm -f "$r/jacoco.xml"
rc="$(run_stop "$r" j3)"; L="$(logof "$r" j3)"
[ "$(col "$L" uncoveredM Source)" = "heuristic" ] && [ "$rc" = "0" ] \
  && ok "Java without a report: heuristic, exit 0" || no "java heuristic" "source '$(col "$L" uncoveredM Source)' exit $rc"

echo "Edit marker: one per session"
# post <repo> <log-name> <payload-session-id or ""> <file>  -- a postedit as Claude Code sends it
post() {
  local repo="$1" log="$2" sid="$3" f="$4" p
  if [ -n "$sid" ]; then p="{\"session_id\":\"$sid\",\"tool_input\":{\"file_path\":\"$f\"}}"
  else p="{\"tool_input\":{\"file_path\":\"$f\"}}"; fi
  printf '%s' "$p" | CLAUDE_PROJECT_DIR="$repo" CLAUDE_SESSION_ID="$log" bash "$HOOK" postedit >/dev/null 2>&1
}
# stop <repo> <log-name> <payload-session-id or ""> -> exit code; stderr in $tmp/err.<log-name>
stop() {
  local repo="$1" log="$2" sid="$3" p
  if [ -n "$sid" ]; then p="{\"session_id\":\"$sid\",\"stop_hook_active\":false}"
  else p='{"stop_hook_active":false}'; fi
  printf '%s' "$p" | CLAUDE_PROJECT_DIR="$repo" CLAUDE_SESSION_ID="$log" bash "$HOOK" stop \
    2>"$tmp/err.$log" >/dev/null
  echo $?
}

# No report: A's uncovered symbol is a heuristic warning, so B's stop passes
# and clears whatever marker it reads.
r="$(new_py_repo sess2)"; D="$r/.claude/blast-radius-logs"
post "$r" mA1 "sess-A" "$r/pkg/mod.py"
post "$r" mB1 "sess-B" "$r/README.md"
rc="$(stop "$r" mB2 "sess-B")"
[ "$rc" = "0" ] && ok "session B, which edited no source, stops with exit 0" || no "B clean stop" "exit $rc"
rc="$(stop "$r" mA2 "sess-A")"
[ "$(col "$(logof "$r" mA2)" helper Status)" = "UNCOVERED" ] \
  && ok "session A's stop still reports A's symbol after B's clean stop" \
  || no "A's pending edit survives B's stop" "A's stop exit $rc, row '$(col "$(logof "$r" mA2)" helper Status)'"
grep -q 'WARNING (not blocking)' "$tmp/err.mA2" && ok "session A's stop prints A's warning" \
                                             || no "A's warning" "stderr: $(cat "$tmp/err.mA2")"
ls "$D"/edits-pending-*sess-A* >/dev/null 2>&1 \
  && no "A's marker is removed on A's passing stop" "$(ls "$D")" \
  || ok "A's marker is removed on A's passing stop"
ls "$D"/edits-pending-*sess-B* >/dev/null 2>&1 \
  && no "B's marker is removed on B's passing stop" "$(ls "$D")" \
  || ok "B's marker is removed on B's passing stop"

# With a fresh report A's symbol blocks; B, which touched none of it, must not be blocked by it.
r="$(new_py_repo sess2cov)"
touch -d '-60 seconds' "$r/pkg/mod.py"; write_cov_json "$r"
post "$r" nA1 "sess-A" "$r/pkg/mod.py"
rc="$(stop "$r" nB1 "sess-B")"
[ "$rc" = "0" ] && ok "session B is not blocked by session A's uncovered edit" || no "B not blocked by A" "exit $rc"
rc="$(stop "$r" nA2 "sess-A")"
[ "$rc" = "2" ] && [ "$(col "$(logof "$r" nA2)" unused_fn Status)" = "UNCOVERED" ] \
  && ok "session A's stop blocks on A's coverage.py UNCOVERED row" \
  || no "A blocks" "exit $rc, row '$(col "$(logof "$r" nA2)" unused_fn Status)'"

# A hostile session_id cannot name a file outside the log directory.
r="$(new_py_repo sesspath)"
post "$r" pA1 "../../../x/y" "$r/pkg/mod.py"
[ ! -e "$r/x" ] && [ ! -e "$tmp/x" ] && ls "$r/.claude/blast-radius-logs"/edits-pending-* >/dev/null 2>&1 \
  && ok "a session_id with path characters stays inside the log directory" \
  || no "session_id sanitised" "$(ls -R "$r" | head -20)"

# Fallback: no session_id in the payload uses the one shared file, as before.
r="$(new_py_repo sessnone)"; D="$r/.claude/blast-radius-logs"
post "$r" fA1 "" "$r/pkg/mod.py"
grep -qx 'pkg/mod.py' "$D/edits-pending.txt" 2>/dev/null \
  && ok "no session_id: postedit appends to the shared edits-pending.txt" \
  || no "fallback postedit" "$(ls "$D")"
rc="$(stop "$r" fA2 "")"
[ "$(col "$(logof "$r" fA2)" helper Status)" = "UNCOVERED" ] && [ "$rc" = "0" ] \
  && ok "no session_id: stop reads the shared file" || no "fallback stop" "exit $rc"
[ -e "$D/edits-pending.txt" ] && [ ! -s "$D/edits-pending.txt" ] \
  && ok "no session_id: a passing stop truncates the shared file" || no "fallback truncate" "$(ls -l "$D")"

echo "Dedup wrapper"
WRAPPER="${WRAPPER:-/home/edgardo/.claude/hooks/blast-radius-dedup.sh}"
wrap() { # wrap <repo> <session> <mode> [payload] -> exit code; stderr in $tmp/werr.<session>
  local repo="$1" sess="$2" mode="$3" payload="${4:-{\"stop_hook_active\":false\}}"
  ( cd "$repo" && git ls-files '*.py' | grep -vE '(^|/)(tests?/|test_)|app\.py' \
      > .claude/blast-radius-logs/edits-pending.txt )
  printf '%s' "$payload" | BLAST_RADIUS_HOOK="$HOOK" XDG_CACHE_HOME="$tmp/cache" \
    CLAUDE_PROJECT_DIR="$repo" CLAUDE_SESSION_ID="$sess" bash "$WRAPPER" "$mode" \
    2>"$tmp/werr.$sess" >/dev/null
  echo $?
}
r="$(new_py_repo wrap)"
rc="$(wrap "$r" w1 stop)"
[ "$rc" = "0" ] && ok "wrapper: a warn-only Stop exits 0" || no "wrapper warn-only exit" "got exit $rc"
grep -q 'WARNING (not blocking)' "$tmp/werr.w1" && ok "wrapper: the warning reaches stderr" \
                                              || no "wrapper replays warning" "stderr: $(cat "$tmp/werr.w1")"
rc="$(wrap "$r" w2 postedit "{\"tool_input\":{\"file_path\":\"$r/pkg/mod.py\"}}")"
[ "$rc" = "0" ] && ok "wrapper: postedit exits 0" || no "wrapper postedit exit" "got exit $rc"
touch -d '-60 seconds' "$r/pkg/mod.py"; write_cov_json "$r"
rc="$(wrap "$r" w3 stop)"
[ "$rc" = "2" ] && ok "wrapper: a coverage.py block still exits 2" || no "wrapper block" "got exit $rc"
rc="$(wrap "$r" w3 stop)"
[ "$rc" = "0" ] && ok "wrapper: the identical alert is deduplicated on the second Stop (H10)" \
                || no "wrapper dedup" "got exit $rc"

echo
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
