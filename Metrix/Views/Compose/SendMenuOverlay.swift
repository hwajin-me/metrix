#if os(iOS)
import SwiftUI

struct SendButtonLabel: View {
    var body: some View {
        Image(systemName: "arrow.up")
            .font(.body.bold())
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(Color.accentColor, in: Circle())
            .frame(width: 48, height: 44)
            .contentShape(Rectangle())
    }
}
#endif
