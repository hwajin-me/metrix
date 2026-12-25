# Quality gates and work split

Sections 43 and 44 of the requirements, and what is called agent-workflow there.

## Where checks run

| Place | When | What |
|---|---|---|
| [ci.yml](../.github/workflows/ci.yml) | push and pull request to `main` | secret search, release script tests, macOS Debug build and unit tests (Xcode latest stable), iOS build |
| [weekly.yml](../.github/workflows/weekly.yml) | weekly or by hand | macOS Release build; thread sanitizer on six suites |
| [macos-release.yml](../.github/workflows/macos-release.yml), [internal-testflight.yml](../.github/workflows/internal-testflight.yml) | version tag or by hand | signing, notarization, upload (shared workflows in the distribution repository) |
| By hand | as needed | iOS tests, UI tests, tests against servers ([test matrix](test-matrix.md)) |

CI runs for `main` only: a branch such as `rtc-api` is not checked by CI until a pull request is opened. `main` also has later commits that `rtc-api` does not.

## Gates of section 43

| Gate | Today | State |
|---|---|---|
| Core SDK, iOS, macOS, Debug build | CI | automatic |
| Release build | weekly (macOS), on tags | partly |
| Strict concurrency | Swift 6 mode, fails the build | automatic |
| Static analysis | none | missing |
| Dependency security | Dependabot for GitHub Actions only | partly |
| Secret detection | `scripts/check-secrets.sh` | automatic |
| Unit, contract, integration, regression tests | CI, macOS; integration against a fake homeserver | automatic; iOS tests by hand |
| Database migration | tests of the archive and settings | partly |
| Address sanitizer, memory leak check | none | missing |
| Thread sanitizer | weekly, `ApiTunnelTests`, `LiveMessageTests`, `SyncManagerTests`, `CallDeparturesTests`, `CallMembershipTrackerTests`, `RoomRefreshGateTests` | partly |
| API compatibility | no public SDK | not applicable |
| Protocol compatibility | shared vectors (`ApiTunnelTests.framesAreTheServers`), live chat round trips | partly |
| Documentation consistency | `python3 scripts/check-traceability.py`, by hand | partly |
| Tests that notice a broken contract rule | `scripts/mutate-contracts.sh`, eight rules, by hand | partly |
| Signing and entitlements | `scripts/test-ios-push-export.py` in CI; `scripts/verify-ios-push.py` at release | partly |

## Definition of done (section 44)

A change is done only when all of these hold. A green CI is not enough, and a device-only item stays "needs a device" until someone has done it.

| Condition | How it is checked |
|---|---|
| Requirement and contract written and reviewed | contract in [contracts/](contracts/) |
| Implementation meets the contract; normal and failure cases tested | rule table of the contract, each row with a test or "partly" / "untested" |
| Tests pass, no regression | run output recorded in the job log with commit and date |
| Independent contract, test, bug and (where it applies) security and Apple platform review | review report; reviewer did not write the code |
| No open P0 or P1 | review report |
| Real environment checks done | checklist in the [test matrix](test-matrix.md) |
| Traceability and known issues updated | the script passes |
| Nothing unverified marked done | status words of the traceability table |

Today: no row has been verified on a device; reviews and evidence are kept in the job folder outside the repository, not in `reviews/` or `test-evidence/`; several contract rows are `partly` or `untested`. So the branch is not production-ready by this definition.

## Who does what (agent workflow)

| Role | Does | Does not |
|---|---|---|
| Implementer | writes contract, code and tests on its own branch and worktree; fixes findings | approve its own work |
| Independent reviewer | reads the diff and contract, read-only; reports findings; re-checks fixes | change the code |
| Coordinator | splits work, assigns files, orders merges, runs the builds and tests after merging | count a merge as integration without a run |
| Server side (separate agent and repository) | homeserver, gateway, LiveKit, push gateway, wire protocol | edit this repository |
| Owner | approves releases, deployment, sends to real people, and protocol or security decisions left open | |

Rules:

- One branch and worktree per task; two tasks do not edit the same files or shared interfaces at once.
- A protocol change is agreed by both sides before either builds it.
- A finding records: ID, reviewer, severity (P0 data loss or serious security, P1 main feature or lifecycle, P2 limited and recoverable, P3 maintenance), requirement and contract, platform, file, evidence, expected and actual behaviour, impact, fix, regression test, verification.
- P0 and P1 block the merge. A P2 or P3 that is put off needs a reason, effect, owner and follow-up. An explanation alone does not resolve a finding.
- "Tested" is written only with a named test that was run.
