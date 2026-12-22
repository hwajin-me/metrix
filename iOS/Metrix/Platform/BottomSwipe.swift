import SwiftUI
import UIKit

/// A swipe up that starts on this view, or anywhere on the bar beneath it.
///
/// The search field is under the thumb, and SwiftUI cannot see a drag that
/// starts on it: the field belongs to the system's own bar. So the recognizer
/// is the window's, and takes only touches that start in that strip.
struct BottomSwipe: UIViewRepresentable {
    /// How far up the finger is; 0 once it is off.
    let moved: (CGFloat) -> Void
    /// Let go: how far up, and how fast upward in points a second.
    let ended: (_ up: CGFloat, _ speed: CGFloat) -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.moved = moved
        view.ended = ended
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.detach() }

    final class Anchor: UIView, UIGestureRecognizerDelegate {
        var moved: (CGFloat) -> Void = { _ in }
        var ended: (CGFloat, CGFloat) -> Void = { _, _ in }
        private lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        /// Here only while the list is: a conversation pushed over it takes
        /// this view out of the window.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard pan.view !== window else { return }
            detach()
            window?.addGestureRecognizer(pan)
        }

        func detach() { pan.view?.removeGestureRecognizer(pan) }

        @objc private func panned() {
            let up = max(0, -pan.translation(in: window).y)
            switch pan.state {
            case .began, .changed: moved(up)
            case .ended: ended(up, -pan.velocity(in: window).y)
            default: moved(0)
            }
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard recognizer === pan else { return true }
            let speed = pan.velocity(in: window)
            return speed.y < 0 && abs(speed.y) > abs(speed.x)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let window, touch.view.map(isPresented) != true else { return false }
            let strip = convert(bounds, to: window)
            let point = touch.location(in: window)
            // Beside a conversation, only under the list's own column.
            let column = nearestColumn(of: strip)
            return strip.contains(point) || (point.y > strip.maxY && column.contains(point.x))
        }

        /// How wide the list is: the strip may be narrower.
        private func nearestColumn(of strip: CGRect) -> ClosedRange<CGFloat> {
            var next: UIResponder? = self
            while let responder = next {
                if let navigation = responder as? UINavigationController {
                    let frame = navigation.view.convert(navigation.view.bounds, to: window)
                    return frame.minX...frame.maxX
                }
                next = responder.next
            }
            return strip.minX...strip.maxX
        }

        /// The bar's own glass follows the finger too; that is no reason to wait.
        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        /// Whether a view is in a sheet, menu or other presentation over the list.
        private func isPresented(_ view: UIView) -> Bool {
            var next: UIResponder? = view
            while let responder = next {
                if let controller = responder as? UIViewController, controller.presentingViewController != nil { return true }
                next = responder.next
            }
            return false
        }
    }
}
