// MediaOverlays.swift

import SwiftUI

/// What lies on a picture or a video: round controls, and a caption that stays
/// readable over any of them. Flat, as they scroll with the messages: glass
/// is for what floats over those.
struct MediaPlayBadge: View {
    var body: some View {
        Image(systemName: "play.fill")
            .font(.title2)
            .foregroundStyle(.white)
            .frame(width: UIArea.media.size(52), height: UIArea.media.size(52))
            .background(.black.opacity(0.65), in: .circle)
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
                .frame(width: UIArea.media.size(30), height: UIArea.media.size(30))
                .background(.black.opacity(0.65), in: .circle)
                #if os(iOS)
                .contentShape(.rect.inset(by: -7))
                #else
                .contentShape(.circle)
                #endif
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
            .padding(.horizontal, UIArea.media.gap(8))
            .padding(.vertical, UIArea.media.gap(4))
            .background(.black.opacity(0.65), in: .capsule)
    }
}
