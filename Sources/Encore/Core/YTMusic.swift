import CryptoKit
import Foundation
import WebKit

// MARK: - Models

/// A link to an artist, album or other page ("The Weeknd", "After Hours").
struct YTLink: Hashable {
    let name: String
    let browseId: String?
}

/// One thing YouTube Music lists: a song, video, album, playlist, artist or episode.
struct YTItem: Identifiable, Hashable {
    enum Kind: String { case song, video, album, playlist, artist, episode, podcast, other }

    var kind: Kind
    var title: String
    /// Everything after the title, as YouTube Music writes it ("Song • The Weeknd • After Hours").
    var subtitle: String
    var artists: [YTLink] = []
    var album: YTLink?
    var duration: String?
    var thumbnail: URL?
    /// The artwork is 16:9 (videos) rather than square.
    var wide = false
    var videoId: String?
    var playlistId: String?
    var browseId: String?
    var params: String?
    /// Inside a playlist (for removing it, later).
    var setVideoId: String?

    var id: String { (videoId ?? browseId ?? playlistId ?? title) + (setVideoId ?? "") }
    var isPlayable: Bool { videoId != nil || (playlistId != nil && browseId == nil) }
    var artistLine: String { artists.isEmpty ? subtitle : artists.map(\.name).joined(separator: ", ") }
    /// Length in seconds, from "3:20" / "1:02:03".
    var seconds: Double? {
        guard let d = duration else { return nil }
        let parts = d.split(separator: ":").compactMap { Double($0) }
        guard parts.count >= 2 else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}

/// A row of items with a title ("Quick picks", "Albums").
struct YTShelf: Identifiable, Hashable {
    enum Style { case list, cards }
    var id: String { title + "\(items.first?.id ?? "")" }
    var title: String
    var subtitle: String?
    var items: [YTItem]
    var style: Style
    /// "More" goes here.
    var moreBrowseId: String?
    var moreParams: String?
}

/// A whole page: an album, playlist, artist, mood, or one of the feeds.
struct YTPage {
    var title: String = ""
    var subtitle: String = ""
    var detail: String = ""
    var description: String?
    var thumbnail: URL?
    var wideHeader = false
    var shelves: [YTShelf] = []
    /// The page's play-all target (album / playlist queue, artist radio).
    var playlistId: String?
    var radioPlaylistId: String?
    /// The page is a list of tracks (album, playlist) rather than shelves.
    var isTrackList: Bool { shelves.count == 1 && shelves[0].style == .list && !shelves[0].items.isEmpty && (playlistId != nil) }
    var chips: [(title: String, params: String?)] = []
}

/// Up next, as YouTube Music builds it for a song in a playlist or radio.
struct YTQueue {
    var items: [YTItem]
    var playlistId: String?
    var continuation: String?
    var lyricsBrowseId: String?
    var relatedBrowseId: String?
}

// MARK: - Client

/// YouTube Music's own web API (the one music.youtube.com uses), signed in
/// with the listener's YouTube cookies when they are signed in.
@MainActor
final class YTMusic {
    static let shared = YTMusic()

    private let origin = "https://music.youtube.com"
    private let clientVersion = "1.20251015.01.00"
    private let session = URLSession(configuration: .ephemeral)   // our own Cookie header, nothing stored

