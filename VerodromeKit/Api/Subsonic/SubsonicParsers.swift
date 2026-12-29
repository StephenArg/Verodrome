import Foundation

enum SubsonicParsers {
    static func checkForError(data: Data) throws {
        let parser = GenericXmlParser()
        let root = try parser.parse(data: data)

        guard root.name == "subsonic-response" else { return }

        if root.attributes["status"] == "failed" {
            if let errorNode = root.firstChild(named: "error") {
                let code = Int(errorNode.attributes["code"] ?? "")
                let message = errorNode.attributes["message"] ?? errorNode.text
                throw XmlParseError.serverError(code: code, message: message)
            }
            throw XmlParseError.serverError(code: nil, message: "Subsonic request failed")
        }
    }

    /// A ping response is a bare `<subsonic-response type="navidrome" serverVersion="…"/>`,
    /// so everything worth reading is an attribute on the root. The child-element lookups
    /// are kept as a fallback for servers that nest them instead.
    ///
    /// `serverVersion` is the product version ("0.61.2"); `version` is the Subsonic API
    /// version, which `apiVersion` already carries.
    static func parseServerInfo(data: Data) throws -> ServerInfo {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)

        let versionNode = root.firstChild(named: "version") ?? root.firstChild(named: "openSubsonic")
        let version = root.attributes["serverVersion"]
            ?? versionNode?.text.nilIfEmpty
            ?? versionNode?.attributes["version"]
            ?? root.attributes["version"]
            ?? "unknown"

        let name = root.attributes["type"]
            ?? root.firstChild(named: "type")?.text.nilIfEmpty
            ?? "Subsonic"

