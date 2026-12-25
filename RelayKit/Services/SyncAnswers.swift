// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Synchronization

/// A moment to ask later about: has the server answered since?
public nonisolated struct SyncMark: Sendable, Equatable {
    var time = 0
    /// Whose: another account's answers say nothing of this one's.
    var account: String?
}

/// Every answer of the server to the room list's sync, counted on the thread
/// it comes in on. No clock: only what came after what. For showing there is
/// ``SyncManager/lastSyncedAt``.
///
/// The room list has one request out at a time, asked once the last is
/// answered. So an answer is to a question asked after the answer before it,
/// or after the service was started, whichever was later. It has the news of
/// the rooms it asked about, no others: a new service begins with the top of
/// the list and asks for more each time, see ``RoomListManager/isWhole(rooms:answers:)``.
nonisolated final class SyncAnswers: Sendable {
    private struct State {
        var time = 0
        var service = 0
        var isRunning = false
        /// When the request now out was asked, at the earliest.
        var asked = 0
        /// The latest question that has been answered.
        var answered = -1
        /// Answers to this service.
        var given = 0
    }
    private let state = Mutex(State())

    /// A new service is about to start. Its answers bring back the number.
    func begin() -> Int {
        state.withLock {
            $0.time += 1; $0.service += 1
            $0.asked = $0.time
            $0.given = 0
            $0.isRunning = true
            return $0.service
        }
    }

    /// - Parameter startsOver: The service came back after an error, and has
    ///   asked for the top of the list only.
    func count(from service: Int, startsOver: Bool = false) {
        state.withLock {
            guard $0.isRunning, service == $0.service else { return }
            $0.answered = $0.asked
            $0.given = startsOver ? 1 : $0.given + 1
            $0.time += 1
            $0.asked = $0.time
        }
    }

    /// Nothing holds until the next service is answered.
    func end() {
        state.withLock { $0.isRunning = false; $0.answered = -1; $0.given = 0 }
    }

    /// How many the service now running has had.
    var given: Int { state.withLock(\.given) }

    func mark() -> SyncMark { SyncMark(time: state.withLock(\.time)) }

    /// The question came after the mark, and has its answer.
    func hasAnswered(since mark: SyncMark) -> Bool { state.withLock { $0.answered > mark.time } }
}
