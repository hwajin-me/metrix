// Copyright 2026 Denis Florent Media Group SRL
//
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

import Foundation
import Testing

@testable import RelayKit

/// Key rotation moves LiveKit's outbound frame cryptors to a new key index,
/// which LiveKit keeps to itself. A LiveKit update that stores them
/// differently fails here instead of quietly leaving calls on the old key.
@MainActor
struct CallKeyRotationTests {

    @Test func liveKitFrameCryptorsAreReachable() {
        #expect(CallEncryptionService.canReachFrameCryptors)
    }

    private func step(_ targets: Set<String>, _ previous: Set<String>, onLeave: Bool = false, needsRotation: Bool = false,
                      onRemoval: Bool = false, mustRotate: Bool = false, underWay: Bool = false) -> CallViewModel.KeyStep {
        CallViewModel.keyStep(targets: targets, previous: previous, onLeave: onLeave, needsRotation: needsRotation,
                              onRemoval: onRemoval, mustRotate: mustRotate, underWay: underWay)
    }

    @Test func aDueRotationIsTriedAgainThoughNobodyMoved() {
        #expect(step(["a"], ["a"], onLeave: true, needsRotation: true) == .rotate)
        #expect(step(["a"], ["a"], onRemoval: true, mustRotate: true) == .rotate)
        // One under way that covers it goes on.
        #expect(step(["a"], ["a"], onRemoval: true, mustRotate: true, underWay: true) == .nothing)
        #expect(step(["a", "b"], ["a"], onRemoval: true, mustRotate: true, underWay: true) == .send)
        #expect(step(["b"], ["a"], onLeave: true, underWay: true) == .rotate)
        #expect(step(["a"], ["a"], onLeave: true) == .nothing)
    }

    @Test func removalRotatesAndHangingUpDoesNot() {
        #expect(step(["a"], ["a", "b"], onRemoval: true) == .send)
        #expect(step(["a"], ["a", "b"], onRemoval: true, mustRotate: true) == .rotate)
        // Nobody left: the next to come must not get a key the removed one has.
        #expect(step([], ["b"], onRemoval: true, mustRotate: true) == .rotate)
        #expect(step([], [], onRemoval: true, mustRotate: true) == .rotate)
        #expect(step([], ["b"], onRemoval: true) == .forget)
    }

    @Test func neitherRotationHappensUnlessTurnedOn() {
        #expect(step(["a"], ["a", "b"], needsRotation: true, mustRotate: true) == .send)
        #expect(step(["a"], ["a"], needsRotation: true, mustRotate: true) == .nothing)
    }

    @Test func hangingUpRotatesOnlyWhenAsked() {
        #expect(step(["a"], ["a", "b"], onLeave: true) == .rotate)
        #expect(step(["a", "b"], ["a"], onLeave: true) == .send)
    }
}
