import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            PlaybackSettings().tabItem { Label("Playback", systemImage: "play.circle") }
            VisualizerSettings().tabItem { Label("Visualisers", systemImage: "waveform") }
            ConnectionSettings().tabItem { Label("Connections", systemImage: "link") }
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
            Toggle("Global shortcuts: Control-Option-Command with P, \u{2190} \u{2192} and \u{2191} \u{2193}", isOn: $settings.globalShortcuts)
                .onChange(of: settings.globalShortcuts) { _, on in GlobalShortcuts.shared.setEnabled(on) }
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
            Section {
                Picker("Between tracks", selection: $settings.transition) {
                    ForEach(TransitionMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: settings.transition) { _, _ in model.refreshAudioCapture() }
                switch settings.transition {
                case .off:
                    EmptyView()
                case .crossfade:
                    Picker("Crossfade length", selection: $settings.crossfadeSeconds) {
                        ForEach([3.0, 6.0, 8.0, 10.0, 12.0], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                    }
                case .djMix:
                    Picker("Blend length", selection: $settings.mixBars) {
                        Text("8 bars").tag(0)
                        Text("16 bars").tag(16)
                        Text("32 bars").tag(32)
                    }
                    Toggle("Blend tracks whose tempos match (time-stretched, pitch kept)", isOn: $settings.matchTempo)
                }
            } footer: {
                Text(transitionFooter(settings.transition))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Resume long videos where you left off", isOn: $settings.resumeLongVideos)
            Toggle("Skip silence at the end of a track", isOn: $settings.skipEndSilence)
            Toggle("Keep the pitch when changing speed", isOn: $settings.keepPitch)
                .onChange(of: settings.keepPitch) { _, _ in model.player.applyKeepPitch() }
            Toggle("In audio mode, play the album version of a music video (YouTube Premium)", isOn: $settings.preferAlbumVersions)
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

private func transitionFooter(_ mode: TransitionMode) -> String {
    switch mode {
    case .off:
        return "Each track plays to its end and the next one starts."
    case .crossfade:
        return "The next track loads silently in the background and comes in while this one goes out, over a fixed time."
    case .djMix:
        return "Like a DJ, Encore listens for the beat and the bar. When two tracks' tempos match (Encore learns a track's tempo the first time it plays), the next one is blended in on the downbeat: it comes in low, the two swap on the beat halfway, and this one goes out. When tempos differ, any long overlap would clash: a track Encore has heard before drops in on its downbeat, and a new one comes in with a short two-bar swap. The mix lands where the music winds down, and with SponsorBlock on the next track starts where its music starts. Encore listens through the same audio permission as the visualisers."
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

private struct ConnectionSettings: View {
    @Environment(AppModel.self) private var model
    @State private var lbToken = ""
    @State private var lfKey = ""
    @State private var lfSecret = ""
    @State private var busy = false

    var body: some View {
        @Bindable var settings = model.settings
        let s = model.scrobbler
        Form {
            Section {
                if s.listenBrainzConnected {
                    LabeledContent("ListenBrainz", value: s.listenBrainzUser ?? "Connected")
                    Button("Disconnect ListenBrainz") { s.disconnectListenBrainz() }
                } else {
                    SecureField("ListenBrainz user token", text: $lbToken)
                    Button("Connect ListenBrainz") {
                        busy = true
                        Task { await s.connectListenBrainz(token: lbToken); busy = false; lbToken = "" }
                    }
                    .disabled(lbToken.isEmpty || busy)
                }
            } header: {
                Text("ListenBrainz")
            } footer: {
                Text("Copy your user token from listenbrainz.org/settings. Tracks count once they've played half their length or four minutes.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                if s.lastFMConnected {
                    LabeledContent("Last.fm", value: s.lastFMUser ?? "Connected")
                    Button("Disconnect Last.fm") { s.disconnectLastFM() }
                } else if s.lastFMPendingToken != nil {
                    Text("Allow Encore on the Last.fm page that opened, then:")
                    Button("I\u{2019}ve Allowed Encore") { Task { await s.finishLastFM() } }
                } else {
                    TextField("API key", text: $lfKey)
                    SecureField("Shared secret", text: $lfSecret)
                    Button("Connect Last.fm\u{2026}") {
                        busy = true
                        Task { await s.beginLastFM(key: lfKey, secret: lfSecret); busy = false }
                    }
                    .disabled(lfKey.isEmpty || lfSecret.isEmpty || busy)
                }
            } header: {
                Text("Last.fm")
            } footer: {
                Text("Last.fm needs an API account of your own: create one at last.fm/api/account/create, then paste its key and shared secret here. They're kept in your Keychain.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Show what\u{2019}s playing on Discord", isOn: $settings.discordPresence)
                    .onChange(of: settings.discordPresence) { _, _ in model.applyConnections() }
                TextField("Discord application ID", text: $settings.discordClientId)
                    .onSubmit { model.applyConnections() }
                    .onChange(of: settings.discordClientId) { _, _ in model.applyConnections() }
            } header: {
                Text("Discord")
            } footer: {
                Text("Create an application at discord.com/developers/applications and paste its Application ID. Its name is what Discord shows after \u{201C}Listening to\u{201D} (name it Encore). The Discord app has to be running.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if let error = s.lastError {
                Text(error).foregroundStyle(.red)
            }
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
