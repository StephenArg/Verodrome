import Foundation
import Combine

/// Observable app settings used by SwiftUI screens and Kit consumers.
@MainActor
public final class SettingsStore: ObservableObject {
    public static let shared = SettingsStore()

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let lock = NSLock()

    private enum Keys {
        static let snapshot = "com.verodrome.settings.snapshot.v1"
        static let appSettings = "com.verodrome.settings.app"
        static let userSettings = "com.verodrome.settings.user"
        static let accountSettingsPrefix = "com.verodrome.settings.account."
        static let didAddSharedCategory = "com.verodrome.settings.migration.sharedCategory"
    }

    // MARK: - UI-facing published properties

    @Published public var themePreference: ThemePreference = .system
    @Published public var isLibrarySynced: Bool = false
    @Published public var libraryDisplayType: LibraryDisplayType = .list
    @Published public var librarySort: LibrarySortSelection = .default
    /// Songs list only: when on, the list shows tracks that have a local file.
    @Published public var songsDownloadedOnly: Bool = false
    @Published public var showMiniLyrics: Bool = true
    /// When the music server has no lyrics, fall back to a lookup on LRCLIB.
    @Published public var lrcLibLyricsEnabled: Bool = true
    /// Whether the full-screen player shows lyrics in place of the artwork.
    @Published public var showLyricsInPlayer: Bool = false
    /// How long artwork stays visible before the lyrics crossfade on each track.
    @Published public var lyricsArtworkHold: LyricsArtworkHold = .default
    /// Whether the full-screen player is washed with the current cover's color.
    @Published public var changingColorsInPlayer: Bool = true
    /// Sound animations in the full-screen player. Off by default.
    @Published public var visualizer: VisualizerSettings = .default
    @Published public var showRatingStars: Bool = true
    @Published public var showSongInfo: Bool = false
    /// Last.fm popular tracks on artist pages, when the library has enough of them.
    @Published public var showArtistTopSongs: Bool = true
    /// Background fill of Popular lists for likely next artists and the play-queue window.
    @Published public var autoCacheArtistPopularSongs: Bool = true
    @Published public var explicitDetectionEnabled: Bool = true
    @Published public var explicitSensitivity: LyricsExplicitSensitivity = .default
    @Published public var explicitBlacklistWords: [String] = []
    @Published public var explicitWhitelistWords: [String] = []
    @Published public var explicitWordListChangedAt: Date? = nil
    @Published public var hideExplicitSongs: Bool = false
    /// Marks matching words in on-screen lyrics. Off by default.
    @Published public var highlightExplicitLyrics: Bool = false
    /// One button in the players for favorites and playlists: a plus that makes the song a
    /// favorite, then a check that opens the playlist sheet.
    @Published public var combinesFavoriteAndPlaylists: Bool = false
    /// The logo draws itself while the app opens. Off shows it as a still image.
    @Published public var launchAnimationEnabled: Bool = true
    /// Full-screen views an iPhone shows while it plays and is left alone.
    @Published public var listeningScreens: ListeningScreenSettings = .default
    /// The full-screen player's bottom row and song details.
    @Published public var playerLayout: PlayerLayoutSettings = .default
    /// Hold skip jumps by `miniSkipInterval` instead of changing playback speed.
    @Published public var miniSkipEnabled: Bool = true
    @Published public var miniSkipInterval: MiniSkipInterval = .default
    /// CarPlay Next/Previous hold: interval jumps instead of 2× / 0.5×.
    @Published public var carPlayMiniSkipEnabled: Bool = false
    @Published public var carPlayMiniSkipInterval: MiniSkipInterval = .default
    @Published public var streamingQualityWifi: AudioTranscodeQuality = .original
    @Published public var streamingQualityCellular: AudioTranscodeQuality = .original
    @Published public var downloadTranscodeQuality: AudioTranscodeQuality = .original
    @Published public var smartQueuePrefetchEnabled: Bool = true
    @Published public var smartQueueStaleHours: Int = 18
    @Published public var queuePrefetchSongsAhead: Int = UserSettings.defaultSongsAhead
    @Published public var queuePrefetchSongsBehind: Int = UserSettings.defaultSongsBehind
    @Published public var cacheLimitBytes: Int64 = PlayableCacheLimit.default.rawValue
    @Published public var gaplessPlaybackEnabled: Bool = true
    /// When the queue runs low, append similar-song radio so listening can continue.
    @Published public var radioContinuationEnabled: Bool = true
    @Published public var queueSyncEnabled: Bool = true
    @Published public var wordByWordLyricsEnabled: Bool = true
    @Published public var playbackReportEnabled: Bool = true
    @Published public var crossfadeEnabled: Bool = false
    @Published public var crossfadeDurationSeconds: Double = 3
    @Published public var replayGainEnabled: Bool = false
    @Published public var scrobbleTiming: ScrobbleTiming = .default
    @Published public var offlineModeEnabled: Bool = false
    @Published public var artworkDownloadSetting: ArtworkDownloadSetting = .always
    /// When pinned downloads may transfer. Queue prefetch is never held by this.
    @Published public var automaticDownloadNetwork: AutomaticDownloadNetwork = .wifiOnly
    @Published public var swipeLeftAction: String = "queue"
    @Published public var swipeRightAction: String = "download"
    /// A playlist's own rows. Same choices as song rows, plus "remove".
    @Published public var playlistSwipeLeftAction: String = "queue"
    @Published public var playlistSwipeRightAction: String = "download"
    @Published public var hapticsEnabled: Bool = true
    @Published public var developerWindowSizes: Bool = false
    @Published public var enabledHomeSections: [HomeSection] = HomeSection.allCases
    @Published public var enabledRootTabs: [RootTabItem] = RootTabItem.defaultVisible
    @Published public var enabledLibraryCategories: [LibraryCategory] = LibraryCategory.defaultVisible
    /// With several accounts signed in, their libraries are shown as one.
    @Published public var mergesAccounts: Bool = false
    /// Library sync progress at the top of Home. Settings always shows the same bar.
    @Published public var showLibrarySyncProgressOnHome: Bool = true

