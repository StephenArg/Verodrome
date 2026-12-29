import Foundation

public final class AmpacheLibrarySyncer: LibrarySyncer, @unchecked Sendable {
    private let server: AmpacheServerApi
    private let ingestor: LibraryIngesting
    private var isConnected: () -> Bool

    public init(
        server: AmpacheServerApi,
        ingestor: LibraryIngesting,
        isConnected: @escaping @Sendable () -> Bool = { true }
    ) {
        self.server = server
        self.ingestor = ingestor
        self.isConnected = isConnected
    }

    public func syncInitial(progress: @escaping LibrarySyncProgressHandler) async throws {
        try await syncCatalog(progress: progress)
        try await syncAllSongs(progress: progress)
        CommonLibrarySyncer.report(progress, "Library sync complete.", fraction: 1)
    }

    public func syncCatalog(progress: @escaping LibrarySyncProgressHandler) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        try await CommonLibrarySyncer.withSync(on: ingestor) {
            try await self.pullCatalog(progress: progress)
        }
        CommonLibrarySyncer.report(progress, "Catalog sync complete.", fraction: LibrarySyncPhase.catalog.overall(1))
    }

    private func pullCatalog(progress: @escaping LibrarySyncProgressHandler) async throws {
        CommonLibrarySyncer.report(progress, "Fetching genres…", stage: .genres)
        let genres = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getGenres(limit: limit, offset: offset)
            return try AmpacheParsers.parseGenres(data: data)
        }
        try await ingestor.ingest(genres: genres)

        CommonLibrarySyncer.report(progress, "Fetching artists…", stage: .artists)
        let artists = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getArtists(limit: limit, offset: offset)
            return try AmpacheParsers.parseArtists(data: data)
        }
        try await ingestor.ingest(artists: artists)

        CommonLibrarySyncer.report(progress, "Fetching albums…", stage: .albums)
        let albums = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getAlbums(limit: limit, offset: offset)
            return try AmpacheParsers.parseAlbums(data: data)
        }
        try await ingestor.ingest(albums: albums)

        CommonLibrarySyncer.report(progress, "Fetching playlists…", stage: .playlists)
        let playlists = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getPlaylists(limit: limit, offset: offset)
            return try AmpacheParsers.parsePlaylists(data: data)
        }
        try await ingestor.ingest(playlists: playlists)

        CommonLibrarySyncer.report(progress, "Fetching podcasts…", stage: .podcasts)
        try await CommonLibrarySyncer.optional {
            let podcasts = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
                let data = try await self.server.getPodcasts(limit: limit, offset: offset)
                return try AmpacheParsers.parsePodcasts(data: data)
            }
            try await ingestor.ingest(podcasts: podcasts)
        } unsupported: {
            CommonLibrarySyncer.report(progress, "Podcasts not supported by server (skipped).")
        }

        CommonLibrarySyncer.report(progress, "Fetching radios…", stage: .radios)
        try await CommonLibrarySyncer.optional {
            let radios = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
                let data = try await self.server.getRadios(limit: limit, offset: offset)
                return try AmpacheParsers.parseRadios(data: data)
            }
            try await ingestor.ingest(radios: radios)
        } unsupported: {
            CommonLibrarySyncer.report(progress, "Radios not supported by server (skipped).")
        }
    }

    /// Pages the song list by hand rather than through `fetchAllPages`, so it can read
    /// the server's `total_count` for the progress bar and ingest each page as it
    /// arrives instead of holding the whole library in memory first.
    public func syncAllSongs(progress: @escaping LibrarySyncProgressHandler) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())

        CommonLibrarySyncer.report(progress, "Backfilling songs…", tracksCompleted: 0, of: nil)

        let pageSize = CommonLibrarySyncer.defaultPageSize
        var offset = 0
        var ingested = 0
        var total: Int?
        var listing = SongListing()

        while true {
            try Task.checkCancellation()
            let data = try await server.getSongs(limit: pageSize, offset: offset)
            let pageTotal = try? AmpacheParsers.parseTotalCount(data: data)
            total = total ?? pageTotal
            let page = try AmpacheParsers.parseSongs(data: data)
            try await ingestor.ingest(songs: page)
            listing.add(rows: page.map(\.id), songs: page.map(\.id), total: pageTotal)
            ingested += page.count

            // Servers that don't return total_count leave the running tally as the only
            // honest thing to show.
            let counted = total.map { "\(ingested) of \($0) songs" } ?? "\(ingested) songs"
            CommonLibrarySyncer.report(
                progress,
                "Backfilling tracks… \(counted)",
                tracksCompleted: ingested,
                of: total
            )

            guard page.count >= pageSize else { break }
            offset += pageSize
        }
        if listing.isComplete {
            try await ingestor.removeSongs(except: listing.songs)
        }

        CommonLibrarySyncer.report(progress, "Track backfill complete.", fraction: 1)
    }

    public func sync(albumId: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getAlbum(id: albumId)
        let albums = try AmpacheParsers.parseAlbums(data: data)
        let songs = try AmpacheParsers.parseSongs(data: data)
        try await ingestor.ingest(albums: albums)
        try await ingestor.ingest(songs: songs)
        // Servers cap how many songs an answer holds.
        if let count = albums.first(where: { $0.id == albumId && $0.songCount != nil })?.songCount,
           count > 0, songs.count >= count {
            try await ingestor.removeSongs(ofAlbum: albumId, except: Set(songs.map(\.id)))
        }
    }

    public func fetchSongUserState(playableId: String) async throws -> SongUserState {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getSong(id: playableId)
        // get_song is authoritative for flag: missing means not flagged.
        let songs = try AmpacheParsers.parseSongs(data: data, favoriteAbsentMeans: false)
        guard let song = songs.first else { return SongUserState() }
        return SongUserState(isFavorite: song.isFavorite, rating: song.rating)
    }

    public func sync(artistId: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let albumsData = try await server.getAlbums(artistId: artistId)
        let albums = try AmpacheParsers.parseAlbums(data: albumsData)
        try await ingestor.ingest(albums: albums)
        // Tracks load on album open / optional artist backfill — pulling every album
        // here freezes navigation while the artist screen stays in the stack.
    }

    public func sync(playlistId: String) async throws {
        try await syncPlaylistDown(id: playlistId)
    }

    public func sync(podcastId: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        // Server may not implement podcast APIs.
        try await CommonLibrarySyncer.optional {
            let data = try await server.getPodcast(id: podcastId)
            let podcasts = try AmpacheParsers.parsePodcasts(data: data)
            let episodes = try AmpacheParsers.parsePodcastEpisodes(data: data, podcastId: podcastId)
            try await ingestor.ingest(podcasts: podcasts)
            try await ingestor.ingest(episodes: episodes)
            try await ingestor.removeEpisodes(ofPodcast: podcastId, except: Set(episodes.map(\.id)))
        }
    }

    @discardableResult
    public func syncNewestAlbums(limit: Int, tracks: NewestAlbumTracks) async throws -> [String] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getNewestAlbums(limit: max(1, limit), offset: 0)
        let albums = try AmpacheParsers.parseAlbums(data: data)
        try await ingestor.ingest(albums: albums)
        try await ingestor.applyNewestAlbumRanks(albums.map(\.id))

        let albumIds = try await CommonLibrarySyncer.albumIds(
            albums.prefix(limit).map(\.id),
            needingTracks: tracks,
            ingestor: ingestor
        )
        let songs = try await CommonLibrarySyncer.fetchEach(albumIds) { albumId in
            let songsData = try await self.server.getSongs(albumId: albumId)
            return try AmpacheParsers.parseSongs(data: songsData)
        }.flatMap { $0 }
        // One ingest for every album: each call opens its own batch, and a batch
        // preloads the whole library.
        if !songs.isEmpty {
            try await ingestor.ingest(songs: songs)
        }
        return songs.map(\.id)
    }

    @discardableResult
    public func syncRecentAlbums(limit: Int) async throws -> [String] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getRecentAlbums(limit: max(1, limit), offset: 0)
        let albums = try AmpacheParsers.parseAlbums(data: data)
        try await ingestor.ingest(albums: albums)
        try await ingestor.applyRecentAlbumRanks(albums.map(\.id))
        return albums.map(\.id)
    }

    public func syncFavoriteAlbums() async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let albums = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getFlaggedAlbums(limit: limit, offset: offset)
            return try AmpacheParsers.parseAlbums(data: data)
        }
        try await ingestor.ingest(albums: albums)
        try await ingestor.applyFavoriteAlbums(albums.map(\.id))

        let songs = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getFlaggedSongs(limit: limit, offset: offset)
            return try AmpacheParsers.parseSongs(data: data)
        }
        try await ingestor.ingest(songs: songs)
        try await ingestor.applyFavoriteSongs(songs.map(\.id))
    }

    public func searchArtists(query: String) async throws -> [SearchArtist] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.advancedSearch(query: query, objectType: "artist")
        return try AmpacheParsers.parseSearchArtists(data: data)
    }

    public func searchAlbums(query: String) async throws -> [SearchAlbum] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.advancedSearch(query: query, objectType: "album")
        return try AmpacheParsers.parseSearchAlbums(data: data)
    }

    public func searchSongs(query: String) async throws -> [SearchSong] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.advancedSearch(query: query, objectType: "song")
        return try AmpacheParsers.parseSearchSongs(data: data)
    }

    public func setFavorite(entityId: String, type: LibraryEntityType, isFavorite: Bool) async throws {
        try await server.setFlag(objectId: entityId, objectType: type.rawValue, flagged: isFavorite)
    }

    public func setRating(entityId: String, type: LibraryEntityType, rating: Int) async throws {
        try await server.setRating(objectId: entityId, objectType: type.rawValue, rating: rating)
    }

    public func scrobble(playableId: String, timestamp: Date, duration: TimeInterval?) async throws {
        // Ampache only takes plays of songs, and would count this for the one of that number.
        guard ScopedID.episodeId(of: playableId) == nil else { return }
        try await server.scrobble(songId: playableId, timestamp: timestamp, duration: duration)
    }

    public func reportPlayback(_ report: PlaybackReport) async throws {
        // Ampache has no dedicated now-playing endpoint; scrobble-on-play is handled separately.
        _ = report
    }

    public func createPlaylist(name: String) async throws -> String {
        let data = try await server.createPlaylist(name: name)
        return try AmpacheParsers.parseCreatedPlaylistId(data: data)
    }

    public func renamePlaylist(id: String, name: String) async throws {
        try await server.renamePlaylist(id: id, name: name)
    }

    public func addToPlaylist(playlistId: String, songIds: [String]) async throws {
        for songId in songIds {
            try await server.playlistAdd(playlistId: playlistId, songId: songId)
        }
    }

    public func removeFromPlaylist(playlistId: String, entryIndices: [Int]) async throws {
        let ordered = try await playlistSongIds(playlistId: playlistId)

        for index in entryIndices.sorted(by: >) {
            guard ordered.indices.contains(index) else { continue }
            try await server.playlistRemove(playlistId: playlistId, songId: ordered[index])
        }
    }

    public func reorderPlaylist(playlistId: String, songIds: [String]) async throws {
        for songId in try await playlistSongIds(playlistId: playlistId) {
            try await server.playlistRemove(playlistId: playlistId, songId: songId)
        }
        try await addToPlaylist(playlistId: playlistId, songIds: songIds)
    }

    public func syncPlaylistDown(id: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())

        let songs = try AmpacheParsers.parsePlaylistSongs(data: try await server.getPlaylistSongs(id: id))
        if !songs.isEmpty {
            try await ingestor.ingest(songs: songs)
        }

        // The playlist object carries a track count but not the tracks themselves, so the
        // entries come from the call above and are grafted on before ingesting.
        let playlists = try AmpacheParsers.parsePlaylists(data: try await server.getPlaylist(id: id))
        let withEntries = playlists.map { playlist -> IngestPlaylist in
            guard playlist.id == id, (playlist.songIds ?? []).isEmpty else { return playlist }
            return IngestPlaylist(
                id: playlist.id,
                name: playlist.name,
                songCount: playlist.songCount ?? songs.count,
                owner: playlist.owner,
                isPublic: playlist.isPublic,
                isSmart: playlist.isSmart,
                isReadOnly: playlist.isReadOnly,
                songIds: songs.map(\.id),
                artId: playlist.artId
            )
        }
        try await ingestor.ingest(playlists: withEntries)
    }

    /// Playlist entries in server order, which is what index-based removal and full
    /// reordering both address.
    private func playlistSongIds(playlistId: String) async throws -> [String] {
        let data = try await server.getPlaylistSongs(id: playlistId)
        return try AmpacheParsers.parsePlaylistSongs(data: data).map(\.id)
    }

    public func syncPodcasts() async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        // Server may not implement podcast APIs.
        try await CommonLibrarySyncer.optional {
            let podcasts = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
                let data = try await self.server.getPodcasts(limit: limit, offset: offset)
                return try AmpacheParsers.parsePodcasts(data: data)
            }
            try await ingestor.ingest(podcasts: podcasts)

            for podcast in podcasts {
                let data = try await server.getPodcast(id: podcast.id)
                let episodes = try AmpacheParsers.parsePodcastEpisodes(data: data, podcastId: podcast.id)
                try await ingestor.ingest(episodes: episodes)
                try await ingestor.removeEpisodes(ofPodcast: podcast.id, except: Set(episodes.map(\.id)))
            }
        }
    }

    @discardableResult
    public func syncPlaylistCatalog() async throws -> [String] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let playlists = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getPlaylists(limit: limit, offset: offset)
            return try AmpacheParsers.parsePlaylists(data: data)
        }
        try await ingestor.ingest(playlists: playlists)
        return playlists.map(\.id)
    }

    public func listMusicFolders() async throws -> [RemoteMusicFolder] {
        throw BackendApiError.unsupportedOperation("Ampache does not expose music folders")
    }

    public func listMusicDirectory(folderId: String?) async throws -> [DirectoryEntry] {
        throw BackendApiError.unsupportedOperation("Ampache does not expose music directories")
    }
}

