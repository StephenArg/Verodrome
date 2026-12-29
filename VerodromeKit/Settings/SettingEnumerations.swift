import Foundation

public enum ThemePreference: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark
}

public enum ArtworkDownloadSetting: String, Codable, CaseIterable, Sendable {
    case never
    case wifiOnly
    case always

    /// Whether covers may be fetched now. The ones on this device show either way.
    func allowsDownloads(isUnmetered: Bool) -> Bool {
        switch self {
        case .never: false
        case .wifiOnly: isUnmetered
        case .always: true
        }
    }
}

/// When pinned downloads (albums, playlists, songs, auto-download newest) may transfer.
/// Queue-window prefetch is exempt so playback on cellular still works.
public enum AutomaticDownloadNetwork: String, Codable, CaseIterable, Sendable {
    case wifiOnly
    case always

    public var label: String {
        switch self {
        case .wifiOnly: "Only on Wi-Fi"
        case .always: "Always"
        }
    }
}

/// How far into a track a play has to get before it is reported to the server.
///
/// The threshold is also what marks the play locally, so `never` leaves both the server
/// and this device's play counts untouched.
public enum ScrobbleTiming: String, Codable, CaseIterable, Sendable, Identifiable {
    case never
    case onStart
    case quarter
    /// Half the track or four minutes, whichever comes first (the Last.fm rule).
    case standard
    case threeQuarters
    case onFinish

    public var id: String { rawValue }

    public static let `default`: ScrobbleTiming = .standard

    public var displayName: String {
        switch self {
        case .never: "Never"
        case .onStart: "When Playback Starts"
        case .quarter: "At 25%"
        case .standard: "Halfway or 4 Minutes"
        case .threeQuarters: "At 75%"
        case .onFinish: "When the Track Ends"
        }
    }

    /// Elapsed time at which a play of `duration` qualifies, or `nil` to never report.
    public func threshold(forDuration duration: TimeInterval) -> TimeInterval? {
        switch self {
        case .never: nil
        case .onStart: 0
        case .quarter: duration * 0.25
        // Playback usually advances to the next track before the clock reaches the full
        // duration, so "the end" has to be a shade early or it would never be reached.
        case .onFinish: max(0, duration - 1)
        case .standard: min(duration * 0.5, 4 * 60)
        case .threeQuarters: duration * 0.75
        }
    }
}

/// Cap on playable cache size. `0` means unlimited.
public enum PlayableCacheLimit: Int64, Codable, CaseIterable, Sendable, Identifiable {
    case mb250 = 262_144_000
    case mb500 = 524_288_000
    case gb1 = 1_073_741_824
    case gb2 = 2_147_483_648
    case gb3 = 3_221_225_472
    case gb5 = 5_368_709_120
    case gb7 = 7_516_192_768
    case gb10 = 10_737_418_240
    case gb12 = 12_884_901_888
    case gb20 = 21_474_836_480
    case unlimited = 0

    public var id: Int64 { rawValue }

    public static let `default`: PlayableCacheLimit = .gb3

    public var label: String {
        switch self {
        case .mb250: "250 MB"
        case .mb500: "500 MB"
        case .gb1: "1 GB"
        case .gb2: "2 GB"
        case .gb3: "3 GB"
        case .gb5: "5 GB"
        case .gb7: "7 GB"
        case .gb10: "10 GB"
        case .gb12: "12 GB"
        case .gb20: "20 GB"
        case .unlimited: "Unlimited"
        }
    }
}

public enum CacheReason: Int, Codable, CaseIterable, Sendable {
    case none = 0
    case queuePrefetch = 1
    case userDownload = 2
    case autoFavorite = 3
    case playlistCache = 4
    case autoNewest = 5

    /// Files with these reasons survive queue-window pruning.
    public var isUserPinnedReason: Bool {
        switch self {
        case .userDownload, .autoFavorite, .playlistCache, .autoNewest:
            return true
        case .none, .queuePrefetch:
            return false
        }
    }

