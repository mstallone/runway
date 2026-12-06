#!/usr/bin/env bash
# Publishes main's website/ and validated pricing_supplement.json onto the update-feed branch
# while carrying forward the live appcast.xml atomically.
#
# Builds the new commit directly on top of the exact FETCH_HEAD whose appcast.xml was read, then
# does a plain fast-forward push with retry. If a concurrent release.yml run pushes a newer
# appcast.xml in between, git push fails non-fast-forward instead of silently overwriting it, and
# the next attempt fetches the new appcast.xml and succeeds cleanly.
set -euo pipefail

MAX_ATTEMPTS="${PUBLISH_MAX_ATTEMPTS:-3}"
WORKTREE_DIR="$(mktemp -d "${RUNNER_TEMP:-/tmp}/update-feed-wt.XXXXXX")"
cleanup() {
  git worktree remove --force "$WORKTREE_DIR" 2>/dev/null || true
  git branch -D update-feed-bootstrap 2>/dev/null || true
  rm -rf "$WORKTREE_DIR"
}
trap cleanup EXIT

# Query the latest published release once before the push loop. HTTP 404 is a valid bootstrap
# state before the first release; any other API error aborts loudly.
set +e
latest="$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq .tag_name 2>&1)"
api_status=$?
set -e
stamp_version=""
if [ "$api_status" -eq 0 ]; then
  stamp_version="${latest#v}"
elif echo "$latest" | grep -q "HTTP 404"; then
  echo "No published release yet; keeping the source's version literal."
else
  echo "Failed to query the latest release: $latest" >&2
  exit 1
fi

for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
  git worktree remove --force "$WORKTREE_DIR" 2>/dev/null || true
  rm -rf "$WORKTREE_DIR"

  set +e
  git ls-remote --exit-code --heads origin update-feed > /dev/null
  ls_status=$?
  set -e

  appcast_tmp=""
  if [ "$ls_status" -eq 0 ]; then
    git fetch --depth 1 origin update-feed
    if git cat-file -e FETCH_HEAD:appcast.xml 2>/dev/null; then
      appcast_tmp="$(mktemp)"
      git show FETCH_HEAD:appcast.xml > "$appcast_tmp"
    else
      echo "update-feed exists but has no appcast.xml yet (pre-first-release); continuing."
    fi
    git worktree add --detach "$WORKTREE_DIR" FETCH_HEAD
  elif [ "$ls_status" -eq 2 ]; then
    echo "update-feed branch does not exist yet; bootstrapping it without an appcast."
    git branch -D update-feed-bootstrap 2>/dev/null || true
    git worktree add --orphan -b update-feed-bootstrap "$WORKTREE_DIR"
  else
    echo "Cannot query origin for the update-feed branch (exit $ls_status); aborting instead of risking the live appcast." >&2
    exit 1
  fi

  git -C "$WORKTREE_DIR" rm -rq --ignore-unmatch .
  cp -R website/. "$WORKTREE_DIR/"
  cp Sources/Runway/Resources/pricing_supplement.json "$WORKTREE_DIR/pricing_supplement.json"
  if [ -n "$appcast_tmp" ]; then
    mv "$appcast_tmp" "$WORKTREE_DIR/appcast.xml"
  fi
  touch "$WORKTREE_DIR/.nojekyll"
  if [ -n "$stamp_version" ]; then
    ./script/stamp_website_version.sh "$WORKTREE_DIR/index.html" "$stamp_version"
  fi

  git -C "$WORKTREE_DIR" add -A
  if git -C "$WORKTREE_DIR" diff --cached --quiet; then
    echo "update-feed is already up to date; nothing to push."
    exit 0
  fi

  git -C "$WORKTREE_DIR" \
    -c user.name="github-actions[bot]" \
    -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    commit -m "Publish update-feed content from ${GITHUB_SHA:-local}"

  if git -C "$WORKTREE_DIR" push origin HEAD:refs/heads/update-feed; then
    echo "Published update-feed cleanly on attempt $attempt."
    exit 0
  fi

  if [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
    echo "Push to update-feed failed (attempt $attempt/$MAX_ATTEMPTS); retrying…" >&2
    sleep 2
  fi
done

echo "Failed to push update-feed after $MAX_ATTEMPTS attempts." >&2
exit 1
