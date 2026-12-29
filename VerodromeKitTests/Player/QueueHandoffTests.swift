import AVFoundation
import XCTest
@testable import VerodromeKit

/// The engine gets the next track ahead of time and starts it by itself. It can't give one up
/// that it has begun reading, so a queue edit in the last seconds of a song used to leave the
/// old next track playing under the current song's title. Runs the real engine on short files.
@MainActor
final class QueueHandoffTests: XCTestCase {
    private final class Files: PlayableFileCaching, @unchecked Sendable {
        let folder: URL
        let missing: Set<String>
        init(_ folder: URL, missing: Set<String> = []) { self.folder = folder; self.missing = missing }
        func fileURL(forPlayableId id: String, kind: PlayableRef.Kind) -> URL? {
            missing.contains(id) ? nil : folder.appendingPathComponent("\(id).wav")
        }
        func storePlayable(id: String, kind: PlayableRef.Kind, from temporaryURL: URL, reason: CacheReason) throws -> URL { temporaryURL }
        func deletePlayable(id: String, kind: PlayableRef.Kind) throws {}
        func totalPlayableCacheSize() -> Int64 { 0 }
        func touchPlayable(id: String, kind: PlayableRef.Kind, reason: CacheReason?) {}
        func cacheReason(forPlayableId id: String, kind: PlayableRef.Kind) -> CacheReason { .none }
        func isUserPinned(id: String, kind: PlayableRef.Kind) -> Bool { false }
        func cachedPlayableIds(reason: CacheReason?) -> [(id: String, kind: PlayableRef.Kind, touched: Date, generation: Int)] { [] }
        func setQueueGeneration(id: String, kind: PlayableRef.Kind, generation: Int) {}
    }

    /// Takes a while to say where a song is, like a server that has to be signed in to again.
    private final class SlowAddresses: StreamURLProviding, @unchecked Sendable {
        let folder: URL
        init(_ folder: URL) { self.folder = folder }
        func streamURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL {
            try await Task.sleep(nanoseconds: 400_000_000)
            return folder.appendingPathComponent("\(id).wav")
        }
        func downloadURL(forPlayableId id: String, maxBitrate: Int?, format: StreamFormat) async throws -> URL { throw BackendError.invalidURL }
        func artworkURL(forArtId artId: String, kind: ArtworkKind, size: Int?) async throws -> URL { throw BackendError.invalidURL }
    }

    /// Each song has its own length, which is how a test can tell what the engine is playing.
    private static let lengths: [String: Double] = ["a": 4, "b": 5, "c": 6, "d": 7, "long": 30]

