import ImageIO
import PhotosUI
import RelayInterface
import enum RelayKit.ConversationPreferences
import enum RelayKit.AppGroup
import SwiftUI

/// Private to this account and device. The conversation prefix makes sign-out
/// remove the icon and its thumbnail along with the conversation background.
enum ConversationIcon {
    static func key(owner: String, room: String) -> String {
        ConversationPreferences.key(account: owner, room: room) + ".icon"
    }

    static func shape(_ size: CGFloat) -> AnyShape {
        let fraction = AppearanceLayout.shared[.roomCorners]
        if fraction >= 1 { return AnyShape(Circle()) }
        return AnyShape(RoundedRectangle(cornerRadius: size * fraction / 2, style: .continuous))
    }

    static let choices = ["💬","❤️","⭐️","🏠","🚀","🎨","🎧","📚","🍀","🌙","🐶","🐱","☕️","🎮","⚽️","🌊","✈️","🌻","🍎","💼"]

    @concurrent static func thumbnail(_ data: Data) async throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 768
        ]
        let result = NSMutableData()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(result, "public.jpeg" as CFString, 1, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        let side = min(image.width, image.height)
        let rect = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        guard let square = image.cropping(to: rect) else { throw CocoaError(.fileReadCorruptFile) }
        CGImageDestinationAddImage(destination, square, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return result as Data
    }

    static func save(_ jpeg: Data, key: String) throws {
        let url = ConversationPreferences.photoURL(key: key)
        var folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try jpeg.write(to: url, options: [.atomic, .completeFileProtection])
    }

    /// Render the same user-selected icon for system banners, without sharing
    /// the original file or a contact thumbnail with other processes.
    @MainActor static func notificationImage(owner: String, room: String) -> Data? {
        let key = key(owner: owner, room: room)
        guard let value = UserDefaults.standard.string(forKey: key), !value.isEmpty else { return nil }
        let image: CGImage?
        if value.hasPrefix("photo:") {
            guard let source = CGImageSourceCreateWithURL(ConversationPreferences.photoURL(key: key) as CFURL, nil) else { return nil }
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 144
            ] as CFDictionary)
        } else {
            guard choices.contains(value) else { return nil }
            image = ImageRenderer(content: Text(value).font(.system(size: 84))
                .frame(width: 144, height: 144).background(Color.accentColor.opacity(0.16))).cgImage
        }
        let data = NSMutableData()
        guard let image, let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    @MainActor static func updateBanner(owner: String, room: String) {
        #if os(iOS)
        let image = NotificationPreview.current == .nothing ? nil : notificationImage(owner: owner, room: room)
        NotificationArtwork.set(image, root: AppGroup.containerURL, owner: owner, room: room)
        #endif
    }

    #if os(iOS)
    @MainActor static func publishExisting(owner: String, rooms: [RoomSummary]) {
        guard let root = AppGroup.containerURL else { return }
        guard NotificationPreview.current != .nothing else {
            NotificationArtwork.forget(root, owner: owner)
            return
        }
        for room in rooms where !room.isSpace {
            guard let value = UserDefaults.standard.string(forKey: key(owner: owner, room: room.id)),
                  !value.isEmpty, !FileManager.default.fileExists(atPath: NotificationArtwork.url(root, owner: owner, room: room.id).path)
            else { continue }
            updateBanner(owner: owner, room: room.id)
        }
    }
    #endif
}

struct ConversationIconButton: View {
    let room: RoomSummary
    let owner: String
    @State private var presenting = false

    var body: some View {
        Button {
            presenting = true
        } label: {
            Label("Change Conversation Icon", systemImage: "photo.circle")
        }
        .accessibilityIdentifier("room.changeIcon")
        .sheet(isPresented: $presenting) {
            ConversationIconPicker(room: room, owner: owner)
        }
    }
}

