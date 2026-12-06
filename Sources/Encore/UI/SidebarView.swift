import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selection = Binding<Destination?>(
            get: { model.destination },
            set: { if let d = $0 { model.select(d) } }
        )
        List(selection: selection) {
            Section {
                ForEach(Destination.main) { d in SidebarRow(destination: d).tag(d) }
            }
            Section("Library") {
                ForEach(Destination.library) { d in SidebarRow(destination: d).tag(d) }
            }
            if !model.mixes.isEmpty {
                Section("Your mixes") {
                    ForEach(model.mixes) { mix in
                        Button { model.play(mix) } label: {
                            HStack(spacing: 10) {
                                RemoteImage(url: mix.thumbnail, cornerRadius: 6).frame(width: 26, height: 26)
                                Text(mix.title).font(Theme.Fonts.body(13)).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { ItemMenu(item: mix) }
                    }
                }
            }
            Section("More") {
                SidebarRow(destination: .youtube).tag(Destination.youtube)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 12) {
                HStack(spacing: 9) {
                    EncoreMark().frame(width: 26, height: 26)
                    Text("Encore").font(Theme.Fonts.display(19))
                    Spacer()
                }
                .padding(.horizontal, 8)
                // Outside the list, so the system's selection highlight never
                // doubles up with the card's own selected look.
                Button { model.select(.nowPlaying) } label: { NowPlayingRow() }
                    .buttonStyle(.plain)
                    .help("Now Playing")
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 6)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { AccountFooter() }
    }
}

/// The "Now Playing" entry: artwork, title and channel on neutral glass, with
/// a gradient ring while it's the page on show.
private struct NowPlayingRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        let selected = model.destination == .nowPlaying
        HStack(spacing: 10) {
            if player.hasMedia {
                ArtworkView(image: player.artwork, cornerRadius: 8, square: true)
                    .frame(width: 44, height: 44)
            } else {
                Image(systemName: Destination.nowPlaying.symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.signature)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.06)))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("NOW PLAYING")
                    .font(.system(size: 9.5, weight: .heavy, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(Theme.Palette.textTertiary)
                Text(player.hasMedia ? (player.title.isEmpty ? "Loading…" : player.title) : "Nothing yet")
                    .font(Theme.Fonts.title(13))
                    .lineLimit(1)
                if player.hasMedia, !player.author.isEmpty {
                    Text(player.author)
                        .font(Theme.Fonts.body(11.5))
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if player.isPlaying { EqualizerGlyph(color: Theme.Palette.magenta) }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(selected ? 0.09 : 0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(selected ? AnyShapeStyle(Theme.signature) : AnyShapeStyle(Color.white.opacity(0.07)),
                                      lineWidth: selected ? 1.5 : 1)
                )
        )
        .contentShape(Rectangle())
    }
}

private struct AccountFooter: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let browser = model.browser
        let name = browser.accountName
        HStack(spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 1) {
                if browser.isSignedIn {
                    Text(name.isEmpty ? "Signed in" : name)
                        .font(Theme.Fonts.title(13))
                        .lineLimit(1)
                    Text(browser.accountHandle.isEmpty ? "YouTube" : browser.accountHandle)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                } else {
                    Text("Sign in").font(Theme.Fonts.title(13)).lineLimit(1)
                    Text("Your YouTube Music library")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Menu {
                if browser.isSignedIn {
                    Button("Open My Channel") {
                        if !browser.accountHandle.isEmpty, let url = URL(string: "https://www.youtube.com/\(browser.accountHandle)") {
                            model.browse(url)
                        }
                    }
                    .disabled(browser.accountHandle.isEmpty)
                    Button("Switch Account…") {
                        if let url = URL(string: "https://www.youtube.com/channel_switcher") { model.browse(url) }
                    }
                    Divider()
                    Button("Sign Out of YouTube", role: .destructive) { browser.signOut() }
                } else {
                    Button("Sign In…") { model.navigate(.youtube); browser.signIn() }
                }
                Divider()
                Button("Settings…") { openSettings() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.05)))
        .padding(10)
        .contentShape(Rectangle())
        .onTapGesture {
            if !browser.isSignedIn { model.navigate(.youtube); browser.signIn() }
        }
    }

    @ViewBuilder private var avatar: some View {
        if let url = model.browser.avatarURL {
            AsyncImage(url: url) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Circle().fill(Theme.signature)
            }
            .frame(width: 32, height: 32)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.12)))
        } else {
            Image(systemName: model.browser.isSignedIn ? "person.crop.circle.fill" : "person.crop.circle.badge.plus")
                .font(.system(size: 28))
                .foregroundStyle(Theme.signature)
        }
    }
}

private struct SidebarRow: View {
    let destination: Destination
    var body: some View {
        Label {
            Text(destination.title).font(Theme.Fonts.body(13))
        } icon: {
            Image(systemName: destination.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [Theme.Palette.coral, Theme.Palette.magenta],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }
}
