import XCTest
@testable import VerodromeKit

/// Subsonic playlist mutations take *repeated* query parameters (`songIdToAdd=a&songIdToAdd=b`).
/// Indexed names like `songIdToAdd[0]` are a different key; Navidrome ignores them and still
/// returns status=ok, which is how the client used to report a successful add that never
/// landed on the server.
final class SubsonicPlaylistMutationTests: XCTestCase {
    func testPlaylistMutationQueryItemsUseRepeatedNames() {
        let items = SubsonicServerApi.queryItems(
            parameters: ["playlistId": "pl-1", "name": "Mix"],
            repeating: [
                "songIdToAdd": ["s1", "s2"],
                "songIndexToRemove": ["0"]
            ]
        )

        let grouped = Dictionary(grouping: items, by: \.name).mapValues { $0.compactMap(\.value) }
        XCTAssertEqual(grouped["playlistId"], ["pl-1"])
        XCTAssertEqual(grouped["name"], ["Mix"])
        XCTAssertEqual(grouped["songIdToAdd"], ["s1", "s2"])
        XCTAssertEqual(grouped["songIndexToRemove"], ["0"])
        XCTAssertNil(grouped["songIdToAdd[0]"])
        XCTAssertNil(grouped["songIdToAdd[1]"])
    }

    func testCreatePlaylistQueryItemsRepeatSongId() {
        let items = SubsonicServerApi.queryItems(
            parameters: ["name": "Road Trip"],
            repeating: ["songId": ["a", "b", "c"]]
        )
        let songIds = items.filter { $0.name == "songId" }.compactMap(\.value)
        XCTAssertEqual(songIds, ["a", "b", "c"])
        XCTAssertFalse(items.contains { $0.name.hasPrefix("songId[") })
    }

    // MARK: - Batching

    /// Navidrome rejects more than 10,000 query params and nginx's default request line is
    /// 8 KB, so large adds and removals have to go out in several `updatePlaylist` calls.

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testBatchesKeepOrderAndSize() {
        let items = Array(0..<320)
        let batches = SubsonicServerApi.batches(items, size: 150)
        XCTAssertEqual(batches.map(\.count), [150, 150, 20])
        XCTAssertEqual(batches.flatMap { $0 }, items)
        XCTAssertEqual(SubsonicServerApi.batches([Int](), size: 150), [])
    }

    func testLargeAddSendsOneRequestPerBatchInOrder() async throws {
        let recorder = RequestRecorder()
        let api = makeApi(recorder: recorder)
        let ids = (0..<320).map { "song-\($0)" }

        try await api.addToPlaylist(id: "pl-1", songIds: ids)

        let added = recorder.values(named: "songIdToAdd")
        XCTAssertEqual(added.map(\.count), [150, 150, 20])
        XCTAssertEqual(added.flatMap { $0 }, ids)
        XCTAssertTrue(recorder.values(named: "playlistId").allSatisfy { $0 == ["pl-1"] })
        XCTAssertTrue(recorder.paths.allSatisfy { $0.hasSuffix("/rest/updatePlaylist.view") })
    }

    func testSmallAddIsASingleRequest() async throws {
        let recorder = RequestRecorder()
        let api = makeApi(recorder: recorder)
        let ids = (0..<SubsonicServerApi.playlistWriteBatchSize).map { "song-\($0)" }

        try await api.addToPlaylist(id: "pl-1", songIds: ids)

        XCTAssertEqual(recorder.values(named: "songIdToAdd"), [ids])
    }

    /// Highest index first, so one batch never shifts the positions the next one names.
    func testRemovalsGoOutDescendingDedupedAndBatched() async throws {
        let recorder = RequestRecorder()
        let api = makeApi(recorder: recorder)
        let indexes = [3, 1, 3, 200, 0, -1] + Array(300..<600)

        try await api.removeFromPlaylist(id: "pl-1", indexes: indexes)

        let sent = recorder.values(named: "songIndexToRemove").map { $0.compactMap(Int.init) }
        XCTAssertTrue(sent.allSatisfy { $0.count <= SubsonicServerApi.playlistWriteBatchSize })
        let flat = sent.flatMap { $0 }
        XCTAssertEqual(flat, Set(indexes).filter { $0 >= 0 }.sorted(by: >))
        XCTAssertEqual(sent.count, 3)
    }

