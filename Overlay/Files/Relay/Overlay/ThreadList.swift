// ThreadList.swift (this fork's overlay)
//
// The conversation's overflow menu: its threads, media and widgets
// (Overlay/Patches/0005-thread-list.patch).

import RelayInterface
import RelayKit
import SwiftUI

extension View {
    /// Offers the room's threads in the toolbar, unless this already is one.
    func threadList(roomId: String, isThread: Bool, onOpenThread: ((String) -> Void)?) -> some View {
        modifier(ThreadListModifier(roomId: roomId, onOpen: isThread ? nil : onOpenThread))
    }
}

private struct ThreadListModifier: ViewModifier {
    let roomId: String
    let onOpen: ((String) -> Void)?

    private enum Sheet: String, Identifiable {
        case threads, media, widgets
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @State private var chosen: String?

    func body(content: Content) -> some View {
        if let onOpen {
            content
                .toolbar {
                    ToolbarItemGroup(placement: .secondaryAction) {
                        Button("Threads", systemImage: "bubble.left.and.text.bubble.right") { sheet = .threads }
                        Button("Media", systemImage: "photo.on.rectangle.angled") { sheet = .media }
                        Button("Widgets", systemImage: "square.grid.2x2") { sheet = .widgets }
                    }
                }
                .sheet(item: $sheet) {
                    // The thread opens in a sheet of its own on iPhone, which
                    // has to wait until this one has gone.
                    if let chosen { onOpen(chosen) }
                    chosen = nil
                } content: { sheet in
                    switch sheet {
                    case .threads:
                        ThreadListSheet(roomId: roomId) { rootEventId in
                            chosen = rootEventId
                            self.sheet = nil
                        }
                    case .media: MediaGallery(roomId: roomId)
                    case .widgets: WidgetList(roomId: roomId)
                    }
                }
        } else {
            content
        }
    }
}

private struct ThreadListSheet: View {
    let roomId: String
    let onSelect: (String) -> Void

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var threads: [ThreadRow]?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView("Threads could not be loaded", systemImage: "exclamationmark.triangle",
                                           description: Text(failure))
                } else if let threads, threads.isEmpty {
                    ContentUnavailableView("No Threads", systemImage: "bubble.left.and.text.bubble.right")
                } else if let threads {
                    List(threads) { thread in
                        Button { onSelect(thread.id) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Started by \(thread.sender)")
                                HStack {
                                    Text("^[\(thread.replies) reply](inflect: true)")
                                    Spacer()
                                    Text(thread.latest, format: .relative(presentation: .named))
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Threads")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
        .sheetFrame(width: 320, height: 360)
        .task {
            do {
                guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
                threads = try await service.threads(roomId: roomId)
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
