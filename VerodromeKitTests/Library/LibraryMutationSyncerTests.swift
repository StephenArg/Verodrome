import SwiftData
import XCTest
@testable import VerodromeKit

/// Sends queued edits to a stand-in Subsonic server. An edit may only leave the queue once the
/// server has taken it or turned it down.
@MainActor
final class LibraryMutationSyncerTests: XCTestCase {
    /// One playlist, `p1`, and the songs that were starred.
    private final class FakeServer: URLProtocol {
        enum Trouble {
            case unreachable
            case status(Int)
            case refused(code: Int)
            /// Does what it is asked, but the answer never arrives.
            case answerLost
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var _playlist: [String] = []
        nonisolated(unsafe) private static var _calls: [String] = []
        nonisolated(unsafe) private static var _trouble: Trouble?

        static var playlist: [String] {
            get { lock.withLock { _playlist } }
            set { lock.withLock { _playlist = newValue } }
        }
        static var calls: [String] { lock.withLock { _calls } }
        static var trouble: Trouble? {
            get { lock.withLock { _trouble } }
            set { lock.withLock { _trouble = newValue } }
        }
        static func reset() {
            lock.withLock { _playlist = []; _calls = []; _trouble = nil }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let url = request.url!
            let method = url.deletingPathExtension().lastPathComponent
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func values(_ name: String) -> [String] { items.filter { $0.name == name }.compactMap(\.value) }

            var status = 200
            var body = #"<subsonic-response status="ok" version="1.16.1">"#
            switch Self.trouble {
            case .unreachable:
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            case .status(let code):
                status = code
            case .refused(let code):
                body = #"<subsonic-response status="failed" version="1.16.1"><error code="\#(code)" message="no"/>"#
            case .answerLost, nil:
                Self.lock.withLock {
                    switch method {
                    case "updatePlaylist":
                        for index in values("songIndexToRemove").compactMap(Int.init).sorted(by: >) {
                            Self._playlist.remove(at: index)
                        }
                        Self._playlist += values("songIdToAdd")
                        Self._calls.append("remove \(values("songIndexToRemove")) add \(values("songIdToAdd"))")
                    case "star", "unstar":
                        Self._calls.append("\(method) \(values("id").joined())")
                    case "getPlaylist":
                        let entries = Self._playlist.map { #"<entry id="\#($0)" title="\#($0)"/>"# }.joined()
                        body += #"<playlist id="p1" name="Mix" songCount="\#(Self._playlist.count)">\#(entries)</playlist>"#
                    default:
                        break
                    }
                }
                if case .answerLost = Self.trouble, method == "updatePlaylist" {
                    client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                    return
                }
            }
            body += "</subsonic-response>"
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "text/xml"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private var directory: URL!
    private var storage: PersistentStorage!
    private var outbox: LibraryMutationOutbox!
    private var syncer: LibraryMutationSyncer!

    override func setUp() async throws {
        FakeServer.reset()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MutationSyncer-\(UUID().uuidString)")
        outbox = LibraryMutationOutbox(directory: directory, accountKey: "account")
        storage = PersistentStorage(inMemory: true)
        syncer = makeSyncer(retryDelay: .seconds(60))
    }

    override func tearDown() async throws {
        syncer = nil
        FakeServer.reset()
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeSyncer(retryDelay: Duration) -> LibraryMutationSyncer {
        let info = AccountInfo(serverURL: "https://music.test", username: "vera")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        let library = SubsonicLibrarySyncer(
            server: SubsonicServerApi(baseURL: URL(string: "https://music.test")!, configuration: configuration),
            ingestor: SwiftDataLibraryIngester(modelContainer: storage.container, accountInfo: info, apiType: .subsonic)
        )
        let repository = LibraryRepository(storage: storage)
        return LibraryMutationSyncer(
            outbox: outbox,
            retryDelay: retryDelay,
            isOfflineMode: { false },
            syncerProvider: { library },
            repositoryProvider: { repository },
            accountProvider: { try? repository.getOrCreateAccount(info: info, apiType: .subsonic) }
        )
    }

    private let star = PendingLibraryMutation.setFavorite(entityId: "s1", type: .song, isFavorite: true)
    private let unstar = PendingLibraryMutation.setFavorite(entityId: "s1", type: .song, isFavorite: false)

    // MARK: - Keeping edits

    func testEditsAreKeptUntilTheServerAnswers() async {
        await outbox.enqueue(star)
        await outbox.enqueue(.addToPlaylist(playlistId: "p1", songIds: ["a"]))
        // Down, behind a proxy that says so, and signed out.
        for trouble in [FakeServer.Trouble.unreachable, .status(502), .status(429), .status(401), .refused(code: 40)] {
            FakeServer.trouble = trouble
            await syncer.flush()
            let left = await outbox.all()
            XCTAssertEqual(left.count, 2, "\(trouble)")
        }
        FakeServer.trouble = nil
        await syncer.flush()
        let left = await outbox.all()
        XCTAssertEqual(left, [])
        XCTAssertEqual(FakeServer.calls, ["star s1", #"remove [] add ["a"]"#])
    }

    func testAnEditTheServerTurnsDownIsDropped() async {
        await outbox.enqueue(star)
        FakeServer.trouble = .refused(code: 70)
        await syncer.flush()
        let left = await outbox.all()
        XCTAssertEqual(left, [])
    }

    func testTheServerIsTriedAgainByItself() async throws {
        syncer = makeSyncer(retryDelay: .milliseconds(20))
        await outbox.enqueue(star)
        FakeServer.trouble = .unreachable
        await syncer.flush()
        XCTAssertEqual(FakeServer.calls, [])
        FakeServer.trouble = nil
        for _ in 0..<200 where FakeServer.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(FakeServer.calls, ["star s1"])
    }

    /// The copy on the phone already lacks the song, so a refresh that fails must not be taken
    /// for a song that is gone from the server as well.
    func testARemovalIsKeptWhenThePlaylistCannotBeRefreshed() async {
        FakeServer.playlist = ["a", "b", "c"]
        await outbox.enqueue(.removeFromPlaylist(playlistId: "p1", songIds: ["b"]))
        FakeServer.trouble = .unreachable
        await syncer.flush()
        let left = await outbox.all()
        XCTAssertEqual(left.count, 1)
        FakeServer.trouble = nil
        await syncer.flush()
        XCTAssertEqual(FakeServer.playlist, ["a", "c"])
    }

    func testAnAddWhoseAnswerWasLostIsNotMadeTwice() async {
        FakeServer.playlist = ["a"]
        await outbox.enqueue(.addToPlaylist(playlistId: "p1", songIds: ["b", "c"]))
        FakeServer.trouble = .answerLost
        await syncer.flush()
        let left = await outbox.all()
        XCTAssertEqual(left.count, 1)
        FakeServer.trouble = nil
        await syncer.flush()
        XCTAssertEqual(FakeServer.playlist, ["a", "b", "c"])
        let now = await outbox.all()
        XCTAssertEqual(now, [])
    }

    // MARK: - Edits made while others are being sent

    func testTakingAnEditOffTheQueueLeavesANewerOneAlone() async {
        await outbox.enqueue(star)
        await outbox.enqueue(unstar) // replaces it, as it does while the first is on its way
        await outbox.settleFirst(star)
        let left = await outbox.all()
        XCTAssertEqual(left, [unstar])
        await outbox.settleFirst(unstar)
        let now = await outbox.all()
        XCTAssertEqual(now, [])
    }

    // MARK: - Playlist edits from a screen that is behind

    private func merge(_ dragged: [String], shown: [String], current: [String]) -> [String] {
        PlaylistOrder.merge(dragged: dragged, shown: shown, current: current, id: { $0 })
    }

    func testADragKeepsWhatChangedMeanwhile() {
        XCTAssertEqual(merge(["b", "a"], shown: ["a", "b"], current: ["a", "b"]), ["b", "a"])
        XCTAssertEqual(merge(["b", "a"], shown: ["a", "b"], current: ["a", "b", "c"]), ["b", "a", "c"])
        XCTAssertEqual(merge(["c", "b", "a"], shown: ["a", "b", "c"], current: ["a", "c"]), ["c", "a"])
        XCTAssertEqual(merge(["b", "a", "a"], shown: ["a", "b", "a"], current: ["a", "b"]), ["b", "a"])
        XCTAssertEqual(merge(["b", "a"], shown: ["a", "b"], current: ["a", "b", "a"]), ["b", "a", "a"])
        XCTAssertEqual(merge([], shown: [], current: ["a"]), ["a"])
    }

    func testARemovalFindsItsSongAgain() {
        func positions(_ positions: [Int], _ shown: [String], _ current: [String]) -> [Int] {
            PlaylistOrder.positions(of: positions, shown: shown, current: current)
        }
        XCTAssertEqual(positions([1], ["a", "b", "c"], ["a", "b", "c"]), [1])
        XCTAssertEqual(positions([1, 2], ["a", "b", "c"], ["new", "a", "b", "c"]), [2, 3])
        XCTAssertEqual(positions([0, 1], ["a", "b", "c"], ["b", "c"]), [0])
        XCTAssertEqual(positions([2], ["a", "b", "a"], ["b", "a", "x", "a"]), [3])
        XCTAssertEqual(positions([9], ["a"], ["b", "a"]), [])
    }
}
