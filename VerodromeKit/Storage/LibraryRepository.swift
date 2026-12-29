import Foundation
import SwiftData

public enum LibraryRepositoryError: Error, Sendable {
    case accountNotFound
    case entityNotFound
}

/// Deliberately not `@MainActor`: the repository is bound to whatever `ModelContext` it
/// was given, and must run wherever that context lives — the main actor for UI callers,
/// the ingest actor for sync. Instances must not cross isolation domains.
public final class LibraryRepository {
    public let context: ModelContext

    /// Opt-in batch mode: preloads compound-id -> model dictionaries so `getOrCreate*`
    /// calls become O(1) lookups instead of per-item fetches, and `save()` is deferred
    /// until `endBatch()`. Nested `beginBatch`/`endBatch` calls are supported; the
    /// dictionaries are only torn down by the outermost `endBatch`.
    struct Batch {
        var artists: [String: Artist] = [:]
        var albums: [String: Album] = [:]
        var songs: [String: Song] = [:]
        var genres: [String: Genre] = [:]
        var playlists: [String: Playlist] = [:]
        var podcasts: [String: Podcast] = [:]
        var episodes: [String: PodcastEpisode] = [:]
        var radios: [String: Radio] = [:]
    }

    var batch: Batch?
    var batchDepth = 0

    public init(context: ModelContext) {
        self.context = context
    }

    @MainActor
    public convenience init(storage: PersistentStorage = .shared) {
        self.init(context: storage.mainContext)
    }

    // MARK: - Batch

    /// Begin a batch. Preloads one fetch per entity type into in-memory dictionaries.
    /// Nested calls reuse the already-loaded dictionaries without re-fetching.
    public func beginBatch() throws {
        if batchDepth == 0 {
            batch = try loadBatch()
        }
        batchDepth += 1
    }

    /// End a batch. Saves pending changes and clears the dictionaries on the
    /// outermost exit. Safe to call without a matching `beginBatch` (no-op).
    public func endBatch() throws {
        guard batchDepth > 0 else { return }
        batchDepth -= 1
        if batchDepth == 0 {
            try save()
            batch = nil
        }
    }

    func loadBatch() throws -> Batch {
        var batch = Batch()
        for artist in try context.fetch(FetchDescriptor<Artist>()) {
            batch.artists[artist.compoundRemoteId] = artist
        }
        for album in try context.fetch(FetchDescriptor<Album>()) {
            // One-shot backfill: albums synced before `artistName` was denormalized.
            if album.artistName == nil, let artist = album.artist {
                album.artistName = artist.name
            }
            batch.albums[album.compoundRemoteId] = album
        }
        for song in try context.fetch(FetchDescriptor<Song>()) {
            batch.songs[song.compoundRemoteId] = song
        }
        for genre in try context.fetch(FetchDescriptor<Genre>()) {
            batch.genres[genre.compoundRemoteId] = genre
        }
        for playlist in try context.fetch(FetchDescriptor<Playlist>()) {
            batch.playlists[playlist.compoundRemoteId] = playlist
        }
        for podcast in try context.fetch(FetchDescriptor<Podcast>()) {
            batch.podcasts[podcast.compoundRemoteId] = podcast
        }
        for episode in try context.fetch(FetchDescriptor<PodcastEpisode>()) {
            batch.episodes[episode.compoundRemoteId] = episode
        }
        for radio in try context.fetch(FetchDescriptor<Radio>()) {
            batch.radios[radio.compoundRemoteId] = radio
        }
        return batch
    }

    /// Saves only when no batch is active. Inside a batch, the caller is responsible
    /// for saving at the end (via `endBatch` or explicitly).
    @inline(__always)
    func saveIfNotBatching() throws {
        guard batchDepth == 0 else { return }
        try save()
    }

    // MARK: - Account

    @discardableResult
    public func getOrCreateAccount(info: AccountInfo, apiType: ApiType = .notDetected) throws -> Account {
        if let existing = try fetchAccount(key: info.key) {
            existing.serverUrl = info.serverURL
            existing.userName = info.username
            existing.apiType = apiType
            existing.updatedAt = .now
            try save()
            return existing
        }

        let account = Account(
            serverUrl: info.serverURL,
            serverHash: info.key.serverHash,
            userHash: info.key.userHash,
            userName: info.username,
            apiType: apiType
        )
        context.insert(account)
        try save()
        return account
    }

