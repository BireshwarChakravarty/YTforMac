import AppKit
import Observation
import WebKit

/// Owns the dedicated playback web view and mirrors YouTube's player state.
///
/// There is exactly one player for the lifetime of the app. It is never torn
/// down when windows close, which is what lets media keys resume playback at
/// any time without bringing a window forward.
@MainActor
@Observable
final class PlayerEngine: NSObject {

    // MARK: Observable state

    private(set) var videoId: String = ""
    private(set) var title: String = ""
    private(set) var author: String = ""
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var isAd = false
    private(set) var isLive = false
    private(set) var rate: Double = 1
    private(set) var volume: Double = 100
    private(set) var isMuted = false
    private(set) var playlistId: String = ""
    private(set) var currentURL: URL?
    private(set) var artwork: NSImage?
    private(set) var palette: ArtworkPalette = .brand
    /// A playability problem reported by YouTube (sign-in wall, unavailable video…).
    private(set) var playerError: String?
    /// The quality YouTube is currently streaming, e.g. "1080p" or "4K".
    private(set) var currentQuality: String = ""

    /// Position anchor used to interpolate a smooth playhead between updates.
    private(set) var anchorTime: Double = 0
    private(set) var anchorDate = Date()

    var hasMedia: Bool { !videoId.isEmpty }

    /// Current playhead, interpolated from the last reported position.
    func position(at date: Date = Date()) -> Double {
        guard isPlaying, !isBuffering else { return anchorTime }
        let t = anchorTime + date.timeIntervalSince(anchorDate) * rate
        return duration > 0 ? min(t, duration) : t
    }

    // MARK: Collaborators

    /// The deck that is playing (and on screen). Two decks let the next track
    /// load silently in the background and be mixed in like a DJ would.
    var webView: WKWebView { activeDeck == 0 ? deckA : deckB }
    private(set) var activeDeck = 0
    private let deckA: WKWebView
    private let deckB: WKWebView
    /// The deck that isn't playing: preloads the next track.
    private var standbyView: WKWebView { activeDeck == 0 ? deckB : deckA }

    @ObservationIgnored var onBrowseRequest: (@MainActor (URL) -> Void)?
    /// The next track's address, from Encore's queue (nil: ask the page).
    @ObservationIgnored var nextProvider: (@MainActor () -> URL?)?
    /// Next / Previous / a track's end, when Encore's queue decides what plays.
    @ObservationIgnored var onNextRequest: (@MainActor () -> Bool)?
    @ObservationIgnored var onPreviousRequest: (@MainActor () -> Bool)?
    @ObservationIgnored var onTrackEnded: (@MainActor () -> Void)?
    /// Square album art for a video, when the queue has it (YouTube Music's own artwork).
    @ObservationIgnored var artworkURLProvider: (@MainActor (String) -> URL?)?
    @ObservationIgnored var onStateChange: (@MainActor () -> Void)?
    /// Called when the number of on-screen visualisers changes between zero and non-zero.
    @ObservationIgnored var onVisualizerDemand: (@MainActor (Bool) -> Void)?
    private let settings: AppSettings
    @ObservationIgnored private var lastTransport: (kind: String, at: Date) = ("", .distantPast)
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var lastSaved = Date.distantPast
    @ObservationIgnored private var visualizerDemand = 0
    private let proxies: [ScriptMessageProxy]

    // MARK: Mixing state

    /// The track the standby deck is preparing, and whether it's ready to mix in.
    @ObservationIgnored private(set) var standbyId = ""
    @ObservationIgnored private var standbyURL: URL?
    @ObservationIgnored private var standbyLoadedAt = Date.distantPast
    @ObservationIgnored private(set) var standbyReady = false
    /// The standby couldn't be used for this transition (an ad, an error).
    @ObservationIgnored private(set) var standbyFailed = false
    /// The deck fading out during a mix.
    @ObservationIgnored private var outgoing: WKWebView?
    @ObservationIgnored private var retireTask: Task<Void, Never>?
    @ObservationIgnored private var incomingStarted = false
    /// The video that arrived through the last mix (so extras leave its fade alone).
    @ObservationIgnored private(set) var mixedInVideoId = ""
    /// Tracks left behind by mixes, for Previous (each deck has its own history).
    @ObservationIgnored private var mixHistory: [URL] = []
    var isMixing: Bool { outgoing != nil }
    /// True once for the video that arrived through the last mix.
    func takeMixedIn(_ id: String) -> Bool {
        guard !id.isEmpty, id == mixedInVideoId else { return false }
        mixedInVideoId = ""
        return true
    }

