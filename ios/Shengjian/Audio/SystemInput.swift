import Foundation
import ReplayKit
import SwiftUI
#if canImport(ScreenCaptureKit)
@preconcurrency import ScreenCaptureKit
#endif

@MainActor
protocol SystemInput: AnyObject {
    func start() async throws
    func stop()
    var includesOwnPlayback: Bool { get }
}

/// Only visible while awaiting explicit iOS 26 system broadcast approval.
/// The app's own mic permission & audio session handle the mixed source.
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: .zero)
        picker.preferredExtension = Bundle.main.bundleIdentifier.map { $0 + ".Broadcast" }
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

@MainActor
final class BroadcastInput: SystemInput {
    let includesOwnPlayback = true
    private var receiver: DispatchSourceRead?
    private var endpoint: BroadcastSocket?
    private var timeout: DispatchSourceTimer?
    private var deadline = DispatchTime.now()
    private var pending: CheckedContinuation<Void, Error>?
    private let showPicker: (Bool) -> Void
    private let onPCM: (Data) -> Void
    private let onStop: () -> Void

    init(showPicker: @escaping (Bool) -> Void, onPCM: @escaping (Data) -> Void,
         onStop: @escaping () -> Void) {
        self.showPicker = showPicker
        self.onPCM = onPCM
        self.onStop = onStop
    }

    func start() async throws {
        guard let socket = BroadcastSocket(listening: true) else { throw AudioFailure("err_system_audio_open_failed") }
        endpoint = socket
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            deadline = .now() + 90
            let source = DispatchSource.makeReadSource(fileDescriptor: socket.fd, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                while self.receiver != nil, let data = socket.read() {
                    self.receive(data)
                }
            }
            source.setCancelHandler { _ = socket }
            receiver = source
            source.resume()

            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self, self.deadline < .now() else { return }
                self.ended()
            }
            timer.resume()
            timeout = timer
            showPicker(true)
        }
    }

    private func receive(_ packet: Data) {
        deadline = .now() + 6
        if packet.count > 1 {
            if pending == nil { onPCM(packet) }
            return
        }
        switch BroadcastSocket.Event(rawValue: packet[0]) {
        case .started, .heartbeat:
            guard let continuation = pending else { return }
            pending = nil
            showPicker(false)
            continuation.resume()
        case .finished, .failed, nil:
            ended()
        }
    }

    private func ended() {
        if pending == nil { onStop() }
        else { stop() }
    }

    func stop() {
        timeout?.cancel()
        timeout = nil
        endpoint?.unbind()
        endpoint = nil
        receiver?.cancel()
        receiver = nil
        if let continuation = pending {
            pending = nil
            showPicker(false)
            continuation.resume(throwing: AudioFailure("err_system_audio_permission_denied"))
        }
    }
}

#if canImport(ScreenCaptureKit)
/// iOS 27 hardware: no extension or app group. Subscribe only to the audio
/// output of the user-approved full-display share, excluding our own speech.
@available(iOS 27.0, *)
@MainActor
final class ScreenInput: NSObject, SystemInput, SCStreamDelegate, SCContentSharingPickerObserver, SCStreamOutput {
    let includesOwnPlayback = false
    private var stream: SCStream?
    private var pending: CheckedContinuation<SCContentFilter, Error>?
    private var cancelled = false
    private let picker = SCContentSharingPicker.shared
    private let queue = DispatchQueue(label: "shengjian.capture.system")
    private nonisolated(unsafe) let converter = PCMConverter() // accessed exclusively by queue
    private let relay = PCMRelay()
    private let onPCM: (Data) -> Void
    private let onStop: () -> Void

    init(onPCM: @escaping (Data) -> Void, onStop: @escaping () -> Void) {
        self.onPCM = onPCM
        self.onStop = onStop
    }

    func start() async throws {
        let filter = try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            picker.add(self)
            picker.isActive = true
            picker.present()
        }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let settings = SCStreamConfiguration()
        settings.capturesAudio = true
        settings.excludesCurrentProcessAudio = true
        settings.channelCount = 1
        let stream = SCStream(filter: filter, configuration: settings, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await stream.startCapture()
        guard self.stream === stream else {
            try? await stream.stopCapture()
            throw CancellationError()
        }
    }

    func stop() {
        cancelled = true
        picker.remove(self)
        picker.isActive = false
        pending?.resume(throwing: CancellationError())
        pending = nil
        guard let current = stream else { return }
        stream = nil
        try? current.removeStreamOutput(self, type: .audio)
        current.stopCapture { _ in }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                           for stream: SCStream?) {
        DispatchQueue.main.async {
            self.pending?.resume(returning: filter)
            self.pending = nil
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        DispatchQueue.main.async {
            self.pending?.resume(throwing: error)
            self.pending = nil
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        contentSharingPickerStartDidFailWithError(AudioFailure("err_system_audio_permission_denied"))
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { if self.stream === stream { self.onStop() } }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, sampleBuffer.dataReadiness == .ready else { return }
        relay.offer(try? converter.convert(sampleBuffer)) { [weak self] data in
            guard let self, self.stream === stream else { return }
            if let data { self.onPCM(data) }
            else { self.onStop() }
        }
    }
}
#endif
