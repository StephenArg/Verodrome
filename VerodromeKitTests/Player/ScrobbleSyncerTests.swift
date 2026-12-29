import XCTest
@testable import VerodromeKit

@MainActor
final class ScrobbleSyncerTests: XCTestCase {
    private let duration: TimeInterval = 180

    func testStandardTimingWaitsForHalfTheTrack() {
        let syncer = makeSyncer(timing: .standard)
        syncer.trackProgress(item: track, elapsed: 89, duration: duration)
        XCTAssertEqual(counted, [])

        syncer.trackProgress(item: track, elapsed: 90, duration: duration)
        XCTAssertEqual(counted, ["song-1"])
    }

    func testStandardTimingCapsLongTracksAtFourMinutes() {
        let syncer = makeSyncer(timing: .standard)
        let longTrack = QueueItem(playableId: "long", title: "Long", duration: 20 * 60)
        syncer.trackProgress(item: longTrack, elapsed: 239, duration: 20 * 60)
        XCTAssertEqual(counted, [])

        syncer.trackProgress(item: longTrack, elapsed: 240, duration: 20 * 60)
        XCTAssertEqual(counted, ["long"])
    }

    func testOnStartCountsFromTheFirstProgressTick() {
        let syncer = makeSyncer(timing: .onStart)
        syncer.trackProgress(item: track, elapsed: 0, duration: duration)
        XCTAssertEqual(counted, ["song-1"])
    }

    /// `never` suppresses the local hook too, so a play the server never hears about does
    /// not bump this device's play count either.
    func testNeverCountsNothingEvenAtTheEnd() {
        let syncer = makeSyncer(timing: .never)
        syncer.trackProgress(item: track, elapsed: duration, duration: duration)
        XCTAssertEqual(counted, [])
    }

    func testOnFinishCountsJustBeforeTheTrackEnds() {
        let syncer = makeSyncer(timing: .onFinish)
        syncer.trackProgress(item: track, elapsed: 170, duration: duration)
        XCTAssertEqual(counted, [])

        syncer.trackProgress(item: track, elapsed: 179, duration: duration)
        XCTAssertEqual(counted, ["song-1"])
    }

    func testEachTrackCountsOnlyOnce() {
        let syncer = makeSyncer(timing: .onStart)
        syncer.trackProgress(item: track, elapsed: 0, duration: duration)
        syncer.trackProgress(item: track, elapsed: 10, duration: duration)
        syncer.trackProgress(item: track, elapsed: 20, duration: duration)
        XCTAssertEqual(counted, ["song-1"])
    }

    func testAdvancingToTheNextTrackRearms() {
        let syncer = makeSyncer(timing: .onStart)
        syncer.trackProgress(item: track, elapsed: 0, duration: duration)
        syncer.trackProgress(
            item: QueueItem(playableId: "song-2", title: "Second", duration: duration),
            elapsed: 0,
            duration: duration
        )
        XCTAssertEqual(counted, ["song-1", "song-2"])
    }

    func testUnknownDurationNeverQualifies() {
        let syncer = makeSyncer(timing: .onStart)
        syncer.trackProgress(item: track, elapsed: 30, duration: 0)
        XCTAssertEqual(counted, [])
    }

    /// The threshold is read per tick, so raising the bar mid-track holds back a play that
    /// had not yet qualified, and lowering it lets one through.
    func testChangingTheSettingMidTrackTakesEffect() {
        var timing = ScrobbleTiming.onFinish
        let syncer = ScrobbleSyncer(uploader: StubUploader(), timing: { timing })
        syncer.onScrobble = { [weak self] id in self?.counted.append(id) }

        syncer.trackProgress(item: track, elapsed: 90, duration: duration)
        XCTAssertEqual(counted, [])

        timing = .standard
        syncer.trackProgress(item: track, elapsed: 91, duration: duration)
        XCTAssertEqual(counted, ["song-1"])
    }

    /// Repeat One, or tapping the song that is playing: each time from the top is a play.
    func testTheSameSongFromTheTopCountsAgain() {
        let syncer = makeSyncer(timing: .standard)
        syncer.startNewPlay()
        syncer.trackProgress(item: track, elapsed: 100, duration: duration)
        syncer.startNewPlay()
        syncer.trackProgress(item: track, elapsed: 0, duration: duration)
        XCTAssertEqual(counted, ["song-1"])
        syncer.trackProgress(item: track, elapsed: 100, duration: duration)
        XCTAssertEqual(counted, ["song-1", "song-1"])
    }