    /// Downloads the app started on its own, which the Wi-Fi-only setting can hold back.
    ///
    /// `queuePrefetch` is excluded: it serves playback the user just started, and holding
    /// it back on cellular would stall streaming rather than save anything they didn't ask for.
    public var isAutomaticReason: Bool {
        switch self {
        case .autoFavorite, .playlistCache, .autoNewest:
            return true
        case .none, .queuePrefetch, .userDownload:
            return false
        }
    }
}

/// How long the full-screen player keeps showing artwork before crossfading to lyrics.
public enum LyricsArtworkHold: Double, Codable, CaseIterable, Sendable, Identifiable {
    case off = 0
    case halfSecond = 0.5
    case oneSecond = 1
    case twoSeconds = 2

    public var id: Double { rawValue }

    public static let `default`: LyricsArtworkHold = .oneSecond

    public var label: String {
        switch self {
        case .off: "Off"
        case .halfSecond: "0.5s"
        case .oneSecond: "1s"
        case .twoSeconds: "2s"
        }
    }
}

/// How broadly lyrics are scanned for explicit language.
public enum LyricsExplicitSensitivity: String, Codable, CaseIterable, Sendable, Identifiable {
    case conservative
    case average
    case loose

    public var id: String { rawValue }

    public static let `default`: LyricsExplicitSensitivity = .average

    public var displayName: String {
        switch self {
        case .conservative: "Conservative"
        case .average: "Average"
        case .loose: "Loose"
        }
    }
}

/// Local lyrics-based parental rating. Independent of the lyrics sidecar cache.
public enum LyricsExplicitStatus: Int, Sendable, Codable {
    case unknown = 0
    case clean = 1
    case explicit = 2
}

/// How far a mini-skip tap jumps inside the current track.
public enum MiniSkipInterval: Int, Codable, CaseIterable, Sendable, Identifiable {
    case three = 3
    case five = 5
    case seven = 7
    case ten = 10
    case fifteen = 15
    case twenty = 20
    case thirty = 30

    public var id: Int { rawValue }

    public static let `default`: MiniSkipInterval = .five

    public var label: String { "\(rawValue)s" }

    public var timeInterval: TimeInterval { TimeInterval(rawValue) }
}

/// Items that can appear in the phone tab bar / iPad sidebar.
public enum RootTabItem: String, Codable, CaseIterable, Sendable, Identifiable {
    case search
    case home
    case library
    case settings
    case artists
    case albums
    case songs
    case genres
    case playlists
    case podcasts
    case radios
    case downloads
    case directories
    case favorites
    case shared

    public var id: String { rawValue }

    /// Soft cap so tab labels stay readable on phone.
    public static let maxVisible = 5

    /// Tabs that reach Settings. At least one must stay visible so settings
    /// never becomes unreachable; the editor enforces the same rule.
    public static let settingsAccessTabs: Set<RootTabItem> = [.home, .library]

    public static let defaultVisible: [RootTabItem] = [.search, .home, .library, .downloads]

    public var title: String {
        switch self {
        case .search: "Search"
        case .home: "Home"
        case .library: "Library"
        case .settings: "Settings"
        case .artists: "Artists"
        case .albums: "Albums"
        case .songs: "Songs"
        case .genres: "Genres"
        case .playlists: "Playlists"
        case .podcasts: "Podcasts"
        case .radios: "Radios"
        case .downloads: "Downloads"
        case .directories: "Directories"
        case .favorites: "Favorites"
        case .shared: "Shared"
        }
    }

    public var systemImage: String {
        switch self {
        case .search: "magnifyingglass"
        case .home: "house.fill"
        case .library: "square.stack.fill"
        case .settings: "gearshape.fill"
        case .artists: "person.2.fill"
        case .albums: "square.stack.fill"
        case .songs: "music.note.list"
        case .genres: "guitars.fill"
        case .playlists: "music.note.house.fill"
        case .podcasts: "mic.fill"
        case .radios: "dot.radiowaves.left.and.right"
        case .downloads: "arrow.down.circle.fill"
        case .directories: "folder.fill"
        case .favorites: "heart.fill"
        case .shared: "square.and.arrow.up"
        }
    }

