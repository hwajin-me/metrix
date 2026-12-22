import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// Converts still images for clients that can't display WebP or SVG.
public enum UploadPNG {
    @concurrent
    public static func encode(_ url: URL, maxSide: Int) async throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        try Task.checkCancellation()
        if url.pathExtension.lowercased() == "svg" {
            return try await renderSVG(data, maxSide: maxSide)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSide
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return output as Data
    }

    /// Decode as an image, never as a web document. Only the canvas pixels leave the app.
    @MainActor
    private static func renderSVG(_ data: Data, maxSide: Int) async throws -> Data {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let renderer = WKWebView(frame: .zero, configuration: config)
        let result = try await renderer.callAsyncJavaScript("""
            const image = new Image();
            image.src = 'data:image/svg+xml;base64,' + input;
            await image.decode();
            const w = image.naturalWidth, h = image.naturalHeight;
            if (!w || !h) throw new Error('Invalid image size');
            const scale = limit / Math.max(w, h);
            const canvas = document.createElement('canvas');
            canvas.width = Math.max(1, Math.round(w * scale));
            canvas.height = Math.max(1, Math.round(h * scale));
            canvas.getContext('2d').drawImage(image, 0, 0, canvas.width, canvas.height);
            return canvas.toDataURL('image/png').split(',')[1];
            """, arguments: ["input": data.base64EncodedString(), "limit": maxSide],
            in: nil, contentWorld: .defaultClient)
        guard let string = result as? String, let png = Data(base64Encoded: string), !png.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return png
    }
}
