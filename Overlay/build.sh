#!/usr/bin/env bash
# Overlay/build.sh: lay the overlay over upstream and build from the result.
#
#   Overlay/build.sh [ios] [mac] [gateway]   build those, unsigned (default: all)
#   Overlay/build.sh test                    the Mac build, then its unit tests
#   Overlay/build.sh prepare                 only make Overlay/.tree and its
#                                            projects, to open in Xcode:
#                                            Overlay/.tree/iOS/PlicMobile.xcodeproj
#                                            Overlay/.tree/Relay.xcodeproj
#   Overlay/build.sh open [mac]              make them and open iOS's (or the
#                                            Mac's) in Xcode. Upstream's own
#                                            Relay.xcodeproj has its bundle IDs.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
DERIVED="${DERIVED_DATA:-$PWD/.derived}"
LOGS="${LOG_DIR:-$DERIVED/logs}"
mkdir -p "$LOGS"

build() { # name, then xcodebuild arguments
  local name="$1" log="$LOGS/$1.log" status=0
  shift
  echo "==> $name"
  xcodebuild "$@" -derivedDataPath "$DERIVED/${name%%-*}" \
    -clonedSourcePackagesDirPath "$DERIVED/SourcePackages" \
    -skipPackagePluginValidation -skipMacroValidation \
    CODE_SIGNING_ALLOWED=NO > "$log" 2>&1 || status=$?
  grep -E '^/.*: error: |^error: |^xcodebuild: error|BUILD (SUCCEEDED|FAILED)|TEST .*(SUCCEEDED|FAILED)|Test run with|Executed .* tests' "$log" | sort -u | tail -40 || true
  if (( status )); then
    echo "$name failed; the log is $log" >&2
    tail -5 "$log" >&2
    exit "$status"
  fi
}

ios() {
  command -v xcodegen >/dev/null || { echo "xcodegen is required: brew install xcodegen" >&2; exit 1; }
  (cd .tree/iOS && xcodegen generate --quiet)
}

./overlay.py apply
entitle() { # entitlement, its value: true, or a string
  # Not PlistBuddy: the gateway is built on Linux as well.
  python3 - "$1" "$2" <<'PY'
import plistlib, sys
path, (key, value) = ".tree/Relay/Relay.entitlements", sys.argv[1:]
with open(path, "rb") as file:
    entitlements = plistlib.load(file)
entitlements[key] = True if value == "true" else value
with open(path, "wb") as file:
    plistlib.dump(entitlements, file)
PY
  # xcodegen writes the iOS app's from the project's description.
  key="$1" value="$2" perl -0pi -e \
    's/^( +)com\.apple\.developer\.usernotifications\.time-sensitive: true\n/$&$1$ENV{key}: $ENV{value}\n/m' .tree/iOS/project.yml
  grep -qF "$1: $2" .tree/iOS/project.yml || { echo "iOS/project.yml has no place for $1" >&2; exit 1; }
}
[[ "$(./overlay.py value CRITICAL_ALERTS)" != YES ]] \
  || entitle com.apple.developer.usernotifications.critical-alerts true
# shellcheck disable=SC2016 # Xcode fills these in.
[[ "$(./overlay.py value ICLOUD_SYNC)" != YES ]] \
  || entitle com.apple.developer.ubiquity-kvstore-identifier '$(TeamIdentifierPrefix)$(CFBundleIdentifier)'
[[ $# -gt 0 ]] || set -- ios mac gateway
for target in "$@"; do
  case "$target" in
    prepare) ios ;;
    open) ios
      if [[ "${2:-}" == mac ]]; then open .tree/Relay.xcodeproj; else open .tree/iOS/PlicMobile.xcodeproj; fi
      exit ;;
    ios) ios
      build ios -project .tree/iOS/PlicMobile.xcodeproj -scheme Plic \
        -destination 'generic/platform=iOS' -configuration Debug build ;;
    mac)
      build mac -project .tree/Relay.xcodeproj -scheme Relay \
        -destination 'generic/platform=macOS' -configuration Debug ARCHS=arm64 build ;;
    test)
      # Upstream's InMemoryMediaTests look for new files in the temporary and
      # cache folders. Unsigned, the app is not sandboxed and would walk all
      # of this Mac's caches, so it gets an empty home. The temporary folder
      # stays the Mac's: those tests fail if another app writes there just then.
      home="$(mktemp -d)"
      mkdir -p "$home/Library/Caches"
      export TEST_RUNNER_CFFIXED_USER_HOME="$home"
      build mac-test -project .tree/Relay.xcodeproj -scheme Relay \
        -destination 'platform=macOS' -configuration Debug test ;;
    gateway)
      echo "==> gateway"
      (cd .tree/push-gateway && npm test --silent > "$LOGS/gateway.log" 2>&1) \
        || { tail -40 "$LOGS/gateway.log" >&2; exit 1; }
      echo "gateway tests pass" ;;
    *) sed -n '2,14p' "${BASH_SOURCE[0]}"; exit 2 ;;
  esac
done
