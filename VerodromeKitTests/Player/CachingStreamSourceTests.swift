import AudioToolbox
import XCTest
@testable import VerodromeKit

/// One transfer for a streamed transcode: bytes reach the engine as they arrive, the
/// whole file lands for the cache, and a full engine buffer never holds up the download.
final class CachingStreamSourceTests: XCTestCase {
    /// Serves a canned body in chunks, with an optional pause between them.
    final class StubProtocol: URLProtocol {
        struct Response {
            var body: Data
            var status = 200
            var mimeType = "audio/mpeg"
            var chunkSize = 8 * 1024
            var chunkDelay: TimeInterval = 0
            var headers: [String: String] = [:]
            /// Silence after this many bytes.
            var pause: (after: Int, seconds: TimeInterval)?
        }
        static var responses: [URL: Response] {
            get { lock.withLock { _responses } }
            set { lock.withLock { _responses = newValue } }
        }
        nonisolated(unsafe) private static var _responses: [URL: Response] = [:]
        /// Served once each, before `responses`.
        nonisolated(unsafe) static var first: [URL: [Response]] = [:]
        nonisolated(unsafe) static var failures: [URL: URLError] = [:]
        nonisolated(unsafe) static var timeouts: [URL: TimeInterval] = [:]
        private static let lock = NSLock()

        private static func answer(to request: URLRequest) -> Response? {
            guard let url = request.url else { return nil }
            return lock.withLock {
                timeouts[url] = request.timeoutInterval
                guard let next = first[url]?.first else { return _responses[url] }
                first[url]?.removeFirst()
                return next
            }
        }
        private var isStopped: Bool {
            get { Self.lock.withLock { _isStopped } }
            set { Self.lock.withLock { _isStopped = newValue } }
        }
        private var _isStopped = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let stub = Self.answer(to: request) else {
                let failure = request.url.flatMap { Self.failures[$0] } ?? URLError(.fileDoesNotExist)
                client?.urlProtocol(self, didFailWithError: failure)
                return
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers.merging(["Content-Type": stub.mimeType]) { $1 }
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            DispatchQueue.global().async {
                var offset = 0
                while offset < stub.body.count, !self.isStopped {
                    var end = min(offset + stub.chunkSize, stub.body.count)
                    if let pause = stub.pause {
                        if offset == pause.after { Thread.sleep(forTimeInterval: pause.seconds) }
                        if offset < pause.after { end = min(end, pause.after) }
                    }
                    if self.isStopped { return }
                    self.client?.urlProtocol(self, didLoad: stub.body.subdata(in: offset..<end))
                    offset = end
                    if stub.chunkDelay > 0 { Thread.sleep(forTimeInterval: stub.chunkDelay) }
                }
                if !self.isStopped { self.client?.urlProtocolDidFinishLoading(self) }
            }
        }

        override func stopLoading() { isStopped = true }
    }

