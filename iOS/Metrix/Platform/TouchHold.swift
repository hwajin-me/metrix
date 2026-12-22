import SwiftUI
import UIKit

/// Tells while a finger is on a list, without taking any touch from it.
///
/// iOS drops a tap when its row moves between the finger's landing and its
/// lifting. A list that waits with new places meanwhile keeps the tap.
struct TouchHold: UIGestureRecognizerRepresentable {
    let onChange: (Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> Watcher {
        let watcher = Watcher()
        watcher.onChange = onChange
        watcher.delegate = context.coordinator
        return watcher
    }

    func updateUIGestureRecognizer(_ watcher: Watcher, context: Context) { watcher.onChange = onChange }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }
    }

    final class Watcher: UIGestureRecognizer {
        var onChange: ((Bool) -> Void)?
        private var isDown = false

        override init(target: Any?, action: Selector?) {
            super.init(target: target, action: action)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        override func touchesBegan(_: Set<UITouch>, with _: UIEvent) { tell(true) }
        override func touchesEnded(_: Set<UITouch>, with _: UIEvent) { finish() }
        override func touchesCancelled(_: Set<UITouch>, with _: UIEvent) { finish() }
        // However it ends, the list is let go.
        override func reset() { super.reset(); tell(false) }

        private func finish() {
            state = .failed
            tell(false)
        }

        private func tell(_ down: Bool) {
            guard down != isDown else { return }
            isDown = down
            onChange?(down)
        }
    }
}
