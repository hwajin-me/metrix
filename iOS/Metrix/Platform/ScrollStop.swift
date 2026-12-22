import UIKit

/// Stops a moving list where a finger lands on it.
///
/// A scroll view does this itself, except where another recognizer holds the
/// touch back: beside the pictures, the back gesture at the screen's left edge
/// does. This one only watches the touch and never takes it.
final class ScrollStop: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private static var isStopping = false
    private static var endedAt: TimeInterval = -1

    /// Whether the touch now ending is the one that stopped a list.
    static var justStopped: Bool {
        isStopping || ProcessInfo.processInfo.systemUptime - endedAt < 0.15
    }

    /// Called when the finger that stopped the list lifts: stopped this way,
    /// the list does not tell its delegate.
    private let onStop: () -> Void

    init(onStop: @escaping () -> Void) {
        self.onStop = onStop
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        Self.endedAt = -1
        guard let list = view as? UIScrollView, list.isDecelerating else {
            state = .failed
            return
        }
        Self.isStopping = true
        // Past an end, the bounce brings the list back by itself.
        let inset = list.adjustedContentInset
        let highest = max(-inset.top, list.contentSize.height + inset.bottom - list.bounds.height)
        if list.contentOffset.y >= -inset.top, list.contentOffset.y <= highest {
            list.setContentOffset(list.contentOffset, animated: false)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish() }

    override func reset() {
        super.reset()
        Self.isStopping = false
    }

    private func finish() {
        state = .failed
        guard Self.isStopping else { return }
        Self.isStopping = false
        Self.endedAt = ProcessInfo.processInfo.systemUptime
        onStop()
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
