#!/usr/bin/env bash
# scripts/release.sh: archive the App Store builds, signed with DEVELOPMENT_TEAM.
#
#   scripts/release.sh [ios] [mac] --numbers   preview versions without reserving
#   scripts/release.sh [ios] [mac]             archive and export (default: both)
#   scripts/release.sh [ios] [mac] --upload    and send them to App Store Connect
#   scripts/release.sh [ios] [mac] --internal  upload for TestFlight internal
#                                              testing only: no review, and
#                                              never usable for external testers
#                                              or the App Store
#
# The version is the VERSION file. Each run takes the build number after the one
# in BUILD_NUMBER and writes it back there; a new VERSION starts again at 1.
# BUILD_NUMBER=n overrides it: not lower than the last; equal retries one platform under the same number.
# DEVELOPMENT_TEAM comes from the environment or Secrets.xcconfig. Signing is
# automatic: Xcode, signed in to the team's account, makes the certificates
# and profiles it needs. Uploading needs the app record in App Store Connect
# first. Outputs go to .release/.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

upload=false internal=false preview=false archive_only=false targets=()
xcode_auth=()
if [[ -n "${ASC_KEY_PATH:-}" ]]; then
  xcode_auth=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "${ASC_KEY_ID:?}" -authenticationKeyIssuerID "${ASC_ISSUER_ID:?}")
fi
for arg in "$@"; do
  case "$arg" in
    --numbers) preview=true ;;
    --archive-only) archive_only=true ;;
    --upload) upload=true ;;
    --internal) upload=true internal=true ;;
    ios|mac) targets+=("$arg") ;;
    *) sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 2 ;;
  esac
