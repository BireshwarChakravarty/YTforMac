import SwiftUI

/// The DJ view of Now Playing: deck A playing, deck B cued, an energy map of
/// the track with its bars and the mix window, and the queue as a setlist.
struct StudioView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                DeckA()
                DeckB()
            }
            EnergyMap()
                .frame(height: 132)
            HStack(spacing: 22) {
                Spacer()
                TransportControls(size: .medium, showSkips: true)
                Button {
                    model.player.next()
                } label: {
                    Text(model.player.isMixing ? "MIXING\u{2026}" : "MIX NOW")
                        .font(.system(size: 12.5, weight: .heavy, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Studio.lime))
                }
                .buttonStyle(.plain)
                .disabled(!player.hasMedia || model.queue.next == nil)
                .help("Mix into the next track now")
                Spacer()
                VolumeControl(width: 110)
            }
            Setlist()
        }
        .padding(.horizontal, 24)
        .padding(.top, 56)
        .padding(.bottom, 18)
        .background(Studio.bg.ignoresSafeArea())
        .overlay { if !player.hasMedia { EmptyNowPlaying() } }
    }
}

enum Studio {
    static let bg = Color(red: 0.06, green: 0.06, blue: 0.07)
    static let panel = Color(red: 0.095, green: 0.095, blue: 0.11)
    static let line = Color(red: 0.165, green: 0.165, blue: 0.19)
    static let lime = Color(red: 0.78, green: 1.0, blue: 0.24)
    static let cyan = Color(red: 0.24, green: 0.88, blue: 1.0)
    static let fg2 = Color(red: 0.64, green: 0.64, blue: 0.67)
    static let fg3 = Color(red: 0.42, green: 0.42, blue: 0.46)

    static func panelBackground(_ radius: CGFloat = 8) -> some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(panel)
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(line))
    }

    static func readout(_ label: String, _ value: String, color: Color = .white) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 9.5, weight: .heavy)).tracking(0.6).foregroundStyle(fg3)
            Text(value).font(.system(size: 18, weight: .medium, design: .monospaced)).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.6)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct DeckA: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let player = model.player
        let extras = model.extras
        TimelineView(.periodic(from: .now, by: 0.25)) { tl in
            let t = player.position(at: tl.date)
            let bar = extras.bpm.map { 4 * 60 / $0 }
            HStack(spacing: 14) {
                deckArt(player.artwork, url: model.queue.current?.thumbnail)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Circle().fill(Studio.lime).frame(width: 7, height: 7)
                        Text("DECK A").foregroundStyle(Studio.lime)
                        Text("\u{00B7} \(player.isMixing ? "MIXING OUT" : player.isPlaying ? "PLAYING" : "PAUSED")").foregroundStyle(Studio.fg3)
                    }
                    .font(.system(size: 10.5, weight: .heavy)).tracking(0.8)
                    Text(model.queue.current?.title ?? player.title).font(.system(size: 19, weight: .heavy, design: .rounded)).lineLimit(1)
                    Text(model.queue.current?.artistLine ?? player.author).font(.system(size: 13, weight: .medium)).foregroundStyle(Studio.fg2).lineLimit(1)
                    HStack(alignment: .top, spacing: 14) {
                        Studio.readout("BPM", extras.bpm.map { String(format: "%.1f", $0) } ?? "\u{2014}")
                        Studio.readout("LEFT", formatTime(max(0, player.duration - t)))
                        Studio.readout("BAR", bar.map { String(format: "%.1f", t / $0 + 1) } ?? "\u{2014}")
                        Studio.readout("MIX", extras.mixLabel.isEmpty ? "OFF" : (extras.mixLabel.components(separatedBy: " \u{00B7} ").last ?? "").uppercased(), color: Studio.lime)
                    }
                    .padding(.top, 6)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Studio.panelBackground())
        }
    }
}