    /// Deduplicate, clamp to `maxVisible`, and keep Settings reachable via Home
    /// or Library (and guarantee at least one tab).
    public static func normalized(_ tabs: [RootTabItem]) -> [RootTabItem] {
        var seen = Set<RootTabItem>()
        var result: [RootTabItem] = []
        for tab in tabs where seen.insert(tab).inserted {
            result.append(tab)
            if result.count >= maxVisible { break }
        }
        if result.isEmpty { return defaultVisible }
        if Set(result).isDisjoint(with: settingsAccessTabs) {
            if result.count >= maxVisible {
                result.removeLast()
            }
            // Prefer Home, after Search when present — matches the default layout.
            if let searchIdx = result.firstIndex(of: .search) {
                result.insert(.home, at: searchIdx + 1)
            } else {
                result.insert(.home, at: 0)
            }
        }
        return result
    }
}

/// Configurable library hub categories.
public enum LibraryCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case artists
    case albums
    case songs
    case genres
    case playlists
    case podcasts
    case radios
    case downloads
    case directories
    case favorites
    case shared

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .artists: "Artists"
        case .albums: "Albums"
        case .songs: "Songs"
        case .genres: "Genres"
        case .playlists: "Playlists"
        case .podcasts: "Podcasts"
        case .radios: "Radios"
        case .downloads: "Downloads"
        case .directories: "Directories"
        case .favorites: "Favorites"
        case .shared: "Shared"
        }
    }

    public var systemImage: String {
        switch self {
        case .artists: "person.2.fill"
        case .albums: "square.stack.fill"
        case .songs: "music.note.list"
        case .genres: "guitars.fill"
        case .playlists: "music.note.house.fill"
        case .podcasts: "mic.fill"
        case .radios: "dot.radiowaves.left.and.right"
        case .downloads: "arrow.down.circle.fill"
        case .directories: "folder.fill"
        case .favorites: "heart.fill"
        case .shared: "square.and.arrow.up"
        }
    }

    /// Matches the historical hardcoded library hub order, with newer sections appended.
    public static let defaultVisible: [LibraryCategory] = [
        .artists, .albums, .songs, .genres, .playlists,
        .podcasts, .radios, .downloads, .directories, .favorites, .shared
    ]

    /// Deduplicate and guarantee at least one category.
    public static func normalized(_ categories: [LibraryCategory]) -> [LibraryCategory] {
        var seen = Set<LibraryCategory>()
        var result: [LibraryCategory] = []
        for category in categories where seen.insert(category).inserted {
            result.append(category)
        }
        return result.isEmpty ? defaultVisible : result
    }
}

public enum LibraryDisplayType: String, Codable, CaseIterable, Sendable {
    case grid3
    case grid3NoText
    case grid2
    case grid2NoText
    case list

    public var displayName: String {
        switch self {
        case .grid3: "Grid (3)"
        case .grid3NoText: "Grid (3) - No text"
        case .grid2: "Grid (2)"
        case .grid2NoText: "Grid (2) - No text"
        case .list: "List"
        }
    }

    public var systemImage: String {
        switch self {
        case .grid3: "square.grid.3x3"
        case .grid3NoText: "square.grid.3x3.fill"
        case .grid2: "square.grid.2x2"
        case .grid2NoText: "square.grid.2x2.fill"
        case .list: "list.bullet"
        }
    }

    /// Fixed column count for grid layouts; `nil` means list.
    public var gridColumnCount: Int? {
        switch self {
        case .grid3, .grid3NoText: 3
        case .grid2, .grid2NoText: 2
        case .list: nil
        }
    }

