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
    /// Last.fm and ListenBrainz.
    let scrobbler: Scrobbler
    @ObservationIgnored let discord = DiscordPresence()
    @ObservationIgnored private var discordActivity: DiscordPresence.Activity?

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
        scrobbler = Scrobbler(player: player)
        browser = BrowserEngine(settings: AppSettings.shared)
        nowPlaying = NowPlayingCenter(player: player)
        lyrics.player = player
        lyrics.audioTap = audioTap

        player.onBrowseRequest = { [weak self] url in
            self?.browse(url)
        }
        player.onStateChange = { [weak self] in
            guard let self else { return }
            self.nowPlaying.update()
            self.extras.update()
            self.visualizer.isPlaying = self.player.isPlaying
            self.updateDiscord()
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
        applyConnections()
        GlobalShortcuts.shared.setEnabled(settings.globalShortcuts)
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--show"), i + 1 < args.count, let d = Destination(rawValue: args[i + 1]) {
            select(d)
        }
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
            player.load(url)
            return true
        }
        return false
    }

    // MARK: Navigation

    func play(_ url: URL) {
        destination = .nowPlaying
        // Audio mode: the album recording rather than the music video, when YouTube Music pairs one.
        guard settings.mode == .audio, settings.preferAlbumVersions, !Self.inPlaylist(url),
              let id = PlayerEngine.videoId(from: url) else {
            player.load(url)
            return
        }
        Task {
            let alt = await SongVersions.albumVersion(of: id)
            player.load(alt.flatMap { URL(string: "https://www.youtube.com/watch?v=\($0)") } ?? url)
        }
    }

    static func inPlaylist(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "list" } == true
    }

    func browse(_ url: URL) {
        browser.load(url)
        if destination == .nowPlaying { destination = .home }
    }

    func select(_ destination: Destination) {
        if destination != .nowPlaying, destination == self.destination {
            browser.go(to: destination) // re-selecting reloads the feed
        } else if destination != .nowPlaying {
            browser.go(to: destination)
        }
        self.destination = destination
    }

    /// Search field submit: plays links directly, searches otherwise.
    func submitSearch(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        if let url = Self.youtubeURL(in: query) {
            if PlayerEngine.isPlayable(url) && url.path != "/playlist" { play(url) } else { browse(url) }
        } else {
            browser.search(query)
            destination = .home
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

    // MARK: Web navigation (acts on whichever page is showing)

    private var browsing: Bool { destination != .nowPlaying }
    func goBack() { if browsing { browser.goBack() } else { player.goBack() } }
    func goForward() { if browsing { browser.goForward() } else { player.goForward() } }
    func reload() { if browsing { browser.reload() } else { player.webView.reload() } }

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
            destination = .nowPlaying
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

    // MARK: Connections

    func applyConnections() {
        discord.configure(clientId: settings.discordPresence ? settings.discordClientId : "")
        discordActivity = nil
        updateDiscord()
    }

    /// Discord's "Listening to": the song, its artwork and where in it we are.
    /// Kept steady between updates, so Discord isn't sent the same thing again.
    private func updateDiscord() {
        guard settings.discordPresence, !settings.discordClientId.isEmpty else { return }
        guard player.hasMedia, !player.isAd, !player.title.isEmpty else {
            if discordActivity != nil { discordActivity = nil; discord.update(nil) }
            return
        }
        let start = Date().addingTimeInterval(-player.position())
        let end = player.duration > 0 && !player.isLive ? start.addingTimeInterval(player.duration / max(0.1, player.rate)) : nil
        var a = DiscordPresence.Activity(title: player.title, artist: player.author,
                                         artworkURL: "https://i.ytimg.com/vi/\(player.videoId)/hqdefault.jpg",
                                         url: "https://www.youtube.com/watch?v=\(player.videoId)",
                                         start: start, end: end, paused: !player.isPlaying)
        if let last = discordActivity, last.title == a.title, last.paused == a.paused, abs(last.start.timeIntervalSince(a.start)) < 3 {
            a = last
        }
        guard a != discordActivity else { return }
        discordActivity = a
        discord.update(a)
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
