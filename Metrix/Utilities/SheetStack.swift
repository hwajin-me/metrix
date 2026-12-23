// SheetStack.swift

import SwiftUI

/// What a sheet is there to do, as its main button.
struct SheetAction {
    let title: LocalizedStringKey
    var role: ButtonRole? = .confirm
    var isDisabled = false
    /// Shows progress in place of the title while the work is under way.
    var isBusy = false
    let perform: () -> Void
}

/// The frame every sheet stands in. On iPhone and iPad a navigation bar with
/// the title and the buttons; on the Mac a large title, the content on the
/// sheet's own ground and the buttons at its foot.
struct SheetStack<Content: View>: View {
    let title: LocalizedStringKey
    var message: LocalizedStringKey?
    /// A field that filters the content.
    var search: Binding<String>?
    var searchPrompt: LocalizedStringKey = "Search"
    /// Left out where choosing in the content is the action.
    var action: SheetAction?
    /// Another way to go on, beside the main one.
    var secondaryAction: SheetAction?
    /// Nil where there is nothing to cancel and the main button closes.
    var cancelTitle: LocalizedStringKey? = "Cancel"
    var onCancel: (() -> Void)?
    @ViewBuilder let content: Content

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            header
            if let search { SheetSearchField(text: search, prompt: searchPrompt) }
            content
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let action { footer(action) }
        }
        .glassSheet()
        #else
        NavigationStack {
            searchable
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if let cancelTitle {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(cancelTitle, role: .close, action: cancel)
                        }
                    }
                    if let action, secondaryAction == nil {
                        ToolbarItem(placement: .confirmationAction) { button(action, isDefault: true) }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if let action, let secondaryAction { choices(action, secondaryAction) }
                }
        }
        #endif
    }

    private func cancel() {
        if let onCancel { onCancel() } else { dismiss() }
    }

    @ViewBuilder
    private func button(_ action: SheetAction, isDefault: Bool = false) -> some View {
        Button(role: action.role, action: action.perform) {
            ZStack {
                Text(action.title).opacity(action.isBusy ? 0 : 1)
                if action.isBusy { ProgressView().controlSize(.small) }
            }
        }
        .disabled(action.isDisabled || action.isBusy)
        // Return never destroys anything.
        .keyboardShortcut(isDefault && action.role != .destructive ? .defaultAction : nil)
    }

    #if os(macOS)
    private var header: some View {
        HStack(alignment: .top, spacing: UIArea.pages.gap(12)) {
            VStack(alignment: .leading, spacing: UIArea.pages.gap(4)) {
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if action == nil {
                Button("Close", systemImage: "xmark", role: .close, action: cancel)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .keyboardShortcut(.cancelAction)
                    .help("Close")
            }
        }
        .padding(.horizontal, UIArea.pages.gap(20))
        .padding(.top, UIArea.pages.gap(20))
        .padding(.bottom, UIArea.pages.gap(8))
    }

    private func footer(_ action: SheetAction) -> some View {
        GlassEffectContainer(spacing: UIArea.pages.gap(10)) {
            HStack(spacing: UIArea.pages.gap(10)) {
                Spacer()
                if let cancelTitle {
                    Button(cancelTitle, role: .cancel, action: cancel)
                        .buttonStyle(.glass)
                        .keyboardShortcut(.cancelAction)
                }
                if let secondaryAction { button(secondaryAction).buttonStyle(.glass) }
                button(action, isDefault: true)
                    .buttonStyle(.glassProminent)
                    .tint(action.role == .destructive ? .red : nil)
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
        .padding(UIArea.pages.gap(20))
    }
    #else
    /// Two ways on, where a navigation bar has room for one.
    private func choices(_ action: SheetAction, _ other: SheetAction) -> some View {
        GlassEffectContainer(spacing: UIArea.pages.gap(12)) {
            VStack(spacing: UIArea.pages.gap(12)) {
                button(action, isDefault: true).buttonStyle(.glassProminent)
                button(other).buttonStyle(.glass)
            }
            .buttonSizing(.flexible)
            .controlSize(.large)
        }
        .padding()
    }

    @ViewBuilder
    private var searchable: some View {
        if let search {
            content.searchable(text: search, prompt: Text(searchPrompt))
        } else {
            content
        }
    }
    #endif
}

#if os(macOS)
/// The filter of a sheet, where `searchable` would put the field in a toolbar
/// the sheet does not have.
struct SheetSearchField: View {
    @Binding var text: String
    let prompt: LocalizedStringKey
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: UIArea.pages.gap(6)) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .labelsHidden()
                .focused($isFocused)
            if !text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, UIArea.pages.gap(12))
        .frame(height: UIArea.pages.size(32))
        .background(.fill.tertiary, in: .capsule)
        .padding(.horizontal, UIArea.pages.gap(20))
        .padding(.vertical, UIArea.pages.gap(8))
        .onAppear { isFocused = true }
    }
}
#endif

/// One step of a sheet that leads through something: a symbol, or progress
/// where the sheet waits, over what is happening.
struct SheetStep: View {
    var symbol: String?
    var tint: Color = .accentColor
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?

    @ScaledMetric(relativeTo: .largeTitle) private var symbolSize = 44

    var body: some View {
        VStack(spacing: UIArea.pages.gap(12)) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: symbolSize))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            } else {
                ProgressView().controlSize(.large)
            }
            Text(title).font(.title3.bold())
            if let detail {
                Text(detail).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
    }
}

extension View {
    /// A text field standing by itself, outside the rows of a form.
    func sheetField() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, UIArea.pages.gap(14))
            .padding(.vertical, UIArea.pages.gap(8))
            .background(.fill.tertiary, in: .rect(cornerRadius: Radius.large, style: .continuous))
    }
}

extension View {
    /// Lets the window show through a sheet over it where the window is glass.
    func glassSheet() -> some View { modifier(GlassSheet()) }
}

private struct GlassSheet: ViewModifier {
    @Environment(\.usesGlassTheme) private var usesGlass

    func body(content: Content) -> some View {
        #if os(macOS)
        if usesGlass {
            content
                .background { WindowGlass(leastTint: 0.5) }
                .background(GlassWindowConfigurator(usesGlass: true, isMain: false))
                .presentationBackground(.clear)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
