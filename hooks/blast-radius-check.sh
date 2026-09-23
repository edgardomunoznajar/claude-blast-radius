#!/usr/bin/env bash
#
# blast-radius-check — user-level hook  (BLAST-1 + BLAST-2 + BLAST-3)
#
# Runs on PostToolUse(Edit|Write|NotebookEdit) and Stop across every project.
# When an agent edits source code in a project, this script:
#
#   1. cds into $CLAUDE_PROJECT_DIR (set by Claude Code)
#   2. finds the files touched since the last git commit
#   3. extracts "public" symbols the agent just changed
#      (Java public methods, Python top-level def/class, TS exports)
#   4. greps the project for other callers of those symbols
#   5. flags callers that have NO test references
#   6. (BLAST-2) parses JaCoCo XML for real per-method coverage
#   7. (BLAST-2) runs compile check in Stop mode OR on `[blast-compile]`
#   8. appends a report to .claude/blast-radius-logs/<session>.md
#   9. in `postedit` mode: prints the report as advisory context,
#      exits 0 (never blocks)
#  10. (BLAST-3) in `stop` mode: exits 2 if UNCOVERED callers exist
#      AND the closing message lacks `[no-blast-check]`.
#      Honours `stop_hook_active` to prevent infinite loops.
#
# Motivator: the 2026-04-14 Sprint 12 findNearestByEmbeddingAndJurisdiction
# trap. A fixer agent patched one caller, left three broken, added a
# JavaDoc warning on the dead method. A second agent hit the same trap
# six hours later. Integration tests had zero coverage of the impacted
# parameter, so CI was blind. A deterministic "here is every caller"
# pass would have caught it immediately.
#
# IMPORTANT: this hook must live in ~/.claude/hooks/ (direct install),
# NOT inside a plugin. Plugin-installed Stop hooks are affected by
# anthropics/claude-code#10412, where exit 2 fails to propagate back to
# the agent loop. Direct-install hooks are unaffected. Do not move it.
#
# Design notes:
#   - User-level: lives in ~/.claude/hooks/ so every project gets it.
#   - Project-agnostic: detects language from file extension.
#   - Safe: read-only on the project except for .claude/blast-radius-logs/.
#   - Fast on postedit: <2s p90. Compile only runs on Stop or explicit
#     [blast-compile] marker — 30-60s operations don't pay per edit.
#   - Fail-open: tooling failures (jacoco parse, compile timeout) warn
#     but never trigger exit 2. Only real UNCOVERED rows block.

set -uo pipefail

MODE="${1:-postedit}"   # postedit | stop | manual | query
QUERY_SYMBOL="${2:-}"
PROJECT="${CLAUDE_PROJECT_DIR:-$PWD}"
SESSION="${CLAUDE_SESSION_ID:-$(date +%Y%m%d-%H%M%S)}"

# ---------------------------------------------------------------------------
# Payload read (stdin JSON, present for stop/SubagentStop modes).
# Stored in $PAYLOAD_JSON (empty string if nothing on stdin).
# ---------------------------------------------------------------------------
PAYLOAD_JSON=""
read_payload() {
    if [ -t 0 ]; then
        PAYLOAD_JSON=""
        return 0
    fi
    PAYLOAD_JSON="$(cat 2>/dev/null || true)"
}
read_payload

# ---------------------------------------------------------------------------
# Stop-hook infinite-loop guard. If Claude Code is already processing a
# Stop-hook-triggered continuation, bail immediately.
# ---------------------------------------------------------------------------
if [ "$MODE" = "stop" ] && [ -n "$PAYLOAD_JSON" ]; then
    STOP_ACTIVE="$(jq -r '.stop_hook_active // false' <<< "$PAYLOAD_JSON" 2>/dev/null || echo false)"
    if [ "$STOP_ACTIVE" = "true" ]; then
        echo "[blast-radius] stop_hook_active=true, skipping to avoid loop" >&2
        exit 0
    fi
fi

