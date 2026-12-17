#!/usr/bin/env bash
# scripts/release.sh: archive the App Store builds, signed with DEVELOPMENT_TEAM.
#
#   scripts/release.sh [ios] [mac]             archive and export (default: both)
#   scripts/release.sh [ios] [mac] --upload    and send them to App Store Connect
#
# The version is the VERSION file; each run numbers its build with the time
# (UTC, to the second), so every upload is newer than the last. BUILD_NUMBER overrides it.
# DEVELOPMENT_TEAM comes from the environment or Secrets.xcconfig. Signing is
# automatic: Xcode, signed in to the team's account, makes the certificates
# and profiles it needs. Uploading needs the app record in App Store Connect
# first (docs/AppStore.md). Outputs go to .release/.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

upload=false targets=()
for arg in "$@"; do
  case "$arg" in
    --upload) upload=true ;;
    ios|mac) targets+=("$arg") ;;
    *) sed -n '2,13p' "${BASH_SOURCE[0]}"; exit 2 ;;
  esac
done
[[ ${#targets[@]} -gt 0 ]] || targets=(ios mac)

[[ -f Secrets.xcconfig ]] || cp Secrets.xcconfig.example Secrets.xcconfig
team="${DEVELOPMENT_TEAM:-$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Secrets.xcconfig | tail -1)}"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "set DEVELOPMENT_TEAM (Secrets.xcconfig or the environment)" >&2; exit 1; }
version="$(tr -d '[:space:]' < VERSION)"
[[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "VERSION must look like 1.0.0" >&2; exit 1; }
build="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M%S)}"
[[ "$build" =~ ^[0-9]+$ ]] || { echo "BUILD_NUMBER must be a number" >&2; exit 1; }

command -v xcodegen >/dev/null || { echo "xcodegen is required: brew install xcodegen" >&2; exit 1; }
out="$PWD/.release/$version-$build"
[[ ! -e "$out" ]] || { echo "$out exists already; set another BUILD_NUMBER" >&2; exit 1; }
(cd iOS && xcodegen generate --quiet)
mkdir -p "$out"
destination="export"
! $upload || destination="upload"
cat > "$out/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$destination</string>
  <key>teamID</key><string>$team</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
PLIST

archive() { # name, then xcodebuild arguments
  local name="$1" log="$out/$1.log"
  shift
  echo "==> $name $version ($build)"
  xcodebuild archive "$@" -configuration Release -archivePath "$out/$name.xcarchive" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" > "$log" 2>&1 \
    || { grep -E ': error: |^error: ' "$log" | sort -u | tail -20 >&2 || true; echo "the log is $log" >&2; exit 1; }
  # The system's tools first: packaging runs /usr/bin/rsync, which fails when
  # it finds another rsync (Homebrew's) on the PATH to talk to.
  PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH" xcodebuild -exportArchive -archivePath "$out/$name.xcarchive" -exportPath "$out/$name" \
    -exportOptionsPlist "$out/ExportOptions.plist" -allowProvisioningUpdates > "$out/$name-export.log" 2>&1 \
    || { grep -E 'error|Error' "$out/$name-export.log" | sort -u | tail -20 >&2 || true; echo "the log is $out/$name-export.log" >&2; exit 1; }
  echo "$name: $destination done ($out/$name)"
}

for target in "${targets[@]}"; do
  case "$target" in
    ios) archive ios -project iOS/MetrixMobile.xcodeproj -scheme Metrix -destination 'generic/platform=iOS' ;;
    mac) archive mac -project Metrix.xcodeproj -scheme Metrix -destination 'generic/platform=macOS' ;;
  esac
done
