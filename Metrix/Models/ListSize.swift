import SwiftUI

/// The menu applies numbers; changing one slider leaves the preset unchecked.
enum ListLayoutPreset: String, CaseIterable, Identifiable {
    case small = "Small", medium = "Medium", large = "Large"
    var id: String { rawValue }
    var values: [LayoutValue: Double] {
        switch self {
        case .small: [.listPicture: 36, .listPadding: 4, .previewLines: 1]
        case .medium: [.listPicture: 50, .listPadding: 6, .previewLines: LayoutValue.previewLines.standard]
        case .large: [.listPicture: 60, .listPadding: 10, .previewLines: LayoutValue.previewLines.standard]
        }
    }
    @MainActor func matches(_ layout: AppearanceLayout) -> Bool { values.allSatisfy { layout[$0.key] == CGFloat($0.value) } }
}
/// All of a row's sizes at once. Nothing is chosen once a slider was moved.
struct ListLayoutPresets: View {
    private var current: ListLayoutPreset? { ListLayoutPreset.allCases.first { $0.matches(.shared) } }

    var body: some View {
        Picker("List Size", selection: Binding { current } set: { preset in
            for (setting, value) in preset?.values ?? [:] { AppearanceLayout.shared.set(value, for: setting) }
        }) {
            ForEach(ListLayoutPreset.allCases) { Text(LocalizedStringKey($0.rawValue)).tag(Optional($0)) }
            if current == nil { Text("Custom").tag(ListLayoutPreset?.none) }
        }
    }
}
