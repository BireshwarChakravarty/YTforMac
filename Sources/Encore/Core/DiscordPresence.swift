import Darwin
import Foundation

/// Discord Rich Presence: "Listening to <song>" with the artwork and a progress
/// bar, through the Discord app's local IPC socket ($TMPDIR/discord-ipc-N).
///
/// A queue of its own owns the socket, so a missing or restarting Discord never
/// blocks anything. Updates are coalesced (Discord rate-limits them) and the
/// connection is retried every 15 s while Discord is closed. Discord needs an
/// application ID (discord.com/developers/applications); its name is what
/// appears after "Listening to".
final class DiscordPresence: @unchecked Sendable {
    struct Activity: Equatable {
        var title: String
        var artist: String
        var artworkURL: String
        var url: String
        var start: Date
        var end: Date?
        var paused: Bool
    }

    private let queue = DispatchQueue(label: "app.encore.discord")
    private var fd: Int32 = -1
    private var clientId = ""
    private var wanted: Activity??          // nil: nothing to send; .some(nil): clear
    private var lastSent: Activity?
    private var lastAttempt = Date.distantPast
    private var lastSend = Date.distantPast
    private var timer: DispatchSourceTimer?

    init() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.pump() }
        t.resume()
        timer = t
    }

    /// The application ID to present as; empty turns presence off.
    func configure(clientId: String) {
        queue.async {
            let id = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard id != self.clientId else { return }
            self.disconnect()
            self.clientId = id
            self.lastSent = nil
        }
    }

    /// What should show (nil clears it).
    func update(_ activity: Activity?) {
        queue.async {
            if activity != self.lastSent { self.wanted = .some(activity) }
        }
    }

    // MARK: Queue

    private func pump() {
        guard !clientId.isEmpty, let next = wanted else { return }
        if fd < 0 {
            guard Date().timeIntervalSince(lastAttempt) > 15 else { return }
            lastAttempt = Date()
            guard connect() else { return }
        }
        // Discord accepts about one activity update every few seconds.
        guard Date().timeIntervalSince(lastSend) > 4 else { return }
        var args: [String: Any] = ["pid": Int(getpid())]
        if let a = next {
            var activity: [String: Any] = [
                "type": 2,   // Listening
                "details": String(a.title.prefix(120)),
                "state": String((a.artist.isEmpty ? "YouTube" : "by \(a.artist)").prefix(120)),
                "assets": ["large_image": a.artworkURL, "large_text": String(a.title.prefix(120))],
                "buttons": [["label": "Open on YouTube", "url": a.url]],
            ]
            if !a.paused {
                var ts: [String: Int] = ["start": Int(a.start.timeIntervalSince1970 * 1000)]
                if let end = a.end { ts["end"] = Int(end.timeIntervalSince1970 * 1000) }
                activity["timestamps"] = ts
            }
            args["activity"] = activity
        }
        let frame: [String: Any] = ["cmd": "SET_ACTIVITY", "args": args, "nonce": UUID().uuidString]
        if send(op: 1, frame) {
            lastSent = next
            wanted = nil
            lastSend = Date()
            drain()
        } else {
            disconnect()
        }
    }

    private func connect() -> Bool {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        for i in 0..<10 {
            let path = (base as NSString).appendingPathComponent("discord-ipc-\(i)")
            let s = socket(AF_UNIX, SOCK_STREAM, 0)
            guard s >= 0 else { continue }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8.prefix(Int(MemoryLayout.size(ofValue: addr.sun_path)) - 1))
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for (j, b) in bytes.enumerated() { raw[j] = b }
                raw[bytes.count] = 0
            }
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            if ok == 0 {
                var noSigPipe: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                fd = s
                if send(op: 0, ["v": 1, "client_id": clientId]) {
                    drain()
                    return true
                }
                disconnect()
            } else {
                close(s)
            }
        }
        return false
    }

    private func disconnect() {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    private func send(op: Int32, _ json: [String: Any]) -> Bool {
        guard fd >= 0, let body = try? JSONSerialization.data(withJSONObject: json) else { return false }
        var header = [UInt8](repeating: 0, count: 8)
        withUnsafeBytes(of: op.littleEndian) { for i in 0..<4 { header[i] = $0[i] } }
        withUnsafeBytes(of: Int32(body.count).littleEndian) { for i in 0..<4 { header[4 + i] = $0[i] } }
        let packet = Data(header) + body
        return packet.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    /// Reads whatever Discord sent back (READY, responses) so its buffer never fills.
    private func drain() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        usleep(150_000)
        while recv(fd, &buffer, buffer.count, 0) > 0 {}
        _ = fcntl(fd, F_SETFL, flags)
    }
}
