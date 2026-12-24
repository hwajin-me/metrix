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

import AVKit
import Combine
import PDFKit
import RelayInterface
import SwiftUI
import UIKit

/// Shows an image, a PDF or a video full screen, from the bytes Metrix
/// already holds: nothing is written to disk, as on the Mac.
@MainActor
enum MediaViewer {
    enum Content {
        case image(Data)
        /// An image already decoded, by ``showImage(_:title:neighbours:)``.
        case decodedImage(UIImage)
        case pdf(PDFDocument)
        case video(InMemoryAsset)
    }

    /// The longest side an image is decoded at for viewing.
    static let maximumImagePixels: CGFloat = 8_192

    /// Presents an image, decoded away from the main thread first.
    @discardableResult
    static func showImage(_ data: Data, title: String, neighbours: MediaNeighbours? = nil) async -> Bool {
        if neighbours != nil { return show(.image(data), title: title, neighbours: neighbours) }
        let before = UIApplication.shared.topViewController
        let image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: maximumImagePixels)
        // Not over another screen the person went on to meanwhile; given up
        // on rather than failed, so nothing is reported.
        let top = UIApplication.shared.topViewController
        if Task.isCancelled || before == nil || top !== before || top?.isBeingDismissed == true || top?.isBeingPresented == true {
            return true
        }
        guard let image else { return false }
        return show(.decodedImage(image), title: title)
    }

    /// Presents a viewer. Returns `false` when the content cannot be displayed.
    @discardableResult
    static func show(_ content: Content, title: String, neighbours: MediaNeighbours? = nil) -> Bool {
        guard let presenter = UIApplication.shared.topViewController else { return false }
        if var neighbours {
            // The gallery may itself be a sheet. Finish closing the viewer
            // before asking SwiftUI to dismiss that sheet and focus a row.
            if let open = neighbours.openMessage {
                neighbours.openMessage = { [weak presenter] event in
                    presenter?.dismiss(animated: true) { open(event) }
                }
            }
            let host = UIHostingController(rootView: MediaPagingViewer(neighbours: neighbours, close: { [weak presenter] in
                presenter?.dismiss(animated: true)
            }))
            host.modalPresentationStyle = .fullScreen
            // On black, whatever the appearance chosen for the app.
            host.overrideUserInterfaceStyle = .dark
            presenter.present(host, animated: true)
            return true
        }
        let page: ViewerPage
        switch content {
        case .image(let data):
            guard let image = ImageDecoding.thumbnail(from: data, maxPixelSize: maximumImagePixels) else { return false }
            page = .image(image)
        case .decodedImage(let image):
            page = .image(image)
        case .pdf(let document):
            page = .pdf(document)
        case .video(let source):
            page = .video(source)
        }
        let host = UIHostingController(rootView: ViewerChrome(title: title, page: page))
        host.modalPresentationStyle = .fullScreen
        if case .pdf = content {} else { host.overrideUserInterfaceStyle = .dark }
        presenter.present(host, animated: true)
        return true
    }
}

/// What a viewer shows, decoded and ready.
private enum ViewerPage {
    case image(UIImage)
    case pdf(PDFDocument)
    case video(InMemoryAsset)
}

/// A title bar with a Done button over the viewed content.
private struct ViewerChrome: View {
    let title: String
    let page: ViewerPage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .image(let image): ZoomingImage(image: image, description: title)
                case .pdf(let document): PDFViewer(document: document)
                case .video(let source): VideoViewer(source: source)
                }
            }
                .ignoresSafeArea(edges: .bottom)
                .background(.black)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        // Between the two buttons however long the name is,
                        // its extension in sight.
                        Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        ShareButton(title: title, page: page)
                    }
                }
        }
    }
}

/// Shares what is shown, or saves it: to Photos, to Files, to another app.
private struct ShareButton: View {
    let title: String
    let page: ViewerPage

    var body: some View {
        switch page {
        case .image(let image):
            let picture = Image(uiImage: image)
            ShareLink(item: picture, preview: SharePreview(title, image: picture))
        case .pdf(let document):
            if let data = document.dataRepresentation() {
                ShareLink(item: SharedPDF(data: data), preview: SharePreview(title))
            }
        case .video(let source):
            if source.asset.url.isFileURL {
                ShareLink(item: source.asset.url, preview: SharePreview(title))
            } else {
                ShareLink(item: SharedVideo(source: source), preview: SharePreview(title))
            }
        }
    }
}

