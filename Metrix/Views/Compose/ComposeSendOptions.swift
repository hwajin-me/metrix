#if os(iOS)
import SwiftUI
import UIKit

struct ComposeSendOptions: View {
    @Bindable var compose: ComposeViewModel
    var onSend: () -> Void
    var onVoice: () -> Void
    var onSchedule: ((Date) throws -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        Image(systemName: "arrow.up")
            .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
            .frame(width: 36, height: 30)
            .background(compose.hasContent ? Color.accentColor : Color.secondary.opacity(0.45), in: .capsule)
            .frame(width: 48, height: 40).contentShape(Rectangle())
            .gesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.25)) { menu = true }
            }.exclusively(before: TapGesture().onEnded { if compose.hasContent { onSend() } }))
            .accessibilityElement().accessibilityAddTraits(.isButton)
            .accessibilityLabel("Send").accessibilityHint("Touch and hold for more options")
            .accessibilityAction { if compose.hasContent { onSend() } }
            .accessibilityAction(named: "Voice Message") { onVoice() }
            .accessibilityAction(named: "Text Input") { if compose.mentions.isEmpty { editor = true } }
            .accessibilityAction(named: "Send Later") { if canSchedule { schedule = true } }
            .popover(isPresented: $menu, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                ScrollView {
                    VStack(spacing: 0) {
                        row("Voice Message", icon: "waveform", color: .red) { menu = false; onVoice() }
                        row("Text Input", icon: "text.alignleft", color: .blue) { menu = false; editor = true }
                            .disabled(!compose.mentions.isEmpty)
                        if !compose.mentions.isEmpty {
                            Text("Text Input unavailable with mentions").font(.caption).foregroundStyle(.secondary)
                        }
                        row("Send Later", icon: "clock", color: .orange) { menu = false; schedule = true }
                            .disabled(!canSchedule)
                    }.padding(.horizontal, 14).padding(.vertical, 8)
                }
                .frame(width: 230).frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
                .scaleEffect(reduceMotion || appeared ? 1 : 0.85, anchor: .bottomTrailing)
                .opacity(appeared ? 1 : 0)
                .onAppear { withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.25)) { appeared = true } }
                .onDisappear { appeared = false }
                .presentationCompactAdaptation(.popover).presentationBackground(.clear)
                .simultaneousGesture(DragGesture().onEnded { if $0.translation.height > 35 { menu = false } })
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
            .sheet(isPresented: $editor) {
                NavigationStack {
                    TextEditor(text: $compose.text).padding()
                        .navigationTitle("Text Input")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editor = false } }
                            ToolbarItem(placement: .confirmationAction) { Button("Send") { editor = false; onSend() }.disabled(!compose.hasContent) }
                        }
                }
            }
            .sheet(isPresented: $schedule) {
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
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { schedule = false } } }
                }
            }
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
