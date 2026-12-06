import SwiftUI

/// The immersive audio-mode screen: ambient artwork glow, a full-bleed
/// visualiser and large transport controls.
struct NowPlayingView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        ZStack {
            AmbientBackground()

            if player.hasMedia {
                VisualizerView(style: model.settings.visualizerStyle)
                    .id(model.settings.visualizerStyle)
                    .transition(.opacity)
                    .mask(
                        LinearGradient(stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: model.settings.visualizerStyle.isGPU ? 0.72 : 0.8),
                            .init(color: .black.opacity(model.settings.visualizerStyle.isGPU ? 0.25 : 0.6), location: 1),
                        ], startPoint: .top, endPoint: .bottom)
                    )
                    .ignoresSafeArea()

                if let error = player.playerError, !model.visualizer.forceDemo {
                    PlayerProblemCard(message: error)
                        .transition(.scale(scale: 0.95).combined(with: .opacity))
                }

                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 8) {
                        VisualizerPicker()
                        AudioSourceBadge()
                        if model.settings.visualizerStyle.isLyrics { LyricsInfoChip() }
                        Spacer()
                        SleepChip()
                        ChaptersChip()
                        LiveChip()
                        UpNextChip()
                    }
                    .padding(18)
                    if model.settings.visualizerStyle.isLyrics {
                        LyricsStage(style: model.settings.visualizerStyle)
                            .id(model.settings.visualizerStyle)
                    } else {
                        Spacer()
                    }
                    bottomPanel
                }
            } else {
                EmptyNowPlaying()
            }
        }
        .animation(.easeInOut(duration: 0.4), value: model.settings.visualizerStyle)
    }

    private var bottomPanel: some View {
        let player = model.player
        let style = model.settings.visualizerStyle
        // Night Drive and Sing-Along have their own title treatment on screen.
        let showsTitle = style != .drive && style != .singAlong
        return VStack(spacing: 18) {
            HStack(alignment: .bottom, spacing: 20) {
                if showsTitle {
                    ArtworkView(image: player.artwork, cornerRadius: 12)
                        .frame(width: 176)
                        .shadow(color: .black.opacity(0.55), radius: 17, y: 14)
                        .transition(.opacity)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(player.title.isEmpty ? "Loading…" : player.title)
                            .font(Theme.Fonts.display(27))
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                            .shadow(color: .black.opacity(0.4), radius: 10)
                        HStack(spacing: 10) {
                            if !player.author.isEmpty || player.isAd {
                                Text(player.isAd ? "Advertisement" : player.author)
                                    .font(Theme.Fonts.title(15))
                                    .foregroundStyle(Theme.Palette.textSecondary)
                                    .lineLimit(1)
                            }
                            StreamTag()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                } else {
                    Spacer()
                }
            }

            VStack(spacing: 14) {
                ScrubberView()
                    .frame(maxWidth: 820)
                // Transport centred under the scrubber, the secondary actions and
                // volume at the right; side by side when the window is narrow.
                GeometryReader { geo in
                    if geo.size.width >= 900 {
                        ZStack {
                            TransportControls(size: .large, showSkips: true)
                            HStack { Spacer(minLength: 0); actions }
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    } else {
                        HStack(spacing: 16) {
                            TransportControls(size: .large, showSkips: true)
                            Spacer(minLength: 0)
                            actions
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
                .frame(height: 68)
            }
        }
        .padding(.horizontal, 40)
        .padding(.bottom, 26)
        .padding(.top, style.isLyrics ? 16 : 70)
        .background(
            LinearGradient(colors: [.clear, Theme.Palette.background.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
    }
}

extension NowPlayingView {
    /// Full screen, mini player, copy link and volume.
    fileprivate var actions: some View {
        HStack(spacing: 4) {
            IconButton(symbol: "arrow.up.left.and.arrow.down.right", size: 14, help: "Full-screen visualiser (\u{21E7}\u{2318}F)") { model.toggleImmersive() }
            IconButton(symbol: "pip.enter", size: 14, help: "Mini player") { MiniPlayerController.shared.toggle() }
            IconButton(symbol: "dot.radiowaves.left.and.right", size: 14, help: "Start radio from this song (\u{21E7}\u{2318}R)") { model.player.startRadio() }
            IconButton(symbol: "airplayaudio", size: 14, help: "AirPlay") { model.player.showAirPlay() }
            IconButton(symbol: "link", size: 14, help: "Copy link") { model.copyCurrentLink() }
            VolumeControl(width: 100).padding(.leading, 6)
        }
        .fixedSize()
    }
}

/// A small outlined tag after the channel name: the stream quality, or AD / LIVE.
struct StreamTag: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        let text: String? = {
            if player.isAd { return "AD" }
            if player.isLive { return "LIVE" }
            if model.settings.mode == .audio, model.settings.audioModeQuality == .tiny { return "DATA SAVER" }
            return player.currentQuality.isEmpty ? nil : "\(player.currentQuality) STREAM"
        }()
        if let text {
            Text(text)
                .font(.system(size: 10.5, weight: .heavy, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(player.isAd ? Color.yellow : player.isLive ? Theme.Palette.coral : Theme.Palette.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.Palette.stroke))
                .fixedSize()
        }
    }
}

/// Blurred, slowly breathing artwork behind everything.
struct AmbientBackground: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        // The artwork lives in an overlay so its aspect-fill size never affects layout.
        Theme.Palette.background
            .overlay {
                ZStack {
                    if let art = player.artwork {
                        Image(nsImage: art)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .scaleEffect(1.3)
                            .blur(radius: 80)
                            .saturation(1.5)
                            .opacity(0.55)
                            .transition(.opacity)
                            .id(player.videoId)
                    } else {
                        RadialGradient(colors: [player.palette.secondary.opacity(0.35), .clear], center: .top, startRadius: 0, endRadius: 600)
                    }
                }
            }
            .overlay {
                RadialGradient(colors: [Theme.Palette.background.opacity(0.1), Theme.Palette.background.opacity(0.85)],
                               center: UnitPoint(x: 0.5, y: 0.38), startRadius: 50, endRadius: 700)
            }
            .clipped()
            .animation(.easeInOut(duration: 0.8), value: player.videoId)
    }
}

/// A compact button that opens a grid of visualisers.
struct VisualizerPicker: View {
    @Environment(AppModel.self) private var model
    @State private var open = false

    var body: some View {
        let current = model.settings.visualizerStyle
        Button { open.toggle() } label: {
            HStack(spacing: 7) {
                Image(systemName: current.symbol)
                Text(current.title)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .font(Theme.Fonts.title(12.5))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .encoreGlass(cornerRadius: 12)
        .help("Choose a visualiser (\u{21E7}\u{2318}V cycles)")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VisualizerGrid { open = false }
                .environment(model)
        }
    }
}

private struct VisualizerGrid: View {
    var onPick: () -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        let current = model.settings.visualizerStyle
        VStack(alignment: .leading, spacing: 10) {
            Text("Visualiser").font(Theme.Fonts.title(13)).foregroundStyle(Theme.Palette.textSecondary)
            LazyVGrid(columns: [GridItem(.fixed(196), spacing: 8), GridItem(.fixed(196), spacing: 8)], spacing: 8) {
                ForEach(VisualizerStyle.allCases) { style in
                    Button {
                        withAnimation(.easeInOut(duration: 0.35)) { model.settings.visualizerStyle = style }
                        onPick()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: style.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Theme.signature)
                                .frame(width: 30, height: 30)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.06)))
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(style.title).font(Theme.Fonts.title(13))
                                    if style.isGPU {
                                        Text(style.isLyrics ? "LYRICS" : "3D").font(.system(size: 8.5, weight: .heavy, design: .rounded))
                                            .padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(Capsule().fill(.white.opacity(0.12)))
                                    }
                                }
                                Text(style.caption)
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(Theme.Palette.textTertiary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(style == current ? Color.white.opacity(0.12) : Color.white.opacity(0.03))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(style == current ? Theme.Palette.magenta.opacity(0.6) : .clear, lineWidth: 1))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .preferredColorScheme(.dark)
    }
}

/// Shown when nothing has been played yet.
struct EmptyNowPlaying: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 18) {
            EncoreMark()
                .frame(width: 96, height: 96)
                .shadow(color: Theme.Palette.magenta.opacity(0.5), radius: 30)
            Text("Nothing playing yet")
                .font(Theme.Fonts.display(26))
            Text("Pick something from your feed, search, or paste a YouTube link.\nMedia keys will control it even with every window closed.")
                .font(Theme.Fonts.body(14))
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button { model.select(.home) } label: {
                    Label("Browse Home", systemImage: "house.fill").padding(.horizontal, 6)
                }
                .buttonStyle(GradientButtonStyle())
                Button { model.playFromClipboard() } label: {
                    Label("Play copied link", systemImage: "doc.on.clipboard").padding(.horizontal, 6)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
        .padding(40)
    }
}

struct GradientButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Fonts.title(13.5))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Theme.signature))
            .shadow(color: Theme.Palette.magenta.opacity(0.35), radius: 10, y: 4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

/// Encore's mark: a play button inside a loop that comes back round (an
/// encore), drawn around a centre. The loop is a circle concentric with the
/// centre, the play triangle sits on its centroid, and the arrowhead is
/// symmetric about the loop's line (design/AppIcon.svg uses the same numbers).
enum EncoreMarkGeometry {
    /// Loop stroke width for a loop of radius `r`.
    static func stroke(_ r: CGFloat) -> CGFloat { r * 0.25 }

    private static let start = -24.0 * .pi / 180     // the loop's round end
    private static let end = 276.0 * .pi / 180       // the arrowhead's base

    /// The loop (stroke it, butt-ended; `startCap` rounds its start).
    static func loop(center c: CGPoint, r: CGFloat) -> Path {
        var path = Path()
        let steps = 96
        for i in 0...steps {
            let a = start + (end - start) * Double(i) / Double(steps)   // clockwise on screen (y down)
            let pt = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        return path
    }

    static func startCap(center c: CGPoint, r: CGFloat) -> Path {
        let w = stroke(r)
        let p = CGPoint(x: c.x + r * cos(start), y: c.y + r * sin(start))
        return Path(ellipseIn: CGRect(x: p.x - w / 2, y: p.y - w / 2, width: w, height: w))
    }

    /// The arrowhead: isosceles, its base square to the loop, pointing along it.
    static func arrow(center c: CGPoint, r: CGFloat) -> Path {
        let w = stroke(r)
        let e = CGPoint(x: c.x + r * cos(end), y: c.y + r * sin(end))
        let t = CGPoint(x: -sin(end), y: cos(end)), n = CGPoint(x: cos(end), y: sin(end))
        let half = w * 1.05, len = w * 1.55
        var path = Path()
        path.move(to: CGPoint(x: e.x + n.x * half, y: e.y + n.y * half))
        path.addLine(to: CGPoint(x: e.x + t.x * len, y: e.y + t.y * len))
        path.addLine(to: CGPoint(x: e.x - n.x * half, y: e.y - n.y * half))
        path.closeSubpath()
        return path
    }

    /// The play triangle, its centroid on the centre.
    static func play(center c: CGPoint, r: CGFloat) -> Path {
        let t = r * 0.56
        var path = Path()
        path.move(to: CGPoint(x: c.x - t * 0.5, y: c.y - t * 0.866))
        path.addLine(to: CGPoint(x: c.x + t, y: c.y))
        path.addLine(to: CGPoint(x: c.x - t * 0.5, y: c.y + t * 0.866))
        path.closeSubpath()
        return path
    }
}

/// The logo as it appears in the app: the app icon's glowing centre disc
/// (amber, rose, violet) with the white mark on it.
struct EncoreMark: View {
    var body: some View {
        Canvas { ctx, size in
            let side = min(size.width, size.height)
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let disc = Path(ellipseIn: CGRect(x: c.x - side / 2, y: c.y - side / 2, width: side, height: side))
            ctx.fill(disc, with: .linearGradient(
                Gradient(colors: [Color(red: 1, green: 0.70, blue: 0.36), Color(red: 1, green: 0.37, blue: 0.49), Color(red: 0.60, green: 0.42, blue: 1)]),
                startPoint: CGPoint(x: c.x - side / 2, y: c.y + side / 2), endPoint: CGPoint(x: c.x + side / 2, y: c.y - side / 2)))
            let r = side * 0.29
            let w = EncoreMarkGeometry.stroke(r)
            ctx.stroke(EncoreMarkGeometry.loop(center: c, r: r), with: .color(.white), style: StrokeStyle(lineWidth: w, lineCap: .butt))
            ctx.fill(EncoreMarkGeometry.startCap(center: c, r: r), with: .color(.white))
            ctx.fill(EncoreMarkGeometry.arrow(center: c, r: r), with: .color(.white))
            ctx.stroke(EncoreMarkGeometry.arrow(center: c, r: r), with: .color(.white), style: StrokeStyle(lineWidth: w * 0.18, lineJoin: .round))
            ctx.fill(EncoreMarkGeometry.play(center: c, r: r), with: .color(.white))
            ctx.stroke(EncoreMarkGeometry.play(center: c, r: r), with: .color(.white), style: StrokeStyle(lineWidth: w * 0.35, lineJoin: .round))
        }
    }
}

/// The current chapter; opens the full list to jump around.
struct ChaptersChip: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    var body: some View {
        let extras = model.extras
        if !extras.chapters.isEmpty {
            TimelineView(.periodic(from: .now, by: 1)) { tl in
                let now = model.player.position(at: tl.date)
                let current = extras.currentChapter(at: now)
                Button { showing.toggle() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "list.bullet.rectangle").foregroundStyle(model.player.palette.primary)
                        Text(current?.title ?? "Chapters").font(Theme.Fonts.title(12)).lineLimit(1)
                            .frame(maxWidth: 220, alignment: .leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .encoreGlass(cornerRadius: 12)
                }
                .buttonStyle(.plain)
                .help("Chapters (Shift-Command-arrows to move between them)")
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(extras.chapters) { c in
                                Button { extras.seek(to: c); showing = false } label: {
                                    HStack(spacing: 10) {
                                        Text(PlaybackExtras.clock(c.start)).monospacedDigit().foregroundStyle(.secondary)
                                            .frame(width: 58, alignment: .trailing)
                                        Text(c.title).lineLimit(2).multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                    }
                                    .font(.system(size: 13, weight: c == current ? .semibold : .regular))
                                    .padding(.vertical, 6).padding(.horizontal, 10)
                                    .background(c == current ? model.player.palette.primary.opacity(0.18) : .clear,
                                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                    }
                    .frame(width: 340, height: min(420, CGFloat(extras.chapters.count) * 34 + 20))
                }
            }
        }
    }
}

/// The sleep timer's countdown; click to turn it off.
struct SleepChip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let extras = model.extras
        if extras.sleep != .off {
            TimelineView(.periodic(from: .now, by: 1)) { tl in
                Button { extras.setSleep(minutes: nil) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "moon.zzz.fill").foregroundStyle(Theme.Palette.violet)
                        Text(extras.sleepRemaining(now: tl.date).map { PlaybackExtras.clock($0) } ?? "End of video")
                            .font(Theme.Fonts.title(12)).monospacedDigit()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .encoreGlass(cornerRadius: 12)
                }
                .buttonStyle(.plain)
                .help("Sleep timer: click to turn off")
            }
        }
    }
}

