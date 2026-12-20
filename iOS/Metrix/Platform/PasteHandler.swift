// Copyright 2026 Denis Florent Media Group SRL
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

import UIKit
import UniformTypeIdentifiers

/// The recipient is the field that received Paste. A global notification
/// would attach a private file to every open compose bar, including threads.
enum PasteHandler {
    static func supports(_ pasteboard: UIPasteboard) -> Bool {
        pasteboard.hasImages || pasteboard.contains(pasteboardTypes: [
            UTType.fileURL.identifier, UTType.movie.identifier, UTType.mpeg4Movie.identifier,
            UTType.quickTimeMovie.identifier, UTType.pdf.identifier, UTType.audio.identifier
        ]) || (!pasteboard.hasStrings && pasteboard.hasURLs == false && pasteboard.numberOfItems > 0)
    }

    static func stage(_ providers: [NSItemProvider], receive: @escaping @MainActor ([URL]) -> Void,
                      failed: @escaping @MainActor () -> Void) -> Bool {
        let batch = Batch()
        for provider in providers {
            let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            let file = types.contains(.fileURL)
            let type = types.first { $0.conforms(to: .movie) || $0.conforms(to: .image) || $0.conforms(to: .audio) }
                ?? types.first { $0.conforms(to: .data) && !$0.conforms(to: .text) && !$0.conforms(to: .url)
                    && $0.preferredFilenameExtension != nil && !$0.conforms(to: .rtf) && !$0.conforms(to: .rtfd) }
            guard file || type != nil else { continue }
            let index = batch.count
            batch.count += 1
            let suggested = provider.suggestedName.map { URL(fileURLWithPath: $0).lastPathComponent }
            if file {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    guard let data, let source = URL(dataRepresentation: data, relativeTo: nil), source.isFileURL else {
                        Task { @MainActor in batch.finish(index, nil, receive, failed) }; return
                    }
                    let scoped = source.startAccessingSecurityScopedResource()
                    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                    let result = copy(source, named: source.lastPathComponent)
                    Task { @MainActor in batch.finish(index, result, receive, failed) }
                }
            } else if let type {
                provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { source, _ in
                    guard let source else { Task { @MainActor in batch.finish(index, nil, receive, failed) }; return }
                    var name = suggested ?? "Attachment"
                    if (name as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension { name += "." + ext }
                    let result = copy(source, named: name)
                    Task { @MainActor in batch.finish(index, result, receive, failed) }
                }
            }
        }
        return batch.count > 0
    }

    // Providers finish out of order. Deliver one batch in clipboard order.
    @MainActor private final class Batch {
        var count = 0
        private var completed = 0
        private var files: [Int: URL] = [:]

        func finish(_ index: Int, _ url: URL?, _ receive: ([URL]) -> Void, _ failed: () -> Void) {
            files[index] = url
            completed += 1
            guard completed == count else { return }
            if !files.isEmpty { receive((0..<count).compactMap { files[$0] }) }
            if files.count < count { failed() }
        }
    }

    private nonisolated static func copy(_ source: URL, named name: String) -> URL? {
        guard let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        let target = URL.temporaryDirectory.appending(path: UUID().uuidString + "-" + name)
        do {
            try FileManager.default.copyItem(at: source, to: target)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: target.path)
            return target
        } catch {
            try? FileManager.default.removeItem(at: target)
            return nil
        }
    }
}
