import AppKit
import CryptoKit
import Foundation
import Observation
import Security

/// Small Keychain wrapper for the connection secrets (tokens, session keys).
enum Keychain {
    private static let service = "app.encore.connections"

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String?, for account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// One play of a track, as the scrobbling services want it.
struct Listen: Codable, Equatable {
    let artist: String
    let track: String
    let duration: Int          // seconds
    let startedAt: Int         // Unix time
    let url: String
}

/// Sends what's playing to Last.fm and ListenBrainz: "now playing" once a
/// track has played a few seconds, and a scrobble once it has played half its
/// length or four minutes (both services' rule; tracks under 30 s don't count).
/// Scrobbles that can't be sent wait in a queue and go out with the next one.
@MainActor
@Observable
final class Scrobbler {
    private(set) var listenBrainzUser: String? = UserDefaults.standard.string(forKey: "listenBrainzUser")
    private(set) var lastFMUser: String? = UserDefaults.standard.string(forKey: "lastFMUser")
    /// A Last.fm sign-in waiting for the listener to allow Encore in the browser.
    private(set) var lastFMPendingToken: String?
    private(set) var lastError: String?

    var listenBrainzConnected: Bool { listenBrainzUser != nil && Keychain.get("listenBrainzToken") != nil }
    var lastFMConnected: Bool { lastFMUser != nil && Keychain.get("lastFMSession") != nil }

    @ObservationIgnored private var current: (id: String, listen: Listen)?
    @ObservationIgnored private var played: Double = 0
    @ObservationIgnored private var lastTick = Date()
    @ObservationIgnored private var sentNowPlaying = false
    @ObservationIgnored private var scrobbled = false
    @ObservationIgnored private var queue: [Listen] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private weak var player: PlayerEngine?

    init(player: PlayerEngine) {
        self.player = player
        queue = Self.loadQueue()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    // MARK: Following playback

    private func tick() {
        let now = Date()
        let dt = min(2, now.timeIntervalSince(lastTick))
        lastTick = now
        guard let player, listenBrainzConnected || lastFMConnected else { return }
        guard player.hasMedia, !player.isAd, !player.isLive, player.duration >= 30, !player.title.isEmpty else { return }
        if current?.id != player.videoId {
            let q = LyricsQuery(title: player.title, channel: player.author, duration: player.duration)
            guard !q.track.isEmpty else { return }
            current = (player.videoId, Listen(artist: q.artist.isEmpty ? LyricsQuery.cleanChannel(player.author) : q.artist,
                                              track: q.track, duration: Int(player.duration.rounded()),
                                              startedAt: Int(now.timeIntervalSince1970),
                                              url: "https://www.youtube.com/watch?v=\(player.videoId)"))
            played = 0
            sentNowPlaying = false
            scrobbled = false
        }
        guard player.isPlaying, let listen = current?.listen else { return }
        played += dt
        if !sentNowPlaying, played >= 5 {
            sentNowPlaying = true
            Task { await self.nowPlaying(listen) }
        }
        if !scrobbled, played >= min(Double(listen.duration) / 2, 240) {
            scrobbled = true
            queue.append(listen)
            Self.saveQueue(queue)
            Task { await self.flush() }
        }
    }

    // MARK: Sending

    private func nowPlaying(_ l: Listen) async {
        if listenBrainzConnected { _ = await listenBrainz(type: "playing_now", listens: [l]) }
        if lastFMConnected {
            _ = await lastFM("track.updateNowPlaying", ["artist": l.artist, "track": l.track, "duration": String(l.duration)], post: true)
        }
    }

    /// Sends the queued scrobbles to every connected service; what fails stays queued.
    private func flush() async {
        let batch = Array(queue.prefix(50))
        guard !batch.isEmpty else { return }
        var ok = true
        if listenBrainzConnected { ok = await listenBrainz(type: batch.count == 1 ? "single" : "import", listens: batch) && ok }
        if lastFMConnected {
            var params: [String: String] = [:]
            for (i, l) in batch.enumerated() {
                params["artist[\(i)]"] = l.artist
                params["track[\(i)]"] = l.track
                params["timestamp[\(i)]"] = String(l.startedAt)
                params["duration[\(i)]"] = String(l.duration)
            }
            ok = await lastFM("track.scrobble", params, post: true) != nil && ok
        }
        if ok {
            queue.removeFirst(min(batch.count, queue.count))
            Self.saveQueue(queue)
        }
    }

    private static var queueURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Encore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("scrobble-queue.json")
    }
    private static func loadQueue() -> [Listen] {
        (try? JSONDecoder().decode([Listen].self, from: Data(contentsOf: queueURL))) ?? []
    }
    private static func saveQueue(_ q: [Listen]) {
        // Only a month's worth: older listens are refused by both services anyway.
        let recent = q.filter { Date().timeIntervalSince1970 - Double($0.startedAt) < 14 * 86400 }.suffix(500)
        try? JSONEncoder().encode(Array(recent)).write(to: queueURL)
    }

