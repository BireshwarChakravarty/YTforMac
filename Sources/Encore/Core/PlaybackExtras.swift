import AppKit
import CryptoKit
import Foundation
import Observation
import UserNotifications

/// The features around playback: SponsorBlock, chapters, the sleep timer,
/// resuming long videos where you left off, and track-change notifications.
/// Ticks four times a second while something plays.
@MainActor
@Observable
final class PlaybackExtras {
    // MARK: Chapters

    struct Chapter: Identifiable, Equatable {
        let start: Double
        let title: String
        var id: Double { start }
    }
    private(set) var chapters: [Chapter] = []

    /// The chapter the playhead is in.
    func currentChapter(at time: Double) -> Chapter? { chapters.last { $0.start <= time + 0.25 } }

    // MARK: Sleep timer

    enum SleepMode: Equatable {
        case off
        case at(Date)
        case endOfVideo
    }
    private(set) var sleep: SleepMode = .off
    /// Seconds left on a timed sleep (nil when off or at end of video).
    func sleepRemaining(now: Date = Date()) -> Double? {
        if case .at(let date) = sleep { return max(0, date.timeIntervalSince(now)) }
        return nil
    }

    // MARK: SponsorBlock

    struct Segment: Equatable {
        let start: Double
        let end: Double
        let category: String
    }
    private(set) var segments: [Segment] = []

    static let sponsorCategories: [(id: String, title: String)] = [
        ("sponsor", "Sponsors"), ("selfpromo", "Self-promotion"), ("interaction", "Like / subscribe reminders"),
        ("music_offtopic", "Non-music parts of music videos"), ("intro", "Intros"), ("outro", "Outros and end cards"),
        ("preview", "Previews and recaps"),
    ]

    // MARK: A-B repeat

    /// A stretch of the playing track, played over and over (B unset: only A chosen so far).
    private(set) var loop: (a: Double, b: Double?)?

    func setLoopStart() {
        let t = player.position()
        if let b = loop?.b, b > t + 0.5 { loop = (t, b) } else { loop = (t, nil) }
        toast?("Loop start set at \(Self.clock(t))", "repeat", nil, nil)
    }

    func setLoopEnd() {
        let t = player.position()
        guard let a = loop?.a, t > a + 0.5 else {
            toast?("Set the loop start first", "repeat", nil, nil)
            return
        }
        loop = (a, t)
        toast?("Looping \(Self.clock(a))–\(Self.clock(t))", "repeat", "Stop", { [weak self] in self?.clearLoop() })
    }

    func clearLoop() { loop = nil }

    // MARK: Plumbing

    private let player: PlayerEngine
    private let settings: AppSettings
    @ObservationIgnored var toast: ((String, String, String?, (() -> Void)?) -> Void)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var currentId = ""
    @ObservationIgnored private var skipped = Set<Double>()
    @ObservationIgnored private var fading = false
    @ObservationIgnored private var lastNotifiedId = ""
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    // Transitions: the next track is prepared on the player's standby deck
    // shortly before the end, then mixed in. Without a standby (an ad, an
    // error) the end fades out and the next video fades in on the same deck.
    @ObservationIgnored private var preparedFor = ""
    @ObservationIgnored private var hasNext: Bool?
    @ObservationIgnored private var nextId = ""
    @ObservationIgnored private var nextIntroEnd: Double = 0
    @ObservationIgnored private var fallbackFading = false
    @ObservationIgnored private var lastFadeLength: Double = 6
    @ObservationIgnored private var pausedInFadeSince: Date?
    /// Where the music ends: SponsorBlock's non-music outro, or where the
    /// track audibly winds down; else the end.
    @ObservationIgnored private var musicEnd: Double?
    @ObservationIgnored private var skipResumeFor = ""
    @ObservationIgnored private var outroSkippedFor = ""
    @ObservationIgnored private var mixScheduled = false
    @ObservationIgnored private var quietSince: Date?
    @ObservationIgnored private let beats: BeatTracker
    @ObservationIgnored private var estimate: BeatTracker.Estimate?
    @ObservationIgnored private var estimateAt = Date.distantPast
    @ObservationIgnored private var lastPeek = Date.distantPast
    @ObservationIgnored private var upNextTask: Task<Void, Never>?
    @ObservationIgnored private var silentSince: Date?
    /// The next track from Encore's queue (title and artist are known; no lookup needed).
    @ObservationIgnored var nextItemProvider: (@MainActor () -> YTItem?)?

