#if os(iOS)
import SwiftUI
import UIKit

/// What the send button offers when it is held.
enum SendMenuChoice {
    case voice, editor, schedule
}

/// The menu over a blurred screen, in a window of its own: above the keyboard,
/// which stays up, and without the arrow and second background of a popover.
@MainActor
final class SendMenuPresenter {
    /// The view the menu rises from.
    weak var source: UIView?
    private var window: UIWindow?
    private var resign: (any NSObjectProtocol)?
    private var watch: Task<Void, Never>?
    /// The one on screen: the keys still go to the text field beneath.
    private static weak var current: SendMenuPresenter?

    /// Escape in the text field. False when there was no menu to close.
    static func hideCurrent() -> Bool {
        guard let current, current.isShown else { return false }
        current.hide()
        return true
    }

    var isShown: Bool { window != nil }

    func show(
        tint: Color, typeSize: DynamicTypeSize, canEdit: Bool, canSchedule: Bool, isReady: Bool,
        pick: @escaping (SendMenuChoice) -> Void
    ) {
        guard window == nil, let source, let below = source.window, let scene = below.windowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = Self.aboveKeyboard
        window.overrideUserInterfaceStyle = below.traitCollection.userInterfaceStyle
        let host = UIHostingController(rootView: SendMenuOverlay(
            anchor: source.convert(source.bounds, to: nil), canEdit: canEdit, canSchedule: canSchedule, isReady: isReady,
            finish: { [weak self, weak window] choice in
                // Taken away while it was closing: nothing was chosen.
                guard let self, let window, self.window === window else { return }
                hide()
                if let choice { pick(choice) }
            })
            .tint(tint)
            .dynamicTypeSize(typeSize))
        // The keyboard is beneath, not something to make room for.
        host.safeAreaRegions = .container
        host.view.backgroundColor = .clear
        host.view.accessibilityViewIsModal = true
        window.rootViewController = host
        window.isHidden = false
        self.window = window
        Self.current = self
        // Gone before the lock's cover, or the app switcher, is put up.
        resign = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
        UIAccessibility.post(notification: .screenChanged, argument: host.view)
        // A call or a sheet that comes up beneath takes the screen.
        let presented = Self.presentations(in: below)
        watch = Task { [weak self, weak below] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self else { return }
                guard let below, self.source?.window === below, Self.presentations(in: below) == presented else { return hide() }
            }
        }
    }

    func hide() {
        if let resign { NotificationCenter.default.removeObserver(resign) }
        resign = nil
        watch?.cancel()
        watch = nil
        guard let window else { return }
        self.window = nil
        window.isHidden = true
        window.rootViewController = nil
        UIAccessibility.post(notification: .screenChanged, argument: source)
    }

    private static func presentations(in window: UIWindow) -> Int {
        var count = 0
        var next = window.rootViewController?.presentedViewController
        while let controller = next { count += 1; next = controller.presentedViewController }
        return count
    }

    /// The keyboard's own window is at 10 000 001.
    private static let aboveKeyboard = UIWindow.Level(rawValue: 10_000_002)
}

/// Tells the presenter where the button is.
struct SendMenuSource: UIViewRepresentable {
    let presenter: SendMenuPresenter

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        presenter.source = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { presenter.source = view }
}

/// The send button's own picture, drawn again above the blur.
struct SendButtonLabel: View {
    let isReady: Bool

    var body: some View {
        Image(systemName: "arrow.up")
            .font(.system(size: UIArea.sendMenu.size(15), weight: .bold)).foregroundStyle(.white)
            .frame(width: UIArea.sendMenu.size(36), height: UIArea.sendMenu.size(30))
            .background(isReady ? Color.accentColor : Color.secondary.opacity(0.45), in: .capsule)
    }
}

/// The menu itself, which Settings shows too.
struct SendMenuPanel: View {
    let canEdit: Bool
    let canSchedule: Bool
    let pick: (SendMenuChoice) -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        .frame(maxWidth: UIArea.sendMenu.size(280))
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.scaled(28)))
        .contentShape(.rect(cornerRadius: Radius.scaled(28)))
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Voice Message", icon: "waveform", color: .red) { pick(.voice) }
            row("Text Input", icon: "text.alignleft", color: .blue) { pick(.editor) }
                .disabled(!canEdit)
            if !canEdit {
                Text("Text Input unavailable with mentions").font(.caption).foregroundStyle(.secondary)
                    .padding(.leading, UIArea.sendMenu.gap(44)).padding(.bottom, UIArea.sendMenu.gap(6))
            }
            row("Send Later", icon: "clock", color: .orange) { pick(.schedule) }
                .disabled(!canSchedule)
        }
        .padding(.horizontal, UIArea.sendMenu.gap(18)).padding(.vertical, UIArea.sendMenu.gap(10))
    }

    private func row(_ label: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: UIArea.sendMenu.gap(14)) {
                Image(systemName: icon).font(.system(size: UIArea.sendMenu.size(14), weight: .medium)).foregroundStyle(.white)
                    .frame(width: UIArea.sendMenu.size(30), height: UIArea.sendMenu.size(30)).background(color, in: .circle)
                Text(label).font(.body).foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 48)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

private struct SendMenuOverlay: View {
    let anchor: CGRect
    let canEdit: Bool
    let canSchedule: Bool
    let isReady: Bool
    let finish: (SendMenuChoice?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @State private var shown = false
    @State private var closing = false

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.12))
                    .opacity(shown ? 1 : 0)
                    .contentShape(.rect)
                    .onTapGesture { close(nil) }
                    .accessibilityLabel("Close Menu")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("sendMenu.backdrop")
                SendButtonLabel(isReady: isReady)
                    .position(x: anchor.midX, y: anchor.midY)
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                menu
                    .scaleEffect(shown || reduceMotion ? 1 : 0.6, anchor: .bottomTrailing)
                    .opacity(shown ? 1 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.leading, UIArea.sendMenu.gap(12))
                    .padding(.trailing, max(12, direction == .rightToLeft ? anchor.minX : space.size.width - anchor.maxX))
                    .padding(.top, UIArea.sendMenu.gap(60))
                    .padding(.bottom, max(12, space.size.height - anchor.minY + 6))
            }
            // Turned or resized, the button is elsewhere.
            .onChange(of: space.size) { old, _ in if old != .zero { finish(nil) } }
        }
        .ignoresSafeArea()
        .onAppear { withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.78)) { shown = true } }
        .accessibilityAction(.escape) { close(nil) }
    }

    private var menu: some View {
        SendMenuPanel(canEdit: canEdit, canSchedule: canSchedule) { close($0) }
            .simultaneousGesture(DragGesture().onEnded { if $0.translation.height > 35 { close(nil) } })
    }

    private func close(_ choice: SendMenuChoice?) {
        guard !closing else { return }
        closing = true
        withAnimation(.easeOut(duration: 0.16)) { shown = false } completion: { finish(choice) }
    }
}
#endif
