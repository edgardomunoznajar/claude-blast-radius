#!/usr/bin/env bash
#
# claude-blast-radius installer.
#
# Idempotent. Symlinks the hook + skill into $CLAUDE_HOME (default
# ~/.claude) and merges the hook registration into settings.json
# without touching any other keys. Re-running is a no-op.
#
# Overridable env:
#   CLAUDE_HOME   — target Claude config dir (default: $HOME/.claude)

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="${CLAUDE_HOME:-$HOME/.claude}"

command -v jq >/dev/null 2>&1 || {
    echo "install.sh: jq is required. Install with 'apt install jq' / 'brew install jq'." >&2
    exit 1
}
command -v python3 >/dev/null 2>&1 || {
    echo "install.sh: python3 is required (used by the hook for transcript + jacoco parsing)." >&2
    exit 1
}

mkdir -p "$CLAUDE_DIR/hooks" "$CLAUDE_DIR/skills"

HOOK_SRC="$REPO/hooks/blast-radius-check.sh"
HOOK_DST="$CLAUDE_DIR/hooks/blast-radius-check.sh"
SKILL_SRC="$REPO/skills/check-blast-radius"
SKILL_DST="$CLAUDE_DIR/skills/check-blast-radius"

# Symlink hook (not copy) so `git pull` propagates updates.
ln -sfn "$HOOK_SRC" "$HOOK_DST"
chmod +x "$HOOK_SRC"

# Symlink skill directory.
ln -sfn "$SKILL_SRC" "$SKILL_DST"

# ---------------------------------------------------------------------------
# Merge hook registration into settings.json.
# ---------------------------------------------------------------------------
SETTINGS="$CLAUDE_DIR/settings.json"
if [ ! -f "$SETTINGS" ]; then
    echo '{"hooks":{}}' > "$SETTINGS"
fi

# Validate existing settings.json parses; abort if not rather than clobber.
if ! jq empty "$SETTINGS" >/dev/null 2>&1; then
    echo "install.sh: $SETTINGS is not valid JSON — refusing to modify it." >&2
    exit 1
fi

POSTEDIT_CMD="$HOOK_DST postedit"
STOP_CMD="$HOOK_DST stop"

TMP="$(mktemp)"
jq \
   --arg cmd "$POSTEDIT_CMD" \
   --arg stopcmd "$STOP_CMD" \
   '
   .hooks //= {}
   | .hooks.PostToolUse //= []
   | .hooks.Stop //= []
   # Drop any existing blast-radius entries (idempotent re-install).
   | .hooks.PostToolUse |= map(
       select(
         ((.hooks // []) | map(.command // "") | map(contains("blast-radius-check.sh")) | any) | not
       )
     )
   | .hooks.Stop |= map(
       select(
         ((.hooks // []) | map(.command // "") | map(contains("blast-radius-check.sh")) | any) | not
       )
     )
   # Append the fresh entries.
   | .hooks.PostToolUse += [{
       "matcher": "Edit|Write|NotebookEdit",
       "hooks": [{"type":"command","command":$cmd}]
     }]
   | .hooks.Stop += [{
       "hooks": [{"type":"command","command":$stopcmd}]
     }]
   ' "$SETTINGS" > "$TMP"

# Sanity check before clobbering.
if ! jq empty "$TMP" >/dev/null 2>&1; then
    echo "install.sh: merged settings.json failed validation — leaving original intact." >&2
    rm -f "$TMP"
    exit 1
fi
mv "$TMP" "$SETTINGS"

echo "[claude-blast-radius] installed."
echo "  hook:      $HOOK_DST -> $HOOK_SRC"
echo "  skill:     $SKILL_DST -> $SKILL_SRC"
echo "  settings:  $SETTINGS (PostToolUse + Stop entries merged)"
echo
echo "Restart Claude Code to pick up the hook."