        return ServerInfo(name: name, version: version, apiVersion: SubsonicServerApi.apiVersion)
    }

    /// The user an API key belongs to, from OpenSubsonic `tokenInfo`.
    static func parseTokenUsername(data: Data) throws -> String? {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        return root.firstChild(named: "tokenInfo")?.attributes["username"]?.nilIfEmpty
    }

    static func parseExtensions(data: Data) throws -> Set<String> {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        return Set(root.children(named: "openSubsonicExtensions").compactMap { $0.attributes["name"] })
    }

    /// `getPlayQueueByIndex` and the classic `getPlayQueue`, which differ in the element's
    /// name and in pointing at the playing song by position or by id.
    static func parsePlayQueue(data: Data) throws -> RemotePlayQueue? {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let queue = root.firstChild(named: "playQueueByIndex") ?? root.firstChild(named: "playQueue") else {
            return nil
        }
        let songs = queue.children(named: "entry").map { song($0) }
        guard !songs.isEmpty else { return nil }
        let index = intValue(queue.attributes["currentIndex"])
            ?? queue.attributes["current"].flatMap { id in songs.firstIndex { $0.id == id } }
            ?? 0
        guard songs.indices.contains(index) else { return nil }
        return RemotePlayQueue(
            songs: songs,
            currentIndex: index,
            positionMs: max(0, intValue(queue.attributes["position"]) ?? 0),
            changed: dateValue(queue.attributes["changed"]),
            changedBy: firstNonEmpty(queue.attributes["changedBy"])
        )
    }

    static func parseGenres(data: Data) throws -> [IngestGenre] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let genres = root.firstChild(named: "genres")
        let nodes = genres?.children(named: "genre") ?? root.descendants(named: "genre")
        return nodes.compactMap { node in
            let name = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return IngestGenre(
                id: name,
                name: name,
                albumCount: intValue(node.attributes["albumCount"]),
                songCount: intValue(node.attributes["songCount"])
            )
        }
    }

    /// `favoriteAbsentMeans` reads a missing `starred` the way `song(_:)` does: `false`
    /// for getArtist (authoritative for that artist), `nil` for the full index.
    static func parseArtists(data: Data, favoriteAbsentMeans: Bool? = nil) throws -> [IngestArtist] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let indexes = root.descendants(named: "index")
        let artistNodes: [XmlNode]
        if indexes.isEmpty {
            artistNodes = root.descendants(named: "artist")
        } else {
            artistNodes = indexes.flatMap { $0.descendants(named: "artist") }
        }

        return artistNodes.map { node in
            IngestArtist(
                id: node.attributes["id"] ?? "",
                name: node.attributes["name"] ?? node.text,
                albumCount: intValue(node.attributes["albumCount"]),
                // Not in classic ArtistID3; some servers (and getArtist detail) expose it.
                songCount: intValue(node.attributes["songCount"]),
                artId: node.attributes["coverArt"],
                rating: rating(node.attributes["userRating"]),
                isFavorite: node.attributes["starred"] != nil ? true : favoriteAbsentMeans
            )
        }
    }

    static func parseAlbumList(data: Data) throws -> [IngestAlbum] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let list = root.firstChild(named: "albumList2") ?? root.firstChild(named: "albumList")
        let albums = list?.children(named: "album") ?? root.descendants(named: "album")

        return albums.map { node in
            IngestAlbum(
                id: node.attributes["id"] ?? "",
                name: node.attributes["name"] ?? node.attributes["title"] ?? "",
                artistId: node.attributes["artistId"],
                artistName: node.attributes["artist"],
                year: intValue(node.attributes["year"]),
                songCount: intValue(node.attributes["songCount"]),
                artId: node.attributes["coverArt"],
                genreIds: [],
                genreName: node.attributes["genre"],
                rating: rating(node.attributes["userRating"])
            )
        }
        .filter { !$0.id.isEmpty }
    }

    /// Albums from `getStarred2` / `getStarred`.
    static func parseStarredAlbums(data: Data) throws -> [IngestAlbum] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let starred = root.firstChild(named: "starred2") ?? root.firstChild(named: "starred")
        let albums = starred?.children(named: "album") ?? []
        return albums.map { node in
            IngestAlbum(
                id: node.attributes["id"] ?? "",
                name: node.attributes["name"] ?? node.attributes["title"] ?? "",
                artistId: node.attributes["artistId"],
                artistName: node.attributes["artist"],
                year: intValue(node.attributes["year"]),
                songCount: intValue(node.attributes["songCount"]),
                artId: node.attributes["coverArt"],
                genreIds: [],
                genreName: node.attributes["genre"],
                rating: rating(node.attributes["userRating"])
            )
        }
        .filter { !$0.id.isEmpty }
    }

    /// Songs from `getStarred2` / `getStarred`. Same response as albums; both are needed
    /// so an unlike done on the server can clear a local heart.
    static func parseStarredSongs(data: Data) throws -> [IngestSong] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let starred = root.firstChild(named: "starred2") ?? root.firstChild(named: "starred")
        let songs = starred?.children(named: "song") ?? []
        return songs.map { song($0) }.filter { !$0.id.isEmpty }
    }

    static func parseAlbumDetail(data: Data) throws -> (albums: [IngestAlbum], songs: [IngestSong]) {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let albumNode = root.firstChild(named: "album") else {
            return ([], [])
        }

        let album = IngestAlbum(
            id: albumNode.attributes["id"] ?? "",
            name: albumNode.attributes["name"] ?? albumNode.attributes["title"] ?? "",
            artistId: albumNode.attributes["artistId"],
            artistName: albumNode.attributes["artist"],
            year: intValue(albumNode.attributes["year"]),
            songCount: intValue(albumNode.attributes["songCount"]),
            artId: albumNode.attributes["coverArt"],
            genreName: albumNode.attributes["genre"],
            rating: rating(albumNode.attributes["userRating"])
        )

        let songs = albumNode.children(named: "song").map { song($0, in: album) }
        return ([album], songs)
    }

    /// Songs from any response that lists them as flat `<song>` nodes, such as
    /// `getRandomSongs`, `getSimilarSongs`, `getTopSongs`, or `getSongsByGenre`.
    static func parseSongList(data: Data) throws -> [IngestSong] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        return root.descendants(named: "song")
            .map { song($0) }
            .filter { !$0.id.isEmpty }
    }

    static func parsePlaylists(data: Data) throws -> [IngestPlaylist] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let playlistsNode = root.firstChild(named: "playlists")
        let playlistNodes = playlistsNode?.children(named: "playlist") ?? root.descendants(named: "playlist")

        return playlistNodes.map { node in
            let entries = node.children(named: "entry").compactMap { $0.attributes["id"] }
            return IngestPlaylist(
                id: node.attributes["id"] ?? "",
                name: node.attributes["name"] ?? "",
                songCount: intValue(node.attributes["songCount"]) ?? entries.count,
                owner: node.attributes["owner"],
                isPublic: node.attributes["public"] == "true",
                isSmart: isSmartPlaylist(node),
                isReadOnly: isReadOnlyPlaylist(node),
                songIds: entries.isEmpty ? nil : entries,
                artId: node.attributes["coverArt"]
            )
        }
    }

    static func parsePlaylistDetail(data: Data) throws -> [IngestPlaylist] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let playlistNode = root.firstChild(named: "playlist") else { return [] }
        let songIds = playlistNode.children(named: "entry").compactMap { $0.attributes["id"] }
        return [
            IngestPlaylist(
                id: playlistNode.attributes["id"] ?? "",
                name: playlistNode.attributes["name"] ?? "",
                songCount: songIds.count,
                owner: playlistNode.attributes["owner"],
                isPublic: playlistNode.attributes["public"] == "true",
                isSmart: isSmartPlaylist(playlistNode),
                isReadOnly: isReadOnlyPlaylist(playlistNode),
                songIds: songIds,
                artId: playlistNode.attributes["coverArt"]
            )
        ]
    }

    /// OpenSubsonic `readonly`: the playlist cannot be edited by the signed-in user, which
    /// covers both server-generated lists and other people's playlists. Absent means the
    /// server doesn't report it, and the spec says to assume editable.
    private static func isReadOnlyPlaylist(_ node: XmlNode) -> Bool {
        node.attributes["readonly"] == "true"
    }

    /// Nothing in the protocol says "smart", but `validUntil` — the point at which the
    /// server will regenerate the contents — is only meaningful for a list the server
    /// builds itself, so its presence is the closest thing to a marker.
    private static func isSmartPlaylist(_ node: XmlNode) -> Bool {
        !(node.attributes["validUntil"]?.isEmpty ?? true)
    }

    /// Songs embedded as `<entry>` nodes inside a playlist detail response (includes coverArt).
    static func parsePlaylistSongs(data: Data) throws -> [IngestSong] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let playlistNode = root.firstChild(named: "playlist") else { return [] }
        return playlistNode.children(named: "entry").map { song($0) }
    }

    static func parseSearch(data: Data) throws -> (artists: [SearchArtist], albums: [SearchAlbum], songs: [SearchSong]) {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let result = root.firstChild(named: "searchResult3") ?? root.firstChild(named: "searchResult") else {
            return ([], [], [])
        }

        let artists = result.children(named: "artist").map {
            SearchArtist(id: $0.attributes["id"] ?? "", name: $0.attributes["name"] ?? "")
        }
        let albums = result.children(named: "album").map {
            SearchAlbum(id: $0.attributes["id"] ?? "", name: $0.attributes["name"] ?? "", artistName: $0.attributes["artist"])
        }
        let songs = result.children(named: "song").map {
            SearchSong(
                id: $0.attributes["id"] ?? "",
                title: $0.attributes["title"] ?? "",
                artistName: $0.attributes["artist"],
                albumName: $0.attributes["album"]
            )
        }
        return (artists, albums, songs)
    }

    static func parsePodcasts(data: Data) throws -> [IngestPodcast] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let channels = root.firstChild(named: "podcasts")?.children(named: "channel") ?? root.descendants(named: "channel")
        return channels.compactMap { node in
            let id = node.attributes["id"] ?? ""
            let title = node.attributes["title"] ?? node.text
            // A feed that can't be reached for now keeps its episodes. One that never could
            // has no name either.
            guard !id.isEmpty, node.attributes["status"] != "error" || !title.isEmpty else { return nil }
            return IngestPodcast(
                id: id,
                title: title,
                description: node.attributes["description"],
                artId: firstNonEmpty(
                    node.attributes["coverArt"],
                    node.attributes["originalImageUrl"]
                )
            )
        }
    }

    static func parsePodcastEpisodes(data: Data, podcastId: String) throws -> [IngestPodcastEpisode] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        return root.descendants(named: "episode").compactMap { node in
            // The server lists episodes it hasn't downloaded, or no longer has. Those that play
            // do so by the id of their file.
            guard ["completed", nil].contains(node.attributes["status"]),
                  let id = firstNonEmpty(node.attributes["streamId"], node.attributes["id"]) else { return nil }
            return IngestPodcastEpisode(
                id: id,
                podcastId: podcastId,
                title: node.attributes["title"] ?? "",
                publishDate: dateValue(node.attributes["publishDate"] ?? node.attributes["created"]),
                duration: timeInterval(node.attributes["duration"]),
                artId: firstNonEmpty(
                    node.attributes["coverArt"],
                    node.attributes["originalImageUrl"]
                )
            )
        }
    }

    static func parseRadios(data: Data) throws -> [IngestRadio] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let stations = root.firstChild(named: "internetRadioStations")?.children(named: "internetRadioStation")
            ?? root.descendants(named: "internetRadioStation")
        return stations.map { node in
            IngestRadio(
                id: node.attributes["id"] ?? "",
                name: node.attributes["name"] ?? "",
                streamURL: node.attributes["streamUrl"],
                homepageURL: node.attributes["homePageUrl"],
                artId: node.attributes["coverArt"]
            )
        }
        .filter { !$0.id.isEmpty }
    }

    static func parseMusicFolders(data: Data) throws -> [RemoteMusicFolder] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let folders = root.firstChild(named: "musicFolders")?.children(named: "musicFolder") ?? []
        return folders.map { RemoteMusicFolder(id: $0.attributes["id"] ?? "", name: $0.attributes["name"] ?? "") }
    }

    /// What is at the top of a music folder: directories by first letter, then loose files.
    static func parseIndexes(data: Data) throws -> [DirectoryEntry] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let indexes = root.firstChild(named: "indexes") else { return [] }
        let folders = indexes.children(named: "index").flatMap { $0.children(named: "artist") }.map { node in
            DirectoryEntry(
                id: node.attributes["id"] ?? "",
                name: node.attributes["name"] ?? "",
                kind: .folder,
                coverArtId: node.attributes["coverArt"]
            )
        }
        let files = indexes.children(named: "child").map { node in
            DirectoryEntry(
                id: node.attributes["id"] ?? "",
                name: node.attributes["title"] ?? node.attributes["name"] ?? "",
                kind: node.attributes["isDir"] == "true" ? .folder : .song,
                coverArtId: node.attributes["coverArt"],
                artistName: node.attributes["artist"],
                albumName: node.attributes["album"],
                duration: timeInterval(node.attributes["duration"])
            )
        }
        return (folders + files).filter { !$0.id.isEmpty }
    }

    static func parseMusicDirectory(data: Data) throws -> [DirectoryEntry] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let directory = root.firstChild(named: "directory") else { return [] }

        let childNodes = directory.children
        return childNodes.compactMap { node in
            if node.name == "child" {
                let isDir = node.attributes["isDir"] == "true"
                return DirectoryEntry(
                    id: node.attributes["id"] ?? "",
                    name: node.attributes["title"] ?? node.attributes["name"] ?? "",
                    kind: isDir ? .folder : .song,
                    coverArtId: node.attributes["coverArt"],
                    artistName: node.attributes["artist"],
                    albumName: node.attributes["album"],
                    duration: timeInterval(node.attributes["duration"])
                )
            }

            let kind: DirectoryEntryKind?
            switch node.name {
            case "artist": kind = .artist
            case "album": kind = .album
            case "song": kind = .song
            case "directory", "folder": kind = .folder
            default: kind = nil
            }
            guard let kind else { return nil }
            return DirectoryEntry(
                id: node.attributes["id"] ?? node.attributes["name"] ?? node.text,
                name: node.attributes["name"] ?? node.attributes["title"] ?? node.text,
                kind: kind,
                coverArtId: node.attributes["coverArt"],
                artistName: node.attributes["artist"],
                albumName: node.attributes["album"],
                duration: timeInterval(node.attributes["duration"])
            )
        }
    }

    /// `getShares`, `createShare` and `updateShare` all answer with the same `<shares>`
    /// envelope, so one parser covers all three.
    static func parseShares(data: Data) throws -> [ShareRef] {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        let nodes = root.firstChild(named: "shares")?.children(named: "share") ?? root.descendants(named: "share")

        return nodes.compactMap { node -> ShareRef? in
            guard let id = node.attributes["id"], !id.isEmpty else { return nil }
            let entries = node.children(named: "entry")

            return ShareRef(
                id: id,
                url: node.attributes["url"].flatMap(URL.init(string:)),
                description: node.attributes["description"]?.nilIfEmpty,
                // Servers that leave `description` blank still name the first entry, and
                // an unlabelled row in the Shared list is worse than a track title.
                contentsLabel: entries.first?.attributes["title"] ?? entries.first?.attributes["name"],
                resourceType: shareResourceType(entries: entries),
                owner: node.attributes["username"]?.nilIfEmpty,
                created: dateValue(node.attributes["created"]),
                expires: dateValue(node.attributes["expires"]),
                lastVisited: dateValue(node.attributes["lastVisited"]),
                visitCount: intValue(node.attributes["visitCount"]) ?? 0,
                // Not part of the Subsonic protocol at any version; a backend that knows
                // better fills this in afterwards.
                isDownloadable: nil,
                entryCount: entries.count
            )
        }
    }

    /// Subsonic never states what a share points at, so it has to be read off the
    /// entries: a lone directory is an album, anything else is treated as tracks.
    private static func shareResourceType(entries: [XmlNode]) -> ShareResourceType? {
        guard entries.count == 1, let entry = entries.first else {
            return entries.isEmpty ? nil : .song
        }
        return entry.attributes["isDir"] == "true" ? .album : .song
    }

    static func parseCreatedPlaylistId(data: Data) throws -> String {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        if let playlist = root.firstChild(named: "playlist"), let id = playlist.attributes["id"] {
            return id
        }
        throw XmlParseError.unexpectedStructure("createPlaylist response missing id")
    }

    /// Parses classic `getLyrics` or OpenSubsonic `getLyricsBySongId` / structured lyrics.
    /// Synced lines are rendered as LRC (`[mm:ss.xx]text`, with word tags where the server
    /// has them) so timestamps survive the plain-text lyrics pipeline.
    static func parseLyrics(data: Data) throws -> String? {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)

        // OpenSubsonic structured lyrics: <lyricsList><structuredLyrics><line>...</line></structuredLyrics></lyricsList>
        // Preferred over the classic element because a response can carry both and
        // only this one can be timestamped.
        if let list = root.firstChild(named: "lyricsList") {
            // Asking for word timings also brings translations and pronunciations, which
            // servers leave out otherwise.
            let structured = list.descendants(named: "structuredLyrics")
                .filter { ($0.attributes["kind"] ?? "main") == "main" }
            var lines: [String] = []
            for block in structured {
                let offset = Int(block.attributes["offset"] ?? "") ?? 0
                let lineNodes = block.children(named: "line")
                let cueLines = Dictionary(grouping: block.children(named: "cueLine")) { $0.attributes["index"] ?? "" }
                if !lineNodes.isEmpty {
                    for (index, node) in lineNodes.enumerated() {
                        guard let start = node.attributes["start"], let milliseconds = Int(start) else {
                            lines.append(node.text)
                            continue
                        }
                        // Positive means the lyrics appear sooner, as with an LRC `[offset:]`.
                        let text = cueLines[String(index)].flatMap { wordTaggedText($0, offset: offset) } ?? node.text
                        lines.append(LyricsParser.timestamp(forMilliseconds: milliseconds - offset) + text)
                    }
                } else {
                    let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { lines.append(text) }
                }
            }
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { return joined }
        }

        if let lyricsNode = root.firstChild(named: "lyrics") {
            let text = lyricsNode.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }

        return nil
    }

    /// A line's `cueLine` elements as text with word tags. There is one element per voice,
    /// the lead first. Nil when the timings don't fit the text, so the plain line is used.
    private static func wordTaggedText(_ cueLines: [XmlNode], offset: Int) -> String? {
        var voices: [String] = []
        for cueLine in cueLines {
            // Positions count bytes of `value`. The text of the `cue` elements is no help:
            // this parser trims it, and some of them are just the space between two words.
            let bytes = Array((cueLine.attributes["value"] ?? "").utf8)
            var text = ""
            var position = 0

            func append(upTo end: Int) -> Bool {
                guard position <= end, end <= bytes.count,
                      let part = String(bytes: bytes[position..<end], encoding: .utf8) else { return false }
                text += part
                position = end
                return true
            }

            let cues = cueLine.children(named: "cue")
            for (index, cue) in cues.enumerated() {
                guard let start = intValue(cue.attributes["start"]),
                      let first = intValue(cue.attributes["byteStart"]),
                      let last = intValue(cue.attributes["byteEnd"]),
                      append(upTo: first)
                else { return nil }
                text += LyricsParser.wordTag(forMilliseconds: start - offset)
                guard append(upTo: last + 1) else { return nil }
                // The next word's tag ends this one, unless there is a pause or untimed
                // text between them.
                let next = cues.indices.contains(index + 1) ? cues[index + 1] : nil
                if let end = intValue(cue.attributes["end"]),
                   next == nil || intValue(next?.attributes["start"]) != end || intValue(next?.attributes["byteStart"]) != position {
                    text += LyricsParser.wordTag(forMilliseconds: end - offset)
                }
            }
            guard !cues.isEmpty, append(upTo: bytes.count) else { return nil }
            voices.append(text)
        }
        // A line break would end the LRC line.
        return voices.joined(separator: " ").components(separatedBy: .newlines).joined(separator: " ")
    }

    static func parseSong(data: Data) throws -> IngestSong? {
        try checkForError(data: data)
        let root = try GenericXmlParser().parse(data: data)
        guard let songNode = root.firstChild(named: "song") else { return nil }
        // getSong always states starring: missing `starred` means unliked.
        return song(songNode, favoriteAbsentMeans: false)
    }

    /// Maps a `<song>` / `<entry>` node, which carries the same attributes wherever it
    /// appears. `album` supplies the fields a song nested in an album detail response
    /// leaves off, since the parent already states them.
    ///
    /// `favoriteAbsentMeans` controls how a missing `starred` attribute is read:
    /// `false` for getSong (authoritative), `nil` for album/list payloads that may omit it.
    private static func song(
        _ node: XmlNode,
        in album: IngestAlbum? = nil,
        favoriteAbsentMeans: Bool? = nil
    ) -> IngestSong {
        let isFavorite: Bool?
        if node.attributes["starred"] != nil {
            isFavorite = true
        } else {
            isFavorite = favoriteAbsentMeans
        }
        return IngestSong(
            id: node.attributes["id"] ?? "",
            title: node.attributes["title"] ?? "",
            albumId: album?.id ?? node.attributes["albumId"],
            albumName: album?.name ?? node.attributes["album"],
            artistId: node.attributes["artistId"] ?? album?.artistId,
            artistName: node.attributes["artist"] ?? album?.artistName,
            trackNumber: intValue(node.attributes["track"]),
            discNumber: intValue(node.attributes["discNumber"]),
            duration: timeInterval(node.attributes["duration"]),
            artId: node.attributes["coverArt"] ?? album?.artId,
            bitrate: intValue(node.attributes["bitRate"]),
            format: node.attributes["suffix"] ?? node.attributes["contentType"],
            playCount: intValue(node.attributes["playCount"]),
            rating: rating(node.attributes["userRating"]),
            isFavorite: isFavorite,
            replayGain: node.firstChild(named: "replayGain").map { gain in
                ReplayGainTags(
                    trackGain: doubleValue(gain.attributes["trackGain"]),
                    trackPeak: doubleValue(gain.attributes["trackPeak"]),
                    albumGain: doubleValue(gain.attributes["albumGain"]),
                    albumPeak: doubleValue(gain.attributes["albumPeak"])
                )
            },
            sampleRate: intValue(node.attributes["samplingRate"]),
            bitDepth: intValue(node.attributes["bitDepth"])
        )
    }

    /// The signed-in user's 0–5 rating. Parsed as a double because most servers send
    /// "4" but some send "4.0", which `Int(_:)` rejects outright.
    private static func rating(_ raw: String?) -> Int? {
        guard let raw, let value = Double(raw) else { return nil }
        return max(0, min(5, Int(value.rounded())))
    }

    private static func intValue(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty else { return nil }
        return Int(raw)
    }

    private static func doubleValue(_ raw: String?) -> Double? {
        raw.flatMap(Double.init)
    }

    private static func timeInterval(_ raw: String?) -> TimeInterval? {
        guard let raw, let value = Double(raw) else { return nil }
        return value
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        for value in values {
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    /// Go's `encoding/xml` writes timestamps as RFC 3339 *Nano*, so a value may or may
    /// not carry fractional seconds depending on what was stored.
    private static func dateValue(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
