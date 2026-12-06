import SwiftUI

/// Any YouTube Music screen: Home (with its mood chips), Explore, search, the
/// library, and album, playlist and artist pages.
struct MusicPageView: View {
    let destination: Destination
    @Environment(AppModel.self) private var model
    @State private var page: YTPage?
    @State private var failed = false
    @State private var chip: String?
    @State private var chipPage: YTPage?

    var body: some View {
        Group {
            if let page {
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        header(page)
                        if !page.chips.isEmpty { chips(page) }
                        let shown = chipPage ?? page
                        if shown.isTrackList, let shelf = shown.shelves.first {
                            TrackList(shelf: shelf, playlistId: shown.playlistId)
                        } else {
                            ForEach(shown.shelves) { shelf in ShelfView(shelf: shelf, playlistId: shown.playlistId) }
                        }
                        if shown.shelves.isEmpty {
                            Text(model.browser.isSignedIn ? "Nothing here yet." : "Sign in to see your music here.")
                                .font(Theme.Fonts.body(14)).foregroundStyle(Glow.text3)
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.top, 12)
                    .padding(.bottom, 40)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if failed {
                PageProblem(message: "YouTube Music didn\u{2019}t answer. Check your connection.") { Task { await load(fresh: true) } }
            } else {
                PageLoading()
            }
        }
        .task(id: "\(destination.id)#\(model.refreshToken)") { await load(fresh: model.refreshToken > 0 && destination == .home) }
    }

    private func load(fresh: Bool = false) async {
        failed = false
        chip = nil
        chipPage = nil
        if fresh { page = nil }
        if let p = await model.page(for: destination, fresh: fresh) { page = p } else { failed = true }
    }

    // MARK: Header

    @ViewBuilder
    private func header(_ p: YTPage) -> some View {
        switch destination {
        case .home:
            Text(greeting).font(Theme.Fonts.display(32))
        case .page:
            if p.thumbnail != nil || !p.title.isEmpty { DetailHeader(page: p, destination: destination) }
        case .search(let q):
            Text("Results for \u{201C}\(q)\u{201D}").font(Theme.Fonts.display(28))
        default:
            Text(destination.title).font(Theme.Fonts.display(32))
        }
    }

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        return h < 5 ? "Good night" : h < 12 ? "Good morning" : h < 17 ? "Good afternoon" : "Good evening"
    }

    private func chips(_ p: YTPage) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chipButton("All", selected: chip == nil) { chip = nil; chipPage = nil }
                ForEach(Array(p.chips.enumerated()), id: \.offset) { _, c in
                    chipButton(c.title, selected: chip == c.title) {
                        chip = c.title
                        chipPage = nil
                        Task {
                            let result = await YTMusic.shared.home(params: c.params)
                            if chip == c.title { chipPage = result }
                        }
                    }
                }
            }
        }
    }

    private func chipButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.Fonts.title(13))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .foregroundStyle(selected ? .black : .white)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Color.white : Glow.panel))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? .clear : Glow.line))
        }
        .buttonStyle(.plain)
    }
}

/// The top of an album, playlist or artist page: artwork, title, details and
/// Play / Shuffle / Radio.
private struct DetailHeader: View {
    let page: YTPage
    let destination: Destination
    @Environment(AppModel.self) private var model

    var body: some View {
        let isArtist = page.wideHeader
        HStack(alignment: .bottom, spacing: 26) {
            if let t = page.thumbnail {
                RemoteImage(url: t, cornerRadius: 16, circle: isArtist)
                    .frame(width: 220, height: 220)
                    .shadow(color: .black.opacity(0.5), radius: 24, y: 14)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(page.title).font(Theme.Fonts.display(34)).lineLimit(2)
                if !page.subtitle.isEmpty { Text(page.subtitle).font(Theme.Fonts.title(15)).foregroundStyle(Glow.text2).lineLimit(2) }
                if !page.detail.isEmpty { Text(page.detail).font(Theme.Fonts.body(13)).foregroundStyle(Glow.text3) }
                if let d = page.description, !d.isEmpty {
                    Text(d).font(Theme.Fonts.body(12.5)).foregroundStyle(Glow.text3).lineLimit(3).frame(maxWidth: 560, alignment: .leading)
                }
                HStack(spacing: 10) {
                    if let list = page.playlistId {
                        Button { model.queue.play(playlistId: list); model.navigate(.nowPlaying) } label: {
                            Label("Play", systemImage: "play.fill").padding(.horizontal, 6)
                        }
                        .buttonStyle(GradientButtonStyle())
                        Button { model.queue.play(playlistId: list, shuffle: true); model.navigate(.nowPlaying) } label: {
                            Label("Shuffle", systemImage: "shuffle")
                        }
                        .buttonStyle(.bordered).controlSize(.large)
                    }
                    if let radio = page.radioPlaylistId {
                        Button { model.queue.play(playlistId: radio); model.navigate(.nowPlaying) } label: {
                            Label("Radio", systemImage: "dot.radiowaves.left.and.right")
                        }
                        .buttonStyle(.bordered).controlSize(.large)
                    }
                }
                .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
    }
}

/// An album's or playlist's tracks, numbered.
private struct TrackList: View {
    let shelf: YTShelf
    let playlistId: String?

    var body: some View {
        VStack(spacing: 2) {
            ForEach(Array(shelf.items.enumerated()), id: \.element.id) { i, item in
                SongRow(item: item, list: shelf.items, playlistId: playlistId, index: i + 1, showArt: !shelf.items.allSatisfy { $0.thumbnail == nil })
            }
        }
        .padding(8)
        .glowPanel(cornerRadius: 16)
    }
}
