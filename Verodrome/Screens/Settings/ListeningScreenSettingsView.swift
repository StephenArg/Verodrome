import SwiftUI
import VerodromeKit

struct ListeningScreenSettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    /// Color of the cover playing now, for the pictures.
    @State private var coverColor: ArtworkHighlight?

    var body: some View {
        Form {
            Section {
                Toggle("Show Listening Screens", isOn: $settings.listeningScreens.isEnabled)
            } footer: {
                Text("While music plays in the full-screen player and you leave your iPhone alone, a listening screen takes over with the song and the time. Tap it to go back. It stays away while lyrics are showing.")
            }

            if settings.listeningScreens.isEnabled {
                Section {
                    ForEach(ListeningScreen.allCases) { row($0, sideways: false) }
                } header: {
                    Text(settings.listeningScreens.separatesSideways ? "Upright" : "Screens")
                } footer: {
                    Text("Select one to always see that one, or several to go through them in turn.")
                }

                Section {
                    Toggle("Choose Separately for Sideways", isOn: $settings.listeningScreens.separatesSideways.animation())
                    if settings.listeningScreens.separatesSideways {
                        ForEach(ListeningScreen.allCases) { row($0, sideways: true) }
                    }
                } header: {
                    Text("Sideways")
                } footer: {
                    Text("Every screen has a second layout for an iPhone on its side.")
                }

                Section {
                    Picker("Change Screen", selection: $settings.listeningScreens.change) {
                        ForEach(ListeningScreenChange.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Appear After", selection: $settings.listeningScreens.delay) {
                        ForEach(ListeningScreenDelay.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Appear When Turned Sideways", isOn: $settings.listeningScreens.opensWhenTurned)
                    Picker("Keep Screen On", selection: $settings.listeningScreens.wake) {
                        ForEach(ListeningScreenWake.allCases) { Text($0.label).tag($0) }
                    }
                } header: {
                    Text("Timing")
                } footer: {
                    Text("Automatic keeps the screen on while your iPhone charges, and for up to 10 minutes on battery. In Low Power Mode it only does so while charging. Turning sideways needs Portrait Orientation Lock to be off in Control Center.")
                }
            }
        }
        .verodromePlainList()
        .navigationTitle("Listening Screens")
        .onChange(of: settings.listeningScreens) { _, _ in settings.save() }
        .task(id: nowPlaying.currentItem?.artworkId) {
            guard let token = nowPlaying.currentItem?.artworkId, !token.isEmpty else {
                coverColor = nil
                return
            }
            let color = await ArtworkTintResolver.shared.highlight(for: token)
            if !Task.isCancelled { coverColor = color }
        }
    }

    /// One screen to leave in or take out. The last one left selected can't be taken out.
    private func row(_ screen: ListeningScreen, sideways: Bool) -> some View {
        let choices = settings.listeningScreens
        let isOn = choices.selection(sideways: sideways).contains(screen)
        let isLocked = isOn && !choices.canDisable(screen, sideways: sideways)
        return Button {
            settings.listeningScreens.setScreen(screen, enabled: !isOn, sideways: sideways)
        } label: {
            HStack(spacing: 14) {
                picture(screen, sideways: sideways)
                VStack(alignment: .leading, spacing: 2) {
                    Text(screen.label)
                        .foregroundStyle(.primary)
                    Text(screen.detail)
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
        .accessibilityLabel("\(screen.label), \(screen.detail)")
        .accessibilityValue(isOn ? "Selected" : "Not selected")
        .accessibilityHint(isLocked ? "The only screen selected. Select another to turn this one off." : "")
    }

    private func picture(_ screen: ListeningScreen, sideways: Bool) -> some View {
        let ink = coverColor.map { Color(red: $0.red, green: $0.green, blue: $0.blue) }
            ?? VisualizerPalette.visible(themeManager.accentColor)
        return ListeningScreenView(
            screen: screen,
            track: nowPlaying.currentItem.map(ListeningTrack.init) ?? ListeningTrack(title: "Song Title", artist: "Artist"),
            ink: ink,
            animation: VisualizerStyle.allCases.first(where: settings.visualizer.styles.contains) ?? .bars,
            palette: VisualizerPalette(kind: .single(ink)),
            size: sideways ? CGSize(width: 104, height: 48) : CGSize(width: 48, height: 104),
            isStill: true
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.primary.opacity(0.12)))
        .accessibilityHidden(true)
    }
}
