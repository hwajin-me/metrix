import SwiftUI
import ImageIO
import RelayInterface

// Points and crop coordinates are relative to the upright image, independent of
// the sheet size, screen scale and orientation.
private nonisolated struct PhotoInk: Sendable {
    var points: [CGPoint]
    let color: UIColor
    let width: CGFloat

    func paint(in context: CGContext, size: CGSize) {
        guard let first = points.first else { return }
        func pixel(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: p.y * size.height) }
        let thickness = width * min(size.width, size.height)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(thickness)
        context.setStrokeColor(color.cgColor)
        let start = pixel(first)
        context.move(to: start)
        context.addLine(to: start)
        for point in points.dropFirst() { context.addLine(to: pixel(point)) }
        context.strokePath()
    }
}

private enum PhotoEditError: LocalizedError {
    case animated, unavailable
    var errorDescription: String? {
        switch self {
        case .animated: "Only still images can be edited. You can send the original without editing."
        case .unavailable: "Couldn’t edit this image. Your attachment hasn’t changed."
        }
    }
}

private enum PhotoFile {
    @concurrent static func load(_ url: URL) async throws -> UIImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw PhotoEditError.unavailable }
        guard CGImageSourceGetCount(source) == 1 else { throw PhotoEditError.animated }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw PhotoEditError.unavailable
        }
        return UIImage(cgImage: cg)
    }

    @concurrent static func render(_ image: UIImage, crop: CGRect, lines: [PhotoInk],
                                   filename: String) async throws -> (URL, UIImage) {
        let size = image.size
        let bounds = CGRect(origin: .zero, size: size)
        let rect = crop.applying(.init(scaleX: size.width, y: size.height)).integral.intersection(bounds)
        guard !rect.isEmpty else { throw PhotoEditError.unavailable }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: rect.size, format: format)
        let data = renderer.pngData { output in
            let context = output.cgContext
            context.translateBy(x: -rect.minX, y: -rect.minY)
            image.draw(in: bounds)
            for line in lines { line.paint(in: context, size: size) }
        }
        guard let preview = ImageDecoding.thumbnail(from: data, maxPixelSize: 160) else {
            throw PhotoEditError.unavailable
        }
        let name = (filename as NSString).deletingPathExtension + ".png"
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + "-" + name)
        try Task.checkCancellation()
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return (url, preview)
    }
}

