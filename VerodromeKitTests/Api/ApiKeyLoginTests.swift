import XCTest
@testable import VerodromeKit

/// Signing in with a Navidrome API key (OpenSubsonic `apiKeyAuthentication`).
final class ApiKeyLoginTests: XCTestCase {
    private static let key = "nds_0123456789abcdefABCDEF"

    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testRecognisesNavidromeKeysOnly() {
        XCTAssertTrue(LoginCredentials.isApiKey(Self.key))
        XCTAssertFalse(LoginCredentials.isApiKey("nds_short"))
        XCTAssertFalse(LoginCredentials.isApiKey(Self.key + "x"))
        XCTAssertFalse(LoginCredentials.isApiKey("nds_0123456789abcdefABCDE!"))
        XCTAssertFalse(LoginCredentials.isApiKey("my nds_0123456789abcdefABCDEF"))
        XCTAssertFalse(LoginCredentials.isApiKey(""))
    }

    func testUsernameIsOnlyOptionalWithAKey() {
        XCTAssertNotNil(LoginCredentials(serverURLString: "music.test", username: "", password: Self.key))
        XCTAssertNil(LoginCredentials(serverURLString: "music.test", username: "", password: "hunter2"))
    }

    /// Any of `u`, `t`, `s` or `p` next to a key is error 43 on the server.
    func testKeyIsSentAloneAndNamesTheUser() async throws {
        let log = RequestLog()
        let proxy = makeProxy(log) { method, _ in
            method == "tokenInfo" ? .ok(#"<tokenInfo username="Vera"/>"#) : .ok("")
        }
        let info = try await proxy.login(credentials: credentials(username: "someone-else"))

        XCTAssertEqual(info.username, "Vera")
        XCTAssertEqual(info.name, "navidrome")
        XCTAssertEqual(proxy.apiType, .subsonic)
        XCTAssertTrue(proxy.isAuthenticated)
        XCTAssertEqual(log.methods, ["ping", "tokenInfo"])
        for query in log.queries {
            XCTAssertEqual(query["apiKey"], Self.key)
            XCTAssertEqual(query["c"], "Verodrome")
            for name in ["u", "t", "s", "p"] {
                XCTAssertNil(query[name], "\(name) must not go out with a key")
            }
        }
    }

    func testStreamURLCarriesTheKey() async throws {
        let proxy = makeProxy(RequestLog()) { method, _ in
            method == "tokenInfo" ? .ok(#"<tokenInfo username="vera"/>"#) : .ok("")
        }
        _ = try await proxy.login(credentials: credentials())
        let url = try XCTUnwrap(proxy.generateStreamURL(
            for: PlayableRef(id: "s1", title: "One"), maxBitrate: nil, format: nil
        ))
        let query = RequestLog.query(of: url)
        XCTAssertEqual(query["apiKey"], Self.key)
        XCTAssertNil(query["u"])
    }

    /// Trying the password dialects after "invalid key" can't succeed, and each miss counts
    /// toward the server's failed-login block.
    func testRevokedKeyStopsAtTheFirstAnswer() async {
        let log = RequestLog()
        let proxy = makeProxy(log) { _, _ in .failed(code: 44, message: "Invalid API key") }
        do {
            _ = try await proxy.login(credentials: credentials(username: "vera"))
            XCTFail("a revoked key must not sign in")
        } catch {
            XCTAssertTrue(CredentialFailure.matches(error))
            XCTAssertEqual(error.localizedDescription, "Server error 44: Invalid API key")
        }
        XCTAssertEqual(log.methods, ["ping"])
        XCTAssertFalse(proxy.isAuthenticated)
    }

    func testServerWithoutKeySupportSaysSoWhenThereIsNoUsername() async {
        let proxy = makeProxy(RequestLog()) { _, _ in .failed(code: 10, message: "missing parameter: 'u'") }
        do {
            _ = try await proxy.login(credentials: credentials())
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not accept API keys"), error.localizedDescription)
        }
    }

    func testKeyFallsBackToThePasswordFieldWhenTheServerWantsAUsername() async throws {
        let proxy = makeProxy(RequestLog()) { _, query in
            query["p"] == Self.key ? .ok("") : .failed(code: query["u"] == nil ? 10 : 40, message: "no")
        }
        _ = try await proxy.login(credentials: credentials(username: "vera", preferring: .subsonic))
        XCTAssertEqual(proxy.apiType, .subsonicLegacy)
    }

    /// `/auth/login` only takes the account password and answers a key with 401. That used
    /// to reach the app as "credentials rejected" and sign the account out mid-sync.
    func testBulkSongSyncNeverSendsAKeyToTheNativeApi() async throws {
        let log = RequestLog()
        let proxy = makeProxy(log) { method, _ in
            method == "tokenInfo" ? .ok(#"<tokenInfo username="vera"/>"#) : .ok("")
        }
        _ = try await proxy.login(credentials: credentials())
        let storage = PersistentStorage(inMemory: true)
        let syncer = proxy.createLibrarySyncer(ingestor: SwiftDataLibraryIngester(
            modelContainer: storage.container,
            accountInfo: AccountInfo(serverURL: "https://music.test", username: "vera"),
            apiType: .subsonic
        ))
        try await syncer.syncAllSongs { _ in }
        XCTAssertTrue(log.methods.contains("getAlbumList2"))
        XCTAssertFalse(log.methods.contains("login"))
    }

    func testInvalidKeyCountsAsRejectedCredentials() {
        XCTAssertTrue(CredentialFailure.matches(XmlParseError.serverError(code: 44, message: "Invalid API key")))
        XCTAssertFalse(CredentialFailure.matches(XmlParseError.serverError(code: 43, message: "Conflicting")))
    }

    // MARK: - Helpers

    private enum Reply {
        case ok(String)
        case failed(code: Int, message: String)
    }

    private func credentials(username: String = "", preferring type: BackendApiType? = nil) -> LoginCredentials {
        LoginCredentials(
            serverURL: URL(string: "https://music.test")!,
            username: username,
            password: Self.key,
            preferredApiType: type
        )
    }

    private func makeProxy(
        _ log: RequestLog,
        reply: @escaping (_ method: String, _ query: [String: String]) -> Reply
    ) -> BackendProxy {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.handler = { request in
            let url = request.url!
            log.add(url)
            let attributes = #"xmlns="http://subsonic.org/restapi" version="1.16.1" type="navidrome" serverVersion="0.66.0""#
            let xml: String
            switch reply(RequestLog.method(of: url), RequestLog.query(of: url)) {
            case .ok(let body):
                xml = "<subsonic-response \(attributes) status=\"ok\">\(body)</subsonic-response>"
            case .failed(let code, let message):
                xml = "<subsonic-response \(attributes) status=\"failed\"><error code=\"\(code)\" message=\"\(message)\"/></subsonic-response>"
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(xml.utf8))
        }
        return BackendProxy(configuration: config)
    }

    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []

        func add(_ url: URL) {
            lock.withLock { urls.append(url) }
        }

        var methods: [String] { lock.withLock { urls.map(Self.method) } }
        var queries: [[String: String]] { lock.withLock { urls.map(Self.query) } }

        static func method(of url: URL) -> String {
            url.deletingPathExtension().lastPathComponent
        }

        static func query(of url: URL) -> [String: String] {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
        }
    }
}
