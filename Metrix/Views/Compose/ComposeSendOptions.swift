#if os(iOS)
import SwiftUI
import UIKit

struct ComposeSendOptions: View {
    @Bindable var compose: ComposeViewModel
    var onSend: () -> Void
    var onVoice: () -> Void
    var onSchedule: ((Date) throws -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var editorFocused: Bool
    @State private var menu = SendMenuPresenter()
    @State private var editor = false
    @State private var schedule = false
    @State private var date = Date.now.addingTimeInterval(3600)
    @State private var error: String?
    private var canSchedule: Bool {
        onSchedule != nil && !compose.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && compose.attachments.isEmpty && compose.editingMessage == nil
    }
    var body: some View {
        Button {
            if !menu.isShown && compose.hasContent { onSend() }
        } label: { SendButtonLabel(isReady: compose.hasContent)
            .frame(width: UIArea.compose.size(48), height: UIArea.compose.size(44)).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showMenu()
            })
            .background { SendMenuSource(presenter: menu) }
            .onDisappear { menu.hide() }
            .accessibilityElement().accessibilityAddTraits(.isButton)
            .accessibilityLabel("Send").accessibilityHint(compose.hasContent ? "Touch and hold for more options" : "Nothing to send yet. Touch and hold for more options")
            .accessibilityAction { if compose.hasContent { onSend() } }
            .accessibilityActions {
                Button("Voice Message") { onVoice() }
                if compose.mentions.isEmpty { Button("Text Input") { editor = true } }
                if canSchedule { Button("Send Later") { schedule = true } }
            }
            .sheet(isPresented: $editor) { editorSheet }
            .sheet(isPresented: $schedule) { scheduleSheet }
    }
    private func showMenu() {
        menu.show(
            tint: .accentColor, typeSize: typeSize, canEdit: compose.mentions.isEmpty,
            canSchedule: canSchedule, isReady: compose.hasContent
        ) { choice in
            switch choice {
            case .voice: onVoice()
            case .editor: editor = true
            case .schedule: schedule = true
            }
        }
    }
    private var scheduleSheet: some View {

                NavigationStack {
                    Form {
                        DatePicker("Send at", selection: $date, in: Date.now.addingTimeInterval(60)...Date.now.addingTimeInterval(30 * 86400))
                            .datePickerStyle(.graphical)
                        Button("In 1 Hour") { date = .now.addingTimeInterval(3600) }
                        Button("Tonight 9 PM") { preset(hour: 21) }
                        Button("Tomorrow 9 AM") {
                            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: .now)!
                            date = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!
                        }
                        Section {
                            Button("Schedule") {
                                do { try onSchedule?(date); schedule = false } catch { self.error = error.localizedDescription }
                            }.disabled(!canSchedule || date < .now.addingTimeInterval(60))
                            if let error { Text(error).foregroundStyle(.red) }
                        } footer: {
                            Text("Sends from this device at the chosen time. If the app can't run, it sends the next time you open Metrix.")
                        }
                    }.navigationTitle("Send Later")
                        .onAppear { date = .now.addingTimeInterval(3600); error = nil }
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { schedule = false } } }
                }

    }
    private var editorSheet: some View {

                NavigationStack {
                    TextEditor(text: Binding(get: { compose.text }, set: { compose.userEditedText($0) })).padding()
                        .focused($editorFocused).onAppear { editorFocused = true }
                        .navigationTitle("Text Input")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editor = false } }
                            ToolbarItem(placement: .confirmationAction) { Button("Send") { editor = false; onSend() }.disabled(!compose.hasContent).keyboardShortcut(.return, modifiers: .command) }
                        }
                }

    }
    private func preset(hour: Int) {
        date = Calendar.current.nextDate(after: .now.addingTimeInterval(60), matching: DateComponents(hour: hour, minute: 0), matchingPolicy: .nextTime)!
    }
}
#endif