# Short-circuit: not in a Claude Code context, do nothing.
if [ -z "${CLAUDE_PROJECT_DIR:-}" ] && [ "$MODE" != "manual" ] && [ "$MODE" != "query" ]; then
    exit 0
fi

cd "$PROJECT" 2>/dev/null || { echo "[blast-radius] cannot cd $PROJECT" >&2; exit 0; }

# ---------------------------------------------------------------------------
# query mode: skip git-diff entirely. Report callers of a named symbol.
# (Paired with the /check-blast-radius skill.)
# ---------------------------------------------------------------------------
if [ "$MODE" = "query" ]; then
    if [ -z "$QUERY_SYMBOL" ]; then
        echo "[blast-radius] usage: $0 query <symbol>" >&2
        exit 0
    fi
    HITS="$(
        grep -rn --include='*.java' --include='*.kt' --include='*.py' \
                 --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' \
                 -w "$QUERY_SYMBOL" \
                 -- "$PROJECT" 2>/dev/null \
            | grep -vE '/(node_modules|\.git|build|target|\.venv|dist|__pycache__)/' \
            || true
    )"
    TOTAL_HITS="$(printf '%s\n' "$HITS" | grep -c . || true)"
    TOTAL_HITS="${TOTAL_HITS:-0}"
    NON_TEST_HITS="$(printf '%s\n' "$HITS" | grep -vE '/(test|tests|spec|specs|__tests__)/' | grep -c . || true)"
    NON_TEST_HITS="${NON_TEST_HITS:-0}"
    TEST_HITS="$(printf '%s\n' "$HITS" | grep -E '/(test|tests|spec|specs|__tests__)/' | grep -c . || true)"
    TEST_HITS="${TEST_HITS:-0}"

    echo "# Blast-radius query — $(date -u '+%Y-%m-%d %H:%M:%SZ')"
    echo
    echo "Symbol: \`$QUERY_SYMBOL\`"
    echo "Project: \`$PROJECT\`"
    echo
    echo "## Summary"
    echo "- Total references: $TOTAL_HITS"
    echo "- Non-test callers: $NON_TEST_HITS"
    echo "- Test references: $TEST_HITS"
    if [ "$NON_TEST_HITS" -gt 0 ] && [ "$TEST_HITS" -eq 0 ]; then
        echo "- Status: **UNCOVERED** — non-test callers have zero test coverage"
    elif [ "$NON_TEST_HITS" -gt 0 ] && [ "$TEST_HITS" -gt 0 ]; then
        echo "- Status: covered"
    elif [ "$TOTAL_HITS" -eq 0 ]; then
        echo "- Status: isolated (no references found — dead code or typo?)"
    else
        echo "- Status: test-only"
    fi
    echo
    if [ "$TOTAL_HITS" -gt 0 ]; then
        echo "## Callers"
        echo
        echo '```'
        printf '%s\n' "$HITS"
        echo '```'
    fi
    exit 0
fi

# Short-circuit: not a git repo.
git rev-parse --git-dir >/dev/null 2>&1 || exit 0

# Gather changed files. Unstaged + staged + the most recent commit's touches.
CHANGED="$(
    {
        git diff --name-only HEAD 2>/dev/null
        git diff --cached --name-only 2>/dev/null
        git show --pretty=format: --name-only HEAD 2>/dev/null | sed '/^$/d'
    } | sort -u
)"

# Filter to source files we know how to parse. Symbols defined inside
# test files (Test*, *_test, conftest, fixtures, pytest helpers) are
# themselves test-only by construction — flagging "uncovered" on a test
# fixture generated ~45% false positives in real-world use. Drop test-
# defined files at the source step; their callers are still searchable
# via the regular grep.
SRC="$(echo "$CHANGED" | grep -E '\.(java|kt|py|ts|tsx|js|jsx)$' \
    | grep -vE '/(test|tests|spec|specs|__tests__)/' \
    | grep -vE '(^|/)(test_|conftest|spec_)[^/]*\.(py|ts|tsx|js|jsx)$' \
    | grep -vE '(Test|Spec|IT)\.(java|kt)$' \
    || true)"