    // MARK: Up next and the mix plan (for the UI)

    struct UpNext: Equatable {
        let id: String
        var title: String
        var author: String
        var image: NSImage?
    }
    /// The track that comes next (the playlist's next item or YouTube's autoplay pick).
    private(set) var upNext: UpNext?
    /// Where in this track the mix begins (for the scrubber), when one is planned.
    private(set) var mixStart: Double?
    /// How the next track will come in: "DJ Mix · 16 bars", "Crossfade · 6 s".
    private(set) var mixLabel = ""
    /// This track's tempo, once known.
    private(set) var bpm: Double?

    init(player: PlayerEngine, settings: AppSettings, beats: BeatTracker) {
        self.player = player
        self.settings = settings
        self.beats = beats
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Called on every player state change.
    func update() {
        guard player.videoId != currentId else { return }
        let previous = currentId
        currentId = player.videoId
        chapters = []
        segments = []
        skipped = []
        loop = nil
        silentSince = nil
        loadTask?.cancel()
        guard !currentId.isEmpty else { return }
        if case .endOfVideo = sleep, !previous.isEmpty {
            // The video we were waiting for ended and the next one started.
            player.pause()
            sleep = .off
            toast?("Sleep timer: paused", "moon.zzz.fill", nil, nil)
        }
        let mixedIn = player.takeMixedIn(currentId)
        if mixedIn {
            // Arrived through a mix: the deck is already rising on its own curve.
        } else if fallbackFading, settings.transition != .off {
            // The last track faded out on this deck: fade this one in.
            player.fade(to: 1, over: lastFadeLength)
        } else if player.fadeLevel != 1 {
            player.fade(to: 1, over: 0.3)
        }
        if !mixedIn { player.cancelStandby() }   // it was preparing for a track that's gone
        fallbackFading = false
        pausedInFadeSince = nil
        preparedFor = ""
        hasNext = nil
        nextId = ""
        nextIntroEnd = 0
        musicEnd = nil
        mixScheduled = false
        quietSince = nil
        estimate = nil
        beats.reset()
        upNextTask?.cancel()
        if upNext != nil { upNext = nil }
        if mixStart != nil { mixStart = nil }
        lastPeek = Date().addingTimeInterval(-4)   // look up the next track in ~2 s
        bpm = TempoStore.shared.bpm(for: currentId)
        let id = currentId
        if mixedIn { skipResumeFor = id }
        loadTask = Task { [weak self] in
            await self?.loadDetails(for: id)
        }
        notifyTrackChange()
    }

    private func tick() {
        guard player.hasMedia else { return }
        let t = player.position()
        // SponsorBlock: jump over a segment once per visit
        if settings.sponsorBlock, player.isPlaying, !player.isAd {
            for s in segments where t >= s.start && t < s.end - 0.6 && !skipped.contains(s.start) {
                skipped.insert(s.start)
                player.seek(to: s.end)
                let back = s.start
                let undo: () -> Void = { [weak self] in self?.player.seek(to: back + 0.1) }
                toast?("Skipped \(Self.label(for: s.category))", "forward.fill", "Undo", undo)
                break
            }
        }
        // Resume: remember where we are in long videos
        if settings.resumeLongVideos, player.duration > 600, !player.isLive, !player.isAd {
            ResumeStore.shared.record(id: player.videoId, position: t, duration: player.duration)
        }
        // A-B repeat
        if let l = loop, let b = l.b, player.isPlaying, t >= b {
            player.seek(to: l.a)
        }
        skipEndSilence(t)
        mixTick(t)
        // Sleep timer
        switch sleep {
        case .off:
            break
        case .at(let date):
            let left = date.timeIntervalSinceNow
            if left <= 8, !fading, player.isPlaying { fadeOutAndPause(over: max(1, left)) }
        case .endOfVideo:
            if player.duration > 0, !player.isLive, player.duration - t <= 6, !fading, player.isPlaying {
                fadeOutAndPause(over: max(1, player.duration - t - 0.4))
            }
        }
    }

    /// Skip silence at the end: a track whose music is over but whose video
    /// runs on in silence moves on to the next one.
    private func skipEndSilence(_ t: Double) {
        guard settings.skipEndSilence, player.isPlaying, !player.isAd, !player.isLive, !player.isMixing, loop == nil,
              player.duration > 60, player.duration - t < 30, player.duration - t > 1.5,
              let level = beats.relativeLevel, level < 0.04 else {
            silentSince = nil
            return
        }
        if silentSince == nil { silentSince = Date() }
        if let s = silentSince, Date().timeIntervalSince(s) > 2.5 {
            silentSince = nil
            player.next()
        }
    }

    // MARK: Transitions

    /// The next track's tempo, when Encore has heard it before.
    private var nextBPM: Double? {
        let id = nextId.isEmpty ? (upNext?.id ?? "") : nextId
        return id.isEmpty ? nil : TempoStore.shared.bpm(for: id)
    }

    /// The rate that matches the next track to this one (1 = already the same
    /// tempo), or nil when tempos are unknown, too different, or matching is off.
    private var tempoMatch: Double? {
        guard settings.matchTempo, let a = bpm, let b = nextBPM else { return nil }
        return TempoStore.matchRate(outgoing: a, incoming: b)
    }

    /// How the next track comes in.
    enum MixStyle: Equatable {
        /// Crossfade mode: a fixed-length equal-power overlap.
        case crossfade
        /// Tempos match: a long blend on the bar, swapped halfway.
        case blend
        /// Tempos differ or aren't known: the new track drops in on the downbeat.
        case drop
        /// No beat to follow (no audio access yet): a short swap.
        case quick
    }

    /// The mix: its length in seconds, how it sounds, and its label.
    private func mixPlan() -> (seconds: Double, style: MixStyle, label: String)? {
        switch settings.transition {
        case .off:
            return nil
        case .crossfade:
            let s = settings.crossfadeSeconds
            return (s, .crossfade, "Crossfade · \(Int(s)) s")
        case .djMix:
            guard let bpm, bpm > 0 else { return (4, .quick, "DJ Mix") }
            let bar = 4 * 60 / bpm
            if tempoMatch != nil {
                let bars = settings.mixBars > 0 ? settings.mixBars : 8
                return (min(40, Double(bars) * bar), .blend, "DJ Mix · \(bars) bars")
            }
            // A drop needs to know where the next track's downbeat is (it has
            // played before); otherwise a short swap starting on this one's downbeat.
            let next = nextId.isEmpty ? (upNext?.id ?? "") : nextId
            if TempoStore.shared.beatPhase(for: next) != nil { return (bar, .drop, "DJ Mix · drop") }
            return (min(8, 2 * bar), .quick, "DJ Mix · 2 bars")
        }
    }

    private func mixTick(_ t: Double) {
        // Paused in the middle of a fade: bring the volume back, it re-arms on play.
        if fallbackFading, !player.isPlaying {
            if pausedInFadeSince == nil { pausedInFadeSince = Date() }
            if let p = pausedInFadeSince, Date().timeIntervalSince(p) > 1 {
                fallbackFading = false
                player.fade(to: 1, over: 0.3)
            }
            return
        }
        pausedInFadeSince = nil

        // Tempo: measured about once a second; confident readings are
        // remembered so a later mix into this track can match it.
        if Date().timeIntervalSince(estimateAt) > 1 {
            estimateAt = Date()
            estimate = player.isPlaying && !player.isAd ? beats.estimate() : nil
            // Not while time-stretched after a mix: the reading would be off by the rate.
            if let e = estimate, e.confidence > 0.5, !player.isMixing, abs(player.rate - 1) < 0.001,
               t > 20, player.duration - t > 30 {
                let beatAt = player.position(at: Date(timeIntervalSinceReferenceDate: e.nextDownbeat ?? e.nextBeat))
                TempoStore.shared.observe(id: currentId, bpm: e.bpm, beatAt: beatAt)
            }
            // The tempo is locked once known, so the plan (and the scrubber's
            // mix mark) doesn't wander with every new reading.
            if let stored = TempoStore.shared.bpm(for: currentId) {
                if bpm.map({ abs($0 - stored) > 0.5 }) ?? true { bpm = stored }
            } else if bpm == nil, let e = estimate, e.confidence > 0.5, !player.isMixing, t > 10 {
                bpm = e.bpm
            }
        }

        // Up next: what YouTube will play after this (refreshed every few seconds).
        if player.isPlaying, !player.isAd, !player.isMixing, Date().timeIntervalSince(lastPeek) > 6 {
            lastPeek = Date()
            let id = currentId
            player.peekNext { [weak self] next in
                guard let self, id == self.currentId else { return }
                self.setUpNext(next)
            }
        }

        var sleepingAtEnd = false
        if case .endOfVideo = sleep { sleepingAtEnd = true }
        let plan = mixPlan()
        let label = plan?.label ?? ""
        let bar = bpm.map { 4 * 60 / $0 } ?? 0
        if label != mixLabel { mixLabel = label }
        guard let plan, !fading, !sleepingAtEnd, !player.isLive, !player.isAd, !player.isMixing,
              player.duration > plan.seconds * 3 + 10 else {
            if sleepingAtEnd { player.cancelStandby() }
            if mixStart != nil, !player.isMixing { mixStart = nil }
            return
        }
        let length = plan.seconds

        // DJ Mix: a track that audibly winds down before its end (a long
        // fade, a quiet outro) is mixed out of there.
        if settings.transition == .djMix, musicEnd == nil || musicEnd == player.duration {
            let left = player.duration - t
            if player.isPlaying, left < 50, left > length + 2, t > player.duration * 0.6,
               let level = beats.relativeLevel, level < 0.22 {
                if quietSince == nil { quietSince = Date() }
                if let q = quietSince, Date().timeIntervalSince(q) > 4 { musicEnd = t + length }
            } else {
                quietSince = nil
            }
        }

        let end = min(player.duration, musicEnd ?? player.duration)
        let left = end - t
        let start = upNext != nil || hasNext == true ? max(0, end - length) : nil
        if start.map({ s in mixStart.map { abs($0 - s) > 0.5 } ?? true }) ?? (mixStart != nil) { mixStart = start }

        // ~25 s before the mix: load the next track silently on the standby deck.
        if player.isPlaying, left <= length + 25, left > 0.5, preparedFor != currentId {
            preparedFor = currentId
            let id = currentId
            player.prepareNext { [weak self] next in
                guard let self, id == self.currentId else { return }
                self.hasNext = next != nil
                self.nextId = next ?? ""
                guard let next, self.settings.sponsorBlock else { return }
                // Start the next track where its music starts.
                Task { [weak self] in
                    let segs = await Self.fetchSegments(id: next, categories: ["music_offtopic", "intro"])
                    guard let self, id == self.currentId else { return }
                    if let s = segs.first(where: { $0.start < 1.5 && $0.end < 90 }) { self.nextIntroEnd = s.end }
                }
            }
        }

        // Blends and drops wait for the next downbeat, so they arm a bar early
        // and still finish by the end of the music.
        let lead = plan.style == .crossfade ? 0 : bar
        if left <= length + lead + 0.05, left > 0.3, player.isPlaying, !fallbackFading, !mixScheduled {
            if player.standbyReady {
                startMix(end: end, length: length, style: plan.style)
            } else if hasNext == true && (player.standbyFailed || left < length * 0.6) {
                // No standby to mix in: fade out here, the next fades in.
                fallbackFading = true
                lastFadeLength = min(length, 10)
                player.fade(to: 0, over: left)
            }
        } else if fallbackFading, left > length + 1 {
            fallbackFading = false              // seeked back out of the fade
            player.fade(to: 1, over: 0.4)
        } else if fallbackFading, left <= 0.3, end < player.duration - 2, outroSkippedFor != currentId {
            // Faded out where the music stops: skip the silent outro.
            outroSkippedFor = currentId
            player.next()
        }
    }

    /// Crossfade and quick swaps start now. Blends and drops start on the next
    /// downbeat (or beat, when the bar isn't clear), with the incoming track
    /// starting on one of its own downbeats and, for blends, time-stretched to
    /// this track's tempo.
    private func startMix(end: Double, length: Double, style: MixStyle) {
        var intro = nextIntroEnd
        let id = nextId.isEmpty ? (upNext?.id ?? "") : nextId
        if style == .blend || style == .drop, let b = TempoStore.shared.bpm(for: id),
           let phase = TempoStore.shared.beatPhase(for: id) {
            let barB = 4 * 60 / b
            intro = phase + max(0, ((intro - phase) / barB).rounded(.up)) * barB
        }
        let curves: PlayerEngine.MixCurves? = {
            switch style {
            case .crossfade: return nil
            case .blend, .quick: return .swap
            case .drop: return .drop
            }
        }()
        guard style != .crossfade, let e = estimate,
              Date().timeIntervalSince(estimateAt) < 1.5 else {
            player.beginMix(over: max(1.5, min(length, end - player.position())), startAt: intro, curves: curves)
            return
        }
        let rate = style == .blend ? tempoMatch.flatMap { $0 == 1 ? nil : $0 } : nil
        // The incoming deck takes a moment to make sound; start it a little early.
        let latency = 0.12
        var target = e.nextDownbeat ?? e.nextBeat
        let step = e.nextDownbeat == nil ? e.period : 4 * e.period
        while target - CFAbsoluteTimeGetCurrent() - latency < 0.03 { target += step }
        let delay = target - CFAbsoluteTimeGetCurrent() - latency
        mixScheduled = true
        let current = currentId
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, current == self.currentId, self.player.isPlaying, self.player.standbyReady,
                      !self.player.isMixing else { self?.mixScheduled = false; return }
                let room = self.player.duration - self.player.position() - 0.2
                self.player.beginMix(over: max(1, min(length, room)), startAt: intro, rate: rate, curves: curves)
            }
        }
    }

    private func setUpNext(_ id: String?) {
        guard let id, !id.isEmpty else {
            if upNext != nil { upNext = nil }
            return
        }
        guard upNext?.id != id else { return }
        if let item = nextItemProvider?(), item.videoId == id {
            upNext = UpNext(id: id, title: item.title, author: item.artistLine, image: nil)
            upNextTask?.cancel()
            upNextTask = Task { [weak self] in
                let art: ArtworkResult?
                if let url = item.thumbnail { art = await ArtworkLoader.shared.artwork(from: url, key: id) } else { art = await ArtworkLoader.shared.artwork(for: id) }
                guard let self, !Task.isCancelled, self.upNext?.id == id else { return }
                self.upNext?.image = art?.image
            }
            return
        }
        upNext = UpNext(id: id, title: "", author: "", image: nil)
        upNextTask?.cancel()
        upNextTask = Task { [weak self] in
            async let art = ArtworkLoader.shared.artwork(for: id)
            let meta = await Self.oEmbed(id: id)
            let image = (await art)?.image
            guard let self, !Task.isCancelled, self.upNext?.id == id else { return }
            self.upNext = UpNext(id: id, title: meta?.title ?? "", author: meta?.author ?? "", image: image)
        }
    }

    /// A video's title and channel from YouTube's public oEmbed endpoint.
    private static func oEmbed(id: String) async -> (title: String, author: String)? {
        var c = URLComponents(string: "https://www.youtube.com/oembed")!
        c.queryItems = [URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(id)"),
                        URLQueryItem(name: "format", value: "json")]
        guard let url = c.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (json["title"] as? String ?? "", json["author_name"] as? String ?? "")
    }

    // MARK: Sleep timer

    func setSleep(minutes: Int?) {
        if let minutes { sleep = .at(Date().addingTimeInterval(Double(minutes) * 60)) } else { sleep = .off }
        if let minutes { toast?("Sleep in \(minutes) minutes", "moon.zzz.fill", nil, nil) }
    }

    func setSleepAtEndOfVideo() {
        sleep = .endOfVideo
        toast?("Sleep at the end of this video", "moon.zzz.fill", nil, nil)
    }

    private func fadeOutAndPause(over seconds: Double) {
        fading = true
        player.cancelStandby()
        player.finishMix()
        player.fade(to: 0, over: seconds)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self else { return }
            if self.sleep != .off {
                self.player.pause()
                self.sleep = .off
                self.toast?("Sleep timer: paused", "moon.zzz.fill", nil, nil)
            }
            try? await Task.sleep(for: .seconds(0.8))
            self.player.fade(to: 1, over: 0.3)
            self.fading = false
        }
    }

    // MARK: Chapters, SponsorBlock and resume, per video

    private func loadDetails(for id: String) async {
        // Chapters come from the description's timestamps (YouTube's own rule:
        // at least three, the first at 0:00, in order).
        for attempt in 0..<6 {
            if Task.isCancelled || id != currentId { return }
            if let text = await player.videoDescription(), !text.isEmpty {
                let parsed = Self.parseChapters(text)
                if id == currentId { chapters = parsed }
                break
            }
            try? await Task.sleep(for: .seconds(attempt < 2 ? 1 : 2))
        }
        if settings.sponsorBlock {
            let chosen = settings.sponsorCategories
            let all = Array(Set(chosen + ["music_offtopic", "outro"]))
            let found = await Self.fetchSegments(id: id, categories: all)
            guard id == currentId else { return }
            segments = found.filter { chosen.contains($0.category) }
            // A non-music stretch running to the end: the mix lands where the music stops.
            let d = player.duration
            if d > 0, let outro = found.first(where: { ["music_offtopic", "outro"].contains($0.category) && $0.end >= d - 3 && $0.start > d * 0.5 }) {
                musicEnd = outro.start
            }
        }
        if settings.resumeLongVideos, skipResumeFor != id, let saved = ResumeStore.shared.position(for: id) {
            // Wait for the player to report the new video's duration, then jump.
            for _ in 0..<20 {
                if id != currentId { return }
                if player.duration > 600, !player.isAd, player.position() < 15 { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard id == currentId, !player.isAd, player.position() < 15 else { return }
            player.seek(to: saved)
            let startOver: () -> Void = { [weak self] in
                self?.player.seek(to: 0)
                ResumeStore.shared.forget(id: id)
            }
            toast?("Resumed at \(Self.clock(saved))", "clock.arrow.circlepath", "Start Over", startOver)
        }
    }

    func seek(to chapter: Chapter) { player.seek(to: chapter.start + 0.05) }

    func nextChapter() {
        let t = player.position()
        if let c = chapters.first(where: { $0.start > t + 1 }) { seek(to: c) }
    }

    func previousChapter() {
        let t = player.position()
        guard let i = chapters.lastIndex(where: { $0.start <= t + 0.25 }) else { return }
        // Within the first few seconds of a chapter, go to the one before it.
        let target = t - chapters[i].start < 3 && i > 0 ? chapters[i - 1] : chapters[i]
        seek(to: target)
    }

    static func parseChapters(_ text: String) -> [Chapter] {
        var out: [Chapter] = []
        let pattern = try! NSRegularExpression(pattern: #"(?:^|\s|\()((?:\d{1,2}:)?\d{1,2}:\d{2})(?=\s|\)|$|[\s\-–—|:])"#)
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let ns = line as NSString
            guard let m = pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            let stamp = ns.substring(with: m.range(at: 1))
            let parts = stamp.split(separator: ":").compactMap { Double($0) }
            let seconds = parts.reduce(0) { $0 * 60 + $1 }
            var title = ns.replacingCharacters(in: m.range(at: 1), with: "")
            let seps = CharacterSet(charactersIn: " -–—|:•·()[]\t")
            title = title.replacingOccurrences(of: #"^\s*\d{1,3}[.)]\s*"#, with: "", options: .regularExpression)
            title = title.trimmingCharacters(in: seps)
            title = title.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            if title.isEmpty { title = "Chapter \(out.count + 1)" }
            if let last = out.last, seconds <= last.start { continue }
            out.append(Chapter(start: seconds, title: title))
        }
        guard out.count >= 3, out.first?.start == 0 else { return [] }
        return out
    }

    // SponsorBlock's privacy-preserving lookup: only the first four characters
    // of the video ID's SHA-256 leave the Mac.
    static func fetchSegments(id: String, categories: [String]) async -> [Segment] {
        guard !categories.isEmpty else { return [] }
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let prefix = String(hash.prefix(4))
        var c = URLComponents(string: "https://sponsor.ajay.app/api/skipSegments/\(prefix)")!
        let cats = "[" + categories.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        c.queryItems = [URLQueryItem(name: "categories", value: cats), URLQueryItem(name: "actionTypes", value: "[\"skip\"]")]
        guard let url = c.url else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("Encore (macOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        let match = list.first { ($0["videoID"] as? String) == id }
        let raw = match?["segments"] as? [[String: Any]] ?? []
        return raw.compactMap { s in
            guard let seg = s["segment"] as? [Double], seg.count == 2, seg[1] - seg[0] > 1 else { return nil }
            return Segment(start: seg[0], end: seg[1], category: s["category"] as? String ?? "sponsor")
        }.sorted { $0.start < $1.start }
    }

    private static func label(for category: String) -> String {
        switch category {
        case "sponsor": return "sponsor"
        case "selfpromo": return "self-promotion"
        case "interaction": return "reminder"
        case "music_offtopic": return "non-music part"
        case "intro": return "intro"
        case "outro": return "outro"
        case "preview": return "preview"
        default: return "segment"
        }
    }

    static func clock(_ t: Double) -> String {
        let s = Int(t.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Notifications

    private func notifyTrackChange() {
        guard settings.notifyTrackChanges, !NSApp.isActive, !player.isAd else { return }
        let id = currentId
        Task { [weak self] in
            // Give the title and artwork a moment to arrive.
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, id == self.currentId, id != self.lastNotifiedId, !self.player.title.isEmpty else { return }
            self.lastNotifiedId = id
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert])) ?? false
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = self.player.title
            content.body = self.player.author
            if let image = self.player.artwork, let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("encore-\(id).png")
                if (try? png.write(to: url)) != nil, let a = try? UNNotificationAttachment(identifier: id, url: url) {
                    content.attachments = [a]
                }
            }
            try? await center.add(UNNotificationRequest(identifier: "track", content: content, trigger: nil))
        }
    }
}

/// Where you left off in long videos (over ten minutes), for the last 300.
@MainActor
final class ResumeStore {
    static let shared = ResumeStore()
    private var positions: [String: [Double]]   // id: [position, timestamp]
    private var dirty = false
    private var lastWrite = Date.distantPast

    private init() {
        positions = UserDefaults.standard.dictionary(forKey: "resumePositions") as? [String: [Double]] ?? [:]
    }

    func record(id: String, position: Double, duration: Double) {
        guard !id.isEmpty else { return }
        if position < 30 || duration - position < 45 {
            if positions.removeValue(forKey: id) != nil { dirty = true }
        } else {
            positions[id] = [position, Date().timeIntervalSince1970]
            dirty = true
        }
        if dirty, Date().timeIntervalSince(lastWrite) > 5 { flush() }
    }

    func position(for id: String) -> Double? { positions[id]?.first }

    func forget(id: String) {
        positions.removeValue(forKey: id)
        flush()
    }

    private func flush() {
        if positions.count > 300 {
            let keep = positions.sorted { ($0.value.last ?? 0) > ($1.value.last ?? 0) }.prefix(300)
            positions = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(positions, forKey: "resumePositions")
        dirty = false
        lastWrite = Date()
    }
}