    /// Whether album grid cells show title and artist under the artwork.
    public var showsGridText: Bool {
        switch self {
        case .grid3, .grid2: true
        case .grid3NoText, .grid2NoText, .list: false
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case Self.grid3.rawValue, "grid": self = .grid3
        case Self.grid3NoText.rawValue: self = .grid3NoText
        case Self.grid2.rawValue: self = .grid2
        case Self.grid2NoText.rawValue: self = .grid2NoText
        case Self.list.rawValue, "table": self = .list
        default: self = .list
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum HomeSection: String, Codable, CaseIterable, Sendable, Identifiable {
    case recentlyPlayed
    case recentlyAdded
    case favorites
    case playlists
    case podcasts
    case radios
    case genres
    case randomAlbums

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .recentlyPlayed: "Recently Played"
        case .recentlyAdded: "Recently Added"
        case .favorites: "Favorites"
        case .playlists: "Playlists"
        case .podcasts: "Podcasts"
        case .radios: "Radios"
        case .genres: "Genres"
        case .randomAlbums: "Random Albums"
        }
    }
}

public enum StreamFormatPreference: String, Codable, CaseIterable, Sendable {
    case original
    case mp3
    case aac
    case opus
    case flac

    /// Maps legacy streaming-format prefs onto the MP3 bitrate quality model.
    public var asTranscodeQuality: AudioTranscodeQuality {
        switch self {
        case .mp3: .mp3_320
        case .original, .aac, .opus, .flac: .original
        }
    }
}

/// Server-side transcoding quality for lossless sources (FLAC, WAV, …).
public enum AudioTranscodeQuality: String, Codable, CaseIterable, Sendable, Identifiable {
    case original
    case mp3_320
    case mp3_256
    case mp3_192
    case aac_256
    case aac_192
    case aac_128
    /// Only stands in for `aac_128` on a server that can't make AAC.
    case mp3_128

    /// What settings offer.
    public static let choices: [AudioTranscodeQuality] = [
        .original, .mp3_320, .mp3_256, .mp3_192, .aac_256, .aac_192, .aac_128,
    ]

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: "Original"
        case .mp3_320: "MP3 320 kbps"
        case .mp3_256: "MP3 256 kbps"
        case .mp3_192: "MP3 192 kbps"
        case .mp3_128: "MP3 128 kbps"
        case .aac_256: "AAC 256 kbps"
        case .aac_192: "AAC 192 kbps"
        case .aac_128: "AAC 128 kbps"
        }
    }

    /// Target bitrate in kbps for Subsonic `maxBitRate` / Ampache `bitrate`.
    public var maxBitRate: Int? {
        switch self {
        case .original: nil
        case .mp3_320: 320
        case .mp3_256, .aac_256: 256
        case .mp3_192, .aac_192: 192
        case .mp3_128, .aac_128: 128
        }
    }

    public var streamFormat: StreamFormat? {
        switch self {
        case .original: nil
        case .mp3_320, .mp3_256, .mp3_192, .mp3_128: .mp3
        case .aac_256, .aac_192, .aac_128: .aac
        }
    }

    public var isAAC: Bool { streamFormat == .aac }

    /// What to ask for instead when the server can't make AAC. Itself for the others.
    public var withoutAAC: AudioTranscodeQuality {
        switch self {
        case .aac_256: .mp3_256
        case .aac_192: .mp3_192
        case .aac_128: .mp3_128
        case .original, .mp3_320, .mp3_256, .mp3_192, .mp3_128: self
        }
    }

    /// Every quality, the ones that sound best first.
    static let bestFirst: [AudioTranscodeQuality] = [
        .original, .mp3_320, .aac_256, .mp3_256, .aac_192, .mp3_192, .aac_128, .mp3_128,
    ]

    /// Whether a file of this quality will do where `other` is asked for.
    func isAtLeast(_ other: AudioTranscodeQuality) -> Bool {
        (maxBitRate ?? .max) >= (other.maxBitRate ?? .max)
    }

    /// On-disk name suffix so the original and its variants can coexist in the playable cache.
    public var cacheFileName: String? {
        switch self {
        case .original: nil
        case .mp3_320: "mp3.320"
        case .mp3_256: "mp3.256"
        case .mp3_192: "mp3.192"
        case .mp3_128: "mp3.128"
        case .aac_256: "aac.256"
        case .aac_192: "aac.192"
        case .aac_128: "aac.128"
        }
    }

    public static func from(format: StreamFormat, maxBitrate: Int?) -> AudioTranscodeQuality {
        guard format == .mp3 || format == .aac, let maxBitrate else { return .original }
        switch maxBitrate {
        case 288...: return format == .aac ? .aac_256 : .mp3_320
        case 224...: return format == .aac ? .aac_256 : .mp3_256
        case 160...: return format == .aac ? .aac_192 : .mp3_192
        default: return format == .aac ? .aac_128 : .mp3_128
        }
    }

    /// Strips a known quality suffix from a cache file name, returning the playable id.
    public static func playableId(fromCacheFileName name: String) -> String {
        for quality in allCases where quality != .original {
            if let suffix = quality.cacheFileName, name.hasSuffix(".\(suffix)") {
                return String(name.dropLast(suffix.count + 1))
            }
        }
        return name
    }
}

