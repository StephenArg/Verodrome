import Alamofire
import Foundation

public enum SubsonicAuthMode: Sendable {
    /// `t = md5(password + salt)` with random salt per session.
    case token
    /// Legacy `p` password parameter (plain or hex-encoded per server config).
    case legacy
    /// OpenSubsonic `apiKeyAuthentication`: the stored secret is a key, sent as `apiKey`.
    case apiKey
}

/// Low-level Subsonic REST XML client (`/rest/*.view`).
public final class SubsonicServerApi: @unchecked Sendable {
    public static let apiVersion = "1.16.1"
    /// `getRandomSongs` is capped at 500 by the spec, and servers clamp silently.
    public static let randomSongsMaxSize = 500

    private let session: Session
    private let clientName: String
    private let authMode: SubsonicAuthMode

    private var baseURL: URL
    private var username: String
    private var password: String
    private var tokenSalt: String?

    public private(set) var isAuthenticated = false
    /// See `BackendProxy.id`.
    var owner: UUID?
    /// Ping `type=` / `serverVersion=`. Used to rewrite media-file IDs on Navidrome 0.64+.
    public private(set) var productName: String?
    public private(set) var productVersion: String?
    /// `getOpenSubsonicExtensions`, asked for once per sign-in.
    private var knownExtensions: Set<String>?

    public init(
        baseURL: URL = URL(string: "http://localhost")!,
        authMode: SubsonicAuthMode = .token,
        clientName: String = "Verodrome",
        session: Session = .default
    ) {
        self.baseURL = baseURL
        self.authMode = authMode
        self.clientName = clientName
        self.username = ""
        self.password = ""
        self.session = session
    }

    /// A client over a plain session configuration, so tests can install a `URLProtocol`
    /// stub without linking Alamofire themselves.
    convenience init(baseURL: URL, configuration: URLSessionConfiguration) {
        self.init(baseURL: baseURL, session: Session(configuration: configuration))
    }

    public func configure(credentials: LoginCredentials) {
        baseURL = credentials.normalizedBaseURL
        username = credentials.username
        password = credentials.password
    }

    private func restURL(method: String) -> URL {
        baseURL
            .appendingPathComponent("rest")
            .appendingPathComponent("\(method).view")
    }

    // MARK: - Authentication

    public func authenticate() async throws -> ServerInfo {
        switch authMode {
        case .token:
            tokenSalt = CryptoHelpers.randomSalt(length: 8)
        case .legacy, .apiKey:
            tokenSalt = nil
        }

        knownExtensions = nil
        let data = try await request(method: "ping")
        isAuthenticated = true
        let info = try SubsonicParsers.parseServerInfo(data: data)
        productName = info.name
        productVersion = info.version
        return info
    }

    /// Updates the product identity from a later ping (e.g. mid-session upgrade).
    public func rememberProduct(_ info: ServerInfo) {
        productName = info.name
        productVersion = info.version
    }

    public func ping() async throws {
        _ = try await request(method: "ping")
    }

    /// The username behind the API key in use. A key alone identifies the user, but the
    /// account is stored under their name.
    public func getTokenUsername() async throws -> String? {
        try SubsonicParsers.parseTokenUsername(data: try await request(method: "tokenInfo"))
    }

    /// Names of the OpenSubsonic extensions this server offers. Empty for a server that
    /// doesn't know the call; a request that never got an answer throws and is asked again.
    func openSubsonicExtensions() async throws -> Set<String> {
        if let knownExtensions { return knownExtensions }
        let names: Set<String>
        do {
            names = try SubsonicParsers.parseExtensions(data: try await request(method: "getOpenSubsonicExtensions"))
        } catch where Self.meansUnsupported(error)
            || (error is XmlParseError && !CredentialFailure.matches(error)) {
            names = []
        }
        knownExtensions = names
        return names
    }

