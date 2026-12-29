import Alamofire
import Foundation

/// Low-level Ampache XML API transport and session handling.
///
/// Ampache picks its dialect from the *first digit* of the `version` sent at handshake
/// (`substr($version, 0, 1)` in `ApiHandler`), and each dialect has its own method table.
/// This client speaks API 6, which is the first version to expose live streams, playlist
/// sharing, and the `podcast_*` family under stable names.
public final class AmpacheServerApi: @unchecked Sendable {
    public static let clientVersion = "600000"
    /// Ampache caps every request at 5000 rows for performance and clamps silently.
    public static let maxResultsPerRequest = 5000

    private let session: Session
    private var baseURL: URL
    private var username: String
    private var password: String

    /// The session id returned by `handshake` as `<auth>`. Ampache authenticates every
    /// later call by looking this value up directly (`Session::exists('api', $auth)`),
    /// so there is nothing to sign per request.
    public private(set) var token: String?
    public private(set) var serverVersion: String?
    /// See `BackendProxy.id`.
    var owner: UUID?
    /// When the server last answered with the current session. Every call extends it.
    private var lastAnswer: Date?
    private var renewal: Task<Void, Error>?
    /// Ampache ends a session after an hour without a call, unless it was set up otherwise.
    /// Older than this it is tried out before an address with it in is handed to the player.
    private static let sessionTrust: TimeInterval = 10 * 60

    public var isAuthenticated: Bool { token != nil }

    public init(baseURL: URL = URL(string: "http://localhost")!, session: Session = .default) {
        self.baseURL = baseURL
        self.username = ""
        self.password = ""
        self.session = session
    }

    /// Over a plain session configuration, so tests can stub the server.
    convenience init(configuration: URLSessionConfiguration) {
        self.init(session: Session(configuration: configuration))
    }

    public func configure(credentials: LoginCredentials) {
        baseURL = credentials.normalizedBaseURL
        username = credentials.username
        password = credentials.password
    }

    private var xmlEndpoint: URL {
        baseURL.appendingPathComponent("server/xml.server.php")
    }

    // MARK: - Authentication

    public func handshake() async throws -> ServerInfo {
        let timestamp = CryptoHelpers.unixTimestamp()
        let passwordHash = CryptoHelpers.sha256Hex(password)
        let auth = CryptoHelpers.sha256Hex(timestamp + passwordHash)

        let data: Data
        do {
            data = try await rawRequest(
                action: "handshake",
                parameters: [
                    "auth": auth,
                    "timestamp": timestamp,
                    "version": Self.clientVersion,
                    "user": username
                ],
                authenticated: false
            )
        } catch where Self.isSessionRefusal(error) {
            token = nil
            let message = error.localizedDescription
            // Said in the same way, but it is this device's clock that is off.
            if message.localizedCaseInsensitiveContains("timestamp") { throw error }
            let refusal = BackendApiError.http(status: 401, message: message)
            CredentialFailure.reportIfNeeded(refusal, owner: owner)
            throw refusal
        }

        let handshake = try AmpacheParsers.parseHandshake(data: data)
        token = handshake.token
        serverVersion = handshake.version

        return ServerInfo(
            name: "Ampache",
            version: handshake.version,
            apiVersion: Self.clientVersion,
            isSupported: true
        )
    }

    /// Leaves a live session behind. Ampache answers this one call without a session too, and
    /// only the missing end date tells that the one it was sent has expired.
    public func ping() async throws {
        let usedToken = token
        let answer = try await request(action: "ping")
        if !AmpacheParsers.namesSessionEnd(data: answer) {
            try await renewSession(replacing: usedToken)
        }
    }

    /// Makes sure the session is good for an address someone else will open. A request made
    /// here renews an expired one by itself; the player and downloads can't.
    func refreshSessionIfNeeded() async throws {
        if let lastAnswer, Date().timeIntervalSince(lastAnswer) < Self.sessionTrust { return }
        try await ping()
    }

    /// Signs in again after the session expired. Calls that find out together share one
    /// handshake.
    private func renewSession(replacing expired: String?) async throws {
        if let renewal { return try await renewal.value }
        guard token == expired else { return }
        let task = Task { _ = try await handshake() }
        renewal = task
        defer { renewal = nil }
        try await task.value
    }

