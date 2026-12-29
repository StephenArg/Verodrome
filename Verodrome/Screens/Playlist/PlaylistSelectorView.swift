import SwiftUI
import SwiftData
import VerodromeKit

/// Picks a playlist for some songs and adds them to it.
struct PlaylistSelectorView: View {
    /// Asked for when it is needed: the state behind it can change together with what
    /// presents this sheet, and the sheet would be handed the songs from before.
    private let songs: () -> [Song]
    @Query(sort: \Playlist.sortName) private var allPlaylists: [Playlist]
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    init(songs: @autoclosure @escaping () -> [Song]) {
        self.songs = songs
    }

    /// Same filter and order as `PlaylistMembershipView`: smart / read-only playlists
    /// can't accept adds, so offering them here only sets up a server rejection. Neither can
    /// the playlists of an account that has none of the songs.
    private var playlists: [Playlist] {
        let accounts = Set(songs().map(\.accountKey))
        let rejected = LibraryActions.shared.playlistsRejectedByServer
        let editable = allPlaylists.filter {
            accounts.contains($0.accountKey)
                && $0.isEditable
                && !$0.isSmart
                && !rejected.contains($0.scopedId)
        }
        return PlaylistListOrder.ordered(editable, by: settings.librarySort.playlists)
    }

    var body: some View {
        NavigationStack {
            List {
                if playlists.isEmpty {
                    Text("No playlists you can edit.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                ForEach(playlists) { playlist in
                    Button {
                        let songs = songs()
                        Task { await ActionToast.add(songs, to: playlist) }
                        dismiss()
                    } label: {
                        EntityRow(
                            title: playlist.name,
                            subtitle: AccountLabels.current.subtitle("\(playlist.songCount) songs", account: playlist.accountKey),
                            artworkURL: playlist.displayCoverID,
                            symbol: "music.note.house.fill",
                            isFavorite: playlist.isFavorite
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Add to Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