    /// Whether the server answered that it doesn't have a method, as opposed to failing at
    /// it. Code 0 is left out: it also covers passing faults, such as a busy database.
    static func meansUnsupported(_ error: Error) -> Bool {
        switch error {
        case BackendApiError.notImplemented:
            return true
        case BackendApiError.http(let status, _):
            return [404, 405, 410].contains(status)
        case XmlParseError.serverError(let code, _):
            return code == 30 || code == 70
        default:
            return false
        }
    }

    // MARK: - Library reads

    public func getGenres() async throws -> Data {
        try await request(method: "getGenres")
    }

    public func getArtists() async throws -> Data {
        try await request(method: "getArtists")
    }

    public func getArtist(id: String) async throws -> Data {
        try await request(method: "getArtist", parameters: ["id": id])
    }

    public func getAlbumList(type: String = "alphabeticalByName", size: Int = 500, offset: Int = 0) async throws -> Data {
        try await request(
            method: "getAlbumList2",
            parameters: [
                "type": type,
                "size": String(size),
                "offset": String(offset)
            ]
        )
    }

    public func getAlbum(id: String) async throws -> Data {
        try await request(method: "getAlbum", parameters: ["id": id])
    }

    /// Random songs from the whole library. The spec caps `size` at 500 and offers no
    /// offset, so this is a ceiling rather than a page: repeated calls are independent
    /// draws that overlap.
    public func getRandomSongs(size: Int = SubsonicServerApi.randomSongsMaxSize) async throws -> Data {
        try await request(
            method: "getRandomSongs",
            parameters: ["size": String(min(max(1, size), Self.randomSongsMaxSize))]
        )
    }

    /// Similar tracks for artist / album / song radio. Prefer this over `getSimilarSongs2`,
    /// which the spec ties to artist IDs only.
    public func getSimilarSongs(id: String, count: Int = 50) async throws -> Data {
        try await request(
            method: "getSimilarSongs",
            parameters: [
                "id": id,
                "count": String(max(1, count))
            ]
        )
    }

    /// Last.fm-backed popular tracks for an artist. Always sends `artist` so servers
    /// without `topSongsByArtistId` still resolve by name; `id` is included when the
    /// caller has one so Navidrome 0.64+ can skip the name lookup.
    public func getTopSongs(artist: String, id: String? = nil, count: Int = 50) async throws -> Data {
        var parameters: [String: String] = [
            "artist": artist,
            "count": String(max(1, count))
        ]
        if let id, !id.isEmpty {
            parameters["id"] = NavidromeRequestID.resolve(
                id,
                serverTypeName: productName,
                version: productVersion
            )
        }
        return try await request(method: "getTopSongs", parameters: parameters)
    }

    public func getSong(id: String) async throws -> Data {
        try await request(method: "getSong", parameters: ["id": id])
    }

    public func getPlaylists() async throws -> Data {
        try await request(method: "getPlaylists")
    }

    public func getPlaylist(id: String) async throws -> Data {
        try await request(method: "getPlaylist", parameters: ["id": id])
    }

    public func search3(query: String, artistCount: Int = 20, albumCount: Int = 20, songCount: Int = 20) async throws -> Data {
        try await request(
            method: "search3",
            parameters: [
                "query": query,
                "artistCount": String(artistCount),
                "albumCount": String(albumCount),
                "songCount": String(songCount)
            ]
        )
    }

    public func getPodcasts() async throws -> Data {
        try await request(method: "getPodcasts", parameters: ["includeEpisodes": "false"])
    }

    public func getInternetRadioStations() async throws -> Data {
        try await request(method: "getInternetRadioStations")
    }

    /// One podcast with its episodes. The API has no call for the episodes alone.
    public func getPodcast(id: String) async throws -> Data {
        try await request(method: "getPodcasts", parameters: ["id": id, "includeEpisodes": "true"])
    }

    public func getStarred2() async throws -> Data {
        try await request(method: "getStarred2")
    }

    public func getMusicFolders() async throws -> Data {
        try await request(method: "getMusicFolders")
    }

