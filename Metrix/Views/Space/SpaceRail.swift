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

import os
import RelayInterface
import SwiftUI

/// A vertical icon rail on the leading edge of the sidebar for switching between spaces.
///
/// Each top-level space is represented by a rounded-rectangle avatar. When a space is
/// selected, any joined sub-spaces expand out below it with smaller icons, pushing
/// other spaces down. Clicking Home or a different space collapses the previous group.
struct SpaceRail: View {
    /// The fixed width of the space rail column.
    nonisolated static let width: CGFloat = 52

    @Environment(\.matrixService) private var matrixService
    @Binding var selectedSpaceId: String?
    @State private var railIndex = SpaceRailIndex()
    /// A supplied snapshot is self-contained, e.g. for an isolated preview.
    var unreadSnapshot: SpaceUnread.Snapshot?
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    var onSpaceTapped: (() -> Void)?
    var onCreateSpace: (() -> Void)?
    var onLeaveSpace: ((RoomSummary) -> Void)?
    var onOpenSettings: ((RoomSummary) -> Void)?
    var onInvite: ((RoomSummary) -> Void)?

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // From the index, not from every room: the rail follows one value.
        let snapshot = unreadSnapshot ?? SpaceUnreadIndex.shared.snapshot
        let hierarchy = railIndex.hierarchy(service: matrixService, selected: selectedSpaceId)
        ScrollViewReader { proxy in
            rail(hierarchy: hierarchy, snapshot: snapshot)
                .transaction { transaction in
                    if reduceMotion || hierarchy.roots.count > 300 { transaction.animation = nil }
                }
                .onChange(of: hierarchy.selectionRoot, initial: true) { _, root in
                    if let root {
                        // A selection can come from outside the rail. Reveal
                        // its group without animating past thousands of icons.
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { proxy.scrollTo(root) }
                    } else if selectedSpaceId == nil {
                        proxy.scrollTo(HomeAnchor.home)
                    }
                }
        }
    }

    private enum HomeAnchor: Hashable { case home }

    private func rail(hierarchy: SpaceRailHierarchy, snapshot: SpaceUnread.Snapshot) -> some View {
        let unread = snapshot.bySpace
        return ScrollView {
            LazyVStack(spacing: UIArea.spaces.gap(4)) {
                homeButton.id(HomeAnchor.home)
                ForEach(CombinedSpaces.shared.groups) { combinedButton($0, unread: snapshot.together($0.spaces)) }

                if !matrixService.spaces.isEmpty {
                    SpaceRailDivider()
                }

                ForEach(hierarchy.roots) { space in
                    // One lazy item per root, even when a Space expands.
                    LazyVStack(spacing: UIArea.spaces.gap(4)) {
                        spaceButton(space, unread: unread[space.id])
                        if let children = hierarchy.expanded[space.id] {
                            ForEach(children) { child in
                                subSpaceButton(child, unread: unread[child.id])
                                    .transition(reduceMotion ? .opacity : .scale(scale: 0.5).combined(with: .opacity))
                            }
                        }
                    }
                }

                SpaceRailDivider()

                Button {
                    onCreateSpace?()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: UIArea.spaces.size(16), weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: UIArea.spaces.size(36), height: UIArea.spaces.size(36))
                        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.scaled(36) * 0.28, style: .continuous))
                        .contentShape(.rect(cornerRadius: Radius.medium, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Create Space")
                .accessibilityLabel("Create Space")
            }
            // Top inset is larger than the bottom on purpose: it drops the home
            // button until its centre lines up with the centre of the first row
            // in the room list, which sits lower because of the list's own row
            // insets. Tuned by eye against that alignment — if the room row's
            // padding changes, this needs revisiting.
            .frame(width: Self.width)
            .padding(.top, UIArea.spaces.gap(14))
            .padding(.bottom, UIArea.spaces.gap(8))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: selectedSpaceId)
        }
        .scrollIndicators(.never)
        // As the sidebar's own icons do in a window behind another.
        .opacity(appearsActive ? 1 : 0.6)
        .frame(width: Self.width)
        .accessibilityLabel("Spaces")
        .task(id: ObjectIdentifier(matrixService)) {
            if unreadSnapshot == nil { await SpaceUnreadIndex.shared.follow(matrixService) }
        }
    }

    // MARK: - Buttons

    private var homeButton: some View {
        SpaceRailButton(
            isSelected: selectedSpaceId == nil
        ) {
            onSpaceTapped?()
            selectedSpaceId = nil
        } label: {
            Image(systemName: "house.fill")
                .font(.system(size: UIArea.spaces.size(16), weight: .medium))
                .foregroundStyle(selectedSpaceId == nil ? .white : .secondary)
                .frame(width: UIArea.spaces.size(36), height: UIArea.spaces.size(36))
                .background(
                    selectedSpaceId == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary),
                    in: .rect(cornerRadius: Radius.scaled(36) * 0.28, style: .continuous)
                )
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selectedSpaceId == nil)
        }
        .accessibilityLabel("All Rooms")
        .contextMenu {
            combinedSettingsButton
                .disabled(matrixService.spaces.isEmpty)
        }
    }

    /// Spaces shown together, such as the ones for SMS and RCS.
    private func combinedButton(_ group: CombinedSpaces.Group, unread: SpaceUnread) -> some View {
        let isSelected = selectedSpaceId == group.id
        let title = CombinedSpaces.shared.title(of: group, spaces: matrixService.spaces)
        return SpaceRailButton(isSelected: isSelected) {
            onSpaceTapped?()
            selectedSpaceId = group.id
        } label: {
            Image(systemName: "square.stack.3d.down.right.fill")
                .font(.system(size: UIArea.spaces.size(15), weight: .medium))
                .foregroundStyle(isSelected ? .white : .secondary)
                .frame(width: UIArea.spaces.size(36), height: UIArea.spaces.size(36))
                .background(
                    isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary),
                    in: .rect(cornerRadius: Radius.scaled(36) * 0.28, style: .continuous)
                )
        }
        .overlay(alignment: .topTrailing) { spaceUnreadBadge(unread) }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            combinedSettingsButton
        }
    }

    /// Combined spaces are set up in Settings, under Behavior.
    @ViewBuilder private var combinedSettingsButton: some View {
        #if os(macOS)
        Button("Combined Spaces Settings\u{2026}", systemImage: "square.stack.3d.down.right") {
            UserDefaults.standard.set("Behavior", forKey: "settings.selectedPane")
            openSettings()
        }
        #endif
    }

    private func spaceButton(_ space: RoomSummary, unread: SpaceUnread?) -> some View {
        SpaceRailButton(
            isSelected: selectedSpaceId == space.id
        ) {
            onSpaceTapped?()
            selectedSpaceId = space.id
        } label: {
            SpaceAvatar(space: space, size: UIArea.spaces.size(36))
        }
        .help(space.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(space.name)
        .accessibilityAddTraits(selectedSpaceId == space.id ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            onSpaceTapped?()
            selectedSpaceId = space.id
        }
        .overlay(alignment: .topTrailing) {
            spaceUnreadBadge(unread)
        }
        .contextMenu {
            Button("Space Settings\u{2026}", systemImage: "gearshape") {
                onOpenSettings?(space)
            }
            Button("Invite to Space\u{2026}", systemImage: "person.badge.plus") {
                onInvite?(space)
            }
            Divider()
            Button("Leave Space", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                onLeaveSpace?(space)
            }
        }
    }

    private func subSpaceButton(_ space: RoomSummary, unread: SpaceUnread?) -> some View {
        SpaceRailButton(
            isSelected: selectedSpaceId == space.id, size: UIArea.spaces.size(26)
        ) {
            onSpaceTapped?()
            selectedSpaceId = space.id
        } label: {
            SpaceAvatar(space: space, size: UIArea.spaces.size(26))
        }
        .help(space.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(space.name)
        .accessibilityAddTraits(selectedSpaceId == space.id ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            onSpaceTapped?()
            selectedSpaceId = space.id
        }
        .overlay(alignment: .topTrailing) {
            spaceUnreadBadge(unread)
        }
        .contextMenu {
            Button("Space Settings\u{2026}", systemImage: "gearshape") {
                onOpenSettings?(space)
            }
            Button("Invite to Space\u{2026}", systemImage: "person.badge.plus") {
                onInvite?(space)
            }
            Divider()
            Button("Leave Space", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                onLeaveSpace?(space)
            }
        }
    }

    // MARK: - Helpers

    /// The space's unread messages on its picture, as chosen in the settings.
    private func spaceUnreadBadge(_ unread: SpaceUnread?) -> some View {
        SpaceUnreadBadge(unread: unread, isCompact: true)
            .allowsHitTesting(false)
    }
}

/// A single button in the space rail. The selected one wears a ring, as a
/// chosen picture does elsewhere on the system.
struct SpaceRailButton<Label: View>: View {
    let isSelected: Bool
    var size: CGFloat = 36
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            label
                .padding(UIArea.spaces.gap(4))
                .overlay {
                    RoundedRectangle(cornerRadius: (size + 8) * 0.28, style: .continuous)
                        .strokeBorder(.tint, lineWidth: 2)
                        .opacity(isSelected ? 1 : 0)
                }
                .brightness(isHovered && !isSelected ? 0.06 : 0)
                .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A hairline separating the Home button from space icons.
struct SpaceRailDivider: View {
    var body: some View {
        Capsule()
            .fill(.separator)
            .frame(width: 20, height: 1)
            .padding(.vertical, 2)
    }
}

// MARK: - Previews

#Preview("With Spaces") {
    @Previewable @State var selectedSpace: String?
    SpaceRail(selectedSpaceId: $selectedSpace)
        .environment(\.matrixService, PreviewMatrixService())
        .frame(height: 400)
        .background(.background)
}

#Preview("No Spaces") {
    @Previewable @State var selectedSpace: String?
    SpaceRail(selectedSpaceId: $selectedSpace)
        .frame(height: 300)
        .background(.background)
}