/// Decides whether a play/download request should ask the server to transcode.
public enum AudioTranscodeResolver {
    private static let losslessTokens: Set<String> = [
        "flac", "wav", "wave", "aiff", "aif", "alac", "ape", "wv", "dsf", "dff",
        "pcm", "tak", "tta", "wvc", "audio/flac", "audio/x-flac", "audio/wav",
        "audio/x-wav", "audio/aiff", "audio/x-aiff", "audio/x-alac", "audio/ape",
        "audio/x-ape", "audio/x-wavpack",
    ]

    private static let lossyTokens: Set<String> = [
        "mp3", "mpeg", "mpga", "aac", "mp4", "m4a", "x-m4a", "opus", "x-opus",
        "ogg", "vorbis", "x-vorbis", "wma", "x-ms-wma",
        "audio/mpeg", "audio/mp3", "audio/aac", "audio/mp4", "audio/x-m4a",
        "audio/ogg", "audio/opus", "audio/vorbis",
    ]

    public static func isLossless(contentType: String?) -> Bool {
        matches(contentType, tokens: losslessTokens)
    }

    public static func isKnownLossy(contentType: String?) -> Bool {
        matches(contentType, tokens: lossyTokens)
    }

    /// Returns API params when the user chose an MP3 or AAC quality.
    ///
    /// Known lossy sources are left alone so we do not re-encode MP3/AAC/Opus.
    /// Lossless *and* unknown formats (missing library metadata) request a transcode —
    /// the server knows the real codec and must not be blocked by a nil local `contentType`.
    public static func resolve(
        quality: AudioTranscodeQuality,
        contentType: String?
    ) -> (maxBitRate: Int?, format: StreamFormat?) {
        guard quality != .original else { return (nil, nil) }
        if isKnownLossy(contentType: contentType) { return (nil, nil) }
        return (quality.maxBitRate, quality.streamFormat)
    }

    /// On-disk quality key for a completed transfer. Lossy sources (and `.original`)
    /// land under `.original`; only an actual MP3 or AAC request uses the bitrate suffix.
    public static func storageQuality(
        requested: AudioTranscodeQuality,
        contentType: String?
    ) -> AudioTranscodeQuality {
        resolve(quality: requested, contentType: contentType).format == nil ? .original : requested
    }

    private static func matches(_ contentType: String?, tokens: Set<String>) -> Bool {
        guard let raw = contentType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return false }
        let lowered = raw.lowercased()
        if tokens.contains(lowered) { return true }
        if let mimeSubtype = lowered.split(separator: "/").last {
            let subtype = String(mimeSubtype)
            if tokens.contains(subtype) || tokens.contains("audio/\(subtype)") { return true }
        }
        if let ext = lowered.split(separator: ".").last, tokens.contains(String(ext)) {
            return true
        }
        return false
    }
}

