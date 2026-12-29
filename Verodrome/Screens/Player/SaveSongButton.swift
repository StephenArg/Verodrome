import SwiftUI
import VerodromeKit

/// Favorites and playlists on one button, for players with
/// `SettingsStore.combinesFavoriteAndPlaylists` on.
///
/// A plus while the song is neither a favorite nor in a playlist, and tapping it makes the
/// song a favorite there and then. Once it is either, the button is a check that opens the
/// playlist sheet, where a heart takes the favorite back.
///
/// Its own view so that only this icon observes the membership index, which publishes
/// several times while a change made in the sheet is being written.
struct SaveSongButton: View {
    /// The playing track's library record. Nil when the library doesn't hold it.
    let song: Song?
    var font: Font
    var onColor: Color
    var offColor: Color
    var size: CGSize
    let onFavorite: () -> Void
    let onOpenPlaylists: () -> Void

    @ObservedObject private var membership = PlaylistMembershipIndex.shared

    private var isSaved: Bool {
        guard let song else { return false }
        return song.isFavorite || membership.isInAnyPlaylist(songId: song.playableId)
    }

    var body: some View {
        let isSaved = isSaved
        Button {
            // Read at the tap: a quick second one can land before the button has redrawn.
            if self.isSaved { onOpenPlaylists() } else { onFavorite() }
        } label: {
            Image(systemName: isSaved ? "checkmark.circle.fill" : "plus.circle")
                .font(font)
                .foregroundStyle(isSaved ? onColor : offColor)
                .symbolRenderingMode(.monochrome)
                .contentTransition(.symbolEffect(.replace))
                // The index publishes outside any transaction, so without this the replace
                // transition above has nothing to animate with.
                .animation(.snappy, value: isSaved)
                .modifier(FavoritePop(
                    isFavorite: song?.isFavorite == true,
                    itemID: song?.playableId ?? "",
                    color: onColor
                ))
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSaved ? "Edit Favorite and Playlists" : "Add to Favorites")
    }
}