    public func getIndexes(musicFolderId: String) async throws -> Data {
        try await request(method: "getIndexes", parameters: ["musicFolderId": musicFolderId])
    }

    public func getMusicDirectory(id: String) async throws -> Data {
        try await request(method: "getMusicDirectory", parameters: ["id": id])
    }

    // MARK: - Mutations

    /// `star`/`unstar` address ID3 albums and artists through their own parameters —
    /// passing an album under plain `id` stars the matching *directory* on servers that
    /// still keep the two namespaces apart.
    public func star(id: String, type: LibraryEntityType = .song, unstar: Bool = false) async throws {
        let method = unstar ? "unstar" : "star"
        let parameter: String
        switch type {
        case .song: parameter = "id"
        case .album: parameter = "albumId"
        case .artist: parameter = "artistId"
        }
        _ = try await request(method: method, parameters: [parameter: songIdForRequest(id)])
    }

    public func setRating(id: String, rating: Int) async throws {
        _ = try await request(method: "setRating", parameters: ["id": songIdForRequest(id), "rating": String(rating)])
    }

    public func scrobble(id: String, time: Date, submission: Bool = true) async throws {
        _ = try await request(
            method: "scrobble",
            parameters: [
                "id": songIdForRequest(id),
                "time": String(Int(time.timeIntervalSince1970 * 1000)),
                "submission": submission ? "true" : "false"
            ]
        )
    }

    /// Tells the server what this device is doing. Plays are counted through `scrobble`, by
    /// the user's own rule, so the server is asked not to count them from this as well.
    ///
    /// A server without the call only knows "now playing", which can't say that playback
    /// paused or stopped.
    public func reportPlayback(_ report: PlaybackReport) async throws {
        guard try await openSubsonicExtensions().contains("playbackReport") else {
            if report.state == .playing {
                try await scrobble(id: report.songId, time: Date(), submission: false)
            }
            return
        }
        try Task.checkCancellation()
        _ = try await request(
            method: "reportPlayback",
            parameters: [
                "mediaId": songIdForRequest(report.songId),
                "mediaType": "song",
                "positionMs": String(max(0, report.positionMs)),
                "state": report.state.rawValue,
                "playbackRate": String(report.rate),
                "ignoreScrobble": "true"
            ],
            // Navidrome keeps one entry per device, and takes two iPhones running the same
            // app for one without this.
            headers: ["X-ND-Client-Unique-Id": PlaybackReport.deviceId]
        )
    }

    /// OpenSubsonic `getLyricsBySongId`, with word timings where the server has them. A
    /// server that doesn't know `enhanced` ignores it.
    public func getLyricsBySongId(id: String) async throws -> Data {
        try await request(method: "getLyricsBySongId", parameters: ["id": songIdForRequest(id), "enhanced": "true"])
    }

    public func getLyrics(artist: String, title: String) async throws -> Data {
        try await request(method: "getLyrics", parameters: ["artist": artist, "title": title])
    }

    // MARK: - Play queue

    /// Songs one `savePlayQueue` carries in a URL. It replaces the whole queue, so unlike
    /// playlist writes it can't be split up. See `playlistWriteBatchSize` for the number.
    static let playQueueURLLimit = 150