    private func call(_ endpoint: String, _ body: [String: Any], query: String = "") async -> [String: Any]? {
        guard let url = URL(string: "\(origin)/youtubei/v1/\(endpoint)?prettyPrint=false\(query)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(WebKitFactory.safariVersionSuffix)",
                     forHTTPHeaderField: "User-Agent")
        let cookies = await WebKitFactory.dataStore.httpCookieStore.allCookies().filter { $0.domain.hasSuffix("youtube.com") }
        if !cookies.isEmpty {
            req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        if let sapisid = cookies.first(where: { $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID" })?.value {
            let ts = Int(Date().timeIntervalSince1970)
            let hash = Insecure.SHA1.hash(data: Data("\(ts) \(sapisid) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
            req.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
            req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        }
        var b = body
        let region = Locale.current.region?.identifier ?? "US"
        let lang = Locale.preferredLanguages.first.map { String($0.prefix(2)) } ?? "en"
        b["context"] = ["client": ["clientName": "WEB_REMIX", "clientVersion": clientVersion, "hl": lang, "gl": region]]
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: Pages

    func home(params: String? = nil) async -> YTPage? {
        var body: [String: Any] = ["browseId": "FEmusic_home"]
        if let params { body["params"] = params }
        guard let json = await call("browse", body) else { return nil }
        var page = YTParser.page(json)
        page.title = "Home"
        return page
    }

    func explore() async -> YTPage? {
        guard let json = await call("browse", ["browseId": "FEmusic_explore"]) else { return nil }
        var page = YTParser.page(json)
        page.title = "Explore"
        return page
    }

    /// Any page by its browse ID: albums (MPREb…), playlists (VL…), artists
    /// (UC…), moods, charts, the library (FEmusic_liked_…), lyrics, related.
    func page(_ browseId: String, params: String? = nil) async -> YTPage? {
        var body: [String: Any] = ["browseId": browseId]
        if let params { body["params"] = params }
        guard let json = await call("browse", body) else { return nil }
        return YTParser.page(json)
    }

    /// Search: the top result and songs, then albums, artists and playlists.
    func search(_ query: String) async -> YTPage {
        // YouTube Music's search filters (the chips on its search page).
        let filters: [(String, String)] = [
            ("Songs", "EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"), ("Albums", "EgWKAQIYAWoKEAkQBRAKEAMQBA%3D%3D"),
            ("Artists", "EgWKAQIgAWoKEAkQBRAKEAMQBA%3D%3D"), ("Playlists", "EgeKAQQoAEABagoQCRAFEAoQAxAE"),
            ("Videos", "EgWKAQIQAWoKEAkQBRAKEAMQBA%3D%3D"),
        ]
        async let top = call("search", ["query": query])
        var shelves: [YTShelf] = []
        if let json = await top, let card = YTParser.topResult(json) {
            shelves.append(YTShelf(title: "Top result", items: [card], style: .cards))
        }
        for (title, params) in filters {
            guard let json = await call("search", ["query": query, "params": params.removingPercentEncoding ?? params]) else { continue }
            let items = YTParser.shelves(in: json).flatMap(\.items)
            if !items.isEmpty {
                let isList = title == "Songs" || title == "Videos"
                shelves.append(YTShelf(title: title, items: Array(items.prefix(isList ? 12 : 16)), style: isList ? .list : .cards))
            }
        }
        var page = YTPage()
        page.title = query
        page.shelves = shelves
        return page
    }

    /// Search suggestions as you type.
    func suggestions(_ text: String) async -> [String] {
        guard let json = await call("music/get_search_suggestions", ["input": text]) else { return [] }
        var out: [String] = []
        YTParser.walk(json) { key, value in
            if key == "searchSuggestionRenderer", let s = value as? [String: Any], let t = YTParser.text(s["suggestion"]) { out.append(t) }
        }
        return Array(out.prefix(8))
    }

    // MARK: Queue

    /// Up next for a song: the playlist or album it's in, or a radio of songs like it.
    func queue(videoId: String?, playlistId: String?, params: String? = nil) async -> YTQueue? {
        var body: [String: Any] = ["isAudioOnly": true, "enablePersistentPlaylistPanel": true, "tunerSettingValue": "AUTOMIX_SETTING_NORMAL"]
        if let videoId { body["videoId"] = videoId }
        if let playlistId { body["playlistId"] = playlistId }
        if let params { body["params"] = params }
        guard let json = await call("next", body) else { return nil }
        return YTParser.queue(json)
    }

    /// More of an endless queue (radio, mixes).
    func queueContinuation(_ token: String, playlistId: String?) async -> YTQueue? {
        var body: [String: Any] = ["isAudioOnly": true, "enablePersistentPlaylistPanel": true]
        if let playlistId { body["playlistId"] = playlistId }
        let q = "&ctoken=\(token)&continuation=\(token)&type=next"
        guard let json = await call("next", body, query: q) else { return nil }
        return YTParser.queueContinuation(json)
    }

    // MARK: Actions

    /// Like (or remove the like from) a song.
    func like(_ videoId: String, _ on: Bool) async -> Bool {
        await call(on ? "like/like" : "like/removelike", ["target": ["videoId": videoId]]) != nil
    }
}

// MARK: - Parsing

/// Reads YouTube Music's renderer JSON into items, shelves and pages. It walks
/// whatever layout comes back looking for the renderers it knows, which keeps
/// it working when YouTube Music moves things around.
enum YTParser {
    typealias JSON = [String: Any]

    static func dig(_ v: Any?, _ path: Any...) -> Any? {
        var cur = v
        for step in path {
            if let k = step as? String { cur = (cur as? JSON)?[k] }
            else if let i = step as? Int { guard let a = cur as? [Any], a.indices.contains(i) else { return nil }; cur = a[i] }
        }
        return cur
    }

    static func text(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let simple = dig(v, "simpleText") as? String { return simple }
        guard let runs = dig(v, "runs") as? [JSON] else { return nil }
        let t = runs.compactMap { $0["text"] as? String }.joined()
        return t.isEmpty ? nil : t
    }

    static func runs(_ v: Any?) -> [JSON] { dig(v, "runs") as? [JSON] ?? [] }

    /// Calls `visit` for every key/value pair, depth first.
    static func walk(_ v: Any, depth: Int = 0, _ visit: (String, Any) -> Void) {
        guard depth < 40 else { return }
        if let d = v as? JSON {
            for (k, x) in d { visit(k, x); walk(x, depth: depth + 1, visit) }
        } else if let a = v as? [Any] {
            for x in a { walk(x, depth: depth + 1, visit) }
        }
    }

    static func thumbnail(_ v: Any?) -> (URL?, Bool) {
        let candidates = [dig(v, "musicThumbnailRenderer", "thumbnail", "thumbnails"), dig(v, "thumbnails"),
                          dig(v, "croppedSquareThumbnailRenderer", "thumbnail", "thumbnails")]
        guard let list = candidates.compactMap({ $0 as? [JSON] }).first(where: { !$0.isEmpty }),
              let best = list.max(by: { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }),
              var s = best["url"] as? String else { return (nil, false) }
        let w = best["width"] as? Int ?? 0, h = best["height"] as? Int ?? 0
        // Google's image URLs take a size: ask for a sharp one.
        if s.contains("googleusercontent.com"), let r = s.range(of: #"=w\d+-h\d+"#, options: .regularExpression) {
            s.replaceSubrange(r, with: "=w544-h544")
        }
        if s.hasPrefix("//") { s = "https:" + s }
        return (URL(string: s), w > 0 && h > 0 && Double(w) / Double(h) > 1.3)
    }

    private static func pageType(_ nav: Any?) -> String? {
        dig(nav, "browseEndpoint", "browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType") as? String
    }

    private static func kind(forPage type: String?) -> YTItem.Kind {
        switch type {
        case "MUSIC_PAGE_TYPE_ALBUM", "MUSIC_PAGE_TYPE_AUDIOBOOK": return .album
        case "MUSIC_PAGE_TYPE_PLAYLIST": return .playlist
        case "MUSIC_PAGE_TYPE_ARTIST", "MUSIC_PAGE_TYPE_USER_CHANNEL", "MUSIC_PAGE_TYPE_LIBRARY_ARTIST": return .artist
        case "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE": return .podcast
        case "MUSIC_PAGE_TYPE_NON_MUSIC_AUDIO_TRACK_PAGE": return .episode
        default: return .other
        }
    }

    private static func videoKind(_ watch: Any?) -> YTItem.Kind {
        switch dig(watch, "watchEndpointMusicSupportedConfigs", "watchEndpointMusicConfig", "musicVideoType") as? String {
        case "MUSIC_VIDEO_TYPE_ATV": return .song
        case "MUSIC_VIDEO_TYPE_PODCAST_EPISODE": return .episode
        default: return .video
        }
    }

    /// Artists and the album from a run list ("The Weeknd", " • ", "After Hours", " • ", "3:20").
    private static func links(_ runs: [JSON], into item: inout YTItem) {
        for r in runs {
            guard let t = r["text"] as? String else { continue }
            let nav = r["navigationEndpoint"]
            if let id = dig(nav, "browseEndpoint", "browseId") as? String {
                switch kind(forPage: pageType(nav)) {
                case .artist: item.artists.append(YTLink(name: t, browseId: id))
                case .album: item.album = YTLink(name: t, browseId: id)
                default: break
                }
            } else if item.duration == nil, t.range(of: #"^\d{1,2}(:\d{2}){1,2}$"#, options: .regularExpression) != nil {
                item.duration = t
            }
        }
        // Without links (signed out, some lists), the first plain run is usually the artist.
        if item.artists.isEmpty, let first = runs.compactMap({ $0["text"] as? String }).first(where: {
            !["Song", "Video", "Album", "Single", "EP", "Playlist", "Artist", "Episode", " • ", " & ", ", "].contains($0)
        }), item.kind == .song || item.kind == .video {
            item.artists = [YTLink(name: first, browseId: nil)]
        }
    }

    /// One item from any of the item renderers YouTube Music uses.
    static func item(_ key: String, _ r: JSON) -> YTItem? {
        switch key {
        case "musicTwoRowItemRenderer":
            guard let title = text(r["title"]) else { return nil }
            let (thumb, wide) = thumbnail(dig(r, "thumbnailRenderer"))
            var it = YTItem(kind: .other, title: title, subtitle: text(r["subtitle"]) ?? "", thumbnail: thumb, wide: wide)
            let nav = r["navigationEndpoint"]
            if let w = dig(nav, "watchEndpoint") {
                it.kind = videoKind(w)
                it.videoId = dig(w, "videoId") as? String
                it.playlistId = dig(w, "playlistId") as? String
            } else if let wp = dig(nav, "watchPlaylistEndpoint") {
                it.kind = .playlist
                it.playlistId = dig(wp, "playlistId") as? String
            } else if let id = dig(nav, "browseEndpoint", "browseId") as? String {
                it.kind = kind(forPage: pageType(nav))
                it.browseId = id
                if it.kind == .playlist, id.hasPrefix("VL") { it.playlistId = String(id.dropFirst(2)) }
                // Albums and playlists can be played straight from their card.
                if let p = dig(r, "thumbnailOverlay", "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer",
                               "playNavigationEndpoint", "watchPlaylistEndpoint", "playlistId") as? String { it.playlistId = p }
            }
            links(runs(r["subtitle"]), into: &it)
            return it.videoId == nil && it.browseId == nil && it.playlistId == nil ? nil : it

        case "musicResponsiveListItemRenderer":
            let cols = (r["flexColumns"] as? [JSON] ?? []).map { dig($0, "musicResponsiveListItemFlexColumnRenderer", "text") }
            guard let title = cols.first.flatMap({ text($0) }) else { return nil }
            let (thumb, wide) = thumbnail(r["thumbnail"])
            let rest = cols.dropFirst().compactMap { text($0) }.filter { !$0.isEmpty }
            var it = YTItem(kind: .other, title: title, subtitle: rest.joined(separator: " • "), thumbnail: thumb, wide: wide)
            let titleNav = dig(runs(cols.first ?? nil), 0, "navigationEndpoint")
            if let vid = dig(r, "playlistItemData", "videoId") as? String ?? dig(titleNav, "watchEndpoint", "videoId") as? String {
                it.videoId = vid
                it.kind = videoKind(dig(titleNav, "watchEndpoint") ?? dig(r, "overlay", "musicItemThumbnailOverlayRenderer", "content",
                                                                              "musicPlayButtonRenderer", "playNavigationEndpoint", "watchEndpoint"))
                it.setVideoId = dig(r, "playlistItemData", "playlistSetVideoId") as? String
                if let sub = rest.first, sub.hasPrefix("Song") { it.kind = .song }
                if let sub = rest.first, sub.hasPrefix("Episode") { it.kind = .episode }
            } else if let id = dig(r, "navigationEndpoint", "browseEndpoint", "browseId") as? String {
                it.kind = kind(forPage: pageType(r["navigationEndpoint"]))
                it.browseId = id
                if it.kind == .playlist, id.hasPrefix("VL") { it.playlistId = String(id.dropFirst(2)) }
            } else {
                return nil
            }
            for c in cols.dropFirst() { links(runs(c), into: &it) }
            if let fixed = (r["fixedColumns"] as? [JSON])?.first,
               let d = text(dig(fixed, "musicResponsiveListItemFixedColumnRenderer", "text")) { it.duration = d }
            // Search results lead with the type ("Song • The Weeknd • …"): drop it from the subtitle.
            for prefix in ["Song • ", "Video • ", "Album • ", "Single • ", "EP • ", "Playlist • ", "Artist • ", "Episode • "]
            where it.subtitle.hasPrefix(prefix) { it.subtitle.removeFirst(prefix.count) }
            return it

        case "playlistPanelVideoRenderer":
            guard let title = text(r["title"]), let vid = r["videoId"] as? String else { return nil }
            let (thumb, wide) = thumbnail(r["thumbnail"])
            var it = YTItem(kind: videoKind(dig(r, "navigationEndpoint", "watchEndpoint")), title: title,
                            subtitle: text(r["longBylineText"]) ?? text(r["shortBylineText"]) ?? "",
                            duration: text(r["lengthText"]), thumbnail: thumb, wide: wide, videoId: vid)
            it.playlistId = dig(r, "navigationEndpoint", "watchEndpoint", "playlistId") as? String
            it.params = dig(r, "navigationEndpoint", "watchEndpoint", "params") as? String
            links(runs(r["longBylineText"]), into: &it)
            return it

        default:
            return nil
        }
    }

    private static let itemKeys: Set<String> = ["musicTwoRowItemRenderer", "musicResponsiveListItemRenderer", "playlistPanelVideoRenderer"]

    /// The items directly in a shelf's contents.
    private static func items(_ list: Any?) -> [YTItem] {
        (list as? [JSON] ?? []).compactMap { entry in
            for (k, v) in entry where itemKeys.contains(k) { return item(k, v as? JSON ?? [:]) }
            if let inner = entry["playlistPanelVideoWrapperRenderer"] {
                return item("playlistPanelVideoRenderer", dig(inner, "primaryRenderer", "playlistPanelVideoRenderer") as? JSON ?? [:])
            }
            return nil
        }
    }

    /// Every shelf on a page, in order.
    static func shelves(in json: Any) -> [YTShelf] {
        var out: [YTShelf] = []
        func visit(_ v: Any, depth: Int) {
            guard depth < 30 else { return }
            if let d = v as? JSON {
                for (k, x) in d {
                    guard let s = x as? JSON else { visit(x, depth: depth + 1); continue }
                    switch k {
                    case "musicCarouselShelfRenderer":
                        let header = dig(s, "header", "musicCarouselShelfBasicHeaderRenderer")
                        let list = items(s["contents"])
                        let isList = list.allSatisfy { $0.kind == .song || $0.kind == .video } && (s["numItemsPerColumn"] as? String).map { Int($0) ?? 1 > 1 } == true
                        if !list.isEmpty {
                            out.append(YTShelf(title: text(dig(header, "title")) ?? "", subtitle: text(dig(header, "strapline")),
                                               items: list, style: isList ? .list : .cards,
                                               moreBrowseId: dig(header, "moreContentButton", "buttonRenderer", "navigationEndpoint", "browseEndpoint", "browseId") as? String
                                                   ?? dig(header, "title", "runs", 0, "navigationEndpoint", "browseEndpoint", "browseId") as? String,
                                               moreParams: dig(header, "title", "runs", 0, "navigationEndpoint", "browseEndpoint", "params") as? String))
                        }
                    case "musicShelfRenderer", "musicPlaylistShelfRenderer":
                        let list = items(s["contents"])
                        if !list.isEmpty {
                            let isList = list.contains { $0.videoId != nil }
                            out.append(YTShelf(title: text(s["title"]) ?? "", items: list, style: isList ? .list : .cards,
                                               moreBrowseId: dig(s, "bottomEndpoint", "browseEndpoint", "browseId") as? String))
                        }
                    case "gridRenderer":
                        let list = items(s["items"])
                        if !list.isEmpty {
                            out.append(YTShelf(title: text(dig(s, "header", "gridHeaderRenderer", "title")) ?? "", items: list, style: .cards))
                        }
                    case "itemSectionRenderer":
                        let list = items(s["contents"])
                        if !list.isEmpty {
                            if let last = out.last, last.title.isEmpty, last.style == .list {
                                out[out.count - 1].items += list
                            } else {
                                out.append(YTShelf(title: "", items: list, style: .list))
                            }
                        } else {
                            visit(s, depth: depth + 1)
                        }
                    default:
                        visit(s, depth: depth + 1)
                    }
                }
            } else if let a = v as? [Any] {
                for x in a { visit(x, depth: depth + 1) }
            }
        }
        visit(json, depth: 0)
        return out
    }

    /// A page: its header (album, playlist, artist) and its shelves.
    static func page(_ json: JSON) -> YTPage {
        var p = YTPage()
        p.shelves = shelves(in: json)
        var header: JSON?
        walk(json) { k, v in
            guard header == nil, ["musicImmersiveHeaderRenderer", "musicResponsiveHeaderRenderer", "musicVisualHeaderRenderer",
                                  "musicDetailHeaderRenderer", "musicEditablePlaylistDetailHeaderRenderer", "musicHeaderRenderer"].contains(k),
                  var h = v as? JSON else { return }
            if k == "musicEditablePlaylistDetailHeaderRenderer",
               let inner = dig(h, "header", "musicResponsiveHeaderRenderer") as? JSON ?? dig(h, "header", "musicDetailHeaderRenderer") as? JSON { h = inner }
            header = h
            p.wideHeader = k == "musicImmersiveHeaderRenderer" || k == "musicVisualHeaderRenderer"
        }
        if let h = header {
            p.title = text(h["title"]) ?? ""
            p.subtitle = [text(h["straplineTextOne"]), text(h["subtitle"])].compactMap { $0 }.joined(separator: " · ")
            p.detail = text(h["secondSubtitle"]) ?? text(h["monthlyListenerCount"]) ?? ""
            p.description = text(dig(h, "description", "musicDescriptionShelfRenderer", "description")) ?? text(h["description"])
            p.thumbnail = thumbnail(h["thumbnail"] ?? dig(h, "foregroundThumbnail")).0
            p.radioPlaylistId = dig(h, "startRadioButton", "buttonRenderer", "navigationEndpoint", "watchPlaylistEndpoint", "playlistId") as? String
            walk(h) { k, v in
                if p.playlistId == nil, k == "watchPlaylistEndpoint" || k == "watchEndpoint", let id = dig(v, "playlistId") as? String { p.playlistId = id }
            }
        }
        // A playlist or album page's own list.
        walk(json) { k, v in
            if p.playlistId == nil, k == "musicPlaylistShelfRenderer", let id = dig(v, "playlistId") as? String { p.playlistId = id }
        }
        if let chips = dig(json, "contents", "singleColumnBrowseResultsRenderer", "tabs", 0, "tabRenderer", "content",
                           "sectionListRenderer", "header", "chipCloudRenderer", "chips") as? [JSON] {
            p.chips = chips.compactMap { c in
                guard let t = text(dig(c, "chipCloudChipRenderer", "text")) else { return nil }
                return (t, dig(c, "chipCloudChipRenderer", "navigationEndpoint", "browseEndpoint", "params") as? String)
            }
        }
        // Lyrics pages are a single description shelf.
        if p.shelves.isEmpty, p.description == nil {
            walk(json) { k, v in
                if p.description == nil, k == "musicDescriptionShelfRenderer" { p.description = text(dig(v, "description")) }
            }
        }
        return p
    }

    /// The top result card of a search.
    static func topResult(_ json: JSON) -> YTItem? {
        var found: YTItem?
        walk(json) { k, v in
            guard found == nil, k == "musicCardShelfRenderer", let r = v as? JSON, let title = text(r["title"]) else { return }
            let (thumb, wide) = thumbnail(r["thumbnail"])
            var it = YTItem(kind: .other, title: title, subtitle: text(r["subtitle"]) ?? "", thumbnail: thumb, wide: wide)
            let nav = dig(r, "title", "runs", 0, "navigationEndpoint")
            if let w = dig(nav, "watchEndpoint") {
                it.kind = videoKind(w)
                it.videoId = dig(w, "videoId") as? String
            } else if let id = dig(nav, "browseEndpoint", "browseId") as? String {
                it.kind = kind(forPage: pageType(nav))
                it.browseId = id
            }
            links(runs(r["subtitle"]), into: &it)
            if let sub = it.subtitle.components(separatedBy: " • ").first, ["Song", "Video", "Artist", "Album", "Playlist", "Single", "EP"].contains(sub) {
                it.subtitle = it.subtitle.components(separatedBy: " • ").dropFirst().joined(separator: " • ")
            }
            found = it
        }
        return found
    }

    static func queue(_ json: JSON) -> YTQueue? {
        let tabs = dig(json, "contents", "singleColumnMusicWatchNextResultsRenderer", "tabbedRenderer", "watchNextTabbedResultsRenderer", "tabs") as? [JSON] ?? []
        guard let panel = dig(tabs.first, "tabRenderer", "content", "musicQueueRenderer", "content", "playlistPanelRenderer") as? JSON else { return nil }
        var q = YTQueue(items: items(panel["contents"]), playlistId: panel["playlistId"] as? String)
        q.continuation = dig(panel, "continuations", 0, "nextRadioContinuationData", "continuation") as? String
            ?? dig(panel, "continuations", 0, "nextContinuationData", "continuation") as? String
        for t in tabs.dropFirst() {
            let id = dig(t, "tabRenderer", "endpoint", "browseEndpoint", "browseId") as? String
            if let id, id.hasPrefix("MPLY") { q.lyricsBrowseId = id }
            if let id, id.hasPrefix("MPTR") { q.relatedBrowseId = id }
        }
        return q
    }

    static func queueContinuation(_ json: JSON) -> YTQueue? {
        guard let panel = dig(json, "continuationContents", "playlistPanelContinuation") as? JSON else { return nil }
        var q = YTQueue(items: items(panel["contents"]), playlistId: panel["playlistId"] as? String)
        q.continuation = dig(panel, "continuations", 0, "nextRadioContinuationData", "continuation") as? String
            ?? dig(panel, "continuations", 0, "nextContinuationData", "continuation") as? String
        return q
    }
}
