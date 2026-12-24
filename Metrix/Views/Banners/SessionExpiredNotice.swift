// SessionExpiredNotice.swift
//
// Shown in place of a connection notice once the server refuses the session:
// nothing can be sent or fetched until the person signs in again.

import SwiftUI

struct SessionExpiredNotice: View {
    var body: some View {
        let expired = Label("Session expired", systemImage: "person.crop.circle.badge.exclamationmark")
            .font(.subheadline.weight(.medium))
            .symbolRenderingMode(.hierarchical)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: UIArea.banners.gap(10)) {
                expired.fixedSize()
                Spacer(minLength: 2)
                SignInAgainButton().labelStyle(.titleOnly).fixedSize()
            }
            VStack(alignment: .leading, spacing: UIArea.banners.gap(6)) {
                expired
                SignInAgainButton()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .floatingNotice()
    }
}
