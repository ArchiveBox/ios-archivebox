import ArchiveBoxCore
import AVFoundation
import SwiftUI
import Vision

/// Only local camera frames reach Vision. The scanner returns addresses,
/// never a login or API key embedded in someone else's QR code.
struct ConnectionScanner: View {
    let connect: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var capture = Camera()
    @State private var error: String?
    @State private var importing = false

    var body: some View {
        VStack(spacing: 16) {
            Text("Scan ArchiveBox QR code").font(.headline)
            if let error {
                ContentUnavailableView(error, systemImage: "camera")
            } else {
                CameraPreview(session: capture.session)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            HStack {
                Button("Open QR image", systemImage: "photo") { importing = true }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 480, height: 420)
        #endif
        .task {
            guard AVCaptureDevice.default(for: .video) != nil else {
                error = "No camera available"
                return
            }
            guard await AVCaptureDevice.requestAccess(for: .video), !Task.isCancelled else {
                error = "Allow camera access in Settings"
                return
            }
            capture.start { urls in
                guard !urls.isEmpty else { error = "Couldn’t open the camera"; return }
                dismiss()
                connect(urls)
            }
        }
        .onDisappear { capture.stop() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            guard case .success(let file) = result else { return }
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            let urls = Camera.addresses(in: VNImageRequestHandler(url: file))
            guard !urls.isEmpty else { error = "No ArchiveBox QR code found"; return }
            dismiss()
            connect(urls)
        }
    }
}

// AVFoundation requires configuration and start/stop outside the main
// thread. Confine all mutable state and sample callbacks to one queue.
private final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "io.archivebox.camera")
    private var receive: (@MainActor @Sendable ([URL]) -> Void)?
    private var lastFrame = ContinuousClock.now

    func start(_ completion: @escaping @MainActor @Sendable ([URL]) -> Void) {
        queue.async {
            let output = AVCaptureVideoDataOutput()
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(input),
                  self.session.canAddOutput(output) else {
                Task { @MainActor in completion([]) }
                return
            }
            self.receive = completion
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: self.queue)
            self.session.addInput(input)
            self.session.addOutput(output)
            self.session.startRunning()
        }
    }
    func stop() {
        queue.async {
            self.receive = nil
            self.session.stopRunning()
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let receive, lastFrame.duration(to: .now) >= .milliseconds(180),
              let frame = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrame = .now
        let urls = Self.addresses(in: VNImageRequestHandler(cvPixelBuffer: frame))
        guard !urls.isEmpty else { return }
        self.receive = nil
        Task { @MainActor in receive(urls) }
    }
    static func addresses(in image: VNImageRequestHandler) -> [URL] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? image.perform([request])
        for result in request.results ?? [] {
            guard let text = result.payloadStringValue, let link = URL(string: text) else { continue }
            let urls = ConnectionLink.servers(from: link)
            if !urls.isEmpty { return urls }
        }
        return []
    }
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
    let session: AVCaptureSession
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        let layer = view.layer as? AVCaptureVideoPreviewLayer
        layer?.session = session
        layer?.videoGravity = .resizeAspectFill
        return view
    }
    func updateUIView(_ view: Preview, context: Context) {}
}
#endif
