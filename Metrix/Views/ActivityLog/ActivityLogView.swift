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

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import RelayInterface
import SwiftUI
import UniformTypeIdentifiers

/// The root view for the Activity Log window.
///
/// Displays a scrollable table of diagnostic ``ActivityEvent`` entries captured from
/// the service layer, with filtering by category, severity, room, and free-text search.
/// Selecting an event reveals its full detail and metadata in a trailing inspector panel.
struct ActivityLogView: View {
    @Environment(\.activityLog) private var activityLog
    @Environment(\.matrixService) private var matrixService

    @State private var selectedEventIds: Set<UUID> = []
    @State private var showingInspector = false
    @State private var confirmingClear = false
    @State private var searchText = ""
    @State private var selectedCategories: Set<ActivityEvent.Category> = Set(ActivityEvent.Category.allCases)
    @State private var minimumSeverity: ActivityEvent.Severity = .debug
    @State private var selectedRoomId: String?
    @State private var isAutoScrollEnabled = true
    @State private var export: ActivityLogExport?
    @State private var isExporting = false

    private func filteredEvents(names: [String: String]) -> [ActivityEvent] {
        activityLog.events.filter { event in
            guard selectedCategories.contains(event.category) else { return false }
            guard event.severity >= minimumSeverity else { return false }
            if let roomFilter = selectedRoomId, event.roomId != roomFilter {
                return false
            }
            if !searchText.isEmpty {
                let roomDisplay = event.roomId.flatMap { names[$0] } ?? event.roomId ?? ""
                let haystack = "\(event.summary) \(event.detail ?? "") \(event.source) \(event.metadata["attempt"] ?? "") \(roomDisplay)"
                if !haystack.localizedStandardContains(searchText) {
                    return false
                }
            }
            return true
        }
    }

    /// Unique room IDs present in the current event buffer, sorted by display name.
    private func availableRoomIds(names: [String: String]) -> [String] {
        Array(Set(activityLog.events.compactMap(\.roomId)))
            .sorted { names[$0] ?? $0 < names[$1] ?? $1 }
    }

    private var selectedEvents: [ActivityEvent] {
        let ids = selectedEventIds
        return activityLog.events.filter { ids.contains($0.id) }
    }

    private var selectedEvent: ActivityEvent? {
        guard selectedEventIds.count == 1, let id = selectedEventIds.first else { return nil }
        return activityLog.events.first { $0.id == id }
    }