/// "Live stream", for live videos.
struct LiveChip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.player.isLive {
            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(Theme.Palette.coral)
                Text("Live stream").font(Theme.Fonts.title(12))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .encoreGlass(cornerRadius: 12)
        }
    }
}

/// The next track and how it will come in ("DJ Mix · 16 bars"). While a mix
/// is under way it says so.
struct UpNextChip: View {
    var compact = false
    @Environment(AppModel.self) private var model

    var body: some View {
        let extras = model.extras
        if let next = extras.upNext {
            HStack(spacing: 8) {
                Text("UP NEXT")
                    .font(.system(size: 10, weight: .heavy, design: .rounded))
                    .tracking(0.7)
                    .foregroundStyle(Theme.Palette.textTertiary)
                Group {
                    if let image = next.image {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Theme.Palette.surfaceStrong
                    }
                }
                .frame(width: compact ? 34 : 40, height: compact ? 19 : 23)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                Text(next.title.isEmpty ? "Next video" : next.title)
                    .font(Theme.Fonts.title(compact ? 12 : 13))
                    .lineLimit(1)
                    .frame(maxWidth: compact ? .infinity : 260, alignment: .leading)
                if !extras.mixLabel.isEmpty {
                    if compact { Spacer(minLength: 0) }
                    MixTag(text: model.player.isMixing ? "MIXING" : extras.mixLabel.uppercased())
                }
            }
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, 7)
            .modifier(UpNextBackground(compact: compact))
            .help(next.author.isEmpty ? next.title : "\(next.title) · \(next.author)")
            .transition(.opacity)
        }
    }
}

