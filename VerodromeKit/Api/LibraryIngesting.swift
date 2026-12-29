import Foundation

// MARK: - Ingest DTOs

public struct IngestGenre: Sendable, Hashable {
    public let id: String
    public let name: String
    public let albumCount: Int?
    public let songCount: Int?

    public init(id: String, name: String, albumCount: Int? = nil, songCount: Int? = nil) {
        self.id = id
        self.name = name
        self.albumCount = albumCount
        self.songCount = songCount
    }
}

public struct IngestArtist: Sendable, Hashable {
    public let id: String
    public let name: String
    public let albumCount: Int?
    public let songCount: Int?
    public let artId: String?
    /// The signed-in user's 0–5 rating, nil when the response doesn't carry one.
    public let rating: Int?
    /// Whether the signed-in user starred/flagged this artist. Nil when the response
    /// doesn't speak to favorites (so a partial list can't wipe a local like).
    public let isFavorite: Bool?

    public init(
        id: String,
        name: String,
        albumCount: Int? = nil,
        songCount: Int? = nil,
        artId: String? = nil,
        rating: Int? = nil,
        isFavorite: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.albumCount = albumCount
        self.songCount = songCount
        self.artId = artId
        self.rating = rating
        self.isFavorite = isFavorite
    }
}

public struct IngestAlbum: Sendable, Hashable {
    public let id: String
    public let name: String
    public let artistId: String?
    public let artistName: String?
    public let year: Int?
    public let songCount: Int?
    public let artId: String?
    public let genreIds: [String]
    /// Subsonic-style genre name when no genre id is provided.
    public let genreName: String?
    /// The signed-in user's 0–5 rating. Nil when the response doesn't carry one, which
    /// has to stay distinct from an explicit 0 so a partial response can't wipe a
    /// rating a prior sync stored.
    public let rating: Int?

    public init(
        id: String,
        name: String,
        artistId: String? = nil,
        artistName: String? = nil,
        year: Int? = nil,
        songCount: Int? = nil,
        artId: String? = nil,
        genreIds: [String] = [],
        genreName: String? = nil,
        rating: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.artistId = artistId
        self.artistName = artistName
        self.year = year
        self.songCount = songCount
        self.artId = artId
        self.genreIds = genreIds
        self.genreName = genreName
        self.rating = rating
    }
}

public struct IngestSong: Sendable, Hashable, Codable {
    public let id: String
    public let title: String
    public let albumId: String?
    public let albumName: String?
    public let artistId: String?
    public let artistName: String?
    public let trackNumber: Int?
    public let discNumber: Int?
    public let duration: TimeInterval?
    public let artId: String?
    public let bitrate: Int?
    public let format: String?
    /// Server-side play count. Nil when the response doesn't carry one, which has to
    /// stay distinct from an explicit 0 so a partial response can't wipe plays counted
    /// locally or by a prior sync.
    public let playCount: Int?
    /// The signed-in user's 0–5 rating, nil when absent, for the same reason.
    public let rating: Int?
    /// Whether the signed-in user starred/flagged this song. Nil when the response
    /// doesn't speak to favorites (so a partial list can't wipe a local like).
    public let isFavorite: Bool?
    /// Credited artists keyed by Navidrome role (`albumartist`, `composer`, …). Nil
    /// when the response doesn't carry participants, which leaves stored credits alone.
    public let participants: [String: [IngestParticipant]]?
    /// The album's artist as the server credits it, which on a multi-artist album
    /// differs from the track's. Nil when the response doesn't say.
    public let albumArtistId: String?
    public let albumArtistName: String?
    /// ReplayGain in dB from the file's tags: the track's, or the album's when the track
    /// has none. Nil when the response has neither.
    public let replayGainDb: Double?
    /// Loudest sample behind `replayGainDb`, where 1 is full scale.
    public let replayGainPeak: Double?
    /// In Hz, for example 96000.
    public let sampleRate: Int?
    /// Nil for lossy files, which have none; servers report those as 0.
    public let bitDepth: Int?

