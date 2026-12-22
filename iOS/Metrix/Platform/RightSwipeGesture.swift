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

import SwiftUI
import UIKit

/// A drag to the right, for swipe-to-reply on a timeline row.
///
/// A SwiftUI drag gesture on the rows competes with the scroll view and
/// swallows quick flicks. This recognizer decides as soon as the finger
/// moves: it begins only for a rightward, mostly horizontal movement and
/// fails at once otherwise, so scrolling keeps its momentum. It also leaves
/// the screen's left edge to the navigation back gesture.
struct RightSwipeGesture: UIGestureRecognizerRepresentable {
    /// The horizontal distance dragged so far, negative for the timestamp reveal.
    var onChanged: (CGFloat) -> Void
    /// The drag ended or was cancelled.
    var onEnded: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed:
            onChanged(recognizer.translation(in: recognizer.view).x)
        case .ended:
            onEnded()
        case .cancelled, .failed:
            onChanged(0)
            onEnded()
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Touches starting this close to the window's left edge belong to
        /// the back gesture.
        private let edgeWidth: CGFloat = 24

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            guard abs(velocity.x) > abs(velocity.y) * 1.5 else { return false }
            let start = pan.location(in: nil).x - pan.translation(in: nil).x
            return start > edgeWidth
        }

        /// A touch on a list still moving belongs to the list: it stops the
        /// scroll at once, as everywhere in iOS, instead of waiting for this
        /// recognizer to decide.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            !Self.isMoving(Self.scrollView(containing: recognizer.view))
        }

        /// The scroll view waits for this recognizer to decide, which it
        /// does on the first movement, unless the list is already moving.
        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            guard let scrollView = other.view as? UIScrollView else { return false }
            return !Self.isMoving(scrollView)
        }

        private static func isMoving(_ scrollView: UIScrollView?) -> Bool {
            guard let scrollView else { return false }
            return scrollView.isDecelerating || scrollView.isDragging
        }

        private static func scrollView(containing view: UIView?) -> UIScrollView? {
            var node = view?.superview
            while let current = node {
                if let scrollView = current as? UIScrollView { return scrollView }
                node = current.superview
            }
            return nil
        }
    }
}
