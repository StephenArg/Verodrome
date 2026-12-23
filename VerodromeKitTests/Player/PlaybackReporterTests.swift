import XCTest
@testable import VerodromeKit

/// When the server gets told what is playing here, and when it is left to work it out.
@MainActor
final class PlaybackReporterTests: XCTestCase {
    private var clock = Date(timeIntervalSinceReferenceDate: 0)
    private var player: PlaybackReporter.Playback?
    private var isEnabled = true
    private var sent: [PlaybackReport] = []
    private var failure: Error?
    private var reporter: PlaybackReporter!

    private let first = UUID()
    private let second = UUID()

    override func setUp() async throws {
        reporter = PlaybackReporter(
            timing: .init(settle: .milliseconds(5), retry: .milliseconds(40)),
            now: { [unowned self] in clock }
        )
        reporter.attach(.init(
            isEnabled: { [unowned self] in isEnabled },
            playback: { [unowned self] in player },
            send: { [unowned self] report in
                if let failure { throw failure }
                sent.append(report)
            }
        ))
    }

    func testARestoredSongIsNotReported() async {
        load("a", first, playing: false)
        await settle()
        XCTAssertEqual(sent, [])
    }

    func testPlayPauseAndResume() async {
        load("a", first)
        await settle()
        advance(20)
        player?.isPlaying = false
        await settle()
        advance(600, moving: false)
        player?.isPlaying = true
        await settle()
        XCTAssertEqual(sent, [
            PlaybackReport(songId: "a", state: .playing, positionMs: 0),
            PlaybackReport(songId: "a", state: .paused, positionMs: 20_000),
            PlaybackReport(songId: "a", state: .playing, positionMs: 20_000)
        ])
    }

    /// The clock calls in four times a second. The server can count along by itself.
    func testPlayingOnSendsNothing() async {
        load("a", first)
        await settle()
        for _ in 0..<50 {
            advance(5)
            reporter.playbackChanged()
        }
        await settle()
        XCTAssertEqual(sent.count, 1)
    }

    func testSeekingWhilePlayingAndWhilePaused() async {
        load("a", first)
        await settle()
        player?.position = 90
        await settle()
        player?.isPlaying = false
        await settle()
        player?.position = 30
        await settle()
        XCTAssertEqual(sent.map(\.positionMs), [0, 90_000, 90_000, 30_000])
        XCTAssertEqual(sent.map(\.state), [.playing, .playing, .paused, .paused])
    }

    func testSpeedIsReportedAndCountedWith() async {
        load("a", first)
        await settle()
        player?.rate = 2
        await settle()
        // Ten seconds at double speed is where the server expects it too.
        clock += 10
        player?.position += 20
        await settle()
        XCTAssertEqual(sent.map(\.rate), [1, 2])
    }

    func testSkippingThroughSongsReportsWhereItEndsUp() async {
        load("a", first)
        load("b", UUID())
        load("c", second)
        await settle()
        XCTAssertEqual(sent.map(\.songId), ["c"])
    }

    func testTheSameSongTwiceInARowIsTwoReports() async {
        load("a", first)
        await settle()
        advance(200)
        load("a", second)
        await settle()
        XCTAssertEqual(sent.map(\.positionMs), [0, 0])
    }

    /// A song that hasn't started still shows the last one's position.
    func testALoadingSongWaitsForItsSound() async {
        load("a", first)
        player?.position = 180
        player?.isLoading = true
        await settle()
        XCTAssertEqual(sent, [])
        player?.position = 0
        player?.isLoading = false
        await settle()
        XCTAssertEqual(sent, [PlaybackReport(songId: "a", state: .playing, positionMs: 0)])
    }

    /// The end of the queue parks the first song, paused. Nobody is listening to that.
    func testTheEndOfTheQueueStopsTheLastSong() async {
        load("a", first)
        await settle()
        advance(180)
        load("b", second, playing: false)
        await settle()
        await settle()
        XCTAssertEqual(sent.last, PlaybackReport(songId: "a", state: .stopped, positionMs: 180_000))
        XCTAssertEqual(sent.count, 2)
    }

    func testTheEndOfAOneSongQueueStopsIt() async {
        load("a", first)
        await settle()
        advance(180)
        player?.isPlaying = false
        player?.position = 0
        await settle()
        await settle()
        XCTAssertEqual(sent.map(\.state), [.playing, .stopped])
    }

