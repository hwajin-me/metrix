#!/bin/bash
# Usage: index-scale.sh dedicated-simulator-udid [--million]
# Requires an installed Debug simulator build. Run only on a signed-out QA simulator.
set -euo pipefail
sim=${1:?Pass a dedicated simulator UDID}
bundle=us.myong.metrix
data=$(xcrun simctl get_app_container "$sim" "$bundle" data)
report="$data/tmp/metrix-scale.txt"
output=$(mktemp -d "${TMPDIR:-/tmp}/metrix-scale.XXXXXXXX")
echo "Results in $output"
touch "$output/start"
args=(-metrix-index-scale)
if [[ ${2:-} == --million ]]; then args+=(-million); fi
pid=$(xcrun simctl launch --terminate-running-process "$sim" "$bundle" "${args[@]}" | awk '{print $NF}')
for ((i=0;i<3600;i++)); do
    ps -p "$pid" -o %cpu=,rss= >> "$output/samples.txt" || break
    if [[ "$report" -nt "$output/start" ]] && grep -Eq '^(PASS|FAIL) ' "$report"; then
        cp "$report" "$output/report.txt"
        cat "$output/report.txt"
        grep -q '^PASS ' "$output/report.txt"
        exit $?
    fi
    sleep 0.25
done
if [[ "$report" -nt "$output/start" ]]; then tail -3 "$report"; fi
echo "Simulator workload stopped or timed out" >&2
exit 1
