import Foundation
import Combine

/// Runs the library syncs, one account at a time.
@MainActor
public final class LibrarySyncCoordinator: ObservableObject {
    public static let shared = LibrarySyncCoordinator()

    @Published public private(set) var isSyncing = false
    /// True when this sync crawls every song. Catalog refreshes and the home-list
    /// update leave this false, so Home can ignore those quicker passes.
    @Published public private(set) var isFullSync = false
    /// The step a sync is on, manual or background. Library settings always shows it.
    /// Home shows it only for a full song sync, and only while that toggle is on.
    @Published public private(set) var syncProgressText = ""
    /// Overall completion, 0...1. Nil until the first step that can size itself.
    @Published public private(set) var syncFraction: Double?
    @Published public private(set) var lastError: String?

    /// The account being synced, by `AccountInfo.Key.storageKey`.
    public var currentAccountKey: String? { current?.session.accountKey }

    private var current: (session: AccountSession, task: Task<Void, Error>)?
    /// Accounts whose background pass is still to come.
    private var waiting: [AccountSession] = []
    /// Accounts this run has been through, so asking again meanwhile doesn't repeat them.
    private var finished: [AccountSession] = []
    private var isCancelled = false

    public init() {}

    /// Manual / blocking full sync (catalog + all tracks) of every account on screen. Used by
    /// Library settings.
    public func syncLibrary() async throws {
        guard !isSyncing else { return }
        begin()
        isFullSync = true
        var failure: Error?
        for session in VerodromeKit.shared.visibleSessions {
            guard !isCancelled, VerodromeKit.shared.visibleSessions.contains(where: { $0 === session }) else { continue }
            do {
                try await run(session) { try await VerodromeKit.shared.performInitialSync(of: session) }
            } catch {
                failure = failure ?? error
            }
        }
        isFullSync = false
        if let failure {
            lastError = failure is CancellationError ? nil : failure.localizedDescription
            syncProgressText = lastError ?? "Cancelled"
        } else {
            syncProgressText = "Done"
            syncFraction = 1
        }
        // Another account may have been switched to meanwhile.
        waiting.removeAll { session in finished.contains { $0 === session } }
        if waiting.isEmpty {
            isSyncing = false
        } else {
            Task { await runWaiting() }
        }
        if let failure { throw failure }
    }

    /// Non-blocking background refresh: catalog only when needed, Home lists, and the track
    /// backfill when it is still due. Safe to call repeatedly.
    /// Home shows progress only when this pass will crawl every song.
    ///
    /// Goes through the accounts on screen. The sync of an account that no longer is one of
    /// them stops where it is.
    public func runBackground() {
        let wanted = VerodromeKit.shared.visibleSessions.filter { !$0.isRejected }
        if let current, !wanted.contains(where: { $0 === current.session }) { current.task.cancel() }
        waiting = wanted.filter { session in
            session !== current?.session && !(isSyncing && finished.contains { $0 === session })
        }
        guard !isSyncing else { return }
        // Claim the flag here, not inside the task: a second call before the task first
        // runs would otherwise pass the guard too and start a second sync.
        begin()
        isFullSync = waiting.first.map(VerodromeKit.shared.willBackfillAllSongs(of:)) ?? false
        Task {
            // Ingest runs on its own background ModelActor now; this pause just keeps
            // its disk and SQLite traffic away from first paint and artwork loads.
            try? await Task.sleep(nanoseconds: 750_000_000)
            await runWaiting()
        }
    }

    private func runWaiting() async {
        while !waiting.isEmpty {
            let session = waiting.removeFirst()
            isFullSync = VerodromeKit.shared.willBackfillAllSongs(of: session)
            syncFraction = nil
            do {
                try await run(session) { try await VerodromeKit.shared.startBackgroundLibrarySync(of: session) }
            } catch is CancellationError {
                // Its account left the screen; the next time it is shown picks this up again.
            } catch {
                lastError = error.localizedDescription
                await EventLogger.shared.warning("sync", "Background sync failed: \(error.localizedDescription)")
            }
        }
        isFullSync = false
        isSyncing = false
    }

    private func run(_ session: AccountSession, _ pass: @escaping @MainActor () async throws -> Void) async throws {
        let task = Task { @MainActor in try await pass() }
        current = (session, task)
        defer {
            current = nil
            finished.append(session)
        }
        do {
            try await task.value
        } catch {
            // A request that was cut short reports its own kind of error.
            throw task.isCancelled ? CancellationError() : error
        }
    }

    private func begin() {
        isSyncing = true
        finished = []
        isCancelled = false
        lastError = nil
        syncProgressText = "Starting…"
        syncFraction = nil
    }

    /// Stops the sync under way and those still to come.
    public func cancelSync() {
        waiting = []
        isCancelled = true
        current?.task.cancel()
        syncProgressText = "Cancelled"
    }

    /// Stops syncing an account that is being removed.
    func stop(account key: String) {
        waiting.removeAll { $0.accountKey == key }
        if let current, current.session.accountKey == key { current.task.cancel() }
    }

    public func updateProgress(_ progress: LibrarySyncProgress) {
        syncProgressText = progress.message
        // Steps that can't size themselves leave the bar where it is. Clearing it would
        // drop back to indeterminate every time a skipped phase or an ingest count
        // lands between two measured steps.
        if let fraction = progress.fraction {
            syncFraction = fraction
        }
    }
}
