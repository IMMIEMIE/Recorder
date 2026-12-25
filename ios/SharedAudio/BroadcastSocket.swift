import Foundation
import Darwin

/// The only named object is an AF_UNIX socket inside the shared app group.
/// Audio travels as short, even-sized in-memory datagrams. Single-byte packets
/// carry control events. No audio file, TCP listener, or credentials are shared.
final class BroadcastSocket {
    enum Event: UInt8 { case started, heartbeat, finished, failed }

    static let path: String? = {
        guard var id = Bundle.main.bundleIdentifier else { return nil }
        if id.hasSuffix(".Broadcast") { id.removeLast(".Broadcast".count) }
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group." + id)
        return container?.appendingPathComponent("sj.sock").path
    }()

    let fd: Int32
    private var boundPath: String?
    private var lastSent = DispatchTime.now()

    init?(listening: Bool) {
        var address = sockaddr_un()
        guard let path = Self.path, path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: path.utf8CString.map(UInt8.init(bitPattern:)))
        }
        let socketFD = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard socketFD >= 0 else { return nil }
        if listening {
            var size: Int32 = 128 * 1024
            setsockopt(socketFD, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout.size(ofValue: size)))
            Darwin.unlink(path)
        } else {
            var noSignal: Int32 = 1
            setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                let length = socklen_t(MemoryLayout<sockaddr_un>.size)
                return listening ? Darwin.bind(socketFD, socketAddress, length)
                                 : Darwin.connect(socketFD, socketAddress, length)
            }
        }
        guard result == 0 else { Darwin.close(socketFD); return nil }
        self.fd = socketFD
        boundPath = listening ? path : nil
    }

    deinit {
        Darwin.close(fd)
        unbind()
    }

    /// Remove the name synchronously before cancelling a dispatch read
    /// source. Its deferred release must not unlink a subsequent session.
    func unbind() {
        if let boundPath { Darwin.unlink(boundPath) }
        boundPath = nil
    }

    func send(_ event: Event) -> Bool { send(Data([event.rawValue])) }

    /// A stalled host must never block ReplayKit's serial media callbacks.
    func send(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return true }
            for offset in stride(from: 0, to: bytes.count, by: 1600) {
                let size = min(1600, bytes.count - offset)
                if Darwin.send(fd, start + offset, size, MSG_DONTWAIT) != size {
                    // End the broadcast if the app is suspended and no longer
                    // consumes the stream, allowing for a brief queue stall.
                    return (errno == EAGAIN || errno == ENOBUFS) && .now() < lastSent + 4
                }
                lastSent = .now()
            }
            return true
        }
    }

    func read() -> Data? {
        var bytes = [UInt8](repeating: 0, count: 1600)
        let count = Darwin.recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
        return count > 0 ? Data(bytes.prefix(count)) : nil
    }
}
