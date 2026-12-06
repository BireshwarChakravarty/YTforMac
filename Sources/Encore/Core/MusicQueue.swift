import Foundation
import Observation

/// What plays, in order: an album, a playlist, a mix or a radio, as YouTube
/// Music builds it. Encore owns the queue (rather than leaving it to the hidden
/// player page), so it always knows the next track and can mix into it.
@MainActor
@Observable
final class MusicQueue {
    private(set) var items: [YTItem] = []
    private(set) var index: Int = -1
    /// The playlist or radio the queue comes from.
    private(set) var playlistId: String?
    /// The playing track's Lyrics and Related pages on YouTube Music.
    private(set) var lyricsBrowseId: String?
    private(set) var relatedBrowseId: String?
    private(set) var isLoading = false

    @ObservationIgnored private var continuation: String?
    @ObservationIgnored private var loadingMore = false
    @ObservationIgnored private var syncingId = ""
    @ObservationIgnored weak var player: PlayerEngine?

    var current: YTItem? { items.indices.contains(index) ? items[index] : nil }
    var next: YTItem? { items.indices.contains(index + 1) ? items[index + 1] : nil }
    var upcoming: ArraySlice<YTItem> { index + 1 < items.count ? items[(index + 1)...] : [] }
    var hasPrevious: Bool { index > 0 }

    static func watchURL(_ videoId: String) -> URL? { URL(string: "https://music.youtube.com/watch?v=\(videoId)") }

    // MARK: Starting

    /// Plays a song: its playlist or album when it came from one, else a radio
    /// of songs like it (YouTube Music's own up next).
    func play(videoId: String, playlistId: String? = nil, params: String? = nil) {
        startLoading()
        // Start the song right away; the rest of the queue follows.
        player?.load(Self.watchURL(videoId)!)
        Task {
            let list = playlistId ?? "RDAMVM\(videoId)"
            let q = await YTMusic.shared.queue(videoId: videoId, playlistId: list, params: params)
            apply(q, current: videoId)
        }
    }

    /// Plays a whole album or playlist from the top (or from `startAt`).
    func play(playlistId: String, startAt videoId: String? = nil, shuffle: Bool = false) {
        startLoading()
        Task {
            guard var q = await YTMusic.shared.queue(videoId: videoId, playlistId: playlistId,
                                                     params: shuffle ? "wAEB8gECKAE%3D" : nil),
                  !q.items.isEmpty else { isLoading = false; return }
            if shuffle, videoId == nil { q.items.shuffle() }
            let first = videoId ?? q.items[0].videoId
            apply(q, current: first)
            if let id = current?.videoId, let url = Self.watchURL(id) { player?.load(url) }
        }
    }

    /// A list the listener picked from (an album's tracks, search results):
    /// those, starting at `item`.
    func play(_ item: YTItem, from list: [YTItem], playlistId: String? = nil) {
        guard let vid = item.videoId else { return }
        let songs = list.filter { $0.videoId != nil }
        items = songs
        index = songs.firstIndex(where: { $0.id == item.id }) ?? 0
        self.playlistId = playlistId
        continuation = nil
        lyricsBrowseId = nil
        relatedBrowseId = nil
        player?.load(Self.watchURL(vid)!)
        // The track's own lyrics and related pages, and (for a single track) a radio to follow it.
        Task {
            let q = await YTMusic.shared.queue(videoId: vid, playlistId: playlistId ?? "RDAMVM\(vid)")
            guard current?.videoId == vid, let q else { return }
            lyricsBrowseId = q.lyricsBrowseId
            relatedBrowseId = q.relatedBrowseId
            if songs.count == 1 { apply(q, current: vid) }
        }
    }

    func startRadio(from videoId: String) {
        play(videoId: videoId, playlistId: "RDAMVM\(videoId)")
    }

    private func startLoading() {
        isLoading = true
        continuation = nil
    }

    private func apply(_ q: YTQueue?, current videoId: String?) {
        isLoading = false
        guard let q, !q.items.isEmpty else { return }
        items = q.items
        playlistId = q.playlistId
        continuation = q.continuation
        lyricsBrowseId = q.lyricsBrowseId
        relatedBrowseId = q.relatedBrowseId
        index = videoId.flatMap { id in items.firstIndex { $0.videoId == id } } ?? 0
    }

    // MARK: Moving through it

    /// The track after the current one, as a URL for the standby deck.
    var nextURL: URL? { next?.videoId.flatMap(Self.watchURL) }

    /// Moves on (the track ended, or Next): returns the new current track.
    @discardableResult
    func advance() -> YTItem? {
        guard index + 1 < items.count else { return nil }
        index += 1
        topUp()
        refreshDetails()
        return current
    }

    @discardableResult
    func back() -> YTItem? {
        guard index > 0 else { return nil }
        index -= 1
        refreshDetails()
        return current
    }

    /// The player moved to `videoId` (a mix finished, the page moved on by
    /// itself): follow it in the queue, or start a radio from it when it isn't in it.
    func sync(to videoId: String) {
        guard !videoId.isEmpty, current?.videoId != videoId else { return }
        if let i = items.firstIndex(where: { $0.videoId == videoId }) {
            index = i
            topUp()
            refreshDetails()
        } else if !isLoading, syncingId != videoId {
            syncingId = videoId
            Task {
                let q = await YTMusic.shared.queue(videoId: videoId, playlistId: "RDAMVM\(videoId)")
                if player?.videoId == videoId { apply(q, current: videoId) }
            }
        }
    }

    /// Jumps to a track in the queue.
    func jump(to item: YTItem) {
        guard let i = items.firstIndex(of: item), let vid = item.videoId else { return }
        index = i
        player?.load(Self.watchURL(vid)!)
        topUp()
        refreshDetails()
    }

    func playNext(_ item: YTItem) {
        guard item.videoId != nil else { return }
        items.insert(item, at: min(items.count, index + 1))
    }

    func addToQueue(_ item: YTItem) {
        guard item.videoId != nil else { return }
        items.append(item)
    }

    func remove(_ item: YTItem) {
        guard let i = items.firstIndex(of: item), i != index else { return }
        items.remove(at: i)
        if i < index { index -= 1 }
    }

    /// Endless queues (radio, mixes) fetch more as they run low.
    private func topUp() {
        guard items.count - index < 6, let token = continuation, !loadingMore else { return }
        loadingMore = true
        Task {
            if let more = await YTMusic.shared.queueContinuation(token, playlistId: playlistId) {
                let known = Set(items.compactMap(\.videoId))
                items += more.items.filter { $0.videoId.map { !known.contains($0) } ?? false }
                continuation = more.continuation
            }
            loadingMore = false
        }
    }

    /// The new current track's Lyrics and Related pages.
    private func refreshDetails() {
        guard let vid = current?.videoId else { return }
        lyricsBrowseId = nil
        relatedBrowseId = nil
        Task {
            let q = await YTMusic.shared.queue(videoId: vid, playlistId: playlistId)
            guard current?.videoId == vid, let q else { return }
            lyricsBrowseId = q.lyricsBrowseId
            relatedBrowseId = q.relatedBrowseId
        }
    }
}
