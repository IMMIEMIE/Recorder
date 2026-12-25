import AVFoundation
import PhotosUI
import SwiftUI

struct ImageActions: View {
    let busy: Bool
    let replacing: Bool
    let cameraRequest: Int
    let onPage: (ScanPage) -> Void
    let onError: (String) -> Void
    let onBusy: (Bool) -> Void

    @State private var showCamera = false
    @State private var selected: PhotosPickerItem?
    @State private var importTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 8) {
            if importTask != nil {
                ProgressView().controlSize(.small)
                Text(tr("pic_recognizing")).font(.subheadline)
            } else {
                if replacing {
                    Button(action: openCamera) {
                        Label(tr("pic_next"), systemImage: "camera.fill")
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.glassProminent).tint(.deepJade)
                    .accessibilityIdentifier("image.retake")
                } else {
                    Button(tr("pic_camera"), systemImage: "camera", action: openCamera)
                        .accessibilityIdentifier("image.camera")
                }
                PhotosPicker(selection: $selected, matching: .images, preferredItemEncoding: .current) {
                    Label(tr(replacing ? "pic_replace" : "pic_album"), systemImage: replacing ? "photo.on.rectangle" : "photo")
                        .frame(minHeight: replacing ? 32 : nil)
                }.accessibilityIdentifier("image.album")
            }
        }
        .lineLimit(1).minimumScaleFactor(0.72)
        .buttonStyle(.glass).disabled(busy)
        .onChange(of: cameraRequest) { _, _ in openCamera() }
        .fullScreenCover(isPresented: $showCamera) {
            ImageCamera { data, error in
                guard showCamera else { return }
                showCamera = false
                if let error { onError(error) }
                if let data { read { data } }
            }
        }
        .onChange(of: selected) { _, item in
            guard let item else { return }
            selected = nil
            read { try await item.loadTransferable(type: Data.self) }
        }
        .onDisappear {
            // Neither system picker nor camera starts a read until a photo is selected.
            // Leaving the editor during iCloud transfer or OCR invalidates that selection.
            guard let task = importTask else { return }
            task.cancel()
            importTask = nil
            onBusy(false)
        }
    }

    private func openCamera() {
        guard !busy, !showCamera else { return }
        Task {
            guard AVCaptureDevice.default(for: .video) != nil else {
                onError(tr("pic_camera_missing")); return
            }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                onError(tr("pic_camera_denied")); return
            }
            showCamera = true
        }
    }

    private func read(_ load: @escaping () async throws -> Data?) {
        guard importTask == nil else { return }
        onBusy(true)
        importTask = Task {
            do {
                try Task.checkCancellation()
                guard let data = try await load() else { throw ImageRecognition.Failure.invalidImage }
                try Task.checkCancellation()
                let page = try await ImageRecognition.read(data)
                guard !Task.isCancelled else { return }
                importTask = nil
                onBusy(false)
                onPage(page)
            } catch {
                guard !Task.isCancelled else { return }
                importTask = nil
                onBusy(false)
                onError(tr(error as? ImageRecognition.Failure == .noText ? "pic_empty" : "pic_import_error"))
            }
        }
    }
}
