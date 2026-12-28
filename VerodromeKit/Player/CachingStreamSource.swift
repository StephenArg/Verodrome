import AudioStreaming
import AudioToolbox
import AVFoundation
import Foundation

/// Plays a server transcode while downloading it into the cache, in one transfer.
///
/// The response is written to a file at full network speed on its own queue. The engine
/// is fed from that file at playback speed: its `dataAvailable` blocks once its buffer is
/// full, which only holds up the feed, never the download. So the cached copy is complete
/// within seconds while the song plays on from the same bytes.
///
/// The feed runs on the engine's own `sourceQueue`, as its built-in sources do. Opening an
/// entry there ends by clearing the engine's buffer; feeding from any other queue let the
/// first bytes (or a whole short file) land before that reset and vanish, header and all.
///
/// Given a `fallbackURL`, the main one is an AAC request. Its response is reduced to plain
/// AAC on the way in. If the server sends anything else, or an M4A whose audio only comes
/// once the whole song is converted, the fallback (the same song as MP3) takes over before
/// the engine has seen a byte.
///
/// Seeking is not served here. A seek before the download finishes waits for the whole
/// file and then plays the cached copy (see `BackendAudioPlayer.seekTranscodeStream`), so
/// the source never needs the byte length that transcoded responses usually omit.
final class CachingStreamSource: NSObject, CoreAudioStreamSource, URLSessionDataDelegate, @unchecked Sendable {
    weak var delegate: AudioStreamSourceDelegate?

    /// Where the engine is fed from: its `sourceQueue`. Blocking here (a full engine
    /// buffer) is how the engine paces every source.
    let underlyingQueue: DispatchQueue
    /// From the response's content type once it arrives (the engine reads this with the
    /// first bytes), falling back to the hint the source was made with.
    var audioFileHint: AudioFileTypeID { lock.withLock { responseFileType ?? fallbackFileType } }

    var position: Int { lock.withLock { readOffset } }
    /// The server's length when it sends one. Zero means unknown, which the engine
    /// accepts (the app supplies the duration from the library).
    var length: Int { lock.withLock { expectedLength } }

