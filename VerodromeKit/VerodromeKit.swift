import Foundation
import SwiftData
import Combine
import UIKit

@MainActor
public final class VerodromeKit: ObservableObject {
    public static let shared = VerodromeKit()

    public let settings = SettingsStore.shared
    public let settingsStore = SettingsStore.shared
    public let observableSettings = ObservableSettings()
    public let networkMonitor = NetworkMonitor.shared
    public let accountStore = AccountStore.shared
    public let librarySync = LibrarySyncCoordinator.shared
    public let eventLogger = EventLogger.shared

    public private(set) var storage: PersistentStorage?
    /// One per signed-in account, by `AccountInfo.Key.storageKey`.
    private var sessions: [String: AccountSession] = [:]
    /// Which accounts' libraries are on screen.
    public let libraryScope = LibraryScope.shared
    public private(set) var player: PlayerFacadeImpl?
    private var audioOrchestrator: AudioPlayer?
    public private(set) var queueHandler: PlayQueueHandler?
    public private(set) var queueStore: FilePlayerQueueStore?
    /// What `queueStore` is pointed at.
    private var storedQueueKey: String?
    public private(set) var queueCachePolicy: QueueCachePolicyManager?
    public private(set) var popularPrefetch: ArtistPopularSongsPrefetcher?
    public private(set) var downloadManager: DownloadManager?
    public private(set) var playlistDownloads: PlaylistDownloadCoordinator?
    public private(set) var downloadNetworkPolicy: DownloadNetworkPolicy?
    public private(set) var artworkDownloadManager: ArtworkDownloadManager?
    public private(set) var playableCache: FilePlayableCache?
    public private(set) var lyricsCache: LyricsCache?
    public private(set) var scrobbleSyncer: ScrobbleSyncer?
    public let remoteQueue = RemoteQueueSync()
    private var remoteQueueCancellables = Set<AnyCancellable>()
    private let playbackReporter = PlaybackReporter()
    private var playbackReporterCancellables = Set<AnyCancellable>()
    private var offlineModeCancellable: AnyCancellable?
    public private(set) var audioSessionHandler = AudioSessionHandler()
    public private(set) var nowPlayingHandler = NowPlayingInfoCenterHandler()
    public private(set) var remoteCommandHandler = RemoteCommandCenterHandler()
    public private(set) var isInitialized = false
    /// True while the first `initialize()` call is still on its way to `isInitialized`.
    private var isInitializing = false
    /// Later callers that arrived while the first was running. They resume where that
    /// one sets `isInitialized`, which is where they used to return immediately.
    private var initializationWaiters: [CheckedContinuation<Void, Never>] = []
    public let artworkResolver = ArtworkResolver.shared

    @Published public var syncProgressMessage: String = ""
    @Published public var launchPhase: LaunchPhase = .loading
    /// Full-screen overlay while canonical IDs are probed/rewritten. The rewrite itself
    /// is main-actor SwiftData work, so this flag is published and a frame is yielded
    /// *before* that work so the overlay can actually paint.
    @Published public private(set) var isRemappingCanonicalIds = false
    @Published public private(set) var idMigrationStatusText = "Updating library IDs…"
    private var overlayRetainCount = 0
    /// Overlapping REST calls can all come back `40` at once; one sign-out is enough.
    private var isLoggingOutForInvalidCredentials = false
    private var credentialsRejectedObserver: (any NSObjectProtocol)?

    public enum LaunchPhase: Equatable {
        case loading, login, syncing, main
    }

    private init() {}

    public var userSettings: UserSettings { settings.loadUserSettings() }
    public var appSettings: AppSettings { settings.loadAppSettings() }