done
[[ ${#targets[@]} -gt 0 ]] || targets=(ios mac)

version="$(tr -d '[:space:]' < VERSION)"
[[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "VERSION must look like 1.0.0" >&2; exit 1; }
last_file=BUILD_NUMBER
[[ -f "$last_file" ]] || { echo "BUILD_NUMBER is missing: it holds the last build number used" >&2; exit 1; }
last="$(tr -d '[:space:]' < "$last_file")"
[[ "$last" =~ ^[0-9]+$ ]] || { echo "BUILD_NUMBER file must hold digits only, not '$last'" >&2; exit 1; }
last=$((10#$last))
# MAC_BUILD_BASE records the last Mac integer, current marketing version,
# and release sequence that reserved it. Legacy two-field records hold the
# first component of a dotted version, so always advance on first Mac use.
read -r mac_number base_version mac_sequence < MAC_BUILD_BASE || true
[[ "$mac_number" =~ ^[1-9][0-9]{0,17}$ && -n "$base_version" && "$mac_sequence" =~ ^[0-9]*$ ]] || {
  echo "Invalid MAC_BUILD_BASE" >&2; exit 1;
}
save_mac=false
if [[ "$base_version" != "$version" ]]; then
  save_mac=true
  mac_sequence=0
  last=0
fi
if [[ -n "${BUILD_NUMBER:-}" ]]; then
  build="$BUILD_NUMBER"
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "BUILD_NUMBER must be a number" >&2; exit 1; }
  build=$((10#$build))
  (( build >= last )) || { echo "BUILD_NUMBER $build is lower than the last build, $last" >&2; exit 1; }
else
  build=$((last + 1))
fi

for target in "${targets[@]}"; do
  if [[ "$target" == mac && "$mac_sequence" != "$build" ]]; then
    mac_number=$((mac_number + 1))
    mac_sequence="$build"
    save_mac=true
  fi
done
if $preview; then
  for target in "${targets[@]}"; do
    number="$build"
    [[ "$target" != mac ]] || number="$mac_number"
    echo "$target $version ($number)"
  done
  exit 0
fi
[[ -f Secrets.xcconfig ]] || cp Secrets.xcconfig.example Secrets.xcconfig
team="${DEVELOPMENT_TEAM:-$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Secrets.xcconfig | tail -1)}"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "set DEVELOPMENT_TEAM (Secrets.xcconfig or the environment)" >&2; exit 1; }
out="$PWD/.release/$version-$build"
for target in "${targets[@]}"; do
  [[ ! -e "$out/$target.xcarchive" ]] || { echo "$out/$target.xcarchive exists already; remove it to retry" >&2; exit 1; }
done
mkdir -p "$out"
destination="export"
! $upload || destination="upload"
if $archive_only && $upload; then echo "--archive-only cannot upload" >&2; exit 1; fi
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

# Packages are kept here rather than in Xcode's DerivedData, which tools that
# free disk space empty: a prebuilt framework gone from there is not fetched
# again while Xcode's record still lists it.
packages="$PWD/.release/SourcePackages"
resolve_packages() {
  mkdir -p "$packages"
  xcodebuild -resolvePackageDependencies -project Metrix.xcodeproj -scheme Metrix \
    -clonedSourcePackagesDirPath "$packages" > "$packages.log" 2>&1 \
    || { tail -20 "$packages.log" >&2; echo "the log is $packages.log" >&2; exit 1; }
}
missing_artifacts() { # prints the prebuilt frameworks the record lists but the disk lacks
  python3 - "$packages" <<'PY'
import json, os, sys
root = sys.argv[1]
try:
    state = json.load(open(os.path.join(root, "workspace-state.json")))
except OSError:
    sys.exit()
for artifact in state["object"].get("artifacts", []):
    path = artifact.get("path", "")
    if path and not os.path.exists(path):
        print(path)
PY
}
resolve_packages
if [[ -n "$(missing_artifacts)" ]]; then
  echo "  prebuilt frameworks missing; fetching them again"
  rm -rf "$packages/artifacts" "$packages/workspace-state.json"
  resolve_packages
  [[ -z "$(missing_artifacts)" ]] || { missing_artifacts >&2; echo "prebuilt frameworks still missing" >&2; exit 1; }
fi

export_archive() {
  local log="$3-export.log"
  PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH" xcodebuild -exportArchive -archivePath "$out/$1.xcarchive" -exportPath "$3" \
    -exportOptionsPlist "$2" -allowProvisioningUpdates ${xcode_auth[@]+"${xcode_auth[@]}"} > "$log" 2>&1 \
    || { grep -E 'error|Error' "$log" | sort -u | tail -20 >&2 || true; echo "the log is $log" >&2; exit 1; }
}

archive() { # name, then xcodebuild arguments
  local name="$1" log="$out/$1.log" number="$build"
  shift
  [[ "$name" != mac ]] || number="$mac_number"
  if [[ "$name" == ios ]]; then
    set -- "$@" METRIX_APNS_ENVIRONMENT=production
  fi
  echo "==> $name $version ($number)"
  xcodebuild archive "$@" -configuration Release -archivePath "$out/$name.xcarchive" \
    -allowProvisioningUpdates ${xcode_auth[@]+"${xcode_auth[@]}"} -clonedSourcePackagesDirPath "$packages" DEVELOPMENT_TEAM="$team" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$number" > "$log" 2>&1 \
    || {
      if grep -qE 'errSecInternalComponent|User interaction is not allowed' "$log"; then
        echo "Code signing failed. Check the login keychain and approve signing locally if prompted." >&2
        echo "After resolving signing, retry the same version with BUILD_NUMBER=$build." >&2
      fi
      grep -E ': error: |^error: |^Command .* failed' "$log" | sort -u | tail -20 >&2 || true
      echo "the log is $log" >&2
      exit 1
    }
  symbolize "$out/$name.xcarchive"
  if $archive_only; then return; fi
  # The system's tools first: packaging runs /usr/bin/rsync, which fails when
  # it finds another rsync (Homebrew's) on the PATH to talk to.
  if [[ "$name" == ios ]]; then
    # Archive signing can be developmental. Check the re-signed local export.
    cp "$out/ExportOptions.plist" "$out/VerifyOptions.plist"
    /usr/bin/plutil -replace destination -string export "$out/VerifyOptions.plist"
    export_archive ios "$out/VerifyOptions.plist" "$out/ios"
    local packages=("$out/ios/"*.ipa)
    [[ ${#packages[@]} == 1 && -f "${packages[0]}" ]] || { echo "Expected one exported IPA" >&2; exit 1; }
    python3 scripts/verify-ios-push.py "${packages[0]}" --topic "${APNS_TOPIC:-us.myong.metrix}"
    if $upload; then
      export_archive ios "$out/ExportOptions.plist" "$out/ios-upload"
    fi
  else
    export_archive "$name" "$out/ExportOptions.plist" "$out/$name"
  fi
  echo "$name: $destination done ($out/$name)"
}

# Record the number before the first archive, so it is never used twice.
changed=false
if [[ "$build" != "$last" ]]; then
  printf '%s\n' "$build" > "BUILD_NUMBER.$$.tmp"
  mv "BUILD_NUMBER.$$.tmp" "$last_file"
  changed=true
fi
if $save_mac; then
  printf '%s %s %s\n' "$mac_number" "$version" "$mac_sequence" > "MAC_BUILD_BASE.$$.tmp"
  mv "MAC_BUILD_BASE.$$.tmp" MAC_BUILD_BASE
  changed=true
fi

for target in "${targets[@]}"; do
  case "$target" in
    ios) archive ios -project Metrix.xcodeproj -scheme 'Metrix iOS' -destination 'generic/platform=iOS' ;;
    mac) archive mac -project Metrix.xcodeproj -scheme Metrix -destination 'generic/platform=macOS' ;;
  esac
done

if $changed; then echo "build number $build used: commit BUILD_NUMBER and MAC_BUILD_BASE with this release"; fi
