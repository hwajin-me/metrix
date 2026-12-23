// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import SwiftUI

/// An Xcode-style capsule segmented control for the inspector tabs.
///
/// Displays icon-only buttons inside a rounded capsule container. The selected
/// tab is highlighted with an animated blue capsule behind the icon.
struct InspectorTabBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var selection: InspectorTab
    var tabs: [InspectorTab] = InspectorTab.allCases
    @Namespace private var tabNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                tabButton(tab)
            }
        }
        .padding(UIArea.info.gap(3))
        .background(.fill.tertiary, in: .capsule)
    }

    /// The open tab carries its name; the others are told by their symbol.
    private func tabButton(_ tab: InspectorTab) -> some View {
        let isSelected = selection == tab
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { selection = tab }
        } label: {
            HStack(spacing: UIArea.info.gap(5)) {
                Image(systemName: tab.icon)
                    .symbolVariant(isSelected ? .fill : .none)
                if isSelected {
                    Text(tab.shortLabel)
                        .fixedSize()
                }
            }
            .font(.callout.weight(isSelected ? .semibold : .regular))
            .padding(.horizontal, isSelected ? 10 : 0)
            .frame(maxWidth: isSelected ? nil : .infinity, minHeight: 26)
            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .background {
                if isSelected {
                    // Not `.background`: in a dark window that is black, and shows
                    // as a black flash while the capsule moves to the next tab.
                    if reduceMotion {
                        Capsule().fill(.primary.opacity(0.14))
                    } else {
                        Capsule()
                            .fill(.primary.opacity(0.14))
                            .matchedGeometryEffect(id: "activeTab", in: tabNamespace)
                    }
                }
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help(tab.label)
        .accessibilityLabel(tab.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    @Previewable @State var selection: InspectorTab = .general
    VStack {
        InspectorTabBar(selection: $selection)
            .padding()
        Text(selection.label)
            .foregroundStyle(.secondary)
    }
    .frame(width: 280)
}