    private var folder: URL!
    private var player: AudioPlayer!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("QueueHandoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (id, seconds) in Self.lengths {
            let file = try AVAudioFile(forWriting: folder.appendingPathComponent("\(id).wav"), settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            ])
            let frames = AVAudioFrameCount(44_100 * seconds)
            let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            silence.frameLength = frames
            try file.write(from: silence)
        }
    }

    /// AudioStreaming frees its buffers along with a player, while the simulator may still be
    /// asking for sound: about one run in thirty crashed there. The app has a single player,
    /// for as long as it runs.
    private static var retired: [BackendAudioPlayer] = []

    override func tearDown() async throws {
        player?.stop()
        if let player { Self.retired.append(player.backend) }
        player = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func song(_ id: String) -> QueueItem {
        QueueItem(playableId: id, title: id, duration: Self.lengths[id] ?? 0)
    }

    /// Plays `ids` and returns once the engine is holding the second one.
    private func start(_ ids: [String], _ change: (inout UserSettings) -> Void = { _ in }) async {
        var user = UserSettings()
        change(&user)
        let settings = user
        let backend = BackendAudioPlayer(urlProvider: DownloadManagerTests.HeldURLProvider(), cache: Files(folder))
        player = AudioPlayer(queueHandler: PlayQueueHandler(), backend: backend, settings: { settings })
        player.queueHandler.replaceContext(with: ids.map(song), startAt: 0)
        await player.playCurrent()
        await wait("the next song to be handed over") { self.player.backend.hasPendingNext }
    }

    /// Like `start`, for queues where nothing is handed over ahead of time.
    private func startAlone(_ ids: [String]) async {
        let backend = BackendAudioPlayer(urlProvider: DownloadManagerTests.HeldURLProvider(), cache: Files(folder))
        player = AudioPlayer(queueHandler: PlayQueueHandler(), backend: backend, settings: { UserSettings() })
        player.queueHandler.replaceContext(with: ids.map(song), startAt: 0)
        await player.playCurrent()
        await wait("the first song to play") { backend.currentTime > 0 }
    }

    private func wait(_ what: String, timeout: TimeInterval = 10, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The song on screen, in the queue and in the engine is `id`, and it is running.
    private func assertPlaying(_ id: String, line: UInt = #line) async {
        await wait("\(id) to play") {
            self.player.backend.currentTime > 0.2 && abs(self.player.backend.duration - Self.lengths[id]!) < 0.2
        }
        XCTAssertEqual(player.nowPlaying?.playableId, id, line: line)
        XCTAssertEqual(player.queueHandler.currentItem?.playableId, id, line: line)
        XCTAssertTrue(player.backend.isPlaying, line: line)
    }

    private func waitForNextSong(after id: String) async {
        await wait("\(id) to end") { self.player.nowPlaying?.playableId != id }
    }

    /// The engine still has the previous song then, and took the jump for that one.
    func testAJumpWhileTheSongIsLookedUpCounts() async {
        let backend = BackendAudioPlayer(urlProvider: SlowAddresses(folder), cache: Files(folder, missing: ["long"]))
        player = AudioPlayer(queueHandler: PlayQueueHandler(), backend: backend, settings: { UserSettings() })
        player.queueHandler.replaceContext(with: [song("a")], startAt: 0)
        await player.playCurrent()
        await wait("the first song to play") { backend.currentTime > 0.3 }
        player.queueHandler.replaceContext(with: [song("long")], startAt: 0)
        let start = Task { await player.playCurrent() }
        try? await Task.sleep(nanoseconds: 150_000_000)
        backend.seek(to: 20)
        XCTAssertEqual(backend.currentTime, 20)
        await start.value
        await wait("the song to go on from there") { backend.currentTime > 20.3 }
        XCTAssertLessThan(backend.currentTime, 25)
        XCTAssertEqual(backend.duration, 30, accuracy: 0.2)

        // The next one starts at its beginning again.
        player.queueHandler.replaceContext(with: [song("d")], startAt: 0)
        await player.playCurrent()
        await wait("the last song to play") { backend.currentTime > 0.1 && backend.currentTime < 5 }
        await assertPlaying("d")
    }

    func testAnUntouchedQueueMovesOn() async {
        await start(["a", "b"])
        await waitForNextSong(after: "a")
        await assertPlaying("b")
    }

    func testASongAddedNearTheEndPlaysNext() async {
        await start(["a", "b"])
        player.queueHandler.enqueueEphemeral([song("c")])
        await waitForNextSong(after: "a")
        await assertPlaying("c")
    }

    /// Closer to the end than it takes to hand over another track.
    func testASongAddedAtTheVeryEndPlaysNext() async {
        await start(["a", "b"])
        await wait("the last moments") { self.player.backend.currentTime > 3.7 }
        player.queueHandler.enqueueEphemeral([song("c")])
        await waitForNextSong(after: "a")
        await assertPlaying("c")
    }

    /// Taken back too late and then put back, the engine still has it. A second copy would
    /// play it twice.
    func testAnEditThatIsUndonePlaysTheNextSongOnce() async throws {
        await start(["a", "b", "d"])
        player.queueHandler.enqueueEphemeral([song("c")])
        try await Task.sleep(for: .milliseconds(700))
        player.queueHandler.removeUserQueued(at: IndexSet(integer: 0))
        XCTAssertEqual(player.queueHandler.activeQueue.map(\.playableId), ["a", "b", "d"])
        await waitForNextSong(after: "a")
        await assertPlaying("b")
        await waitForNextSong(after: "b")
        await assertPlaying("d")
    }

    func testRepeatOneTurnedOnNearTheEndRepeatsTheSong() async throws {
        await start(["a", "b"])
        player.queueHandler.setRepeat(.one)
        player.applyRepeatMode(.one)
        await wait("the song to end") { self.player.backend.currentTime > 3.5 }
        await wait("the song to start over") { self.player.backend.currentTime < 2 }
        await assertPlaying("a")
    }

    func testASongAddedDuringACrossfadePlaysNext() async {
        await start(["a", "b"]) {
            $0.crossfadeEnabled = true
            $0.crossfadeDurationSeconds = 2
        }
        await wait("the fade") { self.player.backend.currentTime > 2.3 }
        player.queueHandler.enqueueEphemeral([song("c")])
        await waitForNextSong(after: "a")
        await assertPlaying("c")
    }

    /// The engine takes one song to be the track that is already playing, and the queue used
    /// to stay on the first of the two for good.
    func testTheSameSongTwiceInARowPlaysTwiceAndMovesOn() async throws {
        await startAlone(["a", "a", "b"])
        let first = player.nowPlaying?.entryId
        await wait("the second copy") { self.player.nowPlaying?.entryId != first }
        await assertPlaying("a")
        XCTAssertEqual(player.queueHandler.currentIndex, 1)
        await waitForNextSong(after: "a")
        await assertPlaying("b")
    }

    /// Repeat All goes back to the first row, not to the radio that would follow the last.
    func testRepeatAllWithRadioGoesBackToTheTop() async throws {
        await startAlone(["a", "b"])
        var tail = song("c")
        tail.isRadioContinuation = true
        player.queueHandler.appendContext([tail])
        player.queueHandler.setRepeat(.all)
        player.applyRepeatMode(.all)
        await waitForNextSong(after: "a")
        await assertPlaying("b")
        await waitForNextSong(after: "b")
        await assertPlaying("a")
    }

    /// The fade starts the next song. Going back in the current one has to call that off.
    func testScrubbingBackDuringACrossfadeStaysOnTheSong() async throws {
        await start(["a", "b"]) {
            $0.crossfadeEnabled = true
            $0.crossfadeDurationSeconds = 2
        }
        await wait("the fade") { self.player.backend.currentTime > 2.4 }
        player.backend.seek(to: 0.5)
        try await Task.sleep(for: .milliseconds(1500))
        await assertPlaying("a")
        await waitForNextSong(after: "a")
        await assertPlaying("b")
    }

    /// Skipping while the next song was being read already left the engine asleep about one
    /// time in six, with no sound until the stall timer gave up.
    func testSkippingNearTheEndAlwaysStartsTheNewSong() async throws {
        let backend = BackendAudioPlayer(urlProvider: DownloadManagerTests.HeldURLProvider(), cache: Files(folder))
        defer {
            backend.stop()
            Self.retired.append(backend)
        }
        for round in 1...12 {
            try await backend.play(item: song("a"), maxBitrate: nil, format: .original)
            try await Task.sleep(for: .milliseconds(500))
            await backend.preloadNext(item: song("long"), maxBitrate: nil, format: .original)
            try await Task.sleep(for: .milliseconds(200))
            try await backend.play(item: song("d"), maxBitrate: nil, format: .original)
            await wait("skip \(round) to start", timeout: 3) { backend.currentTime > 0 }
        }
    }
}
