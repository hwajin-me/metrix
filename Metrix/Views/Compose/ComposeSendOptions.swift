#if os(iOS)
import SwiftUI
import UIKit

struct ComposeSendOptions: View {
    @Bindable var compose: ComposeViewModel
    var onSend: () -> Void
    var onVoice: () -> Void
    var onSchedule: ((Date) throws -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var editorFocused: Bool
    @State private var pending: String?
    @State private var menu = false
    @State private var appeared = false
    @State private var editor = false
    @State private var schedule = false
    @State private var date = Date.now.addingTimeInterval(3600)
    @State private var error: String?
    private var canSchedule: Bool {
        onSchedule != nil && !compose.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && compose.attachments.isEmpty && compose.editingMessage == nil
    }
    var body: some View {
        Button {
            if !menu && compose.hasContent { onSend() }
        } label: { Image(systemName: "arrow.up")
            .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
            .frame(width: 36, height: 30)
            .background(compose.hasContent ? Color.accentColor : Color.secondary.opacity(0.45), in: .capsule)
            .frame(width: 48, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                menu = true
            })
            .accessibilityElement().accessibilityAddTraits(.isButton)
            .accessibilityLabel("Send").accessibilityHint(compose.hasContent ? "Touch and hold for more options" : "Nothing to send yet. Touch and hold for more options")
            .accessibilityAction { if compose.hasContent { onSend() } }
            .accessibilityActions {
                Button("Voice Message") { onVoice() }
                if compose.mentions.isEmpty { Button("Text Input") { editor = true } }
                if canSchedule { Button("Send Later") { schedule = true } }
            }
            .popover(isPresented: $menu, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) { optionsMenu }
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
    private var optionsMenu: some View {

                ScrollView {
                    VStack(spacing: 0) {
                        row("Voice Message", icon: "waveform", color: .red) { pending = "voice"; menu = false }
                        row("Text Input", icon: "text.alignleft", color: .blue) { pending = "editor"; menu = false }
                            .disabled(!compose.mentions.isEmpty)
                        if !compose.mentions.isEmpty {
                            Text("Text Input unavailable with mentions").font(.caption).foregroundStyle(.secondary)
                        }
                        row("Send Later", icon: "clock", color: .orange) { pending = "schedule"; menu = false }
                            .disabled(!canSchedule)
                    }.padding(.horizontal, 14).padding(.vertical, 8)
                }
                .frame(minWidth: 230, idealWidth: 290, maxWidth: 320).frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
                .scaleEffect(reduceMotion || appeared ? 1 : 0.85, anchor: .bottomTrailing)
                .opacity(reduceMotion || appeared ? 1 : 0)
                .onAppear { if reduceMotion { appeared = true } else { withAnimation(.spring(duration: 0.25)) { appeared = true } } }
                .onDisappear {
                    appeared = false
                    let action = pending; pending = nil
                    Task { @MainActor in
                        await Task.yield()
                        if action == "editor" { editor = true }
                        if action == "schedule" { schedule = true }
                        if action == "voice" { onVoice() }
                    }
                }
                .presentationCompactAdaptation(.popover).presentationBackground(.clear)
                .simultaneousGesture(DragGesture().onEnded { if $0.translation.height > 35 { menu = false } })

    }
    private func preset(hour: Int) {
        date = Calendar.current.nextDate(after: .now.addingTimeInterval(60), matching: DateComponents(hour: hour, minute: 0), matchingPolicy: .nextTime)!
    }
    private func row(_ label: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 14)).foregroundStyle(.white)
                    .frame(width: 28, height: 28).background(color, in: .circle)
                Text(label).font(.body).foregroundStyle(.primary)
                Spacer(minLength: 0)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label)
    }
}
#endif
