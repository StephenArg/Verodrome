import BackgroundTasks
import Foundation

@MainActor
public final class BackgroundLibrarySyncer {
    public static let taskIdentifier = BackgroundFetchSyncer.taskIdentifier

    private let sessionsProvider: () -> [AccountSession]
    private let autoDownloadProvider: () -> AutoDownloadSyncer?
    private let autoCacheNewestProvider: (AccountInfo.Key) -> Bool
    private let playlistDownloadsProvider: @MainActor () -> PlaylistDownloadCoordinator?
    private let newestLimit: Int

    public init(
        sessionsProvider: @escaping () -> [AccountSession] = { [] },
        autoDownloadProvider: @escaping () -> AutoDownloadSyncer? = { nil },
        autoCacheNewestProvider: @escaping (AccountInfo.Key) -> Bool = { _ in false },
        playlistDownloadsProvider: @escaping @MainActor () -> PlaylistDownloadCoordinator? = { nil },
        newestLimit: Int = 40
    ) {
        self.sessionsProvider = sessionsProvider
        self.autoDownloadProvider = autoDownloadProvider
        self.autoCacheNewestProvider = autoCacheNewestProvider
        self.playlistDownloadsProvider = playlistDownloadsProvider
        self.newestLimit = newestLimit
    }

    public func syncNewest() async {
        var songIds: [String] = []
        for session in sessionsProvider() {
            guard !Task.isCancelled else { return }
            guard let syncer = try? await VerodromeKit.shared.ensureLibrarySyncer(forAccount: session.accountKey)
            else { continue }
            songIds += await syncNewest(of: session, syncer: syncer)
        }

        // The playlist catalogs carry no track ids, so downloaded playlists need their own
        // detail pull before anything added upstream can be queued.
        await playlistDownloadsProvider()?.refreshAndReconcile()

        guard !songIds.isEmpty else { return }
        await autoDownloadProvider()?.download(playableIds: songIds, kind: .song)
    }

    /// Returns the songs to download on their own, as `Song.playableId`.
    private func syncNewest(of session: AccountSession, syncer: any LibrarySyncer) async -> [String] {
        // Accounts of one server have the same songs, of which one copy is enough.
        let downloadsNewest = autoCacheNewestProvider(session.key)
            && LibraryScope.current.includes("\(session.accountKey)::")
        // Auto-download needs every newest album's song ids; without it, only albums
        // with nothing stored are worth a track request.
        let tracks: NewestAlbumTracks = downloadsNewest ? .all : .missing
        let songIds = (try? await syncer.syncNewestAlbums(limit: newestLimit, tracks: tracks)) ?? []

        if let account = VerodromeKit.shared.libraryAccount(of: session),
           let storage = VerodromeKit.shared.storage {
            do {
                let remotePlaylistIds = try await syncer.syncPlaylistCatalog()
                _ = try LibraryPruner.prunePlaylists(
                    account: account,
                    keepingRemoteIds: Set(remotePlaylistIds),
                    context: storage.mainContext
                )
            } catch {
                await EventLogger.shared.warning("sync", "Playlist reconcile failed: \(error.localizedDescription)")
            }
        }

        guard downloadsNewest else { return [] }
        return songIds.map { ScopedID.make($0, account: session.accountKey) }
    }

    public static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            scheduleNext()
            let work = Task { @MainActor in
                await BackgroundFetchSyncer.shared?.run()
            }
            refresh.expirationHandler = { work.cancel() }
            Task {
                _ = await work.result
                refresh.setTaskCompleted(success: true)
            }
        }
    }

    public static func scheduleNext() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
