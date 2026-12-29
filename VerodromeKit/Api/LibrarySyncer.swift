import Foundation

public enum LibrarySyncerError: Error, Sendable, LocalizedError {
    case offline
    case cancelled
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .offline:
            return "Network is unavailable."
        case .cancelled:
            return "Sync was cancelled."
        case .server(let message):
            return message
        }
    }
}

/// A batched playlist add stopped partway: the first `appliedCount` ids already landed on
/// the server, so a retry must send only the rest or the playlist ends up with duplicates.
public struct PlaylistBatchWriteError: Error, LocalizedError {
    public let appliedCount: Int
    public let underlying: Error

    public init(appliedCount: Int, underlying: Error) {
        self.appliedCount = appliedCount
        self.underlying = underlying
    }

    public var errorDescription: String? { underlying.localizedDescription }

    /// How many ids already landed, and the error to judge — unchanged when `error` isn't a
    /// partial batch.
    public static func unwrap(_ error: Error) -> (applied: Int, underlying: Error) {
        guard let partial = error as? PlaylistBatchWriteError else { return (0, error) }
        return (partial.appliedCount, partial.underlying)
    }
}

/// A step in a library sync: what's happening, and how far along the whole sync is.
public struct LibrarySyncProgress: Sendable, Equatable {
    public let message: String
    /// Position across the entire sync, 0...1. Nil when the current step can't size
    /// itself — a skipped phase, or an ingest count arriving mid-crawl.
    public let fraction: Double?

    public init(message: String, fraction: Double? = nil) {
        self.message = message
        self.fraction = fraction
    }
}

public typealias LibrarySyncProgressHandler = @Sendable (LibrarySyncProgress) -> Void

/// The two halves of a full sync, and the share of the progress bar each one owns.
///
/// The catalog is a handful of paginated list calls; the track crawl is a request per
/// album (Subsonic) or per page of songs (Ampache) across the whole library, so it
/// dominates the wall clock even though the catalog has more named stages.
public enum LibrarySyncPhase: Sendable {
    case catalog
    case tracks

    var start: Double {
        switch self {
        case .catalog: 0
        case .tracks: 0.15
        }
    }

    var end: Double {
        switch self {
        case .catalog: 0.15
        case .tracks: 1
        }
    }

    /// Maps a 0...1 position within this phase onto the overall bar.
    public func overall(_ positionInPhase: Double) -> Double {
        start + (end - start) * max(0, min(1, positionInPhase))
    }
}

/// Catalog steps, in the order both backends run them.
///
/// Neither backend can know a step's row count before paging through it, so the
/// catalog's share of the bar advances a step at a time rather than a row at a time.
public enum LibrarySyncCatalogStage: Int, Sendable, CaseIterable {
    case genres
    case artists
    case albums
    case playlists
    case podcasts
    case radios

    /// Where this step begins on the overall bar.
    public var fraction: Double {
        LibrarySyncPhase.catalog.overall(Double(rawValue) / Double(Self.allCases.count))
    }
}

/// Which of the newest albums `syncNewestAlbums` also pulls tracks for.
///
/// Ranking the Home carousel only needs the album list. Tracks are a per-album request,
/// so only callers that use the returned song ids should ask for all of them.
public enum NewestAlbumTracks: Sendable {
    /// Only albums with no songs stored yet. A Home tile needs title and artwork, and
    /// playing an album with no local songs fetches it on demand.
    case missing
    /// Every album in the list, so the returned ids cover all of them (auto-download).
    case all
}

/// What a favorite or rating write applies to. Backends address these differently:
/// Subsonic uses separate `id` / `albumId` / `artistId` parameters, Ampache an
/// `object_type`.
public enum LibraryEntityType: String, Sendable, Codable {
    case song
    case album
    case artist
}

/// Per-song favorite / rating as reported by a single-song fetch.
public struct SongUserState: Sendable, Equatable {
    public let isFavorite: Bool?
    public let rating: Int?

    public init(isFavorite: Bool? = nil, rating: Int? = nil) {
        self.isFavorite = isFavorite
        self.rating = rating
    }
}

/// Library synchronization and mutation operations for the active backend.
public protocol LibrarySyncer: Sendable {
    /// Full sync: catalog then all tracks (used by manual "Sync Now").
    func syncInitial(progress: @escaping LibrarySyncProgressHandler) async throws

    /// Fast catalog: genres (when available), artists, album list, playlists, podcast channels.
    /// Wraps beginSync/finishSync so album + playlist pruning still runs.
    func syncCatalog(progress: @escaping LibrarySyncProgressHandler) async throws

    /// Deep / expensive track backfill. Does not begin/finish sync (no pruning).
    func syncAllSongs(progress: @escaping LibrarySyncProgressHandler) async throws

    func sync(albumId: String) async throws
    func sync(artistId: String) async throws
    func sync(playlistId: String) async throws
    func sync(podcastId: String) async throws

    /// Lightweight pull of one song's user state (favorite / rating) via getSong.
    /// Used when the play queue advances so hearts stay in sync without a catalog sync.
    func fetchSongUserState(playableId: String) async throws -> SongUserState

    /// Fetches newest albums, ingests them and their Home ranks, then fetches tracks for the
    /// albums `tracks` selects. Returns the remote ids of the songs it fetched.
    @discardableResult
    func syncNewestAlbums(limit: Int, tracks: NewestAlbumTracks) async throws -> [String]

    /// Fetches recently played albums from the server and updates local recent ranks for Home.
    @discardableResult
    func syncRecentAlbums(limit: Int) async throws -> [String]

    /// Refreshes favorite albums and songs from the server (Subsonic getStarred2 / Ampache flagged).
    func syncFavoriteAlbums() async throws

    func searchArtists(query: String) async throws -> [SearchArtist]
    func searchAlbums(query: String) async throws -> [SearchAlbum]
    func searchSongs(query: String) async throws -> [SearchSong]

    func setFavorite(entityId: String, type: LibraryEntityType, isFavorite: Bool) async throws
    func setRating(entityId: String, type: LibraryEntityType, rating: Int) async throws

    func scrobble(playableId: String, timestamp: Date, duration: TimeInterval?) async throws
    func reportPlayback(_ report: PlaybackReport) async throws

    func createPlaylist(name: String) async throws -> String
    func renamePlaylist(id: String, name: String) async throws
    func addToPlaylist(playlistId: String, songIds: [String]) async throws
    func removeFromPlaylist(playlistId: String, entryIndices: [Int]) async throws
    func reorderPlaylist(playlistId: String, songIds: [String]) async throws
    func syncPlaylistDown(id: String) async throws

    func syncPodcasts() async throws

    /// Refreshes the playlist catalog and returns the remote playlist ids currently on the server.
    @discardableResult
    func syncPlaylistCatalog() async throws -> [String]

    func listMusicFolders() async throws -> [RemoteMusicFolder]
    func listMusicDirectory(folderId: String?) async throws -> [DirectoryEntry]
}

extension LibrarySyncer {
    /// The 80 albums played last. Every refresh goes through this: ranks past the end of
    /// an answer are cleared, so one that asked for fewer would shorten the list.
    @discardableResult
    public func syncRecentAlbums() async throws -> [String] {
        try await syncRecentAlbums(limit: 80)
    }

    public func setFavorite(playableId: String, isFavorite: Bool) async throws {
        try await setFavorite(entityId: playableId, type: .song, isFavorite: isFavorite)
    }

    public func setRating(playableId: String, rating: Int) async throws {
        try await setRating(entityId: playableId, type: .song, rating: rating)
    }
}
