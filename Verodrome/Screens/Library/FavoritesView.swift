import SwiftUI
import SwiftData
import VerodromeKit

struct FavoritesView: View {
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    @EnvironmentObject private var librarySync: LibrarySyncCoordinator
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var player: PlayerViewModel
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var scope = LibraryScope.shared
    @ObservedObject private var downloadCenter = DownloadCenter.shared

    @State private var albumRows: [LibraryRowSnapshot] = []
    @State private var songRows: [LibraryRowSnapshot] = []
    @State private var selectedAlbumId: String?

    var body: some View {
        List {
            if !albumRows.isEmpty {
                Section("Albums") {
                    ForEach(albumRows) { row in
                        Button { selectedAlbumId = row.id } label: {
                            EntityRow(
                                title: row.title,
                                subtitle: row.subtitle,
                                artworkURL: row.artworkToken,
                                downloadStatus: albumDownloadStatus(for: row),
                                isExplicit: row.isExplicit
                            )
                        }
                        .buttonStyle(.plain)
                        .verodromePlainRow()
                    }
                }
            }

            Section("Songs") {
                if songRows.isEmpty && albumRows.isEmpty {
                    Text("Mark items as favorites to see them here.")
                        .foregroundStyle(.secondary)
                        .verodromePlainRow()
                } else {
                    ForEach(songRows) { row in
                        Button { play(row) } label: {
                            EntityRow(
                                title: row.title,
                                subtitle: row.subtitle,
                                artworkURL: row.artworkToken,
                                isPlaying: nowPlaying.isCurrent(row.playableId),
                                isExplicit: row.isExplicit
                            )
                        }
                        .buttonStyle(.plain)
                        .songActions(compoundRemoteId: row.id)
                        .verodromePlainRow()
                    }
                }
            }
        }
        .verodromePlainList()
        .navigationTitle("Favorites")
        .navigationDestination(item: $selectedAlbumId) { AlbumDetailView(albumID: $0) }
        // One trigger, not two: a plain `.task` alongside `.task(id:)` runs the
        // whole fetch twice on appear.
        .task(id: ReloadKey(
            isSyncing: librarySync.isSyncing,
            hidesExplicit: settings.hideExplicitSongs,
            accounts: scope.filter
        )) {
            await reload()
        }
    }

    private struct ReloadKey: Equatable {
        let isSyncing: Bool
        let hidesExplicit: Bool
        let accounts: LibraryFilter
    }

    /// The favorites as a queue, from the tapped song on through the rest of the list.
    private func play(_ row: LibraryRowSnapshot) {
        let ids = Set(songRows.map(\.id))
        let songs = (try? modelContext.fetch(
            FetchDescriptor<Song>(predicate: #Predicate<Song> { ids.contains($0.compoundRemoteId) })
        )) ?? []
        let byId = Dictionary(songs.map { ($0.compoundRemoteId, $0) }, uniquingKeysWith: { first, _ in first })
        let queued = songRows.compactMap { byId[$0.id] }
        guard let index = queued.firstIndex(where: { $0.compoundRemoteId == row.id }) else { return }
        player.play(items: queued.map(QueueItem.from), startAt: index, shuffle: false, origin: .song(row.title))
    }

    private func reload() async {
        await AlbumExplicitTrackSync.backfillIfNeeded()
        let built = await Self.fetch(hideExplicit: settings.hideExplicitSongs)
        guard !Task.isCancelled else { return }
        albumRows = built.albums
        songRows = built.songs
    }

    private static func fetch(hideExplicit: Bool) async -> (albums: [LibraryRowSnapshot], songs: [LibraryRowSnapshot]) {
        do {
            return try await PersistentStorage.shared.backgroundActor.perform { context in
                let filter = LibraryScope.current
                let albums = try filter.fetch(
                    FetchDescriptor<Album>(
                        predicate: #Predicate<Album> { $0.isFavorite == true },
                        sortBy: [SortDescriptor(\Album.sortTitle)]
                    ),
                    in: context
                )
                let albumRows = albums.map { album -> LibraryRowSnapshot in
                    let songs = album.songs.listed
                    return LibraryRowSnapshot(
                        id: album.compoundRemoteId,
                        sectionKey: album.title.sectionInitial,
                        title: album.title,
                        subtitle: album.displayArtist,
                        artworkToken: album.coverID,
                        isExplicit: album.hasExplicitTrack,
                        songIds: songs.map(\.playableId),
                        downloadedSongIds: Set(songs.compactMap { $0.relFilePath != nil ? $0.playableId : nil }),
                        trackTotal: max(album.trackCount, songs.count)
                    )
                }

                let songs = try filter.fetch(
                    FetchDescriptor<Song>(
                        predicate: #Predicate<Song> { $0.isFavorite == true },
                        sortBy: [SortDescriptor(\Song.sortTitle)]
                    ),
                    in: context
                )
                let songRows = songs
                    .filter { !hideExplicit || !$0.isLyricsExplicit }
                    .map { song in
                    LibraryRowSnapshot(
                        id: song.compoundRemoteId,
                        sectionKey: song.title.sectionInitial,
                        title: song.title,
                        subtitle: song.displayArtist,
                        artworkToken: song.displayCoverID,
                        isExplicit: song.isLyricsExplicit,
                        playableId: song.playableId
                    )
                }

                return (albumRows, songRows)
            }
        } catch {
            return ([], [])
        }
    }

    private func albumDownloadStatus(for row: LibraryRowSnapshot) -> DownloadStatus {
        SongsDownloadSummary(
            songIds: row.songIds,
            downloadedIds: row.downloadedSongIds,
            trackTotal: row.trackTotal,
            center: downloadCenter
        ).status
    }
}