    public func fetchAccount(key: AccountInfo.Key) throws -> Account? {
        let compoundKey = key.storageKey
        var descriptor = FetchDescriptor<Account>(
            predicate: #Predicate { $0.compoundKey == compoundKey }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    // MARK: - Artists

    public func fetchArtists(account: Account, favoritesOnly: Bool = false) throws -> [Artist] {
        let accountID = account.persistentModelID
        let all = try context.fetch(FetchDescriptor<Artist>(sortBy: [SortDescriptor(\Artist.sortName)]))
        return all.filter { artist in
            guard artist.account?.persistentModelID == accountID else { return false }
            return favoritesOnly ? artist.isFavorite : true
        }
    }

    @discardableResult
    public func getOrCreateArtist(remoteId: String, name: String, account: Account) throws -> Artist {
        let compoundRemoteId = Artist.makeCompoundRemoteId(account: account, remoteId: remoteId)
        if let existing = try batch?.artists[compoundRemoteId] ?? fetchArtist(compoundRemoteId: compoundRemoteId) {
            existing.name = name
            existing.sortName = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            existing.updatedAt = .now
            batch?.artists[compoundRemoteId] = existing
            try saveIfNotBatching()
            return existing
        }
        let artist = Artist(remoteId: remoteId, name: name, account: account)
        context.insert(artist)
        batch?.artists[compoundRemoteId] = artist
        try saveIfNotBatching()
        return artist
    }

    public func fetchArtist(compoundRemoteId: String) throws -> Artist? {
        var descriptor = FetchDescriptor<Artist>(
            predicate: #Predicate { $0.compoundRemoteId == compoundRemoteId }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    // MARK: - Albums

    public func fetchAlbums(account: Account, artist: Artist? = nil, favoritesOnly: Bool = false) throws -> [Album] {
        let accountID = account.persistentModelID
        let all = try context.fetch(
            FetchDescriptor<Album>(
                sortBy: [
                    SortDescriptor(\Album.sortTitle),
                    SortDescriptor(\Album.year, order: .reverse)
                ]
            )
        )
        return all.filter { album in
            guard album.account?.persistentModelID == accountID else { return false }
            if favoritesOnly && !album.isFavorite { return false }
            if let artist, album.artist?.persistentModelID != artist.persistentModelID { return false }
            return true
        }
    }

    /// Whether the account has any album stored, without loading the album table.
    public func hasAlbums(account: Account) throws -> Bool {
        let prefix = Album.makeCompoundRemoteId(account: account, remoteId: "")
        var descriptor = FetchDescriptor<Album>(
            predicate: #Predicate { $0.compoundRemoteId.starts(with: prefix) }
        )
        descriptor.fetchLimit = 1
        return try context.fetchCount(descriptor) > 0
    }

    /// Favorite albums of the accounts in `filter`. `limit` keeps Popular warmup off the
    /// whole starred catalog.
    public func fetchFavoriteAlbums(limit: Int? = nil, in filter: LibraryFilter = .everything) throws -> [Album] {
        var descriptor = FetchDescriptor<Album>(
            predicate: #Predicate { $0.isFavorite == true },
            sortBy: [SortDescriptor(\Album.sortTitle)]
        )
        if let limit { descriptor.fetchLimit = max(0, limit) }
        return try filter.fetch(descriptor, in: context)
    }

    /// The albums the servers of the accounts in `filter` list as newest, newest first.
    public func fetchNewestAlbums(in filter: LibraryFilter) throws -> [Album] {
        try filter.fetch(
            FetchDescriptor<Album>(
                predicate: #Predicate { $0.newestIndex > 0 },
                sortBy: [SortDescriptor(\Album.newestIndex)]
            ),
            in: context
        )
    }

    /// The same for the albums played last.
    public func fetchRecentAlbums(in filter: LibraryFilter) throws -> [Album] {
        try filter.fetch(
            FetchDescriptor<Album>(
                predicate: #Predicate { $0.recentIndex > 0 },
                sortBy: [SortDescriptor(\Album.recentIndex)]
            ),
            in: context
        )
    }

    @discardableResult
    public func getOrCreateAlbum(
        remoteId: String,
        title: String,
        account: Account,
        artist: Artist? = nil,
        year: Int? = nil
    ) throws -> Album {
        let compoundRemoteId = Album.makeCompoundRemoteId(account: account, remoteId: remoteId)
        if let existing = try batch?.albums[compoundRemoteId] ?? fetchAlbum(compoundRemoteId: compoundRemoteId) {
            existing.title = title
            existing.sortTitle = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            existing.artist = artist ?? existing.artist
            if let artist { existing.artistName = artist.name }
            existing.year = year ?? existing.year
            existing.updatedAt = .now
            batch?.albums[compoundRemoteId] = existing
            try saveIfNotBatching()
            return existing
        }
        let album = Album(remoteId: remoteId, title: title, account: account, artist: artist)
        album.year = year
        if let artist { album.artistName = artist.name }
        context.insert(album)
        batch?.albums[compoundRemoteId] = album
        try saveIfNotBatching()
        return album
    }

    public func fetchAlbum(compoundRemoteId: String) throws -> Album? {
        var descriptor = FetchDescriptor<Album>(
            predicate: #Predicate { $0.compoundRemoteId == compoundRemoteId }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    public func resolveAlbum(remoteId: String, account: Account) throws -> Album? {
        try fetchAlbum(compoundRemoteId: Album.makeCompoundRemoteId(account: account, remoteId: remoteId))
    }

    // MARK: - Songs

    public func fetchSongs(
        account: Account,
        album: Album? = nil,
        cachedOnly: Bool = false,
        favoritesOnly: Bool = false
    ) throws -> [Song] {
        let accountID = account.persistentModelID
        let all = try context.fetch(
            FetchDescriptor<Song>(
                sortBy: [
                    SortDescriptor(\Song.disc),
                    SortDescriptor(\Song.track),
                    SortDescriptor(\Song.sortTitle)
                ]
            )
        )
        return all.filter { song in
            guard song.account?.persistentModelID == accountID else { return false }
            if let album, song.album?.persistentModelID != album.persistentModelID { return false }
            if cachedOnly && song.relFilePath == nil { return false }
            if favoritesOnly && !song.isFavorite { return false }
            return true
        }
    }

    /// Favorite songs of the accounts in `filter`, by title. `limit` keeps Popular warmup from
    /// loading the song table.
    public func fetchFavoriteSongs(limit: Int? = nil, in filter: LibraryFilter = .everything) throws -> [Song] {
        var descriptor = FetchDescriptor<Song>(
            predicate: #Predicate { $0.isFavorite == true },
            sortBy: [SortDescriptor(\Song.sortTitle)]
        )
        if let limit { descriptor.fetchLimit = max(0, limit) }
        return try filter.fetch(descriptor, in: context)
    }

    @discardableResult
    public func getOrCreateSong(
        remoteId: String,
        title: String,
        account: Account,
        album: Album? = nil,
        artist: Artist? = nil,
        track: Int? = nil
    ) throws -> Song {
        let compoundRemoteId = Song.makeCompoundRemoteId(account: account, remoteId: remoteId)
        if let existing = try batch?.songs[compoundRemoteId] ?? fetchSong(compoundRemoteId: compoundRemoteId) {
            existing.title = title
            existing.sortTitle = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            existing.album = album ?? existing.album
            existing.artist = artist ?? existing.artist
            existing.track = track ?? existing.track
            existing.updatedAt = .now
            batch?.songs[compoundRemoteId] = existing
            try saveIfNotBatching()
            return existing
        }
        let song = Song(remoteId: remoteId, title: title, account: account)
        song.album = album
        song.artist = artist
        song.track = track
        context.insert(song)
        batch?.songs[compoundRemoteId] = song
        try saveIfNotBatching()
        return song
    }

    public func fetchSong(compoundRemoteId: String) throws -> Song? {
        var descriptor = FetchDescriptor<Song>(
            predicate: #Predicate { $0.compoundRemoteId == compoundRemoteId }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// The song behind an id from the queue, a download or a cache. `accountKey` is only for
    /// ids from before any account was signed in to. See `ScopedID`.
    public func song(playableId: String, accountKey: String? = nil) throws -> Song? {
        let (key, remoteId) = ScopedID.split(playableId)
        guard let key = key ?? accountKey else { return nil }
        return try fetchSong(compoundRemoteId: Song.makeCompoundRemoteId(accountKey: key, remoteId: remoteId))
    }

    public func resolveSong(remoteId: String, account: Account) throws -> Song? {
        let compoundRemoteId = Song.makeCompoundRemoteId(account: account, remoteId: remoteId)
        return try fetchSong(compoundRemoteId: compoundRemoteId)
    }

    // MARK: - Playlists

    /// The account's playlists, favorites first in the order they were arranged, then the
    /// rest by name.
    public func fetchPlaylists(account: Account) throws -> [Playlist] {
        let accountID = account.persistentModelID
        let all = try context.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\Playlist.sortName)]))
        let owned = all.filter { $0.account?.persistentModelID == accountID }
        // SortDescriptor can't order a Bool column, so favorites are lifted out here.
        return Playlist.arrangedFavorites(owned.filter(\.isFavorite)) + owned.filter { !$0.isFavorite }
    }

    /// The playlists of every account in `filter`, in the same order.
    public func fetchPlaylists(in filter: LibraryFilter) throws -> [Playlist] {
        let all = try filter.fetch(
            FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\Playlist.sortName)]), in: context
        )
        return Playlist.arrangedFavorites(all.filter(\.isFavorite)) + all.filter { !$0.isFavorite }
    }

