// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import RelayInterface
import SwiftUI

extension EnvironmentValues {
    /// Resizable tiles can share a thumbnail across adjacent display sizes.
    @Entry var avatarRequestSize: CGFloat? = nil
}

/// An avatar that displays a user's or room's profile image, falling back to colored initials.
///
/// When an `mxcURL` is provided, the view asynchronously loads a thumbnail from the Matrix
/// homeserver. If no URL is available or the download fails, a deterministic colored shape
/// with the entity's initials is shown instead.
///
/// By default the avatar clips to a circle. Pass a custom `shape` to use a different
/// clip shape (e.g. a rounded rectangle for space avatars).
struct AvatarView: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.avatarRequestSize) private var requestSize

    /// The display name used to generate initials. Also used for the fallback
    /// background color when ``colorID`` is `nil`.
    let name: String

    /// The `mxc://` URL for the avatar image, or `nil` to always show initials.
    let mxcURL: String?

    /// The diameter of the avatar in points.
    let size: CGFloat

    /// A stable identifier (e.g. a Matrix user ID) used to derive the fallback
    /// background color. When `nil`, the ``name`` is used instead. Pass a user
    /// ID here so that the avatar's color matches other UI elements (like message
    /// bubbles) that derive color from the same identifier.
    var colorID: String?

    /// The clip shape applied to the avatar. Defaults to a circle.
    var shape: AnyShape = AnyShape(Circle())

    /// Drawn in place of letters when that is the person's choice, or the name has none.
    var symbol = "person.fill"

    @AppStorage(AvatarStyle.key) private var style = AvatarStyle.standard
    @AppStorage(AvatarContent.key) private var content = AvatarContent.standard

    private struct Request: Equatable {
        let url: String?
        let size: CGFloat
    }

    @State private var loaded: (request: Request, image: NSImage)?

    var body: some View {
        let request = Request(url: mxcURL, size: max(size, requestSize ?? size).rounded(.up))
        // A persistent slot owns layout and clipping, including during the
        // navigation transition when a thumbnail replaces the placeholder.
        Color.clear
            .frame(width: size, height: size)
            .overlay {
                if let image = displayedImage {
                    AvatarPhoto(image: image, size: size)
                        .transition(.identity)
                } else {
                    initialsView.transition(.identity)
                }
            }
            .clipShape(shape)
            .transaction { $0.animation = nil }
            .task(id: request) {
                guard let mxcURL else { loaded = nil; return }
                guard loaded?.request != request else { return }
                guard let image = await matrixService.avatarThumbnail(mxcURL: mxcURL, size: request.size),
                      !Task.isCancelled else { return }
                loaded = (request, image)
            }
    }

    private var displayedImage: NSImage? {
        guard let mxcURL else { return nil }
        if let loaded, loaded.request.url == mxcURL { return loaded.image }
        return matrixService.cachedAvatar(mxcURL: mxcURL)
    }

    private var initialsView: some View {
        let id = colorID ?? name
        return shape
            .fill(style.fill(for: id))
            .overlay {
                Group {
                    if let text = content.text(for: name) {
                        Text(text)
                            .font(.system(size: size * (content == .letter ? 0.46 : 0.4), weight: .medium, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: size * (symbol == "person.2.fill" ? 0.36 : 0.46)))
                    }
                }
                .foregroundStyle(style.ink(for: id))
            }
            .frame(width: size, height: size)
    }
}

/// Draw into a square surface. A wide or tall image never creates an
/// oversized image layer that can escape a mask during a cell transition.
struct AvatarPhoto: View {
    let image: NSImage
    let size: CGFloat

    var body: some View {
        Canvas { context, bounds in
            let source = image.size
            guard source.width > 0, source.height > 0 else { return }
            let scale = max(bounds.width / source.width, bounds.height / source.height)
            let width = source.width * scale
            let height = source.height * scale
            context.clip(to: Path(CGRect(origin: .zero, size: bounds)))
            context.draw(Image(nsImage: image), in: CGRect(
                x: (bounds.width - width) / 2, y: (bounds.height - height) / 2,
                width: width, height: height
            ))
        }
        .frame(width: size, height: size)
    }
}

#Preview("Initials") {
    HStack(spacing: 16) {
        AvatarView(name: "Alice Smith", mxcURL: nil, size: 48)
        AvatarView(name: "Bob", mxcURL: nil, size: 36)
        AvatarView(name: "Charlie Davis", mxcURL: nil, size: 28)
    }
    .padding()
}

#Preview("Sizes") {
    VStack(spacing: 12) {
        AvatarView(name: "Metrix User", mxcURL: nil, size: 64)
        AvatarView(name: "Metrix User", mxcURL: nil, size: 36)
        AvatarView(name: "Metrix User", mxcURL: nil, size: 24)
    }
    .padding()
}