private struct DeckB: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // The deck's loading state lives outside observation: look again twice a second.
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            content
        }
    }

    private var status: String {
        let player = model.player
        if player.isMixing { return "MIXING IN" }
        if player.standbyReady { return "CUED ON THE DOWNBEAT" }
        if !player.standbyId.isEmpty { return "LOADING" }
        return model.queue.next == nil ? "EMPTY" : "WAITING"
    }

    private var content: some View {
        let next = model.queue.next
        let bpm = next?.videoId.flatMap { TempoStore.shared.bpm(for: $0) }
        let mix = next.flatMap { MixPreview.label(from: model.queue.current, to: $0, settings: model.settings) }
        return HStack(spacing: 14) {
            deckArt(nil, url: next?.thumbnail)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Circle().fill(Studio.cyan).frame(width: 7, height: 7)
                    Text("DECK B").foregroundStyle(Studio.cyan)
                    Text("\u{00B7} \(status)").foregroundStyle(Studio.fg3)
                }
                .font(.system(size: 10.5, weight: .heavy)).tracking(0.8)
                Text(next?.title ?? "Nothing queued").font(.system(size: 19, weight: .heavy, design: .rounded)).lineLimit(1)
                Text(next?.artistLine ?? " ").font(.system(size: 13, weight: .medium)).foregroundStyle(Studio.fg2).lineLimit(1)
                HStack(alignment: .top, spacing: 14) {
                    Studio.readout("BPM", bpm.map { String(format: "%.1f", $0) } ?? "\u{2014}")
                    Studio.readout("LENGTH", next?.duration ?? "\u{2014}")
                    Studio.readout("INTO IT", mix?.text.components(separatedBy: " \u{00B7} ").first ?? "\u{2014}", color: Studio.cyan)
                }
                .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Studio.panelBackground())
    }
}

@MainActor
private func deckArt(_ image: NSImage?, url: URL?) -> some View {
    Group {
        if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
        else { RemoteImage(url: url, cornerRadius: 4) }
    }
    .frame(width: 112, height: 112)
    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
}

/// The playing track as a map of its energy (filled in as it plays), with a
/// line every bar, the playhead, and the window where deck B comes in.
private struct EnergyMap: View {
    @Environment(AppModel.self) private var model
    @State private var bins: [Float] = Array(repeating: 0, count: 360)
    @State private var trackId = ""

    var body: some View {
        let player = model.player
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
            Canvas { ctx, size in
                let t = player.position(at: tl.date)
                let d = max(player.duration, 1)
                let n = bins.count
                let w = size.width / CGFloat(n)
                // Nothing recorded yet: a quiet centre line and a hint.
                if !bins.contains(where: { $0 > 0 }) {
                    ctx.fill(Path(CGRect(x: 0, y: size.height / 2 - 0.5, width: size.width, height: 1)), with: .color(Studio.fg3.opacity(0.5)))
                    let hint = Text("The energy map fills in as the track plays").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Studio.fg3)
                    ctx.draw(hint, at: CGPoint(x: size.width / 2, y: size.height / 2 - 14))
                }
                // bars of energy
                for i in 0..<n {
                    let v = CGFloat(bins[i])
                    guard v > 0 else { continue }
                    let h = max(2, v * size.height * 0.84)
                    let x = CGFloat(i) * w
                    let played = Double(i) / Double(n) * d <= t
                    ctx.fill(Path(CGRect(x: x, y: (size.height - h) / 2, width: max(1, w * 0.62), height: h)),
                             with: .color(Studio.lime.opacity(played ? 1 : 0.35)))
                }
                // a line every bar (every 4 bars stronger)
                if let bpm = model.extras.bpm, bpm > 0 {
                    let bar = 4 * 60 / bpm
                    var k = 0
                    var x = 0.0
                    while x < d {
                        let px = CGFloat(x / d) * size.width
                        ctx.fill(Path(CGRect(x: px, y: size.height - (k % 4 == 0 ? 14 : 7), width: 1.5, height: k % 4 == 0 ? 14 : 7)),
                                 with: .color(Studio.fg3))
                        x += bar
                        k += 1
                    }
                }
                // the mix window
                if let m = model.extras.mixStart, m < d {
                    let x = CGFloat(m / d) * size.width
                    ctx.fill(Path(CGRect(x: x, y: 0, width: size.width - x, height: size.height)), with: .color(Studio.cyan.opacity(0.12)))
                    ctx.fill(Path(CGRect(x: x, y: 0, width: 2.5, height: size.height)), with: .color(Studio.cyan))
                    let label = Text("DECK B COMES IN").font(.system(size: 10.5, weight: .heavy)).foregroundStyle(Studio.cyan)
                    ctx.draw(label, at: CGPoint(x: max(70, x - 8), y: 12), anchor: .trailing)
                }
                // playhead
                let px = CGFloat(min(1, t / d)) * size.width
                ctx.fill(Path(CGRect(x: px - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
            }
            .onChange(of: tl.date) { _, date in record(at: date) }
        }
        .background(Studio.panelBackground())
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            GeometryReader { geo in
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { location in
                        guard player.duration > 0 else { return }
                        player.seek(to: Double(location.x / geo.size.width) * player.duration)
                    }
            }
        }
        .help("Click to jump there")
    }

