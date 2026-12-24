#!/bin/bash
# Use a dedicated signed-out simulator. Pass 'demo' for Release builds.
set -euo pipefail
cd "$(dirname "$0")"
sim=${1:?Pass a dedicated simulator UDID}
xcrun simctl get_app_container "$sim" us.myong.metrix app >/dev/null
if [[ $# == 1 || " $* " == *" testLocalVideoFixturePlayback "* ]]; then
    media="$(xcrun simctl get_app_container "$sim" us.myong.metrix data)/tmp/metrix-ui"
    mkdir -p "$media"
    cp "${METRIX_QA_VIDEO:-../../MetrixTests/Fixtures/located-rotated.mp4}" "$media/qa-video.mp4"
fi
out=$(mktemp -d "${TMPDIR:-/tmp}/metrix-ios-qa.XXXXXXXX")
echo "UI results in $out"
cp -R Host UITests project.yml "$out/"
cd "$out"
xcodegen generate
status=0
selection=(-only-testing:UITests/Flow)
if [[ ${2:-} == only ]]; then
    # 'only testName…': the named tests alone; 'Class/testName' for other classes.
    selection=()
    for name in "${@:3}"; do
        [[ $name == */* ]] && selection+=(-only-testing:UITests/"$name") || selection+=(-only-testing:UITests/Flow/"$name")
    done
elif [[ ${2:-} == tour ]]; then
    selection=(-only-testing:UITests/Tour)
elif [[ ${2:-} == load ]]; then
    selection=(-only-testing:UITests/Load)
elif [[ ${2:-} == demo ]]; then
    selection=(-only-testing:UITests/Flow/testDemoSendAndReset
               -only-testing:UITests/Flow/testDemoIsGoneAfterRelaunch)
fi
xcodebuild test -project MetrixQA.xcodeproj -scheme MetrixQA \
    -destination "platform=iOS Simulator,id=$sim" -parallel-testing-enabled NO \
    "${selection[@]}" \
    -jobs 4 -derivedDataPath "$out/Derived" -resultBundlePath "$out/ui.xcresult" || status=$?
xcrun xcresulttool export attachments --path "$out/ui.xcresult" --output-path "$out/screens"
exit "$status"
