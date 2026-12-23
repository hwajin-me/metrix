#!/usr/bin/env bash
# scripts/release-mac.sh: the Mac app for download, outside the App Store.
#
#   scripts/release-mac.sh             sign with Developer ID, notarize, staple, zip
#   scripts/release-mac.sh --draft     and put it in a draft GitHub release
#   scripts/release-mac.sh --publish   and make that release public
#
# Takes the Mac archive that scripts/release.sh made for the version in VERSION
# and BUILD_NUMBER, so the download is the same build as on TestFlight. A run
# that stopped while Apple was checking picks up where it was. Notarizing goes
# through the account signed in to Xcode: no password or key is kept here.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

release=none
case "${1:-}" in
  "") ;;
  --draft) release=draft ;;
  --publish) release=public ;;
  *) sed -n '2,12p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac

version="$(tr -d '[:space:]' < VERSION)"
build="$(tr -d '[:space:]' < BUILD_NUMBER)"
out="$PWD/.release/$version-$build"
archive="$out/mac.xcarchive"
[[ -d "$archive" ]] || { echo "$archive is missing: run scripts/release.sh mac first" >&2; exit 1; }
team="${DEVELOPMENT_TEAM:-$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Secrets.xcconfig | tail -1)}"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "set DEVELOPMENT_TEAM (Secrets.xcconfig or the environment)" >&2; exit 1; }
if [[ "$release" != none ]]; then
  # Keep distributed builds tied to reviewed sources on main.
  [[ -z "$(git status --porcelain)" ]] || { echo "commit the changes first" >&2; exit 1; }
  git fetch -q origin main
  git merge-base --is-ancestor HEAD origin/main || { echo "push main first" >&2; exit 1; }
fi

# A copy: exporting records the submission in the archive.
direct="$out/direct" log="$out/direct.log"
mkdir -p "$direct"
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
if [[ ! -e "$direct/submitted" ]]; then
  rm -rf "$direct/Metrix.xcarchive"
  cp -cR "$archive" "$direct/Metrix.xcarchive"
  cat > "$direct/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$team</string>
  <key>signingStyle</key><string>automatic</string>
</dict>
</plist>
PLIST
  echo "==> signing and sending $version ($build) to Apple's notary service"
  xcodebuild -exportArchive -archivePath "$direct/Metrix.xcarchive" -exportPath "$direct/upload" \
    -exportOptionsPlist "$direct/ExportOptions.plist" -allowProvisioningUpdates > "$log" 2>&1 \
    || { grep -E 'error|Error' "$log" | sort -u | tail -20 >&2 || true; echo "the log is $log" >&2; exit 1; }
  touch "$direct/submitted"
fi

echo "==> waiting for the notary service"
app="$direct/app/Metrix.app"
tries=0
until [[ -d "$app" ]]; do
  rm -rf "$direct/app"
  if xcodebuild -exportNotarizedApp -archivePath "$direct/Metrix.xcarchive" -exportPath "$direct/app" > "$log" 2>&1; then
    [[ -d "$app" ]] || { echo "no app was exported; the log is $log" >&2; exit 1; }
    break
  fi
  if grep -qiE 'rejected|invalid' "$log"; then
    tail -20 "$log" >&2; echo "remove $direct/submitted to send it again" >&2; exit 1
  fi
  tries=$((tries + 1))
  (( tries < 60 )) || { tail -5 "$log" >&2; echo "not ready yet; run this again later" >&2; exit 1; }
  sleep 30
done

codesign --verify --deep --strict "$app"
codesign -dv --verbose=2 "$app" 2>&1 | grep '^Authority=Developer ID Application' >/dev/null || { echo "not signed with Developer ID" >&2; exit 1; }
xcrun stapler validate -q "$app" || { echo "no notarization ticket on the app" >&2; exit 1; }
spctl --assess --type execute "$app" || { echo "Gatekeeper refuses the app" >&2; exit 1; }

app_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")
[[ "$app_build" =~ ^[0-9]+$ ]] || { echo "Invalid signed app build number" >&2; exit 1; }
zip="$direct/Metrix-$version-$app_build.zip"
rm -f "$zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
(cd "$direct" && shasum -a 256 "$(basename "$zip")" > "$(basename "$zip").sha256")
echo "mac: signed, notarized and stapled ($zip)"

[[ "$release" != none ]] || exit 0
repo=hwajin-me/homebrew-tap
tag="metrix-v$version-$app_build"
if draft=$(gh release view "$tag" --repo "$repo" --json isDraft --jq .isDraft 2>/dev/null); then
  [[ "$draft" == true ]] || { echo "$tag is already published" >&2; exit 1; }
else
  gh release create "$tag" --repo "$repo" --draft --title "Metrix $version ($app_build)" --notes-file "${NOTES_FILE:?Set NOTES_FILE to the Metrix release notes}"
fi
gh release upload "$tag" --repo "$repo" "$zip" "$zip.sha256" --clobber
[[ "$release" != public ]] || gh release edit "$tag" --repo "$repo" --draft=false --latest=false
gh release view "$tag" --repo "$repo" --json url,isDraft --jq '"\(.url) draft=\(.isDraft)"'
