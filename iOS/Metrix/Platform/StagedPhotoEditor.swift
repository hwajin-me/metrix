import SwiftUI
import ImageIO
import CoreImage
import RelayInterface

private enum PhotoTool: String, CaseIterable {
    case draw, rectangle, ellipse, mosaic, text, adjust, crop

    var label: String {
        switch self {
        case .draw: String(localized: "Draw")
        case .rectangle: String(localized: "Box")
        case .ellipse: String(localized: "Circle")
        case .mosaic: String(localized: "Mosaic")
        case .text: String(localized: "Text")
        case .adjust: String(localized: "Adjust")
        case .crop: String(localized: "Crop")
        }
    }

    var symbol: String {
        switch self {
        case .draw: "pencil.tip"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .mosaic: "square.grid.3x3.fill"
        case .text: "textformat"
        case .adjust: "slider.horizontal.3"
        case .crop: "crop"
        }
    }
}

private nonisolated struct PhotoAdjustments: Equatable, Sendable {
    var brightness = 0.0
    var contrast = 1.0
    var saturation = 1.0
    static let original = Self()
}

// Coordinates are relative to the upright image at every output size.
private nonisolated struct PhotoInk: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case stroke, rectangle, ellipse, mosaic, text(String)
    }

    let kind: Kind
    var points: [CGPoint]
    let color: UIColor
    let width: CGFloat

    func paint(in context: CGContext, size: CGSize, mosaic: CGImage?) {
        guard let first = points.first else { return }
        func pixel(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * size.width, y: point.y * size.height)
        }
        let start = pixel(first)
        let end = pixel(points.last ?? first)
        let selection = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                               width: abs(end.x - start.x), height: abs(end.y - start.y))
        let thickness = width * min(size.width, size.height)
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(thickness)
        context.setStrokeColor(color.cgColor)

        switch kind {
        case .stroke:
            context.move(to: start)
            context.addLine(to: start)
            for point in points.dropFirst() { context.addLine(to: pixel(point)) }
            context.strokePath()
        case .rectangle:
            context.stroke(selection)
        case .ellipse:
            context.strokeEllipse(in: selection)
        case .mosaic:
            guard let mosaic, !selection.isEmpty else { return }
            context.clip(to: selection)
            context.interpolationQuality = .none
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(mosaic, in: CGRect(origin: .zero, size: size))
        case .text(let value):
            let font = UIFont.systemFont(ofSize: max(0.025, width * 3.5) * min(size.width, size.height), weight: .semibold)
            let label = NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color])
            let area = CGSize(width: size.width * 0.9, height: size.height)
            let bounds = label.boundingRect(with: area, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).integral
            let x = min(start.x, max(0, size.width - bounds.width))
            let y = min(start.y, max(0, size.height - bounds.height))
            UIGraphicsPushContext(context)
            defer { UIGraphicsPopContext() }
            label.draw(with: CGRect(x: x, y: y, width: bounds.width, height: bounds.height),
                       options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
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

    private nonisolated static let context = CIContext()

    private nonisolated static func adjusted(_ image: CIImage, using settings: PhotoAdjustments) -> CIImage {
        guard settings != .original else { return image }
        return image.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: settings.brightness,
            kCIInputContrastKey: settings.contrast,
            kCIInputSaturationKey: settings.saturation
        ])
    }

    private nonisolated static func pixelated(_ image: CIImage) -> CGImage? {
        let extent = image.extent
        let scale = max(4, min(extent.width, extent.height) / 30)
        let output = image.clampedToExtent().applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: scale])
        return context.createCGImage(output, from: extent)
    }

    @concurrent static func previewBase(_ image: UIImage) async -> CGImage? {
        guard let source = image.cgImage, !Task.isCancelled else { return nil }
        let scale = min(1, 1200 / CGFloat(max(source.width, source.height)))
        guard scale < 1 else { return source }
        let input = CIImage(cgImage: source).transformed(by: .init(scaleX: scale, y: scale))
        return context.createCGImage(input, from: input.extent)
    }

    @concurrent static func preview(_ source: CGImage, settings: PhotoAdjustments,
                                    needsMosaic: Bool) async -> (UIImage, CGImage?)? {
        guard !Task.isCancelled else { return nil }
        let output = adjusted(CIImage(cgImage: source), using: settings)
        guard let preview = context.createCGImage(output, from: output.extent), !Task.isCancelled else { return nil }
        return (UIImage(cgImage: preview), needsMosaic ? pixelated(output) : nil)
    }

    @concurrent static func render(_ image: UIImage, crop: CGRect, marks: [PhotoInk],
                                   settings: PhotoAdjustments, filename: String) async throws -> (URL, UIImage) {
        try Task.checkCancellation()
        guard let source = image.cgImage else { throw PhotoEditError.unavailable }
        let filtered = adjusted(CIImage(cgImage: source), using: settings)
        guard let edited = context.createCGImage(filtered, from: filtered.extent) else { throw PhotoEditError.unavailable }
        let requiresMosaic = marks.contains { if case .mosaic = $0.kind { true } else { false } }
        let mosaic = requiresMosaic ? pixelated(filtered) : nil
        guard !requiresMosaic || mosaic != nil else { throw PhotoEditError.unavailable }
        let size = image.size
        let bounds = CGRect(origin: .zero, size: size)
        let rect = crop.applying(.init(scaleX: size.width, y: size.height)).integral.intersection(bounds)
        guard !rect.isEmpty else { throw PhotoEditError.unavailable }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        try Task.checkCancellation()
        let renderer = UIGraphicsImageRenderer(size: rect.size, format: format)
        let data = renderer.pngData { output in
            let context = output.cgContext
            context.translateBy(x: -rect.minX, y: -rect.minY)
            UIImage(cgImage: edited).draw(in: bounds)
            for mark in marks { mark.paint(in: context, size: size, mosaic: mosaic) }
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
    @State private var previewBase: CGImage?
    @State private var saveTask: Task<Void, Never>?
    @GestureState private var annotating = false
    @GestureState private var draggingCrop = false
    @State private var error: String?
    @State private var saving = false
    @State private var tool = PhotoTool.draw
    @State private var marks: [PhotoInk] = []
    @State private var adjustments = PhotoAdjustments.original
    @State private var filteredImage: UIImage?
    @State private var mosaic: CGImage?
    @State private var writingText = false
    @State private var text = ""
    @State private var textPoint = CGPoint.zero
    private var cropping: Bool { tool == .crop }
    @State private var drawing: PhotoInk?
    @State private var color = Color.red
    @State private var width = 0.012
    @State private var crop = full
    @State private var originalCrop: CGRect?
    private static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var needsMosaic: Bool {
        tool == .mosaic || marks.contains { if case .mosaic = $0.kind { true } else { false } }
    }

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
                        .disabled(image == nil || (marks.isEmpty && crop == Self.full && adjustments == .original))
                        .accessibilityIdentifier("photo.done")
                }
            }
            .disabled(saving)
            .overlay { if saving { ProgressView().padding().background(.regularMaterial, in: .circle) } }
            .alert("Couldn’t Save Photo", isPresented: Binding(get: { error != nil && image != nil },
                                                               set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
            .alert("Add Text", isPresented: $writingText) {
                TextField("Text", text: $text)
                Button("Cancel", role: .cancel) {}
                Button("Add") {
                    let value = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
                    if !value.isEmpty {
                        marks.append(PhotoInk(kind: .text(value), points: [textPoint], color: UIColor(color), width: width))
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(saving)
        .onDisappear { saveTask?.cancel() }
        .onChange(of: annotating) { _, active in if !active { drawing = nil } }
        .onChange(of: draggingCrop) { _, active in if !active { originalCrop = nil } }
        .task {
            do {
                let loaded = try await PhotoFile.load(photo.url)
                guard !Task.isCancelled else { return }
                image = loaded
                previewBase = await PhotoFile.previewBase(loaded)
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
        .task(id: PreviewRequest(source: previewBase.map(ObjectIdentifier.init), adjustments: adjustments, mosaic: needsMosaic)) {
            guard let previewBase else { return }
            let settings = adjustments
            let shouldPixelate = needsMosaic
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            if let (preview, pixelated) = await PhotoFile.preview(previewBase, settings: settings, needsMosaic: shouldPixelate),
               !Task.isCancelled {
                filteredImage = preview
                mosaic = pixelated
            }
        }
    }

    private struct PreviewRequest: Equatable {
        let source: ObjectIdentifier?
        let adjustments: PhotoAdjustments
        let mosaic: Bool
    }

    private struct CommittedMarks: View, Equatable {
        let marks: [PhotoInk]
        let mosaic: CGImage?

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.marks == rhs.marks && lhs.mosaic === rhs.mosaic
        }

        var body: some View {
            Canvas { context, size in
                context.withCGContext { cg in
                    for mark in marks { mark.paint(in: cg, size: size, mosaic: mosaic) }
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func canvas(_ image: UIImage, size: CGSize) -> some View {
        Image(uiImage: filteredImage ?? image).resizable()
            .overlay { CommittedMarks(marks: marks, mosaic: mosaic).equatable() }
            .overlay {
                Canvas { context, size in
                    context.withCGContext { cg in
                        drawing?.paint(in: cg, size: size, mosaic: mosaic)
                    }
                }
            }
            .clipped()
            .contentShape(.rect)
            .gesture(annotationGesture(size), including: cropping || tool == .adjust ? .none : .all)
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

    private func annotationGesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($annotating) { _, active, _ in active = true }
            .onChanged { event in
                guard let kind = inkKind else { return }
                let point = unitPoint(event.location, in: size)
                if drawing == nil {
                    drawing = PhotoInk(kind: kind, points: [point], color: UIColor(color), width: width)
                } else if case .stroke = kind {
                    if let previous = drawing?.points.last,
                       hypot(point.x - previous.x, point.y - previous.y) < 0.0025 { return }
                    drawing?.points.append(point)
                } else if let start = drawing?.points.first {
                    drawing?.points = [start, point]
                }
            }
            .onEnded { event in
                if tool == .text, hypot(event.translation.width, event.translation.height) < 12 {
                    text = ""
                    textPoint = unitPoint(event.location, in: size)
                    writingText = true
                } else if let drawing {
                    if case .stroke = drawing.kind {
                        marks.append(drawing)
                    } else if abs(event.translation.width) > 3, abs(event.translation.height) > 3 {
                        marks.append(drawing)
                    }
                }
                drawing = nil
            }
    }

    private var inkKind: PhotoInk.Kind? {
        switch tool {
        case .draw: .stroke
        case .rectangle: .rectangle
        case .ellipse: .ellipse
        case .mosaic: .mosaic
        case .text, .adjust, .crop: nil
        }
    }

    private func unitPoint(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: min(1, max(0, point.x / max(1, size.width))),
                y: min(1, max(0, point.y / max(1, size.height))))
    }

    private func handle(_ corner: Int, frame: CGRect, size: CGSize) -> some View {
        let left = corner % 2 == 0, top = corner < 2
        return Circle().fill(.white).frame(width: 16, height: 16).shadow(radius: 2)
            .frame(width: 44, height: 44).contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($draggingCrop) { _, active, _ in active = true }
                .onChanged { event in
                    let base = originalCrop ?? crop
                    originalCrop = base
                    crop = resizedCrop(base, corner: corner, translation: event.translation, size: size)
                }.onEnded { _ in originalCrop = nil })
            .accessibilityElement()
            .accessibilityLabel(cropCornerLabel(corner))
            .accessibilityIdentifier("photo.corner.\(corner)")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat
                switch direction {
                case .increment: step = 12
                case .decrement: step = -12
                @unknown default: return
                }
                let translation = CGSize(width: left ? -step : step, height: top ? -step : step)
                crop = resizedCrop(crop, corner: corner, translation: translation, size: size)
            }
            .position(x: left ? frame.minX : frame.maxX, y: top ? frame.minY : frame.maxY)
    }

    private func cropCornerLabel(_ corner: Int) -> Text {
        switch corner {
        case 0: Text("Top left crop corner")
        case 1: Text("Top right crop corner")
        case 2: Text("Bottom left crop corner")
        default: Text("Bottom right crop corner")
        }
    }

    private func resizedCrop(_ base: CGRect, corner: Int, translation: CGSize, size: CGSize) -> CGRect {
        let left = corner % 2 == 0, top = corner < 2
        let width = max(1, size.width), height = max(1, size.height)
        let dx = translation.width / width, dy = translation.height / height
        let w = min(1, 48 / width), h = min(1, 48 / height)
        let x1 = left ? max(0, min(base.maxX - w, base.minX + dx)) : base.minX
        let y1 = top ? max(0, min(base.maxY - h, base.minY + dy)) : base.minY
        let x2 = left ? base.maxX : min(1, max(base.minX + w, base.maxX + dx))
        let y2 = top ? base.maxY : min(1, max(base.minY + h, base.maxY + dy))
        return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if cropping {
                HStack {
                    Text("Drag the corners to crop").foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset") {
                        originalCrop = nil
                        crop = Self.full
                    }
                }.frame(minHeight: 44)
            } else if tool == .adjust {
                VStack(spacing: 4) {
                    adjustment("Brightness", value: $adjustments.brightness, range: -0.5...0.5)
                    adjustment("Contrast", value: $adjustments.contrast, range: 0.5...1.5)
                    adjustment("Saturation", value: $adjustments.saturation, range: 0...2)
                    Button("Reset Color") { adjustments = .original }
                        .disabled(adjustments == .original)
                }
            } else {
                HStack(spacing: 12) {
                    if tool == .mosaic {
                        Text("Drag over the area to pixelate")
                            .foregroundStyle(.secondary)
                        Spacer()
                    } else {
                        ColorPicker("Ink", selection: $color, supportsOpacity: false).labelsHidden()
                        Slider(value: $width, in: 0.003...0.06)
                            .accessibilityLabel(tool == .text ? "Text size" : "Line width")
                    }
                    Button("Undo", systemImage: "arrow.uturn.backward") { _ = marks.popLast() }
                        .labelStyle(.iconOnly).disabled(marks.isEmpty).frame(width: 44, height: 44)
                }
            }
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(PhotoTool.allCases, id: \.self) { choice in
                        Button {
                            drawing = nil
                            originalCrop = nil
                            tool = choice
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: choice.symbol).font(.body)
                                Text(choice.label).font(.caption2.weight(.medium))
                            }
                            .frame(minWidth: 44, minHeight: 46)
                            .padding(.horizontal, 2)
                            .background(tool == choice ? Color.accentColor.opacity(0.26) : .clear, in: .rect(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(choice.label))
                        .accessibilityAddTraits(tool == choice ? .isSelected : [])
                    }
                }
                .padding(4)
            }
            .scrollIndicators(.hidden)
            .background(.thinMaterial, in: .rect(cornerRadius: 15))
        }
        .font(.subheadline)
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }

    private func adjustment(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(minWidth: 80, alignment: .leading)
            Slider(value: value, in: range).accessibilityLabel(Text(title))
        }
    }

    private func save() {
        guard let image, !saving else { return }
        saving = true
        saveTask = Task {
            defer { saving = false; saveTask = nil }
            do {
                let (url, preview) = try await PhotoFile.render(image, crop: crop, marks: marks, settings: adjustments,
                                                              filename: photo.filename)
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                guard apply(url, preview) else {
                    try? FileManager.default.removeItem(at: url)
                    throw PhotoEditError.unavailable
                }
                dismiss()
            } catch is CancellationError {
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
