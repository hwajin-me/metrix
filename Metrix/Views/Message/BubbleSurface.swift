import SwiftUI

/// Keeps a bubble to a share of its row, and to 500 points on a wide one. A
/// layout, so that a row is made and measured once.
nonisolated struct BubbleWidth: Layout {
    var share: CGFloat

    private func limit(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(500, (proposal.width ?? 500) * share), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(limit(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: limit(proposal))
    }
}

/// Shared by messages and the Appearance preview. Apply glass only to
/// the bubble itself so scrolling doesn't blend entire rows together.
/// The padding and fill of a bubble. The fill is opaque, so that nothing
/// behind a bubble, another bubble included, shows through it; only the Glass
/// style lets the conversation's ground through.
struct BubbleSurface: ViewModifier {
    let fill: AnyShapeStyle
    let outgoing: Bool
    let glass: Bool
    /// Whether the corner nearest the sender is tightened.
    var endsRun = false
    var whiteText = false
    @Environment(\.colorSchemeContrast) private var contrast
    private var layout: AppearanceLayout { .shared }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = BubbleShape(radius: layout[.radius], isOutgoing: outgoing, pointsAtSender: endsRun)
        let padded = content.padding(.horizontal, layout[.horizontal]).padding(.vertical, layout[.vertical])
        // Only what was sent is glass: a received bubble without a color of its
        // own would be lost on a see-through window.
        if contrast == .increased && whiteText {
            padded.background(Color.accentColor.mix(with: .black, by: 0.55), in: shape)
        } else if glass && outgoing && !reduceTransparency {
            padded.background {
                shape.fill(.regularMaterial)
                    .overlay { shape.fill(Color.accentColor.opacity(0.94)) }
            }
        } else {
            padded.background(fill, in: shape)
        }
    }
}
