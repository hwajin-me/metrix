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

import ImageIO
import RelayInterface
import SwiftUI
import UIKit

/// The iOS counterpart of the Mac's animated image view: plays a GIF's
/// frames, or shows the first one when `isAnimating` is off.
///
/// Frames are decoded at no more than the animated-image pixel budget the
/// Mac applies; a larger animation shows its first frame only.
struct AnimatedImageView: View {
    let data: Data?
    let isAnimating: Bool
    let isWebP: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var slot = UUID()
    @State private var visible = false

    var body: some View {
        let active = visible && isAnimating && scenePhase == .active
        InlineImageRenderer(data: data, isAnimating: active && InlinePlayback.shared.permits(slot), isWebP: isWebP)
            .onAppear { visible = true }
            .onChange(of: active, initial: true) { _, playing in
                InlinePlayback.shared.request(slot, active: playing)
            }
            .onDisappear {
                visible = false
                InlinePlayback.shared.request(slot, active: false)
            }
    }
}

private struct InlineImageRenderer: UIViewRepresentable {
    let data: Data?
    let isAnimating: Bool
    let isWebP: Bool

    init(data: Data?, isAnimating: Bool = true, isWebP: Bool = false) {
        self.data = data
        self.isAnimating = isAnimating
        self.isWebP = isWebP
    }

    /// Paused rows keep only the still frame.
    @MainActor
    final class Coordinator {
        var data: Data?
        var still: UIImage?
        var animated: UIImage?
        var task: Task<Void, Never>?
        /// Whether `task` decodes the animation rather than only the still.
        var taskAnimates = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        return imageView
    }

    func updateUIView(_ imageView: UIImageView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.data != data {
            coordinator.task?.cancel()
            coordinator.task = nil
            coordinator.data = data
            coordinator.still = nil
            coordinator.animated = nil
            imageView.image = nil
        }
        guard let data else { return }

        if !isAnimating { coordinator.animated = nil }
        if let ready = isAnimating ? coordinator.animated : coordinator.still {
            coordinator.task?.cancel()
            coordinator.task = nil
            if imageView.image !== ready { imageView.image = ready }
            return
        }
        // Paused or resumed while decoding: start over with what is now wanted.
        if coordinator.task != nil {
            guard coordinator.taskAnimates != isAnimating else { return }
            coordinator.task?.cancel()
        }
        let isAnimating = isAnimating
        coordinator.taskAnimates = isAnimating
        coordinator.task = Task { [weak imageView] in
            // The first frame comes quickly and stands in for the rest.
            if coordinator.still == nil {
                let still = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: 960)
                guard !Task.isCancelled else { return }
                coordinator.still = still
                imageView?.image = still
            }
            if isAnimating {
                let animated = await AnimatedImageView.animatedImage(from: data, isWebP: isWebP, pixelBudget: 4_000_000)
                guard !Task.isCancelled else { return }
                coordinator.animated = animated ?? coordinator.still
                imageView?.image = coordinator.animated
            }
            coordinator.task = nil
        }
    }

    static func dismantleUIView(_ imageView: UIImageView, coordinator: Coordinator) {
        coordinator.task?.cancel()
    }

}

extension AnimatedImageView {
    // One full-screen animation can use 10 MP. Each inline animation gets 4 MP.

    /// The animation, or `nil` when there is none or it is too large to play.
    @concurrent
    static func animatedImage(from data: Data, isWebP: Bool, pixelBudget: Double = 10_000_000) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }
        let count = min(CGImageSourceGetCount(source), 500)
        guard count > 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              ImageDecoding.canAnimate(data) else { return nil }

        let total = Double(width) * Double(height) * Double(count)
        let scale = min(1, (pixelBudget / total).squareRoot())
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(Double(max(width, height)) * scale)),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        var frames: [UIImage] = []
        var delays: [TimeInterval] = []
        for index in 0..<count {
            guard !Task.isCancelled else { return nil }
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { continue }
            frames.append(UIImage(cgImage: frame))
            delays.append(frameDuration(source: source, index: index, isWebP: isWebP))
        }
        guard frames.count > 1 else { return nil }
        let duration = delays.reduce(0, +)
        // UIImage spaces its frames evenly. Repeat references, not bitmaps,
        // to preserve uneven WebP frame delays within a bounded time grid.
        let tick = max(0.02, duration / 1_000)
        var timed: [UIImage] = []
        for (frame, delay) in zip(frames, delays) {
            timed.append(contentsOf: repeatElement(frame, count: max(1, Int((delay / tick).rounded()))))
        }
        return UIImage.animatedImage(with: timed, duration: duration)
    }

    private nonisolated static func frameDuration(source: CGImageSource, index: Int, isWebP: Bool) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else { return 0.1 }
        let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let webP = properties[kCGImagePropertyWebPDictionary] as? [CFString: Any]
        let delay: Double
        if isWebP {
            delay = (webP?[kCGImagePropertyWebPUnclampedDelayTime] as? Double)
                ?? (webP?[kCGImagePropertyWebPDelayTime] as? Double) ?? 0.1
        } else {
            delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
        }
        // Browsers treat delays this short as 0.1 s; so does Metrix.
        return delay.isFinite && delay >= 0.02 ? min(delay, 60) : 0.1
    }
}
