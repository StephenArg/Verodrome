import Combine
import Foundation

/// Replays queued library mutations once the network (and offline mode) allow it.
@MainActor
public final class LibraryMutationSyncer {
    private let outbox: LibraryMutationOutbox
    private let syncerProvider: @MainActor () -> (any LibrarySyncer)?
    private let repositoryProvider: @MainActor () -> LibraryRepository?
    private let accountProvider: @MainActor () -> Account?
    private let monitor: NetworkMonitor
    private let isOfflineMode: @MainActor () -> Bool
    private let onScrobbleFlush: (@MainActor () async -> Void)?

    private var cancellables: Set<AnyCancellable> = []
    private var offlineModeObserver: NSObjectProtocol?
    private var isFlushing = false
    private var wasOnline: Bool?
    /// Waits between tries while the server can't be reached. Doubles up to `longestRetryDelay`.
    private let retryDelay: Duration
    private static let longestRetryDelay: Duration = .seconds(10 * 60)
    private var failedTries = 0
    private var retryTask: Task<Void, Never>?

    public init(
        outbox: LibraryMutationOutbox,
        monitor: NetworkMonitor = .shared,
        retryDelay: Duration = .seconds(30),
        isOfflineMode: @escaping @MainActor () -> Bool,
        syncerProvider: @escaping @MainActor () -> (any LibrarySyncer)?,
        repositoryProvider: @escaping @MainActor () -> LibraryRepository?,
        accountProvider: @escaping @MainActor () -> Account?,
        onScrobbleFlush: (@MainActor () async -> Void)? = nil
    ) {
        self.outbox = outbox
        self.monitor = monitor
        self.retryDelay = retryDelay
        self.isOfflineMode = isOfflineMode
        self.syncerProvider = syncerProvider
        self.repositoryProvider = repositoryProvider
        self.accountProvider = accountProvider
        self.onScrobbleFlush = onScrobbleFlush

        monitor.$isConnected
            .sink { [weak self] connected in
                Task { @MainActor in
                    guard let self else { return }
                    let online = connected && !self.isOfflineMode()
                    let was = self.wasOnline
                    self.wasOnline = online
                    // Flush on the transition back online, not on every path tick.
                    if online, was == false {
                        await self.flush()
                    }
                }
            }
            .store(in: &cancellables)

        offlineModeObserver = NotificationCenter.default.addObserver(
            forName: .offlineModeChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let online = self.monitor.isConnected && !self.isOfflineMode()
                let was = self.wasOnline
                self.wasOnline = online
                if online, was == false {
                    await self.flush()
                }
            }
        }
    }

    deinit {
        retryTask?.cancel()
        if let offlineModeObserver {
            NotificationCenter.default.removeObserver(offlineModeObserver)
        }
    }

    /// Whether the outbox may talk to the server right now.
    public var canFlush: Bool {
        monitor.isConnected && !isOfflineMode() && syncerProvider() != nil
    }

    /// Applies every pending mutation that the server will accept. Stops when the server
    /// can't be reached, so the remainder stay queued, and tries again after a while.
    public func flush() async {
        guard !isFlushing else { return }
        guard canFlush else { return }
        isFlushing = true
        defer { isFlushing = false }

        await onScrobbleFlush?()

        // Looked up each time around: an account switch swaps both.
        while canFlush, let syncer = syncerProvider() {
            guard let head = await outbox.all().first else {
                failedTries = 0
                return
            }

            do {
                let settled = try await apply(head, syncer: syncer)
                await outbox.settleFirst(settled)
            } catch {
                let underlying = PlaylistBatchWriteError.unwrap(error).underlying
                if Self.isRetriableNetworkError(underlying) {
                    await EventLogger.shared.warning(
                        "library",
                        "Paused mutation outbox flush: \(underlying.localizedDescription)"
                    )
                    failedTries += 1
                    retryLater()
                    return
                }
                noteRejectedPlaylist(for: head, error: underlying)
                await outbox.settleFirst(head)
                await EventLogger.shared.warning(
                    "library",
                    "Dropped failed library mutation: \(error.localizedDescription)"
                )
            }
        }
    }

    /// Flushes again in a while. The phone being online doesn't mean the server can be
    /// reached, and nothing announces it when it can.
    public func retryLater() {
        guard retryTask == nil else { return }
        let delay = min(retryDelay * (1 << min(max(failedTries - 1, 0), 10)), max(retryDelay, Self.longestRetryDelay))
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            await self.flush()
        }
    }

    /// Returns the mutation as it now stands in the outbox, for taking it off.
    private func apply(
        _ mutation: PendingLibraryMutation,
        syncer: any LibrarySyncer
    ) async throws -> PendingLibraryMutation {
        switch mutation {
        case .setFavorite(let entityId, let type, let isFavorite):
            try await syncer.setFavorite(entityId: entityId, type: type, isFavorite: isFavorite)
        case .setRating(let entityId, let type, let rating):
            try await syncer.setRating(entityId: entityId, type: type, rating: rating)
        case .createPlaylist(let localId, let name):
            let serverId = try await syncer.createPlaylist(name: name)
            await adoptServerPlaylistId(localId: localId, serverId: serverId)
            return .createPlaylist(localId: serverId, name: name)
        case .renamePlaylist(let playlistId, let name):
            try await syncer.renamePlaylist(id: playlistId, name: name)
        case .addToPlaylist(let playlistId, let songIds):
            // Only what isn't there yet, which is also what the copy here took in. An earlier
            // try can have got through, or partway, without the answer making it back.
            try await syncer.syncPlaylistDown(id: playlistId)
            let present = Set(try songs(inPlaylist: playlistId).map(\.remoteId))
            let missing = songIds.filter { !present.contains($0) }
            guard !missing.isEmpty else { break }
            try await syncer.addToPlaylist(playlistId: playlistId, songIds: missing)
            try? await syncer.syncPlaylistDown(id: playlistId)
        case .removeFromPlaylist(let playlistId, let songIds):
            try await removeSongs(songIds, from: playlistId, syncer: syncer)
        case .reorderPlaylist(let playlistId, let songIds):
            try await syncer.reorderPlaylist(playlistId: playlistId, songIds: songIds)
            try? await syncer.syncPlaylistDown(id: playlistId)
        }
        return mutation
    }

    private func removeSongs(
        _ songIds: [String],
        from playlistId: String,
        syncer: any LibrarySyncer
    ) async throws {
        // Refresh so entry indices match the server before addressing by position. The copy
        // here already lacks these songs, so without it there would seem nothing to remove.
        try await syncer.syncPlaylistDown(id: playlistId)
        let ordered = try songs(inPlaylist: playlistId)
        let wanted = Set(songIds)
        let indices = ordered.indices.filter { wanted.contains(ordered[$0].remoteId) }
        guard !indices.isEmpty else { return }
        try await syncer.removeFromPlaylist(playlistId: playlistId, entryIndices: indices)
        try? await syncer.syncPlaylistDown(id: playlistId)
    }

    private func songs(inPlaylist playlistId: String) throws -> [Song] {
        guard let repository = repositoryProvider(),
              let account = accountProvider(),
              let playlist = try repository.fetchPlaylist(
                compoundRemoteId: Playlist.makeCompoundRemoteId(account: account, remoteId: playlistId)
              )
        else { return [] }
        return try repository.orderedSongs(of: playlist)
    }

    private func adoptServerPlaylistId(localId: String, serverId: String) async {
        if localId != serverId,
           let repository = repositoryProvider(),
           let account = accountProvider(),
           let playlist = try? repository.fetchPlaylist(
            compoundRemoteId: Playlist.makeCompoundRemoteId(account: account, remoteId: localId)
           ) {
            playlist.remoteId = serverId
            playlist.compoundRemoteId = Playlist.makeCompoundRemoteId(account: account, remoteId: serverId)
            try? repository.save()
        }
        await outbox.remapPlaylistId(from: localId, to: serverId)
    }

    private func noteRejectedPlaylist(for mutation: PendingLibraryMutation, error: Error) {
        guard let playlistId = mutation.playlistId,
              let repository = repositoryProvider(),
              let account = accountProvider(),
              let playlist = try? repository.fetchPlaylist(
                compoundRemoteId: Playlist.makeCompoundRemoteId(account: account, remoteId: playlistId)
              )
        else { return }
        _ = LibraryActions.shared.notePlaylistEditRejected(playlist, error: error)
    }

    /// Answers a proxy or a tunnel in front of the server gives while the server is down, or
    /// that ask to come back later.
    nonisolated private static let unavailableStatuses: Set<Int> = [408, 429, 502, 503, 504, 520, 521, 522, 523, 524, 530]

    /// Subsonic's wrong password and API key, and Ampache's expired session. A password that
    /// really is dead signs the account out, which clears the queue.
    nonisolated private static let signedOutCodes: Set<Int> = [40, CredentialFailure.invalidApiKeyCode, 4701]

    /// Whether an edit failed for a reason that has nothing to do with the edit: the server
    /// couldn't be reached, or the session wasn't signed in. Such an edit is kept and sent
    /// again. Anything else is the server's answer to it.
    nonisolated public static func isRetriableNetworkError(_ error: Error) -> Bool {
        if let partial = error as? PlaylistBatchWriteError {
            return isRetriableNetworkError(partial.underlying)
        }
        if error is URLError { return true }
        if let syncerError = error as? LibrarySyncerError, case .offline = syncerError { return true }
        if let backend = error as? BackendError, case .network = backend { return true }
        if let api = error as? BackendApiError {
            switch api {
            case .unreachable, .notAuthenticated:
                return true
            case .http(let status, _):
                return status == 401 || unavailableStatuses.contains(status)
            default:
                return false
            }
        }
        if let xml = error as? XmlParseError, case .serverError(let code?, _) = xml {
            return signedOutCodes.contains(code)
        }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain
    }
}
