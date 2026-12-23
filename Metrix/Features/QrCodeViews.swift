// QrCodeViews.swift
//
// Drawing a QR code that holds bytes, and reading one with the camera.

@preconcurrency import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import RelayKit
import SwiftUI
import Vision
import RelayInterface

struct QrCodeImage: View {
    let data: Data

    var body: some View {
        if let image = Self.draw(data) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                // The quiet zone, and white in dark mode too: scanners need both.
                .padding(UIArea.pages.gap(16))
                .background(.white, in: .rect(cornerRadius: Radius.large, style: .continuous))
                .accessibilityElement()
                .accessibilityLabel("QR code for your other device to scan")
        } else {
            ContentUnavailableView("The code could not be drawn", systemImage: "qrcode")
        }
    }

    static func draw(_ data: Data) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "Q"
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}

/// The camera's picture, and the first QR code in it.
struct QrScanner: View {
    let onCode: (Data) -> Void
    @State private var camera = QrCamera()
    @State private var failure: String?

    var body: some View {
        ZStack {
            if let failure {
                ContentUnavailableView("Camera", systemImage: "video.slash", description: Text(failure))
            } else {
                CameraPreview(session: camera.session)
                    .clipShape(.rect(cornerRadius: Radius.large, style: .continuous))
                    .accessibilityLabel("Camera. Point it at the QR code on your other device.")
            }
        }
        .task {
            do {
                for await code in try await camera.codes() {
                    onCode(code)
                    break
                }
            } catch {
                failure = error.readableDescription
            }
            camera.stop()
        }
    }
}

private enum CameraError: LocalizedError {
    case denied, missing

    var errorDescription: String? {
        switch self {
        case .denied: "Metrix may not use the camera. You can allow it in the system's privacy settings."
        case .missing: "There is no camera to scan with. Show a code on this device instead."
        }
    }
}

nonisolated private final class QrCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    /// Everything below and the session's changes happen here.
    private let queue = DispatchQueue(label: "qr-camera")
    private var continuation: AsyncStream<Data>.Continuation?

    func codes() async throws -> AsyncStream<Data> {
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw CameraError.denied }
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device) else {
            throw CameraError.missing
        }
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(1))
        queue.async { [self] in
            self.continuation = continuation
            session.beginConfiguration()
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            if session.inputs.isEmpty, session.canAddInput(input), session.canAddOutput(output) {
                session.addInput(input)
                session.addOutput(output)
            }
            session.commitConfiguration()
            session.startRunning()
        }
        return stream
    }

    func stop() {
        queue.async { [self] in
            session.stopRunning()
            continuation?.finish()
            continuation = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let continuation, let data = Self.read(VNImageRequestHandler(cmSampleBuffer: buffer)) else { return }
        continuation.yield(data)
    }

    static func read(_ handler: VNImageRequestHandler) -> Data? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? handler.perform([request])
        return request.results?.lazy.compactMap { result in
            (result.barcodeDescriptor as? CIQRCodeDescriptor).flatMap {
                QRPayload.bytes(codewords: $0.errorCorrectedPayload, version: $0.symbolVersion)
            }
        }.first
    }
}

extension QrCodeImage {
    /// Reads a code back from a picture, the way the camera does.
    static func read(_ image: CGImage) -> Data? { QrCamera.read(VNImageRequestHandler(cgImage: image)) }
}

#if os(macOS)
private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#else
private struct CameraPreview: UIViewRepresentable {
    final class PreviewView: UIView {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        let layer = view.layer as? AVCaptureVideoPreviewLayer
        layer?.session = session
        layer?.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}
}
#endif
