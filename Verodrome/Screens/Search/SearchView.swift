import SwiftUI
import SwiftData
import VerodromeKit

struct SearchView: View {
    @StateObject private var history = SearchHistoryStore()
    @EnvironmentObject private var librarySync: LibrarySyncCoordinator
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var nowPlaying: NowPlayingModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var downloadCenter = DownloadCenter.shared

    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var remoteTask: Task<Void, Never>?
    @State private var isRemoteSearching = false
    @State private var isLocalSearching = false

    @State private var artistRows: [LibraryRowSnapshot] = []
    @State private var albumRows: [LibraryRowSnapshot] = []
    @State private var songRows: [LibraryRowSnapshot] = []
    @State private var playlistRows: [LibraryRowSnapshot] = []
    @State private var loadGeneration = 0
    @State private var selectedArtistId: String?
    @State private var selectedAlbumId: String?
    @State private var selectedPlaylistId: String?
    @State private var showPlaylistSelector = false
    @State private var playlistSongs: [Song] = []

    private var hasResults: Bool {
        !artistRows.isEmpty || !albumRows.isEmpty || !songRows.isEmpty || !playlistRows.isEmpty
    }

    /// Debounce hasn't caught up yet, or the local fetch for the current query is in flight.
    private var isAwaitingLocalSearch: Bool {
        !searchText.isEmpty && (searchText != debouncedSearch || isLocalSearching)
    }