/// A user-selectable ordering for a library list.
///
/// One option drives the fetch's sort descriptors, its head-page predicate and the
/// section ordering together. Those three have to agree: the two-phase load draws a
/// limited head page first, which is only the visual top of the list if the rows the
/// store returns first are also the rows displayed first.
public enum LibrarySortOption: String, Codable, CaseIterable, Sendable, Identifiable {
    case titleAZ
    case titleZA
    case titleSymbolsFirst
    case durationLongest
    case durationShortest
    case ratingHighest
    case playsMost
    /// Smart playlists A–Z#, then regular playlists A–Z#.
    case smartPlaylistsFirst
    /// Albums ranked by the server's newest list (`Album.newestIndex`, 1 = newest). In a
    /// playlist's track list, the most recently added entries first.
    case recentlyAdded
    /// Albums ranked by the server's recent list (`Album.recentIndex`, 1 = played last).
    case recentlyPlayed
    /// A playlist's track list in its own order, which is the order entries were added
    /// unless someone has rearranged it.
    case oldestAdded
    /// Stable pseudo-random order for the current shuffle seed.
    case random

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .titleAZ: "A-Z#"
        case .titleZA: "Z-A#"
        case .titleSymbolsFirst: "#A-Z"
        case .durationLongest: "Longest to shortest"
        case .durationShortest: "Shortest to longest"
        case .ratingHighest: "Rating (high to low)"
        case .playsMost: "Plays (high to low)"
        case .smartPlaylistsFirst: "Smart Playlists"
        case .recentlyAdded: "Recently Added"
        case .recentlyPlayed: "Recently Played"
        case .oldestAdded: "Oldest Added"
        case .random: "Random"
        }
    }

    /// Alphabetical options get letter headers and the A–Z scrubber; the rest render
    /// as one flat list.
    public var isAlphabetical: Bool {
        switch self {
        case .titleAZ, .titleZA, .titleSymbolsFirst: true
        case .durationLongest, .durationShortest, .ratingHighest, .playsMost,
             .smartPlaylistsFirst, .recentlyAdded, .recentlyPlayed, .oldestAdded, .random:
            false
        }
    }

    /// Whether a limited head fetch is a true prefix of the final display order.
    /// Random shuffles the full set in memory, so a capped fetch would be wrong.
    public var supportsHeadPage: Bool { self != .random }

    public var sortsTitleDescending: Bool { self == .titleZA }

    /// Whether the digit and punctuation sections lead the list.
    public var showsSymbolsFirst: Bool { self == .titleSymbolsFirst }

    /// The orderings every library screen offers.
    public static let titleOptions: [LibrarySortOption] = [.titleAZ, .titleZA, .titleSymbolsFirst]

    public static let albumOptions: [LibrarySortOption] =
        titleOptions + [.ratingHighest, .recentlyPlayed, .recentlyAdded, .random]

    public static let songOptions: [LibrarySortOption] =
        titleOptions + [.durationLongest, .durationShortest, .ratingHighest, .playsMost]

    /// Playlists also offer grouping smart lists ahead of regular ones.
    public static let playlistOptions: [LibrarySortOption] = titleOptions + [.smartPlaylistsFirst]

    /// The songs inside one playlist: the Songs list's orderings plus added order, which
    /// only a playlist has.
    public static let playlistSongOptions: [LibrarySortOption] =
        [.recentlyAdded, .oldestAdded] + songOptions

    /// Indices into `keys`, which are in the playlist's own order, arranged for display.
    ///
    /// No server says when an entry was added: Subsonic and Ampache both return a
    /// playlist as a bare ordered list. Both append new songs to the end, though, so
    /// position is the added order. Titles group the way the Songs list's sections do, and
    /// every ordering falls back to position on a tie, so equal keys don't swap places
    /// between reloads.
    public func playlistDisplayOrder(of keys: [PlaylistEntrySortKey]) -> [Int] {
        let positions = Array(keys.indices)
        switch self {
        case .oldestAdded, .smartPlaylistsFirst, .recentlyPlayed, .random:
            return positions
        case .recentlyAdded:
            return positions.reversed()
        case .titleAZ, .titleZA, .titleSymbolsFirst:
            return titleOrder(of: keys.map(\.sortTitle))
        case .durationLongest, .durationShortest, .ratingHighest, .playsMost:
            return positions.sorted { a, b in
                let keyA = keys[a], keyB = keys[b]
                switch self {
                case .durationLongest:
                    if keyA.duration != keyB.duration { return keyA.duration > keyB.duration }
                case .durationShortest:
                    if keyA.duration != keyB.duration { return keyA.duration < keyB.duration }
                case .ratingHighest:
                    if keyA.rating != keyB.rating { return keyA.rating > keyB.rating }
                default:
                    if keyA.playCount != keyB.playCount { return keyA.playCount > keyB.playCount }
                }
                // Secondary title, like the Songs list, so ties stay alphabetical.
                if keyA.sortTitle != keyB.sortTitle { return keyA.sortTitle < keyB.sortTitle }
                return a < b
            }
        }
    }

    /// Indices into `sortTitles` in this option's title order, grouped the way the
    /// library lists' letter sections are. Ties keep their positions, so titles already in
    /// order come back as `0..<count`. Options that don't sort by title read as A–Z#.
    func titleOrder(of sortTitles: [String]) -> [Int] {
        let descending = sortsTitleDescending
        let groupRanks = sortTitles.map { Self.titleGroupRank($0, symbolsFirst: showsSymbolsFirst) }
        return sortTitles.indices.sorted { a, b in
            if groupRanks[a] != groupRanks[b] { return groupRanks[a] < groupRanks[b] }
            let titleA = sortTitles[a], titleB = sortTitles[b]
            if titleA != titleB { return descending ? titleA > titleB : titleA < titleB }
            return a < b
        }
    }

    /// Where a title's section falls: A–Z, then digits, other scripts and everything else
    /// — or those three first for `#A-Z`. Mirrors the app's `sectionInitial`.
    private static func titleGroupRank(_ sortTitle: String, symbolsFirst: Bool) -> Int {
        let group: Int
        if let first = sortTitle.first {
            let initial = String(first).folding(options: .diacriticInsensitive, locale: nil).uppercased()
            if initial.rangeOfCharacter(from: .decimalDigits) != nil {
                group = 1
            } else if initial.rangeOfCharacter(from: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ")) != nil {
                group = 0
            } else if initial.rangeOfCharacter(from: .letters) != nil {
                group = 2
            } else {
                group = 3
            }
        } else {
            group = 3
        }
        guard symbolsFirst else { return group }
        return group == 0 ? 3 : group - 1
    }
}

