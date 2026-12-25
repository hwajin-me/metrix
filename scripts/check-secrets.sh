#!/bin/bash
# Fails when a tracked file holds what looks like a secret. Prints only where,
# never what. `--test` checks the patterns themselves.
set -euo pipefail

patterns=(
  '-----BEGIN ([A-Z]+ )*PRIVATE KEY-----'
  'gh[pousr]_[A-Za-z0-9]{36}'
  'github_pat_[A-Za-z0-9_]{60}'
  'AKIA[0-9A-Z]{16}'
  'xox[abprs]-[A-Za-z0-9-]{20}'
  'AIza[A-Za-z0-9_-]{35}'
  'sk-[A-Za-z0-9_-]{32}'
  'syt_[A-Za-z0-9+/=]+_[A-Za-z]{20}_[A-Za-z0-9]{6}'
  'DEVELOPMENT_TEAM *= *"?[A-Z0-9]{10}"?;'
)
expression=$(IFS='|'; echo "${patterns[*]}")
files='(^|/)(Secrets\.xcconfig|[^/]*\.(p8|p12|pem|mobileprovision|provisionprofile))$'

if [[ "${1:-}" == --test ]]; then
  many() { printf "%0.s$1" $(seq "$2"); }
  for secret in "-----BEGIN PRIVATE"" KEY-----" "-----BEGIN RSA PRIVATE"" KEY-----" "ghp_$(many a 36)" \
    "github_pat_$(many a 60)" "AKIA$(many A 16)" "xoxb-$(many 1 20)" "AIza$(many a 35)" "sk-$(many a 32)" \
    "syt_dXNlcg_$(many a 20)_abc123" "DEVELOPMENT_TEAM"" = $(many A 10);"; do
    grep -qE -e "$expression" <<< "$secret" || { echo "not found: ${secret:0:8}…"; exit 1; }
  done
  for path in Secrets.xcconfig keys/AuthKey.p8; do grep -qE "$files" <<< "$path"; done
  for harmless in 'DEVELOPMENT_TEAM = "";' 'DEVELOPMENT_TEAM = $(TEAM);' 'let token = "syt_example"'; do
    ! grep -qE -e "$expression" <<< "$harmless" || { echo "false alarm: $harmless"; exit 1; }
  done
  ! grep -qE "$files" <<< Secrets.xcconfig.example
  echo "Secret patterns tests passed"
  exit
fi

found=0
if git ls-files | grep -E "$files"; then found=1; fi
if git grep -nIE -e "$expression" | cut -d: -f1,2 | grep .; then found=1; fi
if ((found)); then echo "The files above look as if they hold a secret." >&2; exit 1; fi
echo "No secrets found"
