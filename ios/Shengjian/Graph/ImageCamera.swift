import AVFoundation
import SwiftUI

/// A video-only input avoids touching the ongoing translator's microphone and audio route.
private final class StillCamera: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let photos = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "Shengjian.StillCamera", qos: .userInitiated)
    private var completion: (@MainActor (Data?) -> Void)?

    func configure() async -> AVCaptureDevice? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                        ?? AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: camera),
                      session.canAddInput(input) else { continuation.resume(returning: nil); return }
                session.beginConfiguration()
                session.automaticallyConfiguresApplicationAudioSession = false
                session.sessionPreset = .photo
                session.addInput(input)
                guard session.canAddOutput(photos) else {
                    session.commitConfiguration()
                    continuation.resume(returning: nil)
                    return
                }
                session.addOutput(photos)
                session.commitConfiguration()
                continuation.resume(returning: camera)
            }
        }
    }

    func start() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                session.startRunning()
                continuation.resume(returning: session.isRunning)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            completion = nil
            session.stopRunning()
        }
    }

    func capture(angle: CGFloat, completion: @escaping @MainActor (Data?) -> Void) {
        queue.async { [self] in
            guard session.isRunning, let connection = photos.connection(with: .video), connection.isActive else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            self.completion = completion
            photos.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        finish(error == nil ? photo.fileDataRepresentation() : nil)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if error != nil { finish(nil) }
    }

    private func finish(_ data: Data?) {
        queue.async { [self] in
            guard let callback = completion else { return }
            completion = nil
            DispatchQueue.main.async { callback(data) }
        }
    }
}

private struct CameraFeed: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    final class PreviewView: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            layer.sublayers?.first?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        layer.videoGravity = .resizeAspect
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}
}

struct ImageCamera: View {
    let result: (Data?, String?) -> Void
    @State private var camera = StillCamera()
    @State private var preview = AVCaptureVideoPreviewLayer()
    @State private var rotation: AVCaptureDevice.RotationCoordinator?
    @State private var observer: NSKeyValueObservation?
    @State private var ready = false
    @State private var taking = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button(tr("cancel"), systemImage: "xmark") { result(nil, nil) }
                    .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
                Spacer()
            }.padding(.horizontal)
            CameraFeed(layer: preview).overlay { if !ready { ProgressView() } }
            Button {
                taking = true
                camera.capture(angle: rotation?.videoRotationAngleForHorizonLevelCapture ?? 90) { data in
                    result(data, data == nil ? tr("pic_camera_missing") : nil)
                }
            } label: {
                Circle().fill(.white).padding(5).overlay(Circle().strokeBorder(.white, lineWidth: 3))
                    .frame(width: 74, height: 74).opacity(ready && !taking ? 1 : 0.4)
            }
            .accessibilityLabel(tr("pic_camera"))
            .disabled(!ready || taking).padding(.bottom, 16)
        }
        .preferredColorScheme(.dark)
        .background(Color.black.ignoresSafeArea())
        .task {
            let device = await camera.configure()
            guard !Task.isCancelled else { return }
            guard let device else { result(nil, tr("pic_camera_missing")); return }
            preview.session = camera.session
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            rotation = coordinator
            observer = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) {
                coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                if let preview = coordinator.previewLayer as? AVCaptureVideoPreviewLayer,
                   let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
            }
            ready = await camera.start()
            if !Task.isCancelled && !ready { result(nil, tr("pic_camera_missing")) }
        }
        .onDisappear {
            observer = nil
            camera.stop()
        }
    }
}
