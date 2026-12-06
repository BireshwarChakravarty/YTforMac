import AppKit
import SwiftUI

// MARK: - Images

/// Downloads and keeps artwork in memory, so lists scroll without flicker.
@MainActor
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, NSImage>()
    private var inFlight: [URL: Task<NSImage?, Never>] = [:]

    init() { cache.countLimit = 600 }

    func image(_ url: URL) async -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        if let task = inFlight[url] { return await task.value }
        let task = Task<NSImage?, Never> {
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
            return NSImage(data: data)
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }

    func cached(_ url: URL?) -> NSImage? { url.flatMap { cache.object(forKey: $0 as NSURL) } }
}

/// Artwork from a URL, filled into its frame, with a soft placeholder.
struct RemoteImage: View {
    let url: URL?
    var cornerRadius: CGFloat = 8
    var circle = false
    @State private var image: NSImage?

    var body: some View {
        // The frame decides the size; the picture fills it and is cropped to it
        // (a wide video thumbnail in a square slot shows its middle).
        Rectangle().fill(.white.opacity(0.07))
            .overlay {
                if let image = image ?? ImageCache.shared.cached(url) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(.opacity)
                } else {
                    Image(systemName: "music.note").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.3))
                }
            }
            .clipped()
            .clipShape(circle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
        .task(id: url) {
            guard let url else { return }
            let loaded = await ImageCache.shared.image(url)
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}

// MARK: - Glow

/// The Glow look: the whole window takes its colour from the playing song's
/// artwork, blurred far behind everything, with glass panels on top.
struct GlowBackground: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        ZStack {
            Color(red: 0.06, green: 0.05, blue: 0.07)
            if let art = player.artwork {
                Image(nsImage: art)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(1.6)
                    .blur(radius: 110)
                    .saturation(1.5)
                    .opacity(0.75)
                    .id(player.videoId)
                    .transition(.opacity)
            } else {
                RadialGradient(colors: [Glow.accent(player.palette).opacity(0.35), .clear], center: .topLeading, startRadius: 0, endRadius: 900)
            }
            LinearGradient(colors: [.black.opacity(0.32), .black.opacity(0.68)], startPoint: .top, endPoint: .bottom)
        }
        .clipped()
        .animation(.easeInOut(duration: 1.0), value: player.videoId)
        .ignoresSafeArea()
    }
}

enum Glow {
    /// The accent for the current artwork: its primary colour, kept bright enough to read.
    static func accent(_ palette: ArtworkPalette) -> Color { palette.primary }
    static let panel = Color.white.opacity(0.08)
    static let panelStrong = Color.white.opacity(0.13)
    static let line = Color.white.opacity(0.11)
    static let text2 = Color.white.opacity(0.72)
    static let text3 = Color.white.opacity(0.46)
}

extension View {
    /// A frosted Glow panel.
    func glowPanel(cornerRadius: CGFloat = 18) -> some View {
        background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.55))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Glow.panel))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Glow.line))
        )
    }
}

// MARK: - Rows and cards

/// A song in a list: artwork, title, artists, album and length. Click plays it
/// (and the list after it); the menu offers Play Next, Add to Queue, Radio.
struct SongRow: View {
    let item: YTItem
    var list: [YTItem] = []
    var playlistId: String?
    var index: Int?
    var showArt = true
    /// In a multi-column grid: no album column, so the title gets the room.
    var compact = false
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        let playing = model.player.videoId == item.videoId && item.videoId != nil
        HStack(spacing: 12) {
            if let index {
                ZStack {
                    if playing { EqualizerGlyph(color: Glow.accent(model.player.palette)) }
                    else if hovering { Image(systemName: "play.fill").font(.system(size: 11)) }
                    else { Text("\(index)").font(Theme.Fonts.mono(12)).foregroundStyle(Glow.text3) }
                }
                .frame(width: 22)
            }
            if showArt {
                RemoteImage(url: item.thumbnail, cornerRadius: 6)
                    .frame(width: item.wide && !compact ? 64 : 42, height: 42)
                    .overlay {
                        if index == nil, playing { EqualizerGlyph(color: .white).padding(4).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6)) }
                    }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(Theme.Fonts.title(13.5)).lineLimit(1)
                    .foregroundStyle(playing ? Glow.accent(model.player.palette) : .white)
                Text(subtitle).font(Theme.Fonts.body(12)).foregroundStyle(Glow.text3).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let album = item.album, !list.isEmpty, !compact {
                Text(album.name).font(Theme.Fonts.body(12)).foregroundStyle(Glow.text3).lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)
            }
            if let bpm = item.videoId.flatMap({ TempoStore.shared.bpm(for: $0) }) {
                Text("\(Int(bpm.rounded())) BPM").font(.system(size: 9.5, weight: .heavy, design: .rounded))
                    .foregroundStyle(Glow.text2)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Glow.line))
            }
            Text(item.duration ?? "").font(Theme.Fonts.mono(12)).foregroundStyle(Glow.text3).frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hovering ? Glow.panel : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 1) { model.play(item, in: list, playlistId: playlistId) }
        .contextMenu { ItemMenu(item: item) }
    }

    private var subtitle: String {
        if item.kind == .artist || item.kind == .album || item.kind == .playlist { return item.subtitle }
        return item.artistLine.isEmpty ? item.subtitle : item.artistLine
    }
}

