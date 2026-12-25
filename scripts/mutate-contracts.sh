#!/bin/bash
# Breaks a few contract rules, one at a time, in a temporary copy, and checks
# that the test named for each fails. A test that still passes proves nothing.
#
#   scripts/mutate-contracts.sh            all of them
#   scripts/mutate-contracts.sh wake heat  only these
#
# PACKAGES=<SourcePackages of a build> saves fetching the packages again.
# Takes some minutes for each rule, so it does not run in CI.
set -euo pipefail

# name | file | rule in the code | broken rule | test
rules=(
  'outage|RelayKit/Services/SyncDiagnostics.swift|guard since == nil else { return }||SyncManagerTests/onlyTheFirstReasonOfAnOutageCounts()'
  'answer|RelayKit/Services/SyncManager.swift|case .settingUp, .recovering, .running: true|case .initial, .settingUp, .recovering, .running: true|SyncManagerTests/onlyStatesAfterAnAnswerCount()'
  'wake|RelayKit/Services/SyncDiagnostics.swift|reason != .wake \|\| tries > 1 \|\| lasting > 10|true|SessionFiguresTests/wakingIsAnOutageOnlyWhenTheFirstTryFails()'
  'lock|RelayKit/Services/ScreenAttendance.swift|func lock() { isLocked = true }|func lock() {}|ScreenAttendanceTests/nobodySeesALockedScreen()'
  'home|RelayKit/Call/ApiLink.swift|host.lowercased() == name, ||ApiTunnelTests/onlyTheHomeserverItself()'
  'repeat|RelayKit/Services/RepeatedEvents.swift|in messages.indices.reversed() where|in messages.indices where|RepeatedEventsTests/anEventIsShownOnce()'
  'heat|RelayKit/Services/SystemConditions.swift|mayPrefetch: Bool { !isDataLow \&\& !isHot }|mayPrefetch: Bool { !isDataLow }|SystemConditionsTests/aHotDeviceWorksLess()'
  'read|RelayKit/Services/MatrixService.swift|mark.map { newest > $0 } ?? true|mark.map { newest > $0 } ?? false|WaitingReceiptTests/newerMessagesAreNotTakenForRead()'
)

# A misspelled one must not pass for tested.
for name in "$@"; do
  printf '%s\n' "${rules[@]}" | grep -q "^$name|" || { echo "No such rule: $name" >&2; exit 2; }
done

root=$(cd "$(dirname "$0")/.." && pwd)
copy=$(mktemp -d "${TMPDIR:-/tmp}/metrix-mutations.XXXXXX")
app=us.myong.mutation
# The system keeps the settings of the app under test in ~/Library/Preferences
# all the same: they go again, unless there were some before.
settings=$HOME/Library/Preferences/$app.plist
made=; [[ -e $settings ]] || made=1
clean() {
  rm -rf "$copy"
  if [[ -n $made ]]; then defaults delete "$app" >/dev/null 2>&1 || true; rm -f "$settings"; fi
}
trap clean EXIT
# What git knows, and new files; never build products or secrets.
(cd "$root" && git ls-files -z --cached --others --exclude-standard | tar --null -T - -cf -) | tar -xf - -C "$copy"
cp "$root/Secrets.xcconfig.example" "$copy/Secrets.xcconfig"
if [[ -n "${PACKAGES:-}" ]]; then mkdir "$copy/dd" && cp -Rc "$PACKAGES" "$copy/dd/SourcePackages"; fi

xcode() {
  (cd "$copy" && xcodebuild "$1" -scheme Metrix -destination platform=macOS,arch=arm64 -derivedDataPath dd \
    -disableAutomaticPackageResolution -skipMacroValidation -skipPackagePluginValidation -jobs "${JOBS:-4}" \
    CODE_SIGNING_ALLOWED=NO BUNDLE_ID_PREFIX="$app" "${@:2}") >"$copy/log" 2>&1
}

# Prints "passed failed" for one test.
run() {
  rm -rf "$copy/result.xcresult"
  # The app under test is not sandboxed here: its files go into the copy.
  mkdir -p "$copy/home/Library"
  TEST_RUNNER_CFFIXED_USER_HOME="$copy/home" xcode test-without-building -only-testing:"MetrixTests/$1" -resultBundlePath "$copy/result.xcresult" || true
  xcrun xcresulttool get test-results summary --path "$copy/result.xcresult" |
    python3 -c 'import json, sys; d = json.load(sys.stdin); print(d["passedTests"], d["failedTests"])'
}

# Fails unless the rule stands in the file exactly once.
replace() {
  python3 - "$copy/$1" "$2" "$3" <<'PY'
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
if text.count(old) != 1:
    sys.exit(f"{path}: {text.count(old)} times: {old}")
open(path, "w").write(text.replace(old, new))
PY
}

chosen=()
for rule in "${rules[@]}"; do
  name=${rule%%|*}
  if [[ $# -eq 0 || " $* " == *" $name "* ]]; then chosen+=("$rule"); fi
done

echo "Building the copy as it is"
xcode build-for-testing || { grep -a ' error: ' "$copy/log" | head -5 >&2; exit 1; }

survived=0
for rule in "${chosen[@]}"; do
  # A bar or an ampersand of the code is escaped in the list.
  IFS=$'\x1f' read -r name file old new test <<<"$(sed -e $'s/\\\\|/\x1e/g' -e $'s/|/\x1f/g' -e $'s/\x1e/|/g' -e 's/\\&/\&/g' <<<"$rule")"
  result=$(run "$test")
  [[ $result == "1 0" ]] || { echo "BAD   $name: $test does not pass to begin with ($result)"; survived=1; continue; }
  cp "$copy/$file" "$copy/before"
  replace "$file" "$old" "$new"
  if xcode build-for-testing; then
    result=$(run "$test")
    if [[ $result == "0 1" ]]; then echo "ok    $name: $test fails"
    else echo "ALIVE $name: $test does not notice ($result)"; survived=1; fi
  else echo "BAD   $name: the broken rule does not compile"; survived=1; fi
  cp "$copy/before" "$copy/$file"
done
exit $survived
