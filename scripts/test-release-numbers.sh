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

# Exercise the iOS upload gate offline. The temporary copy calls only this stub,
# including during export, where release.sh normally puts system tools first.
sed -i '' 's/xcodebuild /"$PWD\/mock-export" /g' scripts/release.sh
cat >mock-export <<'MOCK'
#!/bin/bash
set -eu
step="$1"
shift
case "$step" in
  -resolvePackageDependencies) exit 0 ;;
  archive)
    printf '%s\n' "$@" | grep -qx METRIX_APNS_ENVIRONMENT=production
    while [[ "$1" != -archivePath ]]; do shift; done
    mkdir -p "$2/Products"
    ;;
  -exportArchive)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -exportPath) path="$2"; shift ;;
        -exportOptionsPlist) options="$2"; shift ;;
      esac
      shift
    done
    dest=$(/usr/bin/plutil -extract destination raw "$options")
    echo "$dest" >> order
    mkdir -p "$path"
    if [[ "$dest" == export ]]; then touch "$path/Metrix.ipa"; fi
    ;;
  *) exit 99 ;;
esac
MOCK
chmod +x mock-export
cat > scripts/verify-ios-push.py <<'PY'
from pathlib import Path
import os, sys
assert Path(sys.argv[1]).is_file()
with open("order", "a") as f:
    f.write("verify\n")
sys.exit(int(os.environ["VERIFY_STATUS"]))
PY
if VERIFY_STATUS=1 bash scripts/release.sh ios --upload >/dev/null 2>&1; then exit 1; fi
[[ "$(cat order)" == $'export\nverify' ]]
: >order
VERIFY_STATUS=0 bash scripts/release.sh ios --internal >/dev/null
[[ "$(cat order)" == $'export\nverify\nupload' ]]
echo 'Offline iOS export gate tests passed'
