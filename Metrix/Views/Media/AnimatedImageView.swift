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
import ImageIO
import SwiftUI

/// A SwiftUI wrapper around `NSImageView` that plays animated GIF frames.
///
/// Standard SwiftUI `Image` renders only the first frame of a multi-frame GIF.
/// This view uses AppKit's `NSImageView` with `animates = true` to display the
/// full animation. When `isAnimating` is `false`, only the first frame is shown.
///
/// Use ``AnimatedImageView/init(data:isAnimating:)`` for local data, or
/// ``AnimatedImageView/init(url:isAnimating:)`` for remote URLs.
struct AnimatedImageView: NSViewRepresentable {
    /// The raw image data (GIF, PNG, JPEG, etc.).
    let data: Data?

    /// Whether the animation should play. When `false`, shows the first frame.
    let isAnimating: Bool
    var isWebP = false

    init(data: Data?, isAnimating: Bool = true, isWebP: Bool = false) {
        self.isWebP = isWebP
        self.data = data
        self.isAnimating = isAnimating
    }

    @MainActor
    final class Coordinator {
        var data: Data?
        var still: NSImage?
        var frames: [CGImage] = []
        var durations: [Double] = []
        var triedAnimation = false
        var task: Task<Void, Never>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSImageView {
        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.wantsLayer = true
        return imageView
    }

    func updateNSView(_ imageView: NSImageView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.data != data {
            coordinator.task?.cancel()
            coordinator.task = nil
            coordinator.frames = []
            coordinator.durations = []
            coordinator.triedAnimation = false
            coordinator.data = data
            coordinator.still = data.flatMap(NSImage.init(data:))
        }
        if coordinator.task == nil || !isAnimating { imageView.image = coordinator.still }
        imageView.animates = isAnimating && !isWebP
        guard isWebP, isAnimating, let data, !data.isEmpty else {
            coordinator.task?.cancel()
            coordinator.task = nil
            return
        }
        guard coordinator.task == nil else { return }
        guard !coordinator.triedAnimation || !coordinator.frames.isEmpty else { return }
        coordinator.task = Task { [weak imageView] in
            if !coordinator.triedAnimation {
                let decoded = await Self.animatedFrames(from: data)
                guard !Task.isCancelled else { return }
                coordinator.frames = decoded.frames
                coordinator.durations = decoded.durations
                coordinator.triedAnimation = true
            }
            guard !Task.isCancelled, coordinator.frames.count > 1 else {
                coordinator.task = nil
                return
            }
            var index = 0
            while !Task.isCancelled {
                imageView?.image = NSImage(cgImage: coordinator.frames[index], size: .zero)
                index = (index + 1) % coordinator.frames.count
                let delay = coordinator.durations[index == 0 ? coordinator.durations.count - 1 : index - 1]
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            coordinator.task = nil
        }
    }

    static func dismantleNSView(_ imageView: NSImageView, coordinator: Coordinator) {
        coordinator.task?.cancel()
    }

    /// Cap total decoded frames to 160 MB, matching the iOS player.
    @concurrent
    private static func animatedFrames(from data: Data) async -> (frames: [CGImage], durations: [Double]) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return ([], []) }
        let count = min(CGImageSourceGetCount(source), 500)
        guard count > 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return ([], []) }
        let scale = min(1, (10_000_000.0 / (Double(width) * Double(height) * Double(count))).squareRoot())
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(Double(max(width, height)) * scale)),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        var frames: [CGImage] = []
        var durations: [Double] = []
        for index in 0..<count {
            guard !Task.isCancelled else { return ([], []) }
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { continue }
            frames.append(frame)
            let frameProperties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let webP = frameProperties?[kCGImagePropertyWebPDictionary] as? [CFString: Any]
            let delay = (webP?[kCGImagePropertyWebPUnclampedDelayTime] as? Double)
                ?? (webP?[kCGImagePropertyWebPDelayTime] as? Double) ?? 0.1
            durations.append(delay.isFinite && delay >= 0.02 ? min(delay, 60) : 0.1)
        }
        return (frames, durations)
    }
}
