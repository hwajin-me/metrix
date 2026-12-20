// MediaOverlays.swift

import SwiftUI

/// What lies on a picture or a video: round glass controls, and a caption that
/// stays readable over any of them.
struct MediaPlayBadge: View {
    var body: some View {
        Image(systemName: "play.fill")
            .font(.title2)
            .foregroundStyle(.white)
            .frame(width: 52, height: 52)
            .glassEffect(.clear.tint(.black.opacity(0.35)), in: .circle)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct MediaSaveButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .glassEffect(.clear.tint(.black.opacity(0.35)).interactive(), in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Save…")
        .help("Save…")
    }
}

extension View {
    /// Words on a picture: white on a dark capsule.
    func mediaLabel() -> some View {
        font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.55), in: .rect(cornerRadius: 11))
    }
}