    /// The engine's own output format, which the player uses for URL-based entries too.
    static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 44_100,
        channels: 2,
        interleaved: true
    )!

    /// The engine's file source reads this much per turn.
    private static let readChunk = 64 * 1024

    private let url: URL
    private let fallbackURL: URL?
    /// Called once, off the main thread, when the fallback's audio starts to arrive.
    private let onFallback: (@Sendable (AACSupport.Finding) -> Void)?
    /// How long an M4A may take to get to its audio once it has started to arrive.
    static let patience: TimeInterval = 1.5
    /// How long any AAC request may take to bring audio. Longer, since the connection may be
    /// what is slow, and that is no better for MP3.
    static let longestWait: TimeInterval = 5
    private let fileURL: URL
    private let networkQueue: OperationQueue
    private let configuration: URLSessionConfiguration
    private var session: URLSession?
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?

    /// Overridden by tests to serve canned responses.
    nonisolated(unsafe) static var sessionConfiguration: URLSessionConfiguration = .default

    /// Set while an AAC response is being read. Only touched on `networkQueue`.
    private var unwrapper: AACUnwrapper?
    private var isTimingM4A = false
    private var retries = 0

    private let fallbackFileType: AudioFileTypeID
    private let lock = NSLock()
    // Guarded by `lock`.
    /// The request whose callbacks count. The one a fallback replaced is still winding down.
    private var currentTask: URLSessionTask?
    /// Counts the requests, so that a delayed step can tell its own has been replaced.
    private var requestCount = 0
    private var hasFallenBack = false
    /// Why it did, until that has been reported.
    private var unreported: AACSupport.Finding?
    private var isCancelled = false
    private var responseFileType: AudioFileTypeID?
    private var written = 0
    private var expectedLength = 0
    private var isDownloadDone = false
    private var downloadError: Error?
    private var readOffset = 0
    private var isSuspended = false
    private var isClosed = false
    private var isFeedScheduled = false
    /// False until the engine opens the entry with `seek(at:)`.
    private var isOpen = false
    private var hasReportedEnd = false
    private var outcome: Result<URL, Error>?
    private var waiters: [CheckedContinuation<URL, Error>] = []

    /// - Parameter feedQueue: the engine's `sourceQueue`.
    init(
        url: URL,
        fallbackURL: URL? = nil,
        feedQueue: DispatchQueue,
        audioFileHint: AudioFileTypeID = kAudioFileMP3Type,
        configuration: URLSessionConfiguration = CachingStreamSource.sessionConfiguration,
        onFallback: (@Sendable (AACSupport.Finding) -> Void)? = nil
    ) {
        self.url = url
        self.fallbackURL = fallbackURL
        self.onFallback = onFallback
        unwrapper = fallbackURL == nil ? nil : AACUnwrapper()
        self.underlyingQueue = feedQueue
        self.configuration = configuration
        self.fallbackFileType = audioFileHint
        self.fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stream-\(UUID().uuidString).part")
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.verodrome.caching-stream.network"
        self.networkQueue = queue
        super.init()
    }

    /// Starts the transfer. Call once, before or after handing the source to the engine.
    func start() {
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil),
              let writer = try? FileHandle(forWritingTo: fileURL),
              let reader = try? FileHandle(forReadingFrom: fileURL)
        else {
            finishDownload(with: CocoaError(.fileWriteUnknown))
            return
        }
        writeHandle = writer
        readHandle = reader
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: networkQueue)
        self.session = session
        request(url)
    }

    /// True once the MP3 fallback is what is playing and downloading.
    var servesFallback: Bool { lock.withLock { hasFallenBack } }

    /// Drops the AAC request and starts the MP3 one. False when there is none to start, and
    /// the failure is final.
    private func fallBack(because finding: AACSupport.Finding = .refuses) -> Bool {
        guard let fallbackURL, unwrapper != nil else { return false }
        unwrapper = nil
        retries = 0
        lock.withLock {
            hasFallenBack = true
            unreported = finding
        }
        request(fallbackURL)
        return true
    }

    /// Starts a request, in place of the current one if there is one.
    private func request(_ url: URL) {
        lock.lock()
        // A session can't take new requests once cancelled, so both happen under the lock.
        guard !isCancelled, let session else {
            lock.unlock()
            return
        }
        let replaced = currentTask
        let task = session.dataTask(with: url)
        currentTask = task
        requestCount += 1
        responseFileType = nil
        expectedLength = 0
        lock.unlock()
        replaced?.cancel()
        task.resume()
        if fallbackURL != nil, url == self.url { expectAudio(within: Self.longestWait) }
    }

    /// Runs `work` on the network queue unless the request has been replaced by then.
    private func later(_ delay: TimeInterval, _ work: @escaping @Sendable (CachingStreamSource) -> Void) {
        let request = lock.withLock { requestCount }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.networkQueue.addOperation { [weak self] in
                guard let self, self.lock.withLock({ self.requestCount == request && !self.isDownloadDone })
                else { return }
                work(self)
            }
        }
    }

    private func timeM4A() {
        guard unwrapper != nil, !isTimingM4A else { return }
        isTimingM4A = true
        expectAudio(within: Self.patience)
    }

    /// MP3 takes over from AAC if there is still nothing to play by then.
    private func expectAudio(within limit: TimeInterval) {
        later(limit) { source in
            guard source.lock.withLock({ source.written == 0 }) else { return }
            _ = source.fallBack(because: .late)
        }
    }

    private func isCurrent(_ task: URLSessionTask) -> Bool {
        lock.withLock { currentTask === task }
    }

    /// The finished download, ready to move into the cache. Throws if the transfer fails
    /// or is cancelled (by the engine closing the source, or by cancelling the caller).
    func downloadedFile() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let outcome {
                    lock.unlock()
                    continuation.resume(with: outcome)
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        } onCancel: {
            self.cancelDownload()
        }
    }

    // MARK: - CoreAudioStreamSource

    /// The engine opens an entry with `seek(at: 0)`, on its queue, before it resets its
    /// buffer; the first chunk is queued behind that reset. Any other offset is honoured
    /// once the bytes exist, but the player never asks for one (see the type comment).
    func seek(at offset: Int) {
        lock.withLock {
            readOffset = max(0, offset)
            hasReportedEnd = false
            isOpen = true
        }
        scheduleFeed()
    }

    func suspend() {
        lock.withLock { isSuspended = true }
    }

    func resume() {
        lock.withLock { isSuspended = false }
        scheduleFeed()
    }

    /// The engine is done with this entry. Stop feeding, and drop the download unless it
    /// already finished: an unfinished copy of a track the user left is wasted data.
    /// Never waits on the feed queue, which may be blocked inside the engine.
    func close() {
        lock.withLock { isClosed = true }
        cancelDownload()
    }

    // MARK: - Feeding the engine

    private func scheduleFeed() {
        lock.lock()
        guard isOpen, !isFeedScheduled, !isClosed, !isSuspended else {
            lock.unlock()
            return
        }
        isFeedScheduled = true
        lock.unlock()
        underlyingQueue.async { [weak self] in self?.feed() }
    }

    /// Delivers one chunk, then queues the next turn behind whatever the engine queued
    /// meanwhile (opening the next entry, a seek, end of file), as its own sources do.
    private func feed() {
        lock.lock()
        if isClosed || isSuspended {
            isFeedScheduled = false
            lock.unlock()
            return
        }
        let offset = readOffset
        let available = written - offset
        if available <= 0 {
            // Clear the flag in the same critical section as the check, so a write
            // landing right after it schedules a fresh feed instead of being missed.
            isFeedScheduled = false
            let error = downloadError
            let ended = isDownloadDone && error == nil && !hasReportedEnd
            if ended { hasReportedEnd = true }
            lock.unlock()
            if let error, !isCancellation(error) {
                delegate?.errorOccurred(source: self, error: error)
            } else if ended {
                delegate?.endOfFileOccurred(source: self)
            }
            return
        }
        lock.unlock()

        let data: Data
        do {
            try readHandle?.seek(toOffset: UInt64(offset))
            data = try readHandle?.read(upToCount: min(available, Self.readChunk)) ?? Data()
        } catch {
            lock.withLock { isFeedScheduled = false }
            delegate?.errorOccurred(source: self, error: error)
            return
        }
        guard !data.isEmpty else {
            lock.withLock { isFeedScheduled = false }
            return
        }
        lock.withLock { readOffset = offset + data.count }
        // Blocks while the engine's buffer is full; the download carries on.
        delegate?.dataAvailable(source: self, data: data)
        underlyingQueue.async { [weak self] in self?.feed() }
    }

    private func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    // MARK: - Download

    private func cancelDownload() {
        lock.lock()
        let done = isDownloadDone
        if !done { isCancelled = true }
        lock.unlock()
        guard !done else { return }
        session?.invalidateAndCancel()
        finishDownload(with: CancellationError())
    }

    private func finishDownload(with error: Error?) {
        lock.lock()
        guard !isDownloadDone else {
            lock.unlock()
            return
        }
        isDownloadDone = true
        downloadError = error
        let result: Result<URL, Error> = error.map { .failure($0) } ?? .success(fileURL)
        outcome = result
        let pending = waiters
        waiters = []
        lock.unlock()

        try? writeHandle?.close()
        writeHandle = nil
        if error != nil {
            // The read handle keeps the bytes alive for whatever is still being fed.
            try? FileManager.default.removeItem(at: fileURL)
        }
        session?.finishTasksAndInvalidate()
        pending.forEach { $0.resume(with: result) }
        scheduleFeed()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard isCurrent(dataTask) else {
            completionHandler(.cancel)
            return
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        let mime = response.mimeType?.lowercased() ?? ""
        // Ampache turns down a second request for a song within moments of the first, which
        // the fallback is, and says when to come back.
        if retries < ServerBusy.maxRetries, let delay = ServerBusy.shortDelay(in: response),
           let url = dataTask.originalRequest?.url {
            retries += 1
            later(delay) { $0.request(url) }
            // The end of this request is not the end of the download.
            lock.withLock { currentTask = nil }
            completionHandler(.cancel)
            return
        }
        // A busy server says nothing about AAC, and has no room for a second request.
        if unwrapper != nil, status != 429, status != 503,
           !(200..<300).contains(status) || AACUnwrapper.rulesOut(mimeType: mime), fallBack() {
            completionHandler(.cancel)
            return
        }
        // Subsonic servers report failures as an XML / JSON body; caching that as audio
        // would poison the track until the cache is cleared.
        guard (200..<300).contains(status),
              !mime.contains("xml"), !mime.contains("json"), !mime.hasPrefix("text/")
        else {
            completionHandler(.cancel)
            finishDownload(with: URLError(.badServerResponse))
            return
        }
        lock.withLock {
            if response.expectedContentLength > 0 {
                expectedLength = Int(response.expectedContentLength)
            }
            responseFileType = Self.fileType(forMimeType: mime)
        }
        if responseFileType == kAudioFileM4AType { timeM4A() }
        completionHandler(.allow)
    }

    static func fileType(forMimeType mime: String) -> AudioFileTypeID? {
        switch mime {
        case "audio/mpeg", "audio/mp3", "audio/mpeg3", "audio/x-mpeg": kAudioFileMP3Type
        case "audio/aac", "audio/aacp", "audio/x-aac": kAudioFileAAC_ADTSType
        case "audio/mp4", "audio/m4a", "audio/x-m4a": kAudioFileM4AType
        case "audio/wav", "audio/x-wav", "audio/wave": kAudioFileWAVEType
        case "audio/flac", "audio/x-flac": kAudioFileFLACType
        case "audio/aiff", "audio/x-aiff": kAudioFileAIFFType
        default: nil
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard isCurrent(dataTask) else { return }
        var audio = data
        do {
            if unwrapper != nil {
                audio = try unwrapper?.read(data) ?? data
                guard !audio.isEmpty else {
                    if unwrapper?.isRewriting == true { timeM4A() }
                    return
                }
            }
            try writeHandle?.write(contentsOf: audio)
        } catch {
            if error is AACUnwrapper.NotAAC, fallBack() { return }
            dataTask.cancel()
            finishDownload(with: error)
            return
        }
        lock.lock()
        if let unwrapper {
            responseFileType = kAudioFileAAC_ADTSType
            if unwrapper.isRewriting { expectedLength = 0 }
        }
        written += audio.count
        let finding = unreported
        unreported = nil
        lock.unlock()
        if let finding { onFallback?(finding) }
        scheduleFeed()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard isCurrent(task) else { return }
        if error == nil, let unwrapper {
            do {
                try unwrapper.finish()
            } catch {
                if fallBack() { return }
            }
        }
        finishDownload(with: error)
    }

    deinit {
        try? readHandle?.close()
        try? writeHandle?.close()
    }
}

#if DEBUG
/// Stands in for the engine in tests, which can't link AudioStreaming themselves.
final class StreamSourceRecorder: AudioStreamSourceDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var received = Data()
    private var ends = 0
    private var failures: [Error] = []

    var data: Data { lock.withLock { received } }
    var endCount: Int { lock.withLock { ends } }
    var errors: [Error] { lock.withLock { failures } }

    func dataAvailable(source: CoreAudioStreamSource, data: Data) {
        lock.withLock { received.append(data) }
    }
    func errorOccurred(source: CoreAudioStreamSource, error: Error) {
        lock.withLock { failures.append(error) }
    }
    func endOfFileOccurred(source: CoreAudioStreamSource) {
        lock.withLock { ends += 1 }
    }
    func metadataReceived(data: [String: String]) {}
}

extension CachingStreamSource {
    func attach(_ recorder: StreamSourceRecorder) { delegate = recorder }
}
#endif
