import SwiftUI

/// Now Playing in one of its three looks: Glow (artwork and the queue),
/// the Studio DJ view, or the visualisers.
struct NowPlayingScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let style = model.settings.nowPlayingStyle
        ZStack(alignment: .top) {
            switch style {
            case .glow: GlowNowPlaying()
            case .studio: StudioView()
            case .visualiser: NowPlayingView()
            }
            if style != .visualiser || model.player.hasMedia {
                NowPlayingStylePicker()
                    .padding(.top, 12)
                    .frame(maxWidth: .infinity, alignment: style == .visualiser ? .topTrailing : .top)
                    .padding(.trailing, style == .visualiser ? 18 : 0)
                    .padding(.top, style == .visualiser ? 52 : 0)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: style)
    }
}

/// Glow / DJ View / Visualiser.
struct NowPlayingStylePicker: View {
    @Environment(AppModel.self) private var model
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(NowPlayingStyle.allCases) { s in
                let on = model.settings.nowPlayingStyle == s
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { model.settings.nowPlayingStyle = s }
                } label: {
                    Label(s.title, systemImage: s.symbol)
                        .font(Theme.Fonts.title(12))
                        .padding(.horizontal, 11).padding(.vertical, 5)
                        .foregroundStyle(on ? .black : Glow.text2)
                        .background {
                            if on { Capsule().fill(.white).matchedGeometryEffect(id: "npstyle", in: ns) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(.black.opacity(0.3)).overlay(Capsule().strokeBorder(Glow.line)))
    }
}

// MARK: - Glow

struct GlowNowPlaying: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        GeometryReader { geo in
            let panelWidth = min(430, max(330, geo.size.width * 0.34))
            HStack(spacing: 32) {
                VStack(spacing: 0) {
                    Spacer(minLength: 54)
                    let side = min(geo.size.height - 330, geo.size.width - panelWidth - 140, 470)
                    Group {
                        if let art = player.artwork {
                            Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            RemoteImage(url: model.queue.current?.thumbnail, cornerRadius: 20)
                        }
                    }
                    .frame(width: max(200, side), height: max(200, side))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.55), radius: 40, y: 26)
                    .id(player.videoId)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    TrackMeta()
                        .frame(width: max(360, min(560, side + 60)))
                        .padding(.top, 26)
                    ScrubberView()
                        .frame(width: max(360, min(560, side + 60)))
                        .padding(.top, 14)
                    TransportControls(size: .large, showSkips: false)
                        .padding(.top, 10)
                    NowPlayingTools()
                        .frame(width: max(360, min(560, side + 60)))
                        .padding(.top, 12)
                    Spacer(minLength: 20)
                }
                .frame(maxWidth: .infinity)
                NowPlayingPanel()
                    .frame(width: panelWidth)
                    .padding(.vertical, 54)
                    .padding(.bottom, -24)
            }
            .padding(.horizontal, 32)
            .animation(.easeInOut(duration: 0.5), value: player.videoId)
        }
        .overlay {
            if !player.hasMedia { EmptyNowPlaying() }
        }
    }
}

/// Title, artist · album · year, and the like / more buttons.
private struct TrackMeta: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        let item = model.queue.current
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item?.title ?? (player.title.isEmpty ? "Loading\u{2026}" : player.title))
                    .font(Theme.Fonts.display(28)).lineLimit(2)
                HStack(spacing: 6) {
                    if let item, !item.artists.isEmpty {
                        ForEach(Array(item.artists.enumerated()), id: \.offset) { i, a in
                            Button(a.name) {
                                if let id = a.browseId { model.navigate(.page(id: id, params: nil, title: a.name)) }
                            }
                            .buttonStyle(.plain)
                            if i < item.artists.count - 1 { Text(",") }
                        }
                    } else {
                        Text(player.author)
                    }
                    if let album = item?.album {
                        Text("\u{00B7}")
                        Button(album.name) {
                            if let id = album.browseId { model.navigate(.page(id: id, params: nil, title: album.name)) }
                        }
                        .buttonStyle(.plain)
                    }
                    StreamTag()
                }
                .font(Theme.Fonts.title(15))
                .foregroundStyle(Glow.text2)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let item {
                Menu { ItemMenu(item: item) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 16, weight: .bold)).frame(width: 30, height: 30)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .foregroundStyle(Glow.text2)
            }
        }
    }
}

