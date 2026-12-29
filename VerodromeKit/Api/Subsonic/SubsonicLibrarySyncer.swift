import Foundation

public final class SubsonicLibrarySyncer: LibrarySyncer, @unchecked Sendable {
    private let server: SubsonicServerApi
    private let ingestor: LibraryIngesting
    private let native: NavidromeNativeApi?
    private var isConnected: () -> Bool

    public init(
        server: SubsonicServerApi,
        ingestor: LibraryIngesting,
        native: NavidromeNativeApi? = nil,
        isConnected: @escaping @Sendable () -> Bool = { true }
    ) {
        self.server = server
        self.ingestor = ingestor
        self.native = native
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
        try await CommonLibrarySyncer.optional {
            let genresData = try await server.getGenres()
            let genres = try SubsonicParsers.parseGenres(data: genresData)
            try await ingestor.ingest(genres: genres)
        } unsupported: {
            CommonLibrarySyncer.report(progress, "Genres not supported by server (skipped).")
        }

        CommonLibrarySyncer.report(progress, "Fetching artists…", stage: .artists)
        let artistsData = try await server.getArtists()
        let artists = try SubsonicParsers.parseArtists(data: artistsData)
        try await ingestor.ingest(artists: artists)

        CommonLibrarySyncer.report(progress, "Fetching albums…", stage: .albums)
        let albums = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getAlbumList(size: limit, offset: offset)
            return try SubsonicParsers.parseAlbumList(data: data)
        }
        try await ingestor.ingest(albums: albums)

        CommonLibrarySyncer.report(progress, "Fetching playlists…", stage: .playlists)
        let playlistsData = try await server.getPlaylists()
        let playlists = try SubsonicParsers.parsePlaylists(data: playlistsData)
        try await ingestor.ingest(playlists: playlists)

        // Navidrome (and some other servers) return HTTP 501 for podcast endpoints.
        CommonLibrarySyncer.report(progress, "Fetching podcasts…", stage: .podcasts)
        try await CommonLibrarySyncer.optional {
            let podcastsData = try await server.getPodcasts()
            let podcasts = try SubsonicParsers.parsePodcasts(data: podcastsData)
            try await ingestor.ingest(podcasts: podcasts)
        } unsupported: {
            CommonLibrarySyncer.report(progress, "Podcasts not supported by server (skipped).")
        }

