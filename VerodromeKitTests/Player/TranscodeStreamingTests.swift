import XCTest
@testable import VerodromeKit

/// Switching to an uncached transcoded song used to download the whole transcode before
/// a note played, while the previous song ran on muted. It now streams right away,
/// pauses the outgoing song, and reports a loading state until the new one starts.
@MainActor
final class TranscodeStreamingTests: XCTestCase {
    private final class EmptyCache: PlayableFileCaching, @unchecked Sendable {
        func fileURL(forPlayableId id: String, kind: PlayableRef.Kind) -> URL? { nil }
        func storePlayable(id: String, kind: PlayableRef.Kind, from temporaryURL: URL, reason: CacheReason) throws -> URL {
            temporaryURL
        }
        func deletePlayable(id: String, kind: PlayableRef.Kind) throws {}
        func totalPlayableCacheSize() -> Int64 { 0 }
        func playableByteSize(id: String, kind: PlayableRef.Kind) -> Int64 { 0 }
        func touchPlayable(id: String, kind: PlayableRef.Kind, reason: CacheReason?) {}
        func cacheReason(forPlayableId id: String, kind: PlayableRef.Kind) -> CacheReason { .none }
        func isUserPinned(id: String, kind: PlayableRef.Kind) -> Bool { false }
        func cachedPlayableIds(reason: CacheReason?) -> [(id: String, kind: PlayableRef.Kind, touched: Date, generation: Int)] { [] }
        func setQueueGeneration(id: String, kind: PlayableRef.Kind, generation: Int) {}
        func orphanedFiles(olderThan minimumAge: TimeInterval) -> [(id: String, kind: PlayableRef.Kind)] { [] }
    }

    private struct DownloadRefused: Error {}

    private final class RecordingURLProvider: StreamURLProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        var calls: [String] { lock.withLock { log } }
        var streamDelayNanos: UInt64 = 0
        /// Simulates a slow transcode download; `nil` refuses it outright.
        var downloadDelayNanos: UInt64? = 10_000_000_000

        private func record(_ call: String) { lock.withLock { log.append(call) } }

        func streamURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            record("stream")
            if streamDelayNanos > 0 { try await Task.sleep(nanoseconds: streamDelayNanos) }
            return URL(string: "https://example.invalid/stream/\(id)")!
        }
        func downloadURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            record("download")
            guard let downloadDelayNanos else { throw DownloadRefused() }
            try await Task.sleep(nanoseconds: downloadDelayNanos)
            return URL(string: "https://example.invalid/download/\(id)")!
        }
        func artworkURL(forArtId artId: String, kind: ArtworkKind, size: Int?) async throws -> URL {
            URL(string: "https://example.invalid/art/\(artId)")!
        }
    }

    private var provider: RecordingURLProvider!
    private var backend: BackendAudioPlayer!
    private let item = QueueItem(playableId: "1", title: "One")

    override func setUp() async throws {
        provider = RecordingURLProvider()
        backend = BackendAudioPlayer(urlProvider: provider, cache: EmptyCache())
    }

    override func tearDown() async throws {
        backend.stop()
        backend = nil
        provider = nil
    }

    func testUncachedTranscodePlaysFromTheStreamWithoutWaitingForTheDownload() async throws {
        let started = Date()
        try await backend.play(item: item, maxBitrate: 192, format: .mp3)

        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "play must not wait for the transcode download")
        XCTAssertEqual(provider.calls, ["stream"])
        XCTAssertTrue(backend.wantsPlayback)
        XCTAssertTrue(backend.isLoadingTrack, "nothing audible yet")
        XCTAssertFalse(backend.canResume, "the paused entry belongs to the outgoing song")
    }

    func testPauseWhileTheNextTrackLoadsParksItInsteadOfStartingIt() async throws {
        provider.streamDelayNanos = 300_000_000
        let load = Task { try await self.backend.play(item: self.item, maxBitrate: nil, format: .original, startAt: 30) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(backend.isLoadingTrack)

        backend.pause()
        XCTAssertFalse(backend.isLoadingTrack)
        try await load.value

        XCTAssertFalse(backend.wantsPlayback)
        XCTAssertFalse(backend.isPlaying)
        XCTAssertEqual(backend.currentTime, 30, accuracy: 0.01)
    }

    func testSeekOnATranscodeStreamWaitsForItsTransferThenRecoversIfItFails() async throws {
        provider.downloadDelayNanos = nil
        try await backend.play(item: item, maxBitrate: 192, format: .mp3)

        backend.seek(to: 60)
        XCTAssertEqual(backend.currentTime, 60, accuracy: 0.01)
        XCTAssertTrue(backend.isLoadingTrack, "the seek is waiting on the cached copy")

        // The stream's own transfer is the cached copy: no second download.
        // Its host doesn't resolve, so the copy fails and the seek gives up.
        for _ in 0..<50 where backend.isLoadingTrack {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(provider.calls.contains("download"), "the stream and the cache share one transfer")
        XCTAssertFalse(backend.isLoadingTrack, "a failed copy must not leave the loading state up")
    }

    func testStopClearsTheLoadingState() async throws {
        try await backend.play(item: item, maxBitrate: 192, format: .mp3)
        XCTAssertTrue(backend.isLoadingTrack)
        backend.stop()
        XCTAssertFalse(backend.isLoadingTrack)
    }
}
