#!/usr/bin/env bash
# Overlay/sync-upstream.sh: bring the current branch up to upstream's main.
#
#   1. merges upstream (our files are all ones upstream does not have)
#   2. replays the patches onto it with a three-way merge, and commits them
#   3. lays the overlay over the result, which checks every setting
#   4. with --build, builds and tests it
#
# The Upstream sync workflow runs steps 1-3 with this same script.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/denisflorentmediagroup/plic.git}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"

if [[ -n "$(git status --porcelain)" ]]; then
  echo "the working tree has changes; commit or stash them first" >&2
  exit 1
fi
git fetch --no-tags "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
upstream="$(git rev-parse FETCH_HEAD)"
short="$(git rev-parse --short "$upstream")"
before="$(git rev-parse HEAD)"

git merge --no-edit -m "Merge upstream $short" "$upstream" \
  || { git merge --abort; echo "CONFLICT: upstream $short does not merge; a file upstream owns was changed here" >&2; exit 1; }
if ! git diff --quiet "$before" HEAD -- Overlay '.github/workflows/myong-*'; then
  git reset -q --hard "$before"
  echo "CONFLICT: upstream $short adds files under Overlay/ or .github/workflows/myong-*" >&2
  exit 1
fi

Overlay/overlay.py rebase "$upstream"
if [[ -n "$(git status --porcelain -- Overlay/Patches)" ]]; then
  git add -A Overlay/Patches
  git commit -qm "Refresh the overlay's patches for upstream $short"
fi
Overlay/overlay.py apply
[[ "${1:-}" != "--build" ]] || Overlay/build.sh gateway ios test
