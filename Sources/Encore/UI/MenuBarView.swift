import SwiftUI

/// The menu bar player (MenuBarExtra, window style).
struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let player = model.player
        VStack(spacing: 12) {
            if player.hasMedia {
                HStack(spacing: 12) {
                    ArtworkView(image: player.artwork, cornerRadius: 9)
                        .frame(width: 96)
                        .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(player.title.isEmpty ? "Loading…" : player.title)
                            .font(Theme.Fonts.title(14.5)).lineLimit(2)
                        if !player.author.isEmpty || player.isAd {
                            Text(player.isAd ? "Advertisement" : player.author)
                                .font(Theme.Fonts.body(12.5))
                                .foregroundStyle(Theme.Palette.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }

                MiniSpectrumView(bars: 44, reflect: true)
                    .frame(height: 56)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.black.opacity(0.18)))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .topTrailing) { AudioSourceBadge(compact: true).padding(5) }

                ScrubberView(compact: true)
                TransportControls(size: .medium, showSkips: true)

                UpNextChip(compact: true)

                HStack {
                    ModePicker(compact: true)
                    Spacer()
                    VolumeControl(width: 86)
                }
            } else {
                VStack(spacing: 10) {
                    EncoreMark().frame(width: 52, height: 52)
                    Text("Nothing playing").font(Theme.Fonts.title(15))
                    Text("Open Encore to pick something, or play a copied YouTube link.")
                        .font(Theme.Fonts.body(12))
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("Play Copied Link") { model.playFromClipboard() }
                        .buttonStyle(GradientButtonStyle())
                }
                .padding(.vertical, 8)
            }

            Divider().opacity(0.5)
            HStack(spacing: 6) {
                footerButton("Open Encore") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                IconButton(symbol: "gearshape.fill", size: 12, help: "Settings…") {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }
                .background(Circle().fill(.white.opacity(0.06)))
                IconButton(symbol: "power", size: 12, help: "Quit Encore") { NSApp.terminate(nil) }
                    .background(Circle().fill(.white.opacity(0.06)))
            }
        }
        .padding(14)
        .frame(width: 340)
        .background(AmbientBackground().opacity(0.9))
    }

    private func footerButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.Fonts.title(12.5)).foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The icon (and optional title) shown in the menu bar.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let player = model.player
        HStack(spacing: 4) {
            Image(nsImage: MenuBarIcon.image(playing: player.isPlaying))
            if model.settings.showTitleInMenuBar, player.hasMedia {
                Text(String(player.title.prefix(24)) + (player.title.count > 24 ? "…" : ""))
            }
        }
        .onAppear {
            if model.openMainWindow == nil { model.openMainWindow = { openWindow(id: "main") } }
        }
    }
}

/// The menu bar icon: Encore's mark as a template image (the system tints it).
/// The play button is solid while something plays and drawn in outline otherwise.
@MainActor
enum MenuBarIcon {
    private static var cache: [Bool: NSImage] = [:]

    static func image(playing: Bool) -> NSImage {
        if let image = cache[playing] { return image }
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            let c = CGPoint(x: rect.midX, y: rect.midY)
            let r = rect.width * 0.36
            let w = EncoreMarkGeometry.stroke(r) * 1.1
            cg.setFillColor(NSColor.black.cgColor)
            cg.setStrokeColor(NSColor.black.cgColor)
            cg.setLineWidth(w)
            cg.setLineCap(.butt)
            cg.addPath(EncoreMarkGeometry.loop(center: c, r: r).cgPath)
            cg.strokePath()
            cg.addPath(EncoreMarkGeometry.startCap(center: c, r: r).cgPath)
            cg.fillPath()
            cg.addPath(EncoreMarkGeometry.arrow(center: c, r: r).cgPath)
            cg.fillPath()
            cg.setLineJoin(.round)
            cg.addPath(EncoreMarkGeometry.play(center: c, r: r).cgPath)
            if playing {
                cg.fillPath()
            } else {
                cg.setLineWidth(w * 0.7)
                cg.strokePath()
            }
            return true
        }
        image.isTemplate = true
        cache[playing] = image
        return image
    }
}