LOG_DIR="$PROJECT/.claude/blast-radius-logs"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/${SESSION}.md"

# Ensure the log dir is gitignored once.
GITIGNORE_MARKER="# blast-radius-logs (generated)"
if [ -f "$PROJECT/.claude/.gitignore" ]; then
    grep -q "^blast-radius-logs/" "$PROJECT/.claude/.gitignore" 2>/dev/null || \
        printf "\n%s\nblast-radius-logs/\n" "$GITIGNORE_MARKER" \
        >> "$PROJECT/.claude/.gitignore"
else
    mkdir -p "$PROJECT/.claude"
    printf "%s\nblast-radius-logs/\n" "$GITIGNORE_MARKER" \
        > "$PROJECT/.claude/.gitignore"
fi

# ---------------------------------------------------------------------------
# Edit-marker scoping. The working tree is often dirty from prior sessions
# or manual user edits, and we do not want to scold the agent for code it
# never touched. In postedit mode, append the edited file to a per-project
# marker and restrict SRC to that single file. In stop mode, restrict SRC
# to the union of files edited since the last successful stop — if the
# marker is empty, nothing was edited and there is nothing to check.
# The marker is truncated on every passing stop (escape-hatch or clean).
# ---------------------------------------------------------------------------
EDIT_MARKER="$LOG_DIR/edits-pending.txt"