    public func initialize(inMemory: Bool = false) async {
        if isInitialized { return }
        // The app, CarPlay and the Watch can each start this (the last two after a
        // background launch). The body suspends, so a second caller arriving meanwhile
        // used to run it all again: a second player, a second set of remote commands.
        if isInitializing {
            await withCheckedContinuation { initializationWaiters.append($0) }
            return
        }
        isInitializing = true
        observeCredentialFailures()
        // Bind account settings before anything reads `observableSettings.account`.
        // Without this, cold launch leaves the in-memory copy at `.default`, the
        // canonical-ID gate sees a nil server type, and streaming keeps pre-0.64 IDs.
        if let key = accountStore.activeAccountKey() {
            settings.adoptAppWideSyncState(for: key)
            observableSettings.reload(accountKey: key)
        }
        let storage = inMemory ? PersistentStorage(inMemory: true) : PersistentStorage.shared
        self.storage = storage
        libraryScope.refresh()
        let playablesRoot = FilePlayableCache.storageRoot()
        let lyricsRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VerodromeLyrics", isDirectory: true)
        DownloadOwnerUpgrade.runIfNeeded(context: storage.mainContext, playables: playablesRoot, lyrics: lyricsRoot)
        let cache = FilePlayableCache(root: playablesRoot)
        self.playableCache = cache

        let lyrics = LyricsCache(root: lyricsRoot, wordTimingsSince: Self.wordTimingsSince())
        self.lyricsCache = lyrics

        let urlProvider = BackendURLProvider { [weak self] key, timeout in
            await self?.signedInBackend(forAccount: key, timeout: timeout)
        }
        let downloader = DownloadManager(urlProvider: urlProvider, cache: cache, isOffline: settings.offlineModeEnabled)
        self.downloadManager = downloader

        let artRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VerodromeArtwork", isDirectory: true)
        let artManager = ArtworkDownloadManager(
            urlProvider: PermittedArtworkURLs(urlProvider) { [weak self] in
                guard let self else { return false }
                return self.settings.artworkDownloadSetting
                    .allowsDownloads(isUnmetered: self.networkMonitor.isUnmeteredForDownloads)
            },
            cacheDirectory: artRoot
        )
        self.artworkDownloadManager = artManager
        artworkResolver.attach(manager: artManager)

        let queueStore = FilePlayerQueueStore(accountKey: queueKey)
        self.queueStore = queueStore
        storedQueueKey = queueKey
        let queue = PlayQueueHandler(persister: queueStore)
        self.queueHandler = queue
        let backendPlayer = BackendAudioPlayer(urlProvider: urlProvider, cache: cache)
        backendPlayer.onWillStartAudio = { [weak self] in self?.audioSessionHandler.claimForPlayback() }
        let audio = AudioPlayer(queueHandler: queue, backend: backendPlayer, settings: { [weak self] in
            self?.settings.loadUserSettings() ?? .default
        })
        self.audioOrchestrator = audio
        attachScrobbleSyncer(to: audio, inMemory: inMemory)
        let facade = PlayerFacadeImpl(audioPlayer: audio)
        self.player = facade
        facade.attachNowPlaying(nowPlayingHandler)
        facade.attachArtworkResolver(artworkResolver)

        attachRemoteQueue(player: facade, queue: queue)
        attachPlaybackReporter(player: facade, backend: backendPlayer)

        // Bring the last session's queue back before anything else reads the player, so
        // the mini player and queue screen are populated on the first frame. Parked right
        // away too, so a play pressed before the sign-in is done starts where it left off.
        // Lyrics wait for the server, which is asked for them before anyone else.
        await queue.loadFromDisk()
        await restoreParkedTrack(fetchesLyrics: false)
        let loadsBeforeSignIn = audio.loadCount

        let policy = QueueCachePolicyManager(
            queue: queue,
            cache: cache,
            downloader: downloader,
            artwork: artManager,
            settings: { [weak self] in self?.settings.loadUserSettings() ?? .default }
        )
        self.queueCachePolicy = policy

        let popularPrefetch = ArtistPopularSongsPrefetcher()
        self.popularPrefetch = popularPrefetch
        popularPrefetch.start()
        policy.onWindowItems = { [weak popularPrefetch] items in
            popularPrefetch?.prefetch(queueItems: items)
        }
        await ArtistPopularSongsCache.shared.loadAll()
        policy.start()

        let playlistDownloads = PlaylistDownloadCoordinator(
            downloader: downloader,
            syncerProvider: { [weak self] key in self?.librarySyncer(forAccount: key) }
        )
        self.playlistDownloads = playlistDownloads
        // Builds in the background, so the player's first look at the add-to-playlist
        // button finds an answer rather than starting the read itself.
        PlaylistMembershipIndex.shared.rebuildIfNeeded()

        let networkPolicy = DownloadNetworkPolicy(
            downloader: downloader,
            monitor: networkMonitor,
            settingProvider: { [weak self] in self?.settings.automaticDownloadNetwork ?? .wifiOnly }
        )
        networkPolicy.setAllowedHandler { [weak playlistDownloads] in
            await playlistDownloads?.reconcile()
        }
        self.downloadNetworkPolicy = networkPolicy
        await networkPolicy.apply()
        // The published setting, because every place that changes Offline Mode sets it.
        offlineModeCancellable = settings.$offlineModeEnabled.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in await self?.applyOfflineModeToDownloads() }
            }

        let bg = BackgroundLibrarySyncer(
            sessionsProvider: { [weak self] in self?.visibleSessions ?? [] },
            autoDownloadProvider: { [weak self] in
                guard let downloader = self?.downloadManager else { return nil }
                return AutoDownloadSyncer(downloader: downloader)
            },
            autoCacheNewestProvider: { [weak self] key in
                self?.settings.loadAccountSettings(for: key).autoCacheNewest ?? false
            },
            playlistDownloadsProvider: { [weak self] in self?.playlistDownloads }
        )
        BackgroundFetchSyncer.shared = BackgroundFetchSyncer(
            librarySyncer: bg,
            policyPrune: { [weak policy] in Task { @MainActor in policy?.pruneStale() } }
        )

        audioSessionHandler.prepare()
        audioSessionHandler.isPlaying = { [weak facade] in facade?.isPlaying == true }
        audioSessionHandler.onInterrupt = { [weak facade] began in
            if began { facade?.pause() } else { facade?.play() }
        }
        remoteCommandHandler.bind(player: facade)
        refreshLaunchPhase()
        await AlbumExplicitTrackSync.backfillIfNeeded()
        isInitialized = true
        isInitializing = false
        let waiters = initializationWaiters
        initializationWaiters = []
        waiters.forEach { $0.resume() }

        if accountStore.activeAccountKey() != nil {
            _ = try? await ensureActiveLibrarySyncer()
            // Re-auth with a stale password signs the account out. Don't keep restoring
            // a queue or kicking a sync for a session that is already gone.
            guard accountStore.activeAccountKey() != nil else { return }
            // Again now that the server can be asked for its lyrics, and that a migration can
            // have changed the track's id. Not over something the user started meanwhile.
            await restoreParkedTrack(at: audio.backend.currentTime, ifUntouchedSince: loadsBeforeSignIn)
            LibraryActions.shared.forgetMissingDownloads()
            // The download queue is memory only, so downloads the last session left
            // unfinished — or parked waiting for Wi-Fi — have to be put back on it.
            await playlistDownloads.resumePending()
            // Offline favorites / playlist edits from a previous session.
            await activeSession?.mutationSyncer?.flush()
            signInOtherVisibleAccounts()
            // Cold launch: refresh catalog in background and resume track backfill if incomplete.
            librarySync.runBackground()
        }
    }

    /// Counts plays from the start, signed in or not: a play heard before the server answers,
    /// or without a connection at all, waits until it can be sent.
    private func attachScrobbleSyncer(to audio: AudioPlayer, inMemory: Bool) {
        let scrobble = ScrobbleSyncer(
            uploader: LibrarySyncerScrobbleUploader { [weak self] key in
                guard let self, !self.settings.offlineModeEnabled else { return nil }
                return key == nil ? self.activeLibrarySyncer : self.librarySyncer(forAccount: key)
            },
            file: inMemory ? nil : ScrobbleSyncer.defaultFile,
            timing: { [weak self] in self?.settings.scrobbleTiming ?? .default }
        )
        scrobble.onScrobble = { playableId in
            LibraryActions.shared.recordPlay(playableId: playableId)
        }
        scrobbleSyncer = scrobble
        audio.attachScrobbleSyncer(scrobble)
    }

    private func attachRemoteQueue(player: PlayerFacadeImpl, queue: PlayQueueHandler) {
        remoteQueue.attach(RemoteQueueSync.Environment(
            isEnabled: { [weak self] in self?.settings.queueSyncEnabled ?? false },
            accountKey: { [weak self] in self?.accountStore.activeAccountKey()?.storageKey },
            localQueue: { [weak player, weak queue] in
                guard let player, let queue else { return nil }
                return RemoteQueueSync.LocalQueue(
                    items: queue.activeQueue,
                    currentIndex: queue.currentIndex,
                    position: player.currentTime,
                    isPlaying: player.isPlaying,
                    contextGeneration: queue.contextGeneration,
                    accountKey: AccountStore.shared.activeAccountKey()?.storageKey
                )
            },
            provider: { [weak self] in
                guard let self, !self.settings.offlineModeEnabled else { throw LibrarySyncerError.offline }
                guard let syncer = try await self.ensureActiveLibrarySyncer() else { throw BackendError.notAuthenticated }
                return syncer as? any PlayQueueSyncing
            },
            play: { [weak player] items, index, position in
                await player?.play(items: items, startAt: index, position: position)
            },
            beginBackgroundWork: { Self.beginBackgroundWork(named: "SaveQueue") }
        ))
        player.$isPlaying.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.remoteQueue.playbackChanged(isPlaying: $0) }
            .store(in: &remoteQueueCancellables)
        player.$currentItem.map(\.?.entryId).removeDuplicates().dropFirst().map { _ in () }
            .merge(with: NotificationCenter.default.publisher(for: .verodromeQueueChanged).map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.remoteQueue.queueChanged() }
            .store(in: &remoteQueueCancellables)
        settings.$queueSyncEnabled.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.remoteQueue.settingChanged(isEnabled: $0) }
            .store(in: &remoteQueueCancellables)
    }

    private func attachPlaybackReporter(player: PlayerFacadeImpl, backend: BackendAudioPlayer) {
        playbackReporter.attach(PlaybackReporter.Environment(
            isEnabled: { [weak self] in self?.settings.playbackReportEnabled ?? false },
            playback: { [weak player, weak backend] in
                guard let player, let backend, let item = player.currentItem,
                      item.kind == .song, !item.isLiveStream else { return nil }
                return PlaybackReporter.Playback(
                    songId: item.playableId,
                    entryId: item.entryId,
                    position: player.currentTime,
                    rate: backend.playbackRate,
                    isPlaying: player.isPlaying,
                    isLoading: backend.isLoadingTrack
                )
            },
            send: { [weak self] report in
                guard let self, !self.settings.offlineModeEnabled else { throw LibrarySyncerError.offline }
                let (key, songId) = ScopedID.split(report.songId)
                guard let syncer = self.librarySyncer(forAccount: key) else { throw BackendError.notAuthenticated }
                var report = report
                report.songId = songId
                try await syncer.reportPlayback(report)
            },
            beginBackgroundWork: { Self.beginBackgroundWork(named: "ReportPlayback") }
        ))
        Publishers.MergeMany(
            player.$isPlaying.map { _ in () }.eraseToAnyPublisher(),
            player.$currentItem.map { _ in () }.eraseToAnyPublisher(),
            player.$currentTime.map { _ in () }.eraseToAnyPublisher(),
            backend.$playbackRate.map { _ in () }.eraseToAnyPublisher(),
            backend.$isLoadingTrack.map { _ in () }.eraseToAnyPublisher(),
            settings.$playbackReportEnabled.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.playbackReporter.playbackChanged() }
        .store(in: &playbackReporterCancellables)
    }

    /// Keeps the app running for a moment after it loses the foreground. Call the result
    /// when done.
    private static func beginBackgroundWork(named name: String) -> () -> Void {
        var id = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: end)
        return end
    }

    /// When this installation first ran a version that asks for word timings.
    private static func wordTimingsSince() -> Date {
        let key = "lyrics.wordTimingsSince"
        if let stored = UserDefaults.standard.object(forKey: key) as? Date { return stored }
        let now = Date()
        UserDefaults.standard.set(now, forKey: key)
        return now
    }

    /// Parks the restored queue's track, so the app comes back where it left off without
    /// playing on its own. Nothing is loaded into the engine; play resolves a fresh stream
    /// URL, since those are minted per session and can't be restored from the stored queue.
    private func restoreParkedTrack(
        at position: TimeInterval? = nil,
        ifUntouchedSince mark: Int? = nil,
        fetchesLyrics: Bool = true
    ) async {
        guard let queue = queueHandler, let audio = audioOrchestrator, queue.currentItem != nil else { return }
        await audio.restoreSession(
            at: position ?? queue.playbackPosition,
            ifUntouchedSince: mark,
            fetchesLyrics: fetchesLyrics
        )
        player?.syncPublishedState()
    }

    /// Offline Mode stops the downloads. They are still wanted, so turning it off puts them
    /// back in the queue.
    private func applyOfflineModeToDownloads() async {
        let isOffline = settings.offlineModeEnabled
        await downloadManager?.setOffline(isOffline)
        guard !isOffline else { return }
        await playlistDownloads?.resumePending()
        NotificationCenter.default.post(name: .verodromeQueueCacheReevaluate, object: nil)
    }

    /// Drops the playing queue when the library behind it goes away. The stored queue is
    /// left alone: it belongs to the account being left, and `repointQueueStore` decides
    /// whether that account is coming back.
    private func clearActiveQueue() {
        audioOrchestrator?.clearQueue(forgetStored: false)
        player?.syncPublishedState()
    }

    /// Hands the queue store to another account, or to none. Queued writes are drained
    /// first, so a snapshot of the account being left cannot land in the next one's file.
    private func repointQueueStore(to key: String?, forgetCurrent: Bool) async {
        await queueHandler?.flushPendingWrites()
        if forgetCurrent { await queueStore?.clearQueue() }
        await queueStore?.setAccount(key)
        storedQueueKey = key
    }

    /// The file the queue belongs in: the active account's, or one of its own while the
    /// libraries are mixed, since the queue can then hold songs of all of them.
    private var queueKey: String? {
        guard let active = accountStore.activeAccountKey()?.storageKey else { return nil }
        return libraryScope.isMerged ? LibraryScope.mergedQueueKey : active
    }

    public func refreshLaunchPhase() {
        // Enter main immediately when logged in; catalog/track sync runs in the background.
        if accountStore.activeAccountKey() == nil {
            launchPhase = .login
        } else {
            launchPhase = .main
        }
    }

    /// Writes the scrub position and drains pending queue files. Call when leaving the
    /// foreground so a force-quit cannot take the last few seconds of progress with it.
    public func persistForBackground() async {
        player?.persistPlaybackPosition()
        await queueHandler?.flushPendingWrites()
        await remoteQueue.saveNow()
    }

    /// Best-effort teardown when the process is about to die. Stops audio and releases
    /// the session first so silence lands quickly; persistence is kicked but not awaited
    /// because `applicationWillTerminate` will not wait for structured concurrency.
    public func haltForTermination() {
        player?.haltPlayback()
        nowPlayingHandler.clear()
        audioSessionHandler.deactivate()
        queueCachePolicy?.stop()
        Task { await downloadManager?.cancelAll() }
        Task { await queueHandler?.flushPendingWrites() }
    }

    public func login(credentials: LoginCredentials) async throws {
        // On a connection of its own: a mistyped password or address must not touch the
        // account that is already working.
        let proxy = BackendProxy()
        let infoServer = try await proxy.login(credentials: credentials)
        let apiType = ApiType(proxy.apiType)
        // An API key belongs to one user, whatever was typed next to it. Filing the account
        // under that name keeps the library a password sign-in already built.
        let username = infoServer.username ?? credentials.username
        let info = AccountInfo(serverURL: credentials.serverURL.absoluteString, username: username)
        let storedCreds = AccountCredentials(
            serverURL: info.serverURL,
            username: username,
            passwordToken: credentials.password
        )
        try accountStore.saveCredentials(storedCreds, for: info)
        sessions.removeValue(forKey: info.key.storageKey)?.close()
        addSession(AccountSession(info: info, proxy: proxy))
        settings.updateAccountSettings(for: info.key) {
            $0.apiType = apiType
            $0.isLibrarySynced = false
            $0.tracksBackfillVersion = 0
        }
        if let storage {
            _ = try LibraryRepository(storage: storage).getOrCreateAccount(info: info, apiType: apiType)
        }
        let loadsBeforeQueue = await activate(info)
        rememberServerType(infoServer, for: info.key)
        launchPhase = .main
        NotificationCenter.default.post(name: .accountChanged, object: info)
        NotificationCenter.default.post(name: .backendAuthenticated, object: nil)
        _ = try? await ensureActiveLibrarySyncer()
        await restoreQueue(ifUntouchedSince: loadsBeforeQueue)
        librarySync.runBackground()
        Task { await remoteQueue.check() }
    }

    /// Makes `info` the account the app shows. The queue that was playing belongs to the
    /// account being left, unless the libraries are mixed; its stored copy stays for when the
    /// user comes back to it. Returns the player's load count for `restoreQueue`.
    private func activate(_ info: AccountInfo) async -> Int? {
        remoteQueue.accountWillChange()
        playbackReporter.accountWillChange()
        accountStore.setActiveAccount(info)
        libraryScope.refresh()
        observableSettings.reload(accountKey: info.key)
        settings.isLibrarySynced = observableSettings.account.isLibrarySynced ?? false
        settings.save()
        ShareActions.shared.reset()
        guard queueKey != storedQueueKey else { return nil }
        clearActiveQueue()
        let loads = audioOrchestrator?.loadCount
        await repointQueueStore(to: queueKey, forgetCurrent: false)
        return loads
    }

    /// Brings back the queue of the account just switched to, unless something was started
    /// while the sign-in was under way.
    private func restoreQueue(ifUntouchedSince loads: Int?) async {
        guard let loads, audioOrchestrator?.loadCount == loads else { return }
        await queueHandler?.loadFromDisk()
        await restoreParkedTrack()
    }

    /// Whether a background sync will crawl every song, not just the catalog and home lists.
    ///
    /// The song crawl runs once per account and backfill version, and only while the network
    /// is up. Home uses this so its progress bar stays hidden for the quicker pass.
    public func willBackfillAllSongs(of session: AccountSession) -> Bool {
        (settings.loadAccountSettings(for: session.key).tracksBackfillVersion ?? 0) < AppSettings.currentTracksBackfillVersion
            && networkMonitor.isConnected
    }

    /// Whether the background pass has to walk the whole catalog before Home.
    ///
    /// Once a library is stored and its track backfill has run, the catalog belongs to
    /// Sync Now: paging every album on each launch was most of the routine refresh.
    /// New albums still land through the newest list below.
    func needsCatalogSync(of session: AccountSession) -> Bool {
        let account = settings.loadAccountSettings(for: session.key)
        guard account.isLibrarySynced == true,
              (account.tracksBackfillVersion ?? 0) >= AppSettings.currentTracksBackfillVersion,
              let account = libraryAccount(of: session),
              let hasAlbums = try? repository()?.hasAlbums(account: account)
        else { return true }
        return !hasAlbums
    }

    /// Background refresh: catalog when `needsCatalogSync`, then Home lists, then the
    /// track backfill when it is still due. Does not block the UI.
    ///
    /// Everything is noted for the account of `session`, which can be left for another one
    /// while this runs.
    public func startBackgroundLibrarySync(of session: AccountSession) async throws {
        guard let storage else { throw BackendError.unsupported }
        guard let syncer = try await ensureLibrarySyncer(for: session) else { throw BackendError.notAuthenticated }

        // Push offline writes before a catalog pull can overwrite them.
        await session.mutationSyncer?.flush()

        let progress = progressHandler(for: session)

        if needsCatalogSync(of: session) {
            try await syncer.syncCatalog(progress: progress)
            try Task.checkCancellation()

            if let account = libraryAccount(of: session) {
                _ = try? DuplicateMaintenance.resolveAll(account: account, context: storage.mainContext)
            }
            noteLibrarySynced(of: session)
        }
        try Task.checkCancellation()

        // Populate Home section ranks (newest / recent / favorites) without blocking browse.
        // Three unsized calls, so the bar holds at the end of the catalog phase rather
        // than sitting under a stale stage name.
        progress(LibrarySyncProgress(message: "Updating home…", fraction: LibrarySyncPhase.catalog.end))
        _ = try? await syncer.syncNewestAlbums(limit: 40, tracks: .missing)
        _ = try? await syncer.syncRecentAlbums(limit: 40)
        try? await syncer.syncFavoriteAlbums()
        try Task.checkCancellation()
        if session === activeSession { popularPrefetch?.warmupLikelyArtists() }

        guard willBackfillAllSongs(of: session) else { return }

        // Yield so Home / player UI can breathe before the heavy track crawl.
        try await Task.sleep(nanoseconds: 500_000_000)

        do {
            try await syncer.syncAllSongs(progress: progress)
            try Task.checkCancellation()
            await resolveDuplicatesInBackground(of: session)
            noteSongsBackfilled(of: session)
        } catch {
            // Leave tracksBackfillVersion behind so the next cold launch / online period resumes.
            await EventLogger.shared.warning("sync", "Track backfill paused: \(error.localizedDescription)")
        }
    }

    /// Manual full sync (catalog + all tracks). Used by Library settings "Sync Now".
    public func performInitialSync(of session: AccountSession) async throws {
        guard storage != nil else { throw BackendError.unsupported }
        guard let syncer = try await ensureLibrarySyncer(for: session) else { throw BackendError.notAuthenticated }

        await session.mutationSyncer?.flush()
        try await syncer.syncInitial(progress: progressHandler(for: session))

        syncProgressMessage = "Resolving duplicates…"
        librarySync.updateProgress(LibrarySyncProgress(message: "Resolving duplicates…", fraction: 1))
        await resolveDuplicatesInBackground(of: session)

        noteSongsBackfilled(of: session)
        noteLibrarySynced(of: session)
    }

    private func progressHandler(for session: AccountSession) -> LibrarySyncProgressHandler {
        let accountKey = session.accountKey
        return { [weak self] update in
            Task { @MainActor in
                guard let self, self.librarySync.currentAccountKey == accountKey else { return }
                self.syncProgressMessage = update.message
                self.librarySync.updateProgress(update)
            }
        }
    }

    private func noteLibrarySynced(of session: AccountSession) {
        guard sessions[session.accountKey] === session else { return }
        settings.updateAccountSettings(for: session.key) { $0.isLibrarySynced = true }
        if session === activeSession {
            observableSettings.reload(accountKey: session.key)
            settings.isLibrarySynced = true
            settings.save()
        }
        NotificationCenter.default.post(name: .librarySynced, object: session.info)
    }

    private func noteSongsBackfilled(of session: AccountSession) {
        guard sessions[session.accountKey] === session else { return }
        settings.updateAccountSettings(for: session.key) {
            $0.tracksBackfillVersion = AppSettings.currentTracksBackfillVersion
        }
        if session === activeSession { observableSettings.reload(accountKey: session.key) }
    }

    /// Manually merge duplicate library entities for the active account.
    @discardableResult
    public func resolveDuplicates() throws -> Int {
        guard let storage, let account = try activeAccount() else { return 0 }
        return try DuplicateMaintenance.resolveAll(account: account, context: storage.mainContext)
    }

    /// Duplicate resolution scans the whole library, so the sync flows run it on the
    /// background actor with the account re-resolved in that context.
    private func resolveDuplicatesInBackground(of session: AccountSession) async {
        guard let storage else { return }
        let key = session.key
        _ = try? await storage.backgroundActor.perform { context in
            let repository = LibraryRepository(context: context)
            guard let account = try repository.fetchAccount(key: key) else { return 0 }
            return try DuplicateMaintenance.resolveAll(account: account, context: context)
        }
    }

    /// Signs the active account out and removes it from this device.
    public func logout() {
        remoteQueue.accountWillChange()
        playbackReporter.accountWillChange()
        ShareActions.shared.reset()
        let key = accountStore.activeAccountKey()
        if let key { forget(account: key.storageKey) }
        // The account is about to be removed, so its stored queue goes with it.
        clearActiveQueue()
        Task { await repointQueueStore(to: nil, forgetCurrent: true) }
        settings.isLibrarySynced = false
        settings.save()
        if let key, let stored = accountStore.allAccounts().first(where: { $0.info.key == key }) {
            accountStore.removeAccount(stored.info)
        } else {
            accountStore.setActiveAccount(nil)
        }
        libraryScope.refresh()
        launchPhase = .login
    }

    /// Ends the session of an account that is being removed, with everything it still had to
    /// send.
    private func forget(account key: String) {
        guard let session = sessions.removeValue(forKey: key) else { return }
        librarySync.stop(account: key)
        session.close()
        scrobbleSyncer?.forgetPlays(ofAccount: key)
        Task { await session.mutationOutbox.clear() }
    }

    private func observeCredentialFailures() {
        guard credentialsRejectedObserver == nil else { return }
        credentialsRejectedObserver = NotificationCenter.default.addObserver(
            forName: .credentialsRejected,
            object: nil,
            queue: .main
        ) { note in
            let proxyId = note.object as? UUID
            Task { @MainActor in
                let kit = VerodromeKit.shared
                let session = proxyId.map { id in kit.sessions.values.first { $0.proxy.id == id } } ?? kit.activeSession
                if let session { kit.recheckRejectedCredentials(of: session) }
            }
        }
    }

    /// Handles a server that says the stored credentials are wrong: tries them once more
    /// after a pause and signs out only if they are refused again. See `CredentialRecheck`
    /// for why the first refusal isn't enough.
    ///
    /// Errors that say nothing about the credentials are ignored.
    func recheckRejectedCredentials(
        of session: AccountSession,
        matching error: Error? = nil,
        attempt: (@MainActor () async throws -> Void)? = nil
    ) {
        if let error, !CredentialFailure.matches(error) { return }
        let key = session.accountKey
        session.credentialRecheck.start(for: session.key) { [weak self] in
            guard let self, self.sessions[key] === session else { return }
            if let attempt {
                try await attempt()
            } else {
                try await self.verifyStoredCredentials(of: session)
            }
        } finish: { [weak self] outcome in
            guard let self, self.sessions[key] === session else { return }
            switch outcome {
            case .accepted:
                Task { await EventLogger.shared.info("auth", "Server accepted the stored credentials on a second try; staying signed in.") }
            case .inconclusive:
                Task { await EventLogger.shared.warning("auth", "Could not re-check the stored credentials; staying signed in.") }
            case .rejected where session === self.activeSession:
                self.logoutForInvalidCredentials()
            case .rejected:
                // Not the account on screen: it stays in the list, and says so when the user
                // switches to it.
                session.isRejected = true
                Task { await EventLogger.shared.warning("auth", "Server rejected the credentials of another signed-in account.") }
            }
        }
    }

    /// Asks the server about the stored credentials. A session that still looks signed in is
    /// only pinged: a rejection from the native API's own login leaves it that way, and
    /// replacing a working session could lose it to a network blip.
    private func verifyStoredCredentials(of session: AccountSession) async throws {
        if session.isAuthenticated {
            try await CredentialFailure.ignoring { try await session.proxy.ping() }
        } else {
            _ = try await ensureLibrarySyncer(for: session)
        }
    }

    /// Drops the session of an account whose credentials the server has refused twice.
    private func logoutForInvalidCredentials() {
        guard accountStore.activeAccountKey() != nil else { return }
        guard !isLoggingOutForInvalidCredentials else { return }
        isLoggingOutForInvalidCredentials = true
        defer { isLoggingOutForInvalidCredentials = false }

        if let credentials = accountStore.credentials {
            accountStore.rememberLoginPrefill(
                serverURL: credentials.serverURL,
                username: credentials.username
            )
        }
        let usedApiKey = accountStore.credentials.map { LoginCredentials.isApiKey($0.passwordToken) } ?? false
        accountStore.rememberError(
            usedApiKey
                ? "The server rejected this account's API key. Please sign in again with a new key or your password."
                : "The server rejected this account's username or password. Please sign in again."
        )
        Task { await EventLogger.shared.warning("auth", "Server rejected stored credentials; signing out.") }
        accountStore.logout()
    }

    /// Switches the active account, signs in to its server if that hasn't happened yet, and
    /// updates library-synced state.
    public func switchToAccount(_ info: AccountInfo) async throws {
        guard let session = session(forAccount: info.key.storageKey) else { throw BackendError.notAuthenticated }
        session.isRejected = false
        let loads = await activate(info)
        // Its library is on this device already, so it is shown before the server answers.
        refreshLaunchPhase()
        NotificationCenter.default.post(name: .accountChanged, object: info)
        do {
            _ = try await ensureLibrarySyncer(for: session)
        } catch {
            if session === activeSession { await restoreQueue(ifUntouchedSince: loads) }
            throw error
        }
        guard session === activeSession else { return }
        await restoreQueue(ifUntouchedSince: loads)
        await session.mutationSyncer?.flush()
        NotificationCenter.default.post(name: .backendAuthenticated, object: nil)
        // Refresh catalog + resume backfill for the newly active account.
        librarySync.runBackground()
        Task { await remoteQueue.check() }
    }

    /// Removes a stored account. If it was active, falls back to another account or login.
    public func removeAccount(_ info: AccountInfo) async {
        let key = info.key.storageKey
        let wasActive = accountStore.activeAccountKey() == info.key
        let next = accountStore.allAccounts().first { $0.info.key != info.key }
        forget(account: key)
        if wasActive {
            remoteQueue.accountWillChange()
            playbackReporter.accountWillChange()
        }
        if libraryScope.isMerged, next != nil {
            // The queue is everyone's; only this account's songs leave it.
            if player?.currentItem.map({ ScopedID.accountKey(of: $0.playableId) == key }) == true {
                clearActiveQueue()
                queueHandler?.persistAll()
            } else {
                queueHandler?.removeAll { ScopedID.accountKey(of: $0.playableId) == key }
            }
        } else if wasActive {
            // The removed account keeps no queue; `switchToAccount` below points the
            // store at whichever account takes over.
            clearActiveQueue()
            await repointQueueStore(to: nil, forgetCurrent: true)
        }
        accountStore.removeAccount(info)
        guard wasActive else {
            await applyLibraryScope()
            return
        }
        ShareActions.shared.reset()
        if let next {
            accountStore.setActiveAccount(next.info)
            libraryScope.refresh()
            // Down to one account, the shared queue becomes that account's own.
            if let storedQueueKey, storedQueueKey != queueKey { await moveQueueToCurrentScope() }
            try? await switchToAccount(next.info)
        } else {
            settings.isLibrarySynced = false
            settings.save()
            libraryScope.refresh()
            launchPhase = .login
        }
        NotificationCenter.default.post(name: .accountChanged, object: nil)
    }

    // MARK: - Sessions

    /// The session of a signed-in account, by `AccountInfo.Key.storageKey`. Nil when there is
    /// no such account on this device (any more).
    public func session(forAccount key: String) -> AccountSession? {
        if let session = sessions[key] { return session }
        guard let stored = accountStore.allAccounts().first(where: { $0.info.key.storageKey == key }) else { return nil }
        let session = AccountSession(info: stored.info)
        addSession(session)
        return session
    }

    /// What an account's server speaks. Without a key it is the active account's.
    public func apiType(ofAccount key: String?) -> ApiType {
        guard let session = key.map({ session(forAccount: $0) }) ?? activeSession else { return .notDetected }
        let stored = settings.loadAccountSettings(for: session.key).apiType
        return stored == .notDetected ? ApiType(session.proxy.apiType) : stored
    }

    public var activeSession: AccountSession? {
        accountStore.activeAccountKey().flatMap { session(forAccount: $0.storageKey) }
    }

    /// Every account whose library is on screen, the active one first.
    public var visibleSessions: [AccountSession] {
        libraryScope.accountKeys.compactMap(session(forAccount:))
    }

    public var activeLibrarySyncer: (any LibrarySyncer)? { activeSession?.librarySyncer }
    public var activeLibraryIngester: (any LibraryIngesting)? { activeSession?.libraryIngester }

    /// The syncer of the account an object belongs to, if it is signed in. Without a key it
    /// is the active account's.
    public func librarySyncer(forAccount key: String?) -> (any LibrarySyncer)? {
        guard let key else { return activeLibrarySyncer }
        return session(forAccount: key)?.librarySyncer
    }

    private func addSession(_ session: AccountSession) {
        session.mutationSyncer = LibraryMutationSyncer(
            outbox: session.mutationOutbox,
            monitor: networkMonitor,
            isOfflineMode: { [weak self] in self?.settings.offlineModeEnabled ?? false },
            syncerProvider: { [weak session] in session?.librarySyncer },
            repositoryProvider: { [weak self] in self?.repository() },
            accountProvider: { [weak self, weak session] in session.flatMap { self?.libraryAccount(of: $0) } },
            onScrobbleFlush: { [weak self] in await self?.scrobbleSyncer?.flush() }
        )
        sessions[session.accountKey] = session
    }

    /// The other accounts of a mixed library are needed as soon as one of their songs plays.
    private func signInOtherVisibleAccounts() {
        for session in visibleSessions where session !== activeSession && !session.isRejected {
            Task { _ = try? await ensureLibrarySyncer(for: session) }
        }
    }

    /// Shows the libraries of all accounts together, or only the active account's.
    public func setMergesAccounts(_ merges: Bool) async {
        guard settings.mergesAccounts != merges else { return }
        settings.mergesAccounts = merges
        settings.save()
        await applyLibraryScope()
    }

    /// Follows a change of which accounts are on screen, made in Settings or by an account
    /// coming or going.
    public func applyLibraryScope() async {
        libraryScope.refresh()
        if queueKey != storedQueueKey { await moveQueueToCurrentScope() }
        NotificationCenter.default.post(name: .accountChanged, object: nil)
        signInOtherVisibleAccounts()
        librarySync.runBackground()
    }

    /// Mixing the libraries, or no longer doing so, keeps what is playing. Going back to
    /// separate libraries, only the active account's songs can stay.
    private func moveQueueToCurrentScope() async {
        await repointQueueStore(to: queueKey, forgetCurrent: false)
        if !libraryScope.isMerged, let active = accountStore.activeAccountKey()?.storageKey {
            let playing = player?.currentItem.map { ScopedID.accountKey(of: $0.playableId) }
            if let playing, playing != active {
                clearActiveQueue()
                await queueHandler?.loadFromDisk()
                await restoreParkedTrack()
                return
            }
            queueHandler?.removeAll { ScopedID.accountKey(of: $0.playableId) != active }
        }
        queueHandler?.persistAll()
    }

    /// A backend that is signed in to the server of `key`, for stream and cover addresses.
    /// Waits while the sign-in is under way: on a cold launch the library is on screen, and a
    /// song can be tapped, before the server has answered.
    func signedInBackend(forAccount key: String?, timeout: Duration) async -> (any BackendApi)? {
        guard let session = key.map({ session(forAccount: $0) }) ?? activeSession else { return nil }
        if session.isAuthenticated { return session.proxy }
        guard !settings.offlineModeEnabled else { return nil }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if session.isAuthenticated { return session.proxy }
            // Once in a while, or every cover on screen would send the password again.
            if session.signIn == nil, !session.isRejected, isInitialized, networkMonitor.isConnected,
               session.lastSignIn.map({ $0.duration(to: .now) > .seconds(30) }) ?? true {
                Task { _ = try? await ensureLibrarySyncer(for: session) }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return session.isAuthenticated ? session.proxy : nil
    }

    /// Ensures backend auth + library syncer exist for the active account (e.g. after cold launch).
    @discardableResult
    public func ensureActiveLibrarySyncer() async throws -> (any LibrarySyncer)? {
        guard let session = activeSession else { return nil }
        return try await ensureLibrarySyncer(for: session)
    }

    /// The same for the account an object belongs to. Without a key it is the active one.
    @discardableResult
    public func ensureLibrarySyncer(forAccount key: String?) async throws -> (any LibrarySyncer)? {
        guard let key else { return try await ensureActiveLibrarySyncer() }
        guard let session = session(forAccount: key) else { return nil }
        return try await ensureLibrarySyncer(for: session)
    }

    private func ensureLibrarySyncer(for session: AccountSession) async throws -> (any LibrarySyncer)? {
        if let signIn = session.signIn { return try await signIn.value }
        let task = Task { @MainActor in
            defer { session.signIn = nil }
            return try await self.signIn(session)
        }
        session.signIn = task
        return try await task.value
    }

    private func signIn(_ session: AccountSession) async throws -> (any LibrarySyncer)? {
        let proxy = session.proxy
        if let syncer = session.librarySyncer, proxy.isAuthenticated {
            await refreshServerTypeIfNeeded(of: session)
            // Re-check the ID migration gate even when a syncer already exists: a user
            // can upgrade Navidrome while the app sits in the foreground, and the
            // syncer that was minted at launch would otherwise never learn about it.
            // Same-epoch fast path is one settings read, so this is effectively free.
            await runCanonicalIdMigrationIfNeeded(session: session, syncer: syncer)
            return syncer
        }
        guard let storage else { return nil }
        guard let credentials = accountStore.loadCredentials(for: session.key) else { return nil }
        var didAuthenticate = false
        if !proxy.isAuthenticated {
            guard let login = LoginCredentials(
                serverURLString: credentials.serverURL,
                username: credentials.username,
                password: credentials.passwordToken,
                preferredApiType: settings.loadAccountSettings(for: session.key).apiType.backendApiType
            ) else {
                throw BackendError.invalidURL
            }
            session.lastSignIn = .now
            do {
                rememberServerType(try await proxy.login(credentials: login), for: session.key)
                didAuthenticate = true
            } catch {
                recheckRejectedCredentials(of: session, matching: error)
                throw error
            }
        } else {
            await refreshServerTypeIfNeeded(of: session)
        }
        // Signed out, or signed in anew, while the server was answering.
        guard sessions[session.accountKey] === session else { throw CancellationError() }
        session.isRejected = false
        // The ingester runs on its own ModelActor so sync writes never touch the main
        // thread; the account row is resolved lazily inside that actor's context.
        let ingester = SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: session.info,
            apiType: ApiType(proxy.apiType),
            // Batch sizes for whatever just hit the database ("Songs: 17"). Deliberately
            // not forwarded to the coordinator: one lands per album during the track
            // crawl, so it would overwrite the syncer's album counter with a number that
            // jumps around and tracks nothing the user can follow.
            onProgress: { [weak self] message in
                Task { @MainActor in
                    self?.syncProgressMessage = message
                }
            }
        )
        let syncer = proxy.createLibrarySyncer(ingestor: ingester)
        session.librarySyncer = syncer
        session.libraryIngester = ingester
        if didAuthenticate {
            NotificationCenter.default.post(name: .backendAuthenticated, object: nil)
        }
        // Canonical-ID migration runs strictly before any sync / queue-load consumer
        // reads from the library. Placed here rather than at the top of the function so
        // the syncer is already available to drive the probe's `getSong` calls, but
        // before the outbox is flushed (which reads local IDs) and before this function
        // returns the syncer to its caller.
        await runCanonicalIdMigrationIfNeeded(session: session, syncer: syncer)
        // Syncer just became available — push anything queued while offline.
        await session.mutationSyncer?.flush()
        return syncer
    }

    /// Show the blocking overlay and wait a beat so SwiftUI can commit it before this
    /// actor starts the SwiftData rewrite (which would otherwise freeze a still-hidden overlay).
    public func presentCanonicalIdMigrationOverlay(_ message: String = "Updating library IDs…") async {
        overlayRetainCount += 1
        idMigrationStatusText = message
        let firstShow = !isRemappingCanonicalIds
        isRemappingCanonicalIds = true
        // Yield a frame only when the overlay actually appears, so SwiftUI can paint
        // it before SwiftData blocks the main actor. Repeat presents must not sleep
        // or overlapping callers stack 50ms delays into a multi-second flash.
        if firstShow {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    public func dismissCanonicalIdMigrationOverlay() {
        overlayRetainCount = max(0, overlayRetainCount - 1)
        if overlayRetainCount == 0 {
            isRemappingCanonicalIds = false
        }
    }

    /// Runs the Navidrome canonical-ID gate and, if a remap happened, reloads the
    /// in-memory play queue so restored/queued tracks use the new IDs. The on-disk
    /// queue JSON is rewritten by the migrator; `PlayQueueHandler` is loaded earlier
    /// during `initialize` and would otherwise keep streaming the old IDs.
    private func runCanonicalIdMigrationIfNeeded(session: AccountSession, syncer: any LibrarySyncer) async {
        let outcome = await NavidromeIdMigrationHook.runIfNeeded(kit: self, session: session, syncer: syncer)
        switch outcome {
        case .migratedForward, .migratedBackward, .resumed:
            await queueHandler?.loadFromDisk()
        default:
            break
        }
    }

    public func getMeta(for info: AccountInfo) -> MetaManager {
        MetaManagerRegistry.shared.manager(for: info)
    }

    public func activeAccount() throws -> Account? {
        guard let storage, let key = accountStore.activeAccountKey() else { return nil }
        return try LibraryRepository(storage: storage).fetchAccount(key: key)
    }

    public func libraryAccount(of session: AccountSession) -> Account? {
        try? repository()?.fetchAccount(key: session.key)
    }

    /// The library's song behind an id from the queue, a download or a cache.
    public func song(playableId: String) -> Song? {
        try? repository()?.song(
            playableId: playableId,
            accountKey: accountStore.activeAccountKey()?.storageKey
        )
    }

    /// Asks the server a song comes from for its lyrics. Nil while that isn't signed in.
    func lyricsRequest(forPlayableId playableId: String) -> (() async throws -> String?)? {
        let (key, remoteId) = ScopedID.split(playableId)
        guard ScopedID.episodeId(of: remoteId) == nil,
              let provider = librarySyncer(forAccount: key) as? (any LyricsProviding) else { return nil }
        return { try await provider.fetchLyrics(playableId: remoteId) }
    }

    public func repository() -> LibraryRepository? {
        guard let storage else { return nil }
        return LibraryRepository(storage: storage)
    }

    /// Persists the handshake/ping product name (and version) so Home can title itself
    /// after relaunch and the canonical-ID gate can decide whether to probe without
    /// re-pinging on every call. Writes the `SettingsStore` row directly — relying on
    /// `observableSettings.updateAccount` is a no-op until that object has been bound
    /// to the active account, which is too late for cold launch.
    private func rememberServerType(_ info: ServerInfo, for key: AccountInfo.Key) {
        settings.updateAccountSettings(for: key) {
            $0.serverTypeName = info.name
            $0.serverVersion = info.version
        }
        guard accountStore.activeAccountKey() == key else { return }
        observableSettings.reload(accountKey: key)
        accountStore.rememberServerTypeName(info.name)
    }

    private func refreshServerTypeIfNeeded(of session: AccountSession) async {
        guard session.isAuthenticated else { return }
        let stored = settings.loadAccountSettings(for: session.key)
        guard stored.serverTypeName?.isEmpty != false || stored.serverVersion == nil,
              let info = try? await session.proxy.serverInfo() else { return }
        rememberServerType(info, for: session.key)
    }
}