    var body: some View {
        // Share one index and one filtered snapshot across the table, menu,
        // inspector and export. A room rename is reflected on the next render.
        let names = Dictionary(matrixService.rooms.lazy.map { ($0.id, $0.name) },
                               uniquingKeysWith: { first, _ in first })
        let events = filteredEvents(names: names)
        eventTable(filteredEvents: events, names: names)
            .inspector(isPresented: $showingInspector) {
                detailPane(names: names)
                    .inspectorColumnWidth(min: 220, ideal: 300, max: 400)
            }
            .searchable(text: $searchText, prompt: "Filter events")
            .fileExporter(
                isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } }),
                document: export,
                contentType: .json,
                defaultFilename: "Metrix Activity Log"
            ) { _ in }
            // Not on the toolbar button: on macOS 27 it could not be dismissed there.
            .confirmationDialog("Clear all events?", isPresented: $confirmingClear) {
                Button("Clear", role: .destructive) {
                    activityLog.clear()
                    selectedEventIds = []
                }
            } message: {
                Text("This can\u{2019}t be undone.")
            }
            .toolbar {
                toolbarContent(filteredEvents: events, names: names)
            }
            .onChange(of: selectedEventIds) { _, newValue in
                if !newValue.isEmpty {
                    showingInspector = true
                }
            }
            .frame(minWidth: 700, minHeight: 400)
    }

    // MARK: - Event Table

    private func eventTable(filteredEvents: [ActivityEvent], names: [String: String]) -> some View {
        ScrollViewReader { proxy in
            Table(filteredEvents, selection: $selectedEventIds) {
                TableColumn("Time") { event in
                    Text(event.formattedTimestamp)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .width(min: 80, ideal: 96, max: 130)
                TableColumn("Severity") { event in
                    Label(event.severity.label, systemImage: "circle.fill")
                        .labelStyle(SeverityLabelStyle(color: Self.color(for: event.severity)))
                }
                .width(min: 70, ideal: 86, max: 110)
                TableColumn("Category") { event in
                    Label(event.category.label, systemImage: event.category.icon)
                }
                .width(min: 90, ideal: 110, max: 160)
                TableColumn("Event") { event in
                    Text(event.summary).help(event.summary)
                }
                .width(min: 180, ideal: 280)
                TableColumn("Source") { event in
                    Text(event.source).foregroundStyle(.secondary)
                }
                .width(min: 70, ideal: 100)
                TableColumn("Room") { event in
                    Text(event.roomId.map { names[$0] ?? $0 } ?? "").foregroundStyle(.secondary)
                }
                .width(min: 70, ideal: 100)
            }
            .alternatingRowBackgrounds(.disabled)
            .overlay {
                if activityLog.events.isEmpty {
                    ContentUnavailableView(
                        "No Activity Yet",
                        systemImage: "waveform.path.ecg",
                        description: Text("What Metrix does in the background is listed here.")
                    )
                } else if filteredEvents.isEmpty {
                    ContentUnavailableView(
                        "No Matching Events",
                        systemImage: "line.3.horizontal.decrease",
                        description: Text("Change the filters or the search.")
                    )
                }
            }
            .onCopyCommand {
                copySelectedEvents()
            }
            .onChange(of: activityLog.events.count) {
                if isAutoScrollEnabled, let lastId = filteredEvents.last?.id {
                    proxy.scrollTo(lastId, anchor: .bottom)
                }
            }
        }
    }

    // MARK: - Inspector Detail Pane

    @ViewBuilder
    private func detailPane(names: [String: String]) -> some View {
        if selectedEventIds.count > 1 {
            ContentUnavailableView(
                "\(selectedEventIds.count) Events Selected",
                systemImage: "doc.on.doc",
                description: Text("Press ⌘C to copy as JSON")
            )
        } else if let event = selectedEvent {
            Form {
                Section("Event") {
                    LabeledContent("Timestamp", value: event.formattedTimestamp)
                    LabeledContent("Category") {
                        Label(event.category.label, systemImage: event.category.icon)
                    }
                    LabeledContent("Severity") {
                        Text(event.severity.label)
                            .foregroundStyle(Self.color(for: event.severity))
                    }
                    LabeledContent("Source", value: event.source)
                }

                Section("Summary") {
                    Text(event.summary)
                        .textSelection(.enabled)
                }

                if let roomId = event.roomId {
                    Section("Room") {
                        if let name = names[roomId] {
                            LabeledContent("Name", value: name)
                        }
                        LabeledContent("ID") {
                            Text(roomId)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }

                if let detail = event.detail {
                    Section("Detail") {
                        Text(detail)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                if !event.metadata.isEmpty {
                    Section("Metadata") {
                        ForEach(event.metadata.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                            LabeledContent(key) {
                                Text(value)
                                    .font(.system(.body, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView(
                "No Selection",
                systemImage: "text.justify.left",
                description: Text("Select an event to view details")
            )
        }
    }

    // MARK: - Toolbar

    private var isFiltered: Bool {
        selectedCategories.count != ActivityEvent.Category.allCases.count
            || minimumSeverity != .debug
            || selectedRoomId != nil
    }

    @ToolbarContentBuilder
    private func toolbarContent(filteredEvents: [ActivityEvent], names: [String: String]) -> some ToolbarContent {
        ToolbarItemGroup {
            Toggle("Follow", systemImage: "arrow.down.to.line", isOn: $isAutoScrollEnabled)
                .help(isAutoScrollEnabled ? "Stop following new events" : "Follow new events")

            filterMenu(names: names)
        }

        ToolbarSpacer(.fixed)

        ToolbarItemGroup {
            Menu("Export", systemImage: "square.and.arrow.up") {
                Button("Export With Known Names Replaced") { exportEvents(filteredEvents, redacted: true) }
                Button("Export Everything") { exportEvents(filteredEvents, redacted: false) }
            } primaryAction: {
                exportEvents(filteredEvents, redacted: true)
            }
                .disabled(filteredEvents.isEmpty || isExporting)
                .help("Export filtered events as JSON. Names, IDs and addresses Metrix recognizes are replaced. Read the file before you share it.")
                .keyboardShortcut("s", modifiers: .command)
        }

        ToolbarSpacer(.fixed)

        ToolbarItem {
            Button("Clear", systemImage: "trash", role: .destructive) { confirmingClear = true }
                .disabled(activityLog.events.isEmpty)
                .help("Clear all events")
        }

        ToolbarSpacer(.fixed)

        ToolbarItem {
            Button("Inspector", systemImage: "sidebar.trailing") { showingInspector.toggle() }
                .help(showingInspector ? "Hide inspector" : "Show inspector")
        }
    }

    private func filterMenu(names: [String: String]) -> some View {
        Menu("Filter", systemImage: "line.3.horizontal.decrease") {
            Picker("Minimum Severity", selection: $minimumSeverity) {
                ForEach(ActivityEvent.Severity.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Room", selection: $selectedRoomId) {
                Text("All Rooms").tag(String?.none)
                ForEach(availableRoomIds(names: names), id: \.self) { roomId in
                    Text(names[roomId] ?? roomId).tag(String?.some(roomId))
                }
            }
            .pickerStyle(.menu)
            Section("Categories") {
                ForEach(ActivityEvent.Category.allCases) { category in
                    Toggle(category.label, systemImage: category.icon, isOn: Binding(
                        get: { selectedCategories.contains(category) },
                        set: { isOn in
                            if isOn { selectedCategories.insert(category) } else { selectedCategories.remove(category) }
                        }
                    ))
                }
            }
            Divider()
            Button("Show Everything") {
                selectedCategories = Set(ActivityEvent.Category.allCases)
                minimumSeverity = .debug
                selectedRoomId = nil
            }
            .disabled(!isFiltered)
        }
        .tint(isFiltered ? .accentColor : nil)
        .help("Filter events")
    }

    // MARK: - Export

    /// Encodes the selected events as JSON and places them on the pasteboard.
    private func copySelectedEvents() -> [NSItemProvider] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        var items: [NSItemProvider] = []
        items.reserveCapacity(selectedEventIds.count)

        for selectedEvent in selectedEvents {
            if let data = try? encoder.encode(selectedEvent),
               let string = String(data: data, encoding: .utf8) {
                items.append(NSItemProvider(object: string as NSString))
            }
        }

        return items
    }

    /// Encodes the currently filtered events as JSON and asks where to save them.
    private func exportEvents(_ filteredEvents: [ActivityEvent], redacted: Bool) {
        guard !isExporting else { return }
        isExporting = true
        let rooms = Dictionary(matrixService.rooms.lazy.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        Task {
            defer { isExporting = false }
            guard let data = await ActivityLogRedactor.export(filteredEvents, rooms: redacted ? rooms : nil) else { return }
            export = ActivityLogExport(data: data)
        }
    }

    static func color(for severity: ActivityEvent.Severity) -> Color {
        switch severity {
        case .debug: .gray
        case .info: .blue
        case .warning: .orange
        case .error: .red
        }
    }
}

/// The log as the JSON file it is exported to.
private struct ActivityLogExport: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// A dot in the colour of the severity before its name.
private struct SeverityLabelStyle: LabelStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: UIArea.pages.gap(6)) {
            configuration.icon
                .font(.system(size: 7))
                .foregroundStyle(color)
            configuration.title
        }
    }
}

// MARK: - Preview

#Preview("Activity Log") {
    ActivityLogView()
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 900, height: 600)
}