    func testFailureAfterFirstBatchReportsWhatLanded() async {
        let recorder = RequestRecorder(failOnRequest: 2)
        let api = makeApi(recorder: recorder)
        let ids = (0..<320).map { "song-\($0)" }

        do {
            try await api.addToPlaylist(id: "pl-1", songIds: ids)
            XCTFail("expected the second batch to fail")
        } catch let partial as PlaylistBatchWriteError {
            XCTAssertEqual(partial.appliedCount, 150)
            guard case XmlParseError.serverError(let code, _) = partial.underlying else {
                return XCTFail("underlying error should be the server's: \(partial.underlying)")
            }
            XCTAssertEqual(code, 0)
        } catch {
            XCTFail("expected PlaylistBatchWriteError, got \(error)")
        }
        XCTAssertEqual(recorder.paths.count, 2, "no batch is sent after a failure")
    }

    /// Nothing landed, so the caller sees exactly the error it always did.
    func testFailureOnFirstBatchThrowsTheRawError() async {
        let recorder = RequestRecorder(failOnRequest: 1)
        let api = makeApi(recorder: recorder)

        do {
            try await api.addToPlaylist(id: "pl-1", songIds: (0..<320).map { "song-\($0)" })
            XCTFail("expected the first batch to fail")
        } catch is PlaylistBatchWriteError {
            XCTFail("a first-batch failure must not be wrapped")
        } catch {
            guard case XmlParseError.serverError = error else {
                return XCTFail("expected the server error, got \(error)")
            }
        }
    }

    func testPartialFailureIsRetriableWhenItsCauseIs() {
        XCTAssertTrue(LibraryMutationSyncer.isRetriableNetworkError(
            PlaylistBatchWriteError(appliedCount: 1, underlying: URLError(.notConnectedToInternet))
        ))
        XCTAssertFalse(LibraryMutationSyncer.isRetriableNetworkError(
            PlaylistBatchWriteError(
                appliedCount: 1,
                underlying: XmlParseError.serverError(code: 50, message: "Not owner")
            )
        ))
    }

    // MARK: - Helpers

    private func makeApi(recorder: RequestRecorder) -> SubsonicServerApi {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.handler = { request in recorder.handle(request) }
        return SubsonicServerApi(baseURL: URL(string: "https://music.test")!, configuration: config)
    }

    private final class RequestRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        private let failOnRequest: Int?

        init(failOnRequest: Int? = nil) {
            self.failOnRequest = failOnRequest
        }

        func handle(_ request: URLRequest) -> (HTTPURLResponse, Data) {
            lock.lock()
            requests.append(request)
            let number = requests.count
            lock.unlock()

            let body: String
            if number == failOnRequest {
                body = """
                <subsonic-response xmlns="http://subsonic.org/restapi" status="failed" version="1.16.1">\
                <error code="0" message="Too many tracks in one request"/></subsonic-response>
                """
            } else {
                body = #"<subsonic-response xmlns="http://subsonic.org/restapi" status="ok" version="1.16.1"/>"#
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/xml"]
            )!
            return (response, Data(body.utf8))
        }

        var paths: [String] {
            lock.lock()
            defer { lock.unlock() }
            return requests.compactMap { $0.url?.path }
        }

        /// One array per request, holding every value sent under `name`, in order.
        func values(named name: String) -> [[String]] {
            lock.lock()
            defer { lock.unlock() }
            return requests.map { request in
                let items = request.url.flatMap {
                    URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems
                } ?? []
                return items.filter { $0.name == name }.compactMap(\.value)
            }
        }
    }
}
