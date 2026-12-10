import Foundation

// Messages between the iPhone app and the Apple Watch remote. This file is compiled
// into both apps, so it uses Foundation only: no UIKit, no VerodromeKit.

enum WatchRemote {
    /// Bump when a message changes shape. The phone answers a request from another
    /// version with `.unsupportedVersion`, rather than guessing at its contents.
    static let protocolVersion = 1

    /// Application-context key that holds the encoded `WatchNowPlaying`. Absent when
    /// nothing is loaded on the phone.
    static let nowPlayingKey = "nowPlaying"
    static let versionKey = "version"

    /// Lists stay short: they travel in one message, and a watch list is not where
    /// anyone scrolls through a whole library.
    static let listLimit = 100

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}

/// The lists the watch can browse.
enum WatchBrowseList: String, Codable, CaseIterable, Hashable, Sendable {
    case recentlyPlayed
    case recentlyAdded
    case playlists
    case favorites

    var title: String {
        switch self {
        case .recentlyPlayed: "Recently Played"
        case .recentlyAdded: "Recently Added"
        case .playlists: "Playlists"
        case .favorites: "Favorites"
        }
    }

    var systemImage: String {
        switch self {
        case .recentlyPlayed: "clock"
        case .recentlyAdded: "sparkles"
        case .playlists: "music.note.list"
        case .favorites: "heart"
        }
    }

    var emptyMessage: String {
        switch self {
        case .recentlyPlayed: "Albums and playlists you play will show up here."
        case .recentlyAdded: "No new albums yet."
        case .playlists: "No playlists yet."
        case .favorites: "Songs you favorite will show up here."
        }
    }
}

/// One row of a list: an album, a playlist or a song.
struct WatchItem: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case album
        case playlist
        case song
    }

    let kind: Kind
    /// The phone's `compoundRemoteId` for the item.
    let remoteId: String
    let title: String
    let subtitle: String?

    var id: String { "\(kind.rawValue)|\(remoteId)" }
}

struct WatchRequestEnvelope: Codable, Sendable {
    let version: Int
    let request: WatchRequest

    init(_ request: WatchRequest) {
        self.version = WatchRemote.protocolVersion
        self.request = request
    }
}

enum WatchRequest: Codable, Equatable, Sendable {
    case list(WatchBrowseList)
    /// `list` is where the item was picked, so a favorite song plays on through the
    /// rest of the favorites.
    case play(WatchItem, list: WatchBrowseList)
    case shuffleAll
    /// Favorites, or un-favorites, the song that is playing.
    case toggleFavorite
    case nowPlaying
}

enum WatchResponse: Codable, Sendable {
    case items([WatchItem])
    case started
    case nowPlaying(WatchNowPlaying?)
    case failed(WatchFailure)
}

enum WatchFailure: String, Codable, Error, Sendable {
    case notSignedIn
    case notFound
    case nothingPlaying
    case cannotFavorite
    case unsupportedVersion
    case phoneUnreachable
    case unavailable

    var message: String {
        switch self {
        case .notSignedIn: "Sign in to Verodrome on your iPhone."
        case .notFound: "That's no longer in your library."
        case .nothingPlaying: "Nothing is playing."
        case .cannotFavorite: "Only songs can be favorited."
        case .unsupportedVersion: "Update Verodrome on your iPhone and Apple Watch."
        case .phoneUnreachable: "Bring your iPhone closer, or connect it to Wi-Fi."
        case .unavailable: "Couldn't reach Verodrome on your iPhone."
        }
    }
}

/// What the phone is playing, sent whenever it changes.
struct WatchNowPlaying: Codable, Equatable, Sendable {
    /// Changes with the track, so the watch can tell a new song from a state change.
    let itemId: String
    let title: String
    let artist: String?
    let album: String?
    var isPlaying: Bool
    /// Only songs can be favorited, not podcast episodes or radio.
    let canFavorite: Bool
    var isFavorite: Bool
    /// A small square JPEG of the cover.
    let artwork: Data?
}