        CommonLibrarySyncer.report(progress, "Fetching radios…", stage: .radios)
        try await CommonLibrarySyncer.optional {
            let radiosData = try await server.getInternetRadioStations()
            let radios = try SubsonicParsers.parseRadios(data: radiosData)
            try await ingestor.ingest(radios: radios)
        } unsupported: {
            CommonLibrarySyncer.report(progress, "Radios not supported by server (skipped).")
        }
    }

    public func syncAllSongs(progress: @escaping LibrarySyncProgressHandler) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())

        if let native {
            do {
                try await syncAllSongsInBulk(native, progress: progress)
                return
            } catch {
                try Task.checkCancellation()
                // The native API is undocumented and can change under us, so anything
                // unexpected drops to the album crawl rather than failing the sync.
                await EventLogger.shared.warning(
                    "sync",
                    "Navidrome bulk song sync failed, falling back to album crawl: \(error.localizedDescription)"
                )
            }
        }

        try await syncAllSongsByAlbum(progress: progress)
    }

    /// Pages Navidrome's native `/api/song`, which returns whole song rows in bulk.
    private func syncAllSongsInBulk(
        _ native: NavidromeNativeApi,
        progress: @escaping LibrarySyncProgressHandler
    ) async throws {
        CommonLibrarySyncer.report(progress, "Fetching tracks…", tracksCompleted: 0, of: nil)
        try await native.authenticate()

        let pageSize = CommonLibrarySyncer.defaultPageSize
        var ingested = 0
        var total: Int?
        var roles = ArtistRoleIndex()
        var listing = SongListing()

        while true {
            try Task.checkCancellation()
            let page = try await native.songs(offset: ingested, limit: pageSize)
            if page.rowIds.isEmpty { break }

            try await ingestor.ingest(songs: page.songs)
            roles.add(page.songs)
            ingested += page.rowIds.count
            total = page.total ?? total
            listing.add(rows: page.rowIds, songs: page.songs.map(\.id), total: page.total)

            let counted = total.map { "\(ingested) of \($0) songs" } ?? "\(ingested) songs"
            CommonLibrarySyncer.report(
                progress,
                "Fetching tracks… \(counted)",
                tracksCompleted: ingested,
                of: total
            )

            if let total, ingested >= total { break }
            if page.rowIds.count < pageSize { break }
        }

        // Only a complete pass knows every role an artist holds; a partial one would
        // drop roles credited on pages it never reached.
        if !roles.isEmpty {
            try await ingestor.applyArtistRoles(roles)
        }
        if listing.isComplete {
            try await ingestor.removeSongs(except: listing.songs)
        }

        CommonLibrarySyncer.report(progress, "Track sync complete.", fraction: 1)
    }

    private func syncAllSongsByAlbum(progress: @escaping LibrarySyncProgressHandler) async throws {
        CommonLibrarySyncer.report(progress, "Backfilling album tracks…", tracksCompleted: 0, of: nil)
        let albums = try await CommonLibrarySyncer.fetchAllPages { offset, limit in
            let data = try await self.server.getAlbumList(size: limit, offset: offset)
            return try SubsonicParsers.parseAlbumList(data: data)
        }

        var completed = 0
        for album in albums {
            try Task.checkCancellation()
            let detail = try await server.getAlbum(id: album.id)
            let parsed = try SubsonicParsers.parseAlbumDetail(data: detail)
            try await ingestor.ingest(songs: parsed.songs)
            try await removeOthers(of: album.id, than: parsed.songs)
            completed += 1
            // One report per album would republish faster than the UI can use; every
            // fifth still moves the number often enough to read as progress.
            if completed == 1 || completed % 5 == 0 || completed == albums.count {
                CommonLibrarySyncer.report(
                    progress,
                    "Backfilling tracks… \(completed) of \(albums.count) albums",
                    tracksCompleted: completed,
                    of: albums.count
                )
            }
        }

        CommonLibrarySyncer.report(progress, "Track backfill complete.", fraction: 1)
    }

    public func sync(albumId: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getAlbum(id: albumId)
        let parsed = try SubsonicParsers.parseAlbumDetail(data: data)
        try await ingestor.ingest(albums: parsed.albums)
        try await ingestor.ingest(songs: parsed.songs)
        try await removeOthers(of: albumId, than: parsed.songs)
    }

    /// An album is always listed whole. One without any songs is taken for a server that has
    /// lost sight of its files for now.
    private func removeOthers(of albumId: String, than songs: [IngestSong]) async throws {
        guard !songs.isEmpty else { return }
        try await ingestor.removeSongs(ofAlbum: albumId, except: Set(songs.map(\.id)))
    }

    public func fetchSongUserState(playableId: String) async throws -> SongUserState {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getSong(id: playableId)
        guard let song = try SubsonicParsers.parseSong(data: data) else {
            return SongUserState()
        }
        return SongUserState(isFavorite: song.isFavorite, rating: song.rating)
    }

    public func sync(artistId: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getArtist(id: artistId)
        // getArtist always states starring for the artist it returns.
        let artists = try SubsonicParsers.parseArtists(data: data, favoriteAbsentMeans: false)
        try await ingestor.ingest(artists: artists)

        let albums = try SubsonicParsers.parseAlbumList(data: data)
        try await ingestor.ingest(albums: albums)
        // Tracks load on album open / optional artist backfill — pulling every album
        // here freezes navigation while the artist screen stays in the stack.
    }

    public func sync(playlistId: String) async throws {
        try await syncPlaylistDown(id: playlistId)
    }

    public func sync(podcastId: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        // Server may not implement podcasts (e.g. Navidrome → HTTP 501).
        try await CommonLibrarySyncer.optional {
            try await pullEpisodes(of: podcastId)
        }
    }

    @discardableResult
    public func syncNewestAlbums(limit: Int, tracks: NewestAlbumTracks) async throws -> [String] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getAlbumList(type: "newest", size: max(1, limit), offset: 0)
        let albums = try SubsonicParsers.parseAlbumList(data: data)
        try await ingestor.ingest(albums: albums)
        try await ingestor.applyNewestAlbumRanks(albums.map(\.id))

        let albumIds = try await CommonLibrarySyncer.albumIds(
            albums.prefix(limit).map(\.id),
            needingTracks: tracks,
            ingestor: ingestor
        )
        let songs = try await CommonLibrarySyncer.fetchEach(albumIds) { albumId in
            let detail = try await self.server.getAlbum(id: albumId)
            return try SubsonicParsers.parseAlbumDetail(data: detail).songs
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
        let data = try await server.getAlbumList(type: "recent", size: max(1, limit), offset: 0)
        let albums = try SubsonicParsers.parseAlbumList(data: data)
        try await ingestor.ingest(albums: albums)
        try await ingestor.applyRecentAlbumRanks(albums.map(\.id))
        return albums.map(\.id)
    }

    public func syncFavoriteAlbums() async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getStarred2()
        let albums = try SubsonicParsers.parseStarredAlbums(data: data)
        let songs = try SubsonicParsers.parseStarredSongs(data: data)
        try await ingestor.ingest(albums: albums)
        try await ingestor.applyFavoriteAlbums(albums.map(\.id))
        // Songs must reconcile too — otherwise a server-side unlike leaves the heart stuck.
        try await ingestor.ingest(songs: songs)
        try await ingestor.applyFavoriteSongs(songs.map(\.id))
    }

    public func searchArtists(query: String) async throws -> [SearchArtist] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.search3(query: query)
        return try SubsonicParsers.parseSearch(data: data).artists
    }

    public func searchAlbums(query: String) async throws -> [SearchAlbum] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.search3(query: query)
        return try SubsonicParsers.parseSearch(data: data).albums
    }

    public func searchSongs(query: String) async throws -> [SearchSong] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.search3(query: query)
        return try SubsonicParsers.parseSearch(data: data).songs
    }

    public func setFavorite(entityId: String, type: LibraryEntityType, isFavorite: Bool) async throws {
        try await server.star(id: entityId, type: type, unstar: !isFavorite)
    }

    public func setRating(entityId: String, type: LibraryEntityType, rating: Int) async throws {
        // `setRating` takes any id, so the entity type doesn't change the call.
        try await server.setRating(id: entityId, rating: rating)
    }

    public func scrobble(playableId: String, timestamp: Date, duration: TimeInterval?) async throws {
        _ = duration
        try await server.scrobble(id: ScopedID.episodeId(of: playableId) ?? playableId, time: timestamp)
    }

    public func reportPlayback(_ report: PlaybackReport) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        try await server.reportPlayback(report)
    }

    public func createPlaylist(name: String) async throws -> String {
        let data = try await server.createPlaylist(name: name)
        return try SubsonicParsers.parseCreatedPlaylistId(data: data)
    }

    public func renamePlaylist(id: String, name: String) async throws {
        try await server.updatePlaylist(id: id, name: name)
    }

    public func addToPlaylist(playlistId: String, songIds: [String]) async throws {
        try await server.addToPlaylist(id: playlistId, songIds: songIds)
    }

    public func removeFromPlaylist(playlistId: String, entryIndices: [Int]) async throws {
        try await server.removeFromPlaylist(id: playlistId, indexes: entryIndices)
    }

    public func reorderPlaylist(playlistId: String, songIds: [String]) async throws {
        let data = try await server.getPlaylist(id: playlistId)
        let playlists = try SubsonicParsers.parsePlaylistDetail(data: data)
        guard let playlist = playlists.first else { return }

        let removeIndexes = Array((playlist.songIds ?? []).indices)
        do {
            try await server.removeFromPlaylist(id: playlistId, indexes: removeIndexes)
            try await server.addToPlaylist(id: playlistId, songIds: songIds)
        } catch let partial as PlaylistBatchWriteError {
            // Reorder clears and re-adds everything, so a retry rebuilds the whole list and
            // has no use for how far this attempt got.
            throw partial.underlying
        }
    }

    public func syncPlaylistDown(id: String) async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getPlaylist(id: id)
        // Refresh song metadata/coverArt from playlist entries before linking items.
        let songs = try SubsonicParsers.parsePlaylistSongs(data: data)
        if !songs.isEmpty {
            try await ingestor.ingest(songs: songs)
        }
        let playlists = try SubsonicParsers.parsePlaylistDetail(data: data)
        try await ingestor.ingest(playlists: playlists)
    }

    public func syncPodcasts() async throws {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        // Navidrome and some other Subsonic servers return HTTP 501 for podcasts.
        try await CommonLibrarySyncer.optional {
            let data = try await server.getPodcasts()
            let podcasts = try SubsonicParsers.parsePodcasts(data: data)
            try await ingestor.ingest(podcasts: podcasts)
            for podcast in podcasts { try await pullEpisodes(of: podcast.id) }
        }
    }

    private func pullEpisodes(of podcastId: String) async throws {
        let data = try await server.getPodcast(id: podcastId)
        try await ingestor.ingest(episodes: SubsonicParsers.parsePodcastEpisodes(data: data, podcastId: podcastId))
    }

    @discardableResult
    public func syncPlaylistCatalog() async throws -> [String] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let playlistsData = try await server.getPlaylists()
        let playlists = try SubsonicParsers.parsePlaylists(data: playlistsData)
        try await ingestor.ingest(playlists: playlists)
        return playlists.map(\.id)
    }

    public func listMusicFolders() async throws -> [RemoteMusicFolder] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getMusicFolders()
        return try SubsonicParsers.parseMusicFolders(data: data)
    }

    public func listMusicDirectory(folderId: String?) async throws -> [DirectoryEntry] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        guard let folderId else {
            let folders = try await listMusicFolders()
            // A list of one is a detour.
            if folders.count == 1 { return try await indexes(ofMusicFolder: folders[0].id) }
            return folders.map {
                DirectoryEntry(id: Self.musicFolderPrefix + $0.id, name: $0.name, kind: .folder)
            }
        }
        if folderId.hasPrefix(Self.musicFolderPrefix) {
            return try await indexes(ofMusicFolder: String(folderId.dropFirst(Self.musicFolderPrefix.count)))
        }
        let data = try await server.getMusicDirectory(id: folderId)
        return try SubsonicParsers.parseMusicDirectory(data: data)
    }

    /// Marks the top-level music folders. They are numbered apart from the directories in
    /// them, and are opened with another request.
    private static let musicFolderPrefix = "musicFolder:"

    private func indexes(ofMusicFolder id: String) async throws -> [DirectoryEntry] {
        try SubsonicParsers.parseIndexes(data: try await server.getIndexes(musicFolderId: id))
    }
}