    private var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return config
    }

    private let feedQueue = DispatchQueue(label: "test.feed")

    private func randomBytes(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    override func tearDown() {
        StubProtocol.responses = [:]
        super.tearDown()
    }

    func testFeedsEveryByteAndLeavesTheWholeFileForTheCache() async throws {
        let url = URL(string: "https://stub.test/whole")!
        let body = randomBytes(300_000)
        StubProtocol.responses[url] = .init(body: body)
        let source = CachingStreamSource(url: url, feedQueue: feedQueue, configuration: configuration)
        let collector = StreamSourceRecorder()
        source.attach(collector)
        source.start()
        source.seek(at: 0)

        let file = try await source.downloadedFile()
        try await waitUntil { collector.endCount > 0 }

        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertEqual(collector.data, body)
        XCTAssertEqual(collector.endCount, 1)
        XCTAssertTrue(collector.errors.isEmpty)
        try? FileManager.default.removeItem(at: file)
    }

    /// A paused (or full) engine stops the feed, not the download.
    func testDownloadFinishesWhileTheFeedIsSuspended() async throws {
        let url = URL(string: "https://stub.test/suspended")!
        let body = randomBytes(200_000)
        StubProtocol.responses[url] = .init(body: body, chunkDelay: 0.002)
        let source = CachingStreamSource(url: url, feedQueue: feedQueue, configuration: configuration)
        let collector = StreamSourceRecorder()
        source.attach(collector)
        source.suspend()
        source.start()
        source.seek(at: 0)

        let file = try await source.downloadedFile()
        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertTrue(collector.data.isEmpty, "nothing is fed while suspended")

        source.resume()
        try await waitUntil { collector.endCount > 0 }
        XCTAssertEqual(collector.data, body)
        try? FileManager.default.removeItem(at: file)
    }

    func testServerErrorBodyIsNotPlayedOrCached() async throws {
        let url = URL(string: "https://stub.test/error")!
        StubProtocol.responses[url] = .init(
            body: Data(#"<subsonic-response status="failed"/>"#.utf8),
            mimeType: "text/xml"
        )
        let source = CachingStreamSource(url: url, feedQueue: feedQueue, configuration: configuration)
        let collector = StreamSourceRecorder()
        source.attach(collector)
        source.start()
        source.seek(at: 0)

        do {
            _ = try await source.downloadedFile()
            XCTFail("an error body must not count as a download")
        } catch {}
        try await waitUntil { !collector.errors.isEmpty }
        XCTAssertFalse(collector.errors.isEmpty)
        XCTAssertTrue(collector.data.isEmpty)
    }

    /// Skipping away closes the entry; the rest of that track isn't worth the data.
    func testClosingBeforeTheEndCancelsTheDownload() async throws {
        let url = URL(string: "https://stub.test/closed")!
        StubProtocol.responses[url] = .init(body: randomBytes(400_000), chunkSize: 4 * 1024, chunkDelay: 0.01)
        let source = CachingStreamSource(url: url, feedQueue: feedQueue, configuration: configuration)
        source.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        source.close()

        do {
            _ = try await source.downloadedFile()
            XCTFail("a closed source must not report a finished download")
        } catch {}
    }

    /// The real engine, through the player, plays a streamed transcode from the source
    /// and the finished transfer lands in the cache.
    @MainActor
    func testPlayerStreamsATranscodeThroughTheSourceAndCachesIt() async throws {
        let url = URL(string: "https://stub.test/tone.wav")!
        let body = Self.sineWave(seconds: 4)
        StubProtocol.responses[url] = .init(body: body, mimeType: "audio/wav")
        CachingStreamSource.sessionConfiguration = configuration
        defer { CachingStreamSource.sessionConfiguration = .default }

        let cache = RecordingCache()
        let backend = BackendAudioPlayer(urlProvider: FixedURLProvider(url: url), cache: cache)
        defer { backend.stop() }
        try await backend.play(item: QueueItem(playableId: "tone", title: "Tone"), maxBitrate: 192, format: .mp3)

        for _ in 0..<60 where backend.currentTime < 0.5 || cache.storedBytes == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThan(backend.currentTime, 0.5, "audio should advance through the source")
        XCTAssertFalse(backend.isLoadingTrack)
        XCTAssertEqual(cache.storedBytes, body, "the one transfer is what gets cached")
    }

    /// Seeking ahead of the download waits for the finished copy, then plays from there.
    @MainActor
    func testSeekAheadWaitsForTheCachedCopyThenPlaysFromThere() async throws {
        let url = URL(string: "https://stub.test/slow-tone.wav")!
        let body = Self.sineWave(seconds: 8)
        // About a second and a half to arrive in full.
        StubProtocol.responses[url] = .init(body: body, mimeType: "audio/wav", chunkSize: 16 * 1024, chunkDelay: 0.07)
        CachingStreamSource.sessionConfiguration = configuration
        defer { CachingStreamSource.sessionConfiguration = .default }

        let cache = RecordingCache()
        let backend = BackendAudioPlayer(urlProvider: FixedURLProvider(url: url), cache: cache)
        defer { backend.stop() }
        try await backend.play(item: QueueItem(playableId: "slow", title: "Slow"), maxBitrate: 192, format: .mp3)

        backend.seek(to: 6)
        XCTAssertNil(cache.storedBytes, "the seek must land before the download finishes")
        XCTAssertTrue(backend.isLoadingTrack, "the loader shows while the copy finishes")

        for _ in 0..<60 where backend.isLoadingTrack || backend.currentTime < 6.3 {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(cache.storedBytes, body)
        XCTAssertFalse(backend.isLoadingTrack)
        XCTAssertGreaterThan(backend.currentTime, 6.3, "plays on from the seek target in the cached copy")
    }

    private final class FixedURLProvider: StreamURLProviding, @unchecked Sendable {
        let url: URL
        init(url: URL) { self.url = url }
        func streamURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL { url }
        func downloadURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            XCTFail("a streamed transcode must not start a second download")
            return url
        }
        func artworkURL(forArtId artId: String, kind: ArtworkKind, size: Int?) async throws -> URL { url }
    }

    private final class RecordingCache: PlayableFileCaching, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Data?
        var storedBytes: Data? { lock.withLock { stored } }

        func fileURL(forPlayableId id: String, kind: PlayableRef.Kind) -> URL? { nil }
        func storePlayable(id: String, kind: PlayableRef.Kind, from temporaryURL: URL, reason: CacheReason) throws -> URL {
            try storePlayable(id: id, kind: kind, from: temporaryURL, reason: reason, quality: .original)
        }
        func storePlayable(
            id: String,
            kind: PlayableRef.Kind,
            from temporaryURL: URL,
            reason: CacheReason,
            quality: AudioTranscodeQuality
        ) throws -> URL {
            let bytes = try Data(contentsOf: temporaryURL)
            lock.withLock { stored = bytes }
            return temporaryURL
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

    /// Polls until `condition` holds (the source works on its own queues).
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// 16-bit mono PCM WAV.
    private static func sineWave(seconds: Double, sampleRate: Int = 44_100) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        var pcm = Data(capacity: frames * 2)
        for i in 0..<frames {
            let sample = Int16(sin(Double(i) * 2 * .pi * 440 / Double(sampleRate)) * 8_000)
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + pcm.count))
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        wav.append(contentsOf: Array("data".utf8)); append(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }
}