    /// Pins a playlist to the top of its account's playlist lists, or unpins it. A new
    /// favorite is placed by `Playlist.arrangedFavorites(_:adding:)`.
    public func setFavorite(_ isFavorite: Bool, for playlist: Playlist) throws {
        if isFavorite, !playlist.isFavorite {
            let favorites = try playlist.account.map { try fetchPlaylists(account: $0).filter(\.isFavorite) } ?? []
            for (index, favorite) in Playlist.arrangedFavorites(favorites, adding: playlist).enumerated() {
                favorite.favoriteOrder = index
            }
        }
        // Unpinning leaves the other favorites' positions alone; only their order matters.
        playlist.isFavorite = isFavorite
        try save()
    }

    /// Rewrites the favorites' positions to match `compoundRemoteIds`, top first.
    public func arrangeFavorites(_ compoundRemoteIds: [String]) throws {
        for (index, id) in compoundRemoteIds.enumerated() {
            try fetchPlaylist(compoundRemoteId: id)?.favoriteOrder = index
        }
        try save()
    }

    @discardableResult
    public func getOrCreatePlaylist(remoteId: String, name: String, account: Account) throws -> Playlist {
        let compoundRemoteId = Playlist.makeCompoundRemoteId(account: account, remoteId: remoteId)
        if let existing = try batch?.playlists[compoundRemoteId] ?? fetchPlaylist(compoundRemoteId: compoundRemoteId) {
            existing.name = name
            existing.sortName = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            existing.updatedAt = .now
            batch?.playlists[compoundRemoteId] = existing
            try saveIfNotBatching()
            return existing
        }
        let playlist = Playlist(remoteId: remoteId, name: name, account: account)
        context.insert(playlist)
        batch?.playlists[compoundRemoteId] = playlist
        try saveIfNotBatching()
        return playlist
    }