/// What a playlist entry sorts on, read off its song once rather than on every
/// comparison.
public struct PlaylistEntrySortKey: Sendable, Equatable {
    public var sortTitle: String
    public var duration: TimeInterval
    public var rating: Int
    public var playCount: Int

    public init(sortTitle: String, duration: TimeInterval, rating: Int, playCount: Int) {
        self.sortTitle = sortTitle
        self.duration = duration
        self.rating = rating
        self.playCount = playCount
    }
}

/// Per-screen sort choices. Grouped into one value so the settings snapshot needs a
/// single field rather than one per library screen.
public struct LibrarySortSelection: Codable, Sendable, Equatable {
    public var artists: LibrarySortOption
    public var albums: LibrarySortOption
    public var songs: LibrarySortOption
    public var genres: LibrarySortOption
    public var playlists: LibrarySortOption
    /// The track list inside a playlist, shared by every playlist.
    public var playlistSongs: LibrarySortOption
    /// Which credited role the Artists list shows. Not a sort, but it lives beside the
    /// artists ordering in the same menu.
    public var artistRole: ArtistRoleFilter

    public init(
        artists: LibrarySortOption = .titleAZ,
        albums: LibrarySortOption = .titleAZ,
        songs: LibrarySortOption = .titleAZ,
        genres: LibrarySortOption = .titleAZ,
        playlists: LibrarySortOption = .titleAZ,
        playlistSongs: LibrarySortOption = .oldestAdded,
        artistRole: ArtistRoleFilter = .albumArtists
    ) {
        self.artistRole = artistRole
        self.artists = artists
        self.albums = albums
        self.songs = songs
        self.genres = genres
        self.playlists = playlists
        self.playlistSongs = playlistSongs
    }

