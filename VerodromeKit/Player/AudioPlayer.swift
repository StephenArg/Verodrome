import AudioStreaming
import Foundation
import Combine

@MainActor
public final class AudioPlayer: ObservableObject {
    /// A track that could not be loaded because the network was unavailable, kept so it
    /// can be re-attempted at the same position once connectivity returns. Only reachable
    /// from an active play request, so restoring it always means resuming audio.
    private struct StalledTrack {
        let itemId: String
        let position: TimeInterval
        let stalledAt: Date
        /// Cleared by a pause: the user doesn't want music starting by itself any more.
        var retriesItself = true
    }

    private static let maxConsecutiveFailures = 5
    /// How long a stalled track stays armed to restart by itself when the connection
    /// returns. Enough to ride out a tunnel or a dead zone. Past it, music starting out
    /// of nowhere is a surprise, so the track waits for the play button instead.
    private static let stalledRetryWindow: TimeInterval = 10 * 60

    public let queueHandler: PlayQueueHandler
    public let backend: BackendAudioPlayer
    private let settings: () -> UserSettings
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    private var scrobbleSyncer: ScrobbleSyncer?
    @Published public private(set) var nowPlaying: QueueItem?
    @Published public var lyrics: String = ""
    /// True once a lyrics lookup for the current track has finished, whether or not it
    /// found anything. Lets the UI tell "still searching" apart from "this track has none".
    @Published public private(set) var lyricsLoaded = false
    /// Non-empty while playback is stalled and waiting on something the user can see.
    @Published public private(set) var statusMessage: String = ""
    private var isAdvancing = false
    private var consecutivePlayFailures = 0
    private var stalled: StalledTrack?
    private var deferredWorkTask: Task<Void, Never>?
    /// Track a lyrics lookup is currently in flight for, so the deferred pass and an
    /// on-demand request from the UI can't duplicate the work.
    private var lyricsFetchItemId: String?
    /// Item the engine was last asked to preload for a gapless / crossfade join, so a
    /// queue edit can tell whether the preloaded track is still the one coming up.
    private var preloadedNextItemId: String?
    private var preloadInvalidationTask: Task<Void, Never>?
    /// Bumped when a wholly new context is about to replace the queue. Finish / gapless
    /// handlers that still belong to the outgoing stream compare against this so they
    /// cannot `advance()` the queue we are installing (e.g. Shuffle All while the
    /// previous track hits EOF during stream-URL resolution).
    private var playbackEpoch = 0
    /// Epoch of the stream that successfully began playing. Stale finish callbacks from
    /// before `playbackEpoch` moved on are ignored even if they already passed the
    /// backend's URL guard.
    private var activePlaybackEpoch = 0
    /// Bumped on every `playCurrent` so a rapid skip can abandon an in-flight URL
    /// resolve instead of hard-starting a track the user already left.
    private var playLoadID = 0
    /// The queue row the engine's clock belongs to. Between a skip and the new song's first
    /// sound the clock is still the last song's, and must not count as a play of the new one.
    private var clockEntryId: UUID?
    /// Goes up with every track loaded or parked, so launch and account switches can tell
    /// whether anything was started while they waited for the server.
    var loadCount: Int { playLoadID }