    init(settings: AppSettings) {
        self.settings = settings
        var proxies: [ScriptMessageProxy] = []
        func makeDeck() -> WKWebView {
            let proxy = ScriptMessageProxy()
            proxies.append(proxy)
            let config = WebKitFactory.makeConfiguration(
                scripts: [Scripts.visibilitySpoof, Scripts.baseStyle, PlayerEngine.initialSettingsScript(settings), Scripts.player],
                handler: proxy,
                backgroundPlayback: true
            )
            let view = WebKitFactory.makeWebView(configuration: config)
            // A stray two-finger swipe or pinch over the video must never
            // navigate away from (and stop) what's playing.
            view.allowsBackForwardNavigationGestures = false
            view.allowsMagnification = false
            return view
        }
        deckA = makeDeck()
        deckB = makeDeck()
        self.proxies = proxies
        super.init()
        for (proxy, deck) in zip(proxies, [deckA, deckB]) {
            proxy.onMessage = { [weak self, weak deck] body in
                guard let self, let deck else { return }
                self.receive(body, from: deck)
            }
            deck.navigationDelegate = self
            deck.uiDelegate = self
            WebViewParking.shared.park(deck)
        }
        volume = settings.lastVolume
    }

    private static func initialSettingsScript(_ s: AppSettings) -> String {
        let quality = s.effectiveQuality.rawValue
        return """
        window.__encoreInitial = {
          autoSkipAds: \(s.autoSkipAds),
          dismissStillWatching: \(s.dismissStillWatching),
          cinema: \(s.cinemaLayout),
          quality: '\(quality)'
        };
        """
    }

    // MARK: Loading