/// Lyrics, queue, visualiser, mini player, AirPlay and volume.
private struct NowPlayingTools: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            IconButton(symbol: "dot.radiowaves.left.and.right", size: 14, help: "Start radio from this song") {
                if let v = model.player.videoId.isEmpty ? nil : model.player.videoId { model.queue.startRadio(from: v) }
            }
            IconButton(symbol: "arrow.up.left.and.arrow.down.right", size: 14, help: "Full-screen visualiser (\u{21E7}\u{2318}F)") { model.toggleImmersive() }
            IconButton(symbol: "pip.enter", size: 14, help: "Mini player") { MiniPlayerController.shared.toggle() }
            IconButton(symbol: "airplayaudio", size: 14, help: "AirPlay") { model.player.showAirPlay() }
            Spacer()
            VolumeControl(width: 120)
        }
    }
}

// MARK: - Side panel

private struct NowPlayingPanel: View {
    enum Tab: String, CaseIterable { case upNext = "Up next", lyrics = "Lyrics", related = "Related" }
    @Environment(AppModel.self) private var model
    @State private var tab: Tab = .upNext

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Button { tab = t } label: {
                        Text(t.rawValue).font(Theme.Fonts.title(13))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .foregroundStyle(tab == t ? .white : Glow.text3)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tab == t ? Glow.panelStrong : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                if tab == .upNext, model.queue.isLoading { ProgressView().controlSize(.small) }
            }
            .padding(12)
            Divider().opacity(0.4)
            switch tab {
            case .upNext: UpNextList()
            case .lyrics: PanelLyrics()
            case .related: RelatedList()
            }
        }
        .glowPanel(cornerRadius: 20)
    }
}

/// How the mix between two tracks will go, as the DJ Mix would plan it.
enum MixPreview {
    @MainActor
    static func label(from a: YTItem?, to b: YTItem, settings: AppSettings) -> (text: String, detail: String, strong: Bool)? {
        switch settings.transition {
        case .off: return nil
        case .crossfade: return ("CROSSFADE", "\(Int(settings.crossfadeSeconds)) s", false)
        case .djMix:
            let bpmA = a?.videoId.flatMap { TempoStore.shared.bpm(for: $0) }
            let bpmB = b.videoId.flatMap { TempoStore.shared.bpm(for: $0) }
            if let x = bpmA, let y = bpmB, settings.matchTempo, TempoStore.matchRate(outgoing: x, incoming: y) != nil {
                let bars = settings.mixBars > 0 ? settings.mixBars : 8
                return ("BLEND \u{00B7} \(bars) BARS", "\(Int(x.rounded())) \u{2192} \(Int(y.rounded())) BPM, tempo-matched", true)
            }
            if b.videoId.flatMap({ TempoStore.shared.beatPhase(for: $0) }) != nil {
                let detail = [bpmA, bpmB].compactMap { $0.map { "\(Int($0.rounded()))" } }.joined(separator: " \u{2192} ")
                return ("DROP", detail.isEmpty ? "on the downbeat" : "\(detail) BPM, on the downbeat", true)
            }
            return ("2-BAR SWAP", bpmB == nil ? "first time Encore plays it" : "on the downbeat", false)
        }
    }
}

private struct UpNextList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let q = model.queue
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if q.items.isEmpty {
                        Text(q.isLoading ? "Loading the queue\u{2026}" : "Play something to see what comes next.")
                            .font(Theme.Fonts.body(13)).foregroundStyle(Glow.text3).padding(20)
                    }
                    ForEach(Array(q.items.enumerated()), id: \.element.id) { i, item in
                        if i >= q.index {
                            QueueRow(item: item, current: i == q.index).id(item.id)
                            if i + 1 < q.items.count, let mix = MixPreview.label(from: item, to: q.items[i + 1], settings: model.settings) {
                                HStack(spacing: 8) {
                                    Rectangle().fill(Glow.line).frame(width: 2, height: 16).padding(.leading, 34)
                                    Text(i == q.index && !model.extras.mixLabel.isEmpty ? model.extras.mixLabel.uppercased() : mix.text)
                                        .font(.system(size: 9.5, weight: .heavy, design: .rounded))
                                        .foregroundStyle(mix.strong ? .white : Glow.text2)
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(mix.strong ? AnyShapeStyle(Theme.signature) : AnyShapeStyle(Glow.panelStrong)))
                                    Text(mix.detail).font(.system(size: 10.5, weight: .bold, design: .rounded)).foregroundStyle(Glow.text3).lineLimit(1)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .onChange(of: q.index) { _, _ in
                if let id = q.current?.id { withAnimation { proxy.scrollTo(id, anchor: .top) } }
            }
        }
    }
}