if [ "$MODE" = "postedit" ] && [ -n "$PAYLOAD_JSON" ]; then
    EDITED_FILE="$(jq -r '.tool_input.file_path // .tool_input.notebook_path // ""' <<< "$PAYLOAD_JSON" 2>/dev/null || echo "")"
    if [ -n "$EDITED_FILE" ]; then
        case "$EDITED_FILE" in
            "$PROJECT"/*) EDITED_REL="${EDITED_FILE#$PROJECT/}" ;;
            *)            EDITED_REL="$EDITED_FILE" ;;
        esac
        printf '%s\n' "$EDITED_REL" >> "$EDIT_MARKER"
        SRC="$(printf '%s\n' "$SRC" | grep -Fx -- "$EDITED_REL" || true)"
    fi
fi

if [ "$MODE" = "stop" ]; then
    if [ ! -s "$EDIT_MARKER" ]; then
        exit 0
    fi
    SRC="$(printf '%s\n' "$SRC" | grep -Fxf "$EDIT_MARKER" || true)"
fi

if [ -z "$SRC" ]; then
    exit 0
fi

# ---------------------------------------------------------------------------
# Symbol extraction.
# Output: one symbol per line, `<file>|<symbol>|<kind>`.
# ---------------------------------------------------------------------------
extract_symbols() {
    local file="$1"
    [ -f "$file" ] || return
    case "$file" in
        *.java|*.kt)
            { git diff -U0 HEAD -- "$file" 2>/dev/null
              git show -U0 --pretty=format: HEAD -- "$file" 2>/dev/null; } \
                | grep -E '^\+[^+].*\<public\>' \
                | grep -oE '[A-Za-z_][A-Za-z0-9_]*\(' \
                | sed 's/($//' \
                | grep -vE '^(if|while|for|switch|return|new|this|super|catch|synchronized)$' \
                | while read -r name; do
                    [ -n "$name" ] && echo "$file|$name|java-method"
                done
            ;;
        *.py)
            { git diff -U0 HEAD -- "$file" 2>/dev/null
              git show -U0 --pretty=format: HEAD -- "$file" 2>/dev/null; } \
                | grep -E '^\+[^+]' \
                | grep -oE '^(\+)(def|class|async def)[[:space:]]+[a-zA-Z_][a-zA-Z0-9_]*' \
                | sed -E 's/^\+(def|class|async def)[[:space:]]+//' \
                | grep -v '^_' \
                | while read -r name; do
                    [ -n "$name" ] && echo "$file|$name|python-symbol"
                done
            ;;
        *.ts|*.tsx|*.js|*.jsx)
            { git diff -U0 HEAD -- "$file" 2>/dev/null
              git show -U0 --pretty=format: HEAD -- "$file" 2>/dev/null; } \
                | grep -E '^\+[^+]' \
                | grep -oE 'export[[:space:]]+(async[[:space:]]+)?(function|class|const|let)[[:space:]]+[a-zA-Z_][a-zA-Z0-9_]*' \
                | sed -E 's/^export[[:space:]]+(async[[:space:]]+)?(function|class|const|let)[[:space:]]+//' \
                | while read -r name; do
                    [ -n "$name" ] && echo "$file|$name|ts-export"
                done
            ;;
    esac
}

SYMBOLS="$(
    for f in $SRC; do
        extract_symbols "$f"
    done | sort -u
)"

if [ -z "$SYMBOLS" ]; then
    exit 0
fi

# ---------------------------------------------------------------------------
# BLAST-2: last-assistant-message marker lookup.
# Returns 0 if the last assistant message in the transcript contains the
# given ERE pattern, 1 otherwise. Fail-safe: returns 1 on any IO error.
# ---------------------------------------------------------------------------
last_assistant_has_marker() {
    local pattern="$1"
    local tpath
    tpath="$(jq -r '.transcript_path // ""' <<< "${PAYLOAD_JSON:-{}}" 2>/dev/null || echo "")"
    [ -n "$tpath" ] && [ -f "$tpath" ] || return 1
    python3 - "$tpath" "$pattern" <<'PY' 2>/dev/null
import json, re, sys
path, pattern = sys.argv[1], sys.argv[2]
last = None
try:
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except Exception:
                continue
            msg = obj.get("message", obj)
            if isinstance(msg, dict) and msg.get("role") == "assistant":
                last = msg
except Exception:
    sys.exit(2)
if last is None:
    sys.exit(1)
content = last.get("content", "")
if isinstance(content, list):
    parts = []
    for c in content:
        if isinstance(c, dict):
            parts.append(c.get("text", "") or "")
        else:
            parts.append(str(c))
    content = "\n".join(parts)
elif not isinstance(content, str):
    content = str(content)
sys.exit(0 if re.search(pattern, content) else 1)
PY
}

has_escape_hatch() {
    last_assistant_has_marker '\[no-blast-check\]'
}

should_run_compile() {
    # Run compile on stop mode OR if last assistant message contains [blast-compile].
    if [ "$MODE" = "stop" ]; then
        return 0
    fi
    if last_assistant_has_marker '\[blast-compile\]'; then
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# BLAST-2: compile runner. Dispatches to gradle / uv / tsc based on touched
# files. Stores status+tail in COMPILE_STATUS / COMPILE_TAIL.
# ---------------------------------------------------------------------------
COMPILE_STATUS="SKIPPED"
COMPILE_TAIL=""
run_compile() {
    local has_java=0 has_py=0 has_ts=0
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        case "$f" in
            app/*.java|app/*.kt) has_java=1 ;;
            app/*)
                case "$f" in
                    *.java|*.kt) has_java=1 ;;
                esac
                ;;
        esac
        case "$f" in
            data-service/src/*) [[ "$f" == *.py ]] && has_py=1 ;;
        esac
        case "$f" in
            frontend-us/src/*) [[ "$f" == *.ts || "$f" == *.tsx ]] && has_ts=1 ;;
        esac
    done <<< "$SRC"

    local tmp rc
    tmp="$(mktemp)"

    if [ "$has_java" = "1" ] && [ -x "./gradlew" ]; then
        timeout 60 ./gradlew :app:compileJava -q -x test --offline >"$tmp" 2>&1
        rc=$?
        if [ $rc -eq 124 ]; then
            COMPILE_STATUS="TIMEOUT"
        elif [ $rc -ne 0 ]; then
            COMPILE_STATUS="FAILED"
        else
            COMPILE_STATUS="OK"
        fi
        COMPILE_TAIL="$(tail -n 20 "$tmp")"
        rm -f "$tmp"
        return 0
    fi

    if [ "$has_py" = "1" ] && [ -f "data-service/pyproject.toml" ]; then
        ( cd data-service && timeout 30 uv run python -m compileall -q src/ ) >"$tmp" 2>&1
        rc=$?
        if [ $rc -eq 124 ]; then
            COMPILE_STATUS="TIMEOUT"
        elif [ $rc -ne 0 ]; then
            COMPILE_STATUS="FAILED"
        else
            COMPILE_STATUS="OK"
        fi
        COMPILE_TAIL="$(tail -n 20 "$tmp")"
        rm -f "$tmp"
        return 0
    fi

    if [ "$has_ts" = "1" ] && [ -f "frontend-us/package.json" ]; then
        ( cd frontend-us && timeout 60 npx --yes tsc --noEmit -p . ) >"$tmp" 2>&1
        rc=$?
        if [ $rc -eq 124 ]; then
            COMPILE_STATUS="TIMEOUT"
        elif [ $rc -ne 0 ]; then
            COMPILE_STATUS="FAILED"
        else
            COMPILE_STATUS="OK"
        fi
        COMPILE_TAIL="$(tail -n 20 "$tmp")"
        rm -f "$tmp"
        return 0
    fi

    COMPILE_STATUS="UNSUPPORTED"
    rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# BLAST-4: format/lint check. Runs the same tools CI runs so we catch ruff
# / spotless drift before a push triggers a CI rebuild cycle. Same gate
# semantics as run_compile (Stop mode or [blast-compile] marker).
# ---------------------------------------------------------------------------
FORMAT_STATUS="SKIPPED"
FORMAT_TAIL=""
run_format_check() {
    local has_java=0 has_py=0 has_ts=0
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        case "$f" in
            *.java|*.kt) has_java=1 ;;
        esac
        case "$f" in
            data-service/*) [[ "$f" == *.py ]] && has_py=1 ;;
        esac
        case "$f" in
            frontend-us/*) [[ "$f" == *.ts || "$f" == *.tsx ]] && has_ts=1 ;;
        esac
    done <<< "$SRC"

    local tmp rc combined_status
    tmp="$(mktemp)"
    combined_status="OK"

    # Python: ruff format --check + ruff check (mirrors data-service CI lane)
    if [ "$has_py" = "1" ] && [ -f "data-service/pyproject.toml" ]; then
        ( cd data-service && timeout 30 uv run ruff format --check src/ tests/ ) >"$tmp" 2>&1
        rc=$?
        if [ $rc -ne 0 ]; then
            combined_status="FAILED"
            FORMAT_TAIL="$(printf "ruff format --check (data-service):\n%s\n" "$(tail -n 20 "$tmp")")"
        fi
        if [ "$combined_status" = "OK" ]; then
            ( cd data-service && timeout 30 uv run ruff check src/ tests/ ) >"$tmp" 2>&1
            rc=$?
            if [ $rc -ne 0 ]; then
                combined_status="FAILED"
                FORMAT_TAIL="$(printf "ruff check (data-service):\n%s\n" "$(tail -n 20 "$tmp")")"
            fi
        fi
    fi

    # Frontend: eslint (mirrors frontend-us CI lane)
    if [ "$combined_status" = "OK" ] && [ "$has_ts" = "1" ] && [ -f "frontend-us/package.json" ]; then
        ( cd frontend-us && timeout 60 npm run --silent lint ) >"$tmp" 2>&1
        rc=$?
        if [ $rc -ne 0 ]; then
            combined_status="FAILED"
            FORMAT_TAIL="$(printf "eslint (frontend-us):\n%s\n" "$(tail -n 20 "$tmp")")"
        fi
    fi

    rm -f "$tmp"

    if [ "$combined_status" = "FAILED" ]; then
        FORMAT_STATUS="FAILED"
    elif [ "$has_py" = "1" ] || [ "$has_ts" = "1" ] || [ "$has_java" = "1" ]; then
        FORMAT_STATUS="OK"
    else
        FORMAT_STATUS="UNSUPPORTED"
    fi
}

# ---------------------------------------------------------------------------
# BLAST-2: JaCoCo XML parsing. Cached once per invocation.
# ---------------------------------------------------------------------------
JACOCO_XML="${JACOCO_XML_OVERRIDE:-$PROJECT/app/build/reports/jacoco/test/jacocoTestReport.xml}"
JACOCO_AVAILABLE=0
JACOCO_STALE=0
JACOCO_CACHE=""

init_jacoco() {
    [ -f "$JACOCO_XML" ] || return 0
    local age_now age_file
    age_now="$(date +%s)"
    age_file="$(stat -c %Y "$JACOCO_XML" 2>/dev/null || echo 0)"
    if [ "$((age_now - age_file))" -gt 3600 ]; then
        JACOCO_STALE=1
    fi
    JACOCO_CACHE="$(python3 - "$JACOCO_XML" 2>/dev/null <<'PY' || true
import sys, xml.etree.ElementTree as ET
try:
    tree = ET.parse(sys.argv[1])
except Exception:
    sys.exit(0)
root = tree.getroot()
for pkg in root.findall("package"):
    for cls in pkg.findall("class"):
        cls_name = cls.get("name", "")
        for m in cls.findall("method"):
            mname = m.get("name", "")
            if not mname or mname == "<init>":
                continue
            missed = 0
            covered = 0
            for c in m.findall("counter"):
                if c.get("type") == "LINE":
                    missed = int(c.get("missed", "0"))
                    covered = int(c.get("covered", "0"))
                    break
            print(f"{mname}\t{cls_name}\t{missed}\t{covered}")
PY
)"
    if [ -n "$JACOCO_CACHE" ]; then
        JACOCO_AVAILABLE=1
    fi
}
init_jacoco

# jacoco_lookup SYMBOL -> echoes "missed covered" or empty.
jacoco_lookup() {
    local sym="$1"
    [ "$JACOCO_AVAILABLE" = "1" ] || return 0
    awk -v s="$sym" -F'\t' '$1 == s { m += $3; c += $4; hit = 1 } END { if (hit) print m, c }' \
        <<< "$JACOCO_CACHE"
}

# ---------------------------------------------------------------------------
# Caller discovery.
# ---------------------------------------------------------------------------
count_callers() {
    local symbol="$1" def_file="$2"
    grep -rn --include='*.java' --include='*.kt' --include='*.py' \
             --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' \
             -w "$symbol" \
             -- "$PROJECT" 2>/dev/null \
        | grep -vF "$def_file:" \
        | grep -vE '/(node_modules|\.git|build|target|\.venv|dist|__pycache__)/' \
        || true
}

# ---------------------------------------------------------------------------
# Optionally run compile (stop mode or [blast-compile] marker).
# ---------------------------------------------------------------------------
if should_run_compile; then
    run_compile
    run_format_check
fi

# ---------------------------------------------------------------------------
# Build the report.
# ---------------------------------------------------------------------------
REPORT="$(mktemp)"
{
    echo "# Blast-radius report — $(date -u '+%Y-%m-%d %H:%M:%SZ')"
    echo
    echo "Session: \`$SESSION\`"
    echo "Mode: \`$MODE\`"
    echo "Project: \`$PROJECT\`"
    echo
    echo "## Touched source files"
    for f in $SRC; do
        echo "- $f"
    done
    echo
    if [ "$COMPILE_STATUS" != "SKIPPED" ] && [ "$COMPILE_STATUS" != "UNSUPPORTED" ]; then
        echo "## Compile check"
        echo
        echo "Status: **$COMPILE_STATUS**"
        if [ "$COMPILE_STATUS" != "OK" ]; then
            echo
            echo '```'
            echo "$COMPILE_TAIL"
            echo '```'
        fi
        echo
    fi
    if [ "$FORMAT_STATUS" != "SKIPPED" ] && [ "$FORMAT_STATUS" != "UNSUPPORTED" ]; then
        echo "## Format / lint check"
        echo
        echo "Status: **$FORMAT_STATUS**"
        if [ "$FORMAT_STATUS" != "OK" ]; then
            echo
            echo '```'
            echo "$FORMAT_TAIL"
            echo '```'
        fi
        echo
    fi
    if [ "$JACOCO_AVAILABLE" = "1" ] && [ "$JACOCO_STALE" = "1" ]; then
        echo "> jacoco report older than 1h — coverage values may be stale"
        echo
    elif [ "$JACOCO_AVAILABLE" = "0" ]; then
        echo "> jacoco report missing or stale — coverage inferred from test path grep"
        echo
    fi
    echo "## Public symbols touched"
    echo
    echo "| Symbol | Kind | Defined in | Callers (non-test) | Test refs | Coverage | Status |"
    echo "|---|---|---|---:|---:|---|---|"
} > "$REPORT"

UNCOVERED=0
while IFS='|' read -r def_file symbol kind; do
    [ -z "${symbol:-}" ] && continue
    HITS="$(count_callers "$symbol" "$def_file")"
    NON_TEST="$(echo "$HITS" | grep -vEc '/(test|tests|spec|specs|__tests__)/' || true)"
    TEST_REFS="$(echo "$HITS" | grep -Ec '/(test|tests|spec|specs|__tests__)/' || true)"
    NON_TEST="${NON_TEST:-0}"; TEST_REFS="${TEST_REFS:-0}"

    # Coverage bucket. Jacoco takes precedence when available.
    COV_CELL="-"
    JACO_UNCOVERED=0
    if [ "$JACOCO_AVAILABLE" = "1" ]; then
        JLINE="$(jacoco_lookup "$symbol")"
        if [ -n "$JLINE" ]; then
            J_MISSED="$(echo "$JLINE" | awk '{print $1}')"
            J_COVERED="$(echo "$JLINE" | awk '{print $2}')"
            TOTAL_LINES="$((J_MISSED + J_COVERED))"
            if [ "$J_MISSED" = "0" ]; then
                COV_CELL="covered"
            elif [ "$J_COVERED" = "0" ]; then
                COV_CELL="UNCOVERED (0/${TOTAL_LINES})"
                JACO_UNCOVERED=1
            else
                COV_CELL="partial (${J_COVERED}/${TOTAL_LINES})"
            fi
        else
            COV_CELL="not-in-jacoco"
        fi
    fi

    # Status: jacoco authoritative when present, grep heuristic otherwise.
    if [ "$JACOCO_AVAILABLE" = "1" ]; then
        if [ "$JACO_UNCOVERED" = "1" ] && [ "$NON_TEST" -gt 0 ]; then
            STATUS="UNCOVERED"
            UNCOVERED=$((UNCOVERED + 1))
        elif [ "$NON_TEST" -gt 0 ]; then
            STATUS="covered"
        else
            STATUS="isolated"
        fi
    else
        if [ "$NON_TEST" -gt 0 ] && [ "$TEST_REFS" -eq 0 ]; then
            STATUS="UNCOVERED"
            UNCOVERED=$((UNCOVERED + 1))
        elif [ "$NON_TEST" -gt 0 ] && [ "$TEST_REFS" -gt 0 ]; then
            STATUS="covered"
        elif [ "$NON_TEST" -eq 0 ] && [ "$TEST_REFS" -eq 0 ]; then
            STATUS="isolated"
        else
            STATUS="test-only"
        fi
    fi
    printf "| \`%s\` | %s | %s | %s | %s | %s | %s |\n" \
        "$symbol" "$kind" "$def_file" "$NON_TEST" "$TEST_REFS" "$COV_CELL" "$STATUS" \
        >> "$REPORT"
done <<< "$SYMBOLS"

TOTAL="$(echo "$SYMBOLS" | wc -l | tr -d ' ')"

{
    echo
    echo "## Summary"
    echo
    echo "- Symbols inspected: $TOTAL"
    echo "- UNCOVERED callers: $UNCOVERED"
    echo "- Compile: $COMPILE_STATUS"
    if [ "$JACOCO_AVAILABLE" = "1" ]; then
        if [ "$JACOCO_STALE" = "1" ]; then
            echo "- JaCoCo: loaded (stale)"
        else
            echo "- JaCoCo: loaded (fresh)"
        fi
    else
        echo "- JaCoCo: missing (grep fallback)"
    fi
    if [ "$UNCOVERED" -gt 0 ]; then
        echo
        echo "**Action**: walk each UNCOVERED row. Either add a test,"
        echo "convert the caller, or close the turn with \`[no-blast-check]\`."
    fi
    echo
    echo "---"
    echo
} >> "$REPORT"

cat "$REPORT" >> "$LOG"

# ---------------------------------------------------------------------------
# Mode dispatch.
# ---------------------------------------------------------------------------
case "$MODE" in
    postedit)
        echo "[blast-radius] $TOTAL symbol(s) touched, $UNCOVERED UNCOVERED — full report at .claude/blast-radius-logs/${SESSION}.md" >&2
        if [ "$UNCOVERED" -gt 0 ]; then
            TABLE="$(sed -n '/^## Public symbols touched/,$p' "$REPORT")"
            jq -Rs '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:.}}' \
                <<< "$TABLE" 2>/dev/null || true
        fi
        rm -f "$REPORT"
        exit 0
        ;;
    stop)
        echo "[blast-radius] session ${SESSION}: $TOTAL symbols touched, $UNCOVERED UNCOVERED, compile=$COMPILE_STATUS, format=$FORMAT_STATUS" >&2

        # BLAST-3: block if UNCOVERED rows exist unless [no-blast-check] was posted.
        if [ "$UNCOVERED" -gt 0 ]; then
            if has_escape_hatch; then
                echo "[blast-radius] [no-blast-check] present, allowing Stop" >&2
                : > "$EDIT_MARKER"
                rm -f "$REPORT"
                exit 0
            fi
            REASON="blast-radius report at .claude/blast-radius-logs/${SESSION}.md has ${UNCOVERED} UNCOVERED callers. Walk each, add a test, or close with [no-blast-check] in your message."
            echo "[blast-radius] BLOCKING Stop: $REASON" >&2
            jq -n --arg r "$REASON" '{decision:"block", reason:$r}' 2>/dev/null || true
            rm -f "$REPORT"
            exit 2
        fi

        # Compile failures also block on stop.
        if [ "$COMPILE_STATUS" = "FAILED" ]; then
            REASON="blast-radius compile check failed. See .claude/blast-radius-logs/${SESSION}.md for the last 20 lines of compiler output."
            echo "[blast-radius] BLOCKING Stop: $REASON" >&2
            jq -n --arg r "$REASON" '{decision:"block", reason:$r}' 2>/dev/null || true
            rm -f "$REPORT"
            exit 2
        fi

        # Format / lint failures also block on stop — same gate as CI so
        # we catch ruff format / eslint drift before pushing.
        if [ "$FORMAT_STATUS" = "FAILED" ]; then
            REASON="blast-radius format/lint check failed. Run \`uv run ruff format src/ tests/\` (data-service) or \`npm run lint\` (frontend-us). See .claude/blast-radius-logs/${SESSION}.md for the failing tail."
            echo "[blast-radius] BLOCKING Stop: $REASON" >&2
            jq -n --arg r "$REASON" '{decision:"block", reason:$r}' 2>/dev/null || true
            rm -f "$REPORT"
            exit 2
        fi

        : > "$EDIT_MARKER"
        rm -f "$REPORT"
        exit 0
        ;;
    manual)
        cat "$REPORT"
        rm -f "$REPORT"
        exit 0
        ;;
    *)
        echo "[blast-radius] unknown mode: $MODE" >&2
        rm -f "$REPORT"
        exit 0
        ;;
esac