private struct UpNextBackground: ViewModifier {
    let compact: Bool
    func body(content: Content) -> some View {
        if compact {
            content.background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))
        } else {
            content.encoreGlass(cornerRadius: 12)
        }
    }
}

/// The gradient tag for how the next track comes in.
struct MixTag: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .heavy, design: .rounded))
            .tracking(0.5)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.signature))
            .fixedSize()
    }
}

/// Shown in audio mode when YouTube refuses to play (sign-in wall, region lock,
/// removed video), since the page itself is hidden.
struct PlayerProblemCard: View {
    let message: String
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.bubble.fill")
                .font(.system(size: 30))
                .foregroundStyle(Theme.signature)
            Text("YouTube needs your attention")
                .font(Theme.Fonts.display(20))
            Text("\u{201C}\(message)\u{201D}")
                .font(Theme.Fonts.body(14))
                .foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            HStack(spacing: 10) {
                Button { model.setMode(.video) } label: { Label("Show Video Page", systemImage: "play.rectangle") }
                    .buttonStyle(GradientButtonStyle())
                if !model.browser.isSignedIn {
                    Button { model.destination = .home; model.browser.signIn() } label: { Label("Sign In", systemImage: "person.crop.circle") }
                        .buttonStyle(.bordered).controlSize(.large)
                }
                Button { model.player.webView.reload() } label: { Label("Retry", systemImage: "arrow.clockwise") }
                    .buttonStyle(.bordered).controlSize(.large)
            }
        }
        .padding(28)
        .encoreGlass(cornerRadius: 22)
        .shadow(color: .black.opacity(0.4), radius: 30, y: 10)
    }
}

