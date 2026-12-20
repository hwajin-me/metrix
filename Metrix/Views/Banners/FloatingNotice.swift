// FloatingNotice.swift
//
// The card that a notice about the session or the connection floats on, over
// the conversation list.

import SwiftUI

extension View {
    /// Liquid Glass with room around it, so the list shows on every side.
    func floatingNotice() -> some View {
        padding(12)
            .frame(maxWidth: .infinity)
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.large, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
    }
}

extension PlatformActions {
    /// The edge of the conversation list that notices come from.
    static let noticeEdge: Edge = {
        #if os(iOS)
        .top
        #else
        .bottom
        #endif
    }()

    static let noticeControlSize: ControlSize = {
        #if os(iOS)
        .regular
        #else
        .small
        #endif
    }()

    static let noticeHitSize: CGFloat = {
        #if os(iOS)
        44
        #else
        24
        #endif
    }()
}