    /// 4701 answers a call whose session has expired as well as a handshake with the wrong
    /// name or password. (4703 is a feature the server has switched off.)
    static func isSessionRefusal(_ error: Error) -> Bool {
        switch error {
        case XmlParseError.serverError(let code, let message):
            return code == 4701 || (code == 401 && message.localizedCaseInsensitiveContains("session"))
        case BackendApiError.http(let status, _):
            return status == 401
        default:
            return false
        }
    }

    // MARK: - Library reads

    public func getGenres(limit: Int = 500, offset: Int = 0) async throws -> Data {
        try await request(action: "genres", parameters: pageParameters(limit: limit, offset: offset))
    }

    public func getArtists(filter: String? = nil, limit: Int = 500, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        if let filter { params["filter"] = filter }
        return try await request(action: "artists", parameters: params)
    }

    /// `albums` filters by *name*, so narrowing to an artist needs the dedicated
    /// `artist_albums` action rather than a `filter` on the general list.
    public func getAlbums(artistId: String? = nil, limit: Int = 500, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        guard let artistId else {
            return try await request(action: "albums", parameters: params)
        }
        params["filter"] = artistId
        return try await request(action: "artist_albums", parameters: params)
    }

    public func getNewestAlbums(limit: Int = 50, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        params["type"] = "album"
        params["filter"] = "newest"
        return try await request(action: "stats", parameters: params)
    }

    public func getRecentAlbums(limit: Int = 50, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        params["type"] = "album"
        params["filter"] = "recent"
        return try await request(action: "stats", parameters: params)
    }

    public func getFlaggedAlbums(limit: Int = 50, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        params["type"] = "album"
        params["filter"] = "flagged"
        return try await request(action: "stats", parameters: params)
    }

    public func getFlaggedSongs(limit: Int = 50, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        params["type"] = "song"
        params["filter"] = "flagged"
        return try await request(action: "stats", parameters: params)
    }

