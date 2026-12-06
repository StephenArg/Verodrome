import SwiftUI
import VerodromeKit

struct NowPlayingSettingsView: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Form {
            Section {
                Toggle("Show Rating Stars", isOn: $settings.showRatingStars)
                    .onChange(of: settings.showRatingStars) { _, _ in settings.save() }
                Toggle("Show Song Info", isOn: $settings.showSongInfo)
                    .onChange(of: settings.showSongInfo) { _, _ in settings.save() }
            } header: {
                Text("Under the Artwork")
            } footer: {
                Text("Both are also on the full-screen player's long-press menu.")
            }

            Section {
                Toggle("Show Lyrics Instead of Artwork", isOn: $settings.showLyricsInPlayer)
                    .onChange(of: settings.showLyricsInPlayer) { _, _ in settings.save() }
                Toggle("Load Lyrics When Available", isOn: $settings.showMiniLyrics)
                    .onChange(of: settings.showMiniLyrics) { _, _ in settings.save() }
                Toggle("Look Up Lyrics on LRCLIB", isOn: $settings.lrcLibLyricsEnabled)
                    .onChange(of: settings.lrcLibLyricsEnabled) { _, _ in settings.save() }
                Picker("Hold Artwork Before Lyrics", selection: $settings.lyricsArtworkHold) {
                    ForEach(LyricsArtworkHold.allCases) { hold in
                        Text(hold.label).tag(hold)
                    }
                }
                .onChange(of: settings.lyricsArtworkHold) { _, _ in settings.save() }
            } header: {
                Text("Lyrics")
            } footer: {
                Text("Turning off Load Lyrics When Available stops Verodrome from asking the server for lyrics at all. When the server has none, Look Up Lyrics on LRCLIB fetches them from lrclib.net and saves them for offline. Hold Artwork keeps the cover visible briefly on each track before lyrics fade in.")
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
    }
}
