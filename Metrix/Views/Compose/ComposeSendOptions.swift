#if os(iOS)
import SwiftUI
import UIKit

struct ComposeSendOptions: View {
    @Bindable var compose: ComposeViewModel
    var onSend: () -> Void
    var onVoice: () -> Void
    var onSchedule: ((Date) throws -> Void)?
    @AppStorage("compose.voiceShortcut") private var voiceShortcut = true
    @AppStorage("compose.optionsOnTap") private var optionsOnTap = false
    @FocusState private var editorFocused: Bool
    @State private var editor = false
    @State private var schedule = false
    @State private var date = Date.now.addingTimeInterval(3600)
    @State private var error: String?
    private var canSchedule: Bool {
        onSchedule != nil && !compose.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && compose.attachments.isEmpty && compose.editingMessage == nil
    }
    @ViewBuilder private var choices: some View {
        if compose.hasContent && optionsOnTap { Button("Send Now", systemImage: "arrow.up") { onSend() } }
        Button("Voice Message", systemImage: "waveform", action: onVoice)
        if compose.mentions.isEmpty { Button("Text Input", systemImage: "text.cursor") { editor = true } }
        if canSchedule { Button("Send Later", systemImage: "clock") { schedule = true } }
    }

    var body: some View {
        Group {
            if compose.hasContent && !optionsOnTap {
                Menu { choices } label: {
                    SendButtonLabel()
                } primaryAction: {
                    if compose.hasContent { onSend() }
                }
                .accessibilityLabel("Send")
                .accessibilityHint("Touch and hold for more options")
            } else if !compose.hasContent && voiceShortcut {
                Menu { choices } label: {
                    Image(systemName: "mic")
                        .font(.system(size: UIArea.compose.size(15)))
                        .frame(width: UIArea.compose.size(34), height: UIArea.compose.size(34))
                        .contentShape(Circle())
                        .glassEffect(.regular.interactive(), in: .circle)
                } primaryAction: {
                    onVoice()
                }
                .frame(width: UIArea.compose.size(48), height: UIArea.compose.size(44))
                .accessibilityLabel("Record a voice message")
                .accessibilityHint("Touch and hold for more options")
            } else {
                Menu { choices } label: {
                    Image(systemName: "ellipsis.circle").frame(width: UIArea.compose.size(48), height: UIArea.compose.size(44)).contentShape(Rectangle())
                }
                .accessibilityLabel("Message options")
            }
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .sheet(isPresented: $editor) { editorSheet }
        .sheet(isPresented: $schedule) { scheduleSheet }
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