extension SubsonicLibrarySyncer: SimilarSongProviding {
    public func similarSongs(toSongId id: String, count: Int) async throws -> [IngestSong] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getSimilarSongs(id: id, count: count)
        return try SubsonicParsers.parseSongList(data: data)
    }
}

extension SubsonicLibrarySyncer: TopSongProviding {
    public func topSongs(artistId: String, artistName: String, count: Int) async throws -> [IngestSong] {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        let data = try await server.getTopSongs(artist: artistName, id: artistId, count: count)
        return try SubsonicParsers.parseSongList(data: data)
    }
}

extension SubsonicLibrarySyncer: PlayQueueSyncing {
    @discardableResult
    public func savePlayQueue(_ snapshot: PlayQueueSnapshot) async throws -> PlayQueueSnapshot {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        return try await server.savePlayQueue(snapshot)
    }

    public func fetchPlayQueue() async throws -> RemotePlayQueue? {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())
        return try await server.fetchPlayQueue()
    }
}

extension SubsonicLibrarySyncer: RandomSongProviding {
    /// Navidrome's native list endpoint pages a seeded random ordering, so it can be
    /// asked for as much as any other bulk page. Plain Subsonic tops out at 500.
    public var randomSongBatchLimit: Int {
        native == nil ? SubsonicServerApi.randomSongsMaxSize : CommonLibrarySyncer.defaultPageSize
    }