    public init(queueHandler: PlayQueueHandler, backend: BackendAudioPlayer, settings: @escaping () -> UserSettings) {
        self.queueHandler = queueHandler
        self.backend = backend
        self.settings = settings
        backend.onTrackFinished = { [weak self] in Task { @MainActor in self?.handleTrackFinished() } }
        backend.onTrackAdvancedGaplessly = { [weak self] in Task { @MainActor in self?.handleEngineAdvance() } }
        backend.onPlaybackError = { [weak self] error in
            Task { @MainActor in self?.handlePlaybackError(error) }
        }
        backend.onProgress = { [weak self] elapsed, duration in
            guard let self, let item = self.nowPlaying, !item.isLiveStream,
                  item.entryId == self.clockEntryId, !self.backend.isLoadingTrack else { return }
            self.scrobbleSyncer?.trackProgress(item: item, elapsed: elapsed, duration: duration)
        }
        // Use the *emitted* index, not `queueHandler.currentItem`. `@Published` can
        // deliver to subscribers before the stored property updates, and during shuffle
        // the queue has already been swapped — reading the stale index picks the wrong
        // song and sticks it on the player title while audio keeps playing the original.
        queueHandler.$currentIndex.sink { [weak self] newIndex in
            guard let self else { return }
            let queue = self.queueHandler.activeQueue
            guard queue.indices.contains(newIndex) else { return }
            let item = queue[newIndex]
            // Ignore index-only reshuffles of the same track (e.g. toggle shuffle).
            guard item.id != self.nowPlaying?.id else { return }
            self.nowPlaying = item
        }.store(in: &cancellables)
        NetworkMonitor.shared.$isConnected
            .removeDuplicates()
            .sink { [weak self] connected in
                guard connected else { return }
                Task { @MainActor in self?.handleConnectivityRestored() }
            }
            .store(in: &cancellables)
        observers.append(
            NotificationCenter.default.addObserver(forName: .offlineModeChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.settings().isOfflineMode else { return }
                    self.retryStalledPlayback(trigger: "offline mode disabled")
                }
            }
        )
        observers.append(
            NotificationCenter.default.addObserver(forName: .verodromeQueueChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleQueueChanged() }
            }
        )
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    public func attachScrobbleSyncer(_ syncer: ScrobbleSyncer) {
        scrobbleSyncer = syncer
    }

    /// - Parameters:
    ///   - fetchesLyrics: whether a parked track may ask the network for lyrics.
    ///   - resuming: the same listen going on after a pause or a dropped connection, and not
    ///     another play of the song.
    public func playCurrent(
        startAt: TimeInterval = 0,
        paused: Bool = false,
        fetchesLyrics: Bool = true,
        resuming: Bool = false
    ) async {
        guard let item = queueHandler.currentItem else {
            PlayTrace.error("playCurrent — no current item")
            return
        }
        PlayTrace.mark("AudioPlayer.playCurrent enter", details: "\(item.title) id=\(item.playableId) startAt=\(Int(startAt)) paused=\(paused)")
        playLoadID += 1
        let loadID = playLoadID
        clockEntryId = nil
        if !resuming { scrobbleSyncer?.startNewPlay() }
        nowPlaying = item
        lyrics = ""
        lyricsLoaded = false
        // `backend.play` drops any pending next entry, and this track's own preload is
        // scheduled below — a queue-edit repreload from the old track must not land now.
        preloadInvalidationTask?.cancel()
        preloadedNextItemId = nil
        let user = settings()
        // Parked tracks stay out of the engine entirely (see `BackendAudioPlayer.park`).
        // Play reloads them from the parked position.
        if paused {
            deferredWorkTask?.cancel()
            consecutivePlayFailures = 0
            stalled = nil
            statusMessage = ""
            backend.park(item: item, at: startAt)
            log(.info, "Parked \(item.title) paused at \(Int(startAt))s")
            applyLocalLyricsIfAvailable(for: item)
            if fetchesLyrics, user.showLyricsWhenAvailable, lyrics.isEmpty {
                Task { await fetchLyrics(for: item, allowNetwork: true) }
            }
            return
        }
        let (bitrate, format) = resolvedStreamParams(for: item)
        PlayTrace.mark("settings loaded", details: "bitrate=\(bitrate.map(String.init) ?? "nil") format=\(format) eq=\(user.equalizerEnabled) cellular=\(NetworkMonitor.shared.usesCellularQuality)")
        // Repeat-one must not gapless-queue the next track — AudioStreaming would
        // auto-start it at EOF and bypass our replay path.
        let repeatOne = queueHandler.repeatMode == .one
        backend.configure(
            equalizerEnabled: user.equalizerEnabled,
            replayGainEnabled: user.replayGainEnabled,
            equalizerBands: user.equalizerBands,
            gaplessEnabled: user.gaplessPlaybackEnabled && !repeatOne,
            crossfadeSeconds: (user.crossfadeEnabled && !repeatOne) ? user.crossfadeDurationSeconds : 0
        )
        backend.setRepeatOne(repeatOne)
        applyReplayGain(for: item)
        backend.isOfflineMode = user.isOfflineMode
        PlayTrace.mark("backend.configure done")
        let epoch = playbackEpoch
        do {
            try await backend.play(
                item: item,
                maxBitrate: bitrate,
                format: format,
                startAt: startAt,
                isStillCurrent: { [weak self] in self?.playLoadID == loadID }
            )
            // A newer skip or `play(items:)` may have abandoned this load while the URL
            // was in flight.
            guard loadID == playLoadID, epoch == playbackEpoch else {
                PlayTrace.mark("playCurrent discarded — superseded")
                return
            }
            activePlaybackEpoch = epoch
            clockEntryId = item.entryId
            consecutivePlayFailures = 0
            stalled = nil
            statusMessage = ""
            PlayTrace.mark("backend.play returned OK")
        } catch {
            guard epoch == playbackEpoch else { return }
            PlayTrace.error("backend.play failed", details: "\(error)")
            handleLoadFailure(for: item, position: startAt, error: error)
            return
        }
        // Don't hold first-audio behind lyrics / scrobble / gapless preload.
        // Local lyrics (disk / ID3) load immediately so offline covers aren't blank;
        // the network pass stays deferred with the rest of the post-play work.
        applyLocalLyricsIfAvailable(for: item)
        let showLyrics = user.showLyricsWhenAvailable
        scheduleDeferredWork(for: item, showLyrics: showLyrics && lyrics.isEmpty)
    }

    /// Post-play work shared by `playCurrent()` and `handleEngineAdvance()`: cache
    /// re-evaluation, gapless preload of the *following* track, and lyrics.
    /// Runs after a short delay so the new stream can claim bandwidth first.
    private func scheduleDeferredWork(
        for item: QueueItem,
        showLyrics: Bool? = nil
    ) {
        let user = settings()
        let showLyrics = showLyrics ?? user.showLyricsWhenAvailable
        // Rapid skips would otherwise stack up prefetch passes for tracks we left behind.
        deferredWorkTask?.cancel()
        deferredWorkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            PlayTrace.mark("post-play deferred work scheduled (1.5s)")
            // Let the stream claim bandwidth before queue-prefetch downloads start.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            PlayTrace.mark("post-play deferred work running")
            NotificationCenter.default.post(name: .verodromeQueueCacheReevaluate, object: nil)
            // Resolve against the *upcoming* track; the current item's format may differ.
            await self.preloadUpcoming()
            PlayTrace.mark("preloadUpcoming done")
            await self.refreshSongUserState(for: item)
            PlayTrace.mark("refreshSongUserState done")
            if showLyrics {
                await self.fetchLyrics(for: item, allowNetwork: true)
                PlayTrace.mark("fetchLyrics done", details: "len=\(self.lyrics.count)")
            } else if user.showLyricsWhenAvailable, user.wordByWordLyricsEnabled {
                await self.recheckStoredLyrics(for: item)
            }
        }
    }

    /// True when the track cannot possibly be streamed right now, so failing over to
    /// another uncached queue item is pointless.
    private var isEffectivelyOffline: Bool {
        settings().isOfflineMode || !NetworkMonitor.shared.isConnected
    }

    /// `backend.play` threw before audio started — a missing URL, or offline with no
    /// cached file. Fail over to a cached neighbour when there is one, otherwise park.
    private func handleLoadFailure(for item: QueueItem, position: TimeInterval, error: Error) {
        if isEffectivelyOffline {
            if let index = nextCachedIndex() {
                PlayTrace.mark("offline — jumping to cached queue item", details: "index=\(index)")
                consecutivePlayFailures = 0
                queueHandler.jump(to: index)
                Task { await playCurrent() }
                return
            }
            stall(item: item, position: position, reason: "Nothing cached nearby: \(error)")
            return
        }
        consecutivePlayFailures += 1
        // Skip broken items, but bail out before an infinite failure loop.
        if consecutivePlayFailures < Self.maxConsecutiveFailures, queueHandler.activeQueue.count > 1 {
            playNext()
        } else {
            consecutivePlayFailures = 0
            backend.stop()
            statusMessage = "Can't play this track"
            log(.error, "Gave up loading \(item.title) after \(Self.maxConsecutiveFailures) failures: \(error)")
        }
    }

    /// The streaming engine failed after we handed it a URL. It is now in its `.error`
    /// state where `resume()` does nothing, so remember where we were and wait.
    ///
    /// Every recovery below ends in playback, so it only runs while the user wants
    /// audio. A paused stream keeps its request open, and that connection dropping
    /// hours later (a Wi-Fi handoff, a server timeout) lands here too. Retrying or
    /// skipping then would start music the user paused long ago.
    private func handlePlaybackError(_ error: AudioPlayerError) {
        guard let item = nowPlaying else { return }
        let position = backend.currentTime
        guard backend.wantsPlayback else {
            // The engine is in `.error`, so play reloads from `position` on its own.
            log(.info, "Stream for paused \(item.title) dropped at \(Int(position))s; it will reload when play is pressed (\(error.localizedDescription))")
            return
        }
        guard isEffectivelyOffline || isNetworkError(error) else {
            consecutivePlayFailures += 1
            if consecutivePlayFailures < Self.maxConsecutiveFailures, queueHandler.activeQueue.count > 1 {
                log(.warning, "Stream failed for \(item.title), skipping: \(error.localizedDescription)")
                playNext()
            } else {
                consecutivePlayFailures = 0
                statusMessage = "Playback failed"
                log(.error, "Stream failed for \(item.title): \(error.localizedDescription)")
            }
            return
        }
        stall(item: item, position: position, reason: error.localizedDescription)
    }

    /// Parks the current track so the play button and connectivity recovery can pick it
    /// back up, instead of leaving the engine wedged with nothing watching it.
    private func stall(item: QueueItem, position: TimeInterval, reason: String) {
        consecutivePlayFailures = 0
        stalled = StalledTrack(itemId: item.id, position: position, stalledAt: Date())
        // Only the offline case has a connectivity edge to wait for; otherwise the
        // server is unreachable and tapping play is the way out.
        statusMessage = isEffectivelyOffline
            ? "No connection — will retry when back online"
            : "Can't reach the server — tap play to retry"
        log(.warning, "Playback stalled on \(item.title) at \(Int(position))s: \(reason)")
    }

    private func handleConnectivityRestored() {
        if stalled != nil {
            retryStalledPlayback(trigger: "network restored")
            return
        }
        // The stall watchdog may not have fired yet — the user can restore the network
        // within seconds of the failed load. A stream that has produced no audio since
        // the drop will never start on its own, so reload it rather than waiting.
        guard backend.isSilentlyStuck, queueHandler.currentItem != nil else { return }
        log(.info, "Reloading silent stream after network restored")
        reloadCurrent()
    }

    /// Re-attempts the parked track from where it died.
    private func retryStalledPlayback(trigger: String) {
        guard let stalled, stalled.retriesItself, let item = queueHandler.currentItem else { return }
        guard item.id == stalled.itemId else {
            // The user moved on while we were offline; nothing to restore.
            self.stalled = nil
            statusMessage = ""
            return
        }
        // Offline mode still blocks uncached streams, so stay parked rather than
        // burning the retry and reporting a second failure.
        guard !settings().isOfflineMode || backend.isCached(item: item) else { return }
        // Too long ago to start by itself. Stay parked so play still resumes where the
        // audio died, but drop the "will retry" promise.
        let age = Date().timeIntervalSince(stalled.stalledAt)
        guard age < Self.stalledRetryWindow else {
            statusMessage = ""
            log(.info, "Not retrying playback that stalled \(Int(age / 60)) min ago (\(trigger))")
            return
        }
        self.stalled = nil
        statusMessage = ""
        PlayTrace.mark("retrying stalled playback", details: trigger)
        log(.info, "Retrying stalled playback (\(trigger))")
        Task { await playCurrent(startAt: stalled.position, resuming: true) }
    }

    private func nextCachedIndex() -> Int? {
        Self.nextCachedIndex(
            in: queueHandler.activeQueue,
            after: queueHandler.currentIndex,
            lookAhead: UserSettings.clampedAhead(settings().queuePrefetchSongsAhead),
            isCached: { backend.isCached(item: $0) }
        )
    }

    /// Index of the nearest upcoming queue item that satisfies `isCached`, searched only
    /// within the same look-ahead window the prefetch policy keeps on disk.
    nonisolated static func nextCachedIndex(
        in queue: [QueueItem],
        after currentIndex: Int,
        lookAhead: Int = QueueCachePolicyManager.nextKeepCount,
        isCached: (QueueItem) -> Bool
    ) -> Int? {
        let start = currentIndex + 1
        let end = min(queue.count - 1, currentIndex + lookAhead)
        guard start <= end, start >= 0 else { return nil }
        return (start...end).first { isCached(queue[$0]) }
    }

    private func isNetworkError(_ error: AudioPlayerError) -> Bool {
        if case .networkError = error { return true }
        if case .dataNotFound = error { return true }
        return false
    }

    private func log(_ level: EventLogger.LogLevel, _ message: String) {
        Task { await EventLogger.shared.log(level, category: "player", message) }
    }

    /// Natural end-of-track only. Manual next/previous go through `playNext` /
    /// `playPrevious` and always move in the queue, even when repeat-one is on.
    private func handleTrackFinished() {
        // Outgoing-stream finishes that were already past the backend URL guard when a
        // new context was installed must not advance the replacement queue.
        guard activePlaybackEpoch == playbackEpoch else {
            PlayTrace.mark("ignoring stale track finished", details: "active=\(activePlaybackEpoch) epoch=\(playbackEpoch)")
            return
        }
        if queueHandler.repeatMode == .one {
            PlayTrace.mark("repeat one — replaying current")
            Task { await playCurrent() }
            return
        }
        guard !isAdvancing else { return }
        isAdvancing = true
        defer { isAdvancing = false }
        stalled = nil
        if queueHandler.advance() != nil {
            Task { await playCurrent() }
            return
        }
        parkAtEndOfQueue()
    }

    /// End of queue without repeat-all — load the first track, paused.
    private func parkAtEndOfQueue() {
        guard !queueHandler.activeQueue.isEmpty else {
            backend.stop()
            return
        }
        PlayTrace.mark("end of queue — parking on first track paused")
        queueHandler.jump(to: 0)
        Task { await playCurrent(paused: true) }
    }

    /// The engine already started the pre-queued track (gapless / crossfade). Move the
    /// queue pointer and refresh published metadata only — calling `playCurrent()` here
    /// would restart the already-playing audio from zero and destroy the gapless join.
    private func handleEngineAdvance() {
        guard activePlaybackEpoch == playbackEpoch else {
            PlayTrace.mark("ignoring stale gapless advance", details: "active=\(activePlaybackEpoch) epoch=\(playbackEpoch)")
            return
        }
        guard !isAdvancing else { return }
        // Stale gapless preload must not steal a repeat-one finish — queue index stays,
        // restart the current item. Manual skips never enter this path.
        if queueHandler.repeatMode == .one {
            PlayTrace.mark("repeat one — rejecting gapless advance, replaying current")
            Task { await playCurrent() }
            return
        }
        isAdvancing = true
        defer { isAdvancing = false }
        let started = preloadedNextItemId
        guard let item = queueHandler.advance() else {
            // The track it went on to left the queue moments ago, and nothing follows.
            parkAtEndOfQueue()
            return
        }
        guard item.id == started else {
            // The queue changed too late for the engine to hear of it, so it is playing
            // the track that used to be next.
            PlayTrace.mark("engine advanced to a stale track — playing the right one", details: item.title)
            Task { await playCurrent() }
            return
        }
        PlayTrace.mark("handleEngineAdvance", details: "\(item.title) id=\(item.playableId)")
        nowPlaying = item
        clockEntryId = item.entryId
        scrobbleSyncer?.startNewPlay()
        lyrics = ""
        lyricsLoaded = false
        // The engine consumed the preloaded entry; the following one is preloaded by the
        // deferred work below.
        preloadInvalidationTask?.cancel()
        preloadedNextItemId = nil
        backend.adoptEngineAdvancedTrack(duration: item.isLiveStream ? 0 : item.duration)
        // A crossfade has both tracks on one gain, so the level moves here, when the next
        // track takes over.
        applyReplayGain(for: item)
        applyLocalLyricsIfAvailable(for: item)
        let showLyrics = settings().showLyricsWhenAvailable && lyrics.isEmpty
        scheduleDeferredWork(for: item, showLyrics: showLyrics)
    }

    /// Keep engine-level loop / gapless in sync when the user toggles repeat mid-track.
    public func applyRepeatMode(_ mode: RepeatMode) {
        let user = settings()
        let repeatOne = mode == .one
        backend.configure(
            equalizerEnabled: user.equalizerEnabled,
            replayGainEnabled: user.replayGainEnabled,
            equalizerBands: user.equalizerBands,
            gaplessEnabled: user.gaplessPlaybackEnabled && !repeatOne,
            crossfadeSeconds: (user.crossfadeEnabled && !repeatOne) ? user.crossfadeDurationSeconds : 0
        )
        backend.setRepeatOne(repeatOne)
        if repeatOne {
            // The engine gave up the next track, so it has to be handed over again later.
            preloadInvalidationTask?.cancel()
            preloadedNextItemId = nil
        } else if backend.isPlaying, upcomingItem?.id != preloadedNextItemId {
            // Repeat All goes somewhere else from the last track than the queue does.
            preloadAgain()
        }
    }

    public func play(
        items: [QueueItem],
        startAt index: Int = 0,
        position: TimeInterval = 0,
        origin: QueueOrigin? = nil
    ) async {
        PlayTrace.mark("AudioPlayer.play(items:)", details: "count=\(items.count) startAt=\(index) first=\(items.first?.title ?? "nil")")
        consecutivePlayFailures = 0
        stalled = nil
        // Invalidate the outgoing stream *before* installing the new queue. `playCurrent`
        // suspends while resolving a stream URL; a late EOF / gapless callback from the
        // previous track would otherwise `advance()` past the song we meant to start on
        // (Shuffle All is the usual way to hit this — the random batch can take seconds).
        playbackEpoch += 1
        deferredWorkTask?.cancel()
        preloadInvalidationTask?.cancel()
        preloadedNextItemId = nil
        backend.abandonCurrentPlayback()
        queueHandler.replaceContext(with: items, startAt: index, origin: origin)
        PlayTrace.mark("replaceContext returned")
        await playCurrent(startAt: position)
        PlayTrace.mark("playCurrent await finished (audio may still be buffering)")
    }

    public func toggle() {
        // A known stall takes priority over the engine's own state: it can report
        // `.paused` or even `.bufferring` while holding an entry that will never make a
        // sound, so pause/resume would just ping-pong between two silent states.
        if stalled != nil {
            reloadCurrent()
            return
        }
        if backend.isPlaying {
            backend.pause()
            return
        }
        if backend.canResume {
            backend.resume()
            return
        }
        // Stopped, errored, or holding a never-started entry — all cases where
        // `resume()` silently does nothing. Reload from the current position.
        reloadCurrent()
    }

    /// Stops the music, and calls off the restart of a track that was waiting for a
    /// connection. Nothing is playing in that case, but music would have started by itself.
    public func pause() {
        if backend.isPlaying {
            backend.pause()
        }
        guard stalled != nil else { return }
        stalled?.retriesItself = false
        statusMessage = ""
    }

    private func reloadCurrent() {
        let resumeAt = stalled?.position ?? backend.currentTime
        PlayTrace.mark("reloading current track", details: "at=\(Int(resumeAt))s")
        stalled = nil
        statusMessage = ""
        Task { await playCurrent(startAt: resumeAt, resuming: true) }
    }

    public func playNext() {
        guard !isAdvancing else { return }
        isAdvancing = true
        defer { isAdvancing = false }
        stalled = nil
        if queueHandler.advance() != nil {
            Task { await playCurrent() }
            return
        }
        // End of queue with repeat off — same as natural finish: park on the first
        // track paused so skip doesn't leave the player empty / stopped.
        guard !queueHandler.activeQueue.isEmpty else {
            backend.stop()
            return
        }
        PlayTrace.mark("skip past end — parking on first track paused")
        queueHandler.jump(to: 0)
        Task { await playCurrent(paused: true) }
    }

    public func playPrevious() {
        // Restart the track instead of stepping back — but only while the engine can
        // actually seek. On a dead engine that would leave the button doing nothing.
        if backend.currentTime > 3, backend.isPlaying || backend.canResume {
            backend.seek(to: 0)
            return
        }
        playPreviousItem()
    }

    /// Always steps to the previous queue row. Used by artwork swipe, which has already
    /// shown that cover — restarting the current track would snap the art back.
    public func playPreviousItem() {
        stalled = nil
        _ = queueHandler.retreat()
        Task { await playCurrent() }
    }

    public func stop() { backend.stop() }

    /// Parks the restored queue's track: shown at its saved position, with nothing handed
    /// to the engine until the user presses play. Used once at launch. iOS also launches
    /// the app in the background (app refresh, CarPlay, Siri), so this must stay silent
    /// and leave the audio session alone.
    ///
    /// `ifUntouchedSince` is the `loadCount` from before a wait. Anything played since then is
    /// what the user wants to hear, so it is left alone.
    public func restoreSession(
        at position: TimeInterval,
        ifUntouchedSince mark: Int? = nil,
        fetchesLyrics: Bool = true
    ) async {
        guard queueHandler.currentItem != nil else { return }
        if let mark, mark != loadCount { return }
        PlayTrace.mark("restoring last session", details: "at=\(Int(position))s")
        await playCurrent(startAt: position, paused: true, fetchesLyrics: fetchesLyrics)
    }

    /// Drops the queue along with everything the engine was holding for it. Pass
    /// `forgetStored: false` to empty the player without discarding the queue on disk.
    public func clearQueue(forgetStored: Bool = true) {
        deferredWorkTask?.cancel()
        preloadInvalidationTask?.cancel()
        preloadedNextItemId = nil
        backend.stop()
        backend.clearPendingNext()
        stalled = nil
        statusMessage = ""
        nowPlaying = nil
        clockEntryId = nil
        lyrics = ""
        lyricsLoaded = false
        queueHandler.clear(forgetStored: forgetStored)
    }

    public func applyEqualizerBands(_ bands: [Float]) {
        backend.setEqualizerBands(bands)
    }

    public func setEqualizerEnabled(_ enabled: Bool) {
        backend.setEqualizerEnabled(enabled)
    }

    public func setReplayGainEnabled(_ enabled: Bool) {
        backend.setReplayGainEnabled(enabled)
    }

    /// Hands the engine this track's own gain, or none, so the last track's never carries
    /// over. Read from the library at play time and not stored on the queue item, so queues
    /// saved before a sync brought the tags still get them.
    private func applyReplayGain(for item: QueueItem) {
        var gain: Float = 0
        if item.kind == .song, !item.isLiveStream,
           let song = VerodromeKit.shared.song(playableId: item.playableId) {
            gain = ReplayGainTags.playbackGain(gain: song.replayGainDb, peak: song.replayGainPeak)
        }
        backend.setReplayGain(db: gain)
    }

    public func setVisualizerEnabled(_ enabled: Bool) {
        backend.setVisualizerEnabled(enabled)
    }

    private func preloadUpcoming() async {
        // Never queue the next song while repeating one track.
        guard queueHandler.repeatMode != .one else { return }
        guard let next = upcomingItem else { return }
        preloadedNextItemId = next.id
        let load = playLoadID
        let (bitrate, format) = resolvedStreamParams(for: next)
        await backend.preloadNext(item: next, maxBitrate: bitrate, format: format) { [weak self] in
            self?.preloadedNextItemId == next.id && self?.playLoadID == load
        }
    }

    /// Stream URL params for a queue item from the active network quality setting.
    private func resolvedStreamParams(for item: QueueItem) -> (maxBitRate: Int?, format: StreamFormat) {
        // Read published settings directly — same source the Settings UI binds to.
        let quality = SettingsStore.shared.streamingQuality(forPlayableId: item.playableId)
        let contentType = contentType(for: item)
        let resolved = AudioTranscodeResolver.resolve(quality: quality, contentType: contentType)
        PlayTrace.mark(
            "transcode resolve",
            details: "quality=\(quality.rawValue) contentType=\(contentType ?? "nil") → bitrate=\(resolved.maxBitRate.map(String.init) ?? "nil") format=\(resolved.format?.rawValue ?? "original")"
        )
        return (resolved.maxBitRate, resolved.format ?? .original)
    }

    private func contentType(for item: QueueItem) -> String? {
        guard item.kind == .song else { return nil }
        return VerodromeKit.shared.song(playableId: item.playableId)?.contentType
    }

    /// The track that would play after the current one, as the queue stands right now. Not
    /// always the row below: Repeat All goes back to the top of the album and skips the radio
    /// songs behind it.
    private var upcomingItem: QueueItem? {
        queueHandler.peekAdjacent().next
    }

    /// A queue edit can put a different track up next after the engine has already been
    /// handed one to play gaplessly. Drop the stale entry and preload the new next track,
    /// debounced so dragging several rows doesn't start a download per intermediate order.
    private func handleQueueChanged() {
        guard preloadedNextItemId != nil || backend.hasPendingNext else { return }
        guard upcomingItem?.id != preloadedNextItemId else { return }
        preloadAgain()
    }

    private func preloadAgain() {
        preloadInvalidationTask?.cancel()
        preloadInvalidationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            guard self.upcomingItem?.id != self.preloadedNextItemId else { return }
            PlayTrace.mark("queue reordered — repreloading next", details: self.upcomingItem?.title ?? "none")
            self.backend.clearPendingNext()
            self.preloadedNextItemId = nil
            guard self.backend.isPlaying else { return }
            await self.preloadUpcoming()
        }
    }

    /// Fetches lyrics for the current track on demand, so the player's lyrics panel
    /// works even when the automatic lookup is disabled or hasn't run yet.
    public func requestLyrics() {
        guard let item = nowPlaying, lyrics.isEmpty, !lyricsLoaded else { return }
        Task { await fetchLyrics(for: item, allowNetwork: true) }
    }

    /// Disk / ID3 only — no network — so a cached track can show lyrics without waiting
    /// on the deferred post-play timer.
    private func applyLocalLyricsIfAvailable(for item: QueueItem) {
        guard !item.isLiveStream else { return }
        let text = LyricsLookup.resolveLocal(
            playableId: item.playableId,
            cache: VerodromeKit.shared.lyricsCache,
            embeddedLyrics: {
                guard let cache = VerodromeKit.shared.playableCache,
                      let fileURL = cache.fileURL(forPlayableId: item.playableId, kind: item.kind)
                else { return nil }
                return EmbeddedTagExtractor.lyrics(from: fileURL)
            }
        )
        if let text {
            lyrics = text
            lyricsLoaded = true
            applyLyricsExplicitIfNeeded(for: item, lyrics: text)
        }
    }

    private func fetchLyrics(for item: QueueItem, allowNetwork: Bool) async {
        guard !item.isLiveStream else {
            lyricsLoaded = true
            return
        }
        guard lyricsFetchItemId != item.playableId else { return }
        lyricsFetchItemId = item.playableId
        defer { if lyricsFetchItemId == item.playableId { lyricsFetchItemId = nil } }

        let lrcLibQuery = (allowNetwork && !isEffectivelyOffline && settings().lrcLibLyricsEnabled)
            ? makeLrcLibQuery(for: item)
            : nil
        let text = await LyricsLookup.resolve(
            playableId: item.playableId,
            cache: VerodromeKit.shared.lyricsCache,
            fetchFromServer: allowNetwork
                ? VerodromeKit.shared.lyricsRequest(forPlayableId: item.playableId)
                : nil,
            fetchFromLrcLib: lrcLibQuery.map { query in
                { await LrcLibClient.shared.fetchLyrics(query: query) }
            },
            embeddedLyrics: {
                guard let cache = VerodromeKit.shared.playableCache,
                      let fileURL = cache.fileURL(forPlayableId: item.playableId, kind: item.kind)
                else { return nil }
                return EmbeddedTagExtractor.lyrics(from: fileURL)
            }
        )

        // The track may have changed while the lookup was in flight.
        guard nowPlaying?.playableId == item.playableId else { return }
        if let text {
            lyrics = text
            applyLyricsExplicitIfNeeded(for: item, lyrics: text)
        }
        lyricsLoaded = true
    }

    /// Lyrics saved before word timings were asked for, or before the server had any, would
    /// otherwise stay as they are for good.
    private func recheckStoredLyrics(for item: QueueItem) async {
        guard !item.isLiveStream, !isEffectivelyOffline,
              let cache = VerodromeKit.shared.lyricsCache,
              let request = VerodromeKit.shared.lyricsRequest(forPlayableId: item.playableId)
        else { return }
        let text = await LyricsLookup.recheck(playableId: item.playableId, cache: cache) {
            try await request()
        }
        guard let text, nowPlaying?.playableId == item.playableId else { return }
        lyrics = text
        applyLyricsExplicitIfNeeded(for: item, lyrics: text)
    }

    private func applyLyricsExplicitIfNeeded(for item: QueueItem, lyrics: String) {
        guard item.kind == .song else { return }
        guard let result = LyricsExplicitEvaluator.applyToLibrary(playableId: item.playableId, lyrics: lyrics) else {
            return
        }
        guard nowPlaying?.playableId == item.playableId else { return }
        let isExplicit = result.status == .explicit
        guard var current = nowPlaying, current.isLyricsExplicit != isExplicit else { return }
        current.isLyricsExplicit = isExplicit
        nowPlaying = current
    }

    /// LRCLIB match metadata for a queue item, or `nil` when it can't be matched
    /// (non-song, or missing title / artist).
    private func makeLrcLibQuery(for item: QueueItem) -> LrcLibClient.Query? {
        guard item.kind == .song else { return nil }
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = item.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        return LrcLibClient.Query(
            trackName: title,
            artistName: artist,
            albumName: item.albumName,
            duration: item.duration > 0 ? item.duration : nil
        )
    }

    /// Pulls favorite / rating for the track that just became current so a like changed
    /// on the server (or another client) shows up without a full library sync.
    private func refreshSongUserState(for item: QueueItem) async {
        guard item.kind == .song, !item.isLiveStream else { return }
        guard !isEffectivelyOffline else { return }
        let kit = VerodromeKit.shared
        let (account, remoteId) = ScopedID.split(item.playableId)
        guard let session = account.map({ kit.session(forAccount: $0) }) ?? kit.activeSession else { return }
        if await session.mutationOutbox.hasPendingSongMetadata(songId: remoteId) { return }
        guard let syncer = session.librarySyncer else { return }
        guard let state = try? await syncer.fetchSongUserState(playableId: remoteId) else { return }
        // The queue may have moved on while getSong was in flight.
        guard nowPlaying?.playableId == item.playableId else { return }
        guard let repository = kit.repository(),
              let song = kit.song(playableId: item.playableId)
        else { return }

        var changed = false
        if let isFavorite = state.isFavorite, song.isFavorite != isFavorite {
            song.isFavorite = isFavorite
            changed = true
        }
        if let rating = state.rating, song.rating != rating {
            song.rating = rating
            changed = true
        }
        guard changed else { return }
        song.updatedAt = .now
        try? repository.save()
        NotificationCenter.default.post(name: .songMetadataRefreshed, object: item.playableId)
    }
}

public protocol LyricsProviding: AnyObject, Sendable {
    func fetchLyrics(playableId: String) async throws -> String?
}
