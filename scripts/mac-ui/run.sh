#!/bin/bash
# Run against a Debug build with METRIX_TEST_SAMPLE_DATA support.
set -euo pipefail
app=$(cd "${1:?Pass the Debug Metrix.app path}" && pwd)
test -f "$app/Contents/MacOS/Metrix.debug.dylib"
cd "$(dirname "$0")"
out=$(mktemp -d "${TMPDIR:-/tmp}/metrix-mac-qa.XXXXXXXX")
echo "UI results in $out"
cp -R Host UITests project.yml "$out/"
cd "$out"
python3 - "$app" <<'PY'
import json, sys
with open("UITests/QAApp.swift", "w") as output:
    output.write("enum QAApp { static let path = " + json.dumps(sys.argv[1], ensure_ascii=False) + " }\n")
PY
xcodegen generate
xcodebuild test -project MetrixQA.xcodeproj -scheme MetrixQA -destination platform=macOS \
    -parallel-testing-enabled NO -derivedDataPath "$out/DD" -resultBundlePath "$out/Menu.xcresult"
