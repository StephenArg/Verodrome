import SwiftUI
import VerodromeKit

/// Which buttons the full-screen player's bottom row has, in what order, and which details
/// show around the song.
struct PlayerEditorView: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        List {
            Section {
                ForEach(settings.playerLayout.buttons) { button in
                    Label(button.title, systemImage: button.systemImage)
                }
                .onMove { from, to in
                    edit { $0.move(fromOffsets: from, toOffset: to) }
                }
                .onDelete { offsets in
                    edit { $0.remove(atOffsets: offsets) }
                }
            } header: {
                Text("Bottom Row")
            } footer: {
                Text("Drag to reorder. The first button is on the left. With fewer buttons, the icons are larger and spread across the row.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .verodromePlainRow()

            if !settings.playerLayout.hiddenButtons.isEmpty {
                Section {
                    // Its own identity, not the button's: with a shared one the list moves
                    // the row up into Bottom Row as it is, and it arrives without the remove
                    // and drag controls.
                    ForEach(settings.playerLayout.hiddenButtons, id: \.hiddenRowID) { button in
                        Button {
                            edit { $0.append(button) }
                        } label: {
                            Label(button.title, systemImage: button.systemImage)
                        }
                    }
                } header: {
                    Text("Hidden Buttons")
                } footer: {
                    Text("Tap a button to put it back. Hidden ones stay available in the player's ••• menu, except AirPlay, which is in Control Center.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .verodromePlainRow()
            }

            Section {
                Toggle(
                    settings.combinesFavoriteAndPlaylists ? "Heart and + Button" : "Heart Button",
                    isOn: $settings.playerLayout.showsFavorite
                )
                Toggle("Rating Stars", isOn: $settings.showRatingStars)
                Toggle("Song Info", isOn: $settings.showSongInfo)
                Toggle("Artist", isOn: $settings.playerLayout.showsArtist)
                Toggle("Album Title", isOn: $settings.playerLayout.showsAlbum)
                Toggle("Download and Explicit Icons", isOn: $settings.playerLayout.showsBadges)
            } header: {
                Text("Song Details")
            } footer: {
                Text("Song Info is the file type and quality. The artwork grows into the room that hidden details leave.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .verodromePlainRow()
        }
        .verodromePlainList()
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Customize Player")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settings.playerLayout) { _, _ in settings.save() }
        .onChange(of: settings.showRatingStars) { _, _ in settings.save() }
        .onChange(of: settings.showSongInfo) { _, _ in settings.save() }
    }

    private func edit(_ change: (inout [PlayerButton]) -> Void) {
        var buttons = settings.playerLayout.buttons
        change(&buttons)
        settings.playerLayout.setButtons(buttons)
    }
}

private extension PlayerButton {
    var hiddenRowID: String { "hidden.\(rawValue)" }
}
