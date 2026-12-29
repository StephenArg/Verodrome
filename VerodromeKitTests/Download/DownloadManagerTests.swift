import XCTest
@testable import VerodromeKit

@MainActor
final class DownloadManagerTests: XCTestCase {
    /// Holds `downloadURL` open so a transfer can be inspected mid-flight, and fails
    /// instead of reaching the network once released.
    final class HeldURLProvider: StreamURLProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var _started: [String] = []
        private var _isReleased = false

        var started: [String] { lock.withLock { _started } }
        func release() { lock.withLock { _isReleased = true } }
        private var isReleased: Bool { lock.withLock { _isReleased } }

        func downloadURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            lock.withLock { _started.append(id) }
            while !isReleased {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            throw BackendError.invalidURL
        }

        func streamURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            throw BackendError.invalidURL
        }

        func artworkURL(forArtId artId: String, kind: ArtworkKind, size: Int?) async throws -> URL {
            throw BackendError.invalidURL
        }
    }

    /// Nothing is ever on disk, so every enqueue starts a transfer.
    final class EmptyCache: PlayableFileCaching, @unchecked Sendable {
        func fileURL(forPlayableId id: String, kind: PlayableRef.Kind) -> URL? { nil }
        func storePlayable(id: String, kind: PlayableRef.Kind, from temporaryURL: URL, reason: CacheReason) throws -> URL {
            URL(fileURLWithPath: "/tmp/\(id)")
        }
        func deletePlayable(id: String, kind: PlayableRef.Kind) throws {}
        func totalPlayableCacheSize() -> Int64 { 0 }
        func touchPlayable(id: String, kind: PlayableRef.Kind, reason: CacheReason?) {}
        func cacheReason(forPlayableId id: String, kind: PlayableRef.Kind) -> CacheReason { .none }
        func isUserPinned(id: String, kind: PlayableRef.Kind) -> Bool { false }
        func cachedPlayableIds(reason: CacheReason?) -> [(id: String, kind: PlayableRef.Kind, touched: Date, generation: Int)] { [] }
        func setQueueGeneration(id: String, kind: PlayableRef.Kind, generation: Int) {}
    }

    override func setUp() async throws {
        try await super.setUp()
        DownloadCenter.shared.clearAllActive()
        DownloadCenter.shared.clearCompleted()
        DownloadCenter.shared.clearFailed()
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2,
        condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for \(description)")
    }

    /// A prefetch is a cache the policy manager can delete at any time. Reported to
    /// `DownloadCenter` it would put a progress ring on whatever rows are on screen and
    /// an entry in the Downloads list, for a download the user never asked for.
    func testAPrefetchStaysOutOfTheDownloadCenter() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())

        await manager.enqueue(playableId: "a", kind: .song, reason: .queuePrefetch)
        await waitUntil("the prefetch to start") { provider.started == ["a"] }

        XCTAssertTrue(DownloadCenter.shared.workingIds.isEmpty)
        XCTAssertEqual(DownloadCenter.shared.status(for: "a", isDownloaded: false), DownloadStatus.none)

        provider.release()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(
            DownloadCenter.shared.failedIds.contains("a"),
            "a prefetch that fails is not something to show the user"
        )
    }

    func testAUserDownloadIsReportedFromTheMomentItIsQueued() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        // Fail-closed until a path is known; open the gate for this transfer test.
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: true)

        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload)

        await waitUntil("the download to be reported") { DownloadCenter.shared.isWorking(on: "a") }

        provider.release()
        await waitUntil("the failure to surface") { DownloadCenter.shared.failedIds.contains("a") }
    }

    /// Before the path monitor answers, Wi‑Fi-only must not assume an unmetered link —
    /// otherwise the first album enqueue on cellular races past the gate.
    func testPinnedDownloadsWaitUntilTheNetworkPolicyOpensTheGate() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())

        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload)

        let deferred = await manager.deferredIds
        XCTAssertEqual(provider.started, [])
        XCTAssertEqual(deferred, ["a"])
        XCTAssertEqual(DownloadCenter.shared.status(for: "a", isDownloaded: false), .waiting)
    }

    /// The manager dedupes by id, so an explicit download of a track a prefetch already
    /// started used to be dropped — and with prefetch no longer writing library state,
    /// the tap would leave no trace at all.
    func testAnExplicitDownloadUpgradesAnInFlightPrefetch() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())

        await manager.enqueue(playableId: "a", kind: .song, reason: .queuePrefetch)
        await waitUntil("the prefetch to start") { provider.started == ["a"] }

        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload)

        XCTAssertEqual(DownloadCenter.shared.status(for: "a", isDownloaded: false), .pending)
        XCTAssertEqual(provider.started, ["a"], "the upgrade should adopt the transfer already running")

        // The upgraded reason is what the outcome is reported against.
        provider.release()
        await waitUntil("the failure to surface") { DownloadCenter.shared.failedIds.contains("a") }
    }

    // MARK: - Wi-Fi gate

    func testAnAutomaticDownloadWaitsForWiFiOnAMeteredConnection() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)

        await manager.enqueue(playableId: "a", kind: .song, reason: .playlistCache)

        let deferred = await manager.deferredIds
        XCTAssertEqual(provider.started, [], "nothing should reach the network on cellular")
        XCTAssertEqual(deferred, ["a"])
        XCTAssertEqual(DownloadCenter.shared.status(for: "a", isDownloaded: false), .waiting)
    }

    func testReachingWiFiReleasesEverythingThatWasWaiting() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)
        await manager.enqueue(playableId: "a", kind: .song, reason: .playlistCache)

        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: true)

        await waitUntil("the released download to start") { provider.started == ["a"] }
        let deferred = await manager.deferredIds
        XCTAssertEqual(deferred, [])
        XCTAssertTrue(DownloadCenter.shared.deferredIds.isEmpty)
    }

    func testSwitchingTheSettingToAlwaysReleasesWithoutWaitingForWiFi() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)
        await manager.enqueue(playableId: "a", kind: .song, reason: .playlistCache)

        await manager.setNetworkPolicy(wifiOnlyAutomatic: false, isUnmetered: false)

        await waitUntil("the released download to start") { provider.started == ["a"] }
    }

    /// Album / song taps use `.userDownload`. On Wi-Fi only they park the same way
    /// playlist auto-downloads do, so "Download All" doesn't burn cellular.
    func testAManualDownloadWaitsForWiFiOnAMeteredConnection() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)

        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload)

        let deferred = await manager.deferredIds
        XCTAssertEqual(provider.started, [])
        XCTAssertEqual(deferred, ["a"])
        XCTAssertEqual(DownloadCenter.shared.status(for: "a", isDownloaded: false), .waiting)
    }

    func testForceStartsADownloadThatWasWaitingForWiFi() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)
        await manager.enqueue(playableId: "a", kind: .song, reason: .playlistCache)
        let beforeTap = await manager.deferredIds
        XCTAssertEqual(beforeTap, ["a"])

        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload, force: true)

        await waitUntil("the forced download to start") { provider.started == ["a"] }
        let afterTap = await manager.deferredIds
        XCTAssertEqual(afterTap, [])
        XCTAssertFalse(DownloadCenter.shared.deferredIds.contains("a"))
    }

    /// A prefetch serves playback that is already under way, so holding it back on
    /// cellular would stall the player rather than save anything unasked for.
    func testAQueuePrefetchIsNotHeldBackByTheWiFiGate() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)

        await manager.enqueue(playableId: "a", kind: .song, reason: .queuePrefetch)

        await waitUntil("the prefetch to start") { provider.started == ["a"] }
    }

    func testCancellingDropsADownloadThatWasWaitingForWiFi() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)
        await manager.enqueue(playableId: "a", kind: .song, reason: .playlistCache)

        await manager.cancel(playableId: "a")
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: true)

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(provider.started, [], "a cancelled download should not come back on Wi-Fi")
        XCTAssertFalse(DownloadCenter.shared.deferredIds.contains("a"))
    }

    /// Prefetch skip must use the same on-disk key as `downloadOne`. With streaming
    /// quality set to MP3, known-lossy tracks are stored as `.original` — looking for
    /// `.mp3.320` would re-download the whole keep window on every advance.
    func testEnqueueSkipsWhenLossyTrackIsAlreadyCachedAsOriginal() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dl-skip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = FilePlayableCache(root: root)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "mp3bytes".write(to: temp, atomically: true, encoding: .utf8)
        _ = try cache.storePlayable(
            id: "lossy",
            kind: .song,
            from: temp,
            reason: .queuePrefetch,
            quality: .original
        )

        let previousWifi = SettingsStore.shared.streamingQualityWifi
        SettingsStore.shared.streamingQualityWifi = .mp3_320
        defer { SettingsStore.shared.streamingQualityWifi = previousWifi }

        let provider = HeldURLProvider()
        let manager = DownloadManager(
            urlProvider: provider,
            cache: cache,
            contentTypeProvider: { id, _ in id == "lossy" ? "audio/mpeg" : nil }
        )

        await manager.enqueue(playableId: "lossy", kind: .song, reason: .queuePrefetch)
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(provider.started, [], "already-cached lossy original must not start a transfer")
    }

    // MARK: - Leaving Wi-Fi

    /// The gate used to be checked only as a download was asked for, so the rest of an album
    /// queued at home went out over cellular.
    func testLeavingWiFiPutsQueuedAndRunningDownloadsOnHold() async {
        let ids = (0..<10).map { "s\($0)" }
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: true)
        for id in ids { await manager.enqueue(playableId: id, kind: .song, reason: .userDownload) }
        await waitUntil("the first ones to start") { provider.started.count == 4 }

        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)
        provider.release()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(provider.started.count, 4, "nothing may start on cellular")
        let held = await manager.deferredIds
        XCTAssertEqual(held.sorted(), ids)
        for id in ids {
            XCTAssertEqual(DownloadCenter.shared.status(for: id, isDownloaded: false), .waiting, id)
        }

        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: true)
        await waitUntil("all of them to start again") { provider.started.count == 14 }
        XCTAssertEqual(Set(provider.started.dropFirst(4)), Set(ids))
    }

    func testDownloadNowAndPrefetchGoOnAfterLeavingWiFi() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache())
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: true)
        await manager.enqueue(playableId: "now", kind: .song, reason: .userDownload, force: true)
        await manager.enqueue(playableId: "next", kind: .song, reason: .queuePrefetch)
        await waitUntil("both to start") { provider.started.count == 2 }

        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)

        let held = await manager.deferredIds
        XCTAssertEqual(held, [])
        provider.release()
        // The provider fails once released, which only a download still running reports.
        await waitUntil("the forced one to end by itself") { DownloadCenter.shared.failedIds == ["now"] }
    }

    // MARK: - With files

    /// Hands out an address `CachingStreamSourceTests.StubProtocol` answers.
    private final class StubURLProvider: StreamURLProviding {
        static let url = URL(string: "https://stub.test/download")!
        func downloadURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL { Self.url }
        func streamURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL { Self.url }
        func artworkURL(forArtId artId: String, kind: ArtworkKind, size: Int?) async throws -> URL { Self.url }
    }

    private func serveFiles(chunkDelay: TimeInterval = 0) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CachingStreamSourceTests.StubProtocol.self]
        ProgressDownloadSession.sessionConfiguration = configuration
        CachingStreamSourceTests.StubProtocol.responses[StubURLProvider.url] = .init(
            body: Data(repeating: 1, count: 40_000), chunkDelay: chunkDelay
        )
        addTeardownBlock {
            ProgressDownloadSession.sessionConfiguration = .default
            CachingStreamSourceTests.StubProtocol.responses = [:]
        }
    }

    /// The player fetches the song anyway, so that file is the download. The wait for Wi-Fi
    /// used to be forgotten and the song never kept.
    func testPlayingASongThatWaitsForWiFiDownloadsIt() async throws {
        serveFiles()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dl-wait-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FilePlayableCache(root: root)
        let manager = DownloadManager(urlProvider: StubURLProvider(), cache: cache, contentTypeProvider: { _, _ in "audio/mpeg" })
        await manager.setNetworkPolicy(wifiOnlyAutomatic: true, isUnmetered: false)
        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload)

        await manager.enqueue(playableId: "a", kind: .song, reason: .queuePrefetch)

        await waitUntil("the file") { DownloadCenter.shared.completedIds == ["a"] }
        XCTAssertEqual(cache.cacheReason(forPlayableId: "a", kind: .song), .userDownload)
        let held = await manager.deferredIds
        XCTAssertEqual(held, [])
    }

    func testOfflineModeStopsDownloadsUntilItIsTurnedOff() async {
        let provider = HeldURLProvider()
        let manager = DownloadManager(urlProvider: provider, cache: EmptyCache(), isOffline: true)
        await manager.setNetworkPolicy(wifiOnlyAutomatic: false, isUnmetered: true)
        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload)
        XCTAssertEqual(provider.started, [])

        await manager.setOffline(false)
        await manager.enqueue(playableId: "a", kind: .song, reason: .userDownload)
        await waitUntil("the download to start") { provider.started == ["a"] }

        await manager.setOffline(true)
        provider.release()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(DownloadCenter.shared.workingIds.isEmpty)
        XCTAssertTrue(DownloadCenter.shared.failedIds.isEmpty, "stopping isn't failing")
    }

    /// A session holds on to its delegate until it is invalidated, so each download used to
    /// stay in memory for good.
    func testAFinishedDownloadLetsGoOfItsSession() async throws {
        serveFiles()
        weak var session: ProgressDownloadSession?
        do {
            let download = ProgressDownloadSession()
            session = download
            let result = try await TranscodeDownload.fetch(
                id: "a", maxBitrate: nil, format: .original, from: StubURLProvider(), session: download
            )
            try FileManager.default.removeItem(at: result.file)
        }
        await waitUntil("the session to be freed") { session == nil }
    }

    /// The end of a transfer and a cancel can meet. Both used to answer the caller, which is a
    /// crash, so finishing this test is what it checks.
    func testCancellingAsADownloadEndsAnswersOnce() async {
        serveFiles()
        await withTaskGroup(of: Void.self) { group in
            for round in 0..<400 {
                group.addTask {
                    let session = ProgressDownloadSession()
                    DispatchQueue.global().asyncAfter(deadline: .now() + .microseconds(round * 25)) { session.cancel() }
                    if let file = try? await session.download(from: StubURLProvider.url, onProgress: { _ in }) {
                        try? FileManager.default.removeItem(at: file)
                    }
                }
            }
        }
    }
}
