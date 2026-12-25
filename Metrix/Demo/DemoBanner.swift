// DemoBanner.swift

import RelayInterface
import SwiftUI

/// At the foot of the conversations while the demo runs: what this is, and
/// the way out of it.
struct DemoBanner: View {
    @Environment(AppActions.self) private var appActions

    @State private var showScale = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Demo").font(.callout.weight(.semibold))
                Text("Nothing here is sent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            Button("Scale") { showScale = true }
                .accessibilityIdentifier("demo.scale")
                .sheet(isPresented: $showScale) { DemoScaleView() }
            Button("Exit") { appActions.endDemo() }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(PlatformActions.noticeControlSize)
                .help("Leave the demo and go back to signing in")
                .accessibilityIdentifier("demo.exit")
        }
        .floatingNotice()
    }
}

extension View {
    /// Shows the banner under this while the demo runs.
    func demoBanner(_ isDemo: Bool) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if isDemo { DemoBanner() }
        }
    }
}
