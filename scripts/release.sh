#!/usr/bin/env bash
# scripts/release.sh: archive the App Store builds, signed with DEVELOPMENT_TEAM.
#
#   scripts/release.sh [ios] [mac]             archive and export (default: both)
#   scripts/release.sh [ios] [mac] --upload    and send them to App Store Connect
#   scripts/release.sh [ios] [mac] --internal  upload for TestFlight internal
#                                              testing only: no review, and
#                                              never usable for external testers
#                                              or the App Store
#
# The version is the VERSION file; each run numbers its build with the time
# (UTC, to the second), so every upload is newer than the last. BUILD_NUMBER overrides it.
# DEVELOPMENT_TEAM comes from the environment or Secrets.xcconfig. Signing is
# automatic: Xcode, signed in to the team's account, makes the certificates
# and profiles it needs. Uploading needs the app record in App Store Connect
# first (docs/AppStore.md). Outputs go to .release/.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

upload=false internal=false targets=()
for arg in "$@"; do
  case "$arg" in
    --upload) upload=true ;;
    --internal) upload=true internal=true ;;
    ios|mac) targets+=("$arg") ;;
    *) sed -n '2,16p' "${BASH_SOURCE[0]}"; exit 2 ;;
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
  <key>testFlightInternalTestingOnly</key><$internal/>
</dict>
</plist>
PLIST

# Prebuilt frameworks (LiveKit's WebRTC and UniFFI) ship stripped and without
# dSYMs, so the export cannot upload symbols for them. Make one from each
# binary: no line numbers, but the symbol table, under the binary's UUIDs, so
# crash reports name the functions.
symbolize() { # archive
  local dsyms="$1/dSYMs" have list fw bin uuids missing out
  mkdir -p "$dsyms"
  have="$(find "$dsyms" -path '*/Contents/Resources/DWARF/*' -type f -exec dwarfdump --uuid {} + | awk '{print $2}')" \
    || { echo "  warning: could not read the archive's dSYMs; not adding any" >&2; return 0; }
  list="$(mktemp)"
  find "$1/Products" -name '*.framework' -type d -print0 > "$list" \
    || { echo "  warning: could not list the archive's frameworks; not adding dSYMs" >&2; rm -f "$list"; return 0; }
  while IFS= read -r -d '' fw; do
    bin="$fw/$(basename "$fw" .framework)"
    [[ -f "$bin" ]] || continue
    uuids="$(dwarfdump --uuid "$bin" | awk '{print $2}')" && [[ -n "$uuids" ]] \
      || { echo "  warning: no UUID in $bin" >&2; continue; }
    missing="$(grep -cvxF -f <(printf '%s\n' "$have") <<<"$uuids" || true)"
    (( missing > 0 )) || continue
    # Only binaries with no symbols at all: a partly covered one keeps what Xcode made.
    if (( missing < $(wc -l <<<"$uuids") )); then
      echo "  warning: $(basename "$fw") has symbols for some architectures only; left alone" >&2
      continue
    fi
    out="$dsyms/$(basename "$fw").dSYM"
    [[ ! -e "$out" ]] || out="$dsyms/$(basename "$fw" .framework)-$(head -1 <<<"$uuids").framework.dSYM"
    [[ ! -e "$out" ]] || { echo "  warning: $out exists; no dSYM made for $(basename "$fw")" >&2; continue; }
    if dsymutil "$bin" -o "$out" 2>/dev/null \
      && [[ "$(dwarfdump --uuid "$out" | awk '{print $2}' | sort)" == "$(sort <<<"$uuids")" ]]; then
      echo "  made a dSYM for $(basename "$fw")"
    else
      rm -rf "$out"
      echo "  warning: no dSYM for $(basename "$fw"); its crashes stay unsymbolicated" >&2
    fi
  done < "$list"
  rm -f "$list"
}

archive() { # name, then xcodebuild arguments
  local name="$1" log="$out/$1.log"
  shift
  echo "==> $name $version ($build)"
  xcodebuild archive "$@" -configuration Release -archivePath "$out/$name.xcarchive" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" > "$log" 2>&1 \
    || { grep -E ': error: |^error: ' "$log" | sort -u | tail -20 >&2 || true; echo "the log is $log" >&2; exit 1; }
  symbolize "$out/$name.xcarchive"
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
