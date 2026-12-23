import Combine
import SwiftUI

struct AppearanceProfilesSection: View {
    @AppStorage(AppearanceProfile.key) private var data = Data("{}".utf8)
    @AppStorage(ProfileDevice.overrideKey(in: .standard)) private var overrideID = ""
    @AppStorage(ProfileDevice.phone.key) private var phoneID = ""
    @AppStorage(ProfileDevice.pad.key) private var padID = ""
    @AppStorage(ProfileDevice.mac.key) private var macID = ""
    @State private var name = ""
    @State private var editing: String?
    @State private var naming = false
    @State private var pendingDelete: String?
    @State private var pendingUpdate: String?
    @State private var feedback: String?
    @State private var applying = false
    @State private var current: AppearanceProfile?

    private var profiles: AppearanceProfile.Library? { AppearanceProfile.library(data) }

    var body: some View {
        Section {
            if let profiles {
                let names = AppearanceProfile.displayNames(profiles)
                ForEach(profiles.keys.sorted {
                    let a = names[$0] ?? "", b = names[$1] ?? ""
                    return a == b ? $0 < $1 : a.localizedStandardCompare(b) == .orderedAscending
                }, id: \.self) { id in
                    if let profile = profiles[id] { row(id, profile, label: names[id] ?? profile.name) }
                }
                if !profiles.isEmpty || !overrideID.isEmpty || !phoneID.isEmpty || !padID.isEmpty || !macID.isEmpty {
                    Menu {
                        assignment("This Device · " + String(ProfileDevice.installationID(in: .standard).prefix(8)), selection: $overrideID, names: names, local: true)
                        assignment("iPhone", selection: $phoneID, names: names)
                        assignment("iPad", selection: $padID, names: names)
                        assignment("Mac", selection: $macID, names: names)
                    } label: {
                        Label("Automatic Profiles", systemImage: "iphone.and.arrow.forward")
                    }
                    .accessibilityIdentifier("appearance.automaticProfiles")
                    Text("This device takes priority over its type. Automatic profiles keep appearance changes local. Apply manually to change the app icon.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    name = ""
                    editing = nil
                    naming = true
                } label: {
                    Label("Save Current Appearance…", systemImage: "plus.circle")
                }
                .accessibilityIdentifier("appearance.saveProfile")
            } else {
                Text("Saved profiles could not be read. Your data has been kept.")
            }
            if let feedback { Text(feedback).font(.callout).foregroundStyle(.secondary) }
        } header: {
            Text("Appearance Profiles")
        } footer: {
            let sync = SettingsSync.shared
            if !sync.isOn {
                Text("Saved on this device. Turn on “Sync Settings with iCloud” in Devices & Sync to share profiles and appearance changes.")
            } else if sync.isFull || !sync.isAvailable {
                Text("Saved on this device. Check Devices & Sync to resume syncing.")
            } else {
                Text("Settings Sync shares profiles and appearance changes through iCloud. The app icon changes only when you apply a profile here.")
            }
        }
        .disabled(applying)
        .onAppear { refreshCurrent() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .debounce(for: .milliseconds(180), scheduler: RunLoop.main)) { _ in
            refreshCurrent()
        }
        .onReceive(NotificationCenter.default.publisher(for: AppIconChoice.didApplyIcon)) { _ in
            refreshCurrent()
        }
        .alert(editing == nil ? "Save Appearance" : "Rename Profile", isPresented: $naming) {
            TextField("Profile Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") { saveName() }.disabled(trimmed.isEmpty || trimmed.count > 60)
        } message: { Text("Choose a name of up to 60 characters.") }
        .confirmationDialog("Replace this profile with the current appearance?", isPresented: presented($pendingUpdate),
                            titleVisibility: .visible, presenting: pendingUpdate) { id in
            Button("Replace", role: .destructive) {
                guard let profile = profiles?[id] else { return }
                write(.capture(profile.name, icon: .current, updating: profile), id: id)
            }
        }
        .confirmationDialog("Delete this profile from your saved appearances?", isPresented: presented($pendingDelete),
                            titleVisibility: .visible, presenting: pendingDelete) { id in
            Button("Delete", role: .destructive) { write(nil, id: id) }
        }
    }

    private func assignment(_ title: String, selection: Binding<String>, names: [String: String], local: Bool = false) -> some View {
        let selected = selection.wrappedValue
        let fallback = local ? "Use Device Type" : "None"
        let label = selected == ProfileDevice.manual ? "Manual" : names[selected] ?? fallback
        return Picker(title + " · " + label, selection: Binding(get: {
            let id = selection.wrappedValue
            return names[id] != nil || (local && id == ProfileDevice.manual) ? id : ""
        }, set: { value in
            selection.wrappedValue = value
            ProfileDevice.current.activate(in: .standard)
            refreshCurrent()
        })) {
            Text(fallback).tag("")
            if local { Text("Manual").tag(ProfileDevice.manual) }
            ForEach(names.keys.sorted { (names[$0] ?? "") < (names[$1] ?? "") }, id: \.self) { id in
                Text(names[id] ?? "").tag(id)
            }
        }
        .pickerStyle(.menu)
    }

    private func refreshCurrent() {
        current = .capture("", icon: .current)
    }

    private func presented(_ key: Binding<String?>) -> Binding<Bool> {
        Binding(get: { key.wrappedValue != nil }, set: { if !$0 { key.wrappedValue = nil } })
    }

    private func row(_ id: String, _ profile: AppearanceProfile, label: String) -> some View {
        HStack {
            let color = profile.values[AppearanceColor.accentKey].flatMap(AppearanceColor.init(rawValue:))
            Circle().fill(color?.color ?? .accentColor).frame(width: 12, height: 12).accessibilityHidden(true)
            Text(label).lineLimit(2).truncationMode(.middle)
            if let current, profile.matches(current) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                    .accessibilityLabel("Matches current appearance")
            }
            Spacer()
            Button("Apply") {
                applying = true
                if UserDefaults.standard.object(forKey: ProfileDevice.baselineKey) != nil {
                    overrideID = id
                    ProfileDevice.current.activate(in: .standard)
                }
                profile.apply()
                feedback = nil
                refreshCurrent()
                Task {
                    defer { applying = false }
                    if let icon = AppIconChoice(rawValue: profile.icon), icon != .current {
                        do {
                            try await icon.apply()
                            NotificationCenter.default.post(name: AppIconChoice.didApplyIcon, object: nil)
                        } catch { feedback = String(localized: "Appearance applied. The app icon could not be changed.") }
                    }
                }
            }
            .buttonStyle(.borderless)
            Menu {
                Button("Update from Current Appearance…") { pendingUpdate = id }
                Button("Rename…") { name = profile.name; editing = id; naming = true }
                Button("Delete…", role: .destructive) { pendingDelete = id }
            } label: { Label("Manage Profile", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func saveName() {
        guard let profiles else { return }
        guard !profiles.contains(where: { $0.key != editing && $0.value.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) else {
            feedback = String(localized: "A profile with that name already exists.")
            return
        }
        if let editing {
            guard var profile = profiles[editing] else { return }
            profile.name = trimmed
            write(profile, id: editing)
        } else {
            write(.capture(trimmed, icon: .current), id: UUID().uuidString)
        }
    }

    private func write(_ profile: AppearanceProfile?, id: String) {
        guard var library = profiles else { return }
        library[id] = profile
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(library), encoded.count < SettingsSync.largestValue else {
            feedback = String(localized: "No space for this profile. Delete an unused profile and try again.")
            return
        }
        data = encoded
        ProfileDevice.current.activate(in: .standard)
        feedback = nil
    }
}
