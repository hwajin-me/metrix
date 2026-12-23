#!/bin/bash
# Synthetic message data, isolated defaults, and the actual shared Focus implementation.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/metrix-focus.XXXXXXXX")
trap 'rm -f "$work/main.swift" "$work/bench"; rmdir "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation

MainActor.assumeIsolated {
    let suite = "MetrixPerf-" + UUID().uuidString
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    let owner = "@me:t"
    let list = FocusAudience(owner: owner, name: "bench", senders: Set((0..<1000).map { "@user\($0):t" }))
    let phrase = FocusAudience.Conditions(senders: nil, phrase: "urgent", silence: false)
    let body = String(repeating: "a", count: 8192) + " URGENT"

    func bench(_ label: String, _ n: Int, expected: Int, _ check: () -> Bool) {
        var times = [Double]()
        var count = 0
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<n { if check() { count += 1 } }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        precondition(count == expected, label)
        print(label, n, String(format: "%.2f ms", times.sorted()[1]), count)
    }
    func eligible(_ sender: String, _ text: String) -> Bool {
        FocusAudience.allows(in: store, owner: owner, sender: sender, room: "!team:t", body: text)
    }
    bench("off", 10000, expected: 30000) { eligible("@user2:t", body) }
    FocusAudience.activate(id: list.id, list: list, in: store, conditions: phrase)
    bench("excluded", 2000, expected: 0) { eligible("@outside:t", body) }
    bench("included", 2000, expected: 6000) { eligible("@user2:t", body) }
    bench("short", 10000, expected: 30000) { eligible("@user2:t", "urgent") }
    let revision = store.string(forKey: FocusAudience.revisionKey)
    bench("same-list", 10, expected: 30) {
        FocusAudience.activate(id: list.id, list: list, in: store, conditions: phrase)
        return revision != nil && revision == store.string(forKey: FocusAudience.revisionKey)
    }
    bench("burst", 1000, expected: 2999) {
        RemoteMessageBurst.followUp(owner: owner, thread: "room", store: store, now: 100)
    }
}
SWIFT
xcrun swiftc -O -target "$(uname -m)-apple-macosx15.0" Metrix/Models/{MessageAlerts,FocusAudience}.swift "$work/main.swift" -o "$work/bench"
"$work/bench"
