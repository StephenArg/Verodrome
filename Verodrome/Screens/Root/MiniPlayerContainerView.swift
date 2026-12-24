import SwiftData
import SwiftUI
import VerodromeKit

/// Compact now-playing card: a rounded slab in the cover's own color, with the playback
/// line along its foot. It rests on the tab row on iPhone and floats over the split view
/// on iPad.
///
/// Tap it, or swipe up, for the full player. A sideways swipe changes track.
struct MiniPlayerBar: View {
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var tintResolver = ArtworkTintResolver.shared

    @State private var tint: ArtworkTint?
    /// How far the title has been dragged sideways toward a skip.
    @State private var dragOffset: CGFloat = 0
    /// The library's record of the playing track, which playlists are edited through.
    /// Nil for anything that isn't a library song.
    @State private var song: Song?
    /// Set to present the playlist sheet.
    @State private var playlistSheetSong: Song?

    static let minHeight: CGFloat = 56
    private static let cornerRadius: CGFloat = 10
    private static let edgeInset: CGFloat = 8
    /// Sideways travel that commits a skip; a quick flick counts from less.
    private static let skipDistance: CGFloat = 56
    /// How far up the screen the playlist sheet opens from here: about a third, so the
    /// page behind stays mostly in view.
    private static let playlistSheetFraction: CGFloat = 1.0 / 3.0

    var body: some View {
        if let item = nowPlaying.currentItem {
            card(for: item)
                .task(id: tintLookup(for: item)) { await loadTint(for: item) }
                .task(id: item.id) { song = resolveSong(for: item) }
                // A track played before its library row had synced resolves later.
                .onReceive(NotificationCenter.default.publisher(for: .songMetadataRefreshed)) { note in
                    guard song == nil, note.object as? String == item.playableId else { return }
                    song = resolveSong(for: item)
                }
                // Out here, past the card's forced dark appearance, so the sheet follows
                // the app's own.
                .sheet(item: $playlistSheetSong) { song in
                    AddToPlaylistSheet(song: song, compactFraction: Self.playlistSheetFraction)
                        // A short sheet is see-through by default, and this one sits right
                        // on top of the card: its color bled up through the rows.
                        .presentationBackground(Color(uiColor: .systemGroupedBackground))
                }
        }
    }

    private func card(for item: QueueItem) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                artwork(for: item)
                titles(for: item)
                    .offset(x: dragOffset)
                    .opacity(1 - min(abs(dragOffset) / 140, 0.7))
                    // minWidth 0 lets the column shrink so MarqueeText gets a real
                    // bounded width instead of expanding past the trailing controls.
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // A tap gesture, not a Button: a Button still fires when the finger lifts
            // inside it after a sideways drag, which would open the player on every skip.
            .onTapGesture(perform: openPlayer)
            .gesture(swipe(for: item))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityTitle(for: item))
            .accessibilityHint("Opens the player")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, openPlayer)

            AirPlayRoutePicker(tint: .white)
                .frame(width: 28, height: 28)
                .padding(.horizontal, 8)
                .accessibilityLabel("Audio output")

            // Radio and podcasts have no playlists to go in, so they get no button.
            if item.kind == .song, !item.isLiveStream {
                Group {
                    // Both look the song up again rather than read `song`, which still
                    // holds the last track for a moment after a skip.
                    if settings.combinesFavoriteAndPlaylists {
                        SaveSongButton(
                            song: song,
                            font: .title3.weight(.medium),
                            onColor: .white,
                            offColor: .white,
                            size: CGSize(width: 40, height: 44),
                            onFavorite: {
                                guard let song = resolveSong(for: item) else { return }
                                Task { await ActionToast.addFavorite(song: song) }
                            },
                            onOpenPlaylists: { playlistSheetSong = resolveSong(for: item) }
                        )
                    } else {
                        MiniPlayerPlaylistButton(songId: item.playableId) {
                            playlistSheetSong = resolveSong(for: item)
                        }
                    }
                }
                // A song the library doesn't hold can't be added to anything.
                .disabled(song == nil)
                .opacity(song == nil ? 0.4 : 1)
            }

            Button {
                player.playPause()
            } label: {
                Image(systemName: nowPlaying.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(nowPlaying.isPlaying ? "Pause" : "Play")
        }
        .foregroundStyle(.white)
        .padding(.leading, Self.edgeInset)
        .padding(.trailing, 4)
        .frame(minHeight: Self.minHeight)
        .background(fill)
        .overlay(alignment: .bottom) {
            if !item.isLiveStream {
                MiniPlayerProgressLine()
                    .padding(.horizontal, Self.edgeInset)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        // The card is a deep color in either appearance, so everything on it is drawn
        // as it would be in dark mode.
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.18), radius: 10, y: 3)
    }

    private func artwork(for item: QueueItem) -> some View {
        ArtworkView.thumbnail(
            item.artworkId,
            symbol: item.kind == .radio ? "dot.radiowaves.left.and.right" : "music.note"
        )
        .frame(width: 40, height: 40)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .padding(.vertical, 8)
        .animation(.easeInOut(duration: 0.25), value: item.id)
    }

    private func titles(for item: QueueItem) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            MarqueeText(
                text: item.title,
                font: .subheadline.weight(.semibold),
                speed: 26,
                fitAlignment: .leading
            )

            // Only one subtitle line fits, so a stall takes precedence over the artist
            // name while it lasts.
            Group {
                if player.statusMessage.isEmpty {
                    Text(item.artist ?? "")
                        .truncationMode(.tail)
                } else {
                    Label(player.statusMessage, systemImage: "wifi.exclamationmark")
                }
            }
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.72))
            .lineLimit(1)
        }
        .animation(.easeInOut(duration: 0.2), value: item.id)
    }

    private func accessibilityTitle(for item: QueueItem) -> String {
        guard let artist = item.artist, !artist.isEmpty else { return item.title }
        return "\(item.title), \(artist)"
    }

    // MARK: - Gestures

    private func swipe(for item: QueueItem) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                let travel = value.translation
                // A live stream has no next or previous to slide toward.
                guard !item.isLiveStream, abs(travel.width) > abs(travel.height) else { return }
                dragOffset = travel.width * 0.7
            }
            .onEnded { value in
                let travel = value.translation
                let sideways = abs(travel.width) > abs(travel.height)
                let flicked = abs(value.predictedEndTranslation.width) >= Self.skipDistance * 3
                if sideways, !item.isLiveStream, abs(travel.width) >= Self.skipDistance || flicked {
                    Haptics.impact(.light)
                    if travel.width < 0 {
                        player.skipForward()
                    } else {
                        player.skipToPreviousTrack()
                    }
                } else if !sideways, travel.height < -24 {
                    openPlayer()
                }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { dragOffset = 0 }
            }
    }

    private func openPlayer() {
        router.openPlayer()
    }

    // MARK: - Color

    private var fill: Color {
        (tint ?? ArtworkTint(hue: 0, saturation: 0)).miniPlayerFill(for: colorScheme)
    }

    /// What the color lookup depends on. The setting is part of it so that turning it
    /// back on samples a cover that was skipped while it was off.
    private struct TintLookup: Equatable {
        let playableId: String
        let token: String?
        let revision: Int
    }

    private func tintLookup(for item: QueueItem) -> TintLookup {
        TintLookup(
            playableId: item.playableId,
            token: settings.changingColorsInPlayer ? item.artworkId : nil,
            revision: tintResolver.revision
        )
    }

    private func loadTint(for item: QueueItem) async {
        guard settings.changingColorsInPlayer else {
            withAnimation(.easeOut(duration: 0.4)) { tint = nil }
            return
        }
        let resolved = await tintResolver.tint(for: tintKey(for: item), token: item.artworkId)
        // The track can change while the cover is still being read; without this the
        // previous album's color wins the race and stays on the card.
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.4)) { tint = resolved }
    }

    /// The key the full player stores its color under (album, then artist), so one
    /// sampled color serves both and a refresh clears both.
    private func tintKey(for item: QueueItem) -> ArtworkTintKey? {
        guard let song = resolveSong(for: item) else { return nil }
        if let albumId = song.album?.compoundRemoteId { return .album(albumId) }
        if let artistId = song.artist?.compoundRemoteId { return .artist(artistId) }
        return nil
    }

    private func resolveSong(for item: QueueItem) -> Song? {
        guard item.kind == .song,
              let account = try? VerodromeKit.shared.activeAccount()
        else { return nil }
        return try? VerodromeKit.shared.repository()?.resolveSong(remoteId: item.playableId, account: account)
    }
}