    public init(
        id: String,
        title: String,
        albumId: String? = nil,
        albumName: String? = nil,
        artistId: String? = nil,
        artistName: String? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        duration: TimeInterval? = nil,
        artId: String? = nil,
        bitrate: Int? = nil,
        format: String? = nil,
        playCount: Int? = nil,
        rating: Int? = nil,
        isFavorite: Bool? = nil,
        participants: [String: [IngestParticipant]]? = nil,
        albumArtistId: String? = nil,
        albumArtistName: String? = nil,
        replayGain: ReplayGainTags? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.albumId = albumId
        self.albumName = albumName
        self.artistId = artistId
        self.artistName = artistName
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.duration = duration
        self.artId = artId
        self.bitrate = bitrate
        self.format = format
        self.playCount = playCount
        self.rating = rating
        self.isFavorite = isFavorite
        self.participants = participants
        self.albumArtistId = albumArtistId
        self.albumArtistName = albumArtistName
        self.replayGainDb = replayGain?.preferred?.gain
        self.replayGainPeak = replayGain?.preferred?.peak
        self.sampleRate = sampleRate.flatMap { $0 > 0 ? $0 : nil }
        self.bitDepth = bitDepth.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Every credited artist id, primary artist included, as stored in `Song.creditsRaw`.
    /// Nil when the song carries no participants.
    var creditsRaw: String? {
        guard let participants else { return nil }
        var ids = Set(participants.values.flatMap { $0.map(\.id) })
        if let artistId, !artistId.isEmpty { ids.insert(artistId) }
        ids.remove("")
        guard !ids.isEmpty else { return "" }
        return "|" + ids.sorted().joined(separator: "|") + "|"
    }
}

public struct IngestParticipant: Sendable, Hashable, Codable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Artist roles gathered across a whole-library song pass, applied in one go once the
/// pass finishes so a sync that stops halfway can't leave roles half-rebuilt.
public struct ArtistRoleIndex: Sendable {
    public struct Entry: Sendable {
        public var name: String
        public var roles: Set<String> = []
        public var songIds: Set<String> = []
        public var albumIds: Set<String> = []
    }

    public private(set) var entries: [String: Entry] = [:]

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    public mutating func add(_ songs: [IngestSong]) {
        for song in songs {
            guard let participants = song.participants else { continue }
            for (role, people) in participants {
                let role = role.lowercased()
                for person in people where !person.id.isEmpty {
                    var entry = entries[person.id] ?? Entry(name: person.name)
                    if entry.name.isEmpty { entry.name = person.name }
                    entry.roles.insert(role)
                    entry.songIds.insert(song.id)
                    if let albumId = song.albumId { entry.albumIds.insert(albumId) }
                    entries[person.id] = entry
                }
            }
        }
    }

    /// The `Artist.rolesRaw` form of a role set.
    public static func encode(_ roles: Set<String>) -> String {
        roles.isEmpty ? "" : "|" + roles.sorted().joined(separator: "|") + "|"
    }
}

public struct IngestPlaylist: Sendable, Hashable {
    public let id: String
    public let name: String
    public let songCount: Int?
    public let owner: String?
    public let isPublic: Bool
    /// Rule-driven playlist whose contents the server owns. Ampache marks these in the id,
    /// OpenSubsonic implies it with `validUntil`.
    public let isSmart: Bool
    /// OpenSubsonic `readonly`: this user cannot change the playlist, whether because the
    /// server generates it or because someone else owns it.
    public let isReadOnly: Bool
    /// Entry ids when this row is a playlist *detail*. Nil on catalog lists, which
    /// have a count but no tracks — that has to stay distinct from `[]`, which means
    /// the server says the playlist is empty and local items should be cleared.
    public let songIds: [String]?
    /// Subsonic `coverArt` id or Ampache `art` URL/token.
    public let artId: String?

