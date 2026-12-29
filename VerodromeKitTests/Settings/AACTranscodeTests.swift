import XCTest
@testable import VerodromeKit

/// AAC as a transcode quality, and what happens on servers that can't make it.
@MainActor
final class AACTranscodeTests: XCTestCase {
    private typealias Stub = CachingStreamSourceTests.StubProtocol

    private let aacURL = URL(string: "https://stub.test/aac")!
    private let mp3URL = URL(string: "https://stub.test/mp3")!
    private let aac = AACUnwrapperTests.tone
    private let mp3 = Data([0xFF, 0xFB, 0xB0, 0x00] + (0..<60_000).map { _ in UInt8.random(in: 0...255) })
    private let flac = Data(Array("fLaC".utf8) + (0..<400_000).map { _ in UInt8.random(in: 0...255) })

    private var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        return config
    }

    /// Hands out the two stub addresses and notes what was asked for.
    private final class Provider: StreamURLProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        var calls: [String] { lock.withLock { log } }

        private func url(_ kind: String, _ maxBitrate: Int?, _ format: StreamFormat) -> URL {
            lock.withLock { log.append("\(kind) \(format.rawValue) \(maxBitrate ?? 0)") }
            return URL(string: "https://stub.test/\(format.rawValue)")!
        }
        func streamURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            url("stream", maxBitrate, format)
        }
        func downloadURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            url("download", maxBitrate, format)
        }
        func artworkURL(forArtId artId: String, kind: ArtworkKind, size: Int?) async throws -> URL { throw URLError(.badURL) }
    }

    override func setUp() async throws {
        ProgressDownloadSession.sessionConfiguration = configuration
        CachingStreamSource.sessionConfiguration = configuration
        AACSupport.shared.askAgain(for: .aac_256)
    }

    override func tearDown() async throws {
        ProgressDownloadSession.sessionConfiguration = .default
        CachingStreamSource.sessionConfiguration = .default
        Stub.responses = [:]
        Stub.first = [:]
        Stub.failures = [:]
        AACSupport.shared.askAgain(for: .aac_256)
    }

    // MARK: - Qualities and requests

    func testQualitiesSurviveTheRoundTripThroughARequest() {
        for quality in AudioTranscodeQuality.allCases {
            let request = AudioTranscodeResolver.resolve(quality: quality, contentType: "flac")
            XCTAssertEqual(AudioTranscodeQuality.from(format: request.format ?? .original, maxBitrate: request.maxBitRate), quality)
            if let suffix = quality.cacheFileName {
                XCTAssertEqual(AudioTranscodeQuality.playableId(fromCacheFileName: "a.b.\(suffix)"), "a.b")
            }
            XCTAssertEqual(quality.withoutAAC.maxBitRate, quality.maxBitRate)
            XCTAssertFalse(quality.withoutAAC.isAAC)
        }
        XCTAssertEqual(Set(AudioTranscodeQuality.bestFirst), Set(AudioTranscodeQuality.allCases))
        XCTAssertEqual(Set(AudioTranscodeQuality.allCases).subtracting(AudioTranscodeQuality.choices), [.mp3_128])
        XCTAssertNil(AudioTranscodeResolver.resolve(quality: .aac_256, contentType: "audio/mpeg").format, "lossy stays as it is")
    }

    func testRequestParameters() throws {
        let api = SubsonicServerApi(baseURL: URL(string: "https://music.test")!, configuration: .ephemeral)
        api.configure(credentials: LoginCredentials(serverURL: URL(string: "https://music.test")!, username: "u", password: "p"))
        func parameters(_ url: URL?) throws -> [String: String] {
            let items = try XCTUnwrap(URLComponents(url: XCTUnwrap(url), resolvingAgainstBaseURL: false)?.queryItems)
            return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        }
        func method(_ url: URL?) -> String? { url?.deletingPathExtension().lastPathComponent }

        api.rememberProduct(ServerInfo(name: "navidrome", version: "0.66.0"))
        XCTAssertEqual(method(api.downloadURL(for: "1", maxBitrate: 320, format: .mp3)), "download")
        let download = try parameters(api.downloadURL(for: "1", maxBitrate: 320, format: .mp3))
        XCTAssertEqual(download["bitrate"], "320", "the only name Navidrome reads for downloads")
        XCTAssertEqual(download["maxBitRate"], "320")
        XCTAssertNil(try parameters(api.downloadURL(for: "1"))["bitrate"])

        XCTAssertEqual(try parameters(api.streamURL(for: "1", maxBitrate: 256, format: .aac))["format"], "aac")
        api.rememberProduct(ServerInfo(name: "ampache", version: "8.5.0"))
        XCTAssertEqual(try parameters(api.streamURL(for: "1", maxBitrate: 256, format: .aac))["format"], "m4a")
        XCTAssertEqual(method(api.downloadURL(for: "1")), "download")
        let converted = api.downloadURL(for: "1", maxBitrate: 256, format: .mp3)
        XCTAssertEqual(method(converted), "stream", "elsewhere, download only sends the original")
        XCTAssertEqual(try parameters(converted)["format"], "mp3")
        XCTAssertEqual(try parameters(converted)["maxBitRate"], "256")
        XCTAssertEqual(AmpacheServerApi.formatName(.aac), "m4a")
    }

    func testCellularQualityAppliesOnPlansThatAreNotExpensive() {
        XCTAssertTrue(NetworkMonitor.evaluateUsesCellularQuality(isCellular: true, isExpensive: false))
        XCTAssertTrue(NetworkMonitor.evaluateUsesCellularQuality(isCellular: false, isExpensive: true), "personal hotspot")
        XCTAssertFalse(NetworkMonitor.evaluateUsesCellularQuality(isCellular: false, isExpensive: false))
    }

    func testFindingsAreKeptPerServerForAWeek() throws {
        let name = "aac-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let day: TimeInterval = 24 * 60 * 60
        AACSupport(defaults: defaults).note(.refuses, for: "old")

        let support = AACSupport(defaults: defaults)
        XCTAssertTrue(support.has(.refuses, for: "old", now: .now + 6 * day))
        XCTAssertFalse(support.has(.refuses, for: "old", now: .now + 8 * day), "it may have been updated since")
        XCTAssertFalse(support.has(.refuses, for: "new"))
        XCTAssertFalse(support.has(.late, for: "old"))
    }

    func testALateServerStillMakesAACForSongsThatCanWait() {
        let support = AACSupport.shared
        support.note(.late, for: support.currentServer)
        XCTAssertEqual(support.usable(.aac_192), .aac_192)
        XCTAssertEqual(support.usableAtOnce(.aac_192, on: support.currentServer), .mp3_192)
        XCTAssertEqual(support.usableAtOnce(.original, on: support.currentServer), .original)
        support.askAgain(for: .mp3_256)
        XCTAssertEqual(support.usableAtOnce(.aac_192, on: support.currentServer), .mp3_192, "picking MP3 asks nothing of AAC")
        support.askAgain(for: .aac_128)
        XCTAssertEqual(support.usableAtOnce(.aac_192, on: support.currentServer), .aac_192)
        support.note(.refuses, for: support.currentServer)
        XCTAssertEqual(support.usableAtOnce(.aac_192, on: support.currentServer), .mp3_192)
    }

    func testHowLongABusyServerIsWaitedFor() throws {
        func delay(_ status: Int, _ headers: [String: String]) throws -> TimeInterval? {
            ServerBusy.shortDelay(in: try XCTUnwrap(HTTPURLResponse(
                url: aacURL, statusCode: status, httpVersion: nil, headerFields: headers
            )))
        }
        XCTAssertEqual(try XCTUnwrap(delay(429, ["Retry-After": "1"])), 1.1, accuracy: 0.001)
        XCTAssertNil(try delay(429, ["Retry-After": "3600"]))
        XCTAssertNil(try delay(429, ["Retry-After": "Wed, 21 Oct 2026 07:28:00 GMT"]))
        XCTAssertNil(try delay(429, ["Retry-After": "-1"]))
        XCTAssertNil(try delay(429, [:]))
        XCTAssertNil(try delay(200, ["Retry-After": "1"]))
    }

    // MARK: - Streaming

    private func stream() async throws -> (played: Data, saved: Data, usedMP3: Bool, reports: [AACSupport.Finding]) {
        let reports = Reports()
        let source = CachingStreamSource(
            url: aacURL, fallbackURL: mp3URL, feedQueue: DispatchQueue(label: "test.feed"), onFallback: { reports.add($0) }
        )
        let recorder = StreamSourceRecorder()
        source.attach(recorder)
        source.start()
        source.seek(at: 0)
        let file = try await source.downloadedFile()
        defer { try? FileManager.default.removeItem(at: file) }
        for _ in 0..<300 where recorder.endCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(recorder.endCount, 1)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
        return (recorder.data, try Data(contentsOf: file), source.servesFallback, reports.value)
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var findings: [AACSupport.Finding] = []
        var value: [AACSupport.Finding] { lock.withLock { findings } }
        func add(_ finding: AACSupport.Finding) { lock.withLock { findings.append(finding) } }
    }

    private let busy = Stub.Response(
        body: Data("{\"error\":\"too many requests\"}".utf8), status: 429,
        mimeType: "application/json", headers: ["Retry-After": "0"]
    )

    func testStreamedAAC() async throws {
        Stub.responses[aacURL] = .init(body: aac, mimeType: "audio/aac")
        let result = try await stream()
        XCTAssertEqual(result.played, aac)
        XCTAssertEqual(result.saved, aac)
        XCTAssertFalse(result.usedMP3)
    }

    func testStreamedMP4PlaysAndIsSavedAsPlainAAC() async throws {
        let frames = AACUnwrapperTests.randomFrames(500)
        let body = Data(AACUnwrapperTests.header() + AACUnwrapperTests.fragment(frames, unfinished: true))
        Stub.responses[aacURL] = .init(body: body, mimeType: "audio/mp4", chunkSize: 1_000)
        let result = try await stream()
        XCTAssertEqual(result.played, AACUnwrapperTests.plain(frames))
        XCTAssertEqual(result.saved, result.played)
        XCTAssertFalse(result.usedMP3)
    }

    /// Older Navidrome sends the original, newer sends Opus, Ampache nothing or an error.
    func testMP3TakesOverFromEverythingThatIsNotAAC() async throws {
        let answers: [String: Stub.Response] = [
            "original": .init(body: flac, mimeType: "audio/flac"),
            "original, unnamed": .init(body: flac, mimeType: "application/octet-stream"),
            "opus called aac": .init(body: Data(Array("OggS".utf8)) + flac, mimeType: "audio/aac"),
            "nothing": .init(body: Data(), mimeType: "audio/mp4"),
            "error page": .init(body: Data("<error/>".utf8), mimeType: "text/xml"),
            "server error": .init(body: Data(), status: 500, mimeType: "text/html"),
        ]
        Stub.responses[mp3URL] = .init(body: mp3)
        for (name, answer) in answers {
            Stub.responses[aacURL] = answer
            let result = try await stream()
            XCTAssertEqual(result.played, mp3, name)
            XCTAssertEqual(result.saved, mp3, name)
            XCTAssertTrue(result.usedMP3, name)
            XCTAssertEqual(result.reports, [.refuses], name)
        }
    }

    /// Ampache 8 sends the start of the file at once and the audio when all of it is ready.
    func testMP3TakesOverFromAnM4AThatTakesTooLong() async throws {
        let frames = AACUnwrapperTests.randomFrames(500)
        let header = Data(AACUnwrapperTests.header())
        let body = header + Data(AACUnwrapperTests.fragment(frames, unfinished: true))
        Stub.responses[mp3URL] = .init(body: mp3)
        Stub.responses[aacURL] = .init(body: body, mimeType: "audio/mp4", pause: (header.count, 4))
        let began = Date()
        var result = try await stream()
        XCTAssertLessThan(Date().timeIntervalSince(began), 3.5)
        XCTAssertEqual(result.played, mp3)
        XCTAssertEqual(result.saved, mp3)
        XCTAssertEqual(result.reports, [.late])

        Stub.responses[aacURL] = .init(body: body, mimeType: "audio/mp4", pause: (header.count, 0.5))
        result = try await stream()
        XCTAssertEqual(result.played, AACUnwrapperTests.plain(frames), "half a second is fine")
        XCTAssertEqual(result.reports, [])
    }

    func testASlowStreamThatHasStartedIsLeftAlone() async throws {
        Stub.responses[mp3URL] = .init(body: mp3)
        Stub.responses[aacURL] = .init(body: aac, mimeType: "audio/mp4", pause: (4_096, 2.5))
        let result = try await stream()
        XCTAssertEqual(result.played, aac)
        XCTAssertFalse(result.usedMP3)
    }

    func testABusyServerIsAskedAgainWhenItSaysSo() async throws {
        Stub.responses[aacURL] = .init(body: aac, mimeType: "audio/aac")
        Stub.first[aacURL] = [busy, busy]
        var result = try await stream()
        XCTAssertEqual(result.played, aac)
        XCTAssertEqual(result.saved, aac)

        // The MP3 that takes over gets its own tries.
        Stub.responses[aacURL] = .init(body: flac, mimeType: "audio/flac")
        Stub.responses[mp3URL] = .init(body: mp3)
        Stub.first = [aacURL: [busy], mp3URL: [busy, busy]]
        result = try await stream()
        XCTAssertEqual(result.played, mp3)
        XCTAssertEqual(result.saved, mp3)
        XCTAssertEqual(result.reports, [.refuses])
    }

    func testClosingWhileWaitingForABusyServerEndsTheDownload() async throws {
        Stub.responses[aacURL] = .init(body: aac, mimeType: "audio/aac")
        Stub.first[aacURL] = [.init(body: Data(), status: 429, headers: ["Retry-After": "1"])]
        let source = CachingStreamSource(url: aacURL, fallbackURL: mp3URL, feedQueue: DispatchQueue(label: "test.feed"))
        source.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        source.close()
        do {
            _ = try await source.downloadedFile()
            XCTFail("expected a cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertFalse(source.servesFallback)
    }

    func testABusyServerIsNotAskedForMP3Instead() async throws {
        Stub.responses[aacURL] = .init(body: Data(), status: 429, mimeType: "text/plain")
        Stub.responses[mp3URL] = .init(body: mp3)
        let source = CachingStreamSource(url: aacURL, fallbackURL: mp3URL, feedQueue: DispatchQueue(label: "test.feed"))
        source.start()
        do {
            _ = try await source.downloadedFile()
            XCTFail("expected an error")
        } catch {}
        XCTAssertFalse(source.servesFallback)
    }

    // MARK: - Downloads

    /// The audio of what was downloaded: whole for MP3, only the frames for AAC, which is
    /// packed differently from what the server sent.
    private func download(_ quality: AudioTranscodeQuality) async throws -> (Data, AudioTranscodeQuality, [String]) {
        let provider = Provider()
        let result = try await TranscodeDownload.fetch(
            id: "1", maxBitrate: quality.maxBitRate, format: quality.streamFormat ?? .original,
            from: provider, session: ProgressDownloadSession()
        )
        defer { try? FileManager.default.removeItem(at: result.file) }
        let data = result.quality.isAAC
            ? Data(try AACUnwrapperTests.frames(inM4A: result.file).joined())
            : try Data(contentsOf: result.file)
        return (data, result.quality, provider.calls)
    }

    func testDownloadedAAC() async throws {
        Stub.responses[aacURL] = .init(body: aac, mimeType: "audio/aac")
        let (data, quality, calls) = try await download(.aac_192)
        XCTAssertEqual(data, Data(AACUnwrapperTests.frames(inPlain: aac).joined()))
        XCTAssertEqual(quality, .aac_192)
        XCTAssertEqual(calls, ["download aac 192"])
        XCTAssertEqual(AACSupport.shared.usable(.aac_192), .aac_192)
    }

    func testDownloadFallsBackToMP3AndRemembersTheServer() async throws {
        Stub.responses[mp3URL] = .init(body: mp3)
        for (type, body) in [("audio/flac", flac), ("application/octet-stream", flac), ("audio/mp4", Data())] {
            AACSupport.shared.askAgain(for: .aac_128)
            Stub.responses[aacURL] = .init(body: body, mimeType: type)
            let (data, quality, calls) = try await download(.aac_128)
            XCTAssertEqual(data, mp3, type)
            XCTAssertEqual(quality, .mp3_128, type)
            XCTAssertEqual(calls, ["download aac 128", "download mp3 128"], type)
            XCTAssertEqual(AACSupport.shared.usable(.aac_128), .mp3_128, type)
            XCTAssertEqual(AACSupport.shared.usable(.original), .original)
        }
    }

    func testDownloadsWaitForABusyServer() async throws {
        Stub.responses[aacURL] = .init(body: aac, mimeType: "audio/aac")
        Stub.first[aacURL] = [busy, busy]
        let (data, quality, _) = try await download(.aac_192)
        XCTAssertEqual(data, Data(AACUnwrapperTests.frames(inPlain: aac).joined()))
        XCTAssertEqual(quality, .aac_192)

        Stub.first[aacURL] = [busy, busy, busy]
        do {
            _ = try await download(.aac_192)
            XCTFail("it never had time")
        } catch {}
        XCTAssertEqual(AACSupport.shared.usable(.aac_192), .aac_192)
    }

    func testADownloadThatTimesOutBecomesMP3ButSaysNothingAboutTheServer() async throws {
        Stub.responses[mp3URL] = .init(body: mp3)
        Stub.failures[aacURL] = URLError(.timedOut)
        let (data, quality, _) = try await download(.aac_192)
        XCTAssertEqual(data, mp3)
        XCTAssertEqual(quality, .mp3_192)
        XCTAssertEqual(AACSupport.shared.usable(.aac_192), .aac_192)
        XCTAssertEqual(Stub.timeouts[aacURL], 180, "Ampache converts the whole song before it sends any")
        XCTAssertEqual(Stub.timeouts[mp3URL], 60)
    }

    func testAnErrorPageIsNoDownload() async throws {
        Stub.responses[mp3URL] = .init(body: Data("<error/>".utf8), mimeType: "text/xml")
        Stub.responses[aacURL] = Stub.responses[mp3URL]
        for quality in [AudioTranscodeQuality.mp3_256, .aac_256] {
            do {
                _ = try await download(quality)
                XCTFail("\(quality) kept an error page as a song")
            } catch {}
        }
        XCTAssertEqual(AACSupport.shared.usable(.aac_256), .aac_256, "a song no format works for says nothing about AAC")
    }

    // MARK: - Copies on the phone

    /// Kept for the whole run: AudioStreaming frees its buffers along with a player, while the
    /// simulator may still be asking for sound (see `QueueHandoffTests`).
    private static var retired: [BackendAudioPlayer] = []

    private func retire(_ backend: BackendAudioPlayer) {
        backend.stop()
        Self.retired.append(backend)
    }

    private func play(_ quality: AudioTranscodeQuality, having copies: [AudioTranscodeQuality], offline: Bool = false) async throws
        -> (calls: [String], playing: AudioTranscodeQuality?) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aac-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FilePlayableCache(root: root)
        for copy in copies {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try mp3.write(to: file)
            _ = try cache.storePlayable(id: "1", kind: .song, from: file, reason: .userDownload, quality: copy)
        }
        let provider = Provider()
        let backend = BackendAudioPlayer(urlProvider: provider, cache: cache)
        backend.isOfflineMode = offline
        defer { retire(backend) }
        try await backend.play(
            item: QueueItem(playableId: "1", title: "One"),
            maxBitrate: quality.maxBitRate,
            format: quality.streamFormat ?? .original
        )
        return (provider.calls, backend.playingQuality)
    }

    func testABetterCopyOnThePhoneIsPlayedInsteadOfStreaming() async throws {
        var result = try await play(.aac_128, having: [.original])
        XCTAssertEqual(result.calls, [], "a downloaded song must not cost cellular data")
        XCTAssertEqual(result.playing, .original)

        result = try await play(.aac_256, having: [.mp3_256, .mp3_192])
        XCTAssertEqual(result.calls, [])
        XCTAssertEqual(result.playing, .mp3_256)

        result = try await play(.original, having: [.aac_128])
        XCTAssertEqual(result.calls, ["stream original 0"], "a worse copy doesn't replace what was asked for")
    }

    func testOfflineAnyCopyWillDo() async throws {
        let result = try await play(.original, having: [.aac_128, .mp3_256], offline: true)
        XCTAssertEqual(result.calls, [])
        XCTAssertEqual(result.playing, .mp3_256)
        do {
            _ = try await play(.original, having: [], offline: true)
            XCTFail("nothing to play")
        } catch {}
    }

    /// The player shows, saves and next asks for MP3 once the server has sent something else.
    func testThePlayerFollowsTheSwitchToMP3() async throws {
        Stub.responses[aacURL] = .init(body: flac, mimeType: "audio/flac")
        Stub.responses[mp3URL] = .init(body: mp3)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aac-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FilePlayableCache(root: root)
        let provider = Provider()
        let backend = BackendAudioPlayer(urlProvider: provider, cache: cache)
        defer { retire(backend) }
        try await backend.play(item: QueueItem(playableId: "1", title: "One"), maxBitrate: 256, format: .aac)
        for _ in 0..<300 where cache.fileURL(forPlayableId: "1", kind: .song, quality: .mp3_256) == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(provider.calls, ["stream aac 256", "stream mp3 256"])
        XCTAssertNotNil(cache.fileURL(forPlayableId: "1", kind: .song, quality: .mp3_256))
        XCTAssertNil(cache.fileURL(forPlayableId: "1", kind: .song, quality: .aac_256))
        XCTAssertEqual(AACSupport.shared.usable(.aac_256), .mp3_256)
    }

    /// A song that has to start now is asked for as MP3; the next one, fetched ahead, as AAC.
    func testThePlayerAsksALateServerForMP3OnlyWhenItCannotWait() async throws {
        AACSupport.shared.note(.late, for: AACSupport.shared.currentServer)
        Stub.responses[aacURL] = .init(body: aac, mimeType: "audio/aac")
        Stub.responses[mp3URL] = .init(body: mp3)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aac-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = FilePlayableCache(root: root)
        let provider = Provider()
        let backend = BackendAudioPlayer(urlProvider: provider, cache: cache)
        defer { retire(backend) }
        try await backend.play(item: QueueItem(playableId: "1", title: "One"), maxBitrate: 256, format: .aac)
        XCTAssertEqual(backend.playingQuality, .mp3_256)
        await backend.preloadNext(item: QueueItem(playableId: "2", title: "Two"), maxBitrate: 256, format: .aac)
        XCTAssertEqual(provider.calls, ["stream mp3 256", "download aac 256"])
        XCTAssertNotNil(cache.fileURL(forPlayableId: "2", kind: .song, quality: .aac_256))
    }
}
