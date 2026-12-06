import AppKit
import Observation
import SwiftUI

/// The root object: owns the engines and the cross-window UI state.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let settings = AppSettings.shared
    let player: PlayerEngine
    let browser: BrowserEngine
    let visualizer = VisualizerEngine()
    let lyrics = LyricsService()
    @ObservationIgnored let audioTap: AudioTap
    @ObservationIgnored private var visualizerOnScreen = false
    @ObservationIgnored private(set) var nowPlaying: NowPlayingCenter!
    /// SponsorBlock, chapters, the sleep timer, resume and notifications.
    let extras: PlaybackExtras
    /// What plays next (YouTube Music's queue, owned by Encore).
    let queue = MusicQueue()
    /// Loaded YouTube Music pages, kept while the app runs.
    @ObservationIgnored private var pageCache: [String: YTPage] = [:]
    /// Your mixes, from the home page (for the sidebar).
    private(set) var mixes: [YTItem] = []
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    @ObservationIgnored private var backStack: [Destination] = []
    @ObservationIgnored private var forwardStack: [Destination] = []

    /// The selected sidebar destination in the main window.
    var destination: Destination = .home
    /// Set to focus the toolbar search field.
    var searchText = ""
    var toast: Toast?
    /// Full-screen visualiser: just the visuals, controls appear on mouse move.
    var immersive = false

    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Captured from SwiftUI so AppKit code (Dock, launch) can open the main window.
    @ObservationIgnored var openMainWindow: (() -> Void)?

    private init() {
        let tap = AudioTap()
        audioTap = tap
        player = PlayerEngine(settings: AppSettings.shared)
        extras = PlaybackExtras(player: player, settings: AppSettings.shared, beats: tap.beats)
        browser = BrowserEngine(settings: AppSettings.shared)
        nowPlaying = NowPlayingCenter(player: player)
        lyrics.player = player
        lyrics.audioTap = audioTap
        queue.player = player
        player.nextProvider = { [weak self] in self?.queue.nextURL }
        player.onNextRequest = { [weak self] in
            guard let self, let item = self.queue.advance(), let id = item.videoId, let url = MusicQueue.watchURL(id) else { return false }
            self.player.load(url)
            return true
        }
        player.onPreviousRequest = { [weak self] in
            guard let self, let item = self.queue.back(), let id = item.videoId, let url = MusicQueue.watchURL(id) else { return false }
            self.player.load(url)
            return true
        }
        player.onTrackEnded = { [weak self] in
            guard let self else { return }
            if let item = self.queue.advance(), let id = item.videoId, let url = MusicQueue.watchURL(id) {
                self.player.load(url)
            } else {
                self.player.pause()
            }
        }
        player.artworkURLProvider = { [weak self] id in
            guard let self else { return nil }
            return self.queue.items.first(where: { $0.videoId == id && !$0.wide })?.thumbnail
        }
        extras.nextItemProvider = { [weak self] in self?.queue.next }

        player.onBrowseRequest = { [weak self] url in
            self?.browse(url)
        }
        player.onStateChange = { [weak self] in
            guard let self else { return }
            self.nowPlaying.update()
            self.queue.sync(to: self.player.videoId)
            self.extras.update()
            self.visualizer.isPlaying = self.player.isPlaying
            self.audioTap.setPlaying(self.player.isPlaying)
            if self.settings.visualizerStyle.isLyrics { self.refreshLyrics() }
        }
        extras.toast = { [weak self] text, symbol, title, action in
            self?.showToast(text, symbol: symbol, actionTitle: title, action: action)
        }
        player.onVisualizerDemand = { [weak self] onScreen in
            self?.visualizerOnScreen = onScreen
            self?.refreshAudioCapture()
        }
        audioTap.onFrame = { [weak self] bands, level, wave in
            MainActor.assumeIsolated { self?.visualizer.ingest(bands: bands, level: level, wave: wave) }
        }
        audioTap.onStatus = { [weak self] status in
            MainActor.assumeIsolated { self?.visualizer.audioStatus = status }
        }
        browser.onPlayRequest = { [weak self] url in
            self?.play(url)
        }
        visualizer.sensitivity = Float(settings.visualizerSensitivity)
    }

    func start() {
        applyAppearance()
        browser.loadInitialIfNeeded()
        if !applyLaunchArguments() {
            player.restoreLastSession()
        }
        if player.hasMedia { destination = .nowPlaying }
        refreshAudioCapture()
        GlobalShortcuts.shared.setEnabled(settings.globalShortcuts)
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--show"), i + 1 < args.count,
           let d = Destination.menu.first(where: { $0.title.lowercased().replacingOccurrences(of: " ", with: "") == args[i + 1].lowercased() }) {
            select(d)
        }
        Task { await loadMixes() }
        DebugSnapshots.runIfRequested(model: self)
    }

    /// Command-line options, handy from Terminal and for automated checks:
    ///   open -a Encore --args --play <youtube-url> --mode audio|video --visualizer <style>
    /// Returns true when a URL was played.
    private func applyLaunchArguments() -> Bool {
        let args = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if let m = value("--mode").flatMap(PlaybackMode.init(rawValue:)) { settings.mode = m }
        if let v = value("--visualizer").flatMap(VisualizerStyle.init(rawValue:)) { settings.visualizerStyle = v }
        if let s = value("--play"), let url = Self.youtubeURL(in: s), PlayerEngine.isPlayable(url) {
            play(url)
            return true
        }
        return false
    }

    // MARK: Navigation

    /// Plays a YouTube or YouTube Music link: the song with its playlist, or a radio from it.
    func play(_ url: URL) {
        navigate(.nowPlaying)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let list = items.first(where: { $0.name == "list" })?.value
        if let id = PlayerEngine.videoId(from: url) {
            queue.play(videoId: id, playlistId: list)
        } else if let list {
            queue.play(playlistId: list)
        } else {
            player.load(url)
        }
    }

    static func inPlaylist(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "list" } == true
    }

    /// Plays an item from a list: songs start a queue of the list, albums and
    /// playlists play from the top, artists start their radio.
    func play(_ item: YTItem, in list: [YTItem] = [], playlistId: String? = nil) {
        if let vid = item.videoId {
            if list.count > 1 { queue.play(item, from: list, playlistId: playlistId) }
            else { queue.play(videoId: vid, playlistId: item.playlistId ?? playlistId) }
            navigate(.nowPlaying)
        } else if let pl = item.playlistId {
            queue.play(playlistId: pl)
            navigate(.nowPlaying)
        } else {
            open(item)
        }
    }

    /// Opens an album, playlist or artist page.
    func open(_ item: YTItem) {
        guard let id = item.browseId else { play(item); return }
        navigate(.page(id: id, params: item.params, title: item.title))
    }

    /// A YouTube page that isn't a video: the YouTube view.
    func browse(_ url: URL) {
        browser.load(url)
        navigate(.youtube)
    }

    func select(_ destination: Destination) { navigate(destination) }

    func navigate(_ d: Destination) {
        guard d != destination else {
            if d == .home { pageCache[d.id] = nil; refreshToken += 1 }
            return
        }
        backStack.append(destination)
        if backStack.count > 50 { backStack.removeFirst() }
        forwardStack = []
        destination = d
        syncHistoryFlags()
    }

    /// Bumped to make the visible page load again.
    private(set) var refreshToken = 0

    private func syncHistoryFlags() {
        canGoBack = !backStack.isEmpty || (destination == .youtube && browser.canGoBack)
        canGoForward = !forwardStack.isEmpty
    }

    /// A YouTube Music page, from memory when it was loaded before.
    func page(for d: Destination, fresh: Bool = false) async -> YTPage? {
        if !fresh, let hit = pageCache[d.id] { return hit }
        let result: YTPage?
        switch d {
        case .home: result = await YTMusic.shared.home()
        case .explore: result = await YTMusic.shared.explore()
        case .search(let q): result = await YTMusic.shared.search(q)
        default:
            guard let id = d.browseId else { return nil }
            if case .page(_, let params, _) = d { result = await YTMusic.shared.page(id, params: params) }
            else { result = await YTMusic.shared.page(id) }
        }
        if let result { pageCache[d.id] = result }
        if d == .home, let result { updateMixes(from: result) }
        return result
    }

    func loadMixes() async {
        _ = await page(for: .home)
    }

    private func updateMixes(from home: YTPage) {
        let all = home.shelves.flatMap(\.items).filter { $0.kind == .playlist && $0.title.localizedCaseInsensitiveContains("mix") }
        var seen = Set<String>()
        mixes = Array(all.filter { seen.insert($0.id).inserted }.prefix(6))
    }

    /// Search field submit: plays links directly, searches YouTube Music otherwise.
    func submitSearch(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        if let url = Self.youtubeURL(in: query) {
            if PlayerEngine.isPlayable(url) && url.path != "/playlist" { play(url) } else { browse(url) }
        } else {
            navigate(.search(query))
        }
    }

    func playFromClipboard() {
        guard let string = NSPasteboard.general.string(forType: .string),
              let url = Self.youtubeURL(in: string), PlayerEngine.isPlayable(url) else {
            showToast("No YouTube link on the clipboard", symbol: "doc.on.clipboard")
            return
        }
        play(url)
        showToast("Playing link from clipboard", symbol: "link")
    }

    func copyCurrentLink() {
        guard player.hasMedia else { return }
        var link = "https://youtu.be/\(player.videoId)"
        let seconds = Int(player.position())
        if seconds > 5, !player.isLive { link += "?t=\(seconds)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        showToast("Link copied", symbol: "link")
    }

    // MARK: Back and forward

    func goBack() {
        if destination == .youtube, browser.canGoBack { browser.goBack(); return }
        guard let d = backStack.popLast() else { return }
        forwardStack.append(destination)
        destination = d
        syncHistoryFlags()
    }

    func goForward() {
        guard let d = forwardStack.popLast() else { return }
        backStack.append(destination)
        destination = d
        syncHistoryFlags()
    }

    func reload() {
        switch destination {
        case .youtube: browser.reload()
        case .nowPlaying: player.webView.reload()
        default:
            pageCache[destination.id] = nil
            refreshToken += 1
        }
    }

    static func youtubeURL(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate), let host = url.host?.lowercased(),
              host.hasSuffix("youtube.com") || host == "youtu.be" else { return nil }
        return url
    }

    // MARK: Mode

    func setMode(_ mode: PlaybackMode) {
        guard settings.mode != mode else { return }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            settings.mode = mode
        }
        player.applyQuality()
        showToast(mode == .audio ? "Audio mode · video paused to save data" : "Video mode",
                  symbol: mode.symbol)
    }

    func toggleMode() { setMode(settings.mode.toggled) }

    /// Enters or leaves the full-screen visualiser (and macOS full screen with it).
    func toggleImmersive() {
        let entering = !immersive
        if entering {
            navigate(.nowPlaying)
            if settings.mode == .video { setMode(.audio) }
        }
        withAnimation(.easeInOut(duration: 0.35)) { immersive = entering }
        let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) ?? NSApp.keyWindow
        if let window, window.styleMask.contains(.fullScreen) != entering {
            window.toggleFullScreen(nil)
        }
    }

    /// Runs the system-audio tap only while a visualiser is on screen.
    func refreshAudioCapture() {
        // DJ Mix listens for the beat, so it needs the tap too.
        let active = (visualizerOnScreen || settings.transition == .djMix) && settings.visualizerUsesAudio
        audioTap.setActive(active, playing: player.isPlaying)
        if !active { visualizer.audioStatus = settings.visualizerUsesAudio ? .idle : .idle }
    }

    /// Looks up lyrics for the current track. Only called while a lyrics style
    /// is chosen, so nothing is sent to the lyrics service otherwise.
    func refreshLyrics() {
        lyrics.update(videoId: player.videoId, title: player.title, author: player.author,
                      duration: player.duration, isAd: player.isAd)
    }

    func cycleVisualizer() {
        settings.visualizerStyle = settings.visualizerStyle.next
        showToast(settings.visualizerStyle.title, symbol: settings.visualizerStyle.symbol)
    }

    // MARK: Appearance

    func applyAppearance() {
        NSApp.appearance = settings.appearance == .dark ? NSAppearance(named: .darkAqua) : nil
    }

    // MARK: Toasts

    struct Toast: Equatable, Identifiable {
        let id = UUID()
        let text: String
        let symbol: String
        var actionTitle: String? = nil
        var action: (() -> Void)? = nil
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    func showToast(_ text: String, symbol: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            toast = Toast(text: text, symbol: symbol, actionTitle: actionTitle, action: action)
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(action == nil ? 1.8 : 4.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { self?.toast = nil }
        }
    }
}