    public func fetchPlaylist(compoundRemoteId: String) throws -> Playlist? {
        var descriptor = FetchDescriptor<Playlist>(
            predicate: #Predicate { $0.compoundRemoteId == compoundRemoteId }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// The playlist's songs in order, as the store has them now.
    ///
    /// Refetched first because a context doesn't see another context's writes on a model
    /// it already holds until it fetches that model again, and the ingester rewrites every
    /// playlist it pulls. Reading `playlist.items` straight off a main-context model after
    /// a pull returns the entries from before it.
    public func orderedSongs(of playlist: Playlist) throws -> [Song] {
        _ = try fetchPlaylist(compoundRemoteId: playlist.compoundRemoteId)
        return playlist.items.sorted { $0.order < $1.order }.compactMap(\.song)
    }

    /// The episodes that can be played, newest first. Fetched, because a context doesn't see
    /// what a sync wrote to an object it already has.
    public func episodes(of podcast: Podcast) throws -> [PodcastEpisode] {
        let id = podcast.compoundRemoteId
        return try context.fetch(
            FetchDescriptor<PodcastEpisode>(predicate: #Predicate { $0.podcast?.compoundRemoteId == id })
        ).newestFirst()
    }

    public func replacePlaylistItems(_ playlist: Playlist, with songs: [Song]) throws {
        // A batch has just fetched everything in `loadBatch`.
        if batchDepth == 0 {
            try refetchForEntryRewrite(of: playlist, with: songs)
        }
        for item in playlist.items {
            context.delete(item)
        }
        playlist.items.removeAll()
        for (index, song) in songs.enumerated() {
            let item = PlaylistItem(order: index, playlist: playlist, song: song)
            context.insert(item)
            playlist.items.append(item)
        }
        playlist.songCount = songs.count
        playlist.duration = songs.reduce(0) { $0 + $1.playDuration }
        // Empty playlists (and servers that omit coverArt) have no artwork of their own.
        // Mirror the first track so the library list and membership sheet pick up a cover
        // as soon as something is added — without overwriting a server-set token.
        if playlist.artworkToken == nil || playlist.artworkToken?.isEmpty == true {
            playlist.artworkToken = songs
                .compactMap { $0.artworkToken ?? $0.album?.artworkToken }
                .first
        }
        playlist.updatedAt = .now
        try save()
        NotificationCenter.default.post(name: .playlistItemsChanged, object: nil)
    }

    /// Brings the playlist and every song whose entries are about to change up to date
    /// with the store.
    ///
    /// Adding or deleting an entry saves that song's whole `playlistItems` list as this
    /// context last fetched it, and a context never sees entries another one inserts until
    /// it fetches again. The main context never saw the rows the ingester makes when it
    /// pulls a playlist, so adding a song to a second playlist here cut the first
    /// playlist's entry loose from the song — ticking three playlists in a row left only
    /// the last one holding it.
    private func refetchForEntryRewrite(of playlist: Playlist, with songs: [Song]) throws {
        _ = try fetchPlaylist(compoundRemoteId: playlist.compoundRemoteId)
        var songIds = Set(songs.map(\.compoundRemoteId))
        for item in playlist.items {
            if let id = item.song?.compoundRemoteId { songIds.insert(id) }
        }
        let all = Array(songIds)
        // Chunked to stay under SQLite's bound-variable limit on long playlists.
        for start in stride(from: 0, to: all.count, by: 500) {
            let chunk = Array(all[start..<min(start + 500, all.count)])
            _ = try context.fetch(FetchDescriptor<Song>(
                predicate: #Predicate { chunk.contains($0.compoundRemoteId) }
            ))
        }
    }

    // MARK: - Podcasts & Radios

    public func fetchPodcasts(account: Account) throws -> [Podcast] {
        let accountID = account.persistentModelID
        let all = try context.fetch(FetchDescriptor<Podcast>(sortBy: [SortDescriptor(\Podcast.sortTitle)]))
        return all.filter { $0.account?.persistentModelID == accountID }
    }

    public func fetchPodcastEpisodes(account: Account, podcast: Podcast? = nil) throws -> [PodcastEpisode] {
        let accountID = account.persistentModelID
        let all = try context.fetch(
            FetchDescriptor<PodcastEpisode>(sortBy: [SortDescriptor(\PodcastEpisode.sortTitle)])
        )
        return all.filter { episode in
            guard episode.account?.persistentModelID == accountID else { return false }
            if let podcast, episode.podcast?.persistentModelID != podcast.persistentModelID { return false }
            return true
        }
    }

    public func fetchRadios(account: Account, favoritesOnly: Bool = false) throws -> [Radio] {
        let accountID = account.persistentModelID
        let all = try context.fetch(FetchDescriptor<Radio>(sortBy: [SortDescriptor(\Radio.sortTitle)]))
        return all.filter { radio in
            guard radio.account?.persistentModelID == accountID else { return false }
            return favoritesOnly ? radio.isFavorite : true
        }
    }

    // MARK: - Genres & Downloads

    public func fetchGenres(account: Account) throws -> [Genre] {
        let accountID = account.persistentModelID
        let all = try context.fetch(FetchDescriptor<Genre>(sortBy: [SortDescriptor(\Genre.name)]))
        return all.filter { $0.account?.persistentModelID == accountID }
    }

    public func fetchDownloads(account: Account, activeOnly: Bool = false) throws -> [DownloadRecord] {
        let accountID = account.persistentModelID
        let all = try context.fetch(
            FetchDescriptor<DownloadRecord>(sortBy: [SortDescriptor(\DownloadRecord.startedAt, order: .reverse)])
        )
        return all.filter { record in
            guard record.account?.persistentModelID == accountID else { return false }
            return activeOnly ? record.isActive : true
        }
    }

    // MARK: - Search

    public func searchArtists(account: Account, query: String) throws -> [Artist] {
        let base = try fetchArtists(account: account)
        return FuzzySearcher.ranked(query: query, items: base, keyPath: \.name).map(\.item)
    }

    public func searchAlbums(account: Account, query: String) throws -> [Album] {
        let base = try fetchAlbums(account: account)
        return FuzzySearcher.ranked(query: query, items: base, keyPath: \.title).map(\.item)
    }

    public func searchSongs(account: Account, query: String) throws -> [Song] {
        let base = try fetchSongs(account: account)
        return FuzzySearcher.ranked(query: query, items: base, keyPath: \.title).map(\.item)
    }

    public func searchAll(account: Account, query: String) throws -> (artists: [Artist], albums: [Album], songs: [Song]) {
        (
            artists: try searchArtists(account: account, query: query),
            albums: try searchAlbums(account: account, query: query),
            songs: try searchSongs(account: account, query: query)
        )
    }

    @discardableResult
    public func recordSearchHistory(account: Account, query: String, resultCount: Int) throws -> SearchHistoryItem {
        let item = SearchHistoryItem(query: query, account: account, resultCount: resultCount)
        context.insert(item)
        try save()
        return item
    }

    // MARK: - Player Data

    public func getOrCreatePlayerData(account: Account) throws -> PlayerData {
        let accountID = account.persistentModelID
        let all = try context.fetch(FetchDescriptor<PlayerData>())
        if let existing = all.first(where: { $0.account?.persistentModelID == accountID }) {
            return existing
        }
        let playerData = PlayerData(account: account)
        context.insert(playerData)
        try save()
        return playerData
    }

    public func updatePlayerQueue(
        account: Account,
        songs: [Song],
        index: Int,
        shuffle: ShuffleMode,
        repeatMode: RepeatMode,
        sourcePlaylist: Playlist? = nil
    ) throws -> PlayerData {
        let playerData = try getOrCreatePlayerData(account: account)
        playerData.musicQueue = songs
        playerData.musicIndex = min(max(0, index), max(0, songs.count - 1))
        playerData.shuffle = shuffle
        playerData.repeatMode = repeatMode
        playerData.sourcePlaylist = sourcePlaylist
        playerData.queueGeneration += 1
        playerData.updatedAt = .now
        try save()
        NotificationCenter.default.post(name: .queueChanged, object: nil)
        return playerData
    }

    // MARK: - Cache Helpers

    public func markCacheTouched(song: Song, reason: CacheReason) throws {
        song.cacheTouchedDate = .now
        song.cacheReason = reason
        if let record = song.cacheRecord {
            record.touchedAt = .now
            record.cacheReason = reason
        }
        try save()
    }

    public func markCacheTouched(episode: PodcastEpisode, reason: CacheReason) throws {
        episode.cacheTouchedDate = .now
        episode.cacheReason = reason
        if let record = episode.cacheRecord {
            record.touchedAt = .now
            record.cacheReason = reason
        }
        try save()
    }

    @discardableResult
    public func upsertCacheRecord(
        for song: Song,
        relFilePath: String,
        byteSize: Int64,
        reason: CacheReason
    ) throws -> PlayableCacheRecord {
        if let record = song.cacheRecord {
            record.relFilePath = relFilePath
            record.byteSize = byteSize
            record.cacheReason = reason
            record.touchedAt = .now
            song.relFilePath = relFilePath
            song.cacheReason = reason
            song.cacheTouchedDate = .now
            try save()
            return record
        }
        let record = PlayableCacheRecord(
            relFilePath: relFilePath,
            byteSize: byteSize,
            account: song.account,
            cacheReason: reason
        )
        record.song = song
        song.cacheRecord = record
        song.relFilePath = relFilePath
        song.cacheReason = reason
        song.cacheTouchedDate = .now
        context.insert(record)
        try save()
        return record
    }

    // MARK: - Statistics & Logging

    public func getOrCreateStatistics(account: Account) throws -> UserStatistics {
        let accountID = account.persistentModelID
        let all = try context.fetch(FetchDescriptor<UserStatistics>())
        if let existing = all.first(where: { $0.account?.persistentModelID == accountID }) {
            return existing
        }
        let stats = UserStatistics(account: account)
        context.insert(stats)
        try save()
        return stats
    }

    @discardableResult
    public func appendLog(
        account: Account?,
        level: LogLevelRaw,
        category: String,
        message: String
    ) throws -> LogEntry {
        let entry = LogEntry(level: level, category: category, message: message, account: account)
        context.insert(entry)
        try save()
        return entry
    }

    // MARK: - Save

    public func save() throws {
        if context.hasChanges {
            try context.save()
        }
    }
}
