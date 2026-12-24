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
    @State private var extraMargin: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, max(margin, extraMargin), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { proxy in
                max(margin, (proxy.size.width - width) / 2)
            } action: { extraMargin = $0 }
    }
}