    public init(
        id: String,
        name: String,
        songCount: Int? = nil,
        owner: String? = nil,
        isPublic: Bool = false,
        isSmart: Bool = false,
        isReadOnly: Bool = false,
        songIds: [String]? = nil,
        artId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.songCount = songCount
        self.owner = owner
        self.isPublic = isPublic
        self.isSmart = isSmart
        self.isReadOnly = isReadOnly
        self.songIds = songIds
        self.artId = artId
    }
}

public struct IngestPodcast: Sendable, Hashable {
    public let id: String
    public let title: String
    public let description: String?
    public let artId: String?

    public init(id: String, title: String, description: String? = nil, artId: String? = nil) {
        self.id = id
        self.title = title
        self.description = description
        self.artId = artId
    }
}

public struct IngestPodcastEpisode: Sendable, Hashable {
    public let id: String
    public let podcastId: String
    public let title: String
    public let publishDate: Date?
    public let duration: TimeInterval?
    public let artId: String?

    public init(
        id: String,
        podcastId: String,
        title: String,
        publishDate: Date? = nil,
        duration: TimeInterval? = nil,
        artId: String? = nil
    ) {
        self.id = id
        self.podcastId = podcastId
        self.title = title
        self.publishDate = publishDate
        self.duration = duration
        self.artId = artId
    }
}

public struct IngestRadio: Sendable, Hashable {
    public let id: String
    public let name: String
    public let streamURL: String?
    public let homepageURL: String?
    public let artId: String?

    public init(
        id: String,
        name: String,
        streamURL: String? = nil,
        homepageURL: String? = nil,
        artId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.streamURL = streamURL
        self.homepageURL = homepageURL
        self.artId = artId
    }
}

// MARK: - Ingestor protocol

/// Decouples library sync from persistence (SwiftData, Core Data, etc.).
public protocol LibraryIngesting: AnyObject, Sendable {
    func beginSync() async throws
    /// Prunes what the sync asked the server for and didn't see, and saves. Throws without pruning when the
    /// server listed no artists and no albums but this device has some.
    func finishSync() async throws
    /// Ends a sync that failed partway: keeps what already arrived and prunes nothing.
    /// Without it the batch `beginSync` opened stays open, and later writes on the same
    /// ingester are never saved. Does nothing when no sync is open.
    func cancelSync() async throws

    func ingest(genres: [IngestGenre]) async throws
    func ingest(artists: [IngestArtist]) async throws
    func ingest(albums: [IngestAlbum]) async throws
    func ingest(songs: [IngestSong]) async throws
    func ingest(playlists: [IngestPlaylist]) async throws
    func ingest(podcasts: [IngestPodcast]) async throws
    func ingest(episodes: [IngestPodcastEpisode]) async throws
    func ingest(radios: [IngestRadio]) async throws

    /// Clears previous newest ranks, then assigns 1-based ranks from ordered remote album ids.
    func applyNewestAlbumRanks(_ orderedRemoteIds: [String]) async throws
    /// Clears previous recent ranks, then assigns 1-based ranks from ordered remote album ids.
    func applyRecentAlbumRanks(_ orderedRemoteIds: [String]) async throws
    /// Marks albums as favorites; clears the flag on albums no longer starred on the server.
    func applyFavoriteAlbums(_ remoteIds: [String]) async throws
    /// Marks songs as favorites; clears the flag on songs no longer starred on the server.
    func applyFavoriteSongs(_ remoteIds: [String]) async throws

    /// The subset of these remote album ids that already have at least one song stored.
    func albumRemoteIdsWithSongs(_ remoteIds: [String]) async throws -> Set<String>

    /// Replaces every artist's stored roles with the index's, creating artists the
    /// catalog didn't list (a composer-only credit, say).
    func applyArtistRoles(_ index: ArtistRoleIndex) async throws

    /// `remoteIds` is everything the server has on an album: other songs stored for it are
    /// gone from there. Downloaded ones stay.
    func removeSongs(ofAlbum albumId: String, except remoteIds: Set<String>) async throws
    /// The same for the whole library.
    func removeSongs(except remoteIds: Set<String>) async throws
    /// `remoteIds` is every episode of a podcast that can be played.
    func removeEpisodes(ofPodcast podcastId: String, except remoteIds: Set<String>) async throws
}