/// Exports the original video bytes for sharing or saving.
private struct SharedVideo: Transferable {
    let source: InMemoryAsset

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .movie) { $0.source.data }
    }
}

/// A received PDF, handed over as the document itself.
private struct SharedPDF: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { $0.data }
    }
}

/// An image that pinches to zoom and double-taps between fit and 2x.
struct ZoomingImage: UIViewRepresentable {
    let image: UIImage
    var description: String = ""
    var zoomed: Binding<Bool> = .constant(false)

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.delegate = context.coordinator
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = .black
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        imageView.accessibilityLabel = description.isEmpty ? String(localized: "Image") : description
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
        ])
        context.coordinator.imageView = imageView
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.zoomed = zoomed
        guard let view = coordinator.imageView else { return }
        view.accessibilityLabel = description.isEmpty ? String(localized: "Image") : description
        guard view.image !== image else { return }
        view.image = image
        guard scrollView.zoomScale != 1 else { return }
        // Defer the delegate's binding write until SwiftUI finishes this update.
        Task { @MainActor [weak scrollView, weak view] in
            guard view?.image === image else { return }
            scrollView?.setZoomScale(1, animated: false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(zoomed: zoomed) }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        var zoomed: Binding<Bool>
        init(zoomed: Binding<Bool>) { self.zoomed = zoomed }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            zoomed.wrappedValue = scrollView.zoomScale > 1.01
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = recognizer.view as? UIScrollView else { return }
            if scrollView.zoomScale > 1 {
                scrollView.setZoomScale(1, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let size = CGSize(width: scrollView.bounds.width / 2, height: scrollView.bounds.height / 2)
                scrollView.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
            }
        }
    }
}

/// A received PDF. Links in it go through the link policy, as on the Mac.
private struct PDFViewer: UIViewRepresentable {
    let document: PDFDocument

    /// Opens at the top of the first page, below the title bar. PDFKit sets
    /// its scale once it has a size, and leaves the page partly under the bar.
    private final class TopAlignedPDFView: PDFView {
        private var placedSize = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard placedSize.width != bounds.width, bounds.width > 0, let first = document?.page(at: 0) else { return }
            let isFirst = placedSize == .zero
            placedSize = bounds.size
            guard isFirst else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scaleFactor = scaleFactorForSizeToFit
                let page = first.bounds(for: displayBox)
                go(to: CGRect(x: page.minX, y: page.maxY, width: 0, height: 0), on: first)
                if let scroll = subviews.lazy.compactMap({ $0 as? UIScrollView }).first {
                    scroll.contentOffset.y = -scroll.adjustedContentInset.top
                }
            }
        }
    }

    func makeUIView(context: Context) -> PDFView {
        let view = TopAlignedPDFView()
        view.document = document
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.delegate = PDFLinkGate.shared
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}

/// Routes links clicked in a received PDF through the link policy.
final class PDFLinkGate: NSObject, PDFViewDelegate {
    static let shared = PDFLinkGate()

    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        guard LinkPolicy.opensOutside(url) else { return }
        UIApplication.shared.open(url)
    }
}

enum MessagePlayback {
    static let key = "behavior.autoplayMessageMedia"
    static var autoplay: Bool { UserDefaults.standard.bool(forKey: key) }
}

// Opening a paused preview must not duck audio from other apps.
struct MessageVideoPlayer: View {
    let player: AVPlayer
    @State private var usingAudio = false

    var body: some View {
        VideoPlayer(player: player)
            .onReceive(player.publisher(for: \.rate).receive(on: RunLoop.main)) { rate in
                guard rate != 0, player.rate != 0, !usingAudio else { return }
                AudioSession.beginPlayback(.moviePlayback)
                usingAudio = true
            }
            .onDisappear {
                if usingAudio { AudioSession.end() }
                usingAudio = false
            }
    }
}

/// A video played from memory; it stops and lets go of its item on close.
struct VideoViewer: View {
    let source: InMemoryAsset
    @State private var player: AVPlayer?
    #if DEBUG && targetEnvironment(simulator)
    var onPlayback: ((AVPlayer) -> Void)?
    #endif

    var body: some View {
        Group {
            if let player { MessageVideoPlayer(player: player) }
            else { ProgressView() }
        }
            .onAppear {
                let player = AVPlayer(playerItem: AVPlayerItem(asset: source.asset))
                self.player = player
                if MessagePlayback.autoplay { player.play() }
                #if DEBUG && targetEnvironment(simulator)
                onPlayback?(player)
                #endif
            }
            .onDisappear {
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
            }
    }
}