    func testARefusedPlayDoesNotHoldUpTheOnesAfterIt() async {
        let uploader = StubUploader()
        uploader.failure = { $0.playableId == "song-1" ? XmlParseError.serverError(code: 70, message: "Not found") : nil }
        let syncer = ScrobbleSyncer(uploader: uploader, timing: { .onStart })
        syncer.trackProgress(item: track, elapsed: 0, duration: duration)
        syncer.trackProgress(item: QueueItem(playableId: "song-2", title: "Second"), elapsed: 0, duration: duration)
        await waitUntil { syncer.pending.isEmpty }
        XCTAssertEqual(uploader.accepted.map(\.playableId), ["song-2"])
    }

    /// A play made without a connection reaches the server later, also when the app was
    /// closed in between, with the time it was played.
    func testPlaysMadeOfflineSurviveARestart() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("plays-\(UUID().uuidString)/pending.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let uploader = StubUploader()
        uploader.failure = { _ in URLError(.notConnectedToInternet) }
        let restore = ScopedID.override(untagged: "home", accounts: ["home"])
        defer { restore() }
        let syncer = ScrobbleSyncer(uploader: uploader, file: file, timing: { .onStart })
        syncer.trackProgress(item: track, elapsed: 0, duration: duration)
        await syncer.flush()
        let played = try XCTUnwrap(syncer.pending.first)

        uploader.failure = { _ in nil }
        let relaunched = ScrobbleSyncer(uploader: uploader, file: file)
        await relaunched.flush()
        XCTAssertEqual(uploader.accepted.map(\.id), [played.id])
        XCTAssertEqual(uploader.accepted.first?.accountKey, "home")
        XCTAssertEqual(
            uploader.accepted.first?.date.timeIntervalSince1970 ?? 0,
            played.date.timeIntervalSince1970,
            accuracy: 0.01
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// One server being down says nothing about the other account's.
    func testAnUnreachableAccountDoesNotHoldUpAnother() async {
        let uploader = StubUploader()
        uploader.failure = { $0.accountKey == "down" ? URLError(.timedOut) : nil }
        let restore = ScopedID.override(untagged: "down", accounts: ["down", "up"])
        defer { restore() }
        let syncer = ScrobbleSyncer(uploader: uploader, timing: { .onStart })
        let second = QueueItem(playableId: ScopedID.make("song-2", account: "up"), title: "Second")
        syncer.trackProgress(item: track, elapsed: 0, duration: duration)
        syncer.trackProgress(item: second, elapsed: 0, duration: duration)
        await syncer.flush()
        await waitUntil { uploader.accepted.count == 1 }
        XCTAssertEqual(uploader.accepted.map(\.playableId), ["song-2"])
        XCTAssertEqual(syncer.pending.map(\.playableId), ["song-1"])
        syncer.forgetPlays(ofAccount: "down")
        XCTAssertEqual(syncer.pending, [])
    }

    // MARK: - Helpers

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    /// Plays recorded through `onScrobble`, which fires synchronously the moment a play
    /// qualifies. The upload itself is awaited on a detached task, so asserting on the
    /// transport would race; qualifying is what this suite is about.
    private var counted: [String] = []

    private var track: QueueItem {
        QueueItem(playableId: "song-1", title: "First", duration: duration)
    }

    private func makeSyncer(timing: ScrobbleTiming) -> ScrobbleSyncer {
        let syncer = ScrobbleSyncer(uploader: StubUploader(), timing: { timing })
        syncer.onScrobble = { [weak self] id in self?.counted.append(id) }
        return syncer
    }
}

private final class StubUploader: ScrobbleUploading, @unchecked Sendable {
    /// What the server answers for a song; nil accepts the play.
    @MainActor var failure: (PendingPlay) -> Error? = { _ in nil }
    @MainActor var accepted: [PendingPlay] = []

    @MainActor func upload(_ play: PendingPlay) async throws {
        if let error = failure(play) { throw error }
        accepted.append(play)
    }
}
