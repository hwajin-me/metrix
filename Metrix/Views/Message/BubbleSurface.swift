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
    @AppStorage(AppearanceColor.bubbleKey) private var bubble = AppearanceColor.automatic
    let fill: AnyShapeStyle
    let outgoing: Bool
    let glass: Bool
    /// Whether the corner nearest the sender is tightened.
    var endsRun = false
    var customColor = false
    var drawsBubble = true
    private var layout: AppearanceLayout { .shared }
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = BubbleShape(radius: layout[.radius], isOutgoing: outgoing, pointsAtSender: endsRun && layout[.senderCorner])
        let padded = content.padding(.horizontal, layout[.horizontal]).padding(.vertical, layout[.vertical])
        let color = customColor && outgoing ? bubble.color : nil
        Group {
            if contrast == .increased && customColor && outgoing && drawsBubble {
                padded.background((color ?? .accentColor).mix(with: .black, by: 0.55), in: shape)
            } else if glass && outgoing && !reduceTransparency {
                padded.background {
                    shape.fill(.regularMaterial)
                        .overlay { shape.fill((color ?? .accentColor).opacity(0.94)) }
                }
            } else {
                padded.background(color.map { AnyShapeStyle($0) } ?? fill, in: shape)
            }
        }
        .overlay {
            if layout[.outline] > 0 && drawsBubble {
                shape.strokeBorder(.primary.opacity(0.25), lineWidth: layout[.outline])
                    .allowsHitTesting(false)
            }
        }
    }
}
