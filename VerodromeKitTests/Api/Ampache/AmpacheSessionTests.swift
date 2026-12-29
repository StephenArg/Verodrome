import SwiftData
import XCTest
@testable import VerodromeKit

/// Signing in to Ampache, and what happens when its sessions run out.
final class AmpacheSessionTests: XCTestCase {
    private let server = FakeAmpache()

    override func setUp() {
        super.setUp()
        StubURLProtocol.handler = { [server] in server.answer($0) }
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testExpiredSessionIsRenewedAndTheCallRepeated() async throws {
        let api = try await signIn()
        server.expireSessions()
        _ = try await api.getGenres()
        XCTAssertEqual(server.handshakes, 2)
        XCTAssertTrue(api.isAuthenticated)
    }

    func testCallsThatFindOutTogetherShareOneHandshake() async throws {
        let api = try await signIn()
        server.expireSessions()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await api.getGenres() } }
            try await group.waitForAll()
        }
        XCTAssertLessThanOrEqual(server.handshakes, 3)
        XCTAssertTrue(api.isAuthenticated)
    }

    /// Ampache answers a ping whether or not the session it comes with still exists.
    func testPingRenewsASessionThatRanOut() async throws {
        let api = try await signIn()
        try await api.ping()
        XCTAssertEqual(server.handshakes, 1)
        server.expireSessions()
        try await api.ping()
        XCTAssertEqual(server.handshakes, 2)
        XCTAssertEqual(api.token, "token2")
    }

    /// Ampache 8 refuses the player's second request for a song at the stream address.
    func testOriginalsComeFromTheDownloadAddressSinceAmpache8() async throws {
        for (version, action) in [("850000", "download"), ("8.0.0", "download"), ("6.6.1", "stream"), ("790001", "stream")] {
            server.version = version
            let api = try await signIn()
            for format in [nil, .original, .raw] as [StreamFormat?] {
                let url = try XCTUnwrap(api.streamURL(for: "7", maxBitrate: nil, format: format))
                XCTAssertTrue(url.query!.contains("action=\(action)"), "\(version): \(url)")
                XCTAssertTrue(url.query!.contains("id=7"))
            }
            let transcoded = try XCTUnwrap(api.streamURL(for: "7", maxBitrate: 192, format: .mp3))
            XCTAssertTrue(transcoded.query!.contains("action=stream"), "\(version): \(transcoded)")
        }
    }

    func testFeatureSwitchedOffLeavesTheSessionAlone() async throws {
        let api = try await signIn()
        server.errors["podcasts"] = (4703, "Enable: podcast")
        let signedOut = expectation(forNotification: .credentialsRejected, object: nil)
        signedOut.isInverted = true
        do {
            _ = try await api.getPodcasts()
            XCTFail("the error should come through")
        } catch XmlParseError.serverError(let code, _) {
            XCTAssertEqual(code, 4703)
        }
        _ = try await api.getGenres()
        XCTAssertEqual(server.handshakes, 1)
        await fulfillment(of: [signedOut], timeout: 0.2)
    }

    /// Only the handshake says anything about the password.
    func testPasswordChangedOnTheServerSignsOut() async throws {
        let api = try await signIn()
        server.expireSessions()
        server.errors["handshake"] = (4701, "Received Invalid Handshake - Incorrect username or password")
        let signedOut = expectation(forNotification: .credentialsRejected, object: nil)
        do {
            _ = try await api.getGenres()
            XCTFail("a refused handshake should be reported")
        } catch { XCTAssertTrue(CredentialFailure.matches(error), "\(error)") }
        await fulfillment(of: [signedOut], timeout: 1)
        XCTAssertFalse(api.isAuthenticated)
    }

    func testWrongClockIsNotAWrongPassword() async throws {
        server.errors["handshake"] = (4701, "Received Invalid Handshake - Login failed, timestamp is out of range")
        do {
            _ = try await makeApi().handshake()
            XCTFail("the handshake was refused")
        } catch { XCTAssertFalse(CredentialFailure.matches(error), "\(error)") }
    }

    func testErrorsOfAllApiVersionsAreRead() {
        for (xml, message) in [
            (#"<root><error errorCode="4701"><errorAction><![CDATA[genres]]></errorAction><errorType><![CDATA[account]]></errorType><errorMessage><![CDATA[Session Expired]]></errorMessage></error></root>"#, "Session Expired"),
            (#"<root><error code="4701"><![CDATA[Session Expired]]></error></root>"#, "Session Expired"),
            (#"<root><error errorCode="4701"/></root>"#, "Unknown Ampache error")
        ] {
            XCTAssertThrowsError(try AmpacheParsers.checkForError(data: Data(xml.utf8))) { error in
                guard case XmlParseError.serverError(4701, message) = error else { return XCTFail("\(error)") }
            }
        }
    }

    // MARK: - Finding out what a server is

    func testAmpacheIsFoundWhateverTheAddressSays() async throws {
        for preferred in [nil, .subsonic, .ampache] as [BackendApiType?] {
            let proxy = BackendProxy(configuration: configuration)
            _ = try await proxy.login(credentials: credentials(preferred))
            XCTAssertEqual(proxy.apiType, .ampache)
        }
    }

    func testRefusedPasswordIsToldApartFromTheDialectsThatDontApply() async throws {
        server.errors["handshake"] = (4701, "Received Invalid Handshake - Incorrect username or password")
        for preferred in [nil, .ampache] as [BackendApiType?] {
            do {
                _ = try await BackendProxy(configuration: configuration).login(credentials: credentials(preferred))
                XCTFail("nothing should sign in")
            } catch { XCTAssertTrue(CredentialFailure.matches(error), "\(error)") }
        }
    }

    /// An error of the server's own must not read as a wrong password because another dialect
    /// was turned down with one.
    func testServerInTroubleDoesNotReadAsAWrongPassword() async throws {
        server.failsHandshake = true
        server.subsonicError = 40
        do {
            _ = try await BackendProxy(configuration: configuration).login(credentials: credentials(.ampache))
            XCTFail("nothing should sign in")
        } catch { XCTAssertFalse(CredentialFailure.matches(error), "\(error)") }
    }

    // MARK: - Library

    func testAllFlaggedSongsAreFetched() async throws {
        server.flaggedSongs = 1203
        let (syncer, storage) = try await makeSyncer()
        try await syncer.syncFavoriteAlbums()
        let songs = try ModelContext(storage.container).fetch(FetchDescriptor<Song>())
        XCTAssertEqual(songs.filter(\.isFavorite).count, 1203)
    }

    func testSongsDeletedOnTheServerDisappear() async throws {
        defer { RemovedSongs.shared.restore(RemovedSongs.shared.all) }
        server.songs = Array(1...1100)
        let (syncer, storage) = try await makeSyncer()
        try await syncer.syncAllSongs { _ in }
        server.songs.removeAll { $0 % 100 == 0 }
        try await syncer.syncAllSongs { _ in }
        let visible = try LibraryFilter.everything.fetch(FetchDescriptor<Song>(), in: ModelContext(storage.container))
        XCTAssertEqual(visible.count, 1089)
        XCTAssertFalse(visible.contains { $0.remoteId == "500" })
    }

    // MARK: - Helpers

    private var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    private func credentials(_ preferred: BackendApiType? = nil) -> LoginCredentials {
        LoginCredentials(
            serverURL: URL(string: "https://music.test")!, username: "vera", password: "pw", preferredApiType: preferred
        )
    }

    private func makeApi() -> AmpacheServerApi {
        let api = AmpacheServerApi(configuration: configuration)
        api.configure(credentials: credentials())
        return api
    }

    private func signIn() async throws -> AmpacheServerApi {
        let api = makeApi()
        _ = try await api.handshake()
        return api
    }

    private func makeSyncer() async throws -> (AmpacheLibrarySyncer, PersistentStorage) {
        let storage = PersistentStorage(inMemory: true)
        let ingester = SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.test", username: "vera"),
            apiType: .ampache
        )
        return (AmpacheLibrarySyncer(server: try await signIn(), ingestor: ingester), storage)
    }

    private final class FakeAmpache: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens = Set<String>()
        private var _handshakes = 0
        var handshakes: Int { lock.withLock { _handshakes } }
        var errors: [String: (code: Int, message: String)] = [:]
        var failsHandshake = false
        var version = "6.6.1"
        /// Answered to Subsonic calls instead of "not found".
        var subsonicError: Int?
        var songs: [Int] = []
        var flaggedSongs = 0

        func expireSessions() { lock.withLock { tokens = [] } }

        func answer(_ request: URLRequest) -> (HTTPURLResponse, Data) {
            let url = request.url!
            func reply(_ status: Int, _ body: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            func refuse(_ code: Int, _ message: String, status: Int = 200) -> (HTTPURLResponse, Data) {
                reply(status, #"<root><error errorCode="\#(code)"><errorMessage>\#(message)</errorMessage></error></root>"#)
            }
            guard url.path.contains("xml.server.php") else {
                guard let subsonicError else { return reply(404, "") }
                return reply(200, #"<subsonic-response status="failed" version="1.16.1"><error code="\#(subsonicError)" message="no"/></subsonic-response>"#)
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { $1 }
            let action = query["action"] ?? ""
            let limit = Int(query["limit"] ?? "") ?? 0, offset = Int(query["offset"] ?? "") ?? 0

            if action == "handshake" {
                if failsHandshake { return reply(503, "") }
                if let error = errors[action] { return refuse(error.code, error.message) }
                let token = lock.withLock {
                    _handshakes += 1
                    tokens.insert("token\(_handshakes)")
                    return "token\(_handshakes)"
                }
                return reply(200, "<root><auth>\(token)</auth><api>\(version)</api></root>")
            }
            let isLive = lock.withLock { tokens.contains(query["auth"] ?? "") }
            if action == "ping" {
                let end = isLive ? "<session_expire>2026-12-28T23:55:31+00:00</session_expire>" : ""
                return reply(200, "<root>\(end)<version>\(version)</version></root>")
            }
            guard isLive else {
                return refuse(4701, "Session Expired", status: 401)
            }
            if let error = errors[action] { return refuse(error.code, error.message) }

            func list(_ ids: [Int], flag: Bool = false) -> String {
                let page = ids.dropFirst(offset).prefix(limit).map {
                    #"<song id="\#($0)"><title>S\#($0)</title><flag>\#(flag ? 1 : 0)</flag></song>"#
                }
                return "<root><total_count>\(ids.count)</total_count>\(page.joined())</root>"
            }
            switch (action, query["type"]) {
            case ("songs", _): return reply(200, list(songs))
            case ("stats", "song"): return reply(200, list(Array(0..<flaggedSongs), flag: true))
            default: return reply(200, "<root><total_count>0</total_count></root>")
            }
        }
    }
}