    /// Random songs from the whole library. Ampache re-draws the ordering on every
    /// request, so `offset` sizes the window rather than guaranteeing a fresh page —
    /// callers still have to drop repeats themselves.
    public func getRandomSongs(limit: Int = 1000, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: min(max(1, limit), Self.maxResultsPerRequest), offset: offset)
        params["type"] = "song"
        params["filter"] = "random"
        return try await request(action: "stats", parameters: params)
    }

    /// Similar songs for song radio (`get_similar` with `type=song`).
    public func getSimilarSongs(id: String, limit: Int = 50, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: min(max(1, limit), Self.maxResultsPerRequest), offset: offset)
        params["type"] = "song"
        params["filter"] = id
        return try await request(action: "get_similar", parameters: params)
    }

    /// `include=songs` nests the track list under `<tracks>`, which saves the follow-up
    /// `album_songs` call the album screen would otherwise need.
    public func getAlbum(id: String) async throws -> Data {
        try await request(action: "album", parameters: ["filter": id, "include": "songs"])
    }

    /// `songs` filters by *title*, so an album's tracks come from `album_songs`.
    public func getSongs(albumId: String? = nil, limit: Int = 500, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        guard let albumId else {
            return try await request(action: "songs", parameters: params)
        }
        params["filter"] = albumId
        return try await request(action: "album_songs", parameters: params)
    }

    public func getSong(id: String) async throws -> Data {
        try await request(action: "song", parameters: ["filter": id])
    }

    public func getPlaylists(limit: Int = 500, offset: Int = 0) async throws -> Data {
        try await request(action: "playlists", parameters: pageParameters(limit: limit, offset: offset))
    }

    public func getPlaylist(id: String) async throws -> Data {
        try await request(action: "playlist", parameters: ["filter": id])
    }

    /// The playlist object itself only carries a track *count*; the ordered entries are
    /// a separate call, and the order is what index-based removal and reordering need.
    public func getPlaylistSongs(id: String, limit: Int = AmpacheServerApi.maxResultsPerRequest, offset: Int = 0) async throws -> Data {
        var params = pageParameters(limit: limit, offset: offset)
        params["filter"] = id
        return try await request(action: "playlist_songs", parameters: params)
    }

    public func getPodcasts(limit: Int = 500, offset: Int = 0) async throws -> Data {
        try await request(action: "podcasts", parameters: pageParameters(limit: limit, offset: offset))
    }

    public func getPodcast(id: String) async throws -> Data {
        try await request(action: "podcast", parameters: ["filter": id, "include": "episodes"])
    }

    public func getRadios(limit: Int = 500, offset: Int = 0) async throws -> Data {
        try await request(action: "live_streams", parameters: pageParameters(limit: limit, offset: offset))
    }

    public func advancedSearch(query: String, objectType: String) async throws -> Data {
        try await request(
            action: "advanced_search",
            parameters: [
                "rule_1": "title",
                "operator_1": "match",
                "input_1": query,
                "type": objectType
            ]
        )
    }

    // MARK: - Mutations

    public func setFlag(objectId: String, objectType: String, flagged: Bool) async throws {
        _ = try await request(
            action: "flag",
            parameters: [
                "type": objectType,
                "id": objectId,
                "flag": flagged ? "1" : "0"
            ]
        )
    }

    public func setRating(objectId: String, objectType: String = "song", rating: Int) async throws {
        _ = try await request(
            action: "rate",
            parameters: [
                "type": objectType,
                "id": objectId,
                "rating": String(rating)
            ]
        )
    }

    /// Ampache's `scrobble` matches on song/artist/album *names*, which is only useful
    /// for tracks the server may not hold. `record_play` is the id-based equivalent and
    /// is what a client playing from this library wants.
    public func scrobble(songId: String, timestamp: Date, duration: TimeInterval?) async throws {
        _ = duration
        _ = try await request(
            action: "record_play",
            parameters: [
                "id": songId,
                "date": String(Int(timestamp.timeIntervalSince1970)),
                "client": "Verodrome"
            ]
        )
    }

    public func createPlaylist(name: String) async throws -> Data {
        try await request(action: "playlist_create", parameters: ["name": name, "type": "private"])
    }

    public func renamePlaylist(id: String, name: String) async throws {
        _ = try await request(action: "playlist_edit", parameters: ["filter": id, "name": name])
    }

    public func playlistAdd(playlistId: String, songId: String) async throws {
        _ = try await request(action: "playlist_add_song", parameters: ["filter": playlistId, "song": songId])
    }

    public func playlistRemove(playlistId: String, songId: String) async throws {
        _ = try await request(action: "playlist_remove_song", parameters: ["filter": playlistId, "song": songId])
    }

    public func deletePlaylist(id: String) async throws {
        _ = try await request(action: "playlist_delete", parameters: ["filter": id])
    }

    // MARK: - Sharing

    public func getShares(limit: Int = 500, offset: Int = 0) async throws -> Data {
        try await request(action: "shares", parameters: pageParameters(limit: limit, offset: offset))
    }

    public func createShare(objectId: String, objectType: String, description: String?, expireDays: Int?) async throws -> Data {
        var params = ["filter": objectId, "type": objectType]
        if let description, !description.isEmpty { params["description"] = description }
        if let expireDays { params["expires"] = String(expireDays) }
        return try await request(action: "share_create", parameters: params)
    }

    public func editShare(
        id: String,
        description: String?,
        allowDownload: Bool?,
        expireDays: Int?
    ) async throws {
        var params = ["filter": id]
        if let description { params["description"] = description }
        if let allowDownload { params["download"] = allowDownload ? "1" : "0" }
        if let expireDays { params["expires"] = String(expireDays) }
        _ = try await request(action: "share_edit", parameters: params)
    }

    public func deleteShare(id: String) async throws {
        _ = try await request(action: "share_delete", parameters: ["filter": id])
    }

    // MARK: - Media URLs

    /// Ampache 8 turns down a song that is asked for again within a second, unless it is asked
    /// for a part of it. The player opens every address twice, so there an original comes from
    /// the download address: the same file, without that limit.
    public func streamURL(
        for id: String,
        kind: PlayableRef.Kind = .song,
        maxBitrate: Int?,
        format: StreamFormat?
    ) -> URL? {
        let isOriginal = kind == .podcastEpisode
            || maxBitrate == nil && [nil, .original, .raw].contains(format)
        if isOriginal, let major = serverVersion.flatMap(Self.majorVersion), major >= 8 {
            return downloadURL(for: id, kind: kind)
        }
        var params = ["id": id, "type": Self.typeName(kind)]
        if kind == .podcastEpisode { return try? buildURL(action: "stream", parameters: params) }
        // Ampache wants bits per second here, not the kbps the rest of the app speaks.
        if let maxBitrate { params["bitrate"] = String(maxBitrate * 1000) }
        if let format { params["format"] = Self.formatName(format) }
        return try? buildURL(action: "stream", parameters: params)
    }

    public func downloadURL(
        for id: String,
        kind: PlayableRef.Kind = .song,
        maxBitrate: Int? = nil,
        format: StreamFormat? = nil
    ) -> URL? {
        var params = ["id": id, "type": Self.typeName(kind)]
        if kind != .podcastEpisode, let format, format != .original {
            params["format"] = Self.formatName(format)
            if let maxBitrate { params["bitrate"] = String(maxBitrate * 1000) }
        } else {
            params["format"] = StreamFormat.raw.rawValue
        }
        return try? buildURL(action: "download", parameters: params)
    }

    /// Songs and episodes are numbered separately. Episodes only come as they are, whatever
    /// format is asked for.
    private static func typeName(_ kind: PlayableRef.Kind) -> String {
        kind == .podcastEpisode ? "podcast_episode" : "song"
    }

    /// Versions come as "8.5.0" or as "850000".
    static func majorVersion(_ version: String) -> Int? {
        guard let number = version.split(separator: ".").first.flatMap({ Int($0) }) else { return nil }
        return number >= 100_000 ? number / 100_000 : number
    }

    /// Ampache names formats by file extension, and AAC is only set up as M4A.
    static func formatName(_ format: StreamFormat) -> String {
        format == .aac ? "m4a" : format.rawValue
    }

    public func artworkURL(for objectId: String, kind: ArtworkKind, size: Int?) -> URL? {
        var params: [String: String] = ["id": objectId, "type": kind.rawValue]
        // `size` is a `WxH` string in API 6; a bare number is rejected.
        if let size { params["size"] = "\(size)x\(size)" }
        return try? buildURL(action: "get_art", parameters: params)
    }

    // MARK: - Transport

    public func request(action: String, parameters: [String: String] = [:]) async throws -> Data {
        let usedToken = token
        do {
            return try await rawRequest(action: action, parameters: parameters, authenticated: true)
        } catch where usedToken != nil && Self.isSessionRefusal(error) {
            try await renewSession(replacing: usedToken)
            return try await rawRequest(action: action, parameters: parameters, authenticated: true)
        }
    }

    private func rawRequest(action: String, parameters: [String: String], authenticated: Bool) async throws -> Data {
        var params = parameters
        params["action"] = action
        params["version"] = Self.clientVersion

        if authenticated {
            guard let token else { throw BackendApiError.notAuthenticated }
            params["auth"] = token
        }

        let response = await session.request(xmlEndpoint, parameters: params)
            .validate(statusCode: 200..<300)
            .serializingData()
            .response

        if let error = response.error {
            // API 6 answers some errors with an HTTP status of their own. The reason is in
            // the body all the same.
            if let data = response.data, !data.isEmpty {
                do {
                    try AmpacheParsers.checkForError(data: data)
                } catch let reason as XmlParseError {
                    if case .serverError = reason { throw reason }
                }
            }
            throw BackendApiError.from(
                status: response.response?.statusCode,
                message: error.localizedDescription
            )
        }

        guard let data = response.data, !data.isEmpty else {
            throw BackendApiError.server("Empty response for action \(action)")
        }

        try AmpacheParsers.checkForError(data: data)
        lastAnswer = Date()
        return data
    }

    private func pageParameters(limit: Int, offset: Int) -> [String: String] {
        [
            "limit": String(limit),
            "offset": String(offset)
        ]
    }

    private func buildURL(action: String, parameters: [String: String]) throws -> URL {
        guard let token else { throw BackendApiError.notAuthenticated }
        var components = URLComponents(url: xmlEndpoint, resolvingAgainstBaseURL: false)
        var items = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        items.append(URLQueryItem(name: "action", value: action))
        items.append(URLQueryItem(name: "version", value: Self.clientVersion))
        items.append(URLQueryItem(name: "auth", value: token))
        components?.queryItems = items
        components?.escapeReservedInQuery()
        guard let url = components?.url else { throw BackendApiError.invalidURL }
        return url
    }
}