    /// The index-based call where the server has it: the classic one names the playing song
    /// by id, which is ambiguous when a song is queued twice.
    func savePlayQueue(_ snapshot: PlayQueueSnapshot) async throws -> PlayQueueSnapshot {
        let extensions = try await openSubsonicExtensions()
        // This client is shared by every account on the server, so a save cancelled by an
        // account change must not go on to be signed as the next user.
        try Task.checkCancellation()

        let usesForm = extensions.contains("formPost")
        var sent = usesForm
            ? snapshot
            : snapshot.windowed(limit: Self.playQueueURLLimit, behind: Self.playQueueURLLimit / 10)
        sent.songIds = sent.songIds.map(songIdForRequest)
        guard sent.songIds.indices.contains(sent.currentIndex) else { return sent }

        var parameters = ["position": String(sent.positionMs)]
        let method: String
        if extensions.contains("indexBasedQueue") {
            method = "savePlayQueueByIndex"
            parameters["currentIndex"] = String(sent.currentIndex)
        } else {
            method = "savePlayQueue"
            let current = sent.songIds[sent.currentIndex]
            parameters["current"] = current
            // The server will hand back the first match.
            sent.currentIndex = sent.songIds.firstIndex(of: current) ?? sent.currentIndex
        }
        _ = try await request(
            method: method,
            parameters: parameters,
            repeating: ["id": sent.songIds],
            asForm: usesForm
        )
        return sent
    }

    func fetchPlayQueue() async throws -> RemotePlayQueue? {
        let byIndex = try await openSubsonicExtensions().contains("indexBasedQueue")
        try Task.checkCancellation()
        return try SubsonicParsers.parsePlayQueue(
            data: try await request(method: byIndex ? "getPlayQueueByIndex" : "getPlayQueue")
        )
    }

    public func createPlaylist(name: String, songIds: [String] = []) async throws -> Data {
        // Subsonic takes repeated `songId=` values, not `songId[0]=`. Navidrome's
        // `Strings("songId")` only sees the bare name, so indexed keys were ignored and
        // the playlist was created empty while the client still reported success.
        try await request(
            method: "createPlaylist",
            parameters: ["name": name],
            repeating: songIds.isEmpty ? [:] : ["songId": songIds.map(songIdForRequest)]
        )
    }

    public func updatePlaylist(id: String, name: String? = nil, songIdsToAdd: [String] = [], songIndexesToRemove: [Int] = []) async throws {
        var repeating: [String: [String]] = [:]
        if !songIdsToAdd.isEmpty { repeating["songIdToAdd"] = songIdsToAdd.map(songIdForRequest) }
        if !songIndexesToRemove.isEmpty {
            repeating["songIndexToRemove"] = songIndexesToRemove.map(String.init)
        }
        var params: [String: String] = ["playlistId": id]
        if let name { params["name"] = name }
        _ = try await request(method: "updatePlaylist", parameters: params, repeating: repeating)
    }

    /// How many song ids or indexes one playlist write carries. Navidrome is built with Go's
    /// `net/url` cap of 10,000 query parameters and answers error 0 past it, but nginx's
    /// default 8 KB request line runs out long before that: 150 legacy 32-hex ids at ~45
    /// bytes each, plus auth, is about 6.8 KB.
    public static let playlistWriteBatchSize = 150

