import CryptoKit
import Foundation
import WebKit

/// The album recording of a music video, from YouTube Music's own pairing.
///
/// For signed-in Premium accounts, YouTube Music's queue wraps a music video
/// together with its song version (`counterpart`, type ATV): the track as on the
/// album, without the video's intro, skits and outro. In audio mode that's the
/// better thing to hear, and it ends where the music ends, which makes for
/// cleaner mixes. Other accounts get no pairs, so this finds nothing for them.
@MainActor
enum SongVersions {
    private static var cache: [String: String?] = [:]

    /// The song version's video ID, or nil when there is none (or it can't be told).
    static func albumVersion(of videoId: String) async -> String? {
        if let hit = cache[videoId] { return hit }
        let found = await lookup(videoId)
        cache[videoId] = found
        if cache.count > 500 { cache.removeValue(forKey: cache.keys.first!) }
        return found
    }

    private static func lookup(_ videoId: String) async -> String? {
        let cookies = await WebKitFactory.dataStore.httpCookieStore.allCookies()
            .filter { $0.domain.hasSuffix("youtube.com") }
        guard let sapisid = cookies.first(where: { $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID" })?.value else {
            return nil   // signed out: YouTube Music pairs only for signed-in (Premium) accounts
        }
        let origin = "https://music.youtube.com"
        let ts = Int(Date().timeIntervalSince1970)
        let hash = Insecure.SHA1.hash(data: Data("\(ts) \(sapisid) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "\(origin)/youtubei/v1/next?prettyPrint=false") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
        req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(WebKitFactory.safariVersionSuffix)",
                     forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20251015.01.00", "hl": "en"]],
            "videoId": videoId, "isAudioOnly": true, "enablePersistentPlaylistPanel": true,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let session = URLSession(configuration: .ephemeral)   // our own Cookie header, nothing stored
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return counterpartSong(in: json, for: videoId)
    }

    /// Walks `next`'s queue to the item for `videoId` and returns its ATV counterpart.
    static func counterpartSong(in json: Any, for videoId: String) -> String? {
        func dig(_ v: Any?, _ path: Any...) -> Any? {
            var cur = v
            for step in path {
                if let k = step as? String { cur = (cur as? [String: Any])?[k] }
                else if let i = step as? Int { guard let a = cur as? [Any], a.indices.contains(i) else { return nil }; cur = a[i] }
            }
            return cur
        }
        guard let items = dig(json, "contents", "singleColumnMusicWatchNextResultsRenderer", "tabbedRenderer",
                              "watchNextTabbedResultsRenderer", "tabs", 0, "tabRenderer", "content", "musicQueueRenderer",
                              "content", "playlistPanelRenderer", "contents") as? [Any] else { return nil }
        for item in items {
            guard let wrapper = dig(item, "playlistPanelVideoWrapperRenderer"),
                  dig(wrapper, "primaryRenderer", "playlistPanelVideoRenderer", "videoId") as? String == videoId,
                  let counterparts = dig(wrapper, "counterpart") as? [Any] else { continue }
            for c in counterparts {
                let r = dig(c, "counterpartRenderer", "playlistPanelVideoRenderer")
                let type = dig(r, "navigationEndpoint", "watchEndpoint", "watchEndpointMusicSupportedConfigs",
                               "watchEndpointMusicConfig", "musicVideoType") as? String
                if type == "MUSIC_VIDEO_TYPE_ATV", let id = dig(r, "videoId") as? String, id != videoId { return id }
            }
        }
        return nil
    }
}
