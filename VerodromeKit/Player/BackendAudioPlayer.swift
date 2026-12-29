import Foundation
import Combine
import AVFoundation
import AudioStreaming
import UIKit

@MainActor
public final class BackendAudioPlayer: NSObject, ObservableObject {
    @Published public private(set) var isPlaying = false
    @Published public private(set) var currentTime: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    /// Engine playback rate (1 = normal). May temporarily differ from `sessionPlaybackRate`
    /// while hold-to-scrub is active.
    @Published public private(set) var playbackRate: Float = 1
    /// Sticky rate for the current play context. Re-applied (or re-rolled) on every new track.
    @Published public private(set) var sessionPlaybackRate: Float = 1
    /// When true, each new track start picks a rate from `PlaybackSpeed.randomOptions`.
    @Published public private(set) var isRandomPlaybackSpeed = false
    /// True from a track switch (or a seek that has to wait for a download) until the
    /// new audio actually starts. The outgoing song is paused for that stretch, so the
    /// UI shows this instead of leaving the user wondering why nothing plays.
    @Published public private(set) var isLoadingTrack = false
    /// What the current track is playing as: the copy on the phone or the quality being
    /// streamed, which the settings alone don't tell. Nil while nothing is loaded.
    @Published public private(set) var playingQuality: AudioTranscodeQuality?
    public var isOfflineMode = false
    public var onTrackFinished: (() -> Void)?
    /// Fires when the engine starts an entry it advanced to on its own (gapless or
    /// crossfade), so the queue pointer can follow without restarting audio.
    public var onTrackAdvancedGaplessly: (() -> Void)?
    public var onProgress: ((TimeInterval, TimeInterval) -> Void)?
    /// Fires when the streaming engine fails mid-load or mid-playback (most often a
    /// network drop). The engine is unusable until the next `play(item:)`.
    public var onPlaybackError: ((AudioPlayerError) -> Void)?
    /// Fires right before the engine is asked for sound, which is when to take the audio
    /// over from other apps.
    public var onWillStartAudio: (() -> Void)?

    private let streamingPlayer: AudioStreaming.AudioPlayer
    private let urlProvider: any StreamURLProviding
    private let cache: any PlayableFileCaching
    private let eqUnit = AVAudioUnitEQ(numberOfBands: 10)
    private var equalizerAttached = false
    private var equalizerEnabled = false
    private static let visualizerTapName = "verodrome.visualizer"
    private var visualizerTapInstalled = false
    private var visualizerConfigurationObserver: NSObjectProtocol?
    private var replayGainEnabled = false
    private var replayGainDb: Float = 0
    private var progressTimer: Timer?
    private var crossfadeSeconds: Double = 0
    private var gaplessEnabled = true
    private var pendingNextURL: URL?
    private var pendingNextQuality: AudioTranscodeQuality?
    /// What the engine is holding behind the current track, in the order it plays them. It
    /// can't give up a track it has begun reading, which it does as soon as the one before is
    /// fully read (about ten seconds ahead), so this can include tracks that were taken back.
    private var engineQueue: [String] = []
    /// Tracks the engine has read to their end, out of the current one and `engineQueue`.
    private var fullyReadURLs: Set<String> = []
    /// Everything handed to the engine since it last started afresh, whether taken back or not.
    private var handedOverURLs: Set<String> = []
    private var isCrossfading = false
    /// Absolute string of the URL currently intended to play. Finish callbacks for other
    /// entries (e.g. the track we just skipped away from) are ignored — matches Amperfy.
    private var currentPlayURL: String = ""
    /// Set while intentionally replacing/stopping audio so finish callbacks don't advance.
    private var ignoreFinishCallbacks = false
    /// Whether the user asked for audio: set by `play` / `resume`, cleared by `pause`,
    /// `stop` and `park`. Engine failures leave it alone, so recovery code can tell a
    /// stream that died mid-song from one that died hours after the user paused it.
    public private(set) var wantsPlayback = false
    /// Offset to seek to once the engine reports the entry as playing. `seek(to:)` is a
    /// no-op until AudioStreaming has an `audioPlayingEntry`, so it cannot run inline.
    private var pendingSeek: TimeInterval?
    /// While the address of the next track is looked up, the engine still has the previous one.
    /// A jump made then is kept in `jumpedTo` and is where the track starts.
    private var isFindingAddress = false
    private var jumpedTo: TimeInterval?
    /// How long the engine may report no forward progress before we declare the stream
    /// dead. Comfortably above AudioStreaming's own 2s underrun rebuffer threshold.
    private static let stallTimeout: TimeInterval = 12
    /// Shorter window used when connectivity returns and we can act early.
    private static let silentStuckGrace: TimeInterval = 2
    private static let startRampDuration: TimeInterval = 0.08
    private static let startRampPollInterval: TimeInterval = 0.03
    /// Mute before a scan-seek so the buffer flush is not audible.
    private static let intervalSeekFadeOut: TimeInterval = 0.06
    private static let intervalSeekFadeIn: TimeInterval = 0.10
    private static let intervalSeekFadeOutNanos: UInt64 = 60_000_000
    private static let progressPollInterval: TimeInterval = 0.25
    private var stallDetector = PlaybackStallDetector(timeout: BackendAudioPlayer.stallTimeout)
    /// True until the new entry has produced real progress, so we can fade in and hide
    /// the click some files have in their first encoded samples.
    private var wantsStartRamp = false
    private var volumeFadeTimer: Timer?

    /// The current entry is a transcode streamed straight from the server. Such streams
    /// can't seek (the server transcodes on the fly and ignores byte ranges), so seeks
    /// move over to the cached copy that downloads alongside.
    private struct TranscodeStream {
        let item: QueueItem
        /// Changes when the server can't make AAC and MP3 takes over.
        var quality: AudioTranscodeQuality
        let url: String
    }
    private var transcodeStream: TranscodeStream?
    /// In-flight transcode downloads into the playable cache, keyed per track and quality
    /// so a play, a seek and a gapless preload of the same track share one transfer.
    /// A streamed transcode's job is its `CachingStreamSource` download.
    private var transcodeCacheTasks: [String: TranscodeCacheJob] = [:]
    private final class TranscodeCacheJob {
        let token = UUID()
        var task: Task<StoredTranscode, Error>!
    }
    private typealias StoredTranscode = (url: URL, quality: AudioTranscodeQuality)
    /// A seek on a transcode stream waiting for its cached copy.
    private var transcodeSeekTask: Task<Void, Never>?