    var body: some View {
        VStack(spacing: 0) {
            LibraryFilterBar(
                prompt: "Artists, albums, songs…",
                text: $searchText,
                onSubmit: {
                    history.add(searchText)
                    Task { await runRemoteSearch(for: searchText) }
                }
            )
            List {
                if searchText.isEmpty {
                    if !history.terms.isEmpty {
                        Section {
                            ForEach(history.terms, id: \.self) { term in
                                RecentSearchRow(
                                    term: term,
                                    onSelect: { searchText = term },
                                    onDelete: { history.remove(term) }
                                )
                                .listRowInsets(EdgeInsets())
                                .verodromePlainRow()
                            }
                        } header: {
                            HStack {
                                Text("Recent Searches")
                                Spacer()
                                Button("Clear") {
                                    history.clear()
                                }
                                .font(.subheadline)
                                .textCase(nil)
                            }
                        }
                    }
                } else {
                    if isRemoteSearching {
                        Section {
                            HStack {
                                ProgressView()
                                Text("Searching server…").foregroundStyle(.secondary)
                            }
                            .verodromePlainRow()
                        }
                    } else if isAwaitingLocalSearch, !hasResults {
                        Section {
                            HStack {
                                ProgressView()
                                Text("Searching…").foregroundStyle(.secondary)
                            }
                            .verodromePlainRow()
                        }
                    }
                    if !artistRows.isEmpty {
                        Section("Artists") {
                            ForEach(artistRows) { row in
                                Button { selectedArtistId = row.id } label: {
                                    EntityRow(title: row.title, subtitle: "Artist", artworkURL: row.artworkToken, symbol: "person.fill")
                                }
                                .buttonStyle(.plain)
                                .contextMenu { artistContextMenu(for: row) }
                                .verodromePlainRow()
                            }
                        }
                    }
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
                                .contextMenu { albumContextMenu(for: row) }
                                .verodromePlainRow()
                            }
                        }
                    }
                    if !songRows.isEmpty {
                        Section("Songs") {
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
                    if !playlistRows.isEmpty {
                        Section("Playlists") {
                            ForEach(playlistRows) { row in
                                Button { selectedPlaylistId = row.id } label: {
                                    EntityRow(
                                        title: row.title,
                                        subtitle: "Playlist",
                                        artworkURL: row.artworkToken,
                                        symbol: "music.note.house.fill"
                                    )
                                }
                                .buttonStyle(.plain)
                                .verodromePlainRow()
                            }
                        }
                    }
                    if !isRemoteSearching,
                       !isAwaitingLocalSearch,
                       !hasResults {
                        ContentUnavailableView.search(text: searchText)
                            .verodromePlainRow()
                    }
                }
            }
            .verodromePlainList()
        }
        .verodromeScreenBackground()
        .navigationTitle("Search")
        .debouncedSearch(text: $searchText, delay: .milliseconds(300)) { newValue in
            debouncedSearch = newValue
            history.add(newValue)
        }
        .navigationDestination(item: $selectedArtistId) { ArtistDetailView(artistID: $0) }
        .navigationDestination(item: $selectedAlbumId) { AlbumDetailView(albumID: $0) }
        .navigationDestination(item: $selectedPlaylistId) { PlaylistDetailView(playlistID: $0) }
        .sheet(isPresented: $showPlaylistSelector) {
            PlaylistSelectorView(songs: playlistSongs)
        }
        .task(id: debouncedSearch) {
            await reload()
        }
        .task(id: settings.hideExplicitSongs) {
            await reload()
        }
        .task(id: librarySync.isSyncing) {
            if !librarySync.isSyncing {
                await reload()
            }
        }
        // Also when this screen has only now been made, by the link that asks for it.
        .onChange(of: router.searchRequest, initial: true) { _, query in
            guard let query else { return }
            router.searchRequest = nil
            guard !query.isEmpty else { return }
            searchText = query
            debouncedSearch = query
            history.add(query)
            Task { await runRemoteSearch(for: query) }
        }
    }

    private func reload() async {
        loadGeneration += 1
        let generation = loadGeneration
        let search = debouncedSearch
        guard !search.isEmpty else {
            isLocalSearching = false
            artistRows = []
            albumRows = []
            songRows = []
            playlistRows = []
            return
        }
        isLocalSearching = true
        await AlbumExplicitTrackSync.backfillIfNeeded()
        defer {
            if generation == loadGeneration {
                isLocalSearching = false
            }
        }
        let built = await Self.fetch(searchText: search, hideExplicit: settings.hideExplicitSongs)
        guard generation == loadGeneration else { return }
        artistRows = built.artists
        albumRows = built.albums
        songRows = built.songs
        playlistRows = built.playlists
    }

    private static func fetch(searchText: String, hideExplicit: Bool) async -> (artists: [LibraryRowSnapshot], albums: [LibraryRowSnapshot], songs: [LibraryRowSnapshot], playlists: [LibraryRowSnapshot]) {
        // Accepting a suggestion from the keyboard leaves a space at the end.
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ([], [], [], []) }
        do {
            return try await PersistentStorage.shared.backgroundActor.perform { context in
                let filter = LibraryScope.current
                let foundArtists = try filter.fetch(FetchDescriptor<Artist>(sortBy: [SortDescriptor(\Artist.sortName)]), in: context)
                    .filter { $0.name.localizedStandardContains(query) }
                let artists = filter.groupedByName(foundArtists, name: \.sortName).map { artists in
                    LibraryRowSnapshot(
                        id: artists[0].compoundRemoteId,
                        sectionKey: artists[0].name.sectionInitial,
                        title: artists[0].name,
                        subtitle: "Artist",
                        artworkToken: artists.lazy.compactMap(\.coverID).first,
                        symbol: "person.fill"
                    )
                }

                let albums = try filter.fetch(FetchDescriptor<Album>(sortBy: [SortDescriptor(\Album.sortTitle)]), in: context)
                    .filter {
                        $0.title.localizedStandardContains(query)
                            || $0.displayArtist.localizedStandardContains(query)
                    }
                    .map { album -> LibraryRowSnapshot in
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

                let songs = try filter.fetch(FetchDescriptor<Song>(sortBy: [SortDescriptor(\Song.sortTitle)]), in: context)
                    .filter {
                        $0.title.localizedStandardContains(query)
                            || $0.displayArtist.localizedStandardContains(query)
                    }
                    .filter { !hideExplicit || !$0.isLyricsExplicit }
                    .map {
                        LibraryRowSnapshot(
                            id: $0.compoundRemoteId,
                            sectionKey: $0.title.sectionInitial,
                            title: $0.title,
                            subtitle: $0.displayArtist,
                            artworkToken: $0.displayCoverID,
                            isExplicit: $0.isLyricsExplicit,
                            playableId: $0.playableId
                        )
                    }

                let playlists = try filter.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\Playlist.sortName)]), in: context)
                    .filter { $0.name.localizedStandardContains(query) }
                    .map { LibraryRowSnapshot(id: $0.compoundRemoteId, sectionKey: $0.name.sectionInitial, title: $0.name, subtitle: "Playlist", artworkToken: $0.displayCoverID, symbol: "music.note.house.fill") }

                return (artists, albums, songs, playlists)
            }
        } catch {
            return ([], [], [], [])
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

    // MARK: - Context menus

    @ViewBuilder
    private func artistContextMenu(for row: LibraryRowSnapshot) -> some View {
        let artist = resolveArtist(compoundRemoteId: row.id)

        Button {
            playArtist(compoundRemoteId: row.id, shuffle: false)
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        .disabled(artist == nil)

        Button {
            playArtist(compoundRemoteId: row.id, shuffle: true)
        } label: {
            Label("Shuffle", systemImage: "shuffle")
        }
        .disabled(artist == nil)

        if let artist {
            ShareMenuButton(
                subject: ShareSubject(
                    resourceType: .artist,
                    resourceIds: [artist.remoteId],
                    accountKey: artist.accountKey,
                    title: artist.name,
                    subtitle: "\(max(artist.albumCount, artist.albums.count)) albums · \(max(artist.songCount, artist.songs.count)) songs",
                    artwork: (artist.coverID ?? artist.albums.first?.coverID)
                        .map { ArtworkRef(id: $0, kind: .artist) }
                )
            )
        }
    }

    @ViewBuilder
    private func albumContextMenu(for row: LibraryRowSnapshot) -> some View {
        let album = resolveAlbum(compoundRemoteId: row.id)
        let summary = SongsDownloadSummary(
            songIds: row.songIds,
            downloadedIds: row.downloadedSongIds,
            trackTotal: row.trackTotal,
            center: downloadCenter
        )

        Button {
            guard let album else { return }
            Task { await ActionToast.toggleFavorite(album: album) }
        } label: {
            Label(
                album?.isFavorite == true ? "Unlike" : "Like",
                systemImage: album?.isFavorite == true ? "heart.slash" : "heart"
            )
        }
        .disabled(album == nil)

        Button {
            guard let album else { return }
            Task { await addAlbumToQueue(album) }
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }
        .disabled(album == nil)

        Button {
            guard let album else { return }
            shareAlbum(album)
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .disabled(album == nil)

        Divider()

        Button {
            guard let album else { return }
            Task { await presentPlaylistSelector(for: album) }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
        .disabled(album == nil)

        Button {
            guard let album else { return }
            Task { await toggleAlbumDownload(album, summary: summary) }
        } label: {
            Label(
                albumDownloadActionTitle(for: summary),
                systemImage: albumDownloadActionSymbol(for: summary)
            )
        }
        .disabled(album == nil)
    }

    private func albumDownloadActionTitle(for summary: SongsDownloadSummary) -> String {
        if summary.isWorking || summary.isWaiting { return "Cancel Downloads" }
        if summary.isFullyDownloaded { return "Remove Downloads" }
        if summary.isPartiallyDownloaded { return "Download Remaining" }
        return "Download"
    }

    private func albumDownloadActionSymbol(for summary: SongsDownloadSummary) -> String {
        if summary.isWorking || summary.isWaiting { return "stop.circle" }
        if summary.isFullyDownloaded { return "trash" }
        return "arrow.down.circle"
    }

    private func shareAlbum(_ album: Album) {
        ShareComposer.present(
            ShareSubject(
                resourceType: .album,
                resourceIds: [album.remoteId],
                accountKey: album.accountKey,
                title: album.title,
                subtitle: album.artistName ?? "Unknown Artist",
                artwork: album.coverID.map { ArtworkRef(id: $0, kind: .album) }
            )
        )
    }

    private func addAlbumToQueue(_ album: Album) async {
        let songs = await CollectionSongs.songs(of: album)
        guard !songs.isEmpty else { return }
        player.addToQueueTemporarily(
            songs.map { QueueItem.from($0, albumArtworkId: album.coverID) }
        )
    }

    private func presentPlaylistSelector(for album: Album) async {
        let songs = await CollectionSongs.songs(of: album)
        guard !songs.isEmpty else { return }
        playlistSongs = songs
        showPlaylistSelector = true
    }

    private func toggleAlbumDownload(_ album: Album, summary: SongsDownloadSummary) async {
        let songs = await CollectionSongs.songs(of: album)
        guard !songs.isEmpty else { return }
        if summary.isWorking || summary.isWaiting {
            await LibraryActions.shared.cancelDownloads(songs: songs)
        } else if summary.isFullyDownloaded {
            await LibraryActions.shared.removeDownloads(songs: songs)
        } else {
            await LibraryActions.shared.downloadRemaining(songs: songs)
        }
    }

    private func resolveAlbum(compoundRemoteId: String) -> Album? {
        let id = compoundRemoteId
        var descriptor = FetchDescriptor<Album>(
            predicate: #Predicate<Album> { $0.compoundRemoteId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func resolveArtist(compoundRemoteId: String) -> Artist? {
        let id = compoundRemoteId
        var descriptor = FetchDescriptor<Artist>(
            predicate: #Predicate<Artist> { $0.compoundRemoteId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func playArtist(compoundRemoteId: String, shuffle: Bool) {
        guard let artist = resolveArtist(compoundRemoteId: compoundRemoteId) else { return }
        Task {
            await ArtistDiscography.fetchMissingTracks(for: artist)
            let current = resolveArtist(compoundRemoteId: compoundRemoteId) ?? artist
            let songs = ArtistDiscography.songs(of: current, albums: ArtistDiscography.albums(of: current))
            let items = songs.map(QueueItem.from)
            guard !items.isEmpty else { return }
            player.play(items: items, shuffle: shuffle, origin: .artist(artist.name))
            router.openPlayer()
        }
    }

    private func play(_ row: LibraryRowSnapshot) {
        guard let start = songRows.firstIndex(where: { $0.id == row.id }) else { return }
        let end = min(start + 40, songRows.count)
        let windowIds = songRows[start..<end].map(\.id)
        let idSet = Set(windowIds)
        guard let songs = try? modelContext.fetch(
            FetchDescriptor<Song>(predicate: #Predicate<Song> { idSet.contains($0.compoundRemoteId) })
        ) else { return }
        let byId = Dictionary(uniqueKeysWithValues: songs.map { ($0.compoundRemoteId, $0) })
        let items = windowIds.compactMap { byId[$0].map(QueueItem.from) }
        guard !items.isEmpty else { return }
        // Explicitly unshuffled — same as Songs: a search hit is a request for that song,
        // then the ones after it in the result list.
        let origin = items.first.map { QueueOrigin.song($0.title) }
        player.play(items: items, startAt: 0, shuffle: false, origin: origin)
        router.openPlayer()
    }

    @MainActor
    private func runRemoteSearch(for query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isRemoteSearching = true
        defer { isRemoteSearching = false }

        let catalog = LibraryScope.current.catalog
        for session in VerodromeKit.shared.visibleSessions
        where catalog.isEmpty || catalog.contains(session.accountKey) {
            await searchServer(of: session, for: trimmed)
        }
        history.add(trimmed)
        await reload()
    }

    /// Files what the account's server finds in its library, where the search above then
    /// comes across it.
    @MainActor
    private func searchServer(of session: AccountSession, for trimmed: String) async {
        let kit = VerodromeKit.shared
        guard let syncer = try? await kit.ensureLibrarySyncer(forAccount: session.accountKey),
              let repository = kit.repository(),
              let account = kit.libraryAccount(of: session) else {
            return
        }

        async let remoteArtists = (try? await syncer.searchArtists(query: trimmed)) ?? []
        async let remoteAlbums = (try? await syncer.searchAlbums(query: trimmed)) ?? []
        async let remoteSongs = (try? await syncer.searchSongs(query: trimmed)) ?? []
        let (artistsResult, albumsResult, songsResult) = await (remoteArtists, remoteAlbums, remoteSongs)

        for item in artistsResult {
            _ = try? repository.getOrCreateArtist(remoteId: item.id, name: item.name, account: account)
        }
        for item in albumsResult {
            _ = try? repository.getOrCreateAlbum(
                remoteId: item.id,
                title: item.name,
                account: account
            )
        }
        for item in songsResult {
            let song = try? repository.getOrCreateSong(
                remoteId: item.id,
                title: item.title,
                account: account
            )
            song?.artistName = item.artistName
            song?.albumTitle = item.albumName
        }
        try? repository.save()
        let total = artistsResult.count + albumsResult.count + songsResult.count
        _ = try? repository.recordSearchHistory(account: account, query: trimmed, resultCount: total)
    }
}

/// Keeps the search term on-screen: swipe left grows a red delete control from the trailing
/// edge instead of sliding the label off via `List` swipeActions.
private struct RecentSearchRow: View {
    let term: String
    let onSelect: () -> Void
    let onDelete: () -> Void

    @State private var revealedWidth: CGFloat = 0

    private let deleteWidth: CGFloat = 72

    var body: some View {
        HStack(spacing: 0) {
            Text(term)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
                .onTapGesture {
                    if revealedWidth > 0 {
                        withAnimation(.easeOut(duration: 0.2)) { revealedWidth = 0 }
                    } else {
                        onSelect()
                    }
                }

            Button {
                onDelete()
            } label: {
                Image(systemName: "trash")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: deleteWidth)
                    .frame(maxHeight: .infinity)
                    .background(Color.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete")
            .frame(width: revealedWidth, alignment: .trailing)
            .clipped()
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    // Ignore mostly-vertical drags so the List can still scroll.
                    guard abs(dx) > abs(dy) else { return }
                    revealedWidth = min(deleteWidth, max(0, -dx))
                }
                .onEnded { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) > abs(dy) else {
                        withAnimation(.easeOut(duration: 0.2)) { revealedWidth = 0 }
                        return
                    }
                    let shouldOpen = -dx > deleteWidth * 0.45
                        || -value.predictedEndTranslation.width > deleteWidth
                    withAnimation(.easeOut(duration: 0.2)) {
                        revealedWidth = shouldOpen ? deleteWidth : 0
                    }
                    if -dx > deleteWidth * 1.35 {
                        onDelete()
                    }
                }
        )
    }
}
