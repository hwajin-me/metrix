// PullToRefresh.swift
//
// On the Mac, pulling a list down past its top with the trackpad refreshes
// it, as pulling down does on iPhone: SwiftUI's refreshable does nothing on
// macOS.

import SwiftUI

extension View {
    /// Runs `action` when the list is pulled down past its top on the Mac;
    /// the platform's own refreshable on iPhone and iPad.
    func pullToRefresh(_ action: @escaping @MainActor @Sendable () async -> Void) -> some View {
        #if os(macOS)
        modifier(MacPullToRefresh(action: action))
        #else
        refreshable(action: action)
        #endif
    }
}

#if os(macOS)
private struct MacPullToRefresh: ViewModifier {
    let action: @MainActor @Sendable () async -> Void

    /// How far past the top a pull goes before it refreshes.
    private static let threshold: CGFloat = 64

    @State private var pull: CGFloat = 0
    @State private var isRefreshing = false
    @State private var armed = true

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                // Past the top, the rubber band shows as an offset above zero.
                max(0, -(geometry.contentOffset.y + geometry.contentInsets.top))
            } action: { _, distance in
                pull = distance
                if distance < 4 { armed = true }
                guard armed, !isRefreshing, distance >= Self.threshold else { return }
                armed = false
                isRefreshing = true
                Task {
                    await action()
                    isRefreshing = false
                }
            }
            .overlay(alignment: .top) {
                if isRefreshing || pull > 8 {
                    indicator
                        .padding(.top, 6)
                        .transition(.opacity)
                }
            }
            .animation(.snappy, value: isRefreshing)
    }

    private var indicator: some View {
        Group {
            if isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.down")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(pull >= Self.threshold ? 180 : 0))
                    .opacity(min(1, pull / Self.threshold))
            }
        }
        .frame(width: 28, height: 28)
        .glassEffect(.regular, in: .circle)
        .accessibilityLabel(isRefreshing ? "Refreshing" : "Pull to refresh")
    }
}
#endif
