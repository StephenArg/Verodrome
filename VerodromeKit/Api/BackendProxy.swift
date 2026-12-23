import Foundation

/// Auto-detecting facade that tries Subsonic (token), Ampache, and Subsonic legacy auth,
/// with API key auth ahead of them when the secret is a key.
public final class BackendProxy: BackendApi, @unchecked Sendable {
    private let ampache: AmpacheApi
    private let subsonicToken: SubsonicApi
    private let subsonicLegacy: SubsonicApi
    private let subsonicApiKey: SubsonicApi
    private var activeApi: BackendApi?

    public var apiType: BackendApiType { activeApi?.apiType ?? .notDetected }
    public var isAuthenticated: Bool { activeApi?.isAuthenticated ?? false }

    public init(clientName: String = "Verodrome") {
        ampache = AmpacheApi()
        subsonicToken = SubsonicApi(mode: .token, clientName: clientName)
        subsonicLegacy = SubsonicApi(mode: .legacy, clientName: clientName)
        subsonicApiKey = SubsonicApi(mode: .apiKey, clientName: clientName)
    }

    /// Over a plain session configuration, so tests can stub the Subsonic dialects.
    init(configuration: URLSessionConfiguration) {
        ampache = AmpacheApi()
        subsonicToken = SubsonicApi(mode: .token, configuration: configuration)
        subsonicLegacy = SubsonicApi(mode: .legacy, configuration: configuration)
        subsonicApiKey = SubsonicApi(mode: .apiKey, configuration: configuration)
    }

    public func authenticate(credentials: LoginCredentials) async throws {
        _ = try await login(credentials: credentials)
    }

    public func login(credentials: LoginCredentials) async throws -> ServerInfo {
        // Candidate pings share this method with cold-launch re-auth. A `40` from token
        // mode is often "try the next dialect", not "the password is wrong" — suppress
        // auto-logout here and let `VerodromeKit` decide after the whole probe fails.
        return try await CredentialFailure.ignoring {
            if credentials.usesApiKey {
                do {
                    let info = try await subsonicApiKey.login(credentials: credentials)
                    activeApi = subsonicApiKey
                    return info
                } catch {
                    activeApi = nil
                    try Self.stopIfConclusive(error, credentials: credentials)
                }
            }

            let candidates = orderedCandidates(for: credentials.preferredApiType)
            var lastError: Error?

            for api in candidates {
                do {
                    let info = try await api.login(credentials: credentials)
                    activeApi = api
                    return info
                } catch {
                    lastError = error
                }
            }

            activeApi = nil
            throw lastError ?? BackendApiError.server("Could not detect a compatible music server API.")
        }
    }

    public func generateStreamURL(for playable: PlayableRef, maxBitrate: Int?, format: StreamFormat?) -> URL? {
        activeApi?.generateStreamURL(for: playable, maxBitrate: maxBitrate, format: format)
    }

    public func generateDownloadURL(for playable: PlayableRef, maxBitrate: Int?, format: StreamFormat?) -> URL? {
        activeApi?.generateDownloadURL(for: playable, maxBitrate: maxBitrate, format: format)
    }

    public func generateArtworkURL(for artwork: ArtworkRef, size: Int?) -> URL? {
        activeApi?.generateArtworkURL(for: artwork, size: size)
    }

    public func createLibrarySyncer(ingestor: LibraryIngesting) -> LibrarySyncer {
        guard let activeApi else {
            fatalError("BackendProxy.createLibrarySyncer called before successful login")
        }
        return activeApi.createLibrarySyncer(ingestor: ingestor)
    }

    public func serverInfo() async throws -> ServerInfo {
        try await requireActive().serverInfo()
    }

    public func ping() async throws {
        try await requireActive().ping()
    }

    public var sharing: ShareManaging? { activeApi?.sharing }

    public func logout() {
        activeApi = nil
    }

    private func requireActive() throws -> BackendApi {
        guard let activeApi else { throw BackendApiError.notAuthenticated }
        return activeApi
    }

    /// A failed key sign-in moves on to the password dialects, in case the server only takes
    /// keys as a password. Throws when that has no chance: the server knows keys and refused
    /// this one, or there is no username to go with it.
    private static func stopIfConclusive(_ error: Error, credentials: LoginCredentials) throws {
        guard case XmlParseError.serverError(let code, _) = error else {
            if credentials.username.isEmpty { throw error }
            return
        }
        if code == CredentialFailure.invalidApiKeyCode { throw error }
        if credentials.username.isEmpty {
            throw BackendApiError.server(
                "This server does not accept API keys on their own. Enter your username as well, or use your password."
            )
        }
    }

    private func orderedCandidates(for preference: BackendApiType?) -> [BackendApi] {
        switch preference {
        case .ampache:
            return [ampache]
        case .subsonic:
            return [subsonicToken, subsonicLegacy]
        case .subsonicLegacy:
            return [subsonicLegacy, subsonicToken]
        case .notDetected, nil:
            return [subsonicToken, ampache, subsonicLegacy]
        }
    }
}
