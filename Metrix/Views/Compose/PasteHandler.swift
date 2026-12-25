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

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import OSLog

private let logger = Logger(subsystem: "Relay", category: "PasteHandler")

/// Monitors Cmd+V key events and intercepts paste when the system pasteboard
/// contains file URLs (Finder copy), raw image data, or raw video data — but
/// not plain text, which is left for the TextField to handle normally.
@Observable
final class PasteHandler {
    var pastedURLs: [URL]?
    private var monitor: Any?

    /// - Parameter input: Returns the compose field files are pasted into.
    func startMonitoring(input: @escaping () -> NSTextView?) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v"
            else { return event }

            // Another window, or another field in this one: not ours to take.
            // With no field in focus, as after a click in the timeline, the
            // files still go to the compose bar.
            guard let field = input(), let window = event.window, window === field.window else { return event }
            let focused = window.firstResponder
            if focused !== field, let other = focused as? NSTextView, other.isEditable { return event }

            if self?.extractPastedContent() == true { return nil }
            return event
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    deinit {
        MainActor.assumeIsolated {
            stopMonitoring()
        }
    }

    // MARK: - Extraction

    private func extractPastedContent() -> Bool {
        guard let urls = Self.attachmentURLs(from: .general) else { return false }
        pastedURLs = urls
        return true
    }

    /// Whether a paste would attach something, without writing any of it out.
    static func hasAttachment(on pasteboard: NSPasteboard) -> Bool {
        if pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            return true
        }
        if pasteboard.string(forType: .string) != nil { return false }
        return pasteboard.availableType(from: imageTypes.map(\.type) + videoTypes.map(\.type)) != nil
    }

    /// The files a paste attaches, or `nil` when it is text's to take.
    static func attachmentURLs(from pasteboard: NSPasteboard) -> [URL]? {

        // File URLs from Finder or other file managers. Checked first because
        // Finder also puts the filename as plain text on the pasteboard.
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return urls
        }

        // Plain text without file URLs — let the TextField handle it.
        if pasteboard.string(forType: .string) != nil { return nil }

        // Raw image data (screenshots, "Copy Image", etc.)
        if let url = extractRawImage(from: pasteboard) {
            return [url]
        }

        // Raw video data
        if let url = extractRawVideo(from: pasteboard) {
            return [url]
        }

        return nil
    }

    // MARK: - Raw Image

    /// Image pasteboard types in preference order. TIFF is last because it is
    /// the generic macOS image pasteboard format and needs conversion to PNG.
    private static let imageTypes: [(type: NSPasteboard.PasteboardType, ext: String)] = [
        (.png, ".png"),
        (NSPasteboard.PasteboardType("public.jpeg"), ".jpg"),
        (NSPasteboard.PasteboardType("com.compuserve.gif"), ".gif"),
        (NSPasteboard.PasteboardType("org.webmproject.webp"), ".webp"),
        (NSPasteboard.PasteboardType("public.svg-image"), ".svg"),
        (NSPasteboard.PasteboardType("public.heic"), ".heic"),
        (.tiff, ".png"),
    ]

    private static func extractRawImage(from pasteboard: NSPasteboard) -> URL? {
        for (type, ext) in imageTypes {
            guard let rawData = pasteboard.data(forType: type) else { continue }

            let data: Data
            if type == .tiff {
                guard let rep = NSBitmapImageRep(data: rawData),
                      let png = rep.representation(using: .png, properties: [:])
                else { continue }
                data = png
            } else {
                data = rawData
            }

            let tempURL = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString + "-Pasted Image" + ext)
            do {
                try data.write(to: tempURL)
                return tempURL
            } catch {
                logger.error("Failed to write pasted image to temp file: \(error)")
                continue
            }
        }
        return nil
    }

    // MARK: - Raw Video

    private static let videoTypes: [(type: NSPasteboard.PasteboardType, ext: String)] = [
        (NSPasteboard.PasteboardType("public.mpeg-4"), ".mp4"),
        (NSPasteboard.PasteboardType("com.apple.quicktime-movie"), ".mov"),
        (NSPasteboard.PasteboardType("public.avi"), ".avi"),
    ]

    private static func extractRawVideo(from pasteboard: NSPasteboard) -> URL? {
        for (type, ext) in videoTypes {
            guard let data = pasteboard.data(forType: type) else { continue }

            let tempURL = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString + "-Pasted Video" + ext)
            do {
                try data.write(to: tempURL)
                return tempURL
            } catch {
                logger.error("Failed to write pasted video to temp file: \(error)")
                continue
            }
        }
        return nil
    }
}