    // MARK: ListenBrainz

    /// Checks a user token (from listenbrainz.org/settings) and keeps it.
    func connectListenBrainz(token: String) async {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        var req = URLRequest(url: URL(string: "https://api.listenbrainz.org/1/validate-token")!, timeoutInterval: 10)
        req.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["valid"] as? Bool == true, let user = json["user_name"] as? String else {
            lastError = "ListenBrainz didn't accept that token."
            return
        }
        Keychain.set(token, for: "listenBrainzToken")
        listenBrainzUser = user
        UserDefaults.standard.set(user, forKey: "listenBrainzUser")
        lastError = nil
    }

    func disconnectListenBrainz() {
        Keychain.set(nil, for: "listenBrainzToken")
        listenBrainzUser = nil
        UserDefaults.standard.removeObject(forKey: "listenBrainzUser")
    }

    private func listenBrainz(type: String, listens: [Listen]) async -> Bool {
        guard let token = Keychain.get("listenBrainzToken") else { return false }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
        let payload: [[String: Any]] = listens.map { l in
            var item: [String: Any] = ["track_metadata": [
                "artist_name": l.artist, "track_name": l.track,
                "additional_info": ["media_player": "Encore", "submission_client": "Encore", "submission_client_version": version,
                                    "music_service_name": "YouTube", "origin_url": l.url, "duration_ms": l.duration * 1000],
            ]]
            if type != "playing_now" { item["listened_at"] = l.startedAt }
            return item
        }
        var req = URLRequest(url: URL(string: "https://api.listenbrainz.org/1/submit-listens")!, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["listen_type": type, "payload": payload])
        guard let (_, response) = try? await URLSession.shared.data(for: req) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    // MARK: Last.fm

    /// Last.fm needs an API account (last.fm/api/account/create); the key and
    /// secret are kept in the Keychain.
    var lastFMKey: String { Keychain.get("lastFMKey") ?? "" }

    /// Step 1: get a token and open Last.fm so the listener can allow Encore.
    func beginLastFM(key: String, secret: String) async {
        Keychain.set(key.trimmingCharacters(in: .whitespacesAndNewlines), for: "lastFMKey")
        Keychain.set(secret.trimmingCharacters(in: .whitespacesAndNewlines), for: "lastFMSecret")
        guard let json = await lastFM("auth.getToken", [:], post: false, signedIn: false),
              let token = json["token"] as? String else {
            lastError = "Last.fm didn't accept that API key and secret."
            return
        }
        lastFMPendingToken = token
        lastError = nil
        if let url = URL(string: "https://www.last.fm/api/auth/?api_key=\(lastFMKey)&token=\(token)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Step 2: after the listener allowed Encore, trade the token for a session.
    func finishLastFM() async {
        guard let token = lastFMPendingToken,
              let json = await lastFM("auth.getSession", ["token": token], post: false, signedIn: false),
              let session = json["session"] as? [String: Any], let key = session["key"] as? String else {
            lastError = "Last.fm hasn't been allowed yet: allow Encore in the browser, then try again."
            return
        }
        Keychain.set(key, for: "lastFMSession")
        lastFMUser = session["name"] as? String ?? "Last.fm"
        UserDefaults.standard.set(lastFMUser, forKey: "lastFMUser")
        lastFMPendingToken = nil
        lastError = nil
    }

    func disconnectLastFM() {
        Keychain.set(nil, for: "lastFMSession")
        lastFMUser = nil
        lastFMPendingToken = nil
        UserDefaults.standard.removeObject(forKey: "lastFMUser")
    }

    /// A signed Last.fm API call (api_sig: MD5 of the sorted parameters and the secret).
    @discardableResult
    private func lastFM(_ method: String, _ extra: [String: String], post: Bool, signedIn: Bool = true) async -> [String: Any]? {
        guard let secret = Keychain.get("lastFMSecret"), !lastFMKey.isEmpty else { return nil }
        var params = extra
        params["method"] = method
        params["api_key"] = lastFMKey
        if signedIn {
            guard let sk = Keychain.get("lastFMSession") else { return nil }
            params["sk"] = sk
        }
        let base = params.keys.sorted().map { $0 + params[$0]! }.joined() + secret
        params["api_sig"] = Insecure.MD5.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
        params["format"] = "json"
        var c = URLComponents(string: "https://ws.audioscrobbler.com/2.0/")!
        let items = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        var req: URLRequest
        if post {
            req = URLRequest(url: c.url!, timeoutInterval: 10)
            req.httpMethod = "POST"
            var body = URLComponents()
            body.queryItems = items
            // URLComponents leaves "+" alone; form encoding needs it escaped.
            req.httpBody = body.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else {
            c.queryItems = items
            req = URLRequest(url: c.url!, timeoutInterval: 10)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["error"] == nil else { return nil }
        return json
    }
}
