import SwiftUI
import SwiftData
import VerodromeKit

struct AlbumDetailView: View {
    let albumID: String
    @Query private var albums: [Album]
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var downloadCenter = DownloadCenter.shared
    @Environment(\.colorScheme) private var colorScheme

    @ObservedObject private var tintResolver = ArtworkTintResolver.shared
    @State private var tracks: [Song] = []
    @State private var showPlaylistSelector = false
    @State private var artworkTint: ArtworkTint?
    @State private var selectedArtistID: String?
    @State private var isCheckingExplicit = false

    init(albumID: String) {
        self.albumID = albumID
        _albums = Query(filter: #Predicate<Album> { $0.compoundRemoteId == albumID })
    }

    /// Every track here shares the album's cover, so the color is stored against the
    /// album rather than the artwork it happens to use.
    private var tintKey: ArtworkTintKey { .album(albumID) }

    /// Same fill as the Play button — used for the back chevron and options glyph so
    /// the top bar belongs to the artwork the way the action buttons do.
    private var navigationTint: Color {
        (artworkTint ?? ArtworkTint(hue: 0, saturation: 0)).primaryButtonFill(for: colorScheme)
    }

    var body: some View {
        List {
            if let album = albums.first {
                Section {
                    DetailHeader(
                        title: album.title,
                        subtitle: album.displayArtist,
                        subtitleSuffix: album.year.flatMap { $0 > 0 ? " · \($0)" : nil } ?? "",
                        onArtistTap: album.artist.flatMap { artist in
                            let artistID = artist.compoundRemoteId
                            return {
                                if router.showFullPlayer {
                                    router.pushPlayer(.artist(artistID))
                                } else {
                                    selectedArtistID = artistID
                                }
                            }
                        },
                        artworkURL: album.coverID,
                        tintKey: tintKey,
                        showsExplicitBadge: album.hasExplicitTrack,
                        onPlay: { play(shuffle: false) },
                        onShuffle: { play(shuffle: true) },
                        accessory: { albumStatusBar(for: album) }
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }

                let discs = tracks.byDisc()
                if discs.showsDiscs {
                    ForEach(discs) { disc in
                        Section("Disc \(disc.number)") { trackRows(disc.songs) }
                    }
                } else {
                    Section("Tracks") { trackRows(tracks) }
                }
            }
        }
        .artworkTintedBackground(key: tintKey, token: albums.first?.coverID)
        .detailCollapsingNavTitle(albums.first?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .tint(navigationTint)
        .navigationDestination(item: $selectedArtistID) { artistID in
            ArtistDetailView(artistID: artistID)
        }
        .toolbar {
            if let album = albums.first {
                ToolbarItem(placement: .topBarTrailing) {
                    albumOptionsMenu(for: album)
                }
            }
        }
        .sheet(isPresented: $showPlaylistSelector) {
            PlaylistSelectorView(songs: tracks)
        }
        .task(
            id: ArtworkTintRequest(
                key: tintKey,
                token: albums.first?.coverID,
                revision: tintResolver.revision
            )
        ) {
            artworkTint = await tintResolver.tint(for: tintKey, token: albums.first?.coverID)
        }
        .task(id: albums.first?.compoundRemoteId) {
            guard let album = albums.first else { return }
            loadTracks(for: album)
            let syncer = try? await VerodromeKit.shared.ensureLibrarySyncer(forAccount: album.accountKey)
            try? await syncer?.sync(albumId: album.remoteId)
            if let album = albums.first {
                loadTracks(for: album)
            }
        }
        .onChange(of: settings.hideExplicitSongs) { _, _ in
            if let album = albums.first {
                loadTracks(for: album)
            }
        }
    }

    /// The rows of one disc, or of the whole album when there is only one.
    private func trackRows(_ songs: [Song]) -> some View {
        ForEach(Array(songs.enumerated()), id: \.element.compoundRemoteId) { index, song in
            Button { playSong(song, tracks: tracks) } label: {
                EntityRow(
                    title: song.title,
                    subtitle: song.displayArtist,
                    isPlaying: nowPlaying.currentItem?.playableId == song.playableId,
                    trailing: formatDuration(song.displayDuration),
                    trackNumber: song.track ?? (index + 1),
                    // Live from DownloadCenter — pending/active tracks spin,
                    // then flip to the downloaded glyph as each file lands.
                    downloadStatus: downloadCenter.status(
                        for: song.playableId,
                        isDownloaded: song.isDownloadedLocally
                    ),
                    isExplicit: song.isLyricsExplicit
                )
            }
            .buttonStyle(.plain)
            .songActions(song)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
    }

    // MARK: - Status bar

    private var downloadSummary: SongsDownloadSummary {
        SongsDownloadSummary(songs: tracks, center: downloadCenter)
    }

    /// Rating on the left, download state and favorite on the right — album-level
    /// counterparts of the controls the player shows for a single track.
    private func albumStatusBar(for album: Album) -> some View {
        HStack(spacing: 12) {
            RatingStarsView(rating: album.rating, starSize: 17, spacing: 6) { newRating in
                Task { try? await LibraryActions.shared.setRating(album: album, rating: newRating) }
            }

            Spacer(minLength: 0)

            Button {
                toggleAlbumDownload()
            } label: {
                DownloadStatusIcon(status: downloadSummary.status, size: 22, showsIdleAffordance: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(tracks.isEmpty)
            .accessibilityLabel(downloadActionTitle)

            Button {
                Task { try? await LibraryActions.shared.toggleFavorite(album: album) }
            } label: {
                FavoriteHeartIcon(
                    isFavorite: album.isFavorite,
                    itemID: album.remoteId,
                    font: .system(size: 22),
                    onColor: themeManager.accentColor,
                    offColor: .primary
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(album.isFavorite ? "Remove Album from Favorites" : "Add Album to Favorites")
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Options menu

    private func albumOptionsMenu(for album: Album) -> some View {
        Menu {
            Button {
                toggleAlbumDownload()
            } label: {
                Label(downloadActionTitle, systemImage: downloadActionSymbol)
            }
            .disabled(tracks.isEmpty)

            // Offered alongside "Download Remaining" so a half-downloaded album can be
            // cleared without first finishing it.
            if downloadSummary.isPartiallyDownloaded && !downloadSummary.isWorking {
                Button(role: .destructive) {
                    let songs = tracks
                    Task { await LibraryActions.shared.removeDownloads(songs: songs) }
                } label: {
                    Label("Remove Downloads", systemImage: "trash")
                }
            }

            Divider()

            Button {
                player.addToQueueTemporarily(
                    queueItems(for: tracks, albumArtworkId: albums.first?.coverID)
                )
            } label: {
                Label("Add to Queue", systemImage: "text.append")
            }
            .disabled(tracks.isEmpty)

            Button {
                showPlaylistSelector = true
            } label: {
                Label("Add to Playlist", systemImage: "text.badge.plus")
            }
            .disabled(tracks.isEmpty)

            ShareMenuButton(
                subject: ShareSubject(
                    resourceType: .album,
                    resourceIds: [album.remoteId],
                    accountKey: album.accountKey,
                    title: album.title,
                    subtitle: album.displayArtist,
                    artwork: album.coverID.map { ArtworkRef(id: $0, kind: .album) }
                )
            )

            Divider()

            Button {
                let songs = tracks
                Task { await checkLyricsForExplicit(songs) }
            } label: {
                Label(
                    isCheckingExplicit ? "Checking Lyrics…" : "Check Lyrics for Explicit",
                    systemImage: "exclamationmark.bubble"
                )
            }
            .disabled(tracks.isEmpty || isCheckingExplicit || !settings.explicitDetectionEnabled)

            Button {
                let token = album.coverID
                Task { await tintResolver.refresh(key: tintKey, token: token) }
            } label: {
                Label("Refresh Background Color", systemImage: "eyedropper")
            }
        } label: {
            // Plain ellipsis (same glyph as the player). Centered in the toolbar hit
            // target so it doesn't sit off to one side of the circular chrome, and
            // left untinted here so it inherits `navigationTint` with the back chevron.
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More options")
    }

    private var downloadActionTitle: String {
        let summary = downloadSummary
        if summary.isWorking { return "Cancel Downloads" }
        if summary.isWaiting { return "Cancel Downloads" }
        if summary.isFullyDownloaded { return "Remove Downloads" }
        if summary.isPartiallyDownloaded { return "Download Remaining (\(summary.remaining))" }
        return "Download All"
    }

    private var downloadActionSymbol: String {
        let summary = downloadSummary
        if summary.isWorking || summary.isWaiting { return "stop.circle" }
        if summary.isFullyDownloaded { return "trash" }
        return "arrow.down.circle"
    }

    private func toggleAlbumDownload() {
        let songs = tracks
        let summary = downloadSummary
        Task {
            if summary.isWorking || summary.isWaiting {
                await LibraryActions.shared.cancelDownloads(songs: songs)
            } else if summary.isFullyDownloaded {
                await LibraryActions.shared.removeDownloads(songs: songs)
            } else {
                await LibraryActions.shared.downloadRemaining(songs: songs)
            }
        }
    }

    private func checkLyricsForExplicit(_ songs: [Song]) async {
        isCheckingExplicit = true
        defer { isCheckingExplicit = false }
        let result = await LyricsExplicitScanner.scanAlbum(songs: songs)
        if let album = albums.first {
            loadTracks(for: album)
        }
        if result.total == 0 {
            ActionToast.show("No tracks to check.")
        } else if result.markedExplicit == 0 {
            ActionToast.show("No explicit lyrics found.")
        } else {
            let noun = result.markedExplicit == 1 ? "track" : "tracks"
            ActionToast.show("\(result.markedExplicit) \(noun) marked explicit.")
        }
    }

    // MARK: - Playback

    private func loadTracks(for album: Album) {
        tracks = CollectionSongs.shown(album.songs.inAlbumOrder())
    }

    private func play(shuffle: Bool) {
        guard let album = albums.first else { return }
        let items = queueItems(for: tracks, albumArtworkId: album.coverID)

        if items.isEmpty {
            Task {
                let items = await CollectionSongs.queueItems(of: album)
                loadTracks(for: album)
                guard !items.isEmpty else {
                    PlayTrace.error("no tracks after sync")
                    return
                }
                startAlbumQueue(items: items, shuffle: shuffle)
                router.openPlayer()
            }
            return
        }

        startAlbumQueue(items: items, shuffle: shuffle)
        router.openPlayer()
    }

    private func playSong(_ song: Song, tracks: [Song]) {
        let albumArt = albums.first?.coverID
        let items = queueItems(for: tracks, albumArtworkId: albumArt)
        let index = tracks.firstIndex(where: { $0.compoundRemoteId == song.compoundRemoteId }) ?? 0
        startAlbumQueue(items: items, startAt: index)
    }

    private func startAlbumQueue(items: [QueueItem], startAt: Int? = nil, shuffle: Bool? = nil) {
        guard let album = albums.first else { return }
        RecentQueueStore.shared.record(album: album)
        player.play(items: items, startAt: startAt, shuffle: shuffle, origin: .album(album.title))
    }

    private func queueItems(for tracks: [Song], albumArtworkId: String?) -> [QueueItem] {
        tracks.map { QueueItem.from($0, albumArtworkId: albumArtworkId) }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}