import ReplayKit

/// Legacy iOS 26 bridge. ReplayKit may deliver video and mic buffers as well,
/// but the extension consumes only app audio. Mic input stays in the main app.
final class SampleHandler: RPBroadcastSampleHandler {
    private let queue = DispatchQueue(label: "shengjian.broadcast")
    private var socket: BroadcastSocket?
    private var timer: DispatchSourceTimer?
    private let converter = PCMConverter()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        queue.sync {
            socket = BroadcastSocket(listening: false)
            guard socket?.send(.started) == true else { end(); return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self, self.socket?.send(.heartbeat) == false else { return }
                self.end()
            }
            timer.resume()
            self.timer = timer
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp, sampleBuffer.isValid, sampleBuffer.dataReadiness == .ready else { return }
        queue.sync {
            guard let socket else { return }
            do {
                if !socket.send(try converter.convert(sampleBuffer)) { end() }
            } catch {
                _ = socket.send(.failed)
                end()
            }
        }
    }

    override func broadcastFinished() {
        queue.sync {
            _ = socket?.send(.finished)
            releaseSocket()
        }
    }

    private func releaseSocket() {
        timer?.cancel()
        timer = nil
        socket = nil
    }

    private func end() {
        releaseSocket()
        // RPBroadcastSampleHandler has no separate stop API for a lost host.
        let error = NSError(domain: "Shengjian.Broadcast", code: 1, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "broadcast_session_ended")
        ])
        DispatchQueue.main.async { self.finishBroadcastWithError(error) }
    }
}
