import XCTest
@testable import VerodromeKit

/// Two devices, one stored queue: what gets saved, what gets offered, and above all what
/// must never be overwritten.
@MainActor
final class RemoteQueueSyncTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "RemoteQueueSyncTests"
    private var server: FakeServer!

    override func setUp() async throws {
        useIdsWithoutAccounts()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        server = FakeServer()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: - Saving

    /// Opening the app restores its own old queue. Saving that would destroy the queue the
    /// other device just left.
    func testOpeningAndLeavingTheAppSavesNothing() async {
        let device = makeDevice(["a", "b"])
        device.sync.queueChanged()
        device.sync.playbackChanged(isPlaying: false)
        await device.sync.saveNow()
        await settle()
        XCTAssertEqual(server.saves, [])
    }

    func testPlayingSavesTheQueue() async {
        let device = makeDevice(["a", "b", "c"], index: 1)
        device.play(at: 12.5)
        await settle()
        XCTAssertEqual(server.saves, [PlayQueueSnapshot(songIds: ["a", "b", "c"], currentIndex: 1, positionMs: 12_500)])
    }

    func testABurstOfChangesIsOneSave() async {
        let device = makeDevice(["a", "b"])
        device.play()
        for _ in 0..<10 { device.sync.queueChanged() }
        await settle()
        XCTAssertEqual(server.saves.count, 1)
    }

    func testPositionIsSavedWhileATrackPlaysOn() async {
        let device = makeDevice(["a"], timing: .init(settle: .milliseconds(5), whilePlaying: .milliseconds(20), minimumCheckGap: 0))
        device.play()
        for second in 1...10 {
            device.local.position = Double(second)
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(server.saves.count, 2)
    }

    /// Pausing and locking the phone is how most hand-overs start.
    func testLeavingTheAppSavesWithoutWaiting() async {
        let device = makeDevice(["a"], timing: .init(settle: .seconds(30)))
        device.play()
        device.pause(at: 40)
        await device.sync.saveNow()
        XCTAssertEqual(server.saves.map(\.positionMs), [40_000])
    }

    func testRadioLeavesTheStoredQueueAlone() async {
        let device = makeDevice([])
        device.local.items = [QueueItem(playableId: "r", kind: .radio, title: "Station")]
        device.play()
        await settle()
        XCTAssertEqual(server.saves, [])
    }

    func testOnlySongsAreSentAndTheIndexFollows() {
        let items = [
            QueueItem(playableId: "p", kind: .podcastEpisode, title: "Episode"),
            QueueItem(playableId: "a", title: "A"),
            QueueItem(playableId: "b", title: "B"),
        ]
        let snapshot = RemoteQueueSync.snapshot(of: .init(items: items, currentIndex: 2, position: 0, isPlaying: true, contextGeneration: 1))
        XCTAssertEqual(snapshot, PlayQueueSnapshot(songIds: ["a", "b"], currentIndex: 1, positionMs: 0))
    }

    func testLongQueuesKeepTheSongsAroundThePlayingOne() {
        let ids = (0..<2000).map(String.init)
        for index in [0, 10, 700, 1999] {
            let window = PlayQueueSnapshot(songIds: ids, currentIndex: index, positionMs: 7).windowed(limit: 500, behind: 50)
            XCTAssertEqual(window.songIds.count, 500)
            XCTAssertEqual(window.songIds[window.currentIndex], ids[index])
            XCTAssertEqual(window.positionMs, 7)
        }
    }

    // MARK: - Handing over

    func testAQueueMovesToTheOtherDeviceAndBack() async throws {
        let phone = makeDevice(["a", "b", "c"], account: "phone")
        let pad = makeDevice(["x"], account: "pad")
        phone.play()
        await settle()
        phone.local.currentIndex = 1
        phone.pause(at: 61)
        await settle()

        await pad.sync.check()
        let offer = try XCTUnwrap(pad.sync.offer)
        XCTAssertEqual(offer.song.id, "b")
        XCTAssertEqual(offer.position, 61)
        XCTAssertNil(offer.otherAppName)
        XCTAssertEqual(pad.local.items.map(\.playableId), ["x"], "an offer changes nothing by itself")

        await pad.sync.acceptOffer()
        XCTAssertNil(pad.sync.offer)
        XCTAssertEqual(pad.local.items.map(\.playableId), ["a", "b", "c"])
        XCTAssertEqual(pad.local.currentIndex, 1)
        XCTAssertEqual(pad.local.position, 61)
        pad.pause(at: 90)
        await settle()

        await phone.sync.check()
        XCTAssertEqual(phone.sync.offer?.position, 90)
    }

    /// The phone was paused, the iPad took over, and the phone is only opened and closed.
    func testAPausedDeviceDoesNotTakeTheQueueBack() async {
        let phone = makeDevice(["a"], account: "phone")
        phone.play()
        phone.pause(at: 10)
        await settle()
        server.stored = remote(["x", "y"], position: 5000)
        let saved = server.saves.count

        phone.local.position = 10.02
        await phone.sync.saveNow()
        XCTAssertEqual(server.saves.count, saved, "a paused clock settling is not a change")

        await phone.sync.check()
        XCTAssertNotNil(phone.sync.offer)
        phone.sync.queueChanged()
        await phone.sync.saveNow()
        await settle()
        XCTAssertEqual(server.saves.count, saved, "the other device has taken over")
        XCTAssertEqual(server.stored?.songs.map(\.id), ["x", "y"])
    }

    func testOwnQueueIsNotOffered() async {
        let device = makeDevice(["a", "b"])
        device.play()
        device.pause(at: 30)
        await settle()
        // Relaunched: the stored position is a few seconds behind what was saved.
        let relaunched = makeDevice(["other"])
        await relaunched.sync.check()
        XCTAssertNil(relaunched.sync.offer)
    }

    func testNothingIsOfferedWhilePlaying() async {
        server.stored = remote(["x"])
        let device = makeDevice(["a"])
        device.local.isPlaying = true
        await device.sync.check()
        XCTAssertNil(device.sync.offer)
    }

    func testPlayingSomethingElseWithdrawsTheOffer() async {
        server.stored = remote(["x"])
        let device = makeDevice(["a"])
        await device.sync.check()
        XCTAssertNotNil(device.sync.offer)
        device.play()
        XCTAssertNil(device.sync.offer)
    }

    func testAlmostFinishedSongStartsOver() async {
        server.stored = remote(["x"], position: 199_000)
        let device = makeDevice([])
        await device.sync.check()
        await device.sync.acceptOffer()
        XCTAssertEqual(device.local.position, 0)
    }

    func testAnotherAppIsNamed() async {
        server.stored = remote(["x"], by: "Feishin")
        let device = makeDevice([])
        await device.sync.check()
        XCTAssertEqual(device.sync.offer?.otherAppName, "Feishin")
    }

    // MARK: - Deciding

    func testDismissedQueueStaysAwayForAWhile() async {
        let start = Date()
        server.stored = remote(["x"], changed: start)
        let device = makeDevice(["a"], timing: .init(minimumCheckGap: 0))
        await device.sync.check()
        device.sync.dismissOffer()

        server.stored?.changed = start.addingTimeInterval(20 * 60)
        await device.sync.check()
        XCTAssertNil(device.sync.offer)

        server.stored?.changed = start.addingTimeInterval(40 * 60)
        await device.sync.check()
        XCTAssertNotNil(device.sync.offer)
    }

    func testDismissingOneQueueDoesNotHideTheNext() async {
        server.stored = remote(["x"])
        let device = makeDevice(["a"])
        await device.sync.check()
        device.sync.dismissOffer()

        server.stored = remote(["y"])
        await device.sync.check()
        XCTAssertEqual(device.sync.offer?.song.id, "y")
    }

    func testForgottenQueuesAndTheSamePlaceAreNotOffered() {
        let now = Date()
        let local = RemoteQueueSync.LocalQueue(
            items: [QueueItem(playableId: "x", title: "X")], currentIndex: 0, position: 3, isPlaying: false, contextGeneration: 0
        )
        func decide(_ remote: RemotePlayQueue?, _ local: RemoteQueueSync.LocalQueue?) -> RemoteQueueSync.Decision {
            RemoteQueueSync.decide(remote: remote, local: local, memory: .init(), now: now)
        }
        XCTAssertEqual(decide(remote(["x"], changed: now.addingTimeInterval(-8 * 86_400)), nil), .nothing)
        XCTAssertEqual(decide(remote(["x"], changed: now.addingTimeInterval(-6 * 86_400)), nil), .offer)
        XCTAssertEqual(decide(remote(["x", "y"], position: 1000), local), .nothing)
        XCTAssertEqual(decide(remote(["x", "y"], position: 60_000), local), .offer)
        XCTAssertEqual(decide(nil, local), .nothing)
    }

    /// Listened offline after the other device was last heard from: this is the newest
    /// queue, so it goes up instead of the old one coming down.
    func testOfflineListeningIsSavedLater() async {
        server.stored = remote(["x"], changed: Date().addingTimeInterval(-3600))
        server.failure = LibrarySyncerError.offline
        let device = makeDevice(["a", "b"])
        device.play()
        device.pause(at: 20)
        await settle()

        server.failure = nil
        let relaunched = makeDevice(["a", "b"])
        relaunched.local.position = 20
        await relaunched.sync.check()
        XCTAssertNil(relaunched.sync.offer)
        XCTAssertEqual(server.saves.last?.songIds, ["a", "b"])
    }

    // MARK: - Turning it off, and other accounts

    func testSwitchedOffDoesNothing() async {
        server.stored = remote(["x"])
        let device = makeDevice(["a"])
        device.isEnabled = false
        await device.sync.check()
        device.play()
        await settle()
        XCTAssertNil(device.sync.offer)
        XCTAssertEqual(server.saves, [])
        XCTAssertEqual(server.fetches, 0)
    }

    /// Adding an account leaves the last account's music playing. Its ids mean nothing to
    /// the new one.
    func testTheLastAccountsQueueIsNotSavedToTheNext() async {
        let device = makeDevice(["a"])
        device.play()
        device.sync.accountWillChange()
        device.account = "next"
        device.pause(at: 5)
        device.play()
        await settle()
        XCTAssertEqual(server.saves, [])

        device.local.items = [QueueItem(playableId: "new", title: "New")]
        device.local.contextGeneration += 1
        device.sync.queueChanged()
        await settle()
        XCTAssertEqual(server.saves.map(\.songIds), [["new"]])
    }

    func testAServerWithoutTheCallIsLeftAlone() async {
        server.failure = BackendApiError.notImplemented
        let device = makeDevice(["a"])
        device.play()
        await settle()
        server.failure = nil
        device.pause(at: 9)
        await settle()
        XCTAssertEqual(server.saves, [])
    }

    func testAFailedSaveIsTriedAgain() async {
        server.failure = BackendApiError.http(status: 502, message: "bad gateway")
        let device = makeDevice(["a"])
        device.play()
        await settle()
        device.pause(at: 9)
        server.failure = nil
        await settle()
        XCTAssertEqual(server.saves.map(\.positionMs), [9000])
    }

    // MARK: - Helpers

    private func settle() async { try? await Task.sleep(for: .milliseconds(80)) }

    private func remote(
        _ ids: [String], position: Int = 0, changed: Date? = Date(), by app: String = "Verodrome"
    ) -> RemotePlayQueue {
        RemotePlayQueue(
            songs: ids.map { IngestSong(id: $0, title: $0.uppercased(), duration: 200) },
            currentIndex: 0, positionMs: position, changed: changed, changedBy: app
        )
    }

    private func makeDevice(
        _ ids: [String], index: Int = 0, account: String = "account",
        timing: RemoteQueueSync.Timing = .init(settle: .milliseconds(5), minimumCheckGap: 0)
    ) -> Device {
        Device(
            items: ids.map { QueueItem(playableId: $0, title: $0) }, index: index, account: account,
            server: server, sync: RemoteQueueSync(defaults: defaults, timing: timing)
        )
    }

    @MainActor
    private final class Device {
        var local: RemoteQueueSync.LocalQueue
        var account: String
        var isEnabled = true
        let sync: RemoteQueueSync

        init(items: [QueueItem], index: Int, account: String, server: FakeServer, sync: RemoteQueueSync) {
            local = .init(items: items, currentIndex: index, position: 0, isPlaying: false, contextGeneration: 1)
            self.account = account
            self.sync = sync
            sync.attach(.init(
                isEnabled: { [unowned self] in isEnabled },
                accountKey: { [unowned self] in self.account },
                localQueue: { [unowned self] in local },
                provider: { server },
                play: { [unowned self] items, index, position in
                    local.items = items
                    local.currentIndex = index
                    local.contextGeneration += 1
                    play(at: position)
                }
            ))
        }

        func play(at position: TimeInterval = 0) {
            local.position = position
            local.isPlaying = true
            sync.playbackChanged(isPlaying: true)
        }

        func pause(at position: TimeInterval) {
            local.position = position
            local.isPlaying = false
            sync.playbackChanged(isPlaying: false)
        }
    }

    private final class FakeServer: PlayQueueSyncing, @unchecked Sendable {
        var stored: RemotePlayQueue?
        var saves: [PlayQueueSnapshot] = []
        var fetches = 0
        var failure: Error?

        func savePlayQueue(_ snapshot: PlayQueueSnapshot) async throws -> PlayQueueSnapshot {
            if let failure { throw failure }
            saves.append(snapshot)
            stored = RemotePlayQueue(
                songs: snapshot.songIds.map { IngestSong(id: $0, title: $0, duration: 200) },
                currentIndex: snapshot.currentIndex, positionMs: snapshot.positionMs, changed: Date(), changedBy: "Verodrome"
            )
            return snapshot
        }

        func fetchPlayQueue() async throws -> RemotePlayQueue? {
            fetches += 1
            if let failure { throw failure }
            return stored
        }
    }
}