/// An album, playlist, mix, artist or video as a card.
struct ItemCard: View {
    let item: YTItem
    var width: CGFloat = 176
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        let height = item.wide ? width * 9 / 16 : width
        VStack(alignment: .leading, spacing: 7) {
            RemoteImage(url: item.thumbnail, cornerRadius: item.kind == .artist ? width / 2 : 14, circle: item.kind == .artist)
                .frame(width: width, height: height)
                .shadow(color: .black.opacity(hovering ? 0.5 : 0.3), radius: hovering ? 18 : 10, y: 8)
                .overlay(alignment: .bottomTrailing) {
                    if hovering, item.kind != .artist {
                        Button { model.play(item) } label: {
                            Image(systemName: "play.fill").font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
                                .frame(width: 38, height: 38).background(Circle().fill(.white))
                                .shadow(color: .black.opacity(0.4), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(10)
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .scaleEffect(hovering ? 1.02 : 1)
            Text(item.title).font(Theme.Fonts.title(13.5)).lineLimit(2)
                .multilineTextAlignment(item.kind == .artist ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: item.kind == .artist ? .center : .leading)
            if !item.subtitle.isEmpty {
                Text(item.subtitle).font(Theme.Fonts.body(12)).foregroundStyle(Glow.text3).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: item.kind == .artist ? .center : .leading)
            }
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { hovering = h } }
        .onTapGesture {
            if item.browseId != nil { model.open(item) } else { model.play(item) }
        }
        .contextMenu { ItemMenu(item: item) }
    }
}

/// The right-click menu for any item.
struct ItemMenu: View {
    let item: YTItem
    @Environment(AppModel.self) private var model

    var body: some View {
        if item.videoId != nil {
            Button("Play") { model.play(item) }
            Button("Play Next") { model.queue.playNext(item); model.showToast("Playing next: \(item.title)", symbol: "text.line.first.and.arrowtriangle.forward") }
            Button("Add to Queue") { model.queue.addToQueue(item); model.showToast("Added to the queue", symbol: "text.append") }
            Button("Start Radio") { if let v = item.videoId { model.queue.startRadio(from: v); model.navigate(.nowPlaying) } }
        } else {
            if item.playlistId != nil { Button("Play") { model.play(item) } }
            if item.playlistId != nil { Button("Shuffle") { if let p = item.playlistId { model.queue.play(playlistId: p, shuffle: true); model.navigate(.nowPlaying) } } }
            if item.browseId != nil { Button("Open") { model.open(item) } }
        }
        if let album = item.album, let id = album.browseId {
            Divider()
            Button("Go to Album") { model.navigate(.page(id: id, params: nil, title: album.name)) }
        }
        ForEach(item.artists.filter { $0.browseId != nil }, id: \.self) { a in
            Button("Go to \(a.name)") { model.navigate(.page(id: a.browseId!, params: nil, title: a.name)) }
        }
        Divider()
        Button("Copy Link") {
            let link = item.videoId.map { "https://music.youtube.com/watch?v=\($0)" }
                ?? item.playlistId.map { "https://music.youtube.com/playlist?list=\($0)" }
                ?? item.browseId.map { "https://music.youtube.com/browse/\($0)" } ?? ""
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link, forType: .string)
        }
    }
}

/// A titled shelf: songs as a grid of rows, everything else as a scrolling row of cards.
struct ShelfView: View {
    let shelf: YTShelf
    var playlistId: String?
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !shelf.title.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(shelf.title).font(Theme.Fonts.display(20))
                    if let s = shelf.subtitle { Text(s).font(Theme.Fonts.body(12.5)).foregroundStyle(Glow.text3) }
                    Spacer()
                    if let more = shelf.moreBrowseId {
                        Button("More") { model.navigate(.page(id: more, params: shelf.moreParams, title: shelf.title)) }
                            .buttonStyle(.plain).font(Theme.Fonts.title(12.5)).foregroundStyle(Glow.text2)
                    }
                }
            }
            if shelf.style == .list {
                if shelf.items.count <= 4 {
                    VStack(spacing: 2) {
                        ForEach(shelf.items) { item in SongRow(item: item, list: shelf.items, playlistId: playlistId) }
                    }
                } else {
                    // As many columns as fit with room for a readable title.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 14, alignment: .leading)], spacing: 2) {
                        ForEach(shelf.items) { item in SongRow(item: item, list: shelf.items, playlistId: playlistId, compact: true) }
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 18) {
                        ForEach(shelf.items) { item in ItemCard(item: item, width: item.wide ? 250 : 176) }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
    }
}

/// Shown while a page loads.
struct PageLoading: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text("Loading\u{2026}").font(Theme.Fonts.body(13)).foregroundStyle(Glow.text3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown when a page couldn't load (offline, signed out).
struct PageProblem: View {
    let message: String
    var retry: (() -> Void)?
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "music.note.house").font(.system(size: 34, weight: .semibold)).foregroundStyle(Theme.signature)
            Text(message).font(Theme.Fonts.title(15)).multilineTextAlignment(.center).frame(maxWidth: 380)
            HStack {
                if let retry { Button("Try Again", action: retry).buttonStyle(.bordered) }
                if !model.browser.isSignedIn {
                    Button("Sign In to YouTube Music") { model.navigate(.youtube); model.browser.signIn() }.buttonStyle(GradientButtonStyle())
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