    private struct Snapshot: Codable {
        var themePreference: ThemePreference
        var isLibrarySynced: Bool
        var libraryDisplayType: LibraryDisplayType
        var librarySort: LibrarySortSelection
        var songsDownloadedOnly: Bool
        var showMiniLyrics: Bool
        var lrcLibLyricsEnabled: Bool
        var showLyricsInPlayer: Bool
        var lyricsArtworkHold: LyricsArtworkHold
        var changingColorsInPlayer: Bool
        var visualizer: VisualizerSettings
        var showRatingStars: Bool
        var showSongInfo: Bool
        var showArtistTopSongs: Bool
        var autoCacheArtistPopularSongs: Bool
        var explicitDetectionEnabled: Bool
        var explicitSensitivity: LyricsExplicitSensitivity
        var explicitBlacklistWords: [String]
        var explicitWhitelistWords: [String]
        var explicitWordListChangedAt: Date?
        var hideExplicitSongs: Bool
        var highlightExplicitLyrics: Bool
        var combinesFavoriteAndPlaylists: Bool
        var launchAnimationEnabled: Bool
        var listeningScreens: ListeningScreenSettings
        var playerLayout: PlayerLayoutSettings
        var miniSkipEnabled: Bool
        var miniSkipInterval: MiniSkipInterval
        var carPlayMiniSkipEnabled: Bool
        var carPlayMiniSkipInterval: MiniSkipInterval
        var streamingQualityWifi: AudioTranscodeQuality
        var streamingQualityCellular: AudioTranscodeQuality
        var downloadTranscodeQuality: AudioTranscodeQuality
        var smartQueuePrefetchEnabled: Bool
        var smartQueueStaleHours: Int
        var queuePrefetchSongsAhead: Int
        var queuePrefetchSongsBehind: Int
        var cacheLimitBytes: Int64
        var gaplessPlaybackEnabled: Bool
        var radioContinuationEnabled: Bool
        var queueSyncEnabled: Bool
        var wordByWordLyricsEnabled: Bool
        var playbackReportEnabled: Bool
        var crossfadeEnabled: Bool
        var crossfadeDurationSeconds: Double
        var replayGainEnabled: Bool
        var scrobbleTiming: ScrobbleTiming
        var offlineModeEnabled: Bool
        var artworkDownloadSetting: ArtworkDownloadSetting
        var automaticDownloadNetwork: AutomaticDownloadNetwork
        var swipeLeftAction: String
        var swipeRightAction: String
        var playlistSwipeLeftAction: String
        var playlistSwipeRightAction: String
        var hapticsEnabled: Bool
        var developerWindowSizes: Bool
        var enabledHomeSections: [HomeSection]
        var enabledRootTabs: [RootTabItem]
        var enabledLibraryCategories: [LibraryCategory]
        var mergesAccounts: Bool
        var showLibrarySyncProgressOnHome: Bool

        init(
            themePreference: ThemePreference,
            isLibrarySynced: Bool,
            libraryDisplayType: LibraryDisplayType,
            librarySort: LibrarySortSelection,
            songsDownloadedOnly: Bool,
            showMiniLyrics: Bool,
            lrcLibLyricsEnabled: Bool,
            showLyricsInPlayer: Bool,
            lyricsArtworkHold: LyricsArtworkHold,
            changingColorsInPlayer: Bool,
            visualizer: VisualizerSettings,
            showRatingStars: Bool,
            showSongInfo: Bool,
            showArtistTopSongs: Bool,
            autoCacheArtistPopularSongs: Bool,
            explicitDetectionEnabled: Bool,
            explicitSensitivity: LyricsExplicitSensitivity,
            explicitBlacklistWords: [String],
            explicitWhitelistWords: [String],
            explicitWordListChangedAt: Date?,
            hideExplicitSongs: Bool,
            highlightExplicitLyrics: Bool,
            combinesFavoriteAndPlaylists: Bool,
            launchAnimationEnabled: Bool,
            listeningScreens: ListeningScreenSettings,
            playerLayout: PlayerLayoutSettings,
            miniSkipEnabled: Bool,
            miniSkipInterval: MiniSkipInterval,
            carPlayMiniSkipEnabled: Bool,
            carPlayMiniSkipInterval: MiniSkipInterval,
            streamingQualityWifi: AudioTranscodeQuality,
            streamingQualityCellular: AudioTranscodeQuality,
            downloadTranscodeQuality: AudioTranscodeQuality,
            smartQueuePrefetchEnabled: Bool,
            smartQueueStaleHours: Int,
            queuePrefetchSongsAhead: Int,
            queuePrefetchSongsBehind: Int,
            cacheLimitBytes: Int64,
            gaplessPlaybackEnabled: Bool,
            radioContinuationEnabled: Bool,
            queueSyncEnabled: Bool,
            wordByWordLyricsEnabled: Bool,
            playbackReportEnabled: Bool,
            crossfadeEnabled: Bool,
            crossfadeDurationSeconds: Double,
            replayGainEnabled: Bool,
            scrobbleTiming: ScrobbleTiming,
            offlineModeEnabled: Bool,
            artworkDownloadSetting: ArtworkDownloadSetting,
            automaticDownloadNetwork: AutomaticDownloadNetwork,
            swipeLeftAction: String,
            swipeRightAction: String,
            playlistSwipeLeftAction: String,
            playlistSwipeRightAction: String,
            hapticsEnabled: Bool,
            developerWindowSizes: Bool,
            enabledHomeSections: [HomeSection],
            enabledRootTabs: [RootTabItem],
            enabledLibraryCategories: [LibraryCategory],
            mergesAccounts: Bool,
            showLibrarySyncProgressOnHome: Bool
        ) {
            self.themePreference = themePreference
            self.isLibrarySynced = isLibrarySynced
            self.libraryDisplayType = libraryDisplayType
            self.librarySort = librarySort
            self.songsDownloadedOnly = songsDownloadedOnly
            self.showMiniLyrics = showMiniLyrics
            self.lrcLibLyricsEnabled = lrcLibLyricsEnabled
            self.showLyricsInPlayer = showLyricsInPlayer
            self.lyricsArtworkHold = lyricsArtworkHold
            self.changingColorsInPlayer = changingColorsInPlayer
            self.visualizer = visualizer
            self.showRatingStars = showRatingStars
            self.showSongInfo = showSongInfo
            self.showArtistTopSongs = showArtistTopSongs
            self.autoCacheArtistPopularSongs = autoCacheArtistPopularSongs
            self.explicitDetectionEnabled = explicitDetectionEnabled
            self.explicitSensitivity = explicitSensitivity
            self.explicitBlacklistWords = explicitBlacklistWords
            self.explicitWhitelistWords = explicitWhitelistWords
            self.explicitWordListChangedAt = explicitWordListChangedAt
            self.hideExplicitSongs = hideExplicitSongs
            self.highlightExplicitLyrics = highlightExplicitLyrics
            self.combinesFavoriteAndPlaylists = combinesFavoriteAndPlaylists
            self.launchAnimationEnabled = launchAnimationEnabled
            self.listeningScreens = listeningScreens
            self.playerLayout = playerLayout
            self.miniSkipEnabled = miniSkipEnabled
            self.miniSkipInterval = miniSkipInterval
            self.carPlayMiniSkipEnabled = carPlayMiniSkipEnabled
            self.carPlayMiniSkipInterval = carPlayMiniSkipInterval
            self.streamingQualityWifi = streamingQualityWifi
            self.streamingQualityCellular = streamingQualityCellular
            self.downloadTranscodeQuality = downloadTranscodeQuality
            self.smartQueuePrefetchEnabled = smartQueuePrefetchEnabled
            self.smartQueueStaleHours = smartQueueStaleHours
            self.queuePrefetchSongsAhead = queuePrefetchSongsAhead
            self.queuePrefetchSongsBehind = queuePrefetchSongsBehind
            self.cacheLimitBytes = cacheLimitBytes
            self.gaplessPlaybackEnabled = gaplessPlaybackEnabled
            self.radioContinuationEnabled = radioContinuationEnabled
            self.queueSyncEnabled = queueSyncEnabled
            self.wordByWordLyricsEnabled = wordByWordLyricsEnabled
            self.playbackReportEnabled = playbackReportEnabled
            self.crossfadeEnabled = crossfadeEnabled
            self.crossfadeDurationSeconds = crossfadeDurationSeconds
            self.replayGainEnabled = replayGainEnabled
            self.scrobbleTiming = scrobbleTiming
            self.offlineModeEnabled = offlineModeEnabled
            self.artworkDownloadSetting = artworkDownloadSetting
            self.automaticDownloadNetwork = automaticDownloadNetwork
            self.swipeLeftAction = swipeLeftAction
            self.swipeRightAction = swipeRightAction
            self.playlistSwipeLeftAction = playlistSwipeLeftAction
            self.playlistSwipeRightAction = playlistSwipeRightAction
            self.hapticsEnabled = hapticsEnabled
            self.developerWindowSizes = developerWindowSizes
            self.enabledHomeSections = enabledHomeSections
            self.enabledRootTabs = enabledRootTabs
            self.enabledLibraryCategories = enabledLibraryCategories
            self.mergesAccounts = mergesAccounts
            self.showLibrarySyncProgressOnHome = showLibrarySyncProgressOnHome
        }

