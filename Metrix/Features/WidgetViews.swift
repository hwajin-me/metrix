// WidgetViews.swift
//
// A room's widgets, from the conversation's menu: the list, the question
// asked before one opens, and the page itself.

import RelayInterface
import RelayKit
import SwiftUI
import WebKit

struct WidgetList: View {
    let roomId: String
    var onClose: (() -> Void)?

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var widgets: [RoomWidget]?
    @State private var canEdit = false
    @State private var asked: RoomWidget?
    @State private var removing: RoomWidget?
    @State private var opened: Opened?
    @State private var isAdding = false
    @State private var name = ""
    @State private var address = ""
    @State private var isWorking = false
    @State private var failure: String?

    private struct Opened: Hashable {
        let widget: RoomWidget
        let allowsRoomAccess: Bool
    }

    /// On the Mac the page takes the place of the list in the column.
    private var page: Opened? {
        #if os(macOS)
        opened
        #else
        nil
        #endif
    }

    var body: some View {
        RoomPanelFrame(
            title: page.map { "\($0.widget.name)" } ?? "Widgets",
            onBack: page == nil ? nil : { opened = nil },
            onClose: onClose ?? { dismiss() }
        ) {
            if canEdit, page == nil {
                Button("Add Widget", systemImage: "plus") { isAdding = true }
                    .help("Add Widget")
            }
        } content: {
            Group {
                if let page {
                    WidgetPage(roomId: roomId, widget: page.widget, allowsRoomAccess: page.allowsRoomAccess)
                } else {
                    list
                }
            }
            #if os(iOS)
            .navigationDestination(item: $opened) {
                WidgetPage(roomId: roomId, widget: $0.widget, allowsRoomAccess: $0.allowsRoomAccess)
                    .navigationTitle($0.widget.name)
            }
            #endif
            .disabled(isWorking)
            .confirmationDialog(
                "Open \(asked?.name ?? "")?",
                isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
                titleVisibility: .visible, presenting: asked
            ) { widget in
                Button("Open") { opened = Opened(widget: widget, allowsRoomAccess: false) }
                Button("Open and Let It Read and Send Messages Here") {
                    opened = Opened(widget: widget, allowsRoomAccess: true)
                }
            } message: { widget in
                Text("This page comes from \(widget.host) and was added by \(widget.addedBy). It can learn your Matrix ID, name and picture, and this room's ID.")
            }
            .confirmationDialog("Remove widget from room?",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing
            ) { widget in
                Button("Remove from Room", role: .destructive) {
                    perform {
                        try await service().removeWidget(widget, roomId: roomId)
                        widgets?.removeAll { $0 == widget }
                    }
                }
            } message: { widget in
                Text("This removes \(widget.name) from \(widget.host) for everyone in the room.")
            }
            .alert("Add Widget", isPresented: $isAdding) {
                TextField("Name", text: $name)
                TextField("https://", text: $address)
                Button("Add") {
                    let (title, page) = (name.trimmingCharacters(in: .whitespacesAndNewlines), address)
                    perform {
                        guard let url = URL(string: page.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                            throw RoomToolError.unavailable
                        }
                        try await service().addWidget(roomId: roomId, name: title.isEmpty ? url.host() ?? "Widget" : title, url: url)
                        (name, address) = ("", "")
                        await load()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Everyone in this room will see it.")
            }
        }
        .task {
            await load()
            canEdit = await (matrixService as? MatrixService)?.canEditWidgets(roomId: roomId) ?? false
        }
    }

    @ViewBuilder
    private var list: some View {
        if let widgets, !widgets.isEmpty {
            List {
                if let failure { failureText(failure) }
                ForEach(widgets) { row($0) }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        } else if widgets != nil {
            ContentUnavailableView {
                Label("No Widgets", systemImage: "square.grid.2x2")
            } description: {
                if let failure { failureText(failure) }
                Text("Widgets are web pages everyone in the room can open, such as a shared document or a poll.")
            } actions: {
                if canEdit { Button("Add Widget\u{2026}") { isAdding = true } }
            }
        } else if let failure {
            ContentUnavailableView(
                "Widgets Could Not Be Loaded", systemImage: "exclamationmark.triangle", description: Text(failure)
            )
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func failureText(_ failure: String) -> some View { Text(failure).foregroundStyle(.red) }

    private func row(_ widget: RoomWidget) -> some View {
        HStack(spacing: 12) {
            Button { asked = widget } label: {
                HStack(spacing: 12) {
                    Image(systemName: "macwindow")
                        .foregroundStyle(.tint)
                        .frame(width: 32, height: 32)
                        .background(.fill.tertiary, in: .rect(cornerRadius: Radius.small, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(widget.name)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        Text(widget.host)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if canEdit {
                Menu("More", systemImage: "ellipsis") {
                    Button("Remove from Room", systemImage: "trash", role: .destructive) { removing = widget }
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
                .fixedSize()
            }
        }
        .padding(.vertical, 6)
    }

    private func service() throws -> MatrixService {
        guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
        return service
    }

    private func load() async {
        if matrixService is DemoMatrixService { widgets = []; return }
        do { widgets = try await service().widgets(roomId: roomId) } catch { failure = error.readableDescription }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        isWorking = true
        failure = nil
        Task {
            defer { isWorking = false }
            do { try await action() } catch { failure = error.readableDescription }
        }
    }
}

private struct WidgetPage: View {
    let roomId: String
    let widget: RoomWidget
    let allowsRoomAccess: Bool

    @Environment(\.matrixService) private var matrixService
    @Environment(\.openURL) private var openURL
    @State private var connection: WidgetConnection?
    @State private var failure: String?

    var body: some View {
        Group {
            if let connection {
                WidgetWebView(connection: connection) { openURL($0) }
            } else if let failure {
                ContentUnavailableView("The widget could not be opened", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard connection == nil else { return }
            do {
                guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
                connection = try await service.open(widget, roomId: roomId, allowsRoomAccess: allowsRoomAccess)
            } catch {
                failure = error.readableDescription
            }
        }
        .onDisappear { connection?.stop() }
    }
}

/// The page, and the widget API between it and the SDK.
private final class WidgetCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private static let name = "metrixWidget"
    /// Passes on what a widget says to its client. The page has no frame
    /// around it, so what it posts to its parent reaches its own window.
    private static let script = """
    window.addEventListener("message", (event) => {
      const data = event.data;
      if (!data || event.source !== window) return;
      const isRequest = data.api === "fromWidget" && !data.response;
      const isReply = data.api === "toWidget" && data.response;
      if (isRequest || isReply) window.webkit.messageHandlers.\(name).postMessage(JSON.stringify(data));
    });
    """

    let webView: WKWebView
    private let connection: WidgetConnection
    private let openURL: (URL) -> Void

    init(connection: WidgetConnection, openURL: @escaping (URL) -> Void) {
        self.connection = connection
        self.openURL = openURL
        let configuration = WKWebViewConfiguration()
        // Nothing a widget stores outlives it, and none sees another's.
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakHandler(self), name: Self.name)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.load(URLRequest(url: connection.url))
    }

    /// Once the page has loaded, or has spoken first. What it said before
    /// waits in the connection.
    private func start() {
        connection.start { [weak webView] message in
            // As an argument, never as source: a message is anyone's text.
            webView?.callAsyncJavaScript(
                "window.postMessage(JSON.parse(message), window.origin)", arguments: ["message": message],
                in: nil, in: .page, completionHandler: nil
            )
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) { start() }

    func close() {
        connection.stop()
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // Only the page the person agreed to, not one it went on to.
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.protocol == "https", origin.host == connection.url.host(),
              (origin.port == 0 ? 443 : origin.port) == connection.url.port ?? 443,
              let text = message.body as? String else { return }
        start()
        connection.send(text)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        // Frames inside the page are the page's business.
        guard action.targetFrame?.isMainFrame ?? true else { return .allow }
        if action.targetFrame != nil, url.scheme == "https", url.host() == connection.url.host(), url.port == connection.url.port {
            return .allow
        }
        if action.navigationType == .linkActivated, url.scheme == "https" { openURL(url) }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision { .deny }
}

/// The content controller keeps its handlers alive, and the web view keeps it.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

#if os(macOS)
private struct WidgetWebView: NSViewRepresentable {
    let connection: WidgetConnection
    let openURL: (URL) -> Void

    func makeCoordinator() -> WidgetCoordinator { WidgetCoordinator(connection: connection, openURL: openURL) }
    func makeNSView(context: Context) -> WKWebView { context.coordinator.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: WidgetCoordinator) { coordinator.close() }
}
#else
private struct WidgetWebView: UIViewRepresentable {
    let connection: WidgetConnection
    let openURL: (URL) -> Void

    func makeCoordinator() -> WidgetCoordinator { WidgetCoordinator(connection: connection, openURL: openURL) }
    func makeUIView(context: Context) -> WKWebView { context.coordinator.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: WidgetCoordinator) { coordinator.close() }
}
#endif