/// Shows whether the visualiser is following the real audio ("Live audio")
/// or the tempo-matched simulation ("Simulated"), and why.
struct AudioSourceBadge: View {
    var compact = false
    @Environment(AppModel.self) private var model

    private enum State { case live, simulated(String?), needsPermission }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let state = currentState
            // Only shown when something needs the listener (permission, a failure);
            // the visuals themselves show whether they follow the sound.
            if model.player.hasMedia, needsAttention(state) {
                Button {
                    if case .needsPermission = state { AudioTap.openPrivacySettings() }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(color(state))
                            .frame(width: 7, height: 7)
                            .shadow(color: isLive(state) ? .green.opacity(0.8) : .clear, radius: 4)
                        Text(label(state))
                            .font(.system(size: compact ? 10 : 11.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                    .padding(.horizontal, compact ? 8 : 11)
                    .padding(.vertical, compact ? 4 : 7)
                    .background(Capsule().fill(.black.opacity(0.28)).overlay(Capsule().strokeBorder(Theme.Palette.stroke)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(help(state))
            }
        }
        .fixedSize()
    }

    private var currentState: State {
        let player = model.player
        let v = model.visualizer
        if v.isLive && player.isPlaying { return .live }
        if !player.isPlaying { return .simulated("paused") }
        if !model.settings.visualizerUsesAudio { return .simulated("turned off") }
        switch v.audioStatus {
        case .noPermission: return .needsPermission
        case .unsupported: return .simulated("needs macOS 14.2")
        case .failed: return .simulated("capture failed")
        default: return .simulated(nil)
        }
    }

    private func isLive(_ s: State) -> Bool { if case .live = s { return true }; return false }

    private func needsAttention(_ s: State) -> Bool {
        switch s {
        case .live: return false
        case .needsPermission: return true
        case .simulated(let reason): return reason == "capture failed" || reason == "needs macOS 14.2"
        }
    }

    private func color(_ s: State) -> Color {
        switch s {
        case .live: return .green
        case .needsPermission: return .orange
        case .simulated(let r): return r == "paused" ? Theme.Palette.textTertiary : .orange
        }
    }

    private func label(_ s: State) -> String {
        switch s {
        case .live: return "Live audio"
        case .needsPermission: return compact ? "Allow audio access" : "Allow audio access…"
        case .simulated(let r): return r.map { "Simulated · \($0)" } ?? "Simulated"
        }
    }

    private func help(_ s: State) -> String {
        switch s {
        case .live: return "The visualiser is following the actual sound."
        case .needsPermission:
            return "macOS hasn't given Encore permission to listen to its own audio. Click to open System Settings → Privacy & Security → Screen & System Audio Recording, and turn on Encore under \u{201C}System Audio Recording Only\u{201D}."
        case .simulated:
            return "The visualiser is following a gentle simulation. It switches to the real sound automatically once audio is flowing."
        }
    }
}
