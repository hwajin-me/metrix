// BubbleShape.swift

import SwiftUI

extension EnvironmentValues {
    /// Whether the bubble below ends a run of messages from one sender, and
    /// so points at who sent it.
    @Entry var bubbleEndsRun: Bool = false
}

/// A bubble's outline: evenly rounded, and tighter at the corner nearest its
/// sender where a run of messages ends.
nonisolated struct BubbleShape: InsettableShape {
    var radius: CGFloat
    var isOutgoing: Bool
    var pointsAtSender: Bool
    private var inset: CGFloat = 0

    init(radius: CGFloat, isOutgoing: Bool, pointsAtSender: Bool) {
        self.radius = radius
        self.isOutgoing = isOutgoing
        self.pointsAtSender = pointsAtSender
    }

    func path(in rect: CGRect) -> Path {
        let rounded = max(radius - inset, 0)
        let tight = pointsAtSender ? min(rounded, 5) : rounded
        return UnevenRoundedRectangle(
            topLeadingRadius: rounded,
            bottomLeadingRadius: isOutgoing ? rounded : tight,
            bottomTrailingRadius: isOutgoing ? tight : rounded,
            topTrailingRadius: rounded,
            style: .continuous
        )
        .path(in: rect.insetBy(dx: inset, dy: inset))
    }

    func inset(by amount: CGFloat) -> BubbleShape {
        var shape = self
        shape.inset += amount
        return shape
    }
}
