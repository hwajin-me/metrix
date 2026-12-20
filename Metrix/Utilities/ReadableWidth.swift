// ReadableWidth.swift

import SwiftUI

extension View {
    /// Keeps a scroll view's content to a readable width in its middle, while
    /// the scroll view itself still fills the window and scrolls from anywhere
    /// in it.
    func readableContentWidth(_ width: CGFloat, margin: CGFloat = 0) -> some View {
        modifier(ReadableContentWidth(width: width, margin: margin))
    }
}

private struct ReadableContentWidth: ViewModifier {
    let width: CGFloat
    let margin: CGFloat
    @State private var available: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, max(margin, (available - width) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
    }
}