    /// Every field is optional on the way in. Settings saved before a screen had its own
    /// choice lack that key, and a strict decode would throw away the whole settings blob
    /// rather than just default the one new field.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Self.default
        artists = try c.decodeIfPresent(LibrarySortOption.self, forKey: .artists) ?? fallback.artists
        albums = try c.decodeIfPresent(LibrarySortOption.self, forKey: .albums) ?? fallback.albums
        songs = try c.decodeIfPresent(LibrarySortOption.self, forKey: .songs) ?? fallback.songs
        genres = try c.decodeIfPresent(LibrarySortOption.self, forKey: .genres) ?? fallback.genres
        playlists = try c.decodeIfPresent(LibrarySortOption.self, forKey: .playlists) ?? fallback.playlists
        playlistSongs = try c.decodeIfPresent(LibrarySortOption.self, forKey: .playlistSongs)
            ?? fallback.playlistSongs
        // A role this build doesn't know decodes to the default instead of failing.
        artistRole = (try? c.decodeIfPresent(ArtistRoleFilter.self, forKey: .artistRole)) ?? fallback.artistRole
    }

    public static let `default` = LibrarySortSelection()
}

/// Artists list filter by credited role. Raw values are Navidrome's role names.
public enum ArtistRoleFilter: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Everyone in the library, whatever their credit.
    case all
    case albumArtists = "albumartist"
    case mainCredits = "maincredit"
    case composers = "composer"
    case lyricists = "lyricist"
    case arrangers = "arranger"
    case performers = "performer"
    case conductors = "conductor"
    case producers = "producer"
    case directors = "director"
    case engineers = "engineer"
    case mixers = "mixer"
    case remixers = "remixer"
    case djMixers = "djmixer"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: "All Artists"
        case .albumArtists: "Album Artists"
        case .mainCredits: "Main Credits"
        case .composers: "Composers"
        case .lyricists: "Lyricists"
        case .arrangers: "Arrangers"
        case .performers: "Performers"
        case .conductors: "Conductors"
        case .producers: "Producers"
        case .directors: "Directors"
        case .engineers: "Engineers"
        case .mixers: "Mixers"
        case .remixers: "Remixers"
        case .djMixers: "DJ Mixers"
        }
    }

    /// The Artists screen's title for this choice, given the roles the library offers.
    ///
    /// The default (album artists) is just "Artists", the way most libraries mean it; the
    /// menu still names it "Album Artists" so the choice is clear next to "All Artists".
    /// A library with no roles has no filter at all, so its one list is plain "Artists"
    /// too, not "All Artists".
    public func screenTitle(in available: [ArtistRoleFilter]) -> String {
        guard !available.isEmpty else { return "Artists" }
        let applied = effective(in: available)
        return applied == .albumArtists ? "Artists" : applied.displayName
    }

    /// The `Artist.rolesRaw` fragment that marks this role. Nil for `.all`.
    public var storedToken: String? {
        self == .all ? nil : "|\(rawValue)|"
    }

    /// The choices to offer given the roles stored in the library: All Artists and Album
    /// Artists always, then only roles somebody actually holds. Empty when the library
    /// carries no roles at all, so the filter can stay out of the menu.
    public static func available(in storedRoles: Set<String>) -> [ArtistRoleFilter] {
        guard !storedRoles.isEmpty else { return [] }
        let extras = allCases.filter { $0 != .all && $0 != .albumArtists && storedRoles.contains($0.rawValue) }
        return [.all, .albumArtists] + extras
    }

    /// What the list actually applies: a choice the library can't satisfy shows everyone.
    public func effective(in available: [ArtistRoleFilter]) -> ArtistRoleFilter {
        available.contains(self) ? self : .all
    }
}

public enum RemoteItemStatus: Int, Codable, CaseIterable, Sendable {
    case available = 0
    case missing = 1
    case deleted = 2
}

public enum LogLevelRaw: String, Codable, Sendable {
    case debug, info, warning, error
}