/// Plus when the track is in no playlist, a filled check when it is in at least one.
///
/// Its own view so that only this icon observes the membership index, which publishes
/// several times while a change made in the sheet is being written. That is also what
/// keeps it live: taking the song out of its last playlist turns the check back to a plus.
private struct MiniPlayerPlaylistButton: View {
    let songId: String
    let action: () -> Void

    @ObservedObject private var membership = PlaylistMembershipIndex.shared

    var body: some View {
        let isInAnyPlaylist = membership.isInAnyPlaylist(songId: songId)
        Button(action: action) {
            // White either way: the app's accent color can't be trusted to show up on a
            // card that takes its color from the cover.
            Image(systemName: isInAnyPlaylist ? "checkmark.circle.fill" : "plus.circle")
                .font(.title3.weight(.medium))
                .symbolRenderingMode(.monochrome)
                .contentTransition(.symbolEffect(.replace))
                // The index publishes outside any transaction, so without this the replace
                // transition above has nothing to animate with.
                .animation(.snappy, value: isInAnyPlaylist)
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isInAnyPlaylist ? "Edit Playlists" : "Add to Playlist")
    }
}

/// Playback position along the card's foot. Its own view so the once-a-tick progress
/// publish redraws this line and not the whole card.
private struct MiniPlayerProgressLine: View {
    @EnvironmentObject private var progress: PlayerProgressModel

    var body: some View {
        if progress.duration > 0 {
            GeometryReader { geo in
                let fraction = min(max(progress.currentTime / progress.duration, 0), 1)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.28))

                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(geo.size.width * fraction, 2))
                }
                .animation(nil, value: fraction)
            }
            .frame(height: 2)
            .accessibilityHidden(true)
        }
    }
}

/// Floating host used on iPad, where there is no tab row for the card to rest on.
/// Animates appear/disappear smoothly.
struct MiniPlayerContainerView: View {
    @EnvironmentObject private var nowPlaying: NowPlayingModel

    var body: some View {
        VStack(spacing: 0) {
            QueueResumeSlot()
                .padding(.horizontal, 12)

            MiniPlayerBar()
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .transition(
                    .asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.96, anchor: .bottom)),
                        removal: .move(edge: .bottom).combined(with: .opacity)
                    )
                )
                .animation(
                    .spring(response: 0.42, dampingFraction: 0.84),
                    value: nowPlaying.currentItem?.id
                )
        }
    }
}
