#!/bin/zsh
set -eu
cd "${CI_PRIMARY_REPOSITORY_PATH:?Missing checkout path}"
: "${CI_TEAM_ID:?Missing Xcode Cloud team}"
[[ "$CI_TEAM_ID" =~ ^[A-Za-z0-9]+$ ]] || exit 1
if [[ -e Secrets.xcconfig ]]; then
  echo 'Keeping existing Secrets.xcconfig'
else
  sed "s/your_team_id_here/$CI_TEAM_ID/" Secrets.xcconfig.example > Secrets.xcconfig
fi
