#!/bin/bash
# Exercise reservation and retry in a temporary checkout. Never invoke Xcode or upload.
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d "${TMPDIR:-/tmp}/metrix-version-test.XXXXXXXX")
trap 'rm -rf "$temp"' EXIT
mkdir "$temp/scripts"
cp scripts/release.sh "$temp/scripts/"
cd "$temp"
printf '1.0.2\n' > VERSION
printf '11\n' > BUILD_NUMBER
printf '20261217104004 1.0.2\n' > MAC_BUILD_BASE
touch Secrets.xcconfig
export DEVELOPMENT_TEAM=TESTTEAM00
unset BUILD_NUMBER
export PATH="$temp:$PATH"
cat >xcodebuild <<'MOCK'
#!/bin/bash
# Packages resolve; an archive fails once its arguments are kept.
[[ "$1" != -resolvePackageDependencies ]] || exit 0
printf '%s\n' "$@" > args
exit 45
MOCK
chmod +x xcodebuild
expect() { [[ "$(bash scripts/release.sh --numbers "$1")" == "$1 $(cat VERSION) ($2)" ]]; }
reserve() {
  if bash scripts/release.sh "$1" >/dev/null 2>&1; then exit 1; fi
  grep -qx "CURRENT_PROJECT_VERSION=$2" args
}
expect ios 12
expect mac 20261217104005
[[ $(cat BUILD_NUMBER) == 11 && ! -d .release ]]
reserve ios 12
BUILD_NUMBER=12 reserve mac 20261217104005
BUILD_NUMBER=12 expect mac 20261217104005
expect mac 20261217104006
if BUILD_NUMBER=11 bash scripts/release.sh --numbers mac 2>/dev/null; then exit 1; fi
printf '1.1.0\n' > VERSION
expect ios 1
reserve ios 1
BUILD_NUMBER=1 reserve mac 20261217104006
expect mac 20261217104007
echo 'Release numbering tests passed'
