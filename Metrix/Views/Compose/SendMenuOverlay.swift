#if os(iOS)
import SwiftUI

struct SendButtonLabel: View {
    var body: some View {
        Image(systemName: "arrow.up")
            .font(.system(size: UIArea.sendMenu.size(17), weight: .bold))
            .foregroundStyle(.white)
            .frame(width: UIArea.sendMenu.size(32), height: UIArea.sendMenu.size(32))
            .background(Color.accentColor, in: Circle())
            .frame(width: max(UIArea.compose.size(48), UIArea.sendMenu.size(32) + UIArea.sendMenu.gap(12)), height: UIArea.compose.size(44))
            .contentShape(Rectangle())
    }
}
#endif
