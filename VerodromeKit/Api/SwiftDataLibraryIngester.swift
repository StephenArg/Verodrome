import Foundation
import SwiftData

/// Writes server library data into SwiftData on its own background context.
///
/// This is a `ModelActor` on purpose: ingest work is heavy (a `beginBatch` alone fetches
/// every entity in the library into lookup dictionaries), and when it ran on the main
/// actor every "background" sync blocked the UI in multi-second stretches — the app's
/// long-standing scroll lag. All reads and writes here happen on this actor's serial
/// executor against a dedicated `ModelContext`; the main context sees the results once
/// each batch saves.
public actor SwiftDataLibraryIngester: LibraryIngesting, ModelActor {
    public nonisolated let modelContainer: ModelContainer
    public nonisolated let modelExecutor: any ModelExecutor

    private let accountInfo: AccountInfo
    private let apiType: ApiType
    private let onProgress: (@Sendable (String) -> Void)?
    private let removedSongs: RemovedSongs

    /// When true (set by `beginSync`), finishSync prunes albums, artists and playlists
    /// not seen during this sync.
    private var isFullSync = false
    private var seenAlbumIds = Set<String>()
    private var seenArtistIds = Set<String>()
    private var seenPlaylistIds = Set<String>()
    /// Nil until the server has listed them, which not every server can.
    private var seenRadioIds: Set<String>?
    private var seenPodcastIds: Set<String>?

    /// Repository and account resolved lazily on the actor: the init runs on the caller's
    /// executor, so no context work is allowed there.
    private var session: (repository: LibraryRepository, account: Account)?

    public init(
        modelContainer: ModelContainer,
        accountInfo: AccountInfo,
        apiType: ApiType,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            modelContainer: modelContainer,
            accountInfo: accountInfo,
            apiType: apiType,
            removedSongs: .shared,
            onProgress: onProgress
        )
    }

    init(
        modelContainer: ModelContainer,
        accountInfo: AccountInfo,
        apiType: ApiType,
        removedSongs: RemovedSongs,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) {
        self.modelContainer = modelContainer
        self.removedSongs = removedSongs
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        self.modelExecutor = DefaultSerialModelExecutor(modelContext: context)
        self.accountInfo = accountInfo
        self.apiType = apiType
        self.onProgress = onProgress
    }

    private func makeSession() throws -> (repository: LibraryRepository, account: Account) {
        if let session { return session }
        let repository = LibraryRepository(context: modelContext)
        let account = try repository.getOrCreateAccount(info: accountInfo, apiType: apiType)
        let made = (repository, account)
        session = made
        return made
    }

    public func beginSync() async throws {
        let (repository, _) = try makeSession()
        isFullSync = true
        seenAlbumIds.removeAll()
        seenArtistIds.removeAll()
        seenPlaylistIds.removeAll()
        seenRadioIds = nil
        seenPodcastIds = nil
        try repository.beginBatch()
    }

    public func finishSync() async throws {
        let (repository, account) = try makeSession()
        // Navidrome 0.66 answers an empty library with success where it used to fail with
        // error 70. A lost library assignment or a rebuilt database looks the same as
        // "everything was deleted", and pruning on it would remove all that isn't
        // downloaded, so leave what's here alone and say so.
        if isFullSync, seenAlbumIds.isEmpty, seenArtistIds.isEmpty,
           try repository.hasAlbums(account: account) {
            try await cancelSync()
            throw LibrarySyncerError.server(
                "The server returned an empty library, so nothing was removed from this device. Check that your account still has access to its music library."
            )
        }
        if isFullSync {
            let context = repository.context
            let prunedAlbums = try LibraryPruner.pruneAlbums(
                account: account,
                keepingRemoteIds: seenAlbumIds,
                context: context
            )
            // After albums, so an artist whose albums were just removed goes with them.
            let prunedArtists = try LibraryPruner.pruneArtists(
                account: account,
                keepingRemoteIds: seenArtistIds,
                context: context
            )
            let prunedPlaylists = try LibraryPruner.prunePlaylists(
                account: account,
                keepingRemoteIds: seenPlaylistIds,
                context: context
            )
            if prunedAlbums + prunedArtists + prunedPlaylists > 0 {
                onProgress?("Pruned \(prunedAlbums) albums, \(prunedArtists) artists, \(prunedPlaylists) playlists")
            }
            if let seenRadioIds {
                _ = try LibraryPruner.pruneRadios(account: account, keepingRemoteIds: seenRadioIds, context: context)
            }
            if let seenPodcastIds {
                _ = try LibraryPruner.prunePodcasts(account: account, keepingRemoteIds: seenPodcastIds, context: context)
            }
        }
        try backfillArtistCounts(repository: repository, account: account)
        try backfillGenreCounts(repository: repository, account: account)
        try backfillGenreArtwork(repository: repository, account: account)
        isFullSync = false
        try repository.endBatch()
    }

    public func cancelSync() async throws {
        // `finishSync` cancels by itself on an empty library and then throws, which brings
        // the syncer here a second time. Only the call that finds a sync open may close
        // its batch, or it would close someone else's.
        guard isFullSync else { return }
        isFullSync = false
        try makeSession().repository.endBatch()
    }

    public func ingest(genres: [IngestGenre]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        for item in genres {
            _ = try repository.getOrCreateGenre(
                remoteId: item.id,
                name: item.name,
                account: account,
                albumCount: item.albumCount,
                songCount: item.songCount
            )
        }
        onProgress?("Genres: \(genres.count)")
    }

    public func ingest(artists: [IngestArtist]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        var processed = 0
        for item in artists {
            seenArtistIds.insert(item.id)
            let artist = try repository.getOrCreateArtist(remoteId: item.id, name: item.name, account: account)
            if let albumCount = item.albumCount { artist.albumCount = albumCount }
            if let songCount = item.songCount { artist.songCount = songCount }
            if let artId = item.artId { artist.artworkToken = artId }
            if let rating = item.rating { artist.rating = rating }
            if let isFavorite = item.isFavorite { artist.isFavorite = isFavorite }
            processed += 1
            if processed % 200 == 0 {
                await Task.yield()
            }
        }
        onProgress?("Artists: \(artists.count)")
    }

    public func ingest(albums: [IngestAlbum]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        var processed = 0
        for item in albums {
            seenAlbumIds.insert(item.id)
            var artist: Artist?
            if let artistId = item.artistId {
                seenArtistIds.insert(artistId)
                artist = try repository.getOrCreateArtist(remoteId: artistId, name: item.artistName ?? "Unknown", account: account)
            }
            let album = try repository.getOrCreateAlbum(
                remoteId: item.id,
                title: item.name,
                account: account,
                artist: artist,
                year: item.year
            )
            if let songCount = item.songCount { album.trackCount = songCount }
            if let rating = item.rating { album.rating = rating }
            if let artId = item.artId {
                applyAlbumArtwork(artId, to: album)
            }
            if let artistName = item.artistName, !artistName.isEmpty {
                album.artistName = artistName
            }
            if let genreId = item.genreIds.first {
                let existingName = (try? repository.fetchGenres(account: account)
                    .first(where: { $0.remoteId == genreId })?.name) ?? genreId
                let genre = try repository.getOrCreateGenre(remoteId: genreId, name: existingName, account: account)
                album.genreName = genre.name
                assignGenreArtwork(genre, from: item.artId)
            } else if let genreName = item.genreName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !genreName.isEmpty {
                let genre = try repository.getOrCreateGenre(remoteId: genreName, name: genreName, account: account)
                album.genreName = genre.name
                assignGenreArtwork(genre, from: item.artId)
            }
            processed += 1
            if processed % 200 == 0 {
                await Task.yield()
            }
        }
        onProgress?("Albums: \(albums.count)")
    }

    public func ingest(songs: [IngestSong]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        removedSongs.restore(songs.lazy.map { Song.makeCompoundRemoteId(account: account, remoteId: $0.id) })
        var processed = 0
        for item in songs {
            var album: Album?
            var artist: Artist?
            if let artistId = item.artistId {
                artist = try repository.getOrCreateArtist(remoteId: artistId, name: item.artistName ?? "Unknown", account: account)
            }
            if let albumId = item.albumId {
                seenAlbumIds.insert(albumId)
                // The album belongs to its album artist. A track's own artist (a guest,
                // a "A • B" credit) must not take it over: that flipped the album
                // header between the two and filed the album under the wrong artist.
                var albumArtist: Artist?
                if let albumArtistId = item.albumArtistId, !albumArtistId.isEmpty {
                    albumArtist = try repository.getOrCreateArtist(
                        remoteId: albumArtistId,
                        name: item.albumArtistName ?? item.artistName ?? "Unknown",
                        account: account
                    )
                }
                let stored = try repository.getOrCreateAlbum(
                    remoteId: albumId,
                    title: item.albumName ?? "Unknown",
                    account: account,
                    artist: albumArtist,
                    year: nil
                )
                album = stored
                if let albumArtistName = item.albumArtistName, !albumArtistName.isEmpty {
                    stored.artistName = albumArtistName
                } else if stored.artist == nil, let artist {
                    // Nothing better known yet; the catalog's album artist replaces it.
                    stored.artist = artist
                    stored.artistName = artist.name
                } else if stored.artistName?.isEmpty != false {
                    stored.artistName = item.artistName
                }
                if let artId = item.artId,
                   stored.artworkToken == nil || stored.artworkToken?.isEmpty == true {
                    applyAlbumArtwork(artId, to: stored)
                }
            }
            let song = try repository.getOrCreateSong(
                remoteId: item.id,
                title: item.title,
                account: account,
                album: album,
                artist: artist,
                track: item.trackNumber
            )
            if let duration = item.duration { song.playDuration = duration }
            // Only when the response carried a value: a parser that doesn't supply one
            // must not reset plays counted locally or a rating set from this device.
            if let playCount = item.playCount { song.playCount = playCount }
            if let rating = item.rating { song.rating = rating }
            if let isFavorite = item.isFavorite { song.isFavorite = isFavorite }
            if let bitrate = item.bitrate { song.bitrate = bitrate }
            if let credits = item.creditsRaw { song.creditsRaw = credits }
            if let gain = item.replayGainDb {
                song.replayGainDb = gain
                song.replayGainPeak = item.replayGainPeak
            }
            if let sampleRate = item.sampleRate { song.sampleRate = sampleRate }
            if let bitDepth = item.bitDepth { song.bitDepth = bitDepth }
            song.contentType = item.format
            song.artistName = item.artistName
            song.albumTitle = item.albumName
            // Prefer the album's cover so every track on a record shares one artwork
            // identity. Servers such as Navidrome hand each song its own `coverArt` id
            // that serves the same picture, which made the player treat an in-album skip
            // as new art and reload it.
            if let albumArt = album?.artworkToken, !albumArt.isEmpty {
                song.artworkToken = albumArt
            } else if let artId = item.artId, !artId.isEmpty {
                song.artworkToken = artId
                // Song arrived with art before the album did — lift it so later tracks
                // (and list fallbacks) share one identity.
                if let album, album.artworkToken == nil || album.artworkToken?.isEmpty == true {
                    applyAlbumArtwork(artId, to: album)
                }
            }
            if let disc = item.discNumber { song.disc = disc }
            // Inherit album genre so genre detail can find tracks by genreName.
            if (song.genreName == nil || song.genreName?.isEmpty == true),
               let genreName = album?.genreName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !genreName.isEmpty {
                song.genreName = genreName
            }

            processed += 1
            if processed % 200 == 0 {
                await Task.yield()
            }
        }
        onProgress?("Songs: \(songs.count)")
    }

    public func ingest(playlists: [IngestPlaylist]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        for item in playlists {
            seenPlaylistIds.insert(item.id)
            let playlist = try repository.getOrCreatePlaylist(remoteId: item.id, name: item.name, account: account)
            if let artId = item.artId, !artId.isEmpty {
                playlist.artworkToken = artId
            }
            // A smart playlist stays smart even if a later response omits the marker.
            if item.isSmart { playlist.isSmart = true }
            // Taken only from what the server states, and re-derived on every sync so a
            // wrong answer can't outlive the response that caused it. Comparing `owner`
            // against the account name was tried and is not safe: the server reports its
            // own canonical spelling, and guessing wrong hides playlists that are fine to
            // edit. `readonly` already covers other people's playlists on servers that
            // report it, and a refused edit covers the ones that don't.
            playlist.isEditable = !(playlist.isSmart || item.isReadOnly)
            if let songIds = item.songIds {
                // Detail responses include an entry list, which may be empty when the
                // playlist was cleared on the server. Catalog rows use nil instead so
                // they cannot wipe a cached track list.
                let songs = songIds.compactMap { try? repository.resolveSong(remoteId: $0, account: account) }
                try repository.replacePlaylistItems(playlist, with: songs)
                if playlist.artworkToken == nil || playlist.artworkToken?.isEmpty == true {
                    playlist.artworkToken = songs
                        .compactMap { $0.artworkToken ?? $0.album?.artworkToken }
                        .first
                }
            } else if let songCount = item.songCount, playlist.items.isEmpty {
                // Catalog responses have no entries. When we already hold a detailed track
                // list locally (after add/remove), that count is fresher than getPlaylists.
                playlist.songCount = songCount
            }
        }
        onProgress?("Playlists: \(playlists.count)")
    }

    public func ingest(podcasts: [IngestPodcast]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        seenPodcastIds = (seenPodcastIds ?? []).union(podcasts.map(\.id))
        for item in podcasts {
            let podcast = try repository.getOrCreatePodcast(remoteId: item.id, title: item.title, account: account)
            if let artId = item.artId { podcast.artworkToken = artId }
            if let description = item.description { podcast.descriptionText = description }
        }
        onProgress?("Podcasts: \(podcasts.count)")
    }

    public func ingest(episodes: [IngestPodcastEpisode]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        var touched: [String: Podcast] = [:]
        defer {
            for podcast in touched.values { podcast.episodeCount = podcast.episodes.newestFirst().count }
        }
        for item in episodes {
            let podcast = try podcast(item.podcastId, in: repository, account: account)
            let episode = try repository.getOrCreatePodcastEpisode(
                remoteId: item.id,
                title: item.title,
                account: account,
                podcast: podcast
            )
            episode.remoteStatus = .available
            if let duration = item.duration { episode.playDuration = duration }
            if let published = item.publishDate { episode.publishedAt = published }
            touched[podcast.compoundRemoteId] = podcast
            if let artId = item.artId, podcast.artworkToken == nil || podcast.artworkToken?.isEmpty == true {
                podcast.artworkToken = artId
            }
        }
    }

    /// The podcast as it is, or a stand-in until the catalog names it.
    private func podcast(_ remoteId: String, in repository: LibraryRepository, account: Account) throws -> Podcast {
        let id = Podcast.makeCompoundRemoteId(account: account, remoteId: remoteId)
        if let stored = try repository.batch?.podcasts[id] ?? repository.fetchPodcast(compoundRemoteId: id) {
            return stored
        }
        return try repository.getOrCreatePodcast(remoteId: remoteId, title: "Podcast", account: account)
    }

    public func ingest(radios: [IngestRadio]) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }
        seenRadioIds = (seenRadioIds ?? []).union(radios.map(\.id))
        for item in radios {
            let radio = try repository.getOrCreateRadio(
                remoteId: item.id,
                name: item.name,
                account: account,
                streamURL: item.streamURL
            )
            radio.homepageURL = item.homepageURL
            if let artId = item.artId { radio.artworkToken = artId }
        }
        onProgress?("Radios: \(radios.count)")
    }

    // The rank and favorite appliers resolve each row by a direct fetch, so they skip
    // `beginBatch`: its lookup tables load every artist, album and song in the library,
    // which these never read.

    /// Another account's ranks and favorites are its own server's to change.
    private static func only(_ account: Account) -> LibraryFilter { LibraryFilter(catalog: [account.compoundKey]) }

    public func applyNewestAlbumRanks(_ orderedRemoteIds: [String]) async throws {
        let (repository, account) = try makeSession()
        // Only touch previously ranked + newly ranked rows (not the entire library).
        let previouslyRanked = try repository.fetchNewestAlbums(in: Self.only(account))
        for album in previouslyRanked {
            album.newestIndex = 0
        }
        for (offset, remoteId) in orderedRemoteIds.enumerated() {
            if let album = try repository.resolveAlbum(remoteId: remoteId, account: account) {
                album.newestIndex = offset + 1
            }
        }
        try repository.saveIfNotBatching()
    }

    public func applyRecentAlbumRanks(_ orderedRemoteIds: [String]) async throws {
        let (repository, account) = try makeSession()
        let previouslyRanked = try repository.fetchRecentAlbums(in: Self.only(account))
        for album in previouslyRanked {
            album.recentIndex = 0
        }
        for (offset, remoteId) in orderedRemoteIds.enumerated() {
            if let album = try repository.resolveAlbum(remoteId: remoteId, account: account) {
                album.recentIndex = offset + 1
            }
        }
        try repository.saveIfNotBatching()
    }

    public func applyFavoriteAlbums(_ remoteIds: [String]) async throws {
        let (repository, account) = try makeSession()
        let favored = Set(remoteIds)
        let currentlyFavorite = try repository.fetchFavoriteAlbums(in: Self.only(account))
        for album in currentlyFavorite where !favored.contains(album.remoteId) {
            album.isFavorite = false
        }
        for remoteId in remoteIds {
            if let album = try repository.resolveAlbum(remoteId: remoteId, account: account) {
                album.isFavorite = true
            }
        }
        try repository.saveIfNotBatching()
    }

    public func applyFavoriteSongs(_ remoteIds: [String]) async throws {
        let (repository, account) = try makeSession()
        let favored = Set(remoteIds)
        // Account-scoped: another library's likes must not clear this one's.
        let currentlyFavorite = try repository.fetchSongs(account: account, favoritesOnly: true)
        for song in currentlyFavorite where !favored.contains(song.remoteId) {
            song.isFavorite = false
        }
        for remoteId in remoteIds {
            if let song = try repository.resolveSong(remoteId: remoteId, account: account) {
                song.isFavorite = true
            }
        }
        try repository.saveIfNotBatching()
    }

    public func albumRemoteIdsWithSongs(_ remoteIds: [String]) async throws -> Set<String> {
        let (repository, account) = try makeSession()
        var stored = Set<String>()
        for remoteId in remoteIds {
            if let album = try repository.resolveAlbum(remoteId: remoteId, account: account),
               !album.songs.isEmpty {
                stored.insert(remoteId)
            }
        }
        return stored
    }

    public func applyArtistRoles(_ index: ArtistRoleIndex) async throws {
        let (repository, account) = try makeSession()
        try repository.beginBatch()
        defer { try? repository.endBatch() }

        var remaining = index.entries
        var processed = 0
        var pruned = 0
        for artist in try repository.fetchArtists(account: account) {
            let entry = remaining.removeValue(forKey: artist.remoteId)
            let wasCredited = !artist.rolesRaw.isEmpty
            let encoded = ArtistRoleIndex.encode(entry?.roles ?? [])
            if artist.rolesRaw != encoded { artist.rolesRaw = encoded }
            // Credited before, credited nowhere now, and nothing else holds it: a
            // credit-only artist the server dropped. The catalog prune keeps these while
            // their roles stand, so this pass is where they go.
            if wasCredited, LibraryPruner.isOrphan(artist) {
                repository.batch?.artists[artist.compoundRemoteId] = nil
                repository.context.delete(artist)
                pruned += 1
                continue
            }
            if let entry { Self.fillMissingCounts(artist, from: entry) }
            processed += 1
            if processed % 200 == 0 { await Task.yield() }
        }

        // Credited only in a role the catalog's artist list leaves out (composers and
        // the like). Without a row here the role filter would have nothing to show.
        for (id, entry) in remaining where !entry.name.isEmpty {
            let artist = try repository.getOrCreateArtist(remoteId: id, name: entry.name, account: account)
            artist.rolesRaw = ArtistRoleIndex.encode(entry.roles)
            Self.fillMissingCounts(artist, from: entry)
            processed += 1
            if processed % 200 == 0 { await Task.yield() }
        }
        onProgress?("Artist roles: \(index.entries.count)" + (pruned > 0 ? ", pruned \(pruned) uncredited artists" : ""))
    }

    public func removeSongs(ofAlbum albumId: String, except remoteIds: Set<String>) async throws {
        let (repository, account) = try makeSession()
        guard let album = try repository.resolveAlbum(remoteId: albumId, account: account) else { return }
        remove(album.songs.filter { !remoteIds.contains($0.remoteId) })
        // Navidrome goes on counting the songs it has lost, which would read as an album that
        // isn't fully stored yet.
        if album.trackCount != remoteIds.count {
            album.trackCount = remoteIds.count
            try repository.saveIfNotBatching()
        }
    }

    public func removeSongs(except remoteIds: Set<String>) async throws {
        // Nothing at all looks the same as a library this account has lost its access to.
        guard !remoteIds.isEmpty else { return }
        let (repository, account) = try makeSession()
        remove(try repository.fetchSongs(account: account).filter { !remoteIds.contains($0.remoteId) })
    }

    public func removeEpisodes(ofPodcast podcastId: String, except remoteIds: Set<String>) async throws {
        let (repository, account) = try makeSession()
        let id = Podcast.makeCompoundRemoteId(account: account, remoteId: podcastId)
        guard let podcast = try repository.fetchPodcast(compoundRemoteId: id) else { return }
        // Only marked, since the podcast's screen may be holding them.
        for episode in podcast.episodes where !remoteIds.contains(episode.remoteId) {
            episode.remoteStatus = .missing
        }
        podcast.episodeCount = podcast.episodes.newestFirst().count
        try repository.saveIfNotBatching()
    }

    private func remove(_ songs: [Song]) {
        let gone = songs.filter { !$0.isKeptOnDevice }.map(\.compoundRemoteId)
        guard !gone.isEmpty else { return }
        removedSongs.add(gone)
        onProgress?("Removed \(gone.count) songs the server no longer has")
    }

    /// Credit-only artists have no albums of their own, so the catalog never counted
    /// them. Their credited tracks are the honest number to show.
    private static func fillMissingCounts(_ artist: Artist, from entry: ArtistRoleIndex.Entry) {
        if artist.albumCount == 0 { artist.albumCount = entry.albumIds.count }
        if artist.songCount == 0 { artist.songCount = entry.songIds.count }
    }

    private func assignGenreArtwork(_ genre: Genre, from artId: String?) {
        guard genre.artworkToken == nil || genre.artworkToken?.isEmpty == true,
              let artId, !artId.isEmpty else { return }
        genre.artworkToken = artId
    }

    /// Writes the album cover and mirrors it onto tracks that still need one — or that
    /// still hold a previous token (Ampache signed URLs rotate; leaving the old URL on
    /// songs leaves their rows blank after expiry).
    private func applyAlbumArtwork(_ artId: String, to album: Album) {
        guard !artId.isEmpty else { return }
        let previous = album.artworkToken
        guard previous != artId else {
            // Same token, but songs ingested earlier may still be empty.
            for song in album.songs where song.artworkToken == nil || song.artworkToken?.isEmpty == true {
                song.artworkToken = artId
            }
            return
        }
        album.artworkToken = artId
        for song in album.songs {
            if song.artworkToken == nil || song.artworkToken?.isEmpty == true || song.artworkToken == previous {
                song.artworkToken = artId
            }
        }
    }

    /// Subsonic `getArtists` has no songCount; Ampache sometimes omits it too.
    /// Recompute from local albums so list rows stay accurate after catalog sync.
    private func backfillArtistCounts(repository: LibraryRepository, account: Account) throws {
        let artists = try repository.fetchArtists(account: account)
        guard !artists.isEmpty else { return }

        let albums = try repository.fetchAlbums(account: account)
        var albumCounts: [String: Int] = [:]
        var songCounts: [String: Int] = [:]
        for album in albums {
            guard let artistKey = album.artist?.compoundRemoteId else { continue }
            albumCounts[artistKey, default: 0] += 1
            let tracks = album.trackCount > 0 ? album.trackCount : album.songs.count
            songCounts[artistKey, default: 0] += tracks
        }

        for artist in artists {
            let key = artist.compoundRemoteId
            // Prefer local album linkage when present; keep server values otherwise.
            if let albums = albumCounts[key], albums > 0 {
                artist.albumCount = albums
            }
            if let songs = songCounts[key], songs > 0 {
                artist.songCount = songs
            }
        }
    }

    /// Derive album/song counts from locally tagged albums when the server omit-
    /// ted them (or genres were created only as album-tag stubs).
    private func backfillGenreCounts(repository: LibraryRepository, account: Account) throws {
        let genres = try repository.fetchGenres(account: account)
        guard !genres.isEmpty else { return }

        let albums = try repository.fetchAlbums(account: account)
        var albumCounts: [String: Int] = [:]
        var songCounts: [String: Int] = [:]
        for album in albums {
            guard let name = album.genreName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            albumCounts[name, default: 0] += 1
            let tracks = album.trackCount > 0 ? album.trackCount : album.songs.count
            songCounts[name, default: 0] += tracks
        }

        for genre in genres {
            if let albums = albumCounts[genre.name] {
                genre.albumCount = albums
            }
            if let songs = songCounts[genre.name] {
                genre.songCount = songs
            }
        }
    }

    /// Fill missing genre art from any album already tagged with that genre name.
    private func backfillGenreArtwork(repository: LibraryRepository, account: Account) throws {
        let genres = try repository.fetchGenres(account: account)
        let context = repository.context
        for genre in genres where genre.artworkToken == nil || genre.artworkToken?.isEmpty == true {
            let name = genre.name
            var descriptor = FetchDescriptor<Album>(
                predicate: #Predicate<Album> { album in
                    album.genreName == name
                }
            )
            descriptor.fetchLimit = 24
            let albums = try Self.only(account).fetch(descriptor, in: context)
            if let token = albums.compactMap(\.artworkToken).first(where: { !$0.isEmpty }) {
                genre.artworkToken = token
            }
        }
    }
}
