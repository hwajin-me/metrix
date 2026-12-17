import Foundation
import SwiftUI

struct AdminBadge: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.quaternary, in: Capsule())
            .foregroundStyle(.secondary)
    }
}

struct AdminAvatar: View {
    let title: String
    let symbol: String

    private var initials: String {
        title.split(whereSeparator: { $0.isWhitespace }).prefix(2)
            .compactMap(\.first).map(String.init).joined().uppercased()
    }

    var body: some View {
        ZStack {
            Circle().fill(.tint.opacity(0.12))
            if initials.isEmpty {
                Image(systemName: symbol)
            } else {
                Text(initials).font(.headline)
            }
        }
        .foregroundStyle(.tint)
        .frame(width: 40, height: 40)
        .accessibilityHidden(true)
    }
}
