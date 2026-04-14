#!/usr/bin/env bash
#
# claude-blast-radius uninstaller. Symmetric to install.sh.
#
# Removes the hook + skill symlinks and strips blast-radius entries from
# settings.json, leaving every other key intact.

set -euo pipefail

CLAUDE_DIR="${CLAUDE_HOME:-$HOME/.claude}"

HOOK_DST="$CLAUDE_DIR/hooks/blast-radius-check.sh"
SKILL_DST="$CLAUDE_DIR/skills/check-blast-radius"
SETTINGS="$CLAUDE_DIR/settings.json"

if [ -L "$HOOK_DST" ] || [ -f "$HOOK_DST" ]; then
    rm -f "$HOOK_DST"
    echo "[claude-blast-radius] removed $HOOK_DST"
fi

if [ -L "$SKILL_DST" ] || [ -d "$SKILL_DST" ]; then
    rm -rf "$SKILL_DST"
    echo "[claude-blast-radius] removed $SKILL_DST"
fi

if [ -f "$SETTINGS" ]; then
    if ! jq empty "$SETTINGS" >/dev/null 2>&1; then
        echo "uninstall.sh: $SETTINGS is not valid JSON — not touching it." >&2
        exit 1
    fi
    TMP="$(mktemp)"
    jq '
       .hooks //= {}
       | .hooks.PostToolUse //= []
       | .hooks.Stop //= []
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
       ' "$SETTINGS" > "$TMP"
    if ! jq empty "$TMP" >/dev/null 2>&1; then
        echo "uninstall.sh: merged settings.json failed validation — leaving original intact." >&2
        rm -f "$TMP"
        exit 1
    fi
    mv "$TMP" "$SETTINGS"
    echo "[claude-blast-radius] stripped blast-radius entries from $SETTINGS"
fi

echo "[claude-blast-radius] uninstalled. Restart Claude Code."
