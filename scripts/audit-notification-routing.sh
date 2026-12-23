#!/bin/bash
# Read-only boundary sweep of the production policy. No network or real defaults.
set -euo pipefail
cd "$(dirname "$0")/.."
{ cat Metrix/Models/NotificationRouting.swift; cat <<'SWIFT'
typealias R = NotificationRouting
let now = 10000.0
func session(_ policy: R, _ mobile: Bool, _ age: Double, _ lag: Double = 4) -> R.Session {
  .init(
    account: "test", channel: "test",
    pulse: .init(
      policy: policy, mobile: mobile, sent: now - lag, lastActive: now - age, acceptsPush: true,
      source: mobile ? 1 : 2), nearby: true)
}
let enc = JSONEncoder()
var checks = 0
var missed = 0
var duplicate = 0
// Mac evaluates at now. Phone evaluates the same evidence up to 3s earlier/later.
for mode in [R.Mode.mac, .mobile, .automatic, .both] {
  var lost = 0
  // Cross every Mac idle setting (including ten minutes) with every iOS grace setting.
  let pairs = (R.intervals + [600]).flatMap { idle in R.intervals.map { (idle, $0) } }
  for (idle, grace) in pairs {
    let policy = R(mode: mode, idle: idle, grace: grace)
    for m in [-1, 0, 1] {
      for i in [-1, 0, 1] {
        let mac = session(policy, false, Double(idle + m))
        let phone = session(policy, true, Double(grace + i))
        let mc = try enc.encode(mac.pulse)
        let pc = try enc.encode(phone.pulse)
        for skew in -3...3 {
          let a = mac.quiet(records: [pc], now: now)
          let b = phone.receivingAlert(at: now + Double(skew)).quiet(
            records: [mc], now: now + Double(skew))
          checks += 1
          if a && b {
            missed += 1
            lost += 1
            if lost == 1 {
              print(
                "first both-quiet: mode, idle, grace, Mac age offset, phone age offset, evaluation offset",
                mode, idle, grace, m, i, skew)
            }
          }
          if !a && !b && mode != .both { duplicate += 1 }
          if mode == .both { precondition(!a && !b) }
        }
      }
    }
  }
  print(mode, lost)
}
print("cases", checks, "bothQuiet", missed, "bothAlertPriority", duplicate)
precondition(missed == 0, "Both devices suppressed a message")
// Compare a stale remote phone with a verified local APNs receipt.
let rule = R(mode: .mobile, idle: 60, grace: 300)
let m = session(rule, false, 5)
for age in [89.0, 90, 180, 299, 300] {
  let p = session(rule, true, age, age)
  print(
    "age", Int(age), "macQuiet", m.quiet(records: [try enc.encode(p.pulse)], now: now),
    "phoneQuiet", p.receivingAlert(at: now).quiet(records: [try enc.encode(m.pulse)], now: now))
}
// Time the in-memory decoder and policy only, excluding KVS and APNs.
let rec = try (1...32).map { source -> Data in
  var p = session(rule, true, 10).pulse
  p.source = UInt64(source)
  return try enc.encode(p)
}
for n in [1, 32] {
  let records = Array(rec.prefix(n))
  let start = ContinuousClock.now
  var count = 0
  for _ in 0..<10000 { if m.quiet(records: records, now: now) { count += 1 } }
  print("records", n, "quiet", count, "time", ContinuousClock.now - start)
}
SWIFT
} | xcrun swift -