        private enum CodingKeys: String, CodingKey {
            case themePreference
            case isLibrarySynced
            case libraryDisplayType
            case librarySort
            case songsDownloadedOnly
            case showMiniLyrics
            case lrcLibLyricsEnabled
            case showLyricsInPlayer
            case lyricsArtworkHold
            case changingColorsInPlayer
            case visualizer
            case showRatingStars
            case showSongInfo
            case showArtistTopSongs
            case autoCacheArtistPopularSongs
            case explicitDetectionEnabled
            case explicitSensitivity
            case explicitBlacklistWords
            case explicitWhitelistWords
            case explicitWordListChangedAt
            case hideExplicitSongs
            case highlightExplicitLyrics
            case combinesFavoriteAndPlaylists
            case launchAnimationEnabled
            case listeningScreens
            case playerLayout
            case miniSkipEnabled
            case miniSkipInterval
            case carPlayMiniSkipEnabled
            case carPlayMiniSkipInterval
            case streamingQualityWifi
            case streamingQualityCellular
            case downloadTranscodeQuality
            case smartQueuePrefetchEnabled
            case smartQueueStaleHours
            case queuePrefetchSongsAhead
            case queuePrefetchSongsBehind
            case cacheLimitBytes
            case gaplessPlaybackEnabled
            case radioContinuationEnabled
            case queueSyncEnabled
            case wordByWordLyricsEnabled
            case playbackReportEnabled
            case crossfadeEnabled
            case crossfadeDurationSeconds
            case replayGainEnabled
            case scrobbleTiming
            case offlineModeEnabled
            case artworkDownloadSetting
            case automaticDownloadNetwork
            case swipeLeftAction
            case swipeRightAction
            case playlistSwipeLeftAction
            case playlistSwipeRightAction
            case hapticsEnabled
            case developerWindowSizes
            case enabledHomeSections
            case enabledRootTabs
            case enabledLibraryCategories
            case mergesAccounts
            case showLibrarySyncProgressOnHome
            case streamFormat // legacy
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            themePreference = try c.decode(ThemePreference.self, forKey: .themePreference)
            isLibrarySynced = try c.decode(Bool.self, forKey: .isLibrarySynced)
            libraryDisplayType = try c.decode(LibraryDisplayType.self, forKey: .libraryDisplayType)
            librarySort = try c.decodeIfPresent(LibrarySortSelection.self, forKey: .librarySort) ?? .default
            songsDownloadedOnly = try c.decodeIfPresent(Bool.self, forKey: .songsDownloadedOnly) ?? false
            showMiniLyrics = try c.decode(Bool.self, forKey: .showMiniLyrics)
            lrcLibLyricsEnabled = try c.decodeIfPresent(Bool.self, forKey: .lrcLibLyricsEnabled) ?? true
            showLyricsInPlayer = try c.decodeIfPresent(Bool.self, forKey: .showLyricsInPlayer) ?? false
            lyricsArtworkHold = try c.decodeIfPresent(LyricsArtworkHold.self, forKey: .lyricsArtworkHold) ?? .default
            changingColorsInPlayer = try c.decodeIfPresent(Bool.self, forKey: .changingColorsInPlayer) ?? true
            visualizer = try c.decodeIfPresent(VisualizerSettings.self, forKey: .visualizer) ?? .default
            showRatingStars = try c.decodeIfPresent(Bool.self, forKey: .showRatingStars) ?? true
            showSongInfo = try c.decodeIfPresent(Bool.self, forKey: .showSongInfo) ?? false
            showArtistTopSongs = try c.decodeIfPresent(Bool.self, forKey: .showArtistTopSongs) ?? true
            autoCacheArtistPopularSongs = try c.decodeIfPresent(Bool.self, forKey: .autoCacheArtistPopularSongs) ?? true
            explicitDetectionEnabled = try c.decodeIfPresent(Bool.self, forKey: .explicitDetectionEnabled) ?? true
            explicitSensitivity = try c.decodeIfPresent(LyricsExplicitSensitivity.self, forKey: .explicitSensitivity) ?? .default
            explicitBlacklistWords = UserSettings.normalizedWords(
                try c.decodeIfPresent([String].self, forKey: .explicitBlacklistWords) ?? []
            )
            explicitWhitelistWords = UserSettings.normalizedWords(
                try c.decodeIfPresent([String].self, forKey: .explicitWhitelistWords) ?? []
            )
            explicitWordListChangedAt = try c.decodeIfPresent(Date.self, forKey: .explicitWordListChangedAt)
            hideExplicitSongs = try c.decodeIfPresent(Bool.self, forKey: .hideExplicitSongs) ?? false
            highlightExplicitLyrics = try c.decodeIfPresent(Bool.self, forKey: .highlightExplicitLyrics) ?? false
            combinesFavoriteAndPlaylists = try c.decodeIfPresent(Bool.self, forKey: .combinesFavoriteAndPlaylists) ?? false
            launchAnimationEnabled = try c.decodeIfPresent(Bool.self, forKey: .launchAnimationEnabled) ?? true
            listeningScreens = try c.decodeIfPresent(ListeningScreenSettings.self, forKey: .listeningScreens) ?? .default
            playerLayout = try c.decodeIfPresent(PlayerLayoutSettings.self, forKey: .playerLayout)
                ?? .standard(combinesFavoriteAndPlaylists: combinesFavoriteAndPlaylists)
            miniSkipEnabled = try c.decodeIfPresent(Bool.self, forKey: .miniSkipEnabled) ?? true
            miniSkipInterval = try c.decodeIfPresent(MiniSkipInterval.self, forKey: .miniSkipInterval) ?? .default
            carPlayMiniSkipEnabled = try c.decodeIfPresent(Bool.self, forKey: .carPlayMiniSkipEnabled) ?? false
            carPlayMiniSkipInterval = try c.decodeIfPresent(MiniSkipInterval.self, forKey: .carPlayMiniSkipInterval)
                ?? miniSkipInterval
            let legacyFormat = try c.decodeIfPresent(StreamFormatPreference.self, forKey: .streamFormat)
            let migrated = legacyFormat?.asTranscodeQuality ?? .original
            streamingQualityWifi = try c.decodeIfPresent(AudioTranscodeQuality.self, forKey: .streamingQualityWifi) ?? migrated
            streamingQualityCellular = try c.decodeIfPresent(AudioTranscodeQuality.self, forKey: .streamingQualityCellular) ?? migrated
            downloadTranscodeQuality = try c.decodeIfPresent(AudioTranscodeQuality.self, forKey: .downloadTranscodeQuality) ?? .original
            smartQueuePrefetchEnabled = try c.decode(Bool.self, forKey: .smartQueuePrefetchEnabled)
            smartQueueStaleHours = try c.decode(Int.self, forKey: .smartQueueStaleHours)
            queuePrefetchSongsAhead = UserSettings.clampedAhead(
                try c.decodeIfPresent(Int.self, forKey: .queuePrefetchSongsAhead) ?? UserSettings.defaultSongsAhead
            )
            queuePrefetchSongsBehind = UserSettings.clampedBehind(
                try c.decodeIfPresent(Int.self, forKey: .queuePrefetchSongsBehind) ?? UserSettings.defaultSongsBehind
            )
            cacheLimitBytes = try c.decodeIfPresent(Int64.self, forKey: .cacheLimitBytes) ?? PlayableCacheLimit.default.rawValue
            gaplessPlaybackEnabled = try c.decodeIfPresent(Bool.self, forKey: .gaplessPlaybackEnabled) ?? true
            radioContinuationEnabled = try c.decodeIfPresent(Bool.self, forKey: .radioContinuationEnabled) ?? true
            queueSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .queueSyncEnabled) ?? true
            wordByWordLyricsEnabled = try c.decodeIfPresent(Bool.self, forKey: .wordByWordLyricsEnabled) ?? true
            playbackReportEnabled = try c.decodeIfPresent(Bool.self, forKey: .playbackReportEnabled) ?? true
            crossfadeEnabled = try c.decodeIfPresent(Bool.self, forKey: .crossfadeEnabled) ?? false
            crossfadeDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .crossfadeDurationSeconds) ?? 3
            replayGainEnabled = try c.decodeIfPresent(Bool.self, forKey: .replayGainEnabled) ?? false
            scrobbleTiming = try c.decodeIfPresent(ScrobbleTiming.self, forKey: .scrobbleTiming) ?? .default
            offlineModeEnabled = try c.decode(Bool.self, forKey: .offlineModeEnabled)
            artworkDownloadSetting = try c.decode(ArtworkDownloadSetting.self, forKey: .artworkDownloadSetting)
            automaticDownloadNetwork = try c.decodeIfPresent(
                AutomaticDownloadNetwork.self,
                forKey: .automaticDownloadNetwork
            ) ?? .wifiOnly
            swipeLeftAction = try c.decode(String.self, forKey: .swipeLeftAction)
            swipeRightAction = try c.decode(String.self, forKey: .swipeRightAction)
            // Until it's set, a playlist swipes the way song rows do — which is what it
            // did before it had a setting of its own.
            playlistSwipeLeftAction = try c.decodeIfPresent(String.self, forKey: .playlistSwipeLeftAction)
                ?? swipeLeftAction
            playlistSwipeRightAction = try c.decodeIfPresent(String.self, forKey: .playlistSwipeRightAction)
                ?? swipeRightAction
            hapticsEnabled = try c.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? true
            developerWindowSizes = try c.decode(Bool.self, forKey: .developerWindowSizes)
            enabledHomeSections = try c.decode([HomeSection].self, forKey: .enabledHomeSections)
            enabledRootTabs = RootTabItem.normalized(
                try c.decodeIfPresent([RootTabItem].self, forKey: .enabledRootTabs) ?? RootTabItem.defaultVisible
            )
            enabledLibraryCategories = LibraryCategory.normalized(
                try c.decodeIfPresent([LibraryCategory].self, forKey: .enabledLibraryCategories)
                    ?? LibraryCategory.defaultVisible
            )
            mergesAccounts = try c.decodeIfPresent(Bool.self, forKey: .mergesAccounts) ?? false
            showLibrarySyncProgressOnHome = try c.decodeIfPresent(
                Bool.self,
                forKey: .showLibrarySyncProgressOnHome
            ) ?? true
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(themePreference, forKey: .themePreference)
            try c.encode(isLibrarySynced, forKey: .isLibrarySynced)
            try c.encode(libraryDisplayType, forKey: .libraryDisplayType)
            try c.encode(librarySort, forKey: .librarySort)
            try c.encode(songsDownloadedOnly, forKey: .songsDownloadedOnly)
            try c.encode(showMiniLyrics, forKey: .showMiniLyrics)
            try c.encode(lrcLibLyricsEnabled, forKey: .lrcLibLyricsEnabled)
            try c.encode(showLyricsInPlayer, forKey: .showLyricsInPlayer)
            try c.encode(lyricsArtworkHold, forKey: .lyricsArtworkHold)
            try c.encode(changingColorsInPlayer, forKey: .changingColorsInPlayer)
            try c.encode(visualizer, forKey: .visualizer)
            try c.encode(showRatingStars, forKey: .showRatingStars)
            try c.encode(showSongInfo, forKey: .showSongInfo)
            try c.encode(showArtistTopSongs, forKey: .showArtistTopSongs)
            try c.encode(autoCacheArtistPopularSongs, forKey: .autoCacheArtistPopularSongs)
            try c.encode(explicitDetectionEnabled, forKey: .explicitDetectionEnabled)
            try c.encode(explicitSensitivity, forKey: .explicitSensitivity)
            try c.encode(explicitBlacklistWords, forKey: .explicitBlacklistWords)
            try c.encode(explicitWhitelistWords, forKey: .explicitWhitelistWords)
            try c.encodeIfPresent(explicitWordListChangedAt, forKey: .explicitWordListChangedAt)
            try c.encode(hideExplicitSongs, forKey: .hideExplicitSongs)
            try c.encode(highlightExplicitLyrics, forKey: .highlightExplicitLyrics)
            try c.encode(combinesFavoriteAndPlaylists, forKey: .combinesFavoriteAndPlaylists)
            try c.encode(launchAnimationEnabled, forKey: .launchAnimationEnabled)
            try c.encode(listeningScreens, forKey: .listeningScreens)
            try c.encode(playerLayout, forKey: .playerLayout)
            try c.encode(miniSkipEnabled, forKey: .miniSkipEnabled)
            try c.encode(miniSkipInterval, forKey: .miniSkipInterval)
            try c.encode(carPlayMiniSkipEnabled, forKey: .carPlayMiniSkipEnabled)
            try c.encode(carPlayMiniSkipInterval, forKey: .carPlayMiniSkipInterval)
            try c.encode(streamingQualityWifi, forKey: .streamingQualityWifi)
            try c.encode(streamingQualityCellular, forKey: .streamingQualityCellular)
            try c.encode(downloadTranscodeQuality, forKey: .downloadTranscodeQuality)
            try c.encode(smartQueuePrefetchEnabled, forKey: .smartQueuePrefetchEnabled)
            try c.encode(smartQueueStaleHours, forKey: .smartQueueStaleHours)
            try c.encode(queuePrefetchSongsAhead, forKey: .queuePrefetchSongsAhead)
            try c.encode(queuePrefetchSongsBehind, forKey: .queuePrefetchSongsBehind)
            try c.encode(cacheLimitBytes, forKey: .cacheLimitBytes)
            try c.encode(gaplessPlaybackEnabled, forKey: .gaplessPlaybackEnabled)
            try c.encode(radioContinuationEnabled, forKey: .radioContinuationEnabled)
            try c.encode(queueSyncEnabled, forKey: .queueSyncEnabled)
            try c.encode(wordByWordLyricsEnabled, forKey: .wordByWordLyricsEnabled)
            try c.encode(playbackReportEnabled, forKey: .playbackReportEnabled)
            try c.encode(crossfadeEnabled, forKey: .crossfadeEnabled)
            try c.encode(crossfadeDurationSeconds, forKey: .crossfadeDurationSeconds)
            try c.encode(replayGainEnabled, forKey: .replayGainEnabled)
            try c.encode(scrobbleTiming, forKey: .scrobbleTiming)
            try c.encode(offlineModeEnabled, forKey: .offlineModeEnabled)
            try c.encode(artworkDownloadSetting, forKey: .artworkDownloadSetting)
            try c.encode(automaticDownloadNetwork, forKey: .automaticDownloadNetwork)
            try c.encode(swipeLeftAction, forKey: .swipeLeftAction)
            try c.encode(swipeRightAction, forKey: .swipeRightAction)
            try c.encode(playlistSwipeLeftAction, forKey: .playlistSwipeLeftAction)
            try c.encode(playlistSwipeRightAction, forKey: .playlistSwipeRightAction)
            try c.encode(hapticsEnabled, forKey: .hapticsEnabled)
            try c.encode(developerWindowSizes, forKey: .developerWindowSizes)
            try c.encode(enabledHomeSections, forKey: .enabledHomeSections)
            try c.encode(enabledRootTabs, forKey: .enabledRootTabs)
            try c.encode(enabledLibraryCategories, forKey: .enabledLibraryCategories)
            try c.encode(mergesAccounts, forKey: .mergesAccounts)
            try c.encode(showLibrarySyncProgressOnHome, forKey: .showLibrarySyncProgressOnHome)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadSnapshot()
        addSharedCategoryOnce()
        syncTypedStoresFromPublished()
    }

    /// The visible library categories are persisted as a list, so an install that
    /// predates a new section never sees it. The flag is what makes this a one-off:
    /// someone who removes Shared on purpose should not get it back next launch.
    private func addSharedCategoryOnce() {
        guard !defaults.bool(forKey: Keys.didAddSharedCategory) else { return }
        defaults.set(true, forKey: Keys.didAddSharedCategory)

        guard !enabledLibraryCategories.contains(.shared) else { return }
        enabledLibraryCategories.append(.shared)
        save()
    }

    /// Records that the explicit-detection word lists or preset changed, so stored
    /// ratings are rechecked the next time lyrics load.
    public func markExplicitWordListChanged() {
        explicitWordListChangedAt = .now
        save()
    }

    /// Combines the heart and the + or splits them up, and swaps Add to Playlist and the
    /// sleep timer in the player's bottom row to match.
    public func setCombinesFavoriteAndPlaylists(_ isCombined: Bool) {
        guard isCombined != combinesFavoriteAndPlaylists else { return }
        combinesFavoriteAndPlaylists = isCombined
        playerLayout.setCombined(isCombined)
    }

    public func save() {
        let snapshot = Snapshot(
            themePreference: themePreference,
            isLibrarySynced: isLibrarySynced,
            libraryDisplayType: libraryDisplayType,
            librarySort: librarySort,
            songsDownloadedOnly: songsDownloadedOnly,
            showMiniLyrics: showMiniLyrics,
            lrcLibLyricsEnabled: lrcLibLyricsEnabled,
            showLyricsInPlayer: showLyricsInPlayer,
            lyricsArtworkHold: lyricsArtworkHold,
            changingColorsInPlayer: changingColorsInPlayer,
            visualizer: visualizer,
            showRatingStars: showRatingStars,
            showSongInfo: showSongInfo,
            showArtistTopSongs: showArtistTopSongs,
            autoCacheArtistPopularSongs: autoCacheArtistPopularSongs,
            explicitDetectionEnabled: explicitDetectionEnabled,
            explicitSensitivity: explicitSensitivity,
            explicitBlacklistWords: UserSettings.normalizedWords(explicitBlacklistWords),
            explicitWhitelistWords: UserSettings.normalizedWords(explicitWhitelistWords),
            explicitWordListChangedAt: explicitWordListChangedAt,
            hideExplicitSongs: hideExplicitSongs,
            highlightExplicitLyrics: highlightExplicitLyrics,
            combinesFavoriteAndPlaylists: combinesFavoriteAndPlaylists,
            launchAnimationEnabled: launchAnimationEnabled,
            listeningScreens: listeningScreens,
            playerLayout: playerLayout,
            miniSkipEnabled: miniSkipEnabled,
            miniSkipInterval: miniSkipInterval,
            carPlayMiniSkipEnabled: carPlayMiniSkipEnabled,
            carPlayMiniSkipInterval: carPlayMiniSkipInterval,
            streamingQualityWifi: streamingQualityWifi,
            streamingQualityCellular: streamingQualityCellular,
            downloadTranscodeQuality: downloadTranscodeQuality,
            smartQueuePrefetchEnabled: smartQueuePrefetchEnabled,
            smartQueueStaleHours: smartQueueStaleHours,
            queuePrefetchSongsAhead: UserSettings.clampedAhead(queuePrefetchSongsAhead),
            queuePrefetchSongsBehind: UserSettings.clampedBehind(queuePrefetchSongsBehind),
            cacheLimitBytes: cacheLimitBytes,
            gaplessPlaybackEnabled: gaplessPlaybackEnabled,
            radioContinuationEnabled: radioContinuationEnabled,
            queueSyncEnabled: queueSyncEnabled,
            wordByWordLyricsEnabled: wordByWordLyricsEnabled,
            playbackReportEnabled: playbackReportEnabled,
            crossfadeEnabled: crossfadeEnabled,
            crossfadeDurationSeconds: crossfadeDurationSeconds,
            replayGainEnabled: replayGainEnabled,
            scrobbleTiming: scrobbleTiming,
            offlineModeEnabled: offlineModeEnabled,
            artworkDownloadSetting: artworkDownloadSetting,
            automaticDownloadNetwork: automaticDownloadNetwork,
            swipeLeftAction: swipeLeftAction,
            swipeRightAction: swipeRightAction,
            playlistSwipeLeftAction: playlistSwipeLeftAction,
            playlistSwipeRightAction: playlistSwipeRightAction,
            hapticsEnabled: hapticsEnabled,
            developerWindowSizes: developerWindowSizes,
            enabledHomeSections: enabledHomeSections,
            enabledRootTabs: RootTabItem.normalized(enabledRootTabs),
            enabledLibraryCategories: LibraryCategory.normalized(enabledLibraryCategories),
            mergesAccounts: mergesAccounts,
            showLibrarySyncProgressOnHome: showLibrarySyncProgressOnHome
        )
        save(key: Keys.snapshot, value: snapshot)
        syncTypedStoresFromPublished()
        if offlineModeEnabled != loadUserSettings().isOfflineMode {
            NotificationCenter.default.post(name: .offlineModeChanged, object: nil)
        }
    }

    /// Switches Offline Mode, keeps it and tells the player and the pending changes.
    public func setOfflineMode(_ isOn: Bool) {
        guard isOn != offlineModeEnabled else { return }
        offlineModeEnabled = isOn
        save()
        NotificationCenter.default.post(name: .offlineModeChanged, object: nil)
    }

    // MARK: - Typed settings used by Kit internals

    public func loadAppSettings() -> AppSettings {
        load(key: Keys.appSettings, default: .default)
    }

    public func saveAppSettings(_ settings: AppSettings) {
        save(key: Keys.appSettings, value: settings)
        if isLibrarySynced != settings.isLibrarySynced {
            isLibrarySynced = settings.isLibrarySynced
        }
    }

    public func loadUserSettings() -> UserSettings {
        var user = load(key: Keys.userSettings, default: UserSettings.default)
        user.isOfflineMode = offlineModeEnabled
        user.smartQueuePrefetchEnabled = smartQueuePrefetchEnabled
        user.queuePrefetchStaleHours = smartQueueStaleHours
        user.queuePrefetchSongsAhead = UserSettings.clampedAhead(queuePrefetchSongsAhead)
        user.queuePrefetchSongsBehind = UserSettings.clampedBehind(queuePrefetchSongsBehind)
        user.cacheLimitBytes = cacheLimitBytes
        user.streamingQualityWifi = streamingQualityWifi
        user.streamingQualityCellular = streamingQualityCellular
        user.downloadTranscodeQuality = downloadTranscodeQuality
        user.gaplessPlaybackEnabled = gaplessPlaybackEnabled
        user.radioContinuationEnabled = radioContinuationEnabled
        user.queueSyncEnabled = queueSyncEnabled
        user.wordByWordLyricsEnabled = wordByWordLyricsEnabled
        user.playbackReportEnabled = playbackReportEnabled
        user.crossfadeEnabled = crossfadeEnabled
        user.crossfadeDurationSeconds = crossfadeDurationSeconds
        user.replayGainEnabled = replayGainEnabled
        user.scrobbleTiming = scrobbleTiming
        user.hapticsEnabled = hapticsEnabled
        user.showLyricsWhenAvailable = showMiniLyrics
        user.lrcLibLyricsEnabled = lrcLibLyricsEnabled
        user.showLyricsInPlayer = showLyricsInPlayer
        user.lyricsArtworkHold = lyricsArtworkHold
        user.changingColorsInPlayer = changingColorsInPlayer
        user.visualizer = visualizer
        user.showRatingStars = showRatingStars
        user.showSongInfo = showSongInfo
        user.showArtistTopSongs = showArtistTopSongs
        user.autoCacheArtistPopularSongs = autoCacheArtistPopularSongs
        user.explicitDetectionEnabled = explicitDetectionEnabled
        user.explicitSensitivity = explicitSensitivity
        user.explicitBlacklistWords = UserSettings.normalizedWords(explicitBlacklistWords)
        user.explicitWhitelistWords = UserSettings.normalizedWords(explicitWhitelistWords)
        user.explicitWordListChangedAt = explicitWordListChangedAt
        user.hideExplicitSongs = hideExplicitSongs
        user.highlightExplicitLyrics = highlightExplicitLyrics
        return user
    }

    public func saveUserSettings(_ settings: UserSettings) {
        save(key: Keys.userSettings, value: settings)
        offlineModeEnabled = settings.isOfflineMode
        smartQueuePrefetchEnabled = settings.smartQueuePrefetchEnabled
        smartQueueStaleHours = settings.queuePrefetchStaleHours
        queuePrefetchSongsAhead = settings.queuePrefetchSongsAhead
        queuePrefetchSongsBehind = settings.queuePrefetchSongsBehind
        cacheLimitBytes = settings.cacheLimitBytes
        streamingQualityWifi = settings.streamingQualityWifi
        streamingQualityCellular = settings.streamingQualityCellular
        downloadTranscodeQuality = settings.downloadTranscodeQuality
        gaplessPlaybackEnabled = settings.gaplessPlaybackEnabled
        radioContinuationEnabled = settings.radioContinuationEnabled
        queueSyncEnabled = settings.queueSyncEnabled
        wordByWordLyricsEnabled = settings.wordByWordLyricsEnabled
        playbackReportEnabled = settings.playbackReportEnabled
        crossfadeEnabled = settings.crossfadeEnabled
        crossfadeDurationSeconds = settings.crossfadeDurationSeconds
        replayGainEnabled = settings.replayGainEnabled
        scrobbleTiming = settings.scrobbleTiming
        hapticsEnabled = settings.hapticsEnabled
        showMiniLyrics = settings.showLyricsWhenAvailable
        lrcLibLyricsEnabled = settings.lrcLibLyricsEnabled
        showLyricsInPlayer = settings.showLyricsInPlayer
        lyricsArtworkHold = settings.lyricsArtworkHold
        changingColorsInPlayer = settings.changingColorsInPlayer
        visualizer = settings.visualizer
        showRatingStars = settings.showRatingStars
        showSongInfo = settings.showSongInfo
        showArtistTopSongs = settings.showArtistTopSongs
        autoCacheArtistPopularSongs = settings.autoCacheArtistPopularSongs
        explicitDetectionEnabled = settings.explicitDetectionEnabled
        explicitSensitivity = settings.explicitSensitivity
        explicitBlacklistWords = settings.explicitBlacklistWords
        explicitWhitelistWords = settings.explicitWhitelistWords
        explicitWordListChangedAt = settings.explicitWordListChangedAt
        hideExplicitSongs = settings.hideExplicitSongs
        highlightExplicitLyrics = settings.highlightExplicitLyrics
        save()
    }

    public func loadAccountSettings(for accountKey: AccountInfo.Key) -> AccountSettings {
        load(key: accountSettingsKey(for: accountKey), default: .default)
    }

    public func saveAccountSettings(_ settings: AccountSettings, for accountKey: AccountInfo.Key) {
        // Not applied to the running app. `homeSections` and `artworkDownloadSetting` are
        // choices for the whole app, and copying the account's over them put the Home screen
        // and Download Artwork back to their defaults after a sign-in.
        save(key: accountSettingsKey(for: accountKey), value: settings)
    }

    public func updateAccountSettings(for accountKey: AccountInfo.Key, _ change: (inout AccountSettings) -> Void) {
        var settings = loadAccountSettings(for: accountKey)
        change(&settings)
        saveAccountSettings(settings, for: accountKey)
    }

    /// Whether a library has been fetched used to be noted once for the whole app, which was
    /// about the account in use.
    func adoptAppWideSyncState(for accountKey: AccountInfo.Key) {
        guard loadAccountSettings(for: accountKey).tracksBackfillVersion == nil else { return }
        let app = loadAppSettings()
        updateAccountSettings(for: accountKey) {
            $0.isLibrarySynced = isLibrarySynced
            $0.tracksBackfillVersion = app.tracksBackfillVersion
        }
    }

    public func removeAccountSettings(for accountKey: AccountInfo.Key) {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: accountSettingsKey(for: accountKey))
    }

    private func accountSettingsKey(for accountKey: AccountInfo.Key) -> String {
        Keys.accountSettingsPrefix + accountKey.storageKey
    }

    // MARK: - Account picture

    /// The account's picture. An account that has never had one is given one of the
    /// built-in photos at random, and keeps it from then on.
    public func avatar(for accountKey: AccountInfo.Key) -> AccountAvatar {
        var generator = SystemRandomNumberGenerator()
        return avatar(for: accountKey, using: &generator)
    }

    public func avatar<Generator: RandomNumberGenerator>(
        for accountKey: AccountInfo.Key,
        using generator: inout Generator
    ) -> AccountAvatar {
        if let stored = loadAccountSettings(for: accountKey).avatarId,
           let avatar = AccountAvatar(storageId: stored) {
            return avatar
        }
        return assignRandomAvatar(for: accountKey, using: &generator)
    }

    /// Replaces the account's picture with a built-in photo chosen at random.
    @discardableResult
    public func assignRandomAvatar<Generator: RandomNumberGenerator>(
        for accountKey: AccountInfo.Key,
        using generator: inout Generator
    ) -> AccountAvatar {
        let chosen = AccountAvatar.builtIn(BuiltInAvatar.random(using: &generator))
        setAvatar(chosen, for: accountKey)
        return chosen
    }

    public func setAvatar(_ avatar: AccountAvatar, for accountKey: AccountInfo.Key) {
        updateAccountSettings(for: accountKey) { $0.avatarId = avatar.storageId }
    }

    private func loadSnapshot() {
        if let snapshot: Snapshot = loadOptional(key: Keys.snapshot) {
            themePreference = snapshot.themePreference
            isLibrarySynced = snapshot.isLibrarySynced
            libraryDisplayType = snapshot.libraryDisplayType
            librarySort = snapshot.librarySort
            songsDownloadedOnly = snapshot.songsDownloadedOnly
            showMiniLyrics = snapshot.showMiniLyrics
            lrcLibLyricsEnabled = snapshot.lrcLibLyricsEnabled
            showLyricsInPlayer = snapshot.showLyricsInPlayer
            lyricsArtworkHold = snapshot.lyricsArtworkHold
            changingColorsInPlayer = snapshot.changingColorsInPlayer
            visualizer = snapshot.visualizer
            showRatingStars = snapshot.showRatingStars
            showSongInfo = snapshot.showSongInfo
            showArtistTopSongs = snapshot.showArtistTopSongs
            autoCacheArtistPopularSongs = snapshot.autoCacheArtistPopularSongs
            explicitDetectionEnabled = snapshot.explicitDetectionEnabled
            explicitSensitivity = snapshot.explicitSensitivity
            explicitBlacklistWords = snapshot.explicitBlacklistWords
            explicitWhitelistWords = snapshot.explicitWhitelistWords
            explicitWordListChangedAt = snapshot.explicitWordListChangedAt
            hideExplicitSongs = snapshot.hideExplicitSongs
            highlightExplicitLyrics = snapshot.highlightExplicitLyrics
            combinesFavoriteAndPlaylists = snapshot.combinesFavoriteAndPlaylists
            launchAnimationEnabled = snapshot.launchAnimationEnabled
            listeningScreens = snapshot.listeningScreens
            playerLayout = snapshot.playerLayout
            miniSkipEnabled = snapshot.miniSkipEnabled
            miniSkipInterval = snapshot.miniSkipInterval
            carPlayMiniSkipEnabled = snapshot.carPlayMiniSkipEnabled
            carPlayMiniSkipInterval = snapshot.carPlayMiniSkipInterval
            streamingQualityWifi = snapshot.streamingQualityWifi
            streamingQualityCellular = snapshot.streamingQualityCellular
            downloadTranscodeQuality = snapshot.downloadTranscodeQuality
            smartQueuePrefetchEnabled = snapshot.smartQueuePrefetchEnabled
            smartQueueStaleHours = snapshot.smartQueueStaleHours
            queuePrefetchSongsAhead = snapshot.queuePrefetchSongsAhead
            queuePrefetchSongsBehind = snapshot.queuePrefetchSongsBehind
            cacheLimitBytes = snapshot.cacheLimitBytes
            gaplessPlaybackEnabled = snapshot.gaplessPlaybackEnabled
            radioContinuationEnabled = snapshot.radioContinuationEnabled
            queueSyncEnabled = snapshot.queueSyncEnabled
            wordByWordLyricsEnabled = snapshot.wordByWordLyricsEnabled
            playbackReportEnabled = snapshot.playbackReportEnabled
            crossfadeEnabled = snapshot.crossfadeEnabled
            crossfadeDurationSeconds = snapshot.crossfadeDurationSeconds
            replayGainEnabled = snapshot.replayGainEnabled
            scrobbleTiming = snapshot.scrobbleTiming
            offlineModeEnabled = snapshot.offlineModeEnabled
            artworkDownloadSetting = snapshot.artworkDownloadSetting
            automaticDownloadNetwork = snapshot.automaticDownloadNetwork
            swipeLeftAction = snapshot.swipeLeftAction
            swipeRightAction = snapshot.swipeRightAction
            playlistSwipeLeftAction = snapshot.playlistSwipeLeftAction
            playlistSwipeRightAction = snapshot.playlistSwipeRightAction
            hapticsEnabled = snapshot.hapticsEnabled
            developerWindowSizes = snapshot.developerWindowSizes
            enabledHomeSections = snapshot.enabledHomeSections
            enabledRootTabs = RootTabItem.normalized(snapshot.enabledRootTabs)
            enabledLibraryCategories = LibraryCategory.normalized(snapshot.enabledLibraryCategories)
            mergesAccounts = snapshot.mergesAccounts
            showLibrarySyncProgressOnHome = snapshot.showLibrarySyncProgressOnHome
            return
        }
        let app = loadAppSettings()
        let user = load(key: Keys.userSettings, default: UserSettings.default)
        isLibrarySynced = app.isLibrarySynced
        offlineModeEnabled = user.isOfflineMode
        smartQueuePrefetchEnabled = user.smartQueuePrefetchEnabled
        smartQueueStaleHours = user.queuePrefetchStaleHours
        queuePrefetchSongsAhead = user.queuePrefetchSongsAhead
        queuePrefetchSongsBehind = user.queuePrefetchSongsBehind
        cacheLimitBytes = user.cacheLimitBytes
        streamingQualityWifi = user.streamingQualityWifi
        streamingQualityCellular = user.streamingQualityCellular
        downloadTranscodeQuality = user.downloadTranscodeQuality
        gaplessPlaybackEnabled = user.gaplessPlaybackEnabled
        radioContinuationEnabled = user.radioContinuationEnabled
        queueSyncEnabled = user.queueSyncEnabled
        wordByWordLyricsEnabled = user.wordByWordLyricsEnabled
        playbackReportEnabled = user.playbackReportEnabled
        crossfadeEnabled = user.crossfadeEnabled
        crossfadeDurationSeconds = user.crossfadeDurationSeconds
        replayGainEnabled = user.replayGainEnabled
        scrobbleTiming = user.scrobbleTiming
        hapticsEnabled = user.hapticsEnabled
        showMiniLyrics = user.showLyricsWhenAvailable
        lrcLibLyricsEnabled = user.lrcLibLyricsEnabled
        showLyricsInPlayer = user.showLyricsInPlayer
        lyricsArtworkHold = user.lyricsArtworkHold
        changingColorsInPlayer = user.changingColorsInPlayer
        visualizer = user.visualizer
        showRatingStars = user.showRatingStars
        showSongInfo = user.showSongInfo
        showArtistTopSongs = user.showArtistTopSongs
        autoCacheArtistPopularSongs = user.autoCacheArtistPopularSongs
        explicitDetectionEnabled = user.explicitDetectionEnabled
        explicitSensitivity = user.explicitSensitivity
        explicitBlacklistWords = user.explicitBlacklistWords
        explicitWhitelistWords = user.explicitWhitelistWords
        explicitWordListChangedAt = user.explicitWordListChangedAt
        hideExplicitSongs = user.hideExplicitSongs
        highlightExplicitLyrics = user.highlightExplicitLyrics
    }

    private func syncTypedStoresFromPublished() {
        var app = loadAppSettings()
        app.isLibrarySynced = isLibrarySynced
        save(key: Keys.appSettings, value: app)

        var user = load(key: Keys.userSettings, default: UserSettings.default)
        user.isOfflineMode = offlineModeEnabled
        user.smartQueuePrefetchEnabled = smartQueuePrefetchEnabled
        user.queuePrefetchStaleHours = smartQueueStaleHours
        user.queuePrefetchSongsAhead = UserSettings.clampedAhead(queuePrefetchSongsAhead)
        user.queuePrefetchSongsBehind = UserSettings.clampedBehind(queuePrefetchSongsBehind)
        user.cacheLimitBytes = cacheLimitBytes
        user.streamingQualityWifi = streamingQualityWifi
        user.streamingQualityCellular = streamingQualityCellular
        user.downloadTranscodeQuality = downloadTranscodeQuality
        user.gaplessPlaybackEnabled = gaplessPlaybackEnabled
        user.radioContinuationEnabled = radioContinuationEnabled
        user.queueSyncEnabled = queueSyncEnabled
        user.wordByWordLyricsEnabled = wordByWordLyricsEnabled
        user.playbackReportEnabled = playbackReportEnabled
        user.crossfadeEnabled = crossfadeEnabled
        user.crossfadeDurationSeconds = crossfadeDurationSeconds
        user.replayGainEnabled = replayGainEnabled
        user.scrobbleTiming = scrobbleTiming
        user.hapticsEnabled = hapticsEnabled
        user.showLyricsWhenAvailable = showMiniLyrics
        user.lrcLibLyricsEnabled = lrcLibLyricsEnabled
        user.showLyricsInPlayer = showLyricsInPlayer
        user.lyricsArtworkHold = lyricsArtworkHold
        user.changingColorsInPlayer = changingColorsInPlayer
        user.visualizer = visualizer
        user.showRatingStars = showRatingStars
        user.showSongInfo = showSongInfo
        user.showArtistTopSongs = showArtistTopSongs
        user.autoCacheArtistPopularSongs = autoCacheArtistPopularSongs
        user.explicitDetectionEnabled = explicitDetectionEnabled
        user.explicitSensitivity = explicitSensitivity
        user.explicitBlacklistWords = UserSettings.normalizedWords(explicitBlacklistWords)
        user.explicitWhitelistWords = UserSettings.normalizedWords(explicitWhitelistWords)
        user.explicitWordListChangedAt = explicitWordListChangedAt
        user.hideExplicitSongs = hideExplicitSongs
        user.highlightExplicitLyrics = highlightExplicitLyrics
        save(key: Keys.userSettings, value: user)
    }

    private func load<T: Codable>(key: String, default defaultValue: T) -> T {
        loadOptional(key: key) ?? defaultValue
    }

    private func loadOptional<T: Codable>(key: String) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    private func save<T: Codable>(key: String, value: T) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? encoder.encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