    func testTurningItOffTakesTheEntryAwayAndStaysQuiet() async {
        load("a", first)
        await settle()
        isEnabled = false
        await settle()
        player?.position = 90
        await settle()
        XCTAssertEqual(sent.map(\.state), [.playing, .stopped])
        isEnabled = true
        await settle()
        XCTAssertEqual(sent.last, PlaybackReport(songId: "a", state: .playing, positionMs: 90_000))
    }

    func testAnUnreachableServerIsToldLater() async throws {
        failure = LibrarySyncerError.offline
        load("a", first)
        await settle()
        player?.isPlaying = false
        player?.position = 12
        failure = nil
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent, [], "it never heard this was playing, so there is nothing to pause")

        failure = LibrarySyncerError.offline
        player?.isPlaying = true
        await settle()
        failure = nil
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent, [PlaybackReport(songId: "a", state: .playing, positionMs: 12_000)])
    }

    func testARefusedSongIsNotAskedAboutAgain() async throws {
        failure = XmlParseError.serverError(code: 70, message: "not found")
        load("gone", first)
        await settle()
        failure = nil
        reporter.playbackChanged()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent, [])
    }

    func testTheNextAccountStartsFresh() async {
        load("a", first)
        await settle()
        reporter.accountWillChange()
        player = nil
        await settle()
        XCTAssertEqual(sent.map(\.state), [.playing], "the stop would be signed as the next user")
    }

    // MARK: - The call itself

    func testReportsWithoutAskingForAPlayCount() async throws {
        let calls = try await calls(extensions: ["playbackReport"]) {
            try await $0.reportPlayback(PlaybackReport(songId: "a", state: .paused, positionMs: 61_500, rate: 1.5))
        }
        let call = try XCTUnwrap(calls.last)
        XCTAssertEqual(Self.method(call), "reportPlayback")
        let query = Self.query(call)
        XCTAssertEqual(query["mediaId"], "a")
        XCTAssertEqual(query["mediaType"], "song")
        XCTAssertEqual(query["state"], "paused")
        XCTAssertEqual(query["positionMs"], "61500")
        XCTAssertEqual(query["playbackRate"], "1.5")
        XCTAssertEqual(query["ignoreScrobble"], "true")
        XCTAssertEqual(call.value(forHTTPHeaderField: "X-ND-Client-Unique-Id"), PlaybackReport.deviceId)
    }

    func testAnOlderServerOnlyHearsWhatIsPlaying() async throws {
        let calls = try await calls(extensions: []) {
            try await $0.reportPlayback(PlaybackReport(songId: "a", state: .playing, positionMs: 0))
            try await $0.reportPlayback(PlaybackReport(songId: "a", state: .paused, positionMs: 5000))
            try await $0.reportPlayback(PlaybackReport(songId: "a", state: .stopped, positionMs: 5000))
        }.filter { Self.method($0) != "getOpenSubsonicExtensions" }
        XCTAssertEqual(calls.map(Self.method), ["scrobble"])
        XCTAssertEqual(Self.query(calls[0])["submission"], "false")
    }

    // MARK: - Helpers

    private func load(_ songId: String, _ entryId: UUID, playing: Bool = true) {
        player = .init(songId: songId, entryId: entryId, position: 0, rate: 1, isPlaying: playing, isLoading: false)
        reporter.playbackChanged()
    }

    private func advance(_ seconds: TimeInterval, moving: Bool = true) {
        clock += seconds
        if moving { player?.position += seconds }
    }

    private func settle() async {
        reporter.playbackChanged()
        try? await Task.sleep(for: .milliseconds(30))
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { stored } }
        func add(_ request: URLRequest) { lock.withLock { stored.append(request) } }
    }

    private func calls(
        extensions: [String],
        _ work: (SubsonicServerApi) async throws -> Void
    ) async throws -> [URLRequest] {
        let log = Log()
        StubURLProtocol.handler = { request in
            log.add(request)
            let list = extensions.map { "<openSubsonicExtensions name=\"\($0)\"><versions>1</versions></openSubsonicExtensions>" }
            let body = "<subsonic-response status=\"ok\" version=\"1.16.1\">\(list.joined())</subsonic-response>"
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(body.utf8))
        }
        defer { StubURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        try await work(SubsonicServerApi(baseURL: URL(string: "https://music.test")!, configuration: config))
        return log.requests
    }

    private static func method(_ request: URLRequest) -> String {
        request.url?.deletingPathExtension().lastPathComponent ?? ""
    }

    private static func query(_ request: URLRequest) -> [String: String] {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
}
