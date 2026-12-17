// BubbleTail.swift (this fork's overlay)
//
// The tail Messages draws under the last bubble of a run. MessageView tells
// the bubble whether it ends its run through the environment, and the text
// bubble draws the tail behind itself, in its own fill
// (Overlay/Patches/0003-bubble-tail.patch).

import SwiftUI

extension EnvironmentValues {
    /// Whether the bubble below ends a run of messages from one sender, and
    /// so carries a tail.
    @Entry var bubbleEndsRun: Bool = false
}

/// The tail, drawn for an outgoing bubble (bottom right) and mirrored for an
/// incoming one. Its left part sits under the bubble's rounded corner.
nonisolated struct BubbleTail: Shape {
    var isOutgoing: Bool

    func path(in rect: CGRect) -> Path {
        // Drawn in a 16×18 box whose left half sits inside the bubble; the
        // bubble's edge is at x = 8 and its bottom at y = 18.
        let sx = rect.width / 16, sy = rect.height / 18
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * sx, y: y * sy) }
        var p = Path()
        p.move(to: pt(0, 0))
        p.addLine(to: pt(8, 0))
        // The bubble's side, running down and out to the tip.
        p.addCurve(to: pt(16, 18), control1: pt(8, 11), control2: pt(11, 16.5))
        // The underside, sweeping back in to the bubble's bottom.
        p.addCurve(to: pt(1, 16.2), control1: pt(10.5, 18.6), control2: pt(4.5, 18.2))
        p.addLine(to: pt(0, 16))
        p.closeSubpath()
        let flip = isOutgoing ? CGAffineTransform.identity
            : CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -rect.width, y: 0)
        return p.applying(flip).offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

extension View {
    /// Draws a Messages tail behind a bubble of the given fill when
    /// `showsTail` is true.
    func bubbleTail(_ showsTail: Bool, isOutgoing: Bool, fill: Color) -> some View {
        background(alignment: isOutgoing ? .bottomTrailing : .bottomLeading) {
            if showsTail {
                BubbleTail(isOutgoing: isOutgoing)
                    .fill(fill)
                    .frame(width: 16, height: 18)
                    .offset(x: isOutgoing ? 8 : -8)
                    .accessibilityHidden(true)
            }
        }
    }
}