    private static let bandFrequencies: [Float] = [
        32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000
    ]

    public init(urlProvider: any StreamURLProviding, cache: any PlayableFileCaching) {
        self.urlProvider = urlProvider
        self.cache = cache
        // Start sooner than AudioStreaming's 1s default; keep underrun recovery modest
        // so a brief network blip doesn't stall playback for 7 seconds.
        self.streamingPlayer = AudioStreaming.AudioPlayer(
            configuration: AudioPlayerConfiguration(
                flushQueueOnSeek: true,
                bufferSizeInSeconds: 10,
                secondsRequiredToStartPlaying: 0.35,
                gracePeriodAfterSeekInSeconds: 0.5,
                secondsRequiredToStartPlayingAfterBufferUnderrun: 2,
                enableLogs: false
            )
        )
        super.init()
        streamingPlayer.delegate = self
        configureEQBands()
        // Keep EQ in the graph (Amperfy-style). Bands are bypassed until enabled.
        attachEqualizerIfNeeded()
        setEqualizerEnabled(false)
    }

    /// AudioStreaming's `resume()` early-returns unless its internal state is exactly
    /// `.paused`, so from `.error` / `.stopped` the only way back to audio is a fresh
    /// `play(url:)`. Callers must check this before treating `resume()` as effective.
    ///
    /// A never-started entry also has to be excluded: `.waitingForData` contains
    /// `.running`, so pausing a stream that never delivered a byte moves the engine to
    /// `.paused` around a dead entry, where `resume()` succeeds but stays silent.
    public var canResume: Bool {
        // While a switch is loading, the paused entry is the *outgoing* song.
        !isLoadingTrack && streamingPlayer.state == .paused && stallDetector.hasStartedAudio
    }

    /// Nominally loading or playing, but the engine has not produced a single frame of
    /// audio for long enough that it is not going to on its own. Lets callers recover
    /// before the stall watchdog's full timeout elapses.
    public var isSilentlyStuck: Bool {
        guard !currentPlayURL.isEmpty else { return false }
        return stallDetector.isSilentlyStuck(grace: Self.silentStuckGrace, isPlaying: isPlaying)
    }

    public func isCached(item: QueueItem) -> Bool {
        item.directStreamURL != nil || cache.hasPlayableFile(id: item.playableId, kind: item.kind)
    }

    public func configure(
        equalizerEnabled: Bool,
        replayGainEnabled: Bool,
        equalizerBands: [Float] = Array(repeating: 0, count: 10),
        gaplessEnabled: Bool = true,
        crossfadeSeconds: Double = 0
    ) {
        self.replayGainEnabled = replayGainEnabled
        self.gaplessEnabled = gaplessEnabled
        self.crossfadeSeconds = max(0, crossfadeSeconds)
        applyEqualizerBands(equalizerBands)
        applyGlobalGain()
        setEqualizerEnabled(equalizerEnabled)
    }

    /// Prepare the engine for app-level repeat-one.
    ///
    /// Repeat-one is handled in `AudioPlayer.handleTrackFinished` (replay current),
    /// not via AudioStreaming's `.single` loop — a preloaded next entry bypasses that
    /// loop and would advance the queue. Manual next/previous still call `playNext` /
    /// `playPrevious` and are unaffected.
    public func setRepeatOne(_ enabled: Bool) {
        streamingPlayer.loopMode = .off
        if enabled {
            gaplessEnabled = false
            crossfadeSeconds = 0
            cancelCrossfade()
            clearPendingNext()
        }
    }

    /// True while the engine is holding a track to play after the current one.
    public var hasPendingNext: Bool { pendingNextURL != nil }

    public func clearPendingNext() {
        if let url = pendingNextURL {
            streamingPlayer.removeFromQueue(url: url)
            if let index = engineQueue.firstIndex(of: url.absoluteString) {
                let previous = index == 0 ? currentPlayURL : engineQueue[index - 1]
                if !fullyReadURLs.contains(previous) { engineQueue.remove(at: index) }
            }
        }
        pendingNextURL = nil
    }

    /// Takes back a fade into the next track, for when the current one is to go on after all.
    private func cancelCrossfade() {
        guard isCrossfading else { return }
        isCrossfading = false
        cancelVolumeFade()
        streamingPlayer.volume = 1
    }

    /// Hands the engine the track to join on, unless it is already holding it: a track that
    /// was taken back too late and then put back would otherwise play twice.
    private func queueOnEngine(_ url: URL) {
        guard !engineQueue.contains(url.absoluteString) else { return }
        engineQueue.append(url.absoluteString)
        handedOverURLs.insert(url.absoluteString)
        streamingPlayer.queue(url: url)
    }

    /// To be called after every `streamingPlayer.play`. With a full buffer the engine's reader
    /// sleeps, and `play` wakes it just before saying there is a new track. While the next
    /// track was being read already, about one in six times it went back to sleep, and the new
    /// track never started. Taking a track off the queue wakes it too, even one that isn't there.
    private func wakeEngine() {
        guard let nothing = URL(string: "verodrome:nothing") else { return }
        streamingPlayer.removeFromQueue(url: nothing)
    }

    /// The engine drops everything it was holding when an entry is played directly.
    private func forgetEngineQueue() {
        engineQueue.removeAll()
        fullyReadURLs.removeAll()
        handedOverURLs.removeAll()
    }

    /// The engine went on to `url`, the current track by now.
    private func engineMovedOn(to url: String) {
        if let index = engineQueue.firstIndex(of: url) { engineQueue.removeFirst(index + 1) }
        fullyReadURLs.formIntersection(engineQueue + [url])
    }

    /// Drops the identity of the outgoing stream so a late EOF or gapless hand-off cannot
    /// advance the queue, without stopping audio yet — the replacement `play(item:)` cuts
    /// over once its URL is ready.
    public func abandonCurrentPlayback() {
        clearPendingNext()
        currentPlayURL = ""
    }

    /// Clock seed for a track the engine advanced to by itself (gapless / crossfade).
    /// The engine is already playing it; we only need to reset our published clock.
    public func adoptEngineAdvancedTrack(duration newDuration: TimeInterval) {
        duration = newDuration
        currentTime = 0
        stallDetector.adoptPlayingEntry()
    }

    public func setEqualizerBands(_ bands: [Float]) {
        applyEqualizerBands(bands)
        // Ensure the node is live when the user adjusts bands from the player UI.
        if equalizerEnabled {
            attachEqualizerIfNeeded()
            for i in 0..<eqUnit.bands.count {
                eqUnit.bands[i].bypass = false
            }
        }
    }