private struct ConversationIconPicker: View {
    let room: RoomSummary
    let owner: String
    let key: String
    @AppStorage private var value: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.matrixService) private var service
    @State private var picked: PhotosPickerItem?
    @State private var failed = false

    init(room: RoomSummary, owner: String) {
        self.room = room
        self.owner = owner
        key = ConversationIcon.key(owner: owner, room: room.id)
        _value = AppStorage(wrappedValue: "", key)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    ContactAvatarView(room: room, size: 94)
                    Text(room.name).font(.headline).multilineTextAlignment(.center)
                    Text("Only you see this icon on this device. Signing out removes it.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    PhotosPicker(selection: $picked, matching: .images) {
                        Label("Choose Photo", systemImage: "photo").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                    if picked != nil { ProgressView("Preparing Photo…") }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 12)], spacing: 12) {
                        ForEach(ConversationIcon.choices, id: \.self) { symbol in
                            Button { replace(with: symbol) } label: {
                                Text(symbol).font(.system(size: 30))
                                    .frame(width: 54, height: 54)
                                    .background(.quaternary, in: ConversationIcon.shape(54))
                                    .overlay { if value == symbol { ConversationIcon.shape(54).stroke(Color.accentColor, lineWidth: 2) } }
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("room.icon." + symbol)
                        }
                    }
                    if !value.isEmpty {
                        Button("Use Default Icon") { replace(with: "") }
                            .accessibilityIdentifier("room.defaultIcon")
                            .controlSize(.large).buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .disabled(picked != nil)
            }
            .navigationTitle("Conversation Icon")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .alert("Couldn’t Update Icon", isPresented: $failed) { Button("OK") {} }
            .task(id: picked) {
                guard let item = picked else { return }
                defer { if picked == item { picked = nil } }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let jpeg = try await ConversationIcon.thumbnail(data)
                    guard !Task.isCancelled, service.userId() == owner else { return }
                    try ConversationIcon.save(jpeg, key: key)
                    value = "photo:" + UUID().uuidString
                    ConversationIcon.updateBanner(owner: owner, room: room.id)
                    dismiss()
                } catch { if !Task.isCancelled { failed = true } }
            }
        }
        #if os(macOS)
        .frame(width: 410, height: 610)
        #endif
    }

    private func replace(with symbol: String) {
        guard service.userId() == owner else { return }
        let file = ConversationPreferences.photoURL(key: key)
        do {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            value = symbol
            ConversationIcon.updateBanner(owner: owner, room: room.id)
            dismiss()
        } catch { failed = true }
    }
}

/// Versioned identity prevents a reused row from showing another room's photo.
struct PersonalConversationAvatar: View {
    let room: RoomSummary
    let size: CGFloat
    let key: String
    @AppStorage private var value: String
    @State private var photo: (version: String, image: PlatformImage)?
    @State private var unavailableVersion: String?
    private static let cache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 32
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    init(room: RoomSummary, size: CGFloat, owner: String) {
        self.room = room
        self.size = size
        key = ConversationIcon.key(owner: owner, room: room.id)
        _value = AppStorage(wrappedValue: "", key)
    }

    var body: some View {
        let version = key + value
        Group {
            if value.hasPrefix("photo:") {
                if unavailableVersion == version {
                    DefaultConversationAvatar(room: room, size: size)
                } else if let photo, photo.version == version {
                    AvatarPhoto(image: photo.image, size: size)
                } else {
                    if let cached = Self.cache.object(forKey: version as NSString) {
                        AvatarPhoto(image: cached, size: size)
                    } else {
                        ConversationIcon.shape(size).fill(.quaternary)
                    }
                }
            } else if !value.isEmpty {
                ConversationIcon.shape(size).fill(Color.accentColor.opacity(0.16))
                    .overlay { Text(value).font(.system(size: size * 0.56)) }
            } else {
                DefaultConversationAvatar(room: room, size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(ConversationIcon.shape(size))
        .transaction { $0.animation = nil }
        .task(id: version) {
            guard value.hasPrefix("photo:") else { photo = nil; return }
            if let cached = Self.cache.object(forKey: version as NSString) {
                photo = (version, cached)
                return
            }
            let url = ConversationPreferences.photoURL(key: key)
            let image = await ImageDecoding.decodedThumbnail(file: url, maxPixelSize: 384)
            guard !Task.isCancelled, key + value == version else { return }
            if let image {
                Self.cache.setObject(image, forKey: version as NSString, cost: 384 * 384 * 4)
                photo = (version, image)
                unavailableVersion = nil
            } else {
                photo = nil
                unavailableVersion = version
            }
        }
    }
}