extension AmpacheLibrarySyncer: SimilarSongProviding {
    public func similarSongs(toSongId id: String, count: Int) async throws -> [IngestSong] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getSimilarSongs(id: id, limit: count)
        return try AmpacheParsers.parseSongs(data: data)
    }
}

extension AmpacheLibrarySyncer: RandomSongProviding {
    public var randomSongBatchLimit: Int { AmpacheServerApi.maxResultsPerRequest }

    public func randomSongs(count: Int, after cursor: RandomSongCursor?) async throws -> RandomSongBatch {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())

        let offset = cursor?.offset ?? 0
        let data = try await server.getRandomSongs(limit: count, offset: offset)
        let songs = try AmpacheParsers.parseSongs(data: data)
        let total = (try? AmpacheParsers.parseTotalCount(data: data)) ?? cursor?.total

        // Ampache re-draws the ordering per request, so advancing the offset widens the
        // window rather than guaranteeing fresh rows. It still bounds the walk: once it
        // has passed the library size, further calls can only repeat what we have.
        let nextOffset = offset + songs.count
        let isExhausted = songs.isEmpty || total.map { nextOffset >= $0 } == true

        return RandomSongBatch(
            songs: songs,
            cursor: RandomSongCursor(offset: nextOffset, total: total),
            isExhausted: isExhausted
        )
    }
}

extension AmpacheLibrarySyncer: LyricsProviding {
    public func fetchLyrics(playableId: String) async throws -> String? {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getSong(id: playableId)
        return try AmpacheParsers.parseSongLyrics(data: data)
    }
}
