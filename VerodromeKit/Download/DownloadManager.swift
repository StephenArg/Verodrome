import Foundation

public actor DownloadManager: DownloadManaging {
    private let urlProvider: any StreamURLProviding
    private let cache: any PlayableFileCaching
    private let maxConcurrent: Int
    /// Optional override for tests; production looks up the song's `contentType` in the library.
    private let contentTypeProvider: (@Sendable (String, PlayableRef.Kind) async -> String?)?
    private var isOffline: Bool
    private var pending: [Request] = []
    /// Downloads held back until the network policy allows them. Kept apart from
    /// `pending` so a metered connection can't starve the queue: these never reach
    /// `pump()` until `setNetworkPolicy` releases them.
    private var deferred: [Request] = []
    private var wifiOnly = true
    /// Starts false so Wi‑Fi-only downloads wait until `DownloadNetworkPolicy` has
    /// confirmed an unmetered path. Starting true would race the first cellular
    /// enqueue past the gate before the path monitor answered.
    private var isUnmetered = false
    /// Transfers that haven't ended, the cancelled ones that are still winding down included.
    private var activeCount = 0
    /// Transfers running right now.
    private var inFlight: [String: Transfer] = [:]

    private struct Request {
        let id: String
        let kind: PlayableRef.Kind
        /// What the file is kept for. A download asked for while a prefetch of the same track
        /// is queued or running takes that transfer over by changing this.
        var reason: CacheReason
        /// Fetched for the player, which needs it on any connection.
        var isPrefetch: Bool
        /// "Download Now": runs on any connection.
        var isForced = false
    }

    private struct Transfer {
        /// Tells this transfer from a later one of the same song, so that one that was
        /// cancelled can't clear up after its successor.
        let token = UUID()
        var request: Request
        /// Its file is in place, and only covers and lyrics are still being looked up.
        var isStored = false
        /// Made with the transfer, so there is something to cancel from the first moment.
        let session = ProgressDownloadSession()
    }

    public init(
        urlProvider: any StreamURLProviding,
        cache: any PlayableFileCaching,
        maxConcurrent: Int = 4,
        isOffline: Bool = false,
        contentTypeProvider: (@Sendable (String, PlayableRef.Kind) async -> String?)? = nil
    ) {
        self.urlProvider = urlProvider
        self.cache = cache
        self.maxConcurrent = maxConcurrent
        self.isOffline = isOffline
        self.contentTypeProvider = contentTypeProvider
    }

    public func setOffline(_ offline: Bool) async {
        isOffline = offline
        if offline { await cancelAll() }
    }

    /// Sets whether downloads may run right now: releases what was waiting on the answer, or
    /// puts queued and running downloads on hold. Queue-window prefetch is never held by
    /// this policy.
    public func setNetworkPolicy(wifiOnlyAutomatic: Bool, isUnmetered: Bool) async {
        self.wifiOnly = wifiOnlyAutomatic
        self.isUnmetered = isUnmetered
        if allowsDownloads {
            await releaseDeferred()
        } else {
            await holdDownloads()
        }
    }

    private func releaseDeferred() async {
        guard !deferred.isEmpty else { return }
        let released = deferred.filter { request in
            inFlight[request.id] == nil && !pending.contains { $0.id == request.id }
        }
        deferred.removeAll()
        pending.append(contentsOf: released)
        await MainActor.run {
            for request in released { DownloadCenter.shared.enqueued(playableId: request.id) }
        }
        await pump()
    }

    private func holdDownloads() async {
        let running = inFlight.values.filter { !$0.isStored && isHeld($0.request) }
        for transfer in running {
            inFlight[transfer.request.id] = nil
            transfer.session.cancel()
        }
        let held = running.map(\.request) + pending.filter(isHeld)
        guard !held.isEmpty else { return }
        pending.removeAll(where: isHeld)
        deferred.insert(contentsOf: held, at: 0)
        await MainActor.run {
            for request in held { DownloadCenter.shared.deferDownload(playableId: request.id) }
        }
    }

    private func isHeld(_ request: Request) -> Bool {
        !allowsDownloads && !request.isForced && !request.isPrefetch
    }

    /// Downloads still waiting on Wi-Fi, for tests and diagnostics.
    public var deferredIds: [String] { deferred.map(\.id) }

    private var allowsDownloads: Bool { !wifiOnly || isUnmetered }

    /// Queues a download. When Wi-Fi-only is on and the connection is metered, pinned
    /// downloads wait with a gray glyph until Wi-Fi returns — unless `force` is set, which
    /// is what a "Download Now" tap on a waiting track uses.
    public func enqueue(
        playableId: String,
        kind: PlayableRef.Kind,
        reason: CacheReason,
        force: Bool = false
    ) async {
        if isOffline { return }
        // Must match `downloadOne`'s storage key: lossy tracks requested as MP3 or AAC still
        // land under `.original`. Checking the setting quality alone re-downloads the
        // whole keep window on every queue advance.
        let storedQuality = await storageQuality(for: playableId, kind: kind, reason: reason)
        if let existingURL = cache.fileURL(forPlayableId: playableId, kind: kind, quality: storedQuality) {
            cache.touchPlayable(id: playableId, kind: kind, reason: reason)
            // The file is already here but the library may not know it — a queue
            // prefetch that later gets pinned, or a cache written before this ran.
            await recordCompletion(id: playableId, kind: kind, reason: reason)
            // Audio may have landed before lyrics caching existed (or while prefetch
            // skipped lyrics). Fill the sidecar without re-downloading the track.
            if kind == .song {
                await cacheLyricsIfNeeded(
                    id: playableId,
                    embedded: EmbeddedTagExtractor.lyrics(from: existingURL)
                )
            }
            return
        }
        // A prefetch of this track may already be queued or running. Upgrade it rather
        // than drop the request: an explicit download arriving mid-prefetch would
        // otherwise be swallowed and never recorded as a download at all.
        if let running = inFlight[playableId] {
            if force { inFlight[playableId]?.request.isForced = true }
            if reason.isUserPinnedReason, !running.request.reason.isUserPinnedReason {
                inFlight[playableId]?.request.reason = reason
                await MainActor.run { DownloadCenter.shared.enqueued(playableId: playableId) }
            }
            return
        }
        if let index = pending.firstIndex(where: { $0.id == playableId }) {
            if force { pending[index].isForced = true }
            if reason.isUserPinnedReason, !pending[index].reason.isUserPinnedReason {
                pending[index].reason = reason
                await MainActor.run { DownloadCenter.shared.enqueued(playableId: playableId) }
            }
            return
        }
        var request = Request(
            id: playableId,
            kind: kind,
            reason: reason,
            isPrefetch: !reason.isUserPinnedReason,
            isForced: force
        )
        let waiting = deferred.firstIndex { $0.id == playableId }
        if isHeld(request) {
            guard waiting == nil else { return }
            deferred.append(request)
            await MainActor.run { DownloadCenter.shared.deferDownload(playableId: playableId) }
            return
        }
        if let waiting {
            // The player is about to fetch a song that was waiting for Wi-Fi. That file is
            // the download, too.
            let held = deferred.remove(at: waiting)
            if request.isPrefetch { request.reason = held.reason }
        }
        pending.append(request)
        // A user download of a whole album leaves most tracks waiting behind
        // `maxConcurrent`; without this they would show no state at all until they start.
        if request.reason.isUserPinnedReason {
            await MainActor.run { DownloadCenter.shared.enqueued(playableId: playableId) }
        }
        await pump()
    }

    public func cancel(playableId: String) async {
        pending.removeAll { $0.id == playableId }
        deferred.removeAll { $0.id == playableId }
        inFlight.removeValue(forKey: playableId)?.session.cancel()
        await MainActor.run {
            DownloadCenter.shared.clearActive(playableId: playableId)
        }
    }

    public func cancelAll() async {
        pending.removeAll()
        deferred.removeAll()
        let running = inFlight.values
        inFlight.removeAll()
        for transfer in running {
            transfer.session.cancel()
        }
        await MainActor.run {
            DownloadCenter.shared.clearAllActive()
        }
    }

    public func cancelPending(reason: CacheReason, except keep: Set<String>) async {
        pending.removeAll { $0.reason == reason && !keep.contains($0.id) }
        guard reason == .queuePrefetch else { return }
        // One the user wants to keep stays, but the player no longer needs it right away.
        for index in pending.indices where pending[index].isPrefetch && !keep.contains(pending[index].id) {
            pending[index].isPrefetch = false
        }
        if !allowsDownloads { await holdDownloads() }
    }

    public func retryFailed() async {
        let failed = await MainActor.run { () -> Set<String> in
            let ids = DownloadCenter.shared.failedIds
            DownloadCenter.shared.clearFailed()
            return ids
        }
        for id in failed {
            await enqueue(playableId: id, kind: .song, reason: .userDownload)
        }
        await pump()
    }

    private func pump() async {
        while activeCount < maxConcurrent, !pending.isEmpty, !isOffline {
            let transfer = Transfer(request: pending.removeFirst())
            activeCount += 1
            inFlight[transfer.request.id] = transfer
            Task { await self.downloadOne(transfer) }
        }
    }

    /// False once the transfer was cancelled or put on hold.
    private func isRunning(_ transfer: Transfer) -> Bool {
        inFlight[transfer.request.id]?.token == transfer.token
    }

    private func downloadOne(_ transfer: Transfer) async {
        let id = transfer.request.id
        let kind = transfer.request.kind
        let isPrefetch = transfer.request.isPrefetch
        defer {
            activeCount -= 1
            if isRunning(transfer) { inFlight.removeValue(forKey: id) }
            Task { await self.pump() }
        }
        guard isRunning(transfer) else { return }
        // `DownloadCenter` is the UI's view of downloads the user asked for. A queue
        // prefetch reported here puts a progress ring on whatever rows happen to be on
        // screen and an entry in the Downloads list's In Progress section.
        let reportsProgress = !isPrefetch
        if reportsProgress {
            await MainActor.run { DownloadCenter.shared.begin(playableId: id) }
        }
        do {
            let quality = await downloadQuality(of: id, isPrefetch: isPrefetch)
            let contentType = await songContentType(for: id, kind: kind)
            let resolved = AudioTranscodeResolver.resolve(quality: quality, contentType: contentType)
            let download = try await TranscodeDownload.fetch(
                id: id,
                maxBitrate: resolved.maxBitRate,
                format: resolved.format ?? .original,
                from: urlProvider,
                session: transfer.session
            ) { progress in
                guard reportsProgress else { return }
                Task { @MainActor in
                    DownloadCenter.shared.update(playableId: id, progress: progress)
                }
            }
            guard isRunning(transfer) else {
                try? FileManager.default.removeItem(at: download.file)
                return
            }
            // Re-read the reason: the user may have asked for this track while the
            // prefetch that started it was still transferring.
            let reason = inFlight[id]?.request.reason ?? transfer.request.reason
            // Store under the quality that was actually fetched so playback can seek
            // the matching local file without hitting the live stream again.
            let storedQuality = download.quality
            _ = try cache.storePlayable(
                id: id,
                kind: kind,
                from: download.file,
                reason: reason,
                quality: storedQuality
            )
            inFlight[id]?.isStored = true
            if let localURL = cache.fileURL(forPlayableId: id, kind: kind, quality: storedQuality) {
                let extracted = EmbeddedTagExtractor.extract(from: localURL)
                // An episode shows its podcast's cover.
                if kind == .song, let artData = extracted.artworkData {
                    let artId = "embedded-\(id)"
                    if let artManager = await MainActor.run(body: { VerodromeKit.shared.artworkDownloadManager }) {
                        await artManager.storeEmbeddedArtwork(artId: artId, data: artData)
                    }
                    await MainActor.run {
                        if let song = VerodromeKit.shared.song(playableId: id) {
                            if song.artworkToken == nil || song.artworkToken?.isEmpty == true {
                                song.artworkToken = artId
                            }
                            if song.album?.artworkToken == nil || song.album?.artworkToken?.isEmpty == true {
                                song.album?.artworkToken = artId
                            }
                            try? VerodromeKit.shared.repository()?.save()
                        }
                    }
                }
                // Queue-window tracks and pinned downloads both need a lyrics sidecar so
                // playback can show lyrics offline / without another server round-trip.
                if kind == .song {
                    await cacheLyricsIfNeeded(id: id, embedded: extracted.lyrics)
                }
            }
            await recordCompletion(id: id, kind: kind, reason: reason)
            if reason.isUserPinnedReason {
                await MainActor.run { DownloadCenter.shared.complete(playableId: id) }
            } else if reason == .queuePrefetch {
                // A just-landed prefetch can push the cache over the byte cap; reevaluate
                // immediately so priority eviction runs without waiting for the next skip.
                await MainActor.run {
                    NotificationCenter.default.post(name: .queueCacheReevaluate, object: nil)
                }
            }
        } catch is CancellationError {
            // Cancelled by the user, offline mode or the Wi-Fi setting, which left the UI
            // the way it should be.
        } catch {
            // Nor is a failure of a cancelled one anything to show.
            guard isRunning(transfer), let request = inFlight[id]?.request else { return }
            if request.reason.isUserPinnedReason {
                await MainActor.run { DownloadCenter.shared.fail(playableId: id) }
            }
        }
    }

    private func downloadQuality(of id: String, isPrefetch: Bool) async -> AudioTranscodeQuality {
        await MainActor.run {
            let store = SettingsStore.shared
            // Queue prefetch should match what playback will ask for, so seeks hit disk.
            if isPrefetch {
                return store.streamingQuality(forPlayableId: id)
            }
            if store.onlyComesAsOriginal(id) { return .original }
            return AACSupport.shared.usable(
                store.downloadTranscodeQuality,
                on: AACSupport.shared.server(ofPlayableId: id)
            )
        }
    }

    private func storageQuality(
        for id: String,
        kind: PlayableRef.Kind,
        reason: CacheReason
    ) async -> AudioTranscodeQuality {
        let quality = await downloadQuality(of: id, isPrefetch: reason == .queuePrefetch)
        let contentType = await songContentType(for: id, kind: kind)
        return AudioTranscodeResolver.storageQuality(requested: quality, contentType: contentType)
    }

    private func songContentType(for id: String, kind: PlayableRef.Kind) async -> String? {
        if let contentTypeProvider {
            return await contentTypeProvider(id, kind)
        }
        guard kind == .song else { return nil }
        return await MainActor.run { VerodromeKit.shared.song(playableId: id)?.contentType }
    }

    /// Best-effort lyrics sidecar for a song on disk (prefetch or pinned). Failures never fail the download.
    private func cacheLyricsIfNeeded(id: String, embedded: String?) async {
        let lyricsCache = await MainActor.run { VerodromeKit.shared.lyricsCache }
        guard let lyricsCache else { return }
        if let cached = lyricsCache.load(id: id) {
            await MainActor.run {
                _ = LyricsExplicitEvaluator.applyToLibrary(playableId: id, lyrics: cached)
            }
            return
        }

        let request = await MainActor.run { VerodromeKit.shared.lyricsRequest(forPlayableId: id) }
        let lrcLibQuery = await MainActor.run { () -> LrcLibClient.Query? in
            guard SettingsStore.shared.loadUserSettings().lrcLibLyricsEnabled,
                  let song = VerodromeKit.shared.song(playableId: id)
            else { return nil }
            let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = song.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, !artist.isEmpty else { return nil }
            return LrcLibClient.Query(
                trackName: title,
                artistName: artist,
                albumName: song.albumTitle,
                duration: song.playDuration > 0 ? song.playDuration : nil
            )
        }
        let text = await LyricsLookup.resolve(
            playableId: id,
            cache: lyricsCache,
            fetchFromServer: request,
            fetchFromLrcLib: lrcLibQuery.map { query in
                { await LrcLibClient.shared.fetchLyrics(query: query) }
            },
            embeddedLyrics: { embedded }
        )
        if let text {
            await MainActor.run {
                _ = LyricsExplicitEvaluator.applyToLibrary(playableId: id, lyrics: text)
            }
        }
    }

    /// Records the landed file on the library model. `relFilePath` is what the rest of
    /// the app reads as "downloaded", so it must only be written once bytes are on disk.
    ///
    /// Only pinned reasons are recorded. A queue prefetch is a temporary cache the
    /// policy manager can delete at any time, so writing it here would show the track
    /// as downloaded in the Downloads list and every row glyph — and `isDownloadRequested`
    /// would make the row's button offer to *remove* a download the user never asked for.
    /// The prefetch's own bookkeeping lives in the cache's metadata, which is what the
    /// prune loops read.
    private func recordCompletion(id: String, kind: PlayableRef.Kind, reason: CacheReason) async {
        guard reason.isUserPinnedReason else { return }
        guard kind == .song else { return }
        let fileURL = AudioTranscodeQuality.allCases.lazy
            .compactMap { self.cache.fileURL(forPlayableId: id, kind: kind, quality: $0) }
            .first
        guard let fileURL else { return }
        let relPath = "\(kind.rawValue)/\(id)"
        let size = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        await MainActor.run {
            guard let repository = VerodromeKit.shared.repository(),
                  let song = VerodromeKit.shared.song(playableId: id)
            else { return }
            song.relFilePath = relPath
            song.size = song.size ?? size
            song.cacheTouchedDate = .now
            song.cacheReason = reason
            song.isUserPinned = true
            try? repository.save()
        }
    }
}