struct StagedPhotoEditor: View {
    let photo: StagedAttachment
    let apply: (URL, UIImage) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var error: String?
    @State private var saving = false
    @State private var cropping = false
    @State private var lines: [PhotoInk] = []
    @State private var drawing: PhotoInk?
    @State private var color = Color.red
    @State private var width = 0.012
    @State private var crop = full
    @State private var originalCrop: CGRect?
    private static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let image {
                    GeometryReader { proxy in
                        let scale = min(proxy.size.width / image.size.width, proxy.size.height / image.size.height)
                        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                        canvas(image, size: size)
                            .frame(width: size.width, height: size.height)
                            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    }
                    .padding(.horizontal, 18)
                    let output = crop.applying(.init(scaleX: image.size.width, y: image.size.height)).integral
                    Text("PNG · \(Int(output.width)) × \(Int(output.height)) px")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    controls
                } else if let error {
                    ContentUnavailableView("Image Unavailable", systemImage: "photo", description: Text(error))
                } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .navigationTitle("Edit Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("photo.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: save)
                        .disabled(image == nil || (lines.isEmpty && crop == Self.full))
                        .accessibilityIdentifier("photo.done")
                }
            }
            .disabled(saving)
            .overlay { if saving { ProgressView().padding().background(.regularMaterial, in: .circle) } }
            .alert("Couldn’t Save Photo", isPresented: Binding(get: { error != nil && image != nil },
                                                               set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
        .preferredColorScheme(.dark)
        .task {
            do { image = try await PhotoFile.load(photo.url) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func canvas(_ image: UIImage, size: CGSize) -> some View {
        Image(uiImage: image).resizable()
            .overlay {
                Canvas { context, size in
                    context.withCGContext { cg in
                        for line in lines { line.paint(in: cg, size: size) }
                        drawing?.paint(in: cg, size: size)
                    }
                }
            }
            .clipped()
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                let point = CGPoint(x: min(1, max(0, event.location.x / size.width)),
                                    y: min(1, max(0, event.location.y / size.height)))
                if drawing == nil { drawing = PhotoInk(points: [], color: UIColor(color), width: width) }
                drawing?.points.append(point)
            }.onEnded { _ in
                if let drawing { lines.append(drawing) }
                drawing = nil
            }, including: cropping ? .none : .all)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Photo canvas")
            .accessibilityIdentifier("photo.canvas")
            .overlay {
                let frame = crop.applying(.init(scaleX: size.width, y: size.height))
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(frame)
                }
                .fill(.black.opacity(cropping ? 0.6 : 0.88), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
                if cropping {
                    Rectangle().stroke(.white, lineWidth: 1)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                    ForEach(0..<4, id: \.self) { corner in
                        handle(corner, frame: frame, size: size)
                    }
                }
            }
    }

    private func handle(_ corner: Int, frame: CGRect, size: CGSize) -> some View {
        let left = corner % 2 == 0, top = corner < 2
        return Circle().fill(.white).frame(width: 16, height: 16).shadow(radius: 2)
            .frame(width: 44, height: 44).contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { event in
                let base = originalCrop ?? crop
                originalCrop = base
                let dx = event.translation.width / size.width, dy = event.translation.height / size.height
                let w = min(1, 48 / size.width), h = min(1, 48 / size.height)
                let x1 = left ? max(0, min(base.maxX - w, base.minX + dx)) : base.minX
                let y1 = top ? max(0, min(base.maxY - h, base.minY + dy)) : base.minY
                let x2 = left ? base.maxX : min(1, max(base.minX + w, base.maxX + dx))
                let y2 = top ? base.maxY : min(1, max(base.minY + h, base.maxY + dy))
                crop = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
            }.onEnded { _ in originalCrop = nil })
            .accessibilityElement()
            .accessibilityLabel("Crop corner \(corner + 1)")
            .accessibilityIdentifier("photo.corner.\(corner)")
            .position(x: left ? frame.minX : frame.maxX, y: top ? frame.minY : frame.maxY)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if cropping {
                HStack {
                    Text("Drag the corners to crop").foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset") { crop = Self.full }
                }.frame(height: 44)
            } else {
                HStack(spacing: 20) {
                    ColorPicker("Ink", selection: $color, supportsOpacity: false).labelsHidden()
                    Slider(value: $width, in: 0.003...0.06).accessibilityLabel("Line width")
                    Button("Undo", systemImage: "arrow.uturn.backward") { _ = lines.popLast() }
                        .labelStyle(.iconOnly).disabled(lines.isEmpty).frame(width: 44, height: 44)
                }
            }
            Picker("Tool", selection: $cropping) {
                Label("Draw", systemImage: "pencil.tip").tag(false)
                Label("Crop", systemImage: "crop").tag(true)
            }.pickerStyle(.segmented)
        }
        .padding(.horizontal, 24).padding(.bottom, 12)
    }

    private func save() {
        guard let image, !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let (url, preview) = try await PhotoFile.render(image, crop: crop, lines: lines, filename: photo.filename)
                guard apply(url, preview) else {
                    try? FileManager.default.removeItem(at: url)
                    throw PhotoEditError.unavailable
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

#if DEBUG
extension StagedPhotoEditor {
    static func testPhotos() -> [URL] {
        [UIColor.systemTeal, .systemIndigo].enumerated().compactMap { index, color in
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString + "-sample-\(index).jpg")
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let data = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400), format: format)
                .jpegData(withCompressionQuality: 0.95) { output in
                    color.setFill()
                    output.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
                    UIColor.white.setFill()
                    output.cgContext.fillEllipse(in: CGRect(x: 150, y: 50, width: 300, height: 300))
                }
            do { try data.write(to: url); return url } catch { return nil }
        }
    }
}
#endif
