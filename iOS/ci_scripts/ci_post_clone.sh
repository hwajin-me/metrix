#!/bin/zsh
set -eu
cd "${CI_PRIMARY_REPOSITORY_PATH:?Missing checkout path}"
./ci_scripts/ci_post_clone.sh
cd iOS
if ! command -v xcodegen >/dev/null; then
  HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen
fi
xcodegen generate
