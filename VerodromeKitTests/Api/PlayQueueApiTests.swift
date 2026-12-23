import XCTest
@testable import VerodromeKit

/// The server calls behind picking a queue up on another device.
final class PlayQueueApiTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private static let navidrome = ["indexBasedQueue", "formPost"]

    /// The same song twice is why the index matters: an id can't say which one is playing.
    func testSavesByIndexInAPostBody() async throws {
        let log = Log()
        let api = makeApi(log, extensions: Self.navidrome)
        let sent = try await api.savePlayQueue(PlayQueueSnapshot(songIds: ["a", "b", "a"], currentIndex: 2, positionMs: 61_500))

        XCTAssertEqual(sent, PlayQueueSnapshot(songIds: ["a", "b", "a"], currentIndex: 2, positionMs: 61_500))
        let save = try XCTUnwrap(log.calls.last)
        XCTAssertEqual(save.method, "savePlayQueueByIndex")
        XCTAssertEqual(save.httpMethod, "POST")
        XCTAssertNil(save.urlQuery, "nothing may stay behind in the URL")
        XCTAssertEqual(save.values("id"), ["a", "b", "a"])
        XCTAssertEqual(save.values("currentIndex"), ["2"])
        XCTAssertEqual(save.values("position"), ["61500"])
        XCTAssertEqual(save.values("c"), ["Verodrome"])
    }

    func testClassicServerGetsTheSongIdAndAShortEnoughURL() async throws {
        let log = Log()
        let api = makeApi(log, extensions: nil)
        let ids = (0..<400).map { "song\($0)" }
        let sent = try await api.savePlayQueue(PlayQueueSnapshot(songIds: ids, currentIndex: 200, positionMs: 0))

        let save = try XCTUnwrap(log.calls.last)
        XCTAssertEqual(save.method, "savePlayQueue")
        XCTAssertEqual(save.httpMethod, "GET")
        XCTAssertEqual(save.values("current"), ["song200"])
        XCTAssertEqual(save.values("id").count, 150)
        XCTAssertEqual(sent.songIds, save.values("id"))
        XCTAssertEqual(sent.songIds[sent.currentIndex], "song200")
    }

    /// The classic call can't tell duplicates apart, so what comes back points at the first.
    func testClassicServerPointsAtTheFirstDuplicate() async throws {
        let api = makeApi(Log(), extensions: [])
        let sent = try await api.savePlayQueue(PlayQueueSnapshot(songIds: ["a", "b", "a"], currentIndex: 2, positionMs: 0))
        XCTAssertEqual(sent.currentIndex, 0)
    }

    func testExtensionsAreAskedForOnce() async throws {
        let log = Log()
        let api = makeApi(log, extensions: Self.navidrome)
        for index in 0..<3 {
            _ = try await api.savePlayQueue(PlayQueueSnapshot(songIds: ["a", "b", "c"], currentIndex: index, positionMs: 0))
        }
        XCTAssertEqual(log.calls.filter { $0.method == "getOpenSubsonicExtensions" }.count, 1)
    }

    /// Shaped like Navidrome 0.66's answer.
    func testReadsTheIndexedQueue() async throws {
        let api = makeApi(Log(), extensions: Self.navidrome, bodies: ["getPlayQueueByIndex": """
        <playQueueByIndex currentIndex="1" position="83250" username="vera" changed="2026-12-23T18:02:11.123456789Z" changedBy="Feishin">\
        <entry id="a" title="First" artist="Alpha" duration="200" coverArt="mf-a"/>\
        <entry id="a" title="First" artist="Alpha" duration="200" coverArt="mf-a"/></playQueueByIndex>
        """])
        let fetched = try await api.fetchPlayQueue()
        let queue = try XCTUnwrap(fetched)
        XCTAssertEqual(queue.songs.map(\.id), ["a", "a"])
        XCTAssertEqual(queue.currentIndex, 1)
        XCTAssertEqual(queue.positionMs, 83_250)
        XCTAssertEqual(queue.changedBy, "Feishin")
        XCTAssertEqual(try XCTUnwrap(queue.changed).timeIntervalSince1970, 1_798_048_931, accuracy: 1)
        XCTAssertEqual(queue.currentSong?.artId, "mf-a")
    }

    func testReadsTheClassicQueue() async throws {
        let api = makeApi(Log(), extensions: nil, bodies: ["getPlayQueue": """
        <playQueue current="b" position="1000" username="vera" changed="2026-12-23T18:02:11Z" changedBy="DSub">\
        <entry id="a" title="First"/><entry id="b" title="Second"/></playQueue>
        """])
        let queue = try await api.fetchPlayQueue()
        XCTAssertEqual(queue?.currentSong?.title, "Second")
    }

    func testNothingStoredIsNoQueue() async throws {
        let empty = makeApi(Log(), extensions: Self.navidrome, bodies: ["getPlayQueueByIndex": #"<playQueueByIndex username="vera" changed="0001-01-01T00:00:00Z" changedBy=""/>"#])
        let queue = try await empty.fetchPlayQueue()
        XCTAssertNil(queue)
    }

    /// A form reads a bare "+" as a space, which would break a password that has one.
    func testFormBodyKeepsPlusSigns() throws {
        var components = URLComponents(string: "https://music.test/rest/ping.view")!
        components.queryItems = [URLQueryItem(name: "p", value: "a+b c&d")]
        let request = SubsonicServerApi.formRequest(components.url!)
        XCTAssertEqual(String(data: try XCTUnwrap(request.httpBody), encoding: .utf8), "p=a%2Bb%20c%26d")
        XCTAssertEqual(request.url?.absoluteString, "https://music.test/rest/ping.view")
    }

    func testOnlyAClearAnswerMeansUnsupported() {
        XCTAssertTrue(SubsonicServerApi.meansUnsupported(BackendApiError.notImplemented))
        XCTAssertTrue(SubsonicServerApi.meansUnsupported(BackendApiError.http(status: 404, message: "")))
        XCTAssertTrue(SubsonicServerApi.meansUnsupported(XmlParseError.serverError(code: 70, message: "")))
        XCTAssertFalse(SubsonicServerApi.meansUnsupported(XmlParseError.serverError(code: 0, message: "database is locked")))
        XCTAssertFalse(SubsonicServerApi.meansUnsupported(BackendApiError.http(status: 502, message: "")))
        XCTAssertFalse(SubsonicServerApi.meansUnsupported(LibrarySyncerError.offline))
    }

    // MARK: - Helpers

    private struct Call {
        var method: String
        var httpMethod: String
        var urlQuery: String?
        var items: [URLQueryItem]
        func values(_ name: String) -> [String] { items.filter { $0.name == name }.compactMap(\.value) }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Call] = []
        var calls: [Call] { lock.withLock { stored } }
        func add(_ call: Call) { lock.withLock { stored.append(call) } }
    }

    /// `extensions` nil is a server that has never heard of OpenSubsonic.
    private func makeApi(_ log: Log, extensions: [String]?, bodies: [String: String] = [:]) -> SubsonicServerApi {
        StubURLProtocol.handler = { request in
            let url = request.url!
            let method = url.deletingPathExtension().lastPathComponent
            // URLProtocol only ever sees a body as a stream.
            let form = request.httpBodyStream.map(Self.read)
            var components = URLComponents()
            components.percentEncodedQuery = form ?? url.query(percentEncoded: true)
            log.add(Call(method: method, httpMethod: request.httpMethod ?? "", urlQuery: url.query(), items: components.queryItems ?? []))

            var status = "ok"
            var body = bodies[method] ?? ""
            if method == "getOpenSubsonicExtensions" {
                if let extensions {
                    body = extensions.map { #"<openSubsonicExtensions name="\#($0)"><versions>1</versions></openSubsonicExtensions>"# }.joined()
                } else {
                    status = "failed"
                    body = #"<error code="0" message="Unknown method"/>"#
                }
            }
            let xml = #"<subsonic-response xmlns="http://subsonic.org/restapi" status="\#(status)" version="1.16.1">\#(body)</subsonic-response>"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(xml.utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return SubsonicServerApi(baseURL: URL(string: "https://music.test")!, configuration: config)
    }

    private static func read(_ stream: InputStream) -> String {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        return String(decoding: data, as: UTF8.self)
    }
}
