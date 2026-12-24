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

import SwiftUI
import UniformTypeIdentifiers

/// A horizontal row of attachment thumbnails shown above the compose text field.
///
/// Each thumbnail displays a preview image or file-type icon with an overlaid remove
/// button. Image attachments include an inline alt-text editing field below the thumbnail.
struct AttachmentStagingView: View {
    @Bindable var compose: ComposeViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(iOS)
    @State private var editingPhoto: StagedAttachment?
    #endif

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: UIArea.compose.gap(10)) {
                ForEach(compose.attachments) { attachment in
                    AttachmentThumbnail(
                        attachment: attachment,
                        onEditPhoto: {
                            #if os(iOS)
                            compose.editingCaptionId = nil
                            editingPhoto = attachment
                            #endif
                        },
                        isEditingCaption: compose.editingCaptionId == attachment.id,
                        onEditCaption: {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                compose.editingCaptionId = attachment.id
                            }
                        },
                        onFinishCaption: {
                            compose.editingCaptionId = nil
                        },
                        onUpdateCaption: { newValue in
                            if let index = compose.attachments.firstIndex(
                                where: { $0.id == attachment.id }
                            ) {
                                compose.attachments[index].caption = newValue
                            }
                        },
                        onRemove: {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                compose.removeAttachment(id: attachment.id)
                            }
                        }
                    )
                }
            }
            .padding(.horizontal, UIArea.compose.gap(14))
            .padding(.top, UIArea.compose.gap(10))
            .padding(.bottom, UIArea.compose.gap(6))
        }
        .scrollIndicators(.hidden)
        #if os(iOS)
        .fullScreenCover(item: $editingPhoto) { photo in
            StagedPhotoEditor(photo: photo) { url, preview in
                guard let index = compose.attachments.firstIndex(where: {
                    $0.id == photo.id && $0.url == photo.url
                }) else { return false }
                let current = compose.attachments[index]
                compose.attachments[index] = current.replacingImage(url: url, thumbnail: preview)
                try? FileManager.default.removeItem(at: current.url)
                return true
            }
        }
        #endif
    }
}

/// An individual attachment thumbnail with an overlaid remove button.
///
/// Image attachments display an aspect-ratio-preserving preview with an alt-text
/// field below. Non-image attachments display a large file-type icon with the
/// filename underneath, similar to a Finder icon view.
struct AttachmentThumbnail: View {
    let attachment: StagedAttachment
    var onEditPhoto: () -> Void
    let isEditingCaption: Bool
    var onEditCaption: () -> Void
    var onFinishCaption: () -> Void
    var onUpdateCaption: (String) -> Void
    var onRemove: () -> Void

    @State private var captionText = ""

    private var isImage: Bool { attachment.thumbnail != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: UIArea.compose.gap(4)) {
            ZStack(alignment: .topTrailing) {
                #if os(iOS)
                if isImage, UTType(filenameExtension: attachment.url.pathExtension)?.conforms(to: .image) == true {
                    Button(action: onEditPhoto) {
                        thumbnailContent
                            .frame(width: 94, height: 94)
                            .overlay(alignment: .bottomLeading) {
                                Image(systemName: "pencil.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.white, .black.opacity(0.7))
                                    .padding(4)
                            }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit photo")
                    .accessibilityValue(attachment.filename)
                    .accessibilityIdentifier("attachment.editPhoto")
                } else {
                    thumbnailContent
                }
                #else
                thumbnailContent
                #endif

                Button("Remove \(attachment.filename)", systemImage: "xmark.circle.fill", action: onRemove)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .font(.title3)
                    .foregroundStyle(.white, .black.opacity(0.6))
                    .padding(UIArea.compose.gap(4))
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                    .contentShape(.rect)
                    #endif
            }

            if isImage {
                captionArea
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var thumbnailContent: some View {
        if let thumbnail = attachment.thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(thumbnail.size, contentMode: .fit)
                .frame(maxWidth: 80, maxHeight: 80)
                .clipShape(.rect(cornerRadius: Radius.medium, style: .continuous))
        } else {
            VStack(spacing: UIArea.compose.gap(4)) {
                Image(systemName: ComposeViewModel.iconName(for: attachment.url))
                    .font(.title)
                    .foregroundStyle(.secondary)
                Text(attachment.filename)
                    .font(.caption2)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
            }
            .frame(width: UIArea.compose.size(80), height: UIArea.compose.size(80))
            .background(.fill.tertiary, in: .rect(cornerRadius: Radius.medium, style: .continuous))
        }
    }

    @ViewBuilder
    private var captionArea: some View {
        if isEditingCaption {
            TextField("Alt text", text: $captionText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.caption)
                .lineLimit(1...4)
                .onSubmit { onFinishCaption() }
                .onAppear { captionText = attachment.caption }
                .onChange(of: captionText) { _, newValue in
                    onUpdateCaption(newValue)
                }
        } else {
            Button(action: onEditCaption) {
                Text(attachment.caption.isEmpty ? "Alt text" : attachment.caption)
                    .font(.caption)
                    .foregroundStyle(attachment.caption.isEmpty ? .tertiary : .secondary)
                    .lineLimit(1...2)
            }
            .buttonStyle(.plain)
        }
    }
}

#Preview {
    AttachmentStagingView(compose: {
        let vm = ComposeViewModel()
        vm.attachments = [
            StagedAttachment(
                url: URL(fileURLWithPath: "/tmp/photo.jpg"),
                filename: "photo.jpg",
                thumbnail: nil
            ),
            StagedAttachment(
                url: URL(fileURLWithPath: "/tmp/document.pdf"),
                filename: "document.pdf",
                thumbnail: nil,
                caption: "Project brief"
            ),
        ]
        return vm
    }())
    .frame(width: 400)
}