    /// Writes the current loudness into the bin under the playhead.
    private func record(at date: Date) {
        let player = model.player
        if trackId != player.videoId {
            trackId = player.videoId
            bins = Array(repeating: 0, count: bins.count)
        }
        guard player.isPlaying, player.duration > 0 else { return }
        let i = Int(player.position(at: date) / player.duration * Double(bins.count))
        guard bins.indices.contains(i) else { return }
        let v = min(1, model.visualizer.level * 1.15 + model.visualizer.bass * 0.25)
        bins[i] = max(bins[i] * 0.6, v)
    }
}

/// The queue as a DJ setlist: tempo, length and how each track goes into the next.
private struct Setlist: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let q = model.queue
        VStack(spacing: 0) {
            row(header: true, n: "#", art: nil, title: "SETLIST", artist: "", bpm: "BPM", into: "INTO NEXT", strong: false, time: "TIME", current: false)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(q.items.enumerated()), id: \.element.id) { i, item in
                        if i >= q.index {
                            let next = i + 1 < q.items.count ? q.items[i + 1] : nil
                            let mix = next.flatMap { MixPreview.label(from: item, to: $0, settings: model.settings) }
                            row(header: false, n: "\(i - q.index + 1)", art: item.thumbnail, title: item.title, artist: item.artistLine,
                                bpm: item.videoId.flatMap { TempoStore.shared.bpm(for: $0) }.map { "\(Int($0.rounded()))" } ?? "\u{2014}",
                                into: mix?.text ?? "", strong: mix?.strong ?? false, time: item.duration ?? "", current: i == q.index)
                                .contentShape(Rectangle())
                                .onTapGesture { if i != q.index { q.jump(to: item) } }
                                .contextMenu { ItemMenu(item: item) }
                        }
                    }
                }
            }
        }
        .background(Studio.panelBackground())
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func row(header: Bool, n: String, art: URL?, title: String, artist: String, bpm: String, into: String, strong: Bool, time: String, current: Bool) -> some View {
        HStack(spacing: 12) {
            Text(n).font(.system(size: header ? 10 : 12, weight: header ? .heavy : .medium, design: .monospaced)).foregroundStyle(Studio.fg3).frame(width: 24, alignment: .leading)
            if header { Color.clear.frame(width: 36, height: 1) } else { RemoteImage(url: art, cornerRadius: 3).frame(width: 36, height: 36) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(header ? .system(size: 10, weight: .heavy) : .system(size: 13, weight: .semibold)).tracking(header ? 0.8 : 0)
                    .foregroundStyle(header ? Studio.fg3 : .white).lineLimit(1)
                if !header { Text(artist).font(.system(size: 11.5)).foregroundStyle(Studio.fg3).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(bpm).font(.system(size: header ? 10 : 12.5, weight: header ? .heavy : .regular, design: .monospaced)).foregroundStyle(header ? Studio.fg3 : .white)
                .frame(width: 56, alignment: .leading)
            Group {
                if header || into.isEmpty {
                    Text(into).font(.system(size: 10, weight: .heavy)).foregroundStyle(Studio.fg3)
                } else {
                    Text(into).font(.system(size: 10, weight: .heavy)).foregroundStyle(strong ? .black : Studio.fg2)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 4).fill(strong ? (into.hasPrefix("DROP") ? Studio.cyan : Studio.lime) : Studio.line))
                }
            }
            .frame(width: 150, alignment: .leading)
            Text(time).font(.system(size: header ? 10 : 12, weight: header ? .heavy : .regular, design: .monospaced)).foregroundStyle(Studio.fg3)
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, header ? 9 : 6)
        .background(current ? Studio.lime.opacity(0.08) : .clear)
        .overlay(alignment: .top) { if !header { Rectangle().fill(Studio.line).frame(height: 1) } }
    }
}