private struct QueueRow: View {
    let item: YTItem
    let current: Bool
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 11) {
            RemoteImage(url: item.thumbnail, cornerRadius: 7)
                .frame(width: 44, height: 44)
                .overlay { if current { EqualizerGlyph(color: .white).padding(6).background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 7)) } }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(Theme.Fonts.title(13.5)).lineLimit(1)
                Text(item.artistLine).font(Theme.Fonts.body(12)).foregroundStyle(Glow.text3).lineLimit(1)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 3) {
                if let bpm = item.videoId.flatMap({ TempoStore.shared.bpm(for: $0) }) {
                    Text("\(Int(bpm.rounded())) BPM").font(.system(size: 9.5, weight: .heavy, design: .rounded)).foregroundStyle(Glow.text2)
                        .padding(.horizontal, 6).padding(.vertical, 2).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Glow.line))
                }
                Text(item.duration ?? "").font(Theme.Fonts.mono(11.5)).foregroundStyle(Glow.text3)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(current ? Glow.panelStrong : (hovering ? Glow.panel : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if !current { model.queue.jump(to: item) } }
        .contextMenu {
            ItemMenu(item: item)
            if !current { Button("Remove from Queue") { model.queue.remove(item) } }
        }
    }
}

/// Synced lyrics that follow the song (Encore's lyric sources), or YouTube
/// Music's own words when nothing is synced.
private struct PanelLyrics: View {
    @Environment(AppModel.self) private var model
    @State private var plain: String?

    var body: some View {
        let lyrics = model.lyrics
        Group {
            if !lyrics.lines.isEmpty {
                TimelineView(.periodic(from: .now, by: 0.25)) { tl in
                    let now = lyrics.currentIndex(at: lyrics.time(at: tl.date))
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                ForEach(lyrics.lines) { line in
                                    Text(line.text.isEmpty ? "\u{2022} \u{2022} \u{2022}" : line.text)
                                        .font(.system(size: 19, weight: .heavy, design: .rounded))
                                        .foregroundStyle(line.id == now ? .white : .white.opacity(line.id < (now ?? -1) ? 0.4 : 0.28))
                                        .id(line.id)
                                        .onTapGesture { model.player.seek(to: line.start + lyrics.offset + 0.05) }
                                }
                            }
                            .padding(18)
                        }
                        .onChange(of: now) { _, i in if let i { withAnimation(.easeInOut(duration: 0.5)) { proxy.scrollTo(i, anchor: .center) } } }
                    }
                }
            } else if let plain {
                ScrollView {
                    Text(plain).font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(Glow.text2)
                        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 8) {
                    if case .searching = lyrics.state { ProgressView().controlSize(.small) }
                    Text(lyricsMessage).font(Theme.Fonts.body(13)).foregroundStyle(Glow.text3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: model.player.videoId) {
            plain = nil
            model.refreshLyrics()
            if let id = model.queue.lyricsBrowseId, let page = await YTMusic.shared.page(id) { plain = page.description }
        }
        .onChange(of: model.player.title) { model.refreshLyrics() }
        .onChange(of: model.queue.lyricsBrowseId) { _, id in
            guard let id, plain == nil else { return }
            Task { if let page = await YTMusic.shared.page(id) { plain = page.description } }
        }
    }

    private var lyricsMessage: String {
        switch model.lyrics.state {
        case .searching, .idle: return "Finding lyrics\u{2026}"
        case .instrumental: return "Instrumental"
        default: return "No lyrics for this one."
        }
    }
}

private struct RelatedList: View {
    @Environment(AppModel.self) private var model
    @State private var page: YTPage?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let page {
                    ForEach(page.shelves) { shelf in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(shelf.title).font(Theme.Fonts.title(14))
                            if shelf.style == .list {
                                ForEach(shelf.items.prefix(8)) { SongRow(item: $0, list: [], compact: true) }
                            } else {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(alignment: .top, spacing: 12) { ForEach(shelf.items) { ItemCard(item: $0, width: 120) } }
                                }
                            }
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(30)
                }
            }
            .padding(14)
        }
        .task(id: model.queue.relatedBrowseId) {
            page = nil
            if let id = model.queue.relatedBrowseId { page = await YTMusic.shared.page(id) }
        }
    }
}
