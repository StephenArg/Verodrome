import SwiftUI
import VerodromeKit

struct NowPlayingSettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    /// Color of the cover playing now, for the animation stills.
    @State private var coverColor: ArtworkHighlight?

    var body: some View {
        Form {
            Section {
                NavigationLink("Customize Player") { PlayerEditorView() }
            } header: {
                Text("Buttons and Details")
            } footer: {
                Text("Reorder or hide the buttons in the full-screen player's bottom row, and choose whether the heart, rating stars, song info and other details show.")
            }

            Section {
                Toggle("Combine Heart and + Buttons", isOn: Binding(
                    get: { settings.combinesFavoriteAndPlaylists },
                    set: { settings.setCombinesFavoriteAndPlaylists($0) }
                ))
                    .onChange(of: settings.combinesFavoriteAndPlaylists) { _, _ in settings.save() }
            } header: {
                Text("Favorites and Playlists")
            } footer: {
                Text("Puts one + button where the heart is, and a sleep timer button where the + was. Tap + to make the song a favorite right away. It turns into a checkmark, which opens your playlists and the heart. The checkmark shows on any song that is a favorite or in a playlist. The mini player's + works the same way.")
            }

            Section {
                Toggle("Show Lyrics Instead of Artwork", isOn: $settings.showLyricsInPlayer)
                    .onChange(of: settings.showLyricsInPlayer) { _, _ in settings.save() }
                Toggle("Load Lyrics When Available", isOn: $settings.showMiniLyrics)
                    .onChange(of: settings.showMiniLyrics) { _, _ in settings.save() }
                Toggle("Look Up Lyrics on LRCLIB", isOn: $settings.lrcLibLyricsEnabled)
                    .onChange(of: settings.lrcLibLyricsEnabled) { _, _ in settings.save() }
                Toggle("Word-by-Word Lyrics", isOn: $settings.wordByWordLyricsEnabled)
                    .onChange(of: settings.wordByWordLyricsEnabled) { _, _ in settings.save() }
                Picker("Hold Artwork Before Lyrics", selection: $settings.lyricsArtworkHold) {
                    ForEach(LyricsArtworkHold.allCases) { hold in
                        Text(hold.label).tag(hold)
                    }
                }
                .onChange(of: settings.lyricsArtworkHold) { _, _ in settings.save() }
            } header: {
                Text("Lyrics")
            } footer: {
                Text("Turning off Load Lyrics When Available stops Verodrome from asking the server for lyrics at all. When the server has none, Look Up Lyrics on LRCLIB fetches them from lrclib.net and saves them for offline. Word-by-Word Lyrics lights up each word as it is sung, for songs whose lyrics on your server include word timing. Hold Artwork keeps the cover visible briefly on each track before lyrics fade in.")
            }

            Section {
                Toggle("Show Sound Animations", isOn: $settings.visualizer.isEnabled)
                if settings.visualizer.isEnabled {
                    Picker("Show", selection: $settings.visualizer.placement) {
                        ForEach(VisualizerPlacement.allCases) { placement in
                            Text(placement.label).tag(placement)
                        }
                    }
                    Picker("Color", selection: $settings.visualizer.colorMode) {
                        ForEach(VisualizerColorMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    if settings.visualizer.colorMode == .single {
                        ColorPicker("Animation Color", selection: visualizerColorBinding, supportsOpacity: false)
                    }
                    ForEach(VisualizerStyle.allCases) { style in
                        visualizerStyleRow(style)
                    }
                }
            } header: {
                Text("Sound Animation")
            } footer: {
                Text(visualizerFooter)
            }
            .onChange(of: settings.visualizer) { _, _ in settings.save() }

            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    NavigationLink { ListeningScreenSettingsView() } label: {
                        LabeledContent("Listening Screens", value: settings.listeningScreens.isEnabled ? "On" : "Off")
                    }
                } footer: {
                    Text("Full-screen views with the song and the time, for when music plays and you leave your iPhone alone or turn it sideways.")
                }
            }

            Section {
                Toggle("Mini Skips", isOn: $settings.miniSkipEnabled)
                    .onChange(of: settings.miniSkipEnabled) { _, _ in settings.save() }
                if settings.miniSkipEnabled {
                    Picker("Interval", selection: $settings.miniSkipInterval) {
                        ForEach(MiniSkipInterval.allCases) { interval in
                            Text(interval.label).tag(interval)
                        }
                    }
                    .onChange(of: settings.miniSkipInterval) { _, _ in settings.save() }
                }
            } header: {
                Text("Skip Buttons")
            } footer: {
                Text("Tap skip to change tracks. When on, hold skip to jump by the interval, with a short play at each stop. Hold the left or right side of the artwork or lyrics for half or double speed. Swipe the artwork to change tracks. Turn this off to hold skip for speed instead of interval jumps.")
            }

            Section {
                Toggle("Match Background to Artwork", isOn: $settings.changingColorsInPlayer)
                    .onChange(of: settings.changingColorsInPlayer) { _, _ in settings.save() }
            } header: {
                Text("Background")
            } footer: {
                Text("Tints the full-screen player and the mini player with the current cover's colors.")
            }
        }
        .verodromePlainList()
        .navigationTitle("Now Playing")
        .task(id: nowPlaying.currentItem?.artworkId) {
            let token = nowPlaying.currentItem?.artworkId
            guard let token, !token.isEmpty else {
                coverColor = nil
                return
            }
            let color = await ArtworkTintResolver.shared.highlight(for: token)
            if !Task.isCancelled { coverColor = color }
        }
    }

    /// With nothing playing there is no cover to match, so the app's accent color stands in.
    private var visualizerPalette: VisualizerPalette {
        let palette = VisualizerPalette(settings: settings.visualizer, accent: themeManager.accentColor)
        guard palette.kind == .artwork else { return palette }
        return coverColor.map(palette.matching)
            ?? VisualizerPalette(kind: .single(VisualizerPalette.visible(themeManager.accentColor)))
    }

    /// The one color the animation is drawn in. Until the user picks, it is the app's
    /// accent color.
    private var visualizerColorBinding: Binding<Color> {
        Binding(
            get: { settings.visualizer.colorHex.flatMap { Color(hex: $0) } ?? themeManager.accentColor },
            set: { settings.visualizer.colorHex = $0.hexString }
        )
    }

    private var visualizerFooter: String {
        guard settings.visualizer.isEnabled else {
            return "Draws an animation that moves with the music in the full-screen player."
        }
        var pick = "Each track gets one of the animations you leave selected. At least one stays selected."
        if settings.visualizer.colorMode == .artwork {
            pick += " Match Artwork draws it in the color from the cover that stands out most."
        }
        switch settings.visualizer.placement {
        case .doubleTap:
            return "Double tap the artwork to switch between it and the animation. Double tapping lyrics also brings up the animation; use the lyrics button to open lyrics. \(pick)"
        case .replaceArtwork:
            return "The animation always takes the artwork's place, and double tap opens lyrics as usual. \(pick)"
        }
    }

    /// One animation the user can leave in or take out of the mix. The last one left
    /// selected can't be taken out.
    private func visualizerStyleRow(_ style: VisualizerStyle) -> some View {
        let isOn = settings.visualizer.styles.contains(style)
        let isLocked = isOn && !settings.visualizer.canDisable(style)
        return Button {
            settings.visualizer.setStyle(style, enabled: !isOn)
        } label: {
            HStack(spacing: 12) {
                VisualizerStylePreview(style: style, palette: visualizerPalette)
                VStack(alignment: .leading, spacing: 2) {
                    Text(style.label)
                        .foregroundStyle(.primary)
                    Text(style.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .opacity(isLocked ? 0.45 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(style.label), \(style.detail)")
        .accessibilityValue(isOn ? "Selected" : "Not selected")
        .accessibilityHint(isLocked ? "The only animation selected. Select another to turn this one off." : "")
    }
}
