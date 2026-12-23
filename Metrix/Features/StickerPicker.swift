// StickerPicker.swift
//
// Chooses a sticker to send, and adds pictures to one's own

import ImageIO
import PhotosUI
import RelayInterface
import RelayKit
import SwiftUI
import UniformTypeIdentifiers

struct StickerPicker: View {
    let roomId: String
    let onSend: (Sticker) async throws -> Void

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var packs: [StickerPack]?
    @State private var picked: PhotosPickerItem?
    @State private var newImage: NewImage?
    @State private var newName = ""
    @State private var isNaming = false
    @State private var isWorking = false
    @State private var failure: String?

    private struct NewImage {
        let data: Data
        let width: Int
        let height: Int
    }

    var body: some View {
        SheetStack(title: "Stickers") {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: UIArea.compose.gap(16)) {
                    if let failure { Text(failure).foregroundStyle(.red) }
                    ForEach(packs ?? []) { pack in
                        VStack(alignment: .leading, spacing: UIArea.compose.gap(8)) {
                            HStack {
                                Text(pack.name).font(.headline)
                                Spacer()
                                if pack.isOwn {
                                    PhotosPicker(selection: $picked, matching: .images) {
                                        Label("Add Sticker", systemImage: "plus")
                                    }
                                    .buttonStyle(.bordered)
                                    .buttonBorderShape(.capsule)
                                }
                            }
                            if pack.stickers.isEmpty {
                                Text("Add a picture to make your first sticker.").foregroundStyle(.secondary)
                            }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: UIArea.compose.gap(8))], spacing: UIArea.compose.gap(8)) {
                                ForEach(pack.stickers) { sticker in
                                    Button { send(sticker) } label: { StickerImage(sticker: sticker) }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(sticker.body)
                                        .contextMenu {
                                            if pack.isOwn {
                                                Button("Remove", systemImage: "trash", role: .destructive) { remove(sticker) }
                                            }
                                        }
                                }
                            }
                        }
                    }
                }
                .padding(UIArea.compose.gap(20))
            }
            .overlay { if packs == nil, failure == nil || isWorking { ProgressView() } }
            .disabled(isWorking)
        }
        .sheetFrame(width: 440, height: 480)
        .task { await load() }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            perform {
                guard let data = try await item.loadTransferable(type: Data.self), let image = Self.shrink(data) else {
                    throw RoomToolError.unavailable
                }
                newImage = image
                newName = ""
                isNaming = true
            }
        }
        .alert("New Sticker", isPresented: $isNaming) {
            TextField("Name", text: $newName)
            Button("Add") {
                guard let newImage else { return }
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                perform {
                    guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
                    try await service.addSticker(
                        name: name, data: newImage.data, mimeType: "image/png", width: newImage.width, height: newImage.height
                    )
                    await load()
                }
            }
            Button("Cancel", role: .cancel) { newImage = nil }
        } message: {
            Text("Stickers are kept on your homeserver without encryption.")
        }
    }

    private func load() async {
        do {
            guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
            packs = try await service.stickerPacks(roomId: roomId)
        } catch {
            failure = error.readableDescription
        }
    }

    private func send(_ sticker: Sticker) {
        perform {
            try await onSend(sticker)
            dismiss()
        }
    }

    private func remove(_ sticker: Sticker) {
        perform {
            try await (matrixService as? MatrixService)?.removeSticker(sticker)
            await load()
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        isWorking = true
        failure = nil
        Task {
            defer { isWorking = false }
            do { try await action() } catch { failure = error.readableDescription }
        }
    }

    /// A sticker's usual size, as a new PNG: where and with what the picture
    /// was taken stays behind.
    private static func shrink(_ data: Data) -> NewImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 512
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return NewImage(data: output as Data, width: image.width, height: image.height)
    }
}

private struct StickerImage: View {
    let sticker: Sticker
    @Environment(\.matrixService) private var matrixService
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: "face.smiling").foregroundStyle(.secondary)
                }
            }
            .contentShape(.rect)
            .task {
                let data = await matrixService.mediaThumbnail(
                    mxcURL: sticker.url, mediaSourceJSON: nil, width: 200, height: 200
                )
                image = data.flatMap { NSImage(data: $0) }
            }
    }
}