    /// Starts playing a YouTube URL (watch, shorts, live, youtu.be or playlist).
    func load(_ url: URL, holdAutoplay: Bool = false) {
        guard let normalized = Self.normalize(url) else { return }
        var target = normalized
        if holdAutoplay, var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) {
            components.fragment = "encore-hold"
            target = components.url ?? normalized
        }
        cancelStandby()
        retireOutgoing()
        currentURL = normalized
        if videoId.isEmpty, let id = Self.videoId(from: normalized) {
            // Optimistic metadata so the UI reacts instantly.
            videoId = id
            loadArtwork(for: id)
        }
        webView.load(URLRequest(url: target))
    }

    func restoreLastSession() {
        guard settings.resumeOnLaunch, let string = settings.lastURL, var components = URLComponents(string: string) else { return }
        let position = Int(settings.lastPosition)
        var items = (components.queryItems ?? []).filter { $0.name != "t" }
        if position > 5 { items.append(URLQueryItem(name: "t", value: "\(position)s")) }
        components.queryItems = items
        if let url = components.url { load(url, holdAutoplay: true) }
    }

    /// Converts any supported YouTube URL into a canonical watch URL.
    static func normalize(_ url: URL) -> URL? {
        guard let host = url.host?.lowercased() else { return nil }
        if host == "youtu.be" {
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !id.isEmpty else { return nil }
            var c = URLComponents(string: "https://www.youtube.com/watch")!
            var items = [URLQueryItem(name: "v", value: id)]
            items += URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name != "v" } ?? []
            c.queryItems = items
            return c.url
        }
        guard host.hasSuffix("youtube.com") else { return nil }
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.scheme = "https"
        c?.host = host == "music.youtube.com" ? "music.youtube.com" : "www.youtube.com"
        if url.path.hasPrefix("/playlist"), let list = c?.queryItems?.first(where: { $0.name == "list" })?.value {
            var w = URLComponents(string: "https://www.youtube.com/watch")!
            w.queryItems = [URLQueryItem(name: "list", value: list)]
            return w.url
        }
        return c?.url
    }

    static func videoId(from url: URL) -> String? {
        let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let v = c?.queryItems?.first(where: { $0.name == "v" })?.value, !v.isEmpty { return v }
        let parts = url.path.split(separator: "/")
        if parts.count >= 2, ["shorts", "live", "embed"].contains(parts[0]) { return String(parts[1]) }
        if url.host == "youtu.be", let first = parts.first { return String(first) }
        return nil
    }

    static func isPlayable(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "youtu.be" { return url.path.count > 1 }
        guard host.hasSuffix("youtube.com") else { return false }
        if url.path == "/watch" || url.path.hasPrefix("/shorts/") || url.path.hasPrefix("/live/") { return true }
        if url.path == "/playlist", URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "list" }) == true {
            return true
        }
        return false
    }

    // MARK: Transport

    func play() { run("window.__encore && window.__encore.play()") }
    func pause() {
        // Pausing mid-mix: the outgoing track stops too and the new one is at full volume.
        if isMixing { finishMix() }
        run("window.__encore && window.__encore.pause()")
    }
    func togglePlayPause() { isPlaying ? pause() : play() }

    func next() {
        if isMixing { finishMix() }
        // The next track is already loaded: a quick mix instead of a hard cut.
        if standbyReady, settings.transition != .off, isPlaying, !isAd {
            beginMix(over: 2.0, startAt: 0)
            return
        }
        if standbyReady {
            beginMix(over: 0.3, startAt: 0)     // already loaded: switch over at once
            return
        }
        if onNextRequest?() == true { return }
        run("window.__encore && window.__encore.next()")
    }

    func previous() {
        if isMixing { finishMix() }
        if position() > 4 { seek(to: 0); return }
        if onPreviousRequest?() == true { return }
        webView.evaluateJavaScript("window.__encore ? window.__encore.previous() : 'history'") { [weak self] result, _ in
            guard let self else { return }
            if (result as? String) == "history" {
                if let item = self.backItem { self.webView.go(to: item) }
                else if let url = self.mixHistory.popLast() { self.load(url) }
                else { self.seek(to: 0) }
            }
        }
    }

    /// The nearest earlier page in this deck that is a video (skips the blank
    /// pages a deck shows between mixes).
    private var backItem: WKBackForwardListItem? {
        webView.backForwardList.backList.last { PlayerEngine.isPlayable($0.url) }
    }
    private var forwardItem: WKBackForwardListItem? {
        webView.backForwardList.forwardList.first { PlayerEngine.isPlayable($0.url) }
    }
    var canGoBack: Bool { backItem != nil || !mixHistory.isEmpty }
    var canGoForward: Bool { forwardItem != nil }
    func goBack() {
        if let item = backItem { webView.go(to: item) } else if let url = mixHistory.popLast() { load(url) }
    }
    func goForward() { if let item = forwardItem { webView.go(to: item) } }

    func seek(to seconds: Double) {
        guard !isAd else { return }
        anchorTime = max(0, seconds)
        anchorDate = Date()
        run("window.__encore && window.__encore.seek(\(max(0, seconds)))")
    }

    func skip(by seconds: Double) { seek(to: position() + seconds) }

    func setVolume(_ value: Double) {
        volume = max(0, min(100, value))
        if volume > 0 { isMuted = false }
        settings.lastVolume = volume
        run("window.__encore && window.__encore.setVolume(\(volume))")
        // The other deck follows (keeping its own fade).
        run("window.__encore && window.__encore.setUserVolume(\(volume), \(isMuted))", on: standbyView)
    }

    /// A fade on top of the volume (0...1) for crossfades and the sleep timer.
    /// The page ramps there over `seconds` on an equal-power curve; the volume
    /// setting itself never moves.
    func fade(to value: Double, over seconds: Double) {
        let v = max(0, min(1, value))
        fadeLevel = v
        run("window.__encore && window.__encore.fadeTo(\(v), \(max(0, seconds)))")
    }
    /// The gain the active deck is at, or heading for.
    @ObservationIgnored private(set) var fadeLevel: Double = 1

    func toggleMute() {
        isMuted.toggle()
        run("window.__encore && window.__encore.setMuted(\(isMuted))")
        run("window.__encore && window.__encore.setUserVolume(\(volume), \(isMuted))", on: standbyView)
    }

    func setRate(_ value: Double) { run("window.__encore && window.__encore.setRate(\(value))") }
    func applyKeepPitch() { forEachDeck { self.run("window.__encore && window.__encore.setKeepPitch(\(self.settings.keepPitch))", on: $0) } }
    func showAirPlay() { run("window.__encore && window.__encore.showAirPlay()") }

    /// Radio from the playing track: YouTube's endless mix of songs like it.
    func startRadio() {
        guard hasMedia, let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)&list=RD\(videoId)") else { return }
        let t = Int(position())
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if t > 3 { c?.queryItems?.append(URLQueryItem(name: "t", value: "\(t)s")) }
        load(c?.url ?? url)
    }

    /// The current video's description (for chapters), once YouTube has it for this video.
    func videoDescription() async -> String? {
        let id = videoId
        let js = """
        (() => { try { const p = document.getElementById('movie_player');
          const r = p && p.getPlayerResponse && p.getPlayerResponse();
          if (r && r.videoDetails && r.videoDetails.videoId === '\(id)') return r.videoDetails.shortDescription || ''; } catch (e) {}
          return '__pending__'; })()
        """
        let result: String? = await withCheckedContinuation { cont in
            webView.evaluateJavaScript(js) { value, _ in cont.resume(returning: value as? String) }
        }
        return result == "__pending__" ? nil : result
    }

    /// Remote commands can arrive twice for one key press (once through
    /// `MPRemoteCommandCenter`, once through WebKit's media session). Collapse
    /// them so a press always acts exactly once.
    func handleRemote(_ command: RemoteCommand) {
        let kind: String
        switch command {
        case .play, .pause, .toggle: kind = "transport"
        case .next: kind = "next"
        case .previous: kind = "previous"
        case .seekForward, .seekBackward, .seek: kind = "seek-\(command)"
        }
        let now = Date()
        if lastTransport.kind == kind, now.timeIntervalSince(lastTransport.at) < 0.35 { return }
        lastTransport = (kind, now)

        switch command {
        case .play: play()
        case .pause: pause()
        case .toggle: togglePlayPause()
        case .next: next()
        case .previous: previous()
        case .seekForward: skip(by: settings.skipInterval)
        case .seekBackward: skip(by: -settings.skipInterval)
        case .seek(let t): seek(to: t)
        }
    }

    // MARK: DJ mix

    /// Asks the playing page for the next track and loads it, silent and held,
    /// on the standby deck. Calls back with the next video's ID (nil when
    /// playback would simply stop after this track).
    func prepareNext(_ done: @escaping @MainActor (String?) -> Void) {
        guard !isMixing else { done(nil); return }
        if let provider = nextProvider {
            guard let url = provider(), let id = Self.videoId(from: url), id != videoId,
                  var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { done(nil); return }
            if id == standbyId { done(id); return }
            resetStandby()
            standbyId = id
            standbyURL = url
            standbyLoadedAt = Date()
            c.fragment = "encore-standby"
            standbyView.load(URLRequest(url: c.url ?? url))
            done(id)
            return
        }
        webView.evaluateJavaScript("window.__encore ? window.__encore.nextURL() : ''") { [weak self] result, _ in
            guard let self else { return }
            guard let string = result as? String, !string.isEmpty, let raw = URL(string: string),
                  let url = Self.normalize(raw), let id = Self.videoId(from: url), id != self.videoId,
                  let original = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                done(nil); return
            }
            if id == self.standbyId { done(id); return }   // already loading, ready or ruled out
            Task { @MainActor in
                var c = original
                let nextId = id
                let nextURL = url
                guard !self.isMixing else { done(nil); return }
                self.resetStandby()
                self.standbyId = nextId
                self.standbyURL = nextURL
                self.standbyLoadedAt = Date()
                c.fragment = "encore-standby"
                self.standbyView.load(URLRequest(url: c.url ?? nextURL))
                done(nextId)
            }
        }
    }

    /// The ID of the track YouTube would play next, without loading it.
    func peekNext(_ done: @escaping @MainActor (String?) -> Void) {
        if let provider = nextProvider {
            done(provider().flatMap { Self.videoId(from: $0) })
            return
        }
        webView.evaluateJavaScript("window.__encore ? window.__encore.nextURL() : ''") { result, _ in
            guard let string = result as? String, let raw = URL(string: string),
                  let url = Self.normalize(raw), let id = Self.videoId(from: url) else { done(nil); return }
            done(id)
        }
    }

    private func receiveStandby(type: String, body: [String: Any]) {
        guard !standbyId.isEmpty else { return }
        switch type {
        case "ready":
            syncSettings(standbyView)
            run("window.__encore && window.__encore.prepareStandby(\(volume), \(isMuted))", on: standbyView)
        case "state":
            let error = body["error"] as? String ?? ""
            if !error.isEmpty || body["isAd"] as? Bool == true {
                // An ad or a playability problem can't be mixed in: let this
                // transition happen the ordinary way.
                standbyFailed = true
                standbyReady = false
                standbyView.load(URLRequest(url: URL(string: "about:blank")!))
                return
            }
            let id = body["videoId"] as? String ?? ""
            let duration = (body["duration"] as? NSNumber)?.doubleValue ?? 0
            // Buffered, or at least known to the player for a few seconds (a
            // held video may not buffer until it plays; the rise waits for sound).
            let settled = Date().timeIntervalSince(standbyLoadedAt) > 5
            if id == standbyId, duration > 0, body["loaded"] as? Bool == true || settled { standbyReady = true }
        default:
            break
        }
    }

    /// Starts the next track on the standby deck and crosses over to it: the
    /// new track rises while this one falls, over `seconds`.
    /// Gain envelopes for a mix, as [[progress, gain], ...] (nil: equal-power crossfade).
    struct MixCurves {
        let incoming: [[Double]]
        let outgoing: [[Double]]
        /// The DJ swap: the new track comes in low, the two trade places in
        /// about a bar halfway through, and the old one leaves quietly. Two
        /// songs are never both loud for long, which is what keeps a mix
        /// without EQ clean.
        static let swap = MixCurves(
            incoming: [[0, 0], [0.45, 0.25], [0.5, 0.28], [0.62, 1], [1, 1]],
            outgoing: [[0, 1], [0.5, 1], [0.62, 0.25], [0.85, 0.08], [1, 0]]
        )
        /// The drop: the new track comes in on the downbeat at full volume
        /// and the old one is gone within a beat (tempos that don't match
        /// would clash in any overlap). Used over one bar.
        static let drop = MixCurves(
            incoming: [[0, 0], [0.04, 1], [1, 1]],
            outgoing: [[0, 1], [0.04, 0.45], [0.25, 0], [1, 0]]
        )
        var js: (String, String) {
            func enc(_ p: [[Double]]) -> String { "[" + p.map { "[\($0[0]),\($0[1])]" }.joined(separator: ",") + "]" }
            return (enc(incoming), enc(outgoing))
        }
    }

    func beginMix(over seconds: Double, startAt: Double, rate: Double? = nil, curves: MixCurves? = nil) {
        guard standbyReady, !isMixing else { return }
        let fromDeck = webView
        let toDeck = standbyView
        if let currentURL { mixHistory.append(currentURL); if mixHistory.count > 30 { mixHistory.removeFirst() } }
        outgoing = fromDeck
        incomingStarted = false
        mixedInVideoId = standbyId
        let incomingURL = standbyURL
        standbyReady = false
        standbyFailed = false
        standbyId = ""
        standbyURL = nil
        let s = max(0.5, seconds)
        let (inJS, outJS) = curves?.js ?? ("null", "null")
        run("window.__encore && window.__encore.mixOut(\(s), \(outJS))", on: fromDeck)
        let r = rate.map { min(1.06, max(0.94, $0)) } ?? 1
        run("window.__encore && window.__encore.mixIn(\(s), \(max(0, startAt)), \(r), \(inJS))", on: toDeck)
        // The new deck becomes the player (and moves on screen). Switch the
        // track now, so nothing per-video (SponsorBlock, resume) acts on the
        // new deck with the old track's data.
        activeDeck = activeDeck == 0 ? 1 : 0
        fadeLevel = 1
        if let incomingURL { currentURL = incomingURL }
        videoId = mixedInVideoId
        title = ""; author = ""; duration = 0; playerError = nil
        anchorTime = max(0, startAt)
        anchorDate = Date()
        loadArtwork(for: mixedInVideoId)
        onStateChange?()
        retireTask?.cancel()
        retireTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(s + 0.4))
            guard !Task.isCancelled, let self else { return }
            self.retireOutgoing()
            // Tempo-matched: ease the new track back to its own speed.
            if r != 1 { self.run("window.__encore && window.__encore.easeRate(1, 16)") }
        }
    }

    /// Ends a mix now: the outgoing track stops, the new one is at full volume.
    func finishMix() {
        guard isMixing else { return }
        retireOutgoing()
        fade(to: 1, over: 0.3)
    }

    private func retireOutgoing() {
        retireTask?.cancel()
        retireTask = nil
        guard let deck = outgoing else { return }
        outgoing = nil
        incomingStarted = false
        run("window.__encore && window.__encore.stop()", on: deck)
        // A blank page releases the stream and its Now Playing entry.
        deck.load(URLRequest(url: URL(string: "about:blank")!))
    }

    /// Drops whatever the standby deck was preparing.
    func cancelStandby() {
        guard !standbyId.isEmpty || standbyReady else { return }
        resetStandby()
        standbyView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    private func resetStandby() {
        standbyId = ""
        standbyURL = nil
        standbyReady = false
        standbyFailed = false
    }

    // MARK: Settings sync

    func applyQuality() { forEachDeck { self.run("window.__encore && window.__encore.setQuality('\(self.settings.effectiveQuality.rawValue)')", on: $0) } }
    func applyCinema() { forEachDeck { self.run("window.__encore && window.__encore.setCinema(\(self.settings.cinemaLayout))", on: $0) } }
    func applyAdSettings() {
        forEachDeck {
            self.run("""
            window.__encore && (window.__encore.setAutoSkipAds(\(self.settings.autoSkipAds)),
                                window.__encore.setDismissStillWatching(\(self.settings.dismissStillWatching)))
            """, on: $0)
        }
    }

    private func forEachDeck(_ body: (WKWebView) -> Void) { body(deckA); body(deckB) }

    /// A freshly loaded page only knows the settings from launch; bring it up to date.
    private func syncSettings(_ deck: WKWebView) {
        run("""
        window.__encore && (window.__encore.setKeepPitch(\(settings.keepPitch)),
                            window.__encore.setQuality('\(settings.effectiveQuality.rawValue)'),
                            window.__encore.setCinema(\(settings.cinemaLayout)),
                            window.__encore.setAutoSkipAds(\(settings.autoSkipAds)),
                            window.__encore.setDismissStillWatching(\(settings.dismissStillWatching)))
        """, on: deck)
    }

    /// Reference-counted: each visible visualiser asks for spectrum frames.
    func setVisualizerDemand(_ delta: Int) {
        visualizerDemand = max(0, visualizerDemand + delta)
        syncVisualizer()
    }

    private func syncVisualizer() {
        onVisualizerDemand?(visualizerDemand > 0)
    }

    func refreshVisualizerSource() { syncVisualizer() }

    // MARK: Internals

    private func run(_ js: String, on deck: WKWebView? = nil) {
        (deck ?? webView).evaluateJavaScript(js, completionHandler: nil)
    }

    private func receive(_ body: [String: Any], from deck: WKWebView) {
        guard let type = body["type"] as? String else { return }
        // Media keys reach whichever page macOS thinks is playing.
        if type == "remote", let name = body["command"] as? String {
            if name == "seekTo", let time = body["time"] as? Double {
                handleRemote(.seek(time))
            } else if let command = RemoteCommand(name: name) {
                handleRemote(command)
            }
            return
        }
        guard deck === webView else {
            if deck === standbyView, outgoing !== deck { receiveStandby(type: type, body: body) }
            return
        }
        switch type {
        case "state":
            apply(state: body)
        case "browse":
            if let s = body["url"] as? String, let url = URL(string: s) { onBrowseRequest?(url) }
        case "trackEnded":
            // The page held the track at its end (Encore's queue decides what's next).
            if isMixing { break }
            if standbyReady { beginMix(over: 0.3, startAt: 0) } else { onTrackEnded?() }
        case "ready":
            syncVisualizer()
            syncSettings(deck)
            // Always hand the page Encore's volume: YouTube remembers its own,
            // which may be stale. The page applies it once the player exists.
            run("window.__encore && window.__encore.setUserVolume(\(volume), \(isMuted))", on: deck)
            run("window.__encore && window.__encore.setOwnsQueue(\(nextProvider != nil))", on: deck)
            fadeLevel = 1
        default:
            break
        }
    }

    private func apply(state s: [String: Any]) {
        let newId = s["videoId"] as? String ?? ""
        let changed = newId != videoId
        if changed { videoId = newId }

        let newTitle = (s["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !newTitle.isEmpty, newTitle != "YouTube", !newTitle.hasPrefix("- "), newTitle != title { title = newTitle }
        let q = VideoQuality.label(forYouTubeLevel: s["quality"] as? String ?? "")
        if q != currentQuality { currentQuality = q }
        let err = (s["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if err != playerError { playerError = err }
        let newAuthor = s["author"] as? String ?? ""
        if !newAuthor.isEmpty, newAuthor != author { author = newAuthor }

        let playing = !(s["paused"] as? Bool ?? true)
        if playing != isPlaying { isPlaying = playing }
        let buffering = s["buffering"] as? Bool ?? false
        if buffering != isBuffering { isBuffering = buffering }
        let ad = s["isAd"] as? Bool ?? false
        if ad != isAd { isAd = ad }
        let live = s["isLive"] as? Bool ?? false
        if live != isLive { isLive = live }
        let newRate = (s["rate"] as? NSNumber)?.doubleValue ?? 1
        if newRate != rate { rate = newRate }
        let newDuration = (s["duration"] as? NSNumber)?.doubleValue ?? 0
        if abs(newDuration - duration) > 0.5 { duration = newDuration.isFinite ? newDuration : 0 }
        // Only mirror the volume once the page has Encore's (before that it
        // reports YouTube's remembered value). A change then came from
        // YouTube's own slider or keys, so it becomes the saved volume.
        if s["volumeKnown"] as? Bool == true {
            let newVolume = (s["volume"] as? NSNumber)?.doubleValue ?? volume
            if abs(newVolume - volume) >= 1 { volume = newVolume; settings.lastVolume = newVolume }
            let muted = s["muted"] as? Bool ?? false
            if muted != isMuted { isMuted = muted }
        }
        if isMixing {
            if playing { incomingStarted = true } else if incomingStarted { finishMix() }
        }
        let list = s["playlistId"] as? String ?? ""
        if list != playlistId { playlistId = list }
        if let u = s["url"] as? String, let url = URL(string: u), url != currentURL, PlayerEngine.isPlayable(url) {
            currentURL = url
        }

        let reported = (s["currentTime"] as? NSNumber)?.doubleValue ?? 0
        // Only re-anchor when the interpolated playhead drifted noticeably;
        // this keeps scrubbers silky instead of jittering on every update.
        if changed || !isPlaying || abs(position() - reported) > 0.35 {
            anchorTime = reported
            anchorDate = Date()
        }

        if changed {
            if newId.isEmpty {
                title = ""; author = ""; artwork = nil; palette = .brand
            } else {
                loadArtwork(for: newId)
            }
        }
        persistSession()
        onStateChange?()
    }

    private func persistSession() {
        guard hasMedia, !isAd, Date().timeIntervalSince(lastSaved) > 4 else { return }
        lastSaved = Date()
        if let currentURL {
            var c = URLComponents(url: currentURL, resolvingAgainstBaseURL: false)
            c?.fragment = nil
            let kept = c?.queryItems?.filter { $0.name != "t" }
            c?.queryItems = kept
            settings.lastURL = c?.url?.absoluteString
        }
        settings.lastPosition = position()
    }

    private func loadArtwork(for id: String) {
        artworkTask?.cancel()
        let preferred = artworkURLProvider?(id)
        artworkTask = Task { [weak self] in
            var result: ArtworkResult?
            if let preferred { result = await ArtworkLoader.shared.artwork(from: preferred, key: id) }
            if result == nil { result = await ArtworkLoader.shared.artwork(for: id) }
            guard !Task.isCancelled, let self, self.videoId == id else { return }
            self.artwork = result?.image
            self.palette = result?.palette ?? .brand
            self.onStateChange?()
        }
    }
}

// MARK: - Remote commands

enum RemoteCommand: Equatable, CustomStringConvertible {
    case play, pause, toggle, next, previous, seekForward, seekBackward
    case seek(Double)

    init?(name: String) {
        switch name {
        case "play": self = .play
        case "pause": self = .pause
        case "toggle": self = .toggle
        case "next": self = .next
        case "previous": self = .previous
        case "seekForward": self = .seekForward
        case "seekBackward": self = .seekBackward
        default: return nil
        }
    }

    var description: String {
        switch self {
        case .play: return "play"
        case .pause: return "pause"
        case .toggle: return "toggle"
        case .next: return "next"
        case .previous: return "previous"
        case .seekForward: return "forward"
        case .seekBackward: return "backward"
        case .seek: return "seek"
        }
    }
}

// MARK: - WebKit delegates

extension PlayerEngine: WKNavigationDelegate, WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .allow }
        if navigationAction.targetFrame?.isMainFrame == false || url.scheme == "about" || url.scheme == "blob" {
            return .allow
        }
        if webView !== self.webView {
            // The standby / outgoing deck only ever shows videos, silently.
            return PlayerEngine.isPlayable(url) || url.host?.hasSuffix("google.com") == true ? .allow : .cancel
        }
        if PlayerEngine.isPlayable(url) || url.host?.hasSuffix("google.com") == true {
            return .allow
        }
        if let host = url.host?.lowercased(), host.hasSuffix("youtube.com") {
            // A non-video YouTube page: show it in the browser instead.
            onBrowseRequest?(url)
            return .cancel
        }
        if navigationAction.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
            return .cancel
        }
        return .allow
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if webView === self.webView, let url = navigationAction.request.url { NSWorkspace.shared.open(url) }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ deck: WKWebView) {
        if deck === outgoing { outgoing = nil; return }
        guard deck === webView else { resetStandby(); return }
        // WebKit crashed or was jettisoned: bring the video back where it was,
        // still playing if it was playing.
        guard let currentURL, var c = URLComponents(url: currentURL, resolvingAgainstBaseURL: false) else { return }
        let resume = isPlaying
        let t = Int(position())
        var items = (c.queryItems ?? []).filter { $0.name != "t" }
        if t > 3, !isLive { items.append(URLQueryItem(name: "t", value: "\(t)s")) }
        c.queryItems = items
        c.fragment = nil
        load(c.url ?? currentURL, holdAutoplay: !resume)
    }
}