    static func batches<T>(_ items: [T], size: Int) -> [[T]] {
        guard size > 0 else { return items.isEmpty ? [] : [items] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min($0 + size, items.count)])
        }
    }

    /// Appends `songIds` in order, one batch per request. A failure on the first batch is
    /// rethrown as is, since nothing landed; after that it's wrapped in
    /// `PlaylistBatchWriteError` so a retry can skip the ids the server already has.
    public func addToPlaylist(id: String, songIds: [String]) async throws {
        var applied = 0
        for batch in Self.batches(songIds, size: Self.playlistWriteBatchSize) {
            do {
                try await updatePlaylist(id: id, songIdsToAdd: batch)
            } catch {
                guard applied > 0 else { throw error }
                throw PlaylistBatchWriteError(appliedCount: applied, underlying: error)
            }
            applied += batch.count
        }
    }

    /// Removes the entries at `indexes`, highest first, so each batch leaves the positions
    /// of the next one alone. Navidrome 0.65 maps every call's indexes onto the list
    /// `getPlaylist` shows at that moment.
    public func removeFromPlaylist(id: String, indexes: [Int]) async throws {
        let ordered = Set(indexes).filter { $0 >= 0 }.sorted(by: >)
        for batch in Self.batches(ordered, size: Self.playlistWriteBatchSize) {
            try await updatePlaylist(id: id, songIndexesToRemove: batch)
        }
    }

    public func deletePlaylist(id: String) async throws {
        _ = try await request(method: "deletePlaylist", parameters: ["id": id])
    }

    // MARK: - Sharing

    public func getShares() async throws -> Data {
        try await request(method: "getShares")
    }

    /// One repeated `id=` per entry, the same encoding `createPlaylist` needs.
    public func createShare(ids: [String], description: String?, expiresAtMilliseconds: Int64?) async throws -> Data {
        var params: [String: String] = [:]
        if let description, !description.isEmpty { params["description"] = description }
        if let expiresAtMilliseconds { params["expires"] = String(expiresAtMilliseconds) }
        return try await request(method: "createShare", parameters: params, repeating: ["id": ids])
    }

    /// `description` is always sent: servers treat the parameter as the new value rather
    /// than as a patch, so omitting it blanks whatever was there.
    public func updateShare(id: String, description: String, expiresAtMilliseconds: Int64?) async throws {
        var params: [String: String] = ["id": id, "description": description]
        // Zero is the documented way to clear an expiry, and is distinct from omitting it.
        if let expiresAtMilliseconds { params["expires"] = String(expiresAtMilliseconds) }
        _ = try await request(method: "updateShare", parameters: params)
    }

    public func deleteShare(id: String) async throws {
        _ = try await request(method: "deleteShare", parameters: ["id": id])
    }

    // MARK: - Media URLs

    public func streamURL(for songId: String, maxBitrate: Int?, format: StreamFormat?) -> URL? {
        var params: [String: String] = ["id": songIdForRequest(songId)]
        if let maxBitrate { params["maxBitRate"] = String(maxBitrate) }
        if let format { params["format"] = formatName(format) }
        return try? buildURL(method: "stream", parameters: params)
    }

    public func downloadURL(for songId: String, maxBitrate: Int? = nil, format: StreamFormat? = nil) -> URL? {
        // In this API `download` always sends the original. Navidrome converts there as
        // well; on the other servers only `stream` does.
        if format != nil, !isProduct("navidrome") {
            return streamURL(for: songId, maxBitrate: maxBitrate, format: format)
        }
        var params: [String: String] = ["id": songIdForRequest(songId)]
        if let maxBitrate {
            params["maxBitRate"] = String(maxBitrate)
            // Navidrome reads only this name here, and without it converts at its own
            // default (192 kbps for MP3) whatever quality was chosen.
            params["bitrate"] = String(maxBitrate)
        }
        if let format { params["format"] = formatName(format) }
        return try? buildURL(method: "download", parameters: params)
    }

    /// Ampache, which speaks this API too, only knows AAC by its file extension.
    private func formatName(_ format: StreamFormat) -> String {
        format == .aac && isProduct("ampache") ? "m4a" : format.rawValue
    }

    private func isProduct(_ name: String) -> Bool {
        productName?.lowercased().contains(name) == true
    }

    /// `getSong` is deliberately *not* rewritten: the canonical-ID probe must see the
    /// server's true answer for the raw ID vs `canonical(id)`. Stream/download/lyrics
    /// still remap so playback works before (or without) a library rewrite.
    private func songIdForRequest(_ id: String) -> String {
        NavidromeRequestID.resolve(id, serverTypeName: productName, version: productVersion)
    }

    public func coverArtURL(for coverArtId: String, size: Int?) -> URL? {
        var params: [String: String] = ["id": coverArtId]
        // Navidrome 0.64 rejects non-positive `size` on `getCoverArt` with a 400. Callers
        // in Verodrome only ever pass 120/300/450/900 today, so this is purely defensive:
        // if a future call site (or an out-of-tree caller) hands in 0 / a negative value,
        // drop the parameter and let the server return its default size.
        if let size, size > 0 {
            params["size"] = String(size)
        }
        return try? buildURL(method: "getCoverArt", parameters: params)
    }

    // MARK: - Transport

    public func request(
        method: String,
        parameters: [String: String] = [:],
        repeating: [String: [String]] = [:],
        asForm: Bool = false,
        headers: [String: String] = [:]
    ) async throws -> Data {
        let url = try buildURL(method: method, parameters: parameters, repeating: repeating)
        var urlRequest = asForm ? Self.formRequest(url) : URLRequest(url: url)
        for (name, value) in headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        let response = await session.request(urlRequest)
            .validate(statusCode: 200..<300)
            .serializingData()
            .response

        if let error = response.error {
            // Navidrome answers 501 in plain text for endpoints an admin has switched
            // off, which never reaches the Subsonic error envelope below.
            let apiError = BackendApiError.from(
                status: response.response?.statusCode,
                message: error.localizedDescription
            )
            noteCredentialFailureIfNeeded(apiError)
            throw apiError
        }

        guard let data = response.data, !data.isEmpty else {
            throw BackendApiError.server("Empty response for \(method)")
        }

        do {
            try SubsonicParsers.checkForError(data: data)
        } catch {
            noteCredentialFailureIfNeeded(error)
            throw error
        }
        return data
    }

    /// Password goes out on every REST call, so a `40` / `44` / HTTP 401 means this session's
    /// stored secret is dead. Clearing `isAuthenticated` stops `ensureActiveLibrarySyncer`
    /// from treating the next call as still signed in.
    private func noteCredentialFailureIfNeeded(_ error: Error) {
        guard CredentialFailure.matches(error) else { return }
        isAuthenticated = false
        CredentialFailure.reportIfNeeded(error, owner: owner)
    }

    private func buildURL(
        method: String,
        parameters: [String: String],
        repeating: [String: [String]] = [:]
    ) throws -> URL {
        var params = parameters
        params["v"] = Self.apiVersion
        params["c"] = clientName
        params["f"] = "xml"

        switch authMode {
        case .token:
            let salt = tokenSalt ?? CryptoHelpers.randomSalt(length: 8)
            tokenSalt = salt
            params["u"] = username
            params["s"] = salt
            params["t"] = CryptoHelpers.md5Hex(password + salt)
        case .legacy:
            params["u"] = username
            params["p"] = password
        case .apiKey:
            // Must go out alone: a `u` next to a key is error 43, conflicting credentials.
            params["apiKey"] = password
        }

        var components = URLComponents(url: restURL(method: method), resolvingAgainstBaseURL: false)
        components?.queryItems = Self.queryItems(parameters: params, repeating: repeating)
        components?.escapeReservedInQuery()
        guard let url = components?.url else { throw BackendApiError.invalidURL }
        return url
    }

    /// Moves a call's query into a POST body (OpenSubsonic `formPost`), for parameter lists
    /// too long for a URL.
    static func formRequest(_ url: URL) -> URLRequest {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.escapeReservedInQuery()
        let body = components?.percentEncodedQuery ?? ""
        components?.query = nil
        var request = URLRequest(url: components?.url ?? url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return request
    }

    /// Builds the query list for a Subsonic call. `repeating` is how multi-value fields
    /// like `songIdToAdd` are encoded — one query item per value, same name — which is
    /// what the Subsonic/OpenSubsonic specs and Navidrome's `Strings(...)` helper expect.
    static func queryItems(
        parameters: [String: String],
        repeating: [String: [String]] = [:]
    ) -> [URLQueryItem] {
        var items = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        for (name, values) in repeating.sorted(by: { $0.key < $1.key }) {
            for value in values {
                items.append(URLQueryItem(name: name, value: value))
            }
        }
        return items
    }
}

extension URLComponents {
    /// `URLComponents` leaves "+" and ";" as they are, but a server reads "+" as a space, and
    /// some take ";" for the end of a parameter.
    mutating func escapeReservedInQuery() {
        percentEncodedQuery = percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: ";", with: "%3B")
    }
}