/// Keep parent edges in service order. Selecting a child only visits its
/// parents, including the case where several roots share the child.
struct SpaceRailHierarchy {
    let roots: [RoomSummary]
    var expanded: [String: [RoomSummary]] = [:]
    var selectionRoot: String?

    struct Membership {
        var roots = [RoomSummary]()
        var positions = [String: Int]()
        var parents = [String: Set<String>]()
        var children = [String: [RoomSummary]]()

        init(_ spaces: [RoomSummary]) {
            for space in spaces {
                let ids = space.parentSpaceIds
                if ids.isEmpty {
                    positions[space.id] = roots.count
                    roots.append(space)
                } else {
                    parents[space.id] = ids
                    for id in ids { children[id, default: []].append(space) }
                }
            }
        }
    }

    init(spaces: [RoomSummary], selected: String?) {
        self.init(membership: Membership(spaces), selected: selected)
    }

    init(membership: Membership, selected: String?) {
        roots = membership.roots
        guard let selected else { return }
        var open = membership.parents[selected] ?? []
        open.insert(selected)
        selectionRoot = open.compactMap { membership.positions[$0] }.min().map { membership.roots[$0].id }
        for id in open { expanded[id] = membership.children[id] }
    }
}

@MainActor @Observable
final class SpaceRailIndex {
    @ObservationIgnored private weak var owner: (any MatrixServiceProtocol)?
    @ObservationIgnored private var membership = SpaceRailHierarchy.Membership([])
    @ObservationIgnored private var dirty = OSAllocatedUnfairLock(initialState: true)
    private var revision = 0

    func hierarchy(service: any MatrixServiceProtocol, selected: String?) -> SpaceRailHierarchy {
        _ = revision
        if owner !== service || dirty.withLock({ $0 }) {
            owner = service
            let flag = OSAllocatedUnfairLock(initialState: false)
            dirty = flag
            membership = withObservationTracking {
                SpaceRailHierarchy.Membership(service.spaces)
            } onChange: { [weak self] in
                flag.withLock { $0 = true }
                Task { @MainActor [weak self] in
                    guard let self, dirty.withLock({ $0 }) else { return }
                    revision &+= 1
                }
            }
        }
        return SpaceRailHierarchy(membership: membership, selected: selected)
    }
}