    public func randomSongs(count: Int, after cursor: RandomSongCursor?) async throws -> RandomSongBatch {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())

        if let native {
            do {
                return try await randomSongsInBulk(native, count: count, after: cursor)
            } catch {
                // Same bargain as the bulk track sync: the native API is undocumented
                // and can change under us, so anything unexpected drops to Subsonic.
                await EventLogger.shared.warning(
                    "shuffle",
                    "Navidrome random songs failed, falling back to getRandomSongs: \(error.localizedDescription)"
                )
            }
        }

        let data = try await server.getRandomSongs(size: count)
        let songs = try SubsonicParsers.parseSongList(data: data)
        // `getRandomSongs` takes no offset, so there is no cursor to carry forward — the
        // next call is a fresh draw. Only an empty response means there is nothing left.
        return RandomSongBatch(songs: songs, cursor: nil, isExhausted: songs.isEmpty)
    }

    private func randomSongsInBulk(
        _ native: NavidromeNativeApi,
        count: Int,
        after cursor: RandomSongCursor?
    ) async throws -> RandomSongBatch {
        if !native.isAuthenticated {
            try await native.authenticate()
        }

        // A seed per session, reused for every page: without it the server re-draws the
        // ordering each request and consecutive pages would return the same tracks.
        let seed = cursor?.seed ?? CryptoHelpers.randomSalt(length: 12)
        let offset = cursor?.offset ?? 0
        let page = try await native.randomSongs(seed: seed, offset: offset, limit: count)

        let nextOffset = offset + page.rowIds.count
        let total = page.total ?? cursor?.total
        let isExhausted = page.rowIds.count < count || total.map { nextOffset >= $0 } == true

        return RandomSongBatch(
            songs: page.songs,
            cursor: RandomSongCursor(seed: seed, offset: nextOffset, total: total),
            isExhausted: isExhausted
        )
    }
}

extension SubsonicLibrarySyncer: LyricsProviding {
    public func fetchLyrics(playableId: String) async throws -> String? {
        try CommonLibrarySyncer.requireNetwork(isConnected: isConnected())

        if let data = try? await server.getLyricsBySongId(id: playableId),
           let text = try? SubsonicParsers.parseLyrics(data: data) {
            return text
        }

        // Thrown rather than taken for "no lyrics", so a dropped connection can be told apart.
        let song = try SubsonicParsers.parseSong(data: try await server.getSong(id: playableId))
        guard let artist = song?.artistName, let title = song?.title, !artist.isEmpty, !title.isEmpty else { return nil }
        let data = try await server.getLyrics(artist: artist, title: title)
        return try SubsonicParsers.parseLyrics(data: data)
    }
}
