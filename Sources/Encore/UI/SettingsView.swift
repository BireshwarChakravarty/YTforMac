import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            PlaybackSettings().tabItem { Label("Playback", systemImage: "play.circle") }
            VisualizerSettings().tabItem { Label("Visualisers", systemImage: "waveform") }
            AccountSettings().tabItem { Label("YouTube", systemImage: "person.crop.circle") }
        }
        .frame(width: 520)
        .padding(.vertical, 8)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Picker("Appearance", selection: $settings.appearance) {
                ForEach(AppearancePreference.allCases) { Text($0.title).tag($0) }
            }
            .onChange(of: settings.appearance) { _, _ in model.applyAppearance() }
            Toggle("Show the track title in the menu bar", isOn: $settings.showTitleInMenuBar)
            Toggle("Hide the Dock icon while the main window is closed", isOn: $settings.hideDockIconWhenClosed)
            Toggle("Pick up where you left off at launch", isOn: $settings.resumeOnLaunch)
            LabeledContent("Background playback") {
                Text("Closing the window keeps the music playing. Media keys, AirPods and Control Center keep working. Quit with ⌘Q to stop.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            LabeledContent("Version") {
                let info = Bundle.main.infoDictionary
                Text("\(info?["CFBundleShortVersionString"] as? String ?? "?") (build \(info?["CFBundleVersion"] as? String ?? "?"))")
                    .monospacedDigit().foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
    }
}

private struct PlaybackSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Picker("Default mode", selection: $settings.mode) {
                ForEach(PlaybackMode.allCases) { Text($0.title).tag($0) }
            }
            .onChange(of: settings.mode) { _, _ in model.player.applyQuality() }
            Picker("Video quality", selection: $settings.videoQuality) {
                ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
            }
            .onChange(of: settings.videoQuality) { _, _ in model.player.applyQuality() }
            Picker("Audio mode stream", selection: $settings.audioModeQuality) {
                ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
            }
            .onChange(of: settings.audioModeQuality) { _, _ in model.player.applyQuality() }
            Text("\u{201C}Highest available\u{201D} asks YouTube for its best video stream, which also brings its best audio. Pick 144p in audio mode only if you need to save data.")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("Cinema layout (the video fills the window)", isOn: $settings.cinemaLayout)
                .onChange(of: settings.cinemaLayout) { _, _ in model.player.applyCinema() }
            Toggle("Click \u{201C}Skip\u{201D} on ads as soon as YouTube offers it", isOn: $settings.autoSkipAds)
                .onChange(of: settings.autoSkipAds) { _, _ in model.player.applyAdSettings() }
            Toggle("Answer \u{201C}Video paused. Continue watching?\u{201D} automatically", isOn: $settings.dismissStillWatching)
                .onChange(of: settings.dismissStillWatching) { _, _ in model.player.applyAdSettings() }
            Picker("Skip buttons jump", selection: $settings.skipInterval) {
                Text("5 seconds").tag(5.0)
                Text("10 seconds").tag(10.0)
                Text("15 seconds").tag(15.0)
                Text("30 seconds").tag(30.0)
            }
            Picker("Mix into the next track", selection: $settings.crossfade) {
                Text("Off").tag(0.0)
                Text("3 seconds").tag(3.0)
                Text("6 seconds").tag(6.0)
                Text("8 seconds").tag(8.0)
                Text("12 seconds").tag(12.0)
            }
            Text("Like a DJ: the next track loads silently in the background and comes in while this one goes out. With SponsorBlock on, the mix lands where the music ends and the next track starts where its music starts.")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("Resume long videos where you left off", isOn: $settings.resumeLongVideos)
            Toggle("Show a notification when the track changes in the background", isOn: $settings.notifyTrackChanges)
            Section {
                Toggle("Skip segments with SponsorBlock", isOn: $settings.sponsorBlock)
                if settings.sponsorBlock {
                    ForEach(PlaybackExtras.sponsorCategories, id: \.id) { c in
                        Toggle(c.title, isOn: Binding(
                            get: { settings.sponsorCategories.contains(c.id) },
                            set: { on in
                                if on { if !settings.sponsorCategories.contains(c.id) { settings.sponsorCategories.append(c.id) } }
                                else { settings.sponsorCategories.removeAll { $0 == c.id } }
                            }))
                        .padding(.leading, 16)
                    }
                }
            } footer: {
                Text("Community-submitted segments from sponsor.ajay.app. Only a short hash of the video ID is sent.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct VisualizerSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Picker("Style", selection: $settings.visualizerStyle) {
                ForEach(VisualizerStyle.allCases) { style in
                    Text(style.isGPU ? "\(style.title) (3D)" : style.title).tag(style)
                }
            }
            Picker("Colours", selection: $settings.visualizerColors) {
                ForEach(VisualizerColorSource.allCases) { Text($0.title).tag($0) }
            }
            LabeledContent("Sensitivity") {
                Slider(value: $settings.visualizerSensitivity, in: 0.4...2.0)
                    .frame(width: 220)
            }
            .onChange(of: settings.visualizerSensitivity) { _, v in model.visualizer.sensitivity = Float(v) }
            Toggle("React to the actual audio", isOn: $settings.visualizerUsesAudio)
                .onChange(of: settings.visualizerUsesAudio) { _, _ in model.refreshAudioCapture() }
            Text("Encore listens only to its own playback (macOS asks once for \u{201C}System Audio Recording\u{201D} permission). Nothing is recorded or saved. When this is off, the visualisers follow a gentle simulation.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Open Audio Recording Privacy Settings…") { AudioTap.openPrivacySettings() }
        }
        .formStyle(.grouped)
    }
}

private struct AccountSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirmSignOut = false

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            LabeledContent("Account") {
                Text(model.browser.isSignedIn ? "Signed in to YouTube" : "Not signed in")
            }
            HStack {
                if model.browser.isSignedIn {
                    Button("Sign Out and Clear Website Data", role: .destructive) { confirmSignOut = true }
                } else {
                    Button("Sign In to YouTube…") { model.destination = .home; model.browser.signIn() }
                }
            }
            Toggle("Hide YouTube's own header and sidebar (Encore provides them)", isOn: $settings.cleanYouTubeChrome)
                .onChange(of: settings.cleanYouTubeChrome) { _, _ in model.browser.applyCleanChrome() }
        }
        .formStyle(.grouped)
        .confirmationDialog("Sign out of YouTube?", isPresented: $confirmSignOut) {
            Button("Sign Out", role: .destructive) { model.browser.signOut() }
        } message: {
            Text("This removes YouTube cookies and cached website data from Encore.")
        }
    }
}