    public func setEqualizerEnabled(_ enabled: Bool) {
        equalizerEnabled = enabled
        attachEqualizerIfNeeded()
        for i in 0..<eqUnit.bands.count {
            eqUnit.bands[i].bypass = !enabled
        }
    }

    /// Starts or stops copying the audio leaving the engine into `AudioVisualizerFeed`.
    ///
    /// Only on while an animation is on screen: it costs a tap on the mixer and a
    /// spectrum every 20ms, which nothing should pay for with the player closed.
    public func setVisualizerEnabled(_ enabled: Bool) {
        guard enabled != visualizerTapInstalled else { return }
        visualizerTapInstalled = enabled
        if enabled {
            installVisualizerTap()
            // The tap is installed with the mixer's format of the moment. A new audio
            // route (AirPlay, a headset with another sample rate) changes that format,
            // so the tap is put in again to match.
            visualizerConfigurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: streamingPlayer.mainMixerNode.engine,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.visualizerTapInstalled else { return }
                    self.streamingPlayer.frameFiltering.remove(entry: Self.visualizerTapName)
                    self.installVisualizerTap()
                }
            }
        } else {
            if let observer = visualizerConfigurationObserver {
                NotificationCenter.default.removeObserver(observer)
                visualizerConfigurationObserver = nil
            }
            streamingPlayer.frameFiltering.remove(entry: Self.visualizerTapName)
            AudioVisualizerFeed.shared.reset()
        }
    }

    private func installVisualizerTap() {
        let feed = AudioVisualizerFeed.shared
        feed.reset()
        // Runs on the engine's tap thread. It only reads the buffer.
        streamingPlayer.frameFiltering.add(entry: Self.visualizerTapName) { buffer, _ in
            feed.ingest(buffer)
        }
    }

    public func setReplayGain(db: Float) {
        replayGainDb = db
        applyGlobalGain()
    }

    public func setReplayGainEnabled(_ enabled: Bool) {
        replayGainEnabled = enabled
        applyGlobalGain()
    }

    public func play(
        item: QueueItem,
        maxBitrate: Int?,
        format: StreamFormat,
        startAt: TimeInterval = 0,
        isStillCurrent: () -> Bool = { true }
    ) async throws {
        PlayTrace.mark("BackendAudioPlayer.play enter", details: "id=\(item.playableId) title=\(item.title) bitrate=\(maxBitrate.map(String.init) ?? "nil") format=\(format) startAt=\(Int(startAt))")
        // Silence the outgoing song now. It used to keep running muted while the next
        // one loaded, which also let its end-of-track callback race the switch. The
        // fade-in waits for first progress so a buffering stream isn't heard at full
        // volume.
        cancelVolumeFade()
        isCrossfading = false
        wantsStartRamp = true
        streamingPlayer.volume = 0
        transcodeSeekTask?.cancel()
        transcodeSeekTask = nil
        dropAbandonedTranscodeCache(keeping: item)
        transcodeStream = nil
        isLoadingTrack = true
        isFindingAddress = true
        jumpedTo = nil
        wantsPlayback = true
        isPlaying = true
        if streamingPlayer.state == .playing || streamingPlayer.state == .running
            || streamingPlayer.state == .bufferring {
            streamingPlayer.pause()
        }
        // The outgoing clock stops here; give the load its own window.
        stallDetector.reset()
        playingQuality = AudioTranscodeQuality.from(format: format, maxBitrate: maxBitrate)
        let url: URL
        var fallbackURL: URL?
        var source = "stream"
        var cachedPlayable: (id: String, kind: PlayableRef.Kind)?
        var streamedTranscode: TranscodeStream?
        if let direct = item.directStreamURL {
            url = direct
            source = "direct"
            PlayTrace.mark("URL resolved (direct)", details: url.absoluteString)
        } else {
            do {
                let resolved = try await playbackURL(for: item, maxBitrate: maxBitrate, format: format)
                url = resolved.url
                source = resolved.source
                playingQuality = resolved.quality
                if resolved.fromCache {
                    cachedPlayable = (item.playableId, item.kind)
                }
                if resolved.isTranscodeStream {
                    streamedTranscode = TranscodeStream(
                        item: item,
                        quality: resolved.quality,
                        url: url.absoluteString
                    )
                    if resolved.quality.isAAC {
                        fallbackURL = try? await urlProvider.streamURL(
                            forPlayableId: item.playableId,
                            maxBitrate: resolved.quality.withoutAAC.maxBitRate,
                            format: .mp3
                        )
                    }
                }
                PlayTrace.mark("URL resolved (\(source))", details: url.lastPathComponent)
            } catch {
                guard isStillCurrent() else { throw error }
                settleAfterFailedStart(of: item, at: foundAddress(startingAt: startAt))
                throw error
            }
        }
        guard isStillCurrent() else {
            PlayTrace.mark("BackendAudioPlayer.play discarded — superseded")
            return
        }
        let startAt = foundAddress(startingAt: startAt)
        // Paused while the URL was resolving: show the track at its position without
        // starting the engine (see `park`), so play picks it up from there.
        guard wantsPlayback else {
            PlayTrace.mark("BackendAudioPlayer.play — paused during load, parking")
            park(item: item, at: startAt)
            return
        }
        // A queued next URL from the previous track would auto-advance after this one
        // ends (gapless / crossfade). Jumping mid-queue must drop it; otherwise the
        // engine would carry the old track's neighbor into the new context. `play(url:)`
        // replaces current audio, but `removeFromQueue` is what actually evicts a
        // pre-queued entry, so route through `clearPendingNext()` like reorder does.
        clearPendingNext()
        // Live streams have no meaningful position to restore.
        pendingSeek = (startAt > 1 && !item.isLiveStream) ? startAt : nil
        // Mark the intended entry before replacing audio so the previous track's
        // finish callback (stopReason .none / .userAction) cannot advance the queue.
        ignoreFinishCallbacks = true
        currentPlayURL = url.absoluteString
        forgetEngineQueue()
        onWillStartAudio?()
        if let quality = streamedTranscode?.quality {
            // One transfer: plays as it arrives and lands in the cache when complete.
            let server = AACSupport.shared.server(ofPlayableId: item.playableId)
            let streamSource = CachingStreamSource(
                url: url,
                fallbackURL: fallbackURL,
                feedQueue: streamingPlayer.sourceQueue,
                onFallback: { [weak self] finding in
                    Task { @MainActor in
                        AACSupport.shared.note(finding, for: server)
                        self?.followFallback(to: url, item: item, from: quality)
                    }
                }
            )
            streamSource.start()
            installTranscodeCacheJob(for: item, quality: quality, source: streamSource)
            PlayTrace.mark("streamingPlayer.play(source:) call", details: "source=\(source)")
            streamingPlayer.play(
                source: streamSource,
                entryId: url.absoluteString,
                format: CachingStreamSource.outputFormat
            )
        } else {
            PlayTrace.mark("streamingPlayer.play(url:) call", details: "source=\(source)")
            streamingPlayer.play(url: url)
        }
        wakeEngine()
        ignoreFinishCallbacks = false
        // Re-assert (or re-roll, in Random mode) — engine may snap back to 1× on a new URL.
        applySessionRateForNewTrack()
        duration = item.isLiveStream ? 0 : item.duration
        currentTime = pendingSeek ?? 0
        stallDetector.reset()
        isPlaying = true
        startProgressTimer()
        if let streamedTranscode {
            transcodeStream = streamedTranscode
        }
        PlayTrace.mark("streamingPlayer.play returned (buffering may still be in progress)")
        // Touch cache after play starts so disk meta writes don't delay first audio.
        if let cachedPlayable {
            cache.touchPlayable(id: cachedPlayable.id, kind: cachedPlayable.kind, reason: nil)
            PlayTrace.mark("cache.touchPlayable done")
        }
    }

    /// - Parameter isStillNext: asked once the track is ready, which for a transcode that has
    ///   to download first can be long after the queue moved on.
    public func preloadNext(
        item: QueueItem,
        maxBitrate: Int?,
        format: StreamFormat,
        isStillNext: () -> Bool = { true }
    ) async {
        guard gaplessEnabled || crossfadeSeconds > 0 else { return }
        do {
            let quality = AudioTranscodeQuality.from(format: format, maxBitrate: maxBitrate)
            let local = try await localPlaybackURL(
                for: item,
                quality: quality,
                maxBitrate: maxBitrate,
                format: format
            )
            let url = local.url
            guard isStillNext(), url != pendingNextURL else { return }
            // Drop whatever was queued before, otherwise a second preload stacks another
            // entry behind the current track and the engine plays the stale one.
            clearPendingNext()
            // The same song twice in a row. The engine names tracks by their URL, so it
            // could never be told apart from the current one: the end of the current one
            // starts it instead.
            guard url.absoluteString != currentPlayURL else { return }
            pendingNextURL = url
            pendingNextQuality = local.quality
            if gaplessEnabled && crossfadeSeconds <= 0 {
                queueOnEngine(url)
            }
        } catch {}
    }

    /// What to hand the engine for an immediate play. A transcode that isn't cached yet
    /// is streamed straight away: downloading the whole file first was what made
    /// switching to an uncached song take seconds.
    private func playbackURL(
        for item: QueueItem,
        maxBitrate: Int?,
        format: StreamFormat
    ) async throws -> (url: URL, source: String, quality: AudioTranscodeQuality, fromCache: Bool, isTranscodeStream: Bool) {
        let wanted = AudioTranscodeQuality.from(format: format, maxBitrate: maxBitrate)
        if let local = try await playableFile(for: item, quality: wanted) {
            return (local.url, "cache", local.quality, true, false)
        }
        let quality = AACSupport.shared.usableAtOnce(
            wanted,
            on: AACSupport.shared.server(ofPlayableId: item.playableId)
        )
        let remote = try await urlProvider.streamURL(
            forPlayableId: item.playableId,
            maxBitrate: maxBitrate,
            format: quality.streamFormat ?? format
        )
        return (remote, quality == .original ? "stream" : "stream-transcode", quality, false, quality != .original)
    }

    /// For a gapless / crossfade preload, which has time to spare: prefer a local file,
    /// and fetch a missing transcode into the cache first so the joined track can seek.
    private func localPlaybackURL(
        for item: QueueItem,
        quality: AudioTranscodeQuality,
        maxBitrate: Int?,
        format: StreamFormat
    ) async throws -> (url: URL, quality: AudioTranscodeQuality) {
        if let local = try await playableFile(for: item, quality: quality) {
            return local
        }
        if quality == .original {
            let remote = try await urlProvider.streamURL(
                forPlayableId: item.playableId,
                maxBitrate: maxBitrate,
                format: format
            )
            return (remote, quality)
        }
        return try await transcodeCacheTask(for: item, quality: quality).value
    }

    /// `localFile`, in an order the engine can read.
    private func playableFile(
        for item: QueueItem,
        quality: AudioTranscodeQuality
    ) async throws -> (url: URL, quality: AudioTranscodeQuality)? {
        guard let local = try localFile(for: item, quality: quality) else { return nil }
        if TableFirstM4A.isNeeded(for: local.url) { await TableFirstM4A.rearrange(local.url) }
        return local
    }

    /// The cached file for this quality, or else a better one: a song that is on the phone
    /// shouldn't cost data because a lower quality is set for cellular. Without a
    /// connection any copy will do, and with none there is nothing to play.
    private func localFile(
        for item: QueueItem,
        quality: AudioTranscodeQuality
    ) throws -> (url: URL, quality: AudioTranscodeQuality)? {
        let isOffline = isOfflineMode || !NetworkMonitor.shared.isConnected
        let others = AudioTranscodeQuality.bestFirst.filter {
            $0 != quality && (isOffline || $0.isAtLeast(quality))
        }
        for candidate in [quality] + others {
            if let file = cache.fileURL(forPlayableId: item.playableId, kind: item.kind, quality: candidate) {
                return (file, candidate)
            }
        }
        guard isOfflineMode else { return nil }
        throw BackendError.network("Offline and track not cached")
    }

    private static func transcodeCacheKey(_ item: QueueItem, _ quality: AudioTranscodeQuality) -> String {
        "\(item.kind)|\(item.playableId)|\(quality.rawValue)"
    }

    /// Downloads a transcode into the playable cache, sharing one transfer between
    /// everything that asks for the same track and quality.
    private func transcodeCacheTask(
        for item: QueueItem,
        quality: AudioTranscodeQuality
    ) -> Task<StoredTranscode, Error> {
        let key = Self.transcodeCacheKey(item, quality)
        if let existing = transcodeCacheTasks[key] { return existing.task }
        let job = TranscodeCacheJob()
        let token = job.token
        let urlProvider = self.urlProvider
        let cache = self.cache
        job.task = Task<StoredTranscode, Error> { @MainActor [weak self] in
            defer { self?.forgetTranscodeJob(token) }
            PlayTrace.mark("caching transcoded playable…", details: "quality=\(quality.rawValue)")
            let download = try await TranscodeDownload.fetch(
                id: item.playableId,
                maxBitrate: quality.maxBitRate,
                format: quality.streamFormat ?? .original,
                from: urlProvider,
                session: ProgressDownloadSession()
            )
            try Task.checkCancellation()
            let stored = try cache.storePlayable(
                id: item.playableId,
                kind: item.kind,
                from: download.file,
                reason: .queuePrefetch,
                quality: download.quality
            )
            PlayTrace.mark("transcoded playable cached", details: stored.lastPathComponent)
            return (stored, download.quality)
        }
        transcodeCacheTasks[key] = job
        return job.task
    }

    /// Makes a streamed transcode's own download the cache job for its track, so a seek
    /// or preload waits on that transfer instead of starting a second one.
    private func installTranscodeCacheJob(
        for item: QueueItem,
        quality: AudioTranscodeQuality,
        source: CachingStreamSource
    ) {
        let key = Self.transcodeCacheKey(item, quality)
        transcodeCacheTasks[key]?.task.cancel()
        let job = TranscodeCacheJob()
        let token = job.token
        let cache = self.cache
        job.task = Task<StoredTranscode, Error> { @MainActor [weak self] in
            defer { self?.forgetTranscodeJob(token) }
            var file = try await source.downloadedFile()
            let actual = source.servesFallback ? quality.withoutAAC : quality
            if actual.isAAC { file = await SeekableAAC.file(replacing: file) }
            let stored = try cache.storePlayable(
                id: item.playableId,
                kind: item.kind,
                from: file,
                reason: .queuePrefetch,
                quality: actual
            )
            PlayTrace.mark("streamed transcode cached", details: stored.lastPathComponent)
            return (stored, actual)
        }
        transcodeCacheTasks[key] = job
    }

    /// By token: a job moves to another key when MP3 takes over from AAC, and a newer job
    /// may have taken its old one.
    private func forgetTranscodeJob(_ token: UUID) {
        transcodeCacheTasks = transcodeCacheTasks.filter { $0.value.token != token }
    }

    /// The server sent no AAC, or not soon enough, and the song goes on as MP3. Seeks, the
    /// cache and the screen follow it.
    private func followFallback(to url: URL, item: QueueItem, from quality: AudioTranscodeQuality) {
        let substitute = quality.withoutAAC
        PlayTrace.mark("no AAC from the server", details: "playing \(substitute.rawValue)")
        if let job = transcodeCacheTasks.removeValue(forKey: Self.transcodeCacheKey(item, quality)) {
            transcodeCacheTasks[Self.transcodeCacheKey(item, substitute)] = job
        }
        guard transcodeStream?.url == url.absoluteString else { return }
        transcodeStream?.quality = substitute
        playingQuality = substitute
    }

    /// Skipping away from a streamed transcode makes its background copy pointless.
    /// A gapless preload's download for another track is left alone.
    private func dropAbandonedTranscodeCache(keeping item: QueueItem) {
        guard let stream = transcodeStream, stream.item.playableId != item.playableId else { return }
        let key = Self.transcodeCacheKey(stream.item, stream.quality)
        transcodeCacheTasks[key]?.task.cancel()
        transcodeCacheTasks[key] = nil
    }

    public func pause() {
        isLoadingTrack = false
        if wantsStartRamp {
            wantsStartRamp = false
            cancelVolumeFade()
            streamingPlayer.volume = 1
        }
        cancelCrossfade()
        wantsPlayback = false
        streamingPlayer.pause()
        isPlaying = false
    }

    public func resume() {
        wantsPlayback = true
        // A seek is waiting for the transcode's cached copy; resuming the stream would
        // play from the old position. The copy starts at the new one when it lands.
        if transcodeSeekTask != nil {
            isLoadingTrack = true
            isPlaying = true
            return
        }
        onWillStartAudio?()
        streamingPlayer.resume()
        // Re-assert rate: some engine transitions snap back to 1×.
        streamingPlayer.rate = playbackRate
        isPlaying = true
        // Give the stream a fresh window to deliver audio before we call it dead.
        stallDetector.extendWindow()
        startProgressTimer()
    }

    public func stop() {
        ignoreFinishCallbacks = true
        isLoadingTrack = false
        transcodeSeekTask?.cancel()
        transcodeSeekTask = nil
        transcodeStream = nil
        playingQuality = nil
        wantsPlayback = false
        wantsStartRamp = false
        cancelVolumeFade()
        isCrossfading = false
        streamingPlayer.volume = 1
        clearPendingNext()
        currentPlayURL = ""
        forgetEngineQueue()
        streamingPlayer.stop()
        ignoreFinishCallbacks = false
        isPlaying = false
        currentTime = 0
        pendingSeek = nil
        isFindingAddress = false
        jumpedTo = nil
        stallDetector.reset()
        stopProgressTimer()
        setRate(sessionPlaybackRate)
    }

    /// Shows `item` paused at `position` without handing the engine anything.
    ///
    /// Loading an entry "paused" isn't silent. `play(url:)` starts the audio engine at
    /// once, which claims the audio session and pauses whatever else is playing, and
    /// AudioStreaming ignores `pause()` until the entry is running, so audio leaks until
    /// a late pause lands. The request it opens then sits idle for hours, and when the
    /// connection finally drops it looks like a failed song. The load never helped
    /// either: an entry that never produced audio can't `resume()`, so the first play
    /// reloads from `currentTime` regardless.
    public func park(item: QueueItem, at position: TimeInterval) {
        stop()
        duration = item.isLiveStream ? 0 : item.duration
        currentTime = item.isLiveStream ? 0 : position
    }

    /// Ends the wait for an address. Returns where to start: at `position`, unless it was
    /// changed meanwhile.
    private func foundAddress(startingAt position: TimeInterval) -> TimeInterval {
        defer { isFindingAddress = false; jumpedTo = nil }
        return jumpedTo ?? position
    }

    public func seek(to seconds: TimeInterval) {
        if isFindingAddress {
            jumpedTo = seconds
            currentTime = seconds
            return
        }
        // Scrubbing back out of the last seconds means the next track isn't due yet. The
        // fade starts over when the end comes round again.
        cancelCrossfade()
        if let stream = transcodeStream, stream.url == currentPlayURL {
            seekTranscodeStream(stream, to: seconds)
            return
        }
        // A track that was fully read is read again from there, and the engine drops what it
        // was holding behind it.
        if fullyReadURLs.contains(currentPlayURL) {
            engineQueue.removeAll()
            fullyReadURLs.removeAll()
        }
        streamingPlayer.seek(to: seconds)
        currentTime = seconds
        // The clock jumps (possibly backwards), so rebase rather than reading it as a stall.
        stallDetector.extendWindow()
    }

    /// A streamed transcode can't seek, so the jump plays the cached copy from the new
    /// position instead, waiting for that copy (paused, with the loading state up) if it
    /// is still downloading. Repeated seeks while waiting just move the target.
    private func seekTranscodeStream(_ stream: TranscodeStream, to seconds: TimeInterval) {
        currentTime = seconds
        // Holds the target (and keeps the progress tick from overwriting the clock with
        // the paused stream's position) until the cached copy takes over.
        pendingSeek = seconds
        if let file = cache.fileURL(forPlayableId: stream.item.playableId, kind: stream.item.kind, quality: stream.quality) {
            switchToCachedTranscode(file, at: seconds)
            return
        }
        guard transcodeSeekTask == nil else { return }
        PlayTrace.mark("seek on transcode stream — waiting for cached copy", details: "at=\(Int(seconds))s")
        if wantsPlayback {
            isLoadingTrack = true
            streamingPlayer.pause()
        }
        let download = transcodeCacheTask(for: stream.item, quality: stream.quality)
        transcodeSeekTask = Task { @MainActor [weak self] in
            let result = await download.result
            guard let self, !Task.isCancelled else { return }
            self.transcodeSeekTask = nil
            guard self.transcodeStream?.url == stream.url, self.currentPlayURL == stream.url else { return }
            switch result {
            case .success(let stored):
                self.playingQuality = stored.quality
                self.switchToCachedTranscode(stored.url, at: self.pendingSeek ?? self.currentTime)
            case .failure(let error):
                // No copy to seek in: carry on from where the stream was rather than
                // leaving the user stuck on a spinner.
                PlayTrace.error("transcode cache for seek failed", details: "\(error)")
                self.pendingSeek = nil
                self.stallDetector.extendWindow()
                self.isLoadingTrack = false
                self.currentTime = self.streamingPlayer.progress
                if self.wantsPlayback {
                    self.streamingPlayer.resume()
                    self.isPlaying = true
                }
            }
        }
    }

    /// Replaces the transcode stream with its cached copy at `seconds`, keeping whatever
    /// is queued after it for a gapless join.
    private func switchToCachedTranscode(_ file: URL, at seconds: TimeInterval) {
        transcodeStream = nil
        guard wantsPlayback else {
            // Paused: nothing to start. Leave the track shown at the new position; play
            // reloads it from there, and that load now finds the cached copy.
            let position = seconds
            stop()
            currentTime = position
            return
        }
        PlayTrace.mark("transcode stream → cached copy", details: "at=\(Int(seconds))s")
        let next = pendingNextURL
        clearPendingNext()
        cancelVolumeFade()
        isCrossfading = false
        wantsStartRamp = true
        streamingPlayer.volume = 0
        isLoadingTrack = true
        pendingSeek = seconds > 1 ? seconds : nil
        ignoreFinishCallbacks = true
        currentPlayURL = file.absoluteString
        forgetEngineQueue()
        streamingPlayer.play(url: file)
        wakeEngine()
        ignoreFinishCallbacks = false
        streamingPlayer.rate = playbackRate
        currentTime = seconds
        stallDetector.reset()
        isPlaying = true
        startProgressTimer()
        if let next {
            pendingNextURL = next
            if gaplessEnabled && crossfadeSeconds <= 0 {
                queueOnEngine(next)
            }
        }
    }

    /// Duck, seek, then ramp back up so a hold-to-scan jump does not click.
    public func seekWithRamp(to seconds: TimeInterval) async {
        fadeVolume(to: 0, duration: Self.intervalSeekFadeOut, completion: nil)
        try? await Task.sleep(nanoseconds: Self.intervalSeekFadeOutNanos)
        cancelVolumeFade()
        if Task.isCancelled {
            streamingPlayer.volume = 1
            return
        }
        seek(to: seconds)
        fadeVolume(to: 1, duration: Self.intervalSeekFadeIn, completion: nil)
    }

    public func restoreFullVolume() {
        cancelVolumeFade()
        streamingPlayer.volume = 1
    }

    /// Enables Random mode and immediately rolls a rate for the current track.
    public func setRandomPlaybackSpeed() {
        isRandomPlaybackSpeed = true
        rerollRandomSessionRate()
    }

    /// Sets a fixed sticky context rate and leaves Random mode.
    public func setSessionPlaybackRate(_ rate: Float) {
        isRandomPlaybackSpeed = false
        sessionPlaybackRate = PlaybackSpeed.clamp(rate)
        setRate(sessionPlaybackRate)
    }

    /// Restores the engine to the sticky context rate after a temporary hold-speed.
    public func restoreSessionPlaybackRate() {
        setRate(sessionPlaybackRate)
    }

    /// Picks a new rate from the Random pool and applies it.
    public func rerollRandomSessionRate() {
        sessionPlaybackRate = PlaybackSpeed.clamp(PlaybackSpeed.randomRate())
        setRate(sessionPlaybackRate)
    }

    /// Called when a track starts: re-roll in Random mode, otherwise re-assert sticky rate.
    public func applySessionRateForNewTrack() {
        if isRandomPlaybackSpeed {
            rerollRandomSessionRate()
        } else {
            setRate(sessionPlaybackRate)
        }
    }

    /// Sets engine playback rate. Values outside a sensible range are clamped.
    /// Does not change the sticky session rate (use `setSessionPlaybackRate` for that).
    public func setRate(_ rate: Float) {
        let clamped = PlaybackSpeed.clamp(rate)
        playbackRate = clamped
        streamingPlayer.rate = clamped
    }

    private func configureEQBands() {
        for i in 0..<eqUnit.bands.count {
            eqUnit.bands[i].bypass = false
            eqUnit.bands[i].filterType = .parametric
            eqUnit.bands[i].frequency = Self.bandFrequencies[min(i, Self.bandFrequencies.count - 1)]
            eqUnit.bands[i].bandwidth = 0.5
            eqUnit.bands[i].gain = 0
        }
    }

    private func applyEqualizerBands(_ bands: [Float]) {
        for i in 0..<min(bands.count, eqUnit.bands.count) {
            eqUnit.bands[i].gain = max(-12, min(12, bands[i]))
        }
    }

    private func applyGlobalGain() {
        let gain = replayGainEnabled ? replayGainDb : 0
        eqUnit.globalGain = max(-24, min(24, gain))
    }

    private func attachEqualizerIfNeeded() {
        guard !equalizerAttached else { return }
        streamingPlayer.attach(node: eqUnit)
        equalizerAttached = true
    }

    private func detachEqualizerIfNeeded() {
        guard equalizerAttached else { return }
        streamingPlayer.detach(node: eqUnit)
        equalizerAttached = false
    }

    private func startProgressTimer() {
        stopProgressTimer()
        // Target-action on the main run loop ticks even when Swift concurrency is
        // backed up — `Task { @MainActor }` was leaving the clock frozen at 0:00.
        // Poll faster while waiting for first audio so the start ramp can begin
        // on the first real samples instead of a quarter-second later.
        let timer = Timer(
            timeInterval: wantsStartRamp ? Self.startRampPollInterval : Self.progressPollInterval,
            target: self,
            selector: #selector(handleProgressTimer),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    @objc private func handleProgressTimer() {
        tickProgress()
    }

    private func tickProgress() {
        let progress = streamingPlayer.progress
        let dur = streamingPlayer.duration
        // AudioStreaming reports `progress == 0` while `pendingNext` or briefly during
        // seek setup. Do not snap the UI clock back to 0:00 while audio is playing.
        if progress.isFinite, pendingSeek == nil, jumpedTo == nil {
            let looksLikeTransientZero = progress == 0 && isPlaying && currentTime > 1
            if !looksLikeTransientZero, abs(progress - currentTime) >= 0.05 {
                currentTime = progress
            }
        }
        if dur.isFinite, dur > 0, abs(dur - duration) >= 0.05 {
            duration = dur
        }
        onProgress?(currentTime, duration)
        checkForStall(progress: progress)
        if wantsStartRamp, stallDetector.hasStartedAudio {
            beginStartRamp()
        }
        if isLoadingTrack, stallDetector.hasStartedAudio, transcodeSeekTask == nil {
            isLoadingTrack = false
        }
        maybeStartCrossfade()
    }

    private func checkForStall(progress: Double) {
        // Held on purpose while a seek waits for the transcode's cached copy; that can
        // outlast the stall timeout on a slow connection without anything being wrong.
        if transcodeSeekTask != nil {
            stallDetector.extendWindow()
            return
        }
        let startedAudio = stallDetector.hasStartedAudio
        guard stallDetector.update(progress: progress, isPlaying: isPlaying) else { return }
        PlayTrace.error(
            "playback stalled",
            details: "no progress for \(Int(Self.stallTimeout))s startedAudio=\(startedAudio)"
        )
        reportDeadStream()
    }

    /// Tears the engine down to a known-clean `.stopped` state and reports the failure.
    /// Leaving the hung entry in place would let a later `resume()` report success while
    /// staying silent forever, which is unrecoverable without restarting the app.
    private func reportDeadStream() {
        let position = currentTime
        isLoadingTrack = false
        transcodeStream = nil
        ignoreFinishCallbacks = true
        streamingPlayer.stop()
        ignoreFinishCallbacks = false
        stopProgressTimer()
        isPlaying = false
        currentPlayURL = ""
        pendingSeek = nil
        clearPendingNext()
        stallDetector.reset()
        wantsStartRamp = false
        cancelVolumeFade()
        isCrossfading = false
        streamingPlayer.volume = 1
        // Preserve the position so the retry can pick up where the audio died.
        currentTime = position
        onPlaybackError?(.dataNotFound)
    }

    private func maybeStartCrossfade() {
        guard crossfadeSeconds > 0, !isCrossfading, duration > 0 else { return }
        let remaining = duration - currentTime
        guard remaining <= crossfadeSeconds, remaining > 0 else { return }
        // Only latch the flag once there is something to fade into, otherwise a failed
        // preload would disable crossfade for the rest of the track.
        guard pendingNextURL != nil else { return }
        isCrossfading = true
        // Less than the full length when playback comes back into the last seconds, after a
        // pause or a seek: the fade still has to be over before the track is.
        let fade = min(crossfadeSeconds, remaining / Double(max(playbackRate, 0.5)))
        fadeVolume(to: 0, duration: fade) { [weak self] in
            // Read now: a queue edit during the fade can have put another track next. With
            // none ready, the end of the current track moves the queue on.
            guard let self, let next = self.pendingNextURL else { return }
            self.forgetEngineQueue()
            self.handedOverURLs.insert(next.absoluteString)
            self.streamingPlayer.play(url: next)
            self.wakeEngine()
            self.streamingPlayer.volume = 0
            self.fadeVolume(to: 1, duration: max(self.crossfadeSeconds * 0.5, 0.1), completion: nil)
        }
    }

    private func beginStartRamp() {
        wantsStartRamp = false
        fadeVolume(to: 1, duration: Self.startRampDuration, completion: nil)
        if progressTimer != nil {
            startProgressTimer()
        }
    }

    /// Nothing was started, so nothing is playing either: left as it was, the play button
    /// showed "playing" over silence, and the clock of the last song kept running.
    private func settleAfterFailedStart(of item: QueueItem, at position: TimeInterval) {
        isLoadingTrack = false
        wantsStartRamp = false
        cancelVolumeFade()
        streamingPlayer.volume = 1
        stopProgressTimer()
        isPlaying = false
        duration = item.isLiveStream ? 0 : item.duration
        currentTime = item.isLiveStream ? 0 : position
    }

    private func cancelVolumeFade() {
        volumeFadeTimer?.invalidate()
        volumeFadeTimer = nil
    }

    private func fadeVolume(to target: Float, duration: Double, completion: (() -> Void)?) {
        cancelVolumeFade()
        let tick = min(0.05, max(duration / 8, 0.016))
        let steps = max(Int((duration / tick).rounded()), 1)
        let start = streamingPlayer.volume
        let delta = (target - start) / Float(steps)
        final class StepBox { var value = 0 }
        let step = StepBox()
        let timer = Timer(timeInterval: tick, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                step.value += 1
                self.streamingPlayer.volume = start + delta * Float(step.value)
                if step.value >= steps {
                    timer.invalidate()
                    self.volumeFadeTimer = nil
                    self.streamingPlayer.volume = target
                    completion?()
                }
            }
        }
        volumeFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

extension BackendAudioPlayer: AudioPlayerDelegate {
    public nonisolated func audioPlayerDidStartPlaying(player: AudioStreaming.AudioPlayer, with entryId: AudioEntryId) {
        PlayTrace.mark("AudioStreaming didStartPlaying", details: entryId.id)
        PlayTrace.end("first audio audible / didStartPlaying")
        Task { @MainActor in
            // Fires the moment the engine adopts the entry, *before* any audio data
            // arrives. A callback for an entry we already gave up on (play / error both
            // clear `currentPlayURL`) must not resurrect the playing state.
            guard entryId.id == self.currentPlayURL
                    || entryId.id == self.pendingNextURL?.absoluteString else {
                self.replaceWithdrawnTrack(entryId.id)
                return
            }
            if let offset = self.pendingSeek, entryId.id == self.currentPlayURL {
                self.pendingSeek = nil
                PlayTrace.mark("applying resume offset", details: "\(Int(offset))s")
                self.seek(to: offset)
            }
            // Gapless / crossfade hand-offs never report `.eof`, so this is the only
            // signal that the engine moved on to the pre-queued entry on its own.
            // `play(item:)` clears `pendingNextURL` and sets `currentPlayURL` before
            // starting audio, so an explicit play / manual skip can never match here.
            let isGaplessAdvance = entryId.id != self.currentPlayURL
                && entryId.id == self.pendingNextURL?.absoluteString
            if isGaplessAdvance {
                self.currentPlayURL = entryId.id
                self.transcodeStream = nil
                self.isLoadingTrack = false
                self.playingQuality = self.pendingNextQuality
                self.pendingNextURL = nil
                self.engineMovedOn(to: entryId.id)
                self.isCrossfading = false
                // New song via gapless — re-roll before the engine rate is re-asserted.
                self.applySessionRateForNewTrack()
                self.onTrackAdvancedGaplessly?()
            } else {
                // Engine can reset rate when an entry becomes audible.
                self.streamingPlayer.rate = self.playbackRate
            }
            guard self.wantsPlayback else {
                self.holdPausedAfterLateStart()
                return
            }
            self.isPlaying = true
            self.startProgressTimer()
        }
    }

    /// The engine went on to a track the queue no longer has next. The one before it is over
    /// all the same, so this counts as its end, and the queue picks what really follows.
    private func replaceWithdrawnTrack(_ url: String) {
        guard !currentPlayURL.isEmpty, handedOverURLs.contains(url) else { return }
        PlayTrace.mark("engine started a track that left the queue — moving on")
        cancelVolumeFade()
        streamingPlayer.volume = 0
        currentPlayURL = ""
        forgetEngineQueue()
        onTrackFinished?()
    }

    /// AudioStreaming ignores `pause()` until an entry is running, so a pause pressed
    /// while a track was still opening (or mid-crossfade) can be overtaken by the engine
    /// starting anyway. Hold it to what the user asked for.
    private func holdPausedAfterLateStart() {
        PlayTrace.mark("engine started after pause — re-pausing")
        pause()
    }

    public nonisolated func audioPlayerDidFinishBuffering(player: AudioStreaming.AudioPlayer, with entryId: AudioEntryId) {
        Task { @MainActor in
            guard entryId.id == self.currentPlayURL || self.engineQueue.contains(entryId.id) else { return }
            self.fullyReadURLs.insert(entryId.id)
        }
    }

    public nonisolated func audioPlayerStateChanged(
        player: AudioStreaming.AudioPlayer,
        with newState: AudioPlayerState,
        previous: AudioPlayerState
    ) {
        Task { @MainActor in
            switch newState {
            case .playing, .running:
                PlayTrace.mark("AudioStreaming state → \(String(describing: newState))")
                // No intended entry means we already abandoned this stream.
                guard !self.currentPlayURL.isEmpty else { return }
                guard self.wantsPlayback else {
                    self.holdPausedAfterLateStart()
                    return
                }
                self.isPlaying = true
            case .paused, .stopped, .disposed:
                PlayTrace.mark("AudioStreaming state → \(String(describing: newState))")
                // The outgoing song paused for a switch that is still loading: playback
                // is still what the user asked for, so keep showing it.
                if newState == .paused, self.isLoadingTrack, self.wantsPlayback { return }
                self.isPlaying = false
            case .error:
                PlayTrace.mark("AudioStreaming state → error")
                self.isPlaying = false
                self.stopProgressTimer()
            case .bufferring, .ready:
                PlayTrace.mark("AudioStreaming state → \(String(describing: newState))")
            @unknown default:
                break
            }
        }
    }

    public nonisolated func audioPlayerDidFinishPlaying(
        player: AudioStreaming.AudioPlayer,
        entryId: AudioEntryId,
        stopReason: AudioPlayerStopReason,
        progress: Double,
        duration: Double
    ) {
        Task { @MainActor in
            // Only natural end-of-track advances the queue. Skip / replace / stop
            // report .userAction or .none and must not call onTrackFinished — that
            // was causing infinite skip loops.
            guard stopReason == .eof else { return }
            guard !self.ignoreFinishCallbacks else { return }
            guard !self.currentPlayURL.isEmpty, entryId.id == self.currentPlayURL else { return }
            self.currentPlayURL = ""
            self.onTrackFinished?()
        }
    }

    public nonisolated func audioPlayerUnexpectedError(player: AudioStreaming.AudioPlayer, error: AudioPlayerError) {
        PlayTrace.error("AudioStreaming unexpected error", details: error.localizedDescription)
        Task { @MainActor in
            let position = self.currentTime
            self.isPlaying = false
            self.isLoadingTrack = false
            self.transcodeStream = nil
            self.transcodeSeekTask?.cancel()
            self.transcodeSeekTask = nil
            self.stopProgressTimer()
            // The engine is now in its `.error` state, where `resume()` is a no-op and
            // the queued entries are dead. Drop them so nothing tries to reuse them.
            self.currentPlayURL = ""
            self.pendingSeek = nil
            self.clearPendingNext()
            self.stallDetector.reset()
            self.wantsStartRamp = false
            self.cancelVolumeFade()
            self.isCrossfading = false
            self.streamingPlayer.volume = 1
            self.currentTime = position
            self.onPlaybackError?(error)
        }
    }

    public nonisolated func audioPlayerDidCancel(player: AudioStreaming.AudioPlayer, queuedItems: [AudioEntryId]) {
        Task { @MainActor in
            // Cancelled queued items are expected when replacing tracks.
        }
    }

    public nonisolated func audioPlayerDidReadMetadata(player: AudioStreaming.AudioPlayer, metadata: [String: String]) {}
}
