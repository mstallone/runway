#!/usr/bin/env bash
# Writes the CHANGELOG.md section under "## <heading>" to <out.md> for Sparkle's update window.
# Stops before the raw commit list separator ("---") or the next "## " heading so Sparkle renders
# the concise categorized summary. generate_appcast --embed-release-notes embeds the Markdown file
# directly in the new appcast item's <description>.
# Fails when the section is missing or empty so a release never ships without update notes.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: $0 <heading, e.g. v0.8.17> <out.md>" >&2; exit 2; }
heading="## $1"
out="$2"
changelog=CHANGELOG.md

grep -qxF "$heading" "$changelog" || { echo "CHANGELOG.md has no \"$heading\" section." >&2; exit 1; }
awk -v heading="$heading" '
  $0 == heading { found = 1; next }
  found && (/^## / || /^---[[:space:]]*$/) { exit }
  found
' "$changelog" > "$out"
grep -q '[^[:space:]]' "$out" || { echo "CHANGELOG.md's \"$heading\" section is empty." >&2; exit 1; }
